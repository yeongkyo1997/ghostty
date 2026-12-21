// Probe for the decision in "Windows에서 pty 읽기 스레드를 종료하는 방식" (#12):
// out pipe = named pipe + FILE_FLAG_OVERLAPPED, read thread waits on
// {quit event, read-completion event}; quit wins; the thread cancels and
// reaps its own pending read. Not for merge.
//
// Build: zig build-exe overlapped.zig -target x86_64-windows-msvc
//        zig build-exe overlapped.zig -target x86_64-windows-gnu
// Modes (env MODE): idle | busy | childexit | ptyfirst | stress (N via env N, default 1000)
const std = @import("std");

const HANDLE = *anyopaque;
const BOOL = i32;
const DWORD = u32;
const TRUE: BOOL = 1;
const FALSE: BOOL = 0;
const INFINITE: DWORD = 0xFFFFFFFF;

const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: DWORD = 0,
    OffsetHigh: DWORD = 0,
    hEvent: ?HANDLE = null,
};

extern "kernel32" fn CreatePipe(r: *HANDLE, w: *HANDLE, sa: ?*anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: DWORD, pipe_mode: DWORD, max: DWORD, out_size: DWORD, in_size: DWORD, timeout: DWORD, sa: ?*anyopaque) callconv(.winapi) HANDLE;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disp: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, read: ?*DWORD, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn GetOverlappedResult(h: HANDLE, ov: *OVERLAPPED, n: *DWORD, wait: BOOL) callconv(.winapi) BOOL;
extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForMultipleObjects(n: DWORD, hs: [*]const HANDLE, all: BOOL, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
extern "kernel32" fn GetProcessHandleCount(h: HANDLE, n: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetEnvironmentVariableA(name: [*:0]const u8, buf: [*]u8, n: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CreatePseudoConsole(size: u32, in: HANDLE, out: HANDLE, flags: DWORD, hpc: *HANDLE) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(hpc: HANDLE) callconv(.winapi) void;
extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: DWORD, flags: DWORD, size: *usize) callconv(.winapi) BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: DWORD, attr: usize, val: *const anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: DWORD, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *anyopaque, pi: *ProcessInfo) callconv(.winapi) BOOL;

const StartupInfoW = extern struct {
    cb: DWORD,
    lpReserved: ?*anyopaque = null,
    lpDesktop: ?*anyopaque = null,
    lpTitle: ?*anyopaque = null,
    dwX: DWORD = 0, dwY: DWORD = 0, dwXSize: DWORD = 0, dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0, dwYCountChars: DWORD = 0, dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*anyopaque = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};
const StartupInfoExW = extern struct { si: StartupInfoW, attrs: *anyopaque };
const ProcessInfo = extern struct { hProcess: HANDLE, hThread: HANDLE, pid: DWORD, tid: DWORD };

const ERROR_HANDLE_EOF = 38;
const ERROR_BROKEN_PIPE = 109;
const ERROR_OPERATION_ABORTED = 995;
const ERROR_IO_PENDING = 997;

const Outcome = enum(u32) { running = 0, quit = 1, err = 2, eof = 3 };

const Shared = struct {
    outcome: std.atomic.Value(u32) = .init(0),
    reads: std.atomic.Value(u32) = .init(0),
    slow_ms: DWORD = 0,
    verbose: bool = true,
};

// The loop planned for threadMainWindows.
fn readThread(fd: HANDLE, quit: HANDLE, sh: *Shared) void {
    var ov: OVERLAPPED = .{ .hEvent = CreateEventW(null, TRUE, FALSE, null) orelse {
        sh.outcome.store(@intFromEnum(Outcome.err), .seq_cst);
        return;
    } };
    defer _ = CloseHandle(ov.hEvent.?);

    var buf: [1024]u8 = undefined;
    while (true) {
        // Start the read. Sync completion also signals ov.hEvent, so we
        // always go through the wait below: that is where quit is seen.
        if (ReadFile(fd, &buf, buf.len, null, &ov) == FALSE) {
            const err = GetLastError();
            if (err != ERROR_IO_PENDING) return finish(sh, err);
        }

        // quit first: if both are signaled, quit wins.
        const handles = [_]HANDLE{ quit, ov.hEvent.? };
        const r = WaitForMultipleObjects(handles.len, &handles, FALSE, INFINITE);
        var n: DWORD = 0;
        if (r == 0) {
            // Cancel and reap our own pending read before buf goes away.
            _ = CancelIoEx(fd, &ov);
            _ = GetOverlappedResult(fd, &ov, &n, TRUE); // OPERATION_ABORTED or done: drop it
            if (sh.verbose) std.debug.print("  thread: quit event, exiting\n", .{});
            sh.outcome.store(@intFromEnum(Outcome.quit), .seq_cst);
            return;
        }
        if (r != 1) return finish(sh, GetLastError());
        if (GetOverlappedResult(fd, &ov, &n, FALSE) == FALSE) return finish(sh, GetLastError());

        _ = sh.reads.fetchAdd(1, .seq_cst);
        if (sh.slow_ms > 0) Sleep(sh.slow_ms); // processOutput stand-in
    }
}

fn finish(sh: *Shared, err: DWORD) void {
    const o: Outcome = switch (err) {
        ERROR_BROKEN_PIPE, ERROR_HANDLE_EOF => .eof,
        else => .err,
    };
    if (sh.verbose) std.debug.print("  thread: read ended err={d} -> {s}\n", .{ err, @tagName(o) });
    sh.outcome.store(@intFromEnum(o), .seq_cst);
}

fn envIs(name: [*:0]const u8, want: []const u8) bool {
    var b: [64]u8 = undefined;
    const n = GetEnvironmentVariableA(name, &b, b.len);
    return n == want.len and std.mem.eql(u8, b[0..n], want);
}

fn envInt(name: [*:0]const u8, default: u32) u32 {
    var b: [32]u8 = undefined;
    const n = GetEnvironmentVariableA(name, &b, b.len);
    if (n == 0 or n >= b.len) return default;
    return std.fmt.parseInt(u32, b[0..n], 10) catch default;
}

var pipe_counter: u32 = 0;

const Pty = struct {
    in_pipe: HANDLE,
    in_pipe_pty: HANDLE,
    out_pipe: HANDLE,
    out_pipe_pty: HANDLE,
    hpc: HANDLE,

    fn open() ?Pty {
        var p: Pty = undefined;
        if (CreatePipe(&p.in_pipe_pty, &p.in_pipe, null, 0) == FALSE) return null;

        var name8: [128]u8 = undefined;
        const name = std.fmt.bufPrint(&name8, "\\\\.\\pipe\\LOCAL\\ghostty-probe-{d}-{d}", .{ GetCurrentProcessId(), pipe_counter }) catch return null;
        pipe_counter += 1;
        var name16: [128:0]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&name16, name) catch return null;
        name16[len] = 0;
        const w = name16[0..len :0];

        // PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED
        p.out_pipe = CreateNamedPipeW(w.ptr, 0x1 | 0x00080000 | 0x40000000, 0, 1, 4096, 4096, 0, null);
        if (@intFromPtr(p.out_pipe) == std.math.maxInt(usize)) {
            std.debug.print("CreateNamedPipeW err {d}\n", .{GetLastError()});
            return null;
        }
        // GENERIC_WRITE, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL (sync)
        p.out_pipe_pty = CreateFileW(w.ptr, 0x40000000, 0, null, 3, 0x80, null);
        if (@intFromPtr(p.out_pipe_pty) == std.math.maxInt(usize)) {
            std.debug.print("CreateFileW err {d}\n", .{GetLastError()});
            return null;
        }
        const hr = CreatePseudoConsole((25 << 16) | 80, p.in_pipe_pty, p.out_pipe_pty, 0, &p.hpc);
        if (hr != 0) {
            std.debug.print("CreatePseudoConsole hr={x}\n", .{hr});
            return null;
        }
        return p;
    }

    // Same order as src/pty.zig Pty.deinit (out_pipe closed before ClosePseudoConsole).
    fn deinit(p: *Pty) void {
        _ = CloseHandle(p.in_pipe_pty);
        _ = CloseHandle(p.in_pipe);
        _ = CloseHandle(p.out_pipe_pty);
        _ = CloseHandle(p.out_pipe);
        ClosePseudoConsole(p.hpc);
    }
};

