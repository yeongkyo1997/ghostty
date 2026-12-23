//! What the user sees of clipboard contents before they confirm a request.
//! The contents can come from a program that wants to mislead the user, so
//! this shows where it cuts text and which characters act on the terminal or
//! change the order of the text.
const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../../terminal/main.zig");

/// The dialog grows with its text, up to pushing its buttons off the screen.
const max_lines = 10;
const max_line_chars = 80;

/// Contents are anything with a `mime` and `data`. The first text is shown,
/// which is also the one that gets on the clipboard. Of the rest, this only
/// says what it is.
pub fn format(alloc: Allocator, contents: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const text_index: ?usize = for (contents, 0..) |content, i| {
        if (terminal.clipboard.isTextMime(content.mime)) break i;
    } else null;
    if (text_index) |i| {
        const valid = try alloc.print("{f}", .{std.unicode.fmtUtf8(contents[i].data)});
        defer alloc.free(valid);
        writeText(&out.writer, valid) catch return error.OutOfMemory;
    }

    var others: usize = 0;
    for (contents, 0..) |content, i| {
        if (i == text_index) continue;
        others += 1;
        if (others > max_lines) continue;
        const mime = try alloc.print("{f}", .{std.unicode.fmtUtf8(content.mime)});
        defer alloc.free(mime);
        if (out.written().len > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
        writeOther(&out.writer, mime, content.data.len) catch return error.OutOfMemory;
    }
    if (others > max_lines) out.writer.print(
        "\n… {f}",
        .{Count{ .n = others - max_lines, .unit = "more format" }},
    ) catch return error.OutOfMemory;

    if (out.written().len == 0) return alloc.dupe(u8, "(empty)");
    return out.toOwnedSlice();
}

fn writeText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    // The end of the last line isn't another line.
    const body = std.mem.cutSuffix(u8, text, "\r\n") orelse
        std.mem.cutSuffix(u8, text, "\n") orelse text;

    var cut = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var i: usize = 0;
    while (i < max_lines) : (i += 1) {
        const line = lines.next() orelse break;
        if (i > 0) try writer.writeByte('\n');
        const is_last = lines.peek() == null;
        const visible = if (is_last) line else std.mem.cutSuffix(u8, line, "\r") orelse line;
        if (try writeLine(writer, visible)) cut = true;
    }

    const rest = lines.rest();
    const more = if (lines.peek() == null) 0 else std.mem.countScalar(u8, rest, '\n') + 1;
    // It would type Enter, but can't be seen like the others.
    if (more == 0 and body.len < text.len) try writer.writeAll("␊");
    if (!cut and more == 0) return;
    try writer.writeAll("\n… ");
    if (more > 0) try writer.print("{f} ", .{Count{ .n = more, .unit = "more line" }});
    try writer.print("({f} total)", .{Count{
        .n = std.unicode.utf8CountCodepoints(text) catch unreachable,
        .unit = "character",
    }});
}

fn writeOther(writer: *std.Io.Writer, mime: []const u8, size: usize) std.Io.Writer.Error!void {
    _ = try writeLine(writer, mime);
    try writer.print(" ({f})", .{Count{ .n = size, .unit = "byte" }});
}

/// Returns whether the line was too long to write all of it.
fn writeLine(writer: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!bool {
    var len: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const char = std.unicode.utf8Decode(slice) catch unreachable;
        var buf: [8]u8 = undefined;
        const visible, const chars = switch (char) {
            // The control pictures, such as ␛
            0x00...0x1F, 0x7F => .{ picture: {
                const picture: u21 = if (char == 0x7F) 0x2421 else 0x2400 + char;
                const n = std.unicode.utf8Encode(picture, &buf) catch unreachable;
                break :picture buf[0..n];
            }, 1 },

            // The other control characters
            0x80...0x9F,
            // Those that change the direction of text
            0x061C,
            0x200E...0x200F,
            0x202A...0x202E,
            0x2066...0x2069,
            // Line endings that the terminal doesn't have
            0x2028...0x2029,
            => code: {
                const code = std.fmt.bufPrint(&buf, "<U+{X:0>4}>", .{char}) catch unreachable;
                break :code .{ code, code.len };
            },

            else => .{ slice, 1 },
        };
        len += chars;
        if (len > max_line_chars) {
            try writer.writeAll("…");
            return true;
        }
        try writer.writeAll(visible);
    }
    return false;
}

