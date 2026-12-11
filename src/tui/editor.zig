//! The editor pane of the TUI: its text, cursor, undo and keys (docs/plans/0033-phase11-editor.md, 11b).
//!
//! 1つのファイルを編集する欄の、テキストとカーソル、取り消し、キーの割り当てを持つ純粋な部品である。
//! 端末にも入出力にも触れない。キーは `line_editor/keys.zig` が解読した事象で受け取り、描画は
//! `editor_view.zig` に任せる。ファイルの読み書きと、画面への組み込みは、この部品の外で行う(11c、11d)。
//!
//! バッファは、行編集のバッファ(`line_editor/buffer.zig`)をそのまま使う(計画書 0033 の決定3)。取り消しと
//! キルリングも、行編集の部品(`undo.zig`、`kill_ring.zig`)を使う。行編集の部品は変えない。テキストの
//! 大きさの上限は `max_bytes`(1 MiB)で、上限を超える挿入、貼り付け、`Ctrl-Y` は、何も変えずに断る。
//!
//! キーの割り当て(Emacs 風。行編集と同じキーは、同じ意味である):
//! - 移動: `Ctrl-B` `Ctrl-F` と左右の矢印(1文字)、`Alt-B` `Alt-F`(単語)、`Ctrl-A` `Ctrl-E` と `Home`
//!   `End`(行頭と行末)、`Ctrl-P` `Ctrl-N` と上下の矢印(上下の行)、`Alt-V` `Ctrl-V`(1画面ぶん上下)、
//!   `Alt-<` `Alt->`(テキストの先頭と末尾)。
//! - 編集: 文字の入力、`Enter`(改行を入れる)、`Tab`(タブを入れる)、`Backspace`、`Ctrl-D` と `Delete`
//!   (カーソルの文字を消す)、`Ctrl-T`(入れ替え)。
//! - 切り取りと貼り付け: `Ctrl-K` `Ctrl-U` `Ctrl-W` `Alt-D` `Alt-Backspace`、`Ctrl-Y` `Alt-Y`。
//! - 取り消し: `Ctrl-_`。
//! - 欄の移動: `Ctrl-X o`(Emacs の窓の移動に合わせる。計画書 0033 の決定2)。`Ctrl-X` は前置きで、続く
//!   キーが `o` でなければ、そのキーごと捨てる。
//! - 括弧つきの貼り付け: 始まりと終わりの印の間を溜め、1つの記録として入れる(`CR` と `CR LF` は改行にする)。
//!
//! 行編集との違い: `Enter` は確定せずに改行を入れ、`Tab` は補完せずにタブを入れ、`Ctrl-D` は空のテキストでも
//! 終わりにしない。上下の移動は、先頭と末尾の行で止まる(履歴を呼び出さない)。桁は、タブ位置で数える
//! (`editor_view.zig`)。

const std = @import("std");
const buffer = @import("../line_editor/buffer.zig");
const undo_mod = @import("../line_editor/undo.zig");
const kill_ring = @import("../line_editor/kill_ring.zig");
const keys = @import("../line_editor/keys.zig");
const view = @import("editor_view.zig");

const Allocator = std.mem.Allocator;
const Buffer = buffer.Buffer;
const Key = keys.Key;

/// The largest text the pane holds, in bytes.
///
/// Why: プログラムのファイルの上限(`src/main.zig` の `max_program_bytes`)と同じにする(計画書 0033 の決定3)。
pub const max_bytes: usize = 1024 * 1024;

/// How many edits `Ctrl-_` can undo.
///
/// Why: 行編集の既定(200)は1行の入力のための数である。ファイルの編集では、取り消せる数を多めに持つ。
/// 記録は、取り除いたテキストの複製だけを持つので、数が多くても、大きさは編集の量に比例する。
pub const undo_limit: usize = 1000;

/// What the caller does after a key.
pub const Action = enum {
    /// Nothing changed.
    none,
    /// The text, the cursor or the scroll changed; draw the pane again.
    redraw,
    /// `Ctrl-X o`: move to the other pane.
    other_pane,
};

pub const SetTextError = error{
    OutOfMemory,
    InvalidUtf8,
    CarriageReturn,
    /// The text is longer than `max_bytes`.
    TooLarge,
};

