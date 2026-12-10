const std = @import("std");

const max_source_bytes = 10 * 1024 * 1024;
const skipped_directories = [_][]const u8{ ".git", ".zig-cache", "zig-out" };

pub const Finding = struct {
    line: usize,
    method: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var targets: std.ArrayList([]const u8) = .empty;
    defer targets.deinit(gpa);

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();

    while (args.next()) |arg| {
        try targets.append(gpa, arg);
    }

    if (targets.items.len == 0) {
        try targets.append(gpa, "build.zig");
        try targets.append(gpa, "src");
        try targets.append(gpa, "tools");
    }

    const cwd = std.Io.Dir.cwd();
    var total_findings: usize = 0;

    for (targets.items) |target| {
        total_findings += try processTarget(gpa, io, cwd, target);
    }

    if (total_findings > 0) {
        std.process.exit(1);
    }
}

fn processTarget(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    path: []const u8,
) !usize {
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            if (!isZigFile(path)) return 0;
            return processFile(gpa, io, cwd, path);
        },
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var total: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory and isSkippedDirectory(entry.basename)) {
            walker.leave(io);
            continue;
        }
        if (entry.kind != .file or !isZigFile(entry.path)) continue;

        const full_path = if (std.mem.eql(u8, path, "."))
            try gpa.dupe(u8, entry.path)
        else
            try std.fs.path.join(gpa, &.{ path, entry.path });
        defer gpa.free(full_path);

        total += try processFile(gpa, io, cwd, full_path);
    }

    return total;
}

fn processFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    path: []const u8,
) !usize {
    const source = try cwd.readFileAllocOptions(
        io,
        path,
        gpa,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer gpa.free(source);

    const findings = try findIssues(gpa, source);
    defer gpa.free(findings);

    for (findings) |finding| {
        const hint = if (std.mem.eql(u8, finding.method, "put") or std.mem.eql(u8, finding.method, "putNoClobber"))
            "reserve capacity first (`try map.ensureUnusedCapacity(alloc, 1); map.putAssumeCapacity(...);`) or bind with `errdefer`"
        else
            "reserve capacity first (`try list.ensureUnusedCapacity(alloc, 1); list.appendAssumeCapacity(...);`) or bind with `errdefer`";
        var line_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &line_buf,
            "{s}:{d}: oom-append-lint: fallible expression inside `{s}()` leaks on OOM; {s}\n",
            .{ path, finding.line, finding.method, hint },
        ) catch "oom-append-lint: fallible expression inside container mutation leaks on OOM\n";
        try writeStderr(io, msg);
    }

    return findings.len;
}

pub fn findIssues(gpa: std.mem.Allocator, source: [:0]const u8) ![]Finding {
    var tree = try std.zig.Ast.parse(gpa, source, .{ .recover = false, .mode = .zig });
    defer tree.deinit(gpa);

    var findings: std.ArrayList(Finding) = .empty;
    errdefer findings.deinit(gpa);

    const node_count = tree.nodes.len;
    var i: usize = 0;
    while (i < node_count) : (i += 1) {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const call = tree.fullCall(&call_buf, node) orelse continue;

        const fn_expr = call.ast.fn_expr;
        if (tree.nodeTag(fn_expr) != .field_access) continue;

        const field_token = tree.nodeData(fn_expr).node_and_token[1];
        const method = tree.tokenSlice(field_token);
        const checked_params = valueArgsForMethod(method, call.ast.params) orelse continue;

        var flagged = false;
        for (checked_params) |param| {
            if (exprContainsTry(&tree, param)) {
                flagged = true;
                break;
            }
        }
        if (!flagged) continue;

        const loc = tree.tokenLocation(0, field_token);
        try findings.append(gpa, .{
            .line = loc.line + 1,
            .method = method,
        });
    }

    return findings.toOwnedSlice(gpa);
}

fn valueArgsForMethod(
    method: []const u8,
    params: []const std.zig.Ast.Node.Index,
) ?[]const std.zig.Ast.Node.Index {
    if (std.mem.eql(u8, method, "append")) {
        if (params.len == 1 or params.len == 2) return params[params.len - 1 ..];
        return null;
    }
    if (std.mem.eql(u8, method, "insert")) {
        if (params.len == 2 or params.len == 3) return params[params.len - 1 ..];
        return null;
    }
    if (std.mem.eql(u8, method, "put") or std.mem.eql(u8, method, "putNoClobber")) {
        if (params.len == 3) return params[1..3];
        if (params.len == 2) return params[0..2];
        return null;
    }
    return null;
}

