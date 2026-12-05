const std = @import("std");
const commands = @import("../agent/commands.zig");

pub const max_visible = 5;
const capacity = blk: {
    var count = commands.command_registry.len;
    for (commands.command_registry) |spec| count += spec.aliases.len;
    break :blk count;
};

pub const Match = struct {
    name: []const u8,
    description: []const u8,
    score: i32,
};

pub const Menu = struct {
    matches: [capacity]Match = undefined,
    len: usize = 0,
    selected: usize = 0,
    token_start: usize = 0,
    token_end: usize = 0,
    draft_revision: u64 = 0,

    pub fn refresh(self: *Menu, text: []const u8, cursor: usize, revision: u64, orchestrator: bool) void {
        self.len = 0;
        self.selected = 0;
        self.draft_revision = revision;
        const command = std.mem.trimStart(u8, text, " \t");
        if (command.len == 0 or command[0] != '/' or std.mem.indexOfScalar(u8, text, '\n') != null) return;
        const start = text.len - command.len;
        const end = start + (std.mem.indexOfAny(u8, command, " \t") orelse command.len);
        if (cursor <= start or cursor > end or std.mem.indexOfScalar(u8, text[start + 1 .. end], '/') != null) return;
        self.token_start = start;
        self.token_end = end;
        const query = text[start + 1 .. cursor];

        for (&commands.command_registry) |*spec| {
            if (spec.orchestrator_only and !orchestrator) continue;
            self.addMatch(query, spec.spelling(), spec.description);
            if (query.len != 0) {
                for (spec.aliases) |alias| {
                    if (std.ascii.startsWithIgnoreCase(alias, query)) self.addMatch(query, alias, spec.description);
                }
            }
        }
    }

    fn addMatch(self: *Menu, query: []const u8, name: []const u8, description: []const u8) void {
        const rank = matchScore(query, name) orelse return;
        var i = self.len;
        while (i > 0 and self.matches[i - 1].score > rank) : (i -= 1) {
            self.matches[i] = self.matches[i - 1];
        }
        self.matches[i] = .{ .name = name, .description = description, .score = rank };
        self.len += 1;
    }

    pub fn move(self: *Menu, up: bool) void {
        self.selected = if (up)
            (if (self.selected == 0) self.len - 1 else self.selected - 1)
        else
            (self.selected + 1) % self.len;
    }

    pub fn firstVisible(self: *const Menu, visible: usize) usize {
        return @min(self.selected -| (visible / 2), self.len -| visible);
    }
};

fn matchScore(query: []const u8, name: []const u8) ?i32 {
    if (query.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(name, query)) return -10000;
    if (std.ascii.startsWithIgnoreCase(name, query)) return -9000;
    var score: i32 = 0;
    var offset: usize = 0;
    var streak: i32 = 0;
    for (query) |byte| {
        const gap = std.mem.indexOfScalar(u8, name[offset..], std.ascii.toLower(byte)) orelse return null;
        const index = offset + gap;
        if (gap == 0) {
            streak += 1;
            score -= 5 * streak;
        } else {
            streak = 0;
            if (offset != 0) score += @intCast(2 * gap);
        }
        if (index == 0 or name[index - 1] == '-' or name[index - 1] == '_') score -= 10;
        score += @intCast(index);
        offset = index + 1;
    }
    return score;
}
