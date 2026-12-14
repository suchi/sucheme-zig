//! Screen layout and frame drawing for the TUI (docs/plans/0032-phase10-tui-and-presentation-layers.md, 10b と 10c).
//!
//! 画面を履歴の欄、区切り線、入力欄の3つに分ける純粋な部品である。端末にも入出力にも触れない。
//! 書き込み先は、呼び出し側が渡す `std.Io.Writer` である。端末なしで、書き出す文字列の比較でテストできる
//! (`line_editor/render.zig` と同じ作り)。
//!
//! 画面の構成(上から下へ):
//! - 編集の欄と状態の行(11d。ファイルを開いたときだけ): `split` が、区切り線より上の行を、履歴の欄と分ける。
//!   この部品は位置を決めるだけで、編集の欄は描かない(`file_pane.zig`)。
//! - 履歴の欄: 評価の入力と、そこから出たもの(プログラムの出力、結果の値、誤り)を、組ごとに、種別を見分けて
//!   見せる(`history.History`)。既定では末尾を見せ、`View.scroll` で、末尾から上へ行(画面の行)数だけずらす。
//! - 区切り線: 1行。上へずらしているときは、ずらした行数と戻り方を書く。
//! - 入力欄: `input_height` 行。行編集(`line_editor`)が、この領域の中だけに描く。端末のスクロール領域
//!   (`CSI top;bottom r`)にするので、編集の再描画の相対移動と、行の確定の改行は、領域の外へ出ない。
//!
//! 履歴の欄と区切り線は、絶対位置(`CSI row;col H`)で描く。毎回、全体を書き直す。画面が小さいとき
//! (`min_rows`、`min_cols` に満たない)は、案内の1行だけを描き、入力欄は最下行の1行にする。
//!
//! 見分け: どの種別の行も、先頭に印を持つ(`prefix`)ので、色が使えなくても区別できる。色が使えるとき
//! (`View.color`)は、印も含めた行の全体に、種別の色を付ける。

const std = @import("std");
const width = @import("../line_editor/width.zig");
const history = @import("history.zig");

const Allocator = std.mem.Allocator;
const Kind = history.Kind;
const History = history.History;

/// Rows of the input pane, when the screen is large enough.
pub const input_height: usize = 3;

/// The smallest screen that gets the three panes. A smaller one gets only a notice.
pub const min_rows: usize = 6;
pub const min_cols: usize = 20;

/// The most bytes of one line the history shows; the rest is cut and marked with `...`.
///
/// Why: 描画は、見える行のために、その行の全体を折り返す。1行が大きいと、読み始めと大きさの変化の
/// たびに、その全体を走査する。上限を決めて、描き直しの費用を、行数と行の長さの積で抑える。
pub const max_line_bytes: usize = 4096;

/// The marks at the start of a line, by what the line is. 色に頼らずに、種別を見分けるための印である。
pub const input_first = "> ";
pub const input_rest = "... ";
/// The prompt of the input pane, and the mark of the line in the history, while the program reads a line (12b).
pub const input_program = "< ";

/// The mark of a line of `kind`. For an input, `first` says whether it is the first line of the expression.
pub fn prefix(kind: Kind, first: bool) []const u8 {
    return switch (kind) {
        .input => if (first) input_first else input_rest,
        .typed => input_program,
        .output => "| ",
        .stderr => "2| ",
        .value => "=> ",
        .err => "! ",
        .note => "; ",
    };
}

/// The terminal's attribute that colors a line of `kind`, or null for the terminal's own.
fn color(kind: Kind) ?[]const u8 {
    return switch (kind) {
        // 読み取りで打った行は、式の入力と同じく、利用者が打ったものなので、色を付けない。
        .input, .typed => null,
        .output => "\x1b[90m",
        .stderr => "\x1b[33m",
        .value => "\x1b[32m",
        .err => "\x1b[31m",
        .note => "\x1b[36m",
    };
}

