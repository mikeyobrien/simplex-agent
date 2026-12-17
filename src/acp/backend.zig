const std = @import("std");

pub const Backend = enum {
    agy,
    claude_sdk,
    codex_acp,
    codex,

    pub fn name(self: Backend) []const u8 {
        return switch (self) {
            .agy => "agy",
            .claude_sdk => "claude-sdk",
            .codex_acp => "codex-acp",
            .codex => "codex",
        };
    }

    pub fn setup(self: Backend) []const u8 {
        return switch (self) {
            .agy => "failed to spawn agy acp (check PATH or run 'agy --version')",
            .claude_sdk => "Set SIMPLEX_CLAUDE_SDK_NODE and SIMPLEX_CLAUDE_SDK_BRIDGE to absolute paths to Node and the pinned Simplex bridge.",
            .codex_acp => "Set SIMPLEX_CODEX_ACP_BIN to the absolute path to Zed codex-acp 0.16.0 (not codex or codex app-server).",
            .codex => "Install Codex CLI (codex on PATH or ~/.local/bin/codex) or set SIMPLEX_CODEX_BIN to the absolute path to codex, and sign in with 'codex login'.",
        };
    }

    pub fn launchError(self: Backend) []const u8 {
        return switch (self) {
            .agy => unreachable,
            .claude_sdk => "Could not start the configured Claude SDK bridge. Check that SIMPLEX_CLAUDE_SDK_NODE and SIMPLEX_CLAUDE_SDK_BRIDGE are executable absolute paths and that Node can run the bridge.",
            .codex_acp => "Could not start the configured Codex ACP adapter. Check that SIMPLEX_CODEX_ACP_BIN is an executable absolute path to Zed codex-acp 0.16.0.",
            .codex => "Could not start 'codex app-server'. Check SIMPLEX_CODEX_BIN, PATH, or ~/.local/bin/codex.",
        };
    }

    pub fn apiKeyName(self: Backend) []const u8 {
        return switch (self) {
            .agy, .codex => unreachable,
            .claude_sdk => "ANTHROPIC_API_KEY",
            .codex_acp => "SIMPLEX_CODEX_ACP_API_KEY",
        };
    }

    pub fn authError(self: Backend) []const u8 {
        return switch (self) {
            .agy => unreachable,
            .claude_sdk => "Set ANTHROPIC_API_KEY for the Claude SDK bridge.",
            .codex_acp => "Set SIMPLEX_CODEX_ACP_API_KEY to an OpenAI API key with access to the selected model. Simplex does not log in.",
            .codex => "Authenticate Codex CLI with 'codex login' so ~/.codex/auth.json is valid.",
        };
    }

    pub fn assistantError(self: Backend) []const u8 {
        return switch (self) {
            .agy => unreachable,
            .claude_sdk => "claude-sdk cannot run the Assistant foreground or daemon because it cannot receive the Assistant prompt or call delegate tools. Use it for read-only Assistant workers with delegate.start({ model: 'claude-sdk/default', isolation: 'read-only' }), in normal chat (simplex-agent -m claude-sdk/default), or headless with -p.",
            .codex_acp => "codex-acp cannot run the Assistant foreground or daemon because it cannot receive the Assistant prompt or call delegate tools. Use it for read-only Assistant workers with delegate.start({ model: 'codex-acp/default', isolation: 'read-only' }), in normal chat (simplex-agent -m codex-acp/default), or headless with -p.",
            .codex => "codex cannot run the Assistant foreground or daemon. Use it for Assistant workers with delegate.start({ model: 'codex/default', isolation: 'read-only' | 'worktree' | 'shared' }), in normal chat (simplex-agent -m codex/default), or headless with -p.",
        };
    }

    pub fn capabilityError(self: Backend) []const u8 {
        return switch (self) {
            .agy => "agy did not advertise the required ACP worker capabilities.",
            .claude_sdk => "Expected the pinned Simplex Claude SDK text-only bridge over ACP v1.",
            .codex_acp => "Expected Zed codex-acp 0.16.0 over ACP v1 with its read-only sandbox preset. No prompt was sent before verification.",
            .codex => "Codex app-server did not complete initialization or model discovery.",
        };
    }

    pub fn accepts(self: Backend, allocator: std.mem.Allocator, json: []const u8) !bool {
        const root = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer root.deinit();
        const version = field(root.value, "protocolVersion") orelse return false;
        if (version != .integer or version.integer != 1) return false;
        const info = field(root.value, "agentInfo") orelse return false;
        const agent = string(info, "name") orelse return false;
        const release = string(info, "version") orelse return false;
        return switch (self) {
            .agy, .codex => true,
            .claude_sdk => std.mem.eql(u8, agent, "simplex-claude-sdk") and
                std.mem.eql(u8, release, "0.3.337") and
                (if (field(root.value, "_meta")) |meta| if (field(meta, "simplexClaudeTextOnly")) |flag| flag == .bool and flag.bool else false else false),
            .codex_acp => std.mem.eql(u8, agent, "codex-acp") and std.mem.eql(u8, release, "0.16.0"),
        };
    }
};

fn field(obj: std.json.Value, key: []const u8) ?std.json.Value {
    return if (obj == .object) obj.object.get(key) else null;
}

fn string(obj: std.json.Value, key: []const u8) ?[]const u8 {
    const value = field(obj, key) orelse return null;
    return if (value == .string) value.string else null;
}

pub const Launch = struct {
    backend: Backend,
    binary: []const u8 = "",
    args: []const []const u8 = &.{},

    pub fn configured(self: Launch) bool {
        return std.fs.path.isAbsolute(self.binary) and
            (self.backend != .claude_sdk or (self.args.len == 1 and std.fs.path.isAbsolute(self.args[0])));
    }
};

pub fn launch(backend: Backend, env: *const std.process.Environ.Map, claude_args: *[1][]const u8) Launch {
    return switch (backend) {
        .agy, .codex => unreachable,
        .claude_sdk => blk: {
            claude_args[0] = env.get("SIMPLEX_CLAUDE_SDK_BRIDGE") orelse "";
            break :blk .{ .backend = backend, .binary = env.get("SIMPLEX_CLAUDE_SDK_NODE") orelse "", .args = claude_args };
        },
        .codex_acp => .{ .backend = backend, .binary = env.get("SIMPLEX_CODEX_ACP_BIN") orelse "", .args = &codex_args },
    };
}

const codex_args = [_][]const u8{
    "-c", "default_permissions=':read-only'",
    "-c", "approval_policy='on-request'",
    "-c", "approvals_reviewer='user'",
    "-c", "mcp_servers={}",
    "-c", "features.plugins=false",
    "-c", "features.hooks=false",
    "-c", "features.apps=false",
    "-c", "features.multi_agent=false",
    "-c", "web_search='disabled'",
    "-c", "shell_environment_policy.inherit='none'",
    "-c", "model_provider='simplex_api_key'",
    "-c", "model_providers.simplex_api_key.name='OpenAI'",
    "-c", "model_providers.simplex_api_key.base_url='https://api.openai.com/v1'",
    "-c", "model_providers.simplex_api_key.env_key='SIMPLEX_CODEX_ACP_API_KEY'",
    "-c", "model_providers.simplex_api_key.wire_api='responses'",
};
