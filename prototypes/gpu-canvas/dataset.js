// Shared deterministic 10,000-message benchmark dataset for Simplex Universal Lab
// Used verbatim by Prototype A (Zig-WASM + Hybrid DOM) and Prototype B (Retained GPU-Canvas)

export const DATASET_COUNT = 10000;

export const ROLE_USER = 0;
export const ROLE_ASSISTANT = 1;
export const ROLE_TOOL = 2;

export const KIND_TEXT = 0;
export const KIND_CODE = 1;
export const KIND_TOOL = 2;

export const FLAG_COLLAPSED = 1;
export const FLAG_STREAMING = 2;

const TOPICS = [
  'zig-wasm', 'ringbuffer', 'virtualizer', 'webgl2', 'indexeddb',
  'crdt-sync', 'scheduler', 'gpu-atlas', 'terminal-pty', 'a11y-tree',
  'frame-pacing', 'opfs-wal', 'zero-copy', 'fuzzy-rank', 'scroll-physics',
  'csp-strict'
];

const USER_TEMPLATES = [
  (n, t) => `Trace frame drops in the ${t} pipeline under 10k-row scroll pressure (pass #${n}).`,
  (n, t) => `Compare cold startup latency and heap retention for ${t} on 390x844 mobile viewport (#${n}).`,
  (n, t) => `Verify offline IndexedDB snapshot recovery after abrupt tab reload in ${t} module (#${n}).`,
  (n, t) => `Profile fuzzy search throughput across 10,000 transcript entries targeting ${t} (#${n}).`,
  (n, t) => `Audit keyboard focus traversal, ARIA roles, and clipboard selection in ${t} view (#${n}).`
];

const ASSISTANT_TEMPLATES = [
  (n, t) => `Analyzed ${t} hot path for turn #${n}. Prefix-sum offset lookup executes in O(log N) with zero per-frame array allocations, keeping p99 frame budgets below 8ms during continuous wheel velocity and 60fps token streaming.`,
  (n, t) => `Benchmarked ${t} memory layout (#${n}): storing UTF-8 transcript bytes contiguously eliminates JS object fragmentation and reduces GC pauses during rapid viewport slicing and fuzzy query refinement.`,
  (n, t) => `Validated ${t} persistence checkpoint (#${n}): incremental delta commits batch cleanly to IndexedDB transactions without blocking the main thread render tick or starving terminal PTY redraws.`,
  (n, t) => `Completed ${t} ergonomics check (#${n}): responsive layout adapts cleanly between 1440x900 desktop split-pane and 390x844 mobile drawer without horizontal overflow or lost scroll anchor.`
];

const CODE_SNIPPETS = [
  {
    lang: 'zig',
    title: 'Zig WASM Viewport Slicer',
    code: (n, t) => `// ${t} slice #${n}
export fn compute_viewport_slice(scroll_top: u32, vh: u32, overscan: u32) u32 {
    var lo: u32 = 0;
    var hi: u32 = item_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].y_offset + items[mid].height_px < scroll_top) lo = mid + 1 else hi = mid;
    }
    return hi;
}`
  },
  {
    lang: 'ts',
    title: 'TypeScript Stream Delta Scheduler',
    code: (n, t) => `// ${t} batcher #${n}
export function flushTokenBatch(queue: string[], budgetMs = 4.5): number {
  const t0 = performance.now();
  let applied = 0;
  while (queue.length > 0 && performance.now() - t0 < budgetMs) {
    applyDelta(queue.shift()!);
    applied++;
  }
  return applied;
}`
  },
  {
    lang: 'glsl',
    title: 'GLSL Rounded Card Fragment Shader',
    code: (n, t) => `// ${t} sdf card #${n}
precision highp float;
in vec2 vUv;
out vec4 fragColor;
float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + r;
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}`
  },
  {
    lang: 'sql',
    title: 'SQLite WAL Snapshot Query',
    code: (n, t) => `-- ${t} checkpoint #${n}
SELECT id, role, kind, substr(body, 1, 96) AS preview
FROM transcript_blocks
WHERE seq_id > ${n} AND collapsed = 0
ORDER BY seq_id DESC LIMIT 50;`
  }
];

