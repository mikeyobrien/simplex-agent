const std = @import("std");
const build_options = @import("build_options");
const bedrock_provider_mod = @import("providers/bedrock_provider.zig");
const chatgpt_oauth_mod = @import("providers/chatgpt_oauth.zig");
const codex_appserver_mod = @import("codex_appserver/client.zig");
const chatgpt_provider_mod = @import("providers/chatgpt_provider.zig");
const codeshape_mod = @import("codeshape/codeshape.zig");
const config_mod = @import("config.zig");
const event_log_mod = @import("journal/event_log.zig");
const hooks_mod = @import("hooks.zig");
const instructions_mod = @import("instructions.zig");
const openai_compat_mod = @import("providers/openai_compat.zig");
const provider_mod = @import("providers/provider.zig");
const recall_mod = @import("journal/recall.zig");
const stats_mod = @import("journal/stats.zig");
const tool_card_mod = @import("tui/tool_card.zig");

const BedrockProvider = bedrock_provider_mod.BedrockProvider;
const ChatGptProvider = chatgpt_provider_mod.ChatGptProvider;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;

const ModelRef = config_mod.ModelRef;

const cli_help_text =
    \\simplex-agent - terminal AI chat
    \\
    \\Usage:
    \\  simplex-agent                              Start interactive chat
    \\  simplex-agent assistant [chat flags]       Start Simplex Assistant with a cross-repo Work list
    \\  simplex-agent assistant --max-workers <n>  Override each Assistant worker budget (positive integer)
    \\  simplex-agent assistant --assistant-dir <path>  Override the Assistant state directory
    \\  simplex-agent assistant status [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant trigger --goal <text> [--model <provider/id>] [--thinking <effort>] [--title <t>] [--space <slug>] [--source <name>] [--idempotency-key <key>] [--payload <text>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant steer <id> <instruction> [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant approve <id> <answer> [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant cancel <id> [--unless-needs-you] [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant daemon [--assistant-dir <dir>] [--max-workers <n>] [--web] [--web-bind <addr>] [--web-port <port>] [--web-tailscale-auth] [--web-cf-access-team-domain <domain>] [--web-cf-access-aud <aud>] [--web-cf-access-allowed-email <email>]
    \\  simplex-agent assistant web-url [--assistant-dir <dir>] [--tailscale] [--json]
    \\  simplex-agent assistant upgrade [--bin <path>] [--wait-idle-ms <ms>] [--force] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant reload [--bin <path>] [--wait-idle-ms <ms>] [--force] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant rollback-check --assistant-dir <dir> [--json]
    \\  simplex-agent assistant gc [--dry-run] [--no-fetch] [--include-local-merged] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant stop [--assistant-dir <dir>] [--json]
    \\  simplex-agent wake --due [--assistant-dir <dir>]
    \\  simplex-agent wake install-timer [--assistant-dir <dir>] [--interval <seconds>] [--unit-dir <dir>]
    \\  simplex-agent wake uninstall-timer [--unit-dir <dir>]
    \\  simplex-agent space <list|show|new|add|rm> [...]
    \\  simplex-agent --version / -V               Show version and exit
    \\  simplex-agent --help / -h                  Show this help message and exit
    \\  simplex-agent --layout <mode>              Set layout (plain, clauses, codeshape, calm)
    \\  simplex-agent --thinking / --no-thinking   Show or hide model thinking
    \\  simplex-agent --tool-cards <mode>          Set tool cards (compact, codeshape)
    \\  simplex-agent --tool-card-lines <n>        Max collapsed tool-card lines in codeshape mode (0 = unlimited)
    \\  simplex-agent --effort <level>             Set reasoning effort (none, minimal, low, medium, high, max)
    \\  simplex-agent -m, --model <provider/model>  Select provider and model (agy, claude-sdk, codex-acp, codex, bedrock, chatgpt, openai)
    \\  simplex-agent --region <region>            Set AWS region for Bedrock
    \\  simplex-agent -p, --prompt <text>          Run a single prompt headlessly and exit
    \\  simplex-agent --max-steps <n>              Max model steps per turn (0 = unlimited)
    \\  simplex-agent recall [query...] [opts]     Search past session logs (workspace, --assistant, --all, --dir)
    \\  simplex-agent recall event <sid> <offset>  Read a specific journal event by session ID and offset
    \\  simplex-agent recall turn <sid> <turn_id>  Read all journal events belonging to a turn
    \\  simplex-agent mcp serve                    Run Simplex stdio MCP server (codemode, recall, proxied MCPs)
    \\  simplex-agent config [set|unset] [...]     Show or edit .simplex/config.json
    \\  simplex-agent hooks list [--json]          Show effective hooks and repo-hook trust status
    \\  simplex-agent hooks trust [path]           SHA-256 pin and trust a repo .simplex/hooks.json
    \\  simplex-agent hooks untrust [path]         Revoke trust for a repo .simplex/hooks.json
    \\  simplex-agent hooks import-claude [opts]   Import Claude Code hooks into global config
    \\  simplex-agent hooks test <event> [opts]    Run configured hooks against a synthetic payload
    \\  simplex-agent hooks log [--limit N] [--json]  Show recent hook_event entries from journals
    \\  simplex-agent login                        Sign in with ChatGPT OAuth
    \\  simplex-agent login --no-browser           Print OAuth URL without opening browser
    \\  simplex-agent status                       Show ChatGPT OAuth status
    \\  simplex-agent logout                       Remove stored ChatGPT credentials
    \\
    \\Environment:
    \\  SIMPLEX_MODEL=<provider/model>
    \\  SIMPLEX_BASE_URL=https://...
    \\  SIMPLEX_API_KEY=<token>
    \\  AWS_REGION / SIMPLEX_BEDROCK_REGION=us-east-1
    \\  AWS_BEARER_TOKEN_BEDROCK / AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY / AWS_PROFILE
    \\  SIMPLEX_BEDROCK_MAX_TOKENS=<n>          Output tokens per Bedrock Converse reply, model reasoning included; default is the model's maximum, or 8192 for unknown models (not used for Mantle)
    \\  SIMPLEX_BEDROCK_ENDPOINT=https://...
    \\  SIMPLEX_AGY_BIN=/path/to/agy
    \\  SIMPLEX_LAYOUT=plain|clauses|codeshape|calm
    \\  SIMPLEX_THINKING=on|off
    \\  SIMPLEX_TOOL_CARDS=compact|codeshape
    \\  SIMPLEX_TOOL_CARD_LINES=<n>
    \\  SIMPLEX_EFFORT=none|minimal|low|medium|high|max
    \\  SIMPLEX_MAX_STEPS=<n>
    \\  SIMPLEX_MAX_WORKERS=<n>                 Override each Assistant worker budget
    \\  SIMPLEX_ASSISTANT_DIR=/path/to/state    Override ~/.simplex/assistant (or --assistant-dir <path>)
    \\  SIMPLEX_HOME=/path/to/global/simplex/dir
    \\  SIMPLEX_AGENTS_FILE=/path/to/extra/AGENTS.md
    \\  SIMPLEX_WORKER_AGENTS_FILE=/path/to/worker/AGENTS.md
    \\
;

pub fn resolveModel(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) error{InvalidModel}!?ModelRef {
    const raw = flags.model orelse environ_map.get("SIMPLEX_MODEL") orelse cfg.model orelse return null;
    return ModelRef.parseWithProfiles(raw, cfg.provider_profiles) orelse error.InvalidModel;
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

fn parseBedrockMaxTokens(environ_map: *const std.process.Environ.Map) ?u32 {
    const raw = environ_map.get("SIMPLEX_BEDROCK_MAX_TOKENS") orelse return null;
    const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return null;
    return if (parsed > 0) parsed else null;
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
    return firstEnvValue(environ_map, &.{
        "AWS_BEARER_TOKEN_BEDROCK",
        "SIMPLEX_BEDROCK_API_KEY",
        "SIMPLEX_BEDROCK_REGION",
        "SIMPLEX_BEDROCK_ENDPOINT",
    }) != null;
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
    assistant,
    assistant_daemon,
    assistant_control,
    wake,
    space,
    invalid_assistant_args,
    invalid_max_workers,
    invalid_args,
    config,
    hooks,
    recall,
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
    model: ?[]const u8 = null,
    region: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    max_steps: ?usize = null,
    max_workers: ?usize = null,
    assistant_dir: ?[]const u8 = null,
    web: bool = false,
    web_bind: ?[]const u8 = null,
    web_port: ?u16 = null,
    web_tailscale_auth: bool = false,
    web_cf_access_team_domain: ?[]const u8 = null,
    web_cf_access_aud: ?[]const u8 = null,
    web_cf_access_allowed_emails: [max_cli_cf_access_allowed_emails][]const u8 = undefined,
    web_cf_access_allowed_email_count: usize = 0,

    pub fn cfAccessAllowedEmails(self: *const ChatFlags) []const []const u8 {
        return self.web_cf_access_allowed_emails[0..self.web_cf_access_allowed_email_count];
    }
};

pub const max_cli_cf_access_allowed_emails: usize = 32;

fn appendCfAccessAllowedEmails(
    buf: *[max_cli_cf_access_allowed_emails][]const u8,
    count: *usize,
    raw: []const u8,
) bool {
    var added: usize = 0;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (count.* >= buf.len) return false;
        buf[count.*] = trimmed;
        count.* += 1;
        added += 1;
    }
    return added > 0;
}

pub const EffectiveOptions = struct {
    layout: codeshape_mod.LayoutMode,
    tool_reasoning: tool_card_mod.ToolReasoningMode,
    tool_reasoning_lines: ?usize,
    show_reasoning: bool,
    show_tools: bool,
    effort: provider_mod.ReasoningEffort,
    max_steps: ?usize = null,
    assistant_dir: ?[]const u8 = null,
};

fn parseAuthSubcommand(sub: []const u8, rest: []const [:0]const u8) ?CliCommand {
    if (std.mem.eql(u8, sub, "login")) {
        return if (hasFlag(rest, "--no-browser")) .login_no_browser else .login;
    }
    if (std.mem.eql(u8, sub, "logout")) return .logout;
    if (std.mem.eql(u8, sub, "status")) return .status;
    return null;
}

pub fn parseCliCommand(args: []const [:0]const u8) CliCommand {
    if (args.len <= 1) return .chat;
    const first = args[1];

    if (std.mem.eql(u8, first, "assistant")) {
        const rest = args[2..];
        if (rest.len == 1 and (hasFlag(rest, "--help") or hasFlag(rest, "-h"))) return .help;
        if (rest.len >= 1 and std.mem.eql(u8, rest[0], "daemon")) return .assistant_daemon;
        if (rest.len >= 1 and isAssistantControlSubcommand(rest[0])) return .assistant_control;
        if (parseChatFlags(rest) != null) return .assistant;
        return if (hasInvalidMaxWorkersFlag(rest)) .invalid_max_workers else .invalid_assistant_args;
    }
    if (std.mem.eql(u8, first, "wake")) {
        if (args.len == 3 and (hasFlag(args[2..], "--help") or hasFlag(args[2..], "-h"))) return .help;
        return .wake;
    }
    if (std.mem.eql(u8, first, "space") or std.mem.eql(u8, first, "spaces") or std.mem.eql(u8, first, "area") or std.mem.eql(u8, first, "project")) {
        return .space;
    }
    if (std.mem.eql(u8, first, "config")) return .config;
    if (std.mem.eql(u8, first, "hooks")) return .hooks;
    if (std.mem.eql(u8, first, "recall")) return .recall;
    if (std.mem.eql(u8, first, "mcp")) {
        if (args.len == 3 and std.mem.eql(u8, args[2], "serve")) return .mcp_serve;
        if (args.len == 3 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h") or std.mem.eql(u8, args[2], "help"))) return .help;
        return .invalid_args;
    }
    if (parseAuthSubcommand(first, args[2..])) |auth_cmd| return auth_cmd;
    if (std.mem.eql(u8, first, "version") or std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        return .version;
    }
    if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        return .help;
    }
    if (std.mem.eql(u8, first, "auth") and args.len >= 3) {
        if (parseAuthSubcommand(args[2], args[3..])) |auth_cmd| return auth_cmd;
    }
    if (parseChatFlags(args[1..])) |flags| {
        if (flags.assistant_dir == null and !flags.web and flags.web_bind == null and flags.web_port == null and !flags.web_tailscale_auth and flags.web_cf_access_team_domain == null and flags.web_cf_access_aud == null and flags.web_cf_access_allowed_email_count == 0) return .chat;
    }
    return if (hasInvalidMaxWorkersFlag(args[1..])) .invalid_max_workers else .invalid_args;
}

pub fn formatInvalidArgsError(allocator: std.mem.Allocator, args: []const [:0]const u8) error{OutOfMemory}![]u8 {
    if (args.len <= 1) return allocator.dupe(u8, "Invalid arguments. Run simplex-agent --help.\n");
    const first = args[1];
    if (std.mem.eql(u8, first, "mcp")) {
        return allocator.dupe(u8, "Invalid mcp subcommand. Expected: simplex-agent mcp serve\n");
    }
    if (std.mem.eql(u8, first, "auth")) {
        return allocator.dupe(u8, "Invalid auth subcommand. Expected: simplex-agent auth <login|logout|status>\n");
    }
    if (std.mem.startsWith(u8, first, "-")) {
        return std.fmt.allocPrint(allocator, "Unknown or invalid option \"{s}\". Run simplex-agent --help.\n", .{first});
    }
    return std.fmt.allocPrint(allocator, "Unknown command \"{s}\". Run simplex-agent --help.\n", .{first});
}

fn hasInvalidMaxWorkersFlag(args: []const [:0]const u8) bool {
    for (args, 0..) |arg, idx| {
        if (!std.mem.eql(u8, arg, "--max-workers") and !std.mem.startsWith(u8, arg, "--max-workers=")) continue;
        var i = idx;
        const raw = consumeFlagValue(args, &i, "--max-workers") orelse return true;
        if (config_mod.parseMaxWorkers(raw) == null) return true;
    }
    return false;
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

fn isAssistantControlSubcommand(sub: []const u8) bool {
    return std.mem.eql(u8, sub, "status") or
        std.mem.eql(u8, sub, "trigger") or
        std.mem.eql(u8, sub, "steer") or
        std.mem.eql(u8, sub, "approve") or
        std.mem.eql(u8, sub, "cancel") or
        std.mem.eql(u8, sub, "stop") or
        std.mem.eql(u8, sub, "upgrade") or
        std.mem.eql(u8, sub, "reload") or
        std.mem.eql(u8, sub, "restart") or
        std.mem.eql(u8, sub, "gc") or
        std.mem.eql(u8, sub, "rollback-check") or
        std.mem.eql(u8, sub, "web-url");
}

pub const assistant_daemon_usage =
    \\Usage:
    \\  simplex-agent assistant daemon [--assistant-dir <dir>] [--max-workers <n>] [-m|--model <provider/model>] [--effort <level>] [--region <region>] [--web] [--web-bind <addr>] [--web-port <port>] [--web-tailscale-auth] [--web-cf-access-team-domain <domain>] [--web-cf-access-aud <aud>] [--web-cf-access-allowed-email <email>]
    \\
;

pub const AssistantDaemonFlags = struct {
    action: enum { run, help } = .run,
    assistant_dir: ?[]const u8 = null,
    max_workers: ?usize = null,
    model: ?[]const u8 = null,
    effort: ?EffortFlag = null,
    region: ?[]const u8 = null,
    web: bool = false,
    web_bind: ?[]const u8 = null,
    web_port: ?u16 = null,
    web_tailscale_auth: bool = false,
    web_cf_access_team_domain: ?[]const u8 = null,
    web_cf_access_aud: ?[]const u8 = null,
    web_cf_access_allowed_emails: [max_cli_cf_access_allowed_emails][]const u8 = undefined,
    web_cf_access_allowed_email_count: usize = 0,

    pub fn cfAccessAllowedEmails(self: *const AssistantDaemonFlags) []const []const u8 {
        return self.web_cf_access_allowed_emails[0..self.web_cf_access_allowed_email_count];
    }
};

pub fn parseAssistantDaemonFlags(args: []const [:0]const u8) ?AssistantDaemonFlags {
    var flags: AssistantDaemonFlags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
            return .{ .action = .help };
        } else if (consumeFlagValue(args, &i, "--assistant-dir")) |dir| {
            if (flags.assistant_dir != null or !validDirectoryFlag(dir)) return null;
            flags.assistant_dir = dir;
        } else if (consumeFlagValue(args, &i, "--max-workers")) |raw| {
            const parsed = config_mod.parseMaxWorkers(raw) orelse return null;
            if (flags.max_workers != null) return null;
            flags.max_workers = parsed;
        } else if (consumeFlagValue(args, &i, "--model") orelse consumeFlagValue(args, &i, "-m")) |raw| {
            if (flags.model != null or std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.model = raw;
        } else if (consumeFlagValue(args, &i, "--effort")) |raw| {
            if (flags.effort != null) return null;
            if (std.ascii.eqlIgnoreCase(raw, "default")) {
                flags.effort = .default;
            } else {
                const eff = provider_mod.ReasoningEffort.parse(raw) orelse return null;
                flags.effort = .{ .level = eff };
            }
        } else if (consumeFlagValue(args, &i, "--region")) |raw| {
            if (flags.region != null or std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
            flags.region = raw;
        } else if (std.mem.eql(u8, arg, "--web")) {
            flags.web = true;
        } else if (consumeFlagValue(args, &i, "--web-bind")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (flags.web_bind != null or trimmed.len == 0) return null;
            flags.web_bind = trimmed;
        } else if (consumeFlagValue(args, &i, "--web-port")) |raw| {
            if (flags.web_port != null) return null;
            flags.web_port = std.fmt.parseInt(u16, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return null;
        } else if (std.mem.eql(u8, arg, "--web-tailscale-auth")) {
            flags.web_tailscale_auth = true;
        } else if (consumeFlagValue(args, &i, "--web-cf-access-team-domain")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (flags.web_cf_access_team_domain != null or trimmed.len == 0) return null;
            flags.web_cf_access_team_domain = trimmed;
        } else if (consumeFlagValue(args, &i, "--web-cf-access-aud")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (flags.web_cf_access_aud != null or trimmed.len == 0) return null;
            flags.web_cf_access_aud = trimmed;
        } else if (consumeFlagValue(args, &i, "--web-cf-access-allowed-email")) |raw| {
            if (!appendCfAccessAllowedEmails(&flags.web_cf_access_allowed_emails, &flags.web_cf_access_allowed_email_count, raw)) return null;
        } else {
            return null;
        }
    }
    return flags;
}

pub const assistant_control_usage =
    \\Usage:
    \\  simplex-agent assistant status [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant trigger --goal <text> [--model <provider/id>] [--thinking <effort>] [--title <t>] [--space <slug>] [--place <slug>] [--cwd <path>] [--source <name>] [--idempotency-key <key>] [--payload <text>] [--isolation <readonly|worktree>] [--expect <push|pr>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant steer <id> <instruction> [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant approve <id> <answer> [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant cancel <id> [--unless-needs-you] [--rev <n>] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant gc [--dry-run] [--no-fetch] [--include-local-merged] [--assistant-dir <dir>] [--json]
    \\  simplex-agent assistant web-url [--assistant-dir <dir>] [--tailscale] [--json]
    \\  simplex-agent assistant stop [--assistant-dir <dir>] [--json]
    \\
    \\Cancel guards require a daemon that supports them. --unless-needs-you protects pending human decisions;
    \\--rev <n> requires the job's current revision to match.
    \\
;

pub const AssistantControlFlags = struct {
    action: enum { status, trigger, steer, approve, cancel, stop, upgrade, gc, web_url, rollback_check, help },
    assistant_dir: ?[]const u8 = null,
    json: bool = false,
    goal: ?[]const u8 = null,
    title: ?[]const u8 = null,
    space: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    source: ?[]const u8 = null,
    idempotency_key: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    isolation: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    expect: ?[]const u8 = null,
    id: ?[]const u8 = null,
    answer: ?[]const u8 = null,
    instruction: ?[]const u8 = null,
    rev: ?u64 = null,
    unless_needs_you: bool = false,
    bin: ?[]const u8 = null,
    wait_idle_ms: ?u64 = null,
    force: bool = false,
    tailscale: bool = false,
    dry_run: bool = false,
    no_fetch: bool = false,
    include_local_merged: bool = false,
};

pub fn parseAssistantControlFlags(args: []const [:0]const u8) ?AssistantControlFlags {
    if (args.len == 0) return null;
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "help")) {
        return .{ .action = .help };
    }
    const action = std.StaticStringMap(@FieldType(AssistantControlFlags, "action")).initComptime(.{
        .{ "status", .status },
        .{ "trigger", .trigger },
        .{ "approve", .approve },
        .{ "steer", .steer },
        .{ "cancel", .cancel },
        .{ "stop", .stop },
        .{ "upgrade", .upgrade },
        .{ "reload", .upgrade },
        .{ "restart", .upgrade },
        .{ "gc", .gc },
        .{ "rollback-check", .rollback_check },
        .{ "web-url", .web_url },
    }).get(args[0]) orelse return null;

    var flags: AssistantControlFlags = .{ .action = action };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .{ .action = .help };
        } else if (std.mem.eql(u8, arg, "--json")) {
            flags.json = true;
        } else if (consumeFlagValue(args, &i, "--assistant-dir")) |dir| {
            if (flags.assistant_dir != null or !validDirectoryFlag(dir)) return null;
            flags.assistant_dir = dir;
        } else if (consumeFlagValue(args, &i, "--goal")) |goal| {
            if (flags.action != .trigger or flags.goal != null or std.mem.trim(u8, goal, " \t\r\n").len == 0) return null;
            flags.goal = goal;
        } else if (consumeFlagValue(args, &i, "--title")) |title| {
            if (flags.action != .trigger or flags.title != null) return null;
            flags.title = title;
        } else if (consumeFlagValue(args, &i, "--space") orelse consumeFlagValue(args, &i, "--place")) |space| {
            if (flags.action != .trigger or flags.space != null or flags.cwd != null or std.mem.trim(u8, space, " \t\r\n").len == 0) return null;
            flags.space = space;
        } else if (consumeFlagValue(args, &i, "--cwd")) |cwd| {
            if (flags.action != .trigger or flags.cwd != null or flags.space != null or !validDirectoryFlag(cwd)) return null;
            flags.cwd = cwd;
        } else if (consumeFlagValue(args, &i, "--source")) |source| {
            if (flags.action != .trigger or flags.source != null) return null;
            flags.source = source;
        } else if (consumeFlagValue(args, &i, "--idempotency-key")) |key| {
            if (flags.action != .trigger or flags.idempotency_key != null or key.len == 0 or key.len > 128) return null;
            flags.idempotency_key = key;
        } else if (consumeFlagValue(args, &i, "--payload")) |payload| {
            if (flags.action != .trigger or flags.payload != null) return null;
            flags.payload = payload;
        } else if (consumeFlagValue(args, &i, "--isolation")) |iso| {
            if (flags.action != .trigger or flags.isolation != null or std.mem.trim(u8, iso, " \t\r\n").len == 0) return null;
            flags.isolation = iso;
        } else if (consumeFlagValue(args, &i, "--model")) |model| {
            if (flags.action != .trigger or flags.model != null or ModelRef.parseSyntax(model) == null) return null;
            flags.model = model;
        } else if (consumeFlagValue(args, &i, "--thinking")) |thinking| {
            if (flags.action != .trigger or flags.thinking != null or provider_mod.ReasoningEffort.parse(thinking) == null) return null;
            flags.thinking = thinking;
        } else if (consumeFlagValue(args, &i, "--expect")) |expect| {
            if (flags.action != .trigger or flags.expect != null or
                (!std.mem.eql(u8, expect, "push") and !std.mem.eql(u8, expect, "pr"))) return null;
            flags.expect = expect;
        } else if (std.mem.eql(u8, arg, "--unless-needs-you")) {
            if (flags.action != .cancel) return null;
            flags.unless_needs_you = true;
        } else if (consumeFlagValue(args, &i, "--rev")) |raw_rev| {
            if ((flags.action != .approve and flags.action != .steer and flags.action != .cancel) or flags.rev != null) return null;
            flags.rev = std.fmt.parseInt(u64, std.mem.trim(u8, raw_rev, " \t\r\n"), 10) catch return null;
        } else if (consumeFlagValue(args, &i, "--bin")) |bin| {
            if (flags.action != .upgrade or flags.bin != null or std.mem.trim(u8, bin, " \t\r\n").len == 0) return null;
            flags.bin = bin;
        } else if (consumeFlagValue(args, &i, "--wait-idle-ms")) |raw_wait| {
            if (flags.action != .upgrade or flags.wait_idle_ms != null) return null;
            const parsed = std.fmt.parseInt(u64, std.mem.trim(u8, raw_wait, " \t\r\n"), 10) catch return null;
            if (parsed > 600_000) return null;
            flags.wait_idle_ms = parsed;
        } else if (std.mem.eql(u8, arg, "--force")) {
            if (flags.action != .upgrade) return null;
            flags.force = true;
        } else if (std.mem.eql(u8, arg, "--tailscale")) {
            if (flags.action != .web_url) return null;
            flags.tailscale = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            if (flags.action != .gc) return null;
            flags.dry_run = true;
        } else if (std.mem.eql(u8, arg, "--no-fetch")) {
            if (flags.action != .gc) return null;
            flags.no_fetch = true;
        } else if (std.mem.eql(u8, arg, "--include-local-merged")) {
            if (flags.action != .gc) return null;
            flags.include_local_merged = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return null;
        } else {
            switch (flags.action) {
                .approve, .steer => {
                    if (std.mem.trim(u8, arg, " \t\r\n").len == 0) return null;
                    if (flags.id == null) {
                        flags.id = arg;
                    } else {
                        const value = if (flags.action == .steer) &flags.instruction else &flags.answer;
                        if (value.* != null) return null;
                        value.* = arg;
                    }
                },
                .cancel => {
                    if (flags.id != null or std.mem.trim(u8, arg, " \t\r\n").len == 0) return null;
                    flags.id = arg;
                },
                else => return null,
            }
        }
    }

    switch (flags.action) {
        .status, .stop, .upgrade, .gc, .web_url, .help => {},
        .rollback_check => if (flags.assistant_dir == null) return null,
        .trigger => if (flags.goal == null) return null,
        .approve => if (flags.id == null or flags.answer == null) return null,
        .steer => if (flags.id == null or flags.instruction == null) return null,
        .cancel => if (flags.id == null) return null,
    }
    return flags;
}

pub const wake_usage =
    \\Usage:
    \\  simplex-agent wake --due [--assistant-dir <dir>]
    \\  simplex-agent wake install-timer [--assistant-dir <dir>] [--interval <seconds>] [--unit-dir <dir>]
    \\  simplex-agent wake uninstall-timer [--unit-dir <dir>]
    \\  --unit-dir writes/removes files only; does not contact the system timer manager.
    \\
;

pub const WakeFlags = struct {
    action: enum { due, install, uninstall },
    assistant_dir: ?[]const u8 = null,
    unit_dir: ?[]const u8 = null,
    interval_seconds: ?u32 = null,
};

pub fn parseWakeFlags(args: []const [:0]const u8) ?WakeFlags {
    if (args.len == 0) return null;
    const action = std.StaticStringMap(@FieldType(WakeFlags, "action")).initComptime(.{
        .{ "--due", .due },
        .{ "install-timer", .install },
        .{ "uninstall-timer", .uninstall },
    }).get(args[0]) orelse return null;
    var flags: WakeFlags = .{ .action = action };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (consumeFlagValue(args, &i, "--assistant-dir")) |path| {
            if (flags.action == .uninstall or flags.assistant_dir != null or !validDirectoryFlag(path)) return null;
            flags.assistant_dir = path;
        } else if (consumeFlagValue(args, &i, "--unit-dir")) |path| {
            if (flags.action == .due or flags.unit_dir != null or !validDirectoryFlag(path)) return null;
            flags.unit_dir = path;
        } else if (consumeFlagValue(args, &i, "--interval")) |raw| {
            if (flags.action != .install or flags.interval_seconds != null) return null;
            flags.interval_seconds = parseWakeIntervalSeconds(raw) orelse return null;
        } else return null;
    }
    return flags;
}

fn parseWakeIntervalSeconds(raw: []const u8) ?u32 {
    const seconds = if (std.mem.endsWith(u8, raw, "s")) raw[0 .. raw.len - 1] else raw;
    if (seconds.len == 0) return null;
    for (seconds) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseInt(u32, seconds, 10) catch return null;
    return if (value > 0) value else null;
}

pub const space_usage =
    \\Usage:
    \\  simplex-agent space list [--json] [--assistant-dir <dir>]
    \\  simplex-agent space show <slug> [--json] [--assistant-dir <dir>]
    \\  simplex-agent space new <slug> [--summary <text>] [--assistant-dir <dir>]
    \\  simplex-agent space add <path> [--slug <slug>] [--assistant-dir <dir>]
    \\  simplex-agent space rm <slug> [--assistant-dir <dir>]
    \\
;

pub const SpaceFlags = struct {
    action: enum { list, show, new, add, rm, help },
    target: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    assistant_dir: ?[]const u8 = null,
    json: bool = false,
};

pub fn parseSpaceFlags(args: []const [:0]const u8) ?SpaceFlags {
    if (args.len == 0) return .{ .action = .help };
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "help")) {
        return .{ .action = .help };
    }
    const action = std.StaticStringMap(@FieldType(SpaceFlags, "action")).initComptime(.{
        .{ "list", .list },
        .{ "ls", .list },
        .{ "show", .show },
        .{ "new", .new },
        .{ "add", .add },
        .{ "rm", .rm },
    }).get(args[0]) orelse return null;

    var flags: SpaceFlags = .{ .action = action };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .{ .action = .help };
        } else if (std.mem.eql(u8, arg, "--json")) {
            if (flags.action != .list and flags.action != .show) return null;
            flags.json = true;
        } else if (consumeFlagValue(args, &i, "--assistant-dir")) |dir| {
            if (flags.assistant_dir != null or !validDirectoryFlag(dir)) return null;
            flags.assistant_dir = dir;
        } else if (consumeFlagValue(args, &i, "--summary")) |summary| {
            if (flags.action != .new or flags.summary != null) return null;
            flags.summary = summary;
        } else if (consumeFlagValue(args, &i, "--slug")) |slug| {
            if (flags.action != .add or flags.slug != null or slug.len == 0) return null;
            flags.slug = slug;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return null;
        } else {
            if (flags.action == .list or flags.target != null) return null;
            flags.target = arg;
        }
    }
    if (flags.action != .list and flags.target == null) return null;
    return flags;
}

fn validDirectoryFlag(path: []const u8) bool {
    return std.mem.trim(u8, path, " \t\r\n").len != 0 and !std.mem.startsWith(u8, path, "--");
}

const BoolFlagMatch = union(enum) {
    not_matched,
    invalid,
    value: bool,
};

fn parseThinkingFlag(arg: []const u8) BoolFlagMatch {
    if (std.mem.eql(u8, arg, "--thinking") or std.mem.eql(u8, arg, "--reasoning")) {
        return .{ .value = true };
    }
    if (std.mem.eql(u8, arg, "--no-thinking") or std.mem.eql(u8, arg, "--no-reasoning")) {
        return .{ .value = false };
    }
    for ([_][]const u8{ "--thinking=", "--reasoning=" }) |prefix| {
        if (std.mem.startsWith(u8, arg, prefix)) {
            const parsed = config_mod.parseBoolSetting(arg[prefix.len..]) orelse return .invalid;
            return .{ .value = parsed };
        }
    }
    return .not_matched;
}

fn parseTrimmedUsize(raw: []const u8) ?usize {
    return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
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
        if (consumeFlagValue(args, &i, "--model") orelse consumeFlagValue(args, &i, "-m")) |raw| {
            if (ModelRef.parseSyntax(raw) == null) return null;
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
            flags.max_steps = parseTrimmedUsize(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--max-workers")) |raw| {
            flags.max_workers = config_mod.parseMaxWorkers(raw) orelse return null;
            continue;
        }
        if (consumeFlagValue(args, &i, "--assistant-dir")) |raw| {
            if (!validDirectoryFlag(raw)) return null;
            flags.assistant_dir = raw;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--web")) {
            flags.web = true;
            continue;
        }
        if (consumeFlagValue(args, &i, "--web-bind")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            flags.web_bind = trimmed;
            continue;
        }
        if (consumeFlagValue(args, &i, "--web-port")) |raw| {
            flags.web_port = std.fmt.parseInt(u16, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return null;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--web-tailscale-auth")) {
            flags.web_tailscale_auth = true;
            continue;
        }
        if (consumeFlagValue(args, &i, "--web-cf-access-team-domain")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            flags.web_cf_access_team_domain = trimmed;
            continue;
        }
        if (consumeFlagValue(args, &i, "--web-cf-access-aud")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            flags.web_cf_access_aud = trimmed;
            continue;
        }
        if (consumeFlagValue(args, &i, "--web-cf-access-allowed-email")) |raw| {
            if (!appendCfAccessAllowedEmails(&flags.web_cf_access_allowed_emails, &flags.web_cf_access_allowed_email_count, raw)) return null;
            continue;
        }
        switch (parseThinkingFlag(args[i])) {
            .value => |enabled| {
                flags.show_reasoning = enabled;
                continue;
            },
            .invalid => return null,
            .not_matched => return null,
        }
    }
    return flags;
}

fn firstEnvValue(environ_map: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        if (environ_map.get(name)) |value| return value;
    }
    return null;
}

fn parseEnvOption(
    comptime T: type,
    environ_map: *const std.process.Environ.Map,
    names: []const []const u8,
    comptime parse_fn: fn ([]const u8) ?T,
) ?T {
    const raw = firstEnvValue(environ_map, names) orelse return null;
    return parse_fn(raw);
}

fn positiveOrNull(value: ?usize) ?usize {
    const n = value orelse return null;
    return if (n > 0) n else null;
}

pub fn resolveEffectiveOptions(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) EffectiveOptions {
    const layout = flags.layout orelse
        parseEnvOption(codeshape_mod.LayoutMode, environ_map, &.{"SIMPLEX_LAYOUT"}, codeshape_mod.LayoutMode.parse) orelse
        cfg.layout orelse .codeshape;

    const tool_reasoning = flags.tool_reasoning orelse
        parseEnvOption(tool_card_mod.ToolReasoningMode, environ_map, &.{ "SIMPLEX_TOOL_CARDS", "SIMPLEX_TOOL_REASONING" }, tool_card_mod.ToolReasoningMode.parse) orelse
        cfg.tool_cards orelse .compact;

    const raw_lines = flags.tool_reasoning_lines orelse
        parseEnvOption(usize, environ_map, &.{ "SIMPLEX_TOOL_CARD_LINES", "SIMPLEX_TOOL_REASONING_LINES" }, config_mod.parseToolCardLines) orelse
        cfg.tool_card_lines;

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

    const show_reasoning = flags.show_reasoning orelse
        parseEnvOption(bool, environ_map, &.{ "SIMPLEX_THINKING", "SIMPLEX_REASONING" }, config_mod.parseBoolSetting) orelse
        cfg.thinking orelse false;

    const raw_max_steps = flags.max_steps orelse
        parseEnvOption(usize, environ_map, &.{"SIMPLEX_MAX_STEPS"}, parseTrimmedUsize);

    return .{
        .layout = layout,
        .tool_reasoning = tool_reasoning,
        .tool_reasoning_lines = positiveOrNull(raw_lines),
        .show_reasoning = show_reasoning,
        .show_tools = cfg.show_tools orelse false,
        .effort = effort,
        .max_steps = positiveOrNull(raw_max_steps),
        .assistant_dir = flags.assistant_dir orelse environ_map.get("SIMPLEX_ASSISTANT_DIR"),
    };
}

pub fn resolveMaxWorkers(
    flags: ChatFlags,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
) error{InvalidMaxWorkersEnv}!?usize {
    if (flags.max_workers) |limit| return limit;
    if (environ_map.get("SIMPLEX_MAX_WORKERS")) |raw| {
        return config_mod.parseMaxWorkers(raw) orelse error.InvalidMaxWorkersEnv;
    }
    return cfg.max_workers;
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
    owned_provider_name: ?[]u8 = null,
    owned_model: ?[]u8 = null,
    owned_region: ?[]u8 = null,
    owned_base_url: ?[]u8 = null,
    owned_api_key: ?[]u8 = null,
    owned_headers: []std.http.Header = &.{},
    max_context_tokens: ?usize = null,
    default_effort: ?provider_mod.ReasoningEffort = null,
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
            inline else => |*p| p.chatProvider(),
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
        if (self.owned_provider_name) |alias| return alias;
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
            inline else => |*p| p.config.model,
        };
    }

    pub fn displayModelLabel(self: *const ActiveProvider) []const u8 {
        const name = self.modelName();
        return if (name.len > 0) name else "no model";
    }

    pub fn modelRef(self: *const ActiveProvider) ?ModelRef {
        if (!self.isReady()) return null;
        const model = self.modelName();
        if (self.owned_provider_name) |alias| {
            return .{ .provider = .profile, .profile_alias = alias, .model = model };
        }
        return switch (self.inner) {
            .unconfigured => null,
            .openai => .{ .provider = .openai, .model = model },
            .chatgpt => .{ .provider = .chatgpt, .model = model },
            .bedrock => .{ .provider = .bedrock, .model = model },
        };
    }

    pub fn setModel(self: *ActiveProvider, new_model: []const u8) error{OutOfMemory}!void {
        self.setOwnedModel(try self.allocator.dupe(u8, new_model));
    }

    pub fn setOwnedModel(self: *ActiveProvider, model: []u8) void {
        if (self.owned_model) |prev| self.allocator.free(prev);
        self.owned_model = model;
        switch (self.inner) {
            .unconfigured => {},
            inline else => |*p| p.config.model = model,
        }
    }

    pub fn setModelErased(ctx: *anyopaque, new_model: []const u8) error{OutOfMemory}!void {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        try self.setModel(new_model);
    }

    pub fn listModelsErased(ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[][]u8 {
        const self: *ActiveProvider = @ptrCast(@alignCast(ctx));
        return switch (self.inner) {
            .unconfigured => null,
            inline else => |*p| p.fetchModels(allocator, self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            },
        };
    }

    pub fn deinit(self: *ActiveProvider) void {
        if (self.owned_provider_name) |prev| self.allocator.free(prev);
        if (self.owned_model) |prev| self.allocator.free(prev);
        if (self.owned_region) |prev| self.allocator.free(prev);
        if (self.owned_base_url) |prev| self.allocator.free(prev);
        if (self.owned_api_key) |prev| self.allocator.free(prev);
        freeOwnedHeaders(self.allocator, self.owned_headers);
        switch (self.inner) {
            .unconfigured, .openai => {},
            .chatgpt => |*p| p.deinit(),
            .bedrock => |*p| p.deinit(),
        }
    }
};

fn freeOwnedHeaders(allocator: std.mem.Allocator, headers: []std.http.Header) void {
    for (headers) |header| {
        allocator.free(header.name);
        allocator.free(header.value);
    }
    if (headers.len > 0) allocator.free(headers);
}

pub const NativeWorkers = struct {
    environ_map: *const std.process.Environ.Map,
    global_dir: ?[]const u8 = null,
    auth_path: ?[]const u8 = null,
    region_override: ?[]const u8 = null,

    pub const ModelEntry = struct {
        id: []const u8,
        provider: []const u8,
        thinking: []const provider_mod.ReasoningEffort,
    };

    pub fn initProvider(self: NativeWorkers, allocator: std.mem.Allocator, io: std.Io, model: ModelRef) !ActiveProvider {
        const cfg = try config_mod.load(allocator, io, .{ .global_dir = self.global_dir, .validate_worker_limits = false });
        defer cfg.deinit(allocator);
        return initNativeProvider(allocator, io, self.environ_map, &cfg, self.auth_path, model, self.region_override);
    }

    pub fn preflight(self: NativeWorkers, allocator: std.mem.Allocator, io: std.Io, model: ModelRef, explicit_model: bool, effort: ?provider_mod.ReasoningEffort) !void {
        const needs_catalog = explicit_model or (effort != null and model.provider == .bedrock);
        var active = try self.initProvider(allocator, io, model);
        defer active.deinit();
        if (!active.isReady()) return error.NoWorkerModel;
        if (!needs_catalog) return;
        const ids = try preflightCatalog(&active, allocator) orelse return error.WorkerCatalogUnavailable;
        defer freeModelIds(allocator, ids);
        for (ids) |id| {
            if (!std.mem.eql(u8, model.model, id)) continue;
            if (effort) |value| {
                const supported = supportedEfforts(&active, model.model);
                if (std.mem.indexOfScalar(provider_mod.ReasoningEffort, supported, value) == null) return error.WorkerEffortUnavailable;
            }
            return;
        }
        return error.WorkerModelNotAdvertised;
    }

    fn preflightCatalog(active: *ActiveProvider, allocator: std.mem.Allocator) !?[][]u8 {
        const Result = union(enum) {
            catalog: error{OutOfMemory}!?[][]u8,
            deadline: std.Io.Cancelable!void,
        };
        var buffer: [2]Result = undefined;
        var select = std.Io.Select(Result).init(active.io, &buffer);
        defer while (select.cancel()) |result| switch (result) {
            .catalog => |catalog| if (catalog catch null) |ids| freeModelIds(allocator, ids),
            .deadline => {},
        };
        try select.concurrent(.deadline, std.Io.sleep, .{ active.io, .fromMilliseconds(5000), .awake });
        try select.concurrent(.catalog, ActiveProvider.listModelsErased, .{ active, allocator });
        return switch (try select.await()) {
            .catalog => |catalog| catalog,
            .deadline => error.WorkerCatalogTimeout,
        };
    }

    pub fn listModels(self: NativeWorkers, allocator: std.mem.Allocator, io: std.Io, filter: ?[]const u8) error{OutOfMemory}![]ModelEntry {
        if (filter) |name| {
            const parsed = ModelRef.Provider.parse(name) orelse ModelRef.Provider.profile;
            if (parsed == .codex) {
                return listCodexModels(allocator, io, self.environ_map);
            }
            if (parsed.acpBackend() != null) return &.{};
        }
        var entries: std.ArrayList(ModelEntry) = .empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry.id);
            entries.deinit(allocator);
        }
        const cfg = config_mod.load(allocator, io, .{ .global_dir = self.global_dir, .validate_worker_limits = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMaxWorkers => unreachable,
        };
        defer cfg.deinit(allocator);
        for ([_]ModelRef.Provider{ .bedrock, .chatgpt, .openai }) |provider| {
            const provider_name = @tagName(provider);
            if (filter) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, provider_name)) continue;
            var active = initNativeProvider(allocator, io, self.environ_map, &cfg, self.auth_path, .{ .provider = provider, .model = "" }, self.region_override) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer active.deinit();
            try appendNativeModelEntries(allocator, &entries, &active, .{ .provider = provider, .model = "" });
        }
        for (cfg.provider_profiles) |profile| {
            if (filter) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, profile.alias)) continue;
            var active = initProfileProvider(allocator, io, self.environ_map, profile, "") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer active.deinit();
            try appendNativeModelEntries(allocator, &entries, &active, .{ .provider = .profile, .profile_alias = profile.alias, .model = "" });
        }
        return entries.toOwnedSlice(allocator);
    }

    fn appendNativeModelEntries(
        allocator: std.mem.Allocator,
        entries: *std.ArrayList(ModelEntry),
        active: *ActiveProvider,
        provider_ref: ModelRef,
    ) error{OutOfMemory}!void {
        const ids = try ActiveProvider.listModelsErased(active, allocator) orelse return;
        defer freeModelIds(allocator, ids);
        const provider_name = provider_ref.providerName();
        for (ids) |id| {
            const ref: ModelRef = .{
                .provider = provider_ref.provider,
                .profile_alias = provider_ref.profile_alias,
                .model = id,
            };
            const qualified = try ref.allocQualified(allocator);
            errdefer allocator.free(qualified);
            try entries.append(allocator, .{
                .id = qualified,
                .provider = qualified[0..provider_name.len],
                .thinking = supportedEfforts(active, id),
            });
        }
    }

    pub fn freeModels(allocator: std.mem.Allocator, entries: []const ModelEntry) void {
        for (entries) |entry| allocator.free(entry.id);
        allocator.free(entries);
    }

    fn freeModelIds(allocator: std.mem.Allocator, ids: [][]u8) void {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }

    fn listCodexModels(allocator: std.mem.Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) error{OutOfMemory}![]ModelEntry {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch return &.{};
        var client = try codex_appserver_mod.Client.init(allocator, io, .{
            .cwd = cwd_buf[0..cwd_len],
            .host_environ = environ_map,
            .advisory_only = true,
            .sandbox = .read_only,
        });
        defer client.deinit();
        const ids = (try client.discoverModels(allocator)) orelse return &.{};
        defer freeModelIds(allocator, ids);
        var entries: std.ArrayList(ModelEntry) = .empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry.id);
            entries.deinit(allocator);
        }
        for (ids) |id| {
            const qualified = try std.fmt.allocPrint(allocator, "codex/{s}", .{id});
            errdefer allocator.free(qualified);
            try entries.append(allocator, .{
                .id = qualified,
                .provider = qualified[0.."codex".len],
                .thinking = std.enums.values(provider_mod.ReasoningEffort),
            });
        }
        return entries.toOwnedSlice(allocator);
    }

    fn supportedEfforts(active: *ActiveProvider, model: []const u8) []const provider_mod.ReasoningEffort {
        return switch (active.inner) {
            .openai, .chatgpt => std.enums.values(provider_mod.ReasoningEffort),
            .bedrock => |*bedrock| if (bedrock.routesToMantle(active.io, model)) std.enums.values(provider_mod.ReasoningEffort) else &.{},
            .unconfigured => &.{},
        };
    }
};

