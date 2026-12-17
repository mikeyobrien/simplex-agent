import assert from "node:assert/strict";
import { createRequire } from "node:module";
import test from "node:test";

const require = createRequire(import.meta.url);
const Router = require("./router.js");

function createMockBrowser(initialUrl = "/") {
  const start = new URL(initialUrl, "https://simplex.test");
  const entries = [{ url: start.pathname + start.search, state: null }];
  let index = 0;
  let pushCount = 0;
  let replaceCount = 0;
  const listeners = new Map();

  function currentParts() {
    const u = new URL(entries[index].url, "https://simplex.test");
    return u;
  }

  const win = {
    location: {
      protocol: "https:",
      host: "simplex.test",
      get pathname() {
        return currentParts().pathname;
      },
      get search() {
        return currentParts().search;
      },
      hash: start.hash || "",
    },
    history: {
      get length() {
        return entries.length;
      },
      get state() {
        return entries[index].state;
      },
      pushState(state, _title, url) {
        pushCount += 1;
        const u = new URL(url, "https://simplex.test");
        entries.splice(index + 1);
        entries.push({ url: u.pathname + u.search, state: state ?? null });
        index = entries.length - 1;
      },
      replaceState(state, _title, url) {
        replaceCount += 1;
        const u = new URL(url, "https://simplex.test");
        entries[index] = { url: u.pathname + u.search, state: state ?? null };
      },
      back() {
        if (index <= 0) return false;
        index -= 1;
        dispatchPopState();
        return true;
      },
      forward() {
        if (index >= entries.length - 1) return false;
        index += 1;
        dispatchPopState();
        return true;
      },
    },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      if (listeners.has(type)) listeners.get(type).delete(fn);
    },
  };

  function dispatchPopState() {
    const set = listeners.get("popstate");
    if (!set) return;
    for (const fn of set) fn({ type: "popstate", state: entries[index].state });
  }

  return {
    win,
    get entries() {
      return entries.map((e) => e.url);
    },
    get index() {
      return index;
    },
    get pushCount() {
      return pushCount;
    },
    get replaceCount() {
      return replaceCount;
    },
  };
}

test("slugifyTitle normalizes Unicode, diacritics, punctuation, double-dashes, and truncates cleanly", () => {
  assert.equal(
    Router.slugifyTitle("Page history & idiomatic URL slugs"),
    "page-history-idiomatic-url-slugs"
  );
  assert.equal(Router.slugifyTitle("Café résumé naïve — Über"), "cafe-resume-naive-uber");
  assert.equal(Router.slugifyTitle("Fix foo -- bar --- baz!"), "fix-foo-bar-baz");
  assert.equal(
    Router.slugifyTitle("Release v0.17.1 (linux/x86_64)"),
    "release-v0-17-1-linux-x86-64"
  );
  assert.equal(Router.slugifyTitle("🚀🔥🎉"), "");
  assert.equal(Router.slugifyTitle("日本語タスク"), "");
  assert.equal(Router.slugifyTitle("   "), "");

  const longTitle =
    "Refactor the canonical history router boundary for deterministic cold reload hydration and back forward traversal";
  const slug = Router.slugifyTitle(longTitle);
  assert.ok(slug.length <= Router.MAX_TITLE_SLUG_LEN, "slug must respect max length");
  assert.ok(!slug.endsWith("-"), "slug must not end with dash");
  assert.ok(!slug.includes("--"), "slug must never contain double dash");
});

test("buildDelegationSlug prevents collisions for identical titles, reserved words, empty titles, and title==id", () => {
  const s1 = Router.buildDelegationSlug({ id: "dlg_10", title: "Deploy staging" });
  const s2 = Router.buildDelegationSlug({ id: "dlg_11", title: "Deploy staging" });
  assert.equal(s1, "deploy-staging--dlg_10");
  assert.equal(s2, "deploy-staging--dlg_11");
  assert.notEqual(s1, s2, "colliding titles must never share one canonical slug");

  assert.equal(Router.buildDelegationSlug({ id: "dlg_9", title: "Recent" }), "recent--dlg_9");
  assert.equal(Router.buildDelegationSlug({ id: "dlg_8", title: "Now" }), "now--dlg_8");
  assert.equal(Router.buildDelegationSlug({ id: "dlg_42", title: "" }), "dlg_42");
  assert.equal(Router.buildDelegationSlug({ id: "dlg_42", title: "🚀🔥" }), "dlg_42");
  assert.equal(Router.buildDelegationSlug({ id: "dlg_42", title: "dlg_42" }), "dlg_42");
  assert.equal(Router.buildDelegationSlug({ id: "recent", title: "" }), "item--recent");
});

