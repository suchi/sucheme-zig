//! Drawing of the editor pane for the TUI (docs/plans/0033-phase11-editor.md, 11b).
//!
//! 編集の欄を描く純粋な部品である。端末にも入出力にも触れない。書き込み先は、呼び出し側が渡す
//! `std.Io.Writer` で、書き出す文字列の比較でテストできる(`screen.zig` と同じ作り)。
//!
//! 欄の形:
//! - 欄は、画面の `top_row` 行目から `rows` 行を占め、画面の幅 `cols` を使い切る。各行は絶対位置
//!   (`CSI row;1H`)で描き、描く前に行を消す(`CSI K`)。消してから書くのは、行の最後の桁まで書いた
//!   あとの `CSI K` が、最後の桁の文字を消す端末があるためである。
//! - 1行は、テキストの1つの論理行(`\n` で区切られた部分)である。折り返さない。欄の右端を超える行は、
//!   右端の桁に `$` を置いて、超えたことを示す(Emacs の切り詰めと同じ印)。
//! - 行の左に、行の番号を右寄せで置き、1桁の空白で本文と分ける(行番号の欄)。幅は、テキストの行の数の
//!   桁数で決まる。画面の幅が、行番号の欄と本文の1桁に足りないときは、行番号を描かない。
//! - テキストの最後の行より下の行は、空にする。
//!
//! 桁の数え方: タブは、次の 8 の倍数の桁まで進む(タブ位置。計画書 0033 の決定7)。それ以外は、
//! `line_editor/width.zig` の `cellWidth` と同じで、制御文字は `^A` の2桁、C1 の制御文字は U+FFFD の
//! 1桁、全角は2桁、結合文字は0桁である。桁は、論理行の先頭から数える(行番号の欄を含まない)。
//! カーソルの上下の移動(`editor.zig`)も、この数え方を使う。
//!
//! スクロール: 縦は、欄の最上行に来る論理行の番号(`Scroll.top`)で、横は、本文の左端に来る桁
//! (`Scroll.left`)で持つ。`follow` が、カーソルが欄の中に見えるように、最小の量だけずらす。

const std = @import("std");
const width = @import("../line_editor/width.zig");

/// The distance between tab stops, in columns.
pub const tab_width: usize = 8;

/// The columns a character takes when it starts at column `col` of its line.
pub fn cells(cp: u21, col: usize) usize {
    if (cp == '\t') return tab_width - col % tab_width;
    return width.cellWidth(cp);
}

const Decoded = struct { cp: u21, next: usize };

/// The character that starts at byte `i` of `text`, and where the next one starts.
///
/// Why: 欄が受け取るテキストは、バッファの不変条件で正しい UTF-8 である。それでも、描画が不正な列で
/// 止まらないよう、解読できないバイトは U+FFFD の1バイトとして進む。
fn decodeAt(text: []const u8, i: usize) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = 0xFFFD, .next = i + 1 };
    if (i + len > text.len) return .{ .cp = 0xFFFD, .next = i + 1 };
    const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return .{ .cp = 0xFFFD, .next = i + 1 };
    return .{ .cp = cp, .next = i + len };
}

/// The display column of byte `pos`, counted from `line_start`, the start of its line.
pub fn column(text: []const u8, line_start: usize, pos: usize) usize {
    var col: usize = 0;
    var i = line_start;
    while (i < pos) {
        const d = decodeAt(text, i);
        col += cells(d.cp, col);
        i = d.next;
    }
    return col;
}

/// The position on the line `[start, end)` at display column `goal`, or `end` when the line is shorter.
///
/// 目標の桁が、全角の文字やタブの途中にあるときは、その文字の手前に止まる。幅0の結合文字は、目標の桁に
/// 着いたあとも、基底の文字の一部として進む(`line_editor/buffer.zig` の上下の移動と同じ)。
pub fn posAtColumn(text: []const u8, start: usize, end: usize, goal: usize) usize {
    var col: usize = 0;
    var i = start;
    while (i < end) {
        const d = decodeAt(text, i);
        const c = cells(d.cp, col);
        if (col + c > goal) break;
        col += c;
        i = d.next;
    }
    return i;
}

