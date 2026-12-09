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
    if (pc === "after_gates_rev_ok") return "Running (after gates rev check)";
    if (pc === "in_finish") return "Running (finishing with evidence)";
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
  if (v.jobState === "contact_lost") {
    return v.staleCancelPending ? "Contact lost (cancel pending)" : "Contact lost";
  }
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
        ? "worker sees steer and requeues"
        : "worker exits on cancel";
    case "WorkerPassGatesRevCheck":
      return "gates pass rev check";
    case "WorkerAfterGatesCheckCancel":
      return to.workerPc[Object.keys(to.workerPc).find((w) => to.workerPc[w] !== "idle")] === "exiting"
        ? "worker sees cancel after gates and returns"
        : "gates pass into finish";
    case "WorkerEnterFinish":
      return "worker enters finish";
    case "WorkerFinishApply":
      if (to.jobState === "ready") return "worker publishes ready result";
      if (to.jobState === "queued") return "worker requeues stale finish";
      return "worker returns on cancel before apply";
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
    case "SweepStaleMark":
      return "stale sweep marks contact lost";
    case "SweepStaleCancel":
      return "stale sweep cancels active slot";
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
