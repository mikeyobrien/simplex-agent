import {
  DATASET_COUNT,
  ROLE_USER,
  ROLE_ASSISTANT,
  ROLE_TOOL,
  KIND_TEXT,
  KIND_CODE,
  KIND_TOOL,
  FLAG_COLLAPSED,
  FLAG_STREAMING,
  STREAM_TOKENS,
  TERMINAL_BOOT_LINES,
  generateItem
} from './dataset.js';

const BOOT_T0 = performance.now();

// DOM references
const elWorkspace = document.getElementById('workspace');
const elViewport = document.getElementById('viewport');
const elSpacer = document.getElementById('spacer');
const elPool = document.getElementById('pool');
const elStatItems = document.getElementById('stat-items');
const elStatWasm = document.getElementById('stat-wasm');
const elStatFps = document.getElementById('stat-fps');
const elStatIdb = document.getElementById('stat-idb');
const elBtnPalette = document.getElementById('btn-palette');
const elBtnStream = document.getElementById('btn-stream');
const elBtnTools = document.getElementById('btn-tools');
const elBtnTerm = document.getElementById('btn-term');
const elBtnSave = document.getElementById('btn-save');
const elComposer = document.getElementById('composer');
const elComposerInput = document.getElementById('composer-input');
const elTermCanvasWrap = document.getElementById('term-canvas-wrap');
const elTermCanvas = document.getElementById('term-canvas');
const elTermStats = document.getElementById('term-stats');
const elTermForm = document.getElementById('term-form');
const elTermInput = document.getElementById('term-input');
const elBtnTermClear = document.getElementById('btn-term-clear');
const elPaletteBackdrop = document.getElementById('palette-backdrop');
const elPaletteInput = document.getElementById('palette-input');
const elPaletteMeta = document.getElementById('palette-meta');
const elPaletteResults = document.getElementById('palette-results');
const elBtnPaletteClose = document.getElementById('btn-palette-close');
const elToast = document.getElementById('toast');

const enc = new TextEncoder();
const dec = new TextDecoder();

// --- IndexedDB local-first persistence ---
const IDB_NAME = 'simplex-proto-a-v1';
const IDB_STORE = 'state';

class LocalStore {
  constructor() {
    this.db = null;
    this.status = 'init';
  }
  async open() {
    if (!('indexedDB' in window)) {
      this.status = 'memory-only';
      return;
    }
    try {
      this.db = await new Promise((resolve, reject) => {
        const req = indexedDB.open(IDB_NAME, 1);
        req.onupgradeneeded = () => {
          if (!req.result.objectStoreNames.contains(IDB_STORE)) {
            req.result.createObjectStore(IDB_STORE);
          }
        };
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => reject(req.error);
      });
      this.status = 'synced';
    } catch {
      this.status = 'memory-only';
    }
  }
  async get(key) {
    if (!this.db) return null;
    return new Promise((resolve) => {
      try {
        const tx = this.db.transaction(IDB_STORE, 'readonly');
        const req = tx.objectStore(IDB_STORE).get(key);
        req.onsuccess = () => resolve(req.result ?? null);
        req.onerror = () => resolve(null);
      } catch {
        resolve(null);
      }
    });
  }
  async put(key, val) {
    if (!this.db) return false;
    return new Promise((resolve) => {
      try {
        const tx = this.db.transaction(IDB_STORE, 'readwrite');
        tx.objectStore(IDB_STORE).put(val, key);
        tx.oncomplete = () => resolve(true);
        tx.onerror = () => resolve(false);
      } catch {
        resolve(false);
      }
    });
  }
}

