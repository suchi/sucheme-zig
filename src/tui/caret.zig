//! The text that shows where in the input an error was raised: the line of the input, and a mark under the column.
//!
//! 誤りの断片(`history.Kind.err`)の本文を作る純粋な関数である。端末にも `Session` にも触れない(スライス 10e)。
//! 位置は、`Session.diagnosticAt` が返す行と桁(1 から数え、桁はコードポイント)である。履歴の欄は、断片の
//! 各行に自分の印(`! `)を付けるので、ここでは付けない。
//!
//! 見せ方:
//!
//!     wrong type of argument to car 5
//!       3 |      (car x)))
//!               ^
//!
//! 印の位置は、表示の桁で数える。全角の文字は 2 桁、結合文字は 0 桁、制御文字は `^A` の 2 桁である
//! (`line_editor/width.zig` の `cellWidth`。画面が文字を描く形と同じ)。長い行は、印の周りの
//! `window_cells` 桁だけを見せ、切った側に `...` を付ける。

const std = @import("std");
const sucheme = @import("sucheme");
const width = @import("../line_editor/root.zig").width;

const Allocator = std.mem.Allocator;
const Location = sucheme.Session.Location;

/// The most cells of the input line the text shows, not counting the `...` of a cut side.
pub const window_cells: usize = 72;

/// How many cells of the line are shown before the mark when the line is cut at its start.
const lead_cells: usize = 30;

const ellipsis = "...";

/// The text for `message` raised at `at` in `input`: the message, the line of the input, and the mark.
/// Every line ends with a newline. When `input` has no line `at.line`, the text is the message alone.
///
/// 入力は妥当な UTF-8 である(評価の入口が検査する)。桁が行の終わりを超えるときは、印を行の終わりに置く。
pub fn describe(gpa: Allocator, input: []const u8, at: Location, message: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, message);
    try out.append(gpa, '\n');
    const line = lineOf(input, at.line) orelse return out.toOwnedSlice(gpa);

    // 印の桁(行の先頭からの表示の桁)。
    var caret_cell: usize = 0;
    {
        var it = std.unicode.Utf8View.initUnchecked(line).iterator();
        var n: u32 = 1;
        while (n < at.column) : (n += 1) {
            const cp = it.nextCodepoint() orelse break;
            caret_cell += width.cellWidth(cp);
        }
    }
    const left_cell = if (caret_cell > lead_cells) caret_cell - lead_cells else 0;

    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(gpa);
    if (left_cell > 0) try shown.appendSlice(gpa, ellipsis);
    var first_cell: ?usize = null;
    var cell: usize = 0;
    var used: usize = 0;
    var cut = false;
    var it = std.unicode.Utf8View.initUnchecked(line).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        const w = width.cellWidth(cp);
        const start = cell;
        cell += w;
        // 切る側より前の文字は、見せない(桁をまたぐ全角の文字も見せない)。
        if (start < left_cell) continue;
        if (first_cell == null) first_cell = start;
        if (used + w > window_cells) {
            cut = true;
            break;
        }
        used += w;
        try shown.appendSlice(gpa, slice);
    }
    if (cut) try shown.appendSlice(gpa, ellipsis);

    const gutter = try std.fmt.allocPrint(gpa, "  {d} | ", .{at.line});
    defer gpa.free(gutter);
    try out.appendSlice(gpa, gutter);
    try out.appendSlice(gpa, shown.items);
    try out.append(gpa, '\n');

    // 行の終わりを超えた桁も、印は表示の桁の末尾に置く。
    const shift = (if (left_cell > 0) ellipsis.len else 0) + (caret_cell - (first_cell orelse caret_cell));
    try out.appendNTimes(gpa, ' ', gutter.len + shift);
    try out.appendSlice(gpa, "^\n");
    return out.toOwnedSlice(gpa);
}

/// The line `number` (from 1) of `text`, without its line ending, or null when `text` has no such line.
/// 行の終わりは LF、CR LF、CR のどれでもよい(位置の数え方と同じ。`positions.Cursor`)。
fn lineOf(text: []const u8, number: u32) ?[]const u8 {
    if (number == 0) return null;
    var start: usize = 0;
    var n: u32 = 1;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const crlf = c == '\r' and i + 1 < text.len and text[i + 1] == '\n';
        if (c != '\n' and c != '\r') continue;
        if (n == number) return text[start..i];
        if (crlf) i += 1;
        start = i + 1;
        n += 1;
    }
    // 行の終わりで終わらない最後の行。
    if (n == number and start < text.len) return text[start..];
    return null;
}

// ---- tests ----

const testing = std.testing;

/// Expects `describe` to give the message `m`, then the line `shown` of the input numbered `number`, then a mark
/// under cell `mark_cells` of the shown line (counted from 0).
/// `s` repeated `n` times, at compile time.
fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime {
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const out = buf;
        return &out;
    }
}

