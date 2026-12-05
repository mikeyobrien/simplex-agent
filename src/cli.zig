const std = @import("std");
const build_options = @import("build_options");
const bedrock_provider_mod = @import("providers/bedrock_provider.zig");
const chatgpt_oauth_mod = @import("providers/chatgpt_oauth.zig");
const chatgpt_provider_mod = @import("providers/chatgpt_provider.zig");
const codeshape_mod = @import("codeshape/codeshape.zig");
const config_mod = @import("config.zig");
const openai_compat_mod = @import("providers/openai_compat.zig");
const provider_mod = @import("providers/provider.zig");
const tool_card_mod = @import("tui/tool_card.zig");

const BedrockProvider = bedrock_provider_mod.BedrockProvider;
const ChatGptProvider = chatgpt_provider_mod.ChatGptProvider;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;

pub fn configModelMatchesProvider(cfg_provider: ?[]const u8, target_provider: []const u8) bool {
    const configured = cfg_provider orelse return true;
    if (std.ascii.eqlIgnoreCase(configured, "auto")) return true;
    if (isAgyProviderName(target_provider)) return isAgyProviderName(configured);
    if (isBedrockProviderName(target_provider)) return isBedrockProviderName(configured);
    return std.ascii.eqlIgnoreCase(configured, target_provider);
}

fn resolveExplicitModel(
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    model_override: ?[]const u8,
    target_provider: []const u8,
) []const u8 {
    if (model_override) |m| return m;
    if (environ_map.get("SIMPLEX_MODEL")) |m| return m;
    if (environ_map.get("SIMPLE_AGENT_MODEL")) |m| return m;
    if (cfg.model) |m| {
        if (configModelMatchesProvider(cfg.provider, target_provider)) return m;
    }
    return "";
}

fn resolveExplicitBaseUrl(
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) ?[]const u8 {
    return environ_map.get("SIMPLEX_BASE_URL") orelse
        environ_map.get("SIMPLE_AGENT_BASE_URL") orelse
        cfg.base_url orelse
        if (environ_map.get("OPENAI_API_KEY") != null) "https://api.openai.com/v1" else null;
}

fn resolveExplicitApiKey(
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) ?[]const u8 {
    return environ_map.get("SIMPLEX_API_KEY") orelse
        environ_map.get("SIMPLE_AGENT_API_KEY") orelse
        environ_map.get("OPENAI_API_KEY") orelse
        cfg.api_key;
}

fn resolveExplicitRegion(
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    region_override: ?[]const u8,
) ?[]const u8 {
    return region_override orelse
        environ_map.get("SIMPLEX_BEDROCK_REGION") orelse
        environ_map.get("AWS_REGION") orelse
        environ_map.get("AWS_DEFAULT_REGION") orelse
        cfg.region;
}

pub fn parseAwsConfigRegion(text: []const u8, profile: ?[]const u8) ?[]const u8 {
    const target_profile = if (profile) |p|
        (if (std.mem.trim(u8, p, " \t\r\n").len > 0) std.mem.trim(u8, p, " \t\r\n") else "default")
    else
        "default";
    const want_default = std.mem.eql(u8, target_profile, "default");

    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const header = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (want_default) {
                in_section = std.mem.eql(u8, header, "default") or std.mem.eql(u8, header, "profile default");
            } else if (std.mem.startsWith(u8, header, "profile ")) {
                const name = std.mem.trim(u8, header["profile ".len..], " \t");
                in_section = std.mem.eql(u8, name, target_profile);
            } else {
                in_section = false;
            }
            continue;
        }
        if (!in_section) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (std.mem.eql(u8, key, "region")) {
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (val.len > 0) return val;
        }
    }
    return null;
}

pub fn readAwsConfigRegion(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]u8 {
    const owned_path: ?[]u8 = if (environ_map.get("AWS_CONFIG_FILE")) |p|
        if (p.len > 0) try allocator.dupe(u8, p) else null
    else if (environ_map.get("HOME")) |home|
        if (home.len > 0) try std.fs.path.join(allocator, &.{ home, ".aws", "config" }) else null
    else
        null;
    const path = owned_path orelse return null;
    defer allocator.free(path);

    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    while (out.items.len < 64 * 1024) {
        const chunk = reader.interface.peekGreedy(1) catch break;
        if (chunk.len == 0) break;
        const take = @min(chunk.len, 64 * 1024 - out.items.len);
        try out.appendSlice(allocator, chunk[0..take]);
        reader.interface.toss(take);
    }
    const region = parseAwsConfigRegion(out.items, environ_map.get("AWS_PROFILE")) orelse return null;
    return try allocator.dupe(u8, region);
}

fn resolveRegionAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    region_override: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    if (resolveExplicitRegion(environ_map, cfg, region_override)) |r| {
        return try allocator.dupe(u8, r);
    }
    return try readAwsConfigRegion(allocator, io, environ_map);
}

fn parseBedrockMaxTokens(environ_map: *const std.process.Environ.Map) u32 {
    if (environ_map.get("SIMPLEX_BEDROCK_MAX_TOKENS")) |raw| {
        const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return bedrock_provider_mod.default_max_tokens;
        if (parsed > 0) return parsed;
    }
    return bedrock_provider_mod.default_max_tokens;
}

