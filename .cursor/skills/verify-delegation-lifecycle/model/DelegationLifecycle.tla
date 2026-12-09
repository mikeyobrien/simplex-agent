------------------------- MODULE DelegationLifecycle -------------------------
(*
 * Formal model of Simplex Assistant delegation lifecycle and revision handshake
 * across src/assistant/store.zig and src/assistant/runner.zig.
 *
 * Sync commit: 4f8c12bf92987324e7c42e18e6f4c4032f51ca2e
 *
 * Scope: One main-thread delegation job (non-scheduled) manipulated concurrently
 * by up to |Workers| AssistantRunner worker threads, foreground control calls
 * (steer, answer, cancel, claimReadyHandoff, finishReadyReport, done), and
 * background stale-contact sweeps (sweepStaleJobs).
 *
 * Each action below corresponds to one indivisible mutex-guarded or atomic step
 * in src/assistant/store.zig or src/assistant/runner.zig.
 *)

EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Workers,    \* Set of worker thread IDs, e.g. {"w1", "w2"}
    MaxRev      \* Bound on revision counter, e.g. 2

VARIABLES
    \* Store fields for one JobRecord (src/assistant/store.zig)
    jobState,                \* "queued" | "running" | "needs_you" | "ready" | "failed" | "contact_lost" | "handled"
    rev,                     \* JobRecord.rev (0..MaxRev)
    ackRev,                  \* JobRecord.ack_rev (0..MaxRev)
    resultRev,               \* Revision whose work produced JobRecord.result (-1 when no result yet)
    announced,               \* JobRecord.announced (BOOLEAN)

    \* AssistantRunner per-worker ActiveJobSlot & execution phase (src/assistant/runner.zig)
    workerPc,                \* [Workers -> {"idle", "executing", "after_gates_rev_ok", "in_finish", "exiting"}]
    workerRev,               \* [Workers -> {-1} \cup (0..MaxRev)] captured snap.rev
    workerCancelled,         \* [Workers -> BOOLEAN] per-attempt atomic job_cancel flag

    \* Pending delayed cancelActiveJob call inside AssistantRunner.sweepStaleJobs (runner.zig:679-686)
    staleCancelPending,      \* BOOLEAN: markStaleRunningJobs returned this job_id; cancelActiveJob not yet called

    \* Foreground ReadyHandoff in flight (store.zig:3192-3258)
    handoffClaimedRev,       \* -1 when none, else rev captured by claimReadyHandoff
    reportedRev              \* -1 when not reported via finishReadyReport, else rev reported

vars == <<
    jobState, rev, ackRev, resultRev, announced,
    workerPc, workerRev, workerCancelled,
    staleCancelPending, handoffClaimedRev, reportedRev
>>

JobStates == {"queued", "running", "needs_you", "ready", "failed", "contact_lost", "handled"}
WorkerPcs == {"idle", "executing", "after_gates_rev_ok", "in_finish", "exiting"}
OptRev == {-1} \cup (0..MaxRev)

TypeOK ==
    /\ jobState \in JobStates
    /\ rev \in 0..MaxRev
    /\ ackRev \in 0..MaxRev
    /\ resultRev \in OptRev
    /\ announced \in BOOLEAN
    /\ workerPc \in [Workers -> WorkerPcs]
    /\ workerRev \in [Workers -> OptRev]
    /\ workerCancelled \in [Workers -> BOOLEAN]
    /\ staleCancelPending \in BOOLEAN
    /\ handoffClaimedRev \in OptRev
    /\ reportedRev \in OptRev

(* Store.createJob (src/assistant/store.zig:1393-1551) for a regular delegation *)
Init ==
    /\ jobState = "queued"
    /\ rev = 0
    /\ ackRev = 0
    /\ resultRev = -1
    /\ announced = FALSE
    /\ workerPc = [w \in Workers |-> "idle"]
    /\ workerRev = [w \in Workers |-> -1]
    /\ workerCancelled = [w \in Workers |-> FALSE]
    /\ staleCancelPending = FALSE
    /\ handoffClaimedRev = -1
    /\ reportedRev = -1

ActiveWorkers == {w \in Workers : workerPc[w] /= "idle"}

(*
 * AssistantRunner.claimWork (runner.zig:554-567)
 *   -> canClaimJob (runner.zig:543-552)
 *   -> Store.claimNextEligible / claimQueued (store.zig:2378-2427)
 * Holds active_jobs_mutex and store.mutex.
 *)
