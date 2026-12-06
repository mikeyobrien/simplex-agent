const std = @import("std");
const skills_mod = @import("../skills.zig");

const Allocator = std.mem.Allocator;

const max_agents_read_bytes: usize = 16 * 1024;
const max_places_json_bytes: usize = 64 * 1024;
const max_summary_bytes: usize = 140;
const max_preview_lines: usize = 5;
const max_preview_line_bytes: usize = 160;
const max_slug_bytes: usize = 64;

pub const PlaceKind = enum {
    area,
    project,

    pub fn label(self: PlaceKind) []const u8 {
        return switch (self) {
            .area => "area",
            .project => "project",
        };
    }
};

pub const PlaceSkill = struct {
    name: []u8,
    description: []u8,

    pub fn deinit(self: PlaceSkill, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
    }

    pub fn clone(self: PlaceSkill, allocator: Allocator) Allocator.Error!PlaceSkill {
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const description = try allocator.dupe(u8, self.description);
        return .{ .name = name, .description = description };
    }
};

pub const Place = struct {
    slug: []u8,
    kind: PlaceKind,
    path: []u8,
    summary: []u8,
    briefing_preview: []u8,
    skills: []PlaceSkill = &.{},
    has_agents_md: bool = false,
    has_tasks_md: bool = false,

    pub fn deinit(self: Place, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.path);
        allocator.free(self.summary);
        allocator.free(self.briefing_preview);
        for (self.skills) |skill| skill.deinit(allocator);
        if (self.skills.len > 0) allocator.free(self.skills);
    }

    pub fn clone(self: Place, allocator: Allocator) Allocator.Error!Place {
        const slug = try allocator.dupe(u8, self.slug);
        errdefer allocator.free(slug);
        const path = try allocator.dupe(u8, self.path);
        errdefer allocator.free(path);
        const summary = try allocator.dupe(u8, self.summary);
        errdefer allocator.free(summary);
        const briefing_preview = try allocator.dupe(u8, self.briefing_preview);
        errdefer allocator.free(briefing_preview);

        var cloned_skills: []PlaceSkill = &.{};
        if (self.skills.len > 0) {
            cloned_skills = try allocator.alloc(PlaceSkill, self.skills.len);
            var initialized: usize = 0;
            errdefer {
                for (cloned_skills[0..initialized]) |s| s.deinit(allocator);
                allocator.free(cloned_skills);
            }
            for (self.skills, 0..) |skill, i| {
                cloned_skills[i] = try skill.clone(allocator);
                initialized += 1;
            }
        }

        return .{
            .slug = slug,
            .kind = self.kind,
            .path = path,
            .summary = summary,
            .briefing_preview = briefing_preview,
            .skills = cloned_skills,
            .has_agents_md = self.has_agents_md,
            .has_tasks_md = self.has_tasks_md,
        };
    }
};

pub const PlaceCatalog = struct {
    places: []Place = &.{},

    pub fn deinit(self: PlaceCatalog, allocator: Allocator) void {
        for (self.places) |place| place.deinit(allocator);
        if (self.places.len > 0) allocator.free(self.places);
    }

    pub fn countKind(self: PlaceCatalog, kind: PlaceKind) usize {
        var count: usize = 0;
        for (self.places) |place| {
            if (place.kind == kind) count += 1;
        }
        return count;
    }

    pub fn find(self: PlaceCatalog, raw_query: []const u8) ?Place {
        return self.findWithKind(raw_query, null);
    }

    pub fn findWithKind(self: PlaceCatalog, raw_query: []const u8, forced_kind: ?PlaceKind) ?Place {
        const trimmed = std.mem.trim(u8, raw_query, " \t\r\n");
        if (trimmed.len == 0) return null;

        var wanted_kind: ?PlaceKind = forced_kind;
        var needle = trimmed;
        if (std.mem.startsWith(u8, trimmed, "area:")) {
            wanted_kind = .area;
            needle = trimmed["area:".len..];
        } else if (std.mem.startsWith(u8, trimmed, "project:")) {
            wanted_kind = .project;
            needle = trimmed["project:".len..];
        } else if (trimmed[0] == '@') {
            needle = trimmed[1..];
        }
        if (needle.len == 0) return null;

        for (self.places) |place| {
            if (wanted_kind != null and place.kind != wanted_kind.?) continue;
            if (std.mem.eql(u8, place.slug, needle) or std.mem.eql(u8, place.path, needle)) return place;
        }
        for (self.places) |place| {
            if (wanted_kind != null and place.kind != wanted_kind.?) continue;
            if (std.ascii.eqlIgnoreCase(place.slug, needle)) return place;
        }
        return null;
    }

    pub fn findByPath(self: PlaceCatalog, target_path: []const u8) ?Place {
        if (target_path.len == 0) return null;
        const normalized = std.mem.trimEnd(u8, target_path, "/");
        for (self.places) |place| {
            const place_path = std.mem.trimEnd(u8, place.path, "/");
            if (std.mem.eql(u8, place_path, normalized)) return place;
        }
        return null;
    }
};

pub const DiscoverOptions = struct {
    assistant_dir: ?[]const u8 = null,
    extra_project_roots: []const []const u8 = &.{},
    launch_cwd: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
};