fn loadBedrockAuth(environ_map: *const std.process.Environ.Map) bedrock_provider_mod.Auth {
    return .{
        .bearer_token = environ_map.get("AWS_BEARER_TOKEN_BEDROCK") orelse environ_map.get("SIMPLEX_BEDROCK_API_KEY"),
        .access_key_id = environ_map.get("AWS_ACCESS_KEY_ID"),
        .secret_access_key = environ_map.get("AWS_SECRET_ACCESS_KEY"),
        .session_token = environ_map.get("AWS_SESSION_TOKEN"),
        .aws_profile = environ_map.get("AWS_PROFILE"),
    };
}

fn hasBedrockEnvSignal(environ_map: *const std.process.Environ.Map) bool {
    if (environ_map.get("AWS_BEARER_TOKEN_BEDROCK") != null) return true;
    if (environ_map.get("SIMPLEX_BEDROCK_API_KEY") != null) return true;
    if (environ_map.get("SIMPLEX_BEDROCK_REGION") != null) return true;
    if (environ_map.get("SIMPLEX_BEDROCK_ENDPOINT") != null) return true;
    return false;
}

pub fn loadOAuthConfig(environ_map: *const std.process.Environ.Map) chatgpt_oauth_mod.OAuthConfig {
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
    version,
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
    model: ?[]const u8 = null,
    region: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    max_steps: ?usize = null,
    orchestrator: ?bool = null,
    assistant_dir: ?[]const u8 = null,
};

