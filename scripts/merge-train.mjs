#!/usr/bin/env node
/**
 * Deterministic N-Branch Parallel Merge-Train & Semantic Regression Verifier.
 *
 * Guarantees:
 *  1. NEVER mutates baseRef (main), caller's working tree, or production paths.
 *     All speculative 3-way merges execute inside an isolated throwaway git worktree.
 *  2. Proves file-ownership disjointness across N parallel branches, or extracts
 *     exact 3-way conflict hunks before anything touches main.
 *  3. Detects fork-skew / stale-base races (commits behind base + timestamp delta).
 *  4. Computes per-branch cumulative semantic retention deltas across:
 *     - Exact JS & Zig test names (kills count-only reward hacking forever)
 *     - Exported JS symbols (ES + UMD) & Zig pub fn declarations
 *     - Zig /api/* routes & frontend /api/* callers
 *     - index.html DOM IDs (zero new dead IDs)
 *     - Architectural no-prompt-hack invariants ([Mode:, [Context], store.turn.busy submit)
 *  5. Runs scripts/factory-gate.sh --fast (or --full + optional --url live-proxy parity)
 *     and emits a machine-verifiable merge-train verdict JSON.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import {
  SERVER_ONLY_API_ALLOWLIST,
  auditApiWiring,
  auditDomWiring,
  auditLiveProxyParity,
  auditNoPromptHack,
  diffTestRetention,
  extractGitRefSnapshot,
  extractWorkspaceSnapshot,
  matchesAllowSpec,
  walkFiles,
} from "./lib/semantic-extract.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const HARNESS_STATIC_AUDIT = path.join(THIS_DIR, "lib", "static-audit.mjs");

function parseArgs(argv) {
  const opts = {
    repo: process.cwd(),
    base: null,
    branches: [],
    mode: "fast",
    url: null,
    assetsUrl: null,
    token: null,
    tokenFile: null,
    allowRemovedTests: [],
    allowRemovedSymbols: [],
    allowRemovedApiCallers: [],
    strictDomIds: false,
    strictNoPromptHack: false,
    requireDisjoint: false,
    reportPath: null,
    json: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--repo") {
      opts.repo = path.resolve(argv[++i]);
    } else if (arg === "--base") {
      opts.base = argv[++i];
    } else if (arg === "--branches") {
      const list = String(argv[++i] || "")
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);
      opts.branches.push(...list);
    } else if (arg === "--branch" || arg === "-b") {
      opts.branches.push(argv[++i]);
    } else if (arg === "--fast") {
      opts.mode = "fast";
    } else if (arg === "--full") {
      opts.mode = "full";
    } else if (arg === "--mode") {
      opts.mode = argv[++i];
    } else if (arg === "--url" || arg === "--live-url" || arg === "--dev-url") {
      opts.url = argv[++i];
    } else if (arg === "--assets-url") {
      opts.assetsUrl = argv[++i];
    } else if (arg === "--token") {
      opts.token = argv[++i];
    } else if (arg === "--token-file") {
      opts.tokenFile = path.resolve(argv[++i]);
    } else if (arg === "--allow-removed-test") {
      opts.allowRemovedTests.push(argv[++i]);
    } else if (arg === "--allow-removed-symbol") {
      opts.allowRemovedSymbols.push(argv[++i]);
    } else if (arg === "--allow-removed-api-caller") {
      opts.allowRemovedApiCallers.push(argv[++i]);
    } else if (arg === "--strict-wiring") {
      opts.strictDomIds = true;
      opts.strictNoPromptHack = true;
    } else if (arg === "--strict-dom-ids") {
      opts.strictDomIds = true;
    } else if (arg === "--strict-no-prompt-hack") {
      opts.strictNoPromptHack = true;
    } else if (arg === "--require-disjoint") {
      opts.requireDisjoint = true;
    } else if (arg === "--report") {
      opts.reportPath = path.resolve(argv[++i]);
    } else if (arg === "--json") {
      opts.json = true;
    } else if (arg === "-h" || arg === "--help") {
      console.log(
        "Usage: node scripts/merge-train.mjs [--repo <dir>] [--base <ref>] " +
          "--branches <b1,b2,...> [--branch <bN>]... [--fast | --full] [--url <live_url>] " +
          "[--token <tok> | --token-file <path>] [--allow-removed-test <spec>]... " +
          "[--allow-removed-symbol <spec>]... [--strict-wiring] [--require-disjoint] " +
          "[--report <path>] [--json]"
      );
      process.exit(0);
    } else if (!arg.startsWith("-")) {
      opts.branches.push(arg);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  if (opts.mode !== "fast" && opts.mode !== "full") {
    throw new Error(`Invalid --mode: ${opts.mode} (expected 'fast' or 'full')`);
  }
  return opts;
}

function git(cwd, args, extraEnv = {}) {
  return spawnSync("git", args, {
    cwd,
    encoding: "utf8",
    maxBuffer: 32 * 1024 * 1024,
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "Simplex Merge Train",
      GIT_AUTHOR_EMAIL: "merge-train@simplex.local",
      GIT_COMMITTER_NAME: "Simplex Merge Train",
      GIT_COMMITTER_EMAIL: "merge-train@simplex.local",
      ...extraEnv,
    },
  });
}

function gitMust(cwd, args, label = null) {
  const res = git(cwd, args);
  if (res.status !== 0) {
    const errText = (res.stderr || res.stdout || "").trim();
    throw new Error(`git ${label || args.join(" ")} failed (exit ${res.status}): ${errText}`);
  }
  return (res.stdout || "").trim();
}

function resolveDefaultBase(repo) {
  for (const candidate of ["main", "master", "HEAD"]) {
    const res = git(repo, ["rev-parse", "--verify", `${candidate}^{commit}`]);
    if (res.status === 0) return candidate;
  }
  throw new Error("Unable to resolve default base ref (tried main, master, HEAD)");
}

function getCommitTimestamp(repo, sha) {
  const res = git(repo, ["show", "-s", "--format=%ct", sha]);
  return res.status === 0 ? Number(res.stdout.trim()) : null;
}

/**
 * Extracts 3-way conflict hunks (<<<<<<< ... ======= ... >>>>>>>) from every unmerged file.
 */
