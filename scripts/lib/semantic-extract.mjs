/**
 * Shared semantic extraction & retention diffing primitives for:
 *  - scripts/lib/static-audit.mjs
 *  - scripts/merge-train.mjs
 *
 * Works identically on live filesystem directories and pinned git tree refs
 * (via git ls-tree / git show) without mutating any branch or worktree.
 */

import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

/**
 * Explicit, audited server-only / HTTP-fallback / CLI / E2E routes in web_server.zig.
 * Every Zig /api/* route MUST either have a live frontend caller in src/assistant/web_assets/
 * OR be explicitly justified here. Frontend-facing routes like GET /api/skills MUST NEVER
 * appear in this allowlist.
 */
export const SERVER_ONLY_API_ALLOWLIST = new Map([
  ["GET /api/status", "CLI/daemon health probe & E2E security/concurrency check"],
  ["GET /api/snapshot", "HTTP snapshot fallback & E2E concurrency probe (PWA uses WS snapshot)"],
  [
    "GET /api/workspace/context",
    "Server-side workspace context search API for CLI/external ADE clients (PWA @Context removed)",
  ],
  ["GET /api/workspace/file", "Server-side workspace file read API for CLI/external ADE clients"],
  [
    "GET /api/workspace/diff",
    "Server-side workspace diff API for CLI/external ADE clients (PWA uses Right-Dock /api/dock/diff)",
  ],
  [
    "GET /api/workspace/checkpoints",
    "Server-side workspace checkpoints list API for CLI/external ADE clients (PWA duplicate drawer removed)",
  ],
  [
    "POST /api/workspace/diff/hunk",
    "Server-side workspace diff hunk apply/revert API for CLI/external ADE clients",
  ],
  [
    "POST /api/workspace/checkpoints",
    "Server-side workspace checkpoint capture API for CLI/external ADE clients",
  ],
  [
    "POST /api/workspace/checkpoints/restore",
    "Server-side workspace checkpoint restore API for CLI/external ADE clients",
  ],
  ["POST /api/config/model", "Backwards-compatible alias for POST /api/model"],
  ["POST /api/submit", "HTTP turn-submit fallback & E2E unauth probe (PWA uses WS op: submit)"],
  ["POST /api/cancel", "HTTP turn-cancel fallback (PWA uses WS op: cancel_turn)"],
  ["POST /api/terminal/sessions/resize", "HTTP PTY resize fallback (PWA uses WS terminal frame)"],
  ["GET /api/side-chats", "REST API for ephemeral side-chats (PWA drives side-chats over WS)"],
  ["GET /api/side-chats/*", "REST API for ephemeral side-chat detail (PWA drives over WS)"],
  ["POST /api/side-chats", "REST API for ephemeral side-chat creation (PWA drives over WS)"],
  ["POST /api/side-chats/*", "REST API for ephemeral side-chat messaging (PWA drives over WS)"],
  ["DELETE /api/side-chats/*", "REST API for ephemeral side-chat deletion (PWA drives over WS)"],
]);

/**
 * Pre-existing unreferenced HTML IDs in src/assistant/web_assets/index.html prior to
 * Track 6 hardening. Enforced via a MONOTONIC RATCHET:
 *  - Only tolerated when ALREADY dead at the pinned baseline ref AND --strict-dom-ids is off.
 *  - Adding ANY new dead ID (or re-introducing one after baseline removes it) FAILS HARD.
 */
export const LEGACY_DEAD_DOM_IDS = new Set([
  "composerDropHint",
  "composerElementChips",
  "activityDrawerGrabber",
  "artifactDrawer",
  "clusterSheet",
  "sideChatEphemeralChip",
  "sideChatComposer",
  "termChromeBar",
  "termStageWrap",
  "termTouchWrap",
  "termTouchHint",
  "reviewAttachedStatus",
  "artifactModeToggle",
]);

/**
 * Legacy [Context] prompt-prefix allowlist — tightened to ZERO debt forever
 * after removing src/assistant/web_assets/ade/context.js (matching [Mode: and
 * store.turn.busy submit interception).
 */
export const LEGACY_CONTEXT_PREFIX_FILES = new Set([]);

export function walkFiles(dir, predicate, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      if (
        entry.name === ".git" ||
        entry.name === "zig-out" ||
        entry.name === ".zig-cache" ||
        entry.name === "node_modules"
      ) {
        continue;
      }
      walkFiles(full, predicate, out);
    } else if (entry.isFile() && predicate(full)) {
      out.push(full);
    }
  }
  return out;
}

export function lineNumberAt(src, offset) {
  let line = 1;
  for (let i = 0; i < offset && i < src.length; i++) {
    if (src[i] === "\n") line++;
  }
  return line;
}

/**
 * Unescapes common JS/Zig string literal escape sequences so test names match TAP output.
 */
