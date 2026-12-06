const std = @import("std");
const types = @import("wake_types.zig");
const isolation = @import("isolation.zig");
const Effort = @import("../providers/provider.zig").ReasoningEffort;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const max_bytes = 256 * 1024;

pub const Import = struct {
    arena: std.heap.ArenaAllocator,
    spec: types.LoopSpec,
    gate_previews: []const GatePreview,

    pub const GatePreview = struct {
        hat: []const u8,
        name: []const u8,
        command: []const u8,
    };

    pub fn deinit(self: *Import) void {
        self.arena.deinit();
    }

    pub fn arm(self: Import, confirmed_gates: bool) !types.LoopSpec {
        if (self.gate_previews.len != 0 and !confirmed_gates) return error.ImportedGatesNeedConfirmation;
        return self.spec;
    }
};

pub fn read(allocator: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Import {
    try validateImportPath(path);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try dir.realPath(io, &root_buf)];
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = file_buf[0..try dir.realPathFile(io, path, &file_buf)];
    if (!isWithinDir(root, resolved)) return error.InvalidRalphPath;
    const source = try std.Io.Dir.cwd().readFileAlloc(io, resolved, allocator, .limited(max_bytes + 1));
    defer allocator.free(source);
    return parse(allocator, source);
}

fn validateImportPath(path: []const u8) !void {
    if (path.len == 0 or path.len > 1024 or std.fs.path.isAbsolute(path)) return error.InvalidRalphPath;
    for (path) |byte| if (std.ascii.isControl(byte) or byte == '\\') return error.InvalidRalphPath;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidRalphPath;
    }
}

fn isWithinDir(root: []const u8, candidate: []const u8) bool {
    if (!std.mem.startsWith(u8, candidate, root) or candidate.len == root.len) return false;
    return std.mem.endsWith(u8, root, std.fs.path.sep_str) or candidate[root.len] == std.fs.path.sep;
}