WorkerClaim(w) ==
    /\ workerPc[w] = "idle"
    /\ jobState = "queued"
    /\ ActiveWorkers = {}                              \* canClaimJob: reject if any slot already holds job_id
    /\ jobState' = "running"
    /\ ackRev' = IF rev > 0 /\ ackRev < rev THEN rev ELSE ackRev
    /\ workerPc' = [workerPc EXCEPT ![w] = "executing"]
    /\ workerRev' = [workerRev EXCEPT ![w] = rev]
    /\ workerCancelled' = [workerCancelled EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<rev, resultRev, announced, staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * runWorkSnapshot safe cancellation/revision check
 * (runner.zig:1745-1748, 1789-1799, 1847-1850, 2038-2043)
 * Checks job_cancel or !isRevCurrent; only calls applyOutcome(.progress) if !isRevCurrent.
 * Note: if job_cancel is TRUE while isRevCurrent is TRUE and !isJobCancelledOrClosed
 * (possible via delayed sweepStaleJobs.cancelActiveJob), the worker returns without applyOutcome.
 *)
WorkerCheckCancelOrRev(w) ==
    /\ workerPc[w] = "executing"
    /\ (workerCancelled[w] = TRUE \/ rev /= workerRev[w])
    /\ IF jobState \in {"failed", "handled", "contact_lost"}
       THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
       ELSE IF rev /= workerRev[w]
            THEN IF jobState = "running" /\ workerRev[w] >= ackRev /\ workerRev[w] <= rev
                 THEN /\ jobState' = "queued"          \* requeueStaleStepLocked (store.zig:2533-2537, 2608-2625)
                      /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
                 ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * evaluateCompletionGates (runner.zig:2272) or runAcpAttempt (runner.zig:2123):
 * Checks !store.isRevCurrent(snap.id, snap.rev) BEFORE checking cancelled.load(.acquire)
 * at runner.zig:2276 / 2127. Store mutex is released between the two checks.
 *)
WorkerPassGatesRevCheck(w) ==
    /\ workerPc[w] = "executing"
    /\ rev = workerRev[w]
    /\ workerPc' = [workerPc EXCEPT ![w] = "after_gates_rev_ok"]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * evaluateCompletionGates (runner.zig:2276) / runAcpAttempt (runner.zig:2127):
 * Checks if (cancelled.load(.acquire)) return false; without re-checking isRevCurrent or calling applyOutcome.
 *)
WorkerAfterGatesCheckCancel(w) ==
    /\ workerPc[w] = "after_gates_rev_ok"
    /\ IF workerCancelled[w] = TRUE
       THEN workerPc' = [workerPc EXCEPT ![w] = "exiting"]
       ELSE workerPc' = [workerPc EXCEPT ![w] = "in_finish"]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * runWorkSnapshot (runner.zig:1847 -> 1855 -> 2246 -> 2328):
 * With zero completion gates, evaluateCompletionGates returns true immediately at runner.zig:2251
 * and enters finishWithEvidence directly after runWorkSnapshot's isRevCurrent check.
 *)
WorkerEnterFinish(w) ==
    /\ workerPc[w] = "executing"
    /\ rev = workerRev[w]
    /\ workerPc' = [workerPc EXCEPT ![w] = "in_finish"]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * finishWithEvidence (runner.zig:2329-2341)
 *   -> Store.applyStepOutcome(..., .finish_with_evidence) (store.zig:2516-2550)
 * Checks if (cancelled.load(.acquire)) return; (lines 2329, 2335) BEFORE calling applyOutcome.
 * When not cancelled, applies finish_with_evidence under store.mutex.
 *)
WorkerFinishApply(w) ==
    /\ workerPc[w] = "in_finish"
    /\ IF workerCancelled[w] = TRUE
       THEN \* runner.zig:2329 / 2335: returns without calling applyOutcome
            UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
       ELSE IF jobState /= "running"
            THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            ELSE IF rev /= workerRev[w]
                 THEN IF workerRev[w] >= ackRev /\ workerRev[w] <= rev
                      THEN /\ jobState' = "queued"     \* requeueStaleStepLocked
                           /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
                      ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
                 ELSE \* finishJobLocked -> applyPreparedResult (store.zig:2722-2787)
                      /\ jobState' = "ready"
                      /\ resultRev' = workerRev[w]     \* revision whose work produced this result
                      /\ announced' = FALSE
                      /\ UNCHANGED <<rev, ackRev>>
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * applyOwnedWorkerOutcome(.question) (runner.zig:2215-2224)
 *   -> Store.applyStepOutcome(..., .question) (store.zig:2551-2556, 2692-2720)
 *)