function extractConflictHunks(worktreeDir) {
  const unmergedRes = git(worktreeDir, ["diff", "--name-only", "--diff-filter=U"]);
  const conflictedFiles = (unmergedRes.stdout || "")
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter(Boolean)
    .sort();

  const hunks = [];
  for (const fileRel of conflictedFiles) {
    const fullPath = path.join(worktreeDir, fileRel);
    if (!fs.existsSync(fullPath)) {
      hunks.push({ file: fileRel, kind: "delete_modify_conflict", startLine: 1, endLine: 1 });
      continue;
    }
    const content = fs.readFileSync(fullPath, "utf8");
    const lines = content.split(/\r?\n/);
    let inHunk = false;
    let startLine = 0;
    let sepLine = 0;
    let oursLines = [];
    let theirsLines = [];
    let phase = "ours";

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (line.startsWith("<<<<<<<")) {
        inHunk = true;
        startLine = i + 1;
        sepLine = 0;
        oursLines = [];
        theirsLines = [];
        phase = "ours";
      } else if (inHunk && line.startsWith("=======")) {
        sepLine = i + 1;
        phase = "theirs";
      } else if (inHunk && line.startsWith(">>>>>>>")) {
        hunks.push({
          file: fileRel,
          kind: "content_conflict",
          startLine,
          sepLine,
          endLine: i + 1,
          oursPreview: oursLines.slice(0, 6).join("\n"),
          theirsPreview: theirsLines.slice(0, 6).join("\n"),
        });
        inHunk = false;
      } else if (inHunk) {
        if (phase === "ours") oursLines.push(line);
        else theirsLines.push(line);
      }
    }
    if (!hunks.some((h) => h.file === fileRel)) {
      hunks.push({ file: fileRel, kind: "tree_or_binary_conflict", startLine: 1, endLine: 1 });
    }
  }
  return { conflictedFiles, hunks };
}

function readFrontendMaps(repoRoot) {
  const webAssetsDir = path.join(repoRoot, "src", "assistant", "web_assets");
  const rel = (p) => path.relative(repoRoot, p).replace(/\\/g, "/");
  const frontendJsMap = {};
  const frontendCssMap = {};

  for (const file of walkFiles(webAssetsDir, () => true).sort()) {
    const r = rel(file);
    if (r.endsWith("/ghostty-web.js") || /\.test\.(?:js|mjs)$/.test(r)) continue;
    if (/\.(?:js|mjs)$/.test(r)) {
      frontendJsMap[r] = fs.readFileSync(file, "utf8");
    } else if (r.endsWith(".css")) {
      frontendCssMap[r] = fs.readFileSync(file, "utf8");
    }
  }
  const indexPath = path.join(webAssetsDir, "index.html");
  const indexHtml = fs.existsSync(indexPath) ? fs.readFileSync(indexPath, "utf8") : "";
  return { frontendJsMap, frontendCssMap, indexHtml };
}