fn exprContainsTry(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
    const tag = tree.nodeTag(node);
    switch (tag) {
        .@"try" => return !isNonAllocatingTryOperand(tree, tree.nodeData(node).node),
        .grouped_expression => return exprContainsTry(tree, tree.nodeData(node).node_and_token[0]),
        .unwrap_optional => return exprContainsTry(tree, tree.nodeData(node).node_and_token[0]),
        .address_of, .deref, .negation, .negation_wrap, .bit_not, .bool_not => {
            return exprContainsTry(tree, tree.nodeData(node).node);
        },
        .@"orelse", .@"catch" => {
            const pair = tree.nodeData(node).node_and_node;
            return exprContainsTry(tree, pair[0]) or exprContainsTry(tree, pair[1]);
        },
        .field_access => return exprContainsTry(tree, tree.nodeData(node).node_and_token[0]),
        else => {},
    }

    var struct_buf: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullStructInit(&struct_buf, node)) |si| {
        for (si.ast.fields) |field_expr| {
            if (exprContainsTry(tree, field_expr)) return true;
        }
        return false;
    }

    var array_buf: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullArrayInit(&array_buf, node)) |ai| {
        for (ai.ast.elements) |elem| {
            if (exprContainsTry(tree, elem)) return true;
        }
        return false;
    }

    if (tree.fullIf(node)) |if_node| {
        if (exprContainsTry(tree, if_node.ast.cond_expr)) return true;
        if (exprContainsTry(tree, if_node.ast.then_expr)) return true;
        if (if_node.ast.else_expr.unwrap()) |else_expr| {
            if (exprContainsTry(tree, else_expr)) return true;
        }
        return false;
    }

    if (tree.fullSwitch(node)) |sw| {
        if (exprContainsTry(tree, sw.ast.condition)) return true;
        for (sw.ast.cases) |case_node| {
            const full_case = tree.fullSwitchCase(case_node) orelse continue;
            if (exprContainsTry(tree, full_case.ast.target_expr)) return true;
        }
        return false;
    }

    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    if (tree.fullCall(&call_buf, node)) |call| {
        for (call.ast.params) |param| {
            if (exprContainsTry(tree, param)) return true;
        }
        return false;
    }

    var block_buf: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.blockStatements(&block_buf, node)) |stmts| {
        for (stmts) |stmt| {
            if (tree.nodeTag(stmt) == .@"break") {
                if (tree.nodeData(stmt).opt_token_and_opt_node[1].unwrap()) |val| {
                    if (exprContainsTry(tree, val)) return true;
                }
            }
        }
        return false;
    }

    return false;
}

fn isNonAllocatingTryOperand(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buf, node) orelse return false;
    const fn_expr = call.ast.fn_expr;
    const name = switch (tree.nodeTag(fn_expr)) {
        .field_access => tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]),
        .identifier => tree.tokenSlice(tree.nodeMainToken(fn_expr)),
        else => return false,
    };
    return std.mem.eql(u8, name, "bufPrint") or std.mem.eql(u8, name, "bufPrintZ");
}

fn writeStderr(io: std.Io, bytes: []const u8) !void {
    const stderr = std.Io.File.stderr();
    var written: usize = 0;
    while (written < bytes.len) {
        written += try stderr.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
    }
}

fn isZigFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig");
}

fn isSkippedDirectory(name: []const u8) bool {
    for (skipped_directories) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

test "flags try allocation directly inside append, insert, and put" {
    const source: [:0]const u8 =
        \\fn bad(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), map: *std.StringHashMapUnmanaged([]u8)) !void {
        \\    try list.append(allocator, try allocator.dupe(u8, "a"));
        \\    try list.insert(allocator, 0, try allocator.dupe(u8, "b"));
        \\    try map.put(allocator, "k", try allocator.dupe(u8, "v"));
        \\}
    ;
    const findings = try findIssues(std.testing.allocator, source);
    defer std.testing.allocator.free(findings);

    try std.testing.expectEqual(@as(usize, 3), findings.len);
    try std.testing.expectEqual(@as(usize, 2), findings[0].line);
    try std.testing.expectEqualStrings("append", findings[0].method);
    try std.testing.expectEqual(@as(usize, 3), findings[1].line);
    try std.testing.expectEqualStrings("insert", findings[1].method);
    try std.testing.expectEqual(@as(usize, 4), findings[2].line);
    try std.testing.expectEqualStrings("put", findings[2].method);
}

test "flags try allocation nested inside struct literal passed to append" {
    const source: [:0]const u8 =
        \\fn badStruct(allocator: std.mem.Allocator, out: *std.ArrayList(Row), buf: *std.ArrayList(u8)) !void {
        \\    try out.append(allocator, .{
        \\        .text = try buf.toOwnedSlice(allocator),
        \\    });
        \\}
    ;
    const findings = try findIssues(std.testing.allocator, source);
    defer std.testing.allocator.free(findings);

    try std.testing.expectEqual(@as(usize, 1), findings.len);
    try std.testing.expectEqual(@as(usize, 2), findings[0].line);
}

test "allows ensureUnusedCapacity plus appendAssumeCapacity and errdefer-bound values" {
    const source: [:0]const u8 =
        \\fn good(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), map: *std.StringHashMapUnmanaged([]u8)) !void {
        \\    try list.ensureUnusedCapacity(allocator, 1);
        \\    list.appendAssumeCapacity(try allocator.dupe(u8, "a"));
        \\
        \\    const copy = try allocator.dupe(u8, "b");
        \\    errdefer allocator.free(copy);
        \\    try list.append(allocator, copy);
        \\
        \\    try map.ensureUnusedCapacity(allocator, 1);
        \\    map.putAssumeCapacity("k", try allocator.dupe(u8, "v"));
        \\
        \\    var buf: [32]u8 = undefined;
        \\    try map.put(allocator, "k", try std.fmt.bufPrint(&buf, "{d}", .{1}));
        \\}
    ;
    const findings = try findIssues(std.testing.allocator, source);
    defer std.testing.allocator.free(findings);

    try std.testing.expectEqual(@as(usize, 0), findings.len);
}
