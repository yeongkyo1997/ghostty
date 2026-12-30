//! Exec implements the logic for starting and stopping a subprocess with a
//! pty as well as spinning up the necessary read thread to read from the
//! pty and forward it to the Termio instance.
const Exec = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const crash = @import("../crash/main.zig");
const fastmem = @import("../fastmem.zig");
const input_win32 = @import("../input/win32.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const shell_integration = @import("shell_integration.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const Command = @import("../Command.zig");
const ptypkg = @import("../pty.zig");
const Pty = ptypkg.Pty;
const EnvMap = std.process.Environ.Map;
const PasswdEntry = internal_os.passwd.Entry;
const windows = internal_os.windows;
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_fd = @import("../lib/compat/fd.zig");

const log = std.log.scoped(.io_exec);

/// The termios poll rate in milliseconds.
const TERMIOS_POLL_MS = 200;

/// If we build with flatpak support then we have to keep track of
/// a potential execution on the host.
const FlatpakHostCommand = if (!build_config.flatpak) struct {
    pub const Completion = struct {};
} else internal_os.FlatpakHostCommand;

/// The subprocess state for our exec backend.
subprocess: Subprocess,

/// Initialize the exec state. This will NOT start it, this only sets
/// up the internal state necessary to start it later.
pub fn init(
    alloc: Allocator,
    cfg: Config,
) !Exec {
    var subprocess = try Subprocess.init(alloc, cfg);
    errdefer subprocess.deinit();

    return .{ .subprocess = subprocess };
}

pub fn deinit(self: *Exec) void {
    self.subprocess.deinit();
}

/// Call to initialize the terminal state as necessary for this backend.
/// This is called before any termio begins. This should not be called
/// after termio begins because it may put the internal terminal state
/// into a bad state.
pub fn initTerminal(self: *Exec, term: *terminal.Terminal) void {
    // If we have an initial pwd requested by the subprocess, then we
    // set that on the terminal now. This allows rapidly initializing
    // new surfaces to use the proper pwd.
    if (self.subprocess.cwd) |cwd| term.setPwd(cwd) catch |err| {
        log.warn("error setting initial pwd err={}", .{err});
    };

    // ConPTY has no scrollback, so after a resize it would draw its screen
    // over the rows that we pull out of ours. It also leaves its main screen
    // at the old size while the alternate screen is active.
    if (comptime builtin.target.os.tag == .windows) {
        term.flags.resize_pull_scrollback = false;
        term.flags.resize_defer_primary = true;
    }

    // Setup our initial grid/screen size from the terminal. This
    // can't fail because the pty should not exist at this point.
    self.resize(.{
        .columns = term.cols,
        .rows = term.rows,
    }, .{
        .width = term.width_px,
        .height = term.height_px,
    }) catch unreachable;
}

pub fn threadEnter(
    self: *Exec,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    // Start our subprocess
    const pty_fds = self.subprocess.start(alloc) catch |err| {
        // If we specifically got this error then we are in the forked
        // process and our child failed to execute. If we DIDN'T
        // get this specific error then we're in the parent and
        // we need to bubble it up.
        if (err != error.ExecFailedInChild) return err;

        // We're in the child. Nothing more we can do but abnormal exit.
        // The Command will output some additional information.
        std.process.exit(1);
    };
    errdefer self.subprocess.stop();

    // Watcher to detect subprocess exit
    var process: ?xev.Process = if (self.subprocess.process) |v| switch (v) {
        .fork_exec => |cmd| try xev.Process.init(
            cmd.pid orelse return error.ProcessNoPid,
        ),

        // If we're executing via Flatpak then we can't do
        // traditional process watching (its implemented
        // as a special case in os/flatpak.zig) since the
        // command is on the host.
        .flatpak => null,
    } else return error.ProcessNotStarted;
    errdefer if (process) |*p| p.deinit();

    // Track our process start time for abnormal exits
    const process_start: std.Io.Timestamp = .now(global.io(), .awake);

    // Create our pipe that we'll use to kill our read thread.
    // pipe[0] is the read end, pipe[1] is the write end.
    // On Windows this is instead a manual-reset event, used for both ends.
    const pipe = if (comptime builtin.target.os.tag == .windows) event: {
        const event = windows.exp.kernel32.CreateEventW(
            null,
            windows.TRUE,
            windows.FALSE,
            null,
        ) orelse return windows.unexpectedError(windows.GetLastError());
        break :event [2]posix.fd_t{ event, event };
    } else try internal_os.pipe();
    errdefer if (comptime builtin.target.os.tag == .windows) {
        _ = windows.exp.kernel32.CloseHandle(pipe[1]);
    } else {
        _ = posix.system.close(pipe[0]);
        _ = posix.system.close(pipe[1]);
    };

    // Setup our stream so that we can write.
    var stream = xev.Stream.initFd(pty_fds.write);
    errdefer stream.deinit();

    // Start our timer to read termios state changes. This is used
    // to detect things such as when password input is being done
    // so we can render the terminal in a different way.
    var termios_timer = try xev.Timer.init();
    errdefer termios_timer.deinit();

    // Start our read thread
    const read_thread = try std.Thread.spawn(
        .{},
        if (builtin.target.os.tag == .windows) ReadThread.threadMainWindows else ReadThread.threadMainPosix,
        .{ pty_fds.read, io, pipe[0] },
    );
    read_thread.setName(global.io(), "io-reader") catch {};

    // Setup our threadata backend state to be our own
    td.backend = .{ .exec = .{
        .start = process_start,
        .write_stream = stream,
        .process = process,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .read_thread_fd = pty_fds.read,
        .termios_timer = termios_timer,
    } };

    // Start our process watcher. If we have an xev.Process use it.
    if (process) |*p| p.wait(
        td.loop,
        &td.backend.exec.process_wait_c,
        termio.Termio.ThreadData,
        td,
        processExit,
    ) else if (comptime build_config.flatpak) flatpak: {
        switch (self.subprocess.process orelse break :flatpak) {
            // If we're in flatpak and we have a flatpak command
            // then we can run the special flatpak logic for watching.
            .flatpak => |*c| c.waitXev(
                td.loop,
                &td.backend.exec.flatpak_wait_c,
                termio.Termio.ThreadData,
                td,
                flatpakExit,
            ),

            .fork_exec => {},
        }
    }

    // Start our termios timer. We don't support this on Windows.
    // Fundamentally, we could support this on Windows so we're just
    // waiting for someone to implement it.
    if (comptime builtin.target.os.tag != .windows) {
        termios_timer.run(
            td.loop,
            &td.backend.exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }
}

pub fn threadExit(self: *Exec, td: *termio.Termio.ThreadData) void {
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    if (exec.exited) self.subprocess.externalExit();
    self.subprocess.stop();

    // Quit our read thread after exiting the subprocess so that
    // we don't get stuck waiting for data to stop flowing if it is
    // a particularly noisy process.
    if (comptime builtin.target.os.tag == .windows) {
        if (windows.exp.kernel32.SetEvent(exec.read_thread_pipe) == windows.FALSE) {
            log.warn(
                "error signaling read thread quit event err={}",
                .{windows.GetLastError()},
            );
        }
    } else switch (posix.errno(posix.system.write(exec.read_thread_pipe, "x", 1))) {
        .SUCCESS => {},

        // EPIPE means that our read thread is closed already, which is
        // completely fine since that is what we were trying to achieve.
        .PIPE => {},

        else => |e| log.warn(
            "error writing to read thread quit pipe err=E{s}",
            .{@tagName(e)},
        ),
    }

    exec.read_thread.join();
}

pub fn focusGained(
    self: *Exec,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;

    assert(td.backend == .exec);
    const execdata = &td.backend.exec;

    // Windows has no termios, so there is nothing to poll.
    if (comptime builtin.target.os.tag == .windows) return;

    if (!focused) {
        // Flag the timer to end on the next iteration. This is
        // a lot cheaper than doing full timer cancellation.
        execdata.termios_timer_running = false;
    } else {
        // Always set this to true. There is a race condition if we lose
        // focus and regain focus before the termios timer ticks where
        // if we don't set this unconditionally the timer will end on
        // the next iteration.
        execdata.termios_timer_running = true;

        // If we're focused, we want to start our termios timer. We
        // only do this if it isn't already running. We use the termios
        // callback because that'll trigger an immediate state check AND
        // start the timer.
        if (execdata.termios_timer_c.state() != .active) {
            _ = termiosTimer(td, undefined, undefined, {});
        }
    }
}

pub fn resize(
    self: *Exec,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    return try self.subprocess.resize(grid_size, screen_size);
}

fn processExitCommon(td: *termio.Termio.ThreadData, exit_code: u32) void {
    assert(td.backend == .exec);
    const execdata = &td.backend.exec;
    execdata.exited = true;

    // Determine how long the process was running for.
    const runtime_ms: u64 = @max(
        0,
        execdata.start.untilNow(global.io(), .awake).toMilliseconds(),
    );
    log.debug("child process exited status={} runtime={}ms", .{ exit_code, runtime_ms });

    // We always notify the surface immediately that the child has
    // exited and some metadata about the exit.
    _ = td.surface_mailbox.push(.{
        .child_exited = .{
            .exit_code = exit_code,
            .runtime_ms = runtime_ms,
        },
    }, .{ .forever = {} });
}

fn processExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Process.WaitError!u32,
) xev.CallbackAction {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
    return .disarm;
}

fn flatpakExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *FlatpakHostCommand.Completion,
    r: FlatpakHostCommand.WaitError!u8,
) void {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
}

