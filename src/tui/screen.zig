//! Screen layout and frame drawing for the TUI (docs/plans/0032-phase10-tui-and-presentation-layers.md, 10b).
//!
//! 画面を出力欄、区切り線、入力欄の3つに分ける純粋な部品である。端末にも入出力にも触れない。
//! 書き込み先は、呼び出し側が渡す `std.Io.Writer` である。端末なしで、書き出す文字列の比較でテストできる
//! (`line_editor/render.zig` と同じ作り)。
//!
//! 画面の構成(上から下へ):
//! - 出力欄: 評価の結果とプログラムの出力を、下に流して見せる(`Transcript` の末尾の行。履歴のスクロールは 10c)。
//! - 区切り線: 1行。
//! - 入力欄: `input_height` 行。行編集(`line_editor`)が、この領域の中だけに描く。端末のスクロール領域
//!   (`CSI top;bottom r`)にするので、編集の再描画の相対移動と、行の確定の改行は、領域の外へ出ない。
//!
//! 出力欄と区切り線は、絶対位置(`CSI row;col H`)で描く。毎回、全体を書き直す。画面が小さいとき
//! (`min_rows`、`min_cols` に満たない)は、案内の1行だけを描き、入力欄は最下行の1行にする。

const std = @import("std");
const width = @import("../line_editor/width.zig");

const Allocator = std.mem.Allocator;

/// Rows of the input pane, when the screen is large enough.
pub const input_height: usize = 3;

/// The smallest screen that gets the three panes. A smaller one gets only a notice.
pub const min_rows: usize = 6;
pub const min_cols: usize = 20;

/// The most lines the transcript keeps; older lines are dropped.
pub const default_max_lines: usize = 1000;

/// The most bytes of one line the transcript keeps; the rest is cut and marked with `...`.
///
/// Why: 描画は、末尾の数行のために、その行の全体を折り返す。1行が大きいと、読み始めと大きさの変化の
/// たびに、その全体を走査する。上限を決めて、描き直しの費用を、行数と行の長さの積で抑える。
pub const default_max_line_bytes: usize = 4096;

/// Where each pane is. Rows are counted from 1, as the terminal counts them.
pub const Layout = struct {
    rows: usize,
    cols: usize,
    /// 出力欄は 1 行目から `output_rows` 行目まで。
    output_rows: usize,
    /// 区切り線の行。画面が小さいときは 0(描かない)。
    separator_row: usize,
    /// 入力欄の先頭の行と、その行数。入力欄は、画面の下端まで続く。
    input_top: usize,
    input_rows: usize,
    /// 画面が小さく、三分割にできない。
    small: bool,
};

/// Divides a screen of `rows` by `cols`.
pub fn layout(rows: usize, cols: usize) Layout {
    const r = @max(rows, 1);
    if (r < min_rows or cols < min_cols) {
        return .{ .rows = r, .cols = cols, .output_rows = r - 1, .separator_row = 0, .input_top = r, .input_rows = 1, .small = true };
    }
    const separator = r - input_height;
    return .{
        .rows = r,
        .cols = cols,
        .output_rows = separator - 1,
        .separator_row = separator,
        .input_top = separator + 1,
        .input_rows = input_height,
        .small = false,
    };
}

