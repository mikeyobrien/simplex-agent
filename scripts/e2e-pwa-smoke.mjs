#!/usr/bin/env node
import { spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import {
  buildViewportAuditExpression,
  FACTORY_INIT_SCRIPT,
  INJECT_CORRUPT_SNAPSHOT_EXPR,
  INJECT_MALFORMED_AND_STREAM_EXPR,
  POPULATE_SCROLL_STREAM_EXPR,
  READ_SCROLL_ANCHOR_EXPR,
  SCROLL_UP_EXPR,
} from "./lib/dom-audits.mjs";
import { diffLayoutBounds, diffPngFiles } from "./lib/png-diff.mjs";
import { cspAllowsWasm } from "./lib/semantic-extract.mjs";

function parseArgs(argv) {
  const opts = {
    binary: path.resolve("zig-out/bin/simplex-agent"),
    url: null,
    assetsUrl: null,
    token: null,
    tokenFile: null,
    screenshotsDir: null,
    baselineDir: null,
    updateBaseline: false,
    maxPixelDiff: 0.02,
    maxLayoutShift: 8,
    reportPath: null,
    agentBrowser: process.env.AGENT_BROWSER || "/home/agent/.local/bin/agent-browser",
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--binary") opts.binary = path.resolve(argv[++i]);
    else if (arg === "--url") opts.url = argv[++i].replace(/\/+$/, "");
    else if (arg === "--assets-url") opts.assetsUrl = argv[++i].replace(/\/+$/, "");
    else if (arg === "--token") opts.token = argv[++i];
    else if (arg === "--token-file") opts.tokenFile = path.resolve(argv[++i]);
    else if (arg === "--screenshots-dir") opts.screenshotsDir = path.resolve(argv[++i]);
    else if (arg === "--baseline-dir") opts.baselineDir = path.resolve(argv[++i]);
    else if (arg === "--update-baseline") opts.updateBaseline = true;
    else if (arg === "--max-pixel-diff") opts.maxPixelDiff = Number(argv[++i]);
    else if (arg === "--max-layout-shift") opts.maxLayoutShift = Number(argv[++i]);
    else if (arg === "--report") opts.reportPath = path.resolve(argv[++i]);
    else if (arg === "--agent-browser") opts.agentBrowser = argv[++i];
    else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: e2e-pwa-smoke.mjs [--binary path] [--url url] [--assets-url url] [--token tok | --token-file path] " +
          "[--screenshots-dir dir] [--baseline-dir dir] [--update-baseline] [--max-pixel-diff 0.02] [--max-layout-shift 8] [--report file]"
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return opts;
}

function resolveAgentBrowser(configured) {
  if (configured && fs.existsSync(configured)) return configured;
  const whichRes = spawnSync("which", ["agent-browser"], { encoding: "utf8" });
  if (whichRes.status === 0 && whichRes.stdout.trim()) {
    return whichRes.stdout.trim();
  }
  throw new Error(`agent-browser not found (checked ${configured} and PATH)`);
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      const port = typeof addr === "object" && addr ? addr.port : 0;
      srv.close((err) => {
        if (err) reject(err);
        else resolve(port);
      });
    });
  });
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function rawHttpProbe(targetUrl, extraHeaders = {}) {
  return new Promise((resolve, reject) => {
    const parsed = new URL(targetUrl);
    const req = http.request(
      {
        hostname: parsed.hostname,
        port: parsed.port || 80,
        path: parsed.pathname + parsed.search,
        method: "GET",
        headers: extraHeaders,
        timeout: 8000,
      },
      (res) => {
        const chunks = [];
        res.on("data", (c) => chunks.push(c));
        res.on("end", () => {
          resolve({
            status: res.statusCode,
            headers: res.headers,
            body: Buffer.concat(chunks).toString("utf8"),
          });
        });
      }
    );
    req.on("upgrade", (res, socket) => {
      socket.destroy();
      resolve({ status: 101, headers: res.headers, body: "" });
    });
    req.on("timeout", () => {
      req.destroy(new Error(`Request timed out: ${targetUrl}`));
    });
    req.on("error", reject);
    req.end();
  });
}

function runAgentBrowser(abPath, session, args, extraGlobalFlags = []) {
  const fullArgs = ["--session", session, ...extraGlobalFlags, ...args];
  const res = spawnSync(abPath, fullArgs, {
    encoding: "utf8",
    maxBuffer: 20 * 1024 * 1024,
    timeout: 45000,
  });
  if (res.error) {
    throw new Error(`agent-browser spawn error (${args.join(" ")}): ${res.error.message}`);
  }
  const stdout = (res.stdout || "").trim();
  const stderr = (res.stderr || "").trim();
  if (res.status !== 0) {
    throw new Error(
      `agent-browser failed (${args.join(" ")}, exit ${res.status}): ${stdout || stderr}`
    );
  }
  if (extraGlobalFlags.includes("--json") || args.includes("--json")) {
    const lines = stdout.split(/\r?\n/).filter((l) => l.trim().startsWith("{"));
    const jsonLine = lines[lines.length - 1] || stdout;
    const parsed = JSON.parse(jsonLine);
    if (parsed && parsed.success === false) {
      throw new Error(
        `agent-browser command error (${args.join(" ")}): ${parsed.error || "unknown error"}`
      );
    }
    return parsed;
  }
  return stdout;
}

function evalJson(abPath, session, expression) {
  const res = runAgentBrowser(abPath, session, ["eval", expression], ["--json"]);
  const raw = res?.data?.result;
  if (typeof raw === "string") {
    return JSON.parse(raw);
  }
  return raw;
}

