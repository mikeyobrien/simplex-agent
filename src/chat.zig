const std = @import("std");
const app_mod = @import("app.zig");
const block_stream = @import("block_stream.zig");
const codeshape_mod = @import("codeshape.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const App = app_mod.App;
const ChatProvider = provider_mod.ChatProvider;
const ChatResponse = provider_mod.ChatResponse;
const Message = provider_mod.Message;
const Role = provider_mod.Role;
const WakePipe = wake_pipe_mod.WakePipe;

const OwnedMessage = struct {
    role: Role,
    content: []u8,
};

fn freeOwnedMessages(allocator: std.mem.Allocator, messages: []OwnedMessage) void {
    for (messages) |message| {
        allocator.free(message.content);
    }
    allocator.free(messages);
}

fn toWireMessages(allocator: std.mem.Allocator, owned: []const OwnedMessage) error{OutOfMemory}![]Message {
    const slice = try allocator.alloc(Message, owned.len);
    for (owned, 0..) |item, index| {
        slice[index] = .{
            .role = item.role,
            .content = item.content,
        };
    }
    return slice;
}

pub const Session = struct {
    allocator: std.mem.Allocator,
    history: std.ArrayList(OwnedMessage) = .empty,
    streaming_entry_index: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Session) void {
        for (self.history.items) |message| {
            self.allocator.free(message.content);
        }
        self.history.deinit(self.allocator);
    }

    pub fn beginTurn(self: *Session, app: *App) error{OutOfMemory}!bool {
        self.streaming_entry_index = null;
        const pending_notes = app.pendingAnnotationCount();
        if (pending_notes > 0) {
            const summary = try self.allocator.dupe(u8, std.mem.trim(u8, app.pendingText(), " \t\r\n"));
            defer self.allocator.free(summary);

            const review = (try app.takePendingReview(self.allocator)) orelse return false;
            defer self.allocator.free(review);

            try self.appendHistory(.user, review);
            if (summary.len > 0) {
                try app.appendEntry(.user_prose, summary);
            } else {
                var label_buf: [32]u8 = undefined;
                const noun = if (pending_notes == 1) "note" else "notes";
                const label = std.fmt.bufPrint(&label_buf, "Sent {d} {s}", .{ pending_notes, noun }) catch "Sent notes";
                try app.appendEntry(.user_prose, label);
            }
            app.setBusy(true);
            return true;
        }

        const text = app.pendingText();
        if (text.len == 0) return false;

        try self.appendHistory(.user, text);
        try app.send();
        app.setBusy(true);
        return true;
    }

    pub fn finishTurn(self: *Session, io: std.Io, app: *App, provider: ChatProvider) error{OutOfMemory}!void {
        const messages = try toWireMessages(self.allocator, self.history.items);
        defer self.allocator.free(messages);

        const result = provider.complete(self.allocator, io, .{ .messages = messages });
        try self.applyResult(app, result);
    }

    pub fn applyStreamingPrefix(self: *Session, app: *App, text: []const u8) error{OutOfMemory}!void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        self.streaming_entry_index = try app.upsertStreamingAssistant(self.streaming_entry_index, trimmed);
    }

    pub fn applyResult(
        self: *Session,
        app: *App,
        result: ChatProvider.Error!ChatResponse,
    ) error{OutOfMemory}!void {
        defer app.setBusy(false);
        const stream_index = self.streaming_entry_index;
        self.streaming_entry_index = null;

        const response = result catch |err| {
            self.popLastMessage();
            try app.appendEntry(.literal, formatProviderError(err));
            return;
        };
        defer response.deinit(self.allocator);

        try self.appendHistory(.assistant, response.text);
        if (stream_index) |index| {
            try app.setEntryText(index, response.text);
        } else {
            try app.appendEntry(.assistant_prose, response.text);
        }
    }

    pub fn cancelPendingTurn(self: *Session, app: *App) error{OutOfMemory}!void {
        self.streaming_entry_index = null;
        self.popLastMessage();
        app.setBusy(false);
        try app.appendEntry(.literal, "[cancelled]");
    }

    pub fn snapshotHistory(self: *const Session, allocator: std.mem.Allocator) error{OutOfMemory}![]OwnedMessage {
        const copies = try allocator.alloc(OwnedMessage, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copies[0..copied]) |message| allocator.free(message.content);
            allocator.free(copies);
        }

        for (self.history.items, 0..) |item, index| {
            copies[index] = .{
                .role = item.role,
                .content = try allocator.dupe(u8, item.content),
            };
            copied += 1;
        }
        return copies;
    }

    fn appendHistory(self: *Session, role: Role, content: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned);
        try self.history.append(self.allocator, .{
            .role = role,
            .content = owned,
        });
    }

    fn popLastMessage(self: *Session) void {
        if (self.history.pop()) |removed| {
            self.allocator.free(removed.content);
        }
    }
};