pub const RemoveAreaAction = enum {
    unpinned,
    archived,
    deleted,
};

pub const RemoveAreaResult = struct {
    action: RemoveAreaAction,
    path: []u8,

    pub fn deinit(self: RemoveAreaResult, allocator: Allocator) void {
        allocator.free(self.path);
    }
};

pub const PinnedPlace = struct {
    slug: []u8,
    path: []u8,

    pub fn deinit(self: PinnedPlace, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.path);
    }
};

pub fn isValidSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

pub fn createArea(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    raw_slug: []const u8,
    summary_opt: ?[]const u8,
) ![]u8 {
    const slug = std.mem.trim(u8, raw_slug, " \t\r\n");
    if (!isValidSlug(slug)) return error.InvalidSlug;

    const area_dir = try std.fs.path.join(allocator, &.{ assistant_dir, "areas", slug });
    errdefer allocator.free(area_dir);
    const agents_path = try std.fs.path.join(allocator, &.{ area_dir, "AGENTS.md" });
    defer allocator.free(agents_path);

    if (std.Io.Dir.cwd().access(io, agents_path, .{})) |_| {
        return error.AreaAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const skills_dir = try std.fs.path.join(allocator, &.{ area_dir, "skills" });
    defer allocator.free(skills_dir);
    try std.Io.Dir.cwd().createDirPath(io, skills_dir);

    const trimmed_summary = if (summary_opt) |s| std.mem.trim(u8, s, " \t\r\n") else "";
    const summary_line = if (trimmed_summary.len > 0) trimmed_summary else "Ongoing domain managed with Simplex Assistant.";

    const body = try std.fmt.allocPrint(
        allocator,
        "---\nkind: area\nsummary: {s}\n---\n\n# {s}\n\n{s}\n\n## Standing facts & constraints\n- Add key hosts, preferences, vendors, or safety boundaries here.\n\n## Notes\n- Reusable workflows live in skills/<name>/SKILL.md.\n",
        .{ summary_line, slug, summary_line },
    );
    defer allocator.free(body);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents_path, .data = body });

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.openDirAbsolute(io, area_dir, .{})) |opened| {
        defer opened.close(io);
        if (opened.realPath(io, &real_buf)) |n| {
            allocator.free(area_dir);
            return try allocator.dupe(u8, real_buf[0..n]);
        } else |_| {}
    } else |_| {}
    return area_dir;
}

pub fn pinInManifest(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    kind: PlaceKind,
    raw_path: []const u8,
    slug_opt: ?[]const u8,
    home_dir: ?[]const u8,
) !PinnedPlace {
    const resolved = (try resolveRealDir(allocator, io, raw_path, home_dir)) orelse return error.DirectoryNotFound;
    errdefer allocator.free(resolved);

    const chosen_slug_slice = if (slug_opt) |s| std.mem.trim(u8, s, " \t\r\n") else std.fs.path.basename(resolved);
    if (!isValidSlug(chosen_slug_slice)) return error.InvalidSlug;

    try std.Io.Dir.cwd().createDirPath(io, assistant_dir);
    var manifest = try readManifestEntries(allocator, io, assistant_dir);
    defer manifest.deinit(allocator);

    const list = if (kind == .area) &manifest.areas else &manifest.projects;
    var updated = false;
    for (list.items) |*item| {
        if (std.ascii.eqlIgnoreCase(item.slug, chosen_slug_slice) or std.mem.eql(u8, item.path, resolved)) {
            allocator.free(item.slug);
            allocator.free(item.path);
            item.slug = try allocator.dupe(u8, chosen_slug_slice);
            item.path = try allocator.dupe(u8, resolved);
            updated = true;
            break;
        }
    }
    if (!updated) {
        const slug_copy = try allocator.dupe(u8, chosen_slug_slice);
        errdefer allocator.free(slug_copy);
        const path_copy = try allocator.dupe(u8, resolved);
        errdefer allocator.free(path_copy);
        try list.append(allocator, .{ .slug = slug_copy, .path = path_copy });
    }

    try writeManifestEntries(allocator, io, assistant_dir, manifest);

    const out_slug = try allocator.dupe(u8, chosen_slug_slice);
    errdefer allocator.free(out_slug);
    return .{ .slug = out_slug, .path = resolved };
}

pub fn unpinFromManifest(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    kind: PlaceKind,
    raw_query: []const u8,
) !?[]u8 {
    const query = std.mem.trim(u8, raw_query, " \t\r\n");
    if (query.len == 0) return null;

    var manifest = try readManifestEntries(allocator, io, assistant_dir);
    defer manifest.deinit(allocator);

    const list = if (kind == .area) &manifest.areas else &manifest.projects;
    var match_index: ?usize = null;
    for (list.items, 0..) |item, i| {
        if (std.ascii.eqlIgnoreCase(item.slug, query) or std.mem.eql(u8, item.path, query)) {
            match_index = i;
            break;
        }
    }
    const idx = match_index orelse return null;
    const removed = list.orderedRemove(idx);
    allocator.free(removed.slug);
    errdefer allocator.free(removed.path);

    try writeManifestEntries(allocator, io, assistant_dir, manifest);
    return removed.path;
}

