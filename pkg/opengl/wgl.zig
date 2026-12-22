//! Thin WGL bindings, written by hand.
//!
//! Only types and functions used in Ghostty are modelled.

const std = @import("std");
const windows = std.os.windows;

const BOOL = windows.BOOL;
const HDC = windows.HDC;
const HMODULE = windows.HMODULE;

pub const Context = windows.HGLRC;
pub const Proc = *const fn () callconv(.c) void;

// WGL_ARB_create_context, WGL_ARB_create_context_profile
pub const CONTEXT_MAJOR_VERSION_ARB = 0x2091;
pub const CONTEXT_MINOR_VERSION_ARB = 0x2092;
pub const CONTEXT_PROFILE_MASK_ARB = 0x9126;
pub const CONTEXT_CORE_PROFILE_BIT_ARB = 0x00000001;

// WGL_ARB_pixel_format
pub const DRAW_TO_WINDOW_ARB = 0x2001;
pub const ACCELERATION_ARB = 0x2003;
pub const SUPPORT_OPENGL_ARB = 0x2010;
pub const DOUBLE_BUFFER_ARB = 0x2011;
pub const PIXEL_TYPE_ARB = 0x2013;
pub const COLOR_BITS_ARB = 0x2014;
pub const ALPHA_BITS_ARB = 0x201B;
pub const FULL_ACCELERATION_ARB = 0x2027;
pub const TYPE_RGBA_ARB = 0x202B;

pub const CreateContextAttribsARB = *const fn (
    hdc: HDC,
    share: ?Context,
    attribs: [*:0]const c_int,
) callconv(.winapi) ?Context;

pub const ChoosePixelFormatARB = *const fn (
    hdc: HDC,
    int_attribs: [*:0]const c_int,
    float_attribs: ?[*:0]const f32,
    max_formats: c_uint,
    formats: [*]c_int,
    num_formats: *c_uint,
) callconv(.winapi) BOOL;

pub const SwapIntervalEXT = *const fn (interval: c_int) callconv(.winapi) BOOL;

/// Creates a legacy context. This is only good for loading the extension
/// functions that create a modern one.
pub fn createLegacyContext(hdc: HDC) error{WglCreateContextFailed}!Context {
    return wglCreateContext(hdc) orelse error.WglCreateContextFailed;
}

pub fn deleteContext(context: Context) void {
    _ = wglDeleteContext(context);
}

pub fn makeCurrent(hdc: HDC, context: Context) error{WglMakeCurrentFailed}!void {
    if (!wglMakeCurrent(hdc, context).toBool()) return error.WglMakeCurrentFailed;
}

pub fn releaseCurrent() void {
    _ = wglMakeCurrent(null, null);
}

/// Loads an OpenGL or WGL function. This requires a current context.
pub fn getProcAddress(name: [*:0]const u8) callconv(.c) ?Proc {
    // Drivers don't agree on what to return for a function they don't have.
    const addr = wglGetProcAddress(name);
    switch (@as(isize, @bitCast(addr))) {
        0, 1, 2, 3, -1 => {},
        else => return @ptrFromInt(addr),
    }

    // Functions from OpenGL 1.1 are only exported by the library itself.
    const lib = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("opengl32.dll")) orelse
        return null;
    return GetProcAddress(lib, name);
}

extern "opengl32" fn wglCreateContext(hdc: HDC) callconv(.winapi) ?Context;
extern "opengl32" fn wglDeleteContext(context: Context) callconv(.winapi) BOOL;
extern "opengl32" fn wglMakeCurrent(hdc: ?HDC, context: ?Context) callconv(.winapi) BOOL;
extern "opengl32" fn wglGetProcAddress(name: [*:0]const u8) callconv(.winapi) usize;
extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(.winapi) ?Proc;
