//! Win32 application runtime: a native single-window application for
//! Windows.
const internal_os = @import("../os/main.zig");

// The required comptime API for any apprt.
pub const App = @import("win32/App.zig");
pub const Surface = @import("win32/Surface.zig");
pub const resourcesDir = internal_os.resourcesDir;

test {
    _ = App;
    _ = @import("win32/clipboard.zig");
    _ = @import("win32/ime.zig");
    _ = @import("win32/key.zig");
    _ = @import("win32/link.zig");
    _ = @import("win32/message.zig");
    _ = @import("win32/mouse.zig");
    _ = @import("win32/preview.zig");
    _ = @import("win32/theme.zig");
}
