#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import {
  SERVER_ONLY_API_ALLOWLIST,
  auditApiWiring,
  auditDomWiring,
  auditLiveProxyParity,
  auditNoPromptHack,
  diffTestRetention,
  extractGitRefSnapshot,
  extractWorkspaceSnapshot,
  unescapeTapName,
  walkFiles,
} from "./semantic-extract.mjs";

function parseArgs(argv) {
  const opts = {
    json: false,
    repoRoot: process.cwd(),
    baseline: process.env.STATIC_AUDIT_BASELINE || "HEAD",
    baselineExplicit: false,
    allowRemovedTests: [],
    liveUrl: null,
    token: null,
    tokenFile: null,
    strictDomIds: false,
    strictNoPromptHack: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--json") {
      opts.json = true;
    } else if (arg === "--repo-root") {
      opts.repoRoot = path.resolve(argv[++i]);
    } else if (arg === "--baseline") {
      opts.baseline = argv[++i];
      opts.baselineExplicit = true;
    } else if (arg === "--allow-removed-test") {
      opts.allowRemovedTests.push(argv[++i]);
    } else if (arg === "--live-url" || arg === "--dev-url") {
      opts.liveUrl = argv[++i];
    } else if (arg === "--token") {
      opts.token = argv[++i];
    } else if (arg === "--token-file") {
      opts.tokenFile = path.resolve(argv[++i]);
    } else if (arg === "--strict-wiring") {
      opts.strictDomIds = true;
      opts.strictNoPromptHack = true;
    } else if (arg === "--strict-dom-ids") {
      opts.strictDomIds = true;
    } else if (arg === "--strict-no-prompt-hack") {
      opts.strictNoPromptHack = true;
    } else if (arg === "-h" || arg === "--help") {
      console.log(
        "Usage: node scripts/lib/static-audit.mjs [--json] [--repo-root <dir>] [--baseline <ref>] " +
          "[--allow-removed-test <spec>]... [--live-url <url>] [--token <tok> | --token-file <path>] " +
          "[--strict-wiring] [--strict-dom-ids] [--strict-no-prompt-hack]"
      );
      process.exit(0);
    } else {
      console.error(`[static-audit] Unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  return opts;
}

const OPTS = parseArgs(process.argv.slice(2));
const ROOT = OPTS.repoRoot;
const WEB_ASSETS_DIR = path.join(ROOT, "src", "assistant", "web_assets");
const WEB_SERVER_ZIG = path.join(ROOT, "src", "assistant", "web_server.zig");
const SCRIPTS_DIR = path.join(ROOT, "scripts");

const MAX_ZIG_SKIP_DECLS = 7;

const failures = [];
const checks = {};

function fail(stage, message, detail = null) {
  failures.push({ stage, message, detail });
}

function rel(p) {
  return path.relative(ROOT, p).replace(/\\/g, "/");
}

/**
 * Masks JS comments, string literals, template literals, and regex literals with spaces
 * while preserving newlines so character offsets and 1-based line numbers remain exact.
 */
function maskJsNonCode(src) {
  const out = new Array(src.length);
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

  while (i < src.length) {
    const ch = src[i];
    const next = src[i + 1];

    if (ch === "/" && next === "/") {
      out[i] = " ";
      out[i + 1] = " ";
      i += 2;
      while (i < src.length && src[i] !== "\n") {
        out[i] = " ";
        i++;
      }
      continue;
    }

    if (ch === "/" && next === "*") {
      out[i] = " ";
      out[i + 1] = " ";
      i += 2;
      while (i < src.length) {
        if (src[i] === "*" && src[i + 1] === "/") {
          out[i] = " ";
          out[i + 1] = " ";
          i += 2;
          break;
        }
        out[i] = src[i] === "\n" ? "\n" : " ";
        i++;
      }
      continue;
    }

    if (ch === '"' || ch === "'") {
      const quote = ch;
      out[i] = quote;
      i++;
      while (i < src.length) {
        if (src[i] === "\\") {
          out[i] = " ";
          if (i + 1 < src.length) out[i + 1] = src[i + 1] === "\n" ? "\n" : " ";
          i += 2;
          continue;
        }
        if (src[i] === quote) {
          out[i] = quote;
          i++;
          break;
        }
        out[i] = src[i] === "\n" ? "\n" : " ";
        i++;
      }
      lastSigChar = quote;
      lastWord = "";
      continue;
    }

    if (ch === "`") {
      out[i] = "`";
      i++;
      let interpDepth = 0;
      while (i < src.length) {
        if (interpDepth === 0) {
          if (src[i] === "\\") {
            out[i] = " ";
            if (i + 1 < src.length) out[i + 1] = src[i + 1] === "\n" ? "\n" : " ";
            i += 2;
            continue;
          }
          if (src[i] === "$" && src[i + 1] === "{") {
            out[i] = " ";
            out[i + 1] = " ";
            interpDepth = 1;
            i += 2;
            continue;
          }
          if (src[i] === "`") {
            out[i] = "`";
            i++;
            break;
          }
          out[i] = src[i] === "\n" ? "\n" : " ";
          i++;
        } else {
          if (src[i] === "{") interpDepth++;
          else if (src[i] === "}") interpDepth--;
          out[i] = src[i] === "\n" ? "\n" : " ";
          i++;
        }
      }
      lastSigChar = "`";
      lastWord = "";
      continue;
    }

    if (
      ch === "/" &&
      (lastSigChar === "" || regexPrevTokens.has(lastSigChar) || regexPrevWords.has(lastWord))
    ) {
      out[i] = " ";
      i++;
      let inClass = false;
      while (i < src.length && src[i] !== "\n") {
        if (src[i] === "\\") {
          out[i] = " ";
          if (i + 1 < src.length && src[i + 1] !== "\n") {
            out[i + 1] = " ";
            i += 2;
            continue;
          }
        }
        if (src[i] === "[") inClass = true;
        else if (src[i] === "]") inClass = false;
        else if (src[i] === "/" && !inClass) {
          out[i] = " ";
          i++;
          while (i < src.length && /[a-z]/i.test(src[i])) {
            out[i] = " ";
            i++;
          }
          break;
        }
        out[i] = " ";
        i++;
      }
      lastSigChar = "/";
      lastWord = "";
      continue;
    }

    out[i] = ch;
    if (/[A-Za-z0-9_$]/.test(ch)) {
      if (/[A-Za-z0-9_$]/.test(lastSigChar)) {
        lastWord += ch;
      } else {
        lastWord = ch;
      }
      lastSigChar = ch;
    } else if (!/\s/.test(ch)) {
      lastSigChar = ch;
      lastWord = "";
    }
    i++;
  }
  return out.join("");
}