WorkerAskQuestion(w) ==
    /\ workerPc[w] = "executing"
    /\ IF jobState /= "running"
       THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
       ELSE IF rev /= workerRev[w]
            THEN IF workerRev[w] >= ackRev /\ workerRev[w] <= rev
                 THEN /\ jobState' = "queued"
                      /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
                 ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            ELSE /\ jobState' = "needs_you"
                 /\ announced' = FALSE
                 /\ UNCHANGED <<rev, ackRev, resultRev>>
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * applyOutcome(..., .failed) (runner.zig:1485, 1949, 2032, 2243)
 *   -> Store.applyStepOutcome(..., .failed) (store.zig:2577-2601)
 *)
WorkerFail(w) ==
    /\ workerPc[w] = "executing"
    /\ IF jobState /= "running"
       THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
       ELSE IF rev /= workerRev[w]
            THEN IF workerRev[w] >= ackRev /\ workerRev[w] <= rev
                 THEN /\ jobState' = "queued"
                      /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
                 ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            ELSE /\ jobState' = "failed"
                 /\ announced' = FALSE
                 /\ UNCHANGED <<rev, ackRev, resultRev>>
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * stepQueued defer self.unregisterActiveJob(&job_cancel) (runner.zig:1478, 573-582)
 *)
WorkerUnregister(w) ==
    /\ workerPc[w] = "exiting"
    /\ workerPc' = [workerPc EXCEPT ![w] = "idle"]
    /\ workerRev' = [workerRev EXCEPT ![w] = -1]
    /\ workerCancelled' = [workerCancelled EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.steerJobAtRevision (runner.zig:606-618)
 *   -> Store.steer / publishWorkInstruction (store.zig:2854-2985)
 *   -> cancelClosedAttemptsLocked (runner.zig:1244-1249)
 * Holds active_jobs_mutex across both store.steer and cancelClosedAttemptsLocked.
 *)
ForegroundSteer ==
    /\ jobState /= "handled"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ announced' = FALSE
    /\ jobState' = IF jobState \in {"ready", "failed", "contact_lost"}
                   THEN "queued"
                   ELSE jobState                       \* running, queued, needs_you keep their state
    /\ workerCancelled' = [w \in Workers |-> IF workerPc[w] /= "idle" THEN TRUE ELSE workerCancelled[w]]
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * Direct TUI steer via Store.steerAtRevision (src/tui/app.zig:6221, 7971 -> store.zig:2858-2985)
 * without AssistantRunner.cancelClosedAttemptsLocked: bumps rev under store.mutex,
 * leaves workerCancelled unchanged, relying on Store.applyStepOutcome's rev guard.
 *)
DirectStoreSteer ==
    /\ jobState /= "handled"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ announced' = FALSE
    /\ jobState' = IF jobState \in {"ready", "failed", "contact_lost"}
                   THEN "queued"
                   ELSE jobState
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.approveJob (runner.zig:652-666)
 *   -> Store.answerAtRevision / publishWorkInstruction (store.zig:2887-2985)
 *)
ForegroundAnswer ==
    /\ jobState = "needs_you"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ jobState' = "queued"
    /\ announced' = FALSE
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.cancelJobUpdate (runner.zig:668-675)
 *   -> Store.cancelJobUpdate (store.zig:2283-2323)
 *   -> cancelClosedAttemptsLocked (runner.zig:1244-1249)
 *)
ForegroundCancel ==
    /\ jobState /= "handled"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ jobState' = "failed"
    /\ announced' = TRUE
    /\ workerCancelled' = [w \in Workers |-> IF workerPc[w] /= "idle" THEN TRUE ELSE workerCancelled[w]]
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.sweepStaleJobs step 1: Store.markStaleRunningJobs (store.zig:2333-2367).
 * Releases store.mutex before calling cancelActiveJob at runner.zig:685.
 *)
SweepStaleMark ==
    /\ jobState = "running"
    /\ rev < MaxRev
    /\ ~staleCancelPending
    /\ rev' = rev + 1
    /\ jobState' = "contact_lost"
    /\ announced' = FALSE
    /\ staleCancelPending' = TRUE
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.sweepStaleJobs step 2: self.cancelActiveJob(id) (runner.zig:584-592, 685).
 * Sets cancel_flag on every slot matching job_id under active_jobs_mutex.
 *)