fn termiosTimer(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    // log.debug("termios timer fired", .{});

    // This should never happen because we guard starting our
    // timer on windows but we want this assertion to fire if
    // we ever do start the timer on windows.
    // TODO: support on windows
    if (comptime builtin.target.os.tag == .windows) {
        @panic("termios timer not implemented on Windows");
    }

    _ = r catch |err| switch (err) {
        // This is sent when our timer is canceled. That's fine.
        error.Canceled => return .disarm,

        else => {
            log.warn("error in termios timer callback err={}", .{err});
            @panic("crash in termios timer callback");
        },
    };

    const td = td_.?;
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    // This is kind of hacky but we rebuild a Pty struct to get the
    // termios data.
    const mode: ptypkg.Mode = (Pty{
        .master = exec.read_thread_fd,
        .slave = undefined,
    }).getMode() catch |err| err: {
        log.warn("error getting termios mode err={}", .{err});

        // If we have an error we return the default mode values
        // which are the likely values.
        break :err .{};
    };

    // If the mode changed, then we process it.
    if (!std.meta.eql(mode, exec.termios_mode)) mode_change: {
        log.debug("termios change mode={}", .{mode});
        exec.termios_mode = mode;

        // We assume we're in some sort of password input if we're
        // in canonical mode and not echoing. This is a heuristic.
        const password_input = mode.canonical and !mode.echo;

        // If our password input state changed on the terminal then
        // we notify the surface.
        {
            td.renderer_state.mutex.lockUncancelable(global.io());
            defer td.renderer_state.mutex.unlock(global.io());
            const t = td.renderer_state.terminal;
            if (t.flags.password_input == password_input) {
                break :mode_change;
            }
        }

        // We have to notify the surface that we're in password input.
        // We must block on this because the balanced true/false state
        // of this is critical to apprt behavior.
        _ = td.surface_mailbox.push(.{
            .password_input = password_input,
        }, .{ .forever = {} });
    }

    // Repeat the timer
    if (exec.termios_timer_running) {
        exec.termios_timer.run(
            td.loop,
            &exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }

    return .disarm;
}

pub fn queueWrite(
    self: *Exec,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data_: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const exec = &td.backend.exec;

    // If our process is exited then we don't send any more writes.
    if (exec.exited) return;

    const conpty_data: ?[]const u8 = if (comptime builtin.os.tag == .windows)
        try exec.conpty_input.encode(alloc, data_)
    else
        null;
    defer if (conpty_data) |v| alloc.free(v);
    const data = conpty_data orelse data_;

    // We go through and chunk the data if necessary to fit into
    // our cached buffers that we can queue to the stream.
    var i: usize = 0;
    while (i < data.len) {
        const w = try exec.write_pool.create(alloc);
        w.td = exec;
        const chunk = nextChunk(&w.buf, data[i..], linefeed);
        i += chunk.read;
        const slice = w.buf[0..chunk.written];

        //for (slice) |b| log.warn("write: {x}", .{b});

        exec.write_stream.queueWrite(
            td.loop,
            &exec.write_queue,
            &w.req,
            .{ .slice = slice },
            ThreadData.Write,
            w,
            ttyWrite,
        );
    }
}

/// Fill the buffer with what comes next in the data. Returns how much of the
/// data that took, and how much of the buffer it filled.
///
/// On Windows, this ends before a CSI sequence that doesn't fit anymore, such
/// as a win32-input-mode key. Console hosts from before December 2023
/// (microsoft/terminal#16466) take a sequence that is cut off at the end of a
/// read for text. They read up to 256 bytes at once, so they can still cut one
/// off themselves if they fall behind.
fn nextChunk(buf: []u8, data: []const u8, linefeed: bool) Chunk {
    var chunk = fillChunk(buf, data, linefeed);
    if (comptime builtin.os.tag != .windows) return chunk;
    if (chunk.read == data.len) return chunk;

    const start = std.mem.lastIndexOfScalar(u8, buf[0..chunk.written], 0x1b) orelse return chunk;
    // It's longer than the buffer.
    if (start == 0) return chunk;
    const sequence = buf[start..chunk.written];
    if (sequence.len > 1 and sequence[1] != '[') return chunk;
    for (sequence[@min(2, sequence.len)..]) |ch| switch (ch) {
        // Parameters and intermediates
        0x20...0x3f => {},
        else => return chunk,
    };

    // There is no \r in it, so it's as long in the data.
    chunk.read -= sequence.len;
    chunk.written -= sequence.len;
    return chunk;
}

const Chunk = struct { read: usize, written: usize };

/// Like nextChunk, but ends wherever the buffer is full.
fn fillChunk(buf: []u8, data: []const u8, linefeed: bool) Chunk {
    // Fast
    if (!linefeed) {
        const len = @min(data.len, buf.len);
        fastmem.copy(u8, buf, data[0..len]);
        return .{ .read = len, .written = len };
    }

    // Slow, have to replace \r with \r\n
    var i: usize = 0;
    var buf_i: usize = 0;
    while (i < data.len and buf_i < buf.len - 1) {
        const ch = data[i];
        i += 1;

        if (ch != '\r') {
            buf[buf_i] = ch;
            buf_i += 1;
            continue;
        }

        // CRLF
        buf[buf_i] = '\r';
        buf[buf_i + 1] = '\n';
        buf_i += 2;
    }

    return .{ .read = i, .written = buf_i };
}

test "nextChunk keeps win32-input-mode keys whole" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    const key = "\x1b[0;0;27;1;0;1_";
    const filler: [80]u8 = @splat('a');

    // Every place that the end of a chunk could be in the key.
    for (0..80) |before| for ([_]bool{ false, true }) |linefeed| {
        var data_buf: [200]u8 = undefined;
        const data = try std.mem.print(&data_buf, "{s}{s}]5522;{s}\\{s}", .{
            filler[0..before], key, filler[0..50], key,
        });

        var sent: [200]u8 = undefined;
        var sent_len: usize = 0;
        var keys: usize = 0;
        var i: usize = 0;
        while (i < data.len) {
            var buf: [64]u8 = undefined;
            const chunk = nextChunk(&buf, data[i..], linefeed);
            try testing.expect(chunk.read > 0);
            i += chunk.read;
            keys += std.mem.count(u8, buf[0..chunk.written], key);
            @memcpy(sent[sent_len..][0..chunk.written], buf[0..chunk.written]);
            sent_len += chunk.written;
        }

        try testing.expectEqualStrings(data, sent[0..sent_len]);
        try testing.expectEqual(2, keys);
    };
}

test "nextChunk with other input" {
    const testing = std.testing;
    var buf: [8]u8 = undefined;

    // An escape sequence that never ends still gets sent.
    var chunk = nextChunk(&buf, "\x1b[1;2;3;4;5;6", false);
    try testing.expectEqualStrings("\x1b[1;2;3;", buf[0..chunk.written]);
    chunk = nextChunk(&buf, "a\x1b", false);
    try testing.expectEqualStrings("a\x1b", buf[0..chunk.written]);

    chunk = nextChunk(&buf, "\ra\rb\rc", true);
    try testing.expectEqualStrings("\r\na\r\nb\r\n", buf[0..chunk.written]);
    try testing.expectEqual(5, chunk.read);
}

/// Decides which input ConPTY gets in win32-input-mode.
const ConptyInput = struct {
    /// Whether the console host set mode 9001 when it started, and so
    /// understands keys in win32-input-mode. It does until it exits, even if
    /// the mode of the terminal gets reset. Windows 10 probably has hosts that
    /// don't.
    knows_win32_input: bool = false,

    /// Whether ConPTY got a key in win32-input-mode, and so holds back an ESC
    /// that comes alone from then on. See conptyHeldKey.
    got_win32_input: bool = false,

    /// Returns what to write in place of the data, or null to write the data.
    ///
    /// A console host that doesn't know win32-input-mode gets no reply to OSC
    /// 5522 at all. The program can't get one either way, because ConPTY drops
    /// an OSC. But such a host takes the rest of an OSC for typed text if it
    /// reads it in parts, and all of a win32-input-mode key. To the program
    /// it's like a terminal without OSC 5522, which doesn't answer either.
    fn encode(self: *ConptyInput, alloc: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
        if (try conptyClipboardReply(alloc, data)) |reply| {
            if (!self.knows_win32_input) {
                alloc.free(reply);
                log.info("no reply to OSC 5522, the console host doesn't know win32-input-mode", .{});
                return "";
            }
            self.got_win32_input = true;
            return reply;
        }
        return if (self.got_win32_input) try conptyHeldKey(alloc, data) else null;
    }

    test encode {
        const testing = std.testing;
        const alloc = testing.allocator;
        const reply = "\x1b]5522;type=write:status=DONE\x1b\\";

        // The console host didn't ask for win32-input-mode.
        var input: ConptyInput = .{};
        for (0..2) |_| {
            const actual = (try input.encode(alloc, reply)).?;
            defer alloc.free(actual);
            try testing.expectEqualStrings("", actual);
            try testing.expectEqual(null, try input.encode(alloc, "\x1b"));
            try testing.expectEqual(null, try input.encode(alloc, "a"));
        }

        // It did, but a lone ESC stays as it is until there was a reply.
        input = .{ .knows_win32_input = true };
        try testing.expectEqual(null, try input.encode(alloc, "\x1b"));
        for ([_][2][]const u8{
            .{ reply, "\x1b[0;0;27;1;0;1_]5522;type=write:status=DONE\x1b[0;0;27;1;0;1_\\" },
            .{ "\x1b", "\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_" },
        }) |case| {
            const actual = (try input.encode(alloc, case[0])).?;
            defer alloc.free(actual);
            try testing.expectEqualStrings(case[1], actual);
        }
        try testing.expectEqual(null, try input.encode(alloc, "a"));
    }
};

/// Encode the reply to a Kitty clipboard request (OSC 5522) for ConPTY, or
/// return null if the data isn't one. OSC 52 has replies too, but ConPTY never
/// passes on what they would answer.
///
/// ConPTY drops any OSC in its input, so the program would never get the
/// reply. It doesn't recognize the OSC if each ESC is a key press in
/// win32-input-mode, and the program still gets the same characters.
fn conptyClipboardReply(alloc: Allocator, data: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, data, "\x1b]5522;")) return null;
    return try std.mem.replaceOwned(u8, alloc, data, "\x1b", "\x1b[0;0;27;1;0;1_");
}

test conptyClipboardReply {
    const testing = std.testing;
    const alloc = testing.allocator;

    // A read is answered with several packets at once.
    const reply = (try conptyClipboardReply(alloc, "\x1b]5522;a\x1b\\\x1b]5522;b\x07")).?;
    defer alloc.free(reply);
    try testing.expectEqualStrings(
        "\x1b[0;0;27;1;0;1_]5522;a\x1b[0;0;27;1;0;1_\\" ++
            "\x1b[0;0;27;1;0;1_]5522;b\x07",
        reply,
    );

    try testing.expectEqual(null, try conptyClipboardReply(alloc, "a"));
    try testing.expectEqual(null, try conptyClipboardReply(alloc, "\x1b[200~a\x1b[201~"));
}

/// Encode the key at the end of the data for ConPTY as win32-input-mode if it
/// would hold back what the key sends, or return null if it wouldn't.
///
/// Once ConPTY got anything in win32-input-mode, such as from
/// `conptyClipboardReply`, it takes input that ends within an escape sequence
/// for one that was cut off, and waits for the rest. Escape and Alt with some
/// characters send just that.
///
/// The key is where a US keyboard has it, whatever the layout. Programs that
/// read VT input only get the characters, and others need the modifiers so that
/// Alt+[ isn't Escape and a typed "[".
fn conptyHeldKey(alloc: Allocator, data: []const u8) Allocator.Error!?[]u8 {
    if (data.len == 0) return null;
    const byte = data[data.len - 1];
    const alt = data.len > 1 and data[data.len - 2] == 0x1b;
    if (!alt and byte != 0x1b) return null;
    const rest = data[0 .. data.len - @as(usize, if (alt) 2 else 1)];

    const vk: u8, const scan_code: u8, const shift: bool = switch (byte) {
        // Windows drops the press of Alt+Escape if it knows the key by its code.
        0x1b => if (alt) .{ 0, 0, false } else .{ 0x1b, 0x01, false },
        '[' => .{ 0xdb, 0x1a, false },
        ']' => .{ 0xdd, 0x1b, false },
        'O' => .{ 'O', 0x18, true },
        'P' => .{ 'P', 0x19, true },
        'X' => .{ 'X', 0x2d, true },
        '^' => .{ '6', 0x07, true },
        '_' => .{ 0xbd, 0x0c, true },
        0x7f => .{ 0x08, 0x0e, false },
        else => return null,
    };
    // Windows gives Backspace the character BS, which becomes DEL as VT input.
    const char: u8 = if (byte == 0x7f) 0x08 else byte;
    const state: input_win32.Record.ControlKeyState = .{ .left_alt = alt, .shift = shift };

    // The press and the release, as ConPTY makes them from VT input.
    return try std.fmt.allocPrint(
        alloc,
        "{4s}\x1b[{0};{1};{2};1;{3};1_\x1b[{0};{1};{2};0;{3};1_",
        .{ vk, scan_code, char, state.int(), rest },
    );
}

