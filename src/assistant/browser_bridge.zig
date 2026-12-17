const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");

pub const max_session_name_len: usize = 64;
pub const max_profile_name_len: usize = 64;
pub const max_tab_id_len: usize = 64;
pub const max_url_len: usize = 4096;
pub const max_listed_sessions: usize = 16;
pub const default_stream_max_fps: u16 = 15;
pub const min_stream_max_fps: u16 = 1;
pub const max_stream_max_fps: u16 = 60;
pub const min_viewport_width: u16 = 320;
pub const max_viewport_width: u16 = 2560;
pub const min_viewport_height: u16 = 320;
pub const max_viewport_height: u16 = 2160;
pub const min_viewport_scale: u8 = 1;
pub const max_viewport_scale: u8 = 2;
pub const max_inspect_coord: u16 = 4096;
pub const ws_connect_timeout_ms: i64 = 2000;
pub const ws_magic_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Config = struct {
    bin_override: ?[]const u8 = null,
    profiles_dir_override: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    env_bin: ?[]const u8 = null,
    allowed_loopback_ports: []const u16 = &.{},
};

pub const ActionStatus = struct {
    status: u16,
    reason: []const u8,
    body: []u8,
};

pub const StreamTarget = union(enum) {
    ready: u16,
    not_installed,
    session_not_running,
    invalid_session,
    stream_unavailable: []u8,

    pub fn deinit(self: *StreamTarget, allocator: Allocator) void {
        switch (self.*) {
            .stream_unavailable => |msg| allocator.free(msg),
            else => {},
        }
    }
};

pub const UpstreamWsConn = struct {
    fd: std.posix.fd_t,
    trailing: []u8,

    pub fn deinit(self: *UpstreamWsConn, allocator: Allocator) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        allocator.free(self.trailing);
    }
};

const RunOutcome = union(enum) {
    ok: []u8,
    not_installed,
    failed: []u8,

    fn deinit(self: *RunOutcome, allocator: Allocator) void {
        switch (self.*) {
            .ok => |s| allocator.free(s),
            .failed => |s| allocator.free(s),
            .not_installed => {},
        }
    }
};

const StreamStatusInfo = struct {
    connected: bool = false,
    enabled: bool = false,
    screencasting: bool = false,
    port: u16 = 0,
};

const SessionSummary = struct {
    name: []u8,
    connected: bool,
    stream_enabled: bool,
    screencasting: bool,
    stream_port: ?u16,
    url: []u8,
    title: []u8,

    fn deinit(self: *SessionSummary, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.url);
        allocator.free(self.title);
    }
};

const TabSummary = struct {
    tabId: []u8,
    title: []u8,
    url: []u8,
    active: bool,
    keep: []u8,
    label: ?[]u8 = null,

    fn deinit(self: *TabSummary, allocator: Allocator) void {
        allocator.free(self.tabId);
        allocator.free(self.title);
        allocator.free(self.url);
        allocator.free(self.keep);
        if (self.label) |l| allocator.free(l);
    }
};

pub fn isValidSessionName(name: []const u8) bool {
    return isValidIdentifier(name, max_session_name_len);
}

pub fn isValidProfileName(name: []const u8) bool {
    return isValidIdentifier(name, max_profile_name_len);
}

pub fn isValidTabId(tab_id: []const u8) bool {
    return isValidIdentifier(tab_id, max_tab_id_len);
}

pub fn isInternalTestSession(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "factory_") or
        std.mem.startsWith(u8, name, "diag-") or
        std.mem.startsWith(u8, name, "live-smoke-");
}

fn isValidIdentifier(name: []const u8, max_len: usize) bool {
    if (name.len == 0 or name.len > max_len) return false;
    const first = name[0];
    if (!(std.ascii.isAlphanumeric(first) or first == '_')) return false;
    for (name[1..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

pub fn parseAllowedLoopbackPorts(allocator: Allocator, raw: []const u8) Allocator.Error![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(allocator);
    var iter = std.mem.splitAny(u8, raw, ", \t\r\n");
    while (iter.next()) |tok| {
        if (tok.len == 0) continue;
        const port = std.fmt.parseInt(u16, tok, 10) catch continue;
        if (port == 0) continue;
        var dup = false;
        for (list.items) |existing| {
            if (existing == port) {
                dup = true;
                break;
            }
        }
        if (!dup) try list.append(allocator, port);
    }
    return try list.toOwnedSlice(allocator);
}

const UrlValidateError = error{
    InvalidUrl,
    UnsupportedUrlScheme,
    BlockedUrlHost,
    OutOfMemory,
};

pub fn normalizeAndValidateUrl(allocator: Allocator, raw: []const u8) UrlValidateError![]u8 {
    return normalizeAndValidateUrlWithConfig(allocator, raw, .{});
}

pub fn normalizeAndValidateUrlWithConfig(allocator: Allocator, raw: []const u8, cfg: Config) UrlValidateError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_url_len) return error.InvalidUrl;
    for (trimmed) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.InvalidUrl;
    }

    if (std.ascii.eqlIgnoreCase(trimmed, "about:blank")) {
        return try allocator.dupe(u8, "about:blank");
    }

    var candidate: []u8 = undefined;
    if (startsWithIgnoreCase(trimmed, "http://") or startsWithIgnoreCase(trimmed, "https://")) {
        if (hasAsciiWhitespace(trimmed)) return error.InvalidUrl;
        candidate = try allocator.dupe(u8, trimmed);
    } else {
        if (std.mem.indexOf(u8, trimmed, "://") != null) {
            return error.UnsupportedUrlScheme;
        }
        if (startsWithIgnoreCase(trimmed, "javascript:") or
            startsWithIgnoreCase(trimmed, "file:") or
            startsWithIgnoreCase(trimmed, "chrome:") or
            startsWithIgnoreCase(trimmed, "edge:") or
            startsWithIgnoreCase(trimmed, "about:") or
            startsWithIgnoreCase(trimmed, "data:") or
            startsWithIgnoreCase(trimmed, "blob:") or
            startsWithIgnoreCase(trimmed, "view-source:") or
            startsWithIgnoreCase(trimmed, "ws:") or
            startsWithIgnoreCase(trimmed, "wss:"))
        {
            return error.UnsupportedUrlScheme;
        }
        if (hasAsciiWhitespace(trimmed)) return error.InvalidUrl;

        const use_http = startsWithIgnoreCase(trimmed, "localhost") or
            std.mem.startsWith(u8, trimmed, "127.") or
            std.mem.startsWith(u8, trimmed, "[::1]");
        const prefix: []const u8 = if (use_http) "http://" else "https://";
        candidate = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, trimmed });
        if (candidate.len > max_url_len) {
            allocator.free(candidate);
            return error.InvalidUrl;
        }
    }
    errdefer allocator.free(candidate);

    try enforceUrlNetworkPolicy(candidate, cfg);
    return candidate;
}

const ParsedAuthority = struct {
    host: []const u8,
    port: u16,
    is_ipv6_literal: bool,
};

