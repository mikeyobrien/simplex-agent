(function (root, factory) {
  if (typeof module !== "undefined" && module.exports) {
    module.exports = factory();
  } else {
    root.SimplexADE = root.SimplexADE || {};
    Object.assign(root.SimplexADE, factory());
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  function escapeHtml(raw) {
    return String(raw == null ? "" : raw)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function formatCompactElapsed(ms) {
    const val = Math.max(0, Number(ms) || 0);
    const secs = Math.floor(val / 1000);
    if (secs < 60) return secs + "s";
    const mins = Math.floor(secs / 60);
    if (mins < 60) return mins + "m";
    const hrs = Math.floor(mins / 60);
    return hrs + "h" + (mins % 60 > 0 ? String(mins % 60).padStart(2, "0") + "m" : "");
  }

  function shortModelBadge(raw) {
    const m = String(raw || "").trim();
    if (!m) return "";
    const lower = m.toLowerCase();
    if (lower.includes("claude")) {
      const match = m.match(/(opus|sonnet|haiku)[-\s]*([\d.]+)?/i);
      if (match) return match[1].toLowerCase() + (match[2] ? "-" + match[2] : "");
      return "claude";
    }
    if (lower.includes("gemini")) {
      const match = m.match(/gemini[-\s]*([\d.]+[-\w]*)?/i);
      return match && match[1] ? "gem-" + match[1].slice(0, 8) : "gemini";
    }
    if (
      lower.includes("gpt") ||
      lower.startsWith("o1") ||
      lower.startsWith("o3") ||
      lower.startsWith("o4")
    ) {
      return m.split("/").pop().slice(0, 12);
    }
    const seg = m.split("/").pop();
    return seg.length > 12 ? seg.slice(0, 11) + "…" : seg;
  }

  function buildWorkerSwitcherItems(store, nowMs) {
    if (!store || !store.work) return [];
    const now = typeof nowMs === "number" ? nowMs : Date.now();
    const activeThread = store.activeThread || { type: "assistant", id: "assistant" };
    const seen = new Set();
    const workers = [];

    function pushBucket(list, bucket) {
      if (!Array.isArray(list)) return;
      for (let i = 0; i < list.length; i++) {
        const job = list[i];
        if (!job || !job.id || seen.has(job.id)) continue;
        seen.add(job.id);
        const state = String(job.state || bucket || "").toLowerCase();
        const isLive =
          bucket === "needs_you" ||
          bucket === "active" ||
          state === "running" ||
          state === "queued" ||
          state === "waiting";
        const isNeeds = bucket === "needs_you" || state === "needs_you";
        const isFailed = state === "failed" || state === "error";
        const dotClass = isNeeds ? "needs" : isLive ? "live" : isFailed ? "failed" : "done";
        const started = Number(job.started_at_ms || job.created_at_ms || job.updated_at_ms || 0);
        const elapsedMs =
          job.elapsed_ms != null
            ? Number(job.elapsed_ms)
            : isLive && started > 0
              ? Math.max(0, now - started)
              : 0;
        workers.push({
          id: job.id,
          type: "delegation",
          title: String(job.title || job.id),
          state: state || bucket,
          dotClass: dotClass,
          model: shortModelBadge(job.model || job.worker_model || ""),
          isLive: isLive,
          needsYou: isNeeds,
          unread: Boolean(job.unread || isNeeds),
          startedAtMs: started,
          elapsedLabel: elapsedMs > 0 ? formatCompactElapsed(elapsedMs) : "",
          active: activeThread.type === "delegation" && activeThread.id === job.id,
        });
      }
    }

    pushBucket(store.work.needs_you, "needs_you");
    pushBucket(store.work.active, "active");
    pushBucket(store.work.waiting, "waiting");
    pushBucket((store.work.recent || []).slice(0, 6), "recent");

    if (workers.length === 0) return [];

    const mainItem = {
      id: "assistant",
      type: "assistant",
      title: "Assistant",
      state: store.turn && store.turn.busy ? "running" : "idle",
      dotClass: store.turn && store.turn.busy ? "live" : "idle",
      model: shortModelBadge(store.model || ""),
      isLive: Boolean(store.turn && store.turn.busy),
      needsYou: false,
      unread: false,
      startedAtMs: 0,
      elapsedLabel: "",
      active: activeThread.type === "assistant",
    };

    return [mainItem].concat(workers.slice(0, 12));
  }

  function createRunControlController(host) {
    const doc = host.doc;
    const win = host.win;
    const queue = [];
    let queueSeq = 0;
    let pendingSteerItem = null;
    let workerTickerId = null;

    function getQueueBarEl() {
      return doc.getElementById("adeQueueBar");
    }
    function getWorkerBarEl() {
      return doc.getElementById("adeWorkerBar");
    }
    function getRedirectBtnEl() {
      return doc.getElementById("adeRedirectBtn");
    }

    function enqueuePrompt(item) {
      const text = String((item && item.text) || "").trim();
      const attachments = Array.isArray(item && item.attachments) ? item.attachments.slice() : [];
      if (!text && attachments.length === 0) return null;
      const rec = {
        id: "q_" + ++queueSeq,
        text: text,
        mode: (item && item.mode) || "agent",
        chips: Array.isArray(item && item.chips) ? item.chips.slice() : [],
        attachments: attachments,
        createdAt: Date.now(),
      };
      queue.push(rec);
      renderQueueBar();
      return rec;
    }

    function removeQueued(id) {
      const idx = queue.findIndex(function (q) {
        return q.id === id;
      });
      if (idx < 0) return false;
      queue.splice(idx, 1);
      renderQueueBar();
      return true;
    }

    function moveQueued(id, delta) {
      const idx = queue.findIndex(function (q) {
        return q.id === id;
      });
      const target = idx + delta;
      if (idx < 0 || target < 0 || target >= queue.length) return false;
      const tmp = queue[idx];
      queue[idx] = queue[target];
      queue[target] = tmp;
      renderQueueBar();
      return true;
    }

    function updateQueuedText(id, nextText) {
      const rec = queue.find(function (q) {
        return q.id === id;
      });
      if (!rec) return false;
      rec.text = String(nextText || "");
      return true;
    }

    function steerQueuedNow(id) {
      const idx = queue.findIndex(function (q) {
        return q.id === id;
      });
      if (idx < 0) return false;
      const item = queue.splice(idx, 1)[0];
      renderQueueBar();
      const store = host.getStore();
      if (store && store.turn && store.turn.busy) {
        pendingSteerItem = item;
        if (host.cancelTurn) host.cancelTurn({ silent: true });
        if (host.showToast) host.showToast("Interrupting turn to steer…");
      } else if (host.dispatchQueuedItem) {
        host.dispatchQueuedItem(item);
      }
      return true;
    }

    function interruptAndRedirect() {
      const store = host.getStore();
      const input = host.getComposerInput ? host.getComposerInput() : null;
      const draftText = input ? input.value.trim() : "";
      if (!store || !store.turn || !store.turn.busy) return false;
      if (draftText) {
        pendingSteerItem = {
          id: "redirect_" + ++queueSeq,
          text: draftText,
          mode: host.getMode ? host.getMode() : "agent",
          chips: host.getContextChips ? host.getContextChips() : [],
          attachments: [],
          fromComposer: true,
        };
      }
      if (host.cancelTurn) host.cancelTurn({ preserveDraft: true, silent: true });
      if (host.showToast) {
        host.showToast(
          draftText ? "Interrupting & redirecting (draft preserved)…" : "Turn interrupted"
        );
      }
      return true;
    }

    function onTurnBecameIdle() {
      if (pendingSteerItem) {
        const item = pendingSteerItem;
        pendingSteerItem = null;
        if (host.dispatchQueuedItem) host.dispatchQueuedItem(item);
        return true;
      }
      if (queue.length > 0) {
        const next = queue.shift();
        renderQueueBar();
        if (host.dispatchQueuedItem) host.dispatchQueuedItem(next);
        return true;
      }
      return false;
    }

    function renderQueueBar() {
      const bar = getQueueBarEl();
      if (!bar) return;
      const store = host.getStore();
      const isAssistant = !store || store.activeThread.type === "assistant";
      if (!isAssistant || queue.length === 0) {
        bar.classList.add("hidden");
        bar.innerHTML = "";
        return;
      }

      const rows = queue
        .map(function (item, idx) {
          const chipSummary =
            item.chips && item.chips.length > 0
              ? '<span class="ade-q-chip-count">@' + item.chips.length + "</span>"
              : "";
          return (
            '<div class="ade-queue-item" data-ade-qid="' +
            escapeHtml(item.id) +
            '">' +
            '<span class="ade-q-idx">' +
            (idx + 1) +
            "</span>" +
            '<input type="text" class="ade-q-input" data-ade-q-action="edit" data-ade-qid="' +
            escapeHtml(item.id) +
            '" value="' +
            escapeHtml(item.text) +
            '" aria-label="Queued follow-up ' +
            (idx + 1) +
            '" />' +
            chipSummary +
            '<div class="ade-q-actions">' +
            '<button type="button" class="ade-q-btn" data-ade-q-action="up" data-ade-qid="' +
            escapeHtml(item.id) +
            '"' +
            (idx === 0 ? " disabled" : "") +
            ' title="Move up" aria-label="Move up">↑</button>' +
            '<button type="button" class="ade-q-btn" data-ade-q-action="down" data-ade-qid="' +
            escapeHtml(item.id) +
            '"' +
            (idx === queue.length - 1 ? " disabled" : "") +
            ' title="Move down" aria-label="Move down">↓</button>' +
            '<button type="button" class="ade-q-steer" data-ade-q-action="steer" data-ade-qid="' +
            escapeHtml(item.id) +
            '" title="Interrupt current turn and run immediately">Steer</button>' +
            '<button type="button" class="ade-q-rm" data-ade-q-action="remove" data-ade-qid="' +
            escapeHtml(item.id) +
            '" aria-label="Remove queued prompt">×</button>' +
            "</div>" +
            "</div>"
          );
        })
        .join("");

      bar.innerHTML =
        '<div class="ade-queue-head">' +
        '<span class="ade-queue-title">Queued follow-ups (' +
        queue.length +
        ")</span>" +
        '<span class="ade-queue-hint">Runs next when turn completes</span>' +
        "</div>" +
        '<div class="ade-queue-list">' +
        rows +
        "</div>";
      bar.classList.remove("hidden");
    }

    function renderRedirectButton() {
      const btn = getRedirectBtnEl();
      if (!btn) return;
      const store = host.getStore();
      const input = host.getComposerInput ? host.getComposerInput() : null;
      const hasDraft = Boolean(input && input.value.trim().length > 0);
      const show = Boolean(
        store &&
          store.activeThread.type === "assistant" &&
          store.turn &&
          store.turn.busy &&
          hasDraft
      );
      btn.classList.toggle("hidden", !show);
    }

    function ensureWorkerTicker(hasLive) {
      if (!hasLive) {
        if (workerTickerId != null) {
          (win && win.clearInterval ? win.clearInterval : clearInterval)(workerTickerId);
          workerTickerId = null;
        }
        return;
      }
      if (workerTickerId != null) return;
      workerTickerId = (win && win.setInterval ? win.setInterval : setInterval)(function () {
        renderWorkerBar();
      }, 5000);
    }

    function renderWorkerBar() {
      const bar = getWorkerBarEl();
      if (!bar) return;
      const store = host.getStore();
      const items = buildWorkerSwitcherItems(store, Date.now());
      if (items.length === 0) {
        bar.classList.add("hidden");
        bar.innerHTML = "";
        ensureWorkerTicker(false);
        return;
      }
      const hasLive = items.some(function (it) {
        return it.isLive;
      });
      ensureWorkerTicker(hasLive);

      const pills = items
        .map(function (it) {
          const cls =
            "ade-worker-pill" + (it.active ? " active" : "") + (it.needsYou ? " needs-you" : "");
          return (
            '<button type="button" class="' +
            cls +
            '" data-ade-worker-type="' +
            escapeHtml(it.type) +
            '" data-ade-worker-id="' +
            escapeHtml(it.id) +
            '" aria-pressed="' +
            (it.active ? "true" : "false") +
            '" title="' +
            escapeHtml(it.title + (it.state ? " · " + it.state : "")) +
            '">' +
            '<span class="ade-worker-dot dot-' +
            escapeHtml(it.dotClass) +
            '" aria-hidden="true"></span>' +
            '<span class="ade-worker-name">' +
            escapeHtml(it.title) +
            "</span>" +
            (it.model ? '<span class="ade-worker-model">' + escapeHtml(it.model) + "</span>" : "") +
            (it.elapsedLabel
              ? '<span class="ade-worker-time">' + escapeHtml(it.elapsedLabel) + "</span>"
              : "") +
            (it.needsYou ? '<span class="ade-worker-needs">Needs you</span>' : "") +
            "</button>"
          );
        })
        .join("");

      bar.innerHTML =
        '<div class="ade-worker-track" role="tablist" aria-label="Parallel worker threads">' +
        pills +
        "</div>";
      bar.classList.remove("hidden");
    }

    function bindEvents() {
      const qBar = getQueueBarEl();
      if (qBar) {
        qBar.addEventListener("click", function (e) {
          const btn = e.target && e.target.closest ? e.target.closest("[data-ade-q-action]") : null;
          if (!btn) return;
          const action = btn.getAttribute("data-ade-q-action");
          const qid = btn.getAttribute("data-ade-qid") || "";
          if (action === "remove") removeQueued(qid);
          else if (action === "up") moveQueued(qid, -1);
          else if (action === "down") moveQueued(qid, 1);
          else if (action === "steer") steerQueuedNow(qid);
        });
        qBar.addEventListener("input", function (e) {
          const inp = e.target;
          if (!inp || !inp.getAttribute || inp.getAttribute("data-ade-q-action") !== "edit") return;
          updateQueuedText(inp.getAttribute("data-ade-qid") || "", inp.value);
        });
      }
      const wBar = getWorkerBarEl();
      if (wBar) {
        wBar.addEventListener("click", function (e) {
          const btn =
            e.target && e.target.closest ? e.target.closest("[data-ade-worker-id]") : null;
          if (!btn) return;
          const type = btn.getAttribute("data-ade-worker-type");
          const id = btn.getAttribute("data-ade-worker-id");
          if (type === "assistant") {
            if (host.selectAssistantThread) host.selectAssistantThread();
          } else if (id) {
            if (host.openDelegationThread) host.openDelegationThread(id);
          }
        });
      }
      const redirectBtn = getRedirectBtnEl();
      if (redirectBtn) {
        redirectBtn.addEventListener("click", function () {
          interruptAndRedirect();
        });
      }
    }

    bindEvents();

    return {
      getQueue: function () {
        return queue.slice();
      },
      enqueuePrompt: enqueuePrompt,
      removeQueued: removeQueued,
      moveQueued: moveQueued,
      steerQueuedNow: steerQueuedNow,
      interruptAndRedirect: interruptAndRedirect,
      onTurnBecameIdle: onTurnBecameIdle,
      render: function () {
        renderQueueBar();
        renderRedirectButton();
        renderWorkerBar();
      },
      destroy: function () {
        ensureWorkerTicker(false);
      },
    };
  }

  return {
    formatCompactElapsed: formatCompactElapsed,
    shortModelBadge: shortModelBadge,
    buildWorkerSwitcherItems: buildWorkerSwitcherItems,
    createRunControlController: createRunControlController,
  };
});
