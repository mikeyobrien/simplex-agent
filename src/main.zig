const std = @import("std");
const annotations_mod = @import("annotations.zig");
const app_mod = @import("app.zig");
const chat_mod = @import("chat.zig");
const codeshape_mod = @import("codeshape.zig");
const codeshape_highlight_mod = @import("codeshape_highlight.zig");
const openai_compat_mod = @import("openai_compat.zig");
const provider_mod = @import("provider.zig");
const screen_mod = @import("screen.zig");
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
const spinner_tick_ms: i32 = 80;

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

    while (try terminal.nextEvent(worker.wakeFd(), if (worker.isBusy()) spinner_tick_ms else -1)) |event| {
        switch (event) {
            .quit, .escape => {
                if (try worker.cancel(&session, &app)) {
                    try screen.render(io, &app, window);
                } else {
                    break;
                }
            },
            .mouse => {},
            .wake => {
                if (try worker.pollCompletion(&session, &app)) {
                    try screen.render(io, &app, window);
                }
            },
            .tick => {
                if (worker.isBusy()) {
                    app.advanceSpinner();
                    try screen.render(io, &app, window);
                }
            },
            .resized => |new_window| {
                window = new_window;
                screen.invalidate();
                try screen.render(io, &app, window);
            },
            .submit => {
                if (try worker.start(io, &session, &app, provider)) {
                    try screen.render(io, &app, window);
                }
            },
            .backspace => {
                if (!worker.isBusy()) {
                    app.backspace();
                    try screen.render(io, &app, window);
                }
            },
            .char => |byte| {
                if (!worker.isBusy()) {
                    app.addPendingByte(byte);
                    try screen.render(io, &app, window);
                }
            },
            .ignored => {},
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
    std.testing.refAllDecls(terminal_mod);
    std.testing.refAllDecls(wake_pipe_mod);
}