test conptyHeldKey {
    const testing = std.testing;
    const alloc = testing.allocator;

    for ([_][2][]const u8{
        .{ "\x1b", "\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_" },
        .{ "\x1b\x1b", "\x1b[0;0;27;1;2;1_\x1b[0;0;27;0;2;1_" },
        .{ "\x1b[", "\x1b[219;26;91;1;2;1_\x1b[219;26;91;0;2;1_" },
        .{ "\x1b]", "\x1b[221;27;93;1;2;1_\x1b[221;27;93;0;2;1_" },
        .{ "\x1bO", "\x1b[79;24;79;1;18;1_\x1b[79;24;79;0;18;1_" },
        .{ "\x1bP", "\x1b[80;25;80;1;18;1_\x1b[80;25;80;0;18;1_" },
        .{ "\x1bX", "\x1b[88;45;88;1;18;1_\x1b[88;45;88;0;18;1_" },
        .{ "\x1b^", "\x1b[54;7;94;1;18;1_\x1b[54;7;94;0;18;1_" },
        .{ "\x1b_", "\x1b[189;12;95;1;18;1_\x1b[189;12;95;0;18;1_" },
        .{ "\x1b\x7f", "\x1b[8;14;8;1;2;1_\x1b[8;14;8;0;2;1_" },
        .{ "abc\x1b", "abc\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_" },
        .{ "a\x1b[", "a\x1b[219;26;91;1;2;1_\x1b[219;26;91;0;2;1_" },
    }) |case| {
        const actual = (try conptyHeldKey(alloc, case[0])).?;
        defer alloc.free(actual);
        try testing.expectEqualStrings(case[1], actual);
    }

    for ([_][]const u8{ "", "a", "[", "\x7f", "a[", "\x1bo", "\x1b[A", "\x1bOP" }) |data| {
        try testing.expectEqual(null, try conptyHeldKey(alloc, data));
    }
}

fn ttyWrite(
    w_: ?*ThreadData.Write,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const w = w_.?;
    w.td.write_pool.destroy(w);

    const d = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };
    _ = d;
    //log.info("WROTE: {d}", .{d});

    return .disarm;
}

/// The thread local data for the exec implementation.
pub const ThreadData = struct {
    /// The state for a single queued pty write. The write request and
    /// the buffer it writes from must both remain pointer-stable until
    /// the write completes, so they're pooled together and checked out
    /// per write.
    pub const Write = struct {
        /// Backpointer to the thread data so the write completion
        /// callback can put this back into the pool.
        td: *ThreadData,

        /// The libxev write request.
        req: xev.WriteRequest,

        /// The buffer for the data being written.
        buf: [64]u8,
    };

    /// Process start time and boolean of whether its already exited.
    start: std.Io.Timestamp,
    exited: bool = false,

    /// The data stream is the main IO for the pty.
    write_stream: xev.Stream,

    /// The process watcher
    process: ?xev.Process,

    /// This is the pool of available (unused) write states. If you grab
    /// one from the pool, you must put it back when you're done!
    write_pool: std.heap.MemoryPool(Write) = .empty,

    /// The write queue for the data stream.
    write_queue: xev.WriteQueue = .{},

    /// What ConPTY needs to get in place of some input.
    conpty_input: ConptyInput = .{},

    /// This is used for both waiting for the process to exit and then
    /// subsequently to wait for the data_stream to close.
    process_wait_c: xev.Completion = .{},

    // The completion specific to Flatpak process waiting. If
    // we aren't compiling with Flatpak support this is zero-sized.
    flatpak_wait_c: FlatpakHostCommand.Completion = .{},

    /// Reader thread state
    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,
    read_thread_fd: posix.fd_t,

    /// The timer to detect termios state changes.
    termios_timer: xev.Timer,
    termios_timer_c: xev.Completion = .{},
    termios_timer_running: bool = true,

    /// The last known termios mode. Used for change detection
    /// to prevent unnecessary locking of expensive mutexes.
    termios_mode: ptypkg.Mode = .{},

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        if (comptime builtin.target.os.tag == .windows) {
            _ = windows.exp.kernel32.CloseHandle(self.read_thread_pipe);
        } else {
            _ = posix.system.close(self.read_thread_pipe);
        }

        // Clear our write pool. We know we aren't ever going to do
        // any more IO since we stop our data stream below so we can just
        // drop this.
        self.write_pool.deinit(alloc);

        // Stop our process watcher
        if (self.process) |*p| p.deinit();

        // Stop our write stream
        self.write_stream.deinit();

        // Stop our termios timer
        self.termios_timer.deinit();
    }
};

pub const Config = struct {
    command: ?configpkg.Command = null,

    /// The environment for the subprocess. init takes ownership of this
    /// whether or not it succeeds, so the caller must not free it after
    /// calling init.
    env: EnvMap,
    env_override: configpkg.RepeatableStringMap = .{},
    shell_integration: configpkg.Config.ShellIntegration = .detect,
    shell_integration_features: configpkg.Config.ShellIntegrationFeatures = .{},
    cursor_blink: ?bool = null,
    working_directory: ?[]const u8 = null,
    resources_dir: ?[]const u8,
    term: []const u8,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,
};

