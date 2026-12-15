#!/usr/bin/env node
/**
 * Real headless-browser PWA verification driver for simplex-agent.
 *
 * Uses zero external dependencies: Node.js (>= 22 native WebSocket + fetch)
 * driving a local Chrome/Chromium binary over Chrome DevTools Protocol (CDP)
 * against a live isolated `control-simplex launch` run.
 */

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const ALL_SUITES = ["auth", "boot", "interactive", "sync", "viewports", "pwa"];
const CURRENT_RUN_FILE = "/tmp/simplex-verify-current";

function printHelp() {
  const text = `Usage: verify-pwa-browser.mjs [options]

Drives the live Simplex Web PWA in a real headless Chromium/Chrome browser over CDP.

Options:
  --run-id <id>               Verification run id (defaults to active run)
  --state <path>              Path to /tmp/simplex-verify-<id>/state.json
  --suite <list>              all (default) or comma-separated subset of:
                              auth,boot,interactive,sync,viewports,pwa
  --browser <path>            Explicit Chrome/Chromium executable path
  --screenshots-dir <dir>     Directory for viewport PNG screenshots
  --desktop-screenshot <path> Explicit path to write/copy verified desktop PNG
  --mobile-screenshot <path>  Explicit path to write/copy verified mobile PNG
  --evidence <name>           Evidence basename under run evidence_dir
  --timeout <sec>             Default wait timeout in seconds (default: 15)
  -h, --help                  Show this help
`;
  process.stdout.write(text);
}

function parseArgs(argv) {
  const opts = {
    runId: null,
    statePath: null,
    suite: "all",
    browser: null,
    screenshotsDir: null,
    desktopScreenshot: null,
    mobileScreenshot: null,
    evidence: null,
    timeoutSec: 15,
    help: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") {
      opts.help = true;
    } else if (a === "--run-id") {
      opts.runId = argv[++i];
    } else if (a === "--state") {
      opts.statePath = argv[++i];
    } else if (a === "--suite") {
      opts.suite = argv[++i] || "all";
    } else if (a === "--browser") {
      opts.browser = argv[++i];
    } else if (a === "--screenshots-dir") {
      opts.screenshotsDir = argv[++i];
    } else if (a === "--desktop-screenshot") {
      opts.desktopScreenshot = argv[++i];
    } else if (a === "--mobile-screenshot") {
      opts.mobileScreenshot = argv[++i];
    } else if (a === "--evidence") {
      opts.evidence = argv[++i];
    } else if (a === "--timeout") {
      opts.timeoutSec = Number(argv[++i] || 15);
    } else {
      throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
}

function resolveState(opts) {
  let statePath = opts.statePath;
  if (!statePath) {
    let runId = opts.runId || process.env.SIMPLEX_VERIFY_RUN_ID || "";
    if (!runId && fs.existsSync(CURRENT_RUN_FILE)) {
      runId = fs.readFileSync(CURRENT_RUN_FILE, "utf8").trim();
    }
    if (!runId) {
      throw new Error(
        "No active verification run found. Pass --run-id <id>, --state <path>, or run `control-simplex launch` first."
      );
    }
    statePath = `/tmp/simplex-verify-${runId}/state.json`;
  }
  if (!fs.existsSync(statePath)) {
    throw new Error(`State file not found: ${statePath}`);
  }
  return JSON.parse(fs.readFileSync(statePath, "utf8"));
}

function resolveSuites(raw) {
  const parts = String(raw || "all")
    .split(",")
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
  if (parts.length === 0 || parts.includes("all")) {
    return [...ALL_SUITES];
  }
  for (const p of parts) {
    if (!ALL_SUITES.includes(p)) {
      throw new Error(`Unknown suite "${p}". Valid suites: all, ${ALL_SUITES.join(", ")}`);
    }
  }
  return parts;
}

function isExecutableFile(filePath) {
  try {
    fs.accessSync(filePath, fs.constants.X_OK);
    return fs.statSync(filePath).isFile();
  } catch {
    return false;
  }
}

function findInPath(cmd) {
  const res = spawnSync("which", [cmd], { encoding: "utf8" });
  if (res.status === 0) {
    const found = (res.stdout || "").trim().split("\n")[0];
    if (found && isExecutableFile(found)) return found;
  }
  return null;
}

function findPlaywrightChromium() {
  const roots = [
    path.join(os.homedir(), "Library", "Caches", "ms-playwright"),
    path.join(os.homedir(), ".cache", "ms-playwright"),
  ];
  for (const root of roots) {
    if (!fs.existsSync(root)) continue;
    let entries = [];
    try {
      entries = fs
        .readdirSync(root)
        .filter((name) => name.startsWith("chromium"))
        .sort()
        .reverse();
    } catch {
      continue;
    }
    for (const dir of entries) {
      const candidates = [
        path.join(root, dir, "chrome-mac-arm64", "Google Chrome for Testing.app", "Contents", "MacOS", "Google Chrome for Testing"),
        path.join(root, dir, "chrome-mac", "Chromium.app", "Contents", "MacOS", "Chromium"),
        path.join(root, dir, "chrome-linux", "chrome"),
        path.join(root, dir, "chrome-linux64", "chrome"),
      ];
      for (const c of candidates) {
        if (isExecutableFile(c)) return c;
      }
    }
  }
  return null;
}

function findBrowserBinary(explicitPath) {
  const searched = [];
  if (explicitPath) {
    searched.push(explicitPath);
    if (isExecutableFile(explicitPath)) return { path: explicitPath, searched };
    return { path: null, searched };
  }

  for (const envVar of ["SIMPLEX_VERIFY_BROWSER", "CHROME_BIN"]) {
    const val = process.env[envVar];
    if (val) {
      searched.push(`$${envVar}=${val}`);
      if (isExecutableFile(val)) return { path: val, searched };
    }
  }

  const macCandidates = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  ];
  for (const c of macCandidates) {
    searched.push(c);
    if (isExecutableFile(c)) return { path: c, searched };
  }

  const pathNames = [
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "brave-browser",
    "microsoft-edge",
  ];
  for (const name of pathNames) {
    searched.push(`PATH:${name}`);
    const found = findInPath(name);
    if (found) return { path: found, searched };
  }

  searched.push("ms-playwright cache");
  const pw = findPlaywrightChromium();
  if (pw) return { path: pw, searched };

  return { path: null, searched };
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      const port = typeof addr === "object" && addr ? addr.port : 0;
      srv.close(() => resolve(port));
    });
  });
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitForHttpJson(url, timeoutMs = 10000) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const resp = await fetch(url);
      if (resp.ok) return await resp.json();
      lastErr = new Error(`HTTP ${resp.status}`);
    } catch (err) {
      lastErr = err;
    }
    await sleep(100);
  }
  throw new Error(`Timed out waiting for ${url}: ${lastErr ? lastErr.message : "unknown"}`);
}

// ---------------------------------------------------------------------------
// Minimal CDP multiplexer over Node native WebSocket
// ---------------------------------------------------------------------------

class CdpConnection {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map(); // sessionId (or "") -> Set<fn>
  }

  async connect() {
    await new Promise((resolve, reject) => {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      ws.addEventListener("open", () => resolve());
      ws.addEventListener("error", (ev) => reject(new Error(`CDP WebSocket error: ${ev.message || "connection failed"}`)));
      ws.addEventListener("close", () => {
        for (const [, p] of this.pending) {
          p.reject(new Error("CDP connection closed"));
        }
        this.pending.clear();
      });
      ws.addEventListener("message", (ev) => {
        let msg;
        try {
          msg = JSON.parse(typeof ev.data === "string" ? ev.data : Buffer.from(ev.data).toString("utf8"));
        } catch {
          return;
        }
        if (msg.id) {
          const p = this.pending.get(msg.id);
          if (p) {
            this.pending.delete(msg.id);
            if (msg.error) {
              p.reject(new Error(`CDP ${p.method} failed: ${msg.error.message} (${msg.error.code})`));
            } else {
              p.resolve(msg.result || {});
            }
          }
          return;
        }
        const key = msg.sessionId || "";
        const set = this.listeners.get(key);
        if (set) {
          for (const fn of set) fn(msg.method, msg.params || {});
        }
      });
    });
  }

  send(method, params = {}, sessionId = undefined) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      return Promise.reject(new Error(`CDP socket not open for ${method}`));
    }
    const id = this.nextId++;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify(payload));
    });
  }

  onEvent(sessionId, fn) {
    const key = sessionId || "";
    if (!this.listeners.has(key)) this.listeners.set(key, new Set());
    this.listeners.get(key).add(fn);
    return () => {
      const s = this.listeners.get(key);
      if (s) s.delete(fn);
    };
  }

  close() {
    if (this.ws) {
      try {
        this.ws.close();
      } catch {
        // ignore
      }
      this.ws = null;
    }
  }
}

