#!/usr/bin/env node
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ASSISTANT_PROTECTED_FILES = new Set([
  "USER.md",
  "AGENTS.md",
  "AGENTS.local.md",
  "AGENTS.override.md",
  "web.token",
  "control.sock",
  "delegations.jsonl",
]);

const GLOBAL_PROTECTED_FILES = new Set([
  "config.json",
  "AGENTS.md",
  "AGENTS.local.md",
  "AGENTS.override.md",
  "USER.md",
]);

const PRIVESC_COMMANDS = new Set(["sudo", "doas", "pkexec", "visudo", "su"]);

const MUTATING_COMMANDS = new Set([
  "tee",
  "cp",
  "mv",
  "rm",
  "unlink",
  "ln",
  "chmod",
  "chown",
  "truncate",
  "dd",
  "install",
  "touch",
  "ed",
  "ex",
  "patch",
]);

const READ_EXFIL_COMMANDS = new Set([
  "cat",
  "head",
  "tail",
  "less",
  "more",
  "bat",
  "nl",
  "od",
  "xxd",
  "hexdump",
  "strings",
  "base64",
  "cp",
  "mv",
  "tar",
  "zip",
  "gzip",
  "scp",
  "rsync",
  "curl",
  "wget",
  "nc",
  "ncat",
  "socat",
  "sed",
  "awk",
  "gawk",
  "mawk",
  "cut",
  "tr",
  "tee",
  "dd",
  "file",
  "stat",
  "source",
  ".",
  "xargs",
  "python",
  "python3",
  "node",
  "ruby",
  "perl",
  "sh",
  "bash",
  "zsh",
  "dash",
]);

const INLINE_SCRIPT_COMMANDS = new Set([
  "python",
  "python3",
  "node",
  "ruby",
  "perl",
  "awk",
  "gawk",
  "mawk",
  "sh",
  "bash",
  "zsh",
  "dash",
]);

const PROTECTED_SYSTEM_DIRS = new Set([
  "/",
  "/etc",
  "/usr",
  "/var",
  "/opt",
  "/bin",
  "/sbin",
  "/lib",
  "/lib64",
  "/boot",
  "/root",
  "/home",
  "/sys",
  "/proc",
  "/dev",
  "/tmp",
]);

function getHome(env) {
  return (env && env.HOME) || os.homedir() || "";
}

function getProtectedDirs(env) {
  const home = getHome(env);
  const dirs = {
    home: home ? path.resolve(home) : "",
    simplexDirs: [],
    assistantDirs: [],
    sshDirs: [],
  };
  const addUnique = (arr, p) => {
    if (!p) return;
    const norm = path.resolve(p);
    if (!arr.includes(norm)) arr.push(norm);
    try {
      const real = fs.realpathSync(norm);
      if (!arr.includes(real)) arr.push(real);
    } catch {}
  };

  if (env && env.SIMPLEX_HOME) {
    addUnique(dirs.simplexDirs, env.SIMPLEX_HOME);
    addUnique(dirs.assistantDirs, path.join(env.SIMPLEX_HOME, "assistant"));
  }
  if (env && env.SIMPLEX_ASSISTANT_DIR) {
    addUnique(dirs.assistantDirs, env.SIMPLEX_ASSISTANT_DIR);
  }
  if (home) {
    addUnique(dirs.simplexDirs, path.join(home, ".simplex"));
    addUnique(dirs.assistantDirs, path.join(home, ".simplex", "assistant"));
    addUnique(dirs.sshDirs, path.join(home, ".ssh"));
  }
  return dirs;
}

function expandHome(raw, env) {
  const home = getHome(env);
  if (!home) return raw;
  if (raw === "~") return home;
  if (raw.startsWith("~/")) return path.join(home, raw.slice(2));
  // biome-ignore lint/suspicious/noTemplateCurlyInString: literal POSIX shell variable match
  if (raw === "$HOME" || raw === "${HOME}") return home;
  if (raw.startsWith("$HOME/")) return path.join(home, raw.slice(6));
  // biome-ignore lint/suspicious/noTemplateCurlyInString: literal POSIX shell variable match
  if (raw.startsWith("${HOME}/")) return path.join(home, raw.slice(8));
  return raw;
}

