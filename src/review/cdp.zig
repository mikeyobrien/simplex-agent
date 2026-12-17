const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const image = @import("../image.zig");
const journal = @import("../journal/event_log.zig");
const kitty = @import("../tui/kitty.zig");
const web_server = @import("../assistant/web_server.zig");

pub const max_ws_message_bytes: usize = 16 * 1024 * 1024;
pub const max_http_response_bytes: usize = 1024 * 1024;
pub const default_console_capacity: usize = 128;
pub const default_kitty_image_id: u32 = 9001;
pub const snapshot_blob_marker = "snapshot_blob: ";

pub const Error = error{
    CdpDisabled,
    ChromeNotFound,
    BrowserLaunchFailed,
    BrowserExitBeforeReady,
    InvalidUrl,
    InvalidResponse,
    HandshakeRejected,
    InvalidWsAccept,
    ProtocolError,
    MessageTooLarge,
    UnexpectedEof,
    TimedOut,
    WriteFailed,
    ReadFailed,
    CdpCommandFailed,
    InvalidBase64,
    InvalidPng,
    NodeNotFound,
    NoScreencastFrame,
    OutOfMemory,
};

pub const SessionOptions = struct {
    enabled: bool = false,
    endpoint: ?[]const u8 = null,
    url: ?[]const u8 = null,
    chrome_path: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    kitty_image_id: u32 = default_kitty_image_id,
    min_screencast_interval_ms: i64 = 0,
    command_timeout_ms: i32 = 10_000,
    max_console_entries: usize = default_console_capacity,
};

pub const ScreencastFormat = enum {
    png,
    jpeg,

    pub fn wireName(self: ScreencastFormat) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpeg",
        };
    }
};

pub const ScreencastOptions = struct {
    format: ScreencastFormat = .png,
    quality: u8 = 85,
    max_width: u32 = 1280,
    max_height: u32 = 800,
    every_nth_frame: u32 = 1,
};

pub const ScreenshotOptions = struct {
    from_surface: bool = true,
    capture_beyond_viewport: bool = false,
};

pub const ScreencastMetadata = struct {
    device_width: f64 = 0,
    device_height: f64 = 0,
    offset_top: f64 = 0,
    page_scale_factor: f64 = 1,
    scroll_offset_x: f64 = 0,
    scroll_offset_y: f64 = 0,
    timestamp: f64 = 0,
};