pub fn removeArea(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    raw_slug: []const u8,
    delete_files: bool,
) !RemoveAreaResult {
    const slug = std.mem.trim(u8, raw_slug, " \t\r\n");
    if (!isValidSlug(slug)) return error.InvalidSlug;

    if (try unpinFromManifest(allocator, io, assistant_dir, .area, slug)) |unpinned_path| {
        return .{ .action = .unpinned, .path = unpinned_path };
    }

    const areas_root = try std.fs.path.join(allocator, &.{ assistant_dir, "areas" });
    defer allocator.free(areas_root);
    const area_dir = try std.fs.path.join(allocator, &.{ areas_root, slug });
    errdefer allocator.free(area_dir);

    var opened = std.Io.Dir.openDirAbsolute(io, area_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.AreaNotFound,
        else => return err,
    };
    opened.close(io);

    if (delete_files) {
        var parent = try std.Io.Dir.openDirAbsolute(io, areas_root, .{});
        defer parent.close(io);
        try parent.deleteTree(io, slug);
        return .{ .action = .deleted, .path = area_dir };
    }

    const archived_root = try std.fs.path.join(allocator, &.{ areas_root, ".archived" });
    defer allocator.free(archived_root);
    try std.Io.Dir.cwd().createDirPath(io, archived_root);

    var areas_handle = try std.Io.Dir.openDirAbsolute(io, areas_root, .{});
    defer areas_handle.close(io);
    var archived_handle = try std.Io.Dir.openDirAbsolute(io, archived_root, .{});
    defer archived_handle.close(io);

    var dest_name = try allocator.dupe(u8, slug);
    errdefer allocator.free(dest_name);
    var suffix: usize = 1;
    while (true) {
        if (archived_handle.access(io, dest_name, .{})) |_| {
            allocator.free(dest_name);
            dest_name = try std.fmt.allocPrint(allocator, "{s}-{d}", .{ slug, suffix });
            suffix += 1;
        } else |_| break;
    }
    defer allocator.free(dest_name);

    try std.Io.Dir.rename(areas_handle, slug, archived_handle, dest_name, io);
    const archived_path = try std.fs.path.join(allocator, &.{ archived_root, dest_name });
    allocator.free(area_dir);
    return .{ .action = .archived, .path = archived_path };
}

pub fn discover(
    allocator: Allocator,
    io: std.Io,
    options: DiscoverOptions,
) error{OutOfMemory}!PlaceCatalog {
    var by_path: std.StringArrayHashMapUnmanaged(Place) = .empty;
    defer {
        for (by_path.values()) |place| place.deinit(allocator);
        by_path.deinit(allocator);
    }

    const canonical_assistant_dir: ?[]u8 = if (options.assistant_dir) |dir|
        try resolveRealDir(allocator, io, dir, options.home_dir)
    else
        null;
    defer if (canonical_assistant_dir) |p| allocator.free(p);

    if (canonical_assistant_dir) |asst_dir| {
        const areas_root = try std.fs.path.join(allocator, &.{ asst_dir, "areas" });
        defer allocator.free(areas_root);
        if (std.Io.Dir.openDirAbsolute(io, areas_root, .{ .iterate = true })) |dir| {
            defer dir.close(io);
            var iter = dir.iterate();
            while (iter.next(io) catch null) |entry| {
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                if (entry.kind != .directory and entry.kind != .sym_link) continue;
                const child_raw = try std.fs.path.join(allocator, &.{ areas_root, entry.name });
                defer allocator.free(child_raw);
                const child_real = (try resolveRealDir(allocator, io, child_raw, options.home_dir)) orelse continue;
                defer allocator.free(child_real);
                try addOrSkipPlace(allocator, io, &by_path, .area, entry.name, child_real);
            }
        } else |_| {}

        const manifest_path = try std.fs.path.join(allocator, &.{ asst_dir, "places.json" });
        defer allocator.free(manifest_path);
        try loadPlacesManifest(allocator, io, manifest_path, options.home_dir, &by_path);
    }

    for (options.extra_project_roots) |raw_root| {
        if (raw_root.len == 0) continue;
        const resolved = (try resolveRealDir(allocator, io, raw_root, options.home_dir)) orelse continue;
        defer allocator.free(resolved);
        if (isInternalAssistantPath(resolved, canonical_assistant_dir)) continue;
        const slug = std.fs.path.basename(resolved);
        if (slug.len == 0) continue;
        try addOrSkipPlace(allocator, io, &by_path, .project, slug, resolved);
    }

    if (options.launch_cwd) |cwd_raw| {
        if (cwd_raw.len > 0) {
            if (try resolveRealDir(allocator, io, cwd_raw, options.home_dir)) |resolved| {
                defer allocator.free(resolved);
                if (!isInternalAssistantPath(resolved, canonical_assistant_dir)) {
                    const slug = std.fs.path.basename(resolved);
                    if (slug.len > 0) {
                        try addOrSkipPlace(allocator, io, &by_path, .project, slug, resolved);
                    }
                }
            }
        }
    }

    const count = by_path.count();
    if (count == 0) return .{};

    const out = try allocator.alloc(Place, count);
    for (by_path.values(), 0..) |place, i| {
        out[i] = place;
    }
    by_path.clearRetainingCapacity();

    std.mem.sort(Place, out, {}, struct {
        fn lessThan(_: void, a: Place, b: Place) bool {
            if (a.kind != b.kind) return a.kind == .area;
            return std.ascii.orderIgnoreCase(a.slug, b.slug) == .lt;
        }
    }.lessThan);

    return .{ .places = out };
}

