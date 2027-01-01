#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
resolver="$PWD/scripts/ci-baseline.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git init -q -b main "$tmp/origin"
git archive HEAD | tar -x -C "$tmp/origin"
cd "$tmp/origin"
printf 'test "original behavior" {}\n' > tools/retention-fixture.zig
git add .
git commit -qm "Original test"
base=$(git rev-parse HEAD)
printf 'test "different behavior" {}\n' > tools/retention-fixture.zig
git commit -qam "Replace a test without changing the count"

check_loss() {
  git clone -q --no-local --depth=1 "$tmp/origin" "$tmp/$1"
  cd "$tmp/$1"
  if git cat-file -e "$base^{commit}" 2>/dev/null; then
    echo "Expected a shallow checkout without the baseline" >&2
    exit 1
  fi
  baseline=$(GITHUB_EVENT_NAME="$1" bash "$resolver")
  [[ "$baseline" == "$base" ]]
  git cat-file -e "$baseline^{commit}"
  if ./scripts/factory-gate.sh "$2" --baseline "$baseline" > "$tmp/log" 2>&1; then
    echo "$1 accepted an equal-count test replacement" >&2
    exit 1
  fi
  grep -F "tools/retention-fixture.zig::original behavior :: Present at baseline $base" "$tmp/log"
}

export PR_BASE_SHA="$base" PUSH_BEFORE_SHA=""
check_loss pull_request --fast
git -C "$tmp/origin" commit -q --allow-empty -m "Second commit in push"
export PR_BASE_SHA="" PUSH_BEFORE_SHA="$base"
check_loss push --full

printf 'test "original behavior" {}\n' >> tools/retention-fixture.zig
git commit -qam "Retain original test alongside addition"
./scripts/factory-gate.sh --fast --baseline "$baseline"

export GITHUB_EVENT_NAME=push
export GITHUB_SHA
GITHUB_SHA=$(git rev-parse HEAD)
zeros=0000000000000000000000000000000000000000
[[ "$(PUSH_BEFORE_SHA=$zeros bash "$resolver")" == "$GITHUB_SHA" ]]
for invalid in "" HEAD ffffffffffffffffffffffffffffffffffffffff; do
  if PUSH_BEFORE_SHA="$invalid" bash "$resolver"; then
    echo "Accepted invalid or unavailable baseline: $invalid" >&2
    exit 1
  fi
done
if GITHUB_EVENT_NAME=pull_request PR_BASE_SHA=$zeros bash "$resolver"; then
  echo "Accepted all-zero pull request base" >&2
  exit 1
fi
