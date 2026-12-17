// Simplex Universal Lab — Prototype B: Retained-Mode Canvas/GPU Scene-Graph Engine
import {
  ROLE_USER,
  ROLE_ASSISTANT,
  ROLE_TOOL,
  KIND_TEXT,
  KIND_CODE,
  KIND_TOOL,
  FLAG_COLLAPSED,
  FLAG_STREAMING
} from './dataset.js';

const ITEM_GAP = 10;
const MONO_FONT = '12px ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';
const BODY_FONT = '13px ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif';
const TITLE_FONT = '600 12.5px ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif';
const BADGE_FONT = '700 10px ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';
const PILL_FONT = '11px ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';

const CODE_KW = new Set([
  'export', 'fn', 'const', 'var', 'let', 'while', 'if', 'else', 'return', 'for',
  'function', 'in', 'out', 'vec2', 'vec4', 'float', 'precision', 'highp', 'u32',
  'i32', 'u8', 'void', 'SELECT', 'FROM', 'WHERE', 'AND', 'ORDER', 'BY', 'DESC', 'LIMIT', 'AS'
]);

const TOKEN_RE = /("(?:\\.|[^"])*"|'(?:\\.|[^'])*'|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z0-9_]*\b)/g;

function drawRoundedRect(ctx, x, y, w, h, r) {
  const rad = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.lineTo(x + w - rad, y);
  ctx.quadraticCurveTo(x + w, y, x + w, y + rad);
  ctx.lineTo(x + w, y + h - rad);
  ctx.quadraticCurveTo(x + w, y + h, x + w - rad, y + h);
  ctx.lineTo(x + rad, y + h);
  ctx.quadraticCurveTo(x, y + h, x, y + h - rad);
  ctx.lineTo(x, y + rad);
  ctx.quadraticCurveTo(x, y, x + rad, y);
  ctx.closePath();
}