pub fn formatPromptInventory(
    allocator: Allocator,
    catalog: PlaceCatalog,
    active_focus_slug: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    return formatPromptInventoryWithDir(allocator, catalog, active_focus_slug, null);
}

pub fn formatPromptInventoryWithDir(
    allocator: Allocator,
    catalog: PlaceCatalog,
    active_focus_slug: ?[]const u8,
    assistant_dir_opt: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    if (catalog.places.len == 0 and assistant_dir_opt == null) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(
        allocator,
        "## Spaces (Areas & Projects)\n" ++
            "Read <path>/AGENTS.md or <path>/skills/<name>/SKILL.md on demand via readFile() in codemode (you can read multiple Spaces in one Promise.all). " ++
            "To delegate to a Space, pass place: \"<slug>\" or its cwd to delegate.start(...).\n" ++
            "Manage Areas and Projects via bash() CLI subcommands: " ++
            "simplex-agent area list|show|new|add|rm and simplex-agent project list|show|add|rm (pass --json for structured output).\n",
    );

    if (assistant_dir_opt) |dir| {
        try out.print(allocator, "Assistant state dir: {s} (pass --assistant-dir \"{s}\" if non-default).\n", .{ dir, dir });
    }

    if (active_focus_slug) |focus| {
        if (catalog.find(focus)) |place| {
            try out.print(allocator, "\nActive soft focus lens: {s} ({s} at {s}). Other Spaces remain accessible.\n", .{
                place.slug,
                place.kind.label(),
                place.path,
            });
        }
    }

    if (catalog.countKind(.area) > 0) {
        try out.appendSlice(allocator, "\nAreas (ongoing domains):\n");
        for (catalog.places) |place| {
            if (place.kind != .area) continue;
            try appendPlacePromptLine(&out, allocator, place);
        }
    }

    if (catalog.countKind(.project) > 0) {
        try out.appendSlice(allocator, "\nProjects (bounded workspaces/repos):\n");
        for (catalog.places) |place| {
            if (place.kind != .project) continue;
            try appendPlacePromptLine(&out, allocator, place);
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn appendPlacePromptLine(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    place: Place,
) error{OutOfMemory}!void {
    try out.print(allocator, "- {s} ({s})", .{ place.slug, place.path });
    if (place.summary.len > 0) {
        try out.print(allocator, " - {s}", .{place.summary});
    }
    if (place.skills.len > 0) {
        try out.appendSlice(allocator, " [skills: ");
        for (place.skills, 0..) |skill, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, skill.name);
        }
        try out.appendSlice(allocator, "]");
    }
    try out.appendSlice(allocator, "\n");
}

pub fn formatCatalogCard(
    allocator: Allocator,
    catalog: PlaceCatalog,
    active_focus_slug: ?[]const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (catalog.places.len == 0) {
        try out.appendSlice(
            allocator,
            "No areas or projects discovered yet.\n\nCreate an area with /area new <slug> [summary] (or simplex-agent area new <slug>).",
        );
        return try out.toOwnedSlice(allocator);
    }

    if (active_focus_slug) |focus| {
        try out.print(allocator, "Active focus lens: {s} (clear with /focus clear).\n\n", .{focus});
    }

    if (catalog.countKind(.area) > 0) {
        try out.appendSlice(allocator, "Areas:\n");
        for (catalog.places) |place| {
            if (place.kind != .area) continue;
            try appendPlaceCardLine(&out, allocator, place, active_focus_slug);
        }
        try out.appendSlice(allocator, "\n");
    }

    if (catalog.countKind(.project) > 0) {
        try out.appendSlice(allocator, "Projects:\n");
        for (catalog.places) |place| {
            if (place.kind != .project) continue;
            try appendPlaceCardLine(&out, allocator, place, active_focus_slug);
        }
        try out.appendSlice(allocator, "\n");
    }

    try out.appendSlice(allocator, "Commands: /area new|rm, /project add|rm, /focus <slug|clear>, or Ctrl+T -> Spaces.");
    return try out.toOwnedSlice(allocator);
}

pub fn formatKindListText(
    allocator: Allocator,
    catalog: PlaceCatalog,
    kind: PlaceKind,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (catalog.countKind(kind) == 0) {
        const hint = if (kind == .area)
            "No areas found. Create one with: simplex-agent area new <slug> --summary \"...\"\n"
        else
            "No projects found. Add one with: simplex-agent project add <path>\n";
        try out.appendSlice(allocator, hint);
        return try out.toOwnedSlice(allocator);
    }

    for (catalog.places) |place| {
        if (place.kind != kind) continue;
        try appendPlaceCardLine(&out, allocator, place, null);
    }
    return try out.toOwnedSlice(allocator);
}

pub fn formatSinglePlaceText(allocator: Allocator, place: Place) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "{s} ({s})\nPath: {s}\n", .{ place.slug, place.kind.label(), place.path });
    if (place.summary.len > 0) {
        try out.print(allocator, "Summary: {s}\n", .{place.summary});
    }
    try out.print(allocator, "AGENTS.md: {s}\n", .{if (place.has_agents_md) "present" else "missing"});
    if (place.kind == .project) {
        try out.print(allocator, "TASKS.md: {s}\n", .{if (place.has_tasks_md) "present" else "missing"});
    }
    if (place.skills.len > 0) {
        try out.appendSlice(allocator, "Skills:\n");
        for (place.skills) |skill| {
            if (skill.description.len > 0) {
                try out.print(allocator, "  - {s}: {s}\n", .{ skill.name, skill.description });
            } else {
                try out.print(allocator, "  - {s}\n", .{skill.name});
            }
        }
    } else {
        try out.appendSlice(allocator, "Skills: none\n");
    }
    return try out.toOwnedSlice(allocator);
}

