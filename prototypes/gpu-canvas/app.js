import {
  DATASET_COUNT,
  ROLE_USER,
  ROLE_ASSISTANT,
  KIND_TEXT,
  KIND_TOOL,
  FLAG_COLLAPSED,
  FLAG_STREAMING,
  STREAM_TOKENS,
  TERMINAL_BOOT_LINES,
  generateItem
} from './dataset.js';
import { WebGL2Surface, RetainedSceneEngine } from './scene_engine.js';

const BOOT_T0 = performance.now();

const elGlBg = document.getElementById('gl-bg');
const elCanvas = document.getElementById('scene-canvas');
const elBridgeComposerForm = document.getElementById('bridge-composer-form');
const elBridgeComposer = document.getElementById('bridge-composer');
const elBridgeTermForm = document.getElementById('bridge-term-form');
const elBridgeTerm = document.getElementById('bridge-term');
const elBridgePalette = document.getElementById('bridge-palette');

// Shadow accessibility mirror elements
const elA11ySearch = document.getElementById('a11y-search');
const elA11yStream = document.getElementById('a11y-stream');
const elA11yTools = document.getElementById('a11y-tools');
const elA11yTerm = document.getElementById('a11y-term');
const elA11ySave = document.getElementById('a11y-save');
const elA11yLog = document.getElementById('a11y-log');
const elA11yTermMirror = document.getElementById('a11y-term-mirror');
const elA11yPaletteMirror = document.getElementById('a11y-palette-mirror');
const elA11yStatus = document.getElementById('a11y-status');

const IDB_NAME = 'simplex-proto-b-v1';
const IDB_STORE = 'state';

class LocalStore {
  constructor() { this.db = null; this.status = 'init'; }
  async open() {
    if (!('indexedDB' in window)) { this.status = 'memory-only'; return; }
    try {
      this.db = await new Promise((resolve, reject) => {
        const req = indexedDB.open(IDB_NAME, 1);
        req.onupgradeneeded = () => {
          if (!req.result.objectStoreNames.contains(IDB_STORE)) req.result.createObjectStore(IDB_STORE);
        };
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => reject(req.error);
      });
      this.status = 'synced';
    } catch { this.status = 'memory-only'; }
  }
  async get(key) {
    if (!this.db) return null;
    return new Promise((resolve) => {
      try {
        const tx = this.db.transaction(IDB_STORE, 'readonly');
        const req = tx.objectStore(IDB_STORE).get(key);
        req.onsuccess = () => resolve(req.result ?? null);
        req.onerror = () => resolve(null);
      } catch { resolve(null); }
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
      } catch { resolve(false); }
    });
  }
}

const store = new LocalStore();
const glSurface = new WebGL2Surface(elGlBg);
const engine = new RetainedSceneEngine(elCanvas, glSurface);

let persistedState = { collapsedOverrides: {}, userMessages: [], terminalHistory: [], scrollTop: 0 };
let streamTick = 0, tokenCursor = 0, streamCounter = 0;
let draggingScrollbar = false;
let lastTouchY = null, touchVelocity = 0;
let lastA11ySliceKey = '';

function showToast(msg) {
  engine.toastText = msg;
  engine.toastUntil = performance.now() + 1800;
  engine.dirty = true;
  elA11yStatus.textContent = msg;
}

async function persistNow(notify = false) {
  persistedState.scrollTop = Math.floor(engine.scrollY);
  const ok = await store.put('snapshot', persistedState);
  engine.idbLabel = ok ? 'IDB synced' : 'IDB mem';
  engine.dirty = true;
  if (notify) showToast(ok ? 'Saved state to IndexedDB' : 'Saved in memory');
}

const QUICK_COMMANDS = [
  { label: '> Toggle Live 60fps Stream', hint: 'stream', run: () => toggleStream() },
  { label: '> Toggle Terminal Pane', hint: 'terminal', run: () => toggleTerminal() },
  { label: '> Expand / Collapse All Tool Steps', hint: 'tools', run: () => toggleAllTools() },
  { label: '> Jump to Top (#00001)', hint: 'top', run: () => jumpToIndex(0) },
  { label: '> Jump to Latest Message', hint: 'bottom', run: () => jumpToIndex(engine.items.length - 1) },
  { label: '> Save Snapshot to IndexedDB', hint: 'idb', run: () => persistNow(true) }
];