test("parseUrl handles canonical routes, aliases, nested review links, malformed encoding, and traversal safely", () => {
  assert.deepEqual(Router.parseUrl("/"), { kind: "assistant", review: null });
  assert.deepEqual(Router.parseUrl("/index.html"), { kind: "assistant", review: null });
  assert.deepEqual(Router.parseUrl("/assistant/"), { kind: "assistant", review: null });

  const workNow = Router.parseUrl("/work/now");
  assert.equal(workNow.kind, "work");
  assert.equal(workNow.tab, "now");

  const workRecentAlias = Router.parseUrl("/work?tab=recent&space=alpha&q=auth");
  assert.equal(workRecentAlias.kind, "work");
  assert.equal(workRecentAlias.tab, "recent");
  assert.equal(workRecentAlias.spaceSlug, "alpha");
  assert.equal(workRecentAlias.query, "auth");

  const nested = Router.parseUrl("/work/fix-login--dlg_42/review/transcript");
  assert.equal(nested.kind, "delegation");
  assert.equal(nested.ref.id, "dlg_42");
  assert.equal(nested.ref.titleSlug, "fix-login");
  assert.equal(nested.review.rawTab, "transcript");

  const legacy = Router.parseUrl("/delegations/dlg_42/review/diff");
  assert.equal(legacy.kind, "delegation");
  assert.equal(legacy.ref.id, "dlg_42");
  assert.equal(legacy.review.rawTab, "diff");

  assert.equal(Router.parseUrl("/work/%E0%A4%A").kind, "not_found");
  assert.equal(Router.parseUrl("/work/../secret").kind, "not_found");
  assert.equal(Router.parseUrl("//evil.example/work").kind, "not_found");
  assert.equal(Router.parseUrl("/does/not/exist").kind, "not_found");
  assert.equal(Router.parseUrl("/work/foo--dlg_1/unknown-sub").kind, "not_found");
});

test("resolveRoute disambiguates colliding bare slugs, resolves stale/renamed slugs, and preserves nested review tab", () => {
  const jobs = [
    {
      id: "dlg_10",
      numeric_id: 10,
      handle: "#10",
      title: "Deploy staging",
      state: "running",
      space_slug: "alpha",
    },
    {
      id: "dlg_11",
      numeric_id: 11,
      handle: "#11",
      title: "Deploy staging",
      state: "ready",
      space_slug: "beta",
    },
    {
      id: "dlg_42",
      numeric_id: 42,
      handle: "#42",
      title: "New OAuth Callback",
      state: "ready",
      space_slug: "alpha",
    },
  ];
  const tabsFn = () => [
    { id: "tab_diff", title: "Code Diff", kind: "diff" },
    { id: "tab_output", title: "Outcome", kind: "doc" },
    { id: "tab_transcript", title: "Transcript", kind: "sections" },
  ];
  const detailsMap = new Map([["dlg_42", { id: "dlg_42", title: "New OAuth Callback" }]]);
  const ctx = {
    jobs,
    spaces: [
      { slug: "alpha", label: "Alpha" },
      { slug: "beta", label: "Beta" },
    ],
    detailsMap,
    errorsMap: new Map(),
    loadingSet: new Set(),
    receivedSnapshot: true,
    buildReviewTabs: tabsFn,
  };

  // Colliding bare slug -> ambiguous (never silently guesses!)
  const amb = Router.resolveRoute(Router.parseUrl("/work/deploy-staging"), ctx);
  assert.equal(amb.kind, "delegation");
  assert.equal(amb.resolution, "ambiguous");
  assert.deepEqual(
    amb.ambiguousMatches.map((j) => j.id),
    ["dlg_10", "dlg_11"]
  );
  assert.equal(amb.canonicalUrl, null);

  // Unique bare slug -> resolved + canonicalized
  const uniq = Router.resolveRoute(Router.parseUrl("/work/new-oauth-callback"), ctx);
  assert.equal(uniq.resolution, "resolved");
  assert.equal(uniq.delegationId, "dlg_42");
  assert.equal(uniq.canonicalUrl, "/work/new-oauth-callback--dlg_42");

  // Renamed/stale slug with nested review tab -> resolved via --dlg_42 and preserves /review/transcript
  const staleNested = Router.resolveRoute(
    Router.parseUrl("/work/old-broken-title--dlg_42/review/transcript"),
    ctx
  );
  assert.equal(staleNested.resolution, "resolved");
  assert.equal(staleNested.delegationId, "dlg_42");
  assert.equal(staleNested.review.tabId, "tab_transcript");
  assert.equal(staleNested.canonicalUrl, "/work/new-oauth-callback--dlg_42/review/transcript");

  // Numeric handle alias -> canonicalized
  const byNum = Router.resolveRoute(Router.parseUrl("/work/42"), ctx);
  assert.equal(byNum.delegationId, "dlg_42");
  assert.equal(byNum.canonicalUrl, "/work/new-oauth-callback--dlg_42");

  // Case-insensitive space slug -> canonicalized; unknown space -> not_found
  const spaceCase = Router.resolveRoute(Router.parseUrl("/spaces/ALPHA/recent"), ctx);
  assert.equal(spaceCase.kind, "work");
  assert.equal(spaceCase.spaceSlug, "alpha");
  assert.equal(spaceCase.canonicalUrl, "/spaces/alpha/recent");

  const missingSpace = Router.resolveRoute(Router.parseUrl("/spaces/ghost-space"), ctx);
  assert.equal(missingSpace.kind, "not_found");
  assert.equal(missingSpace.reason, "unknown_space");
});

