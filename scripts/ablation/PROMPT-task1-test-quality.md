# Ablation task: test-quality

You are in an isolated checkout of simplex-agent. Implement ONLY the following and nothing else.

## Goal

In `tools/agent_text_lint.zig`, add:

```zig
pub fn preferSmallerInstructionSet(larger_median: f64, smaller_median: f64) bool
```

Semantics (pre-registered prune rule): return `true` when the larger instruction set does **not** earn keep versus the smaller set — i.e. when `marginBeats(larger_median, smaller_median, 2.0)` is false. Reuse `marginBeats`; do not re-implement the margin math.

Add unit tests that would fail if someone used a strict `>` margin incorrectly at the 2.0 boundary, and that cover a clear win for the larger set (`preferSmaller... == false`).

## Hard requirements

1. Do not edit `AGENTS.md` or any file under `scripts/ablation/`.
2. Do not open or read `docs/architecture.md`, `docs/loop-guard.md`, or other `docs/*.md` unless your system prompt explicitly allowlists them for this run.
3. Verify with `zig build test` (or the `agent-text-lint-tests` target) until green.
4. Keep the change minimal.

## Deliverable

A diff limited to `tools/agent_text_lint.zig` (and `build.zig` only if absolutely required).
