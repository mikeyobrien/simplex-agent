const std = @import("std");
const builtin = @import("builtin");
const annotations_mod = @import("tui/annotations.zig");
const app_mod = @import("tui/app.zig");
const bash_mod = @import("agent/bash.zig");
const block_stream_mod = @import("codeshape/block_stream.zig");
const chat_mod = @import("agent/chat.zig");
const cli_mod = @import("cli.zig");
const chatgpt_oauth_mod = @import("providers/chatgpt_oauth.zig");
const chatgpt_provider_mod = @import("providers/chatgpt_provider.zig");
const codeshape_mod = @import("codeshape/codeshape.zig");
const codeshape_highlight_mod = @import("codeshape/highlight.zig");
const codeshape_table_mod = @import("codeshape/table.zig");
const codemode_mod = @import("agent/codemode.zig");
const commands_mod = @import("agent/commands.zig");
const composer_mod = @import("tui/composer.zig");
const config_mod = @import("config.zig");
const editor_mod = @import("tui/editor.zig");
const event_log_mod = @import("journal/event_log.zig");
const hotspots_mod = @import("journal/hotspots.zig");
const recall_mod = @import("journal/recall.zig");
const instructions_mod = @import("instructions.zig");
const mcp_cache_mod = @import("mcp/cache.zig");
const mcp_config_mod = @import("mcp/config.zig");
const mcp_manager_mod = @import("mcp/manager.zig");
const mcp_protocol_mod = @import("mcp/protocol.zig");
const mcp_stdio_mod = @import("mcp/transport_stdio.zig");
const metrics_mod = @import("metrics.zig");
const openai_compat_mod = @import("providers/openai_compat.zig");
const provider_mod = @import("providers/provider.zig");
const screen_mod = @import("tui/screen.zig");
const scroll_mod = @import("tui/scroll.zig");
const stats_mod = @import("journal/stats.zig");
const stats_render_mod = @import("journal/stats_render.zig");
const terminal_mod = @import("tui/terminal.zig");
const tool_card_mod = @import("tui/tool_card.zig");
const tools_mod = @import("agent/tools.zig");
const turn_worker_mod = @import("agent/turn_worker.zig");
const wake_pipe_mod = @import("tui/wake_pipe.zig");

const App = app_mod.App;
const ActiveProvider = cli_mod.ActiveProvider;
const ConfigStore = cli_mod.ConfigStore;
const OpenAiCompatProvider = openai_compat_mod.OpenAiCompatProvider;
const Screen = screen_mod.Screen;
const Session = chat_mod.Session;
const Terminal = terminal_mod.Terminal;
const TurnWorker = turn_worker_mod.TurnWorker;

