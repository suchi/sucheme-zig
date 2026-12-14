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
//! - 編集: 文字の入力、`Enter`(改行を入れ、次の行を `indent.zig` の規則で字下げする。12c)、`Tab`(タブを入れる)、`Backspace`、`Ctrl-D` と `Delete`
//!   (カーソルの文字を消す)、`Ctrl-T`(入れ替え)。
//! - 切り取りと貼り付け: `Ctrl-K` `Ctrl-U` `Ctrl-W` `Alt-D` `Alt-Backspace`、`Ctrl-Y` `Alt-Y`。
//! - 取り消し: `Ctrl-_`。
//! - 欄の移動: `Ctrl-X o`(Emacs の窓の移動に合わせる。計画書 0033 の決定2)。保存: `Ctrl-X Ctrl-S`(11d)。
//!   評価: `Ctrl-X Ctrl-E`(カーソルの最上位の式)、`Ctrl-X Ctrl-B`(テキストの全体)、`Ctrl-X Ctrl-R`(環境を
//!   作り直してからテキストの全体。12e)。誤りの位置へ移る:
//!   `` Ctrl-X ` ``(11e)。`Ctrl-X` は前置きで、続くキーがこれらでなければ、そのキーごと捨てる。
//! - 括弧つきの貼り付け: 始まりと終わりの印の間を溜め、1つの記録として入れる(`CR` と `CR LF` は改行にする)。
//! - 逐次検索: `Ctrl-S`(前方)と `Ctrl-R`(後方)。行の番号への移動: `Alt-G`(12d)。問い合わせの間のキーは
//!   `handlePromptKey` の doc にある。問い合わせは、状態の行に出す(`prompt` と `file_pane.zig`)。
//!
//! 行編集との違い: `Enter` は確定せずに改行を入れ、`Tab` は補完せずにタブを入れ、`Ctrl-D` は空のテキストでも
//! 終わりにしない。上下の移動は、先頭と末尾の行で止まる(履歴を呼び出さない)。桁は、タブ位置で数える
//! (`editor_view.zig`)。カーソルの隣の括弧に対応する括弧は、行編集と同じ規則(`line_editor/parens.zig` の
//! `matching`)で求め、`draw` が反転して描く(12c)。

const std = @import("std");
const buffer = @import("../line_editor/buffer.zig");
const undo_mod = @import("../line_editor/undo.zig");
const kill_ring = @import("../line_editor/kill_ring.zig");
const keys = @import("../line_editor/keys.zig");
const view = @import("editor_view.zig");
const indent = @import("indent.zig");
const parens = @import("../line_editor/parens.zig");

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
/// 記録は、取り除いたテキストの複製を持つ。件数には上限があるが、総量には上限が無い。1件は最大でテキストの
/// 上限(1 MiB)なので、1 MiB の1行を `Ctrl-K` と `Ctrl-Y` で繰り返すと、取り消しの記録(1000 件)と
/// キルリング(32 件)で、最大で約 1 GiB を持ちうる。総量の上限は、まだ置いていない(11b のレビューの記録)。
pub const undo_limit: usize = 1000;

/// What the caller does after a key.
pub const Action = enum {
    /// Nothing changed.
    none,
    /// The text, the cursor or the scroll changed; draw the pane again.
    redraw,
    /// `Ctrl-X o`: move to the other pane.
    other_pane,
    /// `Ctrl-X Ctrl-S`: save the text to its file.
    save,
    /// `Ctrl-X Ctrl-E`: evaluate the top-level form at the cursor.
    eval_form,
    /// `Ctrl-X Ctrl-B`: evaluate the whole text.
    eval_file,
    /// `Ctrl-X Ctrl-R`: make the environment again, then evaluate the whole text (12e).
    eval_fresh,
    /// `` Ctrl-X ` ``: go to the place of the last error.
    jump_to_error,
};

/// The largest number of digits the go-to-line prompt takes.
const max_line_digits: usize = 9;

/// An incremental search or a go-to-line prompt in progress (12d).
pub const Prompt = struct {
    kind: Kind,
    /// The cursor and the scroll when the prompt began. `Ctrl-G` goes back to them.
    origin: usize,
    origin_scroll: view.Scroll,
    /// The last search found nothing (the cursor stays at the last match).
    failed: bool = false,
    /// The cursor is at a match. 一致がまだ無い間の後方の検索は、カーソルの位置から始まる一致を数えない。
    at_match: bool = false,

    pub const Kind = enum { search_forward, search_backward, goto_line };
};