SweepStaleCancel ==
    /\ staleCancelPending
    /\ staleCancelPending' = FALSE
    /\ workerCancelled' = [w \in Workers |-> IF workerPc[w] /= "idle" THEN TRUE ELSE workerCancelled[w]]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced, workerPc, workerRev,
                   handoffClaimedRev, reportedRev>>

(*
 * Store.claimReadyHandoff (store.zig:3192-3247) for a ready main-thread delegation.
 *)
ForegroundClaimReady ==
    /\ jobState = "ready"
    /\ announced = FALSE
    /\ handoffClaimedRev = -1
    /\ announced' = TRUE
    /\ handoffClaimedRev' = rev
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   staleCancelPending, reportedRev>>

(*
 * Store.finishReadyReport (store.zig:3249-3258).
 * Clears the delegation to handled only if rev matches the claimed handoff and state is still ready.
 *)
ForegroundFinishReadyReport ==
    /\ handoffClaimedRev /= -1
    /\ IF jobState = "ready" /\ announced = TRUE /\ rev = handoffClaimedRev
       THEN /\ jobState' = "handled"
            /\ reportedRev' = handoffClaimedRev
       ELSE /\ UNCHANGED <<jobState, reportedRev>>
    /\ handoffClaimedRev' = -1
    /\ UNCHANGED <<rev, ackRev, resultRev, announced, workerPc, workerRev, workerCancelled,
                   staleCancelPending>>

(*
 * AssistantRunner.doneJob (runner.zig:630-645) -> Store.markHandled (store.zig:3002-3015)
 *)
ForegroundDone ==
    /\ jobState \in {"ready", "failed", "contact_lost"}
    /\ jobState' = "handled"
    /\ announced' = TRUE
    /\ UNCHANGED <<rev, ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   staleCancelPending, handoffClaimedRev, reportedRev>>

(*
 * Terminal / bound stutter so TLC does not flag valid handled end states or
 * non-stranded states that hit the MaxRev exploration bound as deadlocks.
 *)
Done ==
    /\ jobState = "handled"
    /\ ActiveWorkers = {}
    /\ ~staleCancelPending
    /\ handoffClaimedRev = -1
    /\ UNCHANGED vars

BoundReached ==
    /\ rev = MaxRev
    /\ jobState \in {"needs_you", "ready", "failed", "contact_lost"}
    /\ ActiveWorkers = {}
    /\ ~staleCancelPending
    /\ handoffClaimedRev = -1
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers :
        \/ WorkerClaim(w)
        \/ WorkerCheckCancelOrRev(w)
        \/ WorkerPassGatesRevCheck(w)
        \/ WorkerAfterGatesCheckCancel(w)
        \/ WorkerEnterFinish(w)
        \/ WorkerFinishApply(w)
        \/ WorkerAskQuestion(w)
        \/ WorkerFail(w)
        \/ WorkerUnregister(w)
    \/ ForegroundSteer
    \/ DirectStoreSteer
    \/ ForegroundAnswer
    \/ ForegroundCancel
    \/ SweepStaleMark
    \/ SweepStaleCancel
    \/ ForegroundClaimReady
    \/ ForegroundFinishReadyReport
    \/ ForegroundDone
    \/ Done
    \/ BoundReached

Spec == Init /\ [][Next]_vars

WorkerSymmetry == Permutations(Workers)

-----------------------------------------------------------------------------
(* Safety invariants *)

\* At most one worker slot in AssistantRunner.active_jobs executes this delegation.
SingleActiveWorker ==
    Cardinality(ActiveWorkers) <= 1

\* Acknowledged revision never exceeds the job's current revision.
AckNeverExceedsRev ==
    ackRev <= rev

\* A result produced before a scope change (steer) must never remain Ready under a newer rev.
NoStaleReadyResult ==
    jobState = "ready" => resultRev = rev

\* finishReadyReport never clears a job using a stale result revision.
NoStaleReadyReportClear ==
    reportedRev /= -1 => reportedRev = resultRev

\* Whenever Store marks a job running, an active worker slot must still exist to drive it.
\* If no worker slot is active while jobState = "running", the job is stranded until stale timeout.
NoStrandedRunningJob ==
    jobState = "running" => ActiveWorkers /= {}

=============================================================================
