const std = @import("std");
const builtin = @import("builtin");

pub const default_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const default_authorize_url = "https://auth.openai.com/oauth/authorize";
pub const default_token_url = "https://auth.openai.com/oauth/token";
pub const default_redirect_uri = "http://localhost:1455/auth/callback";
pub const default_callback_port: u16 = 1455;
pub const default_scope = "openid profile email offline_access";
pub const default_originator = "codex_cli_rs";
pub const refresh_leeway_ms: i64 = 60_000;

pub const OAuthConfig = struct {
    client_id: []const u8 = default_client_id,
    authorize_url: []const u8 = default_authorize_url,
    token_url: []const u8 = default_token_url,
    redirect_uri: []const u8 = default_redirect_uri,
    callback_port: u16 = default_callback_port,
    scope: []const u8 = default_scope,
    originator: []const u8 = default_originator,
};

pub const OAuthError = error{
    CallbackFailed,
    StateMismatch,
    AuthorizationDenied,
    TokenExchangeFailed,
    InvalidTokenResponse,
    Unauthorized,
    MissingHomeDir,
    OutOfMemory,
};

pub const PkcePair = struct {
    verifier: [43]u8,
    challenge: [43]u8,
    state: [22]u8,
};

pub const JwtClaims = struct {
    account_id: ?[]u8 = null,
    email: ?[]u8 = null,

    pub fn deinit(self: JwtClaims, allocator: std.mem.Allocator) void {
        if (self.account_id) |id| allocator.free(id);
        if (self.email) |email| allocator.free(email);
    }
};

pub const Credentials = struct {
    access_token: []u8,
    refresh_token: []u8,
    expires_at_ms: i64,
    account_id: ?[]u8 = null,
    email: ?[]u8 = null,

    pub fn deinit(self: Credentials, allocator: std.mem.Allocator) void {
        allocator.free(self.access_token);
        allocator.free(self.refresh_token);
        if (self.account_id) |id| allocator.free(id);
        if (self.email) |email| allocator.free(email);
    }

    pub fn clone(self: Credentials, allocator: std.mem.Allocator) error{OutOfMemory}!Credentials {
        const access_token = try allocator.dupe(u8, self.access_token);
        errdefer allocator.free(access_token);
        const refresh_token = try allocator.dupe(u8, self.refresh_token);
        errdefer allocator.free(refresh_token);
        const account_id = if (self.account_id) |id| try allocator.dupe(u8, id) else null;
        errdefer if (account_id) |id| allocator.free(id);
        const email = if (self.email) |e| try allocator.dupe(u8, e) else null;
        return .{
            .access_token = access_token,
            .refresh_token = refresh_token,
            .expires_at_ms = self.expires_at_ms,
            .account_id = account_id,
            .email = email,
        };
    }

    pub fn isExpired(self: Credentials, now_ms: i64, leeway_ms: i64) bool {
        return now_ms + leeway_ms >= self.expires_at_ms;
    }
};

pub fn computeChallenge(verifier: []const u8) [43]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    var challenge: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &digest);
    return challenge;
}

pub fn generatePkce(io: std.Io) PkcePair {
    var verifier_raw: [32]u8 = undefined;
    io.randomSecure(&verifier_raw) catch io.random(&verifier_raw);

    var state_raw: [16]u8 = undefined;
    io.randomSecure(&state_raw) catch io.random(&state_raw);

    var verifier: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&verifier, &verifier_raw);

    var state: [22]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&state, &state_raw);

    return .{
        .verifier = verifier,
        .challenge = computeChallenge(&verifier),
        .state = state,
    };
}

pub fn buildAuthorizeUrl(
    allocator: std.mem.Allocator,
    config: OAuthConfig,
    challenge: []const u8,
    state: []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, config.authorize_url);
    try out.appendSlice(allocator, "?response_type=code&client_id=");
    try appendUrlEncoded(allocator, &out, config.client_id);
    try out.appendSlice(allocator, "&redirect_uri=");
    try appendUrlEncoded(allocator, &out, config.redirect_uri);
    try out.appendSlice(allocator, "&scope=");
    try appendUrlEncoded(allocator, &out, config.scope);
    try out.appendSlice(allocator, "&code_challenge=");
    try appendUrlEncoded(allocator, &out, challenge);
    try out.appendSlice(allocator, "&code_challenge_method=S256&state=");
    try appendUrlEncoded(allocator, &out, state);
    try out.appendSlice(allocator, "&id_token_add_organizations=true&codex_cli_simplified_flow=true&originator=");
    try appendUrlEncoded(allocator, &out, config.originator);

    return out.toOwnedSlice(allocator);
}

