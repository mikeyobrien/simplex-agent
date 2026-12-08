import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const pwa = require("./app.js");

const ASSETS_DIR = path.dirname(new URL(import.meta.url).pathname);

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
  assert.doesNotMatch(calmHtml, /cs-tok-(kw|neg|num)/, "calm mode must stay free of word-level semantic colors");
});

test("literal code span whitespace is preserved verbatim across all layout modes", () => {
  const input = "Use `a   b` exactly and ``c  `  d``.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(html.includes("<code>a   b</code>"), `mode=${mode} collapsed spaces in code span: ${html}`);
    assert.ok(html.includes("<code>c  `  d</code>"), `mode=${mode} broke double-backtick code span: ${html}`);
  }
});

test("fallback link labels do not double-escape ampersands and reject unsafe schemes", () => {
  const input = "Visit [Tom & Jo](relative) or [Bad](javascript:alert(1)).";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(html.includes("Tom &amp; Jo"), `mode=${mode} missing single-escaped ampersand: ${html}`);
    assert.ok(!html.includes("Tom &amp;amp; Jo"), `mode=${mode} double-escaped fallback link: ${html}`);
    assert.ok(!html.includes("<a "), `mode=${mode} must not render link for relative/javascript URL`);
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
  assert.ok(lines[0].includes("<strong>First.</strong>"), `line 0 missing balanced strong: ${lines[0]}`);
  assert.ok(lines[1].includes("<strong>Second.</strong>"), `line 1 missing balanced strong: ${lines[1]}`);

  const italicAndDel = "*Alpha sentence. Beta sentence.* ~~Old one. Old two.~~";
  const calmHtml = pwa.renderMarkdown(italicAndDel, { layoutMode: "calm" });
  assert.ok(calmHtml.includes("<em>Alpha sentence.</em>"));
  assert.ok(calmHtml.includes("<em>Beta sentence.</em>"));
  assert.ok(calmHtml.includes("<del>Old one.</del>"));
  assert.ok(calmHtml.includes("<del>Old two.</del>"));
});

test("bare dlg_N handles convert to pills only in ordinary text nodes, never in code spans or links", () => {
  const input = "Check `dlg_7` and [details](/jobs/dlg_7) and [dlg_7](/jobs/dlg_7) but open dlg_7 now.";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(input, { layoutMode: mode });
    assert.ok(html.includes("<code>dlg_7</code>"), `mode=${mode} touched dlg_7 inside code`);
    assert.ok(html.includes('href="/jobs/dlg_7"'), `mode=${mode} touched dlg_7 inside link href`);
    const pillMatches = html.match(/data-delegation-id="dlg_7"/g) || [];
    assert.equal(pillMatches.length, 1, `mode=${mode} should convert only bare ordinary-text dlg_7: ${html}`);
  }
});

test("escape and code-span-aware GFM table preserves pipes in code spans, escaped pipes, and extra cells", () => {
  const md = [
    "| A | B |",
    "| --- | --- |",
    "| `x|y` | gone |",
    "| left\\|right | ok |",
    "| c1 | c2 | extra |"
  ].join("\n");

  const html = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(html.includes("<td><code>x|y</code></td><td>gone</td>"), `pipe inside code broke table: ${html}`);
  assert.ok(html.includes("<td>left|right</td><td>ok</td>"), `escaped pipe broke table: ${html}`);
  assert.ok(html.includes("<td>extra</td>"), `malformed extra cell was silently discarded: ${html}`);
});

test("nested lists, <ol start='3'>, mixed child lists, continuations, and CodeShape inside <li>", () => {
  const md = [
    "3. First item sentence. Second item sentence.",
    "",
    "   Continuation paragraph inside item 3.",
    "   - Nested unordered bullet with 50% speed.",
    "4. Fourth item."
  ].join("\n");

  const csHtml = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(csHtml.includes('<ol start="3">'), `missing preserved start=3: ${csHtml}`);
  assert.ok(csHtml.includes("<ul>"), `missing nested mixed list: ${csHtml}`);
  assert.ok(csHtml.includes('<p class="cs-para cs-mode-codeshape"><span class="cs-line cs-d0 cs-sent-start">Continuation paragraph inside item <span class="cs-tok-num">3</span>.</span></p>'), `missing continuation paragraph: ${csHtml}`);
  const calmListHtml = pwa.renderMarkdown(md, { layoutMode: "calm" });
  assert.ok(calmListHtml.includes("Continuation paragraph inside item 3."));
  assert.ok(csHtml.includes('<span class="cs-line cs-d0 cs-sent-start">First item sentence.</span>'));
  assert.ok(csHtml.includes('<span class="cs-line cs-d0 cs-sent-start">Second item sentence.</span>'));
  assert.ok(csHtml.includes('<span class="cs-tok-num">50%</span>'));
});

