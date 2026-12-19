const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const build_options = @import("build_options");

const browser_bridge = @import("browser_bridge.zig");
const pty_bridge = @import("pty_bridge.zig");
const control_socket = @import("control_socket.zig");
const daemon_hub = @import("daemon_hub.zig");
const image_mod = @import("../image.zig");
const skills_mod = @import("../skills.zig");
const runner_mod = @import("runner.zig");
const store_mod = @import("store.zig");
const web_dock = @import("web_dock.zig");
const web_prototypes = @import("web_prototypes.zig");
const web_workspace = @import("web_workspace.zig");
const stdio_rpc = @import("../stdio_rpc.zig");
const WakePipe = @import("../tui/wake_pipe.zig").WakePipe;

pub const token_file_name = "web.token";
pub const daemon_json_file_name = "daemon.json";

pub const max_http_header_bytes: usize = 16 * 1024;
pub const max_http_body_bytes: usize = 256 * 1024;
pub const max_upload_body_bytes: usize = daemon_hub.max_upload_bytes;
pub const max_ws_message_bytes: usize = 256 * 1024;
pub const max_ws_write_bytes: usize = 4 * 1024 * 1024;
pub const ws_hub_read_high_water_bytes: usize = 1 * 1024 * 1024;
pub const max_hub_write_bytes: usize = 512 * 1024;
pub const max_proxy_client_write_bytes: usize = 8 * 1024 * 1024;
pub const max_proxy_upstream_write_bytes: usize = 1 * 1024 * 1024;
pub const max_total_proxy_buffer_bytes: usize = 24 * 1024 * 1024;
pub const max_proxy_drain_bytes_per_tick: usize = 256 * 1024;
pub const max_proxy_client_drain_bytes_per_tick: usize = 128 * 1024;
pub const max_proxy_drain_iters_per_tick: usize = 8;
pub const max_browser_ws_proxies: usize = 8;
pub const max_pending_browser_jobs: usize = 16;
pub const max_coalesced_list_waiters: usize = 32;
pub const browser_worker_count: usize = 2;
pub const browser_pending_timeout_ms: i64 = 45_000;
pub const ws_proxy_idle_timeout_ms: i64 = 120_000;
pub const max_connections: usize = 128;
pub const max_headers: usize = 64;
pub const http_idle_timeout_ms: i64 = 15_000;
pub const max_keep_alive_requests: u16 = 100;
const healthz_body = "{\"ok\":true,\"status\":\"ok\",\"version\":\"" ++ build_options.version ++ "\"}";
pub const ws_ping_interval_ms: i64 = 25_000;
pub const ws_pong_timeout_ms: i64 = 60_000;
pub const ws_close_drain_timeout_ms: i64 = 1_000;
pub const rate_limit_max_entries: usize = 64;
pub const rate_limit_threshold: u32 = 5;
pub const max_delegation_events: usize = 200;

pub const ws_magic_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

const security_headers =
    "X-Content-Type-Options: nosniff\r\n" ++
    "Referrer-Policy: no-referrer\r\n" ++
    "X-Frame-Options: DENY\r\n" ++
    "Content-Security-Policy: default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; img-src 'self' data: blob:; connect-src 'self' ws: wss:; frame-ancestors 'none'\r\n";

const asset_index_html = @embedFile("web_assets/index.html");
const asset_app_css = @embedFile("web_assets/app.css");
const asset_router_js = @embedFile("web_assets/router.js");
const asset_app_js = @embedFile("web_assets/app.js");
const asset_ade_css = @embedFile("web_assets/ade.css");
const asset_ade_ledger_js = @embedFile("web_assets/ade/ledger.js");
const asset_ade_bridge_js = @embedFile("web_assets/ade/bridge.js");
const asset_manifest = @embedFile("web_assets/manifest.webmanifest");
const asset_sw_js = @embedFile("web_assets/sw.js");
const asset_icon_svg = @embedFile("web_assets/icon.svg");
const asset_icon_192_png = @embedFile("web_assets/icon-192.png");
const asset_icon_512_png = @embedFile("web_assets/icon-512.png");
const asset_icon_maskable_512_png = @embedFile("web_assets/icon-maskable-512.png");
const asset_terminal_ghostty_wasm = @embedFile("web_assets/terminal/ghostty-vt.wasm");
const asset_terminal_ghostty_js = @embedFile("web_assets/terminal/ghostty-web.js");
const asset_terminal_utils_mjs = @embedFile("web_assets/terminal/terminal-utils.mjs");
const asset_terminal_panel_js = @embedFile("web_assets/terminal/terminal-panel.js");

pub const tailscale_whois_cache_max_entries: usize = 32;
pub const default_tailscale_whois_cache_ttl_ms: i64 = 30_000;
pub const default_cf_access_jwks_cache_ttl_ms: i64 = 5 * 60 * 1000;
pub const default_cf_access_jwks_refresh_cooldown_ms: i64 = 30 * 1000;
pub const cf_access_clock_skew_sec: i64 = 30;
pub const cf_access_max_jwks_bytes: usize = 256 * 1024;
pub const cf_access_max_jwt_bytes: usize = 16 * 1024;
pub const cf_access_max_cached_keys: usize = 32;

pub const TailscaleWhoisFn = *const fn (
    ctx: ?*anyopaque,
    allocator: Allocator,
    io: Io,
    client_ip: []const u8,
) ?[]u8;

pub const CfAccessJwksFetchFn = *const fn (
    ctx: ?*anyopaque,
    allocator: Allocator,
    io: Io,
    jwks_url: []const u8,
) ?[]u8;

pub const CfAccessNowSecFn = *const fn (
    ctx: ?*anyopaque,
    io: Io,
) i64;

pub const CfAccessJwk = struct {
    kid: []u8,
    modulus: []u8,
    exponent: []u8,

    pub fn deinit(self: *const CfAccessJwk, allocator: Allocator) void {
        allocator.free(self.kid);
        allocator.free(self.modulus);
        allocator.free(self.exponent);
    }
};

pub const Options = struct {
    bind: []const u8 = "127.0.0.1",
    port: u16 = 8420,
    token: []const u8,
    allow_tailscale: bool = false,
    tailscale_allowed_users: []const []const u8 = &.{},
    tailscale_whois_fn: ?TailscaleWhoisFn = null,
    tailscale_whois_ctx: ?*anyopaque = null,
    tailscale_whois_cache_ttl_ms: i64 = default_tailscale_whois_cache_ttl_ms,
    cf_access_team_domain: ?[]const u8 = null,
    cf_access_aud: ?[]const u8 = null,
    cf_access_allowed_emails: []const []const u8 = &.{},
    cf_access_jwks_fetch_fn: ?CfAccessJwksFetchFn = null,
    cf_access_jwks_fetch_ctx: ?*anyopaque = null,
    cf_access_jwks_cache_ttl_ms: i64 = default_cf_access_jwks_cache_ttl_ms,
    cf_access_jwks_refresh_cooldown_ms: i64 = default_cf_access_jwks_refresh_cooldown_ms,
    cf_access_now_sec_fn: ?CfAccessNowSecFn = null,
    cf_access_now_sec_ctx: ?*anyopaque = null,
    dock_workspace_roots: []const []const u8 = &.{},
    prototypes_dir: ?[]const u8 = null,
    skills_home_dir: ?[]const u8 = null,
    agent_browser_bin: ?[]const u8 = null,
    browser_profiles_dir: ?[]const u8 = null,
    browser_allowed_loopback_ports: []const u16 = &.{},
};

pub fn webTokenPathForDir(allocator: Allocator, assistant_dir_path: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ assistant_dir_path, token_file_name });
}

pub fn daemonJsonPathForDir(allocator: Allocator, assistant_dir_path: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ assistant_dir_path, daemon_json_file_name });
}

pub fn formatPairingUrl(allocator: Allocator, base_web_url: []const u8, token: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_web_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/#token={s}", .{ trimmed, token });
}

pub fn resolveExistingToken(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    config_token: ?[]const u8,
    assistant_dir_path: []const u8,
) !?[]u8 {
    if (environ_map.get("SIMPLEX_WEB_TOKEN")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    if (config_token) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    const token_path = try webTokenPathForDir(allocator, assistant_dir_path);
    defer allocator.free(token_path);
    const content = readFileAbsoluteAlloc(allocator, io, token_path, 4096) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

pub fn resolveOrCreateToken(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    config_token: ?[]const u8,
    assistant_dir_path: []const u8,
) ![]u8 {
    if (try resolveExistingToken(allocator, io, environ_map, config_token, assistant_dir_path)) |existing| {
        return existing;
    }

    var raw_bytes: [32]u8 = undefined;
    io.randomSecure(&raw_bytes) catch io.random(&raw_bytes);
    const hex = std.fmt.bytesToHex(raw_bytes, .lower);

    const token_path = try webTokenPathForDir(allocator, assistant_dir_path);
    defer allocator.free(token_path);

    const line = try std.fmt.allocPrint(allocator, "{s}\n", .{hex[0..]});
    defer allocator.free(line);
    try writeFileAbsoluteOwnerOnly(io, token_path, line);
    return allocator.dupe(u8, hex[0..]);
}

pub fn writeDaemonJson(
    allocator: Allocator,
    io: Io,
    assistant_dir_path: []const u8,
    pid: i64,
    epoch: u64,
    socket_path: []const u8,
    web_url: ?[]const u8,
) !void {
    const path = try daemonJsonPathForDir(allocator, assistant_dir_path);
    defer allocator.free(path);

    const payload = try stdio_rpc.encodeJsonLine(allocator, .{
        .pid = pid,
        .epoch = epoch,
        .socket = socket_path,
        .web_url = web_url,
    });
    defer allocator.free(payload);
    try writeFileAbsoluteOwnerOnly(io, path, payload);
}

pub fn removeDaemonJson(allocator: Allocator, io: Io, assistant_dir_path: []const u8) void {
    const path = daemonJsonPathForDir(allocator, assistant_dir_path) catch return;
    defer allocator.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
}

pub fn readDaemonWebUrl(allocator: Allocator, io: Io, assistant_dir_path: []const u8) !?[]u8 {
    const path = try daemonJsonPathForDir(allocator, assistant_dir_path);
    defer allocator.free(path);

    const content = readFileAbsoluteAlloc(allocator, io, path, 64 * 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(content);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const val = parsed.value.object.get("web_url") orelse return null;
    if (val != .string or val.string.len == 0) return null;
    return try allocator.dupe(u8, val.string);
}

fn readFileAbsoluteAlloc(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    return reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.StreamTooLong,
        error.OutOfMemory => error.OutOfMemory,
        else => error.ReadFailed,
    };
}

fn writeFileAbsoluteOwnerOnly(io: Io, path: []const u8, data: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(io);

    var write_buf: [8192]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    try writer.interface.writeAll(data);
    try writer.interface.flush();

    var path_z: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len < path_z.len) {
        @memcpy(path_z[0..path.len], path);
        path_z[path.len] = 0;
        _ = std.c.chmod(@ptrCast(&path_z), 0o600);
    }
}

const AuthKind = enum {
    none,
    bearer,
    cookie,
    tailscale,
    cloudflare_access,
};

const AuthResult = struct {
    kind: AuthKind = .none,
    login_buf: [256]u8 = undefined,
    login_len: usize = 0,

    fn login(self: *const AuthResult) ?[]const u8 {
        if (self.login_len == 0) return null;
        return self.login_buf[0..self.login_len];
    }

    fn requiresSameOrigin(self: *const AuthResult) bool {
        return self.kind == .cookie or self.kind == .tailscale or self.kind == .cloudflare_access;
    }

    fn tailscale(verified_login: []const u8) AuthResult {
        var res: AuthResult = .{ .kind = .tailscale };
        const n = @min(verified_login.len, res.login_buf.len);
        @memcpy(res.login_buf[0..n], verified_login[0..n]);
        res.login_len = n;
        return res;
    }

    fn cloudflareAccess(verified_email: []const u8) AuthResult {
        var res: AuthResult = .{ .kind = .cloudflare_access };
        const n = @min(verified_email.len, res.login_buf.len);
        @memcpy(res.login_buf[0..n], verified_email[0..n]);
        res.login_len = n;
        return res;
    }
};

const TailscaleWhoisCacheEntry = struct {
    ip: []u8,
    login: []u8,
    expires_at_ms: i64,
};

const Header = struct {
    name: []const u8,
    value: []const u8,
};

const HttpRequest = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    http_1_1: bool = true,
    headers: [max_headers]Header,
    header_count: usize,
    body: []const u8,
    total_consumed: usize,

    fn getHeader(self: *const HttpRequest, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_count]) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    fn getCookie(self: *const HttpRequest, wanted_name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_count]) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "Cookie")) continue;
            if (extractCookieValue(h.value, wanted_name)) |val| return val;
        }
        return null;
    }

    fn queryParam(self: *const HttpRequest, name: []const u8) ?[]const u8 {
        const q_pos = std.mem.indexOfScalar(u8, self.target, '?') orelse return null;
        const query = self.target[q_pos + 1 ..];
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const k = if (eq) |i| pair[0..i] else pair;
            if (std.mem.eql(u8, k, name)) {
                return if (eq) |i| pair[i + 1 ..] else "";
            }
        }
        return null;
    }
};

const IpRateLimit = struct {
    ip: [16]u8,
    failures: u32 = 0,
    blocked_until_ms: i64 = 0,
    last_seen_ms: i64 = 0,
};

const max_browser_done_queue: usize = max_pending_browser_jobs + browser_worker_count + 4;

const WsFragOpcode = enum {
    text,
    binary,
};

const WsFragBuffer = struct {
    opcode: WsFragOpcode,
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *WsFragBuffer, allocator: Allocator) void {
        self.buf.deinit(allocator);
    }
};

const HttpWriteMode = enum {
    close_after,
    keep_alive,
};

const HttpWriteState = struct {
    mode: HttpWriteMode,
    static_body: []const u8 = "",
    static_offset: usize = 0,
};

const BrowserWaitKind = enum {
    http_request,
    ws_upgrade,
};

const WsHubState = struct {
    hub_fd: std.posix.fd_t,
    hub_sub_id: u64,
    hub_read_buf: std.ArrayList(u8) = .empty,
    hub_write_buf: std.ArrayList(u8) = .empty,
    hub_write_offset: usize = 0,
    last_ping_ms: i64,
    frag: ?WsFragBuffer = null,

    fn hasPendingHubWrite(self: *const WsHubState) bool {
        return self.hub_write_offset < self.hub_write_buf.items.len;
    }

    fn compactHubWriteBuf(self: *WsHubState) void {
        if (self.hub_write_offset == 0) return;
        if (self.hub_write_offset >= self.hub_write_buf.items.len) {
            self.hub_write_buf.clearRetainingCapacity();
            self.hub_write_offset = 0;
            return;
        }
        if (self.hub_write_offset >= 4096 and self.hub_write_offset * 2 >= self.hub_write_buf.items.len) {
            const rem = self.hub_write_buf.items.len - self.hub_write_offset;
            std.mem.copyForwards(u8, self.hub_write_buf.items[0..rem], self.hub_write_buf.items[self.hub_write_offset..]);
            self.hub_write_buf.items.len = rem;
            self.hub_write_offset = 0;
        }
    }

    fn deinit(self: *WsHubState, allocator: Allocator, hub: *daemon_hub.SurfaceHub) void {
        hub.evictSubscriber(self.hub_sub_id);
        _ = std.c.close(self.hub_fd);
        self.hub_read_buf.deinit(allocator);
        self.hub_write_buf.deinit(allocator);
        if (self.frag) |*f| f.deinit(allocator);
    }
};

const WsProxyState = struct {
    proxy_fd: std.posix.fd_t,
    proxy_write_buf: std.ArrayList(u8) = .empty,
    proxy_write_offset: usize = 0,
    last_client_activity_ms: i64,

    fn hasPendingProxyWrite(self: *const WsProxyState) bool {
        return self.proxy_write_offset < self.proxy_write_buf.items.len;
    }

    fn compactProxyWriteBuf(self: *WsProxyState) void {
        if (self.proxy_write_offset == 0) return;
        if (self.proxy_write_offset >= self.proxy_write_buf.items.len) {
            self.proxy_write_buf.clearRetainingCapacity();
            self.proxy_write_offset = 0;
            return;
        }
        if (self.proxy_write_offset >= 4096 and self.proxy_write_offset * 2 >= self.proxy_write_buf.items.len) {
            const rem = self.proxy_write_buf.items.len - self.proxy_write_offset;
            std.mem.copyForwards(u8, self.proxy_write_buf.items[0..rem], self.proxy_write_buf.items[self.proxy_write_offset..]);
            self.proxy_write_buf.items.len = rem;
            self.proxy_write_offset = 0;
        }
    }

    fn deinit(self: *WsProxyState, allocator: Allocator) void {
        _ = std.c.close(self.proxy_fd);
        self.proxy_write_buf.deinit(allocator);
    }
};

const WsTerminalState = struct {
    session_id: [32]u8 = undefined,
    session_id_len: u8 = 0,
    last_ping_ms: i64,
    frag: ?WsFragBuffer = null,

    fn sessionId(self: *const WsTerminalState) []const u8 {
        return self.session_id[0..self.session_id_len];
    }

    fn deinit(self: *WsTerminalState, allocator: Allocator) void {
        if (self.frag) |*f| f.deinit(allocator);
    }
};

const WsClosingState = struct {
    deadline_ms: i64,
};

const ConnState = union(enum) {
    http_read,
    http_write: HttpWriteState,
    browser_wait: BrowserWaitKind,
    ws_hub: WsHubState,
    ws_proxy: WsProxyState,
    ws_terminal: WsTerminalState,
    ws_closing: WsClosingState,
    closed,
};

const ListWaiterBatch = struct {
    ids: [max_coalesced_list_waiters]u64 = undefined,
    len: usize = 0,

    fn append(self: *ListWaiterBatch, conn_id: u64) bool {
        if (self.len >= self.ids.len) return false;
        self.ids[self.len] = conn_id;
        self.len += 1;
        return true;
    }

    fn slice(self: *const ListWaiterBatch) []const u64 {
        return self.ids[0..self.len];
    }
};

const ListCoalescer = union(enum) {
    idle,
    in_flight: ListWaiterBatch,

    fn enqueueWaiter(self: *ListCoalescer, conn_id: u64) error{Busy}!bool {
        switch (self.*) {
            .idle => {
                var batch = ListWaiterBatch{};
                _ = batch.append(conn_id);
                self.* = .{ .in_flight = batch };
                return true;
            },
            .in_flight => |*batch| {
                if (!batch.append(conn_id)) return error.Busy;
                return false;
            },
        }
    }

    fn takeWaiters(self: *ListCoalescer) ListWaiterBatch {
        switch (self.*) {
            .idle => return .{},
            .in_flight => |batch| {
                self.* = .idle;
                return batch;
            },
        }
    }
};

const BrowserJob = union(enum) {
    list_sessions,
    launch: struct {
        conn_id: u64,
        session: ?[]u8,
        profile: ?[]u8,
        url: ?[]u8,
    },
    navigate: struct {
        conn_id: u64,
        session: []u8,
        action: []u8,
        url: ?[]u8,
    },
    stop: struct {
        conn_id: u64,
        session: []u8,
    },
    viewport: struct {
        conn_id: u64,
        session: []u8,
        width: i64,
        height: i64,
        scale: i64,
    },
    tab: struct {
        conn_id: u64,
        session: []u8,
        action: []u8,
        tab_id: ?[]u8,
        url: ?[]u8,
    },
    inspect: struct {
        conn_id: u64,
        session: []u8,
        x: i64,
        y: i64,
    },
    ws_upgrade: struct {
        conn_id: u64,
        session: []u8,
        pacing: []u8,
        max_fps: u16,
        ws_key: []u8,
        consumed: usize,
    },

    fn deinit(self: *BrowserJob, allocator: Allocator) void {
        switch (self.*) {
            .list_sessions => {},
            .launch => |j| {
                if (j.session) |s| allocator.free(s);
                if (j.profile) |p| allocator.free(p);
                if (j.url) |u| allocator.free(u);
            },
            .navigate => |j| {
                allocator.free(j.session);
                allocator.free(j.action);
                if (j.url) |u| allocator.free(u);
            },
            .stop => |j| allocator.free(j.session),
            .viewport => |j| allocator.free(j.session),
            .tab => |j| {
                allocator.free(j.session);
                allocator.free(j.action);
                if (j.tab_id) |t| allocator.free(t);
                if (j.url) |u| allocator.free(u);
            },
            .inspect => |j| allocator.free(j.session),
            .ws_upgrade => |j| {
                allocator.free(j.session);
                allocator.free(j.pacing);
                allocator.free(j.ws_key);
            },
        }
    }
};

const BrowserCompletion = union(enum) {
    http: struct {
        conn_id: u64,
        status: u16,
        reason: []const u8,
        body: []u8,
    },
    list_http: struct {
        status: u16,
        reason: []const u8,
        body: []u8,
    },
    ws_ready: struct {
        conn_id: u64,
        ws_key: []u8,
        consumed: usize,
        upstream: browser_bridge.UpstreamWsConn,
    },
    ws_err: struct {
        conn_id: u64,
        status: u16,
        reason: []const u8,
        body: []u8,
    },

    fn deinit(self: *BrowserCompletion, allocator: Allocator) void {
        switch (self.*) {
            .http => |c| allocator.free(c.body),
            .list_http => |c| allocator.free(c.body),
            .ws_ready => |*c| {
                allocator.free(c.ws_key);
                c.upstream.deinit(allocator);
            },
            .ws_err => |c| allocator.free(c.body),
        }
    }
};

const BrowserDoneBatch = struct {
    items: [max_browser_done_queue]BrowserCompletion = undefined,
    len: usize = 0,

    fn push(self: *BrowserDoneBatch, comp: BrowserCompletion) bool {
        if (self.len >= self.items.len) return false;
        self.items[self.len] = comp;
        self.len += 1;
        return true;
    }

    fn slice(self: *BrowserDoneBatch) []BrowserCompletion {
        return self.items[0..self.len];
    }

    fn clear(self: *BrowserDoneBatch) void {
        self.len = 0;
    }

    fn deinit(self: *BrowserDoneBatch, allocator: Allocator) void {
        for (self.items[0..self.len]) |*item| item.deinit(allocator);
        self.len = 0;
    }
};

const ClientConn = struct {
    id: u64 = 0,
    fd: std.posix.fd_t,
    peer_ip: [16]u8,
    state: ConnState = .http_read,
    read_buf: std.ArrayList(u8) = .empty,
    write_buf: std.ArrayList(u8) = .empty,
    write_offset: usize = 0,
    keep_alive_requests: u16 = 0,
    current_keep_alive: bool = false,
    last_activity_ms: i64,

    fn isClosed(self: *const ClientConn) bool {
        return self.state == .closed;
    }

    fn pendingWriteBytes(self: *const ClientConn) usize {
        return self.write_buf.items.len - self.write_offset;
    }

    fn hasPendingWrite(self: *const ClientConn) bool {
        if (self.write_offset < self.write_buf.items.len) return true;
        return switch (self.state) {
            .http_write => |hw| hw.static_offset < hw.static_body.len,
            else => false,
        };
    }

    fn hasPendingHubWrite(self: *const ClientConn) bool {
        return switch (self.state) {
            .ws_hub => |*ws_hub| ws_hub.hasPendingHubWrite(),
            else => false,
        };
    }

    fn hasPendingProxyWrite(self: *const ClientConn) bool {
        return switch (self.state) {
            .ws_proxy => |*ws_proxy| ws_proxy.hasPendingProxyWrite(),
            else => false,
        };
    }

    fn releaseState(self: *ClientConn, allocator: Allocator, hub: *daemon_hub.SurfaceHub) void {
        switch (self.state) {
            .ws_hub => |*ws_hub| ws_hub.deinit(allocator, hub),
            .ws_proxy => |*ws_proxy| ws_proxy.deinit(allocator),
            .ws_terminal => |*ws_term| ws_term.deinit(allocator),
            .http_read, .http_write, .browser_wait, .ws_closing, .closed => {},
        }
    }

    fn transitionState(self: *ClientConn, allocator: Allocator, hub: *daemon_hub.SurfaceHub, next: ConnState) void {
        self.releaseState(allocator, hub);
        self.state = next;
    }

    fn markClosed(self: *ClientConn, allocator: Allocator, hub: *daemon_hub.SurfaceHub) void {
        self.transitionState(allocator, hub, .closed);
    }

    fn compactWriteBuf(self: *ClientConn) void {
        if (self.write_offset == 0) return;
        if (self.write_offset >= self.write_buf.items.len) {
            self.write_buf.clearRetainingCapacity();
            self.write_offset = 0;
            return;
        }
        if (self.write_offset >= 4096 and self.write_offset * 2 >= self.write_buf.items.len) {
            const rem = self.write_buf.items.len - self.write_offset;
            std.mem.copyForwards(u8, self.write_buf.items[0..rem], self.write_buf.items[self.write_offset..]);
            self.write_buf.items.len = rem;
            self.write_offset = 0;
        }
    }

    fn deinit(self: *ClientConn, allocator: Allocator, hub: *daemon_hub.SurfaceHub) void {
        self.releaseState(allocator, hub);
        self.state = .closed;
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        self.read_buf.deinit(allocator);
        self.write_buf.deinit(allocator);
        allocator.destroy(self);
    }
};

const PollTrack = struct {
    conn_idx: usize,
    fd_pfd: usize,
    hub_pfd: ?usize,
    proxy_pfd: ?usize,
};

const PtyPollTrack = struct {
    session_id: [32]u8 = undefined,
    session_id_len: u8 = 0,
    master_fd: std.posix.fd_t,
    pfd_idx: usize,

    fn sessionId(self: *const PtyPollTrack) []const u8 {
        return self.session_id[0..self.session_id_len];
    }
};

pub const WebServer = struct {
    allocator: Allocator,
    io: Io,
    control: *control_socket.Server,
    listen_fd: std.posix.fd_t,
    bound_port: u16,
    bound_url: []u8,
    token: []u8,
    token_hash: [32]u8,
    wake: WakePipe,
    stopping: std.atomic.Value(bool) = .init(false),
    stop_ws_close_code: std.atomic.Value(u16) = .init(1001),
    thread: ?std.Thread = null,
    allow_tailscale: bool = false,
    tailscale_allowed_users: [][]u8 = &.{},
    dock_workspace_roots: [][]u8 = &.{},
    prototypes_dir: ?[]u8 = null,
    prototypes_env_dir: ?[]u8 = null,
    skills_home_dir: ?[]u8 = null,
    tailscale_whois_fn: ?TailscaleWhoisFn = null,
    tailscale_whois_ctx: ?*anyopaque = null,
    tailscale_whois_cache_ttl_ms: i64 = default_tailscale_whois_cache_ttl_ms,
    whois_cache: std.ArrayList(TailscaleWhoisCacheEntry) = .empty,
    cf_access_enabled: bool = false,
    cf_access_issuer: ?[]u8 = null,
    cf_access_aud: ?[]u8 = null,
    cf_access_jwks_url: ?[]u8 = null,
    cf_access_allowed_emails: [][]u8 = &.{},
    cf_access_jwks_fetch_fn: ?CfAccessJwksFetchFn = null,
    cf_access_jwks_fetch_ctx: ?*anyopaque = null,
    cf_access_jwks_cache_ttl_ms: i64 = default_cf_access_jwks_cache_ttl_ms,
    cf_access_jwks_refresh_cooldown_ms: i64 = default_cf_access_jwks_refresh_cooldown_ms,
    cf_access_now_sec_fn: ?CfAccessNowSecFn = null,
    cf_access_now_sec_ctx: ?*anyopaque = null,
    cf_access_jwks_keys: []CfAccessJwk = &.{},
    cf_access_jwks_expires_at_ms: i64 = 0,
    cf_access_jwks_last_refresh_ms: i64 = 0,
    cf_access_jwks_has_refreshed: bool = false,
    static_assets: StaticAssetCache = undefined,
    conns: std.ArrayList(*ClientConn) = .empty,
    rate_limits: std.ArrayList(IpRateLimit) = .empty,
    agent_browser_bin: ?[]u8 = null,
    browser_profiles_dir: ?[]u8 = null,
    browser_home_dir: ?[]u8 = null,
    browser_env_bin: ?[]u8 = null,
    browser_allowed_loopback_ports: []u16 = &.{},
    browser_work_mutex: Io.Mutex = .init,
    browser_work_wake: WakePipe = undefined,
    browser_jobs: std.ArrayList(BrowserJob) = .empty,
    browser_done: BrowserDoneBatch = .{},
    browser_jobs_executing: usize = 0,
    browser_list_coalescer: ListCoalescer = .idle,
    browser_workers_started: bool = false,
    browser_workers: [browser_worker_count]?std.Thread = .{ null, null },
    pty: pty_bridge.PtyManager,
    next_conn_id: u64 = 1,
    next_ws_client_seq: u64 = 1,

    pub fn start(
        allocator: Allocator,
        io: Io,
        control: *control_socket.Server,
        opts: Options,
    ) !*WebServer {
        const trimmed_token = std.mem.trim(u8, opts.token, " \t\r\n");
        if (trimmed_token.len == 0) return error.InvalidToken;

        const address = try std.Io.net.IpAddress.parse(opts.bind, opts.port);
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer _ = std.c.close(listener.socket.handle);

        const actual_port = listener.socket.address.getPort();
        setNonBlocking(listener.socket.handle);
        setCloseOnExec(listener.socket.handle);

        const is_ipv6 = std.mem.indexOfScalar(u8, opts.bind, ':') != null;
        const bound_url = if (is_ipv6)
            try std.fmt.allocPrint(allocator, "http://[{s}]:{d}", .{ opts.bind, actual_port })
        else
            try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ opts.bind, actual_port });
        errdefer allocator.free(bound_url);

        const token_copy = try allocator.dupe(u8, trimmed_token);
        errdefer {
            std.crypto.secureZero(u8, token_copy);
            allocator.free(token_copy);
        }

        var token_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(token_copy, &token_hash, .{});

        var allowed_users_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (allowed_users_list.items) |u| allocator.free(u);
            allowed_users_list.deinit(allocator);
        }
        for (opts.tailscale_allowed_users) |raw_user| {
            const trimmed = std.mem.trim(u8, raw_user, " \t\r\n");
            if (trimmed.len == 0) continue;
            try allowed_users_list.ensureUnusedCapacity(allocator, 1);
            allowed_users_list.appendAssumeCapacity(try allocator.dupe(u8, trimmed));
        }
        const owned_allowed_users = try allowed_users_list.toOwnedSlice(allocator);
        errdefer {
            for (owned_allowed_users) |u| allocator.free(u);
            allocator.free(owned_allowed_users);
        }

        var owned_cf_issuer: ?[]u8 = null;
        errdefer if (owned_cf_issuer) |v| allocator.free(v);
        var owned_cf_aud: ?[]u8 = null;
        errdefer if (owned_cf_aud) |v| allocator.free(v);
        var owned_cf_jwks_url: ?[]u8 = null;
        errdefer if (owned_cf_jwks_url) |v| allocator.free(v);
        var cf_access_enabled = false;

        if (opts.cf_access_team_domain) |raw_domain| {
            if (opts.cf_access_aud) |raw_aud| {
                const trimmed_aud = std.mem.trim(u8, raw_aud, " \t\r\n");
                if (trimmed_aud.len > 0) {
                    if (try normalizeCfAccessTeamDomain(allocator, raw_domain)) |norm_issuer| {
                        owned_cf_issuer = norm_issuer;
                        owned_cf_aud = try allocator.dupe(u8, trimmed_aud);
                        owned_cf_jwks_url = try std.fmt.allocPrint(allocator, "{s}/cdn-cgi/access/certs", .{norm_issuer});
                        cf_access_enabled = true;
                    }
                }
            }
        }

        var cf_allowed_emails_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (cf_allowed_emails_list.items) |e| allocator.free(e);
            cf_allowed_emails_list.deinit(allocator);
        }
        for (opts.cf_access_allowed_emails) |raw_email| {
            const trimmed = std.mem.trim(u8, raw_email, " \t\r\n");
            if (trimmed.len == 0) continue;
            try cf_allowed_emails_list.ensureUnusedCapacity(allocator, 1);
            cf_allowed_emails_list.appendAssumeCapacity(try allocator.dupe(u8, trimmed));
        }
        const owned_cf_allowed_emails = try cf_allowed_emails_list.toOwnedSlice(allocator);
        errdefer {
            for (owned_cf_allowed_emails) |e| allocator.free(e);
            allocator.free(owned_cf_allowed_emails);
        }

        var dock_roots_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (dock_roots_list.items) |r| allocator.free(r);
            dock_roots_list.deinit(allocator);
        }
        for (opts.dock_workspace_roots) |raw_root| {
            const trimmed = std.mem.trim(u8, raw_root, " \t\r\n");
            if (trimmed.len == 0) continue;
            try dock_roots_list.ensureUnusedCapacity(allocator, 1);
            dock_roots_list.appendAssumeCapacity(try allocator.dupe(u8, trimmed));
        }
        const owned_dock_roots = try dock_roots_list.toOwnedSlice(allocator);
        errdefer {
            for (owned_dock_roots) |r| allocator.free(r);
            allocator.free(owned_dock_roots);
        }

        var static_assets = try StaticAssetCache.init(allocator);
        errdefer static_assets.deinit(allocator);

        const owned_prototypes_dir: ?[]u8 = if (opts.prototypes_dir) |p| try allocator.dupe(u8, p) else null;
        errdefer if (owned_prototypes_dir) |p| allocator.free(p);
        const owned_skills_home_dir: ?[]u8 = if (opts.skills_home_dir) |p| try allocator.dupe(u8, p) else null;
        errdefer if (owned_skills_home_dir) |p| allocator.free(p);
        const owned_browser_bin: ?[]u8 = if (opts.agent_browser_bin) |b| try allocator.dupe(u8, b) else null;
        errdefer if (owned_browser_bin) |b| allocator.free(b);
        const owned_profiles_dir: ?[]u8 = if (opts.browser_profiles_dir) |p| try allocator.dupe(u8, p) else null;
        errdefer if (owned_profiles_dir) |p| allocator.free(p);

        const env_map = control.assistantRunner().opts.environ_map;
        var raw_home: ?[]const u8 = if (env_map) |env| env.get("HOME") else null;
        var raw_env_bin: ?[]const u8 = if (env_map) |env| env.get("AGENT_BROWSER_BIN") else null;
        var raw_loopback_ports: ?[]const u8 = if (env_map) |env| env.get("SIMPLEX_BROWSER_ALLOWED_LOOPBACK_PORTS") else null;
        var raw_prototypes_dir: ?[]const u8 = if (env_map) |env| env.get("SIMPLEX_PROTOTYPES_DIR") else null;
        if (raw_home == null) {
            if (std.c.getenv("HOME")) |raw| raw_home = std.mem.span(raw);
        }
        if (raw_env_bin == null) {
            if (std.c.getenv("AGENT_BROWSER_BIN")) |raw| raw_env_bin = std.mem.span(raw);
        }
        if (raw_loopback_ports == null) {
            if (std.c.getenv("SIMPLEX_BROWSER_ALLOWED_LOOPBACK_PORTS")) |raw| raw_loopback_ports = std.mem.span(raw);
        }
        if (raw_prototypes_dir == null) {
            if (std.c.getenv("SIMPLEX_PROTOTYPES_DIR")) |raw| raw_prototypes_dir = std.mem.span(raw);
        }
        const owned_home_dir: ?[]u8 = if (raw_home) |h| try allocator.dupe(u8, h) else null;
        errdefer if (owned_home_dir) |h| allocator.free(h);
        const owned_env_bin: ?[]u8 = if (raw_env_bin) |eb| try allocator.dupe(u8, eb) else null;
        errdefer if (owned_env_bin) |eb| allocator.free(eb);
        const owned_prototypes_env_dir: ?[]u8 = if (raw_prototypes_dir) |pd| try allocator.dupe(u8, pd) else null;
        errdefer if (owned_prototypes_env_dir) |pd| allocator.free(pd);

        var owned_loopback_ports: []u16 = &.{};
        if (opts.browser_allowed_loopback_ports.len > 0) {
            owned_loopback_ports = try allocator.dupe(u16, opts.browser_allowed_loopback_ports);
        } else if (raw_loopback_ports) |rp| {
            if (rp.len > 0) {
                owned_loopback_ports = try browser_bridge.parseAllowedLoopbackPorts(allocator, rp);
            }
        }
        errdefer if (owned_loopback_ports.len > 0) allocator.free(owned_loopback_ports);

        const self = try allocator.create(WebServer);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .control = control,
            .listen_fd = listener.socket.handle,
            .bound_port = actual_port,
            .bound_url = bound_url,
            .token = token_copy,
            .token_hash = token_hash,
            .wake = WakePipe.init(),
            .browser_work_wake = WakePipe.init(),
            .allow_tailscale = opts.allow_tailscale,
            .tailscale_allowed_users = owned_allowed_users,
            .dock_workspace_roots = owned_dock_roots,
            .prototypes_dir = owned_prototypes_dir,
            .prototypes_env_dir = owned_prototypes_env_dir,
            .skills_home_dir = owned_skills_home_dir,
            .tailscale_whois_fn = opts.tailscale_whois_fn,
            .tailscale_whois_ctx = opts.tailscale_whois_ctx,
            .tailscale_whois_cache_ttl_ms = opts.tailscale_whois_cache_ttl_ms,
            .cf_access_enabled = cf_access_enabled,
            .cf_access_issuer = owned_cf_issuer,
            .cf_access_aud = owned_cf_aud,
            .cf_access_jwks_url = owned_cf_jwks_url,
            .cf_access_allowed_emails = owned_cf_allowed_emails,
            .cf_access_jwks_fetch_fn = opts.cf_access_jwks_fetch_fn,
            .cf_access_jwks_fetch_ctx = opts.cf_access_jwks_fetch_ctx,
            .cf_access_jwks_cache_ttl_ms = opts.cf_access_jwks_cache_ttl_ms,
            .cf_access_jwks_refresh_cooldown_ms = opts.cf_access_jwks_refresh_cooldown_ms,
            .cf_access_now_sec_fn = opts.cf_access_now_sec_fn,
            .cf_access_now_sec_ctx = opts.cf_access_now_sec_ctx,
            .static_assets = static_assets,
            .agent_browser_bin = owned_browser_bin,
            .browser_profiles_dir = owned_profiles_dir,
            .browser_home_dir = owned_home_dir,
            .browser_env_bin = owned_env_bin,
            .browser_allowed_loopback_ports = owned_loopback_ports,
            .pty = pty_bridge.PtyManager.init(allocator),
        };
        errdefer self.wake.deinit();
        errdefer self.browser_work_wake.deinit();

        try control.setWebUrl(bound_url);
        errdefer control.setWebUrl(null) catch {};

        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn boundPort(self: *const WebServer) u16 {
        return self.bound_port;
    }

    pub fn webUrl(self: *const WebServer) []const u8 {
        return self.bound_url;
    }

    pub fn stopWithCloseCode(self: *WebServer, close_code: u16) void {
        self.stop_ws_close_code.store(close_code, .release);
        self.stop();
    }

    pub fn stop(self: *WebServer) void {
        self.stopping.store(true, .release);
        self.wake.notify();
        self.browser_work_wake.notify();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        for (&self.browser_workers) |*slot| {
            if (slot.*) |wt| {
                wt.join();
                slot.* = null;
            }
        }
        self.control.setWebUrl(null) catch {};
        self.pty.deinit();
        const allocator = self.allocator;
        for (self.browser_jobs.items) |*job| job.deinit(allocator);
        self.browser_jobs.deinit(allocator);
        self.browser_done.deinit(allocator);
        self.browser_list_coalescer = .idle;
        const hub = self.control.surfaceHub();
        for (self.conns.items) |conn| {
            conn.deinit(allocator, hub);
        }
        self.conns.deinit(allocator);
        self.rate_limits.deinit(allocator);
        for (self.whois_cache.items) |entry| {
            allocator.free(entry.ip);
            allocator.free(entry.login);
        }
        self.whois_cache.deinit(allocator);
        for (self.tailscale_allowed_users) |u| allocator.free(u);
        if (self.tailscale_allowed_users.len > 0) allocator.free(self.tailscale_allowed_users);
        freeCfAccessJwks(allocator, self.cf_access_jwks_keys);
        if (self.cf_access_issuer) |v| allocator.free(v);
        if (self.cf_access_aud) |v| allocator.free(v);
        if (self.cf_access_jwks_url) |v| allocator.free(v);
        for (self.cf_access_allowed_emails) |e| allocator.free(e);
        if (self.cf_access_allowed_emails.len > 0) allocator.free(self.cf_access_allowed_emails);
        for (self.dock_workspace_roots) |r| allocator.free(r);
        if (self.dock_workspace_roots.len > 0) allocator.free(self.dock_workspace_roots);
        if (self.prototypes_dir) |p| allocator.free(p);
        if (self.prototypes_env_dir) |p| allocator.free(p);
        if (self.skills_home_dir) |p| allocator.free(p);
        if (self.agent_browser_bin) |b| allocator.free(b);
        if (self.browser_profiles_dir) |p| allocator.free(p);
        if (self.browser_home_dir) |h| allocator.free(h);
        if (self.browser_env_bin) |eb| allocator.free(eb);
        if (self.browser_allowed_loopback_ports.len > 0) allocator.free(self.browser_allowed_loopback_ports);
        self.static_assets.deinit(allocator);
        self.browser_work_wake.deinit();
        self.wake.deinit();
        _ = std.c.close(self.listen_fd);
        std.crypto.secureZero(u8, self.token);
        allocator.free(self.token);
        allocator.free(self.bound_url);
        allocator.destroy(self);
    }

    fn nowMs(self: *const WebServer) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    fn serveLoop(self: *WebServer) void {
        var pfds: std.ArrayList(std.posix.pollfd) = .empty;
        defer pfds.deinit(self.allocator);
        var tracks: std.ArrayList(PollTrack) = .empty;
        defer tracks.deinit(self.allocator);
        var pty_tracks: std.ArrayList(PtyPollTrack) = .empty;
        defer pty_tracks.deinit(self.allocator);

        while (!self.stopping.load(.acquire)) {
            pfds.clearRetainingCapacity();
            tracks.clearRetainingCapacity();
            pty_tracks.clearRetainingCapacity();

            pfds.append(self.allocator, .{
                .fd = self.listen_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }) catch break;

            var wake_pfd_idx: ?usize = null;
            if (self.wake.readFd()) |wfd| {
                wake_pfd_idx = pfds.items.len;
                pfds.append(self.allocator, .{
                    .fd = wfd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }) catch break;
            }

            for (self.conns.items, 0..) |conn, idx| {
                if (conn.isClosed()) continue;
                var fd_events: i16 = 0;
                switch (conn.state) {
                    .http_read => fd_events = std.posix.POLL.IN,
                    .http_write => fd_events = std.posix.POLL.OUT,
                    .browser_wait => fd_events = 0,
                    .ws_hub, .ws_proxy, .ws_terminal => {
                        fd_events = std.posix.POLL.IN;
                        if (conn.hasPendingWrite()) fd_events |= std.posix.POLL.OUT;
                    },
                    .ws_closing => {
                        if (conn.hasPendingWrite()) fd_events |= std.posix.POLL.OUT;
                    },
                    .closed => continue,
                }
                const fd_pfd = pfds.items.len;
                pfds.append(self.allocator, .{
                    .fd = conn.fd,
                    .events = fd_events,
                    .revents = 0,
                }) catch break;

                var hub_pfd: ?usize = null;
                var proxy_pfd: ?usize = null;
                switch (conn.state) {
                    .ws_hub => |*ws_hub| {
                        var hub_events: i16 = 0;
                        if (conn.pendingWriteBytes() < ws_hub_read_high_water_bytes) {
                            hub_events |= std.posix.POLL.IN;
                        }
                        if (ws_hub.hasPendingHubWrite()) hub_events |= std.posix.POLL.OUT;
                        if (hub_events != 0) {
                            hub_pfd = pfds.items.len;
                            pfds.append(self.allocator, .{
                                .fd = ws_hub.hub_fd,
                                .events = hub_events,
                                .revents = 0,
                            }) catch break;
                        }
                    },
                    .ws_proxy => |*ws_proxy| {
                        var proxy_events: i16 = std.posix.POLL.IN;
                        if (ws_proxy.hasPendingProxyWrite()) proxy_events |= std.posix.POLL.OUT;
                        proxy_pfd = pfds.items.len;
                        pfds.append(self.allocator, .{
                            .fd = ws_proxy.proxy_fd,
                            .events = proxy_events,
                            .revents = 0,
                        }) catch break;
                    },
                    else => {},
                }

                tracks.append(self.allocator, .{
                    .conn_idx = idx,
                    .fd_pfd = fd_pfd,
                    .hub_pfd = hub_pfd,
                    .proxy_pfd = proxy_pfd,
                }) catch break;
            }

            for (self.pty.sessions.items) |sess| {
                const master_fd = sess.masterFd() orelse continue;
                if (sess.id.len > 32) continue;
                var pty_events: i16 = std.posix.POLL.IN;
                if (sess.hasPendingInputWrite()) pty_events |= std.posix.POLL.OUT;
                const pfd_idx = pfds.items.len;
                pfds.append(self.allocator, .{
                    .fd = master_fd,
                    .events = pty_events,
                    .revents = 0,
                }) catch break;
                var pt = PtyPollTrack{
                    .master_fd = master_fd,
                    .pfd_idx = pfd_idx,
                };
                @memcpy(pt.session_id[0..sess.id.len], sess.id);
                pt.session_id_len = @intCast(sess.id.len);
                pty_tracks.append(self.allocator, pt) catch break;
            }

            const ready = std.posix.poll(pfds.items, 50) catch 0;
            if (wake_pfd_idx) |widx| {
                if ((pfds.items[widx].revents & std.posix.POLL.IN) != 0) {
                    self.wake.drain();
                    if (self.stopping.load(.acquire)) break;
                }
            }
            self.drainBrowserCompletions(self.nowMs());

            if (ready > 0) {
                if ((pfds.items[0].revents & std.posix.POLL.IN) != 0) {
                    self.acceptPending();
                }

                const tick_now = self.nowMs();
                for (tracks.items) |track| {
                    if (track.conn_idx >= self.conns.items.len) continue;
                    const conn = self.conns.items[track.conn_idx];
                    if (conn.isClosed()) continue;

                    const revents = pfds.items[track.fd_pfd].revents;
                    if ((revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                        self.closeConn(conn);
                        continue;
                    }
                    if (conn.state == .browser_wait) {
                        if ((revents & std.posix.POLL.HUP) != 0) {
                            self.closeConn(conn);
                        }
                        continue;
                    }
                    if ((revents & std.posix.POLL.OUT) != 0) {
                        self.flushClientWrite(conn);
                    }
                    if (!conn.isClosed() and (revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0) {
                        self.handleClientReadable(conn, tick_now);
                    }

                    if (conn.state == .ws_hub) {
                        if (track.hub_pfd) |hpfd| {
                            const hrevents = pfds.items[hpfd].revents;
                            if ((hrevents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                                self.initiateWsClose(conn, 1001, tick_now);
                            } else {
                                if ((hrevents & std.posix.POLL.OUT) != 0) {
                                    self.flushHubWrite(conn);
                                }
                                if (conn.state == .ws_hub and (hrevents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0) {
                                    self.handleHubReadable(conn, tick_now);
                                }
                            }
                        }
                    }
                    if (conn.state == .ws_proxy) {
                        if (track.proxy_pfd) |ppfd| {
                            const prevents = pfds.items[ppfd].revents;
                            if ((prevents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                                self.initiateWsClose(conn, 1001, tick_now);
                            } else {
                                if ((prevents & std.posix.POLL.OUT) != 0) {
                                    self.flushProxyWrite(conn);
                                }
                                if (conn.state == .ws_proxy and (prevents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0) {
                                    self.handleProxyReadable(conn, tick_now);
                                }
                            }
                        }
                    }
                }

                self.dispatchPtyPollTracks(pty_tracks.items, pfds.items, tick_now);
            }

            self.housekeepConnections(self.nowMs());
            self.reapClosedConnections();
        }
        self.gracefulCloseWebSockets(&pfds);
    }

    fn dispatchPtyPollTracks(
        self: *WebServer,
        pty_tracks: []const PtyPollTrack,
        pfds: []const std.posix.pollfd,
        tick_now: i64,
    ) void {
        for (pty_tracks) |pt| {
            const sess = self.pty.findById(pt.sessionId()) orelse continue;
            const current_fd = sess.masterFd() orelse continue;
            if (current_fd != pt.master_fd) continue;
            const revents = pfds[pt.pfd_idx].revents;
            if ((revents & std.posix.POLL.OUT) != 0) {
                self.pty.flushInput(sess);
            }
            if (sess.masterFd() != null and (revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                self.handlePtyReadable(sess, tick_now);
            }
        }
    }

    fn closeConn(self: *WebServer, conn: *ClientConn) void {
        conn.markClosed(self.allocator, self.control.surfaceHub());
    }

    fn closeOrphanedTerminalClients(self: *WebServer, now: i64) void {
        for (self.conns.items) |conn| {
            switch (conn.state) {
                .ws_terminal => |*ws_term| {
                    if (self.pty.findById(ws_term.sessionId()) == null) {
                        self.initiateWsClose(conn, 1000, now);
                    }
                },
                else => {},
            }
        }
    }

    fn gracefulCloseWebSockets(self: *WebServer, pfds: *std.ArrayList(std.posix.pollfd)) void {
        const close_code = self.stop_ws_close_code.load(.acquire);
        const now = self.nowMs();
        var any_ws = false;
        for (self.conns.items) |conn| {
            switch (conn.state) {
                .ws_hub => {
                    any_ws = true;
                    self.handleHubReadable(conn, now);
                    if (conn.state == .ws_hub) {
                        self.initiateWsClose(conn, close_code, now);
                    }
                },
                .ws_terminal => {
                    any_ws = true;
                    self.initiateWsClose(conn, close_code, now);
                },
                .ws_proxy => {
                    any_ws = true;
                    self.initiateWsClose(conn, close_code, now);
                },
                .ws_closing => {
                    if (conn.hasPendingWrite()) any_ws = true;
                },
                .http_read, .http_write, .browser_wait, .closed => {},
            }
        }
        if (!any_ws) return;

        const deadline = now + 50;
        while (true) {
            pfds.clearRetainingCapacity();
            for (self.conns.items) |conn| {
                if (conn.isClosed() or !conn.hasPendingWrite()) continue;
                pfds.append(self.allocator, .{
                    .fd = conn.fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }) catch break;
            }
            if (pfds.items.len == 0) return;
            const remaining = deadline - self.nowMs();
            if (remaining <= 0) return;
            const ready = std.posix.poll(pfds.items, @intCast(@min(remaining, 10))) catch return;
            if (ready <= 0) continue;
            for (self.conns.items) |conn| {
                if (!conn.isClosed() and conn.hasPendingWrite()) {
                    self.flushClientWrite(conn);
                }
            }
        }
    }

    fn acceptPending(self: *WebServer) void {
        const now = self.nowMs();
        while (!self.stopping.load(.acquire)) {
            var storage: std.posix.sockaddr.storage = std.mem.zeroes(std.posix.sockaddr.storage);
            var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
            const rc = std.c.accept(self.listen_fd, @ptrCast(&storage), &addr_len);
            if (rc < 0) break;

            const client_fd: std.posix.fd_t = @intCast(rc);
            if (self.conns.items.len >= max_connections) {
                _ = std.c.close(client_fd);
                continue;
            }
            setNonBlocking(client_fd);
            setCloseOnExec(client_fd);
            disableSigpipe(client_fd);
            setTcpNoDelay(client_fd);

            const conn = self.allocator.create(ClientConn) catch {
                _ = std.c.close(client_fd);
                continue;
            };
            const assigned_id = self.next_conn_id;
            self.next_conn_id += 1;
            conn.* = .{
                .id = assigned_id,
                .fd = client_fd,
                .peer_ip = extractPeerIp(&storage),
                .last_activity_ms = now,
            };
            self.conns.append(self.allocator, conn) catch {
                conn.deinit(self.allocator, self.control.surfaceHub());
                continue;
            };
        }
    }

    fn housekeepConnections(self: *WebServer, now: i64) void {
        self.pty.housekeep(now);
        self.notifyExitedPtySessions();
        self.closeOrphanedTerminalClients(now);
        for (self.conns.items) |conn| {
            switch (conn.state) {
                .http_read, .http_write => {
                    if (now - conn.last_activity_ms >= http_idle_timeout_ms) {
                        self.closeConn(conn);
                    }
                },
                .browser_wait => {
                    if (now - conn.last_activity_ms >= browser_pending_timeout_ms) {
                        self.closeConn(conn);
                    }
                },
                .ws_hub => |*ws_hub| {
                    if (now - conn.last_activity_ms >= ws_pong_timeout_ms) {
                        self.closeConn(conn);
                        continue;
                    }
                    if (now - ws_hub.last_ping_ms >= ws_ping_interval_ms) {
                        ws_hub.last_ping_ms = now;
                        self.enqueueWsFrame(conn, 0x9, "") catch {
                            self.closeConn(conn);
                            continue;
                        };
                        self.flushClientWrite(conn);
                    }
                },
                .ws_terminal => |*ws_term| {
                    if (now - conn.last_activity_ms >= ws_pong_timeout_ms) {
                        self.closeConn(conn);
                        continue;
                    }
                    if (now - ws_term.last_ping_ms >= ws_ping_interval_ms) {
                        ws_term.last_ping_ms = now;
                        self.enqueueWsFrame(conn, 0x9, "") catch {
                            self.closeConn(conn);
                            continue;
                        };
                        self.flushClientWrite(conn);
                    }
                },
                .ws_proxy => |*ws_proxy| {
                    if (now - ws_proxy.last_client_activity_ms >= ws_proxy_idle_timeout_ms or
                        now - conn.last_activity_ms >= ws_proxy_idle_timeout_ms)
                    {
                        self.initiateWsClose(conn, 1001, now);
                    }
                },
                .ws_closing => |closing| {
                    if (!conn.hasPendingWrite() or now >= closing.deadline_ms) {
                        self.closeConn(conn);
                    }
                },
                .closed => {},
            }
        }
    }

    fn reapClosedConnections(self: *WebServer) void {
        const hub = self.control.surfaceHub();
        var i: usize = 0;
        while (i < self.conns.items.len) {
            if (self.conns.items[i].isClosed()) {
                const removed = self.conns.swapRemove(i);
                removed.deinit(self.allocator, hub);
            } else {
                i += 1;
            }
        }
    }

    fn flushClientWrite(self: *WebServer, conn: *ClientConn) void {
        while (!conn.isClosed() and conn.hasPendingWrite()) {
            const has_buf = conn.write_offset < conn.write_buf.items.len;
            const has_static = switch (conn.state) {
                .http_write => |hw| hw.static_offset < hw.static_body.len,
                else => false,
            };
            const remaining = if (has_buf)
                conn.write_buf.items[conn.write_offset..]
            else switch (conn.state) {
                .http_write => |hw| hw.static_body[hw.static_offset..],
                else => break,
            };
            var flags: u32 = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
            if (builtin.os.tag == .linux and has_buf and has_static) {
                flags |= std.posix.MSG.MORE;
            }
            const rc = std.c.send(conn.fd, remaining.ptr, remaining.len, flags);
            if (rc > 0) {
                const sent: usize = @intCast(rc);
                if (has_buf) {
                    conn.write_offset += sent;
                    conn.compactWriteBuf();
                } else {
                    switch (conn.state) {
                        .http_write => |*hw| {
                            hw.static_offset += sent;
                            if (hw.static_offset >= hw.static_body.len) {
                                hw.static_body = "";
                                hw.static_offset = 0;
                            }
                        },
                        else => {},
                    }
                }
                continue;
            }
            if (rc == 0) {
                self.closeConn(conn);
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.closeConn(conn);
                    return;
                },
            }
        }
        if (!conn.hasPendingWrite()) {
            switch (conn.state) {
                .http_write => |*hw| {
                    hw.static_body = "";
                    hw.static_offset = 0;
                    switch (hw.mode) {
                        .close_after => self.closeConn(conn),
                        .keep_alive => conn.state = .http_read,
                    }
                },
                .ws_closing => self.closeConn(conn),
                else => {},
            }
        }
    }

    fn flushHubWrite(self: *WebServer, conn: *ClientConn) void {
        while (conn.state == .ws_hub) {
            const ws_hub = &conn.state.ws_hub;
            if (!ws_hub.hasPendingHubWrite()) return;
            const remaining = ws_hub.hub_write_buf.items[ws_hub.hub_write_offset..];
            const flags = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
            const rc = std.c.send(ws_hub.hub_fd, remaining.ptr, remaining.len, flags);
            if (rc > 0) {
                ws_hub.hub_write_offset += @intCast(rc);
                ws_hub.compactHubWriteBuf();
                continue;
            }
            if (rc == 0) {
                self.initiateWsClose(conn, 1001, self.nowMs());
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.initiateWsClose(conn, 1001, self.nowMs());
                    return;
                },
            }
        }
    }

    fn flushProxyWrite(self: *WebServer, conn: *ClientConn) void {
        while (conn.state == .ws_proxy) {
            const ws_proxy = &conn.state.ws_proxy;
            if (!ws_proxy.hasPendingProxyWrite()) return;
            const remaining = ws_proxy.proxy_write_buf.items[ws_proxy.proxy_write_offset..];
            const flags = std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT;
            const rc = std.c.send(ws_proxy.proxy_fd, remaining.ptr, remaining.len, flags);
            if (rc > 0) {
                ws_proxy.proxy_write_offset += @intCast(rc);
                ws_proxy.compactProxyWriteBuf();
                continue;
            }
            if (rc == 0) {
                self.initiateWsClose(conn, 1001, self.nowMs());
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.initiateWsClose(conn, 1001, self.nowMs());
                    return;
                },
            }
        }
    }

    fn totalProxyBufferedBytes(self: *const WebServer) usize {
        var total: usize = 0;
        for (self.conns.items) |c| {
            switch (c.state) {
                .ws_proxy => |*ws_proxy| {
                    total += (c.write_buf.items.len - c.write_offset);
                    total += (ws_proxy.proxy_write_buf.items.len - ws_proxy.proxy_write_offset);
                },
                else => {},
            }
        }
        return total;
    }

    fn countActiveBrowserProxies(self: *const WebServer) usize {
        var count: usize = 0;
        for (self.conns.items) |c| {
            if (c.state == .ws_proxy) count += 1;
        }
        return count;
    }

    fn countReservedBrowserProxies(self: *const WebServer) usize {
        var count: usize = 0;
        for (self.conns.items) |c| {
            switch (c.state) {
                .ws_proxy => count += 1,
                .browser_wait => |kind| {
                    if (kind == .ws_upgrade) count += 1;
                },
                else => {},
            }
        }
        return count;
    }

    fn handleProxyReadable(self: *WebServer, conn: *ClientConn, now: i64) void {
        var tmp: [32768]u8 = undefined;
        var drained_bytes: usize = 0;
        var iters: usize = 0;
        while (conn.state == .ws_proxy and
            drained_bytes < max_proxy_drain_bytes_per_tick and iters < max_proxy_drain_iters_per_tick)
        {
            iters += 1;
            const proxy_fd = conn.state.ws_proxy.proxy_fd;
            const rc = std.c.recv(proxy_fd, &tmp, tmp.len, std.posix.MSG.DONTWAIT);
            if (rc > 0) {
                conn.last_activity_ms = now;
                const n: usize = @intCast(rc);
                drained_bytes += n;
                const pending = conn.write_buf.items.len - conn.write_offset;
                if (pending + n > max_proxy_client_write_bytes or
                    self.totalProxyBufferedBytes() + n > max_total_proxy_buffer_bytes)
                {
                    self.closeConn(conn);
                    return;
                }
                conn.write_buf.appendSlice(self.allocator, tmp[0..n]) catch {
                    self.closeConn(conn);
                    return;
                };
                self.flushClientWrite(conn);
                continue;
            }
            if (rc == 0) {
                self.initiateWsClose(conn, 1001, now);
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.initiateWsClose(conn, 1001, now);
                    return;
                },
            }
        }
    }

    fn handleClientReadable(self: *WebServer, conn: *ClientConn, now: i64) void {
        var tmp: [16384]u8 = undefined;
        var proxy_drained: usize = 0;
        var proxy_iters: usize = 0;
        while (!conn.isClosed()) {
            if (conn.state == .ws_proxy and
                (proxy_drained >= max_proxy_client_drain_bytes_per_tick or proxy_iters >= max_proxy_drain_iters_per_tick))
            {
                return;
            }
            const flags = std.posix.MSG.DONTWAIT;
            const rc = std.c.recv(conn.fd, &tmp, tmp.len, flags);
            if (rc > 0) {
                conn.last_activity_ms = now;
                const n: usize = @intCast(rc);
                if (conn.state == .ws_proxy) {
                    const ws_proxy = &conn.state.ws_proxy;
                    ws_proxy.last_client_activity_ms = now;
                    proxy_drained += n;
                    proxy_iters += 1;
                    const pending = ws_proxy.proxy_write_buf.items.len - ws_proxy.proxy_write_offset;
                    if (pending + n > max_proxy_upstream_write_bytes or
                        self.totalProxyBufferedBytes() + n > max_total_proxy_buffer_bytes)
                    {
                        self.closeConn(conn);
                        return;
                    }
                    ws_proxy.proxy_write_buf.appendSlice(self.allocator, tmp[0..n]) catch {
                        self.closeConn(conn);
                        return;
                    };
                    self.flushProxyWrite(conn);
                    continue;
                }
                const max_read = if (conn.state == .http_read) blk: {
                    const sample = if (conn.read_buf.items.len > 0) conn.read_buf.items else tmp[0..n];
                    break :blk httpReadLimit(sample);
                } else max_ws_message_bytes + 4096;
                if (conn.read_buf.items.len + n > max_read) {
                    if (conn.state == .http_read) {
                        self.sendSimpleJson(conn, 413, "Payload Too Large", "{\"error\":\"payload_too_large\"}", null);
                    } else {
                        self.initiateWsClose(conn, 1009, now);
                    }
                    return;
                }
                conn.read_buf.appendSlice(self.allocator, tmp[0..n]) catch {
                    self.closeConn(conn);
                    return;
                };
                if (conn.state == .http_read) {
                    while (conn.state == .http_read and conn.read_buf.items.len > 0) {
                        if (!self.tryProcessHttp(conn, now)) break;
                    }
                    if ((conn.state == .ws_hub or conn.state == .ws_terminal) and conn.read_buf.items.len > 0) {
                        self.processWsFrames(conn, now);
                    }
                    if (conn.state != .http_read) break;
                } else if (conn.state == .ws_hub or conn.state == .ws_terminal) {
                    self.processWsFrames(conn, now);
                }
                continue;
            }
            if (rc == 0) {
                self.closeConn(conn);
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.closeConn(conn);
                    return;
                },
            }
        }
    }

    fn handleHubReadable(self: *WebServer, conn: *ClientConn, now: i64) void {
        var tmp: [16384]u8 = undefined;
        var enqueued_any = false;
        while (conn.state == .ws_hub) {
            if (conn.pendingWriteBytes() >= ws_hub_read_high_water_bytes) {
                if (enqueued_any) {
                    self.flushClientWrite(conn);
                    enqueued_any = false;
                }
                if (conn.state != .ws_hub or conn.pendingWriteBytes() >= ws_hub_read_high_water_bytes) {
                    break;
                }
            }
            const hub_fd = conn.state.ws_hub.hub_fd;
            const rc = std.c.recv(hub_fd, &tmp, tmp.len, std.posix.MSG.DONTWAIT);
            if (rc > 0) {
                const n: usize = @intCast(rc);
                if (conn.state.ws_hub.hub_read_buf.items.len + n > max_ws_write_bytes) {
                    self.initiateWsClose(conn, 1009, now);
                    return;
                }
                conn.state.ws_hub.hub_read_buf.appendSlice(self.allocator, tmp[0..n]) catch {
                    self.closeConn(conn);
                    return;
                };
                if (self.drainHubLinesToWs(conn, now)) {
                    enqueued_any = true;
                    self.flushClientWrite(conn);
                    enqueued_any = false;
                }
                continue;
            }
            if (rc == 0) {
                if (enqueued_any and !conn.isClosed()) self.flushClientWrite(conn);
                self.initiateWsClose(conn, 1001, now);
                return;
            }
            switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => break,
                else => {
                    if (enqueued_any and !conn.isClosed()) self.flushClientWrite(conn);
                    self.initiateWsClose(conn, 1001, now);
                    return;
                },
            }
        }
        if (enqueued_any and !conn.isClosed()) {
            self.flushClientWrite(conn);
        }
    }

    fn drainHubLinesToWs(self: *WebServer, conn: *ClientConn, now: i64) bool {
        if (conn.state != .ws_hub) return false;
        const items = conn.state.ws_hub.hub_read_buf.items;
        var pos: usize = 0;
        var enqueued = false;
        while (pos < items.len) {
            const rel_nl = std.mem.indexOfScalar(u8, items[pos..], '\n') orelse break;
            const line_end = pos + rel_nl;
            const trimmed = std.mem.trimEnd(u8, items[pos..line_end], "\r");
            pos = line_end + 1;
            if (trimmed.len > 0) {
                self.enqueueWsFrame(conn, 0x1, trimmed) catch {
                    compactSliceHead(&conn.state.ws_hub.hub_read_buf, pos);
                    self.initiateWsClose(conn, 1011, now);
                    return enqueued;
                };
                enqueued = true;
            }
        }
        if (pos > 0 and conn.state == .ws_hub) {
            compactSliceHead(&conn.state.ws_hub.hub_read_buf, pos);
        }
        return enqueued;
    }

    fn tryProcessHttp(self: *WebServer, conn: *ClientConn, now: i64) bool {
        const parse_outcome = parseHttpRequest(conn.read_buf.items);
        switch (parse_outcome) {
            .incomplete => {
                if (std.mem.indexOf(u8, conn.read_buf.items, "\r\n\r\n") == null) {
                    if (conn.read_buf.items.len > max_http_header_bytes) {
                        conn.current_keep_alive = false;
                        self.sendSimpleJson(conn, 431, "Request Header Fields Too Large", "{\"error\":\"headers_too_large\"}", null);
                    }
                    return false;
                }
                if (parseHttpHeadersOnly(conn.read_buf.items)) |hdr_req| {
                    if (std.mem.eql(u8, hdr_req.method, "POST") and std.mem.eql(u8, hdr_req.path, "/api/uploads")) {
                        const auth = self.authenticateRequest(conn, &hdr_req, now);
                        if (auth.kind == .none) {
                            conn.current_keep_alive = false;
                            self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
                            return false;
                        }
                        if (auth.requiresSameOrigin() and !checkSameOrigin(&hdr_req, isLoopbackPeerIp(conn.peer_ip))) {
                            conn.current_keep_alive = false;
                            self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}", null);
                            return false;
                        }
                    }
                }
                return false;
            },
            .too_large => {
                conn.current_keep_alive = false;
                self.sendSimpleJson(conn, 413, "Payload Too Large", "{\"error\":\"payload_too_large\"}", null);
                return false;
            },
            .bad_request => {
                conn.current_keep_alive = false;
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"bad_request\"}", null);
                return false;
            },
            .ready => |req| {
                const consumed = req.total_consumed;
                conn.current_keep_alive = shouldKeepAlive(conn, &req);
                self.dispatchHttp(conn, &req, now);
                switch (conn.state) {
                    .http_read, .browser_wait, .ws_terminal => {
                        compactSliceHead(&conn.read_buf, consumed);
                        return conn.state == .http_read;
                    },
                    .http_write => |hw| {
                        if (hw.mode == .keep_alive) {
                            compactSliceHead(&conn.read_buf, consumed);
                        }
                        return false;
                    },
                    .ws_hub, .ws_proxy, .ws_closing, .closed => return false,
                }
            },
        }
    }

    fn dispatchHttp(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, now: i64) void {
        if (std.mem.eql(u8, req.path, "/healthz")) {
            if (std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "HEAD")) {
                const is_head = std.mem.eql(u8, req.method, "HEAD");
                const body = if (is_head) "" else healthz_body;
                self.sendStaticHttpResponse(conn, 200, "OK", "application/json; charset=utf-8", body, healthz_body.len, null, true);
                return;
            }
            self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
            return;
        }

        if (std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "HEAD")) {
            if (self.static_assets.match(req.path)) |asset| {
                self.serveStaticAsset(conn, req, asset);
                return;
            }
        }

        if (std.mem.eql(u8, req.path, "/api/auth")) {
            if (!std.mem.eql(u8, req.method, "POST")) {
                self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
                return;
            }
            self.handleAuthLogin(conn, req, now);
            return;
        }

        const trust_forwarded = isLoopbackPeerIp(conn.peer_ip);

        if (std.mem.eql(u8, req.path, "/api/logout")) {
            if (!std.mem.eql(u8, req.method, "POST")) {
                self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
                return;
            }
            const auth = self.authenticateRequest(conn, req, now);
            if (auth.requiresSameOrigin() and !checkSameOrigin(req, trust_forwarded)) {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}", null);
                return;
            }
            const secure_attr = if (isForwardedHttps(req)) "; Secure" else "";
            var cookie_buf: [192]u8 = undefined;
            const extra = std.fmt.bufPrint(
                &cookie_buf,
                "Set-Cookie: simplex_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0{s}\r\n",
                .{secure_attr},
            ) catch {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                return;
            };
            self.sendSimpleJson(conn, 200, "OK", "{\"ok\":true}", extra);
            return;
        }

        if (std.mem.eql(u8, req.path, "/api/auth/check")) {
            if (!std.mem.eql(u8, req.method, "GET")) {
                self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
                return;
            }
            const auth = self.authenticateRequest(conn, req, now);
            switch (auth.kind) {
                .none => self.sendSimpleJson(conn, 401, "Unauthorized", "{\"authenticated\":false}", null),
                .bearer => self.sendSimpleJson(conn, 200, "OK", "{\"authenticated\":true,\"method\":\"bearer\"}", null),
                .cookie => self.sendSimpleJson(conn, 200, "OK", "{\"authenticated\":true,\"method\":\"cookie\"}", null),
                .tailscale => {
                    var json_out: std.Io.Writer.Allocating = .init(self.allocator);
                    defer json_out.deinit();
                    std.json.Stringify.value(.{
                        .authenticated = true,
                        .method = "tailscale",
                        .user = auth.login() orelse "",
                    }, .{}, &json_out.writer) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                    self.sendSimpleJson(conn, 200, "OK", json_out.written(), null);
                },
                .cloudflare_access => {
                    var json_out: std.Io.Writer.Allocating = .init(self.allocator);
                    defer json_out.deinit();
                    std.json.Stringify.value(.{
                        .authenticated = true,
                        .method = "cloudflare_access",
                        .user = auth.login() orelse "",
                    }, .{}, &json_out.writer) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                    self.sendSimpleJson(conn, 200, "OK", json_out.written(), null);
                },
            }
            return;
        }

        if (std.mem.eql(u8, req.path, "/ws") or std.mem.eql(u8, req.path, "/ws/browser") or std.mem.eql(u8, req.path, "/ws/terminal")) {
            if (!std.mem.eql(u8, req.method, "GET")) {
                self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
                return;
            }
            const auth = self.authenticateRequest(conn, req, now);
            if (auth.kind == .none) {
                self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
                return;
            }
            if (auth.requiresSameOrigin() and !checkSameOrigin(req, trust_forwarded)) {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}", null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/ws/browser")) {
                self.handleBrowserWsUpgrade(conn, req, now);
            } else if (std.mem.eql(u8, req.path, "/ws/terminal")) {
                self.handleTerminalWsUpgrade(conn, req, now);
            } else {
                self.handleWsUpgrade(conn, req, now);
            }
            return;
        }

        if (web_prototypes.isPrototypeRoute(req.path)) {
            if (!std.mem.eql(u8, req.method, "GET") and !std.mem.eql(u8, req.method, "HEAD")) {
                self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
                return;
            }
            const auth = self.authenticateRequest(conn, req, now);
            if (auth.kind == .none) {
                self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
                return;
            }
            self.handleServePrototypeAsset(conn, req);
            return;
        }

        if (std.mem.startsWith(u8, req.path, "/api/")) {
            const auth = self.authenticateRequest(conn, req, now);
            if (auth.kind == .none) {
                self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
                return;
            }
            const is_dock_api = std.mem.startsWith(u8, req.path, "/api/dock/") or std.mem.startsWith(u8, req.path, "/api/terminal/");
            if (is_dock_api and !checkSameOrigin(req, trust_forwarded)) {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}", null);
                return;
            }
            const is_mutating = !std.mem.eql(u8, req.method, "GET") and !std.mem.eql(u8, req.method, "HEAD");
            if (is_mutating and auth.requiresSameOrigin() and !checkSameOrigin(req, trust_forwarded)) {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}", null);
                return;
            }
            self.dispatchAuthenticatedApi(conn, req);
            return;
        }

        if (shouldServeSpaShell(req)) {
            self.serveStaticAsset(conn, req, &self.static_assets.index_html);
            return;
        }

        self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
    }

    fn handleAuthLogin(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, now: i64) void {
        if (self.checkRateLimited(conn.peer_ip, now)) |retry_after_s| {
            var hdr_buf: [64]u8 = undefined;
            const extra = std.fmt.bufPrint(&hdr_buf, "Retry-After: {d}\r\n", .{retry_after_s}) catch null;
            self.sendSimpleJson(conn, 429, "Too Many Requests", "{\"error\":\"rate_limited\"}", extra);
            return;
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.recordAuthFailure(conn.peer_ip, now);
            self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
            return;
        };
        defer parsed.deinit();

        const candidate = blk: {
            if (parsed.value != .object) break :blk "";
            const val = parsed.value.object.get("token") orelse break :blk "";
            if (val != .string) break :blk "";
            break :blk val.string;
        };

        if (!self.tokenMatches(candidate)) {
            self.recordAuthFailure(conn.peer_ip, now);
            self.sendSimpleJson(conn, 401, "Unauthorized", "{\"error\":\"unauthorized\"}", null);
            return;
        }

        self.clearAuthFailures(conn.peer_ip);

        const secure_attr = if (isForwardedHttps(req)) "; Secure" else "";
        const extra = std.fmt.allocPrint(
            self.allocator,
            "Set-Cookie: simplex_session={s}; HttpOnly; SameSite=Strict; Path=/{s}\r\n",
            .{ self.token, secure_attr },
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(extra);
        self.sendSimpleJson(conn, 200, "OK", "{\"ok\":true}", extra);
    }

    fn dispatchAuthenticatedApi(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        if (std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "HEAD")) {
            if (std.mem.startsWith(u8, req.path, "/api/uploads/")) {
                self.handleGetUpload(conn, req);
                return;
            }
        }
        if (std.mem.eql(u8, req.method, "GET")) {
            if (std.mem.eql(u8, req.path, "/api/status")) {
                const json = self.encodeApiStatusJson() catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.allocator.free(json);
                self.sendSimpleJson(conn, 200, "OK", json, null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/snapshot")) {
                const json = self.control.encodeSnapshotJson(self.allocator) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.allocator.free(json);
                self.sendSimpleJson(conn, 200, "OK", json, null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/transcript")) {
                self.handleGetTranscript(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/context")) {
                self.handleGetWorkspaceContext(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/file")) {
                self.handleGetWorkspaceFile(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/diff")) {
                self.handleGetWorkspaceDiff(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/checkpoints")) {
                self.handleGetWorkspaceCheckpoints(conn);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/models")) {
                const json = self.control.executeListModelsJson(self.allocator) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.allocator.free(json);
                self.sendSimpleJson(conn, 200, "OK", json, null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/artifacts")) {
                self.sendSimpleJson(conn, 200, "OK", "{\"ok\":true,\"artifacts\":[]}", null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/artifacts/read")) {
                self.sendSimpleJson(conn, 404, "Not Found", "{\"ok\":false,\"error\":\"not_found\"}", null);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/prototypes")) {
                self.handleListPrototypes(conn);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/skills")) {
                self.handleListSkills(conn);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions")) {
                self.handleBrowserListSessions(conn);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/terminal/sessions")) {
                self.handleTerminalListSessions(conn);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/dock/file")) {
                self.handleDockFile(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/dock/files")) {
                self.handleDockFiles(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/dock/diff")) {
                self.handleDockDiff(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/dock/processes")) {
                self.handleDockProcesses(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/side-chats")) {
                const resp_line = self.control.executeSideChatListJson() catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.control.allocator.free(resp_line);
                self.sendControlJsonResponse(conn, resp_line);
                return;
            }
            if (std.mem.startsWith(u8, req.path, "/api/side-chats/")) {
                const raw_id = req.path["/api/side-chats/".len..];
                if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                const decoded_id = urlDecodeAlloc(self.allocator, raw_id) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_request\"}", null);
                    return;
                };
                defer self.allocator.free(decoded_id);
                const resp_line = self.control.executeSideChatGetJson(decoded_id) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.control.allocator.free(resp_line);
                self.sendControlJsonResponse(conn, resp_line);
                return;
            }
            if (std.mem.startsWith(u8, req.path, "/api/delegations/")) {
                const raw_id = req.path["/api/delegations/".len..];
                if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                const decoded_id = urlDecodeAlloc(self.allocator, raw_id) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_request\"}", null);
                    return;
                };
                defer self.allocator.free(decoded_id);

                var before_opt: ?usize = null;
                if (req.queryParam("before")) |raw_before| {
                    if (raw_before.len > 0) {
                        before_opt = std.fmt.parseInt(usize, raw_before, 10) catch {
                            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_cursor\",\"message\":\"Query parameter 'before' must be a non-negative integer.\"}", null);
                            return;
                        };
                    }
                }
                var limit_opt: ?usize = null;
                if (req.queryParam("limit")) |raw_limit| {
                    if (raw_limit.len > 0) {
                        const parsed_limit = std.fmt.parseInt(usize, raw_limit, 10) catch {
                            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"Query parameter 'limit' must be a positive integer.\"}", null);
                            return;
                        };
                        if (parsed_limit == 0) {
                            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"Query parameter 'limit' must be at least 1.\"}", null);
                            return;
                        }
                        limit_opt = parsed_limit;
                    }
                }

                const json_opt = self.encodeDelegationDetailJson(decoded_id, before_opt, limit_opt) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                if (json_opt) |json| {
                    defer self.allocator.free(json);
                    self.sendSimpleJson(conn, 200, "OK", json, null);
                } else {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                }
                return;
            }
            self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
            return;
        }

        if (std.mem.eql(u8, req.method, "POST")) {
            if (std.mem.eql(u8, req.path, "/api/uploads")) {
                self.handlePostUpload(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/dock/exec")) {
                self.handleDockExec(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/launch")) {
                self.handleBrowserLaunch(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/navigate")) {
                self.handleBrowserNavigate(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/stop")) {
                self.handleBrowserStop(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/viewport")) {
                self.handleBrowserViewport(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/tab")) {
                self.handleBrowserTab(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/browser/sessions/inspect")) {
                self.handleBrowserInspect(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/terminal/sessions")) {
                self.handleTerminalSpawn(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/terminal/sessions/resize")) {
                self.handleTerminalResize(conn, req);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/terminal/sessions/control")) {
                self.handleTerminalControl(conn, req);
                return;
            }
            if (std.mem.startsWith(u8, req.path, "/api/delegations/") and std.mem.endsWith(u8, req.path, "/cancel")) {
                const prefix_len = "/api/delegations/".len;
                const suffix_len = "/cancel".len;
                if (req.path.len <= prefix_len + suffix_len) {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                const raw_id = req.path[prefix_len .. req.path.len - suffix_len];
                if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                const decoded_id = urlDecodeAlloc(self.allocator, raw_id) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_request\"}", null);
                    return;
                };
                defer self.allocator.free(decoded_id);
                const rest_actor = restSurfaceActor(req);
                const resp_line = self.control.executeCancelByIdJsonWithActor(decoded_id, rest_actor) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.control.allocator.free(resp_line);
                self.sendControlJsonResponse(conn, resp_line);
                return;
            }

            const body_trim = std.mem.trim(u8, req.body, " \t\r\n");
            const effective_body = if (body_trim.len == 0) "{}" else body_trim;
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, effective_body, .{}) catch {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\",\"message\":\"Request body must be valid JSON.\"}", null);
                return;
            };
            defer parsed.deinit();
            if (parsed.value != .object) {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\",\"message\":\"Request body must be a JSON object.\"}", null);
                return;
            }
            const obj = parsed.value.object;
            if (std.mem.eql(u8, req.path, "/api/workspace/diff/hunk")) {
                self.handlePostWorkspaceDiffHunk(conn, obj);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/checkpoints")) {
                self.handlePostWorkspaceCheckpoint(conn, obj);
                return;
            }
            if (std.mem.eql(u8, req.path, "/api/workspace/checkpoints/restore")) {
                self.handlePostWorkspaceCheckpointRestore(conn, obj);
                return;
            }

            const rest_actor = restSurfaceActor(req);
            const resp_line: []u8 = blk: {
                if (std.mem.eql(u8, req.path, "/api/model") or std.mem.eql(u8, req.path, "/api/config/model")) {
                    break :blk self.control.executeSetModelJson(obj, rest_actor.client_id) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/submit")) {
                    break :blk self.control.executeSubmitJson(obj, "web-rest") catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/cancel")) {
                    if (obj.get("id") != null) {
                        break :blk self.control.executeCancelJsonWithActor(obj, rest_actor) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    break :blk self.control.executeCancelTurnJson(obj, "web-rest") catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/approve")) {
                    break :blk self.control.executeApproveJsonWithActor(obj, rest_actor) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/steer")) {
                    break :blk self.control.executeSteerJsonWithActor(obj, rest_actor) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/done")) {
                    break :blk self.control.executeDoneJsonWithActor(obj, rest_actor) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/wake")) {
                    break :blk self.control.executeWakeControlJsonWithActor(obj, rest_actor) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.eql(u8, req.path, "/api/side-chats")) {
                    break :blk self.control.executeSideChatStartJson(obj) catch {
                        self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                        return;
                    };
                }
                if (std.mem.startsWith(u8, req.path, "/api/side-chats/")) {
                    const tail = req.path["/api/side-chats/".len..];
                    const slash = std.mem.indexOfScalar(u8, tail, '/') orelse {
                        self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                        return;
                    };
                    const raw_id = tail[0..slash];
                    const action = tail[slash + 1 ..];
                    if (raw_id.len == 0 or std.mem.indexOfScalar(u8, action, '/') != null) {
                        self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                        return;
                    }
                    const decoded_id = urlDecodeAlloc(self.allocator, raw_id) catch {
                        self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_request\"}", null);
                        return;
                    };
                    defer self.allocator.free(decoded_id);
                    if (std.mem.eql(u8, action, "message")) {
                        break :blk self.control.executeSideChatMessageJson(decoded_id, obj) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "cancel")) {
                        break :blk self.control.executeSideChatCancelJson(decoded_id) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "escalate")) {
                        break :blk self.control.executeSideChatEscalateJson(decoded_id, obj) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "close")) {
                        break :blk self.control.executeSideChatCloseJson(decoded_id) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "undo-close") or std.mem.eql(u8, action, "undo_close")) {
                        break :blk self.control.executeSideChatUndoCloseJson(decoded_id) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "erase")) {
                        break :blk self.control.executeSideChatEraseJson(decoded_id) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    if (std.mem.eql(u8, action, "promote")) {
                        break :blk self.control.executeSideChatPromoteJson(decoded_id, obj, rest_actor.client_id) catch {
                            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                            return;
                        };
                    }
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                return;
            };
            defer self.control.allocator.free(resp_line);
            self.sendControlJsonResponse(conn, resp_line);
            return;
        }

        if (std.mem.eql(u8, req.method, "DELETE")) {
            if (std.mem.eql(u8, req.path, "/api/terminal/sessions")) {
                self.handleTerminalDelete(conn, req);
                return;
            }
            if (std.mem.startsWith(u8, req.path, "/api/side-chats/")) {
                const raw_id = req.path["/api/side-chats/".len..];
                if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) {
                    self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                    return;
                }
                const decoded_id = urlDecodeAlloc(self.allocator, raw_id) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_request\"}", null);
                    return;
                };
                defer self.allocator.free(decoded_id);
                const resp_line = self.control.executeSideChatEraseJson(decoded_id) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                    return;
                };
                defer self.control.allocator.free(resp_line);
                self.sendControlJsonResponse(conn, resp_line);
                return;
            }
            self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
            return;
        }

        self.sendSimpleJson(conn, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}", null);
    }

    fn resolvePrototypesBaseDir(self: *WebServer) error{OutOfMemory}!?[]u8 {
        var extra_roots: std.ArrayList([]const u8) = .empty;
        defer extra_roots.deinit(self.allocator);
        for (self.dock_workspace_roots) |r| try extra_roots.append(self.allocator, r);
        if (self.control.runner.opts.default_cwd) |cwd| try extra_roots.append(self.allocator, cwd);
        return web_prototypes.resolvePrototypesDir(
            self.allocator,
            self.io,
            self.prototypes_dir,
            self.prototypes_env_dir,
            extra_roots.items,
        );
    }

    fn handleListSkills(self: *WebServer, conn: *ClientConn) void {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = blk: {
            if (self.control.runner.opts.default_cwd) |dcwd| {
                if (dcwd.len > 0) break :blk dcwd;
            }
            if (self.dock_workspace_roots.len > 0 and self.dock_workspace_roots[0].len > 0) {
                break :blk self.dock_workspace_roots[0];
            }
            const len = std.Io.Dir.cwd().realPath(self.io, &cwd_buf) catch {
                self.sendSimpleJson(conn, 200, "OK", "{\"ok\":true,\"skills\":[]}", null);
                return;
            };
            break :blk cwd_buf[0..len];
        };

        var extra_dirs_owned: std.ArrayList([]u8) = .empty;
        defer {
            for (extra_dirs_owned.items) |d| self.allocator.free(d);
            extra_dirs_owned.deinit(self.allocator);
        }
        var extra_dirs: std.ArrayList([]const u8) = .empty;
        defer extra_dirs.deinit(self.allocator);

        var owned_from_env: ?skills_mod.OwnedDiscoverOptions = null;
        defer if (owned_from_env) |o| o.deinit(self.allocator);

        var fallback_simplex_home: ?[]u8 = null;
        defer if (fallback_simplex_home) |sh| self.allocator.free(sh);

        var discover_opts: skills_mod.DiscoverOptions = .{ .cwd = cwd };
        if (self.skills_home_dir == null and self.control.runner.opts.environ_map != null) {
            owned_from_env = skills_mod.OwnedDiscoverOptions.fromPath(
                self.allocator,
                cwd,
                self.control.runner.opts.environ_map.?,
            ) catch {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                return;
            };
            discover_opts = owned_from_env.?.asOptions();
            for (discover_opts.extra_dirs) |d| {
                extra_dirs.append(self.allocator, d) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                    return;
                };
            }
        } else {
            const home_dir: ?[]const u8 = self.skills_home_dir orelse self.browser_home_dir;
            discover_opts.home_dir = home_dir;
            if (home_dir) |h| {
                fallback_simplex_home = std.fs.path.join(self.allocator, &.{ h, ".simplex" }) catch {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                    return;
                };
                discover_opts.simplex_home_dir = fallback_simplex_home;
            }
            if (self.skills_home_dir == null) {
                if (std.c.getenv("SIMPLEX_SKILLS_DIRS")) |raw_extra| {
                    var it = std.mem.splitScalar(u8, std.mem.span(raw_extra), ':');
                    while (it.next()) |piece| {
                        const trimmed = std.mem.trim(u8, piece, " \t\r\n");
                        if (trimmed.len > 0) {
                            extra_dirs.append(self.allocator, trimmed) catch {
                                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                                return;
                            };
                        }
                    }
                }
            }
        }

        for (self.dock_workspace_roots) |root| {
            if (root.len == 0 or std.mem.eql(u8, root, cwd)) continue;
            const root_agents = std.fs.path.join(self.allocator, &.{ root, ".agents", "skills" }) catch continue;
            extra_dirs_owned.append(self.allocator, root_agents) catch {
                self.allocator.free(root_agents);
                continue;
            };
            extra_dirs.append(self.allocator, root_agents) catch continue;

            const root_simplex = std.fs.path.join(self.allocator, &.{ root, ".simplex", "skills" }) catch continue;
            extra_dirs_owned.append(self.allocator, root_simplex) catch {
                self.allocator.free(root_simplex);
                continue;
            };
            extra_dirs.append(self.allocator, root_simplex) catch continue;
        }
        discover_opts.extra_dirs = extra_dirs.items;

        var catalog = skills_mod.discover(self.allocator, self.io, discover_opts) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer catalog.deinit(self.allocator);

        const SkillItemJson = struct {
            name: []const u8,
            description: []const u8,
            scope: []const u8,
        };
        var items: std.ArrayList(SkillItemJson) = .empty;
        defer items.deinit(self.allocator);

        for (catalog.items) |skill| {
            if (!skill.user_invocable) continue;
            items.append(self.allocator, .{
                .name = skill.name,
                .description = skill.description,
                .scope = skill.source.scope().label(),
            }) catch {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                return;
            };
        }

        var json_out: std.Io.Writer.Allocating = .init(self.allocator);
        defer json_out.deinit();
        std.json.Stringify.value(.{
            .ok = true,
            .skills = items.items,
        }, .{}, &json_out.writer) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendSimpleJson(conn, 200, "OK", json_out.written(), null);
    }

    fn handleListPrototypes(self: *WebServer, conn: *ClientConn) void {
        const base_dir = self.resolvePrototypesBaseDir() catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer if (base_dir) |b| self.allocator.free(b);
        const json = web_prototypes.listPrototypesJson(self.allocator, self.io, base_dir) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handleServePrototypeAsset(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const base_dir = self.resolvePrototypesBaseDir() catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer if (base_dir) |b| self.allocator.free(b);
        var result = web_prototypes.readPrototypeAsset(self.allocator, self.io, base_dir, req.path) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer result.deinit(self.allocator);
        switch (result) {
            .forbidden => {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"error\":\"forbidden\"}", null);
                return;
            },
            .not_found => {
                self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                return;
            },
            .too_large => {
                self.sendSimpleJson(conn, 413, "Payload Too Large", "{\"error\":\"too_large\"}", null);
                return;
            },
            .redirect_location => |loc| {
                const extra = std.fmt.allocPrint(self.allocator, "Location: {s}\r\n", .{loc}) catch {
                    self.closeConn(conn);
                    return;
                };
                defer self.allocator.free(extra);
                self.sendPrototypeHttpResponse(conn, 302, "Found", "text/plain; charset=utf-8", "", 0, extra);
                return;
            },
            .file => |f| {
                const is_head = std.mem.eql(u8, req.method, "HEAD");
                if (req.getHeader("If-None-Match")) |inm| {
                    if (etagMatchesIfNoneMatch(inm, &f.etag)) {
                        var extra_buf: [192]u8 = undefined;
                        const extra = std.fmt.bufPrint(&extra_buf, "ETag: {s}\r\nCache-Control: no-cache\r\n", .{f.etag[0..]}) catch {
                            self.closeConn(conn);
                            return;
                        };
                        self.sendPrototypeHttpResponse(conn, 304, "Not Modified", f.content_type, "", 0, extra);
                        return;
                    }
                }
                var extra_buf: [192]u8 = undefined;
                const extra = std.fmt.bufPrint(&extra_buf, "ETag: {s}\r\nCache-Control: no-cache\r\n", .{f.etag[0..]}) catch {
                    self.closeConn(conn);
                    return;
                };
                const body = if (is_head) "" else f.body;
                self.sendPrototypeHttpResponse(conn, 200, "OK", f.content_type, body, f.body.len, extra);
            },
        }
    }

    fn sendPrototypeHttpResponse(
        self: *WebServer,
        conn: *ClientConn,
        status: u16,
        reason: []const u8,
        content_type: []const u8,
        body: []const u8,
        content_length: usize,
        extra_headers: ?[]const u8,
    ) void {
        const keep_alive = conn.current_keep_alive and statusAllowsKeepAlive(status);
        const conn_hdr = if (keep_alive) "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n" else "Connection: close\r\n";
        const extra = extra_headers orelse "";
        var hdr_buf: [1792]u8 = undefined;
        const header = std.fmt.bufPrint(
            &hdr_buf,
            "HTTP/1.1 {d} {s}\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "{s}" ++
                web_prototypes.prototype_security_headers ++
                "{s}\r\n",
            .{ status, reason, content_type, content_length, conn_hdr, extra },
        ) catch {
            self.closeConn(conn);
            return;
        };
        conn.write_buf.ensureUnusedCapacity(self.allocator, header.len + body.len) catch {
            self.closeConn(conn);
            return;
        };
        conn.write_buf.appendSliceAssumeCapacity(header);
        if (body.len > 0) {
            conn.write_buf.appendSliceAssumeCapacity(body);
        }
        if (keep_alive) {
            conn.keep_alive_requests += 1;
            conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .http_write = .{ .mode = .keep_alive } });
        } else {
            conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .http_write = .{ .mode = .close_after } });
        }
        self.flushClientWrite(conn);
    }

    fn handleGetWorkspaceContext(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        var decoded_q: ?[]u8 = null;
        defer if (decoded_q) |q| self.allocator.free(q);
        if (req.queryParam("q")) |raw_q| {
            decoded_q = urlDecodeAlloc(self.allocator, raw_q) catch {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_query\",\"message\":\"Invalid query encoding.\"}", null);
                return;
            };
        }
        var limit_opt: ?usize = null;
        if (req.queryParam("limit")) |raw_lim| {
            if (raw_lim.len > 0) {
                const parsed = std.fmt.parseInt(usize, raw_lim, 10) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"limit must be a positive integer.\"}", null);
                    return;
                };
                if (parsed == 0) {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"limit must be at least 1.\"}", null);
                    return;
                }
                limit_opt = parsed;
            }
        }
        const json = web_workspace.encodeContextJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            decoded_q orelse "",
            limit_opt,
        ) catch |err| switch (err) {
            error.InvalidQuery => {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_query\",\"message\":\"Query must not contain path traversal.\"}", null);
                return;
            },
            else => {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                return;
            },
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handleGetWorkspaceFile(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const raw_path = req.queryParam("path") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_path\",\"message\":\"Query parameter 'path' is required.\"}", null);
            return;
        };
        const decoded_path = urlDecodeAlloc(self.allocator, raw_path) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid path encoding.\"}", null);
            return;
        };
        defer self.allocator.free(decoded_path);

        const resp = web_workspace.encodeFilePreviewJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            decoded_path,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn handleGetWorkspaceDiff(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        var decoded_path: ?[]u8 = null;
        defer if (decoded_path) |p| self.allocator.free(p);
        if (req.queryParam("path")) |raw_path| {
            decoded_path = urlDecodeAlloc(self.allocator, raw_path) catch {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid path encoding.\"}", null);
                return;
            };
        }
        var decoded_base: ?[]u8 = null;
        defer if (decoded_base) |b| self.allocator.free(b);
        if (req.queryParam("base")) |raw_base| {
            decoded_base = urlDecodeAlloc(self.allocator, raw_base) catch {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_ref\",\"message\":\"Invalid base ref encoding.\"}", null);
                return;
            };
        }

        const resp = web_workspace.encodeDiffJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            decoded_path,
            decoded_base,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn handlePostWorkspaceDiffHunk(self: *WebServer, conn: *ClientConn, obj: std.json.ObjectMap) void {
        const action_val = obj.get("action") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_action\",\"message\":\"Field 'action' is required.\"}", null);
            return;
        };
        const path_val = obj.get("path") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_path\",\"message\":\"Field 'path' is required.\"}", null);
            return;
        };
        const patch_val = obj.get("patch") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_patch\",\"message\":\"Field 'patch' is required.\"}", null);
            return;
        };
        if (action_val != .string or path_val != .string or patch_val != .string) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\",\"message\":\"Fields action, path, and patch must be strings.\"}", null);
            return;
        }

        const resp = web_workspace.applyDiffHunkJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            action_val.string,
            path_val.string,
            patch_val.string,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn handleGetWorkspaceCheckpoints(self: *WebServer, conn: *ClientConn) void {
        const resp = web_workspace.encodeCheckpointsJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn handlePostWorkspaceCheckpoint(self: *WebServer, conn: *ClientConn, obj: std.json.ObjectMap) void {
        var label_opt: ?[]const u8 = null;
        if (obj.get("label")) |lv| {
            if (lv == .string) label_opt = lv.string;
        }
        const resp = web_workspace.createCheckpointJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            label_opt,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn handlePostWorkspaceCheckpointRestore(self: *WebServer, conn: *ClientConn, obj: std.json.ObjectMap) void {
        const ref_val = obj.get("ref") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_ref\",\"message\":\"Field 'ref' is required.\"}", null);
            return;
        };
        if (ref_val != .string) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_ref\",\"message\":\"Field 'ref' must be a string.\"}", null);
            return;
        }
        var confirm_dirty = false;
        if (obj.get("confirm_dirty")) |cv| {
            if (cv == .bool) confirm_dirty = cv.bool;
        }
        const resp = web_workspace.restoreCheckpointJson(
            self.allocator,
            self.io,
            self.control.assistantRunner(),
            ref_val.string,
            confirm_dirty,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp.body);
        self.sendSimpleJson(conn, resp.status, resp.status_text, resp.body, null);
    }

    fn decodeOptionalQueryParam(self: *WebServer, req: *const HttpRequest, name: []const u8) !?[]u8 {
        const raw = req.queryParam(name) orelse return null;
        return try urlDecodeAlloc(self.allocator, raw);
    }

    fn sendDockResponse(self: *WebServer, conn: *ClientConn, resp: web_dock.DockResponse) void {
        defer resp.deinit(self.allocator);
        self.sendSimpleJson(conn, resp.status, resp.reason, resp.body, null);
    }

    fn handleDockFile(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const decoded_path = self.decodeOptionalQueryParam(req, "path") catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid URL encoding in path.\"}", null);
            return;
        };
        defer if (decoded_path) |p| self.allocator.free(p);

        const decoded_root = self.decodeOptionalQueryParam(req, "root") catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid URL encoding in root.\"}", null);
            return;
        };
        defer if (decoded_root) |r| self.allocator.free(r);

        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const resp = web_dock.handleGetFile(self.allocator, self.io, &ctx, decoded_path, decoded_root) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendDockResponse(conn, resp);
    }

    fn handleDockFiles(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const decoded_q = self.decodeOptionalQueryParam(req, "q") catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_query\",\"message\":\"Invalid URL encoding in q.\"}", null);
            return;
        };
        defer if (decoded_q) |q| self.allocator.free(q);

        const decoded_root = self.decodeOptionalQueryParam(req, "root") catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid URL encoding in root.\"}", null);
            return;
        };
        defer if (decoded_root) |r| self.allocator.free(r);

        var limit_opt: ?usize = null;
        if (req.queryParam("limit")) |raw_limit| {
            if (raw_limit.len > 0) {
                limit_opt = std.fmt.parseInt(usize, raw_limit, 10) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"Query parameter 'limit' must be a positive integer.\"}", null);
                    return;
                };
            }
        }

        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const resp = web_dock.handleListFiles(self.allocator, self.io, &ctx, decoded_q, decoded_root, limit_opt) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendDockResponse(conn, resp);
    }

    fn handleDockDiff(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const decoded_root = self.decodeOptionalQueryParam(req, "root") catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_path\",\"message\":\"Invalid URL encoding in root.\"}", null);
            return;
        };
        defer if (decoded_root) |r| self.allocator.free(r);

        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const resp = web_dock.handleGetDiff(self.allocator, self.io, &ctx, decoded_root) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendDockResponse(conn, resp);
    }

    fn handleDockProcesses(self: *WebServer, conn: *ClientConn, _: *const HttpRequest) void {
        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const resp = web_dock.handleGetProcesses(self.allocator, self.control, &ctx) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendDockResponse(conn, resp);
    }

    fn handleDockExec(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const resp = web_dock.handlePostExec(self.allocator, self.io, &ctx, req.body) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        self.sendDockResponse(conn, resp);
    }

    fn handleGetTranscript(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        var decoded_before: ?[]u8 = null;
        defer if (decoded_before) |b| self.allocator.free(b);
        if (req.queryParam("before")) |raw_before| {
            if (raw_before.len > 0) {
                decoded_before = urlDecodeAlloc(self.allocator, raw_before) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_cursor\",\"message\":\"Invalid 'before' cursor encoding.\"}", null);
                    return;
                };
            }
        }

        var limit_opt: ?usize = null;
        if (req.queryParam("limit")) |raw_limit| {
            if (raw_limit.len > 0) {
                const parsed_limit = std.fmt.parseInt(usize, raw_limit, 10) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"Query parameter 'limit' must be a positive integer.\"}", null);
                    return;
                };
                if (parsed_limit == 0) {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_limit\",\"message\":\"Query parameter 'limit' must be at least 1.\"}", null);
                    return;
                }
                limit_opt = parsed_limit;
            }
        }

        const json = self.control.surfaceHub().encodeTranscriptPageJson(self.allocator, decoded_before, limit_opt) catch |err| switch (err) {
            error.InvalidCursor => {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_cursor\",\"message\":\"Invalid 'before' cursor.\"}", null);
                return;
            },
            error.OutOfMemory => {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                return;
            },
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handlePostUpload(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        if (req.body.len > max_upload_body_bytes) {
            self.sendSimpleJson(conn, 413, "Payload Too Large", "{\"error\":\"payload_too_large\"}", null);
            return;
        }

        const assistant_dir = self.control.surfaceHub().assistantDirPath();
        if (assistant_dir.len == 0) {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        }

        const sniffed_image = image_mod.Format.sniff(req.body);
        const is_image = sniffed_image != null;

        const raw_ct = req.getHeader("Content-Type") orelse "";
        const sanitized_ct = sanitizeMimeHeader(raw_ct);

        const raw_filename_hdr = req.getHeader("X-Filename");
        var decoded_filename_opt: ?[]u8 = null;
        defer if (decoded_filename_opt) |buf| self.allocator.free(buf);

        if (raw_filename_hdr) |hdr_val| {
            const trimmed_hdr = std.mem.trim(u8, hdr_val, " \t");
            if (trimmed_hdr.len > 0) {
                if (daemon_hub.containsUnsafeFilenameSequence(trimmed_hdr)) {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_filename\"}", null);
                    return;
                }
                const decoded = urlDecodeAlloc(self.allocator, trimmed_hdr) catch {
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_filename\"}", null);
                    return;
                };
                if (daemon_hub.containsUnsafeFilenameSequence(decoded)) {
                    self.allocator.free(decoded);
                    self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_filename\"}", null);
                    return;
                }
                decoded_filename_opt = decoded;
            }
        }

        const effective_mime: []const u8 = if (sniffed_image) |fmt|
            fmt.mimeType()
        else if (sanitized_ct) |ct|
            ct
        else if (decoded_filename_opt) |name|
            inferMimeFromFilename(name)
        else
            "application/octet-stream";

        const fallback_ext = inferExtensionFromMime(effective_mime);
        const sanitized_name = daemon_hub.sanitizeUploadFilename(
            self.allocator,
            decoded_filename_opt orelse "",
            fallback_ext,
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(sanitized_name);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(req.body, &digest, .{});
        var rand_bytes: [4]u8 = undefined;
        self.io.randomSecure(&rand_bytes) catch self.io.random(&rand_bytes);
        var id_raw: [12]u8 = undefined;
        @memcpy(id_raw[0..8], digest[0..8]);
        @memcpy(id_raw[8..12], &rand_bytes);
        const id_hex = std.fmt.bytesToHex(id_raw, .lower);
        const id: []const u8 = id_hex[0..];

        var parent_dir = std.Io.Dir.openDirAbsolute(self.io, assistant_dir, .{}) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"storage_error\"}", null);
            return;
        };
        defer parent_dir.close(self.io);
        var uploads_dir = parent_dir.createDirPathOpen(self.io, daemon_hub.uploads_dir_name, .{
            .permissions = .fromMode(0o700),
        }) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"storage_error\"}", null);
            return;
        };
        uploads_dir.close(self.io);

        const uploads_dir_path = std.fs.path.join(self.allocator, &.{ assistant_dir, daemon_hub.uploads_dir_name }) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(uploads_dir_path);

        const disk_name = std.fmt.allocPrint(self.allocator, "{s}-{s}", .{ id, sanitized_name }) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(disk_name);

        const full_path = std.fs.path.join(self.allocator, &.{ uploads_dir_path, disk_name }) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(full_path);

        writeFileAbsoluteOwnerOnly(self.io, full_path, req.body) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"storage_error\"}", null);
            return;
        };

        const url = std.fmt.allocPrint(self.allocator, "/api/uploads/{s}", .{id}) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(url);

        const resp_json = stdio_rpc.encodeJson(self.allocator, .{
            .id = id,
            .name = sanitized_name,
            .mime = effective_mime,
            .size = @as(u64, req.body.len),
            .path = full_path,
            .url = url,
            .is_image = is_image,
        }) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(resp_json);
        self.sendSimpleJson(conn, 200, "OK", resp_json, null);
    }

    fn handleGetUpload(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const raw_id = req.path["/api/uploads/".len..];
        if (!daemon_hub.isValidUploadId(raw_id)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_upload_id\"}", null);
            return;
        }

        const assistant_dir = self.control.surfaceHub().assistantDirPath();
        const resolved_opt = daemon_hub.resolveUploadById(self.allocator, self.io, assistant_dir, raw_id) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const resolved = resolved_opt orelse {
            self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
            return;
        };
        defer resolved.deinit(self.allocator);

        const bytes = readFileAbsoluteAlloc(self.allocator, self.io, resolved.path, max_upload_body_bytes) catch |err| switch (err) {
            error.FileNotFound => {
                self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"not_found\"}", null);
                return;
            },
            else => {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                return;
            },
        };
        defer self.allocator.free(bytes);

        const sniffed = image_mod.Format.sniff(bytes);
        const content_type: []const u8 = if (sniffed) |fmt|
            fmt.mimeType()
        else
            safeDownloadMimeForFilename(resolved.name);
        const disposition: []const u8 = if (sniffed != null) "inline" else "attachment";

        var disp_buf: [256]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &disp_buf,
            "Content-Disposition: {s}; filename=\"{s}\"\r\n",
            .{ disposition, resolved.name },
        ) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };

        const body = if (std.mem.eql(u8, req.method, "HEAD")) "" else bytes;
        self.sendHttpResponse(conn, 200, "OK", content_type, body, bytes.len, extra, true);
    }

    fn sendControlJsonResponse(self: *WebServer, conn: *ClientConn, resp_line: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, resp_line, "\r\n");
        var status: u16 = 200;
        var reason: []const u8 = "OK";

        if (std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                const ok = if (obj.get("ok")) |v| (v == .bool and v.bool) else true;
                if (!ok) {
                    const err_code = if (obj.get("error")) |v| (if (v == .string) v.string else "") else "";
                    if (std.mem.eql(u8, err_code, "not_found")) {
                        status = 404;
                        reason = "Not Found";
                    } else if (std.mem.eql(u8, err_code, "gone")) {
                        status = 410;
                        reason = "Gone";
                    } else if (std.mem.eql(u8, err_code, "pool_full")) {
                        status = 429;
                        reason = "Too Many Requests";
                    } else if (std.mem.eql(u8, err_code, "stale_revision") or
                        std.mem.eql(u8, err_code, "side_chat_busy") or
                        std.mem.eql(u8, err_code, "side_chat_frozen") or
                        std.mem.eql(u8, err_code, "side_chat_closed") or
                        std.mem.eql(u8, err_code, "side_chat_not_closed") or
                        std.mem.eql(u8, err_code, "no_pending_decision") or
                        std.mem.eql(u8, err_code, "already_closed") or
                        std.mem.eql(u8, err_code, "not_ready") or
                        std.mem.eql(u8, err_code, "already_delivered") or
                        std.mem.eql(u8, err_code, "turn_busy") or
                        std.mem.eql(u8, err_code, "lineage_cap"))
                    {
                        status = 409;
                        reason = "Conflict";
                    } else if (std.mem.eql(u8, err_code, "read_only") or std.mem.eql(u8, err_code, "not_user_facing")) {
                        status = 403;
                        reason = "Forbidden";
                    } else {
                        status = 400;
                        reason = "Bad Request";
                    }
                }
            }
        } else |_| {}

        self.sendSimpleJson(conn, status, reason, trimmed, null);
    }

    fn encodeApiStatusJson(self: *WebServer) Allocator.Error![]u8 {
        const hub_status = try self.control.surfaceHub().statusSnapshot(self.allocator);
        defer hub_status.deinit(self.allocator);
        const work_raw = try self.control.encodeWorkJson(self.allocator);
        defer self.allocator.free(work_raw);
        const web_url = try self.control.webUrlAlloc(self.allocator);
        defer if (web_url) |u| self.allocator.free(u);

        return stdio_rpc.encodeJson(self.allocator, .{
            .ok = true,
            .daemon = .{
                .pid = hub_status.pid,
                .epoch = hub_status.epoch,
                .scheduler_owner = self.control.assistantRunner().isSchedulerOwner(),
                .assistant_dir = hub_status.assistant_dir,
                .web_url = web_url,
            },
            .hub = .{
                .model = hub_status.model,
                .effort = hub_status.effort,
                .seq = hub_status.seq,
                .turn_busy = hub_status.turn_busy,
                .turn_phase = hub_status.turn_phase,
                .subscribers = hub_status.subscribers,
            },
            .work = stdio_rpc.RawJson{ .raw = work_raw },
        });
    }

    fn encodeDelegationDetailJson(
        self: *WebServer,
        id_or_handle: []const u8,
        before_opt: ?usize,
        limit_opt: ?usize,
    ) Allocator.Error!?[]u8 {
        const runner = self.control.assistantRunner();
        const tr = (try runner.store.snapshotTranscript(id_or_handle)) orelse return null;
        defer tr.deinit(runner.allocator);

        var proj = try runner.store.workProjection();
        defer proj.deinit();
        const entry = proj.find(tr.id);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const EventView = struct {
            event_index: usize,
            kind: []const u8,
            timestamp_ms: i64,
            rev: u64,
            actor: ?[]const u8 = null,
            text: []const u8,
        };

        const effective_limit: usize = if (limit_opt) |l|
            @max(@as(usize, 1), @min(l, max_delegation_events))
        else
            max_delegation_events;
        var end_idx: usize = tr.events.len;
        if (before_opt) |before_event_idx| {
            end_idx = 0;
            while (end_idx < tr.events.len and tr.events[end_idx].event_index < before_event_idx) : (end_idx += 1) {}
        }
        const start_idx = end_idx -| effective_limit;
        const visible_events = tr.events[start_idx..end_idx];
        const has_more = start_idx > 0;
        const oldest_cursor: ?usize = if (visible_events.len > 0) visible_events[0].event_index else null;
        const event_views = try aa.alloc(EventView, visible_events.len);
        var last_error_text: ?[]const u8 = null;
        for (visible_events, 0..) |ev, i| {
            const clean_text = try store_mod.sanitizePublicText(aa, ev.text);
            event_views[i] = .{
                .event_index = ev.event_index,
                .kind = @tagName(ev.kind),
                .timestamp_ms = ev.timestamp_ms,
                .rev = ev.rev,
                .actor = if (ev.actor) |actor| @tagName(actor) else null,
                .text = clean_text,
            };
            if (ev.kind == .failed and clean_text.len > 0) {
                last_error_text = clean_text;
            }
        }

        const handle = try std.fmt.allocPrint(aa, "#{d}", .{tr.numeric_id});
        const clean_title = try store_mod.sanitizePublicText(aa, tr.title);
        const clean_goal = try store_mod.sanitizePublicText(aa, tr.goal);
        const clean_outcome = try store_mod.sanitizePublicText(aa, tr.outcome);
        const clean_blocker = try store_mod.sanitizePublicText(aa, tr.blocker_text);
        const clean_next_action = try store_mod.sanitizePublicText(aa, tr.next_action);
        const clean_waiting = try store_mod.sanitizePublicText(aa, tr.waiting_reason);
        const clean_progress = try store_mod.sanitizePublicText(aa, tr.last_progress);
        const clean_cwd: ?[]const u8 = if (tr.cwd) |c| try store_mod.sanitizePublicText(aa, c) else null;
        const clean_repo: ?[]const u8 = if (tr.repo_root) |r| try store_mod.sanitizePublicText(aa, r) else null;
        const clean_branch: ?[]const u8 = if (tr.branch_name.len > 0) try store_mod.sanitizePublicText(aa, tr.branch_name) else null;
        const clean_worktree: ?[]const u8 = if (tr.worktree_path.len > 0) try store_mod.sanitizePublicText(aa, tr.worktree_path) else null;
        const raw_target_root: []const u8 = if (entry) |e|
            (if (e.target_root.len > 0) e.target_root else (tr.repo_root orelse tr.cwd orelse ""))
        else
            (tr.repo_root orelse tr.cwd orelse "");
        const space_slug = try self.control.resolveSpaceSlugForTarget(aa, raw_target_root, proj);
        const is_cancelled = if (entry) |e|
            e.canceled or (tr.state == .failed and std.mem.eql(u8, tr.outcome, "Cancelled."))
        else
            (tr.state == .failed and std.mem.eql(u8, tr.outcome, "Cancelled."));
        const outcome_kind: ?[]const u8 = if (is_cancelled)
            "cancelled"
        else if (tr.state == .failed)
            "failed"
        else
            null;

        const place: ?[]const u8 = if (entry) |e|
            (if (e.target_root.len > 0) try store_mod.sanitizePublicText(aa, e.target_root) else clean_repo orelse clean_cwd)
        else
            clean_repo orelse clean_cwd;

        const err_text: ?[]const u8 = if (tr.state == .failed and !is_cancelled)
            (if (clean_outcome.len > 0) clean_outcome else last_error_text)
        else
            null;

        const has_question = clean_blocker.len > 0 or tr.question_choices.len > 0 or (entry != null and entry.?.obligation != null);
        const obligation_name: ?[]const u8 = if (entry) |e|
            (if (e.obligation) |ob| @tagName(ob) else null)
        else
            null;

        const choices = try aa.alloc([]const u8, tr.question_choices.len);
        for (tr.question_choices, 0..) |ch, i| {
            choices[i] = try store_mod.sanitizePublicText(aa, ch);
        }

        const guard_decision_seq: usize = if (entry) |e| e.guard.decision_seq else 0;
        const guard_disposition_seq: usize = if (entry) |e| e.guard.disposition_seq else 0;
        const actions: store_mod.WorkActions = if (entry) |e| e.actions else .{};

        return try stdio_rpc.encodeJson(self.allocator, .{
            .id = tr.id,
            .numeric_id = tr.numeric_id,
            .handle = handle,
            .parent_id = tr.parent_id,
            .lineage_root_id = tr.lineage_root_id,
            .title = clean_title,
            .goal = clean_goal,
            .state = @tagName(tr.state),
            .space_slug = space_slug,
            .cancelled = is_cancelled,
            .is_cancelled = is_cancelled,
            .outcome_kind = outcome_kind,
            .place = place,
            .cwd = clean_cwd,
            .repo_root = clean_repo,
            .branch = clean_branch,
            .worktree_path = clean_worktree,
            .isolation = @tagName(tr.isolation),
            .location = @tagName(tr.location),
            .model_name = tr.model_name,
            .reasoning_effort = tr.reasoning_effort,
            .next_action = clean_next_action,
            .waiting_reason = clean_waiting,
            .last_progress = clean_progress,
            .outcome = clean_outcome,
            .@"error" = err_text,
            .question = if (has_question) .{
                .prompt = clean_blocker,
                .choices = choices,
                .obligation = obligation_name,
            } else null,
            .guard = .{
                .rev = tr.rev,
                .decision_seq = guard_decision_seq,
                .disposition_seq = guard_disposition_seq,
                .state = @tagName(tr.state),
            },
            .actions = .{
                .run_now = actions.run_now,
                .snooze = actions.snooze,
                .cancel = actions.cancel,
                .drop = actions.drop,
                .answer = actions.answer,
                .steer = actions.steer,
                .handle = actions.handle,
            },
            .timestamps = .{
                .created_at_ms = if (entry) |e| e.created_at_ms else 0,
                .opened_ms = if (entry) |e| e.opened_ms else 0,
                .started_at_ms = tr.started_at_ms,
                .last_contact_ms = tr.last_contact_ms,
                .seen_at_ms = tr.seen_at_ms,
            },
            .total_events = tr.events.len,
            .has_more = has_more,
            .oldest_cursor = oldest_cursor,
            .events = event_views,
        });
    }

    fn browserBridgeConfig(self: *const WebServer) browser_bridge.Config {
        return .{
            .bin_override = self.agent_browser_bin,
            .profiles_dir_override = self.browser_profiles_dir,
            .home_dir = self.browser_home_dir,
            .env_bin = self.browser_env_bin,
            .allowed_loopback_ports = self.browser_allowed_loopback_ports,
        };
    }

    fn ensureBrowserWorkersStarted(self: *WebServer) bool {
        if (self.browser_workers_started) return true;
        var spawned: usize = 0;
        for (&self.browser_workers) |*slot| {
            slot.* = std.Thread.spawn(.{}, browserWorkerLoop, .{self}) catch null;
            if (slot.* != null) spawned += 1;
        }
        if (spawned > 0) {
            self.browser_workers_started = true;
            return true;
        }
        return false;
    }

    fn browserPipelineFullLocked(self: *const WebServer) bool {
        if (self.browser_jobs.items.len >= max_pending_browser_jobs) return true;
        return self.browser_jobs.items.len + self.browser_jobs_executing + self.browser_done.len >= max_browser_done_queue;
    }

    fn enqueueBrowserJob(self: *WebServer, conn: *ClientConn, job: BrowserJob) bool {
        const wait_kind: BrowserWaitKind = switch (job) {
            .ws_upgrade => .ws_upgrade,
            else => .http_request,
        };
        if (!self.ensureBrowserWorkersStarted()) {
            var owned = job;
            owned.deinit(self.allocator);
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"browser_worker_unavailable\"}", null);
            return false;
        }
        self.browser_work_mutex.lockUncancelable(self.io);
        if (self.browserPipelineFullLocked()) {
            self.browser_work_mutex.unlock(self.io);
            var owned = job;
            owned.deinit(self.allocator);
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"browser_busy\"}", null);
            return false;
        }
        self.browser_jobs.append(self.allocator, job) catch {
            self.browser_work_mutex.unlock(self.io);
            var owned = job;
            owned.deinit(self.allocator);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return false;
        };
        self.browser_work_mutex.unlock(self.io);
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .browser_wait = wait_kind });
        conn.last_activity_ms = self.nowMs();
        self.browser_work_wake.notify();
        return true;
    }

    fn browserWorkerLoop(self: *WebServer) void {
        while (!self.stopping.load(.acquire)) {
            var job_opt: ?BrowserJob = null;
            self.browser_work_mutex.lockUncancelable(self.io);
            if (self.browser_jobs.items.len > 0) {
                job_opt = self.browser_jobs.orderedRemove(0);
                self.browser_jobs_executing += 1;
                if (self.browser_jobs.items.len == 0 and !self.stopping.load(.acquire)) {
                    self.browser_work_wake.drain();
                }
            } else if (!self.stopping.load(.acquire)) {
                self.browser_work_wake.drain();
            }
            self.browser_work_mutex.unlock(self.io);

            if (job_opt) |*job| {
                defer job.deinit(self.allocator);
                const completion = self.executeBrowserJob(job.*);
                self.browser_work_mutex.lockUncancelable(self.io);
                if (self.browser_jobs_executing > 0) self.browser_jobs_executing -= 1;
                if (self.stopping.load(.acquire)) {
                    if (completion == .list_http) {
                        self.browser_list_coalescer = .idle;
                    }
                    self.browser_work_mutex.unlock(self.io);
                    var owned = completion;
                    owned.deinit(self.allocator);
                    break;
                }
                if (!self.browser_done.push(completion)) {
                    if (completion == .list_http) {
                        self.browser_list_coalescer = .idle;
                    }
                    self.browser_work_mutex.unlock(self.io);
                    var owned = completion;
                    owned.deinit(self.allocator);
                    self.wake.notify();
                    continue;
                }
                self.browser_work_mutex.unlock(self.io);
                self.wake.notify();
                continue;
            }

            if (self.browser_work_wake.readFd()) |wfd| {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = wfd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                _ = std.posix.poll(&pfd, 100) catch 0;
            } else {
                self.io.sleep(.fromMilliseconds(20), .awake) catch {};
            }
        }
    }

    fn executeBrowserJob(self: *WebServer, job: BrowserJob) BrowserCompletion {
        const cfg = self.browserBridgeConfig();
        switch (job) {
            .list_sessions => {
                const res = browser_bridge.listSessionsStatus(self.allocator, self.io, cfg) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .list_http = .{ .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .list_http = .{ .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .launch => |j| {
                const res = browser_bridge.launchSession(self.allocator, self.io, cfg, j.session, j.profile, j.url) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .navigate => |j| {
                const res = browser_bridge.navigateSession(self.allocator, self.io, cfg, j.session, j.action, j.url) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .stop => |j| {
                const res = browser_bridge.stopSession(self.allocator, self.io, cfg, j.session) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .viewport => |j| {
                const res = browser_bridge.setViewport(self.allocator, self.io, cfg, j.session, j.width, j.height, j.scale) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .tab => |j| {
                const res = browser_bridge.tabAction(self.allocator, self.io, cfg, j.session, j.action, j.tab_id, j.url) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .inspect => |j| {
                const res = browser_bridge.inspectElementAtPoint(self.allocator, self.io, cfg, j.session, j.x, j.y) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal_error\"}") catch &.{};
                    return .{ .http = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .http = .{ .conn_id = j.conn_id, .status = res.status, .reason = res.reason, .body = res.body } };
            },
            .ws_upgrade => |j| {
                var target = browser_bridge.resolveStreamPort(self.allocator, self.io, cfg, j.session) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"internal_error\"}") catch &.{};
                    return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                defer target.deinit(self.allocator);

                const stream_port: u16 = switch (target) {
                    .ready => |p| p,
                    .invalid_session => {
                        const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"invalid_session\"}") catch &.{};
                        return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 400, .reason = "Bad Request", .body = body } };
                    },
                    .not_installed => {
                        const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"agent_browser_not_installed\"}") catch &.{};
                        return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 503, .reason = "Service Unavailable", .body = body } };
                    },
                    .session_not_running => {
                        const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"session_not_running\"}") catch &.{};
                        return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 404, .reason = "Not Found", .body = body } };
                    },
                    .stream_unavailable => {
                        const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"stream_unavailable\"}") catch &.{};
                        return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 502, .reason = "Bad Gateway", .body = body } };
                    },
                };

                var upstream = browser_bridge.connectLoopbackWs(self.allocator, self.io, stream_port, j.pacing, j.max_fps) catch {
                    const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"upstream_stream_failed\"}") catch &.{};
                    return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 502, .reason = "Bad Gateway", .body = body } };
                };
                const key_copy = self.allocator.dupe(u8, j.ws_key) catch {
                    upstream.deinit(self.allocator);
                    const body: []u8 = self.allocator.dupe(u8, "{\"error\":\"internal_error\"}") catch &.{};
                    return .{ .ws_err = .{ .conn_id = j.conn_id, .status = 500, .reason = "Internal Server Error", .body = body } };
                };
                return .{ .ws_ready = .{
                    .conn_id = j.conn_id,
                    .ws_key = key_copy,
                    .consumed = j.consumed,
                    .upstream = upstream,
                } };
            },
        }
    }

    fn findConnById(self: *WebServer, conn_id: u64) ?*ClientConn {
        for (self.conns.items) |c| {
            if (!c.isClosed() and c.id == conn_id) return c;
        }
        return null;
    }

    fn drainBrowserCompletions(self: *WebServer, now: i64) void {
        var ready_batch: BrowserDoneBatch = .{};
        defer ready_batch.deinit(self.allocator);

        self.browser_work_mutex.lockUncancelable(self.io);
        ready_batch = self.browser_done;
        self.browser_done.clear();
        self.browser_work_mutex.unlock(self.io);

        for (ready_batch.slice()) |*comp| {
            switch (comp.*) {
                .http => |c| {
                    if (self.findConnById(c.conn_id)) |conn| {
                        if (conn.state == .browser_wait) {
                            self.sendSimpleJson(conn, c.status, c.reason, c.body, null);
                            while (conn.state == .http_read and conn.read_buf.items.len > 0) {
                                if (!self.tryProcessHttp(conn, now)) break;
                            }
                        }
                    }
                },
                .list_http => |c| {
                    self.browser_work_mutex.lockUncancelable(self.io);
                    const waiters = self.browser_list_coalescer.takeWaiters();
                    self.browser_work_mutex.unlock(self.io);

                    for (waiters.slice()) |cid| {
                        if (self.findConnById(cid)) |conn| {
                            if (conn.state == .browser_wait) {
                                self.sendSimpleJson(conn, c.status, c.reason, c.body, null);
                                while (conn.state == .http_read and conn.read_buf.items.len > 0) {
                                    if (!self.tryProcessHttp(conn, now)) break;
                                }
                            }
                        }
                    }
                },
                .ws_err => |c| {
                    if (self.findConnById(c.conn_id)) |conn| {
                        if (conn.state == .browser_wait) {
                            self.sendSimpleJson(conn, c.status, c.reason, c.body, null);
                        }
                    }
                },
                .ws_ready => |*c| {
                    const conn = self.findConnById(c.conn_id) orelse continue;
                    if (conn.state != .browser_wait) continue;
                    if (self.countActiveBrowserProxies() >= max_browser_ws_proxies) {
                        self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"error\":\"too_many_browser_streams\"}", null);
                        continue;
                    }
                    self.completeBrowserWsUpgrade(conn, c.ws_key, c.consumed, &c.upstream, now);
                },
            }
        }
    }

    fn completeBrowserWsUpgrade(
        self: *WebServer,
        conn: *ClientConn,
        key_trim: []const u8,
        consumed: usize,
        upstream: *browser_bridge.UpstreamWsConn,
        now: i64,
    ) void {
        setNonBlocking(upstream.fd);
        setCloseOnExec(upstream.fd);
        disableSigpipe(upstream.fd);
        setTcpNoDelay(upstream.fd);

        var accept_buf: [28]u8 = undefined;
        computeWsAcceptKey(key_trim, &accept_buf);

        var resp_buf: [512]u8 = undefined;
        const resp = std.fmt.bufPrint(
            &resp_buf,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                security_headers ++
                "\r\n",
            .{accept_buf[0..]},
        ) catch {
            self.closeConn(conn);
            return;
        };

        conn.write_buf.appendSlice(self.allocator, resp) catch {
            self.closeConn(conn);
            return;
        };
        if (upstream.trailing.len > 0) {
            conn.write_buf.appendSlice(self.allocator, upstream.trailing) catch {
                self.closeConn(conn);
                return;
            };
        }

        var proxy_write_buf: std.ArrayList(u8) = .empty;
        if (consumed < conn.read_buf.items.len) {
            proxy_write_buf.appendSlice(self.allocator, conn.read_buf.items[consumed..]) catch {
                proxy_write_buf.deinit(self.allocator);
                self.closeConn(conn);
                return;
            };
        }
        conn.read_buf.clearRetainingCapacity();

        const proxy_fd = upstream.fd;
        upstream.fd = -1;
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .ws_proxy = .{
            .proxy_fd = proxy_fd,
            .proxy_write_buf = proxy_write_buf,
            .last_client_activity_ms = now,
        } });
        conn.last_activity_ms = now;
        self.flushClientWrite(conn);
        if (conn.state == .ws_proxy and conn.hasPendingProxyWrite()) {
            self.flushProxyWrite(conn);
        }
        if (conn.state == .ws_proxy) {
            self.handleProxyReadable(conn, now);
        }
    }

    fn handleBrowserListSessions(self: *WebServer, conn: *ClientConn) void {
        if (!self.ensureBrowserWorkersStarted()) {
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"browser_worker_unavailable\"}", null);
            return;
        }
        self.browser_work_mutex.lockUncancelable(self.io);
        const need_spawn_job = self.browser_list_coalescer == .idle;
        if (need_spawn_job and self.browserPipelineFullLocked()) {
            self.browser_work_mutex.unlock(self.io);
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"browser_busy\"}", null);
            return;
        }
        if (need_spawn_job) {
            self.browser_jobs.ensureUnusedCapacity(self.allocator, 1) catch {
                self.browser_work_mutex.unlock(self.io);
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                return;
            };
        }
        const spawned_waiter = self.browser_list_coalescer.enqueueWaiter(conn.id) catch {
            self.browser_work_mutex.unlock(self.io);
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"browser_busy\"}", null);
            return;
        };
        if (spawned_waiter) {
            self.browser_jobs.appendAssumeCapacity(.list_sessions);
        }
        self.browser_work_mutex.unlock(self.io);
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .browser_wait = .http_request });
        conn.last_activity_ms = self.nowMs();
        if (spawned_waiter) self.browser_work_wake.notify();
    }

    fn handleBrowserLaunch(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, if (req.body.len == 0) "{}" else req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const session_opt: ?[]u8 = if (obj.get("session")) |v| (if (v == .string) self.allocator.dupe(u8, v.string) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        } else null) else null;
        errdefer if (session_opt) |s| self.allocator.free(s);
        const profile_opt: ?[]u8 = if (obj.get("profile")) |v| (if (v == .string) self.allocator.dupe(u8, v.string) catch {
            if (session_opt) |s| self.allocator.free(s);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        } else null) else null;
        const url_opt: ?[]u8 = if (obj.get("url")) |v| (if (v == .string) self.allocator.dupe(u8, v.string) catch {
            if (session_opt) |s| self.allocator.free(s);
            if (profile_opt) |p| self.allocator.free(p);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        } else null) else null;

        _ = self.enqueueBrowserJob(conn, .{ .launch = .{
            .conn_id = conn.id,
            .session = session_opt,
            .profile = profile_opt,
            .url = url_opt,
        } });
    }

    fn handleBrowserNavigate(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const raw_session: []const u8 = if (obj.get("session")) |v| (if (v == .string) v.string else "") else "";
        const raw_action: []const u8 = if (obj.get("action")) |v| (if (v == .string) v.string else "") else "";
        const raw_url: ?[]const u8 = if (obj.get("url")) |v| (if (v == .string) v.string else null) else null;

        const session_copy = self.allocator.dupe(u8, raw_session) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const action_copy = self.allocator.dupe(u8, raw_action) catch {
            self.allocator.free(session_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const url_copy: ?[]u8 = if (raw_url) |u| (self.allocator.dupe(u8, u) catch {
            self.allocator.free(session_copy);
            self.allocator.free(action_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        }) else null;

        _ = self.enqueueBrowserJob(conn, .{ .navigate = .{
            .conn_id = conn.id,
            .session = session_copy,
            .action = action_copy,
            .url = url_copy,
        } });
    }

    fn handleBrowserStop(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const raw_session: []const u8 = if (obj.get("session")) |v| (if (v == .string) v.string else "") else "";
        const session_copy = self.allocator.dupe(u8, raw_session) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        _ = self.enqueueBrowserJob(conn, .{ .stop = .{
            .conn_id = conn.id,
            .session = session_copy,
        } });
    }

    fn jsonIntField(obj: std.json.ObjectMap, key: []const u8, fallback: i64) i64 {
        const val = obj.get(key) orelse return fallback;
        return switch (val) {
            .integer => |n| n,
            .float => |f| if (std.math.isFinite(f)) @intFromFloat(@round(f)) else fallback,
            else => fallback,
        };
    }

    fn handleBrowserViewport(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const raw_session: []const u8 = if (obj.get("session")) |v| (if (v == .string) v.string else "") else "";
        const width = jsonIntField(obj, "width", 1280);
        const height = jsonIntField(obj, "height", 720);
        const scale = jsonIntField(obj, "scale", 1);

        const session_copy = self.allocator.dupe(u8, raw_session) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        _ = self.enqueueBrowserJob(conn, .{ .viewport = .{
            .conn_id = conn.id,
            .session = session_copy,
            .width = width,
            .height = height,
            .scale = scale,
        } });
    }

    fn handleBrowserTab(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const raw_session: []const u8 = if (obj.get("session")) |v| (if (v == .string) v.string else "") else "";
        const raw_action: []const u8 = if (obj.get("action")) |v| (if (v == .string) v.string else "list") else "list";
        const raw_tab_id: ?[]const u8 = if (obj.get("tabId")) |v| (if (v == .string) v.string else null) else null;
        const raw_url: ?[]const u8 = if (obj.get("url")) |v| (if (v == .string) v.string else null) else null;

        const session_copy = self.allocator.dupe(u8, raw_session) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const action_copy = self.allocator.dupe(u8, raw_action) catch {
            self.allocator.free(session_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const tab_id_copy: ?[]u8 = if (raw_tab_id) |t| (self.allocator.dupe(u8, t) catch {
            self.allocator.free(session_copy);
            self.allocator.free(action_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        }) else null;
        const url_copy: ?[]u8 = if (raw_url) |u| (self.allocator.dupe(u8, u) catch {
            self.allocator.free(session_copy);
            self.allocator.free(action_copy);
            if (tab_id_copy) |t| self.allocator.free(t);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        }) else null;

        _ = self.enqueueBrowserJob(conn, .{ .tab = .{
            .conn_id = conn.id,
            .session = session_copy,
            .action = action_copy,
            .tab_id = tab_id_copy,
            .url = url_copy,
        } });
    }

    fn handleBrowserInspect(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const raw_session: []const u8 = if (obj.get("session")) |v| (if (v == .string) v.string else "") else "";
        if (obj.get("x") == null or obj.get("y") == null) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"missing_coordinates\"}", null);
            return;
        }
        const x = jsonIntField(obj, "x", 0);
        const y = jsonIntField(obj, "y", 0);

        const session_copy = self.allocator.dupe(u8, raw_session) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        _ = self.enqueueBrowserJob(conn, .{ .inspect = .{
            .conn_id = conn.id,
            .session = session_copy,
            .x = x,
            .y = y,
        } });
    }

    fn handleBrowserWsUpgrade(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, now: i64) void {
        _ = now;
        const upgrade_hdr = req.getHeader("Upgrade") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_upgrade\"}", null);
            return;
        };
        const conn_hdr = req.getHeader("Connection") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_connection\"}", null);
            return;
        };
        const ws_version = req.getHeader("Sec-WebSocket-Version") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_version\"}", null);
            return;
        };
        const ws_key = req.getHeader("Sec-WebSocket-Key") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_key\"}", null);
            return;
        };

        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade_hdr, " \t"), "websocket") or
            !headerContainsToken(conn_hdr, "upgrade") or
            !std.mem.eql(u8, std.mem.trim(u8, ws_version, " \t"), "13"))
        {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_upgrade\"}", null);
            return;
        }

        const key_trim = std.mem.trim(u8, ws_key, " \t");
        if (key_trim.len == 0 or key_trim.len > 128) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_key\"}", null);
            return;
        }

        if (self.countReservedBrowserProxies() >= max_browser_ws_proxies) {
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"error\":\"too_many_browser_streams\"}", null);
            return;
        }

        var decoded_session: ?[]u8 = null;
        defer if (decoded_session) |s| self.allocator.free(s);
        const session_name: []const u8 = blk: {
            if (req.queryParam("session")) |raw_sess| {
                if (raw_sess.len > 0) {
                    decoded_session = urlDecodeAlloc(self.allocator, raw_sess) catch {
                        self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_session\"}", null);
                        return;
                    };
                    break :blk decoded_session.?;
                }
            }
            break :blk "default";
        };
        if (!browser_bridge.isValidSessionName(session_name)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_session\"}", null);
            return;
        }

        const pacing = browser_bridge.parsePacing(req.queryParam("pacing"));
        const max_fps = browser_bridge.parseMaxFps(req.queryParam("maxFps"));

        const session_copy = self.allocator.dupe(u8, session_name) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const pacing_copy = self.allocator.dupe(u8, pacing) catch {
            self.allocator.free(session_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        const key_copy = self.allocator.dupe(u8, key_trim) catch {
            self.allocator.free(session_copy);
            self.allocator.free(pacing_copy);
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };

        conn.current_keep_alive = false;
        _ = self.enqueueBrowserJob(conn, .{ .ws_upgrade = .{
            .conn_id = conn.id,
            .session = session_copy,
            .pacing = pacing_copy,
            .max_fps = max_fps,
            .ws_key = key_copy,
            .consumed = 0,
        } });
    }

    fn handleTerminalListSessions(self: *WebServer, conn: *ClientConn) void {
        self.pty.housekeep(self.nowMs());
        const json = self.pty.encodeSessionListJson(self.allocator) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handleTerminalSpawn(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const body_trim = std.mem.trim(u8, req.body, " \t\r\n");
        const effective_body = if (body_trim.len == 0) "{}" else body_trim;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, effective_body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\"}", null);
            return;
        }
        const obj = parsed.value.object;
        var opts = pty_bridge.SpawnOptions{};
        if (obj.get("cwd")) |v| {
            if (v == .string) opts.cwd = v.string;
        }
        if (obj.get("title")) |v| {
            if (v == .string) opts.title = v.string;
        }
        if (obj.get("shell")) |v| {
            if (v == .string) opts.shell = v.string;
        }
        if (obj.get("cols")) |v| {
            if (v == .integer and v.integer > 0 and v.integer <= 1000) {
                opts.cols = @intCast(v.integer);
            }
        }
        if (obj.get("rows")) |v| {
            if (v == .integer and v.integer > 0 and v.integer <= 1000) {
                opts.rows = @intCast(v.integer);
            }
        }
        if (obj.get("controller")) |v| {
            if (v == .string) {
                if (pty_bridge.Controller.parse(v.string)) |c| opts.controller = c;
            }
        }
        if (obj.get("readonly")) |v| {
            if (v == .bool and v.bool) opts.readonly = true;
        }

        const ctx = web_dock.collectWorkspaceContext(self.allocator, self.io, self.control, self.dock_workspace_roots) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer ctx.deinit(self.allocator);

        const sess = self.pty.spawn(self.io, &ctx, opts, self.nowMs()) catch |err| switch (err) {
            error.ReadonlyHat => {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"ok\":false,\"error\":\"readonly_hat\",\"message\":\"Terminal spawning is blocked in readonly mode.\"}", null);
                return;
            },
            error.MaxSessionsReached => {
                self.sendSimpleJson(conn, 429, "Too Many Requests", "{\"ok\":false,\"error\":\"max_sessions_reached\",\"message\":\"Maximum concurrent terminal sessions reached.\"}", null);
                return;
            },
            error.ForbiddenPath, error.NoWorkspaceRoot => {
                self.sendSimpleJson(conn, 403, "Forbidden", "{\"ok\":false,\"error\":\"forbidden_path\",\"message\":\"Working directory is outside authorized workspace roots.\"}", null);
                return;
            },
            error.FileNotFound => {
                self.sendSimpleJson(conn, 404, "Not Found", "{\"ok\":false,\"error\":\"cwd_not_found\",\"message\":\"Working directory not found.\"}", null);
                return;
            },
            error.InvalidPath, error.InvalidShell => {
                self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\",\"message\":\"Invalid working directory or shell.\"}", null);
                return;
            },
            error.OpenPtyFailed, error.ForkFailed => {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"pty_spawn_failed\"}", null);
                return;
            },
            error.OutOfMemory => {
                self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
                return;
            },
        };

        self.closeOrphanedTerminalClients(self.nowMs());

        const json = pty_bridge.PtyManager.encodeSessionResponseJson(self.allocator, sess) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 201, "Created", json, null);
    }

    fn handleTerminalResize(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const id = blk: {
            if (obj.get("session")) |v| if (v == .string) break :blk v.string;
            if (obj.get("id")) |v| if (v == .string) break :blk v.string;
            break :blk "";
        };
        if (!pty_bridge.isValidSessionId(id)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_session\"}", null);
            return;
        }
        const cols: u16 = blk: {
            if (obj.get("cols")) |v| {
                if (v == .integer and v.integer > 0 and v.integer <= 1000) break :blk @intCast(v.integer);
            }
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_dimensions\"}", null);
            return;
        };
        const rows: u16 = blk: {
            if (obj.get("rows")) |v| {
                if (v == .integer and v.integer > 0 and v.integer <= 1000) break :blk @intCast(v.integer);
            }
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_dimensions\"}", null);
            return;
        };

        const sess = self.pty.resize(id, cols, rows, self.nowMs()) orelse {
            self.sendSimpleJson(conn, 404, "Not Found", "{\"ok\":false,\"error\":\"session_not_found\"}", null);
            return;
        };

        var ev_buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&ev_buf, "{{\"type\":\"resized\",\"sessionId\":\"{s}\",\"cols\":{d},\"rows\":{d}}}", .{ sess.id, sess.cols, sess.rows })) |ev| {
            self.broadcastTerminalFrame(sess.id, 0x1, ev);
        } else |_| {}

        const json = pty_bridge.PtyManager.encodeSessionResponseJson(self.allocator, sess) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handleTerminalControl(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req.body, .{}) catch {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", null);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_request\"}", null);
            return;
        }
        const obj = parsed.value.object;
        const id = blk: {
            if (obj.get("session")) |v| if (v == .string) break :blk v.string;
            if (obj.get("id")) |v| if (v == .string) break :blk v.string;
            break :blk "";
        };
        if (!pty_bridge.isValidSessionId(id)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_session\"}", null);
            return;
        }
        const raw_ctrl = blk: {
            if (obj.get("controller")) |v| if (v == .string) break :blk v.string;
            break :blk "";
        };
        const ctrl = pty_bridge.Controller.parse(raw_ctrl) orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_controller\"}", null);
            return;
        };

        const sess = self.pty.setController(id, ctrl, self.nowMs()) orelse {
            self.sendSimpleJson(conn, 404, "Not Found", "{\"ok\":false,\"error\":\"session_not_found\"}", null);
            return;
        };

        var ev_buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&ev_buf, "{{\"type\":\"control\",\"sessionId\":\"{s}\",\"controller\":\"{s}\"}}", .{ sess.id, sess.controller.asSlice() })) |ev| {
            self.broadcastTerminalFrame(sess.id, 0x1, ev);
        } else |_| {}

        const json = pty_bridge.PtyManager.encodeSessionResponseJson(self.allocator, sess) catch {
            self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"ok\":false,\"error\":\"internal_error\"}", null);
            return;
        };
        defer self.allocator.free(json);
        self.sendSimpleJson(conn, 200, "OK", json, null);
    }

    fn handleTerminalDelete(self: *WebServer, conn: *ClientConn, req: *const HttpRequest) void {
        var owned_id: ?[]u8 = null;
        defer if (owned_id) |oi| self.allocator.free(oi);

        const id: []const u8 = blk: {
            if (req.queryParam("session")) |s| if (s.len > 0) break :blk s;
            if (req.queryParam("id")) |s| if (s.len > 0) break :blk s;
            const body_trim = std.mem.trim(u8, req.body, " \t\r\n");
            if (body_trim.len > 0) {
                const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body_trim, .{}) catch break :blk "";
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("session")) |v| {
                        if (v == .string) {
                            owned_id = self.allocator.dupe(u8, v.string) catch break :blk "";
                            break :blk owned_id.?;
                        }
                    }
                    if (parsed.value.object.get("id")) |v| {
                        if (v == .string) {
                            owned_id = self.allocator.dupe(u8, v.string) catch break :blk "";
                            break :blk owned_id.?;
                        }
                    }
                }
            }
            break :blk "";
        };

        if (!pty_bridge.isValidSessionId(id)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"ok\":false,\"error\":\"invalid_session\"}", null);
            return;
        }
        const now = self.nowMs();
        for (self.conns.items) |c| {
            switch (c.state) {
                .ws_terminal => |*ws_term| {
                    if (std.mem.eql(u8, ws_term.sessionId(), id)) {
                        self.initiateWsClose(c, 1000, now);
                    }
                },
                else => {},
            }
        }
        if (!self.pty.deleteSession(id, now)) {
            self.sendSimpleJson(conn, 404, "Not Found", "{\"ok\":false,\"error\":\"session_not_found\"}", null);
            return;
        }
        var resp_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&resp_buf, "{{\"ok\":true,\"deleted\":\"{s}\"}}", .{id}) catch "{\"ok\":true}";
        self.sendSimpleJson(conn, 200, "OK", body, null);
    }

    fn handleTerminalWsUpgrade(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, now: i64) void {
        const upgrade_hdr = req.getHeader("Upgrade") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_upgrade\"}", null);
            return;
        };
        const conn_hdr = req.getHeader("Connection") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_connection\"}", null);
            return;
        };
        const ws_version = req.getHeader("Sec-WebSocket-Version") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_version\"}", null);
            return;
        };
        const ws_key = req.getHeader("Sec-WebSocket-Key") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_key\"}", null);
            return;
        };
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade_hdr, " \t"), "websocket") or
            !headerContainsToken(conn_hdr, "upgrade") or
            !std.mem.eql(u8, std.mem.trim(u8, ws_version, " \t"), "13"))
        {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_upgrade\"}", null);
            return;
        }
        const key_trim = std.mem.trim(u8, ws_key, " \t");
        if (key_trim.len == 0 or key_trim.len > 128) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_key\"}", null);
            return;
        }

        const session_id = req.queryParam("session") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_session\"}", null);
            return;
        };
        if (!pty_bridge.isValidSessionId(session_id)) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_session\"}", null);
            return;
        }
        const sess = self.pty.findById(session_id) orelse {
            self.sendSimpleJson(conn, 404, "Not Found", "{\"error\":\"session_not_found\"}", null);
            return;
        };

        var accept_buf: [28]u8 = undefined;
        computeWsAcceptKey(key_trim, &accept_buf);

        var resp_buf: [256]u8 = undefined;
        const resp = std.fmt.bufPrint(
            &resp_buf,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                "\r\n",
            .{accept_buf[0..]},
        ) catch {
            self.closeConn(conn);
            return;
        };

        conn.write_buf.appendSlice(self.allocator, resp) catch {
            self.closeConn(conn);
            return;
        };
        var term_state = WsTerminalState{
            .last_ping_ms = now,
        };
        @memcpy(term_state.session_id[0..sess.id.len], sess.id);
        term_state.session_id_len = @intCast(sess.id.len);
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .ws_terminal = term_state });
        conn.last_activity_ms = now;

        const hello_json = pty_bridge.PtyManager.encodeHelloEventJson(self.allocator, sess) catch {
            self.closeConn(conn);
            return;
        };
        defer self.allocator.free(hello_json);
        self.enqueueWsFrame(conn, 0x1, hello_json) catch {
            self.closeConn(conn);
            return;
        };

        const replay = sess.scrollback.copySnapshot(self.allocator) catch {
            self.closeConn(conn);
            return;
        };
        defer self.allocator.free(replay);

        const chunk_size: usize = 32 * 1024;
        var off: usize = 0;
        while (off < replay.len) {
            const end = @min(off + chunk_size, replay.len);
            self.enqueueWsFrame(conn, 0x2, replay[off..end]) catch {
                self.closeConn(conn);
                return;
            };
            off = end;
        }

        var done_buf: [96]u8 = undefined;
        const done_msg = std.fmt.bufPrint(&done_buf, "{{\"type\":\"replay_end\",\"bytes\":{d}}}", .{replay.len}) catch "{\"type\":\"replay_end\",\"bytes\":0}";
        self.enqueueWsFrame(conn, 0x1, done_msg) catch {
            self.closeConn(conn);
            return;
        };

        self.flushClientWrite(conn);
    }

    fn handlePtyReadable(self: *WebServer, sess: *pty_bridge.PtySession, now: i64) void {
        var buf: [8192]u8 = undefined;
        var iters: usize = 0;
        var ports_changed = false;
        while (iters < 8 and sess.masterFd() != null) : (iters += 1) {
            const rr = self.pty.readOutput(sess, &buf, now);
            if (rr.len > 0) {
                self.broadcastTerminalFrame(sess.id, 0x2, buf[0..rr.len]);
            }
            if (rr.ports_changed) ports_changed = true;
            if (rr.eof or rr.len == 0) break;
        }
        if (ports_changed) {
            if (pty_bridge.PtyManager.encodePortsEventJson(self.allocator, sess)) |ev| {
                defer self.allocator.free(ev);
                self.broadcastTerminalFrame(sess.id, 0x1, ev);
            } else |_| {}
        }
        if (sess.isExitedUnnotified()) {
            self.notifySessionExit(sess);
        }
    }

    fn notifyExitedPtySessions(self: *WebServer) void {
        for (self.pty.sessions.items) |sess| {
            if (sess.isExitedUnnotified()) {
                self.notifySessionExit(sess);
            }
        }
    }

    fn notifySessionExit(self: *WebServer, sess: *pty_bridge.PtySession) void {
        sess.markExitedNotified();
        var buf: [128]u8 = undefined;
        const msg = if (sess.exitCode()) |code|
            std.fmt.bufPrint(&buf, "{{\"type\":\"exit\",\"sessionId\":\"{s}\",\"exitCode\":{d}}}", .{ sess.id, code }) catch return
        else
            std.fmt.bufPrint(&buf, "{{\"type\":\"exit\",\"sessionId\":\"{s}\",\"exitCode\":null}}", .{sess.id}) catch return;
        self.broadcastTerminalFrame(sess.id, 0x1, msg);
    }

    fn broadcastTerminalFrame(self: *WebServer, session_id: []const u8, opcode: u8, payload: []const u8) void {
        for (self.conns.items) |conn| {
            const attached_id = switch (conn.state) {
                .ws_terminal => |*ws_term| ws_term.sessionId(),
                else => continue,
            };
            if (!std.mem.eql(u8, attached_id, session_id)) continue;
            self.enqueueWsFrame(conn, opcode, payload) catch {
                self.closeConn(conn);
                continue;
            };
            self.flushClientWrite(conn);
        }
    }

    fn handleTerminalWsBinary(self: *WebServer, conn: *ClientConn, payload: []const u8, now: i64) bool {
        const term_id = switch (conn.state) {
            .ws_terminal => |*ws_term| ws_term.sessionId(),
            else => return false,
        };
        const sess = self.pty.findById(term_id) orelse {
            self.initiateWsClose(conn, 1000, now);
            return false;
        };
        if (sess.controller != .human) {
            self.enqueueWsFrame(conn, 0x1, "{\"type\":\"control_locked\",\"controller\":\"agent\"}") catch {
                self.closeConn(conn);
                return false;
            };
            self.flushClientWrite(conn);
            return true;
        }
        _ = self.pty.enqueueInput(sess, payload, now);
        return true;
    }

    fn handleTerminalWsText(self: *WebServer, conn: *ClientConn, payload: []const u8, now: i64) bool {
        if (!std.unicode.utf8ValidateSlice(payload)) {
            self.initiateWsClose(conn, 1007, now);
            return false;
        }
        const trimmed = std.mem.trim(u8, payload, " \t\r\n");
        if (trimmed.len == 0) return true;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch {
            return true;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return true;
        const obj = parsed.value.object;
        const msg_type = blk: {
            if (obj.get("type")) |v| if (v == .string) break :blk v.string;
            break :blk "";
        };

        if (std.mem.eql(u8, msg_type, "ping")) {
            var pong_buf: [96]u8 = undefined;
            const pong = if (obj.get("ts")) |ts_val| blk: {
                if (ts_val == .integer) {
                    break :blk std.fmt.bufPrint(&pong_buf, "{{\"type\":\"pong\",\"ts\":{d}}}", .{ts_val.integer}) catch "{\"type\":\"pong\"}";
                }
                break :blk "{\"type\":\"pong\"}";
            } else "{\"type\":\"pong\"}";
            self.enqueueWsFrame(conn, 0x1, pong) catch {
                self.closeConn(conn);
                return false;
            };
            self.flushClientWrite(conn);
            return true;
        }

        const term_id = switch (conn.state) {
            .ws_terminal => |*ws_term| ws_term.sessionId(),
            else => return false,
        };
        const sess = self.pty.findById(term_id) orelse {
            self.initiateWsClose(conn, 1000, now);
            return false;
        };

        if (std.mem.eql(u8, msg_type, "resize")) {
            const cols_v = obj.get("cols") orelse return true;
            const rows_v = obj.get("rows") orelse return true;
            if (cols_v == .integer and rows_v == .integer and cols_v.integer > 0 and cols_v.integer <= 1000 and rows_v.integer > 0 and rows_v.integer <= 1000) {
                if (self.pty.resize(sess.id, @intCast(cols_v.integer), @intCast(rows_v.integer), now)) |resized| {
                    var ev_buf: [128]u8 = undefined;
                    if (std.fmt.bufPrint(&ev_buf, "{{\"type\":\"resized\",\"sessionId\":\"{s}\",\"cols\":{d},\"rows\":{d}}}", .{ resized.id, resized.cols, resized.rows })) |ev| {
                        self.broadcastTerminalFrame(resized.id, 0x1, ev);
                    } else |_| {}
                }
            }
            return true;
        }

        if (std.mem.eql(u8, msg_type, "control")) {
            if (obj.get("controller")) |v| {
                if (v == .string) {
                    if (pty_bridge.Controller.parse(v.string)) |ctrl| {
                        if (self.pty.setController(sess.id, ctrl, now)) |updated| {
                            var ev_buf: [128]u8 = undefined;
                            if (std.fmt.bufPrint(&ev_buf, "{{\"type\":\"control\",\"sessionId\":\"{s}\",\"controller\":\"{s}\"}}", .{ updated.id, updated.controller.asSlice() })) |ev| {
                                self.broadcastTerminalFrame(updated.id, 0x1, ev);
                            } else |_| {}
                        }
                    }
                }
            }
            return true;
        }

        if (std.mem.eql(u8, msg_type, "clear")) {
            sess.scrollback.clear();
            return true;
        }

        if (std.mem.eql(u8, msg_type, "input")) {
            if (obj.get("data")) |v| {
                if (v == .string and v.string.len > 0) {
                    if (sess.controller != .human) {
                        self.enqueueWsFrame(conn, 0x1, "{\"type\":\"control_locked\",\"controller\":\"agent\"}") catch {
                            self.closeConn(conn);
                            return false;
                        };
                        self.flushClientWrite(conn);
                        return true;
                    }
                    _ = self.pty.enqueueInput(sess, v.string, now);
                }
            }
            return true;
        }

        return true;
    }

    fn handleWsUpgrade(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, now: i64) void {
        const upgrade_hdr = req.getHeader("Upgrade") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_upgrade\"}", null);
            return;
        };
        const conn_hdr = req.getHeader("Connection") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_connection\"}", null);
            return;
        };
        const ws_version = req.getHeader("Sec-WebSocket-Version") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_version\"}", null);
            return;
        };
        const ws_key = req.getHeader("Sec-WebSocket-Key") orelse {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"missing_ws_key\"}", null);
            return;
        };

        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade_hdr, " \t"), "websocket") or
            !headerContainsToken(conn_hdr, "upgrade") or
            !std.mem.eql(u8, std.mem.trim(u8, ws_version, " \t"), "13"))
        {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_upgrade\"}", null);
            return;
        }

        const key_trim = std.mem.trim(u8, ws_key, " \t");
        if (key_trim.len == 0 or key_trim.len > 128) {
            self.sendSimpleJson(conn, 400, "Bad Request", "{\"error\":\"invalid_ws_key\"}", null);
            return;
        }

        var accept_buf: [28]u8 = undefined;
        computeWsAcceptKey(key_trim, &accept_buf);

        var pair: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
            self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"error\":\"socketpair_failed\"}", null);
            return;
        }
        setNonBlocking(pair[0]);
        setNonBlocking(pair[1]);
        setCloseOnExec(pair[0]);
        setCloseOnExec(pair[1]);
        disableSigpipe(pair[0]);
        disableSigpipe(pair[1]);

        const surface_kind: daemon_hub.SurfaceKind = blk: {
            if (req.queryParam("surface_kind")) |raw_kind| {
                if (daemon_hub.SurfaceKind.parse(raw_kind)) |parsed_kind| break :blk parsed_kind;
            }
            break :blk daemon_hub.SurfaceKind.inferFromUserAgent(req.getHeader("User-Agent"));
        };
        var decoded_label: ?[]u8 = null;
        defer if (decoded_label) |l| self.allocator.free(l);
        if (req.queryParam("surface_label")) |raw_label| {
            if (raw_label.len > 0) {
                decoded_label = urlDecodeAlloc(self.allocator, raw_label) catch null;
            }
        }

        var client_id_buf: [48]u8 = undefined;
        const id_prefix: []const u8 = if (surface_kind == .web_mobile) "web-mobile" else "web";
        const client_id = std.fmt.bufPrint(&client_id_buf, "{s}-{d}", .{ id_prefix, self.next_ws_client_seq }) catch "web";
        self.next_ws_client_seq += 1;

        const sub_id = self.control.attachWebSubscriberWithSurface(pair[0], client_id, surface_kind, decoded_label) catch |err| {
            _ = std.c.close(pair[0]);
            _ = std.c.close(pair[1]);
            switch (err) {
                error.TooManySubscribers => {
                    self.sendSimpleJson(conn, 503, "Service Unavailable", "{\"error\":\"too_many_subscribers\"}", null);
                },
                error.OutOfMemory => {
                    self.sendSimpleJson(conn, 500, "Internal Server Error", "{\"error\":\"internal_error\"}", null);
                },
            }
            return;
        };

        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .ws_hub = .{
            .hub_fd = pair[1],
            .hub_sub_id = sub_id,
            .last_ping_ms = now,
        } });

        const consumed = req.total_consumed;
        const rem = conn.read_buf.items.len - consumed;
        if (rem > 0) {
            std.mem.copyForwards(u8, conn.read_buf.items[0..rem], conn.read_buf.items[consumed..]);
        }
        conn.read_buf.items.len = rem;

        var resp_buf: [512]u8 = undefined;
        const resp = std.fmt.bufPrint(
            &resp_buf,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                security_headers ++
                "\r\n",
            .{accept_buf[0..]},
        ) catch {
            self.closeConn(conn);
            return;
        };

        conn.write_buf.appendSlice(self.allocator, resp) catch {
            self.closeConn(conn);
            return;
        };
        conn.last_activity_ms = now;
        self.flushClientWrite(conn);
        self.handleHubReadable(conn, now);
    }

    fn wsFragSlot(conn: *ClientConn) ?*?WsFragBuffer {
        return switch (conn.state) {
            .ws_hub => |*ws_hub| &ws_hub.frag,
            .ws_terminal => |*ws_term| &ws_term.frag,
            else => null,
        };
    }

    fn processWsFrames(self: *WebServer, conn: *ClientConn, now: i64) void {
        var pos: usize = 0;
        var flushed_hub = false;
        defer if (pos > 0) compactSliceHead(&conn.read_buf, pos);
        while (conn.state == .ws_hub or conn.state == .ws_terminal) {
            const buf = conn.read_buf.items[pos..];
            if (buf.len < 2) break;

            const b0 = buf[0];
            const b1 = buf[1];
            const fin = (b0 & 0x80) != 0;
            const rsv = b0 & 0x70;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) != 0;
            const len7: u64 = b1 & 0x7f;

            if (rsv != 0 or !masked) {
                self.initiateWsClose(conn, 1002, now);
                return;
            }
            if (opcode >= 0x8 and (!fin or len7 > 125)) {
                self.initiateWsClose(conn, 1002, now);
                return;
            }

            var header_len: usize = 2;
            var payload_len: u64 = len7;
            if (len7 == 126) {
                if (buf.len < 4) break;
                payload_len = std.mem.readInt(u16, buf[2..4], .big);
                header_len = 4;
            } else if (len7 == 127) {
                if (buf.len < 10) break;
                payload_len = std.mem.readInt(u64, buf[2..10], .big);
                if ((payload_len & (@as(u64, 1) << 63)) != 0) {
                    self.initiateWsClose(conn, 1002, now);
                    return;
                }
                header_len = 10;
            }

            if (payload_len > max_ws_message_bytes) {
                self.initiateWsClose(conn, 1009, now);
                return;
            }

            const frame_len = header_len + 4 + @as(usize, @intCast(payload_len));
            if (buf.len < frame_len) break;

            const mask_key = buf[header_len .. header_len + 4];
            const payload = buf[header_len + 4 .. frame_len];
            for (payload, 0..) |*byte, idx| {
                byte.* ^= mask_key[idx & 3];
            }

            pos += frame_len;

            switch (opcode) {
                0x8 => {
                    self.initiateWsClose(conn, 1000, now);
                    return;
                },
                0x9 => {
                    self.enqueueWsFrame(conn, 0xA, payload) catch {
                        self.closeConn(conn);
                        return;
                    };
                    self.flushClientWrite(conn);
                },
                0xA => {
                    conn.last_activity_ms = now;
                },
                0x1 => {
                    const frag_slot = wsFragSlot(conn) orelse return;
                    if (frag_slot.* != null) {
                        self.initiateWsClose(conn, 1002, now);
                        return;
                    }
                    if (fin) {
                        if (conn.state == .ws_terminal) {
                            if (!self.handleTerminalWsText(conn, payload, now)) return;
                        } else {
                            if (!self.handleCompleteWsText(conn, payload, now)) return;
                            flushed_hub = true;
                        }
                    } else {
                        var frag_buf: std.ArrayList(u8) = .empty;
                        frag_buf.appendSlice(self.allocator, payload) catch {
                            frag_buf.deinit(self.allocator);
                            self.closeConn(conn);
                            return;
                        };
                        frag_slot.* = .{ .opcode = .text, .buf = frag_buf };
                    }
                },
                0x0 => {
                    const frag_slot = wsFragSlot(conn) orelse return;
                    const frag = if (frag_slot.*) |*f| f else {
                        self.initiateWsClose(conn, 1002, now);
                        return;
                    };
                    if (frag.buf.items.len + payload.len > max_ws_message_bytes) {
                        self.initiateWsClose(conn, 1009, now);
                        return;
                    }
                    frag.buf.appendSlice(self.allocator, payload) catch {
                        self.closeConn(conn);
                        return;
                    };
                    if (fin) {
                        var finished = frag_slot.*.?;
                        frag_slot.* = null;
                        defer finished.deinit(self.allocator);
                        const ok = switch (conn.state) {
                            .ws_terminal => switch (finished.opcode) {
                                .binary => self.handleTerminalWsBinary(conn, finished.buf.items, now),
                                .text => self.handleTerminalWsText(conn, finished.buf.items, now),
                            },
                            .ws_hub => blk: {
                                flushed_hub = true;
                                break :blk self.handleCompleteWsText(conn, finished.buf.items, now);
                            },
                            else => false,
                        };
                        if (!ok) return;
                    }
                },
                0x2 => {
                    if (conn.state != .ws_terminal) {
                        self.initiateWsClose(conn, 1003, now);
                        return;
                    }
                    const frag_slot = wsFragSlot(conn) orelse return;
                    if (frag_slot.* != null) {
                        self.initiateWsClose(conn, 1002, now);
                        return;
                    }
                    if (fin) {
                        if (!self.handleTerminalWsBinary(conn, payload, now)) return;
                    } else {
                        var frag_buf: std.ArrayList(u8) = .empty;
                        frag_buf.appendSlice(self.allocator, payload) catch {
                            frag_buf.deinit(self.allocator);
                            self.closeConn(conn);
                            return;
                        };
                        frag_slot.* = .{ .opcode = .binary, .buf = frag_buf };
                    }
                },
                else => {
                    self.initiateWsClose(conn, 1002, now);
                    return;
                },
            }
        }
        if (flushed_hub and conn.state == .ws_hub and conn.hasPendingHubWrite()) {
            self.flushHubWrite(conn);
        }
    }

    fn handleCompleteWsText(self: *WebServer, conn: *ClientConn, payload: []const u8, now: i64) bool {
        if (!std.unicode.utf8ValidateSlice(payload)) {
            self.initiateWsClose(conn, 1007, now);
            return false;
        }
        const trimmed = std.mem.trim(u8, payload, " \t\r\n");
        if (trimmed.len == 0) return true;

        if (std.mem.eql(u8, trimmed, "{\"type\":\"ping\"}") or std.mem.eql(u8, trimmed, "{\"op\":\"ping\"}")) {
            self.enqueueWsFrame(conn, 0x1, "{\"type\":\"pong\"}") catch {
                self.closeConn(conn);
                return false;
            };
            self.flushClientWrite(conn);
            return true;
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch {
            return true;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return true;
        const obj = parsed.value.object;

        if (isPingMessage(obj)) {
            self.enqueueWsFrame(conn, 0x1, "{\"type\":\"pong\"}") catch {
                self.closeConn(conn);
                return false;
            };
            self.flushClientWrite(conn);
            return true;
        }

        const line_to_send: []const u8 = if (std.mem.indexOfAny(u8, trimmed, "\r\n") == null)
            trimmed
        else blk: {
            const compacted = stdio_rpc.encodeJson(self.allocator, parsed.value) catch {
                self.closeConn(conn);
                return false;
            };
            break :blk compacted;
        };
        const owns_compacted = line_to_send.ptr != trimmed.ptr;
        defer if (owns_compacted) self.allocator.free(line_to_send);

        if (conn.state != .ws_hub) return false;
        const ws_hub = &conn.state.ws_hub;
        const pending = ws_hub.hub_write_buf.items.len - ws_hub.hub_write_offset;
        if (pending + line_to_send.len + 1 > max_hub_write_bytes) {
            self.initiateWsClose(conn, 1008, now);
            return false;
        }
        ws_hub.hub_write_buf.ensureUnusedCapacity(self.allocator, line_to_send.len + 1) catch {
            self.closeConn(conn);
            return false;
        };
        ws_hub.hub_write_buf.appendSliceAssumeCapacity(line_to_send);
        ws_hub.hub_write_buf.appendAssumeCapacity('\n');
        self.flushHubWrite(conn);
        return true;
    }

    fn enqueueWsFrame(self: *WebServer, conn: *ClientConn, opcode: u8, payload: []const u8) !void {
        const max_write: usize = if (conn.state == .ws_proxy) max_proxy_client_write_bytes else max_ws_write_bytes;
        const pending = conn.write_buf.items.len - conn.write_offset;
        if (pending + payload.len + 10 > max_write) {
            return error.WriteBufferFull;
        }
        var hdr: [10]u8 = undefined;
        hdr[0] = 0x80 | (opcode & 0x0f);
        var hdr_len: usize = 2;
        if (payload.len < 126) {
            hdr[1] = @intCast(payload.len);
        } else if (payload.len <= 65535) {
            hdr[1] = 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hdr_len = 4;
        } else {
            hdr[1] = 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            hdr_len = 10;
        }
        try conn.write_buf.ensureUnusedCapacity(self.allocator, hdr_len + payload.len);
        conn.write_buf.appendSliceAssumeCapacity(hdr[0..hdr_len]);
        if (payload.len > 0) {
            conn.write_buf.appendSliceAssumeCapacity(payload);
        }
    }

    fn initiateWsClose(self: *WebServer, conn: *ClientConn, code: u16, now: i64) void {
        if (conn.state == .ws_closing or conn.isClosed()) return;
        var close_payload: [2]u8 = undefined;
        std.mem.writeInt(u16, &close_payload, code, .big);
        self.enqueueWsFrame(conn, 0x8, &close_payload) catch {
            self.closeConn(conn);
            return;
        };
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .ws_closing = .{
            .deadline_ms = now + ws_close_drain_timeout_ms,
        } });
        self.flushClientWrite(conn);
    }

    fn sendSimpleJson(
        self: *WebServer,
        conn: *ClientConn,
        status: u16,
        reason: []const u8,
        body: []const u8,
        extra_headers: ?[]const u8,
    ) void {
        self.sendHttpResponse(conn, status, reason, "application/json; charset=utf-8", body, body.len, extra_headers, true);
    }

    fn serveStaticAsset(self: *WebServer, conn: *ClientConn, req: *const HttpRequest, asset: *const StaticAssetEntry) void {
        const is_head = std.mem.eql(u8, req.method, "HEAD");
        const vary_hdr = if (asset.compressible) "Vary: Accept-Encoding\r\n" else "";
        if (req.getHeader("If-None-Match")) |inm| {
            if (etagMatchesIfNoneMatch(inm, &asset.etag)) {
                var extra_buf: [256]u8 = undefined;
                const extra = std.fmt.bufPrint(
                    &extra_buf,
                    "ETag: {s}\r\nCache-Control: {s}\r\n{s}",
                    .{ asset.etag[0..], asset.cache_control, vary_hdr },
                ) catch {
                    self.closeConn(conn);
                    return;
                };
                self.sendStaticHttpResponse(conn, 304, "Not Modified", asset.content_type, "", 0, extra, false);
                return;
            }
        }
        const use_gzip = asset.gzip_body != null and acceptsGzip(req);
        const payload = if (use_gzip) asset.gzip_body.? else asset.raw_body;
        const enc_hdr = if (use_gzip) "Content-Encoding: gzip\r\n" else "";
        var extra_buf: [320]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &extra_buf,
            "ETag: {s}\r\nCache-Control: {s}\r\n{s}{s}",
            .{ asset.etag[0..], asset.cache_control, enc_hdr, vary_hdr },
        ) catch {
            self.closeConn(conn);
            return;
        };
        const body = if (is_head) "" else payload;
        self.sendStaticHttpResponse(conn, 200, "OK", asset.content_type, body, payload.len, extra, false);
    }

    fn sendStaticHttpResponse(
        self: *WebServer,
        conn: *ClientConn,
        status: u16,
        reason: []const u8,
        content_type: []const u8,
        static_body: []const u8,
        content_length: usize,
        extra_headers: ?[]const u8,
        no_store: bool,
    ) void {
        const keep_alive = conn.current_keep_alive and statusAllowsKeepAlive(status);
        const conn_hdr = if (keep_alive) "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n" else "Connection: close\r\n";
        const cache_hdr = if (no_store) "Cache-Control: no-store\r\n" else "";
        const extra = extra_headers orelse "";
        var hdr_buf: [1792]u8 = undefined;
        const header = std.fmt.bufPrint(
            &hdr_buf,
            "HTTP/1.1 {d} {s}\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "{s}" ++
                security_headers ++
                "{s}{s}\r\n",
            .{ status, reason, content_type, content_length, conn_hdr, cache_hdr, extra },
        ) catch {
            self.closeConn(conn);
            return;
        };
        conn.write_buf.appendSlice(self.allocator, header) catch {
            self.closeConn(conn);
            return;
        };
        const mode: HttpWriteMode = if (keep_alive) blk: {
            conn.keep_alive_requests += 1;
            break :blk .keep_alive;
        } else .close_after;
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .http_write = .{
            .mode = mode,
            .static_body = static_body,
            .static_offset = 0,
        } });
        self.flushClientWrite(conn);
    }

    fn sendHttpResponse(
        self: *WebServer,
        conn: *ClientConn,
        status: u16,
        reason: []const u8,
        content_type: []const u8,
        body: []const u8,
        content_length: usize,
        extra_headers: ?[]const u8,
        no_store: bool,
    ) void {
        const keep_alive = conn.current_keep_alive and statusAllowsKeepAlive(status);
        const conn_hdr = if (keep_alive) "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n" else "Connection: close\r\n";
        const cache_hdr = if (no_store) "Cache-Control: no-store\r\n" else "";
        const extra = extra_headers orelse "";
        var hdr_buf: [1792]u8 = undefined;
        const header = std.fmt.bufPrint(
            &hdr_buf,
            "HTTP/1.1 {d} {s}\r\n" ++
                "Content-Type: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "{s}" ++
                security_headers ++
                "{s}{s}\r\n",
            .{ status, reason, content_type, content_length, conn_hdr, cache_hdr, extra },
        ) catch {
            self.closeConn(conn);
            return;
        };
        conn.write_buf.ensureUnusedCapacity(self.allocator, header.len + body.len) catch {
            self.closeConn(conn);
            return;
        };
        conn.write_buf.appendSliceAssumeCapacity(header);
        if (body.len > 0) {
            conn.write_buf.appendSliceAssumeCapacity(body);
        }
        const mode: HttpWriteMode = if (keep_alive) blk: {
            conn.keep_alive_requests += 1;
            break :blk .keep_alive;
        } else .close_after;
        conn.transitionState(self.allocator, self.control.surfaceHub(), .{ .http_write = .{
            .mode = mode,
        } });
        self.flushClientWrite(conn);
    }

    fn tokenMatches(self: *const WebServer, candidate: []const u8) bool {
        if (candidate.len == 0) return false;
        var cand_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(candidate, &cand_hash, .{});
        return std.crypto.timing_safe.eql([32]u8, self.token_hash, cand_hash);
    }

    fn authenticateRequest(self: *WebServer, conn: *const ClientConn, req: *const HttpRequest, now: i64) AuthResult {
        if (req.getHeader("Authorization")) |auth_hdr| {
            const trimmed = std.mem.trim(u8, auth_hdr, " \t");
            if (trimmed.len > 7 and std.ascii.eqlIgnoreCase(trimmed[0..7], "Bearer ")) {
                const token = std.mem.trim(u8, trimmed[7..], " \t");
                if (self.tokenMatches(token)) return .{ .kind = .bearer };
            }
        }
        if (req.getCookie("simplex_session")) |cookie_tok| {
            if (self.tokenMatches(cookie_tok)) return .{ .kind = .cookie };
        }
        if (self.authenticateTailscaleRequest(conn, req, now)) |ts_auth| {
            return ts_auth;
        }
        if (self.authenticateCloudflareAccessRequest(conn, req, now)) |cf_auth| {
            return cf_auth;
        }
        return .{ .kind = .none };
    }

    fn currentUnixSec(self: *const WebServer) i64 {
        if (self.cf_access_now_sec_fn) |hook| {
            return hook(self.cf_access_now_sec_ctx, self.io);
        }
        return std.Io.Clock.real.now(self.io).toSeconds();
    }

    fn authenticateCloudflareAccessRequest(
        self: *WebServer,
        conn: *const ClientConn,
        req: *const HttpRequest,
        now: i64,
    ) ?AuthResult {
        if (!self.cf_access_enabled) return null;
        const expected_issuer = self.cf_access_issuer orelse return null;
        const expected_aud = self.cf_access_aud orelse return null;
        if (expected_issuer.len == 0 or expected_aud.len == 0) return null;

        if (!isLoopbackPeerIp(conn.peer_ip)) return null;
        if (!isForwardedHttps(req)) return null;

        const token = extractCloudflareAccessJwt(req) orelse return null;
        if (token.len == 0 or token.len > cf_access_max_jwt_bytes) return null;

        const first_dot = std.mem.indexOfScalar(u8, token, '.') orelse return null;
        const rest = token[first_dot + 1 ..];
        const second_rel = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
        const header_b64 = token[0..first_dot];
        const payload_b64 = rest[0..second_rel];
        const sig_b64 = rest[second_rel + 1 ..];
        if (header_b64.len == 0 or payload_b64.len == 0 or sig_b64.len == 0) return null;
        if (std.mem.indexOfScalar(u8, sig_b64, '.') != null) return null;

        const signing_input = token[0 .. first_dot + 1 + second_rel];

        const header_json = (decodeBase64UrlAlloc(self.allocator, header_b64, 4096) catch return null) orelse return null;
        defer self.allocator.free(header_json);

        const parsed_header = std.json.parseFromSlice(std.json.Value, self.allocator, header_json, .{}) catch return null;
        defer parsed_header.deinit();
        const header_obj = switch (parsed_header.value) {
            .object => |obj| obj,
            else => return null,
        };
        const alg_val = header_obj.get("alg") orelse return null;
        const alg = switch (alg_val) {
            .string => |s| s,
            else => return null,
        };
        if (!std.mem.eql(u8, alg, "RS256")) return null;

        const kid_val = header_obj.get("kid") orelse return null;
        const kid = switch (kid_val) {
            .string => |s| s,
            else => return null,
        };
        if (kid.len == 0 or kid.len > 256) return null;

        const sig_bytes = (decodeBase64UrlAlloc(self.allocator, sig_b64, 512) catch return null) orelse return null;
        defer self.allocator.free(sig_bytes);

        const key = self.resolveCfAccessKey(kid, now) orelse return null;
        if (!verifyRs256Signature(key.modulus, key.exponent, signing_input, sig_bytes)) return null;

        const payload_json = (decodeBase64UrlAlloc(self.allocator, payload_b64, cf_access_max_jwt_bytes) catch return null) orelse return null;
        defer self.allocator.free(payload_json);

        const parsed_payload = std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{}) catch return null;
        defer parsed_payload.deinit();
        const payload_obj = switch (parsed_payload.value) {
            .object => |obj| obj,
            else => return null,
        };

        const iss_val = payload_obj.get("iss") orelse return null;
        const iss = switch (iss_val) {
            .string => |s| s,
            else => return null,
        };
        if (!std.mem.eql(u8, iss, expected_issuer)) return null;

        const aud_val = payload_obj.get("aud") orelse return null;
        if (!cfAccessAudMatches(aud_val, expected_aud)) return null;

        const now_sec: i128 = self.currentUnixSec();
        const skew: i128 = cf_access_clock_skew_sec;

        const exp_val = payload_obj.get("exp") orelse return null;
        const exp_sec: i128 = parseJwtNumericDate(exp_val) orelse return null;
        if (!(now_sec < exp_sec + skew)) return null;

        if (payload_obj.get("nbf")) |nbf_val| {
            const nbf_sec: i128 = parseJwtNumericDate(nbf_val) orelse return null;
            if (!(now_sec + skew >= nbf_sec)) return null;
        }

        const email_val = payload_obj.get("email") orelse return null;
        const raw_email = switch (email_val) {
            .string => |s| s,
            else => return null,
        };
        const email = std.mem.trim(u8, raw_email, " \t");
        if (email.len == 0 or email.len > 256) return null;
        for (email) |c| {
            if (c < 0x21 or c > 0x7e) return null;
        }

        if (self.cf_access_allowed_emails.len > 0) {
            var allowed = false;
            for (self.cf_access_allowed_emails) |entry| {
                if (std.ascii.eqlIgnoreCase(email, entry)) {
                    allowed = true;
                    break;
                }
            }
            if (!allowed) return null;
        }

        return AuthResult.cloudflareAccess(email);
    }

    fn resolveCfAccessKey(self: *WebServer, kid: []const u8, now: i64) ?*const CfAccessJwk {
        const cache_fresh = self.cf_access_jwks_keys.len > 0 and now < self.cf_access_jwks_expires_at_ms;
        if (cache_fresh) {
            if (findCfAccessKey(self.cf_access_jwks_keys, kid)) |found| return found;
        }

        const can_refresh = !self.cf_access_jwks_has_refreshed or
            (now - self.cf_access_jwks_last_refresh_ms >= self.cf_access_jwks_refresh_cooldown_ms);
        if (can_refresh) {
            if (self.refreshCfAccessJwks(now)) {
                if (findCfAccessKey(self.cf_access_jwks_keys, kid)) |found| return found;
            }
        }
        return null;
    }

    fn refreshCfAccessJwks(self: *WebServer, now: i64) bool {
        const jwks_url = self.cf_access_jwks_url orelse return false;
        self.cf_access_jwks_has_refreshed = true;
        self.cf_access_jwks_last_refresh_ms = now;

        const raw_body = if (self.cf_access_jwks_fetch_fn) |hook|
            hook(self.cf_access_jwks_fetch_ctx, self.allocator, self.io, jwks_url)
        else
            defaultFetchCfAccessJwks(self.allocator, self.io, jwks_url);

        const body = raw_body orelse return false;
        defer self.allocator.free(body);

        const parsed_keys = parseCfAccessJwks(self.allocator, body) catch return false;
        if (parsed_keys.len == 0) {
            freeCfAccessJwks(self.allocator, parsed_keys);
            return false;
        }

        freeCfAccessJwks(self.allocator, self.cf_access_jwks_keys);
        self.cf_access_jwks_keys = parsed_keys;
        self.cf_access_jwks_expires_at_ms = now + self.cf_access_jwks_cache_ttl_ms;
        return true;
    }

    fn authenticateTailscaleRequest(
        self: *WebServer,
        conn: *const ClientConn,
        req: *const HttpRequest,
        now: i64,
    ) ?AuthResult {
        if (!self.allow_tailscale) return null;

        if (req.getHeader("Tailscale-Funnel-Request") != null) return null;

        if (!isLoopbackPeerIp(conn.peer_ip)) return null;

        if (!isForwardedHttps(req)) return null;
        const header_login = blk: {
            const raw = req.getHeader("Tailscale-User-Login") orelse return null;
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (trimmed.len == 0 or trimmed.len > 256) return null;
            break :blk trimmed;
        };
        const xff = req.getHeader("X-Forwarded-For") orelse return null;
        const client_ip = parseForwardedClientIp(xff) orelse return null;

        var login_buf: [256]u8 = undefined;
        const verified_login = self.resolveTailscaleWhoisLogin(client_ip, now, &login_buf) orelse return null;
        if (verified_login.len == 0) return null;
        if (!std.ascii.eqlIgnoreCase(verified_login, header_login)) return null;

        if (self.tailscale_allowed_users.len > 0) {
            var allowed = false;
            for (self.tailscale_allowed_users) |entry| {
                if (std.ascii.eqlIgnoreCase(verified_login, entry)) {
                    allowed = true;
                    break;
                }
            }
            if (!allowed) return null;
        } else if (std.ascii.eqlIgnoreCase(verified_login, "tagged-devices")) {
            return null;
        }

        return AuthResult.tailscale(verified_login);
    }

    fn resolveTailscaleWhoisLogin(
        self: *WebServer,
        client_ip: []const u8,
        now: i64,
        out_buf: *[256]u8,
    ) ?[]const u8 {
        for (self.whois_cache.items) |entry| {
            if (now < entry.expires_at_ms and std.mem.eql(u8, entry.ip, client_ip)) {
                if (entry.login.len == 0 or entry.login.len > out_buf.len) return null;
                @memcpy(out_buf[0..entry.login.len], entry.login);
                return out_buf[0..entry.login.len];
            }
        }

        const resolved_opt = if (self.tailscale_whois_fn) |hook|
            hook(self.tailscale_whois_ctx, self.allocator, self.io, client_ip)
        else
            defaultTailscaleWhois(self.allocator, self.io, client_ip);

        const resolved = resolved_opt orelse return null;
        defer self.allocator.free(resolved);

        const trimmed = std.mem.trim(u8, resolved, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > out_buf.len) return null;

        if (self.tailscale_whois_cache_ttl_ms > 0) {
            self.putTailscaleWhoisCache(client_ip, trimmed, now + self.tailscale_whois_cache_ttl_ms);
        }

        @memcpy(out_buf[0..trimmed.len], trimmed);
        return out_buf[0..trimmed.len];
    }

    fn putTailscaleWhoisCache(self: *WebServer, client_ip: []const u8, login: []const u8, expires_at_ms: i64) void {
        for (self.whois_cache.items) |*entry| {
            if (std.mem.eql(u8, entry.ip, client_ip)) {
                const login_copy = self.allocator.dupe(u8, login) catch return;
                self.allocator.free(entry.login);
                entry.login = login_copy;
                entry.expires_at_ms = expires_at_ms;
                return;
            }
        }
        const ip_copy = self.allocator.dupe(u8, client_ip) catch return;
        const login_copy = self.allocator.dupe(u8, login) catch {
            self.allocator.free(ip_copy);
            return;
        };
        if (self.whois_cache.items.len >= tailscale_whois_cache_max_entries) {
            var oldest_idx: usize = 0;
            for (self.whois_cache.items, 0..) |entry, idx| {
                if (entry.expires_at_ms < self.whois_cache.items[oldest_idx].expires_at_ms) {
                    oldest_idx = idx;
                }
            }
            self.allocator.free(self.whois_cache.items[oldest_idx].ip);
            self.allocator.free(self.whois_cache.items[oldest_idx].login);
            self.whois_cache.items[oldest_idx] = .{
                .ip = ip_copy,
                .login = login_copy,
                .expires_at_ms = expires_at_ms,
            };
            return;
        }
        self.whois_cache.append(self.allocator, .{
            .ip = ip_copy,
            .login = login_copy,
            .expires_at_ms = expires_at_ms,
        }) catch {
            self.allocator.free(ip_copy);
            self.allocator.free(login_copy);
        };
    }

    fn checkRateLimited(self: *WebServer, ip: [16]u8, now: i64) ?u64 {
        for (self.rate_limits.items) |*entry| {
            if (std.mem.eql(u8, &entry.ip, &ip)) {
                entry.last_seen_ms = now;
                if (now < entry.blocked_until_ms) {
                    const rem_ms = entry.blocked_until_ms - now;
                    return @intCast(@max(@divTrunc(rem_ms + 999, 1000), 1));
                }
                return null;
            }
        }
        return null;
    }

    fn recordAuthFailure(self: *WebServer, ip: [16]u8, now: i64) void {
        for (self.rate_limits.items) |*entry| {
            if (std.mem.eql(u8, &entry.ip, &ip)) {
                entry.failures +|= 1;
                entry.last_seen_ms = now;
                if (entry.failures >= rate_limit_threshold) {
                    const shift: u6 = @intCast(@min(entry.failures - rate_limit_threshold, 6));
                    const backoff_ms: i64 = @min(@as(i64, 60_000), @as(i64, 1_000) << shift);
                    entry.blocked_until_ms = now + backoff_ms;
                }
                return;
            }
        }
        if (self.rate_limits.items.len >= rate_limit_max_entries) {
            var oldest_idx: usize = 0;
            for (self.rate_limits.items, 0..) |entry, idx| {
                if (entry.last_seen_ms < self.rate_limits.items[oldest_idx].last_seen_ms) {
                    oldest_idx = idx;
                }
            }
            self.rate_limits.items[oldest_idx] = .{
                .ip = ip,
                .failures = 1,
                .blocked_until_ms = 0,
                .last_seen_ms = now,
            };
            return;
        }
        self.rate_limits.append(self.allocator, .{
            .ip = ip,
            .failures = 1,
            .blocked_until_ms = 0,
            .last_seen_ms = now,
        }) catch {};
    }

    fn clearAuthFailures(self: *WebServer, ip: [16]u8) void {
        for (self.rate_limits.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, &entry.ip, &ip)) {
                _ = self.rate_limits.swapRemove(idx);
                return;
            }
        }
    }
};

const StaticAssetEntry = struct {
    content_type: []const u8,
    cache_control: []const u8,
    raw_body: []const u8,
    gzip_body: ?[]u8 = null,
    etag: [18]u8 = undefined,
    compressible: bool = false,
};

const StaticAssetCache = struct {
    index_html: StaticAssetEntry,
    app_css: StaticAssetEntry,
    router_js: StaticAssetEntry,
    app_js: StaticAssetEntry,
    ade_css: StaticAssetEntry,
    ade_ledger_js: StaticAssetEntry,
    ade_bridge_js: StaticAssetEntry,
    manifest: StaticAssetEntry,
    sw_js: StaticAssetEntry,
    icon_svg: StaticAssetEntry,
    icon_192_png: StaticAssetEntry,
    icon_512_png: StaticAssetEntry,
    icon_maskable_512_png: StaticAssetEntry,
    terminal_ghostty_wasm: StaticAssetEntry,
    terminal_ghostty_js: StaticAssetEntry,
    terminal_utils_mjs: StaticAssetEntry,
    terminal_panel_js: StaticAssetEntry,

    fn init(allocator: Allocator) Allocator.Error!StaticAssetCache {
        var cache = StaticAssetCache{
            .index_html = makeStaticEntry("text/html; charset=utf-8", "no-cache", asset_index_html, true),
            .app_css = makeStaticEntry("text/css; charset=utf-8", "public, max-age=0, must-revalidate", asset_app_css, true),
            .router_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_router_js, true),
            .app_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_app_js, true),
            .ade_css = makeStaticEntry("text/css; charset=utf-8", "public, max-age=0, must-revalidate", asset_ade_css, true),
            .ade_ledger_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_ade_ledger_js, true),
            .ade_bridge_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_ade_bridge_js, true),
            .manifest = makeStaticEntry("application/manifest+json", "public, max-age=0, must-revalidate", asset_manifest, true),
            .sw_js = makeStaticEntry("application/javascript; charset=utf-8", "no-cache", asset_sw_js, true),
            .icon_svg = makeStaticEntry("image/svg+xml", "public, max-age=0, must-revalidate", asset_icon_svg, true),
            .icon_192_png = makeStaticEntry("image/png", "public, max-age=86400", asset_icon_192_png, false),
            .icon_512_png = makeStaticEntry("image/png", "public, max-age=86400", asset_icon_512_png, false),
            .icon_maskable_512_png = makeStaticEntry("image/png", "public, max-age=86400", asset_icon_maskable_512_png, false),
            .terminal_ghostty_wasm = makeStaticEntry("application/wasm", "public, max-age=86400", asset_terminal_ghostty_wasm, true),
            .terminal_ghostty_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_terminal_ghostty_js, true),
            .terminal_utils_mjs = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_terminal_utils_mjs, true),
            .terminal_panel_js = makeStaticEntry("application/javascript; charset=utf-8", "public, max-age=0, must-revalidate", asset_terminal_panel_js, true),
        };
        errdefer cache.deinit(allocator);

        const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(window);
        const comp = try allocator.create(std.compress.flate.Compress);
        defer allocator.destroy(comp);

        const compressible_entries = [_]*StaticAssetEntry{
            &cache.index_html,
            &cache.app_css,
            &cache.router_js,
            &cache.app_js,
            &cache.ade_css,
            &cache.ade_ledger_js,
            &cache.ade_bridge_js,
            &cache.manifest,
            &cache.sw_js,
            &cache.icon_svg,
            &cache.terminal_ghostty_wasm,
            &cache.terminal_ghostty_js,
            &cache.terminal_utils_mjs,
            &cache.terminal_panel_js,
        };
        for (compressible_entries) |entry| {
            if (gzipCompressWithScratch(allocator, comp, window, entry.raw_body)) |gz| {
                if (gz.len < entry.raw_body.len) {
                    entry.gzip_body = gz;
                } else {
                    allocator.free(gz);
                }
            } else |_| {}
        }
        return cache;
    }

    fn deinit(self: *StaticAssetCache, allocator: Allocator) void {
        const entries = [_]*StaticAssetEntry{
            &self.index_html,
            &self.app_css,
            &self.router_js,
            &self.app_js,
            &self.ade_css,
            &self.ade_ledger_js,
            &self.ade_bridge_js,
            &self.manifest,
            &self.sw_js,
            &self.icon_svg,
            &self.icon_192_png,
            &self.icon_512_png,
            &self.icon_maskable_512_png,
            &self.terminal_ghostty_wasm,
            &self.terminal_ghostty_js,
            &self.terminal_utils_mjs,
            &self.terminal_panel_js,
        };
        for (entries) |entry| {
            if (entry.gzip_body) |gz| {
                allocator.free(gz);
                entry.gzip_body = null;
            }
        }
    }

    fn match(self: *const StaticAssetCache, path: []const u8) ?*const StaticAssetEntry {
        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) return &self.index_html;
        if (std.mem.eql(u8, path, "/app.css")) return &self.app_css;
        if (std.mem.eql(u8, path, "/router.js")) return &self.router_js;
        if (std.mem.eql(u8, path, "/app.js")) return &self.app_js;
        if (std.mem.eql(u8, path, "/ade.css")) return &self.ade_css;
        if (std.mem.eql(u8, path, "/ade/ledger.js")) return &self.ade_ledger_js;
        if (std.mem.eql(u8, path, "/ade/bridge.js")) return &self.ade_bridge_js;
        if (std.mem.eql(u8, path, "/manifest.webmanifest")) return &self.manifest;
        if (std.mem.eql(u8, path, "/sw.js")) return &self.sw_js;
        if (std.mem.eql(u8, path, "/icon.svg")) return &self.icon_svg;
        if (std.mem.eql(u8, path, "/icon-192.png")) return &self.icon_192_png;
        if (std.mem.eql(u8, path, "/icon-512.png")) return &self.icon_512_png;
        if (std.mem.eql(u8, path, "/icon-maskable-512.png")) return &self.icon_maskable_512_png;
        if (std.mem.eql(u8, path, "/terminal/ghostty-vt.wasm")) return &self.terminal_ghostty_wasm;
        if (std.mem.eql(u8, path, "/terminal/ghostty-web.js")) return &self.terminal_ghostty_js;
        if (std.mem.eql(u8, path, "/terminal/terminal-utils.mjs")) return &self.terminal_utils_mjs;
        if (std.mem.eql(u8, path, "/terminal/terminal-panel.js")) return &self.terminal_panel_js;
        return null;
    }
};

fn makeStaticEntry(
    content_type: []const u8,
    cache_control: []const u8,
    raw_body: []const u8,
    compressible: bool,
) StaticAssetEntry {
    var entry = StaticAssetEntry{
        .content_type = content_type,
        .cache_control = cache_control,
        .raw_body = raw_body,
        .gzip_body = null,
        .etag = undefined,
        .compressible = compressible,
    };
    computeStrongEtag(raw_body, &entry.etag);
    return entry;
}

fn computeStrongEtag(body: []const u8, out: *[18]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const hex_chars = "0123456789abcdef";
    out[0] = '"';
    for (digest[0..8], 0..) |b, i| {
        out[1 + i * 2] = hex_chars[b >> 4];
        out[2 + i * 2] = hex_chars[b & 0x0f];
    }
    out[17] = '"';
}

fn gzipCompressWithScratch(
    allocator: Allocator,
    comp: *std.compress.flate.Compress,
    window: []u8,
    input: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.ensureUnusedCapacity(@max(@as(usize, 4096), input.len / 4 + 64));
    comp.* = try std.compress.flate.Compress.init(&out.writer, window, .gzip, .default);
    try comp.writer.writeAll(input);
    try comp.finish();
    return out.toOwnedSlice();
}

fn acceptsGzip(req: *const HttpRequest) bool {
    const raw = req.getHeader("Accept-Encoding") orelse return false;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " \t");
        if (trimmed.len == 0) continue;
        const semi = std.mem.indexOfScalar(u8, trimmed, ';');
        const coding = std.mem.trim(u8, if (semi) |i| trimmed[0..i] else trimmed, " \t");
        if (!std.ascii.eqlIgnoreCase(coding, "gzip") and !std.ascii.eqlIgnoreCase(coding, "x-gzip")) continue;
        if (semi) |i| {
            const params = trimmed[i + 1 ..];
            var p_it = std.mem.splitScalar(u8, params, ';');
            while (p_it.next()) |param| {
                const pt = std.mem.trim(u8, param, " \t");
                if (pt.len >= 2 and (pt[0] == 'q' or pt[0] == 'Q') and pt[1] == '=') {
                    const qval = std.mem.trim(u8, pt[2..], " \t");
                    if (isZeroQuality(qval)) return false;
                }
            }
        }
        return true;
    }
    return false;
}

fn isZeroQuality(qval: []const u8) bool {
    if (qval.len == 0) return false;
    var saw_digit = false;
    for (qval) |c| {
        if (c == '.') continue;
        if (c < '0' or c > '9') return false;
        saw_digit = true;
        if (c != '0') return false;
    }
    return saw_digit;
}

fn etagMatchesIfNoneMatch(if_none_match: []const u8, etag: []const u8) bool {
    const trimmed_all = std.mem.trim(u8, if_none_match, " \t");
    if (std.mem.eql(u8, trimmed_all, "*")) return true;
    var it = std.mem.splitScalar(u8, trimmed_all, ',');
    while (it.next()) |raw_part| {
        var part = std.mem.trim(u8, raw_part, " \t");
        if (part.len >= 2 and (part[0] == 'W' or part[0] == 'w') and part[1] == '/') {
            part = part[2..];
        }
        if (std.mem.eql(u8, part, etag)) return true;
    }
    return false;
}

fn shouldKeepAlive(conn: *const ClientConn, req: *const HttpRequest) bool {
    if (conn.keep_alive_requests >= max_keep_alive_requests) return false;
    if (req.getHeader("Connection")) |conn_hdr| {
        if (headerContainsToken(conn_hdr, "close")) return false;
        if (headerContainsToken(conn_hdr, "keep-alive")) return true;
    }
    return req.http_1_1;
}

fn statusAllowsKeepAlive(status: u16) bool {
    return status != 400 and status != 413 and status != 431 and status < 500;
}

fn compactSliceHead(buf: *std.ArrayList(u8), consumed: usize) void {
    if (consumed == 0) return;
    if (consumed >= buf.items.len) {
        buf.clearRetainingCapacity();
        return;
    }
    const rem = buf.items.len - consumed;
    std.mem.copyForwards(u8, buf.items[0..rem], buf.items[consumed..]);
    buf.items.len = rem;
}

fn isSafeSpaFallbackPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (std.mem.startsWith(u8, path, "//")) return false;
    if (std.mem.eql(u8, path, "/api") or std.mem.startsWith(u8, path, "/api/")) return false;
    if (std.mem.eql(u8, path, "/ws") or std.mem.startsWith(u8, path, "/ws/")) return false;
    if (std.mem.eql(u8, path, "/prototypes") or std.mem.startsWith(u8, path, "/prototypes/")) return false;
    if (std.mem.eql(u8, path, "/__arena") or std.mem.startsWith(u8, path, "/__arena/")) return false;

    for (path) |c| {
        if (c == '\\' or c < 0x20 or c == 0x7f) return false;
    }

    var last_non_empty: []const u8 = "";
    var seg_it = std.mem.splitScalar(u8, path[1..], '/');
    while (seg_it.next()) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.indexOf(u8, seg, "%2e") != null or
            std.mem.indexOf(u8, seg, "%2E") != null or
            std.mem.indexOf(u8, seg, "%5c") != null or
            std.mem.indexOf(u8, seg, "%5C") != null)
        {
            return false;
        }
        last_non_empty = seg;
    }

    if (last_non_empty.len > 0 and std.mem.indexOfScalar(u8, last_non_empty, '.') != null) {
        return false;
    }
    return true;
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn acceptsHtmlResponse(req: *const HttpRequest) bool {
    if (req.getHeader("Sec-Fetch-Dest")) |dest| {
        const d = std.mem.trim(u8, dest, " \t");
        if (d.len > 0 and !std.ascii.eqlIgnoreCase(d, "document") and !std.ascii.eqlIgnoreCase(d, "empty")) {
            return false;
        }
    }
    const accept = req.getHeader("Accept") orelse return true;
    const trimmed = std.mem.trim(u8, accept, " \t");
    if (trimmed.len == 0) return true;
    return asciiContainsIgnoreCase(trimmed, "text/html") or
        std.mem.indexOf(u8, trimmed, "*/*") != null;
}

fn shouldServeSpaShell(req: *const HttpRequest) bool {
    if (!std.mem.eql(u8, req.method, "GET") and !std.mem.eql(u8, req.method, "HEAD")) return false;
    if (!isSafeSpaFallbackPath(req.path)) return false;
    return acceptsHtmlResponse(req);
}

const ParseOutcome = union(enum) {
    incomplete,
    bad_request,
    too_large,
    ready: HttpRequest,
};

fn httpReadLimit(buf: []const u8) usize {
    const upload_prefix_sp = "POST /api/uploads ";
    const upload_prefix_q = "POST /api/uploads?";
    if (std.mem.startsWith(u8, buf, upload_prefix_sp) or std.mem.startsWith(u8, buf, upload_prefix_q)) {
        return max_http_header_bytes + max_upload_body_bytes + 64;
    }
    if (buf.len < upload_prefix_sp.len and
        (std.mem.startsWith(u8, upload_prefix_sp, buf) or std.mem.startsWith(u8, upload_prefix_q, buf)))
    {
        return max_http_header_bytes + max_upload_body_bytes + 64;
    }
    return max_http_header_bytes + max_http_body_bytes + 64;
}

fn sanitizeMimeHeader(raw: []const u8) ?[]const u8 {
    const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const trimmed = std.mem.trim(u8, raw[0..semi], " \t");
    if (trimmed.len < 3 or trimmed.len > 128) return null;
    const slash = std.mem.indexOfScalar(u8, trimmed, '/') orelse return null;
    if (slash == 0 or slash + 1 >= trimmed.len) return null;
    if (std.mem.indexOfScalar(u8, trimmed[slash + 1 ..], '/') != null) return null;
    for (trimmed) |c| {
        if (c == '/') continue;
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-' or c == '_')) return null;
    }
    return trimmed;
}

fn inferMimeFromFilename(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, ".md")) return "text/markdown";
    if (std.ascii.eqlIgnoreCase(ext, ".csv")) return "text/csv";
    if (std.ascii.eqlIgnoreCase(ext, ".txt") or std.ascii.eqlIgnoreCase(ext, ".log")) return "text/plain";
    return "application/octet-stream";
}

fn inferExtensionFromMime(mime: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(mime, "image/png")) return ".png";
    if (std.ascii.eqlIgnoreCase(mime, "image/jpeg")) return ".jpg";
    if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return ".webp";
    if (std.ascii.eqlIgnoreCase(mime, "image/gif")) return ".gif";
    if (std.ascii.eqlIgnoreCase(mime, "image/svg+xml")) return ".svg";
    if (std.ascii.eqlIgnoreCase(mime, "text/html")) return ".html";
    if (std.ascii.eqlIgnoreCase(mime, "application/pdf")) return ".pdf";
    if (std.ascii.eqlIgnoreCase(mime, "application/json")) return ".json";
    if (std.ascii.eqlIgnoreCase(mime, "text/markdown")) return ".md";
    if (std.ascii.eqlIgnoreCase(mime, "text/csv")) return ".csv";
    if (std.ascii.eqlIgnoreCase(mime, "text/plain")) return ".txt";
    return ".bin";
}

fn safeDownloadMimeForFilename(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, ".txt") or
        std.ascii.eqlIgnoreCase(ext, ".log") or
        std.ascii.eqlIgnoreCase(ext, ".md") or
        std.ascii.eqlIgnoreCase(ext, ".csv"))
    {
        return "text/plain; charset=utf-8";
    }
    return "application/octet-stream";
}

fn parseHttpHeadersOnly(buf: []const u8) ?HttpRequest {
    const header_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    if (header_end > max_http_header_bytes) return null;
    const header_block = buf[0..header_end];
    const first_crlf = std.mem.indexOf(u8, header_block, "\r\n") orelse header_block.len;
    const req_line = header_block[0..first_crlf];

    var line_it = std.mem.splitScalar(u8, req_line, ' ');
    const method = line_it.next() orelse return null;
    const target = line_it.next() orelse return null;
    const version = line_it.next() orelse return null;
    if (line_it.next() != null) return null;
    if (method.len == 0 or target.len == 0 or target[0] != '/') return null;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return null;

    const q_pos = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..q_pos];

    var req = HttpRequest{
        .method = method,
        .target = target,
        .path = path,
        .headers = undefined,
        .header_count = 0,
        .body = "",
        .total_consumed = 0,
    };

    if (first_crlf < header_block.len) {
        var hdr_it = std.mem.splitSequence(u8, header_block[first_crlf + 2 ..], "\r\n");
        while (hdr_it.next()) |line| {
            if (line.len == 0) continue;
            if (req.header_count >= max_headers) return null;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (name.len == 0) return null;
            req.headers[req.header_count] = .{ .name = name, .value = value };
            req.header_count += 1;
        }
    }
    return req;
}

fn parseHttpRequest(buf: []const u8) ParseOutcome {
    const header_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .incomplete;
    if (header_end > max_http_header_bytes) return .too_large;

    const header_block = buf[0..header_end];
    const first_crlf = std.mem.indexOf(u8, header_block, "\r\n") orelse header_block.len;
    const req_line = header_block[0..first_crlf];

    var line_it = std.mem.splitScalar(u8, req_line, ' ');
    const method = line_it.next() orelse return .bad_request;
    const target = line_it.next() orelse return .bad_request;
    const version = line_it.next() orelse return .bad_request;
    if (line_it.next() != null) return .bad_request;
    if (method.len == 0 or target.len == 0 or target[0] != '/') return .bad_request;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return .bad_request;

    const q_pos = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..q_pos];
    const body_limit: usize = if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/uploads"))
        max_upload_body_bytes
    else
        max_http_body_bytes;

    var req = HttpRequest{
        .method = method,
        .target = target,
        .path = path,
        .http_1_1 = std.mem.eql(u8, version, "HTTP/1.1"),
        .headers = undefined,
        .header_count = 0,
        .body = "",
        .total_consumed = 0,
    };

    var content_length: usize = 0;
    var has_content_length = false;

    if (first_crlf < header_block.len) {
        var hdr_it = std.mem.splitSequence(u8, header_block[first_crlf + 2 ..], "\r\n");
        while (hdr_it.next()) |line| {
            if (line.len == 0) continue;
            if (req.header_count >= max_headers) return .bad_request;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return .bad_request;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (name.len == 0) return .bad_request;
            req.headers[req.header_count] = .{ .name = name, .value = value };
            req.header_count += 1;

            if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                return .bad_request;
            }
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                if (has_content_length) return .bad_request;
                has_content_length = true;
                content_length = std.fmt.parseInt(usize, value, 10) catch return .bad_request;
                if (content_length > body_limit) return .too_large;
            }
        }
    }

    const body_start = header_end + 4;
    if (buf.len < body_start + content_length) return .incomplete;

    req.body = buf[body_start .. body_start + content_length];
    req.total_consumed = body_start + content_length;
    return .{ .ready = req };
}

fn extractCookieValue(cookie_header: []const u8, wanted_name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cookie_header, ';');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        const value = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (std.mem.eql(u8, name, wanted_name)) return value;
    }
    return null;
}

fn isForwardedHttps(req: *const HttpRequest) bool {
    const val = req.getHeader("X-Forwarded-Proto") orelse return false;
    var it = std.mem.splitScalar(u8, val, ',');
    const first = std.mem.trim(u8, it.next() orelse "", " \t");
    if (std.ascii.eqlIgnoreCase(first, "https")) return true;
    if (std.ascii.eqlIgnoreCase(first, "wss")) {
        if (req.getHeader("Upgrade")) |upg| {
            return std.ascii.eqlIgnoreCase(std.mem.trim(u8, upg, " \t"), "websocket");
        }
    }
    return false;
}

const Authority = struct {
    host: []const u8,
    port: ?u16,
};

fn parseAuthority(raw: []const u8) ?Authority {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfAny(u8, trimmed, "@ \t\r\n") != null) return null;
    if (trimmed[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, trimmed, ']') orelse return null;
        const host = trimmed[0 .. close_bracket + 1];
        const rest = trimmed[close_bracket + 1 ..];
        if (rest.len == 0) return .{ .host = host, .port = null };
        if (rest[0] != ':') return null;
        const port = std.fmt.parseInt(u16, rest[1..], 10) catch return null;
        return .{ .host = host, .port = port };
    }
    if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
        const host = trimmed[0..colon];
        if (host.len == 0) return null;
        const port = std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch return null;
        return .{ .host = host, .port = port };
    }
    return .{ .host = trimmed, .port = null };
}

fn firstForwardedValue(raw: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, raw, ',');
    const first = std.mem.trim(u8, it.next() orelse "", " \t");
    if (first.len == 0) return null;
    return first;
}

fn checkSameOrigin(req: *const HttpRequest, trust_forwarded: bool) bool {
    const origin_hdr = req.getHeader("Origin") orelse return true;

    const origin = std.mem.trim(u8, origin_hdr, " \t");
    var origin_default_port: u16 = 80;
    var origin_is_https = false;
    var after_scheme: []const u8 = undefined;
    if (std.ascii.startsWithIgnoreCase(origin, "http://")) {
        origin_default_port = 80;
        origin_is_https = false;
        after_scheme = origin["http://".len..];
    } else if (std.ascii.startsWithIgnoreCase(origin, "https://")) {
        origin_default_port = 443;
        origin_is_https = true;
        after_scheme = origin["https://".len..];
    } else {
        return false;
    }

    const forwarded_https = trust_forwarded and isForwardedHttps(req);
    if (forwarded_https and !origin_is_https) return false;

    const target_host_hdr = blk: {
        if (trust_forwarded) {
            if (req.getHeader("X-Forwarded-Host")) |xfh| {
                if (firstForwardedValue(xfh)) |first| break :blk first;
            }
        }
        break :blk req.getHeader("Host") orelse return false;
    };

    const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
    const origin_auth = parseAuthority(after_scheme[0..slash]) orelse return false;
    const host_auth = parseAuthority(target_host_hdr) orelse return false;

    if (!std.ascii.eqlIgnoreCase(origin_auth.host, host_auth.host)) return false;

    const req_default_port: u16 = if (forwarded_https) 443 else 80;
    const origin_port = origin_auth.port orelse origin_default_port;
    const host_port = host_auth.port orelse req_default_port;
    return origin_port == host_port;
}

fn restSurfaceActor(req: *const HttpRequest) control_socket.SurfaceActor {
    const kind = daemon_hub.SurfaceKind.inferFromUserAgent(req.getHeader("User-Agent"));
    const header_label = req.getHeader("X-Simplex-Surface-Label");
    const label = if (header_label) |hl|
        (if (std.mem.trim(u8, hl, " \t").len > 0) std.mem.trim(u8, hl, " \t") else kind.defaultLabel())
    else
        kind.defaultLabel();
    const header_cid = req.getHeader("X-Simplex-Client-Id");
    const cid = if (header_cid) |hc|
        (if (std.mem.trim(u8, hc, " \t").len > 0) std.mem.trim(u8, hc, " \t") else "web-rest")
    else
        "web-rest";
    return .{
        .client_id = cid,
        .surface_kind = @tagName(kind),
        .surface_label = label,
    };
}

pub fn isLoopbackPeerIp(ip: [16]u8) bool {
    const ipv4_mapped_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, ip[0..12], &ipv4_mapped_prefix)) {
        return ip[12] == 127;
    }
    const ipv6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    return std.mem.eql(u8, &ip, &ipv6_loopback);
}

pub fn parseForwardedClientIp(xff: []const u8) ?[]const u8 {
    const first = firstForwardedValue(xff) orelse return null;
    const unwrapped = if (first.len >= 2 and first[0] == '[' and first[first.len - 1] == ']')
        first[1 .. first.len - 1]
    else
        first;
    if (unwrapped.len == 0) return null;
    _ = std.Io.net.IpAddress.parse(unwrapped, 0) catch return null;
    return unwrapped;
}

pub fn normalizeCfAccessTeamDomain(allocator: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var host = trimmed;
    if (std.ascii.startsWithIgnoreCase(host, "https://")) {
        host = host["https://".len..];
    } else if (std.mem.indexOf(u8, host, "://") != null) {
        return null;
    }

    host = std.mem.trimEnd(u8, host, "/");
    if (host.len == 0 or host.len > 253) return null;
    if (host[0] == '.' or host[host.len - 1] == '.' or host[0] == '-' or host[host.len - 1] == '-') return null;

    var has_dot = false;
    var prev_dot = false;
    for (host) |c| {
        const is_valid = std.ascii.isAlphanumeric(c) or c == '-' or c == '.';
        if (!is_valid) return null;
        if (c == '.') {
            if (prev_dot) return null;
            has_dot = true;
            prev_dot = true;
        } else {
            prev_dot = false;
        }
    }
    if (!has_dot) return null;

    const out = try allocator.alloc(u8, "https://".len + host.len);
    @memcpy(out[0.."https://".len], "https://");
    for (host, 0..) |c, idx| {
        out["https://".len + idx] = std.ascii.toLower(c);
    }
    return out;
}

fn extractCloudflareAccessJwt(req: *const HttpRequest) ?[]const u8 {
    if (req.getHeader("Cf-Access-Jwt-Assertion")) |raw_hdr| {
        const trimmed = std.mem.trim(u8, raw_hdr, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    if (req.getCookie("CF_Authorization")) |raw_cookie| {
        const trimmed = std.mem.trim(u8, raw_cookie, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

fn decodeBase64UrlAlloc(allocator: Allocator, encoded: []const u8, max_decoded: usize) Allocator.Error!?[]u8 {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const decoded_len = decoder.calcSizeForSlice(encoded) catch return null;
    if (decoded_len > max_decoded) return null;
    const out = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(out);
    decoder.decode(out, encoded) catch {
        allocator.free(out);
        return null;
    };
    return out;
}

fn stripLeadingZeros(bytes: []const u8) []const u8 {
    var i: usize = 0;
    while (i < bytes.len and bytes[i] == 0) : (i += 1) {}
    return bytes[i..];
}

fn cfAccessAudMatches(aud_val: std.json.Value, expected_aud: []const u8) bool {
    switch (aud_val) {
        .string => |s| return std.mem.eql(u8, s, expected_aud),
        .array => |arr| {
            if (arr.items.len == 0) return false;
            var matched = false;
            for (arr.items) |item| {
                switch (item) {
                    .string => |s| {
                        if (std.mem.eql(u8, s, expected_aud)) matched = true;
                    },
                    else => return false,
                }
            }
            return matched;
        },
        else => return false,
    }
}

fn parseJwtNumericDate(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |v| v,
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk null;
            if (f < -9007199254740992.0 or f > 9007199254740992.0) break :blk null;
            break :blk @intFromFloat(@floor(f));
        },
        else => null,
    };
}

fn findCfAccessKey(keys: []const CfAccessJwk, kid: []const u8) ?*const CfAccessJwk {
    for (keys) |*k| {
        if (std.mem.eql(u8, k.kid, kid)) return k;
    }
    return null;
}

pub fn freeCfAccessJwks(allocator: Allocator, keys: []CfAccessJwk) void {
    for (keys) |*k| k.deinit(allocator);
    if (keys.len > 0) allocator.free(keys);
}

pub fn parseCfAccessJwks(allocator: Allocator, body: []const u8) Allocator.Error![]CfAccessJwk {
    if (body.len == 0 or body.len > cf_access_max_jwks_bytes) return &.{};

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return &.{};
    defer parsed.deinit();

    const root_obj = switch (parsed.value) {
        .object => |obj| obj,
        else => return &.{},
    };
    const keys_val = root_obj.get("keys") orelse return &.{};
    const keys_arr = switch (keys_val) {
        .array => |arr| arr,
        else => return &.{},
    };

    var out: std.ArrayList(CfAccessJwk) = .empty;
    errdefer {
        for (out.items) |*k| k.deinit(allocator);
        out.deinit(allocator);
    }

    for (keys_arr.items) |item| {
        if (out.items.len >= cf_access_max_cached_keys) break;
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const kty = switch (obj.get("kty") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!std.mem.eql(u8, kty, "RSA")) continue;

        if (obj.get("alg")) |alg_val| {
            const alg = switch (alg_val) {
                .string => |s| s,
                else => continue,
            };
            if (!std.mem.eql(u8, alg, "RS256")) continue;
        }
        if (obj.get("use")) |use_val| {
            const use = switch (use_val) {
                .string => |s| s,
                else => continue,
            };
            if (!std.mem.eql(u8, use, "sig")) continue;
        }

        const kid = switch (obj.get("kid") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (kid.len == 0 or kid.len > 256) continue;

        const n_b64 = switch (obj.get("n") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const e_b64 = switch (obj.get("e") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (n_b64.len == 0 or e_b64.len == 0) continue;

        const n_raw = (try decodeBase64UrlAlloc(allocator, n_b64, 520)) orelse continue;
        defer allocator.free(n_raw);
        const e_raw = (try decodeBase64UrlAlloc(allocator, e_b64, 16)) orelse continue;
        defer allocator.free(e_raw);

        const n_trimmed = stripLeadingZeros(n_raw);
        const e_trimmed = stripLeadingZeros(e_raw);
        if (n_trimmed.len != 256 and n_trimmed.len != 384 and n_trimmed.len != 512) continue;
        if (e_trimmed.len == 0 or e_trimmed.len > 4) continue;

        _ = std.crypto.Certificate.rsa.PublicKey.fromBytes(e_trimmed, n_trimmed) catch continue;

        const kid_copy = try allocator.dupe(u8, kid);
        errdefer allocator.free(kid_copy);
        const mod_copy = try allocator.dupe(u8, n_trimmed);
        errdefer allocator.free(mod_copy);
        const exp_copy = try allocator.dupe(u8, e_trimmed);
        errdefer allocator.free(exp_copy);

        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(.{
            .kid = kid_copy,
            .modulus = mod_copy,
            .exponent = exp_copy,
        });
    }

    return out.toOwnedSlice(allocator);
}

fn verifyRs256Signature(
    modulus: []const u8,
    exponent: []const u8,
    signing_input: []const u8,
    sig_bytes: []const u8,
) bool {
    if (sig_bytes.len != modulus.len) return false;
    switch (modulus.len) {
        inline 256, 384, 512 => |modulus_len| {
            const public_key = std.crypto.Certificate.rsa.PublicKey.fromBytes(exponent, modulus) catch return false;
            std.crypto.Certificate.rsa.PKCS1v1_5Signature.verify(
                modulus_len,
                sig_bytes[0..modulus_len],
                signing_input,
                public_key,
                std.crypto.hash.sha2.Sha256,
            ) catch return false;
            return true;
        },
        else => return false,
    }
}

fn defaultFetchCfAccessJwks(allocator: Allocator, io: Io, jwks_url: []const u8) ?[]u8 {
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    const buf = allocator.alloc(u8, cf_access_max_jwks_bytes) catch return null;
    defer allocator.free(buf);
    var response_writer = std.Io.Writer.fixed(buf);

    const fetch_result = client.fetch(.{
        .location = .{ .url = jwks_url },
        .method = .GET,
        .response_writer = &response_writer,
    }) catch return null;

    if (fetch_result.status != .ok) return null;
    const body = response_writer.buffered();
    if (body.len == 0) return null;
    return allocator.dupe(u8, body) catch null;
}

fn tailscaleCliCandidates() []const []const u8 {
    if (builtin.os.tag.isDarwin()) {
        return &.{
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
        };
    }
    return &.{
        "tailscale",
        "/usr/bin/tailscale",
        "/usr/local/bin/tailscale",
    };
}

fn runTailscaleCli(allocator: Allocator, io: Io, subargs: []const []const u8) ?[]u8 {
    var argv_buf: [8][]const u8 = undefined;
    if (subargs.len + 1 > argv_buf.len) return null;
    for (subargs, 0..) |arg, idx| {
        argv_buf[idx + 1] = arg;
    }
    for (tailscaleCliCandidates()) |bin| {
        argv_buf[0] = bin;
        const result = std.process.run(allocator, io, .{
            .argv = argv_buf[0 .. subargs.len + 1],
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(16 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return null,
        };
        allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            allocator.free(result.stdout);
            return null;
        }
        return result.stdout;
    }
    return null;
}

pub fn parseTailscaleWhoisLogin(allocator: Allocator, json_bytes: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const profile = parsed.value.object.get("UserProfile") orelse return null;
    if (profile != .object) return null;
    const login_val = profile.object.get("LoginName") orelse return null;
    if (login_val != .string) return null;
    const trimmed = std.mem.trim(u8, login_val.string, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

fn defaultTailscaleWhois(allocator: Allocator, io: Io, client_ip: []const u8) ?[]u8 {
    _ = std.Io.net.IpAddress.parse(client_ip, 0) catch return null;
    const stdout = runTailscaleCli(allocator, io, &.{ "whois", "--json", client_ip }) orelse return null;
    defer allocator.free(stdout);
    return parseTailscaleWhoisLogin(allocator, stdout);
}

pub fn parsePortFromWebUrl(url: []const u8) ?u16 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const after_scheme = if (std.ascii.startsWithIgnoreCase(trimmed, "http://"))
        trimmed["http://".len..]
    else if (std.ascii.startsWithIgnoreCase(trimmed, "https://"))
        trimmed["https://".len..]
    else
        return null;
    const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
    const auth = parseAuthority(after_scheme[0..slash]) orelse return null;
    return auth.port;
}

pub fn parseTailscaleServeUrl(allocator: Allocator, json_bytes: []const u8, local_port: u16) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const web_val = parsed.value.object.get("Web") orelse return null;
    if (web_val != .object) return null;

    var port_suffix_buf: [16]u8 = undefined;
    const port_suffix = std.fmt.bufPrint(&port_suffix_buf, ":{d}", .{local_port}) catch return null;

    var web_it = web_val.object.iterator();
    while (web_it.next()) |host_entry| {
        const host_port = host_entry.key_ptr.*;
        if (host_entry.value_ptr.* != .object) continue;
        const handlers = host_entry.value_ptr.object.get("Handlers") orelse continue;
        if (handlers != .object) continue;

        var h_it = handlers.object.iterator();
        while (h_it.next()) |handler_entry| {
            const mount_path = handler_entry.key_ptr.*;
            if (handler_entry.value_ptr.* != .object) continue;
            const proxy_val = handler_entry.value_ptr.object.get("Proxy") orelse continue;
            if (proxy_val != .string) continue;
            const proxy = std.mem.trimEnd(u8, std.mem.trim(u8, proxy_val.string, " \t"), "/");
            const matches_target = std.mem.endsWith(u8, proxy, port_suffix) and
                (std.mem.indexOf(u8, proxy, "127.0.0.1") != null or
                    std.mem.indexOf(u8, proxy, "localhost") != null or
                    std.mem.indexOf(u8, proxy, "[::1]") != null);
            if (!matches_target) continue;

            const auth = parseAuthority(host_port) orelse continue;
            const clean_mount = if (std.mem.eql(u8, mount_path, "/")) "" else mount_path;
            if (auth.port == null or auth.port.? == 443) {
                return std.fmt.allocPrint(allocator, "https://{s}{s}", .{ auth.host, clean_mount }) catch null;
            }
            return std.fmt.allocPrint(allocator, "https://{s}:{d}{s}", .{ auth.host, auth.port.?, clean_mount }) catch null;
        }
    }
    return null;
}

pub fn detectTailscaleServeUrl(allocator: Allocator, io: Io, local_port: u16) ?[]u8 {
    const stdout = runTailscaleCli(allocator, io, &.{ "serve", "status", "--json" }) orelse return null;
    defer allocator.free(stdout);
    return parseTailscaleServeUrl(allocator, stdout, local_port);
}

fn headerContainsToken(header_val: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, header_val, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

pub fn computeWsAcceptKey(client_key: []const u8, out: *[28]u8) void {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(client_key);
    hasher.update(ws_magic_guid);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

fn isPingMessage(obj: std.json.ObjectMap) bool {
    if (obj.get("type")) |v| {
        if (v == .string and std.mem.eql(u8, v.string, "ping")) return true;
    }
    if (obj.get("op")) |v| {
        if (v == .string and std.mem.eql(u8, v.string, "ping")) return true;
    }
    return false;
}

fn urlDecodeAlloc(allocator: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%') {
            if (i + 2 >= input.len) return error.InvalidEncoding;
            const hi = hexNibble(input[i + 1]) orelse return error.InvalidEncoding;
            const lo = hexNibble(input[i + 2]) orelse return error.InvalidEncoding;
            const b = (hi << 4) | lo;
            if (b == 0) return error.InvalidEncoding;
            try out.append(allocator, b);
            i += 3;
        } else {
            if (input[i] == 0) return error.InvalidEncoding;
            try out.append(allocator, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn extractPeerIp(storage: *const std.posix.sockaddr.storage) [16]u8 {
    var ip: [16]u8 = std.mem.zeroes([16]u8);
    if (storage.family == std.posix.AF.INET) {
        const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(storage));
        ip[10] = 0xff;
        ip[11] = 0xff;
        @memcpy(ip[12..16], std.mem.asBytes(&sin.addr));
    } else if (storage.family == std.posix.AF.INET6) {
        const sin6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(storage));
        ip = sin6.addr;
    }
    return ip;
}

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
    }
}

fn setCloseOnExec(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.posix.F.SETFD, flags | std.posix.FD_CLOEXEC);
    }
}

fn disableSigpipe(fd: std.posix.fd_t) void {
    if (builtin.os.tag.isDarwin()) {
        const enable: c_int = 1;
        _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, &enable, @sizeOf(c_int));
    }
}

fn setTcpNoDelay(fd: std.posix.fd_t) void {
    const enable: c_int = 1;
    _ = std.c.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &enable, @sizeOf(c_int));
}

const TestHttpResponse = struct {
    status: u16,
    headers_raw: []u8,
    body: []u8,

    fn deinit(self: TestHttpResponse, allocator: Allocator) void {
        allocator.free(self.headers_raw);
        allocator.free(self.body);
    }

    fn headerValue(self: *const TestHttpResponse, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        _ = it.next();
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const k = std.mem.trim(u8, line[0..colon], " \t");
            const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(k, name)) return v;
        }
        return null;
    }
};

fn testConnectTcp(io: Io, port: u16) !std.Io.net.Stream {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    return addr.connect(io, .{ .mode = .stream });
}

fn testWriteAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.c.send(fd, data[written..].ptr, data.len - written, std.posix.MSG.NOSIGNAL);
        if (rc > 0) {
            written += @intCast(rc);
        } else if (rc < 0 and std.c.errno(rc) == .INTR) {
            continue;
        } else {
            return error.WriteFailed;
        }
    }
}

fn testReadSomeFd(fd: std.posix.fd_t, out: []u8, timeout_ms: i32) !usize {
    var pfd = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = try std.posix.poll(&pfd, timeout_ms);
    if (ready == 0) return error.TimedOut;
    while (true) {
        const rc = std.c.recv(fd, out.ptr, out.len, 0);
        if (rc >= 0) return @intCast(rc);
        if (std.c.errno(rc) == .INTR) continue;
        return error.ReadFailed;
    }
}

fn testReadHttpResponseFromFd(allocator: Allocator, fd: std.posix.fd_t, is_head: bool) !TestHttpResponse {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    var expected_total: ?usize = null;
    while (true) {
        if (expected_total) |exp| {
            if (buf.items.len >= exp) break;
        }
        const n = testReadSomeFd(fd, &tmp, 5_000) catch |err| {
            if (buf.items.len > 0) break;
            return err;
        };
        if (n == 0) break;
        try buf.appendSlice(allocator, tmp[0..n]);
        if (expected_total == null) {
            if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |sep| {
                const hdrs = buf.items[0..sep];
                const first_crlf = std.mem.indexOf(u8, hdrs, "\r\n") orelse hdrs.len;
                var parts = std.mem.splitScalar(u8, hdrs[0..first_crlf], ' ');
                _ = parts.next();
                const st_str = parts.next() orelse "0";
                const st = std.fmt.parseInt(u16, st_str, 10) catch 0;
                if (is_head or st == 204 or st == 304) {
                    expected_total = sep + 4;
                } else {
                    var cl: ?usize = null;
                    var hit = std.mem.splitSequence(u8, hdrs, "\r\n");
                    _ = hit.next();
                    while (hit.next()) |line| {
                        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                        const k = std.mem.trim(u8, line[0..colon], " \t");
                        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
                        if (std.ascii.eqlIgnoreCase(k, "Content-Length")) {
                            cl = std.fmt.parseInt(usize, v, 10) catch null;
                            break;
                        }
                    }
                    if (cl) |len| {
                        expected_total = sep + 4 + len;
                    }
                }
            }
        }
    }

    const sep = std.mem.indexOf(u8, buf.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const headers_raw = try allocator.dupe(u8, buf.items[0..sep]);
    errdefer allocator.free(headers_raw);
    const body_end = if (expected_total) |exp| @min(buf.items.len, exp) else buf.items.len;
    const body = try allocator.dupe(u8, buf.items[sep + 4 .. body_end]);
    errdefer allocator.free(body);

    const first_crlf = std.mem.indexOf(u8, headers_raw, "\r\n") orelse headers_raw.len;
    const status_line = headers_raw[0..first_crlf];
    var parts = std.mem.splitScalar(u8, status_line, ' ');
    _ = parts.next() orelse return error.InvalidHttpResponse;
    const status_str = parts.next() orelse return error.InvalidHttpResponse;
    const status = try std.fmt.parseInt(u16, status_str, 10);

    return .{
        .status = status,
        .headers_raw = headers_raw,
        .body = body,
    };
}

fn testHttpRequest(allocator: Allocator, io: Io, port: u16, raw_req: []const u8) !TestHttpResponse {
    var stream = try testConnectTcp(io, port);
    defer stream.close(io);
    const fd = stream.socket.handle;
    try testWriteAllFd(fd, raw_req);
    const is_head = std.mem.startsWith(u8, raw_req, "HEAD ");
    return testReadHttpResponseFromFd(allocator, fd, is_head);
}

const TestWsClient = struct {
    allocator: Allocator,
    io: Io,
    stream: std.Io.net.Stream,
    read_buf: std.ArrayList(u8) = .empty,

    fn connect(allocator: Allocator, io: Io, port: u16, extra_headers: []const u8) !TestWsClient {
        return connectPath(allocator, io, port, "/ws", extra_headers);
    }

    fn connectPath(allocator: Allocator, io: Io, port: u16, path: []const u8, extra_headers: []const u8) !TestWsClient {
        var stream = try testConnectTcp(io, port);
        errdefer stream.close(io);

        const key = "dGhlIHNhbXBsZSBub25jZQ==";
        const req = try std.fmt.allocPrint(
            allocator,
            "GET {s} HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n" ++
                "{s}\r\n",
            .{ path, port, key, extra_headers },
        );
        defer allocator.free(req);
        try testWriteAllFd(stream.socket.handle, req);

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        var tmp: [4096]u8 = undefined;
        var sep_opt: ?usize = null;
        while (sep_opt == null) {
            const n = try testReadSomeFd(stream.socket.handle, &tmp, 5_000);
            if (n == 0) return error.UnexpectedEof;
            try buf.appendSlice(allocator, tmp[0..n]);
            sep_opt = std.mem.indexOf(u8, buf.items, "\r\n\r\n");
        }
        const sep = sep_opt.?;
        const hdrs = buf.items[0..sep];
        if (!std.mem.startsWith(u8, hdrs, "HTTP/1.1 101 ")) return error.HandshakeRejected;
        if (std.mem.indexOf(u8, hdrs, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") == null) {
            return error.InvalidWsAccept;
        }

        const rem = buf.items.len - (sep + 4);
        if (rem > 0) {
            std.mem.copyForwards(u8, buf.items[0..rem], buf.items[sep + 4 ..]);
        }
        buf.items.len = rem;

        return .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .read_buf = buf,
        };
    }

    fn close(self: *TestWsClient) void {
        self.stream.close(self.io);
        self.read_buf.deinit(self.allocator);
    }

    fn sendMaskedFrame(self: *TestWsClient, fin: bool, opcode: u8, payload: []const u8) !void {
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);
        const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
        try frame.append(self.allocator, (if (fin) @as(u8, 0x80) else 0) | (opcode & 0x0f));
        if (payload.len < 126) {
            try frame.append(self.allocator, 0x80 | @as(u8, @intCast(payload.len)));
        } else {
            try frame.append(self.allocator, 0x80 | 126);
            var len_bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &len_bytes, @intCast(payload.len), .big);
            try frame.appendSlice(self.allocator, &len_bytes);
        }
        try frame.appendSlice(self.allocator, &mask);
        for (payload, 0..) |b, idx| {
            try frame.append(self.allocator, b ^ mask[idx & 3]);
        }
        try testWriteAllFd(self.stream.socket.handle, frame.items);
    }

    fn sendText(self: *TestWsClient, text: []const u8) !void {
        try self.sendMaskedFrame(true, 0x1, text);
    }

    const Frame = struct {
        opcode: u8,
        payload: []u8,

        fn deinit(self: Frame, allocator: Allocator) void {
            allocator.free(self.payload);
        }
    };

    fn readFrame(self: *TestWsClient, timeout_ms: i32) !Frame {
        var tmp: [4096]u8 = undefined;
        while (true) {
            if (self.read_buf.items.len >= 2) {
                const b0 = self.read_buf.items[0];
                const b1 = self.read_buf.items[1];
                const opcode = b0 & 0x0f;
                const len7: u64 = b1 & 0x7f;
                var hdr_len: usize = 2;
                var plen: u64 = len7;
                var ready = true;
                if (len7 == 126) {
                    if (self.read_buf.items.len < 4) {
                        ready = false;
                    } else {
                        plen = std.mem.readInt(u16, self.read_buf.items[2..4], .big);
                        hdr_len = 4;
                    }
                } else if (len7 == 127) {
                    if (self.read_buf.items.len < 10) {
                        ready = false;
                    } else {
                        plen = std.mem.readInt(u64, self.read_buf.items[2..10], .big);
                        hdr_len = 10;
                    }
                }
                const total = hdr_len + @as(usize, @intCast(plen));
                if (ready and self.read_buf.items.len >= total) {
                    const copy = try self.allocator.dupe(u8, self.read_buf.items[hdr_len..total]);
                    const rem = self.read_buf.items.len - total;
                    if (rem > 0) {
                        std.mem.copyForwards(u8, self.read_buf.items[0..rem], self.read_buf.items[total..]);
                    }
                    self.read_buf.items.len = rem;
                    return .{ .opcode = opcode, .payload = copy };
                }
            }
            const n = try testReadSomeFd(self.stream.socket.handle, &tmp, timeout_ms);
            if (n == 0) return error.UnexpectedEof;
            try self.read_buf.appendSlice(self.allocator, tmp[0..n]);
        }
    }

    fn readUntilEventType(self: *TestWsClient, wanted_type: []const u8, max_frames: usize) ![]u8 {
        var count: usize = 0;
        while (count < max_frames) : (count += 1) {
            const frame = try self.readFrame(5_000);
            if (frame.opcode != 0x1) {
                frame.deinit(self.allocator);
                continue;
            }
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, frame.payload, .{}) catch {
                frame.deinit(self.allocator);
                continue;
            };
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("type")) |tv| {
                    if (tv == .string and std.mem.eql(u8, tv.string, wanted_type)) {
                        return frame.payload;
                    }
                }
            }
            frame.deinit(self.allocator);
        }
        return error.EventNotReceived;
    }
};

test "web token resolution persists 0600 hex token and daemon.json excludes token" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();

    const tok1 = try resolveOrCreateToken(allocator, io, &env_map, null, dir_path);
    defer allocator.free(tok1);
    try std.testing.expectEqual(@as(usize, 64), tok1.len);

    const token_path = try webTokenPathForDir(allocator, dir_path);
    defer allocator.free(token_path);
    const stat = try std.Io.Dir.statFile(tmp.dir, io, token_file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);

    const tok2 = try resolveOrCreateToken(allocator, io, &env_map, null, dir_path);
    defer allocator.free(tok2);
    try std.testing.expectEqualStrings(tok1, tok2);

    const cfg_tok = try resolveOrCreateToken(allocator, io, &env_map, "config-secret", dir_path);
    defer allocator.free(cfg_tok);
    try std.testing.expectEqualStrings("config-secret", cfg_tok);

    try env_map.put("SIMPLEX_WEB_TOKEN", "env-secret");
    const env_tok = try resolveOrCreateToken(allocator, io, &env_map, "config-secret", dir_path);
    defer allocator.free(env_tok);
    try std.testing.expectEqualStrings("env-secret", env_tok);

    try writeDaemonJson(allocator, io, dir_path, 1234, 5678, "/tmp/control.sock", "http://127.0.0.1:8420");
    const daemon_path = try daemonJsonPathForDir(allocator, dir_path);
    defer allocator.free(daemon_path);
    const raw_daemon = try readFileAbsoluteAlloc(allocator, io, daemon_path, 4096);
    defer allocator.free(raw_daemon);
    try std.testing.expect(std.mem.indexOf(u8, raw_daemon, "http://127.0.0.1:8420") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw_daemon, tok1) == null);

    const read_url = (try readDaemonWebUrl(allocator, io, dir_path)).?;
    defer allocator.free(read_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8420", read_url);

    const pairing = try formatPairingUrl(allocator, read_url, tok1);
    defer allocator.free(pairing);
    const expected_prefix = "http://127.0.0.1:8420/#token=";
    try std.testing.expect(std.mem.startsWith(u8, pairing, expected_prefix));
    try std.testing.expectEqualStrings(tok1, pairing[expected_prefix.len..]);
}

test "web server serves public PWA shell assets with strict security headers and enforces auth and CSWSH" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const ctrl = runner.controlServer().?;
    const token = "test-secret-token-0123456789abcdef";
    const web = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer web.stop();
    const port = web.boundPort();
    try std.testing.expect(port > 0);

    const assets = [_]struct { path: []const u8, mime: []const u8 }{
        .{ .path = "/", .mime = "text/html; charset=utf-8" },
        .{ .path = "/index.html", .mime = "text/html; charset=utf-8" },
        .{ .path = "/app.css", .mime = "text/css; charset=utf-8" },
        .{ .path = "/router.js", .mime = "application/javascript; charset=utf-8" },
        .{ .path = "/app.js", .mime = "application/javascript; charset=utf-8" },
        .{ .path = "/manifest.webmanifest", .mime = "application/manifest+json" },
        .{ .path = "/sw.js", .mime = "application/javascript; charset=utf-8" },
        .{ .path = "/icon.svg", .mime = "image/svg+xml" },
    };
    for (assets) |asset| {
        const req = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ asset.path, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings(asset.mime, resp.headerValue("Content-Type").?);
        try std.testing.expectEqualStrings("nosniff", resp.headerValue("X-Content-Type-Options").?);
        try std.testing.expectEqualStrings("no-referrer", resp.headerValue("Referrer-Policy").?);
        try std.testing.expectEqualStrings("DENY", resp.headerValue("X-Frame-Options").?);
        try std.testing.expect(std.mem.indexOf(u8, resp.headerValue("Content-Security-Policy").?, "default-src 'self'") != null);
        if (std.mem.eql(u8, asset.path, "/sw.js")) {
            try std.testing.expectEqualStrings("no-cache", resp.headerValue("Cache-Control").?);
        }
        try std.testing.expect(resp.body.len > 0);
    }

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/snapshot?token={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ token, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const body = "{\"id\":\"dlg_1\",\"answer\":\"yes\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer wrong-token\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const wrong_body = "{\"token\":\"wrong-token\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, wrong_body.len, wrong_body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const login_body = try std.fmt.allocPrint(allocator, "{{\"token\":\"{s}\"}}", .{token});
        defer allocator.free(login_body);
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, login_body.len, login_body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const set_cookie = resp.headerValue("Set-Cookie").?;
        try std.testing.expect(std.mem.indexOf(u8, set_cookie, "simplex_session=") != null);
        try std.testing.expect(std.mem.indexOf(u8, set_cookie, "HttpOnly") != null);
        try std.testing.expect(std.mem.indexOf(u8, set_cookie, "SameSite=Strict") != null);
        try std.testing.expect(std.mem.indexOf(u8, set_cookie, "Secure") != null);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const body = "{\"id\":\"dlg_1\",\"answer\":\"yes\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: http://evil.example:9999\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/logout HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: http://127.0.0.1:{d}\r\nContent-Length: 0\r\n\r\n",
            .{ port, token, port },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.headerValue("Set-Cookie").?, "Max-Age=0") != null);
    }

    {
        const bad_body = "{\"token\":\"wrong-brute\"}";
        var hit_rate_limit = false;
        var attempt: usize = 0;
        while (attempt < 8) : (attempt += 1) {
            const req = try std.fmt.allocPrint(
                allocator,
                "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, bad_body.len, bad_body },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            if (resp.status == 429) {
                hit_rate_limit = true;
                try std.testing.expect(resp.headerValue("Retry-After") != null);
                break;
            }
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }
        try std.testing.expect(hit_rate_limit);
    }
}

test "web server mirrors SurfaceHub events over WS and enforces approval guards end-to-end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const SubmitRecorder = struct {
        called: std.atomic.Value(bool) = .init(false),
        fn onSubmit(ctx: *anyopaque, _: []const u8, _: []const daemon_hub.UploadedAttachmentView, _: []const u8, commit: daemon_hub.SubmitCommit) daemon_hub.SubmitError!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try commit.persist();
            self.called.store(true, .release);
            return true;
        }
    };
    var recorder = SubmitRecorder{};
    const ctrl = runner.controlServer().?;
    ctrl.setCallbacks(.{
        .ctx = &recorder,
        .on_submit = SubmitRecorder.onSubmit,
    });

    const job = try runner.store.createJob(.{
        .title = "Deploy staging",
        .goal = "Check staging migration",
        .next_action = "Confirm rollout",
        .isolation = .readonly,
    });
    defer job.deinit(allocator);
    const claimed = (try runner.store.claimNextQueued()).?;
    defer claimed.deinit(allocator);
    try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(claimed.id, claimed.rev, .{
        .question_with_choices = .{
            .text = "Approve staging rollout?",
            .choices = &.{ "Proceed", "Hold" },
        },
    }));

    const cancel_job = try runner.store.createJob(.{
        .title = "Background scan",
        .goal = "Scan logs",
        .next_action = "Summarize",
        .isolation = .readonly,
    });
    defer cancel_job.deinit(allocator);

    const token = "e2e-bridge-token-fedcba9876543210";
    const web = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer web.stop();
    const port = web.boundPort();

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, web.webUrl()) != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, token) == null);
    }

    var guard_rev: u64 = 0;
    var guard_dseq: usize = 0;
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/delegations/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ job.id, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings(job.id, obj.get("id").?.string);
        try std.testing.expectEqualStrings("needs_you", obj.get("state").?.string);
        const guard = obj.get("guard").?.object;
        guard_rev = @intCast(guard.get("rev").?.integer);
        guard_dseq = @intCast(guard.get("decision_seq").?.integer);
        try std.testing.expect(guard_dseq > 0);
        const question = obj.get("question").?.object;
        try std.testing.expectEqualStrings("Approve staging rollout?", question.get("prompt").?.string);
        try std.testing.expectEqual(@as(usize, 2), question.get("choices").?.array.items.len);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/delegations/dlg_999999 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }

    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);
    var ws_bearer = try TestWsClient.connect(allocator, io, port, bearer_hdr);
    defer ws_bearer.close();

    const snap1 = try ws_bearer.readUntilEventType("snapshot", 4);
    defer allocator.free(snap1);
    try std.testing.expect(std.mem.indexOf(u8, snap1, "\"Deploy staging\"") != null);

    const login_body = try std.fmt.allocPrint(allocator, "{{\"token\":\"{s}\"}}", .{token});
    defer allocator.free(login_body);
    const login_req = try std.fmt.allocPrint(
        allocator,
        "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ port, login_body.len, login_body },
    );
    defer allocator.free(login_req);
    const login_resp = try testHttpRequest(allocator, io, port, login_req);
    defer login_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), login_resp.status);
    const cookie_hdr_val = login_resp.headerValue("Set-Cookie").?;
    const semi = std.mem.indexOfScalar(u8, cookie_hdr_val, ';') orelse cookie_hdr_val.len;
    const cookie_pair = cookie_hdr_val[0..semi];

    const cookie_ws_hdr = try std.fmt.allocPrint(
        allocator,
        "Cookie: {s}\r\nOrigin: http://127.0.0.1:{d}\r\n",
        .{ cookie_pair, port },
    );
    defer allocator.free(cookie_ws_hdr);
    var ws_cookie = try TestWsClient.connect(allocator, io, port, cookie_ws_hdr);
    defer ws_cookie.close();

    const snap2 = try ws_cookie.readUntilEventType("snapshot", 4);
    defer allocator.free(snap2);
    try std.testing.expect(std.mem.indexOf(u8, snap2, "\"Deploy staging\"") != null);

    try ws_bearer.sendMaskedFrame(false, 0x1, "{\"type\":");
    try ws_bearer.sendMaskedFrame(true, 0x0, "\"ping\"}");
    const pong_msg = try ws_bearer.readUntilEventType("pong", 4);
    defer allocator.free(pong_msg);

    const hub = ctrl.surfaceHub();
    _ = try hub.appendEntry("assistant", "Hello over WebSocket");
    const entry_ev = try ws_cookie.readUntilEventType("entry_append", 6);
    defer allocator.free(entry_ev);
    try std.testing.expect(std.mem.indexOf(u8, entry_ev, "Hello over WebSocket") != null);

    try hub.publishStreamDelta(.text, "live delta chunk", false);
    const delta_ev = try ws_cookie.readUntilEventType("stream_delta", 6);
    defer allocator.free(delta_ev);
    try std.testing.expect(std.mem.indexOf(u8, delta_ev, "live delta chunk") != null);

    try ws_bearer.sendText("{\"op\":\"draft_update\",\"text\":\"remote draft\",\"cursor\":12,\"base_rev\":0}");
    const draft_ev = try ws_cookie.readUntilEventType("draft_update", 6);
    defer allocator.free(draft_ev);
    try std.testing.expect(std.mem.indexOf(u8, draft_ev, "remote draft") != null);

    try ws_bearer.sendText("{\"op\":\"submit\",\"text\":\"Check build status\",\"submission_id\":\"sub-web-42\"}");
    const ack_ev = try ws_bearer.readUntilEventType("submit_ack", 8);
    defer allocator.free(ack_ev);
    try std.testing.expect(std.mem.indexOf(u8, ack_ev, "sub-web-42") != null);
    try std.testing.expect(recorder.called.load(.acquire));

    {
        const bad_rev_body = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{s}\",\"answer\":\"Proceed\",\"rev\":{d},\"decision_seq\":{d}}}",
            .{ job.id, guard_rev + 99, guard_dseq },
        );
        defer allocator.free(bad_rev_body);
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, bad_rev_body.len, bad_rev_body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
    }
    {
        const bad_dseq_body = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{s}\",\"answer\":\"Proceed\",\"rev\":{d},\"decision_seq\":{d}}}",
            .{ job.id, guard_rev, guard_dseq + 5 },
        );
        defer allocator.free(bad_dseq_body);
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, bad_dseq_body.len, bad_dseq_body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
    }

    const stale_ws_approve = try std.fmt.allocPrint(
        allocator,
        "{{\"op\":\"approve\",\"id\":\"{s}\",\"decision\":\"Proceed\",\"note\":\"stale check\",\"rev\":{d},\"decision_seq\":{d}}}",
        .{ job.id, guard_rev + 77, guard_dseq },
    );
    defer allocator.free(stale_ws_approve);
    try ws_cookie.sendText(stale_ws_approve);
    {
        var got_stale = false;
        var tries: usize = 0;
        while (tries < 6) : (tries += 1) {
            const frame = try ws_cookie.readFrame(2_000);
            defer allocator.free(frame.payload);
            if (frame.opcode == 0x1 and std.mem.indexOf(u8, frame.payload, "\"stale_revision\"") != null) {
                got_stale = true;
                break;
            }
        }
        try std.testing.expect(got_stale);
    }

    const approve_ws = try std.fmt.allocPrint(
        allocator,
        "{{\"op\":\"approve\",\"id\":\"{s}\",\"decision\":\"Proceed\",\"note\":\"ship it\",\"rev\":{d},\"decision_seq\":{d}}}",
        .{ job.id, guard_rev, guard_dseq },
    );
    defer allocator.free(approve_ws);
    try ws_cookie.sendText(approve_ws);

    const work_ev = try ws_bearer.readUntilEventType("work_update", 10);
    defer allocator.free(work_ev);
    try std.testing.expect(std.mem.indexOf(u8, work_ev, "\"needs_you\":0") != null);

    const updated_tr = (try runner.store.snapshotTranscript(job.id)).?;
    defer updated_tr.deinit(allocator);
    try std.testing.expectEqual(store_mod.JobState.queued, updated_tr.state);
    try std.testing.expectEqual(guard_rev + 1, updated_tr.rev);

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/delegations/{s}/cancel HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 0\r\n\r\n",
            .{ cancel_job.id, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const canceled_tr = (try runner.store.snapshotTranscript(cancel_job.id)).?;
        defer canceled_tr.deinit(allocator);
        try std.testing.expectEqual(store_mod.JobState.failed, canceled_tr.state);
    }
}

test "web server uploads enforce auth, size cap, traversal rejection, 0600 storage, and safe inline vs attachment serving" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const ctrl = runner.control_socket.?;
    const token = "upload-test-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89";

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: image/png\r\nX-Filename: pic.png\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, png_bytes.len, png_bytes },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/octet-stream\r\nX-Filename: huge.bin\r\nContent-Length: {d}\r\n\r\n",
            .{ port, token, max_upload_body_bytes + 1 },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 413), resp.status);
    }

    for ([_][]const u8{ "../../etc/passwd", "%2e%2e%2fweb.token", "dir/file.txt", "a\\b.txt" }) |bad_name| {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: text/plain\r\nX-Filename: {s}\r\nContent-Length: 4\r\n\r\ntest",
            .{ port, token, bad_name },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    var png_id: []u8 = undefined;
    var png_path: []u8 = undefined;
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: image/png\r\nX-Filename: my%20shot.png\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, png_bytes.len, png_bytes },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        png_id = try allocator.dupe(u8, obj.get("id").?.string);
        png_path = try allocator.dupe(u8, obj.get("path").?.string);
        try std.testing.expectEqualStrings("my_shot.png", obj.get("name").?.string);
        try std.testing.expectEqualStrings("image/png", obj.get("mime").?.string);
        try std.testing.expectEqual(@as(i64, @intCast(png_bytes.len)), obj.get("size").?.integer);
        try std.testing.expect(obj.get("is_image").?.bool);
        const expected_url = try std.fmt.allocPrint(allocator, "/api/uploads/{s}", .{png_id});
        defer allocator.free(expected_url);
        try std.testing.expectEqualStrings(expected_url, obj.get("url").?.string);

        const disk_file = try std.Io.Dir.openFileAbsolute(io, png_path, .{});
        defer disk_file.close(io);
        const stat = try disk_file.stat(io);
        try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(@as(u64, png_bytes.len), stat.size);
    }
    defer allocator.free(png_id);
    defer allocator.free(png_path);

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/uploads/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
            .{ png_id, port },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/uploads/..%2Fweb.token HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/uploads/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ png_id, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("image/png", resp.headerValue("Content-Type").?);
        try std.testing.expectEqualStrings("nosniff", resp.headerValue("X-Content-Type-Options").?);
        try std.testing.expect(std.mem.startsWith(u8, resp.headerValue("Content-Disposition").?, "inline;"));
        try std.testing.expectEqualSlices(u8, png_bytes, resp.body);
    }

    const unsafe_cases = [_]struct {
        filename: []const u8,
        ct: []const u8,
        body: []const u8,
    }{
        .{ .filename = "xss.html", .ct = "text/html", .body = "<html><script>alert(1)</script></html>" },
        .{ .filename = "xss.svg", .ct = "image/svg+xml", .body = "<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"/>" },
        .{ .filename = "fake.png", .ct = "image/png", .body = "<script>alert(1)</script>" },
    };

    for (unsafe_cases) |tc| {
        const up_req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: {s}\r\nX-Filename: {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, tc.ct, tc.filename, tc.body.len, tc.body },
        );
        defer allocator.free(up_req);
        const up_resp = try testHttpRequest(allocator, io, port, up_req);
        defer up_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), up_resp.status);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, up_resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("is_image").?.bool);
        const id = parsed.value.object.get("id").?.string;

        const get_req = try std.fmt.allocPrint(
            allocator,
            "GET /api/uploads/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ id, port, token },
        );
        defer allocator.free(get_req);
        const get_resp = try testHttpRequest(allocator, io, port, get_req);
        defer get_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), get_resp.status);
        try std.testing.expectEqualStrings("nosniff", get_resp.headerValue("X-Content-Type-Options").?);
        try std.testing.expect(std.mem.startsWith(u8, get_resp.headerValue("Content-Disposition").?, "attachment;"));
        try std.testing.expectEqualStrings("application/octet-stream", get_resp.headerValue("Content-Type").?);
        try std.testing.expectEqualSlices(u8, tc.body, get_resp.body);
    }
}

test "web bridge observes one-shot trigger goals and results but does not accept trigger requests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const app_mod = @import("../tui/app.zig");
    const chat_mod = @import("../agent/chat.zig");
    const daemon_engine_mod = @import("daemon_engine.zig");
    const provider_mod = @import("../providers/provider.zig");
    const turn_worker_mod = @import("../agent/turn_worker.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const event_log = @import("../journal/event_log.zig");
    var journal = try event_log.SessionWriter.openLazyWithMeta(allocator, io, tmp.dir, .{});
    defer journal.close();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const ctrl = runner.controlServer().?;
    const hub = ctrl.surfaceHub();

    var provider = provider_mod.ScriptedChatProvider.init(allocator, "fake/foreground", &.{});
    defer provider.deinit();
    var app = app_mod.App.init(allocator);
    defer app.deinit();
    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    try session.attachJournal(&app, &journal);
    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();
    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = provider.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const token = "ws-trigger-token-0123456789abcdef";
    const web = try WebServer.start(allocator, io, ctrl, .{ .bind = "127.0.0.1", .port = 0, .token = token });
    defer web.stop();
    var ws = try TestWsClient.connect(allocator, io, web.boundPort(), "Authorization: Bearer " ++ token ++ "\r\n");
    defer ws.close();
    allocator.free(try ws.readUntilEventType("snapshot", 4));

    try ws.sendText("{\"op\":\"draft_update\",\"text\":\"Keep my draft\",\"cursor\":13,\"base_rev\":0}");
    allocator.free(try ws.readUntilEventType("draft_update", 4));
    try ws.sendText("{\"op\":\"trigger\",\"goal\":\"Must not run from the web socket\"}");
    try ws.sendText("{\"op\":\"transcript_page\"}");
    allocator.free(try ws.readUntilEventType("transcript_page", 8));
    try std.testing.expect((try runner.store.claimNextQueued()) == null);

    const trigger = try control_socket.sendRequest(allocator, io, runner.controlSocketPath().?, .{
        .op = "trigger",
        .source = "webhook",
        .goal = "Inspect incoming alert",
        .title = "Alert triage",
        .payload = "Do not display this payload",
    });
    defer allocator.free(trigger);
    const accepted = try std.json.parseFromSlice(std.json.Value, allocator, trigger, .{});
    defer accepted.deinit();
    try std.testing.expect(accepted.value.object.get("ok").?.bool);
    const goal_event = try ws.readUntilEventType("entry_append", 6);
    defer allocator.free(goal_event);
    const goal_parsed = try std.json.parseFromSlice(std.json.Value, allocator, goal_event, .{});
    defer goal_parsed.deinit();
    const goal = goal_parsed.value.object.get("entry").?.object;
    try std.testing.expectEqualStrings("user", goal.get("role").?.string);
    try std.testing.expectEqualStrings("webhook: Inspect incoming alert", goal.get("text").?.string);

    const work = (try runner.store.claimNextQueued()).?;
    defer work.deinit(allocator);
    try std.testing.expectEqualStrings("Inspect incoming alert", work.goal);
    try std.testing.expectEqual(.advisory, work.workflow.authority);
    try std.testing.expectEqual(.applied, try runner.store.applyStepOutcome(work.id, work.rev, .{ .finish = "Alert checked." }));
    try engine.step();
    const result_event = try ws.readUntilEventType("entry_append", 8);
    defer allocator.free(result_event);
    const result_parsed = try std.json.parseFromSlice(std.json.Value, allocator, result_event, .{});
    defer result_parsed.deinit();
    const result = result_parsed.value.object.get("entry").?.object;
    const expected = "Work #1 · Alert triage · ready for review\nAlert checked.\nPress Ctrl+T to inspect.";
    try std.testing.expectEqualStrings("notice", result.get("role").?.string);
    try std.testing.expectEqualStrings(expected, result.get("text").?.string);
    try std.testing.expect(result.get("id").?.integer > goal.get("id").?.integer);

    try engine.step();
    try std.testing.expect(!worker.isBusy());
    try std.testing.expectEqual(@as(usize, 0), provider.recordedCount());
    const snapshot_json = try hub.encodeSnapshotJson(allocator, "[]", true);
    defer allocator.free(snapshot_json);
    const snapshot = try std.json.parseFromSlice(std.json.Value, allocator, snapshot_json, .{});
    defer snapshot.deinit();
    const obj = snapshot.value.object;
    try std.testing.expectEqual(@as(usize, 2), obj.get("entries").?.array.items.len);
    try std.testing.expectEqualStrings("Keep my draft", obj.get("draft").?.object.get("text").?.string);
}

test "web server WS submit with attachments flows through SurfaceHub to DaemonEngine including empty-text submit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const app_mod = @import("../tui/app.zig");
    const chat_mod = @import("../agent/chat.zig");
    const daemon_engine_mod = @import("daemon_engine.zig");
    const provider_mod = @import("../providers/provider.zig");
    const turn_worker_mod = @import("../agent/turn_worker.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "Saw the uploaded PNG and notes file." },
    };
    var scripted = provider_mod.ScriptedChatProvider.init(allocator, "fake/vision-e2e", &steps);
    defer scripted.deinit();

    var app = app_mod.App.init(allocator);
    defer app.deinit();
    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = scripted.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const ctrl = runner.control_socket.?;
    const token = "ws-attach-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89";
    const note_bytes = "hello from attached file\n";

    const png_meta_json = blk: {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: image/png\r\nX-Filename: ui.png\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, png_bytes.len, png_bytes },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        break :blk try allocator.dupe(u8, resp.body);
    };
    defer allocator.free(png_meta_json);

    const note_meta_json = blk: {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/uploads HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: text/plain\r\nX-Filename: notes.txt\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, note_bytes.len, note_bytes },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        break :blk try allocator.dupe(u8, resp.body);
    };
    defer allocator.free(note_meta_json);

    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);
    var ws_client = try TestWsClient.connect(allocator, io, port, bearer_hdr);
    defer ws_client.close();
    const initial_snap = try ws_client.readUntilEventType("snapshot", 4);
    defer allocator.free(initial_snap);

    const submit_payload = try std.fmt.allocPrint(
        allocator,
        "{{\"op\":\"submit\",\"text\":\"\",\"submission_id\":\"sub-att-e2e\",\"attachments\":[{s},{s}]}}",
        .{ png_meta_json, note_meta_json },
    );
    defer allocator.free(submit_payload);
    try ws_client.sendText(submit_payload);

    const ack_ev = try ws_client.readUntilEventType("submit_ack", 8);
    defer allocator.free(ack_ev);
    try std.testing.expect(std.mem.indexOf(u8, ack_ev, "sub-att-e2e") != null);

    var ws_reload = try TestWsClient.connect(allocator, io, port, bearer_hdr);
    defer ws_reload.close();
    const reload_snap = try ws_reload.readUntilEventType("snapshot", 4);
    defer allocator.free(reload_snap);
    try std.testing.expect(std.mem.indexOf(u8, reload_snap, "\"attachments\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reload_snap, "ui.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, reload_snap, "notes.txt") != null);

    var ticks: usize = 0;
    while (ticks < 200) : (ticks += 1) {
        try engine.step();
        if (scripted.recordedCount() > 0 and !worker.isBusy()) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), scripted.recordedCount());
    const msgs = scripted.recordedMessages(0);
    try std.testing.expect(msgs.len >= 1);
    const user_msg = msgs[msgs.len - 1];
    try std.testing.expectEqual(@as(usize, 1), user_msg.images.len);
    try std.testing.expectEqual(image_mod.Format.png, user_msg.images[0].format);
    try std.testing.expectEqualSlices(u8, png_bytes, user_msg.images[0].bytes);
    try std.testing.expect(std.mem.indexOf(u8, user_msg.content, "ui.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, user_msg.content, "notes.txt") != null);
}

test "web server delivers daemon_restarting and WS 1012 close frame on upgrade and rebinds cleanly for snapshot resync" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const token = "upgrade-ws-token-0123456789abcdef";
    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);

    var bound_port: u16 = 0;
    var old_epoch: i64 = 0;

    {
        var runner1 = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
        defer runner1.deinit();
        try runner1.startControlSocket();
        defer runner1.stopControlSocket();

        const job = try runner1.store.createJob(.{
            .title = "Keep work across upgrade",
            .goal = "Persist across restart",
            .next_action = "Check status",
            .isolation = .readonly,
        });
        defer job.deinit(allocator);

        const ctrl1 = runner1.controlServer().?;
        const hub1 = ctrl1.surfaceHub();
        _ = try hub1.appendEntry("user", "Before upgrade");
        old_epoch = @intCast(hub1.daemonInfo().epoch);

        const web1 = try WebServer.start(allocator, io, ctrl1, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
        });
        bound_port = web1.boundPort();

        var ws1 = try TestWsClient.connect(allocator, io, bound_port, bearer_hdr);
        defer ws1.close();

        const snap1 = try ws1.readUntilEventType("snapshot", 4);
        defer allocator.free(snap1);
        try std.testing.expect(std.mem.indexOf(u8, snap1, "Before upgrade") != null);
        try std.testing.expect(std.mem.indexOf(u8, snap1, "Keep work across upgrade") != null);

        try hub1.publishDaemonRestarting("upgrade");
        hub1.flushSubscribers(100);
        web1.stopWithCloseCode(1012);

        var saw_restarting = false;
        var close_code: u16 = 0;
        var reads: usize = 0;
        while (reads < 8) : (reads += 1) {
            const frame = ws1.readFrame(2_000) catch break;
            defer allocator.free(frame.payload);
            if (frame.opcode == 0x1 and std.mem.indexOf(u8, frame.payload, "\"daemon_restarting\"") != null) {
                saw_restarting = true;
            } else if (frame.opcode == 0x8 and frame.payload.len >= 2) {
                close_code = std.mem.readInt(u16, frame.payload[0..2], .big);
                break;
            }
        }
        try std.testing.expect(saw_restarting);
        try std.testing.expectEqual(@as(u16, 1012), close_code);

        runner1.store.closeCleanly();
        runner1.store.releaseSchedulerLock();
    }

    {
        var runner2 = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
        defer runner2.deinit();
        try runner2.startControlSocket();
        defer runner2.stopControlSocket();

        const ctrl2 = runner2.controlServer().?;
        const hub2 = ctrl2.surfaceHub();
        _ = try hub2.appendEntry("user", "Before upgrade");
        const new_epoch: i64 = @intCast(hub2.daemonInfo().epoch);
        try std.testing.expect(new_epoch != old_epoch);

        const web2 = try WebServer.start(allocator, io, ctrl2, .{
            .bind = "127.0.0.1",
            .port = bound_port,
            .token = token,
        });
        defer web2.stop();

        var ws2 = try TestWsClient.connect(allocator, io, bound_port, bearer_hdr);
        defer ws2.close();

        const snap2 = try ws2.readUntilEventType("snapshot", 4);
        defer allocator.free(snap2);
        try std.testing.expect(std.mem.indexOf(u8, snap2, "Before upgrade") != null);
        try std.testing.expect(std.mem.indexOf(u8, snap2, "Keep work across upgrade") != null);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap2, .{});
        defer parsed.deinit();
        const snap_epoch = parsed.value.object.get("daemon").?.object.get("epoch").?.integer;
        try std.testing.expectEqual(new_epoch, snap_epoch);
    }
}

test "web server POST /api/steer records user actor and GET /api/delegations exposes event_index and actor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;

    const job = try runner.store.createJob(.{
        .title = "Web steer attribution",
        .goal = "Audit web endpoints",
        .isolation = .readonly,
    });
    defer job.deinit(allocator);

    const asst_receipt = try runner.steerJob(job.id, "Check status codes");
    defer asst_receipt.deinit(allocator);

    const token = "steer-actor-token-0123456789abcdef";
    const web = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer web.stop();
    const port = web.boundPort();

    {
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{s}\",\"instruction\":\"Prioritize auth routes\"}}",
            .{job.id},
        );
        defer allocator.free(body);
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/steer HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"ok\":true") != null);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/delegations/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ job.id, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const events = obj.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), events.len);
        try std.testing.expectEqual(@as(i64, 3), obj.get("total_events").?.integer);

        try std.testing.expectEqual(@as(i64, 0), events[0].object.get("event_index").?.integer);
        try std.testing.expectEqualStrings("request", events[0].object.get("kind").?.string);
        try std.testing.expect(events[0].object.get("actor") == null);

        try std.testing.expectEqual(@as(i64, 1), events[1].object.get("event_index").?.integer);
        try std.testing.expectEqualStrings("steer_sent", events[1].object.get("kind").?.string);
        try std.testing.expectEqualStrings("assistant", events[1].object.get("actor").?.string);
        try std.testing.expectEqualStrings("Check status codes", events[1].object.get("text").?.string);

        try std.testing.expectEqual(@as(i64, 2), events[2].object.get("event_index").?.integer);
        try std.testing.expectEqualStrings("steer_sent", events[2].object.get("kind").?.string);
        try std.testing.expectEqualStrings("user", events[2].object.get("actor").?.string);
        try std.testing.expectEqualStrings("Prioritize auth routes", events[2].object.get("text").?.string);
    }
}

test "tailscale serve identity auth enforces opt-in, whois match, funnel rejection, allowlist, and CSWSH" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const FakeWhois = struct {
        calls: std.atomic.Value(usize) = .init(0),

        fn lookup(ctx_opt: ?*anyopaque, alloc: Allocator, _: Io, client_ip: []const u8) ?[]u8 {
            if (ctx_opt) |ctx| {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                _ = self.calls.fetchAdd(1, .monotonic);
            }
            if (std.mem.eql(u8, client_ip, "100.95.165.6")) {
                return alloc.dupe(u8, "alice@example.com") catch null;
            }
            if (std.mem.eql(u8, client_ip, "100.95.165.7")) {
                return alloc.dupe(u8, "bob@example.com") catch null;
            }
            if (std.mem.eql(u8, client_ip, "100.95.165.8")) {
                return alloc.dupe(u8, "tagged-devices") catch null;
            }
            return null;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;
    const token = "tailscale-test-token-0123456789abcdef";

    {
        var whois = FakeWhois{};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .tailscale_whois_fn = FakeWhois.lookup,
            .tailscale_whois_ctx = &whois,
        });
        defer web.stop();
        const port = web.boundPort();

        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        try std.testing.expectEqual(@as(usize, 0), whois.calls.load(.monotonic));
    }

    {
        var whois = FakeWhois{};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .allow_tailscale = true,
            .tailscale_whois_fn = FakeWhois.lookup,
            .tailscale_whois_ctx = &whois,
        });
        defer web.stop();
        const port = web.boundPort();

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: Alice@Example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("authenticated").?.bool);
            try std.testing.expectEqualStrings("tailscale", parsed.value.object.get("method").?.string);
            try std.testing.expectEqualStrings("alice@example.com", parsed.value.object.get("user").?.string);
            try std.testing.expectEqual(@as(usize, 1), whois.calls.load(.monotonic));
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqual(@as(usize, 1), whois.calls.load(.monotonic));
        }

        {
            const ts_ws_hdrs =
                "X-Forwarded-Proto: https\r\n" ++
                "X-Forwarded-Host: host.ts.net:8420\r\n" ++
                "X-Forwarded-For: 100.95.165.6\r\n" ++
                "Tailscale-User-Login: alice@example.com\r\n" ++
                "Origin: https://host.ts.net:8420\r\n";
            var ws_client = try TestWsClient.connect(allocator, io, port, ts_ws_hdrs);
            defer ws_client.close();
            const snap = try ws_client.readUntilEventType("snapshot", 4);
            defer allocator.free(snap);
            try std.testing.expect(std.mem.indexOf(u8, snap, "\"type\":\"snapshot\"") != null);
        }

        {
            const body = "{\"id\":\"dlg_missing\",\"answer\":\"yes\"}";
            const req = try std.fmt.allocPrint(
                allocator,
                "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nOrigin: https://host.ts.net:8420\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, body.len, body },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expect(resp.status != 401 and resp.status != 403);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: bob@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nTailscale-Funnel-Request: ?1\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nTailscale-Funnel-Request: ?1\r\n\r\n",
                .{ port, token },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"method\":\"bearer\"") != null);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: http\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 100.95.165.8\r\nTailscale-User-Login: tagged-devices\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 403), resp.status);
        }

        {
            const body = "{\"id\":\"dlg_1\",\"answer\":\"yes\"}";
            const req = try std.fmt.allocPrint(
                allocator,
                "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nOrigin: https://evil.example\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ port, body.len, body },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 403), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: host.ts.net:8420\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\nOrigin: http://host.ts.net:8420\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 403), resp.status);
        }
    }

    {
        var whois = FakeWhois{};
        const allowed = [_][]const u8{"ALICE@EXAMPLE.COM"};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .allow_tailscale = true,
            .tailscale_allowed_users = &allowed,
            .tailscale_whois_fn = FakeWhois.lookup,
            .tailscale_whois_ctx = &whois,
        });
        defer web.stop();
        const port = web.boundPort();

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 100.95.165.6\r\nTailscale-User-Login: alice@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 100.95.165.7\r\nTailscale-User-Login: bob@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }
    }
}

test "tailscale helper parsers enforce loopback check, IP validation, WhoIs JSON, Serve URL, and untrusted proxy origin" {
    const allocator = std.testing.allocator;

    try std.testing.expect(isLoopbackPeerIp(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 }));
    try std.testing.expect(isLoopbackPeerIp(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));
    try std.testing.expect(!isLoopbackPeerIp(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 100, 95, 165, 6 }));
    try std.testing.expect(!isLoopbackPeerIp(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 168, 1, 10 }));
    try std.testing.expect(!isLoopbackPeerIp(.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));

    try std.testing.expectEqualStrings("100.95.165.6", parseForwardedClientIp("100.95.165.6, 127.0.0.1").?);
    try std.testing.expectEqualStrings("fd7a:115c:a1e0::182f:a507", parseForwardedClientIp("[fd7a:115c:a1e0::182f:a507]").?);
    try std.testing.expect(parseForwardedClientIp("--help") == null);
    try std.testing.expect(parseForwardedClientIp("not-an-ip") == null);

    {
        const raw =
            "GET /ws HTTP/1.1\r\n" ++
            "Host: 100.64.0.10:8420\r\n" ++
            "X-Forwarded-Proto: https\r\n" ++
            "X-Forwarded-Host: evil.example\r\n" ++
            "Origin: https://evil.example\r\n\r\n";
        const parsed = parseHttpRequest(raw);
        try std.testing.expect(parsed == .ready);
        try std.testing.expect(!checkSameOrigin(&parsed.ready, false));
    }

    {
        const sample_whois =
            "{\"Node\":{\"Name\":\"phone.ts.net.\"},\"UserProfile\":{\"ID\":1,\"LoginName\":\"alice@example.com\",\"DisplayName\":\"Alice\"}}";
        const login = parseTailscaleWhoisLogin(allocator, sample_whois).?;
        defer allocator.free(login);
        try std.testing.expectEqualStrings("alice@example.com", login);
        try std.testing.expect(parseTailscaleWhoisLogin(allocator, "{\"UserProfile\":{\"LoginName\":\"\"}}") == null);
    }

    {
        const sample_serve =
            "{\"Web\":{\"studio.tailnet.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:9119\"}}},\"studio.tailnet.ts.net:8420\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:8420\"}}}}}";
        const url8420 = parseTailscaleServeUrl(allocator, sample_serve, 8420).?;
        defer allocator.free(url8420);
        try std.testing.expectEqualStrings("https://studio.tailnet.ts.net:8420", url8420);

        const url9119 = parseTailscaleServeUrl(allocator, sample_serve, 9119).?;
        defer allocator.free(url9119);
        try std.testing.expectEqualStrings("https://studio.tailnet.ts.net", url9119);

        try std.testing.expect(parseTailscaleServeUrl(allocator, sample_serve, 9999) == null);
    }
}

test "web server serves Android WebAPK PNG icons with valid PNG bytes and valid manifest.webmanifest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const web = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = "pwa-icon-test-token-0123456789abcdef",
    });
    defer web.stop();
    const port = web.boundPort();

    const png_magic = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    const png_routes = [_][]const u8{ "/icon-192.png", "/icon-512.png", "/icon-maskable-512.png" };
    for (png_routes) |path| {
        const req = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ path, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("image/png", resp.headerValue("Content-Type").?);
        try std.testing.expectEqualStrings("nosniff", resp.headerValue("X-Content-Type-Options").?);
        try std.testing.expect(resp.body.len > 64);
        try std.testing.expectEqualSlices(u8, &png_magic, resp.body[0..8]);
    }

    {
        const req = try std.fmt.allocPrint(allocator, "GET /manifest.webmanifest HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("application/manifest+json", resp.headerValue("Content-Type").?);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("/", obj.get("id").?.string);
        try std.testing.expectEqualStrings("/", obj.get("start_url").?.string);
        try std.testing.expectEqualStrings("/", obj.get("scope").?.string);
        try std.testing.expectEqualStrings("standalone", obj.get("display").?.string);

        var has_192 = false;
        var has_512 = false;
        var has_maskable = false;
        for (obj.get("icons").?.array.items) |icon| {
            const src = icon.object.get("src").?.string;
            const sizes = icon.object.get("sizes").?.string;
            const mime = icon.object.get("type").?.string;
            const purpose = icon.object.get("purpose").?.string;
            if (std.mem.eql(u8, src, "/icon-192.png") and std.mem.eql(u8, sizes, "192x192") and std.mem.eql(u8, mime, "image/png")) has_192 = true;
            if (std.mem.eql(u8, src, "/icon-512.png") and std.mem.eql(u8, sizes, "512x512") and std.mem.eql(u8, mime, "image/png")) has_512 = true;
            if (std.mem.eql(u8, src, "/icon-maskable-512.png") and std.mem.eql(u8, sizes, "512x512") and std.mem.eql(u8, mime, "image/png") and std.mem.eql(u8, purpose, "maskable")) has_maskable = true;
        }
        try std.testing.expect(has_192);
        try std.testing.expect(has_512);
        try std.testing.expect(has_maskable);
    }

    try std.testing.expect(std.mem.indexOf(u8, asset_index_html, "rel=\"apple-touch-icon\" href=\"/icon-192.png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, asset_sw_js, "\"/icon-192.png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, asset_sw_js, "\"/icon-512.png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, asset_sw_js, "\"/icon-maskable-512.png\"") != null);
}

test "web server exposes spaces catalog, per-job space_slug, is_cancelled, resolution metadata, and delegation pagination" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const places_mod = @import("places.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var asst_dir = try tmp.dir.createDirPathOpen(io, "assistant", .{});
    defer asst_dir.close(io);
    var alpha_dir = try tmp.dir.createDirPathOpen(io, "alpha-repo", .{});
    defer alpha_dir.close(io);

    var asst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const asst_path = asst_buf[0..try asst_dir.realPath(io, &asst_buf)];
    var alpha_buf: [std.fs.max_path_bytes]u8 = undefined;
    const alpha_path = alpha_buf[0..try alpha_dir.realPath(io, &alpha_buf)];

    const added_place = try places_mod.addSpace(allocator, io, asst_path, alpha_path, "alpha", null);
    defer added_place.deinit(allocator);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, asst_dir, .{ .workspace = alpha_dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const token = "spaces-meta-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const job_alpha_q = try runner.store.createJob(.{
        .title = "Alpha question",
        .goal = "Ask user a question in alpha",
        .cwd = alpha_path,
        .repo_root = alpha_path,
    });
    defer job_alpha_q.deinit(allocator);
    {
        const c1 = (try runner.store.claimNextQueued()).?;
        defer c1.deinit(allocator);
        try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(c1.id, c1.rev, .{ .progress = "step 1" }));
        const c2 = (try runner.store.claimNextQueued()).?;
        defer c2.deinit(allocator);
        try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(c2.id, c2.rev, .{ .progress = "step 2" }));
        const c3 = (try runner.store.claimNextQueued()).?;
        defer c3.deinit(allocator);
        try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(c3.id, c3.rev, .{
            .question = "Proceed with deploy?",
        }));
    }

    const job_alpha_fail = try runner.store.createJob(.{
        .title = "Alpha failed job",
        .goal = "Will fail for real",
        .cwd = alpha_path,
        .repo_root = alpha_path,
    });
    defer job_alpha_fail.deinit(allocator);
    {
        const claimed = (try runner.store.claimNextQueued()).?;
        defer claimed.deinit(allocator);
        try std.testing.expectEqualStrings(job_alpha_fail.id, claimed.id);
        try std.testing.expectEqual(store_mod.StepApplyResult.applied, try runner.store.applyStepOutcome(claimed.id, claimed.rev, .{ .failed = "build failed" }));
    }

    const job_asst_cancel = try runner.store.createJob(.{
        .title = "Assistant cancelled job",
        .goal = "Will be cancelled",
        .cwd = asst_path,
        .repo_root = asst_path,
    });
    defer job_asst_cancel.deinit(allocator);

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/delegations/{s}/cancel HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 0\r\n\r\n",
            .{ job_asst_cancel.id, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;

        const spaces = obj.get("spaces").?.array.items;
        var found_alpha_space = false;
        for (spaces) |sp| {
            if (std.mem.eql(u8, sp.object.get("slug").?.string, "alpha")) {
                found_alpha_space = true;
                try std.testing.expectEqualStrings("alpha", sp.object.get("label").?.string);
                try std.testing.expectEqualStrings(alpha_path, sp.object.get("path").?.string);
            }
        }
        try std.testing.expect(found_alpha_space);

        const jobs = obj.get("work").?.object.get("jobs").?.array.items;
        var saw_q = false;
        var saw_cancel = false;
        var saw_fail = false;
        for (jobs) |job| {
            const j_id = job.object.get("id").?.string;
            if (std.mem.eql(u8, j_id, job_alpha_q.id)) {
                saw_q = true;
                try std.testing.expectEqualStrings("alpha", job.object.get("space_slug").?.string);
                try std.testing.expect(!job.object.get("is_cancelled").?.bool);
                try std.testing.expect(!job.object.get("cancelled").?.bool);
                try std.testing.expect(job.object.get("outcome_kind") == null or job.object.get("outcome_kind").? == .null);
            } else if (std.mem.eql(u8, j_id, job_asst_cancel.id)) {
                saw_cancel = true;
                try std.testing.expectEqualStrings("failed", job.object.get("state").?.string);
                try std.testing.expectEqualStrings("assistant", job.object.get("space_slug").?.string);
                try std.testing.expect(job.object.get("is_cancelled").?.bool);
                try std.testing.expect(job.object.get("cancelled").?.bool);
                try std.testing.expectEqualStrings("cancelled", job.object.get("outcome_kind").?.string);
            } else if (std.mem.eql(u8, j_id, job_alpha_fail.id)) {
                saw_fail = true;
                try std.testing.expectEqualStrings("failed", job.object.get("state").?.string);
                try std.testing.expectEqualStrings("alpha", job.object.get("space_slug").?.string);
                try std.testing.expect(!job.object.get("is_cancelled").?.bool);
                try std.testing.expect(!job.object.get("cancelled").?.bool);
                try std.testing.expectEqualStrings("failed", job.object.get("outcome_kind").?.string);
            }
        }
        try std.testing.expect(saw_q and saw_cancel and saw_fail);
    }

    const desktop_hdrs = try std.fmt.allocPrint(
        allocator,
        "Authorization: Bearer {s}\r\nUser-Agent: Mozilla/5.0 (Macintosh)\r\n",
        .{token},
    );
    defer allocator.free(desktop_hdrs);
    var ws_client = try TestWsClient.connect(allocator, io, port, desktop_hdrs);
    defer ws_client.close();
    const ws_snap = try ws_client.readUntilEventType("snapshot", 4);
    defer allocator.free(ws_snap);

    {
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{s}\",\"answer\":\"yes\"}}",
            .{job_alpha_q.id},
        );
        defer allocator.free(body);
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/approve HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nUser-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 17_0)\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const resolved_by = parsed.value.object.get("resolved_by").?.object;
        try std.testing.expectEqualStrings("web_mobile", resolved_by.get("surface_kind").?.string);
        try std.testing.expectEqualStrings("Mobile Web", resolved_by.get("surface_label").?.string);
    }

    {
        const work_ev = try ws_client.readUntilEventType("work_update", 6);
        defer allocator.free(work_ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, work_ev, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("spaces").?.array.items.len >= 1);
        const res_obj = obj.get("resolution").?.object;
        try std.testing.expectEqualStrings(job_alpha_q.id, res_obj.get("delegation_id").?.string);
        try std.testing.expectEqualStrings("approved", res_obj.get("action").?.string);
        try std.testing.expectEqualStrings("web_mobile", res_obj.get("surface_kind").?.string);
        try std.testing.expectEqualStrings("Mobile Web", res_obj.get("surface_label").?.string);
    }

    {
        const req1 = try std.fmt.allocPrint(
            allocator,
            "GET /api/delegations/{s}?limit=2 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ job_alpha_q.id, port, token },
        );
        defer allocator.free(req1);
        const resp1 = try testHttpRequest(allocator, io, port, req1);
        defer resp1.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp1.status);
        const p1 = try std.json.parseFromSlice(std.json.Value, allocator, resp1.body, .{});
        defer p1.deinit();
        const o1 = p1.value.object;
        try std.testing.expectEqualStrings("alpha", o1.get("space_slug").?.string);
        try std.testing.expectEqual(@as(usize, 2), o1.get("events").?.array.items.len);
        try std.testing.expect(o1.get("has_more").?.bool);
        const cursor1 = o1.get("oldest_cursor").?.integer;

        const req2 = try std.fmt.allocPrint(
            allocator,
            "GET /api/delegations/{s}?before={d}&limit=2 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ job_alpha_q.id, cursor1, port, token },
        );
        defer allocator.free(req2);
        const resp2 = try testHttpRequest(allocator, io, port, req2);
        defer resp2.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp2.status);
        const p2 = try std.json.parseFromSlice(std.json.Value, allocator, resp2.body, .{});
        defer p2.deinit();
        const ev2 = p2.value.object.get("events").?.array.items;
        try std.testing.expect(ev2.len > 0);
        try std.testing.expect(ev2[ev2.len - 1].object.get("event_index").?.integer < cursor1);
    }
}

test "web server GET /api/transcript paginates across in-memory ring buffer and JSONL session journal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const event_log = @import("../journal/event_log.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try event_log.SessionWriter.openWithMeta(allocator, io, tmp.dir, .{
        .provider = "test",
        .model = "test-model",
    });
    defer writer.close();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const hub = runner.surfaceHub().?;
    const total_msgs: usize = 270;
    var i: usize = 0;
    while (i < total_msgs) : (i += 1) {
        var text_buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "turn-{d}", .{i});
        if (i % 2 == 0) {
            _ = try writer.appendUserRequest(allocator, text, .prompt, &.{});
            _ = try hub.appendEntry("user", text);
        } else {
            _ = try writer.append(.{
                .model_reply = .{
                    .model = "test-model",
                    .kind = .answer,
                    .text = text,
                    .final = true,
                },
            });
            _ = try hub.appendEntry("assistant", text);
        }
    }

    const token = "transcript-page-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    var pages: std.ArrayList([][]u8) = .empty;
    defer {
        for (pages.items) |page| {
            for (page) |t| allocator.free(t);
            allocator.free(page);
        }
        pages.deinit(allocator);
    }

    var cursor: []u8 = blk: {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 50), entries.len);
        try std.testing.expect(obj.get("has_more").?.bool);
        const first_page = try allocator.alloc([]u8, entries.len);
        for (entries, 0..) |e, idx| {
            first_page[idx] = try allocator.dupe(u8, e.object.get("text").?.string);
        }
        try pages.append(allocator, first_page);
        break :blk try allocator.dupe(u8, obj.get("oldest_cursor").?.string);
    };
    defer allocator.free(cursor);

    var reached_start = false;
    var step: usize = 0;
    while (step < 15) : (step += 1) {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/transcript?before={s}&limit=50 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ cursor, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const entries = obj.get("entries").?.array.items;
        try std.testing.expect(entries.len > 0);
        const page = try allocator.alloc([]u8, entries.len);
        for (entries, 0..) |e, idx| {
            page[idx] = try allocator.dupe(u8, e.object.get("text").?.string);
        }
        try pages.append(allocator, page);

        const next_c = obj.get("oldest_cursor").?.string;
        allocator.free(cursor);
        cursor = try allocator.dupe(u8, next_c);

        if (!obj.get("has_more").?.bool) {
            reached_start = true;
            break;
        }
    }
    try std.testing.expect(reached_start);

    var combined: std.ArrayList([]const u8) = .empty;
    defer combined.deinit(allocator);
    var p_i = pages.items.len;
    while (p_i > 0) {
        p_i -= 1;
        for (pages.items[p_i]) |t| try combined.append(allocator, t);
    }
    try std.testing.expectEqual(total_msgs, combined.items.len);
    for (combined.items, 0..) |t, idx| {
        var exp_buf: [64]u8 = undefined;
        const exp = try std.fmt.bufPrint(&exp_buf, "turn-{d}", .{idx});
        try std.testing.expectEqualStrings(exp, t);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/transcript?before={s}&limit=50 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ cursor, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("entries").?.array.items.len);
        try std.testing.expect(!parsed.value.object.get("has_more").?.bool);
        try std.testing.expect(parsed.value.object.get("oldest_cursor") == null or parsed.value.object.get("oldest_cursor").? == .null);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/transcript?before=bad-cursor HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/transcript?limit=0 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }
}

test "web server tracks surface presence on WS connect and disconnect with UA detection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const token = "presence-ws-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const desktop_hdrs = try std.fmt.allocPrint(
        allocator,
        "Authorization: Bearer {s}\r\nUser-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X)\r\n",
        .{token},
    );
    defer allocator.free(desktop_hdrs);
    const mobile_hdrs = try std.fmt.allocPrint(
        allocator,
        "Authorization: Bearer {s}\r\nUser-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 17_0)\r\n",
        .{token},
    );
    defer allocator.free(mobile_hdrs);

    var desktop = try TestWsClient.connect(allocator, io, port, desktop_hdrs);
    defer desktop.close();
    {
        const snap = try desktop.readUntilEventType("snapshot", 4);
        defer allocator.free(snap);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("surface_count").?.integer);
        const surfs = parsed.value.object.get("surfaces").?.array.items;
        try std.testing.expectEqualStrings("web_desktop", surfs[0].object.get("kind").?.string);
    }

    var mobile = try TestWsClient.connect(allocator, io, port, mobile_hdrs);
    var mobile_open = true;
    defer if (mobile_open) mobile.close();
    {
        const snap = try mobile.readUntilEventType("snapshot", 4);
        defer allocator.free(snap);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, snap, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("surface_count").?.integer);
    }
    {
        const pres = try desktop.readUntilEventType("presence_update", 4);
        defer allocator.free(pres);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, pres, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("surface_count").?.integer);
        var has_mobile = false;
        for (parsed.value.object.get("surfaces").?.array.items) |s| {
            if (std.mem.eql(u8, s.object.get("kind").?.string, "web_mobile")) has_mobile = true;
        }
        try std.testing.expect(has_mobile);
    }

    mobile.close();
    mobile_open = false;
    {
        const pres = try desktop.readUntilEventType("presence_update", 6);
        defer allocator.free(pres);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, pres, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("surface_count").?.integer);
        try std.testing.expectEqualStrings("web_desktop", parsed.value.object.get("surfaces").?.array.items[0].object.get("kind").?.string);
    }
}

test "web server GET /api/models, POST /api/model, and WS set_model validate inputs and broadcast updates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ModelBridgeSpy = struct {
        model: []const u8 = "openai/gpt-4o",
        effort: []const u8 = "medium",

        fn listModels(_: *anyopaque, alloc: Allocator) Allocator.Error!?[][]u8 {
            const out = try alloc.alloc([]u8, 2);
            errdefer alloc.free(out);
            out[0] = try alloc.dupe(u8, "openai/gpt-4o");
            errdefer alloc.free(out[0]);
            out[1] = try alloc.dupe(u8, "openai/gpt-5");
            return out;
        }

        fn setModel(
            ctx: *anyopaque,
            alloc: Allocator,
            model_opt: ?[]const u8,
            effort_opt: ?[]const u8,
            _: []const u8,
        ) Allocator.Error!daemon_hub.ModelSelectionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (model_opt) |m| {
                if (std.mem.eql(u8, m, "openai/gpt-4o")) {
                    self.model = "openai/gpt-4o";
                } else if (std.mem.eql(u8, m, "openai/gpt-5")) {
                    self.model = "openai/gpt-5";
                } else {
                    const mc = try alloc.dupe(u8, self.model);
                    errdefer alloc.free(mc);
                    const ec = try alloc.dupe(u8, self.effort);
                    errdefer alloc.free(ec);
                    return .{
                        .ok = false,
                        .code = "invalid_model",
                        .message = try alloc.dupe(u8, "Unknown model"),
                        .model = mc,
                        .effort = ec,
                    };
                }
            }
            if (effort_opt) |e| {
                if (std.mem.eql(u8, e, "high")) {
                    self.effort = "high";
                } else if (std.mem.eql(u8, e, "max")) {
                    self.effort = "max";
                } else if (std.mem.eql(u8, e, "low")) {
                    self.effort = "low";
                } else {
                    self.effort = "medium";
                }
            }
            return .{
                .ok = true,
                .model = try alloc.dupe(u8, self.model),
                .effort = try alloc.dupe(u8, self.effort),
            };
        }
    };
    var spy: ModelBridgeSpy = .{};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{ .workspace = tmp.dir })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    runner.setDaemonCallbacks(.{
        .ctx = &spy,
        .on_list_models = ModelBridgeSpy.listModels,
        .on_set_model = ModelBridgeSpy.setModel,
    });
    const hub = runner.surfaceHub().?;
    try hub.setMetadata("openai/gpt-4o", "medium");

    const token = "model-switch-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/models HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqualStrings("openai/gpt-4o", obj.get("current").?.object.get("model").?.string);
        try std.testing.expectEqualStrings("medium", obj.get("current").?.object.get("effort").?.string);
        try std.testing.expectEqual(@as(usize, 2), obj.get("models").?.array.items.len);
        try std.testing.expect(obj.get("efforts").?.array.items.len >= 4);
    }

    {
        const body = "{}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/model HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    {
        const body = "{\"effort\":\"bogus\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/model HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    try hub.setTurnState(true, "streaming");
    {
        const body = "{\"model\":\"openai/gpt-5\",\"effort\":\"high\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/model HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
    }
    try hub.setTurnState(false, "idle");

    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);
    var ws_client = try TestWsClient.connect(allocator, io, port, bearer_hdr);
    defer ws_client.close();
    const ws_snap = try ws_client.readUntilEventType("snapshot", 4);
    defer allocator.free(ws_snap);

    {
        const body = "{\"model\":\"openai/gpt-5\",\"effort\":\"high\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/config/model HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("openai/gpt-5", parsed.value.object.get("model").?.string);
        try std.testing.expectEqualStrings("high", parsed.value.object.get("effort").?.string);
    }

    {
        const meta_ev = try ws_client.readUntilEventType("metadata_update", 6);
        defer allocator.free(meta_ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, meta_ev, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("openai/gpt-5", parsed.value.object.get("model").?.string);
        try std.testing.expectEqualStrings("high", parsed.value.object.get("effort").?.string);
    }

    try ws_client.sendText("{\"op\":\"set_model\",\"effort\":\"max\"}");
    {
        const meta_ev = try ws_client.readUntilEventType("metadata_update", 6);
        defer allocator.free(meta_ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, meta_ev, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("openai/gpt-5", parsed.value.object.get("model").?.string);
        try std.testing.expectEqualStrings("max", parsed.value.object.get("effort").?.string);
    }
}

test "web POST /api/submit stays foreground-only and ignores extra job fields" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "submit-test-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    for ([_]struct { body: []const u8, status: u16 }{
        .{ .body = "{\"goal\":\"Not a foreground message\"}", .status = 400 },
        .{ .body = "{\"text\":\"Regular chat\",\"model\":\"ignored/model\",\"thinking\":\"ignored\"}", .status = 200 },
        .{ .body = "{\"text\":\"Still chat\",\"goal\":\"Ignored\"}", .status = 200 },
    }) |case| {
        const req = try std.fmt.allocPrint(allocator, "POST /api/submit HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, case.body.len, case.body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(case.status, resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        if (case.status == 200) {
            try std.testing.expectEqualStrings("submit", parsed.value.object.get("op").?.string);
            try std.testing.expect(parsed.value.object.get("accepted").?.bool);
        } else {
            try std.testing.expectEqualStrings("invalid_request", parsed.value.object.get("error").?.string);
        }
    }

    const snap = try runner.store.summarySnapshot();
    defer snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), snap.requests.len);
}

test "web GET and HEAD /healthz succeed unauthenticated without sensitive state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "healthz-secret-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const get_req = try std.fmt.allocPrint(allocator, "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
    defer allocator.free(get_req);
    const get_resp = try testHttpRequest(allocator, io, port, get_req);
    defer get_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), get_resp.status);
    try std.testing.expectEqualStrings("no-store", get_resp.headerValue("Cache-Control").?);
    try std.testing.expect(std.mem.indexOf(u8, get_resp.body, token) == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, get_resp.body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("ok", parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings(build_options.version, parsed.value.object.get("version").?.string);

    const head_req = try std.fmt.allocPrint(allocator, "HEAD /healthz HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
    defer allocator.free(head_req);
    const head_resp = try testHttpRequest(allocator, io, port, head_req);
    defer head_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), head_resp.status);
    try std.testing.expectEqual(@as(usize, 0), head_resp.body.len);

    const post_req = try std.fmt.allocPrint(allocator, "POST /healthz HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 0\r\n\r\n", .{port});
    defer allocator.free(post_req);
    const post_resp = try testHttpRequest(allocator, io, port, post_req);
    defer post_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 405), post_resp.status);
}

test "web static assets serve pre-compressed gzip, Vary, strong ETag, and 304 Not Modified" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "static-gzip-etag-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const gz_req = try std.fmt.allocPrint(
        allocator,
        "GET /app.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip, deflate\r\n\r\n",
        .{port},
    );
    defer allocator.free(gz_req);
    const gz_resp = try testHttpRequest(allocator, io, port, gz_req);
    defer gz_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), gz_resp.status);
    try std.testing.expectEqualStrings("gzip", gz_resp.headerValue("Content-Encoding").?);
    try std.testing.expectEqualStrings("Accept-Encoding", gz_resp.headerValue("Vary").?);
    const etag = gz_resp.headerValue("ETag").?;
    try std.testing.expectEqual(@as(usize, 18), etag.len);
    try std.testing.expect(gz_resp.body.len * 3 < asset_app_js.len);

    var input_reader: std.Io.Reader = .fixed(gz_resp.body);
    const dec_window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(dec_window);
    var decomp = std.compress.flate.Decompress.init(&input_reader, .gzip, dec_window);
    const inflated = try decomp.reader.allocRemaining(allocator, .unlimited);
    defer allocator.free(inflated);
    try std.testing.expectEqualStrings(asset_app_js, inflated);

    const no_gz_req = try std.fmt.allocPrint(
        allocator,
        "GET /app.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip;q=0, identity\r\n\r\n",
        .{port},
    );
    defer allocator.free(no_gz_req);
    const no_gz_resp = try testHttpRequest(allocator, io, port, no_gz_req);
    defer no_gz_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), no_gz_resp.status);
    try std.testing.expect(no_gz_resp.headerValue("Content-Encoding") == null);
    try std.testing.expectEqualStrings(asset_app_js, no_gz_resp.body);

    const reval_req = try std.fmt.allocPrint(
        allocator,
        "GET /app.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip\r\nIf-None-Match: W/{s}\r\n\r\n",
        .{ port, etag },
    );
    defer allocator.free(reval_req);
    const reval_resp = try testHttpRequest(allocator, io, port, reval_req);
    defer reval_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 304), reval_resp.status);
    try std.testing.expectEqual(@as(usize, 0), reval_resp.body.len);
    try std.testing.expectEqualStrings(etag, reval_resp.headerValue("ETag").?);
    try std.testing.expectEqualStrings("Accept-Encoding", reval_resp.headerValue("Vary").?);
}

test "web HTTP/1.1 keep-alive reuses a single TCP socket across multiple requests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "keepalive-test-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    var stream = try testConnectTcp(io, port);
    defer stream.close(io);
    const fd = stream.socket.handle;

    const r1 = try std.fmt.allocPrint(allocator, "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: keep-alive\r\n\r\n", .{port});
    defer allocator.free(r1);
    try testWriteAllFd(fd, r1);
    const resp1 = try testReadHttpResponseFromFd(allocator, fd, false);
    defer resp1.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), resp1.status);
    try std.testing.expectEqualStrings("keep-alive", resp1.headerValue("Connection").?);

    const r2 = try std.fmt.allocPrint(allocator, "GET /app.css HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip\r\nConnection: keep-alive\r\n\r\n", .{port});
    defer allocator.free(r2);
    try testWriteAllFd(fd, r2);
    const resp2 = try testReadHttpResponseFromFd(allocator, fd, false);
    defer resp2.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), resp2.status);
    try std.testing.expectEqualStrings("gzip", resp2.headerValue("Content-Encoding").?);
    const css_etag = resp2.headerValue("ETag").?;

    const r3 = try std.fmt.allocPrint(allocator, "GET /app.css HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nIf-None-Match: {s}\r\nConnection: close\r\n\r\n", .{ port, css_etag });
    defer allocator.free(r3);
    try testWriteAllFd(fd, r3);
    const resp3 = try testReadHttpResponseFromFd(allocator, fd, false);
    defer resp3.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 304), resp3.status);
    try std.testing.expectEqualStrings("close", resp3.headerValue("Connection").?);
}

test "web WS batched frames and hub lines drain cleanly in O(N) without loss" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "ws-batch-test-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const auth_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(auth_hdr);
    var ws_client = try TestWsClient.connect(allocator, io, port, auth_hdr);
    defer ws_client.close();

    const snap = try ws_client.readUntilEventType("snapshot", 6);
    defer allocator.free(snap);

    const burst_count: usize = 32;
    for (0..burst_count) |_| {
        try ws_client.sendText("{\"type\":\"ping\"}");
    }
    for (0..burst_count) |_| {
        const pong = try ws_client.readUntilEventType("pong", 6);
        defer allocator.free(pong);
    }
}

test "web server /api/side-chats rejects unauth with 401 and supports full ephemeral lifecycle including 410 after erase" {
    const provider_mod = @import("../providers/provider.zig");
    const chat_mod = @import("../agent/chat.zig");
    const app_mod = @import("../tui/app.zig");
    const turn_worker_mod = @import("../agent/turn_worker.zig");
    const daemon_engine_mod = @import("daemon_engine.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "sidechat-test-token-0123456789abcdef";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const FastProvider = struct {
        fn chatProvider(self: *@This()) provider_mod.ChatProvider {
            return .{ .ptr = self, .vtable = &.{ .complete = complete } };
        }
        fn complete(_: *anyopaque, alloc: Allocator, _: Io, _: provider_mod.ChatRequest) provider_mod.ChatProvider.Error!provider_mod.ChatResponse {
            return .{
                .text = alloc.dupe(u8, "Ephemeral HTTP reply") catch return error.OutOfMemory,
                .model = alloc.dupe(u8, "openai/qwen4-35b-a3b") catch return error.OutOfMemory,
            };
        }
    };

    var prov = FastProvider{};
    var session = chat_mod.Session.init(allocator);
    defer session.deinit();
    var app = app_mod.App.init(allocator);
    defer app.deinit();
    var worker = turn_worker_mod.TurnWorker.init(allocator);
    defer worker.deinit();

    var engine = daemon_engine_mod.DaemonEngine.init(allocator, io, .{
        .runner = &runner,
        .session = &session,
        .worker = &worker,
        .app = &app,
        .provider = prov.chatProvider(),
    });
    defer engine.deinit();
    try engine.attachToRunner();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    for ([_]struct { method: []const u8, path: []const u8 }{
        .{ .method = "GET", .path = "/api/side-chats" },
        .{ .method = "POST", .path = "/api/side-chats" },
        .{ .method = "DELETE", .path = "/api/side-chats/sc_unauth" },
    }) |unauth| {
        const req = try std.fmt.allocPrint(allocator, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 0\r\n\r\n", .{ unauth.method, unauth.path, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    const start_body = "{\"mode\":\"blank\",\"initial_prompt\":\"Hello ephemeral\"}";
    const start_req = try std.fmt.allocPrint(allocator, "POST /api/side-chats HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, start_body.len, start_body });
    defer allocator.free(start_req);
    const start_resp = try testHttpRequest(allocator, io, port, start_req);
    defer start_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), start_resp.status);

    const start_parsed = try std.json.parseFromSlice(std.json.Value, allocator, start_resp.body, .{});
    defer start_parsed.deinit();
    const sc_id = start_parsed.value.object.get("side_chat_id").?.string;

    const del_req = try std.fmt.allocPrint(allocator, "DELETE /api/side-chats/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 0\r\n\r\n", .{ sc_id, port, token });
    defer allocator.free(del_req);
    const del_resp = try testHttpRequest(allocator, io, port, del_req);
    defer del_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), del_resp.status);

    const get_erased_req = try std.fmt.allocPrint(allocator, "GET /api/side-chats/{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ sc_id, port, token });
    defer allocator.free(get_erased_req);
    const get_erased_resp = try testHttpRequest(allocator, io, port, get_erased_req);
    defer get_erased_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 410), get_erased_resp.status);
}

test "web workspace endpoints require auth and block traversal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "ade-auth-test-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hello.zig", .data = "pub fn hello() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "SECRET=topsecret\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "server.key", .data = "PRIVATE KEY\n" });
    tmp.dir.symLink(io, "/etc/hosts", "escape.txt", .{}) catch {};

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
        .default_cwd = root_path,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    for ([_][]const u8{
        "GET /api/workspace/context?q=hello",
        "GET /api/workspace/file?path=src/hello.zig",
        "GET /api/workspace/diff",
        "GET /api/workspace/checkpoints",
    }) |unauth_line| {
        const req = try std.fmt.allocPrint(allocator, "{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ unauth_line, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/workspace/context?q=hello HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "src/hello.zig") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, ".env") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "server.key") == null);
    }

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/workspace/context?q=..%2Fetc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    for ([_][]const u8{
        "../../etc/passwd",
        ".env",
        ".git/config",
        "server.key",
        "escape.txt",
    }) |bad_path| {
        const req = try std.fmt.allocPrint(allocator, "GET /api/workspace/file?path={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ bad_path, port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/workspace/file?path=src/hello.zig HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "pub fn hello()") != null);
    }
}

test "web ADE git diff, hunk revert, and checkpoint dirty-guard restore" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "ade-git-test-token-0123456789abcdef";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const []const u8{
        &.{ "git", "init" },
        &.{ "git", "config", "diff.mnemonicPrefix", "true" },
        &.{ "git", "config", "user.email", "test@simplex.local" },
        &.{ "git", "config", "user.name", "Simplex Test" },
    }) |argv| {
        const res = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expect(res.term == .exited and res.term.exited == 0);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "app.txt", .data = "line1\nline2\nline3\n" });
    for ([_][]const []const u8{
        &.{ "git", "add", "app.txt" },
        &.{ "git", "commit", "-m", "initial" },
    }) |argv| {
        const res = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expect(res.term == .exited and res.term.exited == 0);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "app.txt", .data = "line1\nline2-edited\nline3\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
        .default_cwd = root_path,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    var diff_patch: []u8 = &.{};
    defer if (diff_patch.len > 0) allocator.free(diff_patch);
    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/workspace/diff HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("is_git_repo").?.bool);
        try std.testing.expect(parsed.value.object.get("dirty").?.bool);
        diff_patch = try allocator.dupe(u8, parsed.value.object.get("diff").?.string);
        try std.testing.expect(std.mem.indexOf(u8, diff_patch, "+line2-edited") != null);
    }

    var cp_ref: []u8 = &.{};
    defer if (cp_ref.len > 0) allocator.free(cp_ref);
    {
        const body = "{\"label\":\"turn-1\"}";
        const req = try std.fmt.allocPrint(allocator, "POST /api/workspace/checkpoints HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, body.len, body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        const cp_obj = parsed.value.object.get("checkpoint").?.object;
        cp_ref = try allocator.dupe(u8, cp_obj.get("ref").?.string);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "app.txt", .data = "line1\nline2-further\nline3\n" });

    {
        const body = try std.fmt.allocPrint(allocator, "{{\"ref\":\"{s}\",\"confirm_dirty\":false}}", .{cp_ref});
        defer allocator.free(body);
        const req = try std.fmt.allocPrint(allocator, "POST /api/workspace/checkpoints/restore HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, body.len, body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "dirty_worktree") != null);
    }

    {
        const body = try std.fmt.allocPrint(allocator, "{{\"ref\":\"{s}\",\"confirm_dirty\":true}}", .{cp_ref});
        defer allocator.free(body);
        const req = try std.fmt.allocPrint(allocator, "POST /api/workspace/checkpoints/restore HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, body.len, body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const content = try tmp.dir.readFileAlloc(io, "app.txt", allocator, .limited(4096));
        defer allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, "line2-edited") != null);
    }

    {
        const body = try stdio_rpc.encodeJson(allocator, .{
            .action = "revert",
            .path = "app.txt",
            .patch = diff_patch,
        });
        defer allocator.free(body);
        const req = try std.fmt.allocPrint(allocator, "POST /api/workspace/diff/hunk HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, body.len, body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const content = try tmp.dir.readFileAlloc(io, "app.txt", allocator, .limited(4096));
        defer allocator.free(content);
        try std.testing.expectEqualStrings("line1\nline2\nline3\n", content);
    }

    {
        const bad_body = "{\"action\":\"revert\",\"path\":\"app.txt\",\"patch\":\"--- a/other.txt\\n+++ b/other.txt\\n@@ -1 +1 @@\\n-a\\n+b\\n\"}";
        const req = try std.fmt.allocPrint(allocator, "POST /api/workspace/diff/hunk HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, token, bad_body.len, bad_body });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }
}

test "web /api/dock enforces auth, same-origin, path traversal, symlink escape, and sensitive path denial" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "dock-security-token-0123456789abcdef";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "assistant");
    try tmp.dir.createDirPath(io, "workspace/src");
    try tmp.dir.createDirPath(io, "outside");

    try tmp.dir.writeFile(io, .{ .sub_path = "assistant/web.token", .data = "super-secret-token\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/src/hello.zig", .data = "const a = 1;\nconst b = 2;\nconst c = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/web.token", .data = "never-expose-me\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "outside-secret\n" });

    var asst_dir = try tmp.dir.openDir(io, "assistant", .{ .iterate = true });
    defer asst_dir.close(io);
    var ws_dir = try tmp.dir.openDir(io, "workspace", .{ .iterate = true });
    defer ws_dir.close(io);

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_real = ws_buf[0..try ws_dir.realPath(io, &ws_buf)];
    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_secret_real = out_buf[0..try tmp.dir.realPathFile(io, "outside/secret.txt", &out_buf)];
    var asst_tok_buf: [std.fs.max_path_bytes]u8 = undefined;
    const asst_tok_real = asst_tok_buf[0..try tmp.dir.realPathFile(io, "assistant/web.token", &asst_tok_buf)];

    try ws_dir.symLink(io, out_secret_real, "escape_link.txt", .{});
    try ws_dir.symLink(io, "/etc/passwd", "etc_link.txt", .{});

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, asst_dir, .{
        .workspace = ws_dir,
        .default_cwd = ws_real,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .dock_workspace_roots = &.{ws_real},
    });
    defer srv.stop();
    const port = srv.boundPort();

    for ([_][]const u8{
        "GET /api/dock/file?path=src/hello.zig HTTP/1.1",
        "GET /api/dock/files?q=hello HTTP/1.1",
        "GET /api/dock/diff HTTP/1.1",
        "GET /api/dock/processes HTTP/1.1",
    }) |req_line| {
        const req = try std.fmt.allocPrint(allocator, "{s}\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ req_line, port });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const body = "{\"command\":\"echo hi\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/dock/exec HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/file?path=src/hello.zig HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "forbidden_origin") != null);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/diff HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nOrigin: https://evil.example\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "forbidden_origin") != null);
    }

    const forbidden_paths = [_][]const u8{
        "../outside/secret.txt",
        "src/../../outside/secret.txt",
        "escape_link.txt",
        "etc_link.txt",
        "web.token",
        "/etc/shadow",
        "/home/agent/.ssh/id_rsa",
        out_secret_real,
        asst_tok_real,
    };
    for (forbidden_paths) |bad_path| {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/file?path={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ bad_path, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "forbidden_path") != null);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/file?path=src/hello.zig HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("src/hello.zig", parsed.value.object.get("rel_path").?.string);
        try std.testing.expectEqualStrings("zig", parsed.value.object.get("language").?.string);
        try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("total_lines").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, parsed.value.object.get("content").?.string, "const b = 2;") != null);
    }

    {
        const abs_file = try std.fmt.allocPrint(allocator, "{s}/src/hello.zig", .{ws_real});
        defer allocator.free(abs_file);
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/file?path={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ abs_file, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/files?q=hlo HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "src/hello.zig") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "web.token") == null);
    }

    {
        const body = "{\"command\":\"echo dock_exec_ok\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/dock/exec HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("exit_code").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, parsed.value.object.get("stdout").?.string, "dock_exec_ok") != null);
    }

    {
        const body = "{\"command\":\"pwd\",\"cwd\":\"/etc\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/dock/exec HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }
}

test "web /api/dock/diff reports clean repo and live unified diffs with +/- counts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "dock-diff-token-0123456789abcdef";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "assistant");
    try tmp.dir.createDirPath(io, "repo");
    var asst_dir = try tmp.dir.openDir(io, "assistant", .{ .iterate = true });
    defer asst_dir.close(io);
    var repo_dir = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer repo_dir.close(io);

    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo_real = repo_buf[0..try repo_dir.realPath(io, &repo_buf)];

    const git_setup = [_][]const []const u8{
        &.{ "git", "init", "-b", "main" },
        &.{ "git", "config", "diff.noPrefix", "true" },
        &.{ "git", "config", "user.name", "Simplex Test" },
        &.{ "git", "config", "user.email", "test@simplex.local" },
    };
    for (git_setup) |argv| {
        const res = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = repo_real } });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expect(res.term == .exited and res.term.exited == 0);
    }

    try repo_dir.writeFile(io, .{ .sub_path = "app.txt", .data = "line1\nline2\nline3\n" });
    for ([_][]const []const u8{
        &.{ "git", "add", "app.txt" },
        &.{ "git", "commit", "-m", "initial" },
    }) |argv| {
        const res = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = repo_real } });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expect(res.term == .exited and res.term.exited == 0);
    }

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, asst_dir, .{
        .workspace = repo_dir,
        .default_cwd = repo_real,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .dock_workspace_roots = &.{repo_real},
    });
    defer srv.stop();
    const port = srv.boundPort();

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/diff HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("is_git_repo").?.bool);
        try std.testing.expect(parsed.value.object.get("clean").?.bool);
        try std.testing.expectEqualStrings("main", parsed.value.object.get("branch").?.string);
    }

    try repo_dir.writeFile(io, .{ .sub_path = "app.txt", .data = "line1\nline2_changed\nline3\nline4_added\n" });
    try repo_dir.writeFile(io, .{ .sub_path = "new_note.md", .data = "# Hello\nWorld\n" });

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/dock/diff HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("clean").?.bool);
        try std.testing.expect(parsed.value.object.get("total_additions").?.integer >= 3);
        try std.testing.expect(parsed.value.object.get("total_deletions").?.integer >= 1);
        const files = parsed.value.object.get("files").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), files.len);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "line2_changed") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "new_note.md") != null);
    }
}

test "web browser endpoints enforce auth, origin checks, session validation, and graceful degradation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "browser-auth-token-0123456789abcdef";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "profiles/github");
    try tmp.dir.createDirPath(io, "profiles/work-sso");
    const profiles_path = try tmp.dir.realPathFileAlloc(io, "profiles", allocator);
    defer allocator.free(profiles_path);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .agent_browser_bin = "/nonexistent/agent-browser-for-unit-test",
        .browser_profiles_dir = profiles_path,
    });
    defer srv.stop();
    const port = srv.boundPort();

    inline for ([_][]const u8{
        "GET /api/browser/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
        "POST /api/browser/sessions/launch HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "POST /api/browser/sessions/navigate HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "POST /api/browser/sessions/stop HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "POST /api/browser/sessions/viewport HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "POST /api/browser/sessions/tab HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "POST /api/browser/sessions/inspect HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}",
        "GET /ws/browser?session=default HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    }) |tmpl| {
        const req = try std.fmt.allocPrint(allocator, tmpl, .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/browser/sessions/launch HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{{}}",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /ws/browser?session=default HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/browser/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(false, parsed.value.object.get("available").?.bool);
        const profs = parsed.value.object.get("profiles").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), profs.len);
        try std.testing.expectEqualStrings("github", profs[0].string);
        try std.testing.expectEqualStrings("work-sso", profs[1].string);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /ws/browser?session=../escape HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    inline for ([_][]const u8{
        "/api/browser/sessions/viewport",
        "/api/browser/sessions/tab",
        "/api/browser/sessions/inspect",
    }) |ep| {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{{}}",
            .{ ep, port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }

    {
        const body = "{\"session\":\"default\",\"url\":\"http://169.254.169.254/latest/meta-data/\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/browser/sessions/launch HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "blocked_url_host") != null);
    }

    {
        const body = "{\"session\":\"default\"}";
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /api/browser/sessions/inspect HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, body.len, body },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    inline for ([_][2][]const u8{
        .{ "/api/browser/sessions/viewport", "{\"session\":\"default\",\"width\":800,\"height\":600,\"scale\":2}" },
        .{ "/api/browser/sessions/tab", "{\"session\":\"default\",\"action\":\"new\"}" },
        .{ "/api/browser/sessions/inspect", "{\"session\":\"default\",\"x\":120,\"y\":240}" },
    }) |pair| {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ pair[0], port, token, pair[1].len, pair[1] },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 503), resp.status);
    }
}

test "web server /ws/browser proxies bidirectional WebSocket frames over loopback after auth" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "browser-proxy-token-0123456789abcdef";

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var upstream_listener = try addr.listen(io, .{ .reuse_address = true });
    defer _ = std.c.close(upstream_listener.socket.handle);
    const upstream_port = upstream_listener.socket.address.getPort();

    const MockUpstreamCtx = struct {
        listen_fd: std.posix.fd_t,
    };
    const mockThread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: MockUpstreamCtx) void {
            var storage: std.posix.sockaddr.storage = std.mem.zeroes(std.posix.sockaddr.storage);
            var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
            const rc = std.c.accept(ctx.listen_fd, @ptrCast(&storage), &len);
            if (rc < 0) return;
            const fd: std.posix.fd_t = @intCast(rc);
            defer _ = std.c.close(fd);

            var req_buf: [2048]u8 = undefined;
            var total: usize = 0;
            while (total < req_buf.len) {
                const n = testReadSomeFd(fd, req_buf[total..], 3_000) catch return;
                if (n == 0) return;
                total += n;
                if (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") != null) break;
            }
            const req = req_buf[0..total];
            var key: []const u8 = "";
            var lines = std.mem.splitSequence(u8, req, "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "Sec-WebSocket-Key:")) {
                    key = std.mem.trim(u8, line["Sec-WebSocket-Key:".len..], " \t");
                    break;
                }
            }
            if (key.len == 0) return;
            var accept: [28]u8 = undefined;
            computeWsAcceptKey(key, &accept);

            const hello_payload = "{\"type\":\"status\",\"connected\":true,\"viewportWidth\":1280,\"viewportHeight\":720}";
            var resp_buf: [512]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                .{accept[0..]},
            ) catch return;
            testWriteAllFd(fd, resp) catch return;

            var frame_hdr: [2]u8 = .{ 0x81, @intCast(hello_payload.len) };
            testWriteAllFd(fd, &frame_hdr) catch return;
            testWriteAllFd(fd, hello_payload) catch return;

            var in_buf: [1024]u8 = undefined;
            const got = testReadSomeFd(fd, &in_buf, 3_000) catch return;
            if (got < 6) return;
            const payload_len: usize = @intCast(in_buf[1] & 0x7f);
            if (got < 6 + payload_len) return;
            const mask = in_buf[2..6];
            var decoded: [256]u8 = undefined;
            for (0..payload_len) |i| {
                decoded[i] = in_buf[6 + i] ^ mask[i % 4];
            }
            if (std.mem.indexOf(u8, decoded[0..payload_len], "input_mouse") != null) {
                const reply = "{\"type\":\"frame\",\"seq\":1,\"data\":\"AAAA\"}";
                var r_hdr: [2]u8 = .{ 0x81, @intCast(reply.len) };
                testWriteAllFd(fd, &r_hdr) catch return;
                testWriteAllFd(fd, reply) catch return;
            }
        }
    }.run, .{MockUpstreamCtx{ .listen_fd = upstream_listener.socket.handle }});
    defer mockThread.join();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fake_script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\n" ++
            "case \"$*\" in\n" ++
            "  *\"session list\"*) printf '{{\"success\":true,\"data\":{{\"sessions\":[\"demo\"]}}}}\n' ;;\n" ++
            "  *\"stream status\"*) printf '{{\"success\":true,\"data\":{{\"connected\":true,\"enabled\":true,\"port\":{d}}}}}\n' ;;\n" ++
            "  *) printf '{{\"success\":true,\"data\":{{}}}}\n' ;;\n" ++
            "esac\n",
        .{upstream_port},
    );
    defer allocator.free(fake_script);
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-agent-browser.sh", .data = fake_script });
    const fake_path = try tmp.dir.realPathFileAlloc(io, "fake-agent-browser.sh", allocator);
    defer allocator.free(fake_path);
    var z_buf: [4096]u8 = undefined;
    @memcpy(z_buf[0..fake_path.len], fake_path);
    z_buf[fake_path.len] = 0;
    _ = std.c.chmod(@ptrCast(&z_buf), 0o755);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .agent_browser_bin = fake_path,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);

    var ws = try TestWsClient.connectPath(allocator, io, port, "/ws/browser?session=demo&pacing=ack&maxFps=15", bearer_hdr);
    defer ws.close();

    const status_msg = try ws.readFrame(3_000);
    defer allocator.free(status_msg.payload);
    try std.testing.expect(std.mem.indexOf(u8, status_msg.payload, "\"type\":\"status\"") != null);

    try ws.sendText("{\"type\":\"input_mouse\",\"eventType\":\"mousePressed\",\"x\":10,\"y\":20}");

    const frame_msg = try ws.readFrame(3_000);
    defer allocator.free(frame_msg.payload);
    try std.testing.expect(std.mem.indexOf(u8, frame_msg.payload, "\"type\":\"frame\"") != null);
}

test {
    _ = browser_bridge;
}

test "web browser CLI jobs run off serveLoop without stalling /api/status and coalesce concurrent session lists" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const token = "browser-async-token-0123456789abcdef";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const counter_path = try std.fs.path.join(allocator, &.{ tmp_path, "calls.log" });
    defer allocator.free(counter_path);
    const script_path = try std.fs.path.join(allocator, &.{ tmp_path, "fake-agent-browser.sh" });
    defer allocator.free(script_path);

    const script_body = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\n" ++
            "echo call >> \"{s}\"\n" ++
            "sleep 0.25\n" ++
            "echo '{{\"success\":true,\"data\":{{\"sessions\":[]}}}}'\n",
        .{counter_path},
    );
    defer allocator.free(script_body);
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-agent-browser.sh", .data = script_body });
    var z_buf: [4096]u8 = undefined;
    @memcpy(z_buf[0..script_path.len], script_path);
    z_buf[script_path.len] = 0;
    _ = std.c.chmod(@ptrCast(&z_buf), 0o755);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .agent_browser_bin = script_path,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const FetchCtx = struct {
        allocator: Allocator,
        io: Io,
        port: u16,
        token: []const u8,
        status: u16 = 0,
    };
    var c1 = FetchCtx{ .allocator = allocator, .io = io, .port = port, .token = token };
    var c2 = FetchCtx{ .allocator = allocator, .io = io, .port = port, .token = token };

    const Worker = struct {
        fn run(ctx: *FetchCtx) void {
            const req = std.fmt.allocPrint(
                ctx.allocator,
                "GET /api/browser/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
                .{ ctx.port, ctx.token },
            ) catch return;
            defer ctx.allocator.free(req);
            const resp = testHttpRequest(ctx.allocator, ctx.io, ctx.port, req) catch return;
            defer resp.deinit(ctx.allocator);
            ctx.status = resp.status;
        }
    };

    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&c1});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&c2});

    try io.sleep(.fromMilliseconds(40), .awake);
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    const status_req = try std.fmt.allocPrint(
        allocator,
        "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
        .{ port, token },
    );
    defer allocator.free(status_req);
    const status_resp = try testHttpRequest(allocator, io, port, status_req);
    defer status_resp.deinit(allocator);
    const elapsed_ms = std.Io.Clock.awake.now(io).toMilliseconds() - start_ms;

    t1.join();
    t2.join();

    try std.testing.expectEqual(@as(u16, 200), status_resp.status);
    try std.testing.expect(elapsed_ms < 180);
    try std.testing.expectEqual(@as(u16, 200), c1.status);
    try std.testing.expectEqual(@as(u16, 200), c2.status);

    const log_data = try tmp.dir.readFileAlloc(io, "calls.log", allocator, .limited(1024));
    defer allocator.free(log_data);
    var lines_count: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, log_data, " \t\r\n"), '\n');
    while (it.next()) |line| {
        if (line.len > 0) lines_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), lines_count);
}

test "WebServer serves /api/prototypes, /prototypes/* with WASM+SAMEORIGIN, enforces auth/traversal, and preserves root DENY CSP" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "prototypes/zig-wasm");
    try tmp.dir.writeFile(io, .{
        .sub_path = "prototypes/zig-wasm/meta.json",
        .data = "{\"title\":\"Zig WASM\",\"description\":\"Hybrid engine\",\"tags\":[\"wasm\"]}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "prototypes/zig-wasm/index.html",
        .data = "<!doctype html><title>Zig WASM</title>",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "prototypes/zig-wasm/core.wasm",
        .data = "\x00asm\x01\x00\x00\x00",
    });

    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_root);
    const protos_dir = try std.fs.path.join(allocator, &.{ tmp_root, "prototypes" });
    defer allocator.free(protos_dir);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const token = "proto-test-secret-token-1234";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .prototypes_dir = protos_dir,
    });
    defer srv.stop();
    const port = srv.boundPort();

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/prototypes HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /prototypes/zig-wasm/core.wasm HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/prototypes HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"slug\":\"zig-wasm\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"title\":\"Zig WASM\"") != null);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /prototypes/zig-wasm/core.wasm HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("application/wasm", resp.headerValue("Content-Type").?);
        try std.testing.expectEqualStrings("SAMEORIGIN", resp.headerValue("X-Frame-Options").?);
        try std.testing.expect(std.mem.indexOf(u8, resp.headerValue("Content-Security-Policy").?, "'wasm-unsafe-eval'") != null);
        try std.testing.expectEqualStrings("\x00asm\x01\x00\x00\x00", resp.body);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /prototypes/zig-wasm/../../etc/passwd HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("DENY", resp.headerValue("X-Frame-Options").?);
        const root_csp = resp.headerValue("Content-Security-Policy").?;
        try std.testing.expect(std.mem.indexOf(u8, root_csp, "frame-ancestors 'none'") != null);
        try std.testing.expect(std.mem.indexOf(u8, root_csp, "'wasm-unsafe-eval'") != null);
        try std.testing.expect(std.mem.indexOf(u8, root_csp, "'unsafe-eval'") == null);
        try std.testing.expect(std.mem.indexOf(u8, root_csp, "'unsafe-inline'") == null);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /ade/bridge.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("gzip", resp.headerValue("Content-Encoding").?);
        try std.testing.expect(resp.headerValue("ETag") != null);
    }
}

test "WebServer GET /api/skills enforces auth and returns discovered global and workspace SKILL.md entries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.agents/skills/megacook");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/megacook/SKILL.md", .data =
        \\---
        \\name: megacook
        \\description: Rewrite a simple task into an ambitious prompt
        \\---
        \\# Megacook
        \\
    });

    try tmp.dir.createDirPath(io, "workspace/.simplex/skills/deploy-check");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.simplex/skills/deploy-check/SKILL.md", .data =
        \\---
        \\name: deploy-check
        \\description: Verify deployment safety gates
        \\---
        \\# Deploy check
        \\
    });

    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_root);
    const home_dir = try std.fs.path.join(allocator, &.{ tmp_root, "home" });
    defer allocator.free(home_dir);
    const ws_dir = try std.fs.path.join(allocator, &.{ tmp_root, "workspace" });
    defer allocator.free(ws_dir);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
        .default_cwd = ws_dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const token = "skills-test-secret-token-1234";
    const srv = try WebServer.start(allocator, io, runner.controlServer().?, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .skills_home_dir = home_dir,
    });
    defer srv.stop();
    const port = srv.boundPort();

    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/skills HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(allocator, "GET /api/skills HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, token });
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"name\":\"megacook\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"scope\":\"global\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"name\":\"deploy-check\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"scope\":\"project\"") != null);
    }
}

test "web server serves ghostty-vt.wasm with application/wasm, gzip, ETag, and wasm-unsafe-eval CSP" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;

    const token = "wasm-asset-token-0123456789abcdef";
    const srv = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer srv.stop();
    const port = srv.boundPort();

    const req = try std.fmt.allocPrint(
        allocator,
        "GET /terminal/ghostty-vt.wasm HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept-Encoding: gzip\r\n\r\n",
        .{port},
    );
    defer allocator.free(req);
    const resp = try testHttpRequest(allocator, io, port, req);
    defer resp.deinit(allocator);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("application/wasm", resp.headerValue("Content-Type").?);
    try std.testing.expectEqualStrings("gzip", resp.headerValue("Content-Encoding").?);
    const etag = resp.headerValue("ETag").?;
    try std.testing.expect(etag.len > 4);
    const csp = resp.headerValue("Content-Security-Policy").?;
    try std.testing.expect(std.mem.indexOf(u8, csp, "script-src 'self' 'wasm-unsafe-eval'") != null);
    try std.testing.expect(std.mem.indexOf(u8, csp, "style-src 'self'") != null);
    try std.testing.expect(resp.body.len > 10000 and resp.body.len < asset_terminal_ghostty_wasm.len);

    const cond_req = try std.fmt.allocPrint(
        allocator,
        "GET /terminal/ghostty-vt.wasm HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nIf-None-Match: {s}\r\n\r\n",
        .{ port, etag },
    );
    defer allocator.free(cond_req);
    const cond_resp = try testHttpRequest(allocator, io, port, cond_req);
    defer cond_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 304), cond_resp.status);
}

test "web server /api/terminal/* and /ws/terminal enforce auth, origin, cwd containment, PTY I/O, and scrollback replay" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_tmp = std.testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    const dir_path = try ws_tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir_path);

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;

    const token = "terminal-auth-token-0123456789abcdef";
    const roots = [_][]const u8{dir_path};
    const srv = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
        .dock_workspace_roots = &roots,
    });
    defer srv.stop();
    const port = srv.boundPort();

    {
        const unauth_req = try std.fmt.allocPrint(
            allocator,
            "GET /api/terminal/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
            .{port},
        );
        defer allocator.free(unauth_req);
        const unauth_resp = try testHttpRequest(allocator, io, port, unauth_req);
        defer unauth_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), unauth_resp.status);
    }

    {
        const bad_origin_req = try std.fmt.allocPrint(
            allocator,
            "POST /api/terminal/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: simplex_session={s}\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{{}}",
            .{ port, token },
        );
        defer allocator.free(bad_origin_req);
        const bad_origin_resp = try testHttpRequest(allocator, io, port, bad_origin_req);
        defer bad_origin_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), bad_origin_resp.status);
    }

    {
        const escape_body = "{\"cwd\":\"/etc\"}";
        const escape_req = try std.fmt.allocPrint(
            allocator,
            "POST /api/terminal/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, escape_body.len, escape_body },
        );
        defer allocator.free(escape_req);
        const escape_resp = try testHttpRequest(allocator, io, port, escape_req);
        defer escape_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), escape_resp.status);
    }

    {
        const ro_body = "{\"readonly\":true}";
        const ro_req = try std.fmt.allocPrint(
            allocator,
            "POST /api/terminal/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, token, ro_body.len, ro_body },
        );
        defer allocator.free(ro_req);
        const ro_resp = try testHttpRequest(allocator, io, port, ro_req);
        defer ro_resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), ro_resp.status);
    }

    const spawn_body = "{\"title\":\"shell-e2e\",\"cols\":100,\"rows\":30}";
    const spawn_req = try std.fmt.allocPrint(
        allocator,
        "POST /api/terminal/sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ port, token, spawn_body.len, spawn_body },
    );
    defer allocator.free(spawn_req);
    const spawn_resp = try testHttpRequest(allocator, io, port, spawn_req);
    defer spawn_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 201), spawn_resp.status);

    const spawn_parsed = try std.json.parseFromSlice(std.json.Value, allocator, spawn_resp.body, .{});
    defer spawn_parsed.deinit();
    const sess_id = spawn_parsed.value.object.get("session").?.object.get("id").?.string;

    const bearer_hdr = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token});
    defer allocator.free(bearer_hdr);
    const ws_path = try std.fmt.allocPrint(allocator, "/ws/terminal?session={s}", .{sess_id});
    defer allocator.free(ws_path);

    {
        var ws_client = try TestWsClient.connectPath(allocator, io, port, ws_path, bearer_hdr);
        defer ws_client.close();

        const hello = try ws_client.readFrame(3_000);
        defer allocator.free(hello.payload);
        try std.testing.expectEqual(@as(u8, 0x1), hello.opcode);
        try std.testing.expect(std.mem.indexOf(u8, hello.payload, "\"type\":\"hello\"") != null);

        try ws_client.sendMaskedFrame(true, 0x2, "echo WS_TERMINAL_ROUNDTRIP_OK\n");

        var seen_ok = false;
        var tries: usize = 0;
        while (tries < 30 and !seen_ok) : (tries += 1) {
            const frame = ws_client.readFrame(1_000) catch break;
            defer allocator.free(frame.payload);
            if (frame.opcode == 0x2 and std.mem.indexOf(u8, frame.payload, "WS_TERMINAL_ROUNDTRIP_OK") != null) {
                seen_ok = true;
            }
        }
        try std.testing.expect(seen_ok);
    }

    {
        var ws_reconn = try TestWsClient.connectPath(allocator, io, port, ws_path, bearer_hdr);
        defer ws_reconn.close();

        var saw_replayed = false;
        var tries: usize = 0;
        while (tries < 20) : (tries += 1) {
            const frame = ws_reconn.readFrame(1_500) catch break;
            defer allocator.free(frame.payload);
            if (frame.opcode == 0x2 and std.mem.indexOf(u8, frame.payload, "WS_TERMINAL_ROUNDTRIP_OK") != null) {
                saw_replayed = true;
            }
            if (frame.opcode == 0x1 and std.mem.indexOf(u8, frame.payload, "\"type\":\"replay_end\"") != null) {
                break;
            }
        }
        try std.testing.expect(saw_replayed);
    }

    const del_req = try std.fmt.allocPrint(
        allocator,
        "DELETE /api/terminal/sessions?session={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
        .{ sess_id, port, token },
    );
    defer allocator.free(del_req);
    const del_resp = try testHttpRequest(allocator, io, port, del_req);
    defer del_resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), del_resp.status);
}

test "web server SPA deep-link fallback serves index.html with security headers while preserving API, WS, and asset 404s" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();

    const ctrl = runner.controlServer().?;
    const token = "spa-fallback-token-0123456789abcdef";
    const web = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = token,
    });
    defer web.stop();
    const port = web.boundPort();

    const spa_paths = [_][]const u8{
        "/work",
        "/work/recent",
        "/spaces/alpha",
        "/spaces/alpha/recent?q=auth&selected=fix-login--dlg_42",
        "/work/fix-login--dlg_42",
        "/work/fix-login--dlg_42/review/code-diff",
        "/review/latest",
        "/unknown/deep/route",
    };
    for (spa_paths) |p| {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/html,application/xhtml+xml,*/*;q=0.8\r\nSec-Fetch-Dest: document\r\n\r\n",
            .{ p, port },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", resp.headerValue("Content-Type").?);
        try std.testing.expectEqualStrings("no-cache", resp.headerValue("Cache-Control").?);
        try std.testing.expectEqualStrings("nosniff", resp.headerValue("X-Content-Type-Options").?);
        try std.testing.expectEqualStrings("DENY", resp.headerValue("X-Frame-Options").?);
        try std.testing.expect(std.mem.indexOf(u8, resp.headerValue("Content-Security-Policy").?, "default-src 'self'") != null);
        try std.testing.expectEqualStrings(asset_index_html, resp.body);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "HEAD /work/fix-login--dlg_42 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/html\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", resp.headerValue("Content-Type").?);
        try std.testing.expectEqual(@as(usize, 0), resp.body.len);
        const cl = try std.fmt.allocPrint(allocator, "{d}", .{asset_index_html.len});
        defer allocator.free(cl);
        try std.testing.expectEqualStrings(cl, resp.headerValue("Content-Length").?);
    }

    const not_found_paths = [_][]const u8{
        "/api",
        "/ws/extra",
        "/missing.js",
        "/missing.css",
        "/favicon.ico",
        "/robots.txt",
        "/assets/logo.png",
        "/work/data.json",
        "/work/../secret",
        "/work/%2e%2e/secret",
        "//evil.example/work",
    };
    for (not_found_paths) |p| {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/html,*/*\r\n\r\n",
            .{ p, port },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
        try std.testing.expectEqualStrings("application/json; charset=utf-8", resp.headerValue("Content-Type").?);
    }

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/nonexistent HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nAccept: text/html,*/*\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
        try std.testing.expectEqualStrings("application/json; charset=utf-8", resp.headerValue("Content-Type").?);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/uploads/missingfile HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nAccept: text/html,*/*\r\n\r\n",
            .{ port, token },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
        try std.testing.expectEqualStrings("application/json; charset=utf-8", resp.headerValue("Content-Type").?);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/nonexistent HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/html,*/*\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        try std.testing.expectEqualStrings("application/json; charset=utf-8", resp.headerValue("Content-Type").?);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /work HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: application/json\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /work HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: */*\r\nSec-Fetch-Dest: script\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }
    {
        const req = try std.fmt.allocPrint(
            allocator,
            "POST /work/fix-login--dlg_42 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAccept: text/html\r\nContent-Length: 0\r\n\r\n",
            .{port},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }
}

fn createTestServerStopped(allocator: Allocator, io: Io, control: *control_socket.Server) !*WebServer {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const listener = try address.listen(io, .{ .reuse_address = true });
    errdefer _ = std.c.close(listener.socket.handle);
    const actual_port = listener.socket.address.getPort();
    setNonBlocking(listener.socket.handle);
    setCloseOnExec(listener.socket.handle);

    const bound_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{actual_port});
    errdefer allocator.free(bound_url);
    const token_copy = try allocator.dupe(u8, "test-unit-token-0123456789abcdef");
    errdefer allocator.free(token_copy);
    var token_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token_copy, &token_hash, .{});

    var static_assets = try StaticAssetCache.init(allocator);
    errdefer static_assets.deinit(allocator);

    const srv = try allocator.create(WebServer);
    errdefer allocator.destroy(srv);
    srv.* = .{
        .allocator = allocator,
        .io = io,
        .control = control,
        .listen_fd = listener.socket.handle,
        .bound_port = actual_port,
        .bound_url = bound_url,
        .token = token_copy,
        .token_hash = token_hash,
        .wake = WakePipe.init(),
        .browser_work_wake = WakePipe.init(),
        .static_assets = static_assets,
        .pty = pty_bridge.PtyManager.init(allocator),
    };
    return srv;
}

fn makeTestSocketPair() ![2]std.posix.fd_t {
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.Unexpected;
    }
    setNonBlocking(pair[0]);
    setNonBlocking(pair[1]);
    setCloseOnExec(pair[0]);
    setCloseOnExec(pair[1]);
    disableSigpipe(pair[0]);
    disableSigpipe(pair[1]);
    return pair;
}

test "ID-keyed PtyPollTrack ignores deleted session after same-tick orderedRemove without dispatching to wrong PTY" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try createTestServerStopped(allocator, io, runner.controlServer().?);
    defer srv.stop();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = try allocator.dupe(u8, root_buf[0..root_len]);
    const roots = try allocator.alloc([]u8, 1);
    roots[0] = root;
    const ctx = web_dock.WorkspaceContext{
        .roots = roots,
        .assistant_dir = null,
        .home_dir = null,
    };
    defer ctx.deinit(allocator);

    const s1 = try srv.pty.spawn(io, &ctx, .{ .title = "pty-one" }, 1000);
    const s2 = try srv.pty.spawn(io, &ctx, .{ .title = "pty-two" }, 1001);
    const id1 = try allocator.dupe(u8, s1.id);
    defer allocator.free(id1);
    const fd1 = s1.masterFd() orelse return error.TestUnexpectedResult;
    const fd2 = s2.masterFd() orelse return error.TestUnexpectedResult;

    try std.testing.expect(srv.pty.enqueueInput(s2, "echo STAY_ALIVE\n", 1002));
    var wait_attempts: usize = 0;
    while (wait_attempts < 40) : (wait_attempts += 1) {
        var wpfd = [_]std.posix.pollfd{.{ .fd = fd2, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&wpfd, 20) catch 0) > 0) break;
    }

    var pt1 = PtyPollTrack{ .master_fd = fd1, .pfd_idx = 0 };
    @memcpy(pt1.session_id[0..s1.id.len], s1.id);
    pt1.session_id_len = @intCast(s1.id.len);

    var pt2 = PtyPollTrack{ .master_fd = fd2, .pfd_idx = 1 };
    @memcpy(pt2.session_id[0..s2.id.len], s2.id);
    pt2.session_id_len = @intCast(s2.id.len);

    const tracks = [_]PtyPollTrack{ pt1, pt2 };
    const pfds = [_]std.posix.pollfd{
        .{ .fd = fd1, .events = std.posix.POLL.IN, .revents = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR },
        .{ .fd = fd2, .events = std.posix.POLL.IN, .revents = 0 },
    };

    try std.testing.expect(srv.pty.deleteSession(id1, 1005));
    try std.testing.expectEqual(@as(usize, 1), srv.pty.sessions.items.len);
    try std.testing.expectEqualStrings(s2.id, srv.pty.sessions.items[0].id);

    const s2_bytes_before = s2.scrollback.len;
    srv.dispatchPtyPollTracks(&tracks, &pfds, 1006);

    try std.testing.expect(s2.isAlive());
    try std.testing.expectEqual(@as(?std.posix.fd_t, fd2), s2.masterFd());
    try std.testing.expectEqual(s2_bytes_before, s2.scrollback.len);

    const client_pair = try makeTestSocketPair();
    defer _ = std.c.close(client_pair[1]);
    const term_conn = try allocator.create(ClientConn);
    var term_state = WsTerminalState{ .last_ping_ms = 1000 };
    @memcpy(term_state.session_id[0..id1.len], id1);
    term_state.session_id_len = @intCast(id1.len);
    term_conn.* = .{
        .id = 77,
        .fd = client_pair[0],
        .peer_ip = std.mem.zeroes([16]u8),
        .state = .{ .ws_terminal = term_state },
        .last_activity_ms = 1000,
    };
    try srv.conns.append(allocator, term_conn);

    srv.closeOrphanedTerminalClients(1010);
    try std.testing.expect(term_conn.state == .ws_closing or term_conn.state == .closed);

    var frame_buf: [16]u8 = undefined;
    const got = try testReadSomeFd(client_pair[1], &frame_buf, 1_000);
    try std.testing.expect(got >= 4);
    try std.testing.expectEqual(@as(u8, 0x88), frame_buf[0]);
    try std.testing.expectEqual(@as(u16, 1000), std.mem.readInt(u16, frame_buf[2..4], .big));
}

test "ws_proxy upstream EOF initiates ws_closing instead of http_writing_close, evicts half-open zombies, and participates in gracefulCloseWebSockets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try createTestServerStopped(allocator, io, runner.controlServer().?);
    defer srv.stop();

    {
        const client_pair = try makeTestSocketPair();
        defer _ = std.c.close(client_pair[1]);
        const proxy_pair = try makeTestSocketPair();
        const raw_proxy_fd = proxy_pair[0];

        const conn = try allocator.create(ClientConn);
        conn.* = .{
            .id = 1,
            .fd = client_pair[0],
            .peer_ip = std.mem.zeroes([16]u8),
            .state = .{ .ws_proxy = .{
                .proxy_fd = proxy_pair[0],
                .last_client_activity_ms = 1000,
            } },
            .last_activity_ms = 1000,
        };
        try srv.conns.append(allocator, conn);

        const data_frame = [_]u8{ 0x81, 0x02, 'o', 'k' };
        try testWriteAllFd(proxy_pair[1], &data_frame);
        _ = std.c.close(proxy_pair[1]);

        srv.handleProxyReadable(conn, 1500);
        try std.testing.expect(conn.state != .http_write);
        try std.testing.expect(conn.state == .ws_closing or conn.state == .closed);

        const fd_check = std.c.fcntl(raw_proxy_fd, std.posix.F.GETFD);
        try std.testing.expect(fd_check < 0);

        var out_buf: [64]u8 = undefined;
        var total: usize = 0;
        while (total < 8) {
            const n = testReadSomeFd(client_pair[1], out_buf[total..], 1_000) catch break;
            if (n == 0) break;
            total += n;
        }
        try std.testing.expectEqual(@as(usize, 8), total);
        try std.testing.expectEqualSlices(u8, &data_frame, out_buf[0..4]);
        try std.testing.expectEqual(@as(u8, 0x88), out_buf[4]);
        try std.testing.expectEqual(@as(u16, 1001), std.mem.readInt(u16, out_buf[6..8], .big));
    }

    {
        const client_pair = try makeTestSocketPair();
        defer _ = std.c.close(client_pair[1]);
        const proxy_pair = try makeTestSocketPair();
        defer _ = std.c.close(proxy_pair[1]);

        const conn = try allocator.create(ClientConn);
        conn.* = .{
            .id = 2,
            .fd = client_pair[0],
            .peer_ip = std.mem.zeroes([16]u8),
            .state = .{ .ws_proxy = .{
                .proxy_fd = proxy_pair[0],
                .last_client_activity_ms = 1000,
            } },
            .last_activity_ms = 1000,
        };
        try srv.conns.append(allocator, conn);

        const upstream_frame = [_]u8{ 0x81, 0x01, 'z' };
        try testWriteAllFd(proxy_pair[1], &upstream_frame);
        srv.handleProxyReadable(conn, 120_500);
        try std.testing.expect(conn.state == .ws_proxy);
        try std.testing.expectEqual(@as(i64, 120_500), conn.last_activity_ms);
        try std.testing.expectEqual(@as(i64, 1000), conn.state.ws_proxy.last_client_activity_ms);

        srv.housekeepConnections(121_500);
        try std.testing.expect(conn.state != .ws_proxy);
        try std.testing.expect(conn.state == .ws_closing or conn.state == .closed);
    }

    {
        const client_pair = try makeTestSocketPair();
        defer _ = std.c.close(client_pair[1]);
        const proxy_pair = try makeTestSocketPair();
        defer _ = std.c.close(proxy_pair[1]);

        const conn = try allocator.create(ClientConn);
        conn.* = .{
            .id = 3,
            .fd = client_pair[0],
            .peer_ip = std.mem.zeroes([16]u8),
            .state = .{ .ws_proxy = .{
                .proxy_fd = proxy_pair[0],
                .last_client_activity_ms = 2000,
            } },
            .last_activity_ms = 2000,
        };
        try srv.conns.append(allocator, conn);

        srv.stop_ws_close_code.store(1012, .release);
        var pfds: std.ArrayList(std.posix.pollfd) = .empty;
        defer pfds.deinit(allocator);
        srv.gracefulCloseWebSockets(&pfds);

        try std.testing.expect(conn.state == .ws_closing or conn.state == .closed);
        var close_buf: [16]u8 = undefined;
        const n = try testReadSomeFd(client_pair[1], &close_buf, 1_000);
        try std.testing.expect(n >= 4);
        try std.testing.expectEqual(@as(u8, 0x88), close_buf[0]);
        try std.testing.expectEqual(@as(u16, 1012), std.mem.readInt(u16, close_buf[2..4], .big));
    }
}

test "ws_hub initiateWsClose resets active ws_frag buffer and guards against same-tick hub_pfd dispatch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try createTestServerStopped(allocator, io, runner.controlServer().?);
    defer srv.stop();

    const client_pair = try makeTestSocketPair();
    defer _ = std.c.close(client_pair[1]);
    const hub_pair = try makeTestSocketPair();
    defer _ = std.c.close(hub_pair[1]);
    const raw_hub_fd = hub_pair[0];

    var frag_buf: std.ArrayList(u8) = .empty;
    try frag_buf.appendSlice(allocator, "partial-fragment");

    const conn = try allocator.create(ClientConn);
    conn.* = .{
        .id = 10,
        .fd = client_pair[0],
        .peer_ip = std.mem.zeroes([16]u8),
        .state = .{ .ws_hub = .{
            .hub_fd = hub_pair[0],
            .hub_sub_id = 999_999,
            .last_ping_ms = 1000,
            .frag = .{ .opcode = .text, .buf = frag_buf },
        } },
        .last_activity_ms = 1000,
    };
    try srv.conns.append(allocator, conn);

    try testWriteAllFd(hub_pair[1], "{\"type\":\"late\"}\n");
    srv.initiateWsClose(conn, 1002, 2000);

    try std.testing.expect(conn.state == .ws_closing or conn.state == .closed);
    const fd_check = std.c.fcntl(raw_hub_fd, std.posix.F.GETFD);
    try std.testing.expect(fd_check < 0);

    srv.handleHubReadable(conn, 2000);

    var out_buf: [64]u8 = undefined;
    const n = try testReadSomeFd(client_pair[1], &out_buf, 1_000);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(@as(u8, 0x88), out_buf[0]);
    try std.testing.expectEqual(@as(u16, 1002), std.mem.readInt(u16, out_buf[2..4], .big));
}

test "browser ListCoalescer resets cleanly, BrowserDoneBatch closes orphaned upstream sockets, and pending upgrades reserve proxy slots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var coalescer: ListCoalescer = .idle;
    try std.testing.expect(try coalescer.enqueueWaiter(1));
    try std.testing.expect(coalescer == .in_flight);
    var i: u64 = 2;
    while (i <= max_coalesced_list_waiters) : (i += 1) {
        try std.testing.expect(!(try coalescer.enqueueWaiter(i)));
    }
    try std.testing.expectError(error.Busy, coalescer.enqueueWaiter(999));

    const drained = coalescer.takeWaiters();
    try std.testing.expect(coalescer == .idle);
    try std.testing.expectEqual(max_coalesced_list_waiters, drained.slice().len);
    try std.testing.expectEqual(@as(u64, 1), drained.slice()[0]);
    try std.testing.expectEqual(@as(u64, max_coalesced_list_waiters), drained.slice()[max_coalesced_list_waiters - 1]);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{
        .workspace = tmp.dir,
    })).?;
    defer runner.deinit();
    try runner.startControlSocket();

    const srv = try createTestServerStopped(allocator, io, runner.controlServer().?);
    defer srv.stop();

    const orphan_pair = try makeTestSocketPair();
    defer _ = std.c.close(orphan_pair[1]);
    const orphan_fd = orphan_pair[0];

    const list_body = try allocator.dupe(u8, "{\"ok\":true,\"sessions\":[]}");
    const ws_key_copy = try allocator.dupe(u8, "dGhlIHNhbXBsZSBub25jZQ==");

    try std.testing.expect(try srv.browser_list_coalescer.enqueueWaiter(500));
    try std.testing.expect(srv.browser_done.push(.{ .list_http = .{
        .status = 200,
        .reason = "OK",
        .body = list_body,
    } }));
    try std.testing.expect(srv.browser_done.push(.{ .ws_ready = .{
        .conn_id = 9999,
        .ws_key = ws_key_copy,
        .consumed = 0,
        .upstream = .{ .fd = orphan_fd, .trailing = &.{} },
    } }));

    srv.drainBrowserCompletions(3000);
    try std.testing.expect(srv.browser_list_coalescer == .idle);
    try std.testing.expectEqual(@as(usize, 0), srv.browser_done.len);
    const orphan_check = std.c.fcntl(orphan_fd, std.posix.F.GETFD);
    try std.testing.expect(orphan_check < 0);

    var peer_fds: [max_browser_ws_proxies]std.posix.fd_t = undefined;
    var created_peers: usize = 0;
    defer for (peer_fds[0..created_peers]) |fd| {
        _ = std.c.close(fd);
    };
    while (created_peers < max_browser_ws_proxies) : (created_peers += 1) {
        const pair = try makeTestSocketPair();
        peer_fds[created_peers] = pair[1];
        const pending = try allocator.create(ClientConn);
        pending.* = .{
            .id = 100 + created_peers,
            .fd = pair[0],
            .peer_ip = std.mem.zeroes([16]u8),
            .state = .{ .browser_wait = .ws_upgrade },
            .last_activity_ms = 3000,
        };
        try srv.conns.append(allocator, pending);
    }

    try std.testing.expectEqual(@as(usize, 0), srv.countActiveBrowserProxies());
    try std.testing.expectEqual(max_browser_ws_proxies, srv.countReservedBrowserProxies());

    const extra_pair = try makeTestSocketPair();
    defer _ = std.c.close(extra_pair[1]);
    const extra_conn = try allocator.create(ClientConn);
    extra_conn.* = .{
        .id = 999,
        .fd = extra_pair[0],
        .peer_ip = std.mem.zeroes([16]u8),
        .state = .http_read,
        .last_activity_ms = 3000,
    };
    try srv.conns.append(allocator, extra_conn);

    var headers: [max_headers]Header = undefined;
    for (&headers) |*h| h.* = .{ .name = "", .value = "" };
    headers[0] = .{ .name = "Upgrade", .value = "websocket" };
    headers[1] = .{ .name = "Connection", .value = "Upgrade" };
    headers[2] = .{ .name = "Sec-WebSocket-Version", .value = "13" };
    headers[3] = .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" };
    const req = HttpRequest{
        .method = "GET",
        .target = "/ws/browser?session=demo",
        .path = "/ws/browser",
        .headers = headers,
        .header_count = 4,
        .body = "",
        .total_consumed = 0,
    };
    srv.handleBrowserWsUpgrade(extra_conn, &req, 3000);

    var resp_buf: [1024]u8 = undefined;
    const rn = try testReadSomeFd(extra_pair[1], &resp_buf, 1_000);
    try std.testing.expect(std.mem.indexOf(u8, resp_buf[0..rn], "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_buf[0..rn], "too_many_browser_streams") != null);

    srv.closeConn(srv.conns.items[0]);
    try std.testing.expectEqual(max_browser_ws_proxies - 1, srv.countReservedBrowserProxies());
}

const TestRsaKey = struct {
    kid: []const u8,
    n_b64: []const u8,
    e_b64: []const u8,
    d_b64: []const u8,
};

const test_cf_rsa_key_1 = TestRsaKey{
    .kid = "cf-test-key-1",
    .n_b64 = "wKtWdvKx7A4tvhdDfHfFi5Llm845xDqi_j_Kc4NbpfqHkDMYBxp4UhBMqSqF2wC5I32pIn25O_Ckp5_-EkzN6kG63qXp8eACfS4dhUKpHKMB1eytWdqkmgJAMLJ8N-kjzvdYGdB5eUda0YydZlL_vcdiDC5qZK88jKIEewGItaEcG7xDcIFvT_7NW7cX96BBh3mE7bJ-kIF7Crm6Lystb7VlDfmuaqcaCMGEdVQzACQSV2rqdm1TjP8fDq_5q21bJdSLcVMeYvKY3vjnvp86zssk60Ad73-B4d_XyeATKAYEMuOtzkDiekjPNrmqxB-4SYEYr8GA-J5qbqS1hTjKWQ",
    .e_b64 = "AQAB",
    .d_b64 = "C2EOn-ew2ybfguIa_59rAMNh6qi-xIY6VJuymqk0gP2LAyIHGuhLz6D3h0OkBqRx713j8SlWvbPkG1qeLxSmUicSF9fZuWVsxxCfZiXQqz-GOnG--LKGDA9gZikH6UG6P3ipTC640VphS44G2zzl0x6lRuAvxXKw7rmuEscrM59ymzRphcn3zUKF9Ohm2iRw65YOoArTYSxtyLK6Gj5JFdtsFJNbnW0Wr_MWl2cQsdFHZATwxfZjV_ZRXP0-jJTsZd6NyVg-aFoGWZkr7kLZ42X400xeF1yZp1-Rf6-bvqfpGu7czG0iH2Beb0Mib9PEhUD5V-RyCvH46Meuz8m7Jw",
};

const test_cf_rsa_key_2 = TestRsaKey{
    .kid = "cf-test-key-2",
    .n_b64 = "pLuhmDM2JXLrjVPqRsJ31FMatKf2AeOtI-Ez1ASgKtbRsnjeQqmB9vVmiiZ-c5XwqyieFNLvSVOo8WkWwSDK2XYCAtcItfc2y-m8mApBBNtLzLD5nod_cK33d72XZeg8CcAdjhaw7GFMrSIwIRqgUgpSroue1LoVXG4b4sDNa5pSbHQ8NuhAFplqD9erTpdQvvRzKckvHJW8nCadNwsTeKNdcwvduakY94_9dDHSx_CjrNVDNytza46bxh9MwkO_RTMnDCe0z9Omwfuci5Nxvxw70o1xFtCuikrpasafXu-OexzxrLrKGaKTQwjirku0P6dN4r7L5OQoFcvrr8HDDw",
    .e_b64 = "AQAB",
    .d_b64 = "NAuJut3XKg68R-rutgtjs4PMCK6WJTOq9I6GguIxPkefed0BD5uhUYZnrpcJ1XfWUSUkiJy59_dEBX13sG2tWPYVHZOVj3P67oK60GhQ8XldYd66BrF1fIKiEEUoi4xLR6NYUxdtL0lwYbTO8u6IH1NemwHGnRvresfY7JOQcwGMkbp3dhJnkzVmUY8dpbgaQB-x22QKai0Ea0ey3EXaeambl3lWeKiSRD0UBa2Oc01lqlOWKVHWZlhJ0HSY6KSyLhEeFfK0XNs4Eod7z4JTQA16KdchwCqlZ4eNbLLaDEIfp6dD8jU-N25Iqlt_iFe1b4A71KSzDkGiJA7r1TIf1Q",
};

fn testEncodeBase64Url(allocator: Allocator, input: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, encoder.calcSize(input.len));
    _ = encoder.encode(out, input);
    return out;
}

fn testSignRs256Jwt(
    allocator: Allocator,
    key: TestRsaKey,
    header_json: []const u8,
    payload_json: []const u8,
) ![]u8 {
    const header_b64 = try testEncodeBase64Url(allocator, header_json);
    defer allocator.free(header_b64);
    const payload_b64 = try testEncodeBase64Url(allocator, payload_json);
    defer allocator.free(payload_b64);

    const signing_input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b64, payload_b64 });
    defer allocator.free(signing_input);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(signing_input, &digest, .{});

    const sha256_der = [_]u8{
        0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
        0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05,
        0x00, 0x04, 0x20,
    };

    var em: [256]u8 = undefined;
    const t_len = sha256_der.len + digest.len;
    const ps_len = em.len - t_len - 3;
    em[0] = 0x00;
    em[1] = 0x01;
    @memset(em[2 .. 2 + ps_len], 0xff);
    em[2 + ps_len] = 0x00;
    @memcpy(em[3 + ps_len .. 3 + ps_len + sha256_der.len], &sha256_der);
    @memcpy(em[3 + ps_len + sha256_der.len ..], &digest);

    const n_bytes = (try decodeBase64UrlAlloc(allocator, key.n_b64, 512)).?;
    defer allocator.free(n_bytes);
    const d_bytes = (try decodeBase64UrlAlloc(allocator, key.d_b64, 512)).?;
    defer allocator.free(d_bytes);

    const Modulus = std.crypto.ff.Modulus(2048);
    const mod = try Modulus.fromBytes(n_bytes, .big);
    const m_fe = try Modulus.Fe.fromBytes(mod, &em, .big);
    const sig_fe = try mod.powWithEncodedExponent(m_fe, d_bytes, .big);
    var sig_bytes: [256]u8 = undefined;
    try sig_fe.toBytes(&sig_bytes, .big);

    const sig_b64 = try testEncodeBase64Url(allocator, &sig_bytes);
    defer allocator.free(sig_b64);

    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ signing_input, sig_b64 });
}

test "cloudflare access team domain normalization and live-format JWKS parsing" {
    const allocator = std.testing.allocator;

    {
        const norm1 = (try normalizeCfAccessTeamDomain(allocator, "macaroni-yo.cloudflareaccess.com")).?;
        defer allocator.free(norm1);
        try std.testing.expectEqualStrings("https://macaroni-yo.cloudflareaccess.com", norm1);

        const norm2 = (try normalizeCfAccessTeamDomain(allocator, "  HTTPS://Macaroni-Yo.CloudflareAccess.com///  ")).?;
        defer allocator.free(norm2);
        try std.testing.expectEqualStrings("https://macaroni-yo.cloudflareaccess.com", norm2);

        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "")) == null);
        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "http://macaroni-yo.cloudflareaccess.com")) == null);
        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "macaroni-yo.cloudflareaccess.com/path")) == null);
        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "macaroni-yo.cloudflareaccess.com:443")) == null);
        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "localhost")) == null);
        try std.testing.expect((try normalizeCfAccessTeamDomain(allocator, "user@macaroni-yo.cloudflareaccess.com")) == null);
    }

    const live_like_jwks =
        "{\"keys\":[" ++
        "{\"kid\":\"44f773a325b0b3f3a48ff4bc9160a5b993ef580d99dbd2a42da35fba18b9fce4\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"AQAB\",\"n\":\"pVPW5rHJZyE7ZbhywEEpzDsNtbnth8DeyYBZyp4cw8Woq0F2T-KUV3iagkxlaZG6f_BDYitEDiaoUPhQx8mYZXq9MqVepCH3uWHV1NkkwgCKGR9qef65KVAtGNqIE_jTAOnX5LApSqOhyODUJJrxbsa_kNcfBkphzz63mxEOu0HJ04haZsfRGMl0E8ye2ptyXM-xA50rvLKnSngioyQIH3FArSNKJuAEkucShSMAyRJaeMAw08WHy7ZzRwl4HhbUrvoP8cQ9IKxC2DfQK7T9ipub_O1DCPQBvTRwGT2gHXScKo453Lhp5OJjvpiTeCVeOYwygoyk_Af7JIxFX4Bl_Q\"}," ++
        "{\"kid\":\"3a8ae3324ef46a1611ad11485c90741b832c65c859464cbc112a927ccabbd3bf\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"AQAB\",\"n\":\"0KCEesCZX_AArlMa5PWsy2-dJi5FkOFFKYYKWFAmntpOe5oWZqZzmgdPEFNPkfN60NmcB6hVLNYX8A5uAwjyPzdlji9qboPWsaFbcFKcTn8sNboAVfUovgW_IUsJJzu3yB1BnViO48DuvF-HfCvqFiVVGHyeIZALQcU3EcQK-SWHsQoYGSjhNH9M91SdeKVQNG_Yat-svEPyaf30WWYxWakNOIMnXtQdq2blpn7eU6zMdF6UhL-7Mha6xP0TjFumjo5CGVHNS9ASDV8KwhMbv5vmQSUhEOif1ERuxuZjxMHF38O0NMwuVBDV_MkQ6pTLYXJpUdRyzqKDo9xeW-sHmQ\"}" ++
        "],\"public_cert\":{\"kid\":\"44f773a325b0b3f3a48ff4bc9160a5b993ef580d99dbd2a42da35fba18b9fce4\",\"cert\":\"placeholder\"},\"public_certs\":[{\"kid\":\"44f773a325b0b3f3a48ff4bc9160a5b993ef580d99dbd2a42da35fba18b9fce4\",\"cert\":\"placeholder\"}]}";

    const parsed = try parseCfAccessJwks(allocator, live_like_jwks);
    defer freeCfAccessJwks(allocator, parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("44f773a325b0b3f3a48ff4bc9160a5b993ef580d99dbd2a42da35fba18b9fce4", parsed[0].kid);
    try std.testing.expectEqual(@as(usize, 256), parsed[0].modulus.len);
    try std.testing.expectEqual(@as(usize, 3), parsed[0].exponent.len);
    try std.testing.expectEqualStrings("3a8ae3324ef46a1611ad11485c90741b832c65c859464cbc112a927ccabbd3bf", parsed[1].kid);
    try std.testing.expectEqual(@as(usize, 256), parsed[1].modulus.len);
}

test "web server cloudflare access JWT SSO verifies RS256, claims, cookies, websocket, allowlist, and key rotation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const test_team_domain = "macaroni-yo.cloudflareaccess.com";
    const test_issuer = "https://macaroni-yo.cloudflareaccess.com";
    const test_aud = "6415a399e3dfcbcfc8721ec258817e4f4d7c9b10e37e88522b1a5d584b3ef370";
    const fixed_now_sec: i64 = 1_780_000_000;

    const FakeClock = struct {
        now_sec: std.atomic.Value(i64) = .init(fixed_now_sec),

        fn read(ctx_opt: ?*anyopaque, _: Io) i64 {
            const self: *@This() = @ptrCast(@alignCast(ctx_opt.?));
            return self.now_sec.load(.monotonic);
        }
    };

    const FakeJwks = struct {
        calls: std.atomic.Value(usize) = .init(0),
        include_key2: std.atomic.Value(bool) = .init(false),
        saw_expected_url: std.atomic.Value(bool) = .init(false),

        fn fetch(ctx_opt: ?*anyopaque, alloc: Allocator, _: Io, jwks_url: []const u8) ?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_opt.?));
            _ = self.calls.fetchAdd(1, .monotonic);
            if (std.mem.eql(u8, jwks_url, "https://macaroni-yo.cloudflareaccess.com/cdn-cgi/access/certs")) {
                self.saw_expected_url.store(true, .monotonic);
            }
            if (self.include_key2.load(.monotonic)) {
                return std.fmt.allocPrint(
                    alloc,
                    "{{\"keys\":[{{\"kid\":\"{s}\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"{s}\",\"n\":\"{s}\"}},{{\"kid\":\"{s}\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"{s}\",\"n\":\"{s}\"}}]}}",
                    .{
                        test_cf_rsa_key_1.kid,
                        test_cf_rsa_key_1.e_b64,
                        test_cf_rsa_key_1.n_b64,
                        test_cf_rsa_key_2.kid,
                        test_cf_rsa_key_2.e_b64,
                        test_cf_rsa_key_2.n_b64,
                    },
                ) catch null;
            }
            return std.fmt.allocPrint(
                alloc,
                "{{\"keys\":[{{\"kid\":\"{s}\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"{s}\",\"n\":\"{s}\"}}]}}",
                .{
                    test_cf_rsa_key_1.kid,
                    test_cf_rsa_key_1.e_b64,
                    test_cf_rsa_key_1.n_b64,
                },
            ) catch null;
        }
    };

    const valid_hdr_1 = "{\"alg\":\"RS256\",\"kid\":\"cf-test-key-1\",\"typ\":\"JWT\"}";
    const valid_payload = try std.fmt.allocPrint(
        allocator,
        "{{\"aud\":[\"{s}\"],\"email\":\"alice@example.com\",\"exp\":{d},\"iat\":{d},\"nbf\":{d},\"iss\":\"{s}\",\"sub\":\"user-1\"}}",
        .{ test_aud, fixed_now_sec + 3600, fixed_now_sec - 60, fixed_now_sec - 10, test_issuer },
    );
    defer allocator.free(valid_payload);
    const valid_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, valid_hdr_1, valid_payload);
    defer allocator.free(valid_jwt);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;
    const token = "cf-access-test-token-0123456789abcdef";

    {
        var jwks = FakeJwks{};
        var clock = FakeClock{};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .cf_access_team_domain = test_team_domain,
            .cf_access_aud = null,
            .cf_access_jwks_fetch_fn = FakeJwks.fetch,
            .cf_access_jwks_fetch_ctx = &jwks,
            .cf_access_now_sec_fn = FakeClock.read,
            .cf_access_now_sec_ctx = &clock,
        });
        defer web.stop();
        const port = web.boundPort();

        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
            .{ port, valid_jwt },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        try std.testing.expectEqual(@as(usize, 0), jwks.calls.load(.monotonic));
    }

    {
        var jwks = FakeJwks{};
        var clock = FakeClock{};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .cf_access_team_domain = null,
            .cf_access_aud = test_aud,
            .cf_access_jwks_fetch_fn = FakeJwks.fetch,
            .cf_access_jwks_fetch_ctx = &jwks,
            .cf_access_now_sec_fn = FakeClock.read,
            .cf_access_now_sec_ctx = &clock,
        });
        defer web.stop();
        const port = web.boundPort();

        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
            .{ port, valid_jwt },
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        try std.testing.expectEqual(@as(usize, 0), jwks.calls.load(.monotonic));
    }

    {
        var jwks = FakeJwks{};
        var clock = FakeClock{};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .cf_access_team_domain = "https://MACARONI-YO.cloudflareaccess.com/",
            .cf_access_aud = test_aud,
            .cf_access_jwks_fetch_fn = FakeJwks.fetch,
            .cf_access_jwks_fetch_ctx = &jwks,
            .cf_access_jwks_refresh_cooldown_ms = 0,
            .cf_access_now_sec_fn = FakeClock.read,
            .cf_access_now_sec_ctx = &clock,
        });
        defer web.stop();
        const port = web.boundPort();

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: agent.mobrienv.dev\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("authenticated").?.bool);
            try std.testing.expectEqualStrings("cloudflare_access", parsed.value.object.get("method").?.string);
            try std.testing.expectEqualStrings("alice@example.com", parsed.value.object.get("user").?.string);
            try std.testing.expectEqual(@as(usize, 1), jwks.calls.load(.monotonic));
            try std.testing.expect(jwks.saw_expected_url.load(.monotonic));
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: agent.mobrienv.dev\r\nCookie: other=1; CF_Authorization={s}; theme=dark\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqual(@as(usize, 1), jwks.calls.load(.monotonic));
        }

        {
            const cf_ws_hdrs = try std.fmt.allocPrint(
                allocator,
                "X-Forwarded-Proto: https\r\nX-Forwarded-Host: agent.mobrienv.dev\r\nCookie: CF_Authorization={s}\r\nOrigin: https://agent.mobrienv.dev\r\n",
                .{valid_jwt},
            );
            defer allocator.free(cf_ws_hdrs);
            var ws_client = try TestWsClient.connect(allocator, io, port, cf_ws_hdrs);
            defer ws_client.close();
            const snap = try ws_client.readUntilEventType("snapshot", 4);
            defer allocator.free(snap);
            try std.testing.expect(std.mem.indexOf(u8, snap, "\"type\":\"snapshot\"") != null);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: agent.mobrienv.dev\r\nCf-Access-Jwt-Assertion: {s}\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 403), resp.status);
        }

        {
            const str_aud_payload = try std.fmt.allocPrint(
                allocator,
                "{{\"aud\":\"{s}\",\"email\":\"alice@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}",
                .{ test_aud, fixed_now_sec + 600, test_issuer },
            );
            defer allocator.free(str_aud_payload);
            const str_aud_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, valid_hdr_1, str_aud_payload);
            defer allocator.free(str_aud_jwt);

            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/snapshot HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, str_aud_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
        }

        {
            var tampered = try allocator.dupe(u8, valid_jwt);
            defer allocator.free(tampered);
            const last = tampered.len - 1;
            tampered[last] = if (tampered[last] == 'A') 'B' else 'A';
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, tampered },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const first_dot = std.mem.indexOfScalar(u8, valid_jwt, '.').?;
            const second_dot = std.mem.indexOfScalarPos(u8, valid_jwt, first_dot + 1, '.').?;
            const tampered_payload_json = try std.fmt.allocPrint(
                allocator,
                "{{\"aud\":[\"{s}\"],\"email\":\"admin@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}",
                .{ test_aud, fixed_now_sec + 3600, test_issuer },
            );
            defer allocator.free(tampered_payload_json);
            const tampered_payload_b64 = try testEncodeBase64Url(allocator, tampered_payload_json);
            defer allocator.free(tampered_payload_b64);
            const spliced_jwt = try std.fmt.allocPrint(
                allocator,
                "{s}.{s}.{s}",
                .{ valid_jwt[0..first_dot], tampered_payload_b64, valid_jwt[second_dot + 1 ..] },
            );
            defer allocator.free(spliced_jwt);

            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, spliced_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        for ([_][]const u8{
            "{\"alg\":\"none\",\"kid\":\"cf-test-key-1\"}",
            "{\"alg\":\"HS256\",\"kid\":\"cf-test-key-1\"}",
            "{\"alg\":\"RS256\"}",
        }) |bad_hdr| {
            const bad_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, bad_hdr, valid_payload);
            defer allocator.free(bad_jwt);
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, bad_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        const bad_payloads = [_][]const u8{
            try std.fmt.allocPrint(allocator, "{{\"aud\":[\"{s}\"],\"email\":\"alice@example.com\",\"exp\":{d},\"iss\":\"https://other-team.cloudflareaccess.com\"}}", .{ test_aud, fixed_now_sec + 600 }),
            try std.fmt.allocPrint(allocator, "{{\"aud\":[\"wrong-aud\"],\"email\":\"alice@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}", .{ fixed_now_sec + 600, test_issuer }),
            try std.fmt.allocPrint(allocator, "{{\"aud\":[\"{s}\"],\"email\":\"alice@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}", .{ test_aud, fixed_now_sec - 31, test_issuer }),
            try std.fmt.allocPrint(allocator, "{{\"aud\":[\"{s}\"],\"email\":\"alice@example.com\",\"exp\":{d},\"nbf\":{d},\"iss\":\"{s}\"}}", .{ test_aud, fixed_now_sec + 600, fixed_now_sec + 31, test_issuer }),
            try std.fmt.allocPrint(allocator, "{{\"aud\":[\"{s}\"],\"email\":\"\",\"exp\":{d},\"iss\":\"{s}\"}}", .{ test_aud, fixed_now_sec + 600, test_issuer }),
        };
        defer for (bad_payloads) |p| allocator.free(p);

        for (bad_payloads) |bad_p| {
            const bad_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, valid_hdr_1, bad_p);
            defer allocator.free(bad_jwt);
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, bad_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Authenticated-User-Email: alice@example.com\r\n\r\n",
                .{port},
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: http\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            var fake_conn: ClientConn = .{
                .id = 777,
                .fd = -1,
                .peer_ip = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 168, 1, 50 },
                .state = .http_read,
                .last_activity_ms = 0,
            };
            var hdrs: [max_headers]Header = undefined;
            for (&hdrs) |*h| h.* = .{ .name = "", .value = "" };
            hdrs[0] = .{ .name = "X-Forwarded-Proto", .value = "https" };
            hdrs[1] = .{ .name = "Cf-Access-Jwt-Assertion", .value = valid_jwt };
            const fake_req = HttpRequest{
                .method = "GET",
                .target = "/api/auth/check",
                .path = "/api/auth/check",
                .headers = hdrs,
                .header_count = 2,
                .body = "",
                .total_consumed = 0,
            };
            try std.testing.expect(web.authenticateCloudflareAccessRequest(&fake_conn, &fake_req, 1000) == null);
        }

        {
            jwks.include_key2.store(true, .monotonic);
            const hdr_2 = "{\"alg\":\"RS256\",\"kid\":\"cf-test-key-2\",\"typ\":\"JWT\"}";
            const rotated_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_2, hdr_2, valid_payload);
            defer allocator.free(rotated_jwt);

            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, rotated_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqual(@as(usize, 2), jwks.calls.load(.monotonic));
        }

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n",
                .{ port, token },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"method\":\"bearer\"") != null);
        }
    }

    {
        var jwks = FakeJwks{};
        var clock = FakeClock{};
        const allowed = [_][]const u8{"Alice@Example.com"};
        const web = try WebServer.start(allocator, io, ctrl, .{
            .bind = "127.0.0.1",
            .port = 0,
            .token = token,
            .cf_access_team_domain = test_team_domain,
            .cf_access_aud = test_aud,
            .cf_access_allowed_emails = &allowed,
            .cf_access_jwks_fetch_fn = FakeJwks.fetch,
            .cf_access_jwks_fetch_ctx = &jwks,
            .cf_access_jwks_refresh_cooldown_ms = 60_000,
            .cf_access_now_sec_fn = FakeClock.read,
            .cf_access_now_sec_ctx = &clock,
        });
        defer web.stop();
        const port = web.boundPort();

        {
            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, valid_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqual(@as(usize, 1), jwks.calls.load(.monotonic));
        }

        {
            const bob_payload = try std.fmt.allocPrint(
                allocator,
                "{{\"aud\":[\"{s}\"],\"email\":\"bob@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}",
                .{ test_aud, fixed_now_sec + 600, test_issuer },
            );
            defer allocator.free(bob_payload);
            const bob_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, valid_hdr_1, bob_payload);
            defer allocator.free(bob_jwt);

            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, bob_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
        }

        {
            jwks.include_key2.store(true, .monotonic);
            const hdr_2 = "{\"alg\":\"RS256\",\"kid\":\"cf-test-key-2\",\"typ\":\"JWT\"}";
            const rotated_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_2, hdr_2, valid_payload);
            defer allocator.free(rotated_jwt);

            const req = try std.fmt.allocPrint(
                allocator,
                "GET /api/auth/check HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-Proto: https\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
                .{ port, rotated_jwt },
            );
            defer allocator.free(req);
            const resp = try testHttpRequest(allocator, io, port, req);
            defer resp.deinit(allocator);
            try std.testing.expectEqual(@as(u16, 401), resp.status);
            try std.testing.expectEqual(@as(usize, 1), jwks.calls.load(.monotonic));
        }
    }
}

test "cloudflare access WS upgrade accepts X-Forwarded-Proto wss, split Cookie headers, and streams live tool cards and deltas" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const test_team_domain = "macaroni-yo.cloudflareaccess.com";
    const test_issuer = "https://macaroni-yo.cloudflareaccess.com";
    const test_aud = "6415a399e3dfcbcfc8721ec258817e4f4d7c9b10e37e88522b1a5d584b3ef370";
    const fixed_now_sec: i64 = 1_750_000_000;

    const FakeClock = struct {
        fn read(_: ?*anyopaque, _: Io) i64 {
            return fixed_now_sec;
        }
    };
    const FakeJwks = struct {
        fn fetch(_: ?*anyopaque, alloc: Allocator, _: Io, _: []const u8) ?[]u8 {
            return std.fmt.allocPrint(
                alloc,
                "{{\"keys\":[{{\"kid\":\"{s}\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"e\":\"{s}\",\"n\":\"{s}\"}}]}}",
                .{ test_cf_rsa_key_1.kid, test_cf_rsa_key_1.e_b64, test_cf_rsa_key_1.n_b64 },
            ) catch null;
        }
    };

    const valid_hdr = "{\"alg\":\"RS256\",\"kid\":\"cf-test-key-1\",\"typ\":\"JWT\"}";
    const valid_payload = try std.fmt.allocPrint(
        allocator,
        "{{\"aud\":[\"{s}\"],\"email\":\"alice@example.com\",\"exp\":{d},\"iss\":\"{s}\"}}",
        .{ test_aud, fixed_now_sec + 3600, test_issuer },
    );
    defer allocator.free(valid_payload);
    const valid_jwt = try testSignRs256Jwt(allocator, test_cf_rsa_key_1, valid_hdr, valid_payload);
    defer allocator.free(valid_jwt);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var runner = (try runner_mod.AssistantRunner.initScheduler(allocator, io, tmp.dir, .{})).?;
    defer runner.deinit();
    try runner.startControlSocket();
    defer runner.stopControlSocket();
    const ctrl = runner.controlServer().?;

    const web = try WebServer.start(allocator, io, ctrl, .{
        .bind = "127.0.0.1",
        .port = 0,
        .token = "cf-ws-live-stream-token-0123456789abcdef0123456789abcdef",
        .cf_access_team_domain = test_team_domain,
        .cf_access_aud = test_aud,
        .cf_access_jwks_fetch_fn = FakeJwks.fetch,
        .cf_access_now_sec_fn = FakeClock.read,
    });
    defer web.stop();
    const port = web.boundPort();

    {
        const req = try std.fmt.allocPrint(
            allocator,
            "GET /api/auth/check HTTP/1.1\r\nHost: agent.example.com\r\nX-Forwarded-Proto: wss\r\nCf-Access-Jwt-Assertion: {s}\r\n\r\n",
            .{valid_jwt},
        );
        defer allocator.free(req);
        const resp = try testHttpRequest(allocator, io, port, req);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    const extra_hdrs = try std.fmt.allocPrint(
        allocator,
        "X-Forwarded-Host: agent.example.com\r\n" ++
            "X-Forwarded-Proto: wss\r\n" ++
            "Origin: https://agent.example.com\r\n" ++
            "Cookie: theme=dark\r\n" ++
            "Cookie: CF_Authorization={s}\r\n",
        .{valid_jwt},
    );
    defer allocator.free(extra_hdrs);

    var ws = try TestWsClient.connect(allocator, io, port, extra_hdrs);
    defer ws.close();

    const snap = try ws.readUntilEventType("snapshot", 8);
    defer allocator.free(snap);

    const hub = ctrl.surfaceHub();
    try hub.setTurnState(true, "thinking");
    const ts_ev = try ws.readUntilEventType("turn_state", 8);
    defer allocator.free(ts_ev);
    try std.testing.expect(std.mem.indexOf(u8, ts_ev, "\"busy\":true") != null);

    try hub.publishStreamDelta(.reasoning, "Checking transport...", true);
    const reason_ev = try ws.readUntilEventType("stream_delta", 8);
    defer allocator.free(reason_ev);
    try std.testing.expect(std.mem.indexOf(u8, reason_ev, "\"channel\":\"reasoning\"") != null);

    const card_id = try hub.appendToolCard(.{
        .tool_name = "codemode",
        .command = "git status",
        .reasoning = "Inspect repo",
        .output = "",
        .state = "running",
    });
    const tool_start = try ws.readUntilEventType("entry_append", 8);
    defer allocator.free(tool_start);
    try std.testing.expect(std.mem.indexOf(u8, tool_start, "\"role\":\"tool\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_start, "\"state\":\"running\"") != null);

    try hub.updateToolCard(card_id, .{
        .tool_name = "codemode",
        .command = "git status",
        .reasoning = "Inspect repo",
        .output = "clean",
        .state = "success",
        .elapsed_ms = 42,
    });
    const tool_done = try ws.readUntilEventType("entry_update", 8);
    defer allocator.free(tool_done);
    try std.testing.expect(std.mem.indexOf(u8, tool_done, "\"state\":\"success\"") != null);

    try hub.publishStreamDelta(.text, "First streamed chunk.", true);
    const text_delta = try ws.readUntilEventType("stream_delta", 8);
    defer allocator.free(text_delta);
    try std.testing.expect(std.mem.indexOf(u8, text_delta, "First streamed chunk.") != null);
}