fn parseHttpAuthority(url: []const u8) error{InvalidUrl}!ParsedAuthority {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return error.InvalidUrl;
    const is_https = std.ascii.eqlIgnoreCase(url[0..scheme_end], "https");
    const default_port: u16 = if (is_https) 443 else 80;
    const rest = url[scheme_end + 3 ..];
    if (rest.len == 0) return error.InvalidUrl;

    var auth_end = rest.len;
    for (rest, 0..) |ch, i| {
        if (ch == '/' or ch == '?' or ch == '#') {
            auth_end = i;
            break;
        }
        if (ch == '\\') return error.InvalidUrl;
    }
    const authority = rest[0..auth_end];
    if (authority.len == 0) return error.InvalidUrl;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;

    if (authority[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        const host = authority[1..close_bracket];
        if (host.len == 0) return error.InvalidUrl;
        const after = authority[close_bracket + 1 ..];
        var port = default_port;
        if (after.len > 0) {
            if (after[0] != ':' or after.len == 1) return error.InvalidUrl;
            port = std.fmt.parseInt(u16, after[1..], 10) catch return error.InvalidUrl;
            if (port == 0) return error.InvalidUrl;
        }
        return .{ .host = host, .port = port, .is_ipv6_literal = true };
    }

    if (std.mem.indexOfScalar(u8, authority, '[') != null or std.mem.indexOfScalar(u8, authority, ']') != null) {
        return error.InvalidUrl;
    }

    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority[0..colon], ':') != null) {
            return error.InvalidUrl;
        }
        const host = authority[0..colon];
        const port_str = authority[colon + 1 ..];
        if (host.len == 0 or port_str.len == 0) return error.InvalidUrl;
        const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidUrl;
        if (port == 0) return error.InvalidUrl;
        return .{ .host = host, .port = port, .is_ipv6_literal = false };
    }

    return .{ .host = authority, .port = default_port, .is_ipv6_literal = false };
}

fn isAllowedLoopbackPort(cfg: Config, port: u16) bool {
    for (cfg.allowed_loopback_ports) |allowed| {
        if (allowed == port) return true;
    }
    return false;
}

const IpClass = enum {
    public,
    loopback,
    blocked,
};

fn classifyIpv4(octets: [4]u8) IpClass {
    const a = octets[0];
    const b = octets[1];
    if (a == 127) return .loopback;
    if (a == 0) return .blocked;
    if (a == 10) return .blocked;
    if (a == 172 and b >= 16 and b <= 31) return .blocked;
    if (a == 192 and b == 168) return .blocked;
    if (a == 100 and b >= 64 and b <= 127) return .blocked;
    if (a == 169 and b == 254) return .blocked;
    if (a >= 224) return .blocked;
    return .public;
}

fn parseStrictIpv4(host: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var iter = std.mem.splitScalar(u8, host, '.');
    while (iter.next()) |part| {
        if (count >= 4 or part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        for (part) |ch| {
            if (!std.ascii.isDigit(ch)) return null;
        }
        const val = std.fmt.parseInt(u16, part, 10) catch return null;
        if (val > 255) return null;
        octets[count] = @intCast(val);
        count += 1;
    }
    if (count != 4) return null;
    return octets;
}

fn looksLikeObfuscatedNumericIp(host: []const u8) bool {
    if (host.len == 0) return true;
    var all_numeric_parts = true;
    var iter = std.mem.splitScalar(u8, host, '.');
    while (iter.next()) |part| {
        if (part.len == 0) return true;
        if (startsWithIgnoreCase(part, "0x")) {
            if (part.len <= 2) return true;
            for (part[2..]) |ch| {
                if (!std.ascii.isHex(ch)) {
                    all_numeric_parts = false;
                    break;
                }
            }
        } else {
            for (part) |ch| {
                if (!std.ascii.isDigit(ch)) {
                    all_numeric_parts = false;
                    break;
                }
            }
        }
    }
    return all_numeric_parts;
}

fn parseIpv6Bytes(raw_host: []const u8) ?[16]u8 {
    if (std.mem.indexOfScalar(u8, raw_host, '%') != null) return null;

    var buf: [16]u8 = @splat(0);
    var head: [8]u16 = undefined;
    var head_len: usize = 0;
    var tail: [8]u16 = undefined;
    var tail_len: usize = 0;
    var seen_double_colon = false;

    var i: usize = 0;
    if (raw_host.len >= 2 and raw_host[0] == ':' and raw_host[1] == ':') {
        seen_double_colon = true;
        i = 2;
        if (i == raw_host.len) return buf;
    } else if (raw_host.len > 0 and raw_host[0] == ':') {
        return null;
    }

    while (i < raw_host.len) {
        const rest = raw_host[i..];
        const next_colon = std.mem.indexOfScalar(u8, rest, ':');
        const token = if (next_colon) |c| rest[0..c] else rest;

        if (std.mem.indexOfScalar(u8, token, '.') != null) {
            if (next_colon != null) return null;
            const v4 = parseStrictIpv4(token) orelse return null;
            const hi: u16 = (@as(u16, v4[0]) << 8) | @as(u16, v4[1]);
            const lo: u16 = (@as(u16, v4[2]) << 8) | @as(u16, v4[3]);
            if (seen_double_colon) {
                if (head_len + tail_len + 2 > 8) return null;
                tail[tail_len] = hi;
                tail[tail_len + 1] = lo;
                tail_len += 2;
            } else {
                if (head_len + 2 > 8) return null;
                head[head_len] = hi;
                head[head_len + 1] = lo;
                head_len += 2;
            }
            i = raw_host.len;
            break;
        }

        if (token.len == 0 or token.len > 4) return null;
        for (token) |ch| {
            if (!std.ascii.isHex(ch)) return null;
        }
        const word = std.fmt.parseInt(u16, token, 16) catch return null;
        if (seen_double_colon) {
            if (head_len + tail_len >= 8) return null;
            tail[tail_len] = word;
            tail_len += 1;
        } else {
            if (head_len >= 8) return null;
            head[head_len] = word;
            head_len += 1;
        }

        if (next_colon) |c| {
            i += c + 1;
            if (i < raw_host.len and raw_host[i] == ':') {
                if (seen_double_colon) return null;
                seen_double_colon = true;
                i += 1;
                if (i == raw_host.len) break;
            } else if (i == raw_host.len) {
                return null;
            }
        } else {
            i = raw_host.len;
        }
    }

    if (!seen_double_colon and head_len != 8) return null;
    if (seen_double_colon and head_len + tail_len >= 8) return null;

    for (0..head_len) |idx| {
        buf[idx * 2] = @intCast((head[idx] >> 8) & 0xff);
        buf[idx * 2 + 1] = @intCast(head[idx] & 0xff);
    }
    const tail_start = 8 - tail_len;
    for (0..tail_len) |idx| {
        const dst = tail_start + idx;
        buf[dst * 2] = @intCast((tail[idx] >> 8) & 0xff);
        buf[dst * 2 + 1] = @intCast(tail[idx] & 0xff);
    }
    return buf;
}

fn classifyIpv6(bytes: [16]u8) IpClass {
    var all_zero = true;
    for (bytes) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) return .blocked;

    var is_loopback = bytes[15] == 1;
    if (is_loopback) {
        for (bytes[0..15]) |b| {
            if (b != 0) {
                is_loopback = false;
                break;
            }
        }
    }
    if (is_loopback) return .loopback;

    var is_v4_mapped = bytes[10] == 0xff and bytes[11] == 0xff;
    if (is_v4_mapped) {
        for (bytes[0..10]) |b| {
            if (b != 0) {
                is_v4_mapped = false;
                break;
            }
        }
    }
    if (is_v4_mapped) {
        return classifyIpv4(.{ bytes[12], bytes[13], bytes[14], bytes[15] });
    }

    var is_v4_compat = true;
    for (bytes[0..12]) |b| {
        if (b != 0) {
            is_v4_compat = false;
            break;
        }
    }
    if (is_v4_compat) {
        return classifyIpv4(.{ bytes[12], bytes[13], bytes[14], bytes[15] });
    }

    if (bytes[0] == 0x00 and bytes[1] == 0x64 and bytes[2] == 0xff and bytes[3] == 0x9b) {
        var zero_mid = true;
        for (bytes[4..12]) |b| {
            if (b != 0) {
                zero_mid = false;
                break;
            }
        }
        if (zero_mid) return classifyIpv4(.{ bytes[12], bytes[13], bytes[14], bytes[15] });
    }

    if ((bytes[0] & 0xfe) == 0xfc) return .blocked;
    if (bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0x80) return .blocked;
    if (bytes[0] == 0xff) return .blocked;
    return .public;
}

