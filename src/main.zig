const std = @import("std");
const builtin = @import("builtin");
const annotations_mod = @import("annotations.zig");
const app_mod = @import("app.zig");
const block_stream_mod = @import("block_stream.zig");
const chat_mod = @import("chat.zig");
const chatgpt_oauth_mod = @import("chatgpt_oauth.zig");
const chatgpt_provider_mod = @import("chatgpt_provider.zig");
const codeshape_mod = @import("codeshape.zig");
const codeshape_highlight_mod = @import("codeshape_highlight.zig");
const codemode_mod = @import("codemode.zig");
const commands_mod = @import("commands.zig");
const composer_mod = @import("composer.zig");
const config_mod = @import("config.zig");
const editor_mod = @import("editor.zig");
const event_log_mod = @import("event_log.zig");
const recall_mod = @import("recall.zig");
const instructions_mod = @import("instructions.zig");
const metrics_mod = @import("metrics.zig");
const openai_compat_mod = @import("openai_compat.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
const scroll_mod = @import("scroll.zig");
const stats_mod = @import("stats.zig");
const terminal_mod = @import("terminal.zig");
const tool_card_mod = @import("tool_card.zig");
const tools_mod = @import("tools.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const App = app_mod.App;
const ChatGptProvider = chatgpt_provider_mod.ChatGptProvider;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const Terminal = terminal_mod.Terminal;
const TurnWorker = chat_mod.TurnWorker;

pub const default_base_url = "http://localhost:8000/v1";
pub const default_model = "inkling-2-mini";
const spinner_tick_ms: i64 = 80;
const smooth_scroll_tick_ms: i32 = 16;
const wheel_scroll_lines: isize = 3;

fn loadProviderConfig(
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) openai_compat_mod.Config {
    return .{
        .base_url = environ_map.get("SIMPLEX_BASE_URL") orelse environ_map.get("SIMPLE_AGENT_BASE_URL") orelse cfg.base_url orelse default_base_url,
        .model = environ_map.get("SIMPLEX_MODEL") orelse environ_map.get("SIMPLE_AGENT_MODEL") orelse cfg.model orelse default_model,
        .api_key = environ_map.get("SIMPLEX_API_KEY") orelse environ_map.get("SIMPLE_AGENT_API_KEY") orelse cfg.api_key,
    };
}

fn loadOAuthConfig(environ_map: *const std.process.Environ.Map) chatgpt_oauth_mod.OAuthConfig {
    const port: u16 = if (environ_map.get("SIMPLEX_OAUTH_CALLBACK_PORT")) |raw|
        std.fmt.parseInt(u16, raw, 10) catch chatgpt_oauth_mod.default_callback_port
    else
        chatgpt_oauth_mod.default_callback_port;

    return .{
        .authorize_url = environ_map.get("SIMPLEX_OAUTH_AUTHORIZE_URL") orelse chatgpt_oauth_mod.default_authorize_url,
        .token_url = environ_map.get("SIMPLEX_OAUTH_TOKEN_URL") orelse chatgpt_oauth_mod.default_token_url,
        .redirect_uri = environ_map.get("SIMPLEX_OAUTH_REDIRECT_URI") orelse chatgpt_oauth_mod.default_redirect_uri,
        .callback_port = port,
    };
}

const CliCommand = enum {
    chat,
    config,
    login,
    login_no_browser,
    logout,
    status,
    help,
};

const EffortFlag = union(enum) {
    default,
    level: provider_mod.ReasoningEffort,
};

const ChatFlags = struct {
    layout: ?app_mod.LayoutMode = null,
    tool_reasoning: ?tool_card_mod.ToolReasoningMode = null,
    tool_reasoning_lines: ?usize = null,
    show_reasoning: ?bool = null,
    effort: ?EffortFlag = null,
};

const EffectiveOptions = struct {
    layout: app_mod.LayoutMode,
    tool_reasoning: tool_card_mod.ToolReasoningMode,
    tool_reasoning_lines: ?usize,
    show_reasoning: bool,
    effort: provider_mod.ReasoningEffort,
};

fn parseCliCommand(args: []const [:0]const u8) CliCommand {
    if (args.len <= 1) return .chat;
    const first = args[1];

    if (std.mem.eql(u8, first, "config")) return .config;
    if (std.mem.eql(u8, first, "login")) {
        return if (hasFlag(args[2..], "--no-browser")) .login_no_browser else .login;
    }
    if (std.mem.eql(u8, first, "logout")) return .logout;
    if (std.mem.eql(u8, first, "status")) return .status;
    if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        return .help;
    }
    if (std.mem.eql(u8, first, "auth") and args.len >= 3) {
        const sub = args[2];
        if (std.mem.eql(u8, sub, "login")) {
            return if (hasFlag(args[3..], "--no-browser")) .login_no_browser else .login;
        }
        if (std.mem.eql(u8, sub, "logout")) return .logout;
        if (std.mem.eql(u8, sub, "status")) return .status;
    }
    if (parseChatFlags(args[1..]) != null) return .chat;
    return .help;
}

fn consumeFlagValue(args: []const [:0]const u8, index: *usize, flag_name: []const u8) ?[]const u8 {
    const arg = args[index.*];
    if (std.mem.startsWith(u8, arg, flag_name)) {
        if (arg.len > flag_name.len and arg[flag_name.len] == '=') {
            return arg[flag_name.len + 1 ..];
        }
        if (arg.len == flag_name.len and index.* + 1 < args.len) {
            index.* += 1;
            return args[index.*];
        }
    }
    return null;
}

fn parseChatFlags(args: []const [:0]const u8) ?ChatFlags {
    var flags = ChatFlags{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (consumeFlagValue(args, &i, "--tool-reasoning")) |raw| {
            flags.tool_reasoning = tool_card_mod.ToolReasoningMode.parse(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--tool-reasoning-lines")) |raw| {
            flags.tool_reasoning_lines = config_mod.parseToolReasoningLines(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--layout")) |raw| {
            flags.layout = app_mod.LayoutMode.parse(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--effort")) |raw| {
            flags.effort = switch (config_mod.parseEffortSetting(raw)) {
                .default => .default,
                .level => |effort| .{ .level = effort },
                .invalid => return null,
            };
            continue;
        }
        if (std.mem.eql(u8, args[i], "--reasoning")) {
            flags.show_reasoning = true;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--no-reasoning")) {
            flags.show_reasoning = false;
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "--reasoning=")) {
            flags.show_reasoning = config_mod.parseBoolSetting(args[i]["--reasoning=".len..]) orelse return null;
            continue;
        }
        return null;
    }
    return flags;
}

fn resolveEffectiveOptions(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) EffectiveOptions {
    const layout = flags.layout orelse blk: {
        if (environ_map.get("SIMPLEX_LAYOUT")) |raw| {
            if (app_mod.LayoutMode.parse(raw)) |mode| break :blk mode;
        }
        break :blk cfg.layout orelse .codeshape;
    };

    const tool_reasoning = flags.tool_reasoning orelse blk: {
        if (environ_map.get("SIMPLEX_TOOL_REASONING")) |raw| {
            if (tool_card_mod.ToolReasoningMode.parse(raw)) |mode| break :blk mode;
        }
        break :blk cfg.tool_reasoning orelse .single_line;
    };

    const raw_lines = flags.tool_reasoning_lines orelse blk: {
        if (environ_map.get("SIMPLEX_TOOL_REASONING_LINES")) |raw| {
            if (config_mod.parseToolReasoningLines(raw)) |limit| break :blk limit;
        }
        break :blk cfg.tool_reasoning_lines;
    };
    const tool_reasoning_lines: ?usize = if (raw_lines) |n| (if (n > 0) n else null) else null;

    const effort: provider_mod.ReasoningEffort = if (flags.effort) |flag_effort|
        switch (flag_effort) {
            .default => config_mod.default_effort,
            .level => |level| level,
        }
    else if (environ_map.get("SIMPLEX_EFFORT")) |raw|
        switch (config_mod.parseEffortSetting(raw)) {
            .default => config_mod.default_effort,
            .level => |level| level,
            .invalid => cfg.effort orelse config_mod.default_effort,
        }
    else
        cfg.effort orelse config_mod.default_effort;

    const show_reasoning = flags.show_reasoning orelse blk: {
        if (environ_map.get("SIMPLEX_REASONING")) |raw| {
            if (config_mod.parseBoolSetting(raw)) |enabled| break :blk enabled;
        }
        break :blk cfg.reasoning orelse false;
    };

    return .{
        .layout = layout,
        .tool_reasoning = tool_reasoning,
        .tool_reasoning_lines = tool_reasoning_lines,
        .show_reasoning = show_reasoning,
        .effort = effort,
    };
}

fn hasFlag(args: []const [:0]const u8, flag: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

const ActiveProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    owned_model: ?[]u8 = null,
    inner: union(enum) {
        openai: OpenAiCompatProvider,
        chatgpt: ChatGptProvider,
    },

    fn chatProvider(self: *ActiveProvider) provider_mod.ChatProvider {
        return switch (self.inner) {
            .openai => |*p| p.chatProvider(),
            .chatgpt => |*p| p.chatProvider(),
        };
    }

    fn providerName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .openai => "openai",
            .chatgpt => "chatgpt",
        };
    }

    fn modelName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .openai => |*p| p.config.model,
            .chatgpt => |*p| p.config.model,
        };
    }

    fn setModel(self: *ActiveProvider, new_model: []const u8) error{OutOfMemory}!void {
        const duped = try self.allocator.dupe(u8, new_model);
        if (self.owned_model) |prev| self.allocator.free(prev);
        self.owned_model = duped;
        switch (self.inner) {
            .openai => |*p| p.config.model = duped,
            .chatgpt => |*p| p.config.model = duped,
        }
    }

    fn setModelErased(ctx: *anyopaque, new_model: []const u8) error{OutOfMemory}!void {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        try self.setModel(new_model);
    }

    fn listModelsErased(ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[][]u8 {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        return switch (self.inner) {
            .openai => null,
            .chatgpt => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
        };
    }

    fn deinit(self: *ActiveProvider) void {
        if (self.owned_model) |prev| self.allocator.free(prev);
        switch (self.inner) {
            .openai => {},
            .chatgpt => |*p| p.deinit(),
        }
    }
};