pub const ScreencastFrame = struct {
    seq: u64 = 0,
    session_id: i64 = 0,
    format: image.Format,
    bytes: []u8,
    width: u32 = 0,
    height: u32 = 0,
    metadata: ScreencastMetadata = .{},

    pub fn deinit(self: *ScreencastFrame, allocator: Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

pub const ViewportPoint = struct {
    x: i32,
    y: i32,
};

pub const BoundingBox = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const ElementCapture = struct {
    selector: []u8,
    tag_name: []u8,
    backend_node_id: i64,
    node_id: ?i64 = null,
    box: BoundingBox,
    click_x: i32,
    click_y: i32,

    pub fn deinit(self: ElementCapture, allocator: Allocator) void {
        allocator.free(self.selector);
        allocator.free(self.tag_name);
    }

    pub fn clone(self: ElementCapture, allocator: Allocator) Allocator.Error!ElementCapture {
        const selector_copy = try allocator.dupe(u8, self.selector);
        errdefer allocator.free(selector_copy);
        const tag_copy = try allocator.dupe(u8, self.tag_name);
        return .{
            .selector = selector_copy,
            .tag_name = tag_copy,
            .backend_node_id = self.backend_node_id,
            .node_id = self.node_id,
            .box = self.box,
            .click_x = self.click_x,
            .click_y = self.click_y,
        };
    }
};

pub const ElementAnnotation = struct {
    capture: ElementCapture,
    note: []u8,

    pub fn deinit(self: ElementAnnotation, allocator: Allocator) void {
        self.capture.deinit(allocator);
        allocator.free(self.note);
    }
};

pub const ScreenshotSnapshot = struct {
    blob_path: []u8,
    png_bytes: []u8,
    width: u32,
    height: u32,

    pub fn asAttachment(self: *const ScreenshotSnapshot) image.Attachment {
        return .{
            .format = .png,
            .bytes = self.png_bytes,
        };
    }

    pub fn deinit(self: ScreenshotSnapshot, allocator: Allocator) void {
        allocator.free(self.blob_path);
        allocator.free(self.png_bytes);
    }
};

pub const ConsoleKind = enum {
    console,
    exception,
};

pub const ConsoleEntry = struct {
    kind: ConsoleKind,
    level: []u8,
    text: []u8,
    url: ?[]u8 = null,
    line_number: ?u32 = null,
    column_number: ?u32 = null,
    timestamp_ms: f64 = 0,

    pub fn deinit(self: ConsoleEntry, allocator: Allocator) void {
        allocator.free(self.level);
        allocator.free(self.text);
        if (self.url) |u| allocator.free(u);
    }
};

pub const SessionStats = struct {
    screencast_frames_received: u64 = 0,
    screencast_frames_acked: u64 = 0,
    screencast_frames_rendered: u64 = 0,
    screencast_frames_throttled: u64 = 0,
    console_entries_dropped: u64 = 0,
};

pub const UrlScheme = enum { http, ws };

pub const ParsedUrl = struct {
    scheme: UrlScheme,
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub fn parseEndpointUrl(raw: []const u8) error{InvalidUrl}!ParsedUrl {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var scheme: UrlScheme = .http;
    var rest: []const u8 = "";
    if (std.mem.startsWith(u8, trimmed, "ws://")) {
        scheme = .ws;
        rest = trimmed["ws://".len..];
    } else if (std.mem.startsWith(u8, trimmed, "http://")) {
        scheme = .http;
        rest = trimmed["http://".len..];
    } else {
        return error.InvalidUrl;
    }

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash_idx) |i| rest[0..i] else rest;
    const path = if (slash_idx) |i| rest[i..] else "/";
    if (authority.len == 0) return error.InvalidUrl;

    var host: []const u8 = authority;
    var port: u16 = 80;
    if (authority[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        host = authority[1..close_bracket];
        const after = authority[close_bracket + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidUrl;
            port = std.fmt.parseInt(u16, after[1..], 10) catch return error.InvalidUrl;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidUrl;
    }

    if (host.len == 0) return error.InvalidUrl;
    return .{
        .scheme = scheme,
        .host = host,
        .port = port,
        .path = path,
    };
}

fn connectHost(io: Io, host: []const u8, port: u16) !std.Io.net.Stream {
    const resolved_host = if (std.ascii.eqlIgnoreCase(host, "localhost")) "127.0.0.1" else host;
    const addr = std.Io.net.IpAddress.parse(resolved_host, port) catch return error.InvalidUrl;
    return addr.connect(io, .{ .mode = .stream });
}

fn writeAllFd(fd: posix.fd_t, data: []const u8) error{WriteFailed}!void {
    var written: usize = 0;
    while (written < data.len) {
        const flags: u32 = if (builtin.os.tag.isDarwin()) 0 else posix.MSG.NOSIGNAL;
        const rc = std.c.send(fd, data[written..].ptr, data.len - written, flags);
        if (rc > 0) {
            written += @intCast(rc);
        } else if (rc < 0 and std.c.errno(rc) == .INTR) {
            continue;
        } else {
            return error.WriteFailed;
        }
    }
}

fn readSomeFd(fd: posix.fd_t, out: []u8, timeout_ms: i32) error{ TimedOut, ReadFailed }!usize {
    var fds = [_]posix.pollfd{.{
        .fd = fd,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    while (true) {
        const ready = posix.poll(&fds, timeout_ms) catch |err| switch (err) {
            else => return error.ReadFailed,
        };
        if (ready == 0) return error.TimedOut;
        const rc = std.c.recv(fd, out.ptr, out.len, 0);
        if (rc >= 0) return @intCast(rc);
        const e = std.c.errno(rc);
        if (e == .INTR) continue;
        if (e == .AGAIN) continue;
        return error.ReadFailed;
    }
}

fn disableSigpipe(fd: posix.fd_t) void {
    if (builtin.os.tag.isDarwin()) {
        const enable: c_int = 1;
        _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &enable, @sizeOf(c_int));
    }
}

const HttpResponse = struct {
    status: u16,
    body: []u8,

    fn deinit(self: HttpResponse, allocator: Allocator) void {
        allocator.free(self.body);
    }
};

fn httpRequest(
    allocator: Allocator,
    io: Io,
    host: []const u8,
    port: u16,
    method: []const u8,
    path: []const u8,
    timeout_ms: i32,
) !HttpResponse {
    var stream = try connectHost(io, host, port);
    defer stream.close(io);
    disableSigpipe(stream.socket.handle);

    const req = try std.fmt.allocPrint(
        allocator,
        "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\nAccept: application/json\r\n\r\n",
        .{ method, path, host, port },
    );
    defer allocator.free(req);
    try writeAllFd(stream.socket.handle, req);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    var header_end: ?usize = null;
    var content_length: ?usize = null;

    while (true) {
        const n = readSomeFd(stream.socket.handle, &tmp, timeout_ms) catch |err| switch (err) {
            error.TimedOut => {
                if (header_end != null and content_length == null) break;
                return error.TimedOut;
            },
            else => return err,
        };
        if (n == 0) break;
        if (raw.items.len + n > max_http_response_bytes) return error.MessageTooLarge;
        try raw.appendSlice(allocator, tmp[0..n]);

        if (header_end == null) {
            if (std.mem.indexOf(u8, raw.items, "\r\n\r\n")) |sep| {
                header_end = sep + 4;
                content_length = parseContentLengthHeader(raw.items[0..sep]);
            }
        }
        if (header_end) |end| {
            if (content_length) |cl| {
                if (raw.items.len >= end + cl) break;
            }
        }
    }

    const end = header_end orelse return error.InvalidResponse;
    const status = parseHttpStatusCode(raw.items[0..end]) orelse return error.InvalidResponse;
    const raw_body = raw.items[end..];
    const body_slice = if (content_length) |cl| raw_body[0..@min(cl, raw_body.len)] else raw_body;
    return .{
        .status = status,
        .body = try allocator.dupe(u8, body_slice),
    };
}

fn parseHttpStatusCode(headers: []const u8) ?u16 {
    const line_end = std.mem.indexOf(u8, headers, "\r\n") orelse headers.len;
    const status_line = headers[0..line_end];
    var parts = std.mem.splitScalar(u8, status_line, ' ');
    _ = parts.next() orelse return null;
    const code_str = parts.next() orelse return null;
    return std.fmt.parseInt(u16, code_str, 10) catch null;
}

fn parseContentLengthHeader(headers: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch null;
        }
    }
    return null;
}

fn extractWsUrlFromJson(allocator: Allocator, body: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    switch (parsed.value) {
        .object => |obj| {
            if (obj.get("webSocketDebuggerUrl")) |val| {
                if (val == .string and val.string.len > 0) {
                    return try allocator.dupe(u8, val.string);
                }
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (item != .object) continue;
                const kind = item.object.get("type");
                if (kind != null and kind.? == .string and !std.mem.eql(u8, kind.?.string, "page")) continue;
                if (item.object.get("webSocketDebuggerUrl")) |val| {
                    if (val == .string and val.string.len > 0) {
                        return try allocator.dupe(u8, val.string);
                    }
                }
            }
        },
        else => {},
    }
    return null;
}

pub fn discoverTargetWsUrl(
    allocator: Allocator,
    io: Io,
    http_endpoint: []const u8,
    maybe_url: ?[]const u8,
    timeout_ms: i32,
) ![]u8 {
    const parsed = try parseEndpointUrl(http_endpoint);
    if (parsed.scheme == .ws) {
        return allocator.dupe(u8, http_endpoint);
    }

    const new_path = if (maybe_url) |target_url|
        try std.fmt.allocPrint(allocator, "/json/new?{s}", .{target_url})
    else
        try allocator.dupe(u8, "/json/new");
    defer allocator.free(new_path);

    const methods = [_][]const u8{ "PUT", "GET" };
    for (methods) |method| {
        if (httpRequest(allocator, io, parsed.host, parsed.port, method, new_path, timeout_ms)) |resp| {
            defer resp.deinit(allocator);
            if (resp.status >= 200 and resp.status < 300) {
                if (try extractWsUrlFromJson(allocator, resp.body)) |ws_url| return ws_url;
            }
        } else |_| {}
    }

    if (httpRequest(allocator, io, parsed.host, parsed.port, "GET", "/json/list", timeout_ms)) |resp| {
        defer resp.deinit(allocator);
        if (resp.status >= 200 and resp.status < 300) {
            if (try extractWsUrlFromJson(allocator, resp.body)) |ws_url| return ws_url;
        }
    } else |_| {}

    const ver_resp = try httpRequest(allocator, io, parsed.host, parsed.port, "GET", "/json/version", timeout_ms);
    defer ver_resp.deinit(allocator);
    if (ver_resp.status < 200 or ver_resp.status >= 300) return error.InvalidResponse;
    return (try extractWsUrlFromJson(allocator, ver_resp.body)) orelse error.InvalidResponse;
}

pub const WsOpenState = struct {
    stream: std.Io.net.Stream,
    frag: ?std.ArrayList(u8) = null,
};

pub const WsState = union(enum) {
    open: WsOpenState,
    peer_closed: std.Io.net.Stream,
    closed,
};

pub const WsConnection = struct {
    allocator: Allocator,
    io: Io,
    state: WsState,
    read_buf: std.ArrayList(u8) = .empty,

    pub fn connect(allocator: Allocator, io: Io, ws_url: []const u8, timeout_ms: i32) !WsConnection {
        const parsed = try parseEndpointUrl(ws_url);
        if (parsed.scheme != .ws) return error.InvalidUrl;

        var stream = try connectHost(io, parsed.host, parsed.port);
        errdefer stream.close(io);
        disableSigpipe(stream.socket.handle);

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key_buf: [24]u8 = undefined;
        const client_key = std.base64.standard.Encoder.encode(&key_buf, &nonce);

        var expected_accept: [28]u8 = undefined;
        web_server.computeWsAcceptKey(client_key, &expected_accept);

        const req = try std.fmt.allocPrint(
            allocator,
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}:{d}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n\r\n",
            .{ parsed.path, parsed.host, parsed.port, client_key },
        );
        defer allocator.free(req);
        try writeAllFd(stream.socket.handle, req);

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        var tmp: [4096]u8 = undefined;
        var sep_opt: ?usize = null;
        while (sep_opt == null) {
            const n = try readSomeFd(stream.socket.handle, &tmp, timeout_ms);
            if (n == 0) return error.UnexpectedEof;
            if (buf.items.len + n > 64 * 1024) return error.InvalidResponse;
            try buf.appendSlice(allocator, tmp[0..n]);
            sep_opt = std.mem.indexOf(u8, buf.items, "\r\n\r\n");
        }
        const sep = sep_opt.?;
        const headers = buf.items[0..sep];
        const status = parseHttpStatusCode(headers) orelse return error.HandshakeRejected;
        if (status != 101) return error.HandshakeRejected;

        const accept_hdr = findHeaderValue(headers, "sec-websocket-accept") orelse return error.InvalidWsAccept;
        if (!std.mem.eql(u8, accept_hdr, &expected_accept)) return error.InvalidWsAccept;

        const rem = buf.items.len - (sep + 4);
        if (rem > 0) {
            std.mem.copyForwards(u8, buf.items[0..rem], buf.items[sep + 4 ..]);
        }
        buf.items.len = rem;

        return .{
            .allocator = allocator,
            .io = io,
            .state = .{ .open = .{ .stream = stream } },
            .read_buf = buf,
        };
    }

    pub fn close(self: *WsConnection) void {
        switch (self.state) {
            .open => {
                self.sendFrame(0x8, &.{}) catch {};
                var open = self.state.open;
                if (open.frag) |*frag| {
                    frag.deinit(self.allocator);
                }
                open.stream.close(self.io);
                self.state = .closed;
            },
            .peer_closed => |stream| {
                stream.close(self.io);
                self.state = .closed;
            },
            .closed => {},
        }
        self.read_buf.deinit(self.allocator);
        self.read_buf = .empty;
    }

    fn transitionToPeerClosed(self: *WsConnection) void {
        switch (self.state) {
            .open => {
                var open = self.state.open;
                if (open.frag) |*frag| {
                    frag.deinit(self.allocator);
                }
                self.state = .{ .peer_closed = open.stream };
            },
            .peer_closed, .closed => {},
        }
    }

    pub fn sendText(self: *WsConnection, payload: []const u8) !void {
        try self.sendFrame(0x1, payload);
    }

    pub fn sendFrame(self: *WsConnection, opcode: u8, payload: []const u8) !void {
        const handle = switch (self.state) {
            .open => |open| open.stream.socket.handle,
            .peer_closed, .closed => return error.WriteFailed,
        };
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);

        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        try frame.append(self.allocator, 0x80 | (opcode & 0x0f));
        if (payload.len < 126) {
            try frame.append(self.allocator, 0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= std.math.maxInt(u16)) {
            try frame.append(self.allocator, 0x80 | 126);
            var len16: [2]u8 = undefined;
            std.mem.writeInt(u16, &len16, @intCast(payload.len), .big);
            try frame.appendSlice(self.allocator, &len16);
        } else {
            try frame.append(self.allocator, 0x80 | 127);
            var len64: [8]u8 = undefined;
            std.mem.writeInt(u64, &len64, @intCast(payload.len), .big);
            try frame.appendSlice(self.allocator, &len64);
        }
        try frame.appendSlice(self.allocator, &mask);

        const payload_start = frame.items.len;
        try frame.resize(self.allocator, payload_start + payload.len);
        for (payload, 0..) |b, i| {
            frame.items[payload_start + i] = b ^ mask[i & 3];
        }
        try writeAllFd(handle, frame.items);
    }

    pub fn readTextMessage(self: *WsConnection, timeout_ms: i32) ![]u8 {
        if (self.state != .open) return error.UnexpectedEof;

        const deadline_ms: ?i64 = if (timeout_ms > 0)
            std.Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, timeout_ms)
        else
            null;

        while (true) {
            const wait_ms: i32 = if (deadline_ms) |dl| blk: {
                const rem = dl - std.Io.Clock.awake.now(self.io).toMilliseconds();
                if (rem <= 0) return error.TimedOut;
                break :blk @intCast(@min(rem, @as(i64, std.math.maxInt(i32))));
            } else timeout_ms;

            const frame = try self.readSingleFrame(wait_ms);
            defer self.allocator.free(frame.payload);

            switch (frame.opcode) {
                0x8 => {
                    self.transitionToPeerClosed();
                    return error.UnexpectedEof;
                },
                0x9 => {
                    self.sendFrame(0xA, frame.payload) catch {};
                    continue;
                },
                0xA => continue,
                0x1 => {
                    const open = &self.state.open;
                    if (open.frag != null) return error.ProtocolError;
                    if (frame.fin) {
                        return try self.allocator.dupe(u8, frame.payload);
                    }
                    if (frame.payload.len > max_ws_message_bytes) return error.MessageTooLarge;
                    var assembled: std.ArrayList(u8) = .empty;
                    errdefer assembled.deinit(self.allocator);
                    try assembled.appendSlice(self.allocator, frame.payload);
                    open.frag = assembled;
                },
                0x0 => {
                    const open = &self.state.open;
                    const frag = if (open.frag) |*f| f else return error.ProtocolError;
                    if (frag.items.len + frame.payload.len > max_ws_message_bytes) {
                        frag.deinit(self.allocator);
                        open.frag = null;
                        return error.MessageTooLarge;
                    }
                    try frag.appendSlice(self.allocator, frame.payload);
                    if (frame.fin) {
                        const out = try frag.toOwnedSlice(self.allocator);
                        open.frag = null;
                        return out;
                    }
                },
                else => continue,
            }
        }
    }

    const RawFrame = struct {
        fin: bool,
        opcode: u8,
        payload: []u8,
    };

    fn readSingleFrame(self: *WsConnection, timeout_ms: i32) !RawFrame {
        var tmp: [8192]u8 = undefined;
        while (true) {
            if (self.read_buf.items.len >= 2) {
                const b0 = self.read_buf.items[0];
                const b1 = self.read_buf.items[1];
                const fin = (b0 & 0x80) != 0;
                const opcode = b0 & 0x0f;
                const masked = (b1 & 0x80) != 0;
                const len7: u64 = b1 & 0x7f;

                var hdr_len: usize = 2;
                var plen: u64 = len7;
                var have_len = true;
                if (len7 == 126) {
                    if (self.read_buf.items.len < 4) {
                        have_len = false;
                    } else {
                        plen = std.mem.readInt(u16, self.read_buf.items[2..4], .big);
                        hdr_len = 4;
                    }
                } else if (len7 == 127) {
                    if (self.read_buf.items.len < 10) {
                        have_len = false;
                    } else {
                        plen = std.mem.readInt(u64, self.read_buf.items[2..10], .big);
                        hdr_len = 10;
                    }
                }

                if (have_len) {
                    if (plen > max_ws_message_bytes) return error.MessageTooLarge;
                    const mask_len: usize = if (masked) 4 else 0;
                    const payload_len: usize = @intCast(plen);
                    const total = hdr_len + mask_len + payload_len;
                    if (self.read_buf.items.len >= total) {
                        const payload = try self.allocator.alloc(u8, payload_len);
                        errdefer self.allocator.free(payload);
                        const data_start = hdr_len + mask_len;
                        if (masked) {
                            const mask = self.read_buf.items[hdr_len .. hdr_len + 4];
                            for (self.read_buf.items[data_start..total], 0..) |byte, idx| {
                                payload[idx] = byte ^ mask[idx & 3];
                            }
                        } else {
                            @memcpy(payload, self.read_buf.items[data_start..total]);
                        }
                        const rem = self.read_buf.items.len - total;
                        if (rem > 0) {
                            std.mem.copyForwards(u8, self.read_buf.items[0..rem], self.read_buf.items[total..]);
                        }
                        self.read_buf.items.len = rem;
                        return .{
                            .fin = fin,
                            .opcode = opcode,
                            .payload = payload,
                        };
                    }
                }
            }

            const handle = switch (self.state) {
                .open => |open| open.stream.socket.handle,
                .peer_closed, .closed => return error.UnexpectedEof,
            };
            const n = try readSomeFd(handle, &tmp, timeout_ms);
            if (n == 0) {
                self.transitionToPeerClosed();
                return error.UnexpectedEof;
            }
            if (self.read_buf.items.len + n > max_ws_message_bytes + 64) return error.MessageTooLarge;
            try self.read_buf.appendSlice(self.allocator, tmp[0..n]);
        }
    }
};

fn findHeaderValue(headers: []const u8, wanted_name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, wanted_name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

const ManagedBrowser = struct {
    allocator: Allocator,
    io: Io,
    child: ?std.process.Child = null,
    profile_dir: []u8,
    ws_url: []u8,

    fn launch(
        allocator: Allocator,
        io: Io,
        chrome_override: ?[]const u8,
        environ_map: ?*const std.process.Environ.Map,
        initial_url: ?[]const u8,
        timeout_ms: i32,
    ) !ManagedBrowser {
        const executable = try resolveChromeExecutable(allocator, io, chrome_override, environ_map);
        defer allocator.free(executable);

        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
        const tmp_root = if (environ_map) |env| (env.get("TMPDIR") orelse "/tmp") else "/tmp";
        const profile_dir = try std.fmt.allocPrint(allocator, "{s}/simplex-cdp-{s}", .{
            std.mem.trimEnd(u8, tmp_root, "/"),
            suffix,
        });
        errdefer allocator.free(profile_dir);
        try std.Io.Dir.cwd().createDirPath(io, profile_dir);
        errdefer std.Io.Dir.cwd().deleteTree(io, profile_dir) catch {};

        const user_data_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile_dir});
        defer allocator.free(user_data_arg);

        const target_url = initial_url orelse "about:blank";
        const argv = [_][]const u8{
            executable,
            "--headless=new",
            "--disable-gpu",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-extensions",
            "--disable-background-networking",
            "--disable-sync",
            "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=0",
            user_data_arg,
            target_url,
        };

        var child = std.process.spawn(io, .{
            .argv = &argv,
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
            .pgid = 0,
        }) catch return error.BrowserLaunchFailed;
        errdefer killChildGroup(io, &child);

        const stderr_fd = if (child.stderr) |file| file.handle else return error.BrowserLaunchFailed;
        const ws_url = try readDevToolsWsUrlFromStderr(allocator, io, stderr_fd, timeout_ms);
        return .{
            .allocator = allocator,
            .io = io,
            .child = child,
            .profile_dir = profile_dir,
            .ws_url = ws_url,
        };
    }

    fn deinit(self: *ManagedBrowser) void {
        if (self.child) |*child| {
            killChildGroup(self.io, child);
            self.child = null;
        }
        std.Io.Dir.cwd().deleteTree(self.io, self.profile_dir) catch {};
        self.allocator.free(self.profile_dir);
        self.allocator.free(self.ws_url);
    }
};