fn enforceUrlNetworkPolicy(url: []const u8, cfg: Config) UrlValidateError!void {
    const auth = try parseHttpAuthority(url);

    if (auth.is_ipv6_literal) {
        const bytes = parseIpv6Bytes(auth.host) orelse return error.InvalidUrl;
        switch (classifyIpv6(bytes)) {
            .public => return,
            .loopback => {
                if (isAllowedLoopbackPort(cfg, auth.port)) return;
                return error.BlockedUrlHost;
            },
            .blocked => return error.BlockedUrlHost,
        }
    }

    const host_clean = std.mem.trimEnd(u8, auth.host, ".");
    if (host_clean.len == 0) return error.InvalidUrl;

    for (host_clean) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-')) {
            return error.InvalidUrl;
        }
    }

    if (std.ascii.eqlIgnoreCase(host_clean, "localhost") or endsWithIgnoreCase(host_clean, ".localhost")) {
        if (isAllowedLoopbackPort(cfg, auth.port)) return;
        return error.BlockedUrlHost;
    }
    if (std.ascii.eqlIgnoreCase(host_clean, "metadata.google.internal") or
        std.ascii.eqlIgnoreCase(host_clean, "metadata") or
        endsWithIgnoreCase(host_clean, ".internal"))
    {
        return error.BlockedUrlHost;
    }

    if (parseStrictIpv4(host_clean)) |octets| {
        switch (classifyIpv4(octets)) {
            .public => return,
            .loopback => {
                if (isAllowedLoopbackPort(cfg, auth.port)) return;
                return error.BlockedUrlHost;
            },
            .blocked => return error.BlockedUrlHost,
        }
    }

    if (looksLikeObfuscatedNumericIp(host_clean)) {
        return error.BlockedUrlHost;
    }
}

fn hasAsciiWhitespace(s: []const u8) bool {
    for (s) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') return true;
    }
    return false;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

pub fn parsePacing(raw: ?[]const u8) []const u8 {
    if (raw) |val| {
        if (std.mem.eql(u8, val, "push")) return "push";
    }
    return "ack";
}

pub fn parseMaxFps(raw: ?[]const u8) u16 {
    const text = raw orelse return default_stream_max_fps;
    if (text.len == 0) return default_stream_max_fps;
    const parsed = std.fmt.parseInt(u16, text, 10) catch return default_stream_max_fps;
    if (parsed < min_stream_max_fps) return min_stream_max_fps;
    if (parsed > max_stream_max_fps) return max_stream_max_fps;
    return parsed;
}

pub fn clampViewportWidth(raw: i64) u16 {
    if (raw < min_viewport_width) return min_viewport_width;
    if (raw > max_viewport_width) return max_viewport_width;
    return @intCast(raw);
}

pub fn clampViewportHeight(raw: i64) u16 {
    if (raw < min_viewport_height) return min_viewport_height;
    if (raw > max_viewport_height) return max_viewport_height;
    return @intCast(raw);
}

pub fn clampViewportScale(raw: i64) u8 {
    if (raw < min_viewport_scale) return min_viewport_scale;
    if (raw > max_viewport_scale) return max_viewport_scale;
    return @intCast(raw);
}

pub fn clampInspectCoord(raw: i64) u16 {
    if (raw < 0) return 0;
    if (raw > max_inspect_coord) return max_inspect_coord;
    return @intCast(raw);
}

pub fn resolveProfilesDir(allocator: Allocator, cfg: Config) Allocator.Error!?[]u8 {
    if (cfg.profiles_dir_override) |override| {
        if (override.len > 0) return try allocator.dupe(u8, override);
    }
    if (cfg.home_dir) |home| {
        if (home.len > 0) {
            return try std.fs.path.join(allocator, &.{ home, ".agent-browser", "profiles" });
        }
    }
    return null;
}

pub fn listSavedProfiles(allocator: Allocator, io: Io, profiles_dir: ?[]const u8) Allocator.Error!std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    const dir_path = profiles_dir orelse return names;
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return names;
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (!isValidProfileName(entry.name)) continue;
        const dup = try allocator.dupe(u8, entry.name);
        names.append(allocator, dup) catch |err| {
            allocator.free(dup);
            return err;
        };
    }

    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return names;
}

fn ensureProfileDir(allocator: Allocator, io: Io, profiles_dir: []const u8, profile_name: []const u8) ![]u8 {
    if (!isValidProfileName(profile_name)) return error.InvalidProfileName;
    const full_path = try std.fs.path.join(allocator, &.{ profiles_dir, profile_name });
    errdefer allocator.free(full_path);
    try std.Io.Dir.cwd().createDirPath(io, full_path);
    return full_path;
}

fn runAgentBrowser(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    subargs: []const []const u8,
    timeout_secs: i64,
) Allocator.Error!RunOutcome {
    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(allocator);
    var owned_local: ?[]u8 = null;
    defer if (owned_local) |p| allocator.free(p);

    if (cfg.bin_override) |override| {
        if (override.len > 0) try candidates.append(allocator, override);
    } else {
        if (cfg.env_bin) |eb| {
            if (eb.len > 0) try candidates.append(allocator, eb);
        }
        if (cfg.home_dir) |home| {
            if (home.len > 0) {
                owned_local = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "agent-browser" });
                try candidates.append(allocator, owned_local.?);
            }
        }
        try candidates.append(allocator, "/usr/local/bin/agent-browser");
        try candidates.append(allocator, "/usr/bin/agent-browser");
        try candidates.append(allocator, "agent-browser");
    }

    var argv = try allocator.alloc([]const u8, subargs.len + 1);
    defer allocator.free(argv);
    for (subargs, 0..) |arg, idx| {
        argv[idx + 1] = arg;
    }

    for (candidates.items) |bin| {
        argv[0] = bin;
        const result = std.process.run(allocator, io, .{
            .argv = argv,
            .stdout_limit = .limited(512 * 1024),
            .stderr_limit = .limited(32 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_secs), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const msg = try std.fmt.allocPrint(allocator, "agent-browser failed: {s}", .{@errorName(err)});
                return .{ .failed = msg };
            },
        };
        defer allocator.free(result.stderr);

        if (result.term == .exited and result.term.exited == 0) {
            if (checkJsonSuccessFalse(allocator, result.stdout)) |err_msg| {
                allocator.free(result.stdout);
                return .{ .failed = err_msg };
            }
            return .{ .ok = result.stdout };
        }
        defer allocator.free(result.stdout);

        if (extractJsonErrorField(allocator, result.stdout)) |err_msg| {
            return .{ .failed = err_msg };
        }
        const trimmed_err = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (trimmed_err.len > 0) {
            const capped = trimmed_err[0..@min(trimmed_err.len, 512)];
            return .{ .failed = try allocator.dupe(u8, capped) };
        }
        const trimmed_out = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (trimmed_out.len > 0) {
            const capped = trimmed_out[0..@min(trimmed_out.len, 512)];
            return .{ .failed = try allocator.dupe(u8, capped) };
        }
        return .{ .failed = try allocator.dupe(u8, "agent-browser command failed") };
    }

    return .not_installed;
}

fn checkJsonSuccessFalse(allocator: Allocator, raw: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const ok_val = parsed.value.object.get("success") orelse parsed.value.object.get("ok") orelse return null;
    if (ok_val != .bool or ok_val.bool) return null;
    if (parsed.value.object.get("error")) |err_val| {
        if (err_val == .string and err_val.string.len > 0) {
            const capped = err_val.string[0..@min(err_val.string.len, 512)];
            return allocator.dupe(u8, capped) catch null;
        }
    }
    if (parsed.value.object.get("message")) |msg_val| {
        if (msg_val == .string and msg_val.string.len > 0) {
            const capped = msg_val.string[0..@min(msg_val.string.len, 512)];
            return allocator.dupe(u8, capped) catch null;
        }
    }
    return allocator.dupe(u8, "agent-browser reported failure") catch null;
}

