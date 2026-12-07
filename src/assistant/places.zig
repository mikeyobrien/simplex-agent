const std = @import("std");

const Allocator = std.mem.Allocator;

const max_manifest_bytes: usize = 64 * 1024;
const max_slug_bytes: usize = 64;

pub const Place = struct {
    slug: []u8,
    path: []u8,

    pub fn deinit(self: Place, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.path);
    }
};

pub const PlaceCatalog = struct {
    places: []Place = &.{},

    pub fn deinit(self: PlaceCatalog, allocator: Allocator) void {
        for (self.places) |place| place.deinit(allocator);
        if (self.places.len > 0) allocator.free(self.places);
    }

    pub fn find(self: PlaceCatalog, raw_query: []const u8) ?Place {
        var needle = std.mem.trim(u8, raw_query, " \t\r\n");
        if (needle.len == 0) return null;
        if (std.mem.startsWith(u8, needle, "area:")) {
            needle = needle["area:".len..];
        } else if (std.mem.startsWith(u8, needle, "project:")) {
            needle = needle["project:".len..];
        } else if (needle[0] == '@') {
            needle = needle[1..];
        }
        if (needle.len == 0) return null;

        const norm = trimSlash(needle);
        for (self.places) |place| {
            if (std.mem.eql(u8, place.slug, needle) or std.mem.eql(u8, trimSlash(place.path), norm)) return place;
        }
        for (self.places) |place| {
            if (std.ascii.eqlIgnoreCase(place.slug, needle)) return place;
        }
        return null;
    }

    pub fn findByPath(self: PlaceCatalog, target_path: []const u8) ?Place {
        if (target_path.len == 0) return null;
        const norm = trimSlash(target_path);
        for (self.places) |place| {
            if (std.mem.eql(u8, trimSlash(place.path), norm)) return place;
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

pub fn isValidSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

pub fn discover(allocator: Allocator, io: std.Io, options: DiscoverOptions) error{OutOfMemory}!PlaceCatalog {
    var list: std.ArrayList(Place) = .empty;
    errdefer freePlaceList(allocator, &list);

    const asst_dir: ?[]u8 = if (options.assistant_dir) |d| try resolveRealDir(allocator, io, d, options.home_dir) else null;
    defer if (asst_dir) |p| allocator.free(p);

    if (asst_dir) |dir| {
        var saved = try readSavedSpaces(allocator, io, dir);
        defer freePlaceList(allocator, &saved);
        for (saved.items) |entry| {
            const real = (try resolveRealDir(allocator, io, entry.path, options.home_dir)) orelse continue;
            defer allocator.free(real);
            try appendUniqueByPath(allocator, &list, entry.slug, real);
        }
    }

    for (options.extra_project_roots) |root| {
        try appendImplicitDir(allocator, io, &list, root, asst_dir, options.home_dir);
    }
    if (options.launch_cwd) |cwd| {
        try appendImplicitDir(allocator, io, &list, cwd, asst_dir, options.home_dir);
    }

    sortPlaces(list.items);
    return .{ .places = try list.toOwnedSlice(allocator) };
}

pub fn createSpace(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    raw_slug: []const u8,
    summary_opt: ?[]const u8,
) !Place {
    const slug = std.mem.trim(u8, raw_slug, " \t\r\n");
    if (!isValidSlug(slug)) return error.InvalidSlug;

    var saved = try readSavedSpaces(allocator, io, assistant_dir);
    defer freePlaceList(allocator, &saved);
    if (findSlugIndex(saved.items, slug) != null) return error.SpaceAlreadyExists;

    const space_dir = try std.fs.path.join(allocator, &.{ assistant_dir, "spaces", slug });
    defer allocator.free(space_dir);
    try std.Io.Dir.cwd().createDirPath(io, space_dir);

    const agents_path = try std.fs.path.join(allocator, &.{ space_dir, "AGENTS.md" });
    defer allocator.free(agents_path);
    if (std.Io.Dir.cwd().access(io, agents_path, .{})) |_| {} else |err| switch (err) {
        error.FileNotFound => {
            const summary = if (summary_opt) |s| std.mem.trim(u8, s, " \t\r\n") else "";
            const body = if (summary.len > 0)
                try std.fmt.allocPrint(allocator, "# {s}\n\n{s}\n", .{ slug, summary })
            else
                try std.fmt.allocPrint(allocator, "# {s}\n", .{slug});
            defer allocator.free(body);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents_path, .data = body });
        },
        else => return err,
    }
    return addSpace(allocator, io, assistant_dir, space_dir, slug, null);
}

pub fn addSpace(
    allocator: Allocator,
    io: std.Io,
    assistant_dir: []const u8,
    raw_path: []const u8,
    raw_slug_opt: ?[]const u8,
    home_dir: ?[]const u8,
) !Place {
    const real_path = (try resolveRealDir(allocator, io, raw_path, home_dir)) orelse return error.DirectoryNotFound;
    errdefer allocator.free(real_path);

    const slug = if (raw_slug_opt) |s| std.mem.trim(u8, s, " \t\r\n") else std.fs.path.basename(real_path);
    if (!isValidSlug(slug)) return error.InvalidSlug;

    var saved = try readSavedSpaces(allocator, io, assistant_dir);
    defer freePlaceList(allocator, &saved);

    const norm_real = trimSlash(real_path);
    var i: usize = 0;
    while (i < saved.items.len) {
        if (std.ascii.eqlIgnoreCase(saved.items[i].slug, slug) or std.mem.eql(u8, trimSlash(saved.items[i].path), norm_real)) {
            saved.orderedRemove(i).deinit(allocator);
        } else i += 1;
    }

    try appendPlace(allocator, &saved, slug, real_path);
    try writeSpacesJson(allocator, io, assistant_dir, saved.items);

    return .{ .slug = try allocator.dupe(u8, slug), .path = real_path };
}

pub fn removeSpace(allocator: Allocator, io: std.Io, assistant_dir: []const u8, raw_query: []const u8) !?[]u8 {
    const needle = std.mem.trim(u8, raw_query, " \t\r\n");
    if (needle.len == 0) return error.InvalidSlug;

    var saved = try readSavedSpaces(allocator, io, assistant_dir);
    defer freePlaceList(allocator, &saved);

    const norm = trimSlash(needle);
    const idx = findSlugIndex(saved.items, needle) orelse blk: {
        for (saved.items, 0..) |place, i| {
            if (std.mem.eql(u8, trimSlash(place.path), norm)) break :blk i;
        }
        return null;
    };

    const removed = saved.orderedRemove(idx);
    defer allocator.free(removed.slug);
    errdefer allocator.free(removed.path);
    try writeSpacesJson(allocator, io, assistant_dir, saved.items);
    return removed.path;
}

pub fn formatPromptInventoryWithDir(
    allocator: Allocator,
    catalog: PlaceCatalog,
    assistant_dir_opt: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    if (catalog.places.len == 0 and assistant_dir_opt == null) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(
        allocator,
        "## Spaces\n" ++
            "Read <path>/AGENTS.md on demand via readFile() in codemode. " ++
            "To delegate to a Space, pass place: \"<slug>\" or its cwd to delegate.start(...).\n" ++
            "Manage Spaces via bash(): simplex-agent space list|show|new|add|rm [--json].\n",
    );
    if (assistant_dir_opt) |dir| {
        try out.print(allocator, "Assistant state dir: {s} (pass --assistant-dir \"{s}\" if non-default).\n", .{ dir, dir });
    }
    if (catalog.places.len > 0) {
        try out.append(allocator, '\n');
        for (catalog.places) |place| try out.print(allocator, "- {s} ({s})\n", .{ place.slug, place.path });
    }
    return try out.toOwnedSlice(allocator);
}

pub fn formatListText(allocator: Allocator, catalog: PlaceCatalog) error{OutOfMemory}![]u8 {
    if (catalog.places.len == 0) {
        return allocator.dupe(u8, "No spaces registered yet. Run /space add <path> [slug] or /space new <slug>.\n");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "Spaces ({d}):\n", .{catalog.places.len});
    for (catalog.places) |place| try out.print(allocator, "  {s}  {s}\n", .{ place.slug, place.path });
    return try out.toOwnedSlice(allocator);
}

pub fn formatListJson(allocator: Allocator, catalog: PlaceCatalog) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '{');
    for (catalog.places, 0..) |place, i| {
        if (i > 0) try out.append(allocator, ',');
        const k = try std.json.Stringify.valueAlloc(allocator, place.slug, .{});
        defer allocator.free(k);
        const v = try std.json.Stringify.valueAlloc(allocator, place.path, .{});
        defer allocator.free(v);
        try out.print(allocator, "\n  {s}: {s}", .{ k, v });
    }
    if (catalog.places.len > 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, "}\n");
    return try out.toOwnedSlice(allocator);
}