const ActiveTurn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: ChatProvider,
    messages: []OwnedMessage,
    notify_write_fd: std.posix.fd_t,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    stream_buffer: std.ArrayList(u8) = .empty,
    committed_len: usize = 0,
    published_len: usize = 0,
    result: ?(ChatProvider.Error!ChatResponse) = null,
    thread: std.Thread = undefined,

    fn onStreamDelta(ctx: *anyopaque, chunk: []const u8) bool {
        const self: *ActiveTurn = @ptrCast(@alignCast(ctx));
        if (self.cancelled.load(.acquire)) return false;

        var should_notify = false;
        self.mutex.lockUncancelable(self.io);
        {
            defer self.mutex.unlock(self.io);
            self.stream_buffer.appendSlice(self.allocator, chunk) catch return false;
            const next_committed = block_stream.completedPrefixLen(self.stream_buffer.items);
            if (next_committed > self.committed_len) {
                self.committed_len = next_committed;
                should_notify = true;
            }
        }
        if (should_notify) {
            WakePipe.notifyFd(self.notify_write_fd);
        }
        return !self.cancelled.load(.acquire);
    }

    fn takeNewCommittedPrefix(self: *ActiveTurn, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.committed_len <= self.published_len) return null;
        const copy = try allocator.dupe(u8, self.stream_buffer.items[0..self.committed_len]);
        self.published_len = self.committed_len;
        return copy;
    }

    fn run(self: *ActiveTurn) void {
        defer {
            self.completed.store(true, .release);
            WakePipe.notifyFd(self.notify_write_fd);
        }

        const wire = toWireMessages(self.allocator, self.messages) catch {
            self.result = error.OutOfMemory;
            return;
        };
        defer self.allocator.free(wire);

        self.result = self.provider.complete(self.allocator, self.io, .{
            .messages = wire,
            .stream_sink = .{
                .ctx = self,
                .onDelta = ActiveTurn.onStreamDelta,
            },
        });
    }

    fn deinit(self: *ActiveTurn) void {
        if (self.result) |res| {
            if (res) |response| {
                response.deinit(self.allocator);
            } else |_| {}
            self.result = null;
        }
        self.stream_buffer.deinit(self.allocator);
        freeOwnedMessages(self.allocator, self.messages);
        self.allocator.destroy(self);
    }
};

pub const TurnWorker = struct {
    allocator: std.mem.Allocator,
    wake_pipe: WakePipe = .{},
    active: ?*ActiveTurn = null,
    retired: std.ArrayList(*ActiveTurn) = .empty,

    pub fn init(allocator: std.mem.Allocator) TurnWorker {
        return .{
            .allocator = allocator,
            .wake_pipe = WakePipe.init(),
        };
    }

    pub fn deinit(self: *TurnWorker) void {
        if (self.active) |turn| {
            turn.cancelled.store(true, .release);
            turn.thread.join();
            turn.deinit();
            self.active = null;
        }
        for (self.retired.items) |turn| {
            turn.cancelled.store(true, .release);
            turn.thread.join();
            turn.deinit();
        }
        self.retired.deinit(self.allocator);
        self.wake_pipe.deinit();
    }

    pub fn wakeFd(self: *const TurnWorker) ?std.posix.fd_t {
        return self.wake_pipe.readFd();
    }

    pub fn isBusy(self: *const TurnWorker) bool {
        return self.active != null;
    }

    pub fn hasInFlightThreads(self: *TurnWorker) bool {
        self.reapRetired();
        return self.active != null or self.retired.items.len > 0;
    }

    pub fn start(
        self: *TurnWorker,
        io: std.Io,
        session: *Session,
        app: *App,
        provider: ChatProvider,
    ) !bool {
        if (self.active != null) return false;
        if (!try session.beginTurn(app)) return false;

        const snapshot = try session.snapshotHistory(self.allocator);
        errdefer freeOwnedMessages(self.allocator, snapshot);

        const turn = try self.allocator.create(ActiveTurn);
        errdefer self.allocator.destroy(turn);

        turn.* = .{
            .allocator = self.allocator,
            .io = io,
            .provider = provider,
            .messages = snapshot,
            .notify_write_fd = self.wake_pipe.write_fd,
        };

        turn.thread = try std.Thread.spawn(.{}, ActiveTurn.run, .{turn});
        self.active = turn;
        return true;
    }

    pub fn cancel(self: *TurnWorker, session: *Session, app: *App) error{OutOfMemory}!bool {
        const turn = self.active orelse return false;
        turn.cancelled.store(true, .release);
        try self.retired.append(self.allocator, turn);
        self.active = null;
        try session.cancelPendingTurn(app);
        return true;
    }

    pub fn pollCompletion(self: *TurnWorker, session: *Session, app: *App) error{OutOfMemory}!bool {
        self.wake_pipe.drain();
        self.reapRetired();

        const turn = self.active orelse return false;
        var changed = false;

        if (try turn.takeNewCommittedPrefix(self.allocator)) |prefix| {
            defer self.allocator.free(prefix);
            try session.applyStreamingPrefix(app, prefix);
            changed = true;
        }

        if (!turn.completed.load(.acquire)) return changed;

        turn.thread.join();
        self.active = null;

        const result = turn.result orelse error.InvalidResponse;
        turn.result = null;
        defer turn.deinit();

        try session.applyResult(app, result);
        return true;
    }

    fn reapRetired(self: *TurnWorker) void {
        var index: usize = 0;
        while (index < self.retired.items.len) {
            const turn = self.retired.items[index];
            if (turn.completed.load(.acquire)) {
                turn.thread.join();
                turn.deinit();
                _ = self.retired.swapRemove(index);
            } else {
                index += 1;
            }
        }
    }
};