fn killChildGroup(io: Io, child: *std.process.Child) void {
    if (child.id) |pid| {
        if (pid > 0) {
            posix.kill(-pid, posix.SIG.TERM) catch {};
            io.sleep(.fromMilliseconds(40), .awake) catch {};
            posix.kill(-pid, posix.SIG.KILL) catch {};
        }
    }
    child.kill(io);
}

fn readDevToolsWsUrlFromStderr(allocator: Allocator, io: Io, fd: posix.fd_t, timeout_ms: i32) ![]u8 {
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var tmp: [1024]u8 = undefined;

    while (true) {
        const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - start_ms;
        if (elapsed >= timeout_ms) return error.TimedOut;
        const remaining: i32 = @intCast(@max(1, timeout_ms - elapsed));

        var fds = [_]posix.pollfd{.{
            .fd = fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, remaining) catch return error.BrowserLaunchFailed;
        if (ready == 0) return error.TimedOut;
        const rc = std.c.read(fd, &tmp, tmp.len);
        if (rc == 0) return error.BrowserExitBeforeReady;
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return error.BrowserLaunchFailed;
        }
        try buf.appendSlice(allocator, tmp[0..@intCast(rc)]);
        if (extractDevToolsWsUrl(buf.items)) |found| {
            return allocator.dupe(u8, found);
        }
        if (buf.items.len > 64 * 1024) return error.BrowserLaunchFailed;
    }
}

pub fn extractDevToolsWsUrl(stderr_text: []const u8) ?[]const u8 {
    const marker = "DevTools listening on ";
    const idx = std.mem.indexOf(u8, stderr_text, marker) orelse return null;
    const after = stderr_text[idx + marker.len ..];
    const end = std.mem.indexOfAny(u8, after, "\r\n \t") orelse after.len;
    const candidate = after[0..end];
    if (!std.mem.startsWith(u8, candidate, "ws://")) return null;
    return candidate;
}

fn resolveChromeExecutable(
    allocator: Allocator,
    io: Io,
    override_path: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    if (override_path) |path| {
        if (path.len > 0) return allocator.dupe(u8, path);
    }
    if (environ_map) |env| {
        if (env.get("SIMPLEX_CHROME_PATH")) |path| {
            const trimmed = std.mem.trim(u8, path, " \t\r\n");
            if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
        }
    }

    const absolute_candidates = if (builtin.os.tag.isDarwin()) &[_][]const u8{
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
    } else &[_][]const u8{
        "/usr/bin/google-chrome",
        "/usr/bin/google-chrome-stable",
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser",
    };

    for (absolute_candidates) |candidate| {
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return allocator.dupe(u8, candidate);
        } else |_| {}
    }

    if (environ_map) |env| {
        if (env.get("PATH")) |path_env| {
            const names = [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser" };
            var dirs = std.mem.splitScalar(u8, path_env, ':');
            while (dirs.next()) |dir| {
                if (dir.len == 0) continue;
                for (names) |name| {
                    const joined = try std.fs.path.join(allocator, &.{ dir, name });
                    if (std.Io.Dir.accessAbsolute(io, joined, .{})) |_| {
                        return joined;
                    } else |_| {
                        allocator.free(joined);
                    }
                }
            }
        }
    }

    return error.ChromeNotFound;
}

pub const FrameTracker = struct {
    latest_frame: ?ScreencastFrame = null,
    last_rendered_seq: u64 = 0,
    last_rendered_size: ?kitty.Size = null,
    last_render_ms: i64 = 0,

    pub fn deinit(self: *FrameTracker, allocator: Allocator) void {
        if (self.latest_frame) |*frame| {
            frame.deinit(allocator);
            self.latest_frame = null;
        }
        self.last_rendered_seq = 0;
        self.last_rendered_size = null;
        self.last_render_ms = 0;
    }
};

pub const ScreencastState = union(enum) {
    stopped,
    active: FrameTracker,

    pub fn deinit(self: *ScreencastState, allocator: Allocator) void {
        switch (self.*) {
            .stopped => {},
            .active => |*tracker| tracker.deinit(allocator),
        }
        self.* = .stopped;
    }
};