pub const CallbackResult = union(enum) {
    authorized: struct {
        code: []u8,
        state: []u8,
    },
    denied: []u8,
    ignored,
    invalid,

    pub fn deinit(self: CallbackResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .authorized => |auth| {
                allocator.free(auth.code);
                allocator.free(auth.state);
            },
            .denied => |reason| allocator.free(reason),
            .ignored, .invalid => {},
        }
    }
};

pub fn parseCallbackTarget(allocator: std.mem.Allocator, target: []const u8) error{OutOfMemory}!CallbackResult {
    const query_sep = std.mem.indexOfScalar(u8, target, '?');
    const path = if (query_sep) |idx| target[0..idx] else target;
    if (!std.mem.eql(u8, path, "/auth/callback")) return .ignored;

    const query = if (query_sep) |idx| target[idx + 1 ..] else return .invalid;

    var code: ?[]u8 = null;
    errdefer if (code) |v| allocator.free(v);
    var state: ?[]u8 = null;
    errdefer if (state) |v| allocator.free(v);
    var err_code: ?[]u8 = null;
    errdefer if (err_code) |v| allocator.free(v);

    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const raw_val = pair[eq + 1 ..];

        if (std.mem.eql(u8, key, "code") and code == null) {
            code = try decodeUrlComponent(allocator, raw_val);
        } else if (std.mem.eql(u8, key, "state") and state == null) {
            state = try decodeUrlComponent(allocator, raw_val);
        } else if (std.mem.eql(u8, key, "error") and err_code == null) {
            err_code = try decodeUrlComponent(allocator, raw_val);
        }
    }

    if (err_code) |reason| {
        if (code) |v| allocator.free(v);
        if (state) |v| allocator.free(v);
        return .{ .denied = reason };
    }

    const found_code = code orelse {
        if (state) |v| allocator.free(v);
        return .invalid;
    };
    const found_state = state orelse {
        allocator.free(found_code);
        return .invalid;
    };

    if (found_code.len == 0 or found_state.len == 0) {
        allocator.free(found_code);
        allocator.free(found_state);
        return .invalid;
    }

    return .{ .authorized = .{
        .code = found_code,
        .state = found_state,
    } };
}

pub fn parsePastedCallback(
    allocator: std.mem.Allocator,
    raw_input: []const u8,
    expected_state: []const u8,
) OAuthError!?[]u8 {
    const trimmed = std.mem.trim(u8, raw_input, " \t\r\n\"'<>");
    if (trimmed.len == 0) return null;

    if (std.mem.indexOfScalar(u8, trimmed, '?')) |q_idx| {
        const after_q = trimmed[q_idx + 1 ..];
        const query = if (std.mem.indexOfScalar(u8, after_q, '#')) |hash_idx|
            after_q[0..hash_idx]
        else
            after_q;
        return try parseQueryCode(allocator, query, expected_state);
    }

    if (std.mem.indexOf(u8, trimmed, "code=") != null or std.mem.indexOf(u8, trimmed, "error=") != null) {
        const query = if (std.mem.indexOfScalar(u8, trimmed, '#')) |hash_idx|
            trimmed[0..hash_idx]
        else
            trimmed;
        return try parseQueryCode(allocator, query, expected_state);
    }

    if (std.mem.indexOfScalar(u8, trimmed, '#')) |hash_idx| {
        const raw_code = trimmed[0..hash_idx];
        const raw_state = trimmed[hash_idx + 1 ..];
        if (raw_code.len == 0) return error.CallbackFailed;
        if (raw_state.len > 0 and !std.mem.eql(u8, raw_state, expected_state)) {
            return error.StateMismatch;
        }
        return try decodeUrlComponent(allocator, raw_code);
    }

    if (std.mem.indexOfAny(u8, trimmed, " \t/\\:") != null) {
        return error.CallbackFailed;
    }

    return try allocator.dupe(u8, trimmed);
}

