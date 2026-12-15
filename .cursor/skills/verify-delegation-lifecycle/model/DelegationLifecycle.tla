------------------------- MODULE DelegationLifecycle -------------------------
(*
 * Formal model of Simplex Assistant delegation lifecycle and revision handshake
 * across src/assistant/store.zig and src/assistant/runner.zig.
 *
 * Sync commit: a78d1dc31029b722abe135d6207c706a4158ee0f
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
    workerPc,                \* [Workers -> {"idle", "executing", "after_gates_cancel_ok", "in_finish", "in_evidence", "exiting"}]
    workerRev,               \* [Workers -> {-1} \cup (0..MaxRev)] captured snap.rev
    workerCancelled,         \* [Workers -> BOOLEAN] per-attempt atomic job_cancel flag

    \* Foreground ReadyHandoff in flight (store.zig)
    handoffClaimedRev,       \* -1 when none, else rev captured by claimReadyHandoff
    reportedRev              \* -1 when not reported via finishReadyReport, else rev reported

vars == <<
    jobState, rev, ackRev, resultRev, announced,
    workerPc, workerRev, workerCancelled,
    handoffClaimedRev, reportedRev
>>

JobStates == {"queued", "running", "needs_you", "ready", "failed", "contact_lost", "handled"}
WorkerPcs == {"idle", "executing", "after_gates_cancel_ok", "in_finish", "in_evidence", "exiting"}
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
    /\ handoffClaimedRev \in OptRev
    /\ reportedRev \in OptRev

(* Store.createJob (src/assistant/store.zig) for a regular delegation *)
Init ==
    /\ jobState = "queued"
    /\ rev = 0
    /\ ackRev = 0
    /\ resultRev = -1
    /\ announced = FALSE
    /\ workerPc = [w \in Workers |-> "idle"]
    /\ workerRev = [w \in Workers |-> -1]
    /\ workerCancelled = [w \in Workers |-> FALSE]
    /\ handoffClaimedRev = -1
    /\ reportedRev = -1

ActiveWorkers == {w \in Workers : workerPc[w] /= "idle"}

(*
 * Store.applyStepOutcome(..., .progress) / reconcileCancelledAttempt
 * (runner.zig reconcileCancelledAttempt -> store.zig applyStepOutcome / requeueStaleStepLocked).
 * When jobState = "running":
 *   - if rev /= workerRev and workerRev \in ackRev..rev: requeueStaleStepLocked -> "queued"
 *   - if rev = workerRev: .progress -> "queued"
 * Otherwise (.failed / .handled / .contact_lost / .queued / etc.): discarded (unchanged).
 *)
ReconcileRunningToQueued(w) ==
    IF jobState /= "running"
    THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
    ELSE IF rev /= workerRev[w]
         THEN IF workerRev[w] >= ackRev /\ workerRev[w] <= rev
              THEN /\ jobState' = "queued"
                   /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
              ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
         ELSE /\ jobState' = "queued"
              /\ UNCHANGED <<rev, ackRev, resultRev, announced>>

(*
 * AssistantRunner.claimWork (runner.zig)
 *   -> canClaimJob -> Store.claimNextEligible / claimQueued (store.zig)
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
    /\ UNCHANGED <<rev, resultRev, announced, handoffClaimedRev, reportedRev>>

(*
 * runWorkSnapshot / executeWorkerToolCalls / handleProviderAttemptError cancellation or revision check:
 * Checks job_cancel or !isRevCurrent and reconciles via reconcileCancelledAttempt / applyOutcome(.progress).
 *)
WorkerCheckCancelOrRev(w) ==
    /\ workerPc[w] = "executing"
    /\ (workerCancelled[w] = TRUE \/ rev /= workerRev[w])
    /\ ReconcileRunningToQueued(w)
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * evaluateCompletionGates / runAcpAttempt step 1:
 * Checks cancelled.load(.acquire) BEFORE store.isRevCurrent.
 * If cancelled, reconciles through reconcileCancelledAttempt and exits.
 * Otherwise proceeds to check store.isRevCurrent in a separate step.
 *)
WorkerGatesCheckCancel(w) ==
    /\ workerPc[w] = "executing"
    /\ IF workerCancelled[w] = TRUE
       THEN /\ ReconcileRunningToQueued(w)
            /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
       ELSE /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            /\ workerPc' = [workerPc EXCEPT ![w] = "after_gates_cancel_ok"]
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * evaluateCompletionGates / runAcpAttempt step 2:
 * Checks !store.isRevCurrent(snap.id, snap.rev) AFTER cancelled.load(.acquire).
 * Any steer that arrived after step 1 bumped rev before setting cancelled, so
 * isRevCurrent observes the new rev and reconciles via applyOutcome(.progress).
 *)