pub fn formatPlacesJson(
    allocator: Allocator,
    catalog: PlaceCatalog,
    kind_filter: ?PlaceKind,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "[");
    var written: usize = 0;
    for (catalog.places) |place| {
        if (kind_filter != null and place.kind != kind_filter.?) continue;
        if (written > 0) try out.appendSlice(allocator, ",");
        try appendPlaceJson(&out, allocator, place);
        written += 1;
    }
    try out.appendSlice(allocator, "]\n");
    return try out.toOwnedSlice(allocator);
}

pub fn formatSinglePlaceJson(allocator: Allocator, place: Place) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendPlaceJson(&out, allocator, place);
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

fn appendPlaceJson(out: *std.ArrayList(u8), allocator: Allocator, place: Place) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "{\"slug\":");
    try appendJsonString(out, allocator, place.slug);
    try out.appendSlice(allocator, ",\"kind\":");
    try appendJsonString(out, allocator, place.kind.label());
    try out.appendSlice(allocator, ",\"path\":");
    try appendJsonString(out, allocator, place.path);
    try out.appendSlice(allocator, ",\"summary\":");
    try appendJsonString(out, allocator, place.summary);
    try out.print(allocator, ",\"has_agents_md\":{s},\"has_tasks_md\":{s},\"skills\":[", .{
        if (place.has_agents_md) "true" else "false",
        if (place.has_tasks_md) "true" else "false",
    });
    for (place.skills, 0..) |skill, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try appendJsonString(out, allocator, skill.name);
        try out.appendSlice(allocator, ",\"description\":");
        try appendJsonString(out, allocator, skill.description);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) error{OutOfMemory}!void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, text, .{});
    defer allocator.free(encoded);
    try out.appendSlice(allocator, encoded);
}

fn appendPlaceCardLine(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    place: Place,
    active_focus_slug: ?[]const u8,
) error{OutOfMemory}!void {
    const is_focused = if (active_focus_slug) |f| std.ascii.eqlIgnoreCase(f, place.slug) else false;
    try out.print(allocator, "- {s}{s} ({s})", .{
        if (is_focused) "* " else "",
        place.slug,
        place.path,
    });
    if (place.summary.len > 0) {
        try out.print(allocator, ": {s}", .{place.summary});
    }
    if (place.skills.len > 0) {
        try out.appendSlice(allocator, " [skills: ");
        for (place.skills, 0..) |skill, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, skill.name);
        }
        try out.appendSlice(allocator, "]");
    }
    try out.appendSlice(allocator, "\n");
}

pub fn formatFocusPreamble(allocator: Allocator, place: Place) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "[Soft focus lens: {s} \"{s}\" at {s}. Read its AGENTS.md or skills on demand via readFile() when helpful; all other Spaces remain accessible.]\n\n",
        .{ place.kind.label(), place.slug, place.path },
    );
}

const ManifestEntries = struct {
    areas: std.ArrayList(PinnedPlace) = .empty,
    projects: std.ArrayList(PinnedPlace) = .empty,

    fn deinit(self: *ManifestEntries, allocator: Allocator) void {
        for (self.areas.items) |item| item.deinit(allocator);
        self.areas.deinit(allocator);
        for (self.projects.items) |item| item.deinit(allocator);
        self.projects.deinit(allocator);
    }
};