test("review tab slugs disambiguate colliding artifact titles and resolve renamed artifacts without looping", () => {
  const tabs = [
    { id: "tab_diff", title: "Code Diff", kind: "diff" },
    { id: "art_0", title: "index.js", kind: "doc" },
    { id: "art_1", title: "index.js", kind: "doc" },
    { id: "tab_transcript", title: "Transcript", kind: "sections" },
  ];

  assert.equal(Router.buildReviewTabSlug(tabs[0]), "code-diff");
  assert.equal(Router.buildReviewTabSlug(tabs[1]), "index-js--art_0");
  assert.equal(Router.buildReviewTabSlug(tabs[2]), "index-js--art_1");
  assert.equal(Router.buildReviewTabSlug(tabs[3]), "transcript");

  // Alias diff -> tab_diff
  assert.equal(Router.resolveReviewTab("diff", tabs).tab.id, "tab_diff");
  // Colliding artifact resolves cleanly by embedded ID
  assert.equal(Router.resolveReviewTab("index-js--art_1", tabs).tab.id, "art_1");
  // Renamed artifact slug resolves via embedded --art_0
  const renamed = Router.resolveReviewTab("old-file-name--art_0", tabs);
  assert.equal(renamed.tab.id, "art_0");
  assert.equal(renamed.slug, "index-js--art_0");
  // Missing tab falls back cleanly to tabs[0] with fallbackUsed=true
  const missing = Router.resolveReviewTab("no-such-tab", tabs);
  assert.equal(missing.tab.id, "tab_diff");
  assert.equal(missing.fallbackUsed, true);
});

test("canonicalize ALWAYS uses replaceState (NEVER pushState) so Back never enters a redirect loop", () => {
  const browser = createMockBrowser("/");
  const router = Router.createRouter(browser.win);
  const events = [];
  router.start();
  router.subscribe((ev) => events.push(ev));

  // Push stale slug from "/"
  router.navigate("/work/old-title--dlg_42");
  assert.deepEqual(browser.entries, ["/", "/work/old-title--dlg_42"]);
  assert.equal(browser.pushCount, 1);

  // Canonicalize in place -> MUST replaceState, NEVER pushState
  const changed = router.canonicalize("/work/new-title--dlg_42");
  assert.equal(changed, true);
  assert.deepEqual(browser.entries, ["/", "/work/new-title--dlg_42"]);
  assert.equal(browser.pushCount, 1, "canonicalize must NEVER call pushState");
  assert.equal(browser.replaceCount, 1);

  // Second canonicalize with same URL -> strict idempotent no-op
  assert.equal(router.canonicalize("/work/new-title--dlg_42"), false);
  assert.equal(browser.replaceCount, 1);

  // Duplicate navigate to current URL -> strict no-op (no duplicate history entry)
  const dup = router.navigate("/work/new-title--dlg_42");
  assert.equal(dup.changed, false);
  assert.equal(browser.pushCount, 1);

  // Back exits cleanly to "/" on the VERY FIRST Back press!
  browser.win.history.back();
  assert.equal(router.getUrl(), "/");
  assert.equal(browser.index, 0);

  // Forward returns cleanly to canonical URL
  browser.win.history.forward();
  assert.equal(router.getUrl(), "/work/new-title--dlg_42");
  assert.equal(browser.index, 1);

  // Simulate another rename while away: push /work, go Back to old entry, canonicalize on popstate, Back again -> "/"
  router.navigate("/work");
  assert.equal(browser.entries.length, 3);
  browser.win.history.back(); // lands on /work/new-title--dlg_42
  router.canonicalize("/work/v3-title--dlg_42"); // in-place replace on popped entry
  assert.deepEqual(browser.entries, ["/", "/work/v3-title--dlg_42", "/work"]);
  assert.equal(browser.index, 1);
  browser.win.history.back(); // MUST land on "/" with ZERO loop!
  assert.equal(router.getUrl(), "/");
  assert.equal(browser.index, 0);
  router.stop();
});