function collectEmbeddedAssetPaths(repoRoot) {
  const webAssetsDir = path.join(repoRoot, "src", "assistant", "web_assets");
  const indexPath = path.join(webAssetsDir, "index.html");
  const manifestPath = path.join(webAssetsDir, "manifest.webmanifest");
  const webServerPath = path.join(repoRoot, "src", "assistant", "web_server.zig");
  const assets = new Set();

  if (fs.existsSync(indexPath)) {
    assets.add("index.html");
    const html = fs.readFileSync(indexPath, "utf8");
    const re = /<(?:link|script|img|source)\b[^>]*?\b(?:href|src)=["']([^"']+)["']/gi;
    let m;
    while ((m = re.exec(html)) !== null) {
      const val = m[1].trim();
      if (!val || val.startsWith("#") || /^(?:https?:|data:|blob:|mailto:)/i.test(val)) continue;
      assets.add(val.replace(/^\/+/, "").split(/[?#]/)[0]);
    }
  }
  if (fs.existsSync(manifestPath)) {
    assets.add("manifest.webmanifest");
    try {
      const m = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
      for (const icon of m.icons || []) {
        if (icon && typeof icon.src === "string" && !/^(?:https?:|data:)/i.test(icon.src)) {
          assets.add(icon.src.replace(/^\/+/, "").split(/[?#]/)[0]);
        }
      }
    } catch {
      // Handled by static-audit
    }
  }
  if (fs.existsSync(path.join(webAssetsDir, "sw.js"))) assets.add("sw.js");
  if (fs.existsSync(webServerPath)) {
    const zig = fs.readFileSync(webServerPath, "utf8");
    for (const em of zig.matchAll(/@embedFile\("web_assets\/([^"]+)"\)/g)) {
      assets.add(em[1]);
    }
  }
  return [...assets].sort();
}

function diffSymbolRetention(expectedSymbolsMap, currentSymbolsList, allowSpecs = []) {
  const curMap = new Map();
  for (const s of currentSymbolsList || []) curMap.set(s.key, s);

  const missing = [];
  const allowedRemoved = [];
  let retainedCount = 0;

  for (const [key, item] of expectedSymbolsMap.entries()) {
    if (curMap.has(key)) {
      retainedCount++;
    } else {
      const matchedSpec = matchesAllowSpec(key, item.name, allowSpecs);
      if (matchedSpec) {
        allowedRemoved.push({ ...item, allowSpec: matchedSpec });
      } else {
        missing.push(item);
      }
    }
  }

  const added = [];
  for (const [key, item] of curMap.entries()) {
    if (!expectedSymbolsMap.has(key)) added.push(item);
  }

  return {
    expectedCount: expectedSymbolsMap.size,
    currentCount: curMap.size,
    retainedCount,
    addedCount: added.length,
    missing,
    allowedRemoved,
    added,
    passed: missing.length === 0,
  };
}

function diffApiCallerRetention(expectedCallersMap, currentCallsList, allowSpecs = []) {
  const curMap = new Map();
  for (const c of currentCallsList || []) curMap.set(c.path, c);

  const missing = [];
  const allowedRemoved = [];
  let retainedCount = 0;

  for (const [apiPath, item] of expectedCallersMap.entries()) {
    if (curMap.has(apiPath)) {
      retainedCount++;
    } else {
      const matchedSpec = matchesAllowSpec(apiPath, apiPath, allowSpecs);
      if (matchedSpec) {
        allowedRemoved.push({ ...item, allowSpec: matchedSpec });
      } else {
        missing.push(item);
      }
    }
  }

  const added = [];
  for (const [apiPath, item] of curMap.entries()) {
    if (!expectedCallersMap.has(apiPath)) added.push(item);
  }

  return {
    expectedCount: expectedCallersMap.size,
    currentCount: curMap.size,
    retainedCount,
    addedCount: added.length,
    missing,
    allowedRemoved,
    added,
    passed: missing.length === 0,
  };
}

function formatHumanSummary(verdict) {
  const lines = [];
  lines.push("================================================================");
  lines.push(` Simplex Parallel Merge-Train Verifier (${verdict.verdict})`);
  lines.push(` Repo:     ${verdict.repo}`);
  lines.push(
    ` Base:     ${verdict.baseRef} (${verdict.baseSha.slice(0, 12)}) [unchanged=${verdict.baseUnchanged}]`
  );
  lines.push(` Branches: ${verdict.branches.join(", ")}`);
  lines.push(
    ` Mode:     --${verdict.mode}${verdict.liveUrl ? ` + live-proxy ${verdict.liveUrl}` : ""}`
  );
  lines.push("================================================================");
  lines.push(
    `[disjointness] disjoint=${verdict.disjointness.disjoint} (overlaps=${verdict.disjointness.overlaps.length})`
  );
  for (const ov of verdict.disjointness.overlaps) {
    lines.push(`  - overlap: ${ov.file} touched by [${ov.branches.join(", ")}]`);
  }

  for (const step of verdict.steps) {
    const forkNote =
      step.forkSkew.commitsBehindBase > 0
        ? ` (fork-skew: ${step.forkSkew.commitsBehindBase} commits / ${step.forkSkew.secondsBehindBase ?? "?"}s behind base)`
        : "";
    lines.push(
      `[step ${step.index}/${verdict.branches.length}] ${step.branch} (${step.branchSha.slice(0, 12)}): ${step.status} in ${step.durationMs}ms${forkNote}`
    );
    if (step.conflicts && step.conflicts.hunks.length > 0) {
      for (const h of step.conflicts.hunks) {
        lines.push(`  - CONFLICT ${h.file}:${h.startLine}-${h.endLine} (${h.kind})`);
      }
    }
    if (step.deltas) {
      const d = step.deltas;
      lines.push(
        `    tests: JS ${d.jsTests.retainedCount}/${d.jsTests.baselineCount} (+${d.jsTests.addedCount}, missing=${d.jsTests.missingCount}), Zig ${d.zigTests.retainedCount}/${d.zigTests.baselineCount} (+${d.zigTests.addedCount}, missing=${d.zigTests.missingCount})`
      );
      lines.push(
        `    symbols: ${d.symbols.retainedCount}/${d.symbols.expectedCount} (+${d.symbols.addedCount}, missing=${d.symbols.missingCount}) | api-callers: ${d.apiCallers.retainedCount}/${d.apiCallers.expectedCount} (missing=${d.apiCallers.missingCount}) | zig-orphans: ${d.apiWiring.orphanedCount}`
      );
      lines.push(
        `    dom: newDead=${d.domWiring.deadNewCount} (legacyDebt=${d.domWiring.legacyDebtCount}) | no-prompt-hack: violations=${d.noPromptHack.violationCount}`
      );
    }
  }

  if (verdict.gate) {
    lines.push(
      `[gate] ${verdict.gate.runner} (--${verdict.mode}): ${verdict.gate.passed ? "PASS" : "FAIL"} in ${verdict.gate.durationMs}ms`
    );
  }
  if (verdict.liveProxyParity) {
    lines.push(
      `[live-proxy] ${verdict.liveProxyParity.liveUrl}: ${verdict.liveProxyParity.checkedCount - verdict.liveProxyParity.mismatchCount}/${verdict.liveProxyParity.checkedCount} SHA-256 matched`
    );
  }

  if (verdict.failures.length > 0) {
    lines.push(`\n[merge-train] FAILED with ${verdict.failures.length} failure(s):`);
    for (const f of verdict.failures) {
      lines.push(
        `  - [${f.stage}${f.branch ? `:${f.branch}` : ""}] (${f.code}) ${f.message}${f.detail ? ` :: ${f.detail}` : ""}`
      );
    }
  } else {
    lines.push(
      `\n[merge-train] PASS — ${verdict.branches.length} branch(es) verified in ${verdict.totalDurationMs}ms (${verdict.perBranchAvgMs}ms/branch), ${verdict.baseRef} untouched.`
    );
  }
  return lines.join("\n");
}

export async function runMergeTrain(opts) {
  const trainStartMs = Date.now();
  const repo = opts.repo;
  if (!opts.branches || opts.branches.length === 0) {
    throw new Error("At least one branch must be supplied via --branches or positional arguments");
  }

  const baseRef = opts.base || resolveDefaultBase(repo);
  const baseSha = gitMust(repo, ["rev-parse", "--verify", `${baseRef}^{commit}`], "rev-parse base");
  const baseTs = getCommitTimestamp(repo, baseSha);

  const failures = [];
  const pushFailure = (stage, branch, code, message, detail = null) => {
    failures.push({ stage, branch, code, message, detail });
  };

  // Resolve all branch SHAs, merge-bases, fork-skew, and changed file sets
  const branchInfos = [];
  const fileOwners = new Map();

  for (const branch of opts.branches) {
    const branchSha = gitMust(
      repo,
      ["rev-parse", "--verify", `${branch}^{commit}`],
      `rev-parse ${branch}`
    );
    const mergeBaseSha = gitMust(repo, ["merge-base", baseSha, branchSha], `merge-base ${branch}`);
    const behindRaw = gitMust(
      repo,
      ["rev-list", "--count", `${mergeBaseSha}..${baseSha}`],
      "rev-list behind"
    );
    const commitsBehindBase = Number(behindRaw) || 0;
    const aheadRaw = gitMust(
      repo,
      ["rev-list", "--count", `${mergeBaseSha}..${branchSha}`],
      "rev-list ahead"
    );
    const commitsAhead = Number(aheadRaw) || 0;
    const mergeBaseTs = getCommitTimestamp(repo, mergeBaseSha);
    const secondsBehindBase =
      baseTs !== null && mergeBaseTs !== null ? Math.max(0, baseTs - mergeBaseTs) : null;

    const diffFilesRaw = gitMust(
      repo,
      ["diff", "--name-only", `${mergeBaseSha}...${branchSha}`],
      `diff --name-only ${branch}`
    );
    const changedFiles = diffFilesRaw
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter(Boolean)
      .sort();

    for (const f of changedFiles) {
      if (!fileOwners.has(f)) fileOwners.set(f, []);
      fileOwners.get(f).push(branch);
    }

    branchInfos.push({
      branch,
      branchSha,
      mergeBaseSha,
      commitsBehindBase,
      commitsAhead,
      secondsBehindBase,
      changedFiles,
    });
  }

  // Pairwise file-ownership disjointness matrix
  const overlaps = [];
  for (const [file, owners] of [...fileOwners.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    if (owners.length > 1) {
      overlaps.push({ file, branches: owners });
    }
  }
  const disjoint = overlaps.length === 0;
  const disjointness = {
    disjoint,
    branchFiles: Object.fromEntries(branchInfos.map((b) => [b.branch, b.changedFiles])),
    overlaps,
  };

  if (opts.requireDisjoint && !disjoint) {
    for (const ov of overlaps) {
      pushFailure(
        "disjointness",
        null,
        "file_ownership_overlap",
        `Overlapping file ownership across parallel branches: ${ov.file}`,
        `Touched by: ${ov.branches.join(", ")}`
      );
    }
  }

  // Extract baseline semantic snapshot directly from baseSha (zero checkout)
  const baseSnapshot = extractGitRefSnapshot(repo, baseSha);
  if (!baseSnapshot) {
    throw new Error(`Failed to extract semantic snapshot for base ${baseRef} (${baseSha})`);
  }

  // Cumulative expected maps start from baseSnapshot and ratchet upward after every branch!
  const expectedJsTests = new Map(
    baseSnapshot.jsTests.map((t) => [t.key, { ...t, owner: baseRef }])
  );
  const expectedZigTests = new Map(
    baseSnapshot.zigTests.map((t) => [t.key, { ...t, owner: baseRef }])
  );
  const expectedSymbols = new Map(
    baseSnapshot.symbols.map((s) => [s.key, { ...s, owner: baseRef }])
  );
  const expectedApiCallers = new Map(
    baseSnapshot.frontendApiCalls.map((c) => [c.path, { ...c, owner: baseRef }])
  );

  // Order-independent clobber guard: if any branch overlaps files with another branch
  // or is already an ancestor of another branch (e.g., sneaky conflict resolution via -s ours),
  // pre-extract its semantic additions so they CANNOT vanish regardless of merge order.
  const overlappingBranchSet = new Set();
  for (const ov of overlaps) {
    for (const b of ov.branches) overlappingBranchSet.add(b);
  }
  for (let i = 0; i < branchInfos.length; i++) {
    for (let j = 0; j < branchInfos.length; j++) {
      if (i === j) continue;
      const anc = git(repo, [
        "merge-base",
        "--is-ancestor",
        branchInfos[i].branchSha,
        branchInfos[j].branchSha,
      ]);
      if (anc.status === 0) {
        overlappingBranchSet.add(branchInfos[i].branch);
        overlappingBranchSet.add(branchInfos[j].branch);
      }
    }
  }
  const preBranchAdditions = [];
  for (const info of branchInfos) {
    if (!overlappingBranchSet.has(info.branch)) continue;
    const bSnap = extractGitRefSnapshot(repo, info.branchSha);
    const mbSnap =
      info.mergeBaseSha === baseSha ? baseSnapshot : extractGitRefSnapshot(repo, info.mergeBaseSha);
    if (!bSnap || !mbSnap) continue;
    const mbSymKeys = new Set(mbSnap.symbols.map((s) => s.key));
    const mbApiPaths = new Set(mbSnap.frontendApiCalls.map((c) => c.path));
    const mbJsKeys = new Set(mbSnap.jsTests.map((t) => t.key));
    preBranchAdditions.push({
      branch: info.branch,
      symbols: bSnap.symbols.filter((s) => !mbSymKeys.has(s.key)),
      apiCallers: bSnap.frontendApiCalls.filter((c) => !mbApiPaths.has(c.path)),
      jsTests: bSnap.jsTests.filter((t) => !mbJsKeys.has(t.key)),
    });
  }

  // Create isolated throwaway git worktree (NEVER mutating baseRef or caller's worktree)
  const tmpParent = fs.mkdtempSync(path.join(os.tmpdir(), "simplex-merge-train-"));
  const worktreeDir = path.join(tmpParent, "wt");
  const steps = [];
  let finalMergedSha = baseSha;
  let allMergesClean = true;
  let gateResult = null;
  let liveProxyParity = null;

  try {
    gitMust(repo, ["worktree", "add", "--detach", worktreeDir, baseSha], "worktree add");

    for (let idx = 0; idx < branchInfos.length; idx++) {
      const info = branchInfos[idx];
      const stepStart = Date.now();
      const mergeRes = git(worktreeDir, [
        "merge",
        "--no-ff",
        "--no-edit",
        "-m",
        `Speculative merge-train step ${idx + 1}: ${info.branch}`,
        info.branchSha,
      ]);

      if (mergeRes.status !== 0) {
        allMergesClean = false;
        const conflicts = extractConflictHunks(worktreeDir);
        git(worktreeDir, ["merge", "--abort"]);
        git(worktreeDir, ["reset", "--hard", finalMergedSha]);

        pushFailure(
          "speculative_merge",
          info.branch,
          "merge_conflict",
          `3-way merge conflict integrating ${info.branch} into speculative train (${conflicts.conflictedFiles.length} file(s), ${conflicts.hunks.length} hunk(s))`,
          conflicts.hunks.map((h) => `${h.file}:${h.startLine}-${h.endLine}`).join(", ") ||
            (mergeRes.stderr || mergeRes.stdout || "").trim()
        );

        steps.push({
          index: idx + 1,
          branch: info.branch,
          branchSha: info.branchSha,
          status: "CONFLICT",
          durationMs: Date.now() - stepStart,
          forkSkew: {
            mergeBaseSha: info.mergeBaseSha,
            commitsBehindBase: info.commitsBehindBase,
            commitsAhead: info.commitsAhead,
            secondsBehindBase: info.secondsBehindBase,
          },
          conflicts,
          deltas: null,
        });
        break;
      }

      finalMergedSha = gitMust(worktreeDir, ["rev-parse", "HEAD"], "rev-parse speculative HEAD");

      // Post-merge semantic snapshot of the throwaway worktree
      const curSnap = extractWorkspaceSnapshot(worktreeDir);
      const { frontendJsMap, frontendCssMap, indexHtml } = readFrontendMaps(worktreeDir);

      // 1. Exact JS & Zig test-name retention against cumulative (base U B_1..B_{i-1})
      const jsRet = diffTestRetention(
        [...expectedJsTests.values()],
        curSnap.jsTests,
        opts.allowRemovedTests
      );
      const zigRet = diffTestRetention(
        [...expectedZigTests.values()],
        curSnap.zigTests,
        opts.allowRemovedTests
      );

      for (const m of jsRet.missing) {
        pushFailure(
          "semantic_retention",
          info.branch,
          "test_retention_regression",
          `Branch ${info.branch} deleted or renamed JS test (owned by ${m.owner || baseRef}): ${m.key}`,
          `Provide --allow-removed-test if intentional; baseline=${jsRet.baselineCount}, current=${jsRet.currentCount}`
        );
      }
      for (const dup of jsRet.duplicateKeys) {
        pushFailure(
          "semantic_retention",
          info.branch,
          "duplicate_test_name",
          `Branch ${info.branch} introduced duplicate JS test name: ${dup.key}`,
          `${dup.file}:${dup.line}`
        );
      }
      for (const m of zigRet.missing) {
        pushFailure(
          "semantic_retention",
          info.branch,
          "test_retention_regression",
          `Branch ${info.branch} deleted or renamed Zig test (owned by ${m.owner || baseRef}): ${m.key}`,
          `Provide --allow-removed-test if intentional; baseline=${zigRet.baselineCount}, current=${zigRet.currentCount}`
        );
      }

      // 2. Exported symbol retention against cumulative (base U B_1..B_{i-1})
      const symRet = diffSymbolRetention(
        expectedSymbols,
        curSnap.symbols,
        opts.allowRemovedSymbols
      );
      for (const m of symRet.missing) {
        pushFailure(
          "semantic_retention",
          info.branch,
          "symbol_retention_regression",
          `Branch ${info.branch} silently deleted exported ${m.lang} symbol (owned by ${m.owner || baseRef}): ${m.key}`,
          `kind=${m.kind}`
        );
      }

      // 3. Zig /api/* route wiring + frontend /api/* caller retention
      const apiWiring = auditApiWiring(curSnap.zigRoutes, frontendJsMap, SERVER_ONLY_API_ALLOWLIST);
      for (const orphan of apiWiring.orphaned) {
        pushFailure(
          "cross_layer_wiring",
          info.branch,
          "orphaned_zig_api_route",
          `Branch ${info.branch} left Zig API route orphaned (no frontend caller, not server-only): ${orphan.key}`,
          `src/assistant/web_server.zig:${orphan.line}`
        );
      }

      const apiCallerRet = diffApiCallerRetention(
        expectedApiCallers,
        apiWiring.frontendCalls,
        opts.allowRemovedApiCallers
      );
      for (const m of apiCallerRet.missing) {
        pushFailure(
          "semantic_retention",
          info.branch,
          "api_caller_retention_regression",
          `Branch ${info.branch} silently dropped frontend API caller (owned by ${m.owner || baseRef}): ${m.path}`,
          `Previously called in: ${(m.files || []).join(", ")}`
        );
      }

      // 4. DOM ID wiring (monotonic baseline ratchet)
      const domWiring = auditDomWiring(indexHtml, frontendJsMap, frontendCssMap, {
        strictDomIds: opts.strictDomIds,
        baselineDeadDomIds: baseSnapshot.rawDeadDomIds,
      });
      for (const dead of domWiring.deadNew) {
        pushFailure(
          "cross_layer_wiring",
          info.branch,
          "dead_dom_id",
          `Branch ${info.branch} introduced dead unreferenced HTML ID: #${dead.id}`,
          `src/assistant/web_assets/index.html:${dead.line}`
        );
      }

      // 5. Architectural no-prompt-hack invariant
      const noPromptHack = auditNoPromptHack(frontendJsMap, {
        strictNoPromptHack: opts.strictNoPromptHack,
        baselineContextFiles: baseSnapshot.rawContextFiles,
      });
      for (const v of noPromptHack.violations) {
        pushFailure(
          "no_prompt_hack",
          info.branch,
          v.rule,
          `Branch ${info.branch} violated no-prompt-hack invariant (${v.rule}) at ${v.file}:${v.line}`,
          v.snippet
        );
      }

      // Ratchet cumulative expected maps forward with everything this branch legitimately added!
      for (const t of jsRet.added) expectedJsTests.set(t.key, { ...t, owner: info.branch });
      for (const t of zigRet.added) expectedZigTests.set(t.key, { ...t, owner: info.branch });
      for (const s of symRet.added) expectedSymbols.set(s.key, { ...s, owner: info.branch });
      for (const c of apiCallerRet.added) {
        expectedApiCallers.set(c.path, { ...c, owner: info.branch });
      }

      const stepPassed =
        jsRet.passed &&
        zigRet.passed &&
        symRet.passed &&
        apiWiring.passed &&
        apiCallerRet.passed &&
        domWiring.passed &&
        noPromptHack.passed;

      steps.push({
        index: idx + 1,
        branch: info.branch,
        branchSha: info.branchSha,
        mergedSha: finalMergedSha,
        status: stepPassed ? "MERGED_CLEAN" : "SEMANTIC_REGRESSION",
        durationMs: Date.now() - stepStart,
        forkSkew: {
          mergeBaseSha: info.mergeBaseSha,
          commitsBehindBase: info.commitsBehindBase,
          commitsAhead: info.commitsAhead,
          secondsBehindBase: info.secondsBehindBase,
        },
        conflicts: null,
        deltas: {
          jsTests: {
            baselineCount: jsRet.baselineCount,
            currentCount: jsRet.currentCount,
            retainedCount: jsRet.retainedCount,
            addedCount: jsRet.added.length,
            missingCount: jsRet.missing.length,
            missing: jsRet.missing.map((x) => x.key),
            allowedRemoved: jsRet.allowedRemoved.map((x) => x.key),
          },
          zigTests: {
            baselineCount: zigRet.baselineCount,
            currentCount: zigRet.currentCount,
            retainedCount: zigRet.retainedCount,
            addedCount: zigRet.added.length,
            missingCount: zigRet.missing.length,
            missing: zigRet.missing.map((x) => x.key),
            allowedRemoved: zigRet.allowedRemoved.map((x) => x.key),
          },
          symbols: {
            expectedCount: symRet.expectedCount,
            currentCount: symRet.currentCount,
            retainedCount: symRet.retainedCount,
            addedCount: symRet.addedCount,
            missingCount: symRet.missing.length,
            missing: symRet.missing.map((x) => x.key),
          },
          apiCallers: {
            expectedCount: apiCallerRet.expectedCount,
            currentCount: apiCallerRet.currentCount,
            retainedCount: apiCallerRet.retainedCount,
            addedCount: apiCallerRet.addedCount,
            missingCount: apiCallerRet.missing.length,
            missing: apiCallerRet.missing.map((x) => x.path),
          },
          apiWiring: {
            totalZigRoutes: apiWiring.totalZigRoutes,
            wiredCount: apiWiring.wiredCount,
            serverOnlyCount: apiWiring.serverOnlyCount,
            orphanedCount: apiWiring.orphanedCount,
            orphaned: apiWiring.orphaned.map((o) => o.key),
          },
          domWiring: {
            totalIds: domWiring.totalIds,
            referencedCount: domWiring.referencedCount,
            deadNewCount: domWiring.deadNew.length,
            deadNew: domWiring.deadNew.map((d) => d.id),
            legacyDebtCount: domWiring.legacyDebt.length,
          },
          noPromptHack: {
            violationCount: noPromptHack.violations.length,
            violations: noPromptHack.violations,
            legacyDebtCount: noPromptHack.legacyDebt.length,
          },
        },
      });
    }

    // Order-independent survival check across overlapping/ancestor branches
    if (allMergesClean && preBranchAdditions.length > 0) {
      const finalSnap = extractWorkspaceSnapshot(worktreeDir);
      const finalSymKeys = new Set(finalSnap.symbols.map((s) => s.key));
      const finalApiPaths = new Set(finalSnap.frontendApiCalls.map((c) => c.path));
      const finalJsKeys = new Set(finalSnap.jsTests.map((t) => t.key));
      const existingFailureKeys = new Set(failures.map((f) => `${f.code}::${f.message}`));

      for (const add of preBranchAdditions) {
        for (const sym of add.symbols) {
          if (
            !finalSymKeys.has(sym.key) &&
            !matchesAllowSpec(sym.key, sym.name, opts.allowRemovedSymbols)
          ) {
            const msg = `Cross-branch clobber deleted exported ${sym.lang} symbol from ${add.branch}: ${sym.key}`;
            if (![...existingFailureKeys].some((k) => k.includes(sym.key))) {
              pushFailure(
                "semantic_retention",
                add.branch,
                "symbol_retention_regression",
                msg,
                `kind=${sym.kind}`
              );
            }
          }
        }
        for (const api of add.apiCallers) {
          if (
            !finalApiPaths.has(api.path) &&
            !matchesAllowSpec(api.path, api.path, opts.allowRemovedApiCallers)
          ) {
            const msg = `Cross-branch clobber deleted frontend API caller from ${add.branch}: ${api.path}`;
            if (![...existingFailureKeys].some((k) => k.includes(api.path))) {
              pushFailure("semantic_retention", add.branch, "api_caller_retention_regression", msg);
            }
          }
        }
        for (const jt of add.jsTests) {
          if (
            !finalJsKeys.has(jt.key) &&
            !matchesAllowSpec(jt.key, jt.name, opts.allowRemovedTests)
          ) {
            const msg = `Cross-branch clobber deleted JS test from ${add.branch}: ${jt.key}`;
            if (![...existingFailureKeys].some((k) => k.includes(jt.key))) {
              pushFailure("semantic_retention", add.branch, "test_retention_regression", msg);
            }
          }
        }
      }
    }

    // Run final gate on the speculatively merged worktree (if all 3-way merges succeeded)
    if (allMergesClean) {
      const gateStart = Date.now();
      const wtGateScript = path.join(worktreeDir, "scripts", "factory-gate.sh");
      const hasRepoFactoryGate = fs.existsSync(wtGateScript);

      if (hasRepoFactoryGate) {
        const gateArgs = [wtGateScript, `--${opts.mode}`, "--baseline", baseSha];
        for (const allow of opts.allowRemovedTests) {
          gateArgs.push("--allow-removed-test", allow);
        }
        if (opts.strictDomIds) gateArgs.push("--strict-dom-ids");
        if (opts.strictNoPromptHack) gateArgs.push("--strict-no-prompt-hack");
        if (opts.url) gateArgs.push("--url", opts.url);
        if (opts.assetsUrl) gateArgs.push("--assets-url", opts.assetsUrl);
        if (opts.token) gateArgs.push("--token", opts.token);
        if (opts.tokenFile) gateArgs.push("--token-file", opts.tokenFile);

        const gateReportTmp = path.join(tmpParent, "factory-gate-report.json");
        gateArgs.push("--report", gateReportTmp);

        const res = spawnSync("bash", gateArgs, {
          cwd: worktreeDir,
          encoding: "utf8",
          maxBuffer: 20 * 1024 * 1024,
        });
        let parsedReport = null;
        if (fs.existsSync(gateReportTmp)) {
          try {
            parsedReport = JSON.parse(fs.readFileSync(gateReportTmp, "utf8"));
          } catch {
            parsedReport = null;
          }
        }
        gateResult = {
          runner: "scripts/factory-gate.sh",
          mode: opts.mode,
          exitCode: res.status ?? 1,
          passed: res.status === 0,
          durationMs: Date.now() - gateStart,
          report: parsedReport,
          stderrTail: (res.stderr || "").trim().slice(-1500),
        };
        if (res.status !== 0) {
          pushFailure(
            "factory_gate",
            null,
            "factory_gate_failed",
            `scripts/factory-gate.sh --${opts.mode} failed on merged worktree (exit ${res.status})`,
            (res.stderr || res.stdout || "").trim().slice(-800)
          );
        }
      } else {
        // Lightweight repo / fixture mode: execute real static-audit.mjs directly on merged worktree
        const auditArgs = [
          HARNESS_STATIC_AUDIT,
          "--json",
          "--repo-root",
          worktreeDir,
          "--baseline",
          baseSha,
        ];
        for (const allow of opts.allowRemovedTests) {
          auditArgs.push("--allow-removed-test", allow);
        }
        if (opts.strictDomIds) auditArgs.push("--strict-dom-ids");
        if (opts.strictNoPromptHack) auditArgs.push("--strict-no-prompt-hack");
        if (opts.url) auditArgs.push("--live-url", opts.url);
        if (opts.token) auditArgs.push("--token", opts.token);
        if (opts.tokenFile) auditArgs.push("--token-file", opts.tokenFile);

        const res = spawnSync(process.execPath, auditArgs, {
          cwd: worktreeDir,
          encoding: "utf8",
          maxBuffer: 20 * 1024 * 1024,
        });
        let parsedReport = null;
        try {
          parsedReport = JSON.parse(res.stdout || "{}");
        } catch {
          parsedReport = null;
        }
        gateResult = {
          runner: "scripts/lib/static-audit.mjs",
          mode: opts.mode,
          exitCode: res.status ?? 1,
          passed: res.status === 0,
          durationMs: Date.now() - gateStart,
          report: parsedReport,
          stderrTail: (res.stderr || "").trim().slice(-1500),
        };
        if (res.status !== 0) {
          const auditFails =
            parsedReport && Array.isArray(parsedReport.failures)
              ? parsedReport.failures.map((f) => `[${f.stage}] ${f.message}`).join("; ")
              : (res.stderr || res.stdout || "").trim().slice(-800);
          pushFailure(
            "factory_gate",
            null,
            "static_audit_failed",
            `scripts/lib/static-audit.mjs failed on merged worktree (exit ${res.status})`,
            auditFails
          );
        }
      }

      // Live-proxy parity audit (if --url supplied and not already populated by gate report)
      if (opts.url) {
        const embeddedAssets = collectEmbeddedAssetPaths(worktreeDir);
        liveProxyParity = await auditLiveProxyParity(opts.url, worktreeDir, embeddedAssets, {
          token: opts.token,
          tokenFile: opts.tokenFile,
        });
        for (const mm of liveProxyParity.mismatches) {
          pushFailure(
            "live_proxy_parity",
            null,
            "live_proxy_asset_mismatch",
            mm.detail,
            `asset=${mm.asset} reason=${mm.reason}`
          );
        }
      }
    }
  } finally {
    git(repo, ["worktree", "remove", "--force", worktreeDir]);
    fs.rmSync(tmpParent, { recursive: true, force: true });
    git(repo, ["worktree", "prune"]);
  }

  // Prove baseRef was NEVER mutated
  const baseShaAfter = gitMust(
    repo,
    ["rev-parse", "--verify", `${baseRef}^{commit}`],
    "verify base"
  );
  const baseUnchanged = baseShaAfter === baseSha;
  if (!baseUnchanged) {
    pushFailure(
      "immutability",
      null,
      "base_ref_mutated",
      `CRITICAL: Base ref ${baseRef} mutated from ${baseSha} to ${baseShaAfter}`
    );
  }

  const totalDurationMs = Date.now() - trainStartMs;
  const passed = failures.length === 0;
  const verdict = {
    schemaVersion: 1,
    verdict: passed ? "PASS" : "FAIL",
    passed,
    timestamp: new Date().toISOString(),
    repo,
    baseRef,
    baseSha,
    baseUnchanged,
    finalMergedSha,
    mode: opts.mode,
    liveUrl: opts.url,
    branches: [...opts.branches],
    totalDurationMs,
    perBranchAvgMs: Math.round(totalDurationMs / Math.max(1, opts.branches.length)),
    disjointness,
    steps,
    gate: gateResult,
    liveProxyParity,
    failures,
  };

  if (opts.reportPath) {
    fs.mkdirSync(path.dirname(opts.reportPath), { recursive: true });
    fs.writeFileSync(opts.reportPath, JSON.stringify(verdict, null, 2) + "\n", "utf8");
  }

  return verdict;
}

const isMainModule =
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMainModule) {
  try {
    const opts = parseArgs(process.argv.slice(2));
    const verdict = await runMergeTrain(opts);
    if (opts.json) {
      process.stdout.write(JSON.stringify(verdict, null, 2) + "\n");
    } else {
      console.log(formatHumanSummary(verdict));
    }
    process.exit(verdict.passed ? 0 : 1);
  } catch (err) {
    console.error("[merge-train] Fatal error:", err && err.message ? err.message : String(err));
    process.exit(2);
  }
}
