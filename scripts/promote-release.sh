#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

PREFIX="/opt/simplex"
SERVICE="simplex-assistant.service"
USER_SYSTEMD=0
BINARY="${REPO_ROOT}/zig-out/bin/simplex-agent"
VERIFIED_REPORT=""
HEALTH_URL="http://127.0.0.1:4190/api/auth/check"
HEALTH_TOKEN_FILE=""
HEALTH_RETRIES=15
HEALTH_INTERVAL=1
KEEP_RELEASES=5
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/promote-release.sh [options]

Safe atomic release promoter with mandatory pre-flight Software Factory Gate,
versioned release layout (<prefix>/releases/<sha>-<ts>/simplex-agent),
POSIX-atomic symlink swap, post-restart health probe, and automatic rollback.

Options:
  --prefix <dir>             Install prefix (default: /opt/simplex)
  --service <unit>           Systemd service name (default: simplex-assistant.service)
  --user-systemd             Use 'systemctl --user' instead of system 'systemctl'
  --binary <path>            Candidate binary (default: ./zig-out/bin/simplex-agent)
  --verified-report <path>   Pre-generated factory-gate --full JSON report whose binarySha256 matches --binary
                             (if omitted, runs scripts/factory-gate.sh --full automatically)
  --health-url <url>         Post-restart HTTP health probe URL (default: http://127.0.0.1:4190/api/auth/check)
  --health-token-file <path> Optional web.token file; when set, requires HTTP 200 instead of 200|401
  --health-retries <n>       Health probe retry attempts (default: 15)
  --keep <n>                 Number of historical releases to retain (default: 5)
  --dry-run                  Validate pre-flight gate & print exact atomic promote/rollback plan
                             without modifying live paths or restarting any service
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix) PREFIX="$2"; shift 2 ;;
    --service) SERVICE="$2"; shift 2 ;;
    --user-systemd) USER_SYSTEMD=1; shift ;;
    --binary) BINARY="$2"; shift 2 ;;
    --verified-report) VERIFIED_REPORT="$2"; shift 2 ;;
    --health-url) HEALTH_URL="$2"; shift 2 ;;
    --health-token-file) HEALTH_TOKEN_FILE="$2"; shift 2 ;;
    --health-retries) HEALTH_RETRIES="$2"; shift 2 ;;
    --keep) KEEP_RELEASES="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[promote] Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

TMP_PROMOTE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/simplex-promote.XXXXXX")"
cleanup() {
  rm -rf "${TMP_PROMOTE_DIR}"
}
trap cleanup EXIT

sha256_file() {
  node -e 'const c=require("crypto"),f=require("fs");console.log(c.createHash("sha256").update(f.readFileSync(process.argv[1])).digest("hex"));' "$1"
}

run_systemctl() {
  if [[ "${USER_SYSTEMD}" -eq 1 ]]; then
    systemctl --user "$@"
  else
    systemctl "$@"
  fi
}

probe_health() {
  local expected_re="^(200|401)$"
  local curl_args=(-sS -m 3 -o /dev/null -w '%{http_code}')
  if [[ -n "${HEALTH_TOKEN_FILE}" && -f "${HEALTH_TOKEN_FILE}" ]]; then
    local tok
    tok="$(tr -d '\r\n' < "${HEALTH_TOKEN_FILE}")"
    curl_args+=(-H "Authorization: Bearer ${tok}")
    expected_re="^200$"
  fi
  for attempt in $(seq 1 "${HEALTH_RETRIES}"); do
    local code="000"
    code="$(curl "${curl_args[@]}" "${HEALTH_URL}" 2>/dev/null || echo 000)"
    if [[ "${code}" =~ ${expected_re} ]]; then
      echo "[promote] Health probe OK on attempt ${attempt}/${HEALTH_RETRIES} (HTTP ${code} from ${HEALTH_URL})"
      return 0
    fi
    echo "[promote] Health probe attempt ${attempt}/${HEALTH_RETRIES}: HTTP ${code} (waiting ${HEALTH_INTERVAL}s)"
    sleep "${HEALTH_INTERVAL}"
  done
  return 1
}

echo "================================================================"
echo " Simplex Atomic Release Promoter ($([[ "${DRY_RUN}" -eq 1 ]] && echo DRY-RUN || echo LIVE))"
echo " Prefix:  ${PREFIX}"
echo " Service: ${SERVICE}"
echo " Binary:  ${BINARY}"
echo "================================================================"

