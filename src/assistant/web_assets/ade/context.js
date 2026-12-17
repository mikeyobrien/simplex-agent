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

  function detectAtTrigger(text, cursor) {
    const str = String(text || "");
    const pos =
      typeof cursor === "number" && cursor >= 0 ? Math.min(cursor, str.length) : str.length;
    let i = pos - 1;
    while (i >= 0) {
      const ch = str[i];
      if (ch === "@") {
        const prev = i > 0 ? str[i - 1] : "";
        if (prev && /[A-Za-z0-9._+-]/.test(prev)) return null;
        const query = str.slice(i + 1, pos);
        if (/\s/.test(query)) return null;
        return { start: i, end: pos, query: query };
      }
      if (/\s/.test(ch)) return null;
      i -= 1;
    }
    return null;
  }

  function estimateTokens(value) {
    if (typeof value === "number" && Number.isFinite(value)) {
      if (value <= 0) return 0;
      return Math.max(1, Math.ceil(value / 4));
    }
    const str = String(value || "");
    if (!str.length) return 0;
    return Math.max(1, Math.ceil(str.length / 4));
  }

  function getModelContextLimit(modelName) {
    const m = String(modelName || "").toLowerCase();
    if (!m) return 200000;
    if (m.includes("gemini")) return 1000000;
    if (m.includes("claude")) return 200000;
    if (m.includes("gpt-5") || m.includes("o3") || m.includes("o4")) return 200000;
    if (m.includes("gpt-4.1")) return 1000000;
    if (m.includes("gpt-4") || m.includes("o1") || m.includes("deepseek") || m.includes("qwen"))
      return 128000;
    return 200000;
  }

  function formatTokenCount(n) {
    const num = Math.max(0, Math.round(Number(n) || 0));
    if (num >= 1000000) return (num / 1000000).toFixed(num >= 10000000 ? 0 : 1) + "M";
    if (num >= 1000) return (num / 1000).toFixed(num >= 10000 ? 0 : 1) + "k";
    return String(num);
  }

  function calculateTokenBudget(opts) {
    const o = opts || {};
    const draftTokens = estimateTokens(o.draftText || "");
    let contextTokens = 0;
    const chips = Array.isArray(o.chips) ? o.chips : [];
    for (let i = 0; i < chips.length; i++) {
      const c = chips[i];
      if (!c) continue;
      if (c.est_tokens != null && Number.isFinite(Number(c.est_tokens))) {
        contextTokens += Math.max(0, Number(c.est_tokens));
      } else if (c.bytes != null) {
        contextTokens += estimateTokens(Number(c.bytes));
      } else {
        contextTokens += 120;
      }
    }
    const attachments = Array.isArray(o.attachments) ? o.attachments : [];
    for (let i = 0; i < attachments.length; i++) {
      const a = attachments[i];
      if (!a) continue;
      const mime = String((a.meta && a.meta.mime) || a.mime || "");
      if (mime.startsWith("image/")) {
        contextTokens += 1200;
      } else {
        contextTokens += estimateTokens(Number((a.meta && a.meta.size) || a.size || 2000));
      }
    }
    let conversationTokens = 0;
    const entries = Array.isArray(o.entries) ? o.entries : [];
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i];
      if (!e) continue;
      conversationTokens += estimateTokens(e.text || "");
      if (e.tool_card) {
        conversationTokens += estimateTokens(e.tool_card.command || "");
        conversationTokens += Math.min(4000, estimateTokens(e.tool_card.output || ""));
      }
    }
    const totalTokens = draftTokens + contextTokens + conversationTokens;
    const limitTokens = getModelContextLimit(o.model);
    const ratio = limitTokens > 0 ? Math.min(1, totalTokens / limitTokens) : 0;
    const level = ratio >= 0.88 ? "high" : ratio >= 0.68 ? "warn" : "ok";
    return {
      draftTokens: draftTokens,
      contextTokens: contextTokens,
      conversationTokens: conversationTokens,
      totalTokens: totalTokens,
      limitTokens: limitTokens,
      pct: Math.round(ratio * 100),
      level: level,
    };
  }

  function formatContextInjectionBlock(chips) {
    if (!Array.isArray(chips) || chips.length === 0) return "";
    const lines = ["[Context]"];
    for (let i = 0; i < chips.length; i++) {
      const c = chips[i];
      if (!c) continue;
      if (c.kind === "git_diff") {
        lines.push("- @diff:" + c.path + (c.status ? " (" + c.status + ")" : ""));
      } else if (c.kind === "delegation") {
        lines.push("- @" + (c.id || c.path) + (c.state ? " (" + c.state + ")" : ""));
      } else if (c.kind === "dir") {
        lines.push("- @" + String(c.path || "").replace(/\/+$/, "") + "/");
      } else if (c.kind === "image") {
        lines.push("- @image:" + (c.label || c.path || "attachment"));
      } else {
        lines.push("- @" + c.path);
      }
    }
    return lines.join("\n");
  }

  function kindMeta(kind) {
    switch (kind) {
      case "git_diff":
        return { glyph: "±", tag: "diff" };
      case "delegation":
        return { glyph: "⋔", tag: "worker" };
      case "dir":
        return { glyph: "▤", tag: "dir" };
      case "image":
        return { glyph: "▣", tag: "image" };
      default:
        return { glyph: "◇", tag: "file" };
    }
  }

  function createContextController(host) {
    const doc = host.doc;
    const chips = [];
    let activeTrigger = null;
    let pickerItems = [];
    let selectedIdx = 0;
    let fetchTimer = null;
    let fetchSeq = 0;
    let lastWorkspaceMeta = { is_git_repo: false, branch: null, head_sha: null };

    function getMenuEl() {
      return doc.getElementById("atContextMenu");
    }
    function getBarEl() {
      return doc.getElementById("adeWorkingSetBar");
    }
    function getInputEl() {
      return host.getComposerInput();
    }

    function chipKey(item) {
      return String(item.kind || "file") + "::" + String(item.id || item.path || item.label || "");
    }

    function addChip(item) {
      if (!item) return false;
      const key = chipKey(item);
      if (
        chips.some(function (c) {
          return chipKey(c) === key;
        })
      )
        return false;
      chips.push({
        kind: item.kind || "file",
        path: item.path || item.id || item.label || "",
        id: item.id || null,
        label: item.label || item.path || "",
        status: item.status || null,
        state: item.state || null,
        bytes: Number(item.bytes) || 0,
        est_tokens:
          item.est_tokens != null
            ? Number(item.est_tokens)
            : estimateTokens(Number(item.bytes) || 0),
      });
      renderWorkingSetBar();
      if (host.onContextChanged) host.onContextChanged();
      return true;
    }

    function removeChipByKey(key) {
      const idx = chips.findIndex(function (c) {
        return chipKey(c) === key;
      });
      if (idx < 0) return false;
      chips.splice(idx, 1);
      renderWorkingSetBar();
      if (host.onContextChanged) host.onContextChanged();
      return true;
    }

    function clearChips() {
      if (chips.length === 0) return;
      chips.length = 0;
      renderWorkingSetBar();
      if (host.onContextChanged) host.onContextChanged();
    }

    function hidePicker() {
      if (fetchTimer) {
        clearTimeout(fetchTimer);
        fetchTimer = null;
      }
      fetchSeq += 1;
      activeTrigger = null;
      pickerItems = [];
      selectedIdx = 0;
      const menu = getMenuEl();
      if (menu) {
        menu.classList.add("hidden");
        menu.innerHTML = "";
      }
    }

    function fallbackLocalItems(query) {
      const store = host.getStore();
      const q = String(query || "").toLowerCase();
      const out = [];
      if (store && store.work) {
        const lists = [
          store.work.needs_you || [],
          store.work.active || [],
          store.work.waiting || [],
          store.work.recent || [],
        ];
        const seen = new Set();
        for (let l = 0; l < lists.length; l++) {
          for (let i = 0; i < lists[l].length; i++) {
            const job = lists[l][i];
            if (!job || !job.id || seen.has(job.id)) continue;
            seen.add(job.id);
            const lbl = job.id + " · " + (job.title || job.id);
            if (!q || lbl.toLowerCase().includes(q) || job.id.toLowerCase().includes(q)) {
              out.push({
                kind: "delegation",
                id: job.id,
                path: job.id,
                label: lbl,
                state: job.state || "active",
                est_tokens: 250,
              });
            }
          }
        }
      }
      return out.slice(0, 12);
    }

    function renderPicker() {
      const menu = getMenuEl();
      if (!menu) return;
      if (!activeTrigger) {
        menu.classList.add("hidden");
        menu.innerHTML = "";
        return;
      }
      if (pickerItems.length === 0) {
        menu.innerHTML =
          '<div class="ade-at-header">' +
          "<span>Attach context</span>" +
          '<span class="ade-at-hint">↑↓ · Enter/Tab · Esc</span>' +
          "</div>" +
          '<div class="ade-at-empty">No matching files, diffs, or workers</div>';
        menu.classList.remove("hidden");
        return;
      }
      const maxShown = Math.min(pickerItems.length, 10);
      if (selectedIdx >= maxShown) selectedIdx = 0;
      if (selectedIdx < 0) selectedIdx = maxShown - 1;

      const rows = pickerItems.slice(0, 10).map(function (item, idx) {
        const meta = kindMeta(item.kind);
        const isSel = idx === selectedIdx;
        const tok = item.est_tokens > 0 ? "~" + formatTokenCount(item.est_tokens) + "t" : "";
        const badge =
          item.kind === "git_diff" && item.status
            ? item.status
            : item.kind === "delegation" && item.state
              ? item.state
              : meta.tag;
        return (
          '<button type="button" class="ade-at-item' +
          (isSel ? " selected" : "") +
          '" role="option" aria-selected="' +
          (isSel ? "true" : "false") +
          '" data-ade-at-idx="' +
          idx +
          '">' +
          '<span class="ade-at-glyph kind-' +
          escapeHtml(item.kind) +
          '" aria-hidden="true">' +
          escapeHtml(meta.glyph) +
          "</span>" +
          '<span class="ade-at-label">' +
          escapeHtml(item.label || item.path) +
          "</span>" +
          '<span class="ade-at-meta">' +
          (tok ? '<span class="ade-at-tok">' + escapeHtml(tok) + "</span>" : "") +
          '<span class="ade-at-badge">' +
          escapeHtml(badge) +
          "</span>" +
          "</span>" +
          "</button>"
        );
      });
      menu.innerHTML =
        '<div class="ade-at-header">' +
        "<span>Attach context" +
        (activeTrigger.query ? " · @" + escapeHtml(activeTrigger.query) : "") +
        "</span>" +
        '<span class="ade-at-hint">↑↓ · Enter · Esc</span>' +
        "</div>" +
        '<div class="ade-at-list">' +
        rows.join("") +
        "</div>";
      menu.classList.remove("hidden");
    }

    async function fetchContextItems(query) {
      const seq = ++fetchSeq;
      const localItems = fallbackLocalItems(query);
      if (typeof host.apiFetch !== "function") {
        pickerItems = localItems;
        selectedIdx = 0;
        renderPicker();
        return;
      }
      try {
        const url = "/api/workspace/context?q=" + encodeURIComponent(query || "") + "&limit=24";
        const resp = await host.apiFetch(url, { method: "GET" });
        if (seq !== fetchSeq || !activeTrigger) return;
        if (!resp || !resp.ok) {
          pickerItems = localItems;
          renderPicker();
          return;
        }
        const data = await resp.json();
        if (seq !== fetchSeq || !activeTrigger) return;
        lastWorkspaceMeta = {
          is_git_repo: Boolean(data && data.is_git_repo),
          branch: data && data.branch ? String(data.branch) : null,
          head_sha: data && data.head_sha ? String(data.head_sha) : null,
        };
        const items = Array.isArray(data && data.items) ? data.items : [];
        pickerItems = items.length > 0 ? items : localItems;
        selectedIdx = 0;
        renderPicker();
      } catch (_) {
        if (seq !== fetchSeq || !activeTrigger) return;
        pickerItems = localItems;
        renderPicker();
      }
    }

    function applySelection(idx) {
      const item = pickerItems[idx];
      if (!item) return false;
      const input = getInputEl();
      if (input && activeTrigger) {
        const val = input.value;
        const before = val.slice(0, activeTrigger.start);
        const after = val.slice(activeTrigger.end);
        const nextVal = (before + after.replace(/^\s+/, "")).replace(/\s{2,}/g, " ");
        input.value = nextVal;
        const nextPos = Math.min(before.length, nextVal.length);
        try {
          input.setSelectionRange(nextPos, nextPos);
        } catch (_) {}
      }
      addChip(item);
      hidePicker();
      if (host.onComposerMutated) host.onComposerMutated();
      return true;
    }

    function openPickerManual() {
      const input = getInputEl();
      if (!input) return;
      const val = input.value;
      const pos = typeof input.selectionStart === "number" ? input.selectionStart : val.length;
      const needSpace = pos > 0 && !/\s/.test(val[pos - 1]);
      const ins = needSpace ? " @" : "@";
      input.value = val.slice(0, pos) + ins + val.slice(pos);
      const nextPos = pos + ins.length;
      try {
        input.focus();
        input.setSelectionRange(nextPos, nextPos);
      } catch (_) {}
      onInput();
    }

    function onInput() {
      const store = host.getStore();
      if (!store || store.activeThread.type !== "assistant") {
        hidePicker();
        renderWorkingSetBar();
        return;
      }
      const input = getInputEl();
      if (!input) return;
      const trigger = detectAtTrigger(input.value, input.selectionStart);
      if (!trigger) {
        hidePicker();
        renderWorkingSetBar();
        return;
      }
      const queryChanged = !activeTrigger || activeTrigger.query !== trigger.query;
      activeTrigger = trigger;
      if (queryChanged) {
        if (fetchTimer) clearTimeout(fetchTimer);
        pickerItems = fallbackLocalItems(trigger.query);
        renderPicker();
        fetchTimer = setTimeout(function () {
          fetchTimer = null;
          fetchContextItems(trigger.query);
        }, 60);
      }
      renderWorkingSetBar();
    }

    function onKeydown(e) {
      if (!activeTrigger) return false;
      if (e.key === "Escape") {
        e.preventDefault();
        hidePicker();
        return true;
      }
      if (pickerItems.length === 0) return false;
      const maxShown = Math.min(pickerItems.length, 10);
      if (e.key === "ArrowDown") {
        e.preventDefault();
        selectedIdx = (selectedIdx + 1) % maxShown;
        renderPicker();
        return true;
      }
      if (e.key === "ArrowUp") {
        e.preventDefault();
        selectedIdx = (selectedIdx - 1 + maxShown) % maxShown;
        renderPicker();
        return true;
      }
      if (e.key === "Tab" || (e.key === "Enter" && !e.shiftKey && !e.isComposing)) {
        e.preventDefault();
        applySelection(selectedIdx);
        return true;
      }
      return false;
    }

    function renderWorkingSetBar() {
      const bar = getBarEl();
      if (!bar) return;
      const store = host.getStore();
      const isAssistant = !store || store.activeThread.type === "assistant";
      if (!isAssistant) {
        bar.classList.add("hidden");
        return;
      }
      const input = getInputEl();
      const budget = calculateTokenBudget({
        draftText: input ? input.value : "",
        chips: chips,
        attachments: store ? store.pendingAttachments : [],
        entries: store ? store.entries : [],
        model: store ? store.model : "",
      });

      const hasChips = chips.length > 0;
      const hasContextUsage = budget.totalTokens > 0;
      bar.classList.remove("hidden");

      const chipsHtml = chips
        .map(function (c) {
          const key = chipKey(c);
          const meta = kindMeta(c.kind);
          const shortLabel =
            c.kind === "git_diff"
              ? "diff:" + c.path.split("/").pop()
              : c.kind === "delegation"
                ? c.id || c.path
                : c.path;
          const tokStr = c.est_tokens > 0 ? " " + formatTokenCount(c.est_tokens) + "t" : "";
          return (
            '<span class="ade-ctx-chip kind-' +
            escapeHtml(c.kind) +
            '" title="' +
            escapeHtml(c.label || c.path) +
            '">' +
            '<span class="ade-ctx-chip-glyph" aria-hidden="true">' +
            escapeHtml(meta.glyph) +
            "</span>" +
            '<span class="ade-ctx-chip-label">@' +
            escapeHtml(shortLabel) +
            "</span>" +
            (tokStr ? '<span class="ade-ctx-chip-tok">' + escapeHtml(tokStr) + "</span>" : "") +
            '<button type="button" class="ade-ctx-chip-rm" data-ade-remove-chip="' +
            escapeHtml(key) +
            '" aria-label="Remove ' +
            escapeHtml(shortLabel) +
            '">×</button>' +
            "</span>"
          );
        })
        .join("");

      const budgetTitle =
        "Estimated context: " +
        formatTokenCount(budget.totalTokens) +
        " / " +
        formatTokenCount(budget.limitTokens) +
        " tokens (conversation " +
        formatTokenCount(budget.conversationTokens) +
        ", attached " +
        formatTokenCount(budget.contextTokens) +
        ", draft " +
        formatTokenCount(budget.draftTokens) +
        ")";

      bar.innerHTML =
        '<div class="ade-ws-left">' +
        '<button type="button" class="ade-at-trigger-btn" data-ade-action="open-at-picker" title="Attach workspace file, diff, or worker (@)">@ Context</button>' +
        (hasChips
          ? '<div class="ade-ctx-chips" role="list" aria-label="Attached context chips">' +
            chipsHtml +
            "</div>"
          : "") +
        "</div>" +
        '<div class="ade-ws-budget level-' +
        escapeHtml(budget.level) +
        '" title="' +
        escapeHtml(budgetTitle) +
        '">' +
        '<span class="ade-budget-text">' +
        escapeHtml(
          hasContextUsage
            ? formatTokenCount(budget.totalTokens) + " / " + formatTokenCount(budget.limitTokens)
            : "0 / " + formatTokenCount(budget.limitTokens)
        ) +
        "</span>" +
        '<progress class="ade-budget-meter" aria-hidden="true" max="100" value="' +
        Math.max(2, Math.min(100, budget.pct)) +
        '"></progress>' +
        "</div>";
    }

    function bindEvents() {
      const menu = getMenuEl();
      if (menu) {
        menu.addEventListener("mousedown", function (e) {
          const btn = e.target && e.target.closest ? e.target.closest("[data-ade-at-idx]") : null;
          if (!btn) return;
          e.preventDefault();
          applySelection(Number(btn.getAttribute("data-ade-at-idx")));
        });
      }
      const bar = getBarEl();
      if (bar) {
        bar.addEventListener("click", function (e) {
          const rmBtn =
            e.target && e.target.closest ? e.target.closest("[data-ade-remove-chip]") : null;
          if (rmBtn) {
            removeChipByKey(rmBtn.getAttribute("data-ade-remove-chip"));
            return;
          }
          const openBtn =
            e.target && e.target.closest
              ? e.target.closest('[data-ade-action="open-at-picker"]')
              : null;
          if (openBtn) {
            openPickerManual();
          }
        });
      }
      if (doc) {
        doc.addEventListener("click", function (e) {
          if (!activeTrigger) return;
          const menuEl = getMenuEl();
          const inputEl = getInputEl();
          const barEl = getBarEl();
          if (menuEl && menuEl.contains(e.target)) return;
          if (inputEl && inputEl.contains(e.target)) return;
          if (barEl && barEl.contains(e.target)) return;
          hidePicker();
        });
      }
    }

    bindEvents();

    return {
      getChips: function () {
        return chips.slice();
      },
      addChip: addChip,
      removeChipByKey: removeChipByKey,
      clearChips: clearChips,
      formatContextBlock: function () {
        return formatContextInjectionBlock(chips);
      },
      isPickerOpen: function () {
        return Boolean(activeTrigger);
      },
      openPickerManual: openPickerManual,
      hidePicker: hidePicker,
      onInput: onInput,
      onKeydown: onKeydown,
      render: renderWorkingSetBar,
      getWorkspaceMeta: function () {
        return lastWorkspaceMeta;
      },
    };
  }

  return {
    detectAtTrigger: detectAtTrigger,
    estimateTokens: estimateTokens,
    getModelContextLimit: getModelContextLimit,
    formatTokenCount: formatTokenCount,
    calculateTokenBudget: calculateTokenBudget,
    formatContextInjectionBlock: formatContextInjectionBlock,
    createContextController: createContextController,
  };
});