const Subprocess = struct {
    const c = @import("posix_c");

    arena: std.heap.ArenaAllocator,
    cwd: ?[:0]const u8,
    env: ?EnvMap,
    args: []const [:0]const u8,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
    pty: ?Pty = null,
    process: ?Process = null,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,

    /// Union that represents the running process type.
    const Process = union(enum) {
        /// Standard POSIX fork/exec
        fork_exec: Command,

        /// Flatpak DBus command
        flatpak: FlatpakHostCommand,
    };

    const ArgsFormatter = struct {
        args: []const [:0]const u8,

        pub fn format(this: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            for (this.args, 0..) |a, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("`{s}`", .{a});
            }
        }
    };

    /// Initialize the subprocess. This will NOT start it, this only sets
    /// up the internal state necessary to start it later.
    pub fn init(gpa: Allocator, cfg: Config) !Subprocess {
        // We have a lot of maybe-allocations that all share the same lifetime
        // so use an arena so we don't end up in an accounting nightmare.
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // Get our env. If a default env isn't provided by the caller
        // then we get it ourselves.
        var env = cfg.env;
        errdefer env.deinit();

        // If we have a resources dir then set our env var
        if (cfg.resources_dir) |dir| {
            log.info("found Ghostty resources dir: {s}", .{dir});
            try env.put("GHOSTTY_RESOURCES_DIR", dir);
        }

        // Set our TERM var. This is a bit complicated because we want to use
        // the ghostty TERM value but we want to only do that if we have
        // ghostty in the TERMINFO database.
        //
        // For now, we just look up a bundled dir but in the future we should
        // also load the terminfo database and look for it.
        if (cfg.resources_dir) |base| {
            try env.put("TERM", cfg.term);
            try env.put("COLORTERM", "truecolor");

            // Assume that the resources directory is adjacent to the terminfo
            // database
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = try std.mem.print(&buf, "{s}/terminfo", .{
                std.fs.path.dirname(base) orelse unreachable,
            });
            try env.put("TERMINFO", dir);
        } else {
            if (comptime builtin.target.os.tag.isDarwin()) {
                log.warn("ghostty terminfo not found, using xterm-256color", .{});
                log.warn("the terminfo SHOULD exist on macos, please ensure", .{});
                log.warn("you're using a valid app bundle.", .{});
            }

            try env.put("TERM", "xterm-256color");
            try env.put("COLORTERM", "truecolor");
        }

        // Add our binary to the path if we can find it.
        ghostty_path: {
            // Skip this for flatpak since host cannot reach them
            if ((comptime build_config.flatpak) and
                internal_os.isFlatpak())
            {
                break :ghostty_path;
            }

            var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const exe_bin_path = exe_buf[0 .. std.process.executablePath(
                global.io(),
                &exe_buf,
            ) catch |err| {
                log.warn("failed to get ghostty exe path err={}", .{err});
                break :ghostty_path;
            }];
            const exe_dir = std.fs.path.dirname(exe_bin_path) orelse break :ghostty_path;
            log.debug("appending ghostty bin to path dir={s}", .{exe_dir});

            // We always set this so that if the shell overwrites the path
            // scripts still have a way to find the Ghostty binary when
            // running in Ghostty.
            try env.put("GHOSTTY_BIN_DIR", exe_dir);

            // Append if we have a path. We want to append so that ghostty is
            // the last priority in the path. If we don't have a path set
            // then we just set it to the directory of the binary.
            if (env.get("PATH")) |path| {
                // Verify that our path doesn't already contain this entry
                var it = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry, exe_dir)) break :ghostty_path;
                }

                try env.put(
                    "PATH",
                    try appendEnv(alloc, path, exe_dir),
                );
            } else {
                try env.put("PATH", exe_dir);
            }
        }

        // On macOS, export additional data directories from our
        // application bundle.
        if (comptime builtin.target.os.tag.isDarwin()) darwin: {
            const resources_dir = cfg.resources_dir orelse break :darwin;

            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

            const xdg_data_dir_key = "XDG_DATA_DIRS";
            if (std.mem.print(&buf, "{s}/..", .{resources_dir})) |data_dir| {
                try env.put(
                    xdg_data_dir_key,
                    try appendEnv(
                        alloc,
                        env.get(xdg_data_dir_key) orelse "/usr/local/share:/usr/share",
                        data_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; err={}", .{ xdg_data_dir_key, err });
            }

            const manpath_key = "MANPATH";
            if (std.mem.print(&buf, "{s}/../man", .{resources_dir})) |man_dir| {
                // Always append with colon in front, as it mean that if
                // `MANPATH` is empty, then it should be treated as an extra
                // path instead of overriding all paths set by OS.
                try env.put(
                    manpath_key,
                    try appendEnvAlways(
                        alloc,
                        env.get(manpath_key) orelse "",
                        man_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; man pages may not be available; err={}", .{ manpath_key, err });
            }
        }

        // Set environment variables used by some programs (such as neovim) to detect
        // which terminal emulator and version they're running under.
        try env.put("TERM_PROGRAM", "ghostty");
        try env.put("TERM_PROGRAM_VERSION", build_config.version_string);

        // VTE_VERSION is set by gnome-terminal and other VTE-based terminals.
        // We don't want our child processes to think we're running under VTE.
        // This is not apprt-specific, so we do it here.
        _ = env.orderedRemove("VTE_VERSION");

        // OSC7577_TOKEN is a secret that terminals supporting OSC 7577
        // (Program Resume) give to each program they start. Programs take
        // its presence to mean the protocol is supported. Ghostty doesn't
        // support it, so we drop any token inherited from the terminal that
        // launched us. A token set with the `env` config is added later in
        // this function and still reaches the program.
        _ = env.orderedRemove("OSC7577_TOKEN");

        // Setup our shell integration, if we can.
        const shell_command: configpkg.Command = shell: {
            const default_shell_command: configpkg.Command =
                cfg.command orelse .{ .shell = switch (builtin.target.os.tag) {
                    .windows => "cmd.exe",
                    else => "sh",
                } };

            // Always set up shell features (GHOSTTY_SHELL_FEATURES). These are
            // used by both automatic and manual shell integrations.
            try shell_integration.setupFeatures(
                &env,
                cfg.shell_integration_features,
                cfg.cursor_blink orelse true,
            );

            const force: ?shell_integration.Shell = switch (cfg.shell_integration) {
                .none => {
                    // This is a source of confusion for users despite being
                    // opt-in since it results in some Ghostty features not
                    // working. We always want to log it.
                    log.info("shell integration disabled by configuration", .{});
                    break :shell default_shell_command;
                },

                .detect => null,
                .bash => .bash,
                .elvish => .elvish,
                .fish => .fish,
                .nushell => .nushell,
                .zsh => .zsh,
            };

            const dir = cfg.resources_dir orelse {
                log.warn("no resources dir set, shell integration disabled", .{});
                break :shell default_shell_command;
            };

            const integration = try shell_integration.setup(
                alloc,
                dir,
                default_shell_command,
                &env,
                force,
            ) orelse {
                log.warn("shell could not be detected, no automatic shell integration will be injected", .{});
                break :shell default_shell_command;
            };

            log.info(
                "shell integration automatically injected shell={}",
                .{integration.shell},
            );

            break :shell integration.command;
        };

        // Add the environment variables that override any others.
        {
            var it = cfg.env_override.iterator();
            while (it.next()) |entry| try env.put(
                entry.key_ptr.*,
                entry.value_ptr.*,
            );
        }

        // Build our args list
        const args: []const [:0]const u8 = execCommand(
            alloc,
            shell_command,
            internal_os.passwd,
        ) catch |err| switch (err) {
            // If we fail to allocate space for the command we want to
            // execute, we'd still like to try to run something so
            // Ghostty can launch (and maybe the user can debug this further).
            // Realistically, if you're getting OOM, I think other stuff is
            // about to crash, but we can try.
            error.OutOfMemory => oom: {
                log.warn("failed to allocate space for command args, falling back to basic shell", .{});

                // The comptime here is important to ensure the full slice
                // is put into the binary data and not the stack.
                break :oom comptime switch (builtin.target.os.tag) {
                    .windows => &.{"cmd.exe"},
                    else => &.{"/bin/sh"},
                };
            },

            // This logs on its own, this is a bad error.
            error.SystemError => return err,
        };

        // We have to copy the cwd because there is no guarantee that
        // pointers in full_config remain valid.
        const cwd: ?[:0]u8 = if (cfg.working_directory) |cwd|
            try alloc.dupeSentinel(u8, cwd, 0)
        else
            null;

        // Propagate the current working directory (CWD) to the shell, enabling
        // the shell to display the current directory name rather than the
        // resolved path for symbolic links. This is important and based
        // on the same behavior in Konsole and Kitty (see the linked issues):
        // https://bugs.kde.org/show_bug.cgi?id=242114
        // https://github.com/kovidgoyal/kitty/issues/1595
        // https://github.com/ghostty-org/ghostty/discussions/7769
        if (cwd) |pwd| try env.put("PWD", pwd);

        return .{
            .arena = arena,
            .env = env,
            .cwd = cwd,
            .args = args,

            .rt_pre_exec_info = cfg.rt_pre_exec_info,
            .rt_post_fork_info = cfg.rt_post_fork_info,

            // Should be initialized with initTerminal call.
            .grid_size = .{},
            .screen_size = .{ .width = 1, .height = 1 },
        };
    }

    /// Clean up the subprocess. This will stop the subprocess if it is started.
    pub fn deinit(self: *Subprocess) void {
        self.stop();
        if (self.pty) |*pty| pty.deinit();
        if (self.env) |*env| env.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Start the subprocess. If the subprocess is already started this
    /// will crash.
    pub fn start(self: *Subprocess, alloc: Allocator) !struct {
        read: Pty.Fd,
        write: Pty.Fd,
    } {
        assert(self.pty == null and self.process == null);

        // This function is funny because on POSIX systems it can
        // fail in the forked process. This is flipped to true if
        // we're in an error state in the forked process (child
        // process).
        var in_child: bool = false;

        // Create our pty
        var pty = try Pty.open(.{
            .ws_row = @intCast(self.grid_size.rows),
            .ws_col = @intCast(self.grid_size.columns),
            .ws_xpixel = @intCast(self.screen_size.width),
            .ws_ypixel = @intCast(self.screen_size.height),
        });
        self.pty = pty;
        errdefer if (!in_child) {
            if (comptime builtin.target.os.tag != .windows) {
                _ = posix.system.close(pty.slave);
            }

            pty.deinit();
            self.pty = null;
        };

        // Cleanup we only run in our parent when we successfully start
        // the process.
        defer if (!in_child and self.process != null) {
            if (comptime builtin.target.os.tag != .windows) {
                // Once our subcommand is started we can close the slave
                // side. This prevents the slave fd from being leaked to
                // future children.
                _ = posix.system.close(pty.slave);
            }

            // Successful start we can clear out some memory.
            if (self.env) |*env| {
                env.deinit();
                self.env = null;
            }
        };

        log.debug("starting command command={f}", .{ArgsFormatter{ .args = self.args }});

        // If we can't access the cwd, then don't set any cwd and inherit.
        // This is important because our cwd can be set by the shell (OSC 7)
        // and we don't want to break new windows.
        const cwd: ?[:0]const u8 = if (self.cwd) |proposed| cwd: {
            if ((comptime build_config.flatpak) and internal_os.isFlatpak()) {
                // Flatpak sandboxing prevents access to certain reserved paths
                // regardless of configured permissions. Perform a test spawn
                // to get around this problem
                //
                // https://docs.flatpak.org/en/latest/sandbox-permissions.html#reserved-paths
                log.info("flatpak detected, will use host command to verify cwd access", .{});
                const dev_null = try std.Io.Dir.cwd().openFile(
                    global.io(),
                    "/dev/null",
                    .{ .mode = .read_write },
                );
                defer dev_null.close(global.io());
                var cmd: internal_os.FlatpakHostCommand = .{
                    .argv = &[_][]const u8{
                        "/bin/sh",
                        "-c",
                        ":",
                    },
                    .cwd = proposed,
                    .stdin = dev_null.handle,
                    .stdout = dev_null.handle,
                    .stderr = dev_null.handle,
                };
                _ = cmd.spawn(alloc) catch |err| {
                    log.warn("cannot spawn command at cwd, ignoring: {}", .{err});
                    break :cwd null;
                };
                _ = try cmd.wait();

                break :cwd proposed;
            }

            if (std.Io.Dir.cwd().access(global.io(), proposed, .{})) {
                break :cwd proposed;
            } else |err| {
                log.warn("cannot access cwd, ignoring: {}", .{err});
                break :cwd null;
            }
        } else null;

        // In flatpak, we use the HostCommand to execute our shell.
        if (internal_os.isFlatpak()) flatpak: {
            if (comptime !build_config.flatpak) {
                log.warn("flatpak detected, but flatpak support not built-in", .{});
                break :flatpak;
            }

            // Flatpak command must have a stable pointer.
            self.process = .{ .flatpak = .{
                .argv = self.args,
                .cwd = cwd,
                .env = if (self.env) |*env| env else null,
                .stdin = pty.slave,
                .stdout = pty.slave,
                .stderr = pty.slave,
            } };
            var cmd = &self.process.?.flatpak;
            const pid = try cmd.spawn(alloc);
            errdefer killCommandFlatpak(cmd);

            log.info("started subcommand on host via flatpak API path={s} pid={}", .{
                self.args[0],
                pid,
            });

            return .{
                .read = pty.master,
                .write = pty.master,
            };
        }

        // Build our subcommand
        var cmd: Command = .{
            .path = self.args[0],
            .args = self.args,
            .env = if (self.env) |*env| env else null,
            .cwd = cwd,
            .stdin = if (builtin.target.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .stdout = if (builtin.target.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .stderr = if (builtin.target.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .pseudo_console = if (builtin.target.os.tag == .windows) pty.pseudo_console else {},
            .os_pre_exec = switch (comptime builtin.target.os.tag) {
                .windows => null,
                else => f: {
                    const f = struct {
                        fn callback(cmd: *Command) ?u8 {
                            const sp = cmd.getData(Subprocess) orelse unreachable;
                            sp.childPreExec() catch |err| log.err(
                                "error initializing child: {}",
                                .{err},
                            );
                            return null;
                        }
                    };
                    break :f f.callback;
                },
            },
            .rt_pre_exec = if (comptime @hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.preExec else null,
            .rt_pre_exec_info = self.rt_pre_exec_info,
            .rt_post_fork = if (comptime @hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.postFork else null,
            .rt_post_fork_info = self.rt_post_fork_info,
            .data = self,
        };

        cmd.start(alloc) catch |err| {
            // We have to do this because start on Windows can't
            // ever return ExecFailedInChild
            const StartError = error{ExecFailedInChild} || @TypeOf(err);
            switch (@as(StartError, err)) {
                // If we fail in our child we need to flag it so our
                // errdefers don't run.
                error.ExecFailedInChild => {
                    in_child = true;
                    return err;
                },

                else => return err,
            }
        };
        errdefer killCommand(&cmd) catch |err| {
            log.warn("error killing command during cleanup err={}", .{err});
        };
        log.info("started subcommand path={s} pid={?}", .{ self.args[0], cmd.pid });

        self.process = .{ .fork_exec = cmd };
        return switch (builtin.target.os.tag) {
            .windows => .{
                .read = pty.out_pipe,
                .write = pty.in_pipe,
            },

            else => .{
                .read = pty.master,
                .write = pty.master,
            },
        };
    }

    /// This should be called after fork but before exec in the child process.
    /// To repeat: this function RUNS IN THE FORKED CHILD PROCESS before
    /// exec is called; it does NOT run in the main Ghostty process.
    fn childPreExec(self: *Subprocess) !void {
        // Setup our pty
        try self.pty.?.childPreExec();
    }

    /// Called to notify that we exited externally so we can unset our
    /// running state.
    pub fn externalExit(self: *Subprocess) void {
        if (comptime builtin.target.os.tag == .windows) {
            if (self.process) |process| switch (process) {
                .fork_exec => |cmd| if (cmd.pid) |pid| {
                    _ = windows.exp.kernel32.CloseHandle(pid);
                },
                .flatpak => {},
            };
        }

        self.process = null;
    }

    /// Stop the subprocess. This is safe to call anytime. This will wait
    /// for the subprocess to register that it has been signalled, but not
    /// for it to terminate, so it will not block.
    /// This does not close the pty.
    pub fn stop(self: *Subprocess) void {
        switch (self.process orelse return) {
            .fork_exec => |*cmd| {
                // Note: this will also wait for the command to exit, so
                // DO NOT call cmd.wait
                killCommand(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
            },

            .flatpak => |*cmd| if (comptime build_config.flatpak) {
                killCommandFlatpak(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
                _ = cmd.wait() catch |err|
                    log.err("error waiting for command to exit: {}", .{err});
            },
        }

        self.process = null;
    }

    /// Resize the pty subprocess. This is safe to call anytime.
    pub fn resize(
        self: *Subprocess,
        grid_size: renderer.GridSize,
        screen_size: renderer.ScreenSize,
    ) !void {
        self.grid_size = grid_size;
        self.screen_size = screen_size;

        if (self.pty) |*pty| {
            // It is theoretically possible for the grid or screen size to
            // exceed u16, although the terminal in that case isn't very
            // usable. This should be protected upstream but we still clamp
            // in case there is a bad caller which has happened before.
            try pty.setSize(.{
                .ws_row = std.math.cast(u16, grid_size.rows) orelse std.math.maxInt(u16),
                .ws_col = std.math.cast(u16, grid_size.columns) orelse std.math.maxInt(u16),
                .ws_xpixel = std.math.cast(u16, screen_size.width) orelse std.math.maxInt(u16),
                .ws_ypixel = std.math.cast(u16, screen_size.height) orelse std.math.maxInt(u16),
            });
        }
    }

    /// Kill the underlying subprocess. This sends a SIGHUP to the child
    /// process. This also waits for the command to exit and will return the
    /// exit code. On Windows this closes the process handle, so the command
    /// can't be used after this.
    fn killCommand(command: *Command) !void {
        if (command.pid) |pid| {
            switch (builtin.target.os.tag) {
                .windows => {
                    defer _ = windows.exp.kernel32.CloseHandle(pid);
                    if (windows.exp.kernel32.TerminateProcess(pid, 0) == windows.FALSE) {
                        return windows.unexpectedError(windows.GetLastError());
                    }

                    _ = try command.wait(false);
                },

                else => try killPid(pid),
            }
        }
    }

    fn killPid(pid: c.pid_t) !void {
        const pgid = getpgid(pid) orelse return;

        // It is possible to send a killpg between the time that
        // our child process calls setsid but before or simultaneous
        // to calling execve. In this case, the direct child dies
        // but grandchildren survive. To work around this, we loop
        // and repeatedly kill the process group until all
        // descendents are well and truly dead. We will not rest
        // until the entire family tree is obliterated.
        while (true) {
            switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {
                .SUCCESS => log.debug("process group killed pgid={}", .{pgid}),
                else => |err| killpg: {
                    if ((comptime builtin.target.os.tag.isDarwin()) and
                        err == .PERM)
                    {
                        log.debug("killpg failed with EPERM, expected on Darwin and ignoring", .{});
                        break :killpg;
                    }

                    log.warn("error killing process group pgid={} err={}", .{ pgid, err });
                    return error.KillFailed;
                },
            }

            // See Command.zig wait for why we specify WNOHANG.
            // The gist is that it lets us detect when children
            // are still alive without blocking so that we can
            // kill them again.
            const res_pid = while (true) {
                const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
                if (posix.errno(rc) == .INTR) continue;
                break rc;
            };
            log.debug("waitpid result={}", .{res_pid});
            if (res_pid != 0) break;
            try std.Io.sleep(global.io(), .fromMilliseconds(10), .awake);
        }
    }

    fn getpgid(pid: c.pid_t) ?c.pid_t {
        // Get our process group ID. Before the child pid calls setsid
        // the pgid will be ours because we forked it. Its possible that
        // we may be calling this before setsid if we are killing a surface
        // VERY quickly after starting it.
        const my_pgid = c.getpgid(0);

        // We loop while pgid == my_pgid. The expectation if we have a valid
        // pid is that setsid will eventually be called because it is the
        // FIRST thing the child process does and as far as I can tell,
        // setsid cannot fail. I'm sure that's not true, but I'd rather
        // have a bug reported than defensively program against it now.
        while (true) {
            const pgid = c.getpgid(pid);
            if (pgid == my_pgid) {
                log.warn("pgid is our own, retrying", .{});
                std.Io.sleep(global.io(), .fromMilliseconds(10), .awake) catch {};
                continue;
            }

            // Don't know why it would be zero but its not a valid pid
            if (pgid == 0) return null;

            // If the pid doesn't exist then... we're done!
            if (pgid == c.ESRCH) return null;

            // If we have an error we're done.
            if (pgid < 0) {
                log.warn("error getting pgid for kill", .{});
                return null;
            }

            return pgid;
        }
    }

    /// Kill the underlying process started via Flatpak host command.
    /// This sends a signal via the Flatpak API.
    fn killCommandFlatpak(command: *FlatpakHostCommand) !void {
        try command.signal(c.SIGHUP, true);
    }

    /// Get information about the process(es) running within the subprocess.
    /// Returns `null` if there was an error getting the information or the
    /// information is not available on a particular platform.
    pub fn getProcessInfo(self: *Subprocess, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        const pty = &(self.pty orelse return null);
        return pty.getProcessInfo(info);
    }
};

/// The read thread works with a companion gather thread to form a two-stage
/// pipeline that moves pty output into the terminal:
///
///   io-gather:  read()/poll() the pty into one of a few rotating
///               buffers, batching bulk output.
///   io-reader:  hand each filled buffer to processOutput (terminal
///               lock, VT parse, state update, render scheduling).
///
/// This used to be a single serial loop (and still is on Windows):
///
///   while (true) { blocking_read(); exit_if_eof(); process(); }
///
/// I found on macOS that the kernel tty output queue caps every read
/// on the master at 1 KB no matter how large the read buffer is. This means
/// that producers (e.g. `cat`) stall with the above architecture because
/// there are windows in the `process()` part where we aren't draining
/// the kernel pty fd.
///
/// Instead, having a separate thread gather and drain the kernel pty
/// into a rotating set of preallocated buffers minimizes this stall
/// period to effectively zero: while the io-reader thread parses
/// one batch, the gather thread is draining the kernel queue. There is
/// still stalling (our VT parse is a bottleneck now), but we don't stall
/// between them.
///
/// Interactive latency is preserved: a batch is delivered on the
/// first EAGAIN unless the stream is saturated (>= 1 KiB gathered
/// means the writer filled the kernel queue), in which case we bridge
/// the producer's microsecond refill gaps with a short poll, bounded
/// by a small total budget per batch that is well under a display
/// frame. This means that small outputs that are more typical continue
/// to be interactive.
///
/// We use basic poll/read syscalls here because we are only
/// monitoring two fds and this is still much faster and lower
/// overhead than any async mechanism.
pub const ReadThread = struct {
    /// The number of buffers rotated between the gather and parse
    /// stages. The gather stage can run at most this many batches
    /// ahead of the parse stage before it blocks, which (via the
    /// kernel pty queue) is also what preserves flow control to the
    /// child. Empirically chosen through measurements on an M4 Max.
    /// Less than 4 there are minor slowdowns, above 4 there are no
    /// improvements.
    const buffer_count = 4;

    /// The capacity of each gather buffer. One batch is also the unit
    /// of work the parse stage does per terminal lock acquisition, so
    /// this bounds both gather latency and lock hold time.
    const buffer_capacity = 64 * 1024;

    /// How many gathered bytes mark a stream as saturated. The macOS
    /// kernel tty output queue hands the master at most about 1 KiB
    /// per read, so gathering a full 1 KiB means the writer filled
    /// the queue (a bulk stream worth briefly waiting on), while
    /// anything smaller is an interactive trickle that must be
    /// delivered with no added latency.
    const bridge_threshold = 1024;

    /// How many times an EAGAIN on a saturated stream is retried
    /// with an immediate read before we're willing to sleep in poll.
    /// Basically, a spin retry.
    ///
    /// The writer refills the drained kernel queue within a few
    /// microseconds, while a sleep and wakeup through poll costs
    /// several more. If the gather stage sleeps on every refill gap,
    /// the whole pipeline degenerates to lockstep with the writer at
    /// about 1 KiB per wakeup. A short burst of nonblocking reads
    /// bridges nearly all refill gaps without sleeping. Measured, 8
    /// to 16 retries catches over 90% of the gaps and nearly doubles
    /// the saturated drain rate, and larger values helped little.
    /// The cost is bounded to at most this many extra ~0.5us read
    /// syscalls per gap, and we only spin on streams that already
    /// gathered a full kernel queue, so an idle or interactive
    /// terminal never spins.
    const bridge_spin_max = 16;

    /// How long one bridge poll waits for the writer's next refill
    /// once the spin retries above have failed. If the stream is
    /// quiet for this long the burst is over and we deliver what we
    /// have.
    const bridge_poll_timeout_ms = 1;

    /// The longest one batch may spend bridging refill gaps before it
    /// is delivered regardless. This bounds output latency for
    /// streams that produce just enough to keep bridging. Three
    /// milliseconds is well under one display frame, so batching is
    /// invisible on screen.
    const gather_budget_ns = 3 * std.time.ns_per_ms;

    /// The state shared between the gather and parse stages. This is
    /// a fixed ring of buffers plus the metadata to rotate ownership
    /// between the two threads. A buffer is owned by exactly one
    /// stage at a time, so buffer contents need no locking. Only the
    /// ring metadata is guarded by the mutex.
    const Pipeline = struct {
        mutex: std.Io.Mutex = .init,

        /// Signaled when a batch is published or the gather stage is
        /// done. Waited on by the parse stage.
        batch_ready: std.Io.Condition = .init,

        /// Signaled when a batch has been consumed. Waited on by the
        /// gather stage when all buffers are in flight (backpressure).
        slot_free: std.Io.Condition = .init,

        /// The number of valid bytes in each buffer. Set at publish
        /// time by the gather stage, read by the parse stage.
        lens: [buffer_count]usize = @splat(0),

        /// Ring state: head is the next slot the gather stage fills,
        /// tail is the next slot the parse stage consumes, count is
        /// the number of published, unconsumed batches.
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        /// Set by the gather stage (under the mutex) while it sleeps
        /// in a bridge poll. The parse stage only writes to the idle
        /// pipe when this is set, so an interactive terminal never
        /// pays the pipe syscalls.
        bridging: bool = false,

        /// A self-pipe the parse stage uses to interrupt the gather
        /// stage's bridge poll the moment it runs out of batches.
        /// Bridging a refill gap is only free while the parse stage
        /// is busy; once it goes idle, every additional microsecond
        /// spent bridging is added straight to output latency. The
        /// write end is used by the parse stage, the read end is
        /// polled by the gather stage. -1 when unavailable, in which
        /// case bridge polls are bounded by their timeout only.
        idle_read_fd: posix.fd_t = -1,
        idle_write_fd: posix.fd_t = -1,

        /// Set by the gather stage when the stream is over (quit
        /// signal, EOF, or pty error). The parse stage drains any
        /// remaining batches and then exits.
        done: bool = false,

        /// The buffer storage itself.
        bufs: [buffer_count][buffer_capacity]u8 = undefined,
    };

    fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Always close our end of the pipe when we exit.
        defer _ = posix.system.close(quit);

        // Right now, on Darwin, `std.Thread.setName` can only name the current
        // thread, and we have no way to get the current thread from within it,
        // so instead we use this code to name the thread instead.
        if (builtin.target.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-reader".*);
            setQosClass();
        }

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // Set the fd to non-blocking so the gather stage can drain it
        // in a tight loop and fall back to poll for readiness. The
        // pipeline can't run with a blocking fd (a blocking read
        // would hang the gather stage on a quiet pty), but this also
        // can't realistically fail on a valid pty master.
        if (!setNonblock(fd)) {
            log.err("read thread exiting, pty fd must be non-blocking", .{});
            return;
        }

        // Shared pipeline
        var pipeline: Pipeline = .{};

        // The idle self-pipe (see the Pipeline field docs). If we
        // can't create it we still run correctly, bridge polls are
        // just bounded by their timeout instead of being interrupted
        // when the parse stage goes idle.
        if (compat_fd.pipe2(.{
            .CLOEXEC = true,
            .NONBLOCK = true,
        })) |fds| {
            pipeline.idle_read_fd = fds[0];
            pipeline.idle_write_fd = fds[1];
        } else |err| {
            log.warn("read thread failed to create idle pipe err={}", .{err});
        }
        defer if (pipeline.idle_read_fd >= 0) {
            compat_fd.close(pipeline.idle_read_fd);
            compat_fd.close(pipeline.idle_write_fd);
        };

        const gather_thread = std.Thread.spawn(
            .{},
            gatherMainPosix,
            .{ fd, quit, &pipeline },
        ) catch |err| {
            // If we can't spawn a thread the process is already
            // doomed (every surface spawns several), so don't try
            // to limp along.
            log.err("read thread exiting, failed to spawn gather thread err={}", .{err});
            return;
        };
        defer gather_thread.join();
        if (comptime !builtin.target.os.tag.isDarwin()) {
            gather_thread.setName(global.io(), "io-gather") catch {};
        }

        // This thread is the parse stage. We consume batches in ring
        // order until the gather stage reports the stream is over and
        // the ring is drained.
        while (true) {
            const batch: []const u8 = batch: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == 0) {
                    if (pipeline.done) return;
                    pipeline.batch_ready.waitUncancelable(global.io(), &pipeline.mutex);
                }
                const slot = pipeline.tail;
                break :batch pipeline.bufs[slot][0..pipeline.lens[slot]];
            };

            // The batch buffer is owned by this stage until we advance
            // the tail below, so it is safe to read outside the lock.
            io.processOutput(batch);

            {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.tail = (pipeline.tail + 1) % buffer_count;
                pipeline.count -= 1;
                const wake = pipeline.count == 0 and
                    pipeline.bridging and
                    pipeline.idle_write_fd >= 0;
                pipeline.mutex.unlock(global.io());
                pipeline.slot_free.signal(global.io());

                // We ran out of batches while the gather stage is
                // bridging a refill gap: interrupt its poll so it
                // delivers what it has instead of sleeping out the
                // timeout while we sit idle.
                if (wake) {
                    _ = posix.system.write(pipeline.idle_write_fd, "i", 1);
                }
            }

            // Batch boundary: hand the renderer state mutex off if
            // the renderer is waiting. See renderer.State.lockDemand.
            io.renderer_state.yieldToDemand(global.io());
        }
    }

    /// The gather stage. This drains the pty into rotating buffers,
    /// bridging the kernel queue's refill gaps for saturated streams,
    /// and publishes each batch to the parse stage. This thread owns
    /// all fd monitoring, including the quit fd.
    fn gatherMainPosix(fd: posix.fd_t, quit: posix.fd_t, pipeline: *Pipeline) void {
        if (builtin.target.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-gather".*);
            setQosClass();
        }

        // However we exit, tell the parse stage the stream is over so
        // it drains the ring and joins us.
        defer {
            pipeline.mutex.lockUncancelable(global.io());
            pipeline.done = true;
            pipeline.mutex.unlock(global.io());
            pipeline.batch_ready.signal(global.io());
        }

        // The fds we poll: data on the pty, our quit notification,
        // and the parse stage's idle wake. The idle fd only
        // participates in bridge polls (the parse stage only writes
        // while we're bridging), so the outer poll slices it off.
        var pollfds: [3]posix.pollfd = .{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = quit, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = pipeline.idle_read_fd, .events = posix.POLL.IN, .revents = undefined },
        };

        while (true) {
            // Claim the next free buffer. This blocks only when the
            // parse stage is a full ring behind, which is exactly when
            // we should stop reading and let the kernel queue exert
            // backpressure on the child.
            const buf: *[buffer_capacity]u8 = buf: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == buffer_count) {
                    pipeline.slot_free.waitUncancelable(global.io(), &pipeline.mutex);
                }
                break :buf &pipeline.bufs[pipeline.head];
            };

            var total: usize = 0;
            var bridge_start: ?std.Io.Timestamp = null;
            var spins: usize = 0;
            var fatal = false;

            // Fill the buffer from the pty. For a saturated stream the
            // kernel queue momentarily runs dry while the writer
            // refills it in parallel, so we bridge those gaps with
            // spin retries and a short poll instead of delivering a
            // tiny batch.
            gather: while (total < buffer_capacity) {
                const n = posix.read(
                    fd,
                    buf[total..],
                ) catch |err| switch (err) {
                    error.WouldBlock => {
                        // Anything below the threshold is interactive.
                        if (total < bridge_threshold) break :gather;

                        // The stream is saturated, so we bridge the
                        // gap. First retry the read directly a bounded
                        // number of times, since the refill usually
                        // lands within microseconds.
                        if (spins < bridge_spin_max) {
                            spins += 1;
                            continue :gather;
                        }

                        // Still dry, so we want to sleep in poll for
                        // the next refill, within our latency budget.
                        const now = std.Io.Timestamp.now(global.io(), .awake);
                        if (bridge_start) |start| {
                            if (start.durationTo(now).toNanoseconds() >= gather_budget_ns)
                                break :gather;
                        } else bridge_start = now;

                        // Bridging a refill gap is only free while the
                        // parse stage is busy, since the wait hides
                        // behind parse time. Once the parser is idle,
                        // every microsecond we hold this batch is
                        // added straight to output latency, and for a
                        // request/response producer (a burst ending
                        // in a query, e.g. frame + cursor position
                        // report) the writer is blocked on a reply to
                        // data sitting in this buffer, so a poll here
                        // would always sleep its full timeout. Deliver
                        // now if the parser is idle, and otherwise arm
                        // the idle wake so it can interrupt our poll
                        // the moment that changes.
                        {
                            pipeline.mutex.lockUncancelable(global.io());
                            defer pipeline.mutex.unlock(global.io());
                            if (pipeline.count == 0) break :gather;
                            pipeline.bridging = true;
                        }

                        const r = posix.poll(
                            &pollfds,
                            bridge_poll_timeout_ms,
                        ) catch |poll_err| {
                            clearBridging(pipeline);
                            log.warn("bridge poll failed err={}", .{poll_err});
                            break :gather;
                        };
                        clearBridging(pipeline);

                        // Quiet for a full timeout means the burst
                        // ended.
                        if (r == 0) break :gather;

                        // On a quit signal we deliver what we have
                        // and stop.
                        if (pollfds[1].revents & posix.POLL.IN != 0) {
                            log.info("read thread got quit signal", .{});
                            fatal = true;
                            break :gather;
                        }

                        // The parse stage went idle: drain the wake
                        // and deliver what we have. The pty may have
                        // data as well, but the next batch can pick
                        // that up; an idle parser means delivery must
                        // not wait.
                        if (pollfds[2].revents & posix.POLL.IN != 0) {
                            var trash: [16]u8 = undefined;
                            while (true) {
                                const drained = posix.read(
                                    pipeline.idle_read_fd,
                                    &trash,
                                ) catch break;
                                if (drained < trash.len) break;
                            }
                            break :gather;
                        }

                        // HUP without IN means no more data is
                        // coming. Deliver and let the outer poll
                        // decide what to do.
                        if (pollfds[0].revents & posix.POLL.IN == 0)
                            break :gather;

                        continue :gather;
                    },

                    // The pty is closed. We're probably gracefully
                    // shutting down.
                    error.NotOpenForReading,
                    error.InputOutput,
                    => {
                        log.info("io gather exiting", .{});
                        fatal = true;
                        break :gather;
                    },

                    else => {
                        log.err("io gather error err={}", .{err});
                        unreachable;
                    },
                };

                // This happens on macOS instead of WouldBlock when the
                // child process dies. Deliver what we have and let the
                // outer poll detect HUP.
                if (n == 0) break :gather;

                total += n;

                // Each refill gap gets a fresh spin budget.
                spins = 0;
            }

            // Publish the batch (if any) to the parse stage and rotate
            // to the next buffer.
            if (total > 0) {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.lens[pipeline.head] = total;
                pipeline.head = (pipeline.head + 1) % buffer_count;
                pipeline.count += 1;
                pipeline.mutex.unlock(global.io());
                pipeline.batch_ready.signal(global.io());
            }

            if (fatal) return;

            // A full buffer means the stream is still hot, so go
            // claim the next buffer without an intervening poll.
            if (total == buffer_capacity) continue;

            // Wait for data. The idle fd is sliced off: the parse
            // stage only writes to it while we're bridging.
            _ = posix.poll(pollfds[0..2], -1) catch |err| {
                log.warn("poll failed on read thread, exiting early err={}", .{err});
                return;
            };

            // If our quit fd is set, we're done.
            if (pollfds[1].revents & posix.POLL.IN != 0) {
                log.info("read thread got quit signal", .{});
                return;
            }

            // If our pty fd is closed, then we're also done with our
            // read thread.
            if (pollfds[0].revents & posix.POLL.HUP != 0) {
                log.info("pty fd closed, read thread exiting", .{});
                return;
            }
        }
    }

    /// Clears the bridging flag armed before a bridge poll, closing
    /// the window in which the parse stage writes idle wakes.
    fn clearBridging(pipeline: *Pipeline) void {
        pipeline.mutex.lockUncancelable(global.io());
        defer pipeline.mutex.unlock(global.io());
        pipeline.bridging = false;
    }

    /// Sets the QoS class of the calling thread for the read pipeline
    /// (macOS only). Both pipeline threads feed content the user is
    /// actively watching, and at default QoS the scheduler may place
    /// them on efficiency cores with wakeup latencies that are large
    /// compared to the ~10us cadence of the pty producer/consumer
    /// dance. Measured on an M4 Max, this results in a 15% throughput
    /// difference (on the change, not 15% total).
    fn setQosClass() void {
        internal_os.macos.setQosClass(.user_initiated) catch |err| {
            log.warn("error setting QoS class err={}", .{err});
        };
    }

    /// Sets the fd to non-blocking mode. Returns false on failure.
    fn setNonblock(fd: posix.fd_t) bool {
        const flags = posix.system.fcntl(fd, posix.F.GETFL);
        if (flags == -1) {
            log.warn("read thread failed to get flags err=E{s}", .{@tagName(posix.errno(-1))});
            return false;
        }

        switch (posix.errno(posix.system.fcntl(
            fd,
            posix.F.SETFL,
            flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
        ))) {
            .SUCCESS => {},
            else => |e| {
                log.warn("read thread failed to set flags err=E{s}", .{@tagName(e)});
                return false;
            },
        }
        return true;
    }

    /// The quit event is owned by the caller, which must keep it open until
    /// this returns.
    fn threadMainWindows(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // Signaled whenever a read completes.
        const read_event = windows.exp.kernel32.CreateEventW(
            null,
            windows.TRUE,
            windows.FALSE,
            null,
        ) orelse {
            log.err(
                "read thread exiting, failed to create event err={}",
                .{windows.GetLastError()},
            );
            return;
        };
        defer _ = windows.exp.kernel32.CloseHandle(read_event);

        // If both are signaled then the wait returns the first, so quit must
        // come first for us to stop while there is still output to read.
        const events = [_]windows.HANDLE{ quit, read_event };

        var buf: [1024]u8 = undefined;
        while (true) {
            var overlapped = std.mem.zeroes(windows.OVERLAPPED);
            overlapped.hEvent = read_event;
            if (windows.exp.kernel32.ReadFile(
                fd,
                &buf,
                buf.len,
                null,
                &overlapped,
            ) == windows.FALSE) switch (windows.GetLastError()) {
                .IO_PENDING => {},
                else => |err| return logReadErrorWindows(err),
            };

            // A read that completed immediately also signals its event, so
            // we always wait. This is the only place we check for quit.
            var n: windows.DWORD = 0;
            const result = windows.exp.kernel32.WaitForMultipleObjects(
                events.len,
                &events,
                windows.FALSE,
                windows.INFINITE,
            );
            if (result != windows.WAIT_OBJECT_0 + 1) {
                const err = windows.GetLastError();

                // The read uses our stack so it must end before we return.
                // It doesn't matter whether it is canceled or completes.
                _ = windows.exp.kernel32.CancelIoEx(fd, &overlapped);
                _ = windows.exp.kernel32.GetOverlappedResult(fd, &overlapped, &n, windows.TRUE);

                if (result == windows.WAIT_OBJECT_0) {
                    log.info("read thread got quit signal", .{});
                } else {
                    log.err("read thread exiting, wait failed err={}", .{err});
                }
                return;
            }

            if (windows.exp.kernel32.GetOverlappedResult(
                fd,
                &overlapped,
                &n,
                windows.FALSE,
            ) == windows.FALSE) return logReadErrorWindows(windows.GetLastError());

            @call(.always_inline, termio.Termio.processOutput, .{ io, buf[0..n] });

            // See threadMainPosix: hand the renderer state mutex
            // off if the renderer is waiting, since this loop
            // would otherwise starve it under heavy output.
            io.renderer_state.yieldToDemand(global.io());
        }
    }

    /// Log the error that ended the read thread, unless it only means that
    /// the other end of the pty is closed.
    fn logReadErrorWindows(err: windows.Win32Error) void {
        switch (err) {
            .BROKEN_PIPE, .HANDLE_EOF => {},
            else => log.err("read thread exiting, read failed err={}", .{err}),
        }
    }
};

/// Builds the argv array for the process we should exec for the
/// configured command. This isn't as straightforward as it seems since
/// we deal with shell-wrapping, macOS login shells, etc.
///
/// The passwdpkg comptime argument is expected to have a single function
/// `get(Allocator)` that returns a passwd entry. This is used by macOS
/// to determine the username and home directory for the login shell.
/// It is unused on other platforms.
///
/// Memory ownership:
///
/// The allocator should be an arena, since the returned value may or
/// may not be allocated and args may or may not be allocated (or copied).
/// Pointers in the return value may point to pointers in the command
/// struct.
fn execCommand(
    alloc: Allocator,
    command: configpkg.Command,
    comptime passwdpkg: type,
) (Allocator.Error || error{SystemError})![]const [:0]const u8 {
    // If we're on macOS, we have to use `login(1)` to get all of
    // the proper environment variables set, a login shell, and proper
    // hushlogin behavior.
    if (comptime builtin.target.os.tag.isDarwin()) darwin: {
        const passwd = passwdpkg.get(alloc) catch |err| {
            log.warn("failed to read passwd, not using a login shell err={}", .{err});
            break :darwin;
        };

        const username = passwd.name orelse {
            log.warn("failed to get username, not using a login shell", .{});
            break :darwin;
        };

        const hush = if (passwd.home) |home| hush: {
            var dir = std.Io.Dir.openDirAbsolute(global.io(), home, .{}) catch |err| {
                log.warn(
                    "failed to open home dir, not checking for hushlogin err={}",
                    .{err},
                );
                break :hush false;
            };
            defer dir.close(global.io());

            break :hush if (dir.access(global.io(), ".hushlogin", .{})) true else |_| false;
        } else false;

        // If we made it this far we're going to start building
        // the actual command.
        var args: std.ArrayList([:0]const u8) = try .initCapacity(
            alloc,

            // This capacity is chosen based on what we'd need to
            // execute a shell command (very common). We can/will
            // grow if necessary for a longer command (uncommon).
            9,
        );
        defer args.deinit(alloc);

        // The reason for executing login this way is unclear. This
        // comment will attempt to explain but prepare for a truly
        // unhinged reality.
        //
        // The first major issue is that on macOS, a lot of users
        // put shell configurations in ~/.bash_profile instead of
        // ~/.bashrc (or equivalent for another shell). This file is only
        // loaded for a login shell so macOS users expect all their terminals
        // to be login shells. No other platform behaves this way and its
        // totally braindead but somehow the entire dev community on
        // macOS has cargo culted their way to this reality so we have to
        // do it...
        //
        // To get a login shell, you COULD just prepend argv0 with a `-`
        // but that doesn't fully work because `getlogin()` C API will
        // return the wrong value, SHELL won't be set, and various
        // other login behaviors that macOS users expect.
        //
        // The proper way is to use `login(1)`. But login(1) forces
        // the working directory to change to the home directory,
        // which we may not want. If we specify "-l" then we can avoid
        // this behavior but now the shell isn't a login shell.
        //
        // There is another issue: `login(1)` on macOS 14.3 and earlier
        // checked for ".hushlogin" in the working directory. This means
        // that if we specify "-l" then we won't get hushlogin honored
        // if its in the home directory (which is standard). To get
        // around this, we check for hushlogin ourselves and if present
        // specify the "-q" flag to login(1).
        //
        // So to get all the behaviors we want, we specify "-l" but
        // execute "bash" (which is built-in to macOS). We then use
        // the bash builtin "exec" to replace the process with a login
        // shell ("-l" on exec) with the command we really want.
        //
        // We use "bash" instead of other shells that ship with macOS
        // because as of macOS Sonoma, we found with a microbenchmark
        // that bash can `exec` into the desired command ~2x faster
        // than zsh.
        //
        // To figure out a lot of this logic I read the login.c
        // source code in the OSS distribution Apple provides for
        // macOS.
        //
        // Awesome.
        try args.append(alloc, "/usr/bin/login");
        if (hush) try args.append(alloc, "-q");
        try args.append(alloc, "-flp");
        try args.append(alloc, username);

        switch (command) {
            // Direct args can be passed directly to login, since
            // login uses execvp we don't need to worry about PATH
            // searching.
            .direct => |v| try args.appendSlice(alloc, v),

            .shell => |v| {
                // Use "exec" to replace the bash process with
                // our intended command so we don't have a parent
                // process hanging around.
                const cmd = try alloc.printSentinel(
                    "exec -l {s}",
                    .{v},
                    0,
                );

                // We execute bash with "--noprofile --norc" so that it doesn't
                // load startup files so that (1) our shell integration doesn't
                // break and (2) user configuration doesn't mess this process
                // up.
                try args.append(alloc, "/bin/bash");
                try args.append(alloc, "--noprofile");
                try args.append(alloc, "--norc");
                try args.append(alloc, "-c");
                try args.append(alloc, cmd);
            },
        }

        return try args.toOwnedSlice(alloc);
    }

    return switch (command) {
        // We need to clone the command since there's no guarantee the config remains valid.
        .direct => (try command.clone(alloc)).direct,

        .shell => |v| shell: {
            var args: std.ArrayList([:0]const u8) = try .initCapacity(alloc, 4);
            defer args.deinit(alloc);

            if (comptime builtin.target.os.tag == .windows) {
                // On Windows we run the shell value directly rather than
                // wrapping in `cmd.exe /C <shell>`. An intermediate cmd
                // process is wasteful for the common case (`wsl ~`,
                // `pwsh -NoLogo`, etc.) and has visible side effects
                // (extra process in the tree, per-process cmd AutoRun
                // state not reaching the user's actual shell).
                //
                // Values with arguments are split on whitespace. This
                // does not honor Windows CLI quoting rules; users who
                // need quoted arguments should use the direct command
                // form, which takes an argv array as-is.
                //
                // Note we don't free any of the memory below since it is
                // allocated in the arena.
                if (std.mem.indexOfAny(u8, v, " \t") == null) {
                    // No arguments. If the shell is literally "cmd.exe"
                    // (the default), resolve via %COMSPEC% which is the
                    // documented path to the current command processor.
                    // Other values are passed as-is and resolved by
                    // `internal_os.path.expand` in Command.startWindows.
                    const argv0 = if (std.ascii.eqlIgnoreCase(v, "cmd.exe"))
                        global.environ().getAlloc(alloc, "COMSPEC") catch
                            try alloc.dupe(u8, v)
                    else
                        try alloc.dupe(u8, v);
                    try args.append(alloc, try alloc.dupeSentinel(u8, argv0, 0));
                } else {
                    var it = std.mem.tokenizeAny(u8, v, " \t");
                    while (it.next()) |tok| {
                        try args.append(alloc, try alloc.dupeSentinel(u8, tok, 0));
                    }
                }
                break :shell try args.toOwnedSlice(alloc);
            } else {
                // We run our shell wrapped in `/bin/sh` so that we don't have
                // to parse the command line ourselves if it has arguments.
                // Additionally, some environments (NixOS, I found) use /bin/sh
                // to setup some environment variables that are important to
                // have set.
                try args.append(alloc, "/bin/sh");
                if (internal_os.isFlatpak()) try args.append(alloc, "-l");
                try args.append(alloc, "-c");
            }

            try args.append(alloc, v);
            break :shell try args.toOwnedSlice(alloc);
        },
    };
}

/// Append a value to an environment variable such as PATH.
/// The returned value is always allocated so it must be freed.
fn appendEnv(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    // If there is no prior value, we return it as-is
    if (current.len == 0) return try alloc.dupe(u8, value);

    // Otherwise we must prefix.
    return try appendEnvAlways(alloc, current, value);
}

/// Always append value to environment, even when it is empty.
/// This is useful because some env vars (like MANPATH) want there
/// to be an empty prefix to preserve existing values.
///
/// The returned value is always allocated so it must be freed.
fn appendEnvAlways(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    return try alloc.print("{s}{c}{s}", .{
        current,
        std.fs.path.delimiter,
        value,
    });
}

/// Get information about the process(es) running within the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Exec, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.subprocess.getProcessInfo(info);
}

test "execCommand darwin: shell command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "foo bar baz" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(8, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "/bin/bash");
    try testing.expectEqualStrings(result[4], "--noprofile");
    try testing.expectEqualStrings(result[5], "--norc");
    try testing.expectEqualStrings(result[6], "-c");
    try testing.expectEqualStrings(result[7], "exec -l foo bar baz");
}

test "execCommand darwin: direct command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "foo",
        "bar baz",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(5, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "foo");
    try testing.expectEqualStrings(result[4], "bar baz");
}

test "execCommand: shell command, empty passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Empty passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return .{};
            }
        },
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: shell command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Failed passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return error.Fail;
            }
        },
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: direct command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand: direct command, config freed" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var command_arena = ArenaAllocator.init(testing.allocator);
    const command_alloc = command_arena.allocator();
    const command = try (configpkg.Command{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }).clone(command_alloc);

    const result = try execCommand(alloc, command, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    command_arena.deinit();

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand windows: bare cmd.exe resolves via COMSPEC" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "cmd.exe" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(1, result.len);

    // Expect COMSPEC if available, otherwise the documented fallback.
    const expected = testing.environ.getAlloc(alloc, "COMSPEC") catch
        try alloc.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
    try testing.expectEqualStrings(expected, result[0]);
}