pub fn parse(allocator: Allocator, source: []const u8) !Import {
    if (source.len > max_bytes or !std.unicode.utf8ValidateSlice(source)) return error.InvalidRalphYaml;
    for (source) |byte| if (std.ascii.isControl(byte) and byte != '\n' and byte != '\r' and byte != '\t') return error.InvalidRalphYaml;
    var result: Import = .{ .arena = .init(allocator), .spec = undefined, .gate_previews = undefined };
    errdefer result.deinit();
    const arena = result.arena.allocator();
    const owned = try arena.dupe(u8, source);
    var lines: std.ArrayList([]const u8) = .empty;
    var line_iter = std.mem.splitScalar(u8, owned, '\n');
    while (line_iter.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    var parser: Parser = .{ .allocator = arena, .lines = lines.items };
    const first = parser.peek() orelse return error.InvalidRalphYaml;
    if (first.indent == 0 and std.mem.eql(u8, first.text, "---")) parser.index += 1;
    const root = try object(try parser.block(0, 0));
    if (parser.peek()) |line| {
        if (line.indent != 0 or !std.mem.eql(u8, line.text, "...")) return error.InvalidRalphYaml;
        parser.index += 1;
        if (parser.peek() != null) return error.InvalidRalphYaml;
    }
    try keys(root, &.{ "event_loop", "backpressure", "hats" });
    const event_loop = if (root.get("event_loop")) |value| try object(value) else std.json.ObjectMap{};
    try keys(event_loop, &.{ "completion_promise", "starting_event", "max_iterations", "max_runtime_seconds", "state_file" });
    const global = if (root.get("backpressure")) |pressure| blk: {
        const fields = try object(pressure);
        try keys(fields, &.{"gates"});
        break :blk try parseGates(arena, fields.get("gates"));
    } else &.{};
    const hat_map = try object(root.get("hats") orelse .null);
    if (hat_map.count() == 0 or hat_map.count() > 32) return error.InvalidHat;
    const hats = try arena.alloc(types.HatSpec, hat_map.count());
    var previews: std.ArrayList(Import.GatePreview) = .empty;
    var it = hat_map.iterator();
    for (hats) |*hat| {
        const entry = it.next().?;
        const fields = try object(entry.value_ptr.*);
        try keys(fields, &.{ "name", "triggers", "publishes", "default_publishes", "instructions", "skill", "model", "thinking", "isolation", "gates", "fresh_context", "max_iterations" });
        const boundary = try parseIsolation(fields.get("isolation"));
        const local_gates = try parseGates(arena, fields.get("gates"));
        const inherited = if (boundary.kind == .readonly) &.{} else global;
        const hat_gates = try std.mem.concat(arena, types.GateSpec, &.{ inherited, local_gates });
        for (hat_gates) |gate| try previews.append(arena, .{ .hat = entry.key_ptr.*, .name = gate.name, .command = gate.cmd });
        const default = if (fields.get("default_publishes")) |value| blk: {
            if (value != .array) break :blk try text(value);
            if (value.array.items.len != 1) return error.InvalidRalphYaml;
            break :blk try text(value.array.items[0]);
        } else null;
        hat.* = .{
            .id = entry.key_ptr.*,
            .name = (try optionalText(fields, "name")) orelse entry.key_ptr.*,
            .triggers = try stringList(arena, fields.get("triggers") orelse .null),
            .publishes = try stringList(arena, fields.get("publishes") orelse .null),
            .default_publishes = default,
            .instructions = (try optionalText(fields, "instructions")) orelse "",
            .skill = try optionalText(fields, "skill"),
            .model = try optionalText(fields, "model"),
            .thinking = if (try optionalText(fields, "thinking")) |value| Effort.parse(value) orelse return error.InvalidEffort else null,
            .isolation = boundary,
            .gates = hat_gates,
            .fresh_context = if (fields.get("fresh_context")) |value| try boolean(value) else true,
            .max_iterations = try positive(u32, fields.get("max_iterations"), 4),
        };
    }
    if (global.len != 0 and previews.items.len == 0) return error.ReadonlyLoopGates;
    const max_runtime_ms: ?i64 = if (event_loop.get("max_runtime_seconds")) |value| blk: {
        const seconds = try positive(i64, value, 1);
        break :blk std.math.mul(i64, seconds, 1000) catch return error.InvalidLoopLimits;
    } else null;
    result.spec = .{
        .hats = hats,
        .state_file = (try optionalText(event_loop, "state_file")) orelse "",
        .start_event = (try optionalText(event_loop, "starting_event")) orelse "loop.start",
        .completion_event = (try optionalText(event_loop, "completion_promise")) orelse "LOOP_COMPLETE",
        .max_iterations = try positive(u32, event_loop.get("max_iterations"), 12),
        .max_runtime_ms = max_runtime_ms,
    };
    try result.spec.validate();
    result.gate_previews = previews.items;
    return result;
}

fn parseIsolation(value: ?Value) !isolation.Boundary.Spec {
    if (value == null) return .{ .kind = .worktree };
    if (value.? == .object) {
        const fields = value.?.object;
        try keys(fields, &.{"kind"});
        return parseIsolation(fields.get("kind") orelse return error.UnsafeImportedIsolation);
    }
    const kind = isolation.Boundary.Kind.parse(try text(value.?)) orelse return error.UnsafeImportedIsolation;
    if (kind != .worktree and kind != .readonly) return error.UnsafeImportedIsolation;
    return .{ .kind = kind };
}

fn parseGates(arena: Allocator, value: ?Value) ![]const types.GateSpec {
    const input = value orelse return &.{};
    if (input != .array or input.array.items.len > 16) return error.InvalidGateSpec;
    const gates = try arena.alloc(types.GateSpec, input.array.items.len);
    for (input.array.items, gates, 1..) |item, *gate, index| {
        const generated = try std.fmt.allocPrint(arena, "gate-{d}", .{index});
        gate.* = if (item == .string) .{ .name = generated, .cmd = item.string } else blk: {
            const fields = try object(item);
            try keys(fields, &.{ "name", "cmd", "command", "timeout_ms", "timeout_seconds", "on_fail", "required" });
            const command = fields.get("cmd") orelse fields.get("command") orelse return error.InvalidGateSpec;
            if (fields.contains("cmd") and fields.contains("command")) return error.InvalidGateSpec;
            if (fields.contains("timeout_ms") and fields.contains("timeout_seconds")) return error.InvalidGateSpec;
            const timeout = if (fields.get("timeout_seconds")) |seconds| std.math.mul(u64, try positive(u64, seconds, 120), 1000) catch return error.InvalidGateSpec else try positive(u64, fields.get("timeout_ms"), 120_000);
            break :blk .{
                .name = (try optionalText(fields, "name")) orelse generated,
                .cmd = try text(command),
                .timeout_ms = timeout,
                .on_fail = (try optionalText(fields, "on_fail")) orelse "",
                .required = if (fields.get("required")) |required| try boolean(required) else true,
            };
        };
        try validateImportedCommand(gate.cmd);
        for (gate.name) |byte| if (std.ascii.isControl(byte)) return error.InvalidGateSpec;
    }
    try types.validateGates(gates);
    return gates;
}

fn validateImportedCommand(command: []const u8) !void {
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    const executable = words.next() orelse return error.UnsafeImportedGate;
    const action = words.next() orelse "";
    const allowed = if (std.mem.eql(u8, executable, "zig"))
        std.mem.eql(u8, action, "build") or std.mem.eql(u8, action, "test") or std.mem.eql(u8, action, "fmt")
    else if (std.mem.eql(u8, executable, "cargo"))
        std.mem.eql(u8, action, "build") or std.mem.eql(u8, action, "test") or std.mem.eql(u8, action, "check") or std.mem.eql(u8, action, "clippy")
    else if (std.mem.eql(u8, executable, "npm") or std.mem.eql(u8, executable, "pnpm"))
        std.mem.eql(u8, action, "test") or std.mem.eql(u8, action, "run")
    else if (std.mem.eql(u8, executable, "go"))
        std.mem.eql(u8, action, "test") or std.mem.eql(u8, action, "build") or std.mem.eql(u8, action, "vet")
    else
        std.mem.eql(u8, executable, "make") or std.mem.eql(u8, executable, "pytest") or std.mem.eql(u8, executable, "ruff");
    if (!allowed) return error.UnsafeImportedGate;
    var arguments = std.mem.tokenizeScalar(u8, command, ' ');
    _ = arguments.next();
    while (arguments.next()) |word| {
        if (word[0] == '-' and !std.mem.eql(u8, word, "--check") and !std.mem.eql(u8, word, "--locked") and
            !std.mem.eql(u8, word, "-q")) return error.UnsafeImportedGate;
        if (word[0] == '/' or (std.mem.indexOf(u8, word, "..") != null and !std.mem.eql(u8, word, "./..."))) return error.UnsafeImportedGate;
    }
    for (command) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, " _-./=,:+@", byte) == null) return error.UnsafeImportedGate;
    }
}