/// The lines the output pane shows: what was evaluated, and what it wrote.
///
/// 行は、書くときに端末へ渡せる形にして持つ(制御文字は `^A` のような記号に、不正な UTF-8 は U+FFFD にする)。
pub const Transcript = struct {
    gpa: Allocator,
    lines: std.ArrayList([]u8) = .empty,
    max_lines: usize = default_max_lines,
    max_line_bytes: usize = default_max_line_bytes,

    pub fn init(gpa: Allocator) Transcript {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.lines.items) |l| self.gpa.free(l);
        self.lines.deinit(self.gpa);
    }

    /// Adds `text`, split at newlines, as lines. A newline at the end does not make an empty line.
    pub fn append(self: *Transcript, text: []const u8) Allocator.Error!void {
        var rest = text;
        while (rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            try self.appendLine(rest[0..end]);
            rest = if (end < rest.len) rest[end + 1 ..] else "";
        }
    }

    /// Adds `text` as lines, with `first` before its first line and `rest` before the others.
    ///
    /// 評価した式を、プロンプトつきで見せるために使う。閉じた式の全体は、複数の行にまたがりうる。
    pub fn appendPrefixed(self: *Transcript, first: []const u8, rest: []const u8, text: []const u8) Allocator.Error!void {
        var remaining = text;
        var prefix = first;
        while (remaining.len > 0) {
            const end = std.mem.indexOfScalar(u8, remaining, '\n') orelse remaining.len;
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(self.gpa);
            try line.appendSlice(self.gpa, prefix);
            try line.appendSlice(self.gpa, remaining[0..end]);
            try self.appendLine(line.items);
            prefix = rest;
            remaining = if (end < remaining.len) remaining[end + 1 ..] else "";
        }
    }

    fn appendLine(self: *Transcript, whole: []const u8) Allocator.Error!void {
        // 切った位置が文字の途中なら、`sanitize` が U+FFFD にする。
        const cut = whole.len > self.max_line_bytes;
        const raw = whole[0..@min(whole.len, self.max_line_bytes)];
        var clean: std.ArrayList(u8) = .empty;
        errdefer clean.deinit(self.gpa);
        try sanitize(self.gpa, &clean, raw);
        if (cut) try clean.appendSlice(self.gpa, "...");
        const owned = try clean.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(owned);
        try self.lines.append(self.gpa, owned);
        while (self.lines.items.len > self.max_lines) {
            self.gpa.free(self.lines.orderedRemove(0));
        }
    }
};

/// Copies `src` to `dst` in a form a terminal can be given: control characters as `^A`, and invalid UTF-8 and C1
/// controls as U+FFFD.
fn sanitize(gpa: Allocator, dst: *std.ArrayList(u8), src: []const u8) Allocator.Error!void {
    const replacement = "\u{FFFD}";
    var i: usize = 0;
    while (i < src.len) {
        const b = src[i];
        if (b < 0x20 or b == 0x7f) {
            try dst.append(gpa, '^');
            try dst.append(gpa, if (b == 0x7f) '?' else b + 64);
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try dst.append(gpa, b);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            try dst.appendSlice(gpa, replacement);
            i += 1;
            continue;
        };
        if (i + n > src.len) {
            try dst.appendSlice(gpa, replacement);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(src[i .. i + n]) catch {
            try dst.appendSlice(gpa, replacement);
            i += 1;
            continue;
        };
        if (cp >= 0x80 and cp <= 0x9f) {
            try dst.appendSlice(gpa, replacement);
        } else {
            try dst.appendSlice(gpa, src[i .. i + n]);
        }
        i += n;
    }
}

/// Appends to `rows` the rows `line` takes at `cols` columns: each at most `cols` cells, the character that does
/// not fit starts the next row. `line` is what `sanitize` made.
fn wrapInto(gpa: Allocator, rows: *std.ArrayList([]const u8), line: []const u8, cols: usize) Allocator.Error!void {
    var start: usize = 0;
    var used: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const cp = std.unicode.utf8Decode(line[i..@min(i + len, line.len)]) catch 0xFFFD;
        const w: usize = width.width(cp);
        if (used > 0 and used + w > cols) {
            try rows.append(gpa, line[start..i]);
            start = i;
            used = 0;
        }
        used += w;
        i += len;
    }
    try rows.append(gpa, line[start..]);
}

/// The last `max_rows` rows of the transcript at `cols` columns, in order. The caller frees the slice.
fn tailRows(gpa: Allocator, t: *const Transcript, cols: usize, max_rows: usize) Allocator.Error![]const []const u8 {
    var reversed: std.ArrayList([]const u8) = .empty;
    defer reversed.deinit(gpa);
    var line_rows: std.ArrayList([]const u8) = .empty;
    defer line_rows.deinit(gpa);
    var i = t.lines.items.len;
    while (i > 0 and reversed.items.len < max_rows) {
        i -= 1;
        line_rows.clearRetainingCapacity();
        try wrapInto(gpa, &line_rows, t.lines.items[i], cols);
        var k = line_rows.items.len;
        while (k > 0 and reversed.items.len < max_rows) {
            k -= 1;
            try reversed.append(gpa, line_rows.items[k]);
        }
    }
    const out = try gpa.alloc([]const u8, reversed.items.len);
    for (reversed.items, 0..) |row, j| out[reversed.items.len - 1 - j] = row;
    return out;
}

const notice = "terminal too small";

