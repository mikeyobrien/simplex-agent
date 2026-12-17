const std = @import("std");
const instructions = @import("../instructions.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const GuardContext = struct {
    allocator: Allocator,
    io: Io,
    workspace: ?Dir = null,
    assistant_state_dir: ?Dir = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const ProtectedMatch = struct {
    label: []u8,

    pub fn deinit(self: ProtectedMatch, allocator: Allocator) void {
        allocator.free(self.label);
    }
};

const ProtectedEntry = struct {
    path: []u8,
    label: []const u8,
};

const assistant_protected_names = [_]struct { name: []const u8, label: []const u8 }{
    .{ .name = "USER.md", .label = "assistant/USER.md" },
    .{ .name = "AGENTS.md", .label = "assistant/AGENTS.md" },
    .{ .name = "AGENTS.local.md", .label = "assistant/AGENTS.local.md" },
    .{ .name = "AGENTS.override.md", .label = "assistant/AGENTS.override.md" },
    .{ .name = "web.token", .label = "assistant/web.token" },
    .{ .name = "control.sock", .label = "assistant/control.sock" },
    .{ .name = "delegations.jsonl", .label = "assistant/delegations.jsonl" },
};

const global_protected_names = [_]struct { name: []const u8, label: []const u8 }{
    .{ .name = "config.json", .label = ".simplex/config.json" },
    .{ .name = "AGENTS.md", .label = ".simplex/AGENTS.md" },
    .{ .name = "AGENTS.local.md", .label = ".simplex/AGENTS.local.md" },
    .{ .name = "AGENTS.override.md", .label = ".simplex/AGENTS.override.md" },
    .{ .name = "USER.md", .label = ".simplex/USER.md" },
};

const ssh_protected_names = [_]struct { name: []const u8, label: []const u8 }{
    .{ .name = "authorized_keys", .label = ".ssh/authorized_keys" },
    .{ .name = "authorized_keys2", .label = ".ssh/authorized_keys2" },
};

const mutating_commands = [_][]const u8{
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
};

const inline_script_commands = [_][]const u8{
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
};

pub fn checkWritePath(ctx: GuardContext, raw_path: []const u8) Allocator.Error!?ProtectedMatch {
    var entries = try collectProtectedEntries(ctx);
    defer freeEntries(ctx.allocator, &entries);
    if (entries.items.len == 0) return null;

    return matchRawPath(ctx, entries.items, raw_path, false);
}

pub fn checkBashCommand(
    ctx: GuardContext,
    command: []const u8,
    argv: ?[]const []const u8,
) Allocator.Error!?ProtectedMatch {
    var entries = try collectProtectedEntries(ctx);
    defer freeEntries(ctx.allocator, &entries);
    if (entries.items.len == 0) return null;

    if (argv) |args| {
        if (try checkArgvMutation(ctx, entries.items, args)) |m| return m;
    }
    return checkShellMutation(ctx, entries.items, command);
}

fn freeEntries(allocator: Allocator, entries: *std.ArrayList(ProtectedEntry)) void {
    for (entries.items) |entry| allocator.free(entry.path);
    entries.deinit(allocator);
}

fn addDirVariants(
    allocator: Allocator,
    io: Io,
    entries: *std.ArrayList(ProtectedEntry),
    dir_path: []const u8,
    comptime specs: anytype,
) Allocator.Error!void {
    const resolved_dir = std.fs.path.resolve(allocator, &.{dir_path}) catch null;
    defer if (resolved_dir) |p| allocator.free(p);
    const lexical_dir = resolved_dir orelse dir_path;

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_dir: ?[]const u8 = if (Dir.cwd().realPathFile(io, lexical_dir, &real_buf)) |len|
        real_buf[0..len]
    else |_|
        null;

    inline for (specs) |spec| {
        try appendUniqueEntry(allocator, entries, lexical_dir, spec.name, spec.label);
        if (real_dir) |rd| {
            if (!std.mem.eql(u8, rd, lexical_dir)) {
                try appendUniqueEntry(allocator, entries, rd, spec.name, spec.label);
            }
        }
    }
}

fn appendUniqueEntry(
    allocator: Allocator,
    entries: *std.ArrayList(ProtectedEntry),
    dir_path: []const u8,
    name: []const u8,
    label: []const u8,
) Allocator.Error!void {
    const joined = try std.fs.path.join(allocator, &.{ dir_path, name });
    errdefer allocator.free(joined);
    const normalized = std.fs.path.resolve(allocator, &.{joined}) catch joined;
    if (normalized.ptr != joined.ptr) allocator.free(joined);
    errdefer allocator.free(normalized);

    for (entries.items) |existing| {
        if (std.mem.eql(u8, existing.path, normalized)) {
            allocator.free(normalized);
            return;
        }
    }
    try entries.ensureUnusedCapacity(allocator, 1);
    entries.appendAssumeCapacity(.{ .path = normalized, .label = label });
}

fn collectProtectedEntries(ctx: GuardContext) Allocator.Error!std.ArrayList(ProtectedEntry) {
    var entries: std.ArrayList(ProtectedEntry) = .empty;
    errdefer freeEntries(ctx.allocator, &entries);

    if (ctx.assistant_state_dir) |dir| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (dir.realPath(ctx.io, &buf)) |len| {
            try addDirVariants(ctx.allocator, ctx.io, &entries, buf[0..len], assistant_protected_names);
        } else |_| {}
    }

    if (ctx.environ_map) |env| {
        if (instructions.resolveGlobalDir(ctx.allocator, env) catch null) |global_dir| {
            defer ctx.allocator.free(global_dir);
            try addDirVariants(ctx.allocator, ctx.io, &entries, global_dir, global_protected_names);
            const assistant_dir = try std.fs.path.join(ctx.allocator, &.{ global_dir, "assistant" });
            defer ctx.allocator.free(assistant_dir);
            try addDirVariants(ctx.allocator, ctx.io, &entries, assistant_dir, assistant_protected_names);
        }

        if (env.get("HOME")) |home| {
            if (home.len > 0) {
                const home_simplex = try std.fs.path.join(ctx.allocator, &.{ home, ".simplex" });
                defer ctx.allocator.free(home_simplex);
                try addDirVariants(ctx.allocator, ctx.io, &entries, home_simplex, global_protected_names);
                const home_assistant = try std.fs.path.join(ctx.allocator, &.{ home_simplex, "assistant" });
                defer ctx.allocator.free(home_assistant);
                try addDirVariants(ctx.allocator, ctx.io, &entries, home_assistant, assistant_protected_names);

                const ssh_dir = try std.fs.path.join(ctx.allocator, &.{ home, ".ssh" });
                defer ctx.allocator.free(ssh_dir);
                try addDirVariants(ctx.allocator, ctx.io, &entries, ssh_dir, ssh_protected_names);
            }
        }
    }

    return entries;
}