// --- Canvas Terminal Tile ---
class TerminalTile {
  constructor(canvas, wrap) {
    this.canvas = canvas;
    this.wrap = wrap;
    this.ctx = canvas.getContext('2d', { alpha: false });
    this.lines = [];
    this.maxLines = 2000;
    this.dirty = true;
    this.width = 360;
    this.height = 400;
    this.dpr = Math.min(window.devicePixelRatio || 1, 2);
    this.blink = true;
    this.lastBlink = 0;
    this.resize();
  }
  resize() {
    const rect = this.wrap.getBoundingClientRect();
    if (rect.width < 10 || rect.height < 10) return;
    this.width = Math.floor(rect.width);
    this.height = Math.floor(rect.height);
    this.dpr = Math.min(window.devicePixelRatio || 1, 2);
    this.canvas.width = Math.floor(this.width * this.dpr);
    this.canvas.height = Math.floor(this.height * this.dpr);
    this.dirty = true;
  }
  push(level, text) {
    const ts = new Date().toISOString().slice(11, 19);
    this.lines.push({ ts, level, text });
    if (this.lines.length > this.maxLines) {
      this.lines.splice(0, this.lines.length - this.maxLines);
    }
    this.dirty = true;
  }
  clear() {
    this.lines.length = 0;
    this.push('dim', 'terminal cleared');
  }
  render(now) {
    if (now - this.lastBlink > 550) {
      this.blink = !this.blink;
      this.lastBlink = now;
      this.dirty = true;
    }
    if (!this.dirty || !this.ctx) return;
    this.dirty = false;

    const ctx = this.ctx;
    ctx.save();
    ctx.scale(this.dpr, this.dpr);
    ctx.fillStyle = '#080b10';
    ctx.fillRect(0, 0, this.width, this.height);

    const lineH = 17;
    const padX = 10;
    const padY = 10;
    const visibleCount = Math.max(1, Math.floor((this.height - padY * 2 - 16) / lineH));
    const start = Math.max(0, this.lines.length - visibleCount);

    ctx.font = '12px ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';
    ctx.textBaseline = 'top';

    const colors = {
      ok: '#3fb950',
      info: '#58a6ff',
      warn: '#e3b341',
      err: '#f85149',
      cmd: '#d2a8ff',
      dim: '#7d8590'
    };

    let y = padY;
    const maxChars = Math.max(20, Math.floor((this.width - padX * 2 - 64) / 7.2));
    for (let i = start; i < this.lines.length; i++) {
      const ln = this.lines[i];
      ctx.fillStyle = '#48546a';
      ctx.fillText(ln.ts, padX, y);
      ctx.fillStyle = colors[ln.level] || '#d6e0f0';
      const txt = ln.text.length > maxChars ? ln.text.slice(0, maxChars - 1) + '…' : ln.text;
      ctx.fillText(txt, padX + 64, y);
      y += lineH;
    }

    // Active prompt cursor line
    ctx.fillStyle = '#3fb950';
    ctx.fillText('simplex$', padX, y + 2);
    if (this.blink) {
      ctx.fillStyle = '#58a6ff';
      ctx.fillRect(padX + 66, y + 3, 7, 13);
    }
    ctx.restore();
    elTermStats.textContent = `${this.lines.length} lines`;
  }
}

// --- Lightweight syntax highlighter (returns DocumentFragment, zero innerHTML injection) ---
const CODE_KW = new Set([
  'export', 'fn', 'const', 'var', 'let', 'while', 'if', 'else', 'return', 'for',
  'function', 'in', 'out', 'vec2', 'vec4', 'float', 'precision', 'highp', 'u32',
  'i32', 'u8', 'void', 'SELECT', 'FROM', 'WHERE', 'AND', 'ORDER', 'BY', 'DESC', 'LIMIT', 'AS'
]);

function buildHighlightedCode(text) {
  const frag = document.createDocumentFragment();
  const lines = text.split('\n');
  for (let li = 0; li < lines.length; li++) {
    const line = lines[li];
    const trimmed = line.trimStart();
    if (trimmed.startsWith('//') || trimmed.startsWith('--')) {
      const sp = document.createElement('span');
      sp.className = 'tok-cmt';
      sp.textContent = line;
      frag.appendChild(sp);
    } else {
      const re = /("(?:\\.|[^"])*"|'(?:\\.|[^'])*'|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z0-9_]*\b)/g;
      let last = 0;
      let m;
      while ((m = re.exec(line)) !== null) {
        if (m.index > last) frag.appendChild(document.createTextNode(line.slice(last, m.index)));
        const tok = m[0];
        if (tok[0] === '"' || tok[0] === "'") {
          const sp = document.createElement('span');
          sp.className = 'tok-str';
          sp.textContent = tok;
          frag.appendChild(sp);
        } else if (tok[0] >= '0' && tok[0] <= '9') {
          const sp = document.createElement('span');
          sp.className = 'tok-num';
          sp.textContent = tok;
          frag.appendChild(sp);
        } else if (CODE_KW.has(tok)) {
          const sp = document.createElement('span');
          sp.className = 'tok-kw';
          sp.textContent = tok;
          frag.appendChild(sp);
        } else {
          frag.appendChild(document.createTextNode(tok));
        }
        last = re.lastIndex;
      }
      if (last < line.length) frag.appendChild(document.createTextNode(line.slice(last)));
    }
    if (li + 1 < lines.length) frag.appendChild(document.createTextNode('\n'));
  }
  return frag;
}

