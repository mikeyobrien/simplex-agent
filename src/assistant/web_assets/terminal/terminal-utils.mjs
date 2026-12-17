const ANSI_REGEX =
  // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI escape sequence stripping
  /(?:\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|\x1b[P^_X][^\x1b]*\x1b\\|\x1b[@-Z\\-_])/g;

export function stripAnsi(input) {
  if (!input) return "";
  return (
    String(input)
      .replace(ANSI_REGEX, "")
      .replace(/\r\n/g, "\n")
      .replace(/\r/g, "")
      // biome-ignore lint/suspicious/noControlCharactersInRegex: intentional non-printable control character stripping
      .replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, "")
  );
}

export function sanitizeExternalUrl(raw) {
  if (!raw || typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return null;
    }
    return parsed.href;
  } catch (_) {
    return null;
  }
}

export function detectLocalPorts(rawText) {
  const clean = stripAnsi(rawText);
  if (!clean) return [];
  const re =
    /(?:(https?):\/\/)?(?<![A-Za-z0-9._-])(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]|\[::\]):(\d{1,5})(\/[^\s"'<>\)\]]*)?/gi;
  const byPort = new Map();
  let match;
  while ((match = re.exec(clean)) !== null) {
    const scheme = (match[1] || "http").toLowerCase();
    const portNum = Number.parseInt(match[3], 10);
    if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) continue;
    let urlPath = match[4] || "";
    while (urlPath.length > 0 && /[.,);:]/.test(urlPath[urlPath.length - 1])) {
      urlPath = urlPath.slice(0, -1);
    }
    const url = scheme + "://127.0.0.1:" + portNum + urlPath;
    byPort.set(portNum, {
      port: portNum,
      url: url,
      displayLabel: ":" + portNum,
    });
  }
  return Array.from(byPort.values());
}

export class Osc8Tracker {
  constructor(maxEntries = 256) {
    this.maxEntries = maxEntries;
    this._state = "normal";
    this._oscBuf = "";
    this._activeUri = null;
    this._activeLabel = "";
    this._linksByLabel = new Map();
    this._recent = [];
  }

  reset() {
    this._state = "normal";
    this._oscBuf = "";
    this._activeUri = null;
    this._activeLabel = "";
    this._linksByLabel.clear();
    this._recent.length = 0;
  }

  feed(chunk) {
    if (!chunk) return;
    const text = typeof chunk === "string" ? chunk : new TextDecoder().decode(chunk);
    for (let i = 0; i < text.length; i++) {
      const ch = text[i];
      if (this._state === "normal") {
        if (ch === "\x1b") {
          this._state = "esc";
        } else if (this._activeUri) {
          if (ch === "\r" || ch === "\n") {
            this._commitActive();
          } else if (this._activeLabel.length < 256) {
            this._activeLabel += ch;
          }
        }
      } else if (this._state === "esc") {
        if (ch === "]") {
          this._state = "osc";
          this._oscBuf = "";
        } else if (ch === "[") {
          this._state = "csi";
        } else {
          this._state = "normal";
        }
      } else if (this._state === "csi") {
        const code = ch.charCodeAt(0);
        if (code >= 0x40 && code <= 0x7e) {
          this._state = "normal";
        }
      } else if (this._state === "osc") {
        if (ch === "\x07") {
          this._handleOsc(this._oscBuf);
          this._oscBuf = "";
          this._state = "normal";
        } else if (ch === "\x1b") {
          this._state = "osc_esc";
        } else if (this._oscBuf.length < 2048) {
          this._oscBuf += ch;
        }
      } else if (this._state === "osc_esc") {
        if (ch === "\\") {
          this._handleOsc(this._oscBuf);
        }
        this._oscBuf = "";
        this._state = "normal";
      }
    }
  }

  _handleOsc(osc) {
    if (!osc.startsWith("8;")) return;
    const rest = osc.slice(2);
    const semi = rest.indexOf(";");
    if (semi === -1) return;
    const rawUri = rest.slice(semi + 1).trim();
    if (!rawUri) {
      this._commitActive();
      this._activeUri = null;
      this._activeLabel = "";
      return;
    }
    const safe = sanitizeExternalUrl(rawUri);
    if (this._activeUri) {
      this._commitActive();
    }
    this._activeUri = safe;
    this._activeLabel = "";
  }

  _commitActive() {
    if (!this._activeUri) return;
    const label = this._activeLabel.trim();
    if (!label) return;
    const uri = this._activeUri;
    if (this._linksByLabel.has(label)) {
      this._linksByLabel.delete(label);
    }
    this._linksByLabel.set(label, uri);
    if (this._linksByLabel.size > this.maxEntries) {
      const oldestKey = this._linksByLabel.keys().next().value;
      this._linksByLabel.delete(oldestKey);
    }
    this._recent.push({ label, uri });
    if (this._recent.length > this.maxEntries) {
      this._recent.shift();
    }
  }

  resolveLabel(label) {
    if (!label) return null;
    const trimmed = String(label).trim();
    return this._linksByLabel.get(trimmed) || null;
  }

  findMatchesInLine(lineText) {
    if (!lineText || this._linksByLabel.size === 0) return [];
    const results = [];
    const seen = new Set();
    for (const [label, uri] of this._linksByLabel.entries()) {
      if (!label) continue;
      let idx = lineText.indexOf(label);
      while (idx !== -1) {
        const key = idx + ":" + label.length;
        if (!seen.has(key)) {
          seen.add(key);
          results.push({
            text: label,
            uri: uri,
            startIndex: idx,
            endIndex: idx + label.length - 1,
          });
        }
        idx = lineText.indexOf(label, idx + label.length);
      }
    }
    results.sort((a, b) => a.startIndex - b.startIndex);
    return results;
  }
}

