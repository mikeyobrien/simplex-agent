(function () {
  "use strict";

  /* =====================================================================
   * CONSTANTS & UTILITIES
   * ===================================================================== */
  const DRAFT_DEBOUNCE_MS = 150;
  const PING_INTERVAL_MS = 25000;
  const RECONNECT_BASE_MS = 600;
  const RECONNECT_MAX_MS = 15000;
  const MOBILE_BREAKPOINT = 860;
  const RECENT_RAIL_LIMIT = 10;
  const VALID_DELEGATION_ID_RE = /^[a-zA-Z0-9_-]{1,64}$/;
  const BACKTICK = String.fromCharCode(96);
  const FENCE_OPEN_RE = new RegExp("^(" + BACKTICK + "{3,}|~{3,})([^" + BACKTICK + "]*)$");
  const FENCE_LINE_RE = new RegExp("^(" + BACKTICK + "{3,}|~{3,})");
  const DIFF_FENCE_RE = new RegExp(BACKTICK + "{3}(?:diff|patch)\\n([\\s\\S]*?)\\n" + BACKTICK + "{3}");

  function generateId(prefix) {
    if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
      return prefix + "_" + crypto.randomUUID().replace(/-/g, "").slice(0, 12);
    }
    return prefix + "_" + Date.now().toString(36) + "_" + Math.random().toString(36).slice(2, 10);
  }

  function escapeHtml(str) {
    return String(str == null ? "" : str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function escapeSelector(val) {
    if (typeof CSS !== "undefined" && typeof CSS.escape === "function") {
      return CSS.escape(String(val));
    }
    return String(val).replace(/["\\]/g, "\\$&");
  }

  function formatDuration(ms) {
    const n = Number(ms);
    if (!Number.isFinite(n) || n <= 0) return "";
    if (n < 1000) return Math.round(n) + "ms";
    if (n < 60000) return (n / 1000).toFixed(1) + "s";
    const mins = Math.floor(n / 60000);
    const secs = Math.round((n % 60000) / 1000);
    return mins + "m " + secs + "s";
  }

  function formatTimestamp(tsMs) {
    const n = Number(tsMs);
    if (!Number.isFinite(n) || n <= 0) return "";
    try {
      const d = new Date(n);
      return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    } catch (_) {
      return "";
    }
  }

  const MAX_UPLOAD_BYTES = 20 * 1024 * 1024;
  const MAX_ATTACHMENTS = 16;

  function formatBytes(bytes) {
    if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes < 0) return "";
    if (bytes < 1024) return bytes + " B";
    if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KiB";
    return (bytes / (1024 * 1024)).toFixed(1) + " MiB";
  }

  function isSafeUploadUrl(url) {
    return typeof url === "string" && /^\/api\/uploads\/[A-Za-z0-9]+$/.test(url);
  }

  function stateLabel(state) {
    switch (state) {
      case "needs_you": return "needs you";
      case "contact_lost": return "contact lost";
      case "running": return "running";
      case "queued": return "queued";
      case "waiting": return "waiting";
      case "scheduled": return "scheduled";
      case "paused": return "paused";
      case "ready": return "ready";
      case "failed": return "failed";
      case "handled": return "handled";
      default: return state || "";
    }
  }

  function eventKindLabel(kind) {
    switch (kind) {
      case "request": return "Request";
      case "progress": return "Progress";
      case "evidence": return "Evidence";
      case "steer_sent": return "Steer sent";
      case "steer_ack": return "Steer acknowledged";
      case "child_delivered": return "Child delivered";
      case "question": return "Needs you";
      case "answer": return "Answer";
      case "outcome": return "Outcome";
      case "status": return "Status";
      case "failed": return "Failed";
      case "accepted": return "Accepted";
      case "reported": return "Reported";
      case "handled_by_user": return "Handled";
      case "handle_undone": return "Restored";
      case "wake_scheduled": return "Wake scheduled";
      case "wake_fired": return "Wake fired";
      case "wake_probe": return "Wake probe";
      case "wake_disposition": return "Wake disposition";
      case "wake_snoozed": return "Wake snoozed";
      case "wake_overdue": return "Wake overdue";
      case "gate_passed": return "Gate passed";
      case "gate_failed": return "Gate failed";
      case "gate_retry": return "Gate retry";
      default: return kind || "Event";
    }
  }

  /* =====================================================================
   * AUTH HASH TOKEN EXTRACTION (IMMEDIATELY STRIPS #token= FROM URL)
   * ===================================================================== */
  function extractAndClearHashToken(win) {
    if (!win || !win.location) return { found: false, token: "" };
    const hash = win.location.hash || "";
    if (!hash || hash.length < 2) return { found: false, token: "" };

    const raw = hash.slice(1);
    const params = new URLSearchParams(raw);
    const token = (params.get("token") || "").trim();
    if (!token) return { found: false, token: "" };

    const cleanUrl = (win.location.pathname || "/") + (win.location.search || "");
    if (win.history && typeof win.history.replaceState === "function") {
      win.history.replaceState(null, "", cleanUrl);
    }
    return { found: true, token: token };
  }

  /* =====================================================================
   * SAFE ZERO-XSS MARKDOWN RENDERER (TYPED INLINE AST + BLOCK PARSER)
   * Parses inline Markdown ONCE into typed nodes, protects literal code
   * spans and link destinations, applies semantic highlighting on raw text
   * nodes only, and escapes HTML once at serialization.
   * ===================================================================== */
  function sanitizeUrl(rawUrl) {
    const trimmed = String(rawUrl || "").trim();
    if (!trimmed) return null;
    if (/[\u0000-\u001f\u007f]/.test(trimmed)) return null;

    if (trimmed.startsWith("/")) {
      if (trimmed.startsWith("//") || trimmed.startsWith("/\\")) return null;
      try {
        const parsed = new URL(trimmed, "https://simplex.local");
        if (parsed.origin !== "https://simplex.local") return null;
        if (!parsed.pathname.startsWith("/")) return null;
        return trimmed;
      } catch (_) {
        return null;
      }
    }

    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol === "https:" || parsed.protocol === "http:" || parsed.protocol === "mailto:") {
        return trimmed;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /* =====================================================================
   * CODESHAPE / CODEPROSE & TUI TOOL-CARD HELPERS
   * Mirrors src/codeshape/codeshape.zig, highlight.zig, and tool_card.zig.
   * ===================================================================== */
  const CS_DEFAULT_TARGET_WIDTH = 56;
  const CS_MAX_SUBORDINATE_DEPTH = 2;
  const CS_MIN_SUBORD_PREFIX_COLS = 14;
  const CS_MIN_COORD_PREFIX_COLS = 24;
  const CS_MIN_REMAINING_COLS = 14;
  const CS_MIN_PUNCT_PREFIX_COLS = 18;
  const CS_MIN_PUNCT_REMAINING_COLS = 12;
  const CS_MIN_TRAILING_SEGMENT_COLS = 10;
  const CS_MIN_PARENTHETICAL_INNER_COLS = 14;

  const CS_ABBREVIATIONS = new Set([
    "a.m", "approx", "apr", "aug", "co", "dec", "dr",
    "e.g", "etc", "feb", "fig", "i.e", "inc", "jan",
    "jr", "jul", "jun", "ltd", "mar", "mr", "mrs",
    "ms", "no", "nov", "oct", "p.m", "sep", "sept",
    "sr", "st", "u.s", "vol", "vs"
  ]);

  const CS_SUBORDINATING_WORDS = new Set([
    "after", "although", "because", "before", "if",
    "once", "since", "though", "unless", "until",
    "when", "whenever", "where", "whereas", "which",
    "while", "who", "whom", "whose"
  ]);

  const CS_COORDINATING_WORDS = new Set([
    "and", "but", "nor", "or", "so", "yet"
  ]);

  const CS_ADVERBIAL_WORDS = new Set([
    "also", "anyway", "besides", "furthermore", "however",
    "instead", "meanwhile", "moreover", "otherwise", "still",
    "then", "therefore", "thus"
  ]);

  const CS_NEGATION_WORDS = new Set([
    "aren't", "can't", "cannot", "couldn't", "didn't", "doesn't",
    "don't", "hadn't", "hasn't", "haven't", "isn't", "never",
    "no", "nobody", "none", "nor", "not", "nothing",
    "nowhere", "shouldn't", "wasn't", "weren't", "without", "won't",
    "wouldn't"
  ]);

  const TOOL_LEAD_ADVERBS = [
    "now, ", "now ", "first, ", "first ", "next, ", "next ", "then, ", "then "
  ];

  const TOOL_LEAD_OPENERS = [
    "i'm going to ", "i\u2019m going to ", "i am going to ",
    "i'll just ", "i\u2019ll just ", "i'll ", "i\u2019ll ",
    "i will just ", "i will ", "i'm ", "i\u2019m ", "i am ",
    "let me just ", "let me ", "we'll ", "we\u2019ll ", "we will ",
    "let's ", "let\u2019s "
  ];

  function normalizeLayoutMode(raw) {
    const val = String(raw || "").trim().toLowerCase();
    if (val === "plain" || val === "ordinary") return "plain";
    if (val === "clauses" || val === "clause_breaks" || val === "clause-breaks") return "clauses";
    if (val === "codeshape") return "codeshape";
    if (val === "calm" || val === "calm_codeprose" || val === "calm-codeprose" || val === "codeprose") {
      return "calm";
    }
    return "codeshape";
  }

  function normalizeToolReasoningMode(raw) {
    const val = String(raw || "").trim().toLowerCase();
    if (val === "codeshape" || val === "multiline") return "codeshape";
    if (val === "compact" || val === "single_line" || val === "single") return "compact";
    return "compact";
  }

  function usesCodeShapeIndent(layoutMode) {
    return layoutMode === "codeshape" || layoutMode === "calm";
  }

  function normalizeReasoningLead(raw) {
    const text = String(raw == null ? "" : raw);
    const trimmed = text.trim();
    if (!trimmed) return text;

    let candidate = trimmed;
    const lowerCand = candidate.toLowerCase();
    for (let i = 0; i < TOOL_LEAD_ADVERBS.length; i++) {
      if (lowerCand.startsWith(TOOL_LEAD_ADVERBS[i])) {
        candidate = candidate.slice(TOOL_LEAD_ADVERBS[i].length).replace(/^[ \t]+/, "");
        break;
      }
    }

    const lowerAfterAdv = candidate.toLowerCase();
    let stripped = null;
    for (let i = 0; i < TOOL_LEAD_OPENERS.length; i++) {
      if (lowerAfterAdv.startsWith(TOOL_LEAD_OPENERS[i])) {
        const rest = candidate.slice(TOOL_LEAD_OPENERS[i].length).replace(/^[ \t]+/, "");
        if (rest.length > 0) stripped = rest;
        break;
      }
    }

    if (stripped == null) return text;
    if (stripped.length > 0 && stripped[0] >= "a" && stripped[0] <= "z") {
      return stripped[0].toUpperCase() + stripped.slice(1);
    }
    return stripped;
  }

  function toolGlyph(name) {
    switch (String(name || "")) {
      case "bash": return "$";
      case "park": return "◈";
      case "recall": return "?";
      case "mcp": return "◇";
      case "codemode": return "λ";
      case "delegate": return "⋔";
      default: return "·";
    }
  }

  function normalizeToolState(rawState) {
    const s = String(rawState || "").toLowerCase();
    if (s === "running" || s === "pending" || s === "in_progress") return "running";
    if (s === "failed" || s === "error") return "failed";
    if (s === "denied" || s === "rejected") return "denied";
    return "success";
  }

  function usesNestedToolDot(card) {
    const depth = Number(card && card.depth) || 0;
    return depth > 0 && String((card && card.tool_name) || "") !== "delegate";
  }

  function toolCardGlyph(card) {
    if (usesNestedToolDot(card)) {
      return normalizeToolState(card && card.state) === "running" ? "○" : "●";
    }
    return toolGlyph(card && card.tool_name);
  }

  function findClosingBacktickRun(text, start) {
    let tickCount = 0;
    while (start + tickCount < text.length && text[start + tickCount] === BACKTICK) tickCount++;
    if (tickCount === 0) return -1;
    let i = start + tickCount;
    while (i < text.length) {
      if (text[i] === BACKTICK) {
        let run = 0;
        while (i + run < text.length && text[i + run] === BACKTICK) run++;
        if (run === tickCount) return i + run;
        i += run;
      } else {
        i++;
      }
    }
    return -1;
  }

  function stripCodeSpanPadding(rawInner) {
    if (rawInner.length >= 2 && rawInner[0] === " " && rawInner[rawInner.length - 1] === " " && /[^ ]/.test(rawInner)) {
      return rawInner.slice(1, -1);
    }
    return rawInner;
  }

  function matchMarkdownLinkAt(text, start) {
    if (text[start] !== "[") return null;
    let i = start + 1;
    let bracketDepth = 1;
    while (i < text.length && bracketDepth > 0) {
      if (text[i] === "\\" && i + 1 < text.length) {
        i += 2;
        continue;
      }
      if (text[i] === BACKTICK) {
        const closeEnd = findClosingBacktickRun(text, i);
        if (closeEnd > i) {
          i = closeEnd;
          continue;
        }
      }
      if (text[i] === "[") bracketDepth++;
      else if (text[i] === "]") bracketDepth--;
      i++;
    }
    if (bracketDepth !== 0) return null;
    const closeBracket = i - 1;
    if (text[closeBracket + 1] !== "(") return null;

    const label = text.slice(start + 1, closeBracket);
    let destStart = closeBracket + 2;
    let url = "";
    let end = -1;

    if (text[destStart] === "<") {
      let j = destStart + 1;
      while (j < text.length && text[j] !== ">" && text[j] !== "\n") {
        if (text[j] === "\\" && j + 1 < text.length) j += 2;
        else j++;
      }
      if (j < text.length && text[j] === ">" && text[j + 1] === ")") {
        url = text.slice(destStart + 1, j);
        end = j + 2;
      }
    } else {
      let j = destStart;
      let parenDepth = 1;
      while (j < text.length && parenDepth > 0) {
        const ch = text[j];
        if (ch === "\\" && j + 1 < text.length) {
          j += 2;
          continue;
        }
        if (/\s/.test(ch)) return null;
        if (ch === "(") parenDepth++;
        else if (ch === ")") parenDepth--;
        j++;
      }
      if (parenDepth === 0) {
        url = text.slice(destStart, j - 1).replace(/\\([()])/g, "$1");
        end = j;
      }
    }

    if (end < 0) return null;
    return { label: label, url: url, end: end };
  }

  /* ---- Unicode Width & Whitespace Helpers ---- */
  const GRAPHEME_SEGMENTER = (typeof Intl !== "undefined" && typeof Intl.Segmenter === "function")
    ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
    : null;

  function isBlankLine(line) {
    return /^[ \t\r\n]*$/.test(String(line == null ? "" : line));
  }

  function isEastAsianWideCodePoint(cp) {
    return (
      (cp >= 0x1100 && cp <= 0x115f) ||
      cp === 0x2329 || cp === 0x232a ||
      (cp >= 0x2e80 && cp <= 0x303e) ||
      (cp >= 0x3040 && cp <= 0x33ff) ||
      (cp >= 0x3400 && cp <= 0x4dbf) ||
      (cp >= 0x4e00 && cp <= 0xa4cf) ||
      (cp >= 0xa960 && cp <= 0xa97f) ||
      (cp >= 0xac00 && cp <= 0xd7a3) ||
      (cp >= 0xf900 && cp <= 0xfaff) ||
      (cp >= 0xfe10 && cp <= 0xfe19) ||
      (cp >= 0xfe30 && cp <= 0xfe6f) ||
      (cp >= 0xff00 && cp <= 0xff60) ||
      (cp >= 0xffe0 && cp <= 0xffe6) ||
      (cp >= 0x1f300 && cp <= 0x1faff) ||
      (cp >= 0x20000 && cp <= 0x3fffd)
    );
  }

  function graphemeClusterWidth(cluster) {
    if (!cluster) return 0;
    if (/^[\p{Mn}\p{Me}\p{Cf}\u0000-\u001f\u007f-\u009f]+$/u.test(cluster)) {
      return 0;
    }
    const isEmojiWide = (
      /\p{Emoji_Presentation}/u.test(cluster) ||
      (/\p{Extended_Pictographic}/u.test(cluster) && cluster.indexOf("\ufe0f") >= 0) ||
      cluster.indexOf("\u20e3") >= 0
    ) && cluster.indexOf("\ufe0e") < 0;
    if (isEmojiWide) return 2;

    const cp = cluster.codePointAt(0);
    if (cp != null && isEastAsianWideCodePoint(cp)) return 2;
    return 1;
  }

  function measureVisibleWidth(str) {
    const s = String(str == null ? "" : str);
    if (!s) return 0;
    // Fast path for printable ASCII
    if (/^[\x20-\x7e]*$/.test(s)) return s.length;

    let width = 0;
    if (GRAPHEME_SEGMENTER) {
      for (const seg of GRAPHEME_SEGMENTER.segment(s)) {
        width += graphemeClusterWidth(seg.segment);
      }
      return width;
    }

    // Fallback without Intl.Segmenter: iterate code points, skipping combining/ZWJ sequences
    const cps = Array.from(s);
    for (let i = 0; i < cps.length; i++) {
      const ch = cps[i];
      if (ch === "\u200d") {
        // ZWJ joins following emoji into the preceding grapheme cluster
        if (i + 1 < cps.length) i++;
        continue;
      }
      width += graphemeClusterWidth(ch);
    }
    return width;
  }

  function isUnicodePunctuation(ch) {
    return Boolean(ch) && /[\p{P}\p{S}]/u.test(ch);
  }

  function isUnicodeWhitespace(ch) {
    return !ch || /\s/.test(ch);
  }

  function isAllCapsWord(word) {
    return Boolean(word) && word.length >= 2 && /^[A-Z][A-Z'\u2019]+$/.test(word);
  }

  function pushTextNode(nodes, chunk, allowBareDelegationIds) {
    if (!chunk) return;
    if (!allowBareDelegationIds) {
      if (nodes.length > 0 && nodes[nodes.length - 1].type === "text" && !nodes[nodes.length - 1].noBarePills) {
        nodes[nodes.length - 1].text += chunk;
      } else {
        nodes.push({ type: "text", text: chunk });
      }
      return;
    }

    // Convert bare dlg_N handles ONLY inside ordinary text nodes (never paths/URLs/identifiers)
    const bareRe = /(^|[^\w:\/\[\-.])(dlg_\d+)(?![\w-])/g;
    let last = 0;
    let match;
    while ((match = bareRe.exec(chunk)) !== null) {
      const prefix = match[1] || "";
      const id = match[2];
      const textEnd = match.index + prefix.length;
      if (textEnd > last) {
        pushTextNode(nodes, chunk.slice(last, textEnd), false);
      }
      nodes.push({ type: "pill", id: id });
      last = match.index + match[0].length;
    }
    if (last < chunk.length) {
      pushTextNode(nodes, chunk.slice(last), false);
    }
  }

  function finalizeInlineTokens(tokens, allowBare) {
    // 1. Convert unmatched delimiter tokens back to text and merge adjacent plain text nodes
    const merged = [];
    for (let i = 0; i < tokens.length; i++) {
      const tok = tokens[i];
      if (tok.type === "delim") {
        if (tok.count > 0) {
          const lit = tok.ch.repeat(tok.count);
          if (merged.length > 0 && merged[merged.length - 1].type === "text" && !merged[merged.length - 1].noBarePills) {
            merged[merged.length - 1].text += lit;
          } else {
            merged.push({ type: "text", text: lit });
          }
        }
      } else if (tok.type === "text") {
        if (tok.noBarePills) {
          merged.push({ type: "text", text: tok.text, noBarePills: true });
        } else if (merged.length > 0 && merged[merged.length - 1].type === "text" && !merged[merged.length - 1].noBarePills) {
          merged[merged.length - 1].text += tok.text;
        } else {
          merged.push({ type: "text", text: tok.text });
        }
      } else {
        merged.push(tok);
      }
    }

    // 2. Linkify bare dlg_N handles in ordinary text nodes after delimiter resolution
    const out = [];
    for (let i = 0; i < merged.length; i++) {
      const node = merged[i];
      if (node.type === "text") {
        if (node.noBarePills || !allowBare) {
          out.push({ type: "text", text: node.text });
        } else {
          pushTextNode(out, node.text, true);
        }
      } else {
        out.push(node);
      }
    }
    return out;
  }

  function resolveEmphasisDelimiters(tokens, allowBare) {
    for (let closerIdx = 0; closerIdx < tokens.length; closerIdx++) {
      while (closerIdx < tokens.length) {
        const closer = tokens[closerIdx];
        if (!closer || closer.type !== "delim" || !closer.canClose || closer.count <= 0) {
          break;
        }

        // Search backwards for the nearest matching opener delimiter run
        let openerIdx = -1;
        for (let j = closerIdx - 1; j >= 0; j--) {
          const cand = tokens[j];
          if (!cand || cand.type !== "delim" || cand.ch !== closer.ch || !cand.canOpen || cand.count <= 0) {
            continue;
          }
          if (closer.ch === "~") {
            if (cand.count === 2 && closer.count === 2) {
              openerIdx = j;
              break;
            }
            continue;
          }
          // CommonMark Rule of 3 for intraword / dual-flanking delimiter runs
          if (
            (cand.canClose || closer.canOpen) &&
            closer.origCount % 3 !== 0 &&
            (cand.origCount + closer.origCount) % 3 === 0
          ) {
            continue;
          }
          openerIdx = j;
          break;
        }

        if (openerIdx < 0) {
          break;
        }

        const opener = tokens[openerIdx];
        const useCount = (closer.ch === "~" || (opener.count >= 2 && closer.count >= 2)) ? 2 : 1;
        const nodeType = closer.ch === "~" ? "del" : (useCount === 2 ? "strong" : "em");
        const innerTokens = tokens.slice(openerIdx + 1, closerIdx);
        const wrapped = {
          type: nodeType,
          children: finalizeInlineTokens(innerTokens, allowBare)
        };

        opener.count -= useCount;
        closer.count -= useCount;

        const removeOpener = opener.count === 0;
        const removeCloser = closer.count === 0;
        const spliceStart = removeOpener ? openerIdx : openerIdx + 1;
        const spliceEnd = removeCloser ? closerIdx + 1 : closerIdx;
        tokens.splice(spliceStart, spliceEnd - spliceStart, wrapped);

        if (removeCloser) {
          closerIdx = spliceStart;
          break;
        }
        closerIdx = spliceStart + 1;
      }
    }
    return finalizeInlineTokens(tokens, allowBare);
  }

  function parseInlineNodes(raw, opts) {
    const text = String(raw == null ? "" : raw).replace(/\r\n/g, "\n");
    const options = opts || {};
    const inLink = Boolean(options.inLink);
    const allowBare = !inLink && options.allowBareDelegationIds !== false;
    const tokens = [];
    let buf = "";
    let i = 0;

    const flushBuf = function () {
      if (buf) {
        tokens.push({ type: "text", text: buf });
        buf = "";
      }
    };

    while (i < text.length) {
      const ch = text[i];

      // Backslash escapes and hard line breaks (ONLY when followed by a physical newline)
      if (ch === "\\" && i + 1 < text.length) {
        const nextCh = text[i + 1];
        if (nextCh === "\n") {
          flushBuf();
          tokens.push({ type: "hardbreak" });
          i += 2;
          while (i < text.length && (text[i] === " " || text[i] === "\t")) i++;
          continue;
        }
        if (/[\\`*_{}\[\]()#+\-.!|~]/.test(nextCh)) {
          buf += nextCh;
          i += 2;
          continue;
        }
      }

      // Run-length-aware inline code span (backslashes & spaces inside are strictly literal)
      if (ch === BACKTICK) {
        let run = 0;
        while (i + run < text.length && text[i + run] === BACKTICK) run++;
        const closeEnd = findClosingBacktickRun(text, i);
        if (closeEnd > i) {
          flushBuf();
          const rawInner = text.slice(i + run, closeEnd - run).replace(/\n/g, " ");
          tokens.push({ type: "code", text: stripCodeSpanPadding(rawInner) });
          i = closeEnd;
          continue;
        }
        buf += text.slice(i, i + run);
        i += run;
        continue;
      }

      // Soft and hard line breaks on physical newlines outside code spans
      if (ch === "\n") {
        const twoSpaceHard = /( {2,})$/.test(buf);
        if (twoSpaceHard) {
          buf = buf.replace(/ +$/, "");
          flushBuf();
          tokens.push({ type: "hardbreak" });
        } else {
          buf = buf.replace(/[ \t]+$/, "");
          flushBuf();
          tokens.push({ type: "softbreak" });
        }
        i++;
        while (i < text.length && (text[i] === " " || text[i] === "\t")) i++;
        continue;
      }

      // Explicit [[delegation:ID]] chip
      if (ch === "[" && text.startsWith("[[delegation:", i)) {
        const closeChip = text.indexOf("]]", i + 13);
        if (closeChip >= 0) {
          const cleanId = text.slice(i + 13, closeChip).trim();
          if (VALID_DELEGATION_ID_RE.test(cleanId) && !inLink) {
            flushBuf();
            tokens.push({ type: "pill", id: cleanId });
            i = closeChip + 2;
            continue;
          }
          // Preserve invalid or nested-in-link chip syntax as literal text (never partial bare pill)
          flushBuf();
          tokens.push({ type: "text", text: text.slice(i, closeChip + 2), noBarePills: true });
          i = closeChip + 2;
          continue;
        }
      }

      // Markdown link [label](url) with balanced parentheses
      if (ch === "[" && !inLink) {
        const linkMatch = matchMarkdownLinkAt(text, i);
        if (linkMatch) {
          flushBuf();
          const safe = sanitizeUrl(linkMatch.url);
          const childOpts = Object.assign({}, options, { inLink: true, allowBareDelegationIds: false });
          const children = parseInlineNodes(linkMatch.label, childOpts);
          if (safe) {
            tokens.push({ type: "link", url: safe, children: children });
          } else {
            // Fallback: emit parsed label nodes (single-escaped at serialization, no double-escaping)
            for (let c = 0; c < children.length; c++) {
              tokens.push(children[c]);
            }
          }
          i = linkMatch.end;
          continue;
        }
      }

      // CommonMark flanking delimiter runs for *, _, and GFM ~~
      if (ch === "*" || ch === "_" || ch === "~") {
        let run = 0;
        while (i + run < text.length && text[i + run] === ch) run++;
        const before = i > 0 ? text[i - 1] : " ";
        const after = i + run < text.length ? text[i + run] : " ";
        const beforeIsSpace = isUnicodeWhitespace(before);
        const afterIsSpace = isUnicodeWhitespace(after);
        const beforeIsPunct = !beforeIsSpace && isUnicodePunctuation(before);
        const afterIsPunct = !afterIsSpace && isUnicodePunctuation(after);
        const leftFlanking = !afterIsSpace && (!afterIsPunct || beforeIsSpace || beforeIsPunct);
        const rightFlanking = !beforeIsSpace && (!beforeIsPunct || afterIsSpace || afterIsPunct);

        let canOpen = false;
        let canClose = false;
        if (ch === "*") {
          canOpen = leftFlanking;
          canClose = rightFlanking;
        } else if (ch === "_") {
          canOpen = leftFlanking && (!rightFlanking || beforeIsPunct);
          canClose = rightFlanking && (!leftFlanking || afterIsPunct);
        } else if (ch === "~" && run === 2) {
          canOpen = leftFlanking;
          canClose = rightFlanking;
        }

        if (canOpen || canClose) {
          flushBuf();
          tokens.push({
            type: "delim",
            ch: ch,
            count: run,
            origCount: run,
            canOpen: canOpen,
            canClose: canClose
          });
        } else {
          buf += text.slice(i, i + run);
        }
        i += run;
        continue;
      }

      buf += ch;
      i++;
    }

    flushBuf();
    return resolveEmphasisDelimiters(tokens, allowBare);
  }

  function joinParagraphLines(pLines) {
    if (!pLines || pLines.length === 0) return "";
    const lastIdx = pLines.length - 1;
    const prepared = [];
    for (let i = 0; i < pLines.length; i++) {
      let ln = String(pLines[i] == null ? "" : pLines[i]);
      // Strip leading ASCII spaces/tabs on line 0; subsequent lines are stripped outside code spans
      if (i === 0) ln = ln.replace(/^[ \t]+/, "");
      // Strip trailing ASCII spaces/tabs ONLY on the final line of the paragraph
      if (i === lastIdx) ln = ln.replace(/[ \t]+$/, "");
      prepared.push(ln);
    }
    return prepared.join("\n");
  }

  function parseParagraphInlineNodes(pLines, opts) {
    return parseInlineNodes(joinParagraphLines(pLines), opts);
  }

  function resolvePillLabel(id, opts) {
    if (opts && typeof opts.resolveDelegationLabel === "function") {
      const label = opts.resolveDelegationLabel(id);
      if (label) return String(label);
    }
    const m = /^dlg_(\d+)$/.exec(id);
    if (m) return "#" + m[1];
    return id;
  }

  function extractVisibleText(nodes, opts) {
    let out = "";
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      if (n.type === "text" || n.type === "code") {
        out += n.text;
      } else if (n.type === "softbreak" || n.type === "hardbreak") {
        out += " ";
      } else if (n.type === "pill") {
        out += resolvePillLabel(n.id, opts);
      } else if (n.children) {
        out += extractVisibleText(n.children, opts);
      }
    }
    return out;
  }

  // Combined raw-text scanner for identifier-safe CodeShape semantic tokens.
  // Order matters: URLs, file paths, versions, handles, and hex IDs match whole
  // before signed numbers / numeric ranges+units or prose words so path/version segments stay clean.
  const CS_SEMANTIC_SCAN_RE = new RegExp(
    [
      "(https?:\\/\\/[^\\s<>()]+|mailto:[^\\s<>()]+)",
      "((?:~\\/|\\.{1,2}\\/|[A-Za-z0-9_.-]+\\/)[A-Za-z0-9_./-]+)",
      "(\\bv\\d+(?:\\.\\d+)+(?:-[A-Za-z0-9.-]+)?\\b|\\b\\d+\\.\\d+\\.\\d+(?:-[A-Za-z0-9.-]+)?\\b)",
      "((?:@[A-Za-z0-9_.-]+|#[A-Za-z0-9_-]+|\\bdlg_[A-Za-z0-9_-]+\\b))",
      "(\\b0x[0-9a-fA-F]+\\b|\\b(?=[0-9a-fA-F]*[a-fA-F])(?=[0-9a-fA-F]*\\d)[0-9a-fA-F]{7,64}\\b)",
      "((?<![A-Za-z0-9_./+-])(?:[+-]?\\d+(?:[.,_]\\d+)*(?:[\u2013-]\\d+(?:[.,_]\\d+)*)?)(?:%|ns|us|µs|μs|ms|min|hr|km|cm|mm|s|m|h|d|px|em|rem|vh|vw|pt|KiB|MiB|GiB|TiB|KB|MB|GB|TB|kb|mb|gb|tb|B|kHz|MHz|GHz|Hz|fps|x)?(?![A-Za-z0-9_]|-\\d))",
      "((?<![A-Za-z0-9_])[A-Za-z][A-Za-z'\u2019]*(?![A-Za-z0-9_]))"
    ].join("|"),
    "g"
  );

  function serializeTextWithSemanticTokens(rawText, enableSemanticTokens) {
    if (!rawText) return "";
    if (!enableSemanticTokens) return escapeHtml(rawText);

    CS_SEMANTIC_SCAN_RE.lastIndex = 0;
    let out = "";
    let last = 0;
    let match;
    while ((match = CS_SEMANTIC_SCAN_RE.exec(rawText)) !== null) {
      if (match.index > last) {
        out += escapeHtml(rawText.slice(last, match.index));
      }
      const full = match[0];
      const numTok = match[6];
      const wordTok = match[7];
      if (numTok) {
        out += '<span class="cs-tok-num">' + escapeHtml(numTok) + "</span>";
      } else if (wordTok) {
        // Avoid coloring ALL-CAPS acronym/operator tokens (e.g. OR AND NOT IF) as prose keywords/negation
        if (isAllCapsWord(wordTok)) {
          out += escapeHtml(wordTok);
        } else {
          const norm = wordTok.replace(/\u2019/g, "'").toLowerCase();
          if (CS_NEGATION_WORDS.has(norm)) {
            out += '<span class="cs-tok-neg">' + escapeHtml(wordTok) + "</span>";
          } else if (
            CS_SUBORDINATING_WORDS.has(norm) ||
            CS_COORDINATING_WORDS.has(norm) ||
            CS_ADVERBIAL_WORDS.has(norm)
          ) {
            out += '<span class="cs-tok-kw">' + escapeHtml(wordTok) + "</span>";
          } else {
            out += escapeHtml(wordTok);
          }
        }
      } else {
        // Protected identifier (URL, file path, version, handle, hex ID)
        out += escapeHtml(full);
      }
      last = match.index + full.length;
    }
    if (last < rawText.length) {
      out += escapeHtml(rawText.slice(last));
    }
    return out;
  }

  function renderPillHtml(id, opts) {
    const resolvedLabel = resolvePillLabel(id, opts);
    return (
      '<button type="button" class="delegation-pill" data-action="open-delegation" data-delegation-id="' +
      escapeHtml(id) + '" title="' + escapeHtml(id) +
      '"><span class="delegation-pill-glyph" aria-hidden="true">⋔</span>' +
      escapeHtml(resolvedLabel) +
      "</button>"
    );
  }

  function serializeInlineNodes(nodes, opts) {
    const options = opts || {};
    const semantic = Boolean(options.semanticTokens);
    let out = "";
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      if (n.type === "text") {
        out += serializeTextWithSemanticTokens(n.text, semantic);
      } else if (n.type === "softbreak") {
        out += "\n";
      } else if (n.type === "hardbreak") {
        out += "<br />";
      } else if (n.type === "code") {
        out += "<code>" + escapeHtml(n.text) + "</code>";
      } else if (n.type === "pill") {
        out += renderPillHtml(n.id, options);
      } else if (n.type === "link") {
        const innerOpts = Object.assign({}, options, { semanticTokens: false });
        out +=
          '<a href="' + escapeHtml(n.url) + '" target="_blank" rel="noopener noreferrer">' +
          serializeInlineNodes(n.children, innerOpts) +
          "</a>";
      } else if (n.type === "strong") {
        out += "<strong>" + serializeInlineNodes(n.children, options) + "</strong>";
      } else if (n.type === "em") {
        out += "<em>" + serializeInlineNodes(n.children, options) + "</em>";
      } else if (n.type === "del") {
        out += "<del>" + serializeInlineNodes(n.children, options) + "</del>";
      }
    }
    return out;
  }

  function renderInlineMarkdown(raw, opts) {
    const nodes = parseInlineNodes(raw, opts);
    return serializeInlineNodes(nodes, opts);
  }

  /* ---- Typed Inline -> CodeShape Prose Token Pipeline ---- */

  function intersectMarks(a, b) {
    return {
      strong: Boolean(a.strong && b.strong),
      del: Boolean(a.del && b.del),
      em: Boolean(a.em && b.em)
    };
  }

  function flattenNodesToProseRuns(nodes, opts) {
    const runs = [];
    let currentRun = [];
    let currentPieces = [];

    const flushToken = function () {
      if (currentPieces.length === 0) return;
      currentRun.push(makeProseToken(currentPieces, opts));
      currentPieces = [];
    };

    const flushRun = function () {
      flushToken();
      if (currentRun.length > 0) {
        runs.push(currentRun);
        currentRun = [];
      }
    };

    const walk = function (list, marks) {
      for (let i = 0; i < list.length; i++) {
        const n = list[i];
        if (n.type === "strong") {
          walk(n.children, { strong: true, del: marks.del, em: marks.em });
        } else if (n.type === "del") {
          walk(n.children, { strong: marks.strong, del: true, em: marks.em });
        } else if (n.type === "em") {
          walk(n.children, { strong: marks.strong, del: marks.del, em: true });
        } else if (n.type === "softbreak") {
          flushToken();
        } else if (n.type === "hardbreak") {
          flushRun();
        } else if (n.type === "code") {
          currentPieces.push({
            kind: "code",
            text: n.text,
            visibleText: n.text,
            marks: marks
          });
        } else if (n.type === "pill") {
          currentPieces.push({
            kind: "pill",
            id: n.id,
            visibleText: resolvePillLabel(n.id, opts),
            marks: marks
          });
        } else if (n.type === "link") {
          currentPieces.push({
            kind: "link",
            url: n.url,
            children: n.children,
            visibleText: extractVisibleText(n.children, opts),
            marks: marks
          });
        } else if (n.type === "text") {
          // Split ONLY on breakable ASCII whitespace so nonbreaking whitespace (\u00a0) is preserved
          const parts = n.text.split(/([ \t\r\n\f\v]+)/);
          for (let p = 0; p < parts.length; p++) {
            const part = parts[p];
            if (!part) continue;
            if (/^[ \t\r\n\f\v]+$/.test(part)) {
              flushToken();
            } else {
              currentPieces.push({
                kind: "text",
                text: part,
                visibleText: part,
                marks: marks
              });
            }
          }
        }
      }
    };

    walk(nodes, { strong: false, del: false, em: false });
    flushRun();
    return runs;
  }

  function makeProseToken(pieces, opts) {
    let visibleText = "";
    let isPureText = true;
    for (let i = 0; i < pieces.length; i++) {
      const pc = pieces[i];
      visibleText += pc.visibleText;
      if (pc.kind !== "text") isPureText = false;
    }
    const first = pieces[0];
    const last = pieces[pieces.length - 1];
    return {
      pieces: pieces,
      visibleText: visibleText,
      visibleLen: measureVisibleWidth(visibleText),
      isPureText: isPureText,
      leadingText: first && first.kind === "text" ? first.text : "",
      trailingText: last && last.kind === "text" ? last.text : "",
      firstMarks: first ? first.marks : { strong: false, del: false, em: false },
      lastMarks: last ? last.marks : { strong: false, del: false, em: false }
    };
  }

  function measureTokensVisibleLen(tokens) {
    if (!tokens || tokens.length === 0) return 0;
    let total = 0;
    for (let i = 0; i < tokens.length; i++) {
      if (i > 0) total += 1;
      total += tokens[i].visibleLen;
    }
    return total;
  }

  function tokensVisibleText(tokens) {
    return tokens.map(function (t) { return t.visibleText; }).join(" ");
  }

  function serializeProseTokens(tokens, opts) {
    const options = opts || {};
    const semantic = Boolean(options.semanticTokens);
    const openStack = [];
    let out = "";

    const tagNameFor = function (key) {
      if (key === "strong") return "strong";
      if (key === "del") return "del";
      return "em";
    };

    const syncMarks = function (targetMarks) {
      // Find deepest index where current openStack stops matching targetMarks
      let keep = 0;
      const desiredOrder = ["strong", "del", "em"].filter(function (k) { return Boolean(targetMarks[k]); });
      while (keep < openStack.length && keep < desiredOrder.length && openStack[keep] === desiredOrder[keep]) {
        keep++;
      }
      while (openStack.length > keep) {
        const closed = openStack.pop();
        out += "</" + tagNameFor(closed) + ">";
      }
      while (openStack.length < desiredOrder.length) {
        const nextKey = desiredOrder[openStack.length];
        openStack.push(nextKey);
        out += "<" + tagNameFor(nextKey) + ">";
      }
    };

    for (let t = 0; t < tokens.length; t++) {
      const tok = tokens[t];
      if (t > 0) {
        const prevMarks = tokens[t - 1].lastMarks;
        const shared = intersectMarks(prevMarks, tok.firstMarks);
        syncMarks(shared);
        out += " ";
      }
      for (let p = 0; p < tok.pieces.length; p++) {
        const pc = tok.pieces[p];
        syncMarks(pc.marks);
        if (pc.kind === "text") {
          out += serializeTextWithSemanticTokens(pc.text, semantic);
        } else if (pc.kind === "code") {
          out += "<code>" + escapeHtml(pc.text) + "</code>";
        } else if (pc.kind === "pill") {
          out += renderPillHtml(pc.id, options);
        } else if (pc.kind === "link") {
          const innerOpts = Object.assign({}, options, { semanticTokens: false });
          out +=
            '<a href="' + escapeHtml(pc.url) + '" target="_blank" rel="noopener noreferrer">' +
            serializeInlineNodes(pc.children, innerOpts) +
            "</a>";
        }
      }
    }

    syncMarks({ strong: false, del: false, em: false });
    return out;
  }

  function csNormalizeWord(word) {
    const stripped = String(word || "")
      .replace(/^[^a-zA-Z0-9'\u2019]+/, "")
      .replace(/[^a-zA-Z0-9'\u2019]+$/, "")
      .replace(/\u2019/g, "'")
      .toLowerCase();
    return stripped || null;
  }

  function csEndsWithSentencePunctuation(word) {
    let slice = String(word || "");
    while (slice.length > 0) {
      const ch = slice[slice.length - 1];
      if (ch === '"' || ch === "'" || ch === ")" || ch === "]" || ch === "\u201d" || ch === "\u2019") {
        slice = slice.slice(0, -1);
      } else {
        break;
      }
    }
    if (!slice) return false;
    const last = slice[slice.length - 1];
    return last === "." || last === "!" || last === "?" || last === "…";
  }

  function csIsAbbreviationOrInitial(word) {
    if (!word || word.length < 2 || word[word.length - 1] !== ".") return false;
    const stem = word.slice(0, -1);
    if (stem.length === 1 && stem >= "A" && stem <= "Z") return true;
    return CS_ABBREVIATIONS.has(stem.toLowerCase());
  }

  function csStartsSentenceToken(word) {
    let slice = String(word || "");
    while (slice.length > 0) {
      const ch = slice[0];
      if (ch === '"' || ch === "'" || ch === "(" || ch === "[" || ch === "\u201c" || ch === "\u2018") {
        slice = slice.slice(1);
      } else {
        break;
      }
    }
    if (!slice) return false;
    const c = slice[0];
    return (c >= "A" && c <= "Z") || (c >= "0" && c <= "9");
  }

  function splitCodeShapeSentenceTokens(tokens) {
    const sentences = [];
    let current = [];
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      current.push(token);
      if (i + 1 >= tokens.length) continue;
      // Check trailing text piece so atomic links/code followed by "." still split cleanly
      if (!token.trailingText) continue;
      const next = tokens[i + 1];
      if (
        csEndsWithSentencePunctuation(token.trailingText) &&
        !(token.isPureText && csIsAbbreviationOrInitial(token.visibleText)) &&
        csStartsSentenceToken(next.visibleText)
      ) {
        sentences.push(current);
        current = [];
      }
    }
    if (current.length > 0) sentences.push(current);
    return sentences;
  }

  function splitParentheticalTokenChunks(sentenceTokens, opts) {
    // Locate balanced top-level (...) spans using pure-text leading "(" and trailing ")" tokens
    // while never splitting inside code spans, links, pills, or URLs.
    const pairs = [];
    const stack = [];
    for (let i = 0; i < sentenceTokens.length; i++) {
      const tok = sentenceTokens[i];
      if (tok.isPureText && tok.visibleText.includes("://")) continue;
      if (tok.leadingText && tok.leadingText.startsWith("(")) {
        // Count unmatched opening parens at start of token
        let openCount = 0;
        while (openCount < tok.leadingText.length && tok.leadingText[openCount] === "(") openCount++;
        for (let k = 0; k < openCount; k++) stack.push(i);
      }
      if (tok.trailingText && tok.trailingText.includes(")")) {
        const trimmedTrailing = tok.trailingText.replace(/[.,;:!?]+$/, "");
        let closeCount = 0;
        for (let idx = trimmedTrailing.length - 1; idx >= 0 && trimmedTrailing[idx] === ")"; idx--) {
          closeCount++;
        }
        for (let k = 0; k < closeCount && stack.length > 0; k++) {
          pairs.push({ start: stack.pop(), end: i });
        }
      }
    }

    if (pairs.length === 0) {
      return [{ tokens: sentenceTokens, isParenthetical: false }];
    }

    pairs.sort(function (a, b) { return a.start - b.start; });
    const outer = [];
    for (let p = 0; p < pairs.length; p++) {
      if (outer.length === 0 || pairs[p].start > outer[outer.length - 1].end) {
        outer.push(pairs[p]);
      }
    }

    const chunks = [];
    let last = 0;
    for (let p = 0; p < outer.length; p++) {
      const pair = outer[p];
      const parenTokens = sentenceTokens.slice(pair.start, pair.end + 1);
      const parenVisibleLen = measureTokensVisibleLen(parenTokens);
      const innerLen = Math.max(0, parenVisibleLen - 2);
      if (innerLen < CS_MIN_PARENTHETICAL_INNER_COLS) continue;

      const beforeTokens = sentenceTokens.slice(last, pair.start);
      const beforeCols = measureTokensVisibleLen(beforeTokens);
      // Require minimum visible prefix if non-empty so tiny prefixes don't dangle alone
      if (beforeTokens.length > 0 && beforeCols < CS_MIN_TRAILING_SEGMENT_COLS) continue;

      if (beforeTokens.length > 0) {
        chunks.push({ tokens: beforeTokens, isParenthetical: false });
      }
      chunks.push({ tokens: parenTokens, isParenthetical: true });
      last = pair.end + 1;
    }

    const tailTokens = sentenceTokens.slice(last);
    if (tailTokens.length > 0) {
      chunks.push({ tokens: tailTokens, isParenthetical: false });
    }
    return chunks.length > 0 ? chunks : [{ tokens: sentenceTokens, isParenthetical: false }];
  }

  function csClauseDepthAfterConnector(word, depth, prefixCols, remainingCols) {
    if (remainingCols < CS_MIN_REMAINING_COLS) return null;
    const rawCore = String(word || "")
      .replace(/^[^a-zA-Z0-9'\u2019]+/, "")
      .replace(/[^a-zA-Z0-9'\u2019]+$/, "");
    if (isAllCapsWord(rawCore)) return null;
    const norm = csNormalizeWord(word);
    if (!norm) return null;
    let trigger = null;
    if (CS_SUBORDINATING_WORDS.has(norm)) trigger = "subord";
    else if (CS_COORDINATING_WORDS.has(norm)) trigger = "coord";
    else if (CS_ADVERBIAL_WORDS.has(norm)) trigger = "adverb";
    else return null;
    const minPrefix = trigger === "coord" ? CS_MIN_COORD_PREFIX_COLS : CS_MIN_SUBORD_PREFIX_COLS;
    if (prefixCols < minPrefix) return null;
    return trigger === "subord" ? Math.min(depth + 1, CS_MAX_SUBORDINATE_DEPTH) : 1;
  }

  function csEndsWithClausePunctuation(text) {
    if (!text) return false;
    const last = text[text.length - 1];
    return last === "," || last === ";" || last === ":" || last === "—" || last === "–";
  }

  function splitCodeShapeClauseTokens(tokens) {
    const segments = [];
    let current = [];
    const totalCols = measureTokensVisibleLen(tokens);
    let currentCols = 0;
    let consumedCols = 0;
    let depth = 0;

    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      const remainingCols = Math.max(0, totalCols - consumedCols);
      if (current.length > 0 && token.isPureText) {
        const nextDepth = csClauseDepthAfterConnector(token.visibleText, depth, currentCols, remainingCols);
        if (nextDepth !== null) {
          segments.push({ tokens: current, depth: depth });
          current = [];
          depth = nextDepth;
          currentCols = 0;
        }
      }

      current.push(token);
      const tokenCols = token.visibleLen + (current.length > 1 ? 1 : 0);
      currentCols += tokenCols;
      consumedCols += token.visibleLen + (i > 0 ? 1 : 0);

      const afterCols = Math.max(0, totalCols - consumedCols);
      const isStandaloneDash = token.isPureText && (token.visibleText === "—" || token.visibleText === "–");
      const hasClausePunct = Boolean(token.trailingText && csEndsWithClausePunctuation(token.trailingText));
      const canBreakAfterPunct = (isStandaloneDash || hasClausePunct) &&
        currentCols >= CS_MIN_PUNCT_PREFIX_COLS &&
        afterCols >= CS_MIN_PUNCT_REMAINING_COLS;

      if (canBreakAfterPunct) {
        segments.push({ tokens: current, depth: depth });
        current = [];
        depth = Math.max(depth, 1);
        currentCols = 0;
      }
    }

    if (current.length > 0) {
      segments.push({ tokens: current, depth: depth });
    }

    for (let idx = segments.length - 1; idx > 0; idx--) {
      if (measureTokensVisibleLen(segments[idx].tokens) < CS_MIN_TRAILING_SEGMENT_COLS) {
        segments[idx - 1].tokens = segments[idx - 1].tokens.concat(segments[idx].tokens);
        segments.splice(idx, 1);
      }
    }
    return segments;
  }

  function shapeTokenRun(allTokens, layoutMode, opts) {
    if (!allTokens || allTokens.length === 0) return [];
    const mode = normalizeLayoutMode(layoutMode);
    const options = opts || {};
    const indent = usesCodeShapeIndent(mode);
    const sentences = splitCodeShapeSentenceTokens(allTokens);
    const lines = [];

    for (let s = 0; s < sentences.length; s++) {
      const sentenceTokens = sentences[s];
      const sentenceVisibleLen = measureTokensVisibleLen(sentenceTokens);
      if (sentenceVisibleLen <= CS_DEFAULT_TARGET_WIDTH) {
        lines.push({
          text: tokensVisibleText(sentenceTokens),
          tokens: sentenceTokens,
          visibleLen: sentenceVisibleLen,
          depth: 0,
          parenthetical: false,
          sentenceStart: true
        });
        continue;
      }

      const chunks = splitParentheticalTokenChunks(sentenceTokens, options);
      const sentenceLines = [];
      let firstSegment = true;
      let lastDepth = 0;

      for (let c = 0; c < chunks.length; c++) {
        const chunk = chunks[c];
        if (chunk.isParenthetical) {
          const depth = indent ? Math.min(lastDepth + 1, CS_MAX_SUBORDINATE_DEPTH) : 0;
          sentenceLines.push({
            text: tokensVisibleText(chunk.tokens),
            tokens: chunk.tokens,
            visibleLen: measureTokensVisibleLen(chunk.tokens),
            depth: depth,
            parenthetical: true,
            sentenceStart: firstSegment
          });
          firstSegment = false;
          continue;
        }
        const segments = splitCodeShapeClauseTokens(chunk.tokens);
        for (let k = 0; k < segments.length; k++) {
          const seg = segments[k];
          const depth = indent ? (firstSegment ? 0 : Math.max(1, seg.depth)) : 0;
          sentenceLines.push({
            text: tokensVisibleText(seg.tokens),
            tokens: seg.tokens,
            visibleLen: measureTokensVisibleLen(seg.tokens),
            depth: depth,
            parenthetical: false,
            sentenceStart: firstSegment
          });
          lastDepth = depth;
          firstSegment = false;
        }
      }

      // Cross-chunk trailing orphan merge so short tails (e.g. "OK.") never dangle alone
      for (let idx = sentenceLines.length - 1; idx > 0; idx--) {
        if (sentenceLines[idx].visibleLen < CS_MIN_TRAILING_SEGMENT_COLS) {
          const prev = sentenceLines[idx - 1];
          prev.tokens = prev.tokens.concat(sentenceLines[idx].tokens);
          prev.visibleLen = measureTokensVisibleLen(prev.tokens);
          prev.text = tokensVisibleText(prev.tokens);
          sentenceLines.splice(idx, 1);
        }
      }

      for (let k = 0; k < sentenceLines.length; k++) {
        lines.push(sentenceLines[k]);
      }
    }
    return lines;
  }

  function shapeInlineNodesToLines(nodes, layoutMode, opts) {
    const runs = flattenNodesToProseRuns(nodes, opts);
    const out = [];
    for (let r = 0; r < runs.length; r++) {
      const shaped = shapeTokenRun(runs[r], layoutMode, opts);
      for (let k = 0; k < shaped.length; k++) {
        out.push(shaped[k]);
      }
    }
    return out;
  }

  function shapeParagraphClauses(paragraph, layoutMode, opts) {
    const raw = String(paragraph == null ? "" : paragraph);
    if (isBlankLine(raw)) return [];
    const options = opts || {};
    const nodes = parseInlineNodes(raw, options);
    return shapeInlineNodesToLines(nodes, layoutMode, options);
  }

  function renderShapedInlineSegmentsHtml(pLines, layoutMode, inlineOpts) {
    const mode = normalizeLayoutMode(layoutMode);
    // Parse paragraph inlines ONCE across all reading modes so mode switches never alter Markdown parsing
    const nodes = parseParagraphInlineNodes(pLines, inlineOpts);
    if (mode === "plain") {
      return serializeInlineNodes(nodes, inlineOpts);
    }

    const shapedInlineOpts = Object.assign({}, inlineOpts || {}, {
      semanticTokens: mode === "codeshape"
    });
    const shaped = shapeInlineNodesToLines(nodes, mode, shapedInlineOpts);
    const lineHtmlParts = [];
    for (let k = 0; k < shaped.length; k++) {
      const seg = shaped[k];
      const cls = "cs-line cs-d" + seg.depth +
        (seg.parenthetical ? " cs-parenthetical" : "") +
        (seg.sentenceStart ? " cs-sent-start" : "");
      lineHtmlParts.push('<span class="' + cls + '">' + serializeProseTokens(seg.tokens, shapedInlineOpts) + "</span>");
    }
    return lineHtmlParts.join("\n");
  }

  function renderShapedParagraphHtml(pLines, layoutMode, inlineOpts) {
    const mode = normalizeLayoutMode(layoutMode);
    const inner = renderShapedInlineSegmentsHtml(pLines, mode, inlineOpts);
    if (mode === "plain") {
      return "<p>" + inner + "</p>";
    }
    return '<p class="cs-para cs-mode-' + escapeHtml(mode) + '">' + inner + "</p>";
  }

  function renderCodeBlockHtml(lang, codeText) {
    const cleanLang = String(lang || "").trim().toLowerCase();
    const isDiff = cleanLang === "diff" || cleanLang === "patch";
    let bodyHtml;
    if (isDiff) {
      const lines = codeText.split("\n");
      // Join with "" so block-level .code-diff-line spans inside <pre> do not double-space
      bodyHtml = lines.map(function (line) {
        const esc = escapeHtml(line);
        if (line.startsWith("+") && !line.startsWith("+++")) {
          return '<span class="code-diff-line diff-add">' + esc + "</span>";
        }
        if (line.startsWith("-") && !line.startsWith("---")) {
          return '<span class="code-diff-line diff-del">' + esc + "</span>";
        }
        if (line.startsWith("@@")) {
          return '<span class="code-diff-line diff-hunk">' + esc + "</span>";
        }
        return '<span class="code-diff-line">' + esc + "</span>";
      }).join("");
    } else {
      bodyHtml = escapeHtml(codeText);
    }
    return (
      '<div class="code-block">' +
        '<div class="code-block-header">' +
          "<span>" + escapeHtml(cleanLang || "text") + "</span>" +
          '<button type="button" class="code-copy-btn" data-action="copy-code">Copy</button>' +
        "</div>" +
        "<pre><code>" + bodyHtml + "</code></pre>" +
      "</div>"
    );
  }

  /* ---- Escape & Code-Span-Aware GFM Pipe Table Scanner ---- */
  function splitTableRowCells(row) {
    let s = String(row || "").trim();
    if (s.startsWith("|")) s = s.slice(1);
    // Strip trailing unescaped pipe only
    if (s.endsWith("|")) {
      let bs = 0;
      for (let k = s.length - 2; k >= 0 && s[k] === "\\"; k--) bs++;
      if (bs % 2 === 0) s = s.slice(0, -1);
    }
    const cells = [];
    let cur = "";
    let i = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === BACKTICK) {
        const closeEnd = findClosingBacktickRun(s, i);
        if (closeEnd > i) {
          cur += s.slice(i, closeEnd);
          i = closeEnd;
          continue;
        }
      }
      if (ch === "\\" && i + 1 < s.length && s[i + 1] === "|") {
        cur += "|";
        i += 2;
        continue;
      }
      if (ch === "|") {
        cells.push(cur.trim());
        cur = "";
        i++;
        continue;
      }
      cur += ch;
      i++;
    }
    cells.push(cur.trim());
    return cells;
  }

  function parseGfmTableAlignments(line) {
    if (!line) return null;
    const hasPipe = line.includes("|");
    if (!hasPipe && !/^[ \t]*:?-{3,}:?[ \t]*$/.test(line)) return null;
    const cells = splitTableRowCells(line);
    if (cells.length === 0) return null;
    const cellRe = hasPipe ? /^:?-{1,}:?$/ : /^:?-{3,}:?$/;
    const alignments = [];
    for (let i = 0; i < cells.length; i++) {
      const cell = cells[i];
      if (!cellRe.test(cell)) return null;
      const left = cell.startsWith(":");
      const right = cell.endsWith(":");
      if (left && right) alignments.push("center");
      else if (right) alignments.push("right");
      else if (left) alignments.push("left");
      else alignments.push(null);
    }
    return alignments;
  }

  function isGfmTableSeparatorRow(line) {
    return parseGfmTableAlignments(line) !== null;
  }

  function hasUnescapedPipe(line) {
    let i = 0;
    while (i < line.length) {
      if (line[i] === BACKTICK) {
        const closeEnd = findClosingBacktickRun(line, i);
        if (closeEnd > i) { i = closeEnd; continue; }
      }
      if (line[i] === "\\" && i + 1 < line.length) { i += 2; continue; }
      if (line[i] === "|") return true;
      i++;
    }
    return false;
  }

  function leadingIndentCols(line) {
    let cols = 0;
    for (let i = 0; i < line.length; i++) {
      if (line[i] === " ") cols += 1;
      else if (line[i] === "\t") cols += 4 - (cols % 4);
      else break;
    }
    return cols;
  }

  function stripIndentCols(line, maxCols) {
    let cols = 0;
    let i = 0;
    while (i < line.length && cols < maxCols) {
      if (line[i] === " ") {
        cols += 1;
        i++;
      } else if (line[i] === "\t") {
        const step = 4 - (cols % 4);
        if (cols + step > maxCols) {
          return " ".repeat((cols + step) - maxCols) + line.slice(i + 1);
        }
        cols += step;
        i++;
      } else {
        break;
      }
    }
    return line.slice(i);
  }

  function matchListItemStart(line) {
    const ulMatch = /^([ \t]*)([-*+])([ \t]+)(.*)$/.exec(line);
    if (ulMatch) {
      const indent = leadingIndentCols(ulMatch[1]);
      const gapCols = leadingIndentCols(ulMatch[3]);
      // CommonMark: 5+ spaces after list marker means 1 space belongs to marker and remainder is indented code
      if (gapCols >= 5 && ulMatch[4]) {
        const afterOne = stripIndentCols(ulMatch[3], 1);
        return {
          type: "ul",
          startNum: 1,
          indent: indent,
          contentIndent: indent + ulMatch[2].length + 1,
          content: afterOne + ulMatch[4]
        };
      }
      return {
        type: "ul",
        startNum: 1,
        indent: indent,
        contentIndent: indent + ulMatch[2].length + gapCols,
        content: ulMatch[4]
      };
    }
    const olMatch = /^([ \t]*)(\d+)\.([ \t]+)(.*)$/.exec(line);
    if (olMatch) {
      const indent = leadingIndentCols(olMatch[1]);
      const gapCols = leadingIndentCols(olMatch[3]);
      if (gapCols >= 5 && olMatch[4]) {
        const afterOne = stripIndentCols(olMatch[3], 1);
        return {
          type: "ol",
          startNum: Number(olMatch[2]),
          indent: indent,
          contentIndent: indent + olMatch[2].length + 1 + 1,
          content: afterOne + olMatch[4]
        };
      }
      return {
        type: "ol",
        startNum: Number(olMatch[2]),
        indent: indent,
        contentIndent: indent + olMatch[2].length + 1 + gapCols,
        content: olMatch[4]
      };
    }
    return null;
  }

  function isHorizontalRuleLine(line) {
    if (leadingIndentCols(line) >= 4) return false;
    return /^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$/.test(line);
  }

  function isBlockInterrupt(lines, idx) {
    const line = lines[idx];
    if (!line || isBlankLine(line)) return true;
    // Indented code blocks (4+ spaces) cannot interrupt a paragraph in CommonMark
    if (leadingIndentCols(line) >= 4) return false;
    const trimmed = line.replace(/^ {0,3}/, "");
    if (FENCE_LINE_RE.test(trimmed)) return true;
    if (/^#{1,6}[ \t]+/.test(trimmed)) return true;
    if (/^>/.test(trimmed)) return true;
    if (isHorizontalRuleLine(line)) return true;
    if (matchListItemStart(line)) return true;
    if (hasUnescapedPipe(line) && idx + 1 < lines.length && isGfmTableSeparatorRow(lines[idx + 1])) {
      return true;
    }
    return false;
  }

  function parseMarkdownBlocks(lines, layoutMode, inlineOpts) {
    const blocks = [];
    let sawBlankAfterBlock = false;
    let hadBlankBetweenBlocks = false;
    let i = 0;

    const pushBlock = function (blk) {
      if (sawBlankAfterBlock && blocks.length > 0) {
        hadBlankBetweenBlocks = true;
        sawBlankAfterBlock = false;
      }
      blocks.push(blk);
    };

    while (i < lines.length) {
      const line = lines[i];

      // Blank line
      if (isBlankLine(line)) {
        if (blocks.length > 0) sawBlankAfterBlock = true;
        i++;
        continue;
      }

      // Indented code block (4+ leading indent columns at a block boundary)
      if (leadingIndentCols(line) >= 4) {
        const codeLines = [];
        while (i < lines.length) {
          if (isBlankLine(lines[i])) {
            let peek = i;
            while (peek < lines.length && isBlankLine(lines[peek])) peek++;
            if (peek < lines.length && leadingIndentCols(lines[peek]) >= 4) {
              while (i < peek) {
                codeLines.push(stripIndentCols(lines[i], 4));
                i++;
              }
              continue;
            }
            break;
          }
          if (leadingIndentCols(lines[i]) >= 4) {
            codeLines.push(stripIndentCols(lines[i], 4));
            i++;
            continue;
          }
          break;
        }
        pushBlock({ type: "code", html: renderCodeBlockHtml("", codeLines.join("\n")) });
        continue;
      }

      const trimmedLead = line.replace(/^ {0,3}/, "");

      // Fenced code block
      const fenceMatch = trimmedLead.match(FENCE_OPEN_RE);
      if (fenceMatch) {
        const fenceChar = fenceMatch[1][0];
        const fenceLen = fenceMatch[1].length;
        const lang = fenceMatch[2].trim();
        const closeRe = new RegExp("^ {0,3}" + fenceChar + "{" + fenceLen + ",}[ \\t]*$");
        const codeLines = [];
        i++;
        while (i < lines.length) {
          if (closeRe.test(lines[i])) {
            i++;
            break;
          }
          codeLines.push(lines[i]);
          i++;
        }
        pushBlock({ type: "code", html: renderCodeBlockHtml(lang, codeLines.join("\n")) });
        continue;
      }

      // Standalone horizontal rule (must be at block boundary; setext H2 Title\n--- is handled in paragraph)
      if (isHorizontalRuleLine(line)) {
        pushBlock({ type: "hr", html: "<hr />" });
        i++;
        continue;
      }

      // ATX Heading H1-H6 (unsplit, inline-formatted without semantic word colors)
      const headingMatch = /^(#{1,6})[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$/.exec(trimmedLead);
      if (headingMatch) {
        const level = headingMatch[1].length;
        pushBlock({
          type: "heading",
          html: "<h" + level + ">" + renderInlineMarkdown(headingMatch[2].replace(/[ \t]+$/, ""), inlineOpts) + "</h" + level + ">"
        });
        i++;
        continue;
      }

      // Recursive blockquote
      if (/^>/.test(trimmedLead)) {
        const qLines = [];
        while (i < lines.length && /^ {0,3}>/.test(lines[i])) {
          qLines.push(lines[i].replace(/^ {0,3}> ?/, ""));
          i++;
        }
        const innerBlocks = parseMarkdownBlocks(qLines, layoutMode, inlineOpts);
        pushBlock({
          type: "blockquote",
          html: "<blockquote>" + innerBlocks.map(function (b) { return b.html; }).join("") + "</blockquote>"
        });
        continue;
      }

      // Escape & code-span-aware GFM pipe table with column alignment
      const tableAlignments = (hasUnescapedPipe(line) && i + 1 < lines.length)
        ? parseGfmTableAlignments(lines[i + 1])
        : null;
      if (tableAlignments) {
        const headers = splitTableRowCells(line);
        i += 2;
        const rows = [];
        while (i < lines.length && !isBlankLine(lines[i]) && hasUnescapedPipe(lines[i])) {
          rows.push(splitTableRowCells(lines[i]));
          i++;
        }
        let colCount = headers.length;
        for (let r = 0; r < rows.length; r++) {
          if (rows[r].length > colCount) colCount = rows[r].length;
        }
        const alignAttr = function (colIdx) {
          const a = tableAlignments[colIdx];
          if (a === "left" || a === "center" || a === "right") {
            return ' class="md-align-' + a + '"';
          }
          return "";
        };
        const theadCells = [];
        for (let c = 0; c < colCount; c++) {
          theadCells.push("<th" + alignAttr(c) + ">" + renderInlineMarkdown(headers[c] || "", inlineOpts) + "</th>");
        }
        const tbodyRows = rows.map(function (r) {
          const cells = [];
          for (let c = 0; c < colCount; c++) {
            cells.push("<td" + alignAttr(c) + ">" + renderInlineMarkdown(r[c] || "", inlineOpts) + "</td>");
          }
          return "<tr>" + cells.join("") + "</tr>";
        });
        pushBlock({
          type: "table",
          html: '<div class="md-table-wrap"><table class="md-table"><thead><tr>' +
            theadCells.join("") + "</tr></thead><tbody>" + tbodyRows.join("") + "</tbody></table></div>"
        });
        continue;
      }

      // Nested / ordered / unordered lists with tight vs loose spacing, task checkboxes, & indented code inside <li>
      const listStart = matchListItemStart(line);
      if (listStart) {
        const listType = listStart.type;
        const baseIndent = listStart.indent;
        const startNum = listStart.startNum;
        const rawItems = [];
        let isLoose = false;

        while (i < lines.length) {
          const itemStart = matchListItemStart(lines[i]);
          if (!itemStart || itemStart.type !== listType || itemStart.indent !== baseIndent) {
            break;
          }
          const itemLines = [itemStart.content];
          const minChildIndent = Math.max(baseIndent + 2, itemStart.contentIndent);
          i++;

          while (i < lines.length) {
            const cur = lines[i];
            if (isBlankLine(cur)) {
              // Look ahead past blank lines to see if indented continuation or next sibling follows
              let peek = i + 1;
              while (peek < lines.length && isBlankLine(lines[peek])) peek++;
              if (peek >= lines.length) break;
              const nextIndent = leadingIndentCols(lines[peek]);
              const nextItem = matchListItemStart(lines[peek]);
              if (nextIndent >= baseIndent + 2) {
                itemLines.push("");
                i++;
                continue;
              }
              if (nextItem && nextItem.type === listType && nextItem.indent === baseIndent) {
                isLoose = true;
                i = peek;
              }
              break;
            }

            const curIndent = leadingIndentCols(cur);
            const curItem = matchListItemStart(cur);
            if (curItem && curItem.indent <= baseIndent) {
              break;
            }
            if (curIndent >= baseIndent + 2) {
              itemLines.push(stripIndentCols(cur, Math.min(curIndent, minChildIndent)));
              i++;
              continue;
            }
            // Lazy continuation line directly attached to the item paragraph (not a new block)
            if (itemLines[itemLines.length - 1] !== "" && !isBlockInterrupt(lines, i)) {
              itemLines.push(cur.replace(/^[ \t]+/, ""));
              i++;
              continue;
            }
            break;
          }

          const childBlocks = parseMarkdownBlocks(itemLines, layoutMode, inlineOpts);
          if (childBlocks.hadBlankBetweenBlocks) {
            isLoose = true;
          }
          rawItems.push({ childBlocks: childBlocks });
        }

        const mode = normalizeLayoutMode(layoutMode);
        let hasTaskItems = false;
        const itemsHtml = rawItems.map(function (item) {
          const childBlocks = item.childBlocks;
          let taskCheckboxHtml = "";
          let isTaskItem = false;

          if (
            childBlocks.length > 0 &&
            childBlocks[0].type === "paragraph" &&
            childBlocks[0].pLines &&
            childBlocks[0].pLines.length > 0
          ) {
            const firstLine = childBlocks[0].pLines[0];
            const taskMatch = /^\[([ xX])\](?:[ \t]+|$)/.exec(firstLine);
            if (taskMatch) {
              isTaskItem = true;
              hasTaskItems = true;
              const checked = taskMatch[1].toLowerCase() === "x";
              taskCheckboxHtml = '<input type="checkbox" class="md-task-checkbox" disabled' + (checked ? " checked" : "") + " />";
              const updatedLines = childBlocks[0].pLines.slice();
              updatedLines[0] = firstLine.slice(taskMatch[0].length);
              childBlocks[0] = {
                type: "paragraph",
                pLines: updatedLines,
                html: renderShapedParagraphHtml(updatedLines, mode, inlineOpts)
              };
            }
          }

          const liClasses = [];
          if (!isLoose && mode !== "plain" && childBlocks.length > 0 && childBlocks[0].type === "paragraph") {
            liClasses.push("cs-li", "cs-mode-" + escapeHtml(mode));
          }
          if (isLoose) {
            liClasses.push("md-li-loose");
          }
          if (isTaskItem) {
            liClasses.push("md-task-item");
          }
          const liOpen = liClasses.length > 0 ? '<li class="' + liClasses.join(" ") + '">' : "<li>";

          if (!isLoose) {
            const innerParts = childBlocks.map(function (b) {
              if (b.type === "paragraph") {
                return renderShapedInlineSegmentsHtml(b.pLines, mode, inlineOpts);
              }
              return b.html;
            });
            return liOpen + taskCheckboxHtml + innerParts.join("") + "</li>";
          }

          return liOpen + taskCheckboxHtml + childBlocks.map(function (b) { return b.html; }).join("") + "</li>";
        });

        let openTag;
        if (listType === "ol") {
          openTag = startNum !== 1 ? '<ol start="' + escapeHtml(String(startNum)) + '">' : "<ol>";
        } else {
          openTag = hasTaskItems ? '<ul class="md-task-list">' : "<ul>";
        }
        pushBlock({
          type: "list",
          loose: isLoose,
          html: openTag + itemsHtml.join("") + "</" + listType + ">"
        });
        continue;
      }

      // Paragraph (or Setext H1/H2 when immediately followed by === / --- underline)
      const pLines = [];
      let setextLevel = 0;
      while (i < lines.length) {
        if (pLines.length > 0 && leadingIndentCols(lines[i]) < 4) {
          const setextMatch = /^ {0,3}(=+|-+)[ \t]*$/.exec(lines[i]);
          if (setextMatch) {
            setextLevel = setextMatch[1][0] === "=" ? 1 : 2;
            i++;
            break;
          }
        }
        if (pLines.length > 0 && isBlockInterrupt(lines, i)) {
          break;
        }
        pLines.push(lines[i]);
        i++;
      }

      if (setextLevel > 0) {
        const headingNodes = parseParagraphInlineNodes(pLines, inlineOpts);
        pushBlock({
          type: "heading",
          html: "<h" + setextLevel + ">" + serializeInlineNodes(headingNodes, inlineOpts) + "</h" + setextLevel + ">"
        });
      } else if (pLines.length > 0) {
        pushBlock({
          type: "paragraph",
          pLines: pLines,
          html: renderShapedParagraphHtml(pLines, layoutMode, inlineOpts)
        });
      } else {
        // Safety advance on unexpected non-consumed line
        pushBlock({
          type: "paragraph",
          pLines: [lines[i]],
          html: renderShapedParagraphHtml([lines[i]], layoutMode, inlineOpts)
        });
        i++;
      }
    }

    blocks.hadBlankBetweenBlocks = hadBlankBetweenBlocks;
    return blocks;
  }

  function renderMarkdownBlocks(source, opts) {
    const text = String(source == null ? "" : source).replace(/\r\n/g, "\n");
    if (isBlankLine(text)) return [];
    const options = opts || {};
    const layoutMode = options.layoutMode ? normalizeLayoutMode(options.layoutMode) : "plain";
    const inlineOpts = {
      resolveDelegationLabel: options.resolveDelegationLabel,
      allowBareDelegationIds: options.allowBareDelegationIds
    };
    return parseMarkdownBlocks(text.split("\n"), layoutMode, inlineOpts);
  }

  function renderMarkdown(source, opts) {
    const blocks = renderMarkdownBlocks(source, opts);
    if (blocks.length === 0) return "";
    return blocks.map(function (b) { return b.html; }).join("");
  }

  function createBlockElementFromHtml(html, docObj) {
    const tmp = docObj.createElement("div");
    tmp.innerHTML = html;
    if (tmp.children && tmp.children.length === 1) {
      return tmp.firstElementChild || tmp.children[0];
    }
    tmp.className = "md-block";
    return tmp;
  }

  function patchStreamingMarkdownContainer(container, source, opts, docObj) {
    if (!container) return;
    const targetDoc = docObj || container.ownerDocument;
    if (!targetDoc) return;
    const raw = String(source == null ? "" : source);
    const options = opts || {};
    const mode = options.layoutMode ? normalizeLayoutMode(options.layoutMode) : "plain";

    // Compare cached source + layoutMode (never browser-normalized innerHTML)
    if (
      container._streamSource === raw &&
      container._streamLayoutMode === mode &&
      !raw.includes("dlg_")
    ) {
      return;
    }

    const nextBlocks = renderMarkdownBlocks(raw, options);
    const prevBlocks = Array.isArray(container._streamBlocks) ? container._streamBlocks : [];

    let prefixLen = 0;
    const maxPrefix = Math.min(prevBlocks.length, nextBlocks.length);
    while (
      prefixLen < maxPrefix &&
      prevBlocks[prefixLen].html === nextBlocks[prefixLen].html &&
      prevBlocks[prefixLen].el &&
      prevBlocks[prefixLen].el.parentNode === container
    ) {
      prefixLen++;
    }

    if (
      prefixLen === prevBlocks.length &&
      prefixLen === nextBlocks.length &&
      container.children.length === prefixLen
    ) {
      container._streamSource = raw;
      container._streamLayoutMode = mode;
      return;
    }

    while (container.children.length > prefixLen) {
      const lastChild = container.children[container.children.length - 1];
      if (lastChild && typeof lastChild.remove === "function") {
        lastChild.remove();
      } else if (lastChild && typeof container.removeChild === "function") {
        container.removeChild(lastChild);
      } else {
        break;
      }
    }

    const updatedBlocks = prevBlocks.slice(0, prefixLen);
    for (let k = prefixLen; k < nextBlocks.length; k++) {
      const html = nextBlocks[k].html;
      const el = createBlockElementFromHtml(html, targetDoc);
      container.appendChild(el);
      updatedBlocks.push({ html: html, el: el });
    }

    container._streamSource = raw;
    container._streamLayoutMode = mode;
    container._streamBlocks = updatedBlocks;
  }

  function formatToolReasoningBodyHtml(card, fallbackCmd, opts) {
    const options = opts || {};
    const rawReasoning = String((card && card.reasoning) || "").replace(/\r\n/g, "\n").trim();
    const depth = Number(card && card.depth) || 0;
    const toolReasoningMode = normalizeToolReasoningMode(options.toolReasoningMode);
    const toolReasoningLines = Number(options.toolReasoningLines) || 0;
    const inlineOpts = {
      resolveDelegationLabel: options.resolveDelegationLabel,
      semanticTokens: false
    };

    if (!rawReasoning) {
      return {
        hasReasoning: false,
        html: '<span class="tool-command-fallback">' + escapeHtml(fallbackCmd) + "</span>"
      };
    }

    const normalized = normalizeReasoningLead(rawReasoning);
    const isCodemode = String((card && card.tool_name) || "") === "codemode";
    const lineCap = (!isCodemode && toolReasoningLines > 0) ? toolReasoningLines : null;
    const explicitLines = normalized.split(/\n+/).map(function (ln) {
      return ln.replace(/^[ \t]+|[ \t]+$/g, "");
    }).filter(Boolean);

    if (depth === 0 && toolReasoningMode === "codeshape") {
      // Preserve explicit line/block boundaries before shaping, then apply line cap to displayed rows
      const displayedRows = [];
      for (let i = 0; i < explicitLines.length; i++) {
        const shaped = shapeParagraphClauses(explicitLines[i], "codeshape", inlineOpts);
        for (let k = 0; k < shaped.length; k++) {
          displayedRows.push(shaped[k]);
        }
      }
      if (displayedRows.length > 0) {
        const truncated = lineCap != null && displayedRows.length > lineCap;
        const parts = displayedRows.map(function (seg, idx) {
          const overflow = truncated && idx >= lineCap;
          const isLastVisible = truncated && idx === lineCap - 1;
          const cls = "cs-line cs-d" + seg.depth +
            (seg.parenthetical ? " cs-parenthetical" : "") +
            (overflow ? " tool-line-overflow" : "");
          return (
            '<span class="' + cls + '">' +
              serializeProseTokens(seg.tokens, inlineOpts) +
              (isLastVisible ? '<span class="tool-line-ellipsis" aria-hidden="true">…</span>' : "") +
            "</span>"
          );
        });
        return {
          hasReasoning: true,
          html: '<span class="tool-reasoning-inline tool-reasoning-codeshape">' + parts.join("\n") + "</span>"
        };
      }
    }

    // Compact mode (or nested tool card): preserve explicit lines and apply line cap against displayed rows
    const truncated = lineCap != null && explicitLines.length > lineCap;
    const inlineHtml = explicitLines.length > 1
      ? explicitLines.map(function (ln, idx) {
          const overflow = truncated && idx >= lineCap;
          const isLastVisible = truncated && idx === lineCap - 1;
          const cls = "tool-reasoning-line" + (overflow ? " tool-line-overflow" : "");
          return (
            '<span class="' + cls + '">' +
              renderInlineMarkdown(ln, inlineOpts) +
              (isLastVisible ? '<span class="tool-line-ellipsis" aria-hidden="true">…</span>' : "") +
            "</span>"
          );
        }).join("\n")
      : renderInlineMarkdown(explicitLines[0] || normalized, inlineOpts);

    return {
      hasReasoning: true,
      html: '<span class="tool-reasoning-inline">' + inlineHtml + "</span>"
    };
  }

  /* =====================================================================
   * WORK PROJECTION NORMALIZATION
   * Supports both native control_socket.zig { counts, jobs } and
   * pre-bucketed { needs_you, active, waiting, recent, wakes }.
   * ===================================================================== */
  function extractJobNumericId(job) {
    if (!job || typeof job !== "object") return -1;
    if (typeof job.numeric_id === "number" && Number.isFinite(job.numeric_id)) {
      return job.numeric_id;
    }
    const handle = typeof job.handle === "string" ? job.handle.trim() : "";
    const handleMatch = /^#?(\d+)$/.exec(handle);
    if (handleMatch) return Number(handleMatch[1]);
    const id = typeof job.id === "string" ? job.id.trim() : "";
    const idMatch = /(?:^|_)(\d+)$/.exec(id);
    if (idMatch) return Number(idMatch[1]);
    return -1;
  }

  function extractJobRecencyMs(job) {
    if (!job || typeof job !== "object") return 0;
    const fields = ["updated_at_ms", "completed_at_ms", "finished_at_ms", "created_at_ms", "timestamp_ms"];
    for (let i = 0; i < fields.length; i += 1) {
      const value = job[fields[i]];
      if (typeof value === "number" && Number.isFinite(value) && value > 0) {
        return value;
      }
    }
    return 0;
  }

  function compareJobsNewestFirst(a, b) {
    const tsA = extractJobRecencyMs(a);
    const tsB = extractJobRecencyMs(b);
    const hasTsA = tsA > 0 ? 1 : 0;
    const hasTsB = tsB > 0 ? 1 : 0;
    if (hasTsB !== hasTsA) {
      return hasTsB - hasTsA;
    }
    if (tsB !== tsA) {
      return tsB - tsA;
    }

    const idA = extractJobNumericId(a);
    const idB = extractJobNumericId(b);
    if (idB !== idA) {
      return idB - idA;
    }

    const strA = String((a && a.id) || "");
    const strB = String((b && b.id) || "");
    if (strA === strB) return 0;
    return strB < strA ? -1 : 1;
  }

  function activeStateSortRank(job) {
    const st = (job && (job.state || job.own_state)) || "";
    switch (st) {
      case "running": return 0;
      case "queued": return 1;
      case "contact_lost": return 2;
      case "paused": return 3;
      default: return 4;
    }
  }

  function compareActiveJobs(a, b) {
    const rankDiff = activeStateSortRank(a) - activeStateSortRank(b);
    if (rankDiff !== 0) return rankDiff;
    return compareJobsNewestFirst(a, b);
  }

  function normalizeWork(raw) {
    const empty = {
      counts: {
        outstanding: 0,
        scheduled: 0,
        needs_you: 0,
        ready: 0,
        running: 0,
        waiting: 0,
        queued: 0,
        paused: 0,
        contact_lost: 0,
        failed: 0
      },
      jobs: [],
      needs_you: [],
      active: [],
      waiting: [],
      recent: [],
      wakes: []
    };
    if (!raw || typeof raw !== "object") return empty;

    const src = raw.work && typeof raw.work === "object" ? raw.work : raw;
    const allJobsMap = new Map();

    const addJob = function (job) {
      if (!job || typeof job !== "object" || !job.id) return;
      const existing = allJobsMap.get(job.id);
      allJobsMap.set(job.id, existing ? Object.assign({}, existing, job) : Object.assign({}, job));
    };

    if (Array.isArray(src.jobs)) src.jobs.forEach(addJob);
    if (Array.isArray(src.needs_you)) src.needs_you.forEach(addJob);
    if (Array.isArray(src.active)) src.active.forEach(addJob);
    if (Array.isArray(src.waiting)) src.waiting.forEach(addJob);
    if (Array.isArray(src.recent)) src.recent.forEach(addJob);

    const jobs = Array.from(allJobsMap.values());
    const wakes = Array.isArray(src.wakes) ? src.wakes.slice() : [];

    const needs_you = [];
    const active = [];
    const waiting = [];
    const recent = [];

    for (const job of jobs) {
      const st = job.state || job.own_state || "queued";
      if (st === "needs_you") {
        needs_you.push(job);
      } else if (st === "running" || st === "queued" || st === "paused" || st === "contact_lost") {
        active.push(job);
      } else if (st === "waiting" || st === "scheduled") {
        waiting.push(job);
      } else {
        recent.push(job);
      }
    }

    // Include explicit wakes that aren't already in waiting
    for (const wake of wakes) {
      if (wake && wake.id && !allJobsMap.has(wake.id)) {
        waiting.push(Object.assign({ state: "scheduled", is_wake: true }, wake));
      }
    }

    needs_you.sort(compareJobsNewestFirst);
    active.sort(compareActiveJobs);
    waiting.sort(compareJobsNewestFirst);
    recent.sort(compareJobsNewestFirst);

    const counts = Object.assign({}, empty.counts, src.counts || {});
    if (!src.counts) {
      counts.needs_you = needs_you.length;
      counts.running = active.filter(function (j) { return j.state === "running"; }).length;
      counts.queued = active.filter(function (j) { return j.state === "queued"; }).length;
      counts.waiting = waiting.filter(function (j) { return j.state === "waiting"; }).length;
      counts.scheduled = waiting.filter(function (j) { return j.state === "scheduled"; }).length;
      counts.ready = recent.filter(function (j) { return j.state === "ready"; }).length;
      counts.failed = recent.filter(function (j) { return j.state === "failed"; }).length;
      counts.outstanding = needs_you.length + active.length + waiting.length + counts.ready + counts.failed;
    }

    return {
      counts: counts,
      jobs: jobs,
      needs_you: needs_you,
      active: active,
      waiting: waiting,
      recent: recent,
      wakes: wakes
    };
  }

  function normalizeDelegationDetail(raw) {
    if (!raw || typeof raw !== "object") return raw;
    const out = Object.assign({}, raw);
    if (out.guard && typeof out.guard === "object") {
      if (out.guard.rev != null) out.rev = out.guard.rev;
      if (out.guard.decision_seq != null) out.decision_seq = out.guard.decision_seq;
      if (out.guard.disposition_seq != null) out.disposition_seq = out.guard.disposition_seq;
      if (typeof out.guard.state === "string" && !out.state) out.state = out.guard.state;
    }
    if (out.question && typeof out.question === "object") {
      if (typeof out.question.prompt === "string" && out.question.prompt) {
        out.blocker = out.question.prompt;
        out.blocker_text = out.question.prompt;
      }
      if (Array.isArray(out.question.choices)) {
        out.question_choices = out.question.choices;
      }
    }
    if (typeof out.branch === "string" && out.branch && !out.branch_name) {
      out.branch_name = out.branch;
    }
    if (!out.cwd && typeof out.place === "string" && out.place) {
      out.cwd = out.place;
    }
    return out;
  }

  /* =====================================================================
   * STATE STORE & PURE RECONCILIATION ENGINE
   * ===================================================================== */
  function createStore(clientId) {
    return {
      clientId: clientId || generateId("web"),
      seq: 0,
      daemon: null,
      model: "",
      effort: "",
      daemonLayoutMode: "codeshape",
      layoutOverride: null,
      layoutMode: "codeshape",
      toolReasoningMode: "compact",
      toolReasoningLines: null,
      connection: "disconnected",
      daemonRestarting: false,
      reconnectAttempt: 0,
      lastPongAt: 0,
      turn: {
        busy: false,
        phase: "idle",
        streaming_text: "",
        streaming_reasoning: ""
      },
      entries: [],
      entryById: new Map(),
      pendingSubmissions: new Map(),
      failedSubmissions: [],
      work: normalizeWork(null),
      draft: {
        text: "",
        cursor: 0,
        rev: 0,
        server_text: "",
        server_rev: 0,
        origin_client_id: "",
        dirty: false,
        inflight: null,
        conflict: false
      },
      deepen: {
        available: false,
        running: false,
        activity: "",
        tool_count: 0,
        can_undo: false,
        draft_rev: 0,
        origin_client_id: ""
      },
      activeThread: { type: "assistant", id: "assistant" },
      delegationDetails: new Map(),
      delegationLoading: new Set(),
      approvalNotes: new Map(),
      reviewNotes: [],
      pendingAttachments: [],
      openDisclosures: new Set()
    };
  }

  function normalizeLayoutOverride(raw) {
    if (raw == null) return null;
    const val = String(raw).trim().toLowerCase();
    if (!val || val === "follow" || val === "daemon" || val === "auto") return null;
    if (val === "plain" || val === "calm" || val === "codeshape") return val;
    return null;
  }

  function getEffectiveLayoutMode(store) {
    if (!store) return "codeshape";
    return store.layoutOverride || store.daemonLayoutMode || "codeshape";
  }

  function setLayoutOverride(store, choice) {
    if (!store) return "codeshape";
    store.layoutOverride = normalizeLayoutOverride(choice);
    store.layoutMode = getEffectiveLayoutMode(store);
    return store.layoutMode;
  }

  function setLocalDraft(store, text, cursor) {
    if (!store || !store.draft) return;
    const nextText = String(text == null ? "" : text);
    const nextCursor = typeof cursor === "number" && cursor >= 0
      ? Math.min(cursor, nextText.length)
      : nextText.length;
    store.draft.text = nextText;
    store.draft.cursor = nextCursor;
    store.draft.dirty = (nextText !== store.draft.server_text) || Boolean(store.draft.conflict);
  }

  function markDraftSent(store, text, cursor) {
    if (!store || !store.draft) return null;
    const sentText = String(text == null ? store.draft.text : text);
    const sentCursor = typeof cursor === "number" && cursor >= 0
      ? Math.min(cursor, sentText.length)
      : Math.min(store.draft.cursor, sentText.length);
    store.draft.inflight = {
      text: sentText,
      cursor: sentCursor,
      base_rev: store.draft.rev
    };
    return store.draft.inflight;
  }

  function approvalRevisionKey(job) {
    if (!job || typeof job !== "object") return ":";
    const effRev = (job.guard && job.guard.rev != null) ? job.guard.rev : job.rev;
    const effSeq = (job.guard && job.guard.decision_seq != null) ? job.guard.decision_seq : job.decision_seq;
    return String(effRev != null ? effRev : "") + ":" + String(effSeq != null ? effSeq : "");
  }

  function setApprovalNoteDraft(store, delegationId, revKey, text) {
    if (!store || !store.approvalNotes || !delegationId) return;
    const val = String(text == null ? "" : text);
    const key = String(revKey == null ? ":" : revKey);
    if (!val) {
      store.approvalNotes.delete(delegationId);
      return;
    }
    const existing = store.approvalNotes.get(delegationId);
    // Preserve original revision key while editing so a mid-typing revision bump keeps warning visible
    const trackedRevKey = (existing && existing.text && existing.revKey) ? existing.revKey : key;
    store.approvalNotes.set(delegationId, {
      text: val,
      revKey: trackedRevKey
    });
  }

  function getApprovalNoteDraft(store, delegationId, currentRevKey) {
    if (!store || !store.approvalNotes || !delegationId) {
      return { text: "", revChanged: false, storedRevKey: "" };
    }
    const rec = store.approvalNotes.get(delegationId);
    if (!rec || !rec.text) {
      return { text: "", revChanged: false, storedRevKey: "" };
    }
    const curKey = String(currentRevKey == null ? ":" : currentRevKey);
    const revChanged = Boolean(rec.revKey && curKey && rec.revKey !== curKey);
    return {
      text: rec.text,
      revChanged: revChanged,
      storedRevKey: rec.revKey
    };
  }

  function clearApprovalNoteDraft(store, delegationId) {
    if (!store || !store.approvalNotes || !delegationId) return;
    store.approvalNotes.delete(delegationId);
  }

  function isSystemHandoffPayloadText(rawText) {
    const trimmed = String(rawText || "").trim();
    if (!trimmed) return false;
    if (/^(?:[⋔↳]\s*)?Handoff sent\s*·/i.test(trimmed)) return true;
    if (/^\[SCHEDULED WAKE\b/i.test(trimmed)) return true;
    if (/^Untrusted scheduled wake data\b/i.test(trimmed)) return true;
    if (/^<scheduler-data>/i.test(trimmed)) return true;
    if (/^A background worker (?:is ready|failed)\.\s+Consider its /i.test(trimmed)) return true;
    if (/^\{\s*"(?:kind|type)"\s*:\s*"(?:delegation_ready|delegation_failed|scheduled_wake|handoff)"/i.test(trimmed)) {
      return true;
    }
    return false;
  }

  function formatSystemEventText(rawText) {
    const trimmed = String(rawText || "").trim();
    if (!trimmed) return "";

    // Summarize raw structured worker/wake handoff payloads if any arrive as text
    if (
      /^\[SCHEDULED WAKE\b/i.test(trimmed) ||
      /^Untrusted scheduled wake data\b/i.test(trimmed) ||
      /^<scheduler-data>/i.test(trimmed) ||
      /^A background worker (?:is ready|failed)\.\s+Consider its /i.test(trimmed) ||
      /^\{\s*"(?:kind|type)"\s*:\s*"(?:delegation_ready|delegation_failed|scheduled_wake|handoff)"/i.test(trimmed)
    ) {
      let parsed = null;
      const jsonStart = trimmed.indexOf("{");
      if (jsonStart >= 0) {
        const jsonEnd = trimmed.lastIndexOf("}");
        if (jsonEnd > jsonStart) {
          try {
            parsed = JSON.parse(trimmed.slice(jsonStart, jsonEnd + 1));
          } catch (_) {
            parsed = null;
          }
        }
      }
      if (parsed && typeof parsed === "object") {
        const kind = String(parsed.kind || parsed.type || "");
        const id = typeof parsed.id === "string"
          ? parsed.id
          : (typeof parsed.delegation_id === "string" ? parsed.delegation_id : "");
        const title = typeof parsed.title === "string" ? parsed.title.trim() : "";
        let label = "Worker handoff";
        if (kind === "delegation_failed") label = "Worker failed";
        else if (kind === "delegation_ready") label = "Worker ready";
        else if (kind === "scheduled_wake") label = "Scheduled wake";
        const parts = [label];
        if (id && VALID_DELEGATION_ID_RE.test(id)) parts.push("[[delegation:" + id + "]]");
        if (title) parts.push(title);
        return parts.join(" · ");
      }
      if (/^A background worker failed\./i.test(trimmed)) return "Worker failed handoff";
      if (/^A background worker is ready\./i.test(trimmed)) return "Worker ready handoff";
      return "Scheduled wake";
    }

    // Strip redundant leading TUI prompt/handoff glyphs when rendered inside a system event pill.
    // Bare dlg_N linkification is handled safely inside ordinary text nodes by parseInlineNodes().
    return trimmed.replace(/^[⋔↳]\s+/, "");
  }

  function normalizeEntryRole(role, text, attachments, entryMeta) {
    const meta = entryMeta && typeof entryMeta === "object" ? entryMeta : null;
    const eventKind = meta ? String(meta.event_kind || meta.kind || "").toLowerCase() : "";
    const origin = meta ? String(meta.origin || meta.source || "").toLowerCase() : "";

    if (eventKind === "delegation_queued") return "delegation_queued";
    if (eventKind === "handoff_sent" || eventKind === "scheduled_wake" || eventKind === "worker_handoff") {
      return "handoff_sent";
    }
    if (origin === "system" || origin === "scheduler" || origin === "daemon") {
      if (role === "delegation_queued") return "delegation_queued";
      if (role === "turn_summary") return "turn_summary";
      if (role === "notice") return "notice";
      return "handoff_sent";
    }

    switch (role) {
      case "user":
      case "user_prose": {
        const hasAttachments = Array.isArray(attachments) && attachments.length > 0;
        const isLegacyReplay = Boolean(meta && (meta.legacy === true || meta.legacy_replay === true));
        const hasSubmissionId = Boolean(meta && meta.submission_id);
        if (isLegacyReplay && !hasSubmissionId && origin !== "user" && !hasAttachments && isSystemHandoffPayloadText(text)) {
          return "handoff_sent";
        }
        return "user";
      }
      case "assistant":
      case "assistant_prose":
        return "assistant";
      case "reasoning":
      case "assistant_reasoning":
        return "reasoning";
      case "tool":
      case "tool_card":
        return "tool";
      case "turn_summary":
        return "turn_summary";
      case "handoff_sent":
        return "handoff_sent";
      case "delegation_queued":
        return "delegation_queued";
      default:
        return "notice";
    }
  }

  function applyServerEvent(store, msg, opts) {
    if (!msg || typeof msg !== "object") return { changed: [] };
    const options = opts || {};
    const changed = [];

    if (typeof msg.seq === "number" && msg.seq > store.seq) {
      store.seq = msg.seq;
    }

    const type = msg.type;

    // Handle direct RPC response to draft_update (accepted/rejected optimistic concurrency ack)
    if (!type && msg.op === "draft_update") {
      const res = applyDraftAck(store, msg);
      if (res.applied) changed.push("draft");
      if (res.conflict) changed.push("draft_conflict");
      return {
        changed: changed,
        draftApplied: res.applied,
        draftAccepted: Boolean(msg.accepted),
        draftConflict: res.conflict || null
      };
    }

    if (type === "daemon_restarting") {
      store.daemonRestarting = true;
      if (store.draft.text && store.draft.text.length > 0) {
        store.draft.dirty = true;
      }
      changed.push("daemon_restarting");
      return { changed: changed, reason: msg.reason || "upgrade" };
    }

    if (type === "snapshot") {
      const prevDaemon = store.daemon;
      const nextDaemon = msg.daemon || null;
      const daemonChanged = Boolean(
        options.isReconnect &&
        prevDaemon &&
        nextDaemon &&
        ((prevDaemon.epoch && nextDaemon.epoch && prevDaemon.epoch !== nextDaemon.epoch) ||
          (prevDaemon.pid && nextDaemon.pid && prevDaemon.pid !== nextDaemon.pid))
      );
      store.daemon = nextDaemon;
      store.daemonRestarting = false;
      if (typeof msg.seq === "number") {
        store.seq = msg.seq;
      }
      if (daemonChanged) {
        store.draft.rev = 0;
        store.draft.server_rev = 0;
        store.draft.server_text = "";
        store.draft.conflict = false;
      }
      if (typeof msg.model === "string") store.model = msg.model;
      if (typeof msg.effort === "string") store.effort = msg.effort;
      if (typeof msg.layout_mode === "string") {
        store.daemonLayoutMode = normalizeLayoutMode(msg.layout_mode);
        store.layoutMode = getEffectiveLayoutMode(store);
      }
      if (typeof msg.tool_reasoning_mode === "string") {
        store.toolReasoningMode = normalizeToolReasoningMode(msg.tool_reasoning_mode);
      }
      if ("tool_reasoning_lines" in msg) {
        const parsedLines = Number(msg.tool_reasoning_lines);
        store.toolReasoningLines = (msg.tool_reasoning_lines != null && Number.isFinite(parsedLines) && parsedLines > 0)
          ? Math.floor(parsedLines)
          : null;
      } else if (typeof msg.tool_reasoning_mode === "string") {
        store.toolReasoningLines = null;
      }

      const t = msg.turn || {};
      store.turn.busy = Boolean(t.busy);
      store.turn.phase = typeof t.phase === "string" ? t.phase : (store.turn.busy ? "working" : "idle");
      store.turn.streaming_text = typeof t.streaming_text === "string" ? t.streaming_text : "";
      store.turn.streaming_reasoning = typeof t.streaming_reasoning === "string" ? t.streaming_reasoning : "";

      const serverEntries = Array.isArray(msg.entries) ? msg.entries : [];
      const seenSubmissionIds = new Set();
      store.entries = [];
      store.entryById.clear();

      for (const raw of serverEntries) {
        if (!raw || typeof raw !== "object") continue;
        const entry = Object.assign({}, raw, {
          role: normalizeEntryRole(raw.role, raw.text, raw.attachments, raw)
        });
        if (entry.submission_id) seenSubmissionIds.add(entry.submission_id);
        store.entries.push(entry);
        if (entry.id != null) store.entryById.set(entry.id, entry);
      }

      // Also drop any previously unknown/failed submissions that actually arrived in the authoritative snapshot
      if (seenSubmissionIds.size > 0 && store.failedSubmissions.length > 0) {
        store.failedSubmissions = store.failedSubmissions.filter(function (f) {
          return !seenSubmissionIds.has(f.submission_id);
        });
      }

      const lostAckSubmissions = [];
      for (const [sid, pending] of Array.from(store.pendingSubmissions.entries())) {
        if (seenSubmissionIds.has(sid)) {
          // Authoritative snapshot contains this submission_id -> treat as confirmed even if submit_ack was lost
          store.pendingSubmissions.delete(sid);
        } else if (options.isReconnect) {
          // Unmatched pending send after reconnect -> recoverable "delivery unknown" with idempotent retry ID
          store.pendingSubmissions.delete(sid);
          const alreadyListed = store.failedSubmissions.some(function (f) {
            return f.submission_id === sid;
          });
          if (!alreadyListed) {
            const unknownRec = {
              submission_id: sid,
              text: pending.text,
              attachments: Array.isArray(pending.attachments) ? pending.attachments.slice() : [],
              code: "delivery_unknown",
              status: "delivery_unknown",
              message: "Delivery unknown after reconnect — retry safely"
            };
            store.failedSubmissions.push(unknownRec);
            lostAckSubmissions.push(unknownRec);
          }
        } else {
          store.entries.push({
            id: pending.local_id,
            role: "user",
            text: pending.text,
            attachments: pending.attachments && pending.attachments.length ? pending.attachments : undefined,
            ts_ms: pending.ts_ms,
            submission_id: sid,
            pending: true
          });
        }
      }

      store.work = normalizeWork(msg.work);

      let draftNeedsFlush = false;
      let draftConflict = null;
      if (msg.draft && typeof msg.draft === "object") {
        const res = applyDraftEvent(store, msg.draft, true, Boolean(options.isReconnect), daemonChanged);
        if (res.applied) changed.push("draft");
        if (res.needsFlush) draftNeedsFlush = true;
        if (res.conflict) {
          draftConflict = res.conflict;
          changed.push("draft_conflict");
        }
      } else if (options.isReconnect && store.draft.dirty) {
        draftNeedsFlush = true;
      }

      if (msg.deepen && typeof msg.deepen === "object") {
        applyDeepenEvent(store, msg.deepen);
      }

      changed.push("snapshot", "entries", "turn", "work", "deepen", "meta", "layout_meta");
      return {
        changed: changed,
        daemonChanged: daemonChanged,
        draftNeedsFlush: draftNeedsFlush,
        draftConflict: draftConflict,
        lostAckSubmissions: lostAckSubmissions
      };
    }

    if (type === "entry_append") {
      const raw = msg.entry && typeof msg.entry === "object" ? msg.entry : msg;
      const role = normalizeEntryRole(raw.role, raw.text, raw.attachments, raw);
      const entry = Object.assign({}, raw, { role: role });

      if (entry.id != null && store.entryById.has(entry.id)) {
        return { changed: [] };
      }

      // Reconcile pending submissions by submission_id regardless of visual role
      if (entry.submission_id && store.pendingSubmissions.has(entry.submission_id)) {
        const pending = store.pendingSubmissions.get(entry.submission_id);
        const idx = store.entries.findIndex(function (e) {
          return e.submission_id === entry.submission_id || e.id === pending.local_id;
        });
        if (idx >= 0) {
          store.entries[idx] = entry;
        } else {
          store.entries.push(entry);
        }
        if (entry.id != null) store.entryById.set(entry.id, entry);
        pending.entry_seen = true;
        pending.hub_entry_id = entry.id;
        if (pending.acked) store.pendingSubmissions.delete(entry.submission_id);
        changed.push("entries");
        return { changed: changed, reconciledSubmission: entry.submission_id, entry: entry };
      }

      // Clear any matching failed/delivery_unknown record if the entry actually landed
      if (entry.submission_id && store.failedSubmissions.length > 0) {
        const beforeLen = store.failedSubmissions.length;
        store.failedSubmissions = store.failedSubmissions.filter(function (f) {
          return f.submission_id !== entry.submission_id;
        });
        if (store.failedSubmissions.length !== beforeLen) {
          changed.push("entries");
        }
      }

      if (role === "assistant") {
        store.turn.streaming_text = "";
        changed.push("stream");
      } else if (role === "reasoning") {
        store.turn.streaming_reasoning = "";
        changed.push("stream");
      }

      store.entries.push(entry);
      if (entry.id != null) store.entryById.set(entry.id, entry);
      changed.push("entries", "entry_append");
      return { changed: changed, entry: entry };
    }

    if (type === "entry_update") {
      const raw = msg.entry && typeof msg.entry === "object" ? msg.entry : msg;
      if (raw.id == null) return { changed: [] };
      const existing = store.entryById.get(raw.id);
      const merged = Object.assign({}, existing || {}, raw);
      const updated = Object.assign({}, merged, {
        role: normalizeEntryRole(merged.role, merged.text, merged.attachments, merged)
      });
      if (existing) {
        const idx = store.entries.indexOf(existing);
        if (idx >= 0) store.entries[idx] = updated;
      } else {
        store.entries.push(updated);
      }
      store.entryById.set(raw.id, updated);
      changed.push("entry_update");
      return { changed: changed, entry: updated };
    }

    if (type === "entries_clear") {
      store.entries = [];
      store.entryById.clear();
      store.turn.streaming_text = "";
      store.turn.streaming_reasoning = "";
      changed.push("entries", "entries_clear", "stream");
      return { changed: changed };
    }

    if (type === "stream_delta") {
      const channel = msg.channel || (typeof msg.reasoning === "string" ? "reasoning" : "text");
      const delta = typeof msg.delta === "string"
        ? msg.delta
        : (typeof msg.text === "string" ? msg.text : (typeof msg.reasoning === "string" ? msg.reasoning : ""));
      const reset = Boolean(msg.reset);

      if (channel === "reasoning") {
        store.turn.streaming_reasoning = reset ? delta : (store.turn.streaming_reasoning + delta);
      } else {
        store.turn.streaming_text = reset ? delta : (store.turn.streaming_text + delta);
      }
      changed.push("stream");
      return { changed: changed, channel: channel };
    }

    if (type === "turn_state") {
      if (typeof msg.model === "string") {
        store.model = msg.model;
        changed.push("meta");
      }
      if (typeof msg.effort === "string") {
        store.effort = msg.effort;
        changed.push("meta");
      }
      let displayChanged = false;
      if (typeof msg.layout_mode === "string") {
        const nextDaemonLayout = normalizeLayoutMode(msg.layout_mode);
        const prevEffective = store.layoutMode;
        if (nextDaemonLayout !== store.daemonLayoutMode) {
          store.daemonLayoutMode = nextDaemonLayout;
          changed.push("layout_meta");
        }
        const nextEffective = getEffectiveLayoutMode(store);
        if (nextEffective !== prevEffective) {
          store.layoutMode = nextEffective;
          displayChanged = true;
        }
      }
      if (typeof msg.tool_reasoning_mode === "string") {
        const nextToolMode = normalizeToolReasoningMode(msg.tool_reasoning_mode);
        if (nextToolMode !== store.toolReasoningMode) {
          store.toolReasoningMode = nextToolMode;
          displayChanged = true;
        }
        const rawLines = msg.tool_reasoning_lines;
        const parsedLines = Number(rawLines);
        const nextLines = (rawLines != null && Number.isFinite(parsedLines) && parsedLines > 0)
          ? Math.floor(parsedLines)
          : null;
        if (nextLines !== store.toolReasoningLines) {
          store.toolReasoningLines = nextLines;
          displayChanged = true;
        }
      } else if ("tool_reasoning_lines" in msg) {
        const rawLines = msg.tool_reasoning_lines;
        const parsedLines = Number(rawLines);
        const nextLines = (rawLines != null && Number.isFinite(parsedLines) && parsedLines > 0)
          ? Math.floor(parsedLines)
          : null;
        if (nextLines !== store.toolReasoningLines) {
          store.toolReasoningLines = nextLines;
          displayChanged = true;
        }
      }
      if (displayChanged) changed.push("display");
      store.turn.busy = Boolean(msg.busy);
      store.turn.phase = typeof msg.phase === "string" ? msg.phase : (store.turn.busy ? "working" : "idle");
      if (!store.turn.busy) {
        store.turn.streaming_text = "";
        store.turn.streaming_reasoning = "";
        changed.push("stream");
      }
      changed.push("turn");
      return { changed: changed };
    }

    if (type === "draft_update") {
      const res = applyDraftEvent(store, msg, false, false, false);
      if (res.applied) changed.push("draft");
      if (res.conflict) changed.push("draft_conflict");
      return { changed: changed, draftApplied: res.applied, draftConflict: res.conflict || null };
    }

    if (type === "submit_ack") {
      const sid = msg.submission_id;
      if (typeof msg.draft_rev === "number" && msg.draft_rev >= store.draft.rev) {
        store.draft.server_rev = Math.max(store.draft.server_rev, msg.draft_rev);
        if (!store.draft.dirty) {
          store.draft.rev = msg.draft_rev;
          store.draft.server_text = store.draft.text;
          store.draft.conflict = false;
        }
      }
      if (sid && store.pendingSubmissions.has(sid)) {
        const pending = store.pendingSubmissions.get(sid);
        pending.acked = true;
        if (msg.entry_id != null) pending.hub_entry_id = msg.entry_id;
        const idx = store.entries.findIndex(function (e) {
          return e.submission_id === sid || e.id === pending.local_id;
        });
        if (idx >= 0 && store.entries[idx].pending) {
          store.entries[idx] = Object.assign({}, store.entries[idx], {
            id: msg.entry_id != null ? msg.entry_id : store.entries[idx].id,
            pending: false
          });
          if (msg.entry_id != null) store.entryById.set(msg.entry_id, store.entries[idx]);
          changed.push("entries");
        }
        if (pending.entry_seen || msg.entry_id != null) {
          store.pendingSubmissions.delete(sid);
        }
      }
      changed.push("submit_ack");
      return { changed: changed, submission_id: sid };
    }

    if (type === "submit_nack") {
      const sid = msg.submission_id || "";
      let failedText = "";
      let failedAttachments = [];
      if (sid && store.pendingSubmissions.has(sid)) {
        const pending = store.pendingSubmissions.get(sid);
        failedText = pending.text;
        failedAttachments = Array.isArray(pending.attachments) ? pending.attachments.slice() : [];
        store.pendingSubmissions.delete(sid);
        store.entries = store.entries.filter(function (e) {
          return e.id !== pending.local_id && !(e.pending && e.submission_id === sid);
        });
      }
      const record = {
        submission_id: sid || generateId("nack"),
        text: failedText,
        attachments: failedAttachments,
        code: msg.code || "rejected",
        status: "rejected",
        message: msg.message || "Message could not be sent."
      };
      store.failedSubmissions.push(record);
      // Preserve active composer draft: only restore into composer if empty and clean!
      if (!store.draft.text && !store.draft.dirty && failedText) {
        setLocalDraft(store, failedText, failedText.length);
        changed.push("draft");
      }
      changed.push("entries", "submit_nack");
      return { changed: changed, failed: record };
    }

    if (type === "work_update") {
      const prevJobs = new Map(store.work.jobs.map(function (j) { return [j.id, j]; }));
      store.work = normalizeWork(msg);
      const updatedDelegationIds = [];
      for (const job of store.work.jobs) {
        const old = prevJobs.get(job.id);
        if (!old || old.rev !== job.rev || old.state !== job.state || old.progress !== job.progress) {
          updatedDelegationIds.push(job.id);
        }
      }
      changed.push("work");
      return { changed: changed, updatedDelegationIds: updatedDelegationIds };
    }

    if (type === "deepen_state") {
      applyDeepenEvent(store, msg);
      changed.push("deepen");
      return { changed: changed };
    }

    if (type === "notice") {
      changed.push("notice");
      return { changed: changed, noticeText: msg.text || "" };
    }

    if (type === "pong") {
      store.lastPongAt = Date.now();
      return { changed: [] };
    }

    if (msg.ok === false || type === "error") {
      const code = msg.code || msg.error || "error";
      changed.push("error");
      return {
        changed: changed,
        errorCode: code,
        errorMessage: msg.message || msg.error || "Operation failed."
      };
    }

    return { changed: [] };
  }

  function applyDraftAck(store, obj) {
    const text = typeof obj.text === "string" ? obj.text : "";
    const rawCursor = typeof obj.cursor === "number" && obj.cursor >= 0 ? obj.cursor : text.length;
    const cursor = Math.min(rawCursor, text.length);
    const rev = typeof obj.rev === "number" && obj.rev >= 0 ? obj.rev : store.draft.rev;
    const origin = typeof obj.origin_client_id === "string" ? obj.origin_client_id : "";

    store.draft.inflight = null;
    if (rev > store.draft.server_rev) store.draft.server_rev = rev;
    store.draft.server_text = text;

    if (obj.accepted) {
      store.draft.rev = rev;
      store.draft.origin_client_id = origin || store.clientId;
      store.draft.conflict = false;
      // Clear dirty ONLY if local editor still matches what server acknowledged
      store.draft.dirty = store.draft.text !== text;
      return { applied: false, conflict: null };
    }

    // Rejected because another client advanced the server revision beyond our base_rev
    if (!store.draft.dirty || store.draft.text === text) {
      const changed = store.draft.text !== text || store.draft.cursor !== cursor;
      store.draft.text = text;
      store.draft.cursor = cursor;
      store.draft.rev = rev;
      store.draft.origin_client_id = origin;
      store.draft.dirty = false;
      store.draft.conflict = false;
      return { applied: changed, conflict: null };
    }

    // Keep local draft and original base_rev untouched; surface conflict instead of rebasing stale text
    store.draft.conflict = true;
    return {
      applied: false,
      conflict: {
        base_rev: store.draft.rev,
        server_rev: rev,
        server_text: text,
        local_text: store.draft.text
      }
    };
  }

  function applyDraftEvent(store, obj, isSnapshot, isReconnect, daemonChanged) {
    const text = typeof obj.text === "string" ? obj.text : "";
    const rawCursor = typeof obj.cursor === "number" && obj.cursor >= 0 ? obj.cursor : text.length;
    const cursor = Math.min(rawCursor, text.length);
    const rev = typeof obj.rev === "number" && obj.rev >= 0 ? obj.rev : 0;
    const origin = typeof obj.origin_client_id === "string" ? obj.origin_client_id : "";

    if (rev > store.draft.server_rev || isSnapshot) {
      store.draft.server_rev = rev;
    }
    store.draft.server_text = text;

    // Our own live echo acknowledges our draft_update!
    if (!isSnapshot && origin && origin === store.clientId) {
      store.draft.rev = rev;
      store.draft.origin_client_id = origin;
      store.draft.inflight = null;
      store.draft.conflict = false;
      store.draft.dirty = store.draft.text !== text;
      return { applied: false, needsFlush: false, conflict: null };
    }

    // Never clobber in-flight submissions on reconnect
    if (isReconnect && store.pendingSubmissions.size > 0) {
      return { applied: false, needsFlush: false, conflict: null };
    }

    // Reconcile unsent local edits (including intentional empty-string "" deletion!)
    if (store.draft.dirty) {
      if (store.draft.text === text) {
        // Server already converged to our exact local text (e.g. our update landed before disconnect)
        store.draft.rev = rev;
        store.draft.origin_client_id = origin;
        store.draft.inflight = null;
        store.draft.dirty = false;
        store.draft.conflict = false;
        return { applied: false, needsFlush: false, conflict: null };
      }

      if (isSnapshot) {
        if (daemonChanged || rev === store.draft.rev) {
          // Server did NOT move past our original base revision -> flush our local edit (even "")
          store.draft.conflict = false;
          return { applied: false, needsFlush: true, conflict: null };
        }
        // Server moved to a newer revision from another client while we were offline:
        // NEVER silently rebase stale text onto rev; preserve original base_rev and flag conflict.
        store.draft.conflict = true;
        return {
          applied: false,
          needsFlush: false,
          conflict: {
            base_rev: store.draft.rev,
            server_rev: rev,
            server_text: text,
            local_text: store.draft.text
          }
        };
      }

      // Live update from another client while we have unsent local edits:
      // keep original base_rev so server concurrency guard detects conflict cleanly.
      const isConflict = rev > store.draft.rev;
      store.draft.conflict = isConflict;
      return {
        applied: false,
        needsFlush: false,
        conflict: isConflict ? {
          base_rev: store.draft.rev,
          server_rev: rev,
          server_text: text,
          local_text: store.draft.text
        } : null
      };
    }

    // Local is clean -> accept server draft verbatim (including empty string from another client)
    const changed = store.draft.text !== text || store.draft.cursor !== cursor;
    store.draft.text = text;
    store.draft.cursor = cursor;
    store.draft.rev = rev;
    store.draft.server_rev = rev;
    store.draft.server_text = text;
    store.draft.origin_client_id = origin;
    store.draft.inflight = null;
    store.draft.dirty = false;
    store.draft.conflict = false;
    return { applied: changed, needsFlush: false, conflict: null };
  }

  function applyDeepenEvent(store, obj) {
    if (typeof obj.available === "boolean") store.deepen.available = obj.available;
    if (typeof obj.running === "boolean") store.deepen.running = obj.running;
    if (typeof obj.activity === "string") store.deepen.activity = obj.activity;
    else if (obj.activity === null) store.deepen.activity = "";
    if (typeof obj.tool_count === "number") store.deepen.tool_count = obj.tool_count;
    if (typeof obj.can_undo === "boolean") store.deepen.can_undo = obj.can_undo;
    if (typeof obj.origin_client_id === "string") store.deepen.origin_client_id = obj.origin_client_id;
    if (typeof obj.draft_rev === "number" && obj.draft_rev > store.draft.server_rev) {
      store.draft.server_rev = obj.draft_rev;
      if (!store.draft.dirty) store.draft.rev = obj.draft_rev;
      store.deepen.draft_rev = obj.draft_rev;
    }
  }

  /* =====================================================================
   * REVIEW ARTIFACT EXTRACTION & REVIEW-NOTE FORMATTING
   * ===================================================================== */
  function extractDiffFromText(text) {
    const s = String(text || "");
    if (!s) return "";
    const fence = s.match(DIFF_FENCE_RE);
    if (fence && fence[1]) return fence[1];
    if (/^diff --git /m.test(s) || (/^---\s/m.test(s) && /^\+\+\+\s/m.test(s) && /^@@\s/m.test(s))) {
      return s;
    }
    return "";
  }

  function buildReviewTabsForDelegation(detail, summary) {
    const tabs = [];
    const data = detail || summary || {};
    const title = data.title || data.id || "Delegation";

    if (Array.isArray(data.artifacts)) {
      data.artifacts.forEach(function (art, idx) {
        if (!art) return;
        if (typeof art === "string") {
          tabs.push({
            id: "art_" + idx,
            title: art.split("/").pop() || ("Artifact " + (idx + 1)),
            kind: "doc",
            path: art,
            content: "Artifact path: " + art
          });
          return;
        }
        const artContent = String(art.content || art.text || art.diff || art.body || "");
        const isDiff = art.kind === "diff" || Boolean(extractDiffFromText(artContent));
        tabs.push({
          id: art.id || ("art_" + idx),
          title: art.title || art.name || (art.path ? art.path.split("/").pop() : ("Artifact " + (idx + 1))),
          kind: isDiff ? "diff" : "doc",
          path: art.path || art.file || "",
          content: isDiff ? (extractDiffFromText(artContent) || artContent) : artContent
        });
      });
    }

    let diffText = typeof data.diff === "string" ? data.diff : "";
    if (!diffText && data.result && typeof data.result.diff === "string") {
      diffText = data.result.diff;
    }
    if (!diffText && data.outcome) {
      diffText = extractDiffFromText(data.outcome);
    }
    if (!diffText && Array.isArray(data.events)) {
      for (const ev of data.events) {
        const found = extractDiffFromText(ev && ev.text);
        if (found) {
          diffText = found;
          break;
        }
      }
    }
    if (diffText && !tabs.some(function (t) { return t.kind === "diff"; })) {
      tabs.unshift({
        id: "tab_diff",
        title: "Code Diff",
        kind: "diff",
        path: data.branch || data.branch_name || data.worktree_path || title,
        content: diffText
      });
    }

    const outcomeText = data.outcome || data.error || data.progress || data.last_progress || (data.question && data.question.prompt) || data.blocker_text || data.blocker || "";
    if (outcomeText) {
      tabs.push({
        id: "tab_output",
        title: data.outcome ? "Outcome" : "Summary",
        kind: "doc",
        path: data.handle ? (data.handle + " · " + title) : title,
        content: outcomeText
      });
    }

    if (Array.isArray(data.events) && data.events.length > 0) {
      const sections = data.events.map(function (ev, idx) {
        return {
          id: "ev_" + idx,
          label: eventKindLabel(ev.kind) + (ev.timestamp_ms ? " · " + formatTimestamp(ev.timestamp_ms) : ""),
          text: String(ev.text || "")
        };
      }).filter(function (s) { return s.text.trim().length > 0; });

      if (sections.length > 0) {
        tabs.push({
          id: "tab_transcript",
          title: "Transcript",
          kind: "sections",
          sections: sections
        });
      }
    }

    if (tabs.length === 0) {
      tabs.push({
        id: "tab_goal",
        title: "Details",
        kind: "doc",
        path: title,
        content: data.goal || data.title || "No inspectable output recorded yet."
      });
    }

    return tabs;
  }

  function countDiffStats(diffText) {
    let added = 0;
    let removed = 0;
    for (const line of String(diffText || "").split("\n")) {
      if (line.startsWith("+") && !line.startsWith("+++")) added++;
      else if (line.startsWith("-") && !line.startsWith("---")) removed++;
    }
    return { added: added, removed: removed };
  }

  function formatReviewNotesBlock(notes) {
    if (!notes || notes.length === 0) return "";
    const lines = ["Review notes:"];
    notes.forEach(function (n, idx) {
      const loc = n.tabTitle + (n.anchorLabel ? " (" + n.anchorLabel + ")" : "");
      lines.push((idx + 1) + ". [" + loc + "] " + n.body);
    });
    return lines.join("\n");
  }

  /* =====================================================================
   * BROWSER APPLICATION CONTROLLER
   * ===================================================================== */
  function createApp(win, doc) {
    const store = createStore();
    let ws = null;
    let reconnectTimer = null;
    let authProbeTimer = null;
    let authProbeAttempt = 0;
    let authProbeInFlight = false;
    let pingTimer = null;
    let draftDebounceTimer = null;
    let toastTimer = null;
    let signedOut = false;
    let authMethod = "";
    let authUser = "";
    let hasConnectedOnce = false;
    let currentSocketIsReconnect = false;
    let reviewTabs = [];
    let activeReviewTabId = "";
    let activeNoteId = "";
    let editingAnchor = null;
    let workModalSelectedIdx = 0;
    let recentRailExpanded = false;
    let mobileComposerFocused = false;
    let mobileBlurTimer = null;
    let mobileBaselineViewportHeight = 0;
    let mobileBaselineViewportWidth = 0;
    let mobileKbWasOpen = false;
    let mobileViewportRaf = null;
    let mobileViewportPendingKeepBottom = false;
    let mobileScrollRaf = null;
    let mobileScrollTimer = null;
    let liveStreamRaf = null;
    let streamPinnedToBottom = true;
    let railTriggerEl = null;
    const delegationFetchGen = new Map();

    const $ = function (id) { return doc.getElementById(id); };

    const els = {
      authGate: $("authGate"),
      authForm: $("authForm"),
      authTokenInput: $("authTokenInput"),
      authError: $("authError"),
      authSubmitBtn: $("authSubmitBtn"),
      authRecovery: $("authRecovery"),
      authRetryBtn: $("authRetryBtn"),
      app: $("app"),
      rail: $("rail"),
      railBackdrop: $("railBackdrop"),
      navAssistant: $("navAssistant"),
      navAssistantDot: $("navAssistantDot"),
      railNeedsYouSection: $("railNeedsYouSection"),
      railNeedsYouCount: $("railNeedsYouCount"),
      railNeedsYouList: $("railNeedsYouList"),
      railActiveSection: $("railActiveSection"),
      railActiveCount: $("railActiveCount"),
      railActiveList: $("railActiveList"),
      railWaitingSection: $("railWaitingSection"),
      railWaitingCount: $("railWaitingCount"),
      railWaitingList: $("railWaitingList"),
      railRecentSection: $("railRecentSection"),
      railRecentCount: $("railRecentCount"),
      railRecentList: $("railRecentList"),
      railStatusDot: $("railStatusDot"),
      railStatusLabel: $("railStatusLabel"),
      railAuthBadge: $("railAuthBadge"),
      railSignOutBtn: $("railSignOutBtn"),
      railToggleBtn: $("railToggleBtn"),
      mobileNeedsDot: $("mobileNeedsDot"),
      backToAssistantBtn: $("backToAssistantBtn"),
      headerTitle: $("headerTitle"),
      headerStatePill: $("headerStatePill"),
      headerStatusWrap: $("headerStatusWrap"),
      headerStatusDot: $("headerStatusDot"),
      headerReviewBtn: $("headerReviewBtn"),
      workModalBtn: $("workModalBtn"),
      moreMenuBtn: $("moreMenuBtn"),
      moreMenu: $("moreMenu"),
      themeToggleItem: $("themeToggleItem"),
      themeLabel: $("themeLabel"),
      layoutFollowItem: $("layoutFollowItem"),
      layoutFollowLabel: $("layoutFollowLabel"),
      layoutPlainItem: $("layoutPlainItem"),
      layoutCalmItem: $("layoutCalmItem"),
      layoutCodeshapeItem: $("layoutCodeshapeItem"),
      reconnectItem: $("reconnectItem"),
      menuConnMeta: $("menuConnMeta"),
      menuAuthSep: $("menuAuthSep"),
      menuAuthIdentity: $("menuAuthIdentity"),
      signOutItem: $("signOutItem"),
      stream: $("stream"),
      streamInner: $("streamInner"),
      jumpLatestBtn: $("jumpLatestBtn"),
      reviewNotesTray: $("reviewNotesTray"),
      trayToggleBtn: $("trayToggleBtn"),
      traySummaryLabel: $("traySummaryLabel"),
      trayClearBtn: $("trayClearBtn"),
      trayList: $("trayList"),
      deepenStrip: $("deepenStrip"),
      deepenStripDot: $("deepenStripDot"),
      deepenStripText: $("deepenStripText"),
      deepenCancelBtn: $("deepenCancelBtn"),
      deepenUndoBtn: $("deepenUndoBtn"),
      mainPane: $("mainPane"),
      composerBox: $("composerBox"),
      attachBtn: $("attachBtn"),
      attachFileInput: $("attachFileInput"),
      composerAttachments: $("composerAttachments"),
      composerInput: $("composerInput"),
      modelLabel: $("modelLabel"),
      deepenStartBtn: $("deepenStartBtn"),
      stopBtn: $("stopBtn"),
      sendBtn: $("sendBtn"),
      workBackdrop: $("workBackdrop"),
      workSearchInput: $("workSearchInput"),
      workResults: $("workResults"),
      reviewBackdrop: $("reviewBackdrop"),
      reviewTabs: $("reviewTabs"),
      commentCountBtn: $("commentCountBtn"),
      closeReviewBtn: $("closeReviewBtn"),
      reviewStage: $("reviewStage"),
      reviewFooter: $("reviewFooter"),
      reviewAttachedCount: $("reviewAttachedCount"),
      returnToThreadBtn: $("returnToThreadBtn"),
      reviewDraftHint: $("reviewDraftHint"),
      sendReviewNowBtn: $("sendReviewNowBtn"),
      imageLightboxBackdrop: $("imageLightboxBackdrop"),
      imageLightboxTitle: $("imageLightboxTitle"),
      imageLightboxImg: $("imageLightboxImg"),
      imageLightboxDownload: $("imageLightboxDownload"),
      closeImageLightboxBtn: $("closeImageLightboxBtn"),
      toast: $("toast")
    };

    function showToast(message) {
      if (!els.toast || !message) return;
      els.toast.textContent = message;
      els.toast.classList.add("show");
      if (toastTimer) win.clearTimeout(toastTimer);
      toastTimer = win.setTimeout(function () {
        els.toast.classList.remove("show");
      }, 2800);
    }

    function applyTheme(theme) {
      const next = theme === "light" ? "light" : "dark";
      doc.documentElement.setAttribute("data-theme", next);
      if (els.themeLabel) els.themeLabel.textContent = next === "light" ? "Light" : "Dark";
      const metaTheme = doc.querySelector('meta[name="theme-color"]');
      if (metaTheme) metaTheme.setAttribute("content", next === "light" ? "#f9f8f6" : "#0e1013");
      try {
        win.localStorage.setItem("simplex_theme", next);
      } catch (_) {}
    }

    function initTheme() {
      let saved = "dark";
      try {
        saved = win.localStorage.getItem("simplex_theme") || "dark";
      } catch (_) {}
      applyTheme(saved);
    }

    function layoutDisplayName(mode) {
      switch (normalizeLayoutMode(mode)) {
        case "plain": return "Plain";
        case "calm": return "Calm";
        case "clauses": return "Clauses";
        default: return "CodeShape";
      }
    }

    function renderLayoutMenu() {
      if (els.layoutFollowLabel) {
        els.layoutFollowLabel.textContent =
          "Follow daemon (currently " + layoutDisplayName(store.daemonLayoutMode) + ")";
      }
      const activeChoice = store.layoutOverride || "follow";
      const items = [
        [els.layoutFollowItem, "follow"],
        [els.layoutPlainItem, "plain"],
        [els.layoutCalmItem, "calm"],
        [els.layoutCodeshapeItem, "codeshape"]
      ];
      for (let i = 0; i < items.length; i++) {
        const el = items[i][0];
        const key = items[i][1];
        if (el) el.setAttribute("aria-checked", activeChoice === key ? "true" : "false");
      }
    }

    function applyLayoutOverride(choice, skipRender) {
      const prevEffective = store.layoutMode;
      const nextEffective = setLayoutOverride(store, choice);
      try {
        if (store.layoutOverride) {
          win.localStorage.setItem("simplex_layout_override", store.layoutOverride);
        } else {
          win.localStorage.removeItem("simplex_layout_override");
        }
      } catch (_) {}
      renderLayoutMenu();
      if (!skipRender && nextEffective !== prevEffective) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        } else if (store.activeThread.type === "delegation") {
          renderDelegationStream();
        }
      }
    }

    function initLayoutPreference() {
      let saved = null;
      try {
        saved = win.localStorage.getItem("simplex_layout_override");
      } catch (_) {}
      setLayoutOverride(store, saved);
      renderLayoutMenu();
    }

    function setConnectionStatus(status) {
      store.connection = status;
      const label = status === "connected"
        ? "Connected"
        : (status === "reconnecting" ? "Reconnecting…" : "Disconnected");

      if (els.headerStatusWrap) {
        els.headerStatusWrap.setAttribute("data-tooltip", label);
        els.headerStatusWrap.setAttribute("aria-label", label);
      }
      if (els.headerStatusDot) {
        els.headerStatusDot.className = "status-dot " + status;
      }
      if (els.railStatusDot) {
        els.railStatusDot.className = "status-dot " + status;
      }
      if (els.railStatusLabel) {
        els.railStatusLabel.textContent = label;
      }
      if (els.menuConnMeta) {
        els.menuConnMeta.textContent = label;
      }
      if (els.navAssistantDot) {
        els.navAssistantDot.className = status === "connected"
          ? (store.turn.busy ? "dot pulse" : "dot live")
          : (status === "reconnecting" ? "dot amber" : "dot");
      }
    }

    function showAuthGate(errorMsg, opts) {
      const options = opts || {};
      const isTailscaleRecovery = Boolean(options.tailscaleRecovery);
      if (els.authGate) els.authGate.classList.remove("hidden");
      if (els.authForm) els.authForm.classList.toggle("hidden", isTailscaleRecovery);
      if (els.authRecovery) els.authRecovery.classList.toggle("hidden", !isTailscaleRecovery);
      if (els.authRetryBtn) {
        els.authRetryBtn.textContent = isTailscaleRecovery ? "Retry Tailscale sign-in" : "Retry connection";
      }
      if (els.authError) {
        if (errorMsg) {
          els.authError.textContent = errorMsg;
          els.authError.classList.remove("hidden");
        } else {
          els.authError.textContent = "";
          els.authError.classList.add("hidden");
        }
      }
      if (!isTailscaleRecovery && els.authTokenInput) {
        win.setTimeout(function () { els.authTokenInput.focus(); }, 30);
      }
    }

    function hideAuthGate() {
      if (els.authGate) els.authGate.classList.add("hidden");
      if (els.authForm) els.authForm.classList.remove("hidden");
      if (els.authRecovery) els.authRecovery.classList.add("hidden");
      if (els.authError) {
        els.authError.textContent = "";
        els.authError.classList.add("hidden");
      }
    }

    function applyAuthIdentity(method, user) {
      authMethod = typeof method === "string" ? method : "";
      authUser = typeof user === "string" ? user : "";
      const isTailscale = authMethod === "tailscale";
      const label = isTailscale
        ? (authUser ? ("Tailscale · " + authUser) : "Tailscale")
        : "";
      if (els.railSignOutBtn) {
        els.railSignOutBtn.classList.toggle("hidden", isTailscale);
      }
      if (els.signOutItem) {
        els.signOutItem.classList.toggle("hidden", isTailscale);
      }
      if (els.railAuthBadge) {
        els.railAuthBadge.textContent = label;
        els.railAuthBadge.title = label;
        els.railAuthBadge.classList.toggle("hidden", !isTailscale);
      }
      if (els.menuAuthIdentity) {
        els.menuAuthIdentity.textContent = label;
        els.menuAuthIdentity.title = label;
        els.menuAuthIdentity.classList.toggle("hidden", !isTailscale);
      }
      if (els.menuAuthSep) {
        els.menuAuthSep.classList.remove("hidden");
      }
    }

    function clearAuthProbeTimer() {
      if (authProbeTimer) {
        win.clearTimeout(authProbeTimer);
        authProbeTimer = null;
      }
    }

    function scheduleAuthProbe(fast) {
      if (signedOut || authProbeTimer) return;
      setConnectionStatus("reconnecting");
      const exp = fast
        ? 250
        : Math.min(RECONNECT_MAX_MS, RECONNECT_BASE_MS * Math.pow(1.8, authProbeAttempt));
      const jitter = fast ? 1 : (0.75 + Math.random() * 0.5);
      const delay = Math.round(exp * jitter);
      authProbeAttempt = Math.min(authProbeAttempt + 1, 12);
      authProbeTimer = win.setTimeout(function () {
        authProbeTimer = null;
        probeAuthAndReconnect();
      }, delay);
    }

    async function probeAuthAndReconnect() {
      if (signedOut || authProbeInFlight) return;
      clearAuthProbeTimer();
      if (win.navigator && win.navigator.onLine === false) {
        setConnectionStatus("reconnecting");
        return;
      }
      authProbeInFlight = true;
      try {
        const resp = await win.fetch("/api/auth/check", {
          method: "GET",
          credentials: "same-origin"
        });
        if (resp.ok) {
          let authInfo = null;
          try { authInfo = await resp.json(); } catch (_) {}
          authProbeAttempt = 0;
          signedOut = false;
          applyAuthIdentity(authInfo && authInfo.method, authInfo && authInfo.user);
          hideAuthGate();
          connectWebSocket();
          return;
        }
        if (resp.status === 401) {
          authProbeAttempt = 0;
          closeSocket(false);
          setConnectionStatus("disconnected");
          if (authMethod === "tailscale") {
            showAuthGate(
              "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or refresh this page.",
              { tailscaleRecovery: true }
            );
          } else {
            showAuthGate("Session expired. Paste your token to sign in again.");
          }
          return;
        }
        // Transient 5xx / proxy error: stay reconnecting with backoff
        scheduleAuthProbe(false);
      } catch (_) {
        // Network unreachable / offline: stay reconnecting with backoff, do not kick to auth gate
        if (!hasConnectedOnce) {
          setConnectionStatus("reconnecting");
          showAuthGate("Unable to reach assistant daemon. Retrying automatically…", {
            tailscaleRecovery: authMethod === "tailscale"
          });
        }
        scheduleAuthProbe(false);
      } finally {
        authProbeInFlight = false;
      }
    }

    async function apiFetch(path, options) {
      const init = Object.assign({ credentials: "same-origin" }, options || {});
      const resp = await win.fetch(path, init);
      if (resp.status === 401) {
        closeSocket(false);
        clearAuthProbeTimer();
        setConnectionStatus("disconnected");
        if (authMethod === "tailscale") {
          showAuthGate(
            "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or retry.",
            { tailscaleRecovery: true }
          );
        } else {
          showAuthGate("Session expired. Paste your token to sign in again.");
        }
      }
      return resp;
    }

    async function submitTokenAuth(token) {
      const clean = String(token || "").trim();
      if (!clean) {
        showAuthGate("Please enter a session token.");
        return false;
      }
      if (els.authSubmitBtn) els.authSubmitBtn.disabled = true;
      try {
        const resp = await win.fetch("/api/auth", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ token: clean })
        });
        if (resp.ok) {
          signedOut = false;
          authProbeAttempt = 0;
          applyAuthIdentity("cookie", "");
          if (els.authTokenInput) els.authTokenInput.value = "";
          hideAuthGate();
          connectWebSocket();
          return true;
        }
        let errText = "Invalid or expired token.";
        try {
          const body = await resp.json();
          if (body && body.message) {
            errText = body.message;
          } else if (body && body.error === "rate_limited") {
            errText = "Too many attempts — wait a moment and try again.";
          } else if (body && body.error === "unauthorized") {
            errText = "Invalid or expired token.";
          } else if (body && body.error) {
            errText = body.error;
          }
        } catch (_) {}
        showAuthGate(errText);
        return false;
      } catch (_) {
        showAuthGate("Unable to reach assistant daemon.");
        return false;
      } finally {
        if (els.authSubmitBtn) els.authSubmitBtn.disabled = false;
      }
    }

    async function checkAuthAndBoot() {
      const hashToken = extractAndClearHashToken(win);
      if (hashToken.found) {
        await submitTokenAuth(hashToken.token);
        return;
      }

      try {
        const resp = await win.fetch("/api/auth/check", {
          method: "GET",
          credentials: "same-origin"
        });
        if (resp.ok) {
          let authInfo = null;
          try { authInfo = await resp.json(); } catch (_) {}
          signedOut = false;
          authProbeAttempt = 0;
          applyAuthIdentity(authInfo && authInfo.method, authInfo && authInfo.user);
          hideAuthGate();
          connectWebSocket();
          return;
        }
        if (resp.status === 401) {
          setConnectionStatus("disconnected");
          if (authMethod === "tailscale") {
            showAuthGate(
              "Tailscale Serve identity check was denied (401). Verify Tailscale Serve access or retry.",
              { tailscaleRecovery: true }
            );
          } else {
            showAuthGate("");
          }
          return;
        }
        setConnectionStatus("reconnecting");
        showAuthGate("Unable to verify session (" + resp.status + "). Retrying…");
        scheduleAuthProbe(false);
      } catch (_) {
        setConnectionStatus("reconnecting");
        showAuthGate("Unable to reach assistant daemon. Retrying…");
        scheduleAuthProbe(false);
      }
    }

    async function signOut() {
      if (authMethod === "tailscale") {
        showToast("Authentication is managed by Tailscale Serve.");
        return;
      }
      let resp;
      try {
        resp = await win.fetch("/api/logout", {
          method: "POST",
          credentials: "same-origin"
        });
      } catch (_) {
        showToast("Sign out failed — daemon unreachable.");
        return;
      }
      if (!resp || (!resp.ok && resp.status !== 401)) {
        showToast("Sign out failed (" + (resp ? resp.status : "error") + ").");
        return;
      }

      signedOut = true;
      applyAuthIdentity("", "");
      clearAuthProbeTimer();
      closeSocket(false);
      cancelPendingDraftSync();
      setConnectionStatus("disconnected");

      // Clear all private in-memory drafts, notes, previews, and transcript state
      store.entries = [];
      store.entryById.clear();
      store.pendingSubmissions.clear();
      store.failedSubmissions = [];
      store.delegationDetails.clear();
      store.delegationLoading.clear();
      store.approvalNotes.clear();
      store.reviewNotes = [];
      store.openDisclosures.clear();
      store.draft = {
        text: "",
        cursor: 0,
        rev: 0,
        server_text: "",
        server_rev: 0,
        origin_client_id: "",
        dirty: false,
        inflight: null,
        conflict: false
      };
      store.work = normalizeWork(null);
      store.activeThread = { type: "assistant", id: "assistant" };
      if (els.composerInput) {
        els.composerInput.value = "";
        autoResizeComposer();
      }
      clearPendingAttachments();
      closeImageLightbox();
      closeReviewSheet();
      renderAll({ forceRebuild: true });
      showAuthGate("");
      showToast("Signed out");
    }

    function wsUrl() {
      const proto = win.location.protocol === "https:" ? "wss:" : "ws:";
      return proto + "//" + win.location.host + "/ws";
    }

    function sendOp(payload) {
      if (!ws || ws.readyState !== 1) return false;
      try {
        ws.send(JSON.stringify(payload));
        return true;
      } catch (_) {
        return false;
      }
    }

    function closeSocket(allowReconnect) {
      if (reconnectTimer) {
        win.clearTimeout(reconnectTimer);
        reconnectTimer = null;
      }
      if (pingTimer) {
        win.clearInterval(pingTimer);
        pingTimer = null;
      }
      if (ws) {
        const old = ws;
        ws = null;
        if (!allowReconnect) {
          old.onclose = null;
          old.onerror = null;
        }
        try { old.close(); } catch (_) {}
      }
    }

    function scheduleReconnect(fast) {
      if (signedOut || reconnectTimer) return;
      setConnectionStatus("reconnecting");
      const exp = fast
        ? 150
        : Math.min(RECONNECT_MAX_MS, RECONNECT_BASE_MS * Math.pow(1.8, store.reconnectAttempt));
      const jitter = fast ? 1 : (0.75 + Math.random() * 0.5);
      const delay = Math.round(exp * jitter);
      store.reconnectAttempt = Math.min(store.reconnectAttempt + 1, 12);
      reconnectTimer = win.setTimeout(function () {
        reconnectTimer = null;
        connectWebSocket();
      }, delay);
    }

    function connectWebSocket() {
      if (signedOut) return;
      clearAuthProbeTimer();
      closeSocket(false);
      setConnectionStatus(hasConnectedOnce ? "reconnecting" : "disconnected");

      let socket;
      try {
        socket = new win.WebSocket(wsUrl());
      } catch (_) {
        scheduleAuthProbe(false);
        return;
      }
      ws = socket;

      socket.onopen = function () {
        if (ws !== socket) return;
        const isReconnect = hasConnectedOnce;
        currentSocketIsReconnect = isReconnect;
        hasConnectedOnce = true;
        store.reconnectAttempt = 0;
        authProbeAttempt = 0;
        setConnectionStatus("connected");

        if (pingTimer) win.clearInterval(pingTimer);
        pingTimer = win.setInterval(function () {
          sendOp({ op: "ping" });
        }, PING_INTERVAL_MS);

        if (isReconnect && store.activeThread.type === "delegation") {
          loadDelegationDetail(store.activeThread.id, true);
        }
      };

      socket.onmessage = function (ev) {
        if (ws !== socket) return;
        let msg;
        try {
          msg = JSON.parse(ev.data);
        } catch (_) {
          return;
        }
        handleIncomingEvent(msg);
      };

      socket.onerror = function () {};

      socket.onclose = function (ev) {
        if (ws !== socket) return;
        ws = null;
        if (pingTimer) {
          win.clearInterval(pingTimer);
          pingTimer = null;
        }
        if (signedOut) {
          setConnectionStatus("disconnected");
          return;
        }
        if (ev && (ev.code === 1008 || ev.code === 4401 || ev.code === 4001)) {
          probeAuthAndReconnect();
          return;
        }
        const isServiceRestart = Boolean((ev && ev.code === 1012) || store.daemonRestarting);
        if (isServiceRestart) {
          store.reconnectAttempt = 0;
          scheduleReconnect(true);
          return;
        }
        // Abnormal close: probe /api/auth/check with backoff to distinguish offline vs 401 vs ok
        scheduleAuthProbe(false);
      };
    }

    function handleIncomingEvent(msg) {
      const res = applyServerEvent(store, msg, { isReconnect: currentSocketIsReconnect });
      const changed = res.changed || [];

      if (changed.includes("daemon_restarting")) {
        setConnectionStatus("reconnecting");
      }
      if (res.draftNeedsFlush) {
        markDraftSent(store, store.draft.text, store.draft.cursor);
        sendOp({
          op: "draft_update",
          text: store.draft.text,
          cursor: store.draft.cursor,
          base_rev: store.draft.rev,
          client_id: store.clientId
        });
      }
      if (changed.includes("draft_conflict") && res.draftConflict) {
        showToast("Draft updated on another client — local edits preserved");
      }

      if (changed.includes("meta")) renderComposerMeta();
      if (changed.includes("layout_meta")) renderLayoutMenu();
      if (changed.includes("turn")) {
        renderComposerControls();
        renderConnectionTurnIndicator();
      }
      if (changed.includes("deepen")) renderDeepenControls();
      if (changed.includes("draft") && store.activeThread.type === "assistant") {
        syncComposerFromStore();
      }
      if (changed.includes("work")) {
        renderRail();
        if (store.activeThread.type === "assistant") {
          renderSurfacedNeedsYou();
        } else if (
          res.updatedDelegationIds &&
          res.updatedDelegationIds.includes(store.activeThread.id)
        ) {
          loadDelegationDetail(store.activeThread.id, true);
        }
      }
      if (changed.includes("entries_clear")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        }
      } else if (changed.includes("entries") || changed.includes("snapshot")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(true);
        }
      } else if (changed.includes("display")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false, { forceRebuild: true });
        } else if (store.activeThread.type === "delegation") {
          renderDelegationStream();
        }
      } else if (changed.includes("entry_update") && res.entry) {
        if (store.activeThread.type === "assistant") {
          patchEntryDom(res.entry);
        }
      }
      if (changed.includes("stream") && store.activeThread.type === "assistant") {
        scheduleLiveStreamPatch();
      }
      if (changed.includes("notice") && res.noticeText) {
        showToast(res.noticeText);
      }
      if (changed.includes("submit_nack") && res.failed) {
        showToast(res.failed.message || "Message failed to send.");
      }
      if (res.lostAckSubmissions && res.lostAckSubmissions.length > 0) {
        showToast("Connection dropped before send confirmation — retry available.");
      }
      if (changed.includes("error")) {
        if (res.errorCode === "stale_revision") {
          showToast("Delegation changed elsewhere — refreshed");
          if (store.activeThread.type === "delegation") {
            loadDelegationDetail(store.activeThread.id, true);
          }
        } else if (res.errorMessage) {
          showToast(res.errorMessage);
        }
      }
    }

    async function loadDelegationDetail(id, quiet) {
      if (!id) return;
      const gen = (delegationFetchGen.get(id) || 0) + 1;
      delegationFetchGen.set(id, gen);
      store.delegationLoading.add(id);
      if (!quiet && store.activeThread.type === "delegation" && store.activeThread.id === id) {
        renderDelegationStream();
      }

      try {
        const resp = await apiFetch("/api/delegations/" + encodeURIComponent(id), {
          method: "GET"
        });
        if (resp.status === 401) return;
        if (delegationFetchGen.get(id) !== gen) return;
        if (resp.ok) {
          const data = await resp.json();
          if (delegationFetchGen.get(id) !== gen) return;
          const rawDetail = data && data.delegation ? data.delegation : data;
          const normalized = normalizeDelegationDetail(rawDetail);
          const existing = store.delegationDetails.get(id);
          const existingRev = existing && existing.guard && existing.guard.rev != null
            ? existing.guard.rev
            : (existing && existing.rev != null ? existing.rev : null);
          const nextRev = normalized && normalized.guard && normalized.guard.rev != null
            ? normalized.guard.rev
            : (normalized && normalized.rev != null ? normalized.rev : null);
          if (existingRev != null && nextRev != null && nextRev < existingRev) {
            return;
          }
          store.delegationDetails.set(id, normalized);
        }
      } catch (_) {
        // Fallback to work summary already in store
      } finally {
        if (delegationFetchGen.get(id) === gen) {
          store.delegationLoading.delete(id);
          if (store.activeThread.type === "delegation" && store.activeThread.id === id) {
            renderHeader();
            renderDelegationStream();
            renderComposerMeta();
          }
        }
      }
    }

    function findWorkJob(id) {
      if (!id) return null;
      return store.work.jobs.find(function (j) {
        return j.id === id || j.handle === id || ("#" + j.numeric_id) === id;
      }) || null;
    }

    function dotClassForState(state) {
      switch (state) {
        case "needs_you": return "dot amber";
        case "running": return "dot pulse";
        case "queued": return "dot live";
        case "ready": return "dot live";
        case "failed":
        case "contact_lost": return "dot danger";
        case "waiting":
        case "scheduled":
        case "paused": return "dot ring";
        default: return "dot";
      }
    }

    function reconcileRailChildren(container, desiredNodes) {
      if (!container) return;
      const desiredSet = new Set(desiredNodes);
      // Remove stale children not in desiredNodes
      let child = container.firstElementChild;
      while (child) {
        const next = child.nextElementSibling;
        if (!desiredSet.has(child)) child.remove();
        child = next;
      }
      // Position nodes in exact order without detaching already-positioned focused buttons
      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const currentAtPos = container.children[i] || null;
        if (currentAtPos !== node) {
          container.insertBefore(node, currentAtPos);
        }
      }
    }

    function renderRailList(container, items, extraBtnSpec) {
      if (!container) return;
      const existingByKey = new Map();
      for (let i = 0; i < container.children.length; i++) {
        const el = container.children[i];
        const key = el.getAttribute("data-rail-key");
        if (key) existingByKey.set(key, el);
      }

      const desiredNodes = [];
      for (let i = 0; i < items.length; i++) {
        const job = items[i];
        const key = "job:" + job.id;
        const active = store.activeThread.type === "delegation" && store.activeThread.id === job.id;
        const needsCls = job.state === "needs_you" ? " needs-you" : "";
        const handle = job.handle || (job.numeric_id ? "#" + job.numeric_id : "");
        const title = job.title || job.id;
        const dotCls = dotClassForState(job.state);

        let btn = existingByKey.get(key);
        if (!btn) {
          btn = doc.createElement("button");
          btn.type = "button";
          btn.setAttribute("data-rail-key", key);
          btn.setAttribute("data-action", "open-delegation");
          btn.setAttribute("data-delegation-id", job.id);

          const dotEl = doc.createElement("span");
          dotEl.setAttribute("aria-hidden", "true");
          const titleEl = doc.createElement("span");
          titleEl.className = "rail-row-title";
          const handleEl = doc.createElement("span");
          handleEl.className = "rail-row-handle";
          btn.appendChild(dotEl);
          btn.appendChild(titleEl);
          btn.appendChild(handleEl);
        }

        const nextClass = "rail-row" + (active ? " active" : "") + needsCls;
        if (btn.className !== nextClass) btn.className = nextClass;
        if (btn.getAttribute("data-delegation-id") !== job.id) {
          btn.setAttribute("data-delegation-id", job.id);
        }
        const dotEl = btn.children[0];
        const titleEl = btn.children[1];
        const handleEl = btn.children[2];
        if (dotEl && dotEl.className !== dotCls) dotEl.className = dotCls;
        if (titleEl && titleEl.textContent !== title) titleEl.textContent = title;
        if (handleEl) {
          if (handle) {
            if (handleEl.textContent !== handle) handleEl.textContent = handle;
            handleEl.classList.remove("hidden");
          } else {
            handleEl.textContent = "";
            handleEl.classList.add("hidden");
          }
        }
        desiredNodes.push(btn);
      }

      if (extraBtnSpec) {
        let moreBtn = existingByKey.get(extraBtnSpec.key);
        if (!moreBtn) {
          moreBtn = doc.createElement("button");
          moreBtn.type = "button";
          moreBtn.className = "rail-more-btn";
          moreBtn.setAttribute("data-rail-key", extraBtnSpec.key);
          moreBtn.setAttribute("data-action", extraBtnSpec.action);
        }
        moreBtn.setAttribute("aria-expanded", extraBtnSpec.expanded ? "true" : "false");
        if (moreBtn.textContent !== extraBtnSpec.label) {
          moreBtn.textContent = extraBtnSpec.label;
        }
        desiredNodes.push(moreBtn);
      }

      reconcileRailChildren(container, desiredNodes);
    }

    function renderRail() {
      const w = store.work;
      if (els.navAssistant) {
        els.navAssistant.classList.toggle("active", store.activeThread.type === "assistant");
      }

      const toggleSection = function (sectionEl, countEl, listEl, items) {
        if (!sectionEl) return;
        const has = items.length > 0;
        sectionEl.classList.toggle("hidden", !has);
        if (countEl) countEl.textContent = String(items.length);
        renderRailList(listEl, items, null);
      };

      toggleSection(els.railNeedsYouSection, els.railNeedsYouCount, els.railNeedsYouList, w.needs_you);
      toggleSection(els.railActiveSection, els.railActiveCount, els.railActiveList, w.active);
      toggleSection(els.railWaitingSection, els.railWaitingCount, els.railWaitingList, w.waiting);

      if (els.railRecentSection) {
        const recentItems = w.recent;
        const hasRecent = recentItems.length > 0;
        els.railRecentSection.classList.toggle("hidden", !hasRecent);
        if (els.railRecentCount) els.railRecentCount.textContent = String(recentItems.length);
        const overflow = recentItems.length > RECENT_RAIL_LIMIT;
        const visibleRecent = (overflow && !recentRailExpanded)
          ? recentItems.slice(0, RECENT_RAIL_LIMIT)
          : recentItems;
        const moreSpec = overflow ? {
          key: "toggle-recent-all",
          action: "toggle-recent-all",
          expanded: recentRailExpanded,
          label: recentRailExpanded ? "Show less" : ("Show all (" + recentItems.length + ")")
        } : null;
        renderRailList(els.railRecentList, visibleRecent, moreSpec);
      }

      if (els.mobileNeedsDot) {
        els.mobileNeedsDot.classList.toggle("hidden", w.needs_you.length === 0);
      }
    }

    function renderHeader() {
      const isDelegation = store.activeThread.type === "delegation";
      if (els.backToAssistantBtn) els.backToAssistantBtn.classList.toggle("hidden", !isDelegation);
      if (els.headerReviewBtn) els.headerReviewBtn.classList.toggle("hidden", !isDelegation);

      if (!isDelegation) {
        if (els.headerTitle) els.headerTitle.textContent = "Assistant";
        if (els.headerStatePill) {
          els.headerStatePill.classList.add("hidden");
          els.headerStatePill.textContent = "";
        }
        return;
      }

      const id = store.activeThread.id;
      const summary = findWorkJob(id);
      const detail = store.delegationDetails.get(id);
      const item = detail || summary || { id: id, title: id };
      const handle = item.handle || (item.numeric_id ? "#" + item.numeric_id : "");
      const titleText = (handle ? handle + " · " : "") + (item.title || id);

      if (els.headerTitle) els.headerTitle.textContent = titleText;
      if (els.headerStatePill) {
        const st = item.state || item.own_state || "";
        if (st) {
          els.headerStatePill.textContent = stateLabel(st);
          els.headerStatePill.className = "header-state-pill state-" + st;
        } else {
          els.headerStatePill.classList.add("hidden");
        }
      }
    }

    function renderConnectionTurnIndicator() {
      setConnectionStatus(store.connection);
    }

    function isNearBottom() {
      if (!els.stream) return true;
      return els.stream.scrollHeight - els.stream.scrollTop - els.stream.clientHeight < 96;
    }

    function scrollToBottom(smooth) {
      if (!els.stream || typeof els.stream.scrollTo !== "function") return;
      streamPinnedToBottom = true;
      els.stream.scrollTo({
        top: els.stream.scrollHeight,
        behavior: smooth ? "smooth" : "auto"
      });
    }

    function resolveDelegationLabel(cleanId) {
      const job = findWorkJob(cleanId);
      if (job) {
        if (job.handle) return job.handle;
        if (job.numeric_id != null) return "#" + job.numeric_id;
      }
      const m = /^dlg_(\d+)$/.exec(cleanId);
      if (m) return "#" + m[1];
      return cleanId;
    }

    function renderProseMarkdown(text, layoutOverride) {
      return renderMarkdown(text, {
        layoutMode: layoutOverride || getEffectiveLayoutMode(store),
        resolveDelegationLabel: resolveDelegationLabel
      });
    }

    function buildToolReasoningBodyHtml(card, fallbackCmd) {
      return formatToolReasoningBodyHtml(card, fallbackCmd, {
        toolReasoningMode: store.toolReasoningMode,
        toolReasoningLines: store.toolReasoningLines,
        resolveDelegationLabel: resolveDelegationLabel
      });
    }

    function buildToolCardHtml(entry) {
      const card = entry.tool_card || {};
      const key = "tool_" + entry.id;
      const isOpen = store.openDisclosures.has(key);
      const state = normalizeToolState(card.state);
      const nested = usesNestedToolDot(card);
      const depth = Math.min(Math.max(Number(card.depth) || 0, 0), 3);
      const glyph = toolCardGlyph(card);
      const fallbackCmd = String(card.command || card.tool_name || entry.text || "tool")
        .replace(/\s+/g, " ")
        .trim();

      const body = buildToolReasoningBodyHtml(card, fallbackCmd);
      const elapsed = formatDuration(card.elapsed_ms);
      const toolName = String(card.tool_name || "").trim();

      const metaBadges = [];
      if (body.hasReasoning && toolName && !nested) {
        metaBadges.push('<span class="tool-meta-name">' + escapeHtml(toolName) + "</span>");
      }
      if (state === "running") {
        metaBadges.push('<span class="tool-meta-running">running…</span>');
      } else if (state === "failed") {
        const failTxt = card.exit_code != null ? ("✗ exit " + card.exit_code) : "✗ error";
        metaBadges.push('<span class="tool-meta-error">' + escapeHtml(failTxt) + "</span>");
      } else if (state === "denied") {
        metaBadges.push('<span class="tool-meta-error">✗ denied</span>');
      }
      if (elapsed && state !== "running") {
        metaBadges.push('<span class="tool-meta-elapsed">' + escapeHtml(elapsed) + "</span>");
      }

      const rawCommand = String(card.command || "").trimEnd();
      const rawOutput = String(card.output || "").trimEnd();
      const hasDetails = Boolean(rawCommand || rawOutput);
      const showFailedCmdPreview = state === "failed" && body.hasReasoning && rawCommand.length > 0;
      const failedCmdOneLine = showFailedCmdPreview ? rawCommand.replace(/\s+/g, " ").trim() : "";

      const detailSections = [];
      if (rawCommand) {
        detailSections.push(
          '<div class="tool-detail-section">' +
            '<div class="tool-detail-label">' + escapeHtml(toolName || "Command") + "</div>" +
            '<pre class="tool-detail-pre">' + escapeHtml(rawCommand) + "</pre>" +
          "</div>"
        );
      }
      if (rawOutput) {
        detailSections.push(
          '<div class="tool-detail-section">' +
            '<div class="tool-detail-label">Output</div>' +
            '<pre class="tool-detail-pre">' + escapeHtml(rawOutput) + "</pre>" +
          "</div>"
        );
      }
      if (detailSections.length === 0) {
        detailSections.push('<div class="tool-detail-empty">No command output recorded.</div>');
      }

      const depthCls = depth > 0 ? (" tool-depth-" + depth) : "";
      const nestedCls = nested ? " tool-nested" : "";

      return (
        '<div class="disclosure tool-card state-' + escapeHtml(state) + depthCls + nestedCls + (isOpen ? " open" : "") + '" data-disclosure-key="' + escapeHtml(key) + '">' +
          '<div class="disclosure-toggle tool-card-toggle" role="button" tabindex="0" data-action="toggle-disclosure" aria-expanded="' + (isOpen ? "true" : "false") + '">' +
            '<span class="tool-glyph state-' + escapeHtml(state) + (nested ? " nested-dot" : "") + '" aria-hidden="true">' + escapeHtml(glyph) + "</span>" +
            '<span class="tool-card-main">' + body.html + "</span>" +
            '<span class="tool-card-tail">' +
              (metaBadges.length ? '<span class="disclosure-meta tool-card-meta">' + metaBadges.join("") + "</span>" : "") +
              (hasDetails ? '<span class="disclosure-chevron tool-card-chevron" aria-hidden="true">▸</span>' : "") +
            "</span>" +
          "</div>" +
          (showFailedCmdPreview
            ? '<div class="tool-failed-cmd">' + escapeHtml(failedCmdOneLine) + "</div>"
            : "") +
          '<div class="disclosure-body tool-card-body">' + detailSections.join("") + "</div>" +
        "</div>"
      );
    }

    function buildReasoningHtml(entry) {
      const key = "reason_" + entry.id;
      const isOpen = store.openDisclosures.has(key);
      const raw = String(entry.text || "");
      const preview = raw.replace(/\s+/g, " ").trim();
      const shortPreview = preview.length > 96 ? (preview.slice(0, 95) + "…") : preview;
      return (
        '<div class="disclosure reasoning-card' + (isOpen ? " open" : "") + '" data-disclosure-key="' + escapeHtml(key) + '">' +
          '<button type="button" class="disclosure-toggle reasoning-toggle" data-action="toggle-disclosure" aria-expanded="' + (isOpen ? "true" : "false") + '">' +
            '<span class="disclosure-chevron" aria-hidden="true">▸</span>' +
            '<span class="reasoning-tag">Thinking</span>' +
            (shortPreview ? '<span class="reasoning-preview">' + escapeHtml(shortPreview) + "</span>" : "") +
            '<span class="disclosure-meta">' + escapeHtml(String(raw.length) + " chars") + "</span>" +
          "</button>" +
          '<div class="disclosure-body reasoning-disclosure-body"><div class="reasoning-body prose">' + renderProseMarkdown(raw) + "</div></div>" +
        "</div>"
      );
    }

    function buildFileIconSvg() {
      return (
        '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
          '<path d="M4.5 2h5.2L13 5.3V13a1 1 0 0 1-1 1H4.5a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/>' +
          '<path d="M9.5 2v3.5H13" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }

    function buildUserAttachmentsHtml(attachments, isPending) {
      if (!Array.isArray(attachments) || attachments.length === 0) return "";
      const parts = [];
      for (const att of attachments) {
        if (!att || typeof att !== "object") continue;
        const name = att.name || "attachment";
        const url = isSafeUploadUrl(att.url) ? att.url : "";
        const sizeLabel = formatBytes(att.size);
        if (att.is_image && url) {
          parts.push(
            '<button type="button" class="msg-att-img-btn" data-action="preview-attachment" data-url="' +
              escapeHtml(url) + '" data-name="' + escapeHtml(name) + '" title="' + escapeHtml(name) + '">' +
              '<img class="msg-att-thumb" src="' + escapeHtml(url) + '" alt="' + escapeHtml(name) + '" loading="lazy" />' +
            "</button>"
          );
        } else if (url) {
          parts.push(
            '<a class="msg-att-file" href="' + escapeHtml(url) + '" download="' + escapeHtml(name) + '" title="' + escapeHtml(name) + '">' +
              '<span class="msg-att-file-icon" aria-hidden="true">' + buildFileIconSvg() + "</span>" +
              '<span class="msg-att-file-name">' + escapeHtml(name) + "</span>" +
              (sizeLabel ? '<span class="msg-att-file-size">' + escapeHtml(sizeLabel) + "</span>" : "") +
            "</a>"
          );
        } else {
          parts.push(
            '<span class="msg-att-file">' +
              '<span class="msg-att-file-icon" aria-hidden="true">' + buildFileIconSvg() + "</span>" +
              '<span class="msg-att-file-name">' + escapeHtml(name) + "</span>" +
              (sizeLabel ? '<span class="msg-att-file-size">' + escapeHtml(sizeLabel) + "</span>" : "") +
            "</span>"
          );
        }
      }
      if (parts.length === 0) return "";
      return '<div class="msg-user-attachments' + (isPending ? " pending" : "") + '">' + parts.join("") + "</div>";
    }

    function openImageLightbox(url, name) {
      if (!els.imageLightboxBackdrop || !isSafeUploadUrl(url)) return;
      if (els.imageLightboxTitle) els.imageLightboxTitle.textContent = name || "Image";
      if (els.imageLightboxImg) {
        els.imageLightboxImg.src = url;
        els.imageLightboxImg.alt = name || "Attachment preview";
      }
      if (els.imageLightboxDownload) {
        els.imageLightboxDownload.href = url;
        els.imageLightboxDownload.setAttribute("download", name || "image");
      }
      els.imageLightboxBackdrop.classList.add("open");
      els.imageLightboxBackdrop.setAttribute("aria-hidden", "false");
    }

    function closeImageLightbox() {
      if (!els.imageLightboxBackdrop) return;
      els.imageLightboxBackdrop.classList.remove("open");
      els.imageLightboxBackdrop.setAttribute("aria-hidden", "true");
      if (els.imageLightboxImg) els.imageLightboxImg.removeAttribute("src");
    }

    function buildEntryDom(entry) {
      const wrapper = doc.createElement("div");
      wrapper.setAttribute("data-entry-id", String(entry.id));
      const effectiveRole = normalizeEntryRole(entry.role, entry.text, entry.attachments);

      if (effectiveRole === "user") {
        wrapper.className = "entry-row entry-user msg-user-wrap";
        const isPending = Boolean(entry.pending);
        const attsHtml = buildUserAttachmentsHtml(entry.attachments, false);
        const text = entry.text || "";
        const textHtml = text.length > 0
          ? '<div class="msg-user-text">' + escapeHtml(text) + "</div>"
          : "";
        wrapper.innerHTML =
          '<div class="msg-user' + (isPending ? " pending" : "") + '">' +
            '<div class="msg-user-body">' +
              textHtml +
              attsHtml +
            "</div>" +
          "</div>" +
          (isPending ? '<div class="msg-user-meta">Sending…</div>' : "");
        return wrapper;
      }

      if (effectiveRole === "assistant") {
        wrapper.className = "entry-row entry-assistant msg-assistant";
        wrapper.innerHTML = '<div class="prose">' + renderProseMarkdown(entry.text || "") + "</div>";
        return wrapper;
      }

      if (effectiveRole === "reasoning") {
        wrapper.className = "entry-row entry-reasoning";
        wrapper.innerHTML = buildReasoningHtml(entry);
        return wrapper;
      }

      if (effectiveRole === "tool") {
        wrapper.className = "entry-row entry-tool";
        wrapper.innerHTML = buildToolCardHtml(entry);
        return wrapper;
      }

      if (effectiveRole === "delegation_queued") {
        wrapper.className = "entry-row entry-delegation-queued entry-system-event";
        const did = entry.delegation_id || "";
        const handle = did ? resolveDelegationLabel(did) : "";
        const rawLabel = String(entry.text || did || "Delegation queued").replace(/^[⋔↳]\s+/, "");
        wrapper.innerHTML =
          '<button type="button" class="system-event system-event-pill system-event-clickable queued-delegation-row" data-action="open-delegation" data-delegation-id="' + escapeHtml(did) + '">' +
            '<span class="system-event-glyph queued-delegation-glyph" aria-hidden="true">⋔</span>' +
            '<span class="system-event-text queued-delegation-text">' + escapeHtml(rawLabel) + "</span>" +
            (handle ? '<span class="system-event-meta queued-delegation-meta">' + escapeHtml(handle) + "</span>" : "") +
            '<span class="system-event-chevron queued-delegation-chevron" aria-hidden="true">›</span>' +
          "</button>";
        return wrapper;
      }

      if (effectiveRole === "handoff_sent") {
        wrapper.className = "entry-row entry-handoff entry-system-event";
        const formatted = formatSystemEventText(entry.text || "");
        wrapper.innerHTML =
          '<div class="system-event system-event-handoff handoff-row">' +
            '<span class="system-event-glyph handoff-glyph" aria-hidden="true">↳</span>' +
            '<span class="system-event-text handoff-text">' + renderInlineMarkdown(formatted, { resolveDelegationLabel: resolveDelegationLabel }) + "</span>" +
          "</div>";
        return wrapper;
      }

      if (effectiveRole === "turn_summary") {
        wrapper.className = "entry-row entry-turn-summary turn-summary-row";
        wrapper.textContent = entry.text || "";
        return wrapper;
      }

      wrapper.className = "entry-row entry-notice entry-system-event";
      const noticeText = formatSystemEventText(entry.text || "");
      wrapper.innerHTML =
        '<div class="system-event system-event-notice notice-row">' +
          '<span class="system-event-glyph notice-glyph" aria-hidden="true">·</span>' +
          '<span class="system-event-text">' + renderInlineMarkdown(noticeText, { resolveDelegationLabel: resolveDelegationLabel }) + "</span>" +
        "</div>";
      return wrapper;
    }

    function buildFailedSubmissionDom(rec) {
      const el = doc.createElement("div");
      el.className = "submit-error-row";
      el.setAttribute("data-failed-id", rec.submission_id);
      el.innerHTML =
        '<div class="submit-error-info">' +
          '<div class="submit-error-title">' + (rec.status === "delivery_unknown" ? "Delivery unknown · " : "Failed to send · ") + escapeHtml(rec.message) + "</div>" +
          (rec.text ? '<div class="submit-error-preview">' + escapeHtml(rec.text) + "</div>" : "") +
        "</div>" +
        '<div class="submit-error-actions">' +
          '<button type="button" class="btn-deny" data-action="edit-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '">Edit</button>' +
          '<button type="button" class="btn-approve" data-action="retry-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '">Retry</button>' +
          '<button type="button" class="ann-del" data-action="dismiss-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '" aria-label="Dismiss">×</button>' +
        "</div>";
      return el;
    }

    function buildApprovalActionsHtml(job, choices) {
      const effRev = (job.guard && job.guard.rev != null) ? job.guard.rev : job.rev;
      const effSeq = (job.guard && job.guard.decision_seq != null) ? job.guard.decision_seq : job.decision_seq;
      const revAttr = effRev != null ? ' data-rev="' + escapeHtml(String(effRev)) + '"' : "";
      const seqAttr = effSeq != null ? ' data-decision-seq="' + escapeHtml(String(effSeq)) + '"' : "";
      const rawChoices = Array.isArray(choices) && choices.length > 0
        ? choices
        : (job.question && Array.isArray(job.question.choices) && job.question.choices.length > 0
            ? job.question.choices
            : (Array.isArray(job.question_choices) ? job.question_choices : []));
      if (rawChoices.length > 0) {
        return {
          hasChoices: true,
          html:
            '<div class="b3-choices">' +
              rawChoices.map(function (ch) {
                return (
                  '<button type="button" class="btn-choice" data-action="approve-decision" data-delegation-id="' +
                  escapeHtml(job.id) + '" data-decision="' + escapeHtml(ch) + '"' + revAttr + seqAttr + ">" +
                    escapeHtml(ch) +
                  "</button>"
                );
              }).join("") +
            "</div>"
        };
      }
      return {
        hasChoices: false,
        html:
          '<div class="b3-actions">' +
            '<button type="button" class="btn-deny" data-action="approve-decision" data-delegation-id="' +
            escapeHtml(job.id) + '" data-decision="deny"' + revAttr + seqAttr + ">Deny</button>" +
            '<button type="button" class="btn-approve" data-action="approve-decision" data-delegation-id="' +
            escapeHtml(job.id) + '" data-decision="approve"' + revAttr + seqAttr + ">Approve</button>" +
          "</div>"
      };
    }

    function buildApprovalCardDom(job, choices) {
      const wrapper = doc.createElement("div");
      wrapper.className = "approval-entry";
      wrapper.setAttribute("data-approval-id", job.id);
      wrapper.innerHTML =
        '<div class="b3-block">' +
          '<div class="b3-row">' +
            '<div class="b3-left">' +
              '<span class="b3-diamond" aria-hidden="true">◆</span>' +
              '<div class="b3-copy">' +
                '<span class="b3-prompt"></span>' +
                '<button type="button" class="b3-meta" data-action="open-delegation" data-delegation-id="' + escapeHtml(job.id) + '"></button>' +
              "</div>" +
            "</div>" +
            '<div class="b3-inline-actions-slot"></div>' +
          "</div>" +
          '<div class="b3-choices-slot"></div>' +
          '<div class="b3-note-stale hidden">' +
            '<span>Approval changed since you started typing this note — review before submitting.</span>' +
            '<button type="button" class="b3-note-discard" data-action="discard-approval-note" data-delegation-id="' + escapeHtml(job.id) + '">Discard note</button>' +
          "</div>" +
          '<div class="b3-note-row">' +
            '<input type="text" class="b3-note-input" data-approval-note="' + escapeHtml(job.id) + '" placeholder="Optional note…" aria-label="Optional approval note" />' +
          "</div>" +
        "</div>";
      patchApprovalCardDom(wrapper, job, choices);
      return wrapper;
    }

    function patchApprovalCardDom(cardEl, job, choices) {
      const handle = job.handle || (job.numeric_id ? "#" + job.numeric_id : job.id);
      const prompt = (job.question && job.question.prompt) || job.blocker_text || job.blocker || job.title || "Needs your approval";
      const revKey = approvalRevisionKey(job);
      cardEl.setAttribute("data-approval-rev", revKey);

      const promptEl = cardEl.querySelector(".b3-prompt");
      if (promptEl && promptEl.textContent !== prompt) promptEl.textContent = prompt;

      const metaBtn = cardEl.querySelector(".b3-meta");
      if (metaBtn && metaBtn.textContent !== handle) metaBtn.textContent = handle;

      const actions = buildApprovalActionsHtml(job, choices);
      const inlineSlot = cardEl.querySelector(".b3-inline-actions-slot");
      const choicesSlot = cardEl.querySelector(".b3-choices-slot");
      if (inlineSlot) {
        const nextInline = actions.hasChoices ? "" : actions.html;
        if (inlineSlot.innerHTML !== nextInline) inlineSlot.innerHTML = nextInline;
      }
      if (choicesSlot) {
        const nextChoices = actions.hasChoices ? actions.html : "";
        if (choicesSlot.innerHTML !== nextChoices) choicesSlot.innerHTML = nextChoices;
      }

      const draftInfo = getApprovalNoteDraft(store, job.id, revKey);
      const staleBanner = cardEl.querySelector(".b3-note-stale");
      if (staleBanner) {
        staleBanner.classList.toggle("hidden", !draftInfo.revChanged);
      }

      const noteInput = cardEl.querySelector(".b3-note-input");
      if (noteInput) {
        noteInput.setAttribute("data-approval-rev", revKey);
        if (doc.activeElement !== noteInput && noteInput.value !== draftInfo.text) {
          noteInput.value = draftInfo.text;
        }
      }
    }

    function patchApprovalHost(host, items) {
      if (!host) return;
      const existingById = new Map();
      for (let i = 0; i < host.children.length; i++) {
        const child = host.children[i];
        const aid = child.getAttribute("data-approval-id");
        if (aid) existingById.set(aid, child);
      }

      const desiredNodes = [];
      for (let i = 0; i < items.length; i++) {
        const item = items[i];
        const job = item.job;
        const choices = item.choices;
        let cardEl = existingById.get(job.id);
        if (cardEl) {
          patchApprovalCardDom(cardEl, job, choices);
        } else {
          cardEl = buildApprovalCardDom(job, choices);
        }
        desiredNodes.push(cardEl);
      }

      const desiredSet = new Set(desiredNodes);
      let cur = host.firstElementChild;
      while (cur) {
        const next = cur.nextElementSibling;
        if (!desiredSet.has(cur)) cur.remove();
        cur = next;
      }
      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const atPos = host.children[i] || null;
        if (atPos !== node) host.insertBefore(node, atPos);
      }
    }

    function renderSurfacedNeedsYou() {
      if (!els.streamInner || store.activeThread.type !== "assistant") return;
      let host = doc.getElementById("surfacedNeedsYouHost");
      if (store.work.needs_you.length === 0) {
        if (host) host.remove();
        return;
      }
      if (!host) {
        host = doc.createElement("div");
        host.id = "surfacedNeedsYouHost";
        els.streamInner.appendChild(host);
      } else if (host.parentNode !== els.streamInner) {
        els.streamInner.appendChild(host);
      }
      const items = store.work.needs_you.map(function (job) {
        return { job: job, choices: job.question_choices };
      });
      patchApprovalHost(host, items);
    }

    function patchToolCardInPlace(wrapper, entry) {
      const cardEl = wrapper.querySelector(".tool-card");
      if (!cardEl) {
        wrapper.innerHTML = buildToolCardHtml(entry);
        return;
      }
      const temp = doc.createElement("div");
      temp.innerHTML = buildToolCardHtml(entry);
      const nextCard = temp.firstElementChild;
      if (!nextCard) return;

      cardEl.className = nextCard.className;

      const curToggle = cardEl.querySelector(".tool-card-toggle");
      const nextToggle = nextCard.querySelector(".tool-card-toggle");
      if (curToggle && nextToggle) {
        curToggle.setAttribute("aria-expanded", nextToggle.getAttribute("aria-expanded") || "false");
        const curGlyph = curToggle.querySelector(".tool-glyph");
        const nextGlyph = nextToggle.querySelector(".tool-glyph");
        if (curGlyph && nextGlyph) {
          curGlyph.className = nextGlyph.className;
          if (curGlyph.textContent !== nextGlyph.textContent) curGlyph.textContent = nextGlyph.textContent;
        }
        const curMain = curToggle.querySelector(".tool-card-main");
        const nextMain = nextToggle.querySelector(".tool-card-main");
        if (curMain && nextMain && curMain.innerHTML !== nextMain.innerHTML) {
          curMain.innerHTML = nextMain.innerHTML;
        }
        const curTail = curToggle.querySelector(".tool-card-tail");
        const nextTail = nextToggle.querySelector(".tool-card-tail");
        if (curTail && nextTail && curTail.innerHTML !== nextTail.innerHTML) {
          curTail.innerHTML = nextTail.innerHTML;
        }
      }

      const curFailed = cardEl.querySelector(".tool-failed-cmd");
      const nextFailed = nextCard.querySelector(".tool-failed-cmd");
      const curBody = cardEl.querySelector(".tool-card-body");
      if (nextFailed) {
        if (curFailed) {
          if (curFailed.textContent !== nextFailed.textContent) curFailed.textContent = nextFailed.textContent;
        } else if (curBody) {
          cardEl.insertBefore(nextFailed, curBody);
        } else {
          cardEl.appendChild(nextFailed);
        }
      } else if (curFailed) {
        curFailed.remove();
      }

      const nextBody = nextCard.querySelector(".tool-card-body");
      if (curBody && nextBody && curBody.innerHTML !== nextBody.innerHTML) {
        curBody.innerHTML = nextBody.innerHTML;
      }
    }

    function patchEntryDom(entry) {
      if (!els.streamInner) return;
      const existing = els.streamInner.querySelector('[data-entry-id="' + escapeSelector(String(entry.id)) + '"]');
      if (existing) {
        if (entry.role === "tool" && existing.classList.contains("entry-tool")) {
          patchToolCardInPlace(existing, entry);
          return;
        }
        existing.replaceWith(buildEntryDom(entry));
        return;
      }
      const next = buildEntryDom(entry);
      const liveHost = doc.getElementById("liveStreamHost");
      const needsHost = doc.getElementById("surfacedNeedsYouHost");
      const anchor = liveHost || needsHost;
      if (anchor && anchor.parentNode === els.streamInner) {
        els.streamInner.insertBefore(next, anchor);
      } else {
        els.streamInner.appendChild(next);
      }
    }

    function cancelScheduledLiveStreamPatch() {
      if (liveStreamRaf != null && typeof win.cancelAnimationFrame === "function") {
        win.cancelAnimationFrame(liveStreamRaf);
        liveStreamRaf = null;
      }
    }

    function scheduleLiveStreamPatch() {
      if (typeof win.requestAnimationFrame !== "function") {
        patchLiveStreamingNodes();
        return;
      }
      if (liveStreamRaf != null) return;
      liveStreamRaf = win.requestAnimationFrame(function () {
        liveStreamRaf = null;
        patchLiveStreamingNodes();
      });
    }

    function patchLiveStreamingNodes() {
      if (!els.streamInner || store.activeThread.type !== "assistant") return;
      const stick = isNearBottom();
      let liveHost = doc.getElementById("liveStreamHost");
      const hasReasoning = store.turn.streaming_reasoning.length > 0;
      const hasText = store.turn.streaming_text.length > 0;
      const showBusy = store.turn.busy && !hasText && !hasReasoning;

      if (!hasReasoning && !hasText && !showBusy) {
        if (liveHost) liveHost.remove();
        return;
      }

      if (!liveHost) {
        liveHost = doc.createElement("div");
        liveHost.id = "liveStreamHost";
        liveHost.className = "entry-row entry-live msg-assistant";
        liveHost.innerHTML =
          '<div class="live-reasoning-slot"></div>' +
          '<div class="live-prose-slot"></div>' +
          '<div class="live-busy-slot"></div>';
        const needsHost = doc.getElementById("surfacedNeedsYouHost");
        if (needsHost && needsHost.parentNode === els.streamInner) {
          els.streamInner.insertBefore(liveHost, needsHost);
        } else {
          els.streamInner.appendChild(liveHost);
        }
      }

      const reasoningSlot = liveHost.querySelector(".live-reasoning-slot");
      const proseSlot = liveHost.querySelector(".live-prose-slot");
      const busySlot = liveHost.querySelector(".live-busy-slot");

      if (reasoningSlot) {
        if (hasReasoning) {
          const isOpen = store.openDisclosures.has("live_reasoning");
          const rawR = store.turn.streaming_reasoning;
          const preview = rawR.replace(/\s+/g, " ").trim();
          const shortPreview = preview.length > 96 ? (preview.slice(0, 95) + "…") : preview;
          let card = reasoningSlot.querySelector(".live-reasoning");
          if (!card) {
            reasoningSlot.innerHTML =
              '<div class="disclosure reasoning-card live-reasoning' + (isOpen ? " open" : "") + '" data-disclosure-key="live_reasoning">' +
                '<button type="button" class="disclosure-toggle reasoning-toggle" data-action="toggle-disclosure" aria-expanded="' + (isOpen ? "true" : "false") + '">' +
                  '<span class="disclosure-chevron" aria-hidden="true">▸</span>' +
                  '<span class="reasoning-tag">Thinking…</span>' +
                  '<span class="reasoning-preview"></span>' +
                "</button>" +
                '<div class="disclosure-body reasoning-disclosure-body"><div class="reasoning-body prose"></div></div>' +
              "</div>";
            card = reasoningSlot.querySelector(".live-reasoning");
          }
          if (card) {
            card.classList.toggle("open", isOpen);
            const toggle = card.querySelector(".reasoning-toggle");
            if (toggle) toggle.setAttribute("aria-expanded", isOpen ? "true" : "false");
            const prevEl = card.querySelector(".reasoning-preview");
            if (prevEl && prevEl.textContent !== shortPreview) prevEl.textContent = shortPreview;
            const bodyEl = card.querySelector(".reasoning-body");
            if (bodyEl) {
              patchStreamingMarkdownContainer(bodyEl, rawR, {
                layoutMode: getEffectiveLayoutMode(store),
                resolveDelegationLabel: resolveDelegationLabel
              }, doc);
            }
          }
        } else if (reasoningSlot.firstElementChild || reasoningSlot.innerHTML) {
          reasoningSlot.innerHTML = "";
        }
      }

      if (proseSlot) {
        if (hasText) {
          let proseEl = proseSlot.firstElementChild;
          if (!proseEl || !proseEl.classList.contains("prose")) {
            proseSlot.innerHTML = "";
            proseEl = doc.createElement("div");
            proseEl.className = "prose";
            proseSlot.appendChild(proseEl);
          }
          patchStreamingMarkdownContainer(proseEl, store.turn.streaming_text, {
            layoutMode: getEffectiveLayoutMode(store),
            resolveDelegationLabel: resolveDelegationLabel
          }, doc);
        } else if (proseSlot.firstElementChild || proseSlot.innerHTML) {
          proseSlot.innerHTML = "";
        }
      }

      if (busySlot) {
        if (showBusy) {
          const phaseTxt = store.turn.phase === "thinking" ? "Thinking…" : "Working…";
          if (busySlot._renderedPhase !== phaseTxt) {
            busySlot.innerHTML = '<div class="stream-indicator"><span class="dot pulse" aria-hidden="true"></span><span>' + escapeHtml(phaseTxt) + "</span></div>";
            busySlot._renderedPhase = phaseTxt;
          }
        } else if (busySlot._renderedPhase != null || busySlot.innerHTML) {
          busySlot.innerHTML = "";
          busySlot._renderedPhase = null;
        }
      }

      if (stick) scrollToBottom(false);
    }

    function entryRenderSignature(entry) {
      return [
        entry.role || "",
        entry.pending ? "1" : "0",
        entry.text || "",
        entry.delegation_id || "",
        entry.tool_card ? JSON.stringify(entry.tool_card) : "",
        entry.attachments ? JSON.stringify(entry.attachments) : ""
      ].join("\u0000");
    }

    function renderAssistantStream(autoScroll, opts) {
      if (!els.streamInner) return;
      const options = opts || {};
      const stick = autoScroll && isNearBottom();
      const wasAssistant = els.streamInner.classList.contains("stream-assistant");
      els.streamInner.classList.add("stream-assistant");

      const isEmpty = (
        store.entries.length === 0 &&
        store.failedSubmissions.length === 0 &&
        !store.turn.busy &&
        store.work.needs_you.length === 0
      );

      if (isEmpty) {
        cancelScheduledLiveStreamPatch();
        els.streamInner.innerHTML = "";
        const empty = doc.createElement("div");
        empty.className = "empty-state";
        empty.innerHTML =
          '<span class="brand-glyph empty-state-glyph" aria-hidden="true">⋔</span>' +
          '<p class="empty-state-title">Simplex Assistant</p>' +
          '<p class="empty-state-sub">Start a conversation or switch to a delegation in the rail.</p>';
        els.streamInner.appendChild(empty);
        return;
      }

      // Preserve existing #surfacedNeedsYouHost across full rebuilds so focused approval inputs survive!
      const existingNeedsHost = doc.getElementById("surfacedNeedsYouHost");
      if (!wasAssistant || options.forceRebuild) {
        cancelScheduledLiveStreamPatch();
        let child = els.streamInner.firstElementChild;
        while (child) {
          const next = child.nextElementSibling;
          if (child !== existingNeedsHost) child.remove();
          child = next;
        }
      } else {
        const emptyEl = els.streamInner.querySelector(".empty-state");
        if (emptyEl) emptyEl.remove();
      }

      // Index existing entry & failed-submission DOM nodes by key so completed blocks aren't rebuilt
      const existingEntries = new Map();
      const existingFailed = new Map();
      for (let i = 0; i < els.streamInner.children.length; i++) {
        const el = els.streamInner.children[i];
        const eid = el.getAttribute("data-entry-id");
        if (eid != null) existingEntries.set(eid, el);
        const fid = el.getAttribute("data-failed-id");
        if (fid != null) existingFailed.set(fid, el);
      }

      const desiredNodes = [];
      for (let i = 0; i < store.entries.length; i++) {
        const entry = store.entries[i];
        const eid = entry.id != null ? String(entry.id) : ("idx_" + i);
        const sig = entryRenderSignature(entry);
        let el = existingEntries.get(eid);
        if (el) {
          if (el._renderSig !== sig) {
            if (entry.role === "tool" && el.classList.contains("entry-tool")) {
              patchToolCardInPlace(el, entry);
              el._renderSig = sig;
            } else {
              const built = buildEntryDom(entry);
              built._renderSig = sig;
              el.replaceWith(built);
              el = built;
            }
          }
        } else {
          el = buildEntryDom(entry);
          el._renderSig = sig;
        }
        desiredNodes.push(el);
      }

      for (let i = 0; i < store.failedSubmissions.length; i++) {
        const failed = store.failedSubmissions[i];
        let el = existingFailed.get(failed.submission_id);
        if (!el) {
          el = buildFailedSubmissionDom(failed);
        }
        desiredNodes.push(el);
      }

      const liveHost = doc.getElementById("liveStreamHost");
      if (liveHost && liveHost.parentNode === els.streamInner) desiredNodes.push(liveHost);
      if (existingNeedsHost && existingNeedsHost.parentNode === els.streamInner) desiredNodes.push(existingNeedsHost);

      const desiredSet = new Set(desiredNodes);
      let child = els.streamInner.firstElementChild;
      while (child) {
        const next = child.nextElementSibling;
        if (!desiredSet.has(child)) child.remove();
        child = next;
      }

      for (let i = 0; i < desiredNodes.length; i++) {
        const node = desiredNodes[i];
        const atPos = els.streamInner.children[i] || null;
        if (atPos !== node) els.streamInner.insertBefore(node, atPos);
      }

      patchLiveStreamingNodes();
      renderSurfacedNeedsYou();

      if (stick) scrollToBottom(false);
    }

    function renderDelegationStream() {
      if (!els.streamInner || store.activeThread.type !== "delegation") return;
      cancelScheduledLiveStreamPatch();
      els.streamInner.classList.remove("stream-assistant");
      const id = store.activeThread.id;
      const summary = findWorkJob(id);
      const detail = store.delegationDetails.get(id);
      const data = Object.assign({}, summary || {}, detail || { id: id });
      const loading = store.delegationLoading.has(id) && !detail;
      const handle = data.handle || (data.numeric_id ? "#" + data.numeric_id : data.id);
      const state = data.state || data.own_state || "";
      const isActive = state === "running" || state === "queued" || state === "waiting" || state === "needs_you" || state === "paused" || state === "scheduled";

      const metaParts = [];
      if (handle) metaParts.push(handle);
      const effRev = (data.guard && data.guard.rev != null) ? data.guard.rev : data.rev;
      const branchLabel = data.branch || data.branch_name;
      const placeLabel = data.cwd || data.place;
      if (effRev != null) metaParts.push("rev " + effRev);
      if (data.isolation) metaParts.push(data.isolation);
      if (branchLabel) metaParts.push(branchLabel);
      if (placeLabel) metaParts.push(placeLabel);
      if (data.model_name) {
        metaParts.push(data.model_name + (data.reasoning_effort ? " · " + data.reasoning_effort : ""));
      }

      const tabs = buildReviewTabsForDelegation(detail, summary);
      const artifactsHtml = tabs.length > 0 ? (
        '<div class="delegation-section-heading">Artifacts &amp; Inspection</div>' +
        '<div class="artifact-list">' +
          tabs.map(function (tab) {
            const diffStat = tab.kind === "diff" ? countDiffStats(tab.content) : null;
            const noteCount = store.reviewNotes.filter(function (n) {
              return n.threadId === id && n.tabId === tab.id;
            }).length;
            return (
              '<button type="button" class="artifact-row" data-action="open-review" data-tab-id="' + escapeHtml(tab.id) + '">' +
                '<span class="artifact-row-left">' +
                  '<span class="artifact-glyph" aria-hidden="true">' + (tab.kind === "diff" ? "±" : "≡") + "</span>" +
                  '<span class="artifact-name">' + escapeHtml(tab.title) + "</span>" +
                "</span>" +
                '<span class="artifact-row-right">' +
                  (diffStat ? (
                    '<span class="artifact-diff-stat">' +
                      '<span class="diff-plus">+' + diffStat.added + "</span>" +
                      '<span class="diff-minus">-' + diffStat.removed + "</span>" +
                    "</span>"
                  ) : "") +
                  (noteCount > 0 ? '<span class="artifact-meta">' + noteCount + (noteCount === 1 ? " note" : " notes") + "</span>" : "") +
                  '<span class="artifact-chevron" aria-hidden="true">›</span>' +
                "</span>" +
              "</button>"
            );
          }).join("") +
        "</div>"
      ) : "";

      const actionBtns = [];
      actionBtns.push('<button type="button" class="quiet-btn" data-action="open-review">Inspect / Review</button>');
      const actions = data.actions && typeof data.actions === "object" ? data.actions : null;
      const canHandle = actions ? Boolean(actions.handle) : state === "ready";
      const canWake = actions ? Boolean(actions.run_now || actions.snooze || actions.drop) : (state === "scheduled" || Boolean(data.is_wake));
      const canCancel = actions ? Boolean(actions.cancel) : isActive;
      const revAttr = effRev != null ? ' data-rev="' + escapeHtml(String(effRev)) + '"' : "";

      if (canHandle) {
        actionBtns.push(
          '<button type="button" class="btn-approve" data-action="delegation-done" data-delegation-id="' +
          escapeHtml(id) + '"' + revAttr +
          ">Mark done</button>"
        );
      }
      if (canWake) {
        if (!actions || actions.run_now) {
          actionBtns.push('<button type="button" class="quiet-btn" data-action="wake-control" data-delegation-id="' + escapeHtml(id) + '" data-wake-action="run_now">Run now</button>');
        }
        if (!actions || actions.snooze) {
          actionBtns.push('<button type="button" class="quiet-btn" data-action="wake-control" data-delegation-id="' + escapeHtml(id) + '" data-wake-action="snooze">Snooze 30m</button>');
        }
        if (!actions || actions.drop) {
          actionBtns.push('<button type="button" class="btn-deny" data-action="wake-control" data-delegation-id="' + escapeHtml(id) + '" data-wake-action="drop">Drop</button>');
        }
      } else if (canCancel) {
        actionBtns.push(
          '<button type="button" class="btn-deny" data-action="delegation-cancel" data-delegation-id="' +
          escapeHtml(id) + '"' + revAttr +
          ">Cancel</button>"
        );
      }

      const detailChoices = (data.question && Array.isArray(data.question.choices)) ? data.question.choices : data.question_choices;
      const errorHtml = (data.error && data.error !== data.outcome) ? (
        '<div class="delegation-section-heading">Error</div>' +
        '<div class="notice-row">' + escapeHtml(data.error) + "</div>"
      ) : "";

      const outcomeHtml = data.outcome ? (
        '<div class="delegation-section-heading">Outcome</div>' +
        '<div class="prose">' + renderProseMarkdown(data.outcome) + "</div>"
      ) : "";

      const events = Array.isArray(data.events) ? data.events : [];
      const timelineHtml = events.length > 0 ? (
        '<div class="delegation-section-heading">Worker Transcript</div>' +
        '<div class="delegation-timeline">' +
          events.map(function (ev) {
            const kind = ev.kind || "status";
            const ts = formatTimestamp(ev.timestamp_ms);
            return (
              '<div class="timeline-event kind-' + escapeHtml(kind) + '">' +
                '<div class="timeline-head">' +
                  '<span class="timeline-kind">' + escapeHtml(eventKindLabel(kind)) + "</span>" +
                  (ts ? '<span class="timeline-time">' + escapeHtml(ts) + "</span>" : "") +
                "</div>" +
                (ev.text ? '<div class="timeline-body prose">' + renderProseMarkdown(ev.text) + "</div>" : "") +
              "</div>"
            );
          }).join("") +
        "</div>"
      ) : (loading ? '<div class="notice-row">Loading delegation history…</div>' : "");

      const topHtml =
        '<div class="delegation-hero">' +
          '<h1 class="delegation-title">' + escapeHtml(data.title || id) + "</h1>" +
          (metaParts.length ? '<div class="delegation-meta">' + escapeHtml(metaParts.join(" · ")) + "</div>" : "") +
          (data.goal && data.goal !== data.title ? '<div class="delegation-goal prose">' + renderProseMarkdown(data.goal) + "</div>" : "") +
          (data.progress ? '<div class="delegation-progress">' + escapeHtml(data.progress) + "</div>" : "") +
          '<div class="delegation-actions">' + actionBtns.join("") + "</div>" +
        "</div>";

      const bottomHtml = errorHtml + artifactsHtml + outcomeHtml + timelineHtml;

      // Preserve #delegationApprovalHost in place so live detail refreshes never wipe a focused approval note
      let shell = els.streamInner.querySelector('.delegation-shell[data-thread-id="' + escapeSelector(id) + '"]');
      if (!shell) {
        els.streamInner.innerHTML = "";
        shell = doc.createElement("div");
        shell.className = "delegation-shell";
        shell.setAttribute("data-thread-id", id);
        shell.innerHTML =
          '<div class="delegation-top-slot"></div>' +
          '<div id="delegationApprovalHost"></div>' +
          '<div class="delegation-bottom-slot"></div>';
        els.streamInner.appendChild(shell);
      }

      const topSlot = shell.querySelector(".delegation-top-slot");
      const approvalHost = shell.querySelector("#delegationApprovalHost");
      const bottomSlot = shell.querySelector(".delegation-bottom-slot");
      if (topSlot && topSlot.innerHTML !== topHtml) topSlot.innerHTML = topHtml;
      if (approvalHost) {
        patchApprovalHost(approvalHost, state === "needs_you" ? [{ job: data, choices: detailChoices }] : []);
      }
      if (bottomSlot && bottomSlot.innerHTML !== bottomHtml) bottomSlot.innerHTML = bottomHtml;
    }

    function isEditableElement(el) {
      if (!el) return false;
      const tag = String(el.tagName || "").toUpperCase();
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true;
      return Boolean(el.isContentEditable);
    }

    function composerMaxHeightPx() {
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;
      const isMobileActive = Boolean(
        isMobile &&
        els.app &&
        (els.app.classList.contains("mobile-composer-focused") || els.app.classList.contains("mobile-kb-open"))
      );
      if (isMobileActive) {
        const vh = (win.visualViewport && win.visualViewport.height) || win.innerHeight || 640;
        return Math.max(44, Math.min(116, Math.floor(vh * 0.26)));
      }
      return 180;
    }

    function autoResizeComposer() {
      if (!els.composerInput) return;
      els.composerInput.style.height = "auto";
      els.composerInput.style.height = Math.min(els.composerInput.scrollHeight, composerMaxHeightPx()) + "px";
    }

    function cancelPendingMobileScroll() {
      if (mobileScrollRaf != null && typeof win.cancelAnimationFrame === "function") {
        win.cancelAnimationFrame(mobileScrollRaf);
        mobileScrollRaf = null;
      }
      if (mobileScrollTimer) {
        win.clearTimeout(mobileScrollTimer);
        mobileScrollTimer = null;
      }
    }

    function keepLatestMessageVisibleOnMobile(smooth) {
      cancelPendingMobileScroll();
      if (!streamPinnedToBottom || !els.stream) return;
      const runScroll = function () {
        mobileScrollRaf = null;
        if (streamPinnedToBottom) scrollToBottom(smooth);
      };
      if (typeof win.requestAnimationFrame === "function") {
        mobileScrollRaf = win.requestAnimationFrame(runScroll);
      } else {
        runScroll();
      }
      mobileScrollTimer = win.setTimeout(function () {
        mobileScrollTimer = null;
        if (streamPinnedToBottom) scrollToBottom(false);
      }, 120);
    }

    function scheduleMobileViewportSync(opts) {
      if (opts && opts.keepBottom) mobileViewportPendingKeepBottom = true;
      if (typeof win.requestAnimationFrame !== "function") {
        const keep = mobileViewportPendingKeepBottom;
        mobileViewportPendingKeepBottom = false;
        syncMobileViewportState({ keepBottom: keep });
        return;
      }
      if (mobileViewportRaf != null) return;
      mobileViewportRaf = win.requestAnimationFrame(function () {
        mobileViewportRaf = null;
        const keep = mobileViewportPendingKeepBottom;
        mobileViewportPendingKeepBottom = false;
        syncMobileViewportState({ keepBottom: keep });
      });
    }

    function syncMobileViewportState(opts) {
      const options = opts || {};
      if (!els.app) return;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;

      if (!isMobile) {
        cancelPendingMobileScroll();
        mobileComposerFocused = false;
        mobileKbWasOpen = false;
        els.app.classList.remove("mobile-composer-focused", "mobile-kb-open");
        if (doc.documentElement && doc.documentElement.style) {
          doc.documentElement.style.removeProperty("--vvh");
        }
        syncRailInertState();
        autoResizeComposer();
        return;
      }

      const vv = win.visualViewport;
      const scale = (vv && typeof vv.scale === "number" && vv.scale > 0) ? vv.scale : 1;
      const isPinchZoomed = Math.abs(scale - 1) > 0.03;
      const currentVh = (vv && typeof vv.height === "number" && vv.height > 0)
        ? vv.height
        : win.innerHeight;
      const currentVw = (vv && typeof vv.width === "number" && vv.width > 0)
        ? vv.width
        : win.innerWidth;

      if (!isPinchZoomed) {
        if (Math.abs(currentVw - mobileBaselineViewportWidth) > 80 || mobileBaselineViewportHeight === 0) {
          mobileBaselineViewportWidth = currentVw;
          mobileBaselineViewportHeight = Math.max(win.innerHeight || 0, currentVh || 0);
        } else if (!mobileComposerFocused && currentVh > mobileBaselineViewportHeight) {
          mobileBaselineViewportHeight = currentVh;
        } else if (win.innerHeight > mobileBaselineViewportHeight) {
          mobileBaselineViewportHeight = win.innerHeight;
        }

        if (doc.documentElement && doc.documentElement.style && currentVh > 0) {
          doc.documentElement.style.setProperty("--vvh", Math.round(currentVh) + "px");
        }
      }

      const editableFocused = isEditableElement(doc.activeElement);
      const shrunkFromInner = vv ? (win.innerHeight - vv.height > 110) : false;
      const shrunkFromBaseline = mobileBaselineViewportHeight - currentVh > 110;
      // Separate focus, keyboard occlusion, and pinch-zoom:
      // only treat as soft keyboard open when scale ≈ 1, editable is focused (or composer focused), and height actually occluded.
      const kbOpen = Boolean(
        !isPinchZoomed &&
        (editableFocused || mobileComposerFocused) &&
        (shrunkFromInner || shrunkFromBaseline)
      );

      // Handle Android Back dismissing the soft keyboard while composerInput retains DOM focus
      const kbJustClosed = mobileKbWasOpen && !kbOpen && !isPinchZoomed;
      if (kbJustClosed && mobileComposerFocused) {
        mobileComposerFocused = false;
        if (els.composerInput && doc.activeElement === els.composerInput && typeof els.composerInput.blur === "function") {
          els.composerInput.blur();
        }
      }

      els.app.classList.toggle("mobile-composer-focused", mobileComposerFocused && !isPinchZoomed);
      els.app.classList.toggle("mobile-kb-open", kbOpen);
      syncRailInertState();
      autoResizeComposer();

      if (kbOpen && vv && vv.offsetTop > 0 && !isPinchZoomed && typeof win.scrollTo === "function") {
        win.scrollTo(0, 0);
      }

      const kbJustOpened = kbOpen && !mobileKbWasOpen;
      mobileKbWasOpen = kbOpen;

      if (kbJustOpened || (options.keepBottom && !isPinchZoomed && (mobileComposerFocused || kbOpen))) {
        keepLatestMessageVisibleOnMobile(kbJustOpened);
      }
    }

    function syncComposerFromStore() {
      if (!els.composerInput) return;
      if (els.composerInput.value !== store.draft.text) {
        els.composerInput.value = store.draft.text;
        autoResizeComposer();
      }
      renderComposerControls();
    }

    function renderComposerMeta() {
      if (!els.modelLabel) return;
      if (store.activeThread.type === "delegation") {
        const job = store.delegationDetails.get(store.activeThread.id) || findWorkJob(store.activeThread.id);
        const handle = (job && (job.handle || (job.numeric_id ? "#" + job.numeric_id : job.id))) || store.activeThread.id;
        els.modelLabel.textContent = "Steering " + handle;
        if (els.composerInput) {
          els.composerInput.placeholder = job && job.state === "needs_you"
            ? ("Reply or steer " + handle + "…")
            : ("Steer " + handle + "…");
        }
      } else {
        const parts = [store.model || "Simplex", store.effort].filter(Boolean);
        els.modelLabel.textContent = parts.join(" · ");
        if (els.composerInput) {
          els.composerInput.placeholder = "Message Simplex…";
        }
      }
      renderComposerControls();
    }

    function revokePreviewUrl(item) {
      if (item && item.previewUrl && win.URL && typeof win.URL.revokeObjectURL === "function") {
        try { win.URL.revokeObjectURL(item.previewUrl); } catch (_) {}
      }
    }

    function renderPendingAttachments() {
      if (!els.composerAttachments) return;
      const isAssistant = store.activeThread.type === "assistant";
      if (!isAssistant || store.pendingAttachments.length === 0) {
        els.composerAttachments.classList.add("hidden");
        els.composerAttachments.innerHTML = "";
        return;
      }
      els.composerAttachments.classList.remove("hidden");
      const html = [];
      for (const item of store.pendingAttachments) {
        const displayName = (item.meta && item.meta.name) || item.name || "file";
        const sizeVal = (item.meta && typeof item.meta.size === "number") ? item.meta.size : item.size;
        const imgSrc = item.previewUrl || (item.meta && item.meta.is_image && isSafeUploadUrl(item.meta.url) ? item.meta.url : "");
        const metaText = item.status === "uploading"
          ? "Uploading…"
          : (item.status === "error" ? (item.error || "Upload failed") : formatBytes(sizeVal));
        const chipClass = "pending-att-chip" + (item.status === "uploading" ? " uploading" : "") + (item.status === "error" ? " error" : "");
        const thumbHtml = imgSrc
          ? '<img class="pending-att-thumb" src="' + escapeHtml(imgSrc) + '" alt="' + escapeHtml(displayName) + '" />'
          : '<span class="pending-att-icon" aria-hidden="true">' + buildFileIconSvg() + "</span>";
        html.push(
          '<div class="' + chipClass + '" data-pending-att="' + escapeHtml(item.localId) + '">' +
            thumbHtml +
            '<span class="pending-att-info">' +
              '<span class="pending-att-name" title="' + escapeHtml(displayName) + '">' + escapeHtml(displayName) + "</span>" +
              '<span class="pending-att-meta">' + escapeHtml(metaText) + "</span>" +
            "</span>" +
            '<button type="button" class="pending-att-remove" data-action="remove-attachment" data-att-id="' +
              escapeHtml(item.localId) + '" aria-label="Remove ' + escapeHtml(displayName) + '">×</button>' +
          "</div>"
        );
      }
      els.composerAttachments.innerHTML = html.join("");
    }

    function removePendingAttachment(localId) {
      const idx = store.pendingAttachments.findIndex(function (a) { return a.localId === localId; });
      if (idx < 0) return;
      const removed = store.pendingAttachments.splice(idx, 1)[0];
      revokePreviewUrl(removed);
      renderPendingAttachments();
      renderComposerControls();
    }

    function clearPendingAttachments() {
      for (const item of store.pendingAttachments) {
        revokePreviewUrl(item);
      }
      store.pendingAttachments = [];
      renderPendingAttachments();
      renderComposerControls();
    }

    function fallbackFilenameForMime(mime) {
      if (mime === "image/png") return "pasted-image.png";
      if (mime === "image/jpeg") return "pasted-image.jpg";
      if (mime === "image/webp") return "pasted-image.webp";
      if (mime === "image/gif") return "pasted-image.gif";
      return "attachment.bin";
    }

    async function uploadSingleFile(file) {
      const mime = file.type || "application/octet-stream";
      const fileName = file.name && file.name.trim() ? file.name.trim() : fallbackFilenameForMime(mime);
      const isLikelyImage = /^image\/(png|jpeg|webp|gif)$/i.test(mime);
      const previewUrl = (isLikelyImage && win.URL && typeof win.URL.createObjectURL === "function")
        ? win.URL.createObjectURL(file)
        : "";
      const item = {
        localId: generateId("att"),
        name: fileName,
        mime: mime,
        size: typeof file.size === "number" ? file.size : 0,
        status: "uploading",
        error: null,
        previewUrl: previewUrl,
        meta: null
      };

      if (item.size > MAX_UPLOAD_BYTES) {
        item.status = "error";
        item.error = "Exceeds 20 MiB limit";
        store.pendingAttachments.push(item);
        renderPendingAttachments();
        renderComposerControls();
        showToast(fileName + " exceeds 20 MiB limit.");
        return;
      }

      store.pendingAttachments.push(item);
      renderPendingAttachments();
      renderComposerControls();

      try {
        const res = await win.fetch("/api/uploads", {
          method: "POST",
          credentials: "same-origin",
          headers: {
            "Content-Type": mime,
            "X-Filename": encodeURIComponent(fileName)
          },
          body: file
        });
        if (res.status === 401) {
          item.status = "error";
          item.error = "Sign in required";
          showAuthGate("Session expired. Sign in again.");
        } else if (res.status === 413) {
          item.status = "error";
          item.error = "Too large (max 20 MiB)";
        } else if (!res.ok) {
          let errMsg = "Upload failed";
          try {
            const errJson = await res.json();
            if (errJson && (errJson.message || errJson.error)) {
              errMsg = errJson.message || errJson.error;
            }
          } catch (_) {}
          item.status = "error";
          item.error = errMsg;
        } else {
          const data = await res.json();
          if (data && data.id && isSafeUploadUrl(data.url)) {
            item.status = "ready";
            item.meta = data;
            item.name = data.name || fileName;
            item.size = typeof data.size === "number" ? data.size : item.size;
            if (!data.is_image && item.previewUrl) {
              revokePreviewUrl(item);
              item.previewUrl = "";
            }
          } else {
            item.status = "error";
            item.error = "Invalid upload response";
          }
        }
      } catch (_) {
        item.status = "error";
        item.error = "Network error";
      }

      renderPendingAttachments();
      renderComposerControls();
    }

    function handleFilesSelected(fileList) {
      if (!fileList || fileList.length === 0) return;
      if (store.activeThread.type !== "assistant") {
        showToast("Attachments are only supported in the Assistant thread.");
        return;
      }
      const files = Array.from(fileList);
      for (const file of files) {
        if (store.pendingAttachments.length >= MAX_ATTACHMENTS) {
          showToast("Maximum " + MAX_ATTACHMENTS + " attachments per message.");
          break;
        }
        uploadSingleFile(file);
      }
    }

    function renderComposerControls() {
      const isAssistant = store.activeThread.type === "assistant";
      const hasInput = Boolean(els.composerInput && els.composerInput.value.trim().length > 0);
      const hasNotes = getThreadReviewNotes().length > 0;
      const readyAttachments = store.pendingAttachments.filter(function (a) { return a.status === "ready" && a.meta; });
      const hasUploading = store.pendingAttachments.some(function (a) { return a.status === "uploading"; });

      if (els.attachBtn) {
        els.attachBtn.classList.toggle("hidden", !isAssistant);
      }
      if (els.stopBtn) {
        els.stopBtn.classList.toggle("hidden", !(isAssistant && store.turn.busy));
      }
      if (els.sendBtn) {
        els.sendBtn.disabled = hasUploading || !(hasInput || hasNotes || (isAssistant && readyAttachments.length > 0));
      }
      renderPendingAttachments();
      renderDeepenControls();
    }

    function renderDeepenControls() {
      const isAssistant = store.activeThread.type === "assistant";
      const d = store.deepen;
      const hasDraft = Boolean(els.composerInput && els.composerInput.value.trim().length > 0);

      if (els.deepenStartBtn) {
        const showStart = isAssistant && d.available && !d.running && hasDraft;
        els.deepenStartBtn.classList.toggle("hidden", !showStart);
      }

      if (els.deepenStrip) {
        const showStrip = isAssistant && (d.running || d.can_undo);
        els.deepenStrip.classList.toggle("hidden", !showStrip);
        if (els.deepenStripDot) {
          els.deepenStripDot.className = d.running ? "dot pulse" : "dot live";
        }
        if (els.deepenStripText) {
          if (d.running) {
            const countSuffix = d.tool_count > 0 ? " (" + d.tool_count + " tools)" : "";
            els.deepenStripText.textContent = (d.activity || "Deepening prompt…") + countSuffix;
          } else if (d.can_undo) {
            els.deepenStripText.textContent = "Prompt deepened";
          }
        }
        if (els.deepenCancelBtn) els.deepenCancelBtn.classList.toggle("hidden", !d.running);
        if (els.deepenUndoBtn) els.deepenUndoBtn.classList.toggle("hidden", !(!d.running && d.can_undo));
      }
    }

    function scheduleDraftSync() {
      if (store.activeThread.type !== "assistant") return;
      const text = els.composerInput ? els.composerInput.value : "";
      const cursor = els.composerInput ? (els.composerInput.selectionStart || text.length) : text.length;
      setLocalDraft(store, text, cursor);

      if (draftDebounceTimer) win.clearTimeout(draftDebounceTimer);
      draftDebounceTimer = win.setTimeout(function () {
        draftDebounceTimer = null;
        if (store.activeThread.type !== "assistant") return;
        // Track inflight send WITHOUT clearing store.draft.dirty (cleared only on server ack)
        markDraftSent(store, store.draft.text, store.draft.cursor);
        sendOp({
          op: "draft_update",
          text: store.draft.text,
          cursor: store.draft.cursor,
          base_rev: store.draft.rev,
          client_id: store.clientId
        });
      }, DRAFT_DEBOUNCE_MS);
    }

    function currentThreadId() {
      return store.activeThread.type === "delegation" ? store.activeThread.id : "assistant";
    }

    function getThreadReviewNotes() {
      const tid = currentThreadId();
      return store.reviewNotes.filter(function (n) { return n.threadId === tid; });
    }

    function renderReviewNotesTray() {
      const notes = getThreadReviewNotes();
      if (!els.reviewNotesTray) return;
      els.reviewNotesTray.classList.toggle("has-notes", notes.length > 0);
      if (els.traySummaryLabel) {
        els.traySummaryLabel.textContent = notes.length + (notes.length === 1 ? " review note attached" : " review notes attached");
      }
      if (els.trayList) {
        els.trayList.innerHTML = notes.map(function (note) {
          return (
            '<div class="tray-row">' +
              '<button type="button" class="tray-note-btn" data-action="jump-note" data-note-id="' + escapeHtml(note.id) + '">' +
                '<span class="tray-note-glyph" aria-hidden="true">◆</span>' +
                '<span class="tray-note-anchor">' + escapeHtml(note.tabTitle + (note.anchorLabel ? " · " + note.anchorLabel : "")) + "</span>" +
                '<span class="tray-note-snippet">' + escapeHtml(note.body) + "</span>" +
              "</button>" +
              '<button type="button" class="tray-note-del" data-action="delete-note" data-note-id="' + escapeHtml(note.id) + '" aria-label="Remove note">×</button>' +
            "</div>"
          );
        }).join("");
      }
      renderComposerControls();
      syncReviewFooter();
    }

    function syncReviewFooter() {
      const notes = getThreadReviewNotes();
      if (els.commentCountBtn) {
        els.commentCountBtn.textContent = notes.length + (notes.length === 1 ? " note" : " notes");
        els.commentCountBtn.classList.toggle("has-notes", notes.length > 0);
      }
      if (els.reviewFooter) {
        els.reviewFooter.classList.toggle("has-notes", notes.length > 0);
      }
      if (els.reviewAttachedCount) {
        els.reviewAttachedCount.textContent = notes.length + (notes.length === 1 ? " note attached" : " notes attached");
      }
      if (els.reviewDraftHint) {
        const draftLen = els.composerInput ? els.composerInput.value.trim().length : 0;
        els.reviewDraftHint.textContent = draftLen > 0 ? "+ composer draft" : "";
      }
    }

    function openReviewSheet(preferredTabId, focusNoteId) {
      if (store.activeThread.type === "delegation") {
        const id = store.activeThread.id;
        reviewTabs = buildReviewTabsForDelegation(store.delegationDetails.get(id), findWorkJob(id));
      } else {
        const latestAssistant = store.entries.slice().reverse().find(function (e) { return e.role === "assistant"; });
        reviewTabs = [{
          id: "tab_latest",
          title: "Latest Output",
          kind: "doc",
          path: "Assistant",
          content: latestAssistant ? latestAssistant.text : "No output to review."
        }];
      }

      if (preferredTabId && reviewTabs.some(function (t) { return t.id === preferredTabId; })) {
        activeReviewTabId = preferredTabId;
      } else if (!reviewTabs.some(function (t) { return t.id === activeReviewTabId; })) {
        activeReviewTabId = reviewTabs[0] ? reviewTabs[0].id : "";
      }

      activeNoteId = focusNoteId || "";
      editingAnchor = null;

      if (els.reviewBackdrop) {
        els.reviewBackdrop.classList.add("open");
        els.reviewBackdrop.setAttribute("aria-hidden", "false");
      }
      renderReviewTabs();
      renderReviewStage();
      syncReviewFooter();
    }

    function closeReviewSheet() {
      editingAnchor = null;
      if (els.reviewBackdrop) {
        els.reviewBackdrop.classList.remove("open");
        els.reviewBackdrop.setAttribute("aria-hidden", "true");
      }
      renderReviewNotesTray();
      if (store.activeThread.type === "delegation") {
        renderDelegationStream();
      }
    }

    function renderReviewTabs() {
      if (!els.reviewTabs) return;
      const tid = currentThreadId();
      els.reviewTabs.innerHTML = reviewTabs.map(function (tab) {
        const count = store.reviewNotes.filter(function (n) {
          return n.threadId === tid && n.tabId === tab.id;
        }).length;
        const active = tab.id === activeReviewTabId;
        return (
          '<button type="button" class="art-tab' + (active ? " active" : "") + '" role="tab" data-action="select-review-tab" data-tab-id="' +
          escapeHtml(tab.id) + '" aria-selected="' + (active ? "true" : "false") + '">' +
            "<span>" + escapeHtml(tab.title) + "</span>" +
            (count > 0 ? '<span class="tab-count">' + count + "</span>" : "") +
          "</button>"
        );
      }).join("");
    }

    function renderInlineCommentsHtml(tabId, anchorKey, anchorLabel) {
      const tid = currentThreadId();
      const matching = store.reviewNotes.filter(function (n) {
        return n.threadId === tid && n.tabId === tabId && n.anchorKey === anchorKey;
      });
      let html = matching.map(function (note) {
        if (editingAnchor && editingAnchor.noteId === note.id) {
          return renderInlineEditorHtml(editingAnchor, note.body);
        }
        return (
          '<div class="inline-comment-card' + (activeNoteId === note.id ? " active" : "") +
          '" data-action="edit-note" data-note-id="' + escapeHtml(note.id) + '">' +
            '<div class="inline-comment-meta">' +
              "<span>" + escapeHtml(note.anchorLabel || anchorLabel) + "</span>" +
              '<span class="inline-comment-actions">' +
                '<button type="button" class="ann-del" data-action="delete-note" data-note-id="' + escapeHtml(note.id) + '" aria-label="Delete note">×</button>' +
              "</span>" +
            "</div>" +
            "<div>" + escapeHtml(note.body) + "</div>" +
          "</div>"
        );
      }).join("");

      if (editingAnchor && !editingAnchor.noteId && editingAnchor.tabId === tabId && editingAnchor.anchorKey === anchorKey) {
        html += renderInlineEditorHtml(editingAnchor, "");
      }
      return html;
    }

    function renderInlineEditorHtml(anchor, initialBody) {
      return (
        '<div class="inline-editor" data-inline-editor="true">' +
          '<div class="inline-comment-meta"><span>Note on ' + escapeHtml(anchor.anchorLabel) + "</span></div>" +
          '<textarea id="inlineNoteTextarea" placeholder="Add review note…">' + escapeHtml(initialBody || "") + "</textarea>" +
          '<div class="inline-editor-actions">' +
            (anchor.noteId ? '<button type="button" class="btn-danger-quiet" data-action="delete-note" data-note-id="' + escapeHtml(anchor.noteId) + '">Delete</button>' : "") +
            '<button type="button" class="btn-secondary" data-action="cancel-inline-note">Cancel</button>' +
            '<button type="button" class="btn-primary" data-action="save-inline-note">Save note</button>' +
          "</div>" +
        "</div>"
      );
    }

    function renderReviewStage() {
      if (!els.reviewStage) return;
      const tab = reviewTabs.find(function (t) { return t.id === activeReviewTabId; }) || reviewTabs[0];
      if (!tab) {
        els.reviewStage.innerHTML = "";
        return;
      }

      const tid = currentThreadId();

      if (tab.kind === "diff") {
        const lines = String(tab.content || "").split("\n");
        let rowsHtml = "";
        lines.forEach(function (line, idx) {
          const ln = idx + 1;
          const anchorKey = "line_" + ln;
          const anchorLabel = "L" + ln;
          const hasAnn = store.reviewNotes.some(function (n) {
            return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
          });
          let cls = "diff-row";
          if (line.startsWith("+") && !line.startsWith("+++")) cls += " add";
          else if (line.startsWith("-") && !line.startsWith("---")) cls += " del";
          else if (line.startsWith("@@")) cls += " hunk";
          if (hasAnn) cls += " has-ann";

          rowsHtml +=
            '<div class="' + cls + '">' +
              '<button type="button" class="diff-gutter-btn" data-action="start-note" data-tab-id="' + escapeHtml(tab.id) +
              '" data-anchor-key="' + anchorKey + '" data-anchor-label="' + anchorLabel +
              '" data-quote="' + escapeHtml(line.slice(0, 120)) + '" title="Add note on ' + anchorLabel + '">+</button>' +
              '<span class="diff-ln">' + ln + "</span>" +
              '<span class="diff-code">' + escapeHtml(line) + "</span>" +
            "</div>" +
            renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel);
        });

        els.reviewStage.innerHTML =
          (tab.path ? '<div class="diff-file-name">' + escapeHtml(tab.path) + "</div>" : "") +
          '<div class="diff-table">' + rowsHtml + "</div>";
      } else if (tab.kind === "sections") {
        const sections = tab.sections || [];
        els.reviewStage.innerHTML =
          '<article class="doc-article">' +
            sections.map(function (sec, idx) {
              const anchorKey = "sec_" + idx;
              const anchorLabel = sec.label || ("Section " + (idx + 1));
              const hasAnn = store.reviewNotes.some(function (n) {
                return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
              });
              return (
                '<div class="doc-block-wrap' + (hasAnn ? " has-ann" : "") + '">' +
                  '<button type="button" class="doc-gutter-btn" data-action="start-note" data-tab-id="' + escapeHtml(tab.id) +
                  '" data-anchor-key="' + anchorKey + '" data-anchor-label="' + escapeHtml(anchorLabel) +
                  '" data-quote="' + escapeHtml(sec.text.slice(0, 120)) + '" title="Add note">+</button>' +
                  '<div class="doc-block-label">' + escapeHtml(anchorLabel) + "</div>" +
                  '<div class="prose">' + renderMarkdown(sec.text) + "</div>" +
                  renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel) +
                "</div>"
              );
            }).join("") +
          "</article>";
      } else {
        const paragraphs = String(tab.content || "").split(/\n\n+/).filter(function (p) { return p.trim().length > 0; });
        const blocks = paragraphs.length > 0 ? paragraphs : [String(tab.content || "")];
        els.reviewStage.innerHTML =
          (tab.path ? '<div class="diff-file-name">' + escapeHtml(tab.path) + "</div>" : "") +
          '<article class="doc-article">' +
            blocks.map(function (blk, idx) {
              const anchorKey = "blk_" + idx;
              const anchorLabel = "§" + (idx + 1);
              const hasAnn = store.reviewNotes.some(function (n) {
                return n.threadId === tid && n.tabId === tab.id && n.anchorKey === anchorKey;
              });
              return (
                '<div class="doc-block-wrap' + (hasAnn ? " has-ann" : "") + '">' +
                  '<button type="button" class="doc-gutter-btn" data-action="start-note" data-tab-id="' + escapeHtml(tab.id) +
                  '" data-anchor-key="' + anchorKey + '" data-anchor-label="' + anchorLabel +
                  '" data-quote="' + escapeHtml(blk.slice(0, 120)) + '" title="Add note on ' + anchorLabel + '">+</button>' +
                  '<div class="prose">' + renderMarkdown(blk) + "</div>" +
                  renderInlineCommentsHtml(tab.id, anchorKey, anchorLabel) +
                "</div>"
              );
            }).join("") +
          "</article>";
      }

      const ta = doc.getElementById("inlineNoteTextarea");
      if (ta) {
        ta.focus();
        if (typeof ta.setSelectionRange === "function") {
          ta.setSelectionRange(ta.value.length, ta.value.length);
        }
      }
    }

    function saveInlineNote() {
      if (!editingAnchor) return;
      const ta = doc.getElementById("inlineNoteTextarea");
      const body = ta ? ta.value.trim() : "";
      if (!body) {
        editingAnchor = null;
        renderReviewStage();
        return;
      }

      const tab = reviewTabs.find(function (t) { return t.id === editingAnchor.tabId; });
      if (editingAnchor.noteId) {
        const existing = store.reviewNotes.find(function (n) { return n.id === editingAnchor.noteId; });
        if (existing) existing.body = body;
      } else {
        const note = {
          id: generateId("note"),
          threadId: currentThreadId(),
          tabId: editingAnchor.tabId,
          tabTitle: tab ? tab.title : "Review",
          anchorKey: editingAnchor.anchorKey,
          anchorLabel: editingAnchor.anchorLabel,
          quote: editingAnchor.quote || "",
          body: body
        };
        store.reviewNotes.push(note);
        activeNoteId = note.id;
      }
      editingAnchor = null;
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
    }

    function deleteReviewNote(noteId) {
      store.reviewNotes = store.reviewNotes.filter(function (n) { return n.id !== noteId; });
      if (editingAnchor && editingAnchor.noteId === noteId) editingAnchor = null;
      if (activeNoteId === noteId) activeNoteId = "";
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
      if (store.activeThread.type === "delegation") renderDelegationStream();
    }

    function clearThreadReviewNotes() {
      const tid = currentThreadId();
      store.reviewNotes = store.reviewNotes.filter(function (n) { return n.threadId !== tid; });
      editingAnchor = null;
      activeNoteId = "";
      renderReviewTabs();
      renderReviewStage();
      renderReviewNotesTray();
    }

    function cancelPendingDraftSync() {
      if (draftDebounceTimer) {
        win.clearTimeout(draftDebounceTimer);
        draftDebounceTimer = null;
      }
    }

    async function postDelegationMutation(path, payload, delegationId) {
      const resp = await apiFetch(path, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload || {})
      });
      if (resp.status === 401) return { ok: false, authExpired: true };
      let body = null;
      try { body = await resp.json(); } catch (_) {}
      if (resp.ok && (!body || body.ok !== false)) {
        return { ok: true, body: body };
      }
      const errCode = body && (body.error || body.code) ? String(body.error || body.code) : "";
      const errMsg = body && body.message ? String(body.message) : (errCode || "Request failed (" + resp.status + ").");
      if (resp.status === 409 || errCode === "stale_revision" || errCode === "no_pending_decision") {
        showToast("Delegation changed elsewhere — refreshed");
        if (delegationId) loadDelegationDetail(delegationId, true);
        return { ok: false, conflict: true, code: errCode, message: errMsg };
      }
      showToast(errMsg);
      return { ok: false, code: errCode, message: errMsg };
    }

    async function submitComposerMessage(opts) {
      const options = opts && typeof opts === "object" ? opts : {};
      const isDirectRetry = Boolean(options.reuseSubmissionId);
      const rawText = isDirectRetry
        ? String(options.overrideText || "").trim()
        : (els.composerInput ? els.composerInput.value.trim() : "");
      const notes = isDirectRetry ? [] : getThreadReviewNotes();
      const notesBlock = formatReviewNotesBlock(notes);
      const combined = [rawText, notesBlock].filter(Boolean).join("\n\n");

      if (!isDirectRetry && store.activeThread.type === "delegation") {
        if (!combined) return;
        const id = store.activeThread.id;
        const detail = store.delegationDetails.get(id);
        const summary = findWorkJob(id);
        const effRev = (detail && detail.guard && detail.guard.rev != null)
          ? detail.guard.rev
          : (detail && detail.rev != null ? detail.rev : (summary && summary.rev != null ? summary.rev : null));
        const payload = {
          id: id,
          instruction: combined,
          client_id: store.clientId
        };
        if (effRev != null) payload.rev = effRev;

        if (els.sendBtn) els.sendBtn.disabled = true;
        try {
          const result = await postDelegationMutation("/api/steer", payload, id);
          if (!result.ok) return;
          if (els.composerInput) {
            els.composerInput.value = "";
            autoResizeComposer();
          }
          clearThreadReviewNotes();
          showToast("Steer sent");
          loadDelegationDetail(id, true);
        } catch (_) {
          showToast("Disconnected — could not send steer instruction.");
        } finally {
          renderComposerControls();
        }
        return;
      }

      if (!isDirectRetry && store.pendingAttachments.some(function (a) { return a.status === "uploading"; })) {
        showToast("Waiting for upload to finish…");
        return;
      }
      const attachments = isDirectRetry
        ? (Array.isArray(options.overrideAttachments) ? options.overrideAttachments.slice() : [])
        : store.pendingAttachments
            .filter(function (a) { return a.status === "ready" && a.meta; })
            .map(function (a) { return a.meta; });
      if (!combined && attachments.length === 0) return;

      const submissionId = options.reuseSubmissionId || generateId("sub");
      const localId = "local_" + submissionId;
      const now = Date.now();

      const submitOp = {
        op: "submit",
        text: combined,
        submission_id: submissionId,
        client_id: store.clientId
      };
      if (attachments.length > 0) {
        submitOp.attachments = attachments;
      }

      if (!sendOp(submitOp)) {
        store.failedSubmissions.push({
          submission_id: submissionId,
          text: combined,
          attachments: attachments,
          code: "disconnected",
          message: "Not connected to daemon."
        });
        renderAssistantStream(true);
        showToast("Not connected to daemon.");
        return;
      }

      store.pendingSubmissions.set(submissionId, {
        submission_id: submissionId,
        text: combined,
        attachments: attachments,
        local_id: localId,
        ts_ms: now,
        acked: false,
        entry_seen: false,
        hub_entry_id: null
      });

      store.entries.push({
        id: localId,
        role: "user",
        text: combined,
        attachments: attachments.length > 0 ? attachments : undefined,
        ts_ms: now,
        submission_id: submissionId,
        pending: true
      });

      if (!isDirectRetry) {
        if (els.composerInput) {
          els.composerInput.value = "";
          autoResizeComposer();
        }
        cancelPendingDraftSync();
        store.draft.text = "";
        store.draft.cursor = 0;
        store.draft.server_text = "";
        store.draft.dirty = false;
        store.draft.inflight = null;
        store.draft.conflict = false;
        clearThreadReviewNotes();
        clearPendingAttachments();
      }
      renderAssistantStream(true);
      renderComposerControls();
    }

    async function sendApprovalDecision(delegationId, decision, rev, decisionSeq, triggerBtn) {
      const noteEl = doc.querySelector('[data-approval-note="' + escapeSelector(delegationId) + '"]');
      const storedDraft = store.approvalNotes.get(delegationId);
      const inlineNote = noteEl ? noteEl.value.trim() : (storedDraft ? storedDraft.text.trim() : "");
      const attachedNotes = store.reviewNotes.filter(function (n) { return n.threadId === delegationId; });
      const notesBlock = formatReviewNotesBlock(attachedNotes);
      const fullNote = [inlineNote, notesBlock].filter(Boolean).join("\n\n");

      const answer = fullNote ? (decision + ": " + fullNote) : decision;
      const payload = {
        id: delegationId,
        answer: answer,
        decision: decision,
        client_id: store.clientId
      };
      if (fullNote) payload.note = fullNote;
      if (rev != null && rev !== "" && !Number.isNaN(Number(rev))) payload.rev = Number(rev);
      if (decisionSeq != null && decisionSeq !== "" && !Number.isNaN(Number(decisionSeq))) payload.decision_seq = Number(decisionSeq);

      if (triggerBtn) triggerBtn.disabled = true;
      try {
        const result = await postDelegationMutation("/api/approve", payload, delegationId);
        if (!result.ok) return;

        clearApprovalNoteDraft(store, delegationId);
        if (noteEl) noteEl.value = "";
        const staleEl = doc.querySelector('[data-approval-id="' + escapeSelector(delegationId) + '"] .b3-note-stale');
        if (staleEl) staleEl.classList.add("hidden");
        if (attachedNotes.length > 0) {
          store.reviewNotes = store.reviewNotes.filter(function (n) { return n.threadId !== delegationId; });
          renderReviewNotesTray();
        }
        showToast("Decision submitted (" + decision + ")");
        if (store.activeThread.type === "delegation" && store.activeThread.id === delegationId) {
          loadDelegationDetail(delegationId, true);
        }
      } catch (_) {
        showToast("Disconnected — could not submit decision.");
      } finally {
        if (triggerBtn) triggerBtn.disabled = false;
      }
    }

    function selectAssistantThread() {
      store.activeThread = { type: "assistant", id: "assistant" };
      renderAll();
      syncComposerFromStore();
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
    }

    function openDelegationThread(rawId) {
      if (!rawId) return;
      const match = findWorkJob(rawId);
      const id = match ? match.id : rawId;
      store.activeThread = { type: "delegation", id: id };
      renderHeader();
      renderRail();
      renderDelegationStream();
      renderReviewNotesTray();
      renderComposerMeta();
      loadDelegationDetail(id, false);
      if (win.innerWidth < MOBILE_BREAKPOINT) toggleRail(true);
    }

    function syncRailInertState() {
      if (!els.app) return;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;
      const isCollapsed = els.app.classList.contains("rail-collapsed");
      const isOpen = !isCollapsed;

      if (els.railToggleBtn) {
        els.railToggleBtn.setAttribute("aria-expanded", isOpen ? "true" : "false");
      }
      if (els.rail) {
        const railInert = isCollapsed;
        els.rail.inert = railInert;
        if (railInert) els.rail.setAttribute("aria-hidden", "true");
        else els.rail.removeAttribute("aria-hidden");
      }
      if (els.mainPane) {
        const mainInert = isMobile && isOpen;
        els.mainPane.inert = mainInert;
        if (mainInert) els.mainPane.setAttribute("aria-hidden", "true");
        else els.mainPane.removeAttribute("aria-hidden");
      }
    }

    function toggleRail(forceCollapsed, opts) {
      if (!els.app) return;
      const options = opts || {};
      const wasCollapsed = els.app.classList.contains("rail-collapsed");
      const nextCollapsed = typeof forceCollapsed === "boolean" ? forceCollapsed : !wasCollapsed;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;

      if (isMobile && wasCollapsed && !nextCollapsed) {
        railTriggerEl = (doc.activeElement && els.mainPane && els.mainPane.contains(doc.activeElement))
          ? doc.activeElement
          : els.railToggleBtn;
      }

      els.app.classList.toggle("rail-collapsed", nextCollapsed);
      syncRailInertState();

      const isOpenOnMobile = isMobile && !nextCollapsed;
      if (isOpenOnMobile) {
        closeMenus();
        if (els.composerInput && doc.activeElement === els.composerInput && typeof els.composerInput.blur === "function") {
          els.composerInput.blur();
        }
        if (!options.skipFocus && els.rail) {
          const focusTarget = els.navAssistant || els.rail.querySelector('button:not([disabled]), [tabindex]:not([tabindex="-1"])');
          if (focusTarget && typeof focusTarget.focus === "function") {
            focusTarget.focus();
          }
        }
      } else if (isMobile && !wasCollapsed && nextCollapsed && !options.skipFocus) {
        const restoreEl = (railTriggerEl && typeof railTriggerEl.focus === "function" && (!els.rail || !els.rail.contains(railTriggerEl)))
          ? railTriggerEl
          : els.railToggleBtn;
        railTriggerEl = null;
        if (restoreEl && typeof restoreEl.focus === "function") {
          restoreEl.focus();
        }
      }
    }

    function getSwitcherItems(query) {
      const q = String(query || "").trim().toLowerCase();
      const items = [
        { kind: "assistant", id: "assistant", title: "Assistant", meta: "Main chat", group: "Threads" }
      ];
      const pushGroup = function (list, groupName) {
        list.forEach(function (j) {
          items.push({
            kind: "delegation",
            id: j.id,
            title: j.title || j.id,
            meta: (j.handle || j.id) + " · " + stateLabel(j.state),
            state: j.state,
            group: groupName
          });
        });
      };
      pushGroup(store.work.needs_you, "Needs you");
      pushGroup(store.work.active, "Active");
      pushGroup(store.work.waiting, "Waiting");
      pushGroup(store.work.recent, "Recent");

      if (!q) return items;
      return items.filter(function (it) {
        return (it.title + " " + it.id + " " + it.meta).toLowerCase().includes(q);
      });
    }

    function renderWorkModal() {
      if (!els.workResults) return;
      const items = getSwitcherItems(els.workSearchInput ? els.workSearchInput.value : "");
      if (workModalSelectedIdx >= items.length) workModalSelectedIdx = Math.max(0, items.length - 1);

      let html = "";
      let lastGroup = "";
      items.forEach(function (it, idx) {
        if (it.group !== lastGroup) {
          html += '<div class="work-group-label">' + escapeHtml(it.group) + "</div>";
          lastGroup = it.group;
        }
        const dotHtml = it.kind === "assistant"
          ? '<span class="brand-glyph" aria-hidden="true">⋔</span>'
          : '<span class="' + dotClassForState(it.state) + '" aria-hidden="true"></span>';
        html +=
          '<button type="button" class="work-item' + (idx === workModalSelectedIdx ? " selected" : "") +
          '" data-action="switcher-pick" data-kind="' + it.kind + '" data-id="' + escapeHtml(it.id) + '">' +
            '<span class="work-item-left">' +
              dotHtml +
              '<span class="work-item-title">' + escapeHtml(it.title) + "</span>" +
            "</span>" +
            '<span class="work-item-meta">' + escapeHtml(it.meta) + "</span>" +
          "</button>";
      });
      if (!items.length) {
        html = '<div class="work-group-label">No matching threads</div>';
      }
      els.workResults.innerHTML = html;
    }

    function openWorkModal() {
      if (!els.workBackdrop) return;
      workModalSelectedIdx = 0;
      if (els.workSearchInput) els.workSearchInput.value = "";
      els.workBackdrop.classList.add("open");
      els.workBackdrop.setAttribute("aria-hidden", "false");
      renderWorkModal();
      if (els.workSearchInput) els.workSearchInput.focus();
    }

    function closeWorkModal() {
      if (!els.workBackdrop) return;
      els.workBackdrop.classList.remove("open");
      els.workBackdrop.setAttribute("aria-hidden", "true");
    }

    function closeMenus() {
      if (els.moreMenu) els.moreMenu.classList.remove("open");
      if (els.moreMenuBtn) els.moreMenuBtn.setAttribute("aria-expanded", "false");
    }

    function renderAll(opts) {
      renderHeader();
      renderRail();
      renderLayoutMenu();
      renderComposerMeta();
      renderReviewNotesTray();
      renderConnectionTurnIndicator();
      if (store.activeThread.type === "assistant") {
        renderAssistantStream(false, opts);
      } else {
        renderDelegationStream();
      }
    }

    function bindEvents() {
      if (els.authForm) {
        els.authForm.addEventListener("submit", function (e) {
          e.preventDefault();
          submitTokenAuth(els.authTokenInput ? els.authTokenInput.value : "");
        });
      }

      if (els.railToggleBtn) {
        els.railToggleBtn.addEventListener("click", function () { toggleRail(); });
      }
      if (els.railBackdrop) {
        els.railBackdrop.addEventListener("click", function () { toggleRail(true); });
      }
      if (els.navAssistant) {
        els.navAssistant.addEventListener("click", selectAssistantThread);
      }
      if (els.backToAssistantBtn) {
        els.backToAssistantBtn.addEventListener("click", selectAssistantThread);
      }
      if (els.headerReviewBtn) {
        els.headerReviewBtn.addEventListener("click", function () { openReviewSheet(); });
      }
      if (els.workModalBtn) {
        els.workModalBtn.addEventListener("click", openWorkModal);
      }

      if (els.moreMenuBtn && els.moreMenu) {
        els.moreMenuBtn.addEventListener("click", function (e) {
          e.stopPropagation();
          const open = els.moreMenu.classList.toggle("open");
          els.moreMenuBtn.setAttribute("aria-expanded", open ? "true" : "false");
        });
      }
      doc.addEventListener("click", function (e) {
        if (els.moreMenu && els.moreMenu.classList.contains("open")) {
          if (!els.moreMenu.contains(e.target) && e.target !== els.moreMenuBtn) {
            closeMenus();
          }
        }
      });

      if (els.authRetryBtn) {
        els.authRetryBtn.addEventListener("click", function () {
          authProbeAttempt = 0;
          probeAuthAndReconnect();
        });
      }

      if (els.themeToggleItem) {
        els.themeToggleItem.addEventListener("click", function () {
          const cur = doc.documentElement.getAttribute("data-theme") || "dark";
          applyTheme(cur === "dark" ? "light" : "dark");
          closeMenus();
        });
      }

      const layoutItems = [
        els.layoutFollowItem,
        els.layoutPlainItem,
        els.layoutCalmItem,
        els.layoutCodeshapeItem
      ];
      for (let i = 0; i < layoutItems.length; i++) {
        const itemEl = layoutItems[i];
        if (!itemEl) continue;
        itemEl.addEventListener("click", function () {
          const choice = itemEl.getAttribute("data-layout-choice") || "follow";
          applyLayoutOverride(choice);
          closeMenus();
        });
      }
      if (els.reconnectItem) {
        els.reconnectItem.addEventListener("click", function () {
          closeMenus();
          store.reconnectAttempt = 0;
          authProbeAttempt = 0;
          probeAuthAndReconnect();
          showToast("Reconnecting…");
        });
      }
      if (els.signOutItem) {
        els.signOutItem.addEventListener("click", function () {
          closeMenus();
          signOut();
        });
      }
      if (els.railSignOutBtn) {
        els.railSignOutBtn.addEventListener("click", signOut);
      }

      if (els.rail) {
        els.rail.addEventListener("click", function (e) {
          const toggleRecentBtn = e.target.closest('[data-action="toggle-recent-all"]');
          if (toggleRecentBtn) {
            recentRailExpanded = !recentRailExpanded;
            renderRail();
            return;
          }
          const btn = e.target.closest('[data-action="open-delegation"]');
          if (btn) {
            openDelegationThread(btn.getAttribute("data-delegation-id"));
          }
        });
      }

      if (els.stream) {
        els.stream.addEventListener("scroll", function () {
          const nearBottom = isNearBottom();
          streamPinnedToBottom = nearBottom;
          if (els.jumpLatestBtn) {
            els.jumpLatestBtn.classList.toggle("visible", !nearBottom);
          }
        });
        els.stream.addEventListener("click", function (e) {
          if (win.innerWidth >= MOBILE_BREAKPOINT) return;
          if (!els.composerInput || doc.activeElement !== els.composerInput) return;
          const sel = typeof win.getSelection === "function" ? win.getSelection() : null;
          if (sel && String(sel).trim().length > 0) return;
          const target = e.target;
          if (target && typeof target.closest === "function") {
            if (target.closest('a, button, input, textarea, select, label, summary, [role="button"], [data-action], [contenteditable="true"]')) {
              return;
            }
          }
          els.composerInput.blur();
        });
      }
      if (els.jumpLatestBtn) {
        els.jumpLatestBtn.addEventListener("click", function () { scrollToBottom(true); });
      }

      if (els.streamInner) {
        els.streamInner.addEventListener("input", function (e) {
          const noteInput = e.target && e.target.closest ? e.target.closest(".b3-note-input") : null;
          if (!noteInput) return;
          const did = noteInput.getAttribute("data-approval-note");
          const revKey = noteInput.getAttribute("data-approval-rev") || ":";
          if (did) {
            setApprovalNoteDraft(store, did, revKey, noteInput.value);
          }
        });
        els.streamInner.addEventListener("keydown", function (e) {
          if (e.key !== "Enter" && e.key !== " ") return;
          const toggle = e.target && e.target.closest ? e.target.closest('[role="button"][data-action="toggle-disclosure"]') : null;
          if (!toggle || e.target !== toggle) return;
          e.preventDefault();
          toggle.click();
        });
        els.streamInner.addEventListener("click", function (e) {
          const actionEl = e.target.closest("[data-action]");
          if (!actionEl) return;
          const action = actionEl.getAttribute("data-action");

          if (action === "toggle-disclosure") {
            if (e.target && e.target.closest && e.target.closest("a")) {
              return;
            }
            const disc = actionEl.closest(".disclosure");
            if (!disc) return;
            const key = disc.getAttribute("data-disclosure-key");
            const isOpen = disc.classList.toggle("open");
            actionEl.setAttribute("aria-expanded", isOpen ? "true" : "false");
            if (key) {
              if (isOpen) store.openDisclosures.add(key);
              else store.openDisclosures.delete(key);
            }
            return;
          }

          if (action === "copy-code") {
            const block = actionEl.closest(".code-block");
            const codeEl = block ? block.querySelector("pre code") : null;
            let text = "";
            if (codeEl) {
              const diffLines = codeEl.querySelectorAll(".code-diff-line");
              if (diffLines && diffLines.length > 0) {
                text = Array.from(diffLines).map(function (ln) { return ln.textContent || ""; }).join("\n");
              } else {
                text = codeEl.textContent || "";
              }
            }
            const onCopied = function () {
              actionEl.textContent = "Copied";
              win.setTimeout(function () { actionEl.textContent = "Copy"; }, 1400);
            };
            const onCopyFailed = function () {
              actionEl.textContent = "Copy failed";
              showToast("Could not copy to clipboard.");
              win.setTimeout(function () { actionEl.textContent = "Copy"; }, 1800);
            };
            if (win.navigator && win.navigator.clipboard && typeof win.navigator.clipboard.writeText === "function") {
              win.navigator.clipboard.writeText(text).then(onCopied).catch(onCopyFailed);
            } else {
              onCopyFailed();
            }
            return;
          }

          if (action === "discard-approval-note") {
            const did = actionEl.getAttribute("data-delegation-id");
            if (did) {
              clearApprovalNoteDraft(store, did);
              const card = actionEl.closest(".approval-entry");
              if (card) {
                const input = card.querySelector(".b3-note-input");
                if (input) input.value = "";
                const staleBanner = card.querySelector(".b3-note-stale");
                if (staleBanner) staleBanner.classList.add("hidden");
              }
            }
            return;
          }

          if (action === "open-delegation") {
            openDelegationThread(actionEl.getAttribute("data-delegation-id"));
            return;
          }

          if (action === "open-review") {
            openReviewSheet(actionEl.getAttribute("data-tab-id") || "");
            return;
          }

          if (action === "approve-decision") {
            const did = actionEl.getAttribute("data-delegation-id");
            const decision = actionEl.getAttribute("data-decision");
            const rev = actionEl.getAttribute("data-rev");
            const seq = actionEl.getAttribute("data-decision-seq");
            sendApprovalDecision(did, decision, rev, seq, actionEl);
            return;
          }

          if (action === "delegation-done") {
            const did = actionEl.getAttribute("data-delegation-id");
            const rev = actionEl.getAttribute("data-rev");
            const payload = { id: did, client_id: store.clientId };
            if (rev != null && rev !== "" && !Number.isNaN(Number(rev))) payload.rev = Number(rev);
            actionEl.disabled = true;
            postDelegationMutation("/api/done", payload, did).then(function (result) {
              if (result.ok) {
                showToast("Marked done");
                loadDelegationDetail(did, true);
              }
            }).catch(function () {
              showToast("Disconnected — could not mark done.");
            }).finally(function () {
              actionEl.disabled = false;
            });
            return;
          }

          if (action === "delegation-cancel") {
            const did = actionEl.getAttribute("data-delegation-id");
            actionEl.disabled = true;
            postDelegationMutation("/api/delegations/" + encodeURIComponent(did) + "/cancel", {}, did).then(function (result) {
              if (result.ok) {
                showToast("Cancel requested");
                loadDelegationDetail(did, true);
              }
            }).catch(function () {
              showToast("Disconnected — could not cancel delegation.");
            }).finally(function () {
              actionEl.disabled = false;
            });
            return;
          }

          if (action === "wake-control") {
            const did = actionEl.getAttribute("data-delegation-id");
            const wakeAction = actionEl.getAttribute("data-wake-action");
            const payload = { id: did, action: wakeAction, client_id: store.clientId };
            if (wakeAction === "snooze") payload.snooze_ms = 30 * 60 * 1000;
            actionEl.disabled = true;
            postDelegationMutation("/api/wake", payload, did).then(function (result) {
              if (result.ok) {
                showToast("Wake " + wakeAction.replace("_", " "));
                loadDelegationDetail(did, true);
              }
            }).catch(function () {
              showToast("Disconnected — could not update wake.");
            }).finally(function () {
              actionEl.disabled = false;
            });
            return;
          }

          if (action === "preview-attachment") {
            openImageLightbox(actionEl.getAttribute("data-url") || "", actionEl.getAttribute("data-name") || "Image");
            return;
          }

          if (action === "retry-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            const idx = store.failedSubmissions.findIndex(function (f) { return f.submission_id === fid; });
            if (idx >= 0) {
              const rec = store.failedSubmissions.splice(idx, 1)[0];
              submitComposerMessage({
                reuseSubmissionId: rec.submission_id,
                overrideText: rec.text,
                overrideAttachments: rec.attachments
              });
            }
            return;
          }

          if (action === "edit-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            const idx = store.failedSubmissions.findIndex(function (f) { return f.submission_id === fid; });
            if (idx >= 0) {
              const rec = store.failedSubmissions.splice(idx, 1)[0];
              if (els.composerInput) {
                els.composerInput.value = rec.text;
                autoResizeComposer();
                els.composerInput.focus();
                scheduleDraftSync();
              }
              if (Array.isArray(rec.attachments) && rec.attachments.length > 0) {
                for (const meta of rec.attachments) {
                  store.pendingAttachments.push({
                    localId: generateId("att"),
                    name: meta.name || "file",
                    mime: meta.mime || "application/octet-stream",
                    size: meta.size || 0,
                    status: "ready",
                    error: null,
                    previewUrl: "",
                    meta: meta
                  });
                }
              }
              renderAssistantStream(false);
              renderComposerControls();
            }
            return;
          }

          if (action === "dismiss-failed") {
            const fid = actionEl.getAttribute("data-failed-id");
            store.failedSubmissions = store.failedSubmissions.filter(function (f) { return f.submission_id !== fid; });
            renderAssistantStream(false);
            return;
          }
        });
      }

      if (els.attachBtn && els.attachFileInput) {
        els.attachBtn.addEventListener("click", function () {
          els.attachFileInput.click();
        });
        els.attachFileInput.addEventListener("change", function () {
          if (els.attachFileInput.files && els.attachFileInput.files.length > 0) {
            handleFilesSelected(els.attachFileInput.files);
          }
          els.attachFileInput.value = "";
        });
      }
      if (els.composerAttachments) {
        els.composerAttachments.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="remove-attachment"]');
          if (!btn) return;
          removePendingAttachment(btn.getAttribute("data-att-id"));
        });
      }
      if (els.closeImageLightboxBtn) {
        els.closeImageLightboxBtn.addEventListener("click", closeImageLightbox);
      }
      if (els.imageLightboxBackdrop) {
        els.imageLightboxBackdrop.addEventListener("click", function (e) {
          if (e.target === els.imageLightboxBackdrop) closeImageLightbox();
        });
      }
      if (els.mainPane) {
        let dragDepth = 0;
        const hasDragFiles = function (e) {
          if (!e.dataTransfer || !e.dataTransfer.types) return false;
          return Array.from(e.dataTransfer.types).includes("Files");
        };
        els.mainPane.addEventListener("dragenter", function (e) {
          if (store.activeThread.type !== "assistant" || !hasDragFiles(e)) return;
          e.preventDefault();
          dragDepth += 1;
          if (els.composerBox) els.composerBox.classList.add("drag-over");
        });
        els.mainPane.addEventListener("dragover", function (e) {
          if (store.activeThread.type !== "assistant" || !hasDragFiles(e)) return;
          e.preventDefault();
          if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
          if (els.composerBox) els.composerBox.classList.add("drag-over");
        });
        els.mainPane.addEventListener("dragleave", function (e) {
          if (!hasDragFiles(e)) return;
          dragDepth = Math.max(0, dragDepth - 1);
          if (dragDepth === 0 && els.composerBox) {
            els.composerBox.classList.remove("drag-over");
          }
        });
        els.mainPane.addEventListener("drop", function (e) {
          dragDepth = 0;
          if (els.composerBox) els.composerBox.classList.remove("drag-over");
          if (!e.dataTransfer || !e.dataTransfer.files || e.dataTransfer.files.length === 0) return;
          e.preventDefault();
          handleFilesSelected(e.dataTransfer.files);
        });
      }

      if (els.composerInput) {
        els.composerInput.addEventListener("focus", function () {
          if (mobileBlurTimer) {
            win.clearTimeout(mobileBlurTimer);
            mobileBlurTimer = null;
          }
          if (win.innerWidth < MOBILE_BREAKPOINT) {
            streamPinnedToBottom = isNearBottom();
            mobileComposerFocused = true;
            scheduleMobileViewportSync({ keepBottom: true });
          }
        });
        els.composerInput.addEventListener("blur", function () {
          if (win.innerWidth >= MOBILE_BREAKPOINT) return;
          if (mobileBlurTimer) win.clearTimeout(mobileBlurTimer);
          mobileBlurTimer = win.setTimeout(function () {
            mobileBlurTimer = null;
            if (doc.activeElement === els.composerInput) return;
            mobileComposerFocused = false;
            syncMobileViewportState();
          }, 90);
        });
        els.composerInput.addEventListener("input", function () {
          autoResizeComposer();
          renderComposerControls();
          scheduleDraftSync();
        });
        els.composerInput.addEventListener("keydown", function (e) {
          if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
            e.preventDefault();
            submitComposerMessage();
          }
        });
        els.composerInput.addEventListener("paste", function (e) {
          if (store.activeThread.type !== "assistant" || !e.clipboardData) return;
          const pastedFiles = [];
          if (e.clipboardData.items && e.clipboardData.items.length > 0) {
            for (const item of Array.from(e.clipboardData.items)) {
              if (item.kind === "file") {
                const file = item.getAsFile();
                if (file) pastedFiles.push(file);
              }
            }
          } else if (e.clipboardData.files && e.clipboardData.files.length > 0) {
            for (const file of Array.from(e.clipboardData.files)) {
              pastedFiles.push(file);
            }
          }
          if (pastedFiles.length > 0) {
            const plainText = e.clipboardData.getData("text/plain") || "";
            if (!plainText) e.preventDefault();
            handleFilesSelected(pastedFiles);
          }
        });
      }
      if (els.sendBtn) {
        els.sendBtn.addEventListener("click", submitComposerMessage);
      }
      if (els.stopBtn) {
        els.stopBtn.addEventListener("click", function () {
          if (sendOp({ op: "cancel_turn", client_id: store.clientId })) {
            showToast("Stopping turn…");
          }
        });
      }
      if (els.deepenStartBtn) {
        els.deepenStartBtn.addEventListener("click", function () {
          const text = els.composerInput ? els.composerInput.value : "";
          if (!text.trim()) return;
          cancelPendingDraftSync();
          store.draft.dirty = false;
          sendOp({
            op: "deepen_start",
            text: text,
            base_rev: store.draft.rev,
            client_id: store.clientId
          });
        });
      }
      if (els.deepenCancelBtn) {
        els.deepenCancelBtn.addEventListener("click", function () {
          sendOp({ op: "deepen_cancel", client_id: store.clientId });
        });
      }
      if (els.deepenUndoBtn) {
        els.deepenUndoBtn.addEventListener("click", function () {
          cancelPendingDraftSync();
          store.draft.dirty = false;
          sendOp({ op: "deepen_undo", base_rev: store.draft.rev, client_id: store.clientId });
        });
      }

      if (els.trayToggleBtn && els.reviewNotesTray) {
        els.trayToggleBtn.addEventListener("click", function () {
          const collapsed = els.reviewNotesTray.classList.toggle("collapsed");
          els.trayToggleBtn.setAttribute("aria-expanded", collapsed ? "false" : "true");
        });
      }
      if (els.trayClearBtn) {
        els.trayClearBtn.addEventListener("click", clearThreadReviewNotes);
      }
      if (els.trayList) {
        els.trayList.addEventListener("click", function (e) {
          const el = e.target.closest("[data-action]");
          if (!el) return;
          const action = el.getAttribute("data-action");
          const noteId = el.getAttribute("data-note-id");
          if (action === "delete-note") {
            deleteReviewNote(noteId);
          } else if (action === "jump-note") {
            const note = store.reviewNotes.find(function (n) { return n.id === noteId; });
            if (note) openReviewSheet(note.tabId, note.id);
          }
        });
      }

      if (els.workBackdrop) {
        els.workBackdrop.addEventListener("click", function (e) {
          if (e.target === els.workBackdrop) closeWorkModal();
        });
      }
      if (els.workSearchInput) {
        els.workSearchInput.addEventListener("input", function () {
          workModalSelectedIdx = 0;
          renderWorkModal();
        });
        els.workSearchInput.addEventListener("keydown", function (e) {
          const items = getSwitcherItems(els.workSearchInput.value);
          if (e.key === "ArrowDown") {
            e.preventDefault();
            workModalSelectedIdx = Math.min(items.length - 1, workModalSelectedIdx + 1);
            renderWorkModal();
          } else if (e.key === "ArrowUp") {
            e.preventDefault();
            workModalSelectedIdx = Math.max(0, workModalSelectedIdx - 1);
            renderWorkModal();
          } else if (e.key === "Enter") {
            e.preventDefault();
            const pick = items[workModalSelectedIdx];
            closeWorkModal();
            if (pick) {
              if (pick.kind === "assistant") selectAssistantThread();
              else openDelegationThread(pick.id);
            }
          }
        });
      }
      if (els.workResults) {
        els.workResults.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="switcher-pick"]');
          if (!btn) return;
          const kind = btn.getAttribute("data-kind");
          const id = btn.getAttribute("data-id");
          closeWorkModal();
          if (kind === "assistant") selectAssistantThread();
          else openDelegationThread(id);
        });
      }

      if (els.reviewBackdrop) {
        els.reviewBackdrop.addEventListener("click", function (e) {
          if (e.target === els.reviewBackdrop) closeReviewSheet();
        });
      }
      if (els.closeReviewBtn) {
        els.closeReviewBtn.addEventListener("click", closeReviewSheet);
      }
      if (els.returnToThreadBtn) {
        els.returnToThreadBtn.addEventListener("click", closeReviewSheet);
      }
      if (els.sendReviewNowBtn) {
        els.sendReviewNowBtn.addEventListener("click", function () {
          closeReviewSheet();
          submitComposerMessage();
        });
      }
      if (els.commentCountBtn) {
        els.commentCountBtn.addEventListener("click", function () {
          const notes = getThreadReviewNotes();
          if (!notes.length) return;
          const curIdx = notes.findIndex(function (n) { return n.id === activeNoteId; });
          const next = notes[(curIdx + 1) % notes.length];
          activeNoteId = next.id;
          activeReviewTabId = next.tabId;
          renderReviewTabs();
          renderReviewStage();
        });
      }
      if (els.reviewTabs) {
        els.reviewTabs.addEventListener("click", function (e) {
          const btn = e.target.closest('[data-action="select-review-tab"]');
          if (!btn) return;
          activeReviewTabId = btn.getAttribute("data-tab-id");
          editingAnchor = null;
          renderReviewTabs();
          renderReviewStage();
        });
      }
      if (els.reviewStage) {
        els.reviewStage.addEventListener("click", function (e) {
          const actionEl = e.target.closest("[data-action]");
          if (!actionEl) return;
          const action = actionEl.getAttribute("data-action");

          if (action === "start-note") {
            editingAnchor = {
              tabId: actionEl.getAttribute("data-tab-id"),
              anchorKey: actionEl.getAttribute("data-anchor-key"),
              anchorLabel: actionEl.getAttribute("data-anchor-label"),
              quote: actionEl.getAttribute("data-quote") || ""
            };
            renderReviewStage();
            return;
          }
          if (action === "edit-note") {
            if (e.target.closest('[data-action="delete-note"]')) return;
            const noteId = actionEl.getAttribute("data-note-id");
            const note = store.reviewNotes.find(function (n) { return n.id === noteId; });
            if (note) {
              editingAnchor = {
                noteId: note.id,
                tabId: note.tabId,
                anchorKey: note.anchorKey,
                anchorLabel: note.anchorLabel,
                quote: note.quote
              };
              renderReviewStage();
            }
            return;
          }
          if (action === "delete-note") {
            e.stopPropagation();
            deleteReviewNote(actionEl.getAttribute("data-note-id"));
            return;
          }
          if (action === "cancel-inline-note") {
            editingAnchor = null;
            renderReviewStage();
            return;
          }
          if (action === "save-inline-note") {
            saveInlineNote();
            return;
          }
        });
        els.reviewStage.addEventListener("keydown", function (e) {
          if (e.target && e.target.id === "inlineNoteTextarea") {
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              saveInlineNote();
            }
          }
        });
      }

      doc.addEventListener("keydown", function (e) {
        const mod = e.metaKey || e.ctrlKey;
        if (mod && e.key.toLowerCase() === "b") {
          e.preventDefault();
          toggleRail();
          return;
        }
        if ((mod && e.key.toLowerCase() === "k") || (e.ctrlKey && e.key.toLowerCase() === "t")) {
          e.preventDefault();
          if (els.workBackdrop && els.workBackdrop.classList.contains("open")) {
            closeWorkModal();
          } else {
            openWorkModal();
          }
          return;
        }
        if (e.key === "Escape") {
          if (els.imageLightboxBackdrop && els.imageLightboxBackdrop.classList.contains("open")) {
            e.preventDefault();
            closeImageLightbox();
            return;
          }
          if (els.workBackdrop && els.workBackdrop.classList.contains("open")) {
            e.preventDefault();
            closeWorkModal();
            return;
          }
          if (els.reviewBackdrop && els.reviewBackdrop.classList.contains("open")) {
            e.preventDefault();
            if (editingAnchor) {
              editingAnchor = null;
              renderReviewStage();
            } else {
              closeReviewSheet();
            }
            return;
          }
          if (els.moreMenu && els.moreMenu.classList.contains("open")) {
            closeMenus();
            return;
          }
          if (win.innerWidth < MOBILE_BREAKPOINT && els.app && !els.app.classList.contains("rail-collapsed")) {
            toggleRail(true);
            return;
          }
          if (store.activeThread.type === "assistant" && store.turn.busy && doc.activeElement !== els.composerInput) {
            sendOp({ op: "cancel_turn", client_id: store.clientId });
            showToast("Stopping turn…");
          }
        }
      });
    }

    function registerServiceWorker() {
      if (win.navigator && "serviceWorker" in win.navigator) {
        win.navigator.serviceWorker.register("/sw.js").catch(function () {});
      }
    }

    function boot() {
      initTheme();
      initLayoutPreference();
      if (win.innerWidth < MOBILE_BREAKPOINT) {
        toggleRail(true, { skipFocus: true });
      } else {
        syncRailInertState();
      }
      if (win.visualViewport && typeof win.visualViewport.addEventListener === "function") {
        win.visualViewport.addEventListener("resize", function () {
          scheduleMobileViewportSync({ keepBottom: true });
        });
        win.visualViewport.addEventListener("scroll", function () {
          scheduleMobileViewportSync();
        });
      }
      if (typeof win.addEventListener === "function") {
        win.addEventListener("resize", function () {
          scheduleMobileViewportSync({ keepBottom: mobileComposerFocused });
        });
        win.addEventListener("online", function () {
          if (!signedOut && store.connection !== "connected") {
            authProbeAttempt = 0;
            store.reconnectAttempt = 0;
            probeAuthAndReconnect();
          }
        });
      }
      if (doc && typeof doc.addEventListener === "function") {
        doc.addEventListener("visibilitychange", function () {
          if (doc.visibilityState === "visible" && !signedOut && store.connection !== "connected") {
            authProbeAttempt = 0;
            probeAuthAndReconnect();
          }
        });
      }
      bindEvents();
      syncMobileViewportState();
      renderAll({ forceRebuild: true });
      registerServiceWorker();
      checkAuthAndBoot();
    }

    return {
      store: store,
      boot: boot,
      handleIncomingEvent: handleIncomingEvent,
      selectAssistantThread: selectAssistantThread,
      openDelegationThread: openDelegationThread,
      openReviewSheet: openReviewSheet,
      closeReviewSheet: closeReviewSheet
    };
  }

  /* =====================================================================
   * MODULE EXPORTS (FOR NODE TEST HARNESS) OR BROWSER AUTO-BOOT
   * ===================================================================== */
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {
      escapeHtml: escapeHtml,
      formatBytes: formatBytes,
      isSafeUploadUrl: isSafeUploadUrl,
      sanitizeUrl: sanitizeUrl,
      extractAndClearHashToken: extractAndClearHashToken,
      normalizeLayoutMode: normalizeLayoutMode,
      normalizeLayoutOverride: normalizeLayoutOverride,
      getEffectiveLayoutMode: getEffectiveLayoutMode,
      setLayoutOverride: setLayoutOverride,
      normalizeToolReasoningMode: normalizeToolReasoningMode,
      normalizeReasoningLead: normalizeReasoningLead,
      toolCardGlyph: toolCardGlyph,
      parseInlineNodes: parseInlineNodes,
      shapeParagraphClauses: shapeParagraphClauses,
      splitTableRowCells: splitTableRowCells,
      renderMarkdown: renderMarkdown,
      renderInlineMarkdown: renderInlineMarkdown,
      measureVisibleWidth: measureVisibleWidth,
      parseGfmTableAlignments: parseGfmTableAlignments,
      renderMarkdownBlocks: renderMarkdownBlocks,
      patchStreamingMarkdownContainer: patchStreamingMarkdownContainer,
      formatToolReasoningBodyHtml: formatToolReasoningBodyHtml,
      compareJobsNewestFirst: compareJobsNewestFirst,
      compareActiveJobs: compareActiveJobs,
      normalizeWork: normalizeWork,
      normalizeEntryRole: normalizeEntryRole,
      formatSystemEventText: formatSystemEventText,
      normalizeDelegationDetail: normalizeDelegationDetail,
      createStore: createStore,
      setLocalDraft: setLocalDraft,
      markDraftSent: markDraftSent,
      approvalRevisionKey: approvalRevisionKey,
      setApprovalNoteDraft: setApprovalNoteDraft,
      getApprovalNoteDraft: getApprovalNoteDraft,
      clearApprovalNoteDraft: clearApprovalNoteDraft,
      applyServerEvent: applyServerEvent,
      buildReviewTabsForDelegation: buildReviewTabsForDelegation,
      formatReviewNotesBlock: formatReviewNotesBlock,
      createApp: createApp
    };
  } else if (typeof window !== "undefined" && typeof document !== "undefined") {
    const app = createApp(window, document);
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", app.boot);
    } else {
      app.boot();
    }
  }
})();
