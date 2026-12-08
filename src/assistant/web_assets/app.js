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
  const TOKEN_MARK = String.fromCharCode(1);
  const INLINE_CODE_RE = new RegExp(BACKTICK + "([^" + BACKTICK + "]+)" + BACKTICK, "g");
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
   * SAFE ZERO-XSS MARKDOWN RENDERER
   * Always escapes HTML before formatting; blocks unsafe URL schemes;
   * protects [[delegation:...]] inside code spans/blocks & validates IDs.
   * ===================================================================== */
  function sanitizeUrl(rawUrl) {
    const trimmed = String(rawUrl || "").trim();
    if (!trimmed) return null;
    if (trimmed.startsWith("/") && !trimmed.startsWith("//")) return trimmed;
    const lower = trimmed.toLowerCase();
    if (lower.startsWith("https://") || lower.startsWith("http://") || lower.startsWith("mailto:")) {
      return trimmed;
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

  function matchBracketLinkEnd(text, start) {
    const bracketStart = text[start] === "!" ? start + 1 : start;
    if (text[bracketStart] !== "[") return -1;
    if (text.startsWith("[[delegation:", bracketStart)) {
      const closeChip = text.indexOf("]]", bracketStart + 13);
      return closeChip >= 0 ? closeChip + 2 : -1;
    }
    const closeBracket = text.indexOf("]", bracketStart + 1);
    if (closeBracket < 0 || text[closeBracket + 1] !== "(") return -1;
    const closeParen = text.indexOf(")", closeBracket + 2);
    if (closeParen < 0) return -1;
    const urlPart = text.slice(closeBracket + 2, closeParen);
    if (/\s/.test(urlPart)) return -1;
    return closeParen + 1;
  }

  function tokenizeCodeShapeProse(text) {
    const tokens = [];
    let i = 0;
    const len = text.length;
    while (i < len) {
      while (i < len && /\s/.test(text[i])) i++;
      if (i >= len) break;
      const start = i;
      let atomic = false;
      while (i < len && !/\s/.test(text[i])) {
        if (text[i] === BACKTICK) {
          const closeEnd = findClosingBacktickRun(text, i);
          if (closeEnd > i) {
            atomic = true;
            i = closeEnd;
            continue;
          }
        }
        if (text[i] === "!" && i + 1 < len && text[i + 1] === "[") {
          const imgEnd = matchBracketLinkEnd(text, i);
          if (imgEnd > i) {
            atomic = true;
            i = imgEnd;
            continue;
          }
        }
        if (text[i] === "[") {
          const linkEnd = matchBracketLinkEnd(text, i);
          if (linkEnd > i) {
            atomic = true;
            i = linkEnd;
            continue;
          }
        }
        i++;
      }
      tokens.push({ text: text.slice(start, i), isAtomic: atomic });
    }
    return tokens;
  }

  function csNormalizeWord(word) {
    const stripped = String(word || "")
      .replace(/^[^a-zA-Z0-9']+/, "")
      .replace(/[^a-zA-Z0-9']+$/, "")
      .replace(/\u2019/g, "'")
      .toLowerCase();
    return stripped || null;
  }

  function csEndsWithSentencePunctuation(word) {
    let slice = word;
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
    if (word.length < 2 || word[word.length - 1] !== ".") return false;
    const stem = word.slice(0, -1);
    if (stem.length === 1 && stem >= "A" && stem <= "Z") return true;
    return CS_ABBREVIATIONS.has(stem.toLowerCase());
  }

  function csStartsSentenceToken(word) {
    let slice = word;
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

  function splitCodeShapeSentences(paragraph) {
    const tokens = tokenizeCodeShapeProse(paragraph);
    const sentences = [];
    let current = [];
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      current.push(token.text);
      if (i + 1 >= tokens.length || token.isAtomic) continue;
      const next = tokens[i + 1];
      if (
        csEndsWithSentencePunctuation(token.text) &&
        !csIsAbbreviationOrInitial(token.text) &&
        csStartsSentenceToken(next.text)
      ) {
        sentences.push(current.join(" "));
        current = [];
      }
    }
    if (current.length > 0) sentences.push(current.join(" "));
    return sentences;
  }

  function splitParentheticalChunks(sentence) {
    const stack = [];
    const pairs = [];
    let i = 0;
    while (i < sentence.length) {
      if (sentence[i] === BACKTICK) {
        const closeEnd = findClosingBacktickRun(sentence, i);
        if (closeEnd > i) { i = closeEnd; continue; }
      }
      if (sentence[i] === "[") {
        const linkEnd = matchBracketLinkEnd(sentence, i);
        if (linkEnd > i) { i = linkEnd; continue; }
      }
      if (i === 0 || /\s/.test(sentence[i - 1])) {
        let tokenEnd = i;
        while (tokenEnd < sentence.length && !/\s/.test(sentence[tokenEnd])) tokenEnd++;
        if (sentence.slice(i, tokenEnd).includes("://")) {
          i = tokenEnd;
          continue;
        }
      }
      if (sentence[i] === "(") {
        stack.push(i);
      } else if (sentence[i] === ")" && stack.length > 0) {
        pairs.push({ start: stack.pop(), end: i + 1 });
      }
      i++;
    }
    pairs.sort(function (a, b) { return a.start - b.start; });
    const outer = [];
    for (let p = 0; p < pairs.length; p++) {
      if (outer.length === 0 || pairs[p].start >= outer[outer.length - 1].end) {
        outer.push(pairs[p]);
      }
    }
    const chunks = [];
    let last = 0;
    for (let p = 0; p < outer.length; p++) {
      const pair = outer[p];
      const innerLen = pair.end - 1 - (pair.start + 1);
      if (innerLen < CS_MIN_PARENTHETICAL_INNER_COLS) continue;
      const before = sentence.slice(last, pair.start).trim();
      if (before) chunks.push({ text: before, isParenthetical: false });
      let chunkEnd = pair.end;
      while (chunkEnd < sentence.length && ".,;:!?".includes(sentence[chunkEnd])) chunkEnd++;
      chunks.push({ text: sentence.slice(pair.start, chunkEnd), isParenthetical: true });
      last = chunkEnd;
    }
    const tail = sentence.slice(last).trim();
    if (tail) {
      if (chunks.length > 0 && /^[.,;:!?]+$/.test(tail)) {
        chunks[chunks.length - 1].text += tail;
      } else {
        chunks.push({ text: tail, isParenthetical: false });
      }
    }
    return chunks.length > 0 ? chunks : [{ text: sentence, isParenthetical: false }];
  }

  function csClauseDepthAfterConnector(word, depth, prefixCols, remainingCols) {
    if (remainingCols < CS_MIN_REMAINING_COLS) return null;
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

  function csEndsWithClausePunctuation(word) {
    if (!word) return false;
    const last = word[word.length - 1];
    return last === "," || last === ";" || last === ":" || last === "—" || last === "–";
  }

  function splitCodeShapeClauses(text) {
    const tokens = tokenizeCodeShapeProse(text);
    const segments = [];
    let current = [];
    const totalCols = text.length;
    let currentCols = 0;
    let consumedCols = 0;
    let depth = 0;

    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i];
      const remainingCols = Math.max(0, totalCols - consumedCols);
      if (current.length > 0 && !token.isAtomic) {
        const nextDepth = csClauseDepthAfterConnector(token.text, depth, currentCols, remainingCols);
        if (nextDepth !== null) {
          segments.push({ text: current.join(" "), depth: depth });
          current = [];
          depth = nextDepth;
          currentCols = 0;
        }
      }

      const trailingDash = current.length > 0 && (token.text === "—" || token.text === "–");
      current.push(trailingDash ? "—" : token.text);
      const tokenCols = token.text.length + 1;
      currentCols += tokenCols;
      consumedCols += tokenCols;

      const afterCols = Math.max(0, totalCols - consumedCols);
      const breakAfterPunct = !token.isAtomic && csEndsWithClausePunctuation(token.text) &&
        currentCols >= CS_MIN_PUNCT_PREFIX_COLS && afterCols >= CS_MIN_PUNCT_REMAINING_COLS;
      if (trailingDash || breakAfterPunct) {
        segments.push({ text: current.join(" "), depth: depth });
        current = [];
        depth = Math.max(depth, 1);
        currentCols = 0;
      }
    }

    if (current.length > 0) {
      segments.push({ text: current.join(" "), depth: depth });
    }

    for (let idx = segments.length - 1; idx > 0; idx--) {
      if (segments[idx].text.length < CS_MIN_TRAILING_SEGMENT_COLS) {
        segments[idx - 1].text += " " + segments[idx].text;
        segments.splice(idx, 1);
      }
    }
    return segments;
  }

  function shapeParagraphClauses(paragraph, layoutMode) {
    const mode = normalizeLayoutMode(layoutMode);
    const clean = String(paragraph || "").replace(/\s+/g, " ").trim();
    if (!clean) return [];
    const indent = usesCodeShapeIndent(mode);
    const sentences = splitCodeShapeSentences(clean);
    const lines = [];

    for (let s = 0; s < sentences.length; s++) {
      const sentence = sentences[s];
      if (sentence.length <= CS_DEFAULT_TARGET_WIDTH) {
        lines.push({ text: sentence, depth: 0, parenthetical: false, sentenceStart: true });
        continue;
      }
      const chunks = splitParentheticalChunks(sentence);
      let firstSegment = true;
      let lastDepth = 0;
      for (let c = 0; c < chunks.length; c++) {
        const chunk = chunks[c];
        if (chunk.isParenthetical) {
          const depth = indent ? Math.min(lastDepth + 1, CS_MAX_SUBORDINATE_DEPTH) : 0;
          lines.push({ text: chunk.text, depth: depth, parenthetical: true, sentenceStart: false });
          continue;
        }
        const segments = splitCodeShapeClauses(chunk.text);
        for (let k = 0; k < segments.length; k++) {
          const seg = segments[k];
          const depth = indent ? (firstSegment ? 0 : Math.max(1, seg.depth)) : 0;
          lines.push({
            text: seg.text,
            depth: depth,
            parenthetical: false,
            sentenceStart: firstSegment
          });
          lastDepth = depth;
          firstSegment = false;
        }
      }
    }
    return lines;
  }

  function applyCodeShapeSemanticTokens(htmlText) {
    // Only accent plain-text spans outside HTML tags and placeholder tokens.
    return htmlText.replace(/(<[^>]+>|\x01[A-Z]+\d+\x01)|([^<\x01]+)/g, function (full, tagOrTok, plain) {
      if (tagOrTok) return tagOrTok;
      return plain.replace(/\b([A-Za-z][A-Za-z'’]*|\d+(?:[.,_]\d+)*(?:%|ms|s|px|kb|mb|gb)?)\b/g, function (word) {
        if (/^\d/.test(word)) {
          return '<span class="cs-tok-num">' + word + "</span>";
        }
        const norm = word.replace(/\u2019/g, "'").toLowerCase();
        if (CS_NEGATION_WORDS.has(norm)) {
          return '<span class="cs-tok-neg">' + word + "</span>";
        }
        if (CS_SUBORDINATING_WORDS.has(norm) || CS_COORDINATING_WORDS.has(norm) || CS_ADVERBIAL_WORDS.has(norm)) {
          return '<span class="cs-tok-kw">' + word + "</span>";
        }
        return word;
      });
    });
  }

  function renderInlineMarkdown(raw, opts) {
    const options = opts || {};
    const codeSpans = [];
    let work = String(raw || "").replace(INLINE_CODE_RE, function (_, inner) {
      const idx = codeSpans.length;
      codeSpans.push("<code>" + escapeHtml(inner) + "</code>");
      return TOKEN_MARK + "CODE" + idx + TOKEN_MARK;
    });

    const links = [];
    work = work.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, function (_, label, url) {
      const safe = sanitizeUrl(url);
      if (!safe) return escapeHtml(label);
      const idx = links.length;
      links.push(
        '<a href="' + escapeHtml(safe) + '" target="_blank" rel="noopener noreferrer">' +
        escapeHtml(label) +
        "</a>"
      );
      return TOKEN_MARK + "LINK" + idx + TOKEN_MARK;
    });

    work = escapeHtml(work);

    // Validated [[delegation:ID]] clickable pills (rejects path traversal like ../secret)
    const pills = [];
    work = work.replace(/\[\[delegation:([^\]]+)\]\]/g, function (full, rawId) {
      const cleanId = String(rawId || "").trim();
      if (!VALID_DELEGATION_ID_RE.test(cleanId)) {
        return full;
      }
      const resolvedLabel = typeof options.resolveDelegationLabel === "function"
        ? (options.resolveDelegationLabel(cleanId) || cleanId)
        : cleanId;
      const idx = pills.length;
      pills.push(
        '<button type="button" class="delegation-pill" data-action="open-delegation" data-delegation-id="' +
        cleanId + '" title="' + escapeHtml(cleanId) +
        '"><span class="delegation-pill-glyph" aria-hidden="true">⋔</span>' +
        escapeHtml(resolvedLabel) +
        "</button>"
      );
      return TOKEN_MARK + "PILL" + idx + TOKEN_MARK;
    });

    work = work.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
    work = work.replace(/~~([^~]+)~~/g, "<del>$1</del>");
    work = work.replace(/(^|[^\w*])\*([^*]+)\*(?=[^\w*]|$)/g, "$1<em>$2</em>");

    if (options.semanticTokens) {
      work = applyCodeShapeSemanticTokens(work);
    }

    const pillRe = new RegExp(TOKEN_MARK + "PILL(\\d+)" + TOKEN_MARK, "g");
    const linkRe = new RegExp(TOKEN_MARK + "LINK(\\d+)" + TOKEN_MARK, "g");
    const codeRe = new RegExp(TOKEN_MARK + "CODE(\\d+)" + TOKEN_MARK, "g");
    work = work.replace(pillRe, function (_, idx) {
      return pills[Number(idx)] || "";
    });
    work = work.replace(linkRe, function (_, idx) {
      return links[Number(idx)] || "";
    });
    work = work.replace(codeRe, function (_, idx) {
      return codeSpans[Number(idx)] || "";
    });

    return work;
  }

  function renderShapedParagraphHtml(pLines, layoutMode, inlineOpts) {
    const mode = normalizeLayoutMode(layoutMode);
    if (mode === "plain") {
      return "<p>" + pLines.map(function (ln) {
        return renderInlineMarkdown(ln, inlineOpts);
      }).join("<br />") + "</p>";
    }

    // Group soft-wrapped lines into logical prose runs while honoring hard line breaks (trailing \ or 2+ spaces)
    const runs = [];
    let current = [];
    for (let idx = 0; idx < pLines.length; idx++) {
      const rawLine = pLines[idx];
      const hasBackslashBreak = /\\$/.test(rawLine);
      const hasTwoSpaceBreak = / {2,}$/.test(rawLine);
      const cleaned = hasBackslashBreak ? rawLine.slice(0, -1).trimEnd() : rawLine.trim();
      if (cleaned) current.push(cleaned);
      if (hasBackslashBreak || hasTwoSpaceBreak) {
        if (current.length > 0) {
          runs.push(current.join(" "));
          current = [];
        }
      }
    }
    if (current.length > 0) runs.push(current.join(" "));

    const shapedInlineOpts = Object.assign({}, inlineOpts || {}, {
      semanticTokens: mode === "codeshape"
    });
    const lineHtmlParts = [];
    for (let r = 0; r < runs.length; r++) {
      const shaped = shapeParagraphClauses(runs[r], mode);
      for (let k = 0; k < shaped.length; k++) {
        const seg = shaped[k];
        const cls = "cs-line cs-d" + seg.depth +
          (seg.parenthetical ? " cs-parenthetical" : "") +
          (seg.sentenceStart ? " cs-sent-start" : "");
        lineHtmlParts.push('<span class="' + cls + '">' + renderInlineMarkdown(seg.text, shapedInlineOpts) + "</span>");
      }
    }
    return '<p class="cs-para cs-mode-' + escapeHtml(mode) + '">' + lineHtmlParts.join("\n") + "</p>";
  }

  function renderCodeBlockHtml(lang, codeText) {
    const cleanLang = String(lang || "").trim().toLowerCase();
    const isDiff = cleanLang === "diff" || cleanLang === "patch";
    let bodyHtml;
    if (isDiff) {
      const lines = codeText.split("\n");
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
      }).join("\n");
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

  function renderMarkdown(source, opts) {
    const text = String(source == null ? "" : source).replace(/\r\n/g, "\n");
    if (!text.trim()) return "";
    const options = opts || {};
    const layoutMode = options.layoutMode ? normalizeLayoutMode(options.layoutMode) : "plain";
    const inlineOpts = {
      resolveDelegationLabel: options.resolveDelegationLabel
    };
    const inlineMd = function (line) {
      return renderInlineMarkdown(line, inlineOpts);
    };

    const blocks = [];
    const lines = text.split("\n");
    let i = 0;

    while (i < lines.length) {
      const line = lines[i];

      // Fenced code block
      const fenceMatch = line.match(FENCE_OPEN_RE);
      if (fenceMatch) {
        const fenceChar = fenceMatch[1][0];
        const fenceLen = fenceMatch[1].length;
        const lang = fenceMatch[2].trim();
        const closeRe = new RegExp("^" + fenceChar + "{" + fenceLen + ",}\\s*$");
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
        blocks.push(renderCodeBlockHtml(lang, codeLines.join("\n")));
        continue;
      }

      // Blank line
      if (!line.trim()) {
        i++;
        continue;
      }

      // Horizontal rule
      if (/^\s*(?:---|\*\*\*|___)\s*$/.test(line)) {
        blocks.push("<hr />");
        i++;
        continue;
      }

      // Heading
      const headingMatch = line.match(/^(#{1,4})\s+(.+)$/);
      if (headingMatch) {
        const level = headingMatch[1].length;
        blocks.push("<h" + level + ">" + inlineMd(headingMatch[2].trim()) + "</h" + level + ">");
        i++;
        continue;
      }

      // Blockquote
      if (/^>\s?/.test(line)) {
        const qLines = [];
        while (i < lines.length && /^>\s?/.test(lines[i])) {
          qLines.push(lines[i].replace(/^>\s?/, ""));
          i++;
        }
        blocks.push("<blockquote>" + renderShapedParagraphHtml(qLines, layoutMode, inlineOpts) + "</blockquote>");
        continue;
      }

      // GFM pipe table
      if (
        line.includes("|") &&
        i + 1 < lines.length &&
        /^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$/.test(lines[i + 1])
      ) {
        const splitCells = function (row) {
          return row.trim().replace(/^\|/, "").replace(/\|$/, "").split("|").map(function (c) {
            return c.trim();
          });
        };
        const headers = splitCells(line);
        i += 2;
        const rows = [];
        while (i < lines.length && lines[i].includes("|") && lines[i].trim() !== "") {
          rows.push(splitCells(lines[i]));
          i++;
        }
        const thead = "<thead><tr>" + headers.map(function (h) {
          return "<th>" + inlineMd(h) + "</th>";
        }).join("") + "</tr></thead>";
        const tbody = "<tbody>" + rows.map(function (r) {
          return "<tr>" + headers.map(function (_, colIdx) {
            return "<td>" + inlineMd(r[colIdx] || "") + "</td>";
          }).join("") + "</tr>";
        }).join("") + "</tbody>";
        blocks.push('<div class="md-table-wrap"><table class="md-table">' + thead + tbody + "</table></div>");
        continue;
      }

      // Unordered list
      if (/^\s*[-*+]\s+/.test(line)) {
        const items = [];
        while (i < lines.length && /^\s*[-*+]\s+/.test(lines[i])) {
          items.push(lines[i].replace(/^\s*[-*+]\s+/, ""));
          i++;
        }
        blocks.push("<ul>" + items.map(function (it) {
          return "<li>" + inlineMd(it) + "</li>";
        }).join("") + "</ul>");
        continue;
      }

      // Ordered list
      if (/^\s*\d+\.\s+/.test(line)) {
        const items = [];
        while (i < lines.length && /^\s*\d+\.\s+/.test(lines[i])) {
          items.push(lines[i].replace(/^\s*\d+\.\s+/, ""));
          i++;
        }
        blocks.push("<ol>" + items.map(function (it) {
          return "<li>" + inlineMd(it) + "</li>";
        }).join("") + "</ol>");
        continue;
      }

      // Paragraph
      const pLines = [];
      while (
        i < lines.length &&
        lines[i].trim() !== "" &&
        !FENCE_LINE_RE.test(lines[i]) &&
        !/^(#{1,4})\s+/.test(lines[i]) &&
        !/^>\s?/.test(lines[i]) &&
        !/^\s*[-*+]\s+/.test(lines[i]) &&
        !/^\s*\d+\.\s+/.test(lines[i]) &&
        !/^\s*(?:---|\*\*\*|___)\s*$/.test(lines[i])
      ) {
        pLines.push(lines[i]);
        i++;
      }
      if (pLines.length > 0) {
        blocks.push(renderShapedParagraphHtml(pLines, layoutMode, inlineOpts));
      } else {
        i++;
      }
    }

    return blocks.join("");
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
    if (tsA > 0 && tsB > 0 && tsB !== tsA) {
      return tsB - tsA;
    }

    const idA = extractJobNumericId(a);
    const idB = extractJobNumericId(b);
    if (idB !== idA) {
      return idB - idA;
    }

    if (tsB !== tsA) {
      return tsB - tsA;
    }

    return String((b && b.id) || "").localeCompare(String((a && a.id) || ""));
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
        origin_client_id: "",
        dirty: false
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
      reviewNotes: [],
      pendingAttachments: [],
      openDisclosures: new Set()
    };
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

    // Strip redundant leading TUI prompt/handoff glyphs when rendered inside a system event pill
    let cleaned = trimmed.replace(/^[⋔↳]\s+/, "");
    // Linkify bare dlg_N references (when not already wrapped in [[delegation:...]])
    cleaned = cleaned.replace(/(^|[^\w:\[])(dlg_\d+)\b/g, "$1[[delegation:$2]]");
    return cleaned;
  }

  function normalizeEntryRole(role, text, attachments) {
    switch (role) {
      case "user":
      case "user_prose": {
        const hasAttachments = Array.isArray(attachments) && attachments.length > 0;
        if (!hasAttachments && isSystemHandoffPayloadText(text)) {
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
      }
      if (typeof msg.model === "string") store.model = msg.model;
      if (typeof msg.effort === "string") store.effort = msg.effort;
      if (typeof msg.layout_mode === "string") {
        store.layoutMode = normalizeLayoutMode(msg.layout_mode);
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
        const entry = Object.assign({}, raw, { role: normalizeEntryRole(raw.role, raw.text, raw.attachments) });
        if (entry.submission_id) seenSubmissionIds.add(entry.submission_id);
        store.entries.push(entry);
        if (entry.id != null) store.entryById.set(entry.id, entry);
      }

      for (const [sid, pending] of store.pendingSubmissions.entries()) {
        if (seenSubmissionIds.has(sid)) {
          pending.entry_seen = true;
          if (pending.acked) store.pendingSubmissions.delete(sid);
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

      if (msg.draft && typeof msg.draft === "object") {
        const res = applyDraftEvent(store, msg.draft, true, Boolean(options.isReconnect));
        if (res.applied) changed.push("draft");
      }

      if (msg.deepen && typeof msg.deepen === "object") {
        applyDeepenEvent(store, msg.deepen);
      }

      const draftNeedsFlush = Boolean(options.isReconnect && store.draft.dirty && store.draft.text.length > 0);
      changed.push("snapshot", "entries", "turn", "work", "deepen", "meta");
      return { changed: changed, daemonChanged: daemonChanged, draftNeedsFlush: draftNeedsFlush };
    }

    if (type === "entry_append") {
      const raw = msg.entry && typeof msg.entry === "object" ? msg.entry : msg;
      const role = normalizeEntryRole(raw.role, raw.text, raw.attachments);
      const entry = Object.assign({}, raw, { role: role });

      if (entry.id != null && store.entryById.has(entry.id)) {
        return { changed: [] };
      }

      if (role === "user" && entry.submission_id && store.pendingSubmissions.has(entry.submission_id)) {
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
        return { changed: changed, reconciledSubmission: entry.submission_id };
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
      const updated = Object.assign({}, existing || {}, raw, {
        role: normalizeEntryRole(raw.role || (existing && existing.role), raw.text !== undefined ? raw.text : (existing && existing.text), raw.attachments !== undefined ? raw.attachments : (existing && existing.attachments))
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
      changed.push("entries", "stream");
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
        const nextLayout = normalizeLayoutMode(msg.layout_mode);
        if (nextLayout !== store.layoutMode) {
          store.layoutMode = nextLayout;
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
      const res = applyDraftEvent(store, msg, false, false);
      if (res.applied) changed.push("draft");
      return { changed: changed, draftApplied: res.applied };
    }

    if (type === "submit_ack") {
      const sid = msg.submission_id;
      if (typeof msg.draft_rev === "number" && msg.draft_rev > store.draft.rev) {
        store.draft.rev = msg.draft_rev;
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
        message: msg.message || "Message could not be sent."
      };
      store.failedSubmissions.push(record);
      // Preserve active composer draft: only restore into composer if empty!
      if (!store.draft.text && failedText) {
        store.draft.text = failedText;
        store.draft.cursor = failedText.length;
        store.draft.dirty = true;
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

  function applyDraftEvent(store, obj, isSnapshot, isReconnect) {
    const text = typeof obj.text === "string" ? obj.text : "";
    const rawCursor = typeof obj.cursor === "number" && obj.cursor >= 0 ? obj.cursor : text.length;
    const cursor = Math.min(rawCursor, text.length);
    const rev = typeof obj.rev === "number" && obj.rev >= 0 ? obj.rev : 0;
    const origin = typeof obj.origin_client_id === "string" ? obj.origin_client_id : "";

    if (rev > store.draft.rev) {
      store.draft.rev = rev;
    }

    // Never clobber local typing from our own client_id echo
    if (!isSnapshot && origin && origin === store.clientId) {
      return { applied: false };
    }

    // Never clobber in-flight submissions on reconnect
    if (isReconnect && store.pendingSubmissions.size > 0) {
      return { applied: false };
    }

    // Never clobber unsent local edits
    const preserveLocal =
      (!isSnapshot && store.draft.dirty) ||
      (isReconnect && (store.draft.dirty || (store.draft.text.length > 0 && store.draft.text !== text)));

    if (preserveLocal) {
      store.draft.dirty = true;
      return { applied: false };
    }

    const changed = store.draft.text !== text || store.draft.cursor !== cursor;
    store.draft.text = text;
    store.draft.cursor = cursor;
    store.draft.origin_client_id = origin;
    store.draft.dirty = false;
    return { applied: changed };
  }

  function applyDeepenEvent(store, obj) {
    if (typeof obj.available === "boolean") store.deepen.available = obj.available;
    if (typeof obj.running === "boolean") store.deepen.running = obj.running;
    if (typeof obj.activity === "string") store.deepen.activity = obj.activity;
    else if (obj.activity === null) store.deepen.activity = "";
    if (typeof obj.tool_count === "number") store.deepen.tool_count = obj.tool_count;
    if (typeof obj.can_undo === "boolean") store.deepen.can_undo = obj.can_undo;
    if (typeof obj.origin_client_id === "string") store.deepen.origin_client_id = obj.origin_client_id;
    if (typeof obj.draft_rev === "number" && obj.draft_rev > store.draft.rev) {
      store.draft.rev = obj.draft_rev;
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
    let streamPinnedToBottom = true;

    const $ = function (id) { return doc.getElementById(id); };

    const els = {
      authGate: $("authGate"),
      authForm: $("authForm"),
      authTokenInput: $("authTokenInput"),
      authError: $("authError"),
      authSubmitBtn: $("authSubmitBtn"),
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
      phaseLabel: $("phaseLabel"),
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

    function showAuthGate(errorMsg) {
      if (els.authGate) els.authGate.classList.remove("hidden");
      if (els.authError) {
        if (errorMsg) {
          els.authError.textContent = errorMsg;
          els.authError.classList.remove("hidden");
        } else {
          els.authError.textContent = "";
          els.authError.classList.add("hidden");
        }
      }
      if (els.authTokenInput) {
        win.setTimeout(function () { els.authTokenInput.focus(); }, 30);
      }
    }

    function hideAuthGate() {
      if (els.authGate) els.authGate.classList.add("hidden");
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

    async function apiFetch(path, options) {
      const init = Object.assign({ credentials: "same-origin" }, options || {});
      const resp = await win.fetch(path, init);
      if (resp.status === 401) {
        closeSocket(false);
        setConnectionStatus("disconnected");
        showAuthGate("Session expired. Paste your token to sign in again.");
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
          applyAuthIdentity(authInfo && authInfo.method, authInfo && authInfo.user);
          hideAuthGate();
          connectWebSocket();
          return;
        }
        if (resp.status === 401) {
          setConnectionStatus("disconnected");
          showAuthGate("");
          return;
        }
        setConnectionStatus("disconnected");
        showAuthGate("Unable to verify session (" + resp.status + ").");
      } catch (_) {
        setConnectionStatus("disconnected");
        showAuthGate("Unable to reach assistant daemon.");
      }
    }

    async function signOut() {
      if (authMethod === "tailscale") {
        showToast("Authentication is managed by Tailscale Serve.");
        return;
      }
      signedOut = true;
      applyAuthIdentity("", "");
      closeSocket(false);
      setConnectionStatus("disconnected");
      try {
        await win.fetch("/api/logout", {
          method: "POST",
          credentials: "same-origin"
        });
      } catch (_) {}
      store.entries = [];
      store.entryById.clear();
      store.pendingSubmissions.clear();
      store.failedSubmissions = [];
      store.delegationDetails.clear();
      store.work = normalizeWork(null);
      store.activeThread = { type: "assistant", id: "assistant" };
      renderAll();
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
      closeSocket(false);
      setConnectionStatus(hasConnectedOnce ? "reconnecting" : "disconnected");

      let socket;
      try {
        socket = new win.WebSocket(wsUrl());
      } catch (_) {
        scheduleReconnect();
        return;
      }
      ws = socket;

      socket.onopen = function () {
        if (ws !== socket) return;
        const isReconnect = hasConnectedOnce;
        currentSocketIsReconnect = isReconnect;
        hasConnectedOnce = true;
        store.reconnectAttempt = 0;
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
          checkAuthAndBoot();
          return;
        }
        const isServiceRestart = Boolean((ev && ev.code === 1012) || store.daemonRestarting);
        if (isServiceRestart) {
          store.reconnectAttempt = 0;
        }
        scheduleReconnect(isServiceRestart);
      };
    }

    function handleIncomingEvent(msg) {
      const res = applyServerEvent(store, msg, { isReconnect: currentSocketIsReconnect });
      const changed = res.changed || [];

      if (changed.includes("daemon_restarting")) {
        setConnectionStatus("reconnecting");
      }
      if (res.draftNeedsFlush) {
        sendOp({
          op: "draft_update",
          text: store.draft.text,
          cursor: store.draft.cursor,
          base_rev: store.draft.rev
        });
        store.draft.dirty = false;
      }

      if (changed.includes("meta")) renderComposerMeta();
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
      if (changed.includes("entries") || changed.includes("snapshot")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(true);
        }
      } else if (changed.includes("display")) {
        if (store.activeThread.type === "assistant") {
          renderAssistantStream(false);
        } else if (store.activeThread.type === "delegation") {
          renderDelegationStream();
        }
      } else if (changed.includes("entry_update") && res.entry) {
        if (store.activeThread.type === "assistant") {
          patchEntryDom(res.entry);
        }
      }
      if (changed.includes("stream") && store.activeThread.type === "assistant") {
        patchLiveStreamingNodes();
      }
      if (changed.includes("notice") && res.noticeText) {
        showToast(res.noticeText);
      }
      if (changed.includes("submit_nack") && res.failed) {
        showToast(res.failed.message || "Message failed to send.");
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
      store.delegationLoading.add(id);
      if (!quiet && store.activeThread.type === "delegation" && store.activeThread.id === id) {
        renderDelegationStream();
      }

      try {
        const resp = await apiFetch("/api/delegations/" + encodeURIComponent(id), {
          method: "GET"
        });
        if (resp.status === 401) return;
        if (resp.ok) {
          const data = await resp.json();
          const rawDetail = data && data.delegation ? data.delegation : data;
          store.delegationDetails.set(id, normalizeDelegationDetail(rawDetail));
        }
      } catch (_) {
        // Fallback to work summary already in store
      } finally {
        store.delegationLoading.delete(id);
        if (store.activeThread.type === "delegation" && store.activeThread.id === id) {
          renderHeader();
          renderDelegationStream();
          renderComposerMeta();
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

    function renderRailList(container, items) {
      if (!container) return;
      container.innerHTML = items.map(function (job) {
        const active = store.activeThread.type === "delegation" && store.activeThread.id === job.id;
        const needsCls = job.state === "needs_you" ? " needs-you" : "";
        const handle = job.handle || (job.numeric_id ? "#" + job.numeric_id : "");
        return (
          '<button type="button" class="rail-row' + (active ? " active" : "") + needsCls +
          '" data-action="open-delegation" data-delegation-id="' + escapeHtml(job.id) + '">' +
            '<span class="' + dotClassForState(job.state) + '" aria-hidden="true"></span>' +
            '<span class="rail-row-title">' + escapeHtml(job.title || job.id) + "</span>" +
            (handle ? '<span class="rail-row-handle">' + escapeHtml(handle) + "</span>" : "") +
          "</button>"
        );
      }).join("");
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
        renderRailList(listEl, items);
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
        renderRailList(els.railRecentList, visibleRecent);
        if (overflow && els.railRecentList) {
          const moreLabel = recentRailExpanded
            ? "Show less"
            : ("Show all (" + recentItems.length + ")");
          els.railRecentList.insertAdjacentHTML(
            "beforeend",
            '<button type="button" class="rail-more-btn" data-action="toggle-recent-all" aria-expanded="' +
              (recentRailExpanded ? "true" : "false") + '">' +
              escapeHtml(moreLabel) +
            "</button>"
          );
        }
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
      if (els.phaseLabel) {
        if (store.turn.busy && store.activeThread.type === "assistant") {
          els.phaseLabel.textContent = store.turn.phase === "thinking" ? "Thinking…" : "Working…";
          els.phaseLabel.classList.remove("hidden");
        } else {
          els.phaseLabel.classList.add("hidden");
        }
      }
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
        layoutMode: layoutOverride || store.layoutMode,
        resolveDelegationLabel: resolveDelegationLabel
      });
    }

    function buildToolReasoningBodyHtml(card, fallbackCmd) {
      const rawReasoning = String((card && card.reasoning) || "").trim();
      const depth = Number(card && card.depth) || 0;
      const inlineOpts = { resolveDelegationLabel: resolveDelegationLabel };

      if (!rawReasoning) {
        return {
          hasReasoning: false,
          html: '<span class="tool-command-fallback">' + escapeHtml(fallbackCmd) + "</span>"
        };
      }

      const normalized = normalizeReasoningLead(rawReasoning);
      const isCodemode = String((card && card.tool_name) || "") === "codemode";

      if (depth === 0 && store.toolReasoningMode === "codeshape") {
        const lines = shapeParagraphClauses(normalized, "codeshape");
        if (lines.length > 0) {
          const lineCap = (!isCodemode && store.toolReasoningLines > 0) ? store.toolReasoningLines : null;
          const truncated = lineCap != null && lines.length > lineCap;
          const parts = lines.map(function (seg, idx) {
            const overflow = truncated && idx >= lineCap;
            const isLastVisible = truncated && idx === lineCap - 1;
            const cls = "cs-line cs-d" + seg.depth +
              (seg.parenthetical ? " cs-parenthetical" : "") +
              (overflow ? " tool-line-overflow" : "");
            return (
              '<span class="' + cls + '">' +
                renderInlineMarkdown(seg.text, inlineOpts) +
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

      // Compact mode (or nested tool card): render normalized reasoning inline via Markdown.
      const compactLines = normalized.split(/\n+/).map(function (ln) {
        return ln.trim();
      }).filter(Boolean);
      const inlineHtml = compactLines.length > 1
        ? compactLines.map(function (ln) {
            return '<span class="tool-reasoning-line">' + renderInlineMarkdown(ln, inlineOpts) + "</span>";
          }).join("\n")
        : renderInlineMarkdown(compactLines[0] || normalized, inlineOpts);

      return {
        hasReasoning: true,
        html: '<span class="tool-reasoning-inline">' + inlineHtml + "</span>"
      };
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
          '<div class="submit-error-title">Failed to send · ' + escapeHtml(rec.message) + "</div>" +
          (rec.text ? '<div class="submit-error-preview">' + escapeHtml(rec.text) + "</div>" : "") +
        "</div>" +
        '<div class="submit-error-actions">' +
          '<button type="button" class="btn-deny" data-action="edit-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '">Edit</button>' +
          '<button type="button" class="btn-approve" data-action="retry-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '">Retry</button>' +
          '<button type="button" class="ann-del" data-action="dismiss-failed" data-failed-id="' + escapeHtml(rec.submission_id) + '" aria-label="Dismiss">×</button>' +
        "</div>";
      return el;
    }

    function buildApprovalCardHtml(job, choices) {
      const handle = job.handle || (job.numeric_id ? "#" + job.numeric_id : job.id);
      const prompt = (job.question && job.question.prompt) || job.blocker_text || job.blocker || job.title || "Needs your approval";
      const effRev = (job.guard && job.guard.rev != null) ? job.guard.rev : job.rev;
      const effSeq = (job.guard && job.guard.decision_seq != null) ? job.guard.decision_seq : job.decision_seq;
      const revAttr = effRev != null ? ' data-rev="' + escapeHtml(String(effRev)) + '"' : "";
      const seqAttr = effSeq != null ? ' data-decision-seq="' + escapeHtml(String(effSeq)) + '"' : "";
      const rawChoices = Array.isArray(choices) && choices.length > 0
        ? choices
        : (job.question && Array.isArray(job.question.choices) && job.question.choices.length > 0
            ? job.question.choices
            : (Array.isArray(job.question_choices) ? job.question_choices : []));
      const choiceList = rawChoices;

      let actionsHtml;
      if (choiceList.length > 0) {
        actionsHtml =
          '<div class="b3-choices">' +
            choiceList.map(function (ch) {
              return (
                '<button type="button" class="btn-choice" data-action="approve-decision" data-delegation-id="' +
                escapeHtml(job.id) + '" data-decision="' + escapeHtml(ch) + '"' + revAttr + seqAttr + ">" +
                  escapeHtml(ch) +
                "</button>"
              );
            }).join("") +
          "</div>";
      } else {
        actionsHtml =
          '<div class="b3-actions">' +
            '<button type="button" class="btn-deny" data-action="approve-decision" data-delegation-id="' +
            escapeHtml(job.id) + '" data-decision="deny"' + revAttr + seqAttr + ">Deny</button>" +
            '<button type="button" class="btn-approve" data-action="approve-decision" data-delegation-id="' +
            escapeHtml(job.id) + '" data-decision="approve"' + revAttr + seqAttr + ">Approve</button>" +
          "</div>";
      }

      return (
        '<div class="approval-entry" data-approval-id="' + escapeHtml(job.id) + '">' +
          '<div class="b3-block">' +
            '<div class="b3-row">' +
              '<div class="b3-left">' +
                '<span class="b3-diamond" aria-hidden="true">◆</span>' +
                '<div class="b3-copy">' +
                  escapeHtml(prompt) +
                  '<button type="button" class="b3-meta" data-action="open-delegation" data-delegation-id="' + escapeHtml(job.id) + '">' +
                    escapeHtml(handle) +
                  "</button>" +
                "</div>" +
              "</div>" +
              (choiceList.length === 0 ? actionsHtml : "") +
            "</div>" +
            (choiceList.length > 0 ? actionsHtml : "") +
            '<div class="b3-note-row">' +
              '<input type="text" class="b3-note-input" data-approval-note="' + escapeHtml(job.id) + '" placeholder="Optional note…" aria-label="Optional approval note" />' +
            "</div>" +
          "</div>" +
        "</div>"
      );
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
      }
      host.innerHTML = store.work.needs_you.map(function (job) {
        return buildApprovalCardHtml(job, job.question_choices);
      }).join("");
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

      // Sync outer card classes (state, depth, open) while preserving DOM node identity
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

      // Sync optional failed command preview line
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

      // Sync disclosure details body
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
      if (liveHost) {
        els.streamInner.insertBefore(next, liveHost);
      } else {
        els.streamInner.appendChild(next);
      }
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
        const needsHost = doc.getElementById("surfacedNeedsYouHost");
        if (needsHost) {
          els.streamInner.insertBefore(liveHost, needsHost);
        } else {
          els.streamInner.appendChild(liveHost);
        }
      }

      let html = "";
      if (hasReasoning) {
        const isOpen = store.openDisclosures.has("live_reasoning");
        const rawR = store.turn.streaming_reasoning;
        const preview = rawR.replace(/\s+/g, " ").trim();
        const shortPreview = preview.length > 96 ? (preview.slice(0, 95) + "…") : preview;
        html +=
          '<div class="disclosure reasoning-card live-reasoning' + (isOpen ? " open" : "") + '" data-disclosure-key="live_reasoning">' +
            '<button type="button" class="disclosure-toggle reasoning-toggle" data-action="toggle-disclosure" aria-expanded="' + (isOpen ? "true" : "false") + '">' +
              '<span class="disclosure-chevron" aria-hidden="true">▸</span>' +
              '<span class="reasoning-tag">Thinking…</span>' +
              (shortPreview ? '<span class="reasoning-preview">' + escapeHtml(shortPreview) + "</span>" : "") +
            "</button>" +
            '<div class="disclosure-body reasoning-disclosure-body"><div class="reasoning-body prose">' + renderProseMarkdown(rawR) + "</div></div>" +
          "</div>";
      }
      if (hasText) {
        html += '<div class="prose">' + renderProseMarkdown(store.turn.streaming_text) + "</div>";
      }
      if (showBusy) {
        const phaseTxt = store.turn.phase === "thinking" ? "Thinking…" : "Working…";
        html += '<div class="stream-indicator"><span class="dot pulse" aria-hidden="true"></span><span>' + escapeHtml(phaseTxt) + "</span></div>";
      }

      liveHost.innerHTML = html;
      if (stick) scrollToBottom(false);
    }

    function renderAssistantStream(autoScroll) {
      if (!els.streamInner) return;
      const stick = autoScroll && isNearBottom();
      els.streamInner.classList.add("stream-assistant");
      els.streamInner.innerHTML = "";

      if (
        store.entries.length === 0 &&
        store.failedSubmissions.length === 0 &&
        !store.turn.busy &&
        store.work.needs_you.length === 0
      ) {
        const empty = doc.createElement("div");
        empty.className = "empty-state";
        empty.innerHTML =
          '<span class="brand-glyph empty-state-glyph" aria-hidden="true">⋔</span>' +
          '<p class="empty-state-title">Simplex Assistant</p>' +
          '<p class="empty-state-sub">Start a conversation or switch to a delegation in the rail.</p>';
        els.streamInner.appendChild(empty);
        return;
      }

      for (const entry of store.entries) {
        els.streamInner.appendChild(buildEntryDom(entry));
      }

      for (const failed of store.failedSubmissions) {
        els.streamInner.appendChild(buildFailedSubmissionDom(failed));
      }

      patchLiveStreamingNodes();
      renderSurfacedNeedsYou();

      if (stick) scrollToBottom(false);
    }

    function renderDelegationStream() {
      if (!els.streamInner || store.activeThread.type !== "delegation") return;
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
      const approvalHtml = state === "needs_you"
        ? buildApprovalCardHtml(data, detailChoices)
        : "";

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
                '<div class="timeline-event-head">' +
                  '<span class="timeline-event-kind">' + escapeHtml(eventKindLabel(kind)) + "</span>" +
                  (ts ? '<span class="timeline-event-time">' + escapeHtml(ts) + "</span>" : "") +
                "</div>" +
                '<div class="timeline-event-body prose">' + renderProseMarkdown(ev.text || "") + "</div>" +
              "</div>"
            );
          }).join("") +
        "</div>"
      ) : (
        loading
          ? '<div class="stream-indicator"><span class="dot pulse" aria-hidden="true"></span><span>Loading delegation transcript…</span></div>'
          : (data.progress || data.last_progress
              ? '<div class="notice-row">' + escapeHtml(data.progress || data.last_progress) + "</div>"
              : "")
      );

      els.streamInner.innerHTML =
        '<section class="delegation-header-card">' +
          '<div class="delegation-title-line">' +
            '<h1 class="delegation-title">' + escapeHtml(data.title || id) + "</h1>" +
          "</div>" +
          (metaParts.length ? '<div class="delegation-meta-line">' + metaParts.map(function (m) {
            return "<span>" + escapeHtml(m) + "</span>";
          }).join("") + "</div>" : "") +
          (data.goal ? '<p class="delegation-goal">' + escapeHtml(data.goal) + "</p>" : "") +
          '<div class="delegation-actions-bar">' + actionBtns.join("") + "</div>" +
        "</section>" +
        approvalHtml +
        errorHtml +
        artifactsHtml +
        outcomeHtml +
        timelineHtml;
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

    function keepLatestMessageVisibleOnMobile(smooth) {
      if (!streamPinnedToBottom || !els.stream) return;
      const runScroll = function () {
        if (streamPinnedToBottom) scrollToBottom(smooth);
      };
      if (typeof win.requestAnimationFrame === "function") {
        win.requestAnimationFrame(runScroll);
      } else {
        runScroll();
      }
      win.setTimeout(function () {
        if (streamPinnedToBottom) scrollToBottom(false);
      }, 120);
    }

    function syncMobileViewportState(opts) {
      const options = opts || {};
      if (!els.app) return;
      const isMobile = win.innerWidth < MOBILE_BREAKPOINT;

      if (!isMobile) {
        mobileComposerFocused = false;
        mobileKbWasOpen = false;
        els.app.classList.remove("mobile-composer-focused", "mobile-kb-open");
        if (doc.documentElement && doc.documentElement.style) {
          doc.documentElement.style.removeProperty("--vvh");
        }
        autoResizeComposer();
        return;
      }

      const vv = win.visualViewport;
      const currentVh = (vv && typeof vv.height === "number" && vv.height > 0)
        ? vv.height
        : win.innerHeight;
      const currentVw = (vv && typeof vv.width === "number" && vv.width > 0)
        ? vv.width
        : win.innerWidth;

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

      const shrunkFromInner = vv ? (win.innerHeight - vv.height > 110) : false;
      const shrunkFromBaseline = mobileBaselineViewportHeight - currentVh > 110;
      const kbOpen = Boolean(shrunkFromInner || (mobileComposerFocused && shrunkFromBaseline));

      els.app.classList.toggle("mobile-composer-focused", mobileComposerFocused);
      els.app.classList.toggle("mobile-kb-open", kbOpen);
      autoResizeComposer();

      if (kbOpen && vv && vv.offsetTop > 0 && (!vv.scale || vv.scale <= 1.01) && typeof win.scrollTo === "function") {
        win.scrollTo(0, 0);
      }

      const kbJustOpened = kbOpen && !mobileKbWasOpen;
      mobileKbWasOpen = kbOpen;

      if (kbJustOpened || (options.keepBottom && (mobileComposerFocused || kbOpen))) {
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
      store.draft.text = text;
      store.draft.cursor = cursor;
      store.draft.dirty = true;

      if (draftDebounceTimer) win.clearTimeout(draftDebounceTimer);
      draftDebounceTimer = win.setTimeout(function () {
        draftDebounceTimer = null;
        if (store.activeThread.type !== "assistant") return;
        const ok = sendOp({
          op: "draft_update",
          text: store.draft.text,
          cursor: store.draft.cursor,
          base_rev: store.draft.rev,
          client_id: store.clientId
        });
        if (ok) store.draft.dirty = false;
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

    async function submitComposerMessage() {
      const rawText = els.composerInput ? els.composerInput.value.trim() : "";
      const notes = getThreadReviewNotes();
      const notesBlock = formatReviewNotesBlock(notes);
      const combined = [rawText, notesBlock].filter(Boolean).join("\n\n");

      if (store.activeThread.type === "delegation") {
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

      if (store.pendingAttachments.some(function (a) { return a.status === "uploading"; })) {
        showToast("Waiting for upload to finish…");
        return;
      }
      const attachments = store.pendingAttachments
        .filter(function (a) { return a.status === "ready" && a.meta; })
        .map(function (a) { return a.meta; });
      if (!combined && attachments.length === 0) return;

      const submissionId = generateId("sub");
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

      if (els.composerInput) {
        els.composerInput.value = "";
        autoResizeComposer();
      }
      cancelPendingDraftSync();
      store.draft.text = "";
      store.draft.cursor = 0;
      store.draft.dirty = false;
      clearThreadReviewNotes();
      clearPendingAttachments();
      renderAssistantStream(true);
      renderComposerControls();
    }

    async function sendApprovalDecision(delegationId, decision, rev, decisionSeq, triggerBtn) {
      const noteEl = doc.querySelector('[data-approval-note="' + escapeSelector(delegationId) + '"]');
      const inlineNote = noteEl ? noteEl.value.trim() : "";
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

        if (noteEl) noteEl.value = "";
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

    function toggleRail(forceCollapsed) {
      if (!els.app) return;
      if (typeof forceCollapsed === "boolean") {
        els.app.classList.toggle("rail-collapsed", forceCollapsed);
      } else {
        els.app.classList.toggle("rail-collapsed");
      }
      const isOpenOnMobile = win.innerWidth < MOBILE_BREAKPOINT && !els.app.classList.contains("rail-collapsed");
      if (isOpenOnMobile) {
        closeMenus();
        if (els.composerInput && doc.activeElement === els.composerInput && typeof els.composerInput.blur === "function") {
          els.composerInput.blur();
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

    function renderAll() {
      renderHeader();
      renderRail();
      renderComposerMeta();
      renderReviewNotesTray();
      renderConnectionTurnIndicator();
      if (store.activeThread.type === "assistant") {
        renderAssistantStream(false);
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

      if (els.themeToggleItem) {
        els.themeToggleItem.addEventListener("click", function () {
          const cur = doc.documentElement.getAttribute("data-theme") || "dark";
          applyTheme(cur === "dark" ? "light" : "dark");
          closeMenus();
        });
      }
      if (els.reconnectItem) {
        els.reconnectItem.addEventListener("click", function () {
          closeMenus();
          store.reconnectAttempt = 0;
          connectWebSocket();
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
            const text = codeEl ? codeEl.textContent : "";
            if (win.navigator && win.navigator.clipboard && win.navigator.clipboard.writeText) {
              win.navigator.clipboard.writeText(text).then(function () {
                actionEl.textContent = "Copied";
                win.setTimeout(function () { actionEl.textContent = "Copy"; }, 1400);
              }).catch(function () {});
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
              if (els.composerInput) {
                els.composerInput.value = rec.text;
                autoResizeComposer();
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
                renderPendingAttachments();
              }
              submitComposerMessage();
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
            syncMobileViewportState({ keepBottom: true });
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
      if (win.innerWidth < MOBILE_BREAKPOINT) {
        toggleRail(true);
      }
      if (win.visualViewport && typeof win.visualViewport.addEventListener === "function") {
        win.visualViewport.addEventListener("resize", function () {
          syncMobileViewportState({ keepBottom: true });
        });
        win.visualViewport.addEventListener("scroll", function () {
          syncMobileViewportState();
        });
      }
      if (typeof win.addEventListener === "function") {
        win.addEventListener("resize", function () {
          syncMobileViewportState({ keepBottom: mobileComposerFocused });
        });
      }
      bindEvents();
      syncMobileViewportState();
      renderAll();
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
      extractAndClearHashToken: extractAndClearHashToken,
      normalizeLayoutMode: normalizeLayoutMode,
      normalizeToolReasoningMode: normalizeToolReasoningMode,
      normalizeReasoningLead: normalizeReasoningLead,
      toolCardGlyph: toolCardGlyph,
      shapeParagraphClauses: shapeParagraphClauses,
      renderMarkdown: renderMarkdown,
      renderInlineMarkdown: renderInlineMarkdown,
      normalizeWork: normalizeWork,
      normalizeEntryRole: normalizeEntryRole,
      formatSystemEventText: formatSystemEventText,
      normalizeDelegationDetail: normalizeDelegationDetail,
      createStore: createStore,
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
