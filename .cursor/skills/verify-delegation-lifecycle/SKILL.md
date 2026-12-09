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
git diff 4f8c12bf92987324e7c42e18e6f4c4032f51ca2e..HEAD -- src/assistant/store.zig src/assistant/runner.zig src/tui/app.zig
```

Treat your change as in scope if it edits any function below or introduces a new code path that mutates `JobRecord.state`, `JobRecord.rev`, `JobRecord.ack_rev`, `JobRecord.result`, `JobRecord.announced`, `AssistantRunner.active_jobs`, or a worker's `job_cancel` flag.

### Coverage record

**Sync commit:** `4f8c12bf92987324e7c42e18e6f4c4032f51ca2e`

| Model action | Covered Zig code | Indivisible boundary in code |
| --- | --- | --- |
| `Init` | `src/assistant/store.zig` `Store.createJob` (lines 1393–1551) | Initial `.queued` job at `rev = 0`, `ack_rev = 0`, `announced = false`. |
| `WorkerClaim(w)` | `src/assistant/runner.zig` `AssistantRunner.claimWork` (554–567), `canClaimJob` (543–552); `src/assistant/store.zig` `Store.claimNextEligible` / `claimQueued` (2378–2427) | `active_jobs_mutex` + `store.mutex` held across active-slot check, `.queued -> .running`, `ack_rev` update, and slot append. |
| `WorkerCheckCancelOrRev(w)` | `src/assistant/runner.zig` `runWorkSnapshot` (1745–1748, 1789–1799, 1847–1850), `executeWorkerToolCalls` (2038–2043); `src/assistant/store.zig` `applyStepOutcome` / `requeueStaleStepLocked` (2516–2538, 2608–2625) | Worker reads `job_cancel` / `isRevCurrent`; calls `applyOutcome(.progress)` only when `!isRevCurrent`. |
| `WorkerPassGatesRevCheck(w)` | `src/assistant/runner.zig` `evaluateCompletionGates` (2272), `runAcpAttempt` (2123) | `store.isRevCurrent` acquires and releases `store.mutex` before line 2276 / 2127 reads `cancelled`. |
| `WorkerAfterGatesCheckCancel(w)` | `src/assistant/runner.zig` `evaluateCompletionGates` (2276), `runAcpAttempt` (2127) | Reads `cancelled.load(.acquire)` and returns without calling `applyOutcome`. |
| `WorkerEnterFinish(w)` | `src/assistant/runner.zig` `runWorkSnapshot` (1847, 1855) -> `applyPlainReply` (2246) -> `finishWithEvidence` (2325–2328) | Enters `finishWithEvidence` with `gates.len == 0` after `isRevCurrent` succeeded. |
| `WorkerFinishApply(w)` | `src/assistant/runner.zig` `finishWithEvidence` (2329–2341); `src/assistant/store.zig` `applyStepOutcome(.finish_with_evidence)` / `finishJobLocked` (2516–2550, 2722–2787) | Returns early without `applyOutcome` if `cancelled.load(.acquire)` is true (lines 2329, 2335); otherwise commits `.ready` under `store.mutex` when `rev == captured_rev` or requeues when stale. |
| `WorkerAskQuestion(w)` | `src/assistant/runner.zig` `applyOwnedWorkerOutcome(.question)` (2215–2224); `src/assistant/store.zig` `applyStepOutcome(.question)` / `askQuestionLocked` (2551–2556, 2692–2720) | Single `store.mutex` call committing `.needs_you` or requeuing stale step. |
| `WorkerFail(w)` | `src/assistant/runner.zig` `applyOutcome(.failed)` (1485, 1949, 2032, 2243); `src/assistant/store.zig` `applyStepOutcome(.failed)` (2577–2601) | Single `store.mutex` call committing `.failed` or requeuing stale step. |
| `WorkerUnregister(w)` | `src/assistant/runner.zig` `stepQueued` `defer unregisterActiveJob` (1478, 573–582) | Removes worker slot under `active_jobs_mutex`. |
| `ForegroundSteer` | `src/assistant/runner.zig` `steerJobAtRevision` (606–618), `cancelClosedAttemptsLocked` (1244–1249); `src/assistant/store.zig` `Store.steer` / `publishWorkInstruction` (2854–2985) | Holds `active_jobs_mutex` across `store.steer` (`rev += 1`, `.running` unchanged, `.ready/.failed/.contact_lost -> .queued`) and setting `cancel_flag = true` on active slots. |
| `DirectStoreSteer` | `src/tui/app.zig` (6221, 7971); `src/assistant/store.zig` `Store.steerAtRevision` / `publishWorkInstruction` (2858–2985) | Holds `store.mutex` only: bumps `rev` without setting `job_cancel`, relying on `Store.applyStepOutcome` to discard/requeue stale worker completions. |
| `ForegroundAnswer` | `src/assistant/runner.zig` `approveJob` (652–666); `src/assistant/store.zig` `answerAtRevision` / `publishWorkInstruction` (2887–2985) | Under `store.mutex`: `.needs_you -> .queued`, `rev += 1`. |
| `ForegroundCancel` | `src/assistant/runner.zig` `cancelJobUpdate` (668–675); `src/assistant/store.zig` `cancelJobUpdate` (2283–2323) | Holds `active_jobs_mutex` across `.failed` + `rev += 1` and `cancelClosedAttemptsLocked`. |
| `SweepStaleMark` | `src/assistant/runner.zig` `sweepStaleJobs` (679); `src/assistant/store.zig` `markStaleRunningJobs` (2333–2367) | Under `store.mutex` only: `.running -> .contact_lost`, `rev += 1`; releases `store.mutex` before cancelling active slots. |
| `SweepStaleCancel` | `src/assistant/runner.zig` `sweepStaleJobs` (684–686), `cancelActiveJob` (584–592) | Separate `active_jobs_mutex` acquisition setting `cancel_flag = true` for every slot matching `job_id`. |
| `ForegroundClaimReady` | `src/assistant/store.zig` `claimReadyHandoff` (3192–3247) | Under `store.mutex`: captures `rev` and sets `announced = true` for a `.ready` job. |
| `ForegroundFinishReadyReport` | `src/assistant/store.zig` `finishReadyReport` (3249–3258) | Under `store.mutex`: transitions `.ready -> .handled` only if `rev == event.rev` and `announced`. |
| `ForegroundDone` | `src/assistant/runner.zig` `doneJob` (630–645); `src/assistant/store.zig` `markHandled` (3002–3015) | Under `store.mutex`: transitions `.ready/.failed/.contact_lost -> .handled`. |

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

## Baseline status at sync commit `4f8c12b`

At commit `4f8c12bf92987324e7c42e18e6f4c4032f51ca2e`, TLC explores 434 distinct states (`Workers = {w1, w2}`, `MaxRev = 2`, `SYMMETRY WorkerSymmetry`):

- **Passing invariants:** `TypeOK`, `SingleActiveWorker`, `AckNeverExceedsRev`, `NoStaleReadyResult`, `NoStaleReadyReportClear`.
- **Verified open findings (`NoStrandedRunningJob` fails):** TLC finds three real code paths that strand a job in `.running` with zero active workers, all confirmed directly against `src/assistant/runner.zig`:
  1. **Steer during `finishWithEvidence` (`runner.zig:2329, 2335`):**
     1. Worker claims `.queued` job at `rev = 0` (`job.state = .running`).
     2. Worker passes `runWorkSnapshot:1847` `isRevCurrent` and enters `finishWithEvidence` (with `gates.len == 0` or during `inspectEvidence`).
     3. Foreground calls `steerJob`: `store.steer` increments `rev` to `1` while keeping `job.state = .running`, and sets `job_cancel = true`.
     4. `finishWithEvidence` hits `if (cancelled.load(.acquire)) return;` and exits without calling `applyOutcome`.
     5. `stepQueued` unregisters the worker slot; the job is stranded in `.running` (`rev = 1`, `ack_rev = 0`, `active_jobs = {}`).
  2. **Steer between `isRevCurrent` and `cancelled.load` in `evaluateCompletionGates` (`runner.zig:2272-2276`) or `runAcpAttempt` (`runner.zig:2123-2127`):**
     1. Worker checks `!store.isRevCurrent(snap.id, snap.rev)` -> current.
     2. Foreground calls `steerJob`: bumps `rev` (leaving `.running`) and sets `cancelled = true`.
     3. Worker hits `if (cancelled.load(.acquire)) return` without calling `applyOutcome`, unregisters, and strands the job in `.running`.
  3. **Delayed `sweepStaleJobs` `cancelActiveJob` hitting a re-claimed worker (`runner.zig:679-686`):**
     1. Worker 1 claims job at `rev = 0`; `markStaleRunningJobs` marks it `.contact_lost` (`rev = 1`) and releases `store.mutex`.
     2. Worker 1 unregisters; foreground steers `.contact_lost -> .queued` (`rev = 2`); Worker 2 claims it (`.running`, `rev = 2`).
     3. Delayed `sweepStaleJobs` calls `cancelActiveJob(id)`, setting `job_cancel = true` on Worker 2's active slot.
     4. Worker 2 hits `runWorkSnapshot:1745` or `1789`: `job_cancel` is true, `isJobCancelledOrClosed` is false, `isRevCurrent` is true, so it returns without calling `applyOutcome`, unregisters, and strands the job in `.running`.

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
