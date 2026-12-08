const std = @import("std");
const instructions = @import("instructions.zig");
const instructions_mod = @import("instructions.zig");

pub const max_skill_bytes: usize = 128 * 1024;
const max_scan_depth: usize = 3;
const max_description_preview_bytes: usize = 240;

pub const Scope = enum {
    global,
    area,
    project,
    extra,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .global => "global",
            .area => "area",
            .project => "project",
            .extra => "extra",
        };
    }
};

pub const Source = enum {
    user_agents,
    user_simplex,
    area_skills,
    project_agents,
    project_simplex,
    extra,

    pub fn scope(self: Source) Scope {
        return switch (self) {
            .user_agents, .user_simplex => .global,
            .area_skills => .area,
            .project_agents, .project_simplex => .project,
            .extra => .extra,
        };
    }

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .user_agents => "global/.agents",
            .user_simplex => "global/.simplex",
            .area_skills => "area/skills",
            .project_agents => "project/.agents",
            .project_simplex => "project/.simplex",
            .extra => "extra",
        };
    }
};

pub const Skill = struct {
    name: []u8,
    description: []u8,
    file_path: []u8,
    base_dir: []u8,
    source: Source,
    license: ?[]u8 = null,
    compatibility: ?[]u8 = null,
    allowed_tools: ?[]u8 = null,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    disable_model_invocation: bool = false,
    user_invocable: bool = true,

    pub fn deinit(self: Skill, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.file_path);
        allocator.free(self.base_dir);
        if (self.license) |v| allocator.free(v);
        if (self.compatibility) |v| allocator.free(v);
        if (self.allowed_tools) |v| allocator.free(v);
        if (self.model) |v| allocator.free(v);
        if (self.effort) |v| allocator.free(v);
    }
};

pub const Catalog = struct {
    items: []Skill = &.{},

    pub fn deinit(self: Catalog, allocator: std.mem.Allocator) void {
        for (self.items) |skill| skill.deinit(allocator);
        if (self.items.len > 0) allocator.free(self.items);
    }

    pub fn find(self: Catalog, name: []const u8) ?Skill {
        for (self.items) |skill| {
            if (std.mem.eql(u8, skill.name, name)) return skill;
        }
        for (self.items) |skill| {
            if (std.ascii.eqlIgnoreCase(skill.name, name)) return skill;
        }
        return null;
    }
};

pub const DiscoverOptions = struct {
    cwd: []const u8,
    home_dir: ?[]const u8 = null,
    simplex_home_dir: ?[]const u8 = null,
    extra_dirs: []const []const u8 = &.{},
};

pub const OwnedDiscoverOptions = struct {
    cwd: []u8,
    home_dir: ?[]u8 = null,
    simplex_home_dir: ?[]u8 = null,
    extra_dirs: []const []const u8 = &.{},

    pub fn clone(allocator: std.mem.Allocator, options: DiscoverOptions) error{OutOfMemory}!OwnedDiscoverOptions {
        const cwd = try allocator.dupe(u8, options.cwd);
        errdefer allocator.free(cwd);
        const home_dir = if (options.home_dir) |h|
            (if (h.len > 0) try allocator.dupe(u8, h) else null)
        else
            null;
        errdefer if (home_dir) |h| allocator.free(h);
        const simplex_home_dir = if (options.simplex_home_dir) |sh|
            (if (sh.len > 0) try allocator.dupe(u8, sh) else null)
        else
            null;
        errdefer if (simplex_home_dir) |sh| allocator.free(sh);

        var extra_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (extra_list.items) |item| allocator.free(item);
            extra_list.deinit(allocator);
        }
        for (options.extra_dirs) |dir| {
            const trimmed = std.mem.trim(u8, dir, " \t\r\n");
            if (trimmed.len > 0) {
                try extra_list.ensureUnusedCapacity(allocator, 1);
                extra_list.appendAssumeCapacity(try allocator.dupe(u8, trimmed));
            }
        }
        return .{
            .cwd = cwd,
            .home_dir = home_dir,
            .simplex_home_dir = simplex_home_dir,
            .extra_dirs = try extra_list.toOwnedSlice(allocator),
        };
    }

    pub fn fromPath(
        allocator: std.mem.Allocator,
        cwd: []const u8,
        environ_map: *const std.process.Environ.Map,
    ) error{OutOfMemory}!OwnedDiscoverOptions {
        const home = environ_map.get("HOME");
        const simplex_home = try instructions_mod.resolveGlobalDir(allocator, environ_map);
        defer if (simplex_home) |dir| allocator.free(dir);

        var extra_list: std.ArrayList([]const u8) = .empty;
        defer extra_list.deinit(allocator);
        if (environ_map.get("SIMPLEX_SKILLS_DIRS")) |raw_extra| {
            var it = std.mem.splitScalar(u8, raw_extra, ':');
            while (it.next()) |piece| {
                const trimmed = std.mem.trim(u8, piece, " \t\r\n");
                if (trimmed.len > 0) try extra_list.append(allocator, trimmed);
            }
        }

        return clone(allocator, .{
            .cwd = cwd,
            .home_dir = if (home) |h| (if (h.len > 0) h else null) else null,
            .simplex_home_dir = simplex_home,
            .extra_dirs = extra_list.items,
        });
    }

    pub fn deinit(self: OwnedDiscoverOptions, allocator: std.mem.Allocator) void {
        allocator.free(self.cwd);
        if (self.home_dir) |h| allocator.free(h);
        if (self.simplex_home_dir) |sh| allocator.free(sh);
        for (self.extra_dirs) |dir| allocator.free(dir);
        if (self.extra_dirs.len > 0) allocator.free(self.extra_dirs);
    }

    pub fn asOptions(self: *const OwnedDiscoverOptions) DiscoverOptions {
        return .{
            .cwd = self.cwd,
            .home_dir = self.home_dir,
            .simplex_home_dir = self.simplex_home_dir,
            .extra_dirs = self.extra_dirs,
        };
    }
};

