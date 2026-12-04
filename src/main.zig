const std = @import("std");
const annotations_mod = @import("annotations.zig");
const app_mod = @import("app.zig");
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

fn handleEvent(
    io: std.Io,
    event: terminal_mod.Event,
    app: *App,
    session: *Session,
    worker: *TurnWorker,
    screen: *Screen,
    window: *app_mod.Window,
    provider: provider_mod.ChatProvider,
    last_spinner_ms: *i64,
) !LoopOutcome {
    var outcome = LoopOutcome{};
    switch (event) {
        .quit => {
            if (try worker.cancel(session, app)) {
                outcome.dirty = true;
            } else {
                outcome.quit = true;
            }
        },
        .escape => {
            if (try worker.cancel(session, app)) {
                outcome.dirty = true;
            } else if (app.clearSelection() or app.discardPendingAnnotations()) {
                outcome.dirty = true;
            } else {
                outcome.quit = true;
            }
        },
        .mouse => |mouse| {
            if (!worker.isBusy()) {
                if (app.handleMouse(window.*, toMouseAction(mouse.kind), mouse.row, mouse.col)) {
                    outcome.dirty = true;
                }
            }
        },
        .scroll => |direction| {
            const moved = switch (direction) {
                .up_line => app.scrollBy(window.*, -1),
                .down_line => app.scrollBy(window.*, 1),
                .up_wheel => app.smoothScrollBy(window.*, -wheel_scroll_lines),
                .down_wheel => app.smoothScrollBy(window.*, wheel_scroll_lines),
                .up_page => app.scrollPage(window.*, false),
                .down_page => app.scrollPage(window.*, true),
            };
            if (moved) outcome.dirty = true;
        },
        .wake => {
            if (try worker.pollCompletion(session, app)) {
                outcome.dirty = true;
            }
        },
        .tick => {
            if (app.stepScroll(window.*)) {
                outcome.dirty = true;
            }
            if (worker.isBusy()) {
                const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
                if (now_ms - last_spinner_ms.* >= spinner_tick_ms) {
                    app.advanceSpinner();
                    last_spinner_ms.* = now_ms;
                    outcome.dirty = true;
                }
            }
        },
        .resized => |new_window| {
            window.* = new_window;
            screen.invalidate();
            outcome.dirty = true;
        },
        .submit => {
            if (!worker.isBusy()) {
                if (app.hasSelection()) {
                    if (try app.pinSelectionNote()) {
                        outcome.dirty = true;
                    }
                } else if (try worker.start(io, session, app, provider)) {
                    last_spinner_ms.* = std.Io.Clock.awake.now(io).toMilliseconds();
                    outcome.dirty = true;
                }
            }
        },
        .backspace => {
            if (!worker.isBusy()) {
                app.backspace();
                outcome.dirty = true;
            }
        },
        .char => |byte| {
            if (!worker.isBusy()) {
                app.addPendingByte(byte);
                outcome.dirty = true;
            }
        },
        .ignored => {},
    }
    return outcome;
}

fn nextPollTimeoutMs(app: *const App, worker: *const TurnWorker) i32 {
    if (app.isScrolling()) return smooth_scroll_tick_ms;
    if (worker.isBusy()) return @intCast(spinner_tick_ms);
    return -1;
}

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

    var window = terminal.windowSize();

    var screen = Screen.init(allocator);
    defer screen.deinit();

    try screen_mod.enterAltScreen(io);
    defer screen_mod.leaveAltScreenAndPrintViewport(io, &app, window) catch {};

    try screen.render(io, &app, window);
    var last_spinner_ms = std.Io.Clock.awake.now(io).toMilliseconds();

    while (try terminal.nextEvent(worker.wakeFd(), nextPollTimeoutMs(&app, &worker))) |first_event| {
        var dirty = false;
        var should_quit = false;

        const first_outcome = try handleEvent(io, first_event, &app, &session, &worker, &screen, &window, provider, &last_spinner_ms);
        dirty = dirty or first_outcome.dirty;
        should_quit = should_quit or first_outcome.quit;

        while (!should_quit) {
            const queued = terminal.tryNextBufferedEvent() orelse break;
            const next_outcome = try handleEvent(io, queued, &app, &session, &worker, &screen, &window, provider, &last_spinner_ms);
            dirty = dirty or next_outcome.dirty;
            should_quit = should_quit or next_outcome.quit;
        }

        if (should_quit) break;
        if (dirty) {
            try screen.render(io, &app, window);
        }
    }
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(annotations_mod);
    std.testing.refAllDecls(app_mod);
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