test("isSpaNavigableUrl accepts clean internal routes and rejects API, WS, cross-origin, and asset extensions", () => {
  const origin = "https://simplex.test";
  assert.equal(Router.isSpaNavigableUrl("/work/fix-login--dlg_42", origin), true);
  assert.equal(Router.isSpaNavigableUrl("/spaces/alpha/recent?q=foo", origin), true);
  assert.equal(Router.isSpaNavigableUrl("https://simplex.test/review/latest", origin), true);

  assert.equal(Router.isSpaNavigableUrl("/api/snapshot", origin), false);
  assert.equal(Router.isSpaNavigableUrl("/api/uploads/abc123", origin), false);
  assert.equal(Router.isSpaNavigableUrl("/ws", origin), false);
  assert.equal(Router.isSpaNavigableUrl("/ws/session", origin), false);
  assert.equal(Router.isSpaNavigableUrl("/app.js", origin), false);
  assert.equal(Router.isSpaNavigableUrl("/missing.css", origin), false);
  assert.equal(Router.isSpaNavigableUrl("https://other.example/work", origin), false);
});

test("navigate pre-canonicalizes aliases via resolveCanonicalUrl so alias-to-current never pushes duplicate history entries", () => {
  const browser = createMockBrowser("/");
  const jobs = [
    {
      id: "dlg_42",
      numeric_id: 42,
      handle: "#42",
      title: "New OAuth Callback",
      state: "ready",
      space_slug: "alpha",
    },
  ];
  const ctx = {
    jobs,
    spaces: [{ slug: "alpha", label: "Alpha" }],
    detailsMap: new Map(),
    errorsMap: new Map(),
    loadingSet: new Set(),
    receivedSnapshot: true,
  };
  const router = Router.createRouter(browser.win, {
    resolveCanonicalUrl(parsed) {
      const resolved = Router.resolveRoute(parsed, ctx);
      return resolved && resolved.canonicalUrl ? resolved.canonicalUrl : null;
    },
  });
  router.start();

  // Navigating to /assistant while already on "/" -> 0 pushes
  assert.equal(router.navigate("/assistant").changed, false);
  assert.equal(browser.pushCount, 0);

  // Navigating to a stale alias from "/" pushes the canonical URL directly in 1 entry
  const r1 = router.navigate("/work/old-broken-title--dlg_42");
  assert.equal(r1.changed, true);
  assert.equal(router.getUrl(), "/work/new-oauth-callback--dlg_42");
  assert.deepEqual(browser.entries, ["/", "/work/new-oauth-callback--dlg_42"]);
  assert.equal(browser.pushCount, 1);

  // Clicking other aliases for the CURRENT delegation must be a strict 0-push no-op
  assert.equal(router.navigate("/work/dlg_42").changed, false);
  assert.equal(router.navigate("/delegations/42").changed, false);
  assert.equal(router.navigate("/work/ancient-slug--dlg_42").changed, false);
  assert.equal(browser.pushCount, 1);

  // Single Back press exits straight to "/"
  browser.win.history.back();
  assert.equal(router.getUrl(), "/");
  assert.equal(browser.index, 0);
  router.stop();
});