/// What the status row shows for a prompt: a label and what has been typed.
pub const PromptView = struct {
    label: []const u8,
    query: []const u8,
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
    /// Whether `draw` shows the parenthesis that matches the one next to the cursor.
    /// 焦点の無い欄では、カーソルがそこに無いので、呼び出し側が偽にする(`file_pane.zig`)。
    show_match: bool = true,
    /// `Ctrl-X` was the last key.
    prefix: bool = false,
    /// Between the marks of a bracketed paste.
    pasting: bool = false,
    paste_text: std.ArrayList(u8) = .empty,
    /// The last byte of the paste was `CR`, so a following `LF` is the same line break.
    paste_cr: bool = false,
    /// The paste grew past `limit`. The rest of it is dropped, and the end mark refuses it.
    paste_overflow: bool = false,
    /// The incremental search or the go-to-line prompt in progress, or null.
    prompt: ?Prompt = null,
    /// What has been typed into the prompt: the search query, or the digits of the line number.
    query: std.ArrayList(u8) = .empty,
    /// The text as it was last loaded or saved. `isModified` compares the text with it.
    ///
    /// Why: 変更の印を、編集の操作ごとに立てる形にすると、テキストを変える経路(打鍵、切り取り、貼り付け、
    /// 取り消し)のどれかで立て忘れうる。保存した版を持って比べれば、経路によらず正しく、取り消しで保存した
    /// 版に戻ったときも印が消える。代わりに、テキストと同じ大きさ(最大 1 MiB)を余分に持ち、比べるたびに
    /// 全体を走査する。
    saved: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) Editor {
        return .{
            .gpa = gpa,
            .buf = .init(gpa),
            .undo = .init(gpa, undo_limit),
            .kill = .init(gpa, kill_ring.default_max_entries),
        };
    }

    pub fn deinit(self: *Editor) void {
        self.query.deinit(self.gpa);
        self.saved.deinit(self.gpa);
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

    /// Whether the text differs from the text last loaded with `setText` or marked with `markSaved`.
    pub fn isModified(self: *const Editor) bool {
        return !std.mem.eql(u8, self.saved.items, self.buf.text());
    }

    /// Records the present text as saved, so that `isModified` is false until the next change.
    /// 失敗したときは、前に保存した版を残す。
    pub fn markSaved(self: *Editor) Allocator.Error!void {
        try self.saved.ensureTotalCapacity(self.gpa, self.buf.text().len);
        self.saved.clearRetainingCapacity();
        self.saved.appendSliceAssumeCapacity(self.buf.text());
    }

    /// Replaces the whole text, puts the cursor at the start and forgets the undo records. The new text is
    /// the saved one (`isModified` is false).
    /// 途中の貼り付けと `Ctrl-X` の前置きも捨てる。失敗したときは、何も変えない。`s` は、欄のテキスト
    /// (`text()`)の一部であってはならない。
    pub fn setText(self: *Editor, s: []const u8) SetTextError!void {
        if (s.len > self.limit) return error.TooLarge;
        // 保存した版の容量を先に確保して、テキストを置き換えたあとに失敗しないようにする。
        try self.saved.ensureTotalCapacity(self.gpa, s.len);
        _ = self.buf.replaceRange(.{ .start = 0, .end = self.buf.text().len }, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return error.InvalidUtf8,
            error.CarriageReturn => return error.CarriageReturn,
            // 全体の範囲は、いつも境界である。
            error.InvalidRange => unreachable,
        };
        self.saved.clearRetainingCapacity();
        self.saved.appendSliceAssumeCapacity(s);
        self.buf.cursor = 0;
        self.undo.clear();
        self.kill.breakChain();
        self.goal_col = null;
        self.scroll = .{};
        self.prefix = false;
        self.endPaste();
        self.endPrompt();
    }

    /// Puts the cursor at byte `pos` of the text, or at its end when `pos` is past it. `pos` は文字の境界である。
    pub fn setCursor(self: *Editor, pos: usize) void {
        self.buf.cursor = @min(pos, self.buf.text().len);
        self.goal_col = null;
        self.kill.breakChain();
    }

    /// Leaves the paste mode and drops what it gathered.
    fn endPaste(self: *Editor) void {
        self.pasting = false;
        self.paste_text.clearRetainingCapacity();
        self.paste_cr = false;
        self.paste_overflow = false;
    }

    /// Draws the pane at `top_row`, `rows` by `cols`, after scrolling it so that the cursor is seen.
    /// Returns where the cursor is on the screen.
    pub fn draw(self: *Editor, w: *std.Io.Writer, top_row: usize, rows: usize, cols: usize) std.Io.Writer.Error!view.Cursor {
        self.page_rows = @max(rows, 1);
        self.scroll = view.follow(self.buf.text(), self.buf.cursor, self.scroll, rows, cols);
        return view.draw(w, .{
            .text = self.buf.text(),
            .cursor = self.buf.cursor,
            .highlight = if (self.show_match) parens.matching(self.buf.text(), self.buf.cursor) else null,
            .scroll = self.scroll,
            .top_row = top_row,
            .rows = rows,
            .cols = cols,
        });
    }

    pub fn handleKey(self: *Editor, key: Key) Allocator.Error!Action {
        if (self.pasting) return self.handlePasteKey(key);
        if (self.prompt != null) {
            if (try self.handlePromptKey(key)) |action| return action;
            // 問い合わせを閉じたので、状態の行を描き直させる。キー自身が何も変えなくても(割り当ての無いキー、
            // `Ctrl-X` の前置き)、古い問い合わせが状態の行に残らないようにする。
            const action = try self.handleKey(key);
            return if (action == .none) .redraw else action;
        }
        // 貼り付けの始まりは、前置きを取り消して、貼り付けとして扱う(本文がキーとして解釈されないように)。
        if (self.prefix and key != .paste_begin) {
            self.prefix = false;
            self.breakChains();
            self.goal_col = null;
            return switch (key) {
                .insert => |cp| switch (cp) {
                    'o' => .other_pane,
                    '`' => .jump_to_error,
                    else => .none,
                },
                .ctrl => |c| switch (c) {
                    0x13 => .save,
                    0x05 => .eval_form,
                    0x02 => .eval_file,
                    0x12 => .eval_fresh,
                    else => .none,
                },
                else => .none,
            };
        }
        self.prefix = false;
        const vertical = switch (key) {
            .arrow => |a| a == .up or a == .down,
            .ctrl => |c| c == 0x0E or c == 0x10 or c == 0x16,
            // `ESC` のあとの `Ctrl-N` `Ctrl-P` `Ctrl-V` も、`handleAlt` が同じキーとして扱う。
            .alt => |c| c == 'v' or c == 0x0E or c == 0x10 or c == 0x16,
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
                self.endPaste();
                self.pasting = true;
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
                if (!try self.newlineAndIndent()) return .none;
                self.kill.breakChain();
            },
            0x13 => self.beginPrompt(.search_forward), // Ctrl-S
            0x12 => self.beginPrompt(.search_backward), // Ctrl-R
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
            'g' => self.beginPrompt(.goto_line),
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

    /// What the status row shows while a prompt is in progress, or null.
    pub fn promptView(self: *const Editor) ?PromptView {
        const p = self.prompt orelse return null;
        const label: []const u8 = switch (p.kind) {
            .search_forward => if (p.failed) "Failing I-search: " else "I-search: ",
            .search_backward => if (p.failed) "Failing I-search backward: " else "I-search backward: ",
            .goto_line => "Goto line: ",
        };
        return .{ .label = label, .query = self.query.items };
    }

    fn beginPrompt(self: *Editor, kind: Prompt.Kind) void {
        self.query.clearRetainingCapacity();
        self.prompt = .{ .kind = kind, .origin = self.buf.cursor, .origin_scroll = self.scroll };
        self.breakChains();
    }

    fn endPrompt(self: *Editor) void {
        self.prompt = null;
        self.query.clearRetainingCapacity();
    }

    /// The keys while a prompt is in progress. Returns the action when the prompt takes the key, or null when the
    /// prompt has ended and the key is to be handled as usual.
    ///
    /// 逐次検索の間(行編集の逐次検索と同じ形):
    /// - 文字: 問い合わせに足し、カーソルの位置(いまの一致か、始めた位置)から、向きに合わせて探す。一致がまだ
    ///   無い後方の検索は、カーソルの位置から始まる一致を数えない(カーソルより前を探す)。
    /// - `Ctrl-S` と `Ctrl-R`: 向きをそれに変えて、次(前)の一致へ。回り込まない。問い合わせが空なら、向きだけ変える。
    /// - `Backspace`: 問い合わせを1文字縮め、始めた位置から探し直す。
    /// - `Enter`: いまの位置で終える。`Ctrl-G` と `Ctrl-C`: 始めた位置とスクロールに戻って終える。
    /// - それ以外のキー(貼り付けの始まりを含む): いまの位置で終え、そのキーを通常の割り当てで処理する。キーが
    ///   何も変えなくても、状態の行を描き直させる(`handleKey`)。
    ///
    /// 行の番号への移動の間:
    /// - 数字: 足す(`max_line_digits` 桁まで)。`Backspace`: 1桁消す。
    /// - `Enter`: その行の先頭へ移って終える。行の数より大きい番号は最後の行、0 は最初の行に寄せる。空なら動かない。
    /// - `Ctrl-G` と `Ctrl-C`: 動かずに終える。貼り付けの始まり: 終えて、通常の割り当てで処理する。
    /// - それ以外のキー: 捨てる。
    fn handlePromptKey(self: *Editor, key: Key) Allocator.Error!?Action {
        const p = &self.prompt.?;
        switch (key) {
            .ctrl => |c| switch (c) {
                0x07, 0x03 => { // Ctrl-G, Ctrl-C
                    if (p.kind != .goto_line) {
                        self.buf.cursor = p.origin;
                        self.scroll = p.origin_scroll;
                    }
                    self.endPrompt();
                    return .redraw;
                },
                0x0A, 0x0D => { // Enter
                    if (p.kind == .goto_line) self.gotoLine();
                    self.endPrompt();
                    return .redraw;
                },
                0x08, 0x7F => { // Backspace
                    const q = self.query.items;
                    if (q.len > 0) {
                        var cut = q.len - 1;
                        while (cut > 0 and q[cut] & 0xC0 == 0x80) cut -= 1;
                        self.query.shrinkRetainingCapacity(cut);
                    }
                    if (p.kind != .goto_line) {
                        // 始めた位置には一致が無いとみなして探し直す(後方なら、始めた位置から始まる一致を数えない)。
                        p.at_match = false;
                        self.searchFrom(p.origin, p.kind, p.kind == .search_backward);
                    }
                    return .redraw;
                },
                0x13, 0x12 => if (p.kind != .goto_line) { // Ctrl-S, Ctrl-R
                    p.kind = if (c == 0x13) .search_forward else .search_backward;
                    if (self.query.items.len > 0) self.searchFrom(self.buf.cursor, p.kind, true);
                    return .redraw;
                },
                else => {},
            },
            .insert => |cp| {
                if (p.kind == .goto_line) {
                    if (cp < '0' or cp > '9' or self.query.items.len >= max_line_digits) return .none;
                    try self.query.append(self.gpa, @intCast(cp));
                    return .redraw;
                }
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                try self.query.appendSlice(self.gpa, tmp[0..len]);
                // いまの一致が伸びるかを見る。一致がまだ無い後方の検索は、カーソルの位置より前を探す(Emacs と同じ)。
                self.searchFrom(self.buf.cursor, p.kind, p.kind == .search_backward and !p.at_match);
                return .redraw;
            },
            else => {},
        }
        if (p.kind == .goto_line and key != .paste_begin) return .none;
        self.endPrompt();
        return null;
    }

    /// Looks for the query from `from` in the direction of `kind`, and puts the cursor at the start of the match.
    ///
    /// `next` が偽なら、`from` から始まる一致も数える(打つたびに、いまの一致が伸びるかを見る)。真なら、`from` の
    /// 一致を飛ばして、次(前)の一致を探す。見つからなければ、カーソルを動かさずに `failed` を立てる。
    /// 問い合わせが空なら、カーソルを `from` に置く。
    fn searchFrom(self: *Editor, from: usize, kind: Prompt.Kind, next: bool) void {
        const p = &self.prompt.?;
        const t = self.buf.text();
        const q = self.query.items;
        if (q.len == 0) {
            self.buf.cursor = from;
            p.failed = false;
            p.at_match = false;
            return;
        }
        const found: ?usize = switch (kind) {
            .search_forward => std.mem.indexOfPos(u8, t, if (next) from + 1 else from, q),
            .search_backward => blk: {
                // 始まりが `from` 以下(`next` なら `from` 未満)の一致のうち、最後のもの。
                if (next and from == 0) break :blk null;
                const last_start = if (next) from - 1 else from;
                break :blk std.mem.lastIndexOf(u8, t[0..@min(last_start + q.len, t.len)], q);
            },
            .goto_line => unreachable,
        };
        if (found) |at| {
            self.buf.cursor = at;
            p.failed = false;
            p.at_match = true;
        } else p.failed = true;
    }

    /// Moves the cursor to the start of the line whose number is in the query.
    fn gotoLine(self: *Editor) void {
        const digits = self.query.items;
        if (digits.len == 0) return;
        const n = std.fmt.parseInt(usize, digits, 10) catch return;
        const t = self.buf.text();
        const line = @min(@max(n, 1), view.lineCount(t));
        self.setCursor(view.lineStartAt(t, line - 1) orelse t.len);
    }

    /// 貼り付けの本文のキー。文字、改行、`Tab` は、そのまま溜める。`Ctrl-C` は、終わりの印が届かない端末から
    /// 抜けられるよう、溜めたものを捨てて貼り付けを終える。ほかのキーは捨てる(行編集と同じ)。
    ///
    /// 溜めた量が `limit` を超えたら、溢れた印を立てて、それ以降を捨てる。終わりの印で、貼り付け全体を断る。
    /// Why: 溜める量に上限が無いと、終わりの印が届かない端末や、巨大な貼り付けで、メモリを使い続ける。
    fn handlePasteKey(self: *Editor, key: Key) Allocator.Error!Action {
        const cr = self.paste_cr;
        self.paste_cr = false;
        switch (key) {
            .insert => |cp| {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                try self.gather(tmp[0..len]);
            },
            .ctrl => |c| switch (c) {
                0x03 => {
                    self.endPaste();
                    return .redraw;
                },
                0x0D => {
                    try self.gather("\n");
                    self.paste_cr = true;
                },
                0x0A => if (!cr) try self.gather("\n"),
                0x09 => try self.gather("\t"),
                else => {},
            },
            .paste_end => {
                defer self.endPaste();
                const t = self.paste_text.items;
                if (!self.paste_overflow and t.len > 0 and self.fits(t.len)) {
                    try check(self.undo.insertSlice(&self.buf, t));
                }
                self.kill.breakChain();
                return .redraw;
            },
            else => {},
        }
        return .none;
    }

    /// Adds `s` to the paste, unless the paste has grown past `limit`.
    fn gather(self: *Editor, s: []const u8) Allocator.Error!void {
        if (self.paste_overflow) return;
        if (self.paste_text.items.len + s.len > self.limit) {
            self.paste_overflow = true;
            self.paste_text.clearAndFree(self.gpa);
            return;
        }
        try self.paste_text.appendSlice(self.gpa, s);
    }

    /// Breaks the line at the cursor and indents the new line (計画書 0034 の決定4)。
    ///
    /// カーソルの前後の空白とタブ(同じ行の中)を取り除いてから、改行と字下げの空白を入れる。全体を1つの取り消しの
    /// 記録にする。カーソルが文字列などの字句の中にあるときは、何も取り除かず、改行だけを入れる(中身を変えない)。
    /// `#\ `(空白の文字)の空白も取り除かない。上限に入らなければ、何も変えずに偽を返す。
    fn newlineAndIndent(self: *Editor) Allocator.Error!bool {
        const t = self.buf.text();
        const cur = self.buf.cursor;
        var start = cur;
        var end = cur;
        if (!parens.enclosing(t, cur).in_token) {
            while (start > 0 and isBlank(t[start - 1])) start -= 1;
            if (start < cur and isCharacterPrefix(t, start)) start += 1;
            while (end < t.len and isBlank(t[end])) end += 1;
        }
        const col = indent.column(t, start);
        const removed = end - start;
        if (1 + col > removed and !self.fits(1 + col - removed)) return false;
        const s = try self.gpa.alloc(u8, 1 + col);
        defer self.gpa.free(s);
        s[0] = '\n';
        @memset(s[1..], ' ');
        try check(self.undo.replaceRange(&self.buf, .{ .start = start, .end = end }, s));
        return true;
    }

    /// Whether the text just before `pos` is `#\`, so that the blank at `pos` is the character `#\ `.
    /// `#\\`(バックスラッシュの文字)のあとの空白は区切りなので、当たらない。
    fn isCharacterPrefix(t: []const u8, pos: usize) bool {
        if (pos < 2 or t[pos - 1] != '\\' or t[pos - 2] != '#') return false;
        return !(pos >= 3 and t[pos - 3] == '\\');
    }

    fn isBlank(c: u8) bool {
        return c == ' ' or c == '\t';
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
    /// (`n` > 1) also scrolls the pane by the lines it moved, so the cursor keeps its row, except when the
    /// pane cannot scroll that far up (the top of the pane reaches the first line).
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
    try expectMarked("(f\n ab\tc|", &e);
    // `LF` の Enter も改行を入れる。
    _ = try feed(&e, "\n");
    try expectMarked("(f\n ab\tc\n |", &e);
}

test "Enter indents the new line by the rule of the indent module, and one undo removes the break and the spaces" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "(define (sq x)\r(* x x))\r");
    try expectMarked("(define (sq x)\n  (* x x))\n|", &e);
    _ = try feed(&e, "(display (sq 3)\r\"a\r");
    // 文字列の中の改行は、字下げしない。
    try expectMarked("(define (sq x)\n  (* x x))\n(display (sq 3)\n         \"a\n|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("(define (sq x)\n  (* x x))\n(display (sq 3)\n         \"a|", &e);
    _ = try feed(&e, "\x1f");
    try expectMarked("(define (sq x)\n  (* x x))\n(display (sq 3)\n         |", &e);
    // 改行と字下げの空白は、1回の取り消しで消える。
    _ = try feed(&e, "\x1f");
    try expectMarked("(define (sq x)\n  (* x x))\n(display (sq 3)|", &e);
}

test "Enter in the middle of a line drops the blanks around the cursor before it indents" {
    const cases = [_]struct { start: []const u8, want: []const u8 }{
        // 後ろの空白は、字下げの前に消える(`b` は規則の桁に来る)。
        .{ .start = "(f a| b)", .want = "(f a\n   |b)" },
        // 前の空白は、前の行の末尾に残らない。
        .{ .start = "(f a |b)", .want = "(f a\n   |b)" },
        .{ .start = "(f a \t |\t b)", .want = "(f a\n   |b)" },
        // 本体を持つ形の名前のあとの空白も消える。
        .{ .start = "(define   |x)", .want = "(define\n  |x)" },
        // 空白だけの行は、空になる。
        .{ .start = "(a\n   |", .want = "(a\n\n |" },
        // 文字列の中の空白は、消さない。
        .{ .start = "(f \"a | b\")", .want = "(f \"a \n| b\")" },
        // 空白の文字(`#\ `)の空白は、消さない。
        .{ .start = "(f #\\ |)", .want = "(f #\\ \n   |)" },
        .{ .start = "(f #\\   |)", .want = "(f #\\ \n   |)" },
        // バックスラッシュの文字(`#\\`)のあとの空白は、区切りなので消す。
        .{ .start = "(f #\\\\ |)", .want = "(f #\\\\\n   |)" },
    };
    for (cases) |c| {
        var e = try fromMarked(c.start);
        defer e.deinit();
        _ = try feed(&e, "\r");
        try expectMarked(c.want, &e);
        // 1回の取り消しで、元に戻る。
        _ = try feed(&e, "\x1f");
        try expectMarked(c.start, &e);
    }
}

test "Enter is refused when the line break and its indentation do not fit" {
    var e = try fromMarked("|");
    defer e.deinit();
    e.limit = 6;
    _ = try feed(&e, "(let");
    // 改行と2桁の字下げで 7 バイトになるので、断る。
    try testing.expectEqual(Action.none, try feed(&e, "\r"));
    try expectMarked("(let|", &e);
    _ = try feed(&e, "\x7f\x7f");
    _ = try feed(&e, "\r");
    try expectMarked("(l\n |", &e);
}

test "draw shows the parenthesis that matches the one next to the cursor, unless the match is turned off" {
    var e = try fromMarked("(a (b))|");
    defer e.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try e.draw(&out.writer, 1, 1, 20);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 \x1b[7m(\x1b[27ma (b))", out.written());
    out.clearRetainingCapacity();
    e.show_match = false;
    _ = try e.draw(&out.writer, 1, 1, 20);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 (a (b))", out.written());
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

test "Ctrl-X Ctrl-S asks for a save, and Ctrl-S alone begins a search" {
    var e = try fromMarked("a|b");
    defer e.deinit();
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.save, try feed(&e, "\x13"));
    try expectMarked("a|b", &e);
    try expectPrompt("", &e);
    // 前置きは使われたので、続く `Ctrl-S` は保存にならず、検索を始める。
    try testing.expectEqual(Action.redraw, try feed(&e, "\x13"));
    try expectPrompt("I-search: ", &e);
    // 検索の間の Ctrl-X は、検索を終えてから前置きになる。状態の行を描き直させる。
    try testing.expectEqual(Action.redraw, try feed(&e, "\x18"));
    try expectPrompt("", &e);
    try testing.expectEqual(Action.save, try feed(&e, "\x13"));
}

test "Ctrl-X Ctrl-E, Ctrl-X Ctrl-B and Ctrl-X ` ask to evaluate the form, the file, and to go to the error" {
    var e = try fromMarked("a|b");
    defer e.deinit();
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.eval_form, try feed(&e, "\x05"));
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.eval_file, try feed(&e, "\x02"));
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.jump_to_error, try feed(&e, "`"));
    try testing.expectEqual(Action.none, try feed(&e, "\x18"));
    try testing.expectEqual(Action.eval_fresh, try feed(&e, "\x12"));
    try expectMarked("a|b", &e);
    // 前置きの無い `Ctrl-E` と `Ctrl-B` は、これまでどおり移動である。
    _ = try feed(&e, "\x05");
    try expectMarked("ab|", &e);
}