pub const ReviewSession = struct {
    allocator: Allocator,
    io: Io,
    ws: WsConnection,
    browser: ?ManagedBrowser = null,
    next_id: u64 = 1,
    command_timeout_ms: i32 = 10_000,
    kitty_image_id: u32 = default_kitty_image_id,
    min_screencast_interval_ms: i64 = 0,
    last_rendered_size: ?kitty.Size = null,
    screencast: ScreencastState = .stopped,
    console_entries: std.ArrayList(ConsoleEntry) = .empty,
    max_console_entries: usize = default_console_capacity,
    session_stats: SessionStats = .{},

    pub fn open(allocator: Allocator, io: Io, opts: SessionOptions) !ReviewSession {
        if (!opts.enabled) return error.CdpDisabled;

        var managed_browser: ?ManagedBrowser = null;
        errdefer if (managed_browser) |*b| b.deinit();

        const ws_url = if (opts.endpoint) |endpoint| blk: {
            const parsed = try parseEndpointUrl(endpoint);
            if (parsed.scheme == .ws) {
                break :blk try allocator.dupe(u8, endpoint);
            }
            break :blk try discoverTargetWsUrl(allocator, io, endpoint, opts.url, opts.command_timeout_ms);
        } else blk: {
            managed_browser = try ManagedBrowser.launch(
                allocator,
                io,
                opts.chrome_path,
                opts.environ_map,
                opts.url,
                opts.command_timeout_ms,
            );
            const browser_ws = managed_browser.?.ws_url;
            if (std.mem.indexOf(u8, browser_ws, "/devtools/browser/") != null) {
                const parsed_ws = try parseEndpointUrl(browser_ws);
                const http_base = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ parsed_ws.host, parsed_ws.port });
                defer allocator.free(http_base);
                break :blk discoverTargetWsUrl(allocator, io, http_base, opts.url, opts.command_timeout_ms) catch
                    try allocator.dupe(u8, browser_ws);
            }
            break :blk try allocator.dupe(u8, browser_ws);
        };
        defer allocator.free(ws_url);

        var ws = try WsConnection.connect(allocator, io, ws_url, opts.command_timeout_ms);
        errdefer ws.close();

        var session = ReviewSession{
            .allocator = allocator,
            .io = io,
            .ws = ws,
            .browser = managed_browser,
            .command_timeout_ms = opts.command_timeout_ms,
            .kitty_image_id = opts.kitty_image_id,
            .min_screencast_interval_ms = opts.min_screencast_interval_ms,
            .max_console_entries = @max(1, opts.max_console_entries),
        };
        managed_browser = null;
        errdefer session.close();

        try session.sendCommandDiscard("Page.enable", "{}");
        try session.sendCommandDiscard("DOM.enable", "{}");
        try session.sendCommandDiscard("Runtime.enable", "{}");

        if (opts.url) |target_url| {
            if (opts.endpoint != null and target_url.len > 0) {
                const nav_params = try std.json.Stringify.valueAlloc(allocator, .{ .url = target_url }, .{});
                defer allocator.free(nav_params);
                try session.sendCommandDiscard("Page.navigate", nav_params);
            }
        }

        return session;
    }

    pub fn close(self: *ReviewSession) void {
        if (self.screencast == .active) {
            self.sendCommandDiscard("Page.stopScreencast", "{}") catch {};
            self.screencast.deinit(self.allocator);
            self.last_rendered_size = null;
        }
        if (self.browser != null) {
            self.sendCommandDiscard("Browser.close", "{}") catch {};
        }
        self.ws.close();
        if (self.browser) |*b| {
            b.deinit();
            self.browser = null;
        }
        self.screencast.deinit(self.allocator);
        self.last_rendered_size = null;
        for (self.console_entries.items) |entry| entry.deinit(self.allocator);
        self.console_entries.deinit(self.allocator);
        self.console_entries = .empty;
    }

    pub fn deinit(self: *ReviewSession) void {
        self.close();
    }

    pub fn startScreencast(self: *ReviewSession, opts: ScreencastOptions) !void {
        const params = try std.json.Stringify.valueAlloc(self.allocator, .{
            .format = opts.format.wireName(),
            .quality = opts.quality,
            .maxWidth = opts.max_width,
            .maxHeight = opts.max_height,
            .everyNthFrame = opts.every_nth_frame,
        }, .{});
        defer self.allocator.free(params);
        try self.sendCommandDiscard("Page.startScreencast", params);
        if (self.screencast == .stopped) {
            self.screencast = .{ .active = .{} };
            self.last_rendered_size = null;
        }
    }

    pub fn stopScreencast(self: *ReviewSession) !void {
        if (self.screencast == .stopped) return;
        try self.sendCommandDiscard("Page.stopScreencast", "{}");
        self.screencast.deinit(self.allocator);
        self.last_rendered_size = null;
    }

    pub fn pollEvents(self: *ReviewSession, timeout_ms: i32) !usize {
        var processed: usize = 0;
        var wait_ms = timeout_ms;
        while (true) {
            const msg = self.ws.readTextMessage(wait_ms) catch |err| switch (err) {
                error.TimedOut => break,
                else => return err,
            };
            defer self.allocator.free(msg);
            if (try self.handleIncomingMessage(msg, null)) |unused| self.allocator.free(unused);
            processed += 1;
            wait_ms = 0;
        }
        return processed;
    }

    pub fn latestScreencastFrame(self: *const ReviewSession) ?*const ScreencastFrame {
        switch (self.screencast) {
            .stopped => return null,
            .active => |*tracker| {
                if (tracker.latest_frame) |*frame| return frame;
                return null;
            },
        }
    }

    pub fn renderScreencastToKitty(
        self: *ReviewSession,
        out: *std.ArrayList(u8),
        allocator: Allocator,
        available_cols: usize,
        available_rows: usize,
    ) !bool {
        const tracker = switch (self.screencast) {
            .stopped => return false,
            .active => |*t| t,
        };
        const frame = tracker.latest_frame orelse return false;
        if (frame.format != .png) return false;

        const width: u32 = if (frame.width > 0)
            frame.width
        else if (frame.metadata.device_width > 0)
            @intFromFloat(frame.metadata.device_width)
        else
            800;
        const height: u32 = if (frame.height > 0)
            frame.height
        else if (frame.metadata.device_height > 0)
            @intFromFloat(frame.metadata.device_height)
        else
            600;

        const target_size = kitty.fitViewport(width, height, available_cols, available_rows) orelse return false;
        const size_changed = if (tracker.last_rendered_size) |prev|
            prev.cols != target_size.cols or prev.rows != target_size.rows
        else
            true;
        if (frame.seq == tracker.last_rendered_seq and !size_changed) return false;

        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (tracker.last_rendered_seq != 0 and !size_changed and self.min_screencast_interval_ms > 0) {
            if (now_ms - tracker.last_render_ms < self.min_screencast_interval_ms) {
                self.session_stats.screencast_frames_throttled += 1;
                return false;
            }
        }

        const replace_existing = tracker.last_rendered_seq != 0;
        try kitty.appendScreencastFrame(out, allocator, self.kitty_image_id, target_size, frame.bytes, replace_existing);
        tracker.last_rendered_seq = frame.seq;
        tracker.last_rendered_size = target_size;
        tracker.last_render_ms = now_ms;
        self.last_rendered_size = target_size;
        self.session_stats.screencast_frames_rendered += 1;
        return true;
    }

    pub fn terminalCellToViewport(self: *const ReviewSession, rel_col: usize, rel_row: usize) ?ViewportPoint {
        const tracker = switch (self.screencast) {
            .stopped => return null,
            .active => |*t| t,
        };
        const size = tracker.last_rendered_size orelse return null;
        const frame = tracker.latest_frame orelse return null;
        if (size.cols == 0 or size.rows == 0) return null;

        const vw: f64 = if (frame.metadata.device_width > 0)
            frame.metadata.device_width
        else if (frame.width > 0)
            @floatFromInt(frame.width)
        else
            return null;
        const vh: f64 = if (frame.metadata.device_height > 0)
            frame.metadata.device_height
        else if (frame.height > 0)
            @floatFromInt(frame.height)
        else
            return null;

        const clamped_col = @min(rel_col, size.cols - 1);
        const clamped_row = @min(rel_row, size.rows - 1);
        const norm_x = (@as(f64, @floatFromInt(clamped_col)) + 0.5) / @as(f64, @floatFromInt(size.cols));
        const norm_y = (@as(f64, @floatFromInt(clamped_row)) + 0.5) / @as(f64, @floatFromInt(size.rows));
        return .{
            .x = @intFromFloat(@round(norm_x * vw)),
            .y = @intFromFloat(@round(norm_y * vh)),
        };
    }

    pub fn inspectAtTerminalCell(self: *ReviewSession, rel_col: usize, rel_row: usize) !ElementCapture {
        const pt = self.terminalCellToViewport(rel_col, rel_row) orelse return error.NoScreencastFrame;
        return self.inspectAtPoint(pt.x, pt.y);
    }

    pub fn inspectAtPoint(self: *ReviewSession, x: i32, y: i32) !ElementCapture {
        const loc_params = try std.json.Stringify.valueAlloc(self.allocator, .{
            .x = x,
            .y = y,
            .includeUserAgentShadowDOM = false,
            .ignorePointerEventsNone = false,
        }, .{});
        defer self.allocator.free(loc_params);

        const loc_raw = try self.sendCommand("DOM.getNodeForLocation", loc_params);
        defer self.allocator.free(loc_raw);
        const loc_parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, loc_raw, .{});
        defer loc_parsed.deinit();

        const loc_obj = if (loc_parsed.value == .object) loc_parsed.value.object else return error.InvalidResponse;
        const backend_node_id = jsonInt(loc_obj.get("backendNodeId")) orelse return error.NodeNotFound;
        const node_id = jsonInt(loc_obj.get("nodeId"));

        const desc_params = try std.json.Stringify.valueAlloc(self.allocator, .{
            .backendNodeId = backend_node_id,
            .depth = 0,
        }, .{});
        defer self.allocator.free(desc_params);
        const desc_raw = try self.sendCommand("DOM.describeNode", desc_params);
        defer self.allocator.free(desc_raw);
        const desc_parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, desc_raw, .{});
        defer desc_parsed.deinit();

        const desc_info = try parseDescribedNode(self.allocator, desc_parsed.value);
        errdefer {
            self.allocator.free(desc_info.selector);
            self.allocator.free(desc_info.tag_name);
        }

        const box_params = try std.json.Stringify.valueAlloc(self.allocator, .{
            .backendNodeId = backend_node_id,
        }, .{});
        defer self.allocator.free(box_params);
        const box_raw = try self.sendCommand("DOM.getBoxModel", box_params);
        defer self.allocator.free(box_raw);
        const box_parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, box_raw, .{});
        defer box_parsed.deinit();

        const box = parseBoxModel(box_parsed.value) orelse BoundingBox{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .width = 0,
            .height = 0,
        };

        return .{
            .selector = desc_info.selector,
            .tag_name = desc_info.tag_name,
            .backend_node_id = backend_node_id,
            .node_id = node_id,
            .box = box,
            .click_x = x,
            .click_y = y,
        };
    }

    pub fn captureScreenshot(self: *ReviewSession, opts: ScreenshotOptions) ![]u8 {
        const params = try std.json.Stringify.valueAlloc(self.allocator, .{
            .format = "png",
            .fromSurface = opts.from_surface,
            .captureBeyondViewport = opts.capture_beyond_viewport,
        }, .{});
        defer self.allocator.free(params);

        const res_raw = try self.sendCommand("Page.captureScreenshot", params);
        defer self.allocator.free(res_raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, res_raw, .{});
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidResponse;
        const data_val = parsed.value.object.get("data") orelse return error.InvalidResponse;
        if (data_val != .string or data_val.string.len == 0) return error.InvalidResponse;

        const png_bytes = try decodeBase64Alloc(self.allocator, data_val.string);
        errdefer self.allocator.free(png_bytes);
        if (image.Format.sniff(png_bytes) != .png) return error.InvalidPng;
        return png_bytes;
    }

    pub fn captureScreenshotToBlob(
        self: *ReviewSession,
        workspace: std.Io.Dir,
        opts: ScreenshotOptions,
    ) !ScreenshotSnapshot {
        const png_bytes = try self.captureScreenshot(opts);
        errdefer self.allocator.free(png_bytes);

        const dims = image.pngDimensions(.{ .format = .png, .bytes = png_bytes }) orelse image.Dimensions{ .width = 0, .height = 0 };
        const blob_path = try journal.writeBlob(self.allocator, self.io, workspace, png_bytes);
        return .{
            .blob_path = blob_path,
            .png_bytes = png_bytes,
            .width = dims.width,
            .height = dims.height,
        };
    }

    pub fn consoleEntries(self: *const ReviewSession) []const ConsoleEntry {
        return self.console_entries.items;
    }

    pub fn clearConsoleEntries(self: *ReviewSession) void {
        for (self.console_entries.items) |entry| entry.deinit(self.allocator);
        self.console_entries.clearRetainingCapacity();
    }

    pub fn stats(self: *const ReviewSession) SessionStats {
        return self.session_stats;
    }

    fn sendCommandDiscard(self: *ReviewSession, method: []const u8, params_json: []const u8) !void {
        const raw = try self.sendCommand(method, params_json);
        self.allocator.free(raw);
    }

    fn sendCommand(self: *ReviewSession, method: []const u8, params_json: []const u8) ![]u8 {
        const id = self.next_id;
        self.next_id += 1;

        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ id, method, params_json },
        );
        defer self.allocator.free(payload);
        try self.ws.sendText(payload);

        var result_out: ?[]u8 = null;
        errdefer if (result_out) |r| self.allocator.free(r);

        const deadline_ms: ?i64 = if (self.command_timeout_ms > 0)
            std.Io.Clock.awake.now(self.io).toMilliseconds() + @as(i64, self.command_timeout_ms)
        else
            null;

        while (result_out == null) {
            const wait_ms: i32 = if (deadline_ms) |dl| blk: {
                const rem = dl - std.Io.Clock.awake.now(self.io).toMilliseconds();
                if (rem <= 0) return error.TimedOut;
                break :blk @intCast(@min(rem, @as(i64, std.math.maxInt(i32))));
            } else self.command_timeout_ms;
            const msg = try self.ws.readTextMessage(wait_ms);
            defer self.allocator.free(msg);
            result_out = try self.handleIncomingMessage(msg, id);
        }
        return result_out.?;
    }

    fn handleIncomingMessage(self: *ReviewSession, raw_json: []const u8, expected_id: ?u64) !?[]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;

        if (obj.get("id")) |id_val| {
            const msg_id = jsonU64(id_val) orelse return null;
            if (expected_id != null and msg_id == expected_id.?) {
                if (obj.get("error") != null) return error.CdpCommandFailed;
                if (obj.get("result")) |res| {
                    return try std.json.Stringify.valueAlloc(self.allocator, res, .{});
                }
                return try self.allocator.dupe(u8, "{}");
            }
            return null;
        }

        const method_val = obj.get("method") orelse return null;
        if (method_val != .string) return null;
        const params_val = obj.get("params") orelse std.json.Value{ .null = {} };

        if (std.mem.eql(u8, method_val.string, "Page.screencastFrame")) {
            try self.handleScreencastFrameEvent(params_val);
        } else if (std.mem.eql(u8, method_val.string, "Runtime.consoleAPICalled")) {
            try self.handleConsoleEvent(params_val);
        } else if (std.mem.eql(u8, method_val.string, "Runtime.exceptionThrown")) {
            try self.handleExceptionEvent(params_val);
        }
        return null;
    }

    fn handleScreencastFrameEvent(self: *ReviewSession, params_val: std.json.Value) !void {
        if (params_val != .object) return;
        const obj = params_val.object;
        const session_id = jsonInt(obj.get("sessionId")) orelse return;
        const data_val = obj.get("data") orelse return;
        if (data_val != .string or data_val.string.len == 0) return;

        self.session_stats.screencast_frames_received += 1;
        defer {
            self.sendScreencastFrameAck(session_id) catch {};
        }

        const bytes = decodeBase64Alloc(self.allocator, data_val.string) catch return;
        errdefer self.allocator.free(bytes);
        const format = image.Format.sniff(bytes) orelse {
            self.allocator.free(bytes);
            return;
        };

        var meta = ScreencastMetadata{};
        if (obj.get("metadata")) |mval| {
            if (mval == .object) {
                meta.device_width = jsonFloat(mval.object.get("deviceWidth")) orelse 0;
                meta.device_height = jsonFloat(mval.object.get("deviceHeight")) orelse 0;
                meta.offset_top = jsonFloat(mval.object.get("offsetTop")) orelse 0;
                meta.page_scale_factor = jsonFloat(mval.object.get("pageScaleFactor")) orelse 1;
                meta.scroll_offset_x = jsonFloat(mval.object.get("scrollOffsetX")) orelse 0;
                meta.scroll_offset_y = jsonFloat(mval.object.get("scrollOffsetY")) orelse 0;
                meta.timestamp = jsonFloat(mval.object.get("timestamp")) orelse 0;
            }
        }

        const dims = if (format == .png)
            image.pngDimensions(.{ .format = .png, .bytes = bytes })
        else
            null;
        const width: u32 = if (dims) |d| d.width else if (meta.device_width > 0) @intFromFloat(meta.device_width) else 0;
        const height: u32 = if (dims) |d| d.height else if (meta.device_height > 0) @intFromFloat(meta.device_height) else 0;

        switch (self.screencast) {
            .stopped => {
                self.allocator.free(bytes);
                return;
            },
            .active => |*tracker| {
                if (tracker.latest_frame) |*old| old.deinit(self.allocator);
                tracker.latest_frame = .{
                    .seq = self.session_stats.screencast_frames_received,
                    .session_id = session_id,
                    .format = format,
                    .bytes = bytes,
                    .width = width,
                    .height = height,
                    .metadata = meta,
                };
            },
        }
    }

    fn sendScreencastFrameAck(self: *ReviewSession, session_id: i64) !void {
        const id = self.next_id;
        self.next_id += 1;
        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"id\":{d},\"method\":\"Page.screencastFrameAck\",\"params\":{{\"sessionId\":{d}}}}}",
            .{ id, session_id },
        );
        defer self.allocator.free(payload);
        try self.ws.sendText(payload);
        self.session_stats.screencast_frames_acked += 1;
    }

    fn handleConsoleEvent(self: *ReviewSession, params_val: std.json.Value) !void {
        if (params_val != .object) return;
        const obj = params_val.object;
        const level_str = if (obj.get("type")) |v| (if (v == .string) v.string else "log") else "log";

        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(self.allocator);
        if (obj.get("args")) |args_val| {
            if (args_val == .array) {
                for (args_val.array.items, 0..) |arg, idx| {
                    if (idx > 0) try text_buf.append(self.allocator, ' ');
                    try appendRemoteObjectText(self.allocator, &text_buf, arg);
                }
            }
        }

        var url: ?[]u8 = null;
        errdefer if (url) |u| self.allocator.free(u);
        var line_number: ?u32 = null;
        var column_number: ?u32 = null;

        if (obj.get("stackTrace")) |st| {
            if (st == .object) {
                if (st.object.get("callFrames")) |frames| {
                    if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                        const frame0 = frames.array.items[0].object;
                        if (frame0.get("url")) |u| {
                            if (u == .string and u.string.len > 0) {
                                url = try self.allocator.dupe(u8, u.string);
                            }
                        }
                        if (jsonInt(frame0.get("lineNumber"))) |ln| {
                            if (ln >= 0) line_number = @intCast(ln);
                        }
                        if (jsonInt(frame0.get("columnNumber"))) |cn| {
                            if (cn >= 0) column_number = @intCast(cn);
                        }
                    }
                }
            }
        }

        try self.pushConsoleEntry(.{
            .kind = .console,
            .level = try self.allocator.dupe(u8, level_str),
            .text = try text_buf.toOwnedSlice(self.allocator),
            .url = url,
            .line_number = line_number,
            .column_number = column_number,
            .timestamp_ms = jsonFloat(obj.get("timestamp")) orelse 0,
        });
    }

    fn handleExceptionEvent(self: *ReviewSession, params_val: std.json.Value) !void {
        if (params_val != .object) return;
        const obj = params_val.object;
        const details_val = obj.get("exceptionDetails") orelse return;
        if (details_val != .object) return;
        const details = details_val.object;

        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(self.allocator);
        if (details.get("text")) |t| {
            if (t == .string and t.string.len > 0) {
                try text_buf.appendSlice(self.allocator, t.string);
            }
        }
        if (details.get("exception")) |ex| {
            if (ex == .object) {
                if (ex.object.get("description")) |desc| {
                    if (desc == .string and desc.string.len > 0) {
                        if (text_buf.items.len > 0) try text_buf.appendSlice(self.allocator, ": ");
                        try text_buf.appendSlice(self.allocator, desc.string);
                    }
                }
            }
        }

        const url = if (details.get("url")) |u|
            (if (u == .string and u.string.len > 0) try self.allocator.dupe(u8, u.string) else null)
        else
            null;
        errdefer if (url) |u| self.allocator.free(u);

        const line_number: ?u32 = if (jsonInt(details.get("lineNumber"))) |ln|
            (if (ln >= 0) @intCast(ln) else null)
        else
            null;
        const column_number: ?u32 = if (jsonInt(details.get("columnNumber"))) |cn|
            (if (cn >= 0) @intCast(cn) else null)
        else
            null;

        try self.pushConsoleEntry(.{
            .kind = .exception,
            .level = try self.allocator.dupe(u8, "exception"),
            .text = try text_buf.toOwnedSlice(self.allocator),
            .url = url,
            .line_number = line_number,
            .column_number = column_number,
            .timestamp_ms = jsonFloat(obj.get("timestamp")) orelse 0,
        });
    }

    fn pushConsoleEntry(self: *ReviewSession, entry: ConsoleEntry) !void {
        errdefer entry.deinit(self.allocator);
        if (self.console_entries.items.len >= self.max_console_entries) {
            const oldest = self.console_entries.orderedRemove(0);
            oldest.deinit(self.allocator);
            self.session_stats.console_entries_dropped += 1;
        }
        try self.console_entries.append(self.allocator, entry);
    }
};