fn spawn(pty: *Pty, cmd_str: []const u8, attr_mem: []u8) ?ProcessInfo {
    var size: usize = attr_mem.len;
    const list: *anyopaque = @ptrCast(attr_mem.ptr);
    if (InitializeProcThreadAttributeList(list, 1, 0, &size) == FALSE) return null;
    defer DeleteProcThreadAttributeList(list);
    if (UpdateProcThreadAttribute(list, 0, 0x00020016, pty.hpc, @sizeOf(HANDLE), null, null) == FALSE) return null;
    var si: StartupInfoExW = .{ .si = .{ .cb = @sizeOf(StartupInfoExW), .dwFlags = 0x100 }, .attrs = list };
    var cmd_buf: [128:0]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&cmd_buf, cmd_str) catch return null;
    cmd_buf[len] = 0;
    var pi: ProcessInfo = undefined;
    if (CreateProcessW(null, cmd_buf[0..len :0], null, null, FALSE, 0x00080000, null, null, &si, &pi) == FALSE) {
        std.debug.print("CreateProcessW err {d}\n", .{GetLastError()});
        return null;
    }
    return pi;
}

const Mode = enum { idle, busy, childexit, ptyfirst };

/// One surface lifetime. Returns the outcome seen within 3 s of quit.
fn once(mode: Mode, delay_ms: DWORD, verbose: bool, attr_mem: []u8) ?Outcome {
    var pty = Pty.open() orelse return null;
    const cmd: []const u8 = switch (mode) {
        .idle, .ptyfirst => "cmd.exe",
        .busy => "cmd.exe /c dir /s C:\\Windows",
        .childexit => "cmd.exe /c exit",
    };
    const pi = spawn(&pty, cmd, attr_mem) orelse return null;
    const quit = CreateEventW(null, TRUE, FALSE, null) orelse return null;

    var sh: Shared = .{ .verbose = verbose, .slow_ms = if (mode == .busy and verbose) 500 else 0 };
    const t = std.Thread.spawn(.{}, readThread, .{ pty.out_pipe, quit, &sh }) catch return null;

    switch (mode) {
        .idle => {
            while (sh.reads.load(.seq_cst) == 0) Sleep(10);
            Sleep(500); // parked in WaitForMultipleObjects with a pending read
        },
        .busy => {
            if (verbose) {
                while (sh.reads.load(.seq_cst) == 0) Sleep(10);
                Sleep(100); // inside the 500 ms "processOutput"
            } else Sleep(delay_ms);
        },
        .childexit => {
            Sleep(2000);
            if (verbose) std.debug.print("  main: child exited on its own, outcome={d} (0 = still waiting, as decided)\n", .{sh.outcome.load(.seq_cst)});
        },
        .ptyfirst => {
            while (sh.reads.load(.seq_cst) == 0) Sleep(10);
            _ = TerminateProcess(pi.hProcess, 0);
            _ = CloseHandle(pty.out_pipe_pty);
            ClosePseudoConsole(pty.hpc);
            var waited: u32 = 0;
            while (sh.outcome.load(.seq_cst) == 0 and waited < 3000) : (waited += 10) Sleep(10);
            const o: Outcome = @enumFromInt(sh.outcome.load(.seq_cst));
            if (o != .running) t.join();
            return o;
        },
    }

    // === planned threadExit: stop() -> SetEvent(quit) -> join ===
    _ = TerminateProcess(pi.hProcess, 0);
    _ = SetEvent(quit);
    var waited: u32 = 0;
    while (sh.outcome.load(.seq_cst) == 0 and waited < 3000) : (waited += 5) Sleep(5);
    const o: Outcome = @enumFromInt(sh.outcome.load(.seq_cst));
    if (o == .running) return o; // would hang: leave the thread, report
    t.join();

    // === ThreadData.deinit / Subprocess.deinit ===
    _ = CloseHandle(quit);
    pty.deinit();
    _ = WaitForSingleObject(pi.hProcess, INFINITE);
    _ = CloseHandle(pi.hProcess);
    _ = CloseHandle(pi.hThread);
    return o;
}