/// Writes the escape sequences that draw the whole screen, and leave the cursor at the top of the input pane.
///
/// 順序: スクロール領域を解く(絶対位置の描画が領域に制限されないように)、出力欄の各行(下に寄せる)、
/// 区切り線、入力欄の領域の設定(設定するとカーソルが先頭へ動く)、入力欄の先頭へカーソルを置いて、
/// 画面の下端まで消す。このあと、行編集が入力欄に描く。
pub fn draw(w: *std.Io.Writer, gpa: Allocator, lay: Layout, t: *const Transcript) (std.Io.Writer.Error || Allocator.Error)!void {
    try w.writeAll("\x1b[r");
    const shown = if (lay.small) &[_][]const u8{} else try tailRows(gpa, t, lay.cols, lay.output_rows);
    defer if (!lay.small) gpa.free(shown);
    const blank = lay.output_rows - shown.len;
    var row: usize = 1;
    while (row <= lay.output_rows) : (row += 1) {
        try w.print("\x1b[{d};1H", .{row});
        if (lay.small) {
            if (row == 1) try w.writeAll(notice[0..@min(notice.len, lay.cols)]);
        } else if (row > blank) {
            try w.writeAll(shown[row - blank - 1]);
        }
        try w.writeAll("\x1b[K");
    }
    if (!lay.small) {
        try w.print("\x1b[{d};1H", .{lay.separator_row});
        try w.splatByteAll('-', lay.cols);
    }
    // 1行の領域は、設定できない(上の行が下の行より小さくなければならない)。
    if (lay.input_rows >= 2) try w.print("\x1b[{d};{d}r", .{ lay.input_top, lay.rows });
    try w.print("\x1b[{d};1H\x1b[J", .{lay.input_top});
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

test "layout gives the input pane the last rows, and a separator above it" {
    const l = layout(24, 80);
    try testing.expect(!l.small);
    try testing.expectEqual(@as(usize, 3), l.input_rows);
    try testing.expectEqual(@as(usize, 22), l.input_top);
    try testing.expectEqual(@as(usize, 21), l.separator_row);
    try testing.expectEqual(@as(usize, 20), l.output_rows);
    // 3つの欄が、画面の行をちょうど使い切る。
    try testing.expectEqual(l.rows, l.output_rows + 1 + l.input_rows);
}

test "layout of the smallest large screen" {
    const l = layout(min_rows, min_cols);
    try testing.expect(!l.small);
    try testing.expectEqual(@as(usize, 2), l.output_rows);
    try testing.expectEqual(l.rows, l.output_rows + 1 + l.input_rows);
}

test "layout of a screen one row or one column short is small, with a one-row input pane at the bottom" {
    const by_rows = layout(min_rows - 1, 80);
    try testing.expect(by_rows.small);
    try testing.expectEqual(@as(usize, 1), by_rows.input_rows);
    try testing.expectEqual(min_rows - 1, by_rows.input_top);
    const by_cols = layout(24, min_cols - 1);
    try testing.expect(by_cols.small);
    try testing.expectEqual(@as(usize, 24), by_cols.input_top);
    // 高さ 0 は、1 として扱う。
    const zero = layout(0, 80);
    try testing.expect(zero.small);
    try testing.expectEqual(@as(usize, 1), zero.input_top);
    try testing.expectEqual(@as(usize, 0), zero.output_rows);
}

test "append splits at newlines, and a newline at the end makes no empty line" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.append("a\nb\n\nc\n");
    try testing.expectEqual(@as(usize, 4), t.lines.items.len);
    try testing.expectEqualStrings("a", t.lines.items[0]);
    try testing.expectEqualStrings("b", t.lines.items[1]);
    try testing.expectEqualStrings("", t.lines.items[2]);
    try testing.expectEqualStrings("c", t.lines.items[3]);
    try t.append("");
    try testing.expectEqual(@as(usize, 4), t.lines.items.len);
    try t.append("tail");
    try testing.expectEqualStrings("tail", t.lines.items[4]);
}

test "append makes control characters visible, and replaces invalid UTF-8 and C1 controls" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.append("a\x1b[2Jb\x7f\x01");
    try t.append("x\xffy\xc2\x85z");
    try testing.expectEqualStrings("a^[[2Jb^?^A", t.lines.items[0]);
    try testing.expectEqualStrings("x\u{FFFD}y\u{FFFD}z", t.lines.items[1]);
}

