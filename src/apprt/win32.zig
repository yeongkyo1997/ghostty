//! Win32 application runtime. Placeholder: every function panics. It only
//! exists so that `zig build -Dapp-runtime=win32` reaches the core and the
//! remaining Windows compile errors can be listed.
const std = @import("std");
const Allocator = std.mem.Allocator;

const internal_os = @import("../os/main.zig");
const apprt = @import("../apprt.zig");
const CoreApp = @import("../App.zig");
const CoreSurface = @import("../Surface.zig");
const renderer = @import("../renderer.zig");
const configpkg = @import("../config.zig");

pub const resourcesDir = internal_os.resourcesDir;

// Build-probe only: take the address of every non-generic function in the
// core App and Surface so the compiler analyzes the code paths a real apprt
// would reach (termio, renderer, font discovery), not just main().
comptime {
    for (.{ CoreApp, CoreSurface }) |T| {
        for (std.meta.declarations(T)) |d| {
            // App.Wasm uses a std API that Zig 0.17 removed; it is wasm-only.
            if (std.mem.eql(u8, d, "Wasm")) continue;
            const v = @field(T, d);
            const info = @typeInfo(@TypeOf(v));
            if (info == .@"fn" and !info.@"fn".is_generic) _ = &v;
        }
    }
}

pub const App = struct {
    /// Required by CoreApp (global keybinds read rt_app.config).
    config: configpkg.Config,

    pub fn init(self: *App, core_app: *CoreApp, opts: struct {}) !void {
        _ = self;
        _ = core_app;
        _ = opts;
        @panic("TODO: win32 apprt");
    }

    pub fn run(self: *App) !void {
        _ = self;
        @panic("TODO: win32 apprt");
    }

    pub fn terminate(self: *App) void {
        _ = self;
    }

    pub fn wakeup(self: *App) void {
        _ = self;
    }

    pub fn performAction(
        self: *App,
        target: apprt.Target,
        comptime action: apprt.Action.Key,
        value: apprt.Action.Value(action),
    ) !bool {
        _ = self;
        _ = target;
        _ = value;
        return false;
    }

    pub fn performIpc(
        _: Allocator,
        _: apprt.ipc.Target,
        comptime action: apprt.ipc.Action.Key,
        _: apprt.ipc.Action.Value(action),
    ) !bool {
        return false;
    }

    pub fn redrawInspector(_: *App, _: *Surface) void {}
};

pub const Surface = struct {
    pub fn deinit(self: *Surface) void {
        _ = self;
    }

    pub fn core(self: *Surface) *CoreSurface {
        _ = self;
        @panic("TODO: win32 apprt");
    }

    pub fn rtApp(self: *Surface) *App {
        _ = self;
        @panic("TODO: win32 apprt");
    }

    pub fn close(self: *Surface, process_active: bool) void {
        _ = self;
        _ = process_active;
    }

    pub fn getTitle(self: *Surface) ?[:0]const u8 {
        _ = self;
        return null;
    }

    pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
        _ = self;
        return .{ .x = 1, .y = 1 };
    }

    pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
        _ = self;
        @panic("TODO: win32 apprt");
    }

    pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
        _ = self;
        return .{ .x = 0, .y = 0 };
    }

    pub fn supportsClipboard(self: *const Surface, clipboard_type: apprt.Clipboard) bool {
        _ = self;
        return clipboard_type == .standard;
    }

    pub fn clipboardRequest(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        state: apprt.ClipboardRequest,
    ) !apprt.ClipboardReadResult {
        _ = self;
        _ = clipboard_type;
        _ = state;
        @panic("TODO: win32 apprt");
    }

    pub fn setClipboard(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        contents: []const apprt.ClipboardContent,
        confirm: bool,
    ) !void {
        _ = self;
        _ = clipboard_type;
        _ = contents;
        _ = confirm;
        @panic("TODO: win32 apprt");
    }

    pub fn defaultTermioEnv(self: *Surface) !std.process.Environ.Map {
        _ = self;
        @panic("TODO: win32 apprt");
    }

    pub fn redrawInspector(self: *Surface) void {
        _ = self;
    }

    pub fn renderDeviceOptions(self: *Surface) !renderer.Device.Options {
        _ = self;
        @panic("TODO: win32 apprt");
    }
};
