//! Text on the Windows clipboard, and the conversions between how Windows and
//! the core write it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const global = @import("../../global.zig");
const terminal = @import("../../terminal/main.zig");
const windows = @import("../../os/main.zig").windows;
const kernel32 = windows.exp.kernel32;
const user32 = windows.exp.user32;
const message = @import("message.zig");

const log = std.log.scoped(.win32);

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// Whether there is text to read. This works even while another program has
/// the clipboard open.
pub fn hasText() bool {
    return user32.IsClipboardFormatAvailable(windows.CF_UNICODETEXT).toBool();
}

/// Read the text, or null if there is none or the clipboard stays locked.
pub fn readText(alloc: Allocator, hwnd: windows.HWND) Allocator.Error!?[]u8 {
    const utf16 = utf16: {
        if (!open(hwnd)) return null;
        defer _ = user32.CloseClipboard();

        const handle = user32.GetClipboardData(windows.CF_UNICODETEXT) orelse return null;
        const ptr = kernel32.GlobalLock(handle) orelse {
            log.warn("failed to lock clipboard data err={}", .{windows.GetLastError()});
            return null;
        };
        defer _ = kernel32.GlobalUnlock(handle);

        // The text ends at the first NUL, but another program may have
        // forgotten it.
        const units: [*]const u16 = @ptrCast(@alignCast(ptr));
        const max = kernel32.GlobalSize(handle) / @sizeOf(u16);
        const len = std.mem.findScalar(u16, units[0..max], 0) orelse max;
        break :utf16 try alloc.dupe(u16, units[0..len]);
    };
    defer alloc.free(utf16);
    return try decodeText(alloc, utf16);
}

/// Replace what is on the clipboard. If all of the contents are empty, this
/// only clears it.
pub fn write(alloc: Allocator, contents: Contents) !void {
    // All of the data is ready before the clipboard is opened, so that other
    // programs don't have to wait and a failure keeps the old contents.
    var data: Data = .{};
    defer data.deinit();
    if (contents.html) |html| if (html.len > 0) {
        data.html_format = user32.RegisterClipboardFormatW(L("HTML Format"));
        if (data.html_format == 0) return windows.unexpectedError(windows.GetLastError());

        const encoded = try encodeHtml(alloc, html);
        defer alloc.free(encoded);
        data.html = try globalDupeZ(u8, encoded);
    };
    if (contents.text) |text| if (text.len > 0) {
        const encoded = try encodeText(alloc, text);
        defer alloc.free(encoded);
        data.text = try globalDupeZ(u16, encoded);
    };

    // Emptying the clipboard waits for the window that owned it, and Windows
    // calls our window procedure for messages that are sent to us meanwhile.
    // That would deadlock, because the core is locked while it copies. A
    // thread without the window doesn't have that problem.
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, Data.replaceThread, .{ &data, &result });
    thread.join();
    return result;
}

/// What goes on the clipboard, in memory that the clipboard can take.
const Data = struct {
    html_format: windows.UINT = 0,
    html: ?windows.HANDLE = null,
    text: ?windows.HANDLE = null,

    fn deinit(self: *Data) void {
        if (self.html) |handle| _ = kernel32.GlobalFree(handle);
        if (self.text) |handle| _ = kernel32.GlobalFree(handle);
    }

    fn replaceThread(self: *Data, result: *anyerror!void) void {
        result.* = self.replace();
    }

    fn replace(self: *Data) !void {
        // The clipboard needs an owner to take data. It can't be the window of
        // the surface, because the next write would wait for that.
        const owner = user32.CreateWindowExW(
            0,
            L("STATIC"),
            L(""),
            0,
            0,
            0,
            0,
            0,
            windows.HWND_MESSAGE,
            null,
            null,
            null,
        ) orelse return windows.unexpectedError(windows.GetLastError());
        defer _ = user32.DestroyWindow(owner);

        if (!open(owner)) return error.ClipboardLocked;
        defer _ = user32.CloseClipboard();
        if (!user32.EmptyClipboard().toBool())
            return windows.unexpectedError(windows.GetLastError());

        // Programs that take the first format they know expect the one that
        // says the most to come first.
        try set(self.html_format, &self.html);
        try set(windows.CF_UNICODETEXT, &self.text);
    }

    /// Put data on the open clipboard, which then owns it.
    fn set(format: windows.UINT, data: *?windows.HANDLE) !void {
        const handle = data.* orelse return;
        if (user32.SetClipboardData(format, handle) == null)
            return windows.unexpectedError(windows.GetLastError());
        data.* = null;
    }
};

