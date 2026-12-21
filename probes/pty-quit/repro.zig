const std = @import("std");

const HANDLE = *anyopaque;
const BOOL = i32;
const DWORD = u32;

extern "kernel32" fn CreatePipe(r: *HANDLE, w: *HANDLE, sa: ?*anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, read: ?*DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, written: ?*DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn PeekNamedPipe(h: HANDLE, buf: ?*anyopaque, n: DWORD, read: ?*DWORD, avail: ?*DWORD, left: ?*DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetEnvironmentVariableA(name: [*:0]const u8, buf: [*]u8, n: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CreatePseudoConsole(size: u32, in: HANDLE, out: HANDLE, flags: DWORD, hpc: *HANDLE) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(hpc: HANDLE) callconv(.winapi) void;
extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: DWORD, flags: DWORD, size: *usize) callconv(.winapi) BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: DWORD, attr: usize, val: *const anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: DWORD, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *anyopaque, pi: *ProcessInfo) callconv(.winapi) BOOL;
extern "c" fn write(fd: HANDLE, buf: [*]const u8, n: usize) isize;
extern "c" fn _errno() *c_int;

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

var done = std.atomic.Value(u32).init(0);
var reads = std.atomic.Value(u32).init(0);
var race = false;

fn readThread(fd: HANDLE, quit: HANDLE) void {
    var buf: [1024]u8 = undefined;
    while (true) {
        while (true) {
            var n: DWORD = 0;
            if (ReadFile(fd, &buf, buf.len, &n, null) == 0) {
                const err = GetLastError();
                if (err == 995) { // ERROR_OPERATION_ABORTED
                    std.debug.print("  thread: ReadFile -> OPERATION_ABORTED (995)\n", .{});
                    break;
                }
                // Real code: log.err + unreachable
                std.debug.print("  thread: ReadFile -> err {d}  (real code hits unreachable here)\n", .{err});
                done.store(2, .seq_cst);
                return;
            }
            _ = reads.fetchAdd(1, .seq_cst);
            // processOutput stand-in; in race mode simulate a slow parse
            if (race) Sleep(500);
        }
        var quit_bytes: DWORD = 0;
        if (PeekNamedPipe(quit, null, 0, null, &quit_bytes, null) == 0) {
            std.debug.print("  thread: PeekNamedPipe err {d} (real code hits unreachable)\n", .{GetLastError()});
            done.store(2, .seq_cst);
            return;
        }
        std.debug.print("  thread: quit pipe has {d} byte(s)\n", .{quit_bytes});
        if (quit_bytes > 0) {
            std.debug.print("  thread: got quit signal, exiting\n", .{});
            done.store(1, .seq_cst);
            return;
        }
        std.debug.print("  thread: no quit byte, going back into ReadFile\n", .{});
    }
}

fn envIs(name: [*:0]const u8, want: []const u8) bool {
    var b: [64]u8 = undefined;
    const n = GetEnvironmentVariableA(name, &b, b.len);
    return n == want.len and std.mem.eql(u8, b[0..n], want);
}

pub fn main() void {
    const quit_via_writefile = envIs("QUIT", "writefile");
    race = envIs("RACE", "1");
    const child_exits = envIs("CHILD", "exit");

    var in_r: HANDLE = undefined;
    var in_w: HANDLE = undefined;
    var out_r: HANDLE = undefined;
    var out_w: HANDLE = undefined;
    _ = CreatePipe(&in_r, &in_w, null, 0);
    _ = CreatePipe(&out_r, &out_w, null, 0);
    var hpc: HANDLE = undefined;
    const hr = CreatePseudoConsole((25 << 16) | 80, in_r, out_w, 0, &hpc);
    if (hr != 0) { std.debug.print("CreatePseudoConsole hr={x}\n", .{hr}); return; }

    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
    const mem = std.heap.page_allocator.alloc(u8, size) catch return;
    const list: *anyopaque = @ptrCast(mem.ptr);
    _ = InitializeProcThreadAttributeList(list, 1, 0, &size);
    if (UpdateProcThreadAttribute(list, 0, 0x00020016, hpc, @sizeOf(HANDLE), null, null) == 0) {
        std.debug.print("UpdateProcThreadAttribute err {d}\n", .{GetLastError()}); return;
    }
    var si: StartupInfoExW = .{ .si = .{ .cb = @sizeOf(StartupInfoExW), .dwFlags = 0x100 }, .attrs = list };
    var cmd_buf: [64:0]u16 = undefined;
    const cmd_str = if (child_exits) "cmd.exe /c exit" else "cmd.exe";
    const len = std.unicode.utf8ToUtf16Le(&cmd_buf, cmd_str) catch return;
    cmd_buf[len] = 0;
    var pi: ProcessInfo = undefined;
    if (CreateProcessW(null, cmd_buf[0..len :0], null, null, 0, 0x00080000, null, null, &si, &pi) == 0) {
        std.debug.print("CreateProcessW err {d}\n", .{GetLastError()}); return;
    }

    // Quit pipe, as internal_os.pipe() on Windows: anonymous CreatePipe
    var quit_r: HANDLE = undefined;
    var quit_w: HANDLE = undefined;
    _ = CreatePipe(&quit_r, &quit_w, null, 0);
    std.debug.print("  quit write HANDLE = 0x{x}\n", .{@intFromPtr(quit_w)});

    const t = std.Thread.spawn(.{}, readThread, .{ out_r, quit_r }) catch return;
    _ = t;

    if (child_exits) {
        Sleep(2000);
        std.debug.print("  main: child exited on its own; 2s later reads={d} done={d} (0 = thread still blocked in ReadFile)\n", .{ reads.load(.seq_cst), done.load(.seq_cst) });
        std.debug.print("  main: ClosePseudoConsole + close our out_pipe_pty copy\n", .{});
        _ = CloseHandle(out_w);
        ClosePseudoConsole(hpc);
        Sleep(1500);
        std.debug.print("  main: done={d}\n", .{done.load(.seq_cst)});
        return;
    }

    // Wait for the banner so the thread is running.
    while (reads.load(.seq_cst) == 0) Sleep(10);
    if (!race) Sleep(500); // idle: thread is parked inside ReadFile

    // === threadExit sequence ===
    _ = TerminateProcess(pi.hProcess, 0);
    _ = WaitForSingleObject(pi.hProcess, 0xFFFFFFFF);
    if (quit_via_writefile) {
        var w: DWORD = 0;
        const ok = WriteFile(quit_w, "x", 1, &w, null);
        std.debug.print("  main: WriteFile(quit) ok={d} written={d}\n", .{ ok, w });
    } else {
        _errno().* = 0;
        const rc = write(quit_w, "x", 1);
        std.debug.print("  main: posix.system.write(quit HANDLE) rc={d} errno={d}\n", .{ rc, _errno().* });
    }
    if (CancelIoEx(out_r, null) == 0) {
        std.debug.print("  main: CancelIoEx failed err={d} (1168 = NOT_FOUND)\n", .{GetLastError()});
    } else std.debug.print("  main: CancelIoEx ok\n", .{});

    var waited: u32 = 0;
    while (done.load(.seq_cst) == 0 and waited < 3000) : (waited += 50) Sleep(50);
    switch (done.load(.seq_cst)) {
        1 => std.debug.print("RESULT: JOINED (thread exited)\n", .{}),
        2 => std.debug.print("RESULT: thread took an error path (unreachable in real code)\n", .{}),
        else => std.debug.print("RESULT: HANG (thread still blocked after 3s; join() would never return)\n", .{}),
    }
    std.process.exit(0);
}
