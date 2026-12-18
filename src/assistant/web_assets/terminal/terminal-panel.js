import { FitAddon, Ghostty, Terminal } from "./ghostty-web.js";
import {
  detectLocalPorts,
  encodeAccessoryKey,
  extractRecentTerminalOutput,
  formatSendToChatSnippet,
  Osc8Tracker,
  parseFileReferences,
  sanitizeExternalUrl,
} from "./terminal-utils.mjs";

const DARK_THEME = {
  background: "#0e1013",
  foreground: "#e8eaee",
  cursor: "#3bb88a",
  cursorAccent: "#0e1013",
  selectionBackground: "rgba(59, 184, 138, 0.28)",
  selectionForeground: "#ffffff",
  black: "#16191f",
  red: "#d46a6a",
  green: "#3bb88a",
  yellow: "#d79c49",
  blue: "#66a8e8",
  magenta: "#c472fb",
  cyan: "#56bfd8",
  white: "#e8eaee",
  brightBlack: "#626b79",
  brightRed: "#e68585",
  brightGreen: "#49c99a",
  brightYellow: "#ffb224",
  brightBlue: "#88c0f4",
  brightMagenta: "#d79bff",
  brightCyan: "#7ad6eb",
  brightWhite: "#ffffff",
};

const LIGHT_THEME = {
  background: "#f5f4f0",
  foreground: "#1a1d22",
  cursor: "#218c64",
  cursorAccent: "#f5f4f0",
  selectionBackground: "rgba(33, 140, 100, 0.22)",
  selectionForeground: "#1a1d22",
  black: "#1a1d22",
  red: "#b83b3b",
  green: "#218c64",
  yellow: "#9c6b12",
  blue: "#2865a8",
  magenta: "#8238b8",
  cyan: "#1b7a91",
  white: "#e5e3dc",
  brightBlack: "#5f6672",
  brightRed: "#cf4d4d",
  brightGreen: "#29a376",
  brightYellow: "#b8821d",
  brightBlue: "#3a7cc4",
  brightMagenta: "#9c52d1",
  brightCyan: "#2892ab",
  brightWhite: "#ffffff",
};

const TERMINAL_NO_RECONNECT_CLOSE_CODES = new Set([401, 404, 4401, 4404]);

export function shouldReconnectTermClose(
  closeCode,
  active,
  activeSessionId,
  sessionId,
  activeSession,
  connTag
) {
  if (!active || activeSessionId !== sessionId) return false;
  if (connTag === "exited") return false;
  if (activeSession && activeSession.alive === false) return false;
  if (typeof closeCode === "number" && TERMINAL_NO_RECONNECT_CLOSE_CODES.has(closeCode)) {
    return false;
  }
  return true;
}

export function describeGhosttyWasmError(err) {
  const name = err && typeof err.name === "string" ? err.name : "";
  const rawMsg =
    err && typeof err.message === "string" ? err.message : typeof err === "string" ? err : "";
  const msg = rawMsg.replace(/\s+/g, " ").trim();
  if (
    /Content Security Policy|wasm-unsafe-eval|unsafe-eval|Wasm code generation disallowed/i.test(
      msg
    )
  ) {
    return "Ghostty WASM blocked by CSP ('wasm-unsafe-eval' missing)";
  }
  if (/Failed to fetch WASM|WASM file is empty/i.test(msg)) {
    return "Ghostty WASM load failed: " + msg.slice(0, 140);
  }
  if (name === "CompileError" && msg) {
    return "Ghostty WASM compile failed: " + msg.slice(0, 140);
  }
  if (msg) {
    return "Ghostty WASM load failed: " + msg.slice(0, 140);
  }
  return "Ghostty WASM load failed";
}

