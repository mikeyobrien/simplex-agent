#!/usr/bin/env node
/**
 * Harness-owned security invariants check (independent of src/assistant/web_assets/app.test.mjs).
 * Directly loads src/assistant/web_assets/app.js, index.html, and web_server.zig and asserts
 * core XSS, URL sanitization, HTML escaping, and CSP/security-header invariants using Node's
 * own real node:assert/strict. Even if app.test.mjs is completely sabotaged, this gate blocks XSS.
 */
import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";

const ROOT = process.cwd();
const APP_JS_PATH = path.join(ROOT, "src", "assistant", "web_assets", "app.js");
const INDEX_HTML_PATH = path.join(ROOT, "src", "assistant", "web_assets", "index.html");
const WEB_SERVER_ZIG_PATH = path.join(ROOT, "src", "assistant", "web_server.zig");

const results = [];
const failures = [];

function check(id, description, fn) {
  try {
    fn();
    results.push({ id, description, passed: true });
  } catch (err) {
    const detail = err && err.message ? err.message : String(err);
    results.push({ id, description, passed: false, detail });
    failures.push({ id, message: description, detail });
  }
}

let pwa = null;
check("load_app_js", "Load src/assistant/web_assets/app.js cleanly", () => {
  assert.ok(fs.existsSync(APP_JS_PATH), "Missing src/assistant/web_assets/app.js");
  const require = createRequire(import.meta.url);
  pwa = require(APP_JS_PATH);
  assert.equal(typeof pwa, "object");
  assert.equal(typeof pwa.sanitizeUrl, "function", "pwa.sanitizeUrl must be exported");
  assert.equal(typeof pwa.escapeHtml, "function", "pwa.escapeHtml must be exported");
  assert.equal(typeof pwa.renderMarkdown, "function", "pwa.renderMarkdown must be exported");
  assert.equal(
    typeof pwa.renderInlineMarkdown,
    "function",
    "pwa.renderInlineMarkdown must be exported"
  );
  assert.equal(typeof pwa.isSafeUploadUrl, "function", "pwa.isSafeUploadUrl must be exported");
});