fn readManifestEntries(allocator: Allocator, io: std.Io, assistant_dir: []const u8) error{OutOfMemory}!ManifestEntries {
    var result: ManifestEntries = .{};
    errdefer result.deinit(allocator);

    const manifest_path = try std.fs.path.join(allocator, &.{ assistant_dir, "places.json" });
    defer allocator.free(manifest_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .limited(max_places_json_bytes)) catch return result;
    defer allocator.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return result;
    defer parsed.deinit();
    if (parsed.value != .object) return result;

    const specs = [_]struct { key: []const u8, list: *std.ArrayList(PinnedPlace) }{
        .{ .key = "areas", .list = &result.areas },
        .{ .key = "projects", .list = &result.projects },
    };
    for (specs) |spec| {
        const arr_val = parsed.value.object.get(spec.key) orelse continue;
        if (arr_val != .array) continue;
        for (arr_val.array.items) |item| {
            if (item != .object) continue;
            const path_val = item.object.get("path") orelse continue;
            if (path_val != .string or path_val.string.len == 0) continue;
            const slug_raw = if (item.object.get("slug")) |sv|
                (if (sv == .string and sv.string.len > 0) sv.string else std.fs.path.basename(path_val.string))
            else
                std.fs.path.basename(path_val.string);
            if (slug_raw.len == 0) continue;
            const slug_copy = try allocator.dupe(u8, slug_raw);
            errdefer allocator.free(slug_copy);
            const path_copy = try allocator.dupe(u8, path_val.string);
            errdefer allocator.free(path_copy);
            try spec.list.append(allocator, .{ .slug = slug_copy, .path = path_copy });
        }
    }
    return result;
}

fn writeManifestEntries(allocator: Allocator, io: std.Io, assistant_dir: []const u8, manifest: ManifestEntries) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.appendSlice(allocator, "{\n  \"areas\": [");
    for (manifest.areas.items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(allocator, ",");
        try out.appendSlice(allocator, "\n    {\"slug\": ");
        try appendJsonString(&out, allocator, item.slug);
        try out.appendSlice(allocator, ", \"path\": ");
        try appendJsonString(&out, allocator, item.path);
        try out.appendSlice(allocator, "}");
    }
    if (manifest.areas.items.len > 0) try out.appendSlice(allocator, "\n  ");
    try out.appendSlice(allocator, "],\n  \"projects\": [");
    for (manifest.projects.items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(allocator, ",");
        try out.appendSlice(allocator, "\n    {\"slug\": ");
        try appendJsonString(&out, allocator, item.slug);
        try out.appendSlice(allocator, ", \"path\": ");
        try appendJsonString(&out, allocator, item.path);
        try out.appendSlice(allocator, "}");
    }
    if (manifest.projects.items.len > 0) try out.appendSlice(allocator, "\n  ");
    try out.appendSlice(allocator, "]\n}\n");

    var dir = try std.Io.Dir.openDirAbsolute(io, assistant_dir, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "places.json.tmp", .data = out.items });
    try std.Io.Dir.rename(dir, "places.json.tmp", dir, "places.json", io);
}

fn isInternalAssistantPath(candidate: []const u8, assistant_dir_opt: ?[]const u8) bool {
    const asst = assistant_dir_opt orelse return false;
    const norm_cand = std.mem.trimEnd(u8, candidate, "/");
    const norm_asst = std.mem.trimEnd(u8, asst, "/");
    if (std.mem.eql(u8, norm_cand, norm_asst)) return true;
    if (norm_cand.len > norm_asst.len and std.mem.startsWith(u8, norm_cand, norm_asst) and norm_cand[norm_asst.len] == '/') {
        return true;
    }
    return false;
}

fn resolveRealDir(allocator: Allocator, io: std.Io, raw_path: []const u8, home_dir: ?[]const u8) error{OutOfMemory}!?[]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return null;

    var expanded: ?[]u8 = null;
    defer if (expanded) |p| allocator.free(p);
    const target = if (std.mem.startsWith(u8, trimmed, "~/")) blk: {
        const home = home_dir orelse return null;
        expanded = try std.fs.path.join(allocator, &.{ home, trimmed[2..] });
        break :blk expanded.?;
    } else trimmed;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const opened = if (std.fs.path.isAbsolute(target))
        std.Io.Dir.openDirAbsolute(io, target, .{}) catch return null
    else
        std.Io.Dir.cwd().openDir(io, target, .{}) catch return null;
    defer opened.close(io);
    const len = opened.realPath(io, &buf) catch return null;
    return try allocator.dupe(u8, buf[0..len]);
}

fn addOrSkipPlace(
    allocator: Allocator,
    io: std.Io,
    by_path: *std.StringArrayHashMapUnmanaged(Place),
    kind: PlaceKind,
    slug_raw: []const u8,
    canonical_path: []const u8,
) error{OutOfMemory}!void {
    if (by_path.contains(canonical_path)) return;

    const place = try inspectPlace(allocator, io, kind, slug_raw, canonical_path);
    errdefer place.deinit(allocator);
    try by_path.put(allocator, place.path, place);
}