pub const SelectOptions = struct {
    model: ?ModelRef = null,
    region_override: ?[]const u8 = null,
};

pub fn initNativeProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
    selection: ModelRef,
    region_override: ?[]const u8,
) !ActiveProvider {
    switch (selection.provider) {
        .agy, .claude_sdk, .codex_acp, .codex => return error.Unavailable,
        .openai => {
            const base_url = resolveExplicitBaseUrl(environ_map, cfg) orelse return error.MissingBaseUrl;
            return initOpenAiProvider(allocator, io, environ_map, cfg, base_url, selection.model);
        },
        .bedrock => {
            const region = try resolveRegionAlloc(allocator, io, environ_map, cfg, region_override) orelse return error.MissingRegion;
            defer allocator.free(region);
            return initBedrockProvider(allocator, io, environ_map, cfg, region, selection.model);
        },
        .chatgpt => {
            const path = auth_path orelse return error.NotLoggedIn;
            const creds = try chatgpt_oauth_mod.loadCredentials(allocator, io, path) orelse return error.NotLoggedIn;
            return initChatGptProvider(allocator, io, environ_map, path, creds, selection.model);
        },
        .profile => {
            const alias = selection.profile_alias orelse return error.UnknownProviderProfile;
            const profile = cfg.findProviderProfile(alias) orelse return error.UnknownProviderProfile;
            return initProfileProvider(allocator, io, environ_map, profile, selection.model);
        },
    }
}