pub fn formatSingleJson(allocator: Allocator, place: Place) error{OutOfMemory}![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(allocator, place, .{});
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "{s}\n", .{encoded});
}

fn trimSlash(path: []const u8) []const u8 {
    return std.mem.trimEnd(u8, path, "/");
}

fn freePlaceList(allocator: Allocator, list: *std.ArrayList(Place)) void {
    for (list.items) |place| place.deinit(allocator);
    list.deinit(allocator);
}

fn findSlugIndex(places: []const Place, slug: []const u8) ?usize {
    for (places, 0..) |place, i| {
        if (std.ascii.eqlIgnoreCase(place.slug, slug)) return i;
    }
    return null;
}

fn sortPlaces(places: []Place) void {
    std.mem.sort(Place, places, {}, struct {
        fn lessThan(_: void, a: Place, b: Place) bool {
            return std.ascii.orderIgnoreCase(a.slug, b.slug) == .lt;
        }
    }.lessThan);
}

fn appendPlace(allocator: Allocator, list: *std.ArrayList(Place), slug: []const u8, path: []const u8) error{OutOfMemory}!void {
    const s = try allocator.dupe(u8, slug);
    errdefer allocator.free(s);
    const p = try allocator.dupe(u8, path);
    errdefer allocator.free(p);
    try list.append(allocator, .{ .slug = s, .path = p });
}