test "setCursor puts the cursor at a place in the text and forgets the column the up and down keys keep" {
    var e = try fromMarked("ab\n|cd");
    defer e.deinit();
    _ = try feed(&e, "\x1b[A");
    e.setCursor(4);
    try expectMarked("ab\nc|d", &e);
    try testing.expect(e.goal_col == null);
    // テキストより後ろは、末尾に寄せる。
    e.setCursor(100);
    try expectMarked("ab\ncd|", &e);
}

test "a paste right after Ctrl-X is still a paste" {
    var e = try fromMarked("|");
    defer e.deinit();
    // 本文の `Ctrl-A` は、貼り付けの中では捨てられる。キーとして効けば、`o` の前へ動く。
    _ = try feed(&e, "\x18\x1b[200~o\x01k\x1b[201~");
    try expectMarked("ok|", &e);
    // 貼り付けは1つの記録なので、1回の取り消しで全部消える。
    _ = try feed(&e, "\x1f");
    try expectMarked("|", &e);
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
        try testing.expect(e.paste_text.items.len <= e.limit);
    }
}

test "a paste that grows past the limit stops gathering, is refused at its end, and the next paste counts anew" {
    var e = try fromMarked("|");
    defer e.deinit();
    e.limit = 4;
    _ = try feed(&e, "\x1b[200~abcdefghijklmnop");
    try testing.expect(e.paste_overflow);
    try testing.expectEqual(@as(usize, 0), e.paste_text.items.len);
    _ = try feed(&e, "\x1b[201~");
    try expectMarked("|", &e);
    _ = try feed(&e, "\x1b[200~abcd\x1b[201~");
    try expectMarked("abcd|", &e);
}

