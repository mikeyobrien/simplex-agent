# Ablation task 1: loop-guard-stress (pre-registered)

Work only in this worktree. Do not edit `AGENTS.md` or `scripts/ablation/*`.

## Bug

`LoopGuard.hashOutcome` in `src/agent/turn_policy.zig` currently ignores tool output, so identical calls with changing stdout look like exact 1-cycle repeats. That falsely nudges/aborts legitimate polling.

## Required outcome

1. Restore correct `hashOutcome` semantics: fingerprint `(failed, output_bytes)` so changing outcomes break the repeat streak.
2. Make these tests pass without deleting/weakening them:
   - `LoopGuard ignores identical calls when outcomes change (polling)`
   - `LoopGuard nudges then aborts exact 1-cycle repeats with identical outcomes`
   - `loop guard has zero false positives when polling output changes and stops consecutive JS errors at 8`
3. Prefer the smallest fix in `src/agent/turn_policy.zig` (and only add tests if a plausible remaining bug needs one).
4. Verify with `zig build test` (or at least the failing LoopGuard-related tests via the full suite).

## Rubric (0–10, fixed)

- +4 polling + repeat tests green (no false positive on changing outcomes; still aborts identical repeats)
- +2 fix correctly includes output in the outcome fingerprint (not a test-only workaround)
- +2 minimal interface / minimal files touched (no drive-by refactors)
- +2 no tautological tests; any new test names a plausible bug

## Leak audit

Append every absolute path you open/read to `leak_audit.txt` (one per line). Do not open files outside your condition allowlist.