fn extractJsonErrorField(allocator: Allocator, raw: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const err_val = parsed.value.object.get("error") orelse return null;
    if (err_val != .string or err_val.string.len == 0) return null;
    const capped = err_val.string[0..@min(err_val.string.len, 512)];
    return allocator.dupe(u8, capped) catch null;
}

pub fn parseSessionListJson(allocator: Allocator, raw: []const u8) Allocator.Error!std.ArrayList([]u8) {
    return parseSessionListJsonOpts(allocator, raw, true);
}

fn parseSessionListJsonOpts(allocator: Allocator, raw: []const u8, filter_internal: bool) Allocator.Error!std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    if (parsed.value.object.get("success")) |sv| {
        if (sv == .bool and !sv.bool) return out;
    }
    const data_val = parsed.value.object.get("data") orelse return out;
    if (data_val != .object) return out;
    const arr_val = data_val.object.get("sessions") orelse return out;
    if (arr_val != .array) return out;
    for (arr_val.array.items) |item| {
        if (out.items.len >= max_listed_sessions) break;
        if (item != .string) continue;
        if (!isValidSessionName(item.string)) continue;
        if (filter_internal and isInternalTestSession(item.string)) continue;
        const dup = try allocator.dupe(u8, item.string);
        out.append(allocator, dup) catch |err| {
            allocator.free(dup);
            return err;
        };
    }
    return out;
}

pub fn parseStreamStatusJson(allocator: Allocator, raw: []const u8) StreamStatusInfo {
    var info: StreamStatusInfo = .{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return info;
    defer parsed.deinit();
    if (parsed.value != .object) return info;
    const data_val = parsed.value.object.get("data") orelse return info;
    if (data_val != .object) return info;
    if (data_val.object.get("connected")) |v| {
        if (v == .bool) info.connected = v.bool;
    }
    if (data_val.object.get("enabled")) |v| {
        if (v == .bool) info.enabled = v.bool;
    }
    if (data_val.object.get("screencasting")) |v| {
        if (v == .bool) info.screencasting = v.bool;
    }
    if (data_val.object.get("port")) |v| {
        if (v == .integer and v.integer > 0 and v.integer <= 65535) {
            info.port = @intCast(v.integer);
        }
    }
    return info;
}

fn parseTabsJson(allocator: Allocator, raw: []const u8) Allocator.Error!std.ArrayList(TabSummary) {
    var out: std.ArrayList(TabSummary) = .empty;
    errdefer {
        for (out.items) |*t| t.deinit(allocator);
        out.deinit(allocator);
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const data_val = parsed.value.object.get("data") orelse return out;
    if (data_val != .object) return out;
    const tabs_val = data_val.object.get("tabs") orelse return out;
    if (tabs_val != .array) return out;

    for (tabs_val.array.items) |item| {
        if (out.items.len >= 32) break;
        if (item != .object) continue;
        const obj = item.object;
        const tab_id = if (obj.get("tabId")) |v| (if (v == .string) v.string else "") else "";
        if (tab_id.len == 0 or !isValidTabId(tab_id)) continue;
        const title = if (obj.get("title")) |v| (if (v == .string) v.string else "") else "";
        const url = if (obj.get("url")) |v| (if (v == .string) v.string else "") else "";
        const active = if (obj.get("active")) |v| (if (v == .bool) v.bool else false) else false;
        const keep = if (obj.get("keep")) |v| (if (v == .string) v.string else "throttled") else "throttled";
        const label_slice: ?[]const u8 = if (obj.get("label")) |v| (if (v == .string and v.string.len > 0) v.string else null) else null;

        var summary = TabSummary{
            .tabId = try allocator.dupe(u8, tab_id),
            .title = try allocator.dupe(u8, title[0..@min(title.len, 256)]),
            .url = try allocator.dupe(u8, url[0..@min(url.len, max_url_len)]),
            .active = active,
            .keep = try allocator.dupe(u8, keep[0..@min(keep.len, 32)]),
            .label = if (label_slice) |l| try allocator.dupe(u8, l[0..@min(l.len, 64)]) else null,
        };
        out.append(allocator, summary) catch |err| {
            summary.deinit(allocator);
            return err;
        };
    }
    return out;
}

fn parseDataStringField(allocator: Allocator, raw: []const u8, field: []const u8) Allocator.Error!?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const data_val = parsed.value.object.get("data") orelse return null;
    if (data_val != .object) return null;
    const field_val = data_val.object.get(field) orelse return null;
    if (field_val != .string) return null;
    return try allocator.dupe(u8, field_val.string);
}

fn fetchSessionSummary(allocator: Allocator, io: Io, cfg: Config, session_name: []const u8) Allocator.Error!SessionSummary {
    var status_info: StreamStatusInfo = .{};
    var st_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "stream", "status" }, 5);
    defer st_out.deinit(allocator);
    if (st_out == .ok) {
        status_info = parseStreamStatusJson(allocator, st_out.ok);
    }

    var url_str: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(url_str);
    var title_str: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(title_str);

    if (status_info.connected) {
        var url_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "get", "url" }, 4);
        defer url_out.deinit(allocator);
        if (url_out == .ok) {
            if (try parseDataStringField(allocator, url_out.ok, "url")) |u| {
                allocator.free(url_str);
                url_str = u;
            }
        }
        var title_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "get", "title" }, 4);
        defer title_out.deinit(allocator);
        if (title_out == .ok) {
            if (try parseDataStringField(allocator, title_out.ok, "title")) |t| {
                allocator.free(title_str);
                title_str = t;
            }
        }
    }

    return .{
        .name = try allocator.dupe(u8, session_name),
        .connected = status_info.connected,
        .stream_enabled = status_info.enabled,
        .screencasting = status_info.screencasting,
        .stream_port = if (status_info.port > 0) status_info.port else null,
        .url = url_str,
        .title = title_str,
    };
}

pub fn listSessionsJson(allocator: Allocator, io: Io, cfg: Config) Allocator.Error![]u8 {
    const res = try listSessionsStatus(allocator, io, cfg);
    return res.body;
}