WorkerAfterGatesCheckRev(w) ==
    /\ workerPc[w] = "after_gates_cancel_ok"
    /\ IF rev /= workerRev[w]
       THEN /\ ReconcileRunningToQueued(w)
            /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
       ELSE /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            /\ workerPc' = [workerPc EXCEPT ![w] = "in_finish"]
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * runWorkSnapshot with zero completion gates:
 * evaluateCompletionGates returns true immediately and enters finishWithEvidence.
 *)
WorkerEnterFinish(w) ==
    /\ workerPc[w] = "executing"
    /\ rev = workerRev[w]
    /\ workerPc' = [workerPc EXCEPT ![w] = "in_finish"]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced, workerRev, workerCancelled,
                   handoffClaimedRev, reportedRev>>

(*
 * finishWithEvidence step 1 (before ctx.inspectEvidence):
 * Checks cancelled.load(.acquire) -> reconcileCancelledAttempt, then !isRevCurrent -> applyOutcome(.progress).
 *)
WorkerFinishCheckBeforeEvidence(w) ==
    /\ workerPc[w] = "in_finish"
    /\ IF workerCancelled[w] = TRUE \/ rev /= workerRev[w]
       THEN /\ ReconcileRunningToQueued(w)
            /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
       ELSE /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            /\ workerPc' = [workerPc EXCEPT ![w] = "in_evidence"]
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * finishWithEvidence step 2 (after ctx.inspectEvidence):
 * If cancelled.load(.acquire) is true, reconciles via reconcileCancelledAttempt;
 * otherwise commits .finish_with_evidence under store.mutex (or requeues if stale).
 *)
WorkerFinishApply(w) ==
    /\ workerPc[w] = "in_evidence"
    /\ IF workerCancelled[w] = TRUE
       THEN ReconcileRunningToQueued(w)
       ELSE IF jobState /= "running"
            THEN UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
            ELSE IF rev /= workerRev[w]
                 THEN IF workerRev[w] >= ackRev /\ workerRev[w] <= rev
                      THEN /\ jobState' = "queued"     \* requeueStaleStepLocked
                           /\ UNCHANGED <<rev, ackRev, resultRev, announced>>
                      ELSE UNCHANGED <<jobState, rev, ackRev, resultRev, announced>>
                 ELSE \* finishJobLocked -> applyPreparedResult
                      /\ jobState' = "ready"
                      /\ resultRev' = workerRev[w]     \* revision whose work produced this result
                      /\ announced' = FALSE
                      /\ UNCHANGED <<rev, ackRev>>
    /\ workerPc' = [workerPc EXCEPT ![w] = "exiting"]
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * applyOwnedWorkerOutcome(.question) -> Store.applyStepOutcome(..., .question)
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
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * applyOutcome(..., .failed) -> Store.applyStepOutcome(..., .failed)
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
    /\ UNCHANGED <<workerRev, workerCancelled, handoffClaimedRev, reportedRev>>

(*
 * stepQueued defer self.unregisterActiveJob(&job_cancel)
 *)
WorkerUnregister(w) ==
    /\ workerPc[w] = "exiting"
    /\ workerPc' = [workerPc EXCEPT ![w] = "idle"]
    /\ workerRev' = [workerRev EXCEPT ![w] = -1]
    /\ workerCancelled' = [workerCancelled EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, announced,
                   handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.steerJobAtRevisionAs -> Store.steerAs -> cancelClosedAttemptsLocked
 * Holds active_jobs_mutex across both store.steerAs and cancelClosedAttemptsLocked.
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
                   handoffClaimedRev, reportedRev>>

