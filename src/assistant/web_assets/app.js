(function () {
  "use strict";

  const Router =
    typeof globalThis !== "undefined" && globalThis.SimplexRouter
      ? globalThis.SimplexRouter
      : typeof require === "function"
        ? require("./router.js")
        : null;

  /* =====================================================================
   * CONSTANTS & UTILITIES
   * ===================================================================== */
  const DRAFT_DEBOUNCE_MS = 500;
  const DRAFT_INFLIGHT_TIMEOUT_MS = 5000;
  const PING_INTERVAL_MS = 25000;
  const PONG_TIMEOUT_MS = 60000;
  const RECONNECT_BASE_MS = 600;
  const RECONNECT_MAX_MS = 15000;
  const MOBILE_BREAKPOINT = 1024;
  const RECENT_RAIL_LIMIT = 5;
  const VALID_DELEGATION_ID_RE = /^[a-zA-Z0-9_-]{1,64}$/;
  const BACKTICK = String.fromCharCode(96);
  const FENCE_OPEN_RE = new RegExp("^(" + BACKTICK + "{3,}|~{3,})([^" + BACKTICK + "]*)$");
  const FENCE_LINE_RE = new RegExp("^(" + BACKTICK + "{3,}|~{3,})");
  const DIFF_FENCE_RE = new RegExp(
    BACKTICK + "{3}(?:diff|patch)\\n([\\s\\S]*?)\\n" + BACKTICK + "{3}"
  );

  /* =====================================================================
   * RESPONSIVE PANE SIZING HELPERS (THREAD RAIL + WORKSPACE DOCK)
   * ===================================================================== */
  const SIDE_CHAT_WIDTH = 360;
  const RAIL_WIDTH_KEY = "simplex_rail_width";
  const RAIL_MIN_WIDTH = 200;
  const RAIL_DEFAULT_WIDTH = 240;
  const RAIL_MAX_WIDTH = 640;

  const DOCK_WIDTH_KEY = "simplex_dock_width";
  const DOCK_MIN_WIDTH = 340;
  const DOCK_DEFAULT_WIDTH = 520;
  const DOCK_WIDE_DEFAULT_WIDTH = 760;
  const DOCK_MAX_WIDTH = 1400;
  const MIN_CENTER_PANE_WIDTH = 320;

  function clampRailWidthPx(rawWidth, viewportWidth, dockIsOpen) {
    const vw =
      Number.isFinite(Number(viewportWidth)) && Number(viewportWidth) > 0
        ? Number(viewportWidth)
        : 1440;
    const dockReserve = dockIsOpen ? DOCK_MIN_WIDTH : 0;
    const maxByCenter = Math.floor(vw - dockReserve - MIN_CENTER_PANE_WIDTH);
    const maxW = Math.max(
      RAIL_MIN_WIDTH,
      Math.min(RAIL_MAX_WIDTH, Math.floor(vw * 0.48), maxByCenter)
    );
    const parsed = Number(rawWidth);
    const val = Number.isFinite(parsed) && parsed > 0 ? Math.round(parsed) : RAIL_DEFAULT_WIDTH;
    return Math.max(RAIL_MIN_WIDTH, Math.min(maxW, val));
  }

  function getMaxDockWidthPx(viewportWidth, activeRailWidth) {
    const vw =
      Number.isFinite(Number(viewportWidth)) && Number(viewportWidth) > 0
        ? Number(viewportWidth)
        : 1440;
    const railW =
      Number.isFinite(Number(activeRailWidth)) && Number(activeRailWidth) > 0
        ? Math.round(Number(activeRailWidth))
        : 0;
    const byCenter = Math.floor(vw - railW - MIN_CENTER_PANE_WIDTH);
    return Math.max(DOCK_MIN_WIDTH, Math.min(DOCK_MAX_WIDTH, byCenter));
  }

  function clampDockWidthPx(rawWidth, viewportWidth, activeRailWidth) {
    const maxW = getMaxDockWidthPx(viewportWidth, activeRailWidth);
    const parsed = Number(rawWidth);
    const val = Number.isFinite(parsed) && parsed > 0 ? Math.round(parsed) : DOCK_DEFAULT_WIDTH;
    return Math.max(DOCK_MIN_WIDTH, Math.min(maxW, val));
  }

  function isWideDockLens(lensId) {
    return lensId === "prototypes" || lensId === "browser" || lensId === "split";
  }

  function getDefaultDockWidthForLens(lensId, viewportWidth, activeRailWidth) {
    const vw =
      Number.isFinite(Number(viewportWidth)) && Number(viewportWidth) > 0
        ? Number(viewportWidth)
        : 1440;
    if (isWideDockLens(lensId)) {
      const target = Math.min(DOCK_WIDE_DEFAULT_WIDTH, Math.floor(vw * 0.54));
      return clampDockWidthPx(target, vw, activeRailWidth);
    }
    return clampDockWidthPx(DOCK_DEFAULT_WIDTH, vw, activeRailWidth);
  }

  function getExpandedDockWidthPx(viewportWidth, activeRailWidth) {
    const vw =
      Number.isFinite(Number(viewportWidth)) && Number(viewportWidth) > 0
        ? Number(viewportWidth)
        : 1440;
    const maxW = getMaxDockWidthPx(vw, activeRailWidth);
    const preferredWide = Math.round(vw * 0.75);
    return Math.max(
      DOCK_MIN_WIDTH,
      Math.min(maxW, Math.max(preferredWide, Math.min(maxW, DOCK_WIDE_DEFAULT_WIDTH)))
    );
  }

  function isValidRealBrowserStreamUrl(rawUrl) {
    const s = String(rawUrl || "").trim();
    return /^\/__arena\/(?:selkies|neko|kasm)(?:\/[a-zA-Z0-9._~:/?#\[\]@!$'()*+,;=%&-]*)?$/.test(s);
  }

  /* =====================================================================
   * NATIVE LINEAR-GRADE /STATS CARD & CSP-SAFE ANSI RENDERER
   * ===================================================================== */
  const ANSI_SGR_TEST_RE =
    // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI SGR sequence detection
    /(?:\x1b|\u001b)?\[(?:38;2;\d+;\d+;\d+|48;2;\d+;\d+;\d+|(?:0|1|2|3|4|22|3[0-7]|39|49|9[0-7]))(?:;[0-9]+)*m/;
  // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI SGR token parsing
  const ANSI_SGR_TOKEN_RE = /(?:\x1b|\u001b)?\[([0-9;]*)m/g;

  function classifyAnsiRgb(r, g, b) {
    const max = Math.max(r, g, b);
    const min = Math.min(r, g, b);
    if (max - min < 22) {
      if (max < 85) return "ansi-border";
      if (max < 155) return "ansi-muted";
      return "ansi-bright";
    }
    if (r > 200 && g < 120 && b > 100) return "ansi-red";
    if (r > 200 && g < 120) return "ansi-red";
    if (r > 200 && g > 140 && b < 90) return "ansi-amber";
    if (g > r + 25 && g > b + 20) return "ansi-green";
    if (b > r + 40 && g > 170) return "ansi-cyan";
    if (r > 150 && b > 200 && g < 150) return "ansi-purple";
    if (b > r + 40) return "ansi-blue";
    return "ansi-cyan";
  }

  function stripAnsiSgr(rawText) {
    // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI SGR stripping
    return String(rawText || "").replace(/(?:\x1b|\u001b)?\[[0-9;]*m/g, "");
  }

  function parseSimplexStatsText(rawText) {
    const plain = stripAnsiSgr(rawText);
    if (!/◆\s*Stats\b/.test(plain) || !/Metric\s+Total/.test(plain)) return null;
    const lines = plain
      .split(/\r?\n/)
      .map(function (l) {
        return l.replace(/[╭╮╰╯├┤│─]+/g, " ").trim();
      })
      .filter(Boolean);
    const model = { scope: "", range: "", size: "", metrics: [], bars: [], mcp: [] };
    let section = "head";
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (line.includes("◆") && line.includes("Stats")) {
        const m = line.match(/Stats\s*·\s*(.+)$/);
        if (m) model.scope = m[1].trim();
        continue;
      }
      if (section === "head" && /\d{4}-\d{2}-\d{2}/.test(line)) {
        const parts = line.split("·").map(function (s) {
          return s.trim();
        });
        model.range = parts[0] || "";
        model.size = parts[1] || "";
        continue;
      }
      if (/^Metric\s+Total\s+30d\s+7d/.test(line)) {
        section = "metrics";
        continue;
      }
      if (/^MCP servers\s+Total\s+30d\s+7d/.test(line)) {
        section = "mcp";
        continue;
      }
      if (/^✓\s*Success/.test(line)) {
        section = "footer";
        continue;
      }
      if (/[█░]{4,}/.test(line)) {
        section = "bars";
        const bm = line.match(/^([A-Za-z][A-Za-z0-9 _-]{0,18}?)\s+[█░]+\s+(.+)$/);
        if (bm) {
          const label = bm[1].trim();
          const rest = bm[2].trim();
          const pctMatch = rest.match(/(\d+)%/);
          const detailMatch = rest.match(/\(([^)]+)\)/);
          model.bars.push({
            label: label,
            pct: pctMatch ? Math.max(0, Math.min(100, parseInt(pctMatch[1], 10))) : null,
            detail: detailMatch
              ? detailMatch[1].trim()
              : pctMatch
                ? rest.replace(/^\d+%\s*/, "").trim()
                : rest,
          });
        }
        continue;
      }
      if (section === "metrics") {
        const mm = line.match(
          /^(Sessions|Turns|Bash|Codemode|Recall|Tokens In|Tokens Out)\s+(.+)$/
        );
        if (mm) {
          const rawVals = mm[2].trim();
          const vals = rawVals.split(/\s{2,}/);
          const cols =
            vals.length >= 3
              ? vals.slice(0, 3)
              : (
                  rawVals.match(/(?:\d+[✓✕?]+(?:\s*·\s*\d+[✓✕?]+)*|[0-9.]+[kKmMbB]?|-)/g) ||
                  rawVals.split(/\s+/)
                ).slice(0, 3);
          model.metrics.push({
            label: mm[1],
            total: cols[0] || "-",
            d30: cols[1] || cols[0] || "-",
            d7: cols[2] || cols[0] || "-",
          });
        }
        continue;
      }
      if (section === "mcp") {
        const pm = line.match(/^(All servers|[A-Za-z0-9_.-]+)\s+(.+)$/);
        if (pm) {
          const rawVals = pm[2].trim();
          const multi = rawVals.split(/\s{2,}/);
          const cols =
            multi.length >= 3
              ? multi
              : rawVals.match(/(?:\d+[✓✕?]+(?:\s*·\s*\d+[✓✕?]+)*|-)/g) || [rawVals];
          model.mcp.push({
            label: pm[1].trim(),
            total: cols[0] || "-",
            d30: cols[1] || cols[0] || "-",
            d7: cols[2] || cols[0] || "-",
          });
        }
      }
    }
    return model.metrics.length > 0 ? model : null;
  }

  function formatOutcomeTokensHtml(val) {
    return escapeHtml(String(val || "-"))
      .replace(/(\d+✓)/g, '<span class="stats-ok">$1</span>')
      .replace(/(\d+✕)/g, '<span class="stats-err">$1</span>')
      .replace(/(\d+\?)/g, '<span class="stats-warn">$1</span>');
  }

  function renderNativeStatsCardHtml(stats) {
    const findVal = function (name) {
      const row = stats.metrics.find(function (r) {
        return r.label === name;
      });
      return row ? row.total : "-";
    };
    const kpis = [
      { label: "Sessions", val: findVal("Sessions"), tone: "" },
      { label: "Turns", val: findVal("Turns"), tone: "" },
      { label: "Tokens In", val: findVal("Tokens In"), tone: "is-blue" },
      { label: "Tokens Out", val: findVal("Tokens Out"), tone: "is-purple" },
    ];
    const kpiHtml = kpis
      .map(function (k) {
        return (
          '<div class="stats-kpi"><span class="stats-kpi-label">' +
          escapeHtml(k.label) +
          '</span><span class="stats-kpi-val ' +
          k.tone +
          '">' +
          escapeHtml(k.val) +
          "</span></div>"
        );
      })
      .join("");
    const metricRowsHtml = stats.metrics
      .map(function (r) {
        return (
          "<tr><td>" +
          escapeHtml(r.label) +
          "</td><td>" +
          formatOutcomeTokensHtml(r.total) +
          "</td><td>" +
          formatOutcomeTokensHtml(r.d30) +
          "</td><td>" +
          formatOutcomeTokensHtml(r.d7) +
          "</td></tr>"
        );
      })
      .join("");
    const barsHtml = stats.bars
      .map(function (b) {
        const pctText = b.pct === null ? "—" : String(b.pct) + "%";
        const tone =
          b.pct === null ? "is-muted" : b.pct >= 90 ? "is-ok" : b.pct >= 70 ? "is-warn" : "is-err";
        const meter =
          b.pct === null
            ? '<progress class="stats-meter is-muted" max="100" value="0"></progress>'
            : '<progress class="stats-meter ' +
              tone +
              '" max="100" value="' +
              String(b.pct) +
              '"></progress>';
        return (
          '<div class="stats-bar-row"><div class="stats-bar-top"><span class="stats-bar-label">' +
          escapeHtml(b.label) +
          '</span><span class="stats-bar-val"><strong class="' +
          tone +
          '">' +
          escapeHtml(pctText) +
          "</strong>" +
          (b.detail
            ? ' <span class="stats-bar-detail">' + formatOutcomeTokensHtml(b.detail) + "</span>"
            : "") +
          "</span></div>" +
          meter +
          "</div>"
        );
      })
      .join("");
    const mcpHtml =
      stats.mcp.length > 0
        ? '<div class="stats-section-head">MCP Servers</div>' +
          '<table class="stats-table"><thead><tr><th>Server</th><th>Total</th><th>30d</th><th>7d</th></tr></thead><tbody>' +
          stats.mcp
            .map(function (m) {
              return (
                "<tr><td>" +
                escapeHtml(m.label) +
                "</td><td>" +
                formatOutcomeTokensHtml(m.total) +
                "</td><td>" +
                formatOutcomeTokensHtml(m.d30) +
                "</td><td>" +
                formatOutcomeTokensHtml(m.d7) +
                "</td></tr>"
              );
            })
            .join("") +
          "</tbody></table>"
        : "";
    return (
      '<section class="native-stats-card" aria-label="Workspace statistics">' +
      '<header class="stats-card-head">' +
      '<div class="stats-card-title-wrap"><span class="stats-card-glyph" aria-hidden="true">◆</span><span class="stats-card-title">Stats</span>' +
      (stats.scope ? '<span class="stats-card-chip">' + escapeHtml(stats.scope) + "</span>" : "") +
      "</div>" +
      '<div class="stats-card-meta">' +
      escapeHtml([stats.range, stats.size].filter(Boolean).join(" · ")) +
      "</div>" +
      "</header>" +
      '<div class="stats-kpi-grid">' +
      kpiHtml +
      "</div>" +
      (barsHtml
        ? '<div class="stats-section-head">Reliability</div><div class="stats-bars">' +
          barsHtml +
          "</div>"
        : "") +
      '<div class="stats-section-head">Activity</div>' +
      '<table class="stats-table"><thead><tr><th>Metric</th><th>Total</th><th>30d</th><th>7d</th></tr></thead><tbody>' +
      metricRowsHtml +
      "</tbody></table>" +
      mcpHtml +
      "</section>"
    );
  }

  function renderAnsiTerminalHtml(rawText) {
    const src = String(rawText || "");
    let out = "";
    let lastIdx = 0;
    let bold = false;
    let dim = false;
    let colorCls = "";
    let openSpan = false;
    const closeSpan = function () {
      if (openSpan) {
        out += "</span>";
        openSpan = false;
      }
    };
    const syncSpan = function () {
      closeSpan();
      const classes = [];
      if (bold) classes.push("ansi-bold");
      if (dim) classes.push("ansi-dim");
      if (colorCls) classes.push(colorCls);
      if (classes.length > 0) {
        out += '<span class="' + classes.join(" ") + '">';
        openSpan = true;
      }
    };
    ANSI_SGR_TOKEN_RE.lastIndex = 0;
    let m;
    while ((m = ANSI_SGR_TOKEN_RE.exec(src)) !== null) {
      if (m.index > lastIdx) {
        out += escapeHtml(src.slice(lastIdx, m.index));
      }
      lastIdx = m.index + m[0].length;
      const parts = (m[1] || "0").split(";").map(function (n) {
        return parseInt(n, 10) || 0;
      });
      for (let i = 0; i < parts.length; i++) {
        const p = parts[i];
        if (p === 0) {
          bold = false;
          dim = false;
          colorCls = "";
        } else if (p === 1) {
          bold = true;
        } else if (p === 2) {
          dim = true;
        } else if (p === 22) {
          bold = false;
          dim = false;
        } else if (p === 39) {
          colorCls = "";
        } else if (p === 38 && parts[i + 1] === 2 && i + 4 < parts.length) {
          colorCls = classifyAnsiRgb(parts[i + 2], parts[i + 3], parts[i + 4]);
          i += 4;
        } else if (p === 31 || p === 91) {
          colorCls = "ansi-red";
        } else if (p === 32 || p === 92) {
          colorCls = "ansi-green";
        } else if (p === 33 || p === 93) {
          colorCls = "ansi-amber";
        } else if (p === 34 || p === 94) {
          colorCls = "ansi-blue";
        } else if (p === 35 || p === 95) {
          colorCls = "ansi-purple";
        } else if (p === 36 || p === 96) {
          colorCls = "ansi-cyan";
        } else if (p === 90) {
          colorCls = "ansi-muted";
        }
      }
      syncSpan();
    }
    if (lastIdx < src.length) out += escapeHtml(src.slice(lastIdx));
    closeSpan();
    return out;
  }

  /* =====================================================================
   * INLINE BROWSER CARDS & LIVE BROWSER INPUT / WS HELPERS
   * ===================================================================== */
  const INLINE_BROWSER_CARD_LINE_RE = /^\s*\[\[browser:([^\]]+)\]\]\s*$/;
  const VALID_BROWSER_SESSION_RE = /^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$/;
  const BROWSER_BOOKMARKS_STORAGE_KEY = "simplex_browser_bookmarks_v1";
  const BROWSER_HISTORY_STORAGE_KEY = "simplex_browser_history_v1";
  const BROWSER_PINNED_TABS_STORAGE_KEY = "simplex_browser_pinned_tabs_v1";

  const BROWSER_SPECIAL_KEYS = {
    Enter: { keyCode: 13, text: "\r" },
    Tab: { keyCode: 9 },
    Backspace: { keyCode: 8 },
    Escape: { keyCode: 27 },
    Delete: { keyCode: 46 },
    Insert: { keyCode: 45 },
    ArrowLeft: { keyCode: 37 },
    ArrowUp: { keyCode: 38 },
    ArrowRight: { keyCode: 39 },
    ArrowDown: { keyCode: 40 },
    Home: { keyCode: 36 },
    End: { keyCode: 35 },
    PageUp: { keyCode: 33 },
    PageDown: { keyCode: 34 },
    Shift: { keyCode: 16 },
    Control: { keyCode: 17 },
    Alt: { keyCode: 18 },
    Meta: { keyCode: 91 },
    CapsLock: { keyCode: 20 },
  };

  const BROWSER_CODE_KEYCODES = {
    Minus: 189,
    Equal: 187,
    BracketLeft: 219,
    BracketRight: 221,
    Backslash: 220,
    Semicolon: 186,
    Quote: 222,
    Backquote: 192,
    Comma: 188,
    Period: 190,
    Slash: 191,
    Space: 32,
    ShiftLeft: 16,
    ShiftRight: 16,
    ControlLeft: 17,
    ControlRight: 17,
    AltLeft: 18,
    AltRight: 18,
    MetaLeft: 91,
    MetaRight: 92,
    Insert: 45,
  };

  function formatOmniboxDisplayParts(rawUrl) {
    const text = String(rawUrl || "").trim();
    if (!text) return { secure: false, host: "", path: "" };
    if (text === "about:blank") return { secure: false, host: "about:blank", path: "" };
    try {
      const u = new URL(text);
      const path =
        (u.pathname && u.pathname !== "/" ? u.pathname : "") + (u.search || "") + (u.hash || "");
      return {
        secure: u.protocol === "https:",
        host: u.host || text,
        path: path,
      };
    } catch (_) {
      return { secure: false, host: text, path: "" };
    }
  }

  function parseInlineBrowserCardToken(innerRaw) {
    const parts = String(innerRaw || "")
      .split("|")
      .map(function (s) {
        return s.trim();
      });
    if (parts.length < 2) return null;
    const session = parts[0];
    const url = parts[1];
    const label = parts.slice(2).join(" | ").trim();
    if (!VALID_BROWSER_SESSION_RE.test(session)) return null;
    if (!(url === "about:blank" || /^https?:\/\/\S+$/i.test(url))) return null;
    return {
      session: session,
      url: url,
      label: label || formatOmniboxDisplayParts(url).host || url,
    };
  }

  function renderInlineBrowserCardHtml(card) {
    const parts = formatOmniboxDisplayParts(card.url);
    const urlHtml = parts.host
      ? (parts.secure ? '<span class="omni-lock" aria-hidden="true">🔒</span> ' : "") +
        "<strong>" +
        escapeHtml(parts.host) +
        "</strong>" +
        (parts.path ? "<span>" + escapeHtml(parts.path) + "</span>" : "")
      : escapeHtml(card.url);
    return (
      '<div class="inline-browser-card" data-browser-card-session="' +
      escapeHtml(card.session) +
      '" data-browser-card-url="' +
      escapeHtml(card.url) +
      '">' +
      '<div class="inline-browser-card-head">' +
      '<div class="inline-browser-card-title-wrap">' +
      '<span class="inline-browser-card-session"><span class="inline-browser-card-dot" aria-hidden="true"></span>' +
      escapeHtml(card.session) +
      "</span>" +
      '<span class="inline-browser-card-label">' +
      escapeHtml(card.label || parts.host || card.url) +
      "</span>" +
      "</div>" +
      '<button type="button" class="inline-browser-card-open" data-action="open-browser-card" data-browser-session="' +
      escapeHtml(card.session) +
      '" data-browser-url="' +
      escapeHtml(card.url) +
      '">Open live</button>' +
      "</div>" +
      '<div class="inline-browser-card-url">' +
      urlHtml +
      "</div>" +
      "</div>"
    );
  }

  function browserModifiersFromEvent(ev) {
    if (!ev) return 0;
    return (
      (ev.altKey ? 1 : 0) | (ev.ctrlKey ? 2 : 0) | (ev.metaKey ? 4 : 0) | (ev.shiftKey ? 8 : 0)
    );
  }

  function browserMouseButtonName(buttonIdx) {
    if (buttonIdx === 1) return "middle";
    if (buttonIdx === 2) return "right";
    return "left";
  }

  function buildBrowserMouseMessage(eventType, pt, ev, extra) {
    const msg = {
      type: "input_mouse",
      eventType: eventType,
      x: Math.round(pt.x),
      y: Math.round(pt.y),
      modifiers: browserModifiersFromEvent(ev),
    };
    if (eventType === "mousePressed" || eventType === "mouseReleased") {
      msg.button = browserMouseButtonName(ev && typeof ev.button === "number" ? ev.button : 0);
      msg.clickCount = extra && extra.clickCount ? extra.clickCount : 1;
    } else if (eventType === "mouseWheel") {
      msg.deltaX = extra && Number.isFinite(extra.deltaX) ? Math.round(extra.deltaX) : 0;
      msg.deltaY = extra && Number.isFinite(extra.deltaY) ? Math.round(extra.deltaY) : 0;
    } else if (
      eventType === "mouseMoved" &&
      ev &&
      typeof ev.buttons === "number" &&
      ev.buttons > 0
    ) {
      msg.button = ev.buttons & 2 ? "right" : ev.buttons & 4 ? "middle" : "left";
    }
    return msg;
  }

  function browserVirtualKeyCode(ev) {
    const key = ev && ev.key ? String(ev.key) : "";
    const code = ev && ev.code ? String(ev.code) : "";
    if (Object.hasOwn(BROWSER_SPECIAL_KEYS, key)) {
      return BROWSER_SPECIAL_KEYS[key].keyCode;
    }
    if (Object.hasOwn(BROWSER_CODE_KEYCODES, code)) {
      return BROWSER_CODE_KEYCODES[code];
    }
    if (/^Key([A-Z])$/.test(code)) return code.charCodeAt(3);
    if (/^Digit([0-9])$/.test(code)) return code.charCodeAt(5);
    if (/^F([1-9]|1[0-2])$/.test(key)) return 111 + parseInt(key.slice(1), 10);
    if (key.length === 1) return key.toUpperCase().charCodeAt(0);
    if (ev && typeof ev.keyCode === "number" && ev.keyCode > 0) return ev.keyCode;
    return 0;
  }

  function browserMetaEditCommands(ev) {
    if (!ev || !(ev.metaKey || ev.ctrlKey) || ev.altKey) return null;
    const k = String(ev.key || "").toLowerCase();
    if (k === "a") return ["selectAll"];
    if (k === "c") return ["copy"];
    if (k === "x") return ["cut"];
    if (k === "v") return ["paste"];
    if (k === "z") return ev.shiftKey ? ["redo"] : ["undo"];
    if (k === "y") return ["redo"];
    return null;
  }

  function buildBrowserKeyboardMessage(ev, eventType) {
    const key = ev && ev.key ? String(ev.key) : "";
    const code = ev && ev.code ? String(ev.code) : "";
    const modifiers = browserModifiersFromEvent(ev);
    const keyCode = browserVirtualKeyCode(ev);
    const isDown = eventType === "keyDown";
    const msg = {
      type: "input_keyboard",
      eventType: isDown ? "keyDown" : "keyUp",
      key: key,
      code: code,
      modifiers: modifiers,
    };
    if (keyCode > 0) {
      msg.windowsVirtualKeyCode = keyCode;
      msg.nativeVirtualKeyCode = keyCode;
    }
    if (isDown) {
      const cmds = browserMetaEditCommands(ev);
      if (cmds) {
        msg.commands = cmds;
      } else if (Object.hasOwn(BROWSER_SPECIAL_KEYS, key) && BROWSER_SPECIAL_KEYS[key].text) {
        msg.text = BROWSER_SPECIAL_KEYS[key].text;
      } else if (key.length === 1 && !(ev && (ev.ctrlKey || ev.metaKey || ev.altKey))) {
        msg.text = key;
      }
    }
    return msg;
  }

  function browserWsUrlForSession(winObj, sessionName, opts) {
    const loc = (winObj && winObj.location) || { protocol: "http:", host: "127.0.0.1" };
    const proto = loc.protocol === "https:" ? "wss:" : "ws:";
    const params = [
      "session=" + encodeURIComponent(sessionName || "default"),
      "pacing=ack",
      "maxFps=15",
    ];
    if (opts && Number.isFinite(opts.quality)) params.push("quality=" + Math.round(opts.quality));
    return proto + "//" + loc.host + "/ws/browser?" + params.join("&");
  }

  function generateId(prefix) {
    if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
      return prefix + "_" + crypto.randomUUID().replace(/-/g, "").slice(0, 12);
    }
    return prefix + "_" + Date.now().toString(36) + "_" + Math.random().toString(36).slice(2, 10);
  }

  function escapeHtml(str) {
    return String(str == null ? "" : str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function escapeSelector(val) {
    if (typeof CSS !== "undefined" && typeof CSS.escape === "function") {
      return CSS.escape(String(val));
    }
    return String(val).replace(/["\\]/g, "\\$&");
  }

  function formatDuration(ms) {
    const n = Number(ms);
    if (!Number.isFinite(n) || n <= 0) return "";
    if (n < 1000) return Math.round(n) + "ms";
    if (n < 60000) return (n / 1000).toFixed(1) + "s";
    const mins = Math.floor(n / 60000);
    const secs = Math.round((n % 60000) / 1000);
    return mins + "m " + secs + "s";
  }

  function formatTimestamp(tsMs) {
    const n = Number(tsMs);
    if (!Number.isFinite(n) || n <= 0) return "";
    try {
      const d = new Date(n);
      return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    } catch (_) {
      return "";
    }
  }

  const MAX_UPLOAD_BYTES = 20 * 1024 * 1024;
  const MAX_ATTACHMENTS = 16;

  function formatBytes(bytes) {
    if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes < 0) return "";
    if (bytes < 1024) return bytes + " B";
    if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KiB";
    return (bytes / (1024 * 1024)).toFixed(1) + " MiB";
  }

  function isSafeUploadUrl(url) {
    return typeof url === "string" && /^\/api\/uploads\/[A-Za-z0-9]+$/.test(url);
  }

  function isJobCancelled(job) {
    if (!job || typeof job !== "object") return false;
    return Boolean(job.is_cancelled || job.cancelled || job.outcome_kind === "cancelled");
  }

  function jobDisplayState(job) {
    if (!job || typeof job !== "object") return "";
    if (isJobCancelled(job)) return "cancelled";
    return job.state || job.own_state || "";
  }

  function stateLabel(state, job) {
    const eff = job && isJobCancelled(job) ? "cancelled" : state;
    switch (eff) {
      case "needs_you":
        return "needs you";
      case "contact_lost":
        return "contact lost";
      case "running":
        return "running";
      case "queued":
        return "queued";
      case "waiting":
        return "waiting";
      case "scheduled":
        return "scheduled";
      case "paused":
        return "paused";
      case "ready":
        return "ready";
      case "cancelled":
        return "cancelled";
      case "failed":
        return "failed";
      case "delivery_blocked":
        return "delivery blocked";
      case "handled":
        return "handled";
      default:
        return eff || "";
    }
  }

  function eventKindLabel(kind) {
    switch (kind) {
      case "request":
        return "Request";
      case "progress":
        return "Progress";
      case "evidence":
        return "Evidence";
      case "steer_sent":
        return "Steer sent";
      case "steer_ack":
        return "Steer acknowledged";
      case "child_delivered":
        return "Child delivered";
      case "question":
        return "Needs you";
      case "answer":
        return "Answer";
      case "outcome":
        return "Outcome";
      case "status":
        return "Status";
      case "failed":
        return "Failed";
      case "accepted":
        return "Accepted";
      case "reported":
        return "Reported";
      case "handled_by_user":
        return "Handled";
      case "handle_undone":
        return "Restored";
      case "wake_scheduled":
        return "Wake scheduled";
      case "wake_fired":
        return "Wake fired";
      case "wake_probe":
        return "Wake probe";
      case "wake_disposition":
        return "Wake disposition";
      case "wake_snoozed":
        return "Wake snoozed";
      case "wake_overdue":
        return "Wake overdue";
      case "gate_passed":
        return "Gate passed";
      case "gate_failed":
        return "Gate failed";
      case "gate_retry":
        return "Gate retry";
      default:
        return kind || "Event";
    }
  }

  /* =====================================================================
   * AUTH HASH TOKEN EXTRACTION (IMMEDIATELY STRIPS #token= FROM URL)
   * ===================================================================== */
  function extractAndClearHashToken(win) {
    if (!win || !win.location) return { found: false, token: "" };
    const hash = win.location.hash || "";
    if (!hash || hash.length < 2) return { found: false, token: "" };

    const raw = hash.slice(1);
    const params = new URLSearchParams(raw);
    const token = (params.get("token") || "").trim();
    if (!token) return { found: false, token: "" };

    const cleanUrl = (win.location.pathname || "/") + (win.location.search || "");
    if (win.history && typeof win.history.replaceState === "function") {
      win.history.replaceState(null, "", cleanUrl);
    }
    return { found: true, token: token };
  }

  /* =====================================================================
   * SAFE ZERO-XSS MARKDOWN RENDERER (TYPED INLINE AST + BLOCK PARSER)
   * Parses inline Markdown ONCE into typed nodes, protects literal code
   * spans and link destinations, applies semantic highlighting on raw text
   * nodes only, and escapes HTML once at serialization.
   * ===================================================================== */
  function sanitizeUrl(rawUrl) {
    const trimmed = String(rawUrl || "").trim();
    if (!trimmed) return null;
    // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ASCII control-character rejection in URL sanitizer
    if (/[\u0000-\u001f\u007f]/.test(trimmed)) return null;

    if (trimmed.startsWith("/")) {
      if (trimmed.startsWith("//") || trimmed.startsWith("/\\")) return null;
      try {
        const parsed = new URL(trimmed, "https://simplex.local");
        if (parsed.origin !== "https://simplex.local") return null;
        if (!parsed.pathname.startsWith("/")) return null;
        return trimmed;
      } catch (_) {
        return null;
      }
    }

    try {
      const parsed = new URL(trimmed);
      if (
        parsed.protocol === "https:" ||
        parsed.protocol === "http:" ||
        parsed.protocol === "mailto:"
      ) {
        return trimmed;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  function parseFileLinkUrl(rawUrl) {
    const trimmed = String(rawUrl || "").trim();
    if (!trimmed) return null;
    // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ASCII control-character rejection in URL sanitizer
    if (/[\u0000-\u001f\u007f]/.test(trimmed)) return null;
    if (!/^file:\/\//i.test(trimmed)) return null;

    let rest = trimmed.replace(/^file:\/\/(?:localhost)?/i, "");
    let hash = "";
    const hashIdx = rest.indexOf("#");
    if (hashIdx >= 0) {
      hash = rest.slice(hashIdx + 1);
      rest = rest.slice(0, hashIdx);
    }
    const qIdx = rest.indexOf("?");
    if (qIdx >= 0) rest = rest.slice(0, qIdx);

    let startLine = null;
    let endLine = null;
    const hashMatch = /^L?(\d+)(?:-L?(\d+))?$/i.exec(hash.trim());
    if (hashMatch) {
      startLine = parseInt(hashMatch[1], 10);
      endLine = hashMatch[2] ? parseInt(hashMatch[2], 10) : startLine;
    } else {
      const colonMatch = /:(\d+)(?:-(\d+))?$/.exec(rest);
      if (colonMatch) {
        startLine = parseInt(colonMatch[1], 10);
        endLine = colonMatch[2] ? parseInt(colonMatch[2], 10) : startLine;
        rest = rest.slice(0, colonMatch.index);
      }
    }

    if (startLine != null && (!Number.isFinite(startLine) || startLine < 1)) startLine = null;
    if (endLine != null && (!Number.isFinite(endLine) || endLine < 1)) endLine = startLine;
    if (startLine != null && endLine != null && endLine < startLine) {
      const tmp = startLine;
      startLine = endLine;
      endLine = tmp;
    }

    let decodedPath = rest;
    try {
      decodedPath = decodeURIComponent(rest);
    } catch (_) {
      decodedPath = rest;
    }
    if (!decodedPath || !decodedPath.startsWith("/")) return null;
    return {
      path: decodedPath,
      startLine: startLine,
      endLine: endLine,
      rawUrl: trimmed,
    };
  }

  function formatFileLinkHtml(node, innerHtml) {
    const attrs = [
      'href="#dock-file"',
      'class="dock-file-link"',
      'data-dock-file-path="' + escapeHtml(node.path) + '"',
    ];
    if (node.startLine != null) {
      attrs.push('data-dock-file-start="' + String(node.startLine) + '"');
    }
    if (node.endLine != null) {
      attrs.push('data-dock-file-end="' + String(node.endLine) + '"');
    }
    if (node.rawUrl) {
      attrs.push('data-dock-file-href="' + escapeHtml(node.rawUrl) + '"');
    }
    const lineLabel =
      node.startLine != null
        ? node.endLine != null && node.endLine !== node.startLine
          ? "#L" + node.startLine + "-L" + node.endLine
          : "#L" + node.startLine
        : "";
    attrs.push('title="Open in right dock: ' + escapeHtml(node.path + lineLabel) + '"');
    return "<a " + attrs.join(" ") + ">" + innerHtml + "</a>";
  }

  function parseDockShortcut(shortcut) {
    if (!shortcut) return null;
    if (typeof shortcut === "object") {
      const k = String(shortcut.key || "")
        .trim()
        .toLowerCase();
      if (!k) return null;
      return {
        key: k,
        shift: !!shortcut.shift,
        alt: !!shortcut.alt,
      };
    }
    const parts = String(shortcut)
      .split("+")
      .map(function (p) {
        return p.trim().toLowerCase();
      })
      .filter(Boolean);
    if (parts.length === 0) return null;
    const key = parts[parts.length - 1];
    if (
      !key ||
      key === "cmd" ||
      key === "ctrl" ||
      key === "shift" ||
      key === "alt" ||
      key === "meta"
    )
      return null;
    return {
      key: key,
      shift: parts.indexOf("shift") >= 0,
      alt: parts.indexOf("alt") >= 0,
    };
  }

  function parseUnifiedDiffPatch(patch) {
    const lines = String(patch || "").split("\n");
    const rows = [];
    let oldLine = 0;
    let newLine = 0;
    let inHunk = false;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (i === lines.length - 1 && line === "") continue;
      if (line.startsWith("@@")) {
        const m = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(line);
        if (m) {
          oldLine = parseInt(m[1], 10);
          newLine = parseInt(m[2], 10);
        }
        inHunk = true;
        rows.push({ type: "hunk", oldLine: null, newLine: null, sign: "@@", text: line });
        continue;
      }
      if (!inHunk) continue;
      if (line.startsWith("+")) {
        rows.push({
          type: "add",
          oldLine: null,
          newLine: newLine++,
          sign: "+",
          text: line.slice(1),
        });
      } else if (line.startsWith("-")) {
        rows.push({
          type: "del",
          oldLine: oldLine++,
          newLine: null,
          sign: "-",
          text: line.slice(1),
        });
      } else if (line.startsWith("\\")) {
        rows.push({ type: "hunk", oldLine: null, newLine: null, sign: "", text: line });
      } else {
        const text = line.startsWith(" ") ? line.slice(1) : line;
        rows.push({ type: "ctx", oldLine: oldLine++, newLine: newLine++, sign: " ", text: text });
      }
    }
    return rows;
  }

  function buildSplitDiffPairs(rows) {
    const pairs = [];
    let i = 0;
    while (i < rows.length) {
      const r = rows[i];
      if (r.type === "hunk") {
        pairs.push({ kind: "hunk", text: r.text });
        i++;
      } else if (r.type === "ctx") {
        pairs.push({ kind: "row", left: r, right: r });
        i++;
      } else {
        const dels = [];
        const adds = [];
        while (i < rows.length && rows[i].type === "del") dels.push(rows[i++]);
        while (i < rows.length && rows[i].type === "add") adds.push(rows[i++]);
        const count = Math.max(dels.length, adds.length);
        for (let k = 0; k < count; k++) {
          pairs.push({ kind: "row", left: dels[k] || null, right: adds[k] || null });
        }
      }
    }
    return pairs;
  }

  /* =====================================================================
   * CODESHAPE / CODEPROSE & TUI TOOL-CARD HELPERS
   * Mirrors src/codeshape/codeshape.zig, highlight.zig, and tool_card.zig.
   * ===================================================================== */
  const CS_DEFAULT_TARGET_WIDTH = 56;
  const CS_MAX_SUBORDINATE_DEPTH = 2;
  const CS_MIN_SUBORD_PREFIX_COLS = 14;
  const CS_MIN_COORD_PREFIX_COLS = 24;
  const CS_MIN_REMAINING_COLS = 14;
  const CS_MIN_PUNCT_PREFIX_COLS = 18;
  const CS_MIN_PUNCT_REMAINING_COLS = 12;
  const CS_MIN_TRAILING_SEGMENT_COLS = 10;
  const CS_MIN_PARENTHETICAL_INNER_COLS = 14;

  const CS_ABBREVIATIONS = new Set([
    "a.m",
    "approx",
    "apr",
    "aug",
    "co",
    "dec",
    "dr",
    "e.g",
    "etc",
    "feb",
    "fig",
    "i.e",
    "inc",
    "jan",
    "jr",
    "jul",
    "jun",
    "ltd",
    "mar",
    "mr",
    "mrs",
    "ms",
    "no",
    "nov",
    "oct",
    "p.m",
    "sep",
    "sept",
    "sr",
    "st",
    "u.s",
    "vol",
    "vs",
  ]);

  const CS_SUBORDINATING_WORDS = new Set([
    "after",
    "although",
    "because",
    "before",
    "if",
    "once",
    "since",
    "though",
    "unless",
    "until",
    "when",
    "whenever",
    "where",
    "whereas",
    "which",
    "while",
    "who",
    "whom",
    "whose",
  ]);

  const CS_COORDINATING_WORDS = new Set(["and", "but", "nor", "or", "so", "yet"]);

  const CS_ADVERBIAL_WORDS = new Set([
    "also",
    "anyway",
    "besides",
    "furthermore",
    "however",
    "instead",
    "meanwhile",
    "moreover",
    "otherwise",
    "still",
    "then",
    "therefore",
    "thus",
  ]);

  const CS_NEGATION_WORDS = new Set([
    "aren't",
    "can't",
    "cannot",
    "couldn't",
    "didn't",
    "doesn't",
    "don't",
    "hadn't",
    "hasn't",
    "haven't",
    "isn't",
    "never",
    "no",
    "nobody",
    "none",
    "nor",
    "not",
    "nothing",
    "nowhere",
    "shouldn't",
    "wasn't",
    "weren't",
    "without",
    "won't",
    "wouldn't",
  ]);

  const TOOL_LEAD_ADVERBS = [
    "now, ",
    "now ",
    "first, ",
    "first ",
    "next, ",
    "next ",
    "then, ",
    "then ",
  ];

  const TOOL_LEAD_OPENERS = [
    "i'm going to ",
    "i\u2019m going to ",
    "i am going to ",
    "i'll just ",
    "i\u2019ll just ",
    "i'll ",
    "i\u2019ll ",
    "i will just ",
    "i will ",
    "i'm ",
    "i\u2019m ",
    "i am ",
    "let me just ",
    "let me ",
    "we'll ",
    "we\u2019ll ",
    "we will ",
    "let's ",
    "let\u2019s ",
  ];

  function normalizeLayoutMode(raw) {
    const val = String(raw || "")
      .trim()
      .toLowerCase();
    if (val === "plain" || val === "ordinary") return "plain";
    if (val === "clauses" || val === "clause_breaks" || val === "clause-breaks") return "clauses";
    if (val === "codeshape") return "codeshape";
    if (
      val === "calm" ||
      val === "calm_codeprose" ||
      val === "calm-codeprose" ||
      val === "codeprose"
    ) {
      return "calm";
    }
    return "codeshape";
  }

  function normalizeToolReasoningMode(raw) {
    const val = String(raw || "")
      .trim()
      .toLowerCase();
    if (val === "codeshape" || val === "multiline") return "codeshape";
    if (val === "compact" || val === "single_line" || val === "single") return "compact";
    return "compact";
  }

  function usesCodeShapeIndent(layoutMode) {
    return layoutMode === "codeshape" || layoutMode === "calm";
  }

  function normalizeReasoningLead(raw) {
    const text = String(raw == null ? "" : raw);
    const trimmed = text.trim();
    if (!trimmed) return text;

    let candidate = trimmed;
    const lowerCand = candidate.toLowerCase();
    for (let i = 0; i < TOOL_LEAD_ADVERBS.length; i++) {
      if (lowerCand.startsWith(TOOL_LEAD_ADVERBS[i])) {
        candidate = candidate.slice(TOOL_LEAD_ADVERBS[i].length).replace(/^[ \t]+/, "");
        break;
      }
    }

    const lowerAfterAdv = candidate.toLowerCase();
    let stripped = null;
    for (let i = 0; i < TOOL_LEAD_OPENERS.length; i++) {
      if (lowerAfterAdv.startsWith(TOOL_LEAD_OPENERS[i])) {
        const rest = candidate.slice(TOOL_LEAD_OPENERS[i].length).replace(/^[ \t]+/, "");
        if (rest.length > 0) stripped = rest;
        break;
      }
    }

    if (stripped == null) return text;
    if (stripped.length > 0 && stripped[0] >= "a" && stripped[0] <= "z") {
      return stripped[0].toUpperCase() + stripped.slice(1);
    }
    return stripped;
  }

  function toolGlyph(name) {
    switch (String(name || "")) {
      case "bash":
        return "$";
      case "park":
        return "◈";
      case "recall":
        return "?";
      case "mcp":
        return "◇";
      case "codemode":
        return "λ";
      case "delegate":
        return "⋔";
      default:
        return "·";
    }
  }

  function normalizeToolState(rawState) {
    const s = String(rawState || "").toLowerCase();
    if (s === "running" || s === "pending" || s === "in_progress") return "running";
    if (s === "failed" || s === "error") return "failed";
    if (s === "denied" || s === "rejected") return "denied";
    return "success";
  }

  function usesNestedToolDot(card) {
    const depth = Number(card && card.depth) || 0;
    return depth > 0 && String((card && card.tool_name) || "") !== "delegate";
  }

  function toolCardGlyph(card) {
    if (usesNestedToolDot(card)) {
      return normalizeToolState(card && card.state) === "running" ? "○" : "●";
    }
    return toolGlyph(card && card.tool_name);
  }

  function findClosingBacktickRun(text, start) {
    let tickCount = 0;
    while (start + tickCount < text.length && text[start + tickCount] === BACKTICK) tickCount++;
    if (tickCount === 0) return -1;
    let i = start + tickCount;
    while (i < text.length) {
      if (text[i] === BACKTICK) {
        let run = 0;
        while (i + run < text.length && text[i + run] === BACKTICK) run++;
        if (run === tickCount) return i + run;
        i += run;
      } else {
        i++;
      }
    }
    return -1;
  }

  function stripCodeSpanPadding(rawInner) {
    if (
      rawInner.length >= 2 &&
      rawInner[0] === " " &&
      rawInner[rawInner.length - 1] === " " &&
      /[^ ]/.test(rawInner)
    ) {
      return rawInner.slice(1, -1);
    }
    return rawInner;
  }

  function matchMarkdownLinkAt(text, start) {
    if (text[start] !== "[") return null;
    let i = start + 1;
    let bracketDepth = 1;
    while (i < text.length && bracketDepth > 0) {
      if (text[i] === "\\" && i + 1 < text.length) {
        i += 2;
        continue;
      }
      if (text[i] === BACKTICK) {
        const closeEnd = findClosingBacktickRun(text, i);
        if (closeEnd > i) {
          i = closeEnd;
          continue;
        }
      }
      if (text[i] === "[") bracketDepth++;
      else if (text[i] === "]") bracketDepth--;
      i++;
    }
    if (bracketDepth !== 0) return null;
    const closeBracket = i - 1;
    if (text[closeBracket + 1] !== "(") return null;

    const label = text.slice(start + 1, closeBracket);
    const destStart = closeBracket + 2;
    let url = "";
    let end = -1;

    if (text[destStart] === "<") {
      let j = destStart + 1;
      while (j < text.length && text[j] !== ">" && text[j] !== "\n") {
        if (text[j] === "\\" && j + 1 < text.length) j += 2;
        else j++;
      }
      if (j < text.length && text[j] === ">" && text[j + 1] === ")") {
        url = text.slice(destStart + 1, j);
        end = j + 2;
      }
    } else {
      let j = destStart;
      let parenDepth = 1;
      while (j < text.length && parenDepth > 0) {
        const ch = text[j];
        if (ch === "\\" && j + 1 < text.length) {
          j += 2;
          continue;
        }
        if (/\s/.test(ch)) return null;
        if (ch === "(") parenDepth++;
        else if (ch === ")") parenDepth--;
        j++;
      }
      if (parenDepth === 0) {
        url = text.slice(destStart, j - 1).replace(/\\([()])/g, "$1");
        end = j;
      }
    }

    if (end < 0) return null;
    return { label: label, url: url, end: end };
  }

  /* ---- Unicode Width & Whitespace Helpers ---- */
  const GRAPHEME_SEGMENTER =
    typeof Intl !== "undefined" && typeof Intl.Segmenter === "function"
      ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
      : null;

  function isBlankLine(line) {
    return /^[ \t\r\n]*$/.test(String(line == null ? "" : line));
  }

  function isEastAsianWideCodePoint(cp) {
    return (
      (cp >= 0x1100 && cp <= 0x115f) ||
      cp === 0x2329 ||
      cp === 0x232a ||
      (cp >= 0x2e80 && cp <= 0x303e) ||
      (cp >= 0x3040 && cp <= 0x33ff) ||
      (cp >= 0x3400 && cp <= 0x4dbf) ||
      (cp >= 0x4e00 && cp <= 0xa4cf) ||
      (cp >= 0xa960 && cp <= 0xa97f) ||
      (cp >= 0xac00 && cp <= 0xd7a3) ||
      (cp >= 0xf900 && cp <= 0xfaff) ||
      (cp >= 0xfe10 && cp <= 0xfe19) ||
      (cp >= 0xfe30 && cp <= 0xfe6f) ||
      (cp >= 0xff00 && cp <= 0xff60) ||
      (cp >= 0xffe0 && cp <= 0xffe6) ||
      (cp >= 0x1f300 && cp <= 0x1faff) ||
      (cp >= 0x20000 && cp <= 0x3fffd)
    );
  }

  function graphemeClusterWidth(cluster) {
    if (!cluster) return 0;
    // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional zero-width control-character detection
    if (/^[\p{Mn}\p{Me}\p{Cf}\u0000-\u001f\u007f-\u009f]+$/u.test(cluster)) {
      return 0;
    }
    const isEmojiWide =
      (/\p{Emoji_Presentation}/u.test(cluster) ||
        (/\p{Extended_Pictographic}/u.test(cluster) && cluster.indexOf("\ufe0f") >= 0) ||
        cluster.indexOf("\u20e3") >= 0) &&
      cluster.indexOf("\ufe0e") < 0;
    if (isEmojiWide) return 2;

    const cp = cluster.codePointAt(0);
    if (cp != null && isEastAsianWideCodePoint(cp)) return 2;
    return 1;
  }

  function measureVisibleWidth(str) {
    const s = String(str == null ? "" : str);
    if (!s) return 0;
    // Fast path for printable ASCII
    if (/^[\x20-\x7e]*$/.test(s)) return s.length;

    let width = 0;
    if (GRAPHEME_SEGMENTER) {
      for (const seg of GRAPHEME_SEGMENTER.segment(s)) {
        width += graphemeClusterWidth(seg.segment);
      }
      return width;
    }

    // Fallback without Intl.Segmenter: iterate code points, skipping combining/ZWJ sequences
    const cps = Array.from(s);
    for (let i = 0; i < cps.length; i++) {
      const ch = cps[i];
      if (ch === "\u200d") {
        // ZWJ joins following emoji into the preceding grapheme cluster
        if (i + 1 < cps.length) i++;
        continue;
      }
      width += graphemeClusterWidth(ch);
    }
    return width;
  }

  function isUnicodePunctuation(ch) {
    return Boolean(ch) && /[\p{P}\p{S}]/u.test(ch);
  }

  function isUnicodeWhitespace(ch) {
    return !ch || /\s/.test(ch);
  }

  function isAllCapsWord(word) {
    return Boolean(word) && word.length >= 2 && /^[A-Z][A-Z'\u2019]+$/.test(word);
  }

  function pushTextNode(nodes, chunk, allowBareDelegationIds) {
    if (!chunk) return;
    if (!allowBareDelegationIds) {
      if (
        nodes.length > 0 &&
        nodes[nodes.length - 1].type === "text" &&
        !nodes[nodes.length - 1].noBarePills
      ) {
        nodes[nodes.length - 1].text += chunk;
      } else {
        nodes.push({ type: "text", text: chunk });
      }
      return;
    }

    // Convert bare dlg_N handles ONLY inside ordinary text nodes (never paths/URLs/identifiers)
    const bareRe = /(^|[^\w:\/\[\-.])(dlg_\d+)(?![\w-])/g;
    let last = 0;
    let match;
    while ((match = bareRe.exec(chunk)) !== null) {
      const prefix = match[1] || "";
      const id = match[2];
      const textEnd = match.index + prefix.length;
      if (textEnd > last) {
        pushTextNode(nodes, chunk.slice(last, textEnd), false);
      }
      nodes.push({ type: "pill", id: id });
      last = match.index + match[0].length;
    }
    if (last < chunk.length) {
      pushTextNode(nodes, chunk.slice(last), false);
    }
  }

  function finalizeInlineTokens(tokens, allowBare) {
    // 1. Convert unmatched delimiter tokens back to text and merge adjacent plain text nodes
    const merged = [];
    for (let i = 0; i < tokens.length; i++) {
      const tok = tokens[i];
      if (tok.type === "delim") {
        if (tok.count > 0) {
          const lit = tok.ch.repeat(tok.count);
          if (
            merged.length > 0 &&
            merged[merged.length - 1].type === "text" &&
            !merged[merged.length - 1].noBarePills
          ) {
            merged[merged.length - 1].text += lit;
          } else {
            merged.push({ type: "text", text: lit });
          }
        }
      } else if (tok.type === "text") {
        if (tok.noBarePills) {
          merged.push({ type: "text", text: tok.text, noBarePills: true });
        } else if (
          merged.length > 0 &&
          merged[merged.length - 1].type === "text" &&
          !merged[merged.length - 1].noBarePills
        ) {
          merged[merged.length - 1].text += tok.text;
        } else {
          merged.push({ type: "text", text: tok.text });
        }
      } else {
        merged.push(tok);
      }
    }

    // 2. Linkify bare dlg_N handles in ordinary text nodes after delimiter resolution
    const out = [];
    for (let i = 0; i < merged.length; i++) {
      const node = merged[i];
      if (node.type === "text") {
        if (node.noBarePills || !allowBare) {
          out.push({ type: "text", text: node.text });
        } else {
          pushTextNode(out, node.text, true);
        }
      } else {
        out.push(node);
      }
    }
    return out;
  }

  function resolveEmphasisDelimiters(tokens, allowBare) {
    for (let closerIdx = 0; closerIdx < tokens.length; closerIdx++) {
      while (closerIdx < tokens.length) {
        const closer = tokens[closerIdx];
        if (!closer || closer.type !== "delim" || !closer.canClose || closer.count <= 0) {
          break;
        }

        // Search backwards for the nearest matching opener delimiter run
        let openerIdx = -1;
        for (let j = closerIdx - 1; j >= 0; j--) {
          const cand = tokens[j];
          if (
            !cand ||
            cand.type !== "delim" ||
            cand.ch !== closer.ch ||
            !cand.canOpen ||
            cand.count <= 0
          ) {
            continue;
          }
          if (closer.ch === "~") {
            if (cand.count === 2 && closer.count === 2) {
              openerIdx = j;
              break;
            }
            continue;
          }
          // CommonMark Rule of 3 for intraword / dual-flanking delimiter runs
          if (
            (cand.canClose || closer.canOpen) &&
            closer.origCount % 3 !== 0 &&
            (cand.origCount + closer.origCount) % 3 === 0
          ) {
            continue;
          }
          openerIdx = j;
          break;
        }

        if (openerIdx < 0) {
          break;
        }

        const opener = tokens[openerIdx];
        const useCount = closer.ch === "~" || (opener.count >= 2 && closer.count >= 2) ? 2 : 1;
        const nodeType = closer.ch === "~" ? "del" : useCount === 2 ? "strong" : "em";
        const innerTokens = tokens.slice(openerIdx + 1, closerIdx);
        const wrapped = {
          type: nodeType,
          children: finalizeInlineTokens(innerTokens, allowBare),
        };

        opener.count -= useCount;
        closer.count -= useCount;

        const removeOpener = opener.count === 0;
        const removeCloser = closer.count === 0;
        const spliceStart = removeOpener ? openerIdx : openerIdx + 1;
        const spliceEnd = removeCloser ? closerIdx + 1 : closerIdx;
        tokens.splice(spliceStart, spliceEnd - spliceStart, wrapped);

        if (removeCloser) {
          closerIdx = spliceStart;
          break;
        }
        closerIdx = spliceStart + 1;
      }
    }
    return finalizeInlineTokens(tokens, allowBare);
  }

  function parseInlineNodes(raw, opts) {
    const text = String(raw == null ? "" : raw).replace(/\r\n/g, "\n");
    const options = opts || {};
    const inLink = Boolean(options.inLink);
    const allowBare = !inLink && options.allowBareDelegationIds !== false;
    const tokens = [];
    let buf = "";
    let i = 0;

    const flushBuf = function () {
      if (buf) {
        tokens.push({ type: "text", text: buf });
        buf = "";
      }
    };

    while (i < text.length) {
      const ch = text[i];

      // Backslash escapes and hard line breaks (ONLY when followed by a physical newline)
      if (ch === "\\" && i + 1 < text.length) {
        const nextCh = text[i + 1];
        if (nextCh === "\n") {
          flushBuf();
          tokens.push({ type: "hardbreak" });
          i += 2;
          while (i < text.length && (text[i] === " " || text[i] === "\t")) i++;
          continue;
        }
        if (/[\\`*_{}\[\]()#+\-.!|~]/.test(nextCh)) {
          buf += nextCh;
          i += 2;
          continue;
        }
      }

      // Run-length-aware inline code span (backslashes & spaces inside are strictly literal)
      if (ch === BACKTICK) {
        let run = 0;
        while (i + run < text.length && text[i + run] === BACKTICK) run++;
        const closeEnd = findClosingBacktickRun(text, i);
        if (closeEnd > i) {
          flushBuf();
          const rawInner = text.slice(i + run, closeEnd - run).replace(/\n/g, " ");
          tokens.push({ type: "code", text: stripCodeSpanPadding(rawInner) });
          i = closeEnd;
          continue;
        }
        buf += text.slice(i, i + run);
        i += run;
        continue;
      }

      // Soft and hard line breaks on physical newlines outside code spans
      if (ch === "\n") {
        const twoSpaceHard = /( {2,})$/.test(buf);
        if (twoSpaceHard) {
          buf = buf.replace(/ +$/, "");
          flushBuf();
          tokens.push({ type: "hardbreak" });
        } else {
          buf = buf.replace(/[ \t]+$/, "");
          flushBuf();
          tokens.push({ type: "softbreak" });
        }
        i++;
        while (i < text.length && (text[i] === " " || text[i] === "\t")) i++;
        continue;
      }

      // Explicit [[delegation:ID]] chip
      if (ch === "[" && text.startsWith("[[delegation:", i)) {
        const closeChip = text.indexOf("]]", i + 13);
        if (closeChip >= 0) {
          const cleanId = text.slice(i + 13, closeChip).trim();
          if (VALID_DELEGATION_ID_RE.test(cleanId) && !inLink) {
            flushBuf();
            tokens.push({ type: "pill", id: cleanId });
            i = closeChip + 2;
            continue;
          }
          // Preserve invalid or nested-in-link chip syntax as literal text (never partial bare pill)
          flushBuf();
          tokens.push({ type: "text", text: text.slice(i, closeChip + 2), noBarePills: true });
          i = closeChip + 2;
          continue;
        }
      }

      // Markdown link [label](url) with balanced parentheses
      if (ch === "[" && !inLink) {
        const linkMatch = matchMarkdownLinkAt(text, i);
        if (linkMatch) {
          flushBuf();
          const safe = sanitizeUrl(linkMatch.url);
          const fileLink = safe ? null : parseFileLinkUrl(linkMatch.url);
          const childOpts = Object.assign({}, options, {
            inLink: true,
            allowBareDelegationIds: false,
          });
          const children = parseInlineNodes(linkMatch.label, childOpts);
          if (safe) {
            tokens.push({ type: "link", url: safe, children: children });
          } else if (fileLink) {
            tokens.push({
              type: "file_link",
              path: fileLink.path,
              startLine: fileLink.startLine,
              endLine: fileLink.endLine,
              rawUrl: fileLink.rawUrl,
              children: children,
            });
          } else {
            // Fallback: emit parsed label nodes (single-escaped at serialization, no double-escaping)
            for (let c = 0; c < children.length; c++) {
              tokens.push(children[c]);
            }
          }
          i = linkMatch.end;
          continue;
        }
      }

      // CommonMark flanking delimiter runs for *, _, and GFM ~~
      if (ch === "*" || ch === "_" || ch === "~") {
        let run = 0;
        while (i + run < text.length && text[i + run] === ch) run++;
        const before = i > 0 ? text[i - 1] : " ";
        const after = i + run < text.length ? text[i + run] : " ";
        const beforeIsSpace = isUnicodeWhitespace(before);
        const afterIsSpace = isUnicodeWhitespace(after);
        const beforeIsPunct = !beforeIsSpace && isUnicodePunctuation(before);
        const afterIsPunct = !afterIsSpace && isUnicodePunctuation(after);
        const leftFlanking = !afterIsSpace && (!afterIsPunct || beforeIsSpace || beforeIsPunct);
        const rightFlanking = !beforeIsSpace && (!beforeIsPunct || afterIsSpace || afterIsPunct);

        let canOpen = false;
        let canClose = false;
        if (ch === "*") {
          canOpen = leftFlanking;
          canClose = rightFlanking;
        } else if (ch === "_") {
          canOpen = leftFlanking && (!rightFlanking || beforeIsPunct);
          canClose = rightFlanking && (!leftFlanking || afterIsPunct);
        } else if (ch === "~" && run === 2) {
          canOpen = leftFlanking;
          canClose = rightFlanking;
        }

        if (canOpen || canClose) {
          flushBuf();
          tokens.push({
            type: "delim",
            ch: ch,
            count: run,
            origCount: run,
            canOpen: canOpen,
            canClose: canClose,
          });
        } else {
          buf += text.slice(i, i + run);
        }
        i += run;
        continue;
      }

      buf += ch;
      i++;
    }

    flushBuf();
    return resolveEmphasisDelimiters(tokens, allowBare);
  }

  function joinParagraphLines(pLines) {
    if (!pLines || pLines.length === 0) return "";
    const lastIdx = pLines.length - 1;
    const prepared = [];
    for (let i = 0; i < pLines.length; i++) {
      let ln = String(pLines[i] == null ? "" : pLines[i]);
      // Strip leading ASCII spaces/tabs on line 0; subsequent lines are stripped outside code spans
      if (i === 0) ln = ln.replace(/^[ \t]+/, "");
      // Strip trailing ASCII spaces/tabs ONLY on the final line of the paragraph
      if (i === lastIdx) ln = ln.replace(/[ \t]+$/, "");
      prepared.push(ln);
    }
    return prepared.join("\n");
  }

  function parseParagraphInlineNodes(pLines, opts) {
    return parseInlineNodes(joinParagraphLines(pLines), opts);
  }

  function resolvePillLabel(id, opts) {
    if (opts && typeof opts.resolveDelegationLabel === "function") {
      const label = opts.resolveDelegationLabel(id);
      if (label) return String(label);
    }
    const m = /^dlg_(\d+)$/.exec(id);
    if (m) return "#" + m[1];
    return id;
  }

  function extractVisibleText(nodes, opts) {
    let out = "";
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      if (n.type === "text" || n.type === "code") {
        out += n.text;
      } else if (n.type === "softbreak" || n.type === "hardbreak") {
        out += " ";
      } else if (n.type === "pill") {
        out += resolvePillLabel(n.id, opts);
      } else if (n.children) {
        out += extractVisibleText(n.children, opts);
      }
    }
    return out;
  }

  // Combined raw-text scanner for identifier-safe CodeShape semantic tokens.
  // Order matters: URLs, file paths, versions, handles, and hex IDs match whole
  // before signed numbers / numeric ranges+units or prose words so path/version segments stay clean.
  const CS_SEMANTIC_SCAN_RE = new RegExp(
    [
      "(https?:\\/\\/[^\\s<>()]+|mailto:[^\\s<>()]+)",
      "((?:~\\/|\\.{1,2}\\/|[A-Za-z0-9_.-]+\\/)[A-Za-z0-9_./-]+)",
      "(\\bv\\d+(?:\\.\\d+)+(?:-[A-Za-z0-9.-]+)?\\b|\\b\\d+\\.\\d+\\.\\d+(?:-[A-Za-z0-9.-]+)?\\b)",
      "((?:@[A-Za-z0-9_.-]+|#[A-Za-z0-9_-]+|\\bdlg_[A-Za-z0-9_-]+\\b))",
      "(\\b0x[0-9a-fA-F]+\\b|\\b(?=[0-9a-fA-F]*[a-fA-F])(?=[0-9a-fA-F]*\\d)[0-9a-fA-F]{7,64}\\b)",
      "((?<![A-Za-z0-9_./+-])(?:[+-]?\\d+(?:[.,_]\\d+)*(?:[\u2013-]\\d+(?:[.,_]\\d+)*)?)(?:%|ns|us|µs|μs|ms|min|hr|km|cm|mm|s|m|h|d|px|em|rem|vh|vw|pt|KiB|MiB|GiB|TiB|KB|MB|GB|TB|kb|mb|gb|tb|B|kHz|MHz|GHz|Hz|fps|x)?(?![A-Za-z0-9_]|-\\d))",
      "((?<![A-Za-z0-9_])[A-Za-z][A-Za-z'\u2019]*(?![A-Za-z0-9_]))",
    ].join("|"),
    "g"
  );

  function serializeTextWithSemanticTokens(rawText, enableSemanticTokens) {
    if (!rawText) return "";
    if (!enableSemanticTokens) return escapeHtml(rawText);

    CS_SEMANTIC_SCAN_RE.lastIndex = 0;
    let out = "";
    let last = 0;
    let match;
    while ((match = CS_SEMANTIC_SCAN_RE.exec(rawText)) !== null) {
      if (match.index > last) {
        out += escapeHtml(rawText.slice(last, match.index));
      }
      const full = match[0];
      const numTok = match[6];
      const wordTok = match[7];
      if (numTok) {
        out += '<span class="cs-tok-num">' + escapeHtml(numTok) + "</span>";
      } else if (wordTok) {
        // Avoid coloring ALL-CAPS acronym/operator tokens (e.g. OR AND NOT IF) as prose keywords/negation
        if (isAllCapsWord(wordTok)) {
          out += escapeHtml(wordTok);
        } else {
          const norm = wordTok.replace(/\u2019/g, "'").toLowerCase();
          if (CS_NEGATION_WORDS.has(norm)) {
            out += '<span class="cs-tok-neg">' + escapeHtml(wordTok) + "</span>";
          } else if (
            CS_SUBORDINATING_WORDS.has(norm) ||
            CS_COORDINATING_WORDS.has(norm) ||
            CS_ADVERBIAL_WORDS.has(norm)
          ) {
            out += '<span class="cs-tok-kw">' + escapeHtml(wordTok) + "</span>";
          } else {
            out += escapeHtml(wordTok);
          }
        }
      } else {
        // Protected identifier (URL, file path, version, handle, hex ID)
        out += escapeHtml(full);
      }
      last = match.index + full.length;
    }
    if (last < rawText.length) {
      out += escapeHtml(rawText.slice(last));
    }
    return out;
  }

  function renderPillHtml(id, opts) {
    const resolvedLabel = resolvePillLabel(id, opts);
    return (
      '<button type="button" class="delegation-pill" data-action="open-delegation" data-delegation-id="' +
      escapeHtml(id) +
      '" title="' +
      escapeHtml(id) +
      '"><span class="delegation-pill-glyph" aria-hidden="true">⋔</span>' +
      escapeHtml(resolvedLabel) +
      "</button>"
    );
  }

  function serializeInlineNodes(nodes, opts) {
    const options = opts || {};
    const semantic = Boolean(options.semanticTokens);
    let out = "";
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      if (n.type === "text") {
        out += serializeTextWithSemanticTokens(n.text, semantic);
      } else if (n.type === "softbreak") {
        out += "\n";
      } else if (n.type === "hardbreak") {
        out += "<br />";
      } else if (n.type === "code") {
        out += "<code>" + escapeHtml(n.text) + "</code>";
      } else if (n.type === "pill") {
        out += renderPillHtml(n.id, options);
      } else if (n.type === "link") {
        const innerOpts = Object.assign({}, options, { semanticTokens: false });
        out +=
          '<a href="' +
          escapeHtml(n.url) +
          '" target="_blank" rel="noopener noreferrer">' +
          serializeInlineNodes(n.children, innerOpts) +
          "</a>";
      } else if (n.type === "file_link") {
        const innerOpts = Object.assign({}, options, { semanticTokens: false });
        out += formatFileLinkHtml(n, serializeInlineNodes(n.children, innerOpts));
      } else if (n.type === "strong") {
        out += "<strong>" + serializeInlineNodes(n.children, options) + "</strong>";
      } else if (n.type === "em") {
        out += "<em>" + serializeInlineNodes(n.children, options) + "</em>";
      } else if (n.type === "del") {
        out += "<del>" + serializeInlineNodes(n.children, options) + "</del>";
      }
    }
    return out;
  }

  function renderInlineMarkdown(raw, opts) {
    const nodes = parseInlineNodes(raw, opts);
    return serializeInlineNodes(nodes, opts);
  }

  /* ---- Typed Inline -> CodeShape Prose Token Pipeline ---- */

  function intersectMarks(a, b) {
    return {
      strong: Boolean(a.strong && b.strong),
      del: Boolean(a.del && b.del),
      em: Boolean(a.em && b.em),
    };
  }

  function flattenNodesToProseRuns(nodes, opts) {
    const runs = [];
    let currentRun = [];
    let currentPieces = [];

    const flushToken = function () {
      if (currentPieces.length === 0) return;
      currentRun.push(makeProseToken(currentPieces, opts));
      currentPieces = [];
    };

    const flushRun = function () {
      flushToken();
      if (currentRun.length > 0) {
        runs.push(currentRun);
        currentRun = [];
      }
    };

    const walk = function (list, marks) {
      for (let i = 0; i < list.length; i++) {
        const n = list[i];
        if (n.type === "strong") {
          walk(n.children, { strong: true, del: marks.del, em: marks.em });
        } else if (n.type === "del") {
          walk(n.children, { strong: marks.strong, del: true, em: marks.em });
        } else if (n.type === "em") {
          walk(n.children, { strong: marks.strong, del: marks.del, em: true });
        } else if (n.type === "softbreak") {
          flushToken();
        } else if (n.type === "hardbreak") {
          flushRun();
        } else if (n.type === "code") {
          currentPieces.push({
            kind: "code",
            text: n.text,
            visibleText: n.text,
            marks: marks,
          });
        } else if (n.type === "pill") {
          currentPieces.push({
            kind: "pill",
            id: n.id,
            visibleText: resolvePillLabel(n.id, opts),
            marks: marks,
          });
        } else if (n.type === "link") {
          currentPieces.push({
            kind: "link",
            url: n.url,
            children: n.children,
            visibleText: extractVisibleText(n.children, opts),
            marks: marks,
          });
        } else if (n.type === "file_link") {
          currentPieces.push({
            kind: "file_link",
            path: n.path,
            startLine: n.startLine,
            endLine: n.endLine,
            rawUrl: n.rawUrl,
            children: n.children,
            visibleText: extractVisibleText(n.children, opts),
            marks: marks,
          });
        } else if (n.type === "text") {
          // Split ONLY on breakable ASCII whitespace so nonbreaking whitespace (\u00a0) is preserved
          const parts = n.text.split(/([ \t\r\n\f\v]+)/);
          for (let p = 0; p < parts.length; p++) {
            const part = parts[p];
            if (!part) continue;
            if (/^[ \t\r\n\f\v]+$/.test(part)) {
              flushToken();
            } else {
              currentPieces.push({
                kind: "text",
                text: part,
                visibleText: part,
                marks: marks,
              });
            }
          }
        }
      }
    };

    walk(nodes, { strong: false, del: false, em: false });
    flushRun();
    return runs;
  }

  function makeProseToken(pieces, opts) {
    let visibleText = "";
    let isPureText = true;
    for (let i = 0; i < pieces.length; i++) {
      const pc = pieces[i];
      visibleText += pc.visibleText;
      if (pc.kind !== "text") isPureText = false;
    }
    const first = pieces[0];
    const last = pieces[pieces.length - 1];
    return {
      pieces: pieces,
      visibleText: visibleText,
      visibleLen: measureVisibleWidth(visibleText),
      isPureText: isPureText,
      leadingText: first && first.kind === "text" ? first.text : "",
      trailingText: last && last.kind === "text" ? last.text : "",
      firstMarks: first ? first.marks : { strong: false, del: false, em: false },
      lastMarks: last ? last.marks : { strong: false, del: false, em: false },
    };
  }

  function measureTokensVisibleLen(tokens) {
    if (!tokens || tokens.length === 0) return 0;
    let total = 0;
    for (let i = 0; i < tokens.length; i++) {
      if (i > 0) total += 1;
      total += tokens[i].visibleLen;
    }
    return total;
  }

  function tokensVisibleText(tokens) {
    return tokens
      .map(function (t) {
        return t.visibleText;
      })
      .join(" ");
  }

  function serializeProseTokens(tokens, opts) {
    const options = opts || {};
    const semantic = Boolean(options.semanticTokens);
    const openStack = [];
    let out = "";

    const tagNameFor = function (key) {
      if (key === "strong") return "strong";
      if (key === "del") return "del";
      return "em";
    };

    const syncMarks = function (targetMarks) {
      // Find deepest index where current openStack stops matching targetMarks
      let keep = 0;
      const desiredOrder = ["strong", "del", "em"].filter(function (k) {
        return Boolean(targetMarks[k]);
      });
      while (
        keep < openStack.length &&
        keep < desiredOrder.length &&
        openStack[keep] === desiredOrder[keep]
      ) {
        keep++;
      }
      while (openStack.length > keep) {
        const closed = openStack.pop();
        out += "</" + tagNameFor(closed) + ">";
      }
      while (openStack.length < desiredOrder.length) {
        const nextKey = desiredOrder[openStack.length];
        openStack.push(nextKey);
        out += "<" + tagNameFor(nextKey) + ">";
      }
    };

    for (let t = 0; t < tokens.length; t++) {
      const tok = tokens[t];
      if (t > 0) {
        const prevMarks = tokens[t - 1].lastMarks;
        const shared = intersectMarks(prevMarks, tok.firstMarks);
        syncMarks(shared);
        out += " ";
      }
      for (let p = 0; p < tok.pieces.length; p++) {
        const pc = tok.pieces[p];
        syncMarks(pc.marks);
        if (pc.kind === "text") {
          out += serializeTextWithSemanticTokens(pc.text, semantic);
        } else if (pc.kind === "code") {
          out += "<code>" + escapeHtml(pc.text) + "</code>";
        } else if (pc.kind === "pill") {
          out += renderPillHtml(pc.id, options);
        } else if (pc.kind === "link") {
          const innerOpts = Object.assign({}, options, { semanticTokens: false });
          out +=
            '<a href="' +
            escapeHtml(pc.url) +
            '" target="_blank" rel="noopener noreferrer">' +
            serializeInlineNodes(pc.children, innerOpts) +
            "</a>";
        } else if (pc.kind === "file_link") {
          const innerOpts = Object.assign({}, options, { semanticTokens: false });
          out += formatFileLinkHtml(pc, serializeInlineNodes(pc.children, innerOpts));
        }
      }
    }

    syncMarks({ strong: false, del: false, em: false });
    return out;
  }

  function csNormalizeWord(word) {
    const stripped = String(word || "")
      .replace(/^[^a-zA-Z0-9'\u2019]+/, "")
      .replace(/[^a-zA-Z0-9'\u2019]+$/, "")
      .replace(/\u2019/g, "'")
      .toLowerCase();
    return stripped || null;
  }

  function csEndsWithSentencePunctuation(word) {
    let slice = String(word || "");
    while (slice.length > 0) {
      const ch = slice[slice.length - 1];
      if (
        ch === '"' ||
        ch === "'" ||
        ch === ")" ||
        ch === "]" ||
        ch === "\u201d" ||
        ch === "\u2019"
      ) {
        slice = slice.slice(0, -1);
      } else {
        break;
      }
    }
    if (!slice) return false;
    const last = slice[slice.length - 1];
    return last === "." || last === "!" || last === "?" || last === "…";
  }

  function csIsAbbreviationOrInitial(word) {
    if (!word || word.length < 2 || word[word.length - 1] !== ".") return false;
    const stem = word.slice(0, -1);
    if (stem.length === 1 && stem >= "A" && stem <= "Z") return true;
    return CS_ABBREVIATIONS.has(stem.toLowerCase());
  }

  function csStartsSentenceToken(word) {
    let slice = String(word || "");
    while (slice.length > 0) {
      const ch = slice[0];
      if (
        ch === '"' ||
        ch === "'" ||
        ch === "(" ||
        ch === "[" ||
        ch === "\u201c" ||
        ch === "\u2018"
      ) {
        slice = slice.slice(1);
      } else {
        break;
      }
    }
    if (!slice) return false;
    const c = slice[0];
    return (c >= "A" && c <= "Z") || (c >= "0" && c <= "9");
  }

  function splitCodeShapeSentenceTokens(tokens) {
    const sentences = [];
    let current = [];
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      current.push(token);
      if (i + 1 >= tokens.length) continue;
      // Check trailing text piece so atomic links/code followed by "." still split cleanly
      if (!token.trailingText) continue;
      const next = tokens[i + 1];
      if (
        csEndsWithSentencePunctuation(token.trailingText) &&
        !(token.isPureText && csIsAbbreviationOrInitial(token.visibleText)) &&
        csStartsSentenceToken(next.visibleText)
      ) {
        sentences.push(current);
        current = [];
      }
    }
    if (current.length > 0) sentences.push(current);
    return sentences;
  }

  function splitParentheticalTokenChunks(sentenceTokens, opts) {
    // Locate balanced top-level (...) spans using pure-text leading "(" and trailing ")" tokens
    // while never splitting inside code spans, links, pills, or URLs.
    const pairs = [];
    const stack = [];
    for (let i = 0; i < sentenceTokens.length; i++) {
      const tok = sentenceTokens[i];
      if (tok.isPureText && tok.visibleText.includes("://")) continue;
      if (tok.leadingText && tok.leadingText.startsWith("(")) {
        // Count unmatched opening parens at start of token
        let openCount = 0;
        while (openCount < tok.leadingText.length && tok.leadingText[openCount] === "(")
          openCount++;
        for (let k = 0; k < openCount; k++) stack.push(i);
      }
      if (tok.trailingText && tok.trailingText.includes(")")) {
        const trimmedTrailing = tok.trailingText.replace(/[.,;:!?]+$/, "");
        let closeCount = 0;
        for (
          let idx = trimmedTrailing.length - 1;
          idx >= 0 && trimmedTrailing[idx] === ")";
          idx--
        ) {
          closeCount++;
        }
        for (let k = 0; k < closeCount && stack.length > 0; k++) {
          pairs.push({ start: stack.pop(), end: i });
        }
      }
    }

    if (pairs.length === 0) {
      return [{ tokens: sentenceTokens, isParenthetical: false }];
    }

    pairs.sort(function (a, b) {
      return a.start - b.start;
    });
    const outer = [];
    for (let p = 0; p < pairs.length; p++) {
      if (outer.length === 0 || pairs[p].start > outer[outer.length - 1].end) {
        outer.push(pairs[p]);
      }
    }

    const chunks = [];
    let last = 0;
    for (let p = 0; p < outer.length; p++) {
      const pair = outer[p];
      const parenTokens = sentenceTokens.slice(pair.start, pair.end + 1);
      const parenVisibleLen = measureTokensVisibleLen(parenTokens);
      const innerLen = Math.max(0, parenVisibleLen - 2);
      if (innerLen < CS_MIN_PARENTHETICAL_INNER_COLS) continue;

      const beforeTokens = sentenceTokens.slice(last, pair.start);
      const beforeCols = measureTokensVisibleLen(beforeTokens);
      // Require minimum visible prefix if non-empty so tiny prefixes don't dangle alone
      if (beforeTokens.length > 0 && beforeCols < CS_MIN_TRAILING_SEGMENT_COLS) continue;

      if (beforeTokens.length > 0) {
        chunks.push({ tokens: beforeTokens, isParenthetical: false });
      }
      chunks.push({ tokens: parenTokens, isParenthetical: true });
      last = pair.end + 1;
    }

    const tailTokens = sentenceTokens.slice(last);
    if (tailTokens.length > 0) {
      chunks.push({ tokens: tailTokens, isParenthetical: false });
    }
    return chunks.length > 0 ? chunks : [{ tokens: sentenceTokens, isParenthetical: false }];
  }

  function csClauseDepthAfterConnector(word, depth, prefixCols, remainingCols) {
    if (remainingCols < CS_MIN_REMAINING_COLS) return null;
    const rawCore = String(word || "")
      .replace(/^[^a-zA-Z0-9'\u2019]+/, "")
      .replace(/[^a-zA-Z0-9'\u2019]+$/, "");
    if (isAllCapsWord(rawCore)) return null;
    const norm = csNormalizeWord(word);
    if (!norm) return null;
    let trigger = null;
    if (CS_SUBORDINATING_WORDS.has(norm)) trigger = "subord";
    else if (CS_COORDINATING_WORDS.has(norm)) trigger = "coord";
    else if (CS_ADVERBIAL_WORDS.has(norm)) trigger = "adverb";
    else return null;
    const minPrefix = trigger === "coord" ? CS_MIN_COORD_PREFIX_COLS : CS_MIN_SUBORD_PREFIX_COLS;
    if (prefixCols < minPrefix) return null;
    return trigger === "subord" ? Math.min(depth + 1, CS_MAX_SUBORDINATE_DEPTH) : 1;
  }

  function csEndsWithClausePunctuation(text) {
    if (!text) return false;
    const last = text[text.length - 1];
    return last === "," || last === ";" || last === ":" || last === "—" || last === "–";
  }

  function splitCodeShapeClauseTokens(tokens) {
    const segments = [];
    let current = [];
    const totalCols = measureTokensVisibleLen(tokens);
    let currentCols = 0;
    let consumedCols = 0;
    let depth = 0;

    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      const remainingCols = Math.max(0, totalCols - consumedCols);
      if (current.length > 0 && token.isPureText) {
        const nextDepth = csClauseDepthAfterConnector(
          token.visibleText,
          depth,
          currentCols,
          remainingCols
        );
        if (nextDepth !== null) {
          segments.push({ tokens: current, depth: depth });
          current = [];
          depth = nextDepth;
          currentCols = 0;
        }
      }

      current.push(token);
      const tokenCols = token.visibleLen + (current.length > 1 ? 1 : 0);
      currentCols += tokenCols;
      consumedCols += token.visibleLen + (i > 0 ? 1 : 0);

      const afterCols = Math.max(0, totalCols - consumedCols);
      const isStandaloneDash =
        token.isPureText && (token.visibleText === "—" || token.visibleText === "–");
      const hasClausePunct = Boolean(
        token.trailingText && csEndsWithClausePunctuation(token.trailingText)
      );
      const canBreakAfterPunct =
        (isStandaloneDash || hasClausePunct) &&
        currentCols >= CS_MIN_PUNCT_PREFIX_COLS &&
        afterCols >= CS_MIN_PUNCT_REMAINING_COLS;

      if (canBreakAfterPunct) {
        segments.push({ tokens: current, depth: depth });
        current = [];
        depth = Math.max(depth, 1);
        currentCols = 0;
      }
    }

    if (current.length > 0) {
      segments.push({ tokens: current, depth: depth });
    }

    for (let idx = segments.length - 1; idx > 0; idx--) {
      if (measureTokensVisibleLen(segments[idx].tokens) < CS_MIN_TRAILING_SEGMENT_COLS) {
        segments[idx - 1].tokens = segments[idx - 1].tokens.concat(segments[idx].tokens);
        segments.splice(idx, 1);
      }
    }
    return segments;
  }

  function shapeTokenRun(allTokens, layoutMode, opts) {
    if (!allTokens || allTokens.length === 0) return [];
    const mode = normalizeLayoutMode(layoutMode);
    const options = opts || {};
    const indent = usesCodeShapeIndent(mode);
    const sentences = splitCodeShapeSentenceTokens(allTokens);
    const lines = [];

    for (let s = 0; s < sentences.length; s++) {
      const sentenceTokens = sentences[s];
      const sentenceVisibleLen = measureTokensVisibleLen(sentenceTokens);
      if (sentenceVisibleLen <= CS_DEFAULT_TARGET_WIDTH) {
        lines.push({
          text: tokensVisibleText(sentenceTokens),
          tokens: sentenceTokens,
          visibleLen: sentenceVisibleLen,
          depth: 0,
          parenthetical: false,
          sentenceStart: true,
        });
        continue;
      }

      const chunks = splitParentheticalTokenChunks(sentenceTokens, options);
      const sentenceLines = [];
      let firstSegment = true;
      let lastDepth = 0;

      for (let c = 0; c < chunks.length; c++) {
        const chunk = chunks[c];
        if (chunk.isParenthetical) {
          const depth = indent ? Math.min(lastDepth + 1, CS_MAX_SUBORDINATE_DEPTH) : 0;
          sentenceLines.push({
            text: tokensVisibleText(chunk.tokens),
            tokens: chunk.tokens,
            visibleLen: measureTokensVisibleLen(chunk.tokens),
            depth: depth,
            parenthetical: true,
            sentenceStart: firstSegment,
          });
          firstSegment = false;
          continue;
        }
        const segments = splitCodeShapeClauseTokens(chunk.tokens);
        for (let k = 0; k < segments.length; k++) {
          const seg = segments[k];
          const depth = indent ? (firstSegment ? 0 : Math.max(1, seg.depth)) : 0;
          sentenceLines.push({
            text: tokensVisibleText(seg.tokens),
            tokens: seg.tokens,
            visibleLen: measureTokensVisibleLen(seg.tokens),
            depth: depth,
            parenthetical: false,
            sentenceStart: firstSegment,
          });
          lastDepth = depth;
          firstSegment = false;
        }
      }

      // Cross-chunk trailing orphan merge so short tails (e.g. "OK.") never dangle alone
      for (let idx = sentenceLines.length - 1; idx > 0; idx--) {
        if (sentenceLines[idx].visibleLen < CS_MIN_TRAILING_SEGMENT_COLS) {
          const prev = sentenceLines[idx - 1];
          prev.tokens = prev.tokens.concat(sentenceLines[idx].tokens);
          prev.visibleLen = measureTokensVisibleLen(prev.tokens);
          prev.text = tokensVisibleText(prev.tokens);
          sentenceLines.splice(idx, 1);
        }
      }

      for (let k = 0; k < sentenceLines.length; k++) {
        lines.push(sentenceLines[k]);
      }
    }
    return lines;
  }

  function shapeInlineNodesToLines(nodes, layoutMode, opts) {
    const runs = flattenNodesToProseRuns(nodes, opts);
    const out = [];
    for (let r = 0; r < runs.length; r++) {
      const shaped = shapeTokenRun(runs[r], layoutMode, opts);
      for (let k = 0; k < shaped.length; k++) {
        out.push(shaped[k]);
      }
    }
    return out;
  }

  function shapeParagraphClauses(paragraph, layoutMode, opts) {
    const raw = String(paragraph == null ? "" : paragraph);
    if (isBlankLine(raw)) return [];
    const options = opts || {};
    const nodes = parseInlineNodes(raw, options);
    return shapeInlineNodesToLines(nodes, layoutMode, options);
  }

  function renderShapedInlineSegmentsHtml(pLines, layoutMode, inlineOpts) {
    const mode = normalizeLayoutMode(layoutMode);
    // Parse paragraph inlines ONCE across all reading modes so mode switches never alter Markdown parsing
    const nodes = parseParagraphInlineNodes(pLines, inlineOpts);
    if (mode === "plain") {
      return serializeInlineNodes(nodes, inlineOpts);
    }

    const shapedInlineOpts = Object.assign({}, inlineOpts || {}, {
      semanticTokens: mode === "codeshape",
    });
    const shaped = shapeInlineNodesToLines(nodes, mode, shapedInlineOpts);
    const lineHtmlParts = [];
    for (let k = 0; k < shaped.length; k++) {
      const seg = shaped[k];
      const cls =
        "cs-line cs-d" +
        seg.depth +
        (seg.parenthetical ? " cs-parenthetical" : "") +
        (seg.sentenceStart ? " cs-sent-start" : "");
      lineHtmlParts.push(
        '<span class="' +
          cls +
          '">' +
          serializeProseTokens(seg.tokens, shapedInlineOpts) +
          "</span>"
      );
    }
    return lineHtmlParts.join("\n");
  }

  function renderShapedParagraphHtml(pLines, layoutMode, inlineOpts) {
    const mode = normalizeLayoutMode(layoutMode);
    const inner = renderShapedInlineSegmentsHtml(pLines, mode, inlineOpts);
    if (mode === "plain") {
      return "<p>" + inner + "</p>";
    }
    return '<p class="cs-para cs-mode-' + escapeHtml(mode) + '">' + inner + "</p>";
  }

  function renderCodeBlockHtml(lang, codeText) {
    const cleanLang = String(lang || "")
      .trim()
      .toLowerCase();
    const isDiff = cleanLang === "diff" || cleanLang === "patch";
    let bodyHtml;
    if (isDiff) {
      const lines = codeText.split("\n");
      // Join with "" so block-level .code-diff-line spans inside <pre> do not double-space
      bodyHtml = lines
        .map(function (line) {
          const esc = escapeHtml(line);
          if (line.startsWith("+") && !line.startsWith("+++")) {
            return '<span class="code-diff-line diff-add">' + esc + "</span>";
          }
          if (line.startsWith("-") && !line.startsWith("---")) {
            return '<span class="code-diff-line diff-del">' + esc + "</span>";
          }
          if (line.startsWith("@@")) {
            return '<span class="code-diff-line diff-hunk">' + esc + "</span>";
          }
          return '<span class="code-diff-line">' + esc + "</span>";
        })
        .join("");
    } else {
      bodyHtml = escapeHtml(codeText);
    }
    return (
      '<div class="code-block">' +
      '<div class="code-block-header">' +
      "<span>" +
      escapeHtml(cleanLang || "text") +
      "</span>" +
      '<button type="button" class="code-copy-btn" data-action="copy-code">Copy</button>' +
      "</div>" +
      "<pre><code>" +
      bodyHtml +
      "</code></pre>" +
      "</div>"
    );
  }

  /* ---- Escape & Code-Span-Aware GFM Pipe Table Scanner ---- */
  function splitTableRowCells(row) {
    let s = String(row || "").trim();
    if (s.startsWith("|")) s = s.slice(1);
    // Strip trailing unescaped pipe only
    if (s.endsWith("|")) {
      let bs = 0;
      for (let k = s.length - 2; k >= 0 && s[k] === "\\"; k--) bs++;
      if (bs % 2 === 0) s = s.slice(0, -1);
    }
    const cells = [];
    let cur = "";
    let i = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === BACKTICK) {
        const closeEnd = findClosingBacktickRun(s, i);
        if (closeEnd > i) {
          cur += s.slice(i, closeEnd);
          i = closeEnd;
          continue;
        }
      }
      if (ch === "\\" && i + 1 < s.length && s[i + 1] === "|") {
        cur += "|";
        i += 2;
        continue;
      }
      if (ch === "|") {
        cells.push(cur.trim());
        cur = "";
        i++;
        continue;
      }
      cur += ch;
      i++;
    }
    cells.push(cur.trim());
    return cells;
  }

  function parseGfmTableAlignments(line) {
    if (!line) return null;
    const hasPipe = line.includes("|");
    if (!hasPipe && !/^[ \t]*:?-{3,}:?[ \t]*$/.test(line)) return null;
    const cells = splitTableRowCells(line);
    if (cells.length === 0) return null;
    const cellRe = hasPipe ? /^:?-{1,}:?$/ : /^:?-{3,}:?$/;
    const alignments = [];
    for (let i = 0; i < cells.length; i++) {
      const cell = cells[i];
      if (!cellRe.test(cell)) return null;
      const left = cell.startsWith(":");
      const right = cell.endsWith(":");
      if (left && right) alignments.push("center");
      else if (right) alignments.push("right");
      else if (left) alignments.push("left");
      else alignments.push(null);
    }
    return alignments;
  }

  function isGfmTableSeparatorRow(line) {
    return parseGfmTableAlignments(line) !== null;
  }

  function hasUnescapedPipe(line) {
    let i = 0;
    while (i < line.length) {
      if (line[i] === BACKTICK) {
        const closeEnd = findClosingBacktickRun(line, i);
        if (closeEnd > i) {
          i = closeEnd;
          continue;
        }
      }
      if (line[i] === "\\" && i + 1 < line.length) {
        i += 2;
        continue;
      }
      if (line[i] === "|") return true;
      i++;
    }
    return false;
  }

  function leadingIndentCols(line) {
    let cols = 0;
    for (let i = 0; i < line.length; i++) {
      if (line[i] === " ") cols += 1;
      else if (line[i] === "\t") cols += 4 - (cols % 4);
      else break;
    }
    return cols;
  }

  function stripIndentCols(line, maxCols) {
    let cols = 0;
    let i = 0;
    while (i < line.length && cols < maxCols) {
      if (line[i] === " ") {
        cols += 1;
        i++;
      } else if (line[i] === "\t") {
        const step = 4 - (cols % 4);
        if (cols + step > maxCols) {
          return " ".repeat(cols + step - maxCols) + line.slice(i + 1);
        }
        cols += step;
        i++;
      } else {
        break;
      }
    }
    return line.slice(i);
  }

  function matchListItemStart(line) {
    const ulMatch = /^([ \t]*)([-*+])([ \t]+)(.*)$/.exec(line);
    if (ulMatch) {
      const indent = leadingIndentCols(ulMatch[1]);
      const gapCols = leadingIndentCols(ulMatch[3]);
      // CommonMark: 5+ spaces after list marker means 1 space belongs to marker and remainder is indented code
      if (gapCols >= 5 && ulMatch[4]) {
        const afterOne = stripIndentCols(ulMatch[3], 1);
        return {
          type: "ul",
          startNum: 1,
          indent: indent,
          contentIndent: indent + ulMatch[2].length + 1,
          content: afterOne + ulMatch[4],
        };
      }
      return {
        type: "ul",
        startNum: 1,
        indent: indent,
        contentIndent: indent + ulMatch[2].length + gapCols,
        content: ulMatch[4],
      };
    }
    const olMatch = /^([ \t]*)(\d+)\.([ \t]+)(.*)$/.exec(line);
    if (olMatch) {
      const indent = leadingIndentCols(olMatch[1]);
      const gapCols = leadingIndentCols(olMatch[3]);
      if (gapCols >= 5 && olMatch[4]) {
        const afterOne = stripIndentCols(olMatch[3], 1);
        return {
          type: "ol",
          startNum: Number(olMatch[2]),
          indent: indent,
          contentIndent: indent + olMatch[2].length + 1 + 1,
          content: afterOne + olMatch[4],
        };
      }
      return {
        type: "ol",
        startNum: Number(olMatch[2]),
        indent: indent,
        contentIndent: indent + olMatch[2].length + 1 + gapCols,
        content: olMatch[4],
      };
    }
    return null;
  }

  function isHorizontalRuleLine(line) {
    if (leadingIndentCols(line) >= 4) return false;
    return /^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$/.test(line);
  }

  function isBlockInterrupt(lines, idx) {
    const line = lines[idx];
    if (!line || isBlankLine(line)) return true;
    // Indented code blocks (4+ spaces) cannot interrupt a paragraph in CommonMark
    if (leadingIndentCols(line) >= 4) return false;
    const trimmed = line.replace(/^ {0,3}/, "");
    if (FENCE_LINE_RE.test(trimmed)) return true;
    if (/^#{1,6}[ \t]+/.test(trimmed)) return true;
    if (/^>/.test(trimmed)) return true;
    if (isHorizontalRuleLine(line)) return true;
    if (matchListItemStart(line)) return true;
    if (
      hasUnescapedPipe(line) &&
      idx + 1 < lines.length &&
      isGfmTableSeparatorRow(lines[idx + 1])
    ) {
      return true;
    }
    return false;
  }

  function parseMarkdownBlocks(lines, layoutMode, inlineOpts) {
    const blocks = [];
    let sawBlankAfterBlock = false;
    let hadBlankBetweenBlocks = false;
    let i = 0;
    let blockStartLine = 0;

    const pushBlock = function (blk) {
      if (sawBlankAfterBlock && blocks.length > 0) {
        hadBlankBetweenBlocks = true;
        sawBlankAfterBlock = false;
      }
      blk.startLine = blockStartLine;
      blocks.push(blk);
    };

    while (i < lines.length) {
      const line = lines[i];

      // Blank line
      if (isBlankLine(line)) {
        if (blocks.length > 0) sawBlankAfterBlock = true;
        i++;
        continue;
      }
      blockStartLine = i;

      // Inline live browser card block: [[browser:session|url|label]]
      const browserCardMatch = line.match(INLINE_BROWSER_CARD_LINE_RE);
      if (browserCardMatch) {
        const card = parseInlineBrowserCardToken(browserCardMatch[1]);
        if (card) {
          pushBlock({ type: "browser_card", html: renderInlineBrowserCardHtml(card) });
          i++;
          continue;
        }
      }

      // Indented code block (4+ leading indent columns at a block boundary)
      if (leadingIndentCols(line) >= 4) {
        const codeLines = [];
        while (i < lines.length) {
          if (isBlankLine(lines[i])) {
            let peek = i;
            while (peek < lines.length && isBlankLine(lines[peek])) peek++;
            if (peek < lines.length && leadingIndentCols(lines[peek]) >= 4) {
              while (i < peek) {
                codeLines.push(stripIndentCols(lines[i], 4));
                i++;
              }
              continue;
            }
            break;
          }
          if (leadingIndentCols(lines[i]) >= 4) {
            codeLines.push(stripIndentCols(lines[i], 4));
            i++;
            continue;
          }
          break;
        }
        pushBlock({ type: "code", html: renderCodeBlockHtml("", codeLines.join("\n")) });
        continue;
      }

      const trimmedLead = line.replace(/^ {0,3}/, "");

      // Fenced code block
      const fenceMatch = trimmedLead.match(FENCE_OPEN_RE);
      if (fenceMatch) {
        const fenceChar = fenceMatch[1][0];
        const fenceLen = fenceMatch[1].length;
        const lang = fenceMatch[2].trim();
        const closeRe = new RegExp("^ {0,3}" + fenceChar + "{" + fenceLen + ",}[ \\t]*$");
        const codeLines = [];
        let closedFence = false;
        i++;
        while (i < lines.length) {
          if (closeRe.test(lines[i])) {
            closedFence = true;
            i++;
            break;
          }
          codeLines.push(lines[i]);
          i++;
        }
        pushBlock({
          type: "code",
          closedFence: closedFence,
          html: renderCodeBlockHtml(lang, codeLines.join("\n")),
        });
        continue;
      }

      // Standalone horizontal rule (must be at block boundary; setext H2 Title\n--- is handled in paragraph)
      if (isHorizontalRuleLine(line)) {
        pushBlock({ type: "hr", html: "<hr />" });
        i++;
        continue;
      }

      // ATX Heading H1-H6 (unsplit, inline-formatted without semantic word colors)
      const headingMatch = /^(#{1,6})[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$/.exec(trimmedLead);
      if (headingMatch) {
        const level = headingMatch[1].length;
        pushBlock({
          type: "heading",
          html:
            "<h" +
            level +
            ">" +
            renderInlineMarkdown(headingMatch[2].replace(/[ \t]+$/, ""), inlineOpts) +
            "</h" +
            level +
            ">",
        });
        i++;
        continue;
      }

      // Recursive blockquote
      if (/^>/.test(trimmedLead)) {
        const qLines = [];
        while (i < lines.length && /^ {0,3}>/.test(lines[i])) {
          qLines.push(lines[i].replace(/^ {0,3}> ?/, ""));
          i++;
        }
        const innerBlocks = parseMarkdownBlocks(qLines, layoutMode, inlineOpts);
        pushBlock({
          type: "blockquote",
          html:
            "<blockquote>" +
            innerBlocks
              .map(function (b) {
                return b.html;
              })
              .join("") +
            "</blockquote>",
        });
        continue;
      }

      // Escape & code-span-aware GFM pipe table with column alignment
      const tableAlignments =
        hasUnescapedPipe(line) && i + 1 < lines.length
          ? parseGfmTableAlignments(lines[i + 1])
          : null;
      if (tableAlignments) {
        const headers = splitTableRowCells(line);
        i += 2;
        const rows = [];
        while (i < lines.length && !isBlankLine(lines[i]) && hasUnescapedPipe(lines[i])) {
          rows.push(splitTableRowCells(lines[i]));
          i++;
        }
        let colCount = headers.length;
        for (let r = 0; r < rows.length; r++) {
          if (rows[r].length > colCount) colCount = rows[r].length;
        }
        const alignAttr = function (colIdx) {
          const a = tableAlignments[colIdx];
          if (a === "left" || a === "center" || a === "right") {
            return ' class="md-align-' + a + '"';
          }
          return "";
        };
        const theadCells = [];
        for (let c = 0; c < colCount; c++) {
          theadCells.push(
            "<th" +
              alignAttr(c) +
              ">" +
              renderInlineMarkdown(headers[c] || "", inlineOpts) +
              "</th>"
          );
        }
        const tbodyRows = rows.map(function (r) {
          const cells = [];
          for (let c = 0; c < colCount; c++) {
            cells.push(
              "<td" + alignAttr(c) + ">" + renderInlineMarkdown(r[c] || "", inlineOpts) + "</td>"
            );
          }
          return "<tr>" + cells.join("") + "</tr>";
        });
        pushBlock({
          type: "table",
          html:
            '<div class="md-table-wrap"><table class="md-table"><thead><tr>' +
            theadCells.join("") +
            "</tr></thead><tbody>" +
            tbodyRows.join("") +
            "</tbody></table></div>",
        });
        continue;
      }

      // Nested / ordered / unordered lists with tight vs loose spacing, task checkboxes, & indented code inside <li>
      const listStart = matchListItemStart(line);
      if (listStart) {
        const listType = listStart.type;
        const baseIndent = listStart.indent;
        const startNum = listStart.startNum;
        const rawItems = [];
        let isLoose = false;

        while (i < lines.length) {
          const itemStart = matchListItemStart(lines[i]);
          if (!itemStart || itemStart.type !== listType || itemStart.indent !== baseIndent) {
            break;
          }
          const itemLines = [itemStart.content];
          const minChildIndent = Math.max(baseIndent + 2, itemStart.contentIndent);
          i++;

          while (i < lines.length) {
            const cur = lines[i];
            if (isBlankLine(cur)) {
              // Look ahead past blank lines to see if indented continuation or next sibling follows
              let peek = i + 1;
              while (peek < lines.length && isBlankLine(lines[peek])) peek++;
              if (peek >= lines.length) break;
              const nextIndent = leadingIndentCols(lines[peek]);
              const nextItem = matchListItemStart(lines[peek]);
              if (nextIndent >= baseIndent + 2) {
                itemLines.push("");
                i++;
                continue;
              }
              if (nextItem && nextItem.type === listType && nextItem.indent === baseIndent) {
                isLoose = true;
                i = peek;
              }
              break;
            }

            const curIndent = leadingIndentCols(cur);
            const curItem = matchListItemStart(cur);
            if (curItem && curItem.indent <= baseIndent) {
              break;
            }
            if (curIndent >= baseIndent + 2) {
              itemLines.push(stripIndentCols(cur, Math.min(curIndent, minChildIndent)));
              i++;
              continue;
            }
            // Lazy continuation line directly attached to the item paragraph (not a new block)
            if (itemLines[itemLines.length - 1] !== "" && !isBlockInterrupt(lines, i)) {
              itemLines.push(cur.replace(/^[ \t]+/, ""));
              i++;
              continue;
            }
            break;
          }

          const childBlocks = parseMarkdownBlocks(itemLines, layoutMode, inlineOpts);
          if (childBlocks.hadBlankBetweenBlocks) {
            isLoose = true;
          }
          rawItems.push({ childBlocks: childBlocks });
        }

        const mode = normalizeLayoutMode(layoutMode);
        let hasTaskItems = false;
        const itemsHtml = rawItems.map(function (item) {
          const childBlocks = item.childBlocks;
          let taskCheckboxHtml = "";
          let isTaskItem = false;

          if (
            childBlocks.length > 0 &&
            childBlocks[0].type === "paragraph" &&
            childBlocks[0].pLines &&
            childBlocks[0].pLines.length > 0
          ) {
            const firstLine = childBlocks[0].pLines[0];
            const taskMatch = /^\[([ xX])\](?:[ \t]+|$)/.exec(firstLine);
            if (taskMatch) {
              isTaskItem = true;
              hasTaskItems = true;
              const checked = taskMatch[1].toLowerCase() === "x";
              taskCheckboxHtml =
                '<input type="checkbox" class="md-task-checkbox" disabled' +
                (checked ? " checked" : "") +
                " />";
              const updatedLines = childBlocks[0].pLines.slice();
              updatedLines[0] = firstLine.slice(taskMatch[0].length);
              childBlocks[0] = {
                type: "paragraph",
                pLines: updatedLines,
                html: renderShapedParagraphHtml(updatedLines, mode, inlineOpts),
              };
            }
          }

          const liClasses = [];
          if (
            !isLoose &&
            mode !== "plain" &&
            childBlocks.length > 0 &&
            childBlocks[0].type === "paragraph"
          ) {
            liClasses.push("cs-li", "cs-mode-" + escapeHtml(mode));
          }
          if (isLoose) {
            liClasses.push("md-li-loose");
          }
          if (isTaskItem) {
            liClasses.push("md-task-item");
          }
          const liOpen = liClasses.length > 0 ? '<li class="' + liClasses.join(" ") + '">' : "<li>";

          if (!isLoose) {
            const innerParts = childBlocks.map(function (b) {
              if (b.type === "paragraph") {
                return renderShapedInlineSegmentsHtml(b.pLines, mode, inlineOpts);
              }
              return b.html;
            });
            return liOpen + taskCheckboxHtml + innerParts.join("") + "</li>";
          }

          return (
            liOpen +
            taskCheckboxHtml +
            childBlocks
              .map(function (b) {
                return b.html;
              })
              .join("") +
            "</li>"
          );
        });

        let openTag;
        if (listType === "ol") {
          openTag = startNum !== 1 ? '<ol start="' + escapeHtml(String(startNum)) + '">' : "<ol>";
        } else {
          openTag = hasTaskItems ? '<ul class="md-task-list">' : "<ul>";
        }
        pushBlock({
          type: "list",
          loose: isLoose,
          html: openTag + itemsHtml.join("") + "</" + listType + ">",
        });
        continue;
      }

      // Paragraph (or Setext H1/H2 when immediately followed by === / --- underline)
      const pLines = [];
      let setextLevel = 0;
      while (i < lines.length) {
        if (pLines.length > 0 && leadingIndentCols(lines[i]) < 4) {
          const setextMatch = /^ {0,3}(=+|-+)[ \t]*$/.exec(lines[i]);
          if (setextMatch) {
            setextLevel = setextMatch[1][0] === "=" ? 1 : 2;
            i++;
            break;
          }
        }
        if (pLines.length > 0 && isBlockInterrupt(lines, i)) {
          break;
        }
        pLines.push(lines[i]);
        i++;
      }

      if (setextLevel > 0) {
        const headingNodes = parseParagraphInlineNodes(pLines, inlineOpts);
        pushBlock({
          type: "heading",
          html:
            "<h" +
            setextLevel +
            ">" +
            serializeInlineNodes(headingNodes, inlineOpts) +
            "</h" +
            setextLevel +
            ">",
        });
      } else if (pLines.length > 0) {
        pushBlock({
          type: "paragraph",
          pLines: pLines,
          html: renderShapedParagraphHtml(pLines, layoutMode, inlineOpts),
        });
      } else {
        // Safety advance on unexpected non-consumed line
        pushBlock({
          type: "paragraph",
          pLines: [lines[i]],
          html: renderShapedParagraphHtml([lines[i]], layoutMode, inlineOpts),
        });
        i++;
      }
    }

    blocks.hadBlankBetweenBlocks = hadBlankBetweenBlocks;
    return blocks;
  }

  function renderMarkdownBlocks(source, opts) {
    const text = String(source == null ? "" : source).replace(/\r\n/g, "\n");
    if (isBlankLine(text)) return [];
    const options = opts || {};
    const layoutMode = options.layoutMode ? normalizeLayoutMode(options.layoutMode) : "plain";
    const inlineOpts = {
      resolveDelegationLabel: options.resolveDelegationLabel,
      allowBareDelegationIds: options.allowBareDelegationIds,
    };
    return parseMarkdownBlocks(text.split("\n"), layoutMode, inlineOpts);
  }

  function renderMarkdown(source, opts) {
    const blocks = renderMarkdownBlocks(source, opts);
    if (blocks.length === 0) return "";
    return blocks
      .map(function (b) {
        return b.html;
      })
      .join("");
  }

  function createBlockElementFromHtml(html, docObj) {
    const tmp = docObj.createElement("div");
    tmp.innerHTML = html;
    if (tmp.children && tmp.children.length === 1) {
      return tmp.firstElementChild || tmp.children[0];
    }
    tmp.className = "md-block";
    return tmp;
  }

  function tryPatchBlockElementInPlace(el, nextHtml) {
    if (!el || el.nodeType !== 1) return false;
    const openEnd = nextHtml.indexOf(">");
    const closeStart = nextHtml.lastIndexOf("</");
    if (openEnd <= 1 || closeStart <= openEnd) return false;
    const openTag = nextHtml.slice(0, openEnd + 1);
    const closeTag = nextHtml.slice(closeStart);
    const expectedClose = "</" + el.tagName.toLowerCase() + ">";
    if (closeTag !== expectedClose) return false;
    if (el._streamOpenTag !== openTag) return false;
    el.innerHTML = nextHtml.slice(openEnd + 1, closeStart);
    return true;
  }

  function extractOpenTag(html) {
    const idx = html.indexOf(">");
    return idx > 1 ? html.slice(0, idx + 1) : "";
  }

  function computeCommitSplitOffset(tailText, tailBlocks) {
    if (!tailBlocks || tailBlocks.length < 2) return null;
    const lines = tailText.split("\n");
    for (let k = tailBlocks.length - 2; k >= 0; k--) {
      const blk = tailBlocks[k];
      const nextBlk = tailBlocks[k + 1];
      const splitLine = nextBlk && typeof nextBlk.startLine === "number" ? nextBlk.startLine : -1;
      if (splitLine <= 0 || splitLine >= lines.length) continue;
      const safeBoundary =
        isBlankLine(lines[splitLine - 1]) ||
        blk.type === "heading" ||
        blk.type === "hr" ||
        blk.closedFence === true;
      if (!safeBoundary) continue;
      if (blk.type === "list" && nextBlk.type === "list") continue;
      let charOffset = 0;
      for (let li = 0; li < splitLine; li++) {
        charOffset += lines[li].length + 1;
      }
      return { commitCount: k + 1, charOffset: charOffset };
    }
    return null;
  }

  function patchStreamingMarkdownContainer(container, source, opts, docObj) {
    if (!container) return;
    const targetDoc = docObj || container.ownerDocument;
    if (!targetDoc) return;
    const raw = String(source == null ? "" : source);
    const options = opts || {};
    const mode = options.layoutMode ? normalizeLayoutMode(options.layoutMode) : "plain";

    // Compare cached source + layoutMode (never browser-normalized innerHTML)
    if (
      container._streamSource === raw &&
      container._streamLayoutMode === mode &&
      !raw.includes("dlg_")
    ) {
      return;
    }

    const normalized = raw.replace(/\r\n/g, "\n");
    const prevBlocks = Array.isArray(container._streamBlocks) ? container._streamBlocks : [];
    let committedPrefix = container._streamCommittedPrefix || "";
    let committedCount = container._streamCommittedCount || 0;

    let canUseCommitted =
      committedPrefix.length > 0 &&
      committedCount > 0 &&
      committedCount <= prevBlocks.length &&
      container._streamLayoutMode === mode &&
      normalized.startsWith(committedPrefix) &&
      !committedPrefix.includes("dlg_") &&
      container.children.length >= committedCount;
    if (canUseCommitted) {
      for (let ci = 0; ci < committedCount; ci++) {
        if (!prevBlocks[ci] || prevBlocks[ci].el !== container.children[ci]) {
          canUseCommitted = false;
          break;
        }
      }
    }
    if (!canUseCommitted) {
      committedPrefix = "";
      committedCount = 0;
    }

    const tailSource =
      committedPrefix.length > 0 ? normalized.slice(committedPrefix.length) : normalized;
    const nextTailBlocks = renderMarkdownBlocks(tailSource, options);

    let prefixLen = committedCount;
    const maxTailPrefix = Math.min(prevBlocks.length - committedCount, nextTailBlocks.length);
    let tailMatch = 0;
    while (
      tailMatch < maxTailPrefix &&
      prevBlocks[committedCount + tailMatch].html === nextTailBlocks[tailMatch].html &&
      prevBlocks[committedCount + tailMatch].el &&
      prevBlocks[committedCount + tailMatch].el.parentNode === container
    ) {
      tailMatch++;
    }
    prefixLen = committedCount + tailMatch;

    const totalNextLen = committedCount + nextTailBlocks.length;
    if (
      prefixLen === prevBlocks.length &&
      prefixLen === totalNextLen &&
      container.children.length === prefixLen
    ) {
      container._streamSource = raw;
      container._streamLayoutMode = mode;
      return;
    }

    const updatedBlocks = prevBlocks.slice(0, prefixLen);
    let startAppendIdx = tailMatch;

    if (
      totalNextLen === prevBlocks.length &&
      prefixLen === totalNextLen - 1 &&
      container.children.length === totalNextLen
    ) {
      const lastPrev = prevBlocks[prefixLen];
      const lastNextHtml = nextTailBlocks[tailMatch].html;
      if (lastPrev && lastPrev.el && tryPatchBlockElementInPlace(lastPrev.el, lastNextHtml)) {
        updatedBlocks.push({ html: lastNextHtml, el: lastPrev.el });
        startAppendIdx = nextTailBlocks.length;
      }
    }

    if (startAppendIdx < nextTailBlocks.length) {
      while (container.children.length > prefixLen) {
        const lastChild = container.children[container.children.length - 1];
        if (lastChild && typeof lastChild.remove === "function") {
          lastChild.remove();
        } else if (lastChild && typeof container.removeChild === "function") {
          container.removeChild(lastChild);
        } else {
          break;
        }
      }

      for (let k = startAppendIdx; k < nextTailBlocks.length; k++) {
        const html = nextTailBlocks[k].html;
        const el = createBlockElementFromHtml(html, targetDoc);
        el._streamOpenTag = extractOpenTag(html);
        container.appendChild(el);
        updatedBlocks.push({ html: html, el: el });
      }
    }

    const split = computeCommitSplitOffset(tailSource, nextTailBlocks);
    if (split && split.charOffset > 0) {
      const nextCommittedPrefix = committedPrefix + tailSource.slice(0, split.charOffset);
      if (!nextCommittedPrefix.includes("dlg_")) {
        committedPrefix = nextCommittedPrefix;
        committedCount = committedCount + split.commitCount;
      }
    }

    container._streamSource = raw;
    container._streamLayoutMode = mode;
    container._streamBlocks = updatedBlocks;
    container._streamCommittedPrefix = committedPrefix;
    container._streamCommittedCount = committedCount;
  }

  function formatToolReasoningBodyHtml(card, fallbackCmd, opts) {
    const options = opts || {};
    const rawReasoning = String((card && card.reasoning) || "")
      .replace(/\r\n/g, "\n")
      .trim();
    const depth = Number(card && card.depth) || 0;
    const toolReasoningMode = normalizeToolReasoningMode(options.toolReasoningMode);
    const toolReasoningLines = Number(options.toolReasoningLines) || 0;
    const inlineOpts = {
      resolveDelegationLabel: options.resolveDelegationLabel,
      semanticTokens: false,
    };

    if (!rawReasoning) {
      return {
        hasReasoning: false,
        html: '<span class="tool-command-fallback">' + escapeHtml(fallbackCmd) + "</span>",
      };
    }

    const normalized = normalizeReasoningLead(rawReasoning);
    const isCodemode = String((card && card.tool_name) || "") === "codemode";
    const lineCap = !isCodemode && toolReasoningLines > 0 ? toolReasoningLines : null;
    const explicitLines = normalized
      .split(/\n+/)
      .map(function (ln) {
        return ln.replace(/^[ \t]+|[ \t]+$/g, "");
      })
      .filter(Boolean);

    if (depth === 0 && toolReasoningMode === "codeshape") {
      // Preserve explicit line/block boundaries before shaping, then apply line cap to displayed rows
      const displayedRows = [];
      for (let i = 0; i < explicitLines.length; i++) {
        const shaped = shapeParagraphClauses(explicitLines[i], "codeshape", inlineOpts);
        for (let k = 0; k < shaped.length; k++) {
          displayedRows.push(shaped[k]);
        }
      }
      if (displayedRows.length > 0) {
        const truncated = lineCap != null && displayedRows.length > lineCap;
        const parts = displayedRows.map(function (seg, idx) {
          const overflow = truncated && idx >= lineCap;
          const isLastVisible = truncated && idx === lineCap - 1;
          const cls =
            "cs-line cs-d" +
            seg.depth +
            (seg.parenthetical ? " cs-parenthetical" : "") +
            (overflow ? " tool-line-overflow" : "");
          return (
            '<span class="' +
            cls +
            '">' +
            serializeProseTokens(seg.tokens, inlineOpts) +
            (isLastVisible ? '<span class="tool-line-ellipsis" aria-hidden="true">…</span>' : "") +
            "</span>"
          );
        });
        return {
          hasReasoning: true,
          html:
            '<span class="tool-reasoning-inline tool-reasoning-codeshape">' +
            parts.join("\n") +
            "</span>",
        };
      }
    }

    // Compact mode (or nested tool card): preserve explicit lines and apply line cap against displayed rows
    const truncated = lineCap != null && explicitLines.length > lineCap;
    const inlineHtml =
      explicitLines.length > 1
        ? explicitLines
            .map(function (ln, idx) {
              const overflow = truncated && idx >= lineCap;
              const isLastVisible = truncated && idx === lineCap - 1;
              const cls = "tool-reasoning-line" + (overflow ? " tool-line-overflow" : "");
              return (
                '<span class="' +
                cls +
                '">' +
                renderInlineMarkdown(ln, inlineOpts) +
                (isLastVisible
                  ? '<span class="tool-line-ellipsis" aria-hidden="true">…</span>'
                  : "") +
                "</span>"
              );
            })
            .join("\n")
        : renderInlineMarkdown(explicitLines[0] || normalized, inlineOpts);

    return {
      hasReasoning: true,
      html: '<span class="tool-reasoning-inline">' + inlineHtml + "</span>",
    };
  }

  /* =====================================================================
   * WORK PROJECTION NORMALIZATION
   * Supports both native control_socket.zig { counts, jobs } and
   * pre-bucketed { needs_you, active, waiting, recent, wakes }.
   * ===================================================================== */
  function extractJobNumericId(job) {
    if (!job || typeof job !== "object") return -1;
    if (typeof job.numeric_id === "number" && Number.isFinite(job.numeric_id)) {
      return job.numeric_id;
    }
    const handle = typeof job.handle === "string" ? job.handle.trim() : "";
    const handleMatch = /^#?(\d+)$/.exec(handle);
    if (handleMatch) return Number(handleMatch[1]);
    const id = typeof job.id === "string" ? job.id.trim() : "";
    const idMatch = /(?:^|_)(\d+)$/.exec(id);
    if (idMatch) return Number(idMatch[1]);
    return -1;
  }

  function extractJobRecencyMs(job) {
    if (!job || typeof job !== "object") return 0;
    const fields = [
      "updated_at_ms",
      "completed_at_ms",
      "finished_at_ms",
      "created_at_ms",
      "timestamp_ms",
    ];
    for (let i = 0; i < fields.length; i += 1) {
      const value = job[fields[i]];
      if (typeof value === "number" && Number.isFinite(value) && value > 0) {
        return value;
      }
    }
    return 0;
  }

  function compareJobsNewestFirst(a, b) {
    const tsA = extractJobRecencyMs(a);
    const tsB = extractJobRecencyMs(b);
    const hasTsA = tsA > 0 ? 1 : 0;
    const hasTsB = tsB > 0 ? 1 : 0;
    if (hasTsB !== hasTsA) {
      return hasTsB - hasTsA;
    }
    if (tsB !== tsA) {
      return tsB - tsA;
    }

    const idA = extractJobNumericId(a);
    const idB = extractJobNumericId(b);
    if (idB !== idA) {
      return idB - idA;
    }

    const strA = String((a && a.id) || "");
    const strB = String((b && b.id) || "");
    if (strA === strB) return 0;
    return strB < strA ? -1 : 1;
  }

  function activeStateSortRank(job) {
    const st = (job && (job.state || job.own_state)) || "";
    switch (st) {
      case "running":
        return 0;
      case "queued":
        return 1;
      case "contact_lost":
        return 2;
      case "paused":
        return 3;
      default:
        return 4;
    }
  }

  function compareActiveJobs(a, b) {
    const rankDiff = activeStateSortRank(a) - activeStateSortRank(b);
    if (rankDiff !== 0) return rankDiff;
    return compareJobsNewestFirst(a, b);
  }

  function isWorktreeSlug(slug) {
    return /^dlg_\d+$/i.test(String(slug || "").trim());
  }

  function inferSpaceFromPath(rawPath, catalog) {
    const p = String(rawPath || "")
      .trim()
      .replace(/\/+$/, "");
    if (!p) return "";
    const cleaned = p
      .replace(/\/\.simplex\/assistant\/worktrees\/dlg_\d+$/i, "")
      .replace(/\/worktrees\/dlg_\d+$/i, "");
    if (Array.isArray(catalog) && catalog.length > 0) {
      for (const sp of catalog) {
        if (!sp || !sp.path || isWorktreeSlug(sp.slug)) continue;
        const spPath = String(sp.path).trim().replace(/\/+$/, "");
        if (spPath && (cleaned === spPath || cleaned.startsWith(spPath + "/"))) {
          return sp.slug;
        }
      }
    }
    const base = cleaned.split("/").filter(Boolean).pop() || "";
    if (
      base &&
      !isWorktreeSlug(base) &&
      base !== "agent" &&
      base !== "home" &&
      base !== "worktrees" &&
      base !== "assistant" &&
      base !== ".simplex"
    ) {
      return base;
    }
    if (Array.isArray(catalog)) {
      const repoSpace = catalog.find(function (sp) {
        return (
          sp &&
          sp.slug &&
          !isWorktreeSlug(sp.slug) &&
          sp.slug !== "assistant" &&
          sp.slug !== "agent"
        );
      });
      if (repoSpace) return repoSpace.slug;
    }
    return "";
  }

  function normalizeSpaces(rawSpaces) {
    if (!Array.isArray(rawSpaces)) return [];
    const seen = new Set();
    const out = [];
    for (const sp of rawSpaces) {
      if (!sp || typeof sp !== "object") continue;
      const slug = typeof sp.slug === "string" ? sp.slug.trim() : "";
      if (!slug || isWorktreeSlug(slug) || seen.has(slug)) continue;
      seen.add(slug);
      out.push({
        slug: slug,
        path: typeof sp.path === "string" ? sp.path : "",
        label:
          typeof sp.label === "string" && sp.label.trim() && !isWorktreeSlug(sp.label)
            ? sp.label.trim()
            : slug,
      });
    }
    return out;
  }

  function resolveJobSpaceSlug(job, spacesCatalog) {
    if (!job || typeof job !== "object") return "assistant";
    const candidates = [job.space_slug, job.space, job.place];
    for (const c of candidates) {
      if (typeof c === "string") {
        const trimmed = c.trim();
        if (trimmed && !isWorktreeSlug(trimmed)) return trimmed;
      }
    }
    const inferred = inferSpaceFromPath(job.repo_root || job.cwd || "", spacesCatalog);
    if (inferred) return inferred;
    return "assistant";
  }

  function humanizeJobTitle(rawTitle, maxChars) {
    let s = String(rawTitle || "")
      .replace(/\s+/g, " ")
      .trim();
    if (!s) return "Background task";
    const wasLongTruncated = s.length >= 70 && !/[.!?)\]]$/.test(s);
    // Strip raw internal worktree / delegation ID tokens
    s = s.replace(/\s+in\s+dlg_\d+\b.*$/i, "");
    s = s.replace(/[⋔↳]\s*#?\d+\s*/g, "");
    s = s.replace(/\bdlg_\d+\b/gi, "");
    s = s.replace(/(?:^|[\s(·])#\d+\b/g, " ");
    // Strip unclosed trailing parentheticals from 72-char backend truncation
    let depth = 0;
    let lastUnclosedIdx = -1;
    for (let i = 0; i < s.length; i++) {
      if (s[i] === "(") {
        if (depth === 0) lastUnclosedIdx = i;
        depth++;
      } else if (s[i] === ")" && depth > 0) {
        depth--;
        if (depth === 0) lastUnclosedIdx = -1;
      }
    }
    if (depth > 0 && lastUnclosedIdx > 8) {
      s = s.slice(0, lastUnclosedIdx);
    }
    s = s
      .replace(/\s+/g, " ")
      .replace(/[\s:\-—·,(]+$/, "")
      .trim();
    if (!s) return "Background task";
    if (wasLongTruncated && (!maxChars || s.length <= maxChars)) {
      const lastSpace = s.lastIndexOf(" ");
      if (lastSpace > Math.floor(s.length * 0.6)) {
        const tail = s.slice(lastSpace + 1);
        if (tail.length <= 5 && /^[a-z]+$/.test(tail)) {
          s =
            s
              .slice(0, lastSpace)
              .replace(/[\s:\-—·,(]+$/, "")
              .trim() + "…";
        }
      }
    }
    if (maxChars && s.length > maxChars) {
      const slice = s.slice(0, maxChars);
      const sp = slice.lastIndexOf(" ");
      const cut = sp >= Math.floor(maxChars * 0.55) ? slice.slice(0, sp) : slice;
      s = cut.replace(/[\s:\-—·,(]+$/, "").trim() + "…";
    }
    return s;
  }

  function humanizeProgressText(rawText) {
    let s = String(rawText || "")
      .replace(/\s+/g, " ")
      .trim();
    if (!s) return "";
    if (/^\$\s*/.test(s)) {
      const cmd = s
        .replace(/^\$\s*/, "")
        .replace(/\s*\(exit\s+\d+[^)]*\)\s*$/i, "")
        .trim();
      if (/\bzig\s+build\s+test\b/i.test(cmd)) return "Running Zig test suite";
      if (/\bzig\s+build\s+lint/i.test(cmd)) return "Checking Zig lint";
      if (/\bzig\s+build\b/i.test(cmd)) return "Building Zig binary";
      if (/\bnode\s+--test\b/i.test(cmd)) return "Running web test suite";
      if (/\bgit\s+(status|diff|log|branch)\b/i.test(cmd)) return "Checking repository status";
      if (/\b(ls|wc|grep|rg|find|cat|head|tail)\b/i.test(cmd)) return "Inspecting workspace files";
      return "Running command";
    }
    s = s
      .replace(/\bdlg_\d+\b/gi, "")
      .replace(/(?:^|\s)#\d+\b/g, " ")
      .replace(/\s+/g, " ")
      .trim();
    if (s.length > 68) {
      const sp = s.slice(0, 68).lastIndexOf(" ");
      s = (sp > 32 ? s.slice(0, sp) : s.slice(0, 67)).trim() + "…";
    }
    return s;
  }

  function parseBoxDrawingCard(rawText) {
    const s = String(rawText || "");
    if (!s.includes("╭") || (!s.includes("╰") && !s.includes("│"))) return null;
    const lines = s
      .split(/\r?\n/)
      .map(function (l) {
        return l.trim();
      })
      .filter(Boolean);
    if (lines.length < 3) return null;
    let title = "Summary";
    const first = lines[0];
    const titleMatch = first.match(/^╭[─\s]*(.+?)[─\s]*╮$/);
    if (titleMatch && titleMatch[1]) {
      title =
        titleMatch[1]
          .replace(/^[◈•·\s]+/, "")
          .replace(/[─\s]+$/, "")
          .trim() || "Summary";
    }
    let subtitle = "";
    const metrics = [];
    for (let i = 1; i < lines.length; i++) {
      const ln = lines[i];
      if (/^[├╰╭]/.test(ln)) continue;
      if (!ln.startsWith("│")) continue;
      const inner = ln.replace(/^│\s*/, "").replace(/\s*│$/, "").trim();
      if (!inner) continue;
      if (!subtitle && i <= 2 && inner.includes("·") && !/\s{2,}/.test(inner)) {
        subtitle = inner;
        continue;
      }
      if (/^Metric\b/i.test(inner) || /^[-─]+$/.test(inner)) continue;
      const cols = inner
        .split(/\s{2,}/)
        .map(function (c) {
          return c.trim();
        })
        .filter(Boolean);
      if (cols.length >= 2) {
        metrics.push({ key: cols[0], value: cols.slice(1).join(" · ") });
      } else if (inner.includes(":")) {
        const idx = inner.indexOf(":");
        metrics.push({ key: inner.slice(0, idx).trim(), value: inner.slice(idx + 1).trim() });
      } else if (!subtitle) {
        subtitle = inner;
      }
    }
    if (!subtitle && metrics.length === 0) return null;
    return { title: title, subtitle: subtitle, metrics: metrics.slice(0, 8) };
  }

  function formatRelativeAge(tsMs) {
    if (!tsMs) return "";
    const diff = Math.max(0, Date.now() - Number(tsMs));
    if (diff < 60000) return "just now";
    const mins = Math.floor(diff / 60000);
    if (mins < 60) return mins + "m ago";
    const hrs = Math.floor(mins / 60);
    if (hrs < 24) return hrs + "h ago";
    return Math.floor(hrs / 24) + "d ago";
  }

  function groupCalmStreamTurns(entries, opts) {
    const options = opts || {};
    const list = Array.isArray(entries) ? entries : [];
    const showInline = Boolean(options.showInlineWorkSteps);
    if (showInline) {
      return {
        showInline: true,
        items: list,
        telemetryByEntryId: new Map(),
        liveTools: [],
      };
    }

    const visibleItems = [];
    const telemetryByEntryId = new Map();
    let pending = {
      tools: [],
      reasoning: [],
      handoffs: [],
      queued: [],
      delegationIds: new Set(),
      durationText: "",
    };
    let lastAssistantId = null;

    const resetPending = function () {
      pending = {
        tools: [],
        reasoning: [],
        handoffs: [],
        queued: [],
        delegationIds: new Set(),
        durationText: "",
      };
    };

    const collectDelegationIds = function (entry) {
      if (entry.delegation_id && VALID_DELEGATION_ID_RE.test(entry.delegation_id)) {
        pending.delegationIds.add(entry.delegation_id);
      }
      const txt = String(entry.text || "");
      let m;
      const re = /\b(dlg_\d+)\b/g;
      while ((m = re.exec(txt)) !== null) pending.delegationIds.add(m[1]);
      const hRe = /⋔\s*#(\d+)\b/g;
      while ((m = hRe.exec(txt)) !== null) pending.delegationIds.add("dlg_" + m[1]);
    };

    for (let i = 0; i < list.length; i++) {
      const entry = list[i];
      if (!entry) continue;
      const role = normalizeEntryRole(entry.role, entry.text, entry.attachments);
      if (role === "handoff_sent") {
        pending.handoffs.push(entry);
        collectDelegationIds(entry);
        continue;
      }
      if (role === "delegation_queued") {
        pending.queued.push(entry);
        collectDelegationIds(entry);
        continue;
      }
      if (role === "reasoning") {
        pending.reasoning.push(entry);
        continue;
      }
      if (role === "tool") {
        pending.tools.push(entry);
        collectDelegationIds(entry);
        continue;
      }
      if (role === "turn_summary") {
        const dur = String(entry.text || "")
          .replace(/^Worked\s+for\s+/i, "")
          .trim();
        if (lastAssistantId != null && dur) {
          const existing = telemetryByEntryId.get(lastAssistantId) || {
            tools: [],
            reasoning: [],
            handoffs: [],
            queued: [],
            delegationIds: [],
            durationText: "",
          };
          existing.durationText = dur;
          telemetryByEntryId.set(lastAssistantId, existing);
        }
        continue;
      }
      if (role === "assistant") {
        const eid = entry.id != null ? String(entry.id) : "idx_" + i;
        const hasPending =
          pending.tools.length > 0 ||
          pending.reasoning.length > 0 ||
          pending.handoffs.length > 0 ||
          pending.queued.length > 0;
        if (hasPending) {
          telemetryByEntryId.set(eid, {
            tools: pending.tools.slice(),
            reasoning: pending.reasoning.slice(),
            handoffs: pending.handoffs.slice(),
            queued: pending.queued.slice(),
            delegationIds: Array.from(pending.delegationIds),
            durationText: "",
          });
          resetPending();
        }
        lastAssistantId = eid;
        visibleItems.push({ entry: entry, index: i });
        continue;
      }
      if (role === "user") {
        resetPending();
        lastAssistantId = null;
        visibleItems.push({ entry: entry, index: i });
        continue;
      }
      // notice
      visibleItems.push({ entry: entry, index: i });
    }

    const liveTools = pending.tools.filter(function (t) {
      return normalizeToolState(t.tool_card && t.tool_card.state) === "running";
    });

    return {
      showInline: false,
      items: visibleItems,
      telemetryByEntryId: telemetryByEntryId,
      liveTools: liveTools,
    };
  }

  function groupWorkBySpaces(work, opts) {
    const options = opts || {};
    const modePref = options.mode === "spaces" || options.mode === "status" ? options.mode : "auto";
    const w = work || normalizeWork(null);
    const catalog = normalizeSpaces(options.spaces || w.spaces || []);
    const labelBySlug = new Map();
    for (const sp of catalog) labelBySlug.set(sp.slug, sp.label);

    // The sidebar pins Scheduled separately; the Work Dashboard still combines it with Waiting.
    const scheduled = [];
    const waiting = [];
    for (const job of w.waiting || []) {
      if ((job.state || job.own_state) === "scheduled") scheduled.push(job);
      else waiting.push(job);
    }

    const nonNeedsJobs = []
      .concat(w.active || [])
      .concat(waiting)
      .concat(w.recent || []);

    const bySlug = new Map();
    for (const job of nonNeedsJobs) {
      const slug = resolveJobSpaceSlug(job, catalog);
      if (!bySlug.has(slug)) bySlug.set(slug, []);
      bySlug.get(slug).push(job);
    }

    const distinctSlugs = new Set();
    for (const sp of catalog) distinctSlugs.add(sp.slug);
    for (const slug of bySlug.keys()) distinctSlugs.add(slug);
    for (const job of scheduled) distinctSlugs.add(resolveJobSpaceSlug(job, catalog));
    for (const job of w.needs_you || []) distinctSlugs.add(resolveJobSpaceSlug(job, catalog));

    const spaceCount = distinctSlugs.size;
    const effectiveMode = modePref === "auto" ? (spaceCount >= 2 ? "spaces" : "status") : modePref;

    const folders = [];
    for (const [slug, jobs] of bySlug.entries()) {
      const activeCount = jobs.filter(function (j) {
        const st = j.state || j.own_state || "";
        return (
          st === "running" ||
          st === "queued" ||
          st === "paused" ||
          st === "contact_lost" ||
          st === "waiting"
        );
      }).length;
      const sorted = jobs.slice().sort(function (a, b) {
        const aAct = a.state === "running" || a.state === "queued" || a.state === "waiting" ? 0 : 1;
        const bAct = b.state === "running" || b.state === "queued" || b.state === "waiting" ? 0 : 1;
        if (aAct !== bAct) return aAct - bAct;
        return compareJobsNewestFirst(a, b);
      });
      folders.push({
        slug: slug,
        label: labelBySlug.get(slug) || (slug === "assistant" ? "Assistant" : slug),
        activeCount: activeCount,
        totalCount: sorted.length,
        jobs: sorted,
      });
    }

    folders.sort(function (a, b) {
      if (a.activeCount > 0 !== b.activeCount > 0) return a.activeCount > 0 ? -1 : 1;
      if (a.slug === "assistant" && b.slug !== "assistant") return 1;
      if (b.slug === "assistant" && a.slug !== "assistant") return -1;
      return a.label.localeCompare(b.label);
    });

    return {
      needs_you: w.needs_you || [],
      waiting: waiting,
      scheduled: scheduled,
      folders: folders,
      spaceCount: spaceCount,
      canToggleSpaces: spaceCount >= 2,
      effectiveMode: effectiveMode,
    };
  }

  /* =====================================================================
   * BRIEF-RAIL SIDEBAR INTELLIGENCE ENGINE
   * Human title normalization, lineage + swarm/topic clustering,
   * artifact normalization, and sub-16ms search/filter/pin/archive model.
   * ===================================================================== */
  const RAIL_NEEDS_CAP = 5;
  const RAIL_AGING_MS = 24 * 60 * 60 * 1000;
  const RAIL_GENERIC_TOPIC_PREFIXES = new Set([
    "fix",
    "add",
    "run",
    "check",
    "test",
    "update",
    "build",
    "create",
    "remove",
    "delete",
    "clean",
    "cleanup",
    "refactor",
    "investigate",
    "review",
    "verify",
    "debug",
    "task",
    "job",
    "work",
    "agent",
    "worker",
    "subagent",
    "delegation",
    "team",
    "swarm",
    "note",
    "todo",
    "wip",
    "draft",
    "patch",
    "hotfix",
    "chore",
    "feat",
    "docs",
    "ci",
  ]);

  function normalizeRailKey(raw) {
    const s = String(raw || "").trim();
    if (!s) return "";
    if (s.startsWith("job:") || s.startsWith("cluster:")) return s;
    return "job:" + s;
  }

  function formatBytesCompact(bytes) {
    const n = Number(bytes);
    if (!Number.isFinite(n) || n <= 0) return "";
    if (n < 1024) return n + " B";
    if (n < 1024 * 1024) return (n / 1024).toFixed(n < 10240 ? 1 : 0) + " KB";
    return (n / (1024 * 1024)).toFixed(1) + " MB";
  }

  function humanizeArtifactTitle(rawPathOrName) {
    const full = String(rawPathOrName || "").trim();
    if (!full) return "Document";
    const base = full.split("/").pop() || full;
    const dotIdx = base.lastIndexOf(".");
    const stem = dotIdx > 0 ? base.slice(0, dotIdx) : base;
    const words = stem
      .replace(/[_-]+/g, " ")
      .replace(/([a-z])([A-Z])/g, "$1 $2")
      .replace(/\s+/g, " ")
      .trim()
      .split(" ")
      .filter(Boolean);
    if (!words.length) return base;
    return words
      .map(function (w) {
        if (w.length <= 3 && /^[A-Z0-9]+$/.test(w)) return w;
        if (/^(api|cli|css|dom|html|http|ia|js|json|mcp|pwa|sql|tui|ui|ux|ws)$/i.test(w)) {
          return w.toUpperCase();
        }
        return w.charAt(0).toUpperCase() + w.slice(1).toLowerCase();
      })
      .join(" ");
  }

  function normalizeArtifactsList(raw) {
    let arr = [];
    if (Array.isArray(raw)) {
      arr = raw;
    } else if (raw && typeof raw === "object") {
      if (Array.isArray(raw.artifacts)) arr = raw.artifacts;
      else if (Array.isArray(raw.files)) arr = raw.files;
      else if (Array.isArray(raw.items)) arr = raw.items;
    }
    const seen = new Set();
    const out = [];
    for (let i = 0; i < arr.length; i++) {
      const item = arr[i];
      if (!item) continue;
      const obj = typeof item === "string" ? { path: item, name: item } : item;
      if (typeof obj !== "object") continue;
      const rawPath = String(
        obj.path || obj.file || obj.rel_path || obj.name || obj.id || ""
      ).trim();
      const rawName = String(obj.name || rawPath.split("/").pop() || obj.title || "").trim();
      if (!rawPath && !rawName) continue;
      const key = rawPath || rawName;
      if (seen.has(key)) continue;
      seen.add(key);
      const base = rawName || rawPath.split("/").pop() || key;
      const dotIdx = base.lastIndexOf(".");
      const ext = dotIdx > 0 ? base.slice(dotIdx + 1).toLowerCase() : "";
      const rawTitle =
        typeof obj.title === "string" && obj.title.trim()
          ? obj.title.trim()
          : humanizeArtifactTitle(base);
      const size = Number(obj.size || obj.bytes || obj.size_bytes || 0) || 0;
      const updatedAtMs =
        Number(obj.updated_at_ms || obj.modified_ms || obj.mtime_ms || obj.mtime || 0) || 0;
      const kind = String(
        obj.kind || obj.category || (ext === "md" ? "markdown" : ext || "file")
      ).trim();
      out.push({
        id: String(obj.id || key),
        path: rawPath || rawName,
        name: base,
        title: rawTitle,
        ext: ext,
        kind: kind,
        size: size,
        updatedAtMs: updatedAtMs,
        url: typeof obj.url === "string" ? obj.url : "",
        content:
          typeof obj.content === "string"
            ? obj.content
            : typeof obj.markdown === "string"
              ? obj.markdown
              : null,
        preview:
          typeof obj.preview === "string"
            ? obj.preview
            : typeof obj.description === "string"
              ? obj.description
              : "",
      });
    }
    out.sort(function (a, b) {
      const aBlog = /engineering_blog|blueprint|spec|vision|design/i.test(a.name) ? 0 : 1;
      const bBlog = /engineering_blog|blueprint|spec|vision|design/i.test(b.name) ? 0 : 1;
      if (aBlog !== bBlog) return aBlog - bBlog;
      if (a.updatedAtMs !== b.updatedAtMs) return b.updatedAtMs - a.updatedAtMs;
      return a.title.localeCompare(b.title);
    });
    return out;
  }

  function stripRawIdsAndNoise(rawText) {
    let s = String(rawText || "");
    if (!s) return "";
    // Remove leading delegation/wake envelopes like "Delegation #56 (dlg_56):" or "Wake #3:"
    s = s.replace(/^\s*(?:delegation|wake)\s*(?:#?\d+)?\s*(?:\([^)]*\))?\s*[:\-—–]?\s*/i, "");
    // Remove parenthetical or bracketed IDs / handles like (dlg_56), [dlg-13], (#28)
    s = s.replace(/[\(\[]\s*(?:dlg[_-]?\d+|wake[_-]?\d+|#\d+)\s*[\)\]]/gi, " ");
    // Remove standalone raw delegation/wake IDs and #123 handles
    s = s.replace(/\b(?:dlg|wake)[_-]?\d+\b/gi, " ");
    s = s.replace(/(^|[\s(\[])#\d+\b/g, "$1");
    // Strip markdown noise
    s = s.replace(/\*\*([^*]+)\*\*/g, "$1");
    s = s.replace(/__([^_]+)__/g, "$1");
    s = s.replace(/`([^`]+)`/g, "$1");
    s = s.replace(/^\s*[#*•▸▸\-]+\s+/, "");
    // Collapse whitespace and trim stray edge punctuation
    s = s.replace(/\s+/g, " ").trim();
    s = s
      .replace(/^[:\-—–|\/\s]+/, "")
      .replace(/[:\-—–|\/\s]+$/, "")
      .trim();
    return s;
  }

  function titleCaseCluster(raw) {
    const clean = String(raw || "")
      .replace(/\s+/g, " ")
      .trim();
    if (!clean) return "";
    if (clean === clean.toLowerCase()) {
      return clean.replace(/\b([a-z])/g, function (_, ch) {
        return ch.toUpperCase();
      });
    }
    return clean;
  }

  const _jobInfoCache = typeof WeakMap === "function" ? new WeakMap() : null;
  function extractSwarmClusterInfo(job) {
    if (_jobInfoCache && job && typeof job === "object") {
      const cacheKey = (job.title || "") + "\u0000" + (job.goal || "");
      const cached = _jobInfoCache.get(job);
      if (cached && cached._k === cacheKey) return cached.v;
      const computed = _extractSwarmClusterInfoUncached(job);
      _jobInfoCache.set(job, { _k: cacheKey, v: computed });
      return computed;
    }
    return _extractSwarmClusterInfoUncached(job);
  }

  function _extractSwarmClusterInfoUncached(job) {
    const rawSource =
      job && typeof job.title === "string" && job.title.trim()
        ? job.title
        : job && typeof job.goal === "string"
          ? job.goal
          : "";
    const cleaned = stripRawIdsAndNoise(rawSource);
    if (!cleaned) {
      return {
        cleaned: "",
        clusterKey: "",
        clusterTitle: "",
        topicKey: "",
        topicTitle: "",
        memberTitle: "",
        memberTag: "",
      };
    }

    // Strip progress bracket counters like [1/6] or (2 of 8)
    const countMatch = cleaned.match(
      /^(.*?)(?:\s*[\(\[]\s*(\d+\s*(?:\/|of)\s*\d+)\s*[\)\]])\s*[:\-—–|]?\s*(.*)$/i
    );
    if (countMatch) {
      const before = countMatch[1].trim();
      const counter = countMatch[2].trim();
      const after = countMatch[3].trim();
      if (before.length >= 3 && after.length >= 2) {
        const cTitle = titleCaseCluster(before);
        return {
          cleaned: cleaned,
          clusterKey: "swarm:" + cTitle.toLowerCase(),
          clusterTitle: cTitle,
          topicKey: "",
          topicTitle: "",
          memberTitle: stripRawIdsAndNoise(after),
          memberTag: counter,
        };
      }
      if (!before && after.length >= 3) {
        return _extractSwarmClusterInfoUncached({ title: after });
      }
    }

    // Pattern 1a: "<Initiative> <Role> <Index/NATO> : <Subtask>"
    // e.g. "Arch Tournament Team Alpha: Evaluate CRDTs", "Browser Architecture Worker 3 — Layout"
    const roleRe =
      /^(.+?)\s+(team|agent|worker|subagent|slot|wave|track|batch|probe|shard|node|runner|instance|replica|unit|pod|group|squad)\s*(?:#?(\d+|[A-Za-z]{1,12}))\s*(?:[:\-—–|]\s*(.+)|$)/i;
    const roleMatch = cleaned.match(roleRe);
    if (roleMatch && roleMatch[1].trim().length >= 3) {
      const base = stripRawIdsAndNoise(roleMatch[1]);
      if (base && !RAIL_GENERIC_TOPIC_PREFIXES.has(base.toLowerCase())) {
        const cTitle = titleCaseCluster(base);
        const tag = (roleMatch[2] + " " + roleMatch[3]).trim();
        const rest = stripRawIdsAndNoise(roleMatch[4] || "");
        return {
          cleaned: cleaned,
          clusterKey: "swarm:" + cTitle.toLowerCase(),
          clusterTitle: cTitle,
          topicKey: "",
          topicTitle: "",
          memberTitle: rest || tag,
          memberTag: tag,
        };
      }
    }

    // Pattern 1b: "<Initiative Swarm|Audit|Suite|...> <Index/Letter> : <Subtask>"
    // e.g. "Browser Swarm 1: Audit viewport", "Security Swarm B — CSP check"
    const swarmRe =
      /^(.+?\b(?:swarm|tournament|audit|sweep|sprint|pipeline|suite|campaign|wave|cluster|fleet|bench|benchmark|scan))\s*(?:#?(\d+|[A-Z]))\s*(?:[:\-—–|]\s*(.+)|$)/i;
    const swarmMatch = cleaned.match(swarmRe);
    if (swarmMatch && swarmMatch[1].trim().length >= 4) {
      const base = stripRawIdsAndNoise(swarmMatch[1]);
      const cTitle = titleCaseCluster(base);
      const rest = stripRawIdsAndNoise(swarmMatch[3] || "");
      return {
        cleaned: cleaned,
        clusterKey: "swarm:" + cTitle.toLowerCase(),
        clusterTitle: cTitle,
        topicKey: "",
        topicTitle: "",
        memberTitle: rest || cTitle,
        memberTag: swarmMatch[2],
      };
    }

    // Pattern 1c: Leading generic role prefix "Worker 3: Fix parser", "Agent Alpha — Audit auth"
    const bareRoleRe =
      /^(?:team|swarm|agent|worker|subagent|slot|wave|track|batch|probe|shard|runner)\s*(?:#?(?:\d+|[A-Za-z]{1,10}))\s*[:\-—–|]\s*(.+)$/i;
    const bareRoleMatch = cleaned.match(bareRoleRe);
    if (bareRoleMatch && bareRoleMatch[1].trim().length >= 3) {
      const rest = stripRawIdsAndNoise(bareRoleMatch[1]);
      return {
        cleaned: rest,
        clusterKey: "",
        clusterTitle: "",
        topicKey: "",
        topicTitle: "",
        memberTitle: rest,
        memberTag: "",
      };
    }

    // Pattern 2: Delimited topic prefix "<Topic>: <Subtask>" or "<Topic> — <Subtask>"
    const delimMatch = cleaned.match(/^([^:—–|\n]{3,44}?)\s*(?::|—|–|\s-\s|\|)\s*(.{3,})$/);
    if (delimMatch) {
      const prefix = stripRawIdsAndNoise(delimMatch[1]);
      const rest = stripRawIdsAndNoise(delimMatch[2]);
      const normPrefix = prefix.toLowerCase();
      const words = normPrefix.split(/\s+/).filter(Boolean);
      const isGeneric = words.length === 1 && RAIL_GENERIC_TOPIC_PREFIXES.has(normPrefix);
      if (prefix.length >= 4 && !isGeneric && words.length <= 5 && rest.length >= 2) {
        const tTitle = titleCaseCluster(prefix);
        return {
          cleaned: cleaned,
          clusterKey: "",
          clusterTitle: "",
          topicKey: "topic:" + normPrefix,
          topicTitle: tTitle,
          memberTitle: rest,
          memberTag: "",
        };
      }
    }

    return {
      cleaned: cleaned,
      clusterKey: "",
      clusterTitle: "",
      topicKey: "",
      topicTitle: "",
      memberTitle: cleaned,
      memberTag: "",
    };
  }

  function truncateHumanTitle(text, maxLen) {
    const limit = maxLen || 64;
    const s = String(text || "").trim();
    if (s.length <= limit) return s;
    const slice = s.slice(0, limit - 1);
    const lastSpace = slice.lastIndexOf(" ");
    if (lastSpace >= Math.floor(limit * 0.55)) {
      return slice.slice(0, lastSpace).replace(/[,.;:\-—–\s]+$/, "") + "…";
    }
    return slice.trim() + "…";
  }

  function humanizeDelegationTitle(job, opts) {
    const options = opts || {};
    const maxLen = options.maxLen || 64;
    const preferMember = Boolean(options.preferMember);
    if (!job || typeof job !== "object") return "Background task";

    const info = extractSwarmClusterInfo(job);
    let candidate = "";
    if (preferMember && info.memberTitle) {
      candidate = info.memberTitle;
    } else if (
      info.clusterKey &&
      info.memberTitle &&
      info.memberTitle.toLowerCase() !== info.clusterTitle.toLowerCase()
    ) {
      candidate = info.memberTitle;
    } else if (info.cleaned) {
      candidate = info.cleaned;
    }

    // Fallback chain: goal -> blocker -> outcome -> progress -> space/state label
    if (!candidate) {
      const fallbacks = [job.goal, job.blocker, job.blocker_text, job.outcome, job.progress];
      for (let i = 0; i < fallbacks.length; i++) {
        const fb = stripRawIdsAndNoise(fallbacks[i]);
        if (fb && fb.length >= 3) {
          candidate = fb;
          break;
        }
      }
    }

    if (!candidate) {
      const slug = resolveJobSpaceSlug(job);
      const st = job.state || job.own_state || "";
      if (st === "scheduled" || job.is_wake) {
        candidate =
          slug && slug !== "assistant" ? titleCaseCluster(slug) + " check" : "Scheduled check";
      } else if (st === "needs_you") {
        candidate =
          slug && slug !== "assistant" ? titleCaseCluster(slug) + " decision" : "Decision needed";
      } else if (slug && slug !== "assistant") {
        candidate = titleCaseCluster(slug) + " task";
      } else if (st === "running" || st === "queued") {
        candidate = "Active task";
      } else if (st === "ready") {
        candidate = "Completed task";
      } else {
        candidate = "Background task";
      }
    }

    // Final safety scrub: NEVER allow raw dlg_XX or #28 in visible sidebar titles
    candidate = stripRawIdsAndNoise(candidate) || "Background task";
    return truncateHumanTitle(candidate, maxLen);
  }

  function jobTimestampMs(job) {
    if (!job || typeof job !== "object") return 0;
    const vals = [
      job.updated_at_ms,
      job.updatedAtMs,
      job.last_event_ms,
      job.created_at_ms,
      job.createdAtMs,
    ];
    for (let i = 0; i < vals.length; i++) {
      const n = Number(vals[i]);
      if (Number.isFinite(n) && n > 0) return n;
    }
    return 0;
  }

  function resolveJobParentId(job) {
    if (!job || typeof job !== "object") return "";
    const p = job.parent_id || job.parentId || "";
    return typeof p === "string" ? p.trim() : "";
  }

  function resolveJobLineageRootId(job) {
    if (!job || typeof job !== "object") return "";
    const r = job.lineage_root_id || job.lineageRootId || "";
    return typeof r === "string" ? r.trim() : "";
  }

  function clusterStatePriority(st) {
    switch (st) {
      case "needs_you":
        return 0;
      case "running":
        return 1;
      case "queued":
        return 2;
      case "paused":
        return 3;
      case "contact_lost":
        return 4;
      case "waiting":
        return 5;
      case "scheduled":
        return 6;
      case "failed":
      case "delivery_blocked":
        return 7;
      case "ready":
        return 8;
      default:
        return 9;
    }
  }

  function formatClusterStatusSummary(counts, total) {
    const live = (counts.running || 0) + (counts.queued || 0);
    if (counts.needs_you > 0 && live > 0) {
      return counts.needs_you + " needs you · " + live + " live";
    }
    if (counts.needs_you > 0) return counts.needs_you + " needs you";
    if (live > 0) return live + " running";
    if (counts.paused > 0 || counts.contact_lost > 0) {
      return counts.paused + counts.contact_lost + " paused";
    }
    if (counts.waiting > 0) return counts.waiting + " waiting";
    if (counts.scheduled > 0) return counts.scheduled + " scheduled";
    if (counts.failed > 0) return counts.failed + " failed";
    if (counts.ready > 0) return counts.ready + " ready";
    if (counts.cancelled > 0) return counts.cancelled + " cancelled";
    return total + " items";
  }

  function summarizeClusterMembers(id, title, members, opts) {
    const options = opts || {};
    const counts = {
      total: members.length,
      needs_you: 0,
      running: 0,
      queued: 0,
      paused: 0,
      contact_lost: 0,
      waiting: 0,
      scheduled: 0,
      ready: 0,
      failed: 0,
      cancelled: 0,
    };
    let bestState = "ready";
    let bestPrio = 99;
    let maxTs = 0;
    let maxRev = 0;
    const spaceCounts = new Map();
    const searchParts = [title];

    for (let i = 0; i < members.length; i++) {
      const m = members[i];
      const job = m.job || m;
      const cancelled = isJobCancelled(job);
      const st = cancelled ? "cancelled" : job.state || job.own_state || "ready";
      if (st === "needs_you") counts.needs_you++;
      else if (st === "running") counts.running++;
      else if (st === "queued") counts.queued++;
      else if (st === "paused") counts.paused++;
      else if (st === "contact_lost") counts.contact_lost++;
      else if (st === "waiting") counts.waiting++;
      else if (st === "scheduled") counts.scheduled++;
      else if (st === "failed" || st === "delivery_blocked") counts.failed++;
      else if (st === "cancelled") counts.cancelled++;
      else counts.ready++;

      const prio = clusterStatePriority(st);
      if (prio < bestPrio) {
        bestPrio = prio;
        bestState = st;
      }
      const ts = jobTimestampMs(job);
      if (ts > maxTs) maxTs = ts;
      const rev = Number(job.rev || job.numeric_id || 0) || 0;
      if (rev > maxRev) maxRev = rev;

      const sp = resolveJobSpaceSlug(job);
      spaceCounts.set(sp, (spaceCounts.get(sp) || 0) + 1);
      if (m.memberTitle) searchParts.push(m.memberTitle);
      if (job.title) searchParts.push(job.title);
      if (job.outcome) searchParts.push(job.outcome);
      if (job.blocker) searchParts.push(job.blocker);
      if (job.progress) searchParts.push(job.progress);
      searchParts.push(sp);
    }

    let primarySpace = options.spaceSlug || "assistant";
    if (!options.spaceSlug) {
      let bestSpCount = -1;
      for (const [sp, cnt] of spaceCounts.entries()) {
        if (cnt > bestSpCount) {
          bestSpCount = cnt;
          primarySpace = sp;
        }
      }
    }

    return {
      kind: "cluster",
      id: id,
      key: "cluster:" + id,
      title: truncateHumanTitle(stripRawIdsAndNoise(title) || "Initiative", 54),
      spaceSlug: primarySpace,
      hasLineage: Boolean(options.hasLineage),
      rootId: options.rootId || "",
      members: members,
      jobs: members.map(function (m) {
        return m.job;
      }),
      counts: counts,
      state: bestState,
      statusSummary: formatClusterStatusSummary(counts, members.length),
      updatedAtMs: maxTs,
      maxRev: maxRev,
      searchText: searchParts.join(" ").toLowerCase(),
    };
  }

  function buildSidebarClusters(jobs, opts) {
    const options = opts || {};
    const scopeBySpace = Boolean(options.scopeBySpace);
    const list = Array.isArray(jobs) ? jobs : [];
    if (list.length === 0) return [];

    // Build lookup for lineage resolution (supports both parent_id/parentId and lineage_root_id/lineageRootId)
    const byId = new Map();
    for (let i = 0; i < list.length; i++) {
      const j = list[i];
      if (j && j.id) byId.set(j.id, j);
    }

    const rootCache = new Map();
    const depthCache = new Map();
    const resolveRoot = function (job) {
      if (!job || !job.id) return { rootId: "", depth: 0 };
      if (rootCache.has(job.id)) {
        return { rootId: rootCache.get(job.id), depth: depthCache.get(job.id) || 0 };
      }
      const visited = new Set([job.id]);
      let cur = job;
      let depth = 0;
      let rootId = job.id;
      while (depth < 16) {
        const pid = resolveJobParentId(cur);
        if (pid && !visited.has(pid)) {
          visited.add(pid);
          if (byId.has(pid)) {
            cur = byId.get(pid);
            depth++;
            rootId = cur.id;
            continue;
          }
          // Parent not present in current slice, still group siblings under parent/lineage root
          const explicitRoot = resolveJobLineageRootId(cur);
          rootId = explicitRoot || pid;
          depth++;
          break;
        }
        const explicitRoot = resolveJobLineageRootId(cur);
        if (explicitRoot && explicitRoot !== cur.id) {
          rootId = explicitRoot;
          if (depth === 0) depth = 1;
        }
        break;
      }
      rootCache.set(job.id, rootId);
      depthCache.set(job.id, depth);
      return { rootId: rootId, depth: depth };
    };

    const lineageGroups = new Map();
    for (let i = 0; i < list.length; i++) {
      const j = list[i];
      if (!j || !j.id) continue;
      const res = resolveRoot(j);
      const groupKey = res.rootId || j.id;
      if (!lineageGroups.has(groupKey)) lineageGroups.set(groupKey, []);
      lineageGroups.get(groupKey).push({ job: j, depth: res.depth });
    }

    const entries = [];
    const singletons = [];

    for (const [rootId, items] of lineageGroups.entries()) {
      if (items.length >= 2) {
        // Lineage cluster! Order root first, then children by priority & recency.
        const sorted = items.slice().sort(function (a, b) {
          if (a.depth !== b.depth) return a.depth - b.depth;
          const pa = clusterStatePriority(a.job.state || a.job.own_state);
          const pb = clusterStatePriority(b.job.state || b.job.own_state);
          if (pa !== pb) return pa - pb;
          return compareJobsNewestFirst(a.job, b.job);
        });
        const rootEntry =
          sorted.find(function (x) {
            return x.job.id === rootId;
          }) || sorted[0];
        const rootInfo = extractSwarmClusterInfo(rootEntry.job);
        const clusterTitle =
          rootInfo.clusterTitle || humanizeDelegationTitle(rootEntry.job, { maxLen: 54 });
        const members = sorted.map(function (x) {
          return {
            job: x.job,
            depth: Math.min(x.depth, 2),
            memberTitle: humanizeDelegationTitle(x.job, {
              preferMember: x.job.id !== rootId,
              maxLen: 64,
            }),
          };
        });
        entries.push(
          summarizeClusterMembers("lineage:" + rootId, clusterTitle, members, {
            hasLineage: true,
            rootId: rootId,
          })
        );
      } else {
        singletons.push(items[0].job);
      }
    }

    // Stage 2: Swarm & Topic Prefix Clustering for remaining singletons
    const swarmBuckets = new Map();
    const topicBuckets = new Map();
    const unclustered = [];

    for (let i = 0; i < singletons.length; i++) {
      const j = singletons[i];
      const info = extractSwarmClusterInfo(j);
      const sp = resolveJobSpaceSlug(j);
      const scope = scopeBySpace ? sp + "::" : "";
      if (info.clusterKey) {
        const key = scope + info.clusterKey;
        if (!swarmBuckets.has(key))
          swarmBuckets.set(key, {
            title: info.clusterTitle,
            spaceSlug: scopeBySpace ? sp : "",
            items: [],
          });
        swarmBuckets.get(key).items.push({ job: j, info: info });
      } else if (info.topicKey) {
        const key = scope + info.topicKey;
        if (!topicBuckets.has(key))
          topicBuckets.set(key, {
            title: info.topicTitle,
            spaceSlug: scopeBySpace ? sp : "",
            items: [],
          });
        topicBuckets.get(key).items.push({ job: j, info: info });
      } else {
        unclustered.push({ job: j, info: info });
      }
    }

    const emitBucketMap = function (bucketMap) {
      for (const [key, bucket] of bucketMap.entries()) {
        if (bucket.items.length >= 2) {
          const sorted = bucket.items.slice().sort(function (a, b) {
            const pa = clusterStatePriority(a.job.state || a.job.own_state);
            const pb = clusterStatePriority(b.job.state || b.job.own_state);
            if (pa !== pb) return pa - pb;
            return compareJobsNewestFirst(a.job, b.job);
          });
          const members = sorted.map(function (x) {
            return {
              job: x.job,
              depth: 0,
              memberTitle: truncateHumanTitle(
                stripRawIdsAndNoise(x.info.memberTitle) ||
                  humanizeDelegationTitle(x.job, { preferMember: true }),
                64
              ),
            };
          });
          entries.push(
            summarizeClusterMembers(key, bucket.title, members, {
              hasLineage: false,
              spaceSlug: bucket.spaceSlug,
            })
          );
        } else {
          unclustered.push(bucket.items[0]);
        }
      }
    };

    emitBucketMap(swarmBuckets);
    emitBucketMap(topicBuckets);

    for (let i = 0; i < unclustered.length; i++) {
      const u = unclustered[i];
      const j = u.job;
      const title = humanizeDelegationTitle(j, { maxLen: 60 });
      const sp = resolveJobSpaceSlug(j);
      const st = isJobCancelled(j) ? "cancelled" : j.state || j.own_state || "ready";
      entries.push({
        kind: "job",
        id: j.id,
        key: "job:" + j.id,
        title: title,
        job: j,
        jobs: [j],
        state: st,
        spaceSlug: sp,
        updatedAtMs: jobTimestampMs(j),
        maxRev: Number(j.rev || j.numeric_id || 0) || 0,
        searchText: [
          title,
          j.title || "",
          sp,
          j.outcome || "",
          j.blocker || "",
          j.progress || "",
          j.goal || "",
        ]
          .join(" ")
          .toLowerCase(),
      });
    }

    entries.sort(function (a, b) {
      const aAct =
        a.state === "needs_you" ||
        a.state === "running" ||
        a.state === "queued" ||
        a.state === "waiting" ||
        a.state === "paused" ||
        a.state === "contact_lost"
          ? 0
          : 1;
      const bAct =
        b.state === "needs_you" ||
        b.state === "running" ||
        b.state === "queued" ||
        b.state === "waiting" ||
        b.state === "paused" ||
        b.state === "contact_lost"
          ? 0
          : 1;
      if (aAct !== bAct) return aAct - bAct;
      const pa = clusterStatePriority(a.state);
      const pb = clusterStatePriority(b.state);
      if (pa !== pb && aAct === 0) return pa - pb;
      if (a.updatedAtMs !== b.updatedAtMs) return b.updatedAtMs - a.updatedAtMs;
      return b.maxRev - a.maxRev;
    });

    return entries;
  }

  function isRailEntryPinned(entry, pinnedSet) {
    if (!pinnedSet || pinnedSet.size === 0 || !entry) return false;
    if (pinnedSet.has(entry.key) || pinnedSet.has(entry.id)) return true;
    if (entry.kind === "job" && pinnedSet.has("job:" + entry.id)) return true;
    return false;
  }

  function isJobArchived(job, archivedSet) {
    if (!archivedSet || archivedSet.size === 0 || !job) return false;
    return archivedSet.has(job.id) || archivedSet.has("job:" + job.id);
  }

  function isRailEntryArchived(entry, archivedSet) {
    if (!archivedSet || archivedSet.size === 0 || !entry) return false;
    if (archivedSet.has(entry.key) || archivedSet.has(entry.id)) return true;
    if (entry.kind === "cluster" && Array.isArray(entry.jobs) && entry.jobs.length > 0) {
      return entry.jobs.every(function (j) {
        return isJobArchived(j, archivedSet);
      });
    }
    return entry.job ? isJobArchived(entry.job, archivedSet) : false;
  }

  function matchesSidebarQuery(text, spaceSlug, parsedQuery) {
    if (!parsedQuery) return true;
    if (parsedQuery.spaceTokens.length > 0) {
      const sl = String(spaceSlug || "").toLowerCase();
      const hitSpace = parsedQuery.spaceTokens.some(function (st) {
        return sl === st || sl.includes(st);
      });
      if (!hitSpace) return false;
    }
    for (let i = 0; i < parsedQuery.textTerms.length; i++) {
      if (!text.includes(parsedQuery.textTerms[i])) return false;
    }
    return true;
  }

  function buildSidebarModel(work, opts) {
    const options = opts || {};
    const w = work || normalizeWork(null);
    const filter = options.filter || "all";
    const spaceFilter = String(options.spaceFilter || "")
      .trim()
      .toLowerCase();
    const rawQuery = String(options.query || "").trim();
    const parsedQuery = parseWorkDashboardQuery(rawQuery);
    const hasQuery = parsedQuery.spaceTokens.length > 0 || parsedQuery.textTerms.length > 0;
    const pinnedSet =
      options.pinnedSet instanceof Set ? options.pinnedSet : new Set(options.pinnedIds || []);
    const archivedSet =
      options.archivedSet instanceof Set ? options.archivedSet : new Set(options.archivedIds || []);
    const nowMs = typeof options.nowMs === "number" ? options.nowMs : Date.now();
    const catalog = normalizeSpaces(options.spaces || w.spaces || []);
    const labelBySlug = new Map();
    for (let i = 0; i < catalog.length; i++) labelBySlug.set(catalog[i].slug, catalog[i].label);

    const allJobs = Array.isArray(w.jobs) ? w.jobs : [];
    const activeJobsUnarchived = [];
    const archivedJobs = [];

    // Pre-cluster all jobs briefly if any cluster keys are archived so archiving a cluster hides all its jobs
    const hasClusterArchives = Array.from(archivedSet).some(function (k) {
      return String(k).startsWith("cluster:");
    });
    const clusterArchivedJobIds = new Set();
    if (hasClusterArchives && allJobs.length > 0) {
      const probeClusters = buildSidebarClusters(allJobs, { scopeBySpace: false });
      for (let i = 0; i < probeClusters.length; i++) {
        const c = probeClusters[i];
        if (c.kind === "cluster" && (archivedSet.has(c.key) || archivedSet.has(c.id))) {
          for (let k = 0; k < c.jobs.length; k++) clusterArchivedJobIds.add(c.jobs[k].id);
        }
      }
    }

    for (let i = 0; i < allJobs.length; i++) {
      const j = allJobs[i];
      if (!j || !j.id) continue;
      if (isJobArchived(j, archivedSet) || clusterArchivedJobIds.has(j.id)) {
        archivedJobs.push(j);
      } else {
        activeJobsUnarchived.push(j);
      }
    }

    // Compute ambient truth counts across ALL unarchived jobs (never affected by collapse/filter)
    let ambientWorking = 0;
    let ambientNeeds = 0;
    let ambientFailed = 0;
    for (let i = 0; i < activeJobsUnarchived.length; i++) {
      const j = activeJobsUnarchived[i];
      const st = j.state || j.own_state || "";
      if (st === "needs_you") ambientNeeds++;
      else if (st === "running" || st === "queued" || st === "paused" || st === "contact_lost")
        ambientWorking++;
      else if ((st === "failed" || st === "delivery_blocked") && !isJobCancelled(j))
        ambientFailed++;
    }

    let ambientLabel = "All quiet";
    const ambientParts = [];
    if (ambientWorking > 0) ambientParts.push(ambientWorking + " working");
    if (ambientNeeds > 0)
      ambientParts.push(ambientNeeds + (ambientNeeds === 1 ? " needs you" : " need you"));
    if (ambientWorking === 0 && ambientNeeds === 0 && ambientFailed > 0)
      ambientParts.push(ambientFailed + " failed");
    if (ambientParts.length > 0) ambientLabel = ambientParts.join(" · ");

    // Build workspace space catalog across all unarchived jobs
    const distinctSpaces = new Map();
    for (let i = 0; i < catalog.length; i++) {
      distinctSpaces.set(catalog[i].slug, {
        slug: catalog[i].slug,
        label: catalog[i].label,
        activeCount: 0,
        totalCount: 0,
      });
    }
    for (let i = 0; i < activeJobsUnarchived.length; i++) {
      const j = activeJobsUnarchived[i];
      const sl = resolveJobSpaceSlug(j);
      if (!distinctSpaces.has(sl)) {
        distinctSpaces.set(sl, {
          slug: sl,
          label: labelBySlug.get(sl) || (sl === "assistant" ? "Assistant" : sl),
          activeCount: 0,
          totalCount: 0,
        });
      }
      const spInfo = distinctSpaces.get(sl);
      spInfo.totalCount++;
      const st = j.state || j.own_state || "";
      if (st === "running" || st === "queued" || st === "needs_you" || st === "waiting")
        spInfo.activeCount++;
    }
    const spaceList = Array.from(distinctSpaces.values()).sort(function (a, b) {
      if (a.activeCount > 0 !== b.activeCount > 0) return a.activeCount > 0 ? -1 : 1;
      if (a.slug === "assistant" && b.slug !== "assistant") return 1;
      if (b.slug === "assistant" && a.slug !== "assistant") return -1;
      return a.label.localeCompare(b.label);
    });

    // Apply workspace switcher scope
    const matchesSpaceScope = function (job) {
      if (!spaceFilter) return true;
      return resolveJobSpaceSlug(job).toLowerCase() === spaceFilter;
    };

    // Filter artifacts alongside search query
    const rawArtifacts = Array.isArray(options.artifacts) ? options.artifacts : [];
    const artifacts = hasQuery
      ? rawArtifacts.filter(function (art) {
          const hay = (
            art.title +
            " " +
            art.name +
            " " +
            art.path +
            " " +
            (art.preview || "") +
            " " +
            art.kind
          ).toLowerCase();
          return matchesSidebarQuery(hay, "", parsedQuery);
        })
      : rawArtifacts;

    // Archived view short-circuit
    if (filter === "archived") {
      const scopedArchived = archivedJobs.filter(matchesSpaceScope);
      let archivedEntries = buildSidebarClusters(scopedArchived, { scopeBySpace: false });
      if (hasQuery) {
        archivedEntries = archivedEntries.filter(function (e) {
          return matchesSidebarQuery(e.searchText, e.spaceSlug, parsedQuery);
        });
      }
      return {
        filter: filter,
        hasQuery: hasQuery,
        spaceFilter: spaceFilter,
        spacesCatalog: spaceList,
        canToggleSpaces: false,
        effectiveMode: "status",
        artifacts: hasQuery ? artifacts : [],
        needsYou: [],
        pinned: [],
        folders: [],
        active: [],
        waiting: [],
        scheduled: [],
        recent: [],
        archived: archivedEntries,
        ambient: {
          workingCount: ambientWorking,
          needsYouCount: ambientNeeds,
          failedCount: ambientFailed,
          archivedCount: archivedJobs.length,
          label: ambientLabel,
        },
      };
    }

    // Partition unarchived jobs by bucket (matching groupWorkBySpaces semantics)
    const scopedJobs = activeJobsUnarchived.filter(matchesSpaceScope);
    const needsYouJobs = [];
    const activeBucketJobs = [];
    const waitingBucketJobs = [];
    const scheduledBucketJobs = [];
    const recentBucketJobs = [];

    for (let i = 0; i < scopedJobs.length; i++) {
      const j = scopedJobs[i];
      const st = j.state || j.own_state || "queued";
      if (st === "needs_you") {
        needsYouJobs.push(j);
      } else if (st === "scheduled") {
        scheduledBucketJobs.push(j);
      } else if (st === "running" || st === "queued" || st === "paused" || st === "contact_lost") {
        activeBucketJobs.push(j);
      } else if (st === "waiting") {
        waitingBucketJobs.push(j);
      } else {
        recentBucketJobs.push(j);
      }
    }

    // Sort & enrich Needs You with 24h attention aging
    const needsYouEntries = needsYouJobs
      .map(function (j) {
        const ts = jobTimestampMs(j);
        const aged = ts > 0 && nowMs > ts && nowMs - ts > RAIL_AGING_MS;
        const title = humanizeDelegationTitle(j, { maxLen: 60 });
        const sp = resolveJobSpaceSlug(j);
        const blocker = stripRawIdsAndNoise(j.blocker || j.blocker_text || "");
        return {
          kind: "job",
          id: j.id,
          key: "job:" + j.id,
          title: title,
          subtitle:
            blocker && blocker.toLowerCase() !== title.toLowerCase()
              ? truncateHumanTitle(blocker, 68)
              : "",
          job: j,
          jobs: [j],
          state: "needs_you",
          spaceSlug: sp,
          aged: aged,
          updatedAtMs: ts,
          maxRev: Number(j.rev || j.numeric_id || 0) || 0,
          searchText: [title, j.title || "", sp, blocker, j.outcome || "", j.progress || ""]
            .join(" ")
            .toLowerCase(),
        };
      })
      .filter(function (e) {
        return !hasQuery || matchesSidebarQuery(e.searchText, e.spaceSlug, parsedQuery);
      })
      .sort(function (a, b) {
        if (a.aged !== b.aged) return a.aged ? 1 : -1;
        return compareJobsNewestFirst(a.job, b.job);
      });

    // Scheduled wakes
    const scheduledEntries = scheduledBucketJobs
      .slice()
      .sort(compareJobsNewestFirst)
      .map(function (j) {
        const title = humanizeDelegationTitle(j, { maxLen: 60 });
        const sp = resolveJobSpaceSlug(j);
        return {
          kind: "job",
          id: j.id,
          key: "job:" + j.id,
          title: title,
          job: j,
          jobs: [j],
          state: "scheduled",
          spaceSlug: sp,
          updatedAtMs: jobTimestampMs(j),
          maxRev: Number(j.rev || j.numeric_id || 0) || 0,
          searchText: [title, j.title || "", sp, j.progress || "", j.outcome || ""]
            .join(" ")
            .toLowerCase(),
        };
      })
      .filter(function (e) {
        return !hasQuery || matchesSidebarQuery(e.searchText, e.spaceSlug, parsedQuery);
      });

    // Determine Space vs Status mode (matching existing adaptive grouping law)
    const modePref =
      options.railGroupMode === "spaces" || options.railGroupMode === "status"
        ? options.railGroupMode
        : "auto";
    const spaceCount = distinctSpaces.size;
    const canToggleSpaces = spaceCount >= 2 && !spaceFilter && filter === "all";
    const effectiveMode =
      filter === "active" || filter === "needs_you" || filter === "pinned" || spaceFilter
        ? "status"
        : modePref === "auto"
          ? spaceCount >= 2
            ? "spaces"
            : "status"
          : modePref;

    // Build clustered entries
    const nonNeedsNonSched = activeBucketJobs.concat(waitingBucketJobs).concat(recentBucketJobs);
    const filterEntriesByQuery = function (entries) {
      if (!hasQuery) return entries;
      return entries.filter(function (e) {
        return matchesSidebarQuery(e.searchText, e.spaceSlug, parsedQuery);
      });
    };

    const folders = [];
    let activeEntries = [];
    let waitingEntries = [];
    let recentEntries = [];

    if (effectiveMode === "spaces") {
      const bySlug = new Map();
      for (let i = 0; i < nonNeedsNonSched.length; i++) {
        const j = nonNeedsNonSched[i];
        const sl = resolveJobSpaceSlug(j);
        if (!bySlug.has(sl)) bySlug.set(sl, []);
        bySlug.get(sl).push(j);
      }
      for (const [slug, sJobs] of bySlug.entries()) {
        const clustered = filterEntriesByQuery(buildSidebarClusters(sJobs, { scopeBySpace: true }));
        if (clustered.length === 0) continue;
        const activeCount = sJobs.filter(function (j) {
          const st = j.state || j.own_state || "";
          return (
            st === "running" ||
            st === "queued" ||
            st === "paused" ||
            st === "contact_lost" ||
            st === "waiting"
          );
        }).length;
        folders.push({
          slug: slug,
          label: labelBySlug.get(slug) || (slug === "assistant" ? "Assistant" : slug),
          activeCount: activeCount,
          totalCount: clustered.length,
          rawJobCount: sJobs.length,
          entries: clustered,
        });
      }
      folders.sort(function (a, b) {
        if (a.activeCount > 0 !== b.activeCount > 0) return a.activeCount > 0 ? -1 : 1;
        if (a.slug === "assistant" && b.slug !== "assistant") return 1;
        if (b.slug === "assistant" && a.slug !== "assistant") return -1;
        return a.label.localeCompare(b.label);
      });
    } else {
      activeEntries = filterEntriesByQuery(
        buildSidebarClusters(activeBucketJobs, { scopeBySpace: false })
      );
      waitingEntries = filterEntriesByQuery(
        buildSidebarClusters(waitingBucketJobs, { scopeBySpace: false })
      );
      recentEntries = filterEntriesByQuery(
        buildSidebarClusters(recentBucketJobs, { scopeBySpace: false })
      );
    }

    // Collect Pinned favorites (can be jobs OR clusters!)
    const pinnedEntries = [];
    const seenPinned = new Set();
    const collectPinnedFrom = function (list) {
      for (let i = 0; i < list.length; i++) {
        const e = list[i];
        if (!seenPinned.has(e.key) && isRailEntryPinned(e, pinnedSet)) {
          seenPinned.add(e.key);
          pinnedEntries.push(e);
        }
      }
    };
    collectPinnedFrom(needsYouEntries);
    if (effectiveMode === "spaces") {
      for (let i = 0; i < folders.length; i++) collectPinnedFrom(folders[i].entries);
    } else {
      collectPinnedFrom(activeEntries);
      collectPinnedFrom(waitingEntries);
      collectPinnedFrom(recentEntries);
    }
    collectPinnedFrom(scheduledEntries);

    // Apply quick filter pill narrowing
    if (filter === "needs_you") {
      return {
        filter: filter,
        hasQuery: hasQuery,
        spaceFilter: spaceFilter,
        spacesCatalog: spaceList,
        canToggleSpaces: false,
        effectiveMode: "status",
        artifacts: hasQuery ? artifacts : [],
        needsYou: needsYouEntries,
        pinned: [],
        folders: [],
        active: [],
        waiting: [],
        scheduled: [],
        recent: [],
        archived: [],
        ambient: {
          workingCount: ambientWorking,
          needsYouCount: ambientNeeds,
          failedCount: ambientFailed,
          archivedCount: archivedJobs.length,
          label: ambientLabel,
        },
      };
    }

    if (filter === "pinned") {
      return {
        filter: filter,
        hasQuery: hasQuery,
        spaceFilter: spaceFilter,
        spacesCatalog: spaceList,
        canToggleSpaces: false,
        effectiveMode: "status",
        artifacts: hasQuery ? artifacts : [],
        needsYou: [],
        pinned: pinnedEntries,
        folders: [],
        active: [],
        waiting: [],
        scheduled: [],
        recent: [],
        archived: [],
        ambient: {
          workingCount: ambientWorking,
          needsYouCount: ambientNeeds,
          failedCount: ambientFailed,
          archivedCount: archivedJobs.length,
          label: ambientLabel,
        },
      };
    }

    if (filter === "active") {
      return {
        filter: filter,
        hasQuery: hasQuery,
        spaceFilter: spaceFilter,
        spacesCatalog: spaceList,
        canToggleSpaces: false,
        effectiveMode: "status",
        artifacts: hasQuery ? artifacts : [],
        needsYou: needsYouEntries,
        pinned: [],
        folders: [],
        active: activeEntries,
        waiting: waitingEntries,
        scheduled: scheduledEntries,
        recent: [],
        archived: [],
        ambient: {
          workingCount: ambientWorking,
          needsYouCount: ambientNeeds,
          failedCount: ambientFailed,
          archivedCount: archivedJobs.length,
          label: ambientLabel,
        },
      };
    }

    return {
      filter: filter,
      hasQuery: hasQuery,
      spaceFilter: spaceFilter,
      spacesCatalog: spaceList,
      canToggleSpaces: canToggleSpaces,
      effectiveMode: effectiveMode,
      artifacts: artifacts,
      needsYou: needsYouEntries,
      pinned: pinnedEntries,
      folders: folders,
      active: activeEntries,
      waiting: waitingEntries,
      scheduled: scheduledEntries,
      recent: recentEntries,
      archived: [],
      ambient: {
        workingCount: ambientWorking,
        needsYouCount: ambientNeeds,
        failedCount: ambientFailed,
        archivedCount: archivedJobs.length,
        label: ambientLabel,
      },
    };
  }

  function parseWorkDashboardQuery(rawQuery) {
    const tokens = String(rawQuery || "")
      .trim()
      .split(/\s+/)
      .filter(Boolean);
    const spaceTokens = [];
    const textTerms = [];
    for (const tok of tokens) {
      const m = tok.match(/^(?:space|area):(.+)$/i);
      if (m && m[1]) {
        spaceTokens.push(m[1].trim().toLowerCase());
      } else {
        textTerms.push(tok.toLowerCase());
      }
    }
    return {
      spaceTokens: spaceTokens,
      textTerms: textTerms,
    };
  }

  function filterWorkDashboardJobs(work, opts) {
    const options = opts || {};
    const tab = options.tab === "recent" ? "recent" : "now";
    const selectedSpace =
      typeof options.spaceSlug === "string" ? options.spaceSlug.trim().toLowerCase() : "";
    const parsed = parseWorkDashboardQuery(options.query || "");
    const w = work || normalizeWork(null);

    const matches = function (job) {
      const slug = resolveJobSpaceSlug(job).toLowerCase();
      if (selectedSpace && slug !== selectedSpace) return false;
      if (parsed.spaceTokens.length > 0) {
        const hitSpace = parsed.spaceTokens.some(function (st) {
          return slug === st || slug.includes(st);
        });
        if (!hitSpace) return false;
      }
      if (parsed.textTerms.length > 0) {
        const hay = [
          job.title || "",
          job.id || "",
          job.handle || "",
          slug,
          job.progress || "",
          job.blocker || "",
          job.blocker_text || "",
          job.outcome || "",
          stateLabel(job.state, job),
        ]
          .join(" ")
          .toLowerCase();
        for (const term of parsed.textTerms) {
          if (!hay.includes(term)) return false;
        }
      }
      return true;
    };

    const lanes = [];
    if (tab === "now") {
      const needs = (w.needs_you || []).filter(matches);
      const running = (w.active || []).filter(matches);
      const scheduled = (w.waiting || []).filter(matches);
      if (needs.length)
        lanes.push({ id: "needs_you", label: "Needs you", isNeeds: true, jobs: needs });
      if (running.length)
        lanes.push({ id: "active", label: "Running & Active", isNeeds: false, jobs: running });
      if (scheduled.length)
        lanes.push({
          id: "waiting",
          label: "Scheduled & Waiting",
          isNeeds: false,
          jobs: scheduled,
        });
    } else {
      const recent = (w.recent || []).filter(matches);
      const ready = [];
      const failed = [];
      const cancelled = [];
      const handled = [];
      for (const j of recent) {
        if (isJobCancelled(j)) cancelled.push(j);
        else if (j.state === "failed" || j.state === "delivery_blocked") failed.push(j);
        else if (j.state === "ready") ready.push(j);
        else handled.push(j);
      }
      if (ready.length) lanes.push({ id: "ready", label: "Ready", isNeeds: false, jobs: ready });
      if (failed.length)
        lanes.push({ id: "failed", label: "Failed", isNeeds: false, jobs: failed });
      if (cancelled.length)
        lanes.push({ id: "cancelled", label: "Cancelled", isNeeds: false, jobs: cancelled });
      if (handled.length)
        lanes.push({ id: "handled", label: "Handled", isNeeds: false, jobs: handled });
    }

    const flatJobs = [];
    for (const lane of lanes) {
      for (const j of lane.jobs) flatJobs.push(j);
    }
    return { tab: tab, lanes: lanes, jobs: flatJobs };
  }

  function isFoldableCompletedToolEntry(entry) {
    if (!entry || entry.role !== "tool") return false;
    const card = entry.tool_card && typeof entry.tool_card === "object" ? entry.tool_card : null;
    if (!card) return false;
    const st = normalizeToolState(card.state);
    return st === "success";
  }

  const TOOL_STEP_FOLD_THRESHOLD = 3;

  function buildStreamSegments(entries, opts) {
    const list = Array.isArray(entries) ? entries : [];
    const threshold =
      opts && typeof opts.threshold === "number" && opts.threshold >= 2
        ? opts.threshold
        : TOOL_STEP_FOLD_THRESHOLD;
    const segments = [];
    let i = 0;
    while (i < list.length) {
      if (isFoldableCompletedToolEntry(list[i])) {
        let j = i;
        while (j < list.length && isFoldableCompletedToolEntry(list[j])) {
          j++;
        }
        const runLen = j - i;
        if (runLen >= threshold) {
          const runEntries = list.slice(i, j);
          let totalMs = 0;
          for (let k = 0; k < runEntries.length; k++) {
            const c = runEntries[k].tool_card;
            if (c && typeof c.elapsed_ms === "number" && c.elapsed_ms > 0) {
              totalMs += c.elapsed_ms;
            }
          }
          const firstId = runEntries[0].id != null ? String(runEntries[0].id) : "idx_" + i;
          segments.push({
            kind: "tool_group",
            groupKey: "tg:" + firstId,
            entries: runEntries,
            count: runLen,
            totalDurationMs: totalMs,
            errorCount: 0,
          });
          i = j;
          continue;
        }
      }
      segments.push({
        kind: "entry",
        entry: list[i],
        index: i,
      });
      i++;
    }
    return segments;
  }

  function surfaceDisplayName(surface) {
    if (!surface || typeof surface !== "object") return "Surface";
    const lbl = typeof surface.label === "string" ? surface.label.trim() : "";
    const kind = typeof surface.kind === "string" ? surface.kind.trim().toLowerCase() : "";
    if (lbl) {
      if (lbl === "Mobile Web") return "Phone";
      return lbl;
    }
    if (kind === "tui") return "Mac TUI";
    if (kind === "web_mobile") return "Phone";
    if (kind === "web_desktop") return "Desktop Web";
    return kind || "Surface";
  }

  const SLASH_COMMANDS = [
    { name: "/help", args: "", description: "Show available commands" },
    { name: "/new", args: "", description: "Start a new model context in place" },
    { name: "/clear", args: "", description: "Clear transcript and reset context" },
    { name: "/model", args: "[provider/model]", description: "Show or switch the active model" },
    { name: "/models", args: "[filter]", description: "List models across configured providers" },
    { name: "/effort", args: "[level]", description: "Switch reasoning effort (none..max)" },
    { name: "/layout", args: "[mode]", description: "Switch layout (plain, calm, codeshape)" },
    { name: "/thinking", args: "[on|off]", description: "Toggle model thinking display" },
    { name: "/show-tools", args: "[true|false]", description: "Toggle nested codemode tool cards" },
    { name: "/tool-cards", args: "[mode]", description: "Switch tool cards (compact, codeshape)" },
    { name: "/delegate", args: "<goal>", description: "Start a background delegation" },
    { name: "/work", args: "", description: "Open the grouped Work Dashboard" },
    { name: "/spaces", args: "", description: "List registered Assistant spaces" },
    { name: "/space", args: "new|add|rm|list", description: "Manage Assistant spaces" },
    { name: "/recap", args: "[space|global]", description: "Summarize where you left off" },
    { name: "/wake", args: "<duration> <goal>", description: "Schedule or manage wakes" },
    { name: "/handoff", args: "<goal>", description: "Schedule a fresh-context handoff" },
    { name: "/open", args: "<#N|id>", description: "Inspect a delegation or wake" },
    { name: "/steer", args: "<#N|id> <note>", description: "Steer a delegation or wake" },
    { name: "/answer", args: "<#N|id> <reply>", description: "Answer a pending decision" },
    { name: "/done", args: "<#N|id>", description: "Mark a finished delegation handled" },
    { name: "/cancel", args: "<#N|id>", description: "Cancel a delegation or wake" },
    {
      name: "/btw",
      args: "<question>",
      description: "Ask a quick ephemeral side question (RAM only)",
    },
    { name: "/deepen", args: "<draft>", description: "Deepen a draft prompt in a read-only turn" },
    { name: "/recall", args: "[query]", description: "Search past session events" },
    {
      name: "/stats",
      args: "[session|project|global]",
      description: "Show historical usage stats",
    },
    { name: "/mcp", args: "[status|tools|refresh]", description: "Inspect lazy MCP servers" },
    { name: "/skills", args: "[query]", description: "List discovered SKILL.md skills" },
    { name: "/skill", args: "<name> [prompt]", description: "Invoke a SKILL.md skill" },
    { name: "/learn", args: "[prompt]", description: "Create or update a SKILL.md skill" },
    { name: "/status", args: "", description: "Show provider, model, and session counts" },
  ];

  function buildSkillSlashItem(skill) {
    const name = String(skill && skill.name ? skill.name : "").trim();
    const desc = String(skill && skill.description ? skill.description : "").trim();
    return {
      name: "/skill:" + name,
      args: "",
      description: desc || "Invoke installed SKILL.md skill",
      isSkill: true,
      skillName: name,
    };
  }

  function scoreSkillMatch(skill, query) {
    const name = String(skill && skill.name ? skill.name : "")
      .trim()
      .toLowerCase();
    if (!name) return -1;
    const full = "skill:" + name;
    const desc = String(skill && skill.description ? skill.description : "").toLowerCase();
    if (!query) return 0;
    if (name === query || full === query) return 0;
    if (name.startsWith(query) || full.startsWith(query)) return 1;
    if (name.includes(query) || full.includes(query)) return 2;
    if (desc.includes(query)) return 3;
    return -1;
  }

  function matchSlashCommands(text, cursor, installedSkills) {
    const raw = String(text || "");
    const pos = typeof cursor === "number" ? cursor : raw.length;
    if (raw.includes("\n")) return null;
    const trimmedStart = raw.replace(/^[ \t]+/, "");
    if (!trimmedStart.startsWith("/")) return null;
    const start = raw.length - trimmedStart.length;
    const skills = Array.isArray(installedSkills) ? installedSkills : [];

    // Mode A: "/skill <prefix>" or "/skill:<prefix>"
    const skillPrefixMatch = /^\/skill(?:[ \t]+|:)([^ \t]*)/.exec(trimmedStart);
    if (skillPrefixMatch) {
      const end = start + skillPrefixMatch[0].length;
      if (pos > start && pos <= end) {
        const beforeCursor = raw.slice(start, pos);
        const queryMatch = /^\/skill(?:[ \t]+|:)([^ \t]*)$/.exec(beforeCursor);
        if (queryMatch) {
          const skillQuery = (queryMatch[1] || "").toLowerCase();
          const scoredSkills = [];
          for (let i = 0; i < skills.length; i++) {
            const s = skills[i];
            const rank = scoreSkillMatch(s, skillQuery);
            if (rank >= 0) scoredSkills.push({ cmd: buildSkillSlashItem(s), rank: rank });
          }
          scoredSkills.sort(function (a, b) {
            if (a.rank !== b.rank) return a.rank - b.rank;
            return a.cmd.name.localeCompare(b.cmd.name);
          });
          return {
            start: start,
            end: end,
            query: skillQuery,
            items: scoredSkills.slice(0, 8).map(function (s) {
              return s.cmd;
            }),
          };
        }
      }
    }

    const wsIdx = trimmedStart.search(/[ \t]/);
    const end = wsIdx === -1 ? raw.length : start + wsIdx;
    if (pos <= start || pos > end) return null;
    const tokenBody = raw.slice(start + 1, end);
    if (tokenBody.includes("/")) return null;
    const query = raw.slice(start + 1, pos).toLowerCase();

    const scored = [];
    for (const cmd of SLASH_COMMANDS) {
      const bare = cmd.name.slice(1).toLowerCase();
      let rank = -1;
      if (!query) rank = 0;
      else if (bare === query) rank = 0;
      else if (bare.startsWith(query)) rank = 1;
      else if (bare.includes(query)) rank = 2;
      else if (cmd.description.toLowerCase().includes(query)) rank = 3;
      if (rank >= 0) scored.push({ cmd: cmd, rank: rank });
    }
    if (query) {
      for (let i = 0; i < skills.length; i++) {
        const s = skills[i];
        const rank = scoreSkillMatch(s, query);
        if (rank >= 0) scored.push({ cmd: buildSkillSlashItem(s), rank: rank });
      }
    }
    scored.sort(function (a, b) {
      if (a.rank !== b.rank) return a.rank - b.rank;
      return a.cmd.name.localeCompare(b.cmd.name);
    });
    return {
      start: start,
      end: end,
      query: query,
      items: scored.slice(0, 8).map(function (s) {
        return s.cmd;
      }),
    };
  }

  function prependTranscriptPage(store, page, opts) {
    if (!store || !page || typeof page !== "object") return { added: 0, discarded: false };
    const options = opts && typeof opts === "object" ? opts : null;
    if (options) {
      if (
        typeof options.expectedGeneration === "number" &&
        (store.transcriptGeneration || 0) !== options.expectedGeneration
      ) {
        return {
          added: 0,
          discarded: true,
          hasMore: store.transcriptHasMore,
          oldestCursor: store.transcriptOldestCursor,
        };
      }
      if (
        options.expectedCursor != null &&
        store.transcriptOldestCursor !== options.expectedCursor
      ) {
        return {
          added: 0,
          discarded: true,
          hasMore: store.transcriptHasMore,
          oldestCursor: store.transcriptOldestCursor,
        };
      }
    }
    const incoming = Array.isArray(page.entries) ? page.entries : [];
    const toPrepend = [];
    for (const raw of incoming) {
      if (!raw || typeof raw !== "object") continue;
      if (raw.id != null && store.entryById.has(raw.id)) continue;
      const entry = Object.assign({}, raw, {
        role: normalizeEntryRole(raw.role, raw.text, raw.attachments, raw),
      });
      toPrepend.push(entry);
      if (entry.id != null) store.entryById.set(entry.id, entry);
    }
    if (toPrepend.length > 0) {
      store.entries = toPrepend.concat(store.entries);
    }
    const hasMore = Boolean(page.has_more != null ? page.has_more : page.has_earlier);
    store.transcriptHasMore = hasMore;
    if (typeof page.oldest_cursor === "string" && page.oldest_cursor) {
      store.transcriptOldestCursor = page.oldest_cursor;
    } else if (page.oldest_entry_id != null) {
      store.transcriptOldestCursor = String(page.oldest_entry_id);
    } else if (!hasMore) {
      store.transcriptOldestCursor = null;
    }
    return {
      added: toPrepend.length,
      discarded: false,
      hasMore: store.transcriptHasMore,
      oldestCursor: store.transcriptOldestCursor,
    };
  }

  function normalizeWork(raw) {
    const empty = {
      counts: {
        outstanding: 0,
        scheduled: 0,
        needs_you: 0,
        ready: 0,
        running: 0,
        waiting: 0,
        queued: 0,
        paused: 0,
        contact_lost: 0,
        failed: 0,
      },
      spaces: [],
      jobs: [],
      needs_you: [],
      active: [],
      waiting: [],
      recent: [],
      wakes: [],
    };
    if (!raw || typeof raw !== "object") return empty;

    const src = raw.work && typeof raw.work === "object" ? raw.work : raw;
    const allJobsMap = new Map();

    const addJob = function (job) {
      if (!job || typeof job !== "object" || !job.id) return;
      const existing = allJobsMap.get(job.id);
      allJobsMap.set(job.id, existing ? Object.assign({}, existing, job) : Object.assign({}, job));
    };

    if (Array.isArray(src.jobs)) src.jobs.forEach(addJob);
    if (Array.isArray(src.needs_you)) src.needs_you.forEach(addJob);
    if (Array.isArray(src.active)) src.active.forEach(addJob);
    if (Array.isArray(src.waiting)) src.waiting.forEach(addJob);
    if (Array.isArray(src.recent)) src.recent.forEach(addJob);

    const wakes = Array.isArray(src.wakes) ? src.wakes.slice() : [];
    // A job summary is authoritative if the same wake also appears separately.
    for (const wake of wakes) {
      if (wake && wake.id && !allJobsMap.has(wake.id)) {
        addJob(
          Object.assign({ is_wake: true }, wake, {
            state: wake.state || wake.own_state || "scheduled",
          })
        );
      }
    }
    const jobs = Array.from(allJobsMap.values());

    const needs_you = [];
    const active = [];
    const waiting = [];
    const recent = [];

    for (const job of jobs) {
      const st = job.state || job.own_state || "queued";
      if (st === "needs_you") {
        needs_you.push(job);
      } else if (st === "running" || st === "queued" || st === "paused" || st === "contact_lost") {
        active.push(job);
      } else if (st === "waiting" || st === "scheduled") {
        waiting.push(job);
      } else {
        recent.push(job);
      }
    }

    needs_you.sort(compareJobsNewestFirst);
    active.sort(compareActiveJobs);
    waiting.sort(compareJobsNewestFirst);
    recent.sort(compareJobsNewestFirst);

    const counts = Object.assign({}, empty.counts, src.counts || {});
    if (!src.counts) {
      counts.needs_you = needs_you.length;
      counts.running = active.filter(function (j) {
        return j.state === "running";
      }).length;
      counts.queued = active.filter(function (j) {
        return j.state === "queued";
      }).length;
      counts.waiting = waiting.filter(function (j) {
        return j.state === "waiting";
      }).length;
      counts.scheduled = waiting.filter(function (j) {
        return j.state === "scheduled";
      }).length;
      counts.ready = recent.filter(function (j) {
        return j.state === "ready";
      }).length;
      counts.failed = recent.filter(function (j) {
        return j.state === "failed";
      }).length;
      counts.outstanding =
        needs_you.length + active.length + waiting.length + counts.ready + counts.failed;
    }

    const rawSpaces =
      (raw && (raw.spaces || raw.places)) || (src && (src.spaces || src.places)) || [];
    return {
      counts: counts,
      spaces: normalizeSpaces(rawSpaces),
      jobs: jobs,
      needs_you: needs_you,
      active: active,
      waiting: waiting,
      recent: recent,
      wakes: wakes,
    };
  }

  function normalizeDelegationDetail(raw) {
    if (!raw || typeof raw !== "object") return raw;
    const out = Object.assign({}, raw);
    if (out.guard && typeof out.guard === "object") {
      if (out.guard.rev != null) out.rev = out.guard.rev;
      if (out.guard.decision_seq != null) out.decision_seq = out.guard.decision_seq;
      if (out.guard.disposition_seq != null) out.disposition_seq = out.guard.disposition_seq;
      if (typeof out.guard.state === "string" && !out.state) out.state = out.guard.state;
    }
    if (out.question && typeof out.question === "object") {
      if (typeof out.question.prompt === "string" && out.question.prompt) {
        out.blocker = out.question.prompt;
        out.blocker_text = out.question.prompt;
      }
      if (Array.isArray(out.question.choices)) {
        out.question_choices = out.question.choices;
      }
    }
    if (typeof out.branch === "string" && out.branch && !out.branch_name) {
      out.branch_name = out.branch;
    }
    if (!out.cwd && typeof out.place === "string" && out.place) {
      out.cwd = out.place;
    }
    return out;
  }

  function extractDelegationRev(item) {
    if (!item || typeof item !== "object") return null;
    const raw = item.guard && item.guard.rev != null ? item.guard.rev : item.rev;
    if (raw == null || raw === "") return null;
    const num = Number(raw);
    return Number.isFinite(num) ? num : null;
  }

  function mergeWorkSummaryAndDetail(summary, detail) {
    if (!summary && !detail) return null;
    if (!detail) return Object.assign({}, summary);
    if (!summary) return Object.assign({}, detail);

    const summaryRev = extractDelegationRev(summary);
    const detailRev = extractDelegationRev(detail);
    const summaryState = summary.state || summary.own_state || "";
    const detailState = detail.state || detail.own_state || "";
    const summaryIsNewer = Boolean(
      (summaryRev != null && detailRev != null && summaryRev > detailRev) ||
        ((summaryRev == null || detailRev == null || summaryRev >= detailRev) &&
          summaryState &&
          summaryState !== detailState)
    );

    if (!summaryIsNewer) {
      return Object.assign({}, summary, detail);
    }

    const merged = Object.assign({}, detail, summary);
    if (summaryState) {
      merged.state = summaryState;
      merged.own_state = summary.own_state || summaryState;
    }
    const nextRev = summaryRev != null ? summaryRev : detailRev;
    if (nextRev != null) merged.rev = nextRev;

    const nextGuard = Object.assign(
      {},
      detail.guard && typeof detail.guard === "object" ? detail.guard : {}
    );
    if (nextRev != null) nextGuard.rev = nextRev;
    if (merged.state) nextGuard.state = merged.state;
    if (summary.decision_seq != null) {
      nextGuard.decision_seq = summary.decision_seq;
      merged.decision_seq = summary.decision_seq;
    } else if (summaryRev != null && detailRev != null && summaryRev > detailRev) {
      nextGuard.decision_seq = null;
      merged.decision_seq = null;
    }
    merged.guard = nextGuard;

    if (merged.state !== "needs_you") {
      merged.question = null;
      merged.question_choices = [];
      merged.blocker = summary.blocker || "";
      merged.blocker_text = summary.blocker_text || summary.blocker || "";
      if (merged.guard) merged.guard.decision_seq = null;
      merged.decision_seq = null;
    } else if (summaryRev != null && detailRev != null && summaryRev > detailRev) {
      if (Array.isArray(summary.question_choices)) {
        merged.question_choices = summary.question_choices.slice();
      } else if (summary.question && Array.isArray(summary.question.choices)) {
        merged.question_choices = summary.question.choices.slice();
      } else {
        merged.question_choices = [];
      }
      if (summary.question && typeof summary.question === "object") {
        merged.question = summary.question;
      } else {
        merged.question = null;
      }
      if (summary.blocker_text || summary.blocker) {
        merged.blocker = summary.blocker || summary.blocker_text;
        merged.blocker_text = summary.blocker_text || summary.blocker;
      }
    }

    return merged;
  }

  function toNumericCursor(val) {
    if (val == null || val === "") return null;
    const num = Number(val);
    return Number.isFinite(num) ? num : null;
  }

  function mergeDelegationEvents(existingEvents, incomingEvents, isOlderPage) {
    const prev = Array.isArray(existingEvents) ? existingEvents.filter(Boolean) : [];
    const next = Array.isArray(incomingEvents) ? incomingEvents.filter(Boolean) : [];
    if (prev.length === 0) return next.slice();
    if (next.length === 0) return prev.slice();

    const hasNumericIndex = function (arr) {
      return arr.some(function (ev) {
        return ev && typeof ev.event_index === "number" && Number.isFinite(ev.event_index);
      });
    };

    if (hasNumericIndex(prev) || hasNumericIndex(next)) {
      const byIndex = new Map();
      const unindexed = [];
      const addList = function (list) {
        for (let i = 0; i < list.length; i++) {
          const ev = list[i];
          if (ev && typeof ev.event_index === "number" && Number.isFinite(ev.event_index)) {
            byIndex.set(ev.event_index, ev);
          } else if (ev) {
            unindexed.push(ev);
          }
        }
      };
      if (isOlderPage) {
        addList(next);
        addList(prev);
      } else {
        addList(prev);
        addList(next);
      }
      const sorted = Array.from(byIndex.entries())
        .sort(function (a, b) {
          return a[0] - b[0];
        })
        .map(function (entry) {
          return entry[1];
        });
      return unindexed.length > 0 ? sorted.concat(unindexed) : sorted;
    }

    return isOlderPage ? next.concat(prev) : next.slice();
  }

  function mergeDelegationDetail(existing, incoming, opts) {
    const isOlderPage = Boolean(opts && opts.isOlderPage);
    if (!incoming || typeof incoming !== "object") return existing || null;
    const normalizedIncoming = normalizeDelegationDetail(incoming);
    if (!existing || typeof existing !== "object") {
      const firstEvents = Array.isArray(normalizedIncoming.events) ? normalizedIncoming.events : [];
      const out = Object.assign({}, normalizedIncoming);
      if (
        out.oldest_cursor == null &&
        firstEvents.length > 0 &&
        typeof firstEvents[0].event_index === "number"
      ) {
        out.oldest_cursor = firstEvents[0].event_index;
      }
      return out;
    }

    const existingRev = extractDelegationRev(existing);
    const incomingRev = extractDelegationRev(normalizedIncoming);
    const keepExistingMeta =
      isOlderPage && existingRev != null && incomingRev != null && existingRev > incomingRev;
    const base = keepExistingMeta
      ? Object.assign({}, normalizedIncoming, existing)
      : Object.assign({}, existing, normalizedIncoming);

    const existingEvents = Array.isArray(existing.events) ? existing.events : [];
    const incomingEvents = Array.isArray(normalizedIncoming.events)
      ? normalizedIncoming.events
      : [];
    const mergedEvents = mergeDelegationEvents(existingEvents, incomingEvents, isOlderPage);
    base.events = mergedEvents;

    const existingCursorNum = toNumericCursor(existing.oldest_cursor);
    const incomingCursorNum = toNumericCursor(normalizedIncoming.oldest_cursor);
    const existingFirstIdx =
      existingEvents.length > 0 && typeof existingEvents[0].event_index === "number"
        ? existingEvents[0].event_index
        : null;
    const incomingFirstIdx =
      incomingEvents.length > 0 && typeof incomingEvents[0].event_index === "number"
        ? incomingEvents[0].event_index
        : null;
    const existingFloor =
      existingCursorNum != null && existingFirstIdx != null
        ? Math.min(existingCursorNum, existingFirstIdx)
        : existingCursorNum != null
          ? existingCursorNum
          : existingFirstIdx;
    const incomingFloor =
      incomingCursorNum != null && incomingFirstIdx != null
        ? Math.min(incomingCursorNum, incomingFirstIdx)
        : incomingCursorNum != null
          ? incomingCursorNum
          : incomingFirstIdx;

    if (isOlderPage) {
      if (
        incomingCursorNum != null &&
        (existingFloor == null || incomingCursorNum <= existingFloor)
      ) {
        base.oldest_cursor = normalizedIncoming.oldest_cursor;
        base.has_more = Boolean(normalizedIncoming.has_more);
      } else if (incomingCursorNum == null && !normalizedIncoming.has_more) {
        base.has_more = false;
        base.oldest_cursor =
          mergedEvents.length > 0 && typeof mergedEvents[0].event_index === "number"
            ? mergedEvents[0].event_index
            : existing.oldest_cursor != null
              ? existing.oldest_cursor
              : null;
      } else {
        base.oldest_cursor = existing.oldest_cursor != null ? existing.oldest_cursor : null;
        base.has_more = Boolean(existing.has_more);
      }
    } else {
      if (existingFloor != null && (incomingFloor == null || existingFloor < incomingFloor)) {
        base.oldest_cursor =
          existing.oldest_cursor != null ? existing.oldest_cursor : existingFloor;
        base.has_more = Boolean(existing.has_more);
      } else if (
        existingFloor != null &&
        incomingFloor != null &&
        existingFloor === incomingFloor
      ) {
        base.oldest_cursor =
          existing.oldest_cursor != null ? existing.oldest_cursor : existingFloor;
        base.has_more = Boolean(existing.has_more && normalizedIncoming.has_more);
      } else {
        base.oldest_cursor =
          normalizedIncoming.oldest_cursor != null
            ? normalizedIncoming.oldest_cursor
            : incomingFloor;
        base.has_more = Boolean(normalizedIncoming.has_more);
      }
      if (existing._loadingEarlier) {
        base._loadingEarlier = true;
      }
    }

    return base;
  }

  /* =====================================================================
   * STATE STORE & PURE RECONCILIATION ENGINE
   * ===================================================================== */
  /* =====================================================================
   * STATE STORE & PURE RECONCILIATION ENGINE
   * ===================================================================== */
  function parseBtwCommand(text) {
    const raw = String(text || "").trim();
    if (!/^\/btw(?:\s|$)/i.test(raw)) return null;
    const question = raw.slice(4).trim();
    return { matched: true, question: question };
  }

  function normalizeSideChat(raw) {
    if (!raw || typeof raw !== "object") return null;
    const id =
      typeof raw.side_chat_id === "string"
        ? raw.side_chat_id
        : typeof raw.id === "string"
          ? raw.id
          : "";
    if (!id) return null;
    const rawEntries = Array.isArray(raw.entries) ? raw.entries : [];
    const entries = rawEntries
      .filter(function (e) {
        return e && typeof e === "object";
      })
      .map(function (e, idx) {
        return {
          seq: typeof e.seq === "number" ? e.seq : idx + 1,
          role: typeof e.role === "string" ? e.role : "assistant",
          text: typeof e.text === "string" ? e.text : "",
          ts_ms: typeof e.ts_ms === "number" ? e.ts_ms : 0,
          model: typeof e.model === "string" ? e.model : null,
        };
      });
    return {
      id: id,
      mode: raw.mode === "blank" ? "blank" : "fork",
      state: typeof raw.state === "string" ? raw.state : "active",
      busy: Boolean(raw.busy),
      escalated: Boolean(raw.escalated),
      readonly: raw.readonly !== false,
      model: typeof raw.model === "string" ? raw.model : "",
      provider: typeof raw.provider === "string" ? raw.provider : "",
      turn_count: typeof raw.turn_count === "number" ? raw.turn_count : 0,
      fork_prefix_len: typeof raw.fork_prefix_len === "number" ? raw.fork_prefix_len : 0,
      streaming_text: typeof raw.streaming_text === "string" ? raw.streaming_text : "",
      created_ms: typeof raw.created_ms === "number" ? raw.created_ms : 0,
      last_active_ms: typeof raw.last_active_ms === "number" ? raw.last_active_ms : 0,
      idle_expires_ms: typeof raw.idle_expires_ms === "number" ? raw.idle_expires_ms : 0,
      grace_expires_ms: typeof raw.grace_expires_ms === "number" ? raw.grace_expires_ms : null,
      promoted_at_ms: typeof raw.promoted_at_ms === "number" ? raw.promoted_at_ms : null,
      entries: entries,
    };
  }

  function upsertSideChatInStore(store, raw) {
    const normalized = normalizeSideChat(raw);
    if (!normalized) return null;
    if (normalized.state === "purged" || raw.erased === true) {
      store.sideChats.delete(normalized.id);
      store.sideChatDrafts.delete(normalized.id);
      if (store.activeSideChatId === normalized.id) {
        const nextLive = Array.from(store.sideChats.values()).find(function (c) {
          return c.state !== "grace";
        });
        store.activeSideChatId = nextLive ? nextLive.id : null;
      }
      if (store.sideChatUndoPending && store.sideChatUndoPending.id === normalized.id) {
        store.sideChatUndoPending = null;
      }
      return { purged: true, id: normalized.id };
    }
    const existing = store.sideChats.get(normalized.id);
    if (existing) {
      const mergedEntries = Array.isArray(raw.entries) ? normalized.entries : existing.entries;
      const mergedStream =
        "streaming_text" in raw
          ? normalized.streaming_text
          : normalized.busy
            ? existing.streaming_text
            : "";
      const updated = Object.assign({}, existing, normalized, {
        entries: mergedEntries,
        streaming_text: mergedStream,
      });
      store.sideChats.set(normalized.id, updated);
      if (updated.state === "grace") {
        store.sideChatUndoPending = {
          id: updated.id,
          expiresAtMs: updated.grace_expires_ms || Date.now() + 10000,
        };
      } else if (store.sideChatUndoPending && store.sideChatUndoPending.id === updated.id) {
        store.sideChatUndoPending = null;
      }
      return updated;
    }
    store.sideChats.set(normalized.id, normalized);
    if (normalized.state === "grace") {
      store.sideChatUndoPending = {
        id: normalized.id,
        expiresAtMs: normalized.grace_expires_ms || Date.now() + 10000,
      };
    }
    return normalized;
  }

  function getActiveSideChat(store) {
    if (!store || !store.sideChats) return null;
    if (store.activeSideChatId === "" && store.sideChatDrafts.has("")) return null;
    if (store.activeSideChatId && store.sideChats.has(store.activeSideChatId)) {
      const current = store.sideChats.get(store.activeSideChatId);
      if (current.state !== "grace") return current;
    }
    const candidates = Array.from(store.sideChats.values()).filter(function (c) {
      return c.state !== "grace" && c.state !== "purged";
    });
    if (candidates.length === 0) return null;
    const latest = candidates[candidates.length - 1];
    store.activeSideChatId = latest.id;
    return latest;
  }

  /* =====================================================================
   * EXPLICIT FRONTEND STATE MACHINES (ISM-17, ISM-18, ISM-23)
   * ===================================================================== */
  function deriveDraftSyncState(draft, hasDebounceTimer) {
    if (!draft) return "clean";
    if (draft.conflict) return "conflict";
    if (draft.inflight) return "inflight";
    if (hasDebounceTimer || draft.dirty) return "debouncing";
    return "clean";
  }

  function createOverlayStack(layers) {
    const ordered = Array.isArray(layers) ? layers.slice() : [];
    return {
      getOpenLayers: function () {
        const open = [];
        for (let i = 0; i < ordered.length; i++) {
          const layer = ordered[i];
          if (layer && typeof layer.isOpen === "function" && layer.isOpen()) {
            open.push(layer.id);
          }
        }
        return open;
      },
      handleEscape: function (e) {
        for (let i = 0; i < ordered.length; i++) {
          const layer = ordered[i];
          if (!layer) continue;
          const matches =
            typeof layer.escapeMatch === "function"
              ? layer.escapeMatch()
              : typeof layer.isOpen === "function" && layer.isOpen();
          if (!matches) continue;
          if (layer.preventDefault !== false && e && typeof e.preventDefault === "function") {
            e.preventDefault();
          }
          if (typeof layer.close === "function") layer.close("escape");
          return layer.id;
        }
        return null;
      },
      handleOutsideClick: function (target) {
        const closed = [];
        for (let i = 0; i < ordered.length; i++) {
          const layer = ordered[i];
          if (!layer || !layer.outsideClick) continue;
          if (typeof layer.isOpen === "function" && !layer.isOpen()) continue;
          if (typeof layer.contains === "function" && layer.contains(target)) continue;
          if (typeof layer.close === "function") layer.close("outside_click");
          closed.push(layer.id);
        }
        return closed;
      },
      closeForRouteChange: function () {
        const closed = [];
        for (let i = 0; i < ordered.length; i++) {
          const layer = ordered[i];
          if (!layer || !layer.closeOnRouteChange) continue;
          if (typeof layer.isOpen === "function" && !layer.isOpen()) continue;
          if (typeof layer.close === "function") layer.close("route_change");
          closed.push(layer.id);
        }
        return closed;
      },
      closeAll: function (reason) {
        const closed = [];
        for (let i = 0; i < ordered.length; i++) {
          const layer = ordered[i];
          if (!layer) continue;
          if (typeof layer.isOpen === "function" && !layer.isOpen()) continue;
          if (typeof layer.close === "function") layer.close(reason || "close_all");
          closed.push(layer.id);
        }
        return closed;
      },
    };
  }

  function createStore(clientId) {
    return {
      clientId: clientId || generateId("web"),
      seq: 0,
      daemon: null,
      model: "",
      effort: "",
      daemonLayoutMode: "codeshape",
      layoutOverride: null,
      layoutMode: "codeshape",
      toolReasoningMode: "compact",
      toolReasoningLines: null,
      connection: "disconnected",
      daemonRestarting: false,
      reconnectAttempt: 0,
      lastPongAt: 0,
      turn: {
        busy: false,
        phase: "idle",
        streaming_text: "",
        streaming_reasoning: "",
      },
      entries: [],
      entryById: new Map(),
      transcriptHasMore: false,
      transcriptOldestCursor: null,
      transcriptLoadingEarlier: false,
      transcriptGeneration: 0,
      unreadDividerEntryId: null,
      unreadDividerTsMs: 0,
      unreadNewCount: 0,
      pendingSubmissions: new Map(),
      failedSubmissions: [],
      spaces: [],
      surfaces: [],
      surfaceCount: 0,
      ghostResolutions: new Map(),
      railGroupMode: "auto",
      showInlineWorkSteps: false,
      awayChanges: [],
      railFilter: "all",
      railSearch: "",
      railSpaceFilter: "",
      pinnedRailKeys: new Set(),
      archivedRailKeys: new Set(),
      expandedClusters: new Set(),
      artifacts: [],
      artifactsCollapsed: false,
      prototypes: [],
      prototypesLoaded: false,
      prototypesCollapsed: false,
      collapsedSpaces: new Set(),
      expandedToolGroups: new Set(),
      availableModels: [],
      availableEfforts: ["none", "minimal", "low", "medium", "high", "max"],
      installedSkills: [],
      sideChats: new Map(),
      activeSideChatId: null,
      sideChatOpen: false,
      sideChatMode: "fork",
      sideChatDrafts: new Map(),
      pendingScratchStart: false,
      sideChatUndoPending: null,
      work: normalizeWork(null),
      draft: {
        syncState: "clean",
        text: "",
        cursor: 0,
        rev: 0,
        server_text: "",
        server_rev: 0,
        origin_client_id: "",
        origin_label: "",
        dirty: false,
        inflight: null,
        conflict: false,
        conflict_info: null,
      },
      deepen: {
        available: false,
        running: false,
        activity: "",
        tool_count: 0,
        can_undo: false,
        draft_rev: 0,
        origin_client_id: "",
      },
      activeThread: { type: "assistant", id: "assistant" },
      delegationDetails: new Map(),
      delegationLoading: new Set(),
      delegationErrors: new Map(),
      wdReplyDrafts: new Map(),
      approvalNotes: new Map(),
      reviewNotes: [],
      pendingAttachments: [],
      openDisclosures: new Set(),
    };
  }

  function normalizeLayoutOverride(raw) {
    if (raw == null) return null;
    const val = String(raw).trim().toLowerCase();
    if (!val || val === "follow" || val === "daemon" || val === "auto") return null;
    if (val === "plain" || val === "calm" || val === "codeshape") return val;
    return null;
  }

  function getEffectiveLayoutMode(store) {
    if (!store) return "codeshape";
    return store.layoutOverride || store.daemonLayoutMode || "codeshape";
  }

  function setLayoutOverride(store, choice) {
    if (!store) return "codeshape";
    store.layoutOverride = normalizeLayoutOverride(choice);
    store.layoutMode = getEffectiveLayoutMode(store);
    return store.layoutMode;
  }

  function setLocalDraft(store, text, cursor) {
    if (!store || !store.draft) return;
    const nextText = String(text == null ? "" : text);
    const nextCursor =
      typeof cursor === "number" && cursor >= 0
        ? Math.min(cursor, nextText.length)
        : nextText.length;
    store.draft.text = nextText;
    store.draft.cursor = nextCursor;
    store.draft.dirty = nextText !== store.draft.server_text || Boolean(store.draft.conflict);
    store.draft.syncState = deriveDraftSyncState(store.draft, false);
  }

  function markDraftSent(store, text, cursor) {
    if (!store || !store.draft) return null;
    const sentText = String(text == null ? store.draft.text : text);
    const sentCursor =
      typeof cursor === "number" && cursor >= 0
        ? Math.min(cursor, sentText.length)
        : Math.min(store.draft.cursor, sentText.length);
    store.draft.inflight = {
      text: sentText,
      cursor: sentCursor,
      base_rev: store.draft.rev,
      sentAt: Date.now(),
    };
    store.draft.syncState = deriveDraftSyncState(store.draft, false);
    return store.draft.inflight;
  }

  function approvalRevisionKey(job) {
    if (!job || typeof job !== "object") return ":";
    const effRev = job.guard && job.guard.rev != null ? job.guard.rev : job.rev;
    const effSeq =
      job.guard && job.guard.decision_seq != null ? job.guard.decision_seq : job.decision_seq;
    return String(effRev != null ? effRev : "") + ":" + String(effSeq != null ? effSeq : "");
  }

  function setApprovalNoteDraft(store, delegationId, revKey, text) {
    if (!store || !store.approvalNotes || !delegationId) return;
    const val = String(text == null ? "" : text);
    const key = String(revKey == null ? ":" : revKey);
    if (!val) {
      store.approvalNotes.delete(delegationId);
      return;
    }
    const existing = store.approvalNotes.get(delegationId);
    // Preserve original revision key while editing so a mid-typing revision bump keeps warning visible
    const trackedRevKey = existing && existing.text && existing.revKey ? existing.revKey : key;
    store.approvalNotes.set(delegationId, {
      text: val,
      revKey: trackedRevKey,
    });
  }

  function getApprovalNoteDraft(store, delegationId, currentRevKey) {
    if (!store || !store.approvalNotes || !delegationId) {
      return { text: "", revChanged: false, storedRevKey: "" };
    }
    const rec = store.approvalNotes.get(delegationId);
    if (!rec || !rec.text) {
      return { text: "", revChanged: false, storedRevKey: "" };
    }
    const curKey = String(currentRevKey == null ? ":" : currentRevKey);
    const revChanged = Boolean(rec.revKey && curKey && rec.revKey !== curKey);
    return {
      text: rec.text,
      revChanged: revChanged,
      storedRevKey: rec.revKey,
    };
  }

  function clearApprovalNoteDraft(store, delegationId) {
    if (!store || !store.approvalNotes || !delegationId) return;
    store.approvalNotes.delete(delegationId);
  }

  function isSystemHandoffPayloadText(rawText) {
    const trimmed = String(rawText || "").trim();
    if (!trimmed) return false;
    if (/^(?:[⋔↳]\s*)?Handoff(?: sent)?\s*·/i.test(trimmed)) return true;
    if (/^\[SCHEDULED WAKE\b/i.test(trimmed)) return true;
    if (/^Untrusted scheduled wake data\b/i.test(trimmed)) return true;
    if (/^<scheduler-data>/i.test(trimmed)) return true;
    if (/^A background worker (?:is ready|failed)\.\s+Consider its /i.test(trimmed)) return true;
    if (
      /^\{\s*"(?:kind|type)"\s*:\s*"(?:delegation_ready|delegation_failed|scheduled_wake|handoff)"/i.test(
        trimmed
      )
    ) {
      return true;
    }
    return false;
  }

  function formatSystemEventText(rawText) {
    const trimmed = String(rawText || "").trim();
    if (!trimmed) return "";

    // Summarize raw structured worker/wake handoff payloads if any arrive as text
    if (
      /^\[SCHEDULED WAKE\b/i.test(trimmed) ||
      /^Untrusted scheduled wake data\b/i.test(trimmed) ||
      /^<scheduler-data>/i.test(trimmed) ||
      /^A background worker (?:is ready|failed)\.\s+Consider its /i.test(trimmed) ||
      /^\{\s*"(?:kind|type)"\s*:\s*"(?:delegation_ready|delegation_failed|scheduled_wake|handoff)"/i.test(
        trimmed
      )
    ) {
      let parsed = null;
      const jsonStart = trimmed.indexOf("{");
      if (jsonStart >= 0) {
        const jsonEnd = trimmed.lastIndexOf("}");
        if (jsonEnd > jsonStart) {
          try {
            parsed = JSON.parse(trimmed.slice(jsonStart, jsonEnd + 1));
          } catch (_) {
            parsed = null;
          }
        }
      }
      if (parsed && typeof parsed === "object") {
        const kind = String(parsed.kind || parsed.type || "");
        const id =
          typeof parsed.id === "string"
            ? parsed.id
            : typeof parsed.delegation_id === "string"
              ? parsed.delegation_id
              : "";
        const title = typeof parsed.title === "string" ? parsed.title.trim() : "";
        let label = "Worker handoff";
        if (kind === "delegation_failed") label = "Worker failed";
        else if (kind === "delegation_ready") label = "Worker ready";
        else if (kind === "scheduled_wake") label = "Scheduled wake";
        const parts = [label];
        if (id && VALID_DELEGATION_ID_RE.test(id)) parts.push("[[delegation:" + id + "]]");
        if (title) parts.push(title);
        return parts.join(" · ");
      }
      if (/^A background worker failed\./i.test(trimmed)) return "Worker failed handoff";
      if (/^A background worker is ready\./i.test(trimmed)) return "Worker ready handoff";
      return "Scheduled wake";
    }

    // Strip redundant leading TUI prompt/handoff glyphs and rewrite TUI-only Ctrl+T hints for the Web PWA.
    // Bare dlg_N linkification is handled safely inside ordinary text nodes by parseInlineNodes().
    return trimmed
      .replace(/^[⋔↳]\s+/, "")
      .replace(/Press Ctrl\+T to quick-pick or reply:/gi, "Choose an option below or reply:")
      .replace(/,\s*or press Ctrl\+T to inspect\b/gi, ", or open Work to inspect")
      .replace(/Press Ctrl\+T to inspect\b/gi, "Open Work to inspect");
  }

  function normalizeEntryRole(role, text, attachments, entryMeta) {
    const meta = entryMeta && typeof entryMeta === "object" ? entryMeta : null;
    const eventKind = meta ? String(meta.event_kind || meta.kind || "").toLowerCase() : "";
    const origin = meta ? String(meta.origin || meta.source || "").toLowerCase() : "";

    if (eventKind === "delegation_queued") return "delegation_queued";
    if (
      eventKind === "handoff_sent" ||
      eventKind === "scheduled_wake" ||
      eventKind === "worker_handoff"
    ) {
      return "handoff_sent";
    }
    if (origin === "system" || origin === "scheduler" || origin === "daemon") {
      if (role === "delegation_queued") return "delegation_queued";
      if (role === "turn_summary") return "turn_summary";
      if (role === "notice") return "notice";
      return "handoff_sent";
    }

    switch (role) {
      case "user":
      case "user_prose": {
        const hasAttachments = Array.isArray(attachments) && attachments.length > 0;
        const isLegacyReplay = Boolean(
          meta && (meta.legacy === true || meta.legacy_replay === true)
        );
        const hasSubmissionId = Boolean(meta && meta.submission_id);
        if (
          isLegacyReplay &&
          !hasSubmissionId &&
          origin !== "user" &&
          !hasAttachments &&
          isSystemHandoffPayloadText(text)
        ) {
          return "handoff_sent";
        }
        return "user";
      }
      case "assistant":
      case "assistant_prose":
        return "assistant";
      case "reasoning":
      case "assistant_reasoning":
        return "reasoning";
      case "tool":
      case "tool_card":
        return "tool";
      case "turn_summary":
        return "turn_summary";
      case "handoff_sent":
        return "handoff_sent";
      case "delegation_queued":
        return "delegation_queued";
      default:
        return "notice";
    }
  }

  function applyServerEvent(store, msg, opts) {
    if (!msg || typeof msg !== "object") return { changed: [] };
    const options = opts || {};
    const changed = [];

    if (typeof msg.seq === "number" && msg.seq > store.seq) {
      store.seq = msg.seq;
    }

    const type = msg.type;

    if (!type && typeof msg.op === "string" && msg.op.startsWith("side_chat_")) {
      if (msg.ok === false) {
        if (msg.op === "side_chat_start") store.pendingScratchStart = false;
        changed.push("error", "side_chat");
        return {
          changed: changed,
          errorCode: msg.error || "side_chat_error",
          errorMessage: msg.message || msg.error || "Side chat operation failed.",
        };
      }
      if (msg.op === "side_chat_list" && Array.isArray(msg.side_chats)) {
        store.sideChats.clear();
        for (const rawSc of msg.side_chats) {
          upsertSideChatInStore(store, rawSc);
        }
        changed.push("side_chat");
        return { changed: changed, sideChatOp: msg.op };
      }
      if (msg.op === "side_chat_erase") {
        const erasedId = msg.side_chat_id || (msg.side_chat && msg.side_chat.side_chat_id) || "";
        if (erasedId) {
          upsertSideChatInStore(store, { side_chat_id: erasedId, state: "purged", erased: true });
        }
        changed.push("side_chat");
        return { changed: changed, sideChatOp: msg.op, erasedSideChatId: erasedId };
      }
      if (msg.side_chat) {
        const up = upsertSideChatInStore(store, msg.side_chat);
        if (msg.op === "side_chat_start" && up && !up.purged) {
          if (
            store.pendingScratchStart &&
            store.sideChatDrafts.has("") &&
            !store.sideChatDrafts.has(up.id)
          ) {
            store.sideChatDrafts.set(up.id, store.sideChatDrafts.get(""));
            store.sideChatDrafts.delete("");
          }
          store.pendingScratchStart = false;
          store.activeSideChatId = up.id;
        } else if (msg.op === "side_chat_undo_close" && up && !up.purged) {
          store.activeSideChatId = up.id;
          store.sideChatOpen = true;
          store.sideChatUndoPending = null;
        }
      }
      changed.push("side_chat");
      return {
        changed: changed,
        sideChatOp: msg.op,
        sideChatId: msg.side_chat_id || null,
        promotedFrame: typeof msg.framed_text === "string" ? msg.framed_text : null,
        submittedToMain: Boolean(msg.submitted_to_main),
      };
    }

    if (type === "side_chat_state") {
      const up = upsertSideChatInStore(store, msg);
      if (up && !up.purged && store.activeSideChatId === null && up.state !== "grace") {
        store.activeSideChatId = up.id;
      }
      changed.push("side_chat");
      return {
        changed: changed,
        sideChatId: msg.side_chat_id || null,
        sideChatState: msg.state || null,
      };
    }

    if (type === "side_chat_entry") {
      const scId = msg.side_chat_id;
      const entry = msg.entry;
      if (scId && entry && typeof entry === "object") {
        let chat = store.sideChats.get(scId);
        if (!chat) {
          chat = upsertSideChatInStore(store, { side_chat_id: scId, state: "active", entries: [] });
        }
        if (chat && !chat.purged) {
          const seq = typeof entry.seq === "number" ? entry.seq : chat.entries.length + 1;
          const exists = chat.entries.some(function (e) {
            return e.seq === seq;
          });
          if (!exists) {
            chat.entries.push({
              seq: seq,
              role: typeof entry.role === "string" ? entry.role : "assistant",
              text: typeof entry.text === "string" ? entry.text : "",
              ts_ms: typeof entry.ts_ms === "number" ? entry.ts_ms : Date.now(),
              model: typeof entry.model === "string" ? entry.model : null,
            });
          }
          if (entry.role === "assistant") {
            chat.streaming_text = "";
          }
        }
      }
      changed.push("side_chat");
      return { changed: changed, sideChatId: scId || null };
    }

    if (type === "side_chat_delta") {
      const scId = msg.side_chat_id;
      const delta = typeof msg.text === "string" ? msg.text : "";
      if (scId && delta) {
        const chat = store.sideChats.get(scId);
        if (chat) {
          chat.streaming_text = (chat.streaming_text || "") + delta;
          chat.busy = true;
        }
      }
      changed.push("side_chat", "side_chat_delta");
      return { changed: changed, sideChatId: scId || null };
    }

    if (type === "side_chat_notice") {
      const scId = msg.side_chat_id;
      const noteText = typeof msg.text === "string" ? msg.text : "";
      if (scId && noteText) {
        const chat = store.sideChats.get(scId);
        if (chat) {
          chat.entries.push({
            seq: chat.entries.length + 10000,
            role: "notice",
            text: noteText,
            ts_ms: Date.now(),
            model: null,
          });
        }
      }
      changed.push("side_chat");
      return { changed: changed, sideChatId: scId || null, sideChatNotice: noteText };
    }

    // Handle direct RPC response to draft_update (accepted/rejected optimistic concurrency ack)
    if (!type && msg.op === "draft_update") {
      const res = applyDraftAck(store, msg);
      if (res.applied) changed.push("draft");
      if (res.conflict) changed.push("draft_conflict");
      return {
        changed: changed,
        draftApplied: res.applied,
        draftAccepted: Boolean(msg.accepted),
        draftNeedsFlush: Boolean(res.needsFlush),
        draftConflict: res.conflict || null,
      };
    }

    if (type === "daemon_restarting") {
      store.daemonRestarting = true;
      if (store.draft.text && store.draft.text.length > 0) {
        store.draft.dirty = true;
      }
      changed.push("daemon_restarting");
      return { changed: changed, reason: msg.reason || "upgrade" };
    }

    if (type === "snapshot") {
      const prevDaemon = store.daemon;
      const nextDaemon = msg.daemon || null;
      const daemonChanged = Boolean(
        options.isReconnect &&
          prevDaemon &&
          nextDaemon &&
          ((prevDaemon.epoch && nextDaemon.epoch && prevDaemon.epoch !== nextDaemon.epoch) ||
            (prevDaemon.pid && nextDaemon.pid && prevDaemon.pid !== nextDaemon.pid))
      );
      store.daemon = nextDaemon;
      store.daemonRestarting = false;
      if (typeof msg.seq === "number") {
        store.seq = msg.seq;
      }
      if (daemonChanged) {
        store.draft.rev = 0;
        store.draft.server_rev = 0;
        store.draft.server_text = "";
        store.draft.conflict = false;
      }
      if (typeof msg.model === "string") store.model = msg.model;
      if (typeof msg.effort === "string") store.effort = msg.effort;
      if (typeof msg.layout_mode === "string") {
        store.daemonLayoutMode = normalizeLayoutMode(msg.layout_mode);
        store.layoutMode = getEffectiveLayoutMode(store);
      }
      if (typeof msg.tool_reasoning_mode === "string") {
        store.toolReasoningMode = normalizeToolReasoningMode(msg.tool_reasoning_mode);
      }
      if ("tool_reasoning_lines" in msg) {
        const parsedLines = Number(msg.tool_reasoning_lines);
        store.toolReasoningLines =
          msg.tool_reasoning_lines != null && Number.isFinite(parsedLines) && parsedLines > 0
            ? Math.floor(parsedLines)
            : null;
      } else if (typeof msg.tool_reasoning_mode === "string") {
        store.toolReasoningLines = null;
      }

      const t = msg.turn || {};
      store.turn.busy = Boolean(t.busy);
      store.turn.phase =
        typeof t.phase === "string" ? t.phase : store.turn.busy ? "working" : "idle";
      store.turn.streaming_text = typeof t.streaming_text === "string" ? t.streaming_text : "";
      store.turn.streaming_reasoning =
        typeof t.streaming_reasoning === "string" ? t.streaming_reasoning : "";

      const serverEntries = Array.isArray(msg.entries) ? msg.entries : [];
      // Only retain pages that overlap the same daemon's authoritative window.
      const overlap =
        options.isReconnect &&
        prevDaemon &&
        nextDaemon &&
        !daemonChanged &&
        (msg.has_more ?? msg.has_earlier) &&
        serverEntries[0]?.id != null
          ? store.entries.findIndex(function (entry) {
              return entry.id === serverEntries[0].id;
            })
          : -1;
      const older =
        overlap > 0
          ? store.entries.slice(0, overlap).filter(function (entry) {
              return !entry.pending;
            })
          : [];
      const seenSubmissionIds = new Set();
      store.entries = older.slice();
      store.entryById.clear();
      for (const entry of older) store.entryById.set(entry.id, entry);
      store.transcriptLoadingEarlier = false;
      store.transcriptGeneration = (store.transcriptGeneration || 0) + 1;

      for (const raw of serverEntries) {
        if (!raw || typeof raw !== "object") continue;
        const entry = Object.assign({}, raw, {
          role: normalizeEntryRole(raw.role, raw.text, raw.attachments, raw),
        });
        if (entry.submission_id) seenSubmissionIds.add(entry.submission_id);
        store.entries.push(entry);
        if (entry.id != null) store.entryById.set(entry.id, entry);
      }

      // Also drop any previously unknown/failed submissions that actually arrived in the authoritative snapshot
      if (seenSubmissionIds.size > 0 && store.failedSubmissions.length > 0) {
        store.failedSubmissions = store.failedSubmissions.filter(function (f) {
          return !seenSubmissionIds.has(f.submission_id);
        });
      }

      const lostAckSubmissions = [];
      for (const [sid, pending] of Array.from(store.pendingSubmissions.entries())) {
        if (seenSubmissionIds.has(sid)) {
          // Authoritative snapshot contains this submission_id -> treat as confirmed even if submit_ack was lost
          store.pendingSubmissions.delete(sid);
        } else if (options.isReconnect) {
          // Unmatched pending send after reconnect -> recoverable "delivery unknown" with idempotent retry ID
          store.pendingSubmissions.delete(sid);
          const alreadyListed = store.failedSubmissions.some(function (f) {
            return f.submission_id === sid;
          });
          if (!alreadyListed) {
            const unknownRec = {
              submission_id: sid,
              text: pending.text,
              attachments: Array.isArray(pending.attachments) ? pending.attachments.slice() : [],
              code: "delivery_unknown",
              status: "delivery_unknown",
              message: "Delivery unknown after reconnect — retry safely",
            };
            store.failedSubmissions.push(unknownRec);
            lostAckSubmissions.push(unknownRec);
          }
        } else {
          store.entries.push({
            id: pending.local_id,
            role: "user",
            text: pending.text,
            attachments:
              pending.attachments && pending.attachments.length ? pending.attachments : undefined,
            ts_ms: pending.ts_ms,
            submission_id: sid,
            pending: true,
          });
        }
      }

      const snapSpaces = normalizeSpaces(
        msg.spaces || msg.places || (msg.work && (msg.work.spaces || msg.work.places))
      );
      if (snapSpaces.length > 0 || Array.isArray(msg.spaces) || Array.isArray(msg.places)) {
        store.spaces = snapSpaces;
      }
      store.work = normalizeWork(Object.assign({}, msg.work || {}, { spaces: store.spaces }));

      if (!older.length) {
        store.transcriptHasMore = Boolean(msg.has_more != null ? msg.has_more : msg.has_earlier);
        store.transcriptOldestCursor =
          msg.oldest_cursor || (msg.oldest_entry_id != null ? String(msg.oldest_entry_id) : null);
      }

      if (Array.isArray(msg.surfaces)) {
        store.surfaces = msg.surfaces.slice();
        store.surfaceCount =
          typeof msg.surface_count === "number" ? msg.surface_count : store.surfaces.length;
        changed.push("presence");
      }

      let draftNeedsFlush = false;
      let draftConflict = null;
      if (msg.draft && typeof msg.draft === "object") {
        const res = applyDraftEvent(
          store,
          msg.draft,
          true,
          Boolean(options.isReconnect),
          daemonChanged
        );
        if (res.applied) changed.push("draft");
        if (res.needsFlush) draftNeedsFlush = true;
        if (res.conflict) {
          draftConflict = res.conflict;
          changed.push("draft_conflict");
        }
      } else if (options.isReconnect && store.draft.dirty) {
        draftNeedsFlush = true;
      }

      if (msg.deepen && typeof msg.deepen === "object") {
        applyDeepenEvent(store, msg.deepen);
      }

      if (Array.isArray(msg.side_chats)) {
        const seenIds = new Set();
        for (const rawSc of msg.side_chats) {
          const up = upsertSideChatInStore(store, rawSc);
          if (up && !up.purged && up.id) seenIds.add(up.id);
        }
        for (const existingId of Array.from(store.sideChats.keys())) {
          if (!seenIds.has(existingId)) store.sideChats.delete(existingId);
        }
        if (store.activeSideChatId && !store.sideChats.has(store.activeSideChatId)) {
          store.activeSideChatId = null;
        }
        changed.push("side_chat");
      }

      changed.push("snapshot", "entries", "turn", "work", "deepen", "meta", "layout_meta");
      return {
        changed: changed,
        daemonChanged: daemonChanged,
        draftNeedsFlush: draftNeedsFlush,
        draftConflict: draftConflict,
        lostAckSubmissions: lostAckSubmissions,
      };
    }

    if (type === "entry_append") {
      const raw = msg.entry && typeof msg.entry === "object" ? msg.entry : msg;
      const role = normalizeEntryRole(raw.role, raw.text, raw.attachments, raw);
      const entry = Object.assign({}, raw, { role: role });

      if (entry.id != null && store.entryById.has(entry.id)) {
        return { changed: [] };
      }

      // Reconcile pending submissions by submission_id regardless of visual role
      if (entry.submission_id && store.pendingSubmissions.has(entry.submission_id)) {
        const pending = store.pendingSubmissions.get(entry.submission_id);
        const idx = store.entries.findIndex(function (e) {
          return e.submission_id === entry.submission_id || e.id === pending.local_id;
        });
        if (idx >= 0) {
          store.entries[idx] = entry;
        } else {
          store.entries.push(entry);
        }
        if (entry.id != null) store.entryById.set(entry.id, entry);
        pending.entry_seen = true;
        pending.hub_entry_id = entry.id;
        if (pending.acked) store.pendingSubmissions.delete(entry.submission_id);
        changed.push("entries");
        return { changed: changed, reconciledSubmission: entry.submission_id, entry: entry };
      }

      // Clear any matching failed/delivery_unknown record if the entry actually landed
      if (entry.submission_id && store.failedSubmissions.length > 0) {
        const beforeLen = store.failedSubmissions.length;
        store.failedSubmissions = store.failedSubmissions.filter(function (f) {
          return f.submission_id !== entry.submission_id;
        });
        if (store.failedSubmissions.length !== beforeLen) {
          changed.push("entries");
        }
      }

      if (role === "assistant") {
        store.turn.streaming_text = "";
        changed.push("stream");
      } else if (role === "reasoning") {
        store.turn.streaming_reasoning = "";
        changed.push("stream");
      }

      store.entries.push(entry);
      if (entry.id != null) store.entryById.set(entry.id, entry);
      changed.push("entries", "entry_append");
      return { changed: changed, entry: entry };
    }

    if (type === "entry_update") {
      const raw = msg.entry && typeof msg.entry === "object" ? msg.entry : msg;
      if (raw.id == null) return { changed: [] };
      const existing = store.entryById.get(raw.id);
      const wasFoldable = isFoldableCompletedToolEntry(existing);
      const merged = Object.assign({}, existing || {}, raw);
      const updated = Object.assign({}, merged, {
        role: normalizeEntryRole(merged.role, merged.text, merged.attachments, merged),
      });
      const nowFoldable = isFoldableCompletedToolEntry(updated);
      if (existing) {
        const idx = store.entries.indexOf(existing);
        if (idx >= 0) store.entries[idx] = updated;
      } else {
        store.entries.push(updated);
      }
      store.entryById.set(raw.id, updated);
      changed.push("entry_update");
      return { changed: changed, entry: updated, foldableChanged: wasFoldable !== nowFoldable };
    }

    if (type === "entries_clear") {
      store.entries = [];
      store.entryById.clear();
      store.transcriptHasMore = false;
      store.transcriptOldestCursor = null;
      store.transcriptLoadingEarlier = false;
      store.transcriptGeneration = (store.transcriptGeneration || 0) + 1;
      store.turn.streaming_text = "";
      store.turn.streaming_reasoning = "";
      changed.push("entries", "entries_clear", "stream");
      return { changed: changed };
    }

    if (type === "stream_delta") {
      const channel = msg.channel || (typeof msg.reasoning === "string" ? "reasoning" : "text");
      const delta =
        typeof msg.delta === "string"
          ? msg.delta
          : typeof msg.text === "string"
            ? msg.text
            : typeof msg.reasoning === "string"
              ? msg.reasoning
              : "";
      const reset = Boolean(msg.reset);

      if (channel === "reasoning") {
        store.turn.streaming_reasoning = reset ? delta : store.turn.streaming_reasoning + delta;
      } else {
        store.turn.streaming_text = reset ? delta : store.turn.streaming_text + delta;
      }
      changed.push("stream");
      return { changed: changed, channel: channel };
    }

    if (type === "turn_state") {
      if (typeof msg.model === "string") {
        store.model = msg.model;
        changed.push("meta");
      }
      if (typeof msg.effort === "string") {
        store.effort = msg.effort;
        changed.push("meta");
      }
      let displayChanged = false;
      if (typeof msg.layout_mode === "string") {
        const nextDaemonLayout = normalizeLayoutMode(msg.layout_mode);
        const prevEffective = store.layoutMode;
        if (nextDaemonLayout !== store.daemonLayoutMode) {
          store.daemonLayoutMode = nextDaemonLayout;
          changed.push("layout_meta");
        }
        const nextEffective = getEffectiveLayoutMode(store);
        if (nextEffective !== prevEffective) {
          store.layoutMode = nextEffective;
          displayChanged = true;
        }
      }
      if (typeof msg.tool_reasoning_mode === "string") {
        const nextToolMode = normalizeToolReasoningMode(msg.tool_reasoning_mode);
        if (nextToolMode !== store.toolReasoningMode) {
          store.toolReasoningMode = nextToolMode;
          displayChanged = true;
        }
        const rawLines = msg.tool_reasoning_lines;
        const parsedLines = Number(rawLines);
        const nextLines =
          rawLines != null && Number.isFinite(parsedLines) && parsedLines > 0
            ? Math.floor(parsedLines)
            : null;
        if (nextLines !== store.toolReasoningLines) {
          store.toolReasoningLines = nextLines;
          displayChanged = true;
        }
      } else if ("tool_reasoning_lines" in msg) {
        const rawLines = msg.tool_reasoning_lines;
        const parsedLines = Number(rawLines);
        const nextLines =
          rawLines != null && Number.isFinite(parsedLines) && parsedLines > 0
            ? Math.floor(parsedLines)
            : null;
        if (nextLines !== store.toolReasoningLines) {
          store.toolReasoningLines = nextLines;
          displayChanged = true;
        }
      }
      if (displayChanged) changed.push("display");
      const prevBusy = store.turn.busy;
      const prevPhase = store.turn.phase;
      store.turn.busy = Boolean(msg.busy);
      store.turn.phase =
        typeof msg.phase === "string" ? msg.phase : store.turn.busy ? "working" : "idle";
      if (!store.turn.busy) {
        store.turn.streaming_text = "";
        store.turn.streaming_reasoning = "";
        changed.push("stream");
      } else if (prevBusy !== store.turn.busy || prevPhase !== store.turn.phase) {
        changed.push("stream");
      }
      changed.push("turn");
      return { changed: changed };
    }

    if (type === "draft_update") {
      const res = applyDraftEvent(store, msg, false, false, false);
      if (res.applied) changed.push("draft");
      if (res.conflict) changed.push("draft_conflict");
      return {
        changed: changed,
        draftApplied: res.applied,
        draftNeedsFlush: Boolean(res.needsFlush),
        draftConflict: res.conflict || null,
      };
    }

    if (type === "submit_ack") {
      const sid = msg.submission_id;
      if (typeof msg.draft_rev === "number" && msg.draft_rev >= store.draft.rev) {
        store.draft.server_rev = Math.max(store.draft.server_rev, msg.draft_rev);
        if (!store.draft.dirty) {
          store.draft.rev = msg.draft_rev;
          store.draft.server_text = store.draft.text;
          store.draft.conflict = false;
        }
      }
      if (sid && store.pendingSubmissions.has(sid)) {
        const pending = store.pendingSubmissions.get(sid);
        pending.acked = true;
        if (msg.entry_id != null) pending.hub_entry_id = msg.entry_id;
        const idx = store.entries.findIndex(function (e) {
          return e.submission_id === sid || e.id === pending.local_id;
        });
        if (idx >= 0 && store.entries[idx].pending) {
          store.entries[idx] = Object.assign({}, store.entries[idx], {
            id: msg.entry_id != null ? msg.entry_id : store.entries[idx].id,
            pending: false,
          });
          if (msg.entry_id != null) store.entryById.set(msg.entry_id, store.entries[idx]);
          changed.push("entries");
        }
        if (pending.entry_seen || msg.entry_id != null) {
          store.pendingSubmissions.delete(sid);
        }
      }
      changed.push("submit_ack");
      return { changed: changed, submission_id: sid };
    }

    if (type === "submit_nack") {
      const sid = msg.submission_id || "";
      let failedText = "";
      let failedAttachments = [];
      if (sid && store.pendingSubmissions.has(sid)) {
        const pending = store.pendingSubmissions.get(sid);
        failedText = pending.text;
        failedAttachments = Array.isArray(pending.attachments) ? pending.attachments.slice() : [];
        store.pendingSubmissions.delete(sid);
        store.entries = store.entries.filter(function (e) {
          return e.id !== pending.local_id && !(e.pending && e.submission_id === sid);
        });
      }
      const record = {
        submission_id: sid || generateId("nack"),
        text: failedText,
        attachments: failedAttachments,
        code: msg.code || "rejected",
        status: "rejected",
        message: msg.message || "Message could not be sent.",
      };
      store.failedSubmissions.push(record);
      // Preserve active composer draft: only restore into composer if empty and clean!
      if (!store.draft.text && !store.draft.dirty && failedText) {
        setLocalDraft(store, failedText, failedText.length);
        changed.push("draft");
      }
      changed.push("entries", "submit_nack");
      return { changed: changed, failed: record };
    }

    if (type === "work_update") {
      const prevJobs = new Map(
        store.work.jobs.map(function (j) {
          return [j.id, j];
        })
      );
      if (Array.isArray(msg.spaces) || Array.isArray(msg.places)) {
        store.spaces = normalizeSpaces(msg.spaces || msg.places);
      }
      store.work = normalizeWork(Object.assign({}, msg, { spaces: store.spaces }));
      const updatedDelegationIds = [];
      for (const job of store.work.jobs) {
        const old = prevJobs.get(job.id);
        if (
          !old ||
          old.rev !== job.rev ||
          old.state !== job.state ||
          old.progress !== job.progress
        ) {
          updatedDelegationIds.push(job.id);
        }
      }
      let crossSurfaceResolution = null;
      if (msg.resolution && typeof msg.resolution === "object" && msg.resolution.delegation_id) {
        const resObj = msg.resolution;
        const prev = prevJobs.get(resObj.delegation_id);
        const resLabel = surfaceDisplayName({
          kind: resObj.surface_kind,
          label: resObj.surface_label,
        });
        crossSurfaceResolution = {
          delegation_id: resObj.delegation_id,
          action: resObj.action || "resolved",
          surface_kind: resObj.surface_kind || "",
          surface_label: resLabel,
          client_id: resObj.client_id || "",
          is_remote: !resObj.client_id || resObj.client_id !== store.clientId,
          title: (prev && prev.title) || resObj.delegation_id,
          handle: (prev && prev.handle) || "",
        };
      }
      changed.push("work");
      return {
        changed: changed,
        updatedDelegationIds: updatedDelegationIds,
        resolution: crossSurfaceResolution,
      };
    }

    if (type === "presence_update") {
      store.surfaces = Array.isArray(msg.surfaces) ? msg.surfaces.slice() : [];
      store.surfaceCount =
        typeof msg.surface_count === "number" ? msg.surface_count : store.surfaces.length;
      changed.push("presence");
      return { changed: changed };
    }

    if (type === "metadata_update") {
      if (typeof msg.model === "string") store.model = msg.model;
      if (typeof msg.effort === "string") store.effort = msg.effort;
      changed.push("meta");
      return { changed: changed };
    }

    if (type === "deepen_state") {
      applyDeepenEvent(store, msg);
      changed.push("deepen");
      return { changed: changed };
    }

    if (type === "notice") {
      changed.push("notice");
      return { changed: changed, noticeText: msg.text || "" };
    }

    if (type === "pong") {
      store.lastPongAt = Date.now();
      return { changed: [] };
    }

    if (msg.ok === false || type === "error") {
      const code = msg.code || msg.error || "error";
      changed.push("error");
      return {
        changed: changed,
        errorCode: code,
        errorMessage: msg.message || msg.error || "Operation failed.",
      };
    }

    return { changed: [] };
  }

  function applyDraftAck(store, obj) {
    const text = typeof obj.text === "string" ? obj.text : "";
    const rawCursor = typeof obj.cursor === "number" && obj.cursor >= 0 ? obj.cursor : text.length;
    const cursor = Math.min(rawCursor, text.length);
    const rev = typeof obj.rev === "number" && obj.rev >= 0 ? obj.rev : store.draft.rev;
    const origin = typeof obj.origin_client_id === "string" ? obj.origin_client_id : "";

    store.draft.inflight = null;
    if (rev > store.draft.server_rev) store.draft.server_rev = rev;
    store.draft.server_text = text;

    const originLabel =
      typeof obj.origin_label === "string" && obj.origin_label.trim()
        ? obj.origin_label.trim()
        : store.draft.origin_label || origin || "another surface";

    if (obj.accepted) {
      store.draft.rev = rev;
      store.draft.origin_client_id = origin || store.clientId;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      // Clear dirty ONLY if local editor still matches what server acknowledged
      const stillDirty = store.draft.text !== text;
      store.draft.dirty = stillDirty;
      store.draft.syncState = deriveDraftSyncState(store.draft, false);
      return { applied: false, conflict: null, needsFlush: stillDirty };
    }

    // ISM-17 self-origin immunity: a stale/pipelined rejection from our own clientId is NOT a foreign conflict.
    if (origin && origin === store.clientId) {
      store.draft.rev = rev;
      store.draft.origin_client_id = origin;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      const stillDirty = store.draft.text !== text;
      store.draft.dirty = stillDirty;
      store.draft.syncState = deriveDraftSyncState(store.draft, false);
      return { applied: false, conflict: null, needsFlush: stillDirty };
    }

    // Rejected because another client advanced the server revision beyond our base_rev
    if (!store.draft.dirty || store.draft.text === text) {
      const changed = store.draft.text !== text || store.draft.cursor !== cursor;
      store.draft.text = text;
      store.draft.cursor = cursor;
      store.draft.rev = rev;
      store.draft.origin_client_id = origin;
      store.draft.dirty = false;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      store.draft.syncState = "clean";
      return { applied: changed, conflict: null, needsFlush: false };
    }

    // Keep local draft and original base_rev untouched; surface conflict instead of rebasing stale text
    store.draft.conflict = true;
    const ackConflict = {
      base_rev: store.draft.rev,
      server_rev: rev,
      server_text: text,
      local_text: store.draft.text,
      origin_label: originLabel,
    };
    store.draft.conflict_info = ackConflict;
    store.draft.syncState = "conflict";
    return {
      applied: false,
      conflict: ackConflict,
      needsFlush: false,
    };
  }

  function applyDraftEvent(store, obj, isSnapshot, isReconnect, daemonChanged) {
    const text = typeof obj.text === "string" ? obj.text : "";
    const rawCursor = typeof obj.cursor === "number" && obj.cursor >= 0 ? obj.cursor : text.length;
    const cursor = Math.min(rawCursor, text.length);
    const rev = typeof obj.rev === "number" && obj.rev >= 0 ? obj.rev : 0;
    const origin = typeof obj.origin_client_id === "string" ? obj.origin_client_id : "";
    const originLabel =
      typeof obj.origin_label === "string" && obj.origin_label.trim()
        ? obj.origin_label.trim()
        : origin || "another surface";

    if (rev > store.draft.server_rev || isSnapshot) {
      store.draft.server_rev = rev;
    }
    store.draft.server_text = text;
    if (originLabel) store.draft.origin_label = originLabel;

    // Our own live echo acknowledges our draft_update!
    if (!isSnapshot && origin && origin === store.clientId) {
      store.draft.rev = rev;
      store.draft.origin_client_id = origin;
      store.draft.inflight = null;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      const stillDirty = store.draft.text !== text;
      store.draft.dirty = stillDirty;
      store.draft.syncState = deriveDraftSyncState(store.draft, false);
      return { applied: false, needsFlush: stillDirty, conflict: null };
    }

    // Never clobber in-flight submissions on reconnect
    if (isReconnect && store.pendingSubmissions.size > 0) {
      return { applied: false, needsFlush: false, conflict: null };
    }

    // Reconcile unsent local edits (including intentional empty-string "" deletion!)
    if (store.draft.dirty) {
      if (store.draft.text === text) {
        // Server already converged to our exact local text (e.g. our update landed before disconnect)
        store.draft.rev = rev;
        store.draft.origin_client_id = origin;
        store.draft.inflight = null;
        store.draft.dirty = false;
        store.draft.conflict = false;
        store.draft.conflict_info = null;
        store.draft.syncState = "clean";
        return { applied: false, needsFlush: false, conflict: null };
      }

      if (isSnapshot) {
        if (origin && origin === store.clientId) {
          store.draft.rev = rev;
          store.draft.origin_client_id = origin;
          store.draft.inflight = null;
          store.draft.conflict = false;
          store.draft.conflict_info = null;
          store.draft.syncState = deriveDraftSyncState(store.draft, false);
          return { applied: false, needsFlush: true, conflict: null };
        }
        if (daemonChanged || rev === store.draft.rev) {
          // Server did NOT move past our original base revision -> flush our local edit (even "")
          store.draft.conflict = false;
          store.draft.conflict_info = null;
          store.draft.syncState = deriveDraftSyncState(store.draft, false);
          return { applied: false, needsFlush: true, conflict: null };
        }
        // Server moved to a newer revision from another client while we were offline:
        // NEVER silently rebase stale text onto rev; preserve original base_rev and flag conflict.
        store.draft.conflict = true;
        const snapConflict = {
          base_rev: store.draft.rev,
          server_rev: rev,
          server_text: text,
          local_text: store.draft.text,
          origin_label: originLabel,
        };
        store.draft.conflict_info = snapConflict;
        store.draft.syncState = "conflict";
        return {
          applied: false,
          needsFlush: false,
          conflict: snapConflict,
        };
      }

      // ISM-17 prefix-echo self-origin conflict guard (restored from 1c95e11):
      // when an origin-less echo is a non-empty prefix of our currently typed inflight draft,
      // rebase rev cleanly and flush the dirty tail instead of false-conflicting.
      if (!origin && store.draft.inflight && store.draft.text.startsWith(text) && text.length > 0) {
        store.draft.rev = rev;
        store.draft.inflight = null;
        store.draft.conflict = false;
        store.draft.conflict_info = null;
        const stillDirty = store.draft.text !== text;
        store.draft.dirty = stillDirty;
        store.draft.syncState = deriveDraftSyncState(store.draft, false);
        return { applied: false, needsFlush: stillDirty, conflict: null };
      }

      // Live update from another client while we have unsent local edits:
      // keep original base_rev so server concurrency guard detects conflict cleanly.
      const isConflict = rev > store.draft.rev;
      store.draft.conflict = isConflict;
      const liveConflict = isConflict
        ? {
            base_rev: store.draft.rev,
            server_rev: rev,
            server_text: text,
            local_text: store.draft.text,
            origin_label: originLabel,
          }
        : null;
      store.draft.conflict_info = liveConflict;
      store.draft.syncState = deriveDraftSyncState(store.draft, false);
      return {
        applied: false,
        needsFlush: false,
        conflict: liveConflict,
      };
    }

    // Local is clean -> accept server draft verbatim (including empty string from another client)
    const changed = store.draft.text !== text || store.draft.cursor !== cursor;
    store.draft.text = text;
    store.draft.cursor = cursor;
    store.draft.rev = rev;
    store.draft.server_rev = rev;
    store.draft.server_text = text;
    store.draft.origin_client_id = origin;
    store.draft.inflight = null;
    store.draft.dirty = false;
    store.draft.conflict = false;
    store.draft.conflict_info = null;
    store.draft.syncState = "clean";
    return { applied: changed, needsFlush: false, conflict: null };
  }

  function applyDeepenEvent(store, obj) {
    if (typeof obj.available === "boolean") store.deepen.available = obj.available;
    if (typeof obj.running === "boolean") store.deepen.running = obj.running;
    if (typeof obj.activity === "string") store.deepen.activity = obj.activity;
    else if (obj.activity === null) store.deepen.activity = "";
    if (typeof obj.tool_count === "number") store.deepen.tool_count = obj.tool_count;
    if (typeof obj.can_undo === "boolean") store.deepen.can_undo = obj.can_undo;
    if (typeof obj.origin_client_id === "string")
      store.deepen.origin_client_id = obj.origin_client_id;
    if (typeof obj.draft_rev === "number" && obj.draft_rev > store.draft.server_rev) {
      store.draft.server_rev = obj.draft_rev;
      if (!store.draft.dirty) store.draft.rev = obj.draft_rev;
      store.deepen.draft_rev = obj.draft_rev;
    }
  }

  /* =====================================================================
   * REVIEW ARTIFACT EXTRACTION & REVIEW-NOTE FORMATTING
   * ===================================================================== */
  function extractDiffFromText(text) {
    const s = String(text || "");
    if (!s) return "";
    const fence = s.match(DIFF_FENCE_RE);
    if (fence && fence[1]) return fence[1];
    if (
      /^diff --git /m.test(s) ||
      (/^---\s/m.test(s) && /^\+\+\+\s/m.test(s) && /^@@\s/m.test(s))
    ) {
      return s;
    }
    return "";
  }

  function buildReviewTabsForDelegation(detail, summary) {
    const tabs = [];
    const data = detail || summary || {};
    const title = data.title || data.id || "Delegation";

    if (Array.isArray(data.artifacts)) {
      data.artifacts.forEach(function (art, idx) {
        if (!art) return;
        if (typeof art === "string") {
          tabs.push({
            id: "art_" + idx,
            title: art.split("/").pop() || "Artifact " + (idx + 1),
            kind: "doc",
            path: art,
            content: "Artifact path: " + art,
          });
          return;
        }
        const artContent = String(art.content || art.text || art.diff || art.body || "");
        const isDiff = art.kind === "diff" || Boolean(extractDiffFromText(artContent));
        tabs.push({
          id: art.id || "art_" + idx,
          title:
            art.title ||
            art.name ||
            (art.path ? art.path.split("/").pop() : "Artifact " + (idx + 1)),
          kind: isDiff ? "diff" : "doc",
          path: art.path || art.file || "",
          content: isDiff ? extractDiffFromText(artContent) || artContent : artContent,
        });
      });
    }

    let diffText = typeof data.diff === "string" ? data.diff : "";
    if (!diffText && data.result && typeof data.result.diff === "string") {
      diffText = data.result.diff;
    }
    if (!diffText && data.outcome) {
      diffText = extractDiffFromText(data.outcome);
    }
    if (!diffText && Array.isArray(data.events)) {
      for (const ev of data.events) {
        const found = extractDiffFromText(ev && ev.text);
        if (found) {
          diffText = found;
          break;
        }
      }
    }
    if (
      diffText &&
      !tabs.some(function (t) {
        return t.kind === "diff";
      })
    ) {
      tabs.unshift({
        id: "tab_diff",
        title: "Code Diff",
        kind: "diff",
        path: data.branch || data.branch_name || data.worktree_path || title,
        content: diffText,
      });
    }

    const outcomeText =
      data.outcome ||
      data.error ||
      data.progress ||
      data.last_progress ||
      (data.question && data.question.prompt) ||
      data.blocker_text ||
      data.blocker ||
      "";
    if (outcomeText) {
      tabs.push({
        id: "tab_output",
        title: data.outcome ? "Outcome" : "Summary",
        kind: "doc",
        path: data.handle ? data.handle + " · " + title : title,
        content: outcomeText,
      });
    }

    if (Array.isArray(data.events) && data.events.length > 0) {
      const sections = data.events
        .map(function (ev, idx) {
          return {
            id: "ev_" + idx,
            label:
              eventKindLabel(ev.kind) +
              (ev.timestamp_ms ? " · " + formatTimestamp(ev.timestamp_ms) : ""),
            text: String(ev.text || ""),
          };
        })
        .filter(function (s) {
          return s.text.trim().length > 0;
        });

      if (sections.length > 0) {
        tabs.push({
          id: "tab_transcript",
          title: "Transcript",
          kind: "sections",
          sections: sections,
        });
      }
    }

    if (tabs.length === 0) {
      tabs.push({
        id: "tab_goal",
        title: "Details",
        kind: "doc",
        path: title,
        content: data.goal || data.title || "No inspectable output recorded yet.",
      });
    }

    return tabs;
  }

  function countDiffStats(diffText) {
    let added = 0;
    let removed = 0;
    for (const line of String(diffText || "").split("\n")) {
      if (line.startsWith("+") && !line.startsWith("+++")) added++;
      else if (line.startsWith("-") && !line.startsWith("---")) removed++;
    }
    return { added: added, removed: removed };
  }

  function formatReviewNotesBlock(notes) {
    if (!notes || notes.length === 0) return "";
    const lines = ["Review notes:"];
    notes.forEach(function (n, idx) {
      const loc = n.tabTitle + (n.anchorLabel ? " (" + n.anchorLabel + ")" : "");
      lines.push(idx + 1 + ". [" + loc + "] " + n.body);
    });
    return lines.join("\n");
  }

  /* =====================================================================
   * BROWSER APPLICATION CONTROLLER
   * ===================================================================== */
  function createApp(win, doc) {
    const store = createStore();
    let ade = null;
    let ws = null;
    let reconnectTimer = null;
    let reconnectCountdownTimer = null;
    let reconnectNextAt = 0;
    const router = Router.createRouter(win, {
      resolveCanonicalUrl: function (parsed) {
        const resolved = Router.resolveRoute(parsed, buildRouterContext());
        return resolved && resolved.canonicalUrl ? resolved.canonicalUrl : null;
      },
    });
    let currentRoute = null;
    let routerSubscribed = false;
    let lastMissingTabToastKey = "";
    const decisions = new Map();
    const submitting = new Set();
    const answered = new Map();
    let awayWork = null;
    const threadScrollState = new Map();
    let activityDrawerOpen = false;
    let activityDrawerMode = "activity";
    let activityDrawerEntryId = null;
    let latestTurnTelemetry = new Map();
    let mobileLayout = win.innerWidth < MOBILE_BREAKPOINT;
    let desktopRailCollapsed = false;
    let railCollapsedBeforeWork = false;
    let receivedSnapshot = false;
    let slashSelectedIdx = 0;
    let slashMatch = null;
    let modelPickerOpen = false;
    let modelsLoaded = false;
    const ghostTimers = new Map();
    // Explicit ConnectionFsm (ISM-18):
    // tag: "signed_out" | "offline" | "auth_gate" | "probing" | "connecting" | "connected" | "backoff"
    const connFsm = {
      tag: "auth_gate",
      gen: 0,
      timer: null,
      attempt: 0,
      lastPongMs: 0,
    };
    let authProbeTimer = null;
    let authProbeInFlight = false;
    let pingTimer = null;
    let draftDebounceTimer = null;
    let draftPendingFlush = false;
    let toastTimer = null;
    let signedOut = false;
    let authMethod = "";
    let authUser = "";
    let hasConnectedOnce = false;
    let currentSocketIsReconnect = false;
    let reviewTabs = [];
    let activeNoteId = "";
    let editingAnchor = null;
    let workModalSelectedIdx = 0;
    let recentRailExpanded = false;
    let mobileComposerFocused = false;
    let mobileBlurTimer = null;
    let mobileBaselineViewportHeight = 0;
    let mobileBaselineViewportWidth = 0;
    let mobileKbWasOpen = false;
    let mobileViewportRaf = null;
    let mobileViewportPendingKeepBottom = false;
    let mobileScrollRaf = null;
    let mobileScrollTimer = null;
    let liveStreamRaf = null;
    let streamPinnedToBottom = true;
    const BOTTOM_SCROLL_SETTLE_PX = 2;
    const BOTTOM_SCROLL_STABLE_FRAMES = 3;
    const BOTTOM_SCROLL_MAX_FRAMES = 36;
    const BOTTOM_SCROLL_MAX_MS = 900;
    const BOTTOM_SCROLL_SMOOTH_MAX_DIST_MULTIPLIER = 1.5;
    const BOTTOM_SCROLL_SMOOTH_MIN_DIST_PX = 600;
    const BOTTOM_SCROLL_SMOOTH_GROWTH_SNAP_PX = 120;
    const BOTTOM_SCROLL_SMOOTH_STALL_FRAMES = 4;
    const bottomScroll = {
      active: false,
      mode: "idle",
      token: 0,
      rafId: null,
      resizeObserver: null,
      startedAt: 0,
      frames: 0,
      stableFrames: 0,
      stallFrames: 0,
      startScrollHeight: 0,
      lastScrollHeight: 0,
      lastScrollTop: 0,
      lastDistance: 0,
      lastObservedScrollTop: 0,
    };
    let railTriggerEl = null;
    const delegationFetchGen = new Map();

    const $ = function (id) {
      return doc.getElementById(id);
    };

    const els = {
      authGate: $("authGate"),
      authForm: $("authForm"),
      authTokenInput: $("authTokenInput"),
      authError: $("authError"),
      authSubmitBtn: $("authSubmitBtn"),
      authRecovery: $("authRecovery"),
      authRetryBtn: $("authRetryBtn"),
      app: $("app"),
      rail: $("rail"),
      railCloseBtn: $("railCloseBtn"),
      railBackdrop: $("railBackdrop"),
      navAssistant: $("navAssistant"),
      navAssistantDot: $("navAssistantDot"),
      navNeedsBadge: $("navNeedsBadge"),
      navNeedsBadgeCount: $("navNeedsBadgeCount"),
      navWork: $("navWork"),
      navWorkBadge: $("navWorkBadge"),
      railSearchWrap: $("railSearchWrap"),
      railSearchInput: $("railSearchInput"),
      railSearchClearBtn: $("railSearchClearBtn"),
      railSearchKbd: $("railSearchKbd"),
      railFilterPills: $("railFilterPills"),
      railPillNeedsCount: $("railPillNeedsCount"),
      railSpacePills: $("railSpacePills"),
      railScroll: $("railScroll"),
      railArtifactsSection: $("railArtifactsSection"),
      railArtifactsToggle: $("railArtifactsToggle"),
      railArtifactsCount: $("railArtifactsCount"),
      railArtifactsList: $("railArtifactsList"),
      railNeedsYouSection: $("railNeedsYouSection"),
      railNeedsYouCount: $("railNeedsYouCount"),
      railNeedsYouList: $("railNeedsYouList"),
      railPinnedSection: $("railPinnedSection"),
      railPinnedCount: $("railPinnedCount"),
      railPinnedList: $("railPinnedList"),
      railGroupBar: $("railGroupBar"),
      railGroupCaption: $("railGroupCaption"),
      railGroupToggleBtn: $("railGroupToggleBtn"),
      railSpacesList: $("railSpacesList"),
      railActiveSection: $("railActiveSection"),
      railActiveCount: $("railActiveCount"),
      railActiveList: $("railActiveList"),
      railWaitingSection: $("railWaitingSection"),
      railWaitingCount: $("railWaitingCount"),
      railWaitingList: $("railWaitingList"),
      railScheduledSection: $("railScheduledSection"),
      railScheduledCount: $("railScheduledCount"),
      railScheduledList: $("railScheduledList"),
      railRecentSection: $("railRecentSection"),
      railRecentCount: $("railRecentCount"),
      railRecentList: $("railRecentList"),
      railConnStatus: $("railConnStatus"),
      railArchivedSection: $("railArchivedSection"),
      railArchivedCount: $("railArchivedCount"),
      railArchivedList: $("railArchivedList"),
      railEmptyState: $("railEmptyState"),
      railEmptyText: $("railEmptyText"),
      railEmptyResetBtn: $("railEmptyResetBtn"),
      railAmbientBar: $("railAmbientBar"),
      railAmbientStatusBtn: $("railAmbientStatusBtn"),
      railAmbientDot: $("railAmbientDot"),
      railAmbientText: $("railAmbientText"),
      railAmbientArchiveBtn: $("railAmbientArchiveBtn"),
      clusterSheetBackdrop: $("clusterSheetBackdrop"),
      clusterSheetTitle: $("clusterSheetTitle"),
      clusterSheetMeta: $("clusterSheetMeta"),
      clusterSheetPinBtn: $("clusterSheetPinBtn"),
      clusterSheetTelemetryBtn: $("clusterSheetTelemetryBtn"),
      clusterSheetArchiveBtn: $("clusterSheetArchiveBtn"),
      closeClusterSheetBtn: $("closeClusterSheetBtn"),
      clusterSheetToolbar: $("clusterSheetToolbar"),
      clusterSheetSearch: $("clusterSheetSearch"),
      clusterSheetList: $("clusterSheetList"),
      artifactDrawerBackdrop: $("artifactDrawerBackdrop"),
      artifactDrawerTitle: $("artifactDrawerTitle"),
      artifactDrawerMeta: $("artifactDrawerMeta"),
      artifactModeRendered: $("artifactModeRendered"),
      artifactModeRaw: $("artifactModeRaw"),
      artifactCopyBtn: $("artifactCopyBtn"),
      closeArtifactDrawerBtn: $("closeArtifactDrawerBtn"),
      artifactDrawerBody: $("artifactDrawerBody"),
      railStatusDot: $("railStatusDot"),
      railStatusLabel: $("railStatusLabel"),
      railAuthBadge: $("railAuthBadge"),
      railSignOutBtn: $("railSignOutBtn"),
      railToggleBtn: $("railToggleBtn"),
      mobileNeedsDot: $("mobileNeedsDot"),
      backToAssistantBtn: $("backToAssistantBtn"),
      headerTitle: $("headerTitle"),
      ambientPill: $("ambientPill"),
      ambientPillDot: $("ambientPillDot"),
      ambientPillText: $("ambientPillText"),
      headerReviewBtn: $("headerReviewBtn"),
      inlineWorkStepsItem: $("inlineWorkStepsItem"),
      activityDrawerMenuItem: $("activityDrawerMenuItem"),
      workModalBtn: $("workModalBtn"),
      cmdPaletteBtn: $("cmdPaletteBtn"),
      quickJumpItem: $("quickJumpItem"),
      reconnectBanner: $("reconnectBanner"),
      reconnectBannerDot: $("reconnectBannerDot"),
      reconnectBannerText: $("reconnectBannerText"),
      reconnectBannerCta: $("reconnectBannerCta"),
      activityDrawerBackdrop: $("activityDrawerBackdrop"),
      activityDrawer: $("activityDrawer"),
      activityDrawerTitle: $("activityDrawerTitle"),
      activityDrawerSubtitle: $("activityDrawerSubtitle"),
      activityDrawerBackBtn: $("activityDrawerBackBtn"),
      activityDrawerMarkReadBtn: $("activityDrawerMarkReadBtn"),
      activityDrawerCloseBtn: $("activityDrawerCloseBtn"),
      activityDrawerBody: $("activityDrawerBody"),
      workDashboard: $("workDashboard"),
      wdTabNow: $("wdTabNow"),
      wdTabRecent: $("wdTabRecent"),
      wdTabNowCount: $("wdTabNowCount"),
      wdTabRecentCount: $("wdTabRecentCount"),
      wdSearchInput: $("wdSearchInput"),
      wdSpaceBar: $("wdSpaceBar"),
      wdSplit: $("wdSplit"),
      wdListPane: $("wdListPane"),
      wdDetailPane: $("wdDetailPane"),
      composerDock: $("composerDock"),
      failedQueueDock: $("failedQueueDock"),
      draftConflictBar: $("draftConflictBar"),
      draftKeepLocalBtn: $("draftKeepLocalBtn"),
      draftUseRemoteBtn: $("draftUseRemoteBtn"),
      draftConflictPreview: $("draftConflictPreview"),
      slashMenu: $("slashMenu"),
      modelPickerPopover: $("modelPickerPopover"),
      effortChips: $("effortChips"),
      modelPickerList: $("modelPickerList"),
      modelPickerStatus: $("modelPickerStatus"),
      reviewApproveBtn: $("reviewApproveBtn"),
      railResizer: $("railResizer"),
      railPrototypesSection: $("railPrototypesSection"),
      railPrototypesToggle: $("railPrototypesToggle"),
      railPrototypesCount: $("railPrototypesCount"),
      railPrototypesList: $("railPrototypesList"),
      prototypesMenuItem: $("prototypesMenuItem"),
      browserMenuItem: $("browserMenuItem"),
      browserPanel: $("browserPanel"),
      browserConnDot: $("browserConnDot"),
      browserStatusBadge: $("browserStatusBadge"),
      browserSessionSelect: $("browserSessionSelect"),
      browserPickBtn: $("browserPickBtn"),
      browserBookmarksBtn: $("browserBookmarksBtn"),
      browserAskChatBtn: $("browserAskChatBtn"),
      browserStreamModeBtn: $("browserStreamModeBtn"),
      browserStreamModePopover: $("browserStreamModePopover"),
      browserExpandBtn: $("browserExpandBtn"),
      browserNewBtn: $("browserNewBtn"),
      browserRefreshBtn: $("browserRefreshBtn"),
      browserStopBtn: $("browserStopBtn"),
      browserCloseBtn: $("browserCloseBtn"),
      browserTabBar: $("browserTabBar"),
      browserTabsList: $("browserTabsList"),
      browserTabAddBtn: $("browserTabAddBtn"),
      browserOwnershipBar: $("browserOwnershipBar"),
      browserOwnershipPill: $("browserOwnershipPill"),
      browserOwnershipText: $("browserOwnershipText"),
      browserHandbackBtn: $("browserHandbackBtn"),
      browserZoomPill: $("browserZoomPill"),
      browserBookmarksPopover: $("browserBookmarksPopover"),
      browserBmTabBookmarks: $("browserBmTabBookmarks"),
      browserBmTabHistory: $("browserBmTabHistory"),
      browserBmList: $("browserBmList"),
      browserNavBar: $("browserNavBar"),
      browserBackBtn: $("browserBackBtn"),
      browserForwardBtn: $("browserForwardBtn"),
      browserReloadBtn: $("browserReloadBtn"),
      browserUrlForm: $("browserUrlForm"),
      browserOmniboxWrap: $("browserOmniboxWrap"),
      browserUrlDisplay: $("browserUrlDisplay"),
      browserUrlInput: $("browserUrlInput"),
      browserBookmarkBtn: $("browserBookmarkBtn"),
      browserOmniboxDropdown: $("browserOmniboxDropdown"),
      browserGoBtn: $("browserGoBtn"),
      browserError: $("browserError"),
      browserRealStreamWrap: $("browserRealStreamWrap"),
      browserRealStreamLabel: $("browserRealStreamLabel"),
      browserRealStreamNewTab: $("browserRealStreamNewTab"),
      browserRealStreamBackBtn: $("browserRealStreamBackBtn"),
      browserRealStreamHost: $("browserRealStreamHost"),
      browserViewportWrap: $("browserViewportWrap"),
      browserViewportStage: $("browserViewportStage"),
      browserViewportCanvas: $("browserViewportCanvas"),
      browserViewportImg: $("browserViewportImg"),
      browserInspectOverlay: $("browserInspectOverlay"),
      browserInspectBox: $("browserInspectBox"),
      browserInspectTag: $("browserInspectTag"),
      browserReconnectChip: $("browserReconnectChip"),
      browserReconnectText: $("browserReconnectText"),
      browserReconnectRetryBtn: $("browserReconnectRetryBtn"),
      browserSwipeHint: $("browserSwipeHint"),
      browserViewportPlaceholder: $("browserViewportPlaceholder"),
      browserPlaceholderText: $("browserPlaceholderText"),
      browserControlBar: $("browserControlBar"),
      browserFocusPill: $("browserFocusPill"),
      browserViewportMeta: $("browserViewportMeta"),
      browserEmptyState: $("browserEmptyState"),
      browserEmptyTitle: $("browserEmptyTitle"),
      browserEmptyDesc: $("browserEmptyDesc"),
      browserLaunchForm: $("browserLaunchForm"),
      browserLaunchUrlInput: $("browserLaunchUrlInput"),
      browserLaunchProfileInput: $("browserLaunchProfileInput"),
      browserProfileSuggestions: $("browserProfileSuggestions"),
      browserLaunchSessionInput: $("browserLaunchSessionInput"),
      browserSavedProfiles: $("browserSavedProfiles"),
      browserLaunchSubmitBtn: $("browserLaunchSubmitBtn"),
      browserLaunchCancelBtn: $("browserLaunchCancelBtn"),
      dockToggleBtn: $("dockToggleBtn"),
      dockResizer: $("dockResizer"),
      rightDock: $("rightDock"),
      dockLensSwitcher: $("dockLensSwitcher"),
      dockRefreshBtn: $("dockRefreshBtn"),
      dockWideBtn: $("dockWideBtn"),
      dockCloseBtn: $("dockCloseBtn"),
      dockBody: $("dockBody"),
      dockLensStash: $("dockLensStash"),
      dockTerminalPane: $("dockTerminalPane"),
      dockSplitAxisBtn: $("dockSplitAxisBtn"),
      sideChatMenuItem: $("sideChatMenuItem"),
      dockBackdrop: $("dockBackdrop"),
      moreMenuBtn: $("moreMenuBtn"),
      moreMenu: $("moreMenu"),
      appearanceBtn: $("appearanceBtn"),
      appearanceOptions: $("appearanceOptions"),
      themeToggleItem: $("themeToggleItem"),
      themeLabel: $("themeLabel"),
      layoutFollowItem: $("layoutFollowItem"),
      layoutFollowLabel: $("layoutFollowLabel"),
      layoutPlainItem: $("layoutPlainItem"),
      layoutCalmItem: $("layoutCalmItem"),
      layoutCodeshapeItem: $("layoutCodeshapeItem"),
      reconnectItem: $("reconnectItem"),
      menuConnMeta: $("menuConnMeta"),
      menuAuthSep: $("menuAuthSep"),
      menuAuthIdentity: $("menuAuthIdentity"),
      signOutItem: $("signOutItem"),
      stream: $("stream"),
      streamInner: $("streamInner"),
      jumpLatestBtn: $("jumpLatestBtn"),
      reviewNotesTray: $("reviewNotesTray"),
      trayToggleBtn: $("trayToggleBtn"),
      traySummaryLabel: $("traySummaryLabel"),
      trayClearBtn: $("trayClearBtn"),
      trayList: $("trayList"),
      deepenStrip: $("deepenStrip"),
      deepenStripDot: $("deepenStripDot"),
      deepenStripText: $("deepenStripText"),
      deepenCancelBtn: $("deepenCancelBtn"),
      deepenUndoBtn: $("deepenUndoBtn"),
      mainPane: $("mainPane"),
      composerBox: $("composerBox"),
      attachBtn: $("attachBtn"),
      attachFileInput: $("attachFileInput"),
      composerAttachments: $("composerAttachments"),
      composerInput: $("composerInput"),
      modelLabel: $("modelLabel"),
      deepenStartBtn: $("deepenStartBtn"),
      stopBtn: $("stopBtn"),
      sendBtn: $("sendBtn"),
      workBackdrop: $("workBackdrop"),
      workSearchInput: $("workSearchInput"),
      workResults: $("workResults"),
      reviewBackdrop: $("reviewBackdrop"),
      reviewTabs: $("reviewTabs"),
      commentCountBtn: $("commentCountBtn"),
      closeReviewBtn: $("closeReviewBtn"),
      reviewStage: $("reviewStage"),
      reviewFooter: $("reviewFooter"),
      reviewFooterHint: $("reviewFooterHint"),
      reviewAttachedCount: $("reviewAttachedCount"),
      returnToThreadBtn: $("returnToThreadBtn"),
      reviewDraftHint: $("reviewDraftHint"),
      sendReviewNowBtn: $("sendReviewNowBtn"),
      imageLightboxBackdrop: $("imageLightboxBackdrop"),
      imageLightboxTitle: $("imageLightboxTitle"),
      imageLightboxImg: $("imageLightboxImg"),
      imageLightboxDownload: $("imageLightboxDownload"),
      closeImageLightboxBtn: $("closeImageLightboxBtn"),
      sideChatPicker: $("sideChatPicker"),
      sideChatToggleBtn: $("sideChatToggleBtn"),
      sideChatToggleDot: $("sideChatToggleDot"),
      sideDock: $("sideDock"),
      sideChatModeForkBtn: $("sideChatModeForkBtn"),
      sideChatModeBlankBtn: $("sideChatModeBlankBtn"),
      sideChatHideBtn: $("sideChatHideBtn"),
      sideChatModelLabel: $("sideChatModelLabel"),
      sideChatEscalateBtn: $("sideChatEscalateBtn"),
      sideChatNewBtn: $("sideChatNewBtn"),
      sideChatCloseBtn: $("sideChatCloseBtn"),
      sideChatEraseBtn: $("sideChatEraseBtn"),
      sideChatFrozenBanner: $("sideChatFrozenBanner"),
      sideChatContextLabel: $("sideChatContextLabel"),
      sideChatNewMenu: $("sideChatNewMenu"),
      sideChatActionsBtn: $("sideChatActionsBtn"),
      sideChatActionsMenu: $("sideChatActionsMenu"),
      sideChatStream: $("sideChatStream"),
      sideChatPromoteBar: $("sideChatPromoteBar"),
      sideChatCopyBtn: $("sideChatCopyBtn"),
      sideChatPromoteBtn: $("sideChatPromoteBtn"),
      sideChatInput: $("sideChatInput"),
      sideChatStopBtn: $("sideChatStopBtn"),
      sideChatSendBtn: $("sideChatSendBtn"),
      selectionSideAskBtn: $("selectionSideAskBtn"),
      toast: $("toast"),
    };

    function syncToastPosition() {
      if (!els.toast || !els.toast.style || typeof els.toast.style.setProperty !== "function")
        return;
      const viewportH = (win.visualViewport && win.visualViewport.height) || win.innerHeight || 0;
      const viewportW = (win.visualViewport && win.visualViewport.width) || win.innerWidth || 0;
      let bottomPx = 20;
      let leftVal = "50%";

      const reviewOpen = Boolean(
        els.reviewBackdrop && els.reviewBackdrop.classList.contains("open")
      );
      if (reviewOpen) {
        if (els.reviewFooter && typeof els.reviewFooter.getBoundingClientRect === "function") {
          const rect = els.reviewFooter.getBoundingClientRect();
          if (rect && rect.height > 0) {
            const fromBottom =
              viewportH > 0 ? Math.max(rect.height, viewportH - rect.top) : rect.height;
            bottomPx = Math.ceil(fromBottom) + 12;
          }
        }
      } else {
        let obstacleTop = null;
        if (
          els.composerDock &&
          !els.composerDock.classList.contains("hidden") &&
          typeof els.composerDock.getBoundingClientRect === "function"
        ) {
          const rect = els.composerDock.getBoundingClientRect();
          if (rect && rect.height > 0) {
            obstacleTop = rect.top;
            const fromBottom =
              viewportH > 0 ? Math.max(rect.height, viewportH - rect.top) : rect.height;
            bottomPx = Math.ceil(fromBottom) + 12;
          }
        }
        if (
          els.jumpLatestBtn &&
          els.jumpLatestBtn.classList.contains("visible") &&
          typeof els.jumpLatestBtn.getBoundingClientRect === "function"
        ) {
          const jumpRect = els.jumpLatestBtn.getBoundingClientRect();
          if (
            jumpRect &&
            jumpRect.height > 0 &&
            (obstacleTop == null || jumpRect.top < obstacleTop)
          ) {
            const fromBottom =
              viewportH > 0 ? viewportH - jumpRect.top : bottomPx + jumpRect.height;
            bottomPx = Math.max(bottomPx, Math.ceil(fromBottom) + 10);
          }
        }
        if (els.mainPane && typeof els.mainPane.getBoundingClientRect === "function") {
          const mainRect = els.mainPane.getBoundingClientRect();
          if (
            mainRect &&
            mainRect.width > 0 &&
            (viewportW === 0 || mainRect.width < viewportW - 4)
          ) {
            leftVal = Math.round(mainRect.left + mainRect.width / 2) + "px";
          }
        }
      }

      els.toast.style.setProperty("--toast-bottom", bottomPx + "px");
      els.toast.style.setProperty("--toast-left", leftVal);
    }

    function buildRouterContext() {
      return {
        jobs: store.work.jobs,
        spaces: store.spaces,
        detailsMap: store.delegationDetails,
        errorsMap: store.delegationErrors,
        loadingSet: store.delegationLoading,
        receivedSnapshot: receivedSnapshot,
        buildReviewTabs: buildReviewTabsForDelegation,
      };
    }

    function getWorkTab() {
      return currentRoute && currentRoute.kind === "work" ? currentRoute.tab : "now";
    }

    function getWorkSpaceSlug() {
      return currentRoute && currentRoute.kind === "work" ? currentRoute.spaceSlug || "" : "";
    }

    function getWorkQuery() {
      return currentRoute && currentRoute.kind === "work" ? currentRoute.query || "" : "";
    }

    function getEffectiveWorkSelection() {
      if (!currentRoute || currentRoute.kind !== "work") {
        return { filtered: { lanes: [], jobs: [] }, selectedId: "" };
      }
      const query = currentRoute.query || "";
      const filtered = filterWorkDashboardJobs(store.work, {
        tab: currentRoute.tab,
        spaceSlug: currentRoute.spaceSlug,
        query: query,
      });
      let selectedId = "";
      if (
        currentRoute.selectedId &&
        filtered.jobs.some(function (j) {
          return j.id === currentRoute.selectedId;
        })
      ) {
        selectedId = currentRoute.selectedId;
      } else if (filtered.jobs.length > 0) {
        selectedId = filtered.jobs[0].id;
      }
      return { filtered: filtered, selectedId: selectedId };
    }

    function getActiveWorkSelectedId() {
      return getEffectiveWorkSelection().selectedId;
    }

    function isReviewSheetOpen() {
      if (!currentRoute || !currentRoute.review) return false;
      if (currentRoute.kind === "assistant") return true;
      if (currentRoute.kind === "delegation") {
        return currentRoute.resolution !== "not_found" && currentRoute.resolution !== "ambiguous";
      }
      return false;
    }

    function isReviewSheetLoading() {
      if (!currentRoute || currentRoute.kind !== "delegation" || !currentRoute.review) return false;
      if (currentRoute.resolution === "error") return false;
      const id = currentRoute.delegationId;
      if (id && store.delegationErrors.has(id) && !store.delegationLoading.has(id)) return false;
      if (currentRoute.resolution === "pending") return true;
      return Boolean(id && !store.delegationDetails.has(id) && store.delegationLoading.has(id));
    }

    function getReviewSheetDelegationId() {
      if (!currentRoute || currentRoute.kind !== "delegation" || !currentRoute.review) return "";
      return currentRoute.delegationId || "";
    }

    function getActiveReviewTabId() {
      if (!isReviewSheetOpen() || isReviewSheetLoading()) return "";
      if (currentRoute.review && currentRoute.review.tabId) return currentRoute.review.tabId;
      return reviewTabs[0] ? reviewTabs[0].id : "";
    }

    function buildDelegationUrl(rawId, reviewTabSlug) {
      const match = findWorkJob(rawId);
      const id = match ? match.id : rawId;
      const detail = store.delegationDetails.get(id);
      const title = (detail && detail.title) || (match && match.title) || "";
      const seg = Router.buildDelegationSlug(id, title);
      if (reviewTabSlug === null || reviewTabSlug === undefined) {
        return "/work/" + seg;
      }
      return reviewTabSlug
        ? "/work/" + seg + "/review/" + encodeURIComponent(reviewTabSlug)
        : "/work/" + seg + "/review";
    }

    function buildWorkUrl(opts) {
      const o = opts && typeof opts === "object" ? opts : {};
      const tab = o.tab === "recent" ? "recent" : "now";
      const spaceSlug = typeof o.spaceSlug === "string" ? o.spaceSlug.trim() : "";
      const query = typeof o.query === "string" ? o.query.trim() : "";
      const selectedId = typeof o.selectedId === "string" ? o.selectedId.trim() : "";
      return Router.formatRouteUrl(
        {
          kind: "work",
          tab: tab,
          spaceSlug: spaceSlug,
          query: query,
          selectedId: selectedId,
          selectedRef: null,
        },
        buildRouterContext()
      );
    }

    function projectActiveThread(route) {
      if (!route || route.kind === "assistant") {
        return { type: "assistant", id: "assistant" };
      }
      if (route.kind === "work") {
        return { type: "work", id: "work" };
      }
      if (route.kind === "delegation") {
        if (route.resolution === "not_found" || route.resolution === "ambiguous") {
          return { type: "not_found", id: "not_found" };
        }
        return {
          type: "delegation",
          id: route.delegationId || (route.ref && (route.ref.id || route.ref.decoded)) || "",
        };
      }
      return { type: "not_found", id: "not_found" };
    }

    function reconcileRoute(opts) {
      const options = opts && typeof opts === "object" ? opts : {};
      const parsed = router.getParsedRoute();
      const resolved = Router.resolveRoute(parsed, buildRouterContext());
      currentRoute = resolved;

      if (resolved.canonicalUrl && resolved.canonicalUrl !== router.getUrl()) {
        router.canonicalize(resolved.canonicalUrl);
      }

      store.activeThread = projectActiveThread(resolved);

      if (doc && resolved.documentTitle && doc.title !== resolved.documentTitle) {
        doc.title = resolved.documentTitle;
      }

      if (resolved.kind === "work" && els.wdSearchInput) {
        if (!options.fromSearchInput && els.wdSearchInput.value !== resolved.query) {
          els.wdSearchInput.value = resolved.query;
        }
      }

      syncReviewSheetFromRoute();

      if (resolved.review && resolved.review.fallbackUsed && resolved.review.rawTab) {
        const toastKey = router.getSeq() + ":" + resolved.review.rawTab;
        if (lastMissingTabToastKey !== toastKey) {
          lastMissingTabToastKey = toastKey;
          const activeTab =
            reviewTabs.find(function (t) {
              return t.id === resolved.review.tabId;
            }) || reviewTabs[0];
          const shownLabel = activeTab ? activeTab.title : "default tab";
          showToast(
            'Review tab "' + resolved.review.rawTab + '" not found — showing ' + shownLabel
          );
        }
      }

      return resolved;
    }

    function syncReviewSheetFromRoute() {
      if (!isReviewSheetOpen()) {
        editingAnchor = null;
        reviewTabs = [];
        if (els.reviewBackdrop) {
          els.reviewBackdrop.classList.remove("open");
          els.reviewBackdrop.setAttribute("aria-hidden", "true");
        }
        if (els.reviewTabs && els.reviewTabs.innerHTML) els.reviewTabs.innerHTML = "";
        if (els.reviewStage && els.reviewStage.innerHTML) els.reviewStage.innerHTML = "";
        return;
      }

      const loading = isReviewSheetLoading();
      if (currentRoute.kind === "delegation") {
        const id = currentRoute.delegationId;
        if (loading || !id) {
          reviewTabs = [];
        } else {
          const summary = findWorkJob(id);
          const detail = store.delegationDetails.get(id);
          if (!summary && !detail && store.delegationErrors.has(id)) {
            reviewTabs = [];
          } else {
            const merged = mergeWorkSummaryAndDetail(summary, detail);
            reviewTabs = buildReviewTabsForDelegation(merged || detail, summary);
          }
        }
      } else {
        const latestAssistant = store.entries
          .slice()
          .reverse()
          .find(function (e) {
            return e.role === "assistant";
          });
        reviewTabs = [
          {
            id: "tab_latest",
            title: "Latest Output",
            kind: "doc",
            path: "Assistant",
            content: latestAssistant ? latestAssistant.text : "No output to review.",
          },
        ];
      }

      if (els.reviewBackdrop) {
        els.reviewBackdrop.classList.add("open");
        els.reviewBackdrop.setAttribute("aria-hidden", "false");
      }
      renderReviewTabs();
      renderReviewStage();
      syncReviewFooter();
    }

    function hydrateActiveRouteAfterAuth() {
      if (!currentRoute) reconcileRoute();
      if (currentRoute.kind === "delegation") {
        const id = currentRoute.delegationId;
        if (id && !store.delegationDetails.has(id) && !store.delegationLoading.has(id)) {
          loadDelegationDetail(id, false);
        }
      } else if (currentRoute.kind === "work") {
        const selId = getActiveWorkSelectedId();
        if (selId) maybeFetchWorkDashboardDetail(selId);
      }
    }

    function onRouteChange(ev) {
      const fromSearchInput = Boolean(ev && ev.meta && ev.meta.fromSearchInput);
      const prevThread = store.activeThread
        ? { type: store.activeThread.type, id: store.activeThread.id }
        : null;
      const prevRouteKind = currentRoute ? currentRoute.kind : "";
      const prevDelegationId =
        currentRoute && currentRoute.kind === "delegation" ? currentRoute.delegationId : "";

      if (!fromSearchInput) {
        overlayStack.closeForRouteChange();
        editingAnchor = null;
      }

      const prevThreadChanged = function () {
        return (
          !prevThread ||
          prevThread.type !== store.activeThread.type ||
          prevThread.id !== store.activeThread.id
        );
      };
      if (!fromSearchInput) saveCurrentThreadScrollState();
      const resolved = reconcileRoute({ fromSearchInput: fromSearchInput });
      if ((prevRouteKind === "work") !== (resolved.kind === "work")) {
        const enteringWork = resolved.kind === "work";
        if (enteringWork) {
          railCollapsedBeforeWork = mobileLayout
            ? desktopRailCollapsed
            : els.app.classList.contains("rail-collapsed");
        }
        const collapse = enteringWork || railCollapsedBeforeWork;
        if (mobileLayout) desktopRailCollapsed = collapse;
        else toggleRail(collapse || (dockOpen && !panesFit()));
      }
      renderAll();
      if (prevRouteKind !== "work" && resolved.kind === "work" && !mobileLayout) {
        els.wdSearchInput?.focus();
      }
      if (!fromSearchInput && prevThreadChanged()) {
        restoreThreadScrollState(store.activeThread);
      }

      if (resolved.kind === "assistant" && (!prevThread || prevThread.type !== "assistant")) {
        syncComposerFromStore();
      }

      if (!signedOut && !fromSearchInput) {
        if (
          resolved.kind === "delegation" &&
          resolved.delegationId &&
          resolved.resolution !== "not_found" &&
          resolved.resolution !== "ambiguous"
        ) {
          const sameDelegation =
            prevRouteKind === "delegation" && prevDelegationId === resolved.delegationId;
          const alreadyLoading = store.delegationLoading.has(resolved.delegationId);
          const alreadyLoaded = store.delegationDetails.has(resolved.delegationId);
          if (!alreadyLoading && (!sameDelegation || !alreadyLoaded)) {
            loadDelegationDetail(resolved.delegationId, Boolean(alreadyLoaded));
          }
        } else if (resolved.kind === "work") {
          const selId = getActiveWorkSelectedId();
          if (selId) maybeFetchWorkDashboardDetail(selId);
        }
      }

      if (!fromSearchInput && win.innerWidth < MOBILE_BREAKPOINT) {
        toggleRail(true);
      }
    }

    currentRoute = Router.resolveRoute(router.getParsedRoute(), buildRouterContext());
    store.activeThread = projectActiveThread(currentRoute);

    function showToast(message, opts) {
      if (!els.toast || !message) return;
      const options = opts && typeof opts === "object" ? opts : {};
      const durationMs =
        typeof options.durationMs === "number" && options.durationMs > 0
          ? options.durationMs
          : 2800;
      els.toast.textContent = "";
      if (options.actionLabel && typeof options.onAction === "function") {
        const msgSpan = doc.createElement("span");
        msgSpan.textContent = message;
        const btn = doc.createElement("button");
        btn.type = "button";
        btn.className = "toast-action-btn";
        btn.textContent = options.actionLabel;
        btn.addEventListener("click", function () {
          if (toastTimer) win.clearTimeout(toastTimer);
          els.toast.classList.remove("show", "has-action");
          options.onAction();
        });
        els.toast.appendChild(msgSpan);
        els.toast.appendChild(btn);
        els.toast.classList.add("has-action");
      } else {
        els.toast.textContent = message;
        els.toast.classList.remove("has-action");
      }
      syncToastPosition();
      els.toast.classList.add("show");
      if (toastTimer) win.clearTimeout(toastTimer);
      toastTimer = win.setTimeout(function () {
        els.toast.classList.remove("show", "has-action");
      }, durationMs);
    }

    function applyTheme(theme) {
      const next = theme === "light" ? "light" : "dark";
      doc.documentElement.setAttribute("data-theme", next);
      if (els.themeLabel) els.themeLabel.textContent = next === "light" ? "Light" : "Dark";
      const metaTheme = doc.querySelector('meta[name="theme-color"]');
      if (metaTheme) metaTheme.setAttribute("content", next === "light" ? "#f9f8f6" : "#0e1013");
      try {
        win.localStorage.setItem("simplex_theme", next);
      } catch (_) {}
    }

    function initTheme() {
      let saved = "dark";
      try {
        saved = win.localStorage.getItem("simplex_theme") || "dark";
      } catch (_) {}
      applyTheme(saved);
    }

    function layoutDisplayName(mode) {
      switch (normalizeLayoutMode(mode)) {
        case "plain":
          return "Plain";
        case "calm":
          return "Calm";
        case "clauses":
          return "Clauses";
        default:
          return "CodeShape";
      }
    }

    function renderLayoutMenu() {
      if (els.layoutFollowLabel) {
        els.layoutFollowLabel.textContent =
          "Follow daemon (currently " + layoutDisplayName(store.daemonLayoutMode) + ")";
      }
      const activeChoice = store.layoutOverride || "follow";
      const items = [
        [els.layoutFollowItem, "follow"],
        [els.layoutPlainItem, "plain"],
        [els.layoutCalmItem, "calm"],
        [els.layoutCodeshapeItem, "codeshape"],
      ];
      for (let i = 0; i < items.length; i++) {
        const el = items[i][0];
        const key = items[i][1];
        if (el) el.setAttribute("aria-checked", activeChoice === key ? "true" : "false");
      }
    }

    function applyLayoutOverride(choice, skipRender) {
      const prevEffective = store.layoutMode;
      const nextEffective = setLayoutOverride(store, choice);
      try {
        if (store.layoutOverride) {
          win.localStorage.setItem("simplex_layout_override", store.layoutOverride);
        } else {
          win.localStorage.removeItem("simplex_layout_override");
        }
      } catch (_) {}
      renderLayoutMenu();
      if (!skipRender && nextEffective !== prevEffective) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        } else if (store.activeThread.type === "delegation") {
          renderDelegationStream();
        }
      }
    }

    function initLayoutPreference() {
      let saved = null;
      try {
        saved = win.localStorage.getItem("simplex_layout_override");
      } catch (_) {}
      setLayoutOverride(store, saved);
      renderLayoutMenu();
    }

    function clearReconnectCountdown() {
      if (reconnectCountdownTimer) {
        win.clearInterval(reconnectCountdownTimer);
        reconnectCountdownTimer = null;
      }
      reconnectNextAt = 0;
    }

    function updateReconnectBannerText() {
      if (!els.reconnectBanner || !els.reconnectBannerText) return;
      if (
        store.connection === "connected" ||
        (els.authGate && !els.authGate.classList.contains("hidden"))
      ) {
        els.reconnectBanner.classList.add("hidden");
        return;
      }
      els.reconnectBanner.classList.remove("hidden");
      els.reconnectBanner.classList.toggle("is-disconnected", store.connection === "disconnected");
      if (els.reconnectBannerDot) {
        els.reconnectBannerDot.className = "status-dot " + store.connection;
      }
      if (store.daemonRestarting) {
        els.reconnectBannerText.textContent = "Daemon restarting — reconnecting automatically…";
      } else if (store.connection === "reconnecting" && reconnectNextAt > Date.now()) {
        const secs = Math.max(1, Math.ceil((reconnectNextAt - Date.now()) / 1000));
        els.reconnectBannerText.textContent = "Reconnecting in " + secs + "s…";
      } else if (store.connection === "reconnecting") {
        els.reconnectBannerText.textContent = "Reconnecting…";
      } else {
        els.reconnectBannerText.textContent = "Connection lost — offline";
      }
      if (els.reconnectBannerCta) {
        els.reconnectBannerCta.textContent = "Tap to reconnect";
      }
    }

    function setConnectionStatus(status) {
      if (status !== "connected" && receivedSnapshot && !awayWork) awayWork = store.work;
      store.connection = status;
      if (status === "connected") clearReconnectCountdown();
      const label =
        status === "connected"
          ? "Connected"
          : status === "reconnecting"
            ? "Reconnecting…"
            : "Disconnected";

      if (els.railConnStatus) {
        els.railConnStatus.classList.toggle("is-connected", status === "connected");
      }
      if (els.railStatusDot) {
        els.railStatusDot.className = "status-dot " + status;
      }
      if (els.railStatusLabel) {
        els.railStatusLabel.textContent = label;
      }
      if (els.menuConnMeta) {
        els.menuConnMeta.textContent = label;
      }
      updateReconnectBannerText();
    }

    function showAuthGate(errorMsg, opts) {
      const options = opts || {};
      const isTailscaleRecovery = Boolean(options.tailscaleRecovery);
      const isCfAccessRecovery = Boolean(options.cfAccessRecovery);
      const isSsoRecovery = isTailscaleRecovery || isCfAccessRecovery;
      if (els.authGate) els.authGate.classList.remove("hidden");
      if (els.authForm) els.authForm.classList.toggle("hidden", isSsoRecovery);
      if (els.authRecovery) els.authRecovery.classList.toggle("hidden", !isSsoRecovery);
      if (els.authRetryBtn) {
        els.authRetryBtn.textContent = isCfAccessRecovery
          ? "Retry Cloudflare Access sign-in"
          : isTailscaleRecovery
            ? "Retry Tailscale sign-in"
            : "Retry connection";
      }
      if (els.authError) {
        if (errorMsg) {
          els.authError.textContent = errorMsg;
          els.authError.classList.remove("hidden");
        } else {
          els.authError.textContent = "";
          els.authError.classList.add("hidden");
        }
      }
      if (!isSsoRecovery && els.authTokenInput) {
        win.setTimeout(function () {
          els.authTokenInput.focus();
        }, 30);
      }
    }

    function hideAuthGate() {
      if (els.authGate) els.authGate.classList.add("hidden");
      if (els.authForm) els.authForm.classList.remove("hidden");
      if (els.authRecovery) els.authRecovery.classList.add("hidden");
      if (els.authError) {
        els.authError.textContent = "";
        els.authError.classList.add("hidden");
      }
    }

    function applyAuthIdentity(method, user) {
      authMethod = typeof method === "string" ? method : "";
      authUser = typeof user === "string" ? user : "";
      const isTailscale = authMethod === "tailscale";
      const isCfAccess = authMethod === "cloudflare_access";
      const isExternalSso = isTailscale || isCfAccess;
      const label = isTailscale
        ? authUser
          ? "Tailscale · " + authUser
          : "Tailscale"
        : isCfAccess
          ? authUser
            ? "Cloudflare Access · " + authUser
            : "Cloudflare Access"
          : "";
      if (els.railSignOutBtn) {
        els.railSignOutBtn.classList.toggle("hidden", isExternalSso);
      }
      if (els.signOutItem) {
        els.signOutItem.classList.toggle("hidden", isExternalSso);
      }
      if (els.railAuthBadge) {
        els.railAuthBadge.textContent = label;
        els.railAuthBadge.title = label;
        els.railAuthBadge.classList.toggle("hidden", !isExternalSso);
      }
      if (els.menuAuthIdentity) {
        els.menuAuthIdentity.textContent = label;
        els.menuAuthIdentity.title = label;
        els.menuAuthIdentity.classList.toggle("hidden", !isExternalSso);
      }
      if (els.menuAuthSep) {
        els.menuAuthSep.classList.remove("hidden");
      }
    }

    const overlayStack = createOverlayStack([
      {
        id: "selectionSideAskBtn",
        isOpen: function () {
          return Boolean(
            selectedStreamQuote ||
              (els.selectionSideAskBtn && !els.selectionSideAskBtn.classList.contains("hidden"))
          );
        },
        close: function () {
          hideSelectionSidePop();
        },
        closeOnRouteChange: true,
      },
      {
        id: "slashMenu",
        isOpen: function () {
          return Boolean(slashMatch && slashMatch.items && slashMatch.items.length > 0);
        },
        close: function () {
          hideSlashMenu();
        },
        closeOnRouteChange: true,
      },
      {
        id: "modelPicker",
        isOpen: function () {
          return Boolean(modelPickerOpen);
        },
        outsideClick: true,
        contains: function (target) {
          return Boolean(
            (els.modelPickerPopover &&
              typeof els.modelPickerPopover.contains === "function" &&
              els.modelPickerPopover.contains(target)) ||
              target === els.modelLabel
          );
        },
        close: function () {
          closeModelPicker();
        },
        closeOnRouteChange: true,
      },
      {
        id: "browserStreamMenu",
        isOpen: function () {
          return Boolean(browserState.streamMenuOpen);
        },
        outsideClick: true,
        contains: function (target) {
          return Boolean(
            (els.browserStreamModePopover &&
              typeof els.browserStreamModePopover.contains === "function" &&
              els.browserStreamModePopover.contains(target)) ||
              target === els.browserStreamModeBtn
          );
        },
        close: function () {
          browserState.streamMenuOpen = false;
          renderBrowserPanel();
        },
        closeOnRouteChange: true,
      },
      {
        id: "browserBookmarks",
        isOpen: function () {
          return Boolean(browserState.bookmarksOpen);
        },
        outsideClick: true,
        contains: function (target) {
          return Boolean(
            (els.browserBookmarksPopover &&
              typeof els.browserBookmarksPopover.contains === "function" &&
              els.browserBookmarksPopover.contains(target)) ||
              target === els.browserBookmarksBtn
          );
        },
        close: function () {
          browserState.bookmarksOpen = false;
          renderBrowserPanel();
        },
        closeOnRouteChange: true,
      },
      {
        id: "browserPicking",
        isOpen: function () {
          return Boolean(browserState.picking);
        },
        close: function () {
          browserState.picking = false;
          browserState.suppressNextMouseUp = false;
          renderBrowserOwnershipBar();
        },
        closeOnRouteChange: true,
      },
      {
        id: "artifactDrawer",
        isOpen: function () {
          return Boolean(
            els.artifactDrawerBackdrop && els.artifactDrawerBackdrop.classList.contains("open")
          );
        },
        close: function () {
          closeArtifactDrawer();
        },
      },
      {
        id: "clusterSheet",
        isOpen: function () {
          return Boolean(
            els.clusterSheetBackdrop && els.clusterSheetBackdrop.classList.contains("open")
          );
        },
        close: function () {
          closeClusterSheet();
        },
      },
      {
        id: "imageLightbox",
        isOpen: function () {
          return Boolean(
            els.imageLightboxBackdrop && els.imageLightboxBackdrop.classList.contains("open")
          );
        },
        close: function () {
          closeImageLightbox();
        },
        closeOnRouteChange: true,
      },
      {
        id: "workModal",
        isOpen: function () {
          return Boolean(els.workBackdrop && els.workBackdrop.classList.contains("open"));
        },
        close: function () {
          closeWorkModal();
        },
        closeOnRouteChange: true,
      },
      {
        id: "reviewInlineEditor",
        isOpen: function () {
          return Boolean(
            els.reviewBackdrop && els.reviewBackdrop.classList.contains("open") && editingAnchor
          );
        },
        close: function () {
          editingAnchor = null;
          renderReviewStage();
        },
      },
      {
        id: "reviewSheet",
        isOpen: function () {
          return Boolean(els.reviewBackdrop && els.reviewBackdrop.classList.contains("open"));
        },
        close: function (reason) {
          if (reason === "sign_out") {
            editingAnchor = null;
            if (els.reviewBackdrop) {
              els.reviewBackdrop.classList.remove("open");
              els.reviewBackdrop.setAttribute("aria-hidden", "true");
            }
          } else {
            closeReviewSheet();
          }
        },
      },
      {
        id: "sideMenu",
        isOpen: () => Boolean(sideMenu),
        outsideClick: true,
        contains: sideMenuContains,
        close: closeSideMenu,
        closeOnRouteChange: true,
      },
      {
        id: "moreMenu",
        isOpen: function () {
          return Boolean(els.moreMenu && els.moreMenu.classList.contains("open"));
        },
        outsideClick: true,
        preventDefault: false,
        contains: function (target) {
          return Boolean(
            (els.moreMenu &&
              typeof els.moreMenu.contains === "function" &&
              els.moreMenu.contains(target)) ||
              target === els.moreMenuBtn
          );
        },
        close: function (reason) {
          closeMenus();
          if (reason === "escape") els.moreMenuBtn?.focus();
        },
        closeOnRouteChange: true,
      },
      {
        id: "activityDrawer",
        isOpen: function () {
          return Boolean(activityDrawerOpen);
        },
        close: function () {
          closeActivityDrawer();
        },
      },
      {
        id: "mobileRail",
        isOpen: function () {
          return Boolean(
            win.innerWidth < MOBILE_BREAKPOINT &&
              els.app &&
              !els.app.classList.contains("rail-collapsed")
          );
        },
        preventDefault: false,
        close: function () {
          toggleRail(true);
        },
      },
      {
        id: "rightDock",
        isOpen: function () {
          return Boolean(dockOpen);
        },
        escapeMatch: function () {
          return Boolean(
            dockOpen &&
              (win.innerWidth < 1024 ||
                dockTheater ||
                (els.rightDock && doc.activeElement && els.rightDock.contains(doc.activeElement)))
          );
        },
        close: function () {
          closeRightDock();
        },
      },
      {
        id: "sideChatDrawer",
        isOpen: function () {
          return Boolean(store.sideChatOpen);
        },
        escapeMatch: function () {
          return win.innerWidth < MOBILE_BREAKPOINT || els.sideDock?.contains(doc.activeElement);
        },
        close: function () {
          setSideChatDrawerOpen(false);
        },
      },
    ]);

    function clearAuthProbeTimer() {
      if (authProbeTimer) {
        win.clearTimeout(authProbeTimer);
        authProbeTimer = null;
      }
      if (reconnectTimer) {
        win.clearTimeout(reconnectTimer);
        reconnectTimer = null;
      }
      if (connFsm.timer) {
        win.clearTimeout(connFsm.timer);
        connFsm.timer = null;
      }
      clearReconnectCountdown();
    }

    function resetConnectionBackoff() {
      connFsm.attempt = 0;
      store.reconnectAttempt = 0;
    }

    function isPongStale(nowMs) {
      if (store.connection !== "connected") return false;
      const last = store.lastPongAt || connFsm.lastPongMs || 0;
      if (!last) return false;
      return (nowMs || Date.now()) - last > PONG_TIMEOUT_MS;
    }

    function checkPongWatchdog(nowMs) {
      if (signedOut || store.connection !== "connected") return false;
      if (!isPongStale(nowMs)) return false;
      closeSocket(false);
      setConnectionStatus("reconnecting");
      resetConnectionBackoff();
      probeAuthAndReconnect();
      return true;
    }

    function scheduleAuthProbe(fast) {
      if (signedOut || connFsm.timer || authProbeTimer || reconnectTimer) return;
      connFsm.tag = "backoff";
      setConnectionStatus("reconnecting");
      const attempt = connFsm.attempt;
      const exp = fast
        ? 250
        : Math.min(RECONNECT_MAX_MS, RECONNECT_BASE_MS * Math.pow(1.8, attempt));
      const jitter = fast ? 1 : 0.75 + Math.random() * 0.5;
      const delay = Math.round(exp * jitter);
      connFsm.attempt = Math.min(attempt + 1, 12);
      store.reconnectAttempt = connFsm.attempt;
      const scheduledGen = connFsm.gen;
      const t = win.setTimeout(function () {
        authProbeTimer = null;
        connFsm.timer = null;
        if (signedOut || connFsm.gen !== scheduledGen) return;
        probeAuthAndReconnect();
      }, delay);
      authProbeTimer = t;
      connFsm.timer = t;
    }

    function isNavigatorOffline() {
      return Boolean(win.navigator && win.navigator.onLine === false);
    }

    function handleOffline() {
      connFsm.gen += 1;
      connFsm.tag = "offline";
      clearAuthProbeTimer();
      closeSocket(false);
      setConnectionStatus("disconnected");
    }

    async function probeAuthAndReconnect() {
      if (signedOut || authProbeInFlight) return;
      clearAuthProbeTimer();
      if (isNavigatorOffline()) {
        handleOffline();
        return;
      }
      const probeGen = ++connFsm.gen;
      connFsm.tag = "probing";
      authProbeInFlight = true;
      try {
        const resp = await win.fetch("/api/auth/check", {
          method: "GET",
          credentials: "same-origin",
        });
        // ISM-18: signing out or superseding connGen mid-probe must NEVER resurrect the session
        if (signedOut || probeGen !== connFsm.gen) return;
        if (resp.ok) {
          let authInfo = null;
          try {
            authInfo = await resp.json();
          } catch (_) {}
          if (signedOut || probeGen !== connFsm.gen) return;
          resetConnectionBackoff();
          signedOut = false;
          applyAuthIdentity(authInfo && authInfo.method, authInfo && authInfo.user);
          hideAuthGate();
          connectWebSocket();
          hydrateActiveRouteAfterAuth();
          fetchArtifacts();
          fetchPrototypes();
          loadInstalledSkills();
          return;
        }
        if (resp.status === 401) {
          resetConnectionBackoff();
          connFsm.tag = "auth_gate";
          closeSocket(false);
          setConnectionStatus("disconnected");
          if (authMethod === "tailscale") {
            showAuthGate(
              "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or refresh this page.",
              { tailscaleRecovery: true }
            );
          } else if (authMethod === "cloudflare_access") {
            showAuthGate(
              "Cloudflare Access session was denied (401). Verify Cloudflare Access sign-in or refresh this page.",
              { cfAccessRecovery: true }
            );
          } else {
            showAuthGate("Session expired. Paste your token to sign in again.");
          }
          return;
        }
        // Transient 5xx / proxy error: stay reconnecting with backoff
        scheduleAuthProbe(false);
      } catch (_) {
        if (signedOut || probeGen !== connFsm.gen) return;
        // Network unreachable / offline: stay reconnecting with backoff, do not kick to auth gate
        if (!hasConnectedOnce) {
          setConnectionStatus("reconnecting");
          showAuthGate("Unable to reach assistant daemon. Retrying automatically…", {
            tailscaleRecovery: authMethod === "tailscale",
            cfAccessRecovery: authMethod === "cloudflare_access",
          });
        }
        scheduleAuthProbe(false);
      } finally {
        authProbeInFlight = false;
      }
    }

    async function apiFetch(path, options) {
      const init = Object.assign({ credentials: "same-origin" }, options || {});
      const resp = await win.fetch(path, init);
      if (resp.status === 401) {
        closeSocket(false);
        clearAuthProbeTimer();
        setConnectionStatus("disconnected");
        if (authMethod === "tailscale") {
          showAuthGate(
            "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or retry.",
            { tailscaleRecovery: true }
          );
        } else if (authMethod === "cloudflare_access") {
          showAuthGate(
            "Cloudflare Access session was denied (401). Verify Cloudflare Access sign-in or retry.",
            { cfAccessRecovery: true }
          );
        } else {
          showAuthGate("Session expired. Paste your token to sign in again.");
        }
      }
      return resp;
    }

    async function submitTokenAuth(token) {
      const clean = String(token || "").trim();
      if (!clean) {
        showAuthGate("Please enter a session token.");
        return false;
      }
      if (els.authSubmitBtn) els.authSubmitBtn.disabled = true;
      try {
        const resp = await win.fetch("/api/auth", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: clean }),
        });
        if (resp.ok) {
          signedOut = false;
          applyAuthIdentity("cookie", "");
          if (els.authTokenInput) els.authTokenInput.value = "";
          hideAuthGate();
          connectWebSocket();
          hydrateActiveRouteAfterAuth();
          loadInstalledSkills();
          return true;
        }
        let errText = "Invalid or expired token.";
        try {
          const body = await resp.json();
          if (body && body.message) {
            errText = body.message;
          } else if (body && body.error === "rate_limited") {
            errText = "Too many attempts — wait a moment and try again.";
          } else if (body && body.error === "unauthorized") {
            errText = "Invalid or expired token.";
          } else if (body && body.error) {
            errText = body.error;
          }
        } catch (_) {}
        showAuthGate(errText);
        return false;
      } catch (_) {
        showAuthGate("Unable to reach assistant daemon.");
        return false;
      } finally {
        if (els.authSubmitBtn) els.authSubmitBtn.disabled = false;
      }
    }

    async function checkAuthAndBoot(preExtractedHashToken) {
      const hashToken =
        preExtractedHashToken && preExtractedHashToken.found
          ? preExtractedHashToken
          : extractAndClearHashToken(win);
      if (hashToken.found) {
        await submitTokenAuth(hashToken.token);
        return;
      }

      const bootGen = ++connFsm.gen;
      connFsm.tag = "probing";
      try {
        const resp = await win.fetch("/api/auth/check", {
          method: "GET",
          credentials: "same-origin",
        });
        if (signedOut || bootGen !== connFsm.gen) return;
        if (resp.ok) {
          let authInfo = null;
          try {
            authInfo = await resp.json();
          } catch (_) {}
          if (signedOut || bootGen !== connFsm.gen) return;
          signedOut = false;
          resetConnectionBackoff();
          applyAuthIdentity(authInfo && authInfo.method, authInfo && authInfo.user);
          hideAuthGate();
          connectWebSocket();
          hydrateActiveRouteAfterAuth();
          fetchArtifacts();
          fetchPrototypes();
          loadInstalledSkills();
          return;
        }
        if (resp.status === 401) {
          setConnectionStatus("disconnected");
          if (authMethod === "tailscale") {
            showAuthGate(
              "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or retry.",
              { tailscaleRecovery: true }
            );
          } else if (authMethod === "cloudflare_access") {
            showAuthGate(
              "Cloudflare Access session was denied (401). Verify Cloudflare Access sign-in or retry.",
              { cfAccessRecovery: true }
            );
          } else {
            showAuthGate("");
          }
          return;
        }
        setConnectionStatus("reconnecting");
        showAuthGate("Unable to verify session (" + resp.status + "). Retrying…");
        scheduleAuthProbe(false);
      } catch (_) {
        setConnectionStatus("reconnecting");
        showAuthGate("Unable to reach assistant daemon. Retrying…");
        scheduleAuthProbe(false);
      }
    }

    async function signOut() {
      if (authMethod === "tailscale") {
        showToast("Authentication is managed by Tailscale Serve.");
        return;
      }
      if (authMethod === "cloudflare_access") {
        showToast("Authentication is managed by Cloudflare Access.");
        return;
      }
      let resp;
      try {
        resp = await win.fetch("/api/logout", {
          method: "POST",
          credentials: "same-origin",
        });
      } catch (_) {
        showToast("Sign out failed — daemon unreachable.");
        return;
      }
      if (!resp || (!resp.ok && resp.status !== 401)) {
        showToast("Sign out failed (" + (resp ? resp.status : "error") + ").");
        return;
      }

      signedOut = true;
      connFsm.gen += 1;
      connFsm.tag = "signed_out";
      resetConnectionBackoff();
      applyAuthIdentity("", "");
      clearAuthProbeTimer();
      closeSocket(false);
      cancelPendingDraftSync();
      setConnectionStatus("disconnected");
      // ISM-18: Tear down Terminal WS, Live Browser WS, ADE timers, and all overlays
      if (win && win.SimplexTerminal && typeof win.SimplexTerminal.deactivate === "function") {
        try {
          win.SimplexTerminal.deactivate();
        } catch (_) {}
      }
      try {
        unmountBrowserLens();
      } catch (_) {}
      if (ade && typeof ade.destroy === "function") {
        try {
          ade.destroy();
        } catch (_) {}
      }
      overlayStack.closeAll("sign_out");

      // Clear all private in-memory drafts, notes, previews, and transcript state
      store.entries = [];
      store.entryById.clear();
      store.transcriptHasMore = false;
      store.transcriptOldestCursor = null;
      store.transcriptLoadingEarlier = false;
      store.transcriptGeneration = (store.transcriptGeneration || 0) + 1;
      store.pendingSubmissions.clear();
      store.failedSubmissions = [];
      store.installedSkills = [];
      delegationFetchGen.clear();
      store.delegationDetails.clear();
      store.delegationLoading.clear();
      store.delegationErrors.clear();
      store.wdReplyDrafts.clear();
      store.approvalNotes.clear();
      decisions.clear();
      submitting.clear();
      answered.clear();
      awayWork = null;
      receivedSnapshot = false;
      store.awayChanges = [];
      closeActivityDrawer();
      renderAmbientPill();
      ghostTimers.forEach(function (timer) {
        win.clearTimeout(timer);
      });
      ghostTimers.clear();
      store.ghostResolutions.clear();
      store.reviewNotes = [];
      store.openDisclosures.clear();
      store.draft = {
        syncState: "clean",
        text: "",
        cursor: 0,
        rev: 0,
        server_text: "",
        server_rev: 0,
        origin_client_id: "",
        origin_label: "",
        dirty: false,
        inflight: null,
        conflict: false,
        conflict_info: null,
      };
      store.work = normalizeWork(null);
      if (els.composerInput) {
        els.composerInput.value = "";
        autoResizeComposer();
      }
      clearPendingAttachments();
      closeImageLightbox();
      router.navigate("/", { replace: true, force: true });
      reconcileRoute();
      renderAll({ forceRebuild: true });
      showAuthGate("");
      showToast("Signed out");
    }

    function wsUrl() {
      const proto = win.location.protocol === "https:" ? "wss:" : "ws:";
      const isMobile =
        win.innerWidth < MOBILE_BREAKPOINT ||
        /iPhone|iPad|iPod|Android|Mobile/i.test((win.navigator && win.navigator.userAgent) || "");
      const kind = isMobile ? "web_mobile" : "web_desktop";
      const label = isMobile ? "Phone" : "Desktop Web";
      return (
        proto +
        "//" +
        win.location.host +
        "/ws?surface_kind=" +
        encodeURIComponent(kind) +
        "&surface_label=" +
        encodeURIComponent(label)
      );
    }

    function sendOp(payload) {
      if (isNavigatorOffline()) {
        if (ws || store.connection !== "disconnected") handleOffline();
        return false;
      }
      if (!ws || ws.readyState !== 1) return false;
      try {
        ws.send(JSON.stringify(payload));
        return true;
      } catch (_) {
        return false;
      }
    }

    function closeSocket(allowReconnect) {
      store.pendingScratchStart = false;
      if (reconnectTimer) {
        win.clearTimeout(reconnectTimer);
        reconnectTimer = null;
      }
      if (authProbeTimer) {
        win.clearTimeout(authProbeTimer);
        authProbeTimer = null;
      }
      if (connFsm.timer) {
        win.clearTimeout(connFsm.timer);
        connFsm.timer = null;
      }
      // ISM-18: always clear countdown timer when closing socket so it never leaks
      clearReconnectCountdown();
      if (pingTimer) {
        win.clearInterval(pingTimer);
        pingTimer = null;
      }
      if (ws) {
        const old = ws;
        ws = null;
        if (!allowReconnect) {
          old.onopen = null;
          old.onmessage = null;
          old.onclose = null;
          old.onerror = null;
        }
        try {
          old.close();
        } catch (_) {}
      }
    }

    function scheduleReconnect(fast) {
      if (signedOut || connFsm.timer || reconnectTimer || authProbeTimer) return;
      connFsm.tag = "backoff";
      setConnectionStatus("reconnecting");
      const attempt = connFsm.attempt;
      const exp = fast
        ? 150
        : Math.min(RECONNECT_MAX_MS, RECONNECT_BASE_MS * Math.pow(1.8, attempt));
      const jitter = fast ? 1 : 0.75 + Math.random() * 0.5;
      const delay = Math.round(exp * jitter);
      connFsm.attempt = Math.min(attempt + 1, 12);
      store.reconnectAttempt = connFsm.attempt;
      clearReconnectCountdown();
      reconnectNextAt = Date.now() + delay;
      updateReconnectBannerText();
      reconnectCountdownTimer = win.setInterval(updateReconnectBannerText, 500);
      const scheduledGen = connFsm.gen;
      const t = win.setTimeout(function () {
        reconnectTimer = null;
        connFsm.timer = null;
        clearReconnectCountdown();
        if (signedOut || connFsm.gen !== scheduledGen) return;
        connectWebSocket();
      }, delay);
      reconnectTimer = t;
      connFsm.timer = t;
    }

    function connectWebSocket() {
      if (signedOut) return;
      clearAuthProbeTimer();
      if (isNavigatorOffline()) {
        handleOffline();
        return;
      }
      closeSocket(false);
      const sockGen = ++connFsm.gen;
      connFsm.tag = "connecting";
      setConnectionStatus(hasConnectedOnce ? "reconnecting" : "disconnected");

      let socket;
      try {
        socket = new win.WebSocket(wsUrl());
      } catch (_) {
        scheduleAuthProbe(false);
        return;
      }
      ws = socket;

      socket.onopen = function () {
        if (ws !== socket || signedOut || connFsm.gen !== sockGen) return;
        const isReconnect = hasConnectedOnce;
        currentSocketIsReconnect = isReconnect;
        hasConnectedOnce = true;
        resetConnectionBackoff();
        connFsm.tag = "connected";
        const now = Date.now();
        store.lastPongAt = now;
        connFsm.lastPongMs = now;
        setConnectionStatus("connected");
        if (isReconnect) {
          loadInstalledSkills();
        }

        if (pingTimer) win.clearInterval(pingTimer);
        pingTimer = win.setInterval(function () {
          if (ws !== socket || signedOut || connFsm.gen !== sockGen) return;
          if (checkPongWatchdog(Date.now())) return;
          sendOp({ op: "ping" });
        }, PING_INTERVAL_MS);
      };

      socket.onmessage = function (ev) {
        if (ws !== socket) return;
        let msg;
        try {
          msg = JSON.parse(ev.data);
        } catch (_) {
          return;
        }
        handleIncomingEvent(msg);
      };

      socket.onerror = function () {};

      socket.onclose = function (ev) {
        if (ws !== socket) return;
        store.pendingScratchStart = false;
        ws = null;
        if (pingTimer) {
          win.clearInterval(pingTimer);
          pingTimer = null;
        }
        if (signedOut) {
          setConnectionStatus("disconnected");
          return;
        }
        if (isNavigatorOffline()) {
          handleOffline();
          return;
        }
        if (ev && (ev.code === 1008 || ev.code === 4401 || ev.code === 4001)) {
          probeAuthAndReconnect();
          return;
        }
        const isServiceRestart = Boolean((ev && ev.code === 1012) || store.daemonRestarting);
        if (isServiceRestart) {
          store.reconnectAttempt = 0;
          scheduleReconnect(true);
          return;
        }
        // Abnormal close: probe /api/auth/check with backoff to distinguish offline vs 401 vs ok
        scheduleAuthProbe(false);
      };
    }

    function showReturnSummary() {
      if (!awayWork || doc.visibilityState === "hidden") return;
      const before = new Map(
        awayWork.jobs.map(function (job) {
          return [job.id, job.state];
        })
      );
      awayWork = null;
      const changes = store.work.jobs.filter(function (job) {
        return before.get(job.id) !== job.state;
      });
      if (!changes.length) return;
      const existingById = new Map(
        store.awayChanges.map(function (c) {
          return [c.id, c];
        })
      );
      for (const job of changes) {
        existingById.set(job.id, {
          id: job.id,
          title: humanizeJobTitle(job.title || "Background task", 80),
          state: job.state,
          displayState: jobDisplayState(job),
          fromState: before.get(job.id) || "",
          tsMs: job.updated_at_ms || Date.now(),
          job: job,
        });
      }
      store.awayChanges = Array.from(existingById.values());
      renderAmbientPill();
      if (activityDrawerOpen) renderActivityDrawer();
    }

    function clearAwayChanges(singleJobId) {
      if (singleJobId) {
        store.awayChanges = store.awayChanges.filter(function (c) {
          return c.id !== singleJobId;
        });
      } else {
        store.awayChanges = [];
      }
      renderAmbientPill();
      if (activityDrawerOpen) renderActivityDrawer();
    }

    function computeAmbientPillModel() {
      const w = store.work || normalizeWork(null);
      const needsCount = (w.needs_you || []).length;
      const workingCount =
        (w.active || []).length +
        (w.waiting || []).filter(function (j) {
          return (j.state || j.own_state) !== "scheduled";
        }).length;
      const readyCount = (w.recent || []).filter(function (j) {
        return j.state === "ready";
      }).length;
      const failedCount = (w.recent || []).filter(function (j) {
        return !isJobCancelled(j) && (j.state === "failed" || j.state === "delivery_blocked");
      }).length;
      const awayCount = (store.awayChanges || []).length;

      if (needsCount > 0) {
        const text =
          workingCount > 0
            ? needsCount + " needs you · " + workingCount + " working"
            : needsCount + " needs you";
        return { visible: true, tone: "needs", text: text };
      }
      if (awayCount > 0) {
        const text = awayCount === 1 ? "1 update while away" : awayCount + " updates while away";
        return { visible: true, tone: "away", text: text };
      }
      if (failedCount > 0 && workingCount > 0) {
        return {
          visible: true,
          tone: "failed",
          text: failedCount + " failed · " + workingCount + " working",
        };
      }
      if (workingCount > 0 && readyCount > 0) {
        return {
          visible: true,
          tone: "working",
          text: workingCount + " working · " + readyCount + " ready",
        };
      }
      if (workingCount > 0) {
        return { visible: true, tone: "working", text: workingCount + " working" };
      }
      if (readyCount > 0) {
        return { visible: true, tone: "ready", text: readyCount + " ready" };
      }
      if (failedCount > 0) {
        return { visible: true, tone: "failed", text: failedCount + " failed" };
      }
      return { visible: false, tone: "idle", text: "" };
    }

    function renderAmbientPill() {
      if (!els.ambientPill) return;
      const model = computeAmbientPillModel();
      if (!model.visible) {
        els.ambientPill.className = "ambient-pill hidden";
        refreshMenuShortcuts();
        els.ambientPill.setAttribute("aria-expanded", "false");
        if (els.ambientPillText) els.ambientPillText.textContent = "";
        return;
      }
      els.ambientPill.className = "ambient-pill tone-" + model.tone;
      refreshMenuShortcuts();
      els.ambientPill.setAttribute("aria-expanded", activityDrawerOpen ? "true" : "false");
      if (els.ambientPillText && els.ambientPillText.textContent !== model.text) {
        els.ambientPillText.textContent = model.text;
      }
    }

    function initInlineWorkStepsPreference() {
      try {
        const saved = win.localStorage
          ? win.localStorage.getItem("simplex_inline_work_steps")
          : null;
        if (saved === "1" || saved === "true") {
          store.showInlineWorkSteps = true;
        }
      } catch (_) {}
      renderInlineWorkStepsMenu();
    }

    function renderInlineWorkStepsMenu() {
      if (!els.inlineWorkStepsItem) return;
      els.inlineWorkStepsItem.setAttribute(
        "aria-checked",
        store.showInlineWorkSteps ? "true" : "false"
      );
    }

    function toggleInlineWorkSteps() {
      store.showInlineWorkSteps = !store.showInlineWorkSteps;
      try {
        if (win.localStorage) {
          win.localStorage.setItem(
            "simplex_inline_work_steps",
            store.showInlineWorkSteps ? "1" : "0"
          );
        }
      } catch (_) {}
      renderInlineWorkStepsMenu();
      if (store.activeThread.type === "assistant") {
        renderAssistantStream(false, { forceRebuild: true });
      }
    }

    function openActivityDrawer(mode, opts) {
      const options = opts || {};
      activityDrawerOpen = true;
      activityDrawerMode = mode === "turn" ? "turn" : "activity";
      activityDrawerEntryId = options.entryId != null ? String(options.entryId) : null;
      if (els.app) els.app.classList.add("drawer-open");
      if (els.activityDrawer) {
        els.activityDrawer.setAttribute("aria-hidden", "false");
        els.activityDrawer.inert = false;
        if (typeof els.activityDrawer.removeAttribute === "function")
          els.activityDrawer.removeAttribute("inert");
      }
      if (els.activityDrawerBackdrop)
        els.activityDrawerBackdrop.setAttribute("aria-hidden", "false");
      renderAmbientPill();
      renderActivityDrawer();
    }

    function closeActivityDrawer() {
      if (!activityDrawerOpen) return;
      activityDrawerOpen = false;
      if (els.app) els.app.classList.remove("drawer-open");
      if (els.activityDrawer) {
        els.activityDrawer.setAttribute("aria-hidden", "true");
        els.activityDrawer.inert = true;
        els.activityDrawer.setAttribute("inert", "");
      }
      if (els.activityDrawerBackdrop)
        els.activityDrawerBackdrop.setAttribute("aria-hidden", "true");
      renderAmbientPill();
    }

    function renderActivityDrawer() {
      if (!els.activityDrawerBody) return;
      if (!activityDrawerOpen) return;

      const hasAway = (store.awayChanges || []).length > 0;
      if (activityDrawerMode === "turn" && activityDrawerEntryId != null) {
        const telemetry = latestTurnTelemetry.get(activityDrawerEntryId);
        if (els.activityDrawerTitle) els.activityDrawerTitle.textContent = "Inspect work";
        if (els.activityDrawerBackBtn) els.activityDrawerBackBtn.classList.remove("hidden");
        if (els.activityDrawerMarkReadBtn) els.activityDrawerMarkReadBtn.classList.add("hidden");

        if (!telemetry) {
          if (els.activityDrawerSubtitle) els.activityDrawerSubtitle.classList.add("hidden");
          els.activityDrawerBody.innerHTML =
            '<div class="drawer-empty">No engineering telemetry recorded for this reply.</div>';
          return;
        }

        const stepCount = telemetry.tools.length;
        const errCount = telemetry.tools.filter(function (t) {
          return normalizeToolState(t.tool_card && t.tool_card.state) === "error";
        }).length;
        const stripParts = [];
        if (telemetry.durationText) stripParts.push(telemetry.durationText);
        if (stepCount > 0) stripParts.push(stepCount + (stepCount === 1 ? " step" : " steps"));
        if (stepCount > 0) stripParts.push(errCount + (errCount === 1 ? " error" : " errors"));
        if (telemetry.reasoning.length > 0 && stripParts.length === 0)
          stripParts.push("Reasoning trace");

        if (els.activityDrawerSubtitle) {
          els.activityDrawerSubtitle.textContent = stripParts.join(" · ");
          els.activityDrawerSubtitle.classList.toggle("hidden", stripParts.length === 0);
        }

        const sections = [];
        if (stripParts.length > 0) {
          sections.push(
            '<div class="drawer-telemetry-strip">' + escapeHtml(stripParts.join(" · ")) + "</div>"
          );
        }

        if (telemetry.delegationIds && telemetry.delegationIds.length > 0) {
          const provRows = telemetry.delegationIds
            .map(function (did) {
              const job = findWorkJob(did);
              const numMatch = /^dlg_(\d+)$/.exec(did);
              const rawTag = numMatch ? "Task #" + numMatch[1] + " (" + did + ")" : did;
              const title = job ? humanizeJobTitle(job.title || did, 72) : did;
              const metaBits = [rawTag];
              if (job) {
                const slug = resolveJobSpaceSlug(job, store.spaces);
                if (slug) metaBits.push(slug);
                if (job.model_name)
                  metaBits.push(
                    job.model_name + (job.reasoning_effort ? " (" + job.reasoning_effort + ")" : "")
                  );
                if (job.isolation) metaBits.push(job.isolation);
              }
              return (
                '<button type="button" class="drawer-item" data-action="drawer-open-delegation" data-delegation-id="' +
                escapeHtml(did) +
                '">' +
                '<div class="drawer-item-top">' +
                '<span class="' +
                (job ? dotClassForState(job.state, job) : "dot") +
                '" aria-hidden="true"></span>' +
                '<span class="drawer-item-title">' +
                escapeHtml(title) +
                "</span>" +
                "</div>" +
                '<div class="drawer-item-meta"><span>' +
                escapeHtml(metaBits.join(" · ")) +
                "</span><span>Open ›</span></div>" +
                "</button>"
              );
            })
            .join("");
          sections.push(
            '<div class="drawer-section">' +
              '<div class="drawer-section-head"><span class="drawer-section-title">System provenance</span></div>' +
              provRows +
              "</div>"
          );
        }

        if (telemetry.reasoning && telemetry.reasoning.length > 0) {
          const reasonHtml = telemetry.reasoning
            .map(function (r) {
              return (
                '<div class="drawer-reasoning-block prose">' +
                renderProseMarkdown(r.text || "") +
                "</div>"
              );
            })
            .join("");
          sections.push(
            '<div class="drawer-section">' +
              '<div class="drawer-section-head"><span class="drawer-section-title">Reasoning</span></div>' +
              reasonHtml +
              "</div>"
          );
        }

        if (telemetry.tools && telemetry.tools.length > 0) {
          const toolsHtml = telemetry.tools
            .map(function (t) {
              return '<div class="entry-tool">' + buildToolCardHtml(t) + "</div>";
            })
            .join("");
          sections.push(
            '<div class="drawer-section">' +
              '<div class="drawer-section-head"><span class="drawer-section-title">Tool steps</span></div>' +
              '<div class="drawer-tool-list">' +
              toolsHtml +
              "</div>" +
              "</div>"
          );
        }

        els.activityDrawerBody.innerHTML =
          sections.join("") || '<div class="drawer-empty">No extra telemetry for this turn.</div>';
        return;
      }

      if (els.activityDrawerTitle) els.activityDrawerTitle.textContent = "Activity";
      if (els.activityDrawerBackBtn) els.activityDrawerBackBtn.classList.add("hidden");
      if (els.activityDrawerMarkReadBtn)
        els.activityDrawerMarkReadBtn.classList.toggle("hidden", !hasAway);

      const w = store.work || normalizeWork(null);
      const needs = w.needs_you || [];
      const active = (w.active || []).concat(
        (w.waiting || []).filter(function (j) {
          return (j.state || j.own_state) !== "scheduled";
        })
      );
      const ready = (w.recent || []).filter(function (j) {
        return j.state === "ready";
      });
      const failed = (w.recent || []).filter(function (j) {
        return !isJobCancelled(j) && (j.state === "failed" || j.state === "delivery_blocked");
      });

      const subBits = [];
      if (needs.length) subBits.push(needs.length + " needs you");
      if (active.length) subBits.push(active.length + " working");
      if (ready.length) subBits.push(ready.length + " ready");
      if (els.activityDrawerSubtitle) {
        els.activityDrawerSubtitle.textContent = subBits.join(" · ");
        els.activityDrawerSubtitle.classList.toggle("hidden", subBits.length === 0);
      }

      const sections = [];

      if (needs.length > 0) {
        const itemsHtml = needs
          .map(function (job) {
            const title = humanizeJobTitle(job.title || "Decision required", 88);
            const q = String(job.blocker_text || job.blocker || "Waiting for your input").trim();
            const numMatch = /^dlg_(\d+)$/.exec(job.id);
            const metaLeft =
              resolveJobSpaceSlug(job, store.spaces) + (numMatch ? " · #" + numMatch[1] : "");
            return (
              '<button type="button" class="drawer-item" data-action="drawer-open-delegation" data-delegation-id="' +
              escapeHtml(job.id) +
              '">' +
              '<div class="drawer-item-top">' +
              '<span class="dot amber" aria-hidden="true"></span>' +
              '<span class="drawer-item-title">' +
              escapeHtml(title) +
              "</span>" +
              "</div>" +
              '<div class="drawer-item-snippet">' +
              escapeHtml(q) +
              "</div>" +
              '<div class="drawer-item-meta"><span>' +
              escapeHtml(metaLeft) +
              "</span><span>Answer ›</span></div>" +
              "</button>"
            );
          })
          .join("");
        sections.push(
          '<div class="drawer-section" data-drawer-section="needs">' +
            '<div class="drawer-section-head"><span class="drawer-section-title is-needs">Needs decision</span></div>' +
            itemsHtml +
            "</div>"
        );
      }

      if (hasAway) {
        const awayHtml = store.awayChanges
          .map(function (item) {
            const liveJob = findWorkJob(item.id) || item.job || { state: item.state };
            const stLabel = stateLabel(liveJob.state || item.state, liveJob);
            const capLabel = stLabel
              ? stLabel.charAt(0).toUpperCase() + stLabel.slice(1)
              : "Updated";
            const age = formatRelativeAge(item.tsMs);
            return (
              '<button type="button" class="drawer-item" data-action="drawer-open-away" data-delegation-id="' +
              escapeHtml(item.id) +
              '">' +
              '<div class="drawer-item-top">' +
              '<span class="' +
              dotClassForState(liveJob.state || item.state, liveJob) +
              '" aria-hidden="true"></span>' +
              '<span class="drawer-item-title">' +
              escapeHtml(humanizeJobTitle(item.title || liveJob.title || "Background task", 92)) +
              "</span>" +
              "</div>" +
              '<div class="drawer-item-meta"><span>' +
              escapeHtml(capLabel + (age ? " · " + age : "")) +
              "</span><span>Open ›</span></div>" +
              "</button>"
            );
          })
          .join("");
        sections.push(
          '<div class="drawer-section" data-drawer-section="away">' +
            '<div class="drawer-section-head">' +
            '<span class="drawer-section-title">Since you were away</span>' +
            "</div>" +
            awayHtml +
            "</div>"
        );
      }

      if (active.length > 0) {
        const workingHtml = active
          .map(function (job) {
            const title = humanizeJobTitle(job.title || "Background task", 88);
            const progress = humanizeProgressText(job.progress || "") || stateLabel(job.state, job);
            const age = formatRelativeAge(job.updated_at_ms);
            const numMatch = /^dlg_(\d+)$/.exec(job.id);
            const metaLeft =
              resolveJobSpaceSlug(job, store.spaces) + (numMatch ? " · #" + numMatch[1] : "");
            return (
              '<button type="button" class="drawer-item" data-action="drawer-open-delegation" data-delegation-id="' +
              escapeHtml(job.id) +
              '">' +
              '<div class="drawer-item-top">' +
              '<span class="' +
              dotClassForState(job.state, job) +
              '" aria-hidden="true"></span>' +
              '<span class="drawer-item-title">' +
              escapeHtml(title) +
              "</span>" +
              "</div>" +
              (progress
                ? '<div class="drawer-item-snippet">' + escapeHtml(progress) + "</div>"
                : "") +
              '<div class="drawer-item-meta"><span>' +
              escapeHtml(metaLeft + (age ? " · " + age : "")) +
              "</span><span>Open ›</span></div>" +
              "</button>"
            );
          })
          .join("");
        sections.push(
          '<div class="drawer-section" data-drawer-section="working">' +
            '<div class="drawer-section-head"><span class="drawer-section-title">Working now</span></div>' +
            workingHtml +
            "</div>"
        );
      }

      if (failed.length > 0) {
        const failedHtml = failed
          .slice(0, 5)
          .map(function (job) {
            const title = humanizeJobTitle(job.title || "Background task", 88);
            const err = String(job.error || job.outcome || "Failed")
              .replace(/\s+/g, " ")
              .trim();
            return (
              '<button type="button" class="drawer-item" data-action="drawer-open-delegation" data-delegation-id="' +
              escapeHtml(job.id) +
              '">' +
              '<div class="drawer-item-top">' +
              '<span class="' +
              dotClassForState(job.state, job) +
              '" aria-hidden="true"></span>' +
              '<span class="drawer-item-title">' +
              escapeHtml(title) +
              "</span>" +
              "</div>" +
              '<div class="drawer-item-snippet">' +
              escapeHtml(err.slice(0, 120)) +
              "</div>" +
              '<div class="drawer-item-meta"><span>' +
              escapeHtml(resolveJobSpaceSlug(job, store.spaces)) +
              "</span><span>Inspect ›</span></div>" +
              "</button>"
            );
          })
          .join("");
        sections.push(
          '<div class="drawer-section" data-drawer-section="failed">' +
            '<div class="drawer-section-head"><span class="drawer-section-title">Needs attention</span></div>' +
            failedHtml +
            "</div>"
        );
      }

      if (ready.length > 0) {
        const readyHtml = ready
          .slice(0, 8)
          .map(function (job) {
            const title = humanizeJobTitle(job.title || "Background task", 88);
            const snippet = String(job.outcome || "")
              .replace(/\s+/g, " ")
              .trim();
            const age = formatRelativeAge(job.updated_at_ms);
            return (
              '<button type="button" class="drawer-item" data-action="drawer-open-delegation" data-delegation-id="' +
              escapeHtml(job.id) +
              '">' +
              '<div class="drawer-item-top">' +
              '<span class="dot live" aria-hidden="true"></span>' +
              '<span class="drawer-item-title">' +
              escapeHtml(title) +
              "</span>" +
              "</div>" +
              (snippet
                ? '<div class="drawer-item-snippet">' + escapeHtml(snippet.slice(0, 120)) + "</div>"
                : "") +
              '<div class="drawer-item-meta"><span>' +
              escapeHtml(resolveJobSpaceSlug(job, store.spaces) + (age ? " · " + age : "")) +
              "</span><span>Review ›</span></div>" +
              "</button>"
            );
          })
          .join("");
        sections.push(
          '<div class="drawer-section" data-drawer-section="ready">' +
            '<div class="drawer-section-head"><span class="drawer-section-title">Ready to review</span></div>' +
            readyHtml +
            "</div>"
        );
      }

      if (sections.length === 0) {
        els.activityDrawerBody.innerHTML =
          '<div class="drawer-empty">All quiet. No active or unseen background work.</div>';
      } else {
        els.activityDrawerBody.innerHTML = sections.join("");
      }
    }

    function handleIncomingEvent(msg) {
      const previousWork = store.work;
      const follow =
        store.activeThread.type === "assistant" &&
        (msg?.type === "snapshot" || msg?.type === "work_update") &&
        isFollowingBottom();
      const anchor =
        msg?.type === "snapshot" && currentSocketIsReconnect ? readingPosition() : null;
      const hadDraftConflict = store.draft.conflict;
      const res = applyServerEvent(store, msg, { isReconnect: currentSocketIsReconnect });
      const changed = res.changed || [];

      if (changed.includes("daemon_restarting")) {
        setConnectionStatus("reconnecting");
      }
      if (msg && msg.type === "pong") {
        connFsm.lastPongMs = store.lastPongAt;
      }
      if (res.draftNeedsFlush) {
        flushDraftSync();
      } else if (
        draftPendingFlush &&
        !store.draft.inflight &&
        store.draft.dirty &&
        !store.draft.conflict
      ) {
        flushDraftSync();
      }
      // A matching remote draft or acknowledgement can clear a conflict without changing the text.
      if (
        hadDraftConflict !== store.draft.conflict ||
        changed.includes("draft_conflict") ||
        changed.includes("draft") ||
        changed.includes("snapshot")
      ) {
        renderDraftConflictBar();
      }

      if (changed.includes("meta")) {
        renderComposerMeta();
        if (modelPickerOpen) renderModelPicker();
      }
      if (changed.includes("layout_meta")) renderLayoutMenu();
      if (changed.includes("turn")) {
        renderComposerControls();
        renderConnectionTurnIndicator();
      }
      if (
        ade &&
        (changed.includes("turn") ||
          changed.includes("work") ||
          changed.includes("meta") ||
          changed.includes("entries") ||
          changed.includes("snapshot"))
      ) {
        ade.onRender();
      }
      if (changed.includes("deepen")) renderDeepenControls();
      if (changed.includes("draft") && store.activeThread.type === "assistant") {
        syncComposerFromStore();
      }
      if (changed.includes("work")) {
        const prevSelectedId = getActiveWorkSelectedId();
        const prevResolvedDelegationId =
          currentRoute && currentRoute.kind === "delegation" ? currentRoute.delegationId : "";
        if (changed.includes("snapshot")) {
          receivedSnapshot = true;
          showReturnSummary();
        }
        reconcileRoute();
        const activeIds = new Set(
          previousWork.active.map(function (job) {
            return job.id;
          })
        );
        const completed = store.work.recent.filter(function (job) {
          return job.state === "ready" && activeIds.has(job.id);
        });
        if (res.resolution && res.resolution.is_remote) {
          recordGhostResolution(res.resolution);
        }
        const pending = new Set(
          store.work.needs_you.map(function (job) {
            return job.id;
          })
        );
        for (const id of answered.keys()) if (!pending.has(id)) answered.delete(id);
        for (const id of decisions.keys()) if (!pending.has(id)) decisions.delete(id);
        renderRail();
        for (const job of completed) {
          const row = els.rail?.querySelector(
            '[data-rail-key="job:' + escapeSelector(job.id) + '"]'
          );
          if (row) row.classList.add("just-finished");
        }
        renderAmbientPill();
        if (activityDrawerOpen) renderActivityDrawer();
        if (store.activeThread.type === "work") {
          renderHeader();
          renderWorkDashboard();
          const nextSelectedId = getActiveWorkSelectedId();
          if (nextSelectedId) {
            if (nextSelectedId !== prevSelectedId) {
              maybeFetchWorkDashboardDetail(nextSelectedId);
            } else {
              const selectedUpdated = Boolean(
                res.updatedDelegationIds && res.updatedDelegationIds.includes(nextSelectedId)
              );
              if (selectedUpdated || changed.includes("snapshot")) {
                maybeFetchWorkDashboardDetail(nextSelectedId, { onWorkUpdate: true });
              }
            }
          }
        } else if (store.activeThread.type === "assistant") {
          renderSurfacedNeedsYou();
          if (follow && !changed.includes("snapshot")) scrollToBottom(false);
        } else if (store.activeThread.type === "not_found") {
          renderWorkDashboard();
          renderHeader();
          renderRouteRecoveryView();
        } else if (
          changed.includes("snapshot") ||
          (currentRoute &&
            currentRoute.kind === "delegation" &&
            currentRoute.delegationId &&
            currentRoute.delegationId !== prevResolvedDelegationId) ||
          (res.updatedDelegationIds && res.updatedDelegationIds.includes(store.activeThread.id))
        ) {
          renderHeader();
          renderDelegationStream();
          renderComposerMeta();
          if (store.activeThread.id && !store.delegationLoading.has(store.activeThread.id)) {
            loadDelegationDetail(store.activeThread.id, true);
          }
        }
        if (isReviewSheetOpen()) {
          syncReviewSheetFromRoute();
        }
      }
      if (changed.includes("entries_clear")) {
        store.unreadDividerEntryId = null;
        store.unreadNewCount = 0;
        updateJumpLatestPill();
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        }
      } else if (changed.includes("entries") || changed.includes("snapshot")) {
        if (changed.includes("entries") && !changed.includes("snapshot") && res.entry) {
          const entryRole = res.entry.role;
          if (
            store.activeThread.type === "assistant" &&
            !isFollowingBottom() &&
            (entryRole === "assistant" || entryRole === "user") &&
            res.entry.id != null
          ) {
            if (store.unreadDividerEntryId == null) {
              store.unreadDividerEntryId = res.entry.id;
              store.unreadDividerTsMs = res.entry.ts_ms || Date.now();
            }
            store.unreadNewCount += 1;
            updateJumpLatestPill();
          }
        }
        renderFailedQueueDock();
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(!anchor);
          if (follow) scrollToBottom(false);
          if (anchor) {
            const row = els.streamInner.querySelector(
              '[data-entry-id="' + escapeSelector(anchor.id) + '"]'
            );
            if (row)
              els.stream.scrollTop +=
                row.getBoundingClientRect().top -
                els.stream.getBoundingClientRect().top -
                anchor.offset;
            updateJumpLatestPill();
          }
        }
      } else if (changed.includes("display")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        } else if (store.activeThread.type === "delegation") {
          renderDelegationStream();
        }
      } else if (changed.includes("entry_update") && res.entry) {
        if (store.activeThread.type === "assistant") {
          patchEntryDom(res.entry, { foldableChanged: Boolean(res.foldableChanged) });
        }
      }
      if (changed.includes("stream") && store.activeThread.type === "assistant") {
        scheduleLiveStreamPatch();
      }
      if (changed.includes("side_chat")) {
        if (changed.includes("side_chat_delta") && res.sideChatId !== store.activeSideChatId) {
          renderSideChatPicker(getActiveSideChat(store));
        } else {
          renderSideChatDrawer();
        }
        if (res.sideChatOp === "side_chat_promote" && res.promotedFrame) {
          applyPromotedFrameToMainComposer(res.promotedFrame, res.submittedToMain);
        } else if (res.sideChatOp === "side_chat_close" && res.sideChatId) {
          showSideChatUndoCloseToast(res.sideChatId);
        } else if (res.sideChatOp === "side_chat_undo_close") {
          showToast("Side chat restored");
        } else if (res.sideChatOp === "side_chat_erase") {
          showToast("Side chat erased from RAM");
        }
      }
      if (changed.includes("notice") && res.noticeText) {
        showToast(res.noticeText);
      }
      if (changed.includes("submit_nack") && res.failed) {
        showToast(res.failed.message || "Message failed to send.");
      }
      if (res.lostAckSubmissions && res.lostAckSubmissions.length > 0) {
        showToast("Connection dropped before send confirmation — retry available.");
      }
      if (changed.includes("error")) {
        if (res.errorCode === "stale_revision") {
          showToast("Delegation changed elsewhere — refreshed");
          if (store.activeThread.type === "delegation") {
            loadDelegationDetail(store.activeThread.id, true);
          }
        } else if (res.errorMessage) {
          showToast(res.errorMessage);
        }
      }
    }

    function maybeFetchWorkDashboardDetail(id, opts) {
      if (!id || store.activeThread.type !== "work") return;
      const options = opts && typeof opts === "object" ? opts : {};
      const force = Boolean(options.force);
      const onWorkUpdate = Boolean(options.onWorkUpdate);
      const summary = findWorkJob(id);
      const summaryRev = extractDelegationRev(summary);
      const summaryState = summary ? summary.state || summary.own_state || "" : "";
      const detail = store.delegationDetails.get(id);
      const detailRev = extractDelegationRev(detail);
      const detailState = detail ? detail.state || detail.own_state || "" : "";
      const err = store.delegationErrors.get(id);

      if (!force) {
        if (store.delegationLoading.has(id)) return;
        if (err) {
          const sameRev = err.rev === summaryRev;
          const sameState = !summaryState || err.state === summaryState;
          if (sameRev && sameState) return;
        }
        if (detail) {
          const revUpToDate = summaryRev == null || (detailRev != null && detailRev >= summaryRev);
          const stateUpToDate = !summaryState || detailState === summaryState;
          if (revUpToDate && stateUpToDate && !onWorkUpdate) return;
        }
      }

      loadDelegationDetail(id, true);
    }

    async function loadDelegationDetail(id, quiet) {
      if (!id) return;
      const summaryAtStart = findWorkJob(id);
      const startRev = extractDelegationRev(summaryAtStart);
      const startState = summaryAtStart
        ? summaryAtStart.state || summaryAtStart.own_state || ""
        : "";
      const gen = (delegationFetchGen.get(id) || 0) + 1;
      delegationFetchGen.set(id, gen);
      store.delegationLoading.add(id);
      store.delegationErrors.delete(id);
      if (!quiet && store.activeThread.type === "delegation" && store.activeThread.id === id) {
        renderDelegationStream();
        if (isReviewSheetOpen()) syncReviewSheetFromRoute();
      } else if (store.activeThread.type === "work" && getActiveWorkSelectedId() === id) {
        renderWorkDashboard();
      }

      let resolvedCanonicalId = id;
      try {
        const resp = await apiFetch("/api/delegations/" + encodeURIComponent(id), {
          method: "GET",
        });
        if (resp.status === 401 || signedOut) return;
        if (delegationFetchGen.get(id) !== gen) return;
        if (resp.ok) {
          const data = await resp.json();
          if (signedOut || delegationFetchGen.get(id) !== gen) return;
          const rawDetail = data && data.delegation ? data.delegation : data;
          const normalized = normalizeDelegationDetail(rawDetail);
          resolvedCanonicalId = (normalized && normalized.id) || id;
          const existing =
            store.delegationDetails.get(resolvedCanonicalId) || store.delegationDetails.get(id);
          const existingRev = extractDelegationRev(existing);
          const nextRev = extractDelegationRev(normalized);
          if (existingRev != null && nextRev != null && nextRev < existingRev) {
            return;
          }
          const merged = mergeDelegationDetail(existing, normalized, { isOlderPage: false });
          store.delegationDetails.set(resolvedCanonicalId, merged);
          if (resolvedCanonicalId !== id) {
            store.delegationDetails.set(id, merged);
          }
          store.delegationErrors.delete(id);
          store.delegationErrors.delete(resolvedCanonicalId);
        } else {
          store.delegationErrors.set(id, {
            rev: startRev,
            state: startState,
            status: resp.status,
            message: "Could not load full details (HTTP " + resp.status + ").",
          });
        }
      } catch (_) {
        if (!signedOut && delegationFetchGen.get(id) === gen) {
          store.delegationErrors.set(id, {
            rev: startRev,
            state: startState,
            status: 0,
            message: "Could not load full details.",
          });
        }
      } finally {
        if (!signedOut && delegationFetchGen.get(id) === gen) {
          store.delegationLoading.delete(id);
          const routeTargetsId = Boolean(
            currentRoute &&
              currentRoute.kind === "delegation" &&
              (currentRoute.delegationId === id ||
                currentRoute.delegationId === resolvedCanonicalId ||
                (currentRoute.ref &&
                  (currentRoute.ref.id === id || currentRoute.ref.decoded === id)))
          );
          const workTargetsId = Boolean(
            currentRoute &&
              currentRoute.kind === "work" &&
              (getActiveWorkSelectedId() === id ||
                getActiveWorkSelectedId() === resolvedCanonicalId ||
                currentRoute.selectedId === id)
          );
          if (routeTargetsId) {
            reconcileRoute();
            renderHeader();
            renderRail();
            if (store.activeThread.type === "not_found") {
              renderRouteRecoveryView();
            } else {
              renderDelegationStream();
              renderComposerMeta();
            }
          } else if (workTargetsId) {
            reconcileRoute();
            renderWorkDashboard();
          } else if (
            store.activeThread.type === "assistant" &&
            summaryAtStart?.state === "needs_you"
          ) {
            renderSurfacedNeedsYou();
          }
        }
      }
    }

    function findWorkJob(id) {
      if (!id) return null;
      return (
        store.work.jobs.find(function (j) {
          return j.id === id || j.handle === id || "#" + j.numeric_id === id;
        }) || null
      );
    }

    function dotClassForState(state, job) {
      if (job && isJobCancelled(job)) return "dot cancelled";
      switch (state) {
        case "needs_you":
          return "dot amber";
        case "running":
          return "dot pulse";
        case "queued":
          return "dot live";
        case "ready":
          return "dot live";
        case "cancelled":
          return "dot cancelled";
        case "failed":
        case "contact_lost":
          return "dot danger";
        case "waiting":
        case "scheduled":
        case "paused":
          return "dot ring";
        default:
          return "dot";
      }
    }

    function reconcileRailChildren(container, desiredNodes) {
      if (!container) return;
      const desiredSet = new Set(desiredNodes);
      // Remove stale children not in desiredNodes
      let child = container.firstElementChild;
      while (child) {
        const next = child.nextElementSibling;
        if (!desiredSet.has(child)) child.remove();
        child = next;
      }
      // Position nodes in exact order without detaching already-positioned focused buttons
      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const currentAtPos = container.children[i] || null;
        if (currentAtPos !== node) {
          container.insertBefore(node, currentAtPos);
        }
      }
    }

    const RAIL_PINNED_STORAGE_KEY = "simplex_rail_pinned_v1";
    const RAIL_ARCHIVED_STORAGE_KEY = "simplex_rail_archived_v1";
    const RAIL_ARTIFACTS_COLLAPSED_KEY = "simplex_rail_artifacts_collapsed_v1";
    const RAIL_CLUSTER_INLINE_CAP = 5;
    const RAIL_SPACE_ITEM_CAP = 8;
    const RAIL_BUCKET_ITEM_CAP = 20;
    const RAIL_ARTIFACTS_CAP = 6;
    const CLUSTER_SHEET_BATCH = 40;

    let railNeedsExpanded = false;
    let railArtifactsExpanded = false;
    const railBucketLimits = new Map();
    let activeClusterSheetKey = null;
    let clusterSheetFilter = "";
    let clusterSheetLimit = CLUSTER_SHEET_BATCH;
    let lastSidebarModel = null;
    let lastClusterByKey = new Map();
    let activeArtifact = null;
    let artifactViewMode = "rendered";
    let artifactFetchGen = 0;
    let artifactFetchError = null;
    let artifactsFetchedOnce = false;
    const artifactContentCache = new Map();

    function initRailGroupPreference() {
      try {
        if (!win.localStorage) return;
        const saved = win.localStorage.getItem("simplex_rail_group_mode");
        if (saved === "spaces" || saved === "status" || saved === "auto") {
          store.railGroupMode = saved;
        }
        const pinnedRaw = win.localStorage.getItem(RAIL_PINNED_STORAGE_KEY);
        if (pinnedRaw) {
          const parsed = JSON.parse(pinnedRaw);
          if (Array.isArray(parsed)) {
            store.pinnedRailKeys = new Set(parsed.map(normalizeRailKey).filter(Boolean));
          }
        }
        const archivedRaw = win.localStorage.getItem(RAIL_ARCHIVED_STORAGE_KEY);
        if (archivedRaw) {
          const parsed = JSON.parse(archivedRaw);
          if (Array.isArray(parsed)) {
            store.archivedRailKeys = new Set(parsed.map(normalizeRailKey).filter(Boolean));
          }
        }
        const artCollapsed = win.localStorage.getItem(RAIL_ARTIFACTS_COLLAPSED_KEY);
        if (artCollapsed === "1") store.artifactsCollapsed = true;
      } catch (_) {}
    }

    function persistRailSets() {
      try {
        if (!win.localStorage) return;
        win.localStorage.setItem(
          RAIL_PINNED_STORAGE_KEY,
          JSON.stringify(Array.from(store.pinnedRailKeys))
        );
        win.localStorage.setItem(
          RAIL_ARCHIVED_STORAGE_KEY,
          JSON.stringify(Array.from(store.archivedRailKeys))
        );
        win.localStorage.setItem(
          RAIL_ARTIFACTS_COLLAPSED_KEY,
          store.artifactsCollapsed ? "1" : "0"
        );
      } catch (_) {}
    }

    function togglePinRailKey(rawKey) {
      const key = normalizeRailKey(rawKey);
      if (!key) return false;
      const nowPinned = !store.pinnedRailKeys.has(key);
      if (nowPinned) store.pinnedRailKeys.add(key);
      else store.pinnedRailKeys.delete(key);
      persistRailSets();
      renderRail();
      if (activeClusterSheetKey) renderClusterSheet();
      showToast(nowPinned ? "Pinned to top" : "Unpinned");
      return nowPinned;
    }

    function toggleArchiveRailKey(rawKey, memberJobIds) {
      const key = normalizeRailKey(rawKey);
      if (!key) return false;
      const isCluster = key.startsWith("cluster:");
      let currentlyArchived = store.archivedRailKeys.has(key);
      if (!currentlyArchived && Array.isArray(memberJobIds) && memberJobIds.length > 0) {
        currentlyArchived = memberJobIds.every(function (id) {
          return store.archivedRailKeys.has("job:" + id) || store.archivedRailKeys.has(id);
        });
      }
      const nextArchived = !currentlyArchived;
      if (nextArchived) {
        store.archivedRailKeys.add(key);
        if (isCluster && Array.isArray(memberJobIds)) {
          for (let i = 0; i < memberJobIds.length; i++) {
            store.archivedRailKeys.add("job:" + memberJobIds[i]);
          }
        }
      } else {
        store.archivedRailKeys.delete(key);
        if (key.startsWith("job:")) store.archivedRailKeys.delete(key.slice(4));
        if (Array.isArray(memberJobIds)) {
          for (let i = 0; i < memberJobIds.length; i++) {
            store.archivedRailKeys.delete("job:" + memberJobIds[i]);
            store.archivedRailKeys.delete(memberJobIds[i]);
          }
        }
      }
      persistRailSets();
      renderRail();
      if (activeClusterSheetKey === key && nextArchived) {
        closeClusterSheet();
      } else if (activeClusterSheetKey) {
        renderClusterSheet();
      }
      showToast(nextArchived ? "Archived from sidebar" : "Restored to sidebar");
      return nextArchived;
    }

    function openTelemetryForTarget(targetKey, fallbackJobId) {
      const entry = lastClusterByKey.get(targetKey);
      if (entry && entry.kind === "cluster") {
        const primary = entry.jobs[0];
        const isRecent =
          entry.state === "ready" || entry.state === "failed" || entry.state === "cancelled";
        openWorkDashboard({
          tab: isRecent ? "recent" : "now",
          spaceSlug: entry.spaceSlug || "",
          selectedId: primary ? primary.id : undefined,
          openMobileDetail: true,
        });
        return;
      }
      const jobId =
        fallbackJobId ||
        (targetKey && targetKey.startsWith("job:") ? targetKey.slice(4) : targetKey);
      const job = jobId ? findWorkJob(jobId) : null;
      const st = job ? job.state || job.own_state || "" : "";
      const isRecent = st === "ready" || st === "failed" || st === "delivery_blocked";
      openWorkDashboard({
        tab: isRecent ? "recent" : "now",
        spaceSlug: job ? resolveJobSpaceSlug(job) : "",
        selectedId: jobId || undefined,
        openMobileDetail: true,
      });
    }

    function jumpToPendingDecisions() {
      const model =
        lastSidebarModel ||
        buildSidebarModel(store.work, {
          filter: "all",
          pinnedSet: store.pinnedRailKeys,
          archivedSet: store.archivedRailKeys,
          railGroupMode: store.railGroupMode,
          spaces: store.spaces,
          artifacts: store.artifacts,
        });
      const pending = model.needsYou || [];
      if (pending.length === 0) {
        selectAssistantThread();
        return;
      }
      if (pending.length === 1) {
        openDelegationThread(pending[0].id);
        return;
      }
      store.railFilter = "needs_you";
      renderRail();
      openDelegationThread(pending[0].id);
    }

    function toggleRailGroupMode() {
      const grouped = groupWorkBySpaces(store.work, {
        mode: store.railGroupMode,
        spaces: store.spaces,
      });
      const next = grouped.effectiveMode === "spaces" ? "status" : "spaces";
      store.railGroupMode = next;
      try {
        if (win.localStorage) win.localStorage.setItem("simplex_rail_group_mode", next);
      } catch (_) {}
      renderRail();
    }

    async function loadInstalledSkills() {
      if (signedOut || typeof win.fetch !== "function") return;
      try {
        const resp = await apiFetch("/api/skills", { method: "GET" });
        if (!resp || !resp.ok) return;
        const data = await resp.json();
        if (data && Array.isArray(data.skills)) {
          store.installedSkills = data.skills;
          if (slashMatch) renderSlashMenu();
        }
      } catch (_) {}
    }

    async function fetchArtifacts(force) {
      if (artifactsFetchedOnce && !force) return;
      if (typeof win.fetch !== "function") return;
      artifactsFetchedOnce = true;
      try {
        const resp = await win.fetch("/api/artifacts", {
          method: "GET",
          credentials: "same-origin",
        });
        if (!resp || !resp.ok) return;
        const data = await resp.json();
        const normalized = normalizeArtifactsList(data);
        if (normalized.length > 0 || store.artifacts.length === 0) {
          store.artifacts = normalized;
          renderRail();
        }
      } catch (_) {}
    }

    let prototypesFetchInFlight = false;
    const dockProtoState = {
      activeSlug: "",
      reloadToken: 0,
      loading: false,
      error: "",
    };

    function renderRailPrototypes() {
      if (!els.railPrototypesSection || !els.railPrototypesList) return;
      const items = Array.isArray(store.prototypes) ? store.prototypes : [];
      if (items.length === 0) {
        els.railPrototypesSection.classList.add("hidden");
        els.railPrototypesList.innerHTML = "";
        if (els.railPrototypesCount) els.railPrototypesCount.textContent = "0";
        return;
      }
      els.railPrototypesSection.classList.remove("hidden");
      els.railPrototypesSection.classList.toggle(
        "is-collapsed",
        Boolean(store.prototypesCollapsed)
      );
      if (els.railPrototypesToggle) {
        els.railPrototypesToggle.setAttribute(
          "aria-expanded",
          store.prototypesCollapsed ? "false" : "true"
        );
      }
      if (els.railPrototypesCount) els.railPrototypesCount.textContent = String(items.length);
      let html = "";
      for (let i = 0; i < items.length; i++) {
        const p = items[i];
        const isActive =
          dockOpen && activeDockLensId === "prototypes" && dockProtoState.activeSlug === p.slug;
        const sizeLabel = p.sizeBytes ? formatBytes(p.sizeBytes) : "";
        html +=
          '<button type="button" class="rail-proto-row' +
          (isActive ? " active" : "") +
          '"' +
          ' data-action="open-prototype" data-proto-slug="' +
          escapeHtml(p.slug) +
          '"' +
          ' title="' +
          escapeHtml(p.description || p.title || p.slug) +
          '">' +
          '<span class="rail-proto-name">' +
          escapeHtml(p.title || p.slug) +
          "</span>" +
          (sizeLabel ? '<span class="rail-proto-badge">' + escapeHtml(sizeLabel) + "</span>" : "") +
          "</button>";
      }
      els.railPrototypesList.innerHTML = html;
    }

    async function fetchPrototypes(force) {
      if (prototypesFetchInFlight) return store.prototypes;
      if (store.prototypesLoaded && !force) return store.prototypes;
      prototypesFetchInFlight = true;
      dockProtoState.loading = true;
      try {
        const resp = await apiFetch("/api/prototypes", { method: "GET" });
        if (!resp || !resp.ok) {
          store.prototypes = [];
          store.prototypesLoaded = true;
          dockProtoState.error = "";
          // ISM-48: clear loading BEFORE rendering so empty state never freezes on "Loading prototypes…"
          dockProtoState.loading = false;
          prototypesFetchInFlight = false;
          renderRailPrototypes();
          if (dockOpen && activeDockLensId === "prototypes" && els.dockBody) {
            renderPrototypesLensBody(els.dockBody);
          }
          return [];
        }
        const data = await resp.json();
        const list = data && Array.isArray(data.prototypes) ? data.prototypes : [];
        store.prototypes = list.filter(function (p) {
          return p && typeof p.slug === "string" && p.slug.length > 0;
        });
        store.prototypesLoaded = true;
        dockProtoState.error = "";
        dockProtoState.loading = false;
        prototypesFetchInFlight = false;
        renderRailPrototypes();
        if (dockOpen && activeDockLensId === "prototypes" && els.dockBody) {
          renderPrototypesLensBody(els.dockBody);
        }
        return store.prototypes;
      } catch (_) {
        store.prototypesLoaded = true;
        dockProtoState.loading = false;
        prototypesFetchInFlight = false;
        renderRailPrototypes();
        if (dockOpen && activeDockLensId === "prototypes" && els.dockBody) {
          renderPrototypesLensBody(els.dockBody);
        }
        return [];
      } finally {
        prototypesFetchInFlight = false;
        dockProtoState.loading = false;
      }
    }

    function renderArtifactDrawer() {
      if (!els.artifactDrawerBackdrop || !els.artifactDrawerBody) return;
      if (!activeArtifact) return;
      if (els.artifactDrawerTitle)
        els.artifactDrawerTitle.textContent = activeArtifact.title || activeArtifact.name;
      if (els.artifactDrawerMeta) {
        const metaParts = [activeArtifact.path];
        if (activeArtifact.size > 0) metaParts.push(formatBytesCompact(activeArtifact.size));
        els.artifactDrawerMeta.textContent = metaParts.filter(Boolean).join(" · ");
      }
      if (els.artifactModeRendered) {
        const isRend = artifactViewMode === "rendered";
        els.artifactModeRendered.classList.toggle("active", isRend);
        els.artifactModeRendered.setAttribute("aria-selected", isRend ? "true" : "false");
      }
      if (els.artifactModeRaw) {
        const isRaw = artifactViewMode === "raw";
        els.artifactModeRaw.classList.toggle("active", isRaw);
        els.artifactModeRaw.setAttribute("aria-selected", isRaw ? "true" : "false");
      }

      const cached = artifactContentCache.get(activeArtifact.path);
      if (cached === undefined) {
        if (artifactFetchError && artifactFetchError.path === activeArtifact.path) {
          els.artifactDrawerBody.innerHTML =
            '<div class="artifact-status">' + escapeHtml(artifactFetchError.message) + "</div>";
          return;
        }
        els.artifactDrawerBody.innerHTML = '<div class="artifact-status">Loading artifact…</div>';
        return;
      }
      const text = typeof cached === "string" ? cached : String((cached && cached.content) || "");
      const isMarkdown =
        activeArtifact.ext === "md" ||
        activeArtifact.ext === "markdown" ||
        activeArtifact.kind === "markdown";
      if (artifactViewMode === "raw" || !isMarkdown) {
        els.artifactDrawerBody.innerHTML =
          '<pre class="artifact-raw-pre">' + escapeHtml(text) + "</pre>";
      } else {
        els.artifactDrawerBody.innerHTML =
          '<div class="prose">' + renderProseMarkdown(text) + "</div>";
      }
    }

    async function openArtifactDrawer(artifactOrPath) {
      if (!els.artifactDrawerBackdrop) return;
      let art = null;
      if (typeof artifactOrPath === "string") {
        art =
          store.artifacts.find(function (a) {
            return (
              a.path === artifactOrPath || a.id === artifactOrPath || a.name === artifactOrPath
            );
          }) || normalizeArtifactsList([{ path: artifactOrPath }])[0];
      } else if (artifactOrPath && typeof artifactOrPath === "object") {
        art = artifactOrPath;
      }
      if (!art) return;

      closeClusterSheet();
      activeArtifact = art;
      artifactFetchError = null;
      artifactViewMode =
        art.ext === "md" || art.ext === "markdown" || art.kind === "markdown" ? "rendered" : "raw";
      if (typeof art.content === "string") {
        artifactContentCache.set(art.path, art.content);
      }

      els.artifactDrawerBackdrop.classList.add("open");
      els.artifactDrawerBackdrop.setAttribute("aria-hidden", "false");
      renderRail();
      renderArtifactDrawer();
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true, { skipFocus: true });

      if (artifactContentCache.has(art.path)) return;
      if (typeof win.fetch !== "function") {
        // ISM-51: never cache transient errors in artifactContentCache
        artifactFetchError = { path: art.path, message: "Artifact content unavailable." };
        renderArtifactDrawer();
        return;
      }

      const gen = ++artifactFetchGen;
      const candidates = [];
      if (art.url) candidates.push(art.url);
      candidates.push("/api/artifacts/read?path=" + encodeURIComponent(art.path));
      candidates.push("/api/artifacts?path=" + encodeURIComponent(art.path));
      candidates.push("/api/artifacts/" + encodeURIComponent(art.path));

      for (let i = 0; i < candidates.length; i++) {
        try {
          const resp = await win.fetch(candidates[i], {
            method: "GET",
            credentials: "same-origin",
          });
          if (gen !== artifactFetchGen) return;
          if (!resp || !resp.ok) continue;
          const ctype =
            resp.headers && typeof resp.headers.get === "function"
              ? String(resp.headers.get("content-type") || "")
              : "";
          let text = "";
          if (ctype.includes("application/json")) {
            const payload = await resp.json();
            if (
              payload &&
              typeof payload === "object" &&
              Array.isArray(payload.artifacts) &&
              payload.content == null &&
              payload.markdown == null &&
              payload.text == null &&
              payload.raw == null
            ) {
              continue;
            }
            text =
              typeof payload === "string"
                ? payload
                : String(
                    payload.content ||
                      payload.markdown ||
                      payload.text ||
                      payload.raw ||
                      JSON.stringify(payload, null, 2)
                  );
          } else {
            text = typeof resp.text === "function" ? await resp.text() : String(await resp.json());
          }
          if (gen !== artifactFetchGen) return;
          artifactFetchError = null;
          artifactContentCache.set(art.path, text);
          renderArtifactDrawer();
          return;
        } catch (_) {}
      }
      if (gen === artifactFetchGen) {
        // ISM-51: never poison artifactContentCache with { error } so reopening retries cleanly
        artifactFetchError = { path: art.path, message: "Could not load " + art.name + "." };
        renderArtifactDrawer();
      }
    }

    function closeArtifactDrawer() {
      // ISM-51: invalidate any in-flight artifact probe when closing the drawer
      artifactFetchGen += 1;
      artifactFetchError = null;
      if (!els.artifactDrawerBackdrop) return;
      els.artifactDrawerBackdrop.classList.remove("open");
      els.artifactDrawerBackdrop.setAttribute("aria-hidden", "true");
      activeArtifact = null;
      renderRail();
    }

    function openClusterSheet(clusterKey) {
      if (!els.clusterSheetBackdrop) return;
      const cluster = lastClusterByKey.get(clusterKey);
      if (!cluster || cluster.kind !== "cluster") return;
      closeArtifactDrawer();
      activeClusterSheetKey = clusterKey;
      clusterSheetFilter = "";
      clusterSheetLimit = CLUSTER_SHEET_BATCH;
      if (els.clusterSheetSearch) els.clusterSheetSearch.value = "";
      els.clusterSheetBackdrop.classList.add("open");
      els.clusterSheetBackdrop.setAttribute("aria-hidden", "false");
      renderClusterSheet();
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true, { skipFocus: true });
    }

    function closeClusterSheet() {
      if (!els.clusterSheetBackdrop) return;
      els.clusterSheetBackdrop.classList.remove("open");
      els.clusterSheetBackdrop.setAttribute("aria-hidden", "true");
      activeClusterSheetKey = null;
    }

    function renderClusterSheet() {
      if (!els.clusterSheetBackdrop || !activeClusterSheetKey) return;
      const cluster = lastClusterByKey.get(activeClusterSheetKey);
      if (!cluster || cluster.kind !== "cluster") {
        closeClusterSheet();
        return;
      }
      if (els.clusterSheetTitle) els.clusterSheetTitle.textContent = cluster.title;
      if (els.clusterSheetMeta) {
        const meta = [
          cluster.spaceSlug !== "assistant" ? cluster.spaceSlug : "",
          cluster.members.length + " tasks",
          cluster.statusSummary,
        ].filter(Boolean);
        els.clusterSheetMeta.textContent = meta.join(" · ");
      }
      if (els.clusterSheetPinBtn) {
        const pinned = isRailEntryPinned(cluster, store.pinnedRailKeys);
        els.clusterSheetPinBtn.textContent = pinned ? "Unpin" : "Pin";
      }
      if (els.clusterSheetArchiveBtn) {
        const archived = isRailEntryArchived(cluster, store.archivedRailKeys);
        els.clusterSheetArchiveBtn.textContent = archived ? "Restore" : "Archive";
      }
      if (els.clusterSheetToolbar) {
        els.clusterSheetToolbar.classList.toggle("hidden", cluster.members.length <= 8);
      }
      if (!els.clusterSheetList) return;

      const q = clusterSheetFilter.trim().toLowerCase();
      const filtered = q
        ? cluster.members.filter(function (m) {
            const hay = (
              m.memberTitle +
              " " +
              (m.job.progress || "") +
              " " +
              (m.job.outcome || "") +
              " " +
              (m.job.blocker || "") +
              " " +
              (m.job.state || "")
            ).toLowerCase();
            return hay.includes(q);
          })
        : cluster.members;

      const visible = filtered.slice(0, clusterSheetLimit);
      let html = "";
      for (let i = 0; i < visible.length; i++) {
        const m = visible[i];
        const job = m.job;
        const depthCls = m.depth > 0 ? " depth-" + Math.min(m.depth, 2) : "";
        const st = jobDisplayState(job);
        const stCls =
          st === "needs_you"
            ? " is-needs"
            : st === "running" || st === "queued"
              ? " is-live"
              : st === "failed" || st === "delivery_blocked"
                ? " is-fail"
                : "";
        const sub = stripRawIdsAndNoise(job.blocker || job.progress || job.outcome || "");
        html +=
          '<button type="button" class="cluster-sheet-row' +
          depthCls +
          '" data-action="cluster-sheet-open-job" data-job-id="' +
          escapeHtml(job.id) +
          '">' +
          '<span class="' +
          dotClassForState(job.state, job) +
          ' cluster-sheet-row-dot" aria-hidden="true"></span>' +
          '<span class="cluster-sheet-row-main">' +
          '<span class="cluster-sheet-row-title">' +
          escapeHtml(m.memberTitle) +
          "</span>" +
          (sub
            ? '<span class="cluster-sheet-row-sub">' +
              escapeHtml(truncateHumanTitle(sub, 92)) +
              "</span>"
            : "") +
          "</span>" +
          '<span class="cluster-sheet-row-state' +
          stCls +
          '">' +
          escapeHtml(stateLabel(job.state, job)) +
          "</span>" +
          "</button>";
      }
      if (filtered.length > visible.length) {
        html +=
          '<button type="button" class="rail-more-btn" data-action="cluster-sheet-more">Show more (' +
          (filtered.length - visible.length) +
          " remaining)</button>";
      }
      if (!filtered.length) {
        html = '<div class="artifact-status">No matching tasks in this initiative.</div>';
      }
      els.clusterSheetList.innerHTML = html;
    }

    function createActionButtonsEl(entry, isArchivedView) {
      const wrap = doc.createElement("div");
      wrap.className = "rail-row-actions";
      const pinned = isRailEntryPinned(entry, store.pinnedRailKeys);
      const jobId =
        entry.kind === "job" ? entry.id : entry.jobs && entry.jobs[0] ? entry.jobs[0].id : "";

      if (!isArchivedView) {
        const pinBtn = doc.createElement("button");
        pinBtn.type = "button";
        pinBtn.className = "rail-act-btn" + (pinned ? " is-pinned" : "");
        pinBtn.setAttribute("data-action", "rail-pin");
        pinBtn.setAttribute("data-target-key", entry.key);
        pinBtn.setAttribute("title", pinned ? "Unpin" : "Pin to top");
        pinBtn.setAttribute("aria-label", pinned ? "Unpin" : "Pin to top");
        pinBtn.textContent = pinned ? "★" : "☆";
        wrap.appendChild(pinBtn);
      }

      const telBtn = doc.createElement("button");
      telBtn.type = "button";
      telBtn.className = "rail-act-btn";
      telBtn.setAttribute("data-action", "rail-telemetry");
      telBtn.setAttribute("data-target-key", entry.key);
      if (jobId) telBtn.setAttribute("data-target-id", jobId);
      telBtn.setAttribute("title", "Open telemetry");
      telBtn.setAttribute("aria-label", "Open telemetry");
      telBtn.textContent = "↗";
      wrap.appendChild(telBtn);

      const archBtn = doc.createElement("button");
      archBtn.type = "button";
      archBtn.className = "rail-act-btn";
      archBtn.setAttribute("data-action", "rail-archive");
      archBtn.setAttribute("data-target-key", entry.key);
      if (jobId) archBtn.setAttribute("data-target-id", jobId);
      archBtn.setAttribute("title", isArchivedView ? "Restore to sidebar" : "Archive from sidebar");
      archBtn.setAttribute(
        "aria-label",
        isArchivedView ? "Restore to sidebar" : "Archive from sidebar"
      );
      archBtn.textContent = isArchivedView ? "↺" : "×";
      wrap.appendChild(archBtn);

      return wrap;
    }

    function syncActionButtonsEl(actionsEl, entry, isArchivedView) {
      if (!actionsEl || !entry) return;
      const pinned = isRailEntryPinned(entry, store.pinnedRailKeys);
      const jobId =
        entry.kind === "job" ? entry.id : entry.jobs && entry.jobs[0] ? entry.jobs[0].id : "";
      for (let i = 0; i < actionsEl.children.length; i++) {
        const b = actionsEl.children[i];
        const act = b.getAttribute("data-action");
        if (b.getAttribute("data-target-key") !== entry.key)
          b.setAttribute("data-target-key", entry.key);
        if (act === "rail-pin") {
          b.classList.toggle("hidden", Boolean(isArchivedView));
          b.classList.toggle("is-pinned", pinned);
          const lbl = pinned ? "Unpin" : "Pin to top";
          if (b.getAttribute("title") !== lbl) b.setAttribute("title", lbl);
          if (b.getAttribute("aria-label") !== lbl) b.setAttribute("aria-label", lbl);
          const glyph = pinned ? "★" : "☆";
          if (b.textContent !== glyph) b.textContent = glyph;
        } else if (act === "rail-telemetry") {
          if (jobId) b.setAttribute("data-target-id", jobId);
        } else if (act === "rail-archive") {
          if (jobId) b.setAttribute("data-target-id", jobId);
          const lbl = isArchivedView ? "Restore to sidebar" : "Archive from sidebar";
          if (b.getAttribute("title") !== lbl) b.setAttribute("title", lbl);
          if (b.getAttribute("aria-label") !== lbl) b.setAttribute("aria-label", lbl);
          const glyph = isArchivedView ? "↺" : "×";
          if (b.textContent !== glyph) b.textContent = glyph;
        }
      }
    }

    function renderRailEntries(container, entries, opts) {
      if (!container) return;
      const options = opts || {};
      const isArchivedView = Boolean(options.archivedView);
      const keyPrefix = options.keyPrefix ? options.keyPrefix + ":" : "";
      const extraBtnSpec = options.extraBtnSpec || null;

      const existingByKey = new Map();
      for (let i = 0; i < container.children.length; i++) {
        const el = container.children[i];
        const key = el.getAttribute("data-rail-key");
        if (key) existingByKey.set(key, el);
      }

      const desiredNodes = [];
      for (let i = 0; i < entries.length; i++) {
        const entry = entries[i];
        if (!entry) continue;
        lastClusterByKey.set(entry.key, entry);

        if (entry.kind === "cluster") {
          const domKey = keyPrefix + entry.key;
          const expanded = store.expandedClusters.has(entry.key);
          const isActive =
            store.activeThread.type === "delegation" &&
            entry.jobs.some(function (j) {
              return j.id === store.activeThread.id;
            });

          let wrap = existingByKey.get(domKey);
          if (!wrap || !wrap.classList.contains("rail-cluster")) {
            wrap = doc.createElement("div");
            wrap.className = "rail-cluster";
            wrap.setAttribute("data-rail-key", domKey);
            wrap.setAttribute("data-cluster-key", entry.key);

            const head = doc.createElement("div");
            head.className = "rail-cluster-head";

            const chevBtn = doc.createElement("button");
            chevBtn.type = "button";
            chevBtn.className = "rail-cluster-chev-btn";
            chevBtn.setAttribute("data-action", "toggle-cluster-peek");
            chevBtn.setAttribute("data-cluster-key", entry.key);
            chevBtn.setAttribute("aria-label", "Expand initiative preview");
            chevBtn.textContent = "▸";

            const mainBtn = doc.createElement("button");
            mainBtn.type = "button";
            mainBtn.className = "rail-cluster-main";
            mainBtn.setAttribute("data-action", "open-cluster-sheet");
            mainBtn.setAttribute("data-cluster-key", entry.key);

            const dotEl = doc.createElement("span");
            dotEl.setAttribute("aria-hidden", "true");

            const titleEl = doc.createElement("span");
            titleEl.className = "rail-cluster-title";

            const metaEl = doc.createElement("span");
            metaEl.className = "rail-row-meta";

            mainBtn.appendChild(dotEl);
            mainBtn.appendChild(titleEl);
            mainBtn.appendChild(metaEl);

            head.appendChild(chevBtn);
            head.appendChild(mainBtn);
            head.appendChild(createActionButtonsEl(entry, isArchivedView));

            const childrenEl = doc.createElement("div");
            childrenEl.className = "rail-cluster-children";

            wrap.appendChild(head);
            wrap.appendChild(childrenEl);
          }

          wrap.classList.toggle("expanded", expanded);
          const head = wrap.children[0];
          const childrenEl = wrap.children[1];
          if (head) {
            head.classList.toggle("is-active", isActive);
            const chevBtn = head.children[0];
            const mainBtn = head.children[1];
            const actionsEl = head.children[2];
            if (chevBtn) chevBtn.setAttribute("aria-expanded", expanded ? "true" : "false");
            if (mainBtn) {
              mainBtn.setAttribute("title", entry.title + " · " + entry.statusSummary);
              const dotEl = mainBtn.children[0];
              const titleEl = mainBtn.children[1];
              const metaEl = mainBtn.children[2];
              const dotCls = dotClassForState(entry.state);
              if (dotEl && dotEl.className !== dotCls) dotEl.className = dotCls;
              if (titleEl && titleEl.textContent !== entry.title) titleEl.textContent = entry.title;
              if (metaEl) {
                const metaCls =
                  "rail-row-meta" +
                  (entry.counts.needs_you > 0
                    ? " is-needs"
                    : entry.counts.running + entry.counts.queued > 0
                      ? " is-live"
                      : "");
                if (metaEl.className !== metaCls) metaEl.className = metaCls;
                if (metaEl.textContent !== entry.statusSummary)
                  metaEl.textContent = entry.statusSummary;
              }
            }
            if (actionsEl) syncActionButtonsEl(actionsEl, entry, isArchivedView);
          }

          // Bounded inline peek (max 5 nested rows + sheet CTA) — avoids D1 deep-tree org chart noise!
          if (childrenEl) {
            if (expanded) {
              const peekMembers = entry.members.slice(0, RAIL_CLUSTER_INLINE_CAP).map(function (m) {
                return {
                  kind: "job",
                  id: m.job.id,
                  key: "job:" + m.job.id,
                  title: m.memberTitle,
                  job: m.job,
                  jobs: [m.job],
                  state: m.job.state || m.job.own_state || "ready",
                  spaceSlug: resolveJobSpaceSlug(m.job),
                };
              });
              const inspectSpec =
                entry.members.length > RAIL_CLUSTER_INLINE_CAP
                  ? {
                      key: "inspect-cluster:" + entry.key,
                      action: "open-cluster-sheet",
                      clusterKey: entry.key,
                      label: "Inspect all " + entry.members.length + " tasks →",
                      isClusterInspect: true,
                    }
                  : null;
              renderRailEntries(childrenEl, peekMembers, {
                archivedView: isArchivedView,
                keyPrefix: domKey + ":peek",
                extraBtnSpec: inspectSpec,
              });
            } else if (childrenEl.children.length > 0) {
              reconcileRailChildren(childrenEl, []);
            }
          }

          desiredNodes.push(wrap);
          continue;
        }

        // Singleton job row (humanized title, zero raw dlg_XX / #28!)
        const job = entry.job;
        const domKey = keyPrefix + "job:" + job.id;
        const active = store.activeThread.type === "delegation" && store.activeThread.id === job.id;
        const needsCls = job.state === "needs_you" ? " needs-you" : "";
        const agedCls = entry.aged ? " is-aged" : "";
        const cancelled = isJobCancelled(job);
        const dotCls = dotClassForState(job.state, job);

        let itemWrap = existingByKey.get(domKey);
        if (!itemWrap || !itemWrap.classList.contains("rail-item")) {
          itemWrap = doc.createElement("div");
          itemWrap.className = "rail-item";
          itemWrap.setAttribute("data-rail-key", domKey);

          const btn = doc.createElement("button");
          btn.type = "button";
          btn.setAttribute("data-action", "open-delegation");
          btn.setAttribute("data-delegation-id", job.id);

          const dotEl = doc.createElement("span");
          dotEl.setAttribute("aria-hidden", "true");

          const bodyEl = doc.createElement("span");
          bodyEl.className = "rail-row-body";

          const headEl = doc.createElement("span");
          headEl.className = "rail-row-head";

          const titleEl = doc.createElement("span");
          titleEl.className = "rail-row-title";

          const tagEl = doc.createElement("span");
          tagEl.className = "rail-state-tag hidden";

          headEl.appendChild(titleEl);
          headEl.appendChild(tagEl);

          const subEl = doc.createElement("span");
          subEl.className = "rail-row-sub hidden";

          bodyEl.appendChild(headEl);
          bodyEl.appendChild(subEl);

          btn.appendChild(dotEl);
          btn.appendChild(bodyEl);

          itemWrap.appendChild(btn);
          itemWrap.appendChild(createActionButtonsEl(entry, isArchivedView));
        }

        itemWrap.classList.toggle("is-active", active);
        const btn = itemWrap.children[0];
        const actionsEl = itemWrap.children[1];
        if (btn) {
          const nextClass = "rail-row" + (active ? " active" : "") + needsCls + agedCls;
          if (btn.className !== nextClass) btn.className = nextClass;
          if (btn.getAttribute("data-delegation-id") !== job.id) {
            btn.setAttribute("data-delegation-id", job.id);
          }
          btn.setAttribute("title", entry.title);
          const dotEl = btn.children[0];
          const bodyEl = btn.children[1];
          if (dotEl && dotEl.className !== dotCls) dotEl.className = dotCls;
          if (bodyEl) {
            const headEl = bodyEl.children[0];
            const subEl = bodyEl.children[1];
            if (headEl) {
              const titleEl = headEl.children[0];
              const tagEl = headEl.children[1];
              if (titleEl && titleEl.textContent !== entry.title) titleEl.textContent = entry.title;
              if (tagEl) {
                if (cancelled) {
                  tagEl.textContent = "cancelled";
                  tagEl.className = "rail-state-tag state-cancelled";
                } else if (job.state === "failed" || job.state === "delivery_blocked") {
                  tagEl.textContent = stateLabel(job.state, job);
                  tagEl.className = "rail-state-tag state-failed";
                } else {
                  tagEl.textContent = "";
                  tagEl.className = "rail-state-tag hidden";
                }
              }
            }
            if (subEl) {
              if (entry.subtitle) {
                if (subEl.textContent !== entry.subtitle) subEl.textContent = entry.subtitle;
                subEl.classList.remove("hidden");
              } else {
                subEl.textContent = "";
                subEl.classList.add("hidden");
              }
            }
          }
        }
        if (actionsEl) syncActionButtonsEl(actionsEl, entry, isArchivedView);

        desiredNodes.push(itemWrap);
      }

      if (extraBtnSpec) {
        let moreBtn = existingByKey.get(extraBtnSpec.key);
        if (!moreBtn) {
          moreBtn = doc.createElement("button");
          moreBtn.type = "button";
          moreBtn.className = extraBtnSpec.isClusterInspect
            ? "rail-cluster-inspect-btn"
            : "rail-more-btn";
          moreBtn.setAttribute("data-rail-key", extraBtnSpec.key);
          moreBtn.setAttribute("data-action", extraBtnSpec.action);
          if (extraBtnSpec.spaceSlug)
            moreBtn.setAttribute("data-space-slug", extraBtnSpec.spaceSlug);
          if (extraBtnSpec.clusterKey)
            moreBtn.setAttribute("data-cluster-key", extraBtnSpec.clusterKey);
          if (extraBtnSpec.bucketKey)
            moreBtn.setAttribute("data-bucket-key", extraBtnSpec.bucketKey);
        }
        if (extraBtnSpec.expanded != null) {
          moreBtn.setAttribute("aria-expanded", extraBtnSpec.expanded ? "true" : "false");
        }
        if (moreBtn.textContent !== extraBtnSpec.label) {
          moreBtn.textContent = extraBtnSpec.label;
        }
        desiredNodes.push(moreBtn);
      }

      reconcileRailChildren(container, desiredNodes);
    }

    function renderRailArtifacts(artifacts) {
      if (!els.railArtifactsSection || !els.railArtifactsList) return;
      const list = Array.isArray(artifacts) ? artifacts : [];
      els.railArtifactsSection.classList.toggle("hidden", list.length === 0);
      els.railArtifactsSection.classList.toggle("collapsed", store.artifactsCollapsed);
      if (els.railArtifactsToggle) {
        els.railArtifactsToggle.setAttribute(
          "aria-expanded",
          store.artifactsCollapsed ? "false" : "true"
        );
      }
      if (els.railArtifactsCount) els.railArtifactsCount.textContent = String(list.length);
      if (list.length === 0) {
        reconcileRailChildren(els.railArtifactsList, []);
        return;
      }

      const existingByKey = new Map();
      for (let i = 0; i < els.railArtifactsList.children.length; i++) {
        const el = els.railArtifactsList.children[i];
        const k = el.getAttribute("data-rail-key");
        if (k) existingByKey.set(k, el);
      }

      const overflow = list.length > RAIL_ARTIFACTS_CAP;
      const visible =
        overflow && !railArtifactsExpanded && !store.railSearch
          ? list.slice(0, RAIL_ARTIFACTS_CAP)
          : list;

      const desired = [];
      for (let i = 0; i < visible.length; i++) {
        const art = visible[i];
        const domKey = "art:" + art.path;
        let btn = existingByKey.get(domKey);
        if (!btn) {
          btn = doc.createElement("button");
          btn.type = "button";
          btn.className = "rail-artifact-row";
          btn.setAttribute("data-rail-key", domKey);
          btn.setAttribute("data-action", "open-artifact");
          btn.setAttribute("data-artifact-path", art.path);

          const icon = doc.createElement("span");
          icon.className = "rail-artifact-icon";
          icon.setAttribute("aria-hidden", "true");
          icon.textContent = "≡";

          const main = doc.createElement("span");
          main.className = "rail-artifact-main";

          const titleEl = doc.createElement("span");
          titleEl.className = "rail-artifact-title";

          const metaEl = doc.createElement("span");
          metaEl.className = "rail-artifact-meta";

          main.appendChild(titleEl);
          main.appendChild(metaEl);

          const extEl = doc.createElement("span");
          extEl.className = "rail-artifact-ext";

          btn.appendChild(icon);
          btn.appendChild(main);
          btn.appendChild(extEl);
        }

        const isActive = Boolean(activeArtifact && activeArtifact.path === art.path);
        btn.classList.toggle("active", isActive);
        btn.setAttribute("title", art.path);
        const main = btn.children[1];
        const extEl = btn.children[2];
        if (main) {
          if (main.children[0] && main.children[0].textContent !== art.title) {
            main.children[0].textContent = art.title;
          }
          const subText = [art.name, art.size > 0 ? formatBytesCompact(art.size) : ""]
            .filter(Boolean)
            .join(" · ");
          if (main.children[1] && main.children[1].textContent !== subText) {
            main.children[1].textContent = subText;
          }
        }
        if (extEl) {
          const extLabel = art.ext ? "." + art.ext : "";
          extEl.textContent = extLabel;
          extEl.classList.toggle("hidden", !extLabel);
        }
        desired.push(btn);
      }

      if (overflow && !store.railSearch) {
        const moreKey = "toggle-artifacts-all";
        let moreBtn = existingByKey.get(moreKey);
        if (!moreBtn) {
          moreBtn = doc.createElement("button");
          moreBtn.type = "button";
          moreBtn.className = "rail-more-btn";
          moreBtn.setAttribute("data-rail-key", moreKey);
          moreBtn.setAttribute("data-action", "toggle-artifacts-all");
        }
        moreBtn.setAttribute("aria-expanded", railArtifactsExpanded ? "true" : "false");
        moreBtn.textContent = railArtifactsExpanded
          ? "Show fewer artifacts"
          : "Show all " + list.length + " artifacts";
        desired.push(moreBtn);
      }

      reconcileRailChildren(els.railArtifactsList, desired);
    }

    function renderRailSpacePills(spacesCatalog, activeSlug) {
      if (!els.railSpacePills) return;
      const show = Array.isArray(spacesCatalog) && spacesCatalog.length >= 2;
      els.railSpacePills.classList.toggle("hidden", !show);
      if (!show) {
        reconcileRailChildren(els.railSpacePills, []);
        return;
      }

      const existing = new Map();
      for (let i = 0; i < els.railSpacePills.children.length; i++) {
        const el = els.railSpacePills.children[i];
        const k = el.getAttribute("data-rail-key");
        if (k) existing.set(k, el);
      }

      const desired = [];
      const makePill = function (slug, label, activeCount) {
        const key = "sp:" + (slug || "__all__");
        let btn = existing.get(key);
        if (!btn) {
          btn = doc.createElement("button");
          btn.type = "button";
          btn.className = "rail-space-pill";
          btn.setAttribute("data-rail-key", key);
          btn.setAttribute("data-action", "rail-space-filter");
          btn.setAttribute("data-space-slug", slug);

          const dot = doc.createElement("span");
          dot.className = "rail-space-pill-dot hidden";
          dot.setAttribute("aria-hidden", "true");

          const lbl = doc.createElement("span");
          btn.appendChild(dot);
          btn.appendChild(lbl);
        }
        const isAct = (slug || "").toLowerCase() === (activeSlug || "").toLowerCase();
        btn.classList.toggle("active", isAct);
        if (btn.children[0]) btn.children[0].classList.toggle("hidden", !(activeCount > 0));
        if (btn.children[1] && btn.children[1].textContent !== label)
          btn.children[1].textContent = label;
        return btn;
      };

      desired.push(makePill("", "All spaces", 0));
      for (let i = 0; i < spacesCatalog.length; i++) {
        const sp = spacesCatalog[i];
        desired.push(makePill(sp.slug, sp.label, sp.activeCount));
      }
      reconcileRailChildren(els.railSpacePills, desired);
    }

    function renderRailSpaces(folders) {
      if (!els.railSpacesList) return;
      const existingBySlug = new Map();
      for (let i = 0; i < els.railSpacesList.children.length; i++) {
        const el = els.railSpacesList.children[i];
        const slug = el.getAttribute("data-space-slug");
        if (slug) existingBySlug.set(slug, el);
      }

      const desired = [];
      for (let i = 0; i < folders.length; i++) {
        const folder = folders[i];
        let wrap = existingBySlug.get(folder.slug);
        if (!wrap) {
          wrap = doc.createElement("div");
          wrap.className = "rail-space-folder";
          wrap.setAttribute("data-space-slug", folder.slug);

          const hdr = doc.createElement("button");
          hdr.type = "button";
          hdr.className = "rail-space-header";
          hdr.setAttribute("data-action", "toggle-space-folder");
          hdr.setAttribute("data-space-slug", folder.slug);

          const chev = doc.createElement("span");
          chev.className = "rail-space-chevron";
          chev.setAttribute("aria-hidden", "true");
          chev.textContent = "▸";

          const name = doc.createElement("span");
          name.className = "rail-space-name";

          const count = doc.createElement("span");
          count.className = "rail-count";

          hdr.appendChild(chev);
          hdr.appendChild(name);
          hdr.appendChild(count);

          const body = doc.createElement("div");
          body.className = "rail-space-children";

          wrap.appendChild(hdr);
          wrap.appendChild(body);
        }

        const collapsed = store.collapsedSpaces.has(folder.slug);
        wrap.classList.toggle("collapsed", collapsed);
        const hdr = wrap.children[0];
        const body = wrap.children[1];
        if (hdr) {
          hdr.setAttribute("aria-expanded", collapsed ? "false" : "true");
          if (hdr.children[1] && hdr.children[1].textContent !== folder.label) {
            hdr.children[1].textContent = folder.label;
          }
          if (hdr.children[2]) {
            const countText = String(folder.totalCount);
            if (hdr.children[2].textContent !== countText) hdr.children[2].textContent = countText;
          }
        }
        if (body) {
          if (collapsed) {
            if (body.children.length > 0) reconcileRailChildren(body, []);
          } else {
            const bucketKey = "space:" + folder.slug;
            const limit = railBucketLimits.get(bucketKey) || RAIL_SPACE_ITEM_CAP;
            const visible = folder.entries.slice(0, limit);
            const extraSpec =
              folder.entries.length > visible.length
                ? {
                    key: "more:" + bucketKey,
                    action: "rail-bucket-more",
                    bucketKey: bucketKey,
                    label: "Show more (" + (folder.entries.length - visible.length) + " more)",
                  }
                : null;
            renderRailEntries(body, visible, { extraBtnSpec: extraSpec });
          }
        }
        desired.push(wrap);
      }

      reconcileRailChildren(els.railSpacesList, desired);
    }

    function renderRail() {
      const w = store.work;
      const model = buildSidebarModel(w, {
        filter: store.railFilter,
        query: store.railSearch,
        spaceFilter: store.railSpaceFilter,
        pinnedSet: store.pinnedRailKeys,
        archivedSet: store.archivedRailKeys,
        railGroupMode: store.railGroupMode,
        spaces: store.spaces,
        artifacts: store.artifacts,
      });
      lastSidebarModel = model;
      lastClusterByKey = new Map();

      if (els.navAssistant) {
        els.navAssistant.classList.toggle("active", store.activeThread.type === "assistant");
      }
      if (els.navNeedsBadge) {
        const needsTotal = model.ambient.needsYouCount;
        els.navNeedsBadge.classList.toggle("hidden", needsTotal === 0);
        if (els.navNeedsBadgeCount) els.navNeedsBadgeCount.textContent = String(needsTotal);
      }
      if (els.navWork) {
        els.navWork.classList.toggle("active", store.activeThread.type === "work");
      }

      // Search box clear button & "/" hint
      if (els.railSearchClearBtn) {
        els.railSearchClearBtn.classList.toggle("hidden", !store.railSearch);
      }
      if (els.railSearchKbd) {
        els.railSearchKbd.classList.toggle("hidden", Boolean(store.railSearch));
      }

      // Sync filter pills active state & Needs You pill count
      if (els.railFilterPills) {
        const pills = els.railFilterPills.querySelectorAll('[data-action="rail-filter"]');
        for (let i = 0; i < pills.length; i++) {
          const p = pills[i];
          const isAct = p.getAttribute("data-filter") === store.railFilter;
          p.classList.toggle("active", isAct);
          p.setAttribute("aria-selected", isAct ? "true" : "false");
        }
      }
      if (els.railPillNeedsCount) {
        const nc = model.ambient.needsYouCount;
        els.railPillNeedsCount.textContent = String(nc);
        els.railPillNeedsCount.classList.toggle("hidden", nc === 0);
      }

      // Workspace switcher pills
      renderRailSpacePills(model.spacesCatalog, store.railSpaceFilter);

      // Prominent top Artifacts section
      renderRailArtifacts(model.artifacts);

      // Capped Needs You triage queue
      if (els.railNeedsYouSection) {
        const hasNeeds = model.needsYou.length > 0;
        els.railNeedsYouSection.classList.toggle("hidden", !hasNeeds);
        if (els.railNeedsYouCount)
          els.railNeedsYouCount.textContent = String(model.needsYou.length);
        const capNeeds =
          !railNeedsExpanded &&
          !model.hasQuery &&
          model.filter === "all" &&
          model.needsYou.length > RAIL_NEEDS_CAP;
        const visNeeds = capNeeds ? model.needsYou.slice(0, RAIL_NEEDS_CAP) : model.needsYou;
        const moreNeeds =
          model.needsYou.length > RAIL_NEEDS_CAP && !model.hasQuery && model.filter === "all"
            ? {
                key: "toggle-needs-all",
                action: "toggle-needs-all",
                expanded: railNeedsExpanded,
                label: railNeedsExpanded
                  ? "Show fewer decisions"
                  : "Show " + (model.needsYou.length - RAIL_NEEDS_CAP) + " more decisions",
              }
            : null;
        renderRailEntries(els.railNeedsYouList, visNeeds, { extraBtnSpec: moreNeeds });
      }

      // Pinned / Favorites section
      if (els.railPinnedSection) {
        const hasPinned = model.pinned.length > 0;
        els.railPinnedSection.classList.toggle("hidden", !hasPinned);
        if (els.railPinnedCount) els.railPinnedCount.textContent = String(model.pinned.length);
        renderRailEntries(els.railPinnedList, model.pinned, { keyPrefix: "pin" });
      }

      const useSpaces = model.effectiveMode === "spaces" && model.folders.length > 0;

      if (els.railGroupBar) {
        const showToggle =
          model.canToggleSpaces &&
          (model.folders.length > 0 ||
            model.active.length > 0 ||
            model.waiting.length > 0 ||
            model.recent.length > 0);
        els.railGroupBar.classList.toggle("hidden", !showToggle);
        if (els.railGroupCaption) {
          els.railGroupCaption.textContent = useSpaces ? "Spaces" : "Status";
        }
        if (els.railGroupToggleBtn) {
          els.railGroupToggleBtn.textContent = useSpaces ? "By status" : "By spaces";
        }
      }

      if (els.railSpacesList) {
        els.railSpacesList.classList.toggle("hidden", !useSpaces);
        renderRailSpaces(useSpaces ? model.folders : []);
      }

      const renderBucket = function (sectionEl, countEl, listEl, entries, bucketKey, defaultCap) {
        if (!sectionEl) return;
        const has = entries.length > 0;
        sectionEl.classList.toggle("hidden", !has);
        if (countEl) countEl.textContent = String(entries.length);
        if (!has) {
          renderRailEntries(listEl, []);
          return;
        }
        const limit = railBucketLimits.get(bucketKey) || defaultCap;
        const visible = entries.slice(0, limit);
        const extraSpec =
          entries.length > visible.length
            ? {
                key: "more:" + bucketKey,
                action: "rail-bucket-more",
                bucketKey: bucketKey,
                label: "Show more (" + (entries.length - visible.length) + " more)",
              }
            : null;
        renderRailEntries(listEl, visible, { extraBtnSpec: extraSpec });
      };

      renderBucket(
        els.railActiveSection,
        els.railActiveCount,
        els.railActiveList,
        useSpaces ? [] : model.active,
        "active",
        RAIL_BUCKET_ITEM_CAP
      );
      renderBucket(
        els.railWaitingSection,
        els.railWaitingCount,
        els.railWaitingList,
        useSpaces ? [] : model.waiting,
        "waiting",
        RAIL_BUCKET_ITEM_CAP
      );
      renderBucket(
        els.railScheduledSection,
        els.railScheduledCount,
        els.railScheduledList,
        model.scheduled,
        "scheduled",
        RAIL_BUCKET_ITEM_CAP
      );

      if (els.railRecentSection) {
        const recentEntries = useSpaces ? [] : model.recent;
        els.railRecentSection.classList.toggle("hidden", recentEntries.length === 0);
        if (els.railRecentCount) els.railRecentCount.textContent = String(recentEntries.length);
        const limit = recentRailExpanded ? railBucketLimits.get("recent") || 50 : RECENT_RAIL_LIMIT;
        const visibleRecent = recentEntries.slice(0, limit);
        const overflow = recentEntries.length > visibleRecent.length;
        const moreSpec = overflow
          ? {
              key: "toggle-recent-all",
              action: "toggle-recent-all",
              expanded: recentRailExpanded,
              label: "Show more (" + (recentEntries.length - visibleRecent.length) + " more)",
            }
          : recentRailExpanded && recentEntries.length > RECENT_RAIL_LIMIT
            ? {
                key: "toggle-recent-all",
                action: "toggle-recent-all",
                expanded: true,
                label: "Show less",
              }
            : null;
        renderRailEntries(els.railRecentList, visibleRecent, { extraBtnSpec: moreSpec });
      }

      if (els.railArchivedSection) {
        const hasArch = model.archived.length > 0;
        els.railArchivedSection.classList.toggle("hidden", !hasArch);
        if (els.railArchivedCount)
          els.railArchivedCount.textContent = String(model.archived.length);
        const archLimit = railBucketLimits.get("archived") || RAIL_BUCKET_ITEM_CAP;
        const visArch = model.archived.slice(0, archLimit);
        const moreArch =
          model.archived.length > visArch.length
            ? {
                key: "more:archived",
                action: "rail-bucket-more",
                bucketKey: "archived",
                label: "Show more (" + (model.archived.length - visArch.length) + " more)",
              }
            : null;
        renderRailEntries(els.railArchivedList, visArch, {
          archivedView: true,
          extraBtnSpec: moreArch,
        });
      }

      // Calm empty state when search/filter matches nothing
      if (els.railEmptyState) {
        const totalRendered =
          model.artifacts.length +
          model.needsYou.length +
          model.pinned.length +
          model.folders.length +
          model.active.length +
          model.waiting.length +
          model.scheduled.length +
          model.recent.length +
          model.archived.length;
        const showEmpty =
          totalRendered === 0 &&
          (model.hasQuery || model.filter !== "all" || Boolean(model.spaceFilter));
        els.railEmptyState.classList.toggle("hidden", !showEmpty);
        if (showEmpty && els.railEmptyText) {
          if (model.hasQuery)
            els.railEmptyText.textContent = 'No matches for "' + store.railSearch.trim() + '"';
          else if (model.filter === "pinned")
            els.railEmptyText.textContent =
              "No pinned items yet. Hover any row and click ☆ to pin.";
          else if (model.filter === "archived")
            els.railEmptyText.textContent = "No archived items.";
          else if (model.filter === "needs_you")
            els.railEmptyText.textContent = "Nothing needs your decision right now.";
          else els.railEmptyText.textContent = "No active work in this view.";
        }
        if (els.railEmptyResetBtn) {
          els.railEmptyResetBtn.classList.toggle("hidden", !showEmpty);
        }
      }

      // Ambient Truth Bar (always honest live count across collapsed clusters)
      if (els.railAmbientText) {
        els.railAmbientText.textContent = model.ambient.label;
      }
      if (els.railAmbientDot) {
        els.railAmbientDot.classList.toggle("is-needs", model.ambient.needsYouCount > 0);
        els.railAmbientDot.classList.toggle(
          "is-live",
          model.ambient.needsYouCount === 0 && model.ambient.workingCount > 0
        );
      }
      if (els.railAmbientArchiveBtn) {
        const ac = model.ambient.archivedCount;
        els.railAmbientArchiveBtn.classList.toggle("hidden", ac === 0);
        els.railAmbientArchiveBtn.textContent = ac + " archived";
      }

      if (els.mobileNeedsDot) {
        els.mobileNeedsDot.classList.toggle("hidden", model.ambient.needsYouCount === 0);
      }

      if (activeClusterSheetKey) {
        renderClusterSheet();
      }
    }

    function renderHeader() {
      const isDelegation = store.activeThread.type === "delegation";
      const isWork = store.activeThread.type === "work";
      const isNotFound = store.activeThread.type === "not_found";
      if (els.backToAssistantBtn)
        els.backToAssistantBtn.classList.toggle("hidden", !isDelegation && !isWork && !isNotFound);
      if (els.headerReviewBtn) els.headerReviewBtn.classList.toggle("hidden", !isDelegation);

      if (isNotFound) {
        const isAmbiguous = Boolean(
          currentRoute &&
            currentRoute.kind === "delegation" &&
            currentRoute.resolution === "ambiguous"
        );
        if (els.headerTitle)
          els.headerTitle.textContent = isAmbiguous ? "Choose Work Item" : "Not Found";
        renderAmbientPill();
        return;
      }

      if (isWork) {
        const spaceLbl =
          currentRoute && currentRoute.kind === "work" && currentRoute.spaceLabel
            ? currentRoute.spaceLabel
            : "";
        if (els.headerTitle) els.headerTitle.textContent = spaceLbl ? "Work · " + spaceLbl : "Work";
      } else if (!isDelegation) {
        if (els.headerTitle) els.headerTitle.textContent = "Assistant";
      } else {
        const id = store.activeThread.id;
        const summary = findWorkJob(id);
        const detail = store.delegationDetails.get(id);
        const item = mergeWorkSummaryAndDetail(summary, detail) || {};
        if (els.headerTitle)
          els.headerTitle.textContent = humanizeJobTitle(
            item.title || resolveDelegationLabel(id),
            56
          );
      }
      renderAmbientPill();
    }

    function formatResolutionVerb(action) {
      switch (String(action || "").toLowerCase()) {
        case "approved":
          return "Approved";
        case "cancelled":
          return "Cancelled";
        case "done":
        case "handled":
          return "Marked done";
        case "steered":
          return "Steered";
        default:
          return "Resolved";
      }
    }

    function recordGhostResolution(res) {
      if (!res || !res.delegation_id) return;
      const id = res.delegation_id;
      if (ghostTimers.has(id)) {
        win.clearTimeout(ghostTimers.get(id));
      }
      store.ghostResolutions.set(id, {
        delegation_id: id,
        action: res.action || "resolved",
        surface_label: res.surface_label || "another surface",
        title: res.title || resolveDelegationLabel(id),
        answer: res.answer,
      });
      const t = win.setTimeout(function () {
        ghostTimers.delete(id);
        store.ghostResolutions.delete(id);
        refreshDecisions();
      }, 5000);
      ghostTimers.set(id, t);
    }

    function refreshDecisions() {
      if (store.activeThread.type === "assistant") renderAssistantStream(true);
      else if (store.activeThread.type === "work") renderWorkDashboard();
      else renderDelegationStream();
    }

    function renderReceipt(host, receipt) {
      const pill = doc.createElement("div");
      pill.className = "ghost-resolution-pill";
      pill.setAttribute("role", "status");
      const current = findWorkJob(receipt.delegation_id);
      const verb = receipt.answer
        ? "Answered · " + receipt.answer
        : formatResolutionVerb(receipt.action) + " on " + receipt.surface_label;
      pill.textContent =
        "✓ " +
        receipt.title +
        " · " +
        verb +
        (current && current.state === "running" ? " · Running" : "");
      host.appendChild(pill);
    }

    function renderJobDecision(host, job, choices) {
      if (!host) return;
      const show = job.state === "needs_you" && answered.get(job.id) !== approvalRevisionKey(job);
      patchApprovalHost(host, show ? [{ job, choices }] : []);
      const receipt = store.ghostResolutions.get(job.id);
      if (!show && receipt) renderReceipt(host, receipt);
    }

    function focusQuestion(card) {
      if (!card) return;
      cancelBottomScroll();
      card.scrollIntoView({ block: "center" });
      card.querySelector(".btn-choice").focus({ preventScroll: true });
    }

    function renderNeedsYouStrip() {
      renderAmbientPill();
    }

    function threadScrollKey(thread) {
      if (!thread) return "assistant";
      if (thread.type === "delegation") return "delegation:" + (thread.id || "");
      return thread.type || "assistant";
    }

    function saveCurrentThreadScrollState() {
      const key = threadScrollKey(store.activeThread);
      if (store.activeThread.type === "work") {
        if (els.wdListPane) {
          threadScrollState.set(key, {
            scrollTop: els.wdListPane.scrollTop || 0,
            pinnedToBottom: false,
          });
        }
        return;
      }
      if (!els.stream) return;
      const pinned =
        store.activeThread.type === "assistant" ? streamPinnedToBottom || isNearBottom() : false;
      threadScrollState.set(key, {
        scrollTop: els.stream.scrollTop || 0,
        pinnedToBottom: pinned,
      });
    }

    function restoreThreadScrollState(thread) {
      const key = threadScrollKey(thread);
      const saved = threadScrollState.get(key);
      if (thread.type === "work") {
        cancelBottomScroll();
        if (els.wdListPane && saved) {
          els.wdListPane.scrollTop = saved.scrollTop;
        }
        return;
      }
      if (!els.stream) return;
      if (thread.type === "assistant") {
        if (!saved || saved.pinnedToBottom) {
          scrollToBottom(false);
        } else {
          cancelBottomScroll();
          streamPinnedToBottom = false;
          els.stream.scrollTop = saved.scrollTop;
          updateJumpLatestPill();
        }
      } else if (saved) {
        cancelBottomScroll();
        els.stream.scrollTop = saved.scrollTop;
      } else {
        cancelBottomScroll();
        els.stream.scrollTop = 0;
      }
    }

    function openWorkDashboard(opts) {
      const options = opts && typeof opts === "object" ? opts : {};
      const hasExplicitTab = options.tab === "now" || options.tab === "recent";
      const hasExplicitSpace = typeof options.spaceSlug === "string";
      const hasExplicitQuery = typeof options.query === "string";
      const hasExplicitSelected = typeof options.selectedId === "string";
      const nextUrl = buildWorkUrl({
        tab: hasExplicitTab
          ? options.tab
          : currentRoute && currentRoute.kind === "work"
            ? currentRoute.tab
            : "now",
        spaceSlug: hasExplicitSpace
          ? options.spaceSlug
          : currentRoute && currentRoute.kind === "work"
            ? currentRoute.spaceSlug
            : "",
        query: hasExplicitQuery
          ? options.query
          : currentRoute && currentRoute.kind === "work"
            ? currentRoute.query
            : "",
        selectedId: hasExplicitSelected ? options.selectedId : "",
      });
      const nav = router.navigate(nextUrl, { replace: Boolean(options.replace) });
      if (!nav.changed) {
        reconcileRoute();
        renderAll();
        const selId = getActiveWorkSelectedId();
        if (selId) maybeFetchWorkDashboardDetail(selId);
      }
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
    }

    function renderWorkDashboard() {
      if (!els.workDashboard) return;
      const isWork = store.activeThread.type === "work";
      const isNotFound = store.activeThread.type === "not_found";
      els.workDashboard.classList.toggle("hidden", !isWork);
      if (els.stream) els.stream.classList.toggle("hidden", isWork);
      if (els.composerDock) els.composerDock.classList.toggle("hidden", isWork || isNotFound);
      if (!isWork) return;

      const wdTab = getWorkTab();
      const wdSpaceSlug = getWorkSpaceSlug();

      const w = store.work;
      const nowTotal = w.needs_you.length + w.active.length + w.waiting.length;
      const recentTotal = w.recent.length;
      if (els.wdTabNow) {
        els.wdTabNow.classList.toggle("active", wdTab === "now");
        els.wdTabNow.setAttribute("aria-selected", wdTab === "now" ? "true" : "false");
      }
      if (els.wdTabRecent) {
        els.wdTabRecent.classList.toggle("active", wdTab === "recent");
        els.wdTabRecent.setAttribute("aria-selected", wdTab === "recent" ? "true" : "false");
      }
      if (els.wdTabNowCount) els.wdTabNowCount.textContent = String(nowTotal);
      if (els.wdTabRecentCount) els.wdTabRecentCount.textContent = String(recentTotal);

      // Space filter chips
      if (els.wdSpaceBar) {
        const spaceSlugs = new Map();
        for (const sp of normalizeSpaces(store.spaces || [])) spaceSlugs.set(sp.slug, sp.label);
        for (const j of w.jobs || []) {
          const slug = resolveJobSpaceSlug(j, store.spaces);
          if (!isWorktreeSlug(slug) && !spaceSlugs.has(slug)) {
            spaceSlugs.set(slug, slug === "assistant" ? "Assistant" : slug);
          }
        }
        const entries = Array.from(spaceSlugs.entries());
        const showSpaces = entries.length >= 2 || Boolean(wdSpaceSlug);
        els.wdSpaceBar.classList.toggle("hidden", !showSpaces);
        if (showSpaces) {
          let barHtml =
            '<button type="button" class="wd-space-chip' +
            (!wdSpaceSlug ? " active" : "") +
            '" data-action="wd-space" data-space-slug="">All spaces</button>';
          for (const [slug, label] of entries) {
            barHtml +=
              '<button type="button" class="wd-space-chip' +
              (wdSpaceSlug === slug ? " active" : "") +
              '" data-action="wd-space" data-space-slug="' +
              escapeHtml(slug) +
              '">' +
              escapeHtml(label) +
              "</button>";
          }
          els.wdSpaceBar.innerHTML = barHtml;
        }
      }

      const selection = getEffectiveWorkSelection();
      const filtered = selection.filtered;
      const wdSelectedId = selection.selectedId;

      if (els.wdSplit) {
        const mobileDetailOpen = Boolean(
          currentRoute && currentRoute.kind === "work" && currentRoute.selectedRef && wdSelectedId
        );
        els.wdSplit.classList.toggle("mobile-detail-open", mobileDetailOpen);
      }

      // Render left list pane (grouped status lanes)
      if (els.wdListPane) {
        if (filtered.lanes.length === 0) {
          els.wdListPane.innerHTML =
            '<div class="wd-empty">No matching work items in ' +
            escapeHtml(wdTab === "now" ? "Now" : "Recent") +
            ".</div>";
        } else {
          let listHtml = "";
          for (const lane of filtered.lanes) {
            listHtml +=
              '<div class="wd-lane">' +
              '<div class="wd-lane-head' +
              (lane.isNeeds ? " is-needs" : "") +
              '">' +
              "<span>" +
              escapeHtml(lane.label) +
              "</span>" +
              '<span class="wd-lane-count">' +
              lane.jobs.length +
              "</span>" +
              "</div>";
            for (const job of lane.jobs) {
              const selected = job.id === wdSelectedId;
              const handle = job.handle || (job.numeric_id ? "#" + job.numeric_id : "");
              const slug = resolveJobSpaceSlug(job, store.spaces);
              const snippet =
                job.blocker_text || job.blocker || job.progress || job.outcome || job.goal || "";
              listHtml +=
                '<button type="button" class="wd-row' +
                (selected ? " selected" : "") +
                '" data-action="wd-select" data-delegation-id="' +
                escapeHtml(job.id) +
                '">' +
                '<div class="wd-row-top">' +
                '<span class="' +
                dotClassForState(job.state, job) +
                '" aria-hidden="true"></span>' +
                '<span class="wd-row-title">' +
                escapeHtml(job.title || job.id) +
                "</span>" +
                (handle ? '<span class="wd-row-handle">' + escapeHtml(handle) + "</span>" : "") +
                "</div>" +
                '<div class="wd-row-sub">' +
                '<span class="wd-space-tag">' +
                escapeHtml(slug) +
                "</span>" +
                '<span class="wd-row-snippet">' +
                escapeHtml(String(snippet).slice(0, 120)) +
                "</span>" +
                "</div>" +
                "</button>";
            }
            listHtml += "</div>";
          }
          els.wdListPane.innerHTML = listHtml;
        }
      }

      // Render right live preview & inline actions pane without tearing down the active reply input
      if (els.wdDetailPane) {
        if (!wdSelectedId) {
          if (els.wdDetailPane._wdRenderedId !== "") {
            els.wdDetailPane._wdRenderedId = "";
            els.wdDetailPane.innerHTML =
              '<div class="wd-empty">Select a delegation to preview progress, review artifacts, or take action.</div>';
          }
          return;
        }
        const summary = findWorkJob(wdSelectedId);
        const detail = store.delegationDetails.get(wdSelectedId);
        const item = mergeWorkSummaryAndDetail(summary, detail) || { id: wdSelectedId };
        const handle = item.handle || (item.numeric_id ? "#" + item.numeric_id : "");
        const effState = jobDisplayState(item);
        const rawState = item.state || item.own_state || "";
        const slug = resolveJobSpaceSlug(item);
        const revNum = extractDelegationRev(item);
        const rev = revNum != null ? String(revNum) : "";
        const seq =
          item.guard && item.guard.decision_seq != null
            ? item.guard.decision_seq
            : item.decision_seq != null
              ? item.decision_seq
              : "";
        const choices =
          rawState === "needs_you" && Array.isArray(item.question_choices)
            ? item.question_choices
            : [];
        const isActive =
          rawState === "running" ||
          rawState === "queued" ||
          rawState === "waiting" ||
          rawState === "needs_you" ||
          rawState === "paused" ||
          rawState === "scheduled";
        const detailErr = store.delegationErrors.get(wdSelectedId);
        const showDetailError = Boolean(
          detailErr && (!detail || detailErr.rev === extractDelegationRev(summary))
        );

        let actionBtns = "";
        if (rawState === "ready") {
          actionBtns +=
            '<button type="button" class="wd-action-btn is-primary" data-action="wd-done" data-delegation-id="' +
            escapeHtml(item.id) +
            (rev !== "" ? '" data-rev="' + escapeHtml(rev) : "") +
            '">Mark Done</button>';
        }
        if (isActive) {
          actionBtns +=
            '<button type="button" class="wd-action-btn is-danger" data-action="wd-cancel" data-delegation-id="' +
            escapeHtml(item.id) +
            '">Cancel</button>';
        }
        actionBtns +=
          '<button type="button" class="wd-action-btn" data-action="wd-review" data-delegation-id="' +
          escapeHtml(item.id) +
          '">Review</button>' +
          '<button type="button" class="wd-action-btn" data-action="open-delegation" data-delegation-id="' +
          escapeHtml(item.id) +
          '">Open Thread</button>';

        const errorBannerHtml = showDetailError
          ? '<div class="wd-detail-error" role="status">' +
            "<span>" +
            escapeHtml(detailErr.message || "Could not load full details.") +
            " Showing summary.</span>" +
            '<button type="button" class="quiet-inline-btn" data-action="wd-retry-detail" data-delegation-id="' +
            escapeHtml(item.id) +
            '">Retry</button>' +
            "</div>"
          : "";

        const blocker = item.blocker_text || item.blocker || "";
        const outcome = item.outcome || item.summary || item.progress || "";
        const events = Array.isArray(item.events) ? item.events.slice(-6) : [];
        const eventsHtml =
          events.length > 0
            ? '<div class="wd-detail-section">' +
              '<div class="wd-detail-label">Recent Activity</div>' +
              events
                .map(function (ev) {
                  const kind = eventKindLabel(ev.kind);
                  const txt = String(ev.text || "").trim();
                  if (!txt) return "";
                  return (
                    '<div class="system-pill"><strong>' +
                    escapeHtml(kind) +
                    ":</strong> " +
                    escapeHtml(txt.slice(0, 220)) +
                    "</div>"
                  );
                })
                .filter(Boolean)
                .join("") +
              "</div>"
            : "";

        const topHtml =
          '<div class="wd-detail-header">' +
          "<div>" +
          '<h2 class="wd-detail-title">' +
          escapeHtml(item.title || item.id) +
          "</h2>" +
          '<div class="wd-detail-meta">' +
          '<span class="wd-pill state-' +
          escapeHtml(effState) +
          '">' +
          escapeHtml(stateLabel(effState, item)) +
          "</span>" +
          '<span class="wd-space-tag">' +
          escapeHtml(slug) +
          "</span>" +
          (handle ? "<span>" + escapeHtml(handle) + "</span>" : "") +
          (item.branch_name || item.branch
            ? "<span>" + escapeHtml(item.branch_name || item.branch) + "</span>"
            : "") +
          "</div>" +
          "</div>" +
          '<div class="wd-detail-actions">' +
          actionBtns +
          "</div>" +
          "</div>" +
          errorBannerHtml +
          (blocker && rawState !== "needs_you"
            ? '<div class="wd-detail-section"><div class="prose">' +
              renderProseMarkdown(blocker) +
              "</div></div>"
            : "");

        const bottomHtml =
          (item.goal
            ? '<div class="wd-detail-section"><div class="wd-detail-label">Goal</div><div class="prose">' +
              renderProseMarkdown(item.goal) +
              "</div></div>"
            : "") +
          (outcome
            ? '<div class="wd-detail-section"><div class="wd-detail-label">Latest Update</div><div class="prose">' +
              renderProseMarkdown(outcome) +
              "</div></div>"
            : "") +
          eventsHtml;

        let shell = els.wdDetailPane.querySelector
          ? els.wdDetailPane.querySelector(".wd-detail-shell")
          : null;
        const currentShellId = shell ? shell.getAttribute("data-wd-detail-id") : "";

        if (!shell || currentShellId !== item.id) {
          // Persist any unsaved text from the previous delegation's input before switching shells
          if (shell && currentShellId) {
            const prevInput = shell.querySelector(".wd-inline-input");
            if (prevInput) {
              if (prevInput.value) store.wdReplyDrafts.set(currentShellId, prevInput.value);
              else store.wdReplyDrafts.delete(currentShellId);
            }
          }
          els.wdDetailPane.innerHTML = "";
          shell = doc.createElement("div");
          shell.className = "wd-detail-shell";
          shell.setAttribute("data-wd-detail-id", item.id);

          const backBtn = doc.createElement("button");
          backBtn.type = "button";
          backBtn.className = "back-btn wd-detail-back";
          backBtn.setAttribute("data-action", "wd-mobile-back");
          backBtn.textContent = "← Back to Work";

          const topSlot = doc.createElement("div");
          topSlot.className = "wd-detail-top";

          const replySlot = doc.createElement("div");
          replySlot.className = "wd-detail-reply-slot";

          const bottomSlot = doc.createElement("div");
          bottomSlot.className = "wd-detail-bottom";

          shell.appendChild(backBtn);
          shell.appendChild(topSlot);
          const decisionSlot = doc.createElement("div");
          decisionSlot.className = "wd-decision";
          shell.appendChild(decisionSlot);
          shell.appendChild(replySlot);
          shell.appendChild(bottomSlot);
          els.wdDetailPane.appendChild(shell);
          els.wdDetailPane._wdRenderedId = item.id;
        }

        const topSlot = shell.querySelector(".wd-detail-top");
        if (topSlot && topSlot._lastHtml !== topHtml) {
          topSlot.innerHTML = topHtml;
          topSlot._lastHtml = topHtml;
        }

        renderJobDecision(shell.querySelector(".wd-decision"), item, choices);
        const replySlot = shell.querySelector(".wd-detail-reply-slot");
        if (replySlot) {
          if (isActive && rawState !== "needs_you") {
            const formMode = "steer";
            const labelText = "Steer";
            const placeholderText = "Send instructions…";
            const submitText = "Send";

            let form = replySlot.querySelector('form[data-action="wd-inline-submit"]');
            if (!form || form.getAttribute("data-delegation-id") !== item.id) {
              replySlot.innerHTML = "";
              const section = doc.createElement("div");
              section.className = "wd-detail-section";

              const labelEl = doc.createElement("div");
              labelEl.className = "wd-detail-label";
              labelEl.textContent = labelText;

              form = doc.createElement("form");
              form.className = "wd-inline-reply";
              form.setAttribute("data-action", "wd-inline-submit");
              form.setAttribute("data-delegation-id", item.id);
              form.setAttribute("data-mode", formMode);
              form.setAttribute("data-rev", rev);
              form.setAttribute("data-decision-seq", String(seq));

              const input = doc.createElement("input");
              input.type = "text";
              input.className = "wd-inline-input";
              input.name = "note";
              input.placeholder = placeholderText;
              input.autocomplete = "off";
              input.value = store.wdReplyDrafts.get(item.id) || "";

              const submitBtn = doc.createElement("button");
              submitBtn.type = "submit";
              submitBtn.className = "wd-action-btn is-primary";
              submitBtn.textContent = submitText;

              form.appendChild(input);
              form.appendChild(submitBtn);
              section.appendChild(labelEl);
              section.appendChild(form);
              replySlot.appendChild(section);
            } else {
              // Keep existing <form> and <input> nodes intact so focus & typed text survive updates!
              const labelEl = replySlot.querySelector(".wd-detail-label");
              if (labelEl && labelEl.textContent !== labelText) labelEl.textContent = labelText;
              if (form.getAttribute("data-mode") !== formMode)
                form.setAttribute("data-mode", formMode);
              if (form.getAttribute("data-rev") !== rev) form.setAttribute("data-rev", rev);
              if (form.getAttribute("data-decision-seq") !== String(seq))
                form.setAttribute("data-decision-seq", String(seq));
              const input = form.querySelector(".wd-inline-input");
              if (input && input.placeholder !== placeholderText)
                input.placeholder = placeholderText;
              const submitBtn = form.querySelector('button[type="submit"]');
              if (submitBtn && submitBtn.textContent !== submitText)
                submitBtn.textContent = submitText;
            }
          } else if (replySlot.firstElementChild || replySlot.innerHTML) {
            replySlot.innerHTML = "";
          }
        }

        const bottomSlot = shell.querySelector(".wd-detail-bottom");
        if (bottomSlot && bottomSlot._lastHtml !== bottomHtml) {
          bottomSlot.innerHTML = bottomHtml;
          bottomSlot._lastHtml = bottomHtml;
        }
      }
    }

    function renderConnectionTurnIndicator() {
      setConnectionStatus(store.connection);
    }

    function readingPosition() {
      if (
        store.activeThread.type !== "assistant" ||
        !els.stream?.getBoundingClientRect ||
        isFollowingBottom()
      )
        return null;
      const bounds = els.stream.getBoundingClientRect();
      for (const row of els.streamInner.querySelectorAll("[data-entry-id]")) {
        const rect = row.getBoundingClientRect();
        if (rect.bottom > bounds.top && rect.top < bounds.bottom) {
          return { id: row.getAttribute("data-entry-id"), offset: rect.top - bounds.top };
        }
      }
      return null;
    }

    function getStreamDistanceFromBottom() {
      if (!els.stream) return 0;
      const sh = Number(els.stream.scrollHeight) || 0;
      const st = Number(els.stream.scrollTop) || 0;
      const ch = Number(els.stream.clientHeight) || 0;
      return Math.max(0, sh - st - ch);
    }

    function isNearBottom() {
      if (!els.stream) return true;
      return els.stream.scrollHeight - els.stream.scrollTop - els.stream.clientHeight < 96;
    }

    function isFollowingBottom() {
      return isNearBottom() || bottomScroll.active;
    }

    function prefersReducedMotion() {
      try {
        return Boolean(
          typeof win.matchMedia === "function" &&
            win.matchMedia("(prefers-reduced-motion: reduce)").matches
        );
      } catch (_) {
        return false;
      }
    }

    function bottomScrollNowMs() {
      if (win.performance && typeof win.performance.now === "function") {
        return win.performance.now();
      }
      return Date.now();
    }

    function detachBottomScrollWatchers() {
      if (bottomScroll.rafId !== null) {
        if (typeof win.cancelAnimationFrame === "function") {
          win.cancelAnimationFrame(bottomScroll.rafId);
        }
        bottomScroll.rafId = null;
      }
      if (bottomScroll.resizeObserver) {
        try {
          bottomScroll.resizeObserver.disconnect();
        } catch (_) {}
        bottomScroll.resizeObserver = null;
      }
    }

    function recordBottomScrollSnapshot() {
      if (!els.stream) return;
      const curSh = Number(els.stream.scrollHeight) || 0;
      const curSt = Number(els.stream.scrollTop) || 0;
      const curDist = getStreamDistanceFromBottom();
      bottomScroll.lastScrollHeight = curSh;
      bottomScroll.lastScrollTop = curSt;
      bottomScroll.lastDistance = curDist;
      bottomScroll.lastObservedScrollTop = curSt;
    }

    function snapStreamToBottom() {
      if (!els.stream) return;
      if (typeof els.stream.scrollTo === "function") {
        els.stream.scrollTo({
          top: els.stream.scrollHeight,
          behavior: "auto",
        });
      } else {
        els.stream.scrollTop = els.stream.scrollHeight;
      }
    }

    function finishBottomScroll() {
      detachBottomScrollWatchers();
      bottomScroll.active = false;
      bottomScroll.mode = "idle";
      bottomScroll.token += 1;
      streamPinnedToBottom = isNearBottom();
      updateJumpLatestPill();
    }

    function cancelBottomScroll(opts) {
      if (!bottomScroll.active && bottomScroll.rafId === null && !bottomScroll.resizeObserver) {
        return false;
      }
      const wasSmooth = bottomScroll.mode === "smooth";
      detachBottomScrollWatchers();
      bottomScroll.active = false;
      bottomScroll.mode = "idle";
      bottomScroll.token += 1;
      const options = opts || {};
      if (options.userInitiated) {
        cancelPendingMobileScroll();
        if (wasSmooth && els.stream && typeof els.stream.scrollTo === "function") {
          els.stream.scrollTo({
            top: els.stream.scrollTop,
            behavior: "auto",
          });
        }
        streamPinnedToBottom = isNearBottom();
        updateJumpLatestPill();
      }
      return true;
    }

    function ensureBottomScrollTick(token) {
      if (bottomScroll.rafId !== null || typeof win.requestAnimationFrame !== "function") return;
      bottomScroll.rafId = win.requestAnimationFrame(function () {
        tickBottomScroll(token);
      });
    }

    function promoteSmoothBottomScrollToConverge() {
      if (!bottomScroll.active || bottomScroll.mode !== "smooth") return;
      bottomScroll.mode = "converge";
      bottomScroll.stableFrames = 0;
      bottomScroll.stallFrames = 0;
      bottomScroll.frames = 0;
      bottomScroll.startedAt = bottomScrollNowMs();
      if (getStreamDistanceFromBottom() > BOTTOM_SCROLL_SETTLE_PX) {
        snapStreamToBottom();
      }
      recordBottomScrollSnapshot();
      ensureBottomScrollTick(bottomScroll.token);
    }

    function attachBottomScrollResizeObserver(token) {
      if (bottomScroll.resizeObserver) return;
      if (typeof win.ResizeObserver !== "function" || !els.streamInner) return;
      try {
        const observer = new win.ResizeObserver(function () {
          if (!bottomScroll.active || bottomScroll.token !== token || !els.stream) return;
          const curSh = Number(els.stream.scrollHeight) || 0;
          if (bottomScroll.mode === "smooth") {
            if (curSh > bottomScroll.startScrollHeight + BOTTOM_SCROLL_SMOOTH_GROWTH_SNAP_PX) {
              promoteSmoothBottomScrollToConverge();
            }
            return;
          }
          if (
            getStreamDistanceFromBottom() > BOTTOM_SCROLL_SETTLE_PX ||
            curSh !== bottomScroll.lastScrollHeight
          ) {
            bottomScroll.stableFrames = 0;
            snapStreamToBottom();
            recordBottomScrollSnapshot();
            ensureBottomScrollTick(token);
          }
        });
        observer.observe(els.streamInner);
        bottomScroll.resizeObserver = observer;
      } catch (_) {
        bottomScroll.resizeObserver = null;
      }
    }

    function tickBottomScroll(token) {
      bottomScroll.rafId = null;
      if (!bottomScroll.active || bottomScroll.token !== token || !els.stream) return;

      bottomScroll.frames += 1;
      const elapsed = bottomScrollNowMs() - bottomScroll.startedAt;
      const curSh = Number(els.stream.scrollHeight) || 0;
      const curSt = Number(els.stream.scrollTop) || 0;
      const curDist = getStreamDistanceFromBottom();

      if (bottomScroll.mode === "smooth") {
        if (curSh > bottomScroll.startScrollHeight + BOTTOM_SCROLL_SMOOTH_GROWTH_SNAP_PX) {
          promoteSmoothBottomScrollToConverge();
          return;
        }
        if (curDist <= BOTTOM_SCROLL_SETTLE_PX) {
          promoteSmoothBottomScrollToConverge();
          return;
        }
        if (Math.abs(curSt - bottomScroll.lastObservedScrollTop) < 0.5) {
          bottomScroll.stallFrames += 1;
          if (bottomScroll.stallFrames >= BOTTOM_SCROLL_SMOOTH_STALL_FRAMES) {
            promoteSmoothBottomScrollToConverge();
            return;
          }
        } else {
          bottomScroll.stallFrames = 0;
        }
        bottomScroll.lastObservedScrollTop = curSt;
        bottomScroll.lastScrollHeight = curSh;
        if (curSt >= bottomScroll.lastScrollTop || curDist <= bottomScroll.lastDistance) {
          bottomScroll.lastScrollTop = curSt;
          bottomScroll.lastDistance = curDist;
        }
        if (bottomScroll.frames >= BOTTOM_SCROLL_MAX_FRAMES || elapsed >= BOTTOM_SCROLL_MAX_MS) {
          promoteSmoothBottomScrollToConverge();
          return;
        }
        ensureBottomScrollTick(token);
        return;
      }

      if (curDist > BOTTOM_SCROLL_SETTLE_PX || curSh !== bottomScroll.lastScrollHeight) {
        bottomScroll.stableFrames = 0;
        snapStreamToBottom();
        recordBottomScrollSnapshot();
      } else {
        bottomScroll.stableFrames += 1;
      }

      if (bottomScroll.stableFrames >= BOTTOM_SCROLL_STABLE_FRAMES) {
        finishBottomScroll();
        return;
      }
      if (bottomScroll.frames >= BOTTOM_SCROLL_MAX_FRAMES || elapsed >= BOTTOM_SCROLL_MAX_MS) {
        if (getStreamDistanceFromBottom() > BOTTOM_SCROLL_SETTLE_PX) {
          snapStreamToBottom();
        }
        finishBottomScroll();
        return;
      }
      ensureBottomScrollTick(token);
    }

    function scrollToBottom(smooth) {
      if (!els.stream || typeof els.stream.scrollTo !== "function") return;
      const dist = getStreamDistanceFromBottom();
      const ch = Number(els.stream.clientHeight) || 0;
      const smoothThreshold = Math.max(
        ch * BOTTOM_SCROLL_SMOOTH_MAX_DIST_MULTIPLIER,
        BOTTOM_SCROLL_SMOOTH_MIN_DIST_PX
      );
      const useSmooth = Boolean(
        smooth &&
          !prefersReducedMotion() &&
          dist > 0 &&
          dist <= smoothThreshold &&
          typeof win.requestAnimationFrame === "function"
      );

      streamPinnedToBottom = true;
      store.unreadNewCount = 0;

      if (!useSmooth && bottomScroll.active && bottomScroll.mode === "converge") {
        bottomScroll.startedAt = bottomScrollNowMs();
        bottomScroll.frames = 0;
        bottomScroll.stableFrames = 0;
        snapStreamToBottom();
        recordBottomScrollSnapshot();
        updateJumpLatestPill();
        ensureBottomScrollTick(bottomScroll.token);
        return;
      }

      detachBottomScrollWatchers();
      const token = bottomScroll.token + 1;
      bottomScroll.token = token;
      bottomScroll.active = true;
      bottomScroll.mode = useSmooth ? "smooth" : "converge";
      bottomScroll.startedAt = bottomScrollNowMs();
      bottomScroll.frames = 0;
      bottomScroll.stableFrames = 0;
      bottomScroll.stallFrames = 0;
      bottomScroll.startScrollHeight = Number(els.stream.scrollHeight) || 0;

      if (useSmooth) {
        recordBottomScrollSnapshot();
        els.stream.scrollTo({
          top: els.stream.scrollHeight,
          behavior: "smooth",
        });
        updateJumpLatestPill();
        attachBottomScrollResizeObserver(token);
        ensureBottomScrollTick(token);
        return;
      }

      snapStreamToBottom();
      recordBottomScrollSnapshot();
      updateJumpLatestPill();

      if (typeof win.requestAnimationFrame !== "function") {
        finishBottomScroll();
        return;
      }

      attachBottomScrollResizeObserver(token);
      ensureBottomScrollTick(token);
    }

    function resolveDelegationLabel(cleanId) {
      const job = findWorkJob(cleanId);
      if (!store.showInlineWorkSteps) {
        if (job && job.title) return humanizeJobTitle(job.title, 44);
        return "Background task";
      }
      if (job) {
        if (job.handle) return job.handle;
        if (job.numeric_id != null) return "#" + job.numeric_id;
      }
      const m = /^dlg_(\d+)$/.exec(cleanId);
      if (m) return "#" + m[1];
      return cleanId;
    }

    function cleanCalmProseText(raw) {
      const src = String(raw || "");
      if (
        store.showInlineWorkSteps ||
        (!src.includes("⋔") && !src.includes("#") && !src.includes("dlg_"))
      ) {
        return src;
      }
      const parts = src.split(/(^```[\s\S]*?^```|`[^`]+`)/gm);
      for (let i = 0; i < parts.length; i++) {
        if (i % 2 === 1) continue;
        let seg = parts[i];
        seg = seg.replace(/⋔\s*#(\d+)\s*\(([^)]{2,120})\)/g, function (_m, num, inner) {
          const cleanInner = humanizeJobTitle(inner, 64);
          return "[" + cleanInner + "](#delegation:dlg_" + num + ")";
        });
        seg = seg.replace(/⋔\s*#(\d+)\b/g, function (_m, num) {
          return "[[delegation:dlg_" + num + "]]";
        });
        seg = seg.replace(/\b(?:Task|Delegation|Job)\s+#(\d+)\b/gi, function (_m, num) {
          return "[[delegation:dlg_" + num + "]]";
        });
        parts[i] = seg;
      }
      return parts.join("");
    }

    function upgradeCalmDelegationLinks(html) {
      return String(html || "").replace(
        /<a\s+href="#delegation:(dlg_\d+)"[^>]*>([\s\S]*?)<\/a>/g,
        '<button type="button" class="delegation-link-inline" data-action="open-delegation" data-delegation-id="$1">$2</button>'
      );
    }

    function renderProseMarkdown(text, layoutOverride) {
      const prepared = cleanCalmProseText(text);
      const html = renderMarkdown(prepared, {
        layoutMode: layoutOverride || getEffectiveLayoutMode(store),
        resolveDelegationLabel: resolveDelegationLabel,
      });
      return store.showInlineWorkSteps ? html : upgradeCalmDelegationLinks(html);
    }

    function buildToolReasoningBodyHtml(card, fallbackCmd) {
      return formatToolReasoningBodyHtml(card, fallbackCmd, {
        toolReasoningMode: store.toolReasoningMode,
        toolReasoningLines: store.toolReasoningLines,
        resolveDelegationLabel: resolveDelegationLabel,
      });
    }

    function buildToolCardHtml(entry) {
      const card = entry.tool_card || {};
      const key = "tool_" + entry.id;
      const isOpen = store.openDisclosures.has(key);
      const state = normalizeToolState(card.state);
      const nested = usesNestedToolDot(card);
      const depth = Math.min(Math.max(Number(card.depth) || 0, 0), 3);
      const glyph = toolCardGlyph(card);
      const fallbackCmd = String(card.command || card.tool_name || entry.text || "tool")
        .replace(/\s+/g, " ")
        .trim();

      const body = buildToolReasoningBodyHtml(card, fallbackCmd);
      const elapsed = formatDuration(card.elapsed_ms);
      const toolName = String(card.tool_name || "").trim();

      const metaBadges = [];
      if (body.hasReasoning && toolName && !nested) {
        metaBadges.push('<span class="tool-meta-name">' + escapeHtml(toolName) + "</span>");
      }
      if (state === "running") {
        metaBadges.push('<span class="tool-meta-running">running…</span>');
      } else if (state === "failed") {
        const failTxt = card.exit_code != null ? "✗ exit " + card.exit_code : "✗ error";
        metaBadges.push('<span class="tool-meta-error">' + escapeHtml(failTxt) + "</span>");
      } else if (state === "denied") {
        metaBadges.push('<span class="tool-meta-error">✗ denied</span>');
      }
      if (elapsed && state !== "running") {
        metaBadges.push('<span class="tool-meta-elapsed">' + escapeHtml(elapsed) + "</span>");
      }

      const rawCommand = String(card.command || "").trimEnd();
      const rawOutput = String(card.output || "").trimEnd();
      const hasDetails = Boolean(rawCommand || rawOutput);
      const showFailedCmdPreview = state === "failed" && body.hasReasoning && rawCommand.length > 0;
      const failedCmdOneLine = showFailedCmdPreview ? rawCommand.replace(/\s+/g, " ").trim() : "";

      const detailSections = [];
      if (rawCommand) {
        detailSections.push(
          '<div class="tool-detail-section">' +
            '<div class="tool-detail-label">' +
            escapeHtml(toolName || "Command") +
            "</div>" +
            '<pre class="tool-detail-pre">' +
            escapeHtml(rawCommand) +
            "</pre>" +
            "</div>"
        );
      }
      if (rawOutput) {
        detailSections.push(
          '<div class="tool-detail-section">' +
            '<div class="tool-detail-label">Output</div>' +
            '<pre class="tool-detail-pre">' +
            escapeHtml(rawOutput) +
            "</pre>" +
            "</div>"
        );
      }
      if (detailSections.length === 0) {
        detailSections.push('<div class="tool-detail-empty">No command output recorded.</div>');
      }

      const depthCls = depth > 0 ? " tool-depth-" + depth : "";
      const nestedCls = nested ? " tool-nested" : "";

      return (
        '<div class="disclosure tool-card state-' +
        escapeHtml(state) +
        depthCls +
        nestedCls +
        (isOpen ? " open" : "") +
        '" data-disclosure-key="' +
        escapeHtml(key) +
        '">' +
        '<div class="disclosure-toggle tool-card-toggle" role="button" tabindex="0" data-action="toggle-disclosure" aria-expanded="' +
        (isOpen ? "true" : "false") +
        '">' +
        '<span class="tool-glyph state-' +
        escapeHtml(state) +
        (nested ? " nested-dot" : "") +
        '" aria-hidden="true">' +
        escapeHtml(glyph) +
        "</span>" +
        '<span class="tool-card-main">' +
        body.html +
        "</span>" +
        '<span class="tool-card-tail">' +
        (metaBadges.length
          ? '<span class="disclosure-meta tool-card-meta">' + metaBadges.join("") + "</span>"
          : "") +
        (hasDetails
          ? '<span class="disclosure-chevron tool-card-chevron" aria-hidden="true">▸</span>'
          : "") +
        "</span>" +
        "</div>" +
        (showFailedCmdPreview
          ? '<div class="tool-failed-cmd">' + escapeHtml(failedCmdOneLine) + "</div>"
          : "") +
        '<div class="disclosure-body tool-card-body">' +
        detailSections.join("") +
        "</div>" +
        "</div>"
      );
    }

    function buildReasoningHtml(entry) {
      const key = "reason_" + entry.id;
      const isOpen = store.openDisclosures.has(key);
      const raw = String(entry.text || "");
      const preview = raw.replace(/\s+/g, " ").trim();
      const shortPreview = preview.length > 96 ? preview.slice(0, 95) + "…" : preview;
      return (
        '<div class="disclosure reasoning-card' +
        (isOpen ? " open" : "") +
        '" data-disclosure-key="' +
        escapeHtml(key) +
        '">' +
        '<button type="button" class="disclosure-toggle reasoning-toggle" data-action="toggle-disclosure" aria-expanded="' +
        (isOpen ? "true" : "false") +
        '">' +
        '<span class="disclosure-chevron" aria-hidden="true">▸</span>' +
        '<span class="reasoning-tag">Thinking</span>' +
        (shortPreview
          ? '<span class="reasoning-preview">' + escapeHtml(shortPreview) + "</span>"
          : "") +
        "</button>" +
        '<div class="disclosure-body reasoning-disclosure-body"><div class="reasoning-body prose">' +
        renderProseMarkdown(raw) +
        "</div></div>" +
        "</div>"
      );
    }

    function buildFileIconSvg() {
      return (
        '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
        '<path d="M4.5 2h5.2L13 5.3V13a1 1 0 0 1-1 1H4.5a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/>' +
        '<path d="M9.5 2v3.5H13" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }

    function buildUserAttachmentsHtml(attachments, isPending) {
      if (!Array.isArray(attachments) || attachments.length === 0) return "";
      const parts = [];
      for (const att of attachments) {
        if (!att || typeof att !== "object") continue;
        const name = att.name || "attachment";
        const url = isSafeUploadUrl(att.url) ? att.url : "";
        const sizeLabel = formatBytes(att.size);
        if (att.is_image && url) {
          parts.push(
            '<button type="button" class="msg-att-img-btn" data-action="preview-attachment" data-url="' +
              escapeHtml(url) +
              '" data-name="' +
              escapeHtml(name) +
              '" title="' +
              escapeHtml(name) +
              '">' +
              '<img class="msg-att-thumb" src="' +
              escapeHtml(url) +
              '" alt="' +
              escapeHtml(name) +
              '" loading="lazy" />' +
              "</button>"
          );
        } else if (url) {
          parts.push(
            '<a class="msg-att-file" href="' +
              escapeHtml(url) +
              '" download="' +
              escapeHtml(name) +
              '" title="' +
              escapeHtml(name) +
              '">' +
              '<span class="msg-att-file-icon" aria-hidden="true">' +
              buildFileIconSvg() +
              "</span>" +
              '<span class="msg-att-file-name">' +
              escapeHtml(name) +
              "</span>" +
              (sizeLabel
                ? '<span class="msg-att-file-size">' + escapeHtml(sizeLabel) + "</span>"
                : "") +
              "</a>"
          );
        } else {
          parts.push(
            '<span class="msg-att-file">' +
              '<span class="msg-att-file-icon" aria-hidden="true">' +
              buildFileIconSvg() +
              "</span>" +
              '<span class="msg-att-file-name">' +
              escapeHtml(name) +
              "</span>" +
              (sizeLabel
                ? '<span class="msg-att-file-size">' + escapeHtml(sizeLabel) + "</span>"
                : "") +
              "</span>"
          );
        }
      }
      if (parts.length === 0) return "";
      return (
        '<div class="msg-user-attachments' +
        (isPending ? " pending" : "") +
        '">' +
        parts.join("") +
        "</div>"
      );
    }

    function openImageLightbox(url, name) {
      if (!els.imageLightboxBackdrop || !isSafeUploadUrl(url)) return;
      if (els.imageLightboxTitle) els.imageLightboxTitle.textContent = name || "Image";
      if (els.imageLightboxImg) {
        els.imageLightboxImg.src = url;
        els.imageLightboxImg.alt = name || "Attachment preview";
      }
      if (els.imageLightboxDownload) {
        els.imageLightboxDownload.href = url;
        els.imageLightboxDownload.setAttribute("download", name || "image");
      }
      els.imageLightboxBackdrop.classList.add("open");
      els.imageLightboxBackdrop.setAttribute("aria-hidden", "false");
    }

    function closeImageLightbox() {
      if (!els.imageLightboxBackdrop) return;
      els.imageLightboxBackdrop.classList.remove("open");
      els.imageLightboxBackdrop.setAttribute("aria-hidden", "true");
      if (els.imageLightboxImg) els.imageLightboxImg.removeAttribute("src");
    }

    function buildTurnFooterHtml(entryId, telemetry) {
      if (!telemetry) return "";
      const stepCount = telemetry.tools ? telemetry.tools.length : 0;
      const hasReasoning = telemetry.reasoning && telemetry.reasoning.length > 0;
      const hasHandoffs =
        (telemetry.handoffs && telemetry.handoffs.length > 0) ||
        (telemetry.delegationIds && telemetry.delegationIds.length > 0);
      const dur = telemetry.durationText || "";
      if (!stepCount && !hasReasoning && !hasHandoffs && !dur) return "";

      const parts = [];
      if (stepCount > 0) parts.push(stepCount + (stepCount === 1 ? " step" : " steps"));
      if (dur) parts.push(dur);
      const label = parts.length > 0 ? parts.join(" · ") : "Inspect work";

      const chips = [];
      if (telemetry.delegationIds && telemetry.delegationIds.length === 1) {
        const did = telemetry.delegationIds[0];
        const job = findWorkJob(did);
        if (job && job.title) {
          chips.push(
            '<button type="button" class="turn-artifact-chip" data-action="open-delegation" data-delegation-id="' +
              escapeHtml(did) +
              '">' +
              escapeHtml(humanizeJobTitle(job.title, 44)) +
              "</button>"
          );
        }
      }

      return (
        '<div class="turn-footer">' +
        chips.join("") +
        '<button type="button" class="turn-inspect-btn" data-action="inspect-turn" data-inspect-entry-id="' +
        escapeHtml(String(entryId)) +
        '">' +
        "<span>" +
        escapeHtml(label) +
        '</span><span aria-hidden="true">▸</span>' +
        "</button>" +
        "</div>"
      );
    }

    function buildNativeMetricCardHtml(card) {
      const cells = (card.metrics || [])
        .map(function (m) {
          return (
            '<div class="native-metric-cell">' +
            '<span class="native-metric-key">' +
            escapeHtml(m.key) +
            "</span>" +
            '<span class="native-metric-val">' +
            escapeHtml(m.value) +
            "</span>" +
            "</div>"
          );
        })
        .join("");
      return (
        '<div class="native-metric-card">' +
        '<div class="native-metric-head">' +
        '<span class="native-metric-title">' +
        escapeHtml(card.title) +
        "</span>" +
        (card.subtitle
          ? '<span class="native-metric-sub">' + escapeHtml(card.subtitle) + "</span>"
          : "") +
        "</div>" +
        (cells ? '<div class="native-metric-grid">' + cells + "</div>" : "") +
        "</div>"
      );
    }

    function buildEntryDom(entry, telemetry) {
      const wrapper = doc.createElement("div");
      wrapper.setAttribute("data-entry-id", String(entry.id));
      const effectiveRole = normalizeEntryRole(entry.role, entry.text, entry.attachments);

      if (effectiveRole === "user") {
        const isPending = Boolean(entry.pending);
        wrapper.className =
          "entry-row entry-user msg-user-wrap" + (isPending ? " is-optimistic" : "");
        if (entry.submission_id) {
          wrapper.setAttribute("data-submission-id", String(entry.submission_id));
        }
        const attsHtml = buildUserAttachmentsHtml(entry.attachments, false);
        const text = entry.text || "";
        const textHtml =
          text.length > 0 ? '<div class="msg-user-text">' + escapeHtml(text) + "</div>" : "";
        wrapper.innerHTML =
          '<div class="msg-user' +
          (isPending ? " pending" : "") +
          '">' +
          '<div class="msg-user-body">' +
          textHtml +
          attsHtml +
          "</div>" +
          "</div>" +
          (isPending ? '<div class="msg-user-meta">Sending…</div>' : "");
        return wrapper;
      }

      if (effectiveRole === "assistant") {
        wrapper.className = "entry-row entry-assistant msg-assistant";
        const eid = entry.id != null ? String(entry.id) : "";
        const footerHtml = !store.showInlineWorkSteps ? buildTurnFooterHtml(eid, telemetry) : "";
        wrapper.innerHTML =
          '<div class="prose">' + renderProseMarkdown(entry.text || "") + "</div>" + footerHtml;
        if (ade) ade.enhanceEntryElement(wrapper, entry);
        return wrapper;
      }

      if (effectiveRole === "reasoning") {
        wrapper.className = "entry-row entry-reasoning";
        wrapper.innerHTML = buildReasoningHtml(entry);
        return wrapper;
      }

      if (effectiveRole === "tool") {
        wrapper.className = "entry-row entry-tool";
        wrapper.innerHTML = buildToolCardHtml(entry);
        if (ade) ade.enhanceEntryElement(wrapper, entry);
        return wrapper;
      }

      if (effectiveRole === "delegation_queued") {
        wrapper.className = "entry-row entry-delegation-queued transcript-divider";
        const did = entry.delegation_id || "";
        const handle = did ? resolveDelegationLabel(did) : "";
        const rawLabel = String(entry.text || did || "Delegation queued").replace(/^[⋔↳]\s+/, "");
        wrapper.innerHTML =
          '<button type="button" class="transcript-divider-label transcript-divider-action" data-action="open-delegation" data-delegation-id="' +
          escapeHtml(did) +
          '">' +
          '<span aria-hidden="true">⋔</span> ' +
          escapeHtml(rawLabel) +
          " " +
          '<span class="transcript-divider-action-tail">' +
          (handle ? escapeHtml(handle) + " " : "") +
          '<span aria-hidden="true">›</span>' +
          "</span>" +
          "</button>";
        return wrapper;
      }

      if (effectiveRole === "handoff_sent") {
        wrapper.className = "entry-row entry-handoff transcript-divider";
        const formatted = formatSystemEventText(entry.text || "");
        wrapper.innerHTML =
          '<span class="transcript-divider-label"><span aria-hidden="true">↳</span> ' +
          renderInlineMarkdown(formatted, { resolveDelegationLabel: resolveDelegationLabel }) +
          "</span>";
        return wrapper;
      }

      if (effectiveRole === "turn_summary") {
        wrapper.className = "entry-row entry-turn-summary transcript-divider";
        wrapper.innerHTML =
          '<span class="transcript-divider-label">' + escapeHtml(entry.text || "") + "</span>";
        if (ade) ade.enhanceEntryElement(wrapper, entry);
        return wrapper;
      }

      const rawNotice = String(entry.text || "");
      const parsedStats = parseSimplexStatsText(rawNotice);
      if (parsedStats) {
        wrapper.className = "entry-row entry-notice entry-native-stats";
        wrapper.innerHTML = renderNativeStatsCardHtml(parsedStats);
        return wrapper;
      }
      const parsedCard = parseBoxDrawingCard(rawNotice);
      if (parsedCard) {
        wrapper.className = "entry-row entry-notice entry-metric-card";
        wrapper.innerHTML = buildNativeMetricCardHtml(parsedCard);
        return wrapper;
      }
      if (ANSI_SGR_TEST_RE.test(rawNotice)) {
        wrapper.className = "entry-row entry-notice entry-ansi-card";
        wrapper.innerHTML =
          '<pre class="ansi-terminal-card">' + renderAnsiTerminalHtml(rawNotice) + "</pre>";
        return wrapper;
      }
      wrapper.className = "entry-row entry-notice entry-system-event";
      const noticeText = formatSystemEventText(entry.text || "");
      wrapper.innerHTML =
        '<div class="system-event system-event-notice notice-row">' +
        '<span class="system-event-glyph notice-glyph" aria-hidden="true">·</span>' +
        '<span class="system-event-text">' +
        renderInlineMarkdown(noticeText, { resolveDelegationLabel: resolveDelegationLabel }) +
        "</span>" +
        "</div>";
      return wrapper;
    }

    function buildFailedSubmissionDom(rec) {
      const el = doc.createElement("div");
      el.className = "submit-error-row";
      el.setAttribute("data-failed-id", rec.submission_id);
      el.innerHTML =
        '<div class="submit-error-info">' +
        '<div class="submit-error-title">' +
        (rec.status === "delivery_unknown" ? "Delivery unknown · " : "Failed to send · ") +
        escapeHtml(rec.message) +
        "</div>" +
        (rec.text ? '<div class="submit-error-preview">' + escapeHtml(rec.text) + "</div>" : "") +
        "</div>" +
        '<div class="submit-error-actions">' +
        '<button type="button" class="btn-deny" data-action="edit-failed" data-failed-id="' +
        escapeHtml(rec.submission_id) +
        '">Edit</button>' +
        '<button type="button" class="btn-approve" data-action="retry-failed" data-failed-id="' +
        escapeHtml(rec.submission_id) +
        '">Retry</button>' +
        '<button type="button" class="ann-del" data-action="dismiss-failed" data-failed-id="' +
        escapeHtml(rec.submission_id) +
        '" aria-label="Dismiss">×</button>' +
        "</div>";
      return el;
    }

    function buildApprovalCardDom(job, choices) {
      const card = doc.createElement("div");
      card.className = "approval-entry";
      card.setAttribute("data-approval-id", job.id);
      card.innerHTML = `
        <div class="b3-block">
          <button type="button" class="b3-meta" data-action="open-delegation" data-delegation-id="${escapeHtml(job.id)}"></button>
          <div class="b3-prompt"></div>
          <div class="b3-choices" role="group" aria-label="Answer options"></div>
          <div class="b3-note-stale hidden" role="status">Question changed. Review your note before sending.</div>
          <input type="text" class="b3-note-input hidden" placeholder="Optional note…" aria-label="Optional approval note">
          <span class="b3-review-count hidden"></span>
          <div class="b3-footer">
            <button type="button" class="b3-toggle"></button>
            <button type="button" class="btn-primary" data-action="send-answer">Send answer</button>
          </div>
        </div>`;
      const note = card.querySelector(".b3-note-input");
      const toggle = card.querySelector(".b3-toggle");
      const submit = card.querySelector('[data-action="send-answer"]');
      function update() {
        patchApprovalCardDom(card, card.job, card.choices);
      }
      note.addEventListener("input", function () {
        setApprovalNoteDraft(store, job.id, card.getAttribute("data-approval-rev"), note.value);
        update();
      });
      toggle.addEventListener("click", function () {
        card.noteOpen = !card.noteOpen;
        if (!card.noteOpen) clearApprovalNoteDraft(store, job.id);
        update();
        if (card.noteOpen) {
          note.focus();
          submit.scrollIntoView?.({ block: "nearest" });
        }
      });
      submit.addEventListener("click", function () {
        const current = mergeWorkSummaryAndDetail(
          findWorkJob(job.id),
          store.delegationDetails.get(job.id)
        );
        if (
          !current ||
          current.state !== "needs_you" ||
          approvalRevisionKey(current) !== card.getAttribute("data-approval-rev")
        ) {
          showToast("Question changed. Review the latest version.");
          return;
        }
        const choice = decisions.get(job.id)?.value;
        if (!choice && !note.value.trim()) return;
        sendApprovalDecision(current, choice || "");
      });
      patchApprovalCardDom(card, job, choices);
      return card;
    }

    function patchApprovalCardDom(card, job, choices) {
      const key = approvalRevisionKey(job);
      card.job = job;
      card.choices = choices;
      card.setAttribute("data-approval-rev", key);
      const title = job.title || resolveDelegationLabel(job.id);
      const prompt =
        (job.question && job.question.prompt) || job.blocker_text || job.blocker || title;
      const meta = card.querySelector(".b3-meta");
      meta.textContent = title;
      meta.classList.toggle("hidden", store.activeThread.type !== "assistant" || title === prompt);
      card.querySelector(".b3-prompt").textContent = prompt;
      const options = choices && choices.length ? choices : ["approve", "deny"];
      const group = card.querySelector(".b3-choices");
      const signature = JSON.stringify([key, prompt, options]);
      if (group.signature !== signature) {
        if (decisions.get(job.id)?.signature !== signature) decisions.delete(job.id);
        group.signature = signature;
        group.innerHTML = "";
        options.forEach(function (value) {
          const btn = doc.createElement("button");
          btn.type = "button";
          btn.className = "btn-choice";
          btn.setAttribute("data-decision", value);
          btn.textContent =
            choices && choices.length ? value : value === "approve" ? "Approve" : "Deny";
          btn.addEventListener("click", function () {
            if (decisions.get(job.id)?.value === value) decisions.delete(job.id);
            else decisions.set(job.id, { signature, value });
            patchApprovalCardDom(card, card.job, card.choices);
          });
          group.appendChild(btn);
        });
      }
      const busy = submitting.has(job.id);
      const selected = decisions.get(job.id)?.value;
      for (const btn of group.children) {
        btn.setAttribute("aria-pressed", String(btn.getAttribute("data-decision") === selected));
        btn.disabled = busy;
      }
      const draft = getApprovalNoteDraft(store, job.id, key);
      const note = card.querySelector(".b3-note-input");
      const toggle = card.querySelector(".b3-toggle");
      const submit = card.querySelector('[data-action="send-answer"]');
      if (draft.text) card.noteOpen = true;
      const attached = store.reviewNotes.filter(function (n) {
        return n.threadId === job.id;
      });
      const count = card.querySelector(".b3-review-count");
      count.classList.toggle("hidden", !attached.length);
      count.textContent =
        attached.length +
        (attached.length === 1 ? " review note attached" : " review notes attached");
      card.querySelector(".b3-note-stale").classList.toggle("hidden", !draft.revChanged);
      note.classList.toggle("hidden", !card.noteOpen);
      note.placeholder = selected ? "Optional note…" : "Write your answer…";
      note.setAttribute("aria-label", selected ? "Optional approval note" : "Your answer");
      if (note.value !== draft.text) note.value = draft.text;
      note.disabled = toggle.disabled = busy;
      toggle.textContent = card.noteOpen
        ? selected
          ? "Remove note"
          : "Clear answer"
        : selected
          ? "+ Add note"
          : "Write answer";
      toggle.setAttribute("aria-expanded", String(Boolean(card.noteOpen)));
      submit.disabled = busy || (!selected && !draft.text.trim());
      submit.textContent = busy ? "Sending…" : "Send answer";
    }

    function patchApprovalHost(host, items) {
      if (!host) return;
      const existingById = new Map();
      for (let i = 0; i < host.children.length; i++) {
        const child = host.children[i];
        const aid = child.getAttribute("data-approval-id");
        if (aid) existingById.set(aid, child);
      }

      const desiredNodes = [];
      for (let i = 0; i < items.length; i++) {
        const item = items[i];
        const job = item.job;
        const choices = item.choices;
        let cardEl = existingById.get(job.id);
        if (cardEl) {
          patchApprovalCardDom(cardEl, job, choices);
        } else {
          cardEl = buildApprovalCardDom(job, choices);
        }
        desiredNodes.push(cardEl);
      }

      const desiredSet = new Set(desiredNodes);
      let cur = host.firstElementChild;
      while (cur) {
        const next = cur.nextElementSibling;
        if (!desiredSet.has(cur)) cur.remove();
        cur = next;
      }
      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const atPos = host.children[i] || null;
        if (atPos !== node) host.insertBefore(node, atPos);
      }
    }

    function renderSurfacedNeedsYou() {
      if (!els.streamInner || store.activeThread.type !== "assistant") return;
      let host = doc.getElementById("surfacedNeedsYouHost");
      const ghosts = Array.from(store.ghostResolutions.values());
      if (store.work.needs_you.length === 0 && ghosts.length === 0) {
        if (host) host.remove();
        renderNeedsYouStrip();
        return;
      }
      if (!host) {
        host = doc.createElement("div");
        host.id = "surfacedNeedsYouHost";
        els.streamInner.appendChild(host);
      } else if (host.parentNode !== els.streamInner) {
        els.streamInner.appendChild(host);
      }
      const items = store.work.needs_you
        .map(function (summary) {
          return mergeWorkSummaryAndDetail(summary, store.delegationDetails.get(summary.id));
        })
        .filter(function (job) {
          return job.state === "needs_you" && answered.get(job.id) !== approvalRevisionKey(job);
        })
        .map(function (job) {
          return { job: job, choices: job.question_choices };
        });
      patchApprovalHost(host, items);

      for (const g of ghosts) {
        if (
          !items.some(function (item) {
            return item.job.id === g.delegation_id;
          })
        )
          renderReceipt(host, g);
      }
      renderNeedsYouStrip();
    }

    function patchToolCardInPlace(wrapper, entry) {
      const cardEl = wrapper.querySelector(".tool-card");
      if (!cardEl) {
        wrapper.innerHTML = buildToolCardHtml(entry);
        return;
      }
      const temp = doc.createElement("div");
      temp.innerHTML = buildToolCardHtml(entry);
      const nextCard = temp.firstElementChild;
      if (!nextCard) return;

      cardEl.className = nextCard.className;

      const curToggle = cardEl.querySelector(".tool-card-toggle");
      const nextToggle = nextCard.querySelector(".tool-card-toggle");
      if (curToggle && nextToggle) {
        curToggle.setAttribute(
          "aria-expanded",
          nextToggle.getAttribute("aria-expanded") || "false"
        );
        const curGlyph = curToggle.querySelector(".tool-glyph");
        const nextGlyph = nextToggle.querySelector(".tool-glyph");
        if (curGlyph && nextGlyph) {
          curGlyph.className = nextGlyph.className;
          if (curGlyph.textContent !== nextGlyph.textContent)
            curGlyph.textContent = nextGlyph.textContent;
        }
        const curMain = curToggle.querySelector(".tool-card-main");
        const nextMain = nextToggle.querySelector(".tool-card-main");
        if (curMain && nextMain && curMain.innerHTML !== nextMain.innerHTML) {
          curMain.innerHTML = nextMain.innerHTML;
        }
        const curTail = curToggle.querySelector(".tool-card-tail");
        const nextTail = nextToggle.querySelector(".tool-card-tail");
        if (curTail && nextTail && curTail.innerHTML !== nextTail.innerHTML) {
          curTail.innerHTML = nextTail.innerHTML;
        }
      }

      const curFailed = cardEl.querySelector(".tool-failed-cmd");
      const nextFailed = nextCard.querySelector(".tool-failed-cmd");
      const curBody = cardEl.querySelector(".tool-card-body");
      if (nextFailed) {
        if (curFailed) {
          if (curFailed.textContent !== nextFailed.textContent)
            curFailed.textContent = nextFailed.textContent;
        } else if (curBody) {
          cardEl.insertBefore(nextFailed, curBody);
        } else {
          cardEl.appendChild(nextFailed);
        }
      } else if (curFailed) {
        curFailed.remove();
      }

      const nextBody = nextCard.querySelector(".tool-card-body");
      if (curBody && nextBody && curBody.innerHTML !== nextBody.innerHTML) {
        curBody.innerHTML = nextBody.innerHTML;
      }
      if (ade) ade.enhanceEntryElement(wrapper, entry);
    }

    function refreshToolGroupHeaderInPlace(groupEl) {
      if (!groupEl) return;
      const gkey = groupEl.getAttribute("data-tool-group-key");
      if (!gkey) return;
      const segments = buildStreamSegments(store.entries);
      const seg = segments.find(function (s) {
        return s.kind === "tool_group" && s.groupKey === gkey;
      });
      if (!seg) return;
      const expanded = store.expandedToolGroups.has(seg.groupKey);
      const durText = seg.totalDurationMs > 0 ? " · " + formatDuration(seg.totalDurationMs) : "";
      const metaText = durText ? durText.slice(3) + " · 0 errors" : "0 errors";
      const titleEl = groupEl.querySelector(".tool-step-group-title");
      const metaEl = groupEl.querySelector(".tool-step-group-meta");
      if (titleEl) titleEl.textContent = seg.count + " completed steps";
      if (metaEl) metaEl.textContent = metaText;
      groupEl._renderSig =
        seg.groupKey +
        "|" +
        seg.count +
        "|" +
        seg.totalDurationMs +
        "|" +
        (expanded ? "1" : "0") +
        "|" +
        store.layoutMode;
    }

    function reconcileToolRunForEntry(entry, existingEl) {
      if (!els.streamInner || !entry) return false;
      const idx = store.entries.findIndex(function (e) {
        return e === entry || (e && e.id === entry.id);
      });
      if (idx < 0) return false;

      const parentGroup =
        existingEl && existingEl.closest ? existingEl.closest(".tool-step-group") : null;
      const nowFoldable = isFoldableCompletedToolEntry(entry);

      let start = idx;
      let end = idx;

      // If entry was rendered inside an existing group, expand [start..end] to cover that group's members too
      if (parentGroup && parentGroup.querySelectorAll) {
        const groupCards = parentGroup.querySelectorAll("[data-entry-id]");
        for (let i = 0; i < groupCards.length; i++) {
          const cid = groupCards[i].getAttribute("data-entry-id");
          const cIdx = store.entries.findIndex(function (e) {
            return e && String(e.id) === cid;
          });
          if (cIdx >= 0) {
            if (cIdx < start) start = cIdx;
            if (cIdx > end) end = cIdx;
          }
        }
      }

      while (start > 0 && isFoldableCompletedToolEntry(store.entries[start - 1])) {
        start -= 1;
      }
      while (
        end + 1 < store.entries.length &&
        isFoldableCompletedToolEntry(store.entries[end + 1])
      ) {
        end += 1;
      }

      const affectedEntries = store.entries.slice(start, end + 1);
      const newSegments = buildStreamSegments(affectedEntries);
      const producesGroup = newSegments.some(function (seg) {
        return seg.kind === "tool_group";
      });

      // If membership did not change (not in a group before and still below fold threshold), keep fast single-card patch
      if (!parentGroup && (!nowFoldable || !producesGroup)) {
        return false;
      }

      const topNodes = [];
      const seenTop = new Set();
      for (let i = 0; i < affectedEntries.length; i++) {
        const ae = affectedEntries[i];
        if (!ae || ae.id == null) continue;
        const node = els.streamInner.querySelector(
          '[data-entry-id="' + escapeSelector(String(ae.id)) + '"]'
        );
        if (!node) continue;
        let top = node;
        if (node.closest) {
          const g = node.closest(".tool-step-group");
          if (g && g.parentNode === els.streamInner) top = g;
        }
        if (top.parentNode === els.streamInner && !seenTop.has(top)) {
          seenTop.add(top);
          topNodes.push(top);
        }
      }

      if (topNodes.length === 0) return false;

      // Sort topNodes by actual DOM order inside els.streamInner
      const streamChildren = Array.from(els.streamInner.children || []);
      topNodes.sort(function (a, b) {
        return streamChildren.indexOf(a) - streamChildren.indexOf(b);
      });

      const anchor = topNodes[0];
      for (let s = 0; s < newSegments.length; s++) {
        const seg = newSegments[s];
        let built;
        if (seg.kind === "tool_group") {
          const expanded = store.expandedToolGroups.has(seg.groupKey);
          built = buildToolStepGroupDom(seg);
          built._renderSig =
            seg.groupKey +
            "|" +
            seg.count +
            "|" +
            seg.totalDurationMs +
            "|" +
            (expanded ? "1" : "0") +
            "|" +
            store.layoutMode;
        } else {
          built = buildEntryDom(seg.entry);
          built._renderSig = entryRenderSignature(seg.entry);
        }
        els.streamInner.insertBefore(built, anchor);
      }

      for (let i = 0; i < topNodes.length; i++) {
        topNodes[i].remove();
      }
      return true;
    }

    function patchEntryDom(entry, opts) {
      if (!els.streamInner) return;
      if (!store.showInlineWorkSteps && entry) {
        const eff = normalizeEntryRole(entry.role, entry.text, entry.attachments);
        if (
          eff === "tool" ||
          eff === "reasoning" ||
          eff === "handoff_sent" ||
          eff === "delegation_queued" ||
          eff === "turn_summary"
        ) {
          renderAssistantStream(false);
          return;
        }
      }
      const options = opts && typeof opts === "object" ? opts : {};
      const existing = els.streamInner.querySelector(
        '[data-entry-id="' + escapeSelector(String(entry.id)) + '"]'
      );
      if (options.foldableChanged) {
        if (reconcileToolRunForEntry(entry, existing)) {
          return;
        }
      }
      if (existing) {
        if (entry.role === "tool" && existing.classList.contains("entry-tool")) {
          patchToolCardInPlace(existing, entry);
          existing._renderSig = entryRenderSignature(entry);
          if (existing.closest) {
            const parentGroup = existing.closest(".tool-step-group");
            if (parentGroup) refreshToolGroupHeaderInPlace(parentGroup);
          }
          return;
        }
        const replacement = buildEntryDom(entry);
        replacement._renderSig = entryRenderSignature(entry);
        existing.replaceWith(replacement);
        return;
      }
      const next = buildEntryDom(entry);
      next._renderSig = entryRenderSignature(entry);
      const liveHost = doc.getElementById("liveStreamHost");
      const needsHost = doc.getElementById("surfacedNeedsYouHost");
      const anchor = liveHost || needsHost;
      if (anchor && anchor.parentNode === els.streamInner) {
        els.streamInner.insertBefore(next, anchor);
      } else {
        els.streamInner.appendChild(next);
      }
    }

    function cancelScheduledLiveStreamPatch() {
      if (liveStreamRaf != null && typeof win.cancelAnimationFrame === "function") {
        win.cancelAnimationFrame(liveStreamRaf);
        liveStreamRaf = null;
      }
    }

    function scheduleLiveStreamPatch() {
      if (typeof win.requestAnimationFrame !== "function") {
        patchLiveStreamingNodes();
        return;
      }
      if (liveStreamRaf != null) return;
      liveStreamRaf = win.requestAnimationFrame(function () {
        liveStreamRaf = null;
        patchLiveStreamingNodes();
      });
    }

    function patchLiveStreamingNodes() {
      if (!els.streamInner || store.activeThread.type !== "assistant") return;
      const stick = isFollowingBottom();
      let liveHost = doc.getElementById("liveStreamHost");
      const hasReasoning = store.turn.streaming_reasoning.length > 0;
      const hasText = store.turn.streaming_text.length > 0;
      const showBusy = store.turn.busy && !hasText && !hasReasoning;

      if (!hasReasoning && !hasText && !showBusy) {
        if (liveHost) liveHost.remove();
        return;
      }

      if (!liveHost) {
        liveHost = doc.createElement("div");
        liveHost.id = "liveStreamHost";
        liveHost.className = "entry-row entry-live msg-assistant";
        liveHost.innerHTML =
          '<div class="live-reasoning-slot"></div>' +
          '<div class="live-prose-slot"></div>' +
          '<div class="live-busy-slot"></div>';
        const needsHost = doc.getElementById("surfacedNeedsYouHost");
        if (needsHost && needsHost.parentNode === els.streamInner) {
          els.streamInner.insertBefore(liveHost, needsHost);
        } else {
          els.streamInner.appendChild(liveHost);
        }
      }

      const reasoningSlot = liveHost.querySelector(".live-reasoning-slot");
      const proseSlot = liveHost.querySelector(".live-prose-slot");
      const busySlot = liveHost.querySelector(".live-busy-slot");

      if (reasoningSlot) {
        if (hasReasoning && !store.showInlineWorkSteps) {
          if (!hasText) {
            if (reasoningSlot._calmThinking !== true) {
              reasoningSlot.innerHTML =
                '<div class="calm-live-status"><span class="calm-live-status-dot" aria-hidden="true"></span><span>Thinking…</span></div>';
              reasoningSlot._calmThinking = true;
            }
          } else if (reasoningSlot.innerHTML) {
            reasoningSlot.innerHTML = "";
            reasoningSlot._calmThinking = false;
          }
        } else if (hasReasoning) {
          reasoningSlot._calmThinking = false;
          const isOpen = store.openDisclosures.has("live_reasoning");
          const rawR = store.turn.streaming_reasoning;
          const preview = rawR.slice(0, 240).replace(/\s+/g, " ").trim();
          const shortPreview = preview.length > 96 ? preview.slice(0, 95) + "…" : preview;
          let card = reasoningSlot.querySelector(".live-reasoning");
          if (!card) {
            reasoningSlot.innerHTML =
              '<div class="disclosure reasoning-card live-reasoning' +
              (isOpen ? " open" : "") +
              '" data-disclosure-key="live_reasoning">' +
              '<button type="button" class="disclosure-toggle reasoning-toggle" data-action="toggle-disclosure" aria-expanded="' +
              (isOpen ? "true" : "false") +
              '">' +
              '<span class="disclosure-chevron" aria-hidden="true">▸</span>' +
              '<span class="reasoning-tag">Thinking…</span>' +
              '<span class="reasoning-preview"></span>' +
              "</button>" +
              '<div class="disclosure-body reasoning-disclosure-body"><div class="reasoning-body prose"></div></div>' +
              "</div>";
            card = reasoningSlot.querySelector(".live-reasoning");
          }
          if (card) {
            card.classList.toggle("open", isOpen);
            const toggle = card.querySelector(".reasoning-toggle");
            if (toggle) toggle.setAttribute("aria-expanded", isOpen ? "true" : "false");
            const prevEl = card.querySelector(".reasoning-preview");
            if (prevEl && prevEl.textContent !== shortPreview) prevEl.textContent = shortPreview;
            if (isOpen) {
              const bodyEl = card.querySelector(".reasoning-body");
              if (bodyEl) {
                patchStreamingMarkdownContainer(
                  bodyEl,
                  rawR,
                  {
                    layoutMode: getEffectiveLayoutMode(store),
                    resolveDelegationLabel: resolveDelegationLabel,
                  },
                  doc
                );
              }
            }
          }
        } else if (reasoningSlot.firstElementChild || reasoningSlot.innerHTML) {
          reasoningSlot.innerHTML = "";
        }
      }

      if (proseSlot) {
        if (hasText) {
          let proseEl = proseSlot.firstElementChild;
          if (!proseEl || !proseEl.classList.contains("prose")) {
            proseSlot.innerHTML = "";
            proseEl = doc.createElement("div");
            proseEl.className = "prose";
            proseSlot.appendChild(proseEl);
          }
          patchStreamingMarkdownContainer(
            proseEl,
            store.turn.streaming_text,
            {
              layoutMode: getEffectiveLayoutMode(store),
              resolveDelegationLabel: resolveDelegationLabel,
            },
            doc
          );
        } else if (proseSlot.firstElementChild || proseSlot.innerHTML) {
          proseSlot.innerHTML = "";
        }
      }

      if (busySlot) {
        if (showBusy) {
          const phaseTxt = store.turn.phase === "thinking" ? "Thinking…" : "Working…";
          if (busySlot._renderedPhase !== phaseTxt) {
            busySlot.innerHTML =
              '<div class="stream-indicator"><span class="dot pulse" aria-hidden="true"></span><span>' +
              escapeHtml(phaseTxt) +
              "</span></div>";
            busySlot._renderedPhase = phaseTxt;
          }
        } else if (busySlot._renderedPhase != null || busySlot.innerHTML) {
          busySlot.innerHTML = "";
          busySlot._renderedPhase = null;
        }
      }

      if (stick) {
        scrollToBottom(false);
      } else {
        updateJumpLatestPill();
      }
    }

    function entryRenderSignature(entry, telemetry) {
      const telSig = telemetry
        ? [
            telemetry.tools ? telemetry.tools.length : 0,
            telemetry.reasoning ? telemetry.reasoning.length : 0,
            telemetry.durationText || "",
            telemetry.delegationIds ? telemetry.delegationIds.join(",") : "",
          ].join(":")
        : "";
      const cacheKey = (store.showInlineWorkSteps ? "1" : "0") + "|" + telSig;
      if (
        entry._sigCache &&
        entry._sigCacheKey === cacheKey &&
        !entry.pending &&
        !entry.tool_card
      ) {
        return entry._sigCache;
      }
      if (
        entry._sigCache &&
        entry._sigCacheKey === cacheKey &&
        entry.tool_card &&
        entry.tool_card.state !== "running" &&
        entry.tool_card.state !== "pending"
      ) {
        return entry._sigCache;
      }
      const sig = [
        store.showInlineWorkSteps ? "1" : "0",
        entry.role || "",
        entry.pending ? "1" : "0",
        entry.text || "",
        entry.delegation_id || "",
        entry.tool_card ? JSON.stringify(entry.tool_card) : "",
        entry.attachments ? JSON.stringify(entry.attachments) : "",
        telSig,
      ].join("\u0000");
      if (
        !entry.pending &&
        (!entry.tool_card ||
          (entry.tool_card.state !== "running" && entry.tool_card.state !== "pending"))
      ) {
        entry._sigCache = sig;
        entry._sigCacheKey = cacheKey;
      }
      return sig;
    }

    function updateJumpLatestPill() {
      if (!els.jumpLatestBtn) return;
      const nearBottom = isFollowingBottom();
      const count = store.unreadNewCount || 0;
      const isLiveStreaming = Boolean(
        store.activeThread.type === "assistant" &&
          (store.turn.busy || store.turn.streaming_text || store.turn.streaming_reasoning)
      );
      if (nearBottom) {
        store.unreadNewCount = 0;
        els.jumpLatestBtn.classList.remove("visible", "has-unread", "is-live");
        els.jumpLatestBtn.textContent = "↓ Latest";
        return;
      }
      els.jumpLatestBtn.classList.add("visible");
      if (count > 0) {
        els.jumpLatestBtn.classList.add("has-unread");
        els.jumpLatestBtn.classList.toggle("is-live", isLiveStreaming);
        els.jumpLatestBtn.textContent = "↓ " + count + " new";
      } else if (isLiveStreaming) {
        els.jumpLatestBtn.classList.remove("has-unread");
        els.jumpLatestBtn.classList.add("is-live");
        els.jumpLatestBtn.textContent = "↓ Jump to live";
      } else {
        els.jumpLatestBtn.classList.remove("has-unread", "is-live");
        els.jumpLatestBtn.textContent = "↓ Latest";
      }
    }

    async function loadEarlierTranscript() {
      if (
        store.transcriptLoadingEarlier ||
        !store.transcriptHasMore ||
        !store.transcriptOldestCursor
      )
        return;
      cancelBottomScroll();
      const reqGen = store.transcriptGeneration || 0;
      const reqCursor = store.transcriptOldestCursor;
      store.transcriptLoadingEarlier = true;
      renderAssistantStream(false);
      try {
        const url = "/api/transcript?before=" + encodeURIComponent(reqCursor) + "&limit=50";
        const resp = await apiFetch(url, { method: "GET" });
        if (
          (store.transcriptGeneration || 0) !== reqGen ||
          store.transcriptOldestCursor !== reqCursor
        )
          return;
        if (!resp.ok) return;
        const page = await resp.json();
        if (
          (store.transcriptGeneration || 0) !== reqGen ||
          store.transcriptOldestCursor !== reqCursor
        )
          return;
        const prevHeight = els.stream ? els.stream.scrollHeight : 0;
        const prevTop = els.stream ? els.stream.scrollTop : 0;
        const res = prependTranscriptPage(store, page, {
          expectedGeneration: reqGen,
          expectedCursor: reqCursor,
        });
        if (res.discarded) return;
        store.transcriptLoadingEarlier = false;
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false);
          if (els.stream && res.added > 0) {
            const delta = els.stream.scrollHeight - prevHeight;
            els.stream.scrollTop = prevTop + delta;
          }
        }
      } catch (_) {
        if ((store.transcriptGeneration || 0) === reqGen) {
          showToast("Could not load earlier messages.");
        }
      } finally {
        if ((store.transcriptGeneration || 0) === reqGen && store.transcriptLoadingEarlier) {
          store.transcriptLoadingEarlier = false;
          if (store.activeThread.type === "assistant") renderAssistantStream(false);
        }
      }
    }

    async function loadEarlierDelegationEvents(id) {
      const detail = store.delegationDetails.get(id);
      if (!detail || !detail.has_more || detail.oldest_cursor == null || detail._loadingEarlier)
        return;
      cancelBottomScroll();
      const reqCursor = detail.oldest_cursor;
      detail._loadingEarlier = true;
      renderDelegationStream();
      try {
        const url =
          "/api/delegations/" +
          encodeURIComponent(id) +
          "?before=" +
          encodeURIComponent(String(reqCursor)) +
          "&limit=50";
        const resp = await apiFetch(url, { method: "GET" });
        if (!resp.ok || signedOut) return;
        const data = await resp.json();
        if (signedOut) return;
        const raw = data && data.delegation ? data.delegation : data;
        const page = normalizeDelegationDetail(raw);
        const latest = store.delegationDetails.get(id);
        if (!latest) return;
        const prevCount = Array.isArray(latest.events) ? latest.events.length : 0;
        const prevHeight = els.stream ? els.stream.scrollHeight : 0;
        const prevTop = els.stream ? els.stream.scrollTop : 0;
        const merged = mergeDelegationDetail(latest, page, { isOlderPage: true });
        merged._loadingEarlier = false;
        store.delegationDetails.set(id, merged);
        const addedCount = (Array.isArray(merged.events) ? merged.events.length : 0) - prevCount;
        if (store.activeThread.type === "delegation" && store.activeThread.id === id) {
          renderDelegationStream();
          if (els.stream && addedCount > 0) {
            els.stream.scrollTop = prevTop + (els.stream.scrollHeight - prevHeight);
          }
        }
        if (isReviewSheetOpen() && getReviewSheetDelegationId() === id) {
          syncReviewSheetFromRoute();
        }
      } catch (_) {
        if (
          !signedOut &&
          store.activeThread.type === "delegation" &&
          store.activeThread.id === id
        ) {
          showToast("Could not load earlier delegation events.");
        }
      } finally {
        const cur = store.delegationDetails.get(id);
        if (cur && cur._loadingEarlier) {
          cur._loadingEarlier = false;
          if (store.activeThread.type === "delegation" && store.activeThread.id === id)
            renderDelegationStream();
        }
      }
    }

    function buildToolStepGroupDom(seg) {
      const expanded = store.expandedToolGroups.has(seg.groupKey);
      const wrap = doc.createElement("div");
      wrap.className = "tool-step-group" + (expanded ? " expanded" : "");
      wrap.setAttribute("data-tool-group-key", seg.groupKey);

      const durText = seg.totalDurationMs > 0 ? " · " + formatDuration(seg.totalDurationMs) : "";
      const metaText = durText ? durText.slice(3) + " · 0 errors" : "0 errors";
      const toggle = doc.createElement("button");
      toggle.type = "button";
      toggle.className = "tool-step-group-toggle";
      toggle.setAttribute("data-action", "toggle-tool-group");
      toggle.setAttribute("data-tool-group-key", seg.groupKey);
      toggle.setAttribute("aria-expanded", expanded ? "true" : "false");
      toggle.innerHTML =
        '<span class="tool-step-group-chevron" aria-hidden="true">▸</span>' +
        '<span class="tool-step-group-title">' +
        escapeHtml(seg.count + " completed steps") +
        "</span>" +
        '<span class="tool-step-group-meta">' +
        escapeHtml(metaText) +
        "</span>";

      const body = doc.createElement("div");
      body.className = "tool-step-group-body";
      for (let i = 0; i < seg.entries.length; i++) {
        const childEl = buildEntryDom(seg.entries[i]);
        body.appendChild(childEl);
      }

      wrap.appendChild(toggle);
      wrap.appendChild(body);
      return wrap;
    }

    function renderAssistantStream(autoScroll, opts) {
      if (!els.streamInner) return;
      const options = opts || {};
      const stick = autoScroll && isFollowingBottom();
      const wasAssistant = els.streamInner.classList.contains("stream-assistant");
      els.streamInner.classList.add("stream-assistant");

      const isEmpty =
        store.entries.length === 0 &&
        store.failedSubmissions.length === 0 &&
        !store.turn.busy &&
        store.work.needs_you.length === 0 &&
        store.ghostResolutions.size === 0 &&
        !store.transcriptHasMore;

      if (isEmpty) {
        cancelBottomScroll();
        cancelScheduledLiveStreamPatch();
        els.streamInner.innerHTML = "";
        const empty = doc.createElement("div");
        empty.className = "empty-state";
        empty.innerHTML =
          '<span class="brand-glyph empty-state-glyph" aria-hidden="true">⋔</span>' +
          '<p class="empty-state-title">What should we work on?</p>';
        els.streamInner.appendChild(empty);
        return;
      }

      // Preserve existing #surfacedNeedsYouHost across full rebuilds so focused approval inputs survive!
      const existingNeedsHost = doc.getElementById("surfacedNeedsYouHost");
      if (!wasAssistant || options.forceRebuild) {
        cancelScheduledLiveStreamPatch();
        let child = els.streamInner.firstElementChild;
        while (child) {
          const next = child.nextElementSibling;
          if (child !== existingNeedsHost) child.remove();
          child = next;
        }
      } else {
        const emptyEl = els.streamInner.querySelector(".empty-state");
        if (emptyEl) emptyEl.remove();
      }

      // Index existing entry, optimistic submission, tool-group & failed-submission DOM nodes so completed/acked blocks reconcile in place
      const existingEntries = new Map();
      const existingBySubId = new Map();
      const existingGroups = new Map();
      const existingFailed = new Map();
      let existingLoadBar = null;
      let existingUnreadDivider = null;
      for (let i = 0; i < els.streamInner.children.length; i++) {
        const el = els.streamInner.children[i];
        const eid = el.getAttribute("data-entry-id");
        if (eid != null) existingEntries.set(eid, el);
        const subId = el.getAttribute("data-submission-id");
        if (subId) existingBySubId.set(subId, el);
        const gkey = el.getAttribute("data-tool-group-key");
        if (gkey != null) existingGroups.set(gkey, el);
        const fid = el.getAttribute("data-failed-id");
        if (fid != null) existingFailed.set(fid, el);
        if (el.id === "loadEarlierBar") existingLoadBar = el;
        if (el.id === "unreadDivider") existingUnreadDivider = el;
      }

      const desiredNodes = [];

      // Transcript pagination header ("Load earlier messages")
      if (store.transcriptHasMore) {
        let bar = existingLoadBar;
        if (!bar) {
          bar = doc.createElement("div");
          bar.id = "loadEarlierBar";
          bar.className = "load-earlier-bar";
          bar.innerHTML =
            '<button type="button" class="load-earlier-btn" data-action="load-earlier-transcript">Load earlier messages</button>';
        }
        const btn = bar.querySelector("button");
        if (btn) {
          btn.disabled = Boolean(store.transcriptLoadingEarlier);
          btn.textContent = store.transcriptLoadingEarlier
            ? "Loading earlier messages…"
            : "Load earlier messages";
        }
        desiredNodes.push(bar);
      }

      const calmGrouped = groupCalmStreamTurns(store.entries, {
        showInlineWorkSteps: store.showInlineWorkSteps,
      });
      latestTurnTelemetry = calmGrouped.telemetryByEntryId;

      if (calmGrouped.showInline) {
        const segments = buildStreamSegments(store.entries);
        for (let s = 0; s < segments.length; s++) {
          const seg = segments[s];
          if (seg.kind === "tool_group") {
            const expanded = store.expandedToolGroups.has(seg.groupKey);
            const groupSig =
              seg.groupKey +
              "|" +
              seg.count +
              "|" +
              seg.totalDurationMs +
              "|" +
              (expanded ? "1" : "0") +
              "|" +
              store.layoutMode;
            let gEl = existingGroups.get(seg.groupKey);
            if (!gEl || gEl._renderSig !== groupSig) {
              const builtGroup = buildToolStepGroupDom(seg);
              builtGroup._renderSig = groupSig;
              if (gEl) gEl.replaceWith(builtGroup);
              gEl = builtGroup;
            }
            desiredNodes.push(gEl);
            continue;
          }

          const entry = seg.entry;
          if (store.unreadDividerEntryId != null && entry.id === store.unreadDividerEntryId) {
            let div = existingUnreadDivider;
            const timeLabel = formatTimestamp(store.unreadDividerTsMs || entry.ts_ms);
            const divText = timeLabel ? "New since " + timeLabel : "New messages";
            if (!div) {
              div = doc.createElement("div");
              div.id = "unreadDivider";
              div.className = "unread-divider";
            }
            if (div.textContent !== divText) div.textContent = divText;
            desiredNodes.push(div);
          }

          const eid = entry.id != null ? String(entry.id) : "idx_" + seg.index;
          const sig = entryRenderSignature(entry, null);
          let el = existingEntries.get(eid);
          if (!el && entry.submission_id && entry.role === "user") {
            const optEl = existingBySubId.get(String(entry.submission_id));
            if (optEl && optEl.classList.contains("entry-user")) {
              optEl.setAttribute("data-entry-id", eid);
              optEl.classList.remove("is-optimistic");
              const bubble = optEl.querySelector(".msg-user");
              if (bubble) bubble.classList.remove("pending");
              const meta = optEl.querySelector(".msg-user-meta");
              if (meta && typeof meta.remove === "function") meta.remove();
              optEl._renderSig = sig;
              el = optEl;
            }
          }
          if (el) {
            if (el._renderSig !== sig) {
              if (entry.role === "tool" && el.classList.contains("entry-tool")) {
                patchToolCardInPlace(el, entry);
                el._renderSig = sig;
              } else if (
                entry.role === "user" &&
                el.classList.contains("entry-user") &&
                !entry.pending &&
                el.classList.contains("is-optimistic")
              ) {
                el.classList.remove("is-optimistic");
                const bubble = el.querySelector(".msg-user");
                if (bubble) bubble.classList.remove("pending");
                const meta = el.querySelector(".msg-user-meta");
                if (meta && typeof meta.remove === "function") meta.remove();
                el._renderSig = sig;
              } else {
                const built = buildEntryDom(entry, null);
                built._renderSig = sig;
                el.replaceWith(built);
                el = built;
              }
            }
          } else {
            el = buildEntryDom(entry, null);
            el._renderSig = sig;
          }
          desiredNodes.push(el);
        }
      } else {
        for (let s = 0; s < calmGrouped.items.length; s++) {
          const item = calmGrouped.items[s];
          const entry = item.entry;
          if (store.unreadDividerEntryId != null && entry.id === store.unreadDividerEntryId) {
            let div = existingUnreadDivider;
            const timeLabel = formatTimestamp(store.unreadDividerTsMs || entry.ts_ms);
            const divText = timeLabel ? "New since " + timeLabel : "New messages";
            if (!div) {
              div = doc.createElement("div");
              div.id = "unreadDivider";
              div.className = "unread-divider";
            }
            if (div.textContent !== divText) div.textContent = divText;
            desiredNodes.push(div);
          }

          const eid = entry.id != null ? String(entry.id) : "idx_" + item.index;
          const telemetry = calmGrouped.telemetryByEntryId.get(eid) || null;
          const sig = entryRenderSignature(entry, telemetry);
          let el = existingEntries.get(eid);
          if (!el && entry.submission_id && entry.role === "user") {
            const optEl = existingBySubId.get(String(entry.submission_id));
            if (optEl && optEl.classList.contains("entry-user")) {
              optEl.setAttribute("data-entry-id", eid);
              optEl.classList.remove("is-optimistic");
              const bubble = optEl.querySelector(".msg-user");
              if (bubble) bubble.classList.remove("pending");
              const meta = optEl.querySelector(".msg-user-meta");
              if (meta && typeof meta.remove === "function") meta.remove();
              optEl._renderSig = sig;
              el = optEl;
            }
          }
          if (el) {
            if (el._renderSig !== sig) {
              if (
                entry.role === "user" &&
                el.classList.contains("entry-user") &&
                !entry.pending &&
                el.classList.contains("is-optimistic")
              ) {
                el.classList.remove("is-optimistic");
                const bubble = el.querySelector(".msg-user");
                if (bubble) bubble.classList.remove("pending");
                const meta = el.querySelector(".msg-user-meta");
                if (meta && typeof meta.remove === "function") meta.remove();
                el._renderSig = sig;
              } else {
                const built = buildEntryDom(entry, telemetry);
                built._renderSig = sig;
                el.replaceWith(built);
                el = built;
              }
            }
          } else {
            el = buildEntryDom(entry, telemetry);
            el._renderSig = sig;
          }
          desiredNodes.push(el);
        }

        if (
          calmGrouped.liveTools &&
          calmGrouped.liveTools.length > 0 &&
          !store.turn.streaming_text
        ) {
          const latestLive = calmGrouped.liveTools[calmGrouped.liveTools.length - 1];
          const card = latestLive.tool_card || {};
          const phrase =
            humanizeProgressText(
              card.command ? "$ " + card.command : card.tool_name || "Working"
            ) || "Working";
          let statusEl = doc.getElementById("calmLiveToolStatus");
          if (!statusEl) {
            statusEl = doc.createElement("div");
            statusEl.id = "calmLiveToolStatus";
            statusEl.className = "entry-row calm-live-status";
          }
          const nextHtml =
            '<span class="calm-live-status-dot" aria-hidden="true"></span><span>' +
            escapeHtml(phrase) +
            "…</span>";
          if (statusEl.innerHTML !== nextHtml) statusEl.innerHTML = nextHtml;
          desiredNodes.push(statusEl);
        }
      }

      for (let i = 0; i < store.failedSubmissions.length; i++) {
        const failed = store.failedSubmissions[i];
        let el = existingFailed.get(failed.submission_id);
        if (!el) {
          el = buildFailedSubmissionDom(failed);
        }
        desiredNodes.push(el);
      }

      const liveHost = doc.getElementById("liveStreamHost");
      if (liveHost && liveHost.parentNode === els.streamInner) desiredNodes.push(liveHost);
      if (existingNeedsHost && existingNeedsHost.parentNode === els.streamInner)
        desiredNodes.push(existingNeedsHost);

      const desiredSet = new Set(desiredNodes);
      let child = els.streamInner.firstElementChild;
      while (child) {
        const next = child.nextElementSibling;
        if (!desiredSet.has(child)) child.remove();
        child = next;
      }

      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const atPos = els.streamInner.children[i] || null;
        if (atPos !== node) els.streamInner.insertBefore(node, atPos);
      }

      patchLiveStreamingNodes();
      renderSurfacedNeedsYou();

      if (stick) scrollToBottom(false);
      renderNeedsYouStrip();
    }

    function renderRouteRecoveryView() {
      if (!els.streamInner || store.activeThread.type !== "not_found") return;
      cancelScheduledLiveStreamPatch();
      els.streamInner.classList.remove("stream-assistant");
      if (els.composerDock) els.composerDock.classList.add("hidden");

      const urlDisplay = router.getUrl();
      if (
        currentRoute &&
        currentRoute.kind === "delegation" &&
        currentRoute.resolution === "ambiguous"
      ) {
        const matches = Array.isArray(currentRoute.ambiguousMatches)
          ? currentRoute.ambiguousMatches
          : [];
        const rowsHtml = matches
          .map(function (job) {
            const slug = Router.buildDelegationSlug(job.id, job.title);
            const st = jobDisplayState(job);
            const space = resolveJobSpaceSlug(job);
            return (
              '<button type="button" class="route-disambig-row" data-action="open-delegation" data-delegation-id="' +
              escapeHtml(job.id) +
              '">' +
              '<span class="route-disambig-main">' +
              '<span class="' +
              dotClassForState(job.state, job) +
              '" aria-hidden="true"></span>' +
              '<span class="route-disambig-title">' +
              escapeHtml(job.title || job.id) +
              "</span>" +
              "</span>" +
              '<span class="route-disambig-meta">' +
              escapeHtml(
                (job.handle || job.id) +
                  " · " +
                  space +
                  (st ? " · " + stateLabel(st, job) : "") +
                  " · /work/" +
                  slug
              ) +
              "</span>" +
              "</button>"
            );
          })
          .join("");

        els.streamInner.innerHTML =
          '<div class="route-recovery-card" data-route-recovery="ambiguous">' +
          '<div class="route-recovery-eyebrow">Multiple matches</div>' +
          '<h1 class="route-recovery-title">More than one work item matches &ldquo;' +
          escapeHtml(currentRoute.ref ? currentRoute.ref.decoded : "") +
          "&rdquo;</h1>" +
          '<p class="route-recovery-body">Choose the exact work item you meant. Canonical links include each item&#39;s stable ID so duplicate titles never collide.</p>' +
          '<div class="route-disambig-list">' +
          rowsHtml +
          "</div>" +
          '<div class="route-recovery-actions">' +
          '<button type="button" class="btn-primary" data-action="route-go-work">Open Work Dashboard</button>' +
          '<button type="button" class="quiet-btn" data-action="route-go-assistant">Go to Assistant</button>' +
          "</div>" +
          "</div>";
        return;
      }

      let eyebrow = "Page not found";
      let title = "We couldn&#39;t find that page";
      let body = "This link does not match a Simplex surface or view.";
      let recoveryKind = "unknown_route";

      if (
        currentRoute &&
        currentRoute.kind === "delegation" &&
        currentRoute.resolution === "not_found"
      ) {
        recoveryKind = "unknown_delegation";
        eyebrow = "Work item not found";
        title = "We couldn&#39;t find that work item";
        body =
          "This delegation may have been deleted, pruned, or belong to another daemon session.";
      } else if (
        currentRoute &&
        currentRoute.kind === "not_found" &&
        currentRoute.reason === "unknown_space"
      ) {
        recoveryKind = "unknown_space";
        eyebrow = "Space not found";
        title =
          "Space &ldquo;" +
          escapeHtml(currentRoute.missingSpace || "") +
          "&rdquo; wasn&#39;t found";
        body = "No registered Space or active work item matches that slug.";
      }

      els.streamInner.innerHTML =
        '<div class="route-recovery-card" data-route-recovery="' +
        escapeHtml(recoveryKind) +
        '">' +
        '<div class="route-recovery-eyebrow">' +
        eyebrow +
        "</div>" +
        '<h1 class="route-recovery-title">' +
        title +
        "</h1>" +
        '<p class="route-recovery-body">' +
        body +
        "</p>" +
        '<div class="route-recovery-path">' +
        escapeHtml(urlDisplay) +
        "</div>" +
        '<div class="route-recovery-actions">' +
        '<button type="button" class="btn-primary" data-action="route-go-assistant">Go to Assistant</button>' +
        '<button type="button" class="quiet-btn" data-action="route-go-work">Open Work Dashboard</button>' +
        "</div>" +
        "</div>";
    }

    function renderDelegationStream() {
      if (!els.streamInner || store.activeThread.type !== "delegation") return;
      cancelScheduledLiveStreamPatch();
      els.streamInner.classList.remove("stream-assistant");
      const id = store.activeThread.id;
      const summary = findWorkJob(id);
      const detail = store.delegationDetails.get(id);
      const data = mergeWorkSummaryAndDetail(summary, detail) || { id: id };
      const detailErr = store.delegationErrors.get(id);
      const loading =
        (store.delegationLoading.has(id) ||
          (currentRoute &&
            currentRoute.kind === "delegation" &&
            currentRoute.resolution === "pending")) &&
        !detail &&
        !detailErr;
      const state = data.state || data.own_state || "";
      const isActive =
        state === "running" ||
        state === "queued" ||
        state === "waiting" ||
        state === "needs_you" ||
        state === "paused" ||
        state === "scheduled";

      const metaParts = [];
      const effRev = data.guard && data.guard.rev != null ? data.guard.rev : data.rev;
      const branchLabel = data.branch || data.branch_name;
      const placeLabel = data.cwd || data.place;
      if (data.isolation) metaParts.push(data.isolation);
      if (branchLabel) metaParts.push(branchLabel);
      if (placeLabel) metaParts.push(placeLabel);
      if (data.model_name) {
        metaParts.push(
          data.model_name + (data.reasoning_effort ? " · " + data.reasoning_effort : "")
        );
      }

      const tabs = buildReviewTabsForDelegation(detail, summary);
      const artifactsHtml =
        tabs.length > 0
          ? '<div class="delegation-section-heading">Artifacts &amp; Inspection</div>' +
            '<div class="artifact-list">' +
            tabs
              .map(function (tab) {
                const diffStat = tab.kind === "diff" ? countDiffStats(tab.content) : null;
                const noteCount = store.reviewNotes.filter(function (n) {
                  return n.threadId === id && n.tabId === tab.id;
                }).length;
                return (
                  '<button type="button" class="artifact-row" data-action="open-review" data-tab-id="' +
                  escapeHtml(tab.id) +
                  '">' +
                  '<span class="artifact-row-left">' +
                  '<span class="artifact-glyph" aria-hidden="true">' +
                  (tab.kind === "diff" ? "±" : "≡") +
                  "</span>" +
                  '<span class="artifact-name">' +
                  escapeHtml(tab.title) +
                  "</span>" +
                  "</span>" +
                  '<span class="artifact-row-right">' +
                  (diffStat
                    ? '<span class="artifact-diff-stat">' +
                      '<span class="diff-plus">+' +
                      diffStat.added +
                      "</span>" +
                      '<span class="diff-minus">-' +
                      diffStat.removed +
                      "</span>" +
                      "</span>"
                    : "") +
                  (noteCount > 0
                    ? '<span class="artifact-meta">' +
                      noteCount +
                      (noteCount === 1 ? " note" : " notes") +
                      "</span>"
                    : "") +
                  '<span class="artifact-chevron" aria-hidden="true">›</span>' +
                  "</span>" +
                  "</button>"
                );
              })
              .join("") +
            "</div>"
          : "";

      const actionBtns = [];
      if (els.composerDock) els.composerDock.classList.toggle("hidden", state === "needs_you");
      const actions = data.actions && typeof data.actions === "object" ? data.actions : null;
      const canHandle = actions ? Boolean(actions.handle) : state === "ready";
      const canWake = actions
        ? Boolean(actions.run_now || actions.snooze || actions.drop)
        : state === "scheduled" || Boolean(data.is_wake);
      const canCancel = actions ? Boolean(actions.cancel) : isActive;
      const revAttr = effRev != null ? ' data-rev="' + escapeHtml(String(effRev)) + '"' : "";

      if (canHandle) {
        actionBtns.push(
          '<button type="button" class="btn-approve" data-action="delegation-done" data-delegation-id="' +
            escapeHtml(id) +
            '"' +
            revAttr +
            ">Mark done</button>"
        );
      }
      if (canWake) {
        if (!actions || actions.run_now) {
          actionBtns.push(
            '<button type="button" class="quiet-btn" data-action="wake-control" data-delegation-id="' +
              escapeHtml(id) +
              '" data-wake-action="run_now"' +
              revAttr +
              ">Run now</button>"
          );
        }
        if (!actions || actions.snooze) {
          actionBtns.push(
            '<button type="button" class="quiet-btn" data-action="wake-control" data-delegation-id="' +
              escapeHtml(id) +
              '" data-wake-action="snooze"' +
              revAttr +
              ">Snooze 30m</button>"
          );
        }
        if (!actions || actions.drop || (state === "scheduled" && actions.cancel)) {
          actionBtns.push(
            '<button type="button" class="btn-deny" data-action="wake-control" data-delegation-id="' +
              escapeHtml(id) +
              '" data-wake-action="drop"' +
              revAttr +
              ">Drop</button>"
          );
        }
      } else if (canCancel) {
        actionBtns.push(
          '<button type="button" class="btn-deny" data-action="delegation-cancel" data-delegation-id="' +
            escapeHtml(id) +
            '"' +
            revAttr +
            ">Cancel</button>"
        );
      }

      const detailChoices =
        data.question && Array.isArray(data.question.choices)
          ? data.question.choices
          : data.question_choices;
      const fetchErrHtml =
        detailErr && detailErr.status !== 404 && !detail
          ? '<div class="wd-detail-error" role="status">' +
            "<span>" +
            escapeHtml(detailErr.message || "Could not load delegation details.") +
            "</span>" +
            '<button type="button" class="quiet-inline-btn" data-action="retry-delegation-detail" data-delegation-id="' +
            escapeHtml(id) +
            '">Retry</button>' +
            "</div>"
          : "";
      const errorHtml =
        fetchErrHtml +
        (data.error && data.error !== data.outcome
          ? '<div class="delegation-section-heading">Error</div>' +
            '<div class="notice-row">' +
            escapeHtml(data.error) +
            "</div>"
          : "");

      const outcomeHtml = data.outcome
        ? '<div class="delegation-section-heading">Outcome</div>' +
          '<div class="prose">' +
          renderProseMarkdown(data.outcome) +
          "</div>"
        : "";

      const events = Array.isArray(data.events) ? data.events : [];
      const loadEarlierDelegHtml = data.has_more
        ? '<div class="load-earlier-bar"><button type="button" class="load-earlier-btn" data-action="load-earlier-delegation" data-delegation-id="' +
          escapeHtml(id) +
          '"' +
          (data._loadingEarlier ? " disabled" : "") +
          ">" +
          (data._loadingEarlier ? "Loading earlier events…" : "Load earlier events") +
          "</button></div>"
        : "";
      const timelineHtml =
        events.length > 0
          ? '<div class="delegation-section-heading">Worker Transcript</div>' +
            loadEarlierDelegHtml +
            '<div class="delegation-timeline">' +
            events
              .map(function (ev) {
                const kind = ev.kind || "status";
                const ts = formatTimestamp(ev.timestamp_ms);
                return (
                  '<div class="timeline-event kind-' +
                  escapeHtml(kind) +
                  '">' +
                  '<div class="timeline-head">' +
                  '<span class="timeline-kind">' +
                  escapeHtml(eventKindLabel(kind)) +
                  "</span>" +
                  (ts ? '<span class="timeline-time">' + escapeHtml(ts) + "</span>" : "") +
                  "</div>" +
                  (ev.text
                    ? '<div class="timeline-body prose">' + renderProseMarkdown(ev.text) + "</div>"
                    : "") +
                  "</div>"
                );
              })
              .join("") +
            "</div>"
          : loading
            ? '<div class="notice-row">Loading delegation history…</div>'
            : "";

      const detailRows = [];
      const numMatch = /^dlg_(\d+)$/.exec(id);
      detailRows.push(["ID", numMatch ? "#" + numMatch[1] + " (" + id + ")" : id]);
      if (state) detailRows.push(["State", stateLabel(state, data)]);
      if (data.isolation) detailRows.push(["Isolation", data.isolation]);
      if (branchLabel) detailRows.push(["Branch", branchLabel]);
      if (placeLabel) detailRows.push(["Workspace", placeLabel]);
      if (data.model_name) {
        detailRows.push([
          "Model",
          data.model_name + (data.reasoning_effort ? " (" + data.reasoning_effort + ")" : ""),
        ]);
      }
      const detailsHtml =
        detailRows.length > 0
          ? '<details class="delegation-details-disclosure">' +
            "<summary>Details</summary>" +
            '<div class="delegation-details-grid">' +
            detailRows
              .map(function (kv) {
                return (
                  '<span class="delegation-details-k">' +
                  escapeHtml(kv[0]) +
                  '</span><span class="delegation-details-v">' +
                  escapeHtml(kv[1]) +
                  "</span>"
                );
              })
              .join("") +
            "</div>" +
            "</details>"
          : "";

      const topHtml =
        '<div class="delegation-hero">' +
        (data.goal && data.goal !== data.title
          ? '<div class="delegation-goal prose">' + renderProseMarkdown(data.goal) + "</div>"
          : "") +
        (data.progress
          ? '<div class="delegation-progress">' +
            escapeHtml(humanizeProgressText(data.progress) || data.progress) +
            "</div>"
          : "") +
        '<div class="delegation-actions">' +
        actionBtns.join("") +
        "</div>" +
        detailsHtml +
        "</div>";

      const bottomHtml = errorHtml + artifactsHtml + outcomeHtml + timelineHtml;

      // Preserve #delegationApprovalHost in place so live detail refreshes never wipe a focused approval note
      let shell = els.streamInner.querySelector(
        '.delegation-shell[data-thread-id="' + escapeSelector(id) + '"]'
      );
      if (!shell) {
        els.streamInner.innerHTML = "";
        shell = doc.createElement("div");
        shell.className = "delegation-shell";
        shell.setAttribute("data-thread-id", id);
        shell.innerHTML =
          '<div class="delegation-top-slot"></div>' +
          '<div id="delegationApprovalHost"></div>' +
          '<div class="delegation-bottom-slot"></div>';
        els.streamInner.appendChild(shell);
      }

      const topSlot = shell.querySelector(".delegation-top-slot");
      const approvalHost = shell.querySelector("#delegationApprovalHost");
      const bottomSlot = shell.querySelector(".delegation-bottom-slot");
      if (topSlot && topSlot.innerHTML !== topHtml) topSlot.innerHTML = topHtml;
      if (approvalHost) {
        renderJobDecision(approvalHost, data, detailChoices);
      }
      if (bottomSlot && bottomSlot.innerHTML !== bottomHtml) bottomSlot.innerHTML = bottomHtml;
    }

    function isEditableElement(el) {
      if (!el) return false;
      const tag = String(el.tagName || "").toUpperCase();
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true;
      return Boolean(el.isContentEditable);
    }

    function composerMaxHeightPx() {
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;
      const isMobileActive = Boolean(
        isMobile &&
          els.app &&
          (els.app.classList.contains("mobile-composer-focused") ||
            els.app.classList.contains("mobile-kb-open"))
      );
      if (isMobileActive) {
        const vh = (win.visualViewport && win.visualViewport.height) || win.innerHeight || 640;
        return Math.max(44, Math.min(116, Math.floor(vh * 0.26)));
      }
      return 180;
    }

    function autoResizeComposer() {
      if (!els.composerInput) return;
      els.composerInput.style.height = "auto";
      els.composerInput.style.height =
        Math.min(els.composerInput.scrollHeight, composerMaxHeightPx()) + "px";
    }

    function cancelPendingMobileScroll() {
      if (mobileScrollRaf != null && typeof win.cancelAnimationFrame === "function") {
        win.cancelAnimationFrame(mobileScrollRaf);
        mobileScrollRaf = null;
      }
      if (mobileScrollTimer) {
        win.clearTimeout(mobileScrollTimer);
        mobileScrollTimer = null;
      }
    }

    function keepLatestMessageVisibleOnMobile(smooth) {
      cancelPendingMobileScroll();
      if (!streamPinnedToBottom || !els.stream) return;
      const runScroll = function () {
        mobileScrollRaf = null;
        if (streamPinnedToBottom) scrollToBottom(smooth);
      };
      if (typeof win.requestAnimationFrame === "function") {
        mobileScrollRaf = win.requestAnimationFrame(runScroll);
      } else {
        runScroll();
      }
      mobileScrollTimer = win.setTimeout(function () {
        mobileScrollTimer = null;
        if (streamPinnedToBottom) scrollToBottom(false);
      }, 120);
    }

    function scheduleMobileViewportSync(opts) {
      if (opts && opts.keepBottom) mobileViewportPendingKeepBottom = true;
      if (typeof win.requestAnimationFrame !== "function") {
        const keep = mobileViewportPendingKeepBottom;
        mobileViewportPendingKeepBottom = false;
        syncMobileViewportState({ keepBottom: keep });
        return;
      }
      if (mobileViewportRaf != null) return;
      mobileViewportRaf = win.requestAnimationFrame(function () {
        mobileViewportRaf = null;
        const keep = mobileViewportPendingKeepBottom;
        mobileViewportPendingKeepBottom = false;
        syncMobileViewportState({ keepBottom: keep });
      });
    }

    function syncMobileViewportState(opts) {
      const options = opts || {};
      if (!els.app) return;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;

      if (!isMobile) {
        cancelPendingMobileScroll();
        mobileComposerFocused = false;
        mobileKbWasOpen = false;
        els.app.classList.remove("mobile-composer-focused", "mobile-kb-open");
        if (doc.documentElement && doc.documentElement.style) {
          doc.documentElement.style.removeProperty("--vvh");
        }
        syncRailInertState();
        autoResizeComposer();
        return;
      }

      const vv = win.visualViewport;
      const scale = vv && typeof vv.scale === "number" && vv.scale > 0 ? vv.scale : 1;
      const isPinchZoomed = Math.abs(scale - 1) > 0.03;
      const currentVh =
        vv && typeof vv.height === "number" && vv.height > 0 ? vv.height : win.innerHeight;
      const currentVw =
        vv && typeof vv.width === "number" && vv.width > 0 ? vv.width : win.innerWidth;

      if (!isPinchZoomed) {
        if (
          Math.abs(currentVw - mobileBaselineViewportWidth) > 80 ||
          mobileBaselineViewportHeight === 0
        ) {
          mobileBaselineViewportWidth = currentVw;
          mobileBaselineViewportHeight = Math.max(win.innerHeight || 0, currentVh || 0);
        } else if (!mobileComposerFocused && currentVh > mobileBaselineViewportHeight) {
          mobileBaselineViewportHeight = currentVh;
        } else if (win.innerHeight > mobileBaselineViewportHeight) {
          mobileBaselineViewportHeight = win.innerHeight;
        }

        if (doc.documentElement && doc.documentElement.style && currentVh > 0) {
          doc.documentElement.style.setProperty("--vvh", Math.round(currentVh) + "px");
        }
      }

      const editableFocused = isEditableElement(doc.activeElement);
      const shrunkFromInner = vv ? win.innerHeight - vv.height > 110 : false;
      const shrunkFromBaseline = mobileBaselineViewportHeight - currentVh > 110;
      // Separate focus, keyboard occlusion, and pinch-zoom:
      // only treat as soft keyboard open when scale ≈ 1, editable is focused (or composer focused), and height actually occluded.
      const kbOpen = Boolean(
        !isPinchZoomed &&
          (editableFocused || mobileComposerFocused) &&
          (shrunkFromInner || shrunkFromBaseline)
      );

      // Handle Android Back dismissing the soft keyboard while composerInput retains DOM focus
      const kbJustClosed = mobileKbWasOpen && !kbOpen && !isPinchZoomed;
      if (kbJustClosed && mobileComposerFocused) {
        mobileComposerFocused = false;
        if (
          els.composerInput &&
          doc.activeElement === els.composerInput &&
          typeof els.composerInput.blur === "function"
        ) {
          els.composerInput.blur();
        }
      }

      els.app.classList.toggle("mobile-composer-focused", mobileComposerFocused && !isPinchZoomed);
      els.app.classList.toggle("mobile-kb-open", kbOpen);
      syncRailInertState();
      autoResizeComposer();

      if (
        kbOpen &&
        vv &&
        vv.offsetTop > 0 &&
        !isPinchZoomed &&
        typeof win.scrollTo === "function"
      ) {
        win.scrollTo(0, 0);
      }

      const kbJustOpened = kbOpen && !mobileKbWasOpen;
      mobileKbWasOpen = kbOpen;

      if (
        kbJustOpened ||
        (options.keepBottom && !isPinchZoomed && (mobileComposerFocused || kbOpen))
      ) {
        keepLatestMessageVisibleOnMobile(kbJustOpened);
      }
    }

    function syncComposerFromStore() {
      if (!els.composerInput) return;
      if (els.composerInput.value !== store.draft.text) {
        els.composerInput.value = store.draft.text;
        autoResizeComposer();
      }
      renderComposerControls();
    }

    function renderDraftConflictBar() {
      if (!els.draftConflictBar) return;
      const show = Boolean(store.activeThread.type === "assistant" && store.draft.conflict);
      els.draftConflictBar.classList.toggle("hidden", !show);
      if (!show) return;
      const info = store.draft.conflict_info || {
        origin_label: store.draft.origin_label || "another surface",
        server_text: store.draft.server_text || "",
      };
      const origin = info.origin_label || "another surface";
      if (els.draftConflictPreview) {
        const preview = String(info.server_text || "").trim();
        els.draftConflictPreview.textContent = preview
          ? origin + ": " + preview
          : origin + " cleared the draft.";
        els.draftConflictPreview.classList.remove("hidden");
      }
    }

    function resolveDraftKeepLocal() {
      cancelPendingDraftSync();
      store.draft.rev = store.draft.server_rev;
      store.draft.inflight = null;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      store.draft.dirty = true;
      renderDraftConflictBar();
      const text = els.composerInput ? els.composerInput.value : store.draft.text;
      const cursor = els.composerInput
        ? els.composerInput.selectionStart || text.length
        : text.length;
      setLocalDraft(store, text, cursor);
      flushDraftSync();
      showToast("Kept local draft");
    }

    function resolveDraftUseRemote() {
      // ISM-17: cancel any armed debounce timer so it cannot overwrite the accepted remote draft
      cancelPendingDraftSync();
      const remoteText = store.draft.server_text || "";
      store.draft.text = remoteText;
      store.draft.cursor = remoteText.length;
      store.draft.rev = store.draft.server_rev;
      store.draft.inflight = null;
      store.draft.dirty = false;
      store.draft.conflict = false;
      store.draft.conflict_info = null;
      store.draft.syncState = "clean";
      syncComposerFromStore();
      renderDraftConflictBar();
      showToast("Loaded remote draft");
    }

    function renderFailedQueueDock() {
      if (!els.failedQueueDock) return;
      const items = store.activeThread.type === "assistant" ? store.failedSubmissions : [];
      els.failedQueueDock.classList.toggle("hidden", items.length === 0);
      if (items.length === 0) {
        els.failedQueueDock.innerHTML = "";
        return;
      }
      els.failedQueueDock.innerHTML = items
        .map(function (rec) {
          const isUnknown = rec.status === "delivery_unknown";
          const snippet = String(rec.text || "").trim() || "(attachment)";
          return (
            '<div class="failed-queue-row' +
            (isUnknown ? " is-unknown" : "") +
            '">' +
            '<span class="failed-queue-text">' +
            escapeHtml((isUnknown ? "Delivery unknown: " : "Failed to send: ") + snippet) +
            "</span>" +
            '<span class="failed-queue-actions">' +
            '<button type="button" class="quiet-inline-btn" data-action="retry-failed" data-submission-id="' +
            escapeHtml(rec.submission_id) +
            '">Retry</button>' +
            '<button type="button" class="quiet-inline-btn" data-action="dismiss-failed" data-submission-id="' +
            escapeHtml(rec.submission_id) +
            '">Dismiss</button>' +
            "</span>" +
            "</div>"
          );
        })
        .join("");
    }

    function hideSlashMenu() {
      slashMatch = null;
      if (els.slashMenu) {
        els.slashMenu.classList.add("hidden");
        els.slashMenu.innerHTML = "";
      }
    }

    function renderSlashMenu() {
      if (!els.slashMenu || !els.composerInput || store.activeThread.type !== "assistant") {
        hideSlashMenu();
        return;
      }
      const match = matchSlashCommands(
        els.composerInput.value,
        els.composerInput.selectionStart,
        store.installedSkills
      );
      if (!match || match.items.length === 0) {
        hideSlashMenu();
        return;
      }
      slashMatch = match;
      if (slashSelectedIdx >= match.items.length) slashSelectedIdx = 0;
      els.slashMenu.classList.remove("hidden");
      els.slashMenu.innerHTML = match.items
        .map(function (cmd, idx) {
          return (
            '<button type="button" class="slash-item' +
            (idx === slashSelectedIdx ? " selected" : "") +
            '" role="option" aria-selected="' +
            (idx === slashSelectedIdx ? "true" : "false") +
            '" data-action="pick-slash" data-slash-cmd="' +
            escapeHtml(cmd.name) +
            '" data-slash-args="' +
            escapeHtml(cmd.args || "") +
            '">' +
            '<span class="slash-item-cmd">' +
            escapeHtml(cmd.name + (cmd.args ? " " + cmd.args : "")) +
            "</span>" +
            '<span class="slash-item-desc">' +
            escapeHtml(cmd.description) +
            "</span>" +
            "</button>"
          );
        })
        .join("");
    }

    function applySlashSelection(cmdName, cmdArgs) {
      if (!els.composerInput || !slashMatch) return;
      const val = els.composerInput.value;
      const suffix = cmdArgs || String(cmdName || "").startsWith("/skill:") ? " " : "";
      const next = val.slice(0, slashMatch.start) + cmdName + suffix + val.slice(slashMatch.end);
      els.composerInput.value = next;
      const caret = slashMatch.start + cmdName.length + suffix.length;
      if (typeof els.composerInput.setSelectionRange === "function") {
        els.composerInput.setSelectionRange(caret, caret);
      }
      hideSlashMenu();
      autoResizeComposer();
      renderComposerControls();
      scheduleDraftSync();
      els.composerInput.focus();
    }

    function closeModelPicker() {
      modelPickerOpen = false;
      if (els.modelPickerPopover) els.modelPickerPopover.classList.add("hidden");
      if (els.modelLabel) els.modelLabel.setAttribute("aria-expanded", "false");
    }

    function renderModelPicker(statusMsg) {
      if (!els.modelPickerPopover) return;
      if (els.effortChips) {
        const efforts =
          store.availableEfforts && store.availableEfforts.length
            ? store.availableEfforts
            : ["none", "minimal", "low", "medium", "high", "max"];
        const curEffort = String(store.effort || "").toLowerCase();
        els.effortChips.innerHTML = efforts
          .map(function (ef) {
            const active = curEffort === ef.toLowerCase();
            return (
              '<button type="button" class="effort-chip' +
              (active ? " active" : "") +
              '" data-action="pick-effort" data-effort="' +
              escapeHtml(ef) +
              '">' +
              escapeHtml(ef) +
              "</button>"
            );
          })
          .join("");
      }
      if (els.modelPickerList) {
        const models =
          store.availableModels && store.availableModels.length
            ? store.availableModels
            : store.model
              ? [store.model]
              : [];
        if (models.length === 0) {
          els.modelPickerList.innerHTML = '<div class="model-picker-status">Loading models…</div>';
        } else {
          els.modelPickerList.innerHTML = models
            .map(function (m) {
              const active = m === store.model;
              return (
                '<button type="button" class="model-picker-item' +
                (active ? " active" : "") +
                '" data-action="pick-model" data-model="' +
                escapeHtml(m) +
                '">' +
                "<span>" +
                escapeHtml(m) +
                "</span>" +
                (active ? '<span aria-hidden="true">✓</span>' : "") +
                "</button>"
              );
            })
            .join("");
        }
      }
      if (els.modelPickerStatus) {
        const msg =
          statusMsg || (store.turn.busy ? "Wait for current turn to finish before switching." : "");
        els.modelPickerStatus.textContent = msg;
        els.modelPickerStatus.classList.toggle("hidden", !msg);
      }
    }

    async function loadAvailableModels() {
      try {
        const resp = await apiFetch("/api/models", { method: "GET" });
        if (!resp.ok) return;
        const data = await resp.json();
        if (Array.isArray(data.models)) store.availableModels = data.models;
        if (Array.isArray(data.efforts) && data.efforts.length)
          store.availableEfforts = data.efforts;
        if (data.current) {
          if (typeof data.current.model === "string" && data.current.model)
            store.model = data.current.model;
          if (typeof data.current.effort === "string") store.effort = data.current.effort;
        }
        modelsLoaded = true;
        renderComposerMeta();
        if (modelPickerOpen) renderModelPicker();
      } catch (_) {}
    }

    function openModelPicker() {
      if (store.activeThread.type !== "assistant" || !els.modelPickerPopover) return;
      modelPickerOpen = !modelPickerOpen;
      els.modelPickerPopover.classList.toggle("hidden", !modelPickerOpen);
      if (els.modelLabel)
        els.modelLabel.setAttribute("aria-expanded", modelPickerOpen ? "true" : "false");
      if (modelPickerOpen) {
        renderModelPicker();
        if (!modelsLoaded) loadAvailableModels();
      }
    }

    async function applyModelSelection(nextModel, nextEffort) {
      if (store.turn.busy) {
        renderModelPicker("Cannot switch model/effort while a turn is running.");
        return;
      }
      const payload = { client_id: store.clientId };
      if (nextModel) payload.model = nextModel;
      if (nextEffort) payload.effort = nextEffort;

      try {
        const resp = await apiFetch("/api/model", {
          method: "POST",
          body: JSON.stringify(payload),
        });
        const data = await resp.json().catch(function () {
          return {};
        });
        if (!resp.ok || data.ok === false) {
          renderModelPicker(data.message || "Could not update model/effort.");
          return;
        }
        if (typeof data.model === "string") store.model = data.model;
        if (typeof data.effort === "string") store.effort = data.effort;
        renderComposerMeta();
        renderModelPicker();
        showToast("Updated: " + [store.model, store.effort].filter(Boolean).join(" · "));
        if (nextModel) closeModelPicker();
      } catch (_) {
        if (sendOp(Object.assign({ op: "set_model" }, payload))) {
          showToast("Model update sent");
          closeModelPicker();
        } else {
          renderModelPicker("Disconnected — could not update model.");
        }
      }
    }

    function renderComposerMeta() {
      if (!els.modelLabel) return;
      if (store.activeThread.type === "delegation") {
        const id = store.activeThread.id;
        const job = findWorkJob(id) || store.delegationDetails.get(id);
        const title = (job && job.title) || resolveDelegationLabel(id);
        els.modelLabel.textContent = title;
        els.modelLabel.title = title;
        els.modelLabel.disabled = true;
        closeModelPicker();
        if (els.composerInput) {
          els.composerInput.placeholder = "Send instructions…";
          els.composerInput.setAttribute("aria-label", "Send instructions to " + title);
        }
      } else {
        const parts = [store.model || "Simplex", store.effort].filter(Boolean);
        els.modelLabel.title = "Switch model or reasoning effort";
        els.modelLabel.textContent = parts.join(" · ") + " ▾";
        els.modelLabel.disabled = false;
        if (els.composerInput) {
          els.composerInput.placeholder = "Message Simplex…";
          els.composerInput.setAttribute("aria-label", "Message Simplex");
        }
      }
      renderComposerControls();
    }

    function revokePreviewUrl(item) {
      if (item && item.previewUrl && win.URL && typeof win.URL.revokeObjectURL === "function") {
        try {
          win.URL.revokeObjectURL(item.previewUrl);
        } catch (_) {}
      }
    }

    function renderPendingAttachments() {
      if (!els.composerAttachments) return;
      const isAssistant = store.activeThread.type === "assistant";
      if (!isAssistant || store.pendingAttachments.length === 0) {
        els.composerAttachments.classList.add("hidden");
        els.composerAttachments.innerHTML = "";
        return;
      }
      els.composerAttachments.classList.remove("hidden");
      const html = [];
      for (const item of store.pendingAttachments) {
        const displayName = (item.meta && item.meta.name) || item.name || "file";
        const sizeVal =
          item.meta && typeof item.meta.size === "number" ? item.meta.size : item.size;
        const imgSrc =
          item.previewUrl ||
          (item.meta && item.meta.is_image && isSafeUploadUrl(item.meta.url) ? item.meta.url : "");
        const metaText =
          item.status === "uploading"
            ? "Uploading…"
            : item.status === "error"
              ? item.error || "Upload failed"
              : formatBytes(sizeVal);
        const chipClass =
          "pending-att-chip" +
          (item.status === "uploading" ? " uploading" : "") +
          (item.status === "error" ? " error" : "");
        const thumbHtml = imgSrc
          ? '<img class="pending-att-thumb" src="' +
            escapeHtml(imgSrc) +
            '" alt="' +
            escapeHtml(displayName) +
            '" />'
          : '<span class="pending-att-icon" aria-hidden="true">' + buildFileIconSvg() + "</span>";
        html.push(
          '<div class="' +
            chipClass +
            '" data-pending-att="' +
            escapeHtml(item.localId) +
            '">' +
            thumbHtml +
            '<span class="pending-att-info">' +
            '<span class="pending-att-name" title="' +
            escapeHtml(displayName) +
            '">' +
            escapeHtml(displayName) +
            "</span>" +
            '<span class="pending-att-meta">' +
            escapeHtml(metaText) +
            "</span>" +
            "</span>" +
            '<button type="button" class="pending-att-remove" data-action="remove-attachment" data-att-id="' +
            escapeHtml(item.localId) +
            '" aria-label="Remove ' +
            escapeHtml(displayName) +
            '">×</button>' +
            "</div>"
        );
      }
      els.composerAttachments.innerHTML = html.join("");
    }

    function removePendingAttachment(localId) {
      const idx = store.pendingAttachments.findIndex(function (a) {
        return a.localId === localId;
      });
      if (idx < 0) return;
      const removed = store.pendingAttachments.splice(idx, 1)[0];
      revokePreviewUrl(removed);
      renderPendingAttachments();
      renderComposerControls();
    }

    function clearPendingAttachments() {
      for (const item of store.pendingAttachments) {
        revokePreviewUrl(item);
      }
      store.pendingAttachments = [];
      renderPendingAttachments();
      renderComposerControls();
    }

    function fallbackFilenameForMime(mime) {
      if (mime === "image/png") return "pasted-image.png";
      if (mime === "image/jpeg") return "pasted-image.jpg";
      if (mime === "image/webp") return "pasted-image.webp";
      if (mime === "image/gif") return "pasted-image.gif";
      return "attachment.bin";
    }

    async function uploadSingleFile(file) {
      const mime = file.type || "application/octet-stream";
      const fileName =
        file.name && file.name.trim() ? file.name.trim() : fallbackFilenameForMime(mime);
      const isLikelyImage = /^image\/(png|jpeg|webp|gif)$/i.test(mime);
      const previewUrl =
        isLikelyImage && win.URL && typeof win.URL.createObjectURL === "function"
          ? win.URL.createObjectURL(file)
          : "";
      const item = {
        localId: generateId("att"),
        name: fileName,
        mime: mime,
        size: typeof file.size === "number" ? file.size : 0,
        status: "uploading",
        error: null,
        previewUrl: previewUrl,
        meta: null,
      };

      if (item.size > MAX_UPLOAD_BYTES) {
        item.status = "error";
        item.error = "Exceeds 20 MiB limit";
        store.pendingAttachments.push(item);
        renderPendingAttachments();
        renderComposerControls();
        showToast(fileName + " exceeds 20 MiB limit.");
        return;
      }

      store.pendingAttachments.push(item);
      renderPendingAttachments();
      renderComposerControls();

      try {
        const res = await win.fetch("/api/uploads", {
          method: "POST",
          credentials: "same-origin",
          headers: {
            "Content-Type": mime,
            "X-Filename": encodeURIComponent(fileName),
          },
          body: file,
        });
        if (res.status === 401) {
          item.status = "error";
          item.error = "Sign in required";
          showAuthGate("Session expired. Sign in again.");
        } else if (res.status === 413) {
          item.status = "error";
          item.error = "Too large (max 20 MiB)";
        } else if (!res.ok) {
          let errMsg = "Upload failed";
          try {
            const errJson = await res.json();
            if (errJson && (errJson.message || errJson.error)) {
              errMsg = errJson.message || errJson.error;
            }
          } catch (_) {}
          item.status = "error";
          item.error = errMsg;
        } else {
          const data = await res.json();
          if (data && data.id && isSafeUploadUrl(data.url)) {
            item.status = "ready";
            item.meta = data;
            item.name = data.name || fileName;
            item.size = typeof data.size === "number" ? data.size : item.size;
            if (!data.is_image && item.previewUrl) {
              revokePreviewUrl(item);
              item.previewUrl = "";
            }
          } else {
            item.status = "error";
            item.error = "Invalid upload response";
          }
        }
      } catch (_) {
        item.status = "error";
        item.error = "Network error";
      }

      renderPendingAttachments();
      renderComposerControls();
    }

    function handleFilesSelected(fileList) {
      if (!fileList || fileList.length === 0) return;
      if (store.activeThread.type !== "assistant") {
        showToast("Attachments are only supported in the Assistant thread.");
        return;
      }
      const files = Array.from(fileList);
      for (const file of files) {
        if (store.pendingAttachments.length >= MAX_ATTACHMENTS) {
          showToast("Maximum " + MAX_ATTACHMENTS + " attachments per message.");
          break;
        }
        uploadSingleFile(file);
      }
    }

    function renderComposerControls() {
      const isAssistant = store.activeThread.type === "assistant";
      const hasInput = Boolean(els.composerInput && els.composerInput.value.trim().length > 0);
      const hasNotes = getThreadReviewNotes().length > 0;
      const readyAttachments = store.pendingAttachments.filter(function (a) {
        return a.status === "ready" && a.meta;
      });
      const hasUploading = store.pendingAttachments.some(function (a) {
        return a.status === "uploading";
      });

      if (els.attachBtn) {
        els.attachBtn.classList.toggle("hidden", !isAssistant);
      }
      if (els.stopBtn) {
        els.stopBtn.classList.toggle("hidden", !(isAssistant && store.turn.busy));
      }
      if (els.sendBtn) {
        els.sendBtn.disabled =
          hasUploading || !(hasInput || hasNotes || (isAssistant && readyAttachments.length > 0));
      }
      renderPendingAttachments();
      renderDeepenControls();
    }

    function renderDeepenControls() {
      const isAssistant = store.activeThread.type === "assistant";
      const d = store.deepen;
      const hasDraft = Boolean(els.composerInput && els.composerInput.value.trim().length > 0);

      if (els.deepenStartBtn) {
        const showStart = isAssistant && d.available && !d.running && hasDraft;
        els.deepenStartBtn.classList.toggle("hidden", !showStart);
      }

      if (els.deepenStrip) {
        const showStrip = isAssistant && (d.running || d.can_undo);
        els.deepenStrip.classList.toggle("hidden", !showStrip);
        if (els.deepenStripDot) {
          els.deepenStripDot.className = d.running ? "dot pulse" : "dot live";
        }
        if (els.deepenStripText) {
          if (d.running) {
            const countSuffix = d.tool_count > 0 ? " (" + d.tool_count + " tools)" : "";
            els.deepenStripText.textContent = (d.activity || "Deepening prompt…") + countSuffix;
          } else if (d.can_undo) {
            els.deepenStripText.textContent = "Prompt deepened";
          }
        }
        if (els.deepenCancelBtn) els.deepenCancelBtn.classList.toggle("hidden", !d.running);
        if (els.deepenUndoBtn)
          els.deepenUndoBtn.classList.toggle("hidden", !(!d.running && d.can_undo));
      }
    }

    function flushDraftSync() {
      if (store.activeThread.type !== "assistant") return false;
      if (!store.draft.dirty || store.draft.conflict) {
        draftPendingFlush = false;
        store.draft.syncState = deriveDraftSyncState(store.draft, Boolean(draftDebounceTimer));
        return false;
      }
      const now = Date.now();
      if (
        store.draft.inflight &&
        now - (store.draft.inflight.sentAt || 0) < DRAFT_INFLIGHT_TIMEOUT_MS
      ) {
        draftPendingFlush = true;
        store.draft.syncState = "inflight";
        return false;
      }
      draftPendingFlush = false;
      const sent = sendOp({
        op: "draft_update",
        text: store.draft.text,
        cursor: store.draft.cursor,
        base_rev: store.draft.rev,
        client_id: store.clientId,
      });
      if (!sent) {
        store.draft.inflight = null;
        draftPendingFlush = true;
        store.draft.syncState = deriveDraftSyncState(store.draft, Boolean(draftDebounceTimer));
        return false;
      }
      // Track inflight send WITHOUT clearing store.draft.dirty (cleared only on server ack)
      markDraftSent(store, store.draft.text, store.draft.cursor);
      return true;
    }

    function scheduleDraftSync() {
      if (store.activeThread.type !== "assistant") return;
      const text = els.composerInput ? els.composerInput.value : "";
      const cursor = els.composerInput
        ? els.composerInput.selectionStart || text.length
        : text.length;
      setLocalDraft(store, text, cursor);

      // ISM-17: never schedule/send draft updates while in conflict state
      if (store.draft.conflict) {
        cancelPendingDraftSync();
        store.draft.syncState = "conflict";
        return;
      }

      if (draftDebounceTimer) win.clearTimeout(draftDebounceTimer);
      draftDebounceTimer = win.setTimeout(function () {
        draftDebounceTimer = null;
        flushDraftSync();
      }, DRAFT_DEBOUNCE_MS);
      store.draft.syncState = deriveDraftSyncState(store.draft, true);
    }

    function currentThreadId() {
      return store.activeThread.type === "delegation" ? store.activeThread.id : "assistant";
    }

    function getThreadReviewNotes() {
      const tid = currentThreadId();
      return store.reviewNotes.filter(function (n) {
        return n.threadId === tid;
      });
    }

    function renderReviewNotesTray() {
      const notes = getThreadReviewNotes();
      if (!els.reviewNotesTray) return;
      els.reviewNotesTray.classList.toggle("has-notes", notes.length > 0);
      if (els.traySummaryLabel) {
        els.traySummaryLabel.textContent =
          notes.length + (notes.length === 1 ? " review note attached" : " review notes attached");
      }
      if (els.trayList) {
        els.trayList.innerHTML = notes
          .map(function (note) {
            return (
              '<div class="tray-row">' +
              '<button type="button" class="tray-note-btn" data-action="jump-note" data-note-id="' +
              escapeHtml(note.id) +
              '">' +
              '<span class="tray-note-glyph" aria-hidden="true">◆</span>' +
              '<span class="tray-note-anchor">' +
              escapeHtml(note.tabTitle + (note.anchorLabel ? " · " + note.anchorLabel : "")) +
              "</span>" +
              '<span class="tray-note-snippet">' +
              escapeHtml(note.body) +
              "</span>" +
              "</button>" +
              '<button type="button" class="tray-note-del" data-action="delete-note" data-note-id="' +
              escapeHtml(note.id) +
              '" aria-label="Remove note">×</button>' +
              "</div>"
            );
          })
          .join("");
      }
      renderComposerControls();
      syncReviewFooter();
    }

    function syncReviewFooter() {
      const notes = getThreadReviewNotes();
      if (els.commentCountBtn) {
        els.commentCountBtn.textContent = notes.length + (notes.length === 1 ? " note" : " notes");
        els.commentCountBtn.classList.toggle("has-notes", notes.length > 0);
      }
      if (els.reviewFooter) {
        els.reviewFooter.classList.toggle("has-notes", notes.length > 0);
      }
      if (els.reviewAttachedCount) {
        els.reviewAttachedCount.textContent =
          notes.length + (notes.length === 1 ? " note attached" : " notes attached");
      }
      if (els.reviewDraftHint) {
        const draftLen = els.composerInput ? els.composerInput.value.trim().length : 0;
        els.reviewDraftHint.textContent = draftLen > 0 ? "+ composer draft" : "";
      }
      if (els.reviewFooterHint && store.activeThread.type === "delegation") {
        const id = store.activeThread.id;
        const job = mergeWorkSummaryAndDetail(findWorkJob(id), store.delegationDetails.get(id));
        const rev = extractDelegationRev(job);
        els.reviewFooterHint.textContent = id + (rev != null ? " · rev " + rev : "");
      } else if (els.reviewFooterHint) {
        els.reviewFooterHint.textContent = "";
      }
      if (els.reviewApproveBtn) {
        let canApprove = false;
        let revStr = "";
        let seqStr = "";
        if (store.activeThread.type === "delegation") {
          const id = store.activeThread.id;
          const job = mergeWorkSummaryAndDetail(findWorkJob(id), store.delegationDetails.get(id));
          canApprove = Boolean(
            job && job.state === "needs_you" && answered.get(id) !== approvalRevisionKey(job)
          );
          const revNum = extractDelegationRev(job);
          revStr = revNum != null ? String(revNum) : "";
          const seqVal =
            job && job.guard && job.guard.decision_seq != null
              ? job.guard.decision_seq
              : job && job.decision_seq != null
                ? job.decision_seq
                : "";
          seqStr = seqVal != null ? String(seqVal) : "";
        }
        els.reviewApproveBtn.classList.toggle("hidden", !canApprove);
        els.reviewApproveBtn.disabled = Boolean(isReviewSheetLoading());
        els.reviewApproveBtn.setAttribute("data-rev", revStr);
        els.reviewApproveBtn.setAttribute("data-decision-seq", seqStr);
      }
    }

    function openDelegationReview(rawId, preferredTabId, focusNoteId) {
      if (!rawId) return;
      activeNoteId = focusNoteId || "";
      editingAnchor = null;
      const match = findWorkJob(rawId);
      const id = match ? match.id : rawId;
      let tabSlug = "";
      if (preferredTabId) {
        const detail = store.delegationDetails.get(id);
        const tabs = buildReviewTabsForDelegation(
          mergeWorkSummaryAndDetail(match, detail) || detail,
          match
        );
        const found = tabs.find(function (t) {
          return t.id === preferredTabId;
        });
        tabSlug = found ? Router.buildReviewTabSlug(found) : String(preferredTabId);
      }
      const url = buildDelegationUrl(id, tabSlug);
      const nav = router.navigate(url);
      if (!nav.changed) {
        reconcileRoute();
      }
    }

    function openReviewSheet(preferredTabId, focusNoteId) {
      activeNoteId = focusNoteId || "";
      editingAnchor = null;
      if (store.activeThread.type === "delegation" && store.activeThread.id) {
        openDelegationReview(store.activeThread.id, preferredTabId, focusNoteId);
        return;
      }
      const tabSlug = preferredTabId ? String(preferredTabId) : "latest";
      const url = tabSlug ? "/review/" + encodeURIComponent(tabSlug) : "/review";
      const nav = router.navigate(url);
      if (!nav.changed) {
        reconcileRoute();
      }
    }

    function closeReviewSheet() {
      editingAnchor = null;
      if (currentRoute && currentRoute.kind === "delegation" && currentRoute.review) {
        const parentUrl = currentRoute.delegationId
          ? buildDelegationUrl(currentRoute.delegationId, null)
          : currentRoute.ref && currentRoute.ref.raw
            ? "/work/" + currentRoute.ref.raw
            : "/work";
        const nav = router.navigate(parentUrl);
        if (!nav.changed) reconcileRoute();
        return;
      }
      if (currentRoute && currentRoute.kind === "assistant" && currentRoute.review) {
        const nav = router.navigate("/");
        if (!nav.changed) reconcileRoute();
        return;
      }
      syncReviewSheetFromRoute();
      renderReviewNotesTray();
    }

    function selectReviewTab(tabId) {
      if (!tabId) return;
      editingAnchor = null;
      const tab = reviewTabs.find(function (t) {
        return t.id === tabId;
      });
      const tabSlug = tab ? Router.buildReviewTabSlug(tab) : String(tabId);
      if (currentRoute && currentRoute.kind === "delegation" && currentRoute.delegationId) {
        const url = buildDelegationUrl(currentRoute.delegationId, tabSlug);
        const nav = router.navigate(url);
        if (!nav.changed) reconcileRoute();
        return;
      }
      const url = tabSlug ? "/review/" + encodeURIComponent(tabSlug) : "/review";
      const nav = router.navigate(url);
      if (!nav.changed) reconcileRoute();
    }

    function renderReviewTabs() {
      if (!els.reviewTabs) return;
      if (isReviewSheetLoading()) {
        els.reviewTabs.innerHTML =
          '<span class="review-tabs-loading" role="status">Loading artifacts…</span>';
        return;
      }
      const tid = currentThreadId();
      const activeId = getActiveReviewTabId();
      els.reviewTabs.innerHTML = reviewTabs
        .map(function (tab) {
          const count = store.reviewNotes.filter(function (n) {
            return n.threadId === tid && n.tabId === tab.id;
          }).length;
          const active = tab.id === activeId;
          return (
            '<button type="button" class="art-tab' +
            (active ? " active" : "") +
            '" role="tab" data-action="select-review-tab" data-tab-id="' +
            escapeHtml(tab.id) +
            '" aria-selected="' +
            (active ? "true" : "false") +
            '">' +
            "<span>" +
            escapeHtml(tab.title) +
            "</span>" +
            (count > 0 ? '<span class="tab-count">' + count + "</span>" : "") +
            "</button>"
          );
        })
        .join("");
    }

    function renderInlineCommentsHtml(tabId, anchorKey, anchorLabel) {
      const tid = currentThreadId();
      const matching = store.reviewNotes.filter(function (n) {
        return n.threadId === tid && n.tabId === tabId && n.anchorKey === anchorKey;
      });
      let html = matching
        .map(function (note) {
          if (editingAnchor && editingAnchor.noteId === note.id) {
            return renderInlineEditorHtml(editingAnchor, note.body);
          }
          return (
            '<div class="inline-comment-card' +
            (activeNoteId === note.id ? " active" : "") +
            '" data-action="edit-note" data-note-id="' +
            escapeHtml(note.id) +
            '">' +
            '<div class="inline-comment-meta">' +
            "<span>" +
            escapeHtml(note.anchorLabel || anchorLabel) +
            "</span>" +
            '<span class="inline-comment-actions">' +
            '<button type="button" class="ann-del" data-action="delete-note" data-note-id="' +
            escapeHtml(note.id) +
            '" aria-label="Delete note">×</button>' +
            "</span>" +
            "</div>" +
            "<div>" +
            escapeHtml(note.body) +
            "</div>" +
            "</div>"
          );
        })
        .join("");

      if (
        editingAnchor &&
        !editingAnchor.noteId &&
        editingAnchor.tabId === tabId &&
        editingAnchor.anchorKey === anchorKey
      ) {
        html += renderInlineEditorHtml(editingAnchor, "");
      }
      return html;
    }

    function renderInlineEditorHtml(anchor, initialBody) {
      return (
        '<div class="inline-editor" data-inline-editor="true">' +
        '<div class="inline-comment-meta"><span>Note on ' +
        escapeHtml(anchor.anchorLabel) +
        "</span></div>" +
        '<textarea id="inlineNoteTextarea" placeholder="Add review note…">' +
        escapeHtml(initialBody || "") +
        "</textarea>" +
        '<div class="inline-editor-actions">' +
        (anchor.noteId
          ? '<button type="button" class="btn-danger-quiet" data-action="delete-note" data-note-id="' +
            escapeHtml(anchor.noteId) +
            '">Delete</button>'
          : "") +
        '<button type="button" class="btn-secondary" data-action="cancel-inline-note">Cancel</button>' +
        '<button type="button" class="btn-primary" data-action="save-inline-note">Save note</button>' +
        "</div>" +
        "</div>"
      );
    }

    function renderReviewStage() {
      if (!els.reviewStage) return;
      const prevInlineTa =
        editingAnchor && doc && typeof doc.getElementById === "function"
          ? doc.getElementById("inlineNoteTextarea")
          : null;
      const preservedInlineDraft = prevInlineTa ? prevInlineTa.value : null;
      if (isReviewSheetLoading()) {
        els.reviewStage.innerHTML =
          '<div class="review-loading" role="status">' +
          '<span class="dot pulse" aria-hidden="true"></span>' +
          "<span>Loading code diff, artifacts, and transcript…</span>" +
          "</div>";
        return;
      }
      const activeId = getActiveReviewTabId();
      const tab =
        reviewTabs.find(function (t) {
          return t.id === activeId;
        }) || reviewTabs[0];
      if (!tab) {
        const errId = getReviewSheetDelegationId();
        const detailErr = errId ? store.delegationErrors.get(errId) : null;
        if (detailErr && detailErr.status !== 404) {
          els.reviewStage.innerHTML =
            '<div class="wd-detail-error" role="status">' +
            "<span>" +
            escapeHtml(detailErr.message || "Could not load delegation details.") +
            "</span>" +
            '<button type="button" class="quiet-inline-btn" data-action="retry-delegation-detail" data-delegation-id="' +
            escapeHtml(errId) +
            '">Retry</button>' +
            "</div>";
          return;
        }
        els.reviewStage.innerHTML = "";
        return;
      }

      const tid = currentThreadId();

      if (tab.kind === "diff") {
        const lines = String(tab.content || "").split("\n");
        let rowsHtml = "";
        lines.forEach(function (line, idx) {
          const ln = idx + 1;
          const anchorKey = "line_" + ln;
          const anchorLabel = "L" + ln;
          const hasAnn = store.reviewNotes.some(function (n) {
            return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
          });
          let cls = "diff-row";
          if (line.startsWith("+") && !line.startsWith("+++")) cls += " add";
          else if (line.startsWith("-") && !line.startsWith("---")) cls += " del";
          else if (line.startsWith("@@")) cls += " hunk";
          if (hasAnn) cls += " has-ann";

          rowsHtml +=
            '<div class="' +
            cls +
            '">' +
            '<button type="button" class="diff-gutter-btn" data-action="start-note" data-tab-id="' +
            escapeHtml(tab.id) +
            '" data-anchor-key="' +
            anchorKey +
            '" data-anchor-label="' +
            anchorLabel +
            '" data-quote="' +
            escapeHtml(line.slice(0, 120)) +
            '" title="Add note on ' +
            anchorLabel +
            '">+</button>' +
            '<span class="diff-ln">' +
            ln +
            "</span>" +
            '<span class="diff-code">' +
            escapeHtml(line) +
            "</span>" +
            "</div>" +
            renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel);
        });

        els.reviewStage.innerHTML =
          (tab.path ? '<div class="diff-file-name">' + escapeHtml(tab.path) + "</div>" : "") +
          '<div class="diff-table">' +
          rowsHtml +
          "</div>";
      } else if (tab.kind === "sections") {
        const sections = tab.sections || [];
        els.reviewStage.innerHTML =
          '<article class="doc-article">' +
          sections
            .map(function (sec, idx) {
              const anchorKey = "sec_" + idx;
              const anchorLabel = sec.label || "Section " + (idx + 1);
              const hasAnn = store.reviewNotes.some(function (n) {
                return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
              });
              return (
                '<div class="doc-block-wrap' +
                (hasAnn ? " has-ann" : "") +
                '">' +
                '<button type="button" class="doc-gutter-btn" data-action="start-note" data-tab-id="' +
                escapeHtml(tab.id) +
                '" data-anchor-key="' +
                anchorKey +
                '" data-anchor-label="' +
                escapeHtml(anchorLabel) +
                '" data-quote="' +
                escapeHtml(sec.text.slice(0, 120)) +
                '" title="Add note">+</button>' +
                '<div class="doc-block-label">' +
                escapeHtml(anchorLabel) +
                "</div>" +
                '<div class="prose">' +
                renderMarkdown(sec.text) +
                "</div>" +
                renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel) +
                "</div>"
              );
            })
            .join("") +
          "</article>";
      } else {
        const paragraphs = String(tab.content || "")
          .split(/\n\n+/)
          .filter(function (p) {
            return p.trim().length > 0;
          });
        const blocks = paragraphs.length > 0 ? paragraphs : [String(tab.content || "")];
        els.reviewStage.innerHTML =
          (tab.path ? '<div class="diff-file-name">' + escapeHtml(tab.path) + "</div>" : "") +
          '<article class="doc-article">' +
          blocks
            .map(function (blk, idx) {
              const anchorKey = "blk_" + idx;
              const anchorLabel = "§" + (idx + 1);
              const hasAnn = store.reviewNotes.some(function (n) {
                return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
              });
              return (
                '<div class="doc-block-wrap' +
                (hasAnn ? " has-ann" : "") +
                '">' +
                '<button type="button" class="doc-gutter-btn" data-action="start-note" data-tab-id="' +
                escapeHtml(tab.id) +
                '" data-anchor-key="' +
                anchorKey +
                '" data-anchor-label="' +
                anchorLabel +
                '" data-quote="' +
                escapeHtml(blk.slice(0, 120)) +
                '" title="Add note on ' +
                anchorLabel +
                '">+</button>' +
                '<div class="prose">' +
                renderMarkdown(blk) +
                "</div>" +
                renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel) +
                "</div>"
              );
            })
            .join("") +
          "</article>";
      }

      const ta = doc.getElementById("inlineNoteTextarea");
      if (ta) {
        if (preservedInlineDraft !== null && preservedInlineDraft !== ta.value) {
          ta.value = preservedInlineDraft;
        }
        ta.focus();
        if (typeof ta.setSelectionRange === "function") {
          ta.setSelectionRange(ta.value.length, ta.value.length);
        }
      }
    }

    function saveInlineNote() {
      if (!editingAnchor) return;
      const ta = doc.getElementById("inlineNoteTextarea");
      const body = ta ? ta.value.trim() : "";
      if (!body) {
        editingAnchor = null;
        renderReviewStage();
        return;
      }

      const tab = reviewTabs.find(function (t) {
        return t.id === editingAnchor.tabId;
      });
      if (editingAnchor.noteId) {
        const existing = store.reviewNotes.find(function (n) {
          return n.id === editingAnchor.noteId;
        });
        if (existing) existing.body = body;
      } else {
        const note = {
          id: generateId("note"),
          threadId: currentThreadId(),
          tabId: editingAnchor.tabId,
          tabTitle: tab ? tab.title : "Review",
          anchorKey: editingAnchor.anchorKey,
          anchorLabel: editingAnchor.anchorLabel,
          quote: editingAnchor.quote || "",
          body: body,
        };
        store.reviewNotes.push(note);
        activeNoteId = note.id;
      }
      editingAnchor = null;
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
    }

    function deleteReviewNote(noteId) {
      store.reviewNotes = store.reviewNotes.filter(function (n) {
        return n.id !== noteId;
      });
      if (editingAnchor && editingAnchor.noteId === noteId) editingAnchor = null;
      if (activeNoteId === noteId) activeNoteId = "";
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
      if (store.activeThread.type === "delegation") renderDelegationStream();
    }

    function clearThreadReviewNotes() {
      const tid = currentThreadId();
      store.reviewNotes = store.reviewNotes.filter(function (n) {
        return n.threadId !== tid;
      });
      editingAnchor = null;
      activeNoteId = "";
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
    }

    function cancelPendingDraftSync() {
      if (draftDebounceTimer) {
        win.clearTimeout(draftDebounceTimer);
        draftDebounceTimer = null;
      }
      draftPendingFlush = false;
      if (store && store.draft) {
        store.draft.syncState = deriveDraftSyncState(store.draft, false);
      }
    }

    async function postDelegationMutation(path, payload, delegationId) {
      const resp = await apiFetch(path, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload || {}),
      });
      if (resp.status === 401) return { ok: false, authExpired: true };
      let body = null;
      try {
        body = await resp.json();
      } catch (_) {}
      if (resp.ok && (!body || body.ok !== false)) {
        return { ok: true, body: body };
      }
      const errCode = body && (body.error || body.code) ? String(body.error || body.code) : "";
      const errMsg =
        body && body.message
          ? String(body.message)
          : errCode || "Request failed (" + resp.status + ").";
      if (
        resp.status === 409 ||
        errCode === "stale_revision" ||
        errCode === "no_pending_decision"
      ) {
        showToast("Delegation changed elsewhere — refreshed");
        if (delegationId) loadDelegationDetail(delegationId, true);
        return { ok: false, conflict: true, code: errCode, message: errMsg };
      }
      showToast(errMsg);
      return { ok: false, code: errCode, message: errMsg };
    }

    function setSideChatDrawerOpen(open, opts) {
      store.sideChatOpen = Boolean(open);
      renderSideChatDrawer();
      if (opts && opts.skipFocus) return;
      const target =
        open && !els.sideChatInput?.disabled
          ? els.sideChatInput
          : open
            ? els.sideChatHideBtn
            : els.sideChatToggleBtn;
      if (target && typeof target.focus === "function") target.focus();
    }

    function openSideChatDrawer(opts) {
      setSideChatDrawerOpen(true, opts);
    }

    function toggleSideChatDrawer() {
      setSideChatDrawerOpen(!store.sideChatOpen);
    }

    function showSideChatUndoCloseToast(sideChatId) {
      showToast("Side chat closing — RAM wipe in 10s", {
        durationMs: 10000,
        actionLabel: "Undo",
        onAction: function () {
          sendOp({ op: "side_chat_undo_close", side_chat_id: sideChatId });
        },
      });
    }

    function applyPromotedFrameToMainComposer(framedText, alreadySubmitted) {
      if (win.innerWidth < MOBILE_BREAKPOINT) setSideChatDrawerOpen(false);
      if (alreadySubmitted) {
        showToast("Summary sent to main · Side chat frozen");
        return;
      }
      if (els.composerInput) {
        const existing = els.composerInput.value.trim();
        const nextVal = existing ? existing + "\n\n" + framedText : framedText;
        els.composerInput.value = nextVal;
        autoResizeComposer();
        setLocalDraft(store, nextVal, nextVal.length);
        renderComposerControls();
        if (typeof els.composerInput.focus === "function") els.composerInput.focus();
      }
      showToast("Promoted to main composer · Side chat frozen");
    }

    function startFreshSideChat(mode, initialPrompt) {
      const nextMode = mode === "blank" ? "blank" : "fork";
      store.sideChatMode = nextMode;
      const payload = { op: "side_chat_start", mode: nextMode };
      if (initialPrompt && initialPrompt.trim()) {
        payload.initial_prompt = initialPrompt.trim();
      }
      if (sendOp(payload)) {
        store.pendingScratchStart = !getActiveSideChat(store);
      }
      renderSideChatDrawer();
    }

    function sendSideChatPrompt(rawPrompt, opts) {
      const text = String(rawPrompt || "").trim();
      if (!text) return;
      const options = opts || {};
      const active = getActiveSideChat(store);
      if (options.reuseActive && active && active.state === "active" && !active.busy) {
        sendOp({ op: "side_chat_message", side_chat_id: active.id, text: text });
      } else if (!options.reuseActive && active && active.state === "active" && !active.busy) {
        sendOp({ op: "side_chat_message", side_chat_id: active.id, text: text });
      } else {
        startFreshSideChat(store.sideChatMode, text);
      }
    }

    function submitSideChatInput() {
      if (!els.sideChatInput) return;
      const text = els.sideChatInput.value.trim();
      if (!text) return;
      const active = getActiveSideChat(store);
      if (active && active.state === "frozen") {
        showToast("This side chat is frozen after promotion. Start a new side chat.");
        return;
      }
      if (active && active.busy) {
        showToast("Wait for the current side answer or click Stop.");
        return;
      }
      els.sideChatInput.value = "";
      store.sideChatDrafts.delete(active?.id || "");
      sendSideChatPrompt(text, { reuseActive: true });
      renderSideChatDrawer();
    }

    function renderSideChatPicker(active) {
      if (els.sideChatPicker) {
        const chats = Array.from(store.sideChats.values()).filter((chat) => chat.state !== "grace");
        const picker = els.sideChatPicker;
        const scratch = store.sideChatDrafts.get("")
          ? '<option value="">Unsent draft</option>'
          : "";
        picker.classList.toggle("hidden", chats.length < (scratch ? 1 : 2));
        const options =
          scratch +
          chats
            .map((chat, index) => {
              const first = chat.entries.find((entry) => entry.role === "user");
              const label = first?.text.trim().slice(0, 64) || "Side chat " + (index + 1);
              const status = chat.busy ? " · Working" : chat.state === "frozen" ? " · Frozen" : "";
              return (
                '<option value="' +
                escapeHtml(chat.id) +
                '">' +
                escapeHtml(label + status) +
                "</option>"
              );
            })
            .join("");
        if (picker.innerHTML !== options) picker.innerHTML = options;
        picker.value = active?.id || "";
      }
    }

    function renderSideChatDrawer() {
      const active = getActiveSideChat(store);
      const hasLive = Boolean(active && active.state !== "grace" && active.state !== "purged");
      const isFrozen = Boolean(active && active.state === "frozen");
      const isBusy = Boolean(active && active.busy);
      for (const id of store.sideChatDrafts.keys()) {
        if (id && !store.sideChats.has(id)) store.sideChatDrafts.delete(id);
      }
      renderSideChatPicker(active);
      if (els.app && els.app.classList.contains("side-chat-open") !== store.sideChatOpen) {
        els.app.classList.toggle("side-chat-open", store.sideChatOpen);
        setCssVarOnApp("--side-chat-w", SIDE_CHAT_WIDTH + "px");
        if (store.sideChatOpen && win.innerWidth < MOBILE_BREAKPOINT) {
          closeRightDock();
          toggleRail(true, { skipFocus: true });
        }
        syncRailInertState();
        applyRailWidth(railWidth, false);
      }

      if (els.sideChatToggleDot) {
        els.sideChatToggleDot.classList.toggle("hidden", !hasLive);
      }
      if (els.sideChatToggleBtn) {
        els.sideChatToggleBtn.classList.toggle("is-open", store.sideChatOpen);
        els.sideChatToggleBtn.setAttribute("aria-expanded", store.sideChatOpen ? "true" : "false");
      }
      if (els.sideDock) {
        els.sideDock.classList.toggle("hidden", !store.sideChatOpen);
        els.sideDock.setAttribute("aria-hidden", store.sideChatOpen ? "false" : "true");
      }

      const displayMode = active ? active.mode : store.sideChatMode;
      if (els.sideChatContextLabel) {
        els.sideChatContextLabel.textContent = displayMode === "blank" ? "Blank" : "Fork";
      }
      if (els.sideChatActionsBtn) els.sideChatActionsBtn.disabled = !hasLive;
      if (sideMenu && (!store.sideChatOpen || sideMenu.chatId !== active?.id)) closeSideMenu();
      if (els.sideChatModelLabel) {
        els.sideChatModelLabel.textContent = active && active.model ? active.model : "Local fast";
      }
      if (els.sideChatEscalateBtn) {
        const escalated = Boolean(active && active.escalated);
        els.sideChatEscalateBtn.classList.toggle("is-escalated", escalated);
        els.sideChatEscalateBtn.textContent = escalated ? "Escalated" : "Escalate";
        els.sideChatEscalateBtn.disabled = !hasLive || isBusy || isFrozen;
      }
      if (els.sideChatCloseBtn) els.sideChatCloseBtn.classList.toggle("hidden", !hasLive);
      if (els.sideChatEraseBtn) els.sideChatEraseBtn.classList.toggle("hidden", !hasLive);
      if (els.sideChatFrozenBanner) els.sideChatFrozenBanner.classList.toggle("hidden", !isFrozen);

      const hasAssistantReply = Boolean(
        active &&
          active.entries.some(function (e) {
            return e.role === "assistant";
          })
      );
      if (els.sideChatPromoteBar) {
        els.sideChatPromoteBar.classList.toggle("hidden", !(hasLive && hasAssistantReply));
      }
      if (els.sideChatPromoteBtn) {
        els.sideChatPromoteBtn.disabled = isBusy || isFrozen;
        els.sideChatPromoteBtn.textContent = isFrozen ? "Promoted" : "Summarize to main";
      }

      if (els.sideChatInput) {
        const draft = store.sideChatDrafts.get(active?.id || "") || "";
        if (els.sideChatInput.value !== draft) els.sideChatInput.value = draft;
        els.sideChatInput.disabled = isFrozen;
        els.sideChatInput.placeholder = isFrozen
          ? "Frozen after promotion — click New for another side chat"
          : displayMode === "fork"
            ? "Ask about this thread… (/btw)"
            : "Ask in blank scratchpad…";
      }
      if (els.sideChatStopBtn) els.sideChatStopBtn.classList.toggle("hidden", !isBusy);
      if (els.sideChatSendBtn) {
        els.sideChatSendBtn.classList.toggle("hidden", isBusy);
        els.sideChatSendBtn.disabled =
          isFrozen || !(els.sideChatInput && els.sideChatInput.value.trim().length > 0);
      }

      if (!els.sideChatStream) return;
      if (!active || (active.entries.length === 0 && !active.streaming_text)) {
        els.sideChatStream.innerHTML =
          '<div class="side-empty-state">' +
          '<div class="side-empty-title">Ephemeral side chat</div>' +
          '<div class="side-empty-hint">' +
          (displayMode === "fork"
            ? "Forks the current main thread prefix in read-only RAM. Zero disk writes, zero recall pollution."
            : "Fresh read-only scratchpad in RAM. Zero disk writes, zero recall pollution.") +
          "<br/>Tip: type <code>/btw &lt;question&gt;</code> or press <code>Ctrl/Cmd+;</code> anytime." +
          "</div></div>";
        return;
      }

      const chunks = [];
      for (const entry of active.entries) {
        if (entry.role === "user") {
          chunks.push(
            '<div class="side-entry side-entry-user"><div class="side-bubble">' +
              escapeHtml(entry.text) +
              "</div></div>"
          );
        } else if (entry.role === "notice") {
          chunks.push(
            '<div class="side-entry side-entry-notice">' + escapeHtml(entry.text) + "</div>"
          );
        } else {
          const meta = entry.model
            ? '<div class="side-entry-meta">' + escapeHtml(entry.model) + "</div>"
            : "";
          chunks.push(
            '<div class="side-entry side-entry-assistant"><div class="side-bubble">' +
              renderMarkdown(entry.text, { layoutMode: store.layoutMode }) +
              "</div>" +
              meta +
              "</div>"
          );
        }
      }
      if (active.streaming_text) {
        chunks.push(
          '<div class="side-entry side-entry-assistant is-streaming"><div class="side-bubble">' +
            renderMarkdown(active.streaming_text, { layoutMode: store.layoutMode }) +
            "</div></div>"
        );
      } else if (active.busy) {
        chunks.push('<div class="side-entry side-entry-notice">Thinking…</div>');
      }
      els.sideChatStream.innerHTML = chunks.join("");
      els.sideChatStream.scrollTop = els.sideChatStream.scrollHeight;
    }

    let selectedStreamQuote = "";

    function hideSelectionSidePop() {
      selectedStreamQuote = "";
      if (els.selectionSideAskBtn) {
        els.selectionSideAskBtn.classList.add("hidden");
      }
    }

    function updateSelectionSidePop() {
      if (!els.selectionSideAskBtn || !els.stream || typeof win.getSelection !== "function") return;
      const sel = win.getSelection();
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
        hideSelectionSidePop();
        return;
      }
      const text = String(sel.toString() || "").trim();
      if (text.length < 3 || text.length > 2000) {
        hideSelectionSidePop();
        return;
      }
      const range = sel.getRangeAt(0);
      const container = range.commonAncestorContainer;
      if (!container || (els.stream !== container && !els.stream.contains(container))) {
        hideSelectionSidePop();
        return;
      }
      const rect = range.getBoundingClientRect();
      if (!rect || (rect.width === 0 && rect.height === 0)) {
        hideSelectionSidePop();
        return;
      }
      selectedStreamQuote = text;
      const left = Math.max(
        80,
        Math.min((win.innerWidth || 1000) - 80, rect.left + rect.width / 2)
      );
      const top = Math.max(54, rect.top - 8);
      els.selectionSideAskBtn.style.left = Math.round(left) + "px";
      els.selectionSideAskBtn.style.top = Math.round(top) + "px";
      els.selectionSideAskBtn.classList.remove("hidden");
    }

    async function submitComposerMessage(opts) {
      const options = opts && typeof opts === "object" ? opts : {};
      const isDirectRetry = Boolean(options.reuseSubmissionId);
      const hasOverrideText = options.overrideText != null;
      const rawText =
        isDirectRetry || hasOverrideText
          ? String(options.overrideText || "").trim()
          : els.composerInput
            ? els.composerInput.value.trim()
            : "";
      const notes = isDirectRetry ? [] : getThreadReviewNotes();
      const notesBlock = formatReviewNotesBlock(notes);
      const combined = [rawText, notesBlock].filter(Boolean).join("\n\n");

      if (!isDirectRetry && store.activeThread.type === "assistant") {
        const btw = parseBtwCommand(rawText);
        if (btw) {
          if (els.composerInput) {
            els.composerInput.value = "";
            autoResizeComposer();
            setLocalDraft(store, "", 0);
            markDraftSent(store, "", 0);
            sendOp({
              op: "draft_update",
              text: "",
              cursor: 0,
              base_rev: store.draft.rev,
              client_id: store.clientId,
            });
          }
          openSideChatDrawer();
          if (btw.question) {
            sendSideChatPrompt(btw.question, { reuseActive: true });
          } else if (els.sideChatInput) {
            els.sideChatInput.focus();
          }
          renderComposerControls();
          return;
        }
      }

      if (!isDirectRetry && store.activeThread.type === "delegation") {
        if (!combined) return;
        const id = store.activeThread.id;
        const detail = store.delegationDetails.get(id);
        const summary = findWorkJob(id);
        const effRev =
          detail && detail.guard && detail.guard.rev != null
            ? detail.guard.rev
            : detail && detail.rev != null
              ? detail.rev
              : summary && summary.rev != null
                ? summary.rev
                : null;
        const payload = {
          id: id,
          instruction: combined,
          client_id: store.clientId,
        };
        if (effRev != null) payload.rev = effRev;

        if (els.sendBtn) els.sendBtn.disabled = true;
        try {
          const result = await postDelegationMutation("/api/steer", payload, id);
          if (!result.ok) return;
          if (els.composerInput) {
            els.composerInput.value = "";
            autoResizeComposer();
          }
          clearThreadReviewNotes();
          showToast("Steer sent");
          loadDelegationDetail(id, true);
        } catch (_) {
          showToast("Disconnected — could not send steer instruction.");
        } finally {
          renderComposerControls();
        }
        return;
      }

      if (
        !isDirectRetry &&
        store.pendingAttachments.some(function (a) {
          return a.status === "uploading";
        })
      ) {
        showToast("Waiting for upload to finish…");
        return;
      }
      const attachments = isDirectRetry
        ? Array.isArray(options.overrideAttachments)
          ? options.overrideAttachments.slice()
          : []
        : store.pendingAttachments
            .filter(function (a) {
              return a.status === "ready" && a.meta;
            })
            .map(function (a) {
              return a.meta;
            });
      const finalText = combined;
      if (!finalText && attachments.length === 0) return;

      const submissionId = options.reuseSubmissionId || generateId("sub");
      const localId = "local_" + submissionId;
      const now = Date.now();

      const submitOp = {
        op: "submit",
        text: finalText,
        submission_id: submissionId,
        client_id: store.clientId,
      };
      if (attachments.length > 0) {
        submitOp.attachments = attachments;
      }

      if (!sendOp(submitOp)) {
        const existingIdx = store.failedSubmissions.findIndex(function (f) {
          return f.submission_id === submissionId;
        });
        const failedRec = {
          submission_id: submissionId,
          text: combined,
          attachments: attachments,
          code: "disconnected",
          status:
            existingIdx >= 0 && store.failedSubmissions[existingIdx].status
              ? store.failedSubmissions[existingIdx].status
              : "failed",
          message: "Not connected to daemon.",
        };
        if (existingIdx >= 0) {
          store.failedSubmissions[existingIdx] = failedRec;
        } else {
          store.failedSubmissions.push(failedRec);
        }
        renderFailedQueueDock();
        renderAssistantStream(true);
        showToast("Not connected to daemon.");
        return false;
      }

      if (store.failedSubmissions.length > 0) {
        store.failedSubmissions = store.failedSubmissions.filter(function (f) {
          return f.submission_id !== submissionId;
        });
      }

      store.pendingSubmissions.set(submissionId, {
        submission_id: submissionId,
        text: finalText,
        attachments: attachments,
        local_id: localId,
        ts_ms: now,
        acked: false,
        entry_seen: false,
        hub_entry_id: null,
      });

      store.entries.push({
        id: localId,
        role: "user",
        text: finalText,
        attachments: attachments.length > 0 ? attachments : undefined,
        ts_ms: now,
        submission_id: submissionId,
        pending: true,
      });

      if (!isDirectRetry) {
        if (els.composerInput) {
          els.composerInput.value = "";
          autoResizeComposer();
        }
        cancelPendingDraftSync();
        store.draft.text = "";
        store.draft.cursor = 0;
        store.draft.server_text = "";
        store.draft.dirty = false;
        store.draft.inflight = null;
        store.draft.conflict = false;
        clearThreadReviewNotes();
        clearPendingAttachments();
      }
      renderFailedQueueDock();
      renderAssistantStream(true);
      renderComposerControls();
      return true;
    }

    function retryFailedSubmission(submissionId) {
      if (!submissionId) return false;
      const rec = store.failedSubmissions.find(function (f) {
        return f.submission_id === submissionId;
      });
      if (!rec) return false;
      return submitComposerMessage({
        reuseSubmissionId: rec.submission_id,
        overrideText: rec.text,
        overrideAttachments: rec.attachments,
      });
    }

    async function markDelegationDone(delegationId, rev, triggerBtn) {
      if (!delegationId) return { ok: false };
      const payload = { id: delegationId, client_id: store.clientId };
      if (rev != null && rev !== "" && !Number.isNaN(Number(rev))) {
        payload.rev = Number(rev);
      } else {
        const cur = mergeWorkSummaryAndDetail(
          findWorkJob(delegationId),
          store.delegationDetails.get(delegationId)
        );
        const curRev = extractDelegationRev(cur);
        if (curRev != null) payload.rev = curRev;
      }
      if (triggerBtn) triggerBtn.disabled = true;
      try {
        const result = await postDelegationMutation("/api/done", payload, delegationId);
        if (result.ok) {
          showToast("Marked done");
          loadDelegationDetail(delegationId, true);
        }
        return result;
      } catch (_) {
        showToast("Disconnected — could not mark done.");
        return { ok: false };
      } finally {
        if (triggerBtn) triggerBtn.disabled = false;
      }
    }

    async function sendApprovalDecision(job, decision) {
      const delegationId = job.id;
      const key = approvalRevisionKey(job);
      if (submitting.has(delegationId) || answered.get(delegationId) === key) return;
      const rev = extractDelegationRev(job);
      const decisionSeq = job.guard?.decision_seq ?? job.decision_seq;
      const inlineNote = getApprovalNoteDraft(store, delegationId, key).text.trim();
      const attachedNotes = store.reviewNotes.filter(function (n) {
        return n.threadId === delegationId;
      });
      const notesBlock = formatReviewNotesBlock(attachedNotes);
      const fullNote = [inlineNote, notesBlock].filter(Boolean).join("\n\n");

      const answer = [decision, fullNote].filter(Boolean).join(": ");
      const payload = {
        id: delegationId,
        answer: answer,
        client_id: store.clientId,
      };
      if (decision) payload.decision = decision;
      if (fullNote) payload.note = fullNote;
      if (rev != null && rev !== "" && !Number.isNaN(Number(rev))) payload.rev = Number(rev);
      if (decisionSeq != null && decisionSeq !== "" && !Number.isNaN(Number(decisionSeq)))
        payload.decision_seq = Number(decisionSeq);

      submitting.add(delegationId);
      refreshDecisions();
      try {
        const result = await postDelegationMutation("/api/approve", payload, delegationId);
        if (!result.ok) return result;

        if (signedOut) return result;
        decisions.delete(delegationId);
        clearApprovalNoteDraft(store, delegationId);
        answered.set(delegationId, key);
        recordGhostResolution({
          delegation_id: delegationId,
          title: job.title,
          answer: decision || inlineNote,
          action: "answered",
        });
        if (attachedNotes.length > 0) {
          store.reviewNotes = store.reviewNotes.filter(function (n) {
            return !attachedNotes.includes(n);
          });
          renderReviewNotesTray();
        }
        if (
          (store.activeThread.type === "delegation" && store.activeThread.id === delegationId) ||
          (store.activeThread.type === "work" && getActiveWorkSelectedId() === delegationId)
        ) {
          loadDelegationDetail(delegationId, true);
        }
        return result;
      } catch (_) {
        showToast("Disconnected — could not submit decision.");
        return { ok: false };
      } finally {
        submitting.delete(delegationId);
        refreshDecisions();
      }
    }

    function selectAssistantThread(opts) {
      const nav = router.navigate("/", { replace: Boolean(opts && opts.replace) });
      if (!nav.changed) {
        reconcileRoute();
        renderAll();
        syncComposerFromStore();
      }
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
    }

    function openDelegationThread(rawId, opts) {
      if (!rawId) return;
      const url = buildDelegationUrl(rawId, null);
      const nav = router.navigate(url, { replace: Boolean(opts && opts.replace) });
      if (!nav.changed) {
        reconcileRoute();
        renderAll();
        const id = store.activeThread.type === "delegation" ? store.activeThread.id : rawId;
        if (id && !store.delegationLoading.has(id)) {
          loadDelegationDetail(id, Boolean(store.delegationDetails.has(id)));
        }
      }
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
    }

    function syncRailInertState() {
      if (!els.app) return;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;
      const isCollapsed = els.app.classList.contains("rail-collapsed");
      const isOpen = !isCollapsed;

      if (els.railToggleBtn) {
        els.railToggleBtn.setAttribute("aria-expanded", isOpen ? "true" : "false");
      }
      if (els.rail) {
        const railInert = isCollapsed;
        els.rail.inert = railInert;
        if (railInert) els.rail.setAttribute("aria-hidden", "true");
        else els.rail.removeAttribute("aria-hidden");
      }
      if (els.mainPane) {
        const mainInert = isMobile && (isOpen || store.sideChatOpen);
        els.mainPane.inert = mainInert;
        if (mainInert) els.mainPane.setAttribute("aria-hidden", "true");
        else els.mainPane.removeAttribute("aria-hidden");
      }
    }

    function toggleRail(forceCollapsed, opts) {
      if (!els.app) return;
      const options = opts || {};
      const wasCollapsed = els.app.classList.contains("rail-collapsed");
      const nextCollapsed = typeof forceCollapsed === "boolean" ? forceCollapsed : !wasCollapsed;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;

      if (!nextCollapsed && isMobile && store.sideChatOpen) {
        setSideChatDrawerOpen(false, { skipFocus: true });
      }
      if (!nextCollapsed && dockOpen && (isMobile || !panesFit())) closeRightDock();
      if (isMobile && wasCollapsed && !nextCollapsed) {
        railTriggerEl =
          doc.activeElement && els.mainPane && els.mainPane.contains(doc.activeElement)
            ? doc.activeElement
            : els.railToggleBtn;
      }

      els.app.classList.toggle("rail-collapsed", nextCollapsed);
      syncRailInertState();
      syncActiveRailWidthCss();
      if (dockOpen) {
        applyDockWidth(
          dockTheater ? getExpandedDockWidthPx(win.innerWidth, getActiveRailWidth()) : dockWidth,
          false
        );
      }

      const isOpenOnMobile = isMobile && !nextCollapsed;
      if (isOpenOnMobile) {
        closeMenus();
        if (
          els.composerInput &&
          doc.activeElement === els.composerInput &&
          typeof els.composerInput.blur === "function"
        ) {
          els.composerInput.blur();
        }
        if (!options.skipFocus && els.rail) {
          const focusTarget =
            els.navAssistant ||
            els.rail.querySelector('button:not([disabled]), [tabindex]:not([tabindex="-1"])');
          if (focusTarget && typeof focusTarget.focus === "function") {
            focusTarget.focus();
          }
        }
      } else if (isMobile && !wasCollapsed && nextCollapsed && !options.skipFocus) {
        const restoreEl =
          railTriggerEl &&
          typeof railTriggerEl.focus === "function" &&
          (!els.rail || !els.rail.contains(railTriggerEl))
            ? railTriggerEl
            : els.railToggleBtn;
        railTriggerEl = null;
        if (restoreEl && typeof restoreEl.focus === "function") {
          restoreEl.focus();
        }
      }
    }

    function getSwitcherItems(query) {
      const parsed = parseWorkDashboardQuery(query);
      const items = [
        {
          kind: "assistant",
          id: "assistant",
          title: "Assistant",
          meta: "Main chat",
          group: "Navigation",
          space: "",
        },
        {
          kind: "work",
          id: "work",
          title: "Work Dashboard",
          meta: "Execution · Spaces",
          group: "Navigation",
          space: "",
        },
      ];

      // Include Artifacts in Cmd+K instant jump
      for (let i = 0; i < (store.artifacts || []).length; i++) {
        const art = store.artifacts[i];
        items.push({
          kind: "artifact",
          id: art.path,
          title: art.title,
          meta: art.name + (art.size ? " · " + formatBytesCompact(art.size) : ""),
          group: "Artifacts",
          space: "",
          searchExtra: art.path + " " + (art.preview || ""),
        });
      }

      // Include Clustered Initiatives in Cmd+K
      const clusteredAll = buildSidebarClusters(store.work.jobs || [], { scopeBySpace: false });
      for (let i = 0; i < clusteredAll.length; i++) {
        const c = clusteredAll[i];
        if (c.kind === "cluster") {
          lastClusterByKey.set(c.key, c);
          items.push({
            kind: "cluster",
            id: c.key,
            title: c.title,
            meta: (c.spaceSlug !== "assistant" ? c.spaceSlug + " · " : "") + c.statusSummary,
            state: c.state,
            space: c.spaceSlug.toLowerCase(),
            group: "Initiatives",
            searchExtra: c.searchText,
          });
        }
      }

      const pushGroup = function (list, groupName) {
        list.forEach(function (j) {
          const slug = resolveJobSpaceSlug(j);
          const human = humanizeDelegationTitle(j, { maxLen: 68 });
          items.push({
            kind: "delegation",
            id: j.id,
            title: human,
            meta: (slug !== "assistant" ? slug + " · " : "") + stateLabel(j.state, j),
            state: jobDisplayState(j),
            space: slug.toLowerCase(),
            group: groupName,
            searchExtra: (j.title || "") + " " + (j.outcome || "") + " " + (j.blocker || ""),
          });
        });
      };
      pushGroup(store.work.needs_you, "Needs you");
      pushGroup(store.work.active, "Active");
      pushGroup(store.work.waiting, "Waiting");
      pushGroup(store.work.recent, "Recent");

      const curTheme =
        (doc.documentElement && doc.documentElement.getAttribute("data-theme")) || "dark";
      const effMode = getEffectiveLayoutMode(store);
      const commands = [
        {
          kind: "command",
          id: "toggle-rail",
          title: "Toggle Work Rail",
          meta: "Sidebar panel",
          kbd: "⌘B",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "mode-codeshape",
          title: "Reading Mode: CodeShape",
          meta: effMode === "codeshape" ? "Active" : "Switch mode",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "mode-calm",
          title: "Reading Mode: Calm",
          meta: effMode === "calm" ? "Active" : "Switch mode",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "mode-plain",
          title: "Reading Mode: Plain",
          meta: effMode === "plain" ? "Active" : "Switch mode",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "toggle-theme",
          title: "Toggle Theme (" + (curTheme === "dark" ? "Light" : "Dark") + ")",
          meta: "Appearance",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "model-picker",
          title: "Switch Model / Effort",
          meta: store.model || "Model picker",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "jump-live",
          title: "Jump to Live / Latest",
          meta: "Scroll to bottom",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "focus-composer",
          title: "Focus Composer",
          meta: "Write message",
          group: "Commands",
          space: "",
        },
        {
          kind: "command",
          id: "toggle-rail-group",
          title: "Toggle Rail Grouping",
          meta: "Spaces / Status",
          group: "Commands",
          space: "",
        },
      ];
      if (store.turn.busy) {
        commands.unshift({
          kind: "command",
          id: "cancel-turn",
          title: "Stop Active Turn",
          meta: "Interrupt stream",
          kbd: "Esc",
          group: "Commands",
          space: "",
        });
      }
      for (let ci = 0; ci < commands.length; ci++) items.push(commands[ci]);

      if (parsed.spaceTokens.length === 0 && parsed.textTerms.length === 0)
        return items.slice(0, 80);
      return items
        .filter(function (it) {
          if (parsed.spaceTokens.length > 0) {
            if (!it.space) return false;
            const hitSpace = parsed.spaceTokens.some(function (st) {
              return it.space === st || it.space.includes(st);
            });
            if (!hitSpace) return false;
          }
          const hay = (it.title + " " + it.meta + " " + (it.searchExtra || "")).toLowerCase();
          for (const term of parsed.textTerms) {
            if (!hay.includes(term)) return false;
          }
          return true;
        })
        .slice(0, 80);
    }

    function renderWorkModal() {
      if (!els.workResults) return;
      const items = getSwitcherItems(els.workSearchInput ? els.workSearchInput.value : "");
      if (workModalSelectedIdx >= items.length)
        workModalSelectedIdx = Math.max(0, items.length - 1);

      let html = "";
      let lastGroup = "";
      items.forEach(function (it, idx) {
        if (it.group !== lastGroup) {
          html += '<div class="work-group-label">' + escapeHtml(it.group) + "</div>";
          lastGroup = it.group;
        }
        const dotHtml =
          it.kind === "assistant"
            ? '<span class="brand-glyph" aria-hidden="true">⋔</span>'
            : it.kind === "work"
              ? '<span class="rail-work-glyph" aria-hidden="true">⊞</span>'
              : it.kind === "command"
                ? '<span class="cmd-glyph" aria-hidden="true">⌘</span>'
                : it.kind === "artifact"
                  ? '<span class="rail-artifact-icon" aria-hidden="true">≡</span>'
                  : '<span class="' + dotClassForState(it.state) + '" aria-hidden="true"></span>';
        const kbdHtml = it.kbd ? '<kbd class="kbd-hint">' + escapeHtml(it.kbd) + "</kbd>" : "";
        html +=
          '<button type="button" class="work-item' +
          (idx === workModalSelectedIdx ? " selected" : "") +
          '" data-action="switcher-pick" data-kind="' +
          it.kind +
          '" data-id="' +
          escapeHtml(it.id) +
          '">' +
          '<span class="work-item-left">' +
          dotHtml +
          '<span class="work-item-title">' +
          escapeHtml(it.title) +
          "</span>" +
          "</span>" +
          '<span class="work-item-meta">' +
          escapeHtml(it.meta) +
          kbdHtml +
          "</span>" +
          "</button>";
      });
      if (!items.length) {
        html = '<div class="work-group-label">No matching threads or commands</div>';
      }
      els.workResults.innerHTML = html;
    }

    function openWorkModal() {
      if (!els.workBackdrop) return;
      workModalSelectedIdx = 0;
      if (els.workSearchInput) els.workSearchInput.value = "";
      els.workBackdrop.classList.add("open");
      els.workBackdrop.setAttribute("aria-hidden", "false");
      renderWorkModal();
      if (els.workSearchInput) els.workSearchInput.focus();
    }

    function closeWorkModal() {
      if (!els.workBackdrop) return;
      els.workBackdrop.classList.remove("open");
      els.workBackdrop.setAttribute("aria-hidden", "true");
    }

    function executePaletteCommand(cmdId) {
      if (cmdId === "toggle-rail") {
        toggleRail();
      } else if (cmdId === "mode-codeshape") {
        applyLayoutOverride("codeshape");
        showToast("Reading mode: CodeShape");
      } else if (cmdId === "mode-calm") {
        applyLayoutOverride("calm");
        showToast("Reading mode: Calm");
      } else if (cmdId === "mode-plain") {
        applyLayoutOverride("plain");
        showToast("Reading mode: Plain");
      } else if (cmdId === "toggle-theme") {
        const cur =
          (doc.documentElement && doc.documentElement.getAttribute("data-theme")) || "dark";
        applyTheme(cur === "dark" ? "light" : "dark");
      } else if (cmdId === "model-picker") {
        if (store.activeThread.type !== "assistant") selectAssistantThread();
        openModelPicker();
      } else if (cmdId === "jump-live") {
        scrollToBottom(true);
      } else if (cmdId === "focus-composer") {
        if (els.composerInput && typeof els.composerInput.focus === "function")
          els.composerInput.focus();
      } else if (cmdId === "toggle-rail-group") {
        toggleRailGroupMode();
      } else if (cmdId === "cancel-turn") {
        if (store.turn.busy) {
          sendOp({ op: "cancel_turn", client_id: store.clientId });
          showToast("Stopping turn…");
        }
      }
    }

    function executeSwitcherPick(kind, id) {
      if (kind === "assistant") selectAssistantThread();
      else if (kind === "work") openWorkDashboard();
      else if (kind === "command") executePaletteCommand(id);
      else openDelegationThread(id);
    }

    let sideMenu = null;

    function sideMenuContains(target) {
      return sideMenu.menu.contains(target) || sideMenu.button.contains(target);
    }

    function closeSideMenu(reason) {
      if (!sideMenu) return;
      const { button, menu } = sideMenu;
      sideMenu = null;
      button.setAttribute("aria-expanded", "false");
      menu.classList.remove("open");
      if (reason === "escape" || reason === "selection") button.focus();
    }

    function bindSideMenu(button, menu) {
      if (!button || !menu) return;
      button.addEventListener("click", function () {
        const wasOpen = sideMenu?.menu === menu;
        closeSideMenu();
        if (wasOpen) return;
        sideMenu = { button, menu, chatId: getActiveSideChat(store)?.id };
        button.setAttribute("aria-expanded", "true");
        menu.classList.add("open");
      });
      menu.addEventListener("click", () => closeSideMenu("selection"));
    }

    function setAppearanceExpanded(expanded) {
      els.appearanceBtn?.setAttribute("aria-expanded", String(expanded));
      els.appearanceOptions?.classList.toggle("hidden", !expanded);
    }

    function refreshMenuShortcuts() {
      if (!els.moreMenu?.classList.contains("open")) return;
      for (const [item, trigger] of [
        [els.quickJumpItem, els.cmdPaletteBtn],
        [els.activityDrawerMenuItem, els.ambientPill],
        [els.sideChatMenuItem, els.sideChatToggleBtn],
        [els.browserMenuItem, els.dockToggleBtn],
        [els.prototypesMenuItem, els.dockToggleBtn],
      ]) {
        item?.classList.toggle("hidden", Boolean(trigger?.getClientRects?.().length));
      }
    }

    function closeMenus() {
      setAppearanceExpanded(false);
      if (els.moreMenu) els.moreMenu.classList.remove("open");
      if (els.moreMenuBtn) els.moreMenuBtn.setAttribute("aria-expanded", "false");
      closeModelPicker();
    }

    function renderAll(opts) {
      renderHeader();
      renderRail();
      renderNeedsYouStrip();
      renderWorkDashboard();
      renderDraftConflictBar();
      renderFailedQueueDock();
      renderLayoutMenu();
      renderComposerMeta();
      renderReviewNotesTray();
      renderConnectionTurnIndicator();
      if (store.activeThread.type === "assistant") {
        renderAssistantStream(false, opts);
      } else if (store.activeThread.type === "delegation") {
        renderDelegationStream();
      } else if (store.activeThread.type === "not_found") {
        renderRouteRecoveryView();
      }
      if (ade) ade.onRender();
      if (els.toast && els.toast.classList.contains("show")) {
        syncToastPosition();
      }
    }

    /* =====================================================================
     * UNIFIED CONTEXTUAL RIGHT-DOCK & COMPOSABLE LENS REGISTRY
     * Collapsed by default (0px). Built-in Files, Diffs, Terminal lenses
     * register through the exact same registerRightDockLens() API that
     * external lenses (Browser, Side Chat, etc.) use.
     * ===================================================================== */
    let railWidth = RAIL_DEFAULT_WIDTH;
    let railResizing = false;

    let dockOpen = false;
    let dockTheater = false;
    let dockWidth = DOCK_DEFAULT_WIDTH;
    let dockHasUserSavedWidth = false;
    let dockPreTheaterWidth = null;
    const dockLenses = [];
    let activeDockLensId = null;
    let mountedDockLensId = null;
    let activeDockLensPayload = null;
    let dockResizing = false;

    const dockFilesState = {
      query: "",
      files: [],
      listStatus: "idle",
      pickerOpen: true,
      currentFile: null,
      loadingFile: false,
      error: null,
      startLine: null,
      endLine: null,
      rawMode: false,
      searchTimer: null,
      fileReqSeq: 0,
      listReqSeq: 0,
    };

    const dockDiffState = {
      data: null,
      loading: false,
      error: null,
      mode: "unified",
      collapsedPaths: new Set(),
      reqSeq: 0,
    };

    const dockTermState = {
      processes: [],
      root: "",
      pid: null,
      loadingProcesses: false,
      running: false,
      entries: [],
      history: [],
      historyIdx: -1,
      procReqSeq: 0,
    };

    const DOCK_ICONS = {
      files:
        '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M3.5 2.5h5.5l3.5 3.5v7.5a1 1 0 0 1-1 1h-8a1 1 0 0 1-1-1v-10a1 1 0 0 1 1-1Z" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/><path d="M9 2.5V6h3.5" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/></svg>',
      diffs:
        '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M5 3.5v9M3 5.5l2-2 2 2M11 12.5v-9M9 10.5l2 2 2-2" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>',
      terminal:
        '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="1.75" y="2.75" width="12.5" height="10.5" rx="2" stroke="currentColor" stroke-width="1.3"/><path d="M4.5 6.2 6.8 8 4.5 9.8M8.2 9.8h3.3" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>',
      default:
        '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="2.2" y="2.2" width="11.6" height="11.6" rx="2.2" stroke="currentColor" stroke-width="1.3"/></svg>',
    };

    function setPaneResizingState(active) {
      const on = Boolean(active);
      if (doc && doc.body && doc.body.classList) {
        doc.body.classList.toggle("is-resizing-pane", on);
      }
    }

    function sideChatWidth() {
      return store.sideChatOpen && win.innerWidth >= MOBILE_BREAKPOINT ? SIDE_CHAT_WIDTH : 0;
    }

    function panesFit() {
      return (
        win.innerWidth >= sideChatWidth() + RAIL_MIN_WIDTH + DOCK_MIN_WIDTH + MIN_CENTER_PANE_WIDTH
      );
    }

    function getActiveRailWidth() {
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      if (vw < MOBILE_BREAKPOINT) return 0;
      if (els.app?.classList.contains("rail-collapsed")) return sideChatWidth();
      return railWidth + sideChatWidth();
    }

    function setCssVarOnApp(name, val) {
      if (els.app && els.app.style && typeof els.app.style.setProperty === "function") {
        els.app.style.setProperty(name, val);
      } else if (els.app && els.app.style) {
        els.app.style[name] = val;
      }
    }

    function syncActiveRailWidthCss() {
      setCssVarOnApp("--rail-active-w", getActiveRailWidth() + "px");
    }

    function applyRailWidth(px, persist) {
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      if (dockOpen && !panesFit() && !els.app?.classList.contains("rail-collapsed")) {
        toggleRail(true, { skipFocus: true });
      }
      railWidth = clampRailWidthPx(px, vw - sideChatWidth(), dockOpen);
      setCssVarOnApp("--rail-w", railWidth + "px");
      if (els.railResizer)
        els.railResizer.setAttribute("aria-valuenow", String(Math.round(railWidth)));
      syncActiveRailWidthCss();
      if (persist && win && win.localStorage) {
        try {
          win.localStorage.setItem(RAIL_WIDTH_KEY, String(railWidth));
        } catch (_) {}
      }
      if (dockOpen) {
        applyDockWidth(
          dockTheater ? getExpandedDockWidthPx(vw, getActiveRailWidth()) : dockWidth,
          false
        );
      }
    }

    function loadSavedRailWidth() {
      if (!win || !win.localStorage) {
        syncActiveRailWidthCss();
        return;
      }
      try {
        const raw = win.localStorage.getItem(RAIL_WIDTH_KEY);
        if (raw) {
          const parsed = parseInt(raw, 10);
          if (Number.isFinite(parsed) && parsed >= RAIL_MIN_WIDTH) {
            applyRailWidth(parsed, false);
            return;
          }
        }
      } catch (_) {}
      applyRailWidth(RAIL_DEFAULT_WIDTH, false);
    }

    function clampDockWidth(px) {
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      return clampDockWidthPx(px, vw, getActiveRailWidth());
    }

    function applyDockWidth(px, persist) {
      dockWidth = clampDockWidth(px);
      setCssVarOnApp("--dock-w", dockWidth + "px");
      if (els.dockResizer)
        els.dockResizer.setAttribute("aria-valuenow", String(Math.round(dockWidth)));
      if (persist && win && win.localStorage) {
        dockHasUserSavedWidth = true;
        try {
          win.localStorage.setItem(DOCK_WIDTH_KEY, String(dockWidth));
        } catch (_) {}
      }
    }

    function resetDockWidthToDefault() {
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      dockTheater = false;
      dockHasUserSavedWidth = false;
      dockPreTheaterWidth = null;
      if (win && win.localStorage) {
        try {
          win.localStorage.removeItem(DOCK_WIDTH_KEY);
        } catch (_) {}
      }
      applyDockWidth(getDefaultDockWidthForLens(activeDockLensId, vw, getActiveRailWidth()), false);
      syncDockDomState();
    }

    function loadSavedDockWidth() {
      if (!win || !win.localStorage) return;
      try {
        const raw = win.localStorage.getItem(DOCK_WIDTH_KEY);
        if (raw) {
          const parsed = parseInt(raw, 10);
          if (Number.isFinite(parsed) && parsed >= DOCK_MIN_WIDTH) {
            dockWidth = clampDockWidth(parsed);
            dockHasUserSavedWidth = true;
          }
        }
      } catch (_) {}
    }

    function findDockLens(id) {
      const key = String(id || "").trim();
      if (!key) return null;
      for (let i = 0; i < dockLenses.length; i++) {
        if (dockLenses[i].id === key) return dockLenses[i];
      }
      return null;
    }

    function resolveLensBadgeText(lens) {
      if (!lens) return "";
      const val = typeof lens.badge === "function" ? lens.badge() : lens.badge;
      if (val == null || val === false || val === "" || val === 0 || val === "0") return "";
      return String(val);
    }

    function renderDockSwitcher() {
      if (!els.dockLensSwitcher) return;
      let html = "";
      for (let i = 0; i < dockLenses.length; i++) {
        const lens = dockLenses[i];
        const isActive = dockOpen && activeDockLensId === lens.id;
        const badgeText = resolveLensBadgeText(lens);
        const iconHtml = lens.icon || DOCK_ICONS[lens.id] || DOCK_ICONS.default;
        const title = lens.shortcut
          ? lens.label +
            " (" +
            (typeof lens.shortcut === "string"
              ? lens.shortcut
              : "Cmd+" +
                (lens.shortcut.shift ? "Shift+" : "") +
                String(lens.shortcut.key || "").toUpperCase()) +
            ")"
          : lens.label;
        html +=
          '<button type="button" class="dock-lens-tab' +
          (isActive ? " active" : "") +
          '"' +
          ' role="tab" aria-selected="' +
          (isActive ? "true" : "false") +
          '"' +
          ' data-dock-lens="' +
          escapeHtml(lens.id) +
          '"' +
          ' title="' +
          escapeHtml(title) +
          '">' +
          '<span class="dock-lens-icon">' +
          iconHtml +
          "</span>" +
          '<span class="dock-lens-label">' +
          escapeHtml(lens.label) +
          "</span>" +
          (badgeText ? '<span class="dock-lens-badge">' + escapeHtml(badgeText) + "</span>" : "") +
          "</button>";
      }
      els.dockLensSwitcher.innerHTML = html;
    }

    function syncDockDomState() {
      if (els.app) {
        els.app.classList.toggle("dock-open", dockOpen);
        els.app.classList.toggle("dock-theater", dockOpen && dockTheater);
        els.app.classList.toggle("dock-resizing", dockResizing);
        els.app.classList.toggle("rail-resizing", railResizing);
      }
      setPaneResizingState(dockResizing || railResizing);
      syncActiveRailWidthCss();
      if (els.rightDock) {
        els.rightDock.setAttribute("aria-hidden", dockOpen ? "false" : "true");
        els.rightDock.inert = !dockOpen;
        if (dockOpen) {
          if (typeof els.rightDock.removeAttribute === "function")
            els.rightDock.removeAttribute("inert");
        } else {
          els.rightDock.setAttribute("inert", "");
        }
      }
      if (els.dockResizer) {
        els.dockResizer.setAttribute("aria-hidden", dockOpen ? "false" : "true");
        els.dockResizer.inert = !dockOpen;
        if (dockOpen) {
          if (typeof els.dockResizer.removeAttribute === "function")
            els.dockResizer.removeAttribute("inert");
        } else {
          els.dockResizer.setAttribute("inert", "");
        }
      }
      if (els.dockBackdrop) {
        els.dockBackdrop.setAttribute("aria-hidden", dockOpen ? "false" : "true");
      }
      if (els.dockToggleBtn) {
        els.dockToggleBtn.setAttribute("aria-expanded", dockOpen ? "true" : "false");
        els.dockToggleBtn.classList.toggle("is-active", dockOpen);
      }
      if (els.dockWideBtn) {
        els.dockWideBtn.setAttribute("aria-pressed", dockTheater ? "true" : "false");
        els.dockWideBtn.classList.toggle("is-active", dockTheater);
        els.dockWideBtn.setAttribute(
          "aria-label",
          dockTheater ? "Restore dock width" : "Expand dock width"
        );
        els.dockWideBtn.setAttribute(
          "title",
          dockTheater ? "Restore comfortable width" : "Expand dock width (comfortable / wide)"
        );
      }
      updateSplitAxisButtonUi();
      if (els.browserExpandBtn) {
        els.browserExpandBtn.setAttribute("aria-pressed", dockTheater ? "true" : "false");
        els.browserExpandBtn.classList.toggle("is-active", dockTheater);
      }
      if (dockOpen) {
        applyDockWidth(dockWidth, false);
      }
      renderDockSwitcher();
    }

    function createDockLensContext(lensId, payload) {
      return {
        lensId: lensId,
        payload: payload || null,
        openFile: openDockFile,
        openLens: openRightDock,
        close: closeRightDock,
        apiFetch: apiFetch,
        store: store,
        showToast: showToast,
        setBadge: function (val) {
          setRightDockLensBadge(lensId, val);
        },
        openDelegation: openDelegationThread,
      };
    }

    function unmountActiveDockLens() {
      if (!mountedDockLensId) return;
      const prev = findDockLens(mountedDockLensId);
      mountedDockLensId = null;
      if (prev && typeof prev.unmount === "function" && els.dockBody) {
        try {
          prev.unmount(els.dockBody);
        } catch (_) {}
      }
      if (els.dockBody) {
        els.dockBody.innerHTML = "";
      }
    }

    function mountActiveDockLens(payload) {
      if (!dockOpen || !activeDockLensId || !els.dockBody) return;
      const lens = findDockLens(activeDockLensId);
      if (!lens) return;
      if (mountedDockLensId && mountedDockLensId !== lens.id) {
        unmountActiveDockLens();
      } else if (mountedDockLensId === lens.id) {
        if (typeof lens.unmount === "function") {
          try {
            lens.unmount(els.dockBody);
          } catch (_) {}
        }
        els.dockBody.innerHTML = "";
      }
      mountedDockLensId = lens.id;
      activeDockLensPayload = payload || null;
      if (typeof lens.mount === "function") {
        lens.mount(els.dockBody, createDockLensContext(lens.id, activeDockLensPayload));
      }
    }

    function registerRightDockLens(spec) {
      if (!spec || typeof spec !== "object") {
        throw new Error("registerRightDockLens requires a lens descriptor object");
      }
      const id = String(spec.id || "").trim();
      const label = String(spec.label || "").trim();
      if (!id) throw new Error("registerRightDockLens requires a non-empty id");
      if (!label) throw new Error("registerRightDockLens requires a non-empty label");
      const entry = {
        id: id,
        label: label,
        icon: typeof spec.icon === "string" ? spec.icon : null,
        shortcut: spec.shortcut || null,
        parsedShortcut: parseDockShortcut(spec.shortcut),
        badge: spec.badge != null ? spec.badge : null,
        mount: typeof spec.mount === "function" ? spec.mount : null,
        unmount: typeof spec.unmount === "function" ? spec.unmount : null,
      };
      const existingIdx = dockLenses.findIndex(function (l) {
        return l.id === id;
      });
      if (existingIdx >= 0) {
        dockLenses[existingIdx] = entry;
      } else {
        dockLenses.push(entry);
      }
      renderDockSwitcher();
      if (dockOpen && activeDockLensId === id) {
        mountActiveDockLens(activeDockLensPayload);
      }
      return entry;
    }

    function unregisterRightDockLens(id) {
      const idx = dockLenses.findIndex(function (l) {
        return l.id === id;
      });
      if (idx < 0) return false;
      if (mountedDockLensId === id) {
        unmountActiveDockLens();
      }
      dockLenses.splice(idx, 1);
      if (activeDockLensId === id) {
        activeDockLensId = dockLenses.length > 0 ? dockLenses[0].id : null;
        if (dockOpen && activeDockLensId) {
          mountActiveDockLens(null);
        } else if (dockOpen) {
          closeRightDock();
        }
      }
      renderDockSwitcher();
      return true;
    }

    function setRightDockLensBadge(id, value) {
      const lens = findDockLens(id);
      if (!lens) return false;
      lens.badge = value;
      renderDockSwitcher();
      return true;
    }

    function getRightDockLenses() {
      return dockLenses.map(function (l) {
        return {
          id: l.id,
          label: l.label,
          shortcut: l.shortcut,
          badge: resolveLensBadgeText(l),
        };
      });
    }

    function openRightDock(lensId, payload) {
      const target =
        (lensId && findDockLens(lensId)) || findDockLens(activeDockLensId) || dockLenses[0];
      if (!target) return false;
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      if (vw < MOBILE_BREAKPOINT) {
        if (store.sideChatOpen) setSideChatDrawerOpen(false, { skipFocus: true });
        toggleRail(true, { skipFocus: true });
      }
      dockOpen = true;
      applyRailWidth(railWidth, false);
      activeDockLensId = target.id;
      if (!dockHasUserSavedWidth && !dockTheater) {
        dockWidth = getDefaultDockWidthForLens(target.id, vw, getActiveRailWidth());
      } else if (dockTheater) {
        dockWidth = getExpandedDockWidthPx(vw, getActiveRailWidth());
      } else {
        dockWidth = clampDockWidth(dockWidth);
      }
      syncDockDomState();
      mountActiveDockLens(payload || null);
      renderRailPrototypes();
      return true;
    }

    function closeRightDock() {
      if (!dockOpen) return false;
      unmountActiveDockLens();
      // ISM-48: restore pre-theater width so closing in theater mode does not strand future opens wide
      if (dockTheater && dockPreTheaterWidth != null) {
        dockWidth = clampDockWidth(dockPreTheaterWidth);
        dockPreTheaterWidth = null;
      }
      dockOpen = false;
      dockTheater = false;
      activeDockLensPayload = null;
      syncDockDomState();
      renderRailPrototypes();
      return true;
    }

    function toggleRightDock(lensId, payload) {
      const desiredId = lensId
        ? String(lensId)
        : activeDockLensId || (dockLenses[0] && dockLenses[0].id);
      if (dockOpen && (!lensId || activeDockLensId === desiredId)) {
        return closeRightDock();
      }
      return openRightDock(desiredId, payload);
    }

    function toggleDockTheater(force) {
      if (!dockOpen) return false;
      const vw = win && win.innerWidth ? win.innerWidth : 1440;
      const next = typeof force === "boolean" ? force : !dockTheater;
      if (next && !dockTheater) {
        dockPreTheaterWidth = dockWidth;
        dockTheater = true;
        applyDockWidth(getExpandedDockWidthPx(vw, getActiveRailWidth()), false);
      } else if (!next && dockTheater) {
        dockTheater = false;
        const restoreTarget =
          dockPreTheaterWidth ||
          getDefaultDockWidthForLens(activeDockLensId, vw, getActiveRailWidth());
        dockPreTheaterWidth = null;
        applyDockWidth(restoreTarget, false);
      } else {
        dockTheater = next;
      }
      syncDockDomState();
      return dockTheater;
    }

    function refreshActiveDockLens() {
      if (!dockOpen || !activeDockLensId) return;
      mountActiveDockLens(Object.assign({}, activeDockLensPayload || {}, { refresh: true }));
    }

    function openDockFile(filePath, opts) {
      const cleanPath = String(filePath || "").trim();
      if (!cleanPath) return false;
      const options = opts || {};
      const startLine =
        options.startLine != null &&
        Number.isFinite(Number(options.startLine)) &&
        Number(options.startLine) > 0
          ? Math.floor(Number(options.startLine))
          : null;
      const endLine =
        options.endLine != null &&
        Number.isFinite(Number(options.endLine)) &&
        Number(options.endLine) > 0
          ? Math.floor(Number(options.endLine))
          : startLine;
      return openRightDock("files", {
        path: cleanPath,
        startLine: startLine,
        endLine: endLine,
      });
    }

    function getRightDockState() {
      return {
        open: dockOpen,
        theater: dockTheater,
        width: dockWidth,
        activeLensId: activeDockLensId,
        mountedLensId: mountedDockLensId,
        lenses: getRightDockLenses(),
        file: dockFilesState.currentFile
          ? {
              path: dockFilesState.currentFile.path,
              relPath: dockFilesState.currentFile.rel_path,
              startLine: dockFilesState.startLine,
              endLine: dockFilesState.endLine,
              rawMode: dockFilesState.rawMode,
            }
          : null,
        diffMode: dockDiffState.mode,
      };
    }

    /* ---------------------------------------------------------------------
     * BUILT-IN LENS 1: FILES / ARTIFACTS
     * --------------------------------------------------------------------- */
    function renderFilesPicker(container) {
      const st = dockFilesState;
      const picker = container.querySelector(".dock-file-picker");
      const toggle = container.querySelector('[data-dock-file-action="toggle-picker"]');
      if (toggle) toggle.classList.toggle("active", st.pickerOpen);
      const hasFile = !!st.currentFile;
      const hidden = (hasFile && !st.pickerOpen) || st.listStatus === "idle";
      picker.classList.toggle("hidden", hidden);
      if (hidden) {
        picker.innerHTML = "";
      } else if (st.listStatus === "loading") {
        picker.innerHTML =
          '<div class="dock-empty" role="status"><div class="dock-empty-sub">Searching workspace files…</div></div>';
      } else if (st.listStatus === "error") {
        picker.innerHTML =
          '<div class="dock-empty"><div class="dock-empty-title" role="alert">Unable to search workspace files.</div>' +
          '<button type="button" class="dock-pill-btn" data-dock-file-action="retry">Retry</button></div>';
      } else if (st.files.length === 0) {
        picker.innerHTML =
          '<div class="dock-empty" role="status"><div class="dock-empty-title">No matching files</div><div class="dock-empty-sub">Type a filename or click any file:// link in chat.</div></div>';
      } else {
        let rows = "";
        for (let i = 0; i < st.files.length; i++) {
          const f = st.files[i];
          const isSel = hasFile && st.currentFile.path === f.path;
          rows +=
            '<button type="button" class="dock-file-item' +
            (isSel ? " is-selected" : "") +
            '" data-dock-open-file="' +
            escapeHtml(f.path) +
            '">' +
            '<span class="dock-file-item-path">' +
            escapeHtml(f.rel_path) +
            "</span>" +
            '<span class="dock-file-item-lang">' +
            escapeHtml(f.language || "text") +
            "</span>" +
            "</button>";
        }
        picker.innerHTML = rows;
      }
    }

    function renderFilesLensInto(container) {
      if (!container) return;
      const st = dockFilesState;
      const hasFile = !!st.currentFile;
      let viewerHtml = "";
      if (st.error) {
        viewerHtml =
          '<div class="dock-error-banner" role="alert">' + escapeHtml(st.error) + "</div>";
      } else if (st.loadingFile) {
        viewerHtml =
          '<div class="dock-empty"><div class="dock-empty-sub">Loading file…</div></div>';
      } else if (hasFile) {
        const f = st.currentFile;
        const rangeLabel =
          st.startLine != null
            ? st.endLine != null && st.endLine !== st.startLine
              ? "L" + st.startLine + "–L" + st.endLine
              : "L" + st.startLine
            : "";
        let contentHtml = "";
        if (f.binary) {
          contentHtml =
            '<div class="dock-empty"><div class="dock-empty-title">Binary file</div><div class="dock-empty-sub">' +
            escapeHtml(formatBytes(f.size_bytes || 0)) +
            "</div></div>";
        } else if (st.rawMode) {
          contentHtml =
            '<pre class="dock-code-raw" id="dockCodeRaw">' + escapeHtml(f.content || "") + "</pre>";
        } else {
          const lines = String(f.content || "").split("\n");
          if (lines.length > 1 && lines[lines.length - 1] === "") lines.pop();
          let linesHtml = '<div class="dock-code-lines" id="dockCodeLines">';
          for (let idx = 0; idx < lines.length; idx++) {
            const ln = idx + 1;
            const hl =
              st.startLine != null &&
              ln >= st.startLine &&
              ln <= (st.endLine != null ? st.endLine : st.startLine);
            linesHtml +=
              '<div class="dock-code-row' +
              (hl ? " is-highlighted" : "") +
              '" data-line-number="' +
              ln +
              '">' +
              '<span class="dock-code-ln">' +
              ln +
              "</span>" +
              '<span class="dock-code-text">' +
              (lines[idx] ? escapeHtml(lines[idx]) : " ") +
              "</span>" +
              "</div>";
          }
          linesHtml += "</div>";
          contentHtml = linesHtml;
        }
        viewerHtml =
          '<div class="dock-file-meta-bar">' +
          '<div class="dock-file-breadcrumb">' +
          '<span class="dock-file-relpath" title="' +
          escapeHtml(f.path || "") +
          '">' +
          escapeHtml(f.rel_path || f.path || "") +
          "</span>" +
          (rangeLabel
            ? '<span class="dock-file-range-pill">' + escapeHtml(rangeLabel) + "</span>"
            : "") +
          (f.truncated ? '<span class="dock-file-range-pill">truncated</span>' : "") +
          "</div>" +
          '<div class="dock-file-actions">' +
          '<button type="button" class="dock-pill-btn" data-dock-file-action="copy">Copy</button>' +
          '<button type="button" class="dock-pill-btn' +
          (st.rawMode ? " active" : "") +
          '" data-dock-file-action="toggle-raw">' +
          (st.rawMode ? "Lines" : "Raw") +
          "</button>" +
          "</div>" +
          "</div>" +
          '<div class="dock-code-scroll" id="dockCodeScroll">' +
          contentHtml +
          "</div>";
      }

      container.innerHTML =
        '<div class="dock-lens-pane" data-lens-pane="files">' +
        '<div class="dock-subbar">' +
        '<input type="text" class="dock-search-input" id="dockFileSearchInput" placeholder="Jump to workspace file…" aria-label="Jump to workspace file" value="' +
        escapeHtml(st.query) +
        '" />' +
        (hasFile
          ? '<button type="button" class="dock-pill-btn" data-dock-file-action="toggle-picker">Files</button>'
          : "") +
        '</div><div class="dock-file-picker' +
        (hasFile ? "" : " is-full") +
        '"></div>' +
        viewerHtml +
        "</div>";
      renderFilesPicker(container);

      if (hasFile && !st.rawMode && st.startLine != null) {
        const targetRow = container.querySelector(
          '[data-line-number="' + String(st.startLine) + '"]'
        );
        if (targetRow && typeof targetRow.scrollIntoView === "function") {
          targetRow.scrollIntoView({ block: "center" });
        } else if (targetRow) {
          const scroller = container.querySelector("#dockCodeScroll");
          if (scroller) scroller.scrollTop = Math.max(0, (st.startLine - 4) * 19);
        }
      }
    }

    function isDockFileItem(file) {
      return (
        file &&
        typeof file.path === "string" &&
        file.path.trim() &&
        typeof file.rel_path === "string" &&
        file.rel_path.trim() &&
        (file.language == null || typeof file.language === "string")
      );
    }

    function searchDockFiles(container, debounce) {
      const st = dockFilesState;
      const seq = ++st.listReqSeq;
      const query = st.query;
      if (st.searchTimer) win.clearTimeout(st.searchTimer);
      st.files = [];
      st.listStatus = "loading";
      renderFilesPicker(container);

      async function load() {
        st.searchTimer = null;
        let files = null;
        try {
          const url = "/api/dock/files?q=" + encodeURIComponent(query) + "&limit=60";
          const resp = await apiFetch(url, { method: "GET" });
          const data = resp.ok && (await resp.json());
          if (
            data &&
            (data.ok === undefined || data.ok === true) &&
            Array.isArray(data.files) &&
            data.files.every(isDockFileItem)
          ) {
            files = data.files;
          }
        } catch (_) {}
        if (seq !== st.listReqSeq) return;
        st.listStatus = files ? "ready" : "error";
        if (files) st.files = files;
        renderFilesPicker(container);
      }
      if (debounce) {
        st.searchTimer = win.setTimeout(load, 120);
      } else {
        load();
      }
    }

    async function fetchDockFileContent(container, filePath, startLine, endLine) {
      const seq = ++dockFilesState.fileReqSeq;
      dockFilesState.loadingFile = true;
      dockFilesState.error = null;
      dockFilesState.startLine = startLine != null ? startLine : null;
      dockFilesState.endLine = endLine != null ? endLine : dockFilesState.startLine;
      dockFilesState.pickerOpen = false;
      if (dockOpen && activeDockLensId === "files") renderFilesLensInto(container);
      try {
        const url = "/api/dock/file?path=" + encodeURIComponent(filePath);
        const resp = await apiFetch(url, { method: "GET" });
        const data = await resp.json().catch(function () {
          return {};
        });
        if (seq !== dockFilesState.fileReqSeq) return;
        dockFilesState.loadingFile = false;
        if (resp.ok && data && data.ok) {
          dockFilesState.currentFile = data;
          dockFilesState.error = null;
        } else {
          // ISM-51: clear currentFile on error to avoid contradictory data + error state
          dockFilesState.currentFile = null;
          dockFilesState.error = (data && data.message) || "Unable to open file.";
        }
      } catch (_) {
        if (seq !== dockFilesState.fileReqSeq) return;
        dockFilesState.loadingFile = false;
        dockFilesState.currentFile = null;
        dockFilesState.error = "Unable to fetch file.";
      }
      if (dockOpen && activeDockLensId === "files") renderFilesLensInto(container);
    }

    function copyDockFileText() {
      const f = dockFilesState.currentFile;
      if (!f || f.binary) return;
      let text = String(f.content || "");
      if (dockFilesState.startLine != null) {
        const lines = text.split("\n");
        const s = Math.max(1, dockFilesState.startLine);
        const e = Math.max(s, dockFilesState.endLine != null ? dockFilesState.endLine : s);
        text = lines.slice(s - 1, e).join("\n");
      }
      if (
        win &&
        win.navigator &&
        win.navigator.clipboard &&
        typeof win.navigator.clipboard.writeText === "function"
      ) {
        win.navigator.clipboard
          .writeText(text)
          .then(function () {
            showToast(
              dockFilesState.startLine != null ? "Copied highlighted lines" : "Copied file"
            );
          })
          .catch(function () {
            showToast("Copy failed");
          });
      } else {
        showToast(dockFilesState.startLine != null ? "Copied highlighted lines" : "Copied file");
      }
    }

    let filesLensHandlers = null;

    function mountFilesLens(container, ctx) {
      const onClick = function (e) {
        const openBtn =
          e.target && e.target.closest ? e.target.closest("[data-dock-open-file]") : null;
        if (openBtn) {
          const p = openBtn.getAttribute("data-dock-open-file");
          if (p) fetchDockFileContent(container, p, null, null);
          return;
        }
        const actBtn =
          e.target && e.target.closest ? e.target.closest("[data-dock-file-action]") : null;
        if (!actBtn) return;
        const act = actBtn.getAttribute("data-dock-file-action");
        if (act === "copy") {
          copyDockFileText();
        } else if (act === "toggle-raw") {
          dockFilesState.rawMode = !dockFilesState.rawMode;
          renderFilesLensInto(container);
        } else if (act === "toggle-picker") {
          dockFilesState.pickerOpen = !dockFilesState.pickerOpen;
          if (
            dockFilesState.pickerOpen &&
            dockFilesState.files.length === 0 &&
            dockFilesState.listStatus !== "loading"
          ) {
            searchDockFiles(container);
          } else {
            renderFilesPicker(container);
          }
        } else if (act === "retry") {
          container.querySelector("#dockFileSearchInput").focus();
          searchDockFiles(container);
        }
      };

      const onInput = function (e) {
        if (!e.target || e.target.id !== "dockFileSearchInput") return;
        dockFilesState.query = e.target.value;
        dockFilesState.pickerOpen = true;
        searchDockFiles(container, true);
      };

      const onKeydown = function (e) {
        if (!e.target || e.target.id !== "dockFileSearchInput") return;
        if (e.key === "Enter" && !e.isComposing) {
          e.preventDefault();
          const first = container.querySelector("[data-dock-open-file]");
          if (first && e.target.value === dockFilesState.query) {
            fetchDockFileContent(container, first.getAttribute("data-dock-open-file"), null, null);
          }
        }
      };

      filesLensHandlers = { onClick: onClick, onInput: onInput, onKeydown: onKeydown };
      container.addEventListener("click", onClick);
      container.addEventListener("input", onInput);
      container.addEventListener("keydown", onKeydown);

      const payload = ctx && ctx.payload;
      if (payload && payload.path) {
        fetchDockFileContent(container, payload.path, payload.startLine, payload.endLine);
      } else if (payload && payload.refresh && dockFilesState.currentFile) {
        fetchDockFileContent(
          container,
          dockFilesState.currentFile.path,
          dockFilesState.startLine,
          dockFilesState.endLine
        );
      } else {
        renderFilesLensInto(container);
        searchDockFiles(container);
      }
    }

    function unmountFilesLens(container) {
      dockFilesState.fileReqSeq += 1;
      dockFilesState.listReqSeq += 1;
      if (dockFilesState.listStatus === "loading") dockFilesState.listStatus = "idle";
      if (dockFilesState.searchTimer) {
        win.clearTimeout(dockFilesState.searchTimer);
        dockFilesState.searchTimer = null;
      }
      if (filesLensHandlers && container && typeof container.removeEventListener === "function") {
        container.removeEventListener("click", filesLensHandlers.onClick);
        container.removeEventListener("input", filesLensHandlers.onInput);
        container.removeEventListener("keydown", filesLensHandlers.onKeydown);
      }
      filesLensHandlers = null;
    }

    /* ---------------------------------------------------------------------
     * BUILT-IN LENS 2: GIT DIFFS
     * --------------------------------------------------------------------- */
    function renderDiffPatchHtml(patch, mode) {
      const rows = parseUnifiedDiffPatch(patch);
      if (rows.length === 0) {
        return '<div class="dock-empty"><div class="dock-empty-sub">No textual diff hunks</div></div>';
      }
      if (mode === "split") {
        const pairs = buildSplitDiffPairs(rows);
        let html = '<table class="dock-diff-split-table"><tbody>';
        for (let i = 0; i < pairs.length; i++) {
          const p = pairs[i];
          if (p.kind === "hunk") {
            html +=
              '<tr class="dock-diff-row-hunk"><td colspan="4">' + escapeHtml(p.text) + "</td></tr>";
            continue;
          }
          const lCls = p.left && p.left.type === "del" ? " dock-diff-row-del" : "";
          const rCls = p.right && p.right.type === "add" ? " dock-diff-row-add" : "";
          html +=
            "<tr>" +
            '<td class="dock-diff-split-ln' +
            lCls +
            '">' +
            (p.left && p.left.oldLine != null ? p.left.oldLine : "") +
            "</td>" +
            '<td class="dock-diff-split-code' +
            lCls +
            '">' +
            (p.left ? escapeHtml(p.left.text) : "") +
            "</td>" +
            '<td class="dock-diff-split-ln' +
            rCls +
            '">' +
            (p.right && p.right.newLine != null ? p.right.newLine : "") +
            "</td>" +
            '<td class="dock-diff-split-code' +
            rCls +
            '">' +
            (p.right ? escapeHtml(p.right.text) : "") +
            "</td>" +
            "</tr>";
        }
        html += "</tbody></table>";
        return html;
      }

      let html = '<table class="dock-diff-table"><tbody>';
      for (let i = 0; i < rows.length; i++) {
        const r = rows[i];
        const rowCls =
          r.type === "add"
            ? "dock-diff-row-add"
            : r.type === "del"
              ? "dock-diff-row-del"
              : r.type === "hunk"
                ? "dock-diff-row-hunk"
                : "";
        html +=
          '<tr class="' +
          rowCls +
          '">' +
          '<td class="dock-diff-ln">' +
          (r.oldLine != null ? r.oldLine : "") +
          "</td>" +
          '<td class="dock-diff-ln">' +
          (r.newLine != null ? r.newLine : "") +
          "</td>" +
          '<td class="dock-diff-sign">' +
          escapeHtml(r.sign) +
          "</td>" +
          '<td class="dock-diff-code">' +
          escapeHtml(r.text) +
          "</td>" +
          "</tr>";
      }
      html += "</tbody></table>";
      return html;
    }

    function renderDiffLensInto(container) {
      if (!container) return;
      const st = dockDiffState;
      const data = st.data;
      const files = data && Array.isArray(data.files) ? data.files : [];
      const branch = data && data.branch ? data.branch : "";
      const complete =
        data &&
        data.is_git_repo === true &&
        data.status_complete === true &&
        Array.isArray(data.files);
      const clean = complete && data.clean === true && files.length === 0;
      const retry =
        '<button type="button" class="dock-pill-btn" data-dock-diff-action="retry">Retry</button>';

      let bodyHtml = "";
      if (st.error) {
        bodyHtml =
          '<div class="dock-error-banner" role="alert">' +
          escapeHtml(st.error) +
          " " +
          retry +
          "</div>";
      } else if (st.loading || !data) {
        bodyHtml =
          '<div class="dock-empty"><div class="dock-empty-sub">Checking git status…</div></div>';
      } else if (data.is_git_repo === false) {
        bodyHtml =
          '<div class="dock-empty"><div class="dock-empty-title">Not a git repository</div><div class="dock-empty-sub">No git working tree detected for this workspace.</div></div>';
      } else if (clean) {
        bodyHtml =
          '<div class="dock-empty">' +
          '<div class="dock-empty-title">Working tree clean</div>' +
          '<div class="dock-empty-sub">' +
          (branch
            ? "On branch " + escapeHtml(branch) + " · no uncommitted changes."
            : "No uncommitted changes.") +
          "</div>" +
          "</div>";
      } else {
        let cards = "";
        for (let i = 0; i < files.length; i++) {
          const f = files[i];
          const collapsed = st.collapsedPaths.has(f.rel_path);
          const statusKey = f.status === "?" ? "Q" : f.status || "M";
          cards +=
            '<article class="dock-diff-card' +
            (collapsed ? " is-collapsed" : "") +
            '" data-diff-file="' +
            escapeHtml(f.rel_path) +
            '">' +
            '<div class="dock-diff-card-head">' +
            '<div class="dock-diff-card-left">' +
            '<button type="button" class="dock-diff-chevron" data-dock-diff-action="toggle-file" data-rel-path="' +
            escapeHtml(f.rel_path) +
            '" aria-expanded="' +
            (collapsed ? "false" : "true") +
            '" aria-label="Toggle file diff">' +
            (collapsed ? "▸" : "▾") +
            "</button>" +
            '<span class="dock-diff-status status-' +
            escapeHtml(statusKey) +
            '">' +
            escapeHtml(f.status || "M") +
            "</span>" +
            '<button type="button" class="dock-diff-path-btn" data-dock-diff-action="open-file" data-file-path="' +
            escapeHtml(f.path || f.rel_path) +
            '" title="Open in Files lens">' +
            escapeHtml(f.rel_path) +
            "</button>" +
            "</div>" +
            '<div class="dock-diff-card-stats">' +
            '<span class="dock-stat-add">+' +
            String(f.additions || 0) +
            "</span>" +
            '<span class="dock-stat-del">-' +
            String(f.deletions || 0) +
            "</span>" +
            "</div>" +
            "</div>" +
            '<div class="dock-diff-card-body">' +
            (f.binary
              ? '<div class="dock-empty"><div class="dock-empty-sub">Binary file changed</div></div>'
              : renderDiffPatchHtml(f.patch, st.mode)) +
            "</div>" +
            "</article>";
        }
        if (!complete || !files.length) {
          const reason =
            data.status_error === "output_limit"
              ? "Git status exceeded the output limit."
              : data.status_error === "timeout"
                ? "Git status timed out."
                : data.status_error === "failed"
                  ? "Git status failed."
                  : "Git could not show all changes.";
          bodyHtml =
            '<div class="dock-error-banner" role="alert">' +
            reason +
            (files.length ? " The file list may be incomplete. " : " ") +
            retry +
            "</div>";
        }
        if (cards) bodyHtml += '<div class="dock-diff-scroll">' + cards + "</div>";
      }

      const showMeta = data && data.is_git_repo && (files.length > 0 || clean);
      container.innerHTML =
        '<div class="dock-lens-pane" data-lens-pane="diffs">' +
        (showMeta
          ? '<div class="dock-subbar">' +
            '<div class="dock-diff-meta">' +
            (branch ? '<span class="dock-branch-pill">' + escapeHtml(branch) + "</span>" : "") +
            (!complete
              ? "<span>Partial</span>"
              : files.length > 0
                ? "<span>" +
                  files.length +
                  (files.length === 1 ? " file" : " files") +
                  "</span>" +
                  '<span class="dock-stat-add">+' +
                  String(data.total_additions || 0) +
                  "</span>" +
                  '<span class="dock-stat-del">-' +
                  String(data.total_deletions || 0) +
                  "</span>"
                : "<span>Clean</span>") +
            "</div>" +
            (files.length > 0
              ? '<div class="dock-diff-mode-group" role="group" aria-label="Diff view mode">' +
                '<button type="button" class="dock-diff-mode-btn' +
                (st.mode === "unified" ? " active" : "") +
                '" data-dock-diff-action="mode" data-mode="unified">Unified</button>' +
                '<button type="button" class="dock-diff-mode-btn' +
                (st.mode === "split" ? " active" : "") +
                '" data-dock-diff-action="mode" data-mode="split">Split</button>' +
                "</div>"
              : "") +
            "</div>"
          : "") +
        bodyHtml +
        "</div>";
    }

    async function fetchDockDiff(container) {
      const seq = ++dockDiffState.reqSeq;
      dockDiffState.loading = true;
      dockDiffState.error = null;
      dockDiffState.data = null;
      setRightDockLensBadge("diffs", null);
      if (dockOpen && activeDockLensId === "diffs") renderDiffLensInto(container);
      try {
        const resp = await apiFetch("/api/dock/diff", { method: "GET" });
        const data = await resp.json().catch(function () {
          return {};
        });
        if (seq !== dockDiffState.reqSeq) return;
        dockDiffState.loading = false;
        if (resp.ok && data && data.ok) {
          dockDiffState.data = data;
          const changedCount =
            data.status_complete === true && Array.isArray(data.files) ? data.files.length : 0;
          setRightDockLensBadge("diffs", changedCount > 0 ? changedCount : null);
        } else {
          dockDiffState.error = (data && data.message) || "Unable to load git diff.";
        }
      } catch (_) {
        if (seq !== dockDiffState.reqSeq) return;
        dockDiffState.loading = false;
        dockDiffState.error = "Unable to load git diff.";
      }
      if (dockOpen && activeDockLensId === "diffs") renderDiffLensInto(container);
    }

    let diffLensHandlers = null;

    function mountDiffLens(container) {
      const onClick = function (e) {
        const actEl =
          e.target && e.target.closest ? e.target.closest("[data-dock-diff-action]") : null;
        if (!actEl) return;
        const act = actEl.getAttribute("data-dock-diff-action");
        if (act === "retry") {
          fetchDockDiff(container);
        } else if (act === "toggle-file") {
          const rel = actEl.getAttribute("data-rel-path");
          if (rel) {
            if (dockDiffState.collapsedPaths.has(rel)) dockDiffState.collapsedPaths.delete(rel);
            else dockDiffState.collapsedPaths.add(rel);
            renderDiffLensInto(container);
          }
        } else if (act === "open-file") {
          const fp = actEl.getAttribute("data-file-path");
          if (fp) openDockFile(fp);
        } else if (act === "mode") {
          const nextMode = actEl.getAttribute("data-mode");
          if (nextMode === "unified" || nextMode === "split") {
            dockDiffState.mode = nextMode;
            renderDiffLensInto(container);
          }
        }
      };
      diffLensHandlers = { onClick: onClick };
      container.addEventListener("click", onClick);
      fetchDockDiff(container);
    }

    function unmountDiffLens(container) {
      dockDiffState.reqSeq += 1;
      if (diffLensHandlers && container && typeof container.removeEventListener === "function") {
        container.removeEventListener("click", diffLensHandlers.onClick);
      }
      diffLensHandlers = null;
    }

    /* ---------------------------------------------------------------------
     * BUILT-IN LENS 3: TERMINAL / PROCESSES
     * --------------------------------------------------------------------- */
    function renderTerminalLensInto(container) {
      if (!container) return;
      const st = dockTermState;
      const activeProcs = st.processes.filter(function (p) {
        return !p.recent && !p.canceled;
      });

      let procHtml = "";
      if (activeProcs.length > 0) {
        let items = "";
        for (let i = 0; i < activeProcs.length; i++) {
          const p = activeProcs[i];
          items +=
            '<button type="button" class="dock-proc-item" data-dock-term-action="open-delegation" data-delegation-id="' +
            escapeHtml(p.id) +
            '">' +
            '<span class="dock-proc-item-main">' +
            '<span class="dock-proc-dot state-' +
            escapeHtml(p.state || "running") +
            '"></span>' +
            '<span class="dock-proc-title">' +
            escapeHtml(p.title || p.id) +
            "</span>" +
            "</span>" +
            '<span class="dock-proc-state">' +
            escapeHtml(p.id) +
            "</span>" +
            "</button>";
        }
        procHtml =
          '<div class="dock-proc-section">' +
          '<div class="dock-proc-head"><span>Active processes (' +
          activeProcs.length +
          ")</span></div>" +
          '<div class="dock-proc-list">' +
          items +
          "</div>" +
          "</div>";
      }

      let logHtml = "";
      if (st.entries.length === 0) {
        logHtml =
          '<div class="dock-empty">' +
          '<div class="dock-empty-title">Workspace terminal</div>' +
          '<div class="dock-empty-sub">Run bounded workspace commands here without cluttering chat.' +
          (st.root ? " CWD: " + escapeHtml(st.root) : "") +
          "</div>" +
          "</div>";
      } else {
        for (let i = 0; i < st.entries.length; i++) {
          const entry = st.entries[i];
          const exitCls = entry.running
            ? ""
            : entry.exit_code === 0
              ? "dock-term-exit-ok"
              : "dock-term-exit-err";
          const exitLabel = entry.running
            ? "running…"
            : entry.timed_out
              ? "timeout"
              : "exit " + String(entry.exit_code);
          logHtml +=
            '<div class="dock-term-entry">' +
            '<div class="dock-term-entry-head">' +
            '<span class="dock-term-cmd"><span class="dock-term-prompt-sigil">$</span>' +
            escapeHtml(entry.command) +
            "</span>" +
            '<span class="dock-term-meta">' +
            (entry.duration_ms != null ? "<span>" + String(entry.duration_ms) + "ms</span>" : "") +
            '<span class="' +
            exitCls +
            '">' +
            escapeHtml(exitLabel) +
            "</span>" +
            "</span>" +
            "</div>" +
            (entry.stdout
              ? '<pre class="dock-term-pre">' + escapeHtml(entry.stdout) + "</pre>"
              : "") +
            (entry.stderr
              ? '<pre class="dock-term-pre is-stderr">' + escapeHtml(entry.stderr) + "</pre>"
              : "") +
            "</div>";
        }
      }

      container.innerHTML =
        '<div class="dock-lens-pane" data-lens-pane="terminal">' +
        '<div class="dock-subbar">' +
        '<span class="dock-file-relpath" title="' +
        escapeHtml(st.root || "") +
        '">' +
        escapeHtml(st.root || "Workspace") +
        "</span>" +
        (st.entries.length > 0
          ? '<button type="button" class="dock-pill-btn" data-dock-term-action="clear">Clear</button>'
          : "") +
        "</div>" +
        procHtml +
        '<div class="dock-term-log" id="dockTermLog">' +
        logHtml +
        "</div>" +
        '<form class="dock-term-form" id="dockTermForm" autocomplete="off">' +
        '<span class="dock-term-prompt-sigil" aria-hidden="true">$</span>' +
        '<input type="text" class="dock-term-input" id="dockTermInput" placeholder="Run command in workspace…" aria-label="Workspace command" ' +
        (st.running ? "disabled" : "") +
        " />" +
        '<button type="submit" class="dock-pill-btn" ' +
        (st.running ? "disabled" : "") +
        ">" +
        (st.running ? "Running" : "Run") +
        "</button>" +
        "</form>" +
        "</div>";

      const logEl = container.querySelector("#dockTermLog");
      if (logEl) logEl.scrollTop = logEl.scrollHeight;
    }

    async function fetchDockProcesses(container) {
      const seq = ++dockTermState.procReqSeq;
      dockTermState.loadingProcesses = true;
      try {
        const resp = await apiFetch("/api/dock/processes", { method: "GET" });
        const data = await resp.json().catch(function () {
          return {};
        });
        if (seq !== dockTermState.procReqSeq) return;
        dockTermState.loadingProcesses = false;
        if (resp.ok && data && data.ok) {
          dockTermState.root = data.root || "";
          dockTermState.pid = data.pid || null;
          dockTermState.processes = Array.isArray(data.processes) ? data.processes : [];
          const activeCount = dockTermState.processes.filter(function (p) {
            return !p.recent && !p.canceled;
          }).length;
          setRightDockLensBadge("terminal", activeCount > 0 ? activeCount : null);
        }
      } catch (_) {
        if (seq !== dockTermState.procReqSeq) return;
        dockTermState.loadingProcesses = false;
      }
      if (dockOpen && activeDockLensId === "terminal") renderTerminalLensInto(container);
    }

    async function runDockCommand(container, rawCommand) {
      const cmd = String(rawCommand || "").trim();
      if (!cmd || dockTermState.running) return;
      dockTermState.running = true;
      dockTermState.history.push(cmd);
      dockTermState.historyIdx = dockTermState.history.length;
      const entry = {
        command: cmd,
        running: true,
        exit_code: null,
        timed_out: false,
        duration_ms: null,
        stdout: "",
        stderr: "",
      };
      dockTermState.entries.push(entry);
      if (dockTermState.entries.length > 30) dockTermState.entries.shift();
      renderTerminalLensInto(container);
      try {
        const resp = await apiFetch("/api/dock/exec", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ command: cmd }),
        });
        const data = await resp.json().catch(function () {
          return {};
        });
        entry.running = false;
        if (resp.ok && data) {
          entry.exit_code = data.exit_code != null ? data.exit_code : 0;
          entry.timed_out = !!data.timed_out;
          entry.duration_ms = data.duration_ms != null ? data.duration_ms : null;
          entry.stdout = data.stdout || "";
          entry.stderr = data.stderr || "";
        } else {
          entry.exit_code = resp.status || 1;
          entry.stderr = (data && data.message) || "Command failed.";
        }
      } catch (_) {
        entry.running = false;
        entry.exit_code = 1;
        entry.stderr = "Network error executing command.";
      }
      dockTermState.running = false;
      if (dockOpen && activeDockLensId === "terminal") {
        renderTerminalLensInto(container);
        const inp = container.querySelector("#dockTermInput");
        if (inp && typeof inp.focus === "function") inp.focus();
      }
    }

    let termLensHandlers = null;

    let dockSplitAxis = "vertical";
    let dockSplitRatio = 46;

    function updateSplitAxisButtonUi() {
      if (!els.dockSplitAxisBtn) return;
      const canHorizontal = (win && win.innerWidth ? win.innerWidth : 1440) >= 768;
      const showBtn = dockOpen && activeDockLensId === "split" && canHorizontal;
      els.dockSplitAxisBtn.classList.toggle("hidden", !showBtn);
      const effectiveAxis = canHorizontal ? dockSplitAxis : "vertical";
      els.dockSplitAxisBtn.classList.toggle("is-active", effectiveAxis === "horizontal");
      els.dockSplitAxisBtn.setAttribute("aria-pressed", String(effectiveAxis === "horizontal"));
      if (els.dockBody && typeof els.dockBody.querySelector === "function") {
        const splitWrap = els.dockBody.querySelector(".dock-split-wrap");
        if (splitWrap) {
          splitWrap.setAttribute("data-split-axis", effectiveAxis);
          const resizer = splitWrap.querySelector(".dock-split-resizer");
          if (resizer) {
            resizer.setAttribute(
              "aria-orientation",
              effectiveAxis === "horizontal" ? "vertical" : "horizontal"
            );
          }
        }
      }
    }

    function setDockSplitAxis(axis) {
      if (axis !== "vertical" && axis !== "horizontal") return;
      dockSplitAxis = axis;
      updateSplitAxisButtonUi();
      if (win && win.SimplexTerminal && typeof win.SimplexTerminal.fit === "function") {
        win.SimplexTerminal.fit();
      }
    }

    function hasGhosttyTerminalController() {
      return Boolean(
        win &&
          win.SimplexTerminal &&
          typeof win.SimplexTerminal.activate === "function" &&
          els.dockTerminalPane
      );
    }

    function mountTerminalLens(container) {
      updateSplitAxisButtonUi();
      if (hasGhosttyTerminalController()) {
        if (container && els.dockTerminalPane.parentNode !== container) {
          container.textContent = "";
          container.appendChild(els.dockTerminalPane);
        }
        win.SimplexTerminal.activate();
        return;
      }

      const onSubmit = function (e) {
        if (!e.target || e.target.id !== "dockTermForm") return;
        e.preventDefault();
        const inp = container.querySelector("#dockTermInput");
        if (!inp) return;
        const cmd = inp.value;
        inp.value = "";
        runDockCommand(container, cmd);
      };

      const onClick = function (e) {
        const actEl =
          e.target && e.target.closest ? e.target.closest("[data-dock-term-action]") : null;
        if (!actEl) return;
        const act = actEl.getAttribute("data-dock-term-action");
        if (act === "clear") {
          dockTermState.entries = [];
          renderTerminalLensInto(container);
        } else if (act === "open-delegation") {
          const id = actEl.getAttribute("data-delegation-id");
          if (id) openDelegationThread(id);
        }
      };

      const onKeydown = function (e) {
        if (!e.target || e.target.id !== "dockTermInput") return;
        if (e.key === "ArrowUp" && dockTermState.history.length > 0) {
          e.preventDefault();
          dockTermState.historyIdx = Math.max(0, dockTermState.historyIdx - 1);
          e.target.value = dockTermState.history[dockTermState.historyIdx] || "";
        } else if (e.key === "ArrowDown" && dockTermState.history.length > 0) {
          e.preventDefault();
          dockTermState.historyIdx = Math.min(
            dockTermState.history.length,
            dockTermState.historyIdx + 1
          );
          e.target.value = dockTermState.history[dockTermState.historyIdx] || "";
        }
      };

      termLensHandlers = { onSubmit: onSubmit, onClick: onClick, onKeydown: onKeydown };
      container.addEventListener("submit", onSubmit);
      container.addEventListener("click", onClick);
      container.addEventListener("keydown", onKeydown);

      renderTerminalLensInto(container);
      fetchDockProcesses(container);
    }

    function unmountTerminalLens(container) {
      dockTermState.procReqSeq += 1;
      if (win && win.SimplexTerminal && typeof win.SimplexTerminal.deactivate === "function") {
        win.SimplexTerminal.deactivate();
      }
      if (els.dockTerminalPane) {
        els.dockTerminalPane.classList.add("hidden");
        els.dockTerminalPane.setAttribute("aria-hidden", "true");
        if (els.dockLensStash && els.dockTerminalPane.parentNode !== els.dockLensStash) {
          els.dockLensStash.appendChild(els.dockTerminalPane);
        }
      }
      if (termLensHandlers && container && typeof container.removeEventListener === "function") {
        container.removeEventListener("submit", termLensHandlers.onSubmit);
        container.removeEventListener("click", termLensHandlers.onClick);
        container.removeEventListener("keydown", termLensHandlers.onKeydown);
      }
      termLensHandlers = null;
    }

    let splitLensActiveDragCleanup = null;
    let splitLensTermSlot = null;

    function clearSplitLensDragListeners() {
      if (typeof splitLensActiveDragCleanup === "function") {
        const cleanup = splitLensActiveDragCleanup;
        splitLensActiveDragCleanup = null;
        cleanup();
      }
    }

    function mountSplitLens(container, ctx) {
      if (!container) return;
      clearSplitLensDragListeners();
      container.textContent = "";
      const wrap = doc.createElement("div");
      wrap.className = "dock-split-wrap";
      const canHorizontal = (win && win.innerWidth ? win.innerWidth : 1440) >= 768;
      const effectiveAxis = canHorizontal ? dockSplitAxis : "vertical";
      wrap.setAttribute("data-split-axis", effectiveAxis);
      if (wrap.style && typeof wrap.style.setProperty === "function") {
        wrap.style.setProperty("--dock-split-ratio", dockSplitRatio + "%");
      }

      const browserSlot = doc.createElement("div");
      browserSlot.className = "dock-split-slot dock-split-browser-slot";

      const resizer = doc.createElement("div");
      resizer.className = "dock-split-resizer";
      resizer.setAttribute("role", "separator");
      resizer.setAttribute("aria-label", "Resize browser and terminal split");
      resizer.setAttribute(
        "aria-orientation",
        effectiveAxis === "horizontal" ? "vertical" : "horizontal"
      );
      resizer.tabIndex = 0;

      const termSlot = doc.createElement("div");
      termSlot.className = "dock-split-slot dock-split-terminal-slot";
      splitLensTermSlot = termSlot;

      wrap.appendChild(browserSlot);
      wrap.appendChild(resizer);
      wrap.appendChild(termSlot);
      container.appendChild(wrap);

      if (typeof resizer.addEventListener === "function") {
        resizer.addEventListener("pointerdown", function (e) {
          if (e && typeof e.preventDefault === "function") e.preventDefault();
          clearSplitLensDragListeners();
          const rect = wrap.getBoundingClientRect();
          const horiz = wrap.getAttribute("data-split-axis") === "horizontal";
          const onMove = function (ev) {
            const ratio = horiz
              ? ((ev.clientX - rect.left) / Math.max(1, rect.width)) * 100
              : ((ev.clientY - rect.top) / Math.max(1, rect.height)) * 100;
            dockSplitRatio = Math.max(22, Math.min(78, Math.round(ratio)));
            if (wrap.style && typeof wrap.style.setProperty === "function") {
              wrap.style.setProperty("--dock-split-ratio", dockSplitRatio + "%");
            }
            if (win && win.SimplexTerminal && typeof win.SimplexTerminal.fit === "function") {
              win.SimplexTerminal.fit();
            }
          };
          const removeDragListeners = function () {
            if (win && typeof win.removeEventListener === "function") {
              win.removeEventListener("pointermove", onMove);
              win.removeEventListener("pointerup", onUp);
              win.removeEventListener("pointercancel", onUp);
            }
          };
          const onUp = function () {
            splitLensActiveDragCleanup = null;
            removeDragListeners();
            if (win && win.SimplexTerminal && typeof win.SimplexTerminal.fit === "function") {
              win.SimplexTerminal.fit();
            }
          };
          splitLensActiveDragCleanup = removeDragListeners;
          if (win && typeof win.addEventListener === "function") {
            win.addEventListener("pointermove", onMove);
            win.addEventListener("pointerup", onUp);
            win.addEventListener("pointercancel", onUp);
          }
        });
      }

      mountBrowserLens(browserSlot, ctx);
      mountTerminalLens(termSlot, ctx);
      updateSplitAxisButtonUi();
    }

    function unmountSplitLens(container) {
      // ISM-48: clean up active window pointer listeners and unmount the exact termSlot target
      clearSplitLensDragListeners();
      unmountBrowserLens();
      const targetTermContainer = splitLensTermSlot || container;
      splitLensTermSlot = null;
      unmountTerminalLens(targetTermContainer);
      updateSplitAxisButtonUi();
    }

    let protoLensHandlers = null;

    function openPrototypeViewer(slug) {
      const clean = String(slug || "").trim();
      if (clean) dockProtoState.activeSlug = clean;
      return openRightDock("prototypes", clean ? { slug: clean } : null);
    }

    function renderPrototypesLensBody(container) {
      if (!container) return;
      const list = Array.isArray(store.prototypes) ? store.prototypes : [];
      if (list.length === 0) {
        container.innerHTML =
          '<div class="dock-proto-root"><div class="dock-proto-empty">' +
          (dockProtoState.loading ? "Loading prototypes…" : "No prototypes found in workspace.") +
          "</div></div>";
        return;
      }
      let active =
        list.find(function (p) {
          return p.slug === dockProtoState.activeSlug;
        }) || list[0];
      if (!active) active = list[0];
      dockProtoState.activeSlug = active.slug;
      const protoUrl = "/prototypes/" + encodeURIComponent(active.slug) + "/";
      const iframeSrc =
        dockProtoState.reloadToken > 0
          ? protoUrl + "?r=" + String(dockProtoState.reloadToken)
          : protoUrl;

      let tabsHtml = "";
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        const isCurrent = item.slug === active.slug;
        const shortTitle = item.title ? String(item.title).split("—")[0].trim() : item.slug;
        tabsHtml +=
          '<button type="button" class="dock-proto-tab' +
          (isCurrent ? " active" : "") +
          '"' +
          ' role="tab" aria-selected="' +
          (isCurrent ? "true" : "false") +
          '"' +
          ' data-proto-select="' +
          escapeHtml(item.slug) +
          '"' +
          ' title="' +
          escapeHtml(item.title || item.slug) +
          '">' +
          escapeHtml(shortTitle) +
          "</button>";
      }

      container.innerHTML =
        '<div class="dock-proto-root">' +
        '<div class="dock-proto-bar">' +
        '<div class="dock-proto-tabs" role="tablist" aria-label="Workspace prototypes">' +
        tabsHtml +
        "</div>" +
        '<div class="dock-proto-actions">' +
        '<button type="button" class="quiet-inline-btn" data-proto-action="reload" title="Reload prototype">Reload</button>' +
        '<a class="quiet-inline-btn" href="' +
        escapeHtml(protoUrl) +
        '" target="_blank" rel="noopener noreferrer" title="Open prototype in new tab">New tab</a>' +
        "</div>" +
        "</div>" +
        '<div class="dock-proto-stage">' +
        '<iframe class="prototype-viewer-iframe" id="prototypeViewerIframe" src="' +
        escapeHtml(iframeSrc) +
        '" title="' +
        escapeHtml(active.title || active.slug) +
        '"></iframe>' +
        "</div>" +
        "</div>";
      renderRailPrototypes();
    }

    function mountPrototypesLens(container, ctx) {
      if (ctx && ctx.payload && ctx.payload.slug) {
        dockProtoState.activeSlug = String(ctx.payload.slug);
      }
      if (ctx && ctx.payload && ctx.payload.refresh) {
        dockProtoState.reloadToken++;
      }
      const onClick = function (e) {
        const tab = e.target && e.target.closest ? e.target.closest("[data-proto-select]") : null;
        if (tab) {
          const slug = tab.getAttribute("data-proto-select");
          if (slug) {
            dockProtoState.activeSlug = slug;
            dockProtoState.reloadToken = 0;
            renderPrototypesLensBody(container);
          }
          return;
        }
        const actBtn =
          e.target && e.target.closest ? e.target.closest("[data-proto-action]") : null;
        if (actBtn && actBtn.getAttribute("data-proto-action") === "reload") {
          dockProtoState.reloadToken++;
          renderPrototypesLensBody(container);
        }
      };
      protoLensHandlers = { onClick: onClick };
      container.addEventListener("click", onClick);
      renderPrototypesLensBody(container);
      if (!store.prototypesLoaded || (ctx && ctx.payload && ctx.payload.refresh)) {
        fetchPrototypes(true);
      }
    }

    function unmountPrototypesLens(container) {
      if (container && protoLensHandlers) {
        container.removeEventListener("click", protoLensHandlers.onClick);
      }
      protoLensHandlers = null;
    }

    /* =====================================================================
     * LIVE INTERACTIVE BROWSER LENS + REAL-BROWSER STREAM MODE SWITCHER
     * ===================================================================== */
    const browserState = {
      open: false,
      streamMode: "canvas", // "canvas" | "selkies" | "neko" | "kasm"
      realStreamUrl: "",
      sessions: [],
      profiles: [],
      activeSession: "",
      activeUrl: "",
      activeTitle: "",
      tabs: [],
      activeTabId: "",
      bookmarks: [],
      history: [],
      pinnedTabs: new Set(),
      bookmarksTab: "bookmarks",
      bookmarksOpen: false,
      streamMenuOpen: false,
      showLauncher: false,
      picking: false,
      humanControl: false,
      zoomPct: 100,
      ws: null,
      wsStatus: "idle", // "idle" | "connecting" | "live" | "reconnecting"
      wsSeq: 0,
      wsGen: 0,
      reconnectAttempt: 0,
      suppressNextMouseUp: false,
      viewportWidth: 1280,
      viewportHeight: 800,
      scale: 2,
      pollTimer: null,
      reconnectTimer: null,
      keepaliveTimer: null,
      viewportSyncTimer: null,
      resizeObserver: null,
      eventsBound: false,
      lastFrameSeq: 0,
      inspectHit: null,
    };

    function loadBrowserPersistence() {
      if (!win || !win.localStorage) return;
      try {
        const bm = JSON.parse(win.localStorage.getItem(BROWSER_BOOKMARKS_STORAGE_KEY) || "[]");
        if (Array.isArray(bm)) browserState.bookmarks = bm.slice(0, 60);
      } catch (_) {}
      try {
        const hist = JSON.parse(win.localStorage.getItem(BROWSER_HISTORY_STORAGE_KEY) || "[]");
        if (Array.isArray(hist)) browserState.history = hist.slice(0, 120);
      } catch (_) {}
      try {
        const pins = JSON.parse(win.localStorage.getItem(BROWSER_PINNED_TABS_STORAGE_KEY) || "[]");
        if (Array.isArray(pins)) browserState.pinnedTabs = new Set(pins);
      } catch (_) {}
    }

    function saveBrowserPersistence() {
      if (!win || !win.localStorage) return;
      try {
        win.localStorage.setItem(
          BROWSER_BOOKMARKS_STORAGE_KEY,
          JSON.stringify(browserState.bookmarks.slice(0, 60))
        );
      } catch (_) {}
      try {
        win.localStorage.setItem(
          BROWSER_HISTORY_STORAGE_KEY,
          JSON.stringify(browserState.history.slice(0, 120))
        );
      } catch (_) {}
      try {
        win.localStorage.setItem(
          BROWSER_PINNED_TABS_STORAGE_KEY,
          JSON.stringify(Array.from(browserState.pinnedTabs))
        );
      } catch (_) {}
    }

    function recordBrowserHistory(url, title) {
      const cleanUrl = String(url || "").trim();
      if (!cleanUrl || cleanUrl === "about:blank") return;
      const cleanTitle = String(
        title || formatOmniboxDisplayParts(cleanUrl).host || cleanUrl
      ).trim();
      browserState.history = browserState.history.filter(function (h) {
        return h && h.url !== cleanUrl;
      });
      browserState.history.unshift({ url: cleanUrl, title: cleanTitle, ts: Date.now() });
      if (browserState.history.length > 120) browserState.history.length = 120;
      saveBrowserPersistence();
    }

    function isUrlBookmarked(url) {
      const target = String(url || "").trim();
      return Boolean(
        target &&
          browserState.bookmarks.some(function (b) {
            return b && b.url === target;
          })
      );
    }

    function renderBrowserBookmarkStar() {
      if (!els.browserBookmarkBtn) return;
      const marked = isUrlBookmarked(browserState.activeUrl);
      els.browserBookmarkBtn.classList.toggle("is-bookmarked", marked);
      els.browserBookmarkBtn.setAttribute("aria-pressed", marked ? "true" : "false");
      els.browserBookmarkBtn.textContent = marked ? "★" : "☆";
    }

    function toggleBookmarkCurrentPage() {
      const url = String(browserState.activeUrl || "").trim();
      if (!url || url === "about:blank") return;
      if (isUrlBookmarked(url)) {
        browserState.bookmarks = browserState.bookmarks.filter(function (b) {
          return b && b.url !== url;
        });
      } else {
        browserState.bookmarks.unshift({
          url: url,
          title: browserState.activeTitle || formatOmniboxDisplayParts(url).host || url,
          ts: Date.now(),
        });
      }
      saveBrowserPersistence();
      renderBrowserBookmarkStar();
      renderBookmarksPopover();
    }

    function renderBookmarksPopover() {
      if (!els.browserBookmarksPopover || !els.browserBmList) return;
      els.browserBookmarksPopover.classList.toggle("hidden", !browserState.bookmarksOpen);
      if (!browserState.bookmarksOpen) return;
      if (els.browserBmTabBookmarks)
        els.browserBmTabBookmarks.classList.toggle(
          "is-active",
          browserState.bookmarksTab === "bookmarks"
        );
      if (els.browserBmTabHistory)
        els.browserBmTabHistory.classList.toggle(
          "is-active",
          browserState.bookmarksTab === "history"
        );
      const rows =
        browserState.bookmarksTab === "history" ? browserState.history : browserState.bookmarks;
      if (!rows.length) {
        els.browserBmList.innerHTML =
          '<div class="browser-bm-empty">' +
          (browserState.bookmarksTab === "history"
            ? "No browsing history yet."
            : "No bookmarks saved yet.") +
          "</div>";
        return;
      }
      els.browserBmList.innerHTML = rows
        .slice(0, 30)
        .map(function (item) {
          const parts = formatOmniboxDisplayParts(item.url);
          return (
            '<button type="button" class="browser-bm-row" data-bm-url="' +
            escapeHtml(item.url) +
            '">' +
            '<span class="browser-bm-title">' +
            escapeHtml(item.title || parts.host || item.url) +
            "</span>" +
            '<span class="browser-bm-host">' +
            escapeHtml(parts.host || item.url) +
            "</span>" +
            "</button>"
          );
        })
        .join("");
    }

    function setBrowserError(msg) {
      if (!els.browserError) return;
      const text = String(msg || "").trim();
      els.browserError.textContent = text;
      els.browserError.classList.toggle("hidden", !text);
    }

    function closeBrowserStream(allowReconnect) {
      browserState.wsGen += 1;
      // ISM-21: reset lastFrameSeq on stream close/reconnect/session switch so lower-seq frames never stall
      browserState.lastFrameSeq = 0;
      if (browserState.reconnectTimer) {
        win.clearTimeout(browserState.reconnectTimer);
        browserState.reconnectTimer = null;
      }
      if (browserState.keepaliveTimer) {
        win.clearInterval(browserState.keepaliveTimer);
        browserState.keepaliveTimer = null;
      }
      const sock = browserState.ws;
      browserState.ws = null;
      if (sock) {
        try {
          sock.onopen = null;
          sock.onmessage = null;
          sock.onerror = null;
          sock.onclose = null;
          sock.close();
        } catch (_) {}
      }
      if (!allowReconnect) {
        browserState.reconnectAttempt = 0;
        browserState.wsStatus = "idle";
      }
    }

    function sendBrowserWs(msg) {
      if (!browserState.ws || browserState.ws.readyState !== 1) return false;
      try {
        browserState.ws.send(JSON.stringify(msg));
        return true;
      } catch (_) {
        return false;
      }
    }

    function paintBrowserFrameToCanvas(b64, seq) {
      if (!b64 || !els.browserViewportCanvas) return;
      const frameSeq = typeof seq === "number" && seq > 0 ? seq : 0;
      if (frameSeq && frameSeq < browserState.lastFrameSeq) return;
      if (frameSeq) browserState.lastFrameSeq = frameSeq;
      const canvas = els.browserViewportCanvas;
      const fallbackImg = els.browserViewportImg;
      const expectedSock = browserState.ws;
      const expectedGen = browserState.wsGen;
      if (
        typeof win.createImageBitmap === "function" &&
        typeof win.atob === "function" &&
        typeof Blob === "function"
      ) {
        try {
          const bin = win.atob(b64);
          const bytes = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
          const blob = new Blob([bytes], { type: "image/jpeg" });
          win
            .createImageBitmap(blob)
            .then(function (bmp) {
              // ISM-21: drop bitmap if socket/session changed or a newer frame superseded this one
              if (
                !canvas ||
                browserState.ws !== expectedSock ||
                browserState.wsGen !== expectedGen ||
                (frameSeq && frameSeq < browserState.lastFrameSeq)
              ) {
                if (bmp && typeof bmp.close === "function") bmp.close();
                return;
              }
              const ctx2d = canvas.getContext && canvas.getContext("2d");
              if (ctx2d) {
                if (canvas.width !== bmp.width || canvas.height !== bmp.height) {
                  canvas.width = bmp.width;
                  canvas.height = bmp.height;
                }
                ctx2d.drawImage(bmp, 0, 0);
                canvas.classList.remove("hidden");
                if (fallbackImg) fallbackImg.classList.add("hidden");
                if (els.browserViewportPlaceholder)
                  els.browserViewportPlaceholder.classList.add("hidden");
              }
              if (bmp && typeof bmp.close === "function") bmp.close();
              sendBrowserWs({ type: "frame_ack", seq: frameSeq });
            })
            .catch(function () {
              // ISM-21: recover and ack on decode error so frame pacing never stalls
              if (browserState.ws !== expectedSock || browserState.wsGen !== expectedGen) return;
              if (fallbackImg) {
                fallbackImg.src = "data:image/jpeg;base64," + b64;
                fallbackImg.classList.remove("hidden");
                if (els.browserViewportPlaceholder)
                  els.browserViewportPlaceholder.classList.add("hidden");
              }
              sendBrowserWs({ type: "frame_ack", seq: frameSeq });
            });
          return;
        } catch (_) {}
      }
      if (fallbackImg) {
        fallbackImg.src = "data:image/jpeg;base64," + b64;
        fallbackImg.classList.remove("hidden");
        if (els.browserViewportPlaceholder) els.browserViewportPlaceholder.classList.add("hidden");
      }
      sendBrowserWs({ type: "frame_ack", seq: frameSeq });
    }

    function syncBrowserViewportNow() {
      if (
        !browserState.open ||
        browserState.streamMode !== "canvas" ||
        !browserState.activeSession ||
        !els.browserViewportStage
      )
        return;
      const rect = els.browserViewportStage.getBoundingClientRect
        ? els.browserViewportStage.getBoundingClientRect()
        : null;
      if (!rect || rect.width < 120 || rect.height < 120) return;
      const w = Math.max(320, Math.min(1920, Math.round(rect.width)));
      const h = Math.max(240, Math.min(1200, Math.round(rect.height)));
      const scale = Math.min(2, Math.max(1, Math.round((win && win.devicePixelRatio) || 2)));
      if (
        Math.abs(w - browserState.viewportWidth) < 8 &&
        Math.abs(h - browserState.viewportHeight) < 8 &&
        scale === browserState.scale
      )
        return;
      browserState.viewportWidth = w;
      browserState.viewportHeight = h;
      browserState.scale = scale;
      apiFetch("/api/browser/sessions/viewport", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          session: browserState.activeSession,
          width: w,
          height: h,
          scale: scale,
        }),
      }).catch(function () {});
    }

    function ensureBrowserViewportObserver() {
      if (
        browserState.resizeObserver ||
        !els.browserViewportStage ||
        typeof win.ResizeObserver !== "function"
      )
        return;
      browserState.resizeObserver = new win.ResizeObserver(function () {
        if (browserState.viewportSyncTimer) win.clearTimeout(browserState.viewportSyncTimer);
        browserState.viewportSyncTimer = win.setTimeout(function () {
          browserState.viewportSyncTimer = null;
          syncBrowserViewportNow();
        }, 180);
      });
      browserState.resizeObserver.observe(els.browserViewportStage);
    }

    function renderBrowserTabs() {
      if (!els.browserTabBar || !els.browserTabsList) return;
      const show =
        browserState.streamMode === "canvas" &&
        Boolean(browserState.activeSession) &&
        browserState.tabs.length > 0;
      els.browserTabBar.classList.toggle("hidden", !show);
      if (!show) return;
      const sorted = browserState.tabs.slice().sort(function (a, b) {
        const ap = browserState.pinnedTabs.has(a.id) ? 0 : 1;
        const bp = browserState.pinnedTabs.has(b.id) ? 0 : 1;
        return ap - bp;
      });
      els.browserTabsList.innerHTML = sorted
        .map(function (t) {
          const active = t.id === browserState.activeTabId || t.active;
          const title = t.title || formatOmniboxDisplayParts(t.url).host || "Tab";
          return (
            '<div class="browser-tab' +
            (active ? " is-active" : "") +
            '" role="tab" aria-selected="' +
            (active ? "true" : "false") +
            '" data-browser-tab-id="' +
            escapeHtml(String(t.id)) +
            '">' +
            '<span class="browser-tab-title">' +
            escapeHtml(title) +
            "</span>" +
            (sorted.length > 1
              ? '<button type="button" class="browser-tab-close" data-browser-tab-close="' +
                escapeHtml(String(t.id)) +
                '" aria-label="Close tab">×</button>'
              : "") +
            "</div>"
          );
        })
        .join("");
    }

    function renderBrowserOwnershipBar() {
      if (!els.browserOwnershipBar) return;
      const show =
        browserState.streamMode === "canvas" &&
        Boolean(browserState.activeSession) &&
        !browserState.showLauncher;
      els.browserOwnershipBar.classList.toggle("hidden", !show);
      if (els.browserPickBtn) {
        els.browserPickBtn.classList.toggle("hidden", !show);
        els.browserPickBtn.classList.toggle("is-active", Boolean(browserState.picking));
        els.browserPickBtn.setAttribute("aria-pressed", browserState.picking ? "true" : "false");
      }
      if (els.browserBookmarksBtn) els.browserBookmarksBtn.classList.toggle("hidden", !show);
      if (els.browserAskChatBtn) els.browserAskChatBtn.classList.toggle("hidden", !show);
      if (els.browserOwnershipPill) {
        els.browserOwnershipPill.classList.toggle("is-human", Boolean(browserState.humanControl));
        els.browserOwnershipPill.classList.toggle("is-agent", !browserState.humanControl);
      }
      if (els.browserOwnershipText) {
        els.browserOwnershipText.textContent = browserState.picking
          ? "Element picker active — click viewport"
          : browserState.humanControl
            ? "You have control"
            : "Agent browsing";
      }
      if (els.browserHandbackBtn) {
        els.browserHandbackBtn.classList.toggle("hidden", !browserState.humanControl);
      }
      if (els.browserZoomPill) {
        els.browserZoomPill.classList.toggle("hidden", browserState.zoomPct === 100);
        els.browserZoomPill.textContent = String(browserState.zoomPct) + "%";
      }
    }

    function renderBrowserStreamModeUi() {
      const mode = browserState.streamMode || "canvas";
      const isReal = mode !== "canvas" && isValidRealBrowserStreamUrl(browserState.realStreamUrl);
      if (els.browserStreamModeBtn) {
        const labelMap = {
          canvas: "Stream ▾",
          selkies: "Selkies ▾",
          neko: "Neko ▾",
          kasm: "Kasm ▾",
        };
        els.browserStreamModeBtn.textContent = labelMap[mode] || "Stream ▾";
        els.browserStreamModeBtn.setAttribute(
          "aria-expanded",
          browserState.streamMenuOpen ? "true" : "false"
        );
      }
      if (els.browserStreamModePopover) {
        els.browserStreamModePopover.classList.toggle("hidden", !browserState.streamMenuOpen);
        const opts = els.browserStreamModePopover.querySelectorAll
          ? els.browserStreamModePopover.querySelectorAll("[data-stream-mode]")
          : [];
        for (let i = 0; i < opts.length; i++) {
          const isCur = opts[i].getAttribute("data-stream-mode") === mode;
          opts[i].classList.toggle("active", isCur);
          opts[i].setAttribute("aria-checked", isCur ? "true" : "false");
        }
      }
      if (els.browserRealStreamWrap) {
        els.browserRealStreamWrap.classList.toggle("hidden", !isReal);
      }
      if (isReal) {
        const modeTitle = mode.charAt(0).toUpperCase() + mode.slice(1);
        if (els.browserRealStreamLabel)
          els.browserRealStreamLabel.textContent = "Real-Browser Stream · " + modeTitle;
        if (els.browserRealStreamNewTab)
          els.browserRealStreamNewTab.setAttribute("href", browserState.realStreamUrl);
        if (els.browserRealStreamHost) {
          const existing = els.browserRealStreamHost.querySelector
            ? els.browserRealStreamHost.querySelector("iframe")
            : null;
          if (!existing || existing.getAttribute("src") !== browserState.realStreamUrl) {
            els.browserRealStreamHost.innerHTML =
              '<iframe class="browser-stream-iframe" src="' +
              escapeHtml(browserState.realStreamUrl) +
              '" title="Real Browser Stream (' +
              escapeHtml(modeTitle) +
              ')" allow="clipboard-read; clipboard-write; fullscreen"></iframe>';
          }
        }
      } else if (els.browserRealStreamHost && els.browserRealStreamHost.innerHTML) {
        els.browserRealStreamHost.innerHTML = "";
      }
    }

    function setBrowserStreamMode(mode, streamUrl) {
      const cleanMode = String(mode || "canvas").trim();
      browserState.streamMenuOpen = false;
      if (cleanMode === "canvas") {
        browserState.streamMode = "canvas";
        browserState.realStreamUrl = "";
        renderBrowserPanel();
        if (browserState.open && browserState.activeSession) {
          connectBrowserStream(browserState.activeSession);
        }
        return true;
      }
      const targetUrl = String(streamUrl || "/__arena/" + cleanMode + "/").trim();
      if (!isValidRealBrowserStreamUrl(targetUrl)) {
        setBrowserError("Blocked non-same-origin stream URL for CSP safety.");
        return false;
      }
      setBrowserError("");
      closeBrowserStream(false);
      browserState.streamMode = cleanMode;
      browserState.realStreamUrl = targetUrl;
      renderBrowserPanel();
      return true;
    }

    function renderBrowserPanel() {
      const isReal =
        browserState.streamMode !== "canvas" &&
        isValidRealBrowserStreamUrl(browserState.realStreamUrl);
      const hasSession = Boolean(browserState.activeSession) && !browserState.showLauncher;
      renderBrowserStreamModeUi();
      if (els.browserStatusBadge) {
        els.browserStatusBadge.textContent = isReal
          ? "Stream · " + browserState.streamMode
          : browserState.wsStatus === "live"
            ? "Live"
            : browserState.wsStatus === "connecting"
              ? "Connecting"
              : hasSession
                ? "Ready"
                : "Idle";
      }
      if (els.browserConnDot) {
        els.browserConnDot.classList.toggle("is-live", isReal || browserState.wsStatus === "live");
      }
      if (els.browserStopBtn)
        els.browserStopBtn.classList.toggle("hidden", isReal || !browserState.activeSession);
      if (els.browserNavBar) els.browserNavBar.classList.toggle("hidden", isReal || !hasSession);
      if (els.browserViewportWrap)
        els.browserViewportWrap.classList.toggle("hidden", isReal || !hasSession);
      if (els.browserEmptyState)
        els.browserEmptyState.classList.toggle("hidden", isReal || hasSession);
      if (els.browserLaunchCancelBtn)
        els.browserLaunchCancelBtn.classList.toggle(
          "hidden",
          !browserState.activeSession || !browserState.showLauncher
        );
      if (els.browserSessionSelect) {
        els.browserSessionSelect.classList.toggle(
          "hidden",
          isReal || browserState.sessions.length < 2
        );
        els.browserSessionSelect.innerHTML = browserState.sessions
          .map(function (s) {
            const name = typeof s === "string" ? s : s.session || s.name || "default";
            return (
              '<option value="' +
              escapeHtml(name) +
              '"' +
              (name === browserState.activeSession ? " selected" : "") +
              ">" +
              escapeHtml(name) +
              "</option>"
            );
          })
          .join("");
      }
      if (els.browserUrlInput && doc.activeElement !== els.browserUrlInput) {
        els.browserUrlInput.value = browserState.activeUrl || "";
      }
      if (els.browserViewportMeta) {
        els.browserViewportMeta.textContent = browserState.activeSession
          ? browserState.viewportWidth +
            "×" +
            browserState.viewportHeight +
            " @" +
            browserState.scale +
            "x"
          : "";
      }
      renderBrowserBookmarkStar();
      renderBrowserTabs();
      renderBrowserOwnershipBar();
      renderBookmarksPopover();
    }

    function handleBrowserStreamMessage(msg) {
      if (!msg || typeof msg !== "object") return;
      if (msg.type === "frame" && typeof msg.data === "string") {
        paintBrowserFrameToCanvas(msg.data, msg.seq || 0);
      } else if (msg.type === "metadata" || msg.type === "state") {
        if (typeof msg.url === "string") {
          browserState.activeUrl = msg.url;
          recordBrowserHistory(msg.url, msg.title);
        }
        if (typeof msg.title === "string") browserState.activeTitle = msg.title;
        if (Array.isArray(msg.tabs)) browserState.tabs = msg.tabs;
        if (msg.activeTabId) browserState.activeTabId = String(msg.activeTabId);
        renderBrowserPanel();
      } else if (msg.type === "error" && msg.message) {
        setBrowserError(msg.message);
      }
    }

    function connectBrowserStream(sessionName) {
      const target = String(sessionName || browserState.activeSession || "").trim();
      if (!target || !browserState.open || browserState.streamMode !== "canvas" || signedOut)
        return;
      const switchingSession = browserState.activeSession && browserState.activeSession !== target;
      closeBrowserStream(!switchingSession);
      if (switchingSession) {
        browserState.reconnectAttempt = 0;
      }
      if (typeof win.WebSocket !== "function") return;
      const connGen = ++browserState.wsGen;
      browserState.lastFrameSeq = 0;
      browserState.activeSession = target;
      browserState.wsStatus = "connecting";
      renderBrowserPanel();
      try {
        const sock = new win.WebSocket(browserWsUrlForSession(win, target));
        browserState.ws = sock;
        sock.onopen = function () {
          if (browserState.ws !== sock || browserState.wsGen !== connGen) return;
          browserState.reconnectAttempt = 0;
          browserState.lastFrameSeq = 0;
          browserState.wsStatus = "live";
          setBrowserError("");
          renderBrowserPanel();
          syncBrowserViewportNow();
        };
        sock.onmessage = function (ev) {
          if (browserState.ws !== sock || browserState.wsGen !== connGen) return;
          try {
            handleBrowserStreamMessage(JSON.parse(ev.data));
          } catch (_) {}
        };
        sock.onerror = function () {
          if (browserState.ws !== sock || browserState.wsGen !== connGen) return;
          browserState.wsStatus = "reconnecting";
          renderBrowserPanel();
        };
        sock.onclose = function (ev) {
          if (browserState.ws !== sock || browserState.wsGen !== connGen) return;
          browserState.ws = null;
          browserState.lastFrameSeq = 0;
          const code = ev && typeof ev.code === "number" ? ev.code : 0;
          const shouldReconnect =
            browserState.open &&
            browserState.streamMode === "canvas" &&
            browserState.activeSession === target &&
            !signedOut &&
            code !== 1000 &&
            code !== 401 &&
            code !== 404 &&
            code !== 4401 &&
            code !== 4404;
          if (shouldReconnect) {
            browserState.wsStatus = "reconnecting";
            const delay = Math.min(8000, 600 * Math.pow(1.6, browserState.reconnectAttempt++));
            if (browserState.reconnectTimer) win.clearTimeout(browserState.reconnectTimer);
            browserState.reconnectTimer = win.setTimeout(function () {
              browserState.reconnectTimer = null;
              if (
                browserState.wsGen === connGen &&
                browserState.open &&
                browserState.streamMode === "canvas" &&
                browserState.activeSession === target &&
                !signedOut
              ) {
                connectBrowserStream(target);
              }
            }, delay);
          } else {
            browserState.wsStatus = "idle";
          }
          renderBrowserPanel();
        };
      } catch (err) {
        setBrowserError(err && err.message ? err.message : "Failed to connect live browser stream");
      }
    }

    async function refreshBrowserSessions(opts) {
      const o = opts || {};
      try {
        const resp = await apiFetch("/api/browser/sessions", { method: "GET" });
        if (!resp || !resp.ok) {
          renderBrowserPanel();
          return;
        }
        const data = await resp.json();
        const sessions = Array.isArray(data && data.sessions) ? data.sessions : [];
        browserState.sessions = sessions;
        if (Array.isArray(data && data.profiles)) browserState.profiles = data.profiles;
        if (
          o.preferSession &&
          sessions.some(function (s) {
            return (s.session || s.name || s) === o.preferSession;
          })
        ) {
          browserState.activeSession = o.preferSession;
        } else if (!browserState.activeSession && sessions.length > 0) {
          const first = sessions[0];
          browserState.activeSession =
            typeof first === "string" ? first : first.session || first.name || "default";
          if (first && typeof first === "object") {
            if (first.url) browserState.activeUrl = first.url;
            if (first.title) browserState.activeTitle = first.title;
          }
        }
        renderBrowserPanel();
        if (
          browserState.open &&
          browserState.streamMode === "canvas" &&
          browserState.activeSession &&
          !browserState.ws
        ) {
          connectBrowserStream(browserState.activeSession);
        }
      } catch (_) {
        renderBrowserPanel();
      }
    }

    async function launchBrowserSession(url, profile, session) {
      setBrowserError("");
      try {
        const resp = await apiFetch("/api/browser/sessions/launch", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            url: String(url || "").trim() || "https://example.com",
            profile: String(profile || "").trim(),
            session: String(session || "").trim() || "default",
          }),
        });
        const data = resp
          ? await resp.json().catch(function () {
              return {};
            })
          : {};
        if (!resp || !resp.ok) {
          setBrowserError((data && data.error) || "Could not launch browser session.");
          return;
        }
        browserState.activeSession =
          (data && data.session) || String(session || "").trim() || "default";
        browserState.activeUrl = (data && data.url) || String(url || "").trim();
        browserState.showLauncher = false;
        await refreshBrowserSessions({ preferSession: browserState.activeSession });
        connectBrowserStream(browserState.activeSession);
      } catch (err) {
        setBrowserError(err && err.message ? err.message : "Failed to launch browser session.");
      }
    }

    async function navigateBrowser(actionOrUrl) {
      if (!browserState.activeSession) return;
      const body = { session: browserState.activeSession };
      if (actionOrUrl === "back" || actionOrUrl === "forward" || actionOrUrl === "reload") {
        body.action = actionOrUrl;
      } else {
        let u = String(actionOrUrl || "").trim();
        if (!u) return;
        if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(u)) {
          u =
            /\s/.test(u) || !u.includes(".")
              ? "https://duckduckgo.com/?q=" + encodeURIComponent(u)
              : "https://" + u;
        }
        body.url = u;
        browserState.activeUrl = u;
      }
      browserState.humanControl = true;
      renderBrowserPanel();
      try {
        const resp = await apiFetch("/api/browser/sessions/navigate", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        });
        if (resp && !resp.ok) {
          const data = await resp.json().catch(function () {
            return {};
          });
          setBrowserError((data && data.error) || "Navigation failed.");
        }
      } catch (_) {}
    }

    function viewportPointFromEvent(clientX, clientY) {
      if (
        !els.browserViewportStage ||
        typeof els.browserViewportStage.getBoundingClientRect !== "function"
      ) {
        return { x: 0, y: 0 };
      }
      const rect = els.browserViewportStage.getBoundingClientRect();
      if (!rect.width || !rect.height) return { x: 0, y: 0 };
      return {
        x: Math.max(
          0,
          Math.min(
            browserState.viewportWidth,
            ((clientX - rect.left) / rect.width) * browserState.viewportWidth
          )
        ),
        y: Math.max(
          0,
          Math.min(
            browserState.viewportHeight,
            ((clientY - rect.top) / rect.height) * browserState.viewportHeight
          )
        ),
      };
    }

    function bindBrowserPanelEvents() {
      if (browserState.eventsBound) return;
      browserState.eventsBound = true;
      loadBrowserPersistence();

      if (els.browserMenuItem) {
        els.browserMenuItem.addEventListener("click", function () {
          closeMenus();
          openRightDock("browser");
        });
      }
      if (els.browserCloseBtn) {
        els.browserCloseBtn.addEventListener("click", function () {
          closeRightDock();
        });
      }
      if (els.browserExpandBtn) {
        els.browserExpandBtn.addEventListener("click", function () {
          toggleDockTheater();
        });
      }
      if (els.browserStreamModeBtn) {
        els.browserStreamModeBtn.addEventListener("click", function (e) {
          e.stopPropagation();
          browserState.streamMenuOpen = !browserState.streamMenuOpen;
          renderBrowserStreamModeUi();
        });
      }
      if (els.browserStreamModePopover) {
        els.browserStreamModePopover.addEventListener("click", function (e) {
          const btn = e.target && e.target.closest ? e.target.closest("[data-stream-mode]") : null;
          if (!btn) return;
          setBrowserStreamMode(
            btn.getAttribute("data-stream-mode"),
            btn.getAttribute("data-stream-url")
          );
        });
      }
      if (els.browserRealStreamBackBtn) {
        els.browserRealStreamBackBtn.addEventListener("click", function () {
          setBrowserStreamMode("canvas");
        });
      }
      if (els.browserNewBtn) {
        els.browserNewBtn.addEventListener("click", function () {
          browserState.streamMode = "canvas";
          browserState.realStreamUrl = "";
          browserState.showLauncher = true;
          renderBrowserPanel();
        });
      }
      if (els.browserLaunchCancelBtn) {
        els.browserLaunchCancelBtn.addEventListener("click", function () {
          browserState.showLauncher = false;
          renderBrowserPanel();
        });
      }
      if (els.browserRefreshBtn) {
        els.browserRefreshBtn.addEventListener("click", function () {
          refreshBrowserSessions();
        });
      }
      if (els.browserStopBtn) {
        els.browserStopBtn.addEventListener("click", async function () {
          if (!browserState.activeSession) return;
          const target = browserState.activeSession;
          closeBrowserStream(false);
          try {
            await apiFetch("/api/browser/sessions/stop", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ session: target }),
            });
          } catch (_) {}
          browserState.activeSession = "";
          browserState.activeUrl = "";
          browserState.tabs = [];
          await refreshBrowserSessions();
        });
      }
      if (els.browserLaunchForm) {
        els.browserLaunchForm.addEventListener("submit", function (e) {
          e.preventDefault();
          launchBrowserSession(
            els.browserLaunchUrlInput ? els.browserLaunchUrlInput.value : "",
            els.browserLaunchProfileInput ? els.browserLaunchProfileInput.value : "",
            els.browserLaunchSessionInput ? els.browserLaunchSessionInput.value : ""
          );
        });
      }
      if (els.browserUrlForm) {
        els.browserUrlForm.addEventListener("submit", function (e) {
          e.preventDefault();
          if (els.browserUrlInput) navigateBrowser(els.browserUrlInput.value);
        });
      }
      if (els.browserBackBtn)
        els.browserBackBtn.addEventListener("click", function () {
          navigateBrowser("back");
        });
      if (els.browserForwardBtn)
        els.browserForwardBtn.addEventListener("click", function () {
          navigateBrowser("forward");
        });
      if (els.browserReloadBtn)
        els.browserReloadBtn.addEventListener("click", function () {
          navigateBrowser("reload");
        });
      if (els.browserBookmarkBtn)
        els.browserBookmarkBtn.addEventListener("click", toggleBookmarkCurrentPage);
      if (els.browserBookmarksBtn) {
        els.browserBookmarksBtn.addEventListener("click", function () {
          browserState.bookmarksOpen = !browserState.bookmarksOpen;
          renderBookmarksPopover();
        });
      }
      if (els.browserBmTabBookmarks) {
        els.browserBmTabBookmarks.addEventListener("click", function () {
          browserState.bookmarksTab = "bookmarks";
          renderBookmarksPopover();
        });
      }
      if (els.browserBmTabHistory) {
        els.browserBmTabHistory.addEventListener("click", function () {
          browserState.bookmarksTab = "history";
          renderBookmarksPopover();
        });
      }
      if (els.browserBmList) {
        els.browserBmList.addEventListener("click", function (e) {
          const btn = e.target && e.target.closest ? e.target.closest("[data-bm-url]") : null;
          if (!btn) return;
          browserState.bookmarksOpen = false;
          renderBookmarksPopover();
          navigateBrowser(btn.getAttribute("data-bm-url"));
        });
      }
      if (els.browserPickBtn) {
        els.browserPickBtn.addEventListener("click", function () {
          browserState.picking = !browserState.picking;
          renderBrowserOwnershipBar();
        });
      }
      if (els.browserHandbackBtn) {
        els.browserHandbackBtn.addEventListener("click", function () {
          browserState.humanControl = false;
          renderBrowserOwnershipBar();
          showToast("Handed browser control back to agent");
        });
      }
      if (els.browserAskChatBtn) {
        els.browserAskChatBtn.addEventListener("click", function () {
          if (els.composerInput) {
            const ctxPrefix = browserState.activeUrl
              ? "Regarding " + browserState.activeUrl + ": "
              : "";
            els.composerInput.value = ctxPrefix + (els.composerInput.value || "");
            els.composerInput.focus();
            autoResizeComposer();
          }
        });
      }
      if (els.browserTabAddBtn) {
        els.browserTabAddBtn.addEventListener("click", function () {
          if (!browserState.activeSession) return;
          apiFetch("/api/browser/sessions/tab", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ session: browserState.activeSession, action: "new" }),
          }).catch(function () {});
        });
      }
      if (els.browserTabsList) {
        els.browserTabsList.addEventListener("click", function (e) {
          if (!browserState.activeSession) return;
          const closeBtn =
            e.target && e.target.closest ? e.target.closest("[data-browser-tab-close]") : null;
          if (closeBtn) {
            apiFetch("/api/browser/sessions/tab", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({
                session: browserState.activeSession,
                action: "close",
                tabId: closeBtn.getAttribute("data-browser-tab-close"),
              }),
            }).catch(function () {});
            return;
          }
          const tabEl =
            e.target && e.target.closest ? e.target.closest("[data-browser-tab-id]") : null;
          if (tabEl) {
            apiFetch("/api/browser/sessions/tab", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({
                session: browserState.activeSession,
                action: "activate",
                tabId: tabEl.getAttribute("data-browser-tab-id"),
              }),
            }).catch(function () {});
          }
        });
      }
      if (els.browserSessionSelect) {
        els.browserSessionSelect.addEventListener("change", function () {
          const next = els.browserSessionSelect.value;
          if (next) {
            browserState.activeSession = next;
            connectBrowserStream(next);
          }
        });
      }
      if (els.browserViewportStage) {
        els.browserViewportStage.addEventListener("mousedown", async function (e) {
          const pt = viewportPointFromEvent(e.clientX, e.clientY);
          if (browserState.picking && browserState.activeSession) {
            e.preventDefault();
            // ISM-21: suppress paired mouseup so mouseReleased never leaks to remote page after pick
            browserState.suppressNextMouseUp = true;
            browserState.picking = false;
            renderBrowserOwnershipBar();
            try {
              const resp = await apiFetch("/api/browser/sessions/inspect", {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({
                  session: browserState.activeSession,
                  x: Math.round(pt.x),
                  y: Math.round(pt.y),
                }),
              });
              if (resp && resp.ok) {
                const hit = await resp.json().catch(function () {
                  return null;
                });
                if (hit && els.composerInput) {
                  const tag = hit.selector || hit.tag || "element";
                  els.composerInput.value =
                    (els.composerInput.value ? els.composerInput.value + "\n" : "") +
                    "Picked browser element (" +
                    tag +
                    (browserState.activeUrl ? " on " + browserState.activeUrl : "") +
                    "): ";
                  els.composerInput.focus();
                  autoResizeComposer();
                  showToast("Attached picked element to composer");
                }
              }
            } catch (_) {}
            return;
          }
          browserState.humanControl = true;
          renderBrowserOwnershipBar();
          if (typeof els.browserViewportStage.focus === "function")
            els.browserViewportStage.focus();
          sendBrowserWs(
            buildBrowserMouseMessage("mousePressed", pt, e, { clickCount: e.detail || 1 })
          );
        });
        els.browserViewportStage.addEventListener("mouseup", function (e) {
          if (browserState.suppressNextMouseUp) {
            browserState.suppressNextMouseUp = false;
            return;
          }
          if (browserState.picking) return;
          sendBrowserWs(
            buildBrowserMouseMessage(
              "mouseReleased",
              viewportPointFromEvent(e.clientX, e.clientY),
              e,
              { clickCount: e.detail || 1 }
            )
          );
        });
        els.browserViewportStage.addEventListener(
          "wheel",
          function (e) {
            e.preventDefault();
            sendBrowserWs(
              buildBrowserMouseMessage(
                "mouseWheel",
                viewportPointFromEvent(e.clientX, e.clientY),
                e,
                { deltaX: e.deltaX, deltaY: e.deltaY }
              )
            );
          },
          { passive: false }
        );
        els.browserViewportStage.addEventListener("keydown", function (e) {
          e.preventDefault();
          browserState.humanControl = true;
          sendBrowserWs(buildBrowserKeyboardMessage(e, "keyDown"));
        });
        els.browserViewportStage.addEventListener("keyup", function (e) {
          e.preventDefault();
          sendBrowserWs(buildBrowserKeyboardMessage(e, "keyUp"));
        });
      }
    }

    function mountBrowserLens(container, ctx) {
      browserState.open = true;
      bindBrowserPanelEvents();
      if (els.browserPanel) {
        if (container && els.browserPanel.parentNode !== container) {
          container.textContent = "";
          container.appendChild(els.browserPanel);
        }
        els.browserPanel.classList.remove("hidden");
        els.browserPanel.setAttribute("aria-hidden", "false");
      }
      const payload = ctx && ctx.payload && typeof ctx.payload === "object" ? ctx.payload : {};
      if (payload.streamMode) {
        setBrowserStreamMode(payload.streamMode, payload.streamUrl);
      } else {
        if (payload.session) browserState.activeSession = String(payload.session);
        if (payload.url) browserState.activeUrl = String(payload.url);
        renderBrowserPanel();
        ensureBrowserViewportObserver();
        refreshBrowserSessions({ preferSession: browserState.activeSession });
      }
    }

    function unmountBrowserLens() {
      browserState.open = false;
      browserState.picking = false;
      browserState.suppressNextMouseUp = false;
      browserState.streamMenuOpen = false;
      browserState.bookmarksOpen = false;
      if (browserState.viewportSyncTimer) {
        win.clearTimeout(browserState.viewportSyncTimer);
        browserState.viewportSyncTimer = null;
      }
      if (browserState.resizeObserver) {
        try {
          browserState.resizeObserver.disconnect();
        } catch (_) {}
        browserState.resizeObserver = null;
      }
      closeBrowserStream(false);
      if (els.browserRealStreamHost) els.browserRealStreamHost.innerHTML = "";
      if (els.browserPanel) {
        els.browserPanel.classList.add("hidden");
        els.browserPanel.setAttribute("aria-hidden", "true");
        if (els.dockLensStash && els.browserPanel.parentNode !== els.dockLensStash) {
          els.dockLensStash.appendChild(els.browserPanel);
        }
      }
    }

    function initDefaultDockLenses() {
      loadSavedRailWidth();
      loadSavedDockWidth();
      registerRightDockLens({
        id: "files",
        label: "Files",
        icon: DOCK_ICONS.files,
        shortcut: "Cmd+Shift+O",
        mount: mountFilesLens,
        unmount: unmountFilesLens,
      });
      registerRightDockLens({
        id: "diffs",
        label: "Diffs",
        icon: DOCK_ICONS.diffs,
        shortcut: "Cmd+Shift+D",
        mount: mountDiffLens,
        unmount: unmountDiffLens,
      });
      registerRightDockLens({
        id: "terminal",
        label: "Terminal",
        icon: DOCK_ICONS.terminal,
        shortcut: "Cmd+Shift+J",
        mount: mountTerminalLens,
        unmount: unmountTerminalLens,
      });
      registerRightDockLens({
        id: "browser",
        label: "Browser",
        icon: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="1.75" y="2.5" width="12.5" height="11" rx="2" stroke="currentColor" stroke-width="1.3"/><path d="M1.75 5.5h12.5" stroke="currentColor" stroke-width="1.2"/></svg>',
        shortcut: "Cmd+Shift+B",
        mount: mountBrowserLens,
        unmount: unmountBrowserLens,
      });
      registerRightDockLens({
        id: "split",
        label: "Split",
        icon: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><rect x="1.75" y="2.5" width="12.5" height="11" rx="2" stroke="currentColor" stroke-width="1.3"/><path d="M8 2.5v11" stroke="currentColor" stroke-width="1.2"/></svg>',
        shortcut: "Cmd+Shift+\\",
        mount: mountSplitLens,
        unmount: unmountSplitLens,
      });
      registerRightDockLens({
        id: "prototypes",
        label: "Prototypes",
        icon: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true"><path d="M8 2.2 13.4 5.2v5.6L8 13.8 2.6 10.8V5.2L8 2.2Z" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/><path d="M8 7.8v6M8 7.8 13.4 5.2M8 7.8 2.6 5.2" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round"/></svg>',
        shortcut: "Cmd+Shift+P",
        mount: mountPrototypesLens,
        unmount: unmountPrototypesLens,
      });
      syncDockDomState();
      if (win && typeof win === "object") {
        win.SimplexDockBridge = {
          open: function (lensId, payload) {
            return openRightDock(lensId || "terminal", payload || null);
          },
          close: function () {
            return closeRightDock();
          },
          setSplitAxis: setDockSplitAxis,
          openUrlInBrowser: function (url) {
            if (dockOpen && activeDockLensId === "split") {
              browserState.activeUrl = String(url || "");
              activeDockLensPayload = { url: browserState.activeUrl };
              renderBrowserPanel();
              if (browserState.streamMode === "canvas" && browserState.activeSession) {
                apiFetch("/api/browser/sessions/navigate", {
                  method: "POST",
                  headers: { "Content-Type": "application/json" },
                  body: JSON.stringify({
                    session: browserState.activeSession,
                    url: browserState.activeUrl,
                  }),
                }).catch(function () {});
              }
              return true;
            }
            return openRightDock("browser", { url: url });
          },
          openFileAtLine: function (filePath, line) {
            return openDockFile(filePath, { startLine: line || null });
          },
          showToast: showToast,
          onTerminalReady: function () {
            if (dockOpen && (activeDockLensId === "terminal" || activeDockLensId === "split")) {
              mountActiveDockLens(activeDockLensPayload || {});
            }
          },
          getState: function () {
            const base = getRightDockState();
            base.splitAxis = dockSplitAxis;
            return base;
          },
        };
        win.registerRightDockLens = registerRightDockLens;
        win.SimplexRightDock = {
          registerLens: registerRightDockLens,
          unregisterLens: unregisterRightDockLens,
          getLenses: getRightDockLenses,
          open: openRightDock,
          close: closeRightDock,
          toggle: toggleRightDock,
          openFile: openDockFile,
          setBadge: setRightDockLensBadge,
          getState: getRightDockState,
        };
      }
    }

    function tryInterceptFileLinkClick(e) {
      const target = e && e.target;
      if (!target || typeof target.closest !== "function") return false;
      const link = target.closest("a");
      if (!link) return false;
      const isDockLink = link.classList && link.classList.contains("dock-file-link");
      const rawHref = link.getAttribute("href") || "";
      if (!isDockLink && !/^file:\/\//i.test(rawHref)) return false;
      let path = link.getAttribute("data-dock-file-path");
      let startLine = link.getAttribute("data-dock-file-start");
      let endLine = link.getAttribute("data-dock-file-end");
      if (!path) {
        const parsed = parseFileLinkUrl(rawHref);
        if (!parsed) return false;
        path = parsed.path;
        startLine = parsed.startLine;
        endLine = parsed.endLine;
      }
      if (!path) return false;
      if (typeof e.preventDefault === "function") e.preventDefault();
      if (typeof e.stopPropagation === "function") e.stopPropagation();
      openDockFile(path, {
        startLine: startLine != null && startLine !== "" ? parseInt(startLine, 10) : null,
        endLine: endLine != null && endLine !== "" ? parseInt(endLine, 10) : null,
      });
      return true;
    }

    function bindDockEvents() {
      if (els.dockToggleBtn) {
        els.dockToggleBtn.addEventListener("click", function () {
          toggleRightDock();
        });
      }
      if (els.dockCloseBtn) {
        els.dockCloseBtn.addEventListener("click", function () {
          closeRightDock();
        });
      }
      if (els.dockBackdrop) {
        els.dockBackdrop.addEventListener("click", function () {
          closeRightDock();
        });
      }
      if (els.wdDetailPane) {
        els.wdDetailPane.addEventListener("click", function (e) {
          tryInterceptFileLinkClick(e);
        });
      }
      if (els.reviewStage) {
        els.reviewStage.addEventListener("click", function (e) {
          tryInterceptFileLinkClick(e);
        });
      }
      if (els.dockWideBtn) {
        els.dockWideBtn.addEventListener("click", function () {
          toggleDockTheater();
        });
      }
      if (els.dockSplitAxisBtn) {
        els.dockSplitAxisBtn.addEventListener("click", function () {
          setDockSplitAxis(dockSplitAxis === "horizontal" ? "vertical" : "horizontal");
        });
      }
      if (els.dockRefreshBtn) {
        els.dockRefreshBtn.addEventListener("click", function () {
          refreshActiveDockLens();
        });
      }
      if (els.dockLensSwitcher) {
        els.dockLensSwitcher.addEventListener("click", function (e) {
          const tab = e.target && e.target.closest ? e.target.closest("[data-dock-lens]") : null;
          if (!tab) return;
          const id = tab.getAttribute("data-dock-lens");
          if (id) openRightDock(id);
        });
      }
      if (els.railResizer) {
        els.railResizer.addEventListener("pointerdown", function (e) {
          if (win.innerWidth < MOBILE_BREAKPOINT) return;
          if (els.app && els.app.classList.contains("rail-collapsed")) return;
          e.preventDefault();
          railResizing = true;
          setPaneResizingState(true);
          if (els.app) els.app.classList.add("rail-resizing");
          if (typeof els.railResizer.setPointerCapture === "function" && e.pointerId != null) {
            try {
              els.railResizer.setPointerCapture(e.pointerId);
            } catch (_) {}
          }
          const pointerId = e.pointerId;
          const startX = e.clientX;
          const startW = railWidth;
          const onMove = function (ev) {
            const delta = startX - ev.clientX;
            applyRailWidth(startW + delta, false);
          };
          const onUp = function () {
            if (!railResizing) return;
            railResizing = false;
            applyRailWidth(railWidth, true);
            if (els.app) els.app.classList.remove("rail-resizing");
            setPaneResizingState(dockResizing || railResizing);
            if (typeof els.railResizer.releasePointerCapture === "function" && pointerId != null) {
              try {
                els.railResizer.releasePointerCapture(pointerId);
              } catch (_) {}
            }
            if (typeof win.removeEventListener === "function") {
              win.removeEventListener("pointermove", onMove);
              win.removeEventListener("pointerup", onUp);
              win.removeEventListener("pointercancel", onUp);
              win.removeEventListener("blur", onUp);
            }
          };
          if (typeof win.addEventListener === "function") {
            win.addEventListener("pointermove", onMove);
            win.addEventListener("pointerup", onUp);
            win.addEventListener("pointercancel", onUp);
            win.addEventListener("blur", onUp);
          }
        });
        els.railResizer.addEventListener("dblclick", function (e) {
          if (win.innerWidth < MOBILE_BREAKPOINT) return;
          e.preventDefault();
          if (win && win.localStorage) {
            try {
              win.localStorage.removeItem(RAIL_WIDTH_KEY);
            } catch (_) {}
          }
          applyRailWidth(RAIL_DEFAULT_WIDTH, false);
        });
        els.railResizer.addEventListener("keydown", function (e) {
          if (win.innerWidth < MOBILE_BREAKPOINT) return;
          if (e.key === "ArrowRight") {
            e.preventDefault();
            applyRailWidth(railWidth - 24, true);
          } else if (e.key === "ArrowLeft") {
            e.preventDefault();
            applyRailWidth(railWidth + 24, true);
          }
        });
      }
      if (els.railPrototypesToggle) {
        els.railPrototypesToggle.addEventListener("click", function () {
          store.prototypesCollapsed = !store.prototypesCollapsed;
          renderRailPrototypes();
        });
      }
      if (els.railPrototypesList) {
        els.railPrototypesList.addEventListener("click", function (e) {
          const btn =
            e.target && e.target.closest
              ? e.target.closest('[data-action="open-prototype"]')
              : null;
          if (!btn) return;
          const slug = btn.getAttribute("data-proto-slug");
          if (slug) {
            openPrototypeViewer(slug);
            if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
          }
        });
      }
      if (els.prototypesMenuItem) {
        els.prototypesMenuItem.addEventListener("click", function () {
          closeMenus();
          openPrototypeViewer(dockProtoState.activeSlug || "");
        });
      }
      bindBrowserPanelEvents();
      if (els.dockResizer) {
        els.dockResizer.addEventListener("pointerdown", function (e) {
          if (!dockOpen) return;
          if (win.innerWidth < MOBILE_BREAKPOINT) return;
          e.preventDefault();
          dockResizing = true;
          dockTheater = false;
          dockPreTheaterWidth = null;
          syncDockDomState();
          if (typeof els.dockResizer.setPointerCapture === "function" && e.pointerId != null) {
            try {
              els.dockResizer.setPointerCapture(e.pointerId);
            } catch (_) {}
          }
          const pointerId = e.pointerId;
          const startX = e.clientX;
          const startW = dockWidth;
          const onMove = function (ev) {
            const delta = startX - ev.clientX;
            applyDockWidth(startW + delta, false);
          };
          const onUp = function () {
            if (!dockResizing) return;
            dockResizing = false;
            applyDockWidth(dockWidth, true);
            syncDockDomState();
            if (typeof els.dockResizer.releasePointerCapture === "function" && pointerId != null) {
              try {
                els.dockResizer.releasePointerCapture(pointerId);
              } catch (_) {}
            }
            if (typeof win.removeEventListener === "function") {
              win.removeEventListener("pointermove", onMove);
              win.removeEventListener("pointerup", onUp);
              win.removeEventListener("pointercancel", onUp);
              win.removeEventListener("blur", onUp);
            }
          };
          if (typeof win.addEventListener === "function") {
            win.addEventListener("pointermove", onMove);
            win.addEventListener("pointerup", onUp);
            win.addEventListener("pointercancel", onUp);
            win.addEventListener("blur", onUp);
          }
        });
        els.dockResizer.addEventListener("dblclick", function (e) {
          if (!dockOpen || win.innerWidth < MOBILE_BREAKPOINT) return;
          e.preventDefault();
          resetDockWidthToDefault();
        });
        els.dockResizer.addEventListener("keydown", function (e) {
          if (!dockOpen) return;
          if (e.key === "ArrowLeft") {
            e.preventDefault();
            dockTheater = false;
            dockPreTheaterWidth = null;
            applyDockWidth(dockWidth + 24, true);
            syncDockDomState();
          } else if (e.key === "ArrowRight") {
            e.preventDefault();
            dockTheater = false;
            dockPreTheaterWidth = null;
            applyDockWidth(dockWidth - 24, true);
            syncDockDomState();
          }
        });
      }
    }

    initDefaultDockLenses();

    function ensureAdeInitialized() {
      if (ade) return ade;
      var adeApi = win && win.SimplexADE ? win.SimplexADE : null;
      if (!adeApi && typeof require === "function") {
        try {
          adeApi = require("./ade/bridge.js");
        } catch (_) {}
      }
      if (!adeApi || typeof adeApi.createAdeOrchestrator !== "function") return null;
      ade = adeApi.createAdeOrchestrator({
        doc: doc,
        win: win,
        showToast: showToast,
      });
      return ade;
    }

    function bindEvents() {
      router.start();
      if (!routerSubscribed) {
        routerSubscribed = true;
        router.subscribe(onRouteChange);
      }
      if (doc && typeof doc.addEventListener === "function") {
        doc.addEventListener("click", function (e) {
          if (
            e.defaultPrevented ||
            e.button !== 0 ||
            e.metaKey ||
            e.ctrlKey ||
            e.shiftKey ||
            e.altKey
          )
            return;
          const link =
            e.target && typeof e.target.closest === "function" ? e.target.closest("a[href]") : null;
          if (!link) return;
          if (link.hasAttribute("download")) return;
          const targetAttr = (link.getAttribute("target") || "").trim().toLowerCase();
          if (targetAttr && targetAttr !== "_self") return;
          const href = link.getAttribute("href");
          if (!href || href.startsWith("#")) return;
          const origin =
            win && win.location && win.location.protocol && win.location.host
              ? win.location.protocol + "//" + win.location.host
              : "";
          if (!Router.isSpaNavigableUrl(href, origin)) return;
          e.preventDefault();
          router.navigate(href);
        });
      }
      ensureAdeInitialized();
      bindDockEvents();
      if (els.railCloseBtn) {
        els.railCloseBtn.addEventListener("click", function () {
          toggleRail(true);
        });
      }
      if (els.ambientPill) {
        els.ambientPill.addEventListener("click", function () {
          if (activityDrawerOpen) closeActivityDrawer();
          else openActivityDrawer("activity");
        });
      }
      if (els.activityDrawerCloseBtn) {
        els.activityDrawerCloseBtn.addEventListener("click", closeActivityDrawer);
      }
      if (els.activityDrawerBackdrop) {
        els.activityDrawerBackdrop.addEventListener("click", closeActivityDrawer);
      }
      if (els.activityDrawerBackBtn) {
        els.activityDrawerBackBtn.addEventListener("click", function () {
          openActivityDrawer("activity");
        });
      }
      if (els.activityDrawerMarkReadBtn) {
        els.activityDrawerMarkReadBtn.addEventListener("click", function () {
          clearAwayChanges();
        });
      }
      if (els.activityDrawerBody) {
        els.activityDrawerBody.addEventListener("click", function (e) {
          const btn = e.target.closest("[data-action]");
          if (!btn) return;
          const act = btn.getAttribute("data-action");
          if (act === "drawer-open-away") {
            const did = btn.getAttribute("data-delegation-id");
            if (did) {
              clearAwayChanges(did);
              if (win.innerWidth < MOBILE_BREAKPOINT) closeActivityDrawer();
              openDelegationThread(did);
            }
          } else if (act === "drawer-open-delegation") {
            const did = btn.getAttribute("data-delegation-id");
            if (did) {
              if (win.innerWidth < MOBILE_BREAKPOINT) closeActivityDrawer();
              openDelegationThread(did);
            }
          } else if (act === "toggle-disclosure") {
            const disc = btn.closest(".disclosure");
            if (!disc) return;
            const key = disc.getAttribute("data-disclosure-key");
            const isOpen = disc.classList.toggle("open");
            btn.setAttribute("aria-expanded", isOpen ? "true" : "false");
            if (key) {
              if (isOpen) store.openDisclosures.add(key);
              else store.openDisclosures.delete(key);
            }
          }
        });
      }
      if (els.inlineWorkStepsItem) {
        els.inlineWorkStepsItem.addEventListener("click", function () {
          closeMenus();
          toggleInlineWorkSteps();
        });
      }
      if (els.activityDrawerMenuItem) {
        els.activityDrawerMenuItem.addEventListener("click", function () {
          closeMenus();
          openActivityDrawer("activity");
        });
      }
      if (els.authForm) {
        els.authForm.addEventListener("submit", function (e) {
          e.preventDefault();
          submitTokenAuth(els.authTokenInput ? els.authTokenInput.value : "");
        });
      }

      if (els.railToggleBtn) {
        els.railToggleBtn.addEventListener("click", function () {
          toggleRail();
        });
      }
      if (els.railBackdrop) {
        els.railBackdrop.addEventListener("click", function () {
          if (store.sideChatOpen) setSideChatDrawerOpen(false);
          else toggleRail(true);
        });
      }
      if (els.navAssistant) {
        els.navAssistant.addEventListener("click", function () {
          selectAssistantThread();
        });
      }
      if (els.navWork) {
        els.navWork.addEventListener("click", function () {
          openWorkDashboard();
        });
      }
      if (els.railGroupToggleBtn) {
        els.railGroupToggleBtn.addEventListener("click", toggleRailGroupMode);
      }
      if (els.backToAssistantBtn) {
        els.backToAssistantBtn.addEventListener("click", function () {
          selectAssistantThread();
        });
      }
      if (els.headerReviewBtn) {
        els.headerReviewBtn.addEventListener("click", function () {
          closeMenus();
          openReviewSheet();
        });
      }

      if (els.quickJumpItem) {
        els.quickJumpItem.addEventListener("click", function () {
          closeMenus();
          openWorkModal();
        });
      }
      if (els.reconnectBanner) {
        els.reconnectBanner.addEventListener("click", function () {
          clearReconnectCountdown();
          store.reconnectAttempt = 0;
          probeAuthAndReconnect();
        });
      }

      if (els.draftKeepLocalBtn) {
        els.draftKeepLocalBtn.addEventListener("click", resolveDraftKeepLocal);
      }
      if (els.draftUseRemoteBtn) {
        els.draftUseRemoteBtn.addEventListener("click", resolveDraftUseRemote);
      }
      if (els.failedQueueDock) {
        els.failedQueueDock.addEventListener("click", function (e) {
          const btn = e.target.closest("[data-action]");
          if (!btn) return;
          const act = btn.getAttribute("data-action");
          const sid = btn.getAttribute("data-submission-id");
          if (act === "retry-failed") {
            retryFailedSubmission(sid);
          } else if (act === "dismiss-failed") {
            store.failedSubmissions = store.failedSubmissions.filter(function (f) {
              return f.submission_id !== sid;
            });
            renderFailedQueueDock();
            renderAssistantStream(false);
          }
        });
      }
      if (els.modelLabel) {
        els.modelLabel.addEventListener("click", function (e) {
          e.stopPropagation();
          openModelPicker();
        });
      }
      if (els.modelPickerPopover) {
        els.modelPickerPopover.addEventListener("click", function (e) {
          e.stopPropagation();
          const btn = e.target.closest("[data-action]");
          if (!btn) return;
          const act = btn.getAttribute("data-action");
          if (act === "pick-effort") {
            applyModelSelection(null, btn.getAttribute("data-effort"));
          } else if (act === "pick-model") {
            applyModelSelection(btn.getAttribute("data-model"), null);
          }
        });
      }
      if (els.slashMenu) {
        els.slashMenu.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="pick-slash"]');
          if (!btn) return;
          applySlashSelection(
            btn.getAttribute("data-slash-cmd"),
            btn.getAttribute("data-slash-args")
          );
        });
      }
      if (els.wdTabNow) {
        els.wdTabNow.addEventListener("click", function () {
          const nextUrl = buildWorkUrl({
            tab: "now",
            spaceSlug: getWorkSpaceSlug(),
            query: getWorkQuery(),
            selectedId: "",
          });
          router.navigate(nextUrl);
        });
      }
      if (els.wdTabRecent) {
        els.wdTabRecent.addEventListener("click", function () {
          const nextUrl = buildWorkUrl({
            tab: "recent",
            spaceSlug: getWorkSpaceSlug(),
            query: getWorkQuery(),
            selectedId: "",
          });
          router.navigate(nextUrl);
        });
      }
      if (els.wdSearchInput) {
        els.wdSearchInput.addEventListener("input", function () {
          const prevSelectedId = getActiveWorkSelectedId();
          const rawVal = els.wdSearchInput.value || "";
          const nextUrl = buildWorkUrl({
            tab: getWorkTab(),
            spaceSlug: getWorkSpaceSlug(),
            query: rawVal,
            selectedId:
              currentRoute && currentRoute.kind === "work" && currentRoute.selectedRef
                ? currentRoute.selectedId || ""
                : "",
          });
          const nav = router.navigate(nextUrl, { replace: true, meta: { fromSearchInput: true } });
          if (!nav.changed) {
            renderWorkDashboard();
          }
          const nextSelectedId = getActiveWorkSelectedId();
          if (nextSelectedId && nextSelectedId !== prevSelectedId) {
            maybeFetchWorkDashboardDetail(nextSelectedId);
          }
        });
      }
      if (els.workDashboard) {
        els.workDashboard.addEventListener("input", function (e) {
          const input = e.target && e.target.closest ? e.target.closest(".wd-inline-input") : null;
          if (!input) return;
          const form = input.closest('form[data-action="wd-inline-submit"]');
          const did = form ? form.getAttribute("data-delegation-id") : "";
          if (!did) return;
          if (input.value) {
            store.wdReplyDrafts.set(did, input.value);
          } else {
            store.wdReplyDrafts.delete(did);
          }
        });
        els.workDashboard.addEventListener("click", function (e) {
          const btn = e.target.closest("[data-action]");
          if (!btn) return;
          const act = btn.getAttribute("data-action");
          if (act === "wd-space") {
            const nextSpace = btn.getAttribute("data-space-slug") || "";
            const nextUrl = buildWorkUrl({
              tab: getWorkTab(),
              spaceSlug: nextSpace,
              query: getWorkQuery(),
              selectedId: "",
            });
            router.navigate(nextUrl);
          } else if (act === "wd-select") {
            const nextId = btn.getAttribute("data-delegation-id") || "";
            const nextUrl = buildWorkUrl({
              tab: getWorkTab(),
              spaceSlug: getWorkSpaceSlug(),
              query: getWorkQuery(),
              selectedId: nextId,
            });
            const nav = router.navigate(nextUrl);
            if (!nav.changed && nextId && !store.delegationDetails.has(nextId)) {
              maybeFetchWorkDashboardDetail(nextId);
            }
          } else if (act === "wd-retry-detail") {
            const did = btn.getAttribute("data-delegation-id") || getActiveWorkSelectedId();
            if (did) maybeFetchWorkDashboardDetail(did, { force: true });
          } else if (act === "wd-mobile-back") {
            const nextUrl = buildWorkUrl({
              tab: getWorkTab(),
              spaceSlug: getWorkSpaceSlug(),
              query: getWorkQuery(),
              selectedId: "",
            });
            router.navigate(nextUrl);
          } else if (act === "wd-done") {
            const did = btn.getAttribute("data-delegation-id");
            markDelegationDone(did, btn.getAttribute("data-rev"), btn);
          } else if (act === "wd-cancel") {
            const did = btn.getAttribute("data-delegation-id");
            postDelegationMutation(
              "/api/delegations/" + encodeURIComponent(did) + "/cancel",
              { client_id: store.clientId },
              did
            );
          } else if (act === "wd-review") {
            const did = btn.getAttribute("data-delegation-id");
            openDelegationReview(did);
          } else if (act === "open-delegation") {
            openDelegationThread(btn.getAttribute("data-delegation-id"));
          }
        });
        els.workDashboard.addEventListener("submit", async function (e) {
          const form = e.target.closest('form[data-action="wd-inline-submit"]');
          if (!form) return;
          e.preventDefault();
          const did = form.getAttribute("data-delegation-id");
          const mode = form.getAttribute("data-mode");
          const input = form.querySelector('input[name="note"]');
          const val = input ? input.value.trim() : "";
          if (!val) return;
          if (mode === "steer") {
            const job = mergeWorkSummaryAndDetail(
              findWorkJob(did),
              store.delegationDetails.get(did)
            );
            const rev = extractDelegationRev(job);
            const payload = { id: did, instruction: val, client_id: store.clientId };
            if (rev != null) payload.rev = rev;
            const res = await postDelegationMutation("/api/steer", payload, did);
            if (res.ok) {
              store.wdReplyDrafts.delete(did);
              if (input) input.value = "";
              loadDelegationDetail(did, true);
            }
          }
        });
      }
      if (els.reviewApproveBtn) {
        els.reviewApproveBtn.addEventListener("click", function () {
          if (store.activeThread.type !== "delegation" || isReviewSheetLoading()) return;
          closeReviewSheet();
          focusQuestion(els.streamInner.querySelector(".approval-entry"));
        });
      }

      if (els.moreMenuBtn && els.moreMenu) {
        els.moreMenuBtn.addEventListener("click", function (e) {
          e.stopPropagation();
          closeSideMenu();
          setAppearanceExpanded(false);
          const open = els.moreMenu.classList.toggle("open");
          refreshMenuShortcuts();
          els.moreMenuBtn.setAttribute("aria-expanded", open ? "true" : "false");
        });
      }
      els.appearanceBtn?.addEventListener("click", function () {
        setAppearanceExpanded(els.appearanceBtn.getAttribute("aria-expanded") !== "true");
      });
      doc.addEventListener("focusin", function (e) {
        if (sideMenu && !sideMenuContains(e.target)) closeSideMenu();
      });
      doc.addEventListener("click", function (e) {
        overlayStack.handleOutsideClick(e.target);
      });

      if (els.authRetryBtn) {
        els.authRetryBtn.addEventListener("click", function () {
          probeAuthAndReconnect();
        });
      }

      if (els.themeToggleItem) {
        els.themeToggleItem.addEventListener("click", function () {
          const cur = doc.documentElement.getAttribute("data-theme") || "dark";
          applyTheme(cur === "dark" ? "light" : "dark");
          closeMenus();
        });
      }

      const layoutItems = [
        els.layoutFollowItem,
        els.layoutPlainItem,
        els.layoutCalmItem,
        els.layoutCodeshapeItem,
      ];
      for (let i = 0; i < layoutItems.length; i++) {
        const itemEl = layoutItems[i];
        if (!itemEl) continue;
        itemEl.addEventListener("click", function () {
          const choice = itemEl.getAttribute("data-layout-choice") || "follow";
          applyLayoutOverride(choice);
          closeMenus();
        });
      }
      if (els.reconnectItem) {
        els.reconnectItem.addEventListener("click", function () {
          closeMenus();
          store.reconnectAttempt = 0;
          probeAuthAndReconnect();
          showToast("Reconnecting…");
        });
      }
      if (els.signOutItem) {
        els.signOutItem.addEventListener("click", function () {
          closeMenus();
          signOut();
        });
      }
      if (els.railSignOutBtn) {
        els.railSignOutBtn.addEventListener("click", signOut);
      }

      if (els.rail && typeof els.rail.addEventListener === "function") {
        let activeCoyoteEl = null;
        let coyoteTimer = null;
        const clearCoyote = function (targetEl) {
          if (coyoteTimer) {
            win.clearTimeout(coyoteTimer);
            coyoteTimer = null;
          }
          if (activeCoyoteEl && (!targetEl || activeCoyoteEl !== targetEl)) {
            activeCoyoteEl.classList.remove("coyote-hover");
            activeCoyoteEl = null;
          }
        };
        els.rail.addEventListener(
          "pointerover",
          function (e) {
            const row =
              e.target && typeof e.target.closest === "function"
                ? e.target.closest(".rail-row")
                : null;
            if (!row) return;
            clearCoyote(row);
            row.classList.add("coyote-hover");
            activeCoyoteEl = row;
          },
          { passive: true }
        );
        els.rail.addEventListener(
          "pointerout",
          function (e) {
            const row =
              e.target && typeof e.target.closest === "function"
                ? e.target.closest(".rail-row")
                : null;
            if (!row || row !== activeCoyoteEl) return;
            const nextTarget =
              e.relatedTarget && typeof e.relatedTarget.closest === "function"
                ? e.relatedTarget.closest(".rail-row")
                : null;
            if (nextTarget === row) return;
            if (coyoteTimer) win.clearTimeout(coyoteTimer);
            coyoteTimer = win.setTimeout(function () {
              coyoteTimer = null;
              if (activeCoyoteEl === row) {
                row.classList.remove("coyote-hover");
                activeCoyoteEl = null;
              }
            }, 95);
          },
          { passive: true }
        );
      }
      if (els.navNeedsBadge) {
        els.navNeedsBadge.addEventListener("click", jumpToPendingDecisions);
      }
      if (els.railSearchInput) {
        els.railSearchInput.addEventListener("input", function () {
          store.railSearch = els.railSearchInput.value || "";
          renderRail();
        });
        els.railSearchInput.addEventListener("keydown", function (e) {
          if (e.key === "Escape") {
            e.preventDefault();
            if (store.railSearch) {
              store.railSearch = "";
              els.railSearchInput.value = "";
              renderRail();
            } else {
              els.railSearchInput.blur();
            }
          } else if (e.key === "Enter") {
            const firstTarget =
              els.railScroll &&
              els.railScroll.querySelector(
                '[data-action="open-delegation"], [data-action="open-cluster-sheet"], [data-action="open-artifact"]'
              );
            if (firstTarget) {
              e.preventDefault();
              firstTarget.click();
            }
          }
        });
      }
      if (els.railSearchClearBtn) {
        els.railSearchClearBtn.addEventListener("click", function () {
          store.railSearch = "";
          if (els.railSearchInput) {
            els.railSearchInput.value = "";
            els.railSearchInput.focus();
          }
          renderRail();
        });
      }

      if (els.rail) {
        els.rail.addEventListener("click", function (e) {
          const actionEl = e.target.closest("[data-action]");
          if (!actionEl) return;
          const act = actionEl.getAttribute("data-action");

          if (act === "rail-filter") {
            const nextFilter = actionEl.getAttribute("data-filter") || "all";
            store.railFilter = nextFilter;
            renderRail();
            return;
          }
          if (act === "rail-space-filter") {
            const slug = actionEl.getAttribute("data-space-slug") || "";
            store.railSpaceFilter = store.railSpaceFilter === slug ? "" : slug;
            renderRail();
            return;
          }
          if (act === "toggle-artifacts-section") {
            store.artifactsCollapsed = !store.artifactsCollapsed;
            persistRailSets();
            renderRail();
            return;
          }
          if (act === "toggle-artifacts-all") {
            railArtifactsExpanded = !railArtifactsExpanded;
            renderRail();
            return;
          }
          if (act === "open-artifact") {
            const artPath = actionEl.getAttribute("data-artifact-path");
            if (artPath) openArtifactDrawer(artPath);
            return;
          }
          if (act === "toggle-needs-all") {
            railNeedsExpanded = !railNeedsExpanded;
            renderRail();
            return;
          }
          if (act === "rail-pin") {
            e.stopPropagation();
            togglePinRailKey(actionEl.getAttribute("data-target-key"));
            return;
          }
          if (act === "rail-telemetry") {
            e.stopPropagation();
            openTelemetryForTarget(
              actionEl.getAttribute("data-target-key"),
              actionEl.getAttribute("data-target-id")
            );
            return;
          }
          if (act === "rail-archive") {
            e.stopPropagation();
            const key = actionEl.getAttribute("data-target-key");
            const entry = lastClusterByKey.get(key);
            const memberIds =
              entry && entry.kind === "cluster"
                ? entry.jobs.map(function (j) {
                    return j.id;
                  })
                : null;
            toggleArchiveRailKey(key, memberIds);
            return;
          }
          if (act === "toggle-cluster-peek") {
            e.stopPropagation();
            const cKey = actionEl.getAttribute("data-cluster-key");
            if (cKey) {
              if (store.expandedClusters.has(cKey)) store.expandedClusters.delete(cKey);
              else store.expandedClusters.add(cKey);
              renderRail();
            }
            return;
          }
          if (act === "open-cluster-sheet") {
            const cKey = actionEl.getAttribute("data-cluster-key");
            if (cKey) openClusterSheet(cKey);
            return;
          }
          if (act === "toggle-space-folder") {
            const slug = actionEl.getAttribute("data-space-slug");
            if (slug) {
              if (store.collapsedSpaces.has(slug)) store.collapsedSpaces.delete(slug);
              else store.collapsedSpaces.add(slug);
              renderRail();
            }
            return;
          }
          if (act === "rail-bucket-more") {
            const bk = actionEl.getAttribute("data-bucket-key");
            if (bk) {
              const cur = railBucketLimits.get(bk) || RAIL_BUCKET_ITEM_CAP;
              railBucketLimits.set(bk, cur + 25);
              renderRail();
            }
            return;
          }
          if (act === "toggle-recent-all") {
            if (!recentRailExpanded) {
              recentRailExpanded = true;
              railBucketLimits.set("recent", 50);
            } else {
              const cur = railBucketLimits.get("recent") || 50;
              if (lastSidebarModel && lastSidebarModel.recent.length > cur) {
                railBucketLimits.set("recent", cur + 50);
              } else {
                recentRailExpanded = false;
                railBucketLimits.delete("recent");
              }
            }
            renderRail();
            return;
          }
          if (act === "open-space-work") {
            openWorkDashboard({ spaceSlug: actionEl.getAttribute("data-space-slug") || "" });
            return;
          }
          if (act === "open-work-dashboard") {
            openWorkDashboard({ tab: "now" });
            return;
          }
          if (act === "reset-rail-filters") {
            store.railSearch = "";
            store.railFilter = "all";
            store.railSpaceFilter = "";
            if (els.railSearchInput) els.railSearchInput.value = "";
            renderRail();
            return;
          }
          if (act === "ambient-open-active") {
            if (lastSidebarModel && lastSidebarModel.ambient.needsYouCount > 0) {
              jumpToPendingDecisions();
            } else {
              openWorkDashboard({ tab: "now" });
            }
            return;
          }
          if (act === "ambient-open-archived") {
            store.railFilter = store.railFilter === "archived" ? "all" : "archived";
            renderRail();
            return;
          }
          if (act === "open-delegation") {
            openDelegationThread(actionEl.getAttribute("data-delegation-id"));
          }
        });
      }

      // Cluster Sheet Drawer events
      if (els.clusterSheetBackdrop) {
        els.clusterSheetBackdrop.addEventListener("click", function (e) {
          if (e.target === els.clusterSheetBackdrop) closeClusterSheet();
        });
      }
      if (els.closeClusterSheetBtn) {
        els.closeClusterSheetBtn.addEventListener("click", closeClusterSheet);
      }
      if (els.clusterSheetPinBtn) {
        els.clusterSheetPinBtn.addEventListener("click", function () {
          if (activeClusterSheetKey) togglePinRailKey(activeClusterSheetKey);
        });
      }
      if (els.clusterSheetTelemetryBtn) {
        els.clusterSheetTelemetryBtn.addEventListener("click", function () {
          const k = activeClusterSheetKey;
          closeClusterSheet();
          if (k) openTelemetryForTarget(k);
        });
      }
      if (els.clusterSheetArchiveBtn) {
        els.clusterSheetArchiveBtn.addEventListener("click", function () {
          if (!activeClusterSheetKey) return;
          const entry = lastClusterByKey.get(activeClusterSheetKey);
          const ids =
            entry && entry.kind === "cluster"
              ? entry.jobs.map(function (j) {
                  return j.id;
                })
              : null;
          toggleArchiveRailKey(activeClusterSheetKey, ids);
        });
      }
      if (els.clusterSheetSearch) {
        els.clusterSheetSearch.addEventListener("input", function () {
          clusterSheetFilter = els.clusterSheetSearch.value || "";
          clusterSheetLimit = CLUSTER_SHEET_BATCH;
          renderClusterSheet();
        });
      }
      if (els.clusterSheetList) {
        els.clusterSheetList.addEventListener("click", function (e) {
          const moreBtn = e.target.closest('[data-action="cluster-sheet-more"]');
          if (moreBtn) {
            clusterSheetLimit += CLUSTER_SHEET_BATCH;
            renderClusterSheet();
            return;
          }
          const jobBtn = e.target.closest('[data-action="cluster-sheet-open-job"]');
          if (jobBtn) {
            const jid = jobBtn.getAttribute("data-job-id");
            closeClusterSheet();
            if (jid) openDelegationThread(jid);
          }
        });
      }

      // Artifact Markdown / Raw Reader Drawer events
      if (els.artifactDrawerBackdrop) {
        els.artifactDrawerBackdrop.addEventListener("click", function (e) {
          if (e.target === els.artifactDrawerBackdrop) closeArtifactDrawer();
        });
      }
      if (els.closeArtifactDrawerBtn) {
        els.closeArtifactDrawerBtn.addEventListener("click", closeArtifactDrawer);
      }
      if (els.artifactModeRendered) {
        els.artifactModeRendered.addEventListener("click", function () {
          artifactViewMode = "rendered";
          renderArtifactDrawer();
        });
      }
      if (els.artifactModeRaw) {
        els.artifactModeRaw.addEventListener("click", function () {
          artifactViewMode = "raw";
          renderArtifactDrawer();
        });
      }
      if (els.artifactCopyBtn) {
        els.artifactCopyBtn.addEventListener("click", function () {
          if (!activeArtifact) return;
          const cached = artifactContentCache.get(activeArtifact.path);
          const text = typeof cached === "string" ? cached : "";
          if (!text) return;
          if (
            win.navigator &&
            win.navigator.clipboard &&
            typeof win.navigator.clipboard.writeText === "function"
          ) {
            win.navigator.clipboard
              .writeText(text)
              .then(function () {
                showToast("Copied " + activeArtifact.name);
              })
              .catch(function () {});
          }
        });
        let railTouchStartX = 0;
        let railTouchStartY = 0;
        els.rail.addEventListener(
          "touchstart",
          function (e) {
            if (win.innerWidth >= MOBILE_BREAKPOINT || !e.touches || e.touches.length !== 1) return;
            railTouchStartX = e.touches[0].clientX;
            railTouchStartY = e.touches[0].clientY;
          },
          { passive: true }
        );
        els.rail.addEventListener(
          "touchend",
          function (e) {
            if (
              win.innerWidth >= MOBILE_BREAKPOINT ||
              !e.changedTouches ||
              e.changedTouches.length !== 1
            )
              return;
            const dx = e.changedTouches[0].clientX - railTouchStartX;
            const dy = Math.abs(e.changedTouches[0].clientY - railTouchStartY);
            if (dx > 48 && dy < 40) toggleRail(true);
          },
          { passive: true }
        );
      }

      if (els.cmdPaletteBtn) {
        els.cmdPaletteBtn.addEventListener("click", function () {
          closeMenus();
          openWorkModal();
        });
      }

      if (els.stream) {
        let streamScrollRaf = null;
        const cancelBottomScrollFromUser = function () {
          if (!bottomScroll.active) return;
          cancelBottomScroll({ userInitiated: true });
        };
        const flushStreamScrollUi = function () {
          streamScrollRaf = null;
          if (!bottomScroll.active) {
            const nearBottom = isNearBottom();
            streamPinnedToBottom = nearBottom;
          }
          renderNeedsYouStrip();
          updateJumpLatestPill();
          if (
            !bottomScroll.active &&
            store.activeThread.type === "assistant" &&
            els.stream.scrollTop <= 48 &&
            store.transcriptHasMore &&
            !store.transcriptLoadingEarlier
          ) {
            loadEarlierTranscript();
          }
        };
        els.stream.addEventListener(
          "wheel",
          function (e) {
            if (e && typeof e.deltaY === "number" && e.deltaY < 0) {
              cancelBottomScrollFromUser();
            }
          },
          { passive: true }
        );
        els.stream.addEventListener(
          "touchstart",
          function () {
            cancelBottomScrollFromUser();
          },
          { passive: true }
        );
        els.stream.addEventListener(
          "touchmove",
          function () {
            cancelBottomScrollFromUser();
          },
          { passive: true }
        );
        els.stream.addEventListener(
          "pointerdown",
          function () {
            cancelBottomScrollFromUser();
          },
          { passive: true }
        );
        els.stream.addEventListener(
          "scrollend",
          function () {
            if (bottomScroll.active && bottomScroll.mode === "smooth") {
              promoteSmoothBottomScrollToConverge();
            }
          },
          { passive: true }
        );
        els.stream.addEventListener(
          "scroll",
          function () {
            if (bottomScroll.active) {
              const curSt = Number(els.stream.scrollTop) || 0;
              const curSh = Number(els.stream.scrollHeight) || 0;
              const curDist = getStreamDistanceFromBottom();
              const movedUp =
                curSt < bottomScroll.lastScrollTop - 2 && curDist > bottomScroll.lastDistance + 2;
              if (movedUp) {
                cancelBottomScrollFromUser();
              } else {
                if (curSt >= bottomScroll.lastScrollTop || curDist <= bottomScroll.lastDistance) {
                  bottomScroll.lastScrollTop = curSt;
                  bottomScroll.lastDistance = curDist;
                }
                bottomScroll.lastScrollHeight = curSh;
                streamPinnedToBottom = true;
              }
            } else {
              streamPinnedToBottom = isNearBottom();
            }
            if (typeof win.requestAnimationFrame === "function") {
              if (streamScrollRaf === null) {
                streamScrollRaf = win.requestAnimationFrame(flushStreamScrollUi);
              }
            } else {
              flushStreamScrollUi();
            }
          },
          { passive: true }
        );
        els.stream.addEventListener("click", function (e) {
          if (win.innerWidth >= MOBILE_BREAKPOINT) return;
          if (!els.composerInput || doc.activeElement !== els.composerInput) return;
          const sel = typeof win.getSelection === "function" ? win.getSelection() : null;
          if (sel && String(sel).trim().length > 0) return;
          const target = e.target;
          if (target && typeof target.closest === "function") {
            if (
              target.closest(
                'a, button, input, textarea, select, label, summary, [role="button"], [data-action], [contenteditable="true"]'
              )
            ) {
              return;
            }
          }
          els.composerInput.blur();
        });
      }
      if (els.jumpLatestBtn) {
        els.jumpLatestBtn.addEventListener("click", function () {
          scrollToBottom(true);
        });
      }

      if (els.streamInner) {
        els.streamInner.addEventListener("keydown", function (e) {
          if (e.key !== "Enter" && e.key !== " ") return;
          const toggle =
            e.target && e.target.closest
              ? e.target.closest('[role="button"][data-action="toggle-disclosure"]')
              : null;
          if (!toggle || e.target !== toggle) return;
          e.preventDefault();
          toggle.click();
        });
        els.streamInner.addEventListener("click", function (e) {
          if (tryInterceptFileLinkClick(e)) return;
          const actionEl = e.target.closest("[data-action]");
          if (!actionEl) return;
          const action = actionEl.getAttribute("data-action");

          if (action === "open-browser-card") {
            const sess = actionEl.getAttribute("data-browser-session") || "";
            const url = actionEl.getAttribute("data-browser-url") || "";
            openRightDock("browser", { session: sess, url: url });
            return;
          }

          if (action === "toggle-tool-group") {
            const gkey = actionEl.getAttribute("data-tool-group-key");
            if (gkey) {
              if (store.expandedToolGroups.has(gkey)) store.expandedToolGroups.delete(gkey);
              else store.expandedToolGroups.add(gkey);
              renderAssistantStream(false);
            }
            return;
          }
          if (action === "load-earlier-transcript") {
            loadEarlierTranscript();
            return;
          }
          if (action === "load-earlier-delegation") {
            loadEarlierDelegationEvents(actionEl.getAttribute("data-delegation-id"));
            return;
          }
          if (action === "toggle-disclosure") {
            if (e.target && e.target.closest && e.target.closest("a")) {
              return;
            }
            const disc = actionEl.closest(".disclosure");
            if (!disc) return;
            const key = disc.getAttribute("data-disclosure-key");
            const isOpen = disc.classList.toggle("open");
            actionEl.setAttribute("aria-expanded", isOpen ? "true" : "false");
            if (key) {
              if (isOpen) store.openDisclosures.add(key);
              else store.openDisclosures.delete(key);
              if (isOpen && key === "live_reasoning") {
                patchLiveStreamingNodes();
              }
            }
            return;
          }

          if (action === "copy-code") {
            const block = actionEl.closest(".code-block");
            const codeEl = block ? block.querySelector("pre code") : null;
            let text = "";
            if (codeEl) {
              const diffLines = codeEl.querySelectorAll(".code-diff-line");
              if (diffLines && diffLines.length > 0) {
                text = Array.from(diffLines)
                  .map(function (ln) {
                    return ln.textContent || "";
                  })
                  .join("\n");
              } else {
                text = codeEl.textContent || "";
              }
            }
            const onCopied = function () {
              actionEl.textContent = "Copied";
              win.setTimeout(function () {
                actionEl.textContent = "Copy";
              }, 1400);
            };
            const onCopyFailed = function () {
              actionEl.textContent = "Copy failed";
              showToast("Could not copy to clipboard.");
              win.setTimeout(function () {
                actionEl.textContent = "Copy";
              }, 1800);
            };
            if (
              win.navigator &&
              win.navigator.clipboard &&
              typeof win.navigator.clipboard.writeText === "function"
            ) {
              win.navigator.clipboard.writeText(text).then(onCopied).catch(onCopyFailed);
            } else {
              onCopyFailed();
            }
            return;
          }

          if (action === "inspect-turn") {
            openActivityDrawer("turn", { entryId: actionEl.getAttribute("data-inspect-entry-id") });
            return;
          }

          if (action === "open-delegation") {
            openDelegationThread(actionEl.getAttribute("data-delegation-id"));
            return;
          }

          if (action === "route-go-assistant") {
            selectAssistantThread();
            return;
          }

          if (action === "route-go-work") {
            openWorkDashboard();
            return;
          }

          if (action === "retry-delegation-detail") {
            const did = actionEl.getAttribute("data-delegation-id") || store.activeThread.id;
            if (did) loadDelegationDetail(did, false);
            return;
          }

          if (action === "open-review") {
            openReviewSheet(actionEl.getAttribute("data-tab-id") || "");
            return;
          }

          if (action === "delegation-done") {
            const did = actionEl.getAttribute("data-delegation-id");
            const rev = actionEl.getAttribute("data-rev");
            markDelegationDone(did, rev, actionEl);
            return;
          }

          if (action === "delegation-cancel") {
            const did = actionEl.getAttribute("data-delegation-id");
            actionEl.disabled = true;
            postDelegationMutation(
              "/api/delegations/" + encodeURIComponent(did) + "/cancel",
              {},
              did
            )
              .then(function (result) {
                if (result.ok) {
                  showToast("Cancel requested");
                  loadDelegationDetail(did, true);
                }
              })
              .catch(function () {
                showToast("Disconnected — could not cancel delegation.");
              })
              .finally(function () {
                actionEl.disabled = false;
              });
            return;
          }

          if (action === "wake-control") {
            const did = actionEl.getAttribute("data-delegation-id");
            const wakeAction = actionEl.getAttribute("data-wake-action");
            const rev = actionEl.getAttribute("data-rev");
            if (!rev || !Number.isSafeInteger(Number(rev)) || Number(rev) < 0) {
              loadDelegationDetail(did, true);
              return;
            }
            const payload = {
              id: did,
              action: wakeAction,
              client_id: store.clientId,
              rev: Number(rev),
            };
            if (wakeAction === "snooze") payload.snooze_ms = 30 * 60 * 1000;
            actionEl.disabled = true;
            postDelegationMutation("/api/wake", payload, did)
              .then(function (result) {
                if (result.ok) {
                  showToast("Wake " + wakeAction.replace("_", " "));
                  loadDelegationDetail(did, true);
                }
              })
              .catch(function () {
                showToast("Disconnected — could not update wake.");
              })
              .finally(function () {
                actionEl.disabled = false;
              });
            return;
          }

          if (action === "preview-attachment") {
            openImageLightbox(
              actionEl.getAttribute("data-url") || "",
              actionEl.getAttribute("data-name") || "Image"
            );
            return;
          }

          if (action === "retry-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            retryFailedSubmission(fid);
            return;
          }

          if (action === "edit-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            const idx = store.failedSubmissions.findIndex(function (f) {
              return f.submission_id === fid;
            });
            if (idx >= 0) {
              const rec = store.failedSubmissions.splice(idx, 1)[0];
              if (els.composerInput) {
                els.composerInput.value = rec.text;
                autoResizeComposer();
                els.composerInput.focus();
                scheduleDraftSync();
              }
              if (Array.isArray(rec.attachments) && rec.attachments.length > 0) {
                for (const meta of rec.attachments) {
                  store.pendingAttachments.push({
                    localId: generateId("att"),
                    name: meta.name || "file",
                    mime: meta.mime || "application/octet-stream",
                    size: meta.size || 0,
                    status: "ready",
                    error: null,
                    previewUrl: "",
                    meta: meta,
                  });
                }
              }
              renderAssistantStream(false);
              renderComposerControls();
            }
            return;
          }

          if (action === "dismiss-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            store.failedSubmissions = store.failedSubmissions.filter(function (f) {
              return f.submission_id !== fid;
            });
            renderAssistantStream(false);
            return;
          }
        });
      }

      if (els.attachBtn && els.attachFileInput) {
        els.attachBtn.addEventListener("click", function () {
          els.attachFileInput.click();
        });
        els.attachFileInput.addEventListener("change", function () {
          if (els.attachFileInput.files && els.attachFileInput.files.length > 0) {
            handleFilesSelected(els.attachFileInput.files);
          }
          els.attachFileInput.value = "";
        });
      }
      if (els.composerAttachments) {
        els.composerAttachments.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="remove-attachment"]');
          if (!btn) return;
          removePendingAttachment(btn.getAttribute("data-att-id"));
        });
      }
      if (els.closeImageLightboxBtn) {
        els.closeImageLightboxBtn.addEventListener("click", closeImageLightbox);
      }
      if (els.imageLightboxBackdrop) {
        els.imageLightboxBackdrop.addEventListener("click", function (e) {
          if (e.target === els.imageLightboxBackdrop) closeImageLightbox();
        });
      }
      if (els.mainPane) {
        let dragDepth = 0;
        const hasDragFiles = function (e) {
          if (!e.dataTransfer || !e.dataTransfer.types) return false;
          return Array.from(e.dataTransfer.types).includes("Files");
        };
        els.mainPane.addEventListener("dragenter", function (e) {
          if (store.activeThread.type !== "assistant" || !hasDragFiles(e)) return;
          e.preventDefault();
          dragDepth += 1;
          if (els.composerBox) els.composerBox.classList.add("drag-over");
        });
        els.mainPane.addEventListener("dragover", function (e) {
          if (store.activeThread.type !== "assistant" || !hasDragFiles(e)) return;
          e.preventDefault();
          if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
          if (els.composerBox) els.composerBox.classList.add("drag-over");
        });
        els.mainPane.addEventListener("dragleave", function (e) {
          if (!hasDragFiles(e)) return;
          dragDepth = Math.max(0, dragDepth - 1);
          if (dragDepth === 0 && els.composerBox) {
            els.composerBox.classList.remove("drag-over");
          }
        });
        els.mainPane.addEventListener("drop", function (e) {
          dragDepth = 0;
          if (els.composerBox) els.composerBox.classList.remove("drag-over");
          if (!e.dataTransfer || !e.dataTransfer.files || e.dataTransfer.files.length === 0) return;
          e.preventDefault();
          handleFilesSelected(e.dataTransfer.files);
        });
      }

      if (els.composerInput) {
        els.composerInput.addEventListener("focus", function () {
          if (mobileBlurTimer) {
            win.clearTimeout(mobileBlurTimer);
            mobileBlurTimer = null;
          }
          if (win.innerWidth < MOBILE_BREAKPOINT) {
            streamPinnedToBottom = isFollowingBottom();
            mobileComposerFocused = true;
            scheduleMobileViewportSync({ keepBottom: true });
          }
        });
        els.composerInput.addEventListener("blur", function () {
          if (win.innerWidth >= MOBILE_BREAKPOINT) return;
          if (mobileBlurTimer) win.clearTimeout(mobileBlurTimer);
          mobileBlurTimer = win.setTimeout(function () {
            mobileBlurTimer = null;
            if (doc.activeElement === els.composerInput) return;
            mobileComposerFocused = false;
            syncMobileViewportState();
          }, 90);
        });
        els.composerInput.addEventListener("input", function () {
          autoResizeComposer();
          renderComposerControls();
          renderSlashMenu();
          scheduleDraftSync();
        });
        els.composerInput.addEventListener("keydown", function (e) {
          if (slashMatch && slashMatch.items.length > 0) {
            if (e.key === "ArrowDown") {
              e.preventDefault();
              slashSelectedIdx = (slashSelectedIdx + 1) % slashMatch.items.length;
              renderSlashMenu();
              return;
            }
            if (e.key === "ArrowUp") {
              e.preventDefault();
              slashSelectedIdx =
                (slashSelectedIdx - 1 + slashMatch.items.length) % slashMatch.items.length;
              renderSlashMenu();
              return;
            }
            if (e.key === "Tab") {
              e.preventDefault();
              const chosen = slashMatch.items[slashSelectedIdx] || slashMatch.items[0];
              if (chosen) applySlashSelection(chosen.name, chosen.args);
              return;
            }
            if (e.key === "Escape") {
              e.preventDefault();
              hideSlashMenu();
              return;
            }
            if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
              const curText = els.composerInput.value.trim();
              const chosen = slashMatch.items[slashSelectedIdx] || slashMatch.items[0];
              if (chosen && curText !== chosen.name) {
                e.preventDefault();
                applySlashSelection(chosen.name, chosen.args);
                return;
              }
            }
          }
          if (e.key === "Enter" && (e.metaKey || e.ctrlKey) && !e.isComposing) {
            e.preventDefault();
            hideSlashMenu();
            submitComposerMessage();
            return;
          }
          if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
            const trimmed = els.composerInput.value.trim();
            if (trimmed === "/work") {
              e.preventDefault();
              els.composerInput.value = "";
              hideSlashMenu();
              autoResizeComposer();
              openWorkDashboard();
              return;
            }
            e.preventDefault();
            hideSlashMenu();
            submitComposerMessage();
          }
        });
        els.composerInput.addEventListener("paste", function (e) {
          if (store.activeThread.type !== "assistant" || !e.clipboardData) return;
          const pastedFiles = [];
          if (e.clipboardData.items && e.clipboardData.items.length > 0) {
            for (const item of Array.from(e.clipboardData.items)) {
              if (item.kind === "file") {
                const file = item.getAsFile();
                if (file) pastedFiles.push(file);
              }
            }
          } else if (e.clipboardData.files && e.clipboardData.files.length > 0) {
            for (const file of Array.from(e.clipboardData.files)) {
              pastedFiles.push(file);
            }
          }
          if (pastedFiles.length > 0) {
            const plainText = e.clipboardData.getData("text/plain") || "";
            if (!plainText) e.preventDefault();
            handleFilesSelected(pastedFiles);
          }
        });
      }
      if (els.sendBtn) {
        els.sendBtn.addEventListener("click", submitComposerMessage);
      }
      if (els.stopBtn) {
        els.stopBtn.addEventListener("click", function () {
          if (sendOp({ op: "cancel_turn", client_id: store.clientId })) {
            showToast("Stopping turn…");
          }
        });
      }
      if (els.deepenStartBtn) {
        els.deepenStartBtn.addEventListener("click", function () {
          const text = els.composerInput ? els.composerInput.value : "";
          if (!text.trim()) return;
          cancelPendingDraftSync();
          store.draft.dirty = false;
          sendOp({
            op: "deepen_start",
            text: text,
            base_rev: store.draft.rev,
            client_id: store.clientId,
          });
        });
      }
      if (els.deepenCancelBtn) {
        els.deepenCancelBtn.addEventListener("click", function () {
          sendOp({ op: "deepen_cancel", client_id: store.clientId });
        });
      }
      if (els.deepenUndoBtn) {
        els.deepenUndoBtn.addEventListener("click", function () {
          cancelPendingDraftSync();
          store.draft.dirty = false;
          sendOp({ op: "deepen_undo", base_rev: store.draft.rev, client_id: store.clientId });
        });
      }

      if (els.trayToggleBtn && els.reviewNotesTray) {
        els.trayToggleBtn.addEventListener("click", function () {
          const collapsed = els.reviewNotesTray.classList.toggle("collapsed");
          els.trayToggleBtn.setAttribute("aria-expanded", collapsed ? "false" : "true");
        });
      }
      if (els.trayClearBtn) {
        els.trayClearBtn.addEventListener("click", clearThreadReviewNotes);
      }
      if (els.trayList) {
        els.trayList.addEventListener("click", function (e) {
          const el = e.target.closest("[data-action]");
          if (!el) return;
          const action = el.getAttribute("data-action");
          const noteId = el.getAttribute("data-note-id");
          if (action === "delete-note") {
            deleteReviewNote(noteId);
          } else if (action === "jump-note") {
            const note = store.reviewNotes.find(function (n) {
              return n.id === noteId;
            });
            if (note) openReviewSheet(note.tabId, note.id);
          }
        });
      }

      if (els.workBackdrop) {
        els.workBackdrop.addEventListener("click", function (e) {
          if (e.target === els.workBackdrop) closeWorkModal();
        });
      }
      if (els.workSearchInput) {
        els.workSearchInput.addEventListener("input", function () {
          workModalSelectedIdx = 0;
          renderWorkModal();
        });
        els.workSearchInput.addEventListener("keydown", function (e) {
          const items = getSwitcherItems(els.workSearchInput.value);
          if (e.key === "ArrowDown") {
            e.preventDefault();
            workModalSelectedIdx = Math.min(items.length - 1, workModalSelectedIdx + 1);
            renderWorkModal();
          } else if (e.key === "ArrowUp") {
            e.preventDefault();
            workModalSelectedIdx = Math.max(0, workModalSelectedIdx - 1);
            renderWorkModal();
          } else if (e.key === "Enter") {
            e.preventDefault();
            const pick = items[workModalSelectedIdx];
            closeWorkModal();
            if (pick) {
              executeSwitcherPick(pick.kind, pick.id);
            }
          }
        });
      }
      if (els.workResults) {
        els.workResults.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="switcher-pick"]');
          if (!btn) return;
          const kind = btn.getAttribute("data-kind");
          const id = btn.getAttribute("data-id");
          closeWorkModal();
          executeSwitcherPick(kind, id);
        });
      }

      if (els.reviewBackdrop) {
        els.reviewBackdrop.addEventListener("click", function (e) {
          if (e.target === els.reviewBackdrop) closeReviewSheet();
        });
      }
      if (els.closeReviewBtn) {
        els.closeReviewBtn.addEventListener("click", closeReviewSheet);
      }
      if (els.returnToThreadBtn) {
        els.returnToThreadBtn.addEventListener("click", closeReviewSheet);
      }
      if (els.sendReviewNowBtn) {
        els.sendReviewNowBtn.addEventListener("click", function () {
          closeReviewSheet();
          submitComposerMessage();
        });
      }
      if (els.commentCountBtn) {
        els.commentCountBtn.addEventListener("click", function () {
          const notes = getThreadReviewNotes();
          if (!notes.length) return;
          const curIdx = notes.findIndex(function (n) {
            return n.id === activeNoteId;
          });
          const next = notes[(curIdx + 1) % notes.length];
          activeNoteId = next.id;
          selectReviewTab(next.tabId);
        });
      }
      if (els.reviewTabs) {
        els.reviewTabs.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="select-review-tab"]');
          if (!btn) return;
          selectReviewTab(btn.getAttribute("data-tab-id"));
        });
      }
      if (els.reviewStage) {
        els.reviewStage.addEventListener("click", function (e) {
          const actionEl = e.target.closest("[data-action]");
          if (!actionEl) {
            // Touch-native tap-line / tap-block annotation (no hover + required)
            if (
              e.target.closest("a, button, input, textarea, .inline-note-editor, .inline-note-card")
            )
              return;
            const rowOrBlock = e.target.closest(".diff-row, .doc-block-wrap");
            if (rowOrBlock) {
              const trigger = rowOrBlock.querySelector('[data-action="start-note"]');
              if (trigger) {
                editingAnchor = {
                  tabId: trigger.getAttribute("data-tab-id"),
                  anchorKey: trigger.getAttribute("data-anchor-key"),
                  anchorLabel: trigger.getAttribute("data-anchor-label"),
                  quote: trigger.getAttribute("data-quote") || "",
                };
                renderReviewStage();
              }
            }
            return;
          }
          const action = actionEl.getAttribute("data-action");

          if (action === "retry-delegation-detail") {
            const did = actionEl.getAttribute("data-delegation-id") || getReviewSheetDelegationId();
            if (did) loadDelegationDetail(did, false);
            return;
          }

          if (action === "start-note") {
            editingAnchor = {
              tabId: actionEl.getAttribute("data-tab-id"),
              anchorKey: actionEl.getAttribute("data-anchor-key"),
              anchorLabel: actionEl.getAttribute("data-anchor-label"),
              quote: actionEl.getAttribute("data-quote") || "",
            };
            renderReviewStage();
            return;
          }
          if (action === "edit-note") {
            if (e.target.closest('[data-action="delete-note"]')) return;
            const noteId = actionEl.getAttribute("data-note-id");
            const note = store.reviewNotes.find(function (n) {
              return n.id === noteId;
            });
            if (note) {
              editingAnchor = {
                noteId: note.id,
                tabId: note.tabId,
                anchorKey: note.anchorKey,
                anchorLabel: note.anchorLabel,
                quote: note.quote,
              };
              renderReviewStage();
            }
            return;
          }
          if (action === "delete-note") {
            e.stopPropagation();
            deleteReviewNote(actionEl.getAttribute("data-note-id"));
            return;
          }
          if (action === "cancel-inline-note") {
            editingAnchor = null;
            renderReviewStage();
            return;
          }
          if (action === "save-inline-note") {
            saveInlineNote();
            return;
          }
        });
        els.reviewStage.addEventListener("keydown", function (e) {
          if (e.target && e.target.id === "inlineNoteTextarea") {
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              saveInlineNote();
            }
          }
        });
      }

      if (els.sideChatMenuItem) {
        els.sideChatMenuItem.addEventListener("click", function () {
          closeMenus();
          openSideChatDrawer();
        });
      }
      if (els.sideChatToggleBtn) {
        els.sideChatToggleBtn.addEventListener("click", function () {
          toggleSideChatDrawer();
        });
      }
      if (els.sideChatPicker) {
        els.sideChatPicker.addEventListener("change", function () {
          if (!els.sideChatPicker.value && store.sideChatDrafts.has("")) {
            store.activeSideChatId = "";
            renderSideChatDrawer();
            return;
          }
          const chat = store.sideChats.get(els.sideChatPicker.value);
          if (!chat || chat.state === "grace") return;
          store.activeSideChatId = chat.id;
          renderSideChatDrawer();
        });
      }
      if (els.sideChatHideBtn) {
        els.sideChatHideBtn.addEventListener("click", function () {
          setSideChatDrawerOpen(false);
        });
      }
      bindSideMenu(els.sideChatNewBtn, els.sideChatNewMenu);
      bindSideMenu(els.sideChatActionsBtn, els.sideChatActionsMenu);
      els.sideChatModeForkBtn?.addEventListener("click", () => startFreshSideChat("fork"));
      els.sideChatModeBlankBtn?.addEventListener("click", () => startFreshSideChat("blank"));
      if (els.sideChatEscalateBtn) {
        els.sideChatEscalateBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active) return;
          sendOp({ op: "side_chat_escalate", side_chat_id: active.id });
        });
      }
      if (els.sideChatCloseBtn) {
        els.sideChatCloseBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active) return;
          sendOp({ op: "side_chat_close", side_chat_id: active.id });
        });
      }
      if (els.sideChatEraseBtn) {
        els.sideChatEraseBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active) return;
          sendOp({ op: "side_chat_erase", side_chat_id: active.id });
        });
      }
      if (els.sideChatCopyBtn) {
        els.sideChatCopyBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active) return;
          const lastAssistant = active.entries
            .slice()
            .reverse()
            .find(function (e) {
              return e.role === "assistant";
            });
          const text = lastAssistant
            ? lastAssistant.text
            : active.entries
                .map(function (e) {
                  return e.text;
                })
                .join("\n\n");
          if (
            text &&
            win.navigator &&
            win.navigator.clipboard &&
            typeof win.navigator.clipboard.writeText === "function"
          ) {
            win.navigator.clipboard
              .writeText(text)
              .then(function () {
                showToast("Copied side chat reply");
              })
              .catch(function () {
                showToast("Copy unavailable");
              });
          } else if (text) {
            showToast("Copied side chat reply");
          }
        });
      }
      if (els.sideChatPromoteBtn) {
        els.sideChatPromoteBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active || active.state === "frozen") return;
          sendOp({ op: "side_chat_promote", side_chat_id: active.id, submit_to_main: false });
        });
      }
      if (els.sideChatSendBtn) {
        els.sideChatSendBtn.addEventListener("click", submitSideChatInput);
      }
      if (els.sideChatStopBtn) {
        els.sideChatStopBtn.addEventListener("click", function () {
          const active = getActiveSideChat(store);
          if (!active) return;
          sendOp({ op: "side_chat_cancel", side_chat_id: active.id });
        });
      }
      if (els.sideChatInput) {
        els.sideChatInput.addEventListener("input", function () {
          store.sideChatDrafts.set(getActiveSideChat(store)?.id || "", els.sideChatInput.value);
          if (els.sideChatSendBtn) {
            const active = getActiveSideChat(store);
            els.sideChatSendBtn.disabled =
              Boolean(active && active.state === "frozen") ||
              els.sideChatInput.value.trim().length === 0;
          }
        });
        els.sideChatInput.addEventListener("keydown", function (e) {
          if (e.key === "Enter" && !e.shiftKey) {
            e.preventDefault();
            submitSideChatInput();
          }
        });
      }
      if (els.selectionSideAskBtn) {
        els.selectionSideAskBtn.addEventListener("mousedown", function (e) {
          e.preventDefault();
        });
        els.selectionSideAskBtn.addEventListener("click", function () {
          const quote = selectedStreamQuote;
          hideSelectionSidePop();
          if (!quote) return;
          const prefix = "Regarding:\n> " + quote.replace(/\n/g, "\n> ") + "\n\n";
          store.sideChatDrafts.set(getActiveSideChat(store)?.id || "", prefix);
          openSideChatDrawer();
          if (els.sideChatInput) {
            els.sideChatInput.value = prefix;
            if (typeof els.sideChatInput.setSelectionRange === "function") {
              els.sideChatInput.setSelectionRange(prefix.length, prefix.length);
            }
            if (typeof els.sideChatInput.focus === "function") els.sideChatInput.focus();
          }
          renderSideChatDrawer();
        });
      }
      if (els.stream) {
        els.stream.addEventListener("mouseup", function () {
          win.setTimeout(updateSelectionSidePop, 0);
        });
        els.stream.addEventListener("scroll", hideSelectionSidePop);
      }

      doc.addEventListener("keydown", function (e) {
        const mod = e.metaKey || e.ctrlKey;
        if (
          bottomScroll.active &&
          !mod &&
          !e.altKey &&
          (e.key === "ArrowUp" ||
            e.key === "PageUp" ||
            e.key === "Home" ||
            (e.key === " " && e.shiftKey))
        ) {
          const keyTag =
            doc.activeElement && doc.activeElement.tagName
              ? doc.activeElement.tagName.toLowerCase()
              : "";
          const keyEditable =
            keyTag === "input" ||
            keyTag === "textarea" ||
            keyTag === "select" ||
            (doc.activeElement &&
              doc.activeElement.getAttribute &&
              doc.activeElement.getAttribute("contenteditable") === "true");
          if (!keyEditable) {
            cancelBottomScroll({ userInitiated: true });
          }
        }
        if (mod && e.shiftKey && e.key.toLowerCase() === "a") {
          e.preventDefault();
          if (activityDrawerOpen) closeActivityDrawer();
          else openActivityDrawer("activity");
          return;
        }
        if (mod && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "b") {
          e.preventDefault();
          toggleRail();
          return;
        }
        if (mod && !e.shiftKey && !e.altKey && e.key === BACKTICK) {
          e.preventDefault();
          toggleRightDock("terminal");
          return;
        }
        if (mod && (e.key === ";" || e.code === "Semicolon")) {
          e.preventDefault();
          toggleSideChatDrawer();
          return;
        }
        if (mod && e.shiftKey && !e.altKey) {
          const pressedKey = String(e.key || "").toLowerCase();
          for (let i = 0; i < dockLenses.length; i++) {
            const ps = dockLenses[i].parsedShortcut;
            if (ps && ps.shift && !ps.alt && ps.key === pressedKey) {
              e.preventDefault();
              toggleRightDock(dockLenses[i].id);
              return;
            }
          }
        }
        if ((mod && e.key.toLowerCase() === "k") || (e.ctrlKey && e.key.toLowerCase() === "t")) {
          e.preventDefault();
          if (els.workBackdrop && els.workBackdrop.classList.contains("open")) {
            closeWorkModal();
          } else {
            openWorkModal();
          }
          return;
        }
        if (e.key === "/" && !mod && !e.altKey) {
          const activeTag =
            doc.activeElement && doc.activeElement.tagName
              ? doc.activeElement.tagName.toLowerCase()
              : "";
          const isEditable =
            activeTag === "input" ||
            activeTag === "textarea" ||
            activeTag === "select" ||
            (doc.activeElement &&
              doc.activeElement.getAttribute &&
              doc.activeElement.getAttribute("contenteditable") === "true");
          if (!isEditable && els.railSearchInput) {
            e.preventDefault();
            if (els.app && els.app.classList.contains("rail-collapsed")) {
              toggleRail(false, { skipFocus: true });
            }
            if (typeof els.railSearchInput.focus === "function") els.railSearchInput.focus();
            if (typeof els.railSearchInput.select === "function") els.railSearchInput.select();
            return;
          }
        }
        if (e.key === "Escape") {
          if (overlayStack.handleEscape(e)) {
            return;
          }
          if (
            store.activeThread.type === "assistant" &&
            store.turn.busy &&
            doc.activeElement !== els.composerInput
          ) {
            sendOp({ op: "cancel_turn", client_id: store.clientId });
            showToast("Stopping turn…");
          }
        }
      });
    }

    function registerServiceWorker() {
      if (win.navigator && "serviceWorker" in win.navigator) {
        win.navigator.serviceWorker.register("/sw.js").catch(function () {});
      }
    }

    function boot() {
      initTheme();
      initLayoutPreference();
      initRailGroupPreference();
      initInlineWorkStepsPreference();
      desktopRailCollapsed = currentRoute.kind === "work";
      if (win.innerWidth < MOBILE_BREAKPOINT || desktopRailCollapsed) {
        toggleRail(true, { skipFocus: true });
      } else {
        syncRailInertState();
      }
      if (win.visualViewport && typeof win.visualViewport.addEventListener === "function") {
        win.visualViewport.addEventListener("resize", function () {
          scheduleMobileViewportSync({ keepBottom: true });
        });
        win.visualViewport.addEventListener("scroll", function () {
          scheduleMobileViewportSync();
        });
      }
      if (typeof win.addEventListener === "function") {
        win.addEventListener("resize", function () {
          refreshMenuShortcuts();
          const mobile = win.innerWidth < MOBILE_BREAKPOINT;
          if (mobile !== mobileLayout) {
            if (mobile && dockOpen && store.sideChatOpen)
              setSideChatDrawerOpen(false, { skipFocus: true });
            if (mobile) desktopRailCollapsed = els.app.classList.contains("rail-collapsed");
            mobileLayout = mobile;
            toggleRail(mobile || desktopRailCollapsed, { skipFocus: true });
            if (streamPinnedToBottom && store.activeThread.type === "assistant")
              scrollToBottom(false);
          }
          applyRailWidth(railWidth, false);
          if (dockOpen) {
            const nextW = dockTheater
              ? getExpandedDockWidthPx(win.innerWidth, getActiveRailWidth())
              : dockWidth;
            applyDockWidth(nextW, false);
          }
          scheduleMobileViewportSync({ keepBottom: mobileComposerFocused });
          renderNeedsYouStrip();
          if (els.toast && els.toast.classList.contains("show")) syncToastPosition();
        });
        win.addEventListener("offline", function () {
          if (!signedOut) {
            handleOffline();
          }
        });
        win.addEventListener("online", function () {
          if (!signedOut && (store.connection !== "connected" || !ws || ws.readyState !== 1)) {
            store.reconnectAttempt = 0;
            probeAuthAndReconnect();
          }
        });
      }
      if (doc && typeof doc.addEventListener === "function") {
        doc.addEventListener("visibilitychange", function () {
          if (doc.visibilityState === "hidden" && receivedSnapshot && !awayWork)
            awayWork = store.work;
          if (doc.visibilityState === "visible" && !signedOut) {
            if (store.connection === "connected") {
              showReturnSummary();
              const socketBroken = Boolean(
                !ws || (typeof ws.readyState === "number" && ws.readyState !== 1)
              );
              if (isPongStale(Date.now()) || socketBroken) {
                closeSocket(false);
                resetConnectionBackoff();
                probeAuthAndReconnect();
              } else {
                sendOp({ op: "ping" });
              }
            } else {
              resetConnectionBackoff();
              probeAuthAndReconnect();
            }
          }
        });
      }
      const initialHashToken = extractAndClearHashToken(win);
      bindEvents();
      reconcileRoute();
      syncMobileViewportState();
      renderAll({ forceRebuild: true });
      registerServiceWorker();
      checkAuthAndBoot(initialHashToken);
    }

    return {
      store: store,
      boot: boot,
      bindEvents: bindEvents,
      handleIncomingEvent: handleIncomingEvent,
      selectAssistantThread: selectAssistantThread,
      openWorkDashboard: openWorkDashboard,
      renderWorkDashboard: renderWorkDashboard,
      renderAssistantStream: renderAssistantStream,
      renderFailedQueueDock: renderFailedQueueDock,
      patchEntryDom: patchEntryDom,
      openDelegationThread: openDelegationThread,
      renderRail: renderRail,
      fetchArtifacts: fetchArtifacts,
      loadInstalledSkills: loadInstalledSkills,
      openArtifactDrawer: openArtifactDrawer,
      closeArtifactDrawer: closeArtifactDrawer,
      openClusterSheet: openClusterSheet,
      closeClusterSheet: closeClusterSheet,
      togglePinRailKey: togglePinRailKey,
      toggleArchiveRailKey: toggleArchiveRailKey,
      loadDelegationDetail: loadDelegationDetail,
      loadEarlierTranscript: loadEarlierTranscript,
      loadEarlierDelegationEvents: loadEarlierDelegationEvents,
      submitComposerMessage: submitComposerMessage,
      retryFailedSubmission: retryFailedSubmission,
      openReviewSheet: openReviewSheet,
      openDelegationReview: openDelegationReview,
      closeReviewSheet: closeReviewSheet,
      selectReviewTab: selectReviewTab,
      router: router,
      getCurrentRoute: function () {
        return currentRoute;
      },
      getCurrentUrl: function () {
        return router.getUrl();
      },
      probeAuthAndReconnect: probeAuthAndReconnect,
      showToast: showToast,
      openActivityDrawer: openActivityDrawer,
      closeActivityDrawer: closeActivityDrawer,
      toggleInlineWorkSteps: toggleInlineWorkSteps,
      clearAwayChanges: clearAwayChanges,
      threadScrollState: threadScrollState,
      scrollToBottom: scrollToBottom,
      isNearBottom: isNearBottom,
      getScrollState: function () {
        return {
          pinnedToBottom: streamPinnedToBottom,
          bottomScrollActive: bottomScroll.active,
          bottomScrollMode: bottomScroll.mode,
        };
      },
      getAde: function () {
        return ade;
      },
      registerRightDockLens: registerRightDockLens,
      unregisterRightDockLens: unregisterRightDockLens,
      getRightDockLenses: getRightDockLenses,
      openRightDock: openRightDock,
      closeRightDock: closeRightDock,
      toggleRightDock: toggleRightDock,
      toggleDockTheater: toggleDockTheater,
      openDockFile: openDockFile,
      setRightDockLensBadge: setRightDockLensBadge,
      getRightDockState: getRightDockState,
      getRailWidth: function () {
        return railWidth;
      },
      applyRailWidth: applyRailWidth,
      applyDockWidth: applyDockWidth,
      resetDockWidthToDefault: resetDockWidthToDefault,
      fetchPrototypes: fetchPrototypes,
      openPrototypeViewer: openPrototypeViewer,
      setBrowserStreamMode: setBrowserStreamMode,
      getBrowserState: function () {
        return {
          open: browserState.open,
          streamMode: browserState.streamMode,
          realStreamUrl: browserState.realStreamUrl,
          activeSession: browserState.activeSession,
          activeUrl: browserState.activeUrl,
          picking: browserState.picking,
          humanControl: browserState.humanControl,
          wsStatus: browserState.wsStatus,
          lastFrameSeq: browserState.lastFrameSeq,
          hasReconnectTimer: Boolean(browserState.reconnectTimer),
          hasViewportSyncTimer: Boolean(browserState.viewportSyncTimer),
          bookmarksOpen: browserState.bookmarksOpen,
          streamMenuOpen: browserState.streamMenuOpen,
        };
      },
      connectBrowserStream: connectBrowserStream,
      paintBrowserFrameToCanvas: paintBrowserFrameToCanvas,
      unmountBrowserLens: unmountBrowserLens,
      getConnectionFsmState: function () {
        return {
          tag: connFsm.tag,
          gen: connFsm.gen,
          attempt: connFsm.attempt,
          lastPongMs: connFsm.lastPongMs,
          signedOut: signedOut,
          hasReconnectCountdown: Boolean(reconnectCountdownTimer),
          hasTimer: Boolean(connFsm.timer || reconnectTimer || authProbeTimer),
        };
      },
      checkPongWatchdog: checkPongWatchdog,
      getOpenOverlays: function () {
        return overlayStack.getOpenLayers();
      },
      setBrowserOverlayFlagsForTest: function (flags) {
        if (!flags) return;
        if ("bookmarksOpen" in flags) browserState.bookmarksOpen = Boolean(flags.bookmarksOpen);
        if ("streamMenuOpen" in flags) browserState.streamMenuOpen = Boolean(flags.streamMenuOpen);
        if ("picking" in flags) browserState.picking = Boolean(flags.picking);
        if ("activeSession" in flags)
          browserState.activeSession = String(flags.activeSession || "");
        if ("open" in flags) browserState.open = Boolean(flags.open);
      },
      setModelPickerOpenForTest: function (open) {
        modelPickerOpen = Boolean(open);
      },
      setSelectionSideQuoteForTest: function (quote) {
        selectedStreamQuote = String(quote || "");
        if (els.selectionSideAskBtn) {
          els.selectionSideAskBtn.classList.toggle("hidden", !selectedStreamQuote);
        }
      },
      getArtifactCacheForTest: function () {
        return artifactContentCache;
      },
      getDockFilesStateForTest: function () {
        return {
          currentFile: dockFilesState.currentFile,
          error: dockFilesState.error,
          loadingFile: dockFilesState.loadingFile,
        };
      },
      getDockWidthForTest: function () {
        return {
          dockOpen: dockOpen,
          dockTheater: dockTheater,
          dockWidth: dockWidth,
          dockPreTheaterWidth: dockPreTheaterWidth,
        };
      },
      closeSocketForTest: closeSocket,
      scheduleReconnectForTest: scheduleReconnect,
      openSideChatDrawer: openSideChatDrawer,
      toggleSideChatDrawer: toggleSideChatDrawer,
      setSideChatDrawerOpen: setSideChatDrawerOpen,
      _setSocketForTest: function (sock) {
        ws = sock;
      },
      _getReviewStateForTest: function () {
        return {
          open: isReviewSheetOpen(),
          loading: isReviewSheetLoading(),
          delegationId: getReviewSheetDelegationId(),
          activeTabId: getActiveReviewTabId(),
          tabs: reviewTabs.slice(),
        };
      },
    };
  }

  /* =====================================================================
   * MODULE EXPORTS (FOR NODE TEST HARNESS) OR BROWSER AUTO-BOOT
   * ===================================================================== */
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {
      escapeHtml: escapeHtml,
      formatBytes: formatBytes,
      isSafeUploadUrl: isSafeUploadUrl,
      sanitizeUrl: sanitizeUrl,
      parseFileLinkUrl: parseFileLinkUrl,
      parseDockShortcut: parseDockShortcut,
      parseUnifiedDiffPatch: parseUnifiedDiffPatch,
      buildSplitDiffPairs: buildSplitDiffPairs,
      extractAndClearHashToken: extractAndClearHashToken,
      normalizeLayoutMode: normalizeLayoutMode,
      normalizeLayoutOverride: normalizeLayoutOverride,
      getEffectiveLayoutMode: getEffectiveLayoutMode,
      setLayoutOverride: setLayoutOverride,
      normalizeToolReasoningMode: normalizeToolReasoningMode,
      normalizeReasoningLead: normalizeReasoningLead,
      toolCardGlyph: toolCardGlyph,
      parseInlineNodes: parseInlineNodes,
      shapeParagraphClauses: shapeParagraphClauses,
      splitTableRowCells: splitTableRowCells,
      renderMarkdown: renderMarkdown,
      renderInlineMarkdown: renderInlineMarkdown,
      measureVisibleWidth: measureVisibleWidth,
      parseGfmTableAlignments: parseGfmTableAlignments,
      renderMarkdownBlocks: renderMarkdownBlocks,
      patchStreamingMarkdownContainer: patchStreamingMarkdownContainer,
      formatToolReasoningBodyHtml: formatToolReasoningBodyHtml,
      isJobCancelled: isJobCancelled,
      jobDisplayState: jobDisplayState,
      stateLabel: stateLabel,
      isWorktreeSlug: isWorktreeSlug,
      humanizeJobTitle: humanizeJobTitle,
      humanizeProgressText: humanizeProgressText,
      parseBoxDrawingCard: parseBoxDrawingCard,
      parseSimplexStatsText: parseSimplexStatsText,
      renderNativeStatsCardHtml: renderNativeStatsCardHtml,
      renderAnsiTerminalHtml: renderAnsiTerminalHtml,
      parseInlineBrowserCardToken: parseInlineBrowserCardToken,
      renderInlineBrowserCardHtml: renderInlineBrowserCardHtml,
      formatOmniboxDisplayParts: formatOmniboxDisplayParts,
      buildBrowserMouseMessage: buildBrowserMouseMessage,
      buildBrowserKeyboardMessage: buildBrowserKeyboardMessage,
      browserWsUrlForSession: browserWsUrlForSession,
      clampRailWidthPx: clampRailWidthPx,
      getMaxDockWidthPx: getMaxDockWidthPx,
      clampDockWidthPx: clampDockWidthPx,
      getDefaultDockWidthForLens: getDefaultDockWidthForLens,
      getExpandedDockWidthPx: getExpandedDockWidthPx,
      isValidRealBrowserStreamUrl: isValidRealBrowserStreamUrl,
      groupCalmStreamTurns: groupCalmStreamTurns,
      normalizeSpaces: normalizeSpaces,
      resolveJobSpaceSlug: resolveJobSpaceSlug,
      groupWorkBySpaces: groupWorkBySpaces,
      normalizeRailKey: normalizeRailKey,
      humanizeArtifactTitle: humanizeArtifactTitle,
      normalizeArtifactsList: normalizeArtifactsList,
      stripRawIdsAndNoise: stripRawIdsAndNoise,
      extractSwarmClusterInfo: extractSwarmClusterInfo,
      humanizeDelegationTitle: humanizeDelegationTitle,
      buildSidebarClusters: buildSidebarClusters,
      buildSidebarModel: buildSidebarModel,
      parseWorkDashboardQuery: parseWorkDashboardQuery,
      filterWorkDashboardJobs: filterWorkDashboardJobs,
      isFoldableCompletedToolEntry: isFoldableCompletedToolEntry,
      buildStreamSegments: buildStreamSegments,
      buildSkillSlashItem: buildSkillSlashItem,
      scoreSkillMatch: scoreSkillMatch,
      matchSlashCommands: matchSlashCommands,
      prependTranscriptPage: prependTranscriptPage,
      compareJobsNewestFirst: compareJobsNewestFirst,
      compareActiveJobs: compareActiveJobs,
      normalizeWork: normalizeWork,
      normalizeEntryRole: normalizeEntryRole,
      formatSystemEventText: formatSystemEventText,
      normalizeDelegationDetail: normalizeDelegationDetail,
      mergeWorkSummaryAndDetail: mergeWorkSummaryAndDetail,
      mergeDelegationEvents: mergeDelegationEvents,
      mergeDelegationDetail: mergeDelegationDetail,
      createStore: createStore,
      setLocalDraft: setLocalDraft,
      markDraftSent: markDraftSent,
      approvalRevisionKey: approvalRevisionKey,
      setApprovalNoteDraft: setApprovalNoteDraft,
      getApprovalNoteDraft: getApprovalNoteDraft,
      clearApprovalNoteDraft: clearApprovalNoteDraft,
      applyServerEvent: applyServerEvent,
      buildReviewTabsForDelegation: buildReviewTabsForDelegation,
      formatReviewNotesBlock: formatReviewNotesBlock,
      parseBtwCommand: parseBtwCommand,
      normalizeSideChat: normalizeSideChat,
      getActiveSideChat: getActiveSideChat,
      DRAFT_DEBOUNCE_MS: DRAFT_DEBOUNCE_MS,
      PONG_TIMEOUT_MS: PONG_TIMEOUT_MS,
      deriveDraftSyncState: deriveDraftSyncState,
      createOverlayStack: createOverlayStack,
      Router: Router,
      createApp: createApp,
    };
  } else if (typeof window !== "undefined" && typeof document !== "undefined") {
    const app = createApp(window, document);
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", app.boot);
    } else {
      app.boot();
    }
  }
})();
