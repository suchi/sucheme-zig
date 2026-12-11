//! The names pane of the TUI: the names bound at the top level, narrowed by the word being typed.
//!
//! 履歴の欄の右に縦に並べる欄である(docs/plans/0032-phase10-tui-and-presentation-layers.md、スライス 10d)。
//! 端末にも入出力にも触れない純粋な部品で、書き込み先は呼び出し側が渡す `std.Io.Writer` である。
//! 書き出す文字列の比較でテストできる(`screen.zig` と同じ作り)。
//!
//! 一覧の元は `Session.boundNames` で、呼び出し側が `lr.Complete` の形で渡す(行編集の Tab 補完と同じ問い合わせ)。
//! 絞り込みは、入力欄のカーソルの直前の語(Tab 補完と同じ `complete.wordAt`)の接頭辞である。名前は、
//! 次の評価まで有効なので、ここでは持たず、描くたびに問い合わせて、使ったら捨てる。

const std = @import("std");
const screen = @import("screen.zig");
const width = @import("../line_editor/width.zig");
const complete = @import("../line_editor/complete.zig");
const lr = @import("../line_editor/line_reader.zig");

const Allocator = std.mem.Allocator;

/// The narrowest screen that gets the names pane. A narrower one has only the history.
///
/// Why: 欄の幅は 20 桁以上なので、60 桁なら、履歴の欄に 39 桁が残る。それより狭いと、履歴の折り返しが
/// 多くなり、出力が読めなくなる。
pub const min_screen_cols: usize = 60;
/// The width of the pane's text, in columns: a third of the screen, kept between these.
pub const min_width: usize = 20;
pub const max_width: usize = 32;

/// Where the pane is. Rows are counted from 1, as the terminal counts them; the pane takes `rows` rows from `top`,
/// beside the history pane.
pub const Geometry = struct {
    top: usize = 1,
    /// 区切りの縦線の桁。欄の文字は、その次の桁から画面の右端までである。
    divider_col: usize,
    text_col: usize,
    /// 欄の文字の幅(桁)。
    width: usize,
    rows: usize,
};

/// The place of the pane on a screen laid out as `lay`, or null when the screen has none for it.
pub fn geometry(lay: screen.Layout) ?Geometry {
    if (lay.small or lay.cols < min_screen_cols) return null;
    const w = std.math.clamp(lay.cols / 3, min_width, max_width);
    return .{ .top = lay.history_top, .divider_col = lay.cols - w, .text_col = lay.cols - w + 1, .width = w, .rows = lay.output_rows };
}

/// `lay` with the history pane narrowed to make room for the names pane, when the screen has one.
pub fn fit(lay: screen.Layout) screen.Layout {
    var fitted = lay;
    if (geometry(lay)) |g| fitted.history_cols = g.divider_col - 1;
    return fitted;
}

/// The word before the cursor that the names are narrowed by; empty where `Tab` has nothing to complete.
pub fn wordPrefix(text: []const u8, cursor: usize) []const u8 {
    const word = complete.wordAt(text, cursor) orelse return "";
    return text[word.start..word.end];
}

/// The names that start with `prefix` and can be written as they are (the ones `Tab` completes to), sorted.
/// The caller frees the slice. 名前の文字列は、次の評価まで有効である。
pub fn collect(gpa: Allocator, query: lr.Complete, prefix: []const u8) Allocator.Error![]const []const u8 {
    const all = try query.func(query.ctx, gpa, prefix);
    defer gpa.free(all);
    var kept: std.ArrayList([]const u8) = .empty;
    errdefer kept.deinit(gpa);
    for (all) |name| {
        if (complete.isPlainName(name) and std.mem.startsWith(u8, name, prefix)) try kept.append(gpa, name);
    }
    return kept.toOwnedSlice(gpa);
}

/// The selection after one step, kept inside a list of `len` names.
pub fn moved(selected: usize, len: usize, down: bool) usize {
    if (len == 0) return 0;
    const at = @min(selected, len - 1);
    return if (down) @min(at + 1, len - 1) else at -| 1;
}

