const std = @import("std");
const codeshape = @import("../codeshape/codeshape.zig");
const stats = @import("stats.zig");

const Allocator = std.mem.Allocator;
const BreakdownEntry = stats.BreakdownEntry;
const McpCounts = stats.McpCounts;
const Report = stats.Report;
const Scope = stats.Scope;
const WindowCounts = stats.WindowCounts;
const ms_per_day = stats.ms_per_day;
const pal = codeshape.palette;

const card_inner_cols: usize = 46;

const CardBuilder = struct {
    allocator: Allocator,
    out: std.ArrayList(u8) = .empty,
    color: bool,

    fn deinit(self: *CardBuilder) void {
        self.out.deinit(self.allocator);
    }

    fn style(self: *CardBuilder, code: []const u8) !void {
        if (self.color) try self.out.appendSlice(self.allocator, code);
    }

    fn topBorder(self: *CardBuilder, scope_title: []const u8) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "╭─ ");
        try self.style(pal.inline_code);
        try self.out.appendSlice(self.allocator, "◈ ");
        try self.style(pal.default_fg);
        try self.style(pal.bold);
        try self.out.appendSlice(self.allocator, "Stats");
        try self.style(pal.normal_weight);
        try self.style(pal.muted);
        try self.out.appendSlice(self.allocator, " · ");
        try self.style(pal.keyword);
        try self.out.appendSlice(self.allocator, scope_title);
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, " ");
        const used_cols = 2 + 2 + 5 + 3 + codeshape.displayWidth(scope_title) + 1;
        const fill = if (card_inner_cols > used_cols) card_inner_cols - used_cols else 1;
        for (0..fill) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "╮");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }

    fn divider(self: *CardBuilder) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "├");
        for (0..card_inner_cols) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "┤");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }

    fn bottomBorder(self: *CardBuilder) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "╰");
        for (0..card_inner_cols) |_| try self.out.appendSlice(self.allocator, "─");
        try self.out.appendSlice(self.allocator, "╯");
        try self.style(pal.default_fg);
    }

    fn row(self: *CardBuilder, content: []const u8) !void {
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "│");
        try self.style(pal.default_fg);
        try self.out.appendSlice(self.allocator, content);
        const vis = codeshape.displayWidth(content);
        if (card_inner_cols > vis) {
            try self.out.appendNTimes(self.allocator, ' ', card_inner_cols - vis);
        }
        try self.style(pal.guide);
        try self.out.appendSlice(self.allocator, "│");
        try self.style(pal.default_fg);
        try self.out.append(self.allocator, '\n');
    }
};

fn appendColoredRight(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    width: usize,
    text: []const u8,
    color_code: ?[]const u8,
    bold: bool,
    color: bool,
) !void {
    const vis = codeshape.displayWidth(text);
    if (width > vis) try buf.appendNTimes(allocator, ' ', width - vis);
    if (color and bold) try buf.appendSlice(allocator, pal.bold);
    if (color) {
        if (color_code) |c| try buf.appendSlice(allocator, c);
    }
    try buf.appendSlice(allocator, text);
    if (color and color_code != null) try buf.appendSlice(allocator, pal.default_fg);
    if (color and bold) try buf.appendSlice(allocator, pal.normal_weight);
}

fn appendOutcomeCell(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    width: usize,
    ok: u64,
    err: u64,
    unk: u64,
    color: bool,
) !void {
    var plain_buf: [32]u8 = undefined;
    const plain = if (unk > 0)
        std.fmt.bufPrint(&plain_buf, "{d}✓ {d}✗ {d}?", .{ ok, err, unk }) catch "-"
    else if (err > 0)
        std.fmt.bufPrint(&plain_buf, "{d}✓ {d}✗", .{ ok, err }) catch "-"
    else
        std.fmt.bufPrint(&plain_buf, "{d}✓", .{ok}) catch "-";
    const vis = codeshape.displayWidth(plain);
    if (width > vis) try buf.appendNTimes(allocator, ' ', width - vis);

    if (color) try buf.appendSlice(allocator, if (ok > 0) pal.string else pal.muted);
    try buf.print(allocator, "{d}✓", .{ok});
    if (color) try buf.appendSlice(allocator, pal.default_fg);
    if (err > 0 or unk > 0) {
        try buf.append(allocator, ' ');
        if (color) try buf.appendSlice(allocator, if (err > 0) pal.negation else pal.muted);
        try buf.print(allocator, "{d}✗", .{err});
        if (color) try buf.appendSlice(allocator, pal.default_fg);
    }
    if (unk > 0) {
        try buf.append(allocator, ' ');
        if (color) try buf.appendSlice(allocator, pal.number);
        try buf.print(allocator, "{d}?", .{unk});
        if (color) try buf.appendSlice(allocator, pal.default_fg);
    }
}