pub fn initProfileProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    profile: config_mod.ProviderProfile,
    model: []const u8,
) error{OutOfMemory}!ActiveProvider {
    const owned_alias = try allocator.dupe(u8, profile.alias);
    errdefer allocator.free(owned_alias);
    const owned_base = try allocator.dupe(u8, profile.base_url);
    errdefer allocator.free(owned_base);
    const owned_model = if (model.len > 0) try allocator.dupe(u8, model) else null;
    errdefer if (owned_model) |m| allocator.free(m);

    const raw_key: ?[]const u8 = blk: {
        if (profile.api_key_env) |env_name| {
            if (environ_map.get(env_name)) |env_val| {
                if (env_val.len > 0) break :blk env_val;
            }
        }
        break :blk profile.api_key;
    };
    const owned_key = if (raw_key) |k| try allocator.dupe(u8, k) else null;
    errdefer if (owned_key) |k| allocator.free(k);

    var expanded_headers: std.ArrayList(std.http.Header) = .empty;
    errdefer {
        for (expanded_headers.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        expanded_headers.deinit(allocator);
    }
    for (profile.headers) |entry| {
        const expanded = try config_mod.expandEnvTemplate(allocator, entry.value, environ_map);
        errdefer allocator.free(expanded);
        if (std.mem.indexOfAny(u8, expanded, "\r\n\x00") != null) {
            allocator.free(expanded);
            continue;
        }
        const owned_name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(owned_name);
        try expanded_headers.append(allocator, .{ .name = owned_name, .value = expanded });
    }
    const owned_headers = try expanded_headers.toOwnedSlice(allocator);
    errdefer freeOwnedHeaders(allocator, owned_headers);

    return .{
        .allocator = allocator,
        .io = io,
        .owned_provider_name = owned_alias,
        .owned_model = owned_model,
        .owned_base_url = owned_base,
        .owned_api_key = owned_key,
        .owned_headers = owned_headers,
        .max_context_tokens = profile.max_context,
        .default_effort = profile.default_effort,
        .inner = .{ .openai = OpenAiCompatProvider.init(.{
            .base_url = owned_base,
            .model = owned_model orelse "",
            .api_key = owned_key,
            .extra_headers = owned_headers,
            .reasoning_mode = profile.reasoning_mode orelse .reasoning_effort,
        }) },
    };
}

pub fn selectProviderWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const config_mod.LoadedConfig,
    auth_path: ?[]const u8,
    options: SelectOptions,
) !ActiveProvider {
    const selection = options.model orelse try resolveModel(.{}, environ_map, cfg);
    if (selection) |selected| {
        if (selected.provider == .claude_sdk or selected.provider == .codex_acp or selected.provider == .codex) {
            return .{ .allocator = allocator, .io = io, .inner = .unconfigured };
        }
        if (selected.provider.acpBackend() == null) {
            return initNativeProvider(allocator, io, environ_map, cfg, auth_path, selected, options.region_override) catch |err| {
                const message = switch (err) {
                    error.MissingRegion => "Bedrock requires a region. Set AWS_REGION (or --region / `simplex-agent config set region <region>`).\n",
                    error.MissingBaseUrl => "OpenAI-compatible provider requires SIMPLEX_BASE_URL (or OPENAI_API_KEY / `simplex-agent config set base_url <url>`).\n",
                    error.NotLoggedIn => "Not logged in to ChatGPT. Run `simplex-agent login` first.\n",
                    error.UnknownProviderProfile => "Unknown provider profile. Define it under \"providers\" in ~/.simplex/config.json.\n",
                    else => return err,
                };
                try writeStderr(io, message);
                return err;
            };
        }
    }

    if (resolveExplicitBaseUrl(environ_map, cfg)) |base_url| {
        return initOpenAiProvider(allocator, io, environ_map, cfg, base_url, "");
    }
    if (hasBedrockEnvSignal(environ_map)) {
        if (try resolveRegionAlloc(allocator, io, environ_map, cfg, options.region_override)) |region| {
            defer allocator.free(region);
            return initBedrockProvider(allocator, io, environ_map, cfg, region, "");
        }
    }
    if (auth_path) |path| {
        if (try chatgpt_oauth_mod.loadCredentials(allocator, io, path)) |creds| {
            return initChatGptProvider(allocator, io, environ_map, path, creds, "");
        }
    }
    return .{ .allocator = allocator, .io = io, .inner = .unconfigured };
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
    errdefer creds.deinit(allocator);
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

fn writeToFile(io: std.Io, file: std.Io.File, text: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

pub fn writeStdout(io: std.Io, text: []const u8) !void {
    try writeToFile(io, std.Io.File.stdout(), text);
}

pub fn writeStderr(io: std.Io, text: []const u8) !void {
    try writeToFile(io, std.Io.File.stderr(), text);
}

fn resolveConfigPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    scope: config_mod.Scope,
) ![]u8 {
    return switch (scope) {
        .global => try config_mod.resolveGlobalConfigPath(allocator, environ_map) orelse return error.MissingHomeDirectory,
        .project => try config_mod.resolveProjectConfigPath(allocator, io),
    };
}

fn runConfigShow(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) !void {
    const cfg = config_mod.loadForWorkspace(allocator, io, environ_map) catch |err| switch (err) {
        error.InvalidMaxWorkers => {
            try writeStderr(io, "Config max_workers must be a positive integer (including profile limits).\n");
            return err;
        },
        else => return err,
    };
    defer cfg.deinit(allocator);
    const opts = resolveEffectiveOptions(.{}, environ_map, &cfg);
    const max_workers = resolveMaxWorkers(.{}, environ_map, &cfg) catch |err| {
        try writeStderr(io, "SIMPLEX_MAX_WORKERS must be a positive integer.\n");
        return err;
    };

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
    try out.print(
        allocator,
        "layout = {s}\nthinking = {s}\nshow_tools = {s}\ntool_cards = {s}\ntool_card_lines = {s}\neffort = {s}\nmodel = {s}\nbase_url = {s}\nregion = {s}\napi_key = {s}\nassistant.workspace = {s}\n",
        .{
            opts.layout.name(),
            if (opts.show_reasoning) "on" else "off",
            if (opts.show_tools) "true" else "false",
            opts.tool_reasoning.name(),
            lines_label,
            opts.effort.name(),
            environ_map.get("SIMPLEX_MODEL") orelse cfg.model orelse "(unset)",
            resolveExplicitBaseUrl(environ_map, &cfg) orelse "(unset)",
            resolved_region orelse "(unset)",
            if (has_api_key) "(set)" else "(unset)",
            cfg.assistant_workspace orelse "(unset)",
        },
    );
    if (max_workers) |count| {
        try out.print(allocator, "max_workers = {d}\n", .{count});
    } else {
        try out.appendSlice(allocator, "max_workers = auto / profile\n");
    }
    try out.print(allocator, "review.cdp = {s}\n", .{if (cfg.review().cdp) "true" else "false"});
    if (cfg.provider_profiles.len > 0) {
        try out.appendSlice(allocator, "\nProviders:\n");
        for (cfg.provider_profiles) |profile| {
            try out.print(allocator, "  {s} ({s}) = {s}", .{ profile.alias, profile.dialect.name(), profile.base_url });
            if (profile.default_model) |default_model| try out.print(allocator, " · default_model={s}", .{default_model});
            if (profile.default_effort) |eff| try out.print(allocator, " · default_effort={s}", .{eff.name()});
            if (profile.reasoning_mode) |mode| try out.print(allocator, " · reasoning_mode={s}", .{mode.name()});
            if (profile.max_context) |max_ctx| try out.print(allocator, " · max_context={d}", .{max_ctx});
            if (profile.api_key_env) |env_name| {
                try out.print(allocator, " · api_key_env={s}", .{env_name});
            } else if (profile.api_key != null) {
                try out.appendSlice(allocator, " · api_key=(set)");
            }
            if (profile.headers.len > 0) {
                try out.appendSlice(allocator, " · headers=");
                for (profile.headers, 0..) |h, hidx| {
                    if (hidx > 0) try out.append(allocator, ',');
                    try out.appendSlice(allocator, h.name);
                }
            }
            try out.append(allocator, '\n');
        }
    }
    if (cfg.paths.len > 0) {
        try out.appendSlice(allocator, "\nLoaded files:\n");
        for (cfg.paths) |path| {
            try out.print(allocator, "  {s}\n", .{path});
        }
    } else {
        try out.appendSlice(allocator, "\nLoaded files: (none)\n");
    }
    try writeStdout(io, out.items);
}

fn runConfigEdit(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    is_set: bool,
    sub_args: []const [:0]const u8,
) !void {
    var idx: usize = 1;
    var scope: config_mod.Scope = .global;
    if (idx < sub_args.len and (std.mem.eql(u8, sub_args[idx], "--project") or std.mem.eql(u8, sub_args[idx], "--local"))) {
        scope = .project;
        idx += 1;
    } else if (idx < sub_args.len and std.mem.eql(u8, sub_args[idx], "--global")) {
        scope = .global;
        idx += 1;
    }

    const needed: usize = if (is_set) 2 else 1;
    if (sub_args.len - idx != needed) {
        try writeStderr(io, "Usage: simplex-agent config set [--project] <key> <value> | unset [--project] <key>\n");
        return error.InvalidArguments;
    }

    const key = sub_args[idx];
    if (scope == .project and config_mod.isGlobalOnlyKey(key)) {
        const msg = if (config_mod.isAssistantKey(key))
            "Assistant settings are global. Omit --project.\n"
        else
            "Provider endpoints and credentials are global. Omit --project.\n";
        try writeStderr(io, msg);
        return error.InvalidArguments;
    }
    const maybe_val: ?[]const u8 = if (is_set) sub_args[idx + 1] else null;
    const target_path = try resolveConfigPath(allocator, io, environ_map, scope);
    defer allocator.free(target_path);

    const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map);
    defer if (global_dir) |d| allocator.free(d);
    const global_cfg = config_mod.load(allocator, io, .{ .global_dir = global_dir, .validate_worker_limits = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMaxWorkers => unreachable,
    };
    defer global_cfg.deinit(allocator);

    config_mod.setKeyInFileWithProfiles(allocator, io, target_path, key, maybe_val, global_cfg.provider_profiles) catch |err| switch (err) {
        error.UnknownKey => {
            const msg = try std.fmt.allocPrint(allocator, "Unknown config key \"{s}\". Known keys: layout, thinking, show_tools, tool_cards, tool_card_lines, effort, model, base_url, region, api_key, assistant.workspace, max_workers.\n", .{key});
            defer allocator.free(msg);
            try writeStderr(io, msg);
            return err;
        },
        error.InvalidValue => {
            const msg = try std.fmt.allocPrint(allocator, "Invalid value \"{s}\" for key \"{s}\".\n", .{ maybe_val orelse "", key });
            defer allocator.free(msg);
            try writeStderr(io, msg);
            return err;
        },
        error.InvalidMaxWorkers => {
            try writeStderr(io, "Fix invalid max_workers in config.json before editing another setting.\n");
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
    try writeStdout(io, msg);
}

pub fn runConfigCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) !void {
    if (sub_args.len == 0 or (sub_args.len == 1 and std.mem.eql(u8, sub_args[0], "show"))) {
        return runConfigShow(allocator, io, environ_map);
    }
    const action = sub_args[0];
    if (std.mem.eql(u8, action, "set")) {
        return runConfigEdit(allocator, io, environ_map, true, sub_args);
    }
    if (std.mem.eql(u8, action, "unset")) {
        return runConfigEdit(allocator, io, environ_map, false, sub_args);
    }
    try writeStderr(io, "Usage: simplex-agent config [show | set [--project] <key> <value> | unset [--project] <key>]\n");
    return error.InvalidArguments;
}

pub const hooks_usage =
    \\Usage:
    \\  simplex-agent hooks list [--json] [--cwd <dir>]
    \\  simplex-agent hooks trust [path] [--cwd <dir>] [--json]
    \\  simplex-agent hooks untrust [path] [--cwd <dir>] [--json]
    \\  simplex-agent hooks import-claude [--from <path>] [--dry-run] [--apply] [--json]
    \\  simplex-agent hooks test <event> [--command <cmd>] [--path <path>] [--content <text>] [--server <name>] [--tool <name>] [--args <json>] [--prompt <text>] [--response <text>] [--continuation <N>] [--cwd <dir>] [--status <status>] [--json]
    \\  simplex-agent hooks log [--session <id>] [--limit <N>] [--cwd <dir>] [--json]
    \\
    \\Events:
    \\  before_turn, before_bash, before_write, before_mcp, before_turn_end, turn_done, delegation_ready, delegation_failed, needs_you
    \\
;

pub const HooksAction = union(enum) {
    help,
    list: struct {
        json: bool = false,
        cwd: ?[]const u8 = null,
    },
    trust: struct {
        path: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        json: bool = false,
    },
    untrust: struct {
        path: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        json: bool = false,
    },
    import_claude: struct {
        from: ?[]const u8 = null,
        apply: bool = false,
        json: bool = false,
    },
    test_event: struct {
        trigger: event_log_mod.HookTrigger,
        command: []const u8 = "echo hello",
        path: []const u8 = "example.txt",
        content: []const u8 = "sample content\n",
        server: []const u8 = "demo",
        tool: []const u8 = "ping",
        arguments_json: []const u8 = "{}",
        prompt: ?[]const u8 = null,
        response: []const u8 = "Synthetic assistant response.",
        continuation_count: u32 = 0,
        cwd: ?[]const u8 = null,
        status: event_log_mod.TurnOutcome = .completed,
        json: bool = false,
    },
    log: struct {
        session_id: ?[]const u8 = null,
        limit: usize = 20,
        cwd: ?[]const u8 = null,
        json: bool = false,
    },
};

fn parseTurnOutcome(raw: []const u8) ?event_log_mod.TurnOutcome {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "completed")) return .completed;
    if (std.ascii.eqlIgnoreCase(trimmed, "cancelled")) return .cancelled;
    if (std.ascii.eqlIgnoreCase(trimmed, "failed") or std.ascii.eqlIgnoreCase(trimmed, "error")) return .failed;
    return null;
}

