import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { Ghostty } from "./terminal/ghostty-web.js";
import {
  detectLocalPorts,
  encodeAccessoryKey,
  extractRecentTerminalOutput,
  formatSendToChatSnippet,
  Osc8Tracker,
  parseFileReferences,
  parseUrls,
  sanitizeExternalUrl,
  stripAnsi,
} from "./terminal/terminal-utils.mjs";

const ASSETS_DIR = path.dirname(fileURLToPath(import.meta.url));
const WASM_PATH = path.join(ASSETS_DIR, "terminal", "ghostty-vt.wasm");
const BT = String.fromCharCode(96);

test("Ghostty VT WASM executes TrueColor, wide Unicode/box drawing, OSC-8, alt-screen, resize reflow, and 10k-line burst", async () => {
  const ghostty = await Ghostty.load(WASM_PATH);
  const vt = ghostty.createTerminal(80, 24, { scrollbackLimit: 10000 });
  try {
    vt.write("\x1b[38;2;0;255;136mTRUECOLOR\x1b[0m\r\n");
    vt.write("┌─日本語🚀─┐\r\n");
    vt.write("\x1b]8;;https://ghostty.org\x1b\\Ghostty\x1b]8;;\x1b\\\r\n");
    vt.update();

    const row0 = vt.getLine(0);
    assert.equal(
      row0
        .slice(0, 9)
        .map((c) => String.fromCodePoint(c.codepoint))
        .join(""),
      "TRUECOLOR"
    );
    assert.deepEqual(
      { r: row0[0].fg_r, g: row0[0].fg_g, b: row0[0].fg_b },
      { r: 0, g: 255, b: 136 }
    );

    const row1 = vt.getLine(1);
    assert.equal(String.fromCodePoint(row1[0].codepoint), "┌");
    assert.equal(row1[2].width, 2);

    const row2 = vt.getLine(2);
    assert.ok(row2[0].hyperlink_id > 0, "OSC-8 cell must have non-zero hyperlink_id");

    assert.equal(vt.isAlternateScreen(), false);
    vt.write("\x1b[?1049hVIM_ALT_SCREEN");
    vt.update();
    assert.equal(vt.isAlternateScreen(), true);
    vt.write("\x1b[?1049l");
    vt.update();
    assert.equal(vt.isAlternateScreen(), false);

    vt.resize(44, 18);
    vt.update();
    assert.deepEqual(vt.getDimensions(), { cols: 44, rows: 18 });

    const t0 = performance.now();
    let burst = "";
    for (let i = 0; i < 10000; i++) {
      burst += "line " + i + ": \x1b[38;2;59;184;138mok\x1b[0m\r\n";
    }
    vt.write(burst);
    vt.update();
    const elapsedMs = performance.now() - t0;
    assert.ok(
      elapsedMs < 1500,
      "10k-line burst should finish well under 1.5s, got " + elapsedMs.toFixed(1) + "ms"
    );
    assert.ok(
      vt.getScrollbackLength() > 500,
      "scrollback buffer should retain lines after 10k burst"
    );
  } finally {
    vt.free();
  }
});

test("detectLocalPorts strips ANSI escapes, normalizes local hosts, deduplicates, and rejects invalid ports", () => {
  const sample = [
    "  \x1b[32m➜\x1b[0m  Local:   \x1b[36mhttp://localhost:5173/dashboard\x1b[0m",
    "Listening on 0.0.0.0:8080 and https://127.0.0.1:8443/api.",
    "IPv6 ready at [::1]:3000 and [::]:4000",
    "Ignore bad: localhost:0 localhost:99999 example.com:5173",
  ].join("\n");

  const ports = detectLocalPorts(sample);
  const byPort = new Map(ports.map((p) => [p.port, p]));
  assert.equal(byPort.size, 5);
  assert.equal(byPort.get(5173).url, "http://127.0.0.1:5173/dashboard");
  assert.equal(byPort.get(8080).url, "http://127.0.0.1:8080");
  assert.equal(byPort.get(8443).url, "https://127.0.0.1:8443/api");
  assert.equal(byPort.get(3000).url, "http://127.0.0.1:3000");
  assert.equal(byPort.get(4000).url, "http://127.0.0.1:4000");
});