/// Copy a string and its NUL to the kind of memory that the clipboard takes.
fn globalDupeZ(comptime T: type, string: [:0]const T) Allocator.Error!windows.HANDLE {
    const bytes = std.mem.sliceAsBytes(string[0 .. string.len + 1]);
    const handle = kernel32.GlobalAlloc(windows.GMEM_MOVEABLE, bytes.len) orelse
        return error.OutOfMemory;
    errdefer _ = kernel32.GlobalFree(handle);
    const ptr = kernel32.GlobalLock(handle) orelse return error.OutOfMemory;
    defer _ = kernel32.GlobalUnlock(handle);
    @memcpy(@as([*]u8, @ptrCast(ptr)), bytes);
    return handle;
}

/// Open the clipboard. Only one program can have it open, usually for a
/// moment, so this tries again for up to 150 ms.
fn open(hwnd: windows.HWND) bool {
    for ([_]i64{ 10, 20, 40, 80 }) |delay| {
        if (user32.OpenClipboard(hwnd).toBool()) return true;
        std.Io.sleep(global.io(), .fromMilliseconds(delay), .awake) catch {};
    }
    if (user32.OpenClipboard(hwnd).toBool()) return true;
    log.warn("failed to open the clipboard err={}", .{windows.GetLastError()});
    return false;
}

/// The representations of a write that the clipboard can hold. The rest is
/// dropped.
pub const Contents = struct {
    text: ?[]const u8 = null,
    html: ?[]const u8 = null,

    /// Returns null if there is nothing that the clipboard can hold.
    pub fn init(contents: []const apprt.ClipboardContent) ?Contents {
        var result: Contents = .{};
        for (contents) |content| {
            if (terminal.clipboard.isTextMime(content.mime)) {
                if (result.text == null) result.text = content.data;
            } else if (std.mem.eql(u8, content.mime, "text/html")) {
                if (result.html == null) result.html = content.data;
            } else {
                log.debug("dropping clipboard contents mime={s}", .{content.mime});
            }
        }
        if (result.text == null and result.html == null) return null;
        return result;
    }
};

test Contents {
    const testing = std.testing;

    // A normal copy
    try testing.expectEqualDeep(
        Contents{ .text = "a", .html = "<b>a</b>" },
        Contents.init(&.{
            .{ .mime = "text/plain", .data = "a" },
            .{ .mime = "text/html", .data = "<b>a</b>" },
        }),
    );
    try testing.expectEqualDeep(
        Contents{ .html = "<b>a</b>" },
        Contents.init(&.{.{ .mime = "text/html", .data = "<b>a</b>" }}),
    );

    // Programs have several names for text. The first one counts.
    try testing.expectEqualDeep(
        Contents{ .text = "a" },
        Contents.init(&.{
            .{ .mime = "image/png", .data = "\x89PNG" },
            .{ .mime = "UTF8_STRING", .data = "a" },
            .{ .mime = "text/plain", .data = "b" },
        }),
    );

    // Clearing the clipboard isn't the same as having nothing to write.
    try testing.expectEqualDeep(
        Contents{ .text = "" },
        Contents.init(&.{.{ .mime = "text/plain", .data = "" }}),
    );
    try testing.expectEqualDeep(
        null,
        Contents.init(&.{.{ .mime = "image/png", .data = "\x89PNG" }}),
    );
}

/// Convert text from the core for the clipboard, where lines end with CRLF.
fn encodeText(alloc: Allocator, text: []const u8) Allocator.Error![:0]u16 {
    var crlf: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
    defer crlf.deinit(alloc);
    for (text, 0..) |char, i| {
        if (char == '\n' and (i == 0 or text[i - 1] != '\r')) try crlf.append(alloc, '\r');
        try crlf.append(alloc, char);
    }
    return message.utf16Alloc(alloc, crlf.items);
}