fn appendStatBarRow(
    allocator: Allocator,
    card: *CardBuilder,
    label: []const u8,
    num: u64,
    den: u64,
    detail: []const u8,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.print(allocator, "{s:<9}", .{label});
    if (card.color) try line.appendSlice(allocator, pal.default_fg);

    const bar_cells: usize = 10;
    if (den == 0) {
        if (card.color) try line.appendSlice(allocator, pal.guide);
        for (0..bar_cells) |_| try line.appendSlice(allocator, "░");
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "    -");
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
    } else {
        const pct: u64 = (num * 100) / den;
        const filled: usize = @intCast(@min(bar_cells, (num * bar_cells + den / 2) / den));
        const bar_color = if (pct >= 90) pal.string else if (pct >= 70) pal.number else pal.negation;
        if (card.color) try line.appendSlice(allocator, bar_color);
        for (0..filled) |_| try line.appendSlice(allocator, "█");
        if (card.color) try line.appendSlice(allocator, pal.guide);
        for (filled..bar_cells) |_| try line.appendSlice(allocator, "░");
        if (card.color) try line.appendSlice(allocator, bar_color);
        try line.print(allocator, " {d:>3}%", .{pct});
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.print(allocator, "  {s}", .{detail});
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
    }
    try card.row(line.items);
}

fn appendTripletRow(
    allocator: Allocator,
    card: *CardBuilder,
    prefix: []const u8,
    win_label: []const u8,
    min_s: ?[]const u8,
    avg_s: ?[]const u8,
    peak_s: ?[]const u8,
    unit: []const u8,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.print(allocator, "{s:<7} {s:<4}", .{ prefix, win_label });
    if (card.color) try line.appendSlice(allocator, pal.default_fg);

    if (min_s == null or avg_s == null or peak_s == null) {
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, "  -");
        if (card.color) try line.appendSlice(allocator, pal.default_fg);
        try card.row(line.items);
        return;
    }

    try line.appendSlice(allocator, "  ");
    if (card.color) try line.appendSlice(allocator, pal.muted);
    try line.appendSlice(allocator, min_s.?);
    try line.appendSlice(allocator, " / ");
    if (card.color) try line.appendSlice(allocator, pal.default_fg ++ pal.bold);
    try line.appendSlice(allocator, avg_s.?);
    if (card.color) try line.appendSlice(allocator, pal.normal_weight ++ pal.muted);
    try line.appendSlice(allocator, " / ");
    if (card.color) try line.appendSlice(allocator, pal.number);
    try line.appendSlice(allocator, peak_s.?);
    if (unit.len > 0) {
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.append(allocator, ' ');
        try line.appendSlice(allocator, unit);
    }
    if (card.color) try line.appendSlice(allocator, pal.default_fg);
    try card.row(line.items);
}

pub fn formatStats(allocator: Allocator, report: Report, color: bool) error{OutOfMemory}![]u8 {
    var card = CardBuilder{ .allocator = allocator, .color = color };
    errdefer card.deinit();

    try card.topBorder(report.scope.title());
    try appendCoverageSection(allocator, &card, report);
    try card.divider();
    try appendMetricsSection(allocator, &card, report);
    try card.divider();
    try appendReliabilitySection(allocator, &card, report);
    if (report.lifetime.mcp.total() > 0) {
        try card.divider();
        try appendMcpSection(allocator, &card, report);
    }
    try card.divider();
    try appendThroughputSection(allocator, &card, report);

    if (report.models.len > 0 or report.providers.len > 0 or report.efforts.len > 0) {
        try card.divider();
        try appendBreakdownSection(allocator, &card, "Models", report.models, pal.inline_code, true);
        try appendBreakdownSection(allocator, &card, "Providers", report.providers, pal.entity, report.models.len == 0);
        try appendBreakdownSection(allocator, &card, "Efforts", report.efforts, pal.keyword, report.models.len == 0 and report.providers.len == 0);
    }

    try card.bottomBorder();
    return card.out.toOwnedSlice(allocator);
}

