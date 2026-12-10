---
name: verify-delegation-lifecycle
description: "Formally model-check Simplex Assistant's delegation lifecycle, steering/revision handshake, ready-handoff clearing, and stale-contact sweep across src/assistant/store.zig and src/assistant/runner.zig using TLA+ (TLC). Use before or after modifying Store job state transitions, AssistantRunner worker claiming/cancellation/completion, or foreground steer/answer/cancel/ready-report paths."
---

# Verify Assistant Delegation Lifecycle (TLA+)

This skill runs a TLA+ model check (TLC, `tla2tools.jar` v1.7.4) over the concurrent state machine shared by `Store` (`src/assistant/store.zig`) and `AssistantRunner` (`src/assistant/runner.zig`) for Simplex Assistant delegations.

Read every TLC result with the pstack `/statechart` skill against:

- Spec: `.cursor/skills/verify-delegation-lifecycle/model/DelegationLifecycle.tla`
- Config: `.cursor/skills/verify-delegation-lifecycle/model/DelegationLifecycle.cfg`
- View: `.cursor/skills/verify-delegation-lifecycle/model/DelegationLifecycle.view.mjs`

`/statechart` reports each invariant violation as its shortest path in plain words, and draws the state transition chart when all checks pass.

## When a change touches verified code

First check whether the current branch touched any covered files since the last confirmed sync commit:

```sh
git diff a78d1dc31029b722abe135d6207c706a4158ee0f..HEAD -- src/assistant/store.zig src/assistant/runner.zig src/tui/app.zig
```

Treat your change as in scope if it edits any function below or introduces a new code path that mutates `JobRecord.state`, `JobRecord.rev`, `JobRecord.ack_rev`, `JobRecord.result`, `JobRecord.announced`, `AssistantRunner.active_jobs`, or a worker's `job_cancel` flag.

### Coverage record

**Sync commit:** `a78d1dc31029b722abe135d6207c706a4158ee0f`