fn appendUniqueByPath(allocator: Allocator, list: *std.ArrayList(Place), slug: []const u8, canonical: []const u8) error{OutOfMemory}!void {
    const norm = trimSlash(canonical);
    for (list.items) |existing| {
        if (std.mem.eql(u8, trimSlash(existing.path), norm)) return;
    }
    try appendPlace(allocator, list, slug, canonical);
}

fn readSavedSpaces(allocator: Allocator, io: std.Io, assistant_dir: []const u8) error{OutOfMemory}!std.ArrayList(Place) {
    var list: std.ArrayList(Place) = .empty;
    errdefer freePlaceList(allocator, &list);

    const spaces_path = try std.fs.path.join(allocator, &.{ assistant_dir, "spaces.json" });
    defer allocator.free(spaces_path);
    if (std.Io.Dir.cwd().readFileAlloc(io, spaces_path, allocator, .limited(max_manifest_bytes))) |bytes| {
        defer allocator.free(bytes);
        try parseSpacesJson(allocator, bytes, &list);
        return list;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return list,
    }

    for ([_][]const u8{ "places.json", "areas.json", "projects.json" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ assistant_dir, name });
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_manifest_bytes)) catch continue;
        defer allocator.free(bytes);
        try parseSpacesJson(allocator, bytes, &list);
    }

    const areas_root = try std.fs.path.join(allocator, &.{ assistant_dir, "areas" });
    defer allocator.free(areas_root);
    if (std.Io.Dir.openDirAbsolute(io, areas_root, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            if (findSlugIndex(list.items, entry.name) != null) continue;
            const child = try std.fs.path.join(allocator, &.{ areas_root, entry.name });
            defer allocator.free(child);
            try appendPlace(allocator, &list, entry.name, child);
        }
    } else |_| {}

    return list;
}

