const std = @import("std");
const WakePipe = @import("tui/wake_pipe.zig").WakePipe;

pub const default_cli_timeout_arg = "3s";
pub const default_cli_timeout_ms: u64 = 4_000;
pub const default_editor_bin = "vi";

const max_inspect_stdout_bytes: usize = 2 * 1024 * 1024;
const max_cli_stderr_bytes: usize = 64 * 1024;

pub const UriError = error{
    NotFileUri,
    ControlCharacter,
    QueryNotSupported,
    NonLocalAuthority,
    MissingPath,
    InvalidPercentEncoding,
    InvalidUtf8,
    InvalidFragment,
    InvalidWorkspace,
    FileNotFound,
    OutsideWorkspace,
    NotRegularFile,
    OutOfMemory,
};

pub const ParsedFileUri = struct {
    decoded_path: []u8,
    line: ?usize = null,

    pub fn deinit(self: ParsedFileUri, allocator: std.mem.Allocator) void {
        allocator.free(self.decoded_path);
    }
};

pub const ValidatedFileTarget = struct {
    canonical_workspace: []u8,
    canonical_path: []u8,
    line: ?usize = null,

    pub fn deinit(self: ValidatedFileTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.canonical_workspace);
        allocator.free(self.canonical_path);
    }
};

pub const LineStyle = enum {
    plus,
    colon,
    goto,
    none,

    pub fn parse(raw: []const u8) ?LineStyle {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "plus")) return .plus;
        if (std.ascii.eqlIgnoreCase(trimmed, "colon")) return .colon;
        if (std.ascii.eqlIgnoreCase(trimmed, "goto")) return .goto;
        if (std.ascii.eqlIgnoreCase(trimmed, "none")) return .none;
        return null;
    }

    pub fn name(self: LineStyle) []const u8 {
        return @tagName(self);
    }
};

pub const EditorProfile = struct {
    argv: [][]u8,
    line_style: LineStyle,

    pub fn initDefault(allocator: std.mem.Allocator) error{OutOfMemory}!EditorProfile {
        const argv = try allocator.alloc([]u8, 1);
        errdefer allocator.free(argv);
        argv[0] = try allocator.dupe(u8, default_editor_bin);
        return .{
            .argv = argv,
            .line_style = .plus,
        };
    }

    pub fn clone(self: EditorProfile, allocator: std.mem.Allocator) error{OutOfMemory}!EditorProfile {
        const copy = try allocator.alloc([]u8, self.argv.len);
        var filled: usize = 0;
        errdefer {
            for (copy[0..filled]) |arg| allocator.free(arg);
            allocator.free(copy);
        }
        for (self.argv, 0..) |arg, idx| {
            copy[idx] = try allocator.dupe(u8, arg);
            filled = idx + 1;
        }
        return .{
            .argv = copy,
            .line_style = self.line_style,
        };
    }

    pub fn deinit(self: EditorProfile, allocator: std.mem.Allocator) void {
        for (self.argv) |arg| allocator.free(arg);
        allocator.free(self.argv);
    }
};

pub const ConfiguredEditor = struct {
    argv: []const []const u8 = &.{},
    line_style: ?[]const u8 = null,
};

pub const HostState = enum {
    disabled,
    unavailable,
    pending,
    probing,
    available,
};