test "ESC Ctrl-N, ESC Ctrl-P and ESC Ctrl-V keep the goal column as the keys themselves do" {
    var e = try fromMarked("abcdef|\nx\nabcdef");
    defer e.deinit();
    _ = try feed(&e, "\x1b\x0e\x1b\x0e");
    try expectMarked("abcdef\nx\nabcdef|", &e);
    _ = try feed(&e, "\x1b\x10\x1b\x10");
    try expectMarked("abcdef|\nx\nabcdef", &e);
    // 欄を描く前は、1画面は1行である。
    _ = try feed(&e, "\x1b\x16\x1b\x16");
    try expectMarked("abcdef\nx\nabcdef|", &e);
}

test "setText ends a paste in the middle, and forgets the prefix, the goal column and the scroll" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "\x1b[200~xyz");
    try e.setText("file");
    _ = try feed(&e, "\x1b[201~");
    try expectMarked("|file", &e);
    _ = try feed(&e, "\x18");
    try e.setText("ab");
    _ = try feed(&e, "o");
    try expectMarked("o|ab", &e);
    try e.setText("abcdef\nx\nabcdef");
    try e.buf.setCursor(6);
    _ = try feed(&e, "\x0e");
    try e.setText("abcdef\nx\nabcdef");
    _ = try feed(&e, "\x0e"); // 目標の桁は、行頭の 0 から数え直す
    try expectMarked("abcdef\n|x\nabcdef", &e);
    e.scroll = .{ .top = 5, .left = 3 };
    try e.setText("a");
    try testing.expectEqual(view.Scroll{}, e.scroll);
}

