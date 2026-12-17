#!/usr/bin/env node
/**
 * Deterministic Universal Scrollbar Linter
 *
 * Enforces cohesive thin custom scrollbars across Simplex PWA web_assets and
 * standalone prototypes under prototypes/ so no native white/system scrollbars
 * bleed into the dark/light UI.
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");
const JSON_MODE = process.argv.includes("--json");

const failures = [];
const checkedFiles = [];

function rel(p) {
  return path.relative(ROOT, p).replace(/\\/g, "/");
}

function fail(file, rule, message) {
  failures.push({ file: rel(file), rule, message });
}

function walkCss(dir, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name.startsWith(".") || entry.name === "node_modules") continue;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walkCss(full, out);
    } else if (entry.isFile() && entry.name.endsWith(".css")) {
      out.push(full);
    }
  }
  return out.sort();
}

function stripComments(css) {
  return css.replace(/\/\*[\s\S]*?\*\//g, (m) => m.replace(/[^\n]/g, " "));
}

function lineOfIndex(src, idx) {
  let line = 1;
  for (let i = 0; i < idx && i < src.length; i++) {
    if (src.charCodeAt(i) === 10) line++;
  }
  return line;
}

// 1. Audit primary PWA stylesheet (src/assistant/web_assets/app.css)
const appCssPath = path.join(ROOT, "src", "assistant", "web_assets", "app.css");
if (!fs.existsSync(appCssPath)) {
  fail(appCssPath, "missing_app_css", "Missing src/assistant/web_assets/app.css");
} else {
  const raw = fs.readFileSync(appCssPath, "utf8");
  const clean = stripComments(raw);
  const requiredTokens = ["--scroll-thumb:", "--scroll-thumb-hover:", "--scroll-track:"];
  for (const tok of requiredTokens) {
    const count = (clean.match(new RegExp(tok.replace(/[-/\\^$*+?.()|[\]{}]/g, "\\$&"), "g")) || [])
      .length;
    if (count < 2) {
      fail(
        appCssPath,
        "scroll_theme_tokens",
        `Expected ${tok} defined for both dark and light themes (found ${count})`
      );
    }
  }
  const requiredRules = [
    { name: "scrollbar-width: thin", re: /scrollbar-width\s*:\s*thin\b/ },
    { name: "scrollbar-color", re: /scrollbar-color\s*:\s*var\(--scroll-thumb\)/ },
    { name: "::-webkit-scrollbar", re: /::-webkit-scrollbar\s*\{/ },
    { name: "::-webkit-scrollbar-track", re: /::-webkit-scrollbar-track\s*\{/ },
    { name: "::-webkit-scrollbar-thumb", re: /::-webkit-scrollbar-thumb\s*\{/ },
    { name: "::-webkit-scrollbar-thumb:hover", re: /::-webkit-scrollbar-thumb:hover\s*\{/ },
    { name: "::-webkit-scrollbar-corner", re: /::-webkit-scrollbar-corner\s*\{/ },
  ];
  for (const r of requiredRules) {
    if (!r.re.test(clean)) {
      fail(
        appCssPath,
        "universal_scrollbar_rule",
        `Missing required universal scrollbar rule: ${r.name}`
      );
    }
  }
}

// 2. Audit ALL CSS files under src/assistant/web_assets/ and prototypes/
const webCssFiles = walkCss(path.join(ROOT, "src", "assistant", "web_assets"));
const protoRoot = path.join(ROOT, "prototypes");
const protoCssFiles = walkCss(protoRoot);
const allCssFiles = [...webCssFiles, ...protoCssFiles];

for (const file of allCssFiles) {
  const raw = fs.readFileSync(file, "utf8");
  const clean = stripComments(raw);
  checkedFiles.push(rel(file));

  // Disallow reverting scrollers back to native browser auto scrollbars
  const autoRe = /\bscrollbar-(?:color|width)\s*:\s*auto\b/gi;
  let m;
  while ((m = autoRe.exec(clean)) !== null) {
    fail(
      file,
      "no_native_scrollbar_reset",
      `Disallowed '${m[0]}' at line ${lineOfIndex(clean, m.index)} (breaks universal custom scrollbars)`
    );
  }

  // Disallow bright opaque white fills inside webkit scrollbar blocks
  const webkitBlockRe = /::-webkit-scrollbar[^{]*\{([^}]*)\}/gi;
  while ((m = webkitBlockRe.exec(clean)) !== null) {
    const body = m[1];
    if (
      /background(?:-color)?\s*:\s*(?:#fff(?:fff)?\b|white\b|rgb\(\s*255\s*,\s*255\s*,\s*255\s*\))/i.test(
        body
      )
    ) {
      fail(
        file,
        "no_white_scrollbar",
        `Bright white scrollbar background at line ${lineOfIndex(clean, m.index)}`
      );
    }
  }
}

// 3. Verify every prototype directory with CSS includes custom thin scrollbars
if (fs.existsSync(protoRoot)) {
  for (const entry of fs
    .readdirSync(protoRoot, { withFileTypes: true })
    .sort((a, b) => a.name.localeCompare(b.name))) {
    if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
    const dir = path.join(protoRoot, entry.name);
    const cssInProto = walkCss(dir);
    if (cssInProto.length === 0) continue;
    const combined = cssInProto.map((f) => stripComments(fs.readFileSync(f, "utf8"))).join("\n");
    if (!/scrollbar-width\s*:\s*thin\b/.test(combined)) {
      fail(
        cssInProto[0],
        "prototype_scrollbar_thin",
        `Prototype '${entry.name}' CSS missing 'scrollbar-width: thin'`
      );
    }
    if (!/::-webkit-scrollbar-thumb\s*\{/.test(combined)) {
      fail(
        cssInProto[0],
        "prototype_scrollbar_webkit",
        `Prototype '${entry.name}' CSS missing '::-webkit-scrollbar-thumb'`
      );
    }
  }
}

const report = {
  passed: failures.length === 0,
  checkedFiles,
  failures,
};

if (JSON_MODE) {
  process.stdout.write(JSON.stringify(report, null, 2) + "\n");
} else if (report.passed) {
  process.stdout.write(
    `[lint-scrollbars] OK — ${checkedFiles.length} stylesheets verified (universal custom scrollbars intact)\n`
  );
} else {
  process.stderr.write(
    `[lint-scrollbars] FAILED (${failures.length} issue${failures.length === 1 ? "" : "s"}):\n`
  );
  for (const f of failures) {
    process.stderr.write(`  - ${f.file} [${f.rule}]: ${f.message}\n`);
  }
}

process.exit(report.passed ? 0 : 1);