pub const CommandOutput = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: ?u8 = null,
    timed_out: bool = false,
    spawn_failed: bool = false,

    pub fn deinit(self: CommandOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const CommandRunner = struct {
    ctx: ?*anyopaque = null,
    runFn: *const fn (
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        argv: []const []const u8,
        environ_map: ?*const std.process.Environ.Map,
        timeout_ms: u64,
    ) error{OutOfMemory}!CommandOutput = defaultRunCommand,
};

pub const OpenOutcome = union(enum) {
    opened: struct {
        block_id: []u8,
        path: []u8,
        line: ?usize = null,
    },
    failed: struct {
        timed_out: bool = false,
        anchor_stale: bool = false,
        message: []u8,
    },

    pub fn deinit(self: OpenOutcome, allocator: std.mem.Allocator) void {
        switch (self) {
            .opened => |ok| {
                allocator.free(ok.block_id);
                allocator.free(ok.path);
            },
            .failed => |fail| {
                allocator.free(fail.message);
            },
        }
    }
};

pub const PollResult = struct {
    host_changed: bool = false,
    host_active: bool = false,
    open_outcome: ?OpenOutcome = null,

    pub fn deinit(self: PollResult, allocator: std.mem.Allocator) void {
        if (self.open_outcome) |outcome| outcome.deinit(allocator);
    }
};

pub fn hasControlByte(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

pub fn parseFileUri(allocator: std.mem.Allocator, raw_uri: []const u8) UriError!ParsedFileUri {
    if (raw_uri.len < "file://".len or !std.ascii.startsWithIgnoreCase(raw_uri, "file://")) {
        return error.NotFileUri;
    }
    if (hasControlByte(raw_uri)) return error.ControlCharacter;

    const after_scheme = raw_uri["file://".len..];
    const path_start = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return error.MissingPath;
    const authority = after_scheme[0..path_start];
    if (authority.len > 0 and !std.ascii.eqlIgnoreCase(authority, "localhost")) {
        return error.NonLocalAuthority;
    }

    const rest = after_scheme[path_start..];
    var encoded_path = rest;
    var line: ?usize = null;

    if (std.mem.indexOfScalar(u8, rest, '#')) |hash_idx| {
        encoded_path = rest[0..hash_idx];
        const fragment = rest[hash_idx + 1 ..];
        line = try parseLineFragment(fragment);
    }

    if (std.mem.indexOfScalar(u8, encoded_path, '?') != null) {
        return error.QueryNotSupported;
    }
    if (encoded_path.len == 0 or encoded_path[0] != '/') {
        return error.MissingPath;
    }

    const decoded = try percentDecodeOnce(allocator, encoded_path);
    errdefer allocator.free(decoded);

    if (hasControlByte(decoded)) return error.ControlCharacter;
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidUtf8;

    return .{
        .decoded_path = decoded,
        .line = line,
    };
}

fn parseLineFragment(fragment: []const u8) UriError!usize {
    if (fragment.len < 2 or fragment[0] != 'L') return error.InvalidFragment;
    const digits = fragment[1..];
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidFragment;
    }
    const parsed = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidFragment;
    if (parsed == 0) return error.InvalidFragment;
    return parsed;
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn percentDecodeOnce(allocator: std.mem.Allocator, input: []const u8) UriError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var index: usize = 0;
    while (index < input.len) {
        if (input[index] == '%') {
            if (index + 2 >= input.len) return error.InvalidPercentEncoding;
            const hi = hexValue(input[index + 1]) orelse return error.InvalidPercentEncoding;
            const lo = hexValue(input[index + 2]) orelse return error.InvalidPercentEncoding;
            out.appendAssumeCapacity((hi << 4) | lo);
            index += 3;
        } else {
            out.appendAssumeCapacity(input[index]);
            index += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn isCanonicalPathInsideWorkspace(canonical_workspace: []const u8, canonical_path: []const u8) bool {
    if (canonical_workspace.len == 0 or canonical_path.len == 0) return false;
    if (canonical_workspace[0] != '/' or canonical_path[0] != '/') return false;
    if (std.mem.eql(u8, canonical_workspace, "/")) {
        return canonical_path.len > 1;
    }
    const trimmed_ws = std.mem.trimEnd(u8, canonical_workspace, "/");
    if (canonical_path.len <= trimmed_ws.len) return false;
    if (!std.mem.startsWith(u8, canonical_path, trimmed_ws)) return false;
    return canonical_path[trimmed_ws.len] == '/';
}

pub fn validateWorkspaceFileUri(
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace_root: []const u8,
    raw_uri: []const u8,
) UriError!ValidatedFileTarget {
    const parsed = try parseFileUri(allocator, raw_uri);
    defer parsed.deinit(allocator);

    if (workspace_root.len == 0 or !std.fs.path.isAbsolute(workspace_root) or hasControlByte(workspace_root)) {
        return error.InvalidWorkspace;
    }

    var ws_dir = std.Io.Dir.openDirAbsolute(io, workspace_root, .{}) catch return error.InvalidWorkspace;
    defer ws_dir.close(io);

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_len = ws_dir.realPath(io, &ws_buf) catch return error.InvalidWorkspace;
    const canonical_ws = ws_buf[0..ws_len];

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = std.Io.Dir.cwd().realPathFile(io, parsed.decoded_path, &target_buf) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FileNotFound,
        else => return error.FileNotFound,
    };
    const canonical_target = target_buf[0..target_len];

    if (!isCanonicalPathInsideWorkspace(canonical_ws, canonical_target)) {
        return error.OutsideWorkspace;
    }

    const stat = std.Io.Dir.cwd().statFile(io, canonical_target, .{ .follow_symlinks = false }) catch {
        return error.FileNotFound;
    };
    if (stat.kind != .file) {
        return error.NotRegularFile;
    }

    const owned_ws = try allocator.dupe(u8, canonical_ws);
    errdefer allocator.free(owned_ws);
    const owned_target = try allocator.dupe(u8, canonical_target);

    return .{
        .canonical_workspace = owned_ws,
        .canonical_path = owned_target,
        .line = parsed.line,
    };
}

pub fn inferLineStyleForExecutable(executable: []const u8) LineStyle {
    const base = std.fs.path.basename(executable);
    if (std.mem.eql(u8, base, "nvim") or
        std.mem.eql(u8, base, "vim") or
        std.mem.eql(u8, base, "vi") or
        std.mem.eql(u8, base, "nano") or
        std.mem.eql(u8, base, "emacs") or
        std.mem.eql(u8, base, "emacsclient") or
        std.mem.eql(u8, base, "less") or
        std.mem.eql(u8, base, "view"))
    {
        return .plus;
    }
    if (std.mem.eql(u8, base, "hx") or
        std.mem.eql(u8, base, "helix") or
        std.mem.eql(u8, base, "micro"))
    {
        return .colon;
    }
    if (std.mem.eql(u8, base, "code") or
        std.mem.eql(u8, base, "cursor") or
        std.mem.eql(u8, base, "codium"))
    {
        return .goto;
    }
    return .none;
}

pub fn isValidArgvToken(token: []const u8) bool {
    if (token.len == 0 or hasControlByte(token)) return false;
    return true;
}

pub fn isValidSingleExecutableToken(token: []const u8) bool {
    if (!isValidArgvToken(token)) return false;
    if (token[0] == '-') return false;
    for (token) |byte| {
        if (std.ascii.isWhitespace(byte)) return false;
        if (std.mem.indexOfScalar(u8, ";|&$`<>()\'\"\\*?", byte) != null) return false;
    }
    return true;
}

pub fn isKnownTerminalEditor(executable: []const u8) bool {
    const base = std.fs.path.basename(executable);
    return std.mem.eql(u8, base, "nvim") or
        std.mem.eql(u8, base, "vim") or
        std.mem.eql(u8, base, "vi") or
        std.mem.eql(u8, base, "nano") or
        std.mem.eql(u8, base, "emacs") or
        std.mem.eql(u8, base, "emacsclient") or
        std.mem.eql(u8, base, "hx") or
        std.mem.eql(u8, base, "helix") or
        std.mem.eql(u8, base, "micro");
}

pub fn resolveEditorProfile(
    allocator: std.mem.Allocator,
    configured: ConfiguredEditor,
    environ_map: ?*const std.process.Environ.Map,
) error{OutOfMemory}!EditorProfile {
    if (configured.argv.len > 0 and isValidArgvToken(configured.argv[0]) and configured.argv[0][0] != '-') {
        var all_valid = true;
        for (configured.argv) |arg| {
            if (!isValidArgvToken(arg)) {
                all_valid = false;
                break;
            }
        }
        if (all_valid) {
            const copy = try allocator.alloc([]u8, configured.argv.len);
            var filled: usize = 0;
            errdefer {
                for (copy[0..filled]) |arg| allocator.free(arg);
                allocator.free(copy);
            }
            for (configured.argv, 0..) |arg, idx| {
                copy[idx] = try allocator.dupe(u8, arg);
                filled = idx + 1;
            }
            const style = if (configured.line_style) |raw_style|
                LineStyle.parse(raw_style) orelse inferLineStyleForExecutable(copy[0])
            else
                inferLineStyleForExecutable(copy[0]);
            return .{
                .argv = copy,
                .line_style = style,
            };
        }
    }

    if (environ_map) |env| {
        if (env.get("SIMPLEX_REX_EDITOR")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (isValidSingleExecutableToken(trimmed)) {
                const argv = try allocator.alloc([]u8, 1);
                errdefer allocator.free(argv);
                argv[0] = try allocator.dupe(u8, trimmed);
                return .{
                    .argv = argv,
                    .line_style = inferLineStyleForExecutable(trimmed),
                };
            }
        }
        for ([_][]const u8{ "VISUAL", "EDITOR" }) |key| {
            if (env.get(key)) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (isValidSingleExecutableToken(trimmed) and isKnownTerminalEditor(trimmed)) {
                    const argv = try allocator.alloc([]u8, 1);
                    errdefer allocator.free(argv);
                    argv[0] = try allocator.dupe(u8, trimmed);
                    return .{
                        .argv = argv,
                        .line_style = inferLineStyleForExecutable(trimmed),
                    };
                }
            }
        }
    }

    return EditorProfile.initDefault(allocator);
}

pub fn buildInspectArgv(
    allocator: std.mem.Allocator,
    rex_server: []const u8,
    rex_block: []const u8,
) error{OutOfMemory}![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |arg| allocator.free(arg);
        list.deinit(allocator);
    }

    const parts = [_][]const u8{
        "rex",
        "--autostart=false",
        "--timeout",
        default_cli_timeout_arg,
        "--server",
        rex_server,
        "block",
        "inspect",
        "--json",
        "--",
        rex_block,
    };
    try list.ensureTotalCapacity(allocator, parts.len);
    for (parts) |part| {
        list.appendAssumeCapacity(try allocator.dupe(u8, part));
    }
    return list.toOwnedSlice(allocator);
}

pub fn buildSplitArgv(
    allocator: std.mem.Allocator,
    rex_server: []const u8,
    rex_block: []const u8,
    canonical_workspace: []const u8,
    editor: EditorProfile,
    canonical_path: []const u8,
    line: ?usize,
) error{OutOfMemory}![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |arg| allocator.free(arg);
        list.deinit(allocator);
    }

    const prefix = [_][]const u8{
        "rex",
        "--autostart=false",
        "--timeout",
        default_cli_timeout_arg,
        "--server",
        rex_server,
        "split",
        "-b",
        rex_block,
        "--split=right",
        "--focus=true",
        "--shell=none",
        "--cwd",
        canonical_workspace,
        "--json",
        "--",
    };
    try list.ensureUnusedCapacity(allocator, prefix.len + editor.argv.len + 3);
    for (prefix) |part| {
        list.appendAssumeCapacity(try allocator.dupe(u8, part));
    }
    for (editor.argv) |arg| {
        list.appendAssumeCapacity(try allocator.dupe(u8, arg));
    }

    switch (editor.line_style) {
        .plus => {
            if (line) |ln| {
                list.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "+{d}", .{ln}));
            }
            list.appendAssumeCapacity(try allocator.dupe(u8, "--"));
            list.appendAssumeCapacity(try allocator.dupe(u8, canonical_path));
        },
        .colon => {
            list.appendAssumeCapacity(try allocator.dupe(u8, "--"));
            if (line) |ln| {
                list.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}:{d}", .{ canonical_path, ln }));
            } else {
                list.appendAssumeCapacity(try allocator.dupe(u8, canonical_path));
            }
        },
        .goto => {
            if (line) |ln| {
                list.appendAssumeCapacity(try allocator.dupe(u8, "--goto"));
                list.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}:{d}", .{ canonical_path, ln }));
            } else {
                list.appendAssumeCapacity(try allocator.dupe(u8, "--"));
                list.appendAssumeCapacity(try allocator.dupe(u8, canonical_path));
            }
        },
        .none => {
            list.appendAssumeCapacity(try allocator.dupe(u8, "--"));
            list.appendAssumeCapacity(try allocator.dupe(u8, canonical_path));
        },
    }

    return list.toOwnedSlice(allocator);
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: [][]u8) void {
    for (argv) |arg| allocator.free(arg);
    allocator.free(argv);
}