pub const Editor = struct {
    gpa: Allocator,
    buf: Buffer,
    undo: undo_mod.UndoStack,
    kill: kill_ring.KillRing,
    /// The largest text, in bytes. `max_bytes` unless a test makes it smaller.
    limit: usize = max_bytes,
    /// The display column that up and down keep while they are repeated.
    goal_col: ?usize = null,
    scroll: view.Scroll = .{},
    /// The rows of the pane at the last `draw`. `Ctrl-V` and `Alt-V` move by this, less one.
    page_rows: usize = 1,
    /// `Ctrl-X` was the last key.
    prefix: bool = false,
    /// Between the marks of a bracketed paste.
    pasting: bool = false,
    paste_text: std.ArrayList(u8) = .empty,
    /// The last byte of the paste was `CR`, so a following `LF` is the same line break.
    paste_cr: bool = false,

    pub fn init(gpa: Allocator) Editor {
        return .{
            .gpa = gpa,
            .buf = .init(gpa),
            .undo = .init(gpa, undo_limit),
            .kill = .init(gpa, kill_ring.default_max_entries),
        };
    }

    pub fn deinit(self: *Editor) void {
        self.paste_text.deinit(self.gpa);
        self.kill.deinit();
        self.undo.deinit();
        self.buf.deinit();
        self.* = undefined;
    }

    /// The text of the pane. The slice is invalidated by the next change.
    pub fn text(self: *const Editor) []const u8 {
        return self.buf.text();
    }

    /// Replaces the whole text, puts the cursor at the start and forgets the undo records.
    /// 失敗したときは、何も変えない。
    pub fn setText(self: *Editor, s: []const u8) SetTextError!void {
        if (s.len > self.limit) return error.TooLarge;
        _ = self.buf.replaceRange(.{ .start = 0, .end = self.buf.text().len }, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return error.InvalidUtf8,
            error.CarriageReturn => return error.CarriageReturn,
            // 全体の範囲は、いつも境界である。
            error.InvalidRange => unreachable,
        };
        self.buf.cursor = 0;
        self.undo.clear();
        self.kill.breakChain();
        self.goal_col = null;
        self.scroll = .{};
        self.prefix = false;
    }

    /// Draws the pane at `top_row`, `rows` by `cols`, after scrolling it so that the cursor is seen.
    /// Returns where the cursor is on the screen.
    pub fn draw(self: *Editor, w: *std.Io.Writer, top_row: usize, rows: usize, cols: usize) std.Io.Writer.Error!view.Cursor {
        self.page_rows = @max(rows, 1);
        self.scroll = view.follow(self.buf.text(), self.buf.cursor, self.scroll, rows, cols);
        return view.draw(w, .{
            .text = self.buf.text(),
            .cursor = self.buf.cursor,
            .scroll = self.scroll,
            .top_row = top_row,
            .rows = rows,
            .cols = cols,
        });
    }

    pub fn handleKey(self: *Editor, key: Key) Allocator.Error!Action {
        if (self.pasting) return self.handlePasteKey(key);
        // 貼り付けの始まりは、前置きを取り消して、貼り付けとして扱う(本文がキーとして解釈されないように)。
        if (self.prefix and key != .paste_begin) {
            self.prefix = false;
            self.breakChains();
            self.goal_col = null;
            return if (key == .insert and key.insert == 'o') .other_pane else .none;
        }
        self.prefix = false;
        const vertical = switch (key) {
            .arrow => |a| a == .up or a == .down,
            .ctrl => |c| c == 0x0E or c == 0x10 or c == 0x16,
            .alt => |c| c == 'v',
            else => false,
        };
        if (!vertical) self.goal_col = null;
        switch (key) {
            .insert => |cp| {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                if (!self.fits(len)) return .none;
                try check(self.undo.insertTyped(&self.buf, tmp[0..len]));
                self.kill.breakChain();
            },
            .ctrl => |c| return self.handleCtrl(c),
            .alt => |c| return self.handleAlt(c),
            .arrow => |a| switch (a) {
                .left => self.move(Buffer.moveBackwardChar),
                .right => self.move(Buffer.moveForwardChar),
                .up => self.moveLines(.up, 1),
                .down => self.moveLines(.down, 1),
            },
            .home => self.move(Buffer.moveToLineStart),
            .end => self.move(Buffer.moveToLineEnd),
            .delete => try self.deleteRange(self.buf.rangeForwardChar()),
            .paste_begin => {
                self.pasting = true;
                self.paste_text.clearRetainingCapacity();
                self.paste_cr = false;
                return .none;
            },
            .paste_end, .unknown => return .none,
        }
        return .redraw;
    }

    fn handleCtrl(self: *Editor, c: u8) Allocator.Error!Action {
        switch (c) {
            0x01 => self.move(Buffer.moveToLineStart), // Ctrl-A
            0x02 => self.move(Buffer.moveBackwardChar), // Ctrl-B
            0x04 => try self.deleteRange(self.buf.rangeForwardChar()), // Ctrl-D
            0x05 => self.move(Buffer.moveToLineEnd), // Ctrl-E
            0x06 => self.move(Buffer.moveForwardChar), // Ctrl-F
            0x08, 0x7F => try self.deleteRange(self.buf.rangeBackwardChar()), // Backspace
            0x09 => { // Tab
                if (!self.fits(1)) return .none;
                try check(self.undo.insertTyped(&self.buf, "\t"));
                self.kill.breakChain();
            },
            0x0A, 0x0D => { // Enter
                if (!self.fits(1)) return .none;
                try check(self.undo.insertSlice(&self.buf, "\n"));
                self.kill.breakChain();
            },
            0x0B => try check(self.kill.killToEnd(&self.buf, &self.undo)), // Ctrl-K
            0x0E => self.moveLines(.down, 1), // Ctrl-N
            0x10 => self.moveLines(.up, 1), // Ctrl-P
            0x14 => { // Ctrl-T
                _ = try self.undo.transpose(&self.buf);
                self.kill.breakChain();
            },
            0x15 => try check(self.kill.killToStart(&self.buf, &self.undo)), // Ctrl-U
            0x16 => self.moveLines(.down, self.page()), // Ctrl-V
            0x17 => try check(self.kill.killBackwardSpaceWord(&self.buf, &self.undo)), // Ctrl-W
            0x18 => { // Ctrl-X
                self.prefix = true;
                return .none;
            },
            0x19 => { // Ctrl-Y
                const ring = &self.kill;
                if (ring.entries.items.len == 0) return .none;
                if (!self.fits(ring.entries.items[ring.pointer].len)) return .none;
                try check(ring.yank(&self.buf, &self.undo));
            },
            0x1F => { // Ctrl-_
                _ = self.undo.undo(&self.buf) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // 記録が合わなくなった。`undo` が記録を捨てたので、続けられる。
                    error.InvalidRange => {},
                };
                self.kill.breakChain();
            },
            else => return .none,
        }
        return .redraw;
    }

    fn handleAlt(self: *Editor, c: u21) Allocator.Error!Action {
        switch (c) {
            'b' => self.move(Buffer.moveBackwardWord),
            'f' => self.move(Buffer.moveForwardWord),
            'v' => self.moveLines(.up, self.page()),
            '<' => self.move(Buffer.moveToStart),
            '>' => self.move(Buffer.moveToEnd),
            'd' => try check(self.kill.killForwardWord(&self.buf, &self.undo)),
            'y' => { // Alt-Y
                const ring = &self.kill;
                const y = ring.last_yank orelse return .none;
                if (ring.entries.items.len < 2) return .none;
                const next = ring.entries.items[(ring.pointer + 1) % ring.entries.items.len];
                if (next.len > y.len and !self.fits(next.len - y.len)) return .none;
                try check(ring.yankPop(&self.buf, &self.undo));
            },
            0x7F, 0x08 => try check(self.kill.kill(&self.buf, self.buf.rangeBackwardWord(), .backward, &self.undo)), // Alt-Backspace
            // `ESC` のあとの制御キーは、そのキーとして効かせる(行編集と同じ)。
            0...0x07, 0x09...0x1A, 0x1C...0x1F => return self.handleCtrl(@intCast(c)),
            else => return .none,
        }
        return .redraw;
    }

    /// 貼り付けの本文のキー。文字、改行、`Tab` は、そのまま溜める。`Ctrl-C` は、終わりの印が届かない端末から
    /// 抜けられるよう、溜めたものを捨てて貼り付けを終える。ほかのキーは捨てる(行編集と同じ)。
    fn handlePasteKey(self: *Editor, key: Key) Allocator.Error!Action {
        const cr = self.paste_cr;
        self.paste_cr = false;
        switch (key) {
            .insert => |cp| {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                try self.paste_text.appendSlice(self.gpa, tmp[0..len]);
            },
            .ctrl => |c| switch (c) {
                0x03 => {
                    self.pasting = false;
                    self.paste_text.clearRetainingCapacity();
                    return .redraw;
                },
                0x0D => {
                    try self.paste_text.append(self.gpa, '\n');
                    self.paste_cr = true;
                },
                0x0A => if (!cr) try self.paste_text.append(self.gpa, '\n'),
                0x09 => try self.paste_text.append(self.gpa, '\t'),
                else => {},
            },
            .paste_end => {
                self.pasting = false;
                defer self.paste_text.clearRetainingCapacity();
                if (self.paste_text.items.len > 0 and self.fits(self.paste_text.items.len)) {
                    try check(self.undo.insertSlice(&self.buf, self.paste_text.items));
                }
                self.kill.breakChain();
                return .redraw;
            },
            else => {},
        }
        return .none;
    }

    /// Whether `n` more bytes keep the text within the limit.
    fn fits(self: *const Editor, n: usize) bool {
        return n <= self.limit and self.buf.text().len <= self.limit - n;
    }

    fn page(self: *const Editor) usize {
        return if (self.page_rows > 1) self.page_rows - 1 else 1;
    }

    const Direction = enum { up, down };

    /// Moves `n` lines up or down, to the goal column, stopping at the first or the last line. A page move
    /// (`n` > 1) also scrolls the pane by the same number of lines, so the cursor keeps its row.
    fn moveLines(self: *Editor, dir: Direction, n: usize) void {
        const t = self.buf.text();
        const here = self.buf.lineStart(self.buf.cursor);
        const goal = self.goal_col orelse view.column(t, here, self.buf.cursor);
        var start = here;
        var moved: usize = 0;
        while (moved < n) : (moved += 1) {
            switch (dir) {
                .up => {
                    if (start == 0) break;
                    start = self.buf.lineStart(start - 1);
                },
                .down => {
                    const end = self.buf.lineEnd(start);
                    if (end == t.len) break;
                    start = end + 1;
                },
            }
        }
        if (moved > 0) {
            self.buf.cursor = view.posAtColumn(t, start, self.buf.lineEnd(start), goal);
            if (n > 1) switch (dir) {
                .up => self.scroll.top -|= moved,
                .down => self.scroll.top += moved,
            };
        }
        self.goal_col = goal;
        self.breakChains();
    }

    fn move(self: *Editor, f: *const fn (*Buffer) void) void {
        f(&self.buf);
        self.breakChains();
    }

    fn deleteRange(self: *Editor, range: buffer.Range) Allocator.Error!void {
        if (!range.isEmpty()) try check(self.undo.deleteRange(&self.buf, range));
        self.kill.breakChain();
    }

    /// 2つの部品(キルリングと取り消し)を通らない操作のあとに、両方の連なりを切る。
    fn breakChains(self: *Editor) void {
        self.kill.breakChain();
        self.undo.breakGroup();
    }
};