fn parseQueryCode(
    allocator: std.mem.Allocator,
    query: []const u8,
    expected_state: []const u8,
) OAuthError![]u8 {
    var code: ?[]u8 = null;
    errdefer if (code) |v| allocator.free(v);
    var state: ?[]u8 = null;
    defer if (state) |v| allocator.free(v);
    var err_code: ?[]u8 = null;
    defer if (err_code) |v| allocator.free(v);

    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const raw_val = pair[eq + 1 ..];

        if (std.mem.eql(u8, key, "code") and code == null) {
            code = try decodeUrlComponent(allocator, raw_val);
        } else if (std.mem.eql(u8, key, "state") and state == null) {
            state = try decodeUrlComponent(allocator, raw_val);
        } else if (std.mem.eql(u8, key, "error") and err_code == null) {
            err_code = try decodeUrlComponent(allocator, raw_val);
        }
    }

    if (err_code != null) return error.AuthorizationDenied;

    const found_code = code orelse return error.CallbackFailed;
    if (found_code.len == 0) return error.CallbackFailed;

    if (state) |found_state| {
        if (found_state.len > 0 and !std.mem.eql(u8, found_state, expected_state)) {
            return error.StateMismatch;
        }
    }

    code = null;
    return found_code;
}

pub fn extractJwtClaims(allocator: std.mem.Allocator, jwt: []const u8) error{OutOfMemory}!JwtClaims {
    var parts = std.mem.splitScalar(u8, jwt, '.');
    _ = parts.next() orelse return .{};
    const payload_b64 = parts.next() orelse return .{};
    if (payload_b64.len == 0) return .{};

    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return .{};
    const decoded = try allocator.alloc(u8, decoded_len);
    defer allocator.free(decoded);
    std.base64.url_safe_no_pad.Decoder.decode(decoded, payload_b64) catch return .{};

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, decoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer parsed.deinit();

    if (parsed.value != .object) return .{};
    const root = parsed.value.object;

    var claims = JwtClaims{};
    errdefer claims.deinit(allocator);

    if (root.get("https://api.openai.com/auth")) |auth_val| {
        if (auth_val == .object) {
            if (auth_val.object.get("chatgpt_account_id")) |id_val| {
                if (id_val == .string and id_val.string.len > 0) {
                    claims.account_id = try allocator.dupe(u8, id_val.string);
                }
            }
        }
    }

    if (root.get("email")) |email_val| {
        if (email_val == .string and email_val.string.len > 0) {
            claims.email = try allocator.dupe(u8, email_val.string);
        }
    } else if (root.get("https://api.openai.com/profile")) |profile_val| {
        if (profile_val == .object) {
            if (profile_val.object.get("email")) |email_val| {
                if (email_val == .string and email_val.string.len > 0) {
                    claims.email = try allocator.dupe(u8, email_val.string);
                }
            }
        }
    }

    return claims;
}

pub fn resolveAuthPath(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) error{ MissingHomeDir, OutOfMemory }![]u8 {
    if (environ_map.get("SIMPLEX_AUTH_PATH")) |override| {
        if (override.len > 0) return allocator.dupe(u8, override);
    }
    const home = environ_map.get("HOME") orelse return error.MissingHomeDir;
    const trimmed = std.mem.trimEnd(u8, home, "/");
    return std.fmt.allocPrint(allocator, "{s}/.simplex/auth.json", .{trimmed});
}

const StoredAuthFile = struct {
    provider: []const u8 = "chatgpt",
    access_token: []const u8,
    refresh_token: []const u8,
    expires_at_ms: i64,
    account_id: ?[]const u8 = null,
    email: ?[]const u8 = null,
};

pub fn saveCredentials(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    creds: Credentials,
) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
    }

    const payload = try std.json.Stringify.valueAlloc(allocator, StoredAuthFile{
        .access_token = creds.access_token,
        .refresh_token = creds.refresh_token,
        .expires_at_ms = creds.expires_at_ms,
        .account_id = creds.account_id,
        .email = creds.email,
    }, .{ .whitespace = .indent_2 });
    defer allocator.free(payload);

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{
        .truncate = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);

    file.setPermissions(io, .fromMode(0o600)) catch {};
    var write_buf: [4096]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    try writer.interface.writeAll(payload);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}