pub fn parseHooksFlags(sub_args: []const [:0]const u8) ?HooksAction {
    if (sub_args.len == 0) return .{ .list = .{} };
    const sub = sub_args[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return .help;
    }

    if (std.mem.eql(u8, sub, "list")) {
        var json = false;
        var cwd: ?[]const u8 = null;
        var i: usize = 1;
        while (i < sub_args.len) : (i += 1) {
            const arg = sub_args[i];
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (consumeFlagValue(sub_args, &i, "--cwd")) |val| {
                if (!validDirectoryFlag(val)) return null;
                cwd = val;
            } else {
                return null;
            }
        }
        return .{ .list = .{ .json = json, .cwd = cwd } };
    }

    if (std.mem.eql(u8, sub, "trust") or std.mem.eql(u8, sub, "untrust")) {
        const is_trust = std.mem.eql(u8, sub, "trust");
        var target_path: ?[]const u8 = null;
        var cwd: ?[]const u8 = null;
        var json = false;
        var i: usize = 1;
        while (i < sub_args.len) : (i += 1) {
            const arg = sub_args[i];
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (consumeFlagValue(sub_args, &i, "--cwd")) |val| {
                if (!validDirectoryFlag(val)) return null;
                cwd = val;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return null;
            } else if (target_path == null) {
                if (arg.len == 0) return null;
                target_path = arg;
            } else {
                return null;
            }
        }
        return if (is_trust)
            .{ .trust = .{ .path = target_path, .cwd = cwd, .json = json } }
        else
            .{ .untrust = .{ .path = target_path, .cwd = cwd, .json = json } };
    }

    if (std.mem.eql(u8, sub, "import-claude")) {
        var from: ?[]const u8 = null;
        var dry_run = false;
        var apply = false;
        var json = false;
        var i: usize = 1;
        while (i < sub_args.len) : (i += 1) {
            const arg = sub_args[i];
            if (std.mem.eql(u8, arg, "--dry-run")) {
                dry_run = true;
            } else if (std.mem.eql(u8, arg, "--apply")) {
                apply = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (consumeFlagValue(sub_args, &i, "--from")) |val| {
                if (val.len == 0) return null;
                from = val;
            } else {
                return null;
            }
        }
        if (dry_run and apply) return null;
        return .{ .import_claude = .{
            .from = from,
            .apply = apply,
            .json = json,
        } };
    }

    if (std.mem.eql(u8, sub, "test")) {
        if (sub_args.len < 2) return null;
        const trigger = event_log_mod.HookTrigger.parse(sub_args[1]) orelse return null;
        var command: []const u8 = "echo hello";
        var path: []const u8 = "example.txt";
        var content: []const u8 = "sample content\n";
        var server: []const u8 = "demo";
        var tool: []const u8 = "ping";
        var arguments_json: []const u8 = "{}";
        var prompt: ?[]const u8 = null;
        var response: []const u8 = "Synthetic assistant response.";
        var continuation_count: u32 = 0;
        var cwd: ?[]const u8 = null;
        var status: event_log_mod.TurnOutcome = .completed;
        var json = false;

        var i: usize = 2;
        while (i < sub_args.len) : (i += 1) {
            const arg = sub_args[i];
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (consumeFlagValue(sub_args, &i, "--command")) |val| {
                command = val;
            } else if (consumeFlagValue(sub_args, &i, "--path")) |val| {
                if (val.len == 0) return null;
                path = val;
            } else if (consumeFlagValue(sub_args, &i, "--content")) |val| {
                content = val;
            } else if (consumeFlagValue(sub_args, &i, "--server")) |val| {
                if (val.len == 0) return null;
                server = val;
            } else if (consumeFlagValue(sub_args, &i, "--tool")) |val| {
                if (val.len == 0) return null;
                tool = val;
            } else if (consumeFlagValue(sub_args, &i, "--args")) |val| {
                arguments_json = val;
            } else if (consumeFlagValue(sub_args, &i, "--prompt")) |val| {
                prompt = val;
            } else if (consumeFlagValue(sub_args, &i, "--response")) |val| {
                response = val;
            } else if (consumeFlagValue(sub_args, &i, "--continuation")) |val| {
                const parsed = parseTrimmedUsize(val) orelse return null;
                continuation_count = std.math.cast(u32, parsed) orelse return null;
            } else if (consumeFlagValue(sub_args, &i, "--cwd")) |val| {
                if (!validDirectoryFlag(val)) return null;
                cwd = val;
            } else if (consumeFlagValue(sub_args, &i, "--status")) |val| {
                status = parseTurnOutcome(val) orelse return null;
            } else {
                return null;
            }
        }
        return .{ .test_event = .{
            .trigger = trigger,
            .command = command,
            .path = path,
            .content = content,
            .server = server,
            .tool = tool,
            .arguments_json = arguments_json,
            .prompt = prompt,
            .response = response,
            .continuation_count = continuation_count,
            .cwd = cwd,
            .status = status,
            .json = json,
        } };
    }

    if (std.mem.eql(u8, sub, "log")) {
        var session_id: ?[]const u8 = null;
        var limit: usize = 20;
        var cwd: ?[]const u8 = null;
        var json = false;

        var i: usize = 1;
        while (i < sub_args.len) : (i += 1) {
            const arg = sub_args[i];
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (consumeFlagValue(sub_args, &i, "--session")) |val| {
                if (val.len == 0) return null;
                session_id = val;
            } else if (consumeFlagValue(sub_args, &i, "--limit")) |val| {
                const parsed = parseTrimmedUsize(val) orelse return null;
                if (parsed == 0) return null;
                limit = parsed;
            } else if (consumeFlagValue(sub_args, &i, "--cwd")) |val| {
                if (!validDirectoryFlag(val)) return null;
                cwd = val;
            } else {
                return null;
            }
        }
        return .{ .log = .{
            .session_id = session_id,
            .limit = limit,
            .cwd = cwd,
            .json = json,
        } };
    }

    return null;
}

pub fn executeHooksCommandAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) ![]u8 {
    const action = parseHooksFlags(sub_args) orelse return error.InvalidArguments;
    switch (action) {
        .help => return allocator.dupe(u8, hooks_usage),
        .list => |opts| {
            const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map);
            defer if (global_dir) |d| allocator.free(d);
            const cwd_owned = try resolveAbsoluteCwdOpt(allocator, io, opts.cwd);
            defer if (cwd_owned) |c| allocator.free(c);
            const loaded = try config_mod.load(allocator, io, .{
                .cwd = cwd_owned,
                .global_dir = global_dir,
                .validate_worker_limits = false,
            });
            defer loaded.deinit(allocator);
            if (opts.json) {
                const raw = try hooks_mod.formatHooksListJsonWithRepoStatus(
                    allocator,
                    loaded.hooks,
                    loaded.ignored_workspace_hooks,
                    loaded.ignored_workspace_hooks_paths,
                    loaded.repo_hook_statuses,
                );
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatHooksListTextWithRepoStatus(
                allocator,
                loaded.hooks,
                loaded.ignored_workspace_hooks,
                loaded.ignored_workspace_hooks_paths,
                loaded.repo_hook_statuses,
            );
        },
        .trust => |opts| {
            const global_dir = (try instructions_mod.resolveGlobalDir(allocator, environ_map)) orelse return error.MissingHomeDirectory;
            defer allocator.free(global_dir);
            const cwd_owned = (try resolveAbsoluteCwdOpt(allocator, io, opts.cwd)) orelse return error.FileNotFound;
            defer allocator.free(cwd_owned);

            const res = try config_mod.trustRepoHooksFile(allocator, io, global_dir, cwd_owned, opts.path);
            defer res.deinit(allocator);

            if (opts.json) {
                const raw = try hooks_mod.formatTrustResultJson(allocator, res);
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatTrustResultText(allocator, res);
        },
        .untrust => |opts| {
            const global_dir = (try instructions_mod.resolveGlobalDir(allocator, environ_map)) orelse return error.MissingHomeDirectory;
            defer allocator.free(global_dir);
            const cwd_owned = (try resolveAbsoluteCwdOpt(allocator, io, opts.cwd)) orelse return error.FileNotFound;
            defer allocator.free(cwd_owned);

            const res = try config_mod.untrustRepoHooksFile(allocator, io, global_dir, cwd_owned, opts.path);
            defer res.deinit(allocator);

            if (opts.json) {
                const raw = try hooks_mod.formatUntrustResultJson(allocator, res);
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatUntrustResultText(allocator, res);
        },
        .import_claude => |opts| {
            const source_path = if (opts.from) |from_arg| blk: {
                if (std.fs.path.isAbsolute(from_arg)) {
                    break :blk try allocator.dupe(u8, from_arg);
                }
                const cwd_owned = (try resolveAbsoluteCwdOpt(allocator, io, null)) orelse return error.FileNotFound;
                defer allocator.free(cwd_owned);
                break :blk try std.fs.path.join(allocator, &.{ cwd_owned, from_arg });
            } else blk: {
                const home = environ_map.get("HOME") orelse return error.MissingHomeDirectory;
                if (home.len == 0) return error.MissingHomeDirectory;
                break :blk try std.fs.path.join(allocator, &.{ home, ".claude", "settings.json" });
            };
            defer allocator.free(source_path);

            const target_config_path = try config_mod.resolveGlobalConfigPath(allocator, environ_map);
            defer if (target_config_path) |tp| allocator.free(tp);
            if (opts.apply and target_config_path == null) return error.MissingHomeDirectory;

            var report = try hooks_mod.importClaudeHooksFromFile(
                allocator,
                io,
                source_path,
                target_config_path,
                opts.apply,
            );
            defer report.deinit();

            if (opts.json) {
                const raw = try hooks_mod.formatClaudeImportJson(allocator, report);
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatClaudeImportText(allocator, report);
        },
        .test_event => |opts| {
            const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map);
            defer if (global_dir) |d| allocator.free(d);
            const cwd_owned = try resolveAbsoluteCwdOpt(allocator, io, opts.cwd);
            defer if (cwd_owned) |c| allocator.free(c);
            const effective_cwd: []const u8 = cwd_owned orelse "";
            const loaded = try config_mod.load(allocator, io, .{
                .cwd = if (effective_cwd.len > 0) effective_cwd else null,
                .global_dir = global_dir,
                .validate_worker_limits = false,
            });
            defer loaded.deinit(allocator);
            const report = try hooks_mod.runHooksTest(allocator, io, loaded.hooks, .{
                .trigger = opts.trigger,
                .cwd = effective_cwd,
                .command = opts.command,
                .path = opts.path,
                .content = opts.content,
                .server = opts.server,
                .tool = opts.tool,
                .arguments_json = opts.arguments_json,
                .prompt = opts.prompt orelse "Approve synthetic action?",
                .user_prompt = opts.prompt orelse "Summarize workspace status",
                .response_text = opts.response,
                .continuation_count = opts.continuation_count,
                .status = opts.status,
                .trust_store_path = loaded.hooks_trust_store_path,
            }, environ_map);
            defer report.deinit(allocator);
            if (opts.json) {
                const raw = try hooks_mod.formatHooksTestJson(allocator, report);
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatHooksTestText(allocator, report);
        },
        .log => |opts| {
            var opened_dir: ?std.Io.Dir = null;
            defer if (opened_dir) |d| d.close(io);
            const workspace: std.Io.Dir = if (opts.cwd) |dir_path| blk: {
                const d = if (std.fs.path.isAbsolute(dir_path))
                    try std.Io.Dir.openDirAbsolute(io, dir_path, .{})
                else
                    try std.Io.Dir.cwd().openDir(io, dir_path, .{});
                opened_dir = d;
                break :blk d;
            } else std.Io.Dir.cwd();

            const entries = try hooks_mod.collectHooksLog(allocator, io, workspace, opts.session_id, opts.limit);
            defer hooks_mod.freeHookLogEntries(allocator, entries);
            if (opts.json) {
                const raw = try hooks_mod.formatHooksLogJson(allocator, entries);
                defer allocator.free(raw);
                return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
            }
            return hooks_mod.formatHooksLogText(allocator, entries);
        },
    }
}

fn resolveAbsoluteCwdOpt(
    allocator: std.mem.Allocator,
    io: std.Io,
    explicit_cwd: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (explicit_cwd) |dir| {
        if (std.fs.path.isAbsolute(dir)) {
            if (std.Io.Dir.cwd().realPathFile(io, dir, &cwd_buf)) |len| {
                return try allocator.dupe(u8, cwd_buf[0..len]);
            } else |_| {
                return try allocator.dupe(u8, dir);
            }
        }
        const proc_cwd = if (std.Io.Dir.cwd().realPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| return try allocator.dupe(u8, dir);
        const joined = try std.fs.path.join(allocator, &.{ proc_cwd, dir });
        errdefer allocator.free(joined);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPathFile(io, joined, &real_buf)) |len| {
            allocator.free(joined);
            return try allocator.dupe(u8, real_buf[0..len]);
        } else |_| {
            return joined;
        }
    }
    const len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch return null;
    return try allocator.dupe(u8, cwd_buf[0..len]);
}

pub fn runHooksCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) !void {
    const output = executeHooksCommandAlloc(allocator, io, environ_map, sub_args) catch |err| switch (err) {
        error.InvalidArguments => {
            try writeStderr(io, hooks_usage);
            return error.InvalidArguments;
        },
        error.MissingHomeDirectory => {
            try writeStderr(io, "Could not resolve global Simplex home directory (HOME / SIMPLEX_HOME is unset).\n");
            return error.MissingHomeDirectory;
        },
        error.InvalidHooksFile => {
            try writeStderr(io, "Target repo hooks file is not a valid Simplex hooks JSON object.\n");
            return error.InvalidHooksFile;
        },
        error.InvalidClaudeSettings => {
            try writeStderr(io, "Source Claude Code settings file is not valid JSON or has an invalid \"hooks\" field.\n");
            return error.InvalidClaudeSettings;
        },
        error.InvalidConfigFile => {
            try writeStderr(io, "Global Simplex config.json is not a valid JSON object; refusing to overwrite.\n");
            return error.InvalidConfigFile;
        },
        error.FileNotFound => {
            try writeStderr(io, "Target file not found.\n");
            return error.FileNotFound;
        },
        else => return err,
    };
    defer allocator.free(output);
    try writeStdout(io, output);
}

pub const recall_usage =
    \\Usage:
    \\  simplex-agent recall [search] [query...] [scope] [--limit <n>] [--kind <kind>] [--branch <name>] [--session <id>] [--lineage <id>] [--json]
    \\  simplex-agent recall event <session_id> <offset> [scope] [--json]
    \\  simplex-agent recall turn <session_id> <turn_id> [scope] [--json]
    \\
    \\Scope options (default: current workspace):
    \\  --assistant                 Search Assistant sessions (~/.simplex/assistant or $SIMPLEX_ASSISTANT_DIR)
    \\  --assistant-dir <dir>       Search a specific Assistant state directory
    \\  --dir <path>                Search a specific workspace or state directory
    \\  --all                       Search current workspace, Assistant, and registered workspaces
    \\
    \\Event kinds:
    \\  user_request, model_reply, bash_call, bash_result, mcp_call, mcp_result, execution_result, park_event
    \\
;

pub const RecallScope = union(enum) {
    workspace,
    assistant: ?[]const u8,
    dir: []const u8,
    all,
};

pub const RecallAction = union(enum) {
    help,
    search: struct {
        query: []u8,
        scope: RecallScope = .workspace,
        limit: usize = 10,
        kind: ?std.meta.Tag(event_log_mod.Event) = null,
        git_branch: ?[]const u8 = null,
        session_id: ?[]const u8 = null,
        lineage_root_id: ?[]const u8 = null,
        json: bool = false,
    },
    read_event: struct {
        session_id: []const u8,
        offset: event_log_mod.Offset,
        scope: RecallScope = .workspace,
        json: bool = false,
    },
    read_turn: struct {
        session_id: []const u8,
        turn_id: event_log_mod.Offset,
        scope: RecallScope = .workspace,
        json: bool = false,
    },

    pub fn deinit(self: RecallAction, allocator: std.mem.Allocator) void {
        switch (self) {
            .search => |s| allocator.free(s.query),
            .help, .read_event, .read_turn => {},
        }
    }
};

const RecallScopeBuilder = struct {
    has_assistant: bool = false,
    assistant_dir: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    has_all: bool = false,

    const Match = enum {
        not_matched,
        matched,
        invalid,
    };

    fn tryConsume(self: *RecallScopeBuilder, args: []const [:0]const u8, index: *usize) Match {
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "--assistant")) {
            if (self.has_assistant or self.has_all or self.dir != null) return .invalid;
            self.has_assistant = true;
            return .matched;
        }
        if (std.mem.eql(u8, arg, "--all")) {
            if (self.has_all or self.has_assistant or self.assistant_dir != null or self.dir != null) return .invalid;
            self.has_all = true;
            return .matched;
        }
        if (consumeFlagValue(args, index, "--assistant-dir")) |val| {
            if (self.assistant_dir != null or self.has_all or self.dir != null or !validDirectoryFlag(val)) return .invalid;
            self.assistant_dir = val;
            return .matched;
        }
        if (consumeFlagValue(args, index, "--dir")) |val| {
            if (self.dir != null or self.has_all or self.has_assistant or self.assistant_dir != null or !validDirectoryFlag(val)) return .invalid;
            self.dir = val;
            return .matched;
        }
        if (std.mem.eql(u8, arg, "--assistant-dir") or std.mem.eql(u8, arg, "--dir")) {
            return .invalid;
        }
        return .not_matched;
    }

    fn build(self: RecallScopeBuilder) RecallScope {
        if (self.has_all) return .all;
        if (self.dir) |path| return .{ .dir = path };
        if (self.has_assistant or self.assistant_dir != null) return .{ .assistant = self.assistant_dir };
        return .workspace;
    }
};