test encodeText {
    const testing = std.testing;

    const cases = .{
        .{ "", L("") },
        .{ "한글 👻", L("한글 👻") },
        .{ "a\nb\n", L("a\r\nb\r\n") },
        .{ "\n\na", L("\r\n\r\na") },
        .{ "a\r\nb\nc\rd", L("a\r\nb\r\nc\rd") },
        .{ "a\xFF\nb", L("a\u{FFFD}\r\nb") },
        .{ "\xED\x95\n", L("\u{FFFD}\r\n") },
    };
    inline for (cases) |case| {
        const actual = try encodeText(testing.allocator, case[0]);
        defer testing.allocator.free(actual);
        try testing.expectEqualSlices(u16, case[1], actual);
    }
}

/// Convert text from the clipboard for the core, where lines end with LF. The
/// core would type Enter for both the CR and the LF.
fn decodeText(alloc: Allocator, text: []const u16) Allocator.Error![]u8 {
    const utf8 = try alloc.print("{f}", .{std.unicode.fmtUtf16Le(text)});
    defer alloc.free(utf8);
    return std.mem.replaceOwned(u8, alloc, utf8, "\r\n", "\n");
}

test decodeText {
    const testing = std.testing;

    const cases = .{
        .{ L(""), "" },
        .{ L("한글 👻"), "한글 👻" },
        .{ L("a\r\nb\r\n"), "a\nb\n" },
        .{ L("\r\n\r\na"), "\n\na" },
        .{ L("a\nb\rc"), "a\nb\rc" },
        .{ &[_]u16{ 'a', 0xD800, 'b' }, "a\u{FFFD}b" },
        .{ &[_]u16{ 0xDC7B, '\r', '\n' }, "\u{FFFD}\n" },
    };
    inline for (cases) |case| {
        const actual = try decodeText(testing.allocator, case[0]);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case[1], actual);
    }
}

/// Wrap HTML the way that the "HTML Format" of the clipboard wants it.
/// https://learn.microsoft.com/en-us/windows/win32/dataxchg/html-clipboard-format
fn encodeHtml(alloc: Allocator, html: []const u8) Allocator.Error![:0]u8 {
    const header = "Version:0.9\r\n" ++
        "StartHTML:{d:0>10}\r\n" ++
        "EndHTML:{d:0>10}\r\n" ++
        "StartFragment:{d:0>10}\r\n" ++
        "EndFragment:{d:0>10}\r\n";
    const prefix = "<html><body><!--StartFragment-->";
    const suffix = "<!--EndFragment--></body></html>";

    const valid = try alloc.print("{f}", .{std.unicode.fmtUtf8(html)});
    defer alloc.free(valid);

    // The offsets are in bytes and have a fixed width, so that they don't
    // change the length of the header.
    const start_html = comptime std.fmt.count(header, .{ 0, 0, 0, 0 });
    const start_fragment = start_html + prefix.len;
    const end_fragment = start_fragment + valid.len;
    const end_html = end_fragment + suffix.len;
    return alloc.printSentinel(
        header ++ prefix ++ "{s}" ++ suffix,
        .{ start_html, end_html, start_fragment, end_fragment, valid },
        0,
    );
}

test encodeHtml {
    const testing = std.testing;

    const cases = .{
        .{ "<b>a</b>", "<b>a</b>" },
        .{ "<b>한글 👻</b>\n", "<b>한글 👻</b>\n" },
        .{ "a\xFFb", "a\u{FFFD}b" },
        .{ "", "" },
    };
    inline for (cases) |case| {
        const actual = try encodeHtml(testing.allocator, case[0]);
        defer testing.allocator.free(actual);

        try testing.expect(std.mem.startsWith(u8, actual, "Version:0.9\r\n"));
        const start_html = try testOffset(actual, "StartHTML:");
        const end_html = try testOffset(actual, "EndHTML:");
        const start_fragment = try testOffset(actual, "StartFragment:");
        const end_fragment = try testOffset(actual, "EndFragment:");
        try testing.expectEqualStrings(
            "<html><body><!--StartFragment-->" ++ case[1] ++ "<!--EndFragment--></body></html>",
            actual[start_html..end_html],
        );
        try testing.expectEqualStrings(case[1], actual[start_fragment..end_fragment]);
        try testing.expectEqual(actual.len, end_html);
    }
}

/// Read an offset from the header like a program that pastes would.
fn testOffset(data: []const u8, name: []const u8) !usize {
    var lines = std.mem.splitSequence(u8, data, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, name))
            return std.fmt.parseInt(usize, line[name.len..], 10);
    }
    return error.MissingOffset;
}