/// 部品の編集の失敗のうち、確保の失敗だけを伝える。
///
/// Why: ほかの失敗(不正な UTF-8、改行、範囲の外)は、入力が解読済みの1文字で、範囲が部品の返した境界なので
/// 起きない。起きたときは、部品がバッファを変えない約束なので、無視して続ける(`line_reader.zig` と同じ)。
fn check(result: anytype) Allocator.Error!void {
    _ = result catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

/// `|` の位置にカーソルを置いた欄を作る。`|` はテキストに入らない。
fn fromMarked(marked: []const u8) !Editor {
    var e: Editor = .init(testing.allocator);
    errdefer e.deinit();
    const bar = std.mem.indexOfScalar(u8, marked, '|').?;
    const plain = try std.mem.concat(testing.allocator, u8, &.{ marked[0..bar], marked[bar + 1 ..] });
    defer testing.allocator.free(plain);
    try e.setText(plain);
    try e.buf.setCursor(bar);
    return e;
}

/// 欄のテキストを `|` つきの文字列にして、期待と比べる。
fn expectMarked(expected: []const u8, e: *const Editor) !void {
    const got = try std.mem.concat(testing.allocator, u8, &.{ e.text()[0..e.buf.cursor], "|", e.text()[e.buf.cursor..] });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// 端末から届くバイト列を解読して、欄に渡す。最後のキーの `Action` を返す。
fn feed(e: *Editor, bytes: []const u8) !Action {
    var last: Action = .none;
    var i: usize = 0;
    while (i < bytes.len) {
        switch (keys.decode(bytes[i..])) {
            .key => |k| {
                last = try e.handleKey(k.key);
                i += k.consumed;
            },
            .invalid => |n| i += n,
            .need_more => return error.TestUnexpectedResult,
        }
    }
    return last;
}

test "typing, Enter and Tab insert text, and nothing is accepted or completed" {
    var e = try fromMarked("|");
    defer e.deinit();
    try testing.expectEqual(Action.redraw, try feed(&e, "(f\rab\tc"));
    try expectMarked("(f\nab\tc|", &e);
    // `LF` の Enter も改行を入れる。
    _ = try feed(&e, "\n");
    try expectMarked("(f\nab\tc\n|", &e);
}

test "Ctrl-D and Delete remove the character at the cursor, and Ctrl-D on an empty text does not end anything" {
    var e = try fromMarked("a|bc");
    defer e.deinit();
    _ = try feed(&e, "\x04");
    try expectMarked("a|c", &e);
    _ = try feed(&e, "\x1b[3~\x7f");
    try expectMarked("|", &e);
    try testing.expectEqual(Action.redraw, try feed(&e, "\x04"));
    try expectMarked("|", &e);
}

test "Ctrl-_ undoes a run of typing, a line break and a deletion one at a time" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "abc\rd\x7f");
    try expectMarked("abc\n|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("abc\nd|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("abc\n|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("abc|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("|", &e);
}

test "up and down keep the goal column counted with tab stops, and stop at the first and the last line" {
    var e = try fromMarked("abcd|efghi\n\tx\nabcdefghi");
    defer e.deinit();
    // 桁 4 はタブ(0〜7桁)の途中なので、タブの手前に止まる。
    _ = try feed(&e, "\x0e");
    try expectMarked("abcdefghi\n|\tx\nabcdefghi", &e);
    // 目標の桁 4 は、次の行でも保たれる。
    _ = try feed(&e, "\x1b[B");
    try expectMarked("abcdefghi\n\tx\nabcd|efghi", &e);
    // 最後の行では動かない(履歴を呼び出さない)。
    _ = try feed(&e, "\x0e");
    try expectMarked("abcdefghi\n\tx\nabcd|efghi", &e);
    // 行末(桁 9)から上へ: タブのあとの `x` の後ろ(桁 9)。
    _ = try feed(&e, "\x05\x10");
    try expectMarked("abcdefghi\n\tx|\nabcdefghi", &e);
    _ = try feed(&e, "\x1b[A");
    try expectMarked("abcdefghi|\n\tx\nabcdefghi", &e);
    _ = try feed(&e, "\x10");
    try expectMarked("abcdefghi|\n\tx\nabcdefghi", &e);
}

test "a horizontal move forgets the goal column" {
    var e = try fromMarked("abcdef|\nx\nabcdef");
    defer e.deinit();
    _ = try feed(&e, "\x0e"); // 短い行の末尾へ。目標の桁は 6 のまま。
    try expectMarked("abcdef\nx|\nabcdef", &e);
    _ = try feed(&e, "\x02\x0e"); // 左へ動くと、目標の桁は 0 になる。
    try expectMarked("abcdef\nx\n|abcdef", &e);
}

/// 番号 0 から 9 の 10 行のテキスト。行 k は、バイト 2k から始まる。
const ten_lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9";

/// 欄を描いて、書き出したものを捨てる(スクロールと `page_rows` を更新するため)。
fn drawAndDiscard(e: *Editor, rows: usize, cols: usize) !view.Cursor {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    return e.draw(&out.writer, 1, rows, cols);
}

test "Ctrl-V and Alt-V move by the pane less one line and scroll with the cursor" {
    var e = try fromMarked("|" ++ ten_lines);
    defer e.deinit();
    _ = try drawAndDiscard(&e, 4, 20);
    _ = try feed(&e, "\x16");
    try testing.expectEqual(@as(usize, 6), e.buf.cursor); // 行 3 の先頭
    try testing.expectEqual(@as(usize, 3), e.scroll.top);
    // 描き直しても、カーソルは欄の最上行のまま。
    try testing.expectEqual(view.Cursor{ .row = 1, .col = 4 }, try drawAndDiscard(&e, 4, 20));
    _ = try feed(&e, "\x16\x16\x16");
    try testing.expectEqual(@as(usize, 18), e.buf.cursor); // 最後の行(行 9)で止まる
    _ = try feed(&e, "\x1bv");
    try testing.expectEqual(@as(usize, 12), e.buf.cursor); // 行 6
    _ = try feed(&e, "\x1bv\x1bv\x1bv");
    try testing.expectEqual(@as(usize, 0), e.buf.cursor);
    try testing.expectEqual(@as(usize, 0), e.scroll.top);
}

test "Alt-< and Alt-> go to the start and the end of the text" {
    var e = try fromMarked("ab\nc|d\nef");
    defer e.deinit();
    _ = try feed(&e, "\x1b>");
    try expectMarked("ab\ncd\nef|", &e);
    _ = try feed(&e, "\x1b<");
    try expectMarked("|ab\ncd\nef", &e);
}

test "Ctrl-X o asks for the other pane, and Ctrl-X with any other key drops that key" {
    var e = try fromMarked("|");
    defer e.deinit();
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.other_pane, try feed(&e, "o"));
    try expectMarked("|", &e);
    try testing.expectEqual(Action.none, try feed(&e, "\x18x"));
    try expectMarked("|", &e);
    try testing.expectEqual(Action.redraw, try feed(&e, "x"));
    try expectMarked("x|", &e);
    // 前置きのあとの `Ctrl-K` も、切り取らずに捨てる。
    _ = try feed(&e, "\x01\x18\x0b");
    try expectMarked("|x", &e);
}

test "a paste right after Ctrl-X is still a paste" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "\x18\x1b[200~ok\x1b[201~");
    try expectMarked("ok|", &e);
}