fn parseRecallTargetAction(sub_args: []const [:0]const u8, is_turn: bool) ?RecallAction {
    var scope_builder: RecallScopeBuilder = .{};
    var json = false;
    var session_id: ?[]const u8 = null;
    var numeric_arg: ?event_log_mod.Offset = null;

    var i: usize = 1;
    while (i < sub_args.len) : (i += 1) {
        const arg = sub_args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            continue;
        }
        switch (scope_builder.tryConsume(sub_args, &i)) {
            .matched => continue,
            .invalid => return null,
            .not_matched => {},
        }
        if (std.mem.startsWith(u8, arg, "-")) return null;
        if (session_id == null) {
            if (arg.len == 0) return null;
            session_id = arg;
        } else if (numeric_arg == null) {
            numeric_arg = std.fmt.parseInt(event_log_mod.Offset, std.mem.trim(u8, arg, " \t\r\n"), 10) catch return null;
        } else {
            return null;
        }
    }

    const sid = session_id orelse return null;
    const val = numeric_arg orelse return null;
    const scope = scope_builder.build();
    return if (is_turn)
        .{ .read_turn = .{ .session_id = sid, .turn_id = val, .scope = scope, .json = json } }
    else
        .{ .read_event = .{ .session_id = sid, .offset = val, .scope = scope, .json = json } };
}

pub fn parseRecallFlags(allocator: std.mem.Allocator, sub_args: []const [:0]const u8) error{OutOfMemory}!?RecallAction {
    if (sub_args.len == 0) {
        return .{ .search = .{ .query = try allocator.dupe(u8, "") } };
    }
    const first = sub_args[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        return .help;
    }
    if (std.mem.eql(u8, first, "event")) {
        return parseRecallTargetAction(sub_args, false);
    }
    if (std.mem.eql(u8, first, "turn")) {
        return parseRecallTargetAction(sub_args, true);
    }

    var scope_builder: RecallScopeBuilder = .{};
    var limit: usize = 10;
    var kind: ?std.meta.Tag(event_log_mod.Event) = null;
    var git_branch: ?[]const u8 = null;
    var session_id: ?[]const u8 = null;
    var lineage_root_id: ?[]const u8 = null;
    var json = false;
    var end_of_flags = false;

    var query_terms: std.ArrayList([]const u8) = .empty;
    defer query_terms.deinit(allocator);

    var i: usize = if (std.mem.eql(u8, first, "search")) 1 else 0;
    while (i < sub_args.len) : (i += 1) {
        const arg = sub_args[i];
        if (end_of_flags) {
            try query_terms.append(allocator, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            end_of_flags = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            continue;
        }
        switch (scope_builder.tryConsume(sub_args, &i)) {
            .matched => continue,
            .invalid => return null,
            .not_matched => {},
        }
        if (consumeFlagValue(sub_args, &i, "--limit") orelse consumeFlagValue(sub_args, &i, "-n")) |raw| {
            const parsed = parseTrimmedUsize(raw) orelse return null;
            if (parsed == 0) return null;
            limit = parsed;
            continue;
        }
        if (consumeFlagValue(sub_args, &i, "--kind")) |raw| {
            const parsed_kind = std.meta.stringToEnum(std.meta.Tag(event_log_mod.Event), raw) orelse return null;
            if (!recall_mod.isIndexableKind(parsed_kind)) return null;
            kind = parsed_kind;
            continue;
        }
        if (consumeFlagValue(sub_args, &i, "--branch") orelse consumeFlagValue(sub_args, &i, "--git-branch")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            git_branch = trimmed;
            continue;
        }
        if (consumeFlagValue(sub_args, &i, "--session") orelse consumeFlagValue(sub_args, &i, "--session-id")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            session_id = trimmed;
            continue;
        }
        if (consumeFlagValue(sub_args, &i, "--lineage") orelse consumeFlagValue(sub_args, &i, "--lineage-root-id")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return null;
            lineage_root_id = trimmed;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return null;
        try query_terms.append(allocator, arg);
    }

    const query = try std.mem.join(allocator, " ", query_terms.items);
    return .{ .search = .{
        .query = query,
        .scope = scope_builder.build(),
        .limit = limit,
        .kind = kind,
        .git_branch = git_branch,
        .session_id = session_id,
        .lineage_root_id = lineage_root_id,
        .json = json,
    } };
}

const ResolvedRecallRoot = struct {
    path: []u8,
    dir: std.Io.Dir,

    fn deinit(self: ResolvedRecallRoot, allocator: std.mem.Allocator, io: std.Io) void {
        self.dir.close(io);
        allocator.free(self.path);
    }
};

fn openDirFlexible(io: std.Io, path: []const u8) !std.Io.Dir {
    return if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true })
    else
        std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

fn appendUniqueRecallRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: *std.ArrayList(ResolvedRecallRoot),
    dir_path: []const u8,
    strict: bool,
) !void {
    const dir = openDirFlexible(io, dir_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => if (strict) return err else return,
        else => return err,
    };
    errdefer dir.close(io);

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_path = if (dir.realPath(io, &real_buf)) |len|
        try allocator.dupe(u8, real_buf[0..len])
    else |_|
        try allocator.dupe(u8, dir_path);
    errdefer allocator.free(real_path);

    for (roots.items) |existing| {
        if (std.mem.eql(u8, existing.path, real_path)) {
            dir.close(io);
            allocator.free(real_path);
            return;
        }
    }
    try roots.append(allocator, .{ .path = real_path, .dir = dir });
}

fn resolveAssistantRecallDirPath(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    explicit_override: ?[]const u8,
) error{ OutOfMemory, MissingHomeDirectory }![]u8 {
    if (explicit_override) |path| {
        if (path.len > 0) return allocator.dupe(u8, path);
    }
    if (environ_map.get("SIMPLEX_ASSISTANT_DIR")) |env_dir| {
        if (env_dir.len > 0) return allocator.dupe(u8, env_dir);
    }
    const global_dir = (try instructions_mod.resolveGlobalDir(allocator, environ_map)) orelse return error.MissingHomeDirectory;
    defer allocator.free(global_dir);
    return std.fs.path.join(allocator, &.{ global_dir, "assistant" });
}

fn resolveRecallRoots(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    scope: RecallScope,
) ![]ResolvedRecallRoot {
    var roots: std.ArrayList(ResolvedRecallRoot) = .empty;
    errdefer {
        for (roots.items) |root| root.deinit(allocator, io);
        roots.deinit(allocator);
    }

    switch (scope) {
        .workspace => {
            try appendUniqueRecallRoot(allocator, io, &roots, ".", true);
        },
        .dir => |dir_path| {
            try appendUniqueRecallRoot(allocator, io, &roots, dir_path, true);
        },
        .assistant => |explicit_override| {
            const assistant_path = try resolveAssistantRecallDirPath(allocator, environ_map, explicit_override);
            defer allocator.free(assistant_path);
            try appendUniqueRecallRoot(allocator, io, &roots, assistant_path, explicit_override != null);
        },
        .all => {
            try appendUniqueRecallRoot(allocator, io, &roots, ".", false);
            if (resolveAssistantRecallDirPath(allocator, environ_map, null)) |assistant_path| {
                defer allocator.free(assistant_path);
                try appendUniqueRecallRoot(allocator, io, &roots, assistant_path, false);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MissingHomeDirectory => {},
            }
            if (try stats_mod.resolveRegistryPath(allocator, environ_map)) |reg_path| {
                defer allocator.free(reg_path);
                const registered = stats_mod.loadRegisteredWorkspaces(allocator, io, reg_path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => try allocator.alloc([]u8, 0),
                };
                defer {
                    for (registered) |ws| allocator.free(ws);
                    allocator.free(registered);
                }
                for (registered) |ws_path| {
                    try appendUniqueRecallRoot(allocator, io, &roots, ws_path, false);
                }
            }
        },
    }

    return roots.toOwnedSlice(allocator);
}

fn freeRecallRoots(allocator: std.mem.Allocator, io: std.Io, roots: []ResolvedRecallRoot) void {
    for (roots) |root| root.deinit(allocator, io);
    allocator.free(roots);
}

fn formatRecallSearchOutput(
    allocator: std.mem.Allocator,
    hits: []const recall_mod.Hit,
    query: []const u8,
    show_source: bool,
    json: bool,
) error{OutOfMemory}![]u8 {
    if (json) {
        const HitJson = struct {
            session_id: []const u8,
            offset: u64,
            seq: u64,
            turn_id: ?u64,
            timestamp_ms: i64,
            kind: []const u8,
            git_branch: ?[]const u8,
            score: f64,
            snippet: []const u8,
            stdout_blob: ?[]const u8,
            stderr_blob: ?[]const u8,
            source: ?[]const u8,
        };
        const rows = try allocator.alloc(HitJson, hits.len);
        defer allocator.free(rows);
        for (hits, 0..) |h, i| {
            rows[i] = .{
                .session_id = h.session_id,
                .offset = h.offset,
                .seq = h.seq,
                .turn_id = h.turn_id,
                .timestamp_ms = h.timestamp_ms,
                .kind = @tagName(h.kind),
                .git_branch = h.git_branch,
                .score = h.score,
                .snippet = h.snippet,
                .stdout_blob = h.stdout_blob,
                .stderr_blob = h.stderr_blob,
                .source = h.source,
            };
        }
        const raw = try std.json.Stringify.valueAlloc(allocator, rows, .{});
        defer allocator.free(raw);
        return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
    }

    if (hits.len == 0) {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0) {
            return allocator.dupe(u8, "No recorded events found.\n");
        }
        return std.fmt.allocPrint(allocator, "No recall matches for \"{s}\".\n", .{trimmed});
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const has_query = std.mem.trim(u8, query, " \t\r\n").len > 0;
    for (hits, 0..) |h, idx| {
        if (idx > 0) try out.append(allocator, '\n');
        try out.print(allocator, "{d}. [{s}] session={s} offset={d} seq={d}", .{
            idx + 1,
            @tagName(h.kind),
            h.session_id,
            h.offset,
            h.seq,
        });
        if (h.turn_id) |tid| try out.print(allocator, " turn={d}", .{tid});
        if (h.git_branch) |b| try out.print(allocator, " branch={s}", .{b});
        if (has_query) try out.print(allocator, " score={d:.2}", .{h.score});
        try out.append(allocator, '\n');
        if (show_source) {
            if (h.source) |src| try out.print(allocator, "   source: {s}\n", .{src});
        }
        try out.print(allocator, "   {s}\n", .{h.snippet});
        if (h.stdout_blob) |blob| try out.print(allocator, "   stdout_blob: {s}\n", .{blob});
        if (h.stderr_blob) |blob| try out.print(allocator, "   stderr_blob: {s}\n", .{blob});
    }
    return out.toOwnedSlice(allocator);
}

fn appendEventRecordText(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    session_id: []const u8,
    offset: event_log_mod.Offset,
    rec: event_log_mod.Record,
    source: ?[]const u8,
) error{OutOfMemory}!void {
    const kind = std.meta.activeTag(rec.event);
    try out.print(allocator, "[{s}] session={s} offset={d} seq={d}", .{
        @tagName(kind),
        session_id,
        offset,
        rec.seq,
    });
    if (rec.turn_id) |tid| try out.print(allocator, " turn={d}", .{tid});
    try out.append(allocator, '\n');
    if (source) |src| try out.print(allocator, "source: {s}\n", .{src});

    const text = try recall_mod.extractEventText(allocator, rec.event);
    defer allocator.free(text);
    if (text.len > 0) {
        try out.appendSlice(allocator, text);
        if (!std.mem.endsWith(u8, text, "\n")) try out.append(allocator, '\n');
    }
    if (rec.event == .bash_result) {
        if (rec.event.bash_result.stdout_blob) |blob| try out.print(allocator, "stdout_blob: {s}\n", .{blob});
        if (rec.event.bash_result.stderr_blob) |blob| try out.print(allocator, "stderr_blob: {s}\n", .{blob});
    }
}

pub fn executeRecallCommandAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) ![]u8 {
    const action = (try parseRecallFlags(allocator, sub_args)) orelse return error.InvalidArguments;
    defer action.deinit(allocator);

    switch (action) {
        .help => return allocator.dupe(u8, recall_usage),
        .search => |opts| {
            const roots = try resolveRecallRoots(allocator, io, environ_map, opts.scope);
            defer freeRecallRoots(allocator, io, roots);

            const search_roots = try allocator.alloc(recall_mod.SearchRoot, roots.len);
            defer allocator.free(search_roots);
            for (roots, 0..) |root, i| {
                search_roots[i] = .{ .dir = root.dir, .label = root.path };
            }

            const hits = try recall_mod.searchRoots(allocator, io, search_roots, .{
                .query = opts.query,
                .limit = opts.limit,
                .kind = opts.kind,
                .git_branch = opts.git_branch,
                .session_id = opts.session_id,
                .lineage_root_id = opts.lineage_root_id,
            });
            defer {
                for (hits) |h| h.deinit(allocator);
                allocator.free(hits);
            }

            return formatRecallSearchOutput(allocator, hits, opts.query, opts.scope == .all or roots.len > 1, opts.json);
        },
        .read_event => |opts| {
            const roots = try resolveRecallRoots(allocator, io, environ_map, opts.scope);
            defer freeRecallRoots(allocator, io, roots);

            for (roots) |root| {
                const loaded = recall_mod.readEvent(allocator, io, root.dir, opts.session_id, opts.offset) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => return err,
                };
                defer loaded.deinit(allocator);

                if (opts.json) {
                    const raw = try std.json.Stringify.valueAlloc(allocator, loaded.parsed.value, .{});
                    defer allocator.free(raw);
                    return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
                }

                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try appendEventRecordText(
                    allocator,
                    &out,
                    loaded.session_id,
                    loaded.offset,
                    loaded.parsed.value,
                    if (opts.scope == .all or roots.len > 1) root.path else null,
                );
                return out.toOwnedSlice(allocator);
            }
            return error.SessionNotFound;
        },
        .read_turn => |opts| {
            const roots = try resolveRecallRoots(allocator, io, environ_map, opts.scope);
            defer freeRecallRoots(allocator, io, roots);

            for (roots) |root| {
                const events = recall_mod.readTurn(allocator, io, root.dir, opts.session_id, opts.turn_id) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => return err,
                };
                defer {
                    for (events) |ev| ev.deinit(allocator);
                    allocator.free(events);
                }

                if (events.len == 0) return error.TurnNotFound;

                if (opts.json) {
                    const records = try allocator.alloc(event_log_mod.Record, events.len);
                    defer allocator.free(records);
                    for (events, 0..) |ev, i| records[i] = ev.parsed.value;
                    const raw = try std.json.Stringify.valueAlloc(allocator, records, .{});
                    defer allocator.free(raw);
                    return std.fmt.allocPrint(allocator, "{s}\n", .{raw});
                }

                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                for (events, 0..) |ev, i| {
                    if (i > 0) try out.append(allocator, '\n');
                    try appendEventRecordText(
                        allocator,
                        &out,
                        ev.session_id,
                        ev.offset,
                        ev.parsed.value,
                        if (i == 0 and (opts.scope == .all or roots.len > 1)) root.path else null,
                    );
                }
                return out.toOwnedSlice(allocator);
            }
            return error.SessionNotFound;
        },
    }
}