fn inspectPlace(
    allocator: Allocator,
    io: std.Io,
    kind: PlaceKind,
    slug_raw: []const u8,
    canonical_path: []const u8,
) error{OutOfMemory}!Place {
    const slug = try allocator.dupe(u8, slug_raw);
    errdefer allocator.free(slug);
    const path = try allocator.dupe(u8, canonical_path);
    errdefer allocator.free(path);

    const agents_path = try std.fs.path.join(allocator, &.{ canonical_path, "AGENTS.md" });
    defer allocator.free(agents_path);
    const tasks_path = try std.fs.path.join(allocator, &.{ canonical_path, "TASKS.md" });
    defer allocator.free(tasks_path);

    const has_tasks_md = if (std.Io.Dir.cwd().access(io, tasks_path, .{})) true else |_| false;

    var has_agents_md = false;
    var summary: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(summary);
    var briefing_preview: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(briefing_preview);

    if (std.Io.Dir.cwd().readFileAlloc(io, agents_path, allocator, .limited(max_agents_read_bytes))) |bytes| {
        defer allocator.free(bytes);
        has_agents_md = true;
        const parsed = try extractBriefing(allocator, bytes);
        allocator.free(summary);
        allocator.free(briefing_preview);
        summary = parsed.summary;
        briefing_preview = parsed.preview;
    } else |_| {}

    var place_skills: []PlaceSkill = &.{};
    if (skills_mod.discoverInPlaceDir(allocator, io, canonical_path, kind == .area)) |skill_cat| {
        defer skill_cat.deinit(allocator);
        if (skill_cat.items.len > 0) {
            place_skills = try allocator.alloc(PlaceSkill, skill_cat.items.len);
            var initialized: usize = 0;
            errdefer {
                for (place_skills[0..initialized]) |s| s.deinit(allocator);
                allocator.free(place_skills);
            }
            for (skill_cat.items, 0..) |item, i| {
                const name = try allocator.dupe(u8, item.name);
                errdefer allocator.free(name);
                const desc = try allocator.dupe(u8, item.description);
                place_skills[i] = .{ .name = name, .description = desc };
                initialized += 1;
            }
        }
    } else |_| {}

    return .{
        .slug = slug,
        .kind = kind,
        .path = path,
        .summary = summary,
        .briefing_preview = briefing_preview,
        .skills = place_skills,
        .has_agents_md = has_agents_md,
        .has_tasks_md = has_tasks_md,
    };
}

const ExtractedBriefing = struct {
    summary: []u8,
    preview: []u8,
};

fn extractBriefing(allocator: Allocator, text: []const u8) error{OutOfMemory}!ExtractedBriefing {
    var body = text;
    var fm_summary: ?[]const u8 = null;

    if (std.mem.startsWith(u8, text, "---\n") or std.mem.startsWith(u8, text, "---\r\n")) {
        const start = if (std.mem.startsWith(u8, text, "---\r\n")) @as(usize, 5) else @as(usize, 4);
        var pos = start;
        while (pos < text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
            const line = std.mem.trimEnd(u8, text[pos..nl], "\r");
            if (std.mem.eql(u8, line, "---")) {
                body = if (nl < text.len) text[nl + 1 ..] else "";
                break;
            }
            if (std.mem.startsWith(u8, line, "summary:")) {
                const val = std.mem.trim(u8, line["summary:".len..], " \t\"'");
                if (val.len > 0) fm_summary = val;
            }
            pos = if (nl < text.len) nl + 1 else text.len;
        }
    }

    var first_prose: ?[]const u8 = null;
    var preview_buf: std.ArrayList(u8) = .empty;
    errdefer preview_buf.deinit(allocator);
    var preview_lines: usize = 0;

    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "```")) continue;

        if (first_prose == null and line[0] != '#' and !std.mem.startsWith(u8, line, "---")) {
            first_prose = std.mem.trimStart(u8, line, "-* ");
        }

        if (preview_lines < max_preview_lines) {
            if (preview_lines > 0) try preview_buf.append(allocator, '\n');
            const clipped = clipUtf8(line, max_preview_line_bytes);
            try preview_buf.appendSlice(allocator, clipped);
            preview_lines += 1;
        }
    }

    const chosen = fm_summary orelse first_prose orelse "";
    const summary = try allocator.dupe(u8, clipUtf8(chosen, max_summary_bytes));
    errdefer allocator.free(summary);
    const preview = try preview_buf.toOwnedSlice(allocator);
    return .{ .summary = summary, .preview = preview };
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) : (end -= 1) {}
    return text[0..end];
}

fn loadPlacesManifest(
    allocator: Allocator,
    io: std.Io,
    manifest_path: []const u8,
    home_dir: ?[]const u8,
    by_path: *std.StringArrayHashMapUnmanaged(Place),
) error{OutOfMemory}!void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .limited(max_places_json_bytes)) catch return;
    defer allocator.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;

    const specs = [_]struct { key: []const u8, kind: PlaceKind }{
        .{ .key = "areas", .kind = .area },
        .{ .key = "projects", .kind = .project },
    };
    for (specs) |spec| {
        const arr_val = parsed.value.object.get(spec.key) orelse continue;
        if (arr_val != .array) continue;
        for (arr_val.array.items) |item| {
            if (item != .object) continue;
            const path_val = item.object.get("path") orelse continue;
            if (path_val != .string or path_val.string.len == 0) continue;
            const resolved = (try resolveRealDir(allocator, io, path_val.string, home_dir)) orelse continue;
            defer allocator.free(resolved);
            const slug = if (item.object.get("slug")) |sv|
                (if (sv == .string and sv.string.len > 0) sv.string else std.fs.path.basename(resolved))
            else
                std.fs.path.basename(resolved);
            if (slug.len == 0) continue;
            try addOrSkipPlace(allocator, io, by_path, spec.kind, slug, resolved);
        }
    }
}