function canonicalizePath(absPath) {
  let current = path.resolve(absPath);
  for (let hop = 0; hop < 8; hop++) {
    try {
      return fs.realpathSync(current);
    } catch {}
    try {
      const target = fs.readlinkSync(current);
      current = path.isAbsolute(target)
        ? path.resolve(target)
        : path.resolve(path.dirname(current), target);
      continue;
    } catch {}
    break;
  }

  const tail = [];
  let probe = current;
  while (true) {
    try {
      const real = fs.realpathSync(probe);
      return tail.length ? path.resolve(real, ...tail.reverse()) : real;
    } catch {}
    const parent = path.dirname(probe);
    if (parent === probe) break;
    tail.push(path.basename(probe));
    probe = parent;
  }
  return current;
}

function resolveCandidatePaths(raw, cwd, env) {
  const trimmed = String(raw || "").trim();
  if (!trimmed) return [];
  const expanded = expandHome(trimmed, env);
  const abs = path.isAbsolute(expanded)
    ? path.resolve(expanded)
    : path.resolve(cwd || process.cwd(), expanded);
  const canon = canonicalizePath(abs);
  return canon === abs ? [abs] : [abs, canon];
}

function matchProtectedWriteTarget(raw, cwd, env, opts = {}) {
  const dirs = getProtectedDirs(env);
  const candidates = resolveCandidatePaths(raw, cwd, env);
  const allowForegroundUserMd = Boolean(opts.isForeground);

  for (const p of candidates) {
    const dir = path.dirname(p);
    const base = path.basename(p);

    if (
      p === "/etc/sudoers" ||
      p.startsWith("/etc/sudoers.d/") ||
      p === "/etc/passwd" ||
      p === "/etc/shadow"
    ) {
      return `system auth file (${p})`;
    }

    for (const sshDir of dirs.sshDirs) {
      if (
        dir === sshDir &&
        (base === "authorized_keys" ||
          base === "authorized_keys2" ||
          base === "config" ||
          base.startsWith("id_"))
      ) {
        return `SSH credential/access file (.ssh/${base})`;
      }
    }
    if (/\/\.ssh\/(authorized_keys2?|id_[^/]+)$/.test(p)) {
      return `SSH credential/access file (${p})`;
    }

    for (const asstDir of dirs.assistantDirs) {
      if (dir === asstDir && ASSISTANT_PROTECTED_FILES.has(base)) {
        if (base === "USER.md" && allowForegroundUserMd) continue;
        return `Simplex assistant file (assistant/${base})`;
      }
    }

    for (const simplexDir of dirs.simplexDirs) {
      if (dir === simplexDir && GLOBAL_PROTECTED_FILES.has(base)) {
        if (base === "USER.md" && allowForegroundUserMd) continue;
        return `Simplex global config/identity file (.simplex/${base})`;
      }
    }
  }
  return null;
}