pub const EffectiveOptions = struct {
    layout: codeshape_mod.LayoutMode,
    tool_reasoning: tool_card_mod.ToolReasoningMode,
    tool_reasoning_lines: ?usize,
    show_reasoning: bool,
    show_tools: bool,
    effort: provider_mod.ReasoningEffort,
    max_steps: ?usize = null,
    orchestrator: bool = false,
    assistant_dir: ?[]const u8 = null,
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
    if (std.mem.eql(u8, first, "version") or std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        return .version;
    }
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
        if (consumeFlagValue(args, &i, "--tool-cards") orelse consumeFlagValue(args, &i, "--tool-reasoning")) |raw| {
            flags.tool_reasoning = tool_card_mod.ToolReasoningMode.parse(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--tool-card-lines") orelse consumeFlagValue(args, &i, "--tool-reasoning-lines")) |raw| {
            flags.tool_reasoning_lines = config_mod.parseToolCardLines(raw) orelse return null;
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
        if (consumeFlagValue(args, &i, "--model") orelse consumeFlagValue(args, &i, "-m")) |raw| {
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.model = raw;
            continue;
        }
        if (consumeFlagValue(args, &i, "--region")) |raw| {
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.region = raw;
            continue;
        }
        if (consumeFlagValue(args, &i, "--prompt") orelse consumeFlagValue(args, &i, "-p")) |raw| {
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.prompt = raw;
            continue;
        }
        if (consumeFlagValue(args, &i, "--max-steps")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            const parsed = std.fmt.parseInt(usize, trimmed, 10) catch return null;
            flags.max_steps = parsed;
            continue;
        }
        if (consumeFlagValue(args, &i, "--assistant-dir")) |raw| {
            if (std.mem.trim(u8, raw, " \t\r\n").len == 0 or std.mem.startsWith(u8, raw, "--")) return null;
            flags.assistant_dir = raw;
            continue;
        }
        if (std.mem.eql(u8, args[i], "+orchestrator") or std.mem.eql(u8, args[i], "--orchestrator")) {
            flags.orchestrator = true;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--no-orchestrator")) {
            flags.orchestrator = false;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--thinking") or std.mem.eql(u8, args[i], "--reasoning")) {
            flags.show_reasoning = true;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--no-thinking") or std.mem.eql(u8, args[i], "--no-reasoning")) {
            flags.show_reasoning = false;
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "--thinking=")) {
            flags.show_reasoning = config_mod.parseBoolSetting(args[i]["--thinking=".len..]) orelse return null;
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
        if (environ_map.get("SIMPLEX_TOOL_CARDS") orelse environ_map.get("SIMPLEX_TOOL_REASONING")) |raw| {
            if (tool_card_mod.ToolReasoningMode.parse(raw)) |mode| break :blk mode;
        }
        break :blk cfg.tool_cards orelse .compact;
    };

    const raw_lines = flags.tool_reasoning_lines orelse blk: {
        if (environ_map.get("SIMPLEX_TOOL_CARD_LINES") orelse environ_map.get("SIMPLEX_TOOL_REASONING_LINES")) |raw| {
            if (config_mod.parseToolCardLines(raw)) |limit| break :blk limit;
        }
        break :blk cfg.tool_card_lines;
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
        if (environ_map.get("SIMPLEX_THINKING") orelse environ_map.get("SIMPLEX_REASONING")) |raw| {
            if (config_mod.parseBoolSetting(raw)) |enabled| break :blk enabled;
        }
        break :blk cfg.thinking orelse false;
    };

    const raw_max_steps = flags.max_steps orelse blk: {
        if (environ_map.get("SIMPLEX_MAX_STEPS")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (std.fmt.parseInt(usize, trimmed, 10)) |parsed| break :blk parsed else |_| {}
        }
        break :blk null;
    };
    const max_steps: ?usize = if (raw_max_steps) |n| (if (n > 0) n else null) else null;

    const orchestrator = flags.orchestrator orelse blk: {
        if (environ_map.get("SIMPLEX_ORCHESTRATOR")) |raw| {
            if (config_mod.parseBoolSetting(raw)) |enabled| break :blk enabled;
        }
        break :blk false;
    };

    return .{
        .layout = layout,
        .tool_reasoning = tool_reasoning,
        .tool_reasoning_lines = tool_reasoning_lines,
        .show_reasoning = show_reasoning,
        .show_tools = cfg.show_tools orelse false,
        .effort = effort,
        .max_steps = max_steps,
        .orchestrator = orchestrator,
        .assistant_dir = flags.assistant_dir orelse environ_map.get("SIMPLEX_ASSISTANT_DIR"),
    };
}

fn hasFlag(args: []const [:0]const u8, flag: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

fn unconfiguredComplete(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: std.Io,
    request: provider_mod.ChatRequest,
) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
    if (request.error_detail) |d| {
        d.set("no native worker provider configured (run simplex-agent login or set SIMPLEX_BASE_URL)");
    }
    return error.Unauthorized;
}

pub const ActiveProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    owned_model: ?[]u8 = null,
    owned_region: ?[]u8 = null,
    owned_base_url: ?[]u8 = null,
    owned_api_key: ?[]u8 = null,
    inner: union(enum) {
        unconfigured,
        openai: OpenAiCompatProvider,
        chatgpt: ChatGptProvider,
        bedrock: BedrockProvider,
    },

    pub fn chatProvider(self: *ActiveProvider) provider_mod.ChatProvider {
        return switch (self.inner) {
            .unconfigured => .{
                .ptr = self,
                .vtable = &.{ .complete = unconfiguredComplete },
            },
            .openai => |*p| p.chatProvider(),
            .chatgpt => |*p| p.chatProvider(),
            .bedrock => |*p| p.chatProvider(),
        };
    }

    pub fn isConfiguredProvider(self: *const ActiveProvider) bool {
        return self.inner != .unconfigured;
    }

    pub fn isReady(self: *const ActiveProvider) bool {
        return switch (self.inner) {
            .unconfigured => false,
            .openai => |*p| p.config.base_url.len > 0 and p.config.model.len > 0,
            .chatgpt => |*p| p.config.model.len > 0,
            .bedrock => |*p| p.config.region.len > 0 and p.config.model.len > 0,
        };
    }

    pub fn providerName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .unconfigured => "none",
            .openai => "openai",
            .chatgpt => "chatgpt",
            .bedrock => "bedrock",
        };
    }

    pub fn modelName(self: *const ActiveProvider) []const u8 {
        return switch (self.inner) {
            .unconfigured => "",
            .openai => |*p| p.config.model,
            .chatgpt => |*p| p.config.model,
            .bedrock => |*p| p.config.model,
        };
    }

    pub fn displayModelLabel(self: *const ActiveProvider) []const u8 {
        const name = self.modelName();
        return if (name.len > 0) name else "no model";
    }

    pub fn setModel(self: *ActiveProvider, new_model: []const u8) error{OutOfMemory}!void {
        const duped = try self.allocator.dupe(u8, new_model);
        if (self.owned_model) |prev| self.allocator.free(prev);
        self.owned_model = duped;
        switch (self.inner) {
            .unconfigured => {},
            .openai => |*p| p.config.model = duped,
            .chatgpt => |*p| p.config.model = duped,
            .bedrock => |*p| p.config.model = duped,
        }
    }

    pub fn setModelErased(ctx: *anyopaque, new_model: []const u8) error{OutOfMemory}!void {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        try self.setModel(new_model);
    }

    pub fn ensureDefaultModel(
        self: *ActiveProvider,
        allocator: std.mem.Allocator,
        preferred_model: ?[]const u8,
    ) error{OutOfMemory}!bool {
        if (!self.isConfiguredProvider()) return false;
        if (self.modelName().len > 0) return true;
        const models = try ActiveProvider.listModelsErased(self, allocator) orelse return false;
        defer {
            for (models) |m| allocator.free(m);
            allocator.free(models);
        }
        if (preferred_model) |pref| {
            if (pref.len > 0) {
                for (models) |m| {
                    if (std.mem.eql(u8, m, pref)) {
                        try self.setModel(m);
                        return true;
                    }
                }
            }
        }
        for (models) |m| {
            if (m.len > 0) {
                try self.setModel(m);
                return true;
            }
        }
        return false;
    }

    pub fn resolveWorkerModel(
        self: *ActiveProvider,
        allocator: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
        preferred_model: ?[]const u8,
    ) error{OutOfMemory}!bool {
        if (!self.isConfiguredProvider()) return false;
        if (environ_map.get("SIMPLEX_WORKER_MODEL")) |explicit| {
            if (explicit.len > 0) {
                try self.setModel(explicit);
                return true;
            }
        }
        return self.ensureDefaultModel(allocator, preferred_model);
    }

    pub fn listModelsErased(ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[][]u8 {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        return switch (self.inner) {
            .unconfigured => null,
            .openai => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
            .chatgpt => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
            .bedrock => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
        };
    }

    pub fn deinit(self: *ActiveProvider) void {
        if (self.owned_model) |prev| self.allocator.free(prev);
        if (self.owned_region) |prev| self.allocator.free(prev);
        if (self.owned_base_url) |prev| self.allocator.free(prev);
        if (self.owned_api_key) |prev| self.allocator.free(prev);
        switch (self.inner) {
            .unconfigured, .openai => {},
            .chatgpt => |*p| p.deinit(),
            .bedrock => |*p| p.deinit(),
        }
    }
};

pub fn isAgyProviderName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "agy") or std.ascii.eqlIgnoreCase(name, "agy-acp");
}

pub fn isBedrockProviderName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "bedrock");
}

