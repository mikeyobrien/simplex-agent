const std = @import("std");
const app_mod = @import("app.zig");
const screen_mod = @import("screen.zig");
const terminal_mod = @import("terminal.zig");

const App = app_mod.App;
const Screen = screen_mod.Screen;
const Terminal = terminal_mod.Terminal;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var terminal = try Terminal.init();
    defer terminal.deinit();

    var app = App{};
    var window = terminal.windowSize();

    var screen = Screen.init(allocator);
    defer screen.deinit();

    try screen_mod.enterAltScreen(io);
    defer screen_mod.leaveAltScreenAndPrintViewport(io, &app, window) catch {};

    try screen.render(io, &app, window);

    while (try terminal.nextEvent()) |event| {
        switch (event) {
            .quit => break,
            .resized => |new_window| {
                window = new_window;
                screen.invalidate();
                try screen.render(io, &app, window);
            },
            .submit => {
                app.send();
                try screen.render(io, &app, window);
            },
            .backspace => {
                app.backspace();
                try screen.render(io, &app, window);
            },
            .char => |byte| {
                app.addPendingByte(byte);
                try screen.render(io, &app, window);
            },
            .ignored => {},
        }
    }
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(app_mod);
    std.testing.refAllDecls(screen_mod);
    std.testing.refAllDecls(terminal_mod);
}