async function runSecurityAndAssetProbes(baseUrl, assetsBaseUrl, token) {
  const failures = [];
  const unauthEndpoints = [
    { method: "GET", path: "/api/state" },
    { method: "GET", path: "/api/status" },
    { method: "GET", path: "/api/snapshot" },
    { method: "GET", path: "/api/transcript" },
    { method: "GET", path: "/api/models" },
    { method: "GET", path: "/api/auth/check" },
    { method: "GET", path: "/api/terminal/sessions" },
    { method: "POST", path: "/api/submit", body: JSON.stringify({ text: "unauth probe" }) },
  ];

  const unauthResults = {};
  for (const ep of unauthEndpoints) {
    const resp = await fetch(`${baseUrl}${ep.path}`, {
      method: ep.method,
      headers: ep.body ? { "Content-Type": "application/json" } : {},
      body: ep.body,
    });
    unauthResults[`${ep.method} ${ep.path}`] = resp.status;
    if (resp.status !== 401) {
      failures.push(
        `Security gate failed: unauthenticated ${ep.method} ${ep.path} returned ${resp.status}, expected 401`
      );
    }
  }

  // Unauthenticated WebSocket upgrade probe MUST return 401
  const wsKey = crypto.randomBytes(16).toString("base64");
  const wsProbe = await rawHttpProbe(`${baseUrl}/ws`, {
    Connection: "Upgrade",
    Upgrade: "websocket",
    "Sec-WebSocket-Version": "13",
    "Sec-WebSocket-Key": wsKey,
  });
  unauthResults["WS /ws"] = wsProbe.status;
  if (wsProbe.status !== 401) {
    failures.push(
      `Security gate failed: unauthenticated WS /ws returned ${wsProbe.status}, expected 401`
    );
  }

  // Bad Bearer token MUST return 401
  const badAuthResp = await fetch(`${baseUrl}/api/status`, {
    headers: { Authorization: "Bearer invalid-factory-probe-token-0000" },
  });
  unauthResults["BAD_BEARER /api/status"] = badAuthResp.status;
  if (badAuthResp.status !== 401) {
    failures.push(
      `Security gate failed: bad Bearer token returned ${badAuthResp.status}, expected 401`
    );
  }

  // Valid Bearer token MUST return 200
  const authCheckResp = await fetch(`${baseUrl}/api/auth/check`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const authStatusResp = await fetch(`${baseUrl}/api/status`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const authResults = {
    "GET /api/auth/check": authCheckResp.status,
    "GET /api/status": authStatusResp.status,
  };
  if (authCheckResp.status !== 200) {
    failures.push(`Authenticated /api/auth/check returned ${authCheckResp.status}, expected 200`);
  }
  if (authStatusResp.status !== 200) {
    failures.push(`Authenticated /api/status returned ${authStatusResp.status}, expected 200`);
  }

  // Verify manifest.webmanifest, icons, and core static assets
  const assetChecks = [];
  const manifestResp = await fetch(`${assetsBaseUrl}/manifest.webmanifest`);
  const manifestMime = manifestResp.headers.get("content-type") || "";
  const manifestText = await manifestResp.text();
  let manifestJson = null;
  if (manifestResp.status !== 200) {
    failures.push(`/manifest.webmanifest returned HTTP ${manifestResp.status}`);
  }
  if (!/json/i.test(manifestMime)) {
    failures.push(`/manifest.webmanifest unexpected MIME type: ${manifestMime}`);
  }
  try {
    manifestJson = JSON.parse(manifestText);
  } catch (err) {
    failures.push(`/manifest.webmanifest invalid JSON: ${err.message}`);
  }
  assetChecks.push({
    path: "/manifest.webmanifest",
    status: manifestResp.status,
    mime: manifestMime,
    bytes: manifestText.length,
  });

  const expectedStaticAssets = [
    { path: "/app.css", mimeRe: /text\/css/i },
    { path: "/app.js", mimeRe: /javascript/i },
    { path: "/sw.js", mimeRe: /javascript/i },
    {
      path: "/terminal/ghostty-vt.wasm",
      mimeRe: /application\/wasm/i,
      wasmMagic: true,
      requireWasmCsp: true,
    },
    { path: "/terminal/ghostty-web.js", mimeRe: /javascript/i, requireWasmCsp: true },
    { path: "/terminal/terminal-utils.mjs", mimeRe: /javascript/i, requireWasmCsp: true },
    { path: "/terminal/terminal-panel.js", mimeRe: /javascript/i, requireWasmCsp: true },
  ];
  for (const icon of manifestJson?.icons || []) {
    if (icon && typeof icon.src === "string") {
      expectedStaticAssets.push({ path: icon.src, mimeRe: /^image\//i });
    }
  }

  for (const asset of expectedStaticAssets) {
    const r = await fetch(`${assetsBaseUrl}${asset.path}`);
    const mime = r.headers.get("content-type") || "";
    const csp = r.headers.get("content-security-policy") || "";
    const buf = Buffer.from(await r.arrayBuffer());
    assetChecks.push({
      path: asset.path,
      status: r.status,
      mime,
      bytes: buf.length,
      cspOk: !asset.requireWasmCsp || !csp || cspAllowsWasm(csp),
    });
    if (r.status !== 200) {
      failures.push(`Static asset ${asset.path} returned HTTP ${r.status}`);
    } else if (buf.length === 0) {
      failures.push(`Static asset ${asset.path} returned 0 bytes`);
    } else if (!asset.mimeRe.test(mime)) {
      failures.push(`Static asset ${asset.path} invalid MIME type: ${mime}`);
    }
    if (asset.wasmMagic && r.status === 200) {
      if (
        buf.length < 4 ||
        buf[0] !== 0x00 ||
        buf[1] !== 0x61 ||
        buf[2] !== 0x73 ||
        buf[3] !== 0x6d
      ) {
        failures.push(`Static asset ${asset.path} is missing valid WASM magic header (\\0asm)`);
      }
    }
    if (asset.requireWasmCsp && r.status === 200 && csp && !cspAllowsWasm(csp)) {
      failures.push(`Static asset ${asset.path} CSP missing 'wasm-unsafe-eval': ${csp}`);
    }
  }

  // Verify BOTH unauthenticated and authenticated GET / preserve 'wasm-unsafe-eval' in CSP
  const unauthShellResp = await fetch(`${assetsBaseUrl}/`);
  const unauthShellCsp = unauthShellResp.headers.get("content-security-policy") || "";
  if (unauthShellResp.status === 200 && unauthShellCsp && !cspAllowsWasm(unauthShellCsp)) {
    failures.push(`Unauthenticated GET / CSP missing 'wasm-unsafe-eval': ${unauthShellCsp}`);
  }
  const authShellResp = await fetch(`${assetsBaseUrl}/`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const authShellCsp = authShellResp.headers.get("content-security-policy") || "";
  if (authShellResp.status === 200 && authShellCsp && !cspAllowsWasm(authShellCsp)) {
    failures.push(`Authenticated GET / CSP missing 'wasm-unsafe-eval': ${authShellCsp}`);
  }

  return {
    security: { unauthResults, authResults },
    assets: assetChecks,
    failures,
  };
}

async function runConcurrencyBurst(baseUrl, token) {
  const tasks = [];
  for (let i = 0; i < 4; i++) {
    tasks.push({
      kind: "auth",
      expect: 200,
      url: `${baseUrl}/api/status`,
      headers: { Authorization: `Bearer ${token}` },
    });
    tasks.push({
      kind: "auth",
      expect: 200,
      url: `${baseUrl}/api/snapshot`,
      headers: { Authorization: `Bearer ${token}` },
    });
    tasks.push({
      kind: "auth",
      expect: 200,
      url: `${baseUrl}/api/models`,
      headers: { Authorization: `Bearer ${token}` },
    });
    tasks.push({ kind: "unauth", expect: 401, url: `${baseUrl}/api/status`, headers: {} });
    tasks.push({ kind: "unauth", expect: 401, url: `${baseUrl}/api/state`, headers: {} });
  }
  for (const p of ["/", "/app.js", "/app.css", "/manifest.webmanifest"]) {
    tasks.push({ kind: "static", expect: 200, url: `${baseUrl}${p}`, headers: {} });
  }

  const t0 = Date.now();
  const settled = await Promise.all(
    tasks.map(async (t) => {
      const resp = await fetch(t.url, { headers: t.headers });
      const body = await resp.text();
      return {
        kind: t.kind,
        url: t.url,
        expect: t.expect,
        status: resp.status,
        bytes: body.length,
      };
    })
  );
  const durationMs = Date.now() - t0;
  const mismatched = settled.filter((r) => r.status !== r.expect);
  return {
    totalRequests: settled.length,
    durationMs,
    auth200Count: settled.filter((r) => r.kind === "auth" && r.status === 200).length,
    unauth401Count: settled.filter((r) => r.kind === "unauth" && r.status === 401).length,
    static200Count: settled.filter((r) => r.kind === "static" && r.status === 200).length,
    mismatched,
    passed: mismatched.length === 0,
  };
}

function summarizeAxe(axeResult) {
  const violations = axeResult?.data?.violations || [];
  const seriousOrCritical = violations.filter(
    (v) => v.impact === "serious" || v.impact === "critical"
  );
  return {
    axeVersion: axeResult?.data?.axeVersion || "unknown",
    passCount: axeResult?.data?.counts?.passes ?? 0,
    totalViolations: violations.length,
    seriousOrCriticalCount: seriousOrCritical.length,
    seriousOrCritical: seriousOrCritical.map((v) => ({
      id: v.id,
      impact: v.impact,
      help: v.help,
      nodes: (v.nodes || []).map((n) => ({ target: n.target, html: (n.html || "").slice(0, 160) })),
    })),
    moderateOrMinor: violations
      .filter((v) => v.impact !== "serious" && v.impact !== "critical")
      .map((v) => ({ id: v.id, impact: v.impact, nodeCount: v.nodeCount })),
  };
}

async function main() {
  const startTime = Date.now();
  const opts = parseArgs(process.argv.slice(2));
  const abPath = resolveAgentBrowser(opts.agentBrowser);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "simplex-factory-e2e-"));
  const assistantDir = path.join(tmpRoot, "assistant");
  fs.mkdirSync(assistantDir, { recursive: true });
  const initScriptPath = path.join(tmpRoot, "factory-init.js");
  fs.writeFileSync(initScriptPath, FACTORY_INIT_SCRIPT, "utf8");

  const ownScreenshotsTemp = !opts.screenshotsDir;
  const screenshotsDir = opts.screenshotsDir || path.join(tmpRoot, "screenshots");
  fs.mkdirSync(screenshotsDir, { recursive: true });

  const sessionId = `factory_${process.pid}_${crypto.randomBytes(4).toString("hex")}`;
  const daemonOutPath = path.join(tmpRoot, "daemon.out");
  const daemonErrPath = path.join(tmpRoot, "daemon.err");
  let daemonProc = null;
  let daemonStopRequested = false;
  let daemonExited = false;
  let daemonExitCode = null;
  let daemonExitSignal = null;
  let browserOpened = false;
  const cleanupWarnings = [];
  const failures = [];
  let keepTempScreenshotsOnFail = false;

  const stopDaemon = async () => {
    if (!daemonProc || daemonExited) return;
    daemonStopRequested = true;
    const proc = daemonProc;
    try {
      proc.kill("SIGTERM");
    } catch (err) {
      cleanupWarnings.push(`SIGTERM daemon warning: ${err.message}`);
    }
    for (let i = 0; i < 25 && !daemonExited; i++) {
      await sleep(100);
    }
    if (!daemonExited) {
      try {
        proc.kill("SIGKILL");
      } catch (err) {
        cleanupWarnings.push(`SIGKILL daemon warning: ${err.message}`);
      }
      await sleep(150);
    }
  };

  const closeBrowser = () => {
    if (!browserOpened) return;
    browserOpened = false;
    const closeRes = spawnSync(abPath, ["--session", sessionId, "close"], {
      encoding: "utf8",
      timeout: 15000,
    });
    if (closeRes.status !== 0 && closeRes.stderr) {
      cleanupWarnings.push(`agent-browser close warning: ${closeRes.stderr.trim()}`);
    }
  };

  const onSignal = (sig) => {
    closeBrowser();
    if (daemonProc && !daemonExited) {
      try {
        daemonProc.kill("SIGKILL");
      } catch (err) {
        cleanupWarnings.push(`Signal cleanup kill error: ${err.message}`);
      }
    }
    process.exit(sig === "SIGINT" ? 130 : 143);
  };
  process.on("SIGINT", onSignal);
  process.on("SIGTERM", onSignal);

  const report = {
    passed: false,
    timestamp: new Date().toISOString(),
    durationMs: 0,
    mode: opts.url ? "external_url" : "ephemeral_daemon",
    targetUrl: null,
    assetsUrl: null,
    security: null,
    concurrency: null,
    assets: null,
    browser: {
      loginA11y: null,
      wsConnected: false,
      pageErrors: [],
      consoleErrors: [],
      failedRequests: [],
    },
    viewports: {},
    resilience: null,
    visualDiff: null,
    daemonHealth: null,
    screenshots: {},
    failures: [],
    cleanupWarnings: [],
  };

  try {
    let baseUrl = opts.url;
    let token = opts.token;

    if (!baseUrl) {
      if (!fs.existsSync(opts.binary)) {
        throw new Error(`Built simplex-agent binary not found at ${opts.binary}`);
      }
      const port = await getFreePort();
      baseUrl = `http://127.0.0.1:${port}`;
      const outFd = fs.openSync(daemonOutPath, "w");
      const errFd = fs.openSync(daemonErrPath, "w");
      daemonProc = spawn(
        opts.binary,
        [
          "assistant",
          "daemon",
          "--assistant-dir",
          assistantDir,
          "--web",
          "--web-bind",
          "127.0.0.1",
          "--web-port",
          String(port),
        ],
        {
          stdio: ["ignore", outFd, errFd],
          env: { ...process.env, NO_COLOR: "1" },
        }
      );
      fs.closeSync(outFd);
      fs.closeSync(errFd);
      daemonProc.on("exit", (code, sig) => {
        daemonExited = true;
        daemonExitCode = code;
        daemonExitSignal = sig;
      });

      const tokenPath = path.join(assistantDir, "web.token");
      let ready = false;
      for (let i = 0; i < 150; i++) {
        if (daemonExited) {
          const errLog = fs.existsSync(daemonErrPath) ? fs.readFileSync(daemonErrPath, "utf8") : "";
          throw new Error(
            `Ephemeral daemon exited prematurely (code=${daemonExitCode}, sig=${daemonExitSignal}): ${errLog}`
          );
        }
        if (fs.existsSync(tokenPath)) {
          const candidate = fs.readFileSync(tokenPath, "utf8").trim();
          if (candidate.length > 0) {
            try {
              const r = await fetch(`${baseUrl}/`);
              if (r.status === 200) {
                token = candidate;
                ready = true;
                break;
              }
            } catch (err) {
              // Daemon listener still coming up; retry until timeout
              if (i === 149) throw err;
            }
          }
        }
        await sleep(100);
      }
      if (!ready) {
        throw new Error(`Timed out waiting for ephemeral simplex-agent daemon at ${baseUrl}`);
      }
    } else {
      if (!token && opts.tokenFile && fs.existsSync(opts.tokenFile)) {
        token = fs.readFileSync(opts.tokenFile, "utf8").trim();
      }
      if (!token) {
        throw new Error("When using --url, provide --token or --token-file");
      }
    }

    const assetsBaseUrl = opts.assetsUrl || baseUrl;
    report.targetUrl = baseUrl;
    report.assetsUrl = assetsBaseUrl;

    // 3A. Security & Asset HTTP Gate
    const secAssets = await runSecurityAndAssetProbes(baseUrl, assetsBaseUrl, token);
    report.security = secAssets.security;
    report.assets = secAssets.assets;
    for (const f of secAssets.failures) failures.push(f);

    // 3B. Concurrency & Burst Stability Gate
    const burst = await runConcurrencyBurst(baseUrl, token);
    report.concurrency = burst;
    if (!burst.passed) {
      failures.push(`Concurrency burst had ${burst.mismatched.length} unexpected HTTP status(es)`);
    }

    // 3C. Real Chromium Unauthenticated Login Screen (1440x900)
    runAgentBrowser(
      abPath,
      sessionId,
      ["open", `${baseUrl}/`],
      ["--args", "--no-sandbox", "--init-script", initScriptPath, "--json"]
    );
    browserOpened = true;
    runAgentBrowser(abPath, sessionId, ["set", "viewport", "1440", "900"]);
    runAgentBrowser(abPath, sessionId, ["wait", "700"]);

    const loginState = evalJson(
      abPath,
      sessionId,
      `JSON.stringify({
        title: document.title,
        gateVisible: Boolean(document.getElementById("authGate") && !document.getElementById("authGate").classList.contains("hidden")),
        inputVisible: Boolean(document.getElementById("authTokenInput")?.getBoundingClientRect().width > 0),
        submitVisible: Boolean(document.getElementById("authSubmitBtn")?.getBoundingClientRect().width > 0)
      })`
    );
    if (!loginState.gateVisible || !loginState.inputVisible || !loginState.submitVisible) {
      failures.push(`Login screen did not render cleanly: ${JSON.stringify(loginState)}`);
    }

    const loginShot = path.join(screenshotsDir, "01-login-desktop-1440x900.png");
    runAgentBrowser(abPath, sessionId, ["screenshot", loginShot]);
    report.screenshots.loginDesktop = loginShot;

    const loginAxe = summarizeAxe(runAgentBrowser(abPath, sessionId, ["a11y"], ["--json"]));
    report.browser.loginA11y = loginAxe;
    if (loginAxe.seriousOrCriticalCount > 0) {
      failures.push(
        `Unauthenticated login screen has ${loginAxe.seriousOrCriticalCount} serious/critical axe violation(s): ${loginAxe.seriousOrCritical.map((v) => v.id).join(", ")}`
      );
    }

    const loginErrors =
      runAgentBrowser(abPath, sessionId, ["errors"], ["--json"])?.data?.errors || [];
    const loginConsole = (
      runAgentBrowser(abPath, sessionId, ["console"], ["--json"])?.data?.messages || []
    ).filter((m) => (m.type || m.level) === "error");
    const loginNetReqs =
      runAgentBrowser(abPath, sessionId, ["network", "requests"], ["--json"])?.data?.requests || [];
    const loginUnexpectedFailed = loginNetReqs.filter((r) => {
      if (typeof r.status !== "number" || r.status < 400) return false;
      // On unauthenticated page load, GET /api/auth/check -> 401 is the expected auth check
      if (r.status === 401 && typeof r.url === "string" && r.url.endsWith("/api/auth/check"))
        return false;
      return true;
    });
    if (loginErrors.length > 0)
      failures.push(`Page errors on login screen: ${JSON.stringify(loginErrors)}`);
    if (loginConsole.length > 0)
      failures.push(`Console errors on login screen: ${JSON.stringify(loginConsole)}`);
    if (loginUnexpectedFailed.length > 0) {
      failures.push(
        `Unexpected >=400 requests on login screen: ${JSON.stringify(loginUnexpectedFailed.map((r) => ({ url: r.url, status: r.status })))}`
      );
    }

    // 3D. Authenticate & verify PWA shell + live WebSocket connection
    runAgentBrowser(abPath, sessionId, ["network", "requests", "--clear"]);
    runAgentBrowser(abPath, sessionId, ["console", "--clear"]);
    runAgentBrowser(abPath, sessionId, ["errors", "--clear"]);

    runAgentBrowser(abPath, sessionId, ["fill", "#authTokenInput", token]);
    runAgentBrowser(abPath, sessionId, ["click", "#authSubmitBtn"]);

    let authReady = false;
    let lastShellState = null;
    for (let i = 0; i < 30; i++) {
      await sleep(200);
      lastShellState = evalJson(
        abPath,
        sessionId,
        `JSON.stringify({
          gateHidden: Boolean(document.getElementById("authGate")?.classList.contains("hidden")),
          railStatus: document.getElementById("railStatusLabel")?.textContent?.trim() || "",
          wsReadyState: window.__factoryLatestWs ? window.__factoryLatestWs.readyState : -1,
          wsCount: (window.__factoryWsList || []).length
        })`
      );
      if (
        lastShellState.gateHidden &&
        lastShellState.wsReadyState === 1 &&
        lastShellState.railStatus === "Connected"
      ) {
        authReady = true;
        break;
      }
    }
    report.browser.wsConnected = authReady;
    if (!authReady) {
      failures.push(
        `Authenticated PWA shell / WebSocket failed to connect: ${JSON.stringify(lastShellState)}`
      );
    }

    // 3E. Multi-Viewport Layout, Bounding-Box, Overlap, A11y/Contrast & Screenshots
    const viewports = [
      {
        key: "desktop-1440x900",
        width: 1440,
        height: 900,
        expectRail: true,
        shot: "02-shell-desktop-1440x900.png",
      },
      {
        key: "fold-768x900",
        width: 768,
        height: 900,
        expectRail: false,
        shot: "02b-shell-fold-768x900.png",
      },
      {
        key: "mobile-390x844",
        width: 390,
        height: 844,
        expectRail: false,
        shot: "03-shell-mobile-390x844.png",
      },
      {
        key: "mobile-320x568",
        width: 320,
        height: 568,
        expectRail: false,
        shot: "04-shell-mobile-320x568.png",
      },
    ];

    const recordedLayoutBounds = {};
    for (const vp of viewports) {
      runAgentBrowser(abPath, sessionId, ["set", "viewport", String(vp.width), String(vp.height)]);
      runAgentBrowser(abPath, sessionId, ["wait", "350"]);

      const shotPath = path.join(screenshotsDir, vp.shot);
      runAgentBrowser(abPath, sessionId, ["screenshot", shotPath]);
      report.screenshots[vp.key] = shotPath;

      const domAudit = evalJson(
        abPath,
        sessionId,
        buildViewportAuditExpression(vp.key, vp.expectRail)
      );
      const axeAudit = summarizeAxe(runAgentBrowser(abPath, sessionId, ["a11y"], ["--json"]));

      recordedLayoutBounds[vp.key] = {};
      for (const [elKey, elInfo] of Object.entries(domAudit.coreElements || {})) {
        if (elInfo && elInfo.rect) recordedLayoutBounds[vp.key][elKey] = elInfo.rect;
      }

      report.viewports[vp.key] = {
        ...domAudit,
        axe: axeAudit,
        screenshot: shotPath,
      };

      if (!domAudit.overflow.passed) {
        failures.push(
          `[${vp.key}] Horizontal overflow detected: ${domAudit.overflow.overflowPx}px (scrollWidth=${domAudit.overflow.docScrollWidth} > innerWidth=${vp.width})`
        );
      }
      if (domAudit.calmUxInvariants && !domAudit.calmUxInvariants.passed) {
        failures.push(
          `[${vp.key}] Calm UX / Three-Zone ADE invariant violation: ${JSON.stringify(domAudit.calmUxInvariants)}`
        );
      }
      if (domAudit.missingCoreElements.length > 0) {
        failures.push(
          `[${vp.key}] Missing/invisible core UI elements: ${domAudit.missingCoreElements.map((e) => e.key).join(", ")}`
        );
      }
      if (domAudit.clippedControls.length > 0) {
        failures.push(
          `[${vp.key}] Clipped primary interactive controls: ${JSON.stringify(domAudit.clippedControls)}`
        );
      }
      if (domAudit.overlappingPairs.length > 0) {
        failures.push(
          `[${vp.key}] Overlapping sibling interactive elements: ${JSON.stringify(domAudit.overlappingPairs)}`
        );
      }
      if (domAudit.builtInA11y.unnamedControls.length > 0) {
        failures.push(
          `[${vp.key}] Interactive controls missing accessible names: ${JSON.stringify(domAudit.builtInA11y.unnamedControls)}`
        );
      }
      if (domAudit.builtInA11y.headingSkips.length > 0) {
        failures.push(
          `[${vp.key}] Heading hierarchy skipped levels: ${JSON.stringify(domAudit.builtInA11y.headingSkips)}`
        );
      }
      if (domAudit.builtInA11y.seriousContrastFailures.length > 0) {
        failures.push(
          `[${vp.key}] Serious WCAG contrast failures (<3.0:1): ${JSON.stringify(domAudit.builtInA11y.seriousContrastFailures)}`
        );
      }
      if (axeAudit.seriousOrCriticalCount > 0) {
        failures.push(
          `[${vp.key}] axe-core reported ${axeAudit.seriousOrCriticalCount} serious/critical violation(s): ${axeAudit.seriousOrCritical.map((v) => v.id).join(", ")}`
        );
      }
    }

    // 3F. Interactive State + Malformed Streaming Chunk & Scroll-Anchor Resilience (1440x900)
    runAgentBrowser(abPath, sessionId, ["set", "viewport", "1440", "900"]);
    runAgentBrowser(abPath, sessionId, ["wait", "250"]);

    runAgentBrowser(abPath, sessionId, [
      "fill",
      "#composerInput",
      "Factory verification interactive draft",
    ]);
    runAgentBrowser(abPath, sessionId, ["click", "#moreMenuBtn"]);
    runAgentBrowser(abPath, sessionId, ["wait", "200"]);
    const interactiveShot = path.join(screenshotsDir, "05-interactive-desktop-1440x900.png");
    runAgentBrowser(abPath, sessionId, ["screenshot", interactiveShot]);
    report.screenshots.interactiveDesktop = interactiveShot;
    // Close menu & clear draft cleanly
    runAgentBrowser(abPath, sessionId, ["click", "#moreMenuBtn"]);
    runAgentBrowser(abPath, sessionId, ["fill", "#composerInput", ""]);

    // Populate long transcript, scroll up, inject malformed + streaming chunks, assert scroll anchor preserved
    const popRes = evalJson(abPath, sessionId, POPULATE_SCROLL_STREAM_EXPR);
    runAgentBrowser(abPath, sessionId, ["wait", "250"]);
    const populatedShot = path.join(screenshotsDir, "06-stream-populated-1440x900.png");
    runAgentBrowser(abPath, sessionId, ["screenshot", populatedShot]);
    report.screenshots.streamPopulatedDesktop = populatedShot;

    const scrollUpRes = evalJson(abPath, sessionId, SCROLL_UP_EXPR);
    runAgentBrowser(abPath, sessionId, ["wait", "200"]);

    const injectRes = evalJson(abPath, sessionId, INJECT_MALFORMED_AND_STREAM_EXPR);
    runAgentBrowser(abPath, sessionId, ["wait", "300"]);
    const anchorAfterRes = evalJson(abPath, sessionId, READ_SCROLL_ANCHOR_EXPR);

    const corruptSnapRes = evalJson(abPath, sessionId, INJECT_CORRUPT_SNAPSHOT_EXPR);
    runAgentBrowser(abPath, sessionId, ["wait", "150"]);

    const scrollDelta = Math.abs((anchorAfterRes.scrollTop ?? 0) - (injectRes.anchorBefore ?? 0));
    const wasScrolledUp = (injectRes.maxScrollBefore ?? 0) - (injectRes.anchorBefore ?? 0) >= 200;
    const contentGrew = (anchorAfterRes.maxScroll ?? 0) > (injectRes.maxScrollBefore ?? 0);
    const liveStreamHostRendered = Boolean(injectRes.liveStreamHostRendered);
    const liveStreamScrollDelta = injectRes.liveStreamScrollDelta ?? 0;
    const liveStreamStayedAnchored = Boolean(injectRes.liveStreamStayedAnchored);
    const stayedAnchored =
      wasScrolledUp &&
      scrollDelta <= 40 &&
      (anchorAfterRes.scrollTop ?? 0) < (anchorAfterRes.maxScroll ?? 0) - 150;

    report.resilience = {
      populate: popRes,
      scrollUp: scrollUpRes,
      malformedPayloadCount: injectRes.malformedCount ?? 0,
      anchorBefore: injectRes.anchorBefore,
      scrollTopDuringLiveStream: injectRes.scrollTopDuringLiveStream,
      maxScrollDuringLiveStream: injectRes.maxScrollDuringLiveStream,
      liveStreamScrollDeltaPx: liveStreamScrollDelta,
      liveStreamHostRendered,
      liveStreamStayedAnchored,
      anchorAfter: anchorAfterRes.scrollTop,
      scrollDeltaPx: scrollDelta,
      maxScrollBefore: injectRes.maxScrollBefore,
      maxScrollAfter: anchorAfterRes.maxScroll,
      wasScrolledUp,
      contentGrew,
      streamRenderedFinalEntry: anchorAfterRes.streamRenderedFinalEntry,
      jumpLatestVisible: anchorAfterRes.jumpLatestVisible,
      corruptSnapshotHandled: Boolean(corruptSnapRes.ok),
      stayedAnchored: liveStreamStayedAnchored && stayedAnchored,
    };

    if (!popRes.ok || !scrollUpRes.ok || !injectRes.ok) {
      failures.push(
        `Resilience setup failed: ${JSON.stringify({ popRes, scrollUpRes, injectRes })}`
      );
    } else {
      if (!wasScrolledUp) {
        failures.push(
          `Scroll-anchor test did not establish scrolled-up reading position (maxScrollBefore=${injectRes.maxScrollBefore}, anchorBefore=${injectRes.anchorBefore})`
        );
      }
      if (!liveStreamHostRendered) {
        failures.push(
          `Live stream_delta chunks did not render into #liveStreamHost before entry_append`
        );
      }
      if (!liveStreamStayedAnchored) {
        failures.push(
          `Scroll anchor broken during live stream_delta (before entry_append): before=${injectRes.anchorBefore}, duringLiveStream=${injectRes.scrollTopDuringLiveStream}, delta=${liveStreamScrollDelta}px, maxDuringLiveStream=${injectRes.maxScrollDuringLiveStream}`
        );
      }
      if (!contentGrew || !anchorAfterRes.streamRenderedFinalEntry) {
        failures.push(
          `Streamed chunks failed to render into conversation stream (contentGrew=${contentGrew}, rendered=${anchorAfterRes.streamRenderedFinalEntry})`
        );
      }
      if (!stayedAnchored) {
        failures.push(
          `Scroll anchor broken after entry_append: before=${injectRes.anchorBefore}, after=${anchorAfterRes.scrollTop}, delta=${scrollDelta}px, maxAfter=${anchorAfterRes.maxScroll}`
        );
      }
    }

    // 3F-2. v0.6.0 Integration Gate: Ghostty VT WASM Terminal + Unified Right-Dock Split + Canonical URL Router Deep-Link
    const preNavInPageErrors = evalJson(
      abPath,
      sessionId,
      `JSON.stringify({ errors: window.__factoryErrors || [], consoleErrors: window.__factoryConsoleErrors || [] })`
    );

    // Reload authenticated / before opening Ghostty Terminal so any proxy that strips
    // 'wasm-unsafe-eval' only on authenticated document responses is caught immediately.
    runAgentBrowser(abPath, sessionId, ["open", `${baseUrl}/`]);
    for (let i = 0; i < 30; i++) {
      await sleep(200);
      const reloadedShell = evalJson(
        abPath,
        sessionId,
        `JSON.stringify({
          gateHidden: Boolean(document.getElementById("authGate")?.classList.contains("hidden")),
          hasDock: Boolean(window.SimplexDock && typeof window.SimplexDock.open === "function"),
          hasTerm: Boolean(window.SimplexTerminal && typeof window.SimplexTerminal.getState === "function")
        })`
      );
      if (reloadedShell.gateHidden && reloadedShell.hasDock && reloadedShell.hasTerm) {
        break;
      }
    }

    // 3F-2a. Open Ghostty VT WASM Terminal inside unified Right-Dock and verify live PTY echo
    const dockOpenState = evalJson(
      abPath,
      sessionId,
      `(function () {
        if (!window.SimplexDock || typeof window.SimplexDock.open !== "function") {
          return JSON.stringify({ ok: false, reason: "SimplexDock missing" });
        }
        window.SimplexDock.open("terminal");
        return JSON.stringify({
          ok: true,
          dockOpen: Boolean(document.getElementById("app")?.classList.contains("dock-open")),
          terminalPanes: document.querySelectorAll("#dockTerminalPane").length,
          lenses: Array.from(document.querySelectorAll("#dockLensSwitcher [data-dock-lens]")).map((el) => el.getAttribute("data-dock-lens"))
        });
      })()`
    );

    let termReady = false;
    let termState = null;
    for (let i = 0; i < 40; i++) {
      await sleep(200);
      termState = evalJson(
        abPath,
        sessionId,
        `JSON.stringify(window.SimplexTerminal ? window.SimplexTerminal.getState() : { missing: true })`
      );
      if (
        termState.ghosttyLoaded &&
        termState.termOpen &&
        termState.wsOpen &&
        termState.activeSessionId
      ) {
        termReady = true;
        break;
      }
    }

    let termEchoMatched = false;
    if (termReady) {
      evalJson(
        abPath,
        sessionId,
        `JSON.stringify({ sent: Boolean(window.SimplexTerminal.sendInput("echo SIMPLEX_V060_GHOSTTY_OK\\n")) })`
      );
      for (let i = 0; i < 25; i++) {
        await sleep(150);
        const screenProbe = evalJson(
          abPath,
          sessionId,
          `JSON.stringify({ text: window.SimplexTerminal.readScreenText() })`
        );
        if (screenProbe.text && screenProbe.text.includes("SIMPLEX_V060_GHOSTTY_OK")) {
          termEchoMatched = true;
          break;
        }
      }
    }

    const termShot = path.join(screenshotsDir, "07-ghostty-terminal-desktop-1440x900.png");
    runAgentBrowser(abPath, sessionId, ["screenshot", termShot]);
    report.screenshots.ghosttyTerminalDesktop = termShot;

    const termOverflow = evalJson(
      abPath,
      sessionId,
      `JSON.stringify({ overflowPx: Math.max(0, document.documentElement.scrollWidth - window.innerWidth) })`
    );

    // 3F-2b. Switch to unified Split lens (Browser + Ghostty Terminal side-by-side)
    const splitState = evalJson(
      abPath,
      sessionId,
      `(function () {
        window.SimplexDock.open("split");
        const wrap = document.querySelector(".dock-split-wrap");
        const browserVisible = Boolean(document.getElementById("browserPanel") && !document.getElementById("browserPanel").classList.contains("hidden"));
        const termVisible = Boolean(document.getElementById("dockTerminalPane") && !document.getElementById("dockTerminalPane").classList.contains("hidden"));
        const overflowPx = Math.max(0, document.documentElement.scrollWidth - window.innerWidth);
        return JSON.stringify({
          splitWrapPresent: Boolean(wrap),
          browserVisible,
          termVisible,
          terminalPanes: document.querySelectorAll("#dockTerminalPane").length,
          overflowPx
        });
      })()`
    );
    await sleep(250);
    const splitShot = path.join(screenshotsDir, "08-right-dock-split-desktop-1440x900.png");
    runAgentBrowser(abPath, sessionId, ["screenshot", splitShot]);
    report.screenshots.rightDockSplitDesktop = splitShot;

    // Cleanly close test PTY session and dock
    if (termState && termState.activeSessionId) {
      await fetch(
        `${baseUrl}/api/terminal/sessions?session=${encodeURIComponent(termState.activeSessionId)}`,
        {
          method: "DELETE",
          headers: { Authorization: `Bearer ${token}` },
        }
      ).catch(() => {});
    }
    evalJson(
      abPath,
      sessionId,
      `JSON.stringify({ closed: (window.SimplexDock && window.SimplexDock.close(), true) })`
    );

    // 3F-2c. Canonical URL Router + Zig SPA Deep-Link Fallback (reload on /work/recent + unknown route recovery)
    runAgentBrowser(abPath, sessionId, ["open", `${baseUrl}/work/recent`]);
    let deepLinkReady = false;
    let deepLinkState = null;
    for (let i = 0; i < 30; i++) {
      await sleep(200);
      deepLinkState = evalJson(
        abPath,
        sessionId,
        `JSON.stringify({
          pathname: window.location.pathname,
          gateHidden: Boolean(document.getElementById("authGate")?.classList.contains("hidden")),
          workVisible: Boolean(document.getElementById("workDashboard") && !document.getElementById("workDashboard").classList.contains("hidden")),
          recentActive: Boolean(document.getElementById("wdTabRecent")?.classList.contains("active")),
          overflowPx: Math.max(0, document.documentElement.scrollWidth - window.innerWidth)
        })`
      );
      if (
        deepLinkState.gateHidden &&
        deepLinkState.pathname === "/work/recent" &&
        deepLinkState.workVisible &&
        deepLinkState.recentActive
      ) {
        deepLinkReady = true;
        break;
      }
    }

    runAgentBrowser(abPath, sessionId, ["open", `${baseUrl}/nonexistent-v060-route`]);
    let recoveryReady = false;
    let recoveryState = null;
    for (let i = 0; i < 25; i++) {
      await sleep(200);
      recoveryState = evalJson(
        abPath,
        sessionId,
        `JSON.stringify({
          pathname: window.location.pathname,
          gateHidden: Boolean(document.getElementById("authGate")?.classList.contains("hidden")),
          hasRecoveryCard: Boolean(document.querySelector(".route-recovery-card")),
          overflowPx: Math.max(0, document.documentElement.scrollWidth - window.innerWidth)
        })`
      );
      if (recoveryState.gateHidden && recoveryState.hasRecoveryCard) {
        recoveryReady = true;
        break;
      }
    }

    if (recoveryReady) {
      runAgentBrowser(abPath, sessionId, ["click", '[data-action="route-go-assistant"]']);
      await sleep(250);
    }
    const postRecoveryPath = evalJson(
      abPath,
      sessionId,
      `JSON.stringify({ pathname: window.location.pathname })`
    );

    report.v060 = {
      dockOpenState,
      termReady,
      termState,
      termEchoMatched,
      termOverflowPx: termOverflow.overflowPx,
      splitState,
      deepLinkReady,
      deepLinkState,
      recoveryReady,
      recoveryState,
      postRecoveryPath: postRecoveryPath.pathname,
    };

    if (!dockOpenState.ok || dockOpenState.terminalPanes !== 1) {
      failures.push(
        `Unified Right-Dock terminal invariant failed: ${JSON.stringify(dockOpenState)}`
      );
    }
    if (!termReady || !termEchoMatched) {
      failures.push(
        `Ghostty VT WASM terminal live PTY check failed: termReady=${termReady}, echo=${termEchoMatched}, state=${JSON.stringify(termState)}`
      );
    }
    if ((termOverflow.overflowPx || 0) > 0) {
      failures.push(
        `Ghostty Terminal pane caused horizontal overflow: ${termOverflow.overflowPx}px`
      );
    }
    if (
      !splitState.splitWrapPresent ||
      !splitState.browserVisible ||
      !splitState.termVisible ||
      splitState.terminalPanes !== 1 ||
      (splitState.overflowPx || 0) > 0
    ) {
      failures.push(
        `Unified Right-Dock Split lens invariant failed: ${JSON.stringify(splitState)}`
      );
    }
    if (!deepLinkReady || (deepLinkState && deepLinkState.overflowPx > 0)) {
      failures.push(
        `Canonical URL Router SPA deep-link (/work/recent) failed: ${JSON.stringify(deepLinkState)}`
      );
    }
    if (!recoveryReady || postRecoveryPath.pathname !== "/") {
      failures.push(
        `Canonical URL Router unknown-route recovery failed: recovery=${JSON.stringify(recoveryState)}, afterClick=${JSON.stringify(postRecoveryPath)}`
      );
    }

    // Collect final browser errors, console errors, and network failures
    const abErrors = runAgentBrowser(abPath, sessionId, ["errors"], ["--json"])?.data?.errors || [];
    const abConsoleErrors = (
      runAgentBrowser(abPath, sessionId, ["console"], ["--json"])?.data?.messages || []
    ).filter((m) => (m.type || m.level) === "error");
    const abNetReqs =
      runAgentBrowser(abPath, sessionId, ["network", "requests"], ["--json"])?.data?.requests || [];
    const failedNetReqs = abNetReqs
      .filter((r) => typeof r.status === "number" && r.status >= 400)
      .map((r) => ({ method: r.method, url: r.url, status: r.status }));

    const inPageErrors = evalJson(
      abPath,
      sessionId,
      `JSON.stringify({ errors: window.__factoryErrors || [], consoleErrors: window.__factoryConsoleErrors || [] })`
    );

    report.browser.pageErrors = [
      ...abErrors,
      ...(preNavInPageErrors.errors || []),
      ...(inPageErrors.errors || []),
    ];
    report.browser.consoleErrors = [
      ...abConsoleErrors,
      ...(preNavInPageErrors.consoleErrors || []),
      ...(inPageErrors.consoleErrors || []),
    ];
    report.browser.failedRequests = failedNetReqs;

    if (report.browser.pageErrors.length > 0) {
      failures.push(`Uncaught page errors detected: ${JSON.stringify(report.browser.pageErrors)}`);
    }
    if (report.browser.consoleErrors.length > 0) {
      failures.push(`Console errors detected: ${JSON.stringify(report.browser.consoleErrors)}`);
    }
    if (failedNetReqs.length > 0) {
      failures.push(
        `Failed HTTP >=400 asset/API requests after auth: ${JSON.stringify(failedNetReqs)}`
      );
    }

    // Save layout-bounds.json alongside screenshots
    const layoutBoundsPath = path.join(screenshotsDir, "layout-bounds.json");
    fs.writeFileSync(
      layoutBoundsPath,
      JSON.stringify(recordedLayoutBounds, null, 2) + "\n",
      "utf8"
    );

    // 3G. Visual & Layout Regression Diff Gate (optional --baseline-dir)
    if (opts.baselineDir) {
      fs.mkdirSync(opts.baselineDir, { recursive: true });
      const baselineLayoutPath = path.join(opts.baselineDir, "layout-bounds.json");
      if (opts.updateBaseline) {
        const updatedFiles = [];
        for (const [_name, shotPath] of Object.entries(report.screenshots)) {
          const dst = path.join(opts.baselineDir, path.basename(shotPath));
          fs.copyFileSync(shotPath, dst);
          updatedFiles.push(path.basename(shotPath));
        }
        fs.copyFileSync(layoutBoundsPath, baselineLayoutPath);
        report.visualDiff = {
          mode: "updated_baseline",
          baselineDir: opts.baselineDir,
          files: updatedFiles,
          passed: true,
        };
      } else {
        const pixelDiffs = [];
        let allVisualPassed = true;
        for (const [name, shotPath] of Object.entries(report.screenshots)) {
          const basePath = path.join(opts.baselineDir, path.basename(shotPath));
          if (!fs.existsSync(basePath)) {
            allVisualPassed = false;
            pixelDiffs.push({
              name,
              file: path.basename(shotPath),
              passed: false,
              reason: `Missing baseline screenshot: ${basePath}`,
            });
            failures.push(`Visual baseline missing: ${basePath}`);
            continue;
          }
          const diff = diffPngFiles(basePath, shotPath, { maxDiffRatio: opts.maxPixelDiff });
          pixelDiffs.push({ name, file: path.basename(shotPath), ...diff });
          if (!diff.passed) {
            allVisualPassed = false;
            failures.push(`Visual pixel regression in ${path.basename(shotPath)}: ${diff.reason}`);
          }
        }
        let layoutDiff = null;
        if (fs.existsSync(baselineLayoutPath)) {
          const baseBounds = JSON.parse(fs.readFileSync(baselineLayoutPath, "utf8"));
          layoutDiff = diffLayoutBounds(baseBounds, recordedLayoutBounds, opts.maxLayoutShift);
          if (!layoutDiff.passed) {
            allVisualPassed = false;
            failures.push(
              `Layout bounds regression exceeded ${opts.maxLayoutShift}px (observed ${layoutDiff.maxShiftObserved}px)`
            );
          }
        }
        report.visualDiff = {
          mode: "compared",
          baselineDir: opts.baselineDir,
          maxPixelDiff: opts.maxPixelDiff,
          maxLayoutShift: opts.maxLayoutShift,
          pixelDiffs,
          layoutDiff,
          passed: allVisualPassed,
        };
      }
    }
  } catch (err) {
    failures.push(`Fatal E2E harness error: ${err && err.stack ? err.stack : String(err)}`);
  } finally {
    closeBrowser();
    await stopDaemon();

    // 3H. Always scan ephemeral daemon stderr for crashes/panics BEFORE cleaning up tmpRoot
    if (daemonProc) {
      const stderrText = fs.existsSync(daemonErrPath) ? fs.readFileSync(daemonErrPath, "utf8") : "";
      const panicPatterns = [
        /panic:/i,
        /segmentation fault/i,
        /bus error/i,
        /\bSIGSEGV\b/,
        /\bSIGABRT\b/,
        /reached unreachable code/i,
        /integer overflow/i,
        /index out of bounds/i,
        /assertion failed/i,
        /thread \d+ panic/i,
      ];
      const matchedPanics = [];
      for (const re of panicPatterns) {
        if (re.test(stderrText)) matchedPanics.push(String(re));
      }

      const stderrLines = stderrText.split(/\r?\n/);
      const firstPanicIdx = stderrLines.findIndex((line) =>
        panicPatterns.some((re) => re.test(line))
      );
      let panicLines = [];
      if (firstPanicIdx >= 0) {
        panicLines = stderrLines
          .slice(firstPanicIdx, firstPanicIdx + 40)
          .map((l) => l.trimEnd())
          .filter((l) => l.length > 0);
      } else {
        panicLines = stderrLines
          .filter((line) => /\.zig:\d+:\d+|stack trace|0x[0-9a-f]{6,}/i.test(line))
          .slice(0, 40)
          .map((l) => l.trimEnd());
      }

      const fatalCrashSignals = new Set(["SIGABRT", "SIGSEGV", "SIGBUS", "SIGILL", "SIGFPE"]);
      const crashedUnexpectedly =
        daemonExited &&
        (fatalCrashSignals.has(daemonExitSignal) ||
          (!daemonStopRequested &&
            (daemonExitSignal !== null || (daemonExitCode !== null && daemonExitCode !== 0))));

      report.daemonHealth = {
        exitCode: daemonExitCode,
        exitSignal: daemonExitSignal,
        crashedUnexpectedly,
        stderrBytes: stderrText.length,
        matchedPanics,
        panicLines,
        preservedStderrLog: null,
        passed: matchedPanics.length === 0 && !crashedUnexpectedly,
      };
      if (matchedPanics.length > 0) {
        const excerpt =
          panicLines.length > 0 ? `\n    ${panicLines.slice(0, 12).join("\n    ")}` : "";
        failures.push(
          `Daemon stderr contained crash/panic signature(s): ${matchedPanics.join(", ")}${excerpt}`
        );
      } else if (crashedUnexpectedly) {
        failures.push(
          `Ephemeral daemon exited unexpectedly during E2E run (code=${daemonExitCode}, signal=${daemonExitSignal})`
        );
      }
    }

    report.failures = failures;
    report.cleanupWarnings = cleanupWarnings;
    report.passed = failures.length === 0;
    report.durationMs = Date.now() - startTime;

    // Preserve daemon.stderr.log whenever Stage 3 fails (into --screenshots-dir / failure dir AND report dir)
    const preservedStderrPaths = [];
    if (!report.passed && fs.existsSync(daemonErrPath)) {
      if (!ownScreenshotsTemp) {
        const dstShotsLog = path.join(screenshotsDir, "daemon.stderr.log");
        fs.copyFileSync(daemonErrPath, dstShotsLog);
        preservedStderrPaths.push(dstShotsLog);
      } else {
        fs.copyFileSync(daemonErrPath, path.join(screenshotsDir, "daemon.stderr.log"));
      }
      if (opts.reportPath) {
        const reportDir = path.dirname(opts.reportPath);
        fs.mkdirSync(reportDir, { recursive: true });
        const dstReportLog = path.join(reportDir, "daemon.stderr.log");
        if (!preservedStderrPaths.includes(dstReportLog)) {
          fs.copyFileSync(daemonErrPath, dstReportLog);
          preservedStderrPaths.push(dstReportLog);
        }
      }
    }

    if (!report.passed && ownScreenshotsTemp) {
      const preservedDir = path.join(os.tmpdir(), `simplex-factory-fail-shots-${Date.now()}`);
      fs.cpSync(screenshotsDir, preservedDir, { recursive: true });
      report.failureScreenshotsDir = preservedDir;
      const preservedInTemp = path.join(preservedDir, "daemon.stderr.log");
      if (fs.existsSync(preservedInTemp) && !preservedStderrPaths.includes(preservedInTemp)) {
        preservedStderrPaths.unshift(preservedInTemp);
      }
      keepTempScreenshotsOnFail = true;
    }

    if (preservedStderrPaths.length > 0) {
      report.preservedStderrLog = preservedStderrPaths[0];
      report.preservedStderrLogs = preservedStderrPaths;
      if (report.daemonHealth) {
        report.daemonHealth.preservedStderrLog = preservedStderrPaths[0];
      }
    }

    if (opts.reportPath) {
      fs.mkdirSync(path.dirname(opts.reportPath), { recursive: true });
      fs.writeFileSync(opts.reportPath, JSON.stringify(report, null, 2) + "\n", "utf8");
    }

    try {
      fs.rmSync(tmpRoot, { recursive: true, force: true });
    } catch (rmErr) {
      console.error(`[e2e] cleanup warning removing ${tmpRoot}: ${rmErr.message}`);
    }
  }

  // Human-readable summary
  console.log(
    `[stage-3] Target: ${report.targetUrl || "n/a"} (${report.mode}, ${report.durationMs}ms)`
  );
  if (report.security) {
    console.log(`[stage-3] Security probes: ${JSON.stringify(report.security.unauthResults)}`);
  }
  if (report.concurrency) {
    console.log(
      `[stage-3] Concurrency burst: ${report.concurrency.totalRequests} parallel reqs (${report.concurrency.auth200Count}x200 auth, ${report.concurrency.unauth401Count}x401 unauth, ${report.concurrency.static200Count}x200 static) in ${report.concurrency.durationMs}ms`
    );
  }
  console.log(
    `[stage-3] Browser: wsConnected=${report.browser.wsConnected}, pageErrors=${report.browser.pageErrors.length}, consoleErrors=${report.browser.consoleErrors.length}, failedReqs=${report.browser.failedRequests.length}`
  );
  for (const [vpKey, vp] of Object.entries(report.viewports)) {
    console.log(
      `[stage-3] Viewport ${vpKey}: overflow=${vp.overflow.overflowPx}px, clipped=${vp.clippedControls.length}, overlaps=${vp.overlappingPairs.length}, axeSerious=${vp.axe.seriousOrCriticalCount}, minContrast=${vp.builtInA11y.minContrastRatio ?? "n/a"}:1`
    );
  }
  if (report.resilience) {
    console.log(
      `[stage-3] Stream resilience: malformed=${report.resilience.malformedPayloadCount}, liveStreamAnchor=${report.resilience.anchorBefore}->${report.resilience.scrollTopDuringLiveStream} (delta=${report.resilience.liveStreamScrollDeltaPx}px, hostRendered=${report.resilience.liveStreamHostRendered}), finalAnchor=${report.resilience.anchorBefore}->${report.resilience.anchorAfter} (delta=${report.resilience.scrollDeltaPx}px, anchored=${report.resilience.stayedAnchored})`
    );
  }
  if (report.visualDiff) {
    console.log(
      `[stage-3] Visual diff (${report.visualDiff.mode}): passed=${report.visualDiff.passed}`
    );
  }
  if (report.daemonHealth) {
    console.log(
      `[stage-3] Daemon health: panics=${report.daemonHealth.matchedPanics.length}, crashedUnexpectedly=${Boolean(report.daemonHealth.crashedUnexpectedly)}, stderrBytes=${report.daemonHealth.stderrBytes}`
    );
    if (report.daemonHealth.panicLines && report.daemonHealth.panicLines.length > 0) {
      console.error(
        `[stage-3] Daemon panic/traceback excerpt (${report.daemonHealth.panicLines.length} line(s)):`
      );
      for (const pl of report.daemonHealth.panicLines.slice(0, 12)) {
        console.error(`    ${pl}`);
      }
    }
  }
  if (opts.reportPath) {
    console.log(`[stage-3] JSON report written: ${opts.reportPath}`);
  }
  if (report.preservedStderrLog) {
    console.error(`[stage-3] Preserved daemon stderr log at: ${report.preservedStderrLog}`);
  }
  if (keepTempScreenshotsOnFail && report.failureScreenshotsDir) {
    console.error(
      `[stage-3] Diagnostic failure screenshots preserved at: ${report.failureScreenshotsDir}`
    );
  }

  if (!report.passed) {
    console.error(`\n[stage-3] FAILED with ${report.failures.length} error(s):`);
    for (const f of report.failures) {
      console.error(`  - ${f}`);
    }
    process.exit(1);
  }

  console.log("[stage-3] PASS");
  process.exit(0);
}

main().catch((err) => {
  console.error(`[stage-3] Unhandled fatal error: ${err && err.stack ? err.stack : String(err)}`);
  process.exit(1);
});
