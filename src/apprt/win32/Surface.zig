//! The Win32 surface: the one terminal shown in the application's window.
const Self = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const global = @import("../../global.zig");
const renderer = @import("../../renderer.zig");
const windows = @import("../../os/main.zig").windows;
const user32 = windows.exp.user32;
const CoreSurface = @import("../../Surface.zig");
const App = @import("App.zig");
const message = @import("message.zig");

const log = std.log.scoped(.win32);

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("Ghostty");

/// ID_ICON_GHOSTTY in dist/windows/ghostty.rc
const icon_id: windows.RESOURCE = @ptrFromInt(1);

app: *App,
hwnd: windows.HWND,
content_scale: apprt.ContentScale,
size: apprt.SurfaceSize,

/// The title set by the terminal, if any.
title: ?[:0]const u8 = null,

core_surface: CoreSurface,

/// Create the window, which starts hidden, and the terminal in it. Destroying
/// the window deinitializes the surface.
pub fn init(self: *Self, app: *App) !void {
    const hinstance = windows.exp.kernel32.GetModuleHandleW(null);
    if (user32.RegisterClassExW(&.{
        // The renderer keeps a DC for the lifetime of the window.
        .style = windows.CS_OWNDC,
        .lpfnWndProc = &wndProc,
        .hInstance = hinstance,
        .hIcon = user32.LoadIconW(hinstance, icon_id),
        .hCursor = user32.LoadCursorW(null, windows.IDC_ARROW),
        // The renderer paints the whole window.
        .hbrBackground = null,
        .lpszClassName = class_name,
    }) == 0) return windows.unexpectedError(windows.GetLastError());

    const hwnd = user32.CreateWindowExW(
        0,
        class_name,
        std.unicode.utf8ToUtf16LeStringLiteral("Ghostty"),
        windows.WS_OVERLAPPEDWINDOW,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        null,
        null,
        hinstance,
        null,
    ) orelse return windows.unexpectedError(windows.GetLastError());
    errdefer _ = user32.DestroyWindow(hwnd);

    var rect: windows.RECT = undefined;
    if (!user32.GetClientRect(hwnd, &rect).toBool())
        return windows.unexpectedError(windows.GetLastError());

    const dpi: f32 = @floatFromInt(user32.GetDpiForWindow(hwnd));
    self.* = .{
        .app = app,
        .hwnd = hwnd,
        .content_scale = .{ .x = dpi / 96, .y = dpi / 96 },
        .size = .{
            .width = @intCast(rect.right - rect.left),
            .height = @intCast(rect.bottom - rect.top),
        },
        .core_surface = undefined,
    };

    errdefer if (self.title) |title| app.core_app.alloc.free(title);

    app.hwnd = hwnd;
    errdefer app.hwnd = null;

    const core_app = app.core_app;
    try core_app.addSurface(self);
    errdefer core_app.deleteSurface(self);
    try self.core_surface.init(
        core_app.alloc,
        &app.config,
        core_app,
        app,
        self,
    );

    // Only now, so that the window procedure never sees a surface that isn't
    // fully initialized.
    _ = user32.SetWindowLongPtrW(
        hwnd,
        windows.GWLP_USERDATA,
        @bitCast(@intFromPtr(self)),
    );
}

/// Part of the apprt interface. The core only calls this for surfaces that
/// are still open when the app exits, but we exit by closing the surface.
pub fn deinit(self: *Self) void {
    self.core_surface.deinit();
}

fn wndProc(
    hwnd: windows.HWND,
    msg: windows.UINT,
    wparam: windows.WPARAM,
    lparam: windows.LPARAM,
) callconv(.winapi) windows.LRESULT {
    const ptr: usize = @bitCast(user32.GetWindowLongPtrW(hwnd, windows.GWLP_USERDATA));
    const self = @as(?*Self, @ptrFromInt(ptr)) orelse
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam);

    switch (msg) {
        App.WM_WAKEUP => self.app.tick(),

        // The render thread draws, so just ask it for a frame.
        windows.WM_PAINT => {
            _ = user32.ValidateRect(hwnd, null);
            self.core_surface.refreshCallback() catch |err| {
                log.warn("error requesting a frame err={}", .{err});
            };
        },

        windows.WM_SIZE => self.sizeChanged(message.clientSize(wparam, lparam)),
        windows.WM_SETFOCUS => self.focusChanged(true),
        windows.WM_KILLFOCUS => self.focusChanged(false),

        windows.WM_DESTROY => {
            _ = user32.SetWindowLongPtrW(hwnd, windows.GWLP_USERDATA, 0);
            self.destroyed();

            // We're a single-window application, so this always quits,
            // regardless of `quit-after-last-window-closed`.
            user32.PostQuitMessage(0);
        },

        else => return user32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }

    return 0;
}