pub fn runRecallCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    sub_args: []const [:0]const u8,
) !void {
    const output = executeRecallCommandAlloc(allocator, io, environ_map, sub_args) catch |err| switch (err) {
        error.InvalidArguments => {
            try writeStderr(io, recall_usage);
            return error.InvalidArguments;
        },
        error.MissingHomeDirectory => {
            try writeStderr(io, "Could not resolve global Simplex home directory (HOME / SIMPLEX_HOME is unset).\n");
            return error.MissingHomeDirectory;
        },
        error.FileNotFound, error.NotDir => {
            try writeStderr(io, "Target recall directory not found.\n");
            return err;
        },
        error.AccessDenied => {
            try writeStderr(io, "Permission denied opening target recall directory.\n");
            return error.AccessDenied;
        },
        error.InvalidSessionId => {
            try writeStderr(io, "Invalid session ID.\n");
            return error.InvalidSessionId;
        },
        error.SessionNotFound => {
            try writeStderr(io, "Session not found in the selected recall scope.\n");
            return error.SessionNotFound;
        },
        error.UnknownOffset => {
            try writeStderr(io, "Event offset not found in session.\n");
            return error.UnknownOffset;
        },
        error.TurnNotFound => {
            try writeStderr(io, "Turn not found in session.\n");
            return error.TurnNotFound;
        },
        error.CorruptLog => {
            try writeStderr(io, "Session log is corrupt or unreadable.\n");
            return error.CorruptLog;
        },
        else => return err,
    };
    defer allocator.free(output);
    try writeStdout(io, output);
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
        const path = try resolveConfigPath(allocator, self.io, self.environ_map, scope);
        errdefer allocator.free(path);
        const global_dir = try instructions_mod.resolveGlobalDir(allocator, self.environ_map);
        defer if (global_dir) |d| allocator.free(d);
        const global_cfg = config_mod.load(allocator, self.io, .{ .global_dir = global_dir, .validate_worker_limits = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMaxWorkers => unreachable,
        };
        defer global_cfg.deinit(allocator);
        try config_mod.setKeyInFileWithProfiles(allocator, self.io, path, key, maybe_value, global_cfg.provider_profiles);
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
        try writeStdout(io, "simplex-agent " ++ build_options.version ++ "\n");
        return;
    }
    if (command == .help) {
        try writeStdout(io, cli_help_text);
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
            try writeStdout(io, summary);
        },
        .logout => {
            const removed = try chatgpt_oauth_mod.deleteCredentials(io, auth_path);
            if (removed) {
                const msg = try std.fmt.allocPrint(allocator, "Removed ChatGPT credentials at {s}\n", .{auth_path});
                defer allocator.free(msg);
                try writeStdout(io, msg);
            } else {
                try writeStdout(io, "Not signed in.\n");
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
                try writeStdout(io, msg);
            } else {
                try writeStdout(io, "ChatGPT OAuth: not signed in. Run `simplex-agent login`.\n");
            }
        },
        .chat, .assistant, .assistant_daemon, .assistant_control, .wake, .space, .invalid_assistant_args, .invalid_max_workers, .invalid_args, .config, .hooks, .recall, .mcp_serve, .version, .help => unreachable,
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
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&bad_args));

    const effort_args = [_][:0]const u8{ "simplex-agent", "--effort", "high" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&effort_args));
    try std.testing.expectEqual(provider_mod.ReasoningEffort.high, parseChatFlags(effort_args[1..]).?.effort.?.level);

    const provider_args = [_][:0]const u8{ "simplex-agent", "--provider", "agy" };
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&provider_args));
    try std.testing.expect(parseChatFlags(&.{ "--model", "gpt-5" }) == null);

    const mcp_serve_args = [_][:0]const u8{ "simplex-agent", "mcp", "serve" };
    try std.testing.expectEqual(CliCommand.mcp_serve, parseCliCommand(&mcp_serve_args));

    const prompt_args = [_][:0]const u8{ "simplex-agent", "--model", "openai/vendor/model", "-p", "solve task" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&prompt_args));
    const parsed_prompt = parseChatFlags(prompt_args[1..]).?;
    try std.testing.expectEqualStrings("openai/vendor/model", parsed_prompt.model.?);
    try std.testing.expectEqualStrings("solve task", parsed_prompt.prompt.?);

    const version_args = [_][:0]const u8{ "simplex-agent", "--version" };
    try std.testing.expectEqual(CliCommand.version, parseCliCommand(&version_args));
    const short_version_args = [_][:0]const u8{ "simplex-agent", "-V" };
    try std.testing.expectEqual(CliCommand.version, parseCliCommand(&short_version_args));

    const bedrock_args = [_][:0]const u8{ "simplex-agent", "--region", "us-east-1", "-m", "bedrock/us.anthropic.claude-sonnet-4-6" };
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&bedrock_args));
    const parsed_bedrock = parseChatFlags(bedrock_args[1..]).?;
    try std.testing.expectEqualStrings("us-east-1", parsed_bedrock.region.?);
    try std.testing.expectEqualStrings("bedrock/us.anthropic.claude-sonnet-4-6", parsed_bedrock.model.?);
}

test "selectProviderWithOptions leaves no native provider behind an optional ACP model even when native credentials exist" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-test-123");
    try env.put("AWS_REGION", "us-west-2");
    try env.put("AWS_BEARER_TOKEN_BEDROCK", "tok-123");
    const cfg = config_mod.LoadedConfig{};
    for ([_][]const u8{ "codex-acp/default", "claude-sdk/default" }) |model| {
        var provider = try selectProviderWithOptions(allocator, io, &env, &cfg, null, .{ .model = ModelRef.parse(model).? });
        defer provider.deinit();
        try std.testing.expect(!provider.isConfiguredProvider());
        try std.testing.expectEqualStrings("none", provider.providerName());
    }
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
        .model = ModelRef.parse("bedrock/test-model").?,
    });
    defer bedrock_default.deinit();
    try std.testing.expectEqualStrings("us-west-2", bedrock_default.inner.bedrock.config.region);

    try aws_cfg_env.put("AWS_PROFILE", "work");
    var bedrock_profile = try selectProviderWithOptions(allocator, io, &aws_cfg_env, &empty_cfg, null, .{
        .model = ModelRef.parse("bedrock/test-model").?,
    });
    defer bedrock_profile.deinit();
    try std.testing.expectEqualStrings("eu-central-1", bedrock_profile.inner.bedrock.config.region);
}

test "Bedrock output limit is the model's ceiling, 8192 for unknown models, and a valid SIMPLEX_BEDROCK_MAX_TOKENS wins" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const empty_cfg = config_mod.LoadedConfig{};
    const cases = [_]struct { raw: ?[]const u8, model: []const u8, expected: u32 }{
        .{ .raw = null, .model = "bedrock/us.anthropic.claude-fable-5-2", .expected = 128_000 },
        .{ .raw = null, .model = "bedrock/test-model", .expected = 8192 },
        .{ .raw = "32000", .model = "bedrock/us.anthropic.claude-fable-5-2", .expected = 32000 },
        .{ .raw = " 4096\n", .model = "bedrock/test-model", .expected = 4096 },
        .{ .raw = "0", .model = "bedrock/us.anthropic.claude-fable-5-2", .expected = 128_000 },
        .{ .raw = "32k", .model = "bedrock/test-model", .expected = 8192 },
    };
    const msgs = [_]provider_mod.Message{.{ .role = .user, .content = "hi" }};
    for (cases) |case| {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("AWS_REGION", "us-east-1");
        try env.put("AWS_BEARER_TOKEN_BEDROCK", "tok-123");
        if (case.raw) |raw| try env.put("SIMPLEX_BEDROCK_MAX_TOKENS", raw);
        var active = try selectProviderWithOptions(allocator, io, &env, &empty_cfg, null, .{
            .model = ModelRef.parse(case.model).?,
        });
        defer active.deinit();
        const config = active.inner.bedrock.config;
        try std.testing.expectEqual(case.expected, bedrock_provider_mod.converseMaxTokens(config.max_tokens, config.model, .{ .messages = &msgs }));
    }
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

test "Assistant is selected only by the subcommand and accepts chat flags" {
    const args = [_][:0]const u8{ "simplex-agent", "assistant", "--model", "openai/gpt-5", "--effort", "high", "-p", "hi" };
    try std.testing.expectEqual(CliCommand.assistant, parseCliCommand(&args));
    const flags = parseChatFlags(args[2..]).?;
    try std.testing.expectEqualStrings("openai/gpt-5", flags.model.?);
    try std.testing.expectEqualStrings("hi", flags.prompt.?);
    try std.testing.expectEqual(CliCommand.assistant, parseCliCommand(&.{ "simplex-agent", "assistant" }));
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&.{ "simplex-agent", "assistant", "--help" }));
    try std.testing.expectEqual(CliCommand.chat, parseCliCommand(&.{ "simplex-agent", "--model", "openai/gpt-5" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "--assistant-dir", "./state" }));
    const legacy_name = "orches" ++ "trator";
    for ([_][:0]const u8{ legacy_name, "+" ++ legacy_name, "--" ++ legacy_name, "--no-" ++ legacy_name }) |legacy| {
        try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", legacy }));
        try std.testing.expectEqual(CliCommand.invalid_assistant_args, parseCliCommand(&.{ "simplex-agent", "assistant", legacy }));
    }
}

test "selectProviderWithOptions uses the entire model reference at each precedence level" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var openai_env = std.process.Environ.Map.init(allocator);
    defer openai_env.deinit();
    try openai_env.put("SIMPLEX_BASE_URL", "http://127.0.0.1:8000/v1");

    const agy_cfg = config_mod.LoadedConfig{
        .model = @constCast("agy/gemini-3-pro"),
    };

    var fallback = try selectProviderWithOptions(allocator, io, &openai_env, &agy_cfg, null, .{});
    defer fallback.deinit();
    try std.testing.expectEqualStrings("openai", fallback.providerName());
    try std.testing.expectEqualStrings("", fallback.modelName());

    try openai_env.put("SIMPLEX_MODEL", "bedrock/env-model");
    const from_env = (try resolveModel(.{}, &openai_env, &agy_cfg)).?;
    try std.testing.expectEqual(ModelRef.Provider.bedrock, from_env.provider);
    try std.testing.expectEqualStrings("env-model", from_env.model);

    var explicit = try selectProviderWithOptions(allocator, io, &openai_env, &agy_cfg, null, .{
        .model = try resolveModel(.{ .model = "openai/vendor/gpt-5" }, &openai_env, &agy_cfg),
    });
    defer explicit.deinit();
    try std.testing.expectEqualStrings("openai", explicit.providerName());
    try std.testing.expectEqualStrings("vendor/gpt-5", explicit.modelName());
}

test "assistant directory flag takes precedence over the environment" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const cfg = config_mod.LoadedConfig{};
    try env.put("SIMPLEX_ASSISTANT_DIR", "/env/state");
    try std.testing.expectEqualStrings("/env/state", resolveEffectiveOptions(.{}, &env, &cfg).assistant_dir.?);
    const flags = parseChatFlags(&.{ "--assistant-dir", "./cli-state" }).?;
    try std.testing.expectEqualStrings("./cli-state", resolveEffectiveOptions(flags, &env, &cfg).assistant_dir.?);
    try std.testing.expect(parseChatFlags(&.{"--assistant-dir"}) == null);
    try std.testing.expect(parseChatFlags(&.{"--assistant-dir="}) == null);
}

test "Assistant worker override takes CLI then environment then config" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(?usize, null), try resolveMaxWorkers(.{}, &env, &.{}));
    const cfg: config_mod.LoadedConfig = .{ .max_workers = 3 };
    try std.testing.expectEqual(@as(?usize, 3), try resolveMaxWorkers(.{}, &env, &cfg));

    try env.put("SIMPLEX_MAX_WORKERS", "5");
    try std.testing.expectEqual(@as(?usize, 5), try resolveMaxWorkers(.{}, &env, &cfg));
    const flags = parseChatFlags(&.{ "--max-workers", "9" }).?;
    try std.testing.expectEqual(@as(?usize, 9), try resolveMaxWorkers(flags, &env, &cfg));
    const equals = parseChatFlags(&.{"--max-workers=7"}).?;
    try std.testing.expectEqual(@as(?usize, 7), try resolveMaxWorkers(equals, &env, &cfg));
    try env.put("SIMPLEX_MAX_WORKERS", "invalid");
    try std.testing.expectEqual(@as(?usize, 9), try resolveMaxWorkers(flags, &env, &cfg));
}

test "Assistant returns an invalid worker limit error rather than defaulting for bad CLI or env values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    for ([_][:0]const u8{ "0", "-1", "1.5", "", "auto", "1_2", "999999999999999999999999999" }) |invalid| {
        try std.testing.expectEqual(.invalid_max_workers, parseCliCommand(&.{ "simplex-agent", "assistant", "--max-workers", invalid }));
        try env.put("SIMPLEX_MAX_WORKERS", invalid);
        try std.testing.expectError(error.InvalidMaxWorkersEnv, resolveMaxWorkers(.{}, &env, &.{}));
    }
    try std.testing.expectEqual(.invalid_max_workers, parseCliCommand(&.{ "simplex-agent", "assistant", "--max-workers" }));
}

test "named provider profile resolves --model alias, api_key_env, expanded headers, and max_context without leaking global OPENAI_API_KEY" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const turn_policy = @import("agent/turn_policy.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/config.json",
        .data =
        \\{
        \\  "base_url": "https://legacy.example/v1",
        \\  "api_key": "legacy-top-key",
        \\  "providers": {
        \\    "reef-qwen4": {
        \\      "dialect": "openai",
        \\      "base_url": "http://127.0.0.1:18001/v1",
        \\      "api_key_env": "REEF_QWEN_TOKEN",
        \\      "headers": {
        \\        "X-Cluster": "reef-qwen",
        \\        "X-Auth-Extra": "tok-${REEF_EXTRA_SECRET}"
        \\      },
        \\      "default_model": "qwen4-35b-a3b",
        \\      "default_effort": "low",
        \\      "reasoning_mode": "chat_template_kwargs",
        \\      "max_context": 356864
        \\    },
        \\    "local-nokey": {
        \\      "base_url": "http://127.0.0.1:18002/v1",
        \\      "max_context": 1048576
        \\    }
        \\  }
        \\}
        \\
        ,
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(global_dir);

    const cfg = try config_mod.load(allocator, io, .{ .global_dir = global_dir });
    defer cfg.deinit(allocator);

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-unrelated-openai-secret");
    try env.put("REEF_QWEN_TOKEN", "reef-qwen-secret-42");
    try env.put("REEF_EXTRA_SECRET", "hdr-secret-99");

    const args = [_][:0]const u8{ "--model", "reef-qwen4/qwen4-35b-a3b" };
    const flags = parseChatFlags(&args).?;
    const resolved = (try resolveModel(flags, &env, &cfg)).?;
    try std.testing.expectEqual(ModelRef.Provider.profile, resolved.provider);
    try std.testing.expectEqualStrings("reef-qwen4", resolved.providerName());
    try std.testing.expectEqualStrings("qwen4-35b-a3b", resolved.model);

    var qwen_active = try selectProviderWithOptions(allocator, io, &env, &cfg, null, .{ .model = resolved });
    defer qwen_active.deinit();
    try std.testing.expectEqualStrings("reef-qwen4", qwen_active.providerName());
    try std.testing.expectEqualStrings("http://127.0.0.1:18001/v1", qwen_active.inner.openai.config.base_url);
    try std.testing.expectEqualStrings("reef-qwen-secret-42", qwen_active.inner.openai.config.api_key.?);
    try std.testing.expectEqual(openai_compat_mod.ReasoningMode.chat_template_kwargs, qwen_active.inner.openai.config.reasoning_mode);
    try std.testing.expectEqual(@as(?provider_mod.ReasoningEffort, .low), qwen_active.default_effort);
    try std.testing.expectEqual(@as(?usize, 356_864), qwen_active.max_context_tokens);
    try std.testing.expectEqual(@as(usize, 356_864 * turn_policy.proactive_compact_bytes_per_token), turn_policy.proactiveCompactBytes(qwen_active.max_context_tokens));
    try std.testing.expectEqual(@as(usize, 2), qwen_active.inner.openai.config.extra_headers.len);
    try std.testing.expectEqualStrings("X-Auth-Extra", qwen_active.inner.openai.config.extra_headers[0].name);
    try std.testing.expectEqualStrings("tok-hdr-secret-99", qwen_active.inner.openai.config.extra_headers[0].value);
    try std.testing.expectEqualStrings("X-Cluster", qwen_active.inner.openai.config.extra_headers[1].name);
    try std.testing.expectEqualStrings("reef-qwen", qwen_active.inner.openai.config.extra_headers[1].value);

    const nokey_ref = ModelRef.parseWithProfiles("local-nokey/inkling-2-mini", cfg.provider_profiles).?;
    var nokey_active = try selectProviderWithOptions(allocator, io, &env, &cfg, null, .{ .model = nokey_ref });
    defer nokey_active.deinit();
    try std.testing.expectEqualStrings("local-nokey", nokey_active.providerName());
    try std.testing.expect(nokey_active.inner.openai.config.api_key == null);
    try std.testing.expectEqual(@as(usize, 1_048_576 * turn_policy.proactive_compact_bytes_per_token), turn_policy.proactiveCompactBytes(nokey_active.max_context_tokens));

    var legacy_env: std.process.Environ.Map = .init(allocator);
    defer legacy_env.deinit();
    const legacy_ref = ModelRef.parseWithProfiles("openai/gpt-5", cfg.provider_profiles).?;
    var legacy_active = try selectProviderWithOptions(allocator, io, &legacy_env, &cfg, null, .{ .model = legacy_ref });
    defer legacy_active.deinit();
    try std.testing.expectEqualStrings("openai", legacy_active.providerName());
    try std.testing.expectEqualStrings("https://legacy.example/v1", legacy_active.inner.openai.config.base_url);
    try std.testing.expectEqualStrings("legacy-top-key", legacy_active.inner.openai.config.api_key.?);
}

