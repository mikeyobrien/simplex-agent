const std = @import("std");
const testing = std.testing;
const Manager = @import("manager.zig").Manager;
const MetadataCache = @import("cache.zig").MetadataCache;
const config = @import("config.zig");

const server =
    \\import json, pathlib, sys, time
    \\for line in sys.stdin:
    \\    req = json.loads(line)
    \\    pause_read = False
    \\    if req["method"] == "initialize":
    \\        result = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}}
    \\    elif req["method"] == "tools/list":
    \\        mode = pathlib.Path("mode").read_text()
    \\        page = int(req["params"].get("cursor", "1"))
    \\        name = "good" if mode == "complete" else "partial"
    \\        result = {"tools": [{"name": name + str(page), "inputSchema": {"type": "object"}}]}
    \\        if mode == "cycle":
    \\            result["nextCursor"] = "3" if page == 2 else "2"
    \\        elif mode == "invalid":
    \\            result["nextCursor"] = 2
    \\        elif mode == "malformed":
    \\            result["tools"].append({})
    \\        elif mode == "cancel_write":
    \\            result["nextCursor"] = "x" * 1048576
    \\            pause_read = True
    \\        elif mode in ("slow", "cancel"):
    \\            if page == 1:
    \\                result["nextCursor"] = "2"
    \\            elif mode == "cancel":
    \\                pathlib.Path("waiting").touch()
    \\                time.sleep(5)
    \\            if mode == "slow":
    \\                time.sleep(0.6)
    \\        elif mode == "overflow" or page < 32:
    \\            result["nextCursor"] = str(page + 1)
    \\    else:
    \\        continue
    \\    print(json.dumps({"jsonrpc":"2.0", "id":req["id"], "result":result}), flush=True)
    \\    if pause_read:
    \\        assert sys.stdin.read(1) == "{"
    \\        pathlib.Path("waiting").touch()
    \\        time.sleep(5)
;

fn expectComplete(manager: *Manager) !void {
    const allocator = testing.allocator;
    const hits = try manager.search(allocator, "", null, 64);
    defer {
        for (hits) |hit| hit.deinit(allocator);
        allocator.free(hits);
    }
    try testing.expectEqual(2, hits.len);
    try testing.expectEqualStrings("good1", hits[0].tool);
    try testing.expectEqualStrings("good32", hits[1].tool);

    var disk = try MetadataCache.load(allocator, testing.io, manager.cache_path.?);
    defer disk.deinit(allocator);
    const fingerprint = &manager.config.servers[0].fingerprint;
    for ([_]*MetadataCache{ &manager.cache, &disk }) |cache| {
        const tools = cache.getTools("demo", fingerprint) orelse return error.MissingCatalog;
        try testing.expectEqual(32, tools.len);
        try testing.expectEqualStrings("good1", tools[0].name);
        try testing.expectEqualStrings("good32", tools[31].name);
    }
}

test "stdio tools/list commits only terminal catalogs and preserves the last complete cache" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "server.py", .data = server });
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data =
        \\{"mcpServers":{"demo":{"command":"python3","args":["server.py"],"callTimeoutSec":1,"lifecycle":"keep-alive",
        \\ "allowTools":["good1","good2","good32","partial1"],"denyTools":["good2"]}}}
    });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(allocator, &.{ dir, "cache.json" });
    defer allocator.free(path);
    const loaded = try config.load(allocator, io, null, dir);
    var manager = try Manager.init(allocator, io, loaded, path, null, tmp.dir);
    defer manager.deinit();
    var cancelled = std.atomic.Value(bool).init(false);

    const cases = [_]struct { mode: []const u8, expected: anyerror }{
        .{ .mode = "cycle", .expected = error.RepeatedToolListCursor },
        .{ .mode = "overflow", .expected = error.ToolListLimitExceeded },
        .{ .mode = "invalid", .expected = error.InvalidToolListCursor },
        .{ .mode = "malformed", .expected = error.InvalidResponse },
        .{ .mode = "slow", .expected = error.Timeout },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "mode", .data = case.mode });
        try testing.expectError(case.expected, manager.describe(allocator, "demo", "partial1", &cancelled));
        try testing.expectEqual(0, manager.cache.entries.items.len);
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache.json", .{}));
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "mode", .data = "complete" });
    const success = try manager.refresh("demo", &cancelled);
    try testing.expectEqual(1, success.refreshed);
    try testing.expectEqual(32, success.total_tools);
    try testing.expect(manager.slots.items[0].last_error == null);
    try expectComplete(&manager);

    for ([_][]const u8{ "overflow", "cycle" }) |mode| {
        try tmp.dir.writeFile(io, .{ .sub_path = "mode", .data = mode });
        const failed = try manager.refresh("demo", &cancelled);
        try testing.expectEqual(0, failed.refreshed);
        try testing.expectEqual(0, failed.total_tools);
        try testing.expectEqual(1, failed.failed);
        try expectComplete(&manager);
    }

    const Cancel = struct {
        fn onSecondPage(workspace: std.Io.Dir, flag: *std.atomic.Value(bool)) !void {
            while (true) {
                workspace.access(testing.io, "waiting", .{}) catch |err| switch (err) {
                    error.FileNotFound => {
                        try testing.io.sleep(.fromMilliseconds(10), .awake);
                        continue;
                    },
                    else => return err,
                };
                flag.store(true, .release);
                return;
            }
        }
    };
    for ([_][]const u8{ "cancel_write", "cancel" }) |mode| {
        try tmp.dir.writeFile(io, .{ .sub_path = "mode", .data = mode });
        cancelled.store(false, .release);
        var cancel = try io.concurrent(Cancel.onSecondPage, .{ tmp.dir, &cancelled });
        defer cancel.cancel(io) catch {};
        const summary = try manager.refresh("demo", &cancelled);
        try testing.expectEqual(1, summary.failed);
        try testing.expectEqualStrings("Cancelled", manager.slots.items[0].last_error.?);
        try testing.expectEqual(std.mem.eql(u8, mode, "cancel_write"), manager.slots.items[0].transport == null);
        try expectComplete(&manager);
        try tmp.dir.deleteFile(io, "waiting");
    }
}