fn appendRemoteObjectText(allocator: Allocator, out: *std.ArrayList(u8), val: std.json.Value) Allocator.Error!void {
    if (val != .object) return;
    const obj = val.object;
    if (obj.get("value")) |v| {
        switch (v) {
            .string => |s| try out.appendSlice(allocator, s),
            .integer => |n| try out.print(allocator, "{d}", .{n}),
            .float => |f| try out.print(allocator, "{d}", .{f}),
            .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .null => try out.appendSlice(allocator, "null"),
            else => {
                const serialized = try std.json.Stringify.valueAlloc(allocator, v, .{});
                defer allocator.free(serialized);
                try out.appendSlice(allocator, serialized);
            },
        }
        return;
    }
    if (obj.get("description")) |d| {
        if (d == .string) {
            try out.appendSlice(allocator, d.string);
            return;
        }
    }
    if (obj.get("unserializableValue")) |u| {
        if (u == .string) {
            try out.appendSlice(allocator, u.string);
            return;
        }
    }
    if (obj.get("type")) |t| {
        if (t == .string) try out.appendSlice(allocator, t.string);
    }
}

const DescribedNodeInfo = struct {
    selector: []u8,
    tag_name: []u8,
};

fn parseDescribedNode(allocator: Allocator, root: std.json.Value) !DescribedNodeInfo {
    if (root != .object) return error.InvalidResponse;
    const node_val = root.object.get("node") orelse return error.InvalidResponse;
    if (node_val != .object) return error.InvalidResponse;
    const node = node_val.object;

    const raw_tag = blk: {
        if (node.get("localName")) |v| {
            if (v == .string and v.string.len > 0) break :blk v.string;
        }
        if (node.get("nodeName")) |v| {
            if (v == .string and v.string.len > 0) break :blk v.string;
        }
        break :blk "unknown";
    };

    const tag_name = try allocator.alloc(u8, raw_tag.len);
    errdefer allocator.free(tag_name);
    for (raw_tag, 0..) |ch, i| {
        tag_name[i] = std.ascii.toLower(ch);
    }

    var id_attr: ?[]const u8 = null;
    var class_attr: ?[]const u8 = null;
    var testid_attr: ?[]const u8 = null;
    var name_attr: ?[]const u8 = null;

    if (node.get("attributes")) |attrs_val| {
        if (attrs_val == .array) {
            var i: usize = 0;
            while (i + 1 < attrs_val.array.items.len) : (i += 2) {
                const k = attrs_val.array.items[i];
                const v = attrs_val.array.items[i + 1];
                if (k != .string or v != .string) continue;
                const val = std.mem.trim(u8, v.string, " \t\r\n");
                if (val.len == 0) continue;
                if (std.mem.eql(u8, k.string, "id")) {
                    id_attr = val;
                } else if (std.mem.eql(u8, k.string, "class")) {
                    class_attr = val;
                } else if (std.mem.eql(u8, k.string, "data-testid")) {
                    testid_attr = val;
                } else if (std.mem.eql(u8, k.string, "name")) {
                    name_attr = val;
                }
            }
        }
    }

    var selector_buf: std.ArrayList(u8) = .empty;
    errdefer selector_buf.deinit(allocator);
    try selector_buf.appendSlice(allocator, tag_name);

    if (id_attr) |id_val| {
        try selector_buf.append(allocator, '#');
        try selector_buf.appendSlice(allocator, id_val);
    } else if (testid_attr) |tid| {
        try selector_buf.print(allocator, "[data-testid=\"{s}\"]", .{tid});
    } else if (class_attr) |classes| {
        var it = std.mem.tokenizeAny(u8, classes, " \t\r\n");
        var count: usize = 0;
        while (it.next()) |cls| {
            if (count >= 4) break;
            try selector_buf.append(allocator, '.');
            try selector_buf.appendSlice(allocator, cls);
            count += 1;
        }
    } else if (name_attr) |nm| {
        try selector_buf.print(allocator, "[name=\"{s}\"]", .{nm});
    }

    return .{
        .selector = try selector_buf.toOwnedSlice(allocator),
        .tag_name = tag_name,
    };
}

fn parseBoxModel(root: std.json.Value) ?BoundingBox {
    if (root != .object) return null;
    const model_val = root.object.get("model") orelse return null;
    if (model_val != .object) return null;
    const model = model_val.object;

    const quad_val = model.get("border") orelse model.get("content") orelse return null;
    if (quad_val != .array or quad_val.array.items.len < 8) return null;

    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);

    var i: usize = 0;
    while (i < 8) : (i += 2) {
        const px = jsonFloat(quad_val.array.items[i]) orelse return null;
        const py = jsonFloat(quad_val.array.items[i + 1]) orelse return null;
        min_x = @min(min_x, px);
        max_x = @max(max_x, px);
        min_y = @min(min_y, py);
        max_y = @max(max_y, py);
    }

    const width = if (max_x > min_x) max_x - min_x else (jsonFloat(model.get("width")) orelse 0);
    const height = if (max_y > min_y) max_y - min_y else (jsonFloat(model.get("height")) orelse 0);
    return .{
        .x = min_x,
        .y = min_y,
        .width = width,
        .height = height,
    };
}

fn decodeBase64Alloc(allocator: Allocator, b64: []const u8) error{ InvalidBase64, OutOfMemory }![]u8 {
    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(b64) catch return error.InvalidBase64;
    const out = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(out);
    decoder.decode(out, b64) catch return error.InvalidBase64;
    return out;
}

fn jsonInt(maybe_val: ?std.json.Value) ?i64 {
    const val = maybe_val orelse return null;
    return switch (val) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn jsonU64(val: std.json.Value) ?u64 {
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (f >= 0) @intFromFloat(f) else null,
        else => null,
    };
}