pub fn listSessionsStatus(allocator: Allocator, io: Io, cfg: Config) Allocator.Error!ActionStatus {
    const profiles_dir = try resolveProfilesDir(allocator, cfg);
    defer if (profiles_dir) |p| allocator.free(p);

    var profiles = try listSavedProfiles(allocator, io, profiles_dir);
    defer {
        for (profiles.items) |p| allocator.free(p);
        profiles.deinit(allocator);
    }

    var list_out = try runAgentBrowser(allocator, io, cfg, &.{ "session", "list", "--json" }, 5);
    defer list_out.deinit(allocator);

    var json_out: std.Io.Writer.Allocating = .init(allocator);
    errdefer json_out.deinit();

    switch (list_out) {
        .not_installed => {
            std.json.Stringify.value(.{
                .ok = true,
                .available = false,
                .@"error" = "agent_browser_not_installed",
                .profiles_dir = profiles_dir orelse "",
                .profiles = profiles.items,
                .sessions = @as([]const []const u8, &.{}),
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{ .status = 200, .reason = "OK", .body = try json_out.toOwnedSlice() };
        },
        .failed => |msg| {
            std.json.Stringify.value(.{
                .ok = false,
                .available = true,
                .@"error" = "session_list_failed",
                .message = msg,
                .profiles_dir = profiles_dir orelse "",
                .profiles = profiles.items,
                .sessions = @as([]const []const u8, &.{}),
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{ .status = 502, .reason = "Bad Gateway", .body = try json_out.toOwnedSlice() };
        },
        .ok => |stdout| {
            var session_names = try parseSessionListJsonOpts(allocator, stdout, true);
            defer {
                for (session_names.items) |s| allocator.free(s);
                session_names.deinit(allocator);
            }

            var summaries: std.ArrayList(SessionSummary) = .empty;
            defer {
                for (summaries.items) |*s| s.deinit(allocator);
                summaries.deinit(allocator);
            }

            for (session_names.items) |sname| {
                const summary = try fetchSessionSummary(allocator, io, cfg, sname);
                summaries.append(allocator, summary) catch |err| {
                    var copy = summary;
                    copy.deinit(allocator);
                    return err;
                };
            }

            std.json.Stringify.value(.{
                .ok = true,
                .available = true,
                .profiles_dir = profiles_dir orelse "",
                .profiles = profiles.items,
                .sessions = summaries.items,
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{ .status = 200, .reason = "OK", .body = try json_out.toOwnedSlice() };
        },
    }
}

fn encodeUrlValidationError(allocator: Allocator, err: anyerror) Allocator.Error!ActionStatus {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedUrlScheme => encodeErrorStatus(allocator, 400, "Bad Request", "unsupported_url_scheme", "Only http://, https://, and about:blank URLs are allowed."),
        error.BlockedUrlHost => encodeErrorStatus(allocator, 403, "Forbidden", "blocked_url_host", "Target host is blocked by Simplex SSRF network policy."),
        else => encodeErrorStatus(allocator, 400, "Bad Request", "invalid_url", "URL is invalid or too long."),
    };
}

pub fn launchSession(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_opt: ?[]const u8,
    profile_opt: ?[]const u8,
    url_opt: ?[]const u8,
) Allocator.Error!ActionStatus {
    const trimmed_profile = if (profile_opt) |p| std.mem.trim(u8, p, " \t\r\n") else "";
    if (trimmed_profile.len > 0 and !isValidProfileName(trimmed_profile)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_profile", "Profile name must use letters, digits, hyphens, or underscores.");
    }

    const trimmed_session = if (session_opt) |s| std.mem.trim(u8, s, " \t\r\n") else "";
    const session_name: []const u8 = if (trimmed_session.len > 0)
        trimmed_session
    else if (trimmed_profile.len > 0)
        trimmed_profile
    else
        "default";
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Session name must start with a letter, digit, or underscore and use only letters, digits, hyphens, or underscores.");
    }

    const raw_url = if (url_opt) |u| std.mem.trim(u8, u, " \t\r\n") else "";
    const target_url: []u8 = if (raw_url.len == 0)
        try allocator.dupe(u8, "about:blank")
    else
        normalizeAndValidateUrlWithConfig(allocator, raw_url, cfg) catch |err| {
            return try encodeUrlValidationError(allocator, err);
        };
    defer allocator.free(target_url);

    var profile_path: ?[]u8 = null;
    defer if (profile_path) |pp| allocator.free(pp);
    if (trimmed_profile.len > 0) {
        const profiles_dir = (try resolveProfilesDir(allocator, cfg)) orelse {
            return try encodeErrorStatus(allocator, 500, "Internal Server Error", "profiles_dir_unavailable", "Unable to resolve persistent profiles directory.");
        };
        defer allocator.free(profiles_dir);
        profile_path = ensureProfileDir(allocator, io, profiles_dir, trimmed_profile) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try encodeErrorStatus(allocator, 500, "Internal Server Error", "profile_create_failed", "Failed to create persistent profile directory."),
        };
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "--session", session_name });
    if (profile_path) |pp| {
        try args.appendSlice(allocator, &.{ "--profile", pp });
    }
    if (builtin.os.tag == .linux) {
        try args.appendSlice(allocator, &.{ "--args", "--no-sandbox" });
    }
    try args.appendSlice(allocator, &.{ "--json", "open", "--", target_url });

    var open_out = try runAgentBrowser(allocator, io, cfg, args.items, 25);
    defer open_out.deinit(allocator);

    switch (open_out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_launch_failed", msg),
        .ok => |stdout| {
            var st_info: StreamStatusInfo = .{};
            var st_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "stream", "status" }, 5);
            defer st_out.deinit(allocator);
            if (st_out == .ok) {
                st_info = parseStreamStatusJson(allocator, st_out.ok);
            }
            if (!st_info.enabled or st_info.port == 0) {
                var en_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "stream", "enable" }, 5);
                defer en_out.deinit(allocator);
                if (en_out == .ok) {
                    const enabled_info = parseStreamStatusJson(allocator, en_out.ok);
                    if (enabled_info.port > 0) {
                        st_info.enabled = true;
                        st_info.port = enabled_info.port;
                    }
                }
            }

            const open_url = try parseDataStringField(allocator, stdout, "url");
            defer if (open_url) |u| allocator.free(u);
            const open_title = try parseDataStringField(allocator, stdout, "title");
            defer if (open_title) |t| allocator.free(t);

            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = .{
                    .name = session_name,
                    .profile = if (trimmed_profile.len > 0) trimmed_profile else null,
                    .connected = true,
                    .stream_enabled = st_info.enabled or st_info.port > 0,
                    .screencasting = st_info.screencasting,
                    .stream_port = if (st_info.port > 0) @as(?u16, st_info.port) else null,
                    .url = open_url orelse target_url,
                    .title = open_title orelse "",
                },
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn navigateSession(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
    action: []const u8,
    url_opt: ?[]const u8,
) Allocator.Error!ActionStatus {
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Invalid session name.");
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    var normalized_url: ?[]u8 = null;
    defer if (normalized_url) |u| allocator.free(u);

    try args.appendSlice(allocator, &.{ "--session", session_name, "--json" });

    if (std.mem.eql(u8, action, "goto")) {
        const raw = url_opt orelse "";
        normalized_url = normalizeAndValidateUrlWithConfig(allocator, raw, cfg) catch |err| {
            return try encodeUrlValidationError(allocator, err);
        };
        try args.appendSlice(allocator, &.{ "open", "--", normalized_url.? });
    } else if (std.mem.eql(u8, action, "back")) {
        try args.append(allocator, "back");
    } else if (std.mem.eql(u8, action, "forward")) {
        try args.append(allocator, "forward");
    } else if (std.mem.eql(u8, action, "reload")) {
        try args.append(allocator, "reload");
    } else {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_action", "Action must be goto, back, forward, or reload.");
    }

    var out = try runAgentBrowser(allocator, io, cfg, args.items, 20);
    defer out.deinit(allocator);

    switch (out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_navigate_failed", msg),
        .ok => |stdout| {
            var cur_url = try parseDataStringField(allocator, stdout, "url");
            defer if (cur_url) |u| allocator.free(u);
            var cur_title = try parseDataStringField(allocator, stdout, "title");
            defer if (cur_title) |t| allocator.free(t);

            if (cur_url == null) {
                var u_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "get", "url" }, 4);
                defer u_out.deinit(allocator);
                if (u_out == .ok) {
                    cur_url = try parseDataStringField(allocator, u_out.ok, "url");
                }
            }
            if (cur_title == null) {
                var t_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "get", "title" }, 4);
                defer t_out.deinit(allocator);
                if (t_out == .ok) {
                    cur_title = try parseDataStringField(allocator, t_out.ok, "title");
                }
            }

            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = session_name,
                .action = action,
                .url = cur_url orelse (normalized_url orelse ""),
                .title = cur_title orelse "",
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn stopSession(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
) Allocator.Error!ActionStatus {
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Invalid session name.");
    }
    var out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "close" }, 10);
    defer out.deinit(allocator);

    switch (out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_stop_failed", msg),
        .ok => {
            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = session_name,
                .closed = true,
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn setViewport(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
    width_raw: i64,
    height_raw: i64,
    scale_raw: i64,
) Allocator.Error!ActionStatus {
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Invalid session name.");
    }
    const width = clampViewportWidth(width_raw);
    const height = clampViewportHeight(height_raw);
    const scale = clampViewportScale(scale_raw);

    var w_buf: [16]u8 = undefined;
    var h_buf: [16]u8 = undefined;
    var s_buf: [8]u8 = undefined;
    const w_str = std.fmt.bufPrint(&w_buf, "{d}", .{width}) catch unreachable;
    const h_str = std.fmt.bufPrint(&h_buf, "{d}", .{height}) catch unreachable;
    const s_str = std.fmt.bufPrint(&s_buf, "{d}", .{scale}) catch unreachable;

    var out = try runAgentBrowser(allocator, io, cfg, &.{
        "--session", session_name, "--json", "set", "viewport", w_str, h_str, s_str,
    }, 8);
    defer out.deinit(allocator);

    switch (out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_viewport_failed", msg),
        .ok => {
            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = session_name,
                .width = width,
                .height = height,
                .scale = scale,
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn tabAction(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
    action: []const u8,
    tab_id_opt: ?[]const u8,
    url_opt: ?[]const u8,
) Allocator.Error!ActionStatus {
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Invalid session name.");
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    var normalized_url: ?[]u8 = null;
    defer if (normalized_url) |u| allocator.free(u);

    try args.appendSlice(allocator, &.{ "--session", session_name, "--json", "tab" });

    var is_list_only = false;
    if (std.mem.eql(u8, action, "list")) {
        is_list_only = true;
    } else if (std.mem.eql(u8, action, "new")) {
        try args.append(allocator, "new");
        if (url_opt) |raw_u| {
            const trimmed = std.mem.trim(u8, raw_u, " \t\r\n");
            if (trimmed.len > 0) {
                normalized_url = normalizeAndValidateUrlWithConfig(allocator, trimmed, cfg) catch |err| {
                    return try encodeUrlValidationError(allocator, err);
                };
                try args.appendSlice(allocator, &.{ "--", normalized_url.? });
            }
        }
    } else if (std.mem.eql(u8, action, "select")) {
        const tid = if (tab_id_opt) |t| std.mem.trim(u8, t, " \t\r\n") else "";
        if (!isValidTabId(tid)) {
            return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_tab_id", "A valid tabId is required for select.");
        }
        try args.appendSlice(allocator, &.{ "--", tid });
    } else if (std.mem.eql(u8, action, "close")) {
        try args.append(allocator, "close");
        if (tab_id_opt) |t| {
            const tid = std.mem.trim(u8, t, " \t\r\n");
            if (tid.len > 0) {
                if (!isValidTabId(tid)) {
                    return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_tab_id", "Invalid tabId.");
                }
                try args.appendSlice(allocator, &.{ "--", tid });
            }
        }
    } else {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_tab_action", "Tab action must be list, new, select, or close.");
    }

    var out = try runAgentBrowser(allocator, io, cfg, args.items, 12);
    defer out.deinit(allocator);

    switch (out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_tab_failed", msg),
        .ok => |stdout| {
            var tabs: std.ArrayList(TabSummary) = .empty;
            defer {
                for (tabs.items) |*t| t.deinit(allocator);
                tabs.deinit(allocator);
            }

            if (is_list_only) {
                tabs = try parseTabsJson(allocator, stdout);
            } else {
                var list_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "tab" }, 5);
                defer list_out.deinit(allocator);
                if (list_out == .ok) {
                    tabs = try parseTabsJson(allocator, list_out.ok);
                }
            }

            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = session_name,
                .action = action,
                .tabs = tabs.items,
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn inspectElementAtPoint(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
    x_raw: i64,
    y_raw: i64,
) Allocator.Error!ActionStatus {
    if (!isValidSessionName(session_name)) {
        return try encodeErrorStatus(allocator, 400, "Bad Request", "invalid_session", "Invalid session name.");
    }
    const x = clampInspectCoord(x_raw);
    const y = clampInspectCoord(y_raw);

    const script = try std.fmt.allocPrint(
        allocator,
        \\(() => {{
        \\  const px = {d}, py = {d};
        \\  let el = document.elementFromPoint(px, py);
        \\  while (el && el.shadowRoot) {{
        \\    const inner = el.shadowRoot.elementFromPoint(px, py);
        \\    if (!inner || inner === el) break;
        \\    el = inner;
        \\  }}
        \\  const vp = {{ width: window.innerWidth || 0, height: window.innerHeight || 0, dpr: window.devicePixelRatio || 1 }};
        \\  if (!el) return {{ found: false, url: location.href || "", title: document.title || "", viewport: vp }};
        \\  const esc = (s) => (typeof CSS !== "undefined" && CSS.escape) ? CSS.escape(s) : String(s).replace(/([^a-zA-Z0-9_-])/g, "\\$1");
        \\  const unique = (sel) => {{ try {{ return document.querySelectorAll(sel).length === 1; }} catch (_) {{ return false; }} }};
        \\  const buildSelector = (node) => {{
        \\    if (node.id && unique("#" + esc(node.id))) return "#" + esc(node.id);
        \\    const dt = node.getAttribute && (node.getAttribute("data-testid") || node.getAttribute("data-test-id"));
        \\    if (dt) {{ const s = node.tagName.toLowerCase() + '[data-testid="' + dt.replace(/"/g, '\\"') + '"]'; if (unique(s)) return s; }}
        \\    const parts = [];
        \\    let cur = node;
        \\    while (cur && cur.nodeType === 1 && parts.length < 5) {{
        \\      let seg = cur.tagName.toLowerCase();
        \\      if (cur.id && unique("#" + esc(cur.id))) {{ parts.unshift("#" + esc(cur.id)); break; }}
        \\      const cls = Array.from(cur.classList || []).filter((c) => c && c.length < 40).slice(0, 2);
        \\      if (cls.length) seg += "." + cls.map(esc).join(".");
        \\      const parent = cur.parentElement;
        \\      if (parent) {{
        \\        const sibs = Array.from(parent.children).filter((c) => c.tagName === cur.tagName);
        \\        if (sibs.length > 1) seg += ":nth-of-type(" + (sibs.indexOf(cur) + 1) + ")";
        \\      }}
        \\      parts.unshift(seg);
        \\      const cand = parts.join(" > ");
        \\      if (unique(cand)) return cand;
        \\      cur = parent;
        \\    }}
        \\    return parts.join(" > ") || node.tagName.toLowerCase();
        \\  }};
        \\  const rect = el.getBoundingClientRect();
        \\  const cs = window.getComputedStyle(el);
        \\  const tag = (el.tagName || "").toLowerCase();
        \\  const role = el.getAttribute("role") || (tag === "button" ? "button" : tag === "a" ? "link" : tag === "input" ? (el.type || "textbox") : "");
        \\  const rawText = (el.innerText || el.textContent || el.value || el.getAttribute("aria-label") || el.getAttribute("alt") || "").replace(/\s+/g, " ").trim();
        \\  return {{
        \\    found: true,
        \\    tag,
        \\    id: el.id || "",
        \\    classes: Array.from(el.classList || []).slice(0, 12),
        \\    selector: buildSelector(el),
        \\    role,
        \\    text: rawText.slice(0, 240),
        \\    rect: {{ x: Math.round(rect.left), y: Math.round(rect.top), width: Math.round(rect.width), height: Math.round(rect.height) }},
        \\    computedStyles: {{
        \\      width: cs.width || "",
        \\      height: cs.height || "",
        \\      fontSize: cs.fontSize || "",
        \\      color: cs.color || "",
        \\      backgroundColor: cs.backgroundColor || "",
        \\      padding: cs.padding || "",
        \\      display: cs.display || ""
        \\    }},
        \\    url: location.href || "",
        \\    title: document.title || "",
        \\    viewport: vp
        \\  }};
        \\}})()
    ,
        .{ x, y },
    );
    defer allocator.free(script);

    const b64_len = std.base64.standard.Encoder.calcSize(script.len);
    const b64_buf = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64_buf);
    const b64 = std.base64.standard.Encoder.encode(b64_buf, script);

    var out = try runAgentBrowser(allocator, io, cfg, &.{
        "--session", session_name, "--json", "eval", "-b", b64,
    }, 10);
    defer out.deinit(allocator);

    switch (out) {
        .not_installed => return try encodeErrorStatus(allocator, 503, "Service Unavailable", "agent_browser_not_installed", "agent-browser is not installed on this host."),
        .failed => |msg| return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_inspect_failed", msg),
        .ok => |stdout| {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, stdout, .{}) catch {
                return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_inspect_parse_failed", "Failed to parse element inspection response.");
            };
            defer parsed.deinit();
            if (parsed.value != .object) {
                return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_inspect_parse_failed", "Invalid inspection payload.");
            }
            const data_val = parsed.value.object.get("data") orelse {
                return try encodeErrorStatus(allocator, 502, "Bad Gateway", "browser_inspect_parse_failed", "Missing inspection data.");
            };
            const result_val: std.json.Value = if (data_val == .object)
                (data_val.object.get("result") orelse .null)
            else
                .null;

            const found = if (result_val == .object)
                (if (result_val.object.get("found")) |fv| (if (fv == .bool) fv.bool else false) else false)
            else
                false;

            var json_out: std.Io.Writer.Allocating = .init(allocator);
            errdefer json_out.deinit();
            std.json.Stringify.value(.{
                .ok = true,
                .session = session_name,
                .found = found,
                .element = if (found) result_val else null,
            }, .{}, &json_out.writer) catch return error.OutOfMemory;
            return .{
                .status = 200,
                .reason = "OK",
                .body = try json_out.toOwnedSlice(),
            };
        },
    }
}

pub fn resolveStreamPort(
    allocator: Allocator,
    io: Io,
    cfg: Config,
    session_name: []const u8,
) Allocator.Error!StreamTarget {
    if (!isValidSessionName(session_name)) return .invalid_session;

    var list_out = try runAgentBrowser(allocator, io, cfg, &.{ "session", "list", "--json" }, 5);
    defer list_out.deinit(allocator);

    switch (list_out) {
        .not_installed => return .not_installed,
        .failed => |msg| return .{ .stream_unavailable = try allocator.dupe(u8, msg) },
        .ok => |stdout| {
            var active = try parseSessionListJsonOpts(allocator, stdout, false);
            defer {
                for (active.items) |s| allocator.free(s);
                active.deinit(allocator);
            }
            var found = false;
            for (active.items) |s| {
                if (std.mem.eql(u8, s, session_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return .session_not_running;
        },
    }

    var st_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "stream", "status" }, 5);
    defer st_out.deinit(allocator);
    switch (st_out) {
        .not_installed => return .not_installed,
        .failed => |msg| return .{ .stream_unavailable = try allocator.dupe(u8, msg) },
        .ok => |stdout| {
            const info = parseStreamStatusJson(allocator, stdout);
            if (info.enabled and info.port > 0) {
                return .{ .ready = info.port };
            }
        },
    }

    var en_out = try runAgentBrowser(allocator, io, cfg, &.{ "--session", session_name, "--json", "stream", "enable" }, 5);
    defer en_out.deinit(allocator);
    switch (en_out) {
        .not_installed => return .not_installed,
        .failed => |msg| return .{ .stream_unavailable = try allocator.dupe(u8, msg) },
        .ok => |stdout| {
            const info = parseStreamStatusJson(allocator, stdout);
            if (info.port > 0) return .{ .ready = info.port };
            return .{ .stream_unavailable = try allocator.dupe(u8, "stream port unavailable") };
        },
    }
}

fn nowMs(io: Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

fn setSocketNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
    }
}

fn setSocketCloseOnExec(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFD, flags | std.posix.FD_CLOEXEC);
    }
}

fn connectLoopbackNonBlocking(io: Io, port: u16, deadline_ms: i64) !std.posix.fd_t {
    const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (fd < 0) return error.UpstreamConnectFailed;
    errdefer _ = std.c.close(fd);

    setSocketNonBlocking(fd);
    setSocketCloseOnExec(fd);

    var sin: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };

    const rc = std.c.connect(fd, @ptrCast(&sin), @sizeOf(std.posix.sockaddr.in));
    if (rc < 0) {
        switch (std.c.errno(rc)) {
            .INPROGRESS, .AGAIN, .INTR => {},
            else => return error.UpstreamConnectFailed,
        }
        while (true) {
            const rem = deadline_ms - nowMs(io);
            if (rem <= 0) return error.UpstreamHandshakeTimeout;
            var pfd = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.OUT,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, @intCast(@min(rem, 250))) catch return error.UpstreamConnectFailed;
            if (ready <= 0) continue;
            var so_err: c_int = 0;
            var so_len: std.posix.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&so_err), &so_len) != 0 or so_err != 0) {
                return error.UpstreamConnectFailed;
            }
            break;
        }
    }
    return fd;
}