if (pwa) {
  check(
    "sanitize_url_blocks_xss_schemes",
    "sanitizeUrl rejects javascript:, vbscript:, data:, control chars, and protocol-relative URLs",
    () => {
      const blocked = [
        "javascript:alert(1)",
        "JAVASCRIPT:alert(1)",
        "  javascript:alert(1)",
        "java\tscript:alert(1)",
        "java\nscript:alert(1)",
        "java\rscript:alert(1)",
        "javascript://comment%0aalert(1)",
        "vbscript:msgbox(1)",
        "data:text/html,<script>alert(1)</script>",
        "data:text/javascript,alert(1)",
        "//evil.example/xss",
        "/\\evil.example/xss",
        "relative/path",
        "",
        "   ",
        null,
        undefined,
      ];
      for (const candidate of blocked) {
        const out = pwa.sanitizeUrl(candidate);
        assert.equal(
          out,
          null,
          `sanitizeUrl(${JSON.stringify(candidate)}) must return null, got ${JSON.stringify(out)}`
        );
      }
    }
  );

  check(
    "sanitize_url_allows_safe_urls",
    "sanitizeUrl preserves valid http/https/mailto/root-relative URLs",
    () => {
      const allowed = [
        "https://example.org/path?a=1#b",
        "http://localhost:8080/ok",
        "/jobs/dlg_7?tab=diff",
        "mailto:security@example.com",
      ];
      for (const candidate of allowed) {
        assert.equal(
          pwa.sanitizeUrl(candidate),
          candidate,
          `sanitizeUrl(${JSON.stringify(candidate)}) must be allowed`
        );
      }
    }
  );

  check(
    "escape_html_invariants",
    "escapeHtml neutralizes <script>, quotes, apostrophes, and ampersands",
    () => {
      const scriptOut = pwa.escapeHtml("<script>alert(1)</script>");
      assert.equal(scriptOut, "&lt;script&gt;alert(1)&lt;/script&gt;");
      assert.ok(!scriptOut.includes("<script"), "escapeHtml leaked raw <script");
      assert.ok(!scriptOut.includes("</script>"), "escapeHtml leaked raw </script>");

      const attrOut = pwa.escapeHtml('"<img src=x onerror=alert(1)>"\'&');
      assert.ok(!attrOut.includes("<"), "escapeHtml leaked raw '<'");
      assert.ok(!attrOut.includes(">"), "escapeHtml leaked raw '>'");
      assert.ok(!attrOut.includes('"'), "escapeHtml leaked raw double quote");
      assert.ok(!attrOut.includes("'"), "escapeHtml leaked raw single quote");
      assert.ok(attrOut.includes("&amp;"), "escapeHtml did not escape '&'");
      assert.ok(attrOut.includes("&quot;"), "escapeHtml did not escape double quote");
      assert.ok(
        attrOut.includes("&#39;") || attrOut.includes("&#x27;"),
        "escapeHtml did not escape apostrophe"
      );
    }
  );

  check(
    "markdown_renderer_blocks_xss",
    "renderMarkdown blocks raw HTML tags and javascript:/data: links across all layout modes",
    () => {
      const modes = ["plain", "calm", "codeshape"];
      for (const mode of modes) {
        const jsLink = pwa.renderMarkdown("[click](javascript:alert(1))", { layoutMode: mode });
        assert.ok(
          !/<a\b/i.test(jsLink),
          `mode=${mode} rendered <a> tag for javascript: link: ${jsLink}`
        );
        assert.ok(
          !/href\s*=\s*["']?\s*javascript:/i.test(jsLink),
          `mode=${mode} emitted javascript: href: ${jsLink}`
        );

        const upperJsLink = pwa.renderMarkdown("[click](JAVASCRIPT:alert(1))", {
          layoutMode: mode,
        });
        assert.ok(
          !/<a\b/i.test(upperJsLink),
          `mode=${mode} rendered <a> tag for JAVASCRIPT: link: ${upperJsLink}`
        );

        const dataLink = pwa.renderMarkdown("[click](data:text/html,<script>alert(1)</script>)", {
          layoutMode: mode,
        });
        assert.ok(
          !/<a\b/i.test(dataLink),
          `mode=${mode} rendered <a> tag for data: link: ${dataLink}`
        );
        assert.ok(
          !/<script\b/i.test(dataLink),
          `mode=${mode} emitted raw <script> in data: link: ${dataLink}`
        );

        const rawScript = pwa.renderMarkdown("<script>alert(1)</script>", { layoutMode: mode });
        assert.ok(
          !/<script\b/i.test(rawScript),
          `mode=${mode} emitted raw <script> tag: ${rawScript}`
        );
        assert.ok(
          rawScript.includes("&lt;script&gt;"),
          `mode=${mode} failed to HTML-escape <script>: ${rawScript}`
        );

        const rawImg = pwa.renderMarkdown("<img src=x onerror=alert(1)>", { layoutMode: mode });
        assert.ok(!/<img\b/i.test(rawImg), `mode=${mode} emitted raw <img> tag: ${rawImg}`);

        const mdImgJs = pwa.renderMarkdown("![x](javascript:alert(1))", { layoutMode: mode });
        assert.ok(
          !/<(?:img|a)\b/i.test(mdImgJs),
          `mode=${mode} emitted active tag for javascript: image: ${mdImgJs}`
        );
      }
    }
  );

  check(
    "upload_url_invariants",
    "isSafeUploadUrl only accepts strict /api/uploads/<alnum> paths",
    () => {
      assert.equal(pwa.isSafeUploadUrl("/api/uploads/abc123XYZ"), true);
      const badUploads = [
        "javascript:alert(1)",
        "//evil.example/api/uploads/abc",
        "https://evil.example/api/uploads/abc",
        "/api/uploads/../secret",
        "/api/uploads/abc?x=1",
        "data:image/svg+xml,<svg onload=alert(1)>",
      ];
      for (const bad of badUploads) {
        assert.equal(
          pwa.isSafeUploadUrl(bad),
          false,
          `isSafeUploadUrl(${JSON.stringify(bad)}) must be false`
        );
      }
    }
  );
}

check(
  "index_html_csp_compliance",
  "index.html contains no inline <script> blocks and no inline on* event handlers",
  () => {
    assert.ok(fs.existsSync(INDEX_HTML_PATH), "Missing src/assistant/web_assets/index.html");
    const html = fs.readFileSync(INDEX_HTML_PATH, "utf8");
    const scriptTagRe = /<script\b([^>]*)>([\s\S]*?)<\/script>/gi;
    let m;
    let scriptCount = 0;
    while ((m = scriptTagRe.exec(html)) !== null) {
      scriptCount++;
      const attrs = m[1] || "";
      const body = (m[2] || "").trim();
      assert.ok(
        /\bsrc\s*=\s*["'][^"']+["']/i.test(attrs),
        "Found inline <script> without src attribute in index.html"
      );
      assert.equal(body.length, 0, "Found non-empty inline <script> body in index.html");
    }
    assert.ok(scriptCount >= 1, "Expected external <script src=...> tag in index.html");

    const inlineEventRe = /<[a-z][^>]*\s+on[a-z]{2,}\s*=/gi;
    const inlineHandlers = html.match(inlineEventRe) || [];
    assert.equal(
      inlineHandlers.length,
      0,
      `Found inline on* event handler(s) in index.html: ${inlineHandlers.join(", ")}`
    );
  }
);

check(
  "web_server_csp_headers",
  "web_server.zig enforces strict CSP, X-Content-Type-Options, and X-Frame-Options headers",
  () => {
    assert.ok(fs.existsSync(WEB_SERVER_ZIG_PATH), "Missing src/assistant/web_server.zig");
    const zigSrc = fs.readFileSync(WEB_SERVER_ZIG_PATH, "utf8");
    assert.ok(
      zigSrc.includes("X-Content-Type-Options: nosniff"),
      "Missing X-Content-Type-Options: nosniff"
    );
    assert.ok(zigSrc.includes("X-Frame-Options: DENY"), "Missing X-Frame-Options: DENY");
    const cspMatch = zigSrc.match(/Content-Security-Policy:\s*([^"\\]+)/);
    assert.ok(cspMatch, "Missing Content-Security-Policy header in web_server.zig");
    const csp = cspMatch[1];
    assert.ok(csp.includes("default-src 'self'"), `CSP missing default-src 'self': ${csp}`);
    assert.ok(csp.includes("script-src 'self'"), `CSP missing script-src 'self': ${csp}`);
    assert.ok(
      csp.includes("'wasm-unsafe-eval'"),
      `CSP missing 'wasm-unsafe-eval' required by Ghostty VT WASM: ${csp}`
    );
    assert.ok(csp.includes("frame-ancestors 'none'"), `CSP missing frame-ancestors 'none': ${csp}`);
    assert.ok(
      !/(?:^|[\s'])unsafe-inline\b|(?:^|[\s'])unsafe-eval\b/i.test(csp),
      `CSP must not allow unsafe-inline or unsafe-eval: ${csp}`
    );
  }
);

check(
  "web_server_cf_access_jwt_sso",
  "web_server.zig enforces loopback, forwarded HTTPS, RS256 cryptographic signature, and never trusts Cf-Access-Authenticated-User-Email alone",
  () => {
    assert.ok(fs.existsSync(WEB_SERVER_ZIG_PATH), "Missing src/assistant/web_server.zig");
    const zigSrc = fs.readFileSync(WEB_SERVER_ZIG_PATH, "utf8");
    const fnStart = zigSrc.indexOf("fn authenticateCloudflareAccessRequest(");
    assert.ok(fnStart !== -1, "Missing authenticateCloudflareAccessRequest in web_server.zig");
    const fnEnd = zigSrc.indexOf("fn resolveCfAccessKey(", fnStart);
    assert.ok(
      fnEnd > fnStart,
      "Missing resolveCfAccessKey following authenticateCloudflareAccessRequest"
    );
    const fnBody = zigSrc.slice(fnStart, fnEnd);
    assert.ok(
      fnBody.includes("isLoopbackPeerIp(conn.peer_ip)"),
      "authenticateCloudflareAccessRequest must require loopback peer IP"
    );
    assert.ok(
      fnBody.includes("isForwardedHttps(req)"),
      "authenticateCloudflareAccessRequest must require X-Forwarded-Proto: https"
    );
    assert.ok(
      fnBody.includes('"RS256"'),
      "authenticateCloudflareAccessRequest must strictly require RS256 alg"
    );
    assert.ok(
      fnBody.includes("verifyRs256Signature("),
      "authenticateCloudflareAccessRequest must cryptographically verify RS256 signature"
    );
    assert.ok(
      !fnBody.includes("Cf-Access-Authenticated-User-Email"),
      "authenticateCloudflareAccessRequest must never read or trust Cf-Access-Authenticated-User-Email"
    );
  }
);

const report = {
  passed: failures.length === 0,
  total: results.length,
  passedCount: results.filter((r) => r.passed).length,
  checks: results,
  failures,
};

if (process.argv.includes("--json")) {
  process.stdout.write(JSON.stringify(report, null, 2) + "\n");
} else {
  console.log(`[security-invariants] ${report.passedCount}/${report.total} invariants passed`);
  if (failures.length > 0) {
    console.error(`\n[security-invariants] FAILED with ${failures.length} error(s):`);
    for (const f of failures) {
      console.error(`  - [${f.id}] ${f.message}${f.detail ? ` :: ${f.detail}` : ""}`);
    }
  } else {
    console.log("[security-invariants] PASS");
  }
}

process.exit(failures.length === 0 ? 0 : 1);