fn appendSizeAndScope(
    allocator: Allocator,
    line: *std.ArrayList(u8),
    size_str: []const u8,
    scope: Scope,
    workspaces_counted: u64,
    color: bool,
) !void {
    if (color) try line.appendSlice(allocator, pal.number);
    try line.appendSlice(allocator, size_str);
    if (scope == .global) {
        const proj_noun = if (workspaces_counted == 1) "project" else "projects";
        if (color) try line.appendSlice(allocator, pal.muted);
        try line.print(allocator, " · {d} {s}", .{ workspaces_counted, proj_noun });
    }
    if (color) try line.appendSlice(allocator, pal.default_fg);
}

fn appendCoverageSection(allocator: Allocator, card: *CardBuilder, report: Report) !void {
    var cov_buf: [64]u8 = undefined;
    const coverage = formatCoverage(&cov_buf, report.earliest_timestamp_ms, report.latest_timestamp_ms);
    var size_buf: [32]u8 = undefined;
    const size_str = formatBytes(&size_buf, report.journal_bytes);
    var right_buf: [64]u8 = undefined;
    const right_str = if (report.scope == .global) blk: {
        const proj_noun = if (report.workspaces_counted == 1) "project" else "projects";
        break :blk std.fmt.bufPrint(&right_buf, "{s} · {d} {s}", .{ size_str, report.workspaces_counted, proj_noun }) catch size_str;
    } else size_str;

    const combined_cols = 2 + codeshape.displayWidth(coverage) + 3 + codeshape.displayWidth(right_str) + 2;
    if (combined_cols <= card_inner_cols) {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        try line.appendSlice(allocator, "  ");
        if (card.color) try line.appendSlice(allocator, pal.muted);
        try line.appendSlice(allocator, coverage);
        try line.appendSlice(allocator, " · ");
        try appendSizeAndScope(allocator, &line, size_str, report.scope, report.workspaces_counted, card.color);
        try card.row(line.items);
        return;
    }

    var l1: std.ArrayList(u8) = .empty;
    defer l1.deinit(allocator);
    try l1.appendSlice(allocator, "  ");
    if (card.color) try l1.appendSlice(allocator, pal.muted);
    try l1.appendSlice(allocator, coverage);
    if (card.color) try l1.appendSlice(allocator, pal.default_fg);
    try card.row(l1.items);

    var l2: std.ArrayList(u8) = .empty;
    defer l2.deinit(allocator);
    try l2.appendSlice(allocator, "  ");
    try appendSizeAndScope(allocator, &l2, size_str, report.scope, report.workspaces_counted, card.color);
    try card.row(l2.items);
}

const metric_col_widths = [3]usize{ 10, 9, 9 };

fn appendMetricLabel(allocator: Allocator, line: *std.ArrayList(u8), label: []const u8, color: bool) !void {
    try line.appendSlice(allocator, "  ");
    if (color) try line.appendSlice(allocator, pal.muted);
    try line.appendSlice(allocator, label);
    if (color) try line.appendSlice(allocator, pal.default_fg);
}

fn appendMetricTripleRow(
    allocator: Allocator,
    card: *CardBuilder,
    label: []const u8,
    values: [3][]const u8,
    colors: [3]?[]const u8,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try appendMetricLabel(allocator, &line, label, card.color);
    for (0..3) |i| {
        try appendColoredRight(allocator, &line, metric_col_widths[i], values[i], colors[i], i == 0, card.color);
    }
    try card.row(line.items);
}

const OutcomeTriple = struct {
    ok: u64,
    err: u64,
    unk: u64 = 0,
};

fn appendOutcomeRow(
    allocator: Allocator,
    card: *CardBuilder,
    label: []const u8,
    cells: [3]OutcomeTriple,
) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try appendMetricLabel(allocator, &line, label, card.color);
    for (0..3) |i| {
        try appendOutcomeCell(allocator, &line, metric_col_widths[i], cells[i].ok, cells[i].err, cells[i].unk, card.color);
    }
    try card.row(line.items);
}

