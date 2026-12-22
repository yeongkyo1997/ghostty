//! Rendering to a window through WGL. Everything here must be called on the
//! render thread, because a context can be current on only one thread.
const std = @import("std");
const gl = @import("opengl");
const wgl = gl.wgl;
const windows = @import("../../os/main.zig").windows;
const user32 = windows.exp.user32;
const gdi32 = windows.exp.gdi32;
const OpenGL = @import("../OpenGL.zig");
const Device = @import("WglDevice.zig");
const Target = @import("Target.zig");

const log = std.log.scoped(.opengl);

/// An OpenGL context that renders to a window.
pub const Context = struct {
    /// This is never released: the window's class has CS_OWNDC, so the DC
    /// lives as long as the window.
    hdc: windows.HDC,
    hwnd: windows.HWND,
    context: wgl.Context,

    /// Creates the context and makes it current on this thread.
    pub fn init(device: *const Device, hwnd: windows.HWND) !Context {
        const hdc = user32.GetDC(hwnd) orelse return error.GetDCFailed;

        // The descriptor is only read for metafiles, but it's required.
        var pfd: windows.PIXELFORMATDESCRIPTOR = .{};
        _ = gdi32.DescribePixelFormat(
            hdc,
            device.pixel_format,
            @sizeOf(windows.PIXELFORMATDESCRIPTOR),
            &pfd,
        );
        if (!gdi32.SetPixelFormat(hdc, device.pixel_format, &pfd).toBool()) {
            log.warn("failed to set pixel format err={}", .{windows.GetLastError()});
            return error.SetPixelFormatFailed;
        }

        const context = device.createContextAttribs(hdc, null, &.{
            wgl.CONTEXT_MAJOR_VERSION_ARB, OpenGL.MIN_VERSION_MAJOR,
            wgl.CONTEXT_MINOR_VERSION_ARB, OpenGL.MIN_VERSION_MINOR,
            wgl.CONTEXT_PROFILE_MASK_ARB,  wgl.CONTEXT_CORE_PROFILE_BIT_ARB,
        }) orelse {
            log.warn(
                "failed to create a WGL context, Ghostty requires OpenGL {d}.{d}",
                .{ OpenGL.MIN_VERSION_MAJOR, OpenGL.MIN_VERSION_MINOR },
            );
            return error.WglCreateContextFailed;
        };
        errdefer wgl.deleteContext(context);

        try wgl.makeCurrent(hdc, context);

        // Drivers busy-wait for the vertical blank, which costs most of a
        // CPU core, so never let SwapBuffers wait for it. See
        // OpenGL.waitForVsync for what we do instead.
        if (device.swapInterval) |swapInterval| _ = swapInterval(0);

        return .{ .hdc = hdc, .hwnd = hwnd, .context = context };
    }

    pub fn deinit(self: Context) void {
        wgl.releaseCurrent();
        wgl.deleteContext(self.context);
    }

    /// The size of the area we render to, which is zero while minimized.
    pub fn windowSize(self: Context) ?struct { width: u32, height: u32 } {
        var rect: windows.RECT = undefined;
        if (!user32.GetClientRect(self.hwnd, &rect).toBool()) return null;
        return .{ .width = @intCast(rect.right), .height = @intCast(rect.bottom) };
    }

    /// Show the rendered target in the window.
    pub fn present(self: Context, target: Target) !void {
        try blitToWindow(target);
        if (!gdi32.SwapBuffers(self.hdc).toBool()) return error.SwapBuffersFailed;
    }
};

fn blitToWindow(target: Target) !void {
    // The target already holds sRGB values, so copy them verbatim. See
    // Target.blitToExport. Unlike there we don't flip the image, since a
    // window also has its bottom row first.
    try gl.disable(gl.c.GL_FRAMEBUFFER_SRGB);
    defer gl.enable(gl.c.GL_FRAMEBUFFER_SRGB) catch |err| {
        log.err("Error re-enabling GL_FRAMEBUFFER_SRGB, err={}", .{err});
    };

    const read_bind = try target.framebuffer.bind(.read);
    defer read_bind.unbind();

    const window: gl.Framebuffer = .{ .id = 0 };
    const draw_bind = try window.bind(.draw);
    defer draw_bind.unbind();

    const width: gl.c.GLint = @intCast(target.width);
    const height: gl.c.GLint = @intCast(target.height);
    try gl.blitFramebuffer(
        0,
        0,
        width,
        height,
        0,
        0,
        width,
        height,
        .{ .color_buffer_bit = true },
        .nearest,
    );
}