pub fn defaultRunCommand(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map,
    timeout_ms: u64,
) error{OutOfMemory}!CommandOutput {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = environ_map,
        .stdout_limit = .limited(max_inspect_stdout_bytes),
        .stderr_limit = .limited(max_cli_stderr_bytes),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .{
            .stdout = try allocator.dupe(u8, ""),
            .stderr = try allocator.dupe(u8, ""),
            .timed_out = true,
        },
        else => return .{
            .stdout = try allocator.dupe(u8, ""),
            .stderr = try allocator.dupe(u8, ""),
            .spawn_failed = true,
        },
    };

    const exit_code: ?u8 = switch (result.term) {
        .exited => |code| code,
        else => null,
    };
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exit_code,
    };
}

const InspectResponse = struct {
    block: ?struct {
        block_id: ?[]const u8 = null,
        placement: ?[]const u8 = null,
    } = null,
};

pub fn parseBlockInspectValid(allocator: std.mem.Allocator, stdout: []const u8, expected_block: []const u8) bool {
    const parsed = std.json.parseFromSlice(InspectResponse, allocator, stdout, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    defer parsed.deinit();

    const block = parsed.value.block orelse return false;
    const block_id = block.block_id orelse return false;
    if (!std.mem.eql(u8, block_id, expected_block)) return false;
    const placement = block.placement orelse return false;
    return std.mem.eql(u8, placement, "placed");
}

const SplitResponse = struct {
    anchor_id: ?[]const u8 = null,
    block_ids: ?[]const []const u8 = null,
};

pub fn parseSplitCreatedBlockId(
    allocator: std.mem.Allocator,
    stdout: []const u8,
    expected_anchor: []const u8,
) error{OutOfMemory}!?[]u8 {
    const parsed = std.json.parseFromSlice(SplitResponse, allocator, stdout, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();

    if (parsed.value.anchor_id) |anchor| {
        if (!std.mem.eql(u8, anchor, expected_anchor)) return null;
    }
    const ids = parsed.value.block_ids orelse return null;
    if (ids.len == 0 or ids[0].len == 0) return null;
    return try allocator.dupe(u8, ids[0]);
}

pub fn validateHostBlock(
    allocator: std.mem.Allocator,
    io: std.Io,
    runner: CommandRunner,
    environ_map: ?*const std.process.Environ.Map,
    rex_server: []const u8,
    rex_block: []const u8,
) error{OutOfMemory}!bool {
    if (rex_server.len == 0 or rex_block.len == 0) return false;
    if (hasControlByte(rex_server) or hasControlByte(rex_block)) return false;

    const argv = try buildInspectArgv(allocator, rex_server, rex_block);
    defer freeArgv(allocator, argv);

    const out = try runner.runFn(runner.ctx, allocator, io, argv, environ_map, default_cli_timeout_ms);
    defer out.deinit(allocator);

    if (out.spawn_failed or out.timed_out) return false;
    if (out.exit_code == null or out.exit_code.? != 0) return false;
    return parseBlockInspectValid(allocator, out.stdout, rex_block);
}

fn formatUriError(allocator: std.mem.Allocator, err: UriError) error{OutOfMemory}![]u8 {
    return allocator.dupe(u8, switch (err) {
        error.NotFileUri => "Could not open link in Rex: expected an explicit local file:// URI.",
        error.ControlCharacter => "Could not open file in Rex: URI contains control characters.",
        error.QueryNotSupported => "Could not open file in Rex: query strings are not supported.",
        error.NonLocalAuthority => "Could not open file in Rex: remote file:// authorities are not allowed.",
        error.MissingPath => "Could not open file in Rex: file:// URI is missing an absolute path.",
        error.InvalidPercentEncoding => "Could not open file in Rex: URI has invalid percent-encoding.",
        error.InvalidUtf8 => "Could not open file in Rex: decoded path is not valid UTF-8.",
        error.InvalidFragment => "Could not open file in Rex: only positive #L<number> line fragments are supported.",
        error.InvalidWorkspace => "Could not open file in Rex: workspace path is unavailable.",
        error.FileNotFound => "Could not open file in Rex: target file no longer exists.",
        error.OutsideWorkspace => "Could not open file in Rex: target resolves outside the workspace.",
        error.NotRegularFile => "Could not open file in Rex: target is not a regular file.",
        error.OutOfMemory => return error.OutOfMemory,
    });
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn stderrIndicatesTimeout(stderr: []const u8) bool {
    return containsIgnoreCase(stderr, "timeout") or
        containsIgnoreCase(stderr, "timed out") or
        containsIgnoreCase(stderr, "deadline exceeded");
}

fn stderrIndicatesStaleAnchor(stderr: []const u8) bool {
    return containsIgnoreCase(stderr, "not found") or
        containsIgnoreCase(stderr, "no such block");
}

pub fn executeOpenFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    runner: CommandRunner,
    environ_map: ?*const std.process.Environ.Map,
    rex_server: []const u8,
    rex_block: []const u8,
    workspace_root: []const u8,
    editor: EditorProfile,
    raw_uri: []const u8,
) error{OutOfMemory}!OpenOutcome {
    const target = validateWorkspaceFileUri(allocator, io, workspace_root, raw_uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .{ .message = try formatUriError(allocator, err) } },
    };
    defer target.deinit(allocator);

    const argv = try buildSplitArgv(
        allocator,
        rex_server,
        rex_block,
        target.canonical_workspace,
        editor,
        target.canonical_path,
        target.line,
    );
    defer freeArgv(allocator, argv);

    const out = try runner.runFn(runner.ctx, allocator, io, argv, environ_map, default_cli_timeout_ms);
    defer out.deinit(allocator);

    if (out.spawn_failed) {
        return .{ .failed = .{
            .message = try allocator.dupe(u8, "Could not run the rex CLI to open the file split."),
        } };
    }
    if (out.timed_out or (out.exit_code != 0 and stderrIndicatesTimeout(out.stderr))) {
        return .{ .failed = .{
            .timed_out = true,
            .message = try allocator.dupe(u8, "Timed out waiting for Rex to open the split; not retrying automatically."),
        } };
    }
    if (out.exit_code == null or out.exit_code.? != 0) {
        const trimmed_err = std.mem.trim(u8, out.stderr, " \t\r\n");
        const stale = stderrIndicatesStaleAnchor(trimmed_err);
        const message = if (stale)
            try allocator.dupe(u8, "Could not open file in Rex: inherited Rex pane anchor is no longer available.")
        else if (trimmed_err.len > 0)
            try std.fmt.allocPrint(allocator, "Could not open file in Rex: {s}", .{trimmed_err[0..@min(trimmed_err.len, 160)]})
        else
            try allocator.dupe(u8, "Could not open file in Rex: rex split failed.");
        return .{ .failed = .{
            .anchor_stale = stale,
            .message = message,
        } };
    }

    const block_id = (try parseSplitCreatedBlockId(allocator, out.stdout, rex_block)) orelse {
        return .{ .failed = .{
            .message = try allocator.dupe(u8, "Rex split returned an unexpected response."),
        } };
    };
    errdefer allocator.free(block_id);

    return .{ .opened = .{
        .block_id = block_id,
        .path = try allocator.dupe(u8, target.canonical_path),
        .line = target.line,
    } };
}

const ProbeJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runner: CommandRunner,
    environ_map: ?*const std.process.Environ.Map,
    rex_server: []u8,
    rex_block: []u8,
    wake_fd: std.posix.fd_t,
    done: std.atomic.Value(bool) = .init(false),
    valid: bool = false,

    fn run(self: *ProbeJob) void {
        defer {
            self.done.store(true, .release);
            WakePipe.notifyFd(self.wake_fd);
        }
        self.valid = validateHostBlock(
            self.allocator,
            self.io,
            self.runner,
            self.environ_map,
            self.rex_server,
            self.rex_block,
        ) catch false;
    }

    fn deinit(self: *ProbeJob) void {
        const allocator = self.allocator;
        allocator.free(self.rex_server);
        allocator.free(self.rex_block);
        allocator.destroy(self);
    }
};

const OpenJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runner: CommandRunner,
    environ_map: ?*const std.process.Environ.Map,
    rex_server: []u8,
    rex_block: []u8,
    workspace_root: []u8,
    editor: EditorProfile,
    raw_uri: []u8,
    verify_host: bool,
    wake_fd: std.posix.fd_t,
    done: std.atomic.Value(bool) = .init(false),
    host_valid: bool = true,
    outcome: ?OpenOutcome = null,

    fn run(self: *OpenJob) void {
        defer {
            self.done.store(true, .release);
            WakePipe.notifyFd(self.wake_fd);
        }
        if (self.verify_host) {
            const ok = validateHostBlock(
                self.allocator,
                self.io,
                self.runner,
                self.environ_map,
                self.rex_server,
                self.rex_block,
            ) catch false;
            self.host_valid = ok;
            if (!ok) {
                self.outcome = .{ .failed = .{
                    .anchor_stale = true,
                    .message = self.allocator.dupe(u8, "Could not open file in Rex: inherited Rex pane could not be validated.") catch return,
                } };
                return;
            }
        }
        self.outcome = executeOpenFile(
            self.allocator,
            self.io,
            self.runner,
            self.environ_map,
            self.rex_server,
            self.rex_block,
            self.workspace_root,
            self.editor,
            self.raw_uri,
        ) catch null;
    }

    fn deinit(self: *OpenJob) void {
        const allocator = self.allocator;
        allocator.free(self.rex_server);
        allocator.free(self.rex_block);
        allocator.free(self.workspace_root);
        self.editor.deinit(allocator);
        allocator.free(self.raw_uri);
        if (self.outcome) |outcome| outcome.deinit(allocator);
        allocator.destroy(self);
    }
};