fn appendMetricsSection(allocator: Allocator, card: *CardBuilder, report: Report) !void {
    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        try appendMetricLabel(allocator, &hdr, "Metric            Total      30d       7d", card.color);
        try card.row(hdr.items);
    }

    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;

    try appendMetricTripleRow(allocator, card, "Sessions     ", .{
        std.fmt.bufPrint(&b1, "{d}", .{report.lifetime.sessions}) catch "0",
        std.fmt.bufPrint(&b2, "{d}", .{report.last_30d.sessions}) catch "0",
        std.fmt.bufPrint(&b3, "{d}", .{report.last_7d.sessions}) catch "0",
    }, .{ null, null, null });

    try appendMetricTripleRow(allocator, card, "Turns        ", .{
        std.fmt.bufPrint(&b1, "{d}", .{report.lifetime.turns}) catch "0",
        std.fmt.bufPrint(&b2, "{d}", .{report.last_30d.turns}) catch "0",
        std.fmt.bufPrint(&b3, "{d}", .{report.last_7d.turns}) catch "0",
    }, .{ null, null, null });

    try appendOutcomeRow(allocator, card, "Bash         ", .{
        .{ .ok = report.lifetime.bash_succeeded, .err = report.lifetime.bash_failed, .unk = report.lifetime.bash_unknown },
        .{ .ok = report.last_30d.bash_succeeded, .err = report.last_30d.bash_failed, .unk = report.last_30d.bash_unknown },
        .{ .ok = report.last_7d.bash_succeeded, .err = report.last_7d.bash_failed, .unk = report.last_7d.bash_unknown },
    });

    try appendOutcomeRow(allocator, card, "Codemode     ", .{
        .{ .ok = report.lifetime.exec_succeeded, .err = report.lifetime.exec_failed },
        .{ .ok = report.last_30d.exec_succeeded, .err = report.last_30d.exec_failed },
        .{ .ok = report.last_7d.exec_succeeded, .err = report.last_7d.exec_failed },
    });

    try appendMetricTripleRow(allocator, card, "Recall       ", .{
        formatRecallPct(&b1, report.lifetime),
        formatRecallPct(&b2, report.last_30d),
        formatRecallPct(&b3, report.last_7d),
    }, .{
        recallColor(report.lifetime),
        recallColor(report.last_30d),
        recallColor(report.last_7d),
    });

    try appendMetricTripleRow(allocator, card, "Tokens In    ", .{
        formatTokenCount(&b1, report.lifetime.tokens_in),
        formatTokenCount(&b2, report.last_30d.tokens_in),
        formatTokenCount(&b3, report.last_7d.tokens_in),
    }, .{ pal.entity, pal.entity, pal.entity });

    try appendMetricTripleRow(allocator, card, "Tokens Out   ", .{
        formatTokenCount(&b1, report.lifetime.tokens_out),
        formatTokenCount(&b2, report.last_30d.tokens_out),
        formatTokenCount(&b3, report.last_7d.tokens_out),
    }, .{ pal.keyword, pal.keyword, pal.keyword });
}

fn appendReliabilitySection(allocator: Allocator, card: *CardBuilder, report: Report) !void {
    var det1: [32]u8 = undefined;
    var det2: [32]u8 = undefined;
    var det3: [32]u8 = undefined;
    const bash_total = report.lifetime.bash_succeeded + report.lifetime.bash_failed + report.lifetime.bash_unknown;
    const exec_total = report.lifetime.exec_succeeded + report.lifetime.exec_failed;
    const bash_det = if (report.lifetime.bash_unknown > 0)
        std.fmt.bufPrint(&det1, "({d}✓ · {d}✗ · {d}?)", .{ report.lifetime.bash_succeeded, report.lifetime.bash_failed, report.lifetime.bash_unknown }) catch ""
    else
        std.fmt.bufPrint(&det1, "({d}✓ · {d}✗)", .{ report.lifetime.bash_succeeded, report.lifetime.bash_failed }) catch "";
    const exec_det = std.fmt.bufPrint(&det2, "({d}✓ · {d}✗)", .{ report.lifetime.exec_succeeded, report.lifetime.exec_failed }) catch "";
    const rec_det = std.fmt.bufPrint(&det3, "({d}/{d} hits)", .{ report.lifetime.recall_hits, report.lifetime.recall_queries }) catch "";

    try appendStatBarRow(allocator, card, "Bash", report.lifetime.bash_succeeded, bash_total, bash_det);
    try appendStatBarRow(allocator, card, "Codemode", report.lifetime.exec_succeeded, exec_total, exec_det);
    try appendStatBarRow(allocator, card, "Recall", report.lifetime.recall_hits, report.lifetime.recall_queries, rec_det);
    const mcp = report.lifetime.mcp;
    if (mcp.total() > 0) {
        try appendStatBarRow(allocator, card, "MCP", mcp.succeeded, mcp.total(), "success");
    }
}