class PageSession {
  constructor(cdp, targetId, sessionId, browserContextId = null) {
    this.cdp = cdp;
    this.targetId = targetId;
    this.sessionId = sessionId;
    this.browserContextId = browserContextId;
    this.requests = new Map();
    this.allowNetworkFailures = false;
    this.expectedHttpErrorPredicates = [];
    this.resetHygiene();
    this._unsub = this.cdp.onEvent(this.sessionId, (method, params) => this._onEvent(method, params));
  }

  resetHygiene() {
    this.pageErrors = [];
    this.consoleErrors = [];
    this.logErrors = [];
    this.failedRequests = [];
    this.httpErrorResponses = [];
    this.expectedHttpErrorsSeen = [];
  }

  allowExpectedHttpError(pred) {
    this.expectedHttpErrorPredicates.push(pred);
  }

  clearExpectedHttpErrors() {
    this.expectedHttpErrorPredicates = [];
  }

  _isExpectedHttpError(url, status) {
    return this.expectedHttpErrorPredicates.some((fn) => {
      try {
        return Boolean(fn(url, status));
      } catch {
        return false;
      }
    });
  }

  _onEvent(method, params) {
    if (method === "Runtime.exceptionThrown") {
      const det = params.exceptionDetails || {};
      const desc =
        (det.exception && (det.exception.description || det.exception.value)) ||
        det.text ||
        "Uncaught exception";
      this.pageErrors.push({
        text: det.text || "",
        description: String(desc),
        url: det.url || "",
        line: det.lineNumber ?? null,
      });
    } else if (method === "Runtime.consoleAPICalled") {
      if (params.type === "error") {
        const text = (params.args || [])
          .map((a) => (a.value !== undefined ? String(a.value) : a.description || a.type))
          .join(" ");
        this.consoleErrors.push(text);
      }
    } else if (method === "Log.entryAdded") {
      const entry = params.entry || {};
      if (entry.level === "error") {
        if (
          this.allowNetworkFailures &&
          (entry.source === "network" || /ERR_INTERNET_DISCONNECTED|Failed to load resource/i.test(entry.text || ""))
        ) {
          return;
        }
        if (
          entry.source === "network" &&
          entry.url &&
          /401/.test(entry.text || "") &&
          this._isExpectedHttpError(entry.url, 401)
        ) {
          return;
        }
        this.logErrors.push({
          source: entry.source || "",
          text: entry.text || "",
          url: entry.url || "",
        });
      }
    } else if (method === "Network.requestWillBeSent") {
      if (params.requestId && params.request) {
        this.requests.set(params.requestId, {
          url: params.request.url,
          method: params.request.method,
          type: params.type || "",
        });
      }
    } else if (method === "Network.responseReceived") {
      const resp = params.response || {};
      const status = Number(resp.status || 0);
      const url = resp.url || "";
      if (status >= 400) {
        if (this._isExpectedHttpError(url, status)) {
          this.expectedHttpErrorsSeen.push({ url, status });
        } else {
          this.httpErrorResponses.push({ url, status, statusText: resp.statusText || "" });
        }
      }
    } else if (method === "Network.loadingFailed") {
      if (this.allowNetworkFailures || params.canceled) return;
      const req = this.requests.get(params.requestId) || {};
      this.failedRequests.push({
        url: req.url || "",
        method: req.method || "",
        type: params.type || req.type || "",
        errorText: params.errorText || "",
      });
    }
  }

  send(method, params = {}) {
    return this.cdp.send(method, params, this.sessionId);
  }

  async init() {
    await this.send("Page.enable");
    await this.send("Runtime.enable");
    await this.send("Log.enable");
    await this.send("Network.enable");
    await this.send("DOM.enable");
  }

  async navigate(url, waitLoadMs = 10000) {
    let loaded = false;
    const unsub = this.cdp.onEvent(this.sessionId, (method) => {
      if (method === "Page.loadEventFired") loaded = true;
    });
    try {
      await this.send("Page.navigate", { url });
      const deadline = Date.now() + waitLoadMs;
      while (!loaded && Date.now() < deadline) {
        await sleep(30);
      }
    } finally {
      unsub();
    }
  }

  async reload(waitLoadMs = 10000) {
    let loaded = false;
    const unsub = this.cdp.onEvent(this.sessionId, (method) => {
      if (method === "Page.loadEventFired") loaded = true;
    });
    try {
      await this.send("Page.reload", { ignoreCache: false });
      const deadline = Date.now() + waitLoadMs;
      while (!loaded && Date.now() < deadline) {
        await sleep(30);
      }
    } finally {
      unsub();
    }
  }

  async evaluate(expression) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      const det = res.exceptionDetails;
      const msg =
        (det.exception && (det.exception.description || det.exception.value)) ||
        det.text ||
        "Evaluation error";
      throw new Error(`Page evaluate failed: ${msg}`);
    }
    return res.result ? res.result.value : undefined;
  }

  async waitFor(expression, { timeoutMs = 15000, intervalMs = 60, label = "condition" } = {}) {
    const deadline = Date.now() + timeoutMs;
    let lastVal = undefined;
    let lastErr = null;
    while (Date.now() < deadline) {
      try {
        lastVal = await this.evaluate(expression);
        if (lastVal) return lastVal;
        lastErr = null;
      } catch (err) {
        lastErr = err;
      }
      await sleep(intervalMs);
    }
    throw new Error(
      `Timed out after ${timeoutMs}ms waiting for ${label} (lastVal=${JSON.stringify(lastVal)}${lastErr ? `, err=${lastErr.message}` : ""})`
    );
  }

  async click(selector, { timeoutMs = 10000 } = {}) {
    const rect = await this.waitFor(
      `(() => {
        const el = document.querySelector(${JSON.stringify(selector)});
        if (!el) return null;
        el.scrollIntoView({ block: "center", inline: "center" });
        const r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return null;
        const style = getComputedStyle(el);
        if (style.display === "none" || style.visibility === "hidden") return null;
        return { x: r.left + r.width / 2, y: r.top + r.height / 2, width: r.width, height: r.height };
      })()`,
      { timeoutMs, label: `visible clickable element ${selector}` }
    );
    await this.send("Input.dispatchMouseEvent", {
      type: "mouseMoved",
      x: rect.x,
      y: rect.y,
    });
    await this.send("Input.dispatchMouseEvent", {
      type: "mousePressed",
      x: rect.x,
      y: rect.y,
      button: "left",
      clickCount: 1,
    });
    await this.send("Input.dispatchMouseEvent", {
      type: "mouseReleased",
      x: rect.x,
      y: rect.y,
      button: "left",
      clickCount: 1,
    });
    return rect;
  }

  async setInputValue(selector, text, { timeoutMs = 10000, clearFirst = true } = {}) {
    await this.click(selector, { timeoutMs });
    if (clearFirst) {
      await this.evaluate(`(() => {
        const el = document.querySelector(${JSON.stringify(selector)});
        if (!el) return false;
        el.focus();
        el.value = "";
        el.dispatchEvent(new Event("input", { bubbles: true }));
        return true;
      })()`);
    }
    if (text) {
      await this.send("Input.insertText", { text });
    }
    const actual = await this.evaluate(`(() => {
      const el = document.querySelector(${JSON.stringify(selector)});
      return el ? el.value : null;
    })()`);
    if (actual !== text) {
      // Fallback if insertText was dropped by focus race
      await this.evaluate(`(() => {
        const el = document.querySelector(${JSON.stringify(selector)});
        if (!el) throw new Error("Missing element " + ${JSON.stringify(selector)});
        el.focus();
        el.value = ${JSON.stringify(text)};
        el.dispatchEvent(new Event("input", { bubbles: true }));
      })()`);
    }
  }

  async setViewport({ width, height, deviceScaleFactor = 2, mobile = false }) {
    await this.send("Emulation.setDeviceMetricsOverride", {
      width,
      height,
      deviceScaleFactor,
      mobile,
    });
    await this.send("Emulation.setTouchEmulationEnabled", {
      enabled: Boolean(mobile),
      maxTouchPoints: mobile ? 5 : 1,
    });
    await this.evaluate(`(() => {
      window.dispatchEvent(new Event("resize"));
      return new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    })()`);
  }

  async screenshot(outPath) {
    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    const res = await this.send("Page.captureScreenshot", { format: "png" });
    const buf = Buffer.from(res.data, "base64");
    fs.writeFileSync(outPath, buf);
    return { path: outPath, bytes: buf.length };
  }

  async getCookies(urls) {
    const res = await this.send("Network.getCookies", { urls });
    return res.cookies || [];
  }

  async setOffline(offline) {
    this.allowNetworkFailures = Boolean(offline);
    await this.send("Network.emulateNetworkConditions", {
      offline: Boolean(offline),
      latency: 0,
      downloadThroughput: offline ? 0 : -1,
      uploadThroughput: offline ? 0 : -1,
    });
  }

  hygieneSummary() {
    const clean =
      this.pageErrors.length === 0 &&
      this.consoleErrors.length === 0 &&
      this.logErrors.length === 0 &&
      this.failedRequests.length === 0 &&
      this.httpErrorResponses.length === 0;
    return {
      clean,
      page_errors: [...this.pageErrors],
      console_errors: [...this.consoleErrors],
      log_errors: [...this.logErrors],
      failed_requests: [...this.failedRequests],
      http_error_responses: [...this.httpErrorResponses],
      expected_http_errors_seen: [...this.expectedHttpErrorsSeen],
    };
  }

  async close() {
    this._unsub();
    try {
      await this.cdp.send("Target.closeTarget", { targetId: this.targetId });
    } catch {
      // ignore
    }
    if (this.browserContextId) {
      try {
        await this.cdp.send("Target.disposeBrowserContext", {
          browserContextId: this.browserContextId,
        });
      } catch {
        // ignore
      }
    }
  }
}