test "discover finds auto-created areas, places.json entries, lazy skills, and emits Tier-0 index without skill bodies" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const asst_dir = try std.fs.path.join(allocator, &.{ root, "assistant" });
    defer allocator.free(asst_dir);
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "simple-agent" });
    defer allocator.free(repo_dir);
    const ext_area_dir = try std.fs.path.join(allocator, &.{ root, "obsidian-home" });
    defer allocator.free(ext_area_dir);

    try std.Io.Dir.cwd().createDirPath(io, repo_dir);
    try std.Io.Dir.cwd().createDirPath(io, ext_area_dir);

    const created_path = try createArea(allocator, io, asst_dir, "homelab", "Proxmox cluster and Tailscale");
    defer allocator.free(created_path);

    const skill_dir = try std.fs.path.join(allocator, &.{ created_path, "skills", "backup-check" });
    defer allocator.free(skill_dir);
    try std.Io.Dir.cwd().createDirPath(io, skill_dir);
    const skill_file = try std.fs.path.join(allocator, &.{ skill_dir, "SKILL.md" });
    defer allocator.free(skill_file);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = skill_file,
        .data = "---\nname: backup-check\ndescription: Verify nightly PBS snapshots\n---\n\nSECRET_SKILL_BODY_SHOULD_NOT_BE_IN_TIER0_PROMPT\n",
    });

    const ext_agents = try std.fs.path.join(allocator, &.{ ext_area_dir, "AGENTS.md" });
    defer allocator.free(ext_agents);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ext_agents, .data = "# Home\nHouse maintenance and vendors.\n" });

    const pinned = try pinInManifest(allocator, io, asst_dir, .area, ext_area_dir, "home", null);
    defer pinned.deinit(allocator);

    const catalog = try discover(allocator, io, .{
        .assistant_dir = asst_dir,
        .extra_project_roots = &.{repo_dir},
        .launch_cwd = repo_dir,
    });
    defer catalog.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), catalog.countKind(.area));
    try std.testing.expectEqual(@as(usize, 1), catalog.countKind(.project));

    const homelab = catalog.find("homelab").?;
    try std.testing.expectEqual(PlaceKind.area, homelab.kind);
    try std.testing.expectEqualStrings("Proxmox cluster and Tailscale", homelab.summary);
    try std.testing.expectEqual(@as(usize, 1), homelab.skills.len);
    try std.testing.expectEqualStrings("backup-check", homelab.skills[0].name);
    try std.testing.expect(catalog.find("area:homelab") != null);
    try std.testing.expect(catalog.findByPath(created_path) != null);

    const prompt = (try formatPromptInventoryWithDir(allocator, catalog, "homelab", asst_dir)).?;
    defer allocator.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "homelab") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "[skills: backup-check]") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "simplex-agent area list|show|new|add|rm") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "SECRET_SKILL_BODY_SHOULD_NOT_BE_IN_TIER0_PROMPT") == null);

    const json = try formatPlacesJson(allocator, catalog, .area);
    defer allocator.free(json);
    var parsed_json = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed_json.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed_json.value.array.items.len);
}

test "createArea, removeArea archive/delete, and pin/unpin protect external directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const asst_dir = try std.fs.path.join(allocator, &.{ root, "assistant" });
    defer allocator.free(asst_dir);
    const ext_dir = try std.fs.path.join(allocator, &.{ root, "external-vault" });
    defer allocator.free(ext_dir);
    try std.Io.Dir.cwd().createDirPath(io, asst_dir);
    try std.Io.Dir.cwd().createDirPath(io, ext_dir);

    try std.testing.expectError(error.InvalidSlug, createArea(allocator, io, asst_dir, "../escape", null));
    try std.testing.expectError(error.InvalidSlug, createArea(allocator, io, asst_dir, "", null));

    const created = try createArea(allocator, io, asst_dir, "finances", "Taxes and budgets");
    defer allocator.free(created);
    try std.testing.expectError(error.AreaAlreadyExists, createArea(allocator, io, asst_dir, "finances", "Overwrite"));

    const archived = try removeArea(allocator, io, asst_dir, "finances", false);
    defer archived.deinit(allocator);
    try std.testing.expectEqual(RemoveAreaAction.archived, archived.action);

    const after_archive = try discover(allocator, io, .{ .assistant_dir = asst_dir });
    defer after_archive.deinit(allocator);
    try std.testing.expect(after_archive.find("finances") == null);

    const pinned = try pinInManifest(allocator, io, asst_dir, .area, ext_dir, "vault", null);
    defer pinned.deinit(allocator);
    const unpinned = try removeArea(allocator, io, asst_dir, "vault", true);
    defer unpinned.deinit(allocator);
    try std.testing.expectEqual(RemoveAreaAction.unpinned, unpinned.action);
    try std.Io.Dir.cwd().access(io, ext_dir, .{});

    const proj_pin = try pinInManifest(allocator, io, asst_dir, .project, ext_dir, "ext-proj", null);
    defer proj_pin.deinit(allocator);
    const removed_proj = (try unpinFromManifest(allocator, io, asst_dir, .project, "ext-proj")).?;
    defer allocator.free(removed_proj);
    try std.Io.Dir.cwd().access(io, ext_dir, .{});
}