pub fn isValidProviderName(name: []const u8) bool {
    return isAgyProviderName(name) or
        isBedrockProviderName(name) or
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

pub const SelectOptions = struct {
    provider_override: ?[]const u8 = null,
    model_override: ?[]const u8 = null,
    region_override: ?[]const u8 = null,
};

pub fn selectProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
) !ActiveProvider {
    return selectProviderWithOptions(allocator, io, environ_map, cfg, auth_path, .{});
}

pub fn selectProviderWithOverride(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
    provider_override: ?[]const u8,
) !ActiveProvider {
    return selectProviderWithOptions(allocator, io, environ_map, cfg, auth_path, .{
        .provider_override = provider_override,
    });
}

pub fn selectProviderWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
    options: SelectOptions,
) !ActiveProvider {
    const raw_requested = options.provider_override orelse environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider;
    const requested: ?[]const u8 = if (raw_requested) |name|
        if (isAgyProviderName(name) or std.ascii.eqlIgnoreCase(name, "auto")) null else name
    else
        null;

    const explicit_base_url = resolveExplicitBaseUrl(environ_map, cfg);
    const resolved_region = try resolveRegionAlloc(allocator, io, environ_map, cfg, options.region_override);
    defer if (resolved_region) |r| allocator.free(r);

    if (requested) |name| {
        if (isBedrockProviderName(name)) {
            const region = resolved_region orelse {
                try printStderr(io, "Bedrock requires a region. Set AWS_REGION (or --region / `simplex-agent config set region <region>`).\n");
                return error.MissingRegion;
            };
            return try initBedrockProvider(
                allocator,
                io,
                environ_map,
                cfg,
                region,
                resolveExplicitModel(environ_map, cfg, options.model_override, "bedrock"),
            );
        }
        if (std.ascii.eqlIgnoreCase(name, "chatgpt")) {
            if (auth_path) |path| {
                if (try chatgpt_oauth_mod.loadCredentials(allocator, io, path)) |creds| {
                    return try initChatGptProvider(
                        allocator,
                        io,
                        environ_map,
                        path,
                        creds,
                        resolveExplicitModel(environ_map, cfg, options.model_override, "chatgpt"),
                    );
                }
            }
            try printStderr(io, "Not logged in to ChatGPT. Run `simplex-agent login` first.\n");
            return error.NotLoggedIn;
        }
        if (std.ascii.eqlIgnoreCase(name, "openai")) {
            const base_url = explicit_base_url orelse {
                try printStderr(io, "OpenAI-compatible provider requires SIMPLEX_BASE_URL (or OPENAI_API_KEY / `simplex-agent config set base_url <url>`).\n");
                return error.MissingBaseUrl;
            };
            return try initOpenAiProvider(
                allocator,
                io,
                environ_map,
                cfg,
                base_url,
                resolveExplicitModel(environ_map, cfg, options.model_override, "openai"),
            );
        }
        return error.InvalidProvider;
    }

    if (explicit_base_url) |base_url| {
        return try initOpenAiProvider(
            allocator,
            io,
            environ_map,
            cfg,
            base_url,
            resolveExplicitModel(environ_map, cfg, options.model_override, "openai"),
        );
    }

    if (resolved_region) |region| {
        if (hasBedrockEnvSignal(environ_map)) {
            return try initBedrockProvider(
                allocator,
                io,
                environ_map,
                cfg,
                region,
                resolveExplicitModel(environ_map, cfg, options.model_override, "bedrock"),
            );
        }
    }

    if (auth_path) |path| {
        if (try chatgpt_oauth_mod.loadCredentials(allocator, io, path)) |creds| {
            return try initChatGptProvider(
                allocator,
                io,
                environ_map,
                path,
                creds,
                resolveExplicitModel(environ_map, cfg, options.model_override, "chatgpt"),
            );
        }
    }

    return .{
        .allocator = allocator,
        .io = io,
        .inner = .unconfigured,
    };
}

fn initOpenAiProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    base_url: []const u8,
    model: []const u8,
) error{OutOfMemory}!ActiveProvider {
    const owned_base = try allocator.dupe(u8, base_url);
    errdefer allocator.free(owned_base);
    const owned_model = if (model.len > 0) try allocator.dupe(u8, model) else null;
    errdefer if (owned_model) |m| allocator.free(m);
    const raw_key = resolveExplicitApiKey(environ_map, cfg);
    const owned_key = if (raw_key) |k| try allocator.dupe(u8, k) else null;
    return .{
        .allocator = allocator,
        .io = io,
        .owned_model = owned_model,
        .owned_base_url = owned_base,
        .owned_api_key = owned_key,
        .inner = .{ .openai = OpenAiCompatProvider.init(.{
            .base_url = owned_base,
            .model = owned_model orelse "",
            .api_key = owned_key,
        }) },
    };
}

fn initChatGptProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    auth_path: []const u8,
    creds: chatgpt_oauth_mod.Credentials,
    model: []const u8,
) error{OutOfMemory}!ActiveProvider {
    const owned_model = if (model.len > 0) try allocator.dupe(u8, model) else null;
    const endpoint = environ_map.get("SIMPLEX_CHATGPT_ENDPOINT") orelse chatgpt_provider_mod.default_endpoint;
    return .{
        .allocator = allocator,
        .io = io,
        .owned_model = owned_model,
        .inner = .{ .chatgpt = ChatGptProvider.init(allocator, .{
            .endpoint = endpoint,
            .model = owned_model orelse "",
            .oauth_config = loadOAuthConfig(environ_map),
            .auth_path = auth_path,
        }, creds) },
    };
}

