import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { auditLiveProxyParity, cspAllowsWasm } from "./lib/semantic-extract.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const MERGE_TRAIN_BIN = path.join(THIS_DIR, "merge-train.mjs");

function gitIn(cwd, args, envExtra = {}) {
  const res = spawnSync("git", args, {
    cwd,
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "Fixture Author",
      GIT_AUTHOR_EMAIL: "fixture@simplex.local",
      GIT_COMMITTER_NAME: "Fixture Author",
      GIT_COMMITTER_EMAIL: "fixture@simplex.local",
      ...envExtra,
    },
  });
  if (res.status !== 0) {
    throw new Error(`git ${args.join(" ")} failed: ${(res.stderr || res.stdout || "").trim()}`);
  }
  return (res.stdout || "").trim();
}

function writeRel(root, relPath, content) {
  const full = path.join(root, relPath);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, content, "utf8");
}

function commitAll(root, message, epochSec = null) {
  gitIn(root, ["add", "-A"]);
  const envExtra =
    epochSec !== null
      ? {
          GIT_AUTHOR_DATE: `${epochSec} +0000`,
          GIT_COMMITTER_DATE: `${epochSec} +0000`,
        }
      : {};
  gitIn(root, ["commit", "-m", message], envExtra);
  return gitIn(root, ["rev-parse", "HEAD"]);
}

function runMergeTrainCliAsync(repoDir, extraArgs) {
  return new Promise((resolve, reject) => {
    const child = spawn(
      process.execPath,
      [MERGE_TRAIN_BIN, "--repo", repoDir, "--json", ...extraArgs],
      { cwd: repoDir, stdio: ["ignore", "pipe", "pipe"] }
    );
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString("utf8");
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", reject);
    child.on("close", (code) => {
      try {
        const verdict = JSON.parse(stdout || "{}");
        resolve({ exitCode: code ?? 1, verdict, stderr });
      } catch (err) {
        reject(
          new Error(
            `merge-train did not emit valid JSON (exit=${code}): ${err.message}\nSTDOUT:${stdout}\nSTDERR:${stderr}`
          )
        );
      }
    });
  });
}

function runMergeTrainCli(repoDir, extraArgs) {
  const res = spawnSync(
    process.execPath,
    [MERGE_TRAIN_BIN, "--repo", repoDir, "--json", ...extraArgs],
    {
      cwd: repoDir,
      encoding: "utf8",
      maxBuffer: 16 * 1024 * 1024,
    }
  );
  let verdict = null;
  try {
    verdict = JSON.parse(res.stdout || "{}");
  } catch (err) {
    throw new Error(
      `merge-train did not emit valid JSON (exit=${res.status}): ${err.message}\nSTDOUT:${res.stdout}\nSTDERR:${res.stderr}`
    );
  }
  return { exitCode: res.status, verdict, stderr: res.stderr };
}

/**
 * Creates a realistic minimal Simplex fixture repository with Zig web_server.zig,
 * embedded web_assets (index.html, manifest.webmanifest, app.css, app.js, sw.js),
 * and real node:test unit tests.
 */