/// Formats as "1 line" or "1,234 lines".
const Count = struct {
    n: usize,
    unit: []const u8,

    pub fn format(self: Count, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [20]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d}", .{self.n}) catch unreachable;
        for (digits, 0..) |digit, i| {
            if (i > 0 and (digits.len - i) % 3 == 0) try writer.writeByte(',');
            try writer.writeByte(digit);
        }
        try writer.print(" {s}{s}", .{ self.unit, if (self.n == 1) "" else "s" });
    }
};

inline fn repeat(comptime text: []const u8, comptime n: usize) []const u8 {
    return comptime repeated: {
        @setEvalBranchQuota(10_000);
        var result: []const u8 = "";
        for (0..n) |_| result = result ++ text;
        break :repeated result;
    };
}

fn testText(expected: []const u8, text: []const u8) !void {
    try testContents(expected, &.{.{ .mime = "text/plain", .data = text }});
}

fn testContents(expected: []const u8, contents: []const terminal.clipboard.Content) !void {
    const testing = std.testing;
    const actual = try format(testing.allocator, contents);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "text that fits" {
    try testText("echo 한글 👻", "echo 한글 👻");
    try testText("a\nb\n\nc", "a\nb\r\n\nc");
    try testText("1\n2\n3\n4\n5\n6\n7\n8\n9\n10␊", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n");
    try testText(repeat("한", 80), repeat("한", 80));
    try testText("a\u{FFFD}b", "a\xFFb");
}

test "text that is cut" {
    try testText(
        "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n… 1 more line (22 characters total)",
        "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\nx",
    );
    try testText(
        repeat("한글\n", 10) ++ "… 1,240 more lines (3,750 characters total)",
        repeat("한글\n", 1250),
    );
    try testText(
        repeat("한", 80) ++ "…\nb\n… (83 characters total)",
        repeat("한", 81) ++ "\nb",
    );
}

test "characters that would be invisible or mislead" {
    try testText("␀␉␛[201~␡", "\x00\t\x1b[201~\x7f");
    // Only a CRLF is a line ending. The rest would type Enter.
    try testText("a␍b␍", "a\rb\r");
    try testText(
        "<U+0085><U+061C><U+200E><U+200F><U+2028><U+2029>",
        "\u{85}\u{61C}\u{200E}\u{200F}\u{2028}\u{2029}",
    );
    try testText("a<U+202A><U+202E>b<U+2066><U+2069>", "a\u{202A}\u{202E}b\u{2066}\u{2069}");
    // A line is as long as it looks, and never ends within a replacement.
    try testText(
        repeat("a", 72) ++ "<U+202E>",
        repeat("a", 72) ++ "\u{202E}",
    );
    try testText(
        repeat("a", 73) ++ "…\n… (75 characters total)",
        repeat("a", 73) ++ "\u{202E}b",
    );
}

test "nothing to see" {
    try testText("(empty)", "");
    try testContents("(empty)", &.{});
}

test "a line ending at the end" {
    // It may be all that runs the command.
    try testText("rm x␊", "rm x\n");
    try testText("rm x␊", "rm x\r\n");
    try testText("␊", "\n");
    try testText("a\n␊", "a\n\n");
}

test "contents that aren't text" {
    try testContents("image/png (1 byte)", &.{.{ .mime = "image/png", .data = "x" }});
    try testContents("한글␊\ntext/html (1,234 bytes)\nUTF8_STRING (5 bytes)", &.{
        .{ .mime = "text/html", .data = repeat("x", 1234) },
        .{ .mime = "text/plain", .data = "한글\n" },
        .{ .mime = "UTF8_STRING", .data = "other" },
    });
    // The program chooses the names.
    try testContents("a␛<U+202E> (0 bytes)", &.{.{ .mime = "a\x1b\u{202E}", .data = "" }});
    try testContents(repeat("a", 80) ++ "… (0 bytes)", &.{
        .{ .mime = repeat("a", 81), .data = "" },
    });
    try testContents(
        repeat("a (0 bytes)\n", 10) ++ "… 2 more formats",
        &@as([12]terminal.clipboard.Content, @splat(.{ .mime = "a", .data = "" })),
    );
}