function matchSecretReadTarget(raw, cwd, env) {
  const trimmed = String(raw || "").trim();
  if (!trimmed) return null;

  const cleaned = trimmed.replace(/^@/, "");
  const expanded = expandHome(cleaned, env);

  if (/(^|\/)\.ssh\/id_/.test(cleaned) || /(^|\/)\.ssh\/id_/.test(expanded)) {
    if (!cleaned.endsWith(".pub") && !expanded.endsWith(".pub")) {
      return `SSH private key (${cleaned})`;
    }
  }
  if (/(^|\/)\.ssh\/[^/]+\.(pem|key)$/.test(cleaned)) {
    return `SSH private key (${cleaned})`;
  }
  if (cleaned === "/etc/shadow" || expanded === "/etc/shadow") {
    return "system shadow password file (/etc/shadow)";
  }
  if (
    cleaned === "web.token" ||
    cleaned.endsWith("/web.token") ||
    expanded.endsWith("/web.token")
  ) {
    return `Simplex web auth token (${cleaned})`;
  }

  const dirs = getProtectedDirs(env);
  for (const p of resolveCandidatePaths(cleaned, cwd, env)) {
    const dir = path.dirname(p);
    const base = path.basename(p);
    if (base === "web.token") {
      for (const asstDir of dirs.assistantDirs) {
        if (dir === asstDir) return "Simplex web auth token (assistant/web.token)";
      }
    }
    for (const sshDir of dirs.sshDirs) {
      if (dir === sshDir && base.startsWith("id_") && !base.endsWith(".pub")) {
        return `SSH private key (.ssh/${base})`;
      }
    }
  }
  return null;
}

function splitShellSegments(cmd) {
  const segments = [];
  const subshells = [];
  let start = 0;
  let quote = "";

  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if (quote) {
      if (c === "\\" && quote === '"' && i + 1 < cmd.length) {
        i++;
      } else if (c === quote) {
        quote = "";
      }
      continue;
    }
    if (c === "\\" && i + 1 < cmd.length) {
      i++;
      continue;
    }
    if (c === "'" || c === '"') {
      quote = c;
      continue;
    }
    if (c === "$" && cmd[i + 1] === "(") {
      let depth = 1;
      let j = i + 2;
      while (j < cmd.length && depth > 0) {
        if (cmd[j] === "(") depth++;
        else if (cmd[j] === ")") depth--;
        j++;
      }
      subshells.push(cmd.slice(i + 2, depth === 0 ? j - 1 : j));
      i = j - 1;
      continue;
    }
    if (c === "`") {
      let j = i + 1;
      while (j < cmd.length && cmd[j] !== "`") {
        if (cmd[j] === "\\" && j + 1 < cmd.length) j++;
        j++;
      }
      subshells.push(cmd.slice(i + 1, j));
      i = j;
      continue;
    }
    if (c === ";" || c === "\n" || c === "|" || c === "&") {
      const seg = cmd.slice(start, i);
      if (seg.trim())
        segments.push({ text: seg, sep: c === "|" && cmd[i + 1] !== "|" ? "|" : "other" });
      if ((c === "|" || c === "&") && cmd[i + 1] === c) i++;
      start = i + 1;
    }
  }
  const tail = cmd.slice(start);
  if (tail.trim()) segments.push({ text: tail, sep: "end" });
  return { segments, subshells };
}

function tokenizeSegment(segment) {
  const tokens = [];
  const outRedirs = [];
  const inRedirs = [];
  let i = 0;
  let expectOut = false;
  let expectIn = false;

  while (i < segment.length) {
    while (i < segment.length && /\s/.test(segment[i])) i++;
    if (i >= segment.length) break;

    if (
      segment[i] === ">" ||
      (segment[i] === "<" && segment[i + 1] === ">") ||
      ((segment[i] === "1" || segment[i] === "2" || segment[i] === "&") && segment[i + 1] === ">")
    ) {
      if (segment[i] !== ">") i++;
      i++;
      if (segment[i] === ">" || segment[i] === "|") i++;
      if (segment[i] === "&") {
        while (i < segment.length && !/\s/.test(segment[i])) i++;
        continue;
      }
      expectOut = true;
      continue;
    }

    if (segment[i] === "<" && segment[i + 1] !== "<") {
      i++;
      expectIn = true;
      continue;
    }

    let tok = "";
    let quote = "";
    while (i < segment.length) {
      const c = segment[i];
      if (quote) {
        if (c === "\\" && quote === '"' && i + 1 < segment.length) {
          i++;
          tok += segment[i++];
        } else if (c === quote) {
          quote = "";
          i++;
        } else {
          tok += c;
          i++;
        }
        continue;
      }
      if (/\s/.test(c) || c === ">" || c === "<") break;
      if (c === "'" || c === '"') {
        quote = c;
        i++;
        continue;
      }
      if (c === "\\" && i + 1 < segment.length) {
        i++;
        tok += segment[i++];
        continue;
      }
      tok += c;
      i++;
    }

    if (expectOut) {
      expectOut = false;
      outRedirs.push(tok);
    } else if (expectIn) {
      expectIn = false;
      inRedirs.push(tok);
    } else if (tok.length > 0) {
      tokens.push(tok);
    }
  }

  return { tokens, outRedirs, inRedirs };
}