test("multiline blockquotes preserve multiple paragraphs and H1-H6 render cleanly", () => {
  const quoteMd = "> First\n>\n> Second";
  for (const mode of ["plain", "calm", "codeshape"]) {
    const html = pwa.renderMarkdown(quoteMd, { layoutMode: mode });
    assert.match(html, /^<blockquote>.*<p[^>]*>.*First.*<\/p><p[^>]*>.*Second.*<\/p><\/blockquote>$/s);
  }

  const headingsMd = [
    "# H1",
    "## H2",
    "### H3",
    "#### H4",
    "##### H5",
    "###### H6 with `code`"
  ].join("\n");
  const hHtml = pwa.renderMarkdown(headingsMd, { layoutMode: "codeshape" });
  for (let level = 1; level <= 6; level++) {
    assert.ok(hHtml.includes(`<h${level}>H${level}`), `missing H${level}: ${hHtml}`);
  }
  assert.ok(hHtml.includes("<h6>H6 with <code>code</code></h6>"));
});

test("identifier-safe semantic tokens protect paths, versions, and hex IDs while matching numeric+unit whole", () => {
  const md = "Check src/if/42/file at v0.3.4 (commit 49a10ab) with 50%, 10MB, 100ms, and 3.5% gain.";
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
  const dashSent = "Small — and then we explain the full architecture carefully without leaving a dangling prefix.";
  const dashLines = pwa.shapeParagraphClauses(dashSent, "codeshape");
  assert.ok(!dashLines.some((l) => l.text.trim() === "Small —"), `dangling Small — orphan: ${JSON.stringify(dashLines.map(l => l.text))}`);

  const enDashSent = "This explains the first part clearly – and then describes the second part in plenty of detail.";
  const enDashLines = pwa.shapeParagraphClauses(enDashSent, "codeshape");
  assert.ok(enDashLines.some((l) => l.text.includes("–")), "en-dash glyph must be preserved");
  assert.ok(!enDashLines.some((l) => l.text.includes("—")), "en-dash must not be converted to em-dash");

  // No "OK." orphan after parenthetical chunk boundary
  const parenSent = "We updated the pipeline (with full typed inline AST support for every span) OK.";
  const parenLines = pwa.shapeParagraphClauses(parenSent, "codeshape");
  assert.ok(!parenLines.some((l) => l.text.trim() === "OK."), `dangling OK. orphan: ${JSON.stringify(parenLines.map(l => l.text))}`);
});

test("diff code blocks render single-spaced spans without newline gaps between lines", () => {
  const md = "```diff\n@@ -1,2 +1,2 @@\n-old\n+new\n```";
  const html = pwa.renderMarkdown(md, { layoutMode: "codeshape" });
  assert.ok(html.includes('</span><span class="code-diff-line diff-del">-old</span><span class="code-diff-line diff-add">+new</span>'));
  assert.ok(!html.includes('</span>\n<span class="code-diff-line'));
});

/* =========================================================================
 * 2. REDUCER & STATE FIXTURES
 * ========================================================================= */
