//! Opens links and files in the default app of the user. Links can come from a
//! program that wants to run something on this computer, so they are checked
//! first.
const std = @import("std");
const apprt = @import("../../apprt.zig");
const windows = @import("../../os/main.zig").windows;
const message = @import("message.zig");

const log = std.log.scoped(.win32);

/// Open the link, or refuse to and log that. Windows tells the user itself if
/// it can't open the link.
///
/// The core calls this while it holds the lock of the renderer. Windows can
/// call the window procedure while it opens something, which would wait for
/// that lock forever, so a thread without windows does it.
pub fn open(link: apprt.action.OpenUrl) void {
    if (!isAllowed(link)) {
        log.warn("refused to open a link kind={t} url=\"{f}\"", .{
            link.kind,
            std.zig.fmtString(link.url),
        });
        return;
    }
    startThread(link.url) catch |err| {
        log.warn("failed to start opening a link err={}", .{err});
    };
}

/// The thread can outlive the app, and with that the allocator of the app.
const thread_alloc = std.heap.page_allocator;

fn startThread(url: []const u8) !void {
    const target = try message.utf16Alloc(thread_alloc, url);
    errdefer thread_alloc.free(target);
    const thread = try std.Thread.spawn(.{}, openThread, .{target});
    thread.detach();
}

fn openThread(target: [:0]const u16) void {
    defer thread_alloc.free(target);

    // Some apps are opened through COM.
    const com = windows.exp.ole32.CoInitializeEx(
        null,
        windows.COINIT_APARTMENTTHREADED | windows.COINIT_DISABLE_OLE1DDE,
    );
    defer if (com >= 0) windows.exp.ole32.CoUninitialize();

    var info: windows.SHELLEXECUTEINFOW = .{
        // The thread ends right after this.
        .fMask = windows.SEE_MASK_NOASYNC,
        .lpFile = target.ptr,
        .nShow = windows.SW_SHOWNORMAL,
    };
    if (!windows.exp.shell32.ShellExecuteExW(&info).toBool()) {
        log.warn("failed to open a link err={}", .{windows.GetLastError()});
    }
}

/// Whether a link may be opened.
fn isAllowed(link: apprt.action.OpenUrl) bool {
    switch (link.kind) {
        // Ghostty made the file.
        .text, .html => return true,
        .unknown, .osc8 => {},
    }

    // Windows puts the link in the command line of the app. None of these are
    // valid in a URL, and they could end the argument that the link is in.
    for (link.url) |char| switch (char) {
        0...' ', '"', '\\', 0x7F => return false,
        else => {},
    };

    const scheme, _ = std.mem.cutScalar(u8, link.url, ':') orelse return false;
    for ([_][]const u8{ "http", "https", "mailto" }) |allowed| {
        if (std.ascii.eqlIgnoreCase(scheme, allowed)) return true;
    }
    return false;
}

test isAllowed {
    const testing = std.testing;

    // Ghostty made these itself. They are paths of files.
    for ([_]apprt.action.OpenUrl.Kind{ .text, .html }) |kind| {
        try testing.expect(isAllowed(.{ .kind = kind, .url = "C:\\Users\\a b\\한글\\screen.txt" }));
    }

    const allowed = [_][]const u8{
        "http://example.com",
        "https://example.com/a?b=c&d=%20#e",
        "https://example.com/한글",
        "https://[::1]:8080/",
        "HTTPS://EXAMPLE.COM",
        "hTTp://example.com",
        "mailto:a@example.com",
        "MailTo:a@example.com?subject=b",
    };
    const refused = [_][]const u8{
        // Local and remote files
        "file:///C:/Windows/System32/calc.exe",
        "FILE://server/share/a.exe",
        "C:\\Windows\\System32\\calc.exe",
        "C:/Windows/System32/calc.exe",
        "\\\\server\\share\\a.exe",
        "//server/share/a.exe",
        "\\\\?\\C:\\a.exe",
        "/a.exe",
        "~/a.txt",
        "src/main.zig",
        "calc.exe",

        // Other apps
        "ms-msdt:/id",
        "search-ms:query=a",
        "ssh://example.com",
        "ftp://example.com",
        "javascript:alert(1)",

        // Not quite the schemes that are allowed
        "",
        ":",
        "https",
        "://example.com",
        "httpsx://example.com",
        "xhttps://example.com",
        " https://example.com",
        "\"https://example.com",
        "http\x00s://example.com",
        "view-source:https://example.com",

        // These could end the argument that the app gets the link in
        "https://example.com\" --flag",
        "https://example.com --flag",
        "https://example.com\\",
        "https://example.com\n",
        "https://example.com\x00",
        "mailto:a@example.com\x7F",
    };
    for ([_]apprt.action.OpenUrl.Kind{ .unknown, .osc8 }) |kind| {
        for (allowed) |url| {
            errdefer std.debug.print("refused: {s}\n", .{url});
            try testing.expect(isAllowed(.{ .kind = kind, .url = url }));
        }
        for (refused) |url| {
            errdefer std.debug.print("allowed: {s}\n", .{url});
            try testing.expect(!isAllowed(.{ .kind = kind, .url = url }));
        }
    }
}