// --- Application state ---
const store = new LocalStore();
const term = new TerminalTile(elTermCanvas, elTermCanvasWrap);

let wasm = null;
let wasmMemU8 = null;
let wasmView = null;
let scratchPtr = 0;
let itemsPtr = 0;
let arenaPtr = 0;
let itemStride = 48;
let wasmRawBytes = 0;

let streamingEnabled = true;
let allToolsExpanded = false;
let streamTick = 0;
let tokenCursor = 0;
let streamCounter = 0;
let needsRender = true;
let highlightIdx = -1;
let highlightUntil = 0;

let persistedState = {
  collapsedOverrides: {},
  userMessages: [],
  terminalHistory: [],
  scrollTop: 0
};

let paletteOpen = false;
let paletteSelected = 0;
let paletteItems = [];

// Recycled DOM row pool
const rowPool = [];

function showToast(msg) {
  elToast.textContent = msg;
  elToast.classList.remove('hidden');
  clearTimeout(showToast._t);
  showToast._t = setTimeout(() => elToast.classList.add('hidden'), 1800);
}

function readItemHeader(idx) {
  const base = itemsPtr + idx * itemStride;
  return {
    id: wasmView.getUint32(base + 0, true),
    role: wasmView.getUint8(base + 4),
    kind: wasmView.getUint8(base + 5),
    flags: wasmView.getUint8(base + 6),
    status: wasmView.getUint8(base + 7),
    titleOff: wasmView.getUint32(base + 8, true),
    titleLen: wasmView.getUint32(base + 12, true),
    bodyOff: wasmView.getUint32(base + 16, true),
    bodyLen: wasmView.getUint32(base + 20, true),
    metaOff: wasmView.getUint32(base + 24, true),
    metaLen: wasmView.getUint32(base + 28, true),
    heightPx: wasmView.getUint32(base + 32, true),
    yOffset: wasmView.getUint32(base + 36, true),
    timestamp: wasmView.getUint32(base + 40, true),
    durationMs: wasmView.getUint32(base + 44, true)
  };
}

function decodeArena(off, len) {
  if (len === 0) return '';
  return dec.decode(wasmMemU8.subarray(arenaPtr + off, arenaPtr + off + len));
}

function pushToWasm(it) {
  const tb = enc.encode(it.title);
  const bb = enc.encode(it.body);
  const mb = enc.encode(it.meta);
  wasmMemU8.set(tb, scratchPtr);
  wasmMemU8.set(bb, scratchPtr + tb.length);
  wasmMemU8.set(mb, scratchPtr + tb.length + bb.length);
  return wasm.push_item(
    it.role,
    it.kind,
    it.flags,
    it.status,
    it.timestamp,
    it.durationMs,
    tb.length,
    bb.length,
    mb.length
  );
}

function createPoolRow() {
  const article = document.createElement('article');
  article.className = 'msg-row';
  article.setAttribute('role', 'article');
  article.dataset.idx = '-1';
  article.dataset.sig = '';
  elPool.appendChild(article);
  return article;
}

function formatTs(tsSec) {
  const d = new Date(tsSec * 1000);
  return d.toISOString().slice(11, 19);
}