(*
 * Direct TUI steer via Store.steerAtRevision without AssistantRunner.cancelClosedAttemptsLocked:
 * bumps rev under store.mutex, leaves workerCancelled unchanged, relying on Store.applyStepOutcome's rev guard.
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
                   handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.approveJob -> Store.answerAtGuard / publishWorkInstruction
 *)
ForegroundAnswer ==
    /\ jobState = "needs_you"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ jobState' = "queued"
    /\ announced' = FALSE
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.cancelJobUpdate -> Store.cancelJobUpdate -> cancelClosedAttemptsLocked
 * Holds active_jobs_mutex across both store.cancelJobUpdate and cancelClosedAttemptsLocked.
 *)
ForegroundCancel ==
    /\ jobState /= "handled"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ jobState' = "failed"
    /\ announced' = TRUE
    /\ workerCancelled' = [w \in Workers |-> IF workerPc[w] /= "idle" THEN TRUE ELSE workerCancelled[w]]
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev,
                   handoffClaimedRev, reportedRev>>

(*
 * AssistantRunner.sweepStaleJobs:
 * Holds active_jobs_mutex across Store.markStaleRunningJobs and setting cancel_flag
 * on every active slot matching a stale job_id, preventing a reclaimed worker from
 * ever receiving a delayed stale cancellation.
 *)
SweepStale ==
    /\ jobState = "running"
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ jobState' = "contact_lost"
    /\ announced' = FALSE
    /\ workerCancelled' = [w \in Workers |-> IF workerPc[w] /= "idle" THEN TRUE ELSE workerCancelled[w]]
    /\ UNCHANGED <<ackRev, resultRev, workerPc, workerRev,
                   handoffClaimedRev, reportedRev>>

(*
 * Store.claimReadyHandoff for a ready main-thread delegation.
 *)
ForegroundClaimReady ==
    /\ jobState = "ready"
    /\ announced = FALSE
    /\ handoffClaimedRev = -1
    /\ announced' = TRUE
    /\ handoffClaimedRev' = rev
    /\ UNCHANGED <<jobState, rev, ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   reportedRev>>

(*
 * Store.finishReadyReport:
 * Clears the delegation to handled only if rev matches the claimed handoff and state is still ready.
 *)
ForegroundFinishReadyReport ==
    /\ handoffClaimedRev /= -1
    /\ IF jobState = "ready" /\ announced = TRUE /\ rev = handoffClaimedRev
       THEN /\ jobState' = "handled"
            /\ reportedRev' = handoffClaimedRev
       ELSE /\ UNCHANGED <<jobState, reportedRev>>
    /\ handoffClaimedRev' = -1
    /\ UNCHANGED <<rev, ackRev, resultRev, announced, workerPc, workerRev, workerCancelled>>

(*
 * AssistantRunner.doneJob -> Store.markHandled
 *)
ForegroundDone ==
    /\ jobState \in {"ready", "failed", "contact_lost"}
    /\ jobState' = "handled"
    /\ announced' = TRUE
    /\ UNCHANGED <<rev, ackRev, resultRev, workerPc, workerRev, workerCancelled,
                   handoffClaimedRev, reportedRev>>

(*
 * Terminal / bound stutter so TLC does not flag valid handled end states or
 * non-stranded states that hit the MaxRev exploration bound as deadlocks.
 *)
Done ==
    /\ jobState = "handled"
    /\ ActiveWorkers = {}
    /\ handoffClaimedRev = -1
    /\ UNCHANGED vars

BoundReached ==
    /\ rev = MaxRev
    /\ jobState \in {"needs_you", "ready", "failed", "contact_lost"}
    /\ ActiveWorkers = {}
    /\ handoffClaimedRev = -1
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers :
        \/ WorkerClaim(w)
        \/ WorkerCheckCancelOrRev(w)
        \/ WorkerGatesCheckCancel(w)
        \/ WorkerAfterGatesCheckRev(w)
        \/ WorkerEnterFinish(w)
        \/ WorkerFinishCheckBeforeEvidence(w)
        \/ WorkerFinishApply(w)
        \/ WorkerAskQuestion(w)
        \/ WorkerFail(w)
        \/ WorkerUnregister(w)
    \/ ForegroundSteer
    \/ DirectStoreSteer
    \/ ForegroundAnswer
    \/ ForegroundCancel
    \/ SweepStale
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