const mcp_column_width = 11;
const mcp_windows = [_][]const u8{ "Total", "30d", "7d" };

fn appendMcpSection(allocator: Allocator, card: *CardBuilder, report: Report) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try appendMetricLabel(allocator, &line, "MCP servers", card.color);
    for (mcp_windows) |window| {
        try appendColoredRight(allocator, &line, mcp_column_width, window, pal.muted, false, card.color);
    }
    try card.row(line.items);

    try appendMcpRow(allocator, card, "All servers", .{ report.lifetime.mcp, report.last_30d.mcp, report.last_7d.mcp });
    for (report.mcp_servers) |server| {
        const name = try codeshape.stripAnsi(allocator, server.name);
        defer allocator.free(name);
        const label = singleLineMcpName(name);
        const counts = server.counts;
        try appendMcpRow(allocator, card, label, .{ counts.lifetime, counts.last_30d, counts.last_7d });
    }

    line.clearRetainingCapacity();
    try appendMetricLabel(allocator, &line, "✓ Success · ✗ Failed · ? Unresolved", card.color);
    try card.row(line.items);
}

fn singleLineMcpName(name: []u8) []const u8 {
    var write_index: usize = 0;
    var read_index: usize = 0;
    while (read_index < name.len) : (read_index += 1) {
        const byte = name[read_index];
        if (byte == 0xc2 and read_index + 1 < name.len and name[read_index + 1] >= 0x80 and name[read_index + 1] <= 0x9f) {
            read_index += 1;
            name[write_index] = ' ';
        } else {
            name[write_index] = if (std.ascii.isControl(byte)) ' ' else byte;
        }
        write_index += 1;
    }
    const label = std.mem.trim(u8, name[0..write_index], " ");
    return if (label.len > 0) label else "(unnamed)";
}

fn appendMcpRow(allocator: Allocator, card: *CardBuilder, label: []const u8, windows: [3]McpCounts) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    const label_width = codeshape.displayWidth(label);
    const inline_label = if (label_width <= mcp_column_width) label else "";
    try appendMetricLabel(allocator, &line, inline_label, card.color);
    try line.appendNTimes(allocator, ' ', mcp_column_width - codeshape.displayWidth(inline_label));

    var fits = true;
    for (windows) |counts| {
        const start = line.items.len;
        try line.append(allocator, ' ');
        try appendMcpCell(allocator, &line, counts, card.color);
        if (codeshape.displayWidth(line.items[start..]) > mcp_column_width) fits = false;
    }
    if (!fits or inline_label.len == 0) try appendMcpNameRow(allocator, card, label, label_width);
    if (fits) return card.row(line.items);

    for (mcp_windows, windows) |window, counts| {
        line.clearRetainingCapacity();
        try appendMetricLabel(allocator, &line, "  ", card.color);
        try line.print(allocator, "{s:<5}", .{window});
        try appendMcpCell(allocator, &line, counts, card.color);
        try card.row(line.items);
    }
}

fn appendMcpNameRow(allocator: Allocator, card: *CardBuilder, label: []const u8, width: usize) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    const max_width = card_inner_cols - 2;
    const truncated = width > max_width;
    const end = if (truncated) codeshape.nextColumnEnd(label, max_width - 1) else label.len;
    try appendMetricLabel(allocator, &line, label[0..end], card.color);
    if (truncated) try line.appendSlice(allocator, "…");
    try card.row(line.items);
}

fn appendMcpCell(allocator: Allocator, line: *std.ArrayList(u8), counts: McpCounts, color: bool) !void {
    if (counts.total() == 0) {
        try appendColoredRight(allocator, line, mcp_column_width - 1, "-", pal.muted, false, color);
    } else {
        try appendOutcomeCell(allocator, line, mcp_column_width - 1, counts.succeeded, counts.failed, counts.unresolved, color);
    }
}