fn formatProviderError(err: ChatProvider.Error) []const u8 {
    return switch (err) {
        error.Unavailable => "[error: provider unavailable]",
        error.Unauthorized => "[error: unauthorized]",
        error.RateLimited => "[error: rate limited]",
        error.InvalidResponse => "[error: invalid response]",
        error.Cancelled => "[error: cancelled]",
        error.OutOfMemory => "[error: out of memory]",
    };
}

fn typeText(app: *App, text: []const u8) void {
    for (text) |byte| app.addPendingByte(byte);
}

test "shapes explanatory prose and keeps fenced bash answer verbatim in the terminal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const reply =
        \\The agent records the command before it starts the shell because replay needs the original decision.
        \\
        \\```bash
        \\    echo hello
        \\```
    ;
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = reply },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var screen = screen_mod.Screen.init(allocator);
    defer screen.deinit();

    typeText(&app, "explain and show bash");
    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    const frame = try screen.renderFrame(&app, .{ .rows = 14, .cols = 80 });
    const plain_frame = try codeshape_mod.stripAnsi(allocator, frame);
    defer allocator.free(plain_frame);

    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "The agent records the command") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "│ before it starts the shell") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_frame, "│ │ because replay needs the original decision.") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, codeshape_mod.palette.keyword ++ "before") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, codeshape_mod.palette.keyword ++ "because") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "```bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "    echo hello") != null);
    try std.testing.expectEqualStrings(reply, app.entryText(1));
}

test "sends prior user and assistant turns on subsequent messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = "first reply" },
        .{ .reply = "second reply" },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    typeText(&app, "first question");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    typeText(&app, "follow up");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expectEqual(Role.user, second_call[0].role);
    try std.testing.expectEqualStrings("first question", second_call[0].content);
    try std.testing.expectEqual(Role.assistant, second_call[1].role);
    try std.testing.expectEqualStrings("first reply", second_call[1].content);
    try std.testing.expectEqual(Role.user, second_call[2].role);
    try std.testing.expectEqualStrings("follow up", second_call[2].content);
}

test "shows an error line and drops the failed turn so retry sends clean history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .err = error.Unavailable },
        .{ .reply = "back online" },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    typeText(&app, "attempt one");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());
    try std.testing.expectEqualStrings("[error: provider unavailable]", app.entryText(app.entryCount() - 1));

    typeText(&app, "attempt two");
    _ = try session.beginTurn(&app);
    try session.finishTurn(io, &app, fake.chatProvider());

    const retry_messages = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 1), retry_messages.len);
    try std.testing.expectEqualStrings("attempt two", retry_messages[0].content);
    try std.testing.expectEqualStrings("back online", app.entryText(app.entryCount() - 1));
}

const GatedChatProvider = struct {
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reply: []const u8,

    fn chatProvider(self: *GatedChatProvider) ChatProvider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete = completeErased,
            },
        };
    }

    fn completeErased(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        request: provider_mod.ChatRequest,
    ) ChatProvider.Error!ChatResponse {
        _ = io;
        _ = request;
        const self: *GatedChatProvider = @ptrCast(@alignCast(ptr));
        self.started.store(true, .release);
        while (!self.release.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        return .{
            .model = try allocator.dupe(u8, "inkling-2-mini"),
            .text = try allocator.dupe(u8, self.reply),
        };
    }
};

