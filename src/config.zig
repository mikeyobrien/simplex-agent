const std = @import("std");
const codeshape = @import("codeshape/codeshape.zig");
const instructions_mod = @import("instructions.zig");
const provider_mod = @import("providers/provider.zig");
const tool_card_mod = @import("tui/tool_card.zig");

pub const LayoutMode = codeshape.LayoutMode;
pub const ReasoningEffort = provider_mod.ReasoningEffort;
pub const ToolReasoningMode = tool_card_mod.ToolReasoningMode;

pub const Scope = enum {
    global,
    project,
};

pub const Key = enum {
    layout,
    tool_cards,
    tool_card_lines,
    thinking,
    show_tools,
    effort,
    model,
    base_url,
    region,
    api_key,
    assistant_workspace,

    pub fn parse(key_name: []const u8) ?Key {
        if (std.meta.stringToEnum(Key, key_name)) |k| return k;
        if (std.mem.eql(u8, key_name, "assistant.workspace")) return .assistant_workspace;
        if (std.mem.eql(u8, key_name, "tool_reasoning")) return .tool_cards;
        if (std.mem.eql(u8, key_name, "tool_reasoning_lines")) return .tool_card_lines;
        if (std.mem.eql(u8, key_name, "reasoning")) return .thinking;
        return null;
    }

    pub fn name(self: Key) []const u8 {
        return if (self == .assistant_workspace) "assistant.workspace" else @tagName(self);
    }
};

pub const ModelRef = struct {
    pub const Provider = enum {
        agy,
        bedrock,
        chatgpt,
        openai,

        pub fn parse(name: []const u8) ?Provider {
            for (std.enums.values(Provider)) |provider| {
                if (std.ascii.eqlIgnoreCase(name, @tagName(provider))) return provider;
            }
            return null;
        }
    };

    provider: Provider,
    model: []const u8,

    pub fn parse(value: []const u8) ?ModelRef {
        const text = std.mem.trim(u8, value, " \t\r\n");
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
        const provider = Provider.parse(text[0..slash]) orelse return null;
        const model = text[slash + 1 ..];
        if (model.len == 0 or std.ascii.isWhitespace(model[0])) return null;
        return .{ .provider = provider, .model = model };
    }

    pub fn allocQualified(self: ModelRef, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ @tagName(self.provider), self.model });
    }
};

pub const max_tool_card_lines: usize = 64;
pub const default_effort: ReasoningEffort = .high;

pub const ContainerProfile = struct {
    name: []const u8,
    runtime: []const u8 = "podman",
    image: []const u8,
    network: enum { none, bridge } = .none,

    pub fn valid(self: ContainerProfile) bool {
        if (self.name.len == 0 or self.runtime.len == 0 or self.image.len == 0) return false;
        for (self.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
        if (self.runtime[0] == '-' or self.image[0] == '-') return false;
        if (!std.fs.path.isAbsolute(self.runtime) and std.mem.indexOfScalar(u8, self.runtime, '/') != null) return false;
        return std.mem.indexOfScalar(u8, self.runtime, 0) == null and std.mem.indexOfScalar(u8, self.image, 0) == null;
    }
};

pub const RawConfig = struct {
    layout: ?[]const u8 = null,
    tool_cards: ?[]const u8 = null,
    tool_card_lines: ?usize = null,
    thinking: ?bool = null,
    show_tools: ?bool = null,
    tool_reasoning: ?[]const u8 = null,
    tool_reasoning_lines: ?usize = null,
    reasoning: ?bool = null,
    effort: ?[]const u8 = null,
    model: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    region: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    assistant: ?struct {
        workspace: ?[]const u8 = null,
        container_profiles: ?[]const ContainerProfile = null,
    } = null,
};

pub const LoadedConfig = struct {
    layout: ?LayoutMode = null,
    tool_cards: ?ToolReasoningMode = null,
    tool_card_lines: ?usize = null,
    thinking: ?bool = null,
    show_tools: ?bool = null,
    effort: ?ReasoningEffort = null,
    model: ?[]u8 = null,
    base_url: ?[]u8 = null,
    region: ?[]u8 = null,
    api_key: ?[]u8 = null,
    assistant_workspace: ?[]u8 = null,
    container_profiles: []const ContainerProfile = &.{},
    profile_storage: ?std.heap.ArenaAllocator = null,
    paths: [][]u8 = &.{},

    pub fn deinit(self: LoadedConfig, allocator: std.mem.Allocator) void {
        if (self.model) |v| allocator.free(v);
        if (self.base_url) |v| allocator.free(v);
        if (self.region) |v| allocator.free(v);
        if (self.api_key) |v| allocator.free(v);
        if (self.assistant_workspace) |v| allocator.free(v);
        if (self.profile_storage) |storage| {
            var owned = storage;
            owned.deinit();
        }
        for (self.paths) |p| allocator.free(p);
        if (self.paths.len > 0) allocator.free(self.paths);
    }
};

pub const LoadOptions = struct {
    cwd: ?[]const u8 = null,
    global_dir: ?[]const u8 = null,
};

pub fn resolveGlobalConfigPath(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]u8 {
    const dir = try instructions_mod.resolveGlobalDir(allocator, environ_map) orelse return null;
    defer allocator.free(dir);
    return try std.fs.path.join(allocator, &.{ dir, "config.json" });
}

pub fn resolveProjectConfigPath(
    allocator: std.mem.Allocator,
    io: std.Io,
) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    return try std.fs.path.join(allocator, &.{ cwd_buf[0..cwd_len], ".simplex", "config.json" });
}