test "execCommand windows: bare non-cmd shell is passed through" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "pwsh.exe" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(1, result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
}

test "execCommand windows: shell with args is split on whitespace" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "wsl ~" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings("wsl", result[0]);
    try testing.expectEqualStrings("~", result[1]);
}

test "execCommand windows: direct command is passed through unchanged" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "C:\\tools\\foo.exe",
        "arg with spaces",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings("C:\\tools\\foo.exe", result[0]);
    try testing.expectEqualStrings("arg with spaces", result[1]);
}

// Variables that another terminal set for its own programs must not reach
// the programs Ghostty starts.
test "init removes inherited terminal variables" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();

    var env: EnvMap = .init(alloc);
    {
        errdefer env.deinit();
        try env.put("VTE_VERSION", "7600");
        try env.put("OSC7577_TOKEN", "secret");
    }

    var exec = try init(alloc, .{
        .env = env,
        .resources_dir = null,
        .term = "xterm-ghostty",
        .rt_pre_exec_info = .init(&config),
        .rt_post_fork_info = .init(&config),
    });
    defer exec.deinit();

    const result = exec.subprocess.env.?;
    try testing.expect(result.get("VTE_VERSION") == null);
    try testing.expect(result.get("OSC7577_TOKEN") == null);
}

test "init frees the env when it fails" {
    const testing = std.testing;

    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();

    const Run = struct {
        fn initWithEnv(alloc: Allocator, cfg: *const configpkg.Config) !void {
            var env: EnvMap = .init(alloc);
            {
                errdefer env.deinit();
                try env.put("HOME", "/home/ghostty");
                try env.put("SHELL", "/bin/sh");
            }

            // The env is not freed here once init has it: the failing
            // allocator reports it as a leak unless init freed it.
            var exec = try init(alloc, .{
                .env = env,
                .resources_dir = null,
                .term = "xterm-ghostty",
                .rt_pre_exec_info = .init(cfg),
                .rt_post_fork_info = .init(cfg),
            });
            exec.deinit();
        }
    };

    // Fail each allocation in turn, while building the env and inside init,
    // as std.testing.checkAllAllocationFailures does. That function cannot
    // be used directly: init deliberately falls back to a basic shell when
    // building the command fails, so some runs succeed despite the failure.
    // Every run must still free all it allocated.
    const count = count: {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        try Run.initWithEnv(failing.allocator(), &config);
        break :count failing.alloc_index;
    };
    for (0..count) |fail_index| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        Run.initWithEnv(failing.allocator(), &config) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

/// A thread for things that may hang, so that a hang fails the test instead of
/// blocking the whole run.
const TestThread = struct {
    /// This is far more than needed so that only a hang exceeds it.
    const timeout_ms = 15 * std.time.ms_per_s;

    thr: std.Thread,
    finished: std.Io.Event,

    fn spawn(comptime f: anytype, args: anytype) !*TestThread {
        const main = struct {
            fn main(t: *TestThread, a: @TypeOf(args)) void {
                @call(.auto, f, a);
                t.finished.set(std.testing.io);
            }
        }.main;

        const self = try std.testing.allocator.create(TestThread);
        errdefer std.testing.allocator.destroy(self);
        self.finished = .unset;
        self.thr = try .spawn(.{}, main, .{ self, args });
        return self;
    }

    /// Wait for the thread to finish. If it hangs then this fails and leaves
    /// the thread, and everything it uses, behind.
    fn join(self: *TestThread) !void {
        const deadline: std.Io.Timeout = (std.Io.Timeout{ .duration = .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        } }).toDeadline(std.testing.io);
        while (!self.finished.isSet()) {
            self.finished.waitTimeout(std.testing.io, deadline) catch |err| switch (err) {
                // This is also returned for spurious wakeups.
                error.Timeout => if (deadline.toDurationFromNow(std.testing.io).?.raw.toMilliseconds() <= 0)
                    return error.Hang,
                else => return err,
            };
        }
        self.thr.join();
        std.testing.allocator.destroy(self);
    }

    fn run(comptime f: anytype, args: anytype) !void {
        const self = try spawn(f, args);
        try self.join();
    }
};

