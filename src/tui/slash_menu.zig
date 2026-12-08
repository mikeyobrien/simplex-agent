const std = @import("std");
const commands = @import("../agent/commands.zig");

pub const max_visible = 5;
pub const max_skill_matches: usize = 128;

const static_capacity = blk: {
    var count = commands.command_registry.len;
    for (commands.command_registry) |spec| count += spec.aliases.len;
    break :blk count;
};
const capacity = static_capacity + max_skill_matches;

pub const SkillEntry = struct {
    command_name: []const u8,
    skill_name: []const u8,
    description: []const u8,
};

pub const Match = struct {
    name: []const u8,
    description: []const u8,
    score: i32,
};

const TokenSpan = struct {
    start: usize,
    end: usize,
    query: []const u8,
};

fn parseSlashToken(text: []const u8, cursor: usize) ?TokenSpan {
    const command = std.mem.trimStart(u8, text, " \t");
    if (command.len == 0 or command[0] != '/' or std.mem.indexOfScalar(u8, text, '\n') != null) return null;
    const start = text.len - command.len;
    const end = start + (std.mem.indexOfAny(u8, command, " \t") orelse command.len);
    if (cursor <= start or cursor > end or std.mem.indexOfScalar(u8, text[start + 1 .. end], '/') != null) return null;
    return .{
        .start = start,
        .end = end,
        .query = text[start + 1 .. cursor],
    };
}

pub fn isSlashQuery(text: []const u8, cursor: usize) bool {
    return parseSlashToken(text, cursor) != null;
}

pub const Menu = struct {
    matches: [capacity]Match = undefined,
    len: usize = 0,
    selected: usize = 0,
    token_start: usize = 0,
    token_end: usize = 0,
    draft_revision: u64 = 0,

    pub fn refresh(
        self: *Menu,
        text: []const u8,
        cursor: usize,
        revision: u64,
        assistant: bool,
        skills: []const SkillEntry,
    ) void {
        self.len = 0;
        self.selected = 0;
        self.draft_revision = revision;
        const token = parseSlashToken(text, cursor) orelse return;
        self.token_start = token.start;
        self.token_end = token.end;
        const query = token.query;

        for (&commands.command_registry) |*spec| {
            if (spec.assistant_only and !assistant) continue;
            self.addCommandMatch(query, spec.spelling(), spec.description);
            if (query.len != 0) {
                for (spec.aliases) |alias| {
                    if (std.ascii.startsWithIgnoreCase(alias, query)) {
                        self.addCommandMatch(query, alias, spec.description);
                    }
                }
            }
        }

        for (skills) |entry| {
            const rank = skillMatchScore(query, entry) orelse continue;
            self.insertMatch(entry.command_name, entry.description, rank);
        }
    }

    fn addCommandMatch(self: *Menu, query: []const u8, name: []const u8, description: []const u8) void {
        const rank = matchScore(query, name) orelse return;
        self.insertMatch(name, description, rank);
    }

    fn insertMatch(self: *Menu, name: []const u8, description: []const u8, rank: i32) void {
        if (self.len == capacity) {
            if (self.matches[capacity - 1].score <= rank) return;
            self.len -= 1;
        }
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

fn indexOfScalarIgnoreCase(haystack: []const u8, needle: u8) ?usize {
    const target = std.ascii.toLower(needle);
    for (haystack, 0..) |byte, idx| {
        if (std.ascii.toLower(byte) == target) return idx;
    }
    return null;
}

fn subsequenceScore(query: []const u8, name: []const u8) ?i32 {
    var score: i32 = 0;
    var offset: usize = 0;
    var streak: i32 = 0;
    for (query) |byte| {
        const gap = indexOfScalarIgnoreCase(name[offset..], byte) orelse return null;
        const index = offset + gap;
        if (gap == 0) {
            streak += 1;
            score -= 5 * streak;
        } else {
            streak = 0;
            if (offset != 0) score += @intCast(2 * gap);
        }
        if (index == 0 or name[index - 1] == '-' or name[index - 1] == ':' or name[index - 1] == '_') {
            score -= 10;
        }
        score += @intCast(index);
        offset = index + 1;
    }
    return score;
}

fn matchScore(query: []const u8, name: []const u8) ?i32 {
    if (query.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(name, query)) return -10000;
    if (std.ascii.startsWithIgnoreCase(name, query)) return -9000;
    return subsequenceScore(query, name);
}

fn skillMatchScore(query: []const u8, entry: SkillEntry) ?i32 {
    if (query.len == 0) return 1;
    if (std.ascii.eqlIgnoreCase(entry.command_name, query)) return -10000;
    if (std.ascii.startsWithIgnoreCase(entry.command_name, query)) {
        return if (std.ascii.startsWithIgnoreCase(query, "skill:")) -9000 else -8900;
    }
    if (std.ascii.eqlIgnoreCase(entry.skill_name, query)) return -8500;
    if (std.ascii.startsWithIgnoreCase(entry.skill_name, query)) return -8000;

    const bare = subsequenceScore(query, entry.skill_name);
    const full = subsequenceScore(query, entry.command_name);
    if (bare) |b| {
        const best = if (full) |f| @min(b, f) else b;
        return best + 5;
    }
    if (full) |f| return f + 5;
    return null;
}
