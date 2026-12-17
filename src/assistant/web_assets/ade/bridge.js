(function (root, factory) {
  if (typeof module !== "undefined" && module.exports) {
    module.exports = factory(
      require("./context.js"),
      require("./intent.js"),
      require("./ledger.js"),
      require("./run_control.js"),
      require("./diff_checkpoints.js")
    );
  } else {
    root.SimplexADE = root.SimplexADE || {};
    Object.assign(
      root.SimplexADE,
      factory(root.SimplexADE, root.SimplexADE, root.SimplexADE, root.SimplexADE, root.SimplexADE)
    );
  }
})(
  typeof globalThis !== "undefined" ? globalThis : this,
  function (ctxMod, intentMod, ledgerMod, runMod, diffMod) {
    "use strict";

    function createAdeOrchestrator(host) {
      const doc = host.doc;
      const win = host.win;
      let lastBusy = false;
      let initialRefreshDone = false;

      const context = ctxMod.createContextController({
        doc: doc,
        win: win,
        getStore: host.getStore,
        getComposerInput: host.getComposerInput,
        apiFetch: host.apiFetch,
        onContextChanged: function () {
          if (host.renderComposerControls) host.renderComposerControls();
        },
        onComposerMutated: function () {
          if (host.onComposerMutated) host.onComposerMutated();
        },
      });

      const intent = intentMod.createIntentController({
        doc: doc,
        win: win,
        getStore: host.getStore,
        onModeChanged: function () {
          if (host.renderComposerControls) host.renderComposerControls();
        },
        submitDirect: function (text, opts) {
          if (host.submitDirect) host.submitDirect(text, opts);
        },
        fillComposer: function (text) {
          if (host.fillComposer) host.fillComposer(text);
        },
      });

      const ledgerTicker = ledgerMod.createLedgerTicker(doc, win);

      const runControl = runMod.createRunControlController({
        doc: doc,
        win: win,
        getStore: host.getStore,
        getComposerInput: host.getComposerInput,
        getMode: function () {
          return intent.getMode();
        },
        getContextChips: function () {
          return context.getChips();
        },
        selectAssistantThread: host.selectAssistantThread,
        openDelegationThread: host.openDelegationThread,
        cancelTurn: host.cancelTurn,
        showToast: host.showToast,
        dispatchQueuedItem: function (item) {
          if (!item) return;
          const ctxBlock = ctxMod.formatContextInjectionBlock(item.chips || []);
          const body = [ctxBlock, item.text].filter(Boolean).join("\n\n");
          const decorated = intentMod.applyModePrefix(item.mode || "agent", body);
          if (host.submitDirect) {
            host.submitDirect(decorated, {
              mode: item.mode || "agent",
              attachments: item.attachments || [],
              clearComposer: Boolean(item.fromComposer),
            });
          }
        },
      });

      const diffCheckpoints = diffMod.createDiffCheckpointsController({
        doc: doc,
        win: win,
        getStore: host.getStore,
        apiFetch: host.apiFetch,
        showToast: host.showToast,
      });

      const streamEl = doc && doc.getElementById ? doc.getElementById("stream") : null;
      if (streamEl) {
        streamEl.addEventListener("click", function (e) {
          const copyBtn =
            e.target && e.target.closest ? e.target.closest("[data-ade-copy-output]") : null;
          if (!copyBtn) return;
          e.stopPropagation();
          const section = copyBtn.closest(".tool-detail-section");
          const pre = section ? section.querySelector(".tool-detail-pre") : null;
          const text = pre ? pre.textContent : "";
          if (!text) return;
          if (
            win &&
            win.navigator &&
            win.navigator.clipboard &&
            win.navigator.clipboard.writeText
          ) {
            win.navigator.clipboard
              .writeText(text)
              .then(function () {
                if (host.showToast) host.showToast("Output copied");
              })
              .catch(function () {});
          }
        });
      }

      function onRender() {
        const store = host.getStore();
        const nowBusy = Boolean(store && store.turn && store.turn.busy);

        if (!initialRefreshDone && store && store.connection === "connected") {
          initialRefreshDone = true;
          diffCheckpoints.refreshAll();
        }

        if (lastBusy && !nowBusy) {
          diffCheckpoints.refreshAll();
          const entries = store && Array.isArray(store.entries) ? store.entries : [];
          const lastEntry = entries.length > 0 ? entries[entries.length - 1] : null;
          if (lastEntry && lastEntry.id) {
            diffCheckpoints.captureTurnCheckpoint(String(lastEntry.id), "Turn " + entries.length);
          }
          runControl.onTurnBecameIdle();
        }
        lastBusy = nowBusy;

        context.render();
        intent.render();
        runControl.render();
        diffCheckpoints.render();
        ledgerTicker.ensureRunning();
      }

      function enhanceEntryElement(wrapperEl, entry) {
        if (!wrapperEl || !entry) return;
        if (entry.role === "tool" && entry.tool_card) {
          ledgerMod.enhanceToolCardElement(wrapperEl, entry, doc);
          ledgerTicker.ensureRunning();
        } else if (entry.role === "assistant") {
          intent.enhanceAssistantEntry(wrapperEl, entry);
        } else if (entry.role === "turn_summary") {
          diffCheckpoints.enhanceTurnSummaryEntry(wrapperEl, entry);
        }
      }

      function onComposerInput() {
        context.onInput();
        runControl.render();
      }

      function onComposerKeydown(e) {
        if (context.onKeydown(e)) return true;
        return false;
      }

      function onFilesAttached(files) {
        if (!Array.isArray(files)) return;
        for (let i = 0; i < files.length; i++) {
          const f = files[i];
          if (!f) continue;
          const isImg = String(f.type || "").startsWith("image/");
          if (isImg) {
            context.addChip({
              kind: "image",
              path: f.name || "screenshot.png",
              label: f.name || "screenshot.png",
              bytes: f.size || 0,
              est_tokens: 1200,
            });
          }
        }
      }

      function prepareSubmission(rawCombined, attachments, opts) {
        const o = opts || {};
        const store = host.getStore();
        const mode = o.mode || intent.getMode();
        const chips = o.skipContextChips ? [] : context.getChips();
        const isAssistant = !store || store.activeThread.type === "assistant";

        if (
          isAssistant &&
          !o.bypassQueue &&
          !o.reuseSubmissionId &&
          store &&
          store.turn &&
          store.turn.busy
        ) {
          const queued = runControl.enqueuePrompt({
            text: rawCombined,
            mode: mode,
            chips: chips,
            attachments: attachments,
          });
          if (queued) {
            context.clearChips();
            if (host.showToast)
              host.showToast("Queued follow-up (#" + runControl.getQueue().length + ")");
            return { queued: true };
          }
        }

        const ctxBlock = o.skipContextChips ? "" : ctxMod.formatContextInjectionBlock(chips);
        const withCtx = [ctxBlock, rawCombined].filter(Boolean).join("\n\n");
        const finalText = o.skipModePrefix ? withCtx : intentMod.applyModePrefix(mode, withCtx);
        return {
          queued: false,
          text: finalText,
          mode: mode,
          hadChips: chips.length > 0,
        };
      }

      function afterSubmitSent() {
        context.clearChips();
        context.render();
      }

      return {
        context: context,
        intent: intent,
        runControl: runControl,
        diffCheckpoints: diffCheckpoints,
        onRender: onRender,
        enhanceEntryElement: enhanceEntryElement,
        onComposerInput: onComposerInput,
        onComposerKeydown: onComposerKeydown,
        onFilesAttached: onFilesAttached,
        prepareSubmission: prepareSubmission,
        afterSubmitSent: afterSubmitSent,
        hasContextChips: function () {
          return context.getChips().length > 0;
        },
        destroy: function () {
          ledgerTicker.stop();
          runControl.destroy();
        },
      };
    }

    return {
      createAdeOrchestrator: createAdeOrchestrator,
    };
  }
);