function runPaletteQuery(q) {
  engine.paletteQuery = q;
  const trimmed = q.trim();
  if (trimmed.startsWith('>')) {
    const sub = trimmed.slice(1).trim().toLowerCase();
    const cmds = QUICK_COMMANDS.filter((c) => !sub || c.label.toLowerCase().includes(sub) || c.hint.includes(sub)).map((c) => ({ type: 'cmd', cmd: c }));
    engine.paletteResults = cmds;
    engine.paletteTotalMatches = cmds.length;
    engine.paletteSearchMs = 0;
    engine.paletteSelected = 0;
    engine.dirty = true;
    syncPaletteA11y();
    return { matches: cmds.length, returned: cmds.length, elapsedMs: 0 };
  }
  const res = engine.fuzzySearch(q, 40);
  syncPaletteA11y();
  return res;
}

function openPalette() {
  engine.paletteOpen = true;
  engine.focusedInput = 'palette';
  engine.paletteQuery = '';
  elBridgePalette.value = '';
  runPaletteQuery('');
  elA11yPaletteMirror.hidden = false;
  elBridgePalette.focus({ preventScroll: true });
  engine.dirty = true;
}

function closePalette() {
  engine.paletteOpen = false;
  if (engine.focusedInput === 'palette') engine.focusedInput = null;
  elA11yPaletteMirror.hidden = true;
  elCanvas.focus({ preventScroll: true });
  engine.dirty = true;
}

function activatePaletteEntry(i) {
  const entry = engine.paletteResults[i];
  if (!entry) return;
  closePalette();
  if (entry.type === 'cmd') entry.cmd.run();
  else jumpToIndex(entry.idx);
}

function jumpToIndex(idx) {
  if (idx < 0 || idx >= engine.items.length) return;
  engine.scrollToY(Math.max(0, engine.yOffsets[idx] - 24));
  engine.highlightIdx = idx;
  engine.highlightUntil = performance.now() + 2000;
  engine.dirty = true;
}

function toggleStream(force) {
  engine.streaming = typeof force === 'boolean' ? force : !engine.streaming;
  elA11yStream.setAttribute('aria-pressed', engine.streaming ? 'true' : 'false');
  engine.pushTerminalLine('info', '60fps token stream ' + (engine.streaming ? 'resumed' : 'paused'));
  engine.dirty = true;
}

function toggleTerminal() {
  engine.termVisible = !engine.termVisible;
  elA11yTerm.setAttribute('aria-pressed', engine.termVisible ? 'true' : 'false');
  engine.computeRegionLayout();
  engine.wrapCache.clear();
  engine.recomputeAllOffsets();
  engine.dirty = true;
}

function toggleAllTools() {
  engine.allToolsExpanded = !engine.allToolsExpanded;
  engine.setAllToolsCollapsed(!engine.allToolsExpanded);
  engine.pushTerminalLine('info', engine.allToolsExpanded ? 'expanded all tool cards' : 'collapsed all tool cards');
}

function submitComposer() {
  const body = engine.composerText.trim();
  if (!body) return;
  engine.composerText = '';
  elBridgeComposer.value = '';
  engine.finishStreamTail();
  const msg = { role: ROLE_USER, kind: KIND_TEXT, flags: 0, status: 0, timestamp: Math.floor(Date.now() / 1000), durationMs: 0, title: 'User #' + (engine.items.length + 1) + ' · live', body, meta: 'source:user' };
  const idx = engine.pushItem(msg);
  persistedState.userMessages.push(msg);
  engine.pushTerminalLine('info', 'user appended message #' + (idx + 1));
  jumpToIndex(idx);
  persistNow(false);
}