function unescapeStringLiteral(raw) {
  return raw
    .replace(/\\n/g, "\n")
    .replace(/\\r/g, "\r")
    .replace(/\\t/g, "\t")
    .replace(/\\(['"`\\])/g, "$1");
}

/**
 * Unescapes TAP escaped characters (Node's TAP reporter escapes '#' as '\#').
 */
export function unescapeTapName(raw) {
  return raw.replace(/\\#/g, "#").replace(/\\\\/g, "\\").trim();
}

/**
 * Extracts all top-level/declared JS test("name", ...) calls from a test file.
 * Handles single, double, and backtick quotes as well as multiline declarations
 * and skips comments so commented-out test(...) calls are never counted.
 */
export function extractJsTestNames(src, fileRel) {
  const results = [];
  const len = src.length;
  const regexPrevTokens = new Set([
    "=",
    "(",
    ",",
    ":",
    ";",
    "!",
    "&",
    "|",
    "?",
    "{",
    "}",
    "[",
    "+",
    "-",
    "*",
    "%",
    "~",
    "^",
    "<",
    ">",
  ]);
  const regexPrevWords = new Set([
    "return",
    "case",
    "throw",
    "in",
    "of",
    "typeof",
    "void",
    "delete",
    "new",
    "else",
    "do",
    "yield",
    "await",
  ]);
  let lastSigChar = "";
  let lastWord = "";
  let i = 0;

  while (i < len) {
    const ch = src[i];
    const next = src[i + 1];

    // Line comment
    if (ch === "/" && next === "/") {
      i += 2;
      while (i < len && src[i] !== "\n") i++;
      continue;
    }
    // Block comment
    if (ch === "/" && next === "*") {
      i += 2;
      while (i < len && !(src[i] === "*" && src[i + 1] === "/")) i++;
      i += 2;
      continue;
    }
    // Single or double quoted string
    if (ch === '"' || ch === "'") {
      const q = ch;
      i++;
      while (i < len) {
        if (src[i] === "\\") {
          i += 2;
          continue;
        }
        if (src[i] === q) {
          i++;
          break;
        }
        i++;
      }
      lastSigChar = q;
      lastWord = "";
      continue;
    }
    // Template literal
    if (ch === "`") {
      i++;
      let interpDepth = 0;
      while (i < len) {
        if (interpDepth === 0) {
          if (src[i] === "\\") {
            i += 2;
            continue;
          }
          if (src[i] === "$" && src[i + 1] === "{") {
            interpDepth = 1;
            i += 2;
            continue;
          }
          if (src[i] === "`") {
            i++;
            break;
          }
          i++;
        } else {
          if (src[i] === "{") interpDepth++;
          else if (src[i] === "}") interpDepth--;
          i++;
        }
      }
      lastSigChar = "`";
      lastWord = "";
      continue;
    }
    // Regex literal
    if (
      ch === "/" &&
      (lastSigChar === "" || regexPrevTokens.has(lastSigChar) || regexPrevWords.has(lastWord))
    ) {
      i++;
      let inClass = false;
      while (i < len && src[i] !== "\n") {
        if (src[i] === "\\") {
          i += 2;
          continue;
        }
        if (src[i] === "[") inClass = true;
        else if (src[i] === "]") inClass = false;
        else if (src[i] === "/" && !inClass) {
          i++;
          while (i < len && /[a-z]/i.test(src[i])) i++;
          break;
        }
        i++;
      }
      lastSigChar = "/";
      lastWord = "";
      continue;
    }

    // Match identifier 'test' not preceded by '.', identifier char, or '$'
    if (
      ch === "t" &&
      src.slice(i, i + 4) === "test" &&
      (i === 0 || !/[A-Za-z0-9_$.]/.test(src[i - 1])) &&
      !/[A-Za-z0-9_$]/.test(src[i + 4] || "")
    ) {
      let j = i + 4;
      while (j < len && /\s/.test(src[j])) j++;
      if (src[j] === "(") {
        j++;
        while (j < len && /\s/.test(src[j])) j++;
        const q = src[j];
        if (q === '"' || q === "'" || q === "`") {
          const strStart = j + 1;
          let k = strStart;
          while (k < len) {
            if (src[k] === "\\") {
              k += 2;
              continue;
            }
            if (src[k] === q) break;
            k++;
          }
          if (k < len && src[k] === q) {
            const rawName = src.slice(strStart, k);
            const name = unescapeStringLiteral(rawName);
            results.push({
              file: fileRel,
              name,
              key: `${fileRel}::${name}`,
              line: lineNumberAt(src, i),
            });
            i = k + 1;
            lastSigChar = q;
            lastWord = "";
            continue;
          }
        }
      }
    }

    if (/[A-Za-z0-9_$]/.test(ch)) {
      if (/[A-Za-z0-9_$]/.test(lastSigChar)) lastWord += ch;
      else lastWord = ch;
      lastSigChar = ch;
    } else if (!/\s/.test(ch)) {
      lastSigChar = ch;
      lastWord = "";
    }
    i++;
  }
  return results;
}

/**
 * Extracts all Zig top-level test "name" declarations from a .zig file.
 */
export function extractZigTestNames(src, fileRel) {
  const results = [];
  const re = /^test\s+"((?:\\.|[^"\\])*)"/gm;
  let m;
  let line = 1;
  let cursor = 0;
  while ((m = re.exec(src)) !== null) {
    for (let k = cursor; k < m.index; k++) {
      if (src.charCodeAt(k) === 10) line++;
    }
    cursor = m.index;
    const name = unescapeStringLiteral(m[1]);
    results.push({
      file: fileRel,
      name,
      key: `${fileRel}::${name}`,
      line,
    });
  }
  return results;
}

/**
 * Matches a test descriptor against an --allow-removed-test specification.
 * Supports exact "file::name", exact "name", or "re:<regex>" patterns.
 */
export function matchesAllowSpec(itemKey, itemName, allowSpecs) {
  for (const spec of allowSpecs || []) {
    if (!spec) continue;
    if (spec.startsWith("re:")) {
      const re = new RegExp(spec.slice(3));
      if (re.test(itemKey) || re.test(itemName)) return spec;
    } else if (spec === itemKey || spec === itemName) {
      return spec;
    }
  }
  return null;
}

/**
 * Computes exact test-name retention diff between baseline and current test lists.
 */
export function diffTestRetention(baselineTests, currentTests, allowRemovedSpecs = []) {
  const baseMap = new Map();
  for (const t of baselineTests || []) baseMap.set(t.key, t);

  const curMap = new Map();
  const duplicateKeys = [];
  for (const t of currentTests || []) {
    if (curMap.has(t.key)) {
      duplicateKeys.push({ key: t.key, file: t.file, line: t.line });
    }
    curMap.set(t.key, t);
  }

  const missing = [];
  const allowedRemoved = [];
  let retainedCount = 0;

  for (const [key, item] of baseMap.entries()) {
    if (curMap.has(key)) {
      retainedCount++;
    } else {
      const matchedSpec = matchesAllowSpec(key, item.name, allowRemovedSpecs);
      if (matchedSpec) {
        allowedRemoved.push({ ...item, allowSpec: matchedSpec });
      } else {
        missing.push(item);
      }
    }
  }

  const added = [];
  for (const [key, item] of curMap.entries()) {
    if (!baseMap.has(key)) added.push(item);
  }

  return {
    baselineCount: baseMap.size,
    currentCount: curMap.size,
    retainedCount,
    missing,
    allowedRemoved,
    added,
    duplicateKeys,
    passed: missing.length === 0 && duplicateKeys.length === 0,
  };
}

/**
 * Auto-extracts every HTTP /api/* route handler dispatched in src/assistant/web_server.zig.
 * Tracks active req.method guards (GET/POST/PUT/PATCH/DELETE) and captures both exact
 * std.mem.eql and prefix std.mem.startsWith (+ optional endsWith suffix) route clauses.
 */
export function extractZigApiRoutes(zigSrc) {
  if (!zigSrc) return [];
  const lines = zigSrc.split(/\r?\n/);
  const routes = [];
  const seen = new Set();

  // Only inspect production route dispatch code (stop before Zig test blocks)
  let currentMethod = null;
  const dispatchPrefixGuards = new Set(["/api/", "/api/dock/", "/api/terminal/"]);

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^test\s+"/.test(line)) break;

    const methodMatch = line.match(
      /std\.mem\.eql\(u8,\s*(?:req|hdr_req)\.method,\s*"(GET|POST|PUT|PATCH|DELETE)"\)/
    );
    if (methodMatch) {
      currentMethod = methodMatch[1];
    }

    // Match req.path comparisons (skip non-route helper guards like isSpaRoute)
    const pathMatches = [
      ...line.matchAll(/std\.mem\.(eql|startsWith)\(u8,\s*req\.path,\s*"(\/api\/[^"]*)"\)/g),
    ];
    if (pathMatches.length === 0) continue;

    // Optional compound suffix like: and std.mem.endsWith(u8, req.path, "/cancel")
    const endMatch = line.match(/std\.mem\.endsWith\(u8,\s*req\.path,\s*"([^"]+)"\)/);
    const suffix = endMatch ? endMatch[1] : null;

    for (const pm of pathMatches) {
      const matchKind = pm[1];
      const rawPath = pm[2];
      if (dispatchPrefixGuards.has(rawPath)) continue;

      const method = currentMethod || "ANY";
      let canonicalPath = rawPath;
      if (matchKind === "startsWith") {
        canonicalPath = suffix ? `${rawPath}*${suffix}` : `${rawPath}*`;
      }
      const key = `${method} ${canonicalPath}`;
      if (seen.has(key)) continue;
      seen.add(key);

      routes.push({
        method,
        path: rawPath,
        matchKind,
        suffix,
        canonicalPath,
        key,
        line: i + 1,
      });
    }
  }

  return routes.sort((a, b) => a.key.localeCompare(b.key));
}