pub fn loadForWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) !LoadedConfig {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const global_dir = try instructions_mod.resolveGlobalDir(allocator, environ_map);
    defer if (global_dir) |dir| allocator.free(dir);

    return load(allocator, io, .{
        .cwd = cwd,
        .global_dir = global_dir,
    });
}

pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: LoadOptions,
) !LoadedConfig {
    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |p| allocator.free(p);
        candidates.deinit(allocator);
    }

    if (options.global_dir) |global_dir| {
        const global_cfg = try std.fs.path.join(allocator, &.{ global_dir, "config.json" });
        defer allocator.free(global_cfg);
        try appendUniqueExisting(allocator, io, &candidates, global_cfg);
    }

    const global_layer_count = candidates.items.len;
    if (options.cwd) |cwd| {
        if (findGitRoot(allocator, io, cwd)) |git_root| {
            defer allocator.free(git_root);
            if (!std.mem.eql(u8, git_root, cwd)) {
                const root_cfg = try std.fs.path.join(allocator, &.{ git_root, ".simplex", "config.json" });
                defer allocator.free(root_cfg);
                try appendUniqueExisting(allocator, io, &candidates, root_cfg);
            }
        }

        const cwd_cfg = try std.fs.path.join(allocator, &.{ cwd, ".simplex", "config.json" });
        defer allocator.free(cwd_cfg);
        try appendUniqueExisting(allocator, io, &candidates, cwd_cfg);

        const cwd_local = try std.fs.path.join(allocator, &.{ cwd, ".simplex", "config.local.json" });
        defer allocator.free(cwd_local);
        try appendUniqueExisting(allocator, io, &candidates, cwd_local);
    }

    var result = LoadedConfig{};
    errdefer result.deinit(allocator);

    var loaded_paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (loaded_paths.items) |p| allocator.free(p);
        loaded_paths.deinit(allocator);
    }

    for (candidates.items, 0..) |path, index| {
        const content = readFileAll(allocator, io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        } orelse continue;
        defer allocator.free(content);

        const parsed = std.json.parseFromSlice(RawConfig, allocator, content, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();

        var layer = parsed.value;
        if (index >= global_layer_count) layer.assistant = null;
        try mergeLayer(allocator, &result, layer);
        try loaded_paths.append(allocator, try allocator.dupe(u8, path));
    }

    result.paths = try loaded_paths.toOwnedSlice(allocator);
    return result;
}

pub const UpdateError = error{
    UnknownKey,
    InvalidValue,
    OutOfMemory,
};

pub fn parseToolCardLines(text: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "unlimited") or std.ascii.eqlIgnoreCase(trimmed, "all")) {
        return 0;
    }
    const parsed = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    if (parsed > max_tool_card_lines) return null;
    return parsed;
}