fn writeAllDeadline(fd: std.posix.fd_t, io: Io, data: []const u8, deadline_ms: i64) !void {
    var written: usize = 0;
    while (written < data.len) {
        const rem = deadline_ms - nowMs(io);
        if (rem <= 0) return error.UpstreamHandshakeTimeout;
        const rc = std.c.send(fd, data[written..].ptr, data.len - written, std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT);
        if (rc > 0) {
            written += @intCast(rc);
            continue;
        }
        if (rc == 0) return error.UpstreamClosed;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .AGAIN => {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                _ = std.posix.poll(&pfd, @intCast(@min(rem, 250))) catch return error.UpstreamWriteFailed;
            },
            else => return error.UpstreamWriteFailed,
        }
    }
}

pub fn connectLoopbackWs(
    allocator: Allocator,
    io: Io,
    port: u16,
    pacing: []const u8,
    max_fps: u16,
) !UpstreamWsConn {
    if (port == 0) return error.InvalidStreamPort;
    const deadline_ms = nowMs(io) + ws_connect_timeout_ms;
    const fd = try connectLoopbackNonBlocking(io, port, deadline_ms);
    errdefer _ = std.c.close(fd);

    var raw_key: [16]u8 = undefined;
    io.randomSecure(&raw_key) catch io.random(&raw_key);
    var client_key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&client_key, &raw_key);

    var expected_accept: [28]u8 = undefined;
    computeWsAcceptKey(&client_key, &expected_accept);

    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "GET /?pacing={s}&maxFps={d} HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n" ++
            "\r\n",
        .{ pacing, max_fps, port, client_key[0..] },
    );

    try writeAllDeadline(fd, io, req, deadline_ms);

    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(allocator);

    const header_end: usize = blk: {
        while (true) {
            const rem = deadline_ms - nowMs(io);
            if (rem <= 0) return error.UpstreamHandshakeTimeout;
            var pfd = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, @intCast(@min(rem, 250))) catch return error.UpstreamHandshakeFailed;
            if (ready <= 0) continue;
            var tmp: [4096]u8 = undefined;
            const rc = std.c.recv(fd, &tmp, tmp.len, std.posix.MSG.DONTWAIT);
            if (rc > 0) {
                try resp_buf.appendSlice(allocator, tmp[0..@intCast(rc)]);
                if (std.mem.indexOf(u8, resp_buf.items, "\r\n\r\n")) |pos| {
                    break :blk pos + 4;
                }
                if (resp_buf.items.len > 16 * 1024) return error.UpstreamHandshakeFailed;
                continue;
            }
            if (rc == 0) return error.UpstreamHandshakeFailed;
            switch (std.c.errno(rc)) {
                .INTR, .AGAIN => continue,
                else => return error.UpstreamHandshakeFailed,
            }
        }
    };

    const headers_slice = resp_buf.items[0 .. header_end - 4];
    if (!verifyUpstream101Response(headers_slice, &expected_accept)) {
        return error.UpstreamHandshakeRejected;
    }

    const trailing = try allocator.dupe(u8, resp_buf.items[header_end..]);
    return .{
        .fd = fd,
        .trailing = trailing,
    };
}