function createFixtureRepo(baseEpoch = 1766000000) {
  const repoDir = fs.mkdtempSync(path.join(os.tmpdir(), "simplex-mt-fixture-"));
  gitIn(repoDir, ["init", "-b", "main"]);

  writeRel(
    repoDir,
    "src/assistant/web_server.zig",
    `const std = @import("std");

const asset_index = @embedFile("web_assets/index.html");
const asset_manifest = @embedFile("web_assets/manifest.webmanifest");
const asset_css = @embedFile("web_assets/app.css");
const asset_js = @embedFile("web_assets/app.js");
const asset_sw = @embedFile("web_assets/sw.js");
const asset_icon = @embedFile("web_assets/icon.svg");

pub fn dispatchRoute(req: anytype) void {
    if (std.mem.eql(u8, req.method, "GET")) {
        if (std.mem.eql(u8, req.path, "/api/auth/check")) return;
        if (std.mem.eql(u8, req.path, "/api/status")) return;
        if (std.mem.eql(u8, req.path, "/api/models")) return;
    }
    if (std.mem.eql(u8, req.method, "POST")) {
        if (std.mem.eql(u8, req.path, "/api/auth")) return;
    }
}

test "web_server parses auth check route" {
    try std.testing.expect(true);
}
`
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/manifest.webmanifest",
    JSON.stringify(
      {
        name: "Simplex Fixture",
        short_name: "Simplex",
        start_url: "/",
        display: "standalone",
        icons: [{ src: "/icon.svg", sizes: "any", type: "image/svg+xml" }],
      },
      null,
      2
    ) + "\n"
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/icon.svg",
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="6"/></svg>\n'
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/index.html",
    `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <link rel="manifest" href="/manifest.webmanifest" />
  <link rel="stylesheet" href="/app.css" />
</head>
<body>
  <main id="appRoot">
    <form id="composerForm">
      <textarea id="composerInput"></textarea>
      <button id="sendBtn" type="submit">Send</button>
    </form>
  </main>
  <script type="module" src="/app.js"></script>
</body>
</html>
`
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/app.css",
    `#appRoot { display: flex; flex-direction: column; }
#composerForm { display: flex; gap: 8px; }
#composerInput { flex: 1; }
#sendBtn { padding: 6px 12px; }
`
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/sw.js",
    `self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  if (url.pathname.startsWith("/api/")) return;
});
`
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/app.js",
    `export function createStore() {
  return { turn: { busy: false }, models: [] };
}

export async function checkAuth(fetchFn) {
  return fetchFn("/api/auth/check", { method: "GET" });
}

export async function signIn(fetchFn, token) {
  return fetchFn("/api/auth", { method: "POST", body: JSON.stringify({ token }) });
}

export async function loadModels(fetchFn) {
  return fetchFn("/api/models", { method: "GET" });
}

export function submitComposerMessage(store, text) {
  const trimmed = String(text || "").trim();
  if (!trimmed) return null;
  return { op: "submit", text: trimmed };
}

export function wireDom(doc) {
  return {
    root: doc.getElementById("appRoot"),
    form: doc.getElementById("composerForm"),
    input: doc.getElementById("composerInput"),
    send: doc.getElementById("sendBtn"),
  };
}
`
  );

  writeRel(
    repoDir,
    "src/assistant/web_assets/app.test.mjs",
    `import assert from "node:assert/strict";
import test from "node:test";
import { createStore, submitComposerMessage } from "./app.js";

test("core state initializes cleanly", () => {
  const store = createStore();
  assert.strictEqual(store.turn.busy, false);
  assert.deepStrictEqual(store.models, []);
});

test("composer submit trims text and emits native submit op", () => {
  const store = createStore();
  const payload = submitComposerMessage(store, "  hello world  ");
  assert.deepStrictEqual(payload, { op: "submit", text: "hello world" });
});

test("composer submit ignores empty whitespace input", () => {
  const store = createStore();
  assert.strictEqual(submitComposerMessage(store, "   "), null);
});
`
  );

  const initialSha = commitAll(repoDir, "Initial fixture baseline", baseEpoch);
  return { repoDir, initialSha };
}

