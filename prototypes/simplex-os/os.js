// SimplexOS — Boot-from-URL WASM Microkernel Host & Adaptive Spatial Compositor
(() => {
  'use strict';

  const BOOT_START_MS = performance.now();
  const STORAGE_KEY = 'simplexos.snapshot.v1';

  const CAP_READ = 1 << 0;
  const CAP_WRITE = 1 << 1;
  const CAP_SPAWN = 1 << 2;
  const CAP_NET = 1 << 3;
  const CAP_UI_MODIFY = 1 << 4;
  const CAP_ALL = CAP_READ | CAP_WRITE | CAP_SPAWN | CAP_NET | CAP_UI_MODIFY;

  const CAP_DEFS = [
    { bit: CAP_READ, short: 'R', name: 'read', full: 'CAP_READ' },
    { bit: CAP_WRITE, short: 'W', name: 'write', full: 'CAP_WRITE' },
    { bit: CAP_SPAWN, short: 'S', name: 'spawn', full: 'CAP_SPAWN' },
    { bit: CAP_NET, short: 'N', name: 'net', full: 'CAP_NET' },
    { bit: CAP_UI_MODIFY, short: 'U', name: 'ui', full: 'CAP_UI_MODIFY' },
  ];

  const LANES = [
    { id: 0, name: 'local-wasm', desc: 'Browser WASM sandbox', rtt: '0.04ms' },
    { id: 1, name: 'homelab-reef', desc: 'Homelab GPU node', rtt: '22ms' },
    { id: 2, name: 'cloud-frontier', desc: 'Burst frontier lane', rtt: '95ms' },
    { id: 3, name: 'advin-miami', desc: 'Edge gateway', rtt: '14ms' },
    { id: 4, name: 'studio', desc: 'Apple Silicon node', rtt: '28ms' },
  ];

  const LANE_BY_NAME = new Map(LANES.map((l) => [l.name, l.id]));
  LANE_BY_NAME.set('reef', 1);
  LANE_BY_NAME.set('frontier', 2);
  LANE_BY_NAME.set('miami', 3);
  LANE_BY_NAME.set('local', 0);

  const ERRNO_NAMES = {
    '-2': 'ENOENT (not found)',
    '-13': 'EACCES (capability denied)',
    '-17': 'EEXIST (already exists)',
    '-22': 'EINVAL (invalid argument)',
    '-28': 'ENOSPC (out of kernel space)',
  };

  const IPC_KIND_NAMES = ['BOOT', 'VFS', 'PROC', 'CAP', 'EACCES', 'BENCH', 'USER'];

  const enc = new TextEncoder();
  const dec = new TextDecoder();

  function errnoLabel(code) {
    return ERRNO_NAMES[String(code)] || ('ERR(' + code + ')');
  }

  function formatBytes(b) {
    if (b < 1024) return b + ' B';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB';
    return (b / (1024 * 1024)).toFixed(2) + ' MB';
  }

  function capsShortString(mask) {
    const parts = [];
    for (const c of CAP_DEFS) {
      parts.push((mask & c.bit) ? c.short : '·');
    }
    return parts.join(' ');
  }

  function capsFullList(mask) {
    const out = [];
    for (const c of CAP_DEFS) {
      if (mask & c.bit) out.push(c.full);
    }
    return out.length ? out.join('|') : 'NONE';
  }

  function parseCapArg(arg) {
    const s = String(arg || '').trim().toLowerCase();
    if (s === 'all' || s === '*') return CAP_ALL;
    if (s === 'r' || s === 'read' || s === 'cap_read') return CAP_READ;
    if (s === 'w' || s === 'write' || s === 'cap_write') return CAP_WRITE;
    if (s === 's' || s === 'spawn' || s === 'cap_spawn') return CAP_SPAWN;
    if (s === 'n' || s === 'net' || s === 'cap_net') return CAP_NET;
    if (s === 'u' || s === 'ui' || s === 'ui_modify' || s === 'cap_ui_modify') return CAP_UI_MODIFY;
    return 0;
  }

  // =========================================================================
  // REAL WASM MICROKERNEL BRIDGE
  // =========================================================================
  const kernel = {
    exports: null,
    wasmBytes: 0,
    bootMs: 0,
    shellToken: 1,
    inPtr: 0,
    outPtr: 0,

    mem() {
      return new Uint8Array(this.exports.memory.buffer);
    },

    putIn(str, offset = 0) {
      const bytes = enc.encode(str);
      const cap = this.exports.get_scratch_in_cap();
      const len = Math.min(bytes.length, Math.max(0, cap - offset));
      this.mem().set(bytes.subarray(0, len), this.inPtr + offset);
      return len;
    },

    getOut(len) {
      if (len <= 0) return '';
      return dec.decode(this.mem().subarray(this.outPtr, this.outPtr + len));
    },

    async boot() {
      const t0 = performance.now();
      const resp = await fetch('./kernel.wasm', { credentials: 'same-origin' });
      if (!resp.ok) throw new Error('Failed to fetch kernel.wasm: HTTP ' + resp.status);
      const buf = await resp.arrayBuffer();
      this.wasmBytes = buf.byteLength;
      const { instance } = await WebAssembly.instantiate(buf, {});
      this.exports = instance.exports;
      this.exports.kernel_init();
      this.inPtr = this.exports.get_scratch_in_ptr();
      this.outPtr = this.exports.get_scratch_out_ptr();
      this.shellToken = this.exports.get_shell_token_id();
      this.bootMs = performance.now() - t0;
      return { wasmBytes: this.wasmBytes, bootMs: this.bootMs };
    },

    reset() {
      this.exports.kernel_reset();
      this.shellToken = this.exports.get_shell_token_id();
    },

    tick(dtMs) {
      return this.exports.kernel_tick(Math.max(1, Math.round(dtMs)));
    },

    heapUsed() {
      return this.exports.get_heap_used();
    },

    linearMemBytes() {
      return this.exports.memory.buffer.byteLength;
    },

    totalSyscalls() {
      return this.exports.get_total_syscalls();
    },

    eaccesCount() {
      return this.exports.get_eacces_count();
    },

    capGet(tokenId = this.shellToken) {
      return this.exports.cap_get(tokenId);
    },

    capGrant(mask, tokenId = this.shellToken) {
      return this.exports.cap_grant(tokenId, mask);
    },

    capRevoke(mask, tokenId = this.shellToken) {
      return this.exports.cap_revoke(tokenId, mask);
    },

    capMint(pid, caps, label) {
      const len = this.putIn(label, 0);
      return this.exports.cap_mint(pid, caps, len);
    },

    capList() {
      const n = this.exports.cap_list();
      if (n < 0) return [];
      return this.getOut(n).trim().split('\n').filter(Boolean).map((line) => {
        const [tokenId, pid, caps, revoked, label] = line.split('\t');
        return {
          tokenId: Number(tokenId),
          pid: Number(pid),
          caps: Number(caps),
          revoked: revoked === '1',
          label: label || '',
        };
      });
    },

    vfsList(dirPath, tokenId = this.shellToken) {
      const plen = this.putIn(dirPath, 0);
      const n = this.exports.vfs_list(tokenId, plen);
      if (n < 0) return { ok: false, errno: n, entries: [] };
      const text = this.getOut(n);
      const entries = text.trim().split('\n').filter(Boolean).map((line) => {
        const [kind, name, fullPath, size, caps, mode] = line.split('\t');
        return {
          kind,
          name,
          path: fullPath,
          size: Number(size || 0),
          caps: Number(caps || 0),
          mode: mode || 'ro',
        };
      });
      return { ok: true, entries };
    },

    vfsRead(filePath, tokenId = this.shellToken) {
      const plen = this.putIn(filePath, 0);
      const n = this.exports.vfs_read(tokenId, plen);
      if (n < 0) return { ok: false, errno: n, content: '' };
      return { ok: true, content: this.getOut(n) };
    },

    vfsWrite(filePath, content, tokenId = this.shellToken) {
      const plen = this.putIn(filePath, 0);
      const dlen = this.putIn(content, plen);
      const n = this.exports.vfs_write(tokenId, plen, plen, dlen);
      if (n < 0) return { ok: false, errno: n };
      return { ok: true, bytes: n };
    },

    procSpawn(name, laneId, caps, intent, tokenId = this.shellToken) {
      const nlen = this.putIn(name, 0);
      const ilen = this.putIn(intent || name, nlen);
      const pid = this.exports.proc_spawn(tokenId, laneId, caps, nlen, nlen, ilen);
      if (pid < 0) return { ok: false, errno: pid };
      return { ok: true, pid };
    },

    procList(tokenId = this.shellToken) {
      const n = this.exports.proc_list(tokenId);
      if (n < 0) return { ok: false, errno: n, procs: [] };
      const procs = this.getOut(n).trim().split('\n').filter(Boolean).map((line) => {
        const [pid, state, lane, caps, mem, syscalls, cpuUs, token, name, intent] = line.split('\t');
        return {
          pid: Number(pid),
          state,
          lane,
          laneId: LANE_BY_NAME.get(lane) ?? 0,
          caps: Number(caps),
          memBytes: Number(mem),
          syscalls: Number(syscalls),
          cpuUs: Number(cpuUs),
          tokenId: Number(token),
          name: name || '',
          intent: intent || '',
        };
      });
      return { ok: true, procs };
    },

    procSignal(pid, sig, tokenId = this.shellToken) {
      const r = this.exports.proc_signal(tokenId, pid, sig);
      return r < 0 ? { ok: false, errno: r } : { ok: true };
    },

    procRoute(pid, laneId, tokenId = this.shellToken) {
      const r = this.exports.proc_route(tokenId, pid, laneId);
      return r < 0 ? { ok: false, errno: r } : { ok: true };
    },

    ipcPoll(sinceSeq) {
      const n = this.exports.ipc_poll(sinceSeq);
      if (n <= 0) return [];
      return this.getOut(n).trim().split('\n').filter(Boolean).map((line) => {
        const [seq, tick, kind, srcPid, errno, msg] = line.split('\t');
        return {
          seq: Number(seq),
          tick: Number(tick),
          kind: Number(kind),
          kindName: IPC_KIND_NAMES[Number(kind)] || 'EVT',
          srcPid: Number(srcPid),
          errno: Number(errno),
          msg: msg || '',
        };
      });
    },

    benchSyscalls(iterations = 100000, tokenId = this.shellToken) {
      const t0 = performance.now();
      const checksum = this.exports.bench_syscalls(tokenId, iterations);
      const elapsedMs = performance.now() - t0;
      if (checksum < 0) return { ok: false, errno: checksum };
      const perSec = Math.round(iterations / Math.max(elapsedMs / 1000, 0.00001));

      // Also measure 10,000 real JS->WASM ABI boundary cap_check calls
      const abiN = 10000;
      const a0 = performance.now();
      for (let i = 0; i < abiN; i++) {
        this.exports.cap_check(tokenId, CAP_READ);
      }
      const abiMs = performance.now() - a0;
      const abiPerSec = Math.round(abiN / Math.max(abiMs / 1000, 0.00001));
      return { ok: true, iterations, elapsedMs, perSec, checksum, abiN, abiMs, abiPerSec };
    },
  };

  // =========================================================================
  // APPLICATION STATE & LOCAL-FIRST PERSISTENCE
  // =========================================================================
  const state = {
    activeLane: 0,
    activeDir: '/fs',
    activeFile: '/fs/readme.txt',
    activeFileIsArtifact: false,
    activeFileReadOnly: false,
    artifacts: [],
    artifactCache: new Map(),
    artifactsLoaded: false,
    ephemeralApps: [], // { id, pid, template, title, intent, laneId, caps, vfsPath, x, y, z, data }
    nextAppZ: 10,
    focusedAppId: null,
    maximizedSurface: null,
    foldLeft: 'vfs',
    foldRight: 'shell',
    mobileSurface: 'vfs',
    shellHistory: [],
    shellHistIdx: -1,
    ipcEvents: [],
    lastIpcSeq: 0,
    customFiles: {}, // path -> content (for clean persistence across reloads)
    lastBench: null,
    frameTimes: [],
    fps: 60,
    avgFrameMs: 16.6,
    p95FrameMs: 16.7,
  };

  // DOM References
  const $ = (id) => document.getElementById(id);
  const elRoot = $('os-root');
  const elCompositor = $('compositor');
  const elHudKernelMeta = $('hud-kernel-meta');
  const elHudKernelDot = $('hud-kernel-dot');
  const elHudCapsFlags = $('hud-caps-flags');
  const elBtnCapsBadge = $('btn-caps-badge');
  const elSubbarAppTabs = $('subbar-app-tabs');
  const elFoldLeft = $('fold-left-select');
  const elFoldRight = $('fold-right-select');
  const elVfsList = $('vfs-list');
  const elVfsActivePath = $('vfs-active-path');
  const elVfsActiveMeta = $('vfs-active-meta');
  const elVfsEditor = $('vfs-editor');
  const elBtnVfsSave = $('btn-vfs-save');
  const elProcTbody = $('proc-tbody');
  const elProcCount = $('proc-count');
  const elShellOutput = $('shell-output');
  const elShellInput = $('shell-input');
  const elShellPrompt = $('shell-prompt');
  const elKpiFps = $('kpi-fps');
  const elKpiFramems = $('kpi-framems');
  const elKpiHeap = $('kpi-heap');
  const elKpiLinmem = $('kpi-linmem');
  const elKpiSyscalls = $('kpi-syscalls');
  const elKpiEacces = $('kpi-eacces');
  const elKpiBenchRate = $('kpi-bench-rate');
  const elKpiBenchMs = $('kpi-bench-ms');
  const elSparklineP95 = $('sparkline-p95');
  const elFrameCanvas = $('frame-canvas');
  const elIpcFeed = $('ipc-feed');
  const elIpcSeqLabel = $('ipc-seq-label');
  const elFloatingLayer = $('floating-layer');
  const elAppsStage = $('apps-stage');
  const elAppsEmpty = $('apps-empty');
  const elAppsCount = $('apps-count');
  const elMobileAppsBadge = $('mobile-apps-badge');
  const elPaletteBackdrop = $('intent-backdrop');
  const elIntentInput = $('intent-input');
  const elIntentLane = $('intent-lane');
  const elToast = $('os-toast');

  let toastTimer = null;
  function showToast(msg, kind = 'info') {
    elToast.textContent = msg;
    elToast.className = 'os-toast' + (kind === 'err' ? ' is-err' : kind === 'ok' ? ' is-ok' : '');
    elToast.hidden = false;
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { elToast.hidden = true; }, 3400);
  }

  function saveSnapshot(silent = true) {
    try {
      const payload = {
        v: 1,
        savedAt: Date.now(),
        activeLane: state.activeLane,
        activeDir: state.activeDir,
        activeFile: state.activeFile,
        foldLeft: state.foldLeft,
        foldRight: state.foldRight,
        mobileSurface: state.mobileSurface,
        shellCaps: kernel.capGet(),
        customFiles: state.customFiles,
        shellHistory: state.shellHistory.slice(-40),
        ephemeralApps: state.ephemeralApps.map((a) => ({
          template: a.template,
          title: a.title,
          intent: a.intent,
          laneId: a.laneId,
          caps: a.caps,
          vfsPath: a.vfsPath,
          x: a.x,
          y: a.y,
          data: a.data || {},
        })),
      };
      localStorage.setItem(STORAGE_KEY, JSON.stringify(payload));
      if (!silent) showToast('Snapshot saved to localStorage (' + Object.keys(state.customFiles).length + ' files, ' + state.ephemeralApps.length + ' apps)', 'ok');
    } catch (_) {
      if (!silent) showToast('Snapshot failed (storage unavailable)', 'err');
    }
  }

  function loadSnapshotData() {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      if (!raw) return null;
      const parsed = JSON.parse(raw);
      return parsed && parsed.v === 1 ? parsed : null;
    } catch (_) {
      return null;
    }
  }

  // =========================================================================
  // LIVE /api/artifacts BRIDGE
  // =========================================================================
  async function loadArtifactsList() {
    try {
      const resp = await fetch('/api/artifacts', { credentials: 'same-origin' });
      if (!resp.ok) {
        state.artifactsLoaded = true;
        return;
      }
      const data = await resp.json();
      if (data && Array.isArray(data.artifacts)) {
        state.artifacts = data.artifacts;
      }
      state.artifactsLoaded = true;
      if (state.activeDir === '/artifacts') renderVfsList();
    } catch (_) {
      state.artifactsLoaded = true;
    }
  }

  async function readLiveArtifact(idOrName) {
    if (state.artifactCache.has(idOrName)) return state.artifactCache.get(idOrName);
    const found = state.artifacts.find((a) => a.id === idOrName || a.name === idOrName);
    const qId = found ? found.id : idOrName;
    try {
      const resp = await fetch('/api/artifacts/read?id=' + encodeURIComponent(qId), { credentials: 'same-origin' });
      if (!resp.ok) return { ok: false, content: 'HTTP ' + resp.status + ' reading artifact ' + qId };
      const data = await resp.json();
      const res = { ok: true, name: data.name || qId, id: data.id || qId, size: data.size || 0, content: data.content || '' };
      state.artifactCache.set(qId, res);
      if (res.name) state.artifactCache.set(res.name, res);
      return res;
    } catch (err) {
      return { ok: false, content: 'Failed reading artifact: ' + err.message };
    }
  }

  // =========================================================================
  // HUD & LAYOUT SYNC
  // =========================================================================
  function syncHud() {
    const caps = kernel.capGet();
    elHudCapsFlags.textContent = capsShortString(caps);
    const degraded = (caps & CAP_ALL) !== CAP_ALL;
    elBtnCapsBadge.classList.toggle('degraded', degraded);
    elShellPrompt.textContent = degraded ? 'simplex[restricted]:/ $' : 'simplex:/ $';

    document.querySelectorAll('.lane-chip').forEach((btn) => {
      btn.classList.toggle('active', Number(btn.dataset.estateLane) === state.activeLane);
    });

    elRoot.dataset.foldLeft = state.foldLeft;
    elRoot.dataset.foldRight = state.foldRight;
    elRoot.dataset.mobileSurface = state.mobileSurface;
    if (elFoldLeft.value !== state.foldLeft) elFoldLeft.value = state.foldLeft;
    if (elFoldRight.value !== state.foldRight) elFoldRight.value = state.foldRight;

    document.querySelectorAll('[data-mobile-surface]').forEach((b) => {
      b.classList.toggle('active', b.dataset.mobileSurface === state.mobileSurface);
    });
  }

  function syncIpcAndCounters() {
    const fresh = kernel.ipcPoll(state.lastIpcSeq);
    if (fresh.length > 0) {
      for (const ev of fresh) {
        state.ipcEvents.push(ev);
        if (ev.seq > state.lastIpcSeq) state.lastIpcSeq = ev.seq;
      }
      if (state.ipcEvents.length > 80) {
        state.ipcEvents = state.ipcEvents.slice(-80);
      }
      renderIpcFeed();
    }
    elKpiHeap.textContent = formatBytes(kernel.heapUsed());
    elKpiLinmem.textContent = formatBytes(kernel.linearMemBytes()) + ' linear';
    elKpiSyscalls.textContent = kernel.totalSyscalls().toLocaleString();
    const ea = kernel.eaccesCount();
    elKpiEacces.textContent = ea + ' EACCES';
    elKpiEacces.style.color = ea > 0 ? 'var(--err)' : '';
  }

  function renderIpcFeed() {
    elIpcSeqLabel.textContent = 'seq #' + state.lastIpcSeq;
    const frag = document.createDocumentFragment();
    const recent = state.ipcEvents.slice(-24).reverse();
    for (const ev of recent) {
      const row = document.createElement('div');
      row.className = 'ipc-row' + (ev.errno < 0 ? ' is-err' : ev.kind === 5 ? ' is-bench' : '');
      const seqSpan = document.createElement('span');
      seqSpan.className = 'ipc-seq';
      seqSpan.textContent = '#' + String(ev.seq).padStart(3, '0') + ' [' + ev.kindName + '] p' + ev.srcPid;
      const msgSpan = document.createElement('span');
      msgSpan.textContent = ev.msg;
      row.append(seqSpan, msgSpan);
      frag.appendChild(row);
    }
    elIpcFeed.replaceChildren(frag);
  }

  // =========================================================================
  // SURFACE 1: PLAN 9 NAMESPACE EXPLORER
  // =========================================================================
  function renderVfsList() {
    document.querySelectorAll('.ns-tab').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.vfsDir === state.activeDir);
    });

    const frag = document.createDocumentFragment();
    if (state.activeDir === '/artifacts') {
      if (state.artifacts.length === 0) {
        const empty = document.createElement('div');
        empty.className = 'vfs-row';
        empty.textContent = state.artifactsLoaded ? '(no /api/artifacts mounted)' : 'Loading /api/artifacts…';
        frag.appendChild(empty);
      } else {
        for (const art of state.artifacts) {
          const full = '/artifacts/' + art.name;
          const btn = document.createElement('button');
          btn.type = 'button';
          btn.className = 'vfs-row' + (state.activeFile === full ? ' active' : '');
          btn.dataset.artifactId = art.id;
          btn.dataset.vfsPath = full;
          const nm = document.createElement('span');
          nm.className = 'vfs-row-name';
          nm.textContent = art.name;
          const mt = document.createElement('span');
          mt.className = 'vfs-row-meta';
          mt.textContent = formatBytes(art.size || 0);
          btn.append(nm, mt);
          btn.addEventListener('click', () => openArtifactInViewer(art));
          frag.appendChild(btn);
        }
      }
      elVfsList.replaceChildren(frag);
      return;
    }

    const res = kernel.vfsList(state.activeDir);
    if (!res.ok) {
      const errDiv = document.createElement('div');
      errDiv.className = 'vfs-row';
      errDiv.style.color = 'var(--err)';
      errDiv.textContent = 'vfs_list(' + state.activeDir + '): ' + errnoLabel(res.errno);
      frag.appendChild(errDiv);
      elVfsList.replaceChildren(frag);
      syncIpcAndCounters();
      return;
    }

    for (const ent of res.entries) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'vfs-row' + (state.activeFile === ent.path ? ' active' : '');
      btn.dataset.vfsPath = ent.path;
      const nm = document.createElement('span');
      nm.className = 'vfs-row-name';
      nm.textContent = state.activeDir === '/proc' ? ('/' + ent.name + ' (' + ent.mode + ')') : ent.name;
      const mt = document.createElement('span');
      mt.className = 'vfs-row-meta';
      mt.textContent = ent.kind === 'dir' ? 'dir' : ent.kind === 'synth' ? 'dyn' : formatBytes(ent.size);
      btn.append(nm, mt);
      btn.addEventListener('click', () => {
        if (ent.kind === 'dir') {
          state.activeDir = ent.path;
          renderVfsList();
        } else {
          openVfsFile(ent.path, ent.mode === 'ro' || ent.kind === 'synth');
        }
      });
      frag.appendChild(btn);
    }
    elVfsList.replaceChildren(frag);
    syncIpcAndCounters();
  }

  function openVfsFile(path, readOnly = false) {
    state.activeFile = path;
    state.activeFileIsArtifact = false;
    const isRo = readOnly || path.startsWith('/sys') || path.startsWith('/proc') || path.startsWith('/artifacts');
    state.activeFileReadOnly = isRo;

    const r = kernel.vfsRead(path);
    elVfsActivePath.textContent = path;
    if (!r.ok) {
      elVfsActiveMeta.textContent = 'ERR ' + r.errno;
      elVfsEditor.value = '// vfs_read(' + path + ') failed: ' + errnoLabel(r.errno);
      elVfsEditor.readOnly = true;
      elBtnVfsSave.hidden = true;
      showToast('vfs_read ' + path + ' -> ' + errnoLabel(r.errno), 'err');
    } else {
      elVfsActiveMeta.textContent = isRo ? 'ro · kernel' : 'rw · vfs';
      elVfsEditor.value = r.content;
      elVfsEditor.readOnly = isRo;
      elBtnVfsSave.hidden = isRo;
    }
    renderVfsList();
    syncIpcAndCounters();
  }

  async function openArtifactInViewer(art) {
    const full = '/artifacts/' + art.name;
    state.activeFile = full;
    state.activeFileIsArtifact = true;
    state.activeFileReadOnly = true;
    elVfsActivePath.textContent = full;
    elVfsActiveMeta.textContent = 'live · ' + (art.category || 'artifact');
    elVfsEditor.readOnly = true;
    elBtnVfsSave.hidden = true;
    elVfsEditor.value = 'Loading ' + art.name + ' from /api/artifacts/read…';
    renderVfsList();

    const r = await readLiveArtifact(art.id);
    if (state.activeFile === full) {
      elVfsEditor.value = r.content;
    }
  }

  function saveActiveVfsFile() {
    if (state.activeFileReadOnly || state.activeFileIsArtifact) return;
    const content = elVfsEditor.value;
    const w = kernel.vfsWrite(state.activeFile, content);
    syncIpcAndCounters();
    if (!w.ok) {
      showToast('vfs_write(' + state.activeFile + ') -> ' + errnoLabel(w.errno), 'err');
      return;
    }
    state.customFiles[state.activeFile] = content;
    saveSnapshot(true);
    renderVfsList();
    showToast('Wrote ' + w.bytes + ' B to ' + state.activeFile + ' via kernel.wasm', 'ok');
  }

  // =========================================================================
  // SURFACE 2: DISTRIBUTED PROCESS SCHEDULER
  // =========================================================================
  function renderProcTable() {
    const res = kernel.procList();
    if (!res.ok) {
      elProcTbody.innerHTML = '';
      const tr = document.createElement('tr');
      const td = document.createElement('td');
      td.colSpan = 6;
      td.style.color = 'var(--err)';
      td.textContent = 'proc_list denied: ' + errnoLabel(res.errno);
      tr.appendChild(td);
      elProcTbody.appendChild(tr);
      syncIpcAndCounters();
      return;
    }

    const activeCount = res.procs.filter((p) => p.state !== 'terminated').length;
    elProcCount.textContent = String(activeCount);
    const frag = document.createDocumentFragment();

    for (const p of res.procs) {
      const tr = document.createElement('tr');
      if (p.state === 'terminated') tr.className = 'is-terminated';

      const tdPid = document.createElement('td');
      tdPid.className = 'proc-pid';
      tdPid.textContent = String(p.pid);

      const tdName = document.createElement('td');
      tdName.className = 'proc-name-cell';
      const nEl = document.createElement('div');
      nEl.className = 'proc-name';
      nEl.textContent = p.name;
      const iEl = document.createElement('div');
      iEl.className = 'proc-intent';
      iEl.textContent = p.intent;
      tdName.append(nEl, iEl);

      const tdState = document.createElement('td');
      const sp = document.createElement('span');
      sp.className = 'state-pill state-' + p.state;
      sp.textContent = p.state === 'running' ? 'RUN' : p.state === 'paused' ? 'PAUSE' : 'TERM';
      tdState.appendChild(sp);

      const tdLane = document.createElement('td');
      const sel = document.createElement('select');
      sel.className = 'select-xs';
      sel.disabled = p.state === 'terminated';
      sel.setAttribute('aria-label', 'Route process ' + p.pid);
      for (const l of LANES) {
        const opt = document.createElement('option');
        opt.value = String(l.id);
        opt.textContent = l.name;
        if (l.id === p.laneId) opt.selected = true;
        sel.appendChild(opt);
      }
      sel.addEventListener('change', () => {
        const r = kernel.procRoute(p.pid, Number(sel.value));
        syncIpcAndCounters();
        if (!r.ok) {
          showToast('proc_route(' + p.pid + ') -> ' + errnoLabel(r.errno), 'err');
        } else {
          showToast('Routed PID ' + p.pid + ' (' + p.name + ') -> ' + LANES[Number(sel.value)].name, 'ok');
          const app = state.ephemeralApps.find((a) => a.pid === p.pid);
          if (app) {
            app.laneId = Number(sel.value);
            saveSnapshot(true);
            renderEphemeralApps();
          }
        }
        renderProcTable();
      });
      tdLane.appendChild(sel);

      const tdCaps = document.createElement('td');
      const chips = document.createElement('span');
      chips.className = 'cap-chips';
      for (const c of CAP_DEFS) {
        if (p.caps & c.bit) {
          const ch = document.createElement('span');
          ch.className = 'cap-chip';
          ch.textContent = c.short;
          ch.title = c.full;
          chips.appendChild(ch);
        }
      }
      tdCaps.appendChild(chips);

      const tdCtrl = document.createElement('td');
      const grp = document.createElement('div');
      grp.className = 'proc-ctrl-group';
      if (p.state !== 'terminated') {
        const btnToggle = document.createElement('button');
        btnToggle.type = 'button';
        btnToggle.className = 'btn-xs';
        btnToggle.textContent = p.state === 'paused' ? 'Resume' : 'Pause';
        btnToggle.addEventListener('click', () => {
          const sig = p.state === 'paused' ? 2 : 1;
          const r = kernel.procSignal(p.pid, sig);
          syncIpcAndCounters();
          if (!r.ok) showToast('proc_signal -> ' + errnoLabel(r.errno), 'err');
          renderProcTable();
        });

        const btnKill = document.createElement('button');
        btnKill.type = 'button';
        btnKill.className = 'btn-xs btn-danger';
        btnKill.textContent = 'Kill';
        btnKill.addEventListener('click', () => {
          const r = kernel.procSignal(p.pid, 9);
          syncIpcAndCounters();
          if (!r.ok) {
            showToast('kill PID ' + p.pid + ' -> ' + errnoLabel(r.errno), 'err');
          } else {
            removeEphemeralAppByPid(p.pid, false);
            showToast('Killed PID ' + p.pid + ' (' + p.name + ')', 'info');
          }
          renderProcTable();
          if (state.activeDir === '/proc') renderVfsList();
        });
        grp.append(btnToggle, btnKill);
      } else {
        const dead = document.createElement('span');
        dead.style.color = 'var(--ink-muted)';
        dead.textContent = '—';
        grp.appendChild(dead);
      }
      tdCtrl.appendChild(grp);

      tr.append(tdPid, tdName, tdState, tdLane, tdCaps, tdCtrl);
      frag.appendChild(tr);
    }

    elProcTbody.replaceChildren(frag);
    syncIpcAndCounters();
  }

  // =========================================================================
  // SURFACE 3: OS SHELL TERMINAL (tty0)
  // =========================================================================
  function shellPrint(text, cls = 'shell-ok') {
    const div = document.createElement('div');
    div.className = 'shell-line ' + cls;
    div.textContent = text;
    elShellOutput.appendChild(div);
    while (elShellOutput.childNodes.length > 260) {
      elShellOutput.removeChild(elShellOutput.firstChild);
    }
    elShellOutput.scrollTop = elShellOutput.scrollHeight;
  }

  async function executeShellCommand(raw) {
    const line = String(raw || '').trim();
    if (!line) return '';

    state.shellHistory.push(line);
    if (state.shellHistory.length > 60) state.shellHistory.shift();
    state.shellHistIdx = state.shellHistory.length;
    shellPrint(elShellPrompt.textContent + ' ' + line, 'shell-cmd');

    const tokens = line.match(/(?:[^\s"]+|"[^"]*")+/g) || [];
    const cmd = (tokens[0] || '').toLowerCase();
    const args = tokens.slice(1).map((t) => t.replace(/^"|"$/g, ''));
    let outputText = '';

    if (cmd === 'help') {
      outputText = [
        'SimplexOS Kernel Shell — Direct wasm32 Syscall Interface',
        '  ls [path]                 vfs_list (/fs, /proc, /sys, /intent, /apps, /artifacts)',
        '  cat <path>                vfs_read (supports /sys/caps, /proc/<pid>, /artifacts/<name>)',
        '  write <path> <text...>    vfs_write (requires CAP_WRITE; fails EACCES if revoked)',
        '  ps                        proc_list (active & terminated processes across estate)',
        '  spawn <name> [lane] [..]  proc_spawn (lanes: local-wasm, homelab-reef, cloud-frontier, advin-miami, studio)',
        '  route <pid> <lane>        proc_route (requires CAP_NET for remote lanes)',
        '  pause|resume|kill <pid>   proc_signal (SIGSTOP / SIGCONT / SIGKILL)',
        '  caps                      List all minted capability tokens',
        '  grant <cap|all>           cap_grant on shell token (read|write|spawn|net|ui|all)',
        '  revoke <cap>              cap_revoke on shell token -> triggers real EACCES (-13)',
        '  bench [N]                 Run N real WASM kernel syscalls (default 100000)',
        '  ipc                       Inspect kernel IPC ring-buffer events',
        '  snapshot | reset | clear  Persist snapshot, time-travel reset, or clear screen',
      ].join('\n');
      shellPrint(outputText, 'shell-ok');
    } else if (cmd === 'clear') {
      elShellOutput.replaceChildren();
      return '';
    } else if (cmd === 'ls') {
      const target = args[0] || '/';
      if (target === '/artifacts') {
        outputText = state.artifacts.length
          ? state.artifacts.map((a) => 'live  ' + String(a.size || 0).padStart(7) + '  /artifacts/' + a.name).join('\n')
          : '(no live artifacts loaded)';
        shellPrint(outputText, 'shell-ok');
      } else {
        const r = kernel.vfsList(target);
        if (!r.ok) {
          outputText = 'ls: ' + target + ': ' + errnoLabel(r.errno);
          shellPrint(outputText, 'shell-err');
        } else {
          outputText = r.entries.map((e) => {
            if (target === '/proc') {
              return 'pid=' + e.name.padEnd(4) + '  ' + String(e.mode).padEnd(18) + '  ' + formatBytes(e.size).padStart(8) + '  [' + capsShortString(e.caps) + ']';
            }
            return e.kind.padEnd(6) + ' ' + e.mode.padEnd(3) + ' ' + String(e.size).padStart(6) + '  ' + e.path;
          }).join('\n') || '(empty)';
          shellPrint(outputText, 'shell-ok');
        }
      }
    } else if (cmd === 'cat') {
      const target = args[0];
      if (!target) {
        outputText = 'usage: cat <path>';
        shellPrint(outputText, 'shell-err');
      } else if (target.startsWith('/artifacts/')) {
        const name = target.slice('/artifacts/'.length);
        const r = await readLiveArtifact(name);
        outputText = r.content;
        shellPrint(r.content.slice(0, 2400) + (r.content.length > 2400 ? '\n... [truncated in tty0; open in Namespace Explorer for full view]' : ''), r.ok ? 'shell-ok' : 'shell-err');
      } else {
        const r = kernel.vfsRead(target);
        if (!r.ok) {
          outputText = 'cat: ' + target + ': ' + errnoLabel(r.errno);
          shellPrint(outputText, 'shell-err');
        } else {
          outputText = r.content;
          shellPrint(r.content.trimEnd(), 'shell-ok');
        }
      }
    } else if (cmd === 'write') {
      const target = args[0];
      const body = args.slice(1).join(' ');
      if (!target || !body) {
        outputText = 'usage: write /fs/file.txt <content>';
        shellPrint(outputText, 'shell-err');
      } else {
        const r = kernel.vfsWrite(target, body);
        if (!r.ok) {
          outputText = 'write: ' + target + ': ' + errnoLabel(r.errno);
          shellPrint(outputText, 'shell-err');
        } else {
          state.customFiles[target] = body;
          saveSnapshot(true);
          renderVfsList();
          outputText = 'wrote ' + r.bytes + ' bytes to ' + target;
          shellPrint(outputText, 'shell-good');
        }
      }
    } else if (cmd === 'ps') {
      const r = kernel.procList();
      if (!r.ok) {
        outputText = 'ps: ' + errnoLabel(r.errno);
        shellPrint(outputText, 'shell-err');
      } else {
        const hdr = 'PID  STATE       LANE             CAPS       NAME              INTENT';
        const rows = r.procs.map((p) =>
          String(p.pid).padEnd(4) + ' ' +
          p.state.padEnd(11) + ' ' +
          p.lane.padEnd(16) + ' ' +
          capsShortString(p.caps).padEnd(10) + ' ' +
          p.name.padEnd(17) + ' ' +
          p.intent
        );
        outputText = [hdr, ...rows].join('\n');
        shellPrint(outputText, 'shell-ok');
      }
    } else if (cmd === 'spawn') {
      const name = args[0];
      const laneNameArg = (args[1] || 'local-wasm').toLowerCase();
      const laneId = LANE_BY_NAME.has(laneNameArg) ? LANE_BY_NAME.get(laneNameArg) : 0;
      const intent = args.slice(LANE_BY_NAME.has(laneNameArg) ? 2 : 1).join(' ') || name;
      if (!name) {
        outputText = 'usage: spawn <name> [local-wasm|homelab-reef|cloud-frontier|advin-miami|studio] [intent]';
        shellPrint(outputText, 'shell-err');
      } else {
        const r = kernel.procSpawn(name, laneId, CAP_READ | CAP_WRITE | CAP_UI_MODIFY, intent);
        if (!r.ok) {
          outputText = 'spawn: ' + errnoLabel(r.errno);
          shellPrint(outputText, 'shell-err');
        } else {
          outputText = 'spawned PID ' + r.pid + ' (' + name + ') on ' + LANES[laneId].name;
          shellPrint(outputText, 'shell-good');
          renderProcTable();
          if (state.activeDir === '/proc' || state.activeDir === '/intent') renderVfsList();
        }
      }
    } else if (cmd === 'route') {
      const pid = Number(args[0]);
      const laneId = LANE_BY_NAME.get((args[1] || '').toLowerCase());
      if (!pid || laneId === undefined) {
        outputText = 'usage: route <pid> <local-wasm|homelab-reef|cloud-frontier|advin-miami|studio>';
        shellPrint(outputText, 'shell-err');
      } else {
        const r = kernel.procRoute(pid, laneId);
        outputText = r.ok ? ('routed PID ' + pid + ' -> ' + LANES[laneId].name) : ('route: ' + errnoLabel(r.errno));
        shellPrint(outputText, r.ok ? 'shell-good' : 'shell-err');
        renderProcTable();
      }
    } else if (cmd === 'pause' || cmd === 'resume' || cmd === 'kill') {
      const pid = Number(args[0]);
      if (!pid) {
        outputText = 'usage: ' + cmd + ' <pid>';
        shellPrint(outputText, 'shell-err');
      } else {
        const sig = cmd === 'pause' ? 1 : cmd === 'resume' ? 2 : 9;
        const r = kernel.procSignal(pid, sig);
        if (!r.ok) {
          outputText = cmd + ' ' + pid + ': ' + errnoLabel(r.errno);
          shellPrint(outputText, 'shell-err');
        } else {
          if (sig === 9) removeEphemeralAppByPid(pid, false);
          outputText = 'sent signal ' + cmd.toUpperCase() + ' to PID ' + pid;
          shellPrint(outputText, 'shell-good');
          renderProcTable();
        }
      }
    } else if (cmd === 'caps') {
      const r = kernel.vfsRead('/sys/caps');
      outputText = r.ok ? r.content.trimEnd() : ('caps: ' + errnoLabel(r.errno));
      shellPrint(outputText, r.ok ? 'shell-ok' : 'shell-err');
    } else if (cmd === 'grant' || cmd === 'revoke') {
      const mask = parseCapArg(args[0]);
      if (!mask) {
        outputText = 'usage: ' + cmd + ' <read|write|spawn|net|ui|all>';
        shellPrint(outputText, 'shell-err');
      } else {
        const nextMask = cmd === 'grant' ? kernel.capGrant(mask) : kernel.capRevoke(mask);
        outputText = 'shell token #' + kernel.shellToken + ' caps -> [' + capsFullList(nextMask) + ']';
        shellPrint(outputText, cmd === 'grant' ? 'shell-good' : 'shell-err');
        syncHud();
        saveSnapshot(true);
        renderProcTable();
        refreshCapabilityInspectorApps();
      }
    } else if (cmd === 'bench') {
      const n = Math.min(2000000, Math.max(1000, Number(args[0]) || 100000));
      const b = runKernelBenchmark(n);
      if (!b.ok) {
        outputText = 'bench: ' + errnoLabel(b.errno);
        shellPrint(outputText, 'shell-err');
      } else {
        outputText =
          'bench_syscalls(' + b.iterations.toLocaleString() + '): ' + b.elapsedMs.toFixed(2) + ' ms -> ' +
          b.perSec.toLocaleString() + ' syscalls/sec (checksum=' + b.checksum + ')\n' +
          'JS<->WASM ABI (' + b.abiN.toLocaleString() + ' cap_check): ' + b.abiMs.toFixed(2) + ' ms -> ' +
          b.abiPerSec.toLocaleString() + ' calls/sec';
        shellPrint(outputText, 'shell-good');
      }
    } else if (cmd === 'ipc') {
      syncIpcAndCounters();
      outputText = state.ipcEvents.slice(-15).map((e) => '#' + e.seq + ' [' + e.kindName + '] pid=' + e.srcPid + ' ' + e.msg).join('\n');
      shellPrint(outputText || '(no events)', 'shell-ok');
    } else if (cmd === 'snapshot') {
      saveSnapshot(false);
      outputText = 'snapshot saved';
      shellPrint(outputText, 'shell-good');
    } else if (cmd === 'reset') {
      timeTravelReset();
      return 'reset';
    } else {
      outputText = 'unknown command: ' + cmd + ' (type "help")';
      shellPrint(outputText, 'shell-err');
    }

    syncHud();
    syncIpcAndCounters();
    return outputText;
  }

  // =========================================================================
  // SURFACE 4: TELEMETRY & BENCHMARK ENGINE
  // =========================================================================
  function runKernelBenchmark(iterations = 100000) {
    const b = kernel.benchSyscalls(iterations);
    syncIpcAndCounters();
    if (!b.ok) {
      showToast('bench_syscalls -> ' + errnoLabel(b.errno), 'err');
      return b;
    }
    state.lastBench = b;
    const rateLabel = b.perSec >= 1e6 ? (b.perSec / 1e6).toFixed(2) + 'M/s' : Math.round(b.perSec / 1e3) + 'K/s';
    elKpiBenchRate.textContent = rateLabel;
    elKpiBenchMs.textContent = b.elapsedMs.toFixed(2) + ' ms · ' + (iterations / 1000) + 'k';
    showToast('100k WASM syscalls in ' + b.elapsedMs.toFixed(2) + ' ms (' + b.perSec.toLocaleString() + ' syscalls/sec)', 'ok');
    renderProcTable();
    return b;
  }

  function startFrameLoop() {
    let lastTs = performance.now();
    let lastUiUpdate = lastTs;
    const ctx = elFrameCanvas.getContext('2d');

    function frame(now) {
      const dt = Math.min(100, Math.max(0.5, now - lastTs));
      lastTs = now;
      state.frameTimes.push(dt);
      if (state.frameTimes.length > 90) state.frameTimes.shift();

      if (now - lastUiUpdate >= 250) {
        lastUiUpdate = now;
        kernel.tick(250);
        const samples = state.frameTimes;
        const avg = samples.reduce((a, b) => a + b, 0) / Math.max(1, samples.length);
        const sorted = samples.slice().sort((a, b) => a - b);
        const p95 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))] || avg;
        state.avgFrameMs = avg;
        state.p95FrameMs = p95;
        state.fps = Math.min(120, Math.round(1000 / Math.max(avg, 1)));

        elKpiFps.textContent = state.fps + ' fps';
        elKpiFramems.textContent = avg.toFixed(1) + ' ms avg';
        elSparklineP95.textContent = 'p95: ' + p95.toFixed(1) + ' ms';
        drawSparkline(ctx, samples);
        syncIpcAndCounters();
      }
      requestAnimationFrame(frame);
    }
    requestAnimationFrame(frame);
  }

  function drawSparkline(ctx, samples) {
    if (!ctx) return;
    const w = elFrameCanvas.width;
    const h = elFrameCanvas.height;
    ctx.clearRect(0, 0, w, h);

    // 16.67ms budget line
    const budgetY = h - Math.min(h - 6, (16.67 / 34) * h);
    ctx.strokeStyle = 'rgba(94, 168, 255, 0.28)';
    ctx.setLineDash([3, 3]);
    ctx.beginPath();
    ctx.moveTo(0, budgetY);
    ctx.lineTo(w, budgetY);
    ctx.stroke();
    ctx.setLineDash([]);

    if (samples.length < 2) return;
    const step = w / (samples.length - 1);
    ctx.beginPath();
    for (let i = 0; i < samples.length; i++) {
      const x = i * step;
      const y = h - Math.min(h - 3, (samples[i] / 34) * h);
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.strokeStyle = '#3dd68c';
    ctx.lineWidth = 1.6;
    ctx.stroke();
  }

  // =========================================================================
  // SURFACE 5: EPHEMERAL INTENT APP SYNTHESIZER & WINDOW MANAGER
  // =========================================================================
  function classifyIntent(rawIntent) {
    const low = rawIntent.toLowerCase();
    if (low.includes('telemetry') || low.includes('compute') || low.includes('perf') || low.includes('estate')) {
      return { template: 'compute-telemetry', title: 'Compute Telemetry', defaultCaps: CAP_READ | CAP_NET | CAP_UI_MODIFY };
    }
    if (low.includes('diff') || low.includes('artifact') || low.includes('blog')) {
      return { template: 'artifact-diff', title: 'Artifact Diff', defaultCaps: CAP_READ | CAP_NET | CAP_UI_MODIFY };
    }
    if (low.includes('cap') || low.includes('security') || low.includes('eacces') || low.includes('permission')) {
      return { template: 'capability-inspector', title: 'Capability Inspector', defaultCaps: CAP_READ | CAP_WRITE | CAP_SPAWN | CAP_UI_MODIFY };
    }
    if (low.includes('scratch') || low.includes('note') || low.includes('pad') || low.includes('markdown')) {
      return { template: 'scratchpad', title: 'Scratchpad', defaultCaps: CAP_READ | CAP_WRITE | CAP_UI_MODIFY };
    }
    const clean = rawIntent.trim().slice(0, 28) || 'Ephemeral App';
    return { template: 'custom-synth', title: clean, defaultCaps: CAP_READ | CAP_WRITE | CAP_UI_MODIFY };
  }

  function synthesizeIntentApp(intentText, opts = {}) {
    const raw = String(intentText || '').trim();
    if (!raw) return null;
    const spec = classifyIntent(raw);
    const laneId = opts.laneId !== undefined ? Number(opts.laneId) : state.activeLane;
    const caps = opts.caps !== undefined ? Number(opts.caps) : spec.defaultCaps;
    const procName = spec.template.slice(0, 24);

    const spawned = kernel.procSpawn(procName, laneId, caps, raw);
    syncIpcAndCounters();
    if (!spawned.ok) {
      showToast('Intent spawn denied: ' + errnoLabel(spawned.errno), 'err');
      return null;
    }

    const pid = spawned.pid;
    const vfsPath = opts.vfsPath || (spec.template === 'scratchpad' ? ('/fs/scratch-' + pid + '.md') : ('/intent/app-' + pid + '.txt'));
    const initialText = opts.initialContent || (
      spec.template === 'scratchpad'
        ? ('# Scratchpad (PID ' + pid + ')\n\nBacked by real kernel.wasm vfs_write -> ' + vfsPath + '\n')
        : ('intent=' + raw + '\npid=' + pid + '\ntemplate=' + spec.template + '\nlane=' + LANES[laneId].name + '\ncaps=' + capsFullList(caps) + '\n')
    );

    // Try writing descriptor if shell currently has CAP_WRITE (don't fail spawn if write revoked)
    const wr = kernel.vfsWrite(vfsPath, initialText);
    if (wr.ok && !opts.restoring) {
      state.customFiles[vfsPath] = initialText;
    }

    const offsetIdx = state.ephemeralApps.length % 5;
    const app = {
      id: 'app-' + pid,
      pid,
      template: spec.template,
      title: opts.title || spec.title,
      intent: raw,
      laneId,
      caps,
      vfsPath,
      x: opts.x !== undefined ? opts.x : Math.max(24, window.innerWidth - 532 - offsetIdx * 28),
      y: opts.y !== undefined ? opts.y : (24 + offsetIdx * 34),
      z: ++state.nextAppZ,
      data: opts.data || {},
    };
    state.ephemeralApps.push(app);
    state.focusedAppId = app.id;

    // On Fold/Mobile automatically surface the Ephemeral Apps pane so the user sees it immediately!
    const vw = window.innerWidth;
    if (vw < 700 && !opts.restoring) {
      state.mobileSurface = 'apps';
    } else if (vw >= 700 && vw < 1024 && !opts.restoring) {
      state.foldRight = 'apps';
    }

    renderEphemeralApps();
    renderProcTable();
    if (state.activeDir === '/intent' || state.activeDir === '/fs' || state.activeDir === '/proc') renderVfsList();
    syncHud();
    if (!opts.restoring) {
      saveSnapshot(true);
      showToast('Synthesized "' + app.title + '" (PID ' + pid + ' · ' + LANES[laneId].name + ')', 'ok');
    }
    return app;
  }

  function removeEphemeralAppByPid(pid, sendSignal = true) {
    const idx = state.ephemeralApps.findIndex((a) => a.pid === pid);
    if (idx === -1) return;
    if (sendSignal) {
      kernel.procSignal(pid, 9);
    }
    state.ephemeralApps.splice(idx, 1);
    renderEphemeralApps();
    renderProcTable();
    saveSnapshot(true);
  }

  function renderEphemeralApps() {
    elAppsCount.textContent = String(state.ephemeralApps.length);
    elMobileAppsBadge.textContent = String(state.ephemeralApps.length);

    // Subbar pills
    const tabFrag = document.createDocumentFragment();
    for (const app of state.ephemeralApps) {
      const pill = document.createElement('div');
      pill.className = 'app-tab-pill';
      const label = document.createElement('span');
      label.textContent = 'p' + app.pid + ' · ' + app.title;
      label.addEventListener('click', () => {
        app.z = ++state.nextAppZ;
        state.focusedAppId = app.id;
        if (window.innerWidth < 700) state.mobileSurface = 'apps';
        else if (window.innerWidth < 1024) state.foldRight = 'apps';
        syncHud();
        renderEphemeralApps();
      });
      const closeBtn = document.createElement('button');
      closeBtn.type = 'button';
      closeBtn.className = 'tab-close';
      closeBtn.textContent = '×';
      closeBtn.title = 'Kill PID ' + app.pid;
      closeBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        removeEphemeralAppByPid(app.pid, true);
      });
      pill.append(label, closeBtn);
      tabFrag.appendChild(pill);
    }
    elSubbarAppTabs.replaceChildren(tabFrag);

    // Render windows into Desktop Floating Layer AND Fold/Mobile Apps Stage
    elFloatingLayer.replaceChildren();
    elAppsStage.replaceChildren();

    if (state.ephemeralApps.length === 0) {
      elAppsStage.appendChild(elAppsEmpty);
      elAppsEmpty.hidden = false;
      return;
    }

    const isDesktop = window.innerWidth >= 1024 && !window.matchMedia('(horizontal-viewport-segments: 2)').matches;
    for (const app of state.ephemeralApps) {
      const win = buildEphemeralWindowEl(app, isDesktop);
      if (isDesktop) {
        elFloatingLayer.appendChild(win);
      } else {
        elAppsStage.appendChild(win);
      }
    }
  }

  function buildEphemeralWindowEl(app, floating) {
    const win = document.createElement('article');
    win.className = 'ephemeral-window' + (state.focusedAppId === app.id ? ' is-focused' : '');
    win.dataset.appId = app.id;
    win.dataset.appPid = String(app.pid);
    if (floating) {
      const maxX = Math.max(12, window.innerWidth - 520);
      const maxY = Math.max(12, window.innerHeight - 380);
      const cx = Math.min(Math.max(12, app.x), maxX);
      const cy = Math.min(Math.max(12, app.y), maxY);
      win.style.left = cx + 'px';
      win.style.top = cy + 'px';
      win.style.zIndex = String(app.z);
    }

    const head = document.createElement('header');
    head.className = 'eph-head';
    const titleWrap = document.createElement('div');
    titleWrap.className = 'eph-title-wrap';
    const pidBadge = document.createElement('span');
    pidBadge.className = 'eph-pid';
    pidBadge.textContent = 'PID ' + app.pid;
    const titleEl = document.createElement('span');
    titleEl.className = 'eph-title';
    titleEl.textContent = app.title;
    titleWrap.append(pidBadge, titleEl);

    const actions = document.createElement('div');
    actions.className = 'surface-actions';
    const laneTag = document.createElement('span');
    laneTag.className = 'vfs-meta';
    laneTag.textContent = LANES[app.laneId]?.name || 'local-wasm';
    const btnClose = document.createElement('button');
    btnClose.type = 'button';
    btnClose.className = 'btn-xs btn-danger';
    btnClose.textContent = 'Kill ×';
    btnClose.addEventListener('click', () => removeEphemeralAppByPid(app.pid, true));
    actions.append(laneTag, btnClose);
    head.append(titleWrap, actions);

    // Drag support on Desktop
    if (floating) {
      win.addEventListener('pointerdown', () => {
        app.z = ++state.nextAppZ;
        state.focusedAppId = app.id;
        win.style.zIndex = String(app.z);
      });
      head.addEventListener('pointerdown', (e) => {
        if (e.target.closest('button')) return;
        const startX = e.clientX;
        const startY = e.clientY;
        const origX = app.x;
        const origY = app.y;
        head.setPointerCapture(e.pointerId);
        const onMove = (ev) => {
          const maxX = Math.max(12, window.innerWidth - win.offsetWidth - 12);
          const maxY = Math.max(12, window.innerHeight - 160);
          app.x = Math.min(maxX, Math.max(12, origX + (ev.clientX - startX)));
          app.y = Math.min(maxY, Math.max(8, origY + (ev.clientY - startY)));
          win.style.left = app.x + 'px';
          win.style.top = app.y + 'px';
        };
        const onUp = () => {
          head.removeEventListener('pointermove', onMove);
          head.removeEventListener('pointerup', onUp);
          saveSnapshot(true);
        };
        head.addEventListener('pointermove', onMove);
        head.addEventListener('pointerup', onUp);
      });
    }

    const body = document.createElement('div');
    body.className = 'eph-body';

    const meta = document.createElement('div');
    meta.className = 'eph-meta-bar';
    meta.textContent = 'caps=[' + capsShortString(app.caps) + '] · vfs=' + app.vfsPath;
    body.appendChild(meta);

    if (app.template === 'compute-telemetry') {
      buildTelemetryAppBody(body, app);
    } else if (app.template === 'artifact-diff') {
      buildArtifactDiffAppBody(body, app);
    } else if (app.template === 'capability-inspector') {
      buildCapabilityInspectorBody(body, app);
    } else if (app.template === 'scratchpad') {
      buildScratchpadAppBody(body, app);
    } else {
      buildCustomSynthAppBody(body, app);
    }

    win.append(head, body);
    return win;
  }

  function buildTelemetryAppBody(body) {
    const estate = kernel.vfsRead('/sys/estate');
    const kern = kernel.vfsRead('/sys/kernel');
    const pre1 = document.createElement('pre');
    pre1.className = 'diff-pre';
    pre1.textContent = (estate.ok ? estate.content : errnoLabel(estate.errno)) + '\n--- /sys/kernel ---\n' + (kern.ok ? kern.content : errnoLabel(kern.errno));

    const row = document.createElement('div');
    row.className = 'proc-ctrl-group';
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'btn-xs btn-accent';
    btn.textContent = 'Run 100k Kernel Syscalls';
    btn.addEventListener('click', () => {
      const b = runKernelBenchmark(100000);
      if (b.ok) {
        const k2 = kernel.vfsRead('/sys/kernel');
        pre1.textContent = (estate.ok ? estate.content : '') + '\n--- BENCHMARK ---\n' +
          '100,000 syscalls: ' + b.elapsedMs.toFixed(2) + ' ms (' + b.perSec.toLocaleString() + ' syscalls/sec)\n' +
          '\n--- /sys/kernel ---\n' + (k2.ok ? k2.content : '');
      }
    });
    row.appendChild(btn);
    body.append(pre1, row);
  }

  function buildArtifactDiffAppBody(body) {
    const ctrl = document.createElement('div');
    ctrl.className = 'proc-ctrl-group';
    const selA = document.createElement('select');
    selA.className = 'select-xs';
    const selB = document.createElement('select');
    selB.className = 'select-xs';

    const sources = [
      { key: 'vfs:/fs/notes.md', label: '/fs/notes.md' },
      { key: 'vfs:/fs/readme.txt', label: '/fs/readme.txt' },
      { key: 'vfs:/sys/kernel', label: '/sys/kernel' },
      ...state.artifacts.map((a) => ({ key: 'art:' + a.id, label: '/artifacts/' + a.name })),
    ];
    for (const s of sources) {
      const o1 = document.createElement('option');
      o1.value = s.key;
      o1.textContent = s.label;
      const o2 = o1.cloneNode(true);
      selA.appendChild(o1);
      selB.appendChild(o2);
    }
    if (sources.length > 3) selA.selectedIndex = 3;
    if (sources.length > 1) selB.selectedIndex = 0;

    const btnCmp = document.createElement('button');
    btnCmp.type = 'button';
    btnCmp.className = 'btn-xs btn-accent';
    btnCmp.textContent = 'Compare';
    ctrl.append(selA, selB, btnCmp);

    const out = document.createElement('pre');
    out.className = 'diff-pre';
    out.textContent = 'Select two sources to inspect live diff…';

    async function loadKey(k) {
      if (k.startsWith('art:')) {
        const r = await readLiveArtifact(k.slice(4));
        return r.content;
      }
      const r = kernel.vfsRead(k.slice(4));
      return r.ok ? r.content : errnoLabel(r.errno);
    }

    async function runDiff() {
      const [a, b] = await Promise.all([loadKey(selA.value), loadKey(selB.value)]);
      const la = a.split('\n').slice(0, 24);
      const lb = b.split('\n').slice(0, 24);
      const lines = ['--- A: ' + selA.options[selA.selectedIndex].text + ' (' + a.length + ' B)', '+++ B: ' + selB.options[selB.selectedIndex].text + ' (' + b.length + ' B)'];
      const maxL = Math.max(la.length, lb.length);
      for (let i = 0; i < maxL; i++) {
        if (la[i] === lb[i]) lines.push('  ' + (la[i] || ''));
        else {
          if (la[i] !== undefined) lines.push('- ' + la[i]);
          if (lb[i] !== undefined) lines.push('+ ' + lb[i]);
        }
      }
      out.textContent = lines.join('\n');
    }

    btnCmp.addEventListener('click', runDiff);
    body.append(ctrl, out);
    runDiff();
  }

  function buildCapabilityInspectorBody(body) {
    const matrix = document.createElement('div');
    matrix.className = 'eph-card';
    matrix.dataset.capMatrix = '1';

    function renderMatrix() {
      const toks = kernel.capList();
      matrix.replaceChildren();
      for (const t of toks) {
        const row = document.createElement('div');
        row.className = 'cap-matrix-row';
        const lbl = document.createElement('span');
        lbl.textContent = 'tok#' + t.tokenId + ' (p' + t.pid + ' ' + t.label + ')';
        const btns = document.createElement('div');
        btns.className = 'proc-ctrl-group';
        for (const c of CAP_DEFS) {
          const b = document.createElement('button');
          b.type = 'button';
          const has = !t.revoked && Boolean(t.caps & c.bit);
          b.className = 'cap-toggle-btn ' + (has ? 'on' : 'off');
          b.textContent = c.short;
          b.title = c.full + ' (click to ' + (has ? 'revoke' : 'grant') + ')';
          b.addEventListener('click', () => {
            if (has) kernel.capRevoke(c.bit, t.tokenId);
            else kernel.capGrant(c.bit, t.tokenId);
            syncHud();
            syncIpcAndCounters();
            renderProcTable();
            saveSnapshot(true);
            renderMatrix();
          });
          btns.appendChild(b);
        }
        row.append(lbl, btns);
        matrix.appendChild(row);
      }
    }
    renderMatrix();

    const probeRow = document.createElement('div');
    probeRow.className = 'proc-ctrl-group';
    const btnProbe = document.createElement('button');
    btnProbe.type = 'button';
    btnProbe.className = 'btn-xs btn-danger';
    btnProbe.textContent = 'Test EACCES Write Probe';
    const probeOut = document.createElement('span');
    probeOut.className = 'tabular';
    probeOut.style.fontSize = '11px';
    probeOut.style.color = 'var(--ink-secondary)';
    btnProbe.addEventListener('click', () => {
      // Mint a read-only token and attempt vfs_write to prove real kernel EACCES(-13)
      const roTok = kernel.capMint(1, CAP_READ, 'readonly-probe');
      const r = kernel.vfsWrite('/fs/probe-denied.txt', 'unauthorized write', roTok);
      syncIpcAndCounters();
      renderMatrix();
      probeOut.textContent = r.ok ? 'unexpected ok' : ('tok#' + roTok + ' -> ' + errnoLabel(r.errno));
      probeOut.style.color = r.ok ? 'var(--ok)' : 'var(--err)';
      showToast('Capability probe tok#' + roTok + ' returned ' + errnoLabel(r.errno), 'err');
    });
    probeRow.append(btnProbe, probeOut);
    body.append(matrix, probeRow);
  }

  function refreshCapabilityInspectorApps() {
    if (state.ephemeralApps.some((a) => a.template === 'capability-inspector')) {
      renderEphemeralApps();
    }
  }

  function buildScratchpadAppBody(body, app) {
    const r = kernel.vfsRead(app.vfsPath);
    const ta = document.createElement('textarea');
    ta.className = 'eph-textarea';
    ta.value = r.ok ? r.content : (app.data.text || '');

    const row = document.createElement('div');
    row.className = 'proc-ctrl-group';
    const btnSave = document.createElement('button');
    btnSave.type = 'button';
    btnSave.className = 'btn-xs btn-accent';
    btnSave.textContent = 'Write to ' + app.vfsPath;
    const status = document.createElement('span');
    status.className = 'tabular';
    status.style.fontSize = '11px';
    status.style.color = 'var(--ink-muted)';

    btnSave.addEventListener('click', () => {
      const w = kernel.vfsWrite(app.vfsPath, ta.value);
      syncIpcAndCounters();
      if (!w.ok) {
        status.textContent = errnoLabel(w.errno);
        status.style.color = 'var(--err)';
        showToast('Scratchpad write -> ' + errnoLabel(w.errno), 'err');
      } else {
        app.data.text = ta.value;
        state.customFiles[app.vfsPath] = ta.value;
        saveSnapshot(true);
        status.textContent = 'saved ' + w.bytes + ' B';
        status.style.color = 'var(--ok)';
        if (state.activeDir === '/fs') renderVfsList();
      }
    });
    row.append(btnSave, status);
    body.append(ta, row);
  }

  function buildCustomSynthAppBody(body, app) {
    const card = document.createElement('div');
    card.className = 'eph-card';
    card.textContent = 'Synthesized micro-app for intent: "' + app.intent + '"';

    const r = kernel.vfsRead(app.vfsPath);
    const ta = document.createElement('textarea');
    ta.className = 'eph-textarea';
    ta.value = r.ok ? r.content : ('intent=' + app.intent + '\n');

    const row = document.createElement('div');
    row.className = 'proc-ctrl-group';
    const btnSave = document.createElement('button');
    btnSave.type = 'button';
    btnSave.className = 'btn-xs btn-accent';
    btnSave.textContent = 'Commit State (vfs_write)';
    btnSave.addEventListener('click', () => {
      const w = kernel.vfsWrite(app.vfsPath, ta.value);
      syncIpcAndCounters();
      if (!w.ok) showToast(errnoLabel(w.errno), 'err');
      else {
        state.customFiles[app.vfsPath] = ta.value;
        saveSnapshot(true);
        showToast('Committed ' + w.bytes + ' B to ' + app.vfsPath, 'ok');
      }
    });
    row.appendChild(btnSave);
    body.append(card, ta, row);
  }

  // =========================================================================
  // PALETTE & GLOBAL EVENTS
  // =========================================================================
  function openPalette() {
    elPaletteBackdrop.hidden = false;
    elIntentLane.value = String(state.activeLane);
    elIntentInput.value = '';
    setTimeout(() => elIntentInput.focus(), 10);
  }

  function closePalette() {
    elPaletteBackdrop.hidden = true;
  }

  function getSelectedPaletteCaps() {
    let mask = 0;
    elPaletteBackdrop.querySelectorAll('.palette-caps input[type="checkbox"]').forEach((cb) => {
      if (cb.checked) mask |= Number(cb.value);
    });
    return mask || (CAP_READ | CAP_UI_MODIFY);
  }

  function timeTravelReset() {
    try { localStorage.removeItem(STORAGE_KEY); } catch (_) {}
    kernel.reset();
    state.customFiles = {};
    state.ephemeralApps = [];
    state.ipcEvents = [];
    state.lastIpcSeq = 0;
    state.activeDir = '/fs';
    state.activeFile = '/fs/readme.txt';
    state.activeLane = 0;
    state.maximizedSurface = null;
    elCompositor.classList.remove('has-maximized');
    document.querySelectorAll('.os-surface').forEach((s) => s.classList.remove('is-maximized'));

    syncHud();
    renderVfsList();
    openVfsFile('/fs/readme.txt', false);
    renderProcTable();
    renderEphemeralApps();
    syncIpcAndCounters();
    shellPrint('--- Time-Travel Reset: clean kernel.wasm state restored ---', 'shell-good');
    showToast('Time-travel reset complete (clean kernel boot)', 'ok');
  }

  function bindEvents() {
    $('btn-cmdk').addEventListener('click', openPalette);
    $('btn-apps-new').addEventListener('click', openPalette);
    $('btn-palette-close').addEventListener('click', closePalette);
    elPaletteBackdrop.addEventListener('click', (e) => {
      if (e.target === elPaletteBackdrop) closePalette();
    });

    $('intent-form').addEventListener('submit', (e) => {
      e.preventDefault();
      const q = elIntentInput.value.trim();
      if (!q) return;
      synthesizeIntentApp(q, { laneId: Number(elIntentLane.value), caps: getSelectedPaletteCaps() });
      closePalette();
    });

    document.querySelectorAll('[data-preset]').forEach((btn) => {
      btn.addEventListener('click', () => {
        synthesizeIntentApp(btn.dataset.preset, { laneId: Number(elIntentLane.value) });
        closePalette();
      });
    });

    document.querySelectorAll('[data-quick-intent]').forEach((btn) => {
      btn.addEventListener('click', () => synthesizeIntentApp(btn.dataset.quickIntent));
    });

    elBtnCapsBadge.addEventListener('click', () => {
      const existing = state.ephemeralApps.find((a) => a.template === 'capability-inspector');
      if (existing) {
        existing.z = ++state.nextAppZ;
        state.focusedAppId = existing.id;
        renderEphemeralApps();
      } else {
        synthesizeIntentApp('capability inspector');
      }
    });

    $('btn-snapshot').addEventListener('click', () => saveSnapshot(false));
    $('btn-reset').addEventListener('click', timeTravelReset);

    document.querySelectorAll('.lane-chip').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.activeLane = Number(btn.dataset.estateLane);
        syncHud();
        saveSnapshot(true);
        showToast('Active compute estate lane: ' + LANES[state.activeLane].name, 'info');
      });
    });

    // VFS navigation
    document.querySelectorAll('.ns-tab').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.activeDir = btn.dataset.vfsDir;
        renderVfsList();
      });
    });

    $('btn-vfs-refresh').addEventListener('click', () => {
      if (state.activeDir === '/artifacts') loadArtifactsList();
      renderVfsList();
      if (!state.activeFileIsArtifact && state.activeFile) openVfsFile(state.activeFile, state.activeFileReadOnly);
    });

    elBtnVfsSave.addEventListener('click', saveActiveVfsFile);

    $('btn-vfs-new').addEventListener('click', () => {
      const fname = '/fs/note-' + String(Date.now()).slice(-4) + '.txt';
      const initial = '# New VFS file ' + fname + '\nCreated inside SimplexOS kernel.wasm\n';
      const w = kernel.vfsWrite(fname, initial);
      syncIpcAndCounters();
      if (!w.ok) {
        showToast('vfs_write(' + fname + ') -> ' + errnoLabel(w.errno), 'err');
        return;
      }
      state.customFiles[fname] = initial;
      state.activeDir = '/fs';
      saveSnapshot(true);
      openVfsFile(fname, false);
      showToast('Created ' + fname, 'ok');
    });

    // Process spawn form
    $('proc-spawn-form').addEventListener('submit', (e) => {
      e.preventDefault();
      const nameInput = $('proc-spawn-name');
      const laneSel = $('proc-spawn-lane');
      const nm = nameInput.value.trim() || ('worker-' + String(Date.now()).slice(-3));
      const laneId = Number(laneSel.value);
      const r = kernel.procSpawn(nm, laneId, CAP_READ | CAP_WRITE | CAP_NET, 'user spawned process');
      syncIpcAndCounters();
      if (!r.ok) {
        showToast('proc_spawn -> ' + errnoLabel(r.errno), 'err');
      } else {
        nameInput.value = '';
        showToast('Spawned PID ' + r.pid + ' (' + nm + ') on ' + LANES[laneId].name, 'ok');
        renderProcTable();
        if (state.activeDir === '/proc' || state.activeDir === '/intent') renderVfsList();
      }
    });

    // Shell form & history
    $('shell-form').addEventListener('submit', (e) => {
      e.preventDefault();
      const val = elShellInput.value;
      elShellInput.value = '';
      executeShellCommand(val);
    });

    elShellInput.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowUp' && state.shellHistory.length > 0) {
        e.preventDefault();
        state.shellHistIdx = Math.max(0, state.shellHistIdx - 1);
        elShellInput.value = state.shellHistory[state.shellHistIdx] || '';
      } else if (e.key === 'ArrowDown' && state.shellHistory.length > 0) {
        e.preventDefault();
        state.shellHistIdx = Math.min(state.shellHistory.length, state.shellHistIdx + 1);
        elShellInput.value = state.shellHistory[state.shellHistIdx] || '';
      }
    });

    document.querySelectorAll('[data-shell-quick]').forEach((btn) => {
      btn.addEventListener('click', () => executeShellCommand(btn.dataset.shellQuick));
    });

    $('btn-bench-100k').addEventListener('click', () => runKernelBenchmark(100000));

    // Maximize toggle
    document.querySelectorAll('[data-maximize]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const target = btn.dataset.maximize;
        if (state.maximizedSurface === target) {
          state.maximizedSurface = null;
          elCompositor.classList.remove('has-maximized');
          document.querySelectorAll('.os-surface').forEach((s) => s.classList.remove('is-maximized'));
        } else {
          state.maximizedSurface = target;
          elCompositor.classList.add('has-maximized');
          document.querySelectorAll('.os-surface').forEach((s) => {
            s.classList.toggle('is-maximized', s.dataset.surface === target);
          });
        }
      });
    });

    // Fold & Mobile surface switchers
    elFoldLeft.addEventListener('change', () => {
      state.foldLeft = elFoldLeft.value;
      syncHud();
      saveSnapshot(true);
    });
    elFoldRight.addEventListener('change', () => {
      state.foldRight = elFoldRight.value;
      syncHud();
      saveSnapshot(true);
    });
    document.querySelectorAll('[data-mobile-surface]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.mobileSurface = btn.dataset.mobileSurface;
        syncHud();
        saveSnapshot(true);
      });
    });

    window.addEventListener('resize', () => renderEphemeralApps());

    window.addEventListener('keydown', (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        if (elPaletteBackdrop.hidden) openPalette();
        else closePalette();
      } else if (e.key === 'Escape' && !elPaletteBackdrop.hidden) {
        closePalette();
      }
    });
  }

  // =========================================================================
  // BOOT SEQUENCE
  // =========================================================================
  async function boot() {
    try {
      const info = await kernel.boot();
      const totalBootMs = performance.now() - BOOT_START_MS;
      elHudKernelMeta.textContent =
        'kernel.wasm ' + (info.wasmBytes / 1024).toFixed(1) + ' KB · boot ' + info.bootMs.toFixed(1) + ' ms';
      elHudKernelDot.className = 'dot dot-ok';

      shellPrint('SimplexOS 0.1.0 — Zig 0.17.1 wasm32-freestanding microkernel booted in ' + info.bootMs.toFixed(2) + ' ms (' + info.wasmBytes.toLocaleString() + ' B)', 'shell-good');
      shellPrint('Plan 9 namespace mounted: /sys /proc /fs /intent /apps /artifacts · Type "help" for commands.', 'shell-sys');

      // Replay local-first snapshot if present
      const snap = loadSnapshotData();
      if (snap) {
        state.activeLane = snap.activeLane ?? 0;
        state.activeDir = snap.activeDir || '/fs';
        state.foldLeft = snap.foldLeft || 'vfs';
        state.foldRight = snap.foldRight || 'shell';
        state.mobileSurface = snap.mobileSurface || 'vfs';
        if (Array.isArray(snap.shellHistory)) state.shellHistory = snap.shellHistory;

        if (snap.customFiles && typeof snap.customFiles === 'object') {
          for (const [p, content] of Object.entries(snap.customFiles)) {
            const r = kernel.vfsWrite(p, String(content));
            if (r.ok) state.customFiles[p] = String(content);
          }
        }
        if (Array.isArray(snap.ephemeralApps)) {
          for (const savedApp of snap.ephemeralApps) {
            synthesizeIntentApp(savedApp.intent || savedApp.title, {
              laneId: savedApp.laneId,
              caps: savedApp.caps,
              title: savedApp.title,
              vfsPath: savedApp.vfsPath,
              x: savedApp.x,
              y: savedApp.y,
              data: savedApp.data,
              initialContent: state.customFiles[savedApp.vfsPath],
              restoring: true,
            });
          }
        }
        if (typeof snap.shellCaps === 'number' && snap.shellCaps !== CAP_ALL) {
          const toRevoke = CAP_ALL & (~snap.shellCaps);
          if (toRevoke) kernel.capRevoke(toRevoke);
        }
        shellPrint('Restored local-first snapshot (' + Object.keys(state.customFiles).length + ' VFS files, ' + state.ephemeralApps.length + ' ephemeral apps).', 'shell-sys');
      }

      bindEvents();
      syncHud();
      renderVfsList();
      if (snap && snap.activeFile && !snap.activeFile.startsWith('/artifacts/')) {
        openVfsFile(snap.activeFile, false);
      } else {
        openVfsFile('/fs/readme.txt', false);
      }
      renderProcTable();
      renderEphemeralApps();
      syncIpcAndCounters();
      startFrameLoop();
      loadArtifactsList();

      // Expose clean runtime API for diagnostics & empirical verification
      window.__SIMPLEX_OS__ = {
        booted: true,
        wasmBytes: info.wasmBytes,
        wasmBootMs: info.bootMs,
        totalBootMs,
        kernel,
        state,
        executeShellCommand,
        synthesizeIntentApp,
        runKernelBenchmark,
        saveSnapshot,
        timeTravelReset,
      };
    } catch (err) {
      elHudKernelMeta.textContent = 'KERNEL PANIC: ' + err.message;
      elHudKernelDot.className = 'dot dot-err';
      shellPrint('KERNEL PANIC: ' + err.message, 'shell-err');
      console.error('[SimplexOS] Boot failed:', err);
    }
  }

  boot();
})();
