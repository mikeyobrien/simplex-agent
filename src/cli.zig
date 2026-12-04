const std = @import("std");
const chatgpt_oauth_mod = @import("providers/chatgpt_oauth.zig");
const chatgpt_provider_mod = @import("providers/chatgpt_provider.zig");
const codeshape_mod = @import("codeshape/codeshape.zig");
const config_mod = @import("config.zig");
const openai_compat_mod = @import("providers/openai_compat.zig");
const provider_mod = @import("providers/provider.zig");
const tool_card_mod = @import("tui/tool_card.zig");

const ChatGptProvider = chatgpt_provider_mod.ChatGptProvider;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;

pub const default_base_url = "http://localhost:8000/v1";
pub const default_model = "inkling-2-mini";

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

pub const CliCommand = enum {
    chat,
    config,
    mcp_serve,
    login,
    login_no_browser,
    logout,
    status,
    help,
};

pub const EffortFlag = union(enum) {
    default,
    level: provider_mod.ReasoningEffort,
};

pub const ChatFlags = struct {
    layout: ?codeshape_mod.LayoutMode = null,
    tool_reasoning: ?tool_card_mod.ToolReasoningMode = null,
    tool_reasoning_lines: ?usize = null,
    show_reasoning: ?bool = null,
    effort: ?EffortFlag = null,
    provider: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
};

pub const EffectiveOptions = struct {
    layout: codeshape_mod.LayoutMode,
    tool_reasoning: tool_card_mod.ToolReasoningMode,
    tool_reasoning_lines: ?usize,
    show_reasoning: bool,
    effort: provider_mod.ReasoningEffort,
};

pub fn parseCliCommand(args: []const [:0]const u8) CliCommand {
    if (args.len <= 1) return .chat;
    const first = args[1];

    if (std.mem.eql(u8, first, "config")) return .config;
    if (std.mem.eql(u8, first, "mcp")) {
        if (args.len == 3 and std.mem.eql(u8, args[2], "serve")) return .mcp_serve;
        return .help;
    }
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

pub fn parseChatFlags(args: []const [:0]const u8) ?ChatFlags {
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
            flags.layout = codeshape_mod.LayoutMode.parse(raw) orelse return null;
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
        if (consumeFlagValue(args, &i, "--provider")) |raw| {
            if (!isValidProviderName(raw)) return null;
            flags.provider = raw;
            continue;
        }
        if (consumeFlagValue(args, &i, "--prompt") orelse consumeFlagValue(args, &i, "-p")) |raw| {
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.prompt = raw;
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

pub fn resolveEffectiveOptions(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) EffectiveOptions {
    const layout = flags.layout orelse blk: {
        if (environ_map.get("SIMPLEX_LAYOUT")) |raw| {
            if (codeshape_mod.LayoutMode.parse(raw)) |mode| break :blk mode;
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

pub const ActiveProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    owned_model: ?[]u8 = null,
    inner: union(enum) {
        openai: OpenAiCompatProvider,
        chatgpt: ChatGptProvider,
    },

    pub fn chatProvider(self: *ActiveProvider) provider_mod.ChatProvider {
        return switch (self.inner) {
            .openai => |*p| p.chatProvider(),
            .chatgpt => |*p| p.chatProvider(),
        };
    }

    pub fn providerName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .openai => "openai",
            .chatgpt => "chatgpt",
        };
    }

    pub fn modelName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .openai => |*p| p.config.model,
            .chatgpt => |*p| p.config.model,
        };
    }

    pub fn setModel(self: *ActiveProvider, new_model: []const u8) error{OutOfMemory}!void {
        const duped = try self.allocator.dupe(u8, new_model);
        if (self.owned_model) |prev| self.allocator.free(prev);
        self.owned_model = duped;
        switch (self.inner) {
            .openai => |*p| p.config.model = duped,
            .chatgpt => |*p| p.config.model = duped,
        }
    }

    pub fn setModelErased(ctx: *anyopaque, new_model: []const u8) error{OutOfMemory}!void {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        try self.setModel(new_model);
    }

    pub fn listModelsErased(ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[][]u8 {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        return switch (self.inner) {
            .openai => null,
            .chatgpt => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
        };
    }

    pub fn deinit(self: *ActiveProvider) void {
        if (self.owned_model) |prev| self.allocator.free(prev);
        switch (self.inner) {
            .openai => {},
            .chatgpt => |*p| p.deinit(),
        }
    }
};

pub fn isAgyProviderName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "agy") or std.ascii.eqlIgnoreCase(name, "agy-acp");
}