test "a run of up, down and page moves keeps the goal column across short and empty lines" {
    var e = try fromMarked("abcdef|\nx\n\nabcdef\nxy");
    defer e.deinit();
    _ = try feed(&e, "\x0e\x0e");
    try expectMarked("abcdef\nx\n|\nabcdef\nxy", &e);
    _ = try feed(&e, "\x0e");
    try expectMarked("abcdef\nx\n\nabcdef|\nxy", &e);
    _ = try feed(&e, "\x10\x10");
    try expectMarked("abcdef\nx|\n\nabcdef\nxy", &e);
    _ = try feed(&e, "\x10");
    try expectMarked("abcdef|\nx\n\nabcdef\nxy", &e);
    // 3 行の欄では、1画面は2行である。
    _ = try drawAndDiscard(&e, 3, 20);
    _ = try feed(&e, "\x16");
    try expectMarked("abcdef\nx\n|\nabcdef\nxy", &e);
    _ = try feed(&e, "\x16");
    try expectMarked("abcdef\nx\n\nabcdef\nxy|", &e);
    _ = try feed(&e, "\x1bv\x1bv");
    try expectMarked("abcdef|\nx\n\nabcdef\nxy", &e);
}

test "a key after Ctrl-X ends the run of kills and the goal column" {
    var e = try fromMarked("ab|cd\nef");
    defer e.deinit();
    _ = try feed(&e, "\x0b\x18x\x0b");
    try testing.expectEqual(@as(usize, 2), e.kill.len());
    var g = try fromMarked("abcdef|\nx\nabcdef");
    defer g.deinit();
    _ = try feed(&g, "\x0e\x18x\x0e");
    try expectMarked("abcdef\nx\na|bcdef", &g);
}