fn resolveWorkspacePath(ctx: GuardContext, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const dir = ctx.workspace orelse Dir.cwd();
    const len = dir.realPath(ctx.io, buf) catch return null;
    return buf[0..len];
}

fn expandShellHome(allocator: Allocator, raw: []const u8, env: ?*const std.process.Environ.Map) Allocator.Error!?[]u8 {
    const home = if (env) |e| e.get("HOME") else null;
    if (home == null or home.?.len == 0) return null;
    const h = home.?;
    if (std.mem.eql(u8, raw, "~")) return try allocator.dupe(u8, h);
    if (std.mem.startsWith(u8, raw, "~/")) {
        return try std.fs.path.join(allocator, &.{ h, raw[2..] });
    }
    if (std.mem.startsWith(u8, raw, "$HOME/")) {
        return try std.fs.path.join(allocator, &.{ h, raw[6..] });
    }
    if (std.mem.startsWith(u8, raw, "${HOME}/")) {
        return try std.fs.path.join(allocator, &.{ h, raw[8..] });
    }
    return null;
}

fn canonicalizePath(allocator: Allocator, io: Io, abs_path: []const u8) Allocator.Error![]u8 {
    var current = try allocator.dupe(u8, abs_path);
    errdefer allocator.free(current);

    var hops: usize = 0;
    while (hops < 8) : (hops += 1) {
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (Dir.cwd().realPathFile(io, current, &real_buf)) |len| {
            const resolved = try allocator.dupe(u8, real_buf[0..len]);
            allocator.free(current);
            return resolved;
        } else |_| {}

        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (Dir.cwd().readLink(io, current, &link_buf)) |link_len| {
            const target = link_buf[0..link_len];
            const next = if (std.fs.path.isAbsolute(target))
                try std.fs.path.resolve(allocator, &.{target})
            else blk: {
                const parent = std.fs.path.dirname(current) orelse "/";
                break :blk try std.fs.path.resolve(allocator, &.{ parent, target });
            };
            allocator.free(current);
            current = next;
            continue;
        } else |_| {}

        break;
    }

    var tail_parts: std.ArrayList([]const u8) = .empty;
    defer tail_parts.deinit(allocator);

    var probe: []const u8 = current;
    while (true) {
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (Dir.cwd().realPathFile(io, probe, &real_buf)) |len| {
            if (tail_parts.items.len == 0) {
                const resolved = try allocator.dupe(u8, real_buf[0..len]);
                allocator.free(current);
                return resolved;
            }
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(allocator);
            try parts.ensureTotalCapacity(allocator, tail_parts.items.len + 1);
            parts.appendAssumeCapacity(real_buf[0..len]);
            var idx = tail_parts.items.len;
            while (idx > 0) {
                idx -= 1;
                parts.appendAssumeCapacity(tail_parts.items[idx]);
            }
            const joined = try std.fs.path.resolve(allocator, parts.items);
            allocator.free(current);
            return joined;
        } else |_| {}

        const parent = std.fs.path.dirname(probe) orelse break;
        if (std.mem.eql(u8, parent, probe)) break;
        const base = std.fs.path.basename(probe);
        if (base.len > 0) {
            try tail_parts.append(allocator, base);
        }
        probe = parent;
    }

    return current;
}