const TOOLS = [
  { name: 'bash', cmd: 'zig build-exe src/core.zig -target wasm32-freestanding -O ReleaseSmall' },
  { name: 'readFile', cmd: '/lab/engine/virtualizer.ts' },
  { name: 'wasmCompile', cmd: 'core.wasm -> 4.5KB raw / 2.3KB gzip' },
  { name: 'grepSearch', cmd: 'pattern="compute_viewport_slice" hits=14' },
  { name: 'sqliteQuery', cmd: 'PRAGMA wal_checkpoint(PASSIVE);' },
  { name: 'httpFetch', cmd: 'GET /api/stream/deltas 200 OK (18ms)' },
  { name: 'gitDiff', cmd: 'src/scene_graph.js (+84 -19)' },
  { name: 'writeFile', cmd: '/lab/snapshots/checkpoint.json' }
];

export function generateItem(index) {
  const seq = index + 1;
  const topic = TOPICS[index % TOPICS.length];
  const baseTs = 1765900000 + index * 3;
  const mod = index % 20;

  // Distribution: 25% user, 35% assistant text, 20% code block, 20% collapsible tool step
  if (mod === 0 || mod === 4 || mod === 8 || mod === 12 || mod === 16) {
    const fn = USER_TEMPLATES[index % USER_TEMPLATES.length];
    return {
      role: ROLE_USER,
      kind: KIND_TEXT,
      flags: 0,
      status: 0,
      timestamp: baseTs,
      durationMs: 0,
      title: `User #${String(seq).padStart(5, '0')} · ${topic}`,
      body: fn(seq, topic),
      meta: `topic:${topic} role:user`
    };
  }

  if (mod === 2 || mod === 7 || mod === 13 || mod === 18) {
    const snip = CODE_SNIPPETS[index % CODE_SNIPPETS.length];
    return {
      role: ROLE_ASSISTANT,
      kind: KIND_CODE,
      flags: 0,
      status: 0,
      timestamp: baseTs,
      durationMs: 14 + (index % 45),
      title: `${snip.title} #${String(seq).padStart(5, '0')}`,
      body: snip.code(seq, topic),
      meta: `lang:${snip.lang} topic:${topic}`
    };
  }

  if (mod === 3 || mod === 9 || mod === 14 || mod === 19) {
    const tool = TOOLS[index % TOOLS.length];
    const dur = 11 + ((index * 37) % 280);
    const status = (index % 29 === 0) ? 2 : 0; // occasional warn
    const collapsed = (index % 5 === 0) ? 0 : FLAG_COLLAPSED; // 80% collapsed, 20% expanded
    return {
      role: ROLE_TOOL,
      kind: KIND_TOOL,
      flags: collapsed,
      status,
      timestamp: baseTs,
      durationMs: dur,
      title: `tool:${tool.name} #${String(seq).padStart(5, '0')}`,
      body: `args: { "target": "${topic}", "cmd": "${tool.cmd}", "seq": ${seq} }\nresult: { "ok": ${status === 0}, "durationMs": ${dur}, "bytes": ${1024 + (index % 4096)}, "digest": "sha256:${(seq * 2654435761 >>> 0).toString(16)}" }`,
      meta: `${tool.name} · ${dur}ms · ${status === 0 ? 'ok' : 'warn'}`
    };
  }

  const fn = ASSISTANT_TEMPLATES[index % ASSISTANT_TEMPLATES.length];
  return {
    role: ROLE_ASSISTANT,
    kind: KIND_TEXT,
    flags: 0,
    status: 0,
    timestamp: baseTs,
    durationMs: 28 + (index % 90),
    title: `Simplex #${String(seq).padStart(5, '0')} · ${topic}`,
    body: fn(seq, topic),
    meta: `topic:${topic} tokens:${42 + (index % 64)}`
  };
}

export const STREAM_TOKENS = [
  'streaming ', 'delta ', 'block ', 'into ', 'contiguous ', 'ring-buffer ',
  'while ', 'maintaining ', '60fps ', 'frame-pacing ', 'and ', 'zero-jank ',
  'viewport ', 'slicing ', 'across ', '10,000 ', 'transcript ', 'records. ',
  '[wasm:ok] ', '[idb:sync] ', 'p99<8ms ', 'lock-free ', 'utf8-arena ', 'flush.\n'
];

export const TERMINAL_BOOT_LINES = [
  { level: 'info', text: 'simplex-lab tty0 initialized (80x24 ring buffer, 2000 lines)' },
  { level: 'ok', text: 'loaded 10,000 deterministic transcript items into engine memory' },
  { level: 'dim', text: 'type "help", "status", "bench", "tail", "ls", or "clear" below' }
];
