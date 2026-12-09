# Loop Guard

## Context

Simplex dropped a fixed interactive step cap so long productive turns (often 50–150 model calls) are not cut short. Unbounded `codemode` still fails in doom loops. Terminal-Bench 2.1 traces on `inkling-2-mini`:

| Task | Pattern |
| --- | --- |
| `bn-fit-modify` | Hundreds of identical `python3 -c` repeats until context overflow |
| `build-pmars` | Oscillating `sed` + long JS-error streaks |

## Design goals

1. No fixed step cap by default in interactive TUI.
2. Catch 1-cycle repeats and 2-cycle oscillations early; nudge before abort.
3. Zero false positives when the call stays identical but **outcomes change** (polling).
4. Optional `--max-steps` / `SIMPLEX_MAX_STEPS` for headless/eval.
5. Allocation-free fixed ring buffer.

## Implementation (do not restate thresholds here)

Behavior and thresholds live as `pub const` fields on `LoopGuard` in [`src/agent/turn_policy.zig`](../src/agent/turn_policy.zig), driven from `ActiveTurn.runLoop` in [`src/agent/turn_worker.zig`](../src/agent/turn_worker.zig).

- `hashCall` / `hashOutcome(failed, output)` fingerprint steps; **output is part of the outcome hash**.
- `recordInvalidCall` counts a call rejected before it runs (unknown tool, batched calls, or codemode arguments that fail `parseCodemodeArguments`) toward both the JS-error streak and `consecutive_invalid_calls`, which swaps in the `[loop-guard]` invalid-call nudge. A background worker runs every call in a reply, so it stops on a rejected call only when that call opens a reply; the model has then seen the earlier rejections.
- `recordTruncatedReply` counts replies whose tool call was cut off at the output token limit (`stop_reason == .max_tokens`). These never run and do not touch the invalid-call or JS-error streaks. Any whole tool call resets the streak, so a model writing in chunks between cut-off replies is not stopped.
- Inbox/user steering calls `loop_guard.reset()`.
- ACP mode is out of scope (remote agent owns its loop).

Unit and TurnWorker tests under those modules are the source of truth for nudge/abort/polling/JS-streak/invalid-call/truncation/`--max-steps` behavior. If this doc and the consts disagree, fix the doc.

## Non-goals

Semantic/embedding similarity detection; auto-compaction (orthogonal).