fn parseSpacesJson(allocator: Allocator, bytes: []const u8, list: *std.ArrayList(Place)) error{OutOfMemory}!void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return;
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |kv| {
                const key = kv.key_ptr.*;
                switch (kv.value_ptr.*) {
                    .string => |p| if (key.len > 0 and p.len > 0 and findSlugIndex(list.items, key) == null)
                        try appendPlace(allocator, list, key, p),
                    .object => |nested| if (nested.get("path")) |pv| {
                        if (pv == .string and pv.string.len > 0 and key.len > 0 and findSlugIndex(list.items, key) == null)
                            try appendPlace(allocator, list, key, pv.string);
                    },
                    .array => |arr| try parseLegacyArray(allocator, arr.items, list),
                    else => {},
                }
            }
        },
        .array => |arr| try parseLegacyArray(allocator, arr.items, list),
        else => {},
    }
}

fn parseLegacyArray(allocator: Allocator, items: []const std.json.Value, list: *std.ArrayList(Place)) error{OutOfMemory}!void {
    for (items) |item| {
        if (item != .object) continue;
        const path_val = item.object.get("path") orelse continue;
        if (path_val != .string or path_val.string.len == 0) continue;
        const slug = if (item.object.get("slug")) |sv|
            (if (sv == .string and sv.string.len > 0) sv.string else std.fs.path.basename(path_val.string))
        else
            std.fs.path.basename(path_val.string);
        if (slug.len > 0 and findSlugIndex(list.items, slug) == null) try appendPlace(allocator, list, slug, path_val.string);
    }
}

fn writeSpacesJson(allocator: Allocator, io: std.Io, assistant_dir: []const u8, places: []Place) !void {
    sortPlaces(places);
    const data = try formatListJson(allocator, .{ .places = places });
    defer allocator.free(data);

    var dir = try std.Io.Dir.openDirAbsolute(io, assistant_dir, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "spaces.json.tmp", .data = data });
    try std.Io.Dir.rename(dir, "spaces.json.tmp", dir, "spaces.json", io);
}