export function initGhosttyTerminal(deps = {}) {
  const doc = deps.document || (typeof document !== "undefined" ? document : null);
  const win = deps.window || (typeof window !== "undefined" ? window : null);
  if (!doc || !win) return null;

  const GhosttyCtor = deps.Ghostty || Ghostty;
  const TerminalCtor = deps.Terminal || Terminal;
  const FitAddonCtor = deps.FitAddon || FitAddon;
  const WebSocketCtor = deps.WebSocket || (typeof WebSocket !== "undefined" ? WebSocket : null);
  const fetchFn = deps.fetch || (typeof fetch === "function" ? fetch.bind(globalThis) : null);
  const TextDecoderCtor = deps.TextDecoder || TextDecoder;
  const ResizeObserverCtor =
    deps.ResizeObserver !== undefined
      ? deps.ResizeObserver
      : typeof ResizeObserver === "function"
        ? ResizeObserver
        : null;
  const MutationObserverCtor =
    deps.MutationObserver !== undefined
      ? deps.MutationObserver
      : typeof MutationObserver === "function"
        ? MutationObserver
        : null;
  const setTimeoutFn = deps.setTimeout || setTimeout;
  const clearTimeoutFn = deps.clearTimeout || clearTimeout;

  function currentThemePalette() {
    const theme = doc.documentElement ? doc.documentElement.getAttribute("data-theme") : null;
    return theme === "light" ? LIGHT_THEME : DARK_THEME;
  }

  function getDockBridge() {
    return win && win.SimplexDockBridge ? win.SimplexDockBridge : null;
  }

  function showLocalToast(message) {
    const bridge = getDockBridge();
    if (bridge && typeof bridge.showToast === "function") {
      bridge.showToast(message);
      return;
    }
    const el = doc.getElementById("toast");
    if (!el) return;
    el.textContent = message;
    el.classList.add("show");
    clearTimeoutFn(el._simplexDockTimer);
    el._simplexDockTimer = setTimeoutFn(() => {
      el.classList.remove("show");
    }, 2600);
  }

  function wsUrl(pathAndQuery) {
    const proto = win.location.protocol === "https:" ? "wss:" : "ws:";
    return proto + "//" + win.location.host + pathAndQuery;
  }

  async function apiJson(url, opts = {}) {
    const res = await fetchFn(url, {
      credentials: "same-origin",
      headers: {
        "Content-Type": "application/json",
        ...(opts.headers || {}),
      },
      ...opts,
    });
    let data = null;
    try {
      data = await res.json();
    } catch (_) {}
    return { ok: res.ok, status: res.status, data };
  }

  const terminalPane = doc.getElementById("dockTerminalPane");
  const termStatusDot = doc.getElementById("termStatusDot");
  const termStatusMeta = doc.getElementById("termStatusMeta");
  const termSessionSelect = doc.getElementById("termSessionSelect");
  const termNewBtn = doc.getElementById("termNewBtn");
  const termClearBtn = doc.getElementById("termClearBtn");
  const termSendChatBtn = doc.getElementById("termSendChatBtn");
  const termControlBtn = doc.getElementById("termControlBtn");
  const termKillBtn = doc.getElementById("termKillBtn");
  const termAgentBanner = doc.getElementById("termAgentBanner");
  const termTakeoverBtn = doc.getElementById("termTakeoverBtn");
  const termPortsBar = doc.getElementById("termPortsBar");
  const termCanvasHost = doc.getElementById("termCanvasHost");
  const termOverlayStatus = doc.getElementById("termOverlayStatus");
  const termSelectionPill = doc.getElementById("termSelectionPill");
  const termTouchBar = doc.getElementById("termTouchBar");
  const termTouchToggle = doc.getElementById("termTouchToggle");
  const termModCtrl = doc.getElementById("termModCtrl");
  const termModAlt = doc.getElementById("termModAlt");

  if (!terminalPane || !termCanvasHost) return null;

  const textEncoder = new TextEncoder();
  const osc8Tracker = new Osc8Tracker(256);
  const BACKTICK_KEY = String.fromCharCode(96);

  const state = {
    active: false,
    // Explicit WasmMount FSM (ISM-20):
    // { tag: "idle" } | { tag: "loading", promise } | { tag: "mounting", promise }
    // | { tag: "mounted", ghostty, term, fitAddon, observer } | { tag: "failed", error }
    wasmMount: { tag: "idle" },
    ghostty: null,
    ghosttyLoading: null,
    mountPromise: null,
    term: null,
    fitAddon: null,
    termResizeObserver: null,
    termResizeTimer: null,
    // Explicit TermConn FSM (ISM-19):
    // { tag: "inactive", gen }
    // | { tag: "connecting" | "live", sessionId, ws, gen, decoder }
    // | { tag: "reconnecting", sessionId, attempt, timer, gen }
    // | { tag: "exited", sessionId, exitCode, gen }
    connGen: 0,
    termConn: { tag: "inactive", gen: 0 },
    termWs: null,
    termReconnectTimer: null,
    termReconnectAttempt: 0,
    sessions: [],
    activeSessionId: null,
    activeSession: null,
    detectedPorts: new Map(),
    stickyMods: { ctrl: false, alt: false },
    rttWaiter: null,
    killInFlight: false,
  };

  function isMobileLayout() {
    return win.innerWidth <= 767;
  }

  function clearRttWaiter(reason) {
    if (!state.rttWaiter) return;
    const waiter = state.rttWaiter;
    state.rttWaiter = null;
    if (waiter.timer) clearTimeoutFn(waiter.timer);
    if (typeof waiter.reject === "function") {
      waiter.reject(new Error(reason || "Terminal disconnected"));
    }
  }

  function clearTermResizeTimer() {
    if (state.termResizeTimer) {
      clearTimeoutFn(state.termResizeTimer);
      state.termResizeTimer = null;
    }
  }

  async function loadGhosttyWasm() {
    if (state.ghostty) return state.ghostty;
    if (!state.ghosttyLoading) {
      setTermOverlay("Loading Ghostty VT WASM…");
      const loadPromise = Promise.resolve()
        .then(() => GhosttyCtor.load("/terminal/ghostty-vt.wasm"))
        .then(
          (g) => {
            state.ghostty = g;
            return g;
          },
          (err) => {
            // ISM-20: never poison ghosttyLoading with a permanently rejected promise
            state.ghosttyLoading = null;
            state.wasmMount = { tag: "failed", error: err };
            throw err;
          }
        );
      state.ghosttyLoading = loadPromise;
      state.wasmMount = { tag: "loading", promise: loadPromise };
    }
    return state.ghosttyLoading;
  }

  function setTermOverlay(msg) {
    if (!termOverlayStatus) return;
    if (!msg) {
      termOverlayStatus.textContent = "";
      termOverlayStatus.classList.add("hidden");
    } else {
      termOverlayStatus.textContent = msg;
      termOverlayStatus.classList.remove("hidden");
    }
  }

  function updateTerminalChrome() {
    const sess = state.activeSession;
    const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
    const connected = Boolean(state.termWs && state.termWs.readyState === wsOpenCode);
    if (termStatusDot) {
      termStatusDot.classList.remove("is-live", "is-agent", "is-error");
      if (sess && sess.alive && connected) {
        termStatusDot.classList.add(sess.controller === "agent" ? "is-agent" : "is-live");
      } else if (sess && !sess.alive) {
        termStatusDot.classList.add("is-error");
      }
    }
    if (termStatusMeta) {
      if (!sess) {
        termStatusMeta.textContent = "Starting · Ghostty";
      } else {
        const stateText = !sess.alive
          ? "Exited" +
            (sess.exitCode !== null && sess.exitCode !== undefined
              ? " (" + sess.exitCode + ")"
              : "")
          : sess.controller === "agent"
            ? "Agent"
            : connected
              ? "Live"
              : "Connecting";
        const cols = state.term ? state.term.cols : sess.cols;
        const rows = state.term ? state.term.rows : sess.rows;
        termStatusMeta.textContent =
          stateText + " · " + (sess.title || "bash") + " · " + cols + "×" + rows;
      }
    }
    const isAgent = Boolean(sess && sess.controller === "agent");
    if (termAgentBanner) {
      termAgentBanner.classList.toggle("hidden", !isAgent);
    }
    if (termControlBtn) {
      termControlBtn.textContent = isAgent ? "Takeover" : "Hand back";
      termControlBtn.classList.toggle("is-agent", isAgent);
      termControlBtn.title = isAgent
        ? "Take interactive control from agent"
        : "Hand terminal control to agent (read-only)";
    }
  }

  function renderSessionSelect() {
    if (!termSessionSelect) return;
    termSessionSelect.textContent = "";
    for (const s of state.sessions) {
      const opt = doc.createElement("option");
      opt.value = s.id;
      opt.textContent = (s.alive ? "● " : "○ ") + (s.title || s.id) + " (" + s.id + ")";
      if (s.id === state.activeSessionId) opt.selected = true;
      termSessionSelect.appendChild(opt);
    }
  }

  function openUrlInBrowser(url) {
    const safe = sanitizeExternalUrl(url);
    if (!safe) return;
    const bridge = getDockBridge();
    if (bridge && typeof bridge.openUrlInBrowser === "function") {
      bridge.openUrlInBrowser(safe);
    } else if (typeof win.open === "function") {
      win.open(safe, "_blank", "noopener,noreferrer");
    }
  }

  function openFileAtLine(filePath, line) {
    const bridge = getDockBridge();
    if (bridge && typeof bridge.openFileAtLine === "function") {
      bridge.openFileAtLine(filePath, line);
    }
  }

  function mergeDetectedPorts(portsList) {
    if (!Array.isArray(portsList) || portsList.length === 0) return;
    let changed = false;
    for (const p of portsList) {
      if (!p || !p.port || !p.url) continue;
      const safeUrl = sanitizeExternalUrl(p.url);
      if (!safeUrl) continue;
      const prev = state.detectedPorts.get(p.port);
      if (!prev || prev.url !== safeUrl) {
        state.detectedPorts.set(p.port, { port: p.port, url: safeUrl });
        changed = true;
      }
    }
    if (changed) renderDetectedPortsBar();
  }

  function renderDetectedPortsBar() {
    if (!termPortsBar) return;
    termPortsBar.textContent = "";
    if (state.detectedPorts.size === 0) {
      termPortsBar.classList.add("hidden");
      return;
    }
    termPortsBar.classList.remove("hidden");
    const sorted = Array.from(state.detectedPorts.values()).sort((a, b) => a.port - b.port);
    for (const item of sorted) {
      const btn = doc.createElement("button");
      btn.type = "button";
      btn.className = "term-port-pill";
      btn.setAttribute("data-port", String(item.port));
      btn.setAttribute("data-port-url", item.url);
      btn.title = "Open " + item.url + " in Simplex Live Browser";

      const bolt = doc.createElement("span");
      bolt.className = "term-port-pill-bolt";
      bolt.setAttribute("aria-hidden", "true");
      bolt.textContent = "⚡";

      const label = doc.createElement("span");
      label.textContent = ":" + item.port + " detected · Open in Browser";

      btn.appendChild(bolt);
      btn.appendChild(label);
      btn.addEventListener("click", () => {
        openUrlInBrowser(item.url);
      });
      termPortsBar.appendChild(btn);
    }
  }

  function handleTerminalLinkActivate(event, uri) {
    const safe = sanitizeExternalUrl(uri);
    if (!safe) return;
    if (event && typeof event.preventDefault === "function") event.preventDefault();
    openUrlInBrowser(safe);
  }

  function registerSimplexLinkProviders(term) {
    term.registerLinkProvider({
      provideLinks(y, callback) {
        try {
          const line = term.buffer && term.buffer.active ? term.buffer.active.getLine(y) : null;
          if (!line) return callback(undefined);
          const text = line.translateToString(true);
          const matches = osc8Tracker.findMatchesInLine(text);
          if (matches.length === 0) return callback(undefined);
          callback(
            matches.map((m) => ({
              text: m.text,
              range: {
                start: { x: m.startIndex, y },
                end: { x: m.endIndex, y },
              },
              activate(ev) {
                handleTerminalLinkActivate(ev, m.uri);
              },
            }))
          );
        } catch (_) {
          callback(undefined);
        }
      },
    });

    term.registerLinkProvider({
      provideLinks(y, callback) {
        try {
          const line = term.buffer && term.buffer.active ? term.buffer.active.getLine(y) : null;
          if (!line) return callback(undefined);
          const text = line.translateToString(true);
          const refs = parseFileReferences(text);
          if (refs.length === 0) return callback(undefined);
          callback(
            refs.map((ref) => ({
              text: ref.text,
              range: {
                start: { x: ref.startIndex, y },
                end: { x: ref.endIndex, y },
              },
              activate(ev) {
                if (ev && typeof ev.preventDefault === "function") ev.preventDefault();
                openFileAtLine(ref.path, ref.line);
              },
            }))
          );
        } catch (_) {
          callback(undefined);
        }
      },
    });
  }

  function updateSelectionPill() {
    if (!termSelectionPill || !state.term) return;
    const hasSel = typeof state.term.hasSelection === "function" && state.term.hasSelection();
    const sel = hasSel ? (state.term.getSelection() || "").trim() : "";
    termSelectionPill.classList.toggle("hidden", !sel);
  }

  function readBufferLines(maxLines = 120) {
    if (!state.term || !state.term.buffer || !state.term.buffer.active) return [];
    const buf = state.term.buffer.active;
    const total = buf.length || 0;
    const start = Math.max(0, total - maxLines);
    const lines = [];
    for (let i = start; i < total; i++) {
      const line = buf.getLine(i);
      if (line) lines.push(line.translateToString(true));
    }
    return lines;
  }

  function readScreenText() {
    return readBufferLines(200).join("\n");
  }

  function sendTerminalToChat() {
    if (!state.term) {
      showLocalToast("Terminal is not ready yet");
      return false;
    }
    let selected = "";
    if (typeof state.term.hasSelection === "function" && state.term.hasSelection()) {
      selected = state.term.getSelection() || "";
    }
    const raw = selected.trim() ? selected : extractRecentTerminalOutput(readBufferLines(60), 25);
    if (!raw) {
      showLocalToast("No terminal output to send");
      return false;
    }
    const sess = state.activeSession;
    const formatted = formatSendToChatSnippet({
      text: raw,
      cwd: sess ? sess.cwd : "",
      sessionTitle: sess ? sess.title : "terminal",
    });
    if (!formatted) {
      showLocalToast("No terminal output to send");
      return false;
    }
    const composer = doc.getElementById("composerInput");
    if (!composer) return false;
    const existing = composer.value || "";
    composer.value = existing.trim()
      ? existing.replace(/\s+$/, "") + "\n\n" + formatted + "\n"
      : formatted + "\n";
    composer.dispatchEvent(new Event("input", { bubbles: true }));
    composer.focus();
    if (isMobileLayout()) {
      const bridge = getDockBridge();
      if (bridge && typeof bridge.close === "function") bridge.close();
    }
    showLocalToast(
      selected.trim() ? "Sent terminal selection to chat" : "Sent recent terminal output to chat"
    );
    return true;
  }

  function sendRawTerminalInput(str) {
    if (!str) return false;
    const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
    if (!state.termWs || state.termWs.readyState !== wsOpenCode) return false;
    state.termWs.send(textEncoder.encode(str));
    return true;
  }

  function clearStickyModifiers() {
    state.stickyMods.ctrl = false;
    state.stickyMods.alt = false;
    if (termModCtrl) termModCtrl.setAttribute("aria-pressed", "false");
    if (termModAlt) termModAlt.setAttribute("aria-pressed", "false");
  }

  async function ensureGhosttyTerminalMounted() {
    if (state.term) return state.term;
    // ISM-20: single-flight mount lock prevents duplicate Terminal + ResizeObserver construction
    if (state.mountPromise) return state.mountPromise;

    const mountJob = (async () => {
      try {
        const ghostty = await loadGhosttyWasm();
        if (state.term) return state.term;

        const term = new TerminalCtor({
          ghostty,
          cols: 100,
          rows: 30,
          fontSize: 13,
          fontFamily: 'ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, monospace',
          scrollback: 10000,
          cursorBlink: true,
          cursorStyle: "bar",
          smoothScrollDuration: 60,
          theme: currentThemePalette(),
          onLinkActivate: handleTerminalLinkActivate,
        });
        const fitAddon = new FitAddonCtor();
        term.loadAddon(fitAddon);
        termCanvasHost.textContent = "";
        term.open(termCanvasHost);
        registerSimplexLinkProviders(term);

        term.onData((data) => {
          if ((state.stickyMods.ctrl || state.stickyMods.alt) && data.length === 1) {
            const encoded = encodeAccessoryKey(data, state.stickyMods);
            clearStickyModifiers();
            sendRawTerminalInput(encoded);
            return;
          }
          sendRawTerminalInput(data);
        });

        term.onResize(({ cols, rows }) => {
          if (state.activeSession) {
            state.activeSession.cols = cols;
            state.activeSession.rows = rows;
          }
          updateTerminalChrome();
          const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
          if (state.termWs && state.termWs.readyState === wsOpenCode) {
            state.termWs.send(JSON.stringify({ type: "resize", cols, rows }));
          }
        });

        term.onSelectionChange(() => {
          updateSelectionPill();
        });

        term.attachCustomKeyEventHandler((ev) => {
          if (
            (ev.metaKey || ev.ctrlKey) &&
            !ev.altKey &&
            ev.key.toLowerCase() === "l" &&
            (ev.metaKey || ev.shiftKey)
          ) {
            ev.preventDefault();
            sendTerminalToChat();
            return true;
          }
          if ((ev.ctrlKey || ev.metaKey) && ev.key === BACKTICK_KEY) {
            ev.preventDefault();
            const bridge = getDockBridge();
            if (bridge && typeof bridge.close === "function") bridge.close();
            return true;
          }
          return false;
        });

        state.term = term;
        state.fitAddon = fitAddon;

        if (typeof ResizeObserverCtor === "function") {
          state.termResizeObserver = new ResizeObserverCtor(() => {
            scheduleFitTerminal();
          });
          state.termResizeObserver.observe(termCanvasHost);
        }

        state.wasmMount = {
          tag: "mounted",
          ghostty,
          term,
          fitAddon,
          observer: state.termResizeObserver,
        };

        scheduleFitTerminal();
        setTermOverlay("");
        return term;
      } catch (err) {
        state.wasmMount = { tag: "failed", error: err };
        throw err;
      } finally {
        state.mountPromise = null;
      }
    })();

    state.mountPromise = mountJob;
    if (state.wasmMount.tag !== "loading") {
      state.wasmMount = { tag: "mounting", promise: mountJob };
    }
    return mountJob;
  }

  function scheduleFitTerminal() {
    if (!state.active || !state.fitAddon || !state.term) return;
    clearTermResizeTimer();
    state.termResizeTimer = setTimeoutFn(() => {
      state.termResizeTimer = null;
      if (!state.active || !state.fitAddon || !state.term) return;
      if (termCanvasHost.clientWidth < 40 || termCanvasHost.clientHeight < 40) return;
      try {
        state.fitAddon.fit();
      } catch (_) {}
      updateTerminalChrome();
    }, 50);
  }

  function disconnectTerminalWs() {
    state.connGen += 1;
    if (state.termReconnectTimer) {
      clearTimeoutFn(state.termReconnectTimer);
      state.termReconnectTimer = null;
    }
    clearTermResizeTimer();
    clearRttWaiter("Terminal disconnected");
    if (state.termWs) {
      const ws = state.termWs;
      state.termWs = null;
      try {
        ws.onopen = null;
        ws.onmessage = null;
        ws.onclose = null;
        ws.onerror = null;
        ws.close(1000, "panel_closed");
      } catch (_) {}
    }
    state.termConn = { tag: "inactive", gen: state.connGen };
  }

  function connectTerminalWs(sessionId) {
    disconnectTerminalWs();
    if (!sessionId || !state.active || !WebSocketCtor) return;
    const gen = ++state.connGen;
    const url = wsUrl("/ws/terminal?session=" + encodeURIComponent(sessionId));
    const ws = new WebSocketCtor(url);
    ws.binaryType = "arraybuffer";
    let connDecoder = new TextDecoderCtor("utf-8", { fatal: false });
    state.termWs = ws;
    state.termConn = { tag: "connecting", sessionId, ws, gen, decoder: connDecoder };
    setTermOverlay("Connecting…");
    updateTerminalChrome();

    ws.onopen = () => {
      if (state.termWs !== ws || state.connGen !== gen) return;
      // ISM-19: fresh TextDecoder per connection prevents partial UTF-8 corruption across reconnects
      connDecoder = new TextDecoderCtor("utf-8", { fatal: false });
      state.termReconnectAttempt = 0;
      state.termConn = { tag: "live", sessionId, ws, gen, decoder: connDecoder };
      setTermOverlay("");
      osc8Tracker.reset();
      if (state.term) {
        state.term.reset();
      }
      updateTerminalChrome();
    };

    ws.onmessage = (event) => {
      if (state.termWs !== ws || state.connGen !== gen) return;
      if (event.data instanceof ArrayBuffer) {
        const bytes = new Uint8Array(event.data);
        const decoded = connDecoder.decode(bytes, { stream: true });
        osc8Tracker.feed(decoded);
        const foundPorts = detectLocalPorts(decoded);
        if (foundPorts.length > 0) {
          mergeDetectedPorts(foundPorts);
        }
        let matchedWaiter = null;
        if (state.rttWaiter) {
          state.rttWaiter.acc = (state.rttWaiter.acc + decoded).slice(-256);
          if (state.rttWaiter.acc.includes(state.rttWaiter.token)) {
            matchedWaiter = state.rttWaiter;
            state.rttWaiter = null;
          }
        }
        if (state.term) {
          if (matchedWaiter) {
            let echoMs = 0;
            state.term.write(bytes, () => {
              matchedWaiter.resolve({
                echoMs,
                renderMs: performance.now() - matchedWaiter.startedAt,
              });
            });
            echoMs = performance.now() - matchedWaiter.startedAt;
          } else {
            state.term.write(bytes);
          }
        }
        return;
      }
      if (typeof event.data === "string") {
        let msg = null;
        try {
          msg = JSON.parse(event.data);
        } catch (_) {
          return;
        }
        if (!msg || typeof msg !== "object") return;
        if (msg.type === "hello" && msg.session) {
          state.activeSession = msg.session;
          state.activeSessionId = msg.session.id;
          state.detectedPorts.clear();
          mergeDetectedPorts(msg.session.detectedPorts || []);
          renderDetectedPortsBar();
          updateTerminalChrome();
        } else if (msg.type === "replay_end") {
          scheduleFitTerminal();
          if (state.term) {
            state.term.scrollToBottom();
            state.term.focus();
          }
        } else if (msg.type === "ports") {
          mergeDetectedPorts(msg.detectedPorts || []);
        } else if (msg.type === "control" && state.activeSession) {
          state.activeSession.controller = msg.controller;
          updateTerminalChrome();
        } else if (msg.type === "resized" && state.activeSession) {
          state.activeSession.cols = msg.cols;
          state.activeSession.rows = msg.rows;
          updateTerminalChrome();
        } else if (msg.type === "exit" && state.activeSession) {
          state.activeSession.alive = false;
          state.activeSession.exitCode = msg.exitCode;
          state.termConn = { tag: "exited", sessionId, exitCode: msg.exitCode, gen };
          updateTerminalChrome();
        } else if (msg.type === "control_locked") {
          showLocalToast("Agent owns this terminal — click Takeover to type");
        }
      }
    };

    ws.onclose = (ev) => {
      if (state.termWs !== ws || state.connGen !== gen) return;
      state.termWs = null;
      clearTermResizeTimer();
      clearRttWaiter("Terminal WebSocket closed");
      updateTerminalChrome();

      const closeCode = ev && typeof ev.code === "number" ? ev.code : 0;
      const connTag = state.termConn.tag;
      if (
        !shouldReconnectTermClose(
          closeCode,
          state.active,
          state.activeSessionId,
          sessionId,
          state.activeSession,
          connTag
        )
      ) {
        if (closeCode === 401 || closeCode === 4401) {
          setTermOverlay("Sign in to use terminal");
          state.termConn = { tag: "inactive", gen };
        } else if (
          closeCode === 404 ||
          closeCode === 4404 ||
          connTag === "exited" ||
          (state.activeSession && state.activeSession.alive === false)
        ) {
          if (closeCode === 404 || closeCode === 4404) {
            setTermOverlay("Terminal session ended");
          }
          state.termConn = {
            tag: "exited",
            sessionId,
            exitCode: state.activeSession ? state.activeSession.exitCode : null,
            gen,
          };
        } else {
          state.termConn = { tag: "inactive", gen };
        }
        return;
      }

      const attempt = state.termReconnectAttempt++;
      const delay = Math.min(4000, 400 * Math.pow(1.6, attempt));
      setTermOverlay("Reconnecting…");
      const timer = setTimeoutFn(() => {
        state.termReconnectTimer = null;
        if (state.connGen !== gen || !state.active || state.activeSessionId !== sessionId) return;
        connectTerminalWs(sessionId);
      }, delay);
      state.termReconnectTimer = timer;
      state.termConn = { tag: "reconnecting", sessionId, attempt, timer, gen };
    };

    ws.onerror = () => {
      if (state.termWs !== ws || state.connGen !== gen) return;
      updateTerminalChrome();
    };
  }

  async function refreshTerminalSessions() {
    const res = await apiJson("/api/terminal/sessions", { method: "GET" });
    if (!res.ok || !res.data || !Array.isArray(res.data.sessions)) {
      if (res.status === 401) {
        setTermOverlay("Sign in to use terminal");
      }
      return [];
    }
    state.sessions = res.data.sessions;
    renderSessionSelect();
    return state.sessions;
  }

  async function spawnTerminalSession(opts = {}) {
    if (!state.active) return null;
    const dims = state.fitAddon ? state.fitAddon.proposeDimensions() : null;
    const payload = {
      cols: (dims && dims.cols) || (state.term && state.term.cols) || 100,
      rows: (dims && dims.rows) || (state.term && state.term.rows) || 30,
      ...opts,
    };
    const res = await apiJson("/api/terminal/sessions", {
      method: "POST",
      body: JSON.stringify(payload),
    });
    if (!res.ok || !res.data || !res.data.session) {
      const errMsg =
        (res.data && (res.data.message || res.data.error)) || "Could not spawn terminal";
      setTermOverlay(errMsg);
      showLocalToast(errMsg);
      return null;
    }
    const sess = res.data.session;
    state.activeSession = sess;
    state.activeSessionId = sess.id;
    state.termReconnectAttempt = 0;
    state.detectedPorts.clear();
    renderDetectedPortsBar();
    await refreshTerminalSessions();
    if (!state.active) return sess;
    connectTerminalWs(sess.id);
    return sess;
  }

  async function ensureTerminalReady() {
    try {
      await ensureGhosttyTerminalMounted();
    } catch (err) {
      const msg = describeGhosttyWasmError(err);
      setTermOverlay(msg);
      if (typeof console !== "undefined" && typeof console.error === "function") {
        console.error("[SimplexTerminal] " + msg, err);
      }
      return;
    }
    // ISM-20: re-check state.active after async WASM mount before fetching/spawning PTYs
    if (!state.active) return;

    const list = await refreshTerminalSessions();
    if (!state.active) return;

    const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
    if (state.activeSessionId && list.some((s) => s.id === state.activeSessionId)) {
      state.activeSession = list.find((s) => s.id === state.activeSessionId) || null;
      if (!state.termWs || state.termWs.readyState > wsOpenCode) {
        state.termReconnectAttempt = 0;
        connectTerminalWs(state.activeSessionId);
      }
      return;
    }
    const alive = list.find((s) => s.alive) || list[0];
    if (alive) {
      state.activeSession = alive;
      state.activeSessionId = alive.id;
      state.termReconnectAttempt = 0;
      renderSessionSelect();
      connectTerminalWs(alive.id);
    } else {
      await spawnTerminalSession();
    }
  }

  async function toggleTerminalController(targetController) {
    if (!state.activeSession) return;
    const next =
      targetController || (state.activeSession.controller === "agent" ? "human" : "agent");
    const res = await apiJson("/api/terminal/sessions/control", {
      method: "POST",
      body: JSON.stringify({ session: state.activeSession.id, controller: next }),
    });
    if (res.ok && res.data && res.data.session) {
      state.activeSession = res.data.session;
      updateTerminalChrome();
      showLocalToast(
        next === "human" ? "Terminal control taken over" : "Handed terminal back to agent"
      );
    }
  }

  async function killActiveTerminalSession() {
    // ISM-19: guard double-click / concurrent kill requests
    if (state.killInFlight || !state.activeSessionId) return;
    state.killInFlight = true;
    if (termKillBtn) termKillBtn.disabled = true;
    const doomedId = state.activeSessionId;
    try {
      disconnectTerminalWs();
      await apiJson("/api/terminal/sessions?session=" + encodeURIComponent(doomedId), {
        method: "DELETE",
      });
      state.activeSessionId = null;
      state.activeSession = null;
      state.termReconnectAttempt = 0;
      state.detectedPorts.clear();
      renderDetectedPortsBar();
      if (state.term) state.term.reset();
      const list = await refreshTerminalSessions();
      if (!state.active) return;
      const next = list.find((s) => s.alive);
      if (next) {
        state.activeSessionId = next.id;
        state.activeSession = next;
        renderSessionSelect();
        connectTerminalWs(next.id);
      } else {
        updateTerminalChrome();
        setTermOverlay("No active shell · Click + to start");
      }
    } finally {
      state.killInFlight = false;
      if (termKillBtn) termKillBtn.disabled = false;
    }
  }

  async function measureRtt(samples = 9) {
    await ensureTerminalReady();
    const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
    if (!state.termWs || state.termWs.readyState !== wsOpenCode) {
      throw new Error("Terminal WebSocket not connected");
    }
    const probe = (inputStr, expectedToken) =>
      new Promise((resolve, reject) => {
        const timer = setTimeoutFn(() => {
          state.rttWaiter = null;
          reject(new Error("RTT probe timeout for " + expectedToken));
        }, 4000);
        state.rttWaiter = {
          token: expectedToken,
          acc: "",
          startedAt: performance.now(),
          timer,
          reject,
          resolve: (res) => {
            clearTimeoutFn(timer);
            resolve(res);
          },
        };
        sendRawTerminalInput(inputStr);
      });
    const echoSamples = [];
    const renderSamples = [];
    for (let i = 0; i < samples; i++) {
      const token = "SX_RTT_" + i + "_" + Math.floor(Math.random() * 1e6);
      const r = await probe("printf '" + token + "\\n'\n", token);
      echoSamples.push(r.echoMs);
      renderSamples.push(r.renderMs);
    }
    const median = (arr) => {
      const s = arr.slice().sort((a, b) => a - b);
      return s[Math.floor(s.length / 2)] || 0;
    };
    return {
      samples,
      medianEchoMs: median(echoSamples),
      medianRenderMs: median(renderSamples),
      echoSamples,
      renderSamples,
    };
  }

  function switchSession(id) {
    if (!id || id === state.activeSessionId) return;
    state.activeSessionId = id;
    state.activeSession = state.sessions.find((s) => s.id === id) || null;
    // ISM-19: reset backoff counter when switching sessions
    state.termReconnectAttempt = 0;
    state.detectedPorts.clear();
    renderDetectedPortsBar();
    connectTerminalWs(id);
  }

  function activate() {
    state.active = true;
    terminalPane.classList.remove("hidden");
    terminalPane.setAttribute("aria-hidden", "false");
    ensureTerminalReady();
    scheduleFitTerminal();
  }

  function deactivate() {
    state.active = false;
    disconnectTerminalWs();
    terminalPane.classList.add("hidden");
    terminalPane.setAttribute("aria-hidden", "true");
  }

  // Controls wiring
  if (termSessionSelect) {
    termSessionSelect.addEventListener("change", () => {
      switchSession(termSessionSelect.value);
    });
  }
  if (termNewBtn) {
    termNewBtn.addEventListener("click", () => {
      spawnTerminalSession();
    });
  }
  if (termClearBtn) {
    termClearBtn.addEventListener("click", () => {
      if (state.term) state.term.clear();
    });
  }
  if (termSendChatBtn) {
    termSendChatBtn.addEventListener("click", () => {
      sendTerminalToChat();
    });
  }
  if (termSelectionPill) {
    termSelectionPill.addEventListener("click", () => {
      sendTerminalToChat();
    });
  }
  if (termControlBtn) {
    termControlBtn.addEventListener("click", () => {
      toggleTerminalController();
    });
  }
  if (termTakeoverBtn) {
    termTakeoverBtn.addEventListener("click", () => {
      toggleTerminalController("human");
    });
  }
  if (termKillBtn) {
    termKillBtn.addEventListener("click", () => {
      killActiveTerminalSession();
    });
  }

  if (termTouchToggle && termTouchBar) {
    termTouchToggle.addEventListener("click", () => {
      const collapsed = termTouchBar.classList.toggle("is-collapsed");
      termTouchToggle.setAttribute("aria-expanded", String(!collapsed));
      scheduleFitTerminal();
    });
  }
  if (termTouchBar) {
    termTouchBar.addEventListener("click", async (e) => {
      const btn = e.target && e.target.closest ? e.target.closest("button") : null;
      if (!btn) return;
      const mod = btn.getAttribute("data-term-mod");
      if (mod === "ctrl" || mod === "alt") {
        state.stickyMods[mod] = !state.stickyMods[mod];
        btn.setAttribute("aria-pressed", String(state.stickyMods[mod]));
        if (state.term) state.term.focus();
        return;
      }
      const keyName = btn.getAttribute("data-term-key");
      if (!keyName) return;
      if (keyName === "paste") {
        try {
          if (navigator.clipboard && typeof navigator.clipboard.readText === "function") {
            const clip = await navigator.clipboard.readText();
            if (clip) sendRawTerminalInput(clip);
          }
        } catch (_) {
          showLocalToast("Clipboard read denied");
        }
        return;
      }
      const seq = encodeAccessoryKey(keyName, state.stickyMods);
      clearStickyModifiers();
      if (seq) sendRawTerminalInput(seq);
      if (state.term) state.term.focus();
    });
  }

  if (typeof win.addEventListener === "function") {
    win.addEventListener("resize", () => {
      scheduleFitTerminal();
    });
  }
  if (win.visualViewport && typeof win.visualViewport.addEventListener === "function") {
    win.visualViewport.addEventListener("resize", () => {
      scheduleFitTerminal();
    });
  }

  if (typeof MutationObserverCtor === "function" && doc.documentElement) {
    const themeObserver = new MutationObserverCtor(() => {
      if (state.term) {
        state.term.options.theme = currentThemePalette();
      }
    });
    themeObserver.observe(doc.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });
  }

  function getTerminalState() {
    const bridge = getDockBridge();
    const dockState = bridge && typeof bridge.getState === "function" ? bridge.getState() : {};
    const wsOpenCode = WebSocketCtor ? WebSocketCtor.OPEN : 1;
    return {
      open: Boolean(dockState.open),
      active: state.active,
      mode: dockState.activeLensId || (state.active ? "terminal" : ""),
      splitAxis: dockState.splitAxis || "vertical",
      ghosttyLoaded: Boolean(state.ghostty),
      termOpen: Boolean(state.term),
      cols: state.term ? state.term.cols : 0,
      rows: state.term ? state.term.rows : 0,
      activeSessionId: state.activeSessionId,
      activeSession: state.activeSession,
      wsOpen: Boolean(state.termWs && state.termWs.readyState === wsOpenCode),
      detectedPorts: Array.from(state.detectedPorts.values()),
      sessionsCount: state.sessions.length,
      termConnState: state.termConn.tag,
      wasmMountState: state.wasmMount.tag,
      wasmMountError:
        state.wasmMount.tag === "failed" ? describeGhosttyWasmError(state.wasmMount.error) : null,
      termReconnectAttempt: state.termReconnectAttempt,
      killInFlight: state.killInFlight,
      hasPendingRttWaiter: Boolean(state.rttWaiter),
      hasPendingResizeTimer: Boolean(state.termResizeTimer),
    };
  }

  const api = {
    activate,
    deactivate,
    fit: scheduleFitTerminal,
    refresh: refreshTerminalSessions,
    sendInput: sendRawTerminalInput,
    sendToChat: sendTerminalToChat,
    measureRtt,
    readScreenText,
    spawnTerminalSession,
    toggleTerminalController,
    killActiveTerminalSession,
    switchSession,
    ensureGhosttyTerminalMounted,
    ensureTerminalReady,
    getState: getTerminalState,
  };

  win.SimplexTerminal = api;

  // Cohesive facade wired directly to app.js's unified Right-Dock
  win.SimplexDock = {
    open(mode, payload) {
      const bridge = getDockBridge();
      if (bridge && typeof bridge.open === "function") {
        bridge.open(mode || "terminal", payload || null);
      }
    },
    close() {
      const bridge = getDockBridge();
      if (bridge && typeof bridge.close === "function") bridge.close();
    },
    setMode(mode) {
      const bridge = getDockBridge();
      if (bridge && typeof bridge.open === "function") bridge.open(mode);
    },
    setSplitAxis(axis) {
      const bridge = getDockBridge();
      if (bridge && typeof bridge.setSplitAxis === "function") bridge.setSplitAxis(axis);
    },
    sendInput: sendRawTerminalInput,
    sendToChat: sendTerminalToChat,
    openUrlInBrowser,
    openFileAtLine,
    measureRtt,
    readScreenText,
    spawnTerminalSession,
    toggleTerminalController,
    getState: getTerminalState,
  };

  // If the user already opened Terminal or Split lens before the module finished loading, activate now!
  const bridge = getDockBridge();
  if (bridge && typeof bridge.onTerminalReady === "function") {
    bridge.onTerminalReady(api);
  }

  return api;
}

if (typeof document !== "undefined") {
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => {
      initGhosttyTerminal();
    });
  } else {
    initGhosttyTerminal();
  }
}
