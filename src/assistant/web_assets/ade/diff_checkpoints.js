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

  function stripPrefix(raw) {
    const t = String(raw || "")
      .trim()
      .replace(/^"(.*)"$/, "$1");
    if (t.startsWith("a/") || t.startsWith("b/")) return t.slice(2);
    return t;
  }

  function parseUnifiedDiff(diffText) {
    const raw = String(diffText || "");
    if (!raw.trim()) {
      return { files: [], totalAdditions: 0, totalDeletions: 0 };
    }
    const lines = raw.split(/\r?\n/);
    const files = [];
    let curFile = null;
    let curHunk = null;
    let totalAdd = 0;
    let totalDel = 0;

    function finishHunk() {
      if (curFile && curHunk) {
        const hdr =
          curFile.headerLines.length > 0
            ? curFile.headerLines
            : ["--- a/" + curFile.path, "+++ b/" + curFile.path];
        curHunk.rawPatch = hdr.concat([curHunk.header], curHunk.lines).join("\n") + "\n";
        curFile.hunks.push(curHunk);
        curHunk = null;
      }
    }

    function finishFile() {
      finishHunk();
      if (curFile && curFile.path) {
        files.push(curFile);
      }
      curFile = null;
    }

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (line.startsWith("diff --git ")) {
        finishFile();
        const parts = line.slice("diff --git ".length).split(" ");
        const oldP = stripPrefix(parts[0] || "");
        const newP = stripPrefix(parts[1] || parts[0] || "");
        curFile = {
          path: newP || oldP,
          oldPath: oldP,
          newPath: newP,
          status: "M",
          additions: 0,
          deletions: 0,
          headerLines: [],
          hunks: [],
        };
        continue;
      }
      if (!curFile && line.startsWith("--- ")) {
        const oldP = stripPrefix(line.slice(4));
        curFile = {
          path: oldP === "/dev/null" ? "" : oldP,
          oldPath: oldP,
          newPath: "",
          status: oldP === "/dev/null" ? "A" : "M",
          additions: 0,
          deletions: 0,
          headerLines: [line],
          hunks: [],
        };
        continue;
      }
      if (!curFile) continue;

      if (!curHunk) {
        if (line.startsWith("new file mode")) curFile.status = "A";
        else if (line.startsWith("deleted file mode")) curFile.status = "D";
        else if (line.startsWith("--- ")) {
          const oldP = stripPrefix(line.slice(4));
          curFile.oldPath = oldP;
          curFile.headerLines.push(line);
          continue;
        } else if (line.startsWith("+++ ")) {
          const newP = stripPrefix(line.slice(4));
          curFile.newPath = newP;
          if (newP && newP !== "/dev/null") curFile.path = newP;
          curFile.headerLines.push(line);
          continue;
        }
      }

      if (line.startsWith("@@ ")) {
        finishHunk();
        const m = line.match(/^@@\s+-(\d+)(?:,(\d+))?\s+\+(\d+)(?:,(\d+))?\s+@@/);
        curHunk = {
          index: curFile.hunks.length,
          header: line,
          oldStart: m ? Number(m[1]) : 1,
          oldCount: m ? (m[2] != null ? Number(m[2]) : 1) : 0,
          newStart: m ? Number(m[3]) : 1,
          newCount: m ? (m[4] != null ? Number(m[4]) : 1) : 0,
          lines: [],
          rawPatch: "",
        };
        continue;
      }

      if (curHunk) {
        if (
          line.startsWith("+") ||
          line.startsWith("-") ||
          line.startsWith(" ") ||
          line.startsWith("\\")
        ) {
          curHunk.lines.push(line);
          if (line.startsWith("+") && !line.startsWith("+++")) {
            curFile.additions += 1;
            totalAdd += 1;
          } else if (line.startsWith("-") && !line.startsWith("---")) {
            curFile.deletions += 1;
            totalDel += 1;
          }
        }
      }
    }
    finishFile();
    return {
      files: files,
      totalAdditions: totalAdd,
      totalDeletions: totalDel,
    };
  }

  function buildSideBySideRows(hunkLines, oldStart, newStart) {
    const rows = [];
    let oldLine = Number(oldStart) || 1;
    let newLine = Number(newStart) || 1;
    let i = 0;
    const list = Array.isArray(hunkLines) ? hunkLines : [];

    while (i < list.length) {
      const line = list[i];
      if (line.startsWith("\\")) {
        i += 1;
        continue;
      }
      if (line.startsWith(" ")) {
        rows.push({
          leftNum: oldLine++,
          leftType: "ctx",
          leftText: line.slice(1),
          rightNum: newLine++,
          rightType: "ctx",
          rightText: line.slice(1),
        });
        i += 1;
        continue;
      }
      if (line.startsWith("-") || line.startsWith("+")) {
        const dels = [];
        const adds = [];
        while (i < list.length && list[i].startsWith("-")) {
          dels.push({ num: oldLine++, text: list[i].slice(1) });
          i += 1;
        }
        while (i < list.length && list[i].startsWith("+")) {
          adds.push({ num: newLine++, text: list[i].slice(1) });
          i += 1;
        }
        const pairs = Math.max(dels.length, adds.length);
        for (let p = 0; p < pairs; p++) {
          const d = dels[p];
          const a = adds[p];
          rows.push({
            leftNum: d ? d.num : "",
            leftType: d ? "del" : "empty",
            leftText: d ? d.text : "",
            rightNum: a ? a.num : "",
            rightType: a ? "add" : "empty",
            rightText: a ? a.text : "",
          });
        }
        continue;
      }
      i += 1;
    }
    return rows;
  }

  function formatRelativeTs(sec) {
    const ts = Number(sec) || 0;
    if (ts <= 0) return "";
    const diff = Math.max(0, Math.floor(Date.now() / 1000) - ts);
    if (diff < 60) return diff + "s ago";
    if (diff < 3600) return Math.floor(diff / 60) + "m ago";
    if (diff < 86400) return Math.floor(diff / 3600) + "h ago";
    return Math.floor(diff / 86400) + "d ago";
  }

  function createDiffCheckpointsController(host) {
    const doc = host.doc;
    let diffState = {
      loaded: false,
      is_git_repo: false,
      branch: null,
      head_sha: null,
      dirty: false,
      files: [],
      parsed: { files: [], totalAdditions: 0, totalDeletions: 0 },
      rawDiff: "",
    };
    let checkpointState = {
      loaded: false,
      is_git_repo: false,
      dirty: false,
      dirty_files: [],
      checkpoints: [],
    };
    let panelOpen = false;
    let activeTab = "diff";
    let viewMode = "unified";
    let selectedFilePath = "";
    let dirtyConfirmRef = null;
    let dirtyConfirmFiles = [];
    let busyAction = false;
    const turnCheckpointMap = new Map();

    function getHeaderBtnEl() {
      return doc.getElementById("adeChangesBtn");
    }
    function getPanelEl() {
      return doc.getElementById("adeDiffDrawer");
    }

    async function refreshDiff() {
      if (typeof host.apiFetch !== "function") return;
      try {
        const resp = await host.apiFetch("/api/workspace/diff", { method: "GET" });
        if (!resp || !resp.ok) return;
        const data = await resp.json();
        const parsed = parseUnifiedDiff(data.diff || "");
        diffState = {
          loaded: true,
          is_git_repo: Boolean(data.is_git_repo),
          branch: data.branch || null,
          head_sha: data.head_sha || null,
          dirty: Boolean(data.dirty),
          files: Array.isArray(data.files) ? data.files : [],
          parsed: parsed,
          rawDiff: data.diff || "",
        };
        if (
          parsed.files.length > 0 &&
          !parsed.files.some(function (f) {
            return f.path === selectedFilePath;
          })
        ) {
          selectedFilePath = parsed.files[0].path;
        }
        renderTrigger();
        if (panelOpen) renderPanel();
      } catch (_) {}
    }

    async function refreshCheckpoints() {
      if (typeof host.apiFetch !== "function") return;
      try {
        const resp = await host.apiFetch("/api/workspace/checkpoints", { method: "GET" });
        if (!resp || !resp.ok) return;
        const data = await resp.json();
        checkpointState = {
          loaded: true,
          is_git_repo: Boolean(data.is_git_repo),
          dirty: Boolean(data.dirty),
          dirty_files: Array.isArray(data.dirty_files) ? data.dirty_files : [],
          checkpoints: Array.isArray(data.checkpoints) ? data.checkpoints : [],
        };
        renderTrigger();
        if (panelOpen) renderPanel();
      } catch (_) {}
    }

    async function captureTurnCheckpoint(turnKey, label) {
      if (typeof host.apiFetch !== "function") return null;
      if (turnKey && turnCheckpointMap.has(turnKey)) return turnCheckpointMap.get(turnKey);
      try {
        const resp = await host.apiFetch("/api/workspace/checkpoints", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ label: label || "Turn checkpoint" }),
        });
        if (!resp || !resp.ok) return null;
        const data = await resp.json();
        if (data && data.ok && data.checkpoint) {
          if (turnKey) turnCheckpointMap.set(turnKey, data.checkpoint);
          await refreshCheckpoints();
          return data.checkpoint;
        }
      } catch (_) {}
      return null;
    }

    async function applyHunkAction(action, filePath, hunkIdx) {
      if (busyAction || typeof host.apiFetch !== "function") return;
      const file = diffState.parsed.files.find(function (f) {
        return f.path === filePath;
      });
      const hunk = file && file.hunks[hunkIdx];
      if (!hunk || !hunk.rawPatch) return;
      busyAction = true;
      renderPanel();
      try {
        const resp = await host.apiFetch("/api/workspace/diff/hunk", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            action: action,
            path: filePath,
            patch: hunk.rawPatch,
          }),
        });
        const data = resp
          ? await resp.json().catch(function () {
              return null;
            })
          : null;
        if (resp && resp.ok && data && data.ok) {
          if (host.showToast) host.showToast(action === "revert" ? "Hunk reverted" : "Hunk staged");
          await refreshDiff();
          await refreshCheckpoints();
        } else {
          const msg = (data && data.message) || "Could not apply hunk";
          if (host.showToast) host.showToast(msg);
        }
      } catch (_) {
        if (host.showToast) host.showToast("Network error applying hunk");
      } finally {
        busyAction = false;
        renderPanel();
      }
    }

    async function requestRestoreCheckpoint(ref, confirmDirty) {
      if (busyAction || typeof host.apiFetch !== "function" || !ref) return;
      busyAction = true;
      renderPanel();
      try {
        const resp = await host.apiFetch("/api/workspace/checkpoints/restore", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ ref: ref, confirm_dirty: Boolean(confirmDirty) }),
        });
        const data = resp
          ? await resp.json().catch(function () {
              return null;
            })
          : null;
        if (resp && resp.status === 409 && data && data.error === "dirty_worktree") {
          dirtyConfirmRef = ref;
          dirtyConfirmFiles = Array.isArray(data.dirty_files) ? data.dirty_files : [];
          panelOpen = true;
          activeTab = "checkpoints";
          return;
        }
        if (resp && resp.ok && data && data.ok) {
          dirtyConfirmRef = null;
          dirtyConfirmFiles = [];
          if (host.showToast)
            host.showToast(
              "Checkpoint restored (" + String(data.restored_sha || ref).slice(0, 8) + ")"
            );
          await refreshDiff();
          await refreshCheckpoints();
        } else {
          if (host.showToast) host.showToast((data && data.message) || "Restore failed");
        }
      } catch (_) {
        if (host.showToast) host.showToast("Network error restoring checkpoint");
      } finally {
        busyAction = false;
        renderPanel();
      }
    }

    function renderTrigger() {
      const btn = getHeaderBtnEl();
      if (!btn) return;
      if (!diffState.is_git_repo && !checkpointState.is_git_repo) {
        btn.classList.add("hidden");
        return;
      }
      btn.classList.remove("hidden");
      const adds = diffState.parsed.totalAdditions;
      const dels = diffState.parsed.totalDeletions;
      const fileCount = diffState.parsed.files.length || diffState.files.length;
      if (fileCount > 0) {
        btn.innerHTML =
          '<span class="ade-chg-label">Diff</span>' +
          '<span class="ade-chg-add">+' +
          adds +
          "</span>" +
          '<span class="ade-chg-del">-' +
          dels +
          "</span>";
      } else {
        btn.innerHTML = '<span class="ade-chg-label">Checkpoints</span>';
      }
      btn.classList.toggle("active", panelOpen);
      btn.setAttribute("aria-expanded", panelOpen ? "true" : "false");
    }

    function renderUnifiedHunkHtml(hunk) {
      let oldLn = hunk.oldStart;
      let newLn = hunk.newStart;
      const rows = hunk.lines.map(function (line) {
        if (line.startsWith("+")) {
          const n = newLn++;
          return (
            '<div class="ade-dline add"><span class="ade-dlnum"></span><span class="ade-dlnum">' +
            n +
            '</span><span class="ade-dcode">' +
            escapeHtml(line) +
            "</span></div>"
          );
        }
        if (line.startsWith("-")) {
          const o = oldLn++;
          return (
            '<div class="ade-dline del"><span class="ade-dlnum">' +
            o +
            '</span><span class="ade-dlnum"></span><span class="ade-dcode">' +
            escapeHtml(line) +
            "</span></div>"
          );
        }
        if (line.startsWith("\\")) {
          return (
            '<div class="ade-dline meta"><span class="ade-dlnum"></span><span class="ade-dlnum"></span><span class="ade-dcode">' +
            escapeHtml(line) +
            "</span></div>"
          );
        }
        const o = oldLn++;
        const n = newLn++;
        return (
          '<div class="ade-dline ctx"><span class="ade-dlnum">' +
          o +
          '</span><span class="ade-dlnum">' +
          n +
          '</span><span class="ade-dcode">' +
          escapeHtml(line) +
          "</span></div>"
        );
      });
      return '<div class="ade-diff-unified">' + rows.join("") + "</div>";
    }

    function renderSplitHunkHtml(hunk) {
      const pairs = buildSideBySideRows(hunk.lines, hunk.oldStart, hunk.newStart);
      const rows = pairs.map(function (r) {
        return (
          '<div class="ade-sbs-row">' +
          '<div class="ade-sbs-cell side-' +
          r.leftType +
          '"><span class="ade-dlnum">' +
          escapeHtml(r.leftNum) +
          '</span><span class="ade-dcode">' +
          escapeHtml(r.leftText) +
          "</span></div>" +
          '<div class="ade-sbs-cell side-' +
          r.rightType +
          '"><span class="ade-dlnum">' +
          escapeHtml(r.rightNum) +
          '</span><span class="ade-dcode">' +
          escapeHtml(r.rightText) +
          "</span></div>" +
          "</div>"
        );
      });
      return '<div class="ade-diff-sbs">' + rows.join("") + "</div>";
    }

    function renderDiffTabHtml() {
      const files = diffState.parsed.files;
      if (files.length === 0) {
        return (
          '<div class="ade-diff-empty">' +
          "<span>Working tree clean" +
          (diffState.branch ? " on " + escapeHtml(diffState.branch) : "") +
          ".</span>" +
          '<button type="button" class="quiet-inline-btn" data-ade-diff-action="refresh">Refresh</button>' +
          "</div>"
        );
      }

      const fileTabs = files
        .map(function (f) {
          const active = f.path === selectedFilePath;
          const base = f.path.split("/").pop();
          return (
            '<button type="button" class="ade-diff-file-pill' +
            (active ? " active" : "") +
            '" data-ade-diff-file="' +
            escapeHtml(f.path) +
            '" title="' +
            escapeHtml(f.path) +
            '">' +
            '<span class="ade-diff-file-name">' +
            escapeHtml(base) +
            "</span>" +
            '<span class="ade-chg-add">+' +
            f.additions +
            "</span>" +
            '<span class="ade-chg-del">-' +
            f.deletions +
            "</span>" +
            "</button>"
          );
        })
        .join("");

      const activeFile =
        files.find(function (f) {
          return f.path === selectedFilePath;
        }) || files[0];
      const hunksHtml = activeFile.hunks
        .map(function (h) {
          const body = viewMode === "split" ? renderSplitHunkHtml(h) : renderUnifiedHunkHtml(h);
          return (
            '<div class="ade-hunk-block">' +
            '<div class="ade-hunk-head">' +
            '<span class="ade-hunk-hdr">' +
            escapeHtml(h.header) +
            "</span>" +
            '<div class="ade-hunk-actions">' +
            '<button type="button" class="ade-hunk-btn accept" data-ade-hunk-action="stage" data-ade-hunk-path="' +
            escapeHtml(activeFile.path) +
            '" data-ade-hunk-idx="' +
            h.index +
            '"' +
            (busyAction ? " disabled" : "") +
            ">Accept</button>" +
            '<button type="button" class="ade-hunk-btn revert" data-ade-hunk-action="revert" data-ade-hunk-path="' +
            escapeHtml(activeFile.path) +
            '" data-ade-hunk-idx="' +
            h.index +
            '"' +
            (busyAction ? " disabled" : "") +
            ">Revert</button>" +
            "</div>" +
            "</div>" +
            body +
            "</div>"
          );
        })
        .join("");

      return (
        '<div class="ade-diff-files-bar">' +
        fileTabs +
        "</div>" +
        '<div class="ade-diff-path-row">' +
        '<span class="ade-diff-fullpath">' +
        escapeHtml(activeFile.path) +
        "</span>" +
        '<div class="ade-diff-mode-toggle" role="group" aria-label="Diff view mode">' +
        '<button type="button" class="ade-seg-btn' +
        (viewMode === "unified" ? " active" : "") +
        '" data-ade-diff-mode="unified">Unified</button>' +
        '<button type="button" class="ade-seg-btn' +
        (viewMode === "split" ? " active" : "") +
        '" data-ade-diff-mode="split">Split</button>' +
        "</div>" +
        "</div>" +
        '<div class="ade-diff-hunks">' +
        hunksHtml +
        "</div>"
      );
    }

    function renderCheckpointsTabHtml() {
      const confirmBanner = dirtyConfirmRef
        ? '<div class="ade-cp-confirm" role="alert">' +
          '<div class="ade-cp-confirm-text">Uncommitted changes in ' +
          dirtyConfirmFiles.length +
          " file(s) would be overwritten (" +
          escapeHtml(dirtyConfirmFiles.slice(0, 4).join(", ")) +
          (dirtyConfirmFiles.length > 4 ? ", …" : "") +
          "). A safety backup snapshot will be created first.</div>" +
          '<div class="ade-cp-confirm-actions">' +
          '<button type="button" class="quiet-inline-btn" data-ade-cp-action="cancel-confirm">Cancel</button>' +
          '<button type="button" class="ade-cp-danger-btn" data-ade-cp-action="confirm-restore" data-ade-cp-ref="' +
          escapeHtml(dirtyConfirmRef) +
          '"' +
          (busyAction ? " disabled" : "") +
          ">Confirm Restore</button>" +
          "</div>" +
          "</div>"
        : "";

      const items = checkpointState.checkpoints || [];
      const rows =
        items.length > 0
          ? items
              .map(function (cp) {
                return (
                  '<div class="ade-cp-row">' +
                  '<div class="ade-cp-info">' +
                  '<span class="ade-cp-kind kind-' +
                  escapeHtml(cp.kind) +
                  '">' +
                  escapeHtml(cp.kind === "snapshot" ? "◈" : "●") +
                  "</span>" +
                  '<span class="ade-cp-sha">' +
                  escapeHtml(cp.short_sha) +
                  "</span>" +
                  '<span class="ade-cp-label">' +
                  escapeHtml(cp.label || cp.id) +
                  "</span>" +
                  '<span class="ade-cp-age">' +
                  escapeHtml(formatRelativeTs(cp.created_at_s)) +
                  "</span>" +
                  "</div>" +
                  '<button type="button" class="quiet-inline-btn" data-ade-cp-action="restore" data-ade-cp-ref="' +
                  escapeHtml(cp.ref || cp.sha) +
                  '"' +
                  (busyAction ? " disabled" : "") +
                  ">Restore</button>" +
                  "</div>"
                );
              })
              .join("")
          : '<div class="ade-diff-empty">No checkpoints yet. Capture one to snapshot your working tree safely.</div>';

      return (
        confirmBanner +
        '<div class="ade-cp-toolbar">' +
        '<span class="ade-cp-status">' +
        (checkpointState.dirty
          ? checkpointState.dirty_files.length + " uncommitted file(s)"
          : "Working tree clean") +
        "</span>" +
        '<button type="button" class="ade-cp-capture-btn" data-ade-cp-action="capture"' +
        (busyAction ? " disabled" : "") +
        ">+ Capture checkpoint</button>" +
        "</div>" +
        '<div class="ade-cp-list">' +
        rows +
        "</div>"
      );
    }

    function renderPanel() {
      const panel = getPanelEl();
      if (!panel) return;
      renderTrigger();
      if (!panelOpen) {
        panel.classList.add("hidden");
        panel.innerHTML = "";
        return;
      }
      const fileCount = diffState.parsed.files.length;
      const cpCount = (checkpointState.checkpoints || []).length;
      panel.innerHTML =
        '<div class="ade-diff-card">' +
        '<div class="ade-diff-card-head">' +
        '<div class="ade-diff-tabs" role="tablist">' +
        '<button type="button" class="ade-diff-tab' +
        (activeTab === "diff" ? " active" : "") +
        '" data-ade-diff-tab="diff" role="tab" aria-selected="' +
        (activeTab === "diff" ? "true" : "false") +
        '">' +
        'Changes <span class="ade-tab-num">' +
        fileCount +
        "</span>" +
        "</button>" +
        '<button type="button" class="ade-diff-tab' +
        (activeTab === "checkpoints" ? " active" : "") +
        '" data-ade-diff-tab="checkpoints" role="tab" aria-selected="' +
        (activeTab === "checkpoints" ? "true" : "false") +
        '">' +
        'Checkpoints <span class="ade-tab-num">' +
        cpCount +
        "</span>" +
        "</button>" +
        "</div>" +
        '<div class="ade-diff-head-right">' +
        (diffState.branch
          ? '<span class="ade-branch-pill">' +
            escapeHtml(diffState.branch) +
            (diffState.head_sha ? " · " + escapeHtml(diffState.head_sha.slice(0, 7)) : "") +
            "</span>"
          : "") +
        '<button type="button" class="icon-btn ade-panel-close" data-ade-diff-action="close" aria-label="Close changes drawer">×</button>' +
        "</div>" +
        "</div>" +
        '<div class="ade-diff-card-body">' +
        (activeTab === "checkpoints" ? renderCheckpointsTabHtml() : renderDiffTabHtml()) +
        "</div>" +
        "</div>";
      panel.classList.remove("hidden");
    }

    function enhanceTurnSummaryEntry(wrapperEl, entry) {
      if (!wrapperEl || !entry) return;
      const key = String(entry.id || "");
      if (!key) return;
      const cp =
        turnCheckpointMap.get(key) ||
        (checkpointState.checkpoints && checkpointState.checkpoints[0]);
      if (!cp || !diffState.is_git_repo) return;
      if (wrapperEl.querySelector(".ade-turn-cp-marker")) return;
      const marker = doc.createElement("button");
      marker.type = "button";
      marker.className = "ade-turn-cp-marker";
      marker.setAttribute("data-ade-turn-cp-ref", cp.ref || cp.sha);
      marker.title = "Inspect or restore checkpoint " + cp.short_sha;
      marker.innerHTML =
        '◈ cp · <span class="ade-cp-sha">' + escapeHtml(cp.short_sha) + "</span> · Restore";
      wrapperEl.appendChild(marker);
    }

    function openPanel(tab) {
      panelOpen = true;
      if (tab) activeTab = tab;
      renderPanel();
      refreshDiff();
      refreshCheckpoints();
    }

    function closePanel() {
      if (!panelOpen) return false;
      panelOpen = false;
      dirtyConfirmRef = null;
      dirtyConfirmFiles = [];
      renderPanel();
      return true;
    }

    function togglePanel(tab) {
      if (panelOpen && (!tab || activeTab === tab)) {
        closePanel();
      } else {
        openPanel(tab || activeTab);
      }
    }

    function bindEvents() {
      const btn = getHeaderBtnEl();
      if (btn) {
        btn.addEventListener("click", function () {
          togglePanel(diffState.parsed.files.length > 0 ? "diff" : "checkpoints");
        });
      }
      const panel = getPanelEl();
      if (panel) {
        panel.addEventListener("click", function (e) {
          const t = e.target;
          if (!t || !t.closest) return;
          const tabBtn = t.closest("[data-ade-diff-tab]");
          if (tabBtn) {
            activeTab = tabBtn.getAttribute("data-ade-diff-tab") || "diff";
            renderPanel();
            return;
          }
          const modeBtn = t.closest("[data-ade-diff-mode]");
          if (modeBtn) {
            viewMode = modeBtn.getAttribute("data-ade-diff-mode") === "split" ? "split" : "unified";
            renderPanel();
            return;
          }
          const fileBtn = t.closest("[data-ade-diff-file]");
          if (fileBtn) {
            selectedFilePath = fileBtn.getAttribute("data-ade-diff-file") || "";
            renderPanel();
            return;
          }
          const hunkBtn = t.closest("[data-ade-hunk-action]");
          if (hunkBtn) {
            applyHunkAction(
              hunkBtn.getAttribute("data-ade-hunk-action"),
              hunkBtn.getAttribute("data-ade-hunk-path"),
              Number(hunkBtn.getAttribute("data-ade-hunk-idx"))
            );
            return;
          }
          const cpBtn = t.closest("[data-ade-cp-action]");
          if (cpBtn) {
            const act = cpBtn.getAttribute("data-ade-cp-action");
            if (act === "capture") {
              captureTurnCheckpoint(null, "Manual checkpoint").then(function (cp) {
                if (cp && host.showToast) host.showToast("Checkpoint saved (" + cp.short_sha + ")");
              });
            } else if (act === "restore") {
              requestRestoreCheckpoint(cpBtn.getAttribute("data-ade-cp-ref"), false);
            } else if (act === "confirm-restore") {
              requestRestoreCheckpoint(cpBtn.getAttribute("data-ade-cp-ref"), true);
            } else if (act === "cancel-confirm") {
              dirtyConfirmRef = null;
              dirtyConfirmFiles = [];
              renderPanel();
            }
            return;
          }
          const diffAct = t.closest("[data-ade-diff-action]");
          if (diffAct) {
            const a = diffAct.getAttribute("data-ade-diff-action");
            if (a === "close") {
              panelOpen = false;
              renderPanel();
            } else if (a === "refresh") {
              refreshDiff();
              refreshCheckpoints();
            }
          }
        });
      }

      const stream = doc.getElementById("stream");
      if (stream) {
        stream.addEventListener("click", function (e) {
          const marker =
            e.target && e.target.closest ? e.target.closest("[data-ade-turn-cp-ref]") : null;
          if (!marker) return;
          const ref = marker.getAttribute("data-ade-turn-cp-ref");
          if (ref) {
            openPanel("checkpoints");
            requestRestoreCheckpoint(ref, false);
          }
        });
      }
    }

    bindEvents();

    return {
      refreshAll: function () {
        refreshDiff();
        refreshCheckpoints();
      },
      captureTurnCheckpoint: captureTurnCheckpoint,
      openPanel: openPanel,
      closePanel: closePanel,
      togglePanel: togglePanel,
      render: function () {
        renderTrigger();
        if (panelOpen) renderPanel();
      },
      enhanceTurnSummaryEntry: enhanceTurnSummaryEntry,
      getState: function () {
        return {
          panelOpen: panelOpen,
          activeTab: activeTab,
          viewMode: viewMode,
          diffState: diffState,
          checkpointState: checkpointState,
        };
      },
    };
  }

  return {
    parseUnifiedDiff: parseUnifiedDiff,
    buildSideBySideRows: buildSideBySideRows,
    createDiffCheckpointsController: createDiffCheckpointsController,
  };
});