fn object(value: Value) !std.json.ObjectMap {
    if (value != .object) return error.InvalidRalphYaml;
    return value.object;
}

fn text(value: Value) ![]const u8 {
    if (value != .string) return error.InvalidRalphYaml;
    return value.string;
}

fn optionalText(fields: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    return if (fields.get(key)) |value| try text(value) else null;
}

fn positive(comptime T: type, value: ?Value, fallback: T) !T {
    const raw = try text(value orelse return fallback);
    if (raw.len == 0) return error.InvalidRalphYaml;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidRalphYaml;
    const number = std.fmt.parseInt(T, raw, 10) catch return error.InvalidRalphYaml;
    if (number <= 0) return error.InvalidRalphYaml;
    return number;
}

fn boolean(value: Value) !bool {
    const raw = try text(value);
    if (std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "false")) return false;
    return error.InvalidRalphYaml;
}

fn stringList(allocator: Allocator, value: Value) ![]const []const u8 {
    if (value != .array) return error.InvalidRalphYaml;
    const items = try allocator.alloc([]const u8, value.array.items.len);
    for (items, value.array.items) |*item, raw| item.* = try text(raw);
    return items;
}

fn keys(fields: std.json.ObjectMap, allowed: []const []const u8) !void {
    for (fields.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, name, key)) break;
        } else return error.UnsupportedRalphField;
    }
}