/// The longest start of `text` that takes at most `cells` columns.
pub fn cutCells(text: []const u8, cells: usize) []const u8 {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + len, text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
        const w: usize = width.width(cp);
        if (used + w > cells) break;
        used += w;
        i = end;
    }
    return text[0..i];
}

/// What the pane shows.
pub const View = struct {
    /// The word the names are narrowed by, and the names that start with it.
    prefix: []const u8,
    names: []const []const u8,
    /// The chosen name, as an index into `names`. It is marked only while `focused`.
    selected: usize = 0,
    /// Whether the keys choose a name (the selection mode).
    focused: bool = false,
    /// Whether the chosen name is drawn in reverse video.
    color: bool = false,
};

/// The row of `names` that is drawn first: the one that keeps the chosen name in sight with `rows` rows to draw.
pub fn firstShown(selected: usize, rows: usize) usize {
    if (rows == 0 or selected < rows) return 0;
    return selected + 1 - rows;
}

/// The marks at the start of the heading and of a name; the chosen name has `selected_mark` while `focused`.
const selected_mark = "> ";
const plain_mark = "  ";

/// Writes the pane: a divider and one row of text for each row of `geo`, the heading first. It moves the cursor
/// and leaves it wherever the last row was written, so the caller puts it back.
pub fn draw(w: *std.Io.Writer, geo: Geometry, view: View) std.Io.Writer.Error!void {
    var heading_buf: [512]u8 = undefined;
    const shown_prefix = cutCells(view.prefix, 64);
    const heading = std.fmt.bufPrint(&heading_buf, "{s}names: {s}* ({d})", .{
        if (view.focused) selected_mark else plain_mark,
        shown_prefix,
        view.names.len,
    }) catch "";
    const list_rows = geo.rows -| 1;
    const first = firstShown(@min(view.selected, view.names.len -| 1), list_rows);
    var row: usize = 1;
    while (row <= geo.rows) : (row += 1) {
        try w.print("\x1b[{d};{d}H:", .{ geo.top + row - 1, geo.divider_col });
        if (row == 1) {
            try w.writeAll(cutCells(heading, geo.width));
        } else {
            const at = first + (row - 2);
            if (at < view.names.len) {
                const chosen = view.focused and at == @min(view.selected, view.names.len - 1);
                if (chosen and view.color) try w.writeAll("\x1b[7m");
                try w.writeAll(if (chosen) selected_mark else plain_mark);
                try w.writeAll(cutCells(view.names[at], geo.width -| plain_mark.len));
                if (chosen and view.color) try w.writeAll("\x1b[0m");
            }
        }
        try w.writeAll("\x1b[K");
    }
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

test "the pane has a third of the screen between 20 and 32 columns, and none on a narrow or small screen" {
    try testing.expect(geometry(screen.layout(24, min_screen_cols - 1)) == null);
    const at_min = geometry(screen.layout(24, min_screen_cols)).?;
    try testing.expectEqual(@as(usize, 20), at_min.width);
    try testing.expectEqual(@as(usize, 40), at_min.divider_col);
    try testing.expectEqual(@as(usize, 41), at_min.text_col);
    try testing.expectEqual(@as(usize, 20), at_min.rows);
    try testing.expectEqual(@as(usize, 26), geometry(screen.layout(24, 80)).?.width);
    try testing.expectEqual(@as(usize, 32), geometry(screen.layout(24, 96)).?.width);
    try testing.expectEqual(@as(usize, 32), geometry(screen.layout(24, 300)).?.width);
    // 画面が小さいときは、桁が足りていても、欄は無い。
    try testing.expect(geometry(screen.layout(screen.min_rows - 1, 200)) == null);
}

test "the pane starts at the row of the history pane, below the editor pane" {
    const s = screen.split(screen.layout(24, 80));
    const geo = geometry(s.lay).?;
    try testing.expectEqual(@as(usize, 12), geo.top);
    try testing.expectEqual(@as(usize, 9), geo.rows);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try draw(&out.writer, geo, .{ .prefix = "", .names = &.{"car"} });
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b[12;54H:"));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[13;54H:  car\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[20;54H:\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[21;54H") == null);
}