/// Where each pane is. Rows are counted from 1, as the terminal counts them.
pub const Layout = struct {
    rows: usize,
    cols: usize,
    /// 履歴の欄の桁数(折り返しの幅)。右に別の欄(`names.fit`)が並ぶとき、`cols` より小さい。
    history_cols: usize,
    /// 履歴の欄は `history_top` 行目から `output_rows` 行。上に編集の欄があるとき(`split`)、1 より大きい。
    history_top: usize = 1,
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
        return .{ .rows = r, .cols = cols, .history_cols = cols, .output_rows = r - 1, .separator_row = 0, .input_top = r, .input_rows = 1, .small = true };
    }
    const separator = r - input_height;
    return .{
        .rows = r,
        .cols = cols,
        .history_cols = cols,
        .output_rows = separator - 1,
        .separator_row = separator,
        .input_top = separator + 1,
        .input_rows = input_height,
        .small = false,
    };
}

/// Where the editor pane is: its rows, and the status row below them. Rows are counted from 1.
pub const EditorArea = struct {
    top: usize,
    rows: usize,
    /// 状態の行(ファイルの名前、変更の印、カーソルの行と桁)。0 は、描かないこと。
    status_row: usize,
};

/// The smallest screen that gets the editor pane above the history pane.
///
/// Why: この高さで、編集の欄が 3 行、履歴の欄が 2 行になる。それより低いと、どちらかが 1 行になり、
/// 編集も結果も読めない。低い画面では、焦点のある欄だけを描く(`editorOnly`)。
pub const min_split_rows: usize = 10;

/// A screen divided with the editor pane: the panes below it, and the editor pane, or null without room for it.
pub const Split = struct {
    lay: Layout,
    editor: ?EditorArea,
};

/// Divides the rows above the separator of `lay` between the editor pane, its status row and the history pane.
///
/// 状態の行を除いた行を半分ずつに分け、端数は編集の欄に回す。区切り線と入力欄は、`lay` のままである。
/// 画面が小さい(`lay.small`)か、`min_split_rows` に満たないときは、編集の欄を置かず、`lay` を変えない。
pub fn split(lay: Layout) Split {
    if (lay.small or lay.rows < min_split_rows) return .{ .lay = lay, .editor = null };
    const avail = lay.output_rows - 1;
    const editor_rows = (avail + 1) / 2;
    var below = lay;
    below.history_top = editor_rows + 2;
    below.output_rows = avail - editor_rows;
    return .{ .lay = below, .editor = .{ .top = 1, .rows = editor_rows, .status_row = editor_rows + 1 } };
}

/// The editor pane on a screen of `rows` that it takes alone: every row but the last, which is the status row.
/// 1行の画面では、状態の行を描かない。
pub fn editorOnly(rows: usize) EditorArea {
    if (rows < 2) return .{ .top = 1, .rows = 1, .status_row = 0 };
    return .{ .top = 1, .rows = rows - 1, .status_row = rows };
}

/// How the history is shown.
pub const View = struct {
    /// How many screen rows above the end the bottom of the history pane is. 0 shows the end.
    scroll: usize = 0,
    /// Whether the lines get the color of their kind.
    color: bool = false,
};

/// One row of the history pane: a line, or a piece of a long line, with the kind of the line.
pub const Row = struct {
    kind: Kind,
    text: []const u8,
};

/// Appends to `dst` what a terminal can be given for `src`: control characters as `^A`, and invalid UTF-8 and
/// C1 controls as U+FFFD.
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

/// The text of a line as the screen shows it: its mark, then the line cut at `max_line_bytes` and made fit for
/// a terminal. 切った位置が文字の途中なら、`sanitize` が U+FFFD にする。
fn displayLine(arena: Allocator, kind: Kind, first: bool, line: []const u8) Allocator.Error![]const u8 {
    const cut = line.len > max_line_bytes;
    const raw = line[0..@min(line.len, max_line_bytes)];
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, prefix(kind, first));
    try sanitize(arena, &text, raw);
    if (cut) try text.appendSlice(arena, "...");
    return text.items;
}