fn selectProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
) !ActiveProvider {
    const requested = environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider;
    const has_explicit_base_url = environ_map.get("SIMPLEX_BASE_URL") != null or
        environ_map.get("SIMPLE_AGENT_BASE_URL") != null or
        cfg.base_url != null;

    const want_chatgpt = if (requested) |name|
        std.ascii.eqlIgnoreCase(name, "chatgpt")
    else
        !has_explicit_base_url;

    if (want_chatgpt) {
        if (auth_path) |path| {
            if (try chatgpt_oauth_mod.loadCredentials(allocator, io, path)) |creds| {
                const model = environ_map.get("SIMPLEX_MODEL") orelse environ_map.get("SIMPLE_AGENT_MODEL") orelse cfg.model orelse chatgpt_provider_mod.default_model;
                const endpoint = environ_map.get("SIMPLEX_CHATGPT_ENDPOINT") orelse chatgpt_provider_mod.default_endpoint;
                return .{
                    .allocator = allocator,
                    .io = io,
                    .inner = .{ .chatgpt = ChatGptProvider.init(allocator, .{
                        .endpoint = endpoint,
                        .model = model,
                        .oauth_config = loadOAuthConfig(environ_map),
                        .auth_path = path,
                    }, creds) },
                };
            }
        }
        if (requested != null) {
            try printStderr(io, "Not logged in to ChatGPT. Run `simplex-agent login` first.\n");
            return error.NotLoggedIn;
        }
    }

    return .{
        .allocator = allocator,
        .io = io,
        .inner = .{ .openai = OpenAiCompatProvider.init(loadProviderConfig(environ_map, cfg)) },
    };
}