pub const ParsedSkillDoc = struct {
    name: ?[]u8 = null,
    description: ?[]u8 = null,
    license: ?[]u8 = null,
    compatibility: ?[]u8 = null,
    allowed_tools: ?[]u8 = null,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    disable_model_invocation: bool = false,
    user_invocable: bool = true,
    body_start: usize = 0,

    pub fn deinit(self: ParsedSkillDoc, allocator: std.mem.Allocator) void {
        if (self.name) |v| allocator.free(v);
        if (self.description) |v| allocator.free(v);
        if (self.license) |v| allocator.free(v);
        if (self.compatibility) |v| allocator.free(v);
        if (self.allowed_tools) |v| allocator.free(v);
        if (self.model) |v| allocator.free(v);
        if (self.effort) |v| allocator.free(v);
    }
};

pub const SkillCommand = union(enum) {
    list: []const u8,
    invoke: struct {
        name: []const u8,
        args: []const u8,
    },
};

pub fn parseSkillCommand(input: []const u8) ?SkillCommand {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;

    const split_idx = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const head = trimmed[1..split_idx];
    const rest = std.mem.trim(u8, trimmed[split_idx..], " \t\r\n");

    if (std.ascii.eqlIgnoreCase(head, "skills")) {
        return .{ .list = rest };
    }
    if (std.ascii.eqlIgnoreCase(head, "skill")) {
        if (rest.len == 0) return .{ .list = "" };
        const arg_split = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
        const first = rest[0..arg_split];
        const after = std.mem.trim(u8, rest[arg_split..], " \t\r\n");
        if (std.ascii.eqlIgnoreCase(first, "list")) return .{ .list = after };
        return .{ .invoke = .{ .name = first, .args = after } };
    }
    if (head.len >= 6 and std.ascii.eqlIgnoreCase(head[0..6], "skill:")) {
        const name = head[6..];
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "list")) return .{ .list = rest };
        return .{ .invoke = .{ .name = name, .args = rest } };
    }
    return null;
}

pub fn discoverForWorkspace(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) !Catalog {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    return discoverForPath(allocator, io, cwd_buf[0..cwd_len], environ_map);
}

pub fn discoverForPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    environ_map: *const std.process.Environ.Map,
) !Catalog {
    const owned = try OwnedDiscoverOptions.fromPath(allocator, cwd, environ_map);
    defer owned.deinit(allocator);
    return discover(allocator, io, owned.asOptions());
}

pub fn fingerprint(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: DiscoverOptions,
) error{OutOfMemory}!u64 {
    var state: FingerprintState = .{};

    if (options.home_dir) |home| {
        const user_agents = try std.fs.path.join(allocator, &.{ home, ".agents", "skills" });
        defer allocator.free(user_agents);
        try fingerprintSkillsRoot(allocator, io, user_agents, 1, &state);
    }

    if (options.simplex_home_dir) |simplex_home| {
        const user_simplex = try std.fs.path.join(allocator, &.{ simplex_home, "skills" });
        defer allocator.free(user_simplex);
        try fingerprintSkillsRoot(allocator, io, user_simplex, 2, &state);
    }

    const project_dirs = try instructions.collectProjectDirs(allocator, io, options.cwd);
    defer {
        for (project_dirs) |dir| allocator.free(dir);
        if (project_dirs.len > 0) allocator.free(project_dirs);
    }

    for (project_dirs) |dir| {
        const proj_agents = try std.fs.path.join(allocator, &.{ dir, ".agents", "skills" });
        defer allocator.free(proj_agents);
        try fingerprintSkillsRoot(allocator, io, proj_agents, 3, &state);

        const proj_simplex = try std.fs.path.join(allocator, &.{ dir, ".simplex", "skills" });
        defer allocator.free(proj_simplex);
        try fingerprintSkillsRoot(allocator, io, proj_simplex, 4, &state);

        const direct_skills = try std.fs.path.join(allocator, &.{ dir, "skills" });
        defer allocator.free(direct_skills);
        try fingerprintSkillsRoot(allocator, io, direct_skills, 5, &state);
    }

    for (options.extra_dirs) |extra_dir| {
        const resolved = try resolveAbsoluteDir(allocator, io, options.cwd, extra_dir);
        defer if (resolved) |p| allocator.free(p);
        if (resolved) |dir_path| {
            const direct_file = try std.fs.path.join(allocator, &.{ dir_path, "SKILL.md" });
            defer allocator.free(direct_file);
            if (statSkillFile(io, direct_file)) |st| {
                state.mixEntry(7, direct_file, st);
            } else {
                try fingerprintSkillsRoot(allocator, io, dir_path, 6, &state);
            }
        } else {
            state.mixEntry(6, extra_dir, null);
        }
    }

    return state.finish();
}

pub fn discover(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: DiscoverOptions,
) !Catalog {
    var by_name: std.StringArrayHashMapUnmanaged(Skill) = .empty;
    defer {
        for (by_name.values()) |skill| skill.deinit(allocator);
        by_name.deinit(allocator);
    }

    if (options.home_dir) |home| {
        const user_agents = try std.fs.path.join(allocator, &.{ home, ".agents", "skills" });
        defer allocator.free(user_agents);
        try scanSkillsRoot(allocator, io, user_agents, .user_agents, &by_name);
    }

    if (options.simplex_home_dir) |simplex_home| {
        const user_simplex = try std.fs.path.join(allocator, &.{ simplex_home, "skills" });
        defer allocator.free(user_simplex);
        try scanSkillsRoot(allocator, io, user_simplex, .user_simplex, &by_name);
    }

    const project_dirs = try instructions.collectProjectDirs(allocator, io, options.cwd);
    defer {
        for (project_dirs) |dir| allocator.free(dir);
        allocator.free(project_dirs);
    }

    for (project_dirs) |dir| {
        const proj_agents = try std.fs.path.join(allocator, &.{ dir, ".agents", "skills" });
        defer allocator.free(proj_agents);
        try scanSkillsRoot(allocator, io, proj_agents, .project_agents, &by_name);

        const proj_simplex = try std.fs.path.join(allocator, &.{ dir, ".simplex", "skills" });
        defer allocator.free(proj_simplex);
        try scanSkillsRoot(allocator, io, proj_simplex, .project_simplex, &by_name);

        const direct_skills = try std.fs.path.join(allocator, &.{ dir, "skills" });
        defer allocator.free(direct_skills);
        try scanSkillsRoot(allocator, io, direct_skills, .area_skills, &by_name);
    }

    for (options.extra_dirs) |extra_dir| {
        const resolved = try resolveAbsoluteDir(allocator, io, options.cwd, extra_dir);
        defer if (resolved) |p| allocator.free(p);
        if (resolved) |dir_path| {
            if (!try loadDirectSkillDir(allocator, io, dir_path, .extra, &by_name)) {
                try scanSkillsRoot(allocator, io, dir_path, .extra, &by_name);
            }
        }
    }

    const count = by_name.count();
    if (count == 0) return .{};

    const out = try allocator.alloc(Skill, count);
    for (by_name.values(), 0..) |skill, idx| {
        out[idx] = skill;
    }
    by_name.clearRetainingCapacity();

    std.mem.sort(Skill, out, {}, struct {
        fn lessThan(_: void, a: Skill, b: Skill) bool {
            return std.ascii.orderIgnoreCase(a.name, b.name) == .lt;
        }
    }.lessThan);

    return .{ .items = out };
}