fn handleCount() DWORD {
    var n: DWORD = 0;
    _ = GetProcessHandleCount(GetCurrentProcess(), &n);
    return n;
}

pub fn main() void {
    var attr_buf: [256]u8 align(16) = undefined;
    var need: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &need);
    if (need > attr_buf.len) return;
    const attr_mem = attr_buf[0..need];

    if (envIs("MODE", "stress")) {
        const n = envInt("N", 1000);
        // warm-up so lazily-created handles (console, loader) are counted in the baseline
        _ = once(.busy, 20, false, attr_mem);
        _ = once(.idle, 0, false, attr_mem);
        const before = handleCount();
        var counts: [4]u32 = @splat(0);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const mode: Mode = if (i % 4 == 3) .idle else .busy;
            const o = once(mode, (i * 37) % 60, false, attr_mem) orelse {
                std.debug.print("iteration {d}: setup failed\n", .{i});
                return;
            };
            counts[@intFromEnum(o)] += 1;
            if (o == .running) {
                std.debug.print("RESULT: HANG at iteration {d}\n", .{i});
                std.process.exit(1);
            }
        }
        const after = handleCount();
        std.debug.print("RESULT: {d} iterations, quit={d} err={d} eof={d}, handles before={d} after={d}\n", .{ n, counts[1], counts[2], counts[3], before, after });
        std.process.exit(0);
    }

    const mode: Mode = if (envIs("MODE", "busy")) .busy else if (envIs("MODE", "childexit")) .childexit else if (envIs("MODE", "ptyfirst")) .ptyfirst else .idle;
    const o = once(mode, 0, true, attr_mem) orelse {
        std.debug.print("setup failed\n", .{});
        std.process.exit(1);
    };
    std.debug.print("RESULT: mode={s} outcome={s}\n", .{ @tagName(mode), @tagName(o) });
    std.process.exit(0);
}