pub fn parseBoolSetting(text: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "on") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "show"))
    {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "off") or
        std.ascii.eqlIgnoreCase(trimmed, "false") or
        std.ascii.eqlIgnoreCase(trimmed, "no") or
        std.ascii.eqlIgnoreCase(trimmed, "0") or
        std.ascii.eqlIgnoreCase(trimmed, "hide"))
    {
        return false;
    }
    return null;
}

pub fn parseEffortSetting(text: []const u8) union(enum) { default, level: ReasoningEffort, invalid } {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "default") or std.ascii.eqlIgnoreCase(trimmed, "auto")) {
        return .default;
    }
    if (ReasoningEffort.parse(trimmed)) |effort| return .{ .level = effort };
    return .invalid;
}

pub fn validateKeyValue(key: []const u8, value: []const u8) UpdateError!void {
    const parsed = Key.parse(key) orelse return error.UnknownKey;
    const valid = switch (parsed) {
        .layout => LayoutMode.parse(value) != null,
        .tool_cards => ToolReasoningMode.parse(value) != null,
        .tool_card_lines => parseToolCardLines(value) != null,
        .thinking, .show_tools => parseBoolSetting(value) != null,
        .effort => parseEffortSetting(value) != .invalid,
        .assistant_workspace => std.fs.path.isAbsolute(value),
        .model => ModelRef.parse(value) != null,
        .base_url, .region, .api_key => std.mem.trim(u8, value, " \t\r\n").len > 0,
    };
    if (!valid) return error.InvalidValue;
}

pub fn isKnownKey(key: []const u8) bool {
    return Key.parse(key) != null;
}

pub fn setKeyInFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    key: []const u8,
    maybe_value: ?[]const u8,
) !void {
    const parsed_key = Key.parse(key) orelse return error.UnknownKey;
    if (maybe_value) |val| {
        try validateKeyValue(key, val);
    }

    var current = LoadedConfig{};
    defer current.deinit(allocator);

    if (try readFileAll(allocator, io, path)) |existing| {
        defer allocator.free(existing);
        if (std.json.parseFromSlice(RawConfig, allocator, existing, .{
            .ignore_unknown_fields = true,
        })) |parsed| {
            defer parsed.deinit();
            try mergeLayer(allocator, &current, parsed.value);
        } else |_| {}
    }

    switch (parsed_key) {
        .layout => current.layout = if (maybe_value) |v| LayoutMode.parse(v) else null,
        .tool_cards => current.tool_cards = if (maybe_value) |v| ToolReasoningMode.parse(v) else null,
        .tool_card_lines => current.tool_card_lines = if (maybe_value) |v| parseToolCardLines(v) else null,
        .thinking => current.thinking = if (maybe_value) |v| parseBoolSetting(v) else null,
        .show_tools => current.show_tools = if (maybe_value) |v| parseBoolSetting(v) else null,
        .effort => current.effort = if (maybe_value) |v| switch (parseEffortSetting(v)) {
            .level => |effort| effort,
            .default, .invalid => null,
        } else null,
        .model => {
            const canonical = if (maybe_value) |val| try ModelRef.parse(val).?.allocQualified(allocator) else null;
            if (current.model) |old| allocator.free(old);
            current.model = canonical;
        },
        .base_url => try replaceOwned(allocator, &current.base_url, maybe_value),
        .region => try replaceOwned(allocator, &current.region, maybe_value),
        .api_key => try replaceOwned(allocator, &current.api_key, maybe_value),
        .assistant_workspace => try replaceOwned(allocator, &current.assistant_workspace, maybe_value),
    }

    try writeConfigFile(allocator, io, path, current);
}