test "deleting, transposing, undoing and pasting end the run of kills" {
    const cases = [_]struct { start: []const u8, keys: []const u8 }{
        .{ .start = "a|bc\nd", .keys = "\x0b\x04\x0b" },
        .{ .start = "ab|cd\nxyz", .keys = "\x0b\x14\x0b" },
        .{ .start = "ab|cd\nef", .keys = "\x0b\x1f\x0b" },
        .{ .start = "ab|cd\nef", .keys = "\x0b\x1b[200~X\x1b[201~\x0b" },
    };
    for (cases) |c| {
        var e = try fromMarked(c.start);
        defer e.deinit();
        _ = try feed(&e, c.keys);
        try testing.expectEqual(@as(usize, 2), e.kill.len());
    }
}

test "a move between two runs of typing makes two undo records, and Tab is part of a run" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "a\tb");
    try testing.expectEqual(@as(usize, 1), e.undo.len());
    _ = try feed(&e, "\x02\x06c");
    try testing.expectEqual(@as(usize, 2), e.undo.len());
    _ = try feed(&e, "\x1f");
    try expectMarked("a\tb|", &e);
}

test "Home, End, Ctrl-E, the arrows, Ctrl-F and the word keys move as in the line editor" {
    var e = try fromMarked("foo bar|\nbaz");
    defer e.deinit();
    _ = try feed(&e, "\x1b[H");
    try expectMarked("|foo bar\nbaz", &e);
    _ = try feed(&e, "\x1b[F");
    try expectMarked("foo bar|\nbaz", &e);
    _ = try feed(&e, "\x01\x05"); // 最後の行でない行の行末
    try expectMarked("foo bar|\nbaz", &e);
    _ = try feed(&e, "\x1bb");
    try expectMarked("foo |bar\nbaz", &e);
    _ = try feed(&e, "\x1bb");
    try expectMarked("|foo bar\nbaz", &e);
    _ = try feed(&e, "\x1bf");
    try expectMarked("foo| bar\nbaz", &e);
    _ = try feed(&e, "\x1b[C\x06");
    try expectMarked("foo b|ar\nbaz", &e);
    _ = try feed(&e, "\x1b[D\x1b[D");
    try expectMarked("foo| bar\nbaz", &e);
    _ = try feed(&e, "\x1bd");
    try expectMarked("foo|\nbaz", &e);
    var t = try fromMarked("ab|c");
    defer t.deinit();
    _ = try feed(&t, "\x14");
    try expectMarked("acb|", &t);
}

test "a one-line move inside the pane does not scroll it" {
    var e = try fromMarked("|" ++ ten_lines);
    defer e.deinit();
    _ = try drawAndDiscard(&e, 4, 20);
    _ = try feed(&e, "\x0e");
    try testing.expectEqual(@as(usize, 0), e.scroll.top);
}

test "Alt-Y counts the change in size, and Ctrl-Y after it yanks the item it turned to" {
    var e = try fromMarked("|");
    defer e.deinit();
    e.limit = 7;
    _ = try feed(&e, "abcd\x15ab\x15xyz\x19");
    try expectMarked("xyzab|", &e);
    // `abcd` に回すと 7 バイトで、上限に入る(項目の大きさの 4 だけを足すと 9 になり、断ってしまう)。
    _ = try feed(&e, "\x1by");
    try expectMarked("xyzabcd|", &e);
    e.limit = max_bytes;
    _ = try feed(&e, "\x19");
    try expectMarked("xyzabcdabcd|", &e);
}

test "ESC Ctrl-_ undoes" {
    var e = try fromMarked("|");
    defer e.deinit();
    _ = try feed(&e, "ab\x1b\x1f");
    try expectMarked("|", &e);
}

test "the modified mark follows the text: set by an edit, cleared by markSaved and by undoing back" {
    var e = try fromMarked("|(a)");
    defer e.deinit();
    try testing.expect(!e.isModified()); // 読み込んだ直後
    _ = try feed(&e, "x");
    try testing.expect(e.isModified());
    _ = try feed(&e, "\x1f"); // 取り消しで、読み込んだ版に戻る
    try testing.expect(!e.isModified());
    // 移動だけでは変わらない。
    _ = try feed(&e, "\x05\x01");
    try testing.expect(!e.isModified());
    // 切り取りと貼り付けで同じテキストに戻れば、変更は無い。
    _ = try feed(&e, "\x0b\x19");
    try testing.expect(!e.isModified());
    _ = try feed(&e, "\x1b[200~;\x1b[201~");
    try testing.expect(e.isModified());
    try e.markSaved();
    try testing.expect(!e.isModified());
    _ = try feed(&e, "\x1f"); // 保存したあとの取り消しは、保存した版からの変更である
    try testing.expect(e.isModified());
    try e.setText("new");
    try testing.expect(!e.isModified());
}