# ------------------------------------------------------------------
# Step 1: Mandatory Pre-Flight Software Factory Gate Verification
# ------------------------------------------------------------------
GATE_REPORT="${VERIFIED_REPORT}"
if [[ -z "${GATE_REPORT}" ]]; then
  echo "[promote] No --verified-report supplied; running mandatory scripts/factory-gate.sh --full..."
  GATE_REPORT="${TMP_PROMOTE_DIR}/factory-gate-report.json"
  "${REPO_ROOT}/scripts/factory-gate.sh" --full --report "${GATE_REPORT}"
else
  echo "[promote] Verifying supplied pre-flight gate report: ${GATE_REPORT}"
  if [[ ! -f "${GATE_REPORT}" ]]; then
    echo "[promote] FAILED: Verified report not found: ${GATE_REPORT}" >&2
    exit 1
  fi
fi

if [[ ! -x "${BINARY}" ]]; then
  echo "[promote] FAILED: Candidate binary not found or not executable: ${BINARY}" >&2
  exit 1
fi

CANDIDATE_SHA256="$(sha256_file "${BINARY}")"
node -e '
const fs = require("fs");
const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const actualSha = process.argv[2];
if (r.passed !== true) {
  console.error("[promote] FAILED: Factory gate report did not pass (passed=" + r.passed + ")");
  process.exit(1);
}
if (r.mode !== "full") {
  console.error("[promote] FAILED: Promotion requires a --full gate report (got mode=" + r.mode + ")");
  process.exit(1);
}
if (!r.binarySha256 || r.binarySha256 !== actualSha) {
  console.error("[promote] FAILED: Candidate binary SHA256 mismatch!");
  console.error("  report: " + (r.binarySha256 || "missing"));
  console.error("  actual: " + actualSha);
  process.exit(1);
}
const ageMs = Date.now() - Date.parse(r.timestamp || 0);
if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs > 6 * 3600 * 1000) {
  console.error("[promote] FAILED: Gate report timestamp is invalid or older than 6 hours (" + r.timestamp + ")");
  process.exit(1);
}
console.log("[promote] Pre-flight gate report verified: passed=true, mode=full, sha256=" + actualSha.slice(0, 16) + "..., age=" + Math.round(ageMs / 1000) + "s");
' "${GATE_REPORT}" "${CANDIDATE_SHA256}"

# ------------------------------------------------------------------
# Step 2: Compute Atomic Versioned Release Paths
# ------------------------------------------------------------------
GIT_SHA="$(git rev-parse --short=12 HEAD 2>/dev/null || echo nogit)"
UTC_TS="$(date -u +%Y%m%dT%H%M%SZ)"
RELEASE_ID="${GIT_SHA}-${UTC_TS}"
RELEASES_DIR="${PREFIX}/releases"
RELEASE_DIR="${RELEASES_DIR}/${RELEASE_ID}"
RELEASE_BIN="${RELEASE_DIR}/simplex-agent"
BIN_DIR="${PREFIX}/bin"
ACTIVE_LINK="${BIN_DIR}/simplex-agent"
REL_TARGET="../releases/${RELEASE_ID}/simplex-agent"

PREV_TARGET=""
if [[ -L "${ACTIVE_LINK}" ]]; then
  PREV_TARGET="$(readlink "${ACTIVE_LINK}")"
elif [[ -f "${ACTIVE_LINK}" ]]; then
  PREV_TARGET="__REGULAR_FILE__"
fi

echo "[promote] Release ID:    ${RELEASE_ID}"
echo "[promote] Release dir:   ${RELEASE_DIR}"
echo "[promote] Symlink swap:  ${ACTIVE_LINK} -> ${REL_TARGET}"
echo "[promote] Previous link: ${PREV_TARGET:-<none>}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo ""
  echo "[promote][dry-run] Would execute the following atomic promotion sequence:"
  echo "  1. mkdir -p "${RELEASE_DIR}" "${BIN_DIR}""
  echo "  2. install -m 0755 "${BINARY}" "${RELEASE_BIN}""
  echo "  3. Write ${RELEASE_DIR}/release-meta.json (sha=${GIT_SHA}, sha256=${CANDIDATE_SHA256})"
  echo "  4. ln -sfn "${REL_TARGET}" "${BIN_DIR}/.simplex-agent.next.$$" && mv -Tf "${BIN_DIR}/.simplex-agent.next.$$" "${ACTIVE_LINK}""
  echo "  5. $([[ "${USER_SYSTEMD}" -eq 1 ]] && echo 'systemctl --user' || echo 'systemctl') restart "${SERVICE}""
  echo "  6. Probe ${HEALTH_URL} (up to ${HEALTH_RETRIES} retries x ${HEALTH_INTERVAL}s)"
  DRY_ROLLBACK_TARGET="${PREV_TARGET:-<backup>}"
  if [[ "${DRY_ROLLBACK_TARGET}" == "__REGULAR_FILE__" ]]; then DRY_ROLLBACK_TARGET="../releases/legacy-backup-${UTC_TS}/simplex-agent"; fi
  echo "  7. On health failure: atomically restore ${ACTIVE_LINK} -> ${DRY_ROLLBACK_TARGET}, restart ${SERVICE}, re-probe health, exit 1"
  echo "  8. Prune old releases in ${RELEASES_DIR} keeping last ${KEEP_RELEASES}"
  echo ""
  echo "================================================================"
  echo " PROMOTE DRY-RUN PASSED (zero live paths/services touched)"
  echo "================================================================"
  exit 0