fn writeConfigFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    cfg: LoadedConfig,
) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
    }

    const raw = RawConfig{
        .layout = if (cfg.layout) |m| m.name() else null,
        .tool_cards = if (cfg.tool_cards) |m| m.name() else null,
        .tool_card_lines = cfg.tool_card_lines,
        .thinking = cfg.thinking,
        .show_tools = cfg.show_tools,
        .effort = if (cfg.effort) |e| e.name() else null,
        .model = cfg.model,
        .base_url = cfg.base_url,
        .region = cfg.region,
        .api_key = cfg.api_key,
        .assistant = if (cfg.assistant_workspace != null or cfg.container_profiles.len != 0) .{
            .workspace = cfg.assistant_workspace,
            .container_profiles = if (cfg.container_profiles.len != 0) cfg.container_profiles else null,
        } else null,
    };

    var json_out: std.Io.Writer.Allocating = .init(allocator);
    defer json_out.deinit();
    try std.json.Stringify.value(raw, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    }, &json_out.writer);
    try json_out.writer.writeAll("\n");

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    try writer.interface.writeAll(json_out.written());
    try writer.interface.flush();
}

fn mergeLayer(
    allocator: std.mem.Allocator,
    dst: *LoadedConfig,
    src: RawConfig,
) error{OutOfMemory}!void {
    if (src.assistant) |assistant| {
        if (assistant.workspace) |path| try replaceOwned(allocator, &dst.assistant_workspace, path);
        if (assistant.container_profiles) |profiles| {
            var storage = std.heap.ArenaAllocator.init(allocator);
            errdefer storage.deinit();
            const owned = try storage.allocator().dupe(ContainerProfile, profiles);
            for (owned) |*profile| {
                profile.name = try storage.allocator().dupe(u8, profile.name);
                profile.runtime = try storage.allocator().dupe(u8, profile.runtime);
                profile.image = try storage.allocator().dupe(u8, profile.image);
            }
            if (dst.profile_storage) |*previous| previous.deinit();
            dst.profile_storage = storage;
            dst.container_profiles = owned;
        }
    }
    if (src.layout) |raw| {
        if (LayoutMode.parse(raw)) |mode| dst.layout = mode;
    }
    if (src.tool_reasoning) |raw| {
        if (ToolReasoningMode.parse(raw)) |mode| dst.tool_cards = mode;
    }
    if (src.tool_cards) |raw| {
        if (ToolReasoningMode.parse(raw)) |mode| dst.tool_cards = mode;
    }
    if (src.tool_reasoning_lines) |limit| {
        if (limit <= max_tool_card_lines) dst.tool_card_lines = limit;
    }
    if (src.tool_card_lines) |limit| {
        if (limit <= max_tool_card_lines) dst.tool_card_lines = limit;
    }
    if (src.reasoning) |show| {
        dst.thinking = show;
    }
    if (src.thinking) |show| {
        dst.thinking = show;
    }
    if (src.show_tools) |show| {
        dst.show_tools = show;
    }
    if (src.effort) |raw| {
        switch (parseEffortSetting(raw)) {
            .level => |effort| dst.effort = effort,
            .default => dst.effort = null,
            .invalid => {},
        }
    }
    if (src.model) |val| {
        if (ModelRef.parse(val)) |model| {
            const canonical = try model.allocQualified(allocator);
            if (dst.model) |old| allocator.free(old);
            dst.model = canonical;
        }
    }
    if (src.base_url) |val| {
        if (val.len > 0) try replaceOwned(allocator, &dst.base_url, val);
    }
    if (src.region) |val| {
        if (val.len > 0) try replaceOwned(allocator, &dst.region, val);
    }
    if (src.api_key) |val| {
        if (val.len > 0) try replaceOwned(allocator, &dst.api_key, val);
    }
}

fn replaceOwned(
    allocator: std.mem.Allocator,
    slot: *?[]u8,
    maybe_val: ?[]const u8,
) error{OutOfMemory}!void {
    const next = if (maybe_val) |val| try allocator.dupe(u8, val) else null;
    if (slot.*) |old| allocator.free(old);
    slot.* = next;
}