export class WebGL2Surface {
  constructor(canvas) {
    this.canvas = canvas;
    this.gl = canvas.getContext('webgl2', { alpha: false, antialias: false, depth: false, stencil: false, powerPreference: 'high-performance' });
    this.active = false;
    this.program = null;
    this.uRes = null;
    this.uTime = null;
    this.uPulse = null;
    this.vao = null;
    if (this.gl) this.init();
  }
  init() {
    const gl = this.gl;
    const vsSrc = '#version 300 es\nin vec2 aPos;\nvoid main() { gl_Position = vec4(aPos, 0.0, 1.0); }';
    const fsSrc = [
      '#version 300 es',
      'precision mediump float;',
      'uniform vec2 uRes;',
      'uniform float uTime;',
      'uniform float uPulse;',
      'out vec4 outColor;',
      'void main() {',
      '  vec2 uv = gl_FragCoord.xy / max(uRes, vec2(1.0));',
      '  vec3 base = mix(vec3(0.035, 0.047, 0.072), vec3(0.052, 0.068, 0.105), uv.y);',
      '  vec2 grid = abs(fract(gl_FragCoord.xy / 32.0 - 0.5) - 0.5) / fwidth(gl_FragCoord.xy / 32.0);',
      '  float line = 1.0 - min(min(grid.x, grid.y), 1.0);',
      '  vec3 col = base + vec3(0.015, 0.028, 0.055) * line * 0.42;',
      '  float glow = exp(-length(uv - vec2(0.18, 0.92)) * 3.4) * (0.04 + 0.03 * uPulse * (0.5 + 0.5 * sin(uTime * 2.5)));',
      '  col += vec3(0.22, 0.52, 0.96) * glow;',
      '  outColor = vec4(col, 1.0);',
      '}'
    ].join('\n');
    const compile = (type, src) => {
      const sh = gl.createShader(type);
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) { gl.deleteShader(sh); return null; }
      return sh;
    };
    const vs = compile(gl.VERTEX_SHADER, vsSrc);
    const fs = compile(gl.FRAGMENT_SHADER, fsSrc);
    if (!vs || !fs) return;
    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) return;
    this.program = prog;
    this.uRes = gl.getUniformLocation(prog, 'uRes');
    this.uTime = gl.getUniformLocation(prog, 'uTime');
    this.uPulse = gl.getUniformLocation(prog, 'uPulse');
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(prog, 'aPos');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    gl.bindVertexArray(null);
    this.vao = vao;
    this.active = true;
  }
  resize(w, h, dpr) {
    this.canvas.width = Math.max(1, Math.floor(w * dpr));
    this.canvas.height = Math.max(1, Math.floor(h * dpr));
    if (this.gl && this.active) this.gl.viewport(0, 0, this.canvas.width, this.canvas.height);
  }
  render(timeSec, pulse) {
    if (!this.gl || !this.active) return;
    const gl = this.gl;
    gl.useProgram(this.program);
    gl.bindVertexArray(this.vao);
    gl.uniform2f(this.uRes, this.canvas.width, this.canvas.height);
    gl.uniform1f(this.uTime, timeSec);
    gl.uniform1f(this.uPulse, pulse ? 1.0 : 0.0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}

export class SceneNode {
  constructor(id, kind, zIndex = 0) {
    this.id = id; this.kind = kind; this.zIndex = zIndex;
    this.x = 0; this.y = 0; this.w = 0; this.h = 0;
    this.visible = true; this.cursor = 'default'; this.meta = null;
  }
  contains(px, py) {
    return this.visible && px >= this.x && px <= this.x + this.w && py >= this.y && py <= this.y + this.h;
  }
}

function isBoundaryChar(code) {
  return code === 32 || code === 95 || code === 45 || code === 47 || code === 46 || code === 58 || code === 40 || code === 10;
}

function scoreString(qLower, text) {
  const qLen = qLower.length;
  const len = text.length;
  if (qLen === 0 || len < qLen) return -1;
  let qi = 0, score = 0, streak = 0, prevBoundary = true, firstMatch = -1;
  for (let i = 0; i < len; i++) {
    if (len - i < qLen - qi) return -1;
    let c = text.charCodeAt(i);
    if (c >= 65 && c <= 90) c += 32;
    if (c === qLower.charCodeAt(qi)) {
      if (firstMatch < 0) firstMatch = i;
      streak++; score += 10 + streak * 6;
      if (prevBoundary) score += 14;
      qi++;
      if (qi === qLen) {
        const penalty = firstMatch > 60 ? 60 : firstMatch;
        return score + 40 - penalty;
      }
    } else { streak = 0; }
    prevBoundary = isBoundaryChar(c);
  }
  return -1;
}

function wrapLines(text, maxChars) {
  const cpl = Math.max(18, maxChars);
  const out = [];
  const rawLines = text.split('\n');
  for (let r = 0; r < rawLines.length; r++) {
    const line = rawLines[r];
    if (line.length <= cpl) { out.push(line); continue; }
    for (let pos = 0; pos < line.length; pos += cpl) out.push(line.slice(pos, pos + cpl));
  }
  return out;
}

function tokenizeCodeLine(line) {
  const trimmed = line.trimStart();
  if (trimmed.startsWith('//') || trimmed.startsWith('--')) return [{ text: line, color: '#7d8590' }];
  const spans = [];
  TOKEN_RE.lastIndex = 0;
  let last = 0, m;
  while ((m = TOKEN_RE.exec(line)) !== null) {
    if (m.index > last) spans.push({ text: line.slice(last, m.index), color: '#dbeafe' });
    const tok = m[0];
    let color = '#dbeafe';
    if (tok[0] === '"' || tok[0] === "'") color = '#a5d6ff';
    else if (tok[0] >= '0' && tok[0] <= '9') color = '#79c0ff';
    else if (CODE_KW.has(tok)) color = '#ff7b72';
    spans.push({ text: tok, color });
    last = TOKEN_RE.lastIndex;
  }
  if (last < line.length) spans.push({ text: line.slice(last), color: '#dbeafe' });
  return spans;
}

export class RetainedSceneEngine {
  constructor(canvas, glSurface) {
    this.canvas = canvas;
    this.ctx = canvas.getContext('2d', { alpha: true });
    this.glSurface = glSurface;
    this.width = window.innerWidth;
    this.height = window.innerHeight;
    this.dpr = Math.min(window.devicePixelRatio || 1, 2);
    this.items = [];
    this.heights = new Int32Array(16384);
    this.yOffsets = new Int32Array(16384);
    this.wrapCache = new Map();
    this.totalHeight = 0;
    this.scrollY = 0;
    this.scrollVel = 0;
    this.visibleStart = 0;
    this.visibleEnd = 0;
    this.termLines = [];
    this.termMaxLines = 2000;
    this.termVisible = window.innerWidth > 768;
    this.paletteOpen = false;
    this.paletteQuery = '';
    this.paletteResults = [];
    this.paletteTotalMatches = 0;
    this.paletteSearchMs = 0;
    this.paletteSelected = 0;
    this.focusedInput = null;
    this.composerText = '';
    this.termInputText = '';
    this.selection = null;
    this.selecting = false;
    this.hitNodes = [];
    this.hoverNodeId = null;
    this.rectTopbar = { x: 0, y: 0, w: 0, h: 48 };
    this.rectChat = { x: 0, y: 48, w: 0, h: 0 };
    this.rectScrollbar = { x: 0, y: 48, w: 12, h: 0 };
    this.rectComposer = { x: 0, y: 0, w: 0, h: 48 };
    this.rectTerm = { x: 0, y: 48, w: 0, h: 0 };
    this.rectTermInput = { x: 0, y: 0, w: 0, h: 36 };
    this.rectPalette = { x: 0, y: 0, w: 0, h: 0 };
    this.streaming = true;
    this.allToolsExpanded = false;
    this.fps = 60;
    this.idbLabel = 'IDB ...';
    this.toastText = '';
    this.toastUntil = 0;
    this.highlightIdx = -1;
    this.highlightUntil = 0;
    this.dirty = true;
    this.lastRenderNodes = 0;
  }
  resize(w, h) {
    this.width = Math.max(320, Math.floor(w));
    this.height = Math.max(320, Math.floor(h));
    this.dpr = Math.min(window.devicePixelRatio || 1, 2);
    this.canvas.width = Math.floor(this.width * this.dpr);
    this.canvas.height = Math.floor(this.height * this.dpr);
    if (this.glSurface) this.glSurface.resize(this.width, this.height, this.dpr);
    this.computeRegionLayout();
    this.wrapCache.clear();
    this.recomputeAllOffsets();
    this.scrollY = Math.max(0, Math.min(this.scrollY, this.getMaxScrollY()));
    this.dirty = true;
  }
  computeRegionLayout() {
    const isMobile = this.width <= 768;
    const topH = isMobile ? 76 : 48;
    const composerH = 48;
    const sbW = isMobile ? 8 : 12;
    this.rectTopbar = { x: 0, y: 0, w: this.width, h: topH };
    if (this.termVisible && !isMobile) {
      const termW = Math.min(390, Math.floor(this.width * 0.32));
      const chatW = this.width - termW;
      this.rectChat = { x: 0, y: topH, w: chatW - sbW, h: this.height - topH - composerH };
      this.rectScrollbar = { x: chatW - sbW, y: topH, w: sbW, h: this.height - topH - composerH };
      this.rectComposer = { x: 0, y: this.height - composerH, w: chatW, h: composerH };
      this.rectTerm = { x: chatW, y: topH, w: termW, h: this.height - topH - 36 };
      this.rectTermInput = { x: chatW, y: this.height - 36, w: termW, h: 36 };
    } else if (this.termVisible && isMobile) {
      const termH = 200;
      const chatH = Math.max(180, this.height - topH - composerH - termH);
      this.rectChat = { x: 0, y: topH, w: this.width - sbW, h: chatH };
      this.rectScrollbar = { x: this.width - sbW, y: topH, w: sbW, h: chatH };
      this.rectComposer = { x: 0, y: topH + chatH, w: this.width, h: composerH };
      this.rectTerm = { x: 0, y: topH + chatH + composerH, w: this.width, h: termH - 36 };
      this.rectTermInput = { x: 0, y: this.height - 36, w: this.width, h: 36 };
    } else {
      this.rectChat = { x: 0, y: topH, w: this.width - sbW, h: this.height - topH - composerH };
      this.rectScrollbar = { x: this.width - sbW, y: topH, w: sbW, h: this.height - topH - composerH };
      this.rectComposer = { x: 0, y: this.height - composerH, w: this.width, h: composerH };
      this.rectTerm = { x: 0, y: 0, w: 0, h: 0 };
      this.rectTermInput = { x: 0, y: 0, w: 0, h: 0 };
    }
    const pw = Math.min(680, this.width - 24);
    const ph = Math.min(Math.floor(this.height * 0.72), 520);
    this.rectPalette = { x: Math.floor((this.width - pw) / 2), y: isMobile ? 16 : 58, w: pw, h: ph };
  }
  estimateItemHeight(item) {
    const contentW = Math.max(220, this.rectChat.w - 48);
    if (item.kind === KIND_TOOL) {
      if ((item.flags & FLAG_COLLAPSED) !== 0) return 52;
      const cpl = Math.max(18, Math.floor(contentW / 7.2));
      return 66 + Math.min(18, this.countWrappedLines(item.body, cpl)) * 18;
    }
    if (item.kind === KIND_CODE) {
      const cpl = Math.max(18, Math.floor(contentW / 7.2));
      return 74 + Math.min(22, this.countWrappedLines(item.body, cpl)) * 19;
    }
    const cpl = Math.max(18, Math.floor(contentW / 7.8));
    return 56 + Math.min(24, this.countWrappedLines(item.body, cpl)) * 21;
  }
  countWrappedLines(text, cpl) {
    if (!text) return 1;
    let lines = 1, col = 0;
    for (let i = 0; i < text.length; i++) {
      if (text.charCodeAt(i) === 10) { lines++; col = 0; }
      else { col++; if (col >= cpl) { lines++; col = 0; } }
    }
    return lines;
  }
  ensureCapacity(n) {
    if (n < this.heights.length) return;
    const nextCap = this.heights.length * 2;
    const nh = new Int32Array(nextCap), ny = new Int32Array(nextCap);
    nh.set(this.heights); ny.set(this.yOffsets);
    this.heights = nh; this.yOffsets = ny;
  }
  pushItem(item) {
    const idx = this.items.length;
    this.ensureCapacity(idx + 1);
    const rec = { id: idx + 1, role: item.role, kind: item.kind, flags: item.flags, status: item.status, timestamp: item.timestamp, durationMs: item.durationMs, title: item.title, body: item.body, meta: item.meta };
    this.items.push(rec);
    const prevY = idx === 0 ? 12 : this.yOffsets[idx - 1] + this.heights[idx - 1] + ITEM_GAP;
    const h = this.estimateItemHeight(rec);
    this.yOffsets[idx] = prevY;
    this.heights[idx] = h;
    this.totalHeight = prevY + h + ITEM_GAP + 24;
    return idx;
  }
  appendStreamDelta(delta) {
    if (this.items.length === 0) return;
    const idx = this.items.length - 1;
    const rec = this.items[idx];
    rec.body += delta;
    rec.flags |= FLAG_STREAMING;
    this.wrapCache.delete(idx);
    const nh = this.estimateItemHeight(rec);
    if (nh !== this.heights[idx]) {
      this.heights[idx] = nh;
      this.totalHeight = this.yOffsets[idx] + nh + ITEM_GAP + 24;
    }
    if (this.visibleEnd >= idx - 1) this.dirty = true;
  }
  finishStreamTail() {
    if (this.items.length === 0) return;
    this.items[this.items.length - 1].flags &= ~FLAG_STREAMING;
  }
  recomputeOffsetsFrom(startIdx) {
    const n = this.items.length;
    let y = startIdx === 0 ? 12 : this.yOffsets[startIdx - 1] + this.heights[startIdx - 1] + ITEM_GAP;
    for (let i = startIdx; i < n; i++) { this.yOffsets[i] = y; y += this.heights[i] + ITEM_GAP; }
    this.totalHeight = y + 24;
  }
  recomputeAllOffsets() {
    const n = this.items.length;
    let y = 12;
    for (let i = 0; i < n; i++) {
      const h = this.estimateItemHeight(this.items[i]);
      this.heights[i] = h; this.yOffsets[i] = y; y += h + ITEM_GAP;
    }
    this.totalHeight = y + 24;
  }
  toggleCollapse(idx) {
    if (idx < 0 || idx >= this.items.length) return 0;
    const rec = this.items[idx];
    rec.flags ^= FLAG_COLLAPSED;
    this.wrapCache.delete(idx);
    this.heights[idx] = this.estimateItemHeight(rec);
    this.recomputeOffsetsFrom(idx);
    this.dirty = true;
    return (rec.flags & FLAG_COLLAPSED) !== 0 ? 1 : 0;
  }
  setCollapsed(idx, collapsed) {
    if (idx < 0 || idx >= this.items.length) return;
    const rec = this.items[idx];
    const cur = (rec.flags & FLAG_COLLAPSED) !== 0;
    if (cur === !!collapsed) return;
    if (collapsed) rec.flags |= FLAG_COLLAPSED; else rec.flags &= ~FLAG_COLLAPSED;
    this.wrapCache.delete(idx);
    this.heights[idx] = this.estimateItemHeight(rec);
    this.recomputeOffsetsFrom(idx);
    this.dirty = true;
  }
  setAllToolsCollapsed(collapsed) {
    for (let i = 0; i < this.items.length; i++) {
      const rec = this.items[i];
      if (rec.kind === KIND_TOOL) {
        if (collapsed) rec.flags |= FLAG_COLLAPSED; else rec.flags &= ~FLAG_COLLAPSED;
        this.wrapCache.delete(i);
        this.heights[i] = this.estimateItemHeight(rec);
      }
    }
    this.recomputeOffsetsFrom(0);
    this.dirty = true;
  }
  getMaxScrollY() { return Math.max(0, this.totalHeight - this.rectChat.h); }
  scrollToY(y) {
    this.scrollVel = 0;
    this.scrollY = Math.max(0, Math.min(y, this.getMaxScrollY()));
    this.dirty = true;
  }
  addScrollImpulse(dy) {
    this.scrollVel += dy * 0.45;
    this.scrollY = Math.max(0, Math.min(this.scrollY + dy * 0.55, this.getMaxScrollY()));
    this.dirty = true;
  }
  stepPhysics() {
    if (Math.abs(this.scrollVel) > 0.25) {
      const prev = this.scrollY;
      this.scrollY = Math.max(0, Math.min(this.scrollY + this.scrollVel, this.getMaxScrollY()));
      this.scrollVel *= 0.86;
      if (this.scrollY === 0 || this.scrollY === this.getMaxScrollY()) this.scrollVel = 0;
      if (Math.abs(this.scrollY - prev) > 0.05) this.dirty = true;
    } else { this.scrollVel = 0; }
  }
  computeVisibleSlice(overscan = 3) {
    const n = this.items.length;
    if (n === 0) { this.visibleStart = 0; this.visibleEnd = 0; return; }
    const top = this.scrollY, bottom = top + this.rectChat.h;
    let lo = 0, hi = n;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (this.yOffsets[mid] + this.heights[mid] < top) lo = mid + 1; else hi = mid;
    }
    const start = Math.max(0, lo - overscan);
    let end = lo;
    while (end < n && this.yOffsets[end] <= bottom) end++;
    this.visibleStart = start;
    this.visibleEnd = Math.min(n, end + overscan);
  }
  fuzzySearch(rawQuery, limit = 40) {
    const q = rawQuery.trim().toLowerCase().replace(/\s+/g, ' ');
    const n = this.items.length;
    const t0 = performance.now();
    if (!q) {
      const res = [];
      for (let k = 0; k < limit && k < n; k++) res.push({ type: 'item', idx: n - 1 - k, score: 1000 - k });
      this.paletteResults = res; this.paletteTotalMatches = n; this.paletteSearchMs = performance.now() - t0; this.paletteSelected = 0; this.dirty = true;
      return { matches: n, returned: res.length, elapsedMs: this.paletteSearchMs };
    }
    const top = [];
    let minScore = -2147483648, totalMatches = 0;
    for (let i = 0; i < n; i++) {
      const it = this.items[i];
      const sTitle = scoreString(q, it.title);
      const sMeta = scoreString(q, it.meta);
      const sBody = scoreString(q, it.body);
      let best = -1;
      if (sTitle >= 0) best = sTitle + 45;
      if (sMeta >= 0 && sMeta + 25 > best) best = sMeta + 25;
      if (sBody >= 0 && sBody > best) best = sBody;
      if (best >= 0) {
        totalMatches++;
        if (top.length < limit || best > minScore) {
          let pos = top.length < limit ? top.length : limit - 1;
          if (top.length < limit) top.push(null);
          while (pos > 0 && top[pos - 1].score < best) { top[pos] = top[pos - 1]; pos--; }
          top[pos] = { type: 'item', idx: i, score: best };
          minScore = top[top.length - 1].score;
        }
      }
    }
    this.paletteResults = top; this.paletteTotalMatches = totalMatches; this.paletteSearchMs = performance.now() - t0; this.paletteSelected = 0; this.dirty = true;
    return { matches: totalMatches, returned: top.length, elapsedMs: this.paletteSearchMs };
  }
  pushTerminalLine(level, text) {
    const ts = new Date().toISOString().slice(11, 19);
    this.termLines.push({ ts, level, text });
    if (this.termLines.length > this.termMaxLines) this.termLines.splice(0, this.termLines.length - this.termMaxLines);
    this.dirty = true;
  }
  getWrappedItem(idx, contentW) {
    const rec = this.items[idx];
    const isMono = rec.kind === KIND_CODE || rec.kind === KIND_TOOL;
    const cpl = Math.max(18, Math.floor(contentW / (isMono ? 7.2 : 7.8)));
    const cached = this.wrapCache.get(idx);
    if (cached && cached.cpl === cpl && cached.bodyLen === rec.body.length) return cached;
    const maxLines = rec.kind === KIND_TOOL ? 18 : rec.kind === KIND_CODE ? 22 : 24;
    const lines = wrapLines(rec.body, cpl).slice(0, maxLines);
    const tokens = rec.kind === KIND_CODE ? lines.map(tokenizeCodeLine) : null;
    const entry = { cpl, bodyLen: rec.body.length, lines, tokens };
    if (this.wrapCache.size > 400) this.wrapCache.clear();
    this.wrapCache.set(idx, entry);
    return entry;
  }
  addHitNode(id, kind, x, y, w, h, zIndex, cursor = 'pointer', meta = null) {
    const node = new SceneNode(id, kind, zIndex);
    node.x = x; node.y = y; node.w = w; node.h = h; node.cursor = cursor; node.meta = meta;
    this.hitNodes.push(node);
    return node;
  }
  hitTest(px, py) {
    let best = null;
    for (let i = this.hitNodes.length - 1; i >= 0; i--) {
      const n = this.hitNodes[i];
      if (n.contains(px, py) && (!best || n.zIndex > best.zIndex)) best = n;
    }
    return best;
  }
  pickTextPosition(px, py) {
    const chat = this.rectChat;
    if (px < chat.x || px > chat.x + chat.w || py < chat.y || py > chat.y + chat.h) return null;
    const docY = py - chat.y + this.scrollY;
    for (let i = this.visibleStart; i < this.visibleEnd; i++) {
      const top = this.yOffsets[i], h = this.heights[i];
      if (docY >= top && docY <= top + h) {
        const rec = this.items[i];
        if (rec.kind === KIND_TOOL && (rec.flags & FLAG_COLLAPSED) !== 0) return null;
        const padX = this.width <= 768 ? 16 : 24;
        const wrapped = this.getWrappedItem(i, Math.max(220, chat.w - padX * 2));
        const bodyTop = top + (rec.kind === KIND_TOOL ? 48 : 38);
        const lineH = rec.kind === KIND_TOOL ? 17 : rec.kind === KIND_CODE ? 18 : 20;
        const charW = (rec.kind === KIND_CODE || rec.kind === KIND_TOOL) ? 7.2 : 7.4;
        const lineIdx = Math.max(0, Math.min(wrapped.lines.length - 1, Math.floor((docY - bodyTop) / lineH)));
        const lineStr = wrapped.lines[lineIdx] || '';
        const textX = chat.x + padX + (rec.kind === KIND_TEXT ? 0 : 8);
        const charIdx = Math.max(0, Math.min(lineStr.length, Math.round((px - textX) / charW)));
        return { itemIdx: i, lineIdx, charIdx, wrapped };
      }
    }
    return null;
  }
  updateSelectionText() {
    const sel = this.selection;
    if (!sel) return '';
    const rec = this.items[sel.itemIdx];
    if (!rec) return '';
    const padX = this.width <= 768 ? 16 : 24;
    const wrapped = this.getWrappedItem(sel.itemIdx, Math.max(220, this.rectChat.w - padX * 2));
    let l0 = sel.anchorLine, c0 = sel.anchorChar, l1 = sel.focusLine, c1 = sel.focusChar;
    if (l0 > l1 || (l0 === l1 && c0 > c1)) { [l0, l1] = [l1, l0]; [c0, c1] = [c1, c0]; }
    const parts = [];
    for (let l = l0; l <= l1 && l < wrapped.lines.length; l++) {
      const s = wrapped.lines[l];
      parts.push(s.slice(l === l0 ? c0 : 0, l === l1 ? c1 : s.length));
    }
    sel.text = parts.join('\n');
    return sel.text;
  }
  render(nowMs) {
    this.stepPhysics();
    this.computeVisibleSlice(3);
    if (this.glSurface && this.glSurface.active) this.glSurface.render(nowMs * 0.001, this.streaming);
    const ctx = this.ctx;
    ctx.save();
    ctx.scale(this.dpr, this.dpr);
    ctx.clearRect(0, 0, this.width, this.height);
    if (!this.glSurface || !this.glSurface.active) { ctx.fillStyle = '#090c12'; ctx.fillRect(0, 0, this.width, this.height); }
    this.hitNodes.length = 0;
    this.renderChatViewport(ctx, nowMs);
    this.renderScrollbar(ctx);
    this.renderComposer(ctx, nowMs);
    if (this.termVisible) this.renderTerminalPane(ctx, nowMs);
    this.renderTopBar(ctx);
    if (this.paletteOpen) this.renderPaletteOverlay(ctx, nowMs);
    if (this.toastText && nowMs < this.toastUntil) {
      ctx.font = '12px ui-sans-serif, system-ui, sans-serif';
      const tw = ctx.measureText(this.toastText).width + 24;
      const tx = this.width - tw - 16, ty = this.height - 46;
      drawRoundedRect(ctx, tx, ty, tw, 30, 6);
      ctx.fillStyle = '#172033'; ctx.fill(); ctx.strokeStyle = '#bc8cff'; ctx.lineWidth = 1; ctx.stroke();
      ctx.fillStyle = '#e6edf7'; ctx.textBaseline = 'middle'; ctx.fillText(this.toastText, tx + 12, ty + 15);
    }
    ctx.restore();
    this.lastRenderNodes = this.hitNodes.length;
    this.dirty = false;
  }
  renderTopBar(ctx) {
    const r = this.rectTopbar;
    ctx.fillStyle = 'rgba(17, 22, 34, 0.94)'; ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = '#252e42'; ctx.fillRect(r.x, r.h - 1, r.w, 1);
    const isMobile = this.width <= 768;
    ctx.beginPath(); ctx.arc(16, 22, 5, 0, Math.PI * 2); ctx.fillStyle = '#bc8cff'; ctx.fill();
    ctx.font = '600 14px ui-sans-serif, system-ui, sans-serif'; ctx.fillStyle = '#e6edf7'; ctx.textBaseline = 'middle';
    ctx.fillText('Simplex', 28, 22);
    ctx.font = BADGE_FONT;
    const tagText = 'Proto B · GPU Canvas';
    const tagW = ctx.measureText(tagText).width + 14;
    drawRoundedRect(ctx, 88, 13, tagW, 18, 9); ctx.fillStyle = 'rgba(188, 140, 255, 0.18)'; ctx.fill();
    ctx.fillStyle = '#d8b4fe'; ctx.fillText(tagText, 95, 22);
    const pills = [this.items.length.toLocaleString() + ' items', (this.glSurface && this.glSurface.active) ? 'WebGL2+2D' : 'Canvas2D', this.fps + ' fps', this.idbLabel];
    ctx.font = PILL_FONT;
    let px = isMobile ? 10 : 250;
    const py = isMobile ? 54 : 22;
    for (let i = 0; i < pills.length; i++) {
      const pw = ctx.measureText(pills[i]).width + 14;
      if (!isMobile && px + pw > this.width - 390) break;
      drawRoundedRect(ctx, px, py - 10, pw, 20, 10);
      ctx.fillStyle = '#0b0e14'; ctx.fill(); ctx.strokeStyle = '#252e42'; ctx.lineWidth = 1; ctx.stroke();
      ctx.fillStyle = '#9aa7bd'; ctx.fillText(pills[i], px + 7, py);
      px += pw + 6;
    }
    const buttons = [
      { id: 'btn-save', label: 'Save', active: false, primary: false },
      { id: 'btn-term', label: 'Term', active: this.termVisible, primary: false },
      { id: 'btn-tools', label: this.allToolsExpanded ? 'Collapse' : 'Tools+', active: false, primary: false },
      { id: 'btn-stream', label: this.streaming ? 'Stream:ON' : 'Stream:OFF', active: this.streaming, primary: false },
      { id: 'btn-palette', label: isMobile ? 'Search' : 'Search ⌘K', active: false, primary: true }
    ];
    ctx.font = '500 11.5px ui-sans-serif, system-ui, sans-serif';
    let bx = this.width - 10;
    const by = 10, bh = 26;
    for (let i = 0; i < buttons.length; i++) {
      const b = buttons[i];
      const bw = Math.ceil(ctx.measureText(b.label).width) + (isMobile ? 12 : 18);
      bx -= bw;
      if (bx < 160 && isMobile && i > 2) break;
      const hovered = this.hoverNodeId === b.id;
      drawRoundedRect(ctx, bx, by, bw, bh, 6);
      ctx.fillStyle = b.primary ? (hovered ? '#2563eb' : '#1d4ed8') : (hovered ? '#1e273a' : '#151b29');
      ctx.fill();
      ctx.strokeStyle = b.primary ? '#3b82f6' : (b.active ? '#bc8cff' : '#252e42');
      ctx.lineWidth = 1; ctx.stroke();
      ctx.fillStyle = b.primary ? '#ffffff' : (b.active ? '#d8b4fe' : '#e6edf7');
      ctx.fillText(b.label, bx + (isMobile ? 6 : 9), by + bh / 2);
      this.addHitNode(b.id, 'button', bx, by, bw, bh, 30, 'pointer', { action: b.id });
      bx -= 5;
    }
  }
  renderChatViewport(ctx, nowMs) {
    const r = this.rectChat;
    ctx.save(); ctx.beginPath(); ctx.rect(r.x, r.y, r.w, r.h); ctx.clip();
    const padX = this.width <= 768 ? 6 : 12;
    const cardW = r.w - padX * 2;
    const contentW = Math.max(200, cardW - 24);
    for (let i = this.visibleStart; i < this.visibleEnd; i++) {
      const rec = this.items[i];
      const y = r.y + this.yOffsets[i] - this.scrollY;
      const h = this.heights[i];
      if (y + h < r.y || y > r.y + r.h) continue;
      const x = r.x + padX;
      const collapsed = rec.kind === KIND_TOOL && (rec.flags & FLAG_COLLAPSED) !== 0;
      const isStreaming = (rec.flags & FLAG_STREAMING) !== 0;
      const isHi = i === this.highlightIdx && nowMs < this.highlightUntil;
      drawRoundedRect(ctx, x, y, cardW, h, 8);
      ctx.fillStyle = rec.role === ROLE_USER ? 'rgba(19, 28, 46, 0.92)' : rec.role === ROLE_TOOL ? 'rgba(17, 26, 30, 0.92)' : 'rgba(21, 27, 41, 0.92)';
      ctx.fill();
      ctx.strokeStyle = isHi ? '#58a6ff' : '#252e42'; ctx.lineWidth = isHi ? 2 : 1; ctx.stroke();
      ctx.fillStyle = rec.role === ROLE_USER ? '#58a6ff' : rec.role === ROLE_TOOL ? (rec.status === 2 ? '#e3b341' : '#3fb950') : '#bc8cff';
      ctx.fillRect(x + 1, y + 4, 3, h - 8);
      const badgeLabel = rec.role === ROLE_USER ? 'USER' : rec.role === ROLE_TOOL ? (rec.status === 2 ? 'WARN' : 'TOOL') : rec.kind === KIND_CODE ? 'CODE' : 'SIMPLEX';
      ctx.font = BADGE_FONT;
      const bw = ctx.measureText(badgeLabel).width + 10;
      drawRoundedRect(ctx, x + 12, y + 10, bw, 17, 4);
      ctx.fillStyle = rec.role === ROLE_USER ? 'rgba(88,166,255,0.2)' : rec.role === ROLE_TOOL ? (rec.status === 2 ? 'rgba(227,179,65,0.2)' : 'rgba(63,185,80,0.2)') : 'rgba(188,140,255,0.2)';
      ctx.fill();
      ctx.fillStyle = rec.role === ROLE_USER ? '#93c5fd' : rec.role === ROLE_TOOL ? (rec.status === 2 ? '#fde68a' : '#86efac') : '#d8b4fe';
      ctx.textBaseline = 'middle'; ctx.fillText(badgeLabel, x + 17, y + 18.5);
      ctx.font = TITLE_FONT; ctx.fillStyle = '#e6edf7';
      const titleX = x + 18 + bw;
      const maxTitleChars = Math.max(12, Math.floor((cardW - bw - 160) / 7.2));
      const titleTxt = rec.title.length > maxTitleChars ? rec.title.slice(0, maxTitleChars - 1) + '…' : rec.title;
      ctx.fillText(titleTxt, titleX, y + 18.5);
      if (isStreaming) { ctx.font = BADGE_FONT; ctx.fillStyle = '#3fb950'; ctx.fillText('● LIVE', titleX + ctx.measureText(titleTxt).width + 10, y + 18.5); }
      if (rec.kind === KIND_TOOL) {
        const toggleLabel = collapsed ? '[+ expand]' : '[- collapse]';
        ctx.font = PILL_FONT; const tw = ctx.measureText(toggleLabel).width; ctx.fillStyle = '#9aa7bd';
        ctx.fillText(toggleLabel, x + cardW - tw - 12, y + 18.5);
        this.addHitNode('tool-' + i, 'tool-toggle', x, y, cardW, 38, 12, 'pointer', { idx: i });
      } else {
        const copyW = 42, copyX = x + cardW - copyW - 10, copyY = y + 9;
        drawRoundedRect(ctx, copyX, copyY, copyW, 20, 4);
        ctx.fillStyle = this.hoverNodeId === 'copy-' + i ? '#24314a' : '#111622'; ctx.fill();
        ctx.strokeStyle = '#2c3952'; ctx.lineWidth = 1; ctx.stroke();
        ctx.font = PILL_FONT; ctx.fillStyle = '#cbd5e1'; ctx.fillText('Copy', copyX + 8, copyY + 10);
        this.addHitNode('copy-' + i, 'copy', copyX, copyY, copyW, 20, 12, 'pointer', { idx: i });
      }
      if (collapsed) continue;
      const wrapped = this.getWrappedItem(i, contentW);
      const isCode = rec.kind === KIND_CODE, isTool = rec.kind === KIND_TOOL;
      const bodyX = x + 12, bodyY = y + (isTool ? 38 : 34), bodyH = h - (isTool ? 46 : 42);
      if (isCode || isTool) {
        drawRoundedRect(ctx, bodyX, bodyY, cardW - 24, bodyH, 6);
        ctx.fillStyle = '#0d111a'; ctx.fill(); ctx.strokeStyle = '#21293b'; ctx.lineWidth = 1; ctx.stroke();
      }
      const lineH = isTool ? 17 : isCode ? 18 : 20;
      const textX = bodyX + (isCode || isTool ? 8 : 0);
      const textY0 = bodyY + (isCode || isTool ? 6 : 2);
      const charW = (isCode || isTool) ? 7.2 : 7.4;
      if (this.selection && this.selection.itemIdx === i) {
        let l0 = this.selection.anchorLine, c0 = this.selection.anchorChar, l1 = this.selection.focusLine, c1 = this.selection.focusChar;
        if (l0 > l1 || (l0 === l1 && c0 > c1)) { [l0, l1] = [l1, l0]; [c0, c1] = [c1, c0]; }
        ctx.fillStyle = 'rgba(88, 166, 255, 0.32)';
        for (let l = l0; l <= l1 && l < wrapped.lines.length; l++) {
          const s = wrapped.lines[l], a = l === l0 ? c0 : 0, b = l === l1 ? c1 : s.length;
          if (b > a) ctx.fillRect(textX + a * charW, textY0 + l * lineH, (b - a) * charW, lineH - 2);
        }
      }
      ctx.textBaseline = 'top'; ctx.font = (isCode || isTool) ? MONO_FONT : BODY_FONT;
      for (let li = 0; li < wrapped.lines.length; li++) {
        const ly = textY0 + li * lineH;
        if (ly + lineH > y + h - 4) break;
        if (isCode && wrapped.tokens) {
          let tx = textX; const spans = wrapped.tokens[li];
          for (let si = 0; si < spans.length; si++) { ctx.fillStyle = spans[si].color; ctx.fillText(spans[si].text, tx, ly); tx += ctx.measureText(spans[si].text).width; }
        } else { ctx.fillStyle = isTool ? '#b7f5c4' : '#d6e0f0'; ctx.fillText(wrapped.lines[li], textX, ly); }
      }
      this.addHitNode('card-' + i, 'card-text', x + 10, bodyY, cardW - 20, bodyH, 5, 'text', { idx: i });
    }
    ctx.restore();
  }
  renderScrollbar(ctx) {
    const r = this.rectScrollbar;
    ctx.fillStyle = '#0d1119'; ctx.fillRect(r.x, r.y, r.w, r.h);
    const maxScroll = Math.max(1, this.getMaxScrollY());
    const thumbH = Math.max(28, Math.floor((r.h * r.h) / Math.max(this.totalHeight, r.h)));
    const thumbY = r.y + Math.floor((this.scrollY / maxScroll) * (r.h - thumbH));
    drawRoundedRect(ctx, r.x + 2, thumbY, r.w - 4, thumbH, 4);
    ctx.fillStyle = this.hoverNodeId === 'scrollbar' ? '#58a6ff' : '#334155'; ctx.fill();
    this.addHitNode('scrollbar', 'scrollbar', r.x, r.y, r.w, r.h, 20, 'grab', { thumbH });
  }
  renderComposer(ctx, nowMs) {
    const r = this.rectComposer;
    ctx.fillStyle = '#111622'; ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = '#252e42'; ctx.fillRect(r.x, r.y, r.w, 1);
    const btnW = 64, inputX = r.x + 10, inputY = r.y + 8, inputW = r.w - btnW - 28, inputH = 32;
    drawRoundedRect(ctx, inputX, inputY, inputW, inputH, 6);
    ctx.fillStyle = '#0b0e14'; ctx.fill();
    ctx.strokeStyle = this.focusedInput === 'composer' ? '#58a6ff' : '#252e42'; ctx.lineWidth = this.focusedInput === 'composer' ? 1.5 : 1; ctx.stroke();
    ctx.font = BODY_FONT; ctx.textBaseline = 'middle';
    const hasTxt = this.composerText.length > 0;
    ctx.fillStyle = hasTxt ? '#e6edf7' : '#64748b';
    const disp = hasTxt ? this.composerText : 'Send a message to the GPU-Canvas retained graph… (click & type)';
    ctx.save(); ctx.beginPath(); ctx.rect(inputX + 8, inputY, inputW - 16, inputH); ctx.clip();
    ctx.fillText(disp, inputX + 10, inputY + inputH / 2);
    if (this.focusedInput === 'composer' && Math.floor(nowMs / 500) % 2 === 0) {
      const cw = hasTxt ? ctx.measureText(this.composerText).width : 0;
      ctx.fillStyle = '#58a6ff'; ctx.fillRect(inputX + 10 + cw, inputY + 7, 2, 18);
    }
    ctx.restore();
    this.addHitNode('composer-input', 'input', inputX, inputY, inputW, inputH, 25, 'text', { field: 'composer' });
    const bx = inputX + inputW + 8;
    drawRoundedRect(ctx, bx, inputY, btnW, inputH, 6); ctx.fillStyle = '#1d4ed8'; ctx.fill();
    ctx.fillStyle = '#ffffff'; ctx.font = '600 12px ui-sans-serif, system-ui, sans-serif'; ctx.fillText('Send', bx + 17, inputY + inputH / 2);
    this.addHitNode('composer-send', 'button', bx, inputY, btnW, inputH, 25, 'pointer', { action: 'composer-send' });
  }
  renderTerminalPane(ctx, nowMs) {
    const r = this.rectTerm, ri = this.rectTermInput;
    if (r.w < 40 || r.h < 40) return;
    ctx.fillStyle = 'rgba(8, 11, 16, 0.96)'; ctx.fillRect(r.x, r.y, r.w, r.h + ri.h);
    ctx.fillStyle = '#252e42';
    if (this.width > 768) ctx.fillRect(r.x, r.y, 1, r.h + ri.h); else ctx.fillRect(r.x, r.y, r.w, 1);
    const headH = 30;
    ctx.fillStyle = '#111622'; ctx.fillRect(r.x + 1, r.y, r.w - 1, headH);
    ctx.fillStyle = '#252e42'; ctx.fillRect(r.x, r.y + headH, r.w, 1);
    ctx.font = '600 12px ui-monospace, SFMono-Regular, Menlo, monospace'; ctx.fillStyle = '#3fb950'; ctx.textBaseline = 'middle';
    ctx.fillText('TTY0 · Scene-Graph Pane', r.x + 10, r.y + headH / 2);
    ctx.font = PILL_FONT; ctx.fillStyle = '#9aa7bd';
    ctx.fillText(this.termLines.length + ' lines', r.x + r.w - 110, r.y + headH / 2);
    const clrX = r.x + r.w - 48, clrY = r.y + 4;
    drawRoundedRect(ctx, clrX, clrY, 40, 22, 4);
    ctx.fillStyle = this.hoverNodeId === 'term-clear' ? '#1e273a' : '#151b29'; ctx.fill();
    ctx.strokeStyle = '#252e42'; ctx.stroke(); ctx.fillStyle = '#e6edf7'; ctx.fillText('Clr', clrX + 10, clrY + 11);
    this.addHitNode('term-clear', 'button', clrX, clrY, 40, 22, 25, 'pointer', { action: 'term-clear' });
    ctx.save(); ctx.beginPath(); ctx.rect(r.x + 2, r.y + headH + 1, r.w - 4, r.h - headH - 2); ctx.clip();
    const lineH = 16, vis = Math.max(1, Math.floor((r.h - headH - 12) / lineH));
    const start = Math.max(0, this.termLines.length - vis);
    const colors = { ok: '#3fb950', info: '#58a6ff', warn: '#e3b341', err: '#f85149', cmd: '#d2a8ff', dim: '#7d8590' };
    const maxChars = Math.max(16, Math.floor((r.w - 82) / 7.2));
    ctx.font = MONO_FONT; ctx.textBaseline = 'top';
    let ty = r.y + headH + 6;
    for (let i = start; i < this.termLines.length; i++) {
      const ln = this.termLines[i];
      ctx.fillStyle = '#48546a'; ctx.fillText(ln.ts, r.x + 10, ty);
      ctx.fillStyle = colors[ln.level] || '#d6e0f0';
      const txt = ln.text.length > maxChars ? ln.text.slice(0, maxChars - 1) + '…' : ln.text;
      ctx.fillText(txt, r.x + 72, ty);
      ty += lineH;
    }
    ctx.restore();
    ctx.fillStyle = '#0d1118'; ctx.fillRect(ri.x + 1, ri.y, ri.w - 1, ri.h);
    ctx.fillStyle = '#252e42'; ctx.fillRect(ri.x, ri.y, ri.w, 1);
    ctx.font = MONO_FONT; ctx.textBaseline = 'middle'; ctx.fillStyle = '#3fb950'; ctx.fillText('$', ri.x + 10, ri.y + ri.h / 2);
    ctx.fillStyle = this.termInputText ? '#e6edf7' : '#64748b';
    ctx.fillText(this.termInputText || 'help | status | gpu | tail | clear', ri.x + 24, ri.y + ri.h / 2);
    if (this.focusedInput === 'terminal' && Math.floor(nowMs / 500) % 2 === 0) {
      const tw = this.termInputText ? ctx.measureText(this.termInputText).width : 0;
      ctx.fillStyle = '#3fb950'; ctx.fillRect(ri.x + 24 + tw, ri.y + 10, 7, 15);
    }
    this.addHitNode('term-input', 'input', ri.x, ri.y, ri.w, ri.h, 25, 'text', { field: 'terminal' });
  }
  renderPaletteOverlay(ctx, nowMs) {
    ctx.fillStyle = 'rgba(5, 8, 14, 0.72)'; ctx.fillRect(0, 0, this.width, this.height);
    this.addHitNode('palette-backdrop', 'backdrop', 0, 0, this.width, this.height, 40, 'default', { action: 'close-palette' });
    const r = this.rectPalette;
    drawRoundedRect(ctx, r.x, r.y, r.w, r.h, 10);
    ctx.fillStyle = '#111622'; ctx.fill(); ctx.strokeStyle = '#3a4a6b'; ctx.lineWidth = 1.5; ctx.stroke();
    this.addHitNode('palette-modal', 'modal', r.x, r.y, r.w, r.h, 45, 'default', null);
    const headH = 44;
    ctx.fillStyle = '#252e42'; ctx.fillRect(r.x, r.y + headH, r.w, 1);
    ctx.font = '14px ui-sans-serif, system-ui, sans-serif'; ctx.textBaseline = 'middle';
    const hasQ = this.paletteQuery.length > 0;
    ctx.fillStyle = hasQ ? '#e6edf7' : '#64748b';
    ctx.fillText(hasQ ? this.paletteQuery : 'Fuzzy search 10,000 messages on GPU-Canvas… (or >cmd)', r.x + 14, r.y + headH / 2);
    if (Math.floor(nowMs / 500) % 2 === 0) {
      const qw = hasQ ? ctx.measureText(this.paletteQuery).width : 0;
      ctx.fillStyle = '#bc8cff'; ctx.fillRect(r.x + 14 + qw, r.y + 12, 2, 20);
    }
    const metaStr = this.paletteTotalMatches.toLocaleString() + ' hits · ' + this.paletteSearchMs.toFixed(2) + 'ms JS';
    ctx.font = PILL_FONT; const mw = ctx.measureText(metaStr).width; ctx.fillStyle = '#bc8cff';
    ctx.fillText(metaStr, r.x + r.w - mw - 48, r.y + headH / 2);
    const escX = r.x + r.w - 40, escY = r.y + 11;
    drawRoundedRect(ctx, escX, escY, 30, 22, 4);
    ctx.fillStyle = '#151b29'; ctx.fill(); ctx.strokeStyle = '#252e42'; ctx.stroke();
    ctx.fillStyle = '#cbd5e1'; ctx.fillText('Esc', escX + 5, escY + 11);
    this.addHitNode('palette-esc', 'button', escX, escY, 30, 22, 50, 'pointer', { action: 'close-palette' });
    const rowH = 46, listTop = r.y + headH + 6, maxRows = Math.floor((r.h - headH - 34) / rowH);
    for (let i = 0; i < this.paletteResults.length && i < maxRows; i++) {
      const entry = this.paletteResults[i];
      const ry = listTop + i * rowH;
      const active = i === this.paletteSelected || this.hoverNodeId === 'pal-' + i;
      if (active) {
        drawRoundedRect(ctx, r.x + 8, ry, r.w - 16, rowH - 4, 6);
        ctx.fillStyle = 'rgba(188, 140, 255, 0.16)'; ctx.fill();
        ctx.strokeStyle = 'rgba(188, 140, 255, 0.45)'; ctx.lineWidth = 1; ctx.stroke();
      }
      if (entry.type === 'cmd') {
        ctx.font = TITLE_FONT; ctx.fillStyle = '#e6edf7'; ctx.fillText(entry.cmd.label, r.x + 16, ry + 20);
      } else {
        const rec = this.items[entry.idx];
        ctx.font = TITLE_FONT; ctx.fillStyle = '#e6edf7'; ctx.fillText(rec.title, r.x + 16, ry + 14);
        ctx.font = PILL_FONT; const scTxt = 'score ' + entry.score; ctx.fillStyle = '#9aa7bd';
        ctx.fillText(scTxt, r.x + r.w - ctx.measureText(scTxt).width - 18, ry + 14);
        ctx.font = '12px ui-sans-serif, system-ui, sans-serif'; ctx.fillStyle = '#9aa7bd';
        const maxC = Math.max(20, Math.floor((r.w - 36) / 6.8));
        const prev = rec.body.replace(/\n/g, ' ');
        ctx.fillText(prev.length > maxC ? prev.slice(0, maxC - 1) + '…' : prev, r.x + 16, ry + 32);
      }
      this.addHitNode('pal-' + i, 'palette-item', r.x + 8, ry, r.w - 16, rowH - 4, 50, 'pointer', { palIdx: i });
    }
    ctx.fillStyle = '#252e42'; ctx.fillRect(r.x, r.y + r.h - 26, r.w, 1);
    ctx.font = PILL_FONT; ctx.fillStyle = '#7d8590';
    ctx.fillText('↑↓ Navigate   ↵ Jump to item   Esc Close', r.x + 14, r.y + r.h - 13);
  }
}