pub fn loadCredentials(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !?Credentials {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var content: std.Io.Writer.Allocating = .init(allocator);
    defer content.deinit();
    _ = try reader.interface.streamRemaining(&content.writer);

    const parsed = std.json.parseFromSlice(StoredAuthFile, allocator, content.written(), .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    if (parsed.value.access_token.len == 0 or parsed.value.refresh_token.len == 0) return null;

    const access_token = try allocator.dupe(u8, parsed.value.access_token);
    errdefer allocator.free(access_token);
    const refresh_token = try allocator.dupe(u8, parsed.value.refresh_token);
    errdefer allocator.free(refresh_token);
    const account_id = if (parsed.value.account_id) |id| try allocator.dupe(u8, id) else null;
    errdefer if (account_id) |id| allocator.free(id);
    const email = if (parsed.value.email) |e| try allocator.dupe(u8, e) else null;

    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = parsed.value.expires_at_ms,
        .account_id = account_id,
        .email = email,
    };
}

pub fn deleteCredentials(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.deleteFileAbsolute(io, path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

const WireTokenResponse = struct {
    access_token: ?[]const u8 = null,
    refresh_token: ?[]const u8 = null,
    id_token: ?[]const u8 = null,
    expires_in: ?i64 = null,
};

pub fn exchangeAuthorizationCode(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: OAuthConfig,
    code: []const u8,
    verifier: []const u8,
) OAuthError!Credentials {
    var form: std.ArrayList(u8) = .empty;
    defer form.deinit(allocator);

    try form.appendSlice(allocator, "grant_type=authorization_code&client_id=");
    try appendUrlEncoded(allocator, &form, config.client_id);
    try form.appendSlice(allocator, "&code=");
    try appendUrlEncoded(allocator, &form, code);
    try form.appendSlice(allocator, "&code_verifier=");
    try appendUrlEncoded(allocator, &form, verifier);
    try form.appendSlice(allocator, "&redirect_uri=");
    try appendUrlEncoded(allocator, &form, config.redirect_uri);

    return postTokenRequest(allocator, io, config.token_url, form.items, null);
}

pub fn refreshCredentials(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: OAuthConfig,
    existing: Credentials,
) OAuthError!Credentials {
    var form: std.ArrayList(u8) = .empty;
    defer form.deinit(allocator);

    try form.appendSlice(allocator, "grant_type=refresh_token&client_id=");
    try appendUrlEncoded(allocator, &form, config.client_id);
    try form.appendSlice(allocator, "&refresh_token=");
    try appendUrlEncoded(allocator, &form, existing.refresh_token);

    return postTokenRequest(allocator, io, config.token_url, form.items, existing);
}

fn postTokenRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    token_url: []const u8,
    form_body: []const u8,
    fallback: ?Credentials,
) OAuthError!Credentials {
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    var response_body: std.Io.Writer.Allocating = .init(allocator);
    defer response_body.deinit();

    const fetch_result = client.fetch(.{
        .location = .{ .url = token_url },
        .method = .POST,
        .payload = form_body,
        .headers = .{
            .content_type = .{ .override = "application/x-www-form-urlencoded" },
        },
        .response_writer = &response_body.writer,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TokenExchangeFailed,
    };

    if (fetch_result.status == .unauthorized or fetch_result.status == .forbidden) {
        return error.Unauthorized;
    }
    const status_code: u16 = @backingInt(fetch_result.status);
    if (status_code < 200 or status_code >= 300) {
        return error.TokenExchangeFailed;
    }

    return parseTokenResponse(allocator, io, response_body.written(), fallback);
}

pub fn parseTokenResponse(
    allocator: std.mem.Allocator,
    io: std.Io,
    body: []const u8,
    fallback: ?Credentials,
) OAuthError!Credentials {
    const parsed = std.json.parseFromSlice(WireTokenResponse, allocator, body, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidTokenResponse,
    };
    defer parsed.deinit();

    const raw_access = parsed.value.access_token orelse return error.InvalidTokenResponse;
    if (raw_access.len == 0) return error.InvalidTokenResponse;

    const raw_refresh = parsed.value.refresh_token orelse if (fallback) |prev| prev.refresh_token else return error.InvalidTokenResponse;
    if (raw_refresh.len == 0) return error.InvalidTokenResponse;

    const expires_in_sec: i64 = parsed.value.expires_in orelse 3600;
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const expires_at_ms = now_ms + expires_in_sec * 1000;

    var claims = try extractJwtClaims(allocator, raw_access);
    defer claims.deinit(allocator);

    if (parsed.value.id_token) |id_token| {
        const id_claims = try extractJwtClaims(allocator, id_token);
        defer id_claims.deinit(allocator);
        if (claims.account_id == null) {
            if (id_claims.account_id) |id| claims.account_id = try allocator.dupe(u8, id);
        }
        if (claims.email == null) {
            if (id_claims.email) |email| claims.email = try allocator.dupe(u8, email);
        }
    }

    const access_token = try allocator.dupe(u8, raw_access);
    errdefer allocator.free(access_token);
    const refresh_token = try allocator.dupe(u8, raw_refresh);
    errdefer allocator.free(refresh_token);

    const account_id = if (claims.account_id) |id|
        try allocator.dupe(u8, id)
    else if (fallback) |prev|
        if (prev.account_id) |id| try allocator.dupe(u8, id) else null
    else
        null;
    errdefer if (account_id) |id| allocator.free(id);

    const email = if (claims.email) |e|
        try allocator.dupe(u8, e)
    else if (fallback) |prev|
        if (prev.email) |e| try allocator.dupe(u8, e) else null
    else
        null;

    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
        .email = email,
    };
}

pub fn loginInteractive(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: OAuthConfig,
    auth_path: []const u8,
    launch_browser: bool,
) !Credentials {
    const pkce = generatePkce(io);
    const auth_url = try buildAuthorizeUrl(allocator, config, &pkce.challenge, &pkce.state);
    defer allocator.free(auth_url);

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", config.callback_port);
    var maybe_server: ?std.Io.net.Server = address.listen(io, .{ .reuse_address = true }) catch null;
    defer if (maybe_server) |*server| server.deinit(io);

    try writeStdout(io, "Open this URL in your browser to sign in to ChatGPT:\n");
    try writeStdout(io, auth_url);
    if (maybe_server != null) {
        try writeStdout(io, "\nWaiting for OAuth callback (or paste the redirect URL here and press Enter)...\n");
    } else {
        try writeStdout(io, "\nLocal callback port unavailable. Paste the redirect URL (or code) here and press Enter:\n");
    }

    if (launch_browser) {
        tryOpenBrowser(io, auth_url);
    }

    const server_ptr: ?*std.Io.net.Server = if (maybe_server != null) &maybe_server.? else null;
    const code = try waitForCallbackCode(allocator, io, server_ptr, std.posix.STDIN_FILENO, &pkce.state);
    defer allocator.free(code);

    const creds = try exchangeAuthorizationCode(allocator, io, config, code, &pkce.verifier);
    errdefer creds.deinit(allocator);

    try saveCredentials(allocator, io, auth_path, creds);
    return creds;
}

fn waitForCallbackCode(
    allocator: std.mem.Allocator,
    io: std.Io,
    maybe_server: ?*std.Io.net.Server,
    stdin_fd: std.posix.fd_t,
    expected_state: []const u8,
) ![]u8 {
    var stdin_open = stdin_fd >= 0;
    var stdin_buf: std.ArrayList(u8) = .empty;
    defer stdin_buf.deinit(allocator);

    while (true) {
        var poll_fds: [2]std.posix.pollfd = undefined;
        var poll_len: usize = 0;
        var server_slot: ?usize = null;
        var stdin_slot: ?usize = null;

        if (maybe_server) |server| {
            server_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = server.socket.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }
        if (stdin_open) {
            stdin_slot = poll_len;
            poll_fds[poll_len] = .{
                .fd = stdin_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            poll_len += 1;
        }

        if (poll_len == 0) return error.CallbackFailed;

        const ready = std.posix.poll(poll_fds[0..poll_len], -1) catch return error.CallbackFailed;
        if (ready == 0) continue;

        if (server_slot) |slot| {
            if ((poll_fds[slot].revents & std.posix.POLL.IN) != 0) {
                if (try acceptSingleCallback(allocator, io, maybe_server.?, expected_state)) |code| {
                    return code;
                }
            }
        }

        if (stdin_slot) |slot| {
            const revents = poll_fds[slot].revents;
            if ((revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                var chunk: [1024]u8 = undefined;
                const count = std.posix.read(stdin_fd, &chunk) catch 0;
                if (count == 0) {
                    stdin_open = false;
                    if (stdin_buf.items.len > 0) {
                        if (try consumePastedLine(allocator, io, stdin_buf.items, expected_state)) |code| {
                            return code;
                        }
                        stdin_buf.clearRetainingCapacity();
                    }
                } else {
                    try stdin_buf.appendSlice(allocator, chunk[0..count]);
                    while (std.mem.indexOfScalar(u8, stdin_buf.items, '\n')) |nl| {
                        const line = try allocator.dupe(u8, stdin_buf.items[0..nl]);
                        defer allocator.free(line);

                        const remaining = stdin_buf.items.len - (nl + 1);
                        if (remaining > 0) {
                            std.mem.copyForwards(u8, stdin_buf.items[0..remaining], stdin_buf.items[nl + 1 ..]);
                        }
                        stdin_buf.items.len = remaining;

                        if (try consumePastedLine(allocator, io, line, expected_state)) |code| {
                            return code;
                        }
                    }
                }
            }
        }
    }
}

fn consumePastedLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    line: []const u8,
    expected_state: []const u8,
) !?[]u8 {
    return parsePastedCallback(allocator, line, expected_state) catch |err| switch (err) {
        error.CallbackFailed => {
            try writeStdout(io, "Could not parse callback URL or code. Paste the full redirect URL and press Enter:\n");
            return null;
        },
        error.StateMismatch => {
            try writeStdout(io, "OAuth state mismatch. Paste the redirect URL from this login session:\n");
            return null;
        },
        else => return err,
    };
}

fn acceptSingleCallback(
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *std.Io.net.Server,
    expected_state: []const u8,
) !?[]u8 {
    const stream = try server.accept(io);
    defer stream.close(io);

    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var net_reader = stream.reader(io, &read_buf);
    var net_writer = stream.writer(io, &write_buf);
    var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);

    var request = http_server.receiveHead() catch return null;
    const parsed = try parseCallbackTarget(allocator, request.head.target);
    defer parsed.deinit(allocator);

    switch (parsed) {
        .ignored => {
            request.respond("Not found\n", .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            }) catch {};
            return null;
        },
        .invalid => {
            request.respond(errorHtml("Missing OAuth authorization code."), .{
                .status = .bad_request,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
            }) catch {};
            return error.CallbackFailed;
        },
        .denied => {
            request.respond(errorHtml("Sign-in was cancelled or denied."), .{
                .status = .bad_request,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
            }) catch {};
            return error.AuthorizationDenied;
        },
        .authorized => |auth| {
            if (!std.mem.eql(u8, auth.state, expected_state)) {
                request.respond(errorHtml("OAuth state mismatch. Please retry login."), .{
                    .status = .bad_request,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
                }) catch {};
                return error.StateMismatch;
            }
            request.respond(successHtml(), .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
            }) catch {};
            return try allocator.dupe(u8, auth.code);
        },
    }
}