async function launchChrome(browserPath) {
  const debugPort = await getFreePort();
  const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "simplex-pwa-chrome-"));
  const stderrChunks = [];
  const args = [
    "--headless=new",
    `--remote-debugging-port=${debugPort}`,
    `--user-data-dir=${profileDir}`,
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-background-networking",
    "--disable-sync",
    "--disable-default-apps",
    "--disable-extensions",
    "--disable-component-update",
    "--mute-audio",
    "--window-size=1440,900",
    "about:blank",
  ];
  const proc = spawn(browserPath, args, {
    stdio: ["ignore", "ignore", "pipe"],
  });
  proc.stderr.on("data", (d) => stderrChunks.push(d.toString("utf8")));

  const cleanup = async () => {
    if (proc.exitCode === null && !proc.killed) {
      try {
        proc.kill("SIGTERM");
      } catch {
        // ignore
      }
      const end = Date.now() + 3000;
      while (proc.exitCode === null && Date.now() < end) {
        await sleep(50);
      }
      if (proc.exitCode === null) {
        try {
          proc.kill("SIGKILL");
        } catch {
          // ignore
        }
      }
    }
    try {
      fs.rmSync(profileDir, { recursive: true, force: true });
    } catch {
      // ignore
    }
  };

  try {
    const version = await waitForHttpJson(`http://127.0.0.1:${debugPort}/json/version`, 12000);
    const cdp = new CdpConnection(version.webSocketDebuggerUrl);
    await cdp.connect();
    return { proc, cdp, version, debugPort, profileDir, cleanup, stderrChunks };
  } catch (err) {
    await cleanup();
    const tail = stderrChunks.join("").slice(-600);
    throw new Error(`Failed to start headless browser (${browserPath}): ${err.message}\n${tail}`);
  }
}

async function openPage(cdp, { incognito = false } = {}) {
  let browserContextId = null;
  if (incognito) {
    const ctx = await cdp.send("Target.createBrowserContext", {});
    browserContextId = ctx.browserContextId;
  }
  const createParams = { url: "about:blank" };
  if (browserContextId) createParams.browserContextId = browserContextId;
  const { targetId } = await cdp.send("Target.createTarget", createParams);
  const { sessionId } = await cdp.send("Target.attachToTarget", {
    targetId,
    flatten: true,
  });
  const page = new PageSession(cdp, targetId, sessionId, browserContextId);
  await page.init();
  await page.send("Page.bringToFront");
  await page.setViewport({ width: 1440, height: 900, deviceScaleFactor: 2, mobile: false });
  return page;
}

// ---------------------------------------------------------------------------
// Local provider stub & control.sock helpers
// ---------------------------------------------------------------------------

async function loadProviderScenario(state, steps, { clearRequests = false } = {}) {
  const base = state.provider_base || (state.provider_url ? state.provider_url.replace(/\/v1$/, "") : null);
  if (!base) {
    throw new Error("Run does not have a local programmable provider stub (launched with --live-provider).");
  }
  const resp = await fetch(`${base}/_control/queue`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ steps, replace: true, clear_requests: clearRequests }),
  });
  if (!resp.ok) {
    throw new Error(`Failed to load provider scenario: HTTP ${resp.status} ${await resp.text()}`);
  }
  return await resp.json();
}

async function resetProviderScenario(state, { clearRequests = false } = {}) {
  const base = state.provider_base || (state.provider_url ? state.provider_url.replace(/\/v1$/, "") : null);
  if (!base) return;
  await fetch(`${base}/_control/reset`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ clear_requests: clearRequests }),
  });
}

class ControlSockClient {
  constructor(sockPath) {
    this.sockPath = sockPath;
    this.socket = null;
    this.buf = "";
    this.frames = [];
    this.waiters = [];
  }

  async connect(clientId = "verify-browser-sync-sock") {
    await new Promise((resolve, reject) => {
      const s = net.createConnection(this.sockPath);
      this.socket = s;
      s.setEncoding("utf8");
      s.once("connect", resolve);
      s.once("error", reject);
      s.on("data", (chunk) => {
        this.buf += chunk;
        let idx;
        while ((idx = this.buf.indexOf("\n")) >= 0) {
          const line = this.buf.slice(0, idx).trim();
          this.buf = this.buf.slice(idx + 1);
          if (!line) continue;
          try {
            const obj = JSON.parse(line);
            this.frames.push(obj);
            this._notifyWaiters();
          } catch {
            // ignore non-JSON line
          }
        }
      });
    });
    this.send({ op: "subscribe", client_id: clientId });
    await this.waitForFrame((f) => f.type === "snapshot", 5000, "control.sock initial snapshot");
  }

  send(obj) {
    this.socket.write(JSON.stringify(obj) + "\n");
  }

  _notifyWaiters() {
    const remaining = [];
    for (const w of this.waiters) {
      const found = this.frames.slice(w.fromIndex).find(w.pred);
      if (found) {
        clearTimeout(w.timer);
        w.resolve(found);
      } else {
        remaining.push(w);
      }
    }
    this.waiters = remaining;
  }

  waitForFrame(pred, timeoutMs = 8000, label = "control.sock frame", fromIndex = 0) {
    const existing = this.frames.slice(fromIndex).find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiters = this.waiters.filter((x) => x !== entry);
        reject(new Error(`Timed out after ${timeoutMs}ms waiting for ${label}`));
      }, timeoutMs);
      const entry = { pred, resolve, reject, timer, fromIndex };
      this.waiters.push(entry);
    });
  }

  close() {
    if (this.socket) {
      try {
        this.socket.end();
        this.socket.destroy();
      } catch {
        // ignore
      }
      this.socket = null;
    }
  }
}

// ---------------------------------------------------------------------------
// Assertion helper & verification suites
// ---------------------------------------------------------------------------

function assert(cond, msg) {
  if (!cond) throw new Error(`Assertion failed: ${msg}`);
}

async function waitForConnected(page, timeoutMs) {
  await page.waitFor(
    `(() => {
      const gate = document.getElementById("authGate");
      const label = document.getElementById("railStatusLabel");
      return Boolean(gate && gate.classList.contains("hidden") && label && label.textContent.trim() === "Connected");
    })()`,
    { timeoutMs, label: "authenticated WebSocket Connected state" }
  );
}

async function ensureMainAuthenticatedPage(cdp, state, existingPage, timeoutMs) {
  if (existingPage) {
    await waitForConnected(existingPage, timeoutMs);
    return existingPage;
  }
  const page = await openPage(cdp, { incognito: false });
  await page.navigate(`${state.web_url}/#token=${encodeURIComponent(state.web_token)}`, timeoutMs);
  await waitForConnected(page, timeoutMs);
  return page;
}