function handleTerminalCommand(raw) {
  const cmd = raw.trim();
  if (!cmd) return;
  engine.pushTerminalLine('cmd', '$ ' + cmd);
  persistedState.terminalHistory.push(cmd);
  if (persistedState.terminalHistory.length > 50) persistedState.terminalHistory.shift();
  const lower = cmd.toLowerCase();
  if (lower === 'help') engine.pushTerminalLine('info', 'commands: help, status, gpu, tail, ls, bench, clear');
  else if (lower === 'clear') { engine.termLines.length = 0; engine.pushTerminalLine('dim', 'terminal cleared'); }
  else if (lower === 'status') engine.pushTerminalLine('ok', 'items=' + engine.items.length + ' height=' + engine.totalHeight + 'px stream=' + (engine.streaming ? 'ON' : 'OFF') + ' idb=' + store.status);
  else if (lower === 'gpu') engine.pushTerminalLine('ok', 'webgl2=' + glSurface.active + ' dpr=' + engine.dpr + ' hitNodes=' + engine.lastRenderNodes + ' wrapCache=' + engine.wrapCache.size);
  else if (lower === 'tail') { jumpToIndex(engine.items.length - 1); engine.pushTerminalLine('ok', 'jumped viewport to latest transcript item'); }
  else if (lower === 'ls') engine.pushTerminalLine('dim', 'scene_engine.js  app.js  dataset.js  styles.css  index.html  meta.json');
  else if (lower === 'bench') { const r = engine.fuzzySearch('zig wasm', 40); engine.pushTerminalLine('ok', 'fuzzySearch("zig wasm") -> ' + r.matches + ' hits in ' + r.elapsedMs.toFixed(2) + 'ms'); }
  else engine.pushTerminalLine('warn', 'unknown command: ' + cmd + ' (try "help")');
  persistNow(false);
}

// --- Shadow Accessibility Mirror Sync ---
function syncA11yMirror(force = false) {
  const key = engine.visibleStart + ':' + engine.visibleEnd + ':' + engine.items.length;
  if (!force && key === lastA11ySliceKey) return;
  lastA11ySliceKey = key;
  const frag = document.createDocumentFragment();
  for (let i = engine.visibleStart; i < engine.visibleEnd && i < engine.items.length; i++) {
    const rec = engine.items[i];
    const art = document.createElement('article');
    art.setAttribute('role', 'article');
    if (rec.kind === KIND_TOOL) {
      const btn = document.createElement('button');
      btn.type = 'button';
      const collapsed = (rec.flags & FLAG_COLLAPSED) !== 0;
      btn.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
      btn.textContent = rec.title + ' (' + rec.meta + ')';
      btn.dataset.a11yTool = String(i);
      art.appendChild(btn);
      if (!collapsed) { const p = document.createElement('pre'); p.textContent = rec.body; art.appendChild(p); }
    } else {
      const h = document.createElement('h3'); h.textContent = rec.title;
      const p = document.createElement('p'); p.textContent = rec.body;
      art.append(h, p);
    }
    frag.appendChild(art);
  }
  elA11yLog.replaceChildren(frag);
  const tail = engine.termLines.slice(-6).map((l) => l.ts + ' ' + l.text).join('\n');
  elA11yTermMirror.textContent = tail;
}

function syncPaletteA11y() {
  const frag = document.createDocumentFragment();
  const list = document.createElement('div');
  list.setAttribute('role', 'listbox');
  for (let i = 0; i < Math.min(10, engine.paletteResults.length); i++) {
    const e = engine.paletteResults[i];
    const opt = document.createElement('button');
    opt.type = 'button';
    opt.setAttribute('role', 'option');
    opt.setAttribute('aria-selected', i === engine.paletteSelected ? 'true' : 'false');
    opt.textContent = e.type === 'cmd' ? e.cmd.label : engine.items[e.idx].title;
    list.appendChild(opt);
  }
  frag.appendChild(list);
  elA11yPaletteMirror.replaceChildren(frag);
}

// Wire Shadow ARIA controls
elA11ySearch.addEventListener('click', openPalette);
elA11yStream.addEventListener('click', () => toggleStream());
elA11yTools.addEventListener('click', toggleAllTools);
elA11yTerm.addEventListener('click', toggleTerminal);
elA11ySave.addEventListener('click', () => persistNow(true));
elA11yLog.addEventListener('click', (ev) => {
  const b = ev.target.closest('[data-a11y-tool]');
  if (!b) return;
  const idx = Number(b.dataset.a11yTool);
  const c = engine.toggleCollapse(idx) === 1;
  persistedState.collapsedOverrides[idx] = c;
  syncA11yMirror(true);
  persistNow(false);
});

// --- Pointer, Wheel, Touch, Keyboard, Clipboard Controllers ---
function getCanvasXY(ev) {
  const rect = elCanvas.getBoundingClientRect();
  return { x: ev.clientX - rect.left, y: ev.clientY - rect.top };
}