fi

# ------------------------------------------------------------------
# Step 3: Stage Versioned Release Artifact
# ------------------------------------------------------------------
mkdir -p "${RELEASE_DIR}" "${BIN_DIR}"

if [[ "${PREV_TARGET}" == "__REGULAR_FILE__" ]]; then
  BACKUP_DIR="${RELEASES_DIR}/legacy-backup-${UTC_TS}"
  mkdir -p "${BACKUP_DIR}"
  cp -a "${ACTIVE_LINK}" "${BACKUP_DIR}/simplex-agent"
  PREV_TARGET="../releases/legacy-backup-${UTC_TS}/simplex-agent"
  echo "[promote] Backed up pre-existing non-symlink binary to ${BACKUP_DIR}/simplex-agent"
fi

install -m 0755 "${BINARY}" "${RELEASE_BIN}"
node -e '
const fs = require("fs");
const meta = {
  releaseId: process.argv[1],
  gitSha: process.argv[2],
  binarySha256: process.argv[3],
  promotedAt: new Date().toISOString()
};
fs.writeFileSync(process.argv[4], JSON.stringify(meta, null, 2) + "\n", "utf8");
' "${RELEASE_ID}" "${GIT_SHA}" "${CANDIDATE_SHA256}" "${RELEASE_DIR}/release-meta.json"

# ------------------------------------------------------------------
# Step 4: Atomic Symlink Swap + Service Restart + Health Probe
# ------------------------------------------------------------------
atomic_swap_link() {
  local target="$1"
  local tmp_link="${BIN_DIR}/.simplex-agent.next.$$"
  ln -sfn "${target}" "${tmp_link}"
  mv -Tf "${tmp_link}" "${ACTIVE_LINK}"
}

echo "[promote] Atomically activating ${RELEASE_ID}..."
atomic_swap_link "${REL_TARGET}"

echo "[promote] Restarting ${SERVICE}..."
RESTART_OK=1
if ! run_systemctl restart "${SERVICE}"; then
  RESTART_OK=0
fi

if [[ "${RESTART_OK}" -eq 1 ]] && probe_health; then
  echo "[promote] Release ${RELEASE_ID} is LIVE and HEALTHY!"
else
  echo "[promote] ERROR: Post-restart health check FAILED for ${RELEASE_ID}!" >&2
  if [[ -n "${PREV_TARGET}" ]]; then
    echo "[promote] Initiating AUTOMATIC ROLLBACK to ${PREV_TARGET}..." >&2
    atomic_swap_link "${PREV_TARGET}"
    run_systemctl restart "${SERVICE}" || true
    if probe_health; then
      echo "[promote] Rollback to ${PREV_TARGET} SUCCEEDED and service is healthy." >&2
    else
      echo "[promote] CRITICAL: Service failed health probe even after rollback to ${PREV_TARGET}!" >&2
    fi
  else
    echo "[promote] WARNING: No previous release target recorded for rollback." >&2
  fi
  exit 1
fi

# ------------------------------------------------------------------
# Step 5: Retention Cleanup (keep last N releases, never active one)
# ------------------------------------------------------------------
if [[ -d "${RELEASES_DIR}" ]]; then
  ACTIVE_REAL="$(readlink -f "${ACTIVE_LINK}")"
  mapfile -t OLD_RELEASES < <(ls -1dt "${RELEASES_DIR}"/*/ 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) || true)
  for dir in "${OLD_RELEASES[@]+"${OLD_RELEASES[@]}"}"; do
    dir_clean="${dir%/}"
    if [[ "${ACTIVE_REAL}" == "${dir_clean}/"* ]]; then
      continue
    fi
    echo "[promote] Pruning old release: ${dir_clean}"
    rm -rf "${dir_clean}"
  done
fi

echo "================================================================"
echo " PROMOTION SUCCEEDED: ${RELEASE_ID}"
echo "================================================================"