fn jsonFloat(maybe_val: ?std.json.Value) ?f64 {
    const val = maybe_val orelse return null;
    return switch (val) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

pub fn formatReviewFeedback(
    allocator: Allocator,
    summary: []const u8,
    annotations: []const ElementAnnotation,
    snapshot_blob_path: ?[]const u8,
    diagnostics: []const ConsoleEntry,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<review-feedback backend=\"cdp\">\n");
    const trimmed_summary = std.mem.trim(u8, summary, " \t\r\n");
    if (trimmed_summary.len > 0) {
        try out.print(allocator, "summary: {s}\n", .{trimmed_summary});
    }
    if (snapshot_blob_path) |blob_path| {
        if (blob_path.len > 0) {
            try out.print(allocator, "{s}{s}\n", .{ snapshot_blob_marker, blob_path });
        }
    }
    if (annotations.len > 0) {
        try out.appendSlice(allocator, "elements:\n");
        for (annotations, 0..) |item, idx| {
            const c = item.capture;
            try out.print(
                allocator,
                "  - #{d} selector=\"{s}\" box=({d:.1},{d:.1},{d:.1}x{d:.1}) click=({d},{d})",
                .{ idx + 1, c.selector, c.box.x, c.box.y, c.box.width, c.box.height, c.click_x, c.click_y },
            );
            const note = std.mem.trim(u8, item.note, " \t\r\n");
            if (note.len > 0) {
                try out.print(allocator, " note=\"{s}\"", .{note});
            }
            try out.append(allocator, '\n');
        }
    }
    if (diagnostics.len > 0) {
        try out.appendSlice(allocator, "console_diagnostics:\n");
        for (diagnostics) |diag| {
            try out.print(allocator, "  - [{s}] {s}", .{ diag.level, diag.text });
            if (diag.url) |u| {
                if (diag.line_number) |ln| {
                    if (diag.column_number) |cn| {
                        try out.print(allocator, " ({s}:{d}:{d})", .{ u, ln, cn });
                    } else {
                        try out.print(allocator, " ({s}:{d})", .{ u, ln });
                    }
                } else {
                    try out.print(allocator, " ({s})", .{u});
                }
            }
            try out.append(allocator, '\n');
        }
    }
    try out.appendSlice(allocator, "</review-feedback>");
    return out.toOwnedSlice(allocator);
}

pub fn extractSnapshotBlobPaths(allocator: Allocator, text: []const u8) Allocator.Error![][]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }

    var search: usize = 0;
    while (std.mem.indexOfPos(u8, text, search, snapshot_blob_marker)) |pos| {
        const start = pos + snapshot_blob_marker.len;
        const end = std.mem.indexOfAnyPos(u8, text, start, "\r\n \t<>") orelse text.len;
        const candidate = text[start..end];
        if (journal.isValidBlobPath(candidate)) {
            var duplicate = false;
            for (paths.items) |existing| {
                if (std.mem.eql(u8, existing, candidate)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                try paths.ensureUnusedCapacity(allocator, 1);
                paths.appendAssumeCapacity(try allocator.dupe(u8, candidate));
            }
        }
        search = end;
    }
    return paths.toOwnedSlice(allocator);
}

pub const test_png_1x1 = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
    0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
    0x42, 0x60, 0x82,
};

pub const MockCdpServer = if (builtin.is_test) struct {
    allocator: Allocator,
    io: Io,
    listen_fd: posix.fd_t,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mutex: Io.Mutex = .init,
    received_methods: std.ArrayList([]u8) = .empty,
    acked_session_ids: std.ArrayList(i64) = .empty,
    discovered_via_http: std.atomic.Value(bool) = .init(false),
    saw_js_injection: std.atomic.Value(bool) = .init(false),

    pub fn start(allocator: Allocator, io: Io) !*MockCdpServer {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try address.listen(io, .{ .reuse_address = true });
        const actual_port = listener.socket.address.getPort();
        errdefer _ = std.c.close(listener.socket.handle);

        const self = try allocator.create(MockCdpServer);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .listen_fd = listener.socket.handle,
            .port = actual_port,
        };
        errdefer allocator.destroy(self);

        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn httpEndpoint(self: *const MockCdpServer, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn wsEndpoint(self: *const MockCdpServer, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/devtools/page/mock-1", .{self.port});
    }

    pub fn ackCount(self: *MockCdpServer) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.acked_session_ids.items.len;
    }

    pub fn hasMethod(self: *MockCdpServer, method: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.received_methods.items) |m| {
            if (std.mem.eql(u8, m, method)) return true;
        }
        return false;
    }

    pub fn stop(self: *MockCdpServer) void {
        self.stopping.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        _ = std.c.close(self.listen_fd);
        for (self.received_methods.items) |m| self.allocator.free(m);
        self.received_methods.deinit(self.allocator);
        self.acked_session_ids.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn serveLoop(self: *MockCdpServer) void {
        while (!self.stopping.load(.acquire)) {
            var pfd = [_]posix.pollfd{.{
                .fd = self.listen_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const ready = posix.poll(&pfd, 25) catch break;
            if (ready <= 0) continue;

            var addr: posix.sockaddr.storage = undefined;
            var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
            const client_fd = std.c.accept(self.listen_fd, @ptrCast(&addr), &addr_len);
            if (client_fd < 0) continue;
            disableSigpipe(client_fd);
            self.handleClient(client_fd);
            _ = std.c.close(client_fd);
        }
    }

    fn handleClient(self: *MockCdpServer, fd: posix.fd_t) void {
        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(self.allocator);
        var tmp: [4096]u8 = undefined;
        var sep_opt: ?usize = null;
        while (sep_opt == null and !self.stopping.load(.acquire)) {
            const n = readSomeFd(fd, &tmp, 100) catch |err| switch (err) {
                error.TimedOut => continue,
                else => return,
            };
            if (n == 0) return;
            req_buf.appendSlice(self.allocator, tmp[0..n]) catch return;
            sep_opt = std.mem.indexOf(u8, req_buf.items, "\r\n\r\n");
        }
        const sep = sep_opt orelse return;
        const headers = req_buf.items[0..sep];
        const first_line_end = std.mem.indexOf(u8, headers, "\r\n") orelse headers.len;
        const first_line = headers[0..first_line_end];

        if (findHeaderValue(headers, "sec-websocket-key")) |client_key| {
            var accept: [28]u8 = undefined;
            web_server.computeWsAcceptKey(client_key, &accept);
            const upgrade = std.fmt.allocPrint(
                self.allocator,
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                .{accept},
            ) catch return;
            defer self.allocator.free(upgrade);
            writeAllFd(fd, upgrade) catch return;

            var leftover: std.ArrayList(u8) = .empty;
            defer leftover.deinit(self.allocator);
            if (req_buf.items.len > sep + 4) {
                leftover.appendSlice(self.allocator, req_buf.items[sep + 4 ..]) catch return;
            }
            self.handleWsSession(fd, &leftover);
            return;
        }

        self.discovered_via_http.store(true, .release);
        const body = if (std.mem.indexOf(u8, first_line, "/json/new") != null)
            std.fmt.allocPrint(
                self.allocator,
                "{{\"id\":\"mock-1\",\"type\":\"page\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1:{d}/devtools/page/mock-1\"}}",
                .{self.port},
            ) catch return
        else if (std.mem.indexOf(u8, first_line, "/json/list") != null)
            std.fmt.allocPrint(
                self.allocator,
                "[{{\"id\":\"mock-1\",\"type\":\"page\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1:{d}/devtools/page/mock-1\"}}]",
                .{self.port},
            ) catch return
        else
            std.fmt.allocPrint(
                self.allocator,
                "{{\"Browser\":\"HeadlessChrome/Mock\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1:{d}/devtools/page/mock-1\"}}",
                .{self.port},
            ) catch return;
        defer self.allocator.free(body);

        const resp = std.fmt.allocPrint(
            self.allocator,
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ) catch return;
        defer self.allocator.free(resp);
        writeAllFd(fd, resp) catch {};
    }

    fn handleWsSession(self: *MockCdpServer, fd: posix.fd_t, buf: *std.ArrayList(u8)) void {
        var tmp: [4096]u8 = undefined;
        while (!self.stopping.load(.acquire)) {
            if (parseMaskedServerFrame(self.allocator, buf) catch return) |frame| {
                defer self.allocator.free(frame.payload);
                if (frame.opcode == 0x8) return;
                if (frame.opcode == 0x1) {
                    self.handleCdpCommand(fd, frame.payload);
                }
                continue;
            }
            const n = readSomeFd(fd, &tmp, 25) catch |err| switch (err) {
                error.TimedOut => continue,
                else => return,
            };
            if (n == 0) return;
            buf.appendSlice(self.allocator, tmp[0..n]) catch return;
        }
    }

    fn handleCdpCommand(self: *MockCdpServer, fd: posix.fd_t, text: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const id = jsonU64(obj.get("id") orelse return) orelse return;
        const method_val = obj.get("method") orelse return;
        if (method_val != .string) return;
        const method = method_val.string;

        if (std.mem.eql(u8, method, "Runtime.evaluate") or
            std.mem.eql(u8, method, "Page.addScriptToEvaluateOnNewDocument"))
        {
            self.saw_js_injection.store(true, .release);
        }

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const dup = self.allocator.dupe(u8, method) catch return;
            self.received_methods.append(self.allocator, dup) catch {
                self.allocator.free(dup);
                return;
            };
        }

        if (std.mem.eql(u8, method, "Page.screencastFrameAck")) {
            if (obj.get("params")) |p| {
                if (p == .object) {
                    if (jsonInt(p.object.get("sessionId"))) |sid| {
                        self.mutex.lockUncancelable(self.io);
                        defer self.mutex.unlock(self.io);
                        self.acked_session_ids.append(self.allocator, sid) catch {};
                    }
                }
            }
            sendUnmaskedText(self.allocator, fd, id, "{}") catch {};
            return;
        }

        if (std.mem.eql(u8, method, "Page.startScreencast")) {
            sendUnmaskedText(self.allocator, fd, id, "{}") catch {};
            var b64_buf: [256]u8 = undefined;
            const png_b64 = std.base64.standard.Encoder.encode(&b64_buf, &test_png_1x1);
            const frame_event = std.fmt.allocPrint(
                self.allocator,
                "{{\"method\":\"Page.screencastFrame\",\"params\":{{\"data\":\"{s}\",\"sessionId\":42,\"metadata\":{{\"deviceWidth\":800,\"deviceHeight\":600,\"pageScaleFactor\":1,\"timestamp\":1700000001.25}}}}}}",
                .{png_b64},
            ) catch return;
            defer self.allocator.free(frame_event);
            sendUnmaskedRaw(self.allocator, fd, frame_event) catch {};

            const console_event =
                \\{"method":"Runtime.consoleAPICalled","params":{"type":"error","timestamp":1700000002.5,"args":[{"type":"string","value":"Uncaught layout overflow"},{"type":"number","value":404}],"stackTrace":{"callFrames":[{"url":"http://127.0.0.1:3000/app.js","lineNumber":41,"columnNumber":12}]}}}
            ;
            sendUnmaskedRaw(self.allocator, fd, console_event) catch {};

            const exception_event =
                \\{"method":"Runtime.exceptionThrown","params":{"timestamp":1700000003.0,"exceptionDetails":{"text":"Uncaught","url":"http://127.0.0.1:3000/app.js","lineNumber":88,"columnNumber":4,"exception":{"description":"TypeError: Cannot read properties of null"}}}}
            ;
            sendUnmaskedRaw(self.allocator, fd, exception_event) catch {};
            return;
        }

        if (std.mem.eql(u8, method, "DOM.getNodeForLocation")) {
            sendUnmaskedText(self.allocator, fd, id, "{\"backendNodeId\":701,\"nodeId\":17}") catch {};
            return;
        }

        if (std.mem.eql(u8, method, "DOM.describeNode")) {
            sendUnmaskedText(
                self.allocator,
                fd,
                id,
                "{\"node\":{\"localName\":\"button\",\"nodeName\":\"BUTTON\",\"attributes\":[\"id\",\"checkout-cta\",\"class\",\"primary lg\"]}}",
            ) catch {};
            return;
        }

        if (std.mem.eql(u8, method, "DOM.getBoxModel")) {
            sendUnmaskedText(
                self.allocator,
                fd,
                id,
                "{\"model\":{\"border\":[120,240,320,240,320,288,120,288],\"width\":200,\"height\":48}}",
            ) catch {};
            return;
        }

        if (std.mem.eql(u8, method, "Page.captureScreenshot")) {
            var b64_buf: [256]u8 = undefined;
            const png_b64 = std.base64.standard.Encoder.encode(&b64_buf, &test_png_1x1);
            const result = std.fmt.allocPrint(self.allocator, "{{\"data\":\"{s}\"}}", .{png_b64}) catch return;
            defer self.allocator.free(result);
            sendUnmaskedText(self.allocator, fd, id, result) catch {};
            return;
        }

        sendUnmaskedText(self.allocator, fd, id, "{}") catch {};
    }

    const ParsedClientFrame = struct {
        opcode: u8,
        payload: []u8,
    };

    fn parseMaskedServerFrame(allocator: Allocator, buf: *std.ArrayList(u8)) !?ParsedClientFrame {
        if (buf.items.len < 2) return null;
        const opcode = buf.items[0] & 0x0f;
        const masked = (buf.items[1] & 0x80) != 0;
        const len7: u64 = buf.items[1] & 0x7f;
        var hdr_len: usize = 2;
        var plen: u64 = len7;
        if (len7 == 126) {
            if (buf.items.len < 4) return null;
            plen = std.mem.readInt(u16, buf.items[2..4], .big);
            hdr_len = 4;
        } else if (len7 == 127) {
            if (buf.items.len < 10) return null;
            plen = std.mem.readInt(u64, buf.items[2..10], .big);
            hdr_len = 10;
        }
        const mask_len: usize = if (masked) 4 else 0;
        const payload_len: usize = @intCast(plen);
        const total = hdr_len + mask_len + payload_len;
        if (buf.items.len < total) return null;

        const payload = try allocator.alloc(u8, payload_len);
        const data_start = hdr_len + mask_len;
        if (masked) {
            const mask = buf.items[hdr_len .. hdr_len + 4];
            for (buf.items[data_start..total], 0..) |b, i| {
                payload[i] = b ^ mask[i & 3];
            }
        } else {
            @memcpy(payload, buf.items[data_start..total]);
        }
        const rem = buf.items.len - total;
        if (rem > 0) {
            std.mem.copyForwards(u8, buf.items[0..rem], buf.items[total..]);
        }
        buf.items.len = rem;
        return .{ .opcode = opcode, .payload = payload };
    }

    fn sendUnmaskedText(allocator: Allocator, fd: posix.fd_t, id: u64, result_json: []const u8) !void {
        const msg = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"result\":{s}}}", .{ id, result_json });
        defer allocator.free(msg);
        try sendUnmaskedRaw(allocator, fd, msg);
    }

    fn sendUnmaskedRaw(allocator: Allocator, fd: posix.fd_t, payload: []const u8) !void {
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(allocator);
        try frame.append(allocator, 0x81);
        if (payload.len < 126) {
            try frame.append(allocator, @intCast(payload.len));
        } else if (payload.len <= std.math.maxInt(u16)) {
            try frame.append(allocator, 126);
            var len16: [2]u8 = undefined;
            std.mem.writeInt(u16, &len16, @intCast(payload.len), .big);
            try frame.appendSlice(allocator, &len16);
        } else {
            try frame.append(allocator, 127);
            var len64: [8]u8 = undefined;
            std.mem.writeInt(u64, &len64, @intCast(payload.len), .big);
            try frame.appendSlice(allocator, &len64);
        }
        try frame.appendSlice(allocator, payload);
        try writeAllFd(fd, frame.items);
    }
} else void;