elCanvas.addEventListener('pointermove', (ev) => {
  const { x, y } = getCanvasXY(ev);
  if (draggingScrollbar) {
    const r = engine.rectScrollbar;
    const ratio = Math.max(0, Math.min(1, (y - r.y) / Math.max(1, r.h)));
    engine.scrollToY(ratio * engine.getMaxScrollY());
    return;
  }
  if (engine.selecting && engine.selection) {
    const pos = engine.pickTextPosition(x, y);
    if (pos && pos.itemIdx === engine.selection.itemIdx) {
      engine.selection.focusLine = pos.lineIdx;
      engine.selection.focusChar = pos.charIdx;
      engine.updateSelectionText();
      engine.dirty = true;
    }
    return;
  }
  const hit = engine.hitTest(x, y);
  const nextId = hit ? hit.id : null;
  if (nextId !== engine.hoverNodeId) {
    engine.hoverNodeId = nextId;
    elCanvas.style.cursor = hit ? hit.cursor : 'default';
    engine.dirty = true;
  }
});

elCanvas.addEventListener('pointerdown', async (ev) => {
  const { x, y } = getCanvasXY(ev);
  const hit = engine.hitTest(x, y);
  if (!hit) {
    engine.focusedInput = null;
    engine.selection = null;
    engine.dirty = true;
    return;
  }
  if (hit.kind === 'scrollbar') {
    draggingScrollbar = true;
    elCanvas.setPointerCapture(ev.pointerId);
    const r = engine.rectScrollbar;
    const ratio = Math.max(0, Math.min(1, (y - r.y) / Math.max(1, r.h)));
    engine.scrollToY(ratio * engine.getMaxScrollY());
    return;
  }
  if (hit.kind === 'backdrop' && hit.meta && hit.meta.action === 'close-palette') { closePalette(); return; }
  if (hit.kind === 'palette-item') { activatePaletteEntry(hit.meta.palIdx); return; }
  if (hit.kind === 'button') {
    const act = hit.meta.action;
    if (act === 'btn-palette') openPalette();
    else if (act === 'btn-stream') toggleStream();
    else if (act === 'btn-tools') toggleAllTools();
    else if (act === 'btn-term') toggleTerminal();
    else if (act === 'btn-save') persistNow(true);
    else if (act === 'term-clear') { engine.termLines.length = 0; engine.pushTerminalLine('dim', 'terminal cleared'); }
    else if (act === 'composer-send') submitComposer();
    else if (act === 'close-palette') closePalette();
    return;
  }
  if (hit.kind === 'input') {
    engine.focusedInput = hit.meta.field;
    engine.dirty = true;
    if (hit.meta.field === 'composer') elBridgeComposer.focus({ preventScroll: true });
    else if (hit.meta.field === 'terminal') elBridgeTerm.focus({ preventScroll: true });
    return;
  }
  if (hit.kind === 'tool-toggle') {
    const idx = hit.meta.idx;
    const c = engine.toggleCollapse(idx) === 1;
    persistedState.collapsedOverrides[idx] = c;
    syncA11yMirror(true);
    persistNow(false);
    return;
  }
  if (hit.kind === 'copy') {
    const rec = engine.items[hit.meta.idx];
    try { await navigator.clipboard.writeText(rec.title + '\n' + rec.body); showToast('Copied message to clipboard'); }
    catch { showToast('Clipboard write unavailable in headless context'); }
    return;
  }
  if (hit.kind === 'card-text') {
    engine.focusedInput = null;
    const pos = engine.pickTextPosition(x, y);
    if (pos) {
      engine.selecting = true;
      engine.selection = { itemIdx: pos.itemIdx, anchorLine: pos.lineIdx, anchorChar: pos.charIdx, focusLine: pos.lineIdx, focusChar: pos.charIdx, text: '' };
      engine.dirty = true;
    }
  }
});

elCanvas.addEventListener('pointerup', (ev) => {
  if (draggingScrollbar) { draggingScrollbar = false; try { elCanvas.releasePointerCapture(ev.pointerId); } catch {} }
  if (engine.selecting) { engine.selecting = false; engine.updateSelectionText(); engine.dirty = true; }
});