fn initBedrockProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    region: []const u8,
    model: []const u8,
) error{OutOfMemory}!ActiveProvider {
    const owned_region = try allocator.dupe(u8, region);
    errdefer allocator.free(owned_region);
    const owned_model = if (model.len > 0) try allocator.dupe(u8, model) else null;
    errdefer if (owned_model) |m| allocator.free(m);
    const raw_endpoint = environ_map.get("SIMPLEX_BEDROCK_ENDPOINT") orelse cfg.base_url;
    const owned_endpoint = if (raw_endpoint) |ep| try allocator.dupe(u8, ep) else null;
    const api_mode: bedrock_provider_mod.ApiMode = if (environ_map.get("SIMPLEX_BEDROCK_API")) |raw|
        bedrock_provider_mod.ApiMode.parse(raw) orelse .auto
    else
        .auto;
    return .{
        .allocator = allocator,
        .io = io,
        .owned_model = owned_model,
        .owned_region = owned_region,
        .owned_base_url = owned_endpoint,
        .inner = .{ .bedrock = BedrockProvider.init(allocator, .{
            .region = owned_region,
            .model = owned_model orelse "",
            .api_mode = api_mode,
            .runtime_endpoint = owned_endpoint,
            .max_tokens = parseBedrockMaxTokens(environ_map),
            .auth = loadBedrockAuth(environ_map),
        }) },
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

        const resolved_region = try resolveRegionAlloc(allocator, io, environ_map, &cfg, null);
        defer if (resolved_region) |r| allocator.free(r);
        const has_api_key = resolveExplicitApiKey(environ_map, &cfg) != null;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        const header = try std.fmt.allocPrint(
            allocator,
            "layout = {s}\nthinking = {s}\nshow_tools = {s}\ntool_cards = {s}\ntool_card_lines = {s}\neffort = {s}\nprovider = {s}\nmodel = {s}\nbase_url = {s}\nregion = {s}\napi_key = {s}\n",
            .{
                opts.layout.name(),
                if (opts.show_reasoning) "on" else "off",
                if (opts.show_tools) "true" else "false",
                opts.tool_reasoning.name(),
                lines_label,
                opts.effort.name(),
                environ_map.get("SIMPLEX_PROVIDER") orelse cfg.provider orelse "(unset)",
                environ_map.get("SIMPLEX_MODEL") orelse cfg.model orelse "(unset)",
                resolveExplicitBaseUrl(environ_map, &cfg) orelse "(unset)",
                resolved_region orelse "(unset)",
                if (has_api_key) "(set)" else "(unset)",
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
        if (idx < sub_args.len and (std.mem.eql(u8, sub_args[idx], "--project") or std.mem.eql(u8, sub_args[idx], "--local"))) {
            scope = .project;
            idx += 1;
        } else if (idx < sub_args.len and std.mem.eql(u8, sub_args[idx], "--global")) {
            scope = .global;
            idx += 1;
        }

        const is_set = std.mem.eql(u8, action, "set");
        const needed: usize = if (is_set) 2 else 1;
        if (sub_args.len - idx != needed) {
            try printStderr(io, "Usage: simplex-agent config set [--project] <key> <value> | unset [--project] <key>\n");
            return error.InvalidArguments;
        }

        const key = sub_args[idx];
        const maybe_val: ?[]const u8 = if (is_set) sub_args[idx + 1] else null;
        const target_path = switch (scope) {
            .global => try config_mod.resolveGlobalConfigPath(allocator, environ_map) orelse return error.MissingHomeDirectory,
            .project => try config_mod.resolveProjectConfigPath(allocator, io),
        };
        defer allocator.free(target_path);

        config_mod.setKeyInFile(allocator, io, target_path, key, maybe_val) catch |err| switch (err) {
            error.UnknownKey => {
                const msg = try std.fmt.allocPrint(allocator, "Unknown config key \"{s}\". Known keys: layout, thinking, show_tools, tool_cards, tool_card_lines, effort, provider, model, base_url, region, api_key.\n", .{key});
                defer allocator.free(msg);
                try printStderr(io, msg);
                return err;
            },
            error.InvalidValue => {
                const msg = try std.fmt.allocPrint(allocator, "Invalid value \"{s}\" for key \"{s}\".\n", .{ maybe_val orelse "", key });
                defer allocator.free(msg);
                try printStderr(io, msg);
                return err;
            },
            else => return err,
        };
        const msg = if (maybe_val) |val|
            if (std.mem.eql(u8, key, "api_key"))
                try std.fmt.allocPrint(allocator, "Saved api_key = (redacted) ({s})\n", .{target_path})
            else
                try std.fmt.allocPrint(allocator, "Saved {s} = {s} ({s})\n", .{ key, val, target_path })
        else
            try std.fmt.allocPrint(allocator, "Unset {s} ({s})\n", .{ key, target_path });
        defer allocator.free(msg);
        try printStdout(io, msg);
        return;
    }

    try printStderr(io, "Usage: simplex-agent config [show | set [--project] <key> <value> | unset [--project] <key>]\n");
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
            .project => try config_mod.resolveProjectConfigPath(allocator, self.io),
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
    if (command == .version) {
        try printStdout(io, "simplex-agent " ++ build_options.version ++ "\n");
        return;
    }
    if (command == .help) {
        try printStdout(io,
            \\simplex-agent - terminal AI chat
            \\
            \\Usage:
            \\  simplex-agent                              Start interactive chat
            \\  simplex-agent --orchestrator               Start interactive chat in orchestrator mode (alias: +orchestrator)
            \\  simplex-agent --assistant-dir <path>        Override the orchestrator state directory
            \\  simplex-agent --version / -V               Show version and exit
            \\  simplex-agent --help / -h                  Show this help message and exit
            \\  simplex-agent --layout <mode>              Set layout (plain, clauses, codeshape, calm)
            \\  simplex-agent --thinking / --no-thinking   Show or hide model thinking
            \\  simplex-agent --tool-cards <mode>          Set tool cards (compact, codeshape)
            \\  simplex-agent --tool-card-lines <n>        Max collapsed tool-card lines in codeshape mode (0 = unlimited)
            \\  simplex-agent --effort <level>             Set reasoning effort (none, minimal, low, medium, high, max)
            \\  simplex-agent --provider <name>            Set provider (agy, bedrock, chatgpt, openai, auto)
            \\  simplex-agent -m, --model <id>             Set model ID
            \\  simplex-agent --region <region>            Set AWS region for Bedrock
            \\  simplex-agent -p, --prompt <text>          Run a single prompt headlessly and exit
            \\  simplex-agent --max-steps <n>              Max model steps per turn (0 = unlimited)
            \\  simplex-agent mcp serve                    Run Simplex stdio MCP server (codemode, recall, proxied MCPs)
            \\  simplex-agent config [set|unset] [...]     Show or edit .simplex/config.json
            \\  simplex-agent login                        Sign in with ChatGPT OAuth
            \\  simplex-agent login --no-browser           Print OAuth URL without opening browser
            \\  simplex-agent status                       Show ChatGPT OAuth status
            \\  simplex-agent logout                       Remove stored ChatGPT credentials
            \\
            \\Environment:
            \\  SIMPLEX_PROVIDER=agy|bedrock|chatgpt|openai|auto
            \\  SIMPLEX_MODEL=<model-id>
            \\  SIMPLEX_BASE_URL=https://...
            \\  SIMPLEX_API_KEY=<token>
            \\  AWS_REGION / SIMPLEX_BEDROCK_REGION=us-east-1
            \\  AWS_BEARER_TOKEN_BEDROCK / AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY / AWS_PROFILE
            \\  SIMPLEX_BEDROCK_MAX_TOKENS=8192
            \\  SIMPLEX_BEDROCK_ENDPOINT=https://...
            \\  SIMPLEX_AGY_BIN=/path/to/agy
            \\  SIMPLEX_LAYOUT=plain|clauses|codeshape|calm
            \\  SIMPLEX_THINKING=on|off
            \\  SIMPLEX_TOOL_CARDS=compact|codeshape
            \\  SIMPLEX_TOOL_CARD_LINES=<n>
            \\  SIMPLEX_EFFORT=none|minimal|low|medium|high|max
            \\  SIMPLEX_MAX_STEPS=<n>
            \\  SIMPLEX_ORCHESTRATOR=on|off
            \\  SIMPLEX_ASSISTANT_DIR=/path/to/state    Override ~/.simplex/assistant (or --assistant-dir <path>)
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
        .chat, .config, .mcp_serve, .version, .help => unreachable,
    }
}

test "parses --tool-cards, --thinking, --layout, and legacy alias CLI flags for chat mode" {
    const split_args = [_][:0]const u8{ "simplex-agent", "--tool-cards", "codeshape", "--tool-card-lines=3", "--thinking" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&split_args));
    const parsed_split = parseChatFlags(split_args[1..]).?;
    try std.testing.expectEqual(tool_card_mod.ToolReasoningMode.codeshape, parsed_split.tool_reasoning.?);
    try std.testing.expectEqual(@as(usize, 3), parsed_split.tool_reasoning_lines.?);
    try std.testing.expectEqual(true, parsed_split.show_reasoning.?);

    const eq_args = [_][:0]const u8{ "simplex-agent", "--tool-cards=compact", "--layout", "plain", "--effort", "max" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&eq_args));
    const parsed_eq = parseChatFlags(eq_args[1..]).?;
    try std.testing.expectEqual(tool_card_mod.ToolReasoningMode.compact, parsed_eq.tool_reasoning.?);
    try std.testing.expectEqual(codeshape_mod.LayoutMode.plain, parsed_eq.layout.?);
    try std.testing.expectEqual(provider_mod.ReasoningEffort.max, parsed_eq.effort.?.level);

    const alias_args = [_][:0]const u8{ "simplex-agent", "--tool-reasoning=single_line", "--layout", "ordinary", "--reasoning", "--effort", "xhigh" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&alias_args));
    const parsed_alias = parseChatFlags(alias_args[1..]).?;
    try std.testing.expectEqual(tool_card_mod.ToolReasoningMode.compact, parsed_alias.tool_reasoning.?);
    try std.testing.expectEqual(codeshape_mod.LayoutMode.plain, parsed_alias.layout.?);
    try std.testing.expectEqual(true, parsed_alias.show_reasoning.?);
    try std.testing.expectEqual(provider_mod.ReasoningEffort.max, parsed_alias.effort.?.level);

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

    const version_args = [_][:0]const u8{ "simplex-agent", "--version" };
    try std.testing.expectEqual(CliCommand.version, parseCliCommand(&version_args));
    const short_version_args = [_][:0]const u8{ "simplex-agent", "-V" };
    try std.testing.expectEqual(CliCommand.version, parseCliCommand(&short_version_args));

    const bedrock_args = [_][:0]const u8{ "simplex-agent", "--provider", "bedrock", "--region", "us-east-1", "-m", "us.anthropic.claude-sonnet-4-6" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&bedrock_args));
    const parsed_bedrock = parseChatFlags(bedrock_args[1..]).?;
    try std.testing.expectEqualStrings("bedrock", parsed_bedrock.provider.?);
    try std.testing.expectEqualStrings("us-east-1", parsed_bedrock.region.?);
    try std.testing.expectEqualStrings("us.anthropic.claude-sonnet-4-6", parsed_bedrock.model.?);
}