/**
 * Strips JS comments while preserving string/template/regex literals so API callers
 * and prompt-hack checks inspect actual code literals, not comments.
 */
function stripJsCommentsPreserveLines(src) {
  if (!src) return "";
  const chunks = [];
  const len = src.length;
  let i = 0;
  let copyStart = 0;

  while (i < len) {
    const ch = src.charCodeAt(i);
    if (ch === 47) {
      const next = src.charCodeAt(i + 1);
      if (next === 47) {
        if (i > copyStart) chunks.push(src.slice(copyStart, i));
        let j = i + 2;
        while (j < len && src.charCodeAt(j) !== 10) j++;
        chunks.push(" ".repeat(j - i));
        i = j;
        copyStart = i;
        continue;
      }
      if (next === 42) {
        if (i > copyStart) chunks.push(src.slice(copyStart, i));
        let j = i + 2;
        let newlines = 0;
        while (j < len) {
          if (src.charCodeAt(j) === 42 && src.charCodeAt(j + 1) === 47) {
            j += 2;
            break;
          }
          if (src.charCodeAt(j) === 10) newlines++;
          j++;
        }
        chunks.push(newlines > 0 ? "\n".repeat(newlines) : " ");
        i = j;
        copyStart = i;
        continue;
      }
    } else if (ch === 34 || ch === 39 || ch === 96) {
      i++;
      while (i < len) {
        const c = src.charCodeAt(i);
        if (c === 92) {
          i += 2;
          continue;
        }
        if (c === ch) {
          i++;
          break;
        }
        i++;
      }
      continue;
    }
    i++;
  }
  if (copyStart < len) chunks.push(src.slice(copyStart));
  return chunks.join("");
}

/**
 * Extracts all frontend /api/* references from non-test JS/MJS files in web_assets.
 */