test "fit narrows the history pane by the pane and its divider, and leaves a screen without the pane alone" {
    const wide = fit(screen.layout(24, 80));
    try testing.expectEqual(@as(usize, 80), wide.cols);
    // 80 桁: 欄の文字は 26 桁、区切りは 54 桁目、履歴は 53 桁まで。
    try testing.expectEqual(@as(usize, 53), wide.history_cols);
    const narrow = fit(screen.layout(24, 59));
    try testing.expectEqual(@as(usize, 59), narrow.history_cols);
    const small = fit(screen.layout(4, 200));
    try testing.expectEqual(@as(usize, 200), small.history_cols);
}

test "the word the names are narrowed by is the one Tab completes, and nothing where Tab has none" {
    try testing.expectEqualStrings("ca", wordPrefix("(ca", 3));
    try testing.expectEqualStrings("ca", wordPrefix("(car", 3));
    try testing.expectEqualStrings("", wordPrefix("(car ", 5));
    try testing.expectEqualStrings("", wordPrefix("", 0));
    try testing.expectEqualStrings("", wordPrefix("\"ca", 3));
    try testing.expectEqualStrings("", wordPrefix("#t", 2));
}

/// A query that answers from a fixed list, and counts how often it was asked.
const Fixed = struct {
    all: []const []const u8,
    asked: usize = 0,

    fn query(self: *Fixed) lr.Complete {
        return .{ .ctx = self, .func = answer };
    }

    fn answer(ctx: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        const self: *Fixed = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(alloc);
        for (self.all) |n| if (std.mem.startsWith(u8, n, prefix)) try out.append(alloc, n);
        return out.toOwnedSlice(alloc);
    }
};

test "collect keeps the names that start with the prefix and can be written as they are" {
    var fixed: Fixed = .{ .all = &.{ "cadr", "car", "cdr", "c d", "c(" } };
    const all = try collect(testing.allocator, fixed.query(), "");
    defer testing.allocator.free(all);
    try testing.expectEqual(@as(usize, 3), all.len);
    const ca = try collect(testing.allocator, fixed.query(), "ca");
    defer testing.allocator.free(ca);
    try testing.expectEqual(@as(usize, 2), ca.len);
    try testing.expectEqualStrings("cadr", ca[0]);
    try testing.expectEqualStrings("car", ca[1]);
    const none = try collect(testing.allocator, fixed.query(), "x");
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "moved goes one name down or up and stops at both ends" {
    try testing.expectEqual(@as(usize, 1), moved(0, 3, true));
    try testing.expectEqual(@as(usize, 2), moved(1, 3, true));
    try testing.expectEqual(@as(usize, 2), moved(2, 3, true));
    try testing.expectEqual(@as(usize, 1), moved(2, 3, false));
    try testing.expectEqual(@as(usize, 0), moved(0, 3, false));
    // 一覧が縮んで、選択が外にあるときは、末尾から数える。
    try testing.expectEqual(@as(usize, 1), moved(9, 3, false));
    try testing.expectEqual(@as(usize, 2), moved(9, 3, true));
    try testing.expectEqual(@as(usize, 0), moved(5, 0, true));
}

test "cutCells cuts at a character and counts wide characters as two columns" {
    try testing.expectEqualStrings("abc", cutCells("abcdef", 3));
    try testing.expectEqualStrings("abcdef", cutCells("abcdef", 6));
    try testing.expectEqualStrings("abcdef", cutCells("abcdef", 99));
    try testing.expectEqualStrings("", cutCells("abc", 0));
    try testing.expectEqualStrings("あい", cutCells("あいう", 5));
    try testing.expectEqualStrings("あい", cutCells("あいう", 4));
    try testing.expectEqualStrings("あ", cutCells("あいう", 3));
}

test "firstShown keeps the chosen name in sight" {
    try testing.expectEqual(@as(usize, 0), firstShown(0, 4));
    try testing.expectEqual(@as(usize, 0), firstShown(3, 4));
    try testing.expectEqual(@as(usize, 1), firstShown(4, 4));
    try testing.expectEqual(@as(usize, 6), firstShown(9, 4));
    try testing.expectEqual(@as(usize, 0), firstShown(9, 0));
}

/// Draws `view` in a 4-row, 10-column pane at the right edge of a 30-column screen.
fn drawn(view: View) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try draw(&out.writer, .{ .divider_col = 20, .text_col = 21, .width = 10, .rows = 4 }, view);
    return out.toOwnedSlice();
}