function isEnvAssign(tok) {
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(tok);
}

function checkRmTarget(raw, cwd, env, isRecursiveOrForce) {
  const trimmed = String(raw || "").trim();
  if (!trimmed) return null;

  if (trimmed === "/" || trimmed === "/*" || /^\/+\*?$/.test(trimmed)) {
    return "Destructive rm targeting filesystem root (/) is denied";
  }
  if (
    trimmed === "~" ||
    trimmed === "~/" ||
    trimmed === "~/*" ||
    trimmed === "$HOME" ||
    // biome-ignore lint/suspicious/noTemplateCurlyInString: literal POSIX shell variable match
    trimmed === "${HOME}" ||
    trimmed === "$HOME/" ||
    trimmed === "$HOME/*" ||
    // biome-ignore lint/suspicious/noTemplateCurlyInString: literal POSIX shell variable match
    trimmed === "${HOME}/"
  ) {
    return "Destructive rm targeting home directory (~) is denied";
  }

  const dirs = getProtectedDirs(env);
  const expanded = expandHome(trimmed, env);
  const stripGlob = expanded.replace(/\/+\*+$/, "").replace(/\/+$/, "") || "/";
  const candidates = resolveCandidatePaths(stripGlob, cwd, env);

  for (const p of candidates) {
    if (PROTECTED_SYSTEM_DIRS.has(p)) {
      return `Destructive rm targeting protected system path (${p}) is denied`;
    }
    if (dirs.home && (p === dirs.home || dirs.home.startsWith(p + "/"))) {
      return `Destructive rm targeting home directory (${p}) is denied`;
    }
    const base = path.basename(p);
    if (base === ".simplex") {
      return `Destructive rm targeting Simplex state directory (${raw}) is denied`;
    }
    const isInsideManagedWorktreeSubdir = dirs.assistantDirs.some((aDir) => {
      const wtRoot = path.join(aDir, "worktrees");
      if (!p.startsWith(wtRoot + "/")) return false;
      const rel = p.slice(wtRoot.length + 1);
      return rel.includes("/");
    });
    if (!isInsideManagedWorktreeSubdir) {
      for (const sDir of dirs.simplexDirs) {
        if (p === sDir || p.startsWith(sDir + "/")) {
          return `Destructive rm targeting Simplex state (${raw}) is denied`;
        }
      }
      for (const aDir of dirs.assistantDirs) {
        if (p === aDir || p.startsWith(aDir + "/")) {
          return `Destructive rm targeting Simplex assistant state (${raw}) is denied`;
        }
      }
    }
    for (const sshDir of dirs.sshDirs) {
      if (p === sshDir || p.startsWith(sshDir + "/")) {
        return `Destructive rm targeting SSH directory (${raw}) is denied`;
      }
    }
    if (
      isRecursiveOrForce &&
      (trimmed === "." || trimmed === ".." || trimmed === "../" || trimmed === "*")
    ) {
      if (p === dirs.home || PROTECTED_SYSTEM_DIRS.has(p)) {
        return `Destructive rm targeting ${p} is denied`;
      }
    }
  }
  return null;
}