pub fn discoverInPlaceDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    place_dir: []const u8,
    is_area: bool,
) !Catalog {
    var by_name: std.StringArrayHashMapUnmanaged(Skill) = .empty;
    defer {
        for (by_name.values()) |skill| skill.deinit(allocator);
        by_name.deinit(allocator);
    }

    const agents_skills = try std.fs.path.join(allocator, &.{ place_dir, ".agents", "skills" });
    defer allocator.free(agents_skills);
    try scanSkillsRoot(allocator, io, agents_skills, .project_agents, &by_name);

    const simplex_skills = try std.fs.path.join(allocator, &.{ place_dir, ".simplex", "skills" });
    defer allocator.free(simplex_skills);
    try scanSkillsRoot(allocator, io, simplex_skills, .project_simplex, &by_name);

    if (is_area) {
        const direct_skills = try std.fs.path.join(allocator, &.{ place_dir, "skills" });
        defer allocator.free(direct_skills);
        try scanSkillsRoot(allocator, io, direct_skills, .area_skills, &by_name);
    }

    const count = by_name.count();
    if (count == 0) return .{};

    const out = try allocator.alloc(Skill, count);
    for (by_name.values(), 0..) |skill, idx| {
        out[idx] = skill;
    }
    by_name.clearRetainingCapacity();

    std.mem.sort(Skill, out, {}, struct {
        fn lessThan(_: void, a: Skill, b: Skill) bool {
            return std.ascii.orderIgnoreCase(a.name, b.name) == .lt;
        }
    }.lessThan);

    return .{ .items = out };
}