/// Appends to `rows`, last row first, the rows `line` takes at `cols` columns: each at most `cols` cells, the
/// character that does not fit starts the next row. `line` is what `displayLine` made.
fn wrapBackward(arena: Allocator, rows: *std.ArrayList(Row), kind: Kind, line: []const u8, cols: usize) Allocator.Error!void {
    var forward: std.ArrayList([]const u8) = .empty;
    defer forward.deinit(arena);
    var start: usize = 0;
    var used: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const cp = std.unicode.utf8Decode(line[i..@min(i + len, line.len)]) catch 0xFFFD;
        const w: usize = width.width(cp);
        if (used > 0 and used + w > cols) {
            try forward.append(arena, line[start..i]);
            start = i;
            used = 0;
        }
        used += w;
        i += len;
    }
    try forward.append(arena, line[start..]);
    var k = forward.items.len;
    while (k > 0) {
        k -= 1;
        try rows.append(arena, .{ .kind = kind, .text = forward.items[k] });
    }
}

/// What the history pane shows: the rows, top first, and how far above the end they are.
pub const Window = struct {
    rows: []const Row,
    /// `scroll` as it was asked, kept to what the history allows: at most as far as the first row is at the top.
    scroll: usize,
};

/// The `max_rows` rows of `h` at `cols` columns that end `scroll` rows above the end of the history.
///
/// 末尾から、必要な行数(`scroll` と `max_rows` の和)だけを、後ろ向きに作る。履歴の全体は走査しない。
/// 履歴の先頭に届いたときは、先頭が欄の最上行に来る位置までに、`scroll` を詰める。
fn window(arena: Allocator, h: *const History, cols: usize, max_rows: usize, scroll: usize) Allocator.Error!Window {
    if (max_rows == 0) return .{ .rows = &.{}, .scroll = 0 };
    const need = scroll +| max_rows;
    var reversed: std.ArrayList(Row) = .empty;
    const live = h.live();
    var e = live.len;
    collect: while (e > 0) {
        e -= 1;
        const entry = live[e];
        var p = entry.parts.items.len;
        while (p > 0) {
            p -= 1;
            const part = entry.parts.items[p];
            var lines: history.Backward = .init(part.text);
            while (lines.prev()) |line| {
                try wrapBackward(arena, &reversed, part.kind, try displayLine(arena, part.kind, false, line), cols);
                if (reversed.items.len >= need) break :collect;
            }
        }
        var lines: history.Backward = .init(entry.input);
        while (lines.prev()) |line| {
            try wrapBackward(arena, &reversed, .input, try displayLine(arena, .input, lines.done(), line), cols);
            if (reversed.items.len >= need) break :collect;
        }
    }
    const total = reversed.items.len;
    const effective = if (total >= need) scroll else total -| max_rows;
    const top = @min(total, effective + max_rows);
    const rows = try arena.alloc(Row, top - effective);
    for (rows, 0..) |*row, j| row.* = reversed.items[top - 1 - j];
    return .{ .rows = rows, .scroll = effective };
}

const notice = "terminal too small";

/// Writes the separator line, `cols` cells: dashes, or a note of how far above the end the pane is.
fn writeSeparator(w: *std.Io.Writer, cols: usize, scroll: usize) std.Io.Writer.Error!void {
    var buf: [80]u8 = undefined;
    const label = if (scroll == 0) "" else std.fmt.bufPrint(&buf, "-- {d} rows above the end (PageDown) ", .{scroll}) catch "";
    const shown = label[0..@min(label.len, cols)];
    try w.writeAll(shown);
    try w.splatByteAll('-', cols - shown.len);
}