test "ReviewSession rejects opening when review.cdp is false and spawns no browser process" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const err = ReviewSession.open(allocator, io, .{
        .enabled = false,
        .chrome_path = "/nonexistent/should-never-be-invoked-chrome",
    });
    try std.testing.expectError(error.CdpDisabled, err);
}

test "ReviewSession performs HTTP target discovery, screencast Kitty upload + ack, zero-injection DOM capture, PNG screenshot blob, and console diagnostics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var mock = try MockCdpServer.start(allocator, io);
    defer mock.stop();

    const http_endpoint = try mock.httpEndpoint(allocator);
    defer allocator.free(http_endpoint);

    var session = try ReviewSession.open(allocator, io, .{
        .enabled = true,
        .endpoint = http_endpoint,
        .url = "http://127.0.0.1:3000/checkout",
        .kitty_image_id = 4242,
    });
    defer session.deinit();

    try std.testing.expect(mock.discovered_via_http.load(.acquire));

    try session.startScreencast(.{ .format = .png, .max_width = 800, .max_height = 600 });
    _ = try session.pollEvents(500);

    const frame = session.latestScreencastFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(image.Format.png, frame.format);
    try std.testing.expectEqual(@as(i64, 42), frame.session_id);
    try std.testing.expectEqualSlices(u8, &test_png_1x1, frame.bytes);
    try std.testing.expectEqual(@as(u64, 1), session.stats().screencast_frames_acked);

    var kitty_out: std.ArrayList(u8) = .empty;
    defer kitty_out.deinit(allocator);
    const rendered = try session.renderScreencastToKitty(&kitty_out, allocator, 80, 24);
    try std.testing.expect(rendered);
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.items, "\x1b_Ga=T,t=d,f=100,q=2,i=4242,") != null);
    try std.testing.expect(!(try session.renderScreencastToKitty(&kitty_out, allocator, 80, 24)));

    const capture = try session.inspectAtPoint(220, 260);
    defer capture.deinit(allocator);
    try std.testing.expectEqualStrings("button#checkout-cta", capture.selector);
    try std.testing.expectEqualStrings("button", capture.tag_name);
    try std.testing.expectEqual(@as(i64, 701), capture.backend_node_id);
    try std.testing.expectEqual(@as(f64, 120), capture.box.x);
    try std.testing.expectEqual(@as(f64, 240), capture.box.y);
    try std.testing.expectEqual(@as(f64, 200), capture.box.width);
    try std.testing.expectEqual(@as(f64, 48), capture.box.height);
    try std.testing.expect(!mock.saw_js_injection.load(.acquire));

    const snap = try session.captureScreenshotToBlob(tmp.dir, .{});
    defer snap.deinit(allocator);
    try std.testing.expect(journal.isValidBlobPath(snap.blob_path));
    try std.testing.expectEqualSlices(u8, &test_png_1x1, snap.png_bytes);
    const stored = try journal.readBlob(allocator, io, tmp.dir, snap.blob_path, null);
    defer allocator.free(stored);
    try std.testing.expectEqualSlices(u8, &test_png_1x1, stored);

    const diagnostics = session.consoleEntries();
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    try std.testing.expectEqualStrings("error", diagnostics[0].level);
    try std.testing.expectEqualStrings("Uncaught layout overflow 404", diagnostics[0].text);
    try std.testing.expectEqualStrings("http://127.0.0.1:3000/app.js", diagnostics[0].url.?);
    try std.testing.expectEqual(@as(?u32, 41), diagnostics[0].line_number);
    try std.testing.expectEqual(ConsoleKind.exception, diagnostics[1].kind);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics[1].text, "TypeError") != null);

    const ann = [_]ElementAnnotation{.{
        .capture = try capture.clone(allocator),
        .note = try allocator.dupe(u8, "Align CTA with form column"),
    }};
    defer ann[0].deinit(allocator);

    const feedback = try formatReviewFeedback(allocator, "Fix CTA alignment", &ann, snap.blob_path, diagnostics);
    defer allocator.free(feedback);
    try std.testing.expect(std.mem.indexOf(u8, feedback, "<review-feedback backend=\"cdp\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, feedback, "button#checkout-cta") != null);
    try std.testing.expect(std.mem.indexOf(u8, feedback, "120.0,240.0,200.0x48.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, feedback, snap.blob_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, feedback, "[error] Uncaught layout overflow 404") != null);

    const extracted = try extractSnapshotBlobPaths(allocator, feedback);
    defer {
        for (extracted) |p| allocator.free(p);
        allocator.free(extracted);
    }
    try std.testing.expectEqual(@as(usize, 1), extracted.len);
    try std.testing.expectEqualStrings(snap.blob_path, extracted[0]);

    try std.testing.expect(mock.hasMethod("Page.screencastFrameAck"));
    try std.testing.expectEqual(@as(usize, 1), mock.ackCount());
}

test "extractDevToolsWsUrl parses Chromium stderr listening announcement" {
    const sample = "WARNING: something\nDevTools listening on ws://127.0.0.1:51234/devtools/browser/abc-123\n";
    try std.testing.expectEqualStrings(
        "ws://127.0.0.1:51234/devtools/browser/abc-123",
        extractDevToolsWsUrl(sample).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), extractDevToolsWsUrl("no websocket here"));
}

test "ManagedBrowser never spawns when review.cdp is false and cleans up temp profile on close when enabled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_root);

    var mock = try MockCdpServer.start(allocator, io);
    defer mock.stop();

    const ws_url = try mock.wsEndpoint(allocator);
    defer allocator.free(ws_url);

    const marker_path = try std.fs.path.join(allocator, &.{ tmp_root, "spawned.marker" });
    defer allocator.free(marker_path);
    const profile_record_path = try std.fs.path.join(allocator, &.{ tmp_root, "profile.path" });
    defer allocator.free(profile_record_path);
    const script_path = try std.fs.path.join(allocator, &.{ tmp_root, "fake-chrome.sh" });
    defer allocator.free(script_path);

    const script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\n" ++
            "echo spawned > \"{s}\"\n" ++
            "for arg in \"$@\"; do\n" ++
            "  case \"$arg\" in\n" ++
            "    --user-data-dir=*) printf '%s' \"${{arg#--user-data-dir=}}\" > \"{s}\" ;;\n" ++
            "  esac\n" ++
            "done\n" ++
            "echo \"DevTools listening on {s}\" >&2\n" ++
            "sleep 30\n",
        .{ marker_path, profile_record_path, ws_url },
    );
    defer allocator.free(script);

    {
        const file = try std.Io.Dir.createFileAbsolute(io, script_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o755),
        });
        defer file.close(io);
        var buf: [512]u8 = undefined;
        var writer = file.writer(io, &buf);
        try writer.interface.writeAll(script);
        try writer.interface.flush();
    }

    try std.testing.expectError(error.CdpDisabled, ReviewSession.open(allocator, io, .{
        .enabled = false,
        .chrome_path = script_path,
    }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, marker_path, .{}));

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_root);

    {
        var session = try ReviewSession.open(allocator, io, .{
            .enabled = true,
            .chrome_path = script_path,
            .environ_map = &env,
        });
        defer session.deinit();

        const png = try session.captureScreenshot(.{});
        defer allocator.free(png);
        try std.testing.expectEqualSlices(u8, &test_png_1x1, png);
    }

    try std.Io.Dir.accessAbsolute(io, marker_path, .{});
    const recorded_profile = try tmp.dir.readFileAlloc(io, "profile.path", allocator, .limited(4096));
    defer allocator.free(recorded_profile);
    try std.testing.expect(recorded_profile.len > 0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, recorded_profile, .{}));
}

