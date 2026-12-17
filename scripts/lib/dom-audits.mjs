#!/usr/bin/env node

function factoryInitFn() {
  if (window.__factoryInstalled) return;
  window.__factoryInstalled = true;
  window.__factoryErrors = [];
  window.__factoryConsoleErrors = [];
  window.__factoryWsList = [];
  window.__factoryLatestWs = null;

  window.addEventListener("error", function (ev) {
    window.__factoryErrors.push({
      kind: "error",
      message: String(ev && ev.message ? ev.message : "window error"),
      filename: ev && ev.filename ? String(ev.filename) : "",
      lineno: ev && ev.lineno ? Number(ev.lineno) : 0,
    });
  });

  window.addEventListener("unhandledrejection", function (ev) {
    const reason = ev && ev.reason;
    window.__factoryErrors.push({
      kind: "unhandledrejection",
      message: String(reason && reason.message ? reason.message : reason || "unhandled rejection"),
    });
  });

  const origConsoleError = console.error.bind(console);
  console.error = function (...args) {
    const parts = [];
    for (let i = 0; i < args.length; i++) {
      try {
        parts.push(typeof args[i] === "string" ? args[i] : JSON.stringify(args[i]));
      } catch (_err) {
        parts.push(String(args[i]));
      }
    }
    window.__factoryConsoleErrors.push(parts.join(" "));
    return origConsoleError.apply(console, args);
  };

  const NativeWS = window.WebSocket;
  if (typeof NativeWS === "function") {
    const WrappedWS = function (url, protocols) {
      const ws = protocols !== undefined ? new NativeWS(url, protocols) : new NativeWS(url);
      window.__factoryWsList.push(ws);
      window.__factoryLatestWs = ws;
      return ws;
    };
    WrappedWS.CONNECTING = NativeWS.CONNECTING;
    WrappedWS.OPEN = NativeWS.OPEN;
    WrappedWS.CLOSING = NativeWS.CLOSING;
    WrappedWS.CLOSED = NativeWS.CLOSED;
    WrappedWS.prototype = NativeWS.prototype;
    window.WebSocket = WrappedWS;
  }
}

export const FACTORY_INIT_SCRIPT = "(" + factoryInitFn.toString() + ")();\n";