/// The number of the line that contains byte `pos`, counted from 0.
pub fn lineIndex(text: []const u8, pos: usize) usize {
    return std.mem.countScalar(u8, text[0..pos], '\n');
}

/// The number of lines of `text`. An empty text, and a text that ends with `\n`, have a last line that is empty.
pub fn lineCount(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + 1;
}

/// The start of line `n` (counted from 0), or null when the text has fewer lines.
pub fn lineStartAt(text: []const u8, n: usize) ?usize {
    var start: usize = 0;
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return null;
        start = nl + 1;
    }
    return start;
}

fn lineStartOf(text: []const u8, pos: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, text[0..pos], '\n')) |i| i + 1 else 0;
}

fn lineEndFrom(text: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
}

fn digits(n: usize) usize {
    var k: usize = 1;
    var v = n / 10;
    while (v > 0) : (v /= 10) k += 1;
    return k;
}

/// The columns of the line-number gutter, with the space after the numbers, or 0 when the screen is too narrow
/// for the gutter and one column of text.
pub fn gutterWidth(line_count: usize, cols: usize) usize {
    const g = digits(line_count) + 1;
    return if (cols > g) g else 0;
}

/// How far the pane is scrolled.
pub const Scroll = struct {
    /// The line (counted from 0) at the top row of the pane.
    top: usize = 0,
    /// The display column at the left edge of the text.
    left: usize = 0,
};

/// `scroll` moved as little as it takes for the cursor to be inside a pane of `rows` by `cols`.
///
/// 横は、本文の最後の桁を `$` の印のために空け、カーソルの文字(全角やタブは2桁以上)の終わりまでを、その
/// 手前に収める。カーソルが行末にあるときは、1桁として数える。文字が欄より広いときは、文字の始まりを左端にする。
pub fn follow(text: []const u8, cursor: usize, scroll: Scroll, rows: usize, cols: usize) Scroll {
    var s = scroll;
    const r = @max(rows, 1);
    const line = lineIndex(text, cursor);
    if (line < s.top) {
        s.top = line;
    } else if (line >= s.top + r) {
        s.top = line + 1 - r;
    }
    const text_cols = cols - gutterWidth(lineCount(text), cols);
    const usable = if (text_cols > 1) text_cols - 1 else 1;
    const col = column(text, lineStartOf(text, cursor), cursor);
    const at_end = cursor >= text.len or text[cursor] == '\n';
    const w = if (at_end) 1 else @max(cells(decodeAt(text, cursor).cp, col), 1);
    if (col + w > s.left + usable) s.left = col + w - usable;
    if (col < s.left) s.left = col;
    return s;
}

/// What `draw` draws.
pub const View = struct {
    text: []const u8,
    cursor: usize,
    /// The byte position of a character to draw in reverse video (the matching parenthesis. 計画書 0034 の 12c)。
    /// 欄の外(上下に外れた行、左右に外れた桁、`$` の印の下)にあれば、描かない。文字の先頭でなければ、何も強調しない。
    highlight: ?usize = null,
    scroll: Scroll,
    /// The screen row of the top of the pane, counted from 1.
    top_row: usize,
    rows: usize,
    cols: usize,
};

/// Where the cursor of the pane is on the screen, counted from 1.
pub const Cursor = struct {
    row: usize,
    col: usize,
};

