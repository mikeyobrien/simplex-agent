import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import test from "node:test";

const require = createRequire(import.meta.url);
const pwa = require("./app.js");

const ASSETS_DIR = path.dirname(new URL(import.meta.url).pathname);
const SHELL_HTML = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");

/* =========================================================================
 * 1. RENDERER FIXTURES ACROSS PLAIN, CALM, AND CODESHAPE
 * ========================================================================= */
test("apostrophes I'll and don't never trigger &#39; number corruption across modes", () => {
  const input = "I'll check it because I don't and can’t ignore this.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.doesNotMatch(html, /cs-tok-num">39</, `mode=${mode} corrupted &#39;`);
    assert.ok(html.includes("I&#39;ll"), `mode=${mode} should escape apostrophe once`);
    assert.ok(!html.includes("&amp;#39;"), `mode=${mode} should not double-escape apostrophe`);
  }

  const csHtml = pwa.renderMarkdown(input, { layoutMode: "codeshape" });
  assert.ok(csHtml.includes('<span class="cs-tok-neg">don&#39;t</span>'));
  assert.ok(csHtml.includes('<span class="cs-tok-neg">can’t</span>'));

  const calmHtml = pwa.renderMarkdown(input, { layoutMode: "calm" });
  assert.doesNotMatch(
    calmHtml,
    /cs-tok-(kw|neg|num)/,
    "calm mode must stay free of word-level semantic colors"
  );
});

test("literal code span whitespace is preserved verbatim across all layout modes", () => {
  const input = "Use `a   b` exactly and ``c  `  d``.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(
      html.includes("<code>a   b</code>"),
      `mode=${mode} collapsed spaces in code span: ${html}`
    );
    assert.ok(
      html.includes("<code>c  `  d</code>"),
      `mode=${mode} broke double-backtick code span: ${html}`
    );
  }
});

test("fallback link labels do not double-escape ampersands and reject unsafe schemes", () => {
  const input = "Visit [Tom & Jo](relative) or [Bad](javascript:alert(1)).";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(
      html.includes("Tom &amp; Jo"),
      `mode=${mode} missing single-escaped ampersand: ${html}`
    );
    assert.ok(
      !html.includes("Tom &amp;amp; Jo"),
      `mode=${mode} double-escaped fallback link: ${html}`
    );
    assert.ok(
      !html.includes("<a "),
      `mode=${mode} must not render link for relative/javascript URL`
    );
  }
});

test("balanced-parenthesis link destinations preserve closing paren and harden URL validation", () => {
  const input = "See [x](https://example.org/a_(b)) for reference.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(
      html.includes('href="https://example.org/a_(b)"'),
      `mode=${mode} truncated balanced-paren URL: ${html}`
    );
  }

  assert.equal(pwa.sanitizeUrl("https://example.org/a_(b)"), "https://example.org/a_(b)");
  assert.equal(pwa.sanitizeUrl("/jobs/dlg_7?tab=diff"), "/jobs/dlg_7?tab=diff");
  assert.equal(pwa.sanitizeUrl("mailto:test@example.com"), "mailto:test@example.com");
  assert.equal(pwa.sanitizeUrl("//evil.example/x"), null);
  assert.equal(pwa.sanitizeUrl("/\\evil.example/x"), null);
  assert.equal(pwa.sanitizeUrl("javascript:alert(1)"), null);
  assert.equal(pwa.sanitizeUrl("data:text/html,hi"), null);
  assert.equal(pwa.sanitizeUrl("relative/path"), null);
});

test("active emphasis carries cleanly across CodeShape sentence and clause splits", () => {
  const input = "**First. Second.**";
  const csHtml = pwa.renderMarkdown(input, { layoutMode: "codeshape" });
  const lines = csHtml.match(/<span class="cs-line[^>]*>.*?<\/span>/g) || [];
  assert.equal(lines.length, 2, `expected 2 shaped lines, got: ${csHtml}`);
  assert.ok(
    lines[0].includes("<strong>First.</strong>"),
    `line 0 missing balanced strong: ${lines[0]}`
  );
  assert.ok(
    lines[1].includes("<strong>Second.</strong>"),
    `line 1 missing balanced strong: ${lines[1]}`
  );

  const italicAndDel = "*Alpha sentence. Beta sentence.* ~~Old one. Old two.~~";
  const calmHtml = pwa.renderMarkdown(italicAndDel, { layoutMode: "calm" });
  assert.ok(calmHtml.includes("<em>Alpha sentence.</em>"));
  assert.ok(calmHtml.includes("<em>Beta sentence.</em>"));
  assert.ok(calmHtml.includes("<del>Old one.</del>"));
  assert.ok(calmHtml.includes("<del>Old two.</del>"));
});

test("bare dlg_N handles convert to pills only in ordinary text nodes, never in code spans or links", () => {
  const input =
    "Check `dlg_7` and [details](/jobs/dlg_7) and [dlg_7](/jobs/dlg_7) but open dlg_7 now.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(html.includes("<code>dlg_7</code>"), `mode=${mode} touched dlg_7 inside code`);
    assert.ok(html.includes('href="/jobs/dlg_7"'), `mode=${mode} touched dlg_7 inside link href`);
    const pillMatches = html.match(/data-delegation-id="dlg_7"/g) || [];
    assert.equal(
      pillMatches.length,
      1,
      `mode=${mode} should convert only bare ordinary-text dlg_7: ${html}`
    );
  }
});

test("escape and code-span-aware GFM table preserves pipes in code spans, escaped pipes, and extra cells", () => {
  const md = [
    "| A | B |",
    "| --- | --- |",
    "| `x|y` | gone |",
    "| left\\|right | ok |",
    "| c1 | c2 | extra |",
  ].join("\n");

  const html = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(
    html.includes("<td><code>x|y</code></td><td>gone</td>"),
    `pipe inside code broke table: ${html}`
  );
  assert.ok(html.includes("<td>left|right</td><td>ok</td>"), `escaped pipe broke table: ${html}`);
  assert.ok(
    html.includes("<td>extra</td>"),
    `malformed extra cell was silently discarded: ${html}`
  );
});

test("nested lists, <ol start='3'>, mixed child lists, continuations, and CodeShape inside <li>", () => {
  const md = [
    "3. First item sentence. Second item sentence.",
    "",
    "   Continuation paragraph inside item 3.",
    "   - Nested unordered bullet with 50% speed.",
    "4. Fourth item.",
  ].join("\n");

  const csHtml = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(csHtml.includes('<ol start="3">'), `missing preserved start=3: ${csHtml}`);
  assert.ok(csHtml.includes("<ul>"), `missing nested mixed list: ${csHtml}`);
  assert.ok(
    csHtml.includes(
      '<p class="cs-para cs-mode-codeshape"><span class="cs-line cs-d0 cs-sent-start">Continuation paragraph inside item <span class="cs-tok-num">3</span>.</span></p>'
    ),
    `missing continuation paragraph: ${csHtml}`
  );
  const calmListHtml = pwa.renderMarkdown(md, { layoutMode: "calm" });
  assert.ok(calmListHtml.includes("Continuation paragraph inside item 3."));
  assert.ok(
    csHtml.includes('<span class="cs-line cs-d0 cs-sent-start">First item sentence.</span>')
  );
  assert.ok(
    csHtml.includes('<span class="cs-line cs-d0 cs-sent-start">Second item sentence.</span>')
  );
  assert.ok(csHtml.includes('<span class="cs-tok-num">50%</span>'));
});

test("multiline blockquotes preserve multiple paragraphs and H1-H6 render cleanly", () => {
  const quoteMd = "> First\n>\n> Second";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(quoteMd, { layoutMode: mode });
    assert.match(
      html,
      /^<blockquote>.*<p[^>]*>.*First.*<\/p><p[^>]*>.*Second.*<\/p><\/blockquote>$/s
    );
  }

  const headingsMd = [
    "# H1",
    "## H2",
    "### H3",
    "#### H4",
    "##### H5",
    "###### H6 with `code`",
  ].join("\n");
  const hHtml = pwa.renderMarkdown(headingsMd, { layoutMode: "codeshape" });
  for (let level = 1; level <= 6; level++) {
    assert.ok(hHtml.includes(`<h${level}>H${level}`), `missing H${level}: ${hHtml}`);
  }
  assert.ok(hHtml.includes("<h6>H6 with <code>code</code></h6>"));
});

test("identifier-safe semantic tokens protect paths, versions, and hex IDs while matching numeric+unit whole", () => {
  const md =
    "Check src/if/42/file at v0.3.4 (commit 49a10ab) with 50%, 10MB, 100ms, and 3.5% gain.";
  const csHtml = pwa.renderMarkdown(md, { layoutMode: "codeshape" });

  assert.ok(csHtml.includes("src/if/42/file"), `file path was split/colored: ${csHtml}`);
  assert.ok(csHtml.includes("v0.3.4"), `version was split/colored: ${csHtml}`);
  assert.ok(csHtml.includes("49a10ab"), `hex commit was split/colored: ${csHtml}`);
  assert.ok(csHtml.includes('<span class="cs-tok-num">50%</span>'));
  assert.ok(csHtml.includes('<span class="cs-tok-num">10MB</span>'));
  assert.ok(csHtml.includes('<span class="cs-tok-num">100ms</span>'));
  assert.ok(csHtml.includes('<span class="cs-tok-num">3.5%</span>'));

  const calmHtml = pwa.renderMarkdown(md, { layoutMode: "calm" });
  assert.doesNotMatch(calmHtml, /cs-tok-/);
});

test("visible-width CodeShape splitting handles link punctuation, preserves dash glyphs, and avoids orphans", () => {
  // Trailing sentence punctuation after atomic link splits properly
  const linkSent = "Inspect [this](https://example.com/a/very/long/path/to/doc). Next instruction.";
  const linkLines = pwa.shapeParagraphClauses(linkSent, "codeshape");
  assert.equal(linkLines.length, 2);
  assert.equal(linkLines[0].text, "Inspect this.");
  assert.equal(linkLines[1].text, "Next instruction.");

  // Delegation pill counts displayed label width (#1), not [[delegation:dlg_1]]
  const pillSent = "Status of [[delegation:dlg_1]] is ready now.";
  const pillLines = pwa.shapeParagraphClauses(pillSent, "codeshape");
  assert.equal(pillLines.length, 1);
  assert.equal(pillLines[0].text, "Status of #1 is ready now.");

  // No "Small —" orphan on dash break; preserve en-dash glyph
  const dashSent =
    "Small — and then we explain the full architecture carefully without leaving a dangling prefix.";
  const dashLines = pwa.shapeParagraphClauses(dashSent, "codeshape");
  assert.ok(
    !dashLines.some((l) => l.text.trim() === "Small —"),
    `dangling Small — orphan: ${JSON.stringify(dashLines.map((l) => l.text))}`
  );

  const enDashSent =
    "This explains the first part clearly – and then describes the second part in plenty of detail.";
  const enDashLines = pwa.shapeParagraphClauses(enDashSent, "codeshape");
  assert.ok(
    enDashLines.some((l) => l.text.includes("–")),
    "en-dash glyph must be preserved"
  );
  assert.ok(
    !enDashLines.some((l) => l.text.includes("—")),
    "en-dash must not be converted to em-dash"
  );

  // No "OK." orphan after parenthetical chunk boundary
  const parenSent =
    "We updated the pipeline (with full typed inline AST support for every span) OK.";
  const parenLines = pwa.shapeParagraphClauses(parenSent, "codeshape");
  assert.ok(
    !parenLines.some((l) => l.text.trim() === "OK."),
    `dangling OK. orphan: ${JSON.stringify(parenLines.map((l) => l.text))}`
  );
});

test("diff code blocks render single-spaced spans without newline gaps between lines", () => {
  const md = "```diff\n@@ -1,2 +1,2 @@\n-old\n+new\n```";
  const html = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(
    html.includes(
      '</span><span class="code-diff-line diff-del">-old</span><span class="code-diff-line diff-add">+new</span>'
    )
  );
  assert.ok(!html.includes('</span>\n<span class="code-diff-line'));
});

/* =========================================================================
 * 2. REDUCER & STATE FIXTURES
 * ========================================================================= */
test("two-client draft sync tracks acks separately, preserves offline deletion, and refuses silent rebase", () => {
  const store = pwa.createStore("client_a");

  // Initial snapshot sets acknowledged server draft at rev 5
  pwa.applyServerEvent(
    store,
    {
      type: "snapshot",
      seq: 1,
      entries: [],
      draft: { text: "Server draft", cursor: 12, rev: 5, origin_client_id: "client_b" },
    },
    { isReconnect: false }
  );
  assert.equal(store.draft.text, "Server draft");
  assert.equal(store.draft.rev, 5);
  assert.equal(store.draft.dirty, false);

  // User intentionally deletes draft offline to ""
  pwa.setLocalDraft(store, "", 0);
  assert.equal(store.draft.text, "");
  assert.equal(store.draft.dirty, true);

  // Sending over WS does NOT clear dirty until server ack
  pwa.markDraftSent(store, "", 0);
  assert.equal(store.draft.dirty, true);

  // Reconnect snapshot where server is still at rev 5 -> flush offline "" deletion using base_rev 5
  const reconnectRes = pwa.applyServerEvent(
    store,
    {
      type: "snapshot",
      seq: 2,
      entries: [],
      draft: { text: "Server draft", cursor: 12, rev: 5, origin_client_id: "client_b" },
    },
    { isReconnect: true }
  );
  assert.equal(store.draft.text, "");
  assert.equal(store.draft.rev, 5);
  assert.equal(reconnectRes.draftNeedsFlush, true);

  // Server acks the deletion at rev 6 -> clears dirty
  pwa.applyServerEvent(store, {
    ok: true,
    op: "draft_update",
    accepted: true,
    rev: 6,
    cursor: 0,
    text: "",
    origin_client_id: "client_a",
  });
  assert.equal(store.draft.rev, 6);
  assert.equal(store.draft.dirty, false);

  // Now client A edits locally while offline, and client B advances server to rev 7
  pwa.setLocalDraft(store, "Local offline edit", 18);
  const conflictRes = pwa.applyServerEvent(
    store,
    {
      type: "snapshot",
      seq: 5,
      entries: [],
      draft: { text: "Client B newer draft", cursor: 20, rev: 7, origin_client_id: "client_b" },
    },
    { isReconnect: true }
  );
  assert.equal(store.draft.text, "Local offline edit", "local edits preserved");
  assert.equal(store.draft.rev, 6, "base_rev must NOT silently rebase to rev 7");
  assert.equal(store.draft.server_rev, 7);
  assert.equal(store.draft.conflict, true);
  assert.equal(conflictRes.draftNeedsFlush, false);
  assert.ok(conflictRes.draftConflict);
});

test("lost-ack reconciliation confirms matched snapshot entries and marks unmatched sends delivery_unknown", () => {
  const store = pwa.createStore("client_a");
  store.pendingSubmissions.set("sub_ok", {
    submission_id: "sub_ok",
    text: "Delivered message",
    attachments: [],
    local_id: "local_sub_ok",
    ts_ms: 1000,
    acked: false,
    entry_seen: false,
  });
  store.pendingSubmissions.set("sub_lost", {
    submission_id: "sub_lost",
    text: "Unknown message",
    attachments: [],
    local_id: "local_sub_lost",
    ts_ms: 2000,
    acked: false,
    entry_seen: false,
  });

  const res = pwa.applyServerEvent(
    store,
    {
      type: "snapshot",
      seq: 10,
      entries: [
        { id: 42, role: "user", text: "Delivered message", submission_id: "sub_ok", ts_ms: 1005 },
      ],
    },
    { isReconnect: true }
  );

  assert.equal(store.pendingSubmissions.size, 0, "both pending items resolved");
  assert.equal(store.failedSubmissions.length, 1);
  assert.equal(
    store.failedSubmissions[0].submission_id,
    "sub_lost",
    "same submission_id preserved for idempotent retry"
  );
  assert.equal(store.failedSubmissions[0].status, "delivery_unknown");
  assert.equal(res.lostAckSubmissions.length, 1);
});

test("sidebar newest-first comparator is a strict total ordering across mixed timestamped and undated jobs", () => {
  const jobs = [
    { id: "dlg_1", numeric_id: 1, updated_at_ms: 5000 },
    { id: "dlg_2", numeric_id: 2, updated_at_ms: 0 },
    { id: "dlg_3", numeric_id: 3, updated_at_ms: 5000 },
    { id: "dlg_10", numeric_id: 10 },
    { id: "dlg_4", numeric_id: 4, updated_at_ms: 9000 },
    { id: "dlg_alpha", numeric_id: -1 },
    { id: "dlg_beta", numeric_id: -1 },
  ];

  // Verify irreflexivity, antisymmetry, and transitivity on all triples
  for (const a of jobs) {
    assert.equal(pwa.compareJobsNewestFirst(a, a), 0);
    for (const b of jobs) {
      const ab = Math.sign(pwa.compareJobsNewestFirst(a, b));
      const ba = Math.sign(pwa.compareJobsNewestFirst(b, a));
      assert.equal(ab + ba, 0, `antisymmetry failed for ${a.id} vs ${b.id}`);
      for (const c of jobs) {
        const bc = Math.sign(pwa.compareJobsNewestFirst(b, c));
        const ac = Math.sign(pwa.compareJobsNewestFirst(a, c));
        if (ab <= 0 && bc <= 0) {
          assert.ok(ac <= 0, `transitivity failed: ${a.id} <= ${b.id} <= ${c.id}`);
        }
      }
    }
  }

  const sorted = jobs
    .slice()
    .sort(pwa.compareJobsNewestFirst)
    .map((j) => j.id);
  assert.deepEqual(sorted, ["dlg_4", "dlg_3", "dlg_1", "dlg_10", "dlg_2", "dlg_beta", "dlg_alpha"]);

  // Active state rank stays primary
  const active = [
    { id: "dlg_9", numeric_id: 9, state: "paused", updated_at_ms: 99999 },
    { id: "dlg_1", numeric_id: 1, state: "running", updated_at_ms: 1000 },
    { id: "dlg_2", numeric_id: 2, state: "queued", updated_at_ms: 5000 },
  ];
  assert.deepEqual(
    active.sort(pwa.compareActiveJobs).map((j) => j.id),
    ["dlg_1", "dlg_2", "dlg_9"]
  );
});

test("Reading layout localOverride ?? daemonLayout persists across snapshots and keeps tool reasoning independent", () => {
  const store = pwa.createStore("client_a");
  assert.equal(pwa.getEffectiveLayoutMode(store), "codeshape");

  // Following daemon: daemon legacy "clauses" mode applies
  pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 1,
    layout_mode: "clauses",
    tool_reasoning_mode: "codeshape",
    entries: [],
  });
  assert.equal(store.daemonLayoutMode, "clauses");
  assert.equal(store.layoutMode, "clauses");
  assert.equal(store.toolReasoningMode, "codeshape");

  // User sets local override to "calm"
  pwa.setLayoutOverride(store, "calm");
  assert.equal(store.layoutOverride, "calm");
  assert.equal(store.layoutMode, "calm");
  assert.equal(store.toolReasoningMode, "codeshape", "tool reasoning mode remains independent");

  // Reconnect snapshot and turn_state with different daemon mode must NOT clobber local override
  pwa.applyServerEvent(
    store,
    {
      type: "snapshot",
      seq: 2,
      layout_mode: "plain",
      tool_reasoning_mode: "compact",
      entries: [],
    },
    { isReconnect: true }
  );
  assert.equal(store.daemonLayoutMode, "plain");
  assert.equal(store.layoutMode, "calm");
  assert.equal(store.toolReasoningMode, "compact");

  pwa.applyServerEvent(store, {
    type: "turn_state",
    seq: 3,
    layout_mode: "codeshape",
    busy: false,
  });
  assert.equal(store.daemonLayoutMode, "codeshape");
  assert.equal(store.layoutMode, "calm");

  // Resetting to follow daemon resumes daemonLayoutMode
  pwa.setLayoutOverride(store, "follow");
  assert.equal(store.layoutOverride, null);
  assert.equal(store.layoutMode, "codeshape");
});

test("user messages starting with [SCHEDULED WAKE] or Handoff sent stay role user and reconcile pending sends", () => {
  assert.equal(
    pwa.normalizeEntryRole("user", "[SCHEDULED WAKE] test prompt", [], { submission_id: "sub_1" }),
    "user"
  );
  assert.equal(pwa.normalizeEntryRole("user", "Handoff sent · my note", [], {}), "user");
  // Explicit daemon origin/event_kind still classifies as system handoff
  assert.equal(
    pwa.normalizeEntryRole("user", "[SCHEDULED WAKE] timer", [], { event_kind: "scheduled_wake" }),
    "handoff_sent"
  );
  assert.equal(
    pwa.normalizeEntryRole("handoff_sent", "Handoff sent · dlg_1", [], {}),
    "handoff_sent"
  );
  // Legacy replay heuristic restricted strictly to legacy replay records without submission_id
  assert.equal(
    pwa.normalizeEntryRole("user", "[SCHEDULED WAKE] legacy", [], { legacy: true }),
    "handoff_sent"
  );

  // Pending submission reconciles by submission_id regardless of visual role
  const store = pwa.createStore("client_a");
  store.pendingSubmissions.set("sub_wake", {
    submission_id: "sub_wake",
    text: "[SCHEDULED WAKE] user typed this",
    local_id: "local_sub_wake",
    ts_ms: 1000,
    acked: true,
    entry_seen: false,
  });
  store.entries.push({
    id: "local_sub_wake",
    role: "user",
    text: "[SCHEDULED WAKE] user typed this",
    submission_id: "sub_wake",
    pending: true,
  });
  const res = pwa.applyServerEvent(store, {
    type: "entry_append",
    entry: {
      id: 99,
      role: "user",
      text: "[SCHEDULED WAKE] user typed this",
      submission_id: "sub_wake",
    },
  });
  assert.equal(res.reconciledSubmission, "sub_wake");
  assert.equal(store.entries.length, 1);
  assert.equal(store.entries[0].role, "user");
  assert.equal(store.entries[0].id, 99);
});

test("approval note drafts persist keyed by delegation ID + revision and warn on revision change", () => {
  const store = pwa.createStore("client_a");
  const rev1 = pwa.approvalRevisionKey({ id: "dlg_5", guard: { rev: 2, decision_seq: 1 } });
  const rev2 = pwa.approvalRevisionKey({ id: "dlg_5", guard: { rev: 3, decision_seq: 2 } });

  pwa.setApprovalNoteDraft(store, "dlg_5", rev1, "Please run lint first");
  assert.deepEqual(pwa.getApprovalNoteDraft(store, "dlg_5", rev1), {
    text: "Please run lint first",
    revChanged: false,
    storedRevKey: "2:1",
  });
  assert.deepEqual(pwa.getApprovalNoteDraft(store, "dlg_5", rev2), {
    text: "Please run lint first",
    revChanged: true,
    storedRevKey: "2:1",
  });

  // Typing more after revision change keeps revChanged warning until explicitly cleared or submitted
  pwa.setApprovalNoteDraft(store, "dlg_5", rev2, "Please run lint first and check diff");
  assert.deepEqual(pwa.getApprovalNoteDraft(store, "dlg_5", rev2), {
    text: "Please run lint first and check diff",
    revChanged: true,
    storedRevKey: "2:1",
  });

  pwa.clearApprovalNoteDraft(store, "dlg_5");
  assert.equal(pwa.getApprovalNoteDraft(store, "dlg_5", rev2).text, "");
});

/* =========================================================================
 * 3. STATIC ASSET & ACCESSIBILITY / SERVICE WORKER CONTRACTS
 * ========================================================================= */
test("HTML, CSS, and Service Worker enforce Option B layout menu, removed #phaseLabel, contrast, and scoped SW cache", () => {
  const html = SHELL_HTML;
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const sw = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");

  assert.ok(
    !html.includes('id="phaseLabel"'),
    "redundant #phaseLabel must be removed from index.html"
  );
  assert.ok(!css.includes(".phase-pill"), "unused .phase-pill rule must be removed from app.css");
  assert.ok(html.includes('id="layoutFollowItem"'));
  assert.ok(html.includes('id="layoutPlainItem"'));
  assert.ok(html.includes('id="layoutCalmItem"'));
  assert.ok(html.includes('id="layoutCodeshapeItem"'));
  assert.ok(html.includes('aria-controls="rail"'));

  assert.ok(css.includes("overscroll-behavior: contain;"));
  assert.ok(css.includes("width: min(82vw, 320px);"));

  // Service worker checks
  assert.ok(sw.includes('const CACHE_PREFIX = "simplex-shell-";'));
  assert.ok(sw.includes("key.startsWith(CACHE_PREFIX) && key !== CACHE_NAME"));
  assert.ok(!sw.includes(".catch(() => self.skipWaiting())"));
  assert.ok(sw.includes("event.waitUntil(cacheWrite)"));
});

test("cross-clause emphasis keeps balanced HTML tags on every split clause line", () => {
  const md =
    "**We refactored the inline parser because the old placeholder approach corrupted apostrophes and broke balanced links.**";
  const html = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  const inner = html.replace(/^<p[^>]*>/, "").replace(/<\/p>$/, "");
  const lines = inner.split("\n").filter(Boolean);
  assert.ok(lines.length >= 2, `expected clause split on long bold sentence: ${html}`);
  for (const ln of lines) {
    const opens = (ln.match(/<strong>/g) || []).length;
    const closes = (ln.match(/<\/strong>/g) || []).length;
    assert.ok(opens >= 1 && opens === closes, `unbalanced <strong> in line: ${ln}`);
  }
});

test("light-theme --cs-num and --text-muted meet >= 4.5:1 WCAG AA contrast on light canvas", () => {
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const lightBlockMatch = css.match(/\[data-theme="light"\]\s*\{([\s\S]*?)\}/);
  assert.ok(lightBlockMatch, "light theme block missing in app.css");
  const block = lightBlockMatch[1];
  const getVar = (name) => {
    const m = block.match(new RegExp(name + ":\\s*(#[0-9a-fA-F]{6})"));
    assert.ok(m, `missing ${name} in light theme`);
    return m[1];
  };
  const hexToLum = (hex) => {
    const c = hex.slice(1);
    const rgb = [0, 2, 4].map((o) => {
      const v = parseInt(c.slice(o, o + 2), 16) / 255;
      return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  };
  const ratio = (a, b) => {
    const la = hexToLum(a),
      lb = hexToLum(b);
    return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
  };
  const bg = getVar("--bg");
  assert.ok(ratio(getVar("--cs-num"), bg) >= 4.5, "light --cs-num below 4.5:1");
  assert.ok(ratio(getVar("--text-muted"), bg) >= 4.5, "light --text-muted below 4.5:1");
  assert.ok(ratio(getVar("--text-secondary"), bg) >= 4.5, "light --text-secondary below 4.5:1");
});

/* =========================================================================
 * 4. ASTRA AUDIT REGRESSION SUITE (P0 / P1 / P2 CODEPROSE & CODESHAPE)
 * ========================================================================= */
test("P0: 4-space indented code blocks at top level, inside list items, and inside blockquotes stay literal", () => {
  const topLevel = [
    "Intro paragraph.",
    "",
    "    const x = 1;",
    "      const y = 2;",
    "",
    "    **not bold** and -1",
  ].join("\n");

  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(topLevel, { layoutMode: mode });
    assert.ok(
      html.includes("<pre><code>const x = 1;\n  const y = 2;\n\n**not bold** and -1</code></pre>"),
      `mode=${mode} flattened or corrupted top-level 4-space code block: ${html}`
    );
    assert.ok(
      !html.includes("<strong>not bold</strong>"),
      `mode=${mode} parsed markdown inside indented code`
    );
  }

  // 6-space code block after a blank line inside a list item (2 list spaces + 4 code spaces)
  const listCode = [
    "- List item intro.",
    "",
    "      const inside = true;",
    "        nestedCall();",
  ].join("\n");

  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(listCode, { layoutMode: mode });
    assert.ok(
      html.includes("<pre><code>const inside = true;\n  nestedCall();</code></pre>"),
      `mode=${mode} failed 6-space indented code block inside list item: ${html}`
    );
  }

  // 4-space indented code block inside a blockquote (> + space + 4 code spaces)
  const quoteCode = ">     quoted_fn()\n>     second_line()";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(quoteCode, { layoutMode: mode });
    assert.ok(
      html.includes('<blockquote><div class="code-block">') &&
        html.includes("<pre><code>quoted_fn()\nsecond_line()</code></pre>"),
      `mode=${mode} failed indented code block inside blockquote: ${html}`
    );
  }

  // Indented line immediately after paragraph without blank line does NOT interrupt paragraph
  const cont = "Paragraph line\n    continuation text";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(cont, { layoutMode: mode });
    assert.ok(
      !html.includes("<pre><code>"),
      `mode=${mode} wrongly interrupted paragraph with indented code: ${html}`
    );
  }
});

test("P0: terminal backslash at EOF is preserved, backslash runs are counted, and code spans stay untouched", () => {
  // Single trailing backslash at EOF must stay literal across all modes
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown("Use C:\\", { layoutMode: mode });
    assert.ok(html.includes("Use C:\\"), `mode=${mode} stripped EOF backslash: ${html}`);
    assert.ok(!html.includes("<br"), `mode=${mode} emitted <br> at EOF: ${html}`);
  }

  // Single trailing backslash BEFORE a following line emits a hard line break
  const hardBreakMd = "Line one\\\nLine two";
  const plainHard = pwa.renderMarkdown(hardBreakMd, { layoutMode: "plain" });
  assert.equal(plainHard, "<p>Line one<br />Line two</p>");
  for (const mode of ["calm", "codeshape"]) {
    const html = pwa.renderMarkdown(hardBreakMd, { layoutMode: mode });
    const lines = html.match(/<span class="cs-line[^>]*>.*?<\/span>/g) || [];
    assert.equal(lines.length, 2, `mode=${mode} expected 2 hard-broken lines: ${html}`);
    assert.ok(lines[0].includes("Line one") && !lines[0].includes("\\"));
    assert.ok(lines[1].includes("Line two"));
  }

  // Even backslash run (\\) before newline is an escaped literal backslash + soft break (NOT hard break)
  const evenRunMd = "Path C:\\\\\nnext";
  assert.equal(pwa.renderMarkdown(evenRunMd, { layoutMode: "plain" }), "<p>Path C:\\\nnext</p>");
  for (const mode of ["calm", "codeshape"]) {
    const html = pwa.renderMarkdown(evenRunMd, { layoutMode: mode });
    const lines = html.match(/<span class="cs-line[^>]*>.*?<\/span>/g) || [];
    assert.equal(lines.length, 1, `mode=${mode} misread \\\\ as hard break: ${html}`);
    assert.ok(lines[0].includes("Path C:\\ next"), `mode=${mode} lost escaped backslash: ${html}`);
  }

  // Odd backslash run (\\\) before newline is literal backslash + hard break
  const oddRunMd = "Path C:\\\\\\\nnext";
  assert.equal(pwa.renderMarkdown(oddRunMd, { layoutMode: "plain" }), "<p>Path C:\\<br />next</p>");

  // Backslash inside inline code span is never altered
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown("Run `C:\\`\nnext", { layoutMode: mode });
    assert.ok(
      html.includes("<code>C:\\</code>"),
      `mode=${mode} altered backslash inside inline code: ${html}`
    );
  }
});

test("P1: inline code CSS preserves spaces visually with pre-wrap and wrap safety while pre blocks stay pre", () => {
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const proseCodeMatch = css.match(/\.prose code\s*\{([\s\S]*?)\}/);
  assert.ok(proseCodeMatch, "missing .prose code rule in app.css");
  assert.match(proseCodeMatch[1], /white-space:\s*pre-wrap;/);
  assert.match(proseCodeMatch[1], /overflow-wrap:\s*anywhere;/);
  assert.match(proseCodeMatch[1], /word-break:\s*break-word;/);

  const preCodeMatch = css.match(/\.code-block pre code\s*\{([\s\S]*?)\}/);
  assert.ok(preCodeMatch, "missing .code-block pre code rule in app.css");
  assert.match(preCodeMatch[1], /white-space:\s*pre;/);

  const toolCodeMatch = css.match(/\.tool-reasoning-inline code\s*\{([\s\S]*?)\}/);
  assert.ok(toolCodeMatch, "missing .tool-reasoning-inline code rule in app.css");
  assert.match(toolCodeMatch[1], /white-space:\s*pre-wrap;/);
});

test("P1: mode-consistent inline Markdown and flanking delimiter runs (***b***, _a_, snake_case, cross-break emphasis)", () => {
  // ***b*** emits bold+italic in all modes, never <strong>*b</strong>*
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown("***b***", { layoutMode: mode });
    assert.ok(!html.includes("<strong>*b</strong>*"), `mode=${mode} misparsed ***b***: ${html}`);
    assert.ok(
      html.includes("<em><strong>b</strong></em>") || html.includes("<strong><em>b</em></strong>"),
      `mode=${mode} did not emit bold+italic for ***b***: ${html}`
    );
  }

  // _a_ emits <em>a</em> while snake_case_identifiers stays untouched across all modes
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown("_a_ and snake_case_identifiers", { layoutMode: mode });
    assert.ok(html.includes("<em>a</em>"), `mode=${mode} failed _a_: ${html}`);
    assert.ok(
      html.includes("snake_case_identifiers"),
      `mode=${mode} mangled snake_case_identifiers: ${html}`
    );
    const emMatches = html.match(/<em>/g) || [];
    assert.equal(
      emMatches.length,
      1,
      `mode=${mode} wrongly matched underscore inside snake_case_identifiers: ${html}`
    );
  }

  // Emphasis spans cleanly across soft line breaks (**X\nY**) in ALL three modes
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown("**X\nY**", { layoutMode: mode });
    assert.ok(!html.includes("**"), `mode=${mode} left literal ** across soft break: ${html}`);
    assert.ok(
      html.includes("<strong>"),
      `mode=${mode} missing <strong> across soft break: ${html}`
    );
  }

  // Emphasis spans cleanly across hard breaks (**one  \ntwo**) in ALL three modes
  const hardEmph = "**one  \ntwo**";
  const plainHardEmph = pwa.renderMarkdown(hardEmph, { layoutMode: "plain" });
  assert.equal(plainHardEmph, "<p><strong>one<br />two</strong></p>");
  for (const mode of ["calm", "codeshape"]) {
    const html = pwa.renderMarkdown(hardEmph, { layoutMode: mode });
    assert.ok(!html.includes("**"), `mode=${mode} left literal ** across hard break: ${html}`);
    const lines = html.match(/<span class="cs-line[^>]*>.*?<\/span>/g) || [];
    assert.equal(lines.length, 2, `mode=${mode} expected 2 lines for hard break in bold: ${html}`);
    assert.ok(
      lines[0].includes("<strong>one</strong>"),
      `line 0 missing balanced strong: ${lines[0]}`
    );
    assert.ok(
      lines[1].includes("<strong>two</strong>"),
      `line 1 missing balanced strong: ${lines[1]}`
    );
  }
});