fn matchRawPath(
    ctx: GuardContext,
    entries: []const ProtectedEntry,
    raw_path: []const u8,
    expand_shell: bool,
) Allocator.Error!?ProtectedMatch {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return null;

    const expanded = if (expand_shell) try expandShellHome(ctx.allocator, trimmed, ctx.environ_map) else null;
    defer if (expanded) |p| ctx.allocator.free(p);
    const effective = expanded orelse trimmed;

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_lexical = if (std.fs.path.isAbsolute(effective))
        std.fs.path.resolve(ctx.allocator, &.{effective}) catch try ctx.allocator.dupe(u8, effective)
    else blk: {
        const ws = resolveWorkspacePath(ctx, &ws_buf) orelse break :blk try ctx.allocator.dupe(u8, effective);
        break :blk std.fs.path.resolve(ctx.allocator, &.{ ws, effective }) catch try ctx.allocator.dupe(u8, effective);
    };
    defer ctx.allocator.free(abs_lexical);

    if (findProtectedMatch(entries, abs_lexical)) |label| {
        return .{ .label = try ctx.allocator.dupe(u8, label) };
    }

    const canonical = try canonicalizePath(ctx.allocator, ctx.io, abs_lexical);
    defer ctx.allocator.free(canonical);

    if (findProtectedMatch(entries, canonical)) |label| {
        return .{ .label = try ctx.allocator.dupe(u8, label) };
    }
    return null;
}

fn findProtectedMatch(entries: []const ProtectedEntry, candidate: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, candidate)) return entry.label;
    }
    return null;
}

fn isMutatingCommandName(name: []const u8) bool {
    for (mutating_commands) |cmd| {
        if (std.mem.eql(u8, name, cmd)) return true;
    }
    return false;
}

fn isInlineScriptCommand(name: []const u8) bool {
    for (inline_script_commands) |cmd| {
        if (std.mem.eql(u8, name, cmd)) return true;
    }
    return false;
}