/// A termio running a real command in a real ConPTY, without a window or a
/// renderer, for the tests that open and close it. It is opened and closed
/// with the same threads and messages as a surface.
const TestTermio = if (builtin.target.os.tag != .windows) void else struct {
    const Surface = @import("../Surface.zig");
    const App = @import("../App.zig");

    const timeout_ms = TestThread.timeout_ms;

    alloc: Allocator,
    config: configpkg.Config,
    rt_app: apprt.App,
    app_mailbox: *App.Mailbox.Queue,
    surface: Surface,
    renderer_wakeup: xev.Async,
    renderer_mailbox: *renderer.Thread.Mailbox,
    renderer_mutex: std.Io.Mutex,
    renderer_state: renderer.State,
    io: termio.Termio,
    io_thread: termio.Thread,

    /// Runs io_thread. Only set by open.
    thr: *TestThread,

    fn create(command: [:0]const u8) !*TestTermio {
        const alloc = std.testing.allocator;

        const self = try alloc.create(TestTermio);
        errdefer alloc.destroy(self);
        self.alloc = alloc;
        self.rt_app = switch (build_config.app_runtime) {
            // Only used to wake it up, which does nothing without a window.
            .win32 => .{ .core_app = undefined, .config = undefined },
            else => .{},
        };
        self.renderer_mutex = .init;

        // Messages only carry the id of the surface.
        self.surface = undefined;
        self.surface.id = 1;

        self.config = try .default(alloc);
        errdefer self.config.deinit();
        self.app_mailbox = try .create(alloc);
        errdefer self.app_mailbox.destroy(alloc);
        self.renderer_mailbox = try .create(alloc);
        errdefer self.renderer_mailbox.destroy(alloc);
        self.renderer_wakeup = try .init();
        errdefer self.renderer_wakeup.deinit();
        self.renderer_state = .{
            .mutex = &self.renderer_mutex,
            .terminal = &self.io.terminal,
        };
        self.io_thread = try .init(alloc);
        errdefer self.io_thread.deinit();

        var exec = try init(alloc, .{
            .command = .{ .shell = command },
            .env = try global.environMap(),
            .shell_integration = .none,
            .resources_dir = null,
            .term = "xterm-ghostty",
            .rt_pre_exec_info = .init(&self.config),
            .rt_post_fork_info = .init(&self.config),
        });
        errdefer exec.deinit();
        var mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer mailbox.deinit(alloc);
        var io_config = try termio.Termio.DerivedConfig.init(alloc, &self.config, .{});
        errdefer io_config.deinit();

        try termio.Termio.init(&self.io, alloc, .{
            .size = .{
                .screen = .{ .width = 800, .height = 480 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            },
            .full_config = &self.config,
            .config = io_config,
            .backend = .{ .exec = exec },
            .mailbox = mailbox,
            .renderer_state = &self.renderer_state,
            .renderer_wakeup = &self.renderer_wakeup,
            .renderer_mailbox = self.renderer_mailbox,
            .surface_mailbox = .{
                .surface = &self.surface,
                .app = .{ .rt_app = &self.rt_app, .mailbox = self.app_mailbox },
            },
        });

        return self;
    }

    /// No thread may be using this anymore.
    fn destroy(self: *TestTermio) void {
        const alloc = self.alloc;
        self.io.deinit();
        self.io_thread.deinit();
        self.renderer_wakeup.deinit();
        self.renderer_mailbox.destroy(alloc);
        self.app_mailbox.destroy(alloc);
        self.config.deinit();
        alloc.destroy(self);
    }

    fn open(command: [:0]const u8) !*TestTermio {
        const self = try create(command);
        errdefer self.destroy();
        self.thr = try .spawn(termio.Thread.threadMain, .{ &self.io_thread, &self.io });
        return self;
    }

    fn requestClose(self: *TestTermio) !void {
        try self.io_thread.stop.notify();
    }

    fn close(self: *TestTermio) !void {
        try self.requestClose();
        try self.thr.join();
        try TestThread.run(destroy, .{self});
    }

    /// Wait until the screen contains the given text.
    fn waitForText(self: *TestTermio, text: []const u8) !void {
        var waited: usize = 0;
        while (waited < timeout_ms) : (waited += 10) {
            {
                self.renderer_state.lockDemand(std.testing.io);
                defer self.renderer_state.unlockDemand(std.testing.io);
                const screen = try self.io.terminal.plainString(self.alloc);
                defer self.alloc.free(screen);
                if (std.mem.indexOf(u8, screen, text) != null) return;
            }
            try sleep(10);
        }
        return error.TextNotShown;
    }

    /// Wait until the surface is told that the command exited.
    fn waitForChildExit(self: *TestTermio) !void {
        var waited: usize = 0;
        while (waited < timeout_ms) : (waited += 10) {
            while (self.app_mailbox.pop(std.testing.io)) |msg| {
                if (msg == .surface_message and
                    msg.surface_message.message == .child_exited) return;
            }
            try sleep(10);
        }
        return error.ChildDidNotExit;
    }

    fn sleep(ms: i64) !void {
        try std.Io.sleep(std.testing.io, .fromMilliseconds(ms), .awake);
    }
};

test "windows: output wakes up the renderer" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var loop: xev.Loop = try .init(.{});
    defer loop.deinit();

    const t: *TestTermio = try .open("cmd.exe");
    var woken = false;
    var completion: xev.Completion = undefined;
    t.renderer_wakeup.wait(&loop, &completion, bool, &woken, struct {
        fn callback(
            woken_: ?*bool,
            _: *xev.Loop,
            _: *xev.Completion,
            _: xev.Async.WaitError!void,
        ) xev.CallbackAction {
            woken_.?.* = true;
            return .disarm;
        }
    }.callback);

    var waited: usize = 0;
    while (!woken and waited < TestTermio.timeout_ms) : (waited += 10) {
        try loop.run(.no_wait);
        try TestTermio.sleep(10);
    }
    try t.close();
    try std.testing.expect(woken);
}