/// Shut down the terminal. The window still exists at this point, which the
/// render thread relies on until it exits.
fn destroyed(self: *Self) void {
    const app = self.app;
    app.core_app.deleteSurface(self);

    // Deinitializing waits for the surface's threads. Those can in turn wait
    // for us, to make room in the full app mailbox or to handle a message
    // sent to the window, so we have to stay responsive in the meantime.
    if (std.Thread.spawn(.{}, CoreSurface.deinit, .{&self.core_surface})) |thread| {
        const handle = thread.getHandle();
        while (true) {
            app.tick();
            switch (user32.MsgWaitForMultipleObjects(
                1,
                @ptrCast(&handle),
                windows.FALSE,
                10,
                windows.QS_SENDMESSAGE,
            )) {
                windows.WAIT_OBJECT_0, windows.WAIT_FAILED => break,

                // This handles sent messages as a side effect.
                windows.WAIT_OBJECT_0 + 1 => {
                    var msg: windows.MSG = undefined;
                    _ = user32.PeekMessageW(&msg, null, 0, 0, windows.PM_NOREMOVE);
                },

                else => {},
            }
        }
        thread.join();
    } else |err| {
        log.warn("failed to spawn close thread, closing may hang err={}", .{err});
        self.core_surface.deinit();
    }

    app.hwnd = null;
    if (self.title) |title| app.core_app.alloc.free(title);
    self.title = null;
}

/// The size is null when there is nothing to show, such as when minimized.
fn sizeChanged(self: *Self, size_: ?apprt.SurfaceSize) void {
    // The size goes first so that a restored window is drawn at its new size.
    if (size_) |size| {
        self.size = size;
        self.core_surface.sizeCallback(size) catch |err| {
            log.warn("error in size callback err={}", .{err});
        };
    }
    self.core_surface.occlusionCallback(size_ != null) catch |err| {
        log.warn("error in occlusion callback err={}", .{err});
    };
}

pub fn focusChanged(self: *Self, focused: bool) void {
    self.core_surface.focusCallback(focused) catch |err| {
        log.warn("error in focus callback err={}", .{err});
    };
}

/// Show the title in the window. If this fails, the window keeps its old one.
pub fn setTitle(self: *Self, title: [:0]const u8) void {
    const alloc = self.app.core_app.alloc;
    const copy = alloc.dupeSentinel(u8, title, 0) catch |err| {
        log.warn("failed to set title err={}", .{err});
        return;
    };
    const utf16 = message.utf16Alloc(alloc, title) catch |err| {
        alloc.free(copy);
        log.warn("failed to set title err={}", .{err});
        return;
    };
    defer alloc.free(utf16);

    if (self.title) |old| alloc.free(old);
    self.title = copy;
    if (!user32.SetWindowTextW(self.hwnd, utf16.ptr).toBool()) {
        log.warn("failed to set title err={}", .{windows.GetLastError()});
    }
}

pub fn core(self: *Self) *CoreSurface {
    return &self.core_surface;
}

pub fn rtApp(self: *Self) *App {
    return self.app;
}

pub fn close(self: *Self, process_active: bool) void {
    // TODO(win32): confirm if the process is active.
    _ = process_active;

    // The core is still using the surface when it calls this, so we can't
    // destroy the window right away.
    if (!user32.PostMessageW(self.hwnd, windows.WM_CLOSE, 0, 0).toBool()) {
        log.warn("failed to post close err={}", .{windows.GetLastError()});
    }
}

pub fn getTitle(self: *Self) ?[:0]const u8 {
    return self.title;
}

pub fn getContentScale(self: *const Self) !apprt.ContentScale {
    return self.content_scale;
}

pub fn getSize(self: *const Self) !apprt.SurfaceSize {
    return self.size;
}

pub fn getCursorPos(self: *const Self) !apprt.CursorPos {
    // TODO(win32): return the cursor position in the window.
    _ = self;
    return error.NotImplemented;
}

pub fn supportsClipboard(
    self: *const Self,
    clipboard_type: apprt.Clipboard,
) bool {
    _ = self;
    return switch (clipboard_type) {
        .standard => true,
        // Windows only has the one clipboard.
        .selection, .primary => false,
    };
}

pub fn clipboardRequest(
    self: *Self,
    clipboard_type: apprt.Clipboard,
    state: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    // TODO(win32): read the standard clipboard.
    _ = self;
    _ = clipboard_type;
    _ = state;
    return .unsupported;
}

pub fn setClipboard(
    self: *Self,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    // TODO(win32): write the standard clipboard.
    _ = self;
    _ = clipboard_type;
    _ = contents;
    _ = confirm;
    return error.NotImplemented;
}

pub fn defaultTermioEnv(self: *Self) !std.process.Environ.Map {
    _ = self;
    return try global.environMap();
}

/// Redraw the inspector for our surface. There is no inspector on Windows.
pub fn redrawInspector(self: *Self) void {
    _ = self;
}

pub fn renderDeviceOptions(self: *Self) !renderer.Device.Options {
    _ = self;
    return .{};
}