test "parseCliCommand and parseAssistantControlFlags route assistant control subcommands and reject emit" {
    const status_args = [_][:0]const u8{ "simplex-agent", "assistant", "status", "--assistant-dir", "/tmp/a", "--json" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&status_args));
    const status_flags = parseAssistantControlFlags(status_args[2..]).?;
    try std.testing.expectEqual(@FieldType(AssistantControlFlags, "action").status, status_flags.action);
    try std.testing.expectEqualStrings("/tmp/a", status_flags.assistant_dir.?);
    try std.testing.expect(status_flags.json);

    const trigger_args = [_][:0]const u8{
        "simplex-agent", "assistant",                 "trigger",
        "--goal",        "Investigate build failure", "--title",
        "CI Failure",    "--space",                   "backend",
        "--source",      "github",                    "--payload",
        "exit 1",        "--isolation",               "worktree",
        "--expect",      "pr",                        "--json",
    };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&trigger_args));
    const trigger_flags = parseAssistantControlFlags(trigger_args[2..]).?;
    try std.testing.expectEqual(@FieldType(AssistantControlFlags, "action").trigger, trigger_flags.action);
    try std.testing.expectEqualStrings("Investigate build failure", trigger_flags.goal.?);
    try std.testing.expectEqualStrings("CI Failure", trigger_flags.title.?);
    try std.testing.expectEqualStrings("backend", trigger_flags.space.?);
    try std.testing.expectEqualStrings("github", trigger_flags.source.?);
    try std.testing.expectEqualStrings("exit 1", trigger_flags.payload.?);
    try std.testing.expectEqualStrings("worktree", trigger_flags.isolation.?);
    try std.testing.expectEqualStrings("pr", trigger_flags.expect.?);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "g", "--expect", "invalid" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--expect", "pr" }) == null);
    try std.testing.expect(trigger_flags.json);

    const approve_args = [_][:0]const u8{ "simplex-agent", "assistant", "approve", "dlg_4", "Proceed with deploy", "--rev", "3" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&approve_args));
    const approve_flags = parseAssistantControlFlags(approve_args[2..]).?;
    try std.testing.expectEqual(@FieldType(AssistantControlFlags, "action").approve, approve_flags.action);
    try std.testing.expectEqualStrings("dlg_4", approve_flags.id.?);
    try std.testing.expectEqualStrings("Proceed with deploy", approve_flags.answer.?);
    try std.testing.expectEqual(@as(?u64, 3), approve_flags.rev);

    const cancel_args = [_][:0]const u8{ "simplex-agent", "assistant", "cancel", "#7", "--assistant-dir", "/tmp/b" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&cancel_args));
    const cancel_flags = parseAssistantControlFlags(cancel_args[2..]).?;
    try std.testing.expectEqual(@FieldType(AssistantControlFlags, "action").cancel, cancel_flags.action);
    try std.testing.expectEqualStrings("#7", cancel_flags.id.?);
    try std.testing.expectEqualStrings("/tmp/b", cancel_flags.assistant_dir.?);
    try std.testing.expect(!cancel_flags.unless_needs_you);
    try std.testing.expectEqual(@as(?u64, null), cancel_flags.rev);

    const guarded_cancel = [_][:0]const u8{ "simplex-agent", "assistant", "cancel", "dlg_1", "--unless-needs-you", "--rev", "3", "--json" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&guarded_cancel));
    const guarded_flags = parseAssistantControlFlags(guarded_cancel[2..]).?;
    try std.testing.expectEqual(@FieldType(AssistantControlFlags, "action").cancel, guarded_flags.action);
    try std.testing.expectEqualStrings("dlg_1", guarded_flags.id.?);
    try std.testing.expect(guarded_flags.unless_needs_you);
    try std.testing.expectEqual(@as(?u64, 3), guarded_flags.rev);
    try std.testing.expect(guarded_flags.json);
    try std.testing.expect(parseAssistantControlFlags(&.{ "approve", "dlg_1", "yes", "--unless-needs-you" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "cancel", "dlg_1", "--rev", "-1" }) == null);

    const emit_args = [_][:0]const u8{ "simplex-agent", "assistant", "emit", "event" };
    try std.testing.expectEqual(CliCommand.invalid_assistant_args, parseCliCommand(&emit_args));
    try std.testing.expect(parseAssistantControlFlags(emit_args[2..]) == null);

    const zero_rev = [_][:0]const u8{ "approve", "dlg_1", "yes", "--rev", "0" };
    try std.testing.expectEqual(@as(?u64, 0), parseAssistantControlFlags(&zero_rev).?.rev);

    const bad_rev = [_][:0]const u8{ "approve", "dlg_1", "yes", "--rev", "-1" };
    try std.testing.expect(parseAssistantControlFlags(&bad_rev) == null);

    const missing_goal = [_][:0]const u8{ "trigger", "--space", "backend" };
    try std.testing.expect(parseAssistantControlFlags(&missing_goal) == null);
}

test "assistant steer takes one instruction and an optional revision, never an approval" {
    const args = [_][:0]const u8{ "simplex-agent", "assistant", "steer", "dlg_4", "Retry delivery now", "--rev", "0", "--assistant-dir", "/tmp/profile", "--json" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&args));
    const flags = parseAssistantControlFlags(args[2..]).?;
    try std.testing.expect(flags.action == .steer and flags.json and flags.answer == null);
    try std.testing.expectEqualStrings("dlg_4", flags.id.?);
    try std.testing.expectEqualStrings("Retry delivery now", flags.instruction.?);
    try std.testing.expectEqualStrings("/tmp/profile", flags.assistant_dir.?);
    try std.testing.expectEqual(@as(?u64, 0), flags.rev);
    try std.testing.expect(parseAssistantControlFlags(args[2..5]).?.rev == null);
    for ([_][]const [:0]const u8{
        &.{"steer"},
        &.{ "steer", "dlg_4" },
        &.{ "steer", "", "Retry" },
        &.{ "steer", "dlg_4", "  " },
        &.{ "steer", "dlg_4", "Retry", "now" },
        &.{ "steer", "dlg_4", "Retry", "--rev" },
        &.{ "steer", "dlg_4", "Retry", "--rev", "-1" },
        &.{ "steer", "dlg_4", "Retry", "--rev=x" },
        &.{ "steer", "dlg_4", "Retry", "--rev=1", "--rev=2" },
        &.{ "steer", "dlg_4", "Retry", "--unless-needs-you" },
        &.{ "steer", "dlg_4", "Retry", "--goal", "other" },
    }) |invalid| try std.testing.expect(parseAssistantControlFlags(invalid) == null);
}

test "assistant trigger accepts model and thinking overrides only once and only on trigger" {
    const flags = parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--model=reef/vendor/model", "--thinking", "low" }).?;
    try std.testing.expectEqualStrings("reef/vendor/model", flags.model.?);
    try std.testing.expectEqualStrings("low", flags.thinking.?);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--model", "unqualified" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--model", "reef/model", "--model=reef/other" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--thinking", "low", "--thinking=high" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--thinking=bogus" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--model=reef/model" }) == null);
}

test "parses assistant daemon and stop subcommands cleanly" {
    try std.testing.expectEqual(CliCommand.assistant_daemon, parseCliCommand(&.{ "simplex-agent", "assistant", "daemon" }));
    try std.testing.expectEqual(CliCommand.assistant_daemon, parseCliCommand(&.{ "simplex-agent", "assistant", "daemon", "--assistant-dir", "/tmp/a", "--max-workers", "4" }));
    const dflags = parseAssistantDaemonFlags(&.{ "--assistant-dir", "/tmp/a", "--max-workers", "4", "--model", "openai/gpt-5", "--effort", "high" }).?;
    try std.testing.expectEqualStrings("/tmp/a", dflags.assistant_dir.?);
    try std.testing.expectEqual(@as(usize, 4), dflags.max_workers.?);
    try std.testing.expectEqualStrings("openai/gpt-5", dflags.model.?);
    try std.testing.expect(parseAssistantDaemonFlags(&.{ "--max-workers", "0" }) == null);
    try std.testing.expect(parseAssistantDaemonFlags(&.{"--unknown"}) == null);

    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&.{ "simplex-agent", "assistant", "stop" }));
    const sflags = parseAssistantControlFlags(&.{ "stop", "--assistant-dir", "/tmp/a", "--json" }).?;
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .stop), sflags.action);
    try std.testing.expectEqualStrings("/tmp/a", sflags.assistant_dir.?);
    try std.testing.expect(sflags.json);
}

test "hooks CLI list, test, and log inspect configured hooks, warn on ignored workspace hooks, evaluate matchers, and render journaled events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(CliCommand.hooks, parseCliCommand(&.{ "simplex-agent", "hooks", "list" }));
    try std.testing.expectEqual(CliCommand.hooks, parseCliCommand(&.{ "simplex-agent", "hooks", "test", "before_bash" }));
    try std.testing.expectEqual(CliCommand.hooks, parseCliCommand(&.{ "simplex-agent", "hooks", "log", "--limit", "5" }));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "global" });
    defer allocator.free(global_dir);
    const ws_dir = try std.fs.path.join(allocator, &.{ root_path, "workspace" });
    defer allocator.free(ws_dir);
    const ws_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{ws_dir}, 0);
    defer allocator.free(ws_dir_z);

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "workspace/.simplex");

    try tmp.dir.writeFile(io, .{
        .sub_path = "global/guard.sh",
        .data =
        \\#!/bin/sh
        \\input=$(cat)
        \\case "$input" in
        \\  *"--force"*)
        \\    echo "force push forbidden" >&2
        \\    exit 2
        \\    ;;
        \\  *)
        \\    printf '{"additional_context":"checked by cli test"}\n'
        \\    ;;
        \\esac
        \\
        ,
    });
    {
        const f = try tmp.dir.openFile(io, "global/guard.sh", .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    const guard_path = try std.fs.path.join(allocator, &.{ global_dir, "guard.sh" });
    defer allocator.free(guard_path);

    const global_cfg = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "hooks": {{
        \\    "before_bash": [
        \\      {{
        \\        "name": "guard-git",
        \\        "match": {{ "command_prefix": ["git", "push"] }},
        \\        "argv": ["{s}"]
        \\      }},
        \\      {{
        \\        "name": "only-rm",
        \\        "match": {{ "command_prefix": ["rm"] }},
        \\        "argv": ["{s}"]
        \\      }}
        \\    ]
        \\  }}
        \\}}
        \\
    , .{ guard_path, guard_path });
    defer allocator.free(global_cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = global_cfg });

    try tmp.dir.writeFile(io, .{
        .sub_path = "workspace/.simplex/config.json",
        .data =
        \\{
        \\  "hooks": {
        \\    "before_bash": [{ "argv": ["/bin/false"] }]
        \\  }
        \\}
        \\
        ,
    });

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);

    {
        const text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--cwd", ws_dir_z });
        defer allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "Warning: workspace-local hooks were ignored") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "guard-git") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "command_prefix=[git, push]") != null);

        const json_out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--json", "--cwd", ws_dir_z });
        defer allocator.free(json_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_out, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ignored_workspace_hooks").?.bool);
        try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("ignored_workspace_hooks_paths").?.array.items.len);
    }

    {
        const json_out = try executeHooksCommandAlloc(allocator, io, &env, &.{
            "test",
            "before_bash",
            "--command",
            "git push origin main --force",
            "--cwd",
            ws_dir_z,
            "--json",
        });
        defer allocator.free(json_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_out, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("allowed").?.bool);
        const items = parsed.value.object.get("hooks").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), items.len);
        try std.testing.expectEqualStrings("matched", items[0].object.get("status").?.string);
        try std.testing.expectEqual(@as(i64, 2), items[0].object.get("exit_code").?.integer);
        try std.testing.expectEqualStrings("deny", items[0].object.get("decision").?.string);
        try std.testing.expectEqualStrings("force push forbidden", items[0].object.get("reason").?.string);
        try std.testing.expectEqualStrings("skipped_no_match", items[1].object.get("status").?.string);
    }

    {
        const text = try executeHooksCommandAlloc(allocator, io, &env, &.{
            "test",
            "before_bash",
            "--command",
            "git push origin feature",
            "--cwd",
            ws_dir_z,
        });
        defer allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "checked by cli test") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Overall decision: allow") != null);
    }

    {
        var ws_open = try std.Io.Dir.openDirAbsolute(io, ws_dir, .{});
        defer ws_open.close(io);
        var writer = try event_log_mod.SessionWriter.openWithMeta(allocator, io, ws_open, .{ .model = "stub" });
        defer writer.close();
        _ = try writer.append(.{ .hook_event = .{
            .trigger = .before_write,
            .outcome = .denied,
            .name = "protect-secrets",
            .argv0 = "/usr/local/bin/protect.sh",
            .exit_code = 2,
            .reason = "blocked .env write",
            .elapsed_ms = 14,
        } });
        _ = try writer.append(.{ .hook_event = .{
            .trigger = .before_mcp,
            .outcome = .allowed,
            .name = "audit-mcp",
            .argv0 = "/usr/local/bin/audit.sh",
            .exit_code = 0,
            .elapsed_ms = 7,
        } });

        const log_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "log", "--limit", "5", "--cwd", ws_dir_z });
        defer allocator.free(log_text);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "before_write") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "protect-secrets") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "14ms") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "before_mcp") != null);

        const log_json = try executeHooksCommandAlloc(allocator, io, &env, &.{ "log", "--limit", "1", "--cwd", ws_dir_z, "--json" });
        defer allocator.free(log_json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, log_json, .{});
        defer parsed.deinit();
        const events = parsed.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqualStrings("before_mcp", events[0].object.get("trigger").?.string);
    }
}

test "assistant web flags parse on assistant and daemon commands and assistant web-url routes to control" {
    const asst_args = [_][:0]const u8{ "simplex-agent", "assistant", "--web", "--web-bind", "100.64.0.5", "--web-port", "0" };
    try std.testing.expectEqual(CliCommand.assistant, parseCliCommand(&asst_args));
    const chat_flags = parseChatFlags(asst_args[2..]).?;
    try std.testing.expect(chat_flags.web);
    try std.testing.expectEqualStrings("100.64.0.5", chat_flags.web_bind.?);
    try std.testing.expectEqual(@as(u16, 0), chat_flags.web_port.?);

    const daemon_args = [_][:0]const u8{ "simplex-agent", "assistant", "daemon", "--web", "--web-bind=0.0.0.0", "--web-port=8420" };
    try std.testing.expectEqual(CliCommand.assistant_daemon, parseCliCommand(&daemon_args));
    const daemon_flags = parseAssistantDaemonFlags(daemon_args[3..]).?;
    try std.testing.expect(daemon_flags.web);
    try std.testing.expectEqualStrings("0.0.0.0", daemon_flags.web_bind.?);
    try std.testing.expectEqual(@as(u16, 8420), daemon_flags.web_port.?);

    const web_url_args = [_][:0]const u8{ "simplex-agent", "assistant", "web-url", "--assistant-dir", "/tmp/a", "--json" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&web_url_args));
    const ctrl_flags = parseAssistantControlFlags(web_url_args[2..]).?;
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .web_url), ctrl_flags.action);
    try std.testing.expect(ctrl_flags.json);
    try std.testing.expectEqualStrings("/tmp/a", ctrl_flags.assistant_dir.?);

    const plain_web = [_][:0]const u8{ "simplex-agent", "--web" };
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&plain_web));

    const ts_asst = [_][:0]const u8{ "simplex-agent", "assistant", "--web", "--web-tailscale-auth" };
    try std.testing.expectEqual(CliCommand.assistant, parseCliCommand(&ts_asst));
    try std.testing.expect(parseChatFlags(ts_asst[2..]).?.web_tailscale_auth);

    const ts_daemon = [_][:0]const u8{ "simplex-agent", "assistant", "daemon", "--web", "--web-tailscale-auth" };
    try std.testing.expectEqual(CliCommand.assistant_daemon, parseCliCommand(&ts_daemon));
    try std.testing.expect(parseAssistantDaemonFlags(ts_daemon[3..]).?.web_tailscale_auth);

    const ts_url = [_][:0]const u8{ "simplex-agent", "assistant", "web-url", "--tailscale" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&ts_url));
    try std.testing.expect(parseAssistantControlFlags(ts_url[2..]).?.tailscale);

    const plain_ts = [_][:0]const u8{ "simplex-agent", "--web-tailscale-auth" };
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&plain_ts));

    const cf_asst = [_][:0]const u8{
        "simplex-agent",
        "assistant",
        "--web",
        "--web-cf-access-team-domain",
        "macaroni-yo.cloudflareaccess.com",
        "--web-cf-access-aud",
        "aud-tag-123",
        "--web-cf-access-allowed-email",
        "alice@example.com, bob@example.com",
        "--web-cf-access-allowed-email",
        "carol@example.com",
    };
    try std.testing.expectEqual(CliCommand.assistant, parseCliCommand(&cf_asst));
    const parsed_cf_chat = parseChatFlags(cf_asst[2..]).?;
    try std.testing.expectEqualStrings("macaroni-yo.cloudflareaccess.com", parsed_cf_chat.web_cf_access_team_domain.?);
    try std.testing.expectEqualStrings("aud-tag-123", parsed_cf_chat.web_cf_access_aud.?);
    try std.testing.expectEqual(@as(usize, 3), parsed_cf_chat.cfAccessAllowedEmails().len);
    try std.testing.expectEqualStrings("alice@example.com", parsed_cf_chat.cfAccessAllowedEmails()[0]);
    try std.testing.expectEqualStrings("bob@example.com", parsed_cf_chat.cfAccessAllowedEmails()[1]);
    try std.testing.expectEqualStrings("carol@example.com", parsed_cf_chat.cfAccessAllowedEmails()[2]);

    const cf_daemon = [_][:0]const u8{
        "simplex-agent",
        "assistant",
        "daemon",
        "--web",
        "--web-cf-access-team-domain",
        "https://macaroni-yo.cloudflareaccess.com",
        "--web-cf-access-aud",
        "aud-tag-123",
        "--web-cf-access-allowed-email",
        "alice@example.com",
    };
    try std.testing.expectEqual(CliCommand.assistant_daemon, parseCliCommand(&cf_daemon));
    const parsed_cf_daemon = parseAssistantDaemonFlags(cf_daemon[3..]).?;
    try std.testing.expectEqualStrings("https://macaroni-yo.cloudflareaccess.com", parsed_cf_daemon.web_cf_access_team_domain.?);
    try std.testing.expectEqualStrings("aud-tag-123", parsed_cf_daemon.web_cf_access_aud.?);
    try std.testing.expectEqual(@as(usize, 1), parsed_cf_daemon.cfAccessAllowedEmails().len);
    try std.testing.expectEqualStrings("alice@example.com", parsed_cf_daemon.cfAccessAllowedEmails()[0]);

    const plain_cf = [_][:0]const u8{ "simplex-agent", "--web-cf-access-team-domain", "macaroni-yo.cloudflareaccess.com" };
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&plain_cf));
}

test "assistant upgrade, reload, and restart flags parse and reject invalid bounds" {
    const up_args = [_][:0]const u8{
        "simplex-agent", "assistant",                    "upgrade",
        "--bin",         "/usr/local/bin/simplex-agent", "--wait-idle-ms",
        "12000",         "--force",                      "--assistant-dir",
        "/tmp/a",        "--json",
    };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&up_args));
    const up_flags = parseAssistantControlFlags(up_args[2..]).?;
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .upgrade), up_flags.action);
    try std.testing.expectEqualStrings("/usr/local/bin/simplex-agent", up_flags.bin.?);
    try std.testing.expectEqual(@as(?u64, 12_000), up_flags.wait_idle_ms);
    try std.testing.expect(up_flags.force);
    try std.testing.expectEqualStrings("/tmp/a", up_flags.assistant_dir.?);
    try std.testing.expect(up_flags.json);

    const reload_args = [_][:0]const u8{ "simplex-agent", "assistant", "reload" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&reload_args));
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .upgrade), parseAssistantControlFlags(reload_args[2..]).?.action);

    const restart_args = [_][:0]const u8{ "simplex-agent", "assistant", "restart" };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&restart_args));
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .upgrade), parseAssistantControlFlags(restart_args[2..]).?.action);

    try std.testing.expect(parseAssistantControlFlags(&.{ "upgrade", "--wait-idle-ms", "600001" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "upgrade", "--wait-idle-ms", "-1" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--bin", "/bin/sh" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--force" }) == null);
}