async function runSuiteAuth(cdp, state, timeoutMs) {
  const checks = {};

  // 1. Unauthenticated gate without token (isolated incognito context)
  const unauthPage = await openPage(cdp, { incognito: true });
  try {
    unauthPage.allowExpectedHttpError((url, status) => url.includes("/api/auth/check") && status === 401);
    await unauthPage.navigate(`${state.web_url}/`, timeoutMs);
    await unauthPage.waitFor(
      `(() => {
        const gate = document.getElementById("authGate");
        const input = document.getElementById("authTokenInput");
        const btn = document.getElementById("authSubmitBtn");
        return Boolean(gate && !gate.classList.contains("hidden") && input && btn);
      })()`,
      { timeoutMs, label: "unauthenticated #authGate visible" }
    );
    const unauthState = await unauthPage.evaluate(`(() => {
      const gate = document.getElementById("authGate");
      const label = document.getElementById("railStatusLabel");
      return {
        gateVisible: !gate.classList.contains("hidden"),
        statusLabel: label ? label.textContent.trim() : "",
        inputVisible: Boolean(document.getElementById("authTokenInput")?.offsetParent !== null),
      };
    })()`);
    const unauthHygiene = unauthPage.hygieneSummary();
    assert(unauthState.gateVisible, "#authGate must be visible without token");
    assert(unauthState.statusLabel === "Disconnected", `Expected Disconnected without token, got ${unauthState.statusLabel}`);
    assert(unauthHygiene.expected_http_errors_seen.some((e) => e.url.includes("/api/auth/check") && e.status === 401), "Expected /api/auth/check 401");
    assert(unauthHygiene.clean, `Unexpected errors on unauthenticated load: ${JSON.stringify(unauthHygiene)}`);
    checks.unauthenticated_gate = { ...unauthState, expected_401_seen: true };
  } finally {
    await unauthPage.close();
  }

  // 2. Pairing via /#token=..., hash scrubbing, HttpOnly cookie, and persistence across reload
  const pairPage = await openPage(cdp, { incognito: true });
  try {
    await pairPage.navigate(`${state.web_url}/#token=${encodeURIComponent(state.web_token)}`, timeoutMs);
    await waitForConnected(pairPage, timeoutMs);

    const afterPair = await pairPage.evaluate(`(() => ({
      href: window.location.href,
      hash: window.location.hash,
      docCookie: document.cookie,
      gateHidden: document.getElementById("authGate")?.classList.contains("hidden") || false,
      statusLabel: document.getElementById("railStatusLabel")?.textContent?.trim() || "",
    }))()`);
    assert(afterPair.hash === "", `URL hash was not scrubbed: ${afterPair.hash}`);
    assert(!afterPair.href.includes(state.web_token), "Token remained in window.location.href");
    assert(afterPair.gateHidden, "#authGate was not dismissed after #token pairing");
    assert(!afterPair.docCookie.includes("simplex_session"), "HttpOnly simplex_session cookie must not be readable via document.cookie");

    const cookies = await pairPage.getCookies([state.web_url]);
    const sessionCookie = cookies.find((c) => c.name === "simplex_session");
    assert(Boolean(sessionCookie), "simplex_session cookie missing from browser cookie jar");
    assert(sessionCookie.httpOnly === true, `Expected httpOnly=true, got ${sessionCookie.httpOnly}`);
    assert(sessionCookie.sameSite === "Strict", `Expected sameSite=Strict, got ${sessionCookie.sameSite}`);

    // Reload without hash token and verify cookie persists session
    await pairPage.reload(timeoutMs);
    await waitForConnected(pairPage, timeoutMs);
    const afterReload = await pairPage.evaluate(`(() => ({
      href: window.location.href,
      hash: window.location.hash,
      gateHidden: document.getElementById("authGate")?.classList.contains("hidden") || false,
      statusLabel: document.getElementById("railStatusLabel")?.textContent?.trim() || "",
    }))()`);
    assert(afterReload.gateHidden && afterReload.statusLabel === "Connected", "Session did not persist across reload");

    const pairHygiene = pairPage.hygieneSummary();
    assert(pairHygiene.clean, `Unexpected errors during pairing/reload: ${JSON.stringify(pairHygiene)}`);

    checks.hash_pairing_and_reload = {
      hash_scrubbed: afterPair.hash === "",
      token_absent_from_href: !afterPair.href.includes(state.web_token),
      gate_dismissed: afterPair.gateHidden,
      cookie_http_only: sessionCookie.httpOnly,
      cookie_same_site: sessionCookie.sameSite,
      cookie_hidden_from_js: !afterPair.docCookie.includes("simplex_session"),
      reload_persisted: afterReload.gateHidden && afterReload.statusLabel === "Connected",
    };
  } finally {
    await pairPage.close();
  }

  return checks;
}

async function runSuiteBoot(page, state, timeoutMs) {
  await waitForConnected(page, timeoutMs);
  const bootInfo = await page.evaluate(`(() => ({
    title: document.title,
    theme: document.documentElement.getAttribute("data-theme"),
    gateHidden: document.getElementById("authGate")?.classList.contains("hidden") || false,
    statusLabel: document.getElementById("railStatusLabel")?.textContent?.trim() || "",
    hasComposer: Boolean(document.getElementById("composerInput")),
    hasWorkNav: Boolean(document.getElementById("navWork")),
    hasStream: Boolean(document.getElementById("streamInner")),
  }))()`);
  const hygiene = page.hygieneSummary();
  assert(bootInfo.title === "Simplex", `Unexpected title: ${bootInfo.title}`);
  assert(bootInfo.gateHidden, "#authGate should be hidden after authenticated boot");
  assert(bootInfo.statusLabel === "Connected", `Expected Connected, got ${bootInfo.statusLabel}`);
  assert(bootInfo.hasComposer && bootInfo.hasWorkNav && bootInfo.hasStream, "Missing core PWA shell elements");
  assert(hygiene.clean, `Boot hygiene check failed: ${JSON.stringify(hygiene)}`);
  return { boot: bootInfo, hygiene };
}