test("P1: streaming preserves completed-block DOM node identity & link focus despite browser innerHTML normalization", () => {
  // Minimal fake DOM simulating browser innerHTML normalization (<br /> -> <br>, &#39; -> ')
  function createFakeDoc() {
    let nextId = 1;
    function normalizeBrowserHtml(raw) {
      return String(raw || "")
        .replace(/<br\s*\/>/g, "<br>")
        .replace(/<hr\s*\/>/g, "<hr>")
        .replace(/&#39;/g, "'");
    }
    function makeEl(tag) {
      const el = {
        _id: nextId++,
        tagName: tag.toUpperCase(),
        className: "",
        parentNode: null,
        ownerDocument: doc,
        children: [],
        _rawHtml: "",
        get firstElementChild() {
          return this.children[0] || null;
        },
        get innerHTML() {
          if (this.children.length > 0) {
            return this.children
              .map((c) => c._outerHtml || normalizeBrowserHtml(c._rawHtml))
              .join("");
          }
          return normalizeBrowserHtml(this._rawHtml);
        },
        set innerHTML(val) {
          this.children = [];
          this._rawHtml = String(val || "");
          // Parse single top-level block HTML into one child node carrying a nested link marker if present
          const trimmed = this._rawHtml.trim();
          if (trimmed.startsWith("<")) {
            const tagMatch = /^<([a-z0-9]+)/i.exec(trimmed);
            const child = makeEl(tagMatch ? tagMatch[1] : "div");
            child._outerHtml = normalizeBrowserHtml(trimmed);
            child._rawHtml = trimmed;
            if (trimmed.includes("<a ")) {
              child._linkNode = { _id: nextId++, tagName: "A", focused: false };
            }
            child.parentNode = this;
            this.children.push(child);
          }
        },
        appendChild(child) {
          if (child.parentNode && child.parentNode.children) {
            const idx = child.parentNode.children.indexOf(child);
            if (idx >= 0) child.parentNode.children.splice(idx, 1);
          }
          child.parentNode = this;
          this.children.push(child);
          return child;
        },
        removeChild(child) {
          const idx = this.children.indexOf(child);
          if (idx >= 0) {
            this.children.splice(idx, 1);
            child.parentNode = null;
          }
          return child;
        },
        remove() {
          if (this.parentNode) this.parentNode.removeChild(this);
        },
      };
      return el;
    }
    const doc = { createElement: makeEl };
    return doc;
  }

  const doc = createFakeDoc();
  const proseContainer = doc.createElement("div");

  // Frame 1: paragraph 1 (with link + apostrophe + hard break) + partial paragraph 2
  const p1 = "Don't miss [docs](https://example.com)  \nright here.";
  pwa.patchStreamingMarkdownContainer(
    proseContainer,
    p1 + "\n\nSecond par",
    { layoutMode: "codeshape" },
    doc
  );
  assert.equal(proseContainer.children.length, 2);
  const firstParaNode = proseContainer.children[0];
  const firstLinkNode = firstParaNode._linkNode;
  firstLinkNode.focused = true;

  // Frame 2: more deltas stream into paragraph 2
  pwa.patchStreamingMarkdownContainer(
    proseContainer,
    p1 + "\n\nSecond paragraph keeps growing.",
    { layoutMode: "codeshape" },
    doc
  );
  assert.equal(proseContainer.children.length, 2);
  assert.strictEqual(
    proseContainer.children[0],
    firstParaNode,
    "completed paragraph 1 DOM node must keep identity"
  );
  assert.strictEqual(
    proseContainer.children[0]._linkNode,
    firstLinkNode,
    "focused link inside paragraph 1 must survive streaming"
  );
  assert.equal(proseContainer.children[0]._linkNode.focused, true);

  // Frame 3: identical text re-patched (browser innerHTML differs due to &#39; -> ') -> zero replacement
  const secondParaNode = proseContainer.children[1];
  pwa.patchStreamingMarkdownContainer(
    proseContainer,
    p1 + "\n\nSecond paragraph keeps growing.",
    { layoutMode: "codeshape" },
    doc
  );
  assert.strictEqual(proseContainer.children[0], firstParaNode);
  assert.strictEqual(
    proseContainer.children[1],
    secondParaNode,
    "unchanged trailing block must not be rebuilt"
  );

  // Frame 4: paragraph 3 starts -> both paragraph 1 and paragraph 2 stay untouched
  pwa.patchStreamingMarkdownContainer(
    proseContainer,
    p1 + "\n\nSecond paragraph keeps growing.\n\nThird block.",
    { layoutMode: "codeshape" },
    doc
  );
  assert.equal(proseContainer.children.length, 3);
  assert.strictEqual(proseContainer.children[0], firstParaNode);
  assert.strictEqual(proseContainer.children[1], secondParaNode);

  // Streaming reasoning container uses the exact same stable prefix retention
  const reasoningContainer = doc.createElement("div");
  pwa.patchStreamingMarkdownContainer(
    reasoningContainer,
    "Step 1 done.\n\nStep 2 thinking",
    { layoutMode: "plain" },
    doc
  );
  const firstReasonNode = reasoningContainer.children[0];
  pwa.patchStreamingMarkdownContainer(
    reasoningContainer,
    "Step 1 done.\n\nStep 2 thinking harder...",
    { layoutMode: "plain" },
    doc
  );
  assert.strictEqual(
    reasoningContainer.children[0],
    firstReasonNode,
    "completed reasoning block must keep identity"
  );

  // Switching layoutMode mid-stream re-renders cleanly
  pwa.patchStreamingMarkdownContainer(
    proseContainer,
    p1 + "\n\nSecond paragraph keeps growing.\n\nThird block.",
    { layoutMode: "plain" },
    doc
  );
  assert.notStrictEqual(
    proseContainer.children[0],
    firstParaNode,
    "layout mode switch should update block rendering"
  );
});

test("P1: multiline tool reasoning preserves explicit lines and caps displayed rows while keeping codemode exempt", () => {
  // CodeShape mode preserves explicit newlines instead of merging into "line one line two"
  const twoLine = pwa.formatToolReasoningBodyHtml(
    { tool_name: "bash", depth: 0, reasoning: "line one\nline two" },
    "echo hi",
    { toolReasoningMode: "codeshape", toolReasoningLines: 4 }
  );
  assert.equal(twoLine.hasReasoning, true);
  assert.ok(
    !twoLine.html.includes("line one line two"),
    `explicit newline was merged: ${twoLine.html}`
  );
  const csSpans = twoLine.html.match(/<span class="cs-line[^>]*>.*?<\/span>/g) || [];
  assert.equal(csSpans.length, 2, `expected 2 displayed rows: ${twoLine.html}`);

  // Line cap applies to displayed rows (including clause splits + explicit lines)
  const capped = pwa.formatToolReasoningBodyHtml(
    { tool_name: "bash", depth: 0, reasoning: "First line.\nSecond line.\nThird line." },
    "echo hi",
    { toolReasoningMode: "codeshape", toolReasoningLines: 2 }
  );
  assert.ok(
    capped.html.includes("tool-line-ellipsis"),
    `missing ellipsis on capped row: ${capped.html}`
  );
  const overflowCount = (capped.html.match(/tool-line-overflow/g) || []).length;
  assert.equal(overflowCount, 1, `expected exactly 1 overflow row beyond cap 2: ${capped.html}`);

  // Codemode remains exempt from toolReasoningLines cap
  const codemodeRes = pwa.formatToolReasoningBodyHtml(
    { tool_name: "codemode", depth: 0, reasoning: "First line.\nSecond line.\nThird line." },
    "codemode",
    { toolReasoningMode: "codeshape", toolReasoningLines: 2 }
  );
  assert.ok(
    !codemodeRes.html.includes("tool-line-overflow"),
    "codemode must remain exempt from line cap"
  );
  assert.ok(!codemodeRes.html.includes("tool-line-ellipsis"));

  // Compact mode also preserves explicit lines and caps displayed rows (except codemode)
  const compactCapped = pwa.formatToolReasoningBodyHtml(
    { tool_name: "bash", depth: 0, reasoning: "row 1\nrow 2\nrow 3" },
    "echo hi",
    { toolReasoningMode: "compact", toolReasoningLines: 2 }
  );
  assert.equal((compactCapped.html.match(/tool-line-overflow/g) || []).length, 1);
  assert.ok(compactCapped.html.includes("tool-line-ellipsis"));
});

test("P2: GFM table alignment, setext H2 vs HR, task list checkboxes, and tight vs loose lists", () => {
  // Table alignments (:---, :---:, ---:, ---) on header and body cells + CSS classes
  const tableMd = [
    "| Left | Center | Right | Default |",
    "| :--- | :---: | ---: | --- |",
    "| a | b | c | d |",
  ].join("\n");
  const tableHtml = pwa.renderMarkdown(tableMd, { layoutMode: "codeshape" });
  assert.ok(tableHtml.includes('<th class="md-align-left">Left</th>'));
  assert.ok(tableHtml.includes('<th class="md-align-center">Center</th>'));
  assert.ok(tableHtml.includes('<th class="md-align-right">Right</th>'));
  assert.ok(tableHtml.includes("<th>Default</th>"));
  assert.ok(tableHtml.includes('<td class="md-align-left">a</td>'));
  assert.ok(tableHtml.includes('<td class="md-align-center">b</td>'));
  assert.ok(tableHtml.includes('<td class="md-align-right">c</td>'));
  assert.ok(tableHtml.includes("<td>d</td>"));

  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  assert.ok(css.includes(".md-table td.md-align-center"));
  assert.ok(css.includes(".md-table td.md-align-right"));

  // Setext H2 (Title\n---) before standalone HR (---)
  const setextMd = "Section Title\n---\n\n---";
  for (const mode of ["plain", "calm", "codeshape"]) {
    assert.equal(
      pwa.renderMarkdown(setextMd, { layoutMode: mode }),
      "<h2>Section Title</h2><hr />"
    );
  }
  assert.equal(pwa.renderMarkdown("Top Title\n===", { layoutMode: "plain" }), "<h1>Top Title</h1>");

  // Task list checkboxes without false-matching [x](url) links
  const taskMd = "- [x] Shipped\n- [ ] Pending\n- [x](https://example.com)";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(taskMd, { layoutMode: mode });
    assert.ok(
      html.includes('<ul class="md-task-list">'),
      `mode=${mode} missing md-task-list: ${html}`
    );
    assert.ok(
      html.includes('<input type="checkbox" class="md-task-checkbox" disabled checked />'),
      `mode=${mode} missing checked box: ${html}`
    );
    assert.ok(
      html.includes('<input type="checkbox" class="md-task-checkbox" disabled />'),
      `mode=${mode} missing unchecked box: ${html}`
    );
    assert.ok(
      html.includes('<a href="https://example.com"'),
      `mode=${mode} misparsed link [x](url) as task checkbox: ${html}`
    );
  }

  // Tight vs loose list spacing
  for (const mode of ["plain", "calm", "codeshape"]) {
    const tightHtml = pwa.renderMarkdown("- one\n- two", { layoutMode: mode });
    const looseHtml = pwa.renderMarkdown("- one\n\n- two", { layoutMode: mode });
    assert.ok(
      !tightHtml.includes("<p"),
      `mode=${mode} tight list should not wrap items in <p>: ${tightHtml}`
    );
    assert.ok(
      looseHtml.includes("<p") && looseHtml.includes("md-li-loose"),
      `mode=${mode} loose list should wrap items in <p> with md-li-loose: ${looseHtml}`
    );
  }
});

test("P2: semantic tokens handle -1, 10–15m, and skip ALL-CAPS OR AND NOT IF; nbsp and Unicode widths are preserved", () => {
  const semMd =
    "Exit -1 after 10–15m or 10-15ms with OR AND NOT IF while utf-8 and foo-1 and 2026-12-08 stay plain.";
  const csHtml = pwa.renderMarkdown(semMd, { layoutMode: "codeshape" });
  assert.ok(
    csHtml.includes('<span class="cs-tok-num">-1</span>'),
    `missing signed -1 token: ${csHtml}`
  );
  assert.ok(
    csHtml.includes('<span class="cs-tok-num">10–15m</span>'),
    `missing 10–15m range token: ${csHtml}`
  );
  assert.ok(
    csHtml.includes('<span class="cs-tok-num">10-15ms</span>'),
    `missing 10-15ms range token: ${csHtml}`
  );
  assert.ok(
    csHtml.includes("with OR AND NOT IF"),
    `ALL-CAPS OR AND NOT IF must not be colored: ${csHtml}`
  );
  assert.doesNotMatch(csHtml, /cs-tok-(?:kw|neg)">(?:OR|AND|NOT|IF)</);
  assert.ok(csHtml.includes("utf-8"), `utf-8 corrupted: ${csHtml}`);
  assert.ok(csHtml.includes("foo-1"), `foo-1 corrupted: ${csHtml}`);
  assert.ok(csHtml.includes("2026-12-08"), `ISO date corrupted: ${csHtml}`);

  // Nonbreaking whitespace \u00a0 preserved in shaped modes
  const nbspMd = "Keep 10\u00a0ms and A\u00a0B together.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(nbspMd, { layoutMode: mode });
    assert.ok(
      html.includes("\u00a0ms") && html.includes("A\u00a0B"),
      `mode=${mode} collapsed \u00a0 to ASCII space: ${html}`
    );
  }

  // Grapheme / CJK-aware visible width measurement
  assert.equal(pwa.measureVisibleWidth("界"), 2);
  assert.equal(pwa.measureVisibleWidth("👩‍💻"), 2);
  assert.equal(pwa.measureVisibleWidth("e\u0301"), 1);
  assert.equal(pwa.measureVisibleWidth("界👩‍💻e\u0301"), 5);

  // Decomposed e\u0301 counts as 1 column so 50 of them stay <= 56-col target width (single unsplit line)
  const decomposedSentence = "e\u0301".repeat(20) + " because " + "e\u0301".repeat(20);
  const decompLines = pwa.shapeParagraphClauses(decomposedSentence, "codeshape");
  assert.equal(
    decompLines.length,
    1,
    `decomposed e\u0301 overcounted width and split early: ${JSON.stringify(decompLines.map((l) => l.text))}`
  );
  assert.equal(decompLines[0].visibleLen, 49);

  // Wide CJK counts as 2 columns so 15 CJK chars + connector + 15 CJK chars exceeds 56-col target width and splits
  const cjkSentence = "界".repeat(15) + " because " + "界".repeat(15);
  const cjkLines = pwa.shapeParagraphClauses(cjkSentence, "codeshape");
  assert.ok(
    cjkLines.length >= 2,
    `wide CJK undercounted width and failed to split: ${JSON.stringify(cjkLines.map((l) => l.text))}`
  );
});

/* =========================================================================
 * 5. MULTI-SURFACE UX SUITE (D1 / D2 / D3 / D4 / PAGINATION / TRUST)
 * ========================================================================= */
test("D1 & Calm UX: no mobile bottom bar, deleted #returnBar/#needsYouStrip, 1-line #ambientPill, Layer 2 drawer, mobile rail close, and WCAG AA dark+light contrast", () => {
  const html = SHELL_HTML;
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");

  assert.ok(
    !html.includes("bottom-nav") && !html.includes("bottom-tab-bar"),
    "D1 forbids a mobile bottom navigation bar"
  );
  assert.ok(
    !html.includes('id="returnBar"') && !html.includes('id="returnSummary"'),
    "#returnBar and #returnSummary must be permanently deleted"
  );
  assert.ok(
    !css.includes(".return-bar") && !css.includes("#returnSummary"),
    ".return-bar CSS must be deleted"
  );
  assert.ok(
    !html.includes('id="needsYouStrip"'),
    "#needsYouStrip must be replaced by Ambient Pill + inline decision card"
  );
  assert.ok(
    !html.includes('id="headerStatusWrap"') && !html.includes('id="navAssistantDot"'),
    "redundant connected indicators must be deleted"
  );
  assert.ok(
    !html.includes('id="workModalBtn"') && !html.includes('id="headerStatePill"'),
    "redundant header Work/state chrome must be unified into #ambientPill"
  );
  assert.ok(html.includes('id="ambientPill"'), "canonical 1-line Ambient Activity Pill must exist");
  assert.ok(html.includes('id="activityDrawer"'), "Layer 2 Expandable Activity Drawer must exist");
  assert.ok(
    html.includes('id="railCloseBtn"'),
    "mobile rail drawer must include explicit close button"
  );
  assert.ok(
    html.includes('id="inlineWorkStepsItem"'),
    "menu must include Show inline work steps opt-in toggle"
  );
  assert.ok(html.includes('id="reconnectBanner"'), "tappable reconnect banner must exist");
  assert.ok(
    html.includes('id="draftConflictBar"') &&
      html.includes('id="draftKeepLocalBtn"') &&
      html.includes('id="draftUseRemoteBtn"')
  );
  assert.ok(
    html.includes('id="workDashboard"') &&
      html.includes('id="wdTabNow"') &&
      html.includes('id="wdTabRecent"')
  );
  assert.ok(html.includes('id="modelPickerPopover"') && html.includes('id="slashMenu"'));
  assert.ok(
    html.includes('id="reviewApproveBtn"'),
    "Review must provide a route back to the question"
  );

  const hexToLum = (hex) => {
    const c = hex.slice(1);
    const rgb = [0, 2, 4].map((o) => {
      const v = parseInt(c.slice(o, o + 2), 16) / 255;
      return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  };
  const ratio = (a, b) => {
    const la = hexToLum(a),
      lb = hexToLum(b);
    return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
  };

  for (const theme of ["dark", "light"]) {
    const match = css.match(new RegExp('\\[data-theme="' + theme + '"\\]\\s*\\{([\\s\\S]*?)\\}'));
    assert.ok(match, theme + " theme block missing");
    const block = match[1];
    const getVar = (name) => block.match(new RegExp(name + ":\\s*(#[0-9a-fA-F]{6})"))[1];
    const bg = getVar("--bg");
    for (const tok of [
      "--text",
      "--text-secondary",
      "--text-muted",
      "--accent-text",
      "--amber-text",
      "--danger-text",
    ]) {
      const val = getVar(tok);
      assert.ok(
        ratio(val, bg) >= 4.5,
        `${theme} ${tok} (${val}) on ${bg} contrast below 4.5:1 (${ratio(val, bg).toFixed(2)})`
      );
    }
  }
});

test("D2: adaptive Spaces grouping flattens at 1 Space, promotes to Space folders at >=2 Spaces, pins Needs-You globally, and distinguishes cancelled vs failed", () => {
  const singleSpaceWork = pwa.normalizeWork({
    spaces: [{ slug: "simple-agent", path: "/repo/simple-agent", label: "simple-agent" }],
    jobs: [
      {
        id: "dlg_1",
        title: "Needs approval",
        state: "needs_you",
        space_slug: "simple-agent",
        rev: 1,
      },
      { id: "dlg_2", title: "Running job", state: "running", space_slug: "simple-agent", rev: 1 },
    ],
  });
  const oneRes = pwa.groupWorkBySpaces(singleSpaceWork, {
    mode: "auto",
    spaces: singleSpaceWork.spaces,
  });
  assert.equal(oneRes.effectiveMode, "status");
  assert.equal(oneRes.canToggleSpaces, false);
  assert.equal(oneRes.needs_you.length, 1);

  const multiSpaceWork = pwa.normalizeWork({
    spaces: [
      { slug: "simple-agent", path: "/repo/simple-agent", label: "simple-agent" },
      { slug: "homelab", path: "/repo/homelab", label: "homelab" },
    ],
    jobs: [
      { id: "dlg_10", title: "Urgent question", state: "needs_you", space_slug: "homelab", rev: 2 },
      { id: "dlg_11", title: "Build UI", state: "running", space_slug: "simple-agent", rev: 1 },
      {
        id: "dlg_12",
        title: "Aborted task",
        state: "failed",
        is_cancelled: true,
        outcome_kind: "cancelled",
        space_slug: "homelab",
        rev: 3,
      },
      {
        id: "dlg_13",
        title: "Broken test",
        state: "failed",
        is_cancelled: false,
        outcome_kind: "failed",
        space_slug: "simple-agent",
        rev: 1,
      },
    ],
  });
  const multiRes = pwa.groupWorkBySpaces(multiSpaceWork, {
    mode: "auto",
    spaces: multiSpaceWork.spaces,
  });
  assert.equal(multiRes.effectiveMode, "spaces");
  assert.equal(multiRes.canToggleSpaces, true);
  assert.equal(multiRes.needs_you.length, 1, "needs_you must remain pinned outside Space folders");
  assert.equal(multiRes.folders.length, 2);
  // Needs-you job must NOT be duplicated inside folder jobs
  const folderIds = multiRes.folders.flatMap((f) => f.jobs.map((j) => j.id));
  assert.ok(!folderIds.includes("dlg_10"));

  // Explicit toggle back to status works
  const toggled = pwa.groupWorkBySpaces(multiSpaceWork, {
    mode: "status",
    spaces: multiSpaceWork.spaces,
  });
  assert.equal(toggled.effectiveMode, "status");

  // Cancelled vs failed distinction
  const cancelledJob = multiSpaceWork.jobs.find((j) => j.id === "dlg_12");
  const failedJob = multiSpaceWork.jobs.find((j) => j.id === "dlg_13");
  assert.equal(pwa.isJobCancelled(cancelledJob), true);
  assert.equal(pwa.jobDisplayState(cancelledJob), "cancelled");
  assert.equal(pwa.stateLabel(cancelledJob.state, cancelledJob), "cancelled");
  assert.equal(pwa.isJobCancelled(failedJob), false);
  assert.equal(pwa.jobDisplayState(failedJob), "failed");
  assert.equal(pwa.stateLabel(failedJob.state, failedJob), "failed");
});

test("D3: Work Dashboard filters Now | Recent lanes with space:/area: tokens and separates Cancelled from Failed", () => {
  const work = pwa.normalizeWork({
    jobs: [
      { id: "dlg_1", title: "Deploy proxy", state: "needs_you", space_slug: "homelab" },
      { id: "dlg_2", title: "Fix parser", state: "running", space_slug: "simple-agent" },
      { id: "dlg_3", title: "Nightly check", state: "scheduled", space_slug: "homelab" },
      { id: "dlg_4", title: "Ready PR", state: "ready", space_slug: "simple-agent" },
      {
        id: "dlg_5",
        title: "Stopped run",
        state: "failed",
        is_cancelled: true,
        outcome_kind: "cancelled",
        space_slug: "homelab",
      },
      {
        id: "dlg_6",
        title: "Crash bug",
        state: "failed",
        is_cancelled: false,
        outcome_kind: "failed",
        space_slug: "simple-agent",
      },
    ],
  });

  const nowHomelab = pwa.filterWorkDashboardJobs(work, { tab: "now", query: "space:homelab" });
  assert.deepEqual(
    nowHomelab.lanes.map((l) => l.id),
    ["needs_you", "waiting"]
  );
  assert.deepEqual(
    nowHomelab.jobs.map((j) => j.id),
    ["dlg_1", "dlg_3"]
  );

  const areaQuery = pwa.filterWorkDashboardJobs(work, {
    tab: "now",
    query: "area:simple-agent parser",
  });
  assert.deepEqual(
    areaQuery.jobs.map((j) => j.id),
    ["dlg_2"]
  );

  const recentAll = pwa.filterWorkDashboardJobs(work, { tab: "recent", query: "" });
  assert.deepEqual(
    recentAll.lanes.map((l) => l.id),
    ["ready", "failed", "cancelled"]
  );
  assert.deepEqual(
    recentAll.lanes.find((l) => l.id === "cancelled").jobs.map((j) => j.id),
    ["dlg_5"]
  );
  assert.deepEqual(
    recentAll.lanes.find((l) => l.id === "failed").jobs.map((j) => j.id),
    ["dlg_6"]
  );
});

test("D4: Web/Mobile auto-folds >=3 consecutive completed tool cards while keeping live and failed cards expanded", () => {
  const mkTool = (id, state, elapsed_ms) => ({
    id,
    role: "tool",
    text: "step " + id,
    tool_card: { tool_name: "bash", command: "echo " + id, state, elapsed_ms },
  });

  const entries = [
    { id: 1, role: "user", text: "Run checks" },
    mkTool(2, "success", 400),
    mkTool(3, "success", 600),
    mkTool(4, "success", 500),
    mkTool(5, "error", 200),
    mkTool(6, "success", 100),
    mkTool(7, "success", 100),
    mkTool(8, "running", 0),
    { id: 9, role: "assistant", text: "Done." },
  ];

  const segs = pwa.buildStreamSegments(entries);
  assert.equal(segs[0].kind, "entry");
  assert.equal(segs[1].kind, "tool_group");
  assert.equal(segs[1].count, 3);
  assert.equal(segs[1].totalDurationMs, 1500);
  assert.equal(segs[1].errorCount, 0);
  // Error card stays individual and expanded
  assert.equal(segs[2].kind, "entry");
  assert.equal(segs[2].entry.id, 5);
  // Run of only 2 completed tools stays individual
  assert.equal(segs[3].kind, "entry");
  assert.equal(segs[3].entry.id, 6);
  assert.equal(segs[4].kind, "entry");
  assert.equal(segs[4].entry.id, 7);
  // Running card stays individual
  assert.equal(segs[5].kind, "entry");
  assert.equal(segs[5].entry.id, 8);
  assert.equal(segs[6].kind, "entry");
  assert.equal(segs[6].entry.id, 9);
});

test("Transcript pagination, surface presence, metadata_update, remote resolution, draft conflict origin, and slash commands", () => {
  const store = pwa.createStore("web-phone-1");
  const snapRes = pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 10,
    model: "openai/gpt-4o",
    effort: "medium",
    has_more: true,
    oldest_cursor: "51",
    entries: [
      { id: 51, role: "user", text: "Recent question" },
      { id: 52, role: "assistant", text: "Recent answer" },
    ],
    spaces: [{ slug: "simple-agent", path: "/repo/simple-agent", label: "simple-agent" }],
    surfaces: [
      { client_id: "tui-1", kind: "tui", label: "Mac TUI" },
      { client_id: "web-phone-1", kind: "web_mobile", label: "Mobile Web" },
    ],
    surface_count: 2,
    work: { jobs: [{ id: "dlg_7", title: "Review PR", state: "needs_you", rev: 1 }] },
    draft: { text: "", cursor: 0, rev: 1, origin_client_id: "tui-1", origin_label: "Mac TUI" },
  });
  assert.ok(snapRes.changed.includes("presence"));
  assert.equal(store.transcriptHasMore, true);
  assert.equal(store.transcriptOldestCursor, "51");
  assert.equal(store.surfaceCount, 2);
  assert.deepEqual(
    store.surfaces.map((surface) => surface.client_id),
    ["tui-1", "web-phone-1"]
  );

  // Prepend earlier transcript page (deduplicating overlap on id 51)
  const pageRes = pwa.prependTranscriptPage(store, {
    entries: [
      { id: 49, role: "user", text: "Earlier user" },
      { id: 50, role: "assistant", text: "Earlier assistant" },
      { id: 51, role: "user", text: "Recent question" },
    ],
    has_more: false,
    oldest_cursor: null,
  });
  assert.equal(pageRes.added, 2);
  assert.deepEqual(
    store.entries.map((e) => e.id),
    [49, 50, 51, 52]
  );
  assert.equal(store.transcriptHasMore, false);

  // Remote surface resolution emits resolution payload for optimistic ghost clear
  const workRes = pwa.applyServerEvent(store, {
    type: "work_update",
    seq: 11,
    jobs: [{ id: "dlg_7", title: "Review PR", state: "running", rev: 2 }],
    resolution: {
      delegation_id: "dlg_7",
      action: "approved",
      surface_kind: "tui",
      surface_label: "Mac TUI",
      client_id: "tui-1",
    },
  });
  assert.ok(workRes.resolution);
  assert.equal(workRes.resolution.is_remote, true);
  assert.equal(workRes.resolution.surface_label, "Mac TUI");

  // Live metadata_update syncs model/effort
  const metaRes = pwa.applyServerEvent(store, {
    type: "metadata_update",
    seq: 12,
    model: "openai/gpt-5",
    effort: "high",
  });
  assert.ok(metaRes.changed.includes("meta"));
  assert.equal(store.model, "openai/gpt-5");
  assert.equal(store.effort, "high");

  // Draft conflict preserves origin_label for inline Keep Local / Use Remote bar
  pwa.setLocalDraft(store, "my phone draft", 14);
  const conflictRes = pwa.applyServerEvent(store, {
    type: "draft_update",
    seq: 13,
    text: "mac tui edit",
    cursor: 12,
    rev: 2,
    origin_client_id: "tui-1",
    origin_label: "Mac TUI",
  });
  assert.ok(conflictRes.draftConflict);
  assert.equal(store.draft.conflict, true);
  assert.equal(store.draft.conflict_info.origin_label, "Mac TUI");
  assert.equal(store.draft.conflict_info.server_text, "mac tui edit");

  // Slash command matching
  const m1 = pwa.matchSlashCommands("/mod", 4);
  assert.ok(m1 && m1.items.some((c) => c.name === "/model"));
  assert.equal(pwa.matchSlashCommands("hello /model", 12), null);
  assert.equal(pwa.matchSlashCommands("/model\nline2", 6), null);
});

/* =========================================================================
 * 7. ASTRA QA P1 REGRESSION SUITE (10 P1 FIXES + HANDOFF COPY POLISH)
 * ========================================================================= */
function createAppTestHarness(opts = {}) {
  const fetchHandler =
    opts.fetch ||
    (async () => ({
      ok: true,
      status: 200,
      async json() {
        return {};
      },
    }));
  const sentOps = [];
  let wsConnected = opts.wsConnected !== false;

  const decodeEntities = (s) =>
    String(s || "")
      .replace(/&quot;/g, '"')
      .replace(/&#39;/g, "'")
      .replace(/&lt;/g, "<")
      .replace(/&gt;/g, ">")
      .replace(/&amp;/g, "&");

  const VOID_TAGS = new Set(["input", "br", "hr", "img", "meta", "link"]);

  function createClassList(el) {
    const getSet = () =>
      new Set(
        String(el.className || "")
          .split(/\s+/)
          .filter(Boolean)
      );
    const save = (set) => {
      el.className = Array.from(set).join(" ");
    };
    return {
      add(...cls) {
        const s = getSet();
        for (const c of cls) if (c) s.add(c);
        save(s);
      },
      remove(...cls) {
        const s = getSet();
        for (const c of cls) s.delete(c);
        save(s);
      },
      contains(c) {
        return getSet().has(c);
      },
      toggle(c, force) {
        const s = getSet();
        const next = typeof force === "boolean" ? force : !s.has(c);
        if (next) s.add(c);
        else s.delete(c);
        save(s);
        return next;
      },
    };
  }

  function matchSingleSelector(el, sel) {
    let s = sel.trim();
    if (!s || !el || el.nodeType !== 1) return false;
    const tagMatch = /^([a-z][a-z0-9-]*)/i.exec(s);
    if (tagMatch) {
      if (el.tagName.toLowerCase() !== tagMatch[1].toLowerCase()) return false;
      s = s.slice(tagMatch[0].length);
    }
    const idMatch = /#([a-zA-Z0-9_-]+)/g;
    let m;
    while ((m = idMatch.exec(s))) {
      if (el.id !== m[1]) return false;
    }
    s = s.replace(/#[a-zA-Z0-9_-]+/g, "");
    const attrRe = /\[([a-zA-Z0-9_-]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]/g;
    while ((m = attrRe.exec(s))) {
      const attrName = m[1];
      const expected = m[2] != null ? m[2] : m[3] != null ? m[3] : m[4];
      const actual = el.getAttribute(attrName);
      if (expected == null) {
        if (actual == null) return false;
      } else {
        const unescaped = expected.replace(/\\(.)/g, "$1");
        if (actual !== unescaped) return false;
      }
    }
    s = s.replace(attrRe, "");
    const clsRe = /\.([a-zA-Z0-9_-]+)/g;
    while ((m = clsRe.exec(s))) {
      if (!el.classList.contains(m[1])) return false;
    }
    return true;
  }

  function matchesSelector(el, selector) {
    return String(selector || "")
      .split(",")
      .some((part) => {
        const tokens = (part.trim().match(/(?:[^\s\[]|\[[^\]]*\])+/g) || []).filter(Boolean);
        if (tokens.length === 0) return false;
        if (!matchSingleSelector(el, tokens[tokens.length - 1])) return false;
        let cur = el.parentNode;
        for (let i = tokens.length - 2; i >= 0; i--) {
          while (cur && !matchSingleSelector(cur, tokens[i])) cur = cur.parentNode;
          if (!cur) return false;
          cur = cur.parentNode;
        }
        return true;
      });
  }

  const byId = new Map();
  let activeElement = null;

  function parseHtmlInto(parent, html) {
    parent.children = [];
    parent._nodes = [];
    parent._text = "";
    const raw = String(html || "");
    const stack = [parent];
    const tokenRe = /<\/?([a-z][a-z0-9-]*)([^>]*)>|([^<]+)/gi;
    let m;
    while ((m = tokenRe.exec(raw))) {
      const cur = stack[stack.length - 1];
      if (m[3] != null) {
        const txt = decodeEntities(m[3]);
        cur._text = (cur._text || "") + txt;
        cur._nodes.push(txt);
        continue;
      }
      const isClose = m[0].startsWith("</");
      const tag = m[1].toLowerCase();
      if (isClose) {
        for (let i = stack.length - 1; i >= 1; i--) {
          if (stack[i].tagName.toLowerCase() === tag) {
            stack.length = i;
            break;
          }
        }
        continue;
      }
      const attrStr = m[2] || "";
      const selfClosing = attrStr.trim().endsWith("/") || VOID_TAGS.has(tag);
      const child = makeEl(tag);
      const attrRe = /([a-zA-Z0-9_:-]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\s"'>/]+)))?/g;
      let am;
      while ((am = attrRe.exec(attrStr))) {
        const k = am[1];
        if (k === "/") continue;
        const v =
          am[2] != null
            ? decodeEntities(am[2])
            : am[3] != null
              ? decodeEntities(am[3])
              : am[4] != null
                ? decodeEntities(am[4])
                : "";
        child.setAttribute(k, v);
      }
      cur.appendChild(child);
      if (!selfClosing) stack.push(child);
    }
  }

  function makeEl(tag, id) {
    const attrs = new Map();
    const listeners = new Map();
    const el = {
      nodeType: 1,
      tagName: String(tag || "div").toUpperCase(),
      parentNode: null,
      children: [],
      _nodes: [],
      style: {},
      disabled: false,
      _value: "",
      _text: "",
      _rawInnerHtml: "",
      scrollHeight: 400,
      scrollTop: 0,
      clientHeight: 400,
      get id() {
        return attrs.get("id") || "";
      },
      set id(v) {
        const old = attrs.get("id");
        if (old && byId.get(old) === el) byId.delete(old);
        if (v) {
          attrs.set("id", String(v));
          byId.set(String(v), el);
        } else attrs.delete("id");
      },
      get className() {
        return attrs.get("class") || "";
      },
      set className(v) {
        attrs.set("class", String(v || ""));
      },
      get value() {
        return this._value;
      },
      set value(v) {
        this._value = String(v == null ? "" : v);
      },
      get name() {
        return attrs.get("name") || "";
      },
      set name(v) {
        attrs.set("name", String(v || ""));
      },
      get type() {
        return attrs.get("type") || "";
      },
      set type(v) {
        attrs.set("type", String(v || ""));
      },
      get placeholder() {
        return attrs.get("placeholder") || "";
      },
      set placeholder(v) {
        attrs.set("placeholder", String(v || ""));
      },
      get autocomplete() {
        return attrs.get("autocomplete") || "";
      },
      set autocomplete(v) {
        attrs.set("autocomplete", String(v || ""));
      },
      get firstElementChild() {
        return this.children[0] || null;
      },
      get nextElementSibling() {
        if (!this.parentNode) return null;
        const idx = this.parentNode.children.indexOf(this);
        return idx >= 0 ? this.parentNode.children[idx + 1] || null : null;
      },
      get textContent() {
        if (this._nodes && this._nodes.length > 0) {
          return this._nodes.map((n) => (typeof n === "string" ? n : n.textContent)).join("");
        }
        if (this.children.length === 0) return this._text || "";
        return (this._text || "") + this.children.map((c) => c.textContent).join("");
      },
      set textContent(v) {
        this.children = [];
        this._text = String(v == null ? "" : v);
        this._nodes = this._text ? [this._text] : [];
        this._rawInnerHtml = this._text;
      },
      get innerHTML() {
        return this._rawInnerHtml;
      },
      set innerHTML(val) {
        this._rawInnerHtml = String(val == null ? "" : val);
        parseHtmlInto(this, this._rawInnerHtml);
      },
      getAttribute(k) {
        if (k === "value" && this.tagName === "INPUT") return this._value;
        return attrs.has(k) ? attrs.get(k) : null;
      },
      setAttribute(k, v) {
        const str = String(v == null ? "" : v);
        if (k === "id") {
          this.id = str;
          return;
        }
        if (k === "class") {
          attrs.set("class", str);
          return;
        }
        if (k === "value" && this.tagName === "INPUT") {
          this._value = str;
        }
        if (k === "disabled") {
          this.disabled = true;
        }
        attrs.set(k, str);
      },
      removeAttribute(k) {
        if (k === "id") {
          this.id = "";
          return;
        }
        if (k === "disabled") this.disabled = false;
        attrs.delete(k);
      },
      appendChild(child) {
        if (child.parentNode && child.parentNode.children) {
          const idx = child.parentNode.children.indexOf(child);
          if (idx >= 0) child.parentNode.children.splice(idx, 1);
          const nIdx = child.parentNode._nodes.indexOf(child);
          if (nIdx >= 0) child.parentNode._nodes.splice(nIdx, 1);
        }
        child.parentNode = this;
        this.children.push(child);
        this._nodes.push(child);
        return child;
      },
      insertBefore(child, ref) {
        if (child.parentNode && child.parentNode.children) {
          const oldIdx = child.parentNode.children.indexOf(child);
          if (oldIdx >= 0) child.parentNode.children.splice(oldIdx, 1);
          const oldN = child.parentNode._nodes.indexOf(child);
          if (oldN >= 0) child.parentNode._nodes.splice(oldN, 1);
        }
        child.parentNode = this;
        if (!ref) {
          this.children.push(child);
          this._nodes.push(child);
        } else {
          const idx = this.children.indexOf(ref);
          if (idx >= 0) this.children.splice(idx, 0, child);
          else this.children.push(child);
          const nIdx = this._nodes.indexOf(ref);
          if (nIdx >= 0) this._nodes.splice(nIdx, 0, child);
          else this._nodes.push(child);
        }
        return child;
      },
      removeChild(child) {
        const idx = this.children.indexOf(child);
        if (idx >= 0) {
          this.children.splice(idx, 1);
          child.parentNode = null;
        }
        const nIdx = this._nodes.indexOf(child);
        if (nIdx >= 0) this._nodes.splice(nIdx, 1);
        return child;
      },
      remove() {
        if (this.parentNode) this.parentNode.removeChild(this);
        if (activeElement === this) activeElement = null;
      },
      replaceWith(next) {
        if (!this.parentNode) return;
        this.parentNode.insertBefore(next, this);
        this.remove();
      },
      contains(node) {
        let cur = node;
        while (cur) {
          if (cur === this) return true;
          cur = cur.parentNode;
        }
        return false;
      },
      matches(sel) {
        return matchesSelector(this, sel);
      },
      closest(sel) {
        let cur = this;
        while (cur) {
          if (matchesSelector(cur, sel)) return cur;
          cur = cur.parentNode;
        }
        return null;
      },
      querySelectorAll(sel) {
        const out = [];
        const walk = (node) => {
          for (const c of node.children) {
            if (matchesSelector(c, sel)) out.push(c);
            walk(c);
          }
        };
        walk(this);
        return out;
      },
      querySelector(sel) {
        return this.querySelectorAll(sel)[0] || null;
      },
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      dispatchEvent(ev) {
        const event = Object.assign(
          {
            target: this,
            currentTarget: this,
            defaultPrevented: false,
            _stopped: false,
            preventDefault() {
              this.defaultPrevented = true;
            },
            stopPropagation() {
              this._stopped = true;
            },
          },
          ev
        );
        let cur = this;
        while (cur && !event._stopped) {
          event.currentTarget = cur;
          const list = cur._listeners.get(event.type) || [];
          for (const fn of list) fn.call(cur, event);
          cur = cur.parentNode;
        }
        return event;
      },
      focus() {
        activeElement = this;
      },
      scrollTo(optsOrX, y) {
        if (optsOrX && typeof optsOrX === "object" && typeof optsOrX.top === "number") {
          this.scrollTop = optsOrX.top;
        } else if (typeof y === "number") {
          this.scrollTop = y;
        }
      },
      _listeners: listeners,
    };
    el.classList = createClassList(el);
    if (id) el.id = id;
    return el;
  }

  const root = opts.fullShell ? makeEl("body") : makeEl("div", "app");
  if (opts.fullShell) root.innerHTML = SHELL_HTML.split("<body>")[1].split("</body>")[0];
  const ids = opts.fullShell
    ? []
    : [
        ["div", "mainPane"],
        ["div", "stream"],
        ["div", "streamInner"],
        ["div", "composerDock"],
        ["textarea", "composerInput"],
        ["button", "sendBtn"],
        ["div", "failedQueueDock"],
        ["div", "workDashboard"],
        ["button", "wdTabNow"],
        ["button", "wdTabRecent"],
        ["span", "wdTabNowCount"],
        ["span", "wdTabRecentCount"],
        ["input", "wdSearchInput"],
        ["div", "wdSpaceBar"],
        ["div", "wdSplit"],
        ["div", "wdListPane"],
        ["div", "wdDetailPane"],
        ["div", "reviewBackdrop"],
        ["div", "reviewTabs"],
        ["div", "reviewStage"],
        ["div", "reviewFooter"],
        ["span", "reviewAttachedCount"],
        ["span", "reviewDraftHint"],
        ["button", "reviewApproveBtn"],
        ["div", "toast"],
        ["span", "headerTitle"],
        ["span", "headerMeta"],
        ["button", "jumpLatestBtn"],
      ];
  for (const [tag, id] of ids) {
    const el = makeEl(tag, id);
    if (id === "streamInner") byId.get("stream").appendChild(el);
    else if (id === "wdListPane" || id === "wdDetailPane") byId.get("wdSplit").appendChild(el);
    else if (id === "wdSplit" || id === "wdSpaceBar") byId.get("workDashboard").appendChild(el);
    else if (id === "reviewTabs" || id === "reviewStage" || id === "reviewFooter")
      byId.get("reviewBackdrop").appendChild(el);
    else if (id === "reviewApproveBtn" || id === "reviewAttachedCount" || id === "reviewDraftHint")
      byId.get("reviewFooter").appendChild(el);
    else root.appendChild(el);
  }

  if (opts.withRail) {
    // Use the actual shared sidebar markup for both desktop and drawer tests.
    const html = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
    const rail = makeEl("div");
    rail.innerHTML = html.match(/<aside[^>]+id="rail"[\s\S]*?<\/aside>/)[0];
    root.insertBefore(rail.firstElementChild, root.firstElementChild);
    const header = makeEl("div");
    header.innerHTML = html.match(/<button[^>]+id="railToggleBtn"[\s\S]*?<\/button>/)[0];
    byId.get("mainPane").appendChild(header.firstElementChild);
    const clusterMatch = html.match(
      /<div[^>]+id="clusterSheetBackdrop"[\s\S]*?<\/div>\s*<\/div>\s*<\/div>/
    );
    if (clusterMatch) {
      const wrap = makeEl("div");
      wrap.innerHTML = clusterMatch[0];
      root.appendChild(wrap.firstElementChild);
    }
    const artMatch = html.match(
      /<div[^>]+id="artifactDrawerBackdrop"[\s\S]*?<\/div>\s*<\/div>\s*<\/div>/
    );
    if (artMatch) {
      const wrap = makeEl("div");
      wrap.innerHTML = artMatch[0];
      root.appendChild(wrap.firstElementChild);
    }
  }

  const doc = {
    body: root,
    documentElement: Object.assign(makeEl("html"), {
      style: { setProperty() {}, removeProperty() {} },
    }),
    get activeElement() {
      return activeElement;
    },
    getElementById(id) {
      return byId.get(id) || null;
    },
    createElement(tag) {
      return makeEl(tag);
    },
    querySelector(sel) {
      return root.querySelector(sel);
    },
    querySelectorAll(sel) {
      return root.querySelectorAll(sel);
    },
    addEventListener(type, fn) {
      root.addEventListener(type, fn);
    },
  };

  const storage = new Map();
  const winListeners = new Map();
  const initParsed = new URL(opts.initialUrl || "/", "https://example.test");
  const historyEntries = [
    { url: initParsed.pathname + initParsed.search, hash: initParsed.hash || "", state: null },
  ];
  let historyIndex = 0;
  let pushCount = 0;
  let replaceCount = 0;

  function currentHistoryUrl() {
    return new URL(historyEntries[historyIndex].url, "https://example.test");
  }

  const win = {
    innerWidth: opts.innerWidth || 1280,
    innerHeight: opts.innerHeight || 800,
    navigator: opts.navigator || { onLine: true },
    WebSocket: opts.WebSocket,
    location: {
      protocol: "https:",
      host: "example.test",
      get pathname() {
        return currentHistoryUrl().pathname;
      },
      get search() {
        return currentHistoryUrl().search;
      },
      get hash() {
        return historyEntries[historyIndex].hash;
      },
      set hash(v) {
        historyEntries[historyIndex].hash = String(v || "");
      },
    },
    history: {
      get length() {
        return historyEntries.length;
      },
      get state() {
        return historyEntries[historyIndex].state;
      },
      pushState(state, _title, url) {
        pushCount += 1;
        const u = new URL(url, "https://example.test");
        historyEntries.splice(historyIndex + 1);
        historyEntries.push({
          url: u.pathname + u.search,
          hash: u.hash || "",
          state: state ?? null,
        });
        historyIndex = historyEntries.length - 1;
      },
      replaceState(state, _title, url) {
        replaceCount += 1;
        const u = new URL(url, "https://example.test");
        historyEntries[historyIndex] = {
          url: u.pathname + u.search,
          hash: u.hash || "",
          state: state ?? null,
        };
      },
      back() {
        if (historyIndex <= 0) return false;
        historyIndex -= 1;
        win.dispatchEvent({ type: "popstate", state: historyEntries[historyIndex].state });
        return true;
      },
      forward() {
        if (historyIndex >= historyEntries.length - 1) return false;
        historyIndex += 1;
        win.dispatchEvent({ type: "popstate", state: historyEntries[historyIndex].state });
        return true;
      },
    },
    localStorage: {
      getItem(k) {
        return storage.has(k) ? storage.get(k) : null;
      },
      setItem(k, v) {
        storage.set(k, String(v));
      },
      removeItem(k) {
        storage.delete(k);
      },
    },
    fetch: fetchHandler,
    setTimeout(fn) {
      return 1;
    },
    clearTimeout() {},
    setInterval() {
      return 1;
    },
    clearInterval() {},
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, []);
      winListeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      if (!winListeners.has(type)) return;
      winListeners.set(
        type,
        winListeners.get(type).filter((x) => x !== fn)
      );
    },
    dispatchEvent(ev) {
      const list = winListeners.get(ev.type) || [];
      for (const fn of list) fn.call(win, ev);
    },
  };

  const app = pwa.createApp(win, doc);
  if (opts.WebSocket || opts.boot) {
    app.boot();
  } else {
    app._setSocketForTest({
      get readyState() {
        return wsConnected ? 1 : 3;
      },
      send(raw) {
        sentOps.push(JSON.parse(raw));
      },
    });
    app.bindEvents();
  }

  return {
    app,
    doc,
    win,
    sentOps,
    history: {
      get entries() {
        return historyEntries.map((e) => e.url);
      },
      get index() {
        return historyIndex;
      },
      get pushCount() {
        return pushCount;
      },
      get replaceCount() {
        return replaceCount;
      },
      back() {
        return win.history.back();
      },
      forward() {
        return win.history.forward();
      },
    },
    setWsConnected(v) {
      wsConnected = v;
    },
  };
}

test("the desktop sidebar and mobile drawer show Scheduled once in Spaces and Status", () => {
  for (const width of [1280, 390]) {
    const { app, doc, win } = createAppTestHarness({ withRail: true });
    const el = (id) => doc.getElementById(id);
    win.innerWidth = width;
    if (width < 860) {
      el("app").classList.add("rail-collapsed");
      el("railToggleBtn").dispatchEvent({ type: "click" });
      assert.equal(el("railToggleBtn").getAttribute("aria-expanded"), "true");
      assert.equal(el("rail").inert, false);
    }

    app.handleIncomingEvent({
      type: "work_update",
      jobs: [
        { id: "dlg_1", state: "running", space_slug: "alpha" },
        { id: "dlg_2", state: "waiting", space_slug: "beta" },
        { id: "dlg_3", state: "scheduled", space_slug: "beta", updated_at_ms: 100 },
        { id: "dlg_4", state: "needs_you", own_state: "scheduled", space_slug: "alpha" },
        { id: "dlg_5", state: "ready", space_slug: "alpha" },
      ],
      wakes: [
        { id: "dlg_3", space_slug: "beta" },
        { id: "wake_1", title: "Nightly check", space_slug: "wake-only", updated_at_ms: 200 },
        { id: "wake_1", title: "Nightly check", space_slug: "wake-only", updated_at_ms: 200 },
      ],
    });

    const idsIn = (container) =>
      Array.from(container.querySelectorAll("[data-delegation-id]"), (row) =>
        row.getAttribute("data-delegation-id")
      );
    const checkScheduled = () => {
      assert.equal(el("railScheduledSection").closest("aside"), el("rail"));
      assert.match(
        el("railScheduledSection").querySelector(".rail-section-label").textContent,
        /Scheduled/
      );
      assert.equal(el("railScheduledSection").classList.contains("hidden"), false);
      assert.equal(el("railScheduledCount").textContent, "2");
      assert.deepEqual(idsIn(el("railScheduledList")), ["wake_1", "dlg_3"]);
      assert.deepEqual(idsIn(el("rail")).sort(), [
        "dlg_1",
        "dlg_2",
        "dlg_3",
        "dlg_4",
        "dlg_5",
        "wake_1",
      ]);
      assert.deepEqual(idsIn(el("railNeedsYouList")), ["dlg_4"]);
    };

    assert.equal(el("railGroupCaption").textContent, "Spaces");
    assert.deepEqual(idsIn(el("railSpacesList")), ["dlg_1", "dlg_5", "dlg_2"]);
    assert.equal(
      el("railSpacesList").querySelector('[data-space-slug="beta"] .rail-count').textContent,
      "1"
    );
    checkScheduled();

    el("railGroupToggleBtn").dispatchEvent({ type: "click" });
    assert.equal(el("railGroupCaption").textContent, "Status");
    assert.equal(el("railWaitingCount").textContent, "1");
    assert.deepEqual(idsIn(el("railActiveList")), ["dlg_1"]);
    assert.deepEqual(idsIn(el("railWaitingList")), ["dlg_2"]);
    assert.deepEqual(idsIn(el("railRecentList")), ["dlg_5"]);
    checkScheduled();
  }
});

test("stale wake controls refresh without replaying until the user clicks again", async () => {
  for (const recurring of [false, true]) {
    for (const action of ["run_now", "snooze", "drop"]) {
      const posts = [];
      const wake = {
        id: "dlg_1",
        title: "Check backups",
        state: "scheduled",
        workflow: { wake: { trigger: recurring ? { every_ms: 60000 } : { run_after_ms: 60000 } } },
        actions: { run_now: true, snooze: true, cancel: true, drop: false },
      };
      const { app, doc } = createAppTestHarness({
        withRail: true,
        fetch: async (url, init) => {
          if (url === "/api/wake") {
            posts.push(JSON.parse(init.body));
            if (posts.length === 1) {
              return { ok: false, status: 409, json: async () => ({ error: "stale_revision" }) };
            }
            return { ok: true, status: 200, json: async () => ({ ok: true }) };
          }
          const rev = posts.length;
          return {
            ok: true,
            status: 200,
            json: async () => ({ delegation: { ...wake, rev, guard: { rev } } }),
          };
        },
      });
      const el = (id) => doc.getElementById(id);
      const button = () => el("streamInner").querySelector(`[data-wake-action="${action}"]`);
      app.handleIncomingEvent({ type: "work_update", jobs: [{ ...wake, rev: 0 }] });
      el("railScheduledList")
        .querySelector('[data-delegation-id="dlg_1"]')
        .dispatchEvent({ type: "click" });
      await new Promise(setImmediate);
      button().dispatchEvent({ type: "click" });
      await new Promise(setImmediate);
      assert.equal(posts.length, 1);
      assert.equal(posts[0].action, action);
      assert.equal(posts[0].rev, 0);
      assert.equal(el("toast").textContent, "Delegation changed elsewhere — refreshed");
      assert.equal(button().getAttribute("data-rev"), "1");
      button().dispatchEvent({ type: "click" });
      await new Promise(setImmediate);
      assert.deepEqual(posts[1], { ...posts[0], rev: 1 });
      assert.equal(posts.length, 2);
      assert.equal(el("toast").textContent, "Wake " + action.replace("_", " "));
    }
  }
});

test("a wake remains accessible and moves out of Scheduled when a work update makes it active", () => {
  for (const mode of ["status", "spaces"]) {
    const { app, doc } = createAppTestHarness({ withRail: true });
    const el = (id) => doc.getElementById(id);
    app.store.railGroupMode = mode;
    const wake = { id: "dlg_1", title: "Check the backups", space_slug: "alpha", rev: 1 };
    app.handleIncomingEvent(
      mode === "spaces"
        ? { type: "work_update", wakes: [wake] }
        : { type: "work_update", jobs: [{ ...wake, state: "scheduled" }] }
    );
    assert.equal(el("railGroupBar").classList.contains("hidden"), true);
    assert.equal(el("railScheduledCount").textContent, "1");
    const row = el("railScheduledList").querySelector('[data-delegation-id="dlg_1"]');
    row.dispatchEvent({ type: "click" });
    assert.deepEqual(app.store.activeThread, { type: "delegation", id: "dlg_1" });
    assert.equal(el("headerTitle").textContent, "Check the backups");
    const actions = el("streamInner").querySelectorAll('[data-action="wake-control"]');
    assert.deepEqual(
      actions.map((btn) => btn.getAttribute("data-wake-action")),
      ["run_now", "snooze", "drop"]
    );

    for (const [state, rev] of [
      ["queued", 2],
      ["running", 3],
    ]) {
      app.handleIncomingEvent({
        type: "work_update",
        jobs: [{ ...wake, state, rev }],
        wakes: [{ id: "dlg_1" }], // A job's current state wins over a mirrored wake entry.
      });
      assert.equal(el("railScheduledSection").classList.contains("hidden"), true);
      assert.equal(el("railScheduledCount").textContent, "0");
      assert.equal(el("railScheduledList").children.length, 0);
      const rows = el("rail").querySelectorAll('[data-delegation-id="dlg_1"]');
      assert.equal(rows.length, 1);
      assert.ok(rows[0].closest(mode === "spaces" ? "#railSpacesList" : "#railActiveList"));
      assert.equal(rows[0].classList.contains("active"), true);
      assert.equal(el("streamInner").querySelector('[data-action="wake-control"]'), null);
    }
  }
});

test("Remote clients joining or leaving do not show in the shell or trigger the tab's reconnect banner", async () => {
  for (const innerWidth of [1280, 390]) {
    const sockets = [];
    class FakeWebSocket {
      constructor() {
        sockets.push(this);
      }
      receive(msg) {
        this.onmessage({ data: JSON.stringify(msg) });
      }
    }
    const { app, doc } = createAppTestHarness({
      fullShell: true,
      innerWidth,
      WebSocket: FakeWebSocket,
    });
    await new Promise(setImmediate);
    assert.equal(sockets.length, 1);
    const socket = sockets[0];
    socket.onopen();

    const banner = doc.getElementById("reconnectBanner");
    const diagnostic = doc.getElementById("menuConnMeta");
    const railToggle = doc.getElementById("railToggleBtn");
    const local = {
      client_id: app.store.clientId,
      kind: innerWidth < 768 ? "web_mobile" : "web_desktop",
      label: "This tab",
    };
    const remote = { client_id: "remote-client", kind: "tui", label: "Remote client label" };
    for (const [type, surfaces] of [
      ["snapshot", [local, remote]],
      ["presence_update", [local]],
      ["presence_update", [local, remote]],
    ]) {
      socket.receive({ type, surface_count: surfaces.length, surfaces });
      assert.equal(app.store.surfaceCount, surfaces.length);
      assert.deepEqual(app.store.surfaces, surfaces);
      assert.ok(
        banner.classList.contains("hidden"),
        "remote presence must not show the reconnect banner"
      );
      assert.equal(diagnostic.textContent, "Connected");
      for (const expanded of [innerWidth >= 768, innerWidth < 768]) {
        assert.equal(railToggle.getAttribute("aria-expanded"), String(expanded));
        assert.ok(
          !/\b\d+ surfaces?\b|Remote client label/.test(doc.body.textContent),
          "the shell must not render presence summaries"
        );
        railToggle.dispatchEvent({ type: "click" });
      }
    }

    socket.onclose({ code: 1006 });
    assert.ok(
      !banner.classList.contains("hidden"),
      "this tab's socket closing must show the banner"
    );
    assert.equal(doc.getElementById("reconnectBannerText").textContent, "Reconnecting…");
    banner.dispatchEvent({ type: "click" });
    await new Promise(setImmediate);
    assert.equal(sockets.length, 2, "tapping the banner should retry this tab's socket");
    sockets[1].onopen();
    assert.ok(
      banner.classList.contains("hidden"),
      "reopening this tab's socket must hide the banner"
    );
  }
});

test("Remote drafts sync quietly; divergent drafts offer inline Keep Local and Use Remote", () => {
  const { app, doc, sentOps } = createAppTestHarness({ fullShell: true });
  const composer = doc.getElementById("composerInput");
  const conflictBar = doc.getElementById("draftConflictBar");
  const inputDraft = (text) => {
    composer.value = text;
    composer.dispatchEvent({ type: "input" });
  };
  const remoteDraft = (text, rev) =>
    app.handleIncomingEvent({
      type: "draft_update",
      text,
      rev,
      cursor: text.length,
      origin_client_id: "tui-1",
      origin_label: "Mac TUI",
    });

  remoteDraft("synced draft", 1);
  assert.equal(composer.value, "synced draft");
  assert.ok(conflictBar.classList.contains("hidden"));
  assert.deepEqual(sentOps, []);

  inputDraft("mine");
  remoteDraft("theirs", 2);
  assert.ok(!conflictBar.classList.contains("hidden"));
  assert.equal(
    conflictBar.querySelector(".draft-conflict-label").textContent,
    "Draft edited on another device"
  );
  assert.equal(composer.value, "mine");
  doc.getElementById("draftKeepLocalBtn").dispatchEvent({ type: "click" });
  assert.ok(conflictBar.classList.contains("hidden"));
  assert.equal(composer.value, "mine");
  assert.deepEqual(sentOps, [
    { op: "draft_update", text: "mine", cursor: 4, base_rev: 2, client_id: app.store.clientId },
  ]);

  app.handleIncomingEvent({ op: "draft_update", accepted: true, rev: 3, text: "mine", cursor: 4 });
  inputDraft("my next edit");
  remoteDraft("another edit", 4);
  assert.ok(!conflictBar.classList.contains("hidden"));
  doc.getElementById("draftUseRemoteBtn").dispatchEvent({ type: "click" });
  assert.ok(conflictBar.classList.contains("hidden"));
  assert.equal(composer.value, "another edit");
  assert.equal(
    sentOps.length,
    1,
    "Use Remote should accept the synced text without sending immediately"
  );

  inputDraft("same text");
  remoteDraft("conflicting text", 5);
  assert.ok(!conflictBar.classList.contains("hidden"));
  remoteDraft("same text", 6);
  assert.ok(conflictBar.classList.contains("hidden"), "the bar must clear when drafts converge");
});

test("live entries and replay share transcript dividers without losing labels, links, or actions", () => {
  const { app, doc } = createAppTestHarness();
  const stream = doc.getElementById("streamInner");
  const longLabel = "VeryLongDelegationTitle".repeat(20);
  const entries = [
    {
      id: 1,
      role: "handoff_sent",
      text: "↳ Handoff · dlg_7 · " + longLabel + " · [notes](https://example.org/notes)",
      ts_ms: 1000,
    },
    {
      id: 2,
      role: "delegation_queued",
      delegation_id: "dlg_8",
      text: "⋔ Queued · " + longLabel + " <draft>",
      ts_ms: 2000,
    },
    { id: 3, role: "turn_summary", text: "Worked for 3s", ts_ms: 3000 },
    { id: 4, role: "notice", text: "Session notice", ts_ms: 4000 },
  ];

  function assertRenderedEntries() {
    const rows = stream.querySelectorAll("[data-entry-id]");
    assert.deepEqual(
      rows.map((row) => row.getAttribute("data-entry-id")),
      ["1", "2", "3", "4"]
    );
    assert.deepEqual(
      app.store.entries.map((entry) => entry.ts_ms),
      [1000, 2000, 3000, 4000]
    );
    const [handoff, queued, summary, notice] = rows;
    for (const row of [handoff, queued, summary]) {
      assert.ok(row.classList.contains("transcript-divider"));
      assert.ok(row.firstElementChild.classList.contains("transcript-divider-label"));
    }
    assert.ok(!notice.classList.contains("transcript-divider"));
    assert.ok(notice.querySelector(".system-event-notice"));

    assert.equal(handoff.textContent, "↳ Handoff · ⋔#7 · " + longLabel + " · notes");
    const handoffLink = handoff.querySelector("a");
    assert.equal(handoffLink.getAttribute("href"), "https://example.org/notes");
    assert.equal(
      handoff
        .querySelector('button[data-action="open-delegation"]')
        .getAttribute("data-delegation-id"),
      "dlg_7"
    );

    const queuedButton = queued.firstElementChild;
    assert.equal(queuedButton.tagName, "BUTTON");
    assert.equal(queuedButton.getAttribute("type"), "button");
    assert.equal(queuedButton.getAttribute("data-action"), "open-delegation");
    assert.equal(queuedButton.getAttribute("data-delegation-id"), "dlg_8");
    assert.equal(queuedButton.textContent, "⋔ Queued · " + longLabel + " <draft> #8 ›");
    assert.equal(summary.textContent, "Worked for 3s");
  }

  // In default Calm mode, internal handoff/queued/turn_summary dividers are suppressed from Layer 0
  app.handleIncomingEvent({ type: "snapshot", seq: 1, entries });
  assert.deepEqual(
    stream.querySelectorAll("[data-entry-id]").map((row) => row.getAttribute("data-entry-id")),
    ["4"]
  );

  // When Engineering mode ("Show inline work steps") is enabled, live entries and replay share dividers
  app.toggleInlineWorkSteps();
  app.handleIncomingEvent({ type: "snapshot", seq: 2, entries: [] });
  for (const [index, entry] of entries.entries()) {
    app.handleIncomingEvent({ type: "entry_append", seq: index + 3, entry });
  }
  assertRenderedEntries();

  app.handleIncomingEvent({ type: "snapshot", seq: 7, entries });
  assertRenderedEntries();
});

test("P1 #1: #failedQueueDock Retry sends failed text+attachments with reuseSubmissionId, preserves composer draft, and restores on disconnect", () => {
  const { app, doc, sentOps, setWsConnected } = createAppTestHarness();
  const composer = doc.getElementById("composerInput");
  composer.value = "Current unsent draft in composer";
  pwa.setLocalDraft(app.store, composer.value, composer.value.length);

  const att = [{ id: "att_1", name: "trace.log", mime: "text/plain", size: 42 }];
  app.store.failedSubmissions.push({
    submission_id: "sub_failed_42",
    text: "Original failed message",
    attachments: att,
    code: "disconnected",
    status: "delivery_unknown",
    message: "Delivery unknown",
  });
  app.renderFailedQueueDock();

  // First click while offline -> failed record must be preserved (not dropped) and composer untouched
  setWsConnected(false);
  const dock = doc.getElementById("failedQueueDock");
  let retryBtn = dock.querySelector('[data-action="retry-failed"]');
  assert.ok(retryBtn, "dock retry button should render");
  retryBtn.dispatchEvent({ type: "click" });

  assert.equal(sentOps.length, 0);
  assert.equal(
    app.store.failedSubmissions.length,
    1,
    "failed record must remain when retry send fails"
  );
  assert.equal(app.store.failedSubmissions[0].submission_id, "sub_failed_42");
  assert.equal(app.store.failedSubmissions[0].text, "Original failed message");
  assert.equal(composer.value, "Current unsent draft in composer");
  assert.equal(app.store.draft.text, "Current unsent draft in composer");

  // Reconnect and click Retry in dock -> must send original failed text + attachments + reuseSubmissionId
  setWsConnected(true);
  retryBtn = dock.querySelector('[data-action="retry-failed"]');
  retryBtn.dispatchEvent({ type: "click" });

  assert.equal(sentOps.length, 1);
  assert.equal(sentOps[0].op, "submit");
  assert.equal(sentOps[0].submission_id, "sub_failed_42");
  assert.equal(sentOps[0].text, "Original failed message");
  assert.deepEqual(sentOps[0].attachments, att);
  assert.equal(app.store.failedSubmissions.length, 0, "failed record clears once sent");
  assert.equal(
    composer.value,
    "Current unsent draft in composer",
    "composer input must stay untouched"
  );
  assert.equal(
    app.store.draft.text,
    "Current unsent draft in composer",
    "store draft must stay untouched"
  );
});

test("P1 #2: Dashboard detail 503 does not loop GETs, leaves summary visible with Retry button, and only retries on click or rev bump", async () => {
  const fetchUrls = [];
  let statusToReturn = 503;
  const { app, doc } = createAppTestHarness({
    fetch: async (url) => {
      fetchUrls.push(url);
      if (statusToReturn === 503) {
        return {
          ok: false,
          status: 503,
          async json() {
            return { error: "unavailable" };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            delegation: {
              id: "dlg_503",
              title: "Warm cache",
              state: "running",
              rev: 1,
              goal: "Full goal loaded after retry",
              events: [{ event_index: 0, kind: "progress", text: "Recovered" }],
            },
          };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        {
          id: "dlg_503",
          title: "Warm cache",
          state: "running",
          rev: 1,
          progress: "Summary still visible",
        },
        { id: "dlg_other", title: "Other job", state: "running", rev: 1 },
      ],
    },
  });

  app.openWorkDashboard({ selectedId: "dlg_503" });
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(fetchUrls.length, 1, "503 must not trigger infinite GET loop");
  const detailPane = doc.getElementById("wdDetailPane");
  assert.ok(
    detailPane.textContent.includes("Warm cache"),
    "summary title must stay visible on 503"
  );
  assert.ok(
    detailPane.textContent.includes("Summary still visible"),
    "summary update must stay visible on 503"
  );
  const retryBtn = detailPane.querySelector('[data-action="wd-retry-detail"]');
  assert.ok(retryBtn, "explicit Retry button must render after 503");

  // Unrelated work update at same rev must NOT refetch dlg_503
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [
      {
        id: "dlg_503",
        title: "Warm cache",
        state: "running",
        rev: 1,
        progress: "Summary still visible",
      },
      { id: "dlg_other", title: "Other job", state: "running", rev: 2, progress: "Moved ahead" },
    ],
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(fetchUrls.length, 1, "unrelated work update must not re-trigger 503 fetch");

  // Explicit Retry button fetches once and succeeds
  statusToReturn = 200;
  retryBtn.dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(fetchUrls.length, 2, "explicit Retry should perform one new GET");
  assert.equal(
    detailPane.querySelector('[data-action="wd-retry-detail"]'),
    null,
    "error banner clears after successful retry"
  );
  assert.ok(detailPane.textContent.includes("Full goal loaded after retry"));
});

test("P1 #3: Unrelated work update keeps dashboard reply input node & focus intact and persists drafts per delegation ID", async () => {
  let postOk = false;
  const { app, doc } = createAppTestHarness({
    fetch: async (url, init) => {
      if (init && init.method === "POST") {
        return {
          ok: postOk,
          status: postOk ? 200 : 500,
          async json() {
            return { ok: postOk };
          },
        };
      }
      const id = url.split("/").pop();
      return {
        ok: true,
        status: 200,
        async json() {
          return { delegation: { id, title: "Job " + id, state: "running", rev: 1, events: [] } };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        { id: "dlg_1", title: "Job dlg_1", state: "running", rev: 1 },
        { id: "dlg_2", title: "Job dlg_2", state: "running", rev: 1 },
      ],
    },
  });

  app.openWorkDashboard({ selectedId: "dlg_1" });
  await new Promise((r) => setTimeout(r, 10));

  const detailPane = doc.getElementById("wdDetailPane");
  const inputBefore = detailPane.querySelector(".wd-inline-input");
  assert.ok(inputBefore, "inline reply input should exist");
  inputBefore.focus();
  inputBefore.value = "Keep optimizing batch size";
  inputBefore.dispatchEvent({ type: "input" });

  // Unrelated work update for dlg_2 arrives
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [
      { id: "dlg_1", title: "Job dlg_1", state: "running", rev: 1 },
      { id: "dlg_2", title: "Job dlg_2", state: "running", rev: 2, progress: "Step 2" },
    ],
  });

  const inputAfter = detailPane.querySelector(".wd-inline-input");
  assert.strictEqual(
    inputAfter,
    inputBefore,
    "reply input DOM node must stay identical across unrelated work updates"
  );
  assert.strictEqual(doc.activeElement, inputBefore, "focus must remain on reply input");
  assert.equal(inputAfter.value, "Keep optimizing batch size");

  // Switch to dlg_2 and back to dlg_1 -> per-delegation draft restored
  const row2 = doc
    .getElementById("wdListPane")
    .querySelector('[data-action="wd-select"][data-delegation-id="dlg_2"]');
  row2.dispatchEvent({ type: "click" });
  const row1 = doc
    .getElementById("wdListPane")
    .querySelector('[data-action="wd-select"][data-delegation-id="dlg_1"]');
  row1.dispatchEvent({ type: "click" });
  const restoredInput = detailPane.querySelector(".wd-inline-input");
  assert.equal(
    restoredInput.value,
    "Keep optimizing batch size",
    "draft must persist keyed by delegation ID"
  );

  // Failed submit must NOT clear the draft
  const form = detailPane.querySelector('form[data-action="wd-inline-submit"]');
  form.dispatchEvent({ type: "submit" });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(restoredInput.value, "Keep optimizing batch size", "failed submit must keep draft");
  assert.equal(app.store.wdReplyDrafts.get("dlg_1"), "Keep optimizing batch size");

  // Confirmed submit clears draft and input
  postOk = true;
  form.dispatchEvent({ type: "submit" });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(restoredInput.value, "", "confirmed submit clears input");
  assert.equal(app.store.wdReplyDrafts.has("dlg_1"), false, "confirmed submit clears stored draft");
});

test("Work stages a choice until Send answer and sends only the visible decision note", async () => {
  const posts = [];
  const { app, doc } = createAppTestHarness({
    fetch: async (url, init) => {
      if (init && init.method === "POST") {
        posts.push({ url, body: JSON.parse(init.body) });
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      const id = url.split("/").pop();
      const isChoice = id === "dlg_choice";
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            delegation: {
              id,
              title: id,
              state: "needs_you",
              rev: 3,
              guard: { rev: 3, decision_seq: 9, state: "needs_you" },
              question: {
                prompt: "Approve?",
                choices: isChoice ? ["Ship now", "Hold"] : [],
              },
            },
          };
        },
      };
    },
  });

  // Put a decoy hidden [data-approval-note] inside #streamInner
  const decoy = doc.createElement("textarea");
  decoy.setAttribute("data-approval-note", "dlg_approve");
  decoy.value = "HIDDEN STALE NOTE";
  doc.getElementById("streamInner").appendChild(decoy);

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        { id: "dlg_approve", title: "Approve job", state: "needs_you", rev: 3 },
        {
          id: "dlg_choice",
          title: "Choice job",
          state: "needs_you",
          rev: 3,
          question_choices: ["Ship now", "Hold"],
        },
      ],
    },
  });

  // 1) Dashboard Approve button
  app.openWorkDashboard({ selectedId: "dlg_approve" });
  await new Promise((r) => setTimeout(r, 10));
  const detailPane = doc.getElementById("wdDetailPane");
  detailPane.querySelector('[data-decision="approve"]').dispatchEvent({ type: "click" });
  detailPane.querySelector(".b3-toggle").dispatchEvent({ type: "click" });
  const approveInput = detailPane.querySelector(".b3-note-input");
  approveInput.value = "Looks good after staging check";
  approveInput.dispatchEvent({ type: "input" });
  detailPane.querySelector('[data-action="send-answer"]').dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, "/api/approve");
  assert.equal(posts[0].body.note, "Looks good after staging check");
  assert.equal(posts[0].body.answer, "approve: Looks good after staging check");
  assert.equal(posts[0].body.rev, 3);
  assert.equal(posts[0].body.decision_seq, 9);

  // 2) Dashboard quick choice button
  doc
    .getElementById("wdListPane")
    .querySelector('[data-action="wd-select"][data-delegation-id="dlg_choice"]')
    .dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));
  detailPane.querySelector('[data-decision="Ship now"]').dispatchEvent({ type: "click" });
  assert.equal(posts.length, 1);
  detailPane.querySelector(".b3-toggle").dispatchEvent({ type: "click" });
  const choiceInput = detailPane.querySelector(".b3-note-input");
  choiceInput.value = "Deploy to canary first";
  choiceInput.dispatchEvent({ type: "input" });
  detailPane.querySelector('[data-action="send-answer"]').dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(posts.length, 2);
  assert.equal(posts[1].url, "/api/approve");
  assert.equal(posts[1].body.decision, "Ship now");
  assert.equal(posts[1].body.note, "Deploy to canary first");
  assert.equal(posts[1].body.answer, "Ship now: Deploy to canary first");
});