fn findGitRoot(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8) ?[]u8 {
    var current: []const u8 = cwd;
    while (true) {
        const marker = std.fs.path.join(allocator, &.{ current, ".git" }) catch return null;
        defer allocator.free(marker);
        if (std.Io.Dir.cwd().access(io, marker, .{})) |_| {
            return allocator.dupe(u8, current) catch null;
        } else |_| {}
        const parent = std.fs.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
}

fn appendUniqueExisting(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList([]u8),
    raw_path: []const u8,
) error{OutOfMemory}!void {
    const file = std.Io.Dir.openFileAbsolute(io, raw_path, .{}) catch return;
    defer file.close(io);
    const stat = file.stat(io) catch return;
    if (stat.kind != .file or stat.size == 0) return;

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canonical = if (std.Io.Dir.cwd().realPathFile(io, raw_path, &real_buf)) |len|
        real_buf[0..len]
    else |_|
        raw_path;

    for (out.items) |existing| {
        if (std.mem.eql(u8, existing, canonical)) return;
    }
    try out.append(allocator, try allocator.dupe(u8, canonical));
}

fn readFileAll(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return null,
        else => return err,
    };
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try reader.interface.streamRemaining(&out.writer);
    return try out.toOwnedSlice();
}

test "merges global, repo-root, workspace, and local .simplex/config.json layers in precedence order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.simplex");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.simplex");
    try tmp.dir.createDirPath(io, "repo/sub/.simplex");

    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.simplex/config.json",
        .data = "{\"layout\":\"ordinary\",\"tool_reasoning\":\"single_line\",\"model\":\"openai/global-model\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.simplex/config.json",
        .data = "{\"layout\":\"codeshape\",\"tool_reasoning\":\"codeshape\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/sub/.simplex/config.json",
        .data = "{\"model\":\"bedrock/sub-model\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/sub/.simplex/config.local.json",
        .data = "{\"model\":\"chatgpt/local-model\"}\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const global_dir = try std.fs.path.join(allocator, &.{ root, "home", ".simplex" });
    defer allocator.free(global_dir);
    const sub_cwd = try std.fs.path.join(allocator, &.{ root, "repo", "sub" });
    defer allocator.free(sub_cwd);

    const loaded = try load(allocator, io, .{
        .cwd = sub_cwd,
        .global_dir = global_dir,
    });
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 4), loaded.paths.len);
    try std.testing.expectEqual(LayoutMode.codeshape, loaded.layout.?);
    try std.testing.expectEqual(ToolReasoningMode.codeshape, loaded.tool_cards.?);
    try std.testing.expectEqualStrings("chatgpt/local-model", loaded.model.?);
}

test "setKeyInFile persists valid keys, preserves sibling keys, unsets cleanly, and rejects invalid values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const cfg_path = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], ".simplex", "config.json" });
    defer allocator.free(cfg_path);

    try setKeyInFile(allocator, io, cfg_path, "tool_reasoning", "single_line");
    const after_alias = try load(allocator, io, .{ .cwd = root_buf[0..root_len] });
    defer after_alias.deinit(allocator);
    try std.testing.expectEqual(ToolReasoningMode.compact, after_alias.tool_cards.?);
    try setKeyInFile(allocator, io, cfg_path, "tool_cards", "codeshape");
    try setKeyInFile(allocator, io, cfg_path, "tool_card_lines", "3");
    try setKeyInFile(allocator, io, cfg_path, "thinking", "on");
    try setKeyInFile(allocator, io, cfg_path, "show_tools", "true");
    try setKeyInFile(allocator, io, cfg_path, "effort", "max");
    try setKeyInFile(allocator, io, cfg_path, "model", "ChatGPT/gpt-6.2-sol");
    try std.testing.expectError(error.InvalidValue, setKeyInFile(allocator, io, cfg_path, "tool_cards", "bogus"));
    try std.testing.expectError(error.InvalidValue, setKeyInFile(allocator, io, cfg_path, "tool_card_lines", "999"));
    try std.testing.expectError(error.InvalidValue, setKeyInFile(allocator, io, cfg_path, "thinking", "maybe"));
    try std.testing.expectError(error.InvalidValue, setKeyInFile(allocator, io, cfg_path, "effort", "turbo"));
    try std.testing.expectError(error.UnknownKey, setKeyInFile(allocator, io, cfg_path, "unknown_key", "x"));

    const after_set = try load(allocator, io, .{ .cwd = root_buf[0..root_len] });
    defer after_set.deinit(allocator);
    try std.testing.expectEqual(ToolReasoningMode.codeshape, after_set.tool_cards.?);
    try std.testing.expectEqual(@as(usize, 3), after_set.tool_card_lines.?);
    try std.testing.expectEqual(true, after_set.thinking.?);
    try std.testing.expectEqual(true, after_set.show_tools.?);
    try std.testing.expectEqual(ReasoningEffort.max, after_set.effort.?);
    try std.testing.expectEqualStrings("chatgpt/gpt-6.2-sol", after_set.model.?);

    try setKeyInFile(allocator, io, cfg_path, "model", null);
    try setKeyInFile(allocator, io, cfg_path, "tool_card_lines", null);
    try setKeyInFile(allocator, io, cfg_path, "thinking", null);
    try setKeyInFile(allocator, io, cfg_path, "show_tools", "off");
    try setKeyInFile(allocator, io, cfg_path, "effort", "default");
    const after_unset = try load(allocator, io, .{ .cwd = root_buf[0..root_len] });
    defer after_unset.deinit(allocator);
    try std.testing.expectEqual(ToolReasoningMode.codeshape, after_unset.tool_cards.?);
    try std.testing.expect(after_unset.tool_card_lines == null);
    try std.testing.expect(after_unset.thinking == null);
    try std.testing.expectEqual(false, after_unset.show_tools.?);
    try std.testing.expectError(error.InvalidValue, setKeyInFile(allocator, io, cfg_path, "show_tools", "maybe"));
    try setKeyInFile(allocator, io, cfg_path, "show_tools", null);
    const after_unset_show_tools = try load(allocator, io, .{ .cwd = root_buf[0..root_len] });
    defer after_unset_show_tools.deinit(allocator);
    try std.testing.expect(after_unset_show_tools.show_tools == null);
    try std.testing.expect(after_unset.effort == null);
    try std.testing.expect(after_unset.model == null);
    try std.testing.expectError(error.InvalidValue, validateKeyValue("model", "gpt-6.2-sol"));
    try std.testing.expectError(error.UnknownKey, validateKeyValue("provider", "chatgpt"));
}