async function runSuiteInteractive(page, state, timeoutMs) {
  const checks = {};

  // -------------------------------------------------------------------------
  // 3a. Live streamed output + 3 consecutive tool calls -> auto-fold group + card toggle
  // -------------------------------------------------------------------------
  const notesPath = path.join(state.workspace, "notes.txt");
  const readmePath = path.join(state.workspace, "README.md");
  await loadProviderScenario(
    state,
    [
      {
        tool_calls: [
          {
            id: "pwa_tc_1",
            name: "codemode",
            arguments: {
              code: `return { step: 1, notes: readFile(${JSON.stringify(notesPath)}).trim() };`,
              reasoning: "Inspect workspace notes.txt for step 1",
            },
          },
        ],
      },
      {
        tool_calls: [
          {
            id: "pwa_tc_2",
            name: "codemode",
            arguments: {
              code: 'return await bash("printf pwa-step-2-ok");',
              reasoning: "Run shell probe for step 2",
            },
          },
        ],
      },
      {
        tool_calls: [
          {
            id: "pwa_tc_3",
            name: "codemode",
            arguments: {
              code: `return { step: 3, readme: readFile(${JSON.stringify(readmePath)}).trim().split("\\n")[0] };`,
              reasoning: "Read workspace README header for step 3",
            },
          },
        ],
      },
      {
        content_chunks: [
          "Live streamed response: ",
          "checked `notes.txt` and `README.md` ",
          "across 3 tool steps. ",
          "PWA_STREAM_VERIFIED_OK",
        ],
        chunk_delay_ms: 45,
      },
    ],
    { clearRequests: true }
  );

  await page.setInputValue("#composerInput", "Run 3-step tool verification in PWA");
  await page.click("#sendBtn");

  // Wait for final streamed reply to appear and turn to become idle
  await page.waitFor(
    `(() => {
      const text = document.getElementById("streamInner")?.innerText || "";
      const stopHidden = document.getElementById("stopBtn")?.classList.contains("hidden");
      return text.includes("PWA_STREAM_VERIFIED_OK") && stopHidden;
    })()`,
    { timeoutMs, label: "streamed reply PWA_STREAM_VERIFIED_OK and idle turn" }
  );

  // Verify 3 consecutive completed tool cards auto-folded into .tool-step-group
  const groupBefore = await page.evaluate(`(() => {
    const group = document.querySelector(".tool-step-group");
    if (!group) return null;
    const toggle = group.querySelector(".tool-step-group-toggle");
    const cards = group.querySelectorAll(".tool-card");
    return {
      expanded: group.classList.contains("expanded"),
      ariaExpanded: toggle?.getAttribute("aria-expanded"),
      title: group.querySelector(".tool-step-group-title")?.textContent?.trim() || "",
      cardCount: cards.length,
    };
  })()`);
  assert(Boolean(groupBefore), "Expected .tool-step-group to auto-fold 3 consecutive completed tool cards");
  assert(groupBefore.expanded === false, "Expected .tool-step-group to start collapsed");
  assert(groupBefore.cardCount >= 3, `Expected >= 3 cards in .tool-step-group, got ${groupBefore.cardCount}`);

  // Expand the tool-step-group via real click
  await page.click('.tool-step-group .tool-step-group-toggle');
  const groupAfter = await page.evaluate(`(() => {
    const group = document.querySelector(".tool-step-group");
    return {
      expanded: group?.classList.contains("expanded") || false,
      ariaExpanded: group?.querySelector(".tool-step-group-toggle")?.getAttribute("aria-expanded"),
    };
  })()`);
  assert(groupAfter.expanded === true && groupAfter.ariaExpanded === "true", "Tool step group did not expand on click");

  // Expand and collapse an individual .tool-card inside the group
  const cardBefore = await page.evaluate(`(() => {
    const card = document.querySelector(".tool-step-group .tool-card");
    if (!card) return null;
    const toggle = card.querySelector(".tool-card-toggle");
    return {
      open: card.classList.contains("open"),
      ariaExpanded: toggle?.getAttribute("aria-expanded"),
      bodyTextLen: (card.querySelector(".tool-card-body")?.textContent || "").trim().length,
    };
  })()`);
  assert(Boolean(cardBefore), "Expected at least one .tool-card inside expanded group");
  await page.click(".tool-step-group .tool-card .tool-card-toggle");
  const cardToggled = await page.evaluate(`(() => {
    const card = document.querySelector(".tool-step-group .tool-card");
    return {
      open: card?.classList.contains("open") || false,
      ariaExpanded: card?.querySelector(".tool-card-toggle")?.getAttribute("aria-expanded"),
      bodyTextLen: (card?.querySelector(".tool-card-body")?.textContent || "").trim().length,
    };
  })()`);
  assert(cardToggled.open !== cardBefore.open, "Clicking .tool-card-toggle did not toggle open state");
  assert(cardToggled.bodyTextLen > 0, "Expanded .tool-card-body was empty");

  // Toggle individual card back
  await page.click(".tool-step-group .tool-card .tool-card-toggle");
  const cardRestored = await page.evaluate(`(() => {
    const card = document.querySelector(".tool-step-group .tool-card");
    return card?.classList.contains("open") || false;
  })()`);
  assert(cardRestored === cardBefore.open, "Second click on .tool-card-toggle did not restore state");

  checks.stream_and_tool_cards = {
    stream_marker_rendered: true,
    tool_step_group_title: groupBefore.title,
    tool_step_group_cards: groupBefore.cardCount,
    tool_step_group_auto_folded: !groupBefore.expanded,
    tool_step_group_expanded_on_click: groupAfter.expanded,
    tool_card_toggled: cardBefore.open !== cardToggled.open && cardRestored === cardBefore.open,
    tool_card_body_bytes: cardToggled.bodyTextLen,
  };

  // -------------------------------------------------------------------------
  // 3b. Mid-turn cancel from the UI (#stopBtn)
  // -------------------------------------------------------------------------
  const slowReasoning = [
    "Thinking live step 1... ",
    "Thinking live step 2... ",
    "Thinking live step 3... ",
    "Thinking live step 4... ",
  ];
  const slowChunks = Array.from({ length: 24 }, (_, idx) => `cancel-tok-${idx + 1} `);
  await loadProviderScenario(
    state,
    [
      {
        reasoning_chunks: slowReasoning,
        content_chunks: slowChunks,
        chunk_delay_ms: 160,
      },
    ],
    { clearRequests: false }
  );

  await page.setInputValue("#composerInput", "Stream slowly so UI can cancel mid-turn");
  await page.click("#sendBtn");

  // Wait for active turn (#stopBtn visible) AND live streamed reasoning delta in DOM
  await page.waitFor(
    `(() => {
      const stopBtn = document.getElementById("stopBtn");
      const text = document.getElementById("streamInner")?.innerText || "";
      return Boolean(stopBtn && !stopBtn.classList.contains("hidden") && text.includes("Thinking live step 1"));
    })()`,
    { timeoutMs, label: "active streaming turn with visible #stopBtn and live reasoning delta" }
  );

  await page.click("#stopBtn");

  await page.waitFor(
    `(() => {
      const stopBtn = document.getElementById("stopBtn");
      const text = document.getElementById("streamInner")?.innerText || "";
      return Boolean(stopBtn && stopBtn.classList.contains("hidden") && text.includes("[cancelled]"));
    })()`,
    { timeoutMs, label: "turn cancelled state with [cancelled] notice" }
  );

  await sleep(350);
  const cancelCheck = await page.evaluate(`(() => {
    const text = document.getElementById("streamInner")?.innerText || "";
    return {
      sawLiveReasoning: text.includes("Thinking live step 1"),
      sawCancelledNotice: text.includes("[cancelled]"),
      avoidedLateChunk: !text.includes("cancel-tok-24"),
      stopHidden: document.getElementById("stopBtn")?.classList.contains("hidden") || false,
    };
  })()`);
  assert(
    cancelCheck.sawLiveReasoning && cancelCheck.sawCancelledNotice && cancelCheck.avoidedLateChunk && cancelCheck.stopHidden,
    `Mid-turn cancel verification failed: ${JSON.stringify(cancelCheck)}`
  );
  checks.mid_turn_cancel = cancelCheck;

  // -------------------------------------------------------------------------
  // 3c. Work dashboard `needs_you` delegation approval flow
  // -------------------------------------------------------------------------
  await loadProviderScenario(
    state,
    [
      {
        match_contains: "PWA_DELEGATE_APPROVAL_TEST",
        tool_calls: [
          {
            id: "pwa_dlg_start",
            name: "codemode",
            arguments: {
              code: "return delegate.start({ title: 'PWA Approval Audit', goal: 'Audit notes and request PWA approval' });",
              reasoning: "Start delegated audit requiring user approval",
            },
          },
        ],
      },
      {
        match_contains: ["PWA_DELEGATE_APPROVAL_TEST", "PWA Approval Audit"],
        content: "Delegated PWA Approval Audit to a background worker.",
      },
      {
        match_contains: "Audit notes and request PWA approval",
        tool_calls: [
          {
            id: "pwa_dlg_question",
            name: "codemode",
            arguments: {
              code: "delegate.progress('Checked notes.txt'); delegate.question('Approve deployment from PWA?', { choices: ['Approve Now', 'Hold'] });",
              reasoning: "Ask user for approval with quick choices",
            },
          },
        ],
      },
      {
        match_contains: ["Audit notes and request PWA approval", "Approve Now"],
        tool_calls: [
          {
            id: "pwa_dlg_finish",
            name: "codemode",
            arguments: {
              code: "delegate.finish('PWA approval completed cleanly');",
              reasoning: "Finish delegation after user approval",
            },
          },
        ],
      },
      {
        match_contains: "PWA approval completed cleanly",
        content: "Delegation ready: PWA approval completed cleanly.",
      },
    ],
    { clearRequests: false }
  );

  await page.setInputValue("#composerInput", "PWA_DELEGATE_APPROVAL_TEST");
  await page.click("#sendBtn");

  // Wait for inline question and sidebar needs_you badge
  await page.waitFor(
    `(() => {
      const card = document.querySelector("#surfacedNeedsYouHost .approval-entry");
      const count = Number(document.getElementById("railNeedsYouCount")?.textContent || "0");
      return Boolean(card && card.getBoundingClientRect().height > 0 && count >= 1);
    })()`,
    { timeoutMs: Math.max(timeoutMs, 20000), label: "inline decision and rail count" }
  );

  // Open Work dashboard
  await page.click("#navWork");
  await page.waitFor(
    `(() => {
      const wd = document.getElementById("workDashboard");
      const choiceBtn = document.querySelector('#wdDetailPane .btn-choice[data-decision="Approve Now"]');
      return Boolean(wd && !wd.classList.contains("hidden") && choiceBtn);
    })()`,
    { timeoutMs, label: "Work dashboard showing needs_you Approve Now choice" }
  );

  const wdBeforeApprove = await page.evaluate(`(() => {
    const listText = document.getElementById("wdListPane")?.innerText || "";
    const detailText = document.getElementById("wdDetailPane")?.innerText || "";
    const hasNeedsLaneHead = Boolean(document.querySelector("#wdListPane .wd-lane-head.is-needs"));
    const choiceBtns = Array.from(document.querySelectorAll('#wdDetailPane .btn-choice')).map((b) => b.getAttribute("data-decision"));
    return {
      listHasTitle: listText.includes("PWA Approval Audit"),
      listHasNeedsLane: hasNeedsLaneHead && /needs you/i.test(listText),
      detailHasQuestion: detailText.includes("Approve deployment from PWA?"),
      choices: choiceBtns,
    };
  })()`);
  assert(
    wdBeforeApprove.listHasTitle &&
      wdBeforeApprove.listHasNeedsLane &&
      wdBeforeApprove.detailHasQuestion &&
      wdBeforeApprove.choices.includes("Approve Now"),
    `Work dashboard needs_you state mismatch: ${JSON.stringify(wdBeforeApprove)}`
  );

  // Approve from Work dashboard
  await page.click('#wdDetailPane .btn-choice[data-decision="Approve Now"]');

  await page.click('#wdDetailPane [data-action="send-answer"]');

  // Wait until needs_you clears and Recent count increments
  await page.waitFor(
    `(() => {
      const needsCount = Number(document.getElementById("railNeedsYouCount")?.textContent || "0");
      const recentCount = Number(document.getElementById("wdTabRecentCount")?.textContent || "0");
      return needsCount === 0 && recentCount >= 1;
    })()`,
    { timeoutMs: Math.max(timeoutMs, 20000), label: "delegation resolved and moved to Recent" }
  );

  await page.click("#wdTabRecent");
  await page.waitFor(
    `(() => {
      const detailText = document.getElementById("wdDetailPane")?.innerText || "";
      const listText = document.getElementById("wdListPane")?.innerText || "";
      return (detailText + " " + listText).includes("PWA approval completed cleanly");
    })()`,
    { timeoutMs, label: "Recent tab showing finished delegation outcome" }
  );

  // Return to Assistant thread and wait for any main-thread handoff turn to settle
  await page.click("#navAssistant");
  await page.waitFor(
    `(() => {
      const stream = document.getElementById("stream");
      const stopHidden = document.getElementById("stopBtn")?.classList.contains("hidden");
      return Boolean(stream && !stream.classList.contains("hidden") && stopHidden);
    })()`,
    { timeoutMs, label: "return to idle Assistant view" }
  );

  checks.work_dashboard_approval = {
    ...wdBeforeApprove,
    approved_and_completed: true,
  };

  const hygiene = page.hygieneSummary();
  assert(hygiene.clean, `Unexpected browser errors during interactive suite: ${JSON.stringify(hygiene)}`);
  checks.hygiene_clean = true;
  return checks;
}