fn successHtml() []const u8 {
    return "<!doctype html><html><body style=\"font-family:system-ui;padding:2rem\">" ++
        "<h2>Signed in to Simplex</h2><p>You can close this tab and return to your terminal.</p>" ++
        "</body></html>";
}

fn errorHtml(comptime message: []const u8) []const u8 {
    return "<!doctype html><html><body style=\"font-family:system-ui;padding:2rem\">" ++
        "<h2>Sign-in failed</h2><p>" ++ message ++ "</p></body></html>";
}

fn tryOpenBrowser(io: std.Io, url: []const u8) void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .linux => &.{ "xdg-open", url },
        else => return,
    };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

fn writeStdout(io: std.Io, text: []const u8) !void {
    const stdout = std.Io.File.stdout();
    var buf: [1024]u8 = undefined;
    var writer = stdout.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

pub fn appendUrlEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) error{OutOfMemory}!void {
    const hex = "0123456789ABCDEF";
    for (input) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try out.append(allocator, byte);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0F] });
        }
    }
}

fn decodeUrlComponent(allocator: std.mem.Allocator, input: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        if (input[index] == '+') {
            try out.append(allocator, ' ');
        } else if (input[index] == '%' and index + 2 < input.len) {
            const hi = hexDigit(input[index + 1]);
            const lo = hexDigit(input[index + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                index += 2;
                continue;
            }
            try out.append(allocator, input[index]);
        } else {
            try out.append(allocator, input[index]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexDigit(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

test "computes RFC 7636 PKCE S256 challenge and builds encoded ChatGPT authorize url" {
    const allocator = std.testing.allocator;
    const challenge = computeChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &challenge);

    const url = try buildAuthorizeUrl(allocator, .{}, &challenge, "state-123");
    defer allocator.free(url);

    try std.testing.expect(std.mem.startsWith(u8, url, "https://auth.openai.com/oauth/authorize?"));
    try std.testing.expect(std.mem.indexOf(u8, url, "client_id=app_EMoamEEZ73f0CkXaXp7hrann") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "scope=openid%20profile%20email%20offline_access") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "state=state-123") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "codex_cli_simplified_flow=true") != null);
}

test "parses OAuth callback query parameters, denies errors, and ignores unrelated paths" {
    const allocator = std.testing.allocator;

    const ignored = try parseCallbackTarget(allocator, "/favicon.ico");
    defer ignored.deinit(allocator);
    try std.testing.expect(ignored == .ignored);

    const ok = try parseCallbackTarget(allocator, "/auth/callback?code=abc%2F123&state=st%2B1");
    defer ok.deinit(allocator);
    try std.testing.expectEqualStrings("abc/123", ok.authorized.code);
    try std.testing.expectEqualStrings("st+1", ok.authorized.state);

    const denied = try parseCallbackTarget(allocator, "/auth/callback?error=access_denied&state=st1");
    defer denied.deinit(allocator);
    try std.testing.expectEqualStrings("access_denied", denied.denied);

    const invalid = try parseCallbackTarget(allocator, "/auth/callback?state=only");
    defer invalid.deinit(allocator);
    try std.testing.expect(invalid == .invalid);
}

test "parses pasted redirect URL, query string, code#state, and bare code while rejecting mismatched state" {
    const allocator = std.testing.allocator;

    const full_url = (try parsePastedCallback(
        allocator,
        "  \"http://localhost:1455/auth/callback?code=abc%2F1&state=expected_st#done\" \n",
        "expected_st",
    )).?;
    defer allocator.free(full_url);
    try std.testing.expectEqualStrings("abc/1", full_url);

    const query_only = (try parsePastedCallback(allocator, "code=q_code&state=expected_st", "expected_st")).?;
    defer allocator.free(query_only);
    try std.testing.expectEqualStrings("q_code", query_only);

    const hash_pair = (try parsePastedCallback(allocator, "hash_code#expected_st", "expected_st")).?;
    defer allocator.free(hash_pair);
    try std.testing.expectEqualStrings("hash_code", hash_pair);

    const bare = (try parsePastedCallback(allocator, "bare_code_123", "expected_st")).?;
    defer allocator.free(bare);
    try std.testing.expectEqualStrings("bare_code_123", bare);

    try std.testing.expect((try parsePastedCallback(allocator, "   \r\n", "expected_st")) == null);
    try std.testing.expectError(
        error.StateMismatch,
        parsePastedCallback(allocator, "http://localhost:1455/auth/callback?code=ok&state=wrong", "expected_st"),
    );
    try std.testing.expectError(
        error.AuthorizationDenied,
        parsePastedCallback(allocator, "http://localhost:1455/auth/callback?error=access_denied&state=expected_st", "expected_st"),
    );
    try std.testing.expectError(
        error.CallbackFailed,
        parsePastedCallback(allocator, "https://example.com/no-code", "expected_st"),
    );
}

test "extracts chatgpt_account_id and email from JWT payload claims" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"email":"dev@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct_abc123"}}
    ;
    var encoded_buf: [256]u8 = undefined;
    const encoded_payload = std.base64.url_safe_no_pad.Encoder.encode(&encoded_buf, payload);
    const jwt = try std.fmt.allocPrint(allocator, "eyJhbGciOiJSUzI1NiJ9.{s}.sig", .{encoded_payload});
    defer allocator.free(jwt);

    const claims = try extractJwtClaims(allocator, jwt);
    defer claims.deinit(allocator);

    try std.testing.expectEqualStrings("acct_abc123", claims.account_id.?);
    try std.testing.expectEqualStrings("dev@example.com", claims.email.?);
}