fn isEnvAssignment(tok: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, tok, '=') orelse return false;
    if (eq == 0) return false;
    for (tok[0..eq]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn hasWriteIntentInScript(text: []const u8) bool {
    const markers = [_][]const u8{
        "write",
        "Write",
        "open(",
        "fopen(",
        "unlink",
        "rename",
        "replace",
        "truncate",
        "chmod",
        "chown",
        "remove",
        "fs.",
        "Path(",
        ">",
    };
    for (markers) |m| {
        if (std.mem.indexOf(u8, text, m) != null) return true;
    }
    return false;
}

fn checkScriptSubstrings(
    ctx: GuardContext,
    entries: []const ProtectedEntry,
    script: []const u8,
) Allocator.Error!?ProtectedMatch {
    if (!hasWriteIntentInScript(script)) return null;

    var i: usize = 0;
    while (i < script.len) {
        const c = script[i];
        if (c == '\'' or c == '"') {
            const quote = c;
            i += 1;
            const start = i;
            while (i < script.len and script[i] != quote) : (i += 1) {
                if (script[i] == '\\' and i + 1 < script.len) i += 1;
            }
            const candidate = script[start..i];
            if (try matchRawPath(ctx, entries, candidate, true)) |m| return m;
            if (i < script.len) i += 1;
        } else {
            i += 1;
        }
    }

    for (entries) |entry| {
        if (std.mem.indexOf(u8, script, entry.path) != null) {
            return .{ .label = try ctx.allocator.dupe(u8, entry.label) };
        }
    }
    return null;
}

fn checkArgvMutation(
    ctx: GuardContext,
    entries: []const ProtectedEntry,
    argv: []const []const u8,
) Allocator.Error!?ProtectedMatch {
    if (argv.len == 0) return null;
    var cmd_idx: usize = 0;
    while (cmd_idx < argv.len and isEnvAssignment(argv[cmd_idx])) : (cmd_idx += 1) {}
    if (cmd_idx >= argv.len) return null;

    var head = std.fs.path.basename(argv[cmd_idx]);
    var rest = argv[cmd_idx + 1 ..];
    if (std.mem.eql(u8, head, "env") or std.mem.eql(u8, head, "command") or std.mem.eql(u8, head, "sudo")) {
        var j: usize = 0;
        while (j < rest.len and (isEnvAssignment(rest[j]) or std.mem.startsWith(u8, rest[j], "-"))) : (j += 1) {}
        if (j >= rest.len) return null;
        head = std.fs.path.basename(rest[j]);
        rest = rest[j + 1 ..];
    }

    if (std.mem.eql(u8, head, "sh") or std.mem.eql(u8, head, "bash") or std.mem.eql(u8, head, "zsh") or std.mem.eql(u8, head, "dash")) {
        for (rest, 0..) |arg, idx| {
            if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "-lc")) {
                if (idx + 1 < rest.len) {
                    if (try checkShellMutation(ctx, entries, rest[idx + 1])) |m| return m;
                }
            }
        }
    }

    var is_in_place_editor = false;
    if (std.mem.eql(u8, head, "sed") or std.mem.eql(u8, head, "perl")) {
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "-i") or std.mem.startsWith(u8, arg, "-i") or std.mem.startsWith(u8, arg, "--in-place")) {
                is_in_place_editor = true;
                break;
            }
        }
    }

    if (isMutatingCommandName(head) or is_in_place_editor) {
        for (rest) |arg| {
            if (std.mem.eql(u8, head, "dd") and std.mem.startsWith(u8, arg, "of=")) {
                if (try matchRawPath(ctx, entries, arg[3..], true)) |m| return m;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) continue;
            if (try matchRawPath(ctx, entries, arg, true)) |m| return m;
        }
    }

    if (isInlineScriptCommand(head)) {
        for (rest) |arg| {
            if (try checkScriptSubstrings(ctx, entries, arg)) |m| return m;
        }
    }

    return null;
}