async function runSuiteSync(page, state, timeoutMs) {
  const sockPath = path.join(state.assistant_dir, "control.sock");
  assert(fs.existsSync(sockPath), `control.sock not found at ${sockPath}`);

  const sock = new ControlSockClient(sockPath);
  await sock.connect("verify-browser-sync-sock");

  try {
    // Ensure we are on Assistant view and composer is empty
    await page.click("#navAssistant");
    await page.waitFor(
      `Boolean(document.getElementById("composerInput") && !document.getElementById("composerDock")?.classList.contains("hidden"))`,
      { timeoutMs, label: "composer visible on Assistant view" }
    );
    await page.setInputValue("#composerInput", "");
    await sleep(250);

    // 1. control.sock -> live browser draft_update
    const sockDraftText = "Synced from control.sock to browser";
    sock.send({
      op: "draft_update",
      text: sockDraftText,
      cursor: sockDraftText.length,
      client_id: "verify-browser-sync-sock",
    });

    await page.waitFor(
      `document.getElementById("composerInput")?.value === ${JSON.stringify(sockDraftText)}`,
      { timeoutMs, label: "browser composer synced from control.sock draft_update" }
    );

    // 2. Live browser -> control.sock draft_update
    const fromIdx = sock.frames.length;
    const browserDraftText = "Edited in browser back to control.sock";
    await page.setInputValue("#composerInput", browserDraftText);
    const echoedFrame = await sock.waitForFrame(
      (f) => f.type === "draft_update" && (f.draft ? f.draft.text : f.text) === browserDraftText,
      timeoutMs,
      "control.sock receiving browser draft_update",
      fromIdx
    );

    // Clear draft before turn sync
    await page.setInputValue("#composerInput", "");
    await sleep(250);

    // 3. control.sock submit -> live browser DOM user + assistant entries without reload
    await loadProviderScenario(
      state,
      [{ content: "Cross-surface turn reply synced live to PWA" }],
      { clearRequests: false }
    );
    const sockPrompt = "Cross-surface prompt from control.sock";
    sock.send({
      op: "submit",
      text: sockPrompt,
      client_id: "verify-browser-sync-sock",
    });

    await page.waitFor(
      `(() => {
        const text = document.getElementById("streamInner")?.innerText || "";
        const stopHidden = document.getElementById("stopBtn")?.classList.contains("hidden");
        return text.includes(${JSON.stringify(sockPrompt)}) &&
               text.includes("Cross-surface turn reply synced live to PWA") &&
               stopHidden;
      })()`,
      { timeoutMs, label: "browser DOM rendering turn submitted from control.sock" }
    );

    const hygiene = page.hygieneSummary();
    assert(hygiene.clean, `Unexpected errors during cross-surface sync: ${JSON.stringify(hygiene)}`);

    return {
      sock_to_browser_draft: true,
      browser_to_sock_draft: (echoedFrame.draft ? echoedFrame.draft.text : echoedFrame.text) === browserDraftText,
      sock_submit_rendered_in_browser: true,
      hygiene_clean: true,
    };
  } finally {
    sock.close();
  }
}

async function runSuiteViewports(page, state, opts, timeoutMs) {
  const screenshotsDir = opts.screenshotsDir || path.join(state.evidence_dir, "screenshots");
  fs.mkdirSync(screenshotsDir, { recursive: true });
  const basePrefix = opts.evidence ? opts.evidence.replace(/[^a-zA-Z0-9._-]/g, "_") : "pwa-verify";

  // Ensure Assistant view is active with content scrolled nicely to latest
  await page.click("#navAssistant");
  await page.evaluate(`(() => {
    const stream = document.getElementById("stream");
    if (stream) stream.scrollTop = stream.scrollHeight;
  })()`);

  // Desktop 1440x900
  await page.setViewport({ width: 1440, height: 900, deviceScaleFactor: 2, mobile: false });
  const desktopMetrics = await page.evaluate(`(() => {
    const docEl = document.documentElement;
    const app = document.getElementById("app");
    const rail = document.getElementById("rail")?.getBoundingClientRect();
    const composer = document.getElementById("composerInput")?.getBoundingClientRect();
    return {
      innerWidth: window.innerWidth,
      innerHeight: window.innerHeight,
      scrollWidth: docEl.scrollWidth,
      noHorizontalOverflow: docEl.scrollWidth <= window.innerWidth,
      railCollapsed: app?.classList.contains("rail-collapsed") || false,
      railWidth: rail ? Math.round(rail.width) : 0,
      composerVisible: Boolean(composer && composer.width > 100 && composer.bottom <= window.innerHeight + 2),
    };
  })()`);
  assert(desktopMetrics.noHorizontalOverflow, `Desktop horizontal overflow: ${JSON.stringify(desktopMetrics)}`);
  assert(!desktopMetrics.railCollapsed && desktopMetrics.railWidth >= 200, `Desktop rail unexpected: ${JSON.stringify(desktopMetrics)}`);
  assert(desktopMetrics.composerVisible, `Desktop composer not visible in viewport: ${JSON.stringify(desktopMetrics)}`);

  const desktopShotPath = path.join(screenshotsDir, `${basePrefix}-desktop.png`);
  const desktopShot = await page.screenshot(desktopShotPath);
  if (opts.desktopScreenshot) {
    fs.mkdirSync(path.dirname(opts.desktopScreenshot), { recursive: true });
    fs.copyFileSync(desktopShotPath, opts.desktopScreenshot);
  }

  // Mobile 390x844
  let mobileMetrics;
  let drawerOpened = false;
  let drawerClosed = false;
  let mobileShot;
  try {
    await page.setViewport({ width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
    // Ensure responsive rail collapses cleanly on mobile viewport
    await page.evaluate(`(() => {
      const app = document.getElementById("app");
      const btn = document.getElementById("railToggleBtn");
      if (app && !app.classList.contains("rail-collapsed") && btn) btn.click();
      const stream = document.getElementById("stream");
      if (stream) stream.scrollTop = stream.scrollHeight;
      return new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    })()`);

    mobileMetrics = await page.evaluate(`(() => {
      const docEl = document.documentElement;
      const app = document.getElementById("app");
      const toggleBtn = document.getElementById("railToggleBtn")?.getBoundingClientRect();
      const composer = document.getElementById("composerInput")?.getBoundingClientRect();
      return {
        innerWidth: window.innerWidth,
        innerHeight: window.innerHeight,
        scrollWidth: docEl.scrollWidth,
        noHorizontalOverflow: docEl.scrollWidth <= window.innerWidth,
        railCollapsed: app?.classList.contains("rail-collapsed") || false,
        railToggleVisible: Boolean(toggleBtn && toggleBtn.width > 0 && toggleBtn.height > 0),
        composerVisible: Boolean(composer && composer.width > 100 && composer.right <= window.innerWidth + 2 && composer.bottom <= window.innerHeight + 2),
      };
    })()`);
    assert(mobileMetrics.noHorizontalOverflow, `Mobile horizontal overflow: ${JSON.stringify(mobileMetrics)}`);
    assert(mobileMetrics.railCollapsed, `Mobile rail should be collapsed by default: ${JSON.stringify(mobileMetrics)}`);
    assert(mobileMetrics.railToggleVisible && mobileMetrics.composerVisible, `Mobile controls check failed: ${JSON.stringify(mobileMetrics)}`);

    // Verify mobile drawer opens and closes cleanly
    await page.click("#railToggleBtn");
    drawerOpened = await page.evaluate(`!document.getElementById("app")?.classList.contains("rail-collapsed")`);
    assert(drawerOpened, "Mobile rail drawer did not open on #railToggleBtn click");
    await sleep(240);
    // Click the exposed right-hand strip of #railBackdrop (outside the min(86vw, 360px) drawer)
    const backdropPoint = await page.evaluate(`({
      x: Math.max(10, window.innerWidth - 14),
      y: Math.round(window.innerHeight / 2),
    })`);
    await page.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: backdropPoint.x, y: backdropPoint.y });
    await page.send("Input.dispatchMouseEvent", { type: "mousePressed", x: backdropPoint.x, y: backdropPoint.y, button: "left", clickCount: 1 });
    await page.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: backdropPoint.x, y: backdropPoint.y, button: "left", clickCount: 1 });
    await page.waitFor(
      `Boolean(document.getElementById("app")?.classList.contains("rail-collapsed"))`,
      { timeoutMs: 3000, label: "mobile rail drawer collapsed after #railBackdrop click" }
    );
    drawerClosed = true;
    await sleep(220);

    const mobileShotPath = path.join(screenshotsDir, `${basePrefix}-mobile.png`);
    mobileShot = await page.screenshot(mobileShotPath);
    if (opts.mobileScreenshot) {
      fs.mkdirSync(path.dirname(opts.mobileScreenshot), { recursive: true });
      fs.copyFileSync(mobileShotPath, opts.mobileScreenshot);
    }
  } finally {
    // Always restore desktop viewport for any subsequent suite
    await page.setViewport({ width: 1440, height: 900, deviceScaleFactor: 2, mobile: false });
    await page.evaluate(`(() => {
      const app = document.getElementById("app");
      const btn = document.getElementById("railToggleBtn");
      if (app && app.classList.contains("rail-collapsed") && btn) btn.click();
      return new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    })()`);
  }

  const hygiene = page.hygieneSummary();
  assert(hygiene.clean, `Unexpected browser errors during viewports suite: ${JSON.stringify(hygiene)}`);

  return {
    desktop: {
      metrics: desktopMetrics,
      screenshot: desktopShot,
      copied_to: opts.desktopScreenshot || null,
    },
    mobile: {
      metrics: mobileMetrics,
      drawer_open_close_ok: drawerOpened && drawerClosed,
      screenshot: mobileShot,
      copied_to: opts.mobileScreenshot || null,
    },
    hygiene_clean: true,
  };
}

