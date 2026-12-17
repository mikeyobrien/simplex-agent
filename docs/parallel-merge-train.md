# Parallel Merge-Train & Semantic Regression Playbook

Operator runbook for converging N parallel agent worktrees onto `main` with zero silent regressions, zero count-floor gaming, zero cross-layer wiring drift, and zero half-binary / half-disk franken-UI leaks.

---

## 1. Failure Modes Permanently Eliminated

| Failure Mode | Old Blind Spot | Enforced Invariant |
|---|---|---|
| **1m57s fork-before-snapshot race** | Stale branch overwrites newer tests/code while padding count above `MIN_JS_TESTS` | Exact **test-name retention** (`file::testName`) diffed against `--baseline` + fork-skew telemetry (`commitsBehindBase`, `secondsBehindBase`) |
| **Sneaky conflict resolution (`-s ours` / clobber)** | Clean git merge after manual conflict resolution silently drops Branch A's exported function or `/api/*` caller | Cumulative & order-independent **exported symbol** (ES/UMD + Zig `pub fn`) and **frontend API caller** retention deltas |
| **Orphaned Zig routes (`GET /api/skills`)** | Backend route compiles & tests green while frontend caller disappears | Auto-extracted Zig `/api/*` routes in `src/assistant/web_server.zig` must have a live frontend caller or explicit `SERVER_ONLY_API_ALLOWLIST` entry |
| **Dead HTML IDs (`#composerElementChips`)** | Rotting DOM nodes left behind in `index.html` after feature removal | Auto-extracted `id="..."` audit with monotonic baseline ratchet (zero new dead IDs; `--strict-dom-ids` for zero-debt) |
| **Client-side prompt hacks & busy interception** | Re-introducing `[Mode:` / `[Context]` prompt prefixes or `store.turn.busy` submit queues | Static architectural invariant banning `[Mode:`, new `[Context]`, and `turn.busy` inside composer submit handlers |
| **Half-binary / half-disk franken-UI** | Live dev-hot-reload proxy or stale binary serves outdated assets while E2E only checks HTTP 200 | Byte-for-byte **SHA-256 asset parity** audit (`--url` / `--live-url`) across every embedded asset vs `src/assistant/web_assets/` |

---

## 2. File-Disjoint Worktree Partitioning (Before Coding)

When fanning out N parallel tracks (e.g., 5 state-machine refactor worktrees), assign **disjoint file ownership** up front:

1. **One worktree per track**, forked from the exact same pinned `main` SHA:
   ```bash
   git fetch origin
   BASE_SHA="$(git rev-parse main)"
   git worktree add -b track/1-router .worktrees/track-1 "$BASE_SHA"
   git worktree add -b track/2-store  .worktrees/track-2 "$BASE_SHA"
   ```
2. **Never let two tracks edit the same hotspot file** (`app.js`, `index.html`, `web_server.zig`) unless one track explicitly owns the integration seam and all other tracks land pure new modules + unit tests.
3. **Verify disjointness early** before writing integration commits:
   ```bash
   node scripts/merge-train.mjs \
     --base main \
     --branches track/1-router,track/2-store,track/3-skills \
     --require-disjoint
   ```
   If two tracks touch the same file, `disjointness.overlaps` reports every colliding path and owning branches immediately—before any merge touches `main`.

---

## 3. Speculative Merge-Train Validation

Run `scripts/merge-train.mjs` to validate N branches sequentially in a **throwaway detached git worktree** (`os.tmpdir()`). It **never** mutates `main`, your active worktree, or production paths (verified by asserting `baseShaBefore === baseShaAfter`).

```bash
# Fast speculative merge-train (<5s per branch) + machine-verifiable JSON verdict
node scripts/merge-train.mjs \
  --base main \
  --branches track/1,track/2,track/3,track/4,track/5 \
  --fast \
  --report /tmp/merge-train-verdict.json
```

### What Each Merge Step Proves
For every branch `B_i` in order:
1. **Isolated 3-way merge** (`git merge --no-ff`): On conflict, extracts every `<<<<<<< ... ======= ... >>>>>>>` hunk (`file`, `startLine`, `endLine`, `oursPreview`, `theirsPreview`), aborts cleanly, and fails before touching `main`.
2. **Fork-skew telemetry**: Reports `mergeBaseSha`, `commitsBehindBase`, and `secondsBehindBase`.
3. **Cumulative semantic retention** against `base ∪ B_1..B_{i-1}` (plus order-independent survival checks across overlapping/ancestor branches):
   - Zero deleted or renamed JS or Zig tests (unless explicitly justified with `--allow-removed-test`).
   - Zero deleted exported JS functions/classes/consts/UMD exports or Zig `pub fn` symbols (unless explicitly justified with `--allow-removed-symbol`).
   - Zero dropped frontend `/api/*` callers and zero orphaned Zig `/api/*` routes.
   - Zero new dead unreferenced `id="..."` attributes in `index.html`.
   - Zero `[Mode:` / new `[Context]` wrappers or `store.turn.busy` submit interception.
