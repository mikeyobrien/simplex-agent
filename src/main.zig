const std = @import("std");
const annotations_mod = @import("annotations.zig");
const app_mod = @import("app.zig");
const block_stream_mod = @import("block_stream.zig");
const chat_mod = @import("chat.zig");
const codeshape_mod = @import("codeshape.zig");
const codeshape_highlight_mod = @import("codeshape_highlight.zig");
const openai_compat_mod = @import("openai_compat.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
const scroll_mod = @import("scroll.zig");
const terminal_mod = @import("terminal.zig");
const wake_pipe_mod = @import("wake_pipe.zig");

const App = app_mod.App;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const Terminal = terminal_mod.Terminal;
const TurnWorker = chat_mod.TurnWorker;

pub const default_base_url = "http://localhost:8000/v1";
pub const default_model = "inkling-2-mini";
const spinner_tick_ms: i64 = 80;
const smooth_scroll_tick_ms: i32 = 16;
const wheel_scroll_lines: isize = 3;

fn loadProviderConfig(environ_map: *const std.process.Environ.Map) openai_compat_mod.Config {
    return .{
        .base_url = environ_map.get("SIMPLEX_BASE_URL") orelse environ_map.get("SIMPLE_AGENT_BASE_URL") orelse default_base_url,
        .model = environ_map.get("SIMPLEX_MODEL") orelse environ_map.get("SIMPLE_AGENT_MODEL") orelse default_model,
        .api_key = environ_map.get("SIMPLEX_API_KEY") orelse environ_map.get("SIMPLE_AGENT_API_KEY"),
    };
}

fn loadLayoutMode(environ_map: *const std.process.Environ.Map) app_mod.LayoutMode {
    const raw = environ_map.get("SIMPLEX_LAYOUT") orelse return .codeshape;
    return app_mod.LayoutMode.parse(raw) orelse .codeshape;
}

fn toMouseAction(kind: terminal_mod.MouseKind) app_mod.MouseAction {
    return switch (kind) {
        .press => .press,
        .drag => .drag,
        .release => .release,
    };
}

const LoopOutcome = struct {
    quit: bool = false,
    dirty: bool = false,
};

const Runtime = struct {
    io: std.Io,
    provider: provider_mod.ChatProvider,
    app: *App,
    session: *Session,
    worker: *TurnWorker,
    screen: *Screen,
    window: app_mod.Window,
    last_spinner_ms: i64,

    fn nextPollTimeoutMs(self: *const Runtime) i32 {
        if (self.app.isScrolling()) return smooth_scroll_tick_ms;
        if (self.worker.isBusy()) return @intCast(spinner_tick_ms);
        return -1;
    }

    fn handleEvent(self: *Runtime, event: terminal_mod.Event) !LoopOutcome {
        var outcome = LoopOutcome{};
        switch (event) {
            .quit => {
                if (try self.worker.cancel(self.session, self.app)) {
                    outcome.dirty = true;
                } else {
                    outcome.quit = true;
                }
            },
            .escape => {
                if (try self.worker.cancel(self.session, self.app)) {
                    outcome.dirty = true;
                } else if (self.app.clearSelection() or self.app.discardPendingAnnotations()) {
                    outcome.dirty = true;
                } else if (self.app.scrollToBottom(self.window)) {
                    outcome.dirty = true;
                }
            },
            .mouse => |mouse| {
                if (!self.worker.isBusy()) {
                    if (self.app.handleMouse(self.window, toMouseAction(mouse.kind), mouse.row, mouse.col)) {
                        outcome.dirty = true;
                    }
                }
            },
            .scroll => |direction| {
                const moved = switch (direction) {
                    .up_line => self.app.scrollBy(self.window, -1),
                    .down_line => self.app.scrollBy(self.window, 1),
                    .up_wheel => self.app.smoothScrollBy(self.window, -wheel_scroll_lines),
                    .down_wheel => self.app.smoothScrollBy(self.window, wheel_scroll_lines),
                    .up_page => self.app.scrollPage(self.window, false),
                    .down_page => self.app.scrollPage(self.window, true),
                    .top => self.app.scrollToTop(self.window),
                    .bottom => self.app.scrollToBottom(self.window),
                };
                if (moved) outcome.dirty = true;
            },
            .wake => {
                if (try self.worker.pollCompletion(self.session, self.app)) {
                    outcome.dirty = true;
                }
            },
            .tick => {
                if (self.app.stepScroll(self.window)) {
                    outcome.dirty = true;
                }
                if (self.worker.isBusy()) {
                    const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                    if (now_ms - self.last_spinner_ms >= spinner_tick_ms) {
                        self.app.advanceSpinner();
                        self.last_spinner_ms = now_ms;
                        outcome.dirty = true;
                    }
                }
            },
            .resized => |new_window| {
                self.window = new_window;
                self.screen.invalidate();
                outcome.dirty = true;
            },
            .submit => {
                if (!self.worker.isBusy()) {
                    if (self.app.hasSelection()) {
                        if (try self.app.pinSelectionNote()) {
                            outcome.dirty = true;
                        }
                    } else if (try self.worker.start(self.io, self.session, self.app, self.provider)) {
                        self.last_spinner_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                        outcome.dirty = true;
                    }
                }
            },
            .backspace => {
                if (!self.worker.isBusy()) {
                    self.app.backspace();
                    outcome.dirty = true;
                }
            },
            .char => |byte| {
                if (!self.worker.isBusy()) {
                    self.app.addPendingByte(byte);
                    outcome.dirty = true;
                }
            },
            .ignored => {},
        }
        return outcome;
    }

    fn processBatch(self: *Runtime, terminal: *Terminal, first_event: terminal_mod.Event) !LoopOutcome {
        var outcome = try self.handleEvent(first_event);
        while (!outcome.quit) {
            const queued = terminal.tryNextBufferedEvent() orelse break;
            const next = try self.handleEvent(queued);
            outcome.dirty = outcome.dirty or next.dirty;
            outcome.quit = outcome.quit or next.quit;
        }
        return outcome;
    }

    fn render(self: *Runtime) !void {
        try self.screen.render(self.io, self.app, self.window);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var concrete_provider = OpenAiCompatProvider.init(loadProviderConfig(init.environ_map));
    const provider = concrete_provider.chatProvider();

    var terminal = try Terminal.init();
    defer terminal.deinit();

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(init.environ_map.get("NO_COLOR") == null);
    app.setLayoutMode(loadLayoutMode(init.environ_map));

    var session = Session.init(allocator);
    defer session.deinit();

    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var screen = Screen.init(allocator);
    defer screen.deinit();

    var runtime = Runtime{
        .io = io,
        .provider = provider,
        .app = &app,
        .session = &session,
        .worker = &worker,
        .screen = &screen,
        .window = terminal.windowSize(),
        .last_spinner_ms = std.Io.Clock.awake.now(io).toMilliseconds(),
    };

    try screen_mod.enterAltScreen(io);
    defer screen_mod.leaveAltScreenAndPrintViewport(io, &app, runtime.window) catch {};

    try runtime.render();

    while (try terminal.nextEvent(worker.wakeFd(), runtime.nextPollTimeoutMs())) |first_event| {
        const outcome = try runtime.processBatch(&terminal, first_event);
        if (outcome.quit) break;
        if (outcome.dirty) try runtime.render();
    }
}

test "escape clears selection, discards annotations, jumps back to bottom, and never quits" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(false);
    try app.appendEntry(.user_prose, "show lines");
    try app.appendEntry(.assistant_prose, "```text\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n```");

    var session = Session.init(allocator);
    defer session.deinit();
    var worker = TurnWorker.init(allocator);
    defer worker.deinit();
    var screen = Screen.init(allocator);
    defer screen.deinit();

    var concrete = OpenAiCompatProvider.init(.{
        .base_url = default_base_url,
        .model = default_model,
    });
    const window = app_mod.Window{ .rows = 8, .cols = 60 };
    try app.prepareLayout(window.cols);
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    var runtime = Runtime{
        .io = std.testing.io,
        .provider = concrete.chatProvider(),
        .app = &app,
        .session = &session,
        .worker = &worker,
        .screen = &screen,
        .window = window,
        .last_spinner_ms = 0,
    };

    _ = app.handleMouse(window, .press, 3, 0);
    _ = app.handleMouse(window, .drag, 3, 1);
    _ = app.handleMouse(window, .release, 3, 1);
    for ("note") |b| app.addPendingByte(b);
    try std.testing.expect(try app.pinSelectionNote());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    _ = app.handleMouse(window, .press, 3, 0);
    _ = app.handleMouse(window, .drag, 3, 1);
    _ = app.handleMouse(window, .release, 3, 1);
    try std.testing.expect(app.hasSelection());

    const first_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(first_esc.dirty and !first_esc.quit);
    try std.testing.expect(!app.hasSelection());
    try std.testing.expectEqual(@as(usize, 1), app.pendingAnnotationCount());

    const second_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(second_esc.dirty and !second_esc.quit);
    try std.testing.expectEqual(@as(usize, 0), app.pendingAnnotationCount());
    try std.testing.expect(app.rowsBelowViewport(window) > 0);

    const third_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(third_esc.dirty and !third_esc.quit);
    try std.testing.expectEqual(@as(usize, 0), app.rowsBelowViewport(window));

    const fourth_esc = try runtime.handleEvent(.escape);
    try std.testing.expect(!fourth_esc.dirty and !fourth_esc.quit);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(annotations_mod);
    std.testing.refAllDecls(app_mod);
    std.testing.refAllDecls(block_stream_mod);
    std.testing.refAllDecls(chat_mod);
    std.testing.refAllDecls(codeshape_mod);
    std.testing.refAllDecls(codeshape_highlight_mod);
    std.testing.refAllDecls(openai_compat_mod);
    std.testing.refAllDecls(provider_mod);
    std.testing.refAllDecls(screen_mod);
    std.testing.refAllDecls(scroll_mod);
    std.testing.refAllDecls(terminal_mod);
    std.testing.refAllDecls(wake_pipe_mod);
}