async function runSuitePwa(chromeCdp, page, state, timeoutMs) {
  const checks = {};

  // 1. /manifest.webmanifest schema & icon loading + image decoding
  const manifestResult = await page.evaluate(`(async () => {
    const linkHref = document.querySelector('link[rel="manifest"]')?.getAttribute("href") || "";
    const resp = await fetch("/manifest.webmanifest");
    const contentType = resp.headers.get("content-type") || "";
    const manifest = await resp.json();
    const icons = [];
    for (const ic of (manifest.icons || [])) {
      const r = await fetch(ic.src);
      const blob = await r.blob();
      const objUrl = URL.createObjectURL(blob);
      const dims = await new Promise((resolve, reject) => {
        const img = new Image();
        img.onload = () => {
          URL.revokeObjectURL(objUrl);
          resolve({ width: img.naturalWidth, height: img.naturalHeight });
        };
        img.onerror = () => {
          URL.revokeObjectURL(objUrl);
          reject(new Error("Image decode failed for " + ic.src));
        };
        img.src = objUrl;
      });
      icons.push({
        src: ic.src,
        declaredSizes: ic.sizes,
        declaredType: ic.type,
        purpose: ic.purpose || "",
        status: r.status,
        contentType: r.headers.get("content-type") || "",
        bytes: blob.size,
        naturalWidth: dims.width,
        naturalHeight: dims.height,
      });
    }
    return {
      linkHref,
      status: resp.status,
      contentType,
      name: manifest.name,
      short_name: manifest.short_name,
      display: manifest.display,
      start_url: manifest.start_url,
      scope: manifest.scope,
      icons,
    };
  })()`);

  assert(manifestResult.linkHref === "/manifest.webmanifest", `Unexpected manifest link: ${manifestResult.linkHref}`);
  assert(manifestResult.status === 200, `Manifest HTTP status: ${manifestResult.status}`);
  assert(manifestResult.contentType.includes("application/manifest+json"), `Manifest content-type: ${manifestResult.contentType}`);
  assert(manifestResult.name === "Simplex Assistant" && manifestResult.short_name === "Simplex", "Manifest name mismatch");
  assert(manifestResult.display === "standalone" && manifestResult.start_url === "/" && manifestResult.scope === "/", "Manifest display/start_url/scope mismatch");
  assert(manifestResult.icons.length >= 4, `Expected >= 4 icons, got ${manifestResult.icons.length}`);
  for (const ic of manifestResult.icons) {
    assert(ic.status === 200 && ic.bytes > 0, `Icon failed to load: ${JSON.stringify(ic)}`);
    assert(ic.naturalWidth > 0 && ic.naturalHeight > 0, `Icon failed to decode: ${JSON.stringify(ic)}`);
  }
  checks.manifest_and_icons = manifestResult;

  // 2. /sw.js registration, activation, and shell cache hygiene (never caches /api/*)
  const swInfo = await page.evaluate(`(async () => {
    const secure = window.isSecureContext;
    if (!("serviceWorker" in navigator)) {
      return { secure, supported: false };
    }
    const ready = await Promise.race([
      navigator.serviceWorker.ready,
      new Promise((_, rej) => setTimeout(() => rej(new Error("serviceWorker.ready timed out")), 10000)),
    ]);
    const cacheNames = await caches.keys();
    const shellCacheName = cacheNames.find((k) => k.startsWith("simplex-shell-")) || null;
    let cachedPaths = [];
    if (shellCacheName) {
      const cache = await caches.open(shellCacheName);
      const reqs = await cache.keys();
      cachedPaths = reqs.map((r) => new URL(r.url).pathname).sort();
    }
    return {
      secure,
      supported: true,
      scope: ready.scope,
      activeScriptURL: ready.active ? ready.active.scriptURL : null,
      activeState: ready.active ? ready.active.state : null,
      cacheNames,
      shellCacheName,
      cachedPaths,
      cachesAnyApi: cachedPaths.some((p) => p.startsWith("/api")),
    };
  })()`);

  assert(swInfo.secure === true, "Loopback context must be a Secure Context for Service Worker");
  assert(swInfo.supported === true, "navigator.serviceWorker not available");
  assert(swInfo.activeState === "activated", `Expected SW activated, got ${swInfo.activeState}`);
  assert(Boolean(swInfo.activeScriptURL && swInfo.activeScriptURL.endsWith("/sw.js")), `Unexpected SW URL: ${swInfo.activeScriptURL}`);
  assert(Boolean(swInfo.shellCacheName), `Expected simplex-shell-* cache, found ${JSON.stringify(swInfo.cacheNames)}`);
  assert(swInfo.cachedPaths.includes("/index.html") && swInfo.cachedPaths.includes("/app.js") && swInfo.cachedPaths.includes("/app.css"),
    `Shell cache missing core assets: ${JSON.stringify(swInfo.cachedPaths)}`);
  assert(!swInfo.cachesAnyApi, `SW must never cache /api/*: ${JSON.stringify(swInfo.cachedPaths)}`);
  checks.service_worker = swInfo;

  // 3. Offline SW shell serving + offline reload recovery
  let offlineFetchCheck;
  let offlineReloadTitle = "";
  let offlineBannerShownOnReload = false;
  await page.setOffline(true);
  try {
    offlineFetchCheck = await page.evaluate(`(async () => {
      const cssResp = await fetch("/app.css");
      const cssOk = cssResp.ok && (await cssResp.text()).length > 100;
      let apiBlocked = false;
      try {
        await fetch("/api/auth/check", { credentials: "same-origin" });
      } catch (_) {
        apiBlocked = true;
      }
      return { cssOk, apiBlocked };
    })()`);
    assert(offlineFetchCheck.cssOk, "SW failed to serve cached /app.css while offline");
    assert(offlineFetchCheck.apiBlocked, "/api/auth/check should fail while offline (not cached by SW)");

    // Reload while offline to prove sw.js serves the cached navigation shell
    await page.reload(timeoutMs);
    await page.waitFor(
      `(() => {
        const banner = document.getElementById("reconnectBanner");
        return document.title === "Simplex" && Boolean(banner && !banner.classList.contains("hidden"));
      })()`,
      { timeoutMs, label: "offline reload served by sw.js with #reconnectBanner visible" }
    );
    offlineReloadTitle = await page.evaluate(`document.title`);
    offlineBannerShownOnReload = true;
  } finally {
    await page.setOffline(false);
  }

  // Coming back online should automatically recover the session via HttpOnly cookie
  await page.evaluate(`window.dispatchEvent(new Event("online"))`);
  await waitForConnected(page, timeoutMs);

  // 4. WebSocket drop while offline -> #reconnectBanner + #failedQueueDock -> online reconnect & Retry
  // Chrome's Network.emulateNetworkConditions(offline=true) blocks new fetches and WebSocket upgrades
  // but does not immediately RST an already-open loopback TCP socket, so we run this sub-check in a
  // dedicated tab with a passive WebSocket instance tracker and close the socket once offline=true.
  const dropPage = await openPage(chromeCdp, { incognito: false });
  let bannerTextDisconnected = "";
  let failedDockState = null;
  let bannerHiddenAfterReconnect = false;
  try {
    await dropPage.send("Page.addScriptToEvaluateOnNewDocument", {
      source: `(() => {
        const OrigWS = window.WebSocket;
        window.__simplexVerifySockets = [];
        window.WebSocket = function (...args) {
          const ws = new OrigWS(...args);
          window.__simplexVerifySockets.push(ws);
          return ws;
        };
        window.WebSocket.prototype = OrigWS.prototype;
        Object.assign(window.WebSocket, OrigWS);
      })();`,
    });
    await dropPage.navigate(`${state.web_url}/`, timeoutMs);
    await waitForConnected(dropPage, timeoutMs);

    // Go offline and drop the active loopback WebSocket to simulate a real link loss
    await dropPage.setOffline(true);
    await dropPage.evaluate(`(() => {
      const list = window.__simplexVerifySockets || [];
      for (const s of list) {
        if (s && s.readyState === 1) s.close();
      }
    })()`);

    await dropPage.waitFor(
      `(() => {
        const banner = document.getElementById("reconnectBanner");
        const gateHidden = document.getElementById("authGate")?.classList.contains("hidden");
        const label = document.getElementById("railStatusLabel")?.textContent?.trim() || "";
        return Boolean(banner && !banner.classList.contains("hidden") && gateHidden && label !== "Connected");
      })()`,
      { timeoutMs, label: "#reconnectBanner visible after offline WebSocket drop" }
    );
    bannerTextDisconnected = await dropPage.evaluate(
      `document.getElementById("reconnectBannerText")?.textContent?.trim() || ""`
    );

    // Submit a message while disconnected -> must land in #failedQueueDock
    const offlinePrompt = "Queued while offline in PWA";
    await dropPage.setInputValue("#composerInput", offlinePrompt);
    await dropPage.click("#sendBtn");

    await dropPage.waitFor(
      `(() => {
        const dock = document.getElementById("failedQueueDock");
        return Boolean(dock && !dock.classList.contains("hidden") && dock.innerText.includes(${JSON.stringify(offlinePrompt)}));
      })()`,
      { timeoutMs, label: "#failedQueueDock displaying queued offline prompt" }
    );

    failedDockState = await dropPage.evaluate(`(() => {
      const dock = document.getElementById("failedQueueDock");
      return {
        visible: Boolean(dock && !dock.classList.contains("hidden")),
        text: dock?.innerText?.trim() || "",
        hasRetryBtn: Boolean(dock?.querySelector('[data-action="retry-failed"]')),
        hasDismissBtn: Boolean(dock?.querySelector('[data-action="dismiss-failed"]')),
      };
    })()`);
    assert(
      failedDockState.visible && failedDockState.hasRetryBtn && failedDockState.hasDismissBtn,
      `#failedQueueDock check failed: ${JSON.stringify(failedDockState)}`
    );

    // Restore connectivity -> online event + #reconnectBanner reconnects live WS
    await loadProviderScenario(
      state,
      [{ content: "Recovered offline queued prompt via Retry OK" }],
      { clearRequests: false }
    );
    await dropPage.setOffline(false);
    await dropPage.evaluate(`window.dispatchEvent(new Event("online"))`);
    const stillVisible = await dropPage.evaluate(`!document.getElementById("reconnectBanner")?.classList.contains("hidden")`);
    if (stillVisible) {
      try {
        await dropPage.click("#reconnectBanner", { timeoutMs: 2000 });
      } catch {
        // already reconnected and hidden
      }
    }
    await waitForConnected(dropPage, timeoutMs);

    bannerHiddenAfterReconnect = await dropPage.evaluate(
      `Boolean(document.getElementById("reconnectBanner")?.classList.contains("hidden"))`
    );
    assert(bannerHiddenAfterReconnect, "#reconnectBanner did not hide after reconnect");

    // Click Retry on #failedQueueDock and verify delivery + dock dismissal
    await dropPage.click('#failedQueueDock [data-action="retry-failed"]');
    await dropPage.waitFor(
      `(() => {
        const dockHidden = document.getElementById("failedQueueDock")?.classList.contains("hidden");
        const text = document.getElementById("streamInner")?.innerText || "";
        const stopHidden = document.getElementById("stopBtn")?.classList.contains("hidden");
        return Boolean(dockHidden && text.includes("Recovered offline queued prompt via Retry OK") && stopHidden);
      })()`,
      { timeoutMs, label: "Retry from #failedQueueDock delivered and completed" }
    );
  } finally {
    await dropPage.setOffline(false).catch(() => {});
    await dropPage.close().catch(() => {});
  }

  checks.offline_reconnect_and_failed_queue = {
    sw_served_css_offline: offlineFetchCheck.cssOk,
    api_uncached_offline: offlineFetchCheck.apiBlocked,
    offline_reload_served_shell: offlineReloadTitle === "Simplex" && offlineBannerShownOnReload,
    auto_recovered_on_online: true,
    reconnect_banner_shown_on_disconnect: true,
    reconnect_banner_text: bannerTextDisconnected,
    failed_queue_dock_shown: failedDockState.visible,
    reconnected_via_online_or_banner: bannerHiddenAfterReconnect,
    failed_queue_retry_delivered: true,
  };

  return checks;
}