function populateRow(el, idx, hdr, isHighlighted) {
  const sig = `${idx}:${hdr.flags}:${hdr.bodyLen}:${hdr.heightPx}:${isHighlighted ? 1 : 0}`;
  el.style.transform = `translate3d(0, ${hdr.yOffset}px, 0)`;
  el.style.height = `${hdr.heightPx}px`;

  if (el.dataset.sig === sig) return;
  el.dataset.idx = String(idx);
  el.dataset.sig = sig;

  const roleCls = hdr.role === ROLE_USER ? 'role-user' : hdr.role === ROLE_TOOL ? 'role-tool' : 'role-assistant';
  el.className = `msg-row ${roleCls}${hdr.status === 2 ? ' status-warn' : ''}${isHighlighted ? ' flash-highlight' : ''}`;

  const title = decodeArena(hdr.titleOff, hdr.titleLen);
  const body = decodeArena(hdr.bodyOff, hdr.bodyLen);
  const meta = decodeArena(hdr.metaOff, hdr.metaLen);
  const collapsed = (hdr.flags & FLAG_COLLAPSED) !== 0;
  const isStreaming = (hdr.flags & FLAG_STREAMING) !== 0;

  el.replaceChildren();

  if (hdr.kind === KIND_TOOL) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'tool-toggle';
    btn.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
    btn.dataset.toggleIdx = String(idx);

    const left = document.createElement('span');
    left.className = 'msg-head-left';
    const badge = document.createElement('span');
    badge.className = `role-badge ${hdr.status === 2 ? 'warn' : 'tool'}`;
    badge.textContent = hdr.status === 2 ? 'WARN' : 'TOOL';
    const ttl = document.createElement('span');
    ttl.className = 'msg-title';
    ttl.textContent = title;
    left.append(badge, ttl);

    const right = document.createElement('span');
    right.className = 'msg-meta';
    const metaSpan = document.createElement('span');
    metaSpan.textContent = meta;
    const chev = document.createElement('span');
    chev.className = 'tool-chevron';
    chev.textContent = collapsed ? '[+ expand]' : '[- collapse]';
    right.append(metaSpan, chev);

    btn.append(left, right);
    el.appendChild(btn);

    if (!collapsed) {
      const pre = document.createElement('pre');
      pre.className = 'tool-body';
      pre.textContent = body;
      el.appendChild(pre);
    }
    return;
  }

  const head = document.createElement('div');
  head.className = 'msg-head';

  const left = document.createElement('div');
  left.className = 'msg-head-left';
  const badge = document.createElement('span');
  badge.className = `role-badge ${hdr.role === ROLE_USER ? 'user' : 'assistant'}`;
  badge.textContent = hdr.role === ROLE_USER ? 'USER' : hdr.kind === KIND_CODE ? 'CODE' : 'SIMPLEX';
  const ttl = document.createElement('span');
  ttl.className = 'msg-title';
  ttl.textContent = title;
  left.append(badge, ttl);

  if (isStreaming) {
    const st = document.createElement('span');
    st.className = 'stream-tag';
    st.textContent = '● LIVE';
    left.appendChild(st);
  }

  const right = document.createElement('div');
  right.className = 'msg-meta';
  const mTxt = document.createElement('span');
  mTxt.textContent = `${meta} · ${formatTs(hdr.timestamp)}`;
  const copyBtn = document.createElement('button');
  copyBtn.type = 'button';
  copyBtn.className = 'btn btn-xs';
  copyBtn.textContent = 'Copy';
  copyBtn.setAttribute('aria-label', `Copy message ${title}`);
  copyBtn.dataset.copyIdx = String(idx);
  right.append(mTxt, copyBtn);

  head.append(left, right);
  el.appendChild(head);

  if (hdr.kind === KIND_CODE) {
    const pre = document.createElement('pre');
    pre.className = 'msg-code';
    const code = document.createElement('code');
    code.appendChild(buildHighlightedCode(body));
    pre.appendChild(code);
    el.appendChild(pre);
  } else {
    const p = document.createElement('p');
    p.className = 'msg-body';
    p.textContent = body;
    el.appendChild(p);
  }
}

function renderViewport(now = performance.now()) {
  if (!wasm) return;
  const scrollTop = Math.max(0, Math.floor(elViewport.scrollTop));
  const vh = Math.max(200, Math.floor(elViewport.clientHeight));

  const visibleCount = wasm.compute_viewport_slice(scrollTop, vh, 4);
  const start = wasm.get_slice_start();
  const end = wasm.get_slice_end();
  const totalH = wasm.get_total_height();

  elSpacer.style.height = `${totalH}px`;

  while (rowPool.length < visibleCount) {
    rowPool.push(createPoolRow());
  }

  let poolIdx = 0;
  for (let i = start; i < end; i++) {
    const el = rowPool[poolIdx++];
    el.classList.remove('hidden');
    const hdr = readItemHeader(i);
    populateRow(el, i, hdr, i === highlightIdx && now < highlightUntil);
  }

  for (let k = poolIdx; k < rowPool.length; k++) {
    rowPool[k].classList.add('hidden');
  }

  elStatItems.textContent = `${wasm.get_item_count().toLocaleString()} items`;
}

// --- Command Palette & Zig WASM Fuzzy Search ---
const QUICK_COMMANDS = [
  { label: '> Toggle Live 60fps Stream', hint: 'stream', run: () => toggleStream() },
  { label: '> Toggle Terminal Pane', hint: 'terminal', run: () => toggleTerminal() },
  { label: '> Expand / Collapse All Tool Steps', hint: 'tools', run: () => toggleAllTools() },
  { label: '> Jump to Top (#00001)', hint: 'top', run: () => jumpToIndex(0) },
  { label: '> Jump to Latest Message', hint: 'bottom', run: () => jumpToIndex(wasm.get_item_count() - 1) },
  { label: '> Save Snapshot to IndexedDB', hint: 'idb', run: () => persistNow(true) }
];