/// Writes the escape sequences that draw the whole screen, and leave the cursor at the top of the input pane.
/// Returns how far above the end the history pane is shown, which is `view.scroll` kept to what the history allows.
///
/// 順序: スクロール領域を解く(絶対位置の描画が領域に制限されないように)、履歴の欄の各行(下に寄せる)、
/// 区切り線、入力欄の領域の設定(設定するとカーソルが先頭へ動く)、入力欄の先頭へカーソルを置いて、
/// 画面の下端まで消す。このあと、行編集が入力欄に描く。
pub fn draw(w: *std.Io.Writer, gpa: Allocator, lay: Layout, h: *const History, view: View) (std.Io.Writer.Error || Allocator.Error)!usize {
    try w.writeAll("\x1b[r");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const shown: Window = if (lay.small) .{ .rows = &.{}, .scroll = 0 } else try window(arena.allocator(), h, lay.history_cols, lay.output_rows, view.scroll);
    const blank = lay.output_rows - shown.rows.len;
    var row: usize = 1;
    while (row <= lay.output_rows) : (row += 1) {
        try w.print("\x1b[{d};1H", .{lay.history_top + row - 1});
        if (lay.small) {
            if (row == 1) try w.writeAll(notice[0..@min(notice.len, lay.cols)]);
        } else if (row > blank) {
            const r = shown.rows[row - blank - 1];
            const sgr = if (view.color) color(r.kind) else null;
            if (sgr) |s| try w.writeAll(s);
            try w.writeAll(r.text);
            if (sgr != null) try w.writeAll("\x1b[0m");
        }
        try w.writeAll("\x1b[K");
    }
    if (!lay.small) {
        try w.print("\x1b[{d};1H", .{lay.separator_row});
        try writeSeparator(w, lay.cols, shown.scroll);
    }
    // 1行の領域は、設定できない(上の行が下の行より小さくなければならない)。
    if (lay.input_rows >= 2) try w.print("\x1b[{d};{d}r", .{ lay.input_top, lay.rows });
    try w.print("\x1b[{d};1H\x1b[J", .{lay.input_top});
    return shown.scroll;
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

test "split puts the editor pane and its status row above the history, and halves the rows above the separator" {
    const s = split(layout(24, 80));
    const ed = s.editor orelse return error.TestUnexpectedResult;
    // 区切り線より上の 20 行から、状態の行を除いた 19 行を、編集の欄 10 行と履歴の欄 9 行に分ける。
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 10, .status_row = 11 }, ed);
    try testing.expectEqual(@as(usize, 12), s.lay.history_top);
    try testing.expectEqual(@as(usize, 9), s.lay.output_rows);
    // 区切り線と入力欄は、変わらない。
    try testing.expectEqual(@as(usize, 21), s.lay.separator_row);
    try testing.expectEqual(@as(usize, 22), s.lay.input_top);
    try testing.expectEqual(s.lay.rows, ed.rows + 1 + s.lay.output_rows + 1 + s.lay.input_rows);
}

test "split of the smallest screen that has room for the editor pane, and of one row less" {
    const s = split(layout(min_split_rows, 80));
    const ed = s.editor orelse return error.TestUnexpectedResult;
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 3, .status_row = 4 }, ed);
    try testing.expectEqual(@as(usize, 5), s.lay.history_top);
    try testing.expectEqual(@as(usize, 2), s.lay.output_rows);
    // 1行少ないと、編集の欄を置かず、配置は変えない。
    const short = split(layout(min_split_rows - 1, 80));
    try testing.expect(short.editor == null);
    try testing.expectEqual(layout(min_split_rows - 1, 80), short.lay);
    // 小さい画面も同じ。
    try testing.expect(split(layout(24, min_cols - 1)).editor == null);
}

test "the editor pane alone takes the screen but its last row, which is the status row" {
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 8, .status_row = 9 }, editorOnly(9));
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 1, .status_row = 2 }, editorOnly(2));
    // 1行の画面では、状態の行を描かない。
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 1, .status_row = 0 }, editorOnly(1));
    try testing.expectEqual(EditorArea{ .top = 1, .rows = 1, .status_row = 0 }, editorOnly(0));
}