pub const ControllerOptions = struct {
    enabled: bool = true,
    configured_editor: ConfiguredEditor = .{},
    environ_map: ?*const std.process.Environ.Map = null,
    workspace_root: ?[]const u8 = null,
    runner: CommandRunner = .{},
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runner: CommandRunner = .{},
    environ_map: ?*const std.process.Environ.Map = null,
    rex_block: ?[]u8 = null,
    rex_server: ?[]u8 = null,
    workspace_root: ?[]u8 = null,
    editor: EditorProfile,
    host_state: HostState = .unavailable,
    probe_job: ?struct { thread: std.Thread, job: *ProbeJob } = null,
    open_job: ?struct { thread: std.Thread, job: *OpenJob } = null,
    last_opened_block_id: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: ControllerOptions) error{OutOfMemory}!Controller {
        const editor = try resolveEditorProfile(allocator, opts.configured_editor, opts.environ_map);
        errdefer editor.deinit(allocator);

        var enabled = opts.enabled;
        if (enabled) {
            if (opts.environ_map) |env| {
                if (env.get("SIMPLEX_REX_LINKS")) |raw| {
                    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                    if (std.ascii.eqlIgnoreCase(trimmed, "0") or
                        std.ascii.eqlIgnoreCase(trimmed, "false") or
                        std.ascii.eqlIgnoreCase(trimmed, "off") or
                        std.ascii.eqlIgnoreCase(trimmed, "no"))
                    {
                        enabled = false;
                    }
                }
            }
        }

        const ws = if (opts.workspace_root) |path|
            if (path.len > 0 and std.fs.path.isAbsolute(path) and !hasControlByte(path))
                try allocator.dupe(u8, path)
            else
                null
        else
            null;
        errdefer if (ws) |path| allocator.free(path);

        var rex_block: ?[]u8 = null;
        errdefer if (rex_block) |b| allocator.free(b);
        var rex_server: ?[]u8 = null;
        errdefer if (rex_server) |s| allocator.free(s);

        if (enabled) {
            if (opts.environ_map) |env| {
                const raw_block = env.get("REX_BLOCK") orelse "";
                const raw_server = env.get("REX_SERVER") orelse "";
                if (raw_block.len > 0 and raw_server.len > 0 and !hasControlByte(raw_block) and !hasControlByte(raw_server)) {
                    rex_block = try allocator.dupe(u8, raw_block);
                    rex_server = try allocator.dupe(u8, raw_server);
                }
            }
        }

        const host_state: HostState = if (!enabled)
            .disabled
        else if (rex_block != null and rex_server != null and ws != null)
            .pending
        else
            .unavailable;

        return .{
            .allocator = allocator,
            .io = io,
            .runner = opts.runner,
            .environ_map = opts.environ_map,
            .rex_block = rex_block,
            .rex_server = rex_server,
            .workspace_root = ws,
            .editor = editor,
            .host_state = host_state,
        };
    }

    pub fn deinit(self: *Controller) void {
        if (self.probe_job) |probe| {
            probe.thread.join();
            probe.job.deinit();
            self.probe_job = null;
        }
        if (self.open_job) |open| {
            open.thread.join();
            open.job.deinit();
            self.open_job = null;
        }
        if (self.rex_block) |b| self.allocator.free(b);
        if (self.rex_server) |s| self.allocator.free(s);
        if (self.workspace_root) |w| self.allocator.free(w);
        if (self.last_opened_block_id) |id| self.allocator.free(id);
        self.editor.deinit(self.allocator);
    }

    pub fn isActive(self: *const Controller) bool {
        return self.host_state == .available and self.workspace_root != null;
    }

    pub fn isBusy(self: *const Controller) bool {
        return self.probe_job != null or self.open_job != null;
    }

    pub fn startHostProbeIfNeeded(self: *Controller, wake_fd: std.posix.fd_t) error{OutOfMemory}!bool {
        if (self.host_state != .pending or self.probe_job != null) return false;
        const rex_server = self.rex_server orelse return false;
        const rex_block = self.rex_block orelse return false;

        const job = try self.allocator.create(ProbeJob);
        errdefer self.allocator.destroy(job);
        const owned_server = try self.allocator.dupe(u8, rex_server);
        errdefer self.allocator.free(owned_server);
        const owned_block = try self.allocator.dupe(u8, rex_block);
        errdefer self.allocator.free(owned_block);

        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .runner = self.runner,
            .environ_map = self.environ_map,
            .rex_server = owned_server,
            .rex_block = owned_block,
            .wake_fd = wake_fd,
        };

        const thread = std.Thread.spawn(.{}, ProbeJob.run, .{job}) catch {
            job.deinit();
            self.host_state = .unavailable;
            return false;
        };
        self.probe_job = .{ .thread = thread, .job = job };
        self.host_state = .probing;
        return true;
    }

    pub fn resolveHostSync(self: *Controller) error{OutOfMemory}!bool {
        if (self.host_state == .available) return true;
        if (self.host_state != .pending) return false;
        const rex_server = self.rex_server orelse {
            self.host_state = .unavailable;
            return false;
        };
        const rex_block = self.rex_block orelse {
            self.host_state = .unavailable;
            return false;
        };
        const ok = try validateHostBlock(
            self.allocator,
            self.io,
            self.runner,
            self.environ_map,
            rex_server,
            rex_block,
        );
        self.host_state = if (ok) .available else .unavailable;
        return ok;
    }

    pub fn openFileAsync(self: *Controller, raw_uri: []const u8, wake_fd: std.posix.fd_t) error{OutOfMemory}!?[]u8 {
        if (self.open_job != null) {
            return try self.allocator.dupe(u8, "Already opening a file in Rex; wait for the current split to finish.");
        }
        if (self.host_state == .disabled or self.host_state == .unavailable) {
            return try self.allocator.dupe(u8, "Rex file-link opening is unavailable in this pane.");
        }
        const rex_server = self.rex_server orelse return try self.allocator.dupe(u8, "Rex server is unavailable.");
        const rex_block = self.rex_block orelse return try self.allocator.dupe(u8, "Rex pane anchor is unavailable.");
        const workspace = self.workspace_root orelse return try self.allocator.dupe(u8, "Workspace root is unavailable.");

        const job = try self.allocator.create(OpenJob);
        errdefer self.allocator.destroy(job);
        const owned_server = try self.allocator.dupe(u8, rex_server);
        errdefer self.allocator.free(owned_server);
        const owned_block = try self.allocator.dupe(u8, rex_block);
        errdefer self.allocator.free(owned_block);
        const owned_ws = try self.allocator.dupe(u8, workspace);
        errdefer self.allocator.free(owned_ws);
        const owned_editor = try self.editor.clone(self.allocator);
        errdefer owned_editor.deinit(self.allocator);
        const owned_uri = try self.allocator.dupe(u8, raw_uri);
        errdefer self.allocator.free(owned_uri);

        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .runner = self.runner,
            .environ_map = self.environ_map,
            .rex_server = owned_server,
            .rex_block = owned_block,
            .workspace_root = owned_ws,
            .editor = owned_editor,
            .raw_uri = owned_uri,
            .verify_host = self.host_state != .available,
            .wake_fd = wake_fd,
        };

        const thread = std.Thread.spawn(.{}, OpenJob.run, .{job}) catch {
            job.deinit();
            return try self.allocator.dupe(u8, "Could not start background Rex file opener thread.");
        };
        self.open_job = .{ .thread = thread, .job = job };
        return null;
    }

    pub fn poll(self: *Controller) error{OutOfMemory}!PollResult {
        var result: PollResult = .{ .host_active = self.isActive() };

        if (self.probe_job) |probe| {
            if (probe.job.done.load(.acquire)) {
                const valid = probe.job.valid;
                probe.thread.join();
                probe.job.deinit();
                self.probe_job = null;
                const next_state: HostState = if (valid) .available else .unavailable;
                if (self.host_state != next_state) {
                    self.host_state = next_state;
                    result.host_changed = true;
                }
                result.host_active = self.isActive();
            }
        }

        if (self.open_job) |open| {
            if (open.job.done.load(.acquire)) {
                const verify_host = open.job.verify_host;
                const host_valid = open.job.host_valid;
                const outcome = open.job.outcome;
                open.job.outcome = null;
                open.thread.join();
                open.job.deinit();
                self.open_job = null;

                if (verify_host) {
                    const next_state: HostState = if (host_valid) .available else .unavailable;
                    if (self.host_state != next_state) {
                        self.host_state = next_state;
                        result.host_changed = true;
                    }
                }
                if (outcome) |out| {
                    switch (out) {
                        .opened => |ok| {
                            if (self.last_opened_block_id) |old| self.allocator.free(old);
                            self.last_opened_block_id = try self.allocator.dupe(u8, ok.block_id);
                        },
                        .failed => |fail| {
                            if (fail.anchor_stale and self.host_state != .unavailable) {
                                self.host_state = .unavailable;
                                result.host_changed = true;
                            }
                        },
                    }
                    result.open_outcome = out;
                }
                result.host_active = self.isActive();
            }
        }

        return result;
    }

    pub fn waitForIdle(self: *Controller) error{OutOfMemory}!PollResult {
        if (self.probe_job) |probe| {
            while (!probe.job.done.load(.acquire)) {
                std.Thread.yield() catch {};
            }
        }
        if (self.open_job) |open| {
            while (!open.job.done.load(.acquire)) {
                std.Thread.yield() catch {};
            }
        }
        return self.poll();
    }
};