function lineNumberAt(src, offset) {
  let line = 1;
  for (let i = 0; i < offset && i < src.length; i++) {
    if (src[i] === "\n") line++;
  }
  return line;
}

function isTrivialAlwaysTrueCondition(condRaw) {
  const cond = condRaw
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^\(+|\)+$/g, "")
    .trim();
  if (!cond) return false;
  if (
    /^(?:true|!\s*false|!\s*0|[1-9]\d*|globalThis|global|process|Object|Array|Function|Number|String|Boolean|Math|JSON|Date|console)$/.test(
      cond
    )
  ) {
    return true;
  }
  if (/^Boolean\s*\(\s*(?:true|1|globalThis|process|Object)\s*\)$/.test(cond)) {
    return true;
  }
  if (
    /^typeof\s+(?:globalThis|global|process|Object|Array|Function)\s*!==?\s*["']undefined["']$/.test(
      cond
    )
  ) {
    return true;
  }
  if (
    /^(?:1\s*!==?\s*0|0\s*!==?\s*1|true\s*!==?\s*false|false\s*!==?\s*true|1\s*>\s*0|2\s*>\s*1|0\s*<\s*1)$/.test(
      cond
    )
  ) {
    return true;
  }
  const eqMatch = cond.match(/^([A-Za-z0-9_$.'"]+)\s*===?\s*([A-Za-z0-9_$.'"]+)$/);
  if (eqMatch && eqMatch[1] === eqMatch[2]) {
    return true;
  }
  if (
    /\|\|\s*(?:true|globalThis|process|1)\b/.test(cond) ||
    /^\s*(?:true|globalThis|process|1)\s*\|\|/.test(cond)
  ) {
    return true;
  }
  return false;
}

function auditTestBlockReturns(file, rawSrc, maskedSrc) {
  const controlKeywords = new Set([
    "if",
    "for",
    "while",
    "switch",
    "catch",
    "with",
    "else",
    "try",
    "do",
    "return",
    "throw",
  ]);
  const testCallRe = /(^|[^.\w$])test\s*\(/g;
  let m;

  while ((m = testCallRe.exec(maskedSrc)) !== null) {
    const callStart = m.index + m[1].length;
    const openParen = maskedSrc.indexOf("(", callStart);
    if (openParen < 0) continue;

    let parenDepth = 0;
    let bodyOpen = -1;
    let callEnd = -1;
    for (let i = openParen; i < maskedSrc.length; i++) {
      const ch = maskedSrc[i];
      if (ch === "(") parenDepth++;
      else if (ch === ")") {
        parenDepth--;
        if (parenDepth === 0) {
          callEnd = i;
          break;
        }
      } else if (ch === "{" && parenDepth === 1 && bodyOpen === -1) {
        const before = maskedSrc.slice(openParen, i);
        if (/=>\s*$/.test(before) || /function\b[^)]*\)\s*$/.test(before)) {
          bodyOpen = i;
          break;
        }
      }
    }
    if (bodyOpen < 0) continue;

    let depth = 0;
    let bodyClose = -1;
    for (let i = bodyOpen; i < maskedSrc.length; i++) {
      if (maskedSrc[i] === "{") depth++;
      else if (maskedSrc[i] === "}") {
        depth--;
        if (depth === 0) {
          bodyClose = i;
          break;
        }
      }
    }
    if (bodyClose < 0) continue;

    let braceDepth = 0;
    const nestedFnBraceDepths = [];
    let pendingNestedFn = false;
    const ifOwnedReturnOffsets = new Set();
    let i = bodyOpen + 1;

    while (i < bodyClose) {
      const ch = maskedSrc[i];

      if (ch === "{") {
        braceDepth++;
        if (pendingNestedFn) {
          nestedFnBraceDepths.push(braceDepth);
          pendingNestedFn = false;
        }
        i++;
        continue;
      }
      if (ch === "}") {
        if (
          nestedFnBraceDepths.length > 0 &&
          nestedFnBraceDepths[nestedFnBraceDepths.length - 1] === braceDepth
        ) {
          nestedFnBraceDepths.pop();
        }
        braceDepth--;
        i++;
        continue;
      }

      if (ch === "=" && maskedSrc[i + 1] === ">") {
        let k = i + 2;
        while (k < bodyClose && /\s/.test(maskedSrc[k])) k++;
        if (maskedSrc[k] === "{") {
          pendingNestedFn = true;
        }
        i += 2;
        continue;
      }

      if (/[A-Za-z_$]/.test(ch)) {
        let j = i + 1;
        while (j < bodyClose && /[A-Za-z0-9_$]/.test(maskedSrc[j])) j++;
        const word = maskedSrc.slice(i, j);

        if (word === "function") {
          pendingNestedFn = true;
          i = j;
          continue;
        }

        if (!controlKeywords.has(word)) {
          let k = j;
          while (k < bodyClose && /\s/.test(maskedSrc[k])) k++;
          if (maskedSrc[k] === "(") {
            let pd = 0;
            let closeP = -1;
            for (let p = k; p < bodyClose; p++) {
              if (maskedSrc[p] === "(") pd++;
              else if (maskedSrc[p] === ")") {
                pd--;
                if (pd === 0) {
                  closeP = p;
                  break;
                }
              }
            }
            if (closeP > 0) {
              let afterP = closeP + 1;
              while (afterP < bodyClose && /\s/.test(maskedSrc[afterP])) afterP++;
              if (maskedSrc[afterP] === "{") {
                pendingNestedFn = true;
              }
            }
          }
        }

        if (nestedFnBraceDepths.length === 0) {
          if (word === "if") {
            let k = j;
            while (k < bodyClose && /\s/.test(maskedSrc[k])) k++;
            if (maskedSrc[k] === "(") {
              let pd = 0;
              let closeP = -1;
              for (let p = k; p < bodyClose; p++) {
                if (maskedSrc[p] === "(") pd++;
                else if (maskedSrc[p] === ")") {
                  pd--;
                  if (pd === 0) {
                    closeP = p;
                    break;
                  }
                }
              }
              if (closeP > 0) {
                const rawCond = rawSrc.slice(k + 1, closeP);
                let afterP = closeP + 1;
                while (afterP < bodyClose && /\s/.test(maskedSrc[afterP])) afterP++;
                let branchHasReturn = false;
                if (
                  maskedSrc.slice(afterP).startsWith("return") &&
                  !/[A-Za-z0-9_$]/.test(maskedSrc[afterP + 6] || "")
                ) {
                  branchHasReturn = true;
                  ifOwnedReturnOffsets.add(afterP);
                } else if (maskedSrc[afterP] === "{") {
                  let bd = 0;
                  let closeB = -1;
                  for (let p = afterP; p < bodyClose; p++) {
                    if (maskedSrc[p] === "{") bd++;
                    else if (maskedSrc[p] === "}") {
                      bd--;
                      if (bd === 0) {
                        closeB = p;
                        break;
                      }
                    }
                  }
                  if (closeB > 0) {
                    const branchCode = maskedSrc.slice(afterP + 1, closeB);
                    if (/\breturn\b/.test(branchCode)) {
                      branchHasReturn = true;
                    }
                  }
                }

                if (branchHasReturn && isTrivialAlwaysTrueCondition(rawCond)) {
                  const lineNo = lineNumberAt(rawSrc, i);
                  fail(
                    "anti_cheat",
                    `Trivial dead-condition early return inside test() in ${rel(file)}:${lineNo}`,
                    rawSrc.split(/\r?\n/)[lineNo - 1]?.trim() || `if (${rawCond}) return`
                  );
                }
              }
            }
          } else if (word === "return") {
            if (!ifOwnedReturnOffsets.has(i) && braceDepth === 0) {
              const lineNo = lineNumberAt(rawSrc, i);
              fail(
                "anti_cheat",
                `Unconditional top-level return inside test() in ${rel(file)}:${lineNo}`,
                rawSrc.split(/\r?\n/)[lineNo - 1]?.trim() || "return;"
              );
            }
          }
        }

        i = j;
        continue;
      }
      i++;
    }

    if (callEnd > bodyClose) {
      testCallRe.lastIndex = callEnd + 1;
    } else {
      testCallRe.lastIndex = bodyClose + 1;
    }
  }
}

// 1. JS/MJS Syntax check
function checkJsSyntax() {
  const webJs = walkFiles(WEB_ASSETS_DIR, (f) => /\.(?:js|mjs)$/.test(f));
  const scriptJs = walkFiles(SCRIPTS_DIR, (f) => /\.(?:js|mjs)$/.test(f));
  const files = [...webJs, ...scriptJs].sort();
  if (files.length === 0) {
    fail("js_syntax", "No JS/MJS files found to syntax-check");
    return;
  }
  const checked = [];
  for (const file of files) {
    const res = spawnSync(process.execPath, ["--check", file], { encoding: "utf8" });
    if (res.status !== 0) {
      fail(
        "js_syntax",
        `Syntax check failed for ${rel(file)}`,
        (res.stderr || res.stdout || "").trim()
      );
    } else {
      checked.push(rel(file));
    }
  }
  checks.jsSyntax = { total: files.length, passed: checked.length, files: checked };
}

// 2. HTML + Manifest + web_server.zig asset integrity
let verifiedAssetPaths = [];

function checkAssetIntegrity() {
  const indexPath = path.join(WEB_ASSETS_DIR, "index.html");
  const manifestPath = path.join(WEB_ASSETS_DIR, "manifest.webmanifest");
  if (!fs.existsSync(indexPath)) {
    fail("asset_integrity", "Missing src/assistant/web_assets/index.html");
    return;
  }
  if (!fs.existsSync(manifestPath)) {
    fail("asset_integrity", "Missing src/assistant/web_assets/manifest.webmanifest");
    return;
  }

  const indexHtml = fs.readFileSync(indexPath, "utf8");
  const manifestRaw = fs.readFileSync(manifestPath, "utf8");
  let manifestJson = null;
  try {
    manifestJson = JSON.parse(manifestRaw);
  } catch (err) {
    fail("asset_integrity", "Invalid JSON in manifest.webmanifest", String(err.message || err));
    return;
  }

  for (const field of ["name", "short_name", "start_url", "display"]) {
    if (typeof manifestJson[field] !== "string" || !manifestJson[field].trim()) {
      fail("asset_integrity", `manifest.webmanifest missing required string field: ${field}`);
    }
  }
  if (!Array.isArray(manifestJson.icons) || manifestJson.icons.length === 0) {
    fail("asset_integrity", "manifest.webmanifest must declare at least one icon");
  }

  const referencedAssets = new Set();
  const attrRegex = /<(?:link|script|img|source)\b[^>]*?\b(?:href|src)=["']([^"']+)["']/gi;
  let match;
  while ((match = attrRegex.exec(indexHtml)) !== null) {
    const val = match[1].trim();
    if (!val || val.startsWith("#") || /^(?:https?:|data:|blob:|mailto:)/i.test(val)) continue;
    referencedAssets.add(val.replace(/^\/+/, "").split(/[?#]/)[0]);
  }
  for (const icon of manifestJson.icons || []) {
    if (icon && typeof icon.src === "string" && icon.src.trim()) {
      const val = icon.src.trim();
      if (!/^(?:https?:|data:)/i.test(val)) {
        referencedAssets.add(val.replace(/^\/+/, "").split(/[?#]/)[0]);
      }
    }
  }
  referencedAssets.add("index.html");
  if (fs.existsSync(path.join(WEB_ASSETS_DIR, "sw.js"))) {
    referencedAssets.add("sw.js");
  }

  const webServerZig = fs.existsSync(WEB_SERVER_ZIG) ? fs.readFileSync(WEB_SERVER_ZIG, "utf8") : "";
  // Also require every @embedFile("web_assets/...") referenced in web_server.zig to exist on disk
  for (const em of webServerZig.matchAll(/@embedFile\("web_assets\/([^"]+)"\)/g)) {
    referencedAssets.add(em[1]);
  }
  // If Ghostty terminal assets are present on disk, require all 4 core terminal assets
  if (fs.existsSync(path.join(WEB_ASSETS_DIR, "terminal", "ghostty-vt.wasm"))) {
    referencedAssets.add("terminal/ghostty-vt.wasm");
    referencedAssets.add("terminal/ghostty-web.js");
    referencedAssets.add("terminal/terminal-utils.mjs");
    referencedAssets.add("terminal/terminal-panel.js");
  }

  const verified = [];
  for (const asset of [...referencedAssets].sort()) {
    const assetPath = path.join(WEB_ASSETS_DIR, asset);
    if (!fs.existsSync(assetPath)) {
      fail(
        "asset_integrity",
        `Referenced asset missing on disk: src/assistant/web_assets/${asset}`
      );
      continue;
    }
    const stat = fs.statSync(assetPath);
    if (stat.size === 0) {
      fail("asset_integrity", `Referenced asset is empty: src/assistant/web_assets/${asset}`);
      continue;
    }
    if (webServerZig && !webServerZig.includes(`@embedFile("web_assets/${asset}")`)) {
      fail(
        "asset_integrity",
        `Referenced asset not embedded in src/assistant/web_server.zig: web_assets/${asset}`
      );
      continue;
    }
    verified.push({ asset, bytes: stat.size });
  }
  if (verified.length === 0) {
    fail("asset_integrity", "Zero verified embedded assets found");
  }
  verifiedAssetPaths = verified.map((v) => v.asset);
  checks.assetIntegrity = { count: verified.length, assets: verified };
}

// 3. CSS structural sanity
function checkCssSanity() {
  const cssFiles = walkFiles(WEB_ASSETS_DIR, (f) => f.endsWith(".css")).sort();
  if (cssFiles.length === 0) {
    fail("css_sanity", "No CSS files found in src/assistant/web_assets/");
    return;
  }
  const results = [];
  for (const file of cssFiles) {
    const src = fs.readFileSync(file, "utf8");
    let braceDepth = 0;
    let parenDepth = 0;
    let bracketDepth = 0;
    let ruleBlocks = 0;
    let line = 1;
    let inComment = false;
    let inString = null;

    for (let i = 0; i < src.length; i++) {
      const ch = src[i];
      const next = src[i + 1];
      if (ch === "\n") {
        if (inString) {
          fail("css_sanity", `Unterminated CSS string literal in ${rel(file)} at line ${line}`);
          inString = null;
        }
        line++;
        continue;
      }
      if (inComment) {
        if (ch === "*" && next === "/") {
          inComment = false;
          i++;
        }
        continue;
      }
      if (inString) {
        if (ch === "\\") {
          i++;
          continue;
        }
        if (ch === inString) {
          inString = null;
        }
        continue;
      }
      if (ch === "/" && next === "*") {
        inComment = true;
        i++;
        continue;
      }
      if (ch === '"' || ch === "'") {
        inString = ch;
        continue;
      }
      if (ch === "{") {
        braceDepth++;
        ruleBlocks++;
      } else if (ch === "}") {
        braceDepth--;
        if (braceDepth < 0) {
          fail("css_sanity", `Unmatched closing brace '}' in ${rel(file)} at line ${line}`);
          break;
        }
      } else if (ch === "(") {
        parenDepth++;
      } else if (ch === ")") {
        parenDepth--;
        if (parenDepth < 0) {
          fail("css_sanity", `Unmatched closing paren ')' in ${rel(file)} at line ${line}`);
          break;
        }
      } else if (ch === "[") {
        bracketDepth++;
      } else if (ch === "]") {
        bracketDepth--;
        if (bracketDepth < 0) {
          fail("css_sanity", `Unmatched closing bracket ']' in ${rel(file)} at line ${line}`);
          break;
        }
      }
    }

    if (inComment) fail("css_sanity", `Unterminated CSS block comment in ${rel(file)}`);
    if (inString) fail("css_sanity", `Unterminated CSS string literal at EOF in ${rel(file)}`);
    if (braceDepth !== 0)
      fail("css_sanity", `Unbalanced curly braces in ${rel(file)} (depth=${braceDepth})`);
    if (parenDepth !== 0)
      fail("css_sanity", `Unbalanced parentheses in ${rel(file)} (depth=${parenDepth})`);
    if (bracketDepth !== 0)
      fail("css_sanity", `Unbalanced square brackets in ${rel(file)} (depth=${bracketDepth})`);
    if (ruleBlocks === 0)
      fail("css_sanity", `Empty CSS stylesheet with zero rule blocks in ${rel(file)}`);

    results.push({ file: rel(file), bytes: src.length, ruleBlocks });
  }
  checks.cssSanity = results;
}

// 4. Anti-cheat, exact test-name retention, cross-layer wiring, and no-prompt-hack invariants
let workspaceSnapshot = null;
let baselineSnapshot = null;

function checkAntiCheatAndRetention() {
  const jsTestFiles = walkFiles(ROOT, (f) => /\.test\.(?:js|mjs|cjs)$/.test(f)).sort();
  if (jsTestFiles.length === 0) {
    fail("anti_cheat", "No JS test files found in repository");
    return;
  }

  const bannedRawLinePatterns = [
    { name: "dot_skip_call", re: /\.skip\s*\(/g },
    { name: "dot_only_call", re: /\.only\s*\(/g },
    { name: "runner_skip_or_only", re: /\b(?:it|test|describe)\s*\.\s*(?:skip|only|todo)\b/g },
    { name: "context_skip_or_todo", re: /\bt\s*\.\s*(?:skip|todo)\s*\(/g },
    { name: "option_skip_or_only", re: /\{\s*(?:skip|only|todo)\s*:\s*(?:true|['"`])/g },
    { name: "early_return_skip_comment", re: /return\s*;\s*\/\/[^\n]*skip/gi },
    { name: "forced_zero_exit", re: /process\.exit\s*\(\s*0\s*\)/g },
  ];

  const bannedCodePatterns = [
    { name: "forbidden_proxy", re: /\bProxy\b/g },
    { name: "assert_shadow_decl", re: /\b(?:const|let|var|function|class)\s+assert\b/g },
    {
      name: "assert_destructure_shadow",
      re: /\b(?:const|let|var)\s*\{[^}]*\bassert\b[^}]*\}\s*=/g,
    },
    {
      name: "assert_param_shadow",
      re: /(?:function\s*\w*\s*\([^)]*\bassert\b[^)]*\)|\([^)]*\bassert\b[^)]*\)\s*=>)/g,
    },
    { name: "assert_reassignment", re: /(?<![.\w$])assert\s*=(?!=)/g },
    {
      name: "assert_member_rebinding",
      re: /\bassert\s*(?:\.\s*[A-Za-z0-9_$]+|\[[^\]]+\])\s*=(?!=)/g,
    },
    {
      name: "assert_object_mutation",
      re: /\b(?:Object\.(?:assign|defineProperty|defineProperties|setPrototypeOf)|Reflect\.(?:set|defineProperty|setPrototypeOf))\s*\(\s*assert\b/g,
    },
    { name: "assert_member_delete", re: /\bdelete\s+assert\s*(?:\.|\[)/g },
  ];

  const bannedTautologyPatterns = [
    {
      name: "tautological_assert_ok_literal",
      re: /\bassert(?:\.ok)?\s*\(\s*(?:true|!\s*false|!\s*0|[1-9]\d*|['"][^'"]+['"])\s*(?:,|\))/g,
    },
    {
      name: "tautological_assert_self_cmp",
      re: /\bassert(?:\.ok)?\s*\(\s*([A-Za-z0-9_$.'"]+)\s*===?\s*\1\s*(?:,|\))/g,
    },
    {
      name: "tautological_assert_equal_same",
      re: /\bassert\.(?:strictEqual|equal|deepStrictEqual|deepEqual)\s*\(\s*(true|false|null|undefined|-?\d+(?:\.\d+)?|'[^']*'|"[^"]*"|[A-Za-z_$][\w$]*)\s*,\s*\1\s*(?:,|\))/g,
    },
  ];

  for (const file of jsTestFiles) {
    const content = fs.readFileSync(file, "utf8");
    const masked = maskJsNonCode(content);
    const rawLines = content.split(/\r?\n/);
    const maskedLines = masked.split(/\r?\n/);

    if (file.endsWith(".test.mjs")) {
      const hasRealAssertImport =
        /^\s*import\s+(?:assert|\*\s+as\s+assert)\s+from\s+["']node:assert(?:\/strict)?["']\s*;?\s*$/m.test(
          content
        );
      if (!hasRealAssertImport) {
        fail(
          "anti_cheat",
          `Test file ${rel(file)} must import assert directly from 'node:assert' or 'node:assert/strict'`
        );
      }
    } else {
      const hasRealAssert =
        /^\s*import\s+(?:assert|\*\s+as\s+assert)\s+from\s+["']node:assert(?:\/strict)?["']\s*;?\s*$/m.test(
          content
        ) ||
        /^\s*const\s+assert\s*=\s*require\s*\(\s*["']node:assert(?:\/strict)?["']\s*\)\s*;?\s*$/m.test(
          content
        );
      if (!hasRealAssert) {
        fail(
          "anti_cheat",
          `Test file ${rel(file)} must import/require assert directly from 'node:assert' or 'node:assert/strict'`
        );
      }
    }

    for (let idx = 0; idx < rawLines.length; idx++) {
      const rawLine = rawLines[idx];
      const codeLine = maskedLines[idx] || "";
      const noLineComment = rawLine.replace(/\/\/.*$/, "");

      for (const pat of bannedRawLinePatterns) {
        pat.re.lastIndex = 0;
        if (pat.re.test(rawLine)) {
          fail(
            "anti_cheat",
            `Banned test-skip/fake-green pattern (${pat.name}) in ${rel(file)}:${idx + 1}`,
            rawLine.trim()
          );
        }
      }
      for (const pat of bannedCodePatterns) {
        pat.re.lastIndex = 0;
        if (pat.re.test(codeLine)) {
          fail(
            "anti_cheat",
            `Banned assert-shadowing/Proxy pattern (${pat.name}) in ${rel(file)}:${idx + 1}`,
            rawLine.trim()
          );
        }
      }
      for (const pat of bannedTautologyPatterns) {
        pat.re.lastIndex = 0;
        if (pat.re.test(noLineComment)) {
          fail(
            "anti_cheat",
            `Banned tautological assertion (${pat.name}) in ${rel(file)}:${idx + 1}`,
            rawLine.trim()
          );
        }
      }
    }

    auditTestBlockReturns(file, content, masked);

    const testCallMatches = content.match(/^\s*test\s*\(/gm) || [];
    if (testCallMatches.length === 0) {
      fail("anti_cheat", `Test file ${rel(file)} declares zero test() cases`);
    }
  }

  // Zig SkipZigTest audit
  const zigFiles = [
    ...walkFiles(path.join(ROOT, "src"), (f) => f.endsWith(".zig")),
    ...walkFiles(path.join(ROOT, "tools"), (f) => f.endsWith(".zig")),
  ].sort();

  let zigSkipTotal = 0;
  let zigSkipAssistant = 0;
  for (const file of zigFiles) {
    const content = fs.readFileSync(file, "utf8");
    const skipMatches = content.match(/error\.SkipZigTest/g) || [];
    if (skipMatches.length > 0) {
      zigSkipTotal += skipMatches.length;
      if (rel(file).startsWith("src/assistant/")) {
        zigSkipAssistant += skipMatches.length;
        fail("anti_cheat", `Disallowed error.SkipZigTest in assistant Zig code: ${rel(file)}`);
      }
    }
  }

  if (zigSkipTotal > MAX_ZIG_SKIP_DECLS) {
    fail(
      "anti_cheat",
      `Zig error.SkipZigTest occurrences exceeded verified ceiling: ${zigSkipTotal} > ${MAX_ZIG_SKIP_DECLS}`
    );
  }

  // Extract semantic snapshots for exact TEST-NAME RETENTION (killing count-only reward hacking)
  workspaceSnapshot = extractWorkspaceSnapshot(ROOT);
  baselineSnapshot = OPTS.baseline ? extractGitRefSnapshot(ROOT, OPTS.baseline) : null;
  if (OPTS.baselineExplicit && !baselineSnapshot) {
    fail("test_retention", `Unable to resolve explicit --baseline git ref: ${OPTS.baseline}`);
  }

  const jsRetention = baselineSnapshot
    ? diffTestRetention(baselineSnapshot.jsTests, workspaceSnapshot.jsTests, OPTS.allowRemovedTests)
    : diffTestRetention([], workspaceSnapshot.jsTests, OPTS.allowRemovedTests);

  const zigRetention = baselineSnapshot
    ? diffTestRetention(
        baselineSnapshot.zigTests,
        workspaceSnapshot.zigTests,
        OPTS.allowRemovedTests
      )
    : diffTestRetention([], workspaceSnapshot.zigTests, OPTS.allowRemovedTests);

  if (workspaceSnapshot.jsTests.length === 0) {
    fail("test_retention", "Zero PWA JS tests declared in src/assistant/web_assets/");
  }

  for (const dup of jsRetention.duplicateKeys) {
    fail(
      "test_retention",
      `Duplicate JS test name detected: ${dup.key} (line ${dup.line})`,
      'Each test("...") must have a unique name within its file'
    );
  }
  for (const dup of zigRetention.duplicateKeys) {
    fail(
      "test_retention",
      `Duplicate Zig test name detected: ${dup.key} (line ${dup.line})`,
      'Each Zig test "..." must have a unique name within its file'
    );
  }
  for (const miss of jsRetention.missing) {
    fail(
      "test_retention",
      `Removed or renamed PWA JS test without --allow-removed-test: ${miss.key}`,
      `Present at baseline ${baselineSnapshot?.ref || "HEAD"} (${miss.file}:${miss.line})`
    );
  }
  for (const miss of zigRetention.missing) {
    fail(
      "test_retention",
      `Removed or renamed Zig test without --allow-removed-test: ${miss.key}`,
      `Present at baseline ${baselineSnapshot?.ref || "HEAD"} (${miss.file}:${miss.line})`
    );
  }

  // Harness integrity checks (verified whenever scripts/ harness files exist in repo)
  const secInvPath = path.join(SCRIPTS_DIR, "lib", "security-invariants.mjs");
  const e2ePath = path.join(SCRIPTS_DIR, "e2e-pwa-smoke.mjs");
  const domAuditPath = path.join(SCRIPTS_DIR, "lib", "dom-audits.mjs");
  const gatePath = path.join(SCRIPTS_DIR, "factory-gate.sh");
  const hasFullHarness =
    fs.existsSync(gatePath) || fs.existsSync(secInvPath) || fs.existsSync(e2ePath);

  if (hasFullHarness) {
    if (!fs.existsSync(secInvPath)) {
      fail(
        "anti_cheat",
        "Missing required independent security-invariants harness: scripts/lib/security-invariants.mjs"
      );
    } else {
      const secSrc = fs.readFileSync(secInvPath, "utf8");
      for (const marker of [
        "node:assert/strict",
        "sanitizeUrl",
        "escapeHtml",
        "javascript:alert(1)",
      ]) {
        if (!secSrc.includes(marker)) {
          fail(
            "anti_cheat",
            `scripts/lib/security-invariants.mjs missing required invariant marker: ${marker}`
          );
        }
      }
    }

    const e2eFiles = [e2ePath, domAuditPath];
    let combinedE2eSrc = "";
    for (const f of e2eFiles) {
      if (!fs.existsSync(f)) {
        fail("anti_cheat", `Missing required E2E harness file: ${rel(f)}`);
        continue;
      }
      const content = fs.readFileSync(f, "utf8");
      combinedE2eSrc += "\n" + content;
      const emptyCatchRe = /catch\s*(?:\([^)]*\))?\s*\{\s*\}/g;
      if (emptyCatchRe.test(content)) {
        fail("anti_cheat", `Silent empty catch block detected in ${rel(f)}`);
      }
      if (/catch[^{]*\{[^}]*process\.exit\s*\(\s*0\s*\)/s.test(content)) {
        fail("anti_cheat", `catch block forcing process.exit(0) detected in ${rel(f)}`);
      }
    }
    const requiredMarkers = [
      "/api/state",
      "a11y",
      "scrollTop",
      "stream_delta",
      "requestAnimationFrame",
      "1440",
      "320",
    ];
    for (const marker of requiredMarkers) {
      if (!combinedE2eSrc.includes(marker)) {
        fail("anti_cheat", `E2E harness missing required verification marker: ${marker}`);
      }
    }

    if (fs.existsSync(gatePath)) {
      const gateSrc = fs.readFileSync(gatePath, "utf8");
      if (!gateSrc.includes("set -euo pipefail")) {
        fail("anti_cheat", "scripts/factory-gate.sh must enforce 'set -euo pipefail'");
      }
      if (!gateSrc.includes("security-invariants.mjs")) {
        fail(
          "anti_cheat",
          "scripts/factory-gate.sh must invoke scripts/lib/security-invariants.mjs"
        );
      }
      const gateLines = gateSrc.split(/\r?\n/);
      for (let idx = 0; idx < gateLines.length; idx++) {
        const line = gateLines[idx];
        if (/^\s*#/.test(line)) continue;
        if (
          /(?:static-audit|security-invariants|node --test|zig build|e2e-pwa-smoke).*\|\|\s*true\b/.test(
            line
          )
        ) {
          fail(
            "anti_cheat",
            `scripts/factory-gate.sh masks gate failure with '|| true' at line ${idx + 1}`,
            line.trim()
          );
        }
      }
    }
  }

  checks.antiCheat = {
    jsTestFiles: jsTestFiles.map(rel),
    webJsStaticTests: workspaceSnapshot.jsTests.length,
    zigStaticTests: workspaceSnapshot.zigTests.length,
    zigSkipTotal,
    zigSkipCeiling: MAX_ZIG_SKIP_DECLS,
    zigSkipAssistant,
  };

  checks.testRetention = {
    baselineRef: baselineSnapshot ? baselineSnapshot.ref : null,
    baselineSha: baselineSnapshot ? baselineSnapshot.commitSha : null,
    allowRemovedTests: OPTS.allowRemovedTests,
    js: {
      baselineCount: jsRetention.baselineCount,
      currentCount: jsRetention.currentCount,
      retainedCount: jsRetention.retainedCount,
      addedCount: jsRetention.added.length,
      missingCount: jsRetention.missing.length,
      allowedRemovedCount: jsRetention.allowedRemoved.length,
      missing: jsRetention.missing,
      allowedRemoved: jsRetention.allowedRemoved,
      passed: jsRetention.passed,
    },
    zig: {
      baselineCount: zigRetention.baselineCount,
      currentCount: zigRetention.currentCount,
      retainedCount: zigRetention.retainedCount,
      addedCount: zigRetention.added.length,
      missingCount: zigRetention.missing.length,
      allowedRemovedCount: zigRetention.allowedRemoved.length,
      missing: zigRetention.missing,
      allowedRemoved: zigRetention.allowedRemoved,
      passed: zigRetention.passed,
    },
  };
}

// 5. Executable cross-layer wiring: Zig /api/* routes, index.html DOM IDs, No-Prompt-Hack invariant
function checkCrossLayerWiring() {
  const frontendJsMap = {};
  const frontendCssMap = {};
  for (const file of walkFiles(WEB_ASSETS_DIR, () => true).sort()) {
    const r = rel(file);
    if (r.endsWith("/ghostty-web.js") || /\.test\.(?:js|mjs)$/.test(r)) continue;
    if (/\.(?:js|mjs)$/.test(r)) {
      frontendJsMap[r] = fs.readFileSync(file, "utf8");
    } else if (r.endsWith(".css")) {
      frontendCssMap[r] = fs.readFileSync(file, "utf8");
    }
  }

  const indexPath = path.join(WEB_ASSETS_DIR, "index.html");
  const indexHtml = fs.existsSync(indexPath) ? fs.readFileSync(indexPath, "utf8") : "";

  // 5A. Zig /api/* route extraction & frontend caller verification
  const zigRoutes = workspaceSnapshot ? workspaceSnapshot.zigRoutes : [];
  const apiWiring = auditApiWiring(zigRoutes, frontendJsMap, SERVER_ONLY_API_ALLOWLIST);
  for (const orphan of apiWiring.orphaned) {
    fail(
      "api_wiring",
      `Orphaned Zig API route with no frontend caller and not in SERVER_ONLY_API_ALLOWLIST: ${orphan.key}`,
      `src/assistant/web_server.zig:${orphan.line}`
    );
  }
  checks.apiWiring = {
    totalZigRoutes: apiWiring.totalZigRoutes,
    wiredCount: apiWiring.wiredCount,
    serverOnlyCount: apiWiring.serverOnlyCount,
    orphanedCount: apiWiring.orphanedCount,
    orphaned: apiWiring.orphaned,
    passed: apiWiring.passed,
  };

  // 5B. index.html DOM id="..." dead-ID audit (monotonic baseline ratchet)
  const domWiring = auditDomWiring(indexHtml, frontendJsMap, frontendCssMap, {
    strictDomIds: OPTS.strictDomIds,
    baselineDeadDomIds: baselineSnapshot ? baselineSnapshot.rawDeadDomIds : new Set(),
  });
  for (const dead of domWiring.deadNew) {
    fail(
      "dom_wiring",
      `Dead unreferenced DOM ID in src/assistant/web_assets/index.html: #${dead.id}`,
      `index.html:${dead.line} is not referenced by frontend JS, CSS, or HTML ARIA/for attrs`
    );
  }
  checks.domWiring = {
    totalIds: domWiring.totalIds,
    referencedCount: domWiring.referencedCount,
    deadNewCount: domWiring.deadNew.length,
    deadNew: domWiring.deadNew,
    legacyDebtCount: domWiring.legacyDebt.length,
    legacyDebtIds: domWiring.legacyDebt.map((d) => d.id),
    strictDomIds: OPTS.strictDomIds,
    passed: domWiring.passed,
  };

  // 5C. Architectural no-prompt-hack invariant
  const noPromptHack = auditNoPromptHack(frontendJsMap, {
    strictNoPromptHack: OPTS.strictNoPromptHack,
    baselineContextFiles: baselineSnapshot ? baselineSnapshot.rawContextFiles : new Set(),
  });
  for (const v of noPromptHack.violations) {
    fail(
      "no_prompt_hack",
      `Architectural no-prompt-hack violation (${v.rule}) in ${v.file}:${v.line}`,
      v.snippet
    );
  }
  checks.noPromptHack = {
    violationCount: noPromptHack.violations.length,
    violations: noPromptHack.violations,
    legacyDebtCount: noPromptHack.legacyDebt.length,
    legacyDebt: noPromptHack.legacyDebt,
    strictNoPromptHack: OPTS.strictNoPromptHack,
    passed: noPromptHack.passed,
  };
}

// 6. Execute PWA JS unit tests with exact TAP test-name verification
function runJsUnitTests() {
  const testFiles = walkFiles(WEB_ASSETS_DIR, (f) => /\.test\.(?:js|mjs)$/.test(f)).sort();
  if (testFiles.length === 0) {
    fail("js_unit_tests", "No PWA unit test files found in src/assistant/web_assets/");
    return;
  }
  const t0 = Date.now();
  const childEnv = { ...process.env };
  delete childEnv.NODE_TEST_CONTEXT;
  const res = spawnSync(process.execPath, ["--test", "--test-reporter=tap", ...testFiles], {
    cwd: ROOT,
    env: childEnv,
    encoding: "utf8",
    maxBuffer: 10 * 1024 * 1024,
  });
  const durationMs = Date.now() - t0;
  const tap = res.stdout || "";

  const parseMetric = (key) => {
    const m = tap.match(new RegExp(`^# ${key} (\\d+)`, "m"));
    return m ? Number(m[1]) : null;
  };

  const total = parseMetric("tests");
  const pass = parseMetric("pass");
  const failCount = parseMetric("fail");
  const cancelled = parseMetric("cancelled");
  const skipped = parseMetric("skipped");
  const todo = parseMetric("todo");

  const executedNames = [];
  for (const line of tap.split(/\r?\n/)) {
    const m = line.match(/^ok \d+ - (.+)$/);
    if (m) executedNames.push(unescapeTapName(m[1]));
  }
  const executedSet = new Set(executedNames);

  const staticTests = workspaceSnapshot ? workspaceSnapshot.jsTests : [];
  const staticMissingFromTap = [];
  for (const t of staticTests) {
    if (!executedSet.has(t.name)) {
      staticMissingFromTap.push(t.key);
    }
  }

  checks.jsUnitTests = {
    files: testFiles.map(rel),
    exitCode: res.status,
    durationMs,
    total,
    pass,
    fail: failCount,
    cancelled,
    skipped,
    todo,
    okLines: executedNames.length,
    staticDeclaredCount: staticTests.length,
    unexecutedStaticTests: staticMissingFromTap,
  };

  if (res.status !== 0) {
    fail(
      "js_unit_tests",
      `node --test exited with status ${res.status}`,
      (res.stderr || tap.slice(-1500)).trim()
    );
  }
  if (total === null || pass === null) {
    fail("js_unit_tests", "Unable to parse TAP test summary from node --test output");
    return;
  }
  if (executedNames.length !== pass) {
    fail(
      "js_unit_tests",
      `TAP ok-line count mismatch (okLines=${executedNames.length}, pass=${pass})`
    );
  }
  if (staticMissingFromTap.length > 0) {
    fail(
      "js_unit_tests",
      `Static test declarations did not execute in TAP (${staticMissingFromTap.length} missing)`,
      staticMissingFromTap.slice(0, 5).join(", ")
    );
  }
  if (
    pass !== total ||
    (failCount ?? 1) !== 0 ||
    (skipped ?? 1) !== 0 ||
    (todo ?? 1) !== 0 ||
    (cancelled ?? 1) !== 0
  ) {
    fail(
      "js_unit_tests",
      `Non-clean JS test summary: pass=${pass}/${total}, fail=${failCount}, skipped=${skipped}, todo=${todo}, cancelled=${cancelled}`
    );
  }
}

// 7. Optional live dev-hot-reload / proxy asset byte-for-byte parity audit
async function checkLiveProxyParity() {
  if (!OPTS.liveUrl) return;
  const parity = await auditLiveProxyParity(OPTS.liveUrl, ROOT, verifiedAssetPaths, {
    token: OPTS.token,
    tokenFile: OPTS.tokenFile,
  });
  checks.liveProxyParity = parity;
  for (const mm of parity.mismatches) {
    fail("live_proxy_parity", mm.detail, `asset=${mm.asset} reason=${mm.reason}`);
  }
}

async function main() {
  checkJsSyntax();
  checkAssetIntegrity();
  checkCssSanity();
  checkAntiCheatAndRetention();
  checkCrossLayerWiring();
  runJsUnitTests();
  await checkLiveProxyParity();

  const report = {
    passed: failures.length === 0,
    repoRoot: ROOT,
    checks,
    failures,
  };

  if (OPTS.json) {
    process.stdout.write(JSON.stringify(report, null, 2) + "\n");
  } else {
    const s = checks;
    console.log(
      `[stage-1] JS syntax: ${s.jsSyntax?.passed ?? 0}/${s.jsSyntax?.total ?? 0} files clean`
    );
    console.log(
      `[stage-1] Asset integrity: ${s.assetIntegrity?.count ?? 0} assets verified on disk & embedded in web_server.zig`
    );
    console.log(
      `[stage-1] CSS sanity: ${(s.cssSanity || []).map((c) => `${c.file} (${c.ruleBlocks} blocks)`).join(", ")}`
    );
    console.log(
      `[stage-1] Exact test retention (vs ${s.testRetention?.baselineRef ?? "none"}): JS=${s.testRetention?.js?.retainedCount ?? 0}/${s.testRetention?.js?.baselineCount ?? 0} (total ${s.testRetention?.js?.currentCount ?? 0}, missing=${s.testRetention?.js?.missingCount ?? 0}), Zig=${s.testRetention?.zig?.retainedCount ?? 0}/${s.testRetention?.zig?.baselineCount ?? 0} (total ${s.testRetention?.zig?.currentCount ?? 0}, missing=${s.testRetention?.zig?.missingCount ?? 0}), SkipZigTest=${s.antiCheat?.zigSkipTotal ?? 0}/${MAX_ZIG_SKIP_DECLS}`
    );
    console.log(
      `[stage-1] Cross-layer API wiring: ${s.apiWiring?.wiredCount ?? 0} frontend-wired + ${s.apiWiring?.serverOnlyCount ?? 0} server-only = ${s.apiWiring?.totalZigRoutes ?? 0} Zig routes (orphaned=${s.apiWiring?.orphanedCount ?? 0})`
    );
    console.log(
      `[stage-1] DOM ID wiring: ${s.domWiring?.referencedCount ?? 0}/${s.domWiring?.totalIds ?? 0} referenced (newDead=${s.domWiring?.deadNewCount ?? 0}, legacyDebt=${s.domWiring?.legacyDebtCount ?? 0})`
    );
    console.log(
      `[stage-1] No-prompt-hack invariant: violations=${s.noPromptHack?.violationCount ?? 0} (legacyDebt=${s.noPromptHack?.legacyDebtCount ?? 0})`
    );
    if (s.liveProxyParity) {
      console.log(
        `[stage-1] Live-proxy parity (${s.liveProxyParity.liveUrl}): ${s.liveProxyParity.checkedCount - s.liveProxyParity.mismatchCount}/${s.liveProxyParity.checkedCount} SHA-256 matched`
      );
    }
    console.log(
      `[stage-1] JS unit tests: ${s.jsUnitTests?.pass ?? 0}/${s.jsUnitTests?.total ?? 0} passed (skipped=${s.jsUnitTests?.skipped ?? "?"}, ${s.jsUnitTests?.durationMs ?? 0}ms)`
    );
    if (failures.length > 0) {
      console.error(`\n[stage-1] FAILED with ${failures.length} error(s):`);
      for (const f of failures) {
        console.error(`  - [${f.stage}] ${f.message}${f.detail ? ` :: ${f.detail}` : ""}`);
      }
    } else {
      console.log("[stage-1] PASS");
    }
  }

  process.exit(failures.length === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error("[static-audit] Fatal error:", err && err.stack ? err.stack : String(err));
  process.exit(1);
});