test "windows: closes while waiting for output" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const t: *TestTermio = try .open("cmd.exe");
    try t.waitForText(">");
    // The prompt is the last output, so the read thread goes back to waiting.
    try TestTermio.sleep(200);
    try t.close();
}

test "windows: closes while output is flooding" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const t: *TestTermio = try .open("cmd.exe /c dir /s C:\\Windows");
    // The rest of the output depends on the language of Windows.
    try t.waitForText(":\\Windows");

    // Close while the read thread is held up processing output, so that it
    // has no read in progress that could be interrupted.
    {
        t.renderer_state.lockDemand(std.testing.io);
        defer t.renderer_state.unlockDemand(std.testing.io);
        try TestTermio.sleep(100);
        try t.requestClose();
        try TestTermio.sleep(100);
    }
    try t.close();
}

test "windows: closes after the shell exited by itself" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const t: *TestTermio = try .open("cmd.exe /c exit");
    try t.waitForChildExit();
    try t.close();
}

test "windows: read thread ends when the pty is closed first" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const kernel32 = windows.exp.kernel32;

    const t: *TestTermio = try .create("cmd.exe");
    const subprocess = &t.io.backend.exec.subprocess;
    const fds = try subprocess.start(t.alloc);

    // This is never signaled, so only the closed pty can end the thread.
    const quit = kernel32.CreateEventW(null, windows.TRUE, windows.FALSE, null).?;
    const read_thread: *TestThread = try .spawn(
        ReadThread.threadMainWindows,
        .{ fds.read, &t.io, quit },
    );
    try t.waitForText(">");

    try TestThread.run(Subprocess.stop, .{subprocess});
    const pty = subprocess.pty.?;
    subprocess.pty = null;
    _ = kernel32.CloseHandle(pty.in_pipe_pty);
    _ = kernel32.CloseHandle(pty.out_pipe_pty);
    try TestThread.run(kernel32.ClosePseudoConsole, .{pty.pseudo_console});
    try read_thread.join();

    _ = kernel32.CloseHandle(pty.in_pipe);
    _ = kernel32.CloseHandle(pty.out_pipe);
    _ = kernel32.CloseHandle(quit);
    try TestThread.run(TestTermio.destroy, .{t});
}

test "windows: opening and closing repeatedly doesn't leak handles" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const cycle = struct {
        fn cycle(i: usize) !void {
            const t: *TestTermio = try .open(switch (i % 3) {
                0 => "cmd.exe",
                1 => "cmd.exe /c dir /s C:\\Windows",
                else => "cmd.exe /c exit",
            });
            switch (i % 3) {
                0 => try t.waitForText(">"),
                1 => try TestTermio.sleep(@intCast(i)),
                else => try t.waitForChildExit(),
            }
            try t.close();
        }
    }.cycle;
    const handleCount = struct {
        fn handleCount() !windows.DWORD {
            var count: windows.DWORD = 0;
            if (windows.exp.kernel32.GetProcessHandleCount(
                windows.GetCurrentProcess(),
                &count,
            ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());
            return count;
        }
    }.handleCount;

    // Some handles are created once and then kept, so don't count those.
    for (0..6) |i| try cycle(i);

    const before = try handleCount();
    for (0..30) |i| try cycle(i);
    const after = try handleCount();
    if (after > before) {
        std.debug.print("handles before={} after={}\n", .{ before, after });
        return error.HandlesLeaked;
    }
}