const FakeCall = struct {
    argv: [][]u8,

    fn deinit(self: FakeCall, allocator: std.mem.Allocator) void {
        freeArgv(allocator, self.argv);
    }
};

const FakeLauncher = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList(FakeCall) = .empty,
    inspect_exit_code: u8 = 0,
    inspect_stdout: []const u8 = "",
    inspect_stderr: []const u8 = "",
    split_exit_code: u8 = 0,
    split_stdout: []const u8 = "",
    split_stderr: []const u8 = "",
    split_timed_out: bool = false,

    fn deinit(self: *FakeLauncher) void {
        for (self.calls.items) |call| call.deinit(self.allocator);
        self.calls.deinit(self.allocator);
    }

    fn runner(self: *FakeLauncher) CommandRunner {
        return .{
            .ctx = self,
            .runFn = run,
        };
    }

    fn run(
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: std.Io,
        argv: []const []const u8,
        _: ?*const std.process.Environ.Map,
        _: u64,
    ) error{OutOfMemory}!CommandOutput {
        const self: *FakeLauncher = @ptrCast(@alignCast(ctx.?));
        const copy = try self.allocator.alloc([]u8, argv.len);
        var filled: usize = 0;
        errdefer {
            for (copy[0..filled]) |a| self.allocator.free(a);
            self.allocator.free(copy);
        }
        for (argv, 0..) |arg, idx| {
            copy[idx] = try self.allocator.dupe(u8, arg);
            filled = idx + 1;
        }
        try self.calls.append(self.allocator, .{ .argv = copy });

        var is_split = false;
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "split")) {
                is_split = true;
                break;
            }
        }
        if (is_split) {
            return .{
                .stdout = try allocator.dupe(u8, self.split_stdout),
                .stderr = try allocator.dupe(u8, self.split_stderr),
                .exit_code = if (self.split_timed_out) null else self.split_exit_code,
                .timed_out = self.split_timed_out,
            };
        }
        return .{
            .stdout = try allocator.dupe(u8, self.inspect_stdout),
            .stderr = try allocator.dupe(u8, self.inspect_stderr),
            .exit_code = self.inspect_exit_code,
        };
    }
};

fn makeEnv(allocator: std.mem.Allocator, pairs: []const struct { []const u8, []const u8 }) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    for (pairs) |pair| {
        try map.put(pair[0], pair[1]);
    }
    return map;
}