| Model action | Covered Zig code | Indivisible boundary in code |
| --- | --- | --- |
| `Init` | `src/assistant/store.zig` `Store.createJob` (lines 1466–1624) | Initial `.queued` job at `rev = 0`, `ack_rev = 0`, `announced = false`. |
| `WorkerClaim(w)` | `src/assistant/runner.zig` `AssistantRunner.claimWork` (588–601), `canClaimJob` (577–586); `src/assistant/store.zig` `Store.claimNextEligible` / `claimQueued` (2759–2810) | `active_jobs_mutex` + `store.mutex` held across active-slot check, `.queued -> .running`, `ack_rev` update, and slot append. |
| `WorkerCheckCancelOrRev(w)` | `src/assistant/runner.zig` `runWorkSnapshot` (2285–2289, 2337–2346, 2394–2398), `handleProviderAttemptError` (2482–2495), `executeWorkerToolCalls` (2616–2624, 2641–2645), `reconcileCancelledAttempt` (3034–3037); `src/assistant/store.zig` `applyStepOutcome` / `requeueStaleStepLocked` (2898–2958, 2990–3007) | Worker reads `job_cancel` / `isRevCurrent`; calls `reconcileCancelledAttempt` / `applyOutcome(.progress)` so a `.running` job is never stranded. |
| `WorkerGatesCheckCancel(w)` | `src/assistant/runner.zig` `evaluateCompletionGates` (3013–3017), `runAcpAttempt` (2741–2745) | Reads `cancelled.load(.acquire)` BEFORE `store.isRevCurrent`; if cancelled, reconciles through `reconcileCancelledAttempt` and exits. |
| `WorkerAfterGatesCheckRev(w)` | `src/assistant/runner.zig` `evaluateCompletionGates` (3018–3021), `runAcpAttempt` (2746–2749) | Checks `!store.isRevCurrent(snap.id, snap.rev)` AFTER `cancelled.load(.acquire)` and calls `applyOutcome(.progress)` when stale. |
| `WorkerEnterFinish(w)` | `src/assistant/runner.zig` `runWorkSnapshot` (2395, 2405) -> `finishWithEvidence` (3075–3078) | Enters `finishWithEvidence` with `gates.len == 0` after `isRevCurrent` succeeded. |
| `WorkerFinishCheckBeforeEvidence(w)` | `src/assistant/runner.zig` `finishWithEvidence` (3079–3087) | Checks `cancelled.load(.acquire)` -> `reconcileCancelledAttempt` and `!isRevCurrent` -> `applyOutcome(.progress)` before `ctx.inspectEvidence`. |
| `WorkerFinishApply(w)` | `src/assistant/runner.zig` `finishWithEvidence` (3098–3107); `src/assistant/store.zig` `applyStepOutcome(.finish_with_evidence)` / `finishJobLocked` (2898–2933, 3104–3169) | If `cancelled.load(.acquire)` is true, reconciles via `reconcileCancelledAttempt`; otherwise commits `.ready` under `store.mutex` when `rev == captured_rev` or requeues when stale. |
| `WorkerAskQuestion(w)` | `src/assistant/runner.zig` `applyOwnedWorkerOutcome(.question)` (2842–2850); `src/assistant/store.zig` `applyStepOutcome(.question)` / `askQuestionLocked` (2934–2938, 3074–3102) | Single `store.mutex` call committing `.needs_you` or requeuing stale step. |
| `WorkerFail(w)` | `src/assistant/runner.zig` `applyOutcome(.failed)` (2019, 2500, 2630, 2931); `src/assistant/store.zig` `applyStepOutcome(.failed)` (2959–2983) | Single `store.mutex` call committing `.failed` or requeuing stale step. |
| `WorkerUnregister(w)` | `src/assistant/runner.zig` `stepQueued` `defer unregisterActiveJob` (2009, 676–685) | Removes worker slot under `active_jobs_mutex`. |
| `ForegroundSteer` | `src/assistant/runner.zig` `steerJobAtRevisionAs` (717–735), `cancelClosedAttemptsLocked` (1606–1611); `src/assistant/store.zig` `Store.steerAs` / `publishWorkInstruction` (3255–3425) | Holds `active_jobs_mutex` across `store.steerAs` (`rev += 1`, `.running` unchanged, `.ready/.failed/.contact_lost -> .queued`) and setting `cancel_flag = true` on active slots. |
| `DirectStoreSteer` | `src/tui/app.zig` (6343, 8136); `src/assistant/store.zig` `Store.steerAtRevisionAs` / `publishWorkInstruction` (3263–3425) | Holds `store.mutex` only: bumps `rev` without setting `job_cancel`, relying on `Store.applyStepOutcome` to discard/requeue stale worker completions. |
| `ForegroundAnswer` | `src/assistant/runner.zig` `approveJob` (770–794); `src/assistant/store.zig` `answerAtGuard` / `publishWorkInstruction` (3325–3425) | Under `store.mutex`: `.needs_you -> .queued`, `rev += 1`. |
| `ForegroundCancel` | `src/assistant/runner.zig` `cancelJobUpdate` (796–807); `src/assistant/store.zig` `cancelJobUpdate` (2664–2704) | Holds `active_jobs_mutex` across `.failed` + `rev += 1` and `cancelClosedAttemptsLocked`. |
| `SweepStale` | `src/assistant/runner.zig` `sweepStaleJobs` (809–830); `src/assistant/store.zig` `markStaleRunningJobs` (2714–2748) | Holds `active_jobs_mutex` across `markStaleRunningJobs` (`.running -> .contact_lost`, `rev += 1`) and setting `cancel_flag = true` on matching active slots. |
| `ForegroundClaimReady` | `src/assistant/store.zig` `claimReadyHandoff` (3645–3700) | Under `store.mutex`: captures `rev` and sets `announced = true` for a `.ready` job. |
| `ForegroundFinishReadyReport` | `src/assistant/store.zig` `finishReadyReport` (3797–3810) | Under `store.mutex`: transitions `.ready -> .handled` only if `rev == event.rev` and `announced`. |
| `ForegroundDone` | `src/assistant/runner.zig` `doneJob` (747–763); `src/assistant/store.zig` `markHandled` (3442–3455) | Under `store.mutex`: transitions `.ready/.failed/.contact_lost -> .handled`. |

## Properties verified

| Invariant | Promise | Harm if broken |
| --- | --- | --- |
| `SingleActiveWorker` | At most one `AssistantRunner` worker slot runs a given delegation at any time. | Two workers execute concurrently in the same worktree/checkout and race on files, git commits, and store outcomes. |
| `AckNeverExceedsRev` | `JobRecord.ack_rev` never exceeds `JobRecord.rev`. | Revision comparison in `applyStepOutcome` misclassifies current or steered steps as stale or already acknowledged. |
| `NoStaleReadyResult` | Whenever a delegation is `.ready`, its published `result.rev` equals the current `JobRecord.rev`. | A result computed before a user steer silently counts as satisfying the revised scope. |
| `NoStaleReadyReportClear` | `finishReadyReport` only marks a delegation `.handled` for a result matching the current revision. | The foreground thread clears an unread or revised delegation using an outdated ready handoff. |
| `NoStrandedRunningJob` | Whenever `JobRecord.state == .running`, at least one worker slot in `AssistantRunner.active_jobs` still drives it. | The job stays stuck in `.running` with no executor; `claimQueued` skips it and the user's steer hangs until the 10-minute `stale_contact_ms` timeout turns it into `.contact_lost`. |

## Run the check

Run TLC directly with one command (requires Java 11+; first run downloads and SHA-256 verifies `tla2tools.jar` v1.7.4 into `${XDG_CACHE_HOME:-$HOME/.cache}/simplex-formal/tla2tools-1.7.4.jar`, or uses `$TLA2TOOLS` if set):

```sh
.cursor/skills/verify-delegation-lifecycle/scripts/check.sh
```

