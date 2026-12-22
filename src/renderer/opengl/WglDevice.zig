//! The OpenGL device context on Windows.
//!
//! This holds the WGL extension functions and the pixel format that every
//! surface uses to create its own context. See `wgl.zig` for the contexts.
const Device = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");
const wgl = gl.wgl;
const windows = @import("../../os/main.zig").windows;
const user32 = windows.exp.user32;
const gdi32 = windows.exp.gdi32;

const log = std.log.scoped(.opengl);

/// Options used when creating the OpenGL device.
pub const Options = struct {};

createContextAttribs: wgl.CreateContextAttribsARB,

/// Null if the driver doesn't let us control the swap interval.
swapInterval: ?wgl.SwapIntervalEXT,

/// The pixel format that windows must have to be rendered to.
pixel_format: c_int,

pub fn init(alloc: Allocator, _: Options) !*Device {
    const self = try alloc.create(Device);
    errdefer alloc.destroy(self);

    // The functions we need are extensions, which can only be loaded with a
    // context, which needs a window. A window's pixel format can be set only
    // once, so this can't be the window we'll render to.
    const hwnd = user32.CreateWindowExW(
        0,
        std.unicode.utf8ToUtf16LeStringLiteral("STATIC"),
        std.unicode.utf8ToUtf16LeStringLiteral(""),
        windows.WS_OVERLAPPED,
        0,
        0,
        1,
        1,
        null,
        null,
        null,
        null,
    ) orelse return windows.unexpectedError(windows.GetLastError());
    defer _ = user32.DestroyWindow(hwnd);

    const hdc = user32.GetDC(hwnd) orelse return error.GetDCFailed;
    defer _ = user32.ReleaseDC(hwnd, hdc);

    const pfd: windows.PIXELFORMATDESCRIPTOR = .{
        .dwFlags = windows.PFD_DRAW_TO_WINDOW |
            windows.PFD_SUPPORT_OPENGL |
            windows.PFD_DOUBLEBUFFER,
        .iPixelType = windows.PFD_TYPE_RGBA,
        .cColorBits = 32,
        .cAlphaBits = 8,
    };
    const legacy_format = gdi32.ChoosePixelFormat(hdc, &pfd);
    if (legacy_format == 0 or
        !gdi32.SetPixelFormat(hdc, legacy_format, &pfd).toBool())
    {
        return error.SetPixelFormatFailed;
    }

    const context = try wgl.createLegacyContext(hdc);
    defer wgl.deleteContext(context);
    try wgl.makeCurrent(hdc, context);
    defer wgl.releaseCurrent();

    const choosePixelFormat = load(
        wgl.ChoosePixelFormatARB,
        "wglChoosePixelFormatARB",
    ) orelse return error.WglExtensionMissing;

    var format: [1]c_int = undefined;
    var count: c_uint = 0;
    if (!choosePixelFormat(hdc, &.{
        wgl.DRAW_TO_WINDOW_ARB, 1,
        wgl.SUPPORT_OPENGL_ARB, 1,
        wgl.DOUBLE_BUFFER_ARB,  1,
        wgl.ACCELERATION_ARB,   wgl.FULL_ACCELERATION_ARB,
        wgl.PIXEL_TYPE_ARB,     wgl.TYPE_RGBA_ARB,
        wgl.COLOR_BITS_ARB,     32,
        wgl.ALPHA_BITS_ARB,     8,
    }, null, format.len, &format, &count).toBool() or count == 0) {
        log.warn("no suitable pixel format", .{});
        return error.NoPixelFormat;
    }

    self.* = .{
        .createContextAttribs = load(
            wgl.CreateContextAttribsARB,
            "wglCreateContextAttribsARB",
        ) orelse return error.WglExtensionMissing,
        .swapInterval = load(wgl.SwapIntervalEXT, "wglSwapIntervalEXT"),
        .pixel_format = format[0],
    };
    return self;
}

pub fn deinit(self: *Device, alloc: Allocator) void {
    alloc.destroy(self);
}

fn load(comptime T: type, name: [:0]const u8) ?T {
    const proc = wgl.getProcAddress(name) orelse {
        log.warn("missing WGL function name={s}", .{name});
        return null;
    };
    return @ptrCast(proc);
}