function openPalette() {
  paletteOpen = true;
  paletteSelected = 0;
  elPaletteBackdrop.classList.remove('hidden');
  elPaletteInput.value = '';
  runPaletteQuery('');
  elPaletteInput.focus();
}

function closePalette() {
  paletteOpen = false;
  elPaletteBackdrop.classList.add('hidden');
  elViewport.focus();
}

function runPaletteQuery(rawQuery) {
  const q = rawQuery.trim();
  if (q.startsWith('>')) {
    const sub = q.slice(1).trim().toLowerCase();
    paletteItems = QUICK_COMMANDS.filter((c) => !sub || c.label.toLowerCase().includes(sub) || c.hint.includes(sub))
      .map((c) => ({ type: 'cmd', cmd: c }));
    elPaletteMeta.textContent = `${paletteItems.length} commands`;
    renderPaletteList();
    return { matches: paletteItems.length, elapsedMs: 0 };
  }

  const bytes = enc.encode(q.slice(0, 120));
  wasmMemU8.set(bytes, scratchPtr);
  const t0 = performance.now();
  const count = wasm.fuzzy_search(bytes.length, 40);
  const elapsedMs = performance.now() - t0;
  const totalMatches = wasm.get_search_total_matches();

  paletteItems = [];
  for (let i = 0; i < count; i++) {
    const idx = wasm.get_search_result_idx(i);
    const score = wasm.get_search_result_score(i);
    paletteItems.push({ type: 'item', idx, score });
  }
  paletteSelected = 0;
  elPaletteMeta.textContent = `${totalMatches.toLocaleString()} matches · ${elapsedMs.toFixed(2)}ms WASM`;
  renderPaletteList();
  return { matches: totalMatches, returned: count, elapsedMs };
}

function renderPaletteList() {
  const frag = document.createDocumentFragment();
  for (let i = 0; i < paletteItems.length; i++) {
    const entry = paletteItems[i];
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = `palette-item${i === paletteSelected ? ' active' : ''}`;
    btn.setAttribute('role', 'option');
    btn.setAttribute('aria-selected', i === paletteSelected ? 'true' : 'false');
    btn.dataset.pIdx = String(i);

    const top = document.createElement('div');
    top.className = 'palette-item-top';

    if (entry.type === 'cmd') {
      const lbl = document.createElement('span');
      lbl.textContent = entry.cmd.label;
      const hint = document.createElement('span');
      hint.className = 'palette-item-score';
      hint.textContent = entry.cmd.hint;
      top.append(lbl, hint);
      btn.appendChild(top);
    } else {
      const hdr = readItemHeader(entry.idx);
      const title = decodeArena(hdr.titleOff, hdr.titleLen);
      const body = decodeArena(hdr.bodyOff, Math.min(hdr.bodyLen, 140)).replace(/\n/g, ' ');
      const lbl = document.createElement('span');
      lbl.textContent = title;
      const sc = document.createElement('span');
      sc.className = 'palette-item-score';
      sc.textContent = `score ${entry.score}`;
      top.append(lbl, sc);

      const prev = document.createElement('div');
      prev.className = 'palette-item-preview';
      prev.textContent = body;
      btn.append(top, prev);
    }
    frag.appendChild(btn);
  }
  elPaletteResults.replaceChildren(frag);
}

function activatePaletteEntry(i) {
  const entry = paletteItems[i];
  if (!entry) return;
  closePalette();
  if (entry.type === 'cmd') {
    entry.cmd.run();
  } else {
    jumpToIndex(entry.idx);
  }
}

function jumpToIndex(idx) {
  const count = wasm.get_item_count();
  if (idx < 0 || idx >= count) return;
  const y = wasm.get_item_y(idx);
  elViewport.scrollTop = Math.max(0, y - 24);
  highlightIdx = idx;
  highlightUntil = performance.now() + 2000;
  needsRender = true;
  renderViewport();
}

// --- Actions ---
function toggleStream(force) {
  streamingEnabled = typeof force === 'boolean' ? force : !streamingEnabled;
  elBtnStream.textContent = streamingEnabled ? 'Stream: ON' : 'Stream: OFF';
  elBtnStream.setAttribute('aria-pressed', streamingEnabled ? 'true' : 'false');
  term.push('info', `60fps token stream ${streamingEnabled ? 'resumed' : 'paused'}`);
}