test("Osc8Tracker handles split chunks, ST and BEL terminators, and rejects unsafe schemes", () => {
  const tracker = new Osc8Tracker();
  tracker.feed("See \x1b]8;;https://ghost");
  tracker.feed("ty.org/docs\x1b\\Ghostty Docs\x1b]8;;\x1b\\ and ");
  tracker.feed("\x1b]8;id=2;http://127.0.0.1:5173\x07Local App\x1b]8;;\x07 ");
  tracker.feed("\x1b]8;;javascript:alert(1)\x1b\\Evil Link\x1b]8;;\x1b\\\n");

  assert.equal(tracker.resolveLabel("Ghostty Docs"), "https://ghostty.org/docs");
  assert.equal(tracker.resolveLabel("Local App"), "http://127.0.0.1:5173/");
  assert.equal(tracker.resolveLabel("Evil Link"), null);

  const matches = tracker.findMatchesInLine("See Ghostty Docs and Local App here");
  assert.equal(matches.length, 2);
  assert.equal(matches[0].text, "Ghostty Docs");
  assert.equal(matches[0].uri, "https://ghostty.org/docs");
  assert.equal(matches[1].text, "Local App");
});

test("parseFileReferences and parseUrls parse Zig/JS stack traces and clean URLs accurately", () => {
  const line =
    "error at src/assistant/web_server.zig:412:15 and ./ui/app.js:88 (see https://simplex.dev/docs(v1).)";
  const refs = parseFileReferences(line);
  assert.equal(refs.length, 2);
  assert.deepEqual(
    refs.map((r) => ({ path: r.path, line: r.line, col: r.col })),
    [
      { path: "src/assistant/web_server.zig", line: 412, col: 15 },
      { path: "./ui/app.js", line: 88, col: null },
    ]
  );

  const urls = parseUrls(line);
  assert.equal(urls.length, 1);
  assert.equal(urls[0].url, "https://simplex.dev/docs(v1)");
  assert.equal(sanitizeExternalUrl("javascript:alert(1)"), null);
});

test("formatSendToChatSnippet strips ANSI, includes title+cwd, switches fence on backticks, and truncates safely", () => {
  const raw =
    "\n\x1b[38;2;0;255;136mGHOSTTY_LIVE_OK\x1b[0m\r\nListening on http://127.0.0.1:5173\n\n";
  const formatted = formatSendToChatSnippet({
    text: raw,
    cwd: "/home/agent/simplex-agent",
    sessionTitle: "bash",
  });
  assert.ok(
    formatted.includes(
      "Terminal (" + BT + "bash" + BT + " · " + BT + "/home/agent/simplex-agent" + BT + "):"
    )
  );
  assert.ok(formatted.includes("GHOSTTY_LIVE_OK"));
  assert.ok(!formatted.includes("\x1b["), "ANSI sequences must be stripped");

  const withFence = formatSendToChatSnippet({
    text: "example:\n" + BT + BT + BT + "zig\nconst x = 1;\n" + BT + BT + BT,
    sessionTitle: "zsh",
  });
  assert.ok(
    withFence.includes("~~~~"),
    "must upgrade outer fence when content contains triple backticks"
  );

  const recent = extractRecentTerminalOutput(["", "first", "second", "third", ""], 2);
  assert.equal(recent, "second\nthird");
});

test("encodeAccessoryKey encodes mobile touch bar keys and sticky Ctrl/Alt modifiers", () => {
  assert.equal(encodeAccessoryKey("esc"), "\x1b");
  assert.equal(encodeAccessoryKey("tab"), "\t");
  assert.equal(encodeAccessoryKey("up"), "\x1b[A");
  assert.equal(encodeAccessoryKey("down"), "\x1b[B");
  assert.equal(encodeAccessoryKey("left"), "\x1b[D");
  assert.equal(encodeAccessoryKey("right"), "\x1b[C");
  assert.equal(encodeAccessoryKey("pipe"), "|");
  assert.equal(encodeAccessoryKey("c", { ctrl: true }), "\x03");
  assert.equal(encodeAccessoryKey("d", { ctrl: true }), "\x04");
  assert.equal(encodeAccessoryKey("b", { alt: true }), "\x1bb");
  assert.equal(stripAnsi("\x1b[31mred\x1b[0m"), "red");
});