test "persists and reloads OAuth credentials with 0600 permissions and supports deletion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const auth_path = try std.fmt.allocPrint(allocator, "{s}/nested/auth.json", .{path_buf[0..dir_len]});
    defer allocator.free(auth_path);

    const saved = Credentials{
        .access_token = try allocator.dupe(u8, "access-tok"),
        .refresh_token = try allocator.dupe(u8, "refresh-tok"),
        .expires_at_ms = 1_900_000_000_000,
        .account_id = try allocator.dupe(u8, "acct_42"),
        .email = try allocator.dupe(u8, "user@example.com"),
    };
    defer saved.deinit(allocator);

    try saveCredentials(allocator, io, auth_path, saved);

    const loaded = (try loadCredentials(allocator, io, auth_path)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(allocator);

    try std.testing.expectEqualStrings("access-tok", loaded.access_token);
    try std.testing.expectEqualStrings("refresh-tok", loaded.refresh_token);
    try std.testing.expectEqual(@as(i64, 1_900_000_000_000), loaded.expires_at_ms);
    try std.testing.expectEqualStrings("acct_42", loaded.account_id.?);
    try std.testing.expectEqualStrings("user@example.com", loaded.email.?);

    try std.testing.expect(try deleteCredentials(io, auth_path));
    try std.testing.expect((try loadCredentials(allocator, io, auth_path)) == null);
    try std.testing.expect(!try deleteCredentials(io, auth_path));
}