function writeEvidence(state, evidenceName, payload) {
  if (!evidenceName) return null;
  const evDir = state.evidence_dir;
  fs.mkdirSync(evDir, { recursive: true });
  const safe = evidenceName.replace(/^\/+|\/+$/g, "").replace(/\.\./g, "_");
  const jsonPath = path.join(evDir, `${safe}.json`);
  const txtPath = path.join(evDir, `${safe}.txt`);
  fs.mkdirSync(path.dirname(jsonPath), { recursive: true });
  fs.writeFileSync(jsonPath, JSON.stringify(payload, null, 2) + "\n", "utf8");

  const lines = [
    `# Simplex Web PWA Headless Browser Verification`,
    `run_id: ${payload.run_id}`,
    `ok: ${payload.ok}`,
    `browser: ${payload.browser?.version || payload.browser?.path || "unknown"}`,
    `web_url: ${payload.web_url}`,
    `suites: ${payload.suites_requested.join(", ")}`,
    "",
  ];
  for (const s of payload.results || []) {
    lines.push(`[${s.ok ? "PASS" : "FAIL"}] ${s.suite} (${s.elapsed_ms}ms)${s.error ? ` — ${s.error}` : ""}`);
  }
  fs.writeFileSync(txtPath, lines.join("\n") + "\n", "utf8");
  return { json: jsonPath, text: txtPath };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    printHelp();
    return 0;
  }

  if (typeof WebSocket !== "function" || typeof fetch !== "function") {
    const errPayload = {
      ok: false,
      error: "node_version_unsupported",
      node_version: process.version,
      hint: "Node.js >= 22 with built-in WebSocket and fetch is required to run verify-pwa-browser.mjs.",
    };
    process.stdout.write(JSON.stringify(errPayload, null, 2) + "\n");
    return 2;
  }

  const state = resolveState(opts);
  const suites = resolveSuites(opts.suite);
  const timeoutMs = Math.max(1000, Math.round(opts.timeoutSec * 1000));

  const browserLookup = findBrowserBinary(opts.browser);
  if (!browserLookup.path) {
    const errPayload = {
      ok: false,
      error: "no_browser_found",
      searched: browserLookup.searched,
      hint:
        "No Chromium/Chrome browser binary was found. Install Google Chrome or Chromium " +
        "(e.g. `brew install --cask google-chrome` on macOS or `apt install chromium` on Linux), " +
        "or pass `--browser /path/to/chrome` / set `SIMPLEX_VERIFY_BROWSER`.",
    };
    process.stdout.write(JSON.stringify(errPayload, null, 2) + "\n");
    process.stderr.write(errPayload.hint + "\n");
    return 2;
  }

  const chrome = await launchChrome(browserLookup.path);
  const results = [];
  let mainPage = null;

  try {
    for (const suite of suites) {
      const t0 = Date.now();
      try {
        let details;
        if (suite === "auth") {
          details = await runSuiteAuth(chrome.cdp, state, timeoutMs);
        } else {
          mainPage = await ensureMainAuthenticatedPage(chrome.cdp, state, mainPage, timeoutMs);
          if (suite === "boot") {
            details = await runSuiteBoot(mainPage, state, timeoutMs);
          } else if (suite === "interactive") {
            details = await runSuiteInteractive(mainPage, state, timeoutMs);
          } else if (suite === "sync") {
            details = await runSuiteSync(mainPage, state, timeoutMs);
          } else if (suite === "viewports") {
            details = await runSuiteViewports(mainPage, state, opts, timeoutMs);
          } else if (suite === "pwa") {
            details = await runSuitePwa(chrome.cdp, mainPage, state, timeoutMs);
          }
        }
        results.push({
          suite,
          ok: true,
          elapsed_ms: Date.now() - t0,
          details,
        });
      } catch (err) {
        results.push({
          suite,
          ok: false,
          elapsed_ms: Date.now() - t0,
          error: err instanceof Error ? err.message : String(err),
          hygiene: mainPage ? mainPage.hygieneSummary() : undefined,
        });
      }
    }
  } finally {
    await resetProviderScenario(state).catch(() => {});
    if (mainPage) {
      await mainPage.close().catch(() => {});
    }
    chrome.cdp.close();
    await chrome.cleanup();
  }

  const ok = results.every((r) => r.ok);
  const report = {
    ok,
    run_id: state.run_id,
    web_url: state.web_url,
    browser: {
      path: browserLookup.path,
      version: chrome.version.Browser || "",
      protocol_version: chrome.version["Protocol-Version"] || "",
      driver: "node-native-cdp",
      node_version: process.version,
    },
    suites_requested: suites,
    passed: results.filter((r) => r.ok).length,
    failed: results.filter((r) => !r.ok).length,
    results,
  };

  const ev = writeEvidence(state, opts.evidence, report);
  if (ev) report.evidence = ev;
  process.stdout.write(JSON.stringify(report, null, 2) + "\n");
  return ok ? 0 : 1;
}

main()
  .then((code) => process.exit(code))
  .catch((err) => {
    const payload = {
      ok: false,
      error: err instanceof Error ? err.message : String(err),
    };
    process.stdout.write(JSON.stringify(payload, null, 2) + "\n");
    process.exit(1);
  });