pub fn computeWsAcceptKey(client_key: []const u8, out: *[28]u8) void {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(client_key);
    sha.update(ws_magic_guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

pub fn verifyUpstream101Response(headers_raw: []const u8, expected_accept: []const u8) bool {
    var lines = std.mem.splitSequence(u8, headers_raw, "\r\n");
    const status_line = lines.next() orelse return false;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101")) return false;
    var accept_ok = false;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Accept")) {
            if (std.mem.eql(u8, val, expected_accept)) {
                accept_ok = true;
            }
        }
    }
    return accept_ok;
}

fn encodeErrorStatus(
    allocator: Allocator,
    status: u16,
    reason: []const u8,
    code: []const u8,
    message: []const u8,
) Allocator.Error!ActionStatus {
    var json_out: std.Io.Writer.Allocating = .init(allocator);
    errdefer json_out.deinit();
    std.json.Stringify.value(.{
        .ok = false,
        .@"error" = code,
        .message = message,
    }, .{}, &json_out.writer) catch return error.OutOfMemory;
    return .{
        .status = status,
        .reason = reason,
        .body = try json_out.toOwnedSlice(),
    };
}

test "browser bridge validates session/profile/tab names and enforces strict SSRF network policy" {
    const allocator = std.testing.allocator;

    try std.testing.expect(isValidSessionName("default"));
    try std.testing.expect(isValidSessionName("work_2-login"));
    try std.testing.expect(!isValidSessionName(""));
    try std.testing.expect(!isValidSessionName("-flag"));
    try std.testing.expect(!isValidSessionName("../escape"));
    try std.testing.expect(!isValidSessionName("has space"));
    try std.testing.expect(isValidProfileName("github_work"));
    try std.testing.expect(!isValidProfileName("a/b"));
    try std.testing.expect(isValidTabId("t1"));
    try std.testing.expect(!isValidTabId("-rf"));

    const url1 = try normalizeAndValidateUrl(allocator, "example.com/login");
    defer allocator.free(url1);
    try std.testing.expectEqualStrings("https://example.com/login", url1);

    const url3 = try normalizeAndValidateUrl(allocator, "about:blank");
    defer allocator.free(url3);
    try std.testing.expectEqualStrings("about:blank", url3);

    try std.testing.expectError(error.UnsupportedUrlScheme, normalizeAndValidateUrl(allocator, "file:///etc/passwd"));
    try std.testing.expectError(error.UnsupportedUrlScheme, normalizeAndValidateUrl(allocator, "javascript:alert(1)"));
    try std.testing.expectError(error.UnsupportedUrlScheme, normalizeAndValidateUrl(allocator, "chrome://settings"));
    try std.testing.expectError(error.UnsupportedUrlScheme, normalizeAndValidateUrl(allocator, "data:text/html,<h1>Hi</h1>"));
    try std.testing.expectError(error.InvalidUrl, normalizeAndValidateUrl(allocator, "   "));
    try std.testing.expectError(error.InvalidUrl, normalizeAndValidateUrl(allocator, "https://example.com/\nfoo"));
    try std.testing.expectError(error.InvalidUrl, normalizeAndValidateUrl(allocator, "https://user@example.com/"));

    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://127.0.0.1:8420/api"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "localhost:8421/auth"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://localhost.:8420/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://sub.localhost:3000/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://[::1]:8420/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://[::ffff:127.0.0.1]:8420/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://169.254.169.254/latest/meta-data/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://[::ffff:169.254.169.254]/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://100.64.0.1:8080/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://100.127.255.254/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://10.0.0.1/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://172.16.5.4/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://192.168.1.1/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://[fd00::1]/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://[fe80::1]/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://2130706433/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://0x7f000001/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://0177.0.0.1/"));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrl(allocator, "http://metadata.google.internal/"));

    const preview_cfg: Config = .{ .allowed_loopback_ports = &.{ 3000, 5173 } };
    const allowed_local = try normalizeAndValidateUrlWithConfig(allocator, "localhost:3000/app", preview_cfg);
    defer allocator.free(allowed_local);
    try std.testing.expectEqualStrings("http://localhost:3000/app", allowed_local);
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrlWithConfig(allocator, "http://127.0.0.1:8420/", preview_cfg));
    try std.testing.expectError(error.BlockedUrlHost, normalizeAndValidateUrlWithConfig(allocator, "http://100.64.0.5:3000/", preview_cfg));

    try std.testing.expectEqualStrings("ack", parsePacing(null));
    try std.testing.expectEqualStrings("ack", parsePacing("weird"));
    try std.testing.expectEqualStrings("push", parsePacing("push"));
    try std.testing.expectEqual(@as(u16, 15), parseMaxFps(null));
    try std.testing.expectEqual(@as(u16, 1), parseMaxFps("0"));
    try std.testing.expectEqual(@as(u16, 60), parseMaxFps("999"));
    try std.testing.expectEqual(@as(u16, 320), clampViewportWidth(100));
    try std.testing.expectEqual(@as(u16, 2560), clampViewportWidth(9999));
    try std.testing.expectEqual(@as(u16, 320), clampViewportHeight(50));
    try std.testing.expectEqual(@as(u16, 2160), clampViewportHeight(5000));
    try std.testing.expectEqual(@as(u8, 1), clampViewportScale(0));
    try std.testing.expectEqual(@as(u8, 2), clampViewportScale(4));
}

