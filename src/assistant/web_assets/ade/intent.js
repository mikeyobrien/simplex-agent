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

  const MODES = [
    {
      id: "ask",
      label: "Ask",
      desc: "Read-only advisory (no file edits)",
      prefix:
        "[Mode: Ask — read-only advisory. Answer concisely without modifying files or running mutating commands.]",
    },
    {
      id: "plan",
      label: "Plan",
      desc: "Propose an editable plan before acting",
      prefix:
        "[Mode: Plan — propose a concise numbered plan under a ## Plan heading with scope and checklist steps before making changes.]",
    },
    {
      id: "agent",
      label: "Agent",
      desc: "Standard Simplex execution",
      prefix: "",
    },
    {
      id: "yolo",
      label: "YOLO",
      desc: "Autonomous proceed",
      prefix:
        "[Mode: YOLO — proceed autonomously end-to-end without pausing for routine confirmations.]",
    },
  ];

  function normalizeMode(raw) {
    const val = String(raw || "")
      .trim()
      .toLowerCase();
    for (let i = 0; i < MODES.length; i++) {
      if (MODES[i].id === val) return val;
    }
    return "agent";
  }

  function getModeSpec(modeId) {
    const norm = normalizeMode(modeId);
    for (let i = 0; i < MODES.length; i++) {
      if (MODES[i].id === norm) return MODES[i];
    }
    return MODES[2];
  }

  function applyModePrefix(modeId, text) {
    const spec = getModeSpec(modeId);
    const body = String(text || "").trim();
    if (!body) return "";
    if (!spec.prefix) return body;
    if (body.startsWith("[Mode:")) return body;
    return spec.prefix + "\n\n" + body;
  }

  function extractPlanFromMarkdown(markdown, opts) {
    const text = String(markdown || "");
    if (!text.trim()) return null;
    const o = opts || {};
    const lines = text.split(/\r?\n/);

    let headingIdx = -1;
    let title = "Execution Plan";
    let inFence = false;
    for (let i = 0; i < lines.length; i++) {
      const trimmed = lines[i].trim();
      if (/^```|^~~~/.test(trimmed)) {
        inFence = !inFence;
        continue;
      }
      if (inFence) continue;
      const hm = trimmed.match(
        /^(?:#{1,4}\s+|\*\*)(.*?(?:plan|checklist|steps|roadmap).*?)(?:\*\*:?|:)?$/i
      );
      if (hm) {
        headingIdx = i;
        title = hm[1].replace(/\*\*/g, "").replace(/:+$/, "").trim() || "Execution Plan";
        break;
      }
    }

    const startLine = headingIdx >= 0 ? headingIdx + 1 : 0;
    const steps = [];
    const scopeLines = [];
    inFence = false;
    let seenStep = false;

    for (let i = startLine; i < lines.length; i++) {
      const raw = lines[i];
      const trimmed = raw.trim();
      if (/^```|^~~~/.test(trimmed)) {
        inFence = !inFence;
        continue;
      }
      if (inFence) continue;
      if (seenStep && /^#{1,4}\s+/.test(trimmed)) break;

      const checkMatch = trimmed.match(/^[-*+]\s+\[([ xX])\]\s+(.+)$/);
      const numMatch = trimmed.match(/^(\d+)[.)]\s+(.+)$/);
      const bulletMatch = headingIdx >= 0 ? trimmed.match(/^[-*+]\s+(.+)$/) : null;

      if (checkMatch) {
        seenStep = true;
        steps.push({
          id: "step_" + (steps.length + 1),
          text: checkMatch[2].trim(),
          checked: checkMatch[1].toLowerCase() === "x",
        });
      } else if (numMatch) {
        seenStep = true;
        steps.push({
          id: "step_" + (steps.length + 1),
          text: numMatch[2].trim(),
          checked: false,
        });
      } else if (bulletMatch && steps.length < 16) {
        seenStep = true;
        steps.push({
          id: "step_" + (steps.length + 1),
          text: bulletMatch[1].trim(),
          checked: false,
        });
      } else if (!seenStep && trimmed.length > 0 && scopeLines.length < 2) {
        if (!/^#{1,6}\s+/.test(trimmed)) {
          scopeLines.push(trimmed.replace(/^scope:\s*/i, ""));
        }
      }
    }

    const hasExplicitHeading = headingIdx >= 0;
    const hasCheckboxes = /^-\s+\[[ xX]\]\s+/m.test(text);
    const minSteps = hasExplicitHeading || hasCheckboxes || o.inPlanMode ? 2 : 99;
    if (steps.length < minSteps) return null;

    return {
      title: title,
      scope: scopeLines.join(" ").slice(0, 220),
      steps: steps.slice(0, 16),
    };
  }

  function createIntentController(host) {
    const doc = host.doc;
    const win = host.win;
    const planStates = new Map();
    let currentMode = "agent";
    let lastStorageKey = "";

    function storageKey() {
      const store = host.getStore();
      const daemonKey =
        store && store.daemon && store.daemon.assistant_dir
          ? String(store.daemon.assistant_dir)
          : "default";
      return "simplex_ade_mode:" + daemonKey;
    }

    function loadPersistedMode() {
      const key = storageKey();
      if (key === lastStorageKey) return;
      lastStorageKey = key;
      try {
        if (win && win.localStorage) {
          const saved = win.localStorage.getItem(key);
          if (saved) currentMode = normalizeMode(saved);
        }
      } catch (_) {}
    }

    function persistMode() {
      const key = storageKey();
      lastStorageKey = key;
      try {
        if (win && win.localStorage) {
          win.localStorage.setItem(key, currentMode);
        }
      } catch (_) {}
    }

    function setMode(nextMode, opts) {
      const norm = normalizeMode(nextMode);
      const changed = norm !== currentMode;
      currentMode = norm;
      persistMode();
      renderModeBar();
      if (changed && !(opts && opts.silent) && host.onModeChanged) {
        host.onModeChanged(currentMode);
      }
      return currentMode;
    }

    function getMode() {
      loadPersistedMode();
      return currentMode;
    }

    function renderModeBar() {
      loadPersistedMode();
      const bar = doc.getElementById("adeModeSwitcher");
      if (!bar) return;
      const store = host.getStore();
      const isAssistant = !store || store.activeThread.type === "assistant";
      bar.classList.toggle("hidden", !isAssistant);
      if (!isAssistant) return;

      const html = MODES.map(function (m) {
        const active = m.id === currentMode;
        return (
          '<button type="button" class="ade-mode-btn mode-' +
          m.id +
          (active ? " active" : "") +
          '"' +
          ' data-ade-mode="' +
          m.id +
          '"' +
          ' role="radio" aria-checked="' +
          (active ? "true" : "false") +
          '"' +
          ' title="' +
          escapeHtml(m.desc) +
          '">' +
          escapeHtml(m.label) +
          "</button>"
        );
      }).join("");
      bar.innerHTML = html;
      bar.setAttribute("data-active-mode", currentMode);
    }

    function getOrInitPlanState(entryId, extracted) {
      let st = planStates.get(entryId);
      if (!st) {
        st = {
          title: extracted.title,
          scope: extracted.scope,
          steps: extracted.steps.map(function (s, idx) {
            return { id: s.id || "step_" + (idx + 1), text: s.text, checked: Boolean(s.checked) };
          }),
          approved: false,
        };
        planStates.set(entryId, st);
      }
      return st;
    }

    function renderPlanCardInner(entryId, st) {
      const doneCount = st.steps.filter(function (s) {
        return s.checked;
      }).length;
      const stepsHtml = st.steps
        .map(function (step, idx) {
          return (
            '<div class="ade-plan-step' +
            (step.checked ? " is-checked" : "") +
            '" data-plan-step-idx="' +
            idx +
            '">' +
            '<input type="checkbox" class="ade-plan-check" data-ade-plan-action="toggle-step" data-plan-entry="' +
            escapeHtml(entryId) +
            '" data-plan-step-idx="' +
            idx +
            '"' +
            (step.checked ? " checked" : "") +
            ' aria-label="Toggle step ' +
            (idx + 1) +
            '" />' +
            '<span class="ade-plan-num">' +
            (idx + 1) +
            ".</span>" +
            '<input type="text" class="ade-plan-step-input" data-ade-plan-action="edit-step" data-plan-entry="' +
            escapeHtml(entryId) +
            '" data-plan-step-idx="' +
            idx +
            '" value="' +
            escapeHtml(step.text) +
            '" aria-label="Plan step ' +
            (idx + 1) +
            '" />' +
            '<button type="button" class="ade-plan-rm" data-ade-plan-action="remove-step" data-plan-entry="' +
            escapeHtml(entryId) +
            '" data-plan-step-idx="' +
            idx +
            '" aria-label="Remove step">×</button>' +
            "</div>"
          );
        })
        .join("");

      return (
        '<div class="ade-plan-head">' +
        '<div class="ade-plan-title-wrap">' +
        '<span class="ade-plan-badge">PLAN</span>' +
        '<span class="ade-plan-title">' +
        escapeHtml(st.title) +
        "</span>" +
        "</div>" +
        '<span class="ade-plan-count">' +
        doneCount +
        "/" +
        st.steps.length +
        "</span>" +
        "</div>" +
        (st.scope ? '<div class="ade-plan-scope">' + escapeHtml(st.scope) + "</div>" : "") +
        '<div class="ade-plan-steps">' +
        stepsHtml +
        "</div>" +
        '<div class="ade-plan-foot">' +
        '<button type="button" class="ade-plan-add-btn" data-ade-plan-action="add-step" data-plan-entry="' +
        escapeHtml(entryId) +
        '">+ Add step</button>' +
        '<div class="ade-plan-actions">' +
        '<button type="button" class="quiet-inline-btn" data-ade-plan-action="revise-plan" data-plan-entry="' +
        escapeHtml(entryId) +
        '">Revise Plan</button>' +
        '<button type="button" class="ade-plan-approve-btn" data-ade-plan-action="approve-plan" data-plan-entry="' +
        escapeHtml(entryId) +
        '">' +
        (st.approved ? "Re-run Plan" : "Approve & Execute") +
        "</button>" +
        "</div>" +
        "</div>"
      );
    }

    function enhanceAssistantEntry(wrapperEl, entry) {
      if (!wrapperEl || !entry || entry.role !== "assistant") return;
      const entryId = String(entry.id || "");
      if (!entryId) return;
      const extracted = extractPlanFromMarkdown(entry.text || "", {
        inPlanMode: currentMode === "plan",
      });
      const existing = wrapperEl.querySelector(".ade-plan-card");
      if (!extracted) {
        if (existing) existing.remove();
        return;
      }
      const st = getOrInitPlanState(entryId, extracted);
      let card = existing;
      if (!card) {
        card = doc.createElement("section");
        card.className = "ade-plan-card";
        card.setAttribute("data-plan-entry-id", entryId);
        card.setAttribute("aria-label", "Interactive execution plan");
        wrapperEl.appendChild(card);
      }
      card.innerHTML = renderPlanCardInner(entryId, st);
    }

    function rerenderPlanCard(entryId) {
      const card = doc.querySelector(
        '.ade-plan-card[data-plan-entry-id="' + entryId.replace(/"/g, "") + '"]'
      );
      const st = planStates.get(entryId);
      if (card && st) {
        card.innerHTML = renderPlanCardInner(entryId, st);
      }
    }

    function bindEvents() {
      const bar = doc.getElementById("adeModeSwitcher");
      if (bar) {
        bar.addEventListener("click", function (e) {
          const btn = e.target && e.target.closest ? e.target.closest("[data-ade-mode]") : null;
          if (!btn) return;
          setMode(btn.getAttribute("data-ade-mode"));
        });
      }
      const stream = doc.getElementById("stream");
      if (stream) {
        stream.addEventListener("click", function (e) {
          const btn =
            e.target && e.target.closest ? e.target.closest("[data-ade-plan-action]") : null;
          if (!btn) return;
          const action = btn.getAttribute("data-ade-plan-action");
          const entryId = btn.getAttribute("data-plan-entry") || "";
          const st = planStates.get(entryId);
          if (!st) return;

          if (action === "toggle-step") {
            const idx = Number(btn.getAttribute("data-plan-step-idx"));
            if (st.steps[idx]) {
              st.steps[idx].checked = Boolean(btn.checked);
              rerenderPlanCard(entryId);
            }
          } else if (action === "remove-step") {
            const idx = Number(btn.getAttribute("data-plan-step-idx"));
            if (idx >= 0 && idx < st.steps.length && st.steps.length > 1) {
              st.steps.splice(idx, 1);
              rerenderPlanCard(entryId);
            }
          } else if (action === "add-step") {
            st.steps.push({
              id: "step_" + (st.steps.length + 1),
              text: "New step",
              checked: false,
            });
            rerenderPlanCard(entryId);
            const card = doc.querySelector(
              '.ade-plan-card[data-plan-entry-id="' + entryId.replace(/"/g, "") + '"]'
            );
            const inputs = card ? card.querySelectorAll(".ade-plan-step-input") : [];
            const last = inputs[inputs.length - 1];
            if (last) {
              try {
                last.focus();
                last.select();
              } catch (_) {}
            }
          } else if (action === "approve-plan") {
            st.approved = true;
            rerenderPlanCard(entryId);
            setMode("agent", { silent: true });
            const activeSteps = st.steps
              .filter(function (s) {
                return !s.checked && s.text.trim().length > 0;
              })
              .map(function (s, i) {
                return i + 1 + ". " + s.text.trim();
              });
            const allSteps =
              activeSteps.length > 0
                ? activeSteps
                : st.steps.map(function (s, i) {
                    return i + 1 + ". " + s.text.trim();
                  });
            const prompt = "Approved plan — proceed to execute:\n" + allSteps.join("\n");
            if (host.submitDirect) host.submitDirect(prompt, { mode: "agent" });
          } else if (action === "revise-plan") {
            const stepLines = st.steps
              .map(function (s, i) {
                return i + 1 + ". " + s.text.trim();
              })
              .join("\n");
            const draft =
              "Please revise the plan with these adjustments:\n" + stepLines + "\n\nNotes: ";
            if (host.fillComposer) host.fillComposer(draft);
          }
        });

        stream.addEventListener("input", function (e) {
          const inp = e.target;
          if (!inp || !inp.getAttribute || inp.getAttribute("data-ade-plan-action") !== "edit-step")
            return;
          const entryId = inp.getAttribute("data-plan-entry") || "";
          const idx = Number(inp.getAttribute("data-plan-step-idx"));
          const st = planStates.get(entryId);
          if (st && st.steps[idx]) {
            st.steps[idx].text = inp.value;
          }
        });
      }
    }

    bindEvents();

    return {
      getMode: getMode,
      setMode: setMode,
      decoratePrompt: function (text) {
        return applyModePrefix(getMode(), text);
      },
      render: renderModeBar,
      enhanceAssistantEntry: enhanceAssistantEntry,
      getPlanState: function (entryId) {
        return planStates.get(entryId) || null;
      },
    };
  }

  return {
    MODES: MODES,
    normalizeMode: normalizeMode,
    getModeSpec: getModeSpec,
    applyModePrefix: applyModePrefix,
    extractPlanFromMarkdown: extractPlanFromMarkdown,
    createIntentController: createIntentController,
  };
});
