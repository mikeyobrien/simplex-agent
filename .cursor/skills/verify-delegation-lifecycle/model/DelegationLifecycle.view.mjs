export const title = "Simplex Assistant Delegation Lifecycle";

export const colors = {
  queued: "blue",
  running: "purple",
  blocked: "yellow",
  ready: "teal",
  error: "orange",
  done: "tan",
};

function activePc(v) {
  const workers = Object.keys(v.workerPc);
  for (const w of workers) {
    if (v.workerPc[w] !== "idle") return v.workerPc[w];
  }
  return "idle";
}

export const state = (v) => {
  const pc = activePc(v);
  if (v.jobState === "running") {
    if (pc === "idle") return "Running (stranded: no worker)";
    if (pc === "after_gates_cancel_ok") return "Running (after gates cancel check)";
    if (pc === "in_finish") return "Running (finishing with evidence)";
    if (pc === "in_evidence") return "Running (inspecting evidence)";
    if (pc === "exiting") return "Running (worker exiting)";
    return "Running";
  }
  if (v.jobState === "queued") {
    return pc === "idle" ? "Queued" : "Queued (prior worker exiting)";
  }
  if (v.jobState === "needs_you") return "Needs you";
  if (v.jobState === "ready") {
    return v.handoffClaimedRev !== -1 ? "Ready (reporting to user)" : "Ready";
  }
  if (v.jobState === "contact_lost") return "Contact lost";
  if (v.jobState === "failed") return "Failed";
  return "Handled";
};

export const group = (v) => {
  if (v.jobState === "queued") return "queued";
  if (v.jobState === "running") return "running";
  if (v.jobState === "needs_you") return "blocked";
  if (v.jobState === "ready") return "ready";
  if (v.jobState === "failed" || v.jobState === "contact_lost") return "error";
  return "done";
};

export const step = (action, from, to) => {
  switch (action) {
    case "WorkerClaim":
      return "worker claims job";
    case "WorkerCheckCancelOrRev":
      return to.jobState === "queued"
        ? "worker reconciles interrupt and requeues"
        : "worker exits on closed/cancelled job";
    case "WorkerGatesCheckCancel":
      return to.jobState === "queued"
        ? "worker sees cancel after gates and requeues"
        : activePc(to) === "exiting"
          ? "worker exits on cancel after gates"
          : "gates pass cancel check";
    case "WorkerAfterGatesCheckRev":
      return to.jobState === "queued"
        ? "worker sees steer after gates and requeues"
        : activePc(to) === "exiting"
          ? "worker exits on stale rev after gates"
          : "gates pass into finish";
    case "WorkerEnterFinish":
      return "worker enters finish";
    case "WorkerFinishCheckBeforeEvidence":
      return to.jobState === "queued"
        ? "worker reconciles steer before evidence"
        : activePc(to) === "exiting"
          ? "worker exits before evidence"
          : "worker inspects evidence";
    case "WorkerFinishApply":
      if (to.jobState === "ready") return "worker publishes ready result";
      if (to.jobState === "queued") return "worker requeues stale finish";
      return "worker discards closed finish";
    case "WorkerAskQuestion":
      return to.jobState === "needs_you" ? "worker asks user question" : "worker requeues stale question";
    case "WorkerFail":
      return to.jobState === "failed" ? "worker fails job" : "worker requeues stale failure";
    case "WorkerUnregister":
      return "worker unregisters slot";
    case "ForegroundSteer":
      return "user steers delegation";
    case "DirectStoreSteer":
      return "TUI steers store directly";
    case "ForegroundAnswer":
      return "user answers question";
    case "ForegroundCancel":
      return "user cancels delegation";
    case "SweepStale":
      return "stale sweep marks contact lost and cancels active slot";
    case "ForegroundClaimReady":
      return "foreground claims ready handoff";
    case "ForegroundFinishReadyReport":
      return to.jobState === "handled" ? "foreground reports ready result" : "stale report ignored";
    case "ForegroundDone":
      return "user marks handled";
    case "Done":
      return "handled";
    case "BoundReached":
      return "rev bound reached";
    default:
      return action;
  }
};