function toggleTerminal() {
  const hidden = elWorkspace.classList.toggle('term-hidden');
  elBtnTerm.setAttribute('aria-pressed', hidden ? 'false' : 'true');
  requestAnimationFrame(() => {
    const w = Math.floor(elViewport.clientWidth);
    if (w > 200) wasm.set_viewport_width(w);
    term.resize();
    needsRender = true;
  });
}

function toggleAllTools() {
  allToolsExpanded = !allToolsExpanded;
  wasm.set_all_tools_collapsed(allToolsExpanded ? 0 : 1);
  elBtnTools.textContent = allToolsExpanded ? 'Collapse Tools' : 'Expand Tools';
  needsRender = true;
  term.push('info', allToolsExpanded ? 'expanded all tool cards in WASM' : 'collapsed all tool cards in WASM');
}

async function persistNow(notify = false) {
  persistedState.scrollTop = Math.floor(elViewport.scrollTop);
  const ok = await store.put('snapshot', persistedState);
  elStatIdb.textContent = ok ? 'IDB synced' : 'IDB mem';
  if (notify) showToast(ok ? 'Saved state to IndexedDB' : 'Saved in memory');
}

function handleTerminalCommand(raw) {
  const cmd = raw.trim();
  if (!cmd) return;
  term.push('cmd', `$ ${cmd}`);
  persistedState.terminalHistory.push(cmd);
  if (persistedState.terminalHistory.length > 50) persistedState.terminalHistory.shift();

  const lower = cmd.toLowerCase();
  if (lower === 'help') {
    term.push('info', 'commands: help, status, wasm, tail, ls, bench, clear');
  } else if (lower === 'clear') {
    term.clear();
  } else if (lower === 'status') {
    term.push('ok', `items=${wasm.get_item_count()} height=${wasm.get_total_height()}px stream=${streamingEnabled ? 'ON' : 'OFF'} idb=${store.status}`);
  } else if (lower === 'wasm') {
    const usedKB = (wasm.get_memory_stats_bytes() / 1024).toFixed(1);
    const totalMB = (wasm.memory.buffer.byteLength / 1048576).toFixed(2);
    term.push('ok', `core.wasm raw=${wasmRawBytes}B arena=${usedKB}KB linear=${totalMB}MB`);
  } else if (lower === 'tail') {
    jumpToIndex(wasm.get_item_count() - 1);
    term.push('ok', 'jumped viewport to latest transcript item');
  } else if (lower === 'ls') {
    term.push('dim', 'core.wasm  app.js  dataset.js  styles.css  index.html  meta.json');
  } else if (lower === 'bench') {
    const r = runPaletteQuery('zig wasm');
    term.push('ok', `fuzzy_search("zig wasm") -> ${r.matches} hits in ${r.elapsedMs.toFixed(2)}ms`);
  } else {
    term.push('warn', `unknown command: ${cmd} (try "help")`);
  }
  persistNow(false);
}

// --- Event bindings ---
elViewport.addEventListener('scroll', () => {
  needsRender = true;
}, { passive: true });

elPool.addEventListener('click', async (ev) => {
  const toggleBtn = ev.target.closest('[data-toggle-idx]');
  if (toggleBtn) {
    const idx = Number(toggleBtn.dataset.toggleIdx);
    const nowCollapsed = wasm.toggle_collapse(idx) === 1;
    persistedState.collapsedOverrides[idx] = nowCollapsed;
    needsRender = true;
    renderViewport();
    persistNow(false);
    return;
  }
  const copyBtn = ev.target.closest('[data-copy-idx]');
  if (copyBtn) {
    const idx = Number(copyBtn.dataset.copyIdx);
    const hdr = readItemHeader(idx);
    const txt = `${decodeArena(hdr.titleOff, hdr.titleLen)}\n${decodeArena(hdr.bodyOff, hdr.bodyLen)}`;
    try {
      await navigator.clipboard.writeText(txt);
      showToast('Copied message to clipboard');
    } catch {
      showToast('Clipboard write unavailable in headless context');
    }
  }
});

elBtnPalette.addEventListener('click', openPalette);
elBtnPaletteClose.addEventListener('click', closePalette);
elBtnStream.addEventListener('click', () => toggleStream());
elBtnTools.addEventListener('click', toggleAllTools);
elBtnTerm.addEventListener('click', toggleTerminal);
elBtnSave.addEventListener('click', () => persistNow(true));
elBtnTermClear.addEventListener('click', () => term.clear());