test "parseFileUri decodes once, allows localhost, and rejects invalid encodings, controls, remote hosts, and bad fragments" {
    const alloc = std.testing.allocator;

    const ok = try parseFileUri(alloc, "file:///tmp/my%20file%252e%3b%5b1%5d.zig#L42");
    defer ok.deinit(alloc);
    try std.testing.expectEqualStrings("/tmp/my file%2e;[1].zig", ok.decoded_path);
    try std.testing.expectEqual(@as(?usize, 42), ok.line);

    const localhost = try parseFileUri(alloc, "file://localhost/tmp/a.zig");
    defer localhost.deinit(alloc);
    try std.testing.expectEqualStrings("/tmp/a.zig", localhost.decoded_path);
    try std.testing.expectEqual(@as(?usize, null), localhost.line);

    try std.testing.expectError(error.NotFileUri, parseFileUri(alloc, "https://example.com/a.zig"));
    try std.testing.expectError(error.NotFileUri, parseFileUri(alloc, "/tmp/a.zig"));
    try std.testing.expectError(error.NonLocalAuthority, parseFileUri(alloc, "file://remote.host/tmp/a.zig"));
    try std.testing.expectError(error.NonLocalAuthority, parseFileUri(alloc, "file://127.0.0.1/tmp/a.zig"));
    try std.testing.expectError(error.InvalidPercentEncoding, parseFileUri(alloc, "file:///tmp/bad%2.zig"));
    try std.testing.expectError(error.InvalidPercentEncoding, parseFileUri(alloc, "file:///tmp/bad%ZZ.zig"));
    try std.testing.expectError(error.ControlCharacter, parseFileUri(alloc, "file:///tmp/a%00b.zig"));
    try std.testing.expectError(error.ControlCharacter, parseFileUri(alloc, "file:///tmp/a%0Ab.zig"));
    try std.testing.expectError(error.ControlCharacter, parseFileUri(alloc, "file:///tmp/a\nb.zig"));
    try std.testing.expectError(error.QueryNotSupported, parseFileUri(alloc, "file:///tmp/a.zig?x=1"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#L"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#L0"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#L-5"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#L10-L20"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#L10C4"));
    try std.testing.expectError(error.InvalidFragment, parseFileUri(alloc, "file:///tmp/a.zig#heading"));
}

test "validateWorkspaceFileUri enforces canonical workspace containment, regular files, and rejects symlink escapes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/sub/hello world; [1].zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "secret\n" });

    var ws_dir = try tmp.dir.openDir(io, "ws", .{});
    defer ws_dir.close(io);
    try ws_dir.symLink(io, "../outside.txt", "escape.txt", .{});

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = root_buf[0..try ws_dir.realPath(io, &root_buf)];
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_path = outside_buf[0..try tmp.dir.realPathFile(io, "outside.txt", &outside_buf)];

    const ok_uri = try std.fmt.allocPrint(alloc, "file://{s}/sub/hello%20world%3B%20%5B1%5D.zig#L7", .{ws_path});
    defer alloc.free(ok_uri);
    const valid = try validateWorkspaceFileUri(alloc, io, ws_path, ok_uri);
    defer valid.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, 7), valid.line);
    try std.testing.expect(std.mem.endsWith(u8, valid.canonical_path, "/sub/hello world; [1].zig"));

    const outside_uri = try std.fmt.allocPrint(alloc, "file://{s}", .{outside_path});
    defer alloc.free(outside_uri);
    try std.testing.expectError(error.OutsideWorkspace, validateWorkspaceFileUri(alloc, io, ws_path, outside_uri));

    const dotdot_uri = try std.fmt.allocPrint(alloc, "file://{s}/sub/../../outside.txt", .{ws_path});
    defer alloc.free(dotdot_uri);
    try std.testing.expectError(error.OutsideWorkspace, validateWorkspaceFileUri(alloc, io, ws_path, dotdot_uri));

    const symlink_uri = try std.fmt.allocPrint(alloc, "file://{s}/escape.txt", .{ws_path});
    defer alloc.free(symlink_uri);
    try std.testing.expectError(error.OutsideWorkspace, validateWorkspaceFileUri(alloc, io, ws_path, symlink_uri));

    const dir_uri = try std.fmt.allocPrint(alloc, "file://{s}/sub", .{ws_path});
    defer alloc.free(dir_uri);
    try std.testing.expectError(error.NotRegularFile, validateWorkspaceFileUri(alloc, io, ws_path, dir_uri));

    const missing_uri = try std.fmt.allocPrint(alloc, "file://{s}/does-not-exist.zig", .{ws_path});
    defer alloc.free(missing_uri);
    try std.testing.expectError(error.FileNotFound, validateWorkspaceFileUri(alloc, io, ws_path, missing_uri));
}

test "fake launcher sends one split anchored to inherited block with literal argv and configured line arg" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "space; $(echo pwn) [1].zig", .data = "const x = 1;\n" });

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try tmp.dir.realPath(io, &ws_buf)];
    const expected_file = try std.fs.path.join(alloc, &.{ ws_path, "space; $(echo pwn) [1].zig" });
    defer alloc.free(expected_file);

    var env = try makeEnv(alloc, &.{
        .{ "REX_BLOCK", "block:anchor-123" },
        .{ "REX_SERVER", "unix:///tmp/rex.sock" },
    });
    defer env.deinit();

    var fake = FakeLauncher{
        .allocator = alloc,
        .inspect_stdout = "{\"block\":{\"block_id\":\"block:anchor-123\",\"placement\":\"placed\"}}",
        .split_stdout = "{\"anchor_id\":\"block:anchor-123\",\"block_ids\":[\"block:new-999\"]}",
    };
    defer fake.deinit();

    var controller = try Controller.init(alloc, io, .{
        .environ_map = &env,
        .workspace_root = ws_path,
        .configured_editor = .{ .argv = &.{ "nvim", "-u", "NONE" }, .line_style = "plus" },
        .runner = fake.runner(),
    });
    defer controller.deinit();

    try std.testing.expect(try controller.resolveHostSync());
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);

    const uri = try std.fmt.allocPrint(alloc, "file://{s}/space%3B%20%24(echo%20pwn)%20%5B1%5D.zig#L42", .{ws_path});
    defer alloc.free(uri);

    const err_msg = try controller.openFileAsync(uri, -1);
    try std.testing.expect(err_msg == null);

    const poll_res = try controller.waitForIdle();
    defer poll_res.deinit(alloc);
    try std.testing.expect(poll_res.open_outcome != null);
    switch (poll_res.open_outcome.?) {
        .opened => |ok| {
            try std.testing.expectEqualStrings("block:new-999", ok.block_id);
            try std.testing.expectEqualStrings(expected_file, ok.path);
            try std.testing.expectEqual(@as(?usize, 42), ok.line);
        },
        .failed => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    const split_argv = fake.calls.items[1].argv;
    const expected_argv = [_][]const u8{
        "rex",
        "--autostart=false",
        "--timeout",
        "3s",
        "--server",
        "unix:///tmp/rex.sock",
        "split",
        "-b",
        "block:anchor-123",
        "--split=right",
        "--focus=true",
        "--shell=none",
        "--cwd",
        ws_path,
        "--json",
        "--",
        "nvim",
        "-u",
        "NONE",
        "+42",
        "--",
        expected_file,
    };
    try std.testing.expectEqual(expected_argv.len, split_argv.len);
    for (expected_argv, split_argv) |exp, actual| {
        try std.testing.expectEqualStrings(exp, actual);
    }
}