test("P1 #5: Remotely resolved decision immediately suppresses dashboard decision buttons, refetches detail, and guards stale actions", async () => {
  const requests = [];
  let resolveSecondGet = null;
  let getCount = 0;

  const { app, doc } = createAppTestHarness({
    fetch: async (url, init) => {
      requests.push({ method: (init && init.method) || "GET", url });
      if (init && init.method === "POST") {
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      getCount += 1;
      if (getCount === 1) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_remote",
                title: "Remote approval",
                state: "needs_you",
                rev: 1,
                guard: { rev: 1, decision_seq: 2, state: "needs_you" },
                question: { prompt: "Proceed?", choices: ["Yes", "No"] },
              },
            };
          },
        };
      }
      return await new Promise((resolve) => {
        resolveSecondGet = () =>
          resolve({
            ok: true,
            status: 200,
            async json() {
              return {
                delegation: {
                  id: "dlg_remote",
                  title: "Remote approval",
                  state: "running",
                  rev: 2,
                  guard: { rev: 2, state: "running" },
                  progress: "Continuing remotely",
                },
              };
            },
          });
      });
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [{ id: "dlg_remote", title: "Remote approval", state: "needs_you", rev: 1 }],
    },
  });
  app.openWorkDashboard({ selectedId: "dlg_remote" });
  await new Promise((r) => setTimeout(r, 10));

  const detailPane = doc.getElementById("wdDetailPane");
  detailPane.querySelector(".btn-choice").dispatchEvent({ type: "click" });
  const staleChoiceBtn = detailPane.querySelector('[data-action="send-answer"]');
  assert.ok(staleChoiceBtn, "quick choices should render while needs_you");

  // Remote surface resolves dlg_remote -> rev bumps 1 -> 2, state -> running
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [
      {
        id: "dlg_remote",
        title: "Remote approval",
        state: "running",
        rev: 2,
        progress: "Continuing remotely",
      },
    ],
    resolution: {
      delegation_id: "dlg_remote",
      action: "approved",
      surface_kind: "tui",
      client_id: "tui_other",
    },
  });

  // BEFORE the refetch even completes, obsolete buttons must be gone immediately
  assert.equal(
    detailPane.querySelector('[data-action="send-answer"]'),
    null,
    "Approve button must be suppressed immediately"
  );
  assert.equal(
    detailPane.querySelector(".btn-choice"),
    null,
    "Quick choices must be suppressed immediately"
  );
  assert.equal(
    detailPane.querySelector('form[data-action="wd-inline-submit"]').getAttribute("data-mode"),
    "steer"
  );
  assert.equal(getCount, 2, "dashboard must refetch detail when selected delegation updates");

  // Clicking a detached/stale decision button from rev 1 must be guarded and NOT POST /api/approve
  const postCountBefore = requests.filter((r) => r.method === "POST").length;
  detailPane.appendChild(staleChoiceBtn);
  staleChoiceBtn.dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    requests.filter((r) => r.method === "POST").length,
    postCountBefore,
    "stale rev decision must be blocked"
  );

  if (resolveSecondGet) resolveSecondGet();
  await new Promise((r) => setTimeout(r, 10));
});

test("P1 #6: Dashboard Mark Done posts to /api/done with { id, client_id, rev } matching the thread handler", async () => {
  const posts = [];
  const { app, doc } = createAppTestHarness({
    fetch: async (url, init) => {
      if (init && init.method === "POST") {
        posts.push({ url, body: JSON.parse(init.body) });
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            delegation: {
              id: "dlg_ready",
              title: "Ready item",
              state: "ready",
              rev: 7,
              guard: { rev: 7, state: "ready" },
            },
          };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [{ id: "dlg_ready", title: "Ready item", state: "ready", rev: 7 }],
    },
  });
  app.openWorkDashboard({ tab: "recent", selectedId: "dlg_ready" });
  await new Promise((r) => setTimeout(r, 10));

  const doneBtn = doc.getElementById("wdDetailPane").querySelector('[data-action="wd-done"]');
  assert.ok(doneBtn, "Mark Done button should render for ready delegation");
  assert.equal(doneBtn.getAttribute("data-rev"), "7");
  doneBtn.dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(posts.length, 1);
  assert.equal(
    posts[0].url,
    "/api/done",
    "dashboard Mark Done must use /api/done instead of 404 /api/delegations/:id/done"
  );
  assert.equal(posts[0].body.id, "dlg_ready");
  assert.equal(posts[0].body.client_id, app.store.clientId);
  assert.equal(posts[0].body.rev, 7);
});

test("P1 #7: Cold one-tap Review shows explicit loading state while detail is in flight, then rebuilds Code Diff & Transcript and refreshes approval guard", async () => {
  let resolveDetail = null;
  const { app, doc } = createAppTestHarness({
    fetch: async () =>
      await new Promise((resolve) => {
        resolveDetail = () =>
          resolve({
            ok: true,
            status: 200,
            async json() {
              return {
                delegation: {
                  id: "dlg_cold",
                  title: "Cold review",
                  state: "needs_you",
                  rev: 4,
                  guard: { rev: 4, decision_seq: 11, state: "needs_you" },
                  diff: "--- a/app.js\n+++ b/app.js\n@@ -1 +1 @@\n-old\n+new",
                  outcome: "Updated handler",
                  events: [{ event_index: 0, kind: "progress", text: "Completed patch" }],
                },
              };
            },
          });
      }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        {
          id: "dlg_cold",
          title: "Cold review",
          state: "needs_you",
          rev: 4,
          blocker: "Please review",
        },
      ],
    },
  });

  // Trigger cold one-tap Review straight from Work Dashboard (detail not cached yet)
  app.openDelegationThread("dlg_cold");
  app.openReviewSheet();

  const stage = doc.getElementById("reviewStage");
  const approveBtn = doc.getElementById("reviewApproveBtn");
  assert.equal(
    app._getReviewStateForTest().loading,
    true,
    "review sheet must open in loading state while detail is in flight"
  );
  assert.ok(
    stage.querySelector(".review-loading"),
    "explicit loading state must render in review stage"
  );
  assert.equal(approveBtn.disabled, true, "Approve button must be guarded while detail is loading");

  // Detail arrives -> review sheet rebuilds tabs/stage with Code Diff & Transcript and refreshes approval guard
  resolveDetail();
  await new Promise((r) => setTimeout(r, 10));

  const reviewState = app._getReviewStateForTest();
  assert.equal(reviewState.loading, false);
  const tabTitles = reviewState.tabs.map((t) => t.title);
  assert.ok(tabTitles.includes("Code Diff"), "Code Diff tab must appear once detail arrives");
  assert.ok(tabTitles.includes("Transcript"), "Transcript tab must appear once detail arrives");
  assert.equal(
    reviewState.activeTabId,
    "tab_diff",
    "active tab should advance to Code Diff rather than staying stuck on Summary"
  );
  assert.ok(stage.querySelector(".diff-table"), "diff view must render in review stage");
  assert.equal(approveBtn.disabled, false);
  assert.equal(approveBtn.getAttribute("data-rev"), "4");
  assert.equal(approveBtn.getAttribute("data-decision-seq"), "11");
});