pub fn formatPromptInventory(
    allocator: std.mem.Allocator,
    catalog: Catalog,
) error{OutOfMemory}!?[]u8 {
    var model_visible: usize = 0;
    for (catalog.items) |skill| {
        if (!skill.disable_model_invocation) model_visible += 1;
    }
    if (model_visible == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(
        allocator,
        "The following skills provide specialized instructions for specific tasks. " ++
            "When a task matches a skill description, read its SKILL.md at the given location before proceeding unless its full contents are already injected inline in a <skill> block. " ++
            "Users may also invoke skills directly with /skill:<name> [prompt].\n\n" ++
            "<available_skills>\n",
    );

    for (catalog.items) |skill| {
        if (skill.disable_model_invocation) continue;
        try out.appendSlice(allocator, "  <skill>\n    <name>");
        try appendXmlEscaped(allocator, &out, skill.name);
        try out.appendSlice(allocator, "</name>\n    <description>");
        const clipped = instructions.truncateUtf8(skill.description, max_description_preview_bytes);
        try appendXmlEscaped(allocator, &out, clipped);
        if (clipped.len < skill.description.len) try out.appendSlice(allocator, "...");
        try out.appendSlice(allocator, "</description>\n    <location>");
        try appendXmlEscaped(allocator, &out, skill.file_path);
        try out.appendSlice(allocator, "</location>\n  </skill>\n");
    }

    try out.appendSlice(allocator, "</available_skills>");
    return try out.toOwnedSlice(allocator);
}

pub fn formatSkillList(
    allocator: std.mem.Allocator,
    catalog: Catalog,
    filter: []const u8,
) error{OutOfMemory}![]u8 {
    const trimmed = std.mem.trim(u8, filter, " \t\r\n");
    var matched: std.ArrayList(Skill) = .empty;
    defer matched.deinit(allocator);

    for (catalog.items) |skill| {
        if (!skill.user_invocable) continue;
        if (!matchesFilter(skill, trimmed)) continue;
        try matched.append(allocator, skill);
    }

    if (matched.items.len == 0) {
        if (trimmed.len > 0) {
            return std.fmt.allocPrint(
                allocator,
                "No skills matching \"{s}\". Run /skills to list all discovered skills.",
                .{trimmed},
            );
        }
        return allocator.dupe(
            u8,
            "No SKILL.md skills found.\n" ++
                "Add skills in .simplex/skills/<name>/SKILL.md, .agents/skills/<name>/SKILL.md, ~/.simplex/skills/<name>/SKILL.md, or ~/.agents/skills/<name>/SKILL.md.",
        );
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (trimmed.len > 0) {
        try out.print(allocator, "Skills matching \"{s}\" ({d}):\n", .{ trimmed, matched.items.len });
    } else {
        try out.print(allocator, "Skills ({d}):\n", .{matched.items.len});
    }
    for (matched.items) |skill| {
        try out.print(allocator, "  /skill:{s} [{s}]", .{ skill.name, skill.source.label() });
        if (skill.description.len > 0) {
            const clipped = instructions.truncateUtf8(skill.description, 100);
            try out.print(allocator, " - {s}", .{clipped});
            if (clipped.len < skill.description.len) try out.appendSlice(allocator, "...");
        }
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, "\nInvoke with /skill:<name> [prompt] or filter with /skills [project|global|<query>].");
    return try out.toOwnedSlice(allocator);
}

pub fn loadNamed(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, environ_map: ?*const std.process.Environ.Map, name: []const u8) ![]u8 {
    const catalog = if (environ_map) |env|
        try discoverForPath(allocator, io, cwd, env)
    else
        try discover(allocator, io, .{ .cwd = cwd });
    defer catalog.deinit(allocator);
    return expandInvocation(allocator, io, catalog.find(name) orelse return error.UnknownHatSkill, "");
}

pub fn expandInvocation(
    allocator: std.mem.Allocator,
    io: std.Io,
    skill: Skill,
    args: []const u8,
) ![]u8 {
    const raw = (try instructions.readFileCapped(allocator, io, skill.file_path, max_skill_bytes)) orelse return error.FileNotFound;
    defer allocator.free(raw);

    const parsed = try parseFrontmatter(allocator, raw);
    defer parsed.deinit(allocator);

    const body = std.mem.trim(u8, raw[parsed.body_start..], " \t\r\n");
    const trimmed_args = std.mem.trim(u8, args, " \t\r\n");
    const has_arg_placeholder = std.mem.indexOf(u8, body, "$ARGUMENTS") != null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(
        allocator,
        "<skill name=\"{s}\" location=\"{s}\" scope=\"{s}\">\n" ++
            "The full SKILL.md instructions for \"{s}\" are already injected inline below; do not re-read SKILL.md from disk. " ++
            "Only read sibling files referenced below (relative to {s}) if needed.\n",
        .{ skill.name, skill.file_path, skill.source.label(), skill.name, skill.base_dir },
    );
    if (skill.allowed_tools) |allowed| {
        try out.print(allocator, "Allowed tools: {s}\n", .{allowed});
    }
    if (skill.compatibility) |compat| {
        try out.print(allocator, "Compatibility: {s}\n", .{compat});
    }
    try out.append(allocator, '\n');

    if (has_arg_placeholder) {
        try appendReplaced(allocator, &out, body, "$ARGUMENTS", trimmed_args);
    } else {
        try out.appendSlice(allocator, body);
    }
    try out.appendSlice(allocator, "\n</skill>");

    if (!has_arg_placeholder) {
        try out.appendSlice(allocator, "\n\n");
        if (trimmed_args.len > 0) {
            try out.appendSlice(allocator, trimmed_args);
        } else {
            try out.print(allocator, "Follow the instructions in the \"{s}\" skill above.", .{skill.name});
        }
    }

    return try out.toOwnedSlice(allocator);
}

pub fn parseFrontmatter(
    allocator: std.mem.Allocator,
    raw: []const u8,
) error{OutOfMemory}!ParsedSkillDoc {
    var result = ParsedSkillDoc{};
    errdefer result.deinit(allocator);

    var pos: usize = 0;
    const first_end = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse raw.len;
    const first_line = std.mem.trimEnd(u8, raw[pos..first_end], "\r");
    if (!std.mem.eql(u8, first_line, "---")) {
        return result;
    }
    if (first_end >= raw.len) return result;
    pos = first_end + 1;

    var close_end: ?usize = null;
    var active_block_key: ?FrontmatterBlockKey = null;
    var block_buf: std.ArrayList(u8) = .empty;
    defer block_buf.deinit(allocator);

    while (pos <= raw.len) {
        const line_end = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse raw.len;
        const line = std.mem.trimEnd(u8, raw[pos..line_end], "\r");
        const next_pos = if (line_end < raw.len) line_end + 1 else raw.len + 1;

        if (std.mem.eql(u8, line, "---")) {
            close_end = if (line_end < raw.len) line_end + 1 else raw.len;
            break;
        }

        if (active_block_key) |key| {
            if (line.len == 0 or line[0] == ' ' or line[0] == '\t') {
                const piece = std.mem.trim(u8, line, " \t");
                if (piece.len > 0) {
                    if (block_buf.items.len > 0) try block_buf.append(allocator, ' ');
                    try block_buf.appendSlice(allocator, piece);
                }
                pos = next_pos;
                continue;
            } else {
                const value = try block_buf.toOwnedSlice(allocator);
                assignBlockField(allocator, &result, key, value);
                active_block_key = null;
            }
        }

        if (line.len > 0 and line[0] != ' ' and line[0] != '\t' and line[0] != '#') {
            if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                const key = std.mem.trim(u8, line[0..colon], " \t");
                const raw_val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (parseFrontmatterBlockKey(key)) |block_key| {
                    if (isBlockScalar(raw_val)) {
                        block_buf.clearRetainingCapacity();
                        active_block_key = block_key;
                    } else if (raw_val.len > 0) {
                        try assignScalar(allocator, blockFieldSlot(&result, block_key), unquoteYamlScalar(raw_val));
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "license")) {
                    if (raw_val.len > 0) {
                        try assignScalar(allocator, &result.license, unquoteYamlScalar(raw_val));
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "model")) {
                    const val = std.mem.trim(u8, unquoteYamlScalar(raw_val), " \t");
                    if (val.len > 0) {
                        try assignScalar(allocator, &result.model, val);
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "effort")) {
                    const val = std.mem.trim(u8, unquoteYamlScalar(raw_val), " \t");
                    if (val.len > 0) {
                        try assignScalar(allocator, &result.effort, val);
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "disable-model-invocation")) {
                    result.disable_model_invocation = std.ascii.eqlIgnoreCase(unquoteYamlScalar(raw_val), "true");
                } else if (std.ascii.eqlIgnoreCase(key, "user-invocable")) {
                    result.user_invocable = !std.ascii.eqlIgnoreCase(unquoteYamlScalar(raw_val), "false");
                }
            }
        }

        pos = next_pos;
    }

    if (active_block_key) |key| {
        const value = try block_buf.toOwnedSlice(allocator);
        assignBlockField(allocator, &result, key, value);
    }

    if (close_end) |end_pos| {
        result.body_start = end_pos;
    }
    return result;
}

const FrontmatterBlockKey = enum {
    name,
    description,
    compatibility,
    allowed_tools,
};

fn parseFrontmatterBlockKey(key: []const u8) ?FrontmatterBlockKey {
    if (std.ascii.eqlIgnoreCase(key, "name")) return .name;
    if (std.ascii.eqlIgnoreCase(key, "description")) return .description;
    if (std.ascii.eqlIgnoreCase(key, "compatibility")) return .compatibility;
    if (std.ascii.eqlIgnoreCase(key, "allowed-tools")) return .allowed_tools;
    return null;
}

fn blockFieldSlot(result: *ParsedSkillDoc, key: FrontmatterBlockKey) *?[]u8 {
    return switch (key) {
        .name => &result.name,
        .description => &result.description,
        .compatibility => &result.compatibility,
        .allowed_tools => &result.allowed_tools,
    };
}

fn assignScalar(allocator: std.mem.Allocator, slot: *?[]u8, value: []const u8) error{OutOfMemory}!void {
    const copy = try allocator.dupe(u8, value);
    if (slot.*) |old| allocator.free(old);
    slot.* = copy;
}

fn assignBlockField(allocator: std.mem.Allocator, result: *ParsedSkillDoc, key: FrontmatterBlockKey, value: []u8) void {
    const slot = blockFieldSlot(result, key);
    if (slot.*) |old| allocator.free(old);
    slot.* = value;
}

const FingerprintState = struct {
    sum: u64 = 0,
    count: u64 = 0,

    fn mixEntry(self: *FingerprintState, tag: u8, path: []const u8, st: ?std.Io.File.Stat) void {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{tag});
        hasher.update(path);
        if (st) |s| {
            const kind_byte: u8 = @backingInt(s.kind);
            hasher.update(&.{ 1, kind_byte });
            hasher.update(std.mem.asBytes(&s.inode));
            hasher.update(std.mem.asBytes(&s.size));
            hasher.update(std.mem.asBytes(&s.mtime.nanoseconds));
            hasher.update(std.mem.asBytes(&s.ctime.nanoseconds));
        } else {
            hasher.update(&.{0});
        }
        self.sum +%= hasher.final();
        self.count +%= 1;
    }

    fn finish(self: FingerprintState) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&self.sum));
        hasher.update(std.mem.asBytes(&self.count));
        return hasher.final();
    }
};

