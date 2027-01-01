const std = @import("std");
const provider = @import("provider.zig");

const ChatProvider = provider.ChatProvider;
const ErrorDetail = provider.ErrorDetail;
const StreamSink = provider.StreamSink;

pub fn mapHttpStatus(status: std.http.Status) ChatProvider.Error!void {
    const code: u16 = @backingInt(status);
    if (code >= 200 and code < 300) return;
    if (status == .unauthorized or status == .forbidden) return error.Unauthorized;
    if (status == .too_many_requests) return error.RateLimited;
    if (code >= 500 and code < 600) return error.Unavailable;
    return error.InvalidResponse;
}

fn extractHttpErrorMessage(allocator: std.mem.Allocator, body: []const u8) ?[]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            const obj = parsed.value.object;
            if (obj.get("error")) |ev| {
                if (ev == .object) {
                    if (ev.object.get("message")) |m| {
                        if (m == .string and m.string.len > 0) return allocator.dupe(u8, m.string) catch null;
                    }
                } else if (ev == .string and ev.string.len > 0) {
                    return allocator.dupe(u8, ev.string) catch null;
                }
            }
            if (obj.get("message")) |m| {
                if (m == .string and m.string.len > 0) return allocator.dupe(u8, m.string) catch null;
            }
            if (obj.get("Message")) |m| {
                if (m == .string and m.string.len > 0) return allocator.dupe(u8, m.string) catch null;
            }
            if (obj.get("detail")) |d| {
                if (d == .string and d.string.len > 0) return allocator.dupe(u8, d.string) catch null;
            }
        }
    } else |_| {}
    const first_nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    const snippet = std.mem.trim(u8, trimmed[0..@min(first_nl, 220)], " \t\r\n");
    if (snippet.len == 0) return null;
    return allocator.dupe(u8, snippet) catch null;
}

fn recordHttpStatusError(
    allocator: std.mem.Allocator,
    detail: ?*ErrorDetail,
    status: std.http.Status,
    body: []const u8,
    hint: ?[]const u8,
) void {
    const out = detail orelse return;
    const code: u16 = @backingInt(status);
    const parsed_msg = extractHttpErrorMessage(allocator, body);
    defer if (parsed_msg) |m| allocator.free(m);

    if (parsed_msg) |msg| {
        if (hint) |h| {
            out.setFmt("HTTP {d}: {s} ({s})", .{ code, msg, h });
        } else {
            out.setFmt("HTTP {d}: {s}", .{ code, msg });
        }
    } else if (hint) |h| {
        out.setFmt("HTTP {d} ({s})", .{ code, h });
    } else {
        out.setFmt("HTTP {d}", .{code});
    }
}

pub fn checkHttpStatus(
    allocator: std.mem.Allocator,
    status: std.http.Status,
    detail: ?*ErrorDetail,
    body: []const u8,
    auth_hint: ?[]const u8,
) ChatProvider.Error!void {
    mapHttpStatus(status) catch |err| {
        recordHttpStatusError(allocator, detail, status, body, if (err == error.Unauthorized) auth_hint else null);
        return err;
    };
}

fn decimal(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var n: u64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n *| 10 +| (c - '0');
    }
    return n;
}

fn retryAfterMs(value: []const u8, now_ms: i64) ?u64 {
    const s = std.mem.trim(u8, value, " \t");
    if (decimal(s)) |seconds| return seconds *| 1000;

    const epoch = std.time.epoch;
    if (s.len != 29 or !std.mem.eql(u8, s[3..5], ", ") or s[7] != ' ' or s[11] != ' ' or
        s[16] != ' ' or s[19] != ':' or s[22] != ':' or !std.mem.eql(u8, s[25..], " GMT")) return null;
    const day = decimal(s[5..7]) orelse return null;
    const year: u16 = @intCast(decimal(s[12..16]) orelse return null);
    const hour = decimal(s[17..19]) orelse return null;
    const minute = decimal(s[20..22]) orelse return null;
    const second = decimal(s[23..25]) orelse return null;
    if (year < 1970 or day == 0 or hour >= 24 or minute >= 60 or second >= 60) return null;

    var days: u64 = 0;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (months, 1..) |name, m| {
        const count = epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
        if (std.mem.eql(u8, name, s[8..11])) {
            if (day > count) return null;
            days += day - 1;
            break;
        }
        days += count;
    } else return null;
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    if (!std.mem.eql(u8, weekdays[days % 7], s[0..3])) return null;
    const at_ms: i64 = @intCast((days * 86400 + hour * 3600 + minute * 60 + second) * 1000);
    return if (at_ms > now_ms) @intCast(at_ms -| now_ms) else null;
}