test "qualified model references split only at the first slash" {
    const cases = .{
        .{ "agy/gemini-4-neon", ModelRef.Provider.agy, "gemini-4-neon" },
        .{ "chatgpt/gpt-6.2-sol", ModelRef.Provider.chatgpt, "gpt-6.2-sol" },
        .{ "bedrock/us.anthropic.claude-sonnet-4-6", ModelRef.Provider.bedrock, "us.anthropic.claude-sonnet-4-6" },
        .{ "OPENAI/vendor/namespace/model", ModelRef.Provider.openai, "vendor/namespace/model" },
    };
    inline for (cases) |case| {
        const model = ModelRef.parse(case[0]).?;
        try std.testing.expectEqual(case[1], model.provider);
        try std.testing.expectEqualStrings(case[2], model.model);
    }
    for ([_][]const u8{ "gpt-5", "openai/", "/gpt-5", "auto/gpt-5", "unknown/gpt-5" }) |invalid| {
        try std.testing.expect(ModelRef.parse(invalid) == null);
    }
}

test "container profiles are loaded only from global settings and survive a config update" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "repo/.simplex");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/config.json", .data = "{\"assistant\":{\"container_profiles\":[{\"name\":\"build\",\"image\":\"trusted:latest\"}]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.simplex/config.json", .data = "{\"assistant\":{\"container_profiles\":[{\"name\":\"build\",\"runtime\":\"/tmp/untrusted\",\"image\":\"untrusted\"}]}}" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const global = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(global);
    const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo);
    const global_cfg = try std.fs.path.join(allocator, &.{ global, "config.json" });
    defer allocator.free(global_cfg);
    try setKeyInFile(allocator, io, global_cfg, "thinking", "true");
    const loaded = try load(allocator, io, .{ .cwd = repo, .global_dir = global });
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), loaded.container_profiles.len);
    try std.testing.expectEqualStrings("trusted:latest", loaded.container_profiles[0].image);
    try std.testing.expectEqualStrings("podman", loaded.container_profiles[0].runtime);
    try std.testing.expectEqual(.none, loaded.container_profiles[0].network);
    const project_only = try load(allocator, io, .{ .cwd = repo });
    defer project_only.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), project_only.container_profiles.len);
}