test("P1 #8: Live tool completion via entry_update folds 3rd consecutive card into .tool-step-group while non-membership updates patch in place", () => {
  const { app, doc } = createAppTestHarness();
  app.toggleInlineWorkSteps();
  const mkTool = (id, state, output, elapsed_ms) => ({
    id,
    role: "tool",
    text: output,
    tool_card: { tool_name: "bash", command: "step " + id, state, output, elapsed_ms },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      { id: 1, role: "user", text: "Run checks" },
      mkTool(2, "success", "ok 2", 300),
      mkTool(3, "success", "ok 3", 400),
      mkTool(4, "running", "working...", 0),
    ],
    work: { jobs: [] },
  });

  const streamInner = doc.getElementById("streamInner");
  const userElBefore = streamInner.querySelector('[data-entry-id="1"]');
  const tool4Before = streamInner.querySelector('[data-entry-id="4"]');
  assert.equal(
    streamInner.querySelector(".tool-step-group"),
    null,
    "must not fold while 3rd card is still running"
  );

  // Non-membership update (running -> running) must keep exact single-card DOM node
  app.handleIncomingEvent({
    type: "entry_update",
    seq: 2,
    entry: mkTool(4, "running", "still working...", 100),
  });
  assert.strictEqual(
    streamInner.querySelector('[data-entry-id="4"]'),
    tool4Before,
    "updates that do not change group membership must patch the single card in place"
  );
  assert.equal(streamInner.querySelector(".tool-step-group"), null);

  // Membership-changing update (3rd card transitions running -> success) must fold into .tool-step-group
  app.handleIncomingEvent({
    type: "entry_update",
    seq: 3,
    entry: mkTool(4, "success", "done 4", 500),
  });
  const group = streamInner.querySelector(".tool-step-group");
  assert.ok(group, "3rd consecutive tool completion must fold run into .tool-step-group");
  assert.equal(group.getAttribute("data-tool-group-key"), "tg:2");
  assert.equal(group.querySelectorAll("[data-entry-id]").length, 3);
  assert.strictEqual(
    streamInner.querySelector('[data-entry-id="1"]'),
    userElBefore,
    "unrelated user node must stay intact"
  );
});

test("P1 #9: Late transcript page after entries_clear or session replacement is discarded without restoring cleared messages", async () => {
  let resolvePage = null;
  const { app } = createAppTestHarness({
    fetch: async () =>
      await new Promise((resolve) => {
        resolvePage = () =>
          resolve({
            ok: true,
            status: 200,
            async json() {
              return {
                entries: [
                  { id: 48, role: "user", text: "Ghost old message" },
                  { id: 49, role: "assistant", text: "Ghost old reply" },
                ],
                has_more: true,
                oldest_cursor: "48",
              };
            },
          });
      }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    has_more: true,
    oldest_cursor: "50",
    entries: [{ id: 50, role: "user", text: "Latest before clear" }],
    work: { jobs: [] },
  });
  const genBeforeClear = app.store.transcriptGeneration;

  // Start loading earlier transcript page (remains in flight)
  const loadPromise = app.loadEarlierTranscript();
  assert.equal(app.store.transcriptLoadingEarlier, true);

  // Session clears before older page arrives
  app.handleIncomingEvent({ type: "entries_clear", seq: 2 });
  assert.equal(app.store.entries.length, 0);
  assert.equal(app.store.transcriptHasMore, false);
  assert.equal(app.store.transcriptOldestCursor, null);
  assert.equal(app.store.transcriptLoadingEarlier, false);
  assert.ok(
    app.store.transcriptGeneration > genBeforeClear,
    "entries_clear must bump transcriptGeneration"
  );

  // Now the late page resolves -> must be discarded completely
  resolvePage();
  await loadPromise;

  assert.equal(app.store.entries.length, 0, "stale older page must not restore cleared entries");
  assert.equal(app.store.transcriptHasMore, false, "stale older page must not restore has_more");
  assert.equal(
    app.store.transcriptOldestCursor,
    null,
    "stale older page must not restore oldest_cursor"
  );
});

test("P1 #10: Live delegation refresh merges by event_index and preserves previously loaded older pages and cursor boundary", async () => {
  let phase = "initial";
  const { app } = createAppTestHarness({
    fetch: async (url) => {
      if (url.includes("before=50")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_pages",
                title: "Paged job",
                state: "running",
                rev: 1,
                has_more: false,
                oldest_cursor: 0,
                events: [
                  { event_index: 0, kind: "progress", text: "Old event 0" },
                  { event_index: 1, kind: "progress", text: "Old event 1" },
                ],
              },
            };
          },
        };
      }
      if (phase === "initial") {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_pages",
                title: "Paged job",
                state: "running",
                rev: 1,
                has_more: true,
                oldest_cursor: 50,
                events: [
                  { event_index: 50, kind: "progress", text: "Event 50" },
                  { event_index: 51, kind: "progress", text: "Event 51" },
                ],
              },
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            delegation: {
              id: "dlg_pages",
              title: "Paged job",
              state: "running",
              rev: 2,
              has_more: true,
              oldest_cursor: 51,
              events: [
                { event_index: 51, kind: "progress", text: "Event 51" },
                { event_index: 52, kind: "progress", text: "Live new event 52" },
              ],
            },
          };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_pages", title: "Paged job", state: "running", rev: 1 }] },
  });
  app.openDelegationThread("dlg_pages");
  await new Promise((r) => setTimeout(r, 10));

  // Load older page (events 0, 1; has_more: false; oldest_cursor: 0)
  await app.loadEarlierDelegationEvents("dlg_pages");
  let cached = app.store.delegationDetails.get("dlg_pages");
  assert.deepEqual(
    cached.events.map((e) => e.event_index),
    [0, 1, 50, 51]
  );
  assert.equal(cached.has_more, false);
  assert.equal(cached.oldest_cursor, 0);

  // Trigger live refresh via work_update -> newest page (events 51, 52; has_more: true; oldest_cursor: 51)
  phase = "refresh";
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [
      {
        id: "dlg_pages",
        title: "Paged job",
        state: "running",
        rev: 2,
        progress: "Live new event 52",
      },
    ],
  });
  await new Promise((r) => setTimeout(r, 10));

  cached = app.store.delegationDetails.get("dlg_pages");
  assert.equal(cached.rev, 2);
  assert.deepEqual(
    cached.events.map((e) => e.event_index),
    [0, 1, 50, 51, 52],
    "live refresh must preserve older loaded events and merge by event_index"
  );
  assert.equal(cached.has_more, false, "live refresh must preserve exhausted has_more boundary");
  assert.equal(cached.oldest_cursor, 0, "live refresh must preserve oldest loaded cursor");
});

test("Copy polish: Handoff · and legacy Handoff sent · match legacy replay while live user messages stay role user", () => {
  // Live user messages stay role "user" for both prefixes
  assert.equal(pwa.normalizeEntryRole("user", "Handoff · my note", [], {}), "user");
  assert.equal(pwa.normalizeEntryRole("user", "Handoff sent · my note", [], {}), "user");
  assert.equal(
    pwa.normalizeEntryRole("user", "⋔ Handoff · dlg_7 · user pasted", [], {
      submission_id: "sub_9",
    }),
    "user"
  );

  // Legacy replay records normalize BOTH "Handoff ·" and legacy "Handoff sent ·" to handoff_sent
  assert.equal(
    pwa.normalizeEntryRole("user", "⋔ Handoff · dlg_7 · Build fix", [], { legacy: true }),
    "handoff_sent"
  );
  assert.equal(
    pwa.normalizeEntryRole("user", "⋔ Handoff sent · dlg_7 · Legacy replay", [], { legacy: true }),
    "handoff_sent"
  );
  assert.equal(
    pwa.normalizeEntryRole("user", "↳ Handoff · dlg_8 · Child handoff", [], {
      legacy_replay: true,
    }),
    "handoff_sent"
  );
});

test("Offline event and probeAuthAndReconnect close half-open WebSocket, surface disconnected/#failedQueueDock, and reconnect cleanly on online", async () => {
  const sockets = [];
  let authChecks = 0;
  class FakeWebSocket {
    constructor() {
      this.readyState = 1;
      this.closed = false;
      this.sent = [];
      sockets.push(this);
    }
    send(raw) {
      this.sent.push(JSON.parse(raw));
    }
    close() {
      this.closed = true;
      this.readyState = 3;
      if (typeof this.onclose === "function") this.onclose({ code: 1000 });
    }
    receive(msg) {
      if (typeof this.onmessage === "function") this.onmessage({ data: JSON.stringify(msg) });
    }
  }

  const nav = { onLine: true };
  const { app, doc, win } = createAppTestHarness({
    fullShell: true,
    innerWidth: 1280,
    navigator: nav,
    WebSocket: FakeWebSocket,
    fetch: async (url) => {
      if (url === "/api/auth/check") {
        authChecks += 1;
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true, method: "cookie", user: "" };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  await new Promise(setImmediate);
  assert.equal(sockets.length, 1);
  sockets[0].onopen();
  assert.equal(app.store.connection, "connected");
  const banner = doc.getElementById("reconnectBanner");
  assert.ok(banner.classList.contains("hidden"));

  // Going offline closes the half-open socket immediately and surfaces disconnected state
  nav.onLine = false;
  win.dispatchEvent({ type: "offline" });
  assert.equal(sockets[0].closed, true, "offline event must close the half-open WebSocket");
  assert.equal(app.store.connection, "disconnected");
  assert.ok(
    !banner.classList.contains("hidden"),
    "reconnect banner must appear immediately when offline"
  );
  assert.ok(banner.classList.contains("is-disconnected"));
  assert.equal(doc.getElementById("reconnectBannerText").textContent, "Connection lost — offline");

  // Submitting while offline lands directly in #failedQueueDock instead of hanging on a half-open socket
  const composer = doc.getElementById("composerInput");
  composer.value = "Queued offline prompt";
  const sent = await app.submitComposerMessage();
  assert.equal(sent, false);
  assert.equal(sockets[0].sent.length, 0);
  assert.equal(app.store.failedSubmissions.length, 1);
  assert.equal(app.store.failedSubmissions[0].text, "Queued offline prompt");
  const dock = doc.getElementById("failedQueueDock");
  assert.ok(!dock.classList.contains("hidden"), "#failedQueueDock must be visible while offline");

  // probeAuthAndReconnect while offline also closes any half-open socket without calling /api/auth/check
  const halfOpen = new FakeWebSocket();
  app._setSocketForTest(halfOpen);
  const authChecksBeforeProbe = authChecks;
  await app.probeAuthAndReconnect();
  assert.equal(
    halfOpen.closed,
    true,
    "probeAuthAndReconnect must close half-open socket when navigator.onLine is false"
  );
  assert.equal(authChecks, authChecksBeforeProbe, "must not probe /api/auth/check while offline");
  assert.equal(app.store.connection, "disconnected");

  // Returning online reconnects cleanly and allows Retry from #failedQueueDock
  nav.onLine = true;
  win.dispatchEvent({ type: "online" });
  await new Promise(setImmediate);
  await new Promise(setImmediate);
  assert.equal(authChecks, authChecksBeforeProbe + 1, "online event must probe auth and reconnect");
  const reconnected = sockets[sockets.length - 1];
  assert.notEqual(reconnected, sockets[0]);
  reconnected.onopen();
  assert.equal(app.store.connection, "connected");
  assert.ok(banner.classList.contains("hidden"), "banner must hide once reconnected");

  const retryBtn = dock.querySelector('[data-action="retry-failed"]');
  assert.ok(retryBtn, "Retry button should still be present in #failedQueueDock");
  retryBtn.dispatchEvent({ type: "click" });
  assert.equal(reconnected.sent.length, 1);
  assert.equal(reconnected.sent[0].op, "submit");
  assert.equal(reconnected.sent[0].text, "Queued offline prompt");
  assert.equal(app.store.failedSubmissions.length, 0);
});

test("Toast clears bottom composer bounding box on desktop (1440x900) and mobile (390x844)", () => {
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const toastRule = css.match(/\.toast\s*\{[\s\S]*?\}/);
  assert.ok(toastRule, ".toast rule must exist in app.css");
  assert.ok(
    toastRule[0].includes("var(--toast-bottom"),
    ".toast must use --toast-bottom custom property"
  );
  assert.ok(
    !/bottom:\s*20px\s*;/.test(toastRule[0]),
    ".toast must not hardcode bottom: 20px over composer"
  );

  for (const vp of [
    {
      name: "desktop",
      width: 1440,
      height: 900,
      mainLeft: 252,
      mainWidth: 1188,
      composerTop: 796,
      composerHeight: 104,
    },
    {
      name: "mobile",
      width: 390,
      height: 844,
      mainLeft: 0,
      mainWidth: 390,
      composerTop: 736,
      composerHeight: 108,
    },
  ]) {
    const { app, doc } = createAppTestHarness({ innerWidth: vp.width, innerHeight: vp.height });
    const toast = doc.getElementById("toast");
    const toastProps = new Map();
    toast.style = {
      setProperty(k, v) {
        toastProps.set(k, v);
      },
    };
    const composerDock = doc.getElementById("composerDock");
    composerDock.getBoundingClientRect = () => ({
      top: vp.composerTop,
      bottom: vp.height,
      height: vp.composerHeight,
      left: vp.mainLeft,
      right: vp.mainLeft + vp.mainWidth,
      width: vp.mainWidth,
    });
    const mainPane = doc.getElementById("mainPane");
    mainPane.getBoundingClientRect = () => ({
      top: 0,
      bottom: vp.height,
      height: vp.height,
      left: vp.mainLeft,
      right: vp.mainLeft + vp.mainWidth,
      width: vp.mainWidth,
    });

    app.showToast("Decision submitted (Approve Now)");
    assert.ok(toast.classList.contains("show"));
    const bottomPx = parseInt(toastProps.get("--toast-bottom"), 10);
    assert.ok(Number.isFinite(bottomPx), `${vp.name}: --toast-bottom must be numeric px`);
    const toastBottomY = vp.height - bottomPx;
    assert.ok(
      toastBottomY <= vp.composerTop - 8,
      `${vp.name}: toast bottom (${toastBottomY}) must sit cleanly above composer top (${vp.composerTop})`
    );
    if (vp.name === "desktop") {
      assert.equal(
        toastProps.get("--toast-left"),
        `${Math.round(vp.mainLeft + vp.mainWidth / 2)}px`
      );
    } else {
      assert.equal(toastProps.get("--toast-left"), "50%");
    }

    // When composerDock is hidden (e.g. Work Dashboard), toast settles near bottom
    composerDock.classList.add("hidden");
    app.showToast("Decision submitted (Approve Now)");
    assert.equal(toastProps.get("--toast-bottom"), "20px");
  }
});

test("Web PWA notices rewrite TUI-only Ctrl+T instructions to web-appropriate copy", () => {
  const choicesNotice =
    "Worker #1 · PWA Approval Audit needs your decision:\n" +
    "Approve deployment from PWA?\n" +
    "  1. Approve Now\n" +
    "  2. Hold\n" +
    "Press Ctrl+T to quick-pick or reply: /answer #1 <your decision>";
  const formattedChoices = pwa.formatSystemEventText(choicesNotice);
  assert.ok(!/Ctrl\+T/i.test(formattedChoices), "web notice must not mention Ctrl+T");
  assert.ok(
    formattedChoices.includes("Choose an option below or reply: /answer #1 <your decision>"),
    `expected web-friendly choice prompt, got: ${formattedChoices}`
  );

  const inspectNotice = "Work #2 · Audit · ready for review\nDone\nPress Ctrl+T to inspect.";
  const formattedInspect = pwa.formatSystemEventText(inspectNotice);
  assert.ok(!/Ctrl\+T/i.test(formattedInspect));
  assert.ok(formattedInspect.includes("Open Work to inspect."));

  const digestNotice =
    "Since you left: 2 need you · 1 overdue wake\n" +
    "  #1 Deploy\n" +
    "Press Ctrl+T to inspect overdue wakes and choose Run now, Snooze, or Drop.\n" +
    "Reply with /answer #<number> <decision>, or press Ctrl+T to inspect.";
  const formattedDigest = pwa.formatSystemEventText(digestNotice);
  assert.ok(!/Ctrl\+T/i.test(formattedDigest));
  assert.ok(formattedDigest.includes("Open Work to inspect overdue wakes"));
  assert.ok(formattedDigest.includes(", or open Work to inspect."));

  const { app, doc } = createAppTestHarness();
  app.handleIncomingEvent({
    type: "entry_append",
    seq: 2,
    entry: { id: 101, role: "notice", text: choicesNotice },
  });
  const streamText = doc.getElementById("streamInner").textContent;
  assert.ok(!/Ctrl\+T/i.test(streamText), "rendered notice DOM must not include Ctrl+T");
  assert.ok(streamText.includes("Choose an option below or reply: /answer #1 <your decision>"));
});

test("Incremental prose stream_delta chunks render live and clear cleanly without duplication on assistant entry_append", () => {
  const { app, doc } = createAppTestHarness();
  app.handleIncomingEvent({ type: "turn_state", seq: 1, busy: true, phase: "streaming" });
  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 2,
    channel: "text",
    delta: "First live paragraph.",
    reset: true,
  });
  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 3,
    channel: "text",
    delta: "\n\nSecond live paragraph.",
    reset: false,
  });
  app.renderAssistantStream(false);

  const liveHost = doc.getElementById("liveStreamHost");
  assert.ok(liveHost, "#liveStreamHost must render during active streaming");
  assert.ok(liveHost.textContent.includes("First live paragraph."));
  assert.ok(liveHost.textContent.includes("Second live paragraph."));

  const fullText = "First live paragraph.\n\nSecond live paragraph.\n\nFinal closing line.";
  app.handleIncomingEvent({
    type: "entry_append",
    seq: 4,
    entry: { id: 50, role: "assistant", text: fullText },
  });
  // Streamed prose slot clears synchronously on entry_append before turn_state(busy: false) arrives
  assert.equal(app.store.turn.streaming_text, "");
  assert.equal(liveHost.querySelector(".live-prose-slot").textContent, "");

  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 5,
    channel: "text",
    delta: "",
    reset: true,
  });
  app.handleIncomingEvent({ type: "turn_state", seq: 6, busy: false, phase: "idle" });
  app.renderAssistantStream(false);

  assert.equal(
    doc.getElementById("streamInner").querySelector("#liveStreamHost"),
    null,
    "#liveStreamHost must be detached once final entry and idle turn_state land"
  );
  const assistantRows = doc.getElementById("streamInner").querySelectorAll(".entry-assistant");
  assert.equal(assistantRows.length, 1, "final assistant message must appear exactly once");
  assert.ok(assistantRows[0].textContent.includes("First live paragraph."));
  assert.ok(assistantRows[0].textContent.includes("Final closing line."));
});

test("A rejected answer keeps the selection and note for retry and only an acknowledgement collapses the question", async () => {
  const posts = [];
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    fetch: async (url, init) => {
      posts.push(JSON.parse(init.body));
      return {
        ok: posts.length > 1,
        status: posts.length > 1 ? 200 : 503,
        async json() {
          return {};
        },
      };
    },
  });
  const job = {
    id: "dlg_8",
    title: "Migration",
    state: "needs_you",
    rev: 4,
    decision_seq: 2,
    blocker: "Keep links?",
    question_choices: ["Keep", "Expire"],
  };
  app.handleIncomingEvent({ type: "snapshot", seq: 1, work: { jobs: [job] } });
  const stream = doc.getElementById("streamInner");
  const send = () => stream.querySelector('[data-action="send-answer"]');
  assert.equal(send().disabled, true);
  stream.querySelector('[data-decision="Keep"]').dispatchEvent({ type: "click" });
  stream.querySelector(".b3-toggle").dispatchEvent({ type: "click" });
  const note = stream.querySelector(".b3-note-input");
  note.value = "Until Friday";
  note.dispatchEvent({ type: "input" });
  assert.equal(posts.length, 0);
  send().dispatchEvent({ type: "click" });
  assert.equal(send().disabled, true);
  await new Promise(setImmediate);
  assert.equal(note.value, "Until Friday");
  assert.equal(stream.querySelector('[data-decision="Keep"]').getAttribute("aria-pressed"), "true");
  assert.equal(send().disabled, false);
  send().dispatchEvent({ type: "click" });
  await new Promise(setImmediate);
  assert.equal(posts[1].answer, "Keep: Until Friday");
  assert.equal(send(), null);
  assert.match(stream.textContent, /Answered.*Keep/);
  assert.doesNotMatch(stream.textContent, /Running/);
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [{ ...job, state: "running", rev: 5 }],
  });
  assert.match(stream.textContent, /Running/);
});

test("Reconnect keeps previously loaded history only when the new window overlaps on the same daemon", () => {
  const store = pwa.createStore("reader");
  const entries = [1, 2, 3, 4].map((id) => ({ id, role: "assistant", text: "Reply " + id }));
  const snapshot = { type: "snapshot", daemon: { epoch: "one" }, entries: entries.slice(0, 3) };
  pwa.applyServerEvent(store, snapshot);
  const next = { ...snapshot, entries: entries.slice(2), has_more: true, oldest_cursor: "3" };
  pwa.applyServerEvent(store, next, { isReconnect: true });
  assert.deepEqual(
    store.entries.map((e) => e.id),
    [1, 2, 3, 4]
  );
  assert.equal(store.transcriptHasMore, false);
  pwa.applyServerEvent(store, { ...next, daemon: { epoch: "two" } }, { isReconnect: true });
  assert.deepEqual(
    store.entries.map((e) => e.id),
    [3, 4]
  );
  assert.equal(store.transcriptOldestCursor, "3");
});

test("Returning to the tab shows 1-line Ambient Pill for away updates, opens Layer 2 Drawer, and opens selected result", async () => {
  const sockets = [];
  class FakeSocket {
    constructor() {
      sockets.push(this);
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);
  sockets[0].onopen();
  const jobs = [
    { id: "dlg_1", title: "Release builds", state: "running" },
    { id: "dlg_2", title: "Install guide", state: "ready" },
  ];
  app.handleIncomingEvent({ type: "snapshot", seq: 1, work: { jobs } });
  assert.equal(doc.getElementById("returnBar"), null, "#returnBar must not exist");
  const pill = doc.getElementById("ambientPill");
  const pillText = doc.getElementById("ambientPillText");
  assert.ok(!pill.classList.contains("hidden"));
  assert.equal(pillText.textContent, "1 working · 1 ready");

  doc.visibilityState = "hidden";
  doc.body.dispatchEvent({ type: "visibilitychange" });
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [{ ...jobs[0], state: "ready" }, jobs[1]],
  });
  doc.visibilityState = "visible";
  doc.body.dispatchEvent({ type: "visibilitychange" });

  assert.equal(pillText.textContent, "1 update while away");
  pill.dispatchEvent({ type: "click" });
  assert.ok(doc.getElementById("app").classList.contains("drawer-open"));
  const awaySection = doc
    .getElementById("activityDrawerBody")
    .querySelector('[data-drawer-section="away"]');
  assert.ok(awaySection, "Layer 2 drawer must render Since you were away section");
  assert.match(awaySection.textContent, /Release builds/);
  const awayBtn = awaySection.querySelector('[data-action="drawer-open-away"]');
  awayBtn.dispatchEvent({ type: "click" });
  assert.equal(doc.getElementById("headerTitle").textContent, "Release builds");
  assert.equal(app.store.awayChanges.length, 0);
  assert.equal(pillText.textContent, "2 ready");
});

test("A revised question clears the staged choice while retaining the note for review", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  const job = {
    id: "dlg_7",
    rev: 1,
    title: "Release",
    state: "needs_you",
    blocker: "Deploy?",
    question_choices: ["Yes", "No"],
  };
  app.handleIncomingEvent({ type: "snapshot", seq: 1, work: { jobs: [job] } });
  const stream = doc.getElementById("streamInner");
  stream.querySelector(".btn-choice").dispatchEvent({ type: "click" });
  stream.querySelector(".b3-toggle").dispatchEvent({ type: "click" });
  const input = stream.querySelector(".b3-note-input");
  input.value = "Staging only";
  input.dispatchEvent({ type: "input" });
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [{ ...job, rev: 2, blocker: "Deploy to production?" }],
  });
  assert.equal(stream.querySelector(".btn-choice").getAttribute("aria-pressed"), "false");
  assert.equal(stream.querySelector(".b3-note-input").value, "Staging only");
  assert.ok(!stream.querySelector(".b3-note-stale").classList.contains("hidden"));
});

/* =========================================================================
 * CALM UX 3-LAYER ARCHITECTURE & SCROLL MEMORY TESTS
 * ========================================================================= */
test("Calm UX: Activity Drawer expands/dismisses via Esc, backdrop click, and Mark all read", async () => {
  const sockets = [];
  class FakeSocket {
    constructor() {
      sockets.push(this);
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);
  sockets[0].onopen();

  const jobs = [
    { id: "dlg_1", title: "Audit CSS tokens", state: "running" },
    { id: "dlg_2", title: "Verify mobile drawer", state: "running" },
    { id: "dlg_3", title: "Ship release notes", state: "running" },
  ];
  app.handleIncomingEvent({ type: "snapshot", seq: 1, work: { jobs } });
  doc.visibilityState = "hidden";
  doc.body.dispatchEvent({ type: "visibilitychange" });
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: jobs.map((j) => ({ ...j, state: "ready" })),
  });
  doc.visibilityState = "visible";
  doc.body.dispatchEvent({ type: "visibilitychange" });

  assert.equal(doc.getElementById("ambientPillText").textContent, "3 updates while away");
  doc.getElementById("ambientPill").dispatchEvent({ type: "click" });
  assert.ok(doc.getElementById("app").classList.contains("drawer-open"));

  // Esc collapses cleanly
  doc.body.dispatchEvent({ type: "keydown", key: "Escape" });
  assert.ok(!doc.getElementById("app").classList.contains("drawer-open"));

  // Reopen & click backdrop collapses cleanly
  doc.getElementById("ambientPill").dispatchEvent({ type: "click" });
  assert.ok(doc.getElementById("app").classList.contains("drawer-open"));
  doc.getElementById("activityDrawerBackdrop").dispatchEvent({ type: "click" });
  assert.ok(!doc.getElementById("app").classList.contains("drawer-open"));

  // Reopen & Mark all read dismisses away updates
  doc.getElementById("ambientPill").dispatchEvent({ type: "click" });
  doc.getElementById("activityDrawerMarkReadBtn").dispatchEvent({ type: "click" });
  assert.equal(app.store.awayChanges.length, 0);
  assert.equal(doc.getElementById("ambientPillText").textContent, "3 ready");
});

test("Calm UX: default Layer 0 suppresses telemetry rows and exposes them cleanly in Layer 2 Turn Inspector", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    work: {
      jobs: [
        {
          id: "dlg_49",
          title: "Pure Daily-Driver Browser Study",
          state: "ready",
          space_slug: "simplex-agent",
          model_name: "gemini-4-neon",
          reasoning_effort: "high",
          isolation: "worktree",
        },
      ],
    },
    entries: [
      { id: 1, role: "user", text: "Summarize the browser study" },
      { id: 2, role: "handoff_sent", text: "↳ Handoff · dlg_49 · Pure Daily-Driver Browser Study" },
      {
        id: 3,
        role: "delegation_queued",
        delegation_id: "dlg_50",
        text: "⋔ Queued #50 · Next task in dlg_28",
      },
      { id: 4, role: "reasoning", text: "Analyzing key findings from the report." },
      {
        id: 5,
        role: "tool",
        text: "ok",
        tool_card: {
          tool_name: "bash",
          command: "cat report.md",
          state: "success",
          elapsed_ms: 120,
        },
      },
      {
        id: 6,
        role: "tool",
        text: "ok",
        tool_card: {
          tool_name: "bash",
          command: "wc -l report.md",
          state: "success",
          elapsed_ms: 80,
        },
      },
      {
        id: 7,
        role: "assistant",
        text: "⋔ #49 (Pure Daily-Driver Browser Study) finished with clear recommendations.",
      },
      { id: 8, role: "turn_summary", text: "Worked for 9s" },
    ],
  });

  const stream = doc.getElementById("streamInner");
  // Zero telemetry rows in default Layer 0 stream
  assert.equal(
    stream.querySelectorAll(
      ".entry-handoff, .entry-delegation-queued, .entry-turn-summary, .entry-reasoning, .tool-step-group, .entry-tool"
    ).length,
    0
  );
  assert.equal(
    stream.querySelectorAll("[data-entry-id]").length,
    2,
    "only user + assistant messages render in Layer 0"
  );
  // Zero raw #NN or dlg_NN exposed in Layer 0 text
  assert.ok(!/\bdlg_\d+\b/.test(stream.textContent), "Layer 0 stream must not leak raw dlg_NN");
  assert.ok(!/#\d+\b/.test(stream.textContent), "Layer 0 stream must not leak raw #NN");
  assert.match(stream.textContent, /Pure Daily-Driver Browser Study/);

  // Quiet turn footer opens Layer 2 Turn Telemetry drawer
  const inspectBtn = stream.querySelector('[data-action="inspect-turn"]');
  assert.ok(inspectBtn, "assistant turn with telemetry must render quiet inspect footer");
  assert.match(inspectBtn.textContent, /2 steps · 9s/);
  inspectBtn.dispatchEvent({ type: "click" });
  assert.ok(doc.getElementById("app").classList.contains("drawer-open"));
  const drawerText = doc.getElementById("activityDrawerBody").textContent;
  assert.match(drawerText, /9s · 2 steps · 0 errors/);
  assert.match(drawerText, /Task #49 \(dlg_49\)/);
  assert.match(drawerText, /Analyzing key findings/);
  assert.ok(!/\d+\s+chars/.test(drawerText), "reasoning must never expose raw N chars metric");
});

test("Calm UX: worktree dlg_* slugs never leak into Spaces, titles clamp cleanly, and box-drawing stats render as native metric cards", () => {
  const spaces = pwa.normalizeSpaces([
    { slug: "simplex-agent", path: "/home/agent/simplex-agent", label: "simplex-agent" },
    { slug: "dlg_13", path: "/home/agent/.simplex/assistant/worktrees/dlg_13", label: "dlg_13" },
    { slug: "dlg_28", path: "/home/agent/.simplex/assistant/worktrees/dlg_28", label: "dlg_28" },
  ]);
  assert.deepEqual(
    spaces.map((s) => s.slug),
    ["simplex-agent"]
  );

  const slug = pwa.resolveJobSpaceSlug(
    {
      id: "dlg_70",
      space_slug: "dlg_28",
      cwd: "/home/agent/.simplex/assistant/worktrees/dlg_28",
      repo_root: "/home/agent/simplex-agent",
    },
    spaces
  );
  assert.equal(slug, "simplex-agent");

  const cleaned = pwa.humanizeJobTitle(
    "Design Swarm 2 (BUILD): Calm iMessage x Linear UX redesign (kill scrolli",
    44
  );
  assert.ok(!cleaned.includes("(kill scrolli"));
  assert.ok(!/\bdlg_\d+\b/.test(cleaned));
  assert.ok(cleaned.length <= 45);

  const statsBox = [
    "╭─ ◈ Stats · Project ──────────────────────────╮",
    "│ 2026-12-16 (1d) · 1.5 MiB                    │",
    "├──────────────────────────────────────────────┤",
    "│ Metric          Total                        │",
    "│ Messages        42                           │",
    "│ Delegations     12                           │",
    "╰──────────────────────────────────────────────╯",
  ].join("\n");
  const card = pwa.parseBoxDrawingCard(statsBox);
  assert.ok(card);
  assert.equal(card.title, "Stats · Project");
  assert.equal(card.metrics.length, 2);
  assert.equal(card.metrics[0].key, "Messages");
  assert.equal(card.metrics[0].value, "42");
});

test("Per-thread scroll memory (threadScrollState) restores pinned-to-bottom or exact scrollTop when returning to Assistant", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  const stream = doc.getElementById("stream");
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      { id: 1, role: "user", text: "First message" },
      { id: 2, role: "assistant", text: "First answer" },
    ],
    work: { jobs: [{ id: "dlg_10", title: "Background audit", state: "running" }] },
  });

  // Case 1: User is pinned to bottom of Assistant -> switches to Delegation -> returns to Assistant
  stream.scrollHeight = 2000;
  stream.clientHeight = 600;
  stream.scrollTop = 1400; // near bottom
  app.openDelegationThread("dlg_10");
  assert.equal(stream.scrollTop, 0, "fresh delegation opens at top");
  app.selectAssistantThread();
  assert.equal(
    stream.scrollTop,
    2000,
    "returning to Assistant must restore pinned-to-bottom, never 0"
  );

  // Case 2: User scrolls higher up in Assistant -> switches to Work -> returns to Assistant
  stream.scrollTop = 420;
  stream.dispatchEvent({ type: "scroll" });
  app.openWorkDashboard();
  stream.scrollTop = 0; // simulate scroll reset while hidden
  app.selectAssistantThread();
  assert.equal(stream.scrollTop, 420, "returning to Assistant must restore exact saved scrollTop");
});

test("Incremental prefix-cached streaming markdown matches full renderMarkdown and avoids DOM node churn", () => {
  let appends = 0;
  let removes = 0;
  function makeEl(tag) {
    const el = {
      nodeType: 1,
      tagName: tag.toUpperCase(),
      className: "",
      parentNode: null,
      ownerDocument: doc,
      children: [],
      _html: "",
      get firstElementChild() {
        return this.children[0] || null;
      },
      get innerHTML() {
        return this._html;
      },
      set innerHTML(val) {
        this._html = String(val || "");
        this.children = [];
        const t = this._html.trim();
        if (t.startsWith("<")) {
          const m = /^<([a-z0-9]+)/i.exec(t);
          const child = makeEl(m ? m[1] : "div");
          child._html = t;
          child.parentNode = this;
          this.children.push(child);
        }
      },
      appendChild(child) {
        appends++;
        child.parentNode = this;
        this.children.push(child);
        return child;
      },
      removeChild(child) {
        removes++;
        const idx = this.children.indexOf(child);
        if (idx >= 0) {
          this.children.splice(idx, 1);
          child.parentNode = null;
        }
        return child;
      },
      remove() {
        if (this.parentNode) this.parentNode.removeChild(this);
      },
    };
    return el;
  }
  const doc = { createElement: makeEl };
  const container = doc.createElement("div");

  const fullDoc = [
    "## Summary",
    "",
    "First completed paragraph with **emphasis** and `inline_code`.",
    "",
    "```zig",
    "const x: usize = 42;",
    "```",
    "",
    "Final streaming paragraph that grows token by token.",
  ].join("\n");

  let acc = "";
  for (let i = 0; i < fullDoc.length; i += 5) {
    acc += fullDoc.slice(i, i + 5);
    pwa.patchStreamingMarkdownContainer(container, acc, { layoutMode: "codeshape" }, doc);
  }
  const expected = pwa.renderMarkdown(fullDoc, { layoutMode: "codeshape" });
  const actual = container._streamBlocks.map((b) => b.html).join("");
  assert.equal(actual, expected);
  assert.ok(
    container._streamCommittedCount >= 3,
    "completed heading, paragraph, and code block should be prefix-committed"
  );
  assert.ok(appends + removes <= 20, `expected minimal DOM node churn, got ${appends + removes}`);
});

test("Optimistic user message send reconciles in-place on server ack without destroying or duplicating the DOM node", async () => {
  const sent = [];
  class FakeSocket {
    constructor() {
      this.readyState = 1;
    }
    send(data) {
      sent.push(JSON.parse(data));
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);

  app.handleIncomingEvent({ type: "snapshot", seq: 1, entries: [], work: { jobs: [] } });
  const composer = doc.getElementById("composerInput");
  composer.value = "Ship the speedup!";
  const ok = await app.submitComposerMessage();
  assert.equal(ok, true);
  assert.equal(sent.length, 1);
  const subId = sent[0].submission_id;

  const streamInner = doc.getElementById("streamInner");
  const optimisticNode = streamInner.querySelector('[data-submission-id="' + subId + '"]');
  assert.ok(optimisticNode, "optimistic user bubble must render immediately");
  assert.ok(optimisticNode.classList.contains("is-optimistic"));
  assert.ok(optimisticNode.querySelector(".msg-user").classList.contains("pending"));

  // Server echoes entry_append with canonical numeric id and same submission_id
  app.handleIncomingEvent({
    type: "entry_append",
    seq: 2,
    entry: {
      id: 99,
      role: "user",
      text: "Ship the speedup!",
      submission_id: subId,
      ts_ms: Date.now(),
    },
  });

  const reconciledNode = streamInner.querySelector('[data-entry-id="99"]');
  assert.strictEqual(
    reconciledNode,
    optimisticNode,
    "server ack must reconcile optimistic DOM node in-place without flash"
  );
  assert.ok(!reconciledNode.classList.contains("is-optimistic"));
  assert.ok(!reconciledNode.querySelector(".msg-user").classList.contains("pending"));
  assert.equal(streamInner.querySelectorAll(".entry-user").length, 1, "no duplicate user bubbles");
});

test("Scroll-anchoring never yanks scrolled-up viewport during live streaming and surfaces Jump to live pill", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [{ id: 1, role: "user", text: "Hello" }],
    work: { jobs: [] },
  });

  const stream = doc.getElementById("stream");
  stream.scrollHeight = 1400;
  stream.clientHeight = 500;
  stream.scrollTop = 100; // user scrolled far up (800px away from bottom)
  let scrollToCalls = 0;
  stream.scrollTo = function (opts) {
    scrollToCalls++;
    if (opts && typeof opts.top === "number") stream.scrollTop = opts.top;
  };

  app.handleIncomingEvent({ type: "turn_state", seq: 2, busy: true, phase: "streaming" });
  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 3,
    channel: "text",
    delta: "Streaming token 1 ",
    reset: true,
  });
  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 4,
    channel: "text",
    delta: "and token 2.",
    reset: false,
  });

  assert.equal(scrollToCalls, 0, "must never yank scroll position when user scrolled up");
  assert.equal(stream.scrollTop, 100);
  const jumpBtn = doc.getElementById("jumpLatestBtn");
  assert.ok(jumpBtn.classList.contains("visible"), "jump pill must be visible when scrolled up");
  assert.ok(
    jumpBtn.classList.contains("is-live"),
    "jump pill must show live state during active stream"
  );
  assert.equal(jumpBtn.textContent, "↓ Jump to live");
});