test "the modified mark compares the bytes, not only the length" {
    // 長さの同じ別のテキスト: 入れ替えと、1文字を消して別の1文字を打つ編集。
    var e = try fromMarked("ab|");
    defer e.deinit();
    _ = try feed(&e, "\x14");
    try expectMarked("ba|", &e);
    try testing.expect(e.isModified());
    var f = try fromMarked("ab|");
    defer f.deinit();
    _ = try feed(&f, "\x7fc");
    try expectMarked("ac|", &f);
    try testing.expect(f.isModified());
}

test "a markSaved that fails to allocate keeps the earlier saved text" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var e: Editor = .init(failing.allocator());
    defer e.deinit();
    try e.setText("ab");
    // 保存した版の容量(確保のときに多めに取られる)を超える長さにする。
    const long: [200]u8 = @splat('x');
    _ = try feed(&e, "\x1b>\x1b[200~" ++ long ++ "\x1b[201~");
    // 新しい確保と、その場での拡張の両方を失敗させる。
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, e.markSaved());
    // 保存した版は "ab" のままなので、取り消しで戻せば変更は無い。
    try testing.expect(e.isModified());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try feed(&e, "\x1f");
    try testing.expect(!e.isModified());
}

test "a setText that fails keeps the saved text and the mark" {
    var e = try fromMarked("|ab");
    defer e.deinit();
    _ = try feed(&e, "x");
    try testing.expectError(error.CarriageReturn, e.setText("a\rb"));
    try testing.expect(e.isModified());
    _ = try feed(&e, "\x1f");
    try testing.expect(!e.isModified());
}

