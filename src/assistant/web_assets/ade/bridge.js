(function (root, factory) {
  if (typeof module !== "undefined" && module.exports) {
    module.exports = factory(require("./ledger.js"));
  } else {
    root.SimplexADE = root.SimplexADE || {};
    Object.assign(root.SimplexADE, factory(root.SimplexADE));
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function (ledgerMod) {
  "use strict";

  function createAdeOrchestrator(host) {
    const doc = host.doc;
    const win = host.win;

    const ledgerTicker = ledgerMod.createLedgerTicker(doc, win);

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
        if (win && win.navigator && win.navigator.clipboard && win.navigator.clipboard.writeText) {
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
      ledgerTicker.ensureRunning();
    }

    function enhanceEntryElement(wrapperEl, entry) {
      if (!wrapperEl || !entry) return;
      if (entry.role === "tool" && entry.tool_card) {
        ledgerMod.enhanceToolCardElement(wrapperEl, entry, doc);
        ledgerTicker.ensureRunning();
      }
    }

    return {
      onRender: onRender,
      enhanceEntryElement: enhanceEntryElement,
      destroy: function () {
        ledgerTicker.stop();
      },
    };
  }

  return {
    createAdeOrchestrator: createAdeOrchestrator,
  };
});