test "browser bridge filters internal test sessions, parses tabs, and verifies 101 handshake" {
    const allocator = std.testing.allocator;

    var sessions = try parseSessionListJson(
        allocator,
        "{\"success\":true,\"data\":{\"sessions\":[\"default\",\"factory_ci_1\",\"diag-probe\",\"live-smoke-9\",\"../bad\",\"login-1\"]}}",
    );
    defer {
        for (sessions.items) |s| allocator.free(s);
        sessions.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), sessions.items.len);
    try std.testing.expectEqualStrings("default", sessions.items[0]);
    try std.testing.expectEqualStrings("login-1", sessions.items[1]);

    var tabs = try parseTabsJson(
        allocator,
        "{\"success\":true,\"data\":{\"tabs\":[{\"tabId\":\"t1\",\"title\":\"Docs\",\"url\":\"https://example.com\",\"active\":true,\"keep\":\"live\",\"label\":\"docs\"}]}}",
    );
    defer {
        for (tabs.items) |*t| t.deinit(allocator);
        tabs.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), tabs.items.len);
    try std.testing.expectEqualStrings("t1", tabs.items[0].tabId);
    try std.testing.expectEqualStrings("Docs", tabs.items[0].title);
    try std.testing.expect(tabs.items[0].active);

    const status = parseStreamStatusJson(allocator, "{\"success\":true,\"data\":{\"connected\":true,\"enabled\":true,\"port\":41234,\"screencasting\":true}}");
    try std.testing.expect(status.connected);
    try std.testing.expect(status.enabled);
    try std.testing.expect(status.screencasting);
    try std.testing.expectEqual(@as(u16, 41234), status.port);

    var accept: [28]u8 = undefined;
    computeWsAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
    try std.testing.expect(verifyUpstream101Response(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        &accept,
    ));
    try std.testing.expect(!verifyUpstream101Response(
        "HTTP/1.1 200 OK\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        &accept,
    ));
}

test "browser bridge discovers saved profiles and degrades gracefully when binary is absent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "profiles/work-sso");
    try tmp.dir.createDirPath(io, "profiles/alpha");
    try tmp.dir.createDirPath(io, "profiles/.hidden");

    const profiles_path = try tmp.dir.realPathFileAlloc(io, "profiles", allocator);
    defer allocator.free(profiles_path);

    const json = try listSessionsJson(allocator, io, .{
        .bin_override = "/nonexistent/agent-browser-binary-for-test",
        .profiles_dir_override = profiles_path,
    });
    defer allocator.free(json);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("available").?.bool);
    const profs = parsed.value.object.get("profiles").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), profs.len);
    try std.testing.expectEqualStrings("alpha", profs[0].string);
    try std.testing.expectEqualStrings("work-sso", profs[1].string);
}