test("Cmd+K Command Palette includes unified actions, executes reading mode switch, and Cmd+Enter sends composer", async () => {
  const sent = [];
  class FakeSocket {
    constructor() {
      this.readyState = 1;
    }
    send(data) {
      sent.push(JSON.parse(data));
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);

  app.handleIncomingEvent({ type: "snapshot", seq: 1, entries: [], work: { jobs: [] } });
  // Open Command Palette via Cmd+K
  doc.body.dispatchEvent({
    type: "keydown",
    key: "k",
    metaKey: true,
    ctrlKey: false,
    preventDefault() {},
  });
  const backdrop = doc.getElementById("workBackdrop");
  assert.ok(backdrop.classList.contains("open"), "Cmd+K must open command palette");

  const searchInput = doc.getElementById("workSearchInput");
  searchInput.value = "Calm";
  searchInput.dispatchEvent({ type: "input" });
  const results = doc.getElementById("workResults");
  assert.match(results.innerHTML, /Reading Mode: Calm/);

  // Press Enter to execute selected command
  searchInput.dispatchEvent({ type: "keydown", key: "Enter", preventDefault() {} });
  assert.ok(!backdrop.classList.contains("open"), "command execution closes palette");
  assert.equal(app.store.layoutOverride, "calm");

  // Cmd+Enter in composer sends immediately
  const composer = doc.getElementById("composerInput");
  composer.value = "Sent with Cmd+Enter";
  composer.dispatchEvent({
    type: "keydown",
    key: "Enter",
    metaKey: true,
    ctrlKey: false,
    shiftKey: false,
    isComposing: false,
    preventDefault() {},
  });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].text, "Sent with Cmd+Enter");
});

/* =========================================================================
 * ADE ORCHESTRATION SURFACE TESTS (Capabilities 1–6)
 * ========================================================================= */
const adeLedger = require("./ade/ledger.js");

test("Regression: @Context (ade/context.js) is completely removed with zero [Context] prefixing on online send and offline retry", () => {
  const indexHtml = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const swSource = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");
  const adeCss = fs.readFileSync(path.join(ASSETS_DIR, "ade.css"), "utf8");
  assert.ok(!indexHtml.includes("atContextMenu"), "index.html must not contain #atContextMenu");
  assert.ok(
    !indexHtml.includes("adeWorkingSetBar"),
    "index.html must not contain #adeWorkingSetBar"
  );
  assert.ok(!indexHtml.includes("/ade/context.js"), "index.html must not load /ade/context.js");
  assert.ok(!swSource.includes("/ade/context.js"), "sw.js must not precache /ade/context.js");
  assert.ok(!adeCss.includes(".ade-ctx-"), "ade.css must not contain .ade-ctx-* rules");
  assert.ok(!adeCss.includes(".ade-at-"), "ade.css must not contain .ade-at-* rules");
  assert.ok(
    !adeCss.includes(".ade-working-set-"),
    "ade.css must not contain .ade-working-set-* rules"
  );
  assert.equal(fs.existsSync(path.join(ASSETS_DIR, "ade", "context.js")), false);

  const sentOps = [];
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app._setSocketForTest({
    readyState: 1,
    send(raw) {
      sentOps.push(JSON.parse(raw));
    },
  });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    turn: { busy: false, phase: "idle" },
    entries: [],
  });

  const ade = app.getAde();
  assert.ok(ade);
  assert.equal(ade.context, undefined, "orchestrator must not expose context controller");
  assert.equal(ade.prepareSubmission, undefined, "orchestrator must not expose prepareSubmission");
  assert.equal(doc.getElementById("atContextMenu"), null);
  assert.equal(doc.getElementById("adeWorkingSetBar"), null);

  // Online send must dispatch exact user text even with @path tokens
  const input = doc.getElementById("composerInput");
  input.value = "Inspect @src/main.zig cleanly";
  app.submitComposerMessage();

  assert.equal(sentOps.length, 1);
  assert.equal(sentOps[0].op, "submit");
  assert.equal(sentOps[0].text, "Inspect @src/main.zig cleanly");
  assert.ok(!sentOps[0].text.includes("[Context]"), "online submit must never prepend [Context]");

  // Offline send + reconnect retry must also dispatch exact user text with zero [Context] prefixing
  app._setSocketForTest({
    readyState: 3,
    send() {},
  });
  input.value = "Retry @src/assistant/web_server.zig offline";
  app.submitComposerMessage();
  assert.equal(app.store.failedSubmissions.length, 1);
  assert.equal(app.store.failedSubmissions[0].text, "Retry @src/assistant/web_server.zig offline");
  const failedId = app.store.failedSubmissions[0].submission_id;

  app._setSocketForTest({
    readyState: 1,
    send(raw) {
      sentOps.push(JSON.parse(raw));
    },
  });
  app.retryFailedSubmission(failedId);
  assert.equal(sentOps.length, 2);
  assert.equal(sentOps[1].op, "submit");
  assert.equal(sentOps[1].text, "Retry @src/assistant/web_server.zig offline");
  assert.ok(!sentOps[1].text.includes("[Context]"), "offline retry must never prepend [Context]");
});

test("Regression: Ask/Plan/Agent/YOLO mode switcher is completely removed with zero [Mode: ...] prefixing", () => {
  const indexHtml = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const swSource = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");
  assert.ok(!indexHtml.includes("adeModeSwitcher"), "index.html must not contain #adeModeSwitcher");
  assert.ok(!indexHtml.includes("/ade/intent.js"), "index.html must not load /ade/intent.js");
  assert.ok(!swSource.includes("/ade/intent.js"), "sw.js must not precache /ade/intent.js");
  assert.equal(fs.existsSync(path.join(ASSETS_DIR, "ade", "intent.js")), false);

  const sentOps = [];
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app._setSocketForTest({
    readyState: 1,
    send(raw) {
      sentOps.push(JSON.parse(raw));
    },
  });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    turn: { busy: false, phase: "idle" },
    entries: [],
  });

  const ade = app.getAde();
  assert.ok(ade);
  assert.equal(ade.intent, undefined, "orchestrator must not expose intent controller");
  assert.equal(doc.getElementById("adeModeSwitcher"), null);

  const input = doc.getElementById("composerInput");
  input.value = "Explain auth flow";
  app.submitComposerMessage();

  assert.equal(sentOps.length, 1);
  assert.equal(sentOps[0].op, "submit");
  assert.equal(sentOps[0].text, "Explain auth flow");
  assert.ok(
    !sentOps[0].text.includes("[Mode:"),
    "user message must never receive [Mode: ...] prefix"
  );
  assert.equal("mode" in sentOps[0], false, "submit op must not include legacy client mode field");
});

test("ADE #3: Step Ledger classifies bash, read, edit, browser, and codemode steps with elapsed formatting", () => {
  const bashStep = adeLedger.classifyToolStep({
    id: "t1",
    tool_card: {
      tool_name: "bash",
      command: "zig build test",
      state: "running",
      elapsed_ms: 1420,
      output: "ok\nline2",
    },
  });
  assert.equal(bashStep.category, "bash");
  assert.equal(bashStep.icon, "$");
  assert.equal(bashStep.verb, "Run");
  assert.equal(bashStep.statusLabel, "running");
  assert.equal(bashStep.outputLineCount, 2);

  const cmWrite = adeLedger.classifyToolStep({
    id: "t2",
    tool_card: {
      tool_name: "codemode",
      command: "await writeFile('src/main.zig', code);",
      state: "done",
      elapsed_ms: 210,
    },
  });
  assert.equal(cmWrite.category, "edit");
  assert.equal(cmWrite.verb, "Write");
  assert.equal(cmWrite.target, "src/main.zig");
  assert.equal(cmWrite.statusLabel, "ok");

  assert.equal(adeLedger.formatLedgerElapsed(450), "0.5s");
  assert.equal(adeLedger.formatLedgerElapsed(65000), "1m 05s");
});

test("Regression: Client-side queue/steering layer is removed and busy submit dispatches directly", () => {
  const indexHtml = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const swSource = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");
  assert.ok(!indexHtml.includes("adeQueueBar"), "index.html must not contain #adeQueueBar");
  assert.ok(!indexHtml.includes("adeWorkerBar"), "index.html must not contain #adeWorkerBar");
  assert.ok(!indexHtml.includes("adeRedirectBtn"), "index.html must not contain #adeRedirectBtn");
  assert.ok(
    !indexHtml.includes("/ade/run_control.js"),
    "index.html must not load /ade/run_control.js"
  );
  assert.ok(
    !swSource.includes("/ade/run_control.js"),
    "sw.js must not precache /ade/run_control.js"
  );
  assert.equal(fs.existsSync(path.join(ASSETS_DIR, "ade", "run_control.js")), false);

  const sentOps = [];
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app._setSocketForTest({
    readyState: 1,
    send(raw) {
      sentOps.push(JSON.parse(raw));
    },
  });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    turn: { busy: true, phase: "running" },
    entries: [],
    work: { jobs: [{ id: "dlg_31", title: "ADE surface", state: "running" }] },
  });

  const ade = app.getAde();
  assert.ok(ade);
  assert.equal(ade.runControl, undefined, "orchestrator must not expose runControl controller");

  const input = doc.getElementById("composerInput");
  input.value = "Send straight through while busy";
  app.submitComposerMessage();

  assert.equal(sentOps.length, 1, "busy submit must send directly through native submission path");
  assert.equal(sentOps[0].op, "submit");
  assert.equal(sentOps[0].text, "Send straight through while busy");
  assert.equal("mode" in sentOps[0], false);
  assert.equal(input.value, "");
});

test("Regression: Duplicate #adeDiffDrawer / #adeChangesBtn (ade/diff_checkpoints.js) is completely removed and remaining ADE modules keep strict CSP", () => {
  const indexHtml = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const swSource = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");
  const adeCss = fs.readFileSync(path.join(ASSETS_DIR, "ade.css"), "utf8");
  assert.ok(!indexHtml.includes("adeChangesBtn"), "index.html must not contain #adeChangesBtn");
  assert.ok(!indexHtml.includes("adeDiffDrawer"), "index.html must not contain #adeDiffDrawer");
  assert.ok(
    !indexHtml.includes("/ade/diff_checkpoints.js"),
    "index.html must not load /ade/diff_checkpoints.js"
  );
  assert.ok(
    !swSource.includes("/ade/diff_checkpoints.js"),
    "sw.js must not precache /ade/diff_checkpoints.js"
  );
  assert.ok(!adeCss.includes(".ade-changes-"), "ade.css must not contain .ade-changes-* rules");
  assert.ok(!adeCss.includes(".ade-diff-"), "ade.css must not contain .ade-diff-* rules");
  assert.ok(!adeCss.includes(".ade-cp-"), "ade.css must not contain .ade-cp-* rules");
  assert.equal(fs.existsSync(path.join(ASSETS_DIR, "ade", "diff_checkpoints.js")), false);

  const { app, doc } = createAppTestHarness({ fullShell: true });
  const ade = app.getAde();
  assert.ok(ade);
  assert.equal(
    ade.diffCheckpoints,
    undefined,
    "orchestrator must not expose diffCheckpoints controller"
  );
  assert.equal(doc.getElementById("adeChangesBtn"), null);
  assert.equal(doc.getElementById("adeDiffDrawer"), null);
  assert.ok(doc.getElementById("rightDock"), "native Right-Dock workspace must remain intact");

  // Verify zero inline style= attributes across remaining ADE JS modules (strict CSP style-src 'self')
  for (const modFile of ["ledger.js", "bridge.js"]) {
    const src = fs.readFileSync(path.join(ASSETS_DIR, "ade", modFile), "utf8");
    assert.ok(
      !src.includes("style="),
      modFile + " must not emit inline style= attributes under CSP style-src self"
    );
  }
});

/* =========================================================================
 * BRIEF-RAIL LEFT SIDEBAR NAVIGATION SUITE (dlg_56)
 * Title humanization, lineage + swarm clustering, Artifacts reader,
 * Pinning/Archiving persistence, Instant search, and 500+100 scale perf.
 * ========================================================================= */
test("Brief-Rail: humanizeDelegationTitle strips raw dlg_XX, #28, and swarm/team boilerplate prefixes", () => {
  assert.equal(
    pwa.humanizeDelegationTitle({
      id: "dlg_56",
      title: "Delegation #56 (dlg_56): Rebuild Left Sidebar Navigation",
    }),
    "Rebuild Left Sidebar Navigation"
  );
  assert.equal(
    pwa.humanizeDelegationTitle({
      id: "dlg_13",
      title: "Arch Tournament Team Alpha: Evaluate CRDT state sync",
    }),
    "Evaluate CRDT state sync"
  );
  assert.equal(
    pwa.humanizeDelegationTitle({
      id: "dlg_14",
      title: "Browser Swarm 1: Audit 1440px desktop viewport",
    }),
    "Audit 1440px desktop viewport"
  );
  assert.equal(
    pwa.humanizeDelegationTitle({ id: "dlg_28", title: "#28 Fix reconnect backoff race (dlg_28)" }),
    "Fix reconnect backoff race"
  );
  // Bare ID with no title must NEVER render dlg_13 or #28
  const bare = pwa.humanizeDelegationTitle({
    id: "dlg_13",
    handle: "#13",
    state: "running",
    space_slug: "agent",
  });
  assert.equal(bare, "Agent task");
  assert.doesNotMatch(bare, /\bdlg[_-]?\d+\b|#\d+/i);
});

test("Brief-Rail: clusters parent->child lineages (snake_case & camelCase) and multi-agent swarms into crisp initiatives", () => {
  const jobs = [
    // Parent -> child -> grandchild lineage (camelCase & snake_case)
    {
      id: "dlg_100",
      title: "Browser Architecture Overhaul",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 5000,
    },
    {
      id: "dlg_101",
      parentId: "dlg_100",
      title: "Implement viewport resize observer",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 5100,
    },
    {
      id: "dlg_102",
      parent_id: "dlg_101",
      lineage_root_id: "dlg_100",
      title: "Fix Safari visualViewport jump",
      state: "needs_you",
      space_slug: "simplex-agent",
      updated_at_ms: 5200,
    },
    // 6 Arch Tournament swarm tasks
    {
      id: "dlg_201",
      title: "Arch Tournament Team Alpha: Event sourcing",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 4001,
    },
    {
      id: "dlg_202",
      title: "Arch Tournament Team Beta: CRDT merge",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 4002,
    },
    {
      id: "dlg_203",
      title: "Arch Tournament Team Gamma: WAL indexing",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 4003,
    },
    {
      id: "dlg_204",
      title: "Arch Tournament Team Delta: Snapshot GC",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 4004,
    },
    {
      id: "dlg_205",
      title: "Arch Tournament Team Epsilon: Replay perf",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: 4005,
    },
    {
      id: "dlg_206",
      title: "Arch Tournament Team Foxtrot: Cold start",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 4006,
    },
    // 4 Security Audit delimited topic tasks
    {
      id: "dlg_301",
      title: "Security Audit — CSP headers",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 3001,
    },
    {
      id: "dlg_302",
      title: "Security Audit — Token rotation",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 3002,
    },
    {
      id: "dlg_303",
      title: "Security Audit: Cookie SameSite",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 3003,
    },
    {
      id: "dlg_304",
      title: "Security Audit: Rate limiting",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 3004,
    },
    // Generic single-word prefixes must NOT false-cluster
    {
      id: "dlg_401",
      title: "Fix: markdown table alignment",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 2001,
    },
    {
      id: "dlg_402",
      title: "Fix: mobile toast clearance",
      state: "ready",
      space_slug: "simplex-agent",
      updated_at_ms: 2002,
    },
  ];

  const clusters = pwa.buildSidebarClusters(jobs, { scopeBySpace: false });
  const lineage = clusters.find((c) => c.kind === "cluster" && c.hasLineage);
  assert.ok(lineage, "lineage cluster must exist");
  assert.equal(lineage.title, "Browser Architecture Overhaul");
  assert.equal(lineage.members.length, 3);
  assert.deepEqual(
    lineage.members.map((m) => m.depth),
    [0, 1, 2]
  );
  assert.equal(lineage.statusSummary, "1 needs you · 2 live");

  const arch = clusters.find((c) => c.kind === "cluster" && c.title === "Arch Tournament");
  assert.ok(arch, "Arch Tournament swarm must fold into 1 cluster");
  assert.equal(arch.members.length, 6);
  assert.equal(arch.statusSummary, "5 running");

  const sec = clusters.find((c) => c.kind === "cluster" && c.title === "Security Audit");
  assert.ok(sec, "Security Audit topic must fold into 1 cluster");
  assert.equal(sec.members.length, 4);
  assert.equal(sec.statusSummary, "4 ready");

  const singletons = clusters.filter((c) => c.kind === "job");
  assert.equal(singletons.length, 2, "generic Fix: tasks must stay separate singletons");
});

test("Brief-Rail: Artifacts section reads /api/artifacts and opens Markdown/Raw reader drawer inline", async () => {
  const sampleMd = "# Engineering Blog\n\nBuilt with **vanilla JS** and calm restraint.";
  const { app, doc } = createAppTestHarness({
    withRail: true,
    fetch: async (url) => {
      if (url === "/api/artifacts") {
        return {
          ok: true,
          status: 200,
          headers: { get: () => "application/json" },
          async json() {
            return {
              artifacts: [
                {
                  path: "ENGINEERING_BLOG.md",
                  name: "ENGINEERING_BLOG.md",
                  size: 4320,
                  modified_ms: 9000,
                },
                {
                  path: "docs/SIDEBAR_BLUEPRINT.md",
                  name: "SIDEBAR_BLUEPRINT.md",
                  size: 8192,
                  modified_ms: 8500,
                },
              ],
            };
          },
        };
      }
      if (url === "/api/artifacts/read?path=ENGINEERING_BLOG.md") {
        return {
          ok: true,
          status: 200,
          headers: { get: () => "application/json" },
          async json() {
            return { path: "ENGINEERING_BLOG.md", content: sampleMd };
          },
        };
      }
      return {
        ok: false,
        status: 404,
        async json() {
          return {};
        },
      };
    },
  });

  await app.fetchArtifacts(true);
  const el = (id) => doc.getElementById(id);
  assert.equal(el("railArtifactsSection").classList.contains("hidden"), false);
  assert.equal(el("railArtifactsCount").textContent, "2");
  const rows = el("railArtifactsList").querySelectorAll('[data-action="open-artifact"]');
  assert.equal(rows.length, 2);
  assert.match(rows[0].textContent, /Engineering Blog/);

  // Open artifact -> Rendered Markdown mode
  await app.openArtifactDrawer("ENGINEERING_BLOG.md");
  assert.equal(el("artifactDrawerBackdrop").classList.contains("open"), true);
  assert.equal(el("artifactDrawerTitle").textContent, "Engineering Blog");
  assert.ok(el("artifactDrawerBody").innerHTML.includes("<strong>vanilla JS</strong>"));

  // Switch to Raw mode
  el("artifactModeRaw").dispatchEvent({ type: "click" });
  assert.equal(el("artifactModeRaw").classList.contains("active"), true);
  assert.ok(el("artifactDrawerBody").innerHTML.includes("artifact-raw-pre"));
  assert.ok(el("artifactDrawerBody").textContent.includes("**vanilla JS**"));

  // Close drawer
  el("closeArtifactDrawerBtn").dispatchEvent({ type: "click" });
  assert.equal(el("artifactDrawerBackdrop").classList.contains("open"), false);
});

test("Brief-Rail: Pinning, Archiving (localStorage), Needs You badge/aging/cap, Telemetry, and Instant Search", () => {
  const now = Date.now();
  const { app, doc, win } = createAppTestHarness({ withRail: true });
  const el = (id) => doc.getElementById(id);

  const jobs = [
    // 6 pending decisions (1 aged > 24h) to verify cap=5 and aging
    {
      id: "dlg_1",
      title: "Approve deploy gate",
      state: "needs_you",
      blocker: "Ship v0.6?",
      space_slug: "simplex-agent",
      updated_at_ms: now - 1000,
    },
    {
      id: "dlg_2",
      title: "Confirm schema migration",
      state: "needs_you",
      space_slug: "simplex-agent",
      updated_at_ms: now - 2000,
    },
    {
      id: "dlg_3",
      title: "Pick caching strategy",
      state: "needs_you",
      space_slug: "homelab",
      updated_at_ms: now - 3000,
    },
    {
      id: "dlg_4",
      title: "Review auth scopes",
      state: "needs_you",
      space_slug: "homelab",
      updated_at_ms: now - 4000,
    },
    {
      id: "dlg_5",
      title: "Approve dependency bump",
      state: "needs_you",
      space_slug: "simplex-agent",
      updated_at_ms: now - 5000,
    },
    {
      id: "dlg_6",
      title: "Stale decision from yesterday",
      state: "needs_you",
      space_slug: "simplex-agent",
      updated_at_ms: now - 30 * 3600 * 1000,
    },
    // 3 Browser Swarm tasks -> 1 cluster
    {
      id: "dlg_20",
      title: "Browser Swarm 1: Desktop check",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: now - 500,
    },
    {
      id: "dlg_21",
      title: "Browser Swarm 2: Fold check",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: now - 600,
    },
    {
      id: "dlg_22",
      title: "Browser Swarm 3: Mobile check",
      state: "running",
      space_slug: "simplex-agent",
      updated_at_ms: now - 700,
    },
    // 1 finished item to archive
    {
      id: "dlg_30",
      title: "Old release notes cleanup",
      state: "ready",
      outcome: "Published changelog",
      space_slug: "homelab",
      updated_at_ms: now - 9000,
    },
  ];

  app.handleIncomingEvent({ type: "work_update", jobs });

  // Zero raw dlg_XX or #28 anywhere in visible sidebar text
  assert.doesNotMatch(el("rail").textContent, /\bdlg[_-]?\d+\b|(?:\s|^)#\d+\b/i);

  // Top Needs You badge visible with 6; Needs You queue capped at 5 visible items + "Show 1 more"
  assert.equal(el("navNeedsBadge").classList.contains("hidden"), false);
  assert.equal(el("navNeedsBadgeCount").textContent, "6");
  assert.equal(
    el("railNeedsYouList").querySelectorAll('[data-action="open-delegation"]').length,
    5
  );
  assert.ok(el("railNeedsYouList").querySelector('[data-action="toggle-needs-all"]'));

  // Expanding Needs You reveals aged decision with .is-aged class
  el("railNeedsYouList")
    .querySelector('[data-action="toggle-needs-all"]')
    .dispatchEvent({ type: "click" });
  const agedRow = el("railNeedsYouList").querySelector('[data-delegation-id="dlg_6"]');
  assert.ok(
    agedRow && agedRow.classList.contains("is-aged"),
    "decision >24h old must carry .is-aged"
  );

  // Pin dlg_30 -> appears in Pinned section & persists to localStorage
  app.togglePinRailKey("job:dlg_30");
  assert.equal(el("railPinnedSection").classList.contains("hidden"), false);
  assert.ok(el("railPinnedList").querySelector('[data-delegation-id="dlg_30"]'));
  assert.ok(JSON.parse(win.localStorage.getItem("simplex_rail_pinned_v1")).includes("job:dlg_30"));

  // Archive dlg_30 -> disappears from main view, appears in Archived filter tab, persists to localStorage
  app.toggleArchiveRailKey("job:dlg_30");
  assert.equal(el("railAmbientArchiveBtn").classList.contains("hidden"), false);
  assert.equal(el("railAmbientArchiveBtn").textContent, "1 archived");
  assert.ok(
    JSON.parse(win.localStorage.getItem("simplex_rail_archived_v1")).includes("job:dlg_30")
  );

  // Switch filter pill to Archived -> dlg_30 appears and can be restored
  const archPill = el("railFilterPills").querySelector('[data-filter="archived"]');
  archPill.dispatchEvent({ type: "click" });
  assert.equal(el("railArchivedSection").classList.contains("hidden"), false);
  assert.ok(el("railArchivedList").querySelector('[data-delegation-id="dlg_30"]'));

  // Restore dlg_30 and return to All
  app.toggleArchiveRailKey("job:dlg_30");
  el("railFilterPills").querySelector('[data-filter="all"]').dispatchEvent({ type: "click" });

  // Instant search filters across outcomes & titles
  el("railSearchInput").value = "changelog";
  el("railSearchInput").dispatchEvent({ type: "input" });
  assert.ok(el("rail").textContent.includes("Old release notes cleanup"));
  assert.equal(el("railNeedsYouSection").classList.contains("hidden"), true);

  // Clear search
  el("railSearchClearBtn").dispatchEvent({ type: "click" });
  assert.equal(app.store.railSearch, "");
  assert.equal(el("railNeedsYouSection").classList.contains("hidden"), false);

  // Open Telemetry action jumps to Work Dashboard with selected delegation
  const telBtn = el("rail").querySelector('[data-action="rail-telemetry"][data-target-id="dlg_1"]');
  assert.ok(telBtn, "telemetry hover action button must exist");
  telBtn.dispatchEvent({ type: "click" });
  assert.equal(app.store.activeThread.type, "work");
});

test("Brief-Rail: 500 conversations + 100 concurrent agents scale stress test (<16ms filter, bounded DOM, zero dlg_XX)", () => {
  const spaces = [
    { slug: "simplex-agent", label: "simplex-agent" },
    { slug: "homelab", label: "homelab" },
    { slug: "browser-engine", label: "browser-engine" },
    { slug: "research", label: "research" },
  ];
  const jobs = [];
  const baseTs = Date.now();
  let seq = 1;

  // 100 concurrent active agents across 5 swarms (20 each) + 1 lineage root
  const swarmSpecs = [
    {
      prefix: "Browser Swarm",
      count: 20,
      space: "browser-engine",
      fmt: (i) => `Browser Swarm ${i}: Audit viewport case ${i}`,
    },
    {
      prefix: "Arch Tournament",
      count: 20,
      space: "simplex-agent",
      fmt: (i) => `Arch Tournament Team ${i}: Evaluate storage shard ${i}`,
    },
    {
      prefix: "Security Audit",
      count: 20,
      space: "simplex-agent",
      fmt: (i) => `Security Audit — Check vector ${i}`,
    },
    {
      prefix: "Build Factory",
      count: 20,
      space: "homelab",
      fmt: (i) => `Build Factory Worker ${i}: Compile target ${i}`,
    },
    {
      prefix: "Research Sweep",
      count: 20,
      space: "research",
      fmt: (i) => `Research Sweep [${i}/20]: Benchmark paper ${i}`,
    },
  ];
  for (const sw of swarmSpecs) {
    for (let i = 1; i <= sw.count; i++) {
      jobs.push({
        id: "dlg_" + seq++,
        numeric_id: seq,
        handle: "#" + seq,
        title: sw.fmt(i),
        state: i === 1 ? "needs_you" : "running",
        space_slug: sw.space,
        updated_at_ms: baseTs - i * 1000,
      });
    }
  }

  // 400 recent/completed conversations across the 4 spaces (including 10 parent->child lineages)
  for (let l = 0; l < 10; l++) {
    const rootId = "dlg_" + seq++;
    const sp = spaces[l % spaces.length].slug;
    jobs.push({
      id: rootId,
      title: `Release Pipeline Wave ${l + 1}`,
      state: "ready",
      space_slug: sp,
      updated_at_ms: baseTs - 100000 - l * 500,
    });
    for (let c = 1; c <= 4; c++) {
      jobs.push({
        id: "dlg_" + seq++,
        parent_id: rootId,
        lineage_root_id: rootId,
        title: `Verify stage ${c} artifacts`,
        state: "ready",
        space_slug: sp,
        updated_at_ms: baseTs - 100000 - l * 500 - c,
      });
    }
  }
  while (jobs.length < 500) {
    const idx = seq++;
    const sp = spaces[idx % spaces.length].slug;
    jobs.push({
      id: "dlg_" + idx,
      numeric_id: idx,
      handle: "#" + idx,
      title: `Delegation #${idx} (dlg_${idx}): Optimize query planner pass ${idx}`,
      state: "ready",
      outcome: `Completed pass ${idx}`,
      space_slug: sp,
      updated_at_ms: baseTs - 200000 - idx * 100,
    });
  }

  const { app, doc } = createAppTestHarness({ withRail: true });
  const el = (id) => doc.getElementById(id);

  // Measure initial work_update + render
  const t0 = performance.now();
  app.handleIncomingEvent({ type: "work_update", spaces, jobs });
  const initialMs = performance.now() - t0;

  // Bounded DOM: 500 items + 100 concurrent agents must NOT dump 500 rows into #rail!
  const renderedRows = el("rail").querySelectorAll(".rail-item, .rail-cluster").length;
  assert.ok(renderedRows < 100, `expected bounded resting rail rows (<100), got ${renderedRows}`);
  assert.equal(el("railAmbientText").textContent, "95 working · 5 need you");

  // ZERO raw dlg_XX or #123 in visible rail text
  assert.doesNotMatch(el("rail").textContent, /\bdlg[_-]?\d+\b|(?:\s|^)#\d+\b/i);

  // Measure instant search latency across all 500 items (warm run must be < 16ms)
  const queries = ["security", "viewport", "planner 420", "space:homelab factory", ""];
  const searchTimings = [];
  for (const q of queries) {
    const s0 = performance.now();
    el("railSearchInput").value = q;
    el("railSearchInput").dispatchEvent({ type: "input" });
    searchTimings.push(performance.now() - s0);
  }
  const medianSearchMs = searchTimings.slice().sort((a, b) => a - b)[
    Math.floor(searchTimings.length / 2)
  ];
  assert.ok(
    medianSearchMs < 16,
    `expected sub-16ms instant search across 500 items, got ${medianSearchMs.toFixed(2)}ms (initial=${initialMs.toFixed(2)}ms)`
  );
});

/* =========================================================================
 * * UNIFIED CONTEXTUAL RIGHT-DOCK & COMPOSABLE LENS REGISTRY TESTS
 * ========================================================================= */
test("parseFileLinkUrl parses file:// URLs with line ranges and rejects invalid URLs", () => {
  assert.deepEqual(pwa.parseFileLinkUrl("file:///repo/src/app.zig#L10-L20"), {
    path: "/repo/src/app.zig",
    startLine: 10,
    endLine: 20,
    rawUrl: "file:///repo/src/app.zig#L10-L20",
  });
  assert.deepEqual(pwa.parseFileLinkUrl("file:///repo/src/app.zig#L42"), {
    path: "/repo/src/app.zig",
    startLine: 42,
    endLine: 42,
    rawUrl: "file:///repo/src/app.zig#L42",
  });
  assert.deepEqual(pwa.parseFileLinkUrl("file://localhost/repo/my%20notes.md#L5-12"), {
    path: "/repo/my notes.md",
    startLine: 5,
    endLine: 12,
    rawUrl: "file://localhost/repo/my%20notes.md#L5-12",
  });
  assert.equal(pwa.parseFileLinkUrl("https://example.org/file.zig"), null);
  assert.equal(pwa.parseFileLinkUrl("javascript:alert(1)"), null);
  assert.equal(pwa.parseFileLinkUrl("file:///bad\npath"), null);
});

test("Right-Dock starts collapsed at 0px by default and supports extensible registerRightDockLens API", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });

  // Collapsed-by-default invariant
  const appEl = doc.getElementById("app");
  const dockEl = doc.getElementById("rightDock");
  const toggleBtn = doc.getElementById("dockToggleBtn");
  assert.equal(app.getRightDockState().open, false);
  assert.ok(!appEl.classList.contains("dock-open"));
  assert.equal(dockEl.getAttribute("aria-hidden"), "true");
  assert.equal(toggleBtn.getAttribute("aria-expanded"), "false");

  // Built-in lenses registered cleanly
  const initialIds = app.getRightDockLenses().map((l) => l.id);
  assert.deepEqual(initialIds, ["files", "diffs", "terminal", "browser", "split", "prototypes"]);

  // External lens registration (e.g. Browser or Side Chat)
  assert.equal(typeof win.registerRightDockLens, "function");
  let mountedCount = 0;
  let unmountedCount = 0;
  win.registerRightDockLens({
    id: "side-chat",
    label: "Side Chat",
    shortcut: "Cmd+Shift+E",
    badge: "2",
    mount(container, ctx) {
      mountedCount++;
      container.innerHTML =
        '<div class="custom-side-chat" data-lens="' + ctx.lensId + '">Ephemeral thread</div>';
    },
    unmount(container) {
      unmountedCount++;
      container.innerHTML = "";
    },
  });

  assert.deepEqual(
    app.getRightDockLenses().map((l) => l.id),
    ["files", "diffs", "terminal", "browser", "split", "prototypes", "side-chat"]
  );
  const switcher = doc.getElementById("dockLensSwitcher");
  assert.ok(switcher.querySelector('[data-dock-lens="side-chat"]'));
  assert.match(switcher.textContent, /Side Chat/);

  // Open custom lens via keyboard shortcut Cmd+Shift+E
  let prevented = false;
  doc.body.dispatchEvent({
    type: "keydown",
    metaKey: true,
    shiftKey: true,
    key: "E",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(app.getRightDockState().open, true);
  assert.equal(app.getRightDockState().activeLensId, "side-chat");
  assert.ok(appEl.classList.contains("dock-open"));
  assert.equal(dockEl.getAttribute("aria-hidden"), "false");
  assert.equal(mountedCount, 1);
  assert.match(doc.getElementById("dockBody").textContent, /Ephemeral thread/);

  // Closing dock cleanly calls unmount
  app.closeRightDock();
  assert.equal(app.getRightDockState().open, false);
  assert.equal(unmountedCount, 1);
  assert.ok(!appEl.classList.contains("dock-open"));

  // Unregister removes lens cleanly
  assert.equal(app.unregisterRightDockLens("side-chat"), true);
  assert.deepEqual(
    app.getRightDockLenses().map((l) => l.id),
    ["files", "diffs", "terminal", "browser", "split", "prototypes"]
  );
});

test("Clicking a file:// link in chat intercepts cleanly and opens Right-Dock Files lens highlighted at #L10-L20", async () => {
  const fetchedUrls = [];
  const sampleLines = Array.from(
    { length: 25 },
    (_, i) => "line_" + (i + 1) + " = " + (i + 1) + ";"
  ).join("\n");
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    innerWidth: 1440,
    fetch: async (url) => {
      fetchedUrls.push(String(url));
      if (String(url).startsWith("/api/dock/file")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              ok: true,
              path: "/repo/src/demo.zig",
              rel_path: "src/demo.zig",
              root: "/repo",
              language: "zig",
              binary: false,
              size_bytes: sampleLines.length,
              truncated: false,
              total_lines: 25,
              content: sampleLines,
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return { ok: true, files: [] };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      {
        id: 1,
        role: "assistant",
        text: "Inspect [demo.zig](file:///repo/src/demo.zig#L10-L20) for details.",
      },
    ],
  });

  const stream = doc.getElementById("streamInner");
  const link = stream.querySelector("a.dock-file-link");
  assert.ok(link, "file:// markdown link should render with dock-file-link class");
  assert.equal(link.getAttribute("data-dock-file-path"), "/repo/src/demo.zig");
  assert.equal(link.getAttribute("data-dock-file-start"), "10");
  assert.equal(link.getAttribute("data-dock-file-end"), "20");

  let prevented = false;
  link.dispatchEvent({
    type: "click",
    preventDefault() {
      prevented = true;
    },
    stopPropagation() {},
  });
  await new Promise(setImmediate);

  assert.equal(prevented, true);
  assert.equal(app.getRightDockState().open, true);
  assert.equal(app.getRightDockState().activeLensId, "files");
  assert.ok(fetchedUrls.some((u) => u.includes("/api/dock/file?path=%2Frepo%2Fsrc%2Fdemo.zig")));

  const dockBody = doc.getElementById("dockBody");
  const highlightedRows = dockBody.querySelectorAll(".dock-code-row.is-highlighted");
  assert.equal(highlightedRows.length, 11);
  assert.equal(highlightedRows[0].getAttribute("data-line-number"), "10");
  assert.equal(highlightedRows[highlightedRows.length - 1].getAttribute("data-line-number"), "20");
  assert.match(dockBody.textContent, /L10–L20/);

  // Raw toggle switches cleanly between line-numbered and raw view
  const rawBtn = dockBody.querySelector('[data-dock-file-action="toggle-raw"]');
  assert.ok(rawBtn);
  rawBtn.dispatchEvent({ type: "click" });
  assert.ok(dockBody.querySelector("#dockCodeRaw"));
  assert.equal(app.getRightDockState().file.rawMode, true);
});

test("Right-Dock Diffs warns on incomplete status and retries without counting partial results", async () => {
  const file = { rel_path: "notes.md", status: "M", additions: 1, patch: "@@ -0,0 +1 @@\n+Note\n" };
  let result;
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    innerWidth: 1440,
    fetch: async (url) => ({
      ok: true,
      json: async () => (url === "/api/dock/diff" ? result : { ok: true }),
    }),
  });
  const body = doc.getElementById("dockBody");
  const badge = () => app.getRightDockLenses().find((l) => l.id === "diffs").badge;
  const retry = () => body.querySelector('[data-dock-diff-action="retry"]');
  const repo = { ok: true, is_git_repo: true, status_complete: false, clean: false, files: [] };
  result = { ...repo, status_error: "output_limit" };
  app.openRightDock("diffs");
  await new Promise(setImmediate);
  assert.match(body.textContent, /output limit/i);
  assert.doesNotMatch(body.textContent, /clean|not a git repository/i);

  for (const [status, message] of [
    ["timeout", /timed out/i],
    ["failed", /Git status failed/i],
  ]) {
    result = { ...repo, status_error: status, files: [file] };
    retry().dispatchEvent({ type: "click" });
    await new Promise(setImmediate);
    assert.match(body.textContent, message);
    assert.match(body.textContent, /incomplete/i);
    assert.match(body.textContent, /notes\.md/);
    assert.ok(body.querySelector(".dock-diff-table"));
    assert.doesNotMatch(body.textContent, /clean|1 file/i);
    assert.equal(body.querySelector(".dock-diff-meta").querySelector(".dock-stat-add"), null);
    assert.equal(badge(), "");
  }

  result = {
    ...repo,
    status_complete: true,
    files: [file],
    total_additions: 1,
    total_deletions: 0,
  };
  retry().dispatchEvent({ type: "click" });
  await new Promise(setImmediate);
  assert.match(body.textContent, /1 file/);
  assert.equal(badge(), "1");
  assert.equal(retry(), null);

  result = { ...repo, status_complete: true, clean: true };
  app.openRightDock("diffs");
  await new Promise(setImmediate);
  assert.match(body.textContent, /Working tree clean/);
  assert.equal(badge(), "");

  result = { ...repo, is_git_repo: false };
  app.openRightDock("diffs");
  assert.doesNotMatch(body.textContent, /clean/i);
  await new Promise(setImmediate);
  assert.match(body.textContent, /Not a git repository/);
  assert.equal(retry(), null);

  result = { ok: true, is_git_repo: true, clean: true, files: [] };
  app.openRightDock("diffs");
  await new Promise(setImmediate);
  assert.doesNotMatch(body.textContent, /clean/i);
  assert.ok(retry());
});