function viewportAuditFn(viewportName, expectRailVisible) {
  const innerWidth = window.innerWidth;
  const innerHeight = window.innerHeight;
  const docScrollWidth = document.documentElement.scrollWidth;
  const bodyScrollWidth = document.body ? document.body.scrollWidth : 0;
  const overflowPx = Math.max(docScrollWidth, bodyScrollWidth) - innerWidth;

  function isTrulyVisible(el) {
    if (!el || !el.isConnected) return false;
    const rect = el.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) return false;
    let cur = el;
    while (cur && cur.nodeType === 1) {
      const st = getComputedStyle(cur);
      if (st.display === "none" || st.visibility === "hidden" || parseFloat(st.opacity) < 0.05) {
        return false;
      }
      cur = cur.parentElement;
    }
    return true;
  }

  function roundRect(r) {
    return {
      left: Number(r.left.toFixed(2)),
      top: Number(r.top.toFixed(2)),
      right: Number(r.right.toFixed(2)),
      bottom: Number(r.bottom.toFixed(2)),
      width: Number(r.width.toFixed(2)),
      height: Number(r.height.toFixed(2)),
    };
  }

  function describeEl(el) {
    const id = el.id ? "#" + el.id : "";
    const cls =
      typeof el.className === "string" && el.className.trim()
        ? "." + el.className.trim().split(/\s+/).slice(0, 2).join(".")
        : "";
    return el.tagName.toLowerCase() + id + cls;
  }

  const coreSelectors = {
    header: ".header",
    headerTitle: "#headerTitle",
    stream: "#stream",
    composerDock: "#composerDock",
    composerInput: "#composerInput",
    sendBtn: "#sendBtn",
  };
  if (expectRailVisible) {
    coreSelectors.rail = "#rail";
    coreSelectors.statusIndicator = "#railConnStatus";
  }

  const coreElements = {};
  const missingCoreElements = [];
  for (const [key, sel] of Object.entries(coreSelectors)) {
    const el = document.querySelector(sel);
    const vis = isTrulyVisible(el);
    const rect = el ? roundRect(el.getBoundingClientRect()) : null;
    coreElements[key] = { selector: sel, visible: vis, rect };
    if (!vis) {
      missingCoreElements.push({ key, selector: sel, rect });
    }
  }
  const ambientPillEl = document.querySelector("#ambientPill");
  const returnBarEl = document.querySelector("#returnBar");
  const rightDockEl = document.querySelector("#rightDock");
  const railEl = document.querySelector("#rail");
  const railStatusText = (document.querySelector("#railStatusLabel")?.textContent || "").trim();
  const rightDockWidth = rightDockEl ? Math.round(rightDockEl.getBoundingClientRect().width) : -1;
  // biome-ignore lint/performance/useDomNodeTextContent: intentionally inspects visible rendered text
  const railVisibleText = railEl ? railEl.innerText || railEl.textContent || "" : "";
  const rawIdsInRail = (railVisibleText.match(/\bdlg_\d+\b|(?:^|[\s(·])#\d+\b/g) || [])
    .map((s) => s.trim())
    .slice(0, 10);
  const calmUxInvariants = {
    ambientPillExists: Boolean(ambientPillEl),
    returnBarDeleted: !returnBarEl,
    rightDockCollapsedByDefault: Boolean(
      rightDockEl && rightDockEl.getAttribute("aria-hidden") === "true" && rightDockWidth <= 1
    ),
    rightDockWidth,
    rawIdsInRail,
    passed:
      Boolean(ambientPillEl) &&
      !returnBarEl &&
      rawIdsInRail.length === 0 &&
      Boolean(rightDockEl && rightDockWidth <= 1),
  };
  coreElements.connectionState = {
    ambientPillExists: Boolean(ambientPillEl),
    railStatusText,
  };
  if (!ambientPillEl || railStatusText !== "Connected") {
    missingCoreElements.push({
      key: "connectionState",
      selector: "#ambientPill/#railStatusLabel",
      railStatusText,
    });
  }

  const containers = [
    { name: "header", el: document.querySelector(".header") },
    { name: "composerDock", el: document.querySelector("#composerDock") },
  ];
  const interactiveSel =
    "button, input:not([type=hidden]), textarea, select, a[href], [role=button], [tabindex='0']";

  const clippedControls = [];
  const overlappingPairs = [];
  const unnamedControls = [];

  for (const c of containers) {
    if (!c.el || !isTrulyVisible(c.el)) continue;
    const items = [];
    for (const el of c.el.querySelectorAll(interactiveSel)) {
      if (!isTrulyVisible(el)) continue;
      if (
        el.closest(
          ".menu-popover:not(.open), .model-picker-popover.hidden, .slash-menu.hidden, .attached-notes-tray:not(.has-notes)"
        )
      ) {
        continue;
      }
      const st = getComputedStyle(el);
      if (st.pointerEvents === "none") continue;
      const rect = el.getBoundingClientRect();
      items.push({ el, desc: describeEl(el), rect });

      if (
        rect.left < -1 ||
        rect.right > innerWidth + 1 ||
        rect.top < -1 ||
        rect.bottom > innerHeight + 1
      ) {
        clippedControls.push({
          container: c.name,
          element: describeEl(el),
          rect: roundRect(rect),
          viewport: { innerWidth, innerHeight },
        });
      }

      const ariaLabel = (el.getAttribute("aria-label") || "").trim();
      const ariaLabelledBy = (el.getAttribute("aria-labelledby") || "").trim();
      const title = (el.getAttribute("title") || "").trim();
      const text = (el.textContent || "").trim();
      let labelText = "";
      if (el.id) {
        const lbl = document.querySelector('label[for="' + el.id + '"]');
        if (lbl) labelText = (lbl.textContent || "").trim();
      }
      if (!ariaLabel && !ariaLabelledBy && !title && !text && !labelText) {
        unnamedControls.push({ container: c.name, element: describeEl(el) });
      }
    }

    for (let i = 0; i < items.length; i++) {
      for (let j = i + 1; j < items.length; j++) {
        const a = items[i];
        const b = items[j];
        if (a.el.contains(b.el) || b.el.contains(a.el)) continue;
        const ow = Math.min(a.rect.right, b.rect.right) - Math.max(a.rect.left, b.rect.left);
        const oh = Math.min(a.rect.bottom, b.rect.bottom) - Math.max(a.rect.top, b.rect.top);
        if (ow > 1 && oh > 1) {
          overlappingPairs.push({
            container: c.name,
            a: a.desc,
            b: b.desc,
            overlapPx: { width: Number(ow.toFixed(2)), height: Number(oh.toFixed(2)) },
            rectA: roundRect(a.rect),
            rectB: roundRect(b.rect),
          });
        }
      }
    }
  }

  const headingLevels = [];
  const headingSkips = [];
  for (const h of document.querySelectorAll("h1, h2, h3, h4, h5, h6")) {
    if (!isTrulyVisible(h)) continue;
    const lvl = Number(h.tagName.slice(1));
    if (headingLevels.length > 0 && lvl > headingLevels[headingLevels.length - 1] + 1) {
      headingSkips.push({
        from: headingLevels[headingLevels.length - 1],
        to: lvl,
        text: (h.textContent || "").trim().slice(0, 40),
      });
    }
    headingLevels.push(lvl);
  }

  function parseRgba(cssColor) {
    if (!cssColor || cssColor === "transparent") return [0, 0, 0, 0];
    const m = cssColor.match(
      /rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:\s*[,/]\s*([\d.]+))?\s*\)/i
    );
    if (!m) return null;
    return [Number(m[1]), Number(m[2]), Number(m[3]), m[4] !== undefined ? Number(m[4]) : 1];
  }

  function composite(fg, bg) {
    const a = fg[3];
    const outA = a + bg[3] * (1 - a);
    if (outA <= 0) return [0, 0, 0, 0];
    return [
      (fg[0] * a + bg[0] * bg[3] * (1 - a)) / outA,
      (fg[1] * a + bg[1] * bg[3] * (1 - a)) / outA,
      (fg[2] * a + bg[2] * bg[3] * (1 - a)) / outA,
      outA,
    ];
  }

  function effectiveBg(el) {
    const layers = [];
    let cur = el;
    while (cur && cur.nodeType === 1) {
      const c = parseRgba(getComputedStyle(cur).backgroundColor);
      if (c && c[3] > 0) layers.push(c);
      cur = cur.parentElement;
    }
    const rootBg = parseRgba(getComputedStyle(document.documentElement).backgroundColor);
    let acc = rootBg && rootBg[3] > 0 ? rootBg : [14, 16, 19, 1];
    for (let i = layers.length - 1; i >= 0; i--) {
      acc = composite(layers[i], acc);
    }
    return acc;
  }

  function luminance(rgb) {
    const chan = rgb.slice(0, 3).map(function (v) {
      const s = v / 255;
      return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * chan[0] + 0.7152 * chan[1] + 0.0722 * chan[2];
  }

  function contrastRatio(fg, bg) {
    const fgComp = composite(fg, bg);
    const l1 = luminance(fgComp);
    const l2 = luminance(bg);
    return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
  }

  const contrastSamples = [];
  const seriousContrastFailures = [];
  const textEls = document.querySelectorAll(
    "button, a, p, h1, h2, h3, label, .header-title, .rail-row-title, .auth-subtitle, .auth-brand-name, .model-pill"
  );
  for (const el of textEls) {
    if (!isTrulyVisible(el)) continue;
    if (el.getAttribute("aria-hidden") === "true" || el.classList.contains("sr-only")) continue;
    if (
      el.closest(
        ".menu-popover:not(.open), .model-picker-popover.hidden, .attached-notes-tray:not(.has-notes), .hidden"
      )
    )
      continue;
    const directText = (el.textContent || "").trim();
    if (!directText || !/[A-Za-z0-9]/.test(directText)) continue;
    const st = getComputedStyle(el);
    if (parseFloat(st.opacity) < 0.5) continue;
    const fg = parseRgba(st.color);
    if (!fg) continue;
    const bg = effectiveBg(el);
    const ratio = Number(contrastRatio(fg, bg).toFixed(2));
    const fontSize = parseFloat(st.fontSize) || 14;
    const isLarge = fontSize >= 18 || (fontSize >= 14 && Number(st.fontWeight) >= 700);
    const minRequired = isLarge ? 3.0 : 4.5;
    contrastSamples.push({
      element: describeEl(el),
      text: directText.slice(0, 28),
      ratio,
      minRequired,
    });
    if (ratio < 3.0) {
      seriousContrastFailures.push({
        element: describeEl(el),
        text: directText.slice(0, 40),
        ratio,
        minRequired,
        color: st.color,
      });
    }
  }

  const minContrastRatio = contrastSamples.length
    ? Math.min.apply(
        null,
        contrastSamples.map(function (s) {
          return s.ratio;
        })
      )
    : null;

  return JSON.stringify({
    viewportName,
    viewport: { innerWidth, innerHeight },
    overflow: {
      docScrollWidth,
      bodyScrollWidth,
      overflowPx,
      passed: overflowPx <= 1,
    },
    coreElements,
    calmUxInvariants,
    missingCoreElements,
    clippedControls,
    overlappingPairs,
    builtInA11y: {
      unnamedControls,
      headingSkips,
      contrastCheckedCount: contrastSamples.length,
      minContrastRatio,
      seriousContrastFailures,
    },
  });
}

export function buildViewportAuditExpression(viewportName, expectRailVisible) {
  return (
    "(" +
    viewportAuditFn.toString() +
    ")(" +
    JSON.stringify(viewportName) +
    ", " +
    JSON.stringify(Boolean(expectRailVisible)) +
    ")"
  );
}

function populateScrollStreamFn() {
  const ws = window.__factoryLatestWs;
  if (!ws || typeof ws.onmessage !== "function") {
    return JSON.stringify({
      ok: false,
      reason: "No active wrapped WebSocket with onmessage handler",
    });
  }
  const entries = [];
  const now = Date.now() - 60000;
  for (let i = 1; i <= 20; i++) {
    entries.push({
      id: "factory_u_" + i,
      role: "user",
      text:
        "Factory scroll-anchor verification prompt #" +
        i +
        ": verifying long transcript rendering and reading position stability.",
      ts_ms: now + i * 1000,
    });
    entries.push({
      id: "factory_a_" + i,
      role: "assistant",
      text:
        "Factory response #" +
        i +
        "\n\nThis paragraph ensures the conversation stream exceeds viewport height so scrolling up produces a meaningful reading anchor.\n\n- Verified item A" +
        i +
        "\n- Verified item B" +
        i +
        "\n- Verified item C" +
        i,
      ts_ms: now + i * 1000 + 500,
    });
  }
  const snap = {
    type: "snapshot",
    seq: 100,
    model: "simplex-factory",
    effort: "medium",
    turn: { busy: false, phase: "idle", streaming_text: "", streaming_reasoning: "" },
    entries: entries,
    work: { needs_you: [], active: [], waiting: [], scheduled: [], recent: [], jobs: [] },
  };
  ws.onmessage({ data: JSON.stringify(snap) });
  const stream = document.getElementById("stream");
  return JSON.stringify({
    ok: true,
    wsReadyState: ws.readyState,
    entryCount: entries.length,
    scrollHeight: stream ? stream.scrollHeight : 0,
    clientHeight: stream ? stream.clientHeight : 0,
    scrollTop: stream ? stream.scrollTop : 0,
  });
}

function scrollUpFn() {
  const stream = document.getElementById("stream");
  if (!stream) return JSON.stringify({ ok: false, reason: "Missing #stream" });
  const maxScroll = Math.max(0, stream.scrollHeight - stream.clientHeight);
  const target = Math.min(220, Math.floor(maxScroll * 0.25));
  stream.scrollTop = target;
  stream.dispatchEvent(new Event("scroll"));
  return JSON.stringify({
    ok: true,
    target,
    scrollTop: stream.scrollTop,
    scrollHeight: stream.scrollHeight,
    clientHeight: stream.clientHeight,
    maxScroll,
  });
}

async function injectMalformedAndStreamFn() {
  const ws = window.__factoryLatestWs;
  const stream = document.getElementById("stream");
  if (!ws || typeof ws.onmessage !== "function" || !stream) {
    return JSON.stringify({ ok: false, reason: "Missing WebSocket or #stream" });
  }
  const anchorBefore = stream.scrollTop;
  const maxScrollBefore = Math.max(0, stream.scrollHeight - stream.clientHeight);
  const wasScrolledUp = maxScrollBefore - anchorBefore >= 200;

  const malformedPayloads = [
    '{"type":"stream_delta","delta":"truncated-json',
    "",
    "null",
    "undefined",
    "[]",
    "42",
    "{}",
    '{"type":"stream_delta","channel":42,"delta":{"nested":true}}',
    '{"type":"entry_append","entry":null}',
    '{"type":"entry_update","entry":{"id":null,"text":123}}',
    '{"type":"unknown_future_event_xyz","seq":"NaN","payload":[1,2,3]}',
    JSON.stringify({ type: "stream_delta", channel: "text", delta: "corrupt-ctrl\u0000\uFFFD" }),
  ];

  for (const payload of malformedPayloads) {
    ws.onmessage({ data: payload });
  }

  for (let c = 1; c <= 10; c++) {
    ws.onmessage({
      data: JSON.stringify({
        type: "stream_delta",
        seq: 200 + c,
        channel: "text",
        delta:
          "\nStreaming resilience chunk #" +
          c +
          " verifying that reading position stays anchored while new tokens arrive.\n",
      }),
    });
  }

  // Await at least 2 requestAnimationFrame ticks so scheduleLiveStreamPatch() -> patchLiveStreamingNodes()
  // actually executes on screen BEFORE entry_append clears store.turn.streaming_text.
  await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

  const liveHost = document.getElementById("liveStreamHost");
  const liveHostText = liveHost ? liveHost.textContent || "" : "";
  const liveStreamHostRendered = Boolean(
    liveHost && liveHostText.includes("Streaming resilience chunk #10")
  );
  const scrollTopDuringLiveStream = stream.scrollTop;
  const maxScrollDuringLiveStream = Math.max(0, stream.scrollHeight - stream.clientHeight);
  const liveStreamScrollDelta = Math.abs(scrollTopDuringLiveStream - anchorBefore);
  const liveStreamStayedAnchored =
    wasScrolledUp &&
    liveStreamScrollDelta <= 40 &&
    scrollTopDuringLiveStream < maxScrollDuringLiveStream - 150;

  ws.onmessage({
    data: JSON.stringify({
      type: "entry_append",
      seq: 250,
      entry: {
        id: "factory_streamed_final_1",
        role: "assistant",
        text: "Finalized streamed message after malformed payloads.\n\nLine 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6\nLine 7\nLine 8",
        ts_ms: Date.now(),
      },
    }),
  });

  // Await 2 rAF ticks after entry_append so finalized rendering settles before reading final anchor.
  await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

  return JSON.stringify({
    ok: true,
    malformedCount: malformedPayloads.length,
    anchorBefore,
    maxScrollBefore,
    liveStreamHostRendered,
    scrollTopDuringLiveStream,
    maxScrollDuringLiveStream,
    liveStreamScrollDelta,
    liveStreamStayedAnchored,
  });
}

function readScrollAnchorFn() {
  const stream = document.getElementById("stream");
  const jumpBtn = document.getElementById("jumpLatestBtn");
  const innerText = document.getElementById("streamInner")?.textContent || "";
  return JSON.stringify({
    scrollTop: stream ? stream.scrollTop : -1,
    scrollHeight: stream ? stream.scrollHeight : 0,
    clientHeight: stream ? stream.clientHeight : 0,
    maxScroll: stream ? Math.max(0, stream.scrollHeight - stream.clientHeight) : 0,
    jumpLatestVisible: Boolean(jumpBtn && jumpBtn.classList.contains("visible")),
    streamRenderedFinalEntry: innerText.includes(
      "Finalized streamed message after malformed payloads"
    ),
    innerTextLen: innerText.length,
  });
}

function injectCorruptSnapshotFn() {
  const ws = window.__factoryLatestWs;
  if (!ws || typeof ws.onmessage !== "function") {
    return JSON.stringify({ ok: false, reason: "Missing WebSocket" });
  }
  ws.onmessage({
    data: '{"type":"snapshot","entries":"corrupt-not-array","turn":123,"work":"bad"}',
  });
  return JSON.stringify({ ok: true });
}

export const POPULATE_SCROLL_STREAM_EXPR = "(" + populateScrollStreamFn.toString() + ")()";
export const SCROLL_UP_EXPR = "(" + scrollUpFn.toString() + ")()";
export const INJECT_MALFORMED_AND_STREAM_EXPR = "(" + injectMalformedAndStreamFn.toString() + ")()";
export const READ_SCROLL_ANCHOR_EXPR = "(" + readScrollAnchorFn.toString() + ")()";
export const INJECT_CORRUPT_SNAPSHOT_EXPR = "(" + injectCorruptSnapshotFn.toString() + ")()";