test "kills join lines at a line end, are yanked back, and a yank can be rotated" {
    var e = try fromMarked("ab|\ncd");
    defer e.deinit();
    _ = try feed(&e, "\x0b");
    try expectMarked("ab|cd", &e);
    _ = try feed(&e, "\x0b");
    try expectMarked("ab|", &e);
    // 続けた切り取りは1つの項目にまとまる。
    _ = try feed(&e, "\x19");
    try expectMarked("ab\ncd|", &e);
    _ = try feed(&e, "\x01\x0b\x1b<\x19");
    try expectMarked("cd|ab\n", &e);
    _ = try feed(&e, "\x1by");
    try expectMarked("\ncd|ab\n", &e);
    _ = try feed(&e, "\x17");
    try expectMarked("\n|ab\n", &e);
    // `Alt-Backspace` は、単語の文字でない改行も、単語の前の区切りとして取る。
    _ = try feed(&e, "\x1b\x7f");
    try expectMarked("|ab\n", &e);
}

test "text past the limit is refused, and the text is left as it was" {
    var e = try fromMarked("|");
    defer e.deinit();
    e.limit = 4;
    _ = try feed(&e, "abcde");
    try expectMarked("abcd|", &e);
    try testing.expectEqual(Action.none, try feed(&e, "\r"));
    try testing.expectEqual(Action.none, try feed(&e, "\t"));
    try testing.expectEqual(Action.none, try feed(&e, "\xe3\x81\x82"));
    try expectMarked("abcd|", &e);
    // 1つの全角の文字(3バイト)は、残り 3 バイトに入る。
    _ = try feed(&e, "\x7f\x7f\x7f\x7f\xe3\x81\x82");
    try expectMarked("あ|", &e);
    // 貼り付けは、入りきらなければ、全体を断る。
    _ = try feed(&e, "\x1b[200~xy\x1b[201~");
    try expectMarked("あ|", &e);
    _ = try feed(&e, "\x1b[200~x\x1b[201~");
    try expectMarked("あx|", &e);
    // 切り取った項目の貼り付けも、入りきらなければ断る。
    _ = try feed(&e, "\x15\x19\x19");
    try expectMarked("あx|", &e);
    try testing.expectError(error.TooLarge, e.setText("abcde"));
    try expectMarked("あx|", &e);
    try e.setText("abcd");
    try expectMarked("|abcd", &e);
}