pub const default_base_url = cli_mod.default_base_url;
pub const default_model = cli_mod.default_model;
const spinner_tick_ms: i64 = 80;
const smooth_scroll_tick_ms: i32 = 16;
const wheel_scroll_lines: isize = 3;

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
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: provider_mod.ChatProvider,
    active_provider: ?*ActiveProvider = null,
    instruction_paths: []const []const u8 = &.{},
    config_paths: []const []const u8 = &.{},
    config_store: ?*ConfigStore = null,
    stats_registry_path: ?[]const u8 = null,
    mcp_manager: ?*mcp_manager_mod.Manager = null,
    environ_map: ?*const std.process.Environ.Map = null,
    terminal: ?*Terminal = null,
    editor_cmd_override: ?[]const u8 = null,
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
                if ((direction == .up_line or direction == .down_line) and
                    !self.app.hasSelection() and
                    self.app.isChatMultiline(self.window))
                {
                    const delta: isize = if (direction == .up_line) -1 else 1;
                    if (self.app.moveCursorVertical(self.window, delta)) {
                        outcome.dirty = true;
                    }
                } else {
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
                }
            },
            .wake => {
                if (try self.worker.pollCompletion(self.session, self.app)) {
                    outcome.dirty = true;
                }
            },
            .tick => {
                if (self.mcp_manager) |mgr| _ = mgr.reapIdle();
                if (self.app.stepScroll(self.window)) {
                    outcome.dirty = true;
                }
                if (self.worker.isBusy()) {
                    const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                    if (self.app.tickToolCards(now_ms)) {
                        outcome.dirty = true;
                    }
                    if (now_ms - self.last_spinner_ms >= spinner_tick_ms) {
                        self.app.advanceSpinner();
                        self.last_spinner_ms = now_ms;
                        outcome.dirty = true;
                    }
                }
            },
            .toggle_tools => {
                if (self.app.toggleToolsExpanded()) {
                    outcome.dirty = true;
                }
            },
            .open_editor => {
                if (try self.openExternalEditor()) {
                    outcome.dirty = true;
                }
            },
            .paste_start => {
                self.app.beginPaste();
            },
            .paste_end => {
                if (try self.app.finishPaste()) {
                    outcome.dirty = true;
                }
            },
            .paste_clipboard => {
                if (readClipboard(self.allocator, self.io)) |text| {
                    defer self.allocator.free(text);
                    if (try self.app.addPastedText(text)) {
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
                if (!self.app.hasSelection() and self.app.replaceTrailingBackslashWithNewline()) {
                    outcome.dirty = true;
                } else if (self.worker.isBusy()) {
                    const pending = std.mem.trim(u8, self.app.pendingText(), " \t\r\n");
                    if (pending.len > 0 and pending[0] != '/') {
                        const expanded = try self.app.expandPendingText(self.allocator);
                        defer self.allocator.free(expanded);
                        const enqueued = self.worker.enqueueUserMessage(expanded) catch |err| switch (err) {
                            error.EventLogWriteFailed => {
                                try self.app.appendEntry(.literal, chat_mod.log_write_message);
                                return .{ .dirty = true };
                            },
                            else => |other| return other,
                        };
                        if (enqueued) {
                            self.session.reasoning_entry_index = null;
                            self.session.streaming_entry_index = null;
                            try self.app.send();
                            outcome.dirty = true;
                        } else {
                            _ = try self.worker.pollCompletion(self.session, self.app);
                            if (try self.worker.start(self.io, self.session, self.app, self.provider)) {
                                self.last_spinner_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                                outcome.dirty = true;
                            }
                        }
                    }
                } else {
                    if (self.app.hasSelection()) {
                        if (try self.app.pinSelectionNote()) {
                            outcome.dirty = true;
                        }
                    } else {
                        const cmd_ctx = commands_mod.Context{
                            .allocator = self.allocator,
                            .app = self.app,
                            .session = self.session,
                            .provider_name = if (self.active_provider) |p| p.providerName() else "custom",
                            .model_name = if (self.active_provider) |p| p.modelName() else default_model,
                            .instruction_paths = self.instruction_paths,
                            .config_paths = self.config_paths,
                            .set_model = if (self.active_provider) |p| .{ .ctx = p, .set = ActiveProvider.setModelErased } else null,
                            .list_models = if (self.active_provider) |p| .{ .ctx = p, .list = ActiveProvider.listModelsErased } else null,
                            .set_config = if (self.config_store) |s| .{ .ctx = s, .set = ConfigStore.setErased } else null,
                            .stats_registry_path = self.stats_registry_path,
                            .mcp = self.mcp_manager,
                        };
                        switch (try commands_mod.tryExecute(cmd_ctx, self.app.pendingText())) {
                            .handled => outcome.dirty = true,
                            .quit => outcome.quit = true,
                            .not_a_command => {
                                if (try self.worker.start(self.io, self.session, self.app, self.provider)) {
                                    self.last_spinner_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                                    outcome.dirty = true;
                                }
                            },
                        }
                    }
                }
            },
            .backspace => {
                self.app.backspace();
                outcome.dirty = true;
            },
            .delete_forward => {
                if (self.app.deleteForward()) outcome.dirty = true;
            },
            .delete_word => {
                if (self.app.deleteWordBackward()) outcome.dirty = true;
            },
            .kill_line => {
                if (self.app.killToLineStart()) outcome.dirty = true;
            },
            .cursor_left => {
                if (self.app.moveCursorLeft()) outcome.dirty = true;
            },
            .cursor_right => {
                if (self.app.moveCursorRight()) outcome.dirty = true;
            },
            .cursor_home => {
                if (self.app.moveCursorLineStart()) outcome.dirty = true;
            },
            .cursor_end => {
                if (self.app.moveCursorLineEnd()) outcome.dirty = true;
            },
            .char => |byte| {
                self.app.addPendingByte(byte);
                outcome.dirty = true;
            },
            .ignored => {},
        }
        return outcome;
    }

    fn openExternalEditor(self: *Runtime) !bool {
        if (self.app.hasSelection()) return false;

        const initial = try self.app.expandPendingText(self.allocator);
        defer self.allocator.free(initial);

        if (self.terminal) |term| {
            screen_mod.suspendAltScreen(self.io) catch {};
            term.suspendRawMode();
        }
        defer if (self.terminal) |term| {
            term.resumeRawMode();
            screen_mod.resumeAltScreen(self.io) catch {};
            self.window = term.windowSize();
            self.screen.invalidate();
        };

        const edited = if (self.editor_cmd_override) |cmd|
            editor_mod.editTextWithCommand(
                self.allocator,
                self.io,
                cmd,
                editor_mod.resolveTempDir(self.environ_map),
                initial,
            )
        else
            editor_mod.editText(self.allocator, self.io, self.environ_map, initial);

        if (edited) |text| {
            defer self.allocator.free(text);
            self.app.replacePendingText(text);
        } else |err| {
            const notice = switch (err) {
                error.EditorExitedNonZero => "External editor exited with non-zero status; prompt unchanged.",
                error.SpawnFailed => "Could not launch external editor; prompt unchanged.",
                else => "External editor failed; prompt unchanged.",
            };
            try self.app.appendEntry(.literal, notice);
        }
        return true;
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

fn readClipboard(allocator: std.mem.Allocator, io: std.Io) ?[]u8 {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{"pbpaste"},
        .linux => &.{ "xclip", "-o", "-selection", "clipboard" },
        else => return null,
    };

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (child.stdout) |stdout_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        while (out.items.len < app_mod.max_pending) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            const take = @min(chunk.len, app_mod.max_pending - out.items.len);
            out.appendSlice(allocator, chunk[0..take]) catch break;
            reader.interface.toss(take);
        }
    }

    _ = child.wait(io) catch {};
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = cli_mod.parseCliCommand(args);
    if (command == .config) {
        try cli_mod.runConfigCommand(allocator, io, init.environ_map, if (args.len > 2) args[2..] else &.{});
        return;
    }
    if (command != .chat) {
        try cli_mod.runAuthCommand(allocator, io, init.environ_map, command);
        return;
    }

    const loaded_config = try config_mod.loadForWorkspace(allocator, io, init.environ_map);
    defer loaded_config.deinit(allocator);

    const auth_path = chatgpt_oauth_mod.resolveAuthPath(allocator, init.environ_map) catch null;
    defer if (auth_path) |path| allocator.free(path);

    var active_provider = try cli_mod.selectProvider(allocator, io, init.environ_map, &loaded_config, auth_path);
    defer active_provider.deinit();
    const provider = active_provider.chatProvider();

    const chat_flags = if (args.len > 1) cli_mod.parseChatFlags(args[1..]) orelse cli_mod.ChatFlags{} else cli_mod.ChatFlags{};
    const opts = cli_mod.resolveEffectiveOptions(chat_flags, init.environ_map, &loaded_config);

    var app = App.init(allocator);
    defer app.deinit();
    app.setColor(init.environ_map.get("NO_COLOR") == null);
    app.setLayoutMode(opts.layout);
    app.setToolReasoningMode(opts.tool_reasoning);
    app.setToolReasoningLines(opts.tool_reasoning_lines);
    app.setShowReasoning(opts.show_reasoning);
    try app.setModelLabel(active_provider.modelName());
    app.setEffortLabel(opts.effort.wireName());

    const loaded_instructions = try instructions_mod.loadForWorkspace(
        allocator,
        io,
        tools_mod.default_system_prompt,
        init.environ_map,
    );
    defer loaded_instructions.deinit(allocator);

    const mcp_cfg = mcp_config_mod.loadForWorkspace(allocator, io, init.environ_map) catch mcp_config_mod.LoadedConfig{};
    const mcp_cache_path = mcp_config_mod.resolveCachePath(allocator, init.environ_map) catch null;
    defer if (mcp_cache_path) |p| allocator.free(p);
    var mcp_mgr = try mcp_manager_mod.Manager.init(
        allocator,
        io,
        mcp_cfg,
        mcp_cache_path,
        init.environ_map,
        .cwd(),
    );
    defer mcp_mgr.deinit();

    const mcp_inventory = try mcp_mgr.formatPromptInventory(allocator);
    defer if (mcp_inventory) |inv| allocator.free(inv);
    const system_prompt_owned: ?[]u8 = if (mcp_inventory) |inv|
        try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ loaded_instructions.system_prompt, inv })
    else
        null;
    defer if (system_prompt_owned) |p| allocator.free(p);

    var session = Session.init(allocator);
    defer session.deinit();
    session.system_prompt = system_prompt_owned orelse loaded_instructions.system_prompt;
    session.provider_name = active_provider.providerName();
    session.tools = tools_mod.toolsForMode(opts.tool_reasoning);
    session.reasoning_effort = opts.effort;
    session.mcp = &mcp_mgr;

    var journal = event_log_mod.SessionWriter.openWithMeta(allocator, io, .cwd(), .{
        .provider = active_provider.providerName(),
        .model = active_provider.modelName(),
        .effort = opts.effort.wireName(),
        .layout = @tagName(opts.layout),
    }) catch |err| {
        std.log.err("cannot open .simplex/sessions/: {s}", .{@errorName(err)});
        return err;
    };
    defer journal.close();
    try session.attachJournal(&app, &journal);

    var worker = TurnWorker.init(allocator);
    defer worker.deinit();

    var screen = Screen.init(allocator);
    defer screen.deinit();

    var config_store = ConfigStore{
        .io = io,
        .environ_map = init.environ_map,
    };

    {
        var terminal = try Terminal.init();
        defer terminal.deinit();

        const stats_registry_path = try stats_mod.resolveRegistryPath(allocator, init.environ_map);
        defer if (stats_registry_path) |p| allocator.free(p);

        var runtime = Runtime{
            .allocator = allocator,
            .io = io,
            .provider = provider,
            .active_provider = &active_provider,
            .instruction_paths = loaded_instructions.paths,
            .config_paths = loaded_config.paths,
            .config_store = &config_store,
            .stats_registry_path = stats_registry_path,
            .mcp_manager = &mcp_mgr,
            .environ_map = init.environ_map,
            .terminal = &terminal,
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

    if (worker.hasInFlightThreads()) {
        std.process.exit(0);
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
    session.system_prompt = tools_mod.default_system_prompt;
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
        .allocator = allocator,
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

test "Ctrl-G expands pasted prompt into external editor, pipes edits back, and preserves draft on failure" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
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

    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .provider = concrete.chatProvider(),
        .editor_cmd_override = "sh -c 'orig=$(cat \"$1\"); printf \"%s\\nedited in vim\\n\" \"$orig\" > \"$1\"' _",
        .app = &app,
        .session = &session,
        .worker = &worker,
        .screen = &screen,
        .window = .{ .rows = 24, .cols = 80 },
        .last_spinner_ms = 0,
    };

    _ = app.addPendingSlice("intro: ");
    _ = try app.addPastedText("line1\nline2");

    const ok_outcome = try runtime.handleEvent(.open_editor);
    try std.testing.expect(ok_outcome.dirty and !ok_outcome.quit);
    try std.testing.expectEqualStrings("intro: line1\nline2\nedited in vim", app.pendingText());
    try std.testing.expectEqual(@as(usize, 0), app.composer.pasted_blocks.items.len);
    try std.testing.expectEqual(app.pendingText().len, app.composer.cursor);

    runtime.editor_cmd_override = "sh -c 'printf \"discarded\" > \"$1\"; exit 1' _";
    const fail_outcome = try runtime.handleEvent(.open_editor);
    try std.testing.expect(fail_outcome.dirty and !fail_outcome.quit);
    try std.testing.expectEqualStrings("intro: line1\nline2\nedited in vim", app.pendingText());
    try std.testing.expect(std.mem.indexOf(u8, app.copyLatest().?, "prompt unchanged") != null);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(annotations_mod);
    std.testing.refAllDecls(app_mod);
    std.testing.refAllDecls(bash_mod);
    std.testing.refAllDecls(block_stream_mod);
    std.testing.refAllDecls(chat_mod);
    std.testing.refAllDecls(cli_mod);
    std.testing.refAllDecls(chatgpt_oauth_mod);
    std.testing.refAllDecls(chatgpt_provider_mod);
    std.testing.refAllDecls(codeshape_mod);
    std.testing.refAllDecls(codeshape_highlight_mod);
    std.testing.refAllDecls(codeshape_table_mod);
    std.testing.refAllDecls(codemode_mod);
    std.testing.refAllDecls(commands_mod);
    std.testing.refAllDecls(composer_mod);
    std.testing.refAllDecls(config_mod);
    std.testing.refAllDecls(editor_mod);
    std.testing.refAllDecls(event_log_mod);
    std.testing.refAllDecls(hotspots_mod);
    std.testing.refAllDecls(recall_mod);
    std.testing.refAllDecls(instructions_mod);
    std.testing.refAllDecls(mcp_cache_mod);
    std.testing.refAllDecls(mcp_config_mod);
    std.testing.refAllDecls(mcp_manager_mod);
    std.testing.refAllDecls(mcp_protocol_mod);
    std.testing.refAllDecls(mcp_stdio_mod);
    std.testing.refAllDecls(metrics_mod);
    std.testing.refAllDecls(openai_compat_mod);
    std.testing.refAllDecls(provider_mod);
    std.testing.refAllDecls(screen_mod);
    std.testing.refAllDecls(scroll_mod);
    std.testing.refAllDecls(stats_mod);
    std.testing.refAllDecls(stats_render_mod);
    std.testing.refAllDecls(terminal_mod);
    std.testing.refAllDecls(tool_card_mod);
    std.testing.refAllDecls(tools_mod);
    std.testing.refAllDecls(turn_worker_mod);
    std.testing.refAllDecls(wake_pipe_mod);
}
