#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { auditLiveProxyParity, cspAllowsWasm } from "./lib/semantic-extract.mjs";

const require = createRequire(import.meta.url);

function parseArgs(argv) {
  const opts = {
    binary: path.resolve("zig-out/bin/simplex-agent"),
    chromiumPath: process.env.CHROMIUM_EXECUTABLE || "",
    json: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--binary") opts.binary = path.resolve(argv[++i]);
    else if (arg === "--chromium") opts.chromiumPath = argv[++i];
    else if (arg === "--json") opts.json = true;
    else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: e2e-ghostty-wasm.mjs [--binary path/to/simplex-agent] [--chromium path] [--json]"
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return opts;
}

function loadPlaywrightChromium() {
  const candidates = [
    process.env.PLAYWRIGHT_CORE_PATH,
    "playwright-core",
    "playwright",
    "/tmp/pw-runner/node_modules/playwright-core",
    "/usr/lib/node_modules/openclaw/node_modules/playwright-core",
  ].filter(Boolean);
  for (const modPath of candidates) {
    try {
      const mod = require(modPath);
      if (mod && mod.chromium) return mod.chromium;
    } catch (_) {}
  }
  throw new Error(
    "Could not locate playwright-core. Set PLAYWRIGHT_CORE_PATH or install playwright-core."
  );
}

function resolveChromiumExecutable(explicitPath) {
  const candidates = [
    explicitPath,
    "/home/agent/.agent-browser/browsers/chrome-159.0.8154.107/chrome",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/usr/bin/google-chrome",
  ].filter(Boolean);
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return undefined;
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

async function startEphemeralDaemon(binaryPath, tmpDir) {
  if (!fs.existsSync(binaryPath)) {
    throw new Error(`simplex-agent binary not found at ${binaryPath} (run zig build first)`);
  }
  const assistantDir = path.join(tmpDir, "assistant");
  fs.mkdirSync(assistantDir, { recursive: true });
  const port = await getFreePort();
  const baseUrl = `http://127.0.0.1:${port}`;
  const errPath = path.join(tmpDir, "daemon.err");
  const errFd = fs.openSync(errPath, "w");
  const proc = spawn(
    binaryPath,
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
    { stdio: ["ignore", "ignore", errFd], env: { ...process.env, NO_COLOR: "1" } }
  );
  fs.closeSync(errFd);

  let exited = false;
  proc.on("exit", () => {
    exited = true;
  });

  const tokenPath = path.join(assistantDir, "web.token");
  let token = "";
  for (let i = 0; i < 120; i++) {
    if (exited) {
      const errLog = fs.existsSync(errPath) ? fs.readFileSync(errPath, "utf8") : "";
      throw new Error(`Ephemeral daemon exited prematurely: ${errLog}`);
    }
    if (fs.existsSync(tokenPath)) {
      const candidate = fs.readFileSync(tokenPath, "utf8").trim();
      if (candidate) {
        try {
          const r = await fetch(`${baseUrl}/`);
          if (r.status === 200) {
            token = candidate;
            break;
          }
        } catch (_) {}
      }
    }
    await sleep(100);
  }
  if (!token) throw new Error(`Timed out waiting for ephemeral daemon at ${baseUrl}`);

  return {
    port,
    baseUrl,
    token,
    async stop() {
      if (exited) return;
      try {
        proc.kill("SIGTERM");
      } catch (_) {}
      for (let i = 0; i < 25 && !exited; i++) await sleep(80);
      if (!exited) {
        try {
          proc.kill("SIGKILL");
        } catch (_) {}
      }
    },
  };
}

function createCspTestProxy(upstreamPort, modeRef) {
  const brokenCsp =
    "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; connect-src 'self' ws: wss:; frame-ancestors 'none'";
  const fixedCsp =
    "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; img-src 'self' data: blob:; connect-src 'self' ws: wss:; frame-ancestors 'none'";

  const server = http.createServer((req, res) => {
    const reqPath = (req.url || "/").split("?")[0];
    const isAuthedHint =
      Boolean(req.headers.cookie && req.headers.cookie.includes("simplex")) ||
      Boolean(req.headers.authorization);

    const upReq = http.request(
      {
        hostname: "127.0.0.1",
        port: upstreamPort,
        path: req.url,
        method: req.method,
        headers: { ...req.headers },
      },
      (upRes) => {
        const outHeaders = { ...upRes.headers };
        if (reqPath === "/" || reqPath === "/index.html") {
          outHeaders["x-simplex-hot-reload"] = "1";
          if (isAuthedHint) {
            outHeaders["content-security-policy"] =
              modeRef.mode === "strip_csp" ? brokenCsp : fixedCsp;
          }
        } else if (reqPath.startsWith("/terminal/")) {
          outHeaders["x-simplex-hot-reload"] = "1";
          outHeaders["content-security-policy"] =
            modeRef.mode === "strip_csp" ? brokenCsp : fixedCsp;
        }
        res.writeHead(upRes.statusCode || 502, outHeaders);
        upRes.pipe(res);
      }
    );
    upReq.on("error", (err) => {
      if (!res.headersSent) {
        res.writeHead(502, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: err.message }));
      }
    });
    req.pipe(upReq);
  });

  server.on("upgrade", (req, socket, head) => {
    const upSock = net.connect(upstreamPort, "127.0.0.1", () => {
      const rawHeaders = Object.entries(req.headers)
        .map(([k, v]) => `${k}: ${Array.isArray(v) ? v.join(", ") : v}`)
        .join("\r\n");
      upSock.write(`${req.method} ${req.url} HTTP/1.1\r\n${rawHeaders}\r\n\r\n`);
      if (head && head.length > 0) upSock.write(head);
      upSock.pipe(socket);
      socket.pipe(upSock);
    });
    upSock.on("error", () => socket.destroy());
    socket.on("error", () => upSock.destroy());
  });

  return server;
}

