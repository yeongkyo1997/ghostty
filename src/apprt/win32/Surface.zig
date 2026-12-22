//! The Win32 surface: the one terminal shown in the application's window.
const Self = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const global = @import("../../global.zig");
const renderer = @import("../../renderer.zig");
const CoreSurface = @import("../../Surface.zig");
const App = @import("App.zig");

app: *App,
core_surface: CoreSurface,

pub fn deinit(self: *Self) void {
    self.core_surface.deinit();
}

pub fn core(self: *Self) *CoreSurface {
    return &self.core_surface;
}

pub fn rtApp(self: *Self) *App {
    return self.app;
}

pub fn close(self: *Self, process_active: bool) void {
    // TODO(win32): close the window.
    _ = self;
    _ = process_active;
}

pub fn getTitle(self: *Self) ?[:0]const u8 {
    // TODO(win32): return the window title.
    _ = self;
    return null;
}

pub fn getContentScale(self: *const Self) !apprt.ContentScale {
    // TODO(win32): use the DPI of the window.
    _ = self;
    return .{ .x = 1, .y = 1 };
}

pub fn getSize(self: *const Self) !apprt.SurfaceSize {
    // TODO(win32): return the client size of the window.
    _ = self;
    return error.NotImplemented;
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