fn printStdout(io: std.Io, text: []const u8) !void {
    const stdout = std.Io.File.stdout();
    var buf: [1024]u8 = undefined;
    var writer = stdout.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn printStderr(io: std.Io, text: []const u8) !void {
    const stderr = std.Io.File.stderr();
    var buf: [1024]u8 = undefined;
    var writer = stderr.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn runConfigCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) !void {
    if (sub_args.len == 0 or (sub_args.len == 1 and std.mem.eql(u8, sub_args[0], "show"))) {
        const cfg = try config_mod.loadForWorkspace(allocator, io, environ_map);
        defer cfg.deinit(allocator);
        const opts = resolveEffectiveOptions(.{}, environ_map, &cfg);

        var lines_buf: [24]u8 = undefined;
        const lines_label = if (opts.tool_reasoning_lines) |limit|
            std.fmt.bufPrint(&lines_buf, "{d}", .{limit}) catch "unlimited"
        else
            "unlimited";

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        const header = try std.fmt.allocPrint(
            allocator,
            "layout = {s}\nreasoning = {s}\ntool_reasoning = {s}\ntool_reasoning_lines = {s}\neffort = {s}\nprovider = {s}\nmodel = {s}\nbase_url = {s}\n",
            .{
                @tagName(opts.layout),
                if (opts.show_reasoning) "on" else "off",
                opts.tool_reasoning.name(),
                lines_label,
                opts.effort.wireName(),
                environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider orelse "auto",
                environ_map.get("SIMPLEX_MODEL") orelse cfg.model orelse "default",
                environ_map.get("SIMPLEX_BASE_URL") orelse cfg.base_url orelse default_base_url,
            },
        );
        defer allocator.free(header);
        try out.appendSlice(allocator, header);
        if (cfg.paths.len > 0) {
            try out.appendSlice(allocator, "\nLoaded files:\n");
            for (cfg.paths) |path| {
                try out.appendSlice(allocator, "  ");
                try out.appendSlice(allocator, path);
                try out.append(allocator, '\n');
            }
        } else {
            try out.appendSlice(allocator, "\nLoaded files: (none)\n");
        }
        try printStdout(io, out.items);
        return;
    }

    const action = sub_args[0];
    if (std.mem.eql(u8, action, "set") or std.mem.eql(u8, action, "unset")) {
        var idx: usize = 1;
        var scope: config_mod.Scope = .global;
        if (idx < sub_args.len and (std.mem.eql(u8, sub_args[idx], "--local") or std.mem.eql(u8, sub_args[idx], "--project"))) {
            scope = .local;
            idx += 1;
        } else if (idx < sub_args.len and std.mem.eql(u8, sub_args[idx], "--global")) {
            scope = .global;
            idx += 1;
        }

        const is_set = std.mem.eql(u8, action, "set");
        const needed: usize = if (is_set) 2 else 1;
        if (sub_args.len - idx != needed) {
            try printStderr(io, "Usage: simplex-agent config set [--local] <key> <value> | unset [--local] <key>\n");
            return error.InvalidArguments;
        }

        const key = sub_args[idx];
        const maybe_val: ?[]const u8 = if (is_set) sub_args[idx + 1] else null;
        const target_path = switch (scope) {
            .global => try config_mod.resolveGlobalConfigPath(allocator, environ_map) orelse return error.MissingHomeDirectory,
            .local => try config_mod.resolveLocalConfigPath(allocator, io),
        };
        defer allocator.free(target_path);

        try config_mod.setKeyInFile(allocator, io, target_path, key, maybe_val);
        const msg = if (maybe_val) |val|
            try std.fmt.allocPrint(allocator, "Saved {s} = {s} ({s})\n", .{ key, val, target_path })
        else
            try std.fmt.allocPrint(allocator, "Unset {s} ({s})\n", .{ key, target_path });
        defer allocator.free(msg);
        try printStdout(io, msg);
        return;
    }

    try printStderr(io, "Usage: simplex-agent config [show | set [--local] <key> <value> | unset [--local] <key>]\n");
    return error.InvalidArguments;
}

const ConfigStore = struct {
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    fn setErased(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        scope: config_mod.Scope,
        key: []const u8,
        maybe_value: ?[]const u8,
    ) anyerror![]u8 {
        const self: *ConfigStore = @ptrCast(@alignCast(ctx));
        const path = switch (scope) {
            .global => try config_mod.resolveGlobalConfigPath(allocator, self.environ_map) orelse return error.MissingHomeDirectory,
            .local => try config_mod.resolveLocalConfigPath(allocator, self.io),
        };
        errdefer allocator.free(path);
        try config_mod.setKeyInFile(allocator, self.io, path, key, maybe_value);
        return path;
    }
};

fn runAuthCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    command: CliCommand,
) !void {
    if (command == .help) {
        try printStdout(io,
            \\simplex-agent - terminal AI chat
            \\
            \\Usage:
            \\  simplex-agent                              Start interactive chat
            \\  simplex-agent --help / -h                  Show this help message and exit
            \\  simplex-agent --layout <mode>              Set layout (ordinary, clause_breaks, codeshape, calm)
            \\  simplex-agent --reasoning / --no-reasoning Show or hide model reasoning
            \\  simplex-agent --tool-reasoning <mode>      Set tool reasoning (single_line, codeshape)
            \\  simplex-agent --tool-reasoning-lines <n>   Max collapsed reasoning lines (0 = unlimited)
            \\  simplex-agent --effort <level>             Set reasoning effort (none, minimal, low, medium, high, xhigh)
            \\  simplex-agent config [set|unset] [...]     Show or edit .simplex/config.json
            \\  simplex-agent login                        Sign in with ChatGPT OAuth
            \\  simplex-agent login --no-browser           Print OAuth URL without opening browser
            \\  simplex-agent status                       Show ChatGPT OAuth status
            \\  simplex-agent logout                       Remove stored ChatGPT credentials
            \\
            \\Environment:
            \\  SIMPLEX_LAYOUT=ordinary|clause_breaks|codeshape|calm
            \\  SIMPLEX_REASONING=on|off
            \\  SIMPLEX_TOOL_REASONING=single_line|codeshape
            \\  SIMPLEX_TOOL_REASONING_LINES=<n>
            \\  SIMPLEX_EFFORT=none|minimal|low|medium|high|xhigh
            \\  SIMPLEX_HOME=/path/to/global/simplex/dir
            \\  SIMPLEX_AGENTS_FILE=/path/to/extra/AGENTS.md
            \\
        );
        return;
    }

    const auth_path = try chatgpt_oauth_mod.resolveAuthPath(allocator, environ_map);
    defer allocator.free(auth_path);

    switch (command) {
        .login, .login_no_browser => {
            const oauth_config = loadOAuthConfig(environ_map);
            const creds = try chatgpt_oauth_mod.loginInteractive(
                allocator,
                io,
                oauth_config,
                auth_path,
                command == .login,
            );
            defer creds.deinit(allocator);

            const summary = if (creds.email) |email|
                try std.fmt.allocPrint(allocator, "Signed in to ChatGPT as {s}. Credentials saved to {s}\n", .{ email, auth_path })
            else if (creds.account_id) |account_id|
                try std.fmt.allocPrint(allocator, "Signed in to ChatGPT (account {s}). Credentials saved to {s}\n", .{ account_id, auth_path })
            else
                try std.fmt.allocPrint(allocator, "Signed in to ChatGPT. Credentials saved to {s}\n", .{auth_path});
            defer allocator.free(summary);
            try printStdout(io, summary);
        },
        .logout => {
            const removed = try chatgpt_oauth_mod.deleteCredentials(io, auth_path);
            if (removed) {
                const msg = try std.fmt.allocPrint(allocator, "Removed ChatGPT credentials at {s}\n", .{auth_path});
                defer allocator.free(msg);
                try printStdout(io, msg);
            } else {
                try printStdout(io, "Not signed in.\n");
            }
        },
        .status => {
            const maybe_creds = try chatgpt_oauth_mod.loadCredentials(allocator, io, auth_path);
            if (maybe_creds) |creds| {
                defer creds.deinit(allocator);
                const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
                const token_state = if (creds.isExpired(now_ms, chatgpt_oauth_mod.refresh_leeway_ms)) "expired (will auto-refresh)" else "active";
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ChatGPT OAuth: signed in ({s})\nAccount: {s}\nEmail: {s}\nFile: {s}\n",
                    .{
                        token_state,
                        creds.account_id orelse "unknown",
                        creds.email orelse "unknown",
                        auth_path,
                    },
                );
                defer allocator.free(msg);
                try printStdout(io, msg);
            } else {
                try printStdout(io, "ChatGPT OAuth: not signed in. Run `simplex-agent login`.\n");
            }
        },
        .chat, .config, .help => unreachable,
    }
}