fn appendImplicitDir(
    allocator: Allocator,
    io: std.Io,
    list: *std.ArrayList(Place),
    raw_dir: []const u8,
    asst_dir: ?[]const u8,
    home_dir: ?[]const u8,
) error{OutOfMemory}!void {
    if (raw_dir.len == 0) return;
    const resolved = (try resolveRealDir(allocator, io, raw_dir, home_dir)) orelse return;
    defer allocator.free(resolved);
    if (asst_dir) |asst| {
        const norm_c = trimSlash(resolved);
        const norm_a = trimSlash(asst);
        if (std.mem.eql(u8, norm_c, norm_a) or
            (norm_c.len > norm_a.len and std.mem.startsWith(u8, norm_c, norm_a) and norm_c[norm_a.len] == '/'))
            return;
    }
    const slug = std.fs.path.basename(resolved);
    if (slug.len > 0) try appendUniqueByPath(allocator, list, slug, resolved);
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

test "discover imports legacy places.json, areas.json, projects.json, and areas/* then migrates cleanly to spaces.json" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "assistant/areas/homelab");
    try tmp.dir.createDirPath(io, "repos/alpha");
    try tmp.dir.createDirPath(io, "repos/beta");
    try tmp.dir.createDirPath(io, "repos/gamma");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const asst_dir = try std.fs.path.join(allocator, &.{ root_path, "assistant" });
    defer allocator.free(asst_dir);
    const alpha = try std.fs.path.join(allocator, &.{ root_path, "repos", "alpha" });
    defer allocator.free(alpha);
    const beta = try std.fs.path.join(allocator, &.{ root_path, "repos", "beta" });
    defer allocator.free(beta);
    const gamma = try std.fs.path.join(allocator, &.{ root_path, "repos", "gamma" });
    defer allocator.free(gamma);

    const legacy_places = try std.fmt.allocPrint(allocator, "{{\"projects\":[{{\"slug\":\"alpha\",\"path\":\"{s}\"}}]}}\n", .{alpha});
    defer allocator.free(legacy_places);
    try tmp.dir.writeFile(io, .{ .sub_path = "assistant/places.json", .data = legacy_places });

    const legacy_areas = try std.fmt.allocPrint(allocator, "{{\"beta\":\"{s}\"}}\n", .{beta});
    defer allocator.free(legacy_areas);
    try tmp.dir.writeFile(io, .{ .sub_path = "assistant/areas.json", .data = legacy_areas });

    const legacy_projects = try std.fmt.allocPrint(allocator, "[{{\"slug\":\"gamma\",\"path\":\"{s}\"}}]\n", .{gamma});
    defer allocator.free(legacy_projects);
    try tmp.dir.writeFile(io, .{ .sub_path = "assistant/projects.json", .data = legacy_projects });

    const cat = try discover(allocator, io, .{ .assistant_dir = asst_dir });
    defer cat.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), cat.places.len);
    try std.testing.expect(cat.find("homelab") != null);
    try std.testing.expect(cat.find("area:homelab") != null);
    try std.testing.expectEqualStrings(alpha, cat.find("project:alpha").?.path);
    try std.testing.expectEqualStrings(beta, cat.find("@beta").?.path);
    try std.testing.expectEqualStrings(gamma, cat.find("gamma").?.path);

    const prompt = (try formatPromptInventoryWithDir(allocator, cat, asst_dir)).?;
    defer allocator.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "## Spaces") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "- homelab (") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "- alpha (") != null);

    const removed = (try removeSpace(allocator, io, asst_dir, "homelab")).?;
    defer allocator.free(removed);

    const migrated = try discover(allocator, io, .{ .assistant_dir = asst_dir });
    defer migrated.deinit(allocator);
    try std.testing.expect(migrated.find("homelab") == null);
    try std.testing.expect(migrated.find("alpha") != null);
    try std.testing.expect(migrated.find("beta") != null);
    try std.testing.expect(migrated.find("gamma") != null);

    const spaces_bytes = try tmp.dir.readFileAlloc(io, "assistant/spaces.json", allocator, .limited(max_manifest_bytes));
    defer allocator.free(spaces_bytes);
    try std.testing.expect(std.mem.indexOf(u8, spaces_bytes, "\"alpha\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, spaces_bytes, "homelab") == null);
}

test "createSpace, addSpace, and removeSpace manage flat spaces.json without deleting external dirs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "assistant");
    try tmp.dir.createDirPath(io, "external-repo");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const asst_dir = try std.fs.path.join(allocator, &.{ root_path, "assistant" });
    defer allocator.free(asst_dir);
    const ext_dir = try std.fs.path.join(allocator, &.{ root_path, "external-repo" });
    defer allocator.free(ext_dir);

    try std.testing.expectError(error.InvalidSlug, createSpace(allocator, io, asst_dir, "../bad", null));

    const created = try createSpace(allocator, io, asst_dir, "homelab", "Proxmox cluster");
    defer created.deinit(allocator);
    try std.testing.expectError(error.SpaceAlreadyExists, createSpace(allocator, io, asst_dir, "homelab", null));

    const added = try addSpace(allocator, io, asst_dir, ext_dir, "my-repo", null);
    defer added.deinit(allocator);
    try std.testing.expectEqualStrings("my-repo", added.slug);
    try std.testing.expectEqualStrings(ext_dir, added.path);

    const removed = (try removeSpace(allocator, io, asst_dir, "my-repo")).?;
    defer allocator.free(removed);
    try std.testing.expectEqualStrings(ext_dir, removed);
    try tmp.dir.access(io, "external-repo", .{});
}