export function parseUrls(lineText) {
  if (!lineText) return [];
  const re = /https?:\/\/[^\s"'<>]+/gi;
  const results = [];
  let match;
  while ((match = re.exec(lineText)) !== null) {
    let raw = match[0];
    let prevRaw;
    do {
      prevRaw = raw;
      while (raw.length > 0 && /[.,;:!?]/.test(raw[raw.length - 1])) {
        raw = raw.slice(0, -1);
      }
      while (
        raw.endsWith(")") &&
        (raw.match(/\(/g) || []).length < (raw.match(/\)/g) || []).length
      ) {
        raw = raw.slice(0, -1);
      }
      while (
        raw.endsWith("]") &&
        (raw.match(/\[/g) || []).length < (raw.match(/\]/g) || []).length
      ) {
        raw = raw.slice(0, -1);
      }
    } while (raw !== prevRaw);
    const safe = sanitizeExternalUrl(raw);
    if (!safe) continue;
    results.push({
      text: raw,
      url: safe,
      startIndex: match.index,
      endIndex: match.index + raw.length - 1,
    });
  }
  return results;
}

const FILE_EXT_PATTERN =
  "zig|ts|tsx|js|jsx|mjs|cjs|rs|go|py|c|h|cc|cpp|hpp|css|html|json|zon|md|sh|bash|zsh|yaml|yml|toml|sql|rb|java|kt|swift|txt";

export function parseFileReferences(lineText) {
  if (!lineText) return [];
  const re = new RegExp(
    "(?<![A-Za-z0-9_:/-])((?:\\.{1,2}\\/|\\/)?[A-Za-z0-9_@.-]+(?:\\/[A-Za-z0-9_@.-]+)*\\.(?:" +
      FILE_EXT_PATTERN +
      ")):(\\d{1,7})(?::(\\d{1,5}))?(?![A-Za-z0-9_])",
    "g"
  );
  const results = [];
  let match;
  while ((match = re.exec(lineText)) !== null) {
    const start = match.index;
    const prefix = lineText.slice(Math.max(0, start - 8), start);
    if (/https?:\/\/$/i.test(prefix)) continue;
    const filePath = match[1];
    const lineNum = Number.parseInt(match[2], 10);
    const colNum = match[3] ? Number.parseInt(match[3], 10) : null;
    if (!Number.isInteger(lineNum) || lineNum < 1) continue;
    results.push({
      text: match[0],
      path: filePath,
      line: lineNum,
      col: colNum,
      startIndex: start,
      endIndex: start + match[0].length - 1,
    });
  }
  return results;
}

export function extractRecentTerminalOutput(lines, maxLines = 25) {
  if (!Array.isArray(lines) || lines.length === 0) return "";
  const cleaned = lines.map((ln) => stripAnsi(ln).replace(/\s+$/, ""));
  let end = cleaned.length - 1;
  while (end >= 0 && cleaned[end].length === 0) end--;
  if (end < 0) return "";
  const start = Math.max(0, end - maxLines + 1);
  return cleaned
    .slice(start, end + 1)
    .join("\n")
    .trim();
}

export function formatSendToChatSnippet({
  text,
  cwd = "",
  sessionTitle = "terminal",
  maxLines = 80,
  maxChars = 4000,
} = {}) {
  const clean = stripAnsi(text || "");
  const allLines = clean.split("\n");
  let first = 0;
  while (first < allLines.length && allLines[first].trim() === "") first++;
  let last = allLines.length - 1;
  while (last >= first && allLines[last].trim() === "") last--;
  if (first > last) return "";

  let slice = allLines.slice(first, last + 1);
  let truncated = false;
  if (slice.length > maxLines) {
    slice = slice.slice(slice.length - maxLines);
    truncated = true;
  }
  let body = slice.join("\n");
  if (body.length > maxChars) {
    body = body.slice(body.length - maxChars);
    truncated = true;
  }
  if (truncated) {
    body = "… (truncated)\n" + body;
  }
  const title = (sessionTitle || "terminal").trim() || "terminal";
  const bt = String.fromCharCode(96);
  const meta = cwd ? bt + title + bt + " · " + bt + cwd + bt : bt + title + bt;
  const fence = body.includes(bt + bt + bt) ? "~~~~" : bt + bt + bt;
  return "Terminal (" + meta + "):\n" + fence + "\n" + body + "\n" + fence;
}

export function encodeAccessoryKey(keyId, modifiers = {}) {
  const ctrl = Boolean(modifiers && modifiers.ctrl);
  const alt = Boolean(modifiers && modifiers.alt);
  const prefix = alt ? "\x1b" : "";
  switch (keyId) {
    case "esc":
      return "\x1b";
    case "tab":
      return "\t";
    case "up":
      return "\x1b[A";
    case "down":
      return "\x1b[B";
    case "right":
      return "\x1b[C";
    case "left":
      return "\x1b[D";
    case "pipe":
      return prefix + "|";
    case "slash":
      return prefix + "/";
    case "tilde":
      return prefix + "~";
    case "ctrl-c":
      return "\x03";
    case "ctrl-d":
      return "\x04";
    case "ctrl-l":
      return "\x0c";
    default:
      if (typeof keyId === "string" && keyId.length === 1) {
        if (ctrl) {
          const upper = keyId.toUpperCase().charCodeAt(0);
          if (upper >= 64 && upper <= 95) {
            return prefix + String.fromCharCode(upper - 64);
          }
        }
        return prefix + keyId;
      }
      return "";
  }
}