async function runBrowserScenario(browser, baseUrl, token, opts) {
  const { name, visitPath, waitSwReload = false, echoMarker = "", expectCspFailure = false } = opts;
  const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  const page = await ctx.newPage();

  const consoleErrors = [];
  const pageErrors = [];
  const failedRequests = [];
  let docCsp = "";

  page.on("console", (msg) => {
    if (msg.type() === "error") consoleErrors.push(msg.text());
  });
  page.on("pageerror", (err) => pageErrors.push(String(err.stack || err)));
  page.on("requestfailed", (req) => {
    failedRequests.push({ url: req.url(), reason: req.failure()?.errorText || "failed" });
  });
  page.on("response", (res) => {
    if (res.url() === baseUrl + visitPath) {
      docCsp = res.headers()["content-security-policy"] || "";
    }
  });

  try {
    // 1. Authenticate browser context cleanly via POST /api/auth so the session cookie is active
    const authResp = await ctx.request.post(`${baseUrl}/api/auth`, {
      data: { token },
      headers: { "Content-Type": "application/json" },
    });
    assert.equal(
      authResp.status(),
      200,
      `[${name}] POST /api/auth failed with HTTP ${authResp.status()}`
    );

    // 2. Load authenticated target URL (root, deep-link, or SW-reloaded root)
    await page.goto(`${baseUrl}${visitPath}`, { waitUntil: "load", timeout: 15000 });
    await page.waitForFunction(
      () =>
        Boolean(
          document.getElementById("authGate")?.classList.contains("hidden") &&
            window.SimplexDock &&
            window.SimplexTerminal
        ),
      null,
      { timeout: 10000 }
    );

    if (waitSwReload) {
      await page.evaluate(async () => {
        if ("serviceWorker" in navigator) {
          await navigator.serviceWorker.ready;
        }
      });
      consoleErrors.length = 0;
      pageErrors.length = 0;
      failedRequests.length = 0;
      await page.reload({ waitUntil: "load", timeout: 15000 });
      await page.waitForFunction(
        () =>
          Boolean(
            document.getElementById("authGate")?.classList.contains("hidden") &&
              window.SimplexDock &&
              window.SimplexTerminal
          ),
        { timeout: 10000 }
      );
    }

    // 3. Open Ghostty Terminal in unified Right-Dock
    await page.evaluate(() => {
      window.SimplexDock.open("terminal");
    });

    if (expectCspFailure) {
      await page.waitForFunction(
        () => {
          const st = window.SimplexTerminal ? window.SimplexTerminal.getState() : null;
          return Boolean(st && st.wasmMountState === "failed");
        },
        { timeout: 10000 }
      );
      const failProbe = await page.evaluate(() => ({
        overlay: document.getElementById("termOverlayStatus")?.textContent || "",
        state: window.SimplexTerminal.getState(),
      }));
      assert.equal(
        cspAllowsWasm(docCsp),
        false,
        `[${name}] expected stripped CSP without 'wasm-unsafe-eval', got: ${docCsp}`
      );
      assert.match(
        failProbe.overlay,
        /blocked by CSP.*wasm-unsafe-eval/i,
        `[${name}] expected explicit CSP overlay, got: ${failProbe.overlay}`
      );
      assert.match(
        String(failProbe.state.wasmMountError || ""),
        /blocked by CSP.*wasm-unsafe-eval/i,
        `[${name}] expected wasmMountError in getState(), got: ${failProbe.state.wasmMountError}`
      );
      assert.ok(
        consoleErrors.some((e) => /Ghostty WASM blocked by CSP/i.test(e)),
        `[${name}] expected console.error diagnostic, got: ${JSON.stringify(consoleErrors)}`
      );
      return {
        name,
        passed: true,
        expectedCspFailureCaught: true,
        overlay: failProbe.overlay,
        consoleErrorCount: consoleErrors.length,
      };
    }

    assert.equal(
      cspAllowsWasm(docCsp),
      true,
      `[${name}] document CSP missing 'wasm-unsafe-eval': ${docCsp}`
    );

    await page.waitForFunction(
      () => {
        const st = window.SimplexTerminal ? window.SimplexTerminal.getState() : null;
        return Boolean(
          st &&
            st.wasmMountState === "mounted" &&
            st.ghosttyLoaded &&
            st.termOpen &&
            st.wsOpen &&
            st.termConnState === "live" &&
            st.activeSessionId
        );
      },
      null,
      { timeout: 15000 }
    );

    const canvasRect = await page.evaluate(() => {
      const c = document.querySelector("#termCanvasHost canvas");
      if (!c) return null;
      const r = c.getBoundingClientRect();
      return { width: r.width, height: r.height, attrW: c.width, attrH: c.height };
    });
    assert.ok(
      canvasRect && canvasRect.width > 50 && canvasRect.height > 50,
      `[${name}] Ghostty canvas failed to render with non-zero dimensions: ${JSON.stringify(canvasRect)}`
    );

    let echoed = false;
    if (echoMarker) {
      // Wait for initial fit/resize debounce to settle and shell prompt to appear
      // so SIGWINCH/reflow cannot overwrite the first command's output line.
      await page
        .waitForFunction(
          () => {
            const st = window.SimplexTerminal ? window.SimplexTerminal.getState() : null;
            return Boolean(
              st &&
                !st.hasPendingResizeTimer &&
                window.SimplexTerminal.readScreenText().trim().length > 0
            );
          },
          null,
          { timeout: 5000 }
        )
        .catch(() => {});
      await page.evaluate((marker) => {
        window.SimplexTerminal.sendInput(`printf '${marker}\\n'\r`);
      }, echoMarker);
      for (let i = 0; i < 30; i++) {
        await sleep(150);
        const screenText = await page.evaluate(() => window.SimplexTerminal.readScreenText());
        if (screenText && screenText.includes(echoMarker)) {
          echoed = true;
          break;
        }
      }
      if (!echoed) {
        const lastScreen = await page.evaluate(() => ({
          state: window.SimplexTerminal.getState(),
          text: window.SimplexTerminal.readScreenText().replace(/\n+$/, ""),
        }));
        assert.equal(
          echoed,
          true,
          `[${name}] PTY echo marker ${echoMarker} not rendered in Ghostty: ${JSON.stringify(lastScreen)}`
        );
      }
    }

    const finalState = await page.evaluate(() => ({
      overlay: document.getElementById("termOverlayStatus")?.textContent || "",
      overlayHidden: Boolean(
        document.getElementById("termOverlayStatus")?.classList.contains("hidden")
      ),
      state: window.SimplexTerminal.getState(),
    }));

    // Cleanly delete spawned PTY session before closing page
    if (finalState.state.activeSessionId) {
      await fetch(
        `${baseUrl}/api/terminal/sessions?session=${encodeURIComponent(finalState.state.activeSessionId)}`,
        {
          method: "DELETE",
          headers: { Authorization: `Bearer ${token}` },
        }
      ).catch(() => {});
    }

    assert.equal(
      finalState.overlayHidden,
      true,
      `[${name}] overlay remained visible: ${finalState.overlay}`
    );
    assert.equal(finalState.state.wasmMountError, null);
    assert.deepEqual(
      pageErrors,
      [],
      `[${name}] unexpected page errors: ${JSON.stringify(pageErrors)}`
    );
    assert.deepEqual(
      consoleErrors,
      [],
      `[${name}] unexpected console errors: ${JSON.stringify(consoleErrors)}`
    );
    assert.deepEqual(
      failedRequests,
      [],
      `[${name}] unexpected failed requests: ${JSON.stringify(failedRequests)}`
    );

    return {
      name,
      passed: true,
      wasmMountState: finalState.state.wasmMountState,
      termConnState: finalState.state.termConnState,
      canvas: canvasRect,
      echoed,
      consoleErrorCount: 0,
      pageErrorCount: 0,
    };
  } finally {
    await ctx.close();
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const chromium = loadPlaywrightChromium();
  const executablePath = resolveChromiumExecutable(opts.chromiumPath);
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "simplex-ghostty-e2e-"));

  let daemon = null;
  let proxyServer = null;
  let browser = null;

  try {
    daemon = await startEphemeralDaemon(opts.binary, tmpDir);
    const proxyMode = { mode: "strip_csp" };
    proxyServer = createCspTestProxy(daemon.port, proxyMode);
    await new Promise((resolve) => proxyServer.listen(0, "127.0.0.1", resolve));
    const proxyAddr = proxyServer.address();
    const proxyUrl = `http://127.0.0.1:${proxyAddr.port}`;

    browser = await chromium.launch({
      ...(executablePath ? { executablePath } : {}),
      headless: true,
      args: ["--no-sandbox", "--disable-setuid-sandbox"],
    });

    const results = [];

    // 1. Direct daemon: authenticated root reload + real PTY echo
    results.push(
      await runBrowserScenario(browser, daemon.baseUrl, daemon.token, {
        name: "direct_authed_root",
        visitPath: "/",
        echoMarker: "SX_GHOSTTY_E2E_ROOT_OK",
      })
    );

    // 2. Direct daemon: canonical deep-link route
    results.push(
      await runBrowserScenario(browser, daemon.baseUrl, daemon.token, {
        name: "direct_authed_deeplink",
        visitPath: "/threads/ghostty-e2e-check",
        echoMarker: "SX_GHOSTTY_E2E_DEEPLINK_OK",
      })
    );

    // 3. Direct daemon: Service Worker registered + reloaded
    results.push(
      await runBrowserScenario(browser, daemon.baseUrl, daemon.token, {
        name: "direct_sw_reload",
        visitPath: "/",
        waitSwReload: true,
        echoMarker: "SX_GHOSTTY_E2E_SW_OK",
      })
    );

    // 4. Negative regression: proxy stripping 'wasm-unsafe-eval' (exact :8422 bug)
    const parityAssets = [
      "index.html",
      "terminal/ghostty-vt.wasm",
      "terminal/ghostty-web.js",
      "terminal/terminal-panel.js",
    ];
    const brokenParity = await auditLiveProxyParity(proxyUrl, process.cwd(), parityAssets, {
      token: daemon.token,
    });
    assert.equal(
      brokenParity.passed,
      false,
      "auditLiveProxyParity MUST fail when proxy strips CSP"
    );
    assert.ok(
      brokenParity.mismatches.some(
        (m) => m.asset === "index.html" && m.reason === "csp_missing_wasm_unsafe_eval"
      ),
      `Expected csp_missing_wasm_unsafe_eval on index.html: ${JSON.stringify(brokenParity.mismatches)}`
    );
    assert.ok(
      brokenParity.mismatches.some(
        (m) => m.asset === "terminal/ghostty-vt.wasm" && m.reason === "csp_missing_wasm_unsafe_eval"
      ),
      `Expected csp_missing_wasm_unsafe_eval on ghostty-vt.wasm: ${JSON.stringify(brokenParity.mismatches)}`
    );
    results.push(
      await runBrowserScenario(browser, proxyUrl, daemon.token, {
        name: "proxy_csp_stripped_regression",
        visitPath: "/",
        expectCspFailure: true,
      })
    );

    // 5. Positive regression: fixed proxy preserving 'wasm-unsafe-eval'
    proxyMode.mode = "preserve_csp";
    const fixedParity = await auditLiveProxyParity(proxyUrl, process.cwd(), parityAssets, {
      token: daemon.token,
    });
    assert.equal(
      fixedParity.passed,
      true,
      `auditLiveProxyParity must pass with 'wasm-unsafe-eval' preserved: ${JSON.stringify(fixedParity.mismatches)}`
    );
    results.push(
      await runBrowserScenario(browser, proxyUrl, daemon.token, {
        name: "proxy_csp_preserved_root",
        visitPath: "/",
        echoMarker: "SX_GHOSTTY_E2E_PROXY_OK",
      })
    );

    const summary = { passed: true, scenarios: results };
    if (opts.json) {
      console.log(JSON.stringify(summary, null, 2));
    } else {
      console.log(
        `[e2e-ghostty-wasm] PASS (${results.length}/${results.length} Chromium scenarios)`
      );
      for (const s of results) {
        console.log(`  - ${s.name}: OK`);
      }
    }
  } finally {
    if (browser) await browser.close();
    if (proxyServer) await new Promise((resolve) => proxyServer.close(resolve));
    if (daemon) await daemon.stop();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(`[e2e-ghostty-wasm] FAILED: ${err && err.stack ? err.stack : String(err)}`);
  process.exit(1);
});