pub fn isValidProviderName(name: []const u8) bool {
    return isAgyProviderName(name) or
        std.ascii.eqlIgnoreCase(name, "chatgpt") or
        std.ascii.eqlIgnoreCase(name, "openai") or
        std.ascii.eqlIgnoreCase(name, "auto");
}

pub fn wantsAgyProvider(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) bool {
    const raw = flags.provider orelse environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider orelse return false;
    return isAgyProviderName(raw);
}

pub fn selectProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
) !ActiveProvider {
    return selectProviderWithOverride(allocator, io, environ_map, cfg, auth_path, null);
}

pub fn selectProviderWithOverride(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
    provider_override: ?[]const u8,
) !ActiveProvider {
    const raw_requested = provider_override orelse environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider;
    const requested: ?[]const u8 = if (raw_requested) |name|
        if (isAgyProviderName(name) or std.ascii.eqlIgnoreCase(name, "auto")) null else name
    else
        null;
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

pub fn runConfigCommand(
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

pub const ConfigStore = struct {
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    pub fn setErased(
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

pub fn runAuthCommand(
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
            \\  simplex-agent --provider <name>            Set provider (agy, chatgpt, openai, auto)
            \\  simplex-agent -p, --prompt <text>          Run a single prompt headlessly and exit
            \\  simplex-agent mcp serve                    Run Simplex stdio MCP server (codemode, recall, proxied MCPs)
            \\  simplex-agent config [set|unset] [...]     Show or edit .simplex/config.json
            \\  simplex-agent login                        Sign in with ChatGPT OAuth
            \\  simplex-agent login --no-browser           Print OAuth URL without opening browser
            \\  simplex-agent status                       Show ChatGPT OAuth status
            \\  simplex-agent logout                       Remove stored ChatGPT credentials
            \\
            \\Environment:
            \\  SIMPLEX_PROVIDER=agy|chatgpt|openai|auto
            \\  SIMPLEX_AGY_BIN=/path/to/agy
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
        .chat, .config, .mcp_serve, .help => unreachable,
    }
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
    try std.testing.expectEqual(codeshape_mod.LayoutMode.ordinary, parsed_eq.layout.?);

    const bad_args = [_][:0]const u8{ "simplex-agent", "--tool-reasoning", "invalid" };
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&bad_args));

    const effort_args = [_][:0]const u8{ "simplex-agent", "--effort", "high" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&effort_args));
    try std.testing.expectEqual(provider_mod.ReasoningEffort.high, parseChatFlags(effort_args[1..]).?.effort.?.level);

    const provider_args = [_][:0]const u8{ "simplex-agent", "--provider", "agy" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&provider_args));
    try std.testing.expectEqualStrings("agy", parseChatFlags(provider_args[1..]).?.provider.?);

    const mcp_serve_args = [_][:0]const u8{ "simplex-agent", "mcp", "serve" };
    try std.testing.expectEqual(CliCommand.mcp_serve, parseCliCommand(&mcp_serve_args));

    const prompt_args = [_][:0]const u8{ "simplex-agent", "--provider", "openai", "-p", "solve task" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&prompt_args));
    const parsed_prompt = parseChatFlags(prompt_args[1..]).?;
    try std.testing.expectEqualStrings("openai", parsed_prompt.provider.?);
    try std.testing.expectEqualStrings("solve task", parsed_prompt.prompt.?);
}