elCanvas.addEventListener('dblclick', (ev) => {
  const { x, y } = getCanvasXY(ev);
  const pos = engine.pickTextPosition(x, y);
  if (!pos) return;
  const lastLine = Math.max(0, pos.wrapped.lines.length - 1);
  engine.selection = { itemIdx: pos.itemIdx, anchorLine: 0, anchorChar: 0, focusLine: lastLine, focusChar: (pos.wrapped.lines[lastLine] || '').length, text: '' };
  engine.updateSelectionText();
  engine.dirty = true;
  showToast('Selected message block (' + engine.selection.text.length + ' chars)');
});

elCanvas.addEventListener('wheel', (ev) => {
  ev.preventDefault();
  if (engine.paletteOpen) return;
  engine.addScrollImpulse(ev.deltaY);
}, { passive: false });

elCanvas.addEventListener('touchstart', (ev) => {
  if (ev.touches.length !== 1) return;
  lastTouchY = ev.touches[0].clientY;
  touchVelocity = 0;
  engine.scrollVel = 0;
}, { passive: true });

elCanvas.addEventListener('touchmove', (ev) => {
  if (ev.touches.length !== 1 || lastTouchY === null) return;
  const cy = ev.touches[0].clientY;
  const dy = lastTouchY - cy;
  lastTouchY = cy;
  touchVelocity = dy;
  engine.scrollToY(engine.scrollY + dy);
}, { passive: true });

elCanvas.addEventListener('touchend', () => {
  if (Math.abs(touchVelocity) > 2) engine.scrollVel = touchVelocity * 1.15;
  lastTouchY = null;
});

// Hidden IME input bridge bindings
elBridgeComposer.addEventListener('input', () => { engine.composerText = elBridgeComposer.value; engine.dirty = true; });
elBridgeComposerForm.addEventListener('submit', (ev) => { ev.preventDefault(); submitComposer(); });
elBridgeTerm.addEventListener('input', () => { engine.termInputText = elBridgeTerm.value; engine.dirty = true; });
elBridgeTermForm.addEventListener('submit', (ev) => { ev.preventDefault(); const v = engine.termInputText; engine.termInputText = ''; elBridgeTerm.value = ''; handleTerminalCommand(v); });
elBridgePalette.addEventListener('input', () => { runPaletteQuery(elBridgePalette.value); });

window.addEventListener('keydown', async (ev) => {
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === 'k') {
    ev.preventDefault();
    if (engine.paletteOpen) closePalette(); else openPalette();
    return;
  }
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === 'c' && engine.selection && engine.selection.text) {
    try { await navigator.clipboard.writeText(engine.selection.text); showToast('Copied ' + engine.selection.text.length + ' chars from canvas'); }
    catch { showToast('Selected ' + engine.selection.text.length + ' chars (clipboard unavailable)'); }
    return;
  }
  if (engine.paletteOpen) {
    if (ev.key === 'Escape') { ev.preventDefault(); closePalette(); }
    else if (ev.key === 'ArrowDown' && engine.paletteResults.length) { ev.preventDefault(); engine.paletteSelected = (engine.paletteSelected + 1) % engine.paletteResults.length; engine.dirty = true; }
    else if (ev.key === 'ArrowUp' && engine.paletteResults.length) { ev.preventDefault(); engine.paletteSelected = (engine.paletteSelected - 1 + engine.paletteResults.length) % engine.paletteResults.length; engine.dirty = true; }
    else if (ev.key === 'Enter') { ev.preventDefault(); activatePaletteEntry(engine.paletteSelected); }
    return;
  }
  if (ev.key === '/' && !engine.focusedInput) { ev.preventDefault(); openPalette(); }
});

window.addEventListener('resize', () => { engine.resize(window.innerWidth, window.innerHeight); });

// --- 60fps Main Render & Live Streaming Loop ---
let fpsFrames = 0, fpsLast = performance.now();

function stepLiveStream() {
  if (!engine.streaming) return;
  streamTick++;
  const tok = STREAM_TOKENS[tokenCursor % STREAM_TOKENS.length];
  tokenCursor++;
  if (streamTick % 120 === 1) {
    engine.finishStreamTail();
    streamCounter++;
    engine.pushItem({ role: ROLE_ASSISTANT, kind: KIND_TEXT, flags: FLAG_STREAMING, status: 0, timestamp: Math.floor(Date.now() / 1000), durationMs: 0, title: 'Simplex Live Stream #' + streamCounter, body: tok, meta: 'stream:60fps gpu-scene' });
  } else {
    engine.appendStreamDelta(tok);
  }
  if (streamTick % 30 === 0) {
    engine.pushTerminalLine('dim', 'stream tick=' + streamTick + ' items=' + engine.items.length + ' cache=' + engine.wrapCache.size);
  }
  if (streamTick % 6 === 0) engine.dirty = true;
}