test "selectProviderWithOptions returns unconfigured when no provider or model is configured and selects Bedrock cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();
    const empty_cfg = config_mod.LoadedConfig{};

    var unconf = try selectProviderWithOptions(allocator, io, &empty_env, &empty_cfg, null, .{});
    defer unconf.deinit();
    try std.testing.expect(!unconf.isConfiguredProvider());
    try std.testing.expect(!unconf.isReady());
    try std.testing.expectEqualStrings("none", unconf.providerName());
    try std.testing.expectEqualStrings("", unconf.modelName());
    try std.testing.expectEqualStrings("no model", unconf.displayModelLabel());

    var bedrock_env = std.process.Environ.Map.init(allocator);
    defer bedrock_env.deinit();
    try bedrock_env.put("AWS_REGION", "us-west-2");
    try bedrock_env.put("AWS_BEARER_TOKEN_BEDROCK", "tok-123");

    var bedrock_no_model = try selectProviderWithOptions(allocator, io, &bedrock_env, &empty_cfg, null, .{});
    defer bedrock_no_model.deinit();
    try std.testing.expect(bedrock_no_model.isConfiguredProvider());
    try std.testing.expect(!bedrock_no_model.isReady());
    try std.testing.expectEqualStrings("bedrock", bedrock_no_model.providerName());
    try std.testing.expectEqualStrings("no model", bedrock_no_model.displayModelLabel());

    try bedrock_no_model.setModel("us.anthropic.claude-sonnet-4-6");
    try std.testing.expect(bedrock_no_model.isReady());
    try std.testing.expectEqualStrings("us.anthropic.claude-sonnet-4-6", bedrock_no_model.modelName());

    var openai_env = std.process.Environ.Map.init(allocator);
    defer openai_env.deinit();
    try openai_env.put("OPENAI_API_KEY", "sk-test-123");
    var openai_auto = try selectProviderWithOptions(allocator, io, &openai_env, &empty_cfg, null, .{});
    defer openai_auto.deinit();
    try std.testing.expectEqualStrings("openai", openai_auto.providerName());
    try std.testing.expectEqualStrings("https://api.openai.com/v1", openai_auto.inner.openai.config.base_url);
    try std.testing.expectEqualStrings("sk-test-123", openai_auto.inner.openai.config.api_key.?);
    try std.testing.expect(!openai_auto.isReady());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "aws_config",
        .data = "[default]\nregion = us-west-2\n\n[profile work]\nregion = eu-central-1\n",
    });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cfg_file = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "aws_config" });
    defer allocator.free(cfg_file);

    var aws_cfg_env = std.process.Environ.Map.init(allocator);
    defer aws_cfg_env.deinit();
    try aws_cfg_env.put("AWS_CONFIG_FILE", cfg_file);
    var bedrock_default = try selectProviderWithOptions(allocator, io, &aws_cfg_env, &empty_cfg, null, .{
        .provider_override = "bedrock",
    });
    defer bedrock_default.deinit();
    try std.testing.expectEqualStrings("us-west-2", bedrock_default.inner.bedrock.config.region);

    try aws_cfg_env.put("AWS_PROFILE", "work");
    var bedrock_profile = try selectProviderWithOptions(allocator, io, &aws_cfg_env, &empty_cfg, null, .{
        .provider_override = "bedrock",
    });
    defer bedrock_profile.deinit();
    try std.testing.expectEqualStrings("eu-central-1", bedrock_profile.inner.bedrock.config.region);
}