pub fn checkHttpResponseStatus(
    allocator: std.mem.Allocator,
    response: *std.http.Client.Response,
    detail: ?*ErrorDetail,
    auth_hint: ?[]const u8,
) ChatProvider.Error!void {
    const status = response.head.status;
    if (detail) |out| out.retry_after_ms = null;
    mapHttpStatus(status) catch |err| {
        if (detail) |out| {
            if (err == error.RateLimited) {
                var headers = response.head.iterateHeaders();
                while (headers.next()) |header| {
                    if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
                    const now = std.Io.Clock.real.now(response.request.client.io);
                    out.retry_after_ms = retryAfterMs(header.value, now.toMilliseconds());
                    break;
                }
            }
            const hint = if (err == error.Unauthorized) auth_hint else null;
            var body: BodyReader = undefined;
            if (body.init(allocator, response)) |reader| {
                defer body.deinit(allocator);
                var err_body: [4096]u8 = undefined;
                var filled: usize = 0;
                while (filled < err_body.len) {
                    const chunk = reader.peekGreedy(1) catch break;
                    const take = @min(chunk.len, err_body.len - filled);
                    @memcpy(err_body[filled .. filled + take], chunk[0..take]);
                    reader.toss(take);
                    filled += take;
                }
                recordHttpStatusError(allocator, out, status, err_body[0..filled], hint);
            } else |_| {
                recordHttpStatusError(allocator, out, status, "", hint);
            }
        }
        return err;
    };
}

pub fn mapClientError(err: std.http.Client.FetchError) ChatProvider.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.InvalidFormat,
        error.InvalidPort,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => error.InvalidResponse,
        else => error.Unavailable,
    };
}

pub fn sendRequestBody(req: *std.http.Client.Request, body: []const u8) ChatProvider.Error!void {
    req.transfer_encoding = .{ .content_length = body.len };
    var body_writer = req.sendBodyUnflushed(&.{}) catch return error.Unavailable;
    body_writer.writer.writeAll(body) catch return error.Unavailable;
    body_writer.end() catch return error.Unavailable;
    if (req.connection) |conn| {
        conn.flush() catch return error.Unavailable;
    }
}

fn allocDecompressBuffer(
    allocator: std.mem.Allocator,
    content_encoding: std.http.ContentEncoding,
) ChatProvider.Error![]u8 {
    return switch (content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.InvalidResponse,
    };
}

const ActivityReader = struct {
    upstream: *std.Io.Reader,
    activity: provider.StreamActivity,
    interface: std.Io.Reader,
    buffer: [256]u8,

    fn init(self: *ActivityReader, upstream: *std.Io.Reader, activity: provider.StreamActivity) void {
        self.upstream = upstream;
        self.activity = activity;
        self.interface = .{ .buffer = &self.buffer, .seek = 0, .end = 0, .vtable = &.{ .stream = stream } };
    }

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ActivityReader = @alignCast(@fieldParentPtr("interface", reader));
        const count = try self.upstream.stream(writer, limit);
        if (count > 0) self.activity.onBytes(self.activity.ctx);
        return count;
    }
};

pub const BodyReader = struct {
    transfer_buffer: [256]u8,
    decompress: std.http.Decompress,
    decompress_buffer: []u8,
    observed: ActivityReader,

    pub fn init(self: *BodyReader, allocator: std.mem.Allocator, response: *std.http.Client.Response) ChatProvider.Error!*std.Io.Reader {
        self.decompress_buffer = try allocDecompressBuffer(allocator, response.head.content_encoding);
        return response.readerDecompressing(&self.transfer_buffer, &self.decompress, self.decompress_buffer);
    }

    pub fn initWithActivity(
        self: *BodyReader,
        allocator: std.mem.Allocator,
        response: *std.http.Client.Response,
        activity: ?provider.StreamActivity,
    ) ChatProvider.Error!*std.Io.Reader {
        const observer = activity orelse return self.init(allocator, response);
        const encoding = response.head.content_encoding;
        self.decompress_buffer = try allocDecompressBuffer(allocator, encoding);

        self.observed.init(response.reader(&self.transfer_buffer), observer);
        return self.decompress.init(&self.observed.interface, self.decompress_buffer, encoding);
    }

    pub fn deinit(self: *BodyReader, allocator: std.mem.Allocator) void {
        allocator.free(self.decompress_buffer);
    }
};

pub fn contentTypeStartsWith(content_type: ?[]const u8, media_type: []const u8) bool {
    const raw = content_type orelse return false;
    return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, raw, " \t"), media_type);
}

pub const SseStatus = enum { more, drain_usage, done };

pub const SseLine = union(enum) {
    ignore,
    done,
    data: []const u8,

    pub fn parse(line: []const u8) SseLine {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) return .ignore;
        const payload = std.mem.trim(u8, trimmed["data:".len..], " \t");
        if (payload.len == 0) return .ignore;
        if (std.mem.eql(u8, payload, "[DONE]")) return .done;
        return .{ .data = payload };
    }
};