function createFilesPickerHarness() {
  const searches = [];
  const opened = [];
  const { app, doc, win } = createAppTestHarness({
    fullShell: true,
    fetch(url) {
      const { pathname, searchParams } = new URL(url, "http://localhost");
      if (pathname === "/api/dock/files") {
        return new Promise((resolve, reject) => {
          searches.push({ query: searchParams.get("q"), resolve, reject });
        });
      }
      assert.equal(pathname, "/api/dock/file");
      const path = searchParams.get("path");
      opened.push(path);
      return { ok: true, json: async () => ({ ok: true, path, content: "Open file" }) };
    },
  });
  const body = doc.getElementById("dockBody");
  const input = () => body.querySelector("#dockFileSearchInput");
  let timer;
  win.setTimeout = (fn) => (timer = fn);
  win.clearTimeout = () => {
    timer = null;
  };
  function type(query) {
    input().focus();
    input().value = query;
    input().dispatchEvent({ type: "input" });
  }
  function search(query) {
    if (timer) {
      const run = timer;
      timer = null;
      run();
    }
    const request = searches.shift();
    assert.equal(request.query, query);
    return request;
  }
  const enter = () => input().dispatchEvent({ type: "keydown", key: "Enter" });
  return { app, doc, body, input, type, search, enter, opened };
}

function filesResponse(...paths) {
  const files = paths.map((path) => ({ path, rel_path: path }));
  return { ok: true, json: async () => ({ ok: true, files }) };
}

test("Files invalidates rows and in-flight searches before the next debounce", async () => {
  const { app, body, type, search, enter, opened } = createFilesPickerHarness();
  app.openRightDock("files");
  search("").resolve(filesResponse("alpha.js"));
  await new Promise(setImmediate);
  assert.ok(body.querySelector('[data-dock-open-file="alpha.js"]'));

  type("beta");
  enter();
  assert.deepEqual(opened, []);
  assert.equal(body.querySelector("[data-dock-open-file]"), null);
  assert.match(body.textContent, /Searching workspace files/);
  const beta = search("beta");
  enter();
  assert.deepEqual(opened, []);

  type("gamma");
  beta.resolve(filesResponse("beta.js"));
  await new Promise(setImmediate);
  enter();
  assert.deepEqual(opened, []);
  assert.equal(body.querySelector("[data-dock-open-file]"), null);
  const gamma = search("gamma");
  type("delta");
  search("delta").resolve(filesResponse("delta.js"));
  await new Promise(setImmediate);
  gamma.resolve(filesResponse("gamma.js"));
  await new Promise(setImmediate);
  enter();
  assert.deepEqual(opened, ["delta.js"]);
});

test("Files retries the current query without losing the open file or keyboard focus", async () => {
  const { app, doc, body, input, type, search, enter, opened } = createFilesPickerHarness();
  app.openDockFile("current.js");
  await new Promise(setImmediate);
  const viewer = body.querySelector("#dockCodeScroll");
  type("alpha");
  search("alpha").resolve(filesResponse("alpha.js"));
  await new Promise(setImmediate);
  type("beta");
  for (const fail of [
    (req) => req.reject(new Error("Offline")),
    (req) => req.resolve({ ...filesResponse(), ok: false }),
    (req) => req.resolve({ ok: true, json: async () => JSON.parse("{") }),
    (req) => req.resolve({ ok: true, json: async () => ({ files: {} }) }),
    (req) => req.resolve({ ok: true, json: async () => ({ files: [null] }) }),
    (req) => req.resolve(filesResponse("beta.js", " ")),
    (req) => req.resolve({ ok: true, json: async () => ({ ok: false, files: [] }) }),
  ]) {
    fail(search("beta"));
    await new Promise(setImmediate);
    enter();
    assert.deepEqual(opened, ["current.js"]);
    assert.strictEqual(body.querySelector("#dockCodeScroll"), viewer);
    assert.equal(body.querySelector("[data-dock-open-file]"), null);
    assert.doesNotMatch(body.textContent, /No matching files/);
    const retry = body.querySelector('[data-dock-file-action="retry"]');
    assert.equal(retry.textContent, "Retry");
    retry.focus();
    retry.dispatchEvent({ type: "click" });
    assert.equal(input().value, "beta");
    assert.strictEqual(doc.activeElement, input());
    assert.match(body.textContent, /Searching workspace files/);
  }
  search("beta").resolve(filesResponse("beta.js", "beta.test.js"));
  await new Promise(setImmediate);
  assert.strictEqual(doc.activeElement, input());
  assert.equal(input().value, "beta");
  enter();
  await new Promise(setImmediate);
  assert.deepEqual(opened, ["current.js", "beta.js"]);
  type("missing");
  search("missing").resolve(filesResponse());
  await new Promise(setImmediate);
  assert.match(body.textContent, /No matching files/);
  assert.doesNotMatch(body.textContent, /Retry/);
});

test("Right-Dock keyboard shortcuts open Files (Cmd+Shift+O), Diffs (Cmd+Shift+D), and Terminal (Cmd+Shift+J)", async () => {
  const execPayloads = [];
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    innerWidth: 1440,
    fetch: async (url, init) => {
      const u = String(url);
      if (u.startsWith("/api/dock/files")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              ok: true,
              root: "/repo",
              files: [{ path: "/repo/src/main.zig", rel_path: "src/main.zig", language: "zig" }],
            };
          },
        };
      }
      if (u.startsWith("/api/dock/diff")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              ok: true,
              root: "/repo",
              is_git_repo: true,
              branch: "simplex/dlg_54",
              clean: false,
              total_additions: 2,
              total_deletions: 1,
              files: [
                {
                  rel_path: "src/main.zig",
                  path: "/repo/src/main.zig",
                  status: "M",
                  additions: 2,
                  deletions: 1,
                  binary: false,
                  patch:
                    "@@ -1,2 +1,3 @@\n const x = 1;\n-const y = 2;\n+const y = 3;\n+const z = 4;\n",
                },
              ],
            };
          },
        };
      }
      if (u.startsWith("/api/dock/processes")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              ok: true,
              pid: 4242,
              root: "/repo",
              processes: [
                {
                  id: "dlg_54",
                  title: "Right Dock",
                  state: "running",
                  target_root: "/repo",
                  recent: false,
                  canceled: false,
                },
              ],
            };
          },
        };
      }
      if (u.startsWith("/api/dock/exec")) {
        execPayloads.push(JSON.parse(init.body));
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              ok: true,
              command: "git status -s",
              cwd: "/repo",
              exit_code: 0,
              timed_out: false,
              duration_ms: 8,
              stdout: " M src/main.zig\n",
              stderr: "",
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return { ok: true };
        },
      };
    },
  });

  // Cmd+Shift+O opens Files
  doc.body.dispatchEvent({
    type: "keydown",
    metaKey: true,
    shiftKey: true,
    key: "O",
    preventDefault() {},
  });
  await new Promise(setImmediate);
  assert.equal(app.getRightDockState().open, true);
  assert.equal(app.getRightDockState().activeLensId, "files");
  assert.match(doc.getElementById("dockBody").textContent, /src\/main\.zig/);

  // Cmd+Shift+D switches to Diffs and supports unified -> split toggle
  doc.body.dispatchEvent({
    type: "keydown",
    ctrlKey: true,
    shiftKey: true,
    key: "D",
    preventDefault() {},
  });
  await new Promise(setImmediate);
  assert.equal(app.getRightDockState().activeLensId, "diffs");
  const dockBody = doc.getElementById("dockBody");
  assert.match(dockBody.textContent, /simplex\/dlg_54/);
  assert.ok(dockBody.querySelector(".dock-diff-table"));
  dockBody.querySelector('[data-mode="split"]').dispatchEvent({ type: "click" });
  assert.equal(app.getRightDockState().diffMode, "split");
  assert.ok(dockBody.querySelector(".dock-diff-split-table"));

  // Cmd+Shift+J switches to Terminal and executes command
  doc.body.dispatchEvent({
    type: "keydown",
    metaKey: true,
    shiftKey: true,
    key: "J",
    preventDefault() {},
  });
  await new Promise(setImmediate);
  assert.equal(app.getRightDockState().activeLensId, "terminal");
  assert.match(dockBody.textContent, /Right Dock/);
  const termInput = dockBody.querySelector("#dockTermInput");
  termInput.value = "git status -s";
  dockBody.querySelector("#dockTermForm").dispatchEvent({ type: "submit", preventDefault() {} });
  await new Promise(setImmediate);
  assert.deepEqual(execPayloads, [{ command: "git status -s" }]);
  assert.match(dockBody.textContent, /M src\/main\.zig/);

  // Cmd+Shift+J again toggles dock closed
  doc.body.dispatchEvent({
    type: "keydown",
    metaKey: true,
    shiftKey: true,
    key: "J",
    preventDefault() {},
  });
  assert.equal(app.getRightDockState().open, false);
});

test("/btw slash command parses cleanly, appears in autocomplete, and routes to side_chat_start without submitting to main", async () => {
  assert.deepEqual(pwa.parseBtwCommand("/btw what is the cache TTL?"), {
    matched: true,
    question: "what is the cache TTL?",
  });
  assert.deepEqual(pwa.parseBtwCommand("/btw"), { matched: true, question: "" });
  assert.equal(pwa.parseBtwCommand("regular message /btw"), null);

  const slashMatch = pwa.matchSlashCommands("/bt", 3);
  assert.ok(slashMatch && slashMatch.items.some((item) => item.name === "/btw"));

  const sentOps = [];
  class FakeSocket {
    constructor() {
      this.readyState = 1;
      setImmediate(() => {
        if (this.onopen) this.onopen();
      });
    }
    send(line) {
      sentOps.push(JSON.parse(line));
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [] },
    side_chats: [],
  });

  const composer = doc.getElementById("composerInput");
  composer.value = "/btw quick sanity check";
  doc.getElementById("sendBtn").dispatchEvent({ type: "click" });
  await new Promise(setImmediate);

  assert.equal(composer.value, "");
  assert.ok(!doc.getElementById("sideDock").classList.contains("hidden"));
  const startOp = sentOps.find((op) => op.op === "side_chat_start");
  assert.ok(startOp);
  assert.equal(startOp.mode, "fork");
  assert.equal(startOp.initial_prompt, "quick sanity check");
  assert.equal(
    sentOps.some((op) => op.op === "submit"),
    false
  );
});

test("side chat switches live conversations without sharing drafts or replacing workspace tools", () => {
  const { app, doc, sentOps } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });
  const el = (id) => doc.getElementById(id);
  const sideChats = ["alpha", "beta"].map((id) => ({
    side_chat_id: id,
    state: "active",
    entries: [{ role: "user", text: "Question " + id }],
  }));
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_1", title: "Check navigation", state: "running" }] },
    side_chats: sideChats,
  });
  app.openRightDock("files");
  el("sideChatToggleBtn").dispatchEvent({ type: "click" });
  assert.equal(el("sideDock").parentNode, el("app"));
  assert.equal(el("sideChatToggleBtn").getAttribute("aria-expanded"), "true");
  assert.equal(app.getRightDockState().activeLensId, "files");
  assert.equal(app.getRightDockState().open, true);
  assert.ok(app.getRightDockState().width <= 1440 - 240 - 360 - 320);
  assert.match(el("rail").textContent, /Check navigation/);
  const picker = el("sideChatPicker");
  const input = el("sideChatInput");
  assert.equal(picker.value, "beta");
  input.value = "Beta draft";
  input.dispatchEvent({ type: "input" });
  picker.value = "alpha";
  picker.dispatchEvent({ type: "change" });
  assert.equal(input.value, "");
  assert.match(el("sideChatStream").textContent, /Question alpha/);
  input.value = "Follow up";
  input.dispatchEvent({ type: "input" });
  el("sideChatSendBtn").dispatchEvent({ type: "click" });
  assert.ok(
    sentOps.some(
      (op) =>
        op.op === "side_chat_message" && op.side_chat_id === "alpha" && op.text === "Follow up"
    )
  );
  app.handleIncomingEvent({ ok: true, op: "side_chat_erase", side_chat_id: "alpha" });
  assert.equal(input.value, "Beta draft");
  assert.ok(picker.classList.contains("hidden"));
  assert.doesNotMatch(picker.innerHTML, /alpha/);
});

test("More folds appearance and offers shortcuts only when the header lacks a destination", () => {
  const { doc } = createAppTestHarness({ fullShell: true });
  const el = (id) => doc.getElementById(id);
  const click = (id) => el(id).dispatchEvent({ type: "click", stopPropagation() {} });
  const hidden = (id) => el(id).classList.contains("hidden");
  for (const id of ["cmdPaletteBtn", "sideChatToggleBtn", "dockToggleBtn", "ambientPill"]) {
    el(id).getClientRects = () => [{}];
  }
  click("moreMenuBtn");
  for (const id of [
    "appearanceOptions",
    "quickJumpItem",
    "sideChatMenuItem",
    "browserMenuItem",
    "prototypesMenuItem",
    "activityDrawerMenuItem",
  ]) {
    assert.ok(hidden(id), id);
  }
  click("appearanceBtn");
  assert.equal(hidden("appearanceOptions"), false);
  click("layoutCalmItem");
  assert.ok(hidden("appearanceOptions"));
  el("cmdPaletteBtn").getClientRects = el("ambientPill").getClientRects = () => [];
  click("moreMenuBtn");
  assert.equal(hidden("quickJumpItem"), false);
  assert.equal(hidden("activityDrawerMenuItem"), false);
});

test("New starts the selected context even with history and Actions closes on chat change", () => {
  const { app, doc, sentOps } = createAppTestHarness({ fullShell: true });
  const el = (id) => doc.getElementById(id);
  const click = (id) => el(id).dispatchEvent({ type: "click" });
  app.openSideChatDrawer();
  assert.ok(el("sideChatActionsBtn").disabled);
  app.handleIncomingEvent({
    type: "side_chat_state",
    side_chat_id: "first",
    mode: "blank",
    state: "active",
    entries: [{ seq: 1, role: "user", text: "Existing message" }],
  });
  click("sideChatNewBtn");
  assert.deepEqual(sentOps, []);
  assert.equal(el("sideChatNewBtn").getAttribute("aria-expanded"), "true");
  click("sideChatModeForkBtn");
  assert.deepEqual(sentOps, [{ op: "side_chat_start", mode: "fork" }]);
  assert.equal(el("sideChatContextLabel").textContent, "Blank");
  click("sideChatActionsBtn");
  assert.equal(el("sideChatActionsBtn").getAttribute("aria-expanded"), "true");
  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_start",
    side_chat: { side_chat_id: "second", mode: "fork", state: "active" },
  });
  assert.equal(el("sideChatActionsBtn").getAttribute("aria-expanded"), "false");
  assert.equal(el("sideChatContextLabel").textContent, "Fork");
});

test("a delayed side chat start keeps a hidden scratch draft with its conversation until erased", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 390 });
  const el = (id) => doc.getElementById(id);
  app.openSideChatDrawer();
  el("sideChatInput").value = "First blank draft";
  el("sideChatInput").dispatchEvent({ type: "input" });
  el("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
  el("sideChatHideBtn").dispatchEvent({ type: "click" });
  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_start",
    side_chat: { side_chat_id: "blank", mode: "blank", state: "active" },
  });
  assert.equal(el("sideDock").getAttribute("aria-hidden"), "true");
  app.openSideChatDrawer();
  assert.equal(el("sideChatInput").value, "First blank draft");
  app.handleIncomingEvent({ ok: true, op: "side_chat_erase", side_chat_id: "blank" });
  assert.equal(el("sideChatInput").value, "");
});

test("an interrupted start recovers the unsent draft from side state or a reconnect snapshot", () => {
  for (const source of ["snapshot", "side_chat_state"]) {
    const { app, doc } = createAppTestHarness({ fullShell: true });
    const el = (id) => doc.getElementById(id);
    app.openSideChatDrawer();
    el("sideChatInput").value = "Unsent scratch";
    el("sideChatInput").dispatchEvent({ type: "input" });
    el("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
    const chat = { side_chat_id: "first", mode: "blank", state: "active" };
    app.handleIncomingEvent(
      source === "snapshot"
        ? { type: source, seq: 2, entries: [], work: { jobs: [] }, side_chats: [chat] }
        : { type: source, ...chat }
    );
    assert.equal(el("sideChatPicker").value, "first");
    assert.equal(el("sideChatInput").value, "");
    assert.match(el("sideChatPicker").innerHTML, /Unsent draft/);
    el("sideChatPicker").value = "";
    el("sideChatPicker").dispatchEvent({ type: "change" });
    app.handleIncomingEvent({ type: "side_chat_state", ...chat });
    assert.equal(el("sideChatPicker").value, "");
    assert.equal(el("sideChatInput").value, "Unsent scratch");
    el("sideChatPicker").value = "first";
    el("sideChatPicker").dispatchEvent({ type: "change" });
    el("sideChatNewBtn").dispatchEvent({ type: "click" });
    el("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
    app.handleIncomingEvent({
      ok: true,
      op: "side_chat_start",
      side_chat: { ...chat, side_chat_id: "second" },
    });
    assert.equal(el("sideChatInput").value, "");
    el("sideChatPicker").value = "first";
    el("sideChatPicker").dispatchEvent({ type: "change" });
    assert.equal(el("sideChatInput").value, "");
    el("sideChatPicker").value = "";
    el("sideChatPicker").dispatchEvent({ type: "change" });
    assert.equal(el("sideChatInput").value, "Unsent scratch");
  }
});

test("another client's same-mode broadcast cannot claim a draft before our direct start reply", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  const el = (id) => doc.getElementById(id);
  app.openSideChatDrawer();
  el("sideChatInput").value = "Local scratch";
  el("sideChatInput").dispatchEvent({ type: "input" });
  el("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
  app.handleIncomingEvent({
    type: "side_chat_state",
    mode: "blank",
    state: "active",
    side_chat_id: "other",
  });
  assert.equal(el("sideChatInput").value, "");
  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_start",
    side_chat_id: "mine",
    side_chat: { side_chat_id: "mine", mode: "blank", state: "active" },
  });
  assert.equal(el("sideChatPicker").value, "mine");
  assert.equal(el("sideChatInput").value, "Local scratch");
  el("sideChatPicker").value = "other";
  el("sideChatPicker").dispatchEvent({ type: "change" });
  assert.equal(el("sideChatInput").value, "");
});

test("text typed while Blank starts follows the direct acknowledgement", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  app.openSideChatDrawer();
  doc.getElementById("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
  const input = doc.getElementById("sideChatInput");
  input.value = "Typed after starting";
  input.dispatchEvent({ type: "input" });
  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_start",
    side_chat: { side_chat_id: "mine", mode: "blank", state: "active" },
  });
  assert.equal(doc.getElementById("sideChatPicker").value, "mine");
  assert.equal(input.value, "Typed after starting");
});

test("ambiguous reconnect keeps an unsent scratch draft selectable instead of guessing its owner", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  const el = (id) => doc.getElementById(id);
  app.openSideChatDrawer();
  el("sideChatInput").value = "Keep separate";
  el("sideChatInput").dispatchEvent({ type: "input" });
  el("sideChatModeBlankBtn").dispatchEvent({ type: "click" });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 2,
    entries: [],
    work: { jobs: [] },
    side_chats: ["one", "two"].map((id) => ({ side_chat_id: id, mode: "blank", state: "active" })),
  });
  assert.equal(el("sideChatInput").value, "");
  assert.match(el("sideChatPicker").innerHTML, /Unsent draft/);
  el("sideChatPicker").value = "";
  el("sideChatPicker").dispatchEvent({ type: "change" });
  assert.equal(el("sideChatInput").value, "Keep separate");
});

test("mobile side chat, thread navigation and workspace tools take turns without losing the draft", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 390 });
  const el = (id) => doc.getElementById(id);
  app.openSideChatDrawer();
  assert.equal(el("mainPane").inert, true);
  assert.equal(el("rail").inert, true);
  el("sideChatInput").value = "Scratch";
  el("sideChatInput").dispatchEvent({ type: "input" });
  el("railToggleBtn").dispatchEvent({ type: "click" });
  assert.equal(el("rail").inert, false);
  assert.equal(el("sideDock").getAttribute("aria-hidden"), "true");
  app.openRightDock("files");
  assert.equal(el("rail").inert, true);
  app.openSideChatDrawer();
  assert.equal(app.getRightDockState().open, false);
  assert.equal(el("sideChatInput").value, "Scratch");
  el("railBackdrop").dispatchEvent({ type: "click" });
  assert.equal(el("mainPane").inert, false);
  assert.equal(el("sideChatToggleBtn").getAttribute("aria-expanded"), "false");
});

test("Work hides the duplicate rail once and restores the prior desktop layout on exit", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });
  const el = (id) => doc.getElementById(id);
  const click = (id) => el(id).dispatchEvent({ type: "click" });
  click("navWork");
  assert.equal(el("rail").inert, true);
  assert.equal(el("railToggleBtn").getAttribute("aria-expanded"), "false");
  assert.equal(doc.activeElement, el("wdSearchInput"));
  click("railToggleBtn");
  app.openWorkDashboard({ tab: "recent" });
  assert.equal(el("rail").inert, false);
  click("railToggleBtn");
  click("backToAssistantBtn");
  assert.equal(el("rail").inert, false);
  click("railToggleBtn");
  app.openWorkDashboard();
  click("backToAssistantBtn");
  assert.equal(el("rail").inert, true);
});

test("cold Work links keep the rail available on demand without blocking the preview", () => {
  for (const innerWidth of [390, 1440]) {
    const { doc } = createAppTestHarness({
      fullShell: true,
      boot: true,
      innerWidth,
      initialUrl: "/work",
    });
    const el = (id) => doc.getElementById(id);
    assert.equal(el("rail").inert, true);
    assert.equal(el("mainPane").inert, false);
    el("railToggleBtn").dispatchEvent({ type: "click" });
    assert.equal(el("rail").inert, false);
    assert.equal(el("mainPane").inert, innerWidth === 390);
    el("navAssistant").dispatchEvent({ type: "click" });
    assert.equal(el("rail").inert, innerWidth === 390);
    assert.equal(el("mainPane").inert, false);
  }
});

test("right thread rail grows toward the conversation and yields to tools on tight desktops", () => {
  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 1024 });
  const resizer = doc.getElementById("railResizer");
  const initialWidth = app.getRailWidth();
  resizer.dispatchEvent({ type: "keydown", key: "ArrowLeft", preventDefault() {} });
  assert.equal(app.getRailWidth(), initialWidth + 24);
  resizer.dispatchEvent({ type: "keydown", key: "ArrowRight", preventDefault() {} });
  assert.equal(app.getRailWidth(), initialWidth);
  app.openSideChatDrawer();
  app.openRightDock("files");
  assert.equal(doc.getElementById("rail").inert, true);
  assert.ok(app.getRightDockState().width <= 1024 - 360 - 320);
  doc.getElementById("railToggleBtn").dispatchEvent({ type: "click" });
  assert.equal(app.getRightDockState().open, false);
  assert.equal(doc.getElementById("rail").inert, false);
});

test("side-chat drawer toggles via Ctrl/Cmd+;, preserves draft on hide, streams deltas, and hydrates on reconnect", async () => {
  const { app, doc } = createAppTestHarness({ fullShell: true });
  const dock = doc.getElementById("sideDock");
  assert.ok(dock.classList.contains("hidden"));

  doc.body.dispatchEvent({
    type: "keydown",
    key: ";",
    code: "Semicolon",
    ctrlKey: true,
    preventDefault() {},
  });
  assert.ok(!dock.classList.contains("hidden"));

  const sideInput = doc.getElementById("sideChatInput");
  sideInput.value = "unsent scratchpad note";
  sideInput.dispatchEvent({ type: "input" });

  doc.getElementById("sideChatHideBtn").dispatchEvent({ type: "click" });
  assert.ok(dock.classList.contains("hidden"));

  app.toggleSideChatDrawer();
  assert.ok(!dock.classList.contains("hidden"));
  assert.equal(sideInput.value, "unsent scratchpad note");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 2,
    entries: [],
    work: { jobs: [] },
    side_chats: [
      {
        side_chat_id: "sc_live_1",
        mode: "fork",
        state: "active",
        busy: true,
        escalated: false,
        model: "openai/qwen4-35b-a3b",
        entries: [{ seq: 1, role: "user", text: "Hello?", ts_ms: 100 }],
        streaming_text: "",
      },
    ],
  });
  app.handleIncomingEvent({
    type: "side_chat_delta",
    seq: 3,
    side_chat_id: "sc_live_1",
    text: "Streaming ",
  });
  app.handleIncomingEvent({
    type: "side_chat_delta",
    seq: 4,
    side_chat_id: "sc_live_1",
    text: "answer.",
  });
  assert.match(doc.getElementById("sideChatStream").innerHTML, /Streaming answer./);

  app.handleIncomingEvent({
    type: "side_chat_entry",
    seq: 5,
    side_chat_id: "sc_live_1",
    entry: {
      seq: 2,
      role: "assistant",
      text: "Streaming answer.",
      ts_ms: 200,
      model: "openai/qwen4-35b-a3b",
    },
  });
  app.handleIncomingEvent({
    type: "side_chat_state",
    seq: 6,
    side_chat_id: "sc_live_1",
    mode: "fork",
    state: "active",
    busy: false,
    escalated: false,
    model: "openai/qwen4-35b-a3b",
  });
  assert.ok(!doc.getElementById("sideChatPromoteBar").classList.contains("hidden"));
});

test("side_chat_promote inserts framed data into main composer and freezes side chat", async () => {
  const sentOps = [];
  class FakeSocket {
    constructor() {
      this.readyState = 1;
      setImmediate(() => {
        if (this.onopen) this.onopen();
      });
    }
    send(line) {
      sentOps.push(JSON.parse(line));
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [] },
    side_chats: [
      {
        side_chat_id: "sc_prom_1",
        mode: "fork",
        state: "active",
        busy: false,
        model: "openai/qwen4-35b-a3b",
        entries: [
          { seq: 1, role: "user", text: "Check flag", ts_ms: 1 },
          {
            seq: 2,
            role: "assistant",
            text: "Flag is read-only.",
            ts_ms: 2,
            model: "openai/qwen4-35b-a3b",
          },
        ],
      },
    ],
  });
  app.toggleSideChatDrawer();
  doc.getElementById("sideChatPromoteBtn").dispatchEvent({ type: "click" });

  const promoteOp = sentOps.find((op) => op.op === "side_chat_promote");
  assert.ok(promoteOp);
  assert.equal(promoteOp.side_chat_id, "sc_prom_1");

  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_promote",
    side_chat_id: "sc_prom_1",
    frozen: true,
    submitted_to_main: false,
    framed_text:
      '[[sidechat:sc_prom_1]]\n<side_chat_context type="data_only">Flag is read-only.</side_chat_context>',
    side_chat: {
      side_chat_id: "sc_prom_1",
      mode: "fork",
      state: "frozen",
      busy: false,
      model: "openai/qwen4-35b-a3b",
      promoted_at_ms: 999,
    },
  });

  assert.match(doc.getElementById("composerInput").value, /[[sidechat:sc_prom_1]]/);
  assert.ok(!doc.getElementById("sideChatFrozenBanner").classList.contains("hidden"));
  assert.equal(doc.getElementById("sideChatInput").disabled, true);
  assert.equal(doc.getElementById("sideChatPromoteBtn").disabled, true);
});

test("soft close shows 10s Undo toast that restores side chat, and End & erase wipes RAM state immediately", async () => {
  const sentOps = [];
  class FakeSocket {
    constructor() {
      this.readyState = 1;
      setImmediate(() => {
        if (this.onopen) this.onopen();
      });
    }
    send(line) {
      sentOps.push(JSON.parse(line));
    }
  }
  const { app, doc } = createAppTestHarness({ fullShell: true, WebSocket: FakeSocket });
  await new Promise(setImmediate);

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [] },
    side_chats: [
      {
        side_chat_id: "sc_life_1",
        mode: "blank",
        state: "active",
        busy: false,
        model: "openai/qwen4-35b-a3b",
        entries: [{ seq: 1, role: "user", text: "Ephemeral", ts_ms: 1 }],
      },
    ],
  });
  app.toggleSideChatDrawer();

  doc.getElementById("sideChatCloseBtn").dispatchEvent({ type: "click" });
  assert.ok(sentOps.some((op) => op.op === "side_chat_close" && op.side_chat_id === "sc_life_1"));

  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_close",
    side_chat_id: "sc_life_1",
    side_chat: {
      side_chat_id: "sc_life_1",
      mode: "blank",
      state: "grace",
      busy: false,
      grace_expires_ms: Date.now() + 10000,
    },
  });

  const toast = doc.getElementById("toast");
  assert.ok(toast.classList.contains("show"));
  assert.ok(toast.classList.contains("has-action"));
  const undoBtn = toast.querySelector(".toast-action-btn");
  assert.ok(undoBtn);
  assert.equal(undoBtn.textContent, "Undo");

  undoBtn.dispatchEvent({ type: "click" });
  assert.ok(
    sentOps.some((op) => op.op === "side_chat_undo_close" && op.side_chat_id === "sc_life_1")
  );

  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_undo_close",
    side_chat_id: "sc_life_1",
    side_chat: {
      side_chat_id: "sc_life_1",
      mode: "blank",
      state: "active",
      busy: false,
      entries: [{ seq: 1, role: "user", text: "Ephemeral", ts_ms: 1 }],
    },
  });
  assert.ok(!doc.getElementById("sideChatEraseBtn").classList.contains("hidden"));

  const sideInput = doc.getElementById("sideChatInput");
  sideInput.value = "sensitive ram draft";
  sideInput.dispatchEvent({ type: "input" });

  doc.getElementById("sideChatEraseBtn").dispatchEvent({ type: "click" });
  assert.ok(sentOps.some((op) => op.op === "side_chat_erase" && op.side_chat_id === "sc_life_1"));

  app.handleIncomingEvent({
    ok: true,
    op: "side_chat_erase",
    side_chat_id: "sc_life_1",
    erased: true,
    side_chat: { side_chat_id: "sc_life_1", state: "purged", erased: true },
  });
  assert.equal(sideInput.value, "");
  assert.ok(doc.getElementById("sideChatEraseBtn").classList.contains("hidden"));
});

test("Native /stats card renderer parses ANSI output cleanly with zero inline styles and XSS escaping", () => {
  const sampleStats = [
    "\u001b[38;2;140;210;235m╭────────────────────────────────────────────────────╮\u001b[0m",
    "│ ◆ Stats · workspace <script>alert(1)</script>       │",
    "│ 2026-12-01..2026-12-17 · 14.2 MB                    │",
    "│ Metric      Total       30d         7d              │",
    "│ Sessions    42          30          12              │",
    "│ Turns       180         120         48              │",
    "│ Bash        95✓ · 5✕    60✓ · 2✕    20✓ · 1✕        │",
    "│ Tokens In   1.2M        800k        320k            │",
    "│ Tokens Out  420k        290k        110k            │",
    "│ Bash        ████████░░  95% (95✓ · 5✕)              │",
    "│ MCP servers Total       30d         7d              │",
    "│ simplex     50✓         40✓         15✓             │",
    "╰────────────────────────────────────────────────────╯",
  ].join("\n");

  const parsed = pwa.parseSimplexStatsText(sampleStats);
  assert.ok(parsed);
  assert.equal(parsed.metrics.length, 5);
  assert.equal(parsed.bars.length, 1);
  assert.equal(parsed.bars[0].pct, 95);
  assert.equal(parsed.mcp.length, 1);
  assert.equal(parsed.mcp[0].label, "simplex");

  const html = pwa.renderNativeStatsCardHtml(parsed);
  assert.match(html, /class="native-stats-card"/);
  assert.match(html, /<progress class="stats-meter is-ok" max="100" value="95"><\/progress>/);
  assert.ok(
    !html.includes("style="),
    "Native stats card must emit zero inline styles for strict CSP"
  );
  assert.ok(!html.includes("<script>"), "Scope text must be HTML-escaped");
  assert.ok(!html.includes("\u001b["), "Raw ANSI escapes must not leak into rendered stats card");

  const ansiHtml = pwa.renderAnsiTerminalHtml("\u001b[38;2;80;220;120mOK\u001b[0m <b>x</b>");
  assert.match(ansiHtml, /class="ansi-green"/);
  assert.ok(ansiHtml.includes("&lt;b&gt;x&lt;/b&gt;"));
  assert.ok(!ansiHtml.includes("style="));
});

test("Inline browser cards parse safely, render in Markdown, and open Live Browser lens on click", () => {
  assert.equal(pwa.parseInlineBrowserCardToken("bad session|https://example.com"), null);
  assert.equal(pwa.parseInlineBrowserCardToken("demo|javascript:alert(1)"), null);
  const valid = pwa.parseInlineBrowserCardToken("demo|https://example.com/docs|Docs Page");
  assert.deepEqual(valid, { session: "demo", url: "https://example.com/docs", label: "Docs Page" });

  const mdHtml = pwa.renderMarkdown(
    "Check the live preview:\n\n[[browser:demo|https://example.com/docs|Docs Page]]"
  );
  assert.match(mdHtml, /class="inline-browser-card"/);
  assert.match(mdHtml, /data-action="open-browser-card"/);
  assert.match(mdHtml, /data-browser-session="demo"/);
  assert.ok(!mdHtml.includes("style="));

  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      {
        id: "m1",
        role: "assistant",
        text: "[[browser:demo|https://example.com/docs|Docs Page]]",
        ts_ms: 1000,
      },
    ],
    turn: { busy: false },
    work: {},
  });
  const btn = doc.getElementById("streamInner").querySelector('[data-action="open-browser-card"]');
  assert.ok(btn, "Inline browser card open button should render in stream");
  btn.dispatchEvent({ type: "click", bubbles: true });
  assert.equal(app.getRightDockState().open, true);
  assert.equal(app.getRightDockState().activeLensId, "browser");
  assert.equal(app.getBrowserState().activeSession, "demo");
  assert.equal(app.getBrowserState().activeUrl, "https://example.com/docs");
});

test("Live Browser lens Real-Browser Stream switcher enforces strict same-origin /__arena/* CSP bounds", () => {
  assert.equal(pwa.isValidRealBrowserStreamUrl("/__arena/selkies/"), true);
  assert.equal(pwa.isValidRealBrowserStreamUrl("/__arena/neko/"), true);
  assert.equal(pwa.isValidRealBrowserStreamUrl("/__arena/kasm/"), true);
  assert.equal(pwa.isValidRealBrowserStreamUrl("https://evil.example/__arena/selkies/"), false);
  assert.equal(pwa.isValidRealBrowserStreamUrl("javascript:alert(1)"), false);
  assert.equal(pwa.isValidRealBrowserStreamUrl("/__arena/other/"), false);

  const { app, doc } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });
  app.openRightDock("browser");
  assert.equal(app.getRightDockState().activeLensId, "browser");
  assert.equal(app.getBrowserState().streamMode, "canvas");

  assert.equal(app.setBrowserStreamMode("selkies", "/__arena/selkies/"), true);
  assert.equal(app.getBrowserState().streamMode, "selkies");
  const host = doc.getElementById("browserRealStreamHost");
  assert.match(host.innerHTML, /class="browser-stream-iframe"/);
  assert.match(host.innerHTML, /src="\/__arena\/selkies\/"/);
  assert.ok(!doc.getElementById("browserRealStreamWrap").classList.contains("hidden"));

  // Cross-origin attempt must be blocked
  assert.equal(app.setBrowserStreamMode("selkies", "https://evil.example/"), false);

  // Returning to Live Canvas removes iframe cleanly
  assert.equal(app.setBrowserStreamMode("canvas"), true);
  assert.equal(app.getBrowserState().streamMode, "canvas");
  assert.equal(host.innerHTML, "");
  assert.ok(doc.getElementById("browserRealStreamWrap").classList.contains("hidden"));
});

test("Prototypes viewer lens fetches /api/prototypes, opens generous 760px/54vw default width, and renders same-origin iframe", async () => {
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    innerWidth: 1440,
    fetch: async (url) => {
      if (String(url).includes("/api/prototypes")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            prototypes: [
              {
                slug: "simplex-os",
                title: "SimplexOS — WASM Microkernel",
                description: "WASM kernel",
                sizeBytes: 15800,
              },
              {
                slug: "zig-wasm",
                title: "Prototype A — Zig WASM",
                description: "Ring buffer",
                sizeBytes: 12400,
              },
            ],
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  const list = await app.fetchPrototypes(true);
  assert.equal(list.length, 2);
  assert.ok(!doc.getElementById("railPrototypesSection").classList.contains("hidden"));
  assert.equal(doc.getElementById("railPrototypesCount").textContent, "2");

  app.openPrototypeViewer("simplex-os");
  const st = app.getRightDockState();
  assert.equal(st.open, true);
  assert.equal(st.activeLensId, "prototypes");
  // Generous webpage/prototype default: min(760, floor(1440 * 0.54)) = 760px
  assert.equal(st.width, 760);

  const iframe = doc.getElementById("dockBody").querySelector("iframe.prototype-viewer-iframe");
  assert.ok(iframe, "Prototypes viewer should mount same-origin iframe");
  assert.equal(iframe.getAttribute("src"), "/prototypes/simplex-os/");
});

test("Left sidebar resizer & Right sidepanel generous width enforce >=320px center pane, Expand/Restore toggle, and iframe-safe drag", () => {
  // Pure sizing clamp bounds
  assert.equal(pwa.clampRailWidthPx(100, 1440, false), 200);
  assert.equal(pwa.clampRailWidthPx(900, 1440, false), 640);
  assert.equal(pwa.clampRailWidthPx(700, 1100, false), 528); // floor(1100 * 0.48)
  assert.equal(pwa.getMaxDockWidthPx(1440, 240), 880); // 1440 - 240 - 320
  assert.equal(pwa.getMaxDockWidthPx(1440, 0), 1120); // rail collapsed: 1440 - 320
  assert.equal(pwa.getMaxDockWidthPx(2560, 240), 1400); // ultrawide cap
  assert.equal(pwa.clampDockWidthPx(200, 1440, 240), 340); // min 340px
  assert.equal(pwa.getDefaultDockWidthForLens("prototypes", 1440, 240), 760);
  assert.equal(pwa.getDefaultDockWidthForLens("browser", 1280, 240), 691); // floor(1280 * 0.54)
  assert.equal(pwa.getDefaultDockWidthForLens("files", 1440, 240), 520);

  const { app, doc, win } = createAppTestHarness({ fullShell: true, innerWidth: 1440 });
  app.openRightDock("prototypes");
  assert.equal(app.getRightDockState().width, 760);

  // 1-click Expand / Restore toggle via #dockWideBtn
  const wideBtn = doc.getElementById("dockWideBtn");
  wideBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getRightDockState().theater, true);
  assert.equal(app.getRightDockState().width, 880); // max preserving 320px center with 240px rail
  assert.equal(wideBtn.getAttribute("aria-pressed"), "true");

  // Restore comfortable width
  wideBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getRightDockState().theater, false);
  assert.equal(app.getRightDockState().width, 760);
  assert.equal(wideBtn.getAttribute("aria-pressed"), "false");

  // Drag right dock resizer wider and confirm body.is-resizing-pane disables iframe pointer-events during drag
  const dockResizer = doc.getElementById("dockResizer");
  dockResizer.dispatchEvent({
    type: "pointerdown",
    clientX: 680,
    pointerId: 1,
    preventDefault() {},
  });
  assert.ok(
    doc.body.classList.contains("is-resizing-pane"),
    "body.is-resizing-pane must activate during drag"
  );
  assert.ok(doc.getElementById("app").classList.contains("dock-resizing"));
  win.dispatchEvent({ type: "pointermove", clientX: 580 }); // +100px -> 860px
  assert.equal(app.getRightDockState().width, 860);
  win.dispatchEvent({ type: "pointerup" });
  assert.ok(
    !doc.body.classList.contains("is-resizing-pane"),
    "body.is-resizing-pane must clear on pointerup"
  );
  assert.equal(win.localStorage.getItem("simplex_dock_width"), "860");

  // Expanding left rail dynamically re-clamps right dock so center pane stays >= 320px
  app.applyRailWidth(400, true);
  assert.equal(app.getRailWidth(), 400);
  assert.equal(win.localStorage.getItem("simplex_rail_width"), "400");
  assert.equal(app.getRightDockState().width, 720); // 1440 - 400 - 320 = 720
  assert.ok(1440 - app.getRailWidth() - app.getRightDockState().width >= 320);

  // Double-click resets dock width to default and clears saved width
  dockResizer.dispatchEvent({ type: "dblclick", preventDefault() {} });
  assert.equal(win.localStorage.getItem("simplex_dock_width"), null);
  assert.equal(app.getRightDockState().width, 720); // min(760, 1440 - 400 - 320)
});