4. **Factory Gate execution**: Runs `scripts/factory-gate.sh --fast` (or `--full`) on the speculatively merged worktree pinned to `--baseline <baseSha>`.

### Intentional Removal Governance
Deleting or renaming a test is never silent. To intentionally retire a test, pass an auditable CLI override (recorded verbatim in the verdict JSON):
```bash
node scripts/merge-train.mjs \
  --base main \
  --branches track/cleanup \
  --allow-removed-test "src/assistant/web_assets/app.test.mjs::legacy mode test name"
```
Matches exact `file::testName`, exact `testName`, or `re:<regex>`.

---

## 4. Semantic Audit & Strict Zero-Debt Mode

Run Stage 1 directly on any working tree against a pinned baseline ref:

```bash
# Standard fast factory gate (pinned to HEAD or explicit baseline ref)
./scripts/factory-gate.sh --fast --baseline main

# Zero-debt strict mode (fails even on pre-existing legacy DOM ID / [Context] debt)
./scripts/factory-gate.sh --fast --baseline main --strict-wiring

# Direct JSON audit output
node scripts/lib/static-audit.mjs --baseline main --json
```

### Ratchet Rules
- **Tests**: Every baseline JS & Zig test name must remain present AND every declared JS test must execute and pass in TAP output (`ok N - <exact name>`).
- **API routes**: Every Zig `/api/*` route in `src/assistant/web_server.zig` must either be called in non-test `src/assistant/web_assets/` JS or listed with justification in `SERVER_ONLY_API_ALLOWLIST` in `scripts/lib/semantic-extract.mjs`.
- **Legacy debt ratchet**: Pre-existing debt (`LEGACY_DEAD_DOM_IDS`, `LEGACY_CONTEXT_PREFIX_FILES`) is only tolerated when already present at `--baseline`. The instant a cleanup PR removes a legacy item from `main`, any future branch that re-introduces it fails hard automatically.

---

## 5. Live-Proxy Parity & Full Factory Gate

Before promoting a release (or when developing behind a hot-reload asset proxy), verify byte-for-byte SHA-256 parity between every embedded asset on disk and what the HTTP server actually serves:

```bash
# Fast merge-train + live dev-hot-reload proxy SHA-256 parity
node scripts/merge-train.mjs \
  --base main \
  --branches track/1,track/2 \
  --fast \
  --url http://127.0.0.1:4190 \
  --token-file ~/.simplex/assistant/web.token

# Full 3-stage factory gate (Static/Semantic + Zig lint/build/test + Real Chromium E2E + Live Parity)
./scripts/factory-gate.sh --full \
  --baseline main \
  --url http://127.0.0.1:4190 \
  --token-file ~/.simplex/assistant/web.token \
  --report /tmp/factory-gate-full.json
```

If even 1 byte of `index.html`, `app.js`, `app.css`, `ade/*.js`, `sw.js`, or `terminal/*` served by `--url` diverges from disk, Stage 1 aborts immediately with `live_proxy_asset_mismatch` showing both SHA-256 digests and byte lengths.

---

## 6. Converging Onto `main` & Zero-Bypass Promotion

Only after `scripts/merge-train.mjs` emits `"verdict": "PASS"` (exit code `0`):

1. **Merge branches into `main` in the exact verified order** (or fast-forward from an integration branch created in that exact order):
   ```bash
   git checkout main
   for b in track/1 track/2 track/3; do
     git merge --no-ff "$b"
   done
   ```
2. **Run the full 3-stage factory gate on `main`** and save the signed-by-SHA256 JSON report:
   ```bash
   ./scripts/factory-gate.sh --full --report /tmp/factory-gate-report.json
   ```
3. **Promote atomically with zero bypass** via `scripts/promote-release.sh`:
   ```bash
   # Dry-run first (verifies report passed=true, mode=full, binarySha256 match, age <= 6h)
   ./scripts/promote-release.sh \
     --verified-report /tmp/factory-gate-report.json \
     --dry-run

   # Live atomic promotion (versioned dir -> POSIX mv -Tf symlink swap -> restart -> health probe -> auto-rollback on failure)
   ./scripts/promote-release.sh \
     --verified-report /tmp/factory-gate-report.json \
     --health-token-file ~/.simplex/assistant/web.token
   ```

`promote-release.sh` refuses any report that did not run `--full`, whose `binarySha256` does not match `./zig-out/bin/simplex-agent`, or that is older than 6 hours—and automatically rolls back the symlink and restarts the service if the post-restart health probe fails.

---

## 7. Self-Test the Harness (Adversarial Skeptic Suite)

Run the deterministic throwaway-repo adversarial test suite whenever modifying any gate or merge-train script:

```bash
node --test scripts/merge-train.test.mjs
npm run lint
npm run format:check
./scripts/factory-gate.sh --fast
```