elPaletteBackdrop.addEventListener('click', (ev) => {
  if (ev.target === elPaletteBackdrop) closePalette();
});

elPaletteInput.addEventListener('input', () => {
  runPaletteQuery(elPaletteInput.value);
});

elPaletteInput.addEventListener('keydown', (ev) => {
  if (ev.key === 'ArrowDown') {
    ev.preventDefault();
    if (paletteItems.length > 0) {
      paletteSelected = (paletteSelected + 1) % paletteItems.length;
      renderPaletteList();
    }
  } else if (ev.key === 'ArrowUp') {
    ev.preventDefault();
    if (paletteItems.length > 0) {
      paletteSelected = (paletteSelected - 1 + paletteItems.length) % paletteItems.length;
      renderPaletteList();
    }
  } else if (ev.key === 'Enter') {
    ev.preventDefault();
    activatePaletteEntry(paletteSelected);
  } else if (ev.key === 'Escape') {
    ev.preventDefault();
    closePalette();
  }
});

elPaletteResults.addEventListener('click', (ev) => {
  const btn = ev.target.closest('[data-p-idx]');
  if (!btn) return;
  activatePaletteEntry(Number(btn.dataset.pIdx));
});

elComposer.addEventListener('submit', (ev) => {
  ev.preventDefault();
  const body = elComposerInput.value.trim();
  if (!body) return;
  elComposerInput.value = '';
  const msg = {
    role: ROLE_USER,
    kind: KIND_TEXT,
    flags: 0,
    status: 0,
    timestamp: Math.floor(Date.now() / 1000),
    durationMs: 0,
    title: `User #${wasm.get_item_count() + 1} · live`,
    body,
    meta: 'source:user'
  };
  wasm.finish_stream_tail();
  const idx = pushToWasm(msg);
  persistedState.userMessages.push(msg);
  term.push('info', `user appended message #${idx + 1}`);
  jumpToIndex(idx);
  persistNow(false);
});

elTermForm.addEventListener('submit', (ev) => {
  ev.preventDefault();
  const val = elTermInput.value;
  elTermInput.value = '';
  handleTerminalCommand(val);
});

window.addEventListener('keydown', (ev) => {
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === 'k') {
    ev.preventDefault();
    if (paletteOpen) closePalette(); else openPalette();
  } else if (ev.key === 'Escape' && paletteOpen) {
    closePalette();
  } else if (ev.key === '/' && !paletteOpen && document.activeElement.tagName !== 'INPUT') {
    ev.preventDefault();
    openPalette();
  }
});

window.addEventListener('resize', () => {
  if (!wasm) return;
  const w = Math.floor(elViewport.clientWidth);
  if (w > 200) wasm.set_viewport_width(w);
  term.resize();
  needsRender = true;
});

// --- 60fps main loop (live token streaming + terminal render + viewport sync) ---
let fpsFrames = 0;
let fpsLast = performance.now();

function stepLiveStream() {
  if (!streamingEnabled || !wasm) return;
  streamTick++;
  const tok = STREAM_TOKENS[tokenCursor % STREAM_TOKENS.length];
  tokenCursor++;

  // Every 120 frames (~2s), start a fresh streaming assistant turn
  if (streamTick % 120 === 1) {
    wasm.finish_stream_tail();
    streamCounter++;
    pushToWasm({
      role: ROLE_ASSISTANT,
      kind: KIND_TEXT,
      flags: FLAG_STREAMING,
      status: 0,
      timestamp: Math.floor(Date.now() / 1000),
      durationMs: 0,
      title: `Simplex Live Stream #${streamCounter}`,
      body: tok,
      meta: 'stream:60fps zig-arena'
    });
  } else {
    const b = enc.encode(tok);
    wasmMemU8.set(b, scratchPtr);
    wasm.append_stream_delta(b.length);
  }

  if (streamTick % 30 === 0) {
    term.push('dim', `stream tick=${streamTick} items=${wasm.get_item_count()} arena=${(wasm.get_arena_used() / 1024).toFixed(0)}KB`);
  }

  // Only mark viewport dirty if tail item is in or near visible slice, or every 6 frames for item counter
  const end = wasm.get_slice_end();
  if (end >= wasm.get_item_count() - 2 || streamTick % 6 === 0) {
    needsRender = true;
  }
}

