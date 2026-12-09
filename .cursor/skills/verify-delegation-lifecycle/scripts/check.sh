#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL_DIR="${SCRIPT_DIR}/../model"
SPEC="${1:-${MODEL_DIR}/DelegationLifecycle.tla}"
CFG="${2:-${MODEL_DIR}/DelegationLifecycle.cfg}"

TLA_VERSION="1.7.4"
TLA_URL="https://github.com/tlaplus/tlaplus/releases/download/v${TLA_VERSION}/tla2tools.jar"
TLA_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

JAVA_BIN="${JAVA:-$(command -v java || true)}"
if [ -z "${JAVA_BIN}" ]; then
  echo "error: Java 11+ is required to run TLC (set JAVA or install openjdk)" >&2
  exit 2
fi

if [ -n "${TLA2TOOLS:-}" ]; then
  JAR="${TLA2TOOLS}"
else
  CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/simplex-formal"
  JAR="${CACHE_DIR}/tla2tools-${TLA_VERSION}.jar"
  if [ ! -f "${JAR}" ]; then
    mkdir -p "${CACHE_DIR}"
    TMP="${JAR}.tmp.$$"
    trap 'rm -f "${TMP}"' EXIT
    echo "Downloading tla2tools.jar v${TLA_VERSION}..." >&2
    curl -fsSL -o "${TMP}" "${TLA_URL}"
    if command -v shasum >/dev/null 2>&1; then
      ACTUAL="$(shasum -a 256 "${TMP}" | awk '{print $1}')"
    else
      ACTUAL="$(sha256sum "${TMP}" | awk '{print $1}')"
    fi
    if [ "${ACTUAL}" != "${TLA_SHA256}" ]; then
      echo "error: SHA-256 mismatch for tla2tools.jar: got ${ACTUAL}, expected ${TLA_SHA256}" >&2
      exit 2
    fi
    mv "${TMP}" "${JAR}"
    trap - EXIT
  fi
fi

META_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tlc-delegation-XXXXXX")"
trap 'rm -rf "${META_DIR}"' EXIT

exec "${JAVA_BIN}" -XX:+UseParallelGC -cp "${JAR}" tlc2.TLC \
  -workers 1 \
  -cleanup \
  -metadir "${META_DIR}" \
  -config "${CFG}" \
  "${SPEC}"