/// Writes the escape sequences that draw the pane, and returns where the cursor is on the screen.
///
/// カーソルの位置は、書き出さない。欄の間でどこにカーソルを置くかは、呼び出し側が決める。カーソルが
/// 欄の外にある(`follow` を通していない)ときは、欄の端に寄せた位置を返す。
pub fn draw(w: *std.Io.Writer, view: View) std.Io.Writer.Error!Cursor {
    const text = view.text;
    const g = gutterWidth(lineCount(text), view.cols);
    const text_cols = view.cols - g;
    var start: ?usize = lineStartAt(text, view.scroll.top);
    var r: usize = 0;
    while (r < view.rows) : (r += 1) {
        try w.print("\x1b[{d};1H\x1b[K", .{view.top_row + r});
        const s = start orelse continue;
        if (g > 0) {
            const n = view.scroll.top + r + 1;
            try w.splatByteAll(' ', g - 1 - digits(n));
            try w.print("{d} ", .{n});
        }
        const e = lineEndFrom(text, s);
        const mark: ?usize = if (view.highlight) |h| (if (h >= s and h < e) h - s else null) else null;
        try drawLine(w, text[s..e], view.scroll.left, text_cols, mark);
        start = if (e < text.len) e + 1 else null;
    }
    const line = lineIndex(text, view.cursor);
    const col = column(text, lineStartOf(text, view.cursor), view.cursor);
    const max_row = @max(view.rows, 1) - 1;
    const row_off = if (line < view.scroll.top) 0 else @min(line - view.scroll.top, max_row);
    const col_off = if (col < view.scroll.left) 0 else @min(col - view.scroll.left, text_cols -| 1);
    return .{ .row = view.top_row + row_off, .col = 1 + g + col_off };
}

/// Writes the part of `line` that is seen from column `left`, in `text_cols` columns, with the character that
/// starts at byte `mark` of the line in reverse video.
fn drawLine(w: *std.Io.Writer, line: []const u8, left: usize, text_cols: usize, mark: ?usize) std.Io.Writer.Error!void {
    if (text_cols == 0) return;
    // 右端を超えるかは、見える範囲の終わりまで数えれば分かる(行の全体は走査しない)。幅0の文字だけが
    // 残るときは、超えない。
    const limit = left + text_cols;
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len and col <= limit) {
        const d = decodeAt(line, i);
        col += cells(d.cp, col);
        i = d.next;
    }
    const overflow = col > limit;
    const avail = if (overflow) text_cols - 1 else text_cols;

    col = 0;
    i = 0;
    var out: usize = 0;
    while (i < line.len) {
        const from = i;
        const d = decodeAt(line, i);
        const c = cells(d.cp, col);
        const begin = col;
        col += c;
        i = d.next;
        if (col <= left) continue;
        if (begin < left) {
            // 左端にまたがる文字(全角、タブ)は、見える桁の分だけ空白にする。
            const n = @min(col - left, avail - out);
            try w.splatByteAll(' ', n);
            out += n;
            continue;
        }
        if (out + c > avail) break;
        // 反転は、文字の分の桁だけを覆い、桁を足さない(行編集の `render.zig` と同じ)。
        const reverse = mark == from;
        if (reverse) try w.writeAll("\x1b[7m");
        try writeGlyph(w, line[from..i], d.cp, c);
        if (reverse) try w.writeAll("\x1b[27m");
        out += c;
    }
    if (overflow) {
        try w.splatByteAll(' ', avail - out);
        try w.writeByte('$');
    }
}