test "Alt-Y is refused when the older item does not fit" {
    var e = try fromMarked("|");
    defer e.deinit();
    e.limit = 6;
    _ = try feed(&e, "abc\x15x\x15\x19");
    try expectMarked("x|", &e);
    _ = try feed(&e, "\x1by"); // 入る
    try expectMarked("abc|", &e);
    _ = try feed(&e, "\x1by"); // 短くなる回転は、いつも入る
    try expectMarked("x|", &e);
    _ = try feed(&e, "\x01zzzz\x05\x19");
    try expectMarked("zzzzxx|", &e);
    _ = try feed(&e, "\x1by"); // `abc` に回すと 8 バイトになるので、断る
    try expectMarked("zzzzxx|", &e);
}

test "a bracketed paste goes in as one record, with CR and CR LF as line breaks" {
    var e = try fromMarked("x|");
    defer e.deinit();
    try testing.expectEqual(Action.none, try feed(&e, "\x1b[200~a\r\nb\rc\td\n"));
    try expectMarked("x|", &e);
    try testing.expectEqual(Action.redraw, try feed(&e, "\x1b[201~"));
    try expectMarked("xa\nb\nc\td\n|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("x|", &e);
    // `Ctrl-C` は、溜めたものを捨てて貼り付けを終える。
    _ = try feed(&e, "\x1b[200~abc\x03y");
    try expectMarked("xy|", &e);
}

test "setText refuses a carriage return and invalid UTF-8 without changing the text" {
    var e = try fromMarked("ab|");
    defer e.deinit();
    try testing.expectError(error.CarriageReturn, e.setText("a\r\nb"));
    try testing.expectError(error.InvalidUtf8, e.setText("a\xffb"));
    try expectMarked("ab|", &e);
    // 置き換えると、取り消しの記録は無くなる。
    _ = try feed(&e, "c");
    try e.setText("new");
    _ = try feed(&e, "\x1f");
    try expectMarked("|new", &e);
}

test "draw scrolls the pane to the cursor and returns its place" {
    var e = try fromMarked(ten_lines ++ "|");
    defer e.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const cursor = try e.draw(&out.writer, 3, 3, 20);
    try testing.expectEqual(@as(usize, 7), e.scroll.top);
    try testing.expectEqualStrings(
        "\x1b[3;1H\x1b[K 8 7" ++
            "\x1b[4;1H\x1b[K 9 8" ++
            "\x1b[5;1H\x1b[K10 9",
        out.written(),
    );
    try testing.expectEqual(view.Cursor{ .row = 5, .col = 5 }, cursor);
}

test "a control key after ESC acts as the control key" {
    var e = try fromMarked("ab|");
    defer e.deinit();
    _ = try feed(&e, "\x1b\x01");
    try expectMarked("|ab", &e);
}

test "random keys keep the text valid, the cursor on a boundary and the text within the limit" {
    var prng: std.Random.DefaultPrng = .init(0x11b);
    const random = prng.random();
    var e: Editor = .init(testing.allocator);
    defer e.deinit();
    e.limit = 64;
    const pieces = [_][]const u8{
        "a",
        "あ",
        "\t",
        "\r",
        "\x7f",
        "\x04",
        "\x0b",
        "\x15",
        "\x17",
        "\x19",
        "\x1by",
        "\x1b\x7f",
        "\x1f",
        "\x14",
        "\x0e",
        "\x10",
        "\x16",
        "\x1bv",
        "\x01",
        "\x05",
        "\x02",
        "\x06",
        "\x1bb",
        "\x1bf",
        "\x1b<",
        "\x1b>",
        "\x18",
        "o",
        "\x1b[200~p\rq\x1b[201~",
        "\x1bd",
    };
    for (0..3000) |k| {
        _ = try feed(&e, pieces[random.uintLessThan(usize, pieces.len)]);
        if (k % 97 == 0) _ = try drawAndDiscard(&e, 1 + random.uintLessThan(usize, 6), 1 + random.uintLessThan(usize, 12));
        try testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try testing.expect(std.mem.indexOfScalar(u8, e.text(), '\r') == null);
        try testing.expect(e.buf.isBoundary(e.buf.cursor));
        try testing.expect(e.text().len <= e.limit);
    }
}