pub fn drainSseLines(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    sse: anytype,
    stream_sink: ?StreamSink,
    reasoning_sink: ?StreamSink,
) ChatProvider.Error!void {
    var line_buf: std.Io.Writer.Allocating = .init(allocator);
    defer line_buf.deinit();

    var finished = false;
    while (true) {
        line_buf.clearRetainingCapacity();
        _ = reader.streamDelimiterEnding(&line_buf.writer, '\n') catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.Unavailable,
        };
        const hit_delimiter = reader.seek < reader.end;
        if (hit_delimiter) reader.toss(1);

        switch (try sse.feedLine(line_buf.written(), stream_sink, reasoning_sink)) {
            .more => {},
            .drain_usage => finished = true,
            .done => return,
        }
        if (!hit_delimiter) {
            if (finished) return;
            return error.StreamInterrupted;
        }
    }
}

test "Retry-After accepts decimal seconds and future HTTP dates without wrapping excessive waits" {
    const now = 784111777250;
    try std.testing.expectEqual(3000, retryAfterMs("\t003 ", now).?);
    try std.testing.expectEqual(0, retryAfterMs("0", now).?);
    try std.testing.expectEqual(std.math.maxInt(u64), retryAfterMs("9999999999999999999999999", now).?);
    try std.testing.expectEqual(9750, retryAfterMs("Sun, 06 Nov 1994 08:49:47 GMT", now).?);
    for ([_][]const u8{
        "",                              "+3",                            "-1",                            "1.5", "3_0", "12 seconds", "Sun, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Nov 1994 08:49:47 UTC", "Sun, 31 Feb 1995 08:49:47 GMT", "Sun, 06 Nov 1994 08:60:47 GMT",
    }) |value| try std.testing.expectEqual(null, retryAfterMs(value, now));
}

test "maps authentication, rate limit, client, and server HTTP statuses to provider errors" {
    try mapHttpStatus(.ok);
    try std.testing.expectError(error.Unauthorized, mapHttpStatus(.unauthorized));
    try std.testing.expectError(error.Unauthorized, mapHttpStatus(.forbidden));
    try std.testing.expectError(error.RateLimited, mapHttpStatus(.too_many_requests));
    try std.testing.expectError(error.InvalidResponse, mapHttpStatus(.bad_request));
    try std.testing.expectError(error.Unavailable, mapHttpStatus(.service_unavailable));
}

test "maps buffered error details and only adds the login hint on authentication failure" {
    const allocator = std.testing.allocator;
    var detail = ErrorDetail{};
    const hint = "run login";

    try std.testing.expectError(error.Unauthorized, checkHttpStatus(
        allocator,
        .forbidden,
        &detail,
        "{\"error\":{\"message\":\"Access denied\"}}",
        hint,
    ));
    try std.testing.expectEqualStrings("HTTP 403: Access denied (run login)", detail.slice());

    try std.testing.expectError(error.RateLimited, checkHttpStatus(
        allocator,
        .too_many_requests,
        &detail,
        "{\"message\":\"Try again later\"}",
        hint,
    ));
    try std.testing.expectEqualStrings("HTTP 429: Try again later", detail.slice());
}

test "SSE framing ignores metadata and empty data, trims CRLF payloads, and recognizes DONE" {
    for ([_][]const u8{ "", ": heartbeat\r", "event: message\r", "id: 42", "data: \t\r" }) |line| {
        try std.testing.expectEqual(SseLine.ignore, SseLine.parse(line));
    }
    try std.testing.expectEqual(SseLine.done, SseLine.parse("data:\t[DONE] \r"));
    switch (SseLine.parse("data: \t{\"text\":\"a b\"}\t\r")) {
        .data => |data| try std.testing.expectEqualStrings("{\"text\":\"a b\"}", data),
        else => return error.TestUnexpectedResult,
    }
}

test "recordHttpStatusError extracts OpenAI and Bedrock error messages with actionable hints" {
    const allocator = std.testing.allocator;
    var detail = ErrorDetail{};

    recordHttpStatusError(
        allocator,
        &detail,
        .unauthorized,
        "{\"error\":{\"message\":\"Incorrect API key provided\"}}",
        "check SIMPLEX_API_KEY / OPENAI_API_KEY",
    );
    try std.testing.expectEqualStrings(
        "HTTP 401: Incorrect API key provided (check SIMPLEX_API_KEY / OPENAI_API_KEY)",
        detail.slice(),
    );

    recordHttpStatusError(
        allocator,
        &detail,
        .bad_request,
        "{\"message\":\"Invocation of model ID with on-demand throughput isn't supported\"}",
        null,
    );
    try std.testing.expectEqualStrings(
        "HTTP 400: Invocation of model ID with on-demand throughput isn't supported",
        detail.slice(),
    );
}