Then read the result with `/statechart` (pointing it at `model/DelegationLifecycle.tla`, `model/DelegationLifecycle.cfg`, and `model/DelegationLifecycle.view.mjs`) to inspect shortest bug paths in plain words or the full state chart.

## Baseline status

TLC explores 356 distinct states (965 generated, depth 18, `Workers = {w1, w2}`, `MaxRev = 2`, `SYMMETRY WorkerSymmetry`) with **0 errors**:

- **Passing invariants:** `TypeOK`, `SingleActiveWorker`, `AckNeverExceedsRev`, `NoStaleReadyResult`, `NoStaleReadyReportClear`, `NoStrandedRunningJob`.
- **Resolved `NoStrandedRunningJob` findings (originally found at `4f8c12b`):**
  1. **Steer during `finishWithEvidence`:** `finishWithEvidence` now reconciles `cancelled` through `reconcileCancelledAttempt` (and checks `isRevCurrent` before `inspectEvidence`) instead of returning early without calling `applyOutcome`.
  2. **Steer TOCTOU between `isRevCurrent` and `cancelled.load` in `evaluateCompletionGates` and `runAcpAttempt`:** both now check `cancelled.load(.acquire)` (reconciling via `reconcileCancelledAttempt`) *before* `store.isRevCurrent(snap.id, snap.rev)`, matching the store-before-cancel write ordering in `steerJobAtRevisionAs`.
  3. **Delayed `sweepStaleJobs` `cancelActiveJob` hitting a re-claimed worker:** `sweepStaleJobs` now holds `active_jobs_mutex` across `store.markStaleRunningJobs` and cancelling matching active slots, matching `steerJobAtRevisionAs` and `cancelJobUpdate`.

## Judging a failure: real bug vs. modeling error

1. Read the shortest counterexample path with `/statechart`.
2. Replay every step of the counterexample line-by-line against `src/assistant/store.zig` and `src/assistant/runner.zig`.
   - If a step in the trace **cannot happen** in the real Zig code (for example, a mutex actually holds two modeled steps atomically, or a guard in Zig rejects the transition), it is a **modeling error**: fix `DelegationLifecycle.tla` to match the real code and rerun.
   - If **every step can happen** in the real Zig code, it is a **real bug**: write a small scratch Zig unit test exercising that exact step sequence to confirm it live, report the bug in the code's words, and **never weaken an invariant or model action to hide it**.

## Updating the verification for an intended change

1. Edit `model/DelegationLifecycle.tla` (and `model/DelegationLifecycle.view.mjs` if new actions or phases were added) strictly from the new Zig code so each atomic mutex/lockstep boundary still matches the code.
2. Only change an invariant if the documented contract in `docs/assistant-mode.md` or `src/assistant/store.zig` changed on purpose; cite that evidence.
3. Run `.cursor/skills/verify-delegation-lifecycle/scripts/check.sh` and inspect with `/statechart`.
4. Confirm each passing invariant can still fail by temporarily removing or reordering the guard it verifies in a scratch check, observing TLC catch it, and reverting the scratch break.
5. Update the **Coverage record**, **Baseline status**, and **Sync commit** in this `SKILL.md` **only after** you confirm the model faithfully describes the code at the new commit.

## Bounds, assumptions, and what is NOT covered

- **Bounds:** 1 delegation job, `Workers = {w1, w2}` (with `SYMMETRY WorkerSymmetry`), `MaxRev = 2`. `BoundReached` stutters only on non-running states at `rev = MaxRev` so TLC does not report artificial bound deadlocks.
- **Assumptions:** `Store.mutex` and `AssistantRunner.active_jobs_mutex` provide sequential consistency; `Store` is opened in scheduler-owner mode (`is_scheduler_owner == true`); `shutdown` is not in progress.
- **Not covered by this model:**
  - Scheduled wakes (`evaluateWakes`, watch probes `claimDueWatch`/`finishWatch`, barrier dependencies, `controlWakeUpdate`, overdue wakes).
  - Parent/child `.split` fan-out and `.waiting -> .queued` rollup (`applySplitLocked`, `deliverToRecipientJobLocked`).
  - Isolation boundary `generation` prepare/release lifecycle (`beginBoundaryPrepare`, `finishBoundaryPrepare`, `releaseBoundary`).
  - Completion gate retry exhaustion (`handleGateFailureLocked`, `canSteerGateFailure`) and `handleAtRevision`/`undoHandle`.
  - Unlocked revision checks in `steerJobAtRevision` (`runner.zig:606-618`) and `doneJob` (`runner.zig:630-645`) when `expected_rev` is passed over `control.sock`.
  - Process crash / `delegations.jsonl` CRC32 tail truncation and replay.
  - Multi-surface `SurfaceHub` / `DaemonEngine` draft & deepen synchronization (`src/assistant/daemon_hub.zig`, `src/assistant/daemon_engine.zig`).