const Parser = struct {
    allocator: Allocator,
    lines: []const []const u8,
    index: usize = 0,

    const Line = struct { indent: usize, text: []const u8 };

    fn peek(self: *Parser) ?Line {
        while (self.index < self.lines.len) : (self.index += 1) {
            const raw = self.lines[self.index];
            const body = std.mem.trimStart(u8, raw, " ");
            if (body.len != 0 and body[0] != '#') return .{ .indent = raw.len - body.len, .text = stripComment(body) };
        }
        return null;
    }

    fn block(self: *Parser, indent: usize, depth: usize) error{ OutOfMemory, InvalidRalphYaml }!Value {
        const first = self.peek() orelse return error.InvalidRalphYaml;
        if (depth >= 8 or first.indent != indent) return error.InvalidRalphYaml;
        if (sequence(first.text)) {
            var items = std.array_list.Managed(Value).init(self.allocator);
            while (self.peek()) |line| {
                if (line.indent != indent or !sequence(line.text)) break;
                if (items.items.len >= 64) return error.InvalidRalphYaml;
                self.index += 1;
                const tail = std.mem.trimStart(u8, line.text[1..], " ");
                if (fieldColon(tail) != null) {
                    var fields: std.json.ObjectMap = .{};
                    try self.addField(&fields, tail, indent + 2, depth);
                    try self.mapping(&fields, indent + 2, depth);
                    try items.append(.{ .object = fields });
                } else try items.append(try self.value(tail, indent, depth));
            }
            return .{ .array = items };
        }
        var fields: std.json.ObjectMap = .{};
        try self.mapping(&fields, indent, depth);
        return .{ .object = fields };
    }

    fn mapping(self: *Parser, fields: *std.json.ObjectMap, indent: usize, depth: usize) !void {
        while (self.peek()) |line| {
            if (line.indent != indent or sequence(line.text) or std.mem.eql(u8, line.text, "...")) break;
            self.index += 1;
            try self.addField(fields, line.text, indent, depth);
        }
    }

    fn addField(self: *Parser, fields: *std.json.ObjectMap, raw: []const u8, indent: usize, depth: usize) !void {
        const colon = fieldColon(raw) orelse return error.InvalidRalphYaml;
        const key = try self.scalar(std.mem.trimEnd(u8, raw[0..colon], " "));
        if (key.len == 0 or fields.count() >= 64 or fields.contains(key)) return error.InvalidRalphYaml;
        const item = try self.value(std.mem.trimStart(u8, raw[colon + 1 ..], " "), indent, depth);
        try fields.put(self.allocator, key, item);
    }

    fn value(self: *Parser, raw: []const u8, indent: usize, depth: usize) !Value {
        if (raw.len == 0) {
            const next = self.peek() orelse return error.InvalidRalphYaml;
            if (next.indent < indent or (next.indent == indent and !sequence(next.text))) return error.InvalidRalphYaml;
            return self.block(next.indent, depth + 1);
        }
        if (std.mem.eql(u8, raw, "|") or std.mem.eql(u8, raw, "|-") or std.mem.eql(u8, raw, ">") or std.mem.eql(u8, raw, ">-")) {
            return .{ .string = try self.multiline(indent, raw[0] == '>', raw.len == 2) };
        }
        if (raw[0] == '[') {
            if (raw[raw.len - 1] != ']') return error.InvalidRalphYaml;
            var items = std.array_list.Managed(Value).init(self.allocator);
            var remaining = std.mem.trim(u8, raw[1 .. raw.len - 1], " ");
            while (remaining.len != 0) {
                const comma = unquoted(remaining, ',') orelse remaining.len;
                const item = std.mem.trim(u8, remaining[0..comma], " ");
                if (item.len == 0 or items.items.len >= 64) return error.InvalidRalphYaml;
                try items.append(.{ .string = try self.scalar(item) });
                if (comma == remaining.len) break;
                remaining = std.mem.trimStart(u8, remaining[comma + 1 ..], " ");
            }
            return .{ .array = items };
        }
        return .{ .string = try self.scalar(raw) };
    }

    fn scalar(self: *Parser, raw: []const u8) ![]const u8 {
        if (raw.len == 0) return error.InvalidRalphYaml;
        switch (raw[0]) {
            '"' => {
                return std.json.parseFromSliceLeaky([]const u8, self.allocator, raw, .{}) catch |err| switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.InvalidRalphYaml,
                };
            },
            '\'' => {
                if (raw.len < 2 or raw[raw.len - 1] != '\'') return error.InvalidRalphYaml;
                var result: std.ArrayList(u8) = .empty;
                const body = raw[1 .. raw.len - 1];
                var index: usize = 0;
                while (index < body.len) : (index += 1) {
                    if (body[index] == '\'') {
                        index += 1;
                        if (index == body.len or body[index] != '\'') return error.InvalidRalphYaml;
                    }
                    try result.append(self.allocator, body[index]);
                }
                return result.items;
            },
            '!', '&', '*', '{', '}', '[', ']', '|', '>', '@', '%' => return error.InvalidRalphYaml,
            else => {
                if (std.mem.indexOfScalar(u8, raw, '\t') != null or fieldColon(raw) != null) return error.InvalidRalphYaml;
                return raw;
            },
        }
    }

    fn multiline(self: *Parser, parent: usize, fold: bool, strip: bool) ![]const u8 {
        var content: std.ArrayList(u8) = .empty;
        var base: ?usize = null;
        var previous_text = false;
        while (self.index < self.lines.len) : (self.index += 1) {
            const raw = self.lines[self.index];
            const body = std.mem.trimStart(u8, raw, " ");
            const indent = raw.len - body.len;
            if (body.len != 0) {
                if (indent <= parent) break;
                if (base == null) base = indent;
                if (indent < base.?) return error.InvalidRalphYaml;
            }
            if (content.items.len != 0 and fold and previous_text and body.len != 0 and indent == base.?) {
                content.items[content.items.len - 1] = ' ';
            }
            if (body.len != 0) try content.appendSlice(self.allocator, raw[base.?..]);
            try content.append(self.allocator, '\n');
            previous_text = body.len != 0 and indent == base.?;
        }
        const trimmed = std.mem.trimEnd(u8, content.items, "\n");
        return if (strip or trimmed.len == 0) trimmed else content.items[0 .. trimmed.len + 1];
    }
};