fn appendThroughputSection(allocator: Allocator, card: *CardBuilder, report: Report) !void {
    {
        var th: std.ArrayList(u8) = .empty;
        defer th.deinit(allocator);
        try th.appendSlice(allocator, "  ");
        if (card.color) try th.appendSlice(allocator, pal.inline_code);
        try th.appendSlice(allocator, "Throughput");
        if (card.color) try th.appendSlice(allocator, pal.muted);
        try th.appendSlice(allocator, "      min / avg / peak");
        if (card.color) try th.appendSlice(allocator, pal.default_fg);
        try card.row(th.items);
    }

    inline for (.{
        .{ "Decode", "Life", report.lifetime },
        .{ "", "30d", report.last_30d },
        .{ "", "7d", report.last_7d },
    }) |entry| {
        const w = entry[2];
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        const min_s = if (w.tps_min) |v| std.fmt.bufPrint(&b1, "{d:.1}", .{v}) catch null else null;
        const avg_s = if (w.avgDecodeTps()) |v| std.fmt.bufPrint(&b2, "{d:.1}", .{v}) catch null else null;
        const peak_s = if (w.tps_peak) |v| std.fmt.bufPrint(&b3, "{d:.1}", .{v}) catch null else null;
        try appendTripletRow(allocator, card, entry[0], entry[1], min_s, avg_s, peak_s, "tok/s");
    }

    inline for (.{
        .{ "TTFT", "Life", report.lifetime },
        .{ "", "30d", report.last_30d },
        .{ "", "7d", report.last_7d },
    }) |entry| {
        const w = entry[2];
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        const min_s = if (w.ttft_min_ms) |v| formatDurationMs(&b1, v) else null;
        const avg_s = if (w.avgTtftMs()) |v| formatDurationMs(&b2, v) else null;
        const peak_s = if (w.ttft_peak_ms) |v| formatDurationMs(&b3, v) else null;
        try appendTripletRow(allocator, card, entry[0], entry[1], min_s, avg_s, peak_s, "");
    }
}

fn appendBreakdownSection(
    allocator: Allocator,
    card: *CardBuilder,
    title: []const u8,
    items: []const BreakdownEntry,
    accent: []const u8,
    show_col_headers: bool,
) !void {
    if (items.len == 0) return;

    var total_replies: u64 = 0;
    for (items) |it| total_replies += it.replies;

    {
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        try hdr.appendSlice(allocator, "  ");
        if (card.color) try hdr.appendSlice(allocator, accent);
        try hdr.print(allocator, "{s:<18}", .{title});
        if (show_col_headers) {
            if (card.color) try hdr.appendSlice(allocator, pal.muted);
            try hdr.appendSlice(allocator, "Share  Calls   Tokens");
        }
        if (card.color) try hdr.appendSlice(allocator, pal.default_fg);
        try card.row(hdr.items);
    }

    const max_rows = @min(items.len, 4);
    for (items[0..max_rows]) |item| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);

        var name_buf: [20]u8 = undefined;
        const shown_name = truncateName(&name_buf, item.name, 17);
        const pct: u64 = if (total_replies > 0) (item.replies * 100) / total_replies else 0;
        var pct_buf: [8]u8 = undefined;
        const pct_s = std.fmt.bufPrint(&pct_buf, "{d}%", .{pct}) catch "0%";
        var calls_buf: [16]u8 = undefined;
        const calls_s = std.fmt.bufPrint(&calls_buf, "{d}", .{item.replies}) catch "0";
        var tok_buf: [16]u8 = undefined;
        const tok_s = formatTokenCount(&tok_buf, item.tokens_in + item.tokens_out);

        try line.appendSlice(allocator, "  ");
        try line.appendSlice(allocator, shown_name);
        const name_vis = codeshape.displayWidth(shown_name);
        if (18 > name_vis) try line.appendNTimes(allocator, ' ', 18 - name_vis);
        try appendColoredRight(allocator, &line, 5, pct_s, pal.muted, false, card.color);
        try appendColoredRight(allocator, &line, 7, calls_s, null, false, card.color);
        try appendColoredRight(allocator, &line, 9, tok_s, accent, false, card.color);
        try card.row(line.items);
    }
}

fn truncateName(buf: []u8, raw: []const u8, max_cols: usize) []const u8 {
    if (codeshape.displayWidth(raw) <= max_cols) return raw;
    if (max_cols <= 1) return "…";
    const end = codeshape.nextColumnEnd(raw, max_cols - 1);
    const ell = "…";
    if (end + ell.len > buf.len) return raw[0..@min(raw.len, buf.len)];
    @memcpy(buf[0..end], raw[0..end]);
    @memcpy(buf[end .. end + ell.len], ell);
    return buf[0 .. end + ell.len];
}