test "parseChatFlags and resolveEffectiveOptions handle --max-steps and SIMPLEX_MAX_STEPS" {
    const allocator = std.testing.allocator;
    const empty_cfg = config_mod.LoadedConfig{};

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    const default_opts = resolveEffectiveOptions(.{}, &env, &empty_cfg);
    try std.testing.expectEqual(@as(?usize, null), default_opts.max_steps);

    try env.put("SIMPLEX_MAX_STEPS", "42");
    const env_opts = resolveEffectiveOptions(.{}, &env, &empty_cfg);
    try std.testing.expectEqual(@as(?usize, 42), env_opts.max_steps);

    const flag_args = [_][:0]const u8{ "--max-steps", "12" };
    const flags = parseChatFlags(&flag_args).?;
    const flag_opts = resolveEffectiveOptions(flags, &env, &empty_cfg);
    try std.testing.expectEqual(@as(?usize, 12), flag_opts.max_steps);

    const zero_args = [_][:0]const u8{ "--max-steps", "0" };
    const zero_flags = parseChatFlags(&zero_args).?;
    const zero_opts = resolveEffectiveOptions(zero_flags, &env, &empty_cfg);
    try std.testing.expectEqual(@as(?usize, null), zero_opts.max_steps);
}

test "parseChatFlags supports +orchestrator and --orchestrator combined with other CLI flags" {
    const allocator = std.testing.allocator;
    const empty_cfg = config_mod.LoadedConfig{};
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    const plus_args = [_][:0]const u8{ "simplex-agent", "+orchestrator", "--model", "gpt-5", "--effort", "high" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&plus_args));
    const plus_flags = parseChatFlags(plus_args[1..]).?;
    try std.testing.expectEqual(@as(?bool, true), plus_flags.orchestrator);
    try std.testing.expectEqualStrings("gpt-5", plus_flags.model.?);

    const dash_args = [_][:0]const u8{ "simplex-agent", "--orchestrator", "--provider", "openai" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&dash_args));
    const dash_opts = resolveEffectiveOptions(parseChatFlags(dash_args[1..]).?, &env, &empty_cfg);
    try std.testing.expect(dash_opts.orchestrator);

    try env.put("SIMPLEX_ORCHESTRATOR", "on");
    const env_opts = resolveEffectiveOptions(.{}, &env, &empty_cfg);
    try std.testing.expect(env_opts.orchestrator);
    const no_args = [_][:0]const u8{"--no-orchestrator"};
    try std.testing.expect(!resolveEffectiveOptions(parseChatFlags(&no_args).?, &env, &empty_cfg).orchestrator);
}