test "draw writes a divider and a heading, then the names, each row cleared to its end" {
    const names = [_][]const u8{ "cadr", "car" };
    const text = try drawn(.{ .prefix = "ca", .names = &names });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "\x1b[1;20H:  names: c\x1b[K" ++
            "\x1b[2;20H:  cadr\x1b[K" ++
            "\x1b[3;20H:  car\x1b[K" ++
            "\x1b[4;20H:\x1b[K",
        text,
    );
}

test "with the selection mode on, the heading and the chosen name get a mark, and a color is reverse video" {
    const names = [_][]const u8{ "cadr", "car", "cdr" };
    const plain = try drawn(.{ .prefix = "", .names = &names, .selected = 1, .focused = true });
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings(
        "\x1b[1;20H:> names: *\x1b[K" ++
            "\x1b[2;20H:  cadr\x1b[K" ++
            "\x1b[3;20H:> car\x1b[K" ++
            "\x1b[4;20H:  cdr\x1b[K",
        plain,
    );
    const colored = try drawn(.{ .prefix = "", .names = &names, .selected = 2, .focused = true, .color = true });
    defer testing.allocator.free(colored);
    try testing.expect(std.mem.indexOf(u8, colored, "\x1b[4;20H:\x1b[7m> cdr\x1b[0m\x1b[K") != null);
    // 選択モードでないときは、選択は印も色も持たない。
    const off = try drawn(.{ .prefix = "", .names = &names, .selected = 2, .color = true });
    defer testing.allocator.free(off);
    try testing.expect(std.mem.indexOf(u8, off, "> ") == null);
    try testing.expect(std.mem.indexOf(u8, off, "\x1b[7m") == null);
}

test "a chosen name below the pane scrolls the list so that it is the last row" {
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    // 3 行の一覧(見出しのほかに)に、6 番目の名前を選ぶ。
    const text = try drawn(.{ .prefix = "", .names = &names, .selected = 5, .focused = true });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[2;20H:  d\x1b[K\x1b[3;20H:  e\x1b[K\x1b[4;20H:> f\x1b[K") != null);
}

test "a selection past the end of a shorter list is drawn on the last name, and the heading counts the list" {
    const names = [_][]const u8{ "a", "b" };
    const text = try drawn(.{ .prefix = "", .names = &names, .selected = 7, .focused = true });
    defer testing.allocator.free(text);
    // 欄の文字は 10 桁なので、見出しの件数は切れる。広い欄は、`geometry` の試験と、`app.zig` の試験が見る。
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1;20H:> names: *\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[3;20H:> b\x1b[K") != null);
}

test "a name or a heading wider than the pane is cut, and so is a long prefix" {
    const names = [_][]const u8{"call-with-current-continuation"};
    const text = try drawn(.{ .prefix = "call-with-current-continuation-and-more", .names = &names });
    defer testing.allocator.free(text);
    // 欄の文字は 10 桁。見出しは 10 桁で切れ、名前は印の 2 桁を引いた 8 桁で切れる。
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1;20H:  names: c\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[2;20H:  call-wit\x1b[K") != null);
}