fn formatRecallPct(buf: []u8, w: WindowCounts) []const u8 {
    if (w.recall_queries == 0) return "-";
    const pct = (w.recall_hits * 100) / w.recall_queries;
    return std.fmt.bufPrint(buf, "{d}%", .{pct}) catch "-";
}

fn recallColor(w: WindowCounts) ?[]const u8 {
    if (w.recall_queries == 0) return pal.muted;
    const pct = (w.recall_hits * 100) / w.recall_queries;
    if (pct >= 80) return pal.string;
    if (pct >= 50) return pal.number;
    return pal.negation;
}

fn formatTokenCount(buf: []u8, count: u64) []const u8 {
    if (count < 1000) return std.fmt.bufPrint(buf, "{d}", .{count}) catch "0";
    if (count < 1_000_000) {
        const k = @as(f64, @floatFromInt(count)) / 1000.0;
        return std.fmt.bufPrint(buf, "{d:.1}k", .{k}) catch "0";
    }
    const m = @as(f64, @floatFromInt(count)) / 1_000_000.0;
    return std.fmt.bufPrint(buf, "{d:.2}M", .{m}) catch "0";
}

fn formatDurationMs(buf: []u8, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch "-";
    const secs = @as(f64, @floatFromInt(ms)) / 1000.0;
    return std.fmt.bufPrint(buf, "{d:.2}s", .{secs}) catch "-";
}

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
    if (bytes < 1024 * 1024) {
        const kib = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} KiB", .{kib}) catch "0 KiB";
    }
    const mib = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    return std.fmt.bufPrint(buf, "{d:.1} MiB", .{mib}) catch "0 MiB";
}

fn formatCoverage(buf: []u8, earliest: ?i64, latest: ?i64) []const u8 {
    const start_ms = earliest orelse return "no recorded history";
    const end_ms = latest orelse start_ms;
    var s_date: [10]u8 = undefined;
    var e_date: [10]u8 = undefined;
    const s_str = formatIsoDate(&s_date, start_ms);
    const e_str = formatIsoDate(&e_date, end_ms);
    if (std.mem.eql(u8, s_str, e_str)) {
        return std.fmt.bufPrint(buf, "{s} (1d)", .{s_str}) catch "-";
    }
    const span_days: u64 = if (end_ms > start_ms) @intCast(@divTrunc(end_ms - start_ms, ms_per_day) + 1) else 1;
    return std.fmt.bufPrint(buf, "{s} .. {s} ({d}d)", .{ s_str, e_str, span_days }) catch "-";
}

fn formatIsoDate(buf: *[10]u8, timestamp_ms: i64) []const u8 {
    if (timestamp_ms < 0) return "1970-01-01";
    const secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch "1970-01-01";
}

