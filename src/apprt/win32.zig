//! Win32 application runtime: a native single-window application for
//! Windows. This is a skeleton. It satisfies the interface the core requires
//! but doesn't create a window yet.
const std = @import("std");
const internal_os = @import("../os/main.zig");
const CoreApp = @import("../App.zig");
const CoreSurface = @import("../Surface.zig");

// The required comptime API for any apprt.
pub const App = @import("win32/App.zig");
pub const Surface = @import("win32/Surface.zig");
pub const resourcesDir = internal_os.resourcesDir;

// TODO(win32): remove this once App.run creates a surface. Until then nothing
// calls most of the core, and Zig doesn't analyze functions that are never
// referenced, so reference them here to keep the core and our side of the
// apprt interface compiling.
comptime {
    for (.{ CoreApp, CoreSurface }) |T| {
        for (std.meta.declarations(T)) |name| {
            // Only valid when building for wasm.
            if (std.mem.eql(u8, name, "Wasm")) continue;
            const decl = @field(T, name);
            switch (@typeInfo(@TypeOf(decl))) {
                .@"fn" => |info| if (!info.is_generic) {
                    _ = &decl;
                },
                else => {},
            }
        }
    }
}