test("Right-Dock HTML, CSS, and vendored Ghostty assets uphold CSP and touch target invariants", () => {
  const html = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const license = fs.readFileSync(path.join(ASSETS_DIR, "terminal", "LICENSE.ghostty-web"), "utf8");

  const appJs = fs.readFileSync(path.join(ASSETS_DIR, "app.js"), "utf8");
  assert.ok(html.includes('id="rightDock"'));
  assert.ok(html.includes('id="dockLensSwitcher"'));
  assert.ok(html.includes('id="dockTerminalPane"'));
  assert.ok(html.includes('id="termCanvasHost"'));
  assert.ok(html.includes('id="termTouchBar"'));
  assert.ok(
    appJs.includes('id: "terminal"') &&
      appJs.includes('id: "split"') &&
      appJs.includes('id: "browser"') &&
      appJs.includes('id: "files"')
  );
  assert.ok(html.includes('src="/terminal/terminal-panel.js"'));
  assert.ok(!/<script(?![^>]*\bsrc=)/i.test(html), "zero inline <script> tags allowed");
  assert.ok(!/\sstyle="/i.test(html), "zero inline style attributes allowed");
  assert.ok(
    css.includes("min-height: 44px;"),
    "mobile touch accessory keys must meet >=44px target"
  );
  assert.ok(
    license.includes("MIT License"),
    "MIT license attribution for ghostty-web must be vendored"
  );
});

import {
  describeGhosttyWasmError,
  initGhosttyTerminal,
  shouldReconnectTermClose,
} from "./terminal/terminal-panel.js";

function createTerminalDomHarness(overrides = {}) {
  const elements = new Map();
  function makeEl(id) {
    const classes = new Set();
    const attrs = new Map();
    const listeners = new Map();
    const el = {
      id,
      value: "",
      disabled: false,
      textContent: "",
      clientWidth: 800,
      clientHeight: 400,
      children: [],
      classList: {
        add: (...c) => {
          for (const x of c) classes.add(x);
        },
        remove: (...c) => {
          for (const x of c) classes.delete(x);
        },
        toggle: (c, force) => {
          if (force === undefined) {
            if (classes.has(c)) {
              classes.delete(c);
              return false;
            }
            classes.add(c);
            return true;
          }
          if (force) classes.add(c);
          else classes.delete(c);
          return Boolean(force);
        },
        contains: (c) => classes.has(c),
      },
      setAttribute: (k, v) => attrs.set(k, String(v)),
      getAttribute: (k) => (attrs.has(k) ? attrs.get(k) : null),
      addEventListener: (ev, fn) => {
        if (!listeners.has(ev)) listeners.set(ev, []);
        listeners.get(ev).push(fn);
      },
      dispatchEvent: (ev) => {
        const list = listeners.get(ev.type) || [];
        for (const fn of list) fn(ev);
      },
      appendChild: (child) => {
        el.children.push(child);
        return child;
      },
      focus: () => {},
    };
    return el;
  }

  const ids = [
    "dockTerminalPane",
    "termStatusDot",
    "termStatusMeta",
    "termSessionSelect",
    "termNewBtn",
    "termClearBtn",
    "termSendChatBtn",
    "termControlBtn",
    "termKillBtn",
    "termAgentBanner",
    "termTakeoverBtn",
    "termPortsBar",
    "termCanvasHost",
    "termOverlayStatus",
    "termSelectionPill",
    "termTouchBar",
    "termTouchToggle",
    "termModCtrl",
    "termModAlt",
    "toast",
    "composerInput",
  ];
  for (const id of ids) elements.set(id, makeEl(id));

  const doc = {
    documentElement: makeEl("html"),
    getElementById: (id) => elements.get(id) || null,
    createElement: (tag) => makeEl(tag),
  };

  const win = {
    innerWidth: 1280,
    location: { protocol: "http:", host: "127.0.0.1:4173" },
    addEventListener: () => {},
  };

  const sockets = [];
  class MockWebSocket {
    static OPEN = 1;
    static CLOSED = 3;
    constructor(url) {
      this.url = url;
      this.readyState = 0;
      this.binaryType = "";
      this.sent = [];
      this.onopen = null;
      this.onmessage = null;
      this.onclose = null;
      this.onerror = null;
      sockets.push(this);
    }
    send(data) {
      this.sent.push(data);
    }
    close(code = 1000, reason = "") {
      this.readyState = MockWebSocket.CLOSED;
      this.closedWith = { code, reason };
    }
    emitOpen() {
      this.readyState = MockWebSocket.OPEN;
      if (this.onopen) this.onopen();
    }
    emitMessage(data) {
      if (this.onmessage) this.onmessage({ data });
    }
    emitClose(code = 1006) {
      this.readyState = MockWebSocket.CLOSED;
      if (this.onclose) this.onclose({ code });
    }
  }

  let terminalCreates = 0;
  let resizeObserverCreates = 0;
  class MockTerminal {
    constructor(opts) {
      terminalCreates += 1;
      this.opts = opts;
      this.options = { theme: opts.theme };
      this.cols = opts.cols || 100;
      this.rows = opts.rows || 30;
      this.writes = [];
      this.resets = 0;
    }
    loadAddon() {}
    open() {}
    registerLinkProvider() {}
    onData() {}
    onResize() {}
    onSelectionChange() {}
    attachCustomKeyEventHandler() {}
    reset() {
      this.resets += 1;
    }
    clear() {}
    scrollToBottom() {}
    focus() {}
    write(bytes, cb) {
      this.writes.push(bytes);
      if (cb) cb();
    }
  }
  class MockFitAddon {
    fit() {}
    proposeDimensions() {
      return { cols: 100, rows: 30 };
    }
  }
  class MockResizeObserver {
    constructor(cb) {
      resizeObserverCreates += 1;
      this.cb = cb;
    }
    observe() {}
    disconnect() {}
  }

  let nextTimerId = 1;
  const timers = new Map();
  const clearedTimers = [];
  const fakeSetTimeout = (fn, ms) => {
    const id = nextTimerId++;
    timers.set(id, { fn, ms });
    return id;
  };
  const fakeClearTimeout = (id) => {
    if (timers.has(id)) {
      timers.delete(id);
      clearedTimers.push(id);
    }
  };

  let decoderCreates = 0;
  class TrackingTextDecoder {
    constructor(enc, opts) {
      decoderCreates += 1;
      this._inner = new TextDecoder(enc, opts);
    }
    decode(bytes, opts) {
      return this._inner.decode(bytes, opts);
    }
  }

  const fetchCalls = [];
  const defaultFetch = async (url, opts = {}) => {
    fetchCalls.push({ url, method: opts.method || "GET", body: opts.body });
    if (url === "/api/terminal/sessions" && (!opts.method || opts.method === "GET")) {
      return {
        ok: true,
        status: 200,
        json: async () => ({
          sessions: [
            { id: "term_1", title: "bash", alive: true, controller: "human", cols: 100, rows: 30 },
          ],
        }),
      };
    }
    if (url === "/api/terminal/sessions" && opts.method === "POST") {
      return {
        ok: true,
        status: 200,
        json: async () => ({
          session: {
            id: "term_new",
            title: "bash",
            alive: true,
            controller: "human",
            cols: 100,
            rows: 30,
          },
        }),
      };
    }
    return { ok: true, status: 200, json: async () => ({}) };
  };

  const api = initGhosttyTerminal({
    document: doc,
    window: win,
    Ghostty: overrides.Ghostty || { load: async () => ({ ok: true }) },
    Terminal: MockTerminal,
    FitAddon: MockFitAddon,
    WebSocket: MockWebSocket,
    ResizeObserver: MockResizeObserver,
    MutationObserver: null,
    TextDecoder: TrackingTextDecoder,
    fetch: overrides.fetch || defaultFetch,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
  });

  return {
    api,
    elements,
    sockets,
    timers,
    clearedTimers,
    fetchCalls,
    getCounts: () => ({ terminalCreates, resizeObserverCreates, decoderCreates }),
  };
}

test("app.css hides Ghostty hidden textarea caret and focus ring", () => {
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const idx = css.indexOf(".term-canvas-host textarea");
  assert.ok(idx >= 0, "app.css must define .term-canvas-host textarea rule");
  const block = css.slice(idx, idx + 320);
  assert.ok(block.includes("caret-color: transparent"), "must suppress native blinking caret");
  assert.ok(block.includes("outline: none"), "must suppress accent focus outline");
  assert.ok(
    block.includes(".term-canvas-host textarea:focus") &&
      block.includes(".term-canvas-host textarea:focus-visible"),
    "must cover :focus and :focus-visible states"
  );
});

test("ISM-19: TermConn stops reconnecting on exited session or 401/404, resets backoff on switch, recreates TextDecoder, clears timers/RTT, and guards double-click kill", async () => {
  assert.equal(shouldReconnectTermClose(401, true, "s1", "s1", { alive: true }, "live"), false);
  assert.equal(shouldReconnectTermClose(404, true, "s1", "s1", { alive: true }, "live"), false);
  assert.equal(shouldReconnectTermClose(1006, true, "s1", "s1", { alive: false }, "live"), false);
  assert.equal(shouldReconnectTermClose(1006, true, "s1", "s1", { alive: true }, "exited"), false);
  assert.equal(shouldReconnectTermClose(1006, true, "s1", "s1", { alive: true }, "live"), true);

  let deleteCalls = 0;
  let resolveDelete = null;
  const harness = createTerminalDomHarness({
    fetch: async (url, opts = {}) => {
      if (opts.method === "DELETE") {
        deleteCalls += 1;
        await new Promise((r) => {
          resolveDelete = r;
        });
        return { ok: true, status: 200, json: async () => ({}) };
      }
      return {
        ok: true,
        status: 200,
        json: async () => ({
          sessions: [
            { id: "s1", title: "bash", alive: true, controller: "human", cols: 100, rows: 30 },
            { id: "s2", title: "zsh", alive: true, controller: "human", cols: 100, rows: 30 },
          ],
        }),
      };
    },
  });

  harness.api.activate();
  await harness.api.ensureTerminalReady();
  assert.equal(harness.sockets.length, 1);
  const ws1 = harness.sockets[0];
  ws1.emitOpen();
  const decodersAfterOpen1 = harness.getCounts().decoderCreates;

  // Partial 2-byte UTF-8 sequence on ws1, then unexpected close -> reconnect
  ws1.emitMessage(new Uint8Array([0xc3]).buffer);
  ws1.emitClose(1006);
  assert.equal(harness.api.getState().termConnState, "reconnecting");
  assert.equal(harness.api.getState().termReconnectAttempt, 1);

  // Switch session resets termReconnectAttempt back to 0 and creates fresh TextDecoder on open
  harness.api.switchSession("s2");
  assert.equal(harness.api.getState().termReconnectAttempt, 0);
  const ws2 = harness.sockets[harness.sockets.length - 1];
  ws2.emitOpen();
  assert.ok(
    harness.getCounts().decoderCreates > decodersAfterOpen1,
    "TextDecoder must be recreated on ws.onopen"
  );

  // Close with 401 must NOT schedule reconnect
  const timersBefore401 = harness.timers.size;
  ws2.emitClose(401);
  assert.equal(harness.timers.size, timersBefore401);
  assert.equal(harness.api.getState().termConnState, "inactive");

  // Reconnect on s1, mark exited via message, then close -> must NOT reconnect
  harness.api.switchSession("s1");
  const ws3 = harness.sockets[harness.sockets.length - 1];
  ws3.emitOpen();
  ws3.emitMessage(JSON.stringify({ type: "exit", exitCode: 0 }));
  assert.equal(harness.api.getState().termConnState, "exited");
  const timersBeforeExitClose = harness.timers.size;
  ws3.emitClose(1006);
  assert.equal(harness.timers.size, timersBeforeExitClose);

  // Measure RTT + schedule resize, then deactivate -> clears rttWaiter and termResizeTimer
  harness.api.switchSession("s2");
  const ws4 = harness.sockets[harness.sockets.length - 1];
  ws4.emitOpen();
  harness.api.fit();
  assert.equal(harness.api.getState().hasPendingResizeTimer, true);
  const rttPromise = harness.api.measureRtt(1);
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(harness.api.getState().hasPendingRttWaiter, true);
  harness.api.deactivate();
  await assert.rejects(rttPromise, /Terminal disconnected/);
  assert.equal(harness.api.getState().hasPendingRttWaiter, false);
  assert.equal(harness.api.getState().hasPendingResizeTimer, false);

  // Double-click kill guard: concurrent calls only issue 1 DELETE
  harness.api.activate();
  await harness.api.ensureTerminalReady();
  const k1 = harness.api.killActiveTerminalSession();
  const k2 = harness.api.killActiveTerminalSession();
  assert.equal(deleteCalls, 1, "double-click kill must not fire duplicate DELETE");
  resolveDelete();
  await Promise.all([k1, k2]);
  assert.equal(harness.api.getState().killInFlight, false);
});

test("ISM-20: WasmMount resets ghosttyLoading on rejection, serializes concurrent mounts, and aborts PTY spawn when deactivated mid-load", async () => {
  // 1. Rejection recovery
  let loadAttempts = 0;
  const retryHarness = createTerminalDomHarness({
    Ghostty: {
      load: async () => {
        loadAttempts += 1;
        if (loadAttempts === 1) throw new Error("network blip");
        return { loaded: true };
      },
    },
  });
  await assert.rejects(retryHarness.api.ensureGhosttyTerminalMounted(), /network blip/);
  assert.equal(retryHarness.api.getState().wasmMountState, "failed");
  const mountedTerm = await retryHarness.api.ensureGhosttyTerminalMounted();
  assert.ok(mountedTerm, "second mount attempt must recover after rejected load");
  assert.equal(loadAttempts, 2);
  assert.equal(retryHarness.api.getState().wasmMountState, "mounted");

  // 2. Single-flight mount lock prevents duplicate Terminal + ResizeObserver
  let resolveWasm = null;
  const lockHarness = createTerminalDomHarness({
    Ghostty: {
      load: () =>
        new Promise((r) => {
          resolveWasm = r;
        }),
    },
  });
  const p1 = lockHarness.api.ensureGhosttyTerminalMounted();
  const p2 = lockHarness.api.ensureGhosttyTerminalMounted();
  await Promise.resolve();
  resolveWasm({ ok: true });
  const [t1, t2] = await Promise.all([p1, p2]);
  assert.equal(t1, t2, "concurrent mounts must return the exact same Terminal instance");
  assert.equal(lockHarness.getCounts().terminalCreates, 1);
  assert.equal(lockHarness.getCounts().resizeObserverCreates, 1);

  // 3. Deactivate during async load must NOT spawn backend PTY
  let resolveSlowWasm = null;
  let postSpawnCalls = 0;
  const cancelHarness = createTerminalDomHarness({
    Ghostty: {
      load: () =>
        new Promise((r) => {
          resolveSlowWasm = r;
        }),
    },
    fetch: async (url, opts = {}) => {
      if (url === "/api/terminal/sessions" && opts.method === "POST") {
        postSpawnCalls += 1;
      }
      return { ok: true, status: 200, json: async () => ({ sessions: [] }) };
    },
  });
  cancelHarness.api.activate();
  const readyPromise = cancelHarness.api.ensureTerminalReady();
  await Promise.resolve();
  cancelHarness.api.deactivate();
  resolveSlowWasm({ ok: true });
  await readyPromise;
  assert.equal(postSpawnCalls, 0, "deactivated panel must not spawn an orphan backend PTY");
});

test("Ghostty WASM failure surfaces explicit CSP diagnostics, logs error, exposes wasmMountError, and recovers on retry", async () => {
  const cspErr = new WebAssembly.CompileError(
    "WebAssembly.compile(): Compiling or instantiating WebAssembly module violates the following Content Security policy directive because 'unsafe-eval' is not an allowed source of script in the following Content Security Policy directive: \"script-src 'self'\"."
  );
  assert.equal(
    describeGhosttyWasmError(cspErr),
    "Ghostty WASM blocked by CSP ('wasm-unsafe-eval' missing)"
  );
  assert.equal(
    describeGhosttyWasmError(new Error("Failed to fetch WASM: 404 Not Found")),
    "Ghostty WASM load failed: Failed to fetch WASM: 404 Not Found"
  );
  assert.equal(describeGhosttyWasmError(null), "Ghostty WASM load failed");

  let attempt = 0;
  const logged = [];
  const origConsoleError = console.error;
  console.error = (...args) => logged.push(args);

  try {
    const harness = createTerminalDomHarness({
      Ghostty: {
        load: async () => {
          attempt += 1;
          if (attempt === 1) throw cspErr;
          return { loaded: true };
        },
      },
      fetch: async () => ({ ok: true, status: 200, json: async () => ({ sessions: [] }) }),
    });

    harness.api.activate();
    await harness.api.ensureTerminalReady();

    assert.equal(harness.api.getState().wasmMountState, "failed");
    assert.equal(
      harness.api.getState().wasmMountError,
      "Ghostty WASM blocked by CSP ('wasm-unsafe-eval' missing)"
    );
    assert.equal(
      harness.elements.get("termOverlayStatus").textContent,
      "Ghostty WASM blocked by CSP ('wasm-unsafe-eval' missing)"
    );
    assert.ok(
      logged.some((args) => String(args[0] || "").includes("blocked by CSP")),
      "ensureTerminalReady must log Ghostty WASM load failures to console.error"
    );

    // Retry succeeds cleanly once CSP/WASM is healthy
    await harness.api.ensureTerminalReady();
    assert.equal(harness.api.getState().wasmMountState, "mounted");
    assert.equal(harness.api.getState().wasmMountError, null);
  } finally {
    console.error = origConsoleError;
  }
});