function frameLoop(now) {
  stepLiveStream();
  if (needsRender) {
    needsRender = false;
    renderViewport(now);
  }
  term.render(now);

  fpsFrames++;
  if (now - fpsLast >= 500) {
    const fps = Math.round((fpsFrames * 1000) / (now - fpsLast));
    elStatFps.textContent = `${fps} fps`;
    fpsFrames = 0;
    fpsLast = now;
  }
  requestAnimationFrame(frameLoop);
}

// --- Bootstrap ---
async function boot() {
  // Collapse terminal by default on narrow mobile screens for clean ergonomics
  if (window.innerWidth <= 768) {
    elWorkspace.classList.add('term-hidden');
    elBtnTerm.setAttribute('aria-pressed', 'false');
  }

  const [wasmRes] = await Promise.all([
    fetch('./core.wasm'),
    store.open()
  ]);
  const wasmBuf = await wasmRes.arrayBuffer();
  wasmRawBytes = wasmBuf.byteLength;
  const { instance } = await WebAssembly.instantiate(wasmBuf);
  wasm = instance.exports;
  wasmMemU8 = new Uint8Array(wasm.memory.buffer);
  wasmView = new DataView(wasm.memory.buffer);

  scratchPtr = wasm.get_scratch_ptr();
  itemsPtr = wasm.get_items_ptr();
  arenaPtr = wasm.get_arena_ptr();
  itemStride = wasm.get_item_stride();

  wasm.init();
  wasm.set_viewport_width(Math.max(280, Math.floor(elViewport.clientWidth)));

  for (let i = 0; i < DATASET_COUNT; i++) {
    pushToWasm(generateItem(i));
  }

  // Restore IndexedDB persisted state
  const saved = await store.get('snapshot');
  if (saved) {
    persistedState = {
      collapsedOverrides: saved.collapsedOverrides || {},
      userMessages: saved.userMessages || [],
      terminalHistory: saved.terminalHistory || [],
      scrollTop: saved.scrollTop || 0
    };
    for (const [k, v] of Object.entries(persistedState.collapsedOverrides)) {
      wasm.set_item_collapsed(Number(k), v ? 1 : 0);
    }
    for (const msg of persistedState.userMessages) {
      pushToWasm(msg);
    }
  }

  for (const ln of TERMINAL_BOOT_LINES) term.push(ln.level, ln.text);
  for (const cmd of persistedState.terminalHistory.slice(-5)) term.push('dim', `restored: ${cmd}`);

  elSpacer.style.height = `${wasm.get_total_height()}px`;
  if (persistedState.scrollTop > 0) {
    elViewport.scrollTop = persistedState.scrollTop;
  }

  elStatWasm.textContent = `WASM ${(wasmRawBytes / 1024).toFixed(2)}KB`;
  elStatIdb.textContent = store.status === 'synced' ? 'IDB synced' : 'IDB mem';

  term.resize();
  renderViewport();
  term.render(performance.now());

  const startupMs = performance.now() - BOOT_T0;

  window.__SIMPLEX_BENCH__ = {
    proto: 'zig-wasm',
    ready: true,
    startupMs,
    wasmRawBytes,
    getItemCount: () => wasm.get_item_count(),
    getWasmHeapBytes: () => wasm.memory.buffer.byteLength,
    getWasmUsedBytes: () => wasm.get_memory_stats_bytes(),
    getDomNodeCount: () => document.querySelectorAll('*').length,
    getVisibleRowCount: () => rowPool.filter((r) => !r.classList.contains('hidden')).length,
    setStreaming: (v) => toggleStream(!!v),
    isStreaming: () => streamingEnabled,
    scrollToY: (y) => {
      elViewport.scrollTop = y;
      renderViewport();
    },
    getScrollY: () => elViewport.scrollTop,
    getMaxScrollY: () => Math.max(0, wasm.get_total_height() - elViewport.clientHeight),
    openPalette,
    closePalette,
    runSearch: (q) => {
      if (!paletteOpen) openPalette();
      elPaletteInput.value = q;
      return runPaletteQuery(q);
    },
    toggleToolAt: (idx) => {
      const c = wasm.toggle_collapse(idx);
      renderViewport();
      return c;
    },
    getTerminalLineCount: () => term.lines.length,
    getIdbStatus: () => store.status,
    persistNow: () => persistNow(false)
  };

  requestAnimationFrame(frameLoop);
}

boot().catch((err) => {
  console.error('Prototype A boot failed:', err);
  elStatIdb.textContent = 'BOOT ERR';
});