/// Writes one character as the terminal is to show it, in `c` columns: a tab as spaces, a control character as
/// `^A`, a C1 control character or an undecodable byte as U+FFFD, and any other character as its bytes.
fn writeGlyph(w: *std.Io.Writer, bytes: []const u8, cp: u21, c: usize) std.Io.Writer.Error!void {
    if (cp == '\t') return w.splatByteAll(' ', c);
    if (cp < 0x20 or cp == 0x7f) {
        try w.writeByte('^');
        return w.writeByte(if (cp == 0x7f) '?' else @as(u8, @intCast(cp)) + 64);
    }
    if ((cp >= 0x80 and cp < 0xa0) or cp == 0xFFFD) return w.writeAll("\u{FFFD}");
    return w.writeAll(bytes);
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

test "a tab advances to the next tab stop, and other characters take the columns the line editor gives them" {
    try testing.expectEqual(@as(usize, 8), cells('\t', 0));
    try testing.expectEqual(@as(usize, 5), cells('\t', 3));
    try testing.expectEqual(@as(usize, 1), cells('\t', 7));
    try testing.expectEqual(@as(usize, 8), cells('\t', 8));
    try testing.expectEqual(@as(usize, 1), cells('a', 3));
    try testing.expectEqual(@as(usize, 2), cells(0x3042, 3));
    try testing.expectEqual(@as(usize, 2), cells(0x01, 3));
    try testing.expectEqual(@as(usize, 0), cells(0x301, 3));
    // "ab\tc": `c` は 8 桁目。"あ\tx": 全角の2桁のあと、タブは 6 桁進む。
    try testing.expectEqual(@as(usize, 8), column("ab\tc", 0, 3));
    try testing.expectEqual(@as(usize, 8), column("あ\tx", 0, 4));
    try testing.expectEqual(@as(usize, 9), column("z\nab\tcd", 2, 6));
    try testing.expectEqual(@as(usize, 4), column("\x01\x7fx", 0, 2));
}

test "posAtColumn stops before a tab or a wide character that holds the goal, and at the end of a short line" {
    const t = "a\tbあc";
    try testing.expectEqual(@as(usize, 1), posAtColumn(t, 0, t.len, 4)); // タブ(1〜7桁)の途中
    try testing.expectEqual(@as(usize, 2), posAtColumn(t, 0, t.len, 8)); // `b` の手前
    try testing.expectEqual(@as(usize, 3), posAtColumn(t, 0, t.len, 9)); // `あ` の手前
    try testing.expectEqual(@as(usize, 3), posAtColumn(t, 0, t.len, 10)); // `あ` の途中
    try testing.expectEqual(@as(usize, 6), posAtColumn(t, 0, t.len, 11));
    try testing.expectEqual(t.len, posAtColumn(t, 0, t.len, 100));
    // 結合文字は、基底の文字と一緒に進む。
    const e = "e\u{301}x";
    try testing.expectEqual(@as(usize, 3), posAtColumn(e, 0, e.len, 1));
}

test "lines are counted with an empty last line after a final newline" {
    try testing.expectEqual(@as(usize, 1), lineCount(""));
    try testing.expectEqual(@as(usize, 3), lineCount("a\nb\n"));
    try testing.expectEqual(@as(usize, 0), lineIndex("a\nb\n", 1));
    try testing.expectEqual(@as(usize, 1), lineIndex("a\nb\n", 2));
    try testing.expectEqual(@as(usize, 2), lineIndex("a\nb\n", 4));
    try testing.expectEqual(@as(?usize, 0), lineStartAt("a\nb\n", 0));
    try testing.expectEqual(@as(?usize, 2), lineStartAt("a\nb\n", 1));
    try testing.expectEqual(@as(?usize, 4), lineStartAt("a\nb\n", 2));
    try testing.expectEqual(@as(?usize, null), lineStartAt("a\nb\n", 3));
}

test "the gutter is as wide as the number of the last line and a space, and is dropped on a narrow screen" {
    try testing.expectEqual(@as(usize, 2), gutterWidth(9, 80));
    try testing.expectEqual(@as(usize, 3), gutterWidth(10, 80));
    try testing.expectEqual(@as(usize, 4), gutterWidth(100, 80));
    try testing.expectEqual(@as(usize, 2), gutterWidth(1, 3));
    try testing.expectEqual(@as(usize, 0), gutterWidth(1, 2));
    try testing.expectEqual(@as(usize, 0), gutterWidth(1, 0));
}

/// What `drawn` gives back: the escape sequences, and the cursor.
const Drawn = struct {
    text: []u8,
    cursor: Cursor,

    fn deinit(self: Drawn) void {
        testing.allocator.free(self.text);
    }
};

fn drawn(view: View) !Drawn {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const cursor = try draw(&out.writer, view);
    return .{ .text = try out.toOwnedSlice(), .cursor = cursor };
}

test "draw writes each row at its place with the line number, and clears the rows below the text" {
    const d = try drawn(.{ .text = "(define x 1)\n(display x)", .cursor = 0, .scroll = .{}, .top_row = 2, .rows = 4, .cols = 20 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[2;1H\x1b[K1 (define x 1)" ++
            "\x1b[3;1H\x1b[K2 (display x)" ++
            "\x1b[4;1H\x1b[K" ++
            "\x1b[5;1H\x1b[K",
        d.text,
    );
    try testing.expectEqual(Cursor{ .row = 2, .col = 3 }, d.cursor);
}

test "draw expands a tab to the next tab stop and makes control characters visible" {
    const d = try drawn(.{ .text = "a\tb\nx\x01\x7f\xc2\x85y", .cursor = 2, .scroll = .{}, .top_row = 1, .rows = 2, .cols = 30 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[1;1H\x1b[K1 a       b" ++
            "\x1b[2;1H\x1b[K2 x^A^?\u{FFFD}y",
        d.text,
    );
    // カーソルは `b` の上: 行番号の欄の2桁のあと、8 桁目。
    try testing.expectEqual(Cursor{ .row = 1, .col = 11 }, d.cursor);
}

test "a line wider than the pane is cut and marked with a dollar at the right edge" {
    // 10 桁の画面で、本文は 8 桁。
    const d = try drawn(.{ .text = "abcdefghij\nabcdefgh\nabcdefgh\u{301}\nabcdefあい", .cursor = 0, .scroll = .{}, .top_row = 1, .rows = 4, .cols = 10 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[1;1H\x1b[K1 abcdefg$" ++
            // ちょうど 8 桁の行と、そのあとに幅0の文字だけが続く行は、超えない。
            "\x1b[2;1H\x1b[K2 abcdefgh" ++
            "\x1b[3;1H\x1b[K3 abcdefgh\u{301}" ++
            // 全角の文字が、`$` の手前の1桁に入らないときは、空白で埋める。
            "\x1b[4;1H\x1b[K4 abcdef $",
        d.text,
    );
}

test "a scrolled view shows the lines from the top and the columns from the left" {
    const d = try drawn(.{ .text = "a\nabcdefghij\naあbc\n\tx", .cursor = 4, .scroll = .{ .top = 1, .left = 2 }, .top_row = 1, .rows = 3, .cols = 10 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[1;1H\x1b[K2 cdefghij" ++
            // 左端にまたがる全角の文字(1〜2桁)とタブ(0〜7桁)は、見える桁の分だけ空白になる。
            "\x1b[2;1H\x1b[K3 " ++ " bc" ++
            "\x1b[3;1H\x1b[K4 " ++ "      x",
        d.text,
    );
    // カーソルは2行目の `c`(桁 2)の上で、左へ 2 桁ずれているので、本文の左端にある。
    try testing.expectEqual(Cursor{ .row = 1, .col = 3 }, d.cursor);
}

test "the gutter grows with the number of lines and right-aligns the numbers" {
    const ten = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9";
    const d = try drawn(.{ .text = ten, .cursor = ten.len, .scroll = .{ .top = 8 }, .top_row = 5, .rows = 3, .cols = 20 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[5;1H\x1b[K 9 8" ++
            "\x1b[6;1H\x1b[K10 9" ++
            "\x1b[7;1H\x1b[K",
        d.text,
    );
    try testing.expectEqual(Cursor{ .row = 6, .col = 5 }, d.cursor);
}

test "a screen too narrow for the gutter shows the text alone" {
    const d = try drawn(.{ .text = "abc", .cursor = 1, .scroll = .{}, .top_row = 1, .rows = 1, .cols = 2 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[Ka$", d.text);
    try testing.expectEqual(Cursor{ .row = 1, .col = 2 }, d.cursor);
}

test "follow scrolls down and up by as little as it takes" {
    const t = "0\n1\n2\n3\n4\n5";
    // 3 行の欄で、5 行目(番号 4)へ: 最上行は 2。
    try testing.expectEqual(Scroll{ .top = 2 }, follow(t, 8, .{}, 3, 20));
    // 欄の中なら、ずらさない。
    try testing.expectEqual(Scroll{ .top = 2 }, follow(t, 6, .{ .top = 2 }, 3, 20));
    // 上へ出たら、その行を最上行にする。
    try testing.expectEqual(Scroll{ .top = 1 }, follow(t, 2, .{ .top = 2 }, 3, 20));
    // 高さ 0 は 1 として扱う。
    try testing.expectEqual(Scroll{ .top = 5 }, follow(t, 10, .{}, 0, 20));
}

test "follow scrolls sideways and keeps the last column free for the dollar" {
    // 10 桁の画面で、本文は 8 桁。カーソルは 7 桁目までに収める。
    const t = "abcdefghijklmnop";
    try testing.expectEqual(Scroll{}, follow(t, 6, .{}, 1, 10));
    try testing.expectEqual(Scroll{ .left = 1 }, follow(t, 7, .{}, 1, 10));
    try testing.expectEqual(Scroll{ .left = 9 }, follow(t, 15, .{}, 1, 10));
    // 左へ出たら、カーソルの桁を左端にする。
    try testing.expectEqual(Scroll{ .left = 2 }, follow(t, 2, .{ .left = 9 }, 1, 10));
    // タブの桁で数える。
    try testing.expectEqual(Scroll{ .left = 10 }, follow("\t\tx", 2, .{}, 1, 10));
}

test "follow keeps the whole character at the cursor in view, a wide character or a tab" {
    // 10 桁の画面で、本文は 8 桁、カーソルの文字は 7 桁目までに収める。
    const t = "abcdefあいうえお";
    const s = follow(t, 6, .{}, 1, 10);
    try testing.expectEqual(Scroll{ .left = 1 }, s);
    const d = try drawn(.{ .text = t, .cursor = 6, .scroll = s, .top_row = 1, .rows = 1, .cols = 10 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 bcdefあ$", d.text);
    // タブ(1〜7桁)の上のカーソル。
    try testing.expectEqual(Scroll{ .left = 1 }, follow("x\ty", 1, .{}, 1, 10));
    // 欄より広いタブは、始まりを左端にする。
    try testing.expectEqual(Scroll{ .left = 0 }, follow("\tx", 0, .{ .left = 3 }, 1, 5));
}

test "follow at the edges: the row just below the pane, and the column just left of it" {
    const t = "0\n1\n2\n3\n4";
    try testing.expectEqual(Scroll{ .top = 1 }, follow(t, 6, .{}, 3, 20));
    try testing.expectEqual(Scroll{ .top = 0 }, follow(t, 4, .{}, 3, 20));
    const long = "abcdefghijklmnop";
    try testing.expectEqual(Scroll{ .left = 4 }, follow(long, 4, .{ .left = 5 }, 1, 10));
    try testing.expectEqual(Scroll{ .left = 5 }, follow(long, 5, .{ .left = 5 }, 1, 10));
}

test "draw hides a combining character whose base is left of the view" {
    const d = try drawn(.{ .text = "e\u{301}x", .cursor = 3, .scroll = .{ .left = 1 }, .top_row = 1, .rows = 1, .cols = 10 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 x", d.text);
}

test "draw writes U+009B as U+FFFD and 0x1F as ^_, so no control sequence reaches the terminal" {
    const d = try drawn(.{ .text = "a\xc2\x9bb\x1fc", .cursor = 0, .scroll = .{}, .top_row = 1, .rows = 1, .cols = 20 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 a\u{FFFD}b^_c", d.text);
}

test "the spaces of a tab across the left edge are cut to the room before the dollar" {
    // 5 桁の画面で、本文は 3 桁。タブ(0〜7桁)は、左へ 2 桁ずらすと 6 桁が見えるが、`$` の前の 2 桁に切る。
    const d = try drawn(.{ .text = "\tx", .cursor = 0, .scroll = .{ .left = 2 }, .top_row = 1, .rows = 1, .cols = 5 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1   $", d.text);
}

test "the empty last line after a final newline gets its number" {
    const d = try drawn(.{ .text = "a\n", .cursor = 2, .scroll = .{}, .top_row = 1, .rows = 3, .cols = 20 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 a\x1b[2;1H\x1b[K2 \x1b[3;1H\x1b[K", d.text);
    try testing.expectEqual(Cursor{ .row = 2, .col = 3 }, d.cursor);
}

test "the highlighted character is wrapped in reverse video, also on a later line" {
    const d = try drawn(.{ .text = "(a\n b)", .cursor = 0, .highlight = 5, .scroll = .{}, .top_row = 1, .rows = 2, .cols = 20 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 (a\x1b[2;1H\x1b[K2  b\x1b[7m)\x1b[27m", d.text);
    // 反転は桁を足さないので、カーソルの位置は変わらない。
    try testing.expectEqual(Cursor{ .row = 1, .col = 3 }, d.cursor);
}

test "a highlight outside the pane is not drawn, and the rows are drawn as without it" {
    // 開き括弧が欄の上(スクロールで外れた行)にある。
    const text = "(define (f x)\n  (g x)\n  x)";
    const plain = try drawn(.{ .text = text, .cursor = text.len, .scroll = .{ .top = 1 }, .top_row = 3, .rows = 2, .cols = 20 });
    defer plain.deinit();
    const above = try drawn(.{ .text = text, .cursor = text.len, .highlight = 0, .scroll = .{ .top = 1 }, .top_row = 3, .rows = 2, .cols = 20 });
    defer above.deinit();
    try testing.expectEqualStrings(plain.text, above.text);
    try testing.expectEqual(plain.cursor, above.cursor);
    // 欄の下の行。
    const below = try drawn(.{ .text = text, .cursor = 0, .highlight = text.len - 1, .scroll = .{}, .top_row = 1, .rows = 2, .cols = 20 });
    defer below.deinit();
    try testing.expect(std.mem.indexOf(u8, below.text, "\x1b[7m") == null);
    // 左に外れた桁と、`$` の印の下の桁と、右に外れた桁。
    const wide = "(abcdefghij)";
    for ([_]usize{ 0, 6, 11 }) |h| {
        const cut = try drawn(.{ .text = wide, .cursor = 2, .highlight = h, .scroll = .{ .left = 1 }, .top_row = 1, .rows = 1, .cols = 8 });
        defer cut.deinit();
        try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 abcde$", cut.text);
    }
    // 範囲の外の位置と、文字の途中の位置も、何も強調しない。
    for ([_]usize{ 100, 2 }) |h| {
        const odd = try drawn(.{ .text = "(あ)", .cursor = 0, .highlight = h, .scroll = .{}, .top_row = 1, .rows = 1, .cols = 20 });
        defer odd.deinit();
        try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 (あ)", odd.text);
    }
}

test "a screen with no columns only clears its rows" {
    const d = try drawn(.{ .text = "ab", .cursor = 1, .scroll = .{}, .top_row = 1, .rows = 1, .cols = 0 });
    defer d.deinit();
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K", d.text);
    try testing.expectEqual(Cursor{ .row = 1, .col = 1 }, d.cursor);
}