test "draw puts the history pane below the editor pane, and leaves the rows above it alone" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "(+ 1 2)\n", &.{.{ .value, "3\n" }});
    // 12 行 × 20 桁: 編集の欄 1〜4 行目、状態の行 5 行目、履歴の欄 6〜8 行目、区切り線 9 行目、入力欄 10〜12 行目。
    const s = split(layout(12, 20));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try draw(&out.writer, testing.allocator, s.lay, &h, .{});
    try testing.expectEqualStrings(
        "\x1b[r" ++
            "\x1b[6;1H\x1b[K" ++
            "\x1b[7;1H> (+ 1 2)\x1b[K" ++
            "\x1b[8;1H=> 3\x1b[K" ++
            "\x1b[9;1H--------------------" ++
            "\x1b[10;12r" ++
            "\x1b[10;1H\x1b[J",
        out.written(),
    );
}

/// 区切り線の 40 桁ぶん。
const dashes40: [40]u8 = @splat('-');
/// 1行の長さの上限ちょうどの `x`。
const x_run: [max_line_bytes]u8 = @splat('x');

/// What `drawn` gives back: the escape sequences, and how far above the end the pane was shown.
const Drawn = struct {
    text: []u8,
    scroll: usize,

    fn deinit(self: Drawn) void {
        testing.allocator.free(self.text);
    }
};

/// Draws `h` on a screen of `rows` by `cols`, which the caller frees.
fn drawn(rows: usize, cols: usize, h: *const History, view: View) !Drawn {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const scroll = try draw(&out.writer, testing.allocator, layout(rows, cols), h, view);
    return .{ .text = try out.toOwnedSlice(), .scroll = scroll };
}

/// Adds an entry for `input` with the given parts.
fn addEntry(h: *History, input: []const u8, parts: []const struct { Kind, []const u8 }) !void {
    try h.begin(input);
    for (parts) |p| try h.add(p[0], p[1]);
}

test "draw puts the last rows at the bottom of the pane, then the separator, the input region and the cursor" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "(+ 1 2)\n", &.{.{ .value, "3\n" }});
    // 8 行 × 20 桁: 履歴の欄 1〜4 行目、区切り線 5 行目、入力欄 6〜8 行目。
    const d = try drawn(8, 20, &h, .{});
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[r" ++
            "\x1b[1;1H\x1b[K" ++
            "\x1b[2;1H\x1b[K" ++
            "\x1b[3;1H> (+ 1 2)\x1b[K" ++
            "\x1b[4;1H=> 3\x1b[K" ++
            "\x1b[5;1H--------------------" ++
            "\x1b[6;8r" ++
            "\x1b[6;1H\x1b[J",
        d.text,
    );
    try testing.expectEqual(@as(usize, 0), d.scroll);
}

test "each kind of line has its own mark, and an input of several lines marks the first and the rest" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "(define\n  x 5)\n", &.{
        .{ .output, "out\n" },
        .{ .stderr, "diag\n" },
        .{ .value, "5\n" },
        .{ .err, "boom" },
        .{ .note, "interrupted" },
    });
    // 11 行 × 30 桁: 履歴の欄は 7 行で、7 つの行がちょうど収まる。
    const d = try drawn(11, 30, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H> (define\x1b[K" ++
        "\x1b[2;1H...   x 5)\x1b[K" ++
        "\x1b[3;1H| out\x1b[K" ++
        "\x1b[4;1H2| diag\x1b[K" ++
        "\x1b[5;1H=> 5\x1b[K" ++
        "\x1b[6;1H! boom\x1b[K" ++
        "\x1b[7;1H; interrupted\x1b[K") != null);
}