test "assistant gc flags parse and reject misplaced gc options" {
    const gc_args = [_][:0]const u8{
        "simplex-agent",   "assistant",  "gc",
        "--dry-run",       "--no-fetch", "--include-local-merged",
        "--assistant-dir", "/tmp/asst",  "--json",
    };
    try std.testing.expectEqual(CliCommand.assistant_control, parseCliCommand(&gc_args));
    const flags = parseAssistantControlFlags(gc_args[2..]).?;
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .gc), flags.action);
    try std.testing.expect(flags.dry_run);
    try std.testing.expect(flags.no_fetch);
    try std.testing.expect(flags.include_local_merged);
    try std.testing.expectEqualStrings("/tmp/asst", flags.assistant_dir.?);
    try std.testing.expect(flags.json);

    const basic = parseAssistantControlFlags(&.{"gc"}).?;
    try std.testing.expectEqual(@as(@FieldType(AssistantControlFlags, "action"), .gc), basic.action);
    try std.testing.expect(!basic.dry_run);
    try std.testing.expect(!basic.no_fetch);
    try std.testing.expect(!basic.include_local_merged);

    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--dry-run" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--no-fetch" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--include-local-merged" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "gc", "extra" }) == null);
}

test "hooks CLI list and test support before_turn, before_turn_end retry cap, and redacted webhook targets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const WebhookOnce = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        listener: *std.Io.net.Server,
        auth_header: ?[]u8 = null,
        body: ?[]u8 = null,

        fn deinit(self: *@This()) void {
            if (self.auth_header) |a| self.allocator.free(a);
            if (self.body) |b| self.allocator.free(b);
        }

        fn serve(self: *@This()) anyerror!void {
            const stream = try self.listener.accept(self.io);
            defer stream.close(self.io);

            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var input = stream.reader(self.io, &read_buf);
            var output = stream.writer(self.io, &write_buf);
            var server = std.http.Server.init(&input.interface, &output.interface);

            var request = try server.receiveHead();
            var it = request.iterateHeaders();
            while (it.next()) |hdr| {
                if (std.ascii.eqlIgnoreCase(hdr.name, "authorization")) {
                    self.auth_header = try self.allocator.dupe(u8, hdr.value);
                }
            }
            var body_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buf);
            self.body = try body_reader.allocRemaining(self.allocator, .limited(64 * 1024));
            try request.respond("ok", .{ .status = .ok, .keep_alive = false });
        }
    };

    var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var webhook_state: WebhookOnce = .{
        .allocator = allocator,
        .io = io,
        .listener = &listener,
    };
    defer webhook_state.deinit();

    var server_task = try io.concurrent(WebhookOnce.serve, .{&webhook_state});
    defer server_task.cancel(io) catch {};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "global" });
    defer allocator.free(global_dir);
    const ws_dir = try std.fs.path.join(allocator, &.{ root_path, "workspace" });
    defer allocator.free(ws_dir);
    const ws_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{ws_dir}, 0);
    defer allocator.free(ws_dir_z);

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "workspace");

    try tmp.dir.writeFile(io, .{
        .sub_path = "global/enrich.sh",
        .data =
        \\#!/bin/sh
        \\cat >/dev/null
        \\printf '{"additional_context":"cli before_turn context"}\n'
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/end_gate.sh",
        .data =
        \\#!/bin/sh
        \\cat >/dev/null
        \\printf '{"decision":"deny","reason":"tests not run yet"}\n'
        \\
        ,
    });
    for ([_][]const u8{ "global/enrich.sh", "global/end_gate.sh" }) |sub| {
        const f = try tmp.dir.openFile(io, sub, .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }

    const enrich_path = try std.fs.path.join(allocator, &.{ global_dir, "enrich.sh" });
    defer allocator.free(enrich_path);
    const end_gate_path = try std.fs.path.join(allocator, &.{ global_dir, "end_gate.sh" });
    defer allocator.free(end_gate_path);

    const cfg_json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "hooks": {{
        \\    "before_turn": [
        \\      {{ "name": "ctx-enrich", "argv": ["{s}"] }}
        \\    ],
        \\    "before_turn_end": [
        \\      {{ "name": "verify-tests", "argv": ["{s}"] }}
        \\    ],
        \\    "before_turn_end_max_retries": 2,
        \\    "turn_done": [
        \\      {{
        \\        "name": "cli-webhook",
        \\        "url": "http://127.0.0.1:{d}/hook?token=cli-query-secret-111",
        \\        "headers": {{
        \\          "Authorization": "Bearer ${{CLI_HOOK_SECRET}}",
        \\          "X-Api-Key": "cli-literal-secret-222"
        \\        }}
        \\      }}
        \\    ]
        \\  }}
        \\}}
        \\
    , .{ enrich_path, end_gate_path, port });
    defer allocator.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = cfg_json });

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);
    try env.put("CLI_HOOK_SECRET", "cli-env-secret-333");

    const list_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--cwd", ws_dir_z });
    defer allocator.free(list_text);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "before_turn (1):") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "before_turn_end (1, max_retries=2):") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "(redacted; env: " ++ "$" ++ "{CLI_HOOK_SECRET})") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "X-Api-Key=(redacted)") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "/hook?...") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "cli-env-secret-333") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "cli-literal-secret-222") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_text, "cli-query-secret-111") == null);

    const list_json = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--json", "--cwd", ws_dir_z });
    defer allocator.free(list_json);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "cli-env-secret-333") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "cli-literal-secret-222") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "cli-query-secret-111") == null);

    const bt_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "test", "before_turn", "--prompt", "check status", "--cwd", ws_dir_z });
    defer allocator.free(bt_text);
    try std.testing.expect(std.mem.indexOf(u8, bt_text, "cli before_turn context") != null);
    try std.testing.expect(std.mem.indexOf(u8, bt_text, "Overall decision: allow") != null);

    const bte_deny_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "test", "before_turn_end", "--prompt", "run tests", "--response", "done", "--continuation", "0", "--cwd", ws_dir_z });
    defer allocator.free(bte_deny_text);
    try std.testing.expect(std.mem.indexOf(u8, bte_deny_text, "Overall decision: deny") != null);

    const bte_cap_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "test", "before_turn_end", "--prompt", "run tests", "--response", "done", "--continuation", "2", "--cwd", ws_dir_z });
    defer allocator.free(bte_cap_text);
    try std.testing.expect(std.mem.indexOf(u8, bte_cap_text, "-> capped") != null);
    try std.testing.expect(std.mem.indexOf(u8, bte_cap_text, "Overall decision: allow") != null);

    const wh_text = try executeHooksCommandAlloc(allocator, io, &env, &.{ "test", "turn_done", "--cwd", ws_dir_z });
    defer allocator.free(wh_text);
    try server_task.await(io);

    try std.testing.expect(std.mem.indexOf(u8, wh_text, "-> notified (http=200") != null);
    try std.testing.expect(std.mem.indexOf(u8, wh_text, "cli-env-secret-333") == null);
    try std.testing.expect(std.mem.indexOf(u8, wh_text, "cli-literal-secret-222") == null);
    try std.testing.expect(std.mem.indexOf(u8, wh_text, "cli-query-secret-111") == null);
    try std.testing.expectEqualStrings("Bearer cli-env-secret-333", webhook_state.auth_header.?);
}

test "hooks CLI trust, untrust, list, and import-claude subcommands work end-to-end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(parseHooksFlags(&.{ "import-claude", "--dry-run", "--apply" }) == null);
    try std.testing.expect(parseHooksFlags(&.{ "trust", "--json" }) != null);
    try std.testing.expect(parseHooksFlags(&.{ "untrust", "--json" }) != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "global" });
    defer allocator.free(global_dir);
    const ws_dir = try std.fs.path.join(allocator, &.{ root_path, "workspace" });
    defer allocator.free(ws_dir);
    const ws_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{ws_dir}, 0);
    defer allocator.free(ws_dir_z);
    const claude_path = try std.fs.path.join(allocator, &.{ root_path, "claude.json" });
    defer allocator.free(claude_path);
    const claude_path_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{claude_path}, 0);
    defer allocator.free(claude_path_z);

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "workspace/.simplex");
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/config.json",
        .data =
        \\{
        \\  "model": "openai/gpt-5"
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "workspace/.simplex/hooks.json",
        .data =
        \\{
        \\  "before_bash": [
        \\    {
        \\      "name": "repo-check",
        \\      "argv": ["/usr/bin/true"]
        \\    }
        \\  ]
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "claude.json",
        .data =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      {
        \\        "matcher": "Bash",
        \\        "hooks": [{ "type": "command", "command": "/usr/bin/true" }]
        \\      }
        \\    ],
        \\    "PostToolUse": [
        \\      {
        \\        "matcher": "Write",
        \\        "hooks": [{ "type": "command", "command": "/usr/bin/true" }]
        \\      }
        \\    ]
        \\  }
        \\}
        \\
        ,
    });

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--cwd", ws_dir_z });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "untrusted repo hooks were NOT executed") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--json", "--cwd", ws_dir_z });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"status\": \"untrusted\"") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "trust", "--cwd", ws_dir_z });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Trusted repo hooks file:") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "list", "--cwd", ws_dir_z });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Trusted repo hooks:") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "repo-check") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "untrust", "--cwd", ws_dir_z });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Removed repo hooks trust:") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "import-claude", "--from", claude_path_z, "--dry-run" });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "dry-run preview") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "PostToolUse") != null);
    }

    {
        const out = try executeHooksCommandAlloc(allocator, io, &env, &.{ "import-claude", "--from", claude_path_z, "--apply", "--json" });
        defer allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"applied\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"added_count\": 1") != null);
    }

    const loaded = try config_mod.load(allocator, io, .{ .global_dir = global_dir });
    defer loaded.deinit(allocator);
    try std.testing.expectEqualStrings("openai/gpt-5", loaded.model.?);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.before_bash.len);
}

test "unknown CLI subcommands and options return invalid_args while valid commands and help remain intact" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&.{ "simplex-agent", "--help" }));
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&.{ "simplex-agent", "-h" }));
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&.{ "simplex-agent", "help" }));
    try std.testing.expectEqual(CliCommand.help, parseCliCommand(&.{ "simplex-agent", "mcp", "--help" }));
    try std.testing.expectEqual(CliCommand.recall, parseCliCommand(&.{ "simplex-agent", "recall", "--help" }));
    try std.testing.expectEqual(CliCommand.mcp_serve, parseCliCommand(&.{ "simplex-agent", "mcp", "serve" }));
    try std.testing.expectEqual(CliCommand.config, parseCliCommand(&.{ "simplex-agent", "config" }));
    try std.testing.expectEqual(CliCommand.hooks, parseCliCommand(&.{ "simplex-agent", "hooks", "list" }));
    try std.testing.expectEqual(CliCommand.space, parseCliCommand(&.{ "simplex-agent", "space", "list" }));
    try std.testing.expectEqual(CliCommand.wake, parseCliCommand(&.{ "simplex-agent", "wake", "--due" }));
    try std.testing.expectEqual(CliCommand.version, parseCliCommand(&.{ "simplex-agent", "--version" }));

    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "bogus-subcommand" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "--nonexistent-flag" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "mcp" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "mcp", "bogus" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "auth" }));
    try std.testing.expectEqual(CliCommand.invalid_args, parseCliCommand(&.{ "simplex-agent", "auth", "bogus" }));

    const unknown_msg = try formatInvalidArgsError(allocator, &.{ "simplex-agent", "bogus-subcommand" });
    defer allocator.free(unknown_msg);
    try std.testing.expect(std.mem.indexOf(u8, unknown_msg, "Unknown command \"bogus-subcommand\"") != null);

    const opt_msg = try formatInvalidArgsError(allocator, &.{ "simplex-agent", "--nonexistent-flag" });
    defer allocator.free(opt_msg);
    try std.testing.expect(std.mem.indexOf(u8, opt_msg, "Unknown or invalid option \"--nonexistent-flag\"") != null);

    const mcp_msg = try formatInvalidArgsError(allocator, &.{ "simplex-agent", "mcp", "bogus" });
    defer allocator.free(mcp_msg);
    try std.testing.expect(std.mem.indexOf(u8, mcp_msg, "simplex-agent mcp serve") != null);
}

test "recall CLI supports help, search, event, turn, and workspace/assistant/dir/all scopes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(CliCommand.recall, parseCliCommand(&.{ "simplex-agent", "recall", "v0.4.0" }));

    try std.testing.expect((try parseRecallFlags(allocator, &.{ "--assistant", "--all" })) == null);
    try std.testing.expect((try parseRecallFlags(allocator, &.{ "--dir", "/tmp", "--assistant" })) == null);
    try std.testing.expect((try parseRecallFlags(allocator, &.{ "--limit", "0" })) == null);
    try std.testing.expect((try parseRecallFlags(allocator, &.{ "--kind", "session_start" })) == null);
    try std.testing.expect((try parseRecallFlags(allocator, &.{"event"})) == null);
    try std.testing.expect((try parseRecallFlags(allocator, &.{ "turn", "sid-only" })) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const global_dir = try std.fs.path.join(allocator, &.{ root_path, "simplex_home" });
    defer allocator.free(global_dir);
    const assistant_dir_path = try std.fs.path.join(allocator, &.{ global_dir, "assistant" });
    defer allocator.free(assistant_dir_path);
    const ws_a_path = try std.fs.path.join(allocator, &.{ root_path, "ws_a" });
    defer allocator.free(ws_a_path);
    const ws_a_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{ws_a_path}, 0);
    defer allocator.free(ws_a_z);

    try tmp.dir.createDirPath(io, "simplex_home/assistant");
    try tmp.dir.createDirPath(io, "ws_a");

    var assistant_dir = try tmp.dir.openDir(io, "simplex_home/assistant", .{ .iterate = true });
    defer assistant_dir.close(io);
    var ws_a_dir = try tmp.dir.openDir(io, "ws_a", .{ .iterate = true });
    defer ws_a_dir.close(io);

    var assistant_writer = try event_log_mod.SessionWriter.openWithMeta(allocator, io, assistant_dir, .{
        .model = "gemini-4-neon",
        .git_branch = "assistant-main",
    });
    defer assistant_writer.close();
    const assistant_sid = try allocator.dupe(u8, assistant_writer.currentSessionId());
    defer allocator.free(assistant_sid);
    const assistant_sid_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{assistant_sid}, 0);
    defer allocator.free(assistant_sid_z);

    const asst_req_off = try assistant_writer.append(.{ .user_request = .{ .text = "Audit v0.4.0 assistant recall timeline" } });
    const asst_reply_off = try assistant_writer.append(.{ .model_reply = .{
        .model = "gemini-4-neon",
        .kind = .answer,
        .text = "Assistant v0.4.0 recall audit complete.",
        .request = asst_req_off,
        .final = true,
    } });
    const asst_req_off_z = try std.fmt.allocPrintSentinel(allocator, "{d}", .{asst_req_off}, 0);
    defer allocator.free(asst_req_off_z);
    const asst_reply_off_z = try std.fmt.allocPrintSentinel(allocator, "{d}", .{asst_reply_off}, 0);
    defer allocator.free(asst_reply_off_z);

    var ws_a_writer = try event_log_mod.SessionWriter.openWithMeta(allocator, io, ws_a_dir, .{
        .model = "gemini-4-neon",
        .git_branch = "feat-cli",
    });
    defer ws_a_writer.close();
    _ = try ws_a_writer.append(.{ .user_request = .{ .text = "Workspace alpha v0.4.0 release verification" } });
    _ = try ws_a_writer.append(.{ .user_request = .{ .text = "exit 0 after 4 retries and 0 errors" } });

    const reg_path = try std.fs.path.join(allocator, &.{ global_dir, "workspaces.json" });
    defer allocator.free(reg_path);
    try stats_mod.registerWorkspace(allocator, io, reg_path, ws_a_path);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("SIMPLEX_HOME", global_dir);

    {
        const help_out = try executeRecallCommandAlloc(allocator, io, &env, &.{"--help"});
        defer allocator.free(help_out);
        try std.testing.expect(std.mem.indexOf(u8, help_out, "simplex-agent recall") != null);
        try std.testing.expect(std.mem.indexOf(u8, help_out, "--assistant") != null);
        try std.testing.expect(std.mem.indexOf(u8, help_out, "--all") != null);
    }

    {
        const asst_out = try executeRecallCommandAlloc(allocator, io, &env, &.{ "--assistant", "0.4.0" });
        defer allocator.free(asst_out);
        try std.testing.expect(std.mem.indexOf(u8, asst_out, assistant_sid) != null);
        try std.testing.expect(std.mem.indexOf(u8, asst_out, "assistant recall timeline") != null);
        try std.testing.expect(std.mem.indexOf(u8, asst_out, "Workspace alpha") == null);
    }

    {
        const dir_out = try executeRecallCommandAlloc(allocator, io, &env, &.{ "search", "v0.4.0", "--dir", ws_a_z, "--branch", "feat-cli", "--json" });
        defer allocator.free(dir_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, dir_out, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
        try std.testing.expect(std.mem.indexOf(u8, parsed.value.array.items[0].object.get("snippet").?.string, "Workspace alpha") != null);
    }

    {
        const all_out = try executeRecallCommandAlloc(allocator, io, &env, &.{ "--all", "0.4.0", "--kind", "user_request", "--json" });
        defer allocator.free(all_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, all_out, .{});
        defer parsed.deinit();
        var saw_assistant = false;
        var saw_ws_a = false;
        for (parsed.value.array.items) |row| {
            const snippet = row.object.get("snippet").?.string;
            if (std.mem.indexOf(u8, snippet, "assistant recall timeline") != null) saw_assistant = true;
            if (std.mem.indexOf(u8, snippet, "Workspace alpha") != null) saw_ws_a = true;
            try std.testing.expect(std.mem.indexOf(u8, snippet, "exit 0 after 4 retries") == null);
        }
        try std.testing.expect(saw_assistant and saw_ws_a);
    }

    {
        const ev_out = try executeRecallCommandAlloc(allocator, io, &env, &.{ "event", assistant_sid_z, asst_reply_off_z, "--assistant" });
        defer allocator.free(ev_out);
        try std.testing.expect(std.mem.indexOf(u8, ev_out, "[model_reply]") != null);
        try std.testing.expect(std.mem.indexOf(u8, ev_out, "Assistant v0.4.0 recall audit complete.") != null);
    }

    {
        const turn_out = try executeRecallCommandAlloc(allocator, io, &env, &.{ "turn", assistant_sid_z, asst_req_off_z, "--all", "--json" });
        defer allocator.free(turn_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, turn_out, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    }
}

test "assistant trigger accepts an explicit idempotency key only on trigger" {
    const flags = parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--idempotency-key=event-1" }).?;
    try std.testing.expectEqualStrings("event-1", flags.idempotency_key.?);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--idempotency-key", "" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "trigger", "--goal", "Check docs", "--idempotency-key=a", "--idempotency-key=b" }) == null);
    try std.testing.expect(parseAssistantControlFlags(&.{ "status", "--idempotency-key=a" }) == null);
}