fn statSkillFile(io: std.Io, path: []const u8) ?std.Io.File.Stat {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    return st;
}

fn fingerprintSkillsRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir_path: []const u8,
    source_tag: u8,
    state: *FingerprintState,
) error{OutOfMemory}!void {
    try fingerprintSkillsDirDepth(allocator, io, root_dir_path, source_tag, 0, state);
}

fn fingerprintSkillsDirDepth(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source_tag: u8,
    depth: usize,
    state: *FingerprintState,
) error{OutOfMemory}!void {
    if (depth >= max_scan_depth) return;
    const dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    state.mixEntry(source_tag, dir_path, dir.stat(io) catch null);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (shouldSkipSubdir(entry.name)) continue;

        const child_dir = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        defer allocator.free(child_dir);

        const skill_file = try std.fs.path.join(allocator, &.{ child_dir, "SKILL.md" });
        defer allocator.free(skill_file);
        if (statSkillFile(io, skill_file)) |st| {
            state.mixEntry(source_tag, skill_file, st);
            continue;
        }
        try fingerprintSkillsDirDepth(allocator, io, child_dir, source_tag, depth + 1, state);
    }
}

fn scanSkillsRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir_path: []const u8,
    source: Source,
    by_name: *std.StringArrayHashMapUnmanaged(Skill),
) error{OutOfMemory}!void {
    try scanSkillsDirDepth(allocator, io, root_dir_path, source, 0, by_name);
}

fn scanSkillsDirDepth(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: Source,
    depth: usize,
    by_name: *std.StringArrayHashMapUnmanaged(Skill),
) error{OutOfMemory}!void {
    if (depth >= max_scan_depth) return;
    const dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (shouldSkipSubdir(entry.name)) continue;

        const child_dir = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        defer allocator.free(child_dir);

        if (try loadDirectSkillDir(allocator, io, child_dir, source, by_name)) {
            continue;
        }
        try scanSkillsDirDepth(allocator, io, child_dir, source, depth + 1, by_name);
    }
}

fn shouldSkipSubdir(name: []const u8) bool {
    if (name[0] == '.') return true;
    return std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "scripts") or
        std.mem.eql(u8, name, "references") or
        std.mem.eql(u8, name, "assets");
}