test "appendPrefixed puts the first prefix before the first line and the other before the rest" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.appendPrefixed("> ", "... ", "(define x\n  1)\n");
    try testing.expectEqual(@as(usize, 2), t.lines.items.len);
    try testing.expectEqualStrings("> (define x", t.lines.items[0]);
    try testing.expectEqualStrings("...   1)", t.lines.items[1]);
}

test "a line past the byte limit is cut and marked, and a cut inside a character gives U+FFFD" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    t.max_line_bytes = 4;
    try t.append("abcd\n");
    try t.append("abcde\n");
    // "あい" は6バイト。4バイトで切ると、2文字目の途中になる。
    try t.append("あい\n");
    try testing.expectEqualStrings("abcd", t.lines.items[0]);
    try testing.expectEqualStrings("abcd...", t.lines.items[1]);
    try testing.expectEqualStrings("あ\u{FFFD}...", t.lines.items[2]);
}

test "a prefixed line is cut at the byte limit with its prefix counted" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    t.max_line_bytes = 5;
    try t.appendPrefixed("> ", "... ", "abcdef\n");
    try testing.expectEqualStrings("> abc...", t.lines.items[0]);
}

test "the transcript drops the oldest lines past its limit" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    t.max_lines = 3;
    try t.append("1\n2\n3\n4\n5\n");
    try testing.expectEqual(@as(usize, 3), t.lines.items.len);
    try testing.expectEqualStrings("3", t.lines.items[0]);
    try testing.expectEqualStrings("5", t.lines.items[2]);
}

/// Draws `t` on a screen of `rows` by `cols`, and returns the escape sequences, which the caller frees.
fn drawn(rows: usize, cols: usize, t: *const Transcript) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try draw(&out.writer, testing.allocator, layout(rows, cols), t);
    return out.toOwnedSlice();
}

test "draw puts the last lines at the bottom of the output pane, then the separator, the input region and the cursor" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.append("one\ntwo\n");
    // 8 行 × 20 桁: 出力欄 1〜4 行目、区切り線 5 行目、入力欄 6〜8 行目。
    const s = try drawn(8, 20, &t);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[r" ++
            "\x1b[1;1H\x1b[K" ++
            "\x1b[2;1H\x1b[K" ++
            "\x1b[3;1Hone\x1b[K" ++
            "\x1b[4;1Htwo\x1b[K" ++
            "\x1b[5;1H--------------------" ++
            "\x1b[6;8r" ++
            "\x1b[6;1H\x1b[J",
        s,
    );
}

test "draw shows only the tail of a transcript that is longer than the output pane" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.append("a\nb\nc\nd\ne\nf\n");
    const s = try drawn(8, 20, &t);
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "\x1b[1;1Hc\x1b[K\x1b[2;1Hd\x1b[K\x1b[3;1He\x1b[K\x1b[4;1Hf\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, s, "b\x1b[K") == null);
}

test "draw wraps a long line at the width, and wide characters are not split" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    // 20 桁の画面。25 個の `x` は、20 と 5 の2行になる。
    try t.append("xxxxxxxxxxxxxxxxxxxxxxxxx\n");
    // 全角 11 文字(22 桁)は、10 文字(20 桁)と 1 文字に分かれる。
    try t.append("あいうえおかきくけこさ\n");
    const s = try drawn(8, 20, &t);
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "\x1b[1;1Hxxxxxxxxxxxxxxxxxxxx\x1b[K\x1b[2;1Hxxxxx\x1b[K" ++
        "\x1b[3;1Hあいうえおかきくけこ\x1b[K\x1b[4;1Hさ\x1b[K") != null);
}

test "draw of a small screen shows only the notice, and sets no region for the one-row input pane" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    try t.append("hidden\n");
    const s = try drawn(4, 80, &t);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[r" ++
            "\x1b[1;1Hterminal too small\x1b[K" ++
            "\x1b[2;1H\x1b[K" ++
            "\x1b[3;1H\x1b[K" ++
            "\x1b[4;1H\x1b[J",
        s,
    );
}

test "draw cuts the notice to the width of a narrow screen" {
    var t: Transcript = .init(testing.allocator);
    defer t.deinit();
    const s = try drawn(10, 5, &t);
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "\x1b[1;1Hterminal too small") == null);
    try testing.expect(std.mem.indexOf(u8, s, "\x1b[1;1Htermi\x1b[K") != null);
}