fn toMouseAction(kind: terminal_mod.MouseKind) app_mod.MouseAction {
    return switch (kind) {
        .press => .press,
        .drag => .drag,
        .release => .release,
    };
}

const LoopOutcome = struct {
    quit: bool = false,
    dirty: bool = false,
};

const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: provider_mod.ChatProvider,
    active_provider: ?*ActiveProvider = null,
    instruction_paths: []const []const u8 = &.{},
    config_paths: []const []const u8 = &.{},
    config_store: ?*ConfigStore = null,
    stats_registry_path: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    terminal: ?*Terminal = null,
    editor_cmd_override: ?[]const u8 = null,
    app: *App,
    session: *Session,
    worker: *TurnWorker,
    screen: *Screen,
    window: app_mod.Window,
    last_spinner_ms: i64,

    fn nextPollTimeoutMs(self: *const Runtime) i32 {
        if (self.app.isScrolling()) return smooth_scroll_tick_ms;
        if (self.worker.isBusy()) return @intCast(spinner_tick_ms);
        return -1;
    }

    fn handleEvent(self: *Runtime, event: terminal_mod.Event) !LoopOutcome {
        var outcome = LoopOutcome{};
        switch (event) {
            .quit => {
                if (try self.worker.cancel(self.session, self.app)) {
                    outcome.dirty = true;
                } else {
                    outcome.quit = true;
                }
            },
            .escape => {
                if (try self.worker.cancel(self.session, self.app)) {
                    outcome.dirty = true;
                } else if (self.app.clearSelection() or self.app.discardPendingAnnotations()) {
                    outcome.dirty = true;
                } else if (self.app.scrollToBottom(self.window)) {
                    outcome.dirty = true;
                }
            },
            .mouse => |mouse| {
                if (!self.worker.isBusy()) {
                    if (self.app.handleMouse(self.window, toMouseAction(mouse.kind), mouse.row, mouse.col)) {
                        outcome.dirty = true;
                    }
                }
            },
            .scroll => |direction| {
                if ((direction == .up_line or direction == .down_line) and
                    !self.app.hasSelection() and
                    self.app.isChatMultiline(self.window))
                {
                    const delta: isize = if (direction == .up_line) -1 else 1;
                    if (self.app.moveCursorVertical(self.window, delta)) {
                        outcome.dirty = true;
                    }
                } else {
                    const moved = switch (direction) {
                        .up_line => self.app.scrollBy(self.window, -1),
                        .down_line => self.app.scrollBy(self.window, 1),
                        .up_wheel => self.app.smoothScrollBy(self.window, -wheel_scroll_lines),
                        .down_wheel => self.app.smoothScrollBy(self.window, wheel_scroll_lines),
                        .up_page => self.app.scrollPage(self.window, false),
                        .down_page => self.app.scrollPage(self.window, true),
                        .top => self.app.scrollToTop(self.window),
                        .bottom => self.app.scrollToBottom(self.window),
                    };
                    if (moved) outcome.dirty = true;
                }
            },
            .wake => {
                if (try self.worker.pollCompletion(self.session, self.app)) {
                    outcome.dirty = true;
                }
            },
            .tick => {
                if (self.app.stepScroll(self.window)) {
                    outcome.dirty = true;
                }
                if (self.worker.isBusy()) {
                    const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                    if (self.app.tickToolCards(now_ms)) {
                        outcome.dirty = true;
                    }
                    if (now_ms - self.last_spinner_ms >= spinner_tick_ms) {
                        self.app.advanceSpinner();
                        self.last_spinner_ms = now_ms;
                        outcome.dirty = true;
                    }
                }
            },
            .toggle_tools => {
                if (self.app.toggleToolsExpanded()) {
                    outcome.dirty = true;
                }
            },
            .open_editor => {
                if (!self.app.hasSelection()) {
                    const initial = try self.app.expandPendingText(self.allocator);
                    defer self.allocator.free(initial);

                    if (self.terminal) |term| {
                        screen_mod.suspendAltScreen(self.io) catch {};
                        term.suspendRawMode();
                    }
                    defer if (self.terminal) |term| {
                        term.resumeRawMode();
                        screen_mod.resumeAltScreen(self.io) catch {};
                        self.window = term.windowSize();
                        self.screen.invalidate();
                    };

                    const edited = if (self.editor_cmd_override) |cmd|
                        editor_mod.editTextWithCommand(
                            self.allocator,
                            self.io,
                            cmd,
                            editor_mod.resolveTempDir(self.environ_map),
                            initial,
                        )
                    else
                        editor_mod.editText(self.allocator, self.io, self.environ_map, initial);

                    if (edited) |text| {
                        defer self.allocator.free(text);
                        self.app.replacePendingText(text);
                    } else |err| {
                        const notice = switch (err) {
                            error.EditorExitedNonZero => "External editor exited with non-zero status; prompt unchanged.",
                            error.SpawnFailed => "Could not launch external editor; prompt unchanged.",
                            else => "External editor failed; prompt unchanged.",
                        };
                        try self.app.appendEntry(.literal, notice);
                    }
                    outcome.dirty = true;
                }
            },
            .paste_start => {
                self.app.beginPaste();
            },
            .paste_end => {
                if (try self.app.finishPaste()) {
                    outcome.dirty = true;
                }
            },
            .paste_clipboard => {
                if (readClipboard(self.allocator, self.io)) |text| {
                    defer self.allocator.free(text);
                    if (try self.app.addPastedText(text)) {
                        outcome.dirty = true;
                    }
                }
            },
            .resized => |new_window| {
                self.window = new_window;
                self.screen.invalidate();
                outcome.dirty = true;
            },
            .submit => {
                if (!self.app.hasSelection() and self.app.replaceTrailingBackslashWithNewline()) {
                    outcome.dirty = true;
                } else if (self.worker.isBusy()) {
                    const pending = std.mem.trim(u8, self.app.pendingText(), " \t\r\n");
                    if (pending.len > 0 and pending[0] != '/') {
                        const expanded = try self.app.expandPendingText(self.allocator);
                        defer self.allocator.free(expanded);
                        const enqueued = self.worker.enqueueUserMessage(expanded) catch |err| switch (err) {
                            error.EventLogWriteFailed => {
                                try self.app.appendEntry(.literal, chat_mod.log_write_message);
                                return .{ .dirty = true };
                            },
                            else => |other| return other,
                        };
                        if (enqueued) {
                            self.session.reasoning_entry_index = null;
                            self.session.streaming_entry_index = null;
                            try self.app.send();
                            outcome.dirty = true;
                        } else {
                            _ = try self.worker.pollCompletion(self.session, self.app);
                            if (try self.worker.start(self.io, self.session, self.app, self.provider)) {
                                self.last_spinner_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                                outcome.dirty = true;
                            }
                        }
                    }
                } else {
                    if (self.app.hasSelection()) {
                        if (try self.app.pinSelectionNote()) {
                            outcome.dirty = true;
                        }
                    } else {
                        const cmd_ctx = commands_mod.Context{
                            .allocator = self.allocator,
                            .app = self.app,
                            .session = self.session,
                            .provider_name = if (self.active_provider) |p| p.providerName() else "custom",
                            .model_name = if (self.active_provider) |p| p.modelName() else default_model,
                            .instruction_paths = self.instruction_paths,
                            .config_paths = self.config_paths,
                            .set_model = if (self.active_provider) |p| .{ .ctx = p, .set = ActiveProvider.setModelErased } else null,
                            .list_models = if (self.active_provider) |p| .{ .ctx = p, .list = ActiveProvider.listModelsErased } else null,
                            .set_config = if (self.config_store) |s| .{ .ctx = s, .set = ConfigStore.setErased } else null,
                            .stats_registry_path = self.stats_registry_path,
                        };
                        switch (try commands_mod.tryExecute(cmd_ctx, self.app.pendingText())) {
                            .handled => outcome.dirty = true,
                            .quit => outcome.quit = true,
                            .not_a_command => {
                                if (try self.worker.start(self.io, self.session, self.app, self.provider)) {
                                    self.last_spinner_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                                    outcome.dirty = true;
                                }
                            },
                        }
                    }
                }
            },
            .backspace => {
                self.app.backspace();
                outcome.dirty = true;
            },
            .delete_forward => {
                if (self.app.deleteForward()) outcome.dirty = true;
            },
            .delete_word => {
                if (self.app.deleteWordBackward()) outcome.dirty = true;
            },
            .kill_line => {
                if (self.app.killToLineStart()) outcome.dirty = true;
            },
            .cursor_left => {
                if (self.app.moveCursorLeft()) outcome.dirty = true;
            },
            .cursor_right => {
                if (self.app.moveCursorRight()) outcome.dirty = true;
            },
            .cursor_home => {
                if (self.app.moveCursorLineStart()) outcome.dirty = true;
            },
            .cursor_end => {
                if (self.app.moveCursorLineEnd()) outcome.dirty = true;
            },
            .char => |byte| {
                self.app.addPendingByte(byte);
                outcome.dirty = true;
            },
            .ignored => {},
        }
        return outcome;
    }

    fn processBatch(self: *Runtime, terminal: *Terminal, first_event: terminal_mod.Event) !LoopOutcome {
        var outcome = try self.handleEvent(first_event);
        while (!outcome.quit) {
            const queued = terminal.tryNextBufferedEvent() orelse break;
            const next = try self.handleEvent(queued);
            outcome.dirty = outcome.dirty or next.dirty;
            outcome.quit = outcome.quit or next.quit;
        }
        return outcome;
    }

    fn render(self: *Runtime) !void {
        try self.screen.render(self.io, self.app, self.window);
    }
};