fn loadDirectSkillDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: Source,
    by_name: *std.StringArrayHashMapUnmanaged(Skill),
) error{OutOfMemory}!bool {
    const skill_file = try std.fs.path.join(allocator, &.{ dir_path, "SKILL.md" });
    errdefer allocator.free(skill_file);

    const raw = (instructions.readFileCapped(allocator, io, skill_file, max_skill_bytes) catch null) orelse {
        allocator.free(skill_file);
        return false;
    };
    defer allocator.free(raw);

    const parsed = try parseFrontmatter(allocator, raw);
    defer parsed.deinit(allocator);

    const fallback_dir_name = std.fs.path.basename(dir_path);
    const skill_name = if (parsed.name) |n|
        (if (std.mem.trim(u8, n, " \t").len > 0) try allocator.dupe(u8, std.mem.trim(u8, n, " \t")) else try allocator.dupe(u8, fallback_dir_name))
    else
        try allocator.dupe(u8, fallback_dir_name);
    errdefer allocator.free(skill_name);

    const desc_raw = parsed.description orelse fallbackDescription(raw[parsed.body_start..]);
    const description = try collapseWhitespace(allocator, desc_raw);
    errdefer allocator.free(description);

    const base_dir = try allocator.dupe(u8, dir_path);
    errdefer allocator.free(base_dir);
    const license_copy = if (parsed.license) |v| try allocator.dupe(u8, v) else null;
    errdefer if (license_copy) |v| allocator.free(v);
    const compat_copy = if (parsed.compatibility) |v| try allocator.dupe(u8, v) else null;
    errdefer if (compat_copy) |v| allocator.free(v);
    const allowed_copy = if (parsed.allowed_tools) |v| try allocator.dupe(u8, v) else null;
    errdefer if (allowed_copy) |v| allocator.free(v);
    const model_copy = if (parsed.model) |v| try allocator.dupe(u8, v) else null;
    errdefer if (model_copy) |v| allocator.free(v);
    const effort_copy = if (parsed.effort) |v| try allocator.dupe(u8, v) else null;
    errdefer if (effort_copy) |v| allocator.free(v);

    const new_skill = Skill{
        .name = skill_name,
        .description = description,
        .file_path = skill_file,
        .base_dir = base_dir,
        .source = source,
        .license = license_copy,
        .compatibility = compat_copy,
        .allowed_tools = allowed_copy,
        .model = model_copy,
        .effort = effort_copy,
        .disable_model_invocation = parsed.disable_model_invocation,
        .user_invocable = parsed.user_invocable,
    };

    const gop = try by_name.getOrPut(allocator, new_skill.name);
    if (gop.found_existing) {
        const old = gop.value_ptr.*;
        gop.key_ptr.* = new_skill.name;
        gop.value_ptr.* = new_skill;
        old.deinit(allocator);
    } else {
        gop.key_ptr.* = new_skill.name;
        gop.value_ptr.* = new_skill;
    }
    return true;
}

fn resolveAbsoluteDir(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, raw_path: []const u8) error{OutOfMemory}!?[]u8 {
    const candidate = if (std.fs.path.isAbsolute(raw_path))
        try allocator.dupe(u8, raw_path)
    else
        try std.fs.path.join(allocator, &.{ cwd, raw_path });
    defer allocator.free(candidate);
    const dir = std.Io.Dir.openDirAbsolute(io, candidate, .{}) catch return null;
    defer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buf) catch return try allocator.dupe(u8, candidate);
    return try allocator.dupe(u8, buf[0..len]);
}

fn matchesFilter(skill: Skill, filter: []const u8) bool {
    if (filter.len == 0 or std.ascii.eqlIgnoreCase(filter, "all")) return true;
    if (std.ascii.eqlIgnoreCase(filter, "project") or
        std.ascii.eqlIgnoreCase(filter, "workspace") or
        std.ascii.eqlIgnoreCase(filter, "local"))
    {
        return skill.source.scope() == .project;
    }
    if (std.ascii.eqlIgnoreCase(filter, "global") or
        std.ascii.eqlIgnoreCase(filter, "user"))
    {
        return skill.source.scope() == .global;
    }
    if (std.ascii.eqlIgnoreCase(filter, "extra")) {
        return skill.source.scope() == .extra;
    }
    return containsIgnoreCase(skill.name, filter) or
        containsIgnoreCase(skill.description, filter) or
        containsIgnoreCase(skill.source.label(), filter);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn appendXmlEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    for (text) |b| {
        switch (b) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            else => try out.append(allocator, b),
        }
    }
}

fn appendReplaced(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    haystack: []const u8,
    needle: []const u8,
    replacement: []const u8,
) error{OutOfMemory}!void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |hit| {
        try out.appendSlice(allocator, haystack[pos..hit]);
        try out.appendSlice(allocator, replacement);
        pos = hit + needle.len;
    }
    try out.appendSlice(allocator, haystack[pos..]);
}

fn isBlockScalar(raw_val: []const u8) bool {
    return std.mem.eql(u8, raw_val, ">") or
        std.mem.eql(u8, raw_val, ">-") or
        std.mem.eql(u8, raw_val, "|") or
        std.mem.eql(u8, raw_val, "|-");
}

fn unquoteYamlScalar(raw: []const u8) []const u8 {
    if (raw.len >= 2) {
        if ((raw[0] == '"' and raw[raw.len - 1] == '"') or
            (raw[0] == '\'' and raw[raw.len - 1] == '\''))
        {
            return raw[1 .. raw.len - 1];
        }
    }
    return raw;
}