fn expectMark(input: []const u8, number: u32, column: u32, shown: []const u8, mark_cells: usize) !void {
    const got = try describe(testing.allocator, input, .{ .line = number, .column = column }, "m");
    defer testing.allocator.free(got);
    const gutter = try std.fmt.allocPrint(testing.allocator, "  {d} | ", .{number});
    defer testing.allocator.free(gutter);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try want.appendSlice(testing.allocator, "m\n");
    try want.appendSlice(testing.allocator, gutter);
    try want.appendSlice(testing.allocator, shown);
    try want.append(testing.allocator, '\n');
    try want.appendNTimes(testing.allocator, ' ', gutter.len + mark_cells);
    try want.appendSlice(testing.allocator, "^\n");
    try testing.expectEqualStrings(want.items, got);
}

test {
    std.testing.refAllDecls(@This());
}

test "the mark stands under the column of the line the error is in" {
    try expectMark("(+ 1 (car 2))\n", 1, 6, "(+ 1 (car 2))", 5);
    try expectMark("(car 1)\n", 1, 1, "(car 1)", 0);
}

test "only the line of the error is shown, counted with each kind of line ending" {
    try expectMark("(define (f x)\n  (+ 1\n     (car x)))\n", 3, 6, "     (car x)))", 5);
    try expectMark("(define (f x)\r\n  (+ 1\r\n     (car x)))\r\n", 3, 6, "     (car x)))", 5);
    try expectMark("(define (f x)\r  (+ 1\r     (car x)))\r", 3, 6, "     (car x)))", 5);
    // 最後の行が行の終わりで終わらないとき。
    try expectMark("1\n(car 1)", 2, 1, "(car 1)", 0);
}

test "wide characters take two cells and combining characters none, as the screen draws them" {
    // 「"あい" 」は、文字で 5、表示の桁で 7。`(car` は 6 文字目で、7 桁目から始まる。
    try expectMark("\"あい\" (car 7)\n", 1, 6, "\"あい\" (car 7)", 7);
    // 結合アクセント(U+0301)は、桁を進めない。`"é" ` の表示の桁は 4。
    try expectMark("\"e\u{301}\" (car 7)\n", 1, 6, "\"e\u{301}\" (car 7)", 4);
}

test "a control character takes the two cells the screen draws it in" {
    // タブは `^I` の 2 桁で描かれる。
    try expectMark("\t(car 1)\n", 1, 2, "\t(car 1)", 2);
}

test "a column past the end of the line puts the mark at its end" {
    try expectMark("(car\n", 1, 40, "(car", 4);
}

test "a line number of two digits widens the gutter, and the mark follows it" {
    try expectMark("\n\n\n\n\n\n\n\n\n(car 1)\n", 10, 1, "(car 1)", 0);
}

test "no line of the position gives the message alone" {
    for ([_]struct { []const u8, u32 }{ .{ "(car 1)\n", 2 }, .{ "", 1 }, .{ "(car 1)\n", 0 } }) |c| {
        const got = try describe(testing.allocator, c[0], .{ .line = c[1], .column = 1 }, "m");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("m\n", got);
    }
}

test "a long line is cut on the right when the mark is near its start" {
    const input = "(car " ++ comptime rep("a", 100) ++ ")\n";
    try expectMark(input, 1, 1, "(car " ++ comptime rep("a", (window_cells - 5)) ++ "...", 0);
}

test "a long line is cut on both sides around a mark far from its start, and the mark stays under its column" {
    const input = comptime rep("a", 100) ++ "(car 1)" ++ rep("b", 100) ++ "\n";
    // 左の 70 桁を捨て、`...` のあとに 30 桁、そして `(car 1)` が続く。
    const shown = "..." ++ comptime rep("a", lead_cells) ++ "(car 1)" ++ rep("b", (window_cells - lead_cells - 7)) ++ "...";
    try expectMark(input, 1, 101, shown, 3 + lead_cells);
}

test "the cut falls between characters: a wide character that would straddle the edge is dropped, not split" {
    // 左の端が全角の文字の途中になるとき、その文字は見せない。印の位置は、見せた文字からの桁で数える。
    const input = comptime rep("あ", 40) ++ "(car 1)\n";
    const got = try describe(testing.allocator, input, .{ .line = 1, .column = 41 }, "m");
    defer testing.allocator.free(got);
    try testing.expect(std.unicode.utf8ValidateSlice(got));
    var lines = std.mem.splitScalar(u8, got, '\n');
    _ = lines.next();
    const src = lines.next().?;
    const mark = lines.next().?;
    // 見せた行で `(` の前の表示の桁と、印の前の空白の数は、同じ(行番号の欄の幅は、どちらにも含まれる)。
    const before = src[0..std.mem.indexOf(u8, src, "(car").?];
    var cells: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(before).iterator();
    while (it.nextCodepoint()) |cp| cells += width.cellWidth(cp);
    try testing.expectEqual(cells, mark.len - 1);
}