test "console ring buffer evicts oldest entries cleanly and screencast throttling skips redundant Kitty uploads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var mock = try MockCdpServer.start(allocator, io);
    defer mock.stop();

    const ws_url = try mock.wsEndpoint(allocator);
    defer allocator.free(ws_url);

    var session = try ReviewSession.open(allocator, io, .{
        .enabled = true,
        .endpoint = ws_url,
        .max_console_entries = 1,
        .min_screencast_interval_ms = 60_000,
        .kitty_image_id = 6060,
    });
    defer session.deinit();

    try session.startScreencast(.{ .format = .png, .max_width = 800, .max_height = 600 });
    _ = try session.pollEvents(500);

    try std.testing.expectEqual(@as(usize, 1), session.consoleEntries().len);
    try std.testing.expectEqual(@as(u64, 1), session.stats().console_entries_dropped);
    try std.testing.expectEqual(ConsoleKind.exception, session.consoleEntries()[0].kind);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try std.testing.expect(try session.renderScreencastToKitty(&out, allocator, 60, 20));
    try std.testing.expectEqual(@as(u64, 1), session.stats().screencast_frames_rendered);

    try session.startScreencast(.{ .format = .png, .max_width = 800, .max_height = 600 });
    _ = try session.pollEvents(500);
    try std.testing.expectEqual(@as(u64, 2), session.stats().screencast_frames_acked);

    out.clearRetainingCapacity();
    try std.testing.expect(!(try session.renderScreencastToKitty(&out, allocator, 60, 20)));
    try std.testing.expectEqual(@as(u64, 1), session.stats().screencast_frames_throttled);

    try std.testing.expect(try session.renderScreencastToKitty(&out, allocator, 80, 24));
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b_Ga=d,d=i,i=6060,q=2\x1b\\\x1b_Ga=T,t=d,f=100,q=2,i=6060"));
}

fn testAcceptAndUpgradeWs(listen_fd: posix.fd_t) ?posix.fd_t {
    var storage: posix.sockaddr.storage = std.mem.zeroes(posix.sockaddr.storage);
    var slen: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
    const rc = std.c.accept(listen_fd, @ptrCast(&storage), &slen);
    if (rc < 0) return null;
    const fd: posix.fd_t = @intCast(rc);

    var req_buf: [2048]u8 = undefined;
    var total: usize = 0;
    while (total < req_buf.len) {
        const n = readSomeFd(fd, req_buf[total..], 2_000) catch {
            _ = std.c.close(fd);
            return null;
        };
        if (n == 0) {
            _ = std.c.close(fd);
            return null;
        }
        total += n;
        if (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") != null) break;
    }
    const sep = std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") orelse {
        _ = std.c.close(fd);
        return null;
    };
    const key = findHeaderValue(req_buf[0..sep], "sec-websocket-key") orelse {
        _ = std.c.close(fd);
        return null;
    };
    var accept: [28]u8 = undefined;
    web_server.computeWsAcceptKey(key, &accept);
    var resp_buf: [256]u8 = undefined;
    const resp = std.fmt.bufPrint(
        &resp_buf,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept[0..]},
    ) catch {
        _ = std.c.close(fd);
        return null;
    };
    writeAllFd(fd, resp) catch {
        _ = std.c.close(fd);
        return null;
    };
    return fd;
}

test "WsConnection peer Close transitions to peer_closed and closes stream FD cleanly on close()" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    defer _ = std.c.close(listener.socket.handle);
    const port = listener.socket.address.getPort();

    var done = std.atomic.Value(bool).init(false);
    const Ctx = struct {
        listen_fd: posix.fd_t,
        done: *std.atomic.Value(bool),
    };
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: Ctx) void {
            const fd = testAcceptAndUpgradeWs(ctx.listen_fd) orelse return;
            defer _ = std.c.close(fd);
            const close_frame = [_]u8{ 0x88, 0x02, 0x03, 0xe8 };
            writeAllFd(fd, &close_frame) catch return;
            while (!ctx.done.load(.acquire)) {
                var ts = posix.timespec{ .sec = 0, .nsec = 5_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
        }
    }.run, .{Ctx{ .listen_fd = listener.socket.handle, .done = &done }});
    defer {
        done.store(true, .release);
        thread.join();
    }

    const ws_url = try std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/devtools/page/close-test", .{port});
    defer allocator.free(ws_url);

    var ws = try WsConnection.connect(allocator, io, ws_url, 2_000);
    const raw_fd = ws.state.open.stream.socket.handle;

    try std.testing.expectError(error.UnexpectedEof, ws.readTextMessage(2_000));
    try std.testing.expect(ws.state == .peer_closed);
    try std.testing.expectError(error.WriteFailed, ws.sendText("after-close"));

    ws.close();
    try std.testing.expect(ws.state == .closed);

    const fd_check = std.c.fcntl(raw_fd, posix.F.GETFD);
    try std.testing.expect(fd_check < 0);
    try std.testing.expectEqual(posix.E.BADF, std.c.errno(fd_check));

    ws.close();
    try std.testing.expect(ws.state == .closed);
}

test "WsConnection preserves fragmented text buffer across read timeout and reassembles continuation frame" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    defer _ = std.c.close(listener.socket.handle);
    const port = listener.socket.address.getPort();

    var send_second = std.atomic.Value(bool).init(false);
    const Ctx = struct {
        listen_fd: posix.fd_t,
        send_second: *std.atomic.Value(bool),
    };
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: Ctx) void {
            const fd = testAcceptAndUpgradeWs(ctx.listen_fd) orelse return;
            defer _ = std.c.close(fd);

            const part1 = "hello ";
            const f1_hdr = [_]u8{ 0x01, @intCast(part1.len) };
            writeAllFd(fd, &f1_hdr) catch return;
            writeAllFd(fd, part1) catch return;

            while (!ctx.send_second.load(.acquire)) {
                var ts = posix.timespec{ .sec = 0, .nsec = 5_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }

            const part2 = "world";
            const f2_hdr = [_]u8{ 0x80, @intCast(part2.len) };
            writeAllFd(fd, &f2_hdr) catch return;
            writeAllFd(fd, part2) catch return;
        }
    }.run, .{Ctx{ .listen_fd = listener.socket.handle, .send_second = &send_second }});
    defer {
        send_second.store(true, .release);
        thread.join();
    }

    const ws_url = try std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/devtools/page/frag-test", .{port});
    defer allocator.free(ws_url);

    var ws = try WsConnection.connect(allocator, io, ws_url, 2_000);
    defer ws.close();

    try std.testing.expectError(error.TimedOut, ws.readTextMessage(25));
    try std.testing.expect(ws.state == .open);
    try std.testing.expect(ws.state.open.frag != null);

    send_second.store(true, .release);
    const assembled = try ws.readTextMessage(2_000);
    defer allocator.free(assembled);
    try std.testing.expectEqualStrings("hello world", assembled);
    try std.testing.expect(ws.state.open.frag == null);
}

test "ReviewSession sendCommand enforces monotonic total deadline despite screencast frames and stopScreencast clears stale state" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    defer _ = std.c.close(listener.socket.handle);
    const port = listener.socket.address.getPort();

    var stop_server = std.atomic.Value(bool).init(false);
    const Ctx = struct {
        allocator: Allocator,
        listen_fd: posix.fd_t,
        stop_server: *std.atomic.Value(bool),
    };
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: Ctx) void {
            const fd = testAcceptAndUpgradeWs(ctx.listen_fd) orelse return;
            defer _ = std.c.close(fd);

            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(ctx.allocator);
            var tmp: [4096]u8 = undefined;
            var flood_active = false;
            var frame_seq: i64 = 1;

            var b64_buf: [256]u8 = undefined;
            const png_b64 = std.base64.standard.Encoder.encode(&b64_buf, &test_png_1x1);

            while (!ctx.stop_server.load(.acquire)) {
                const n = readSomeFd(fd, &tmp, 15) catch |err| switch (err) {
                    error.TimedOut => blk: {
                        if (flood_active) {
                            const ev = std.fmt.allocPrint(
                                ctx.allocator,
                                "{{\"method\":\"Page.screencastFrame\",\"params\":{{\"sessionId\":{d},\"data\":\"{s}\",\"metadata\":{{\"deviceWidth\":800,\"deviceHeight\":600}}}}}}",
                                .{ frame_seq, png_b64 },
                            ) catch return;
                            defer ctx.allocator.free(ev);
                            frame_seq += 1;
                            MockCdpServer.sendUnmaskedRaw(ctx.allocator, fd, ev) catch return;
                        }
                        break :blk 0;
                    },
                    else => return,
                };
                if (n > 0) {
                    buf.appendSlice(ctx.allocator, tmp[0..n]) catch return;
                    while (true) {
                        const frame = (MockCdpServer.parseMaskedServerFrame(ctx.allocator, &buf) catch return) orelse break;
                        defer ctx.allocator.free(frame.payload);
                        if (frame.opcode == 0x8) return;
                        if (frame.opcode != 0x1) continue;

                        const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, frame.payload, .{}) catch continue;
                        defer parsed.deinit();
                        if (parsed.value != .object) continue;
                        const obj = parsed.value.object;
                        const id_val = obj.get("id") orelse continue;
                        const id = jsonU64(id_val) orelse continue;
                        const method_val = obj.get("method") orelse continue;
                        if (method_val != .string) continue;

                        if (std.mem.eql(u8, method_val.string, "Page.startScreencast")) {
                            MockCdpServer.sendUnmaskedText(ctx.allocator, fd, id, "{}") catch return;
                            const ev = std.fmt.allocPrint(
                                ctx.allocator,
                                "{{\"method\":\"Page.screencastFrame\",\"params\":{{\"sessionId\":{d},\"data\":\"{s}\",\"metadata\":{{\"deviceWidth\":800,\"deviceHeight\":600}}}}}}",
                                .{ frame_seq, png_b64 },
                            ) catch return;
                            defer ctx.allocator.free(ev);
                            frame_seq += 1;
                            MockCdpServer.sendUnmaskedRaw(ctx.allocator, fd, ev) catch return;
                        } else if (std.mem.eql(u8, method_val.string, "Page.captureScreenshot")) {
                            flood_active = true;
                        } else if (std.mem.eql(u8, method_val.string, "Page.stopScreencast")) {
                            flood_active = false;
                            MockCdpServer.sendUnmaskedText(ctx.allocator, fd, id, "{}") catch return;
                        } else if (!std.mem.eql(u8, method_val.string, "Page.screencastFrameAck")) {
                            MockCdpServer.sendUnmaskedText(ctx.allocator, fd, id, "{}") catch return;
                        }
                    }
                }
            }
        }
    }.run, .{Ctx{ .allocator = allocator, .listen_fd = listener.socket.handle, .stop_server = &stop_server }});
    defer {
        stop_server.store(true, .release);
        thread.join();
    }

    const ws_url = try std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/devtools/page/deadline-test", .{port});
    defer allocator.free(ws_url);

    var session = try ReviewSession.open(allocator, io, .{
        .enabled = true,
        .endpoint = ws_url,
        .command_timeout_ms = 120,
    });
    defer session.deinit();

    try session.startScreencast(.{ .format = .png, .max_width = 800, .max_height = 600 });
    _ = try session.pollEvents(500);
    try std.testing.expect(session.latestScreencastFrame() != null);

    var kitty_out: std.ArrayList(u8) = .empty;
    defer kitty_out.deinit(allocator);
    try std.testing.expect(try session.renderScreencastToKitty(&kitty_out, allocator, 60, 20));
    try std.testing.expect(session.last_rendered_size != null);

    const before_frames = session.stats().screencast_frames_received;
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectError(error.TimedOut, session.captureScreenshot(.{}));
    const elapsed_ms = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
    try std.testing.expect(elapsed_ms >= 90 and elapsed_ms < 1500);
    try std.testing.expect(session.stats().screencast_frames_received > before_frames);

    try session.stopScreencast();
    try std.testing.expect(session.screencast == .stopped);
    try std.testing.expect(session.latestScreencastFrame() == null);
    try std.testing.expect(session.last_rendered_size == null);
    try std.testing.expect(session.terminalCellToViewport(0, 0) == null);
}