fn sequence(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "-") or std.mem.startsWith(u8, raw, "- ");
}

fn unquoted(raw: []const u8, needle: u8) ?usize {
    var quote: u8 = 0;
    var escaped = false;
    for (raw, 0..) |byte, index| {
        if (escaped) {
            escaped = false;
        } else if (quote != 0) {
            if (quote == '"' and byte == '\\') escaped = true else if (byte == quote) {
                quote = 0;
            }
        } else if (byte == '\'' or byte == '"') {
            quote = byte;
        } else if (byte == needle) switch (needle) {
            ':' => if (index + 1 == raw.len or raw[index + 1] == ' ') return index,
            '#' => if (index == 0 or raw[index - 1] == ' ') return index,
            else => return index,
        };
    }
    return null;
}

fn fieldColon(raw: []const u8) ?usize {
    return unquoted(raw, ':');
}

fn stripComment(raw: []const u8) []const u8 {
    return std.mem.trimEnd(u8, raw[0 .. unquoted(raw, '#') orelse raw.len], " ");
}

const fixture =
    \\event_loop:
    \\  starting_event: begin
    \\  completion_promise: DONE
    \\  max_iterations: 5
    \\  max_runtime_seconds: 90
    \\backpressure:
    \\  gates:
    \\    - name: unit tests
    \\      command: "zig build test"
    \\      timeout_seconds: 30
    \\hats:
    \\  planner:
    \\    isolation: read-only
    \\    triggers:
    \\      - begin
    \\    publishes: [plan.ready]
    \\    instructions: |-
    \\      Survey: read the sources.
    \\      Report findings.
    \\  builder:
    \\    model: openai/coder
    \\    thinking: high
    \\    triggers: [plan.ready]
    \\    publishes: [DONE]
    \\    default_publishes: DONE