export function extractFrontendApiCalls(frontendJsMap) {
  const callsByPath = new Map();
  const re = /\/api\/[A-Za-z0-9_/-]+/g;

  for (const [fileRel, src] of Object.entries(frontendJsMap || {})) {
    // Ignore sw.js/router.js generic "/api/" guard-only files if they don't call concrete endpoints
    const clean = stripJsCommentsPreserveLines(src);
    let m;
    while ((m = re.exec(clean)) !== null) {
      const raw = m[0];
      if (raw === "/api/") continue;
      // Also capture dynamic trailing suffix like "/api/delegations/" + id + "/cancel"
      const tailSlice = clean.slice(m.index, Math.min(clean.length, m.index + 140));
      let normalized = raw;
      const dynSuffix = tailSlice.match(
        /^(\/api\/[A-Za-z0-9_-]+\/)["'`]\s*\+[^+]+\+\s*["'`](\/[A-Za-z0-9_-]+)["'`]/
      );
      if (dynSuffix) {
        normalized = `${dynSuffix[1]}*${dynSuffix[2]}`;
      } else if (raw.endsWith("/") || tailSlice.slice(raw.length).match(/^["'\x60]\s*\+/)) {
        normalized = raw.endsWith("/") ? `${raw}*` : raw;
      }

      if (!callsByPath.has(normalized)) callsByPath.set(normalized, new Set());
      callsByPath.get(normalized).add(fileRel);
      if (normalized !== raw) {
        if (!callsByPath.has(raw)) callsByPath.set(raw, new Set());
        callsByPath.get(raw).add(fileRel);
      }
    }
  }

  const out = [];
  for (const [apiPath, files] of [...callsByPath.entries()].sort((a, b) =>
    a[0].localeCompare(b[0])
  )) {
    out.push({ path: apiPath, files: [...files].sort() });
  }
  return out;
}

function routeHasFrontendCaller(route, frontendCalls, combinedFrontendSrc) {
  // Exact match on canonicalPath or base path
  for (const call of frontendCalls) {
    if (call.path === route.canonicalPath) return call.files;
    if (route.matchKind === "eql" && call.path === route.path) return call.files;
    if (route.matchKind === "startsWith" && !route.suffix) {
      if (call.path === `${route.path}*` || call.path.startsWith(route.path)) {
        return call.files;
      }
    }
    if (route.matchKind === "startsWith" && route.suffix) {
      if (call.path === route.canonicalPath) return call.files;
    }
  }
  // Regex-validated dynamic URLs (e.g. /^\/api\/uploads\/[A-Za-z0-9]+$/)
  if (route.matchKind === "startsWith" && !route.suffix) {
    const escaped = route.path.replace(/\//g, "\\/");
    if (combinedFrontendSrc.includes(escaped) || combinedFrontendSrc.includes(route.path)) {
      return ["dynamic-pattern"];
    }
  }
  if (route.matchKind === "startsWith" && route.suffix) {
    if (combinedFrontendSrc.includes(route.path) && combinedFrontendSrc.includes(route.suffix)) {
      return ["dynamic-compound"];
    }
  }
  return null;
}

/**
 * Verifies every Zig /api/* route in web_server.zig has either a live frontend caller
 * or an explicit entry in SERVER_ONLY_API_ALLOWLIST.
 */
export function auditApiWiring(zigRoutes, frontendJsMap, allowlist = SERVER_ONLY_API_ALLOWLIST) {
  const frontendCalls = extractFrontendApiCalls(frontendJsMap);
  const combinedFrontendSrc = Object.values(frontendJsMap || {})
    .map(stripJsCommentsPreserveLines)
    .join("\n");

  const wired = [];
  const serverOnly = [];
  const orphaned = [];

  for (const route of zigRoutes) {
    const callers = routeHasFrontendCaller(route, frontendCalls, combinedFrontendSrc);
    if (callers && callers.length > 0) {
      wired.push({ ...route, callers });
    } else if (allowlist && allowlist.has(route.key)) {
      serverOnly.push({ ...route, reason: allowlist.get(route.key) });
    } else {
      orphaned.push(route);
    }
  }

  return {
    totalZigRoutes: zigRoutes.length,
    wiredCount: wired.length,
    serverOnlyCount: serverOnly.length,
    orphanedCount: orphaned.length,
    wired,
    serverOnly,
    orphaned,
    frontendCalls,
    passed: orphaned.length === 0,
  };
}

/**
 * Extracts all id="..." / id='...' declarations in index.html (ignoring HTML comments).
 */
export function extractHtmlIds(html) {
  if (!html) return [];
  // Mask HTML comments while preserving newlines so line numbers remain exact
  const masked = html.replace(/<!--[\s\S]*?-->/g, (m) => m.replace(/[^\n]/g, " "));
  const ids = [];
  const seen = new Set();
  const re = /\bid\s*=\s*(["'])([A-Za-z_][A-Za-z0-9_:-]*)\1/g;
  let m;
  while ((m = re.exec(masked)) !== null) {
    const id = m[2];
    const line = lineNumberAt(html, m.index);
    if (!seen.has(id)) {
      seen.add(id);
      ids.push({ id, line });
    }
  }
  return ids;
}

/**
 * Checks every id="..." in index.html against non-test frontend JS, CSS, and HTML
 * relational attributes (for/aria-labelledby/aria-describedby/aria-controls/aria-owns/list/href).
 *
 * Uses a monotonic legacy ratchet: pre-existing LEGACY_DEAD_DOM_IDS are tolerated ONLY if
 * they were ALREADY dead in baselineDeadDomIds AND strictDomIds is false.
 */
export function auditDomWiring(indexHtml, frontendJsMap, frontendCssMap, opts = {}) {
  const {
    strictDomIds = false,
    baselineDeadDomIds = null,
    legacyAllowSet = LEGACY_DEAD_DOM_IDS,
  } = opts;

  const htmlIds = extractHtmlIds(indexHtml);
  const allJs = Object.values(frontendJsMap || {})
    .map(stripJsCommentsPreserveLines)
    .join("\n");
  const allCss = Object.values(frontendCssMap || {}).join("\n");
  const htmlMasked = (indexHtml || "").replace(/<!--[\s\S]*?-->/g, "");

  // O(N) single-pass token index across JS, CSS, and HTML relational attrs
  const jsTokens = new Set();
  for (const m of allJs.matchAll(/[A-Za-z_][A-Za-z0-9_:-]*/g)) {
    jsTokens.add(m[0]);
  }
  const cssIds = new Set();
  for (const m of allCss.matchAll(/#([A-Za-z_][A-Za-z0-9_-]*)/g)) {
    cssIds.add(m[1]);
  }
  const htmlRelIds = new Set();
  for (const m of htmlMasked.matchAll(
    /(?:for|aria-labelledby|aria-describedby|aria-controls|aria-owns|list)\s*=\s*["']([^"']+)["']/g
  )) {
    for (const tok of m[1].split(/\s+/)) {
      if (tok) htmlRelIds.add(tok);
    }
  }
  for (const m of htmlMasked.matchAll(/href\s*=\s*["']#([A-Za-z_][A-Za-z0-9_:-]*)["']/g)) {
    htmlRelIds.add(m[1]);
  }

  const referenced = [];
  const deadNew = [];
  const legacyDebt = [];

  for (const entry of htmlIds) {
    const id = entry.id;
    if (jsTokens.has(id) || cssIds.has(id) || htmlRelIds.has(id)) {
      referenced.push(id);
      continue;
    }

    const inBaselineDebt = baselineDeadDomIds === null ? true : baselineDeadDomIds.has(id);
    if (!strictDomIds && legacyAllowSet.has(id) && inBaselineDebt) {
      legacyDebt.push(entry);
    } else {
      deadNew.push(entry);
    }
  }

  return {
    totalIds: htmlIds.length,
    referencedCount: referenced.length,
    deadNew,
    legacyDebt,
    allDeadIds: [...deadNew, ...legacyDebt].map((e) => e.id).sort(),
    passed: deadNew.length === 0,
  };
}

/**
 * Extracts bodies of composer submit / submission-interception functions in frontend JS
 * so we can ban store.turn.busy submit interception without flagging legitimate UI indicators
 * (like showing/hiding the Stop button or toggling the command palette's Cancel Turn item).
 */
function findSubmitFunctionRanges(cleanSrc) {
  const ranges = [];
  const submitFnRe =
    /(?:async\s+)?function\s+(submitComposerMessage|submitComposer|handleComposerSubmit|onComposerSubmit|onBeforeSubmit|prepareSubmission|interceptSubmit|shouldInterceptSubmit|sendComposerMessage|queueFollowUp|enqueueFollowUp)\s*\([^)]*\)\s*\{/g;
  let m;
  while ((m = submitFnRe.exec(cleanSrc)) !== null) {
    const openBrace = cleanSrc.indexOf("{", m.index);
    if (openBrace < 0) continue;
    let depth = 0;
    let closeBrace = -1;
    for (let i = openBrace; i < cleanSrc.length; i++) {
      if (cleanSrc[i] === "{") depth++;
      else if (cleanSrc[i] === "}") {
        depth--;
        if (depth === 0) {
          closeBrace = i;
          break;
        }
      }
    }
    if (closeBrace > openBrace) {
      ranges.push({
        name: m[1],
        start: openBrace,
        end: closeBrace,
      });
    }
  }

  // Also detect composer form submit event listeners: composerForm.addEventListener("submit", ...)
  const listenerRe = /composer(?:Form)?\s*\.\s*addEventListener\s*\(\s*["']submit["']\s*,[^{]*\{/g;
  while ((m = listenerRe.exec(cleanSrc)) !== null) {
    const openBrace = cleanSrc.indexOf("{", m.index);
    if (openBrace < 0) continue;
    let depth = 0;
    let closeBrace = -1;
    for (let i = openBrace; i < cleanSrc.length; i++) {
      if (cleanSrc[i] === "{") depth++;
      else if (cleanSrc[i] === "}") {
        depth--;
        if (depth === 0) {
          closeBrace = i;
          break;
        }
      }
    }
    if (closeBrace > openBrace) {
      ranges.push({
        name: 'composerForm.addEventListener("submit")',
        start: openBrace,
        end: closeBrace,
      });
    }
  }
  return ranges;
}

/**
 * Enforces the architectural no-prompt-hack invariant across non-test frontend JS:
 *  1. Bans client-side [Mode: prompt-prefix wrappers (ZERO legacy debt)
 *  2. Bans client-side [Context] prompt-prefix wrappers (ZERO legacy debt)
 *  3. Bans store.turn.busy submit interception inside composer submit handlers (ZERO legacy debt)
 */
export function auditNoPromptHack(frontendJsMap, opts = {}) {
  const {
    strictNoPromptHack = false,
    baselineContextFiles = null,
    legacyContextFiles = LEGACY_CONTEXT_PREFIX_FILES,
  } = opts;

  const violations = [];
  const legacyDebt = [];
  const contextFilesFound = new Set();

  for (const [fileRel, rawSrc] of Object.entries(frontendJsMap || {})) {
    const clean = stripJsCommentsPreserveLines(rawSrc);
    const rawLines = rawSrc.split(/\r?\n/);

    // 1. Ban [Mode: prompt-prefix wrappers in string/template literals
    const modeRe = /["'`][^"'`\n]*\[\s*Mode\s*:/gi;
    let m;
    while ((m = modeRe.exec(clean)) !== null) {
      const line = lineNumberAt(rawSrc, m.index);
      violations.push({
        rule: "banned_mode_prompt_prefix",
        file: fileRel,
        line,
        snippet: (rawLines[line - 1] || "").trim(),
      });
    }

    // 2. Ban [Context] prompt-prefix wrappers (with monotonic baseline debt ratchet)
    const ctxRe = /["'`][^"'`\n]*\[\s*Context\s*\]/g;
    while ((m = ctxRe.exec(clean)) !== null) {
      const line = lineNumberAt(rawSrc, m.index);
      contextFilesFound.add(fileRel);
      const inBaseline = baselineContextFiles === null ? true : baselineContextFiles.has(fileRel);
      if (!strictNoPromptHack && legacyContextFiles.has(fileRel) && inBaseline) {
        legacyDebt.push({
          rule: "legacy_context_prompt_prefix",
          file: fileRel,
          line,
          snippet: (rawLines[line - 1] || "").trim(),
        });
      } else {
        violations.push({
          rule: "banned_context_prompt_prefix",
          file: fileRel,
          line,
          snippet: (rawLines[line - 1] || "").trim(),
        });
      }
    }

    // 3. Ban store.turn.busy submit interception inside submit handlers
    const submitRanges = findSubmitFunctionRanges(clean);
    for (const range of submitRanges) {
      const body = clean.slice(range.start, range.end + 1);
      const busyRe = /\b(?:store\s*\.\s*)?turn\s*\.\s*busy\b/g;
      let bm;
      while ((bm = busyRe.exec(body)) !== null) {
        const absOffset = range.start + bm.index;
        const line = lineNumberAt(rawSrc, absOffset);
        violations.push({
          rule: "banned_busy_submit_interception",
          file: fileRel,
          line,
          functionName: range.name,
          snippet: (rawLines[line - 1] || "").trim(),
        });
      }
    }
  }

  return {
    violations,
    legacyDebt,
    contextFilesFound: [...contextFilesFound].sort(),
    passed: violations.length === 0,
  };
}

/**
 * Extracts exported JS/MJS symbols (ES module exports + UMD module return blocks)
 * and Zig pub fn declarations for cross-branch symbol retention diffing.
 */
export function extractExportedSymbols(jsMap, zigMap) {
  const symbols = new Map();

  for (const [fileRel, rawSrc] of Object.entries(jsMap || {})) {
    const clean = stripJsCommentsPreserveLines(rawSrc);

    // 1. ES module: export [async] function name / export class Name / export const|let|var name
    const esDeclRe =
      /^\s*export\s+(?:default\s+)?(?:(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|class\s+([A-Za-z_$][\w$]*)|(?:const|let|var)\s+([A-Za-z_$][\w$]*))/gm;
    let m;
    while ((m = esDeclRe.exec(clean)) !== null) {
      const name = m[1] || m[2] || m[3];
      if (name) {
        const key = `${fileRel}::${name}`;
        symbols.set(key, { key, file: fileRel, name, lang: "js", kind: "es_export" });
      }
    }

    // 2. ES module: export { foo, bar as baz }
    const esBraceRe = /^\s*export\s*\{([^}]+)\}/gm;
    while ((m = esBraceRe.exec(clean)) !== null) {
      for (const part of m[1].split(",")) {
        const trimmed = part.trim();
        if (!trimmed) continue;
        const asParts = trimmed.split(/\s+as\s+/);
        const exportedName = (asParts[1] || asParts[0]).trim();
        if (/^[A-Za-z_$][\w$]*$/.test(exportedName)) {
          const key = `${fileRel}::${exportedName}`;
          symbols.set(key, {
            key,
            file: fileRel,
            name: exportedName,
            lang: "js",
            kind: "es_named",
          });
        }
      }
    }

    // 3. UMD factory return { key: val, ... }; near EOF (used by app.js, router.js, ade/*.js)
    const tail = clean.length > 16000 ? clean.slice(-16000) : clean;
    const umdMatch = tail.match(/return\s*\{([\s\S]{1,14000}?)\}\s*;\s*\}\s*\)\s*;?\s*$/);
    if (umdMatch) {
      const body = umdMatch[1];
      const propRe = /^\s*([A-Za-z_$][\w$]*)\s*(?::|,)/gm;
      let pm;
      while ((pm = propRe.exec(body)) !== null) {
        const name = pm[1];
        const key = `${fileRel}::${name}`;
        symbols.set(key, { key, file: fileRel, name, lang: "js", kind: "umd_export" });
      }
    }
  }

  for (const [fileRel, rawSrc] of Object.entries(zigMap || {})) {
    const pubFnRe = /^\s*pub\s+fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/gm;
    let m;
    while ((m = pubFnRe.exec(rawSrc)) !== null) {
      const name = m[1];
      const key = `${fileRel}::${name}`;
      symbols.set(key, { key, file: fileRel, name, lang: "zig", kind: "pub_fn" });
    }
  }

  return [...symbols.values()].sort((a, b) => a.key.localeCompare(b.key));
}

function buildSnapshotFromFileMaps(sourceLabel, maps) {
  const jsTests = [];
  for (const [fileRel, src] of Object.entries(maps.webJsTests).sort((a, b) =>
    a[0].localeCompare(b[0])
  )) {
    jsTests.push(...extractJsTestNames(src, fileRel));
  }

  const zigTests = [];
  for (const [fileRel, src] of Object.entries(maps.zigFiles).sort((a, b) =>
    a[0].localeCompare(b[0])
  )) {
    zigTests.push(...extractZigTestNames(src, fileRel));
  }

  const zigRoutes = extractZigApiRoutes(maps.webServerZig || "");
  const apiWiring = auditApiWiring(zigRoutes, maps.webFrontendJs);
  const domRaw = auditDomWiring(maps.indexHtml || "", maps.webFrontendJs, maps.webCss, {
    strictDomIds: true,
  });
  const promptHackRaw = auditNoPromptHack(maps.webFrontendJs, {
    strictNoPromptHack: true,
  });
  const symbols = extractExportedSymbols(maps.webFrontendJs, maps.zigFiles);

  return {
    source: sourceLabel,
    jsTests,
    zigTests,
    zigRoutes,
    frontendApiCalls: apiWiring.frontendCalls,
    orphanedZigRoutes: apiWiring.orphaned,
    htmlIds: extractHtmlIds(maps.indexHtml || ""),
    rawDeadDomIds: new Set(domRaw.allDeadIds),
    rawContextFiles: new Set(promptHackRaw.contextFilesFound),
    symbols,
  };
}

/**
 * Extracts a complete semantic snapshot from a live filesystem repo/worktree directory.
 */
export function extractWorkspaceSnapshot(repoRoot) {
  const webAssetsDir = path.join(repoRoot, "src", "assistant", "web_assets");
  const rel = (p) => path.relative(repoRoot, p).replace(/\\/g, "/");

  const webJsTests = {};
  const webFrontendJs = {};
  const webCss = {};
  for (const file of walkFiles(webAssetsDir, () => true).sort()) {
    const r = rel(file);
    if (r.endsWith("/ghostty-web.js")) continue;
    if (/\.test\.(?:js|mjs)$/.test(r)) {
      webJsTests[r] = fs.readFileSync(file, "utf8");
    } else if (/\.(?:js|mjs)$/.test(r)) {
      webFrontendJs[r] = fs.readFileSync(file, "utf8");
    } else if (r.endsWith(".css")) {
      webCss[r] = fs.readFileSync(file, "utf8");
    }
  }

  const zigFiles = {};
  for (const dirName of ["src", "tools"]) {
    const dir = path.join(repoRoot, dirName);
    for (const file of walkFiles(dir, (f) => f.endsWith(".zig")).sort()) {
      zigFiles[rel(file)] = fs.readFileSync(file, "utf8");
    }
  }

  const indexPath = path.join(webAssetsDir, "index.html");
  const indexHtml = fs.existsSync(indexPath) ? fs.readFileSync(indexPath, "utf8") : "";
  const webServerPath = path.join(repoRoot, "src", "assistant", "web_server.zig");
  const webServerZig = fs.existsSync(webServerPath) ? fs.readFileSync(webServerPath, "utf8") : "";

  return buildSnapshotFromFileMaps(`workspace:${repoRoot}`, {
    webJsTests,
    webFrontendJs,
    webCss,
    zigFiles,
    indexHtml,
    webServerZig,
  });
}

function gitReadFilesBatch(repoRoot, commitSha, relPaths) {
  const result = new Map();
  if (!relPaths || relPaths.length === 0) return result;
  const input = relPaths.map((p) => `${commitSha}:${p}`).join("\n") + "\n";
  const res = spawnSync("git", ["cat-file", "--batch"], {
    cwd: repoRoot,
    input,
    maxBuffer: 128 * 1024 * 1024,
  });
  if (res.status !== 0 || !res.stdout) return result;

  const buf = res.stdout;
  let offset = 0;
  for (const relPath of relPaths) {
    const nl = buf.indexOf(0x0a, offset);
    if (nl < 0) break;
    const header = buf.subarray(offset, nl).toString("utf8");
    offset = nl + 1;
    if (header.endsWith(" missing")) {
      continue;
    }
    const parts = header.split(" ");
    const size = Number(parts[2]);
    if (!Number.isFinite(size) || size < 0) break;
    const content = buf.subarray(offset, offset + size).toString("utf8");
    result.set(relPath, content);
    offset += size + 1; // trailing LF after object payload
  }
  return result;
}

/**
 * Extracts a complete semantic snapshot directly from any git ref (branch, tag, commit SHA)
 * using git ls-tree + a single batched git cat-file --batch call (sub-100ms, zero checkouts).
 */
export function extractGitRefSnapshot(repoRoot, ref) {
  const verify = spawnSync("git", ["rev-parse", "--verify", `${ref}^{commit}`], {
    cwd: repoRoot,
    encoding: "utf8",
  });
  if (verify.status !== 0) return null;
  const commitSha = verify.stdout.trim();

  const ls = spawnSync(
    "git",
    ["ls-tree", "-r", "--name-only", commitSha, "--", "src/assistant/web_assets", "src", "tools"],
    {
      cwd: repoRoot,
      encoding: "utf8",
      maxBuffer: 20 * 1024 * 1024,
    }
  );
  if (ls.status !== 0) return null;

  const allPaths = [...new Set((ls.stdout || "").split(/\r?\n/).filter(Boolean))].sort();
  const wantedPaths = allPaths.filter((r) => {
    if (r === "src/assistant/web_assets/index.html") return true;
    if (r === "src/assistant/web_server.zig") return true;
    if (r.startsWith("src/assistant/web_assets/")) {
      if (r.endsWith("/ghostty-web.js")) return false;
      return /\.(?:js|mjs|css)$/.test(r);
    }
    return (r.startsWith("src/") || r.startsWith("tools/")) && r.endsWith(".zig");
  });

  const fileContents = gitReadFilesBatch(repoRoot, commitSha, wantedPaths);
  const webJsTests = {};
  const webFrontendJs = {};
  const webCss = {};
  const zigFiles = {};
  let indexHtml = "";
  let webServerZig = "";

  for (const r of wantedPaths) {
    const content = fileContents.get(r);
    if (content === undefined) continue;
    if (r === "src/assistant/web_assets/index.html") {
      indexHtml = content;
    } else if (r === "src/assistant/web_server.zig") {
      webServerZig = content;
      zigFiles[r] = content;
    } else if (r.startsWith("src/assistant/web_assets/")) {
      if (/\.test\.(?:js|mjs)$/.test(r)) {
        webJsTests[r] = content;
      } else if (/\.(?:js|mjs)$/.test(r)) {
        webFrontendJs[r] = content;
      } else if (r.endsWith(".css")) {
        webCss[r] = content;
      }
    } else if ((r.startsWith("src/") || r.startsWith("tools/")) && r.endsWith(".zig")) {
      zigFiles[r] = content;
    }
  }

  const snap = buildSnapshotFromFileMaps(`git:${ref}@${commitSha.slice(0, 12)}`, {
    webJsTests,
    webFrontendJs,
    webCss,
    zigFiles,
    indexHtml,
    webServerZig,
  });
  snap.ref = ref;
  snap.commitSha = commitSha;
  return snap;
}

/**
 * Verifies exact byte-for-byte SHA-256 parity between on-disk src/assistant/web_assets/*
 * and a live HTTP server / dev-hot-reload proxy target so half-binary / half-disk
 * franken-UI mismatches fail hard immediately.
 */
function normalizeHotReloadIndexHtml(html) {
  return html
    .replace(
      /(href|src)=(["'])(\/(?:app\.css|annotations\.css|ade\.css|annotations\.js|app\.js|router\.js|(?:ade|terminal)\/[^"'?]+?\.js))\?dev=\d+\2/g,
      "$1=$2$3$2"
    )
    .replace(/ {2}<script src="\/__dev\/client\.js" defer><\/script>\r?\n(?=<\/body>)/i, "")
    .replace(
      /<link([^>]*rel=["']manifest["'][^>]*?)\s+crossorigin="use-credentials"\s*\/>/gi,
      "<link$1 />"
    );
}

function isHotReloadPassthroughSw(text) {
  return (
    text.length > 0 &&
    text.length < 2048 &&
    text.startsWith("// Simplex Dev Hot-Reload Passthrough Service Worker") &&
    text.includes("simplex-shell-") &&
    !/addEventListener\s*\(\s*["']fetch["']/.test(text)
  );
}

export function cspAllowsWasm(cspHeader) {
  if (!cspHeader || typeof cspHeader !== "string") return false;
  const directives = new Map();
  for (const rawPart of cspHeader.split(";")) {
    const part = rawPart.trim();
    if (!part) continue;
    const tokens = part.split(/\s+/);
    const name = tokens[0].toLowerCase();
    if (!directives.has(name)) {
      directives.set(name, tokens.slice(1));
    }
  }
  const effective = directives.get("script-src") || directives.get("default-src") || [];
  return effective.some((t) => t.toLowerCase() === "'wasm-unsafe-eval'");
}

export async function auditLiveProxyParity(liveUrl, repoRoot, assetRelPaths, opts = {}) {
  const baseUrl = String(liveUrl || "").replace(/\/+$/, "");
  const webAssetsDir = path.join(repoRoot, "src", "assistant", "web_assets");
  const headers = {
    "Accept-Encoding": "identity",
  };
  if (opts.token) {
    headers.Authorization = `Bearer ${opts.token}`;
  } else if (opts.tokenFile && fs.existsSync(opts.tokenFile)) {
    const tok = fs.readFileSync(opts.tokenFile, "utf8").trim();
    if (tok) headers.Authorization = `Bearer ${tok}`;
  }

  const checked = [];
  const mismatches = [];

  for (const relAsset of [...assetRelPaths].sort()) {
    const diskPath = path.join(webAssetsDir, relAsset);
    if (!fs.existsSync(diskPath)) {
      mismatches.push({
        asset: relAsset,
        reason: "missing_on_disk",
        detail: `Expected asset missing on disk: src/assistant/web_assets/${relAsset}`,
      });
      continue;
    }
    const diskBuf = fs.readFileSync(diskPath);
    const diskSha256 = crypto.createHash("sha256").update(diskBuf).digest("hex");
    const urlPath = relAsset === "index.html" ? "/" : `/${relAsset}`;
    const target = `${baseUrl}${urlPath}`;

    try {
      const resp = await fetch(target, { headers, signal: AbortSignal.timeout(5000) });
      const liveBuf = Buffer.from(await resp.arrayBuffer());
      const liveSha256 = crypto.createHash("sha256").update(liveBuf).digest("hex");
      const isHotReload = resp.headers.get("x-simplex-hot-reload") === "1";

      let ok = resp.status === 200 && liveSha256 === diskSha256;
      let parityMode = ok ? "exact_sha256" : "mismatch";

      if (!ok && resp.status === 200 && isHotReload && relAsset === "index.html") {
        const normalizedHtml = normalizeHotReloadIndexHtml(liveBuf.toString("utf8"));
        const normalizedSha256 = crypto
          .createHash("sha256")
          .update(Buffer.from(normalizedHtml, "utf8"))
          .digest("hex");
        if (normalizedSha256 === diskSha256) {
          ok = true;
          parityMode = "hot_reload_normalized_sha256";
        }
      } else if (!ok && resp.status === 200 && isHotReload && relAsset === "sw.js") {
        if (isHotReloadPassthroughSw(liveBuf.toString("utf8"))) {
          ok = true;
          parityMode = "hot_reload_passthrough_sw";
        }
      }

      const cspHeader = resp.headers.get("content-security-policy") || "";
      const contentType = resp.headers.get("content-type") || "";
      const requiresWasmCsp = relAsset === "index.html" || relAsset.startsWith("terminal/");
      const cspViolated =
        resp.status === 200 && requiresWasmCsp && Boolean(cspHeader) && !cspAllowsWasm(cspHeader);
      const mimeViolated =
        resp.status === 200 &&
        relAsset.endsWith(".wasm") &&
        Boolean(contentType) &&
        !contentType.toLowerCase().includes("application/wasm");

      const assetMatched = ok && !cspViolated && !mimeViolated;

      checked.push({
        asset: relAsset,
        urlPath,
        status: resp.status,
        diskBytes: diskBuf.length,
        liveBytes: liveBuf.length,
        diskSha256,
        liveSha256,
        hotReload: isHotReload,
        parityMode,
        contentType,
        cspOk: !cspViolated,
        matched: assetMatched,
      });
      if (!ok) {
        mismatches.push({
          asset: relAsset,
          urlPath,
          reason: resp.status !== 200 ? `http_${resp.status}` : "sha256_mismatch",
          diskBytes: diskBuf.length,
          liveBytes: liveBuf.length,
          diskSha256,
          liveSha256,
          detail:
            resp.status !== 200
              ? `Live target returned HTTP ${resp.status} for ${urlPath}`
              : `Franken-UI parity mismatch on ${relAsset}: disk=${diskSha256.slice(0, 12)} (${diskBuf.length}B) != live=${liveSha256.slice(0, 12)} (${liveBuf.length}B)`,
        });
      }
      if (cspViolated) {
        mismatches.push({
          asset: relAsset,
          urlPath,
          reason: "csp_missing_wasm_unsafe_eval",
          detail: `Live target stripped 'wasm-unsafe-eval' from Content-Security-Policy on ${urlPath}: ${cspHeader}`,
        });
      }
      if (mimeViolated) {
        mismatches.push({
          asset: relAsset,
          urlPath,
          reason: "wasm_mime_mismatch",
          detail: `Live target served ${urlPath} with Content-Type "${contentType}" instead of application/wasm`,
        });
      }
    } catch (err) {
      mismatches.push({
        asset: relAsset,
        urlPath,
        reason: "fetch_error",
        detail: `Failed to fetch ${target}: ${err && err.message ? err.message : String(err)}`,
      });
    }
  }

  return {
    liveUrl: baseUrl,
    checkedCount: checked.length,
    mismatchCount: mismatches.length,
    checked,
    mismatches,
    passed: mismatches.length === 0 && checked.length > 0,
  };
}