test "formatStats renders aligned plain and colored cards with breakdowns, throughput, and scope-specific headers" {
    const allocator = std.testing.allocator;
    const providers = [_]BreakdownEntry{
        .{ .name = @constCast("chatgpt"), .replies = 3, .tokens_in = 3500, .tokens_out = 340 },
        .{ .name = @constCast("openai"), .replies = 2, .tokens_in = 1000, .tokens_out = 170 },
    };
    const models = [_]BreakdownEntry{
        .{ .name = @constCast("gpt-6.2-sol"), .replies = 3, .tokens_in = 3300, .tokens_out = 350 },
        .{ .name = @constCast("gpt-5.3-codex"), .replies = 2, .tokens_in = 1200, .tokens_out = 160 },
    };
    const efforts = [_]BreakdownEntry{
        .{ .name = @constCast("medium"), .replies = 3, .tokens_in = 1800, .tokens_out = 190 },
        .{ .name = @constCast("high"), .replies = 2, .tokens_in = 2700, .tokens_out = 320 },
    };
    const lifetime = WindowCounts{
        .sessions = 5,
        .turns = 5,
        .bash_succeeded = 3,
        .bash_failed = 2,
        .bash_unknown = 1,
        .exec_succeeded = 3,
        .exec_failed = 2,
        .recall_queries = 5,
        .recall_hits = 3,
        .tokens_in = 4500,
        .tokens_out = 510,
        .decode_tokens_total = 510,
        .decode_ms_total = 7000,
        .tps_samples = 5,
        .tps_min = 40.0,
        .tps_peak = 120.0,
        .ttft_samples = 5,
        .ttft_sum_ms = 2500,
        .ttft_min_ms = 200,
        .ttft_peak_ms = 1000,
    };

    const glob_rep = Report{
        .scope = .global,
        .workspaces_counted = 2,
        .journal_bytes = 2048,
        .earliest_timestamp_ms = 1_764_800_000_000 - 45 * ms_per_day,
        .latest_timestamp_ms = 1_764_800_000_000,
        .lifetime = lifetime,
        .last_30d = lifetime,
        .last_7d = lifetime,
        .providers = @constCast(providers[0..]),
        .models = @constCast(models[0..]),
        .efforts = @constCast(efforts[0..]),
    };

    const card = try formatStats(allocator, glob_rep, false);
    defer allocator.free(card);
    try std.testing.expect(std.mem.indexOf(u8, card, "Stats · Global") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "· 2 projects") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "workspace") == null);
    try std.testing.expect(std.mem.indexOf(u8, card, "60%") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "(3/5 hits)") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "4.5k") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "40.0 / 72.9 / 120.0 tok/s") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "200ms / 500ms / 1.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "gpt-6.2-sol") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "chatgpt") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "medium") != null);
    try std.testing.expect(std.mem.indexOf(u8, card, "XP") == null);
    try std.testing.expect(std.mem.indexOf(u8, card, "MCP") == null);

    var lines_it = std.mem.splitScalar(u8, card, '\n');
    while (lines_it.next()) |line| {
        try std.testing.expectEqual(@as(usize, card_inner_cols + 2), codeshape.displayWidth(line));
    }

    const color_card = try formatStats(allocator, glob_rep, true);
    defer allocator.free(color_card);
    var color_it = std.mem.splitScalar(u8, color_card, '\n');
    while (color_it.next()) |line| {
        try std.testing.expectEqual(@as(usize, card_inner_cols + 2), codeshape.displayWidth(line));
    }

    var proj_rep = glob_rep;
    proj_rep.scope = .project;
    proj_rep.workspaces_counted = 1;
    const proj_card = try formatStats(allocator, proj_rep, false);
    defer allocator.free(proj_card);
    try std.testing.expect(std.mem.indexOf(u8, proj_card, "Stats · Project") != null);
    try std.testing.expect(std.mem.indexOf(u8, proj_card, "1 project") == null);
}

test "MCP stats render all windows without clipping long server names or large outcome counts" {
    const allocator = std.testing.allocator;
    var servers = [_]stats.McpServerEntry{
        .{
            .name = @constCast("\x1b[31m資料-\nproduction\x1b[0m"),
            .counts = .{
                .lifetime = .{ .succeeded = 100, .failed = 20, .unresolved = 3 },
                .last_30d = .{ .succeeded = 5 },
                .last_7d = .{ .succeeded = 1 },
            },
        },
        .{
            .name = @constCast("backup"),
            .counts = .{ .lifetime = .{ .unresolved = 1 }, .last_30d = .{ .unresolved = 1 } },
        },
    };
    const report: Report = .{
        .scope = .project,
        .lifetime = .{ .mcp = .{ .succeeded = 100, .failed = 20, .unresolved = 4 } },
        .last_30d = .{ .mcp = .{ .succeeded = 5, .unresolved = 1 } },
        .last_7d = .{ .mcp = .{ .succeeded = 1 } },
        .mcp_servers = &servers,
    };
    const plain = try formatStats(allocator, report, false);
    defer allocator.free(plain);
    for ([_][]const u8{ "MCP servers", "資料- production", "100✓ 20✗ 3?", "0✓ 0✗ 1?", "80%  success", "? Unresolved" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, plain, label) != null);
    }
    try std.testing.expect(std.mem.indexOfScalar(u8, plain, 0x1b) == null);

    const colored = try formatStats(allocator, report, true);
    defer allocator.free(colored);
    const stripped = try codeshape.stripAnsi(allocator, colored);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings(plain, stripped);
    var lines = std.mem.splitScalar(u8, colored, '\n');
    while (lines.next()) |line| {
        try std.testing.expectEqual(card_inner_cols + 2, codeshape.displayWidth(line));
    }
}
