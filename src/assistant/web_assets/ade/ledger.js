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

  function formatLedgerElapsed(ms) {
    const val = Math.max(0, Number(ms) || 0);
    if (val < 1000) return val < 100 ? "0.1s" : (val / 1000).toFixed(1) + "s";
    if (val < 60000) return (val / 1000).toFixed(1) + "s";
    const mins = Math.floor(val / 60000);
    const secs = Math.floor((val % 60000) / 1000);
    return mins + "m " + String(secs).padStart(2, "0") + "s";
  }

  function normalizeStepState(raw) {
    const s = String(raw || "")
      .trim()
      .toLowerCase();
    if (s === "running" || s === "in_progress" || s === "pending") return "running";
    if (s === "failed" || s === "error") return "failed";
    if (s === "denied" || s === "rejected") return "denied";
    return "done";
  }

  function classifyToolStep(entry) {
    const card = (entry && entry.tool_card) || {};
    const name = String(card.tool_name || "")
      .trim()
      .toLowerCase();
    const rawCmd = String(card.command || "").trim();
    const singleCmd = rawCmd.replace(/\s+/g, " ").trim();
    const rawOut = String(card.output || "").trimEnd();
    const state = normalizeStepState(card.state);

    let category = "tool";
    let icon = "·";
    let verb = "Call";
    let target = singleCmd || name || String((entry && entry.text) || "step");

    if (name === "bash" || name === "shell" || name === "terminal") {
      category = "bash";
      icon = "$";
      verb = "Run";
      target = singleCmd || "shell command";
    } else if (name.includes("read") || name === "view_file" || name === "cat") {
      category = "read";
      icon = "◇";
      verb = "Read";
    } else if (name.includes("write") || name.includes("edit") || name.includes("patch")) {
      category = "edit";
      icon = "✎";
      verb = "Edit";
    } else if (
      name.includes("browser") ||
      name.includes("playwright") ||
      singleCmd.includes("agent-browser")
    ) {
      category = "browser";
      icon = "◎";
      verb = "Browse";
    } else if (name.includes("delegate") || name === "park") {
      category = "delegate";
      icon = "⋔";
      verb = "Delegate";
    } else if (name === "recall") {
      category = "read";
      icon = "⌕";
      verb = "Recall";
    } else if (name === "codemode") {
      if (/\bwriteFile\s*\(/.test(rawCmd)) {
        category = "edit";
        icon = "✎";
        verb = "Write";
        const m = rawCmd.match(/writeFile\s*\(\s*['"`]([^'"`]+)['"`]/);
        if (m) target = m[1];
      } else if (/\breadFile\s*\(/.test(rawCmd)) {
        category = "read";
        icon = "◇";
        verb = "Read";
        const m = rawCmd.match(/readFile\s*\(\s*['"`]([^'"`]+)['"`]/);
        if (m) target = m[1];
      } else if (/\bbash\s*\(/.test(rawCmd)) {
        category = "bash";
        icon = "$";
        verb = "Run";
        const m = rawCmd.match(/bash\s*\(\s*['"`]([^'"`]+)['"`]/);
        if (m) target = m[1];
      } else if (/\bdelegate\./.test(rawCmd)) {
        category = "delegate";
        icon = "⋔";
        verb = "Delegate";
      } else {
        category = "tool";
        icon = "λ";
        verb = "Exec";
      }
    } else if (name.includes("mcp")) {
      category = "mcp";
      icon = "⊞";
      verb = "MCP";
    }

    if (target.length > 96) {
      target = target.slice(0, 95) + "…";
    }

    const outputLines = rawOut ? rawOut.split(/\r?\n/).length : 0;
    const statusLabel =
      state === "running"
        ? "running"
        : state === "failed"
          ? card.exit_code != null
            ? "exit " + card.exit_code
            : "failed"
          : state === "denied"
            ? "denied"
            : "ok";

    const startedAtMs = Number(card.started_at_ms || (entry && entry.ts_ms) || 0);
    const elapsedMs = card.elapsed_ms != null ? Number(card.elapsed_ms) : 0;

    return {
      category: category,
      icon: icon,
      verb: verb,
      target: target,
      toolName: String(card.tool_name || "").trim(),
      state: state,
      statusLabel: statusLabel,
      exitCode: card.exit_code != null ? card.exit_code : null,
      startedAtMs: startedAtMs,
      elapsedMs: elapsedMs,
      outputLineCount: outputLines,
      rawCommand: rawCmd,
      rawOutput: rawOut,
    };
  }

  function enhanceToolCardElement(wrapperEl, entry, docObj) {
    const ownerDoc = docObj || (wrapperEl && wrapperEl.ownerDocument) || null;
    if (!wrapperEl || !entry || !entry.tool_card) return;
    if (!ownerDoc) return;
    const cardEl = wrapperEl.querySelector(".tool-card");
    if (!cardEl) return;
    const step = classifyToolStep(entry);
    cardEl.classList.add("ade-ledger-row", "ade-cat-" + step.category);

    const toggle = cardEl.querySelector(".tool-card-toggle");
    if (toggle) {
      const main = toggle.querySelector(".tool-card-main");
      if (main && !main.querySelector(".ade-ledger-verb")) {
        const hasReasoning = Boolean(main.querySelector(".tool-reason-lines, .tool-reason-lead"));
        if (!hasReasoning) {
          main.innerHTML =
            '<span class="ade-ledger-verb">' +
            escapeHtml(step.verb) +
            "</span>" +
            '<span class="ade-ledger-target" title="' +
            escapeHtml(step.rawCommand || step.target) +
            '">' +
            escapeHtml(step.target) +
            "</span>";
        }
      }

      const glyphEl = toggle.querySelector(".tool-glyph");
      if (glyphEl && !glyphEl.classList.contains("nested-dot")) {
        glyphEl.textContent = step.icon;
      }

      const tail = toggle.querySelector(".tool-card-tail");
      if (tail) {
        let timerEl = tail.querySelector(".ade-ledger-timer");
        if (!timerEl) {
          timerEl = ownerDoc.createElement("span");
          timerEl.className = "ade-ledger-timer";
          const chevron = tail.querySelector(".tool-card-chevron");
          tail.insertBefore(timerEl, chevron || null);
        }
        const now = Date.now();
        const liveMs =
          step.state === "running" && step.startedAtMs > 0
            ? Math.max(step.elapsedMs, now - step.startedAtMs)
            : step.elapsedMs;
        timerEl.setAttribute("data-running", step.state === "running" ? "true" : "false");
        if (step.startedAtMs > 0) timerEl.setAttribute("data-started-ms", String(step.startedAtMs));
        timerEl.textContent =
          step.state === "running" || liveMs > 0 ? formatLedgerElapsed(liveMs) : "";

        let badgeEl = tail.querySelector(".ade-ledger-badge");
        if (!badgeEl) {
          badgeEl = ownerDoc.createElement("span");
          badgeEl.className = "ade-ledger-badge";
          tail.insertBefore(badgeEl, timerEl);
        }
        badgeEl.className = "ade-ledger-badge state-" + step.state;
        badgeEl.textContent = step.statusLabel;

        if (step.outputLineCount > 0) {
          let linesBadge = tail.querySelector(".ade-ledger-lines");
          if (!linesBadge) {
            linesBadge = ownerDoc.createElement("span");
            linesBadge.className = "ade-ledger-lines";
            tail.insertBefore(linesBadge, badgeEl);
          }
          linesBadge.textContent = step.outputLineCount + "L";
        }
      }
    }

    const bodyEl = cardEl.querySelector(".tool-card-body");
    if (bodyEl && step.rawOutput && !bodyEl.querySelector(".ade-copy-output-btn")) {
      const firstLabel = bodyEl.querySelector(".tool-detail-section:last-child .tool-detail-label");
      if (firstLabel) {
        const btn = ownerDoc.createElement("button");
        btn.type = "button";
        btn.className = "ade-copy-output-btn";
        btn.textContent = "Copy output";
        btn.setAttribute("data-ade-copy-output", "1");
        firstLabel.appendChild(btn);
      }
    }
  }

  function createLedgerTicker(doc, win) {
    let timerId = null;

    function tick() {
      if (!doc || !doc.querySelectorAll) {
        stop();
        return;
      }
      const running = doc.querySelectorAll('.ade-ledger-timer[data-running="true"]');
      if (!running || running.length === 0) {
        stop();
        return;
      }
      const now = Date.now();
      for (let i = 0; i < running.length; i++) {
        const el = running[i];
        const started = Number(el.getAttribute("data-started-ms") || 0);
        if (started > 0) {
          el.textContent = formatLedgerElapsed(Math.max(100, now - started));
        }
      }
    }

    function ensureRunning() {
      if (timerId != null) return;
      if (!doc || !doc.querySelector) return;
      if (!doc.querySelector('.ade-ledger-timer[data-running="true"]')) return;
      timerId = (win && win.setInterval ? win.setInterval : setInterval)(tick, 200);
    }

    function stop() {
      if (timerId != null) {
        (win && win.clearInterval ? win.clearInterval : clearInterval)(timerId);
        timerId = null;
      }
    }

    return {
      ensureRunning: ensureRunning,
      tick: tick,
      stop: stop,
    };
  }

  return {
    formatLedgerElapsed: formatLedgerElapsed,
    classifyToolStep: classifyToolStep,
    enhanceToolCardElement: enhanceToolCardElement,
    createLedgerTicker: createLedgerTicker,
  };
});