function frameLoop(now) {
  stepLiveStream();
  if (engine.dirty || Math.abs(engine.scrollVel) > 0.25 || glSurface.active) {
    engine.render(now);
  }
  if (streamTick % 20 === 0) syncA11yMirror(false);
  fpsFrames++;
  if (now - fpsLast >= 500) {
    engine.fps = Math.round((fpsFrames * 1000) / (now - fpsLast));
    fpsFrames = 0;
    fpsLast = now;
    engine.dirty = true;
  }
  requestAnimationFrame(frameLoop);
}

async function boot() {
  await store.open();
  engine.resize(window.innerWidth, window.innerHeight);
  for (let i = 0; i < DATASET_COUNT; i++) engine.pushItem(generateItem(i));

  const saved = await store.get('snapshot');
  if (saved) {
    persistedState = {
      collapsedOverrides: saved.collapsedOverrides || {},
      userMessages: saved.userMessages || [],
      terminalHistory: saved.terminalHistory || [],
      scrollTop: saved.scrollTop || 0
    };
    for (const [k, v] of Object.entries(persistedState.collapsedOverrides)) engine.setCollapsed(Number(k), !!v);
    for (const msg of persistedState.userMessages) engine.pushItem(msg);
  }
  for (const ln of TERMINAL_BOOT_LINES) engine.pushTerminalLine(ln.level, ln.text);
  for (const cmd of persistedState.terminalHistory.slice(-5)) engine.pushTerminalLine('dim', 'restored: ' + cmd);
  if (persistedState.scrollTop > 0) engine.scrollToY(persistedState.scrollTop);

  engine.idbLabel = store.status === 'synced' ? 'IDB synced' : 'IDB mem';
  engine.render(performance.now());
  syncA11yMirror(true);

  const startupMs = performance.now() - BOOT_T0;

  window.__SIMPLEX_BENCH__ = {
    proto: 'gpu-canvas',
    ready: true,
    startupMs,
    isWebGL2Active: () => glSurface.active,
    getItemCount: () => engine.items.length,
    getWasmHeapBytes: () => 0,
    getDomNodeCount: () => document.querySelectorAll('*').length,
    getSceneNodeCount: () => engine.lastRenderNodes,
    getVisibleRowCount: () => Math.max(0, engine.visibleEnd - engine.visibleStart),
    setStreaming: (v) => toggleStream(!!v),
    isStreaming: () => engine.streaming,
    scrollToY: (y) => { engine.scrollToY(y); engine.render(performance.now()); syncA11yMirror(false); },
    getScrollY: () => engine.scrollY,
    getMaxScrollY: () => engine.getMaxScrollY(),
    openPalette,
    closePalette,
    runSearch: (q) => {
      if (!engine.paletteOpen) openPalette();
      elBridgePalette.value = q;
      const res = runPaletteQuery(q);
      engine.render(performance.now());
      return res;
    },
    toggleToolAt: (idx) => { const c = engine.toggleCollapse(idx); engine.render(performance.now()); syncA11yMirror(true); return c; },
    selectItemText: (idx) => {
      const padX = engine.width <= 768 ? 16 : 24;
      const wrapped = engine.getWrappedItem(idx, Math.max(220, engine.rectChat.w - padX * 2));
      const lastL = Math.max(0, wrapped.lines.length - 1);
      engine.selection = { itemIdx: idx, anchorLine: 0, anchorChar: 0, focusLine: lastL, focusChar: (wrapped.lines[lastL] || '').length, text: '' };
      const txt = engine.updateSelectionText();
      engine.render(performance.now());
      return txt;
    },
    getSelectedText: () => (engine.selection ? engine.selection.text : ''),
    getTerminalLineCount: () => engine.termLines.length,
    getIdbStatus: () => store.status,
    persistNow: () => persistNow(false)
  };

  requestAnimationFrame(frameLoop);
}

boot().catch((err) => {
  console.error('Prototype B boot failed:', err);
  engine.idbLabel = 'BOOT ERR';
});