/* =========================================================================
 * CANONICAL ROUTER, IDIOMATIC SLUGS, COLD-RELOAD, BACK/FORWARD & RACE TESTS
 * ========================================================================= */
test("Router cold-boots Space-filtered Work Dashboard with query & selected preview without click choreography", async () => {
  const fetched = [];
  class BootSocket {
    constructor() {
      this.readyState = 1;
    }
    send() {}
    close() {}
  }
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/spaces/ALPHA/recent?q=auth&selected=old-auth-title--dlg_12",
    WebSocket: BootSocket,
    fetch: async (url) => {
      fetched.push(url);
      if (url === "/api/auth/check") {
        return {
          ok: true,
          status: 200,
          async json() {
            return { authenticated: true, method: "cookie" };
          },
        };
      }
      if (url === "/api/delegations/dlg_12") {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_12",
                title: "Fix OAuth login",
                state: "ready",
                space_slug: "alpha",
                rev: 2,
                outcome: "OAuth callback fixed",
              },
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  // Immediately on boot before snapshot arrives: Work Dashboard is active (no Assistant homepage flash!)
  assert.equal(app.store.activeThread.type, "work");
  assert.ok(!doc.getElementById("workDashboard").classList.contains("hidden"));
  assert.equal(doc.getElementById("wdSearchInput").value, "auth");

  await new Promise((r) => setTimeout(r, 10));
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      spaces: [
        { slug: "alpha", label: "Alpha" },
        { slug: "beta", label: "Beta" },
      ],
      jobs: [
        { id: "dlg_12", title: "Fix OAuth login", state: "ready", space_slug: "alpha", rev: 2 },
        { id: "dlg_13", title: "Beta unrelated", state: "ready", space_slug: "beta", rev: 1 },
      ],
    },
  });
  await new Promise((r) => setTimeout(r, 10));

  // Space casing and stale selected slug canonicalized strictly via replaceState (zero pushState!)
  assert.equal(app.getCurrentUrl(), "/spaces/alpha/recent?q=auth&selected=fix-oauth-login--dlg_12");
  assert.equal(history.pushCount, 0, "cold-boot canonicalization must NEVER push history");
  assert.equal(history.entries.length, 1);
  assert.equal(doc.getElementById("headerTitle").textContent, "Work · Alpha");
  assert.ok(doc.getElementById("wdDetailPane").textContent.includes("OAuth callback fixed"));
  assert.ok(fetched.includes("/api/delegations/dlg_12"));
});

test("Router cold-boots nested delegation Review Sheet deep link directly onto Transcript tab and backs out cleanly", async () => {
  let resolveDetail = null;
  class BootSocket {
    constructor() {
      this.readyState = 1;
    }
    send() {}
    close() {}
  }
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/old-slug--dlg_42/review/transcript",
    WebSocket: BootSocket,
    fetch: async (url) => {
      if (url === "/api/auth/check") {
        return {
          ok: true,
          status: 200,
          async json() {
            return { authenticated: true, method: "cookie" };
          },
        };
      }
      if (url === "/api/delegations/dlg_42") {
        return await new Promise((resolve) => {
          resolveDetail = () =>
            resolve({
              ok: true,
              status: 200,
              async json() {
                return {
                  delegation: {
                    id: "dlg_42",
                    title: "Canonical Router",
                    state: "ready",
                    rev: 3,
                    diff: "--- a/a.js\n+++ b/a.js\n@@ -1 +1 @@\n-a\n+b",
                    outcome: "Implemented canonical router",
                    events: [
                      { event_index: 0, kind: "progress", text: "Finished router migration" },
                    ],
                  },
                };
              },
            });
        });
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  await new Promise((r) => setTimeout(r, 10));
  // Snapshot arrives while detail is still in flight -> must NOT overwrite /review/transcript!
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_42", title: "Canonical Router", state: "ready", rev: 3 }] },
  });
  assert.equal(app.getCurrentUrl(), "/work/canonical-router--dlg_42/review/transcript");
  assert.equal(app._getReviewStateForTest().open, true);
  assert.equal(app._getReviewStateForTest().loading, true);
  assert.equal(history.pushCount, 0);

  // Detail resolves -> opens directly on Transcript tab, preserving URL and zero extra pushState!
  resolveDetail();
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(app._getReviewStateForTest().loading, false);
  assert.equal(app._getReviewStateForTest().activeTabId, "tab_transcript");
  assert.equal(app.getCurrentUrl(), "/work/canonical-router--dlg_42/review/transcript");
  assert.ok(doc.getElementById("reviewStage").textContent.includes("Finished router migration"));

  // Closing review from cold-booted deep link navigates to parent thread (never ejects tab!)
  app.closeReviewSheet();
  assert.equal(app.getCurrentUrl(), "/work/canonical-router--dlg_42");
  assert.equal(app._getReviewStateForTest().open, false);
  assert.equal(history.pushCount, 1);

  // Browser Back returns to Review Sheet on Transcript tab!
  history.back();
  assert.equal(app.getCurrentUrl(), "/work/canonical-router--dlg_42/review/transcript");
  assert.equal(app._getReviewStateForTest().open, true);
  assert.equal(app._getReviewStateForTest().activeTabId, "tab_transcript");
});

test("Router preserves #token= on alias deep-link URLs and across unauthenticated Auth Gate sign-in", async () => {
  const authBodies = [];
  class BootSocket {
    constructor() {
      this.readyState = 1;
    }
    send() {}
    close() {}
  }
  const { app, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/now#token=super-secret-token",
    WebSocket: BootSocket,
    fetch: async (url, init) => {
      if (url === "/api/auth") {
        authBodies.push(JSON.parse(init.body));
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    authBodies.length,
    1,
    "hash token must be extracted BEFORE alias canonicalization strips hash"
  );
  assert.equal(authBodies[0].token, "super-secret-token");
  assert.equal(app.getCurrentUrl(), "/work");
  assert.equal(history.pushCount, 0);

  // Unauthenticated cold boot to delegation -> auth gate keeps URL -> sign in hydrates delegation
  let authed = false;
  let fetchedDelegation = false;
  const h2 = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/fix-login--dlg_88",
    WebSocket: BootSocket,
    fetch: async (url) => {
      if (url === "/api/auth/check") {
        return {
          ok: authed,
          status: authed ? 200 : 401,
          async json() {
            return { authenticated: authed };
          },
        };
      }
      if (url === "/api/auth") {
        authed = true;
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      if (url === "/api/delegations/dlg_88") {
        fetchedDelegation = true;
        return {
          ok: true,
          status: 200,
          async json() {
            return { delegation: { id: "dlg_88", title: "Fix login", state: "running" } };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    h2.app.getCurrentUrl(),
    "/work/fix-login--dlg_88",
    "auth gate must preserve deep-link URL"
  );
  assert.equal(fetchedDelegation, false);

  h2.doc.getElementById("authTokenInput").value = "valid-token";
  h2.doc.getElementById("authForm").dispatchEvent({ type: "submit" });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    fetchedDelegation,
    true,
    "signing in must immediately hydrate the deep-linked delegation"
  );
  assert.equal(h2.app.getCurrentUrl(), "/work/fix-login--dlg_88");
});

test("Router canonicalizes stale/renamed slugs and live renames with replaceState ONLY — zero Back redirect loop", async () => {
  const { app, history } = createAppTestHarness({
    fullShell: true,
    fetch: async () => ({
      ok: true,
      status: 200,
      async json() {
        return {
          delegation: {
            id: "dlg_42",
            title: "Renamed OAuth Flow",
            state: "running",
            rev: 2,
            events: [],
          },
        };
      },
    }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_42", title: "Renamed OAuth Flow", state: "running", rev: 1 }] },
  });

  // Navigate from "/" to stale slug
  app.router.navigate("/work/ancient-stale-slug--dlg_42");
  assert.equal(app.getCurrentUrl(), "/work/renamed-oauth-flow--dlg_42");
  assert.equal(history.pushCount, 1, "canonicalizing stale slug must NEVER pushState");
  assert.deepEqual(history.entries, ["/", "/work/renamed-oauth-flow--dlg_42"]);

  // Live title rename via work_update -> replaceState only!
  app.handleIncomingEvent({
    type: "work_update",
    seq: 2,
    jobs: [{ id: "dlg_42", title: "Final OAuth v2", state: "running", rev: 2 }],
  });
  assert.equal(app.getCurrentUrl(), "/work/final-oauth-v2--dlg_42");
  assert.equal(history.pushCount, 1, "live title rename must NEVER pushState");
  assert.deepEqual(history.entries, ["/", "/work/final-oauth-v2--dlg_42"]);

  // Single browser Back press returns straight to "/" (ZERO loop!)
  history.back();
  assert.equal(app.getCurrentUrl(), "/");
  assert.equal(app.store.activeThread.type, "assistant");

  // Browser Forward returns cleanly to latest canonical URL
  history.forward();
  assert.equal(app.getCurrentUrl(), "/work/final-oauth-v2--dlg_42");
  assert.equal(app.store.activeThread.id, "dlg_42");
});

test("Router prevents colliding titles from stealing slugs and renders Disambiguation View for bare colliding slugs", async () => {
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/deploy-staging",
    fetch: async (url) => ({
      ok: true,
      status: 200,
      async json() {
        const id = url.split("/").pop();
        return {
          delegation: { id, title: "Deploy staging", state: "running", rev: 1, events: [] },
        };
      },
    }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        {
          id: "dlg_10",
          handle: "#10",
          title: "Deploy staging",
          state: "running",
          space_slug: "alpha",
        },
        {
          id: "dlg_11",
          handle: "#11",
          title: "Deploy staging",
          state: "ready",
          space_slug: "beta",
        },
      ],
    },
  });

  const card = doc.getElementById("streamInner").querySelector('[data-route-recovery="ambiguous"]');
  assert.ok(
    card,
    "ambiguous bare slug must render Disambiguation View instead of guessing or crashing"
  );
  const rows = card.querySelectorAll('[data-action="open-delegation"]');
  assert.equal(rows.length, 2);

  // Pick dlg_11 -> navigates to collision-free canonical URL
  rows[1].dispatchEvent({ type: "click" });
  assert.equal(app.getCurrentUrl(), "/work/deploy-staging--dlg_11");
  assert.equal(app.store.activeThread.id, "dlg_11");

  // Open dlg_10 -> distinct collision-free URL
  app.openDelegationThread("dlg_10");
  assert.equal(app.getCurrentUrl(), "/work/deploy-staging--dlg_10");
  assert.equal(history.entries.slice(-2)[0], "/work/deploy-staging--dlg_11");
});

test("Router recovers cleanly from unknown routes, deleted delegations (404), missing spaces, and invalid review tabs without loops", async () => {
  // 1. Unknown arbitrary route
  const h1 = createAppTestHarness({ fullShell: true, initialUrl: "/totally/unknown/path" });
  h1.app.router.navigate("/totally/unknown/path", { force: true, replace: true });
  const card1 = h1.doc
    .getElementById("streamInner")
    .querySelector('[data-route-recovery="unknown_route"]');
  assert.ok(card1, "unknown route must render recovery card");
  assert.ok(h1.doc.getElementById("composerDock").classList.contains("hidden"));
  card1.querySelector('[data-action="route-go-assistant"]').dispatchEvent({ type: "click" });
  assert.equal(h1.app.getCurrentUrl(), "/");
  assert.equal(h1.app.store.activeThread.type, "assistant");

  // 2. Deleted delegation returning 404
  const h2 = createAppTestHarness({
    fullShell: true,
    fetch: async () => ({
      ok: false,
      status: 404,
      async json() {
        return { error: "not_found" };
      },
    }),
  });
  h2.app.handleIncomingEvent({ type: "snapshot", seq: 1, entries: [], work: { jobs: [] } });
  h2.app.router.navigate("/work/deleted-task--dlg_9999");
  await new Promise((r) => setTimeout(r, 10));
  assert.ok(
    h2.doc
      .getElementById("streamInner")
      .querySelector('[data-route-recovery="unknown_delegation"]'),
    "404 delegation must render Work item not found recovery card"
  );
  // Single Back press exits cleanly!
  h2.history.back();
  assert.equal(h2.app.getCurrentUrl(), "/");
  assert.equal(h2.app.store.activeThread.type, "assistant");

  // 3. Unknown Space after snapshot
  const h3 = createAppTestHarness({ fullShell: true });
  h3.app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { spaces: [{ slug: "alpha", label: "Alpha" }], jobs: [] },
  });
  h3.app.router.navigate("/spaces/ghost-space");
  assert.ok(
    h3.doc.getElementById("streamInner").querySelector('[data-route-recovery="unknown_space"]'),
    "unknown space must render Space not found recovery card"
  );
  h3.history.back();
  assert.equal(h3.app.getCurrentUrl(), "/");

  // 4. Missing review tab falls back cleanly via replaceState without trapping Back
  const h4 = createAppTestHarness({
    fullShell: true,
    fetch: async () => ({
      ok: true,
      status: 200,
      async json() {
        return {
          delegation: {
            id: "dlg_5",
            title: "Ship it",
            state: "ready",
            outcome: "All good",
            diff: "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-1\n+2",
          },
        };
      },
    }),
  });
  h4.app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_5", title: "Ship it", state: "ready" }] },
  });
  h4.app.router.navigate("/work/ship-it--dlg_5/review/nonexistent-tab");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(h4.app.getCurrentUrl(), "/work/ship-it--dlg_5/review/code-diff");
  assert.equal(h4.history.pushCount, 1, "missing review tab fallback must use replaceState");
  h4.history.back();
  assert.equal(h4.app.getCurrentUrl(), "/");
});

test("Rapid back-forward-back mid-load discards stale async responses and preserves nested review route on late resolution", async () => {
  const resolvers = new Map();
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      const id = url.split("/").pop();
      return await new Promise((resolve) => {
        resolvers.set(id, resolve);
      });
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [
        { id: "dlg_a", title: "Alpha Task", state: "running", rev: 1 },
        { id: "dlg_b", title: "Beta Task", state: "running", rev: 1 },
      ],
    },
  });

  // Mash navigation: / -> dlg_a -> dlg_b -> Back(dlg_a) -> Back(/) -> Forward(dlg_a) -> open Review(transcript)
  app.openDelegationThread("dlg_a");
  app.openDelegationThread("dlg_b");
  history.back();
  history.back();
  assert.equal(app.getCurrentUrl(), "/");
  history.forward();
  assert.equal(app.getCurrentUrl(), "/work/alpha-task--dlg_a");
  app.openReviewSheet("transcript");
  assert.equal(app.getCurrentUrl(), "/work/alpha-task--dlg_a/review/transcript");

  // Stale fetch for dlg_b now fails with 404 LATE while user is viewing dlg_a/review/transcript!
  resolvers.get("dlg_b")({
    ok: false,
    status: 404,
    async json() {
      return { error: "not_found" };
    },
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    app.getCurrentUrl(),
    "/work/alpha-task--dlg_a/review/transcript",
    "late dlg_b 404 must NOT overwrite active URL"
  );
  assert.equal(
    app.store.activeThread.id,
    "dlg_a",
    "late dlg_b 404 must NOT flash Not Found over dlg_a"
  );
  assert.equal(app._getReviewStateForTest().open, true);

  // Now dlg_a fetch resolves with a RENAMED title and transcript -> MUST preserve /review/transcript while canonicalizing slug!
  resolvers.get("dlg_a")({
    ok: true,
    status: 200,
    async json() {
      return {
        delegation: {
          id: "dlg_a",
          title: "Alpha Renamed",
          state: "ready",
          rev: 2,
          diff: "--- a/a\n+++ b/a\n@@ -1 +1 @@\n-1\n+2",
          events: [{ event_index: 0, kind: "progress", text: "Transcript line from dlg_a" }],
        },
      };
    },
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    app.getCurrentUrl(),
    "/work/alpha-renamed--dlg_a/review/transcript",
    "canonicalizing renamed title must preserve nested /review/transcript"
  );
  assert.equal(app._getReviewStateForTest().activeTabId, "tab_transcript");
  assert.ok(doc.getElementById("reviewStage").textContent.includes("Transcript line from dlg_a"));
});

test("Cold-boot bare unique slug + /review does not freeze on Summary before detail arrives with Code Diff", async () => {
  let resolveDetail = null;
  const { app, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/cold-review/review",
    fetch: async () =>
      await new Promise((resolve) => {
        resolveDetail = () =>
          resolve({
            ok: true,
            status: 200,
            async json() {
              return {
                delegation: {
                  id: "dlg_cold",
                  title: "Cold review",
                  state: "ready",
                  diff: "--- a/x.js\n+++ b/x.js\n@@ -1 +1 @@\n-old\n+new",
                  outcome: "Summary text",
                },
              };
            },
          });
      }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [{ id: "dlg_cold", title: "Cold review", state: "ready", outcome: "Summary text" }],
    },
  });
  // Before detail resolves: canonicalized delegation slug, kept /review (NOT locked to /review/outcome!)
  assert.equal(app.getCurrentUrl(), "/work/cold-review--dlg_cold/review");
  assert.equal(history.pushCount, 0);

  resolveDetail();
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(app._getReviewStateForTest().activeTabId, "tab_diff");
  assert.equal(app.getCurrentUrl(), "/work/cold-review--dlg_cold/review/code-diff");
  assert.equal(history.pushCount, 0);
});

test("loadEarlierDelegationEvents refreshes open Review Sheet via canonical router without ReferenceError", async () => {
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (url.includes("before=10")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_hist",
                title: "Paged job",
                state: "ready",
                has_more: false,
                oldest_cursor: 0,
                events: [{ event_index: 5, kind: "progress", text: "Earlier event 5" }],
              },
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            delegation: {
              id: "dlg_hist",
              title: "Paged job",
              state: "ready",
              has_more: true,
              oldest_cursor: 10,
              events: [{ event_index: 10, kind: "progress", text: "Latest event 10" }],
            },
          };
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_hist", title: "Paged job", state: "ready" }] },
  });
  app.openDelegationThread("dlg_hist");
  await new Promise((r) => setTimeout(r, 10));
  app.openReviewSheet("transcript");
  await app.loadEarlierDelegationEvents("dlg_hist");
  assert.ok(doc.getElementById("reviewStage").textContent.includes("Earlier event 5"));
  assert.ok(doc.getElementById("reviewStage").textContent.includes("Latest event 10"));
});

test("Mobile Work Dashboard selection and search filter sync cleanly with URL history without keystroke spam", async () => {
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    innerWidth: 390,
    innerHeight: 844,
    fetch: async (url) => ({
      ok: true,
      status: 200,
      async json() {
        const id = url.split("/").pop();
        return { delegation: { id, title: "Mobile job", state: "running", rev: 1, events: [] } };
      },
    }),
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_m1", title: "Mobile job", state: "running", rev: 1 }] },
  });

  app.openWorkDashboard();
  assert.equal(app.getCurrentUrl(), "/work");
  assert.equal(doc.getElementById("wdSplit").classList.contains("mobile-detail-open"), false);

  // Typing search query uses replaceState only (zero extra history entries!)
  const pushBeforeSearch = history.pushCount;
  const searchInput = doc.getElementById("wdSearchInput");
  searchInput.value = "mob";
  searchInput.dispatchEvent({ type: "input" });
  searchInput.value = "mobile";
  searchInput.dispatchEvent({ type: "input" });
  assert.equal(app.getCurrentUrl(), "/work?q=mobile");
  assert.equal(
    history.pushCount,
    pushBeforeSearch,
    "typing search filter must use replaceState, never pushState"
  );

  // Tap row -> pushes ?selected= and opens mobile detail pane
  const row = doc.getElementById("wdListPane").querySelector('[data-action="wd-select"]');
  row.dispatchEvent({ type: "click" });
  assert.equal(app.getCurrentUrl(), "/work?q=mobile&selected=mobile-job--dlg_m1");
  assert.equal(doc.getElementById("wdSplit").classList.contains("mobile-detail-open"), true);

  // Browser Back -> closes mobile detail pane cleanly back to /work?q=mobile
  history.back();
  assert.equal(app.getCurrentUrl(), "/work?q=mobile");
  assert.equal(doc.getElementById("wdSplit").classList.contains("mobile-detail-open"), false);

  // Browser Back again -> returns straight to "/" Assistant (skipping intermediate search keystrokes!)
  history.back();
  assert.equal(app.getCurrentUrl(), "/");
  assert.equal(app.store.activeThread.type, "assistant");
});

test("Skeptic: clicking alias links or re-opening current review tab never pushes duplicate history entries", async () => {
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (url.includes("/api/delegations/dlg_42")) {
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_42",
                title: "Ship Router",
                state: "ready",
                diff: "diff --git a/r.js b/r.js\n+ok\n",
                outcome: "Done",
                events: [
                  { event_index: 0, kind: "progress", text: "Finished", timestamp_ms: 1000 },
                ],
              },
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: {
      jobs: [{ id: "dlg_42", handle: "#42", numeric_id: 42, title: "Ship Router", state: "ready" }],
    },
  });

  app.openDelegationThread("dlg_42");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(app.getCurrentUrl(), "/work/ship-router--dlg_42");
  const pushesAfterOpen = history.pushCount;

  // Navigating to stale/alias URLs for the same delegation must NOT push duplicate history entries
  app.router.navigate("/work/old-title--dlg_42");
  app.router.navigate("/work/dlg_42");
  app.router.navigate("/delegations/42");
  assert.equal(
    history.pushCount,
    pushesAfterOpen,
    "alias links to current route must not push duplicates"
  );

  // Open review (resolves to code-diff), then re-calling openDelegationReview without tab must NOT push duplicate
  app.openDelegationReview("dlg_42");
  assert.equal(app.getCurrentUrl(), "/work/ship-router--dlg_42/review/code-diff");
  const pushesAfterReview = history.pushCount;
  app.openDelegationReview("dlg_42");
  app.openReviewSheet();
  assert.equal(
    history.pushCount,
    pushesAfterReview,
    "re-opening already-active review sheet must not duplicate history"
  );

  // Single Back closes review -> delegation; second Back -> Assistant "/"
  history.back();
  assert.equal(app.getCurrentUrl(), "/work/ship-router--dlg_42");
  assert.equal(doc.getElementById("reviewBackdrop").classList.contains("open"), false);
  history.back();
  assert.equal(app.getCurrentUrl(), "/");
  assert.equal(app.store.activeThread.type, "assistant");
});

test("Skeptic: Review Sheet closes cleanly on pending bare-slug boot and shows Retry on HTTP 500 instead of spinning forever", async () => {
  let failOnce = true;
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work/dlg_500/review/code-diff",
    fetch: async (url) => {
      if (url.includes("/api/delegations/dlg_500")) {
        if (failOnce) {
          failOnce = false;
          return {
            ok: false,
            status: 500,
            async json() {
              return { error: "internal_error" };
            },
          };
        }
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              delegation: {
                id: "dlg_500",
                title: "Recovered Task",
                state: "ready",
                diff: "diff --git a/x b/x\n+fixed\n",
                events: [],
              },
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  await app.loadDelegationDetail("dlg_500", false);
  assert.equal(
    app._getReviewStateForTest().loading,
    false,
    "HTTP 500 must stop Review Sheet spinner"
  );
  const retryBtn = doc
    .getElementById("reviewStage")
    .querySelector('[data-action="retry-delegation-detail"]');
  assert.ok(retryBtn, "Review Sheet must render a Retry button on transient HTTP 500");

  // Clicking Retry inside reviewStage recovers cleanly and canonicalizes URL
  retryBtn.dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(app.getCurrentUrl(), "/work/recovered-task--dlg_500/review/code-diff");
  assert.equal(app._getReviewStateForTest().activeTabId, "tab_diff");

  // Also test closing review sheet on a pending bare-slug route before snapshot
  const h2 = createAppTestHarness({
    fullShell: true,
    boot: true,
    initialUrl: "/work/pending-bare-task/review",
    fetch: async () => ({
      ok: true,
      status: 200,
      async json() {
        return { authenticated: true, method: "cookie" };
      },
    }),
  });
  assert.equal(h2.doc.getElementById("reviewBackdrop").classList.contains("open"), true);
  h2.app.closeReviewSheet();
  assert.equal(h2.app.getCurrentUrl(), "/work/pending-bare-task");
  assert.equal(h2.doc.getElementById("reviewBackdrop").classList.contains("open"), false);
});

test("Skeptic: sign-out discards in-flight delegation fetches and dead ?selected= on /work strips via replaceState after snapshot", async () => {
  let resolveSlowFetch;
  const { app, doc, history } = createAppTestHarness({
    fullShell: true,
    initialUrl: "/work?selected=dead-job--dlg_999",
    fetch: (url) => {
      if (url.includes("/api/logout")) {
        return Promise.resolve({
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        });
      }
      if (url.includes("/api/delegations/dlg_slow")) {
        return new Promise((resolve) => {
          resolveSlowFetch = resolve;
        });
      }
      return Promise.resolve({
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      });
    },
  });

  // Dead ?selected=dlg_999 stays until snapshot, then strips via replaceState with zero pushes
  assert.equal(app.getCurrentUrl(), "/work?selected=dead-job--dlg_999");
  const pushesBeforeSnap = history.pushCount;
  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    work: { jobs: [{ id: "dlg_slow", title: "Slow job", state: "running" }] },
  });
  assert.equal(app.getCurrentUrl(), "/work");
  assert.equal(
    history.pushCount,
    pushesBeforeSnap,
    "stripping dead ?selected= must use replaceState only"
  );

  // Start slow delegation fetch, then sign out before it resolves
  app.openDelegationThread("dlg_slow");
  assert.equal(app.getCurrentUrl(), "/work/slow-job--dlg_slow");
  doc.getElementById("signOutItem").dispatchEvent({ type: "click" });
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(app.getCurrentUrl(), "/");

  // Late HTTP response arrives AFTER signOut -> must be discarded!
  resolveSlowFetch({
    ok: true,
    status: 200,
    async json() {
      return { delegation: { id: "dlg_slow", title: "Slow job", state: "running", events: [] } };
    },
  });
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(
    app.store.delegationDetails.has("dlg_slow"),
    false,
    "in-flight fetch must not repopulate store after signOut"
  );
  assert.equal(app.getCurrentUrl(), "/");
});

test("Skill autocomplete: /skill, /skill:, /skill mega, /megar fuzzy matching, and graceful empty/unavailable skills", () => {
  const skills = [
    {
      name: "megacook",
      description: "Rewrite a simple task as one outrageously ambitious, AI-pilled prompt",
      scope: "user",
    },
    {
      name: "megaroast",
      description: "Give a brutally funny, evidence-backed critique of code or plans",
      scope: "user",
    },
    {
      name: "audit-sec",
      description: "Run a security review checklist",
      scope: "workspace",
    },
  ];

  // 1. "/skill" includes built-in /skill command AND matching /skill:* entries
  const mSkill = pwa.matchSlashCommands("/skill", 6, skills);
  assert.ok(mSkill, "expected match for '/skill'");
  assert.ok(mSkill.items.some((c) => c.name === "/skill"));
  assert.ok(mSkill.items.some((c) => c.name === "/skill:megacook"));
  assert.ok(mSkill.items.some((c) => c.name === "/skill:megaroast"));

  // 2. "/skill:" lists all installed skills alphabetically
  const mColonEmpty = pwa.matchSlashCommands("/skill:", 7, skills);
  assert.ok(mColonEmpty, "expected match for '/skill:'");
  assert.equal(mColonEmpty.start, 0);
  assert.equal(mColonEmpty.end, 7);
  assert.deepEqual(
    mColonEmpty.items.map((c) => c.name),
    ["/skill:audit-sec", "/skill:megacook", "/skill:megaroast"]
  );

  // 3. "/skill " (trailing space) lists all installed skills
  const mSpaceEmpty = pwa.matchSlashCommands("/skill ", 7, skills);
  assert.ok(mSpaceEmpty, "expected match for '/skill '");
  assert.equal(mSpaceEmpty.items.length, 3);

  // 4. "/skill mega" filters to megacook and megaroast only
  const mSpaceMega = pwa.matchSlashCommands("/skill mega", 11, skills);
  assert.ok(mSpaceMega, "expected match for '/skill mega'");
  assert.equal(mSpaceMega.start, 0);
  assert.equal(mSpaceMega.end, 11);
  assert.deepEqual(
    mSpaceMega.items.map((c) => c.name),
    ["/skill:megacook", "/skill:megaroast"]
  );

  // 5. "/skill:me" filters via colon prefix
  const mColonMe = pwa.matchSlashCommands("/skill:me", 9, skills);
  assert.ok(mColonMe, "expected match for '/skill:me'");
  assert.equal(mColonMe.items[0].name, "/skill:megacook");
  assert.equal(mColonMe.items[1].name, "/skill:megaroast");

  // 6. "/megar" matches /skill:megaroast in Mode B alongside built-in slash commands
  const mFuzzy = pwa.matchSlashCommands("/megar", 6, skills);
  assert.ok(mFuzzy, "expected match for '/megar'");
  assert.equal(mFuzzy.items[0].name, "/skill:megaroast");
  assert.equal(mFuzzy.items[0].isSkill, true);
  assert.equal(mFuzzy.items[0].skillName, "megaroast");
  assert.ok(mFuzzy.items[0].description.includes("evidence-backed"));

  // 7. Substring & description matching ranks properly
  const mSub = pwa.matchSlashCommands("/roast", 6, skills);
  assert.ok(mSub);
  assert.equal(mSub.items[0].name, "/skill:megaroast");
  const mDesc = pwa.matchSlashCommands("/checklist", 10, skills);
  assert.ok(mDesc);
  assert.equal(mDesc.items[0].name, "/skill:audit-sec");

  // 8. Graceful handling of empty, null, or undefined installedSkills
  for (const empty of [[], null, undefined]) {
    const mEmptyColon = pwa.matchSlashCommands("/skill:", 7, empty);
    assert.ok(mEmptyColon);
    assert.deepEqual(mEmptyColon.items, []);

    const mEmptySlash = pwa.matchSlashCommands("/mod", 4, empty);
    assert.ok(mEmptySlash);
    assert.ok(mEmptySlash.items.some((c) => c.name === "/model"));
  }
});