test("two-client draft sync tracks acks separately, preserves offline deletion, and refuses silent rebase", () => {
  const store = pwa.createStore("client_a");

  // Initial snapshot sets acknowledged server draft at rev 5
  pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 1,
    entries: [],
    draft: { text: "Server draft", cursor: 12, rev: 5, origin_client_id: "client_b" }
  }, { isReconnect: false });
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
  const reconnectRes = pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 2,
    entries: [],
    draft: { text: "Server draft", cursor: 12, rev: 5, origin_client_id: "client_b" }
  }, { isReconnect: true });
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
    origin_client_id: "client_a"
  });
  assert.equal(store.draft.rev, 6);
  assert.equal(store.draft.dirty, false);

  // Now client A edits locally while offline, and client B advances server to rev 7
  pwa.setLocalDraft(store, "Local offline edit", 18);
  const conflictRes = pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 5,
    entries: [],
    draft: { text: "Client B newer draft", cursor: 20, rev: 7, origin_client_id: "client_b" }
  }, { isReconnect: true });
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
    entry_seen: false
  });
  store.pendingSubmissions.set("sub_lost", {
    submission_id: "sub_lost",
    text: "Unknown message",
    attachments: [],
    local_id: "local_sub_lost",
    ts_ms: 2000,
    acked: false,
    entry_seen: false
  });

  const res = pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 10,
    entries: [
      { id: 42, role: "user", text: "Delivered message", submission_id: "sub_ok", ts_ms: 1005 }
    ]
  }, { isReconnect: true });

  assert.equal(store.pendingSubmissions.size, 0, "both pending items resolved");
  assert.equal(store.failedSubmissions.length, 1);
  assert.equal(store.failedSubmissions[0].submission_id, "sub_lost", "same submission_id preserved for idempotent retry");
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
    { id: "dlg_beta", numeric_id: -1 }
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

  const sorted = jobs.slice().sort(pwa.compareJobsNewestFirst).map((j) => j.id);
  assert.deepEqual(sorted, ["dlg_4", "dlg_3", "dlg_1", "dlg_10", "dlg_2", "dlg_beta", "dlg_alpha"]);

  // Active state rank stays primary
  const active = [
    { id: "dlg_9", numeric_id: 9, state: "paused", updated_at_ms: 99999 },
    { id: "dlg_1", numeric_id: 1, state: "running", updated_at_ms: 1000 },
    { id: "dlg_2", numeric_id: 2, state: "queued", updated_at_ms: 5000 }
  ];
  assert.deepEqual(active.sort(pwa.compareActiveJobs).map((j) => j.id), ["dlg_1", "dlg_2", "dlg_9"]);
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
    entries: []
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
  pwa.applyServerEvent(store, {
    type: "snapshot",
    seq: 2,
    layout_mode: "plain",
    tool_reasoning_mode: "compact",
    entries: []
  }, { isReconnect: true });
  assert.equal(store.daemonLayoutMode, "plain");
  assert.equal(store.layoutMode, "calm");
  assert.equal(store.toolReasoningMode, "compact");

  pwa.applyServerEvent(store, {
    type: "turn_state",
    seq: 3,
    layout_mode: "codeshape",
    busy: false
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
  assert.equal(
    pwa.normalizeEntryRole("user", "Handoff sent · my note", [], {}),
    "user"
  );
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
    entry_seen: false
  });
  store.entries.push({
    id: "local_sub_wake",
    role: "user",
    text: "[SCHEDULED WAKE] user typed this",
    submission_id: "sub_wake",
    pending: true
  });
  const res = pwa.applyServerEvent(store, {
    type: "entry_append",
    entry: {
      id: 99,
      role: "user",
      text: "[SCHEDULED WAKE] user typed this",
      submission_id: "sub_wake"
    }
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
    storedRevKey: "2:1"
  });
  assert.deepEqual(pwa.getApprovalNoteDraft(store, "dlg_5", rev2), {
    text: "Please run lint first",
    revChanged: true,
    storedRevKey: "2:1"
  });

  // Typing more after revision change keeps revChanged warning until explicitly cleared or submitted
  pwa.setApprovalNoteDraft(store, "dlg_5", rev2, "Please run lint first and check diff");
  assert.deepEqual(pwa.getApprovalNoteDraft(store, "dlg_5", rev2), {
    text: "Please run lint first and check diff",
    revChanged: true,
    storedRevKey: "2:1"
  });

  pwa.clearApprovalNoteDraft(store, "dlg_5");
  assert.equal(pwa.getApprovalNoteDraft(store, "dlg_5", rev2).text, "");
});

/* =========================================================================
 * 3. STATIC ASSET & ACCESSIBILITY / SERVICE WORKER CONTRACTS
 * ========================================================================= */
test("HTML, CSS, and Service Worker enforce Option B layout menu, removed #phaseLabel, contrast, and scoped SW cache", () => {
  const html = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const sw = fs.readFileSync(path.join(ASSETS_DIR, "sw.js"), "utf8");

  assert.ok(!html.includes('id="phaseLabel"'), "redundant #phaseLabel must be removed from index.html");
  assert.ok(!css.includes(".phase-pill"), "unused .phase-pill rule must be removed from app.css");
  assert.ok(html.includes('id="layoutFollowItem"'));
  assert.ok(html.includes('id="layoutPlainItem"'));
  assert.ok(html.includes('id="layoutCalmItem"'));
  assert.ok(html.includes('id="layoutCodeshapeItem"'));
  assert.ok(html.includes('aria-controls="rail"'));

  assert.ok(css.includes("overscroll-behavior: contain;"));
  assert.ok(css.includes("width: min(86vw, 360px);"));

  // Service worker checks
  assert.ok(sw.includes('const CACHE_PREFIX = "simplex-shell-";'));
  assert.ok(sw.includes("key.startsWith(CACHE_PREFIX) && key !== CACHE_NAME"));
  assert.ok(!sw.includes(".catch(() => self.skipWaiting())"));
  assert.ok(sw.includes("event.waitUntil(cacheWrite)"));
});

test("cross-clause emphasis keeps balanced HTML tags on every split clause line", () => {
  const md = "**We refactored the inline parser because the old placeholder approach corrupted apostrophes and broke balanced links.**";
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
    const la = hexToLum(a), lb = hexToLum(b);
    return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
  };
  const bg = getVar("--bg");
  assert.ok(ratio(getVar("--cs-num"), bg) >= 4.5, "light --cs-num below 4.5:1");
  assert.ok(ratio(getVar("--text-muted"), bg) >= 4.5, "light --text-muted below 4.5:1");
  assert.ok(ratio(getVar("--text-secondary"), bg) >= 4.5, "light --text-secondary below 4.5:1");
});