test "the pieces of an entry keep the order they were written in, and a run of one kind is one line" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "x", &.{ .{ .output, "a" }, .{ .value, "1\n" }, .{ .output, "b" }, .{ .output, "c\n" } });
    const d = try drawn(8, 20, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H> x\x1b[K\x1b[2;1H| a\x1b[K\x1b[3;1H=> 1\x1b[K\x1b[4;1H| bc\x1b[K") != null);
}

test "draw shows only the end of a history that is longer than the pane, across entries" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "1\n", &.{.{ .value, "1\n" }});
    try addEntry(&h, "2\n", &.{.{ .value, "2\n" }});
    try addEntry(&h, "3\n", &.{.{ .value, "3\n" }});
    const d = try drawn(8, 20, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H=> 2\x1b[K\x1b[2;1H> 3\x1b[K\x1b[3;1H=> 3\x1b[K") == null);
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H> 2\x1b[K\x1b[2;1H=> 2\x1b[K\x1b[3;1H> 3\x1b[K\x1b[4;1H=> 3\x1b[K") != null);
}

test "scrolling up shows earlier rows, marks the separator, and reports how far it went" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "", &.{.{ .output, "a\nb\nc\nd\ne\nf\ng\nh\n" }});
    // 欄は 4 行。末尾は e..h を見せる(`| ` の印つき)。
    const end = try drawn(8, 40, &h, .{});
    defer end.deinit();
    try testing.expect(std.mem.indexOf(u8, end.text, "\x1b[1;1H| e\x1b[K\x1b[2;1H| f\x1b[K\x1b[3;1H| g\x1b[K\x1b[4;1H| h\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, end.text, "\x1b[5;1H" ++ dashes40) != null);
    // 2 行上: c..f。
    const up = try drawn(8, 40, &h, .{ .scroll = 2 });
    defer up.deinit();
    try testing.expectEqual(@as(usize, 2), up.scroll);
    try testing.expect(std.mem.indexOf(u8, up.text, "\x1b[1;1H| c\x1b[K\x1b[2;1H| d\x1b[K\x1b[3;1H| e\x1b[K\x1b[4;1H| f\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, up.text, "\x1b[5;1H-- 2 rows above the end (PageDown) ---") != null);
}

test "scrolling past the top stops where the first row is at the top of the pane" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "", &.{.{ .output, "a\nb\nc\nd\ne\nf\n" }});
    // 6 行ある。欄は 4 行なので、最大で 2 行上まで。
    const d = try drawn(8, 40, &h, .{ .scroll = 100 });
    defer d.deinit();
    try testing.expectEqual(@as(usize, 2), d.scroll);
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H| a\x1b[K\x1b[2;1H| b\x1b[K\x1b[3;1H| c\x1b[K\x1b[4;1H| d\x1b[K") != null);
    // 欄より短い履歴は、ずらせない。
    var short: History = .init(testing.allocator);
    defer short.deinit();
    try addEntry(&short, "", &.{.{ .output, "a\nb\n" }});
    const s = try drawn(8, 40, &short, .{ .scroll = 5 });
    defer s.deinit();
    try testing.expectEqual(@as(usize, 0), s.scroll);
    try testing.expect(std.mem.indexOf(u8, s.text, "\x1b[5;1H" ++ dashes40) != null);
}

test "the note on the separator is cut to a narrow screen" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "", &.{.{ .output, "a\nb\nc\nd\ne\nf\ng\nh\n" }});
    const d = try drawn(8, 20, &h, .{ .scroll = 2 });
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[5;1H-- 2 rows above the \x1b[6;8r") != null);
}

test "with color, a line gets the color of its kind, and an input keeps the terminal's own" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "x", &.{ .{ .output, "o\n" }, .{ .stderr, "s\n" }, .{ .value, "v\n" }, .{ .err, "e\n" } });
    // 9 行 × 20 桁: 履歴の欄は 5 行で、5 つの行がちょうど収まる。
    const d = try drawn(9, 20, &h, .{ .color = true });
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H> x\x1b[K" ++
        "\x1b[2;1H\x1b[90m| o\x1b[0m\x1b[K" ++
        "\x1b[3;1H\x1b[33m2| s\x1b[0m\x1b[K" ++
        "\x1b[4;1H\x1b[32m=> v\x1b[0m\x1b[K" ++
        "\x1b[5;1H\x1b[31m! e\x1b[0m\x1b[K") != null);
    // 色を使わないときは、色の列を1つも書かない。
    const plain = try drawn(9, 20, &h, .{});
    defer plain.deinit();
    try testing.expect(std.mem.indexOf(u8, plain.text, "\x1b[90m") == null);
    try testing.expect(std.mem.indexOf(u8, plain.text, "\x1b[0m") == null);
}

test "draw makes control characters visible, and replaces invalid UTF-8 and C1 controls" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "", &.{ .{ .output, "a\x1b[2Jb\x7f\x01\n" }, .{ .stderr, "x\xffy\xc2\x85z\n" } });
    const d = try drawn(8, 30, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "| a^[[2Jb^?^A\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, d.text, "2| x\u{FFFD}y\u{FFFD}z\x1b[K") != null);
    // 画面の制御の列は、そのままは出ない。
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[2J") == null);
}

test "the C1 controls are replaced at both ends of their range, and the characters next to the range are kept" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    // U+0080 と U+009F は置き換える。U+007F は `^?` になり、U+00A0 は残る。
    try addEntry(&h, "", &.{.{ .output, "a\xc2\x80b\xc2\x9fc\xc2\xa0d\n" }});
    const d = try drawn(8, 30, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "| a\u{FFFD}b\u{FFFD}c\u{00A0}d\x1b[K") != null);
}

test "a line past the byte limit is cut and marked, and a cut inside a character gives U+FFFD" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    const long = try testing.allocator.alloc(u8, max_line_bytes + 10);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try addEntry(&h, "", &.{.{ .output, long }});
    const d = try drawn(8, 5000, &h, .{});
    defer d.deinit();
    const expected = "\x1b[4;1H| " ++ x_run ++ "...\x1b[K";
    try testing.expect(std.mem.indexOf(u8, d.text, expected) != null);
    // "あ" を 4096 バイトの境界にまたがせる: 先頭の 4095 バイトのあとに、3バイトの文字。
    var h2: History = .init(testing.allocator);
    defer h2.deinit();
    const wide = try testing.allocator.alloc(u8, max_line_bytes + 2);
    defer testing.allocator.free(wide);
    @memset(wide[0 .. max_line_bytes - 1], 'x');
    @memcpy(wide[max_line_bytes - 1 ..], "あ");
    try addEntry(&h2, "", &.{.{ .output, wide }});
    const d2 = try drawn(8, 5000, &h2, .{});
    defer d2.deinit();
    // 切れた 1 バイトの文字の先頭は、U+FFFD になる(続きのバイトが無いので、バイトごとに)。
    try testing.expect(std.mem.indexOf(u8, d2.text, "x\u{FFFD}...\x1b[K") != null);
}

test "draw wraps a long line at the width with its mark counted, and wide characters are not split" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    // 20 桁の画面。印の `| ` と 25 個の `x` は、20 と 7 の2行になる。
    try addEntry(&h, "", &.{.{ .output, "xxxxxxxxxxxxxxxxxxxxxxxxx\n" }});
    // 全角 11 文字(22 桁)は、印のぶんが 2 桁なので、9 文字(18 桁)と 2 文字に分かれる。
    try addEntry(&h, "", &.{.{ .output, "あいうえおかきくけこさ\n" }});
    const d = try drawn(8, 20, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1H| xxxxxxxxxxxxxxxxxx\x1b[K\x1b[2;1Hxxxxxxx\x1b[K" ++
        "\x1b[3;1H| あいうえおかきくけ\x1b[K\x1b[4;1Hこさ\x1b[K") != null);
}

test "draw of a small screen shows only the notice, and sets no region for the one-row input pane" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try addEntry(&h, "", &.{.{ .output, "hidden\n" }});
    const d = try drawn(4, 80, &h, .{ .scroll = 3 });
    defer d.deinit();
    try testing.expectEqualStrings(
        "\x1b[r" ++
            "\x1b[1;1Hterminal too small\x1b[K" ++
            "\x1b[2;1H\x1b[K" ++
            "\x1b[3;1H\x1b[K" ++
            "\x1b[4;1H\x1b[J",
        d.text,
    );
    try testing.expectEqual(@as(usize, 0), d.scroll);
}

test "draw cuts the notice to the width of a narrow screen" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    const d = try drawn(10, 5, &h, .{});
    defer d.deinit();
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1Hterminal too small") == null);
    try testing.expect(std.mem.indexOf(u8, d.text, "\x1b[1;1Htermi\x1b[K") != null);
}