fn readClipboard(allocator: std.mem.Allocator, io: std.Io) ?[]u8 {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{"pbpaste"},
        .linux => &.{ "xclip", "-o", "-selection", "clipboard" },
        else => return null,
    };

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (child.stdout) |stdout_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        while (out.items.len < app_mod.max_pending) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            const take = @min(chunk.len, app_mod.max_pending - out.items.len);
            out.appendSlice(allocator, chunk[0..take]) catch break;
            reader.interface.toss(take);
        }
    }

    _ = child.wait(io) catch {};
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = parseCliCommand(args);
    if (command == .config) {
        try runConfigCommand(allocator, io, init.environ_map, if (args.len > 2) args[2..] else &.{});
        return;
    }
    if (command != .chat) {
        try runAuthCommand(allocator, io, init.environ_map, command);
        return;
    }

    const loaded_config = try config_mod.loadForWorkspace(allocator, io, init.environ_map);
    defer loaded_config.deinit(allocator);

    const auth_path = chatgpt_oauth_mod.resolveAuthPath(allocator, init.environ_map) catch null;
    defer if (auth_path) |path| allocator.free(path);

    var active_provider = try selectProvider(allocator, io, init.environ_map, &loaded_config, auth_path);
    defer active_provider.deinit();
    const provider = active_provider.chatProvider();

    const chat_flags = if (args.len > 1) parseChatFlags(args[1..]) orelse ChatFlags{} else ChatFlags{};
    const opts = resolveEffectiveOptions(chat_flags, init.environ_map, &loaded_config);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(init.environ_map.get("NO_COLOR") == null);
    app.setLayoutMode(opts.layout);
    app.setToolReasoningMode(opts.tool_reasoning);
    app.setToolReasoningLines(opts.tool_reasoning_lines);
    app.setShowReasoning(opts.show_reasoning);
    try app.setModelLabel(active_provider.modelName());
    app.setEffortLabel(opts.effort.wireName());

    const loaded_instructions = try instructions_mod.loadForWorkspace(
        allocator,
        io,
        tools_mod.default_system_prompt,
        init.environ_map,
    );
    defer loaded_instructions.deinit(allocator);

    var session = Session.init(allocator);
    defer session.deinit();
    session.system_prompt = loaded_instructions.system_prompt;
    session.provider_name = active_provider.providerName();
    session.tools = tools_mod.toolsForMode(opts.tool_reasoning);
    session.reasoning_effort = opts.effort;

    var journal = event_log_mod.SessionWriter.openWithMeta(allocator, io, .cwd(), .{
        .provider = active_provider.providerName(),
        .model = active_provider.modelName(),
        .effort = opts.effort.wireName(),
        .layout = @tagName(opts.layout),
    }) catch |err| {
        std.log.err("cannot open .simplex/sessions/: {s}", .{@errorName(err)});
        return err;
    };
    defer journal.close();
    try session.attachJournal(&app, &journal);

    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var screen = Screen.init(allocator);
    defer screen.deinit();

    var config_store = ConfigStore{
        .io = io,
        .environ_map = init.environ_map,
    };

    {
        var terminal = try Terminal.init();
        defer terminal.deinit();

        const stats_registry_path = try stats_mod.resolveRegistryPath(allocator, init.environ_map);
        defer if (stats_registry_path) |p| allocator.free(p);

        var runtime = Runtime{
            .allocator = allocator,
            .io = io,
            .provider = provider,
            .active_provider = &active_provider,
            .instruction_paths = loaded_instructions.paths,
            .config_paths = loaded_config.paths,
            .config_store = &config_store,
            .stats_registry_path = stats_registry_path,
            .environ_map = init.environ_map,
            .terminal = &terminal,
            .app = &app,
            .session = &session,
            .worker = &worker,
            .screen = &screen,
            .window = terminal.windowSize(),
            .last_spinner_ms = std.Io.Clock.awake.now(io).toMilliseconds(),
        };

        try screen_mod.enterAltScreen(io);
        defer screen_mod.leaveAltScreenAndPrintViewport(io, &app, runtime.window) catch {};

        try runtime.render();

        while (try terminal.nextEvent(worker.wakeFd(), runtime.nextPollTimeoutMs())) |first_event| {
            const outcome = try runtime.processBatch(&terminal, first_event);
            if (outcome.quit) break;
            if (outcome.dirty) try runtime.render();
        }
    }

    if (worker.hasInFlightThreads()) {
        std.process.exit(0);
    }
}