;

test "Ralph preview shows exactly the gate that explicit confirmation arms" {
    var imported = try parse(std.testing.allocator, fixture);
    defer imported.deinit();
    try std.testing.expectEqual(1, imported.gate_previews.len);
    try std.testing.expectEqualStrings("builder", imported.gate_previews[0].hat);
    try std.testing.expectEqualStrings("zig build test", imported.gate_previews[0].command);
    try std.testing.expectError(error.ImportedGatesNeedConfirmation, imported.arm(false));
    const spec = try imported.arm(true);
    try std.testing.expectEqual(90_000, spec.max_runtime_ms);
    try std.testing.expectEqual(5, spec.max_iterations);
    try std.testing.expectEqualStrings("DONE", spec.completion_event);
    const planner = spec.route("begin").?;
    try std.testing.expectEqual(.readonly, planner.isolation.kind);
    try std.testing.expectEqualStrings("Survey: read the sources.\nReport findings.", planner.instructions);
    const builder = spec.route("plan.ready").?;
    try std.testing.expectEqual(.worktree, builder.isolation.kind);
    try std.testing.expectEqualStrings("openai/coder", builder.model.?);
    try std.testing.expectEqual(.high, builder.thinking.?);
    try std.testing.expectEqual(30_000, builder.gates[0].timeout_ms);
    try std.testing.expectEqualStrings("DONE", builder.defaultEvent().?);
}

test "Ralph import refuses raw shell syntax, YAML indirection, and privileged isolation" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "zig build; touch nope", "zig build $(whoami)", "bash -c 'exit 0'", "zig build\\u0000test" }) |command| {
        const unsafe = try std.mem.replaceOwned(u8, allocator, fixture, "zig build test", command);
        defer allocator.free(unsafe);
        try std.testing.expectError(error.UnsafeImportedGate, parse(allocator, unsafe));
    }
    const alias = try std.mem.replaceOwned(u8, allocator, fixture, "[plan.ready]", "*shared");
    defer allocator.free(alias);
    try std.testing.expectError(error.InvalidRalphYaml, parse(allocator, alias));
    const host = try std.mem.replaceOwned(u8, allocator, fixture, "isolation: read-only", "isolation: shared");
    defer allocator.free(host);
    try std.testing.expectError(error.UnsafeImportedIsolation, parse(allocator, host));
}

test "Ralph file reader rejects traversal, absolute paths, and symlinks outside the workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.yml", .data = fixture });
    const workspace = try tmp.dir.createDirPathOpen(io, "workspace", .{});
    defer workspace.close(io);
    try workspace.writeFile(io, .{ .sub_path = "inside.yml", .data = fixture });
    try workspace.symLink(io, "../outside.yml", "escape.yml", .{});

    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_abs = outside_buf[0..try tmp.dir.realPathFile(io, "outside.yml", &outside_buf)];

    try std.testing.expectError(error.InvalidRalphPath, read(allocator, io, workspace, ""));
    try std.testing.expectError(error.InvalidRalphPath, read(allocator, io, workspace, "../outside.yml"));
    try std.testing.expectError(error.InvalidRalphPath, read(allocator, io, workspace, "sub/../inside.yml"));
    try std.testing.expectError(error.InvalidRalphPath, read(allocator, io, workspace, outside_abs));
    try std.testing.expectError(error.InvalidRalphPath, read(allocator, io, workspace, "escape.yml"));

    var imported = try read(allocator, io, workspace, "inside.yml");
    defer imported.deinit();
    try std.testing.expectEqualStrings("DONE", imported.spec.completion_event);
}