/// 問い合わせの見出しと打った文字を、1つの文字列にして比べる。問い合わせが無ければ空。
fn expectPrompt(expected: []const u8, e: *const Editor) !void {
    const p = e.promptView() orelse return testing.expectEqualStrings(expected, "");
    const got = try std.mem.concat(testing.allocator, u8, &.{ p.label, p.query });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "Ctrl-S searches forward as the query grows, and Ctrl-S again finds the next match" {
    var e = try fromMarked("|(define x 1)\n(display x)\n(define y x)");
    defer e.deinit();
    try testing.expectEqual(Action.redraw, try feed(&e, "\x13"));
    try expectPrompt("I-search: ", &e);
    _ = try feed(&e, "d");
    try expectMarked("(|define x 1)\n(display x)\n(define y x)", &e);
    // 問い合わせが伸びても、いまの一致が続けば動かない。
    _ = try feed(&e, "e");
    try expectMarked("(|define x 1)\n(display x)\n(define y x)", &e);
    try expectPrompt("I-search: de", &e);
    _ = try feed(&e, "\x13");
    try expectMarked("(define x 1)\n(display x)\n(|define y x)", &e);
    // 次の一致が無ければ、動かずに失敗を示す。回り込まない。
    _ = try feed(&e, "\x13");
    try expectMarked("(define x 1)\n(display x)\n(|define y x)", &e);
    try expectPrompt("Failing I-search: de", &e);
    // Enter で、その位置で終える。
    _ = try feed(&e, "\r");
    try expectMarked("(define x 1)\n(display x)\n(|define y x)", &e);
    try expectPrompt("", &e);
}

test "a query that grows past the current match moves on, and fails when nothing has it" {
    var e = try fromMarked("|ab ac ab");
    defer e.deinit();
    _ = try feed(&e, "\x13a");
    try expectMarked("|ab ac ab", &e);
    _ = try feed(&e, "c");
    try expectMarked("ab |ac ab", &e);
    _ = try feed(&e, "x");
    try expectMarked("ab |ac ab", &e);
    try expectPrompt("Failing I-search: acx", &e);
    // Backspace は1文字縮め、始めた位置から探し直す。
    _ = try feed(&e, "\x7f");
    try expectMarked("ab |ac ab", &e);
    try expectPrompt("I-search: ac", &e);
    _ = try feed(&e, "\x7f");
    try expectMarked("|ab ac ab", &e);
    // 空になれば、始めた位置に戻る。
    _ = try feed(&e, "\x7f\x7f");
    try expectMarked("|ab ac ab", &e);
    try expectPrompt("I-search: ", &e);
}

test "Ctrl-R searches backward from the cursor, and Ctrl-S and Ctrl-R turn the direction" {
    var e = try fromMarked("ab ab ab|");
    defer e.deinit();
    _ = try feed(&e, "\x12a");
    try expectMarked("ab ab |ab", &e);
    try expectPrompt("I-search backward: a", &e);
    _ = try feed(&e, "b\x12");
    try expectMarked("ab |ab ab", &e);
    _ = try feed(&e, "\x12");
    try expectMarked("|ab ab ab", &e);
    _ = try feed(&e, "\x12");
    try expectMarked("|ab ab ab", &e);
    try expectPrompt("Failing I-search backward: ab", &e);
    _ = try feed(&e, "\x13");
    try expectMarked("ab |ab ab", &e);
    try expectPrompt("I-search: ab", &e);
}

test "Ctrl-G and Ctrl-C leave the search and go back to where it began, with the scroll" {
    for ([_][]const u8{ "\x07", "\x03" }) |cancel| {
        var e = try fromMarked("|" ++ ten_lines);
        defer e.deinit();
        _ = try drawAndDiscard(&e, 3, 20);
        _ = try feed(&e, "\x139");
        try testing.expectEqual(@as(usize, 18), e.buf.cursor);
        _ = try drawAndDiscard(&e, 3, 20);
        try testing.expectEqual(@as(usize, 7), e.scroll.top);
        try testing.expectEqual(Action.redraw, try feed(&e, cancel));
        try testing.expectEqual(@as(usize, 0), e.buf.cursor);
        try testing.expectEqual(@as(usize, 0), e.scroll.top);
        try expectPrompt("", &e);
    }
}

test "another key ends the search at the match and acts as itself" {
    var e = try fromMarked("|abc abc");
    defer e.deinit();
    _ = try feed(&e, "\x13bc\x13");
    try expectMarked("abc a|bc", &e);
    // Ctrl-F は、検索を終えてから、1文字進む。
    _ = try feed(&e, "\x06");
    try expectMarked("abc ab|c", &e);
    try expectPrompt("", &e);
    // 貼り付けも、検索を終えてから貼り付けとして入る。
    _ = try feed(&e, "\x01\x13a\x1b[200~X\x1b[201~");
    try expectMarked("X|abc abc", &e);
    try expectPrompt("", &e);
}

test "the search finds a match made of multibyte characters, and Backspace removes a whole character" {
    var e = try fromMarked("|xあいx");
    defer e.deinit();
    _ = try feed(&e, "\x13い");
    try expectMarked("xあ|いx", &e);
    _ = try feed(&e, "\x7f");
    try expectPrompt("I-search: ", &e);
    try expectMarked("|xあいx", &e);
}

test "Alt-G goes to the start of the line whose number is typed" {
    var e = try fromMarked("|" ++ ten_lines);
    defer e.deinit();
    try testing.expectEqual(Action.redraw, try feed(&e, "\x1bg"));
    try expectPrompt("Goto line: ", &e);
    _ = try feed(&e, "7");
    try expectPrompt("Goto line: 7", &e);
    // 入力の間は、カーソルは動かない。
    try testing.expectEqual(@as(usize, 0), e.buf.cursor);
    _ = try feed(&e, "\r");
    try testing.expectEqual(@as(usize, 12), e.buf.cursor); // 7 行目(番号 6)の先頭
    try expectPrompt("", &e);
}

test "a line number out of range goes to the first or the last line, and an empty one does not move" {
    const cases = [_]struct { keys: []const u8, cursor: usize }{
        .{ .keys = "\x1bg11\r", .cursor = 18 }, // 10 行しかない
        .{ .keys = "\x1bg999999999\r", .cursor = 18 },
        .{ .keys = "\x1bg0\r", .cursor = 0 },
        .{ .keys = "\x1bg\r", .cursor = 4 },
        .{ .keys = "\x1bg10\r", .cursor = 18 },
        .{ .keys = "\x1bg1\r", .cursor = 0 },
    };
    for (cases) |c| {
        var e = try fromMarked("0\n1\n|2\n3\n4\n5\n6\n7\n8\n9");
        defer e.deinit();
        _ = try feed(&e, c.keys);
        try testing.expectEqual(c.cursor, e.buf.cursor);
        try expectPrompt("", &e);
    }
}

test "the go-to-line prompt takes only digits, up to its limit, and Ctrl-G leaves it without moving" {
    var e = try fromMarked("ab\n|cd");
    defer e.deinit();
    _ = try feed(&e, "\x1bg1x\x02\x1b[A2");
    try expectPrompt("Goto line: 12", &e);
    _ = try feed(&e, "\x7f");
    try expectPrompt("Goto line: 1", &e);
    _ = try feed(&e, "\x7f\x7f");
    try expectPrompt("Goto line: ", &e);
    _ = try feed(&e, "1234567890");
    try expectPrompt("Goto line: 123456789", &e);
    _ = try feed(&e, "\x07");
    try expectMarked("ab\n|cd", &e);
    try expectPrompt("", &e);
    try testing.expectEqualStrings("ab\ncd", e.text());
}

test "a key that ends a prompt asks for a redraw even when it does nothing itself, so the old prompt is not left" {
    // 割り当ての無いキー(PageUp、Ctrl-Q、Alt-x)と、Ctrl-X の前置き。
    for ([_][]const u8{ "\x1b[5~", "\x11", "\x1bx", "\x18" }) |k| {
        var e = try fromMarked("|abc");
        defer e.deinit();
        _ = try feed(&e, "\x13b");
        try testing.expectEqual(Action.redraw, try feed(&e, k));
        try expectPrompt("", &e);
        try expectMarked("a|bc", &e);
    }
    // 行への移動の間の貼り付けは、問い合わせを閉じてから、貼り付けとして入る。
    var g = try fromMarked("|ab");
    defer g.deinit();
    _ = try feed(&g, "\x1bg");
    try testing.expectEqual(Action.none, try feed(&g, "\x1b[200~X"));
    try expectPrompt("", &g);
    try testing.expectEqual(Action.redraw, try feed(&g, "\x1b[201~"));
    try expectMarked("X|ab", &g);
}

test "a backward search does not take the match at the cursor where it begins" {
    var e = try fromMarked("あい|あい");
    defer e.deinit();
    _ = try feed(&e, "\x12あ");
    try expectMarked("|あいあい", &e);
    try expectPrompt("I-search backward: あ", &e);
    // 一致のあとで伸ばすときは、いまの一致を数える。
    _ = try feed(&e, "い");
    try expectMarked("|あいあい", &e);
    // Backspace で探し直すときも、始めた位置の一致は数えない。
    _ = try feed(&e, "\x7f");
    try expectMarked("|あいあい", &e);
    // 前方の検索は、始めた位置の一致を数える。
    var f = try fromMarked("あい|あい");
    defer f.deinit();
    _ = try feed(&f, "\x13あ");
    try expectMarked("あい|あい", &f);
}

test "shrinking a failed query to nothing brings back the plain label" {
    var e = try fromMarked("|abc");
    defer e.deinit();
    _ = try feed(&e, "\x13zz");
    try expectPrompt("Failing I-search: zz", &e);
    _ = try feed(&e, "\x7f\x7f");
    try expectPrompt("I-search: ", &e);
    var b = try fromMarked("abc|");
    defer b.deinit();
    _ = try feed(&b, "\x12zz\x7f\x7f");
    try expectPrompt("I-search backward: ", &b);
}

test "setText ends a prompt, and the text is never changed by one" {
    var e = try fromMarked("|abc");
    defer e.deinit();
    _ = try feed(&e, "\x13b");
    try e.setText("new");
    try expectPrompt("", &e);
    _ = try feed(&e, "x");
    try expectMarked("x|new", &e);
}