test("Work query ?selected= avoids double-decoding % and drops missing selections only after snapshot arrives", () => {
  const parsedPct = Router.parseUrl("/work?selected=100%25-done--dlg_5");
  assert.equal(parsedPct.kind, "work");
  assert.ok(
    parsedPct.selectedRef,
    "percent-encoded literal % in ?selected= must not fail double decode"
  );
  assert.equal(parsedPct.selectedRef.id, "dlg_5");

  // Before snapshot: preserve unknown ?selected= so cold-boot deep links wait for hydration
  const preSnap = Router.resolveRoute(Router.parseUrl("/work?selected=deleted-task--dlg_999"), {
    jobs: [],
    spaces: [],
    receivedSnapshot: false,
  });
  assert.equal(preSnap.dropMissingSelected, false);
  assert.equal(preSnap.canonicalUrl, "/work?selected=deleted-task--dlg_999");

  // After snapshot: strip dead ?selected= cleanly via canonicalUrl
  const postSnap = Router.resolveRoute(Router.parseUrl("/work?selected=deleted-task--dlg_999"), {
    jobs: [{ id: "dlg_1", title: "Live job", state: "running" }],
    spaces: [],
    receivedSnapshot: true,
  });
  assert.equal(postSnap.dropMissingSelected, true);
  assert.equal(postSnap.selectedId, "");
  assert.equal(postSnap.canonicalUrl, "/work");
});

test("hash-only popstate is a no-op and isSpaNavigableUrl rejects non-http protocols even without origin", () => {
  const browser = createMockBrowser("/work");
  const router = Router.createRouter(browser.win);
  const seen = [];
  router.start();
  router.subscribe((ev) => seen.push(ev));
  const seqBefore = router.getSeq();

  // Simulate hash-only popstate where pathname + search did not change
  browser.win.location.hash = "#section-2";
  browser.win.history.replaceState(null, "", "/work");
  // Manually trigger popstate via back/forward on same URL
  browser.win.history.pushState(null, "", "/work");
  browser.win.history.back();
  assert.equal(seen.length, 0, "hash-only/same-url popstate must not fire redundant transitions");
  assert.equal(router.getSeq(), seqBefore);
  router.stop();

  assert.equal(Router.isSpaNavigableUrl("mailto:ops@simplex.test", ""), false);
  assert.equal(Router.isSpaNavigableUrl("javascript:alert(1)", ""), false);
  assert.equal(Router.isSpaNavigableUrl("tel:+15551234567", ""), false);
  assert.equal(Router.isSpaNavigableUrl("data:text/html,hi", ""), false);
});

test("ISM-22: resolveRoute exits pending with explicit error state on non-404 delegation load errors", () => {
  const err500 = { status: 500, message: "Internal Server Error" };
  const resolved = Router.resolveRoute(Router.parseUrl("/work/dlg_42"), {
    jobs: [],
    spaces: [],
    detailsMap: new Map(),
    errorsMap: new Map([["dlg_42", err500]]),
    receivedSnapshot: true,
  });
  assert.equal(resolved.kind, "delegation");
  assert.equal(resolved.resolution, "error");
  assert.equal(resolved.delegationId, "dlg_42");
  assert.deepEqual(resolved.error, err500);
  assert.equal(resolved.documentTitle, "Error Loading Work Item · Simplex");

  const err403 = { status: 403, message: "Forbidden" };
  const resolvedRaw = Router.resolveRoute(Router.parseUrl("/work/missing-slug"), {
    jobs: [],
    spaces: [],
    detailsMap: new Map(),
    errorsMap: new Map([["missing-slug", err403]]),
    receivedSnapshot: false,
  });
  assert.equal(resolvedRaw.resolution, "error");
  assert.deepEqual(resolvedRaw.error, err403);
});

test("ISM-22: router.canonicalize bumps routeSeq and preserves subsequent popstate Back/Forward transitions", () => {
  const browser = createMockBrowser("/work");
  const router = Router.createRouter(browser.win);
  const events = [];
  router.start();
  router.subscribe((ev) => events.push(ev));

  router.navigate("/work/dlg_9");
  const seqBeforeCanon = router.getSeq();
  const changed = router.canonicalize("/work/build-fsm--dlg_9");
  assert.equal(changed, true);
  assert.equal(router.getSeq(), seqBeforeCanon + 1, "canonicalize must bump routeSeq");
  assert.equal(router.getUrl(), "/work/build-fsm--dlg_9");

  // No-op canonicalize to same URL must not bump seq
  const seqAfterCanon = router.getSeq();
  assert.equal(router.canonicalize("/work/build-fsm--dlg_9"), false);
  assert.equal(router.getSeq(), seqAfterCanon);

  // Back must transition cleanly to /work with incremented seq
  browser.win.history.back();
  const last = events[events.length - 1];
  assert.equal(last.reason, "popstate");
  assert.equal(last.url, "/work");
  assert.equal(last.seq, seqAfterCanon + 1);
  router.stop();
});