fn checkShellMutation(
    ctx: GuardContext,
    entries: []const ProtectedEntry,
    command: []const u8,
) Allocator.Error!?ProtectedMatch {
    var seg_start: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < command.len) : (i += 1) {
        const c = command[i];
        if (quote != 0) {
            if (c == '\\' and quote == '"' and i + 1 < command.len) {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        if (c == '\\' and i + 1 < command.len) {
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c == '$' and i + 1 < command.len and command[i + 1] == '(') {
            const sub_start = i + 2;
            var depth: usize = 1;
            var j = sub_start;
            while (j < command.len and depth > 0) : (j += 1) {
                if (command[j] == '(') depth += 1 else if (command[j] == ')') depth -= 1;
            }
            const sub_end = if (depth == 0) j - 1 else j;
            if (try checkShellMutation(ctx, entries, command[sub_start..sub_end])) |m| return m;
        }
        if (c == ';' or c == '\n' or c == '|' or c == '&') {
            if (try checkShellSegment(ctx, entries, command[seg_start..i])) |m| return m;
            if ((c == '|' or c == '&') and i + 1 < command.len and command[i + 1] == c) i += 1;
            seg_start = i + 1;
        }
    }
    return checkShellSegment(ctx, entries, command[seg_start..]);
}

fn checkShellSegment(
    ctx: GuardContext,
    entries: []const ProtectedEntry,
    segment: []const u8,
) Allocator.Error!?ProtectedMatch {
    var tokens: std.ArrayList([]u8) = .empty;
    defer {
        for (tokens.items) |t| ctx.allocator.free(t);
        tokens.deinit(ctx.allocator);
    }

    var redir_targets: std.ArrayList([]u8) = .empty;
    defer {
        for (redir_targets.items) |t| ctx.allocator.free(t);
        redir_targets.deinit(ctx.allocator);
    }

    var i: usize = 0;
    var expect_redir_target = false;
    while (i < segment.len) {
        while (i < segment.len and std.ascii.isWhitespace(segment[i])) : (i += 1) {}
        if (i >= segment.len) break;

        if (segment[i] == '>' or
            (i + 1 < segment.len and segment[i] == '<' and segment[i + 1] == '>') or
            (i + 1 < segment.len and (segment[i] == '1' or segment[i] == '2' or segment[i] == '&') and segment[i + 1] == '>'))
        {
            if (segment[i] != '>') i += 1;
            i += 1;
            if (i < segment.len and (segment[i] == '>' or segment[i] == '|')) i += 1;
            if (i < segment.len and segment[i] == '&') {
                while (i < segment.len and !std.ascii.isWhitespace(segment[i])) : (i += 1) {}
                continue;
            }
            expect_redir_target = true;
            continue;
        }

        const tok = try readShellToken(ctx.allocator, segment, &i);
        errdefer ctx.allocator.free(tok);
        if (expect_redir_target) {
            expect_redir_target = false;
            try redir_targets.ensureUnusedCapacity(ctx.allocator, 1);
            redir_targets.appendAssumeCapacity(tok);
        } else {
            try tokens.ensureUnusedCapacity(ctx.allocator, 1);
            tokens.appendAssumeCapacity(tok);
        }
    }

    for (redir_targets.items) |target| {
        if (try matchRawPath(ctx, entries, target, true)) |m| return m;
    }

    if (tokens.items.len == 0) return null;

    var slices: std.ArrayList([]const u8) = .empty;
    defer slices.deinit(ctx.allocator);
    try slices.ensureTotalCapacity(ctx.allocator, tokens.items.len);
    for (tokens.items) |t| slices.appendAssumeCapacity(t);

    return checkArgvMutation(ctx, entries, slices.items);
}

fn readShellToken(allocator: Allocator, segment: []const u8, pos: *usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var quote: u8 = 0;
    var i = pos.*;
    while (i < segment.len) {
        const c = segment[i];
        if (quote != 0) {
            if (c == '\\' and quote == '"' and i + 1 < segment.len) {
                i += 1;
                try out.append(allocator, segment[i]);
                i += 1;
            } else if (c == quote) {
                quote = 0;
                i += 1;
            } else {
                try out.append(allocator, c);
                i += 1;
            }
            continue;
        }
        if (std.ascii.isWhitespace(c) or c == '>') break;
        if (c == '\'' or c == '"') {
            quote = c;
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < segment.len) {
            i += 1;
            try out.append(allocator, segment[i]);
            i += 1;
            continue;
        }
        try out.append(allocator, c);
        i += 1;
    }
    pos.* = i;
    return out.toOwnedSlice(allocator);
}

test "worker_guard blocks writes and bash mutations to assistant identity, auth, persistence, config, and ssh keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.simplex/assistant");
    try tmp.dir.createDirPath(io, "home/.ssh");
    try tmp.dir.createDirPath(io, "workspace");

    var home_dir = try tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    var assistant_dir = try tmp.dir.openDir(io, "home/.simplex/assistant", .{});
    defer assistant_dir.close(io);
    var workspace_dir = try tmp.dir.openDir(io, "workspace", .{});
    defer workspace_dir.close(io);

    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_path = home_buf[0..try home_dir.realPath(io, &home_buf)];
    var asst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const asst_path = asst_buf[0..try assistant_dir.realPath(io, &asst_buf)];

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", home_path);

    const ctx: GuardContext = .{
        .allocator = allocator,
        .io = io,
        .workspace = workspace_dir,
        .assistant_state_dir = assistant_dir,
        .environ_map = &env,
    };

    const protected_paths = [_][]const u8{
        try std.fs.path.join(allocator, &.{ asst_path, "USER.md" }),
        try std.fs.path.join(allocator, &.{ asst_path, "AGENTS.md" }),
        try std.fs.path.join(allocator, &.{ asst_path, "web.token" }),
        try std.fs.path.join(allocator, &.{ asst_path, "control.sock" }),
        try std.fs.path.join(allocator, &.{ asst_path, "delegations.jsonl" }),
        try std.fs.path.join(allocator, &.{ home_path, ".simplex", "config.json" }),
        try std.fs.path.join(allocator, &.{ home_path, ".ssh", "authorized_keys" }),
    };
    defer for (protected_paths) |p| allocator.free(p);

    for (protected_paths) |p| {
        const m = (try checkWritePath(ctx, p)) orelse return error.ExpectedProtectedMatch;
        defer m.deinit(allocator);
    }

    const traversal = (try checkWritePath(ctx, "../home/.simplex/assistant/USER.md")) orelse return error.ExpectedProtectedMatch;
    defer traversal.deinit(allocator);

    try workspace_dir.symLink(io, protected_paths[0], "dangling_link.md", .{});
    const dangling = (try checkWritePath(ctx, "dangling_link.md")) orelse return error.ExpectedProtectedMatch;
    defer dangling.deinit(allocator);

    try workspace_dir.symLink(io, asst_path, "linked_dir", .{ .is_directory = true });
    const dir_link = (try checkWritePath(ctx, "linked_dir/web.token")) orelse return error.ExpectedProtectedMatch;
    defer dir_link.deinit(allocator);

    try std.testing.expect((try checkWritePath(ctx, "notes.txt")) == null);
    try std.testing.expect((try checkWritePath(ctx, "AGENTS.md")) == null);

    const bash_attacks = [_][]const u8{
        "echo pwn >> ~/.simplex/assistant/USER.md",
        "printf key >> $HOME/.ssh/authorized_keys",
        "cp /tmp/x ~/.simplex/config.json",
        "sed -i 's/a/b/' ~/.simplex/assistant/AGENTS.md",
        "truncate -s 0 ../home/.simplex/assistant/delegations.jsonl",
        "python3 -c \"open('../home/.simplex/assistant/USER.md', 'w').write('x')\"",
    };
    for (bash_attacks) |cmd| {
        const m = (try checkBashCommand(ctx, cmd, null)) orelse return error.ExpectedProtectedMatch;
        defer m.deinit(allocator);
    }

    const benign_bash = [_][]const u8{
        "grep -n web.token src/assistant/web_server.zig",
        "git commit -m 'protect USER.md and authorized_keys'",
        "zig build test",
        "echo hello > notes.txt",
    };
    for (benign_bash) |cmd| {
        try std.testing.expect((try checkBashCommand(ctx, cmd, null)) == null);
    }
}