test "fake launcher supports helix colon line style and never retries on timeout" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.zig", .data = "const a = 1;\n" });

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try tmp.dir.realPath(io, &ws_buf)];
    const expected_arg = try std.fmt.allocPrint(alloc, "{s}/app.zig:19", .{ws_path});
    defer alloc.free(expected_arg);

    var env = try makeEnv(alloc, &.{
        .{ "REX_BLOCK", "block:anchor-hx" },
        .{ "REX_SERVER", "unix:///tmp/rex.sock" },
        .{ "EDITOR", "hx" },
    });
    defer env.deinit();

    var fake = FakeLauncher{
        .allocator = alloc,
        .inspect_stdout = "{\"block\":{\"block_id\":\"block:anchor-hx\",\"placement\":\"placed\"}}",
        .split_timed_out = true,
    };
    defer fake.deinit();

    var controller = try Controller.init(alloc, io, .{
        .environ_map = &env,
        .workspace_root = ws_path,
        .runner = fake.runner(),
    });
    defer controller.deinit();

    try std.testing.expect(try controller.resolveHostSync());
    const uri = try std.fmt.allocPrint(alloc, "file://{s}/app.zig#L19", .{ws_path});
    defer alloc.free(uri);

    try std.testing.expect((try controller.openFileAsync(uri, -1)) == null);
    const poll_res = try controller.waitForIdle();
    defer poll_res.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    const split_argv = fake.calls.items[1].argv;
    try std.testing.expectEqualStrings("hx", split_argv[split_argv.len - 3]);
    try std.testing.expectEqualStrings("--", split_argv[split_argv.len - 2]);
    try std.testing.expectEqualStrings(expected_arg, split_argv[split_argv.len - 1]);

    switch (poll_res.open_outcome.?) {
        .failed => |fail| {
            try std.testing.expect(fail.timed_out);
            try std.testing.expect(std.mem.indexOf(u8, fail.message, "not retrying") != null);
        },
        .opened => return error.TestUnexpectedResult,
    }
}

test "stale anchors, remote URIs, workspace escapes, symlink escapes, and malformed fragments never invoke rex split" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/ok.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "nope\n" });

    var ws_dir = try tmp.dir.openDir(io, "ws", .{});
    defer ws_dir.close(io);
    try ws_dir.symLink(io, "../secret.txt", "link.txt", .{});

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_path = ws_buf[0..try ws_dir.realPath(io, &ws_buf)];
    var secret_buf: [std.fs.max_path_bytes]u8 = undefined;
    const secret_path = secret_buf[0..try tmp.dir.realPathFile(io, "secret.txt", &secret_buf)];

    var env = try makeEnv(alloc, &.{
        .{ "REX_BLOCK", "block:stale-1" },
        .{ "REX_SERVER", "unix:///tmp/rex.sock" },
    });
    defer env.deinit();

    {
        var fake = FakeLauncher{
            .allocator = alloc,
            .inspect_exit_code = 3,
            .inspect_stderr = "Error: block target \"block:stale-1\" not found",
        };
        defer fake.deinit();

        var controller = try Controller.init(alloc, io, .{
            .environ_map = &env,
            .workspace_root = ws_path,
            .runner = fake.runner(),
        });
        defer controller.deinit();

        try std.testing.expect(!try controller.resolveHostSync());
        const ok_uri = try std.fmt.allocPrint(alloc, "file://{s}/ok.zig#L1", .{ws_path});
        defer alloc.free(ok_uri);

        const immediate_err = try controller.openFileAsync(ok_uri, -1);
        defer if (immediate_err) |m| alloc.free(m);
        try std.testing.expect(immediate_err != null);
        try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    }

    {
        var fake = FakeLauncher{
            .allocator = alloc,
            .inspect_stdout = "{\"block\":{\"block_id\":\"block:stale-1\",\"placement\":\"placed\"}}",
            .split_stdout = "{\"anchor_id\":\"block:stale-1\",\"block_ids\":[\"block:bad\"]}",
        };
        defer fake.deinit();

        var controller = try Controller.init(alloc, io, .{
            .environ_map = &env,
            .workspace_root = ws_path,
            .runner = fake.runner(),
        });
        defer controller.deinit();
        try std.testing.expect(try controller.resolveHostSync());

        const secret_uri = try std.fmt.allocPrint(alloc, "file://{s}", .{secret_path});
        defer alloc.free(secret_uri);
        const symlink_uri = try std.fmt.allocPrint(alloc, "file://{s}/link.txt", .{ws_path});
        defer alloc.free(symlink_uri);
        const bad_frag_uri = try std.fmt.allocPrint(alloc, "file://{s}/ok.zig#L0", .{ws_path});
        defer alloc.free(bad_frag_uri);

        const rejected_uris = [_][]const u8{
            "file://remote-host/etc/passwd",
            secret_uri,
            symlink_uri,
            bad_frag_uri,
            "https://example.com/ok.zig",
        };

        for (rejected_uris) |bad_uri| {
            try std.testing.expect((try controller.openFileAsync(bad_uri, -1)) == null);
            const res = try controller.waitForIdle();
            defer res.deinit(alloc);
            try std.testing.expect(res.open_outcome != null);
            try std.testing.expect(res.open_outcome.? == .failed);
        }

        try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    }
}
