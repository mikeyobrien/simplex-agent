#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

MODE="full"
E2E_ARGS=()
AUDIT_ARGS=()
LIVE_PARITY_URL=""
LIVE_TOKEN=""
LIVE_TOKEN_FILE=""
REPORT_PATH=""
E2E_REPORT_TMP=""
ZIG_TEST_LOG=""

usage() {
  cat <<'EOF'
Usage: scripts/factory-gate.sh [--fast | --full] [options]

Modes:
  --fast                     Stage 1 only: static/asset/CSS integrity, anti-cheat, PWA unit tests (<5s)
  --full                     Stage 1 + Stage 2 (zig lint-check, build, test) + Stage 3 (real Chromium E2E)

Optional flags:
  --baseline <ref>           Pinned git baseline ref for exact test-name retention diff (default: HEAD)
  --allow-removed-test <s>   Explicitly justify a removed/renamed test (repeatable: file::name, name, or re:...)
  --live-url <url>           Live dev-hot-reload target for Stage 1 byte-for-byte SHA-256 asset parity
  --strict-wiring            Enforce zero-debt DOM ID & no-prompt-hack strictness
  --strict-dom-ids           Fail even on pre-existing legacy dead DOM IDs
  --strict-no-prompt-hack    Fail even on pre-existing legacy [Context] prefix
  --url <base_url>           Live server / hot-reload proxy URL (Stage 1 parity + Stage 3 E2E in --full)
  --assets-url <url>         Separate assets URL to verify alongside --url
  --token <token>            Session token for --url
  --token-file <path>        Path to web.token for --url
  --screenshots-dir <dir>    Directory to save live rendered screenshots + layout-bounds.json
  --baseline-dir <dir>       Visual/layout regression baseline directory
  --update-baseline          Write current screenshots & layout bounds to --baseline-dir
  --max-pixel-diff <ratio>   Max pixel diff ratio vs baseline (default: 0.02)
  --max-layout-shift <px>    Max bounding-box shift in px vs baseline (default: 8)
  --report <path>            Write unified JSON gate verification report to <path>
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fast)
      MODE="fast"
      shift
      ;;
    --full)
      MODE="full"
      shift
      ;;
    --baseline|--allow-removed-test)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      AUDIT_ARGS+=("$1" "$2")
      shift 2
      ;;
    --live-url|--dev-url)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      LIVE_PARITY_URL="$2"
      shift 2
      ;;
    --strict-wiring|--strict-dom-ids|--strict-no-prompt-hack)
      AUDIT_ARGS+=("$1")
      shift
      ;;
    --url)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      E2E_ARGS+=("$1" "$2")
      if [[ -z "${LIVE_PARITY_URL}" ]]; then
        LIVE_PARITY_URL="$2"
      fi
      shift 2
      ;;
    --token)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      E2E_ARGS+=("$1" "$2")
      LIVE_TOKEN="$2"
      shift 2
      ;;
    --token-file)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      E2E_ARGS+=("$1" "$2")
      LIVE_TOKEN_FILE="$2"
      shift 2
      ;;
    --assets-url)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      E2E_ARGS+=("$1" "$2")
      LIVE_PARITY_URL="$2"
      shift 2
      ;;
    --screenshots-dir|--baseline-dir|--max-pixel-diff|--max-layout-shift)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for $1" >&2
        exit 2
      fi
      E2E_ARGS+=("$1" "$2")
      shift 2
      ;;
    --update-baseline)
      E2E_ARGS+=("$1")
      shift
      ;;
    --report)
      if [[ $# -lt 2 ]]; then
        echo "[factory-gate] Missing value for --report" >&2
        exit 2
      fi
      REPORT_PATH="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[factory-gate] Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TMP_GATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/simplex-factory-gate.XXXXXX")"
cleanup() {
  rm -rf "${TMP_GATE_DIR}"
}
trap cleanup EXIT

now_ms() {
  node -e 'console.log(Date.now())'
}

GATE_START_MS="$(now_ms)"
STAGE1_MS=0
STAGE2_LINT_MS=0
STAGE2_BUILD_MS=0
STAGE2_TEST_MS=0
STAGE3_MS=0

echo "================================================================"
echo " Simplex Software Factory Gate (mode: ${MODE})"
echo " Repo: ${REPO_ROOT}"
echo "================================================================"

# ------------------------------------------------------------------
# Stage 1: Static, Asset Integrity, CSS Sanity, Anti-Cheat, Security Invariants, JS Tests
# ------------------------------------------------------------------
echo ""
echo ">>> Stage 1: Static, Asset Integrity, Anti-Cheat, Security Invariants & PWA Unit Tests"
S1_START="$(now_ms)"
STAGE1_JSON="${TMP_GATE_DIR}/stage1.json"
STAGE1_SEC_JSON="${TMP_GATE_DIR}/stage1-security.json"
STAGE1_SCROLL_JSON="${TMP_GATE_DIR}/stage1-scrollbars.json"
S1_FAILED=0

if [[ -n "${LIVE_PARITY_URL}" ]]; then
  AUDIT_ARGS+=("--live-url" "${LIVE_PARITY_URL}")
fi
if [[ -n "${LIVE_TOKEN}" ]]; then
  AUDIT_ARGS+=("--token" "${LIVE_TOKEN}")
fi
if [[ -n "${LIVE_TOKEN_FILE}" ]]; then
  AUDIT_ARGS+=("--token-file" "${LIVE_TOKEN_FILE}")
fi

if ! node "${REPO_ROOT}/scripts/lib/static-audit.mjs" --json ${AUDIT_ARGS[@]+"${AUDIT_ARGS[@]}"} > "${STAGE1_JSON}"; then
  S1_FAILED=1
  node -e '
const fs = require("fs");
try {
  const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  for (const f of r.failures || []) {
    console.error("  - [" + f.stage + "] " + f.message + (f.detail ? " :: " + f.detail : ""));
  }
} catch (err) {
  console.error("[stage-1] static-audit failed:", err.message);
}
' "${STAGE1_JSON}" >&2
fi

# Independent harness-owned XSS/CSP security invariants (runs independently of app.test.mjs)
if ! node "${REPO_ROOT}/scripts/lib/security-invariants.mjs" --json > "${STAGE1_SEC_JSON}"; then
  S1_FAILED=1
  node -e '
const fs = require("fs");
try {
  const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  for (const f of r.failures || []) {
    console.error("  - [security-invariants:" + f.id + "] " + f.message + (f.detail ? " :: " + f.detail : ""));
  }
} catch (err) {
  console.error("[stage-1] security-invariants failed:", err.message);
}
' "${STAGE1_SEC_JSON}" >&2
fi

# Deterministic universal custom scrollbar lint across PWA & prototypes
if ! node "${REPO_ROOT}/scripts/lint-scrollbars.mjs" --json > "${STAGE1_SCROLL_JSON}"; then
  S1_FAILED=1
  node -e '
const fs = require("fs");
try {
  const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  for (const f of r.failures || []) {
    console.error("  - [lint-scrollbars:" + f.rule + "] " + f.file + " :: " + f.message);
  }
} catch (err) {
  console.error("[stage-1] lint-scrollbars failed:", err.message);
}
' "${STAGE1_SCROLL_JSON}" >&2
fi

if [[ "${S1_FAILED}" -ne 0 ]]; then
  exit 1
fi

node -e '
const fs = require("fs");
const r = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const sec = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const scr = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const s = r.checks;
console.log("[stage-1] JS syntax: " + (s.jsSyntax?.passed ?? 0) + "/" + (s.jsSyntax?.total ?? 0) + " files clean");
console.log("[stage-1] Asset integrity: " + (s.assetIntegrity?.count ?? 0) + " assets verified on disk & embedded in web_server.zig");
console.log("[stage-1] CSS sanity: " + (s.cssSanity || []).map((c) => c.file + " (" + c.ruleBlocks + " blocks)").join(", "));
console.log("[stage-1] Exact test retention (vs " + (s.testRetention?.baselineRef ?? "HEAD") + "): JS=" + (s.testRetention?.js?.retainedCount ?? 0) + "/" + (s.testRetention?.js?.baselineCount ?? 0) + " (total " + (s.testRetention?.js?.currentCount ?? 0) + ", missing=" + (s.testRetention?.js?.missingCount ?? 0) + "), Zig=" + (s.testRetention?.zig?.retainedCount ?? 0) + "/" + (s.testRetention?.zig?.baselineCount ?? 0) + " (total " + (s.testRetention?.zig?.currentCount ?? 0) + ", missing=" + (s.testRetention?.zig?.missingCount ?? 0) + "), SkipZigTest=" + (s.antiCheat?.zigSkipTotal ?? 0) + "/" + (s.antiCheat?.zigSkipCeiling ?? 0) + " (assistant=" + (s.antiCheat?.zigSkipAssistant ?? 0) + ")");
console.log("[stage-1] Cross-layer API wiring: " + (s.apiWiring?.wiredCount ?? 0) + " frontend-wired + " + (s.apiWiring?.serverOnlyCount ?? 0) + " server-only = " + (s.apiWiring?.totalZigRoutes ?? 0) + " Zig routes (orphaned=" + (s.apiWiring?.orphanedCount ?? 0) + ")");
console.log("[stage-1] DOM ID wiring: " + (s.domWiring?.referencedCount ?? 0) + "/" + (s.domWiring?.totalIds ?? 0) + " referenced (newDead=" + (s.domWiring?.deadNewCount ?? 0) + ", legacyDebt=" + (s.domWiring?.legacyDebtCount ?? 0) + ")");
console.log("[stage-1] No-prompt-hack invariant: violations=" + (s.noPromptHack?.violationCount ?? 0) + " (legacyDebt=" + (s.noPromptHack?.legacyDebtCount ?? 0) + ")");
if (s.liveProxyParity) {
  console.log("[stage-1] Live-proxy parity (" + s.liveProxyParity.liveUrl + "): " + (s.liveProxyParity.checkedCount - s.liveProxyParity.mismatchCount) + "/" + s.liveProxyParity.checkedCount + " SHA-256 matched");
}
console.log("[stage-1] Security invariants: " + (sec.passedCount ?? 0) + "/" + (sec.total ?? 0) + " passed (independent harness)");
console.log("[stage-1] Scrollbar lint: " + (scr.checkedFiles?.length ?? 0) + " stylesheets verified (universal custom scrollbars intact)");
console.log("[stage-1] JS unit tests: " + (s.jsUnitTests?.pass ?? 0) + "/" + (s.jsUnitTests?.total ?? 0) + " passed (skipped=" + (s.jsUnitTests?.skipped ?? "?") + ", " + (s.jsUnitTests?.durationMs ?? 0) + "ms)");
console.log("[stage-1] PASS");
' "${STAGE1_JSON}" "${STAGE1_SEC_JSON}" "${STAGE1_SCROLL_JSON}"
S1_END="$(now_ms)"
STAGE1_MS=$((S1_END - S1_START))
echo "[stage-1] Completed in ${STAGE1_MS}ms"

if [[ "${MODE}" == "fast" ]]; then
  TOTAL_MS=$(($(now_ms) - GATE_START_MS))
  if [[ -n "${REPORT_PATH}" ]]; then
    mkdir -p "$(dirname "${REPORT_PATH}")"
    node -e '
const fs = require("fs");
const stage1 = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const securityInvariants = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const report = {
  passed: true,
  mode: "fast",
  timestamp: new Date().toISOString(),
  durationMs: Number(process.argv[3]),
  gitSha: process.argv[4],
  timingsMs: { stage1: Number(process.argv[5]) },
  stage1,
  securityInvariants
};
fs.writeFileSync(process.argv[6], JSON.stringify(report, null, 2) + "\n", "utf8");
' "${STAGE1_JSON}" "${STAGE1_SEC_JSON}" "${TOTAL_MS}" "$(git rev-parse HEAD 2>/dev/null || echo unknown)" "${STAGE1_MS}" "${REPORT_PATH}"
  fi
  echo ""
  echo "================================================================"
  echo " FACTORY GATE (--fast) PASSED in ${TOTAL_MS}ms"
  echo "================================================================"
  exit 0
fi

# ------------------------------------------------------------------
# Stage 2: Mandatory Zig Repo Gates (lint-check, build, test)
# ------------------------------------------------------------------
echo ""
echo ">>> Stage 2: Mandatory Zig Build, Lint-Check & Unit Tests"

echo "[stage-2] Running: zig build lint-check"
S2_LINT_START="$(now_ms)"
zig build lint-check
S2_LINT_END="$(now_ms)"
STAGE2_LINT_MS=$((S2_LINT_END - S2_LINT_START))
echo "[stage-2] zig build lint-check PASS (${STAGE2_LINT_MS}ms)"

echo "[stage-2] Running: zig build"
S2_BUILD_START="$(now_ms)"
zig build
S2_BUILD_END="$(now_ms)"
STAGE2_BUILD_MS=$((S2_BUILD_END - S2_BUILD_START))
if [[ ! -x "${REPO_ROOT}/zig-out/bin/simplex-agent" ]]; then
  echo "[stage-2] FAILED: zig-out/bin/simplex-agent not found or not executable" >&2
  exit 1
fi
echo "[stage-2] zig build PASS (${STAGE2_BUILD_MS}ms)"

echo "[stage-2] Running: zig build test --summary all"
S2_TEST_START="$(now_ms)"
ZIG_TEST_LOG="${TMP_GATE_DIR}/zig-test.log"
if ! zig build test --summary all > "${ZIG_TEST_LOG}" 2>&1; then
  cat "${ZIG_TEST_LOG}" >&2
  exit 1
fi
S2_TEST_END="$(now_ms)"
STAGE2_TEST_MS=$((S2_TEST_END - S2_TEST_START))

ZIG_TEST_JSON="${TMP_GATE_DIR}/zig-test.json"
node -e '
const fs = require("fs");
const log = fs.readFileSync(process.argv[1], "utf8");
const summaryMatch = log.match(/Build Summary:\s+(\d+)\/(\d+)\s+steps succeeded(?:;\s+(\d+)\/(\d+)\s+tests passed(?:\s+\((\d+)\s+skipped\))?)?/);
if (!summaryMatch) {
  console.error("[stage-2] FAILED: Could not parse Build Summary from zig build test output");
  console.error(log.slice(-1500));
  process.exit(1);
}
const stepsOk = Number(summaryMatch[1]);
const stepsTotal = Number(summaryMatch[2]);
const testsPassed = summaryMatch[3] !== undefined ? Number(summaryMatch[3]) : null;
const testsTotal = summaryMatch[4] !== undefined ? Number(summaryMatch[4]) : null;
const testsSkipped = summaryMatch[5] !== undefined ? Number(summaryMatch[5]) : 0;

if (stepsOk !== stepsTotal || stepsTotal < 14) {
  console.error("[stage-2] FAILED: Zig build steps incomplete (" + stepsOk + "/" + stepsTotal + ")");
  process.exit(1);
}
const MIN_APP_ZIG_TESTS = 937;
const MAX_ZIG_SKIPS = 2;
const appSuiteMatch = log.match(/run test simplex-agent-tests\s+(?:(cached)|(\d+)\s+pass(?:,\s+(\d+)\s+skip)?\s+\((\d+)\s+total\))/);
const appSuiteCached = Boolean(appSuiteMatch && appSuiteMatch[1] === "cached");
const appSuitePassed = appSuiteMatch && appSuiteMatch[2] !== undefined ? Number(appSuiteMatch[2]) : null;
const appSuiteSkipped = appSuiteMatch && appSuiteMatch[3] !== undefined ? Number(appSuiteMatch[3]) : 0;

if (appSuitePassed !== null && appSuitePassed < MIN_APP_ZIG_TESTS) {
  console.error("[stage-2] FAILED: simplex-agent-tests pass count dropped below floor: " + appSuitePassed + " < " + MIN_APP_ZIG_TESTS);
  process.exit(1);
}
if (testsPassed !== null) {
  if (testsSkipped > MAX_ZIG_SKIPS || appSuiteSkipped > MAX_ZIG_SKIPS) {
    console.error("[stage-2] FAILED: Executed Zig skipped tests exceeded ceiling: " + Math.max(testsSkipped, appSuiteSkipped) + " > " + MAX_ZIG_SKIPS);
    process.exit(1);
  }
  if (testsPassed + testsSkipped !== testsTotal) {
    console.error("[stage-2] FAILED: Zig test failure detected (" + testsPassed + " passed, " + testsSkipped + " skipped, " + testsTotal + " total)");
    process.exit(1);
  }
}
const result = {
  stepsSucceeded: stepsOk,
  stepsTotal,
  cached: testsPassed === null,
  appSuiteCached,
  appSuitePassed,
  testsPassed,
  testsTotal,
  testsSkipped,
  appSuiteFloor: MIN_APP_ZIG_TESTS,
  maxSkips: MAX_ZIG_SKIPS
};
fs.writeFileSync(process.argv[2], JSON.stringify(result, null, 2) + "\n", "utf8");
console.log("[stage-2] zig build test PASS: steps=" + stepsOk + "/" + stepsTotal + (testsPassed !== null ? (", tests=" + testsPassed + "/" + testsTotal + " (skipped=" + testsSkipped + ")") : " (cached, static floor verified in Stage 1)"));
' "${ZIG_TEST_LOG}" "${ZIG_TEST_JSON}"
echo "[stage-2] Completed in $((STAGE2_LINT_MS + STAGE2_BUILD_MS + STAGE2_TEST_MS))ms"

# ------------------------------------------------------------------
# Stage 3: Real Chromium E2E Smoke, Security, Resilience & A11y Gate
# ------------------------------------------------------------------
echo ""
echo ">>> Stage 3: Real Chromium E2E Smoke, Security, A11y & Resilience Gate"
S3_START="$(now_ms)"
E2E_REPORT_TMP="${TMP_GATE_DIR}/stage3.json"
if ! node "${REPO_ROOT}/scripts/e2e-pwa-smoke.mjs" \
  --binary "${REPO_ROOT}/zig-out/bin/simplex-agent" \
  --report "${E2E_REPORT_TMP}" \
  ${E2E_ARGS[@]+"${E2E_ARGS[@]}"}; then
  if [[ -n "${REPORT_PATH}" ]]; then
    mkdir -p "$(dirname "${REPORT_PATH}")"
    if [[ -f "${TMP_GATE_DIR}/daemon.stderr.log" ]]; then
      cp "${TMP_GATE_DIR}/daemon.stderr.log" "$(dirname "${REPORT_PATH}")/daemon.stderr.log"
      echo "[factory-gate] Preserved daemon stderr log to $(dirname "${REPORT_PATH}")/daemon.stderr.log" >&2
    fi
    if [[ -f "${E2E_REPORT_TMP}" ]]; then
      cp "${E2E_REPORT_TMP}" "${REPORT_PATH}"
      echo "[factory-gate] Failed Stage 3 diagnostic report written to ${REPORT_PATH}" >&2
    fi
  fi
  exit 1
fi
S3_END="$(now_ms)"
STAGE3_MS=$((S3_END - S3_START))
echo "[stage-3] Completed in ${STAGE3_MS}ms"

TOTAL_MS=$(($(now_ms) - GATE_START_MS))
BINARY_SHA256="$(node -e 'const c=require("crypto"),f=require("fs");console.log(c.createHash("sha256").update(f.readFileSync(process.argv[1])).digest("hex"));' "${REPO_ROOT}/zig-out/bin/simplex-agent")"
GIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"

if [[ -n "${REPORT_PATH}" ]]; then
  mkdir -p "$(dirname "${REPORT_PATH}")"
  node -e '
const fs = require("fs");
const stage1 = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const securityInvariants = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const stage2Test = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const stage3 = JSON.parse(fs.readFileSync(process.argv[4], "utf8"));
const report = {
  passed: Boolean(stage1.passed && securityInvariants.passed && stage3.passed),
  mode: "full",
  timestamp: new Date().toISOString(),
  durationMs: Number(process.argv[5]),
  gitSha: process.argv[6],
  binaryPath: "zig-out/bin/simplex-agent",
  binarySha256: process.argv[7],
  timingsMs: {
    stage1: Number(process.argv[8]),
    stage2Lint: Number(process.argv[9]),
    stage2Build: Number(process.argv[10]),
    stage2Test: Number(process.argv[11]),
    stage3E2e: Number(process.argv[12])
  },
  stage1,
  securityInvariants,
  stage2: { lintCheck: true, build: true, test: stage2Test },
  stage3
};
fs.writeFileSync(process.argv[13], JSON.stringify(report, null, 2) + "\n", "utf8");
' "${STAGE1_JSON}" "${STAGE1_SEC_JSON}" "${ZIG_TEST_JSON}" "${E2E_REPORT_TMP}" "${TOTAL_MS}" "${GIT_SHA}" "${BINARY_SHA256}" \
  "${STAGE1_MS}" "${STAGE2_LINT_MS}" "${STAGE2_BUILD_MS}" "${STAGE2_TEST_MS}" "${STAGE3_MS}" "${REPORT_PATH}"
  echo "[factory-gate] Unified verification report written to ${REPORT_PATH}"
fi

echo ""
echo "================================================================"
echo " FACTORY GATE (--full) PASSED in ${TOTAL_MS}ms"
echo "   Stage 1 (Static/Assets/Anti-cheat/JS): ${STAGE1_MS}ms"
echo "   Stage 2 (Zig lint/build/test):         $((STAGE2_LINT_MS + STAGE2_BUILD_MS + STAGE2_TEST_MS))ms"
echo "   Stage 3 (Real Chromium E2E):           ${STAGE3_MS}ms"
echo "   Binary SHA256:                         ${BINARY_SHA256}"
echo "================================================================"