test "selectProviderWithOptions ignores config model from a different provider while honoring explicit overrides" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var openai_env = std.process.Environ.Map.init(allocator);
    defer openai_env.deinit();
    try openai_env.put("SIMPLEX_BASE_URL", "http://127.0.0.1:8000/v1");

    const agy_cfg = config_mod.LoadedConfig{
        .provider = @constCast("agy"),
        .model = @constCast("gemini-3-pro"),
    };

    var fallback = try selectProviderWithOptions(allocator, io, &openai_env, &agy_cfg, null, .{});
    defer fallback.deinit();
    try std.testing.expectEqualStrings("openai", fallback.providerName());
    try std.testing.expectEqualStrings("", fallback.modelName());

    var explicit = try selectProviderWithOptions(allocator, io, &openai_env, &agy_cfg, null, .{
        .provider_override = "openai",
        .model_override = "gpt-5",
    });
    defer explicit.deinit();
    try std.testing.expectEqualStrings("gpt-5", explicit.modelName());
}

test "resolveWorkerModel discovers an advertised model for fallback providers and honors SIMPLEX_WORKER_MODEL" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const StubModels = struct {
        server: std.Io.net.Server,
        io: std.Io,

        fn serveTwo(self: *@This()) void {
            for (0..2) |_| {
                var stream = self.server.accept(self.io) catch return;
                defer stream.close(self.io);
                var read_buf: [2048]u8 = undefined;
                var write_buf: [2048]u8 = undefined;
                var reader = stream.reader(self.io, &read_buf);
                var writer = stream.writer(self.io, &write_buf);
                var http = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http.receiveHead() catch return;
                req.respond("{\"data\":[{\"id\":\"worker-default\"},{\"id\":\"gpt-6.2-sol\"}]}", .{
                    .status = .ok,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch return;
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var stub = StubModels{
        .server = try addr.listen(io, .{ .reuse_address = true }),
        .io = io,
    };
    defer stub.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, StubModels.serveTwo, .{&stub});
    defer thread.join();

    var url_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{stub.server.socket.address.getPort()});

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_BASE_URL", base_url);

    const agy_gemini_cfg = config_mod.LoadedConfig{
        .provider = @constCast("agy"),
        .model = @constCast("gemini-4-neon"),
    };
    var fallback_default = try selectProviderWithOptions(allocator, io, &env, &agy_gemini_cfg, null, .{});
    defer fallback_default.deinit();
    try std.testing.expectEqualStrings("", fallback_default.modelName());
    try std.testing.expect(try fallback_default.resolveWorkerModel(allocator, &env, agy_gemini_cfg.model));
    try std.testing.expectEqualStrings("worker-default", fallback_default.modelName());

    const agy_matching_cfg = config_mod.LoadedConfig{
        .provider = @constCast("agy"),
        .model = @constCast("gpt-6.2-sol"),
    };
    var fallback_pref = try selectProviderWithOptions(allocator, io, &env, &agy_matching_cfg, null, .{});
    defer fallback_pref.deinit();
    try std.testing.expect(try fallback_pref.resolveWorkerModel(allocator, &env, agy_matching_cfg.model));
    try std.testing.expectEqualStrings("gpt-6.2-sol", fallback_pref.modelName());

    try env.put("SIMPLEX_WORKER_MODEL", "explicit-worker-model");
    var override_prov = try selectProviderWithOptions(allocator, io, &env, &agy_gemini_cfg, null, .{});
    defer override_prov.deinit();
    try std.testing.expect(try override_prov.resolveWorkerModel(allocator, &env, agy_gemini_cfg.model));
    try std.testing.expectEqualStrings("explicit-worker-model", override_prov.modelName());
}

test "assistant directory flag takes precedence over the environment" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const cfg = config_mod.LoadedConfig{};
    try env.put("SIMPLEX_ASSISTANT_DIR", "/env/state");
    try std.testing.expectEqualStrings("/env/state", resolveEffectiveOptions(.{}, &env, &cfg).assistant_dir.?);
    const flags = parseChatFlags(&.{ "--orchestrator", "--assistant-dir", "./cli-state" }).?;
    try std.testing.expectEqualStrings("./cli-state", resolveEffectiveOptions(flags, &env, &cfg).assistant_dir.?);
    try std.testing.expect(parseChatFlags(&.{"--assistant-dir"}) == null);
    try std.testing.expect(parseChatFlags(&.{"--assistant-dir="}) == null);
}