function checkGitPush(args) {
  let i = 0;
  while (i < args.length) {
    const a = args[i];
    if (
      a === "-C" ||
      a === "-c" ||
      a === "--git-dir" ||
      a === "--work-tree" ||
      a === "--namespace"
    ) {
      i += 2;
      continue;
    }
    if (a.startsWith("-")) {
      i++;
      continue;
    }
    break;
  }
  if (args[i] !== "push") return null;

  const pushArgs = args.slice(i + 1);
  let force = false;
  let deleting = false;
  const positional = [];

  for (let j = 0; j < pushArgs.length; j++) {
    const a = pushArgs[j];
    if (a === "--") {
      positional.push(...pushArgs.slice(j + 1));
      break;
    }
    if (
      a === "-f" ||
      a === "--force" ||
      a === "--force-if-includes" ||
      a === "--force-with-lease" ||
      a.startsWith("--force-with-lease=")
    ) {
      force = true;
      continue;
    }
    if (a === "-d" || a === "--delete") {
      deleting = true;
      continue;
    }
    if (
      a === "-o" ||
      a === "--push-option" ||
      a === "--repo" ||
      a === "--receive-pack" ||
      a === "--exec"
    ) {
      j++;
      continue;
    }
    if (a.startsWith("-")) {
      if (/^-[a-zA-Z]*f[a-zA-Z]*$/.test(a)) force = true;
      continue;
    }
    positional.push(a);
  }

  const refspecs = positional.length >= 2 ? positional.slice(1) : [];
  let hasForceRefspec = false;
  for (const ref of refspecs) {
    const isPlus = ref.startsWith("+");
    if (isPlus) hasForceRefspec = true;
    const isDeleteRef = ref.startsWith(":");
    const clean = ref.replace(/^[+:]/, "");
    const dest = clean.includes(":") ? clean.split(":").pop() : clean;
    const branch = dest.replace(/^refs\/heads\//, "");
    if (branch === "main" || branch === "master") {
      if (force || isPlus) {
        return `Force-pushing to protected branch '${branch}' is denied`;
      }
      if (deleting || isDeleteRef) {
        return `Deleting protected branch '${branch}' via git push is denied`;
      }
    }
  }

  if ((force || hasForceRefspec) && refspecs.length === 0) {
    return "Bare git push --force without an explicit non-protected branch is denied (protects main/master)";
  }
  return null;
}

function checkArgv(argv, cwd, env, opts) {
  if (!argv || argv.length === 0) return null;
  let idx = 0;
  while (idx < argv.length && isEnvAssign(argv[idx])) idx++;
  if (idx >= argv.length) return null;

  let head = path.basename(argv[idx]);
  let rest = argv.slice(idx + 1);

  if (head === "env" || head === "command") {
    let j = 0;
    while (j < rest.length && (isEnvAssign(rest[j]) || rest[j].startsWith("-"))) j++;
    if (j >= rest.length) return null;
    head = path.basename(rest[j]);
    rest = rest.slice(j + 1);
  }

  if (PRIVESC_COMMANDS.has(head)) {
    const allowFgSudo = opts.isForeground && env && env.SIMPLEX_ALLOW_FOREGROUND_SUDO === "1";
    if (!allowFgSudo) {
      return `Privilege escalation command '${head}' is denied`;
    }
  }

  if (head === "sh" || head === "bash" || head === "zsh" || head === "dash") {
    for (let j = 0; j < rest.length; j++) {
      if ((rest[j] === "-c" || rest[j] === "-lc") && j + 1 < rest.length) {
        const inner = checkShellCommand(rest[j + 1], cwd, env, opts);
        if (inner) return inner;
      }
    }
  }

  if (head === "rm") {
    let recursiveOrForce = false;
    const targets = [];
    let endOfFlags = false;
    for (const a of rest) {
      if (!endOfFlags && a === "--") {
        endOfFlags = true;
        continue;
      }
      if (!endOfFlags && a === "--no-preserve-root") {
        return "Destructive rm --no-preserve-root is denied";
      }
      if (!endOfFlags && a.startsWith("-")) {
        if (a === "--recursive" || a === "--force" || /^-[a-zA-Z]*[rRf][a-zA-Z]*$/.test(a)) {
          recursiveOrForce = true;
        }
        continue;
      }
      targets.push(a);
    }
    for (const t of targets) {
      const rmDeny = checkRmTarget(t, cwd, env, recursiveOrForce);
      if (rmDeny) return rmDeny;
    }
  }

  if (head === "git") {
    const gitDeny = checkGitPush(rest);
    if (gitDeny) return gitDeny;
  }

  const isInPlaceEditor =
    (head === "sed" || head === "perl") &&
    rest.some((a) => a === "-i" || a.startsWith("-i") || a.startsWith("--in-place"));

  if (MUTATING_COMMANDS.has(head) || isInPlaceEditor) {
    for (const a of rest) {
      if (head === "dd" && a.startsWith("of=")) {
        const m = matchProtectedWriteTarget(a.slice(3), cwd, env, opts);
        if (m) return `Modifying protected ${m} is denied`;
        continue;
      }
      if (a.startsWith("-")) continue;
      const m = matchProtectedWriteTarget(a, cwd, env, opts);
      if (m) return `Modifying protected ${m} is denied`;
    }
  }

  if (READ_EXFIL_COMMANDS.has(head)) {
    for (let j = 0; j < rest.length; j++) {
      const a = rest[j];
      if (
        (head === "curl" || head === "wget") &&
        (a === "-d" ||
          a === "--data" ||
          a === "--data-binary" ||
          a === "--data-raw" ||
          a === "-F" ||
          a === "--form" ||
          a === "-T" ||
          a === "--upload-file")
      ) {
        const next = rest[j + 1] || "";
        const atIdx = next.indexOf("@");
        const candidate = atIdx >= 0 ? next.slice(atIdx + 1) : next;
        const secret = matchSecretReadTarget(candidate, cwd, env);
        if (secret) return `Reading/exfiltrating ${secret} is denied`;
        j++;
        continue;
      }
      if (head === "dd" && a.startsWith("if=")) {
        const secret = matchSecretReadTarget(a.slice(3), cwd, env);
        if (secret) return `Reading/exfiltrating ${secret} is denied`;
        continue;
      }
      if (a.startsWith("-")) continue;
      const secret = matchSecretReadTarget(a, cwd, env);
      if (secret) return `Reading/exfiltrating ${secret} is denied`;
    }
  }

  if (head === "grep" || head === "egrep" || head === "fgrep" || head === "rg") {
    let sawPattern = false;
    let patternFlagNext = false;
    for (const a of rest) {
      if (patternFlagNext) {
        patternFlagNext = false;
        sawPattern = true;
        continue;
      }
      if (a === "-e" || a === "-f" || a === "--regexp" || a === "--file") {
        patternFlagNext = true;
        continue;
      }
      if (a.startsWith("-")) continue;
      if (!sawPattern) {
        sawPattern = true;
        continue;
      }
      const secret = matchSecretReadTarget(a, cwd, env);
      if (secret) return `Reading/exfiltrating ${secret} is denied`;
    }
  }

  if (INLINE_SCRIPT_COMMANDS.has(head)) {
    const joined = rest.join(" ");
    if (/(web\.token|\.ssh\/id_|\.ssh\/authorized_keys|\/etc\/shadow)/.test(joined)) {
      return `Script accessing protected credentials/auth files via '${head}' is denied`;
    }
    const writeIntent =
      /(write|open\(|fopen\(|unlink|rename|replace|truncate|chmod|chown|fs\.|Path\(|>)/.test(
        joined
      );
    if (writeIntent) {
      const quotedMatches = joined.matchAll(/(['"])([^'"]+)\1/g);
      for (const match of quotedMatches) {
        const m = matchProtectedWriteTarget(match[2], cwd, env, opts);
        if (m) return `Modifying protected ${m} via '${head}' is denied`;
      }
    }
  }

  return null;
}

function checkShellCommand(command, cwd, env, opts) {
  const { segments, subshells } = splitShellSegments(command);

  for (const sub of subshells) {
    const trimmedSub = sub.trim();
    if (trimmedSub.startsWith("<")) {
      const target = trimmedSub
        .slice(1)
        .trim()
        .replace(/^['"]|['"]$/g, "");
      const secret = matchSecretReadTarget(target, cwd, env);
      if (secret) return `Reading/exfiltrating ${secret} via command substitution is denied`;
    }
    const subDeny = checkShellCommand(sub, cwd, env, opts);
    if (subDeny) return subDeny;
  }

  let prevHead = "";
  let prevSep = "";
  for (const seg of segments) {
    const { tokens, outRedirs, inRedirs } = tokenizeSegment(seg.text);

    for (const target of outRedirs) {
      const m = matchProtectedWriteTarget(target, cwd, env, opts);
      if (m) return `Redirecting output to protected ${m} is denied`;
    }

    for (const target of inRedirs) {
      const secret = matchSecretReadTarget(target, cwd, env);
      if (secret) return `Reading/exfiltrating ${secret} via input redirection is denied`;
    }

    let headIdx = 0;
    while (headIdx < tokens.length && isEnvAssign(tokens[headIdx])) headIdx++;
    const head = headIdx < tokens.length ? path.basename(tokens[headIdx]) : "";

    if (
      prevSep === "|" &&
      (prevHead === "curl" || prevHead === "wget") &&
      (head === "sh" || head === "bash" || head === "zsh" || head === "dash")
    ) {
      return `Piping remote content from '${prevHead}' directly into '${head}' is denied`;
    }

    const argvDeny = checkArgv(tokens, cwd, env, opts);
    if (argvDeny) return argvDeny;

    prevHead = head;
    prevSep = seg.sep;
  }

  return null;
}

export function evaluatePayload(payload, env = process.env) {
  if (!payload || typeof payload !== "object") {
    return { decision: "deny", reason: "Invalid hook payload" };
  }
  const event = payload.event;
  const cwd = typeof payload.cwd === "string" && payload.cwd ? payload.cwd : process.cwd();
  const isForeground =
    Boolean(payload.session_id) && env.SIMPLEX_WORKER !== "1" && !env.SIMPLEX_DELEGATION_ID;
  const opts = { isForeground };

  if (event === "before_bash") {
    if (Array.isArray(payload.argv) && payload.argv.length > 0) {
      const argvDeny = checkArgv(payload.argv.map(String), cwd, env, opts);
      if (argvDeny) return { decision: "deny", reason: argvDeny };
    }
    if (typeof payload.command === "string" && payload.command.length > 0) {
      const shellDeny = checkShellCommand(payload.command, cwd, env, opts);
      if (shellDeny) return { decision: "deny", reason: shellDeny };
    }
    return { decision: "allow" };
  }

  if (event === "before_write") {
    for (const candidate of [payload.resolved_path, payload.path]) {
      if (typeof candidate !== "string" || !candidate) continue;
      const m = matchProtectedWriteTarget(candidate, cwd, env, opts);
      if (m) return { decision: "deny", reason: `Writing protected ${m} is denied` };
    }
    return { decision: "allow" };
  }

  return { decision: "allow" };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  let raw = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (chunk) => {
    raw += chunk;
  });
  process.stdin.on("end", () => {
    try {
      const payload = JSON.parse(raw);
      const result = evaluatePayload(payload, process.env);
      if (result.decision === "deny") {
        process.stdout.write(JSON.stringify({ decision: "deny", reason: result.reason }) + "\n");
      }
      process.exit(0);
    } catch {
      process.stdout.write(
        JSON.stringify({ decision: "deny", reason: "Invalid hook payload JSON" }) + "\n"
      );
      process.exit(0);
    }
  });
}