test("Skill autocomplete DOM integration: /api/skills loads, refreshes open menu, inserts trailing space, and handles unavailable endpoint gracefully", async () => {
  let skillsAvailable = true;
  let skillsFetchCount = 0;
  const { app, doc } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (url === "/api/skills") {
        skillsFetchCount += 1;
        if (!skillsAvailable) {
          return {
            ok: false,
            status: 503,
            async json() {
              return { error: "unavailable" };
            },
          };
        }
        return {
          ok: true,
          status: 200,
          async json() {
            return {
              skills: [
                { name: "megacook", description: "Make a prompt cracked" },
                { name: "megaroast", description: "Roast a diff ruthlessly" },
              ],
            };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  const input = doc.getElementById("composerInput");
  input.setSelectionRange = (start, end) => {
    input.selectionStart = start;
    input.selectionEnd = end;
  };
  const slashMenu = doc.getElementById("slashMenu");

  // Open menu for "/skill" before skills finish loading -> built-in /skill shows, no skills yet
  input.value = "/skill";
  input.selectionStart = input.value.length;
  input.dispatchEvent({ type: "input" });
  assert.ok(!slashMenu.classList.contains("hidden"));
  assert.ok(!slashMenu.innerHTML.includes("/skill:megacook"));

  // Load skills via /api/skills -> store updates and already-open slash menu re-renders with skills
  await app.loadInstalledSkills();
  assert.equal(skillsFetchCount, 1);
  assert.equal(app.store.installedSkills.length, 2);
  assert.match(slashMenu.innerHTML, /\/skill:megacook/);
  assert.match(slashMenu.innerHTML, /\/skill:megaroast/);

  input.value = "/megar";
  input.selectionStart = input.value.length;
  input.dispatchEvent({ type: "input" });
  assert.ok(!slashMenu.classList.contains("hidden"), "slash menu should open for /megar");
  assert.match(slashMenu.innerHTML, /\/skill:megaroast/);

  // Selecting /skill:megaroast inserts trailing space and positions caret after it
  const itemBtn = slashMenu.querySelector('[data-slash-cmd="/skill:megaroast"]');
  assert.ok(itemBtn, "expected /skill:megaroast button in slash menu");
  itemBtn.dispatchEvent({ type: "click" });
  assert.equal(input.value, "/skill:megaroast ");
  assert.equal(input.selectionStart, "/skill:megaroast ".length);
  assert.ok(slashMenu.classList.contains("hidden"), "slash menu hides after selection");

  // Unavailable /api/skills endpoint does not throw or wipe previously loaded skills
  skillsAvailable = false;
  await app.loadInstalledSkills();
  assert.equal(skillsFetchCount, 2);
  assert.equal(app.store.installedSkills.length, 2);
});

/* =========================================================================
 * TRACK 3 REGRESSION TESTS: ISM-17, ISM-18, ISM-21, ISM-23, ISM-48, ISM-51
 * ========================================================================= */
test("ISM-17: DraftSync FSM restores 500ms debounce, prefix-echo guard, blocks conflict/inflight sends, cancels on UseRemote, and clears conflict_info", () => {
  assert.equal(pwa.DRAFT_DEBOUNCE_MS, 500);

  // 1. Prefix-echo self-origin conflict guard + own-echo dirty tail + conflict_info clearing
  const store = pwa.createStore("web_client_1");
  pwa.applyServerEvent(store, {
    type: "snapshot",
    draft: { text: "", cursor: 0, rev: 1, origin_client_id: "" },
  });
  pwa.setLocalDraft(store, "hello world", 11);
  pwa.markDraftSent(store, "hello", 5);
  assert.equal(store.draft.syncState, "inflight");

  // Origin-less prefix echo of currently inflight text must NOT trigger a conflict
  const prefixRes = pwa.applyServerEvent(store, {
    type: "draft_update",
    text: "hello",
    cursor: 5,
    rev: 2,
    origin_client_id: "",
  });
  assert.equal(store.draft.conflict, false);
  assert.equal(store.draft.conflict_info, null);
  assert.equal(store.draft.rev, 2);
  assert.equal(store.draft.dirty, true);
  assert.equal(prefixRes.draftNeedsFlush, true);

  // Own-echo with dirty tail clears conflict_info and requests follow-up flush
  store.draft.conflict = true;
  store.draft.conflict_info = { server_text: "stale" };
  const ownEchoRes = pwa.applyServerEvent(store, {
    type: "draft_update",
    text: "hello wo",
    cursor: 8,
    rev: 3,
    origin_client_id: "web_client_1",
  });
  assert.equal(store.draft.conflict, false);
  assert.equal(store.draft.conflict_info, null);
  assert.equal(ownEchoRes.draftNeedsFlush, true);

  // 2. App-level scheduleDraftSync + inflight serialization + conflict gating + UseRemote cancellation
  const { app, doc, win, sentOps } = createAppTestHarness({ fullShell: true });
  const timers = new Map();
  let nextId = 1;
  win.setTimeout = (fn, ms) => {
    const id = nextId++;
    timers.set(id, { fn, ms });
    return id;
  };
  win.clearTimeout = (id) => {
    timers.delete(id);
  };
  const flushTimers = () => {
    const entries = Array.from(timers.entries());
    timers.clear();
    for (const [, t] of entries) t.fn();
  };

  const composer = doc.getElementById("composerInput");
  app.handleIncomingEvent({
    type: "snapshot",
    draft: { text: "base", cursor: 4, rev: 1, origin_client_id: "other" },
  });
  sentOps.length = 0;

  // First edit schedules 500ms debounce and sends once
  composer.value = "base one";
  composer.selectionStart = 8;
  composer.dispatchEvent({ type: "input" });
  assert.equal(app.store.draft.syncState, "debouncing");
  assert.equal(timers.size, 1);
  assert.equal(Array.from(timers.values())[0].ms, 500);
  flushTimers();
  assert.equal(sentOps.filter((o) => o.op === "draft_update").length, 1);
  assert.equal(app.store.draft.syncState, "inflight");

  // Second edit while inflight must NOT send a second overlapping draft_update
  composer.value = "base one two";
  composer.selectionStart = 12;
  composer.dispatchEvent({ type: "input" });
  flushTimers();
  assert.equal(
    sentOps.filter((o) => o.op === "draft_update").length,
    1,
    "must not clobber active inflight draft_update"
  );

  // When server acks first send, dirty tail flushes automatically
  app.handleIncomingEvent({
    op: "draft_update",
    accepted: true,
    rev: 2,
    text: "base one",
    cursor: 8,
    origin_client_id: app.store.clientId,
  });
  assert.equal(sentOps.filter((o) => o.op === "draft_update").length, 2);
  assert.equal(sentOps[sentOps.length - 1].text, "base one two");

  // Ack second send -> clean
  app.handleIncomingEvent({
    op: "draft_update",
    accepted: true,
    rev: 3,
    text: "base one two",
    cursor: 12,
    origin_client_id: app.store.clientId,
  });
  assert.equal(app.store.draft.syncState, "clean");

  // Trigger conflict: arm debounce timer, then remote edit arrives -> conflict blocks send
  sentOps.length = 0;
  composer.value = "local divergent";
  composer.selectionStart = 15;
  composer.dispatchEvent({ type: "input" });
  app.handleIncomingEvent({
    type: "draft_update",
    text: "remote winner",
    cursor: 13,
    rev: 4,
    origin_client_id: "tui_other",
    origin_label: "Mac TUI",
  });
  assert.equal(app.store.draft.conflict, true);
  assert.equal(app.store.draft.syncState, "conflict");
  assert.ok(app.store.draft.conflict_info);

  // Typing more during conflict must NOT arm or send draft_update
  composer.value = "local divergent 2";
  composer.dispatchEvent({ type: "input" });
  flushTimers();
  assert.equal(
    sentOps.filter((o) => o.op === "draft_update").length,
    0,
    "scheduleDraftSync must never send during conflict"
  );

  // Arm a stray timer before clicking Use Remote -> Use Remote cancels it and clears conflict_info
  timers.set(999, { fn: () => sentOps.push({ op: "draft_update", text: "STALE" }), ms: 500 });
  doc.getElementById("draftUseRemoteBtn").dispatchEvent({ type: "click" });
  assert.equal(composer.value, "remote winner");
  assert.equal(app.store.draft.conflict, false);
  assert.equal(app.store.draft.conflict_info, null);
  assert.equal(app.store.draft.syncState, "clean");
});

test("ISM-18: ConnectionFsm blocks sign-out resurrection mid-probe, enforces pong watchdog on visibilitychange, clears countdown in closeSocket, and tears down WS+overlays on signOut", async () => {
  let resolveAuthCheck = null;
  let authCheckCalls = 0;
  const sockets = [];
  class FakeSocket {
    constructor(url) {
      this.url = url;
      this.readyState = 0;
      this.sent = [];
      this.closed = false;
      sockets.push(this);
    }
    send(raw) {
      this.sent.push(JSON.parse(raw));
    }
    close() {
      this.closed = true;
      this.readyState = 3;
    }
  }

  let initialDone = false;
  const { app, doc, win } = createAppTestHarness({
    fullShell: true,
    WebSocket: FakeSocket,
    fetch: async (url) => {
      if (url === "/api/auth/check") {
        authCheckCalls += 1;
        if (!initialDone) {
          initialDone = true;
          return {
            ok: true,
            status: 200,
            async json() {
              return { method: "cookie", user: "dev" };
            },
          };
        }
        return await new Promise((resolve) => {
          resolveAuthCheck = () =>
            resolve({
              ok: true,
              status: 200,
              async json() {
                return { method: "cookie", user: "dev" };
              },
            });
        });
      }
      if (url === "/api/logout") {
        return {
          ok: true,
          status: 200,
          async json() {
            return { ok: true };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  await new Promise(setImmediate);
  assert.equal(sockets.length, 1);
  sockets[0].readyState = 1;
  sockets[0].onopen();
  assert.equal(app.getConnectionFsmState().tag, "connected");

  // 1. closeSocket(false) clears reconnect countdown timer
  app.scheduleReconnectForTest(false);
  assert.equal(app.getConnectionFsmState().hasReconnectCountdown, true);
  app.closeSocketForTest(false);
  assert.equal(app.getConnectionFsmState().hasReconnectCountdown, false);
  assert.equal(app.getConnectionFsmState().hasTimer, false);

  // 2. Pong deadline watchdog on visibilitychange triggers reconnect when pong is stale
  const wsLive = sockets[0];
  wsLive.readyState = 1;
  app._setSocketForTest(wsLive);
  app.store.connection = "connected";
  app.store.lastPongAt = Date.now() - pwa.PONG_TIMEOUT_MS - 10000;
  const authBeforeVis = authCheckCalls;
  doc.visibilityState = "visible";
  doc.body.dispatchEvent({ type: "visibilitychange" });
  await new Promise(setImmediate);
  assert.equal(
    authCheckCalls,
    authBeforeVis + 1,
    "stale lastPongAt on visibilitychange must trigger auth/reconnect probe"
  );
  assert.equal(wsLive.closed, true, "stale half-open socket must be closed");

  // 3. Sign out WHILE /api/auth/check is in-flight + verify Terminal/Browser/Overlays teardown
  let terminalDeactivated = 0;
  win.SimplexTerminal = {
    deactivate() {
      terminalDeactivated += 1;
    },
  };
  app.openRightDock("browser");
  app.setModelPickerOpenForTest(true);
  app.setBrowserOverlayFlagsForTest({ bookmarksOpen: true, picking: true });

  const socketsBeforeSignOut = sockets.length;
  doc.getElementById("signOutItem").dispatchEvent({ type: "click" });
  await new Promise(setImmediate);

  assert.equal(app.getConnectionFsmState().signedOut, true);
  assert.equal(app.getConnectionFsmState().tag, "signed_out");
  assert.ok(terminalDeactivated >= 1, "signOut must deactivate SimplexTerminal WS");
  assert.equal(app.getBrowserState().open, false, "signOut must close Live Browser lens");
  assert.equal(app.getRightDockState().open, false, "signOut must close right dock");
  assert.deepEqual(app.getOpenOverlays(), [], "signOut must close all overlays");

  // Now the in-flight /api/auth/check resolves 200 OK -> MUST NOT resurrect session!
  assert.ok(resolveAuthCheck, "expected pending auth check");
  resolveAuthCheck();
  await new Promise(setImmediate);
  assert.equal(
    app.getConnectionFsmState().signedOut,
    true,
    "late auth probe must not clear signedOut"
  );
  assert.equal(
    sockets.length,
    socketsBeforeSignOut,
    "late auth probe must not open a new WebSocket"
  );
  assert.ok(
    !doc.getElementById("authGate").classList.contains("hidden"),
    "auth gate must stay visible after late auth probe"
  );
});

test("ISM-23: OverlayStack routes Escape & outside-click for popovers/pickers/drawers without falling through to cancel_turn", () => {
  const { app, doc, sentOps } = createAppTestHarness({ fullShell: true });
  app.handleIncomingEvent({
    type: "snapshot",
    turn: { busy: true, phase: "thinking" },
  });
  assert.equal(app.store.turn.busy, true);

  const pressEsc = () =>
    doc.body.dispatchEvent({ type: "keydown", key: "Escape", preventDefault() {} });
  const cancelCount = () => sentOps.filter((o) => o.op === "cancel_turn").length;

  // Each of these overlays previously fell through to cancel_turn
  app.setModelPickerOpenForTest(true);
  pressEsc();
  assert.equal(cancelCount(), 0, "Escape with modelPickerOpen must not send cancel_turn");
  assert.ok(!app.getOpenOverlays().includes("modelPicker"));

  app.setBrowserOverlayFlagsForTest({ bookmarksOpen: true });
  pressEsc();
  assert.equal(
    cancelCount(),
    0,
    "Escape with browserState.bookmarksOpen must not send cancel_turn"
  );
  assert.equal(app.getBrowserState().bookmarksOpen, false);

  app.setBrowserOverlayFlagsForTest({ streamMenuOpen: true });
  pressEsc();
  assert.equal(
    cancelCount(),
    0,
    "Escape with browserState.streamMenuOpen must not send cancel_turn"
  );
  assert.equal(app.getBrowserState().streamMenuOpen, false);

  app.setBrowserOverlayFlagsForTest({ picking: true });
  pressEsc();
  assert.equal(cancelCount(), 0, "Escape with browserState.picking must not send cancel_turn");
  assert.equal(app.getBrowserState().picking, false);

  app.setSelectionSideQuoteForTest("selected snippet");
  pressEsc();
  assert.equal(cancelCount(), 0, "Escape with selectionSideAskBtn must not send cancel_turn");
  assert.ok(!app.getOpenOverlays().includes("selectionSideAskBtn"));

  // Outside-click closes browser popovers too
  app.setBrowserOverlayFlagsForTest({ bookmarksOpen: true, streamMenuOpen: true });
  doc.body.dispatchEvent({ type: "click", target: doc.body });
  assert.equal(app.getBrowserState().bookmarksOpen, false);
  assert.equal(app.getBrowserState().streamMenuOpen, false);

  // With ZERO overlays open, Escape now cancels the busy turn
  pressEsc();
  assert.equal(cancelCount(), 1, "Escape with no open overlays should send cancel_turn");
});

test("ISM-21: Live Browser FSM resets lastFrameSeq, guards createImageBitmap staleness & decode errors, arms reconnectTimer, clears picking/timers on unmount, and suppresses mouseReleased after pick", async () => {
  const browserSockets = [];
  class FakeBrowserSocket {
    constructor(url) {
      this.url = url;
      this.readyState = 0;
      this.sent = [];
      this.onopen = null;
      this.onmessage = null;
      this.onerror = null;
      this.onclose = null;
      browserSockets.push(this);
    }
    send(raw) {
      this.sent.push(JSON.parse(raw));
    }
    close() {
      this.readyState = 3;
    }
  }

  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  win.WebSocket = FakeBrowserSocket;
  win.atob = (s) => Buffer.from(s, "base64").toString("binary");

  const timers = new Map();
  let nextTimerId = 1;
  win.setTimeout = (fn, ms) => {
    const id = nextTimerId++;
    timers.set(id, { fn, ms });
    return id;
  };
  win.clearTimeout = (id) => {
    timers.delete(id);
  };

  // Mock canvas 2d context
  let drawCount = 0;
  const canvas = doc.getElementById("browserViewportCanvas");
  canvas.getContext = () => ({
    drawImage() {
      drawCount += 1;
    },
  });

  // 1. Stale createImageBitmap().then() guard across session switch + lastFrameSeq reset
  let resolveSlowBitmap = null;
  let slowBitmapClosed = false;
  win.createImageBitmap = () =>
    new Promise((resolve) => {
      resolveSlowBitmap = () =>
        resolve({
          width: 320,
          height: 200,
          close() {
            slowBitmapClosed = true;
          },
        });
    });

  app.openRightDock("browser", { session: "sess_a" });
  app.connectBrowserStream("sess_a");
  const sockA = browserSockets[browserSockets.length - 1];
  sockA.readyState = 1;
  sockA.onopen();
  app.paintBrowserFrameToCanvas(Buffer.from("jpeg1").toString("base64"), 50);
  assert.equal(app.getBrowserState().lastFrameSeq, 50);

  // Switch to sess_b BEFORE sockA's bitmap finishes decoding -> lastFrameSeq resets to 0
  app.connectBrowserStream("sess_b");
  const sockB = browserSockets[browserSockets.length - 1];
  sockB.readyState = 1;
  sockB.onopen();
  assert.equal(app.getBrowserState().lastFrameSeq, 0, "lastFrameSeq must reset on session switch");

  // Resolve stale bitmap from sockA -> must close bitmap without drawing or acking on sockB
  resolveSlowBitmap();
  await new Promise(setImmediate);
  assert.equal(slowBitmapClosed, true, "stale bitmap must be closed");
  assert.equal(drawCount, 0, "stale bitmap must not paint over new session");
  assert.equal(sockB.sent.filter((m) => m.type === "frame_ack").length, 0);

  // 2. createImageBitmap().catch() still sends frame_ack so pacing never stalls
  win.createImageBitmap = () => Promise.reject(new Error("corrupt jpeg"));
  app.paintBrowserFrameToCanvas(Buffer.from("bad").toString("base64"), 1);
  await new Promise(setImmediate);
  assert.equal(app.getBrowserState().lastFrameSeq, 1, "lower seq=1 accepted after reset");
  assert.deepEqual(
    sockB.sent.filter((m) => m.type === "frame_ack"),
    [{ type: "frame_ack", seq: 1 }],
    "decode error must recover and ack frame"
  );

  // 3. Picking mousedown followed by mouseup suppresses mouseReleased leak
  const stage = doc.getElementById("browserViewportStage");
  stage.getBoundingClientRect = () => ({ left: 0, top: 0, width: 640, height: 400 });
  app.setBrowserOverlayFlagsForTest({ picking: true });
  sockB.sent.length = 0;
  stage.dispatchEvent({ type: "mousedown", clientX: 100, clientY: 100, preventDefault() {} });
  stage.dispatchEvent({ type: "mouseup", clientX: 100, clientY: 100 });
  assert.equal(app.getBrowserState().picking, false);
  assert.equal(
    sockB.sent.filter((m) => m.type === "mouse" && m.event === "mouseReleased").length,
    0,
    "mouseup immediately following pick must not leak mouseReleased"
  );

  // 4. Unexpected ws.onclose arms reconnectTimer
  sockB.onclose({ code: 1006 });
  assert.equal(app.getBrowserState().wsStatus, "reconnecting");
  assert.equal(app.getBrowserState().hasReconnectTimer, true);

  // 5. unmountBrowserLens clears picking and timers
  app.setBrowserOverlayFlagsForTest({ picking: true });
  app.unmountBrowserLens();
  assert.equal(app.getBrowserState().picking, false);
  assert.equal(app.getBrowserState().hasReconnectTimer, false);
  assert.equal(app.getBrowserState().hasViewportSyncTimer, false);
});

test("ISM-48: Right-Dock restores pre-theater width on close, cleans up split drag listeners, preserves split terminal on openUrlInBrowser, and renders empty prototypes cleanly", async () => {
  const { app, doc, win } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (url === "/api/prototypes") {
        return {
          ok: true,
          status: 200,
          async json() {
            return { prototypes: [] };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return {};
        },
      };
    },
  });

  // 1. closeRightDock restores dockPreTheaterWidth
  app.openRightDock("files");
  const normalWidth = app.getDockWidthForTest().dockWidth;
  app.toggleDockTheater(true);
  assert.equal(app.getDockWidthForTest().dockTheater, true);
  assert.ok(app.getDockWidthForTest().dockWidth > normalWidth);
  app.closeRightDock();
  assert.equal(app.getDockWidthForTest().dockTheater, false);
  assert.equal(
    app.getDockWidthForTest().dockWidth,
    normalWidth,
    "closeRightDock must restore dockPreTheaterWidth"
  );

  // 2. mountSplitLens cleans up window pointer listeners when unmounted mid-drag
  const addedWinEvents = new Map();
  const origAdd = win.addEventListener.bind(win);
  const origRemove = win.removeEventListener.bind(win);
  win.addEventListener = (type, fn) => {
    addedWinEvents.set(type, (addedWinEvents.get(type) || 0) + 1);
    origAdd(type, fn);
  };
  win.removeEventListener = (type, fn) => {
    addedWinEvents.set(type, (addedWinEvents.get(type) || 0) - 1);
    origRemove(type, fn);
  };

  let terminalDeactivates = 0;
  win.SimplexTerminal = {
    activate() {},
    deactivate() {
      terminalDeactivates += 1;
    },
    fit() {},
  };
  app.openRightDock("split");
  const resizer = doc.getElementById("dockBody").querySelector(".dock-split-resizer");
  assert.ok(resizer, "split lens must render resizer");
  const wrap = doc.getElementById("dockBody").querySelector(".dock-split-wrap");
  wrap.getBoundingClientRect = () => ({ left: 0, top: 0, width: 600, height: 600 });
  resizer.dispatchEvent({ type: "pointerdown", preventDefault() {} });
  assert.equal(addedWinEvents.get("pointermove"), 1);

  // openUrlInBrowser in split mode must NOT destroy/deactivate terminal WS
  const deactivatesBeforeUrl = terminalDeactivates;
  win.SimplexDockBridge.openUrlInBrowser("http://127.0.0.1:5173");
  assert.equal(
    terminalDeactivates,
    deactivatesBeforeUrl,
    "openUrlInBrowser in split mode must not tear down terminal WS"
  );
  assert.equal(app.getBrowserState().activeUrl, "http://127.0.0.1:5173");

  // Unmounting split lens mid-drag removes all 3 window pointer listeners
  app.closeRightDock();
  assert.equal(addedWinEvents.get("pointermove"), 0);
  assert.equal(addedWinEvents.get("pointerup"), 0);
  assert.equal(addedWinEvents.get("pointercancel"), 0);

  // 3. fetchPrototypes clears loading BEFORE rendering empty state
  app.openRightDock("prototypes");
  await app.fetchPrototypes(true);
  const bodyHtml = doc.getElementById("dockBody").innerHTML;
  assert.ok(
    bodyHtml.includes("No prototypes found in workspace."),
    "empty prototypes lens must not freeze on Loading prototypes…"
  );
  assert.ok(!bodyHtml.includes("Loading prototypes…"));
});

test("ISM-51: Artifact drawer never caches error responses, bumps fetchGen on close, and dock files clears currentFile on error", async () => {
  let artifactOk = false;
  let resolveSlowArtifact = null;
  let useSlowArtifact = false;
  let fileOk = true;

  const { app, doc } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (url.startsWith("/api/artifacts")) {
        if (useSlowArtifact) {
          return await new Promise((resolve) => {
            resolveSlowArtifact = () =>
              resolve({
                ok: true,
                status: 200,
                headers: { get: () => "text/plain" },
                async text() {
                  return "late content";
                },
              });
          });
        }
        if (!artifactOk) {
          return {
            ok: false,
            status: 500,
            headers: { get: () => "text/plain" },
            async text() {
              return "err";
            },
          };
        }
        return {
          ok: true,
          status: 200,
          headers: { get: () => "text/markdown" },
          async text() {
            return "# Recovered Artifact";
          },
        };
      }
      if (url.startsWith("/api/dock/file")) {
        if (fileOk) {
          return {
            ok: true,
            status: 200,
            async json() {
              return { ok: true, path: "a.js", content: "const a = 1;", binary: false };
            },
          };
        }
        return {
          ok: false,
          status: 404,
          async json() {
            return { ok: false, message: "File not found" };
          },
        };
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return { files: [] };
        },
      };
    },
  });

  // 1. Failed artifact fetch must NOT cache { error } so retry succeeds
  await app.openArtifactDrawer({ path: "notes/plan.md", name: "plan.md", ext: "md" });
  assert.equal(
    app.getArtifactCacheForTest().has("notes/plan.md"),
    false,
    "artifactContentCache must never cache error entries"
  );
  assert.match(doc.getElementById("artifactDrawerBody").innerHTML, /Could not load plan.md/);

  app.closeArtifactDrawer();
  artifactOk = true;
  await app.openArtifactDrawer({ path: "notes/plan.md", name: "plan.md", ext: "md" });
  assert.equal(app.getArtifactCacheForTest().get("notes/plan.md"), "# Recovered Artifact");

  // 2. closeArtifactDrawer bumps artifactFetchGen so late response is discarded
  app.closeArtifactDrawer();
  useSlowArtifact = true;
  const openPromise = app.openArtifactDrawer({ path: "notes/slow.md", name: "slow.md", ext: "md" });
  await new Promise(setImmediate);
  app.closeArtifactDrawer();
  resolveSlowArtifact();
  await openPromise;
  assert.equal(
    app.getArtifactCacheForTest().has("notes/slow.md"),
    false,
    "late artifact response after close must be ignored"
  );

  // 3. Dock files clears currentFile on error
  app.openDockFile("a.js");
  await new Promise(setImmediate);
  assert.equal(app.getDockFilesStateForTest().currentFile.path, "a.js");
  assert.equal(app.getDockFilesStateForTest().error, null);

  fileOk = false;
  app.openDockFile("missing.js");
  await new Promise(setImmediate);
  assert.equal(
    app.getDockFilesStateForTest().currentFile,
    null,
    "fetchDockFileContent must clear currentFile on error"
  );
  assert.equal(app.getDockFilesStateForTest().error, "File not found");
});

/* =========================================================================
 * JUMP-TO-LATEST / SCROLL-TO-BOTTOM CONVERGENCE & USER INTERRUPTION TESTS
 * ========================================================================= */

function installDeterministicScrollEnv(win) {
  let nextRafId = 1;
  const rafQueue = new Map();
  let now = 1000;
  const resizeObservers = [];

  win.performance = {
    now() {
      return now;
    },
  };
  win.requestAnimationFrame = function (cb) {
    const id = nextRafId++;
    rafQueue.set(id, cb);
    return id;
  };
  win.cancelAnimationFrame = function (id) {
    rafQueue.delete(id);
  };
  win.ResizeObserver = class MockResizeObserver {
    constructor(cb) {
      this.cb = cb;
      this.observed = [];
      this.disconnected = false;
      resizeObservers.push(this);
    }
    observe(target) {
      this.observed.push(target);
    }
    disconnect() {
      this.disconnected = true;
    }
    trigger() {
      if (!this.disconnected) this.cb([]);
    }
  };

  function flushOneFrame(stepMs = 16) {
    now += stepMs;
    const entries = Array.from(rafQueue.entries());
    rafQueue.clear();
    for (const [, cb] of entries) {
      cb(now);
    }
    return entries.length;
  }

  function flushAllFrames(maxFrames = 40, stepMs = 16) {
    let ran = 0;
    while (rafQueue.size > 0 && ran < maxFrames) {
      flushOneFrame(stepMs);
      ran += 1;
    }
    return ran;
  }

  return {
    rafQueue,
    resizeObservers,
    flushOneFrame,
    flushAllFrames,
    advanceTime(ms) {
      now += ms;
    },
  };
}

test("Single click on #jumpLatestBtn converges across multi-wave content-visibility:auto scrollHeight growth", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: Array.from({ length: 120 }, (_, i) => ({
      id: i + 1,
      role: i % 2 === 0 ? "user" : "assistant",
      text: "Long message #" + (i + 1),
    })),
    work: { jobs: [] },
  });
  env.flushAllFrames();

  // Simulate user scrolled to the top where offscreen content-visibility:auto rows
  // are estimated at 72px each (total scrollHeight initially heavily underestimated).
  stream.clientHeight = 700;
  stream.scrollHeight = 4200;
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();

  assert.equal(
    jumpBtn.classList.contains("visible"),
    true,
    "jump pill must show when scrolled to top"
  );
  assert.equal(app.getScrollState().pinnedToBottom, false);

  const scrollCalls = [];
  let expansionWave = 0;
  stream.scrollTo = function (opts) {
    scrollCalls.push({ top: opts.top, behavior: opts.behavior });
    const maxTop = Math.max(0, stream.scrollHeight - stream.clientHeight);
    stream.scrollTop = Math.min(opts.top, maxTop);
    stream.dispatchEvent({ type: "scroll" });
  };

  // Single click on ↓ Latest
  jumpBtn.dispatchEvent({ type: "click" });

  assert.equal(scrollCalls.length, 1);
  assert.equal(
    scrollCalls[0].behavior,
    "auto",
    "far jump across unmeasured rows must jump directly instead of stalling in smooth scroll"
  );
  assert.equal(
    jumpBtn.classList.contains("visible"),
    false,
    "jump pill hides immediately on click"
  );
  assert.equal(app.getScrollState().pinnedToBottom, true);
  assert.equal(app.getScrollState().bottomScrollActive, true);
  const activeObserver = env.resizeObservers[env.resizeObservers.length - 1];
  assert.ok(
    activeObserver && !activeObserver.disconnected,
    "ResizeObserver attached during convergence"
  );

  // Wave 1: bottom rows lay out from 72px to true height -> scrollHeight grows by +5300px
  stream.scrollHeight = 9500;
  expansionWave += 1;
  env.flushOneFrame();
  assert.equal(stream.scrollTop, 9500 - 700, "wave 1 rAF snaps to new bottom");
  assert.equal(app.getScrollState().pinnedToBottom, true);

  // Wave 2: another set of bottom rows expands via ResizeObserver -> +4700px
  stream.scrollHeight = 14200;
  expansionWave += 1;
  activeObserver.trigger();
  assert.equal(
    stream.scrollTop,
    14200 - 700,
    "ResizeObserver immediately snaps to expanded bottom"
  );
  assert.equal(jumpBtn.classList.contains("visible"), false);

  // Wave 3: final async layout tweak -> +600px
  stream.scrollHeight = 14800;
  expansionWave += 1;
  env.flushOneFrame();
  assert.equal(stream.scrollTop, 14800 - 700, "wave 3 rAF snaps to final true bottom");

  // Drain quiet settle frames
  env.flushAllFrames();

  const finalDist = stream.scrollHeight - stream.scrollTop - stream.clientHeight;
  assert.equal(expansionWave, 3);
  assert.ok(finalDist <= 2, "must land at true bottom after single click, got dist=" + finalDist);
  assert.equal(jumpBtn.classList.contains("visible"), false, "jump pill remains hidden at bottom");
  assert.equal(app.getScrollState().pinnedToBottom, true);
  assert.equal(app.getScrollState().bottomScrollActive, false, "convergence cleanly finishes");
  assert.equal(activeObserver.disconnected, true, "ResizeObserver disconnected after settle");
});

test("Programmatic smooth scroll near bottom never unpins mid-flight and settles when height grows", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [{ id: 1, role: "assistant", text: "Hello" }],
    work: { jobs: [] },
  });
  env.flushAllFrames();

  stream.clientHeight = 700;
  stream.scrollHeight = 2000;
  stream.scrollTop = 900; // 400px from bottom -> within smooth threshold
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();

  assert.equal(jumpBtn.classList.contains("visible"), true);

  const behaviors = [];
  stream.scrollTo = function (opts) {
    behaviors.push(opts.behavior);
    if (opts.behavior === "auto") {
      stream.scrollTop = Math.min(opts.top, Math.max(0, stream.scrollHeight - stream.clientHeight));
      stream.dispatchEvent({ type: "scroll" });
    }
    // For smooth scroll, browser animates across frames (does not move scrollTop synchronously)
  };

  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(behaviors[0], "smooth", "near-bottom click uses smooth scroll");
  assert.equal(app.getScrollState().bottomScrollMode, "smooth");
  assert.equal(app.getScrollState().pinnedToBottom, true);
  assert.equal(jumpBtn.classList.contains("visible"), false);

  // Intermediate smooth-scroll frames (still > 96px away from bottom!) must NOT unpin or show pill
  stream.scrollTop = 1020;
  stream.dispatchEvent({ type: "scroll" });
  env.flushOneFrame();
  assert.equal(app.getScrollState().pinnedToBottom, true, "intermediate frame must not unpin");
  assert.equal(
    jumpBtn.classList.contains("visible"),
    false,
    "pill must not flash mid-smooth-scroll"
  );

  stream.scrollTop = 1140;
  stream.dispatchEvent({ type: "scroll" });
  env.flushOneFrame();
  assert.equal(app.getScrollState().pinnedToBottom, true);

  // Suppose scrollHeight grew by 80px during smooth scroll, so scrollend fires short of true bottom
  stream.scrollHeight = 2080;
  stream.scrollTop = 1300; // 80px short of 1380
  stream.dispatchEvent({ type: "scroll" });
  stream.dispatchEvent({ type: "scrollend" });
  env.flushAllFrames();

  assert.equal(
    stream.scrollHeight - stream.scrollTop - stream.clientHeight,
    0,
    "scrollend promotes to converge and closes remaining 80px gap"
  );
  assert.equal(app.getScrollState().pinnedToBottom, true);
  assert.equal(app.getScrollState().bottomScrollActive, false);
  assert.equal(jumpBtn.classList.contains("visible"), false);
});

test("Smooth scroll promotes immediately to instant convergence when offscreen rows expand mid-flight", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [{ id: 1, role: "assistant", text: "Hello" }],
    work: { jobs: [] },
  });
  env.flushAllFrames();

  stream.clientHeight = 700;
  stream.scrollHeight = 2000;
  stream.scrollTop = 900; // 400px estimated -> starts in smooth mode
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();

  stream.scrollTo = function (opts) {
    if (opts.behavior === "auto") {
      stream.scrollTop = Math.min(opts.top, Math.max(0, stream.scrollHeight - stream.clientHeight));
      stream.dispatchEvent({ type: "scroll" });
    }
  };

  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollMode, "smooth");

  // Unmeasured content-visibility:auto rows below suddenly expand by +3000px
  stream.scrollHeight = 5000;
  env.flushOneFrame();
  assert.equal(
    app.getScrollState().bottomScrollMode,
    "converge",
    "large mid-smooth height growth must immediately promote to instant convergence"
  );
  assert.equal(stream.scrollTop, 4300);

  env.flushAllFrames();
  assert.equal(stream.scrollHeight - stream.scrollTop - stream.clientHeight, 0);
  assert.equal(jumpBtn.classList.contains("visible"), false);
});

test("User upward scrolling (wheel, touch, pointerdown, keydown, upward scroll delta) immediately cancels bottom-scroll convergence", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [{ id: 1, role: "assistant", text: "Hello" }],
    work: { jobs: [] },
  });
  env.flushAllFrames();

  stream.clientHeight = 700;
  stream.scrollHeight = 6000;
  let scrollCalls = [];
  stream.scrollTo = function (opts) {
    scrollCalls.push(opts);
    if (opts.behavior === "auto") {
      stream.scrollTop = Math.min(opts.top, Math.max(0, stream.scrollHeight - stream.clientHeight));
    }
  };

  // 1. Upward wheel cancels active smooth scroll and halts compositor animation
  stream.scrollTop = 4900; // 400px from bottom -> smooth mode
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  scrollCalls = [];
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  assert.equal(app.getScrollState().bottomScrollMode, "smooth");

  stream.dispatchEvent({ type: "wheel", deltaY: -120 });
  assert.equal(app.getScrollState().bottomScrollActive, false, "wheel up cancels immediately");
  assert.equal(app.getScrollState().pinnedToBottom, false);
  assert.equal(
    jumpBtn.classList.contains("visible"),
    true,
    "jump pill returns after user wheel up"
  );
  assert.ok(
    scrollCalls.some((c) => c.behavior === "auto" && c.top === 4900),
    "cancelling smooth scroll must halt browser smooth animation at current scrollTop"
  );
  // Subsequent layout growth + rAF must NOT yank scrollTop back down
  stream.scrollHeight = 9000;
  env.flushAllFrames();
  assert.equal(stream.scrollTop, 4900, "cancelled convergence must never fight user scroll");

  // 2. touchstart cancels convergence immediately
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  stream.scrollTop = 1200;
  stream.dispatchEvent({ type: "touchstart" });
  assert.equal(app.getScrollState().bottomScrollActive, false);
  stream.scrollHeight = 11000;
  env.flushAllFrames();
  assert.equal(stream.scrollTop, 1200, "touchstart cancel prevents further snaps");

  // 3. pointerdown cancels convergence immediately
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  stream.scrollTop = 2000;
  stream.dispatchEvent({ type: "pointerdown" });
  assert.equal(app.getScrollState().bottomScrollActive, false);
  stream.scrollHeight = 13000;
  env.flushAllFrames();
  assert.equal(stream.scrollTop, 2000);

  // 4. PageUp keydown cancels convergence when focus is not in editable field
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  stream.scrollTop = 3000;
  doc.body.dispatchEvent({ type: "keydown", key: "PageUp", preventDefault() {} });
  assert.equal(app.getScrollState().bottomScrollActive, false);
  stream.scrollHeight = 15000;
  env.flushAllFrames();
  assert.equal(stream.scrollTop, 3000);

  // 5. Upward scroll delta (e.g. scrollbar drag) cancels convergence immediately
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  stream.scrollTop = 4000; // moved up dramatically from 14300 -> 4000 while distance increased
  stream.dispatchEvent({ type: "scroll" });
  assert.equal(
    app.getScrollState().bottomScrollActive,
    false,
    "upward scroll delta cancels immediately"
  );
  assert.equal(jumpBtn.classList.contains("visible"), true);
  stream.scrollHeight = 18000;
  env.flushAllFrames();
  assert.equal(stream.scrollTop, 4000);

  // 6. Offscreen row shrinkage above viewport (scrollTop and scrollHeight drop equally, dist stays 0)
  // must NOT falsely cancel convergence
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();
  jumpBtn.dispatchEvent({ type: "click" });
  assert.equal(app.getScrollState().bottomScrollActive, true);
  stream.scrollHeight = 17940; // shrank by 60px
  stream.scrollTop = 17940 - 700; // clamped down by 60px, dist still 0
  stream.dispatchEvent({ type: "scroll" });
  assert.equal(
    app.getScrollState().bottomScrollActive,
    true,
    "height shrinkage with dist=0 must not falsely cancel convergence"
  );
  env.flushAllFrames();
  assert.equal(app.getScrollState().pinnedToBottom, true);
});

test("Jump-to-bottom from scrollTop=0 does not accidentally trigger loadEarlierTranscript, and thread restore cancels active convergence", () => {
  let earlierFetches = 0;
  const { app, doc, win } = createAppTestHarness({
    fullShell: true,
    fetch: async (url) => {
      if (String(url).includes("/api/transcript?before=")) {
        earlierFetches += 1;
      }
      return {
        ok: true,
        status: 200,
        async json() {
          return { entries: [], has_more: false };
        },
      };
    },
  });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      { id: 10, role: "user", text: "Older" },
      { id: 11, role: "assistant", text: "Newer" },
    ],
    has_more: true,
    oldest_cursor: "10",
    work: { jobs: [{ id: "dlg_99", title: "Background work", state: "running" }] },
  });
  env.flushAllFrames();

  stream.clientHeight = 600;
  stream.scrollHeight = 1000;
  stream.scrollTop = 20; // near top, within smooth threshold (380px)
  stream.scrollTo = function (opts) {
    if (opts.behavior === "auto") {
      stream.scrollTop = Math.min(opts.top, Math.max(0, stream.scrollHeight - stream.clientHeight));
    }
  };

  // Click ↓ Latest while at scrollTop=20 -> intermediate scroll at scrollTop=30 must NOT loadEarlierTranscript
  jumpBtn.dispatchEvent({ type: "click" });
  stream.scrollTop = 30;
  stream.dispatchEvent({ type: "scroll" });
  env.flushOneFrame();
  assert.equal(
    earlierFetches,
    0,
    "active jump-to-bottom must not trigger loadEarlierTranscript on early frames"
  );

  // Switching thread to delegation must cancel active bottom-scroll convergence
  app.openDelegationThread("dlg_99");
  assert.equal(app.getScrollState().bottomScrollActive, false);
  assert.equal(stream.scrollTop, 0);
  env.flushAllFrames();
  assert.equal(
    stream.scrollTop,
    0,
    "cancelled convergence must not yank delegation thread to bottom"
  );
});

test("Command palette 'Jump to Live / Latest' converges to true bottom and editable ArrowUp does not cancel convergence", () => {
  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);
  const stream = doc.getElementById("stream");
  const jumpBtn = doc.getElementById("jumpLatestBtn");
  const composer = doc.getElementById("composerInput");

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [
      { id: 1, role: "user", text: "First" },
      { id: 2, role: "assistant", text: "Latest" },
    ],
    work: { jobs: [] },
  });
  env.flushAllFrames();

  stream.clientHeight = 600;
  stream.scrollHeight = 4000;
  stream.scrollTop = 0;
  stream.dispatchEvent({ type: "scroll" });
  env.flushAllFrames();

  stream.scrollTo = function (opts) {
    stream.scrollTop = Math.min(opts.top, Math.max(0, stream.scrollHeight - stream.clientHeight));
    stream.dispatchEvent({ type: "scroll" });
  };

  // Open Command Palette via Cmd+K, search "Jump to Live", press Enter
  doc.body.dispatchEvent({
    type: "keydown",
    key: "k",
    metaKey: true,
    ctrlKey: false,
    preventDefault() {},
  });
  const searchInput = doc.getElementById("workSearchInput");
  searchInput.value = "Jump to Live";
  searchInput.dispatchEvent({ type: "input" });
  searchInput.dispatchEvent({ type: "keydown", key: "Enter", preventDefault() {} });

  assert.equal(app.getScrollState().bottomScrollActive, true);
  assert.equal(stream.scrollTop, 3400);

  // Focusing composer and pressing ArrowUp must NOT cancel bottom-scroll convergence
  composer.focus();
  doc.body.dispatchEvent({ type: "keydown", key: "ArrowUp", preventDefault() {} });
  assert.equal(
    app.getScrollState().bottomScrollActive,
    true,
    "ArrowUp inside editable composer must not cancel bottom scroll"
  );

  // Offscreen rows expand while converging
  stream.scrollHeight = 7600;
  env.flushAllFrames();

  assert.equal(stream.scrollHeight - stream.scrollTop - stream.clientHeight, 0);
  assert.equal(jumpBtn.classList.contains("visible"), false);
  assert.equal(app.getScrollState().pinnedToBottom, true);
  assert.equal(app.getScrollState().bottomScrollActive, false);
});

test("turn_state busy/phase transitions trigger live stream indicator before first delta and preserve live tool updates", async () => {
  const store = pwa.createStore("web-stream-test");
  const r1 = pwa.applyServerEvent(store, { type: "turn_state", busy: true, phase: "thinking" });
  assert.ok(r1.changed.includes("turn"));
  assert.ok(r1.changed.includes("stream"), "busy=true transition must trigger live stream patch");

  const rSame = pwa.applyServerEvent(store, { type: "turn_state", busy: true, phase: "thinking" });
  assert.ok(rSame.changed.includes("turn"));
  assert.ok(!rSame.changed.includes("stream"));

  const rPhase = pwa.applyServerEvent(store, {
    type: "turn_state",
    busy: true,
    phase: "running_tools",
  });
  assert.ok(rPhase.changed.includes("stream"));

  const { app, doc, win } = createAppTestHarness({ fullShell: true });
  const env = installDeterministicScrollEnv(win);

  app.handleIncomingEvent({
    type: "snapshot",
    seq: 1,
    entries: [],
    turn: { busy: false, phase: "idle", streaming_text: "", streaming_reasoning: "" },
    work: { counts: {}, jobs: [] },
  });
  env.flushAllFrames();
  assert.equal(doc.getElementById("liveStreamHost"), null);

  app.handleIncomingEvent({ type: "turn_state", seq: 2, busy: true, phase: "thinking" });
  env.flushAllFrames();
  const liveHost = doc.getElementById("liveStreamHost");
  assert.ok(liveHost, "turn_state busy=true must render #liveStreamHost immediately");
  assert.match(liveHost.textContent, /Thinking/);

  app.handleIncomingEvent({
    type: "entry_append",
    seq: 3,
    entry: {
      id: 101,
      role: "tool",
      text: "git status",
      tool_card: { tool_name: "codemode", command: "git status", state: "running" },
    },
  });
  env.flushAllFrames();
  assert.ok(
    doc.getElementById("calmLiveToolStatus"),
    "running tool card must surface live status in calm mode"
  );

  app.handleIncomingEvent({
    type: "stream_delta",
    seq: 4,
    channel: "text",
    delta: "Streaming live now",
    reset: true,
  });
  env.flushAllFrames();
  assert.match(doc.getElementById("liveStreamHost").textContent, /Streaming live now/);
});