fn fallbackDescription(body: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r#");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn collapseWhitespace(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_space = true;
    for (text) |b| {
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            if (!in_space) {
                try out.append(allocator, ' ');
                in_space = true;
            }
        } else {
            try out.append(allocator, b);
            in_space = false;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return try out.toOwnedSlice(allocator);
}

test "parseSkillCommand recognizes /skills, /skill:list, filters, and /skill:<name> invocations" {
    try std.testing.expectEqualStrings("", parseSkillCommand("/skills").?.list);
    try std.testing.expectEqualStrings("workspace", parseSkillCommand("/skills workspace").?.list);
    try std.testing.expectEqualStrings("", parseSkillCommand("/skill").?.list);
    try std.testing.expectEqualStrings("aws", parseSkillCommand("/skill:list aws").?.list);
    try std.testing.expectEqualStrings("user", parseSkillCommand("/skill list user").?.list);

    const bare = parseSkillCommand("/skill:refactor").?.invoke;
    try std.testing.expectEqualStrings("refactor", bare.name);
    try std.testing.expectEqualStrings("", bare.args);

    const with_args = parseSkillCommand("/skill:refactor simplify src/tui/scroll.zig").?.invoke;
    try std.testing.expectEqualStrings("refactor", with_args.name);
    try std.testing.expectEqualStrings("simplify src/tui/scroll.zig", with_args.args);

    const spaced = parseSkillCommand("/skill rex list panes").?.invoke;
    try std.testing.expectEqualStrings("rex", spaced.name);
    try std.testing.expectEqualStrings("list panes", spaced.args);

    try std.testing.expect(parseSkillCommand("/help") == null);
    try std.testing.expect(parseSkillCommand("hello /skill:rex") == null);
}

test "parseFrontmatter extracts spec fields including allowed-tools, compatibility, and invocation flags" {
    const allocator = std.testing.allocator;
    const raw =
        "---\n" ++
        "name: \"my-skill\"\n" ++
        "description: >-\n" ++
        "  First line of description\n" ++
        "  second line here.\n" ++
        "license: MIT\n" ++
        "compatibility: Requires zig 0.17+\n" ++
        "allowed-tools: Bash(zig:*) Read\n" ++
        "disable-model-invocation: true\n" ++
        "user-invocable: false\n" ++
        "---\n\n" ++
        "# Instructions\n\nDo the thing.\n";

    const doc = try parseFrontmatter(allocator, raw);
    defer doc.deinit(allocator);

    try std.testing.expectEqualStrings("my-skill", doc.name.?);
    try std.testing.expectEqualStrings("First line of description second line here.", doc.description.?);
    try std.testing.expectEqualStrings("MIT", doc.license.?);
    try std.testing.expectEqualStrings("Requires zig 0.17+", doc.compatibility.?);
    try std.testing.expectEqualStrings("Bash(zig:*) Read", doc.allowed_tools.?);
    try std.testing.expect(doc.disable_model_invocation);
    try std.testing.expect(!doc.user_invocable);
    try std.testing.expectEqualStrings("# Instructions\n\nDo the thing.", std.mem.trim(u8, raw[doc.body_start..], " \t\r\n"));
}

test "discover merges .agents and .simplex across user, repo-root, nested-cwd, symlink, and extra scopes in precedence order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.agents/skills/shared");
    try tmp.dir.createDirPath(io, "home/.agents/skills/user-agents-only");
    try tmp.dir.createDirPath(io, "home/.simplex/skills/shared");
    try tmp.dir.createDirPath(io, "home/.simplex/skills/user-simplex-only");
    try tmp.dir.createDirPath(io, "ext/linked-skill");
    try tmp.dir.createDirPath(io, "extra-root/extra-skill");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.agents/skills/shared");
    try tmp.dir.createDirPath(io, "repo/.agents/skills/root-only");
    try tmp.dir.createDirPath(io, "repo/.simplex/skills/shared");
    try tmp.dir.createDirPath(io, "repo/pkg/.agents/skills/shared");
    try tmp.dir.createDirPath(io, "repo/pkg/.simplex/skills/shared");
    try tmp.dir.createDirPath(io, "repo/pkg/.simplex/skills/hidden-model");
    try tmp.dir.createDirPath(io, "repo/pkg/.simplex/skills/model-only");

    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: User agents version\n---\nUser agents body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/user-agents-only/SKILL.md",
        .data = "---\nname: user-agents-only\ndescription: Global skill with <xml> & chars\n---\nAgents body $ARGUMENTS\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.simplex/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: User simplex version\n---\nUser simplex body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.simplex/skills/user-simplex-only/SKILL.md",
        .data = "---\nname: user-simplex-only\ndescription: Global simplex skill\n---\nUser simplex only\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ext/linked-skill/SKILL.md",
        .data = "---\nname: linked-skill\ndescription: Loaded through symlink\n---\nLinked body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "extra-root/extra-skill/SKILL.md",
        .data = "---\nname: extra-skill\ndescription: From SIMPLEX_SKILLS_DIRS\n---\nExtra body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: Repo root agents version\n---\nRepo root agents body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/root-only/SKILL.md",
        .data = "---\nname: root-only\ndescription: Repo root skill\n---\nRoot body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.simplex/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: Repo root simplex version\n---\nRepo root simplex body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/pkg/.agents/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: Package agents version\n---\nPackage agents body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/pkg/.simplex/skills/shared/SKILL.md",
        .data = "---\nname: shared\ndescription: Package simplex override\nallowed-tools: Bash\n---\nPackage body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/pkg/.simplex/skills/hidden-model/SKILL.md",
        .data = "---\nname: hidden-model\ndescription: Manual only\ndisable-model-invocation: true\n---\nManual body\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/pkg/.simplex/skills/model-only/SKILL.md",
        .data = "---\nname: model-only\ndescription: Background knowledge\nuser-invocable: false\n---\nBG body\n",
    });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const link_target = try std.fs.path.join(allocator, &.{ root, "ext", "linked-skill" });
    defer allocator.free(link_target);
    try tmp.dir.symLink(io, link_target, "home/.agents/skills/linked-skill", .{ .is_directory = true });

    const home_dir = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home_dir);
    const simplex_home = try std.fs.path.join(allocator, &.{ root, "home", ".simplex" });
    defer allocator.free(simplex_home);
    const pkg_dir = try std.fs.path.join(allocator, &.{ root, "repo", "pkg" });
    defer allocator.free(pkg_dir);
    const extra_dir = try std.fs.path.join(allocator, &.{ root, "extra-root" });
    defer allocator.free(extra_dir);

    const catalog = try discover(allocator, io, .{
        .cwd = pkg_dir,
        .home_dir = home_dir,
        .simplex_home_dir = simplex_home,
        .extra_dirs = &.{extra_dir},
    });
    defer catalog.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 8), catalog.items.len);
    try std.testing.expect(catalog.find("user-agents-only") != null);
    try std.testing.expect(catalog.find("user-simplex-only") != null);
    try std.testing.expect(catalog.find("linked-skill") != null);
    try std.testing.expect(catalog.find("root-only") != null);
    try std.testing.expect(catalog.find("extra-skill") != null);

    const shared = catalog.find("shared").?;
    try std.testing.expectEqual(Source.project_simplex, shared.source);
    try std.testing.expectEqualStrings("Package simplex override", shared.description);

    const inventory = (try formatPromptInventory(allocator, catalog)).?;
    defer allocator.free(inventory);
    try std.testing.expect(std.mem.indexOf(u8, inventory, "<available_skills>") != null);
    try std.testing.expect(std.mem.indexOf(u8, inventory, "&lt;xml&gt; &amp; chars") != null);
    try std.testing.expect(std.mem.indexOf(u8, inventory, "hidden-model") == null);
    try std.testing.expect(std.mem.indexOf(u8, inventory, "model-only") != null);

    const ws_list = try formatSkillList(allocator, catalog, "workspace");
    defer allocator.free(ws_list);
    try std.testing.expect(std.mem.indexOf(u8, ws_list, "/skill:shared [project/.simplex]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws_list, "/skill:root-only [project/.agents]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws_list, "model-only") == null);
    try std.testing.expect(std.mem.indexOf(u8, ws_list, "user-agents-only") == null);

    const expanded_shared = try expandInvocation(allocator, io, shared, "focus on tests");
    defer allocator.free(expanded_shared);
    try std.testing.expect(std.mem.indexOf(u8, expanded_shared, "Allowed tools: Bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_shared, "Package body") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_shared, "focus on tests") != null);

    const expanded_args = try expandInvocation(allocator, io, catalog.find("user-agents-only").?, "my-arg");
    defer allocator.free(expanded_args);
    try std.testing.expect(std.mem.indexOf(u8, expanded_args, "Agents body my-arg") != null);
}

test "parseFrontmatter and discover parse optional model and effort fields while leaving plain skills unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const with_both =
        "---\n" ++
        "name: deep-review\n" ++
        "description: Review diffs carefully\n" ++
        "model: agy/gemini-4-neon\n" ++
        "effort: xhigh\n" ++
        "---\n" ++
        "Check invariants.\n";
    const parsed_both = try parseFrontmatter(allocator, with_both);
    defer parsed_both.deinit(allocator);
    try std.testing.expectEqualStrings("agy/gemini-4-neon", parsed_both.model.?);
    try std.testing.expectEqualStrings("xhigh", parsed_both.effort.?);

    const quoted =
        "---\n" ++
        "name: fast-lint\n" ++
        "description: Quick check\n" ++
        "model: \"reef-qwen4/qwen4-35b-a3b\"\n" ++
        "effort: 'low'\n" ++
        "---\n" ++
        "Lint body.\n";
    const parsed_quoted = try parseFrontmatter(allocator, quoted);
    defer parsed_quoted.deinit(allocator);
    try std.testing.expectEqualStrings("reef-qwen4/qwen4-35b-a3b", parsed_quoted.model.?);
    try std.testing.expectEqualStrings("low", parsed_quoted.effort.?);

    const empty_fields =
        "---\n" ++
        "name: plain\n" ++
        "description: Plain skill\n" ++
        "model:   \n" ++
        "effort: \"\"\n" ++
        "---\n" ++
        "Plain body.\n";
    const parsed_empty = try parseFrontmatter(allocator, empty_fields);
    defer parsed_empty.deinit(allocator);
    try std.testing.expect(parsed_empty.model == null);
    try std.testing.expect(parsed_empty.effort == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.simplex/skills/deep-review");
    try tmp.dir.createDirPath(io, "repo/.simplex/skills/plain");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.simplex/skills/deep-review/SKILL.md", .data = with_both });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.simplex/skills/plain/SKILL.md", .data = "---\nname: plain\ndescription: No overrides\n---\nJust follow steps.\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const repo_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "repo" });
    defer allocator.free(repo_dir);

    const catalog = try discover(allocator, io, .{ .cwd = repo_dir });
    defer catalog.deinit(allocator);

    const deep = catalog.find("deep-review").?;
    try std.testing.expectEqualStrings("agy/gemini-4-neon", deep.model.?);
    try std.testing.expectEqualStrings("xhigh", deep.effort.?);

    const plain = catalog.find("plain").?;
    try std.testing.expect(plain.model == null);
    try std.testing.expect(plain.effort == null);
}

test "fingerprint stays stable when unchanged and detects added, edited, and removed skills" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "home");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const repo_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "repo" });
    defer allocator.free(repo_dir);
    const home_dir = try std.fs.path.join(allocator, &.{ root_buf[0..root_len], "home" });
    defer allocator.free(home_dir);

    const opts = DiscoverOptions{ .cwd = repo_dir, .home_dir = home_dir };
    const fp_empty_1 = try fingerprint(allocator, io, opts);
    const fp_empty_2 = try fingerprint(allocator, io, opts);
    try std.testing.expectEqual(fp_empty_1, fp_empty_2);

    try tmp.dir.createDirPath(io, "home/.agents/skills/alpha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/alpha/SKILL.md",
        .data = "---\nname: alpha\ndescription: First skill\n---\nBody.\n",
    });
    const fp_alpha = try fingerprint(allocator, io, opts);
    try std.testing.expect(fp_alpha != fp_empty_1);
    try std.testing.expectEqual(fp_alpha, try fingerprint(allocator, io, opts));

    try tmp.dir.createDirPath(io, "repo/.agents/skills/beta");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/beta/SKILL.md",
        .data = "---\nname: beta\ndescription: Project skill\n---\nBody.\n",
    });
    const fp_both = try fingerprint(allocator, io, opts);
    try std.testing.expect(fp_both != fp_alpha);

    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/beta/SKILL.md",
        .data = "---\nname: beta\ndescription: Updated project skill description\n---\nBody v2.\n",
    });
    const fp_edited = try fingerprint(allocator, io, opts);
    try std.testing.expect(fp_edited != fp_both);

    try tmp.dir.deleteFile(io, "repo/.agents/skills/beta/SKILL.md");
    const fp_removed = try fingerprint(allocator, io, opts);
    try std.testing.expect(fp_removed != fp_edited);
}

test "OwnedDiscoverOptions.clone handles allocation failure at every step without leaking" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) error{OutOfMemory}!void {
            const extra_dirs = [_][]const u8{
                " /extra/one ",
                "   ",
                "/extra/two",
                "/extra/three",
                "/extra/four",
                "/extra/five",
                "/extra/six",
                "/extra/seven",
                "/extra/eight",
                "/extra/nine",
            };
            const owned = try OwnedDiscoverOptions.clone(allocator, .{
                .cwd = "/workspace/project",
                .home_dir = "/Users/tester",
                .simplex_home_dir = "/Users/tester/.simplex",
                .extra_dirs = &extra_dirs,
            });
            owned.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}