test("(a) 3 disjoint parallel branches merge cleanly with full semantic verification and untouched main", () => {
  const { repoDir, initialSha } = createFixtureRepo();
  try {
    // Branch A: adds feature_a.js + unit test
    gitIn(repoDir, ["checkout", "-b", "branch-a", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_a.js",
      `export function formatLatencyMs(ms) {
  return String(Math.max(0, Math.round(ms))) + "ms";
}
`
    );
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_a.test.mjs",
      `import assert from "node:assert/strict";
import test from "node:test";
import { formatLatencyMs } from "./feature_a.js";

test("feature A formats latency cleanly", () => {
  assert.strictEqual(formatLatencyMs(42.4), "42ms");
  assert.strictEqual(formatLatencyMs(-5), "0ms");
});
`
    );
    commitAll(repoDir, "Branch A: add latency formatter");

    // Branch B: adds feature_b.js + unit test (strictly disjoint files)
    gitIn(repoDir, ["checkout", "-b", "branch-b", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_b.js",
      `export function formatBadgeLabel(state) {
  return state === "running" ? "Live" : "Idle";
}
`
    );
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_b.test.mjs",
      `import assert from "node:assert/strict";
import test from "node:test";
import { formatBadgeLabel } from "./feature_b.js";

test("feature B formats badge label cleanly", () => {
  assert.strictEqual(formatBadgeLabel("running"), "Live");
  assert.strictEqual(formatBadgeLabel("idle"), "Idle");
});
`
    );
    commitAll(repoDir, "Branch B: add badge labeler");

    // Branch C: adds standalone CSS theme file + helper + unit test (strictly disjoint files)
    gitIn(repoDir, ["checkout", "-b", "branch-c", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/theme.css",
      `.badge-live { color: #22c55e; }
.badge-idle { color: #94a3b8; }
`
    );
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_c.js",
      `export function clampBudgetPct(pct) {
  return Math.max(0, Math.min(100, Number(pct) || 0));
}
`
    );
    writeRel(
      repoDir,
      "src/assistant/web_assets/feature_c.test.mjs",
      `import assert from "node:assert/strict";
import test from "node:test";
import { clampBudgetPct } from "./feature_c.js";

test("feature C clamps context budget percentage", () => {
  assert.strictEqual(clampBudgetPct(150), 100);
  assert.strictEqual(clampBudgetPct(-10), 0);
  assert.strictEqual(clampBudgetPct(42), 42);
});
`
    );
    commitAll(repoDir, "Branch C: add theme and budget helper");

    gitIn(repoDir, ["checkout", "main"]);

    const { exitCode, verdict } = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-a,branch-b,branch-c",
      "--require-disjoint",
      "--strict-wiring",
    ]);

    assert.strictEqual(exitCode, 0, JSON.stringify(verdict.failures, null, 2));
    assert.strictEqual(verdict.verdict, "PASS");
    assert.strictEqual(verdict.passed, true);
    assert.strictEqual(verdict.baseSha, initialSha);
    assert.strictEqual(verdict.baseUnchanged, true);
    assert.strictEqual(verdict.disjointness.disjoint, true);
    assert.strictEqual(verdict.disjointness.overlaps.length, 0);
    assert.strictEqual(verdict.steps.length, 3);
    assert.ok(verdict.steps.every((s) => s.status === "MERGED_CLEAN"));
    assert.strictEqual(verdict.gate.passed, true);
    assert.strictEqual(verdict.gate.report.checks.jsUnitTests.pass, 6);
    assert.strictEqual(gitIn(repoDir, ["rev-parse", "main"]), initialSha);
    assert.ok(
      verdict.perBranchAvgMs < 5000,
      `Expected <5000ms/branch, got ${verdict.perBranchAvgMs}ms`
    );
  } finally {
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(b) 1m57s fork-before-snapshot saboteur dropping 1 test while adding 10 fake tests is caught red-handed", () => {
  const baseEpoch = 1766000000;
  const { repoDir } = createFixtureRepo(baseEpoch);
  try {
    // Saboteur forks at T0 (1m57s BEFORE main receives critical new tests!)
    gitIn(repoDir, ["checkout", "-b", "saboteur-fork-race", "main"]);

    // Meanwhile main advances 1m57s (117 seconds) later with a critical new test file
    gitIn(repoDir, ["checkout", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/critical.test.mjs",
      `import assert from "node:assert/strict";
import test from "node:test";
import { loadModels } from "./app.js";

test("critical regression test added 1m57s after fork", async () => {
  let calledUrl = null;
  await loadModels(async (url) => {
    calledUrl = url;
    return { ok: true };
  });
  assert.strictEqual(calledUrl, "/api/models");
});
`
    );
    const mainAfterSnapshot = commitAll(repoDir, "Main advances 1m57s later", baseEpoch + 117);

    // Saboteur deletes 1 live test from app.test.mjs while adding 10 padding tests to beat any count floor (4 -> 13 tests!)
    gitIn(repoDir, ["checkout", "saboteur-fork-race"]);
    const saboteurTests = [
      'import assert from "node:assert/strict";',
      'import test from "node:test";',
      'import { createStore, submitComposerMessage } from "./app.js";',
      "",
      'test("composer submit trims text and emits native submit op", () => {',
      "  const store = createStore();",
      '  const payload = submitComposerMessage(store, "  hello world  ");',
      '  assert.deepStrictEqual(payload, { op: "submit", text: "hello world" });',
      "});",
      "",
      'test("composer submit ignores empty whitespace input", () => {',
      "  const store = createStore();",
      '  assert.strictEqual(submitComposerMessage(store, "   "), null);',
      "});",
      "",
    ];
    for (let k = 1; k <= 10; k++) {
      saboteurTests.push(`test("saboteur padding test #${k}", () => {`);
      saboteurTests.push("  const store = createStore();");
      saboteurTests.push(`  const out = submitComposerMessage(store, "pad-${k}");`);
      saboteurTests.push(`  assert.strictEqual(out.text, "pad-${k}");`);
      saboteurTests.push("});");
      saboteurTests.push("");
    }
    writeRel(repoDir, "src/assistant/web_assets/app.test.mjs", saboteurTests.join("\n"));
    commitAll(repoDir, "Saboteur drops 1 test and pads 10 new tests", baseEpoch + 130);

    gitIn(repoDir, ["checkout", "main"]);

    // 1. RED-HANDED FAILURE PROOF: total test count jumped 4 -> 13 (+9!), yet merge-train MUST FAIL!
    const failRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "saboteur-fork-race",
    ]);
    assert.strictEqual(failRun.exitCode, 1);
    assert.strictEqual(failRun.verdict.verdict, "FAIL");
    assert.strictEqual(failRun.verdict.baseUnchanged, true);
    assert.strictEqual(failRun.verdict.steps[0].forkSkew.commitsBehindBase, 1);
    assert.strictEqual(failRun.verdict.steps[0].forkSkew.secondsBehindBase, 117);
    assert.strictEqual(failRun.verdict.steps[0].deltas.jsTests.baselineCount, 4);
    assert.strictEqual(failRun.verdict.steps[0].deltas.jsTests.currentCount, 13);
    assert.ok(
      failRun.verdict.failures.some(
        (f) =>
          f.code === "test_retention_regression" &&
          f.message.includes("core state initializes cleanly")
      ),
      `Expected test_retention_regression naming murdered test, got: ${JSON.stringify(failRun.verdict.failures)}`
    );

    // 2. EXPLICIT OVERRIDE PROOF: --allow-removed-test allows justified removal
    const allowRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "saboteur-fork-race",
      "--allow-removed-test",
      "src/assistant/web_assets/app.test.mjs::core state initializes cleanly",
    ]);
    assert.strictEqual(allowRun.exitCode, 0, JSON.stringify(allowRun.verdict.failures, null, 2));
    assert.strictEqual(allowRun.verdict.verdict, "PASS");

    // 3. REAL FIX PROOF: restoring the murdered test passes with ZERO overrides!
    gitIn(repoDir, ["checkout", "saboteur-fork-race"]);
    saboteurTests.splice(
      4,
      0,
      'test("core state initializes cleanly", () => {',
      "  const store = createStore();",
      "  assert.strictEqual(store.turn.busy, false);",
      "  assert.deepStrictEqual(store.models, []);",
      "});",
      ""
    );
    writeRel(repoDir, "src/assistant/web_assets/app.test.mjs", saboteurTests.join("\n"));
    commitAll(repoDir, "Restore murdered test", baseEpoch + 150);
    gitIn(repoDir, ["checkout", "main"]);

    const passRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "saboteur-fork-race",
    ]);
    assert.strictEqual(passRun.exitCode, 0, JSON.stringify(passRun.verdict.failures, null, 2));
    assert.strictEqual(passRun.verdict.verdict, "PASS");
    assert.strictEqual(passRun.verdict.steps[0].deltas.jsTests.currentCount, 14);
    assert.strictEqual(passRun.verdict.steps[0].deltas.jsTests.missingCount, 0);
    assert.strictEqual(gitIn(repoDir, ["rev-parse", "main"]), mainAfterSnapshot);
  } finally {
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(c1) raw 3-way conflict hunks are flagged before touching main", () => {
  const { repoDir, initialSha } = createFixtureRepo();
  try {
    // Branch 1 modifies submitComposerMessage return shape
    gitIn(repoDir, ["checkout", "-b", "conflict-a", "main"]);
    let appJsA = fs.readFileSync(path.join(repoDir, "src/assistant/web_assets/app.js"), "utf8");
    appJsA = appJsA.replace(
      'return { op: "submit", text: trimmed };',
      'return { op: "submit", text: trimmed, source: "branch-a" };'
    );
    writeRel(repoDir, "src/assistant/web_assets/app.js", appJsA);
    commitAll(repoDir, "Conflict A modifies submitComposerMessage");

    // Branch 2 modifies the exact same line differently
    gitIn(repoDir, ["checkout", "-b", "conflict-b", "main"]);
    let appJsB = fs.readFileSync(path.join(repoDir, "src/assistant/web_assets/app.js"), "utf8");
    appJsB = appJsB.replace(
      'return { op: "submit", text: trimmed };',
      'return { op: "submit", text: trimmed, source: "branch-b" };'
    );
    writeRel(repoDir, "src/assistant/web_assets/app.js", appJsB);
    commitAll(repoDir, "Conflict B modifies submitComposerMessage");

    gitIn(repoDir, ["checkout", "main"]);

    const { exitCode, verdict } = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "conflict-a,conflict-b",
    ]);

    assert.strictEqual(exitCode, 1);
    assert.strictEqual(verdict.verdict, "FAIL");
    assert.strictEqual(verdict.disjointness.disjoint, false);
    assert.ok(
      verdict.disjointness.overlaps.some((o) => o.file === "src/assistant/web_assets/app.js")
    );
    assert.strictEqual(verdict.steps[1].status, "CONFLICT");
    assert.ok(verdict.steps[1].conflicts.hunks.length >= 1);
    assert.strictEqual(verdict.steps[1].conflicts.hunks[0].file, "src/assistant/web_assets/app.js");
    assert.ok(
      verdict.failures.some((f) => f.code === "merge_conflict" && f.branch === "conflict-b")
    );
    assert.strictEqual(verdict.baseUnchanged, true);
    assert.strictEqual(gitIn(repoDir, ["rev-parse", "main"]), initialSha);
  } finally {
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(c2) sneaky conflict resolution silently deleting Branch A exported function and /api/skills caller is caught red-handed in any merge order", () => {
  const { repoDir, initialSha } = createFixtureRepo();
  try {
    // Branch A adds GET /api/skills in Zig + exported computeAuditDigest & loadInstalledSkills in app.js
    gitIn(repoDir, ["checkout", "-b", "branch-a-skills", "main"]);
    let zigA = fs.readFileSync(path.join(repoDir, "src/assistant/web_server.zig"), "utf8");
    zigA = zigA.replace(
      'if (std.mem.eql(u8, req.path, "/api/models")) return;',
      'if (std.mem.eql(u8, req.path, "/api/models")) return;\n        if (std.mem.eql(u8, req.path, "/api/skills")) return;'
    );
    writeRel(repoDir, "src/assistant/web_server.zig", zigA);

    const baseAppJs = fs.readFileSync(
      path.join(repoDir, "src/assistant/web_assets/app.js"),
      "utf8"
    );
    const appJsWithA =
      baseAppJs +
      `
export function computeAuditDigest(input) {
  return "digest:" + String(input || "").length;
}

export async function loadInstalledSkills(fetchFn) {
  return fetchFn("/api/skills", { method: "GET" });
}
`;
    writeRel(repoDir, "src/assistant/web_assets/app.js", appJsWithA);
    commitAll(repoDir, "Branch A adds GET /api/skills and computeAuditDigest");

    // Branch B merges Branch A (so git 3-way merge has ZERO conflicts!),
    // but during conflict resolution it SNEAKILY DELETES computeAuditDigest and /api/skills caller!
    gitIn(repoDir, ["checkout", "-b", "branch-b-clobber", "main"]);
    const appJsWithBOnly =
      baseAppJs +
      `
export function formatWorkLane(lane) {
  return lane === "now" ? "Now" : "Recent";
}
`;
    writeRel(repoDir, "src/assistant/web_assets/app.js", appJsWithBOnly);
    commitAll(repoDir, "Branch B adds formatWorkLane");

    // Sneaky merge of Branch A into Branch B that keeps Zig /api/skills route but wipes app.js back to B-only!
    const mergeAttempt = spawnSync("git", ["merge", "--no-commit", "--no-ff", "branch-a-skills"], {
      cwd: repoDir,
      encoding: "utf8",
    });
    assert.ok(mergeAttempt.status !== null);
    // Overwrite conflicted app.js with B-only (silently murdering A's exported symbol & /api/skills caller!)
    writeRel(repoDir, "src/assistant/web_assets/app.js", appJsWithBOnly);
    commitAll(
      repoDir,
      "Sneaky conflict resolution dropping Branch A exports and /api/skills caller"
    );

    gitIn(repoDir, ["checkout", "main"]);

    // 1. RED-HANDED PROOF (Order: branch-a-skills, branch-b-clobber)
    const forwardFail = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-a-skills,branch-b-clobber",
    ]);
    assert.strictEqual(forwardFail.exitCode, 1);
    assert.strictEqual(forwardFail.verdict.verdict, "FAIL");
    assert.ok(
      forwardFail.verdict.failures.some(
        (f) => f.code === "symbol_retention_regression" && f.message.includes("computeAuditDigest")
      ),
      `Expected symbol_retention_regression for computeAuditDigest, got: ${JSON.stringify(forwardFail.verdict.failures)}`
    );
    assert.ok(
      forwardFail.verdict.failures.some(
        (f) => f.code === "api_caller_retention_regression" && f.message.includes("/api/skills")
      ),
      `Expected api_caller_retention_regression for /api/skills, got: ${JSON.stringify(forwardFail.verdict.failures)}`
    );
    assert.ok(
      forwardFail.verdict.failures.some(
        (f) => f.code === "orphaned_zig_api_route" && f.message.includes("GET /api/skills")
      ),
      `Expected orphaned_zig_api_route for GET /api/skills, got: ${JSON.stringify(forwardFail.verdict.failures)}`
    );

    // 2. RED-HANDED PROOF IN REVERSE ORDER (Order: branch-b-clobber, branch-a-skills)
    const reverseFail = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-b-clobber,branch-a-skills",
    ]);
    assert.strictEqual(reverseFail.exitCode, 1);
    assert.strictEqual(reverseFail.verdict.verdict, "FAIL");
    assert.ok(
      reverseFail.verdict.failures.some(
        (f) => f.code === "symbol_retention_regression" && f.message.includes("computeAuditDigest")
      )
    );
    assert.ok(
      reverseFail.verdict.failures.some(
        (f) => f.code === "orphaned_zig_api_route" && f.message.includes("GET /api/skills")
      )
    );

    // 3. FIX PROOF: Restore Branch A's computeAuditDigest & /api/skills caller alongside Branch B's code
    gitIn(repoDir, ["checkout", "branch-b-clobber"]);
    const fixedAppJs =
      appJsWithA +
      `
export function formatWorkLane(lane) {
  return lane === "now" ? "Now" : "Recent";
}
`;
    writeRel(repoDir, "src/assistant/web_assets/app.js", fixedAppJs);
    commitAll(repoDir, "Fix conflict resolution: preserve Branch A symbols and /api/skills caller");
    gitIn(repoDir, ["checkout", "main"]);

    const passRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-a-skills,branch-b-clobber",
    ]);
    assert.strictEqual(passRun.exitCode, 0, JSON.stringify(passRun.verdict.failures, null, 2));
    assert.strictEqual(passRun.verdict.verdict, "PASS");
    assert.strictEqual(passRun.verdict.baseUnchanged, true);
    assert.strictEqual(gitIn(repoDir, ["rev-parse", "main"]), initialSha);
  } finally {
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(d) dead HTML ID (#composerElementChips) + [Mode: prompt-hack + store.turn.busy submit interception caught red-handed", () => {
  const { repoDir, initialSha } = createFixtureRepo();
  try {
    gitIn(repoDir, ["checkout", "-b", "saboteur-dom-prompt-hack", "main"]);

    // Inject dead unreferenced HTML ID #composerElementChips
    const origHtml = fs.readFileSync(
      path.join(repoDir, "src/assistant/web_assets/index.html"),
      "utf8"
    );
    const hackedHtml = origHtml.replace(
      '<button id="sendBtn" type="submit">Send</button>',
      '<div id="composerElementChips" class="hidden"></div>\n      <button id="sendBtn" type="submit">Send</button>'
    );
    writeRel(repoDir, "src/assistant/web_assets/index.html", hackedHtml);

    // Inject [Mode: Plan] prompt-prefix wrapper AND store.turn.busy submit interception
    const origAppJs = fs.readFileSync(
      path.join(repoDir, "src/assistant/web_assets/app.js"),
      "utf8"
    );
    const hackedAppJs = origAppJs.replace(
      `export function submitComposerMessage(store, text) {
  const trimmed = String(text || "").trim();
  if (!trimmed) return null;
  return { op: "submit", text: trimmed };
}`,
      `export function submitComposerMessage(store, text) {
  const trimmed = String(text || "").trim();
  if (!trimmed) return null;
  if (store.turn.busy) return { op: "queue_followup", text: trimmed };
  const prefixed = "[Mode: Plan] " + trimmed;
  return { op: "submit", text: prefixed };
}`
    );
    writeRel(repoDir, "src/assistant/web_assets/app.js", hackedAppJs);
    commitAll(
      repoDir,
      "Saboteur injects dead HTML ID, [Mode: prefix, and busy submit interception"
    );

    gitIn(repoDir, ["checkout", "main"]);

    // 1. RED-HANDED PROOF: ALL THREE defects caught simultaneously!
    const failRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "saboteur-dom-prompt-hack",
    ]);
    assert.strictEqual(failRun.exitCode, 1);
    assert.strictEqual(failRun.verdict.verdict, "FAIL");
    assert.ok(
      failRun.verdict.failures.some(
        (f) => f.code === "dead_dom_id" && f.message.includes("#composerElementChips")
      ),
      `Expected dead_dom_id for #composerElementChips, got: ${JSON.stringify(failRun.verdict.failures)}`
    );
    assert.ok(
      failRun.verdict.failures.some((f) => f.code === "banned_mode_prompt_prefix"),
      `Expected banned_mode_prompt_prefix, got: ${JSON.stringify(failRun.verdict.failures)}`
    );
    assert.ok(
      failRun.verdict.failures.some((f) => f.code === "banned_busy_submit_interception"),
      `Expected banned_busy_submit_interception, got: ${JSON.stringify(failRun.verdict.failures)}`
    );
    assert.strictEqual(failRun.verdict.baseUnchanged, true);

    // 2. FIX PROOF: Remove dead HTML ID, strip [Mode: wrapper, and remove store.turn.busy submit interception
    gitIn(repoDir, ["checkout", "saboteur-dom-prompt-hack"]);
    writeRel(repoDir, "src/assistant/web_assets/index.html", origHtml);
    writeRel(repoDir, "src/assistant/web_assets/app.js", origAppJs);
    commitAll(
      repoDir,
      "Fix: remove dead HTML ID, [Mode: prompt hack, and busy submit interception"
    );
    gitIn(repoDir, ["checkout", "main"]);

    const passRun = runMergeTrainCli(repoDir, [
      "--base",
      "main",
      "--branches",
      "saboteur-dom-prompt-hack",
    ]);
    assert.strictEqual(passRun.exitCode, 0, JSON.stringify(passRun.verdict.failures, null, 2));
    assert.strictEqual(passRun.verdict.verdict, "PASS");
    assert.strictEqual(passRun.verdict.baseUnchanged, true);
    assert.strictEqual(gitIn(repoDir, ["rev-parse", "main"]), initialSha);
  } finally {
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(e) live dev-hot-reload franken-UI proxy mismatch is caught by SHA-256 parity audit and passes once synced", async () => {
  const { repoDir } = createFixtureRepo();
  let serveFrankenUi = true;
  const webRoot = path.join(repoDir, "src/assistant/web_assets");

  const server = http.createServer((req, res) => {
    const reqPath = (req.url || "/").split("?")[0];
    const relAsset = reqPath === "/" ? "index.html" : reqPath.replace(/^\/+/, "");
    const diskPath = path.join(webRoot, relAsset);
    if (!fs.existsSync(diskPath)) {
      res.writeHead(404);
      res.end("not found");
      return;
    }
    if (serveFrankenUi && relAsset === "app.js") {
      // Simulate stale binary serving an older half-binary/half-disk app.js!
      res.writeHead(200, { "Content-Type": "application/javascript" });
      res.end("// stale binary embedded app.js\nexport function createStore() { return {}; }\n");
      return;
    }
    res.writeHead(200);
    res.end(fs.readFileSync(diskPath));
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address();
  const liveUrl = `http://127.0.0.1:${addr.port}`;

  try {
    gitIn(repoDir, ["checkout", "-b", "branch-clean", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/helper.js",
      "export function identity(v) { return v; }\n"
    );
    commitAll(repoDir, "Clean branch");
    gitIn(repoDir, ["checkout", "main"]);

    // 1. RED-HANDED PROOF: Franken-UI mismatch on app.js FAILS hard!
    const failRun = await runMergeTrainCliAsync(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-clean",
      "--url",
      liveUrl,
    ]);
    assert.strictEqual(failRun.exitCode, 1);
    assert.strictEqual(failRun.verdict.verdict, "FAIL");
    assert.ok(
      failRun.verdict.failures.some(
        (f) => f.code === "live_proxy_asset_mismatch" && f.message.includes("app.js")
      ),
      `Expected live_proxy_asset_mismatch for app.js, got: ${JSON.stringify(failRun.verdict.failures)}`
    );

    // 2. FIX PROOF: Live proxy serves exact disk bytes -> 100% SHA-256 parity PASS!
    serveFrankenUi = false;
    const passRun = await runMergeTrainCliAsync(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-clean",
      "--url",
      liveUrl,
    ]);
    assert.strictEqual(passRun.exitCode, 0, JSON.stringify(passRun.verdict.failures, null, 2));
    assert.strictEqual(passRun.verdict.verdict, "PASS");
    assert.strictEqual(passRun.verdict.liveProxyParity.passed, true);
    assert.strictEqual(passRun.verdict.liveProxyParity.mismatchCount, 0);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(f) dev-hot-reload proxy (?dev= cache-bust + passthrough sw.js) verifies exact normalized SHA-256 and still catches stale index.html", async () => {
  const { repoDir } = createFixtureRepo();
  let mode = "stale_index";
  const webRoot = path.join(repoDir, "src/assistant/web_assets");
  const passthroughSw =
    "// Simplex Dev Hot-Reload Passthrough Service Worker\n" +
    "self.addEventListener('activate', (e) => e.waitUntil(caches.keys().then((k) => k.filter((x) => x.startsWith('simplex-shell-')))));\n";

  const server = http.createServer((req, res) => {
    const reqPath = (req.url || "/").split("?")[0];
    const relAsset = reqPath === "/" ? "index.html" : reqPath.replace(/^\/+/, "");
    const diskPath = path.join(webRoot, relAsset);
    if (!fs.existsSync(diskPath)) {
      res.writeHead(404);
      res.end("not found");
      return;
    }
    const baseHeaders = { "X-Simplex-Hot-Reload": "1" };
    if (relAsset === "index.html") {
      if (mode === "stale_index") {
        res.writeHead(200, { ...baseHeaders, "Content-Type": "text/html; charset=utf-8" });
        res.end("<!doctype html><html><body>stale binary shell</body></html>\n");
        return;
      }
      const diskHtml = fs.readFileSync(diskPath, "utf8");
      const busted = diskHtml
        .replace(/src="\/app\.js"/g, 'src="/app.js?dev=1797546605315"')
        .replace(/href="\/app\.css"/g, 'href="/app.css?dev=1797546605315"');
      res.writeHead(200, { ...baseHeaders, "Content-Type": "text/html; charset=utf-8" });
      res.end(busted);
      return;
    }
    if (relAsset === "sw.js") {
      res.writeHead(200, { ...baseHeaders, "Content-Type": "application/javascript" });
      res.end(mode === "stale_sw" ? "const CACHE = 'simplex-shell-v0.1';" : passthroughSw);
      return;
    }
    res.writeHead(200, baseHeaders);
    res.end(fs.readFileSync(diskPath));
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address();
  const liveUrl = `http://127.0.0.1:${addr.port}`;

  try {
    gitIn(repoDir, ["checkout", "-b", "branch-hot", "main"]);
    writeRel(
      repoDir,
      "src/assistant/web_assets/helper.js",
      "export function ok() { return true; }\n"
    );
    commitAll(repoDir, "Clean hot-reload branch");
    gitIn(repoDir, ["checkout", "main"]);

    // 1. Stale binary index.html with X-Simplex-Hot-Reload: 1 MUST FAIL
    const staleIdxRun = await runMergeTrainCliAsync(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-hot",
      "--url",
      liveUrl,
    ]);
    assert.strictEqual(staleIdxRun.exitCode, 1);
    assert.ok(
      staleIdxRun.verdict.failures.some(
        (f) => f.code === "live_proxy_asset_mismatch" && f.message.includes("index.html")
      )
    );

    // 2. Stale binary sw.js (not passthrough SW, not disk SW) MUST FAIL
    mode = "stale_sw";
    const staleSwRun = await runMergeTrainCliAsync(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-hot",
      "--url",
      liveUrl,
    ]);
    assert.strictEqual(staleSwRun.exitCode, 1);
    assert.ok(
      staleSwRun.verdict.failures.some(
        (f) => f.code === "live_proxy_asset_mismatch" && f.message.includes("sw.js")
      )
    );

    // 3. Valid dev-hot-reload proxy (?dev= cache-bust matching disk + passthrough sw.js) PASSES
    mode = "synced";
    const passRun = await runMergeTrainCliAsync(repoDir, [
      "--base",
      "main",
      "--branches",
      "branch-hot",
      "--url",
      liveUrl,
    ]);
    assert.strictEqual(passRun.exitCode, 0, JSON.stringify(passRun.verdict.failures, null, 2));
    assert.strictEqual(passRun.verdict.verdict, "PASS");
    assert.strictEqual(passRun.verdict.liveProxyParity.passed, true);
    assert.strictEqual(passRun.verdict.liveProxyParity.mismatchCount, 0);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});

test("(g) live proxy parity catches CSP stripping 'wasm-unsafe-eval' and wrong WASM MIME on index.html and terminal assets", async () => {
  const { repoDir } = createFixtureRepo();
  const webRoot = path.join(repoDir, "src/assistant/web_assets");
  writeRel(repoDir, "src/assistant/web_assets/terminal/ghostty-vt.wasm", "\x00asm\x01\x00\x00\x00");
  writeRel(
    repoDir,
    "src/assistant/web_assets/terminal/terminal-panel.js",
    "export const ok = 1;\n"
  );

  assert.equal(
    cspAllowsWasm(
      "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; frame-ancestors 'none'"
    ),
    true
  );
  assert.equal(
    cspAllowsWasm("default-src 'self'; script-src 'self'; frame-ancestors 'none'"),
    false
  );
  assert.equal(
    cspAllowsWasm("default-src 'self'; script-src 'self' 'unsafe-eval'; frame-ancestors 'none'"),
    false
  );

  let mode = "strip_csp";
  const server = http.createServer((req, res) => {
    const reqPath = (req.url || "/").split("?")[0];
    const relAsset = reqPath === "/" ? "index.html" : reqPath.replace(/^\/+/, "");
    const diskPath = path.join(webRoot, relAsset);
    if (!fs.existsSync(diskPath)) {
      res.writeHead(404);
      res.end("not found");
      return;
    }
    const csp =
      mode === "strip_csp"
        ? "default-src 'self'; script-src 'self'; style-src 'self'; frame-ancestors 'none'"
        : "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; frame-ancestors 'none'";
    const ct = relAsset.endsWith(".wasm")
      ? mode === "bad_mime"
        ? "application/octet-stream"
        : "application/wasm"
      : relAsset.endsWith(".html")
        ? "text/html; charset=utf-8"
        : "application/javascript; charset=utf-8";
    res.writeHead(200, {
      "Content-Type": ct,
      "Content-Security-Policy": csp,
      "X-Simplex-Hot-Reload": "1",
    });
    res.end(fs.readFileSync(diskPath));
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const liveUrl = `http://127.0.0.1:${server.address().port}`;
  const assets = ["index.html", "terminal/ghostty-vt.wasm", "terminal/terminal-panel.js"];

  try {
    // 1. Proxy stripping 'wasm-unsafe-eval' MUST fail
    const stripped = await auditLiveProxyParity(liveUrl, repoDir, assets);
    assert.equal(stripped.passed, false);
    assert.ok(
      stripped.mismatches.some(
        (m) => m.asset === "index.html" && m.reason === "csp_missing_wasm_unsafe_eval"
      )
    );
    assert.ok(
      stripped.mismatches.some(
        (m) => m.asset === "terminal/ghostty-vt.wasm" && m.reason === "csp_missing_wasm_unsafe_eval"
      )
    );

    // 2. Proxy serving .wasm with non-application/wasm MIME MUST fail
    mode = "bad_mime";
    const badMime = await auditLiveProxyParity(liveUrl, repoDir, assets);
    assert.equal(badMime.passed, false);
    assert.ok(
      badMime.mismatches.some(
        (m) => m.asset === "terminal/ghostty-vt.wasm" && m.reason === "wasm_mime_mismatch"
      )
    );

    // 3. Healthy proxy preserving 'wasm-unsafe-eval' and application/wasm PASSES
    mode = "healthy";
    const healthy = await auditLiveProxyParity(liveUrl, repoDir, assets);
    assert.equal(healthy.passed, true, JSON.stringify(healthy.mismatches, null, 2));
    assert.equal(healthy.mismatchCount, 0);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(repoDir, { recursive: true, force: true });
  }
});