test "interrupted delayed reply leaves no partial answer on screen" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var gated = GatedChatProvider{ .reply = "late answer that must not appear" };
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "slow question");
    try std.testing.expect(try worker.start(io, &session, &app, gated.chatProvider()));

    while (!gated.started.load(.acquire)) {
        std.Thread.yield() catch {};
    }

    try std.testing.expect(worker.isBusy());
    try std.testing.expectEqual(@as(usize, 1), app.entryCount());

    try std.testing.expect(try worker.cancel(&session, &app));
    try std.testing.expect(!worker.isBusy());
    try std.testing.expectEqualStrings("[cancelled]", app.entryText(app.entryCount() - 1));

    gated.release.store(true, .release);

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&poll_fds, 1000);
    try std.testing.expect(!try worker.pollCompletion(&session, &app));

    for (0..app.entryCount()) |index| {
        try std.testing.expect(std.mem.indexOf(u8, app.entryText(index), "late answer") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), session.history.items.len);
}

test "sends batched margin annotations as one model review turn and keeps notes in the margin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const first_reply = "The agent records the command before it starts the shell because replay needs the original decision.";
    const steps = [_]provider_mod.ScriptedChatProvider.Step{
        .{ .reply = first_reply },
        .{ .reply = "Updated to surface fsync errors cleanly." },
    };
    var fake = provider_mod.ScriptedChatProvider.init(allocator, "inkling-2-mini", &steps);
    defer fake.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();

    const window = app_mod.Window{ .rows = 14, .cols = 100 };

    typeText(&app, "explain crash recovery");
    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    try app.prepareLayout(window.cols);
    const clause_row: usize = 10;
    try std.testing.expect(app.handleMouse(window, .press, clause_row, 2));
    try std.testing.expect(app.handleMouse(window, .drag, clause_row, 27));
    try std.testing.expect(app.handleMouse(window, .release, clause_row, 27));
    typeText(&app, "what if fsync fails?");
    try std.testing.expect(try app.pinSelectionNote());

    try std.testing.expect(try session.beginTurn(&app));
    try session.finishTurn(io, &app, fake.chatProvider());

    const second_call = fake.recordedMessages(1);
    try std.testing.expectEqual(@as(usize, 3), second_call.len);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "Regarding \"before it starts the shell\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_call[2].content, "what if fsync fails?") != null);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expectEqualStrings("Sent 1 note", app.entryText(2));
    try std.testing.expectEqualStrings("Updated to surface fsync errors cleanly.", app.entryText(app.entryCount() - 1));
}

test "publishes completed markdown blocks while turn is still streaming and keeps single assistant entry" {
    const GatedStreamProvider = struct {
        block1_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_rest: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn chatProvider(self: *@This()) ChatProvider {
            return .{
                .ptr = self,
                .vtable = &.{ .complete = completeErased },
            };
        }

        fn completeErased(
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            io: std.Io,
            request: provider_mod.ChatRequest,
        ) ChatProvider.Error!ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const sink = request.stream_sink orelse return error.InvalidResponse;

            _ = sink.emit("First completed block.\n\nSecond block ");
            self.block1_sent.store(true, .release);

            while (!self.release_rest.load(.acquire)) {
                io.sleep(.fromMilliseconds(2), .awake) catch {};
            }

            _ = sink.emit("finished cleanly.");
            return .{
                .model = try allocator.dupe(u8, "inkling-2-mini"),
                .text = try allocator.dupe(u8, "First completed block.\n\nSecond block finished cleanly."),
            };
        }
    };

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fake = GatedStreamProvider{};
    var app = App.init(allocator);
    defer app.deinit();
    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    typeText(&app, "stream blocks");
    try std.testing.expect(try worker.start(io, &session, &app, fake.chatProvider()));

    while (!fake.block1_sent.load(.acquire)) {
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }

    var poll_fds = [1]std.posix.pollfd{.{
        .fd = worker.wakeFd().?,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&poll_fds, 1000);
    try std.testing.expect(try worker.pollCompletion(&session, &app));
    try std.testing.expect(worker.isBusy());
    try std.testing.expectEqual(@as(usize, 2), app.entryCount());
    try std.testing.expectEqualStrings("First completed block.", app.entryText(1));

    fake.release_rest.store(true, .release);
    while (worker.isBusy()) {
        _ = try std.posix.poll(&poll_fds, 1000);
        _ = try worker.pollCompletion(&session, &app);
    }

    try std.testing.expectEqual(@as(usize, 2), app.entryCount());
    try std.testing.expectEqualStrings(
        "First completed block.\n\nSecond block finished cleanly.",
        app.copyLatest().?,
    );
    try std.testing.expectEqual(@as(usize, 2), session.history.items.len);
}