test "escape clears selection, discards annotations, jumps back to bottom, and never quits" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    try app.appendEntry(.user_prose, "show lines");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n```");

    var session = Session.init(allocator);
    defer session.deinit();
    session.system_prompt = tools_mod.default_system_prompt;
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    var screen = Screen.init(allocator);
    defer screen.deinit();

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = default_base_url,
        .model = default_model,
    });
    const window = app_mod.Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .provider = concrete.chatProvider(),
        .app = &app,
        .session = &session,
        .worker = &worker,
        .screen = &screen,
        .window = window,
        .last_spinner_ms = 0,
    };

    _ = app.handleMouse(window, .press, 3, 0);
    _ = app.handleMouse(window, .drag, 3, 1);
    _ = app.handleMouse(window, .release, 3, 1);
    for ("note") |b| app.addPendingByte(b);
    try std.testing.expect(try app.pinSelectionNote());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    _ = app.handleMouse(window, .press, 3, 0);
    _ = app.handleMouse(window, .drag, 3, 1);
    _ = app.handleMouse(window, .release, 3, 1);
    try std.testing.expect(app.hasSelection());

    const first_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(first_esc.dirty and !first_esc.quit);
    try std.testing.expect(!app.hasSelection());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    const second_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(second_esc.dirty and !second_esc.quit);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    const third_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(third_esc.dirty and !third_esc.quit);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));

    const fourth_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(!fourth_esc.dirty and !fourth_esc.quit);
}

test "parses --tool-reasoning CLI flags for chat mode and rejects invalid values" {
    const split_args = [_][:0]const u8{ "simplex-agent", "--tool-reasoning", "codeshape", "--tool-reasoning-lines=3" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&split_args));
    const parsed_split = parseChatFlags(split_args[1..]).?;
    try std.testing.expectEqual(tool_card_mod.ToolReasoningMode.codeshape, parsed_split.tool_reasoning.?);
    try std.testing.expectEqual(@as(usize, 3), parsed_split.tool_reasoning_lines.?);

    const eq_args = [_][:0]const u8{ "simplex-agent", "--tool-reasoning=single_line", "--layout", "ordinary" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&eq_args));
    const parsed_eq = parseChatFlags(eq_args[1..]).?;
    try std.testing.expectEqual(tool_card_mod.ToolReasoningMode.single_line, parsed_eq.tool_reasoning.?);
    try std.testing.expectEqual(app_mod.LayoutMode.ordinary, parsed_eq.layout.?);

    const bad_args = [_][:0]const u8{ "simplex-agent", "--tool-reasoning", "invalid" };
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&bad_args));

    const effort_args = [_][:0]const u8{ "simplex-agent", "--effort", "high" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&effort_args));
    try std.testing.expectEqual(provider_mod.ReasoningEffort.high, parseChatFlags(effort_args[1..]).?.effort.?.level);
}

test "Ctrl-G expands pasted prompt into external editor, pipes edits back, and preserves draft on failure" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    var screen = Screen.init(allocator);
    defer screen.deinit();

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = default_base_url,
        .model = default_model,
    });

    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .provider = concrete.chatProvider(),
        .editor_cmd_override = "sh -c 'orig=$(cat \"$1\"); printf \"%s\\nedited in vim\\n\" \"$orig\" > \"$1\"' _",
        .app = &app,
        .session = &session,
        .worker = &worker,
        .screen = &screen,
        .window = .{ .rows = 24, .cols = 80 },
        .last_spinner_ms = 0,
    };

    _ = app.addPendingSlice("intro: ");
    _ = try app.addPastedText("line1\nline2");

    const ok_outcome = try runtime.handleEvent(.open_editor);
    try std.testing.expect(ok_outcome.dirty and !ok_outcome.quit);
    try std.testing.expectEqualStrings("intro: line1\nline2\nedited in vim", app.pendingText());
    try std.testing.expectEqual(@as(usize, 0), app.composer.pasted_blocks.items.len);
    try std.testing.expectEqual(app.pendingText().len, app.composer.cursor);

    runtime.editor_cmd_override = "sh -c 'printf \"discarded\" > \"$1\"; exit 1' _";
    const fail_outcome = try runtime.handleEvent(.open_editor);
    try std.testing.expect(fail_outcome.dirty and !fail_outcome.quit);
    try std.testing.expectEqualStrings("intro: line1\nline2\nedited in vim", app.pendingText());
    try std.testing.expect(std.mem.indexOf(u8, app.copyLatest().?, "prompt unchanged") != null);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(annotations_mod);
    std.testing.refAllDecls(app_mod);
    std.testing.refAllDecls(block_stream_mod);
    std.testing.refAllDecls(chat_mod);
    std.testing.refAllDecls(chatgpt_oauth_mod);
    std.testing.refAllDecls(chatgpt_provider_mod);
    std.testing.refAllDecls(codeshape_mod);
    std.testing.refAllDecls(codeshape_highlight_mod);
    std.testing.refAllDecls(codemode_mod);
    std.testing.refAllDecls(commands_mod);
    std.testing.refAllDecls(composer_mod);
    std.testing.refAllDecls(config_mod);
    std.testing.refAllDecls(editor_mod);
    std.testing.refAllDecls(event_log_mod);
    std.testing.refAllDecls(recall_mod);
    std.testing.refAllDecls(instructions_mod);
    std.testing.refAllDecls(metrics_mod);
    std.testing.refAllDecls(openai_compat_mod);
    std.testing.refAllDecls(provider_mod);
    std.testing.refAllDecls(screen_mod);
    std.testing.refAllDecls(scroll_mod);
    std.testing.refAllDecls(stats_mod);
    std.testing.refAllDecls(terminal_mod);
    std.testing.refAllDecls(tool_card_mod);
    std.testing.refAllDecls(tools_mod);
    std.testing.refAllDecls(wake_pipe_mod);
}
