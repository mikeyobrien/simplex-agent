#!/usr/bin/env bash
set -euo pipefail

case "${GITHUB_EVENT_NAME:-}" in
  pull_request) baseline="${PR_BASE_SHA:-}" ;;
  push)
    baseline="${PUSH_BEFORE_SHA:-}"
    if [[ "$baseline" == 0000000000000000000000000000000000000000 ]]; then
      echo "Initial push has no previous commit; establishing retention at the pushed SHA." >&2
      baseline="${GITHUB_SHA:-}"
    fi
    ;;
  *)
    echo "Unsupported retention baseline event: ${GITHUB_EVENT_NAME:-missing}" >&2
    exit 1
    ;;
esac

if [[ ! "$baseline" =~ ^[0-9a-f]{40}$ || "$baseline" =~ ^0+$ ]]; then
  echo "Missing or invalid test retention baseline SHA for $GITHUB_EVENT_NAME" >&2
  exit 1
fi

echo "Test retention baseline ($GITHUB_EVENT_NAME): $baseline" >&2
if ! git cat-file -e "$baseline^{commit}" 2>/dev/null; then
  if ! git fetch --no-tags --depth=1 origin "$baseline" ||
      ! git cat-file -e "$baseline^{commit}"; then
    echo "Unable to fetch test retention baseline commit $baseline from origin" >&2
    exit 1
  fi
fi
echo "$baseline"