test "exchanges authorization code and refreshes tokens against local OAuth server" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const StubTokenServer = struct {
        server: std.Io.net.Server,
        io: std.Io,
        body_1: [512]u8 = undefined,
        body_1_len: usize = 0,
        body_2: [512]u8 = undefined,
        body_2_len: usize = 0,
        response_1: []const u8,
        response_2: []const u8,

        fn serveTwo(self: *@This()) void {
            self.serveOne(&self.body_1, &self.body_1_len, self.response_1);
            self.serveOne(&self.body_2, &self.body_2_len, self.response_2);
        }

        fn serveOne(self: *@This(), dest: *[512]u8, dest_len: *usize, reply: []const u8) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);

            var read_buf: [4096]u8 = undefined;
            var write_buf: [4096]u8 = undefined;
            var net_reader = stream.reader(self.io, &read_buf);
            var net_writer = stream.writer(self.io, &write_buf);
            var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);

            var req = http_server.receiveHead() catch return;
            var body_buf: [1024]u8 = undefined;
            const body_reader = req.readerExpectNone(&body_buf);
            var body_out: std.Io.Writer = .fixed(dest);
            dest_len.* = body_reader.streamRemaining(&body_out) catch 0;

            req.respond(reply, .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }) catch {};
        }
    };

    const jwt_payload = "{\"email\":\"alice@example.com\",\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_99\"}}";
    var jwt_b64_buf: [256]u8 = undefined;
    const jwt_b64 = std.base64.url_safe_no_pad.Encoder.encode(&jwt_b64_buf, jwt_payload);
    const response_1 = try std.fmt.allocPrint(
        allocator,
        "{{\"access_token\":\"hdr.{s}.sig\",\"refresh_token\":\"rt_1\",\"expires_in\":3600}}",
        .{jwt_b64},
    );
    defer allocator.free(response_1);
    const response_2 = "{\"access_token\":\"new_access\",\"expires_in\":7200}";

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var stub = StubTokenServer{
        .server = try addr.listen(io, .{ .reuse_address = true }),
        .io = io,
        .response_1 = response_1,
        .response_2 = response_2,
    };
    defer stub.server.deinit(io);

    const thread = try std.Thread.spawn(.{}, StubTokenServer.serveTwo, .{&stub});

    var url_buf: [64]u8 = undefined;
    const token_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/oauth/token", .{stub.server.socket.address.getPort()});
    const config = OAuthConfig{ .token_url = token_url };

    const creds = try exchangeAuthorizationCode(allocator, io, config, "auth_code_1", "verifier_xyz");
    defer creds.deinit(allocator);
    try std.testing.expectEqualStrings("rt_1", creds.refresh_token);
    try std.testing.expectEqualStrings("acct_99", creds.account_id.?);
    try std.testing.expectEqualStrings("alice@example.com", creds.email.?);

    const refreshed = try refreshCredentials(allocator, io, config, creds);
    defer refreshed.deinit(allocator);
    thread.join();

    try std.testing.expectEqualStrings("new_access", refreshed.access_token);
    try std.testing.expectEqualStrings("rt_1", refreshed.refresh_token);
    try std.testing.expectEqualStrings("acct_99", refreshed.account_id.?);
    try std.testing.expect(std.mem.indexOf(u8, stub.body_1[0..stub.body_1_len], "grant_type=authorization_code") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.body_1[0..stub.body_1_len], "code_verifier=verifier_xyz") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.body_2[0..stub.body_2_len], "grant_type=refresh_token") != null);
}
