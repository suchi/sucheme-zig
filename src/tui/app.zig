//! The TUI loop: reads an expression into the input pane, evaluates it through a `Session`, and shows what it wrote.
//!
//! 画面の骨格である(docs/plans/0032-phase10-tui-and-presentation-layers.md、スライス 10b)。評価は
//! `Session` だけを通し(ADR-0059 の決定1)、端末の制御は自前で作る(決定3)。
//!
//! 構成:
//! - 代替画面: `run` の全期間で入る(`term_os.AltScreen`)。生モードは、行を読む間だけ入る(これまでの
//!   REPL と同じ)ので、評価の間は端末が元の設定に戻り、評価中の `Ctrl-C` は、これまでどおり信号になって、
//!   評価だけを止める(`eval_interrupt`、ADR-0057)。
//! - 入力欄: 行編集(`LineReader.rich`)をそのまま使う。端末を `PaneTerminal` で包み、行の高さを入力欄の
//!   高さにして、読み始めと大きさの変化のたびに、画面全体を描き直す(`screen.draw`)。
//! - 履歴の欄: 評価の入力と、そこから出たもの(結果の値、プログラムの出力、標準エラーへの出力、誤りの説明)を、
//!   組にして `History` に溜める。出たものは、端末へは書かず、種別つきの書き手(`recorder.Sink`)が、書かれた
//!   順に受ける。次の読み始めに、全体を描き直す。
//! - スクロール: `PageUp` と `PageDown` で、履歴の欄を上下する(`PaneTerminal`)。式を確定すると、末尾へ戻る。
//! - 編集の欄(11d。`--tui <file>` のときだけ): 履歴の欄の上に、開いたファイルの編集の欄と状態の行を置く
//!   (`file_pane.zig`、`screen.split`)。行編集の読み取りの間に、`PaneTerminal` が、焦点のある欄へキーを
//!   振り分ける。`Ctrl-X o` で欄を移り、`Ctrl-X Ctrl-S` で保存する。保存していない変更があるときに終わろうと
//!   すると、1回は終わらずに案内を出す(`QuitGuard`)。
//! - 編集の欄の評価(11e): `Ctrl-X Ctrl-E`(カーソルの最上位の式)と `Ctrl-X Ctrl-B`(全体)は、要求を置いて、
//!   行の読み取りを入力の終わりとして終える。繰り返し(`readEvalLoop`)が、要求を見て、同じ `Session` で
//!   ファイルの中の位置から評価する(`Session.evalFrom`)。入力欄の書きかけの行は、次の読み始めに戻す。評価の
//!   たびに、開いたファイルの中の誤りの位置を覚え、`` Ctrl-X ` `` でそこへ移る。
//!
//! - 評価の間の描き直し(12a): 評価の区切りごとに `Session` が呼ぶ口(`Session.setPause`)で、前に描いてから
//!   `redraw_interval_ns` が過ぎていれば、それまでの出力を履歴に移して、画面を描き直す(`Redraw`)。
//!
//! - 評価中の入力(12b): 評価中のプログラムが標準の入力ポートから読むと、入力欄で1行を読み(プロンプト `< `)、
//!   確定した行をプログラムに渡して、履歴の欄にも残す(`ConsoleInput`)。
//!
//! - 環境の作り直し(12e): `Ctrl-X Ctrl-R`(編集の欄があるとき)は、`Session` を同じ選択で同じ場所に作り直して
//!   から、ファイルの全体を評価する(`Remake`)。
//!
//! この版の制約: 評価の間(読み取りの外)は、端末が元の設定(エコーあり)に戻るので、打鍵のエコーが画面に出うる
//! (次の描き直しで消える)。

const std = @import("std");
const sucheme = @import("sucheme");
const line_editor = @import("../line_editor/root.zig");
const screen = @import("screen.zig");
const names = @import("names.zig");
const history = @import("history.zig");
const recorder = @import("recorder.zig");
const caret = @import("caret.zig");
const form = @import("form.zig");
const file_pane = @import("file_pane.zig");
const editor_view = @import("editor_view.zig");
const editor_mod = @import("editor.zig");
const keys = @import("../line_editor/keys.zig");

const Session = sucheme.Session;
const Allocator = std.mem.Allocator;
const lr = line_editor.line_reader;
const term_os = lr.term_os;

/// The prompt for the first line of an expression, and for the lines that follow while it is open.
pub const prompt = screen.input_first;
pub const continuation_prompt = screen.input_rest;

/// The terminal wrapped for the input pane: the editor sees a terminal as high as the pane, and the whole
/// screen is drawn when reading starts and when the size changes.
///
/// 行編集は、描く位置を、カーソルの現在位置から数える。入力欄の先頭にカーソルを置くのは、画面を描く
/// 関数(`screen.draw`)で、ここでは、読み始め(`begin`)と、大きさの変化(`readByte` の `Resized`)の
/// あとに呼ぶ。大きさの変化を受けた読み手は、描画の状態を捨てて描き直す(`Editor.read`)。
///
/// 履歴のスクロール: `PageUp`(`ESC [ 5 ~`)と `PageDown`(`ESC [ 6 ~`)は、行編集に割り当てが無い(解読は
/// 不明な列として捨てる)ので、`readByte` の層でとらえる。とらえたら、`scroll` を動かして、画面を描き直し、
/// `Resized` で戻る。行編集は、`Resized` を受けて、描画の状態を捨てて描き直すので、入力欄が崩れない。
/// `ESC` で始まるほかの列は、そのまま行編集へ渡す。
pub const PaneTerminal = struct {
    inner: lr.Terminal,
    out: *std.Io.Writer,
    /// 保存の結果を、案内として足すので、書き換えられる形で持つ。
    history: *history.History,
    gpa: Allocator,
    /// 履歴の欄の下端が、末尾から何行上か。0 は末尾。
    scroll: usize = 0,
    /// 履歴の行に、種別の色を付けるか。
    color: bool = false,
    /// `ESC` のあとを先読みして、行編集へ返さなかったバイト。次の読み取りが、先にこれを返す。
    ahead: [4]u8 = undefined,
    ahead_len: usize = 0,
    ahead_pos: usize = 0,
    /// `ESC` で始まる列を照合している途中で、大きさの変化に中断されたとき、読んだ分(`ESC` から)とその長さ。
    /// 長さ 0 は、照合の途中でないこと。
    partial: [4]u8 = .{ 0, 0, 0, 0 },
    partial_len: usize = 0,
    /// 束縛名の欄(10d)。`query` が null なら、欄は無い。`editor` は、入力欄の語(絞り込みの元)を読むためだけに持つ。
    query: ?lr.Complete = null,
    editor: ?*const lr.Editor = null,
    /// 欄が絞り込んでいる語と、選択の状態。
    prefix: std.ArrayList(u8) = .empty,
    selection: Selection = .{},
    /// 選んだ名前を行編集へ渡す、括弧つき貼り付けの列と、次に渡す位置。
    inject: std.ArrayList(u8) = .empty,
    inject_pos: usize = 0,
    /// 編集の欄のファイル(11d)。null なら、編集の欄は無い(段階10の画面)。
    file: ?*file_pane.FilePane = null,
    /// 入力欄で `Ctrl-X` を受けて、続くキーを待っている。
    x_prefix: bool = false,
    /// 編集の欄へのキーの、解読の途中のバイト(`keys.decode` は、`max_csi_len` を超える前に決着する)。
    key_bytes: [keys.max_csi_len]u8 = undefined,
    key_len: usize = 0,
    /// 編集の欄のカーソルの、画面の上の位置(最後に描いたとき)。
    editor_cursor: editor_view.Cursor = .{ .row = 1, .col = 1 },
    /// 評価の要求(11e)を、読み取りの外の繰り返し(`readEvalLoop`)へ渡す置き場所。null なら、評価のキーを
    /// とらえない。要求を置いたら、行の読み取りを入力の終わりとして終わらせる。
    request: ?*?EvalRequest = null,
    /// 評価の要求で読み取りを終わらせたときの、入力欄の書きかけの行。次の読み始めに、貼り付けとして戻す。
    restore: std.ArrayList(u8) = .empty,
    /// 評価の途中の描き直し(`Redraw`)の間だけ真。名前の欄を問い合わせずに描く。
    evaluating: bool = false,
    /// プログラムの読み取り(`ConsoleInput`)の間だけ真。`Ctrl-X o` と `` Ctrl-X ` `` で編集の欄へ移らない。
    reading: bool = false,

    const Selection = struct {
        /// 選択モード(Ctrl-O で入り、出る)。
        focused: bool = false,
        selected: usize = 0,
    };

    pub fn deinit(self: *PaneTerminal) void {
        self.prefix.deinit(self.gpa);
        self.inject.deinit(self.gpa);
        self.restore.deinit(self.gpa);
    }

    /// Asks the loop to evaluate the editor pane, and keeps the line being typed in the input pane to give it back.
    /// 返す値は、読み取りに返す入力の終わり(null)である。行編集は、それを受けて、読み取りを終える。
    fn requestEval(self: *PaneTerminal, what: EvalRequest) ?u8 {
        const slot = self.request orelse return null;
        slot.* = what;
        self.restore.clearRetainingCapacity();
        if (self.editor) |e| self.restore.appendSlice(self.gpa, e.buf.text()) catch self.restore.clearRetainingCapacity();
        self.key_len = 0;
        return null;
    }

    /// Moves the cursor of the editor pane to the place of the last error in its file, and gives it the keys.
    /// 位置が無ければ、履歴の欄に案内を出す。
    fn jumpToError(self: *PaneTerminal) void {
        const f = self.file orelse return;
        const place = f.error_place orelse {
            self.scroll = 0;
            showMessage(self.gpa, self.history, .note, "no error to go to in {s}", .{f.path}) catch {};
            return;
        };
        f.editor.setCursor(file_pane.posOf(f.editor.text(), place));
        f.focused = true;
        self.selection.focused = false;
        self.key_len = 0;
    }

    pub fn terminal(self: *PaneTerminal) lr.Terminal {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: lr.Terminal.VTable = .{
        .begin = beginFn,
        .finish = finishFn,
        .readByte = readByteFn,
        .columns = columnsFn,
        .rows = rowsFn,
    };

    /// Where the panes are on the screen.
    const Panes = struct {
        /// 履歴の欄、区切り線、入力欄(編集の欄の下に置くときは、`screen.split` が縮めたもの)。
        lay: screen.Layout,
        /// 編集の欄と状態の行。null なら、編集の欄を描かない。
        editor: ?screen.EditorArea,
        /// 画面が低く、焦点のある編集の欄だけを描いている(`screen.editorOnly`)。履歴の欄と入力欄は見えない。
        alone: bool,
    };

    /// The panes for the size the terminal has now. 高さが分からないときは、24 行とみなす。
    ///
    /// 編集の欄は、`screen.split` が置ける画面では、履歴の欄の上に置く。置けない低い画面では、焦点のある欄
    /// だけを描く。焦点が編集の欄にあれば、編集の欄だけで画面を使い、入力欄にあれば、段階10の画面のままにする。
    fn panes(self: *const PaneTerminal) Panes {
        const base = screen.layout(self.inner.rows() orelse 24, self.inner.columns());
        const f = self.file orelse return .{ .lay = self.fitNames(base), .editor = null, .alone = false };
        const s = screen.split(base);
        if (s.editor) |area| return .{ .lay = self.fitNames(s.lay), .editor = area, .alone = false };
        if (f.focused) return .{ .lay = base, .editor = screen.editorOnly(base.rows), .alone = true };
        return .{ .lay = self.fitNames(base), .editor = null, .alone = false };
    }

    fn fitNames(self: *const PaneTerminal, lay: screen.Layout) screen.Layout {
        return if (self.query == null) lay else names.fit(lay);
    }

    fn currentLayout(self: *const PaneTerminal) screen.Layout {
        return self.panes().lay;
    }

    /// Whether the keys go to the editor pane.
    fn editorFocused(self: *const PaneTerminal) bool {
        const f = self.file orelse return false;
        return f.focused;
    }

    /// Draws the whole screen. 書き込みの失敗は、描けなかっただけなので、読み取りの側では扱わない
    /// (出力が閉じていれば、次の描画か、読み手の描画が、同じ失敗を報告する)。
    ///
    /// カーソルは、入力欄の先頭に置く(行編集が、そこから描く)。編集の欄だけを描くときは、最下行(状態の行)の
    /// 先頭に置く。行編集が読み始めに1行を描いても、編集の欄の本文は消えず、状態の行は、編集の欄のキーを読む
    /// 前に描き直す(`readForEditor`)。
    fn repaint(self: *PaneTerminal) void {
        const p = self.panes();
        if (p.alone) {
            self.out.writeAll("\x1b[r") catch return;
            self.drawFile(p.editor.?);
            self.out.print("\x1b[{d};1H", .{p.lay.rows}) catch return;
            self.out.flush() catch return;
            return;
        }
        const lay = p.lay;
        // 履歴が許す範囲に詰められた位置を、覚え直す(末尾より下、先頭より上へは行かない)。
        self.scroll = screen.draw(self.out, self.gpa, lay, self.history, .{ .scroll = self.scroll, .color = self.color }) catch return;
        // 束縛名の欄と編集の欄は、画面の描画のあとに書き、カーソルを入力欄の先頭へ戻す。
        // Why: 評価の途中(`Redraw`)は、名前の欄を描かない。一覧は `Session` への問い合わせで作るが、評価の途中の
        // 口から `Session` に問い合わせない(ADR-0063 の決定2)。欄の場所は空になり、評価のあとの描画で戻る。
        const geo = if (self.evaluating) null else names.geometry(lay);
        if (geo) |g| self.drawNames(g) catch return;
        if (p.editor) |area| self.drawFile(area);
        if (geo != null or p.editor != null) self.out.print("\x1b[{d};1H", .{lay.input_top}) catch return;
        self.out.flush() catch return;
    }

    /// Draws the editor pane and its status row in `area`, and remembers where its cursor is.
    fn drawFile(self: *PaneTerminal, area: screen.EditorArea) void {
        const f = self.file orelse return;
        self.editor_cursor = f.draw(self.out, area, self.inner.columns()) catch return;
    }

    /// Puts the cursor where the editor pane has it.
    fn placeCursor(self: *PaneTerminal) void {
        self.out.print("\x1b[{d};{d}H", .{ self.editor_cursor.row, self.editor_cursor.col }) catch return;
        self.out.flush() catch return;
    }

    /// Draws the editor pane again after a key changed it, and puts the cursor in it.
    fn redrawFile(self: *PaneTerminal) void {
        const area = self.panes().editor orelse return;
        self.drawFile(area);
        self.placeCursor();
    }

    /// Moves the keys to the editor pane. 名前の欄の選択モードは出る。
    fn focusEditor(self: *PaneTerminal) void {
        const f = self.file orelse return;
        f.focused = true;
        self.selection.focused = false;
        self.key_len = 0;
        self.repaint();
    }

    /// Saves the file of the editor pane, and adds what happened to the history as an entry of its own.
    /// 案内が見えるよう、履歴の欄を末尾へ戻す。履歴に足せないとき(メモリが足りない)は、案内を出さない。
    fn saveFile(self: *PaneTerminal) void {
        const f = self.file orelse return;
        self.scroll = 0;
        f.save() catch |e| {
            showMessage(self.gpa, self.history, .err, "cannot save {s}: {s}", .{ f.path, file_pane.describeSaveError(e) }) catch {};
            // 低い画面では履歴の欄が見えないので、状態の行にも短く出す(12f、計画書 0034 の T6)。
            var buf: [file_pane.notice_bytes]u8 = undefined;
            f.setNotice(std.fmt.bufPrint(&buf, "cannot save: {s}", .{file_pane.describeSaveError(e)}) catch "cannot save");
            return;
        };
        showMessage(self.gpa, self.history, .note, "saved {s}", .{f.path}) catch {};
        f.setNotice("saved");
    }

    /// Reads keys for the editor pane until the editor in the input pane has to draw again or the input ends.
    /// 行編集へは、バイトを返さない。返すのは、入力欄を描き直させる `Resized`(焦点が入力欄へ戻ったとき、
    /// 画面の全体を描いたとき)と、入力の終わり(null)だけである。
    fn readForEditor(self: *PaneTerminal) lr.ReadByteError!?u8 {
        const f = self.file.?;
        // 行編集が入力欄を描いたあとなので、カーソルを編集の欄へ戻す。編集の欄だけを描くときは、行編集が
        // 最下行に描いたものを、描き直して消す。
        if (self.panes().alone) self.redrawFile() else self.placeCursor();
        while (true) {
            while (self.key_len > 0) {
                // 貼り付けの本文が `ESC O` で終わるときの扱いは、行編集と同じである(`line_reader.zig` の `read`)。
                if (f.editor.pasting and self.key_len >= 3 and self.key_bytes[0] == 0x1B and self.key_bytes[1] == 'O' and self.key_bytes[2] == 0x1B) {
                    self.dropKeyBytes(2);
                    continue;
                }
                switch (keys.decode(self.key_bytes[0..self.key_len])) {
                    .need_more => break,
                    .invalid => |k| self.dropKeyBytes(k),
                    .key => |d| {
                        self.dropKeyBytes(d.consumed);
                        // 状態の行の案内(保存の結果など)は、次のキーで消す。ただし、終わる前の案内は、案内が
                        // 示すキー(`Ctrl-X o` で入力欄へ移る)の間は残す。
                        const quit = f.quit_notice;
                        f.clearNotice();
                        // メモリが足りないときは、そのキーを捨てる(編集の部品は、何も変えていない)。
                        switch (f.editor.handleKey(d.key) catch editor_mod.Action.none) {
                            .none => if (quit and f.editor.prefix) f.setQuitNotice(),
                            .redraw => self.redrawFile(),
                            .other_pane => {
                                if (quit) f.setQuitNotice();
                                f.focused = false;
                                self.key_len = 0;
                                self.repaint();
                                return error.Resized;
                            },
                            .save => {
                                self.saveFile();
                                self.repaint();
                                if (!self.panes().alone) return error.Resized;
                                self.placeCursor();
                            },
                            .eval_form => if (self.request != null) return self.requestEval(.form),
                            .eval_file => if (self.request != null) return self.requestEval(.file),
                            .eval_fresh => if (self.request != null) return self.requestEval(.fresh),
                            .jump_to_error => {
                                self.jumpToError();
                                self.repaint();
                                if (!self.panes().alone) return error.Resized;
                                self.placeCursor();
                            },
                        }
                    },
                }
            }
            const b = (self.inner.readByte() catch |e| switch (e) {
                error.Resized => {
                    self.repaint();
                    // 入力欄が見えるときは、行編集に描き直させる。そのあとの読み取りで、カーソルを戻す。
                    if (!self.panes().alone) return error.Resized;
                    self.placeCursor();
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
            }) orelse return null;
            self.key_bytes[self.key_len] = b;
            self.key_len += 1;
        }
    }

    fn dropKeyBytes(self: *PaneTerminal, n: usize) void {
        std.mem.copyForwards(u8, self.key_bytes[0 .. self.key_len - n], self.key_bytes[n..self.key_len]);
        self.key_len -= n;
    }

    /// Writes the names pane for the word it is narrowed by now. 欄は、評価のたびに変わる名前を問い合わせ、
    /// 描いたら捨てる。問い合わせに失敗したら、空の一覧を描く。
    fn drawNames(self: *PaneTerminal, geo: names.Geometry) std.Io.Writer.Error!void {
        const query = self.query orelse return;
        const list = names.collect(self.gpa, query, self.prefix.items) catch &.{};
        defer if (list.len > 0) self.gpa.free(list);
        try names.draw(self.out, geo, .{
            .prefix = self.prefix.items,
            .names = list,
            .selected = self.selection.selected,
            .focused = self.selection.focused,
            .color = self.color,
        });
    }

    /// Redraws only the names pane, and puts the cursor back where the editor left it (`ESC 7` and `ESC 8`).
    fn repaintNames(self: *PaneTerminal) void {
        const geo = names.geometry(self.currentLayout()) orelse return;
        self.out.writeAll("\x1b7") catch return;
        self.drawNames(geo) catch return;
        self.out.writeAll("\x1b8") catch return;
        self.out.flush() catch return;
    }

    /// The word the names are narrowed by: the one before the cursor in the editor's line, as `Tab` completes it.
    fn typedWord(self: *const PaneTerminal) []const u8 {
        const e = self.editor orelse return "";
        return names.wordPrefix(e.buf.text(), e.buf.cursor);
    }

    /// Redraws the names pane when the word it is narrowed by has changed since it was drawn.
    fn refreshNames(self: *PaneTerminal) void {
        if (self.query == null) return;
        // 選択モードの間に逆引きの検索が始まったら、モードを出る。検索の間のキーは、行編集のものである。
        // 検索が終わっても、モードは戻らない(Ctrl-O で入り直す)。
        if (self.selection.focused and self.searching()) {
            self.selection.focused = false;
            self.repaintNames();
        }
        const word = self.typedWord();
        if (std.mem.eql(u8, word, self.prefix.items)) return;
        self.prefix.clearRetainingCapacity();
        self.prefix.appendSlice(self.gpa, word) catch return;
        self.selection.selected = 0;
        self.repaintNames();
    }

    /// Whether the editor is in a reverse search, whose keys are the editor's.
    fn searching(self: *const PaneTerminal) bool {
        const e = self.editor orelse return false;
        return e.search != null;
    }

    /// Whether the editor is between the marks of a bracketed paste, whose bytes are text and not keys.
    fn pasting(self: *const PaneTerminal) bool {
        const e = self.editor orelse return false;
        return e.pasting;
    }

    /// Whether the names pane is on the screen at its size now.
    fn namesShown(self: *const PaneTerminal) bool {
        return self.query != null and names.geometry(self.currentLayout()) != null;
    }

    /// Takes a key of the names pane out of the input: Ctrl-O enters and leaves the selection mode, and in it
    /// the keys choose a name. Returns whether the key was taken; the others reach the editor.
    fn nameKey(self: *PaneTerminal, b: u8) bool {
        // 括弧つき貼り付けの本文は、文字であってキーではない(11d のレビューで、`Ctrl-X` と同じ形の穴として指摘)。
        if (!self.namesShown() or self.pasting()) return false;
        if (!self.selection.focused) {
            // 逆引きの検索の間は、行編集のキーが先である。
            const e = self.editor orelse return false;
            if (b != 0x0F or e.search != null) return false;
            self.selection.focused = true;
            self.repaintNames();
            return true;
        }
        switch (b) {
            0x0E => self.moveSelection(true),
            0x10 => self.moveSelection(false),
            0x0D, 0x0A, 0x09 => self.insertSelected(),
            0x0F, 0x07 => {
                self.selection.focused = false;
                self.repaintNames();
            },
            else => return false,
        }
        return true;
    }

    fn moveSelection(self: *PaneTerminal, down: bool) void {
        const query = self.query orelse return;
        const list = names.collect(self.gpa, query, self.prefix.items) catch return;
        defer self.gpa.free(list);
        self.selection.selected = names.moved(self.selection.selected, list.len, down);
        self.repaintNames();
    }

    /// Leaves the selection mode, and queues the rest of the chosen name for the editor: the part after the word
    /// already typed, as a bracketed paste, so that the editor draws once and takes it back in one step.
    fn insertSelected(self: *PaneTerminal) void {
        self.selection.focused = false;
        defer self.repaintNames();
        const query = self.query orelse return;
        const e = self.editor orelse return;
        if (e.search != null) return;
        const list = names.collect(self.gpa, query, self.prefix.items) catch return;
        defer self.gpa.free(list);
        if (list.len == 0) return;
        const name = list[@min(self.selection.selected, list.len - 1)];
        const rest = name[self.prefix.items.len..];
        if (rest.len == 0) return;
        self.queueInject(rest) catch {
            // 途中までの列を残すと、行編集が貼り付けの途中のまま止まる。
            self.inject.clearRetainingCapacity();
        };
    }

    fn queueInject(self: *PaneTerminal, text: []const u8) Allocator.Error!void {
        self.inject.clearRetainingCapacity();
        self.inject_pos = 0;
        try self.inject.appendSlice(self.gpa, "\x1b[200~");
        try self.inject.appendSlice(self.gpa, text);
        try self.inject.appendSlice(self.gpa, "\x1b[201~");
    }

    /// Moves the history pane by a page: `up` toward older rows, else toward the end.
    ///
    /// 1回に動かすのは、履歴の欄の高さより1行少ない行数(前の画面の最後の行が、次の画面に残る)。
    fn page(self: *PaneTerminal, up: bool) void {
        const rows = @max(1, self.currentLayout().output_rows -| 1);
        self.scroll = if (up) self.scroll +| rows else self.scroll -| rows;
        self.repaint();
    }

    /// Keeps `bytes` to be given back by the next reads, before anything new is read.
    fn putBack(self: *PaneTerminal, bytes: []const u8) void {
        @memcpy(self.ahead[0..bytes.len], bytes);
        self.ahead_len = bytes.len;
        self.ahead_pos = 0;
    }

    /// Reads a byte from the terminal; a change of size redraws the screen and is reported to the reader.
    fn readInner(self: *PaneTerminal) lr.ReadByteError!?u8 {
        return self.inner.readByte() catch |e| switch (e) {
            error.Resized => {
                self.repaint();
                return error.Resized;
            },
            error.ReadFailed => return error.ReadFailed,
        };
    }

    fn beginFn(ctx: *anyopaque) error{Unavailable}!void {
        const self: *PaneTerminal = @ptrCast(@alignCast(ctx));
        // 先に端末を生モードにして、大きさを覚えさせる。そのあとで描く。描いている間に大きさが変わっても、
        // 覚えた大きさと違うので、読み取りが `Resized` で気づく。
        try self.inner.begin();
        // 欄の状態は、1行ごとに初めから。行編集の本文は、読み始めのあとで空になるので、語も空から始める。
        self.selection = .{};
        self.prefix.clearRetainingCapacity();
        self.inject.clearRetainingCapacity();
        self.inject_pos = 0;
        self.x_prefix = false;
        // 評価の要求で終えた読み取りの、書きかけの行を戻す。焦点が編集の欄にあっても、貼り付けの列は、先に
        // 行編集へ渡る(`readByteFn`)。
        if (self.restore.items.len > 0) {
            self.queueInject(self.restore.items) catch self.inject.clearRetainingCapacity();
            self.restore.clearRetainingCapacity();
        }
        self.repaint();
    }

    fn finishFn(ctx: *anyopaque) void {
        const self: *PaneTerminal = @ptrCast(@alignCast(ctx));
        self.inner.finish();
    }

    fn readByteFn(ctx: *anyopaque) lr.ReadByteError!?u8 {
        const self: *PaneTerminal = @ptrCast(@alignCast(ctx));
        while (true) {
            // 選んだ名前の列は、先に行編集へ渡す。渡している間は、欄を描き直さない。
            if (self.inject_pos < self.inject.items.len) {
                const b = self.inject.items[self.inject_pos];
                self.inject_pos += 1;
                return b;
            }
            if (self.ahead_pos < self.ahead_len) {
                const b = self.ahead[self.ahead_pos];
                self.ahead_pos += 1;
                return b;
            }
            if (self.editorFocused()) return self.readForEditor();
            // `ESC` のあとが、欄の外では `[ 5 ~` か `[ 6 ~`(ページの移動)、選択モードでは `[ A`、`[ B`、`O A`、`O B`
            // (選択の移動)なら、キーを受ける。違う時点で、読んだ分を戻して、`ESC` を返す。
            // 行編集も、未完の列のあとの1バイトを待つので、ここで待っても、打鍵の扱いは変わらない。
            // 列の途中で大きさの変化に中断されたときは、読んだ分を `partial` に覚え、次の読み取りが続きを照合する。
            var seq: [4]u8 = self.partial;
            var n: usize = self.partial_len;
            self.partial_len = 0;
            if (n == 0) {
                // 行編集が1つのキーを処理し終えて、次を待つ時点で、語が変わっていれば欄を描き直す。
                self.refreshNames();
                const first = (try self.readInner()) orelse return null;
                // `Ctrl-X` の前置き(編集の欄があるときだけ)。`o` で編集の欄へ、`Ctrl-S` で保存。ほかのキーは
                // 捨てる。ただし `ESC` は、列の始まりなので、捨てずに扱う(捨てると、続く列が文字として入る)。
                if (self.x_prefix) {
                    self.x_prefix = false;
                    switch (first) {
                        // プログラムの読み取りの間は、キーを入力欄に留める(ADR-0064 の決定4)。
                        'o' => {
                            if (self.reading) continue;
                            self.focusEditor();
                            // 編集の欄だけを描く画面では、入力欄が見えないので、行編集に描き直させない。
                            if (self.panes().alone) continue;
                            return error.Resized;
                        },
                        0x13 => {
                            self.saveFile();
                            self.repaint();
                            return error.Resized;
                        },
                        0x05 => if (self.request != null) return self.requestEval(.form) else continue,
                        0x02 => if (self.request != null) return self.requestEval(.file) else continue,
                        0x12 => if (self.request != null) return self.requestEval(.fresh) else continue,
                        '`' => {
                            if (self.reading) continue;
                            self.jumpToError();
                            self.repaint();
                            if (self.panes().alone) continue;
                            return error.Resized;
                        },
                        0x1B => {},
                        else => continue,
                    }
                } else if (first == 0x18 and self.file != null and !self.searching() and !self.pasting()) {
                    self.x_prefix = true;
                    continue;
                }
                if (first != 0x1B) {
                    if (self.nameKey(first)) continue;
                    return first;
                }
                seq[0] = 0x1B;
                n = 1;
            }
            const key: SeqKey = while (true) {
                const state = self.classify(seq[0..n]);
                if (state != .more) break state;
                const b = (self.readInner() catch |e| {
                    self.partial = seq;
                    self.partial_len = n;
                    return e;
                }) orelse {
                    // 入力が尽きた。読んだ分は、`ESC` に続けて返し、そのあとで入力の終わりになる。
                    self.putBack(seq[1..n]);
                    return 0x1B;
                };
                seq[n] = b;
                n += 1;
            };
            switch (key) {
                .more => unreachable,
                .none => {
                    // 照合が外れた。最後に読んだバイトまで、`ESC` のあとを、行編集へ戻す。
                    self.putBack(seq[1..n]);
                    return 0x1B;
                },
                .page_up, .page_down => {
                    self.page(key == .page_up);
                    return error.Resized;
                },
                .select_up, .select_down => self.moveSelection(key == .select_down),
            }
        }
    }

    /// What a start of an `ESC` sequence is.
    const SeqKey = enum { more, none, page_up, page_down, select_up, select_down };

    /// Matches the bytes read after `ESC` against the keys this layer takes. `more` is the start of one of them.
    fn classify(self: *const PaneTerminal, seq: []const u8) SeqKey {
        const select = self.selection.focused and self.namesShown() and !self.searching();
        switch (seq.len) {
            1 => return .more,
            2 => return switch (seq[1]) {
                '[' => .more,
                'O' => if (select) .more else .none,
                else => .none,
            },
            3 => {
                if (seq[1] == '[' and (seq[2] == '5' or seq[2] == '6')) return .more;
                if (!select) return .none;
                return switch (seq[2]) {
                    'A' => .select_up,
                    'B' => .select_down,
                    else => .none,
                };
            },
            else => {
                if (seq[1] == '[' and seq[3] == '~') {
                    if (seq[2] == '5') return .page_up;
                    if (seq[2] == '6') return .page_down;
                }
                return .none;
            },
        }
    }

    fn columnsFn(ctx: *anyopaque) usize {
        const self: *const PaneTerminal = @ptrCast(@alignCast(ctx));
        return self.inner.columns();
    }

    fn rowsFn(ctx: *anyopaque) ?usize {
        const self: *const PaneTerminal = @ptrCast(@alignCast(ctx));
        const p = self.panes();
        // 編集の欄だけを描くときは、行編集が最下行の1行だけに描くようにする(`repaint`)。
        return if (p.alone) 1 else p.lay.input_rows;
    }
};

/// The check the editor asks on `Enter`; it asks the session, which also decides when the pending text is closed.
const IncompleteCheck = struct {
    session: *Session,

    fn isIncomplete(ctx: *anyopaque, text: []const u8) bool {
        const self: *IncompleteCheck = @ptrCast(@alignCast(ctx));
        return self.session.isIncomplete(text);
    }
};

/// The query the editor asks on `Tab`: the names bound at the top level that start with the prefix.
const CompleteQuery = struct {
    session: *const Session,

    fn names(ctx: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        const self: *CompleteQuery = @ptrCast(@alignCast(ctx));
        return self.session.boundNames(alloc, prefix);
    }
};

/// What `run` takes.
pub const Options = struct {
    io: std.Io,
    files: ?sucheme.resolve.Files,
    environ: ?*const std.process.Environ.Map = null,
    /// 履歴の保存先。null なら保存しない。
    history_path: ?[]const u8 = null,
    /// 編集の欄に開いたファイル(`--tui <file>`)。null なら、編集の欄を出さない。開くのは呼び出し側で、
    /// 開けないファイルは、画面を出す前に断る(計画書 0033 の決定1)。
    file: ?*file_pane.FilePane = null,
};

/// Exit status when the screen cannot be set up.
pub const exit_unavailable: u8 = 69;

/// The status the exit code of `exit` gives: its low 8 bits.
fn exitStatus(code: i32) u8 {
    return @truncate(@as(u32, @bitCast(code)));
}

/// What the editor pane asks the loop to evaluate (11e).
pub const EvalRequest = enum {
    /// `Ctrl-X Ctrl-E`: the top-level form at the cursor (`form.formAt`).
    form,
    /// `Ctrl-X Ctrl-B`: the whole text.
    file,
    /// `Ctrl-X Ctrl-R`: make the environment again, then the whole text (12e). 結果は `sucheme <file>` と同じ環境から
    /// 評価したものになる(`(command-line)` の値は、`.file` と同じく、`sucheme <file>` とは違う)。全体の評価の部分は
    /// `.file` と同じである(`evalEditor`)。
    fresh,
};

/// What one evaluation runs: the pending input of the session, or a part of the file in the editor pane.
const Job = union(enum) {
    pending,
    /// `source` を、ファイルの中の `origin` の位置から始まるものとして評価する。`label` は、履歴の欄の組の
    /// 入力として載せる文字列である。
    file: struct { source: []const u8, origin: Session.Origin, label: []const u8 },

    fn run(job: Job, session: *Session, out: *std.Io.Writer) std.Io.Writer.Error!Session.Outcome {
        return switch (job) {
            .pending => session.evalPending(out),
            .file => |f| session.evalFrom(f.source, f.origin, out),
        };
    }
};

/// Evaluates `job`; a `Ctrl-C` during the evaluation sets its interrupt request.
fn evalWatched(session: *Session, job: Job, out: *std.Io.Writer) std.Io.Writer.Error!Session.Outcome {
    line_editor.eval_interrupt.arm(session.interruptRequest());
    defer line_editor.eval_interrupt.disarm();
    return job.run(session, out);
}

/// Runs the TUI on the terminal behind stdin and stdout until the input ends or the program calls `exit`.
///
/// 標準入出力が端末であることは、呼び出し側が確かめておく(`term_os.isInteractive`)。`stdin` は、
/// 評価中のプログラムの `read` の読み手でもある。`out` は、画面を描く端末への書き手で、`err` は、画面を
/// 作れなかったときの診断の書き手である。返すのは終了ステータスである。
pub fn run(gpa: Allocator, options: Options, stdin: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var os_terminal: lr.OsTerminal = .{
        .in = stdin,
        .in_fd = std.Io.File.stdin().handle,
        .out_fd = std.Io.File.stdout().handle,
        .watch_size = true,
    };
    var alt = term_os.AltScreen.enter(os_terminal.out_fd) catch {
        try err.writeAll("error: cannot switch to the alternate screen\n");
        try err.flush();
        return exit_unavailable;
    };
    defer alt.leave();

    var hist: history.History = .init(gpa);
    defer hist.deinit();
    // 評価の出力は、端末へ書かず、種別つきの書き手に受けて、履歴に溜める。収まらない出力は、評価を止める
    // (`evalAndShow`)。
    var rec: recorder.Recorder = .init(gpa, &hist, .{ .output = max_output_bytes, .stderr = max_diagnostic_bytes });
    defer rec.deinit();
    var sinks: Sinks = .init(&rec);

    // 評価中のプログラムの `read` は、入力欄で読む(12b)。読み手のバッファは、REPL の標準入力と同じ大きさにする。
    var console_buf: [Session.max_input]u8 = undefined;
    var console: ConsoleInput = .init(&console_buf);
    defer console.deinit(gpa);

    // 環境の作り直し(12e)は、同じ選択で、同じ場所に作り直す。作り直せなかったら、`session_live` が偽になる。
    const session_options: Session.Options = .{
        .files = options.files,
        .console_in = &console.reader,
        .console_out = &sinks.output.writer,
        .console_err = &sinks.stderr.writer,
        .environ = options.environ,
    };
    var session: Session = undefined;
    try session.init(gpa, session_options);
    var session_live = true;
    defer if (session_live) session.deinit();

    var pane: PaneTerminal = .{
        .inner = os_terminal.terminal(),
        .out = out,
        .history = &hist,
        .gpa = gpa,
        .color = colorEnabled(options.environ),
        .file = options.file,
    };
    defer pane.deinit();
    var reader: lr.LineReader = .{ .rich = .{
        .editor = .init(gpa),
        .terminal = pane.terminal(),
        .fallback = .{ .in = stdin },
    } };
    defer reader.deinit();
    if (options.history_path) |path| try reader.attachHistoryFile(options.io, path);
    var incomplete_ctx: IncompleteCheck = .{ .session = &session };
    reader.setIncomplete(.{ .ctx = &incomplete_ctx, .func = IncompleteCheck.isIncomplete });
    var complete_ctx: CompleteQuery = .{ .session = &session };
    reader.setComplete(.{ .ctx = &complete_ctx, .func = CompleteQuery.names });
    // 束縛名の欄は、Tab 補完と同じ問い合わせで一覧を作り、入力欄の語を読んで絞り込む。
    pane.query = .{ .ctx = &complete_ctx, .func = CompleteQuery.names };
    pane.editor = &reader.rich.editor;
    reader.setContinuationPrompt(continuation_prompt);
    var request: ?EvalRequest = null;
    pane.request = &request;
    console.attach(&reader, &pane, &rec, out, session.interruptRequest());

    // 評価の間も、一定の間隔ごとに画面を描き直す(12a)。
    var io_clock: IoClock = .{ .io = options.io };
    var redraw: Redraw = .{ .pane = &pane, .rec = &rec, .clock = io_clock.clock() };

    return readEvalLoop(gpa, &reader, &session, &hist, &rec, &sinks.value.writer, &pane.scroll, options.file, &request, out, true, .{
        .redraw = &redraw,
        .console = &console,
        .remake = .{ .options = &session_options, .live = &session_live },
    });
}

/// Reads expressions with `reader` and evaluates them until the input ends or a program calls `exit`, and
/// returns the exit status.
///
/// 端末に触れないので、テストは、行をそのまま読む読み手(`LineReader.dumb`)で走らせる。`scroll` は、履歴の
/// 欄の位置で、式を確定したときと、案内を出したときに、末尾へ戻す。`watch` が真のとき、評価の間の `Ctrl-C`
/// が評価を止める。保存していない変更があるときに終わろうとすると、`QuitGuard` が1回は止めて、案内を出す。
/// `hooks` は、評価の間の描き直しと、プログラムの入力である(`Hooks`)。
fn readEvalLoop(
    gpa: Allocator,
    reader: *lr.LineReader,
    session: *Session,
    hist: *history.History,
    rec: *recorder.Recorder,
    value: *std.Io.Writer,
    scroll: *usize,
    file: ?*file_pane.FilePane,
    request: *?EvalRequest,
    out: *std.Io.Writer,
    comptime watch: bool,
    hooks: Hooks,
) !u8 {
    var guard: QuitGuard = .{};
    while (true) {
        const line = switch (try reader.read(out, if (!session.hasPending()) prompt else continuation_prompt)) {
            .line => |l| l,
            .end => {
                // 編集の欄の評価の要求は、読み取りを入力の終わりとして終える(`PaneTerminal.requestEval`)。
                if (request.*) |what| {
                    request.* = null;
                    scroll.* = 0;
                    // 評価は、入力欄の式の確定と同じく、終わるときの確認をやり直させる(`exit` なら、構え直す)。
                    resetGuard(&guard, file);
                    if (what == .fresh) {
                        const remake = hooks.remake orelse {
                            try showMessage(gpa, hist, .note, "the environment cannot be made again here", .{});
                            continue;
                        };
                        try remake.run(gpa, session);
                        try showMessage(gpa, hist, .note, "the environment was made again", .{});
                    }
                    const exited = try evalEditor(gpa, session, hist, rec, value, file, what, watch, hooks);
                    recordErrorPlace(session, file);
                    if (exited) |exit_status| {
                        if (guard.attempt(unsavedText(file), .exit, exit_status)) |status| return status;
                        try showUnsaved(gpa, hist, file);
                    }
                    continue;
                }
                if (guard.attempt(unsavedText(file), .end_of_input, 0)) |status| return status;
                try showUnsaved(gpa, hist, file);
                scroll.* = 0;
                continue;
            },
            .interrupted => {
                session.discardPending();
                continue;
            },
            .too_long => {
                try showError(gpa, hist, "the line does not fit in the input", .{});
                session.discardPending();
                continue;
            },
        };
        // 保留が無いときの、空か空白とタブだけの行は、評価せず、組も足さない(12f、計画書 0034 の T7)。
        if (!session.hasPending() and std.mem.trim(u8, line, " \t").len == 0) continue;
        // 式を確定したら、履歴は末尾へ戻る(これから出る結果が見える)。
        scroll.* = 0;
        resetGuard(&guard, file);
        switch (try session.feed(line)) {
            .more => continue,
            .overflow => {
                try showError(gpa, hist, "the input does not fit in {d} bytes, newline included", .{Session.max_input});
                continue;
            },
            .ready => {},
        }
        try reader.addHistory(session.pendingText());
        const exited = try evalAndShow(gpa, session, hist, rec, value, .pending, watch, hooks);
        recordErrorPlace(session, file);
        if (exited) |exit_status| {
            if (guard.attempt(unsavedText(file), .exit, exit_status)) |status| return status;
            try showUnsaved(gpa, hist, file);
        }
    }
}

/// Evaluates the whole text of the editor pane, or the top-level form at its cursor, as a part of its file.
/// Returns the exit status when the program called `exit`, and null otherwise.
///
/// 評価するのは、欄のテキスト(保存していない変更を含む)で、ファイルは読まない。位置は、開いたときの名前と、
/// ファイルの中の行と桁で数える(`Session.evalFrom`)。履歴の欄の組の入力は、式の評価では式の本文、全体の
/// 評価では `; <file>` の1行である(1 MiB の本文を載せないため)。カーソルに式が無ければ、案内を出す。
fn evalEditor(gpa: Allocator, session: *Session, hist: *history.History, rec: *recorder.Recorder, value: *std.Io.Writer, file: ?*file_pane.FilePane, what: EvalRequest, comptime watch: bool, hooks: Hooks) !?u8 {
    const f = file orelse return null;
    const text = f.editor.text();
    const range: form.Range = switch (what) {
        .file, .fresh => .{ .start = 0, .end = text.len },
        .form => form.formAt(text, f.editor.buf.cursor) orelse {
            try showMessage(gpa, hist, .note, "no expression at the cursor in {s}", .{f.path});
            return null;
        },
    };
    const label = switch (what) {
        .file, .fresh => try std.fmt.allocPrint(gpa, "; {s}\n", .{f.path}),
        .form => try formLabel(gpa, text[range.start..range.end]),
    };
    defer gpa.free(label);
    return evalAndShow(gpa, session, hist, rec, value, .{ .file = .{
        .source = text[range.start..range.end],
        .origin = .{ .name = f.path, .start = file_pane.locationOf(text, range.start) },
        .label = label,
    } }, watch, hooks);
}

/// The input of the entry for a form of the editor pane: the form, or its first line and ` ...` when it has more.
///
/// Why: 複数行の定義の全体を組の入力に載せると、低い画面では履歴の欄が入力だけで埋まり、結果が見えない(12f、
/// 計画書 0034 の T8)。名前のあるファイルの誤りには `^` の印を付けないので、組の入力を畳んでも誤りの表示は変わらない。
/// 改行で終わらない1行の式は、改行を足す(閉じていない式は、テキストの末尾まで続き、改行で終わることがある)。
fn formLabel(gpa: Allocator, source: []const u8) Allocator.Error![]u8 {
    const body = std.mem.trimEnd(u8, source, "\n");
    const first_end = std.mem.indexOfScalar(u8, body, '\n') orelse return std.fmt.allocPrint(gpa, "{s}\n", .{body});
    return std.fmt.allocPrint(gpa, "{s} ...\n", .{std.mem.trimEnd(u8, body[0..first_end], " \t")});
}

/// Remembers where in the file of the editor pane the last evaluation's error was raised, for `` Ctrl-X ` ``.
/// 誤りが無いか、位置が分からないか、別のファイル(ライブラリ)の位置なら、覚えていた位置も消す。
fn recordErrorPlace(session: *const Session, file: ?*file_pane.FilePane) void {
    const f = file orelse return;
    f.error_place = null;
    const place = session.diagnosticPlace() orelse return;
    if (std.mem.eql(u8, place.file, f.path)) f.error_place = place.location;
}

/// The text of the editor pane when it has changes that are not saved, or null.
fn unsavedText(file: ?*const file_pane.FilePane) ?[]const u8 {
    const f = file orelse return null;
    return if (f.editor.isModified()) f.editor.text() else null;
}

/// The most bytes the output of one evaluation can take (the values and the program's output), and the most
/// it can write to `current-error-port`.
///
/// Why: 履歴の欄に見えるのは末尾の数行だけだが、評価の間、出力は溜まる。上限が無いと、出力し続ける式が、
/// メモリを使い続け、評価のあとの描き直しを遅らせる。収まらなくなったら、評価を止める。
pub const max_output_bytes: usize = 1024 * 1024;
pub const max_diagnostic_bytes: usize = 64 * 1024;

/// Whether the history is drawn in color: unless `NO_COLOR` is set to something (https://no-color.org).
///
/// 色が無くても、種別は行の先頭の印で見分けられる(`screen.prefix`)。
fn colorEnabled(environ: ?*const std.process.Environ.Map) bool {
    const map = environ orelse return true;
    const value = map.get("NO_COLOR") orelse return true;
    return value.len == 0;
}

/// The three writers an evaluation writes to: the values, the program's output, and its standard error.
const Sinks = struct {
    value: recorder.Sink,
    output: recorder.Sink,
    stderr: recorder.Sink,

    fn init(rec: *recorder.Recorder) Sinks {
        return .{
            .value = .init(rec, .value),
            .output = .init(rec, .output),
            .stderr = .init(rec, .stderr),
        };
    }
};

/// Evaluates `job`, and adds the input, what it wrote and how it ended to `hist`.
/// Returns the exit status when the program called `exit`, and null otherwise.
///
/// `value` は、結果の値の書き手で、プログラムの出力と標準エラーの書き手とともに、`rec` に書く。上限に
/// 達したとき、評価は止まり、そこまでに書いたものを残して、止めたことを書く。`watch` が真のとき、評価の間の
/// `Ctrl-C` が評価を止める。`hooks.redraw` があれば、評価の区切りごとに、間隔が過ぎていれば画面を描き直す。
/// `hooks.console` があれば、評価が終わったとき、プログラムが読み残した入力を捨てる(`ConsoleInput.dropUnread`)。
fn evalAndShow(gpa: Allocator, session: *Session, hist: *history.History, rec: *recorder.Recorder, value: *std.Io.Writer, job: Job, comptime watch: bool, hooks: Hooks) !?u8 {
    try hist.begin(switch (job) {
        .pending => session.pendingText(),
        .file => |f| f.label,
    });
    rec.reset();
    if (hooks.redraw) |r| {
        r.begin();
        session.setPause(r.pause());
    }
    defer if (hooks.redraw != null) session.setPause(null);
    defer if (hooks.console) |c| c.dropUnread();
    const evaluated = if (watch) evalWatched(session, job, value) else job.run(session, value);
    const outcome: ?Session.Outcome = evaluated catch |e| switch (e) {
        error.WriteFailed => null,
    };
    try rec.flush();
    switch (outcome orelse {
        // 書き込みの失敗は、上限に達したときに起きる。どちらの上限かは、記録の側が覚えている。
        switch (rec.overflowed orelse .output) {
            .output => try addError(gpa, hist, "the output does not fit in {d} bytes; the evaluation was stopped", .{rec.limits.output}),
            .stderr => try addError(gpa, hist, "the output to the standard error does not fit in {d} bytes; the evaluation was stopped", .{rec.limits.stderr}),
        }
        return null;
    }) {
        .finished => {},
        .exited => |code| return exitStatus(code),
        .failed => try addFailure(gpa, hist, session),
        .interrupted => try hist.add(.note, "interrupted\n"),
    }
    return null;
}

/// The least time from the end of one draw of the screen during an evaluation to the start of the next (12a).
///
/// Why: 区切り(`Session.eval_step_budget`)ごとに描くと、出力の多い評価や、履歴の欄の大きい画面で、描く費用が
/// 評価の時間に乗る。間隔を、描いたあとから数えるので、描く時間が間隔に比べて小さい限り、評価の時間に占める
/// 描画の割合は小さい。0.1 秒は、人が途中経過として追える速さの目安で、測定は 12a の PR にある(ADR-0063)。
pub const redraw_interval_ns: i96 = 100 * std.time.ns_per_ms;

/// Draws the screen again during an evaluation, at the end of a slice, when `redraw_interval_ns` has passed since
/// the evaluation began or since the last draw ended (12a, ADR-0063).
///
/// 描く前に、記録(`rec`)が溜めた出力を履歴へ移す。描くのは、読み始めの描画と同じ `PaneTerminal.repaint` で、
/// 入力欄は空に描かれる(評価のあとの読み始めで、行編集が描き直す)。名前の欄は、`Session` に問い合わせないよう、
/// 描かない(`PaneTerminal.evaluating`)。評価の間の端末は元の設定のままで、
/// `Ctrl-C` と `Ctrl-Z` の扱いは変えない(ADR-0057、ADR-0062)。
pub const Redraw = struct {
    pane: *PaneTerminal,
    rec: *recorder.Recorder,
    clock: Clock,
    /// 間隔の数え始め(単調な時計のナノ秒)。
    last: i96 = 0,
    /// 評価の途中に描いた回数(試験と測定のため)。
    draws: usize = 0,

    /// A monotonic clock in nanoseconds.
    pub const Clock = struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque) i96,

        fn now(c: Clock) i96 {
            return c.func(c.ctx);
        }
    };

    /// Starts counting the interval at the beginning of an evaluation.
    fn begin(self: *Redraw) void {
        self.last = self.clock.now();
    }

    /// What the session calls between the slices of the evaluation.
    fn pause(self: *Redraw) Session.Pause {
        return .{ .ctx = self, .func = pauseFn };
    }

    fn pauseFn(ctx: *anyopaque) void {
        const self: *Redraw = @ptrCast(@alignCast(ctx));
        if (self.clock.now() - self.last < redraw_interval_ns) return;
        // 履歴へ移せない(メモリが足りない)ときは、溜めたまま描く。出力は、評価のあとの `flush` が移す。
        self.rec.flush() catch {};
        self.pane.evaluating = true;
        self.pane.repaint();
        self.pane.evaluating = false;
        self.draws += 1;
        self.last = self.clock.now();
    }
};

/// The prompt of the input pane while the program reads a line.
pub const program_prompt = screen.input_program;

/// The console input of the program: lines typed in the input pane while it runs (12b, ADR-0064).
///
/// `Session` の `console_in` に渡す読み手である。プログラムが読み、手元の行を読み終えていると、入力欄で1行を読む
/// (`program_prompt`)。確定した行と改行を、読み手に渡し、履歴の欄の組にも足す(種別 `typed`)。端末の行の
/// 規律と同じく、文字の単位の読み取り(`read-char` など)も、行の確定まで待つ。
///
/// 読み取りの間は、`Session` に問い合わせない(評価の途中である。ADR-0063 の決定2と同じ理由)。Enter は、式の
/// 完結判定をせずに行を確定し、Tab は補完を問い合わせずに Tab の文字を入れ、束縛名の欄は出さない。編集の欄の評価の
/// キーと、編集の欄へ移るキーも効かせず、キーは入力欄へ送る。どれも、読み取りのあとに戻す。行を確定したら、履歴の
/// 欄を末尾へ戻す(読み取りの間にスクロールしても、続く出力と結果が見える)。
///
/// 空の行の `Ctrl-D` は、その評価の残りの読み取りに入力の終わりを返す(次の評価の読み取りは、また入力欄で読む)。
/// `Ctrl-C` は、評価の中断を要求して、入力の終わりを返す。中断の要求が立っている間も、入力欄で読まずに入力の終わりを
/// 返す。機械は、次の歩で要求を見て、評価を止める(ADR-0057)。
/// Why: `read` と `read-string` は、1回の呼び出しの中で、先読み(`checkReadable`)と読み取りの2回、読み手を
/// 足す。入力の終わりを1回だけ返すと、2回目が入力欄でもう1行を待ち、`Ctrl-D` も `Ctrl-C` も、すぐには効かない。
pub const ConsoleInput = struct {
    reader: std.Io.Reader,
    /// 読み取りに要るもの。`attach` で置く(`Session` を作るより後にできるもの)。
    line_reader: *lr.LineReader = undefined,
    pane: *PaneTerminal = undefined,
    rec: *recorder.Recorder = undefined,
    out: *std.Io.Writer = undefined,
    interrupt: *std.atomic.Value(bool) = undefined,
    /// 入力欄で確定した行(改行つき)のうち、読み手にまだ渡していない分は `line.items[pos..]`。
    line: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    /// 入力欄の `Ctrl-D` を受けた。評価が終わるまで(`dropUnread`)、読み取りに入力の終わりを返す。
    ended: bool = false,

    pub fn init(buffer: []u8) ConsoleInput {
        return .{ .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    pub fn attach(self: *ConsoleInput, line_reader: *lr.LineReader, pane: *PaneTerminal, rec: *recorder.Recorder, out: *std.Io.Writer, interrupt: *std.atomic.Value(bool)) void {
        self.line_reader = line_reader;
        self.pane = pane;
        self.rec = rec;
        self.out = out;
        self.interrupt = interrupt;
    }

    pub fn deinit(self: *ConsoleInput, gpa: Allocator) void {
        self.line.deinit(gpa);
    }

    /// Drops what the program read from the input pane and did not use, at the end of an evaluation.
    ///
    /// Why: 端末の REPL では、プログラムが読み残した行の残り(`(read)` のあとの改行など)は、同じ標準入力の読み手から、
    /// REPL が次の入力として読む。TUI では、入力欄と、プログラムの入力が別なので、残りが次の評価の読み取りに回り、
    /// 打っていない空の行を返す。評価の終わりに捨てて、次の評価の読み取りを、入力欄で打つ行から始める。
    pub fn dropUnread(self: *ConsoleInput) void {
        self.pos = self.line.items.len;
        self.reader.seek = self.reader.end;
        self.ended = false;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ConsoleInput = @alignCast(@fieldParentPtr("reader", r));
        if (self.pos == self.line.items.len) try self.nextLine();
        const rest = self.line.items[self.pos..];
        const n = limit.minInt(rest.len);
        try w.writeAll(rest[0..n]);
        self.pos += n;
        return n;
    }

    /// Reads a line in the input pane into `line`.
    fn nextLine(self: *ConsoleInput) error{ EndOfStream, ReadFailed }!void {
        if (self.ended or self.interrupt.load(.monotonic)) return error.EndOfStream;
        const p = self.pane;
        self.line.clearRetainingCapacity();
        self.pos = 0;
        // それまでの出力(問いの文など)を、プロンプトより先に、履歴に出す。
        self.rec.breakPiece() catch return error.ReadFailed;
        // 読み取りの間だけ、`Session` への問い合わせと、編集の欄へのキーを止める。
        const editor = switch (self.line_reader.*) {
            .rich => |*rich| &rich.editor,
            .dumb => null,
        };
        const incomplete = if (editor) |e| e.incomplete else null;
        const complete = if (editor) |e| e.complete else null;
        const query = p.query;
        const request = p.request;
        const focused = if (p.file) |f| f.focused else false;
        // 編集の欄の評価で終えた読み取りの、書きかけの行は、プログラムへの入力に混ぜず、次の式の読み始めまで取っておく。
        const restore = p.restore;
        p.restore = .empty;
        if (editor) |e| {
            e.incomplete = null;
            e.complete = null;
        }
        p.query = null;
        p.request = null;
        p.reading = true;
        if (p.file) |f| f.focused = false;
        defer {
            p.reading = false;
            if (editor) |e| {
                e.incomplete = incomplete;
                e.complete = complete;
            }
            p.query = query;
            p.request = request;
            if (p.file) |f| f.focused = focused;
            p.restore.deinit(p.gpa);
            p.restore = restore;
        }
        const result = self.line_reader.read(self.out, program_prompt) catch return error.ReadFailed;
        switch (result) {
            .line => |l| {
                self.line.ensureTotalCapacity(p.gpa, l.len + 1) catch return error.ReadFailed;
                self.line.appendSliceAssumeCapacity(l);
                self.line.appendAssumeCapacity('\n');
                p.history.add(.typed, self.line.items) catch return error.ReadFailed;
                p.scroll = 0;
            },
            .interrupted => {
                self.interrupt.store(true, .monotonic);
                return error.EndOfStream;
            },
            // 行編集では、長すぎる行は起きない(`dumb` だけ)。入力の終わりと同じに扱う。
            .end, .too_long => {
                self.ended = true;
                return error.EndOfStream;
            },
        }
    }
};

/// The monotonic clock of `io` (`std.Io.Clock.awake`).
const IoClock = struct {
    io: std.Io,

    fn read(ctx: *anyopaque) i96 {
        const self: *IoClock = @ptrCast(@alignCast(ctx));
        return std.Io.Clock.awake.now(self.io).nanoseconds;
    }

    fn clock(self: *IoClock) Redraw.Clock {
        return .{ .ctx = self, .func = read };
    }
};

/// What the loop does around an evaluation besides running it: the redraw during it (12a), and the input of the
/// program (12b). Null is none (the tests that do not need them).
const Hooks = struct {
    redraw: ?*Redraw = null,
    console: ?*ConsoleInput = null,
    /// How to make the session again (`Ctrl-X Ctrl-R`, 12e). null は、作り直せないこと。
    remake: ?Remake = null,
};

/// Makes a session again in place with the options it was made with: the definitions and imports are dropped, and
/// the standard environment is installed again (12e).
///
/// `Session` の公開の形は変えず、同じ場所で `deinit` と `init` をやり直す(WASM の `sucheme_reset` と同じ形)。
/// `Session` を指すもの(完結判定と補完の口、中断の印への参照)は、同じ場所を指したまま使える。継続行の保留は、
/// 作り直しのあとに入れ直す。作り直せなかった(メモリが足りない)ときは、`live` を偽にして誤りを返す。そのあとは、
/// 持ち主がセッションを `deinit` してはならない。
const Remake = struct {
    options: *const Session.Options,
    live: *bool,

    fn run(self: Remake, gpa: Allocator, session: *Session) !void {
        const kept = try gpa.dupe(u8, session.pendingText());
        defer gpa.free(kept);
        session.deinit();
        session.init(gpa, self.options.*) catch |e| {
            self.live.* = false;
            return e;
        };
        // 保留は、改行で終わる行の並びである。1行ずつ入れ直す。
        var lines = std.mem.splitScalar(u8, kept, '\n');
        while (lines.next()) |l| {
            if (lines.peek() == null) break;
            _ = try session.feed(l);
        }
    }
};

/// Adds an error message, as an error line, to the newest entry.
fn addError(gpa: Allocator, hist: *history.History, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const text = try std.fmt.allocPrint(gpa, fmt ++ "\n", args);
    defer gpa.free(text);
    try hist.add(.err, text);
}

/// Adds the description of the error `session` ended with, as an error line. When the place of the error in the
/// input is known, the line of the input and a mark under the column follow the message (`caret.describe`).
/// 入力は、履歴の最新の組が持つ(評価した文字列と同じ)。位置が分からない誤りは、説明だけである。
fn addFailure(gpa: Allocator, hist: *history.History, session: *const Session) Allocator.Error!void {
    const input = if (hist.last()) |entry| entry.input else "";
    const at = session.diagnosticAt() orelse {
        // 読み取りの誤り(閉じていない括弧など)は、`diagnosticAt` が返さず、説明の前置きにも位置が付かない。位置は
        // `diagnosticPlace` が、名前の無い入力(この評価の入力)のものとして返す(12f、計画書 0034 の T9)。名前のある
        // ファイルの位置は、組の入力(`; <file>` など)の行ではないので、印を付けない。
        const place = session.diagnosticPlace() orelse return addError(gpa, hist, "{s}", .{session.diagnostic()});
        if (place.file.len != 0) return addError(gpa, hist, "{s}", .{session.diagnostic()});
        const text = try caret.describe(gpa, input, place.location, session.diagnostic());
        defer gpa.free(text);
        return hist.add(.err, text);
    };
    const text = try caret.describe(gpa, input, at, session.diagnosticMessage());
    defer gpa.free(text);
    try hist.add(.err, text);
}

/// Adds an error message that came with no input, as an entry of its own.
fn showError(gpa: Allocator, hist: *history.History, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    try showMessage(gpa, hist, .err, fmt, args);
}

/// Adds a message of `kind` that came with no input, as an entry of its own.
fn showMessage(gpa: Allocator, hist: *history.History, kind: Kind, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const text = try std.fmt.allocPrint(gpa, fmt ++ "\n", args);
    defer gpa.free(text);
    try hist.begin("");
    try hist.add(kind, text);
}

/// What is shown when the TUI is asked to end while the file has changes that are not saved.
pub const unsaved_message = "the file has unsaved changes: Ctrl-D again ends without saving them, Ctrl-X Ctrl-S saves them";

/// Shows the notice before quitting with unsaved changes, in the history and on the status row of the editor pane.
/// 低い画面では、履歴の欄が見えないので、状態の行にも短く出す(12f、計画書 0034 の T6)。状態の行の文言は、
/// キーがどちらの欄にあるかで変わる(`file_pane.quit_notice_input` と `quit_notice_editor`)。
fn showUnsaved(gpa: Allocator, hist: *history.History, file: ?*file_pane.FilePane) Allocator.Error!void {
    try showMessage(gpa, hist, .note, unsaved_message, .{});
    if (file) |f| f.setQuitNotice();
}

/// Takes back the quit that `guard` was asked: an evaluation, or a line accepted in the input pane.
/// 状態の行の案内(終わる前の案内と、保存の結果)も、古くなったので消す(12f)。
fn resetGuard(guard: *QuitGuard, file: ?*file_pane.FilePane) void {
    guard.reset();
    if (file) |f| f.clearNotice();
}

/// Asks once before the TUI ends with changes to the file that are not saved (docs/plans/0033-phase11-editor.md, 11d).
///
/// 終わろうとした(入力欄の空行での `Ctrl-D`、入力の終わり、評価した `exit` と `emergency-exit`)とき、
/// 変更が残っていれば、終わらずに案内を出す。続けて `Ctrl-D`(か入力の終わり)が来たら、終わる。終了
/// ステータスは、最初に終わろうとしたときのもの(`exit` の値)を保つ。その間に行を確定したら、確認は取り消す。
/// ただし、保留が無いときの空の行(空白とタブだけの行も)は、評価しない(12f)ので、確認を取り消さない。
///
/// 案内のあとに、テキストが変わった(編集を足した、保存してから編集した)ときは、足した変更は案内の対象で
/// ないので、もう一度尋ねる。テキストは、案内を出した時点のハッシュで比べる。保存して変更が無くなったときは、
/// 尋ねずに、案内のときの終了ステータスで終わる。
const QuitGuard = struct {
    /// 案内を出したときの、終わるときの終了ステータスと、保存していないテキストのハッシュ。null は、案内を
    /// 出していないこと。
    armed: ?Armed = null,

    const Armed = struct { status: u8, text: u64 };

    const How = enum { end_of_input, exit };

    /// Returns the status to end with, or null to go on (the caller shows `unsaved_message`).
    /// `unsaved` は、保存していない変更があるときのテキストで、無ければ null である。
    fn attempt(self: *QuitGuard, unsaved: ?[]const u8, how: How, status: u8) ?u8 {
        const earlier: ?u8 = if (self.armed) |a| a.status else null;
        const text = unsaved orelse {
            // 新しい `exit` は、その値で終わる。入力の終わりは、案内のときの値を保つ。
            return if (how == .exit) status else earlier orelse status;
        };
        const hash = std.hash.Wyhash.hash(0, text);
        if (how == .end_of_input) {
            if (self.armed) |a| if (a.text == hash) return a.status;
        }
        self.armed = .{ .status = if (how == .end_of_input) earlier orelse status else status, .text = hash };
        return null;
    }

    /// A line was accepted: the next attempt asks again.
    fn reset(self: *QuitGuard) void {
        self.armed = null;
    }
};

// ---- tests ----

const testing = std.testing;
const Kind = history.Kind;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

/// A terminal for the tests that is as large as it is told, and reports a resize once.
fn scripted(script: *lr.Script) lr.Terminal {
    return script.terminal();
}

test "the pane terminal draws the screen when reading begins, and gives the editor the height of the input pane" {
    var script: lr.Script = .{ .bytes = "(+ 1 2)\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try hist.begin("(+ 1 1)\n");
    try hist.add(.value, "2\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectEqual(@as(?usize, screen.input_height), term.rows());
    // 画面は、区切り線と入力欄の領域を含めて、1回描かれている。
    const frame = out.written();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[20;1H=> 2\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[22;24r\x1b[22;1H\x1b[J") != null);
    // 行編集は、その高さで描き、行を返す。
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expectEqualStrings("(+ 1 2)", r.line);
}

test "a resize redraws the whole screen for the new size before the editor draws again" {
    var script: lr.Script = .{ .bytes = "ab\r", .height = 24, .cols = 80, .resize_at = 1, .resize_to = .{ .height = 10, .cols = 40 } };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expectEqualStrings("ab", r.line);
    const text = out.written();
    // 10 行の画面の区切り線(7 行目、40 桁)と入力欄の領域(8〜10 行目)が、大きさの変化のあとに描かれる。
    const dashes = "----------------------------------------";
    try testing.expectEqual(@as(usize, 40), dashes.len);
    const sep = "\x1b[7;1H" ++ dashes ++ "\x1b[8;10r\x1b[8;1H\x1b[J";
    const at = std.mem.indexOf(u8, text, sep) orelse return error.TestUnexpectedResult;
    // そのあとで、行編集が、前回の状態なしに "> a" から描き直す(上へ戻る `CSI A` を含まない)。
    const after = text[at + sep.len ..];
    try testing.expect(std.mem.indexOf(u8, after, "> a") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\x1b[1A") == null);
    try testing.expectEqual(@as(?usize, 3), term.rows());
}

test "a screen too small for three panes gives the editor a one-row input pane" {
    var script: lr.Script = .{ .bytes = "", .height = 4, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectEqual(@as(?usize, 1), term.rows());
    try testing.expect(std.mem.indexOf(u8, out.written(), "terminal too small") != null);
}

/// A history of 60 one-line outputs, `l1` to `l60`; on a 24-row screen the history pane has 20 rows.
fn longHistory(hist: *history.History) !void {
    try hist.begin("");
    var i: usize = 1;
    while (i <= 60) : (i += 1) {
        var buf: [8]u8 = undefined;
        try hist.add(.output, try std.fmt.bufPrint(&buf, "l{d}\n", .{i}));
    }
}

test "PageUp scrolls the history by a page and redraws, and the editor is told by a resize; PageDown comes back" {
    var script: lr.Script = .{ .bytes = "\x1b[5~\x1b[6~x", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // 履歴の欄は 24 - 4 = 20 行。ページは 19 行。
    try testing.expectEqual(@as(usize, 0), pane.scroll);
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(usize, 19), pane.scroll);
    // 19 行上: 欄の下端が l41、上端が l22 になる。区切り線に、ずらした行数が出る。
    const frame = out.written();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[1;1H| l22\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[20;1H| l41\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "-- 19 rows above the end (PageDown) ") != null);
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(usize, 0), pane.scroll);
    try testing.expectEqual(@as(?u8, 'x'), try term.readByte());
}

test "PageUp stops at the top of the history, and PageDown at the end" {
    var script: lr.Script = .{ .bytes = "\x1b[5~\x1b[5~\x1b[5~\x1b[6~\x1b[6~\x1b[6~\x1b[6~", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // 60 行で欄は 20 行なので、最大で 40 行上まで。19、38、40(詰められる)。
    for ([_]usize{ 19, 38, 40 }) |want| {
        try testing.expectError(error.Resized, term.readByte());
        try testing.expectEqual(want, pane.scroll);
    }
    // 下へは、21、2、0。末尾より下へは行かない。
    for ([_]usize{ 21, 2, 0, 0 }) |want| {
        try testing.expectError(error.Resized, term.readByte());
        try testing.expectEqual(want, pane.scroll);
    }
}

test "other sequences that start with ESC reach the editor untouched, and so does a PageUp with a modifier" {
    var script: lr.Script = .{ .bytes = "\x1b[Ax\x1b[5;5~\x1bb\x1b[5", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const expected = "\x1b[Ax\x1b[5;5~\x1bb\x1b[5";
    for (expected) |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
    // 入力が尽きたら、尽きたことが届く(先読みの途中でも、読んだ分は失われない)。
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqual(@as(usize, 0), pane.scroll);
}

test "a resize in the middle of a PageUp sequence is reported at once, and the sequence is finished by the next reads" {
    // `ESC [ 5` のあとで大きさが変わる(3バイト読んだ時点)。
    var script: lr.Script = .{ .bytes = "\x1b[5~x", .height = 24, .cols = 80, .resize_at = 3, .resize_to = .{ .height = 24, .cols = 80 } };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    // まだ動いていない。読んだ `ESC [ 5` は、捨てられずに残っている。
    try testing.expectEqual(@as(usize, 0), pane.scroll);
    // 続く読み取りが、`~` を受けて、ページの移動として扱う。行編集には、`ESC` のどのバイトも届かない。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(usize, 19), pane.scroll);
    try testing.expectEqual(@as(?u8, 'x'), try term.readByte());
}

test "a resize in the middle of an ESC sequence that is not a PageUp passes the bytes on in order" {
    var script: lr.Script = .{ .bytes = "\x1b[Ax", .height = 24, .cols = 80, .resize_at = 2, .resize_to = .{ .height = 24, .cols = 80 } };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    for ("\x1b[Ax") |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
    try testing.expectEqual(@as(usize, 0), pane.scroll);
}

test "an editor that reads PageUp between keystrokes keeps its line and draws the input pane again" {
    var script: lr.Script = .{ .bytes = "ab\x1b[5~c\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    // `PageUp` は文字として入らず、その前後の入力がつながる。
    try testing.expectEqualStrings("abc", r.line);
    try testing.expectEqual(@as(usize, 19), pane.scroll);
}

/// The names the tests choose from, in the order `boundNames` gives them.
const test_names = [_][]const u8{ "cadr", "call/cc", "car", "cdr" };

const NameSet = struct {
    fn query(self: *NameSet) lr.Complete {
        return .{ .ctx = self, .func = answer };
    }

    fn answer(_: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(alloc);
        for (test_names) |n| if (std.mem.startsWith(u8, n, prefix)) try out.append(alloc, n);
        return out.toOwnedSlice(alloc);
    }
};

/// Reads one line through a pane with the names pane, from the keys in `bytes`, on a screen `cols` wide.
/// Returns the line and what was written to the screen; the caller frees both.
fn readWithNames(bytes: []const u8, cols: usize, out: *std.Io.Writer.Allocating) ![]u8 {
    var script: lr.Script = .{ .bytes = bytes, .height = 24, .cols = cols };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var set: NameSet = .{};
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    defer pane.deinit();
    pane.query = set.query();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    return testing.allocator.dupe(u8, r.line);
}

test "the names pane narrows to the word before the cursor as it is typed, without moving the editor's cursor" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const line = try readWithNames("(ca\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(ca", line);
    const text = out.written();
    // 80 桁の画面: 区切りは 54 桁目。読み始めは全部の名前(4件)、`(ca` を打つと `ca` で始まる 3 件。
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1;54H:  names: * (4)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1;54H:  names: ca* (3)") != null);
    // 欄だけを描き直すときは、カーソルを保存して、戻す。
    try testing.expect(std.mem.indexOf(u8, text, "\x1b7\x1b[1;54H:  names: ca* (3)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b8") != null);
}

test "Ctrl-O enters the selection mode, the arrows move, and Enter inserts the rest of the name" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // `ca` の候補は cadr、call/cc、car。2つ下の car を選ぶ。入れたあと、`\r` で行を確定する。
    const line = try readWithNames("(ca\x0f\x1b[B\x1b[B\r\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(car", line);
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[1;54H:> names: ca* (3)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[4;54H:> car") != null);
}

test "Ctrl-N and Ctrl-P and the application-mode arrows move the selection too" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // 下、下、上(Ctrl-P)、下(SS3)、上(SS3)、で 2 つ目の call/cc。Tab で入れる。
    const line = try readWithNames("(ca\x0f\x0e\x0e\x10\x1bOB\x1bOA\t\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(call/cc", line);
    // Ctrl-J(0x0A)も、Enter と同じに入れる。
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const lf = try readWithNames("(ca\x0f\n\r", 80, &out2);
    defer testing.allocator.free(lf);
    try testing.expectEqualStrings("(cadr", lf);
}

test "the selection stops at both ends of the list" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const last = try readWithNames("(c\x0f\x0e\x0e\x0e\x0e\x0e\x0e\r\r", 80, &out);
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("(cdr", last);
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const first = try readWithNames("(c\x0f\x10\x10\r\r", 80, &out2);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("(cadr", first);
}

test "Ctrl-O and Ctrl-G leave the selection mode without inserting, and then Enter ends the line" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const a = try readWithNames("(ca\x0f\x0e\x0f\r", 80, &out);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("(ca", a);
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const b = try readWithNames("(ca\x0f\x0e\x07\r", 80, &out2);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("(ca", b);
}

test "typing in the selection mode goes to the editor and narrows the list; the selection starts again" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // `c` の 4 件から 2 つ下に動かし、`a` `r` を打つ。`car` だけが残り、選択は先頭に戻る。
    const line = try readWithNames("(c\x0f\x0e\x0ear\r\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(car", line);
    // 語が変わると、選択は先頭に戻る(戻らなければ、`ca` の 3 件の 3 つ目の `car` になる)。
    var out3: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out3.deinit();
    const reset = try readWithNames("(c\x0f\x0e\x0ea\r\r", 80, &out3);
    defer testing.allocator.free(reset);
    try testing.expectEqualStrings("(cadr", reset);
    // 打ち終えた語と同じ名前を選んでも、足す文字は無く、行は変わらない。
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const same = try readWithNames("(car\x0f\r\r", 80, &out2);
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("(car", same);
}

test "a name is inserted at the cursor, after the word typed before it, and the text after the cursor stays" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // `(ca 1)` の `ca` の直後にカーソルを置く(Left を 3 回)。
    const line = try readWithNames("(ca 1)\x1b[D\x1b[D\x1b[D\x0f\r\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(cadr 1)", line);
}

test "a name that is inserted is one undo step" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const line = try readWithNames("(call/c\x0f\r\x1f\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(call/c", line);
}

test "on a screen narrower than the names pane needs, there is no pane, and Ctrl-O does nothing" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const line = try readWithNames("(ca\x0f\r", 59, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(ca", line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "names:") == null);
}

test "during a reverse search Ctrl-O is left to the editor, and the selection mode is not entered" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const line = try readWithNames("(ca\x12\x0f\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(ca", line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "> names:") == null);
}

test "a reverse search that starts in the selection mode ends the mode, and its keys are the editor's" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // 検索の Enter は、検索を確定する(欄に取られて、検索が残ることは無い)。そのあと、Enter で行を確定する。
    const line = try readWithNames("(ca\x0f\x12\r\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(ca", line);
    // 検索の間の矢印は、選択を動かさない(動かすと、欄の見出しの `> ` が描き直される)。
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const arrows = try readWithNames("(ca\x0f\x12\x1b[B\r\r", 80, &out2);
    defer testing.allocator.free(arrows);
    try testing.expectEqualStrings("(ca", arrows);
    try testing.expect(std.mem.indexOf(u8, out2.written(), "\x1b[3;54H:\x1b[7m> ") == null);
}

test "a Ctrl-O inside a bracketed paste does not enter the selection mode" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // 選択モードに入ると、続く Enter が名前を入れるだけで、行は確定しない(2つ目の Enter まで読む)。
    const line = try readWithNames("(ca\x1b[200~\x0f\x1b[201~\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(ca", line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "> names:") == null);
}

test "Enter in the selection mode with no name to choose ends the mode and changes nothing" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const line = try readWithNames("(zz\x0f\r\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(zz", line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "names: zz* (0)") != null);
}

test "each line starts with the selection mode off, an empty word and nothing queued" {
    var script: lr.Script = .{ .bytes = "(ca\x0f\x03(ca\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var set: NameSet = .{};
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    defer pane.deinit();
    pane.query = set.query();
    pane.editor = &editor;
    const term = pane.terminal();
    // 1行目: 選択モードのまま、Ctrl-C で捨てる。
    try term.begin();
    const first = try editor.read(term, &out.writer, prompt);
    term.finish();
    try testing.expect(first == .interrupted);
    try testing.expect(pane.selection.focused);
    // 前の行の名前が渡されないまま残っている場合も、2行目に混ざらない。
    try pane.queueInject("xyz");
    const mark = out.written().len;
    try term.begin();
    defer term.finish();
    try testing.expect(!pane.selection.focused);
    // 2行目の最初の描画は、語が空の欄である。
    try testing.expect(std.mem.indexOf(u8, out.written()[mark..], "names: * (4)") != null);
    const second = try editor.read(term, &out.writer, prompt);
    // 選択モードが残っていれば、Enter が欄に取られて、行は確定しない。
    try testing.expectEqualStrings("(ca", second.line);
}

test "the keys the pane takes are left to the editor while the selection mode is off" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // 選択モードの外の Enter は行を確定し、矢印は編集に使われる(Left、右の入力)。
    const line = try readWithNames("(ca\x1b[Dx\x0e\r", 80, &out);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("(cxa", line);
}

test "PageUp still scrolls the history in the selection mode, and an ESC sequence the pane does not take reaches the editor" {
    var script: lr.Script = .{ .bytes = "\x0f\x1b[5~\x1b[1;5Cx\x1bbz", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try longHistory(&hist);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var set: NameSet = .{};
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    defer pane.deinit();
    pane.query = set.query();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(pane.selection.focused);
    try testing.expectEqual(@as(usize, 19), pane.scroll);
    for ("\x1b[1;5Cx\x1bbz") |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
}

test "outside the selection mode the up and down arrows, in both forms, reach the editor" {
    var script: lr.Script = .{ .bytes = "\x1b[A\x1b[B\x1bOA\x1bOB", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var set: NameSet = .{};
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    defer pane.deinit();
    pane.query = set.query();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    for ("\x1b[A\x1b[B\x1bOA\x1bOB") |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
    try testing.expect(!pane.selection.focused);
}

test "the names pane takes room from the history: lines wrap at the history's width" {
    var script: lr.Script = .{ .bytes = "", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try hist.begin("");
    // 60 個の `x` は、印の 2 桁を足して、履歴の 53 桁で 2 行になる。
    const x60: [60]u8 = @splat('x');
    const x51: [51]u8 = @splat('x');
    const x9: [9]u8 = @splat('x');
    try hist.add(.output, &(x60 ++ "\n".*));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var set: NameSet = .{};
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    defer pane.deinit();
    pane.query = set.query();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[19;1H| " ++ x51 ++ "\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[20;1H" ++ x9 ++ "\x1b[K") != null);
    // 欄を描いたあとに、カーソルは入力欄の先頭へ戻る。
    try testing.expect(std.mem.endsWith(u8, text, "\x1b[22;1H"));
}

/// A file pane on `a.scm` in a temporary directory, for the tests.
const TestFile = struct {
    tmp: testing.TmpDir,
    pane: file_pane.FilePane,

    fn init(self: *TestFile, data: []const u8) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.scm", .data = data });
        self.pane = try .open(testing.allocator, testing.io, self.tmp.dir, "a.scm");
    }

    fn deinit(self: *TestFile) void {
        self.pane.deinit();
        self.tmp.cleanup();
    }

    fn saved(self: *TestFile) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, "a.scm", testing.allocator, .unlimited);
    }
};

test "with a file, the editor pane and its status row are drawn above the history, and the keys go to it first" {
    var tf: TestFile = undefined;
    try tf.init("(define x 1)\n");
    defer tf.deinit();
    var script: lr.Script = .{ .bytes = "ab", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try hist.begin("(+ 1 1)\n");
    try hist.add(.value, "2\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const frame = out.written();
    // 24 行: 編集の欄 1〜10 行目、状態の行 11 行目、履歴の欄 12〜20 行目、区切り線 21 行目、入力欄 22〜24 行目。
    // カーソルは `(` の上にあるので、対応する `)` が反転する(12c)。
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[1;1H\x1b[K1 (define x 1\x1b[7m)\x1b[27m") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[11;1H== a.scm L1 C1 ==") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[20;1H=> 2\x1b[K") != null);
    // 描いたあと、カーソルは入力欄の先頭にある(行編集がそこから描く)。
    try testing.expect(std.mem.endsWith(u8, frame, "\x1b[22;1H"));
    try testing.expectEqual(@as(?usize, 3), term.rows());
    // 読むと、キーは編集の欄に入り、行編集には何も届かない(入力が尽きて null)。
    const mark = out.written().len;
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("ab(define x 1)\n", tf.pane.editor.text());
    // 読み始めに、カーソルを編集の欄へ戻す。打つたびに、欄を描き直して、カーソルを置く。
    const after = out.written()[mark..];
    try testing.expect(std.mem.startsWith(u8, after, "\x1b[1;3H"));
    try testing.expect(std.mem.indexOf(u8, after, "\x1b[11;1H== a.scm * L1 C3 ==") != null);
    try testing.expect(std.mem.endsWith(u8, after, "\x1b[1;5H"));
}

test "Ctrl-X o moves the keys between the editor pane and the input pane, and the editor draws the input pane again" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    var script: lr.Script = .{ .bytes = "x\x18o(+ 1 2)\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expectEqualStrings("(+ 1 2)", r.line);
    try testing.expectEqualStrings("x", tf.pane.editor.text());
    try testing.expect(!tf.pane.focused);
    // 焦点が移ると、状態の行は `-` で埋まる。
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[11;1H-- a.scm * L1 C2 --") != null);
}

test "Ctrl-X o in the input pane moves the keys to the editor pane, and Ctrl-X with any other key drops that key" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    tf.pane.focused = false;
    var script: lr.Script = .{ .bytes = "a\x18zb\x18\x1b[A\x18oc", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // `Ctrl-X z` は捨てられる。`Ctrl-X` のあとの `ESC` で始まる列は、そのまま行編集へ届く。
    for ("ab\x1b[A") |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
    // `Ctrl-X o` で、行編集に描き直させてから、編集の欄へ移る。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(tf.pane.focused);
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("c", tf.pane.editor.text());
}

test "during a reverse search in the input pane, Ctrl-X o is left to the editor and the keys stay in the input pane" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    tf.pane.focused = false;
    // Ctrl-R で検索を始め、Ctrl-X o を打ち、Enter で行を確定する。編集の欄へ移っていれば、Enter は編集の欄に
    // 入り、行は確定しないまま入力が尽きる。
    var script: lr.Script = .{ .bytes = "\x12\x18o\r\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    defer pane.deinit();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expect(r == .line);
    try testing.expect(!tf.pane.focused);
    try testing.expectEqualStrings("", tf.pane.editor.text());
}

test "a Ctrl-X inside a bracketed paste in the input pane is pasted text, not the prefix" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    tf.pane.focused = false;
    // 貼り付けの本文の `^X o` が前置きとして取られると、焦点が編集の欄へ移り、貼り付けの残りと終わりの印が
    // 編集の欄へ流れて、行は確定しない。
    var script: lr.Script = .{ .bytes = "\x1b[200~(list 1 \x18o 2)\x1b[201~\r", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    defer pane.deinit();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expect(r == .line);
    try testing.expect(!tf.pane.focused);
    try testing.expectEqualStrings("", tf.pane.editor.text());
}

test "Ctrl-X o leaves the selection mode of the names pane, so that keys after the way back go to the editor" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    tf.pane.focused = false;
    var script: lr.Script = .{ .bytes = "\x0f\x18o", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var set: NameSet = .{};
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    defer pane.deinit();
    pane.query = set.query();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // Ctrl-O で選択モードに入ってから、Ctrl-X o で編集の欄へ移る。選択モードが残ると、入力欄へ戻ったときに、
    // Enter や矢印が名前の欄に取られる。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(tf.pane.focused);
    try testing.expect(!pane.selection.focused);
}

test "Ctrl-X Ctrl-E in the editor pane asks for the form, and ends the read as the end of the input" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    var script: lr.Script = .{ .bytes = "\x18\x05x", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var request: ?EvalRequest = null;
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane, .request = &request };
    defer pane.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqual(@as(?EvalRequest, .form), request);
    // 要求のあとのキーは、まだ読んでいない。
    try testing.expectEqualStrings("(+ 1 2)\n", tf.pane.editor.text());
}

test "Ctrl-X Ctrl-B in the input pane asks for the file, and the line being typed comes back at the next read" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    tf.pane.focused = false;
    var script: lr.Script = .{ .bytes = "(f\x18\x02", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var request: ?EvalRequest = null;
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane, .request = &request };
    defer pane.deinit();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    const first = try editor.read(term, &out.writer, prompt);
    term.finish();
    try testing.expect(first == .end);
    try testing.expectEqual(@as(?EvalRequest, .file), request);
    // 次の読み始めで、書きかけの `(f` が貼り付けとして戻り、続きを打って確定できる。
    var more: lr.Script = .{ .bytes = " 1)\r", .height = 24, .cols = 80 };
    pane.inner = scripted(&more);
    try term.begin();
    const second = try editor.read(term, &out.writer, prompt);
    term.finish();
    try testing.expectEqualStrings("(f 1)", second.line);
    // 戻すのは1回だけである。その次の読み始めは、空の行から始まる。
    var last: lr.Script = .{ .bytes = "x\r", .height = 24, .cols = 80 };
    pane.inner = scripted(&last);
    try term.begin();
    defer term.finish();
    const third = try editor.read(term, &out.writer, prompt);
    try testing.expectEqualStrings("x", third.line);
}

test "Ctrl-X Ctrl-E in the input pane asks for the form" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    tf.pane.focused = false;
    var script: lr.Script = .{ .bytes = "\x18\x05", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    var request: ?EvalRequest = null;
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane, .request = &request };
    defer pane.deinit();
    pane.editor = &editor;
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const first = try editor.read(term, &out.writer, prompt);
    try testing.expect(first == .end);
    try testing.expectEqual(@as(?EvalRequest, .form), request);
}

test "Ctrl-X Ctrl-R asks to make the environment again, from the editor pane and from the input pane" {
    for ([_]bool{ true, false }) |in_editor| {
        var tf: TestFile = undefined;
        try tf.init("(+ 1 2)\n");
        defer tf.deinit();
        tf.pane.focused = in_editor;
        var script: lr.Script = .{ .bytes = "\x18\x12", .height = 24, .cols = 80 };
        var hist: history.History = .init(testing.allocator);
        defer hist.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var editor: line_editor.line_reader.Editor = .init(testing.allocator);
        defer editor.deinit();
        var request: ?EvalRequest = null;
        var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane, .request = &request };
        defer pane.deinit();
        pane.editor = &editor;
        const term = pane.terminal();
        try term.begin();
        defer term.finish();
        const first = try editor.read(term, &out.writer, prompt);
        try testing.expect(first == .end);
        try testing.expectEqual(@as(?EvalRequest, .fresh), request);
    }
}

test "Ctrl-X ` moves the cursor of the editor pane to the error and gives it the keys, or says there is none" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n  (car x)\n");
    defer tf.deinit();
    tf.pane.focused = false;
    var script: lr.Script = .{ .bytes = "\x18`\x18`\x18`", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    defer pane.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // 位置が無ければ、案内だけで、焦点は動かない。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(!tf.pane.focused);
    try testing.expectEqualStrings("no error to go to in a.scm\n", hist.last().?.parts.items[0].text);
    // 位置があれば、そこへカーソルを置き、編集の欄へ移る(入力欄から移るので、行編集に描き直させる)。
    tf.pane.error_place = .{ .line = 2, .column = 3 };
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(tf.pane.focused);
    try testing.expectEqual(@as(usize, 6), tf.pane.editor.buf.cursor);
    // 編集の欄からも移れる。
    tf.pane.editor.setCursor(0);
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(usize, 6), tf.pane.editor.buf.cursor);
}

test "without a file, Ctrl-X reaches the editor as it did" {
    var script: lr.Script = .{ .bytes = "\x18o", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    for ("\x18o") |want| try testing.expectEqual(@as(?u8, want), try term.readByte());
}

test "Ctrl-X Ctrl-S saves the file from either pane, and the history says so" {
    var tf: TestFile = undefined;
    try tf.init("(a)\r\n");
    defer tf.deinit();
    var script: lr.Script = .{ .bytes = "x\x18\x13\x18oy\x18\x13", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // 編集の欄で保存すると、入力欄を描き直させる。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(!tf.pane.editor.isModified());
    const first = try tf.saved();
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("x(a)\r\n", first);
    try testing.expectEqualStrings("saved a.scm\n", hist.last().?.parts.items[0].text);
    try testing.expectEqual(Kind.note, hist.last().?.parts.items[0].kind);
    // 入力欄へ移り(`y` は行編集へ)、入力欄からも保存できる。
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(?u8, 'y'), try term.readByte());
    const mark = out.written().len;
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqual(@as(usize, 2), hist.live().len);
    // 入力欄から保存したあとも、画面を描き直して、案内を見せる。
    try testing.expect(std.mem.indexOf(u8, out.written()[mark..], "; saved a.scm") != null);
}

test "a save shows its result on the status row too, until the editor pane takes its next key" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n");
    defer tf.deinit();
    // 編集の欄で x を打ち、保存し、もう1つ z を打つ。
    var script: lr.Script = .{ .bytes = "x\x18\x13z", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    try testing.expectEqualStrings("saved", tf.pane.status().notice);
    // 描き直した状態の行に、案内が出ている。
    try testing.expect(std.mem.indexOf(u8, out.written(), "a.scm saved ") != null);
    // 次のキーで、案内は消える。
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("", tf.pane.status().notice);
}

test "the notice before quitting with unsaved changes is on the status row too" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n");
    defer tf.deinit();
    _ = try tf.pane.editor.handleKey(.{ .insert = ' ' });
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 入力の終わりで1回目は終わらずに案内を出し、2回目で終わる。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "", &tf.pane));
    // キーが編集の欄にあるときは、`Ctrl-D` が1文字を消すので、入力欄へ移るキーを示す。
    try testing.expectEqualStrings(file_pane.quit_notice_editor, tf.pane.status().notice);
    tf.pane.focused = false;
    try testing.expectEqualStrings(file_pane.quit_notice_input, tf.pane.status().notice);
}

test "the notice before quitting stays through the Ctrl-X o it names, and goes at any other key of the editor pane" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n");
    defer tf.deinit();
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // Ctrl-X o で入力欄へ移る。案内は残り、入力欄の文言になる。
    tf.pane.setQuitNotice();
    var script: lr.Script = .{ .bytes = "\x18o", .height = 24, .cols = 80 };
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(!tf.pane.focused);
    try testing.expectEqualStrings(file_pane.quit_notice_input, tf.pane.status().notice);
    // 編集の欄のほかのキー(ここでは x)は、案内を消す。
    tf.pane.focused = true;
    var other: lr.Script = .{ .bytes = "x", .height = 24, .cols = 80 };
    pane.inner = scripted(&other);
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("", tf.pane.status().notice);
}

test "a line accepted or an evaluation takes the notice off the status row, and an empty line does not" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 空の行は評価しないので、案内も、終わるときの確認も残す。
    // (空の行は、履歴の欄の位置も変えないので、`loopOn` の位置の確かめを通らない。直に呼ぶ。)
    tf.pane.setQuitNotice();
    var in: std.Io.Reader = .fixed("\n \t\n");
    var reader: lr.LineReader = .{ .dumb = .{ .in = &in } };
    defer reader.deinit();
    var scroll: usize = 0;
    var request: ?EvalRequest = null;
    var out: std.Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(u8, 0), try readEvalLoop(testing.allocator, &reader, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, &scroll, &tf.pane, &request, &out.writer, false, .{}));
    try testing.expect(tf.pane.quit_notice);
    // 入力欄で確定した行は、終わる前の案内を消す。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(+ 1 1)\n", &tf.pane));
    try testing.expectEqualStrings("", tf.pane.status().notice);
    // 入力欄から保存した結果も、確定した行で消える。
    tf.pane.setNotice("saved");
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(+ 1 1)\n", &tf.pane));
    try testing.expectEqualStrings("", tf.pane.status().notice);
    // 編集の欄の評価も、案内を消す。
    tf.pane.setNotice("saved");
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    try testing.expectEqualStrings("", tf.pane.status().notice);
}

test "a save that fails leaves the text marked as changed, and the history has the reason" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    // 保存先の名前に、ディレクトリを置く。改名で置き換えられない。
    try tf.tmp.dir.deleteFile(testing.io, "a.scm");
    try tf.tmp.dir.createDir(testing.io, "a.scm", .default_dir);
    var script: lr.Script = .{ .bytes = "x\x18\x13", .height = 24, .cols = 80 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectError(error.Resized, term.readByte());
    try testing.expect(tf.pane.editor.isModified());
    const part = hist.last().?.parts.items[0];
    try testing.expectEqual(Kind.err, part.kind);
    try testing.expect(std.mem.startsWith(u8, part.text, "cannot save a.scm: "));
    // 状態の行にも、短い形で理由が出る。
    try testing.expect(std.mem.startsWith(u8, tf.pane.status().notice, "cannot save: "));
    try testing.expect(tf.pane.status().notice.len > "cannot save: ".len);
}

test "the input pane takes a paste one byte shorter than the input, so that it can be evaluated with its newline" {
    try testing.expectEqual(Session.max_input, lr.max_paste + 1);
}

test "on a screen too low for both, the focused editor pane takes the screen, and the input pane comes back with Ctrl-X o" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n");
    defer tf.deinit();
    // 8 行: 編集の欄と履歴の欄を並べられない(`screen.min_split_rows` は 10)。
    var script: lr.Script = .{ .bytes = "x\x18o", .height = 8, .cols = 40 };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try hist.begin("(hidden)\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    // 編集の欄は 1〜7 行目、状態の行は 8 行目。履歴は描かない。行編集には、最下行の 1 行を渡す。
    const frame = out.written();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[8;1H== a.scm") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "(hidden)") == null);
    try testing.expectEqual(@as(?usize, 1), term.rows());
    // `Ctrl-X o` で入力欄へ戻ると、段階10の画面(履歴と入力欄)になる。
    const mark = out.written().len;
    try testing.expectError(error.Resized, term.readByte());
    // 編集の欄のキーを読む前に、行編集が最下行に描いたものを消すため、状態の行を描き直す(変更の印の無い版)。
    try testing.expect(std.mem.indexOf(u8, out.written()[mark..], "\x1b[8;1H== a.scm L1 C1") != null);
    try testing.expectEqualStrings("x(a)\n", tf.pane.editor.text());
    try testing.expect(std.mem.indexOf(u8, out.written()[mark..], "> (hidden)") != null);
    try testing.expectEqual(@as(?usize, 3), term.rows());
    // 入力欄からまた `Ctrl-X o` を打つと、編集の欄だけになる。行編集に描き直させずに、編集の欄のキーを読む。
    var again: lr.Script = .{ .bytes = "\x18oz", .height = 8, .cols = 40 };
    pane.inner = scripted(&again);
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("xz(a)\n", tf.pane.editor.text());
}

test "a resize while the editor pane has the keys draws everything again, and the editor draws the input pane" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    var script: lr.Script = .{ .bytes = "ab", .height = 24, .cols = 80, .resize_at = 1, .resize_to = .{ .height = 12, .cols = 40 } };
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &hist, .gpa = testing.allocator, .file = &tf.pane };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    const mark = out.written().len;
    try testing.expectError(error.Resized, term.readByte());
    // 12 行: 編集の欄 1〜4 行目、状態の行 5 行目。
    try testing.expect(std.mem.indexOf(u8, out.written()[mark..], "\x1b[5;1H== a.scm * L1 C2 ==") != null);
    try testing.expectEqual(@as(?u8, null), try term.readByte());
    try testing.expectEqualStrings("ab", tf.pane.editor.text());
}

test "the quit guard asks once while the file has changes, keeps the status of exit, and asks again after a line" {
    var g: QuitGuard = .{};
    // 変更が無ければ(保存していないテキストが null)、すぐに終わる。
    try testing.expectEqual(@as(?u8, 0), g.attempt(null, .end_of_input, 0));
    try testing.expectEqual(@as(?u8, 3), g.attempt(null, .exit, 3));
    // 変更があれば、1回目は終わらず、続く入力の終わりで終わる。
    try testing.expectEqual(@as(?u8, null), g.attempt("a", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, 0), g.attempt("a", .end_of_input, 0));
    // `exit` で始まったときは、その値で終わる。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("a", .exit, 5));
    try testing.expectEqual(@as(?u8, 5), g.attempt("a", .end_of_input, 0));
    // 間に行を確定すると、確認はやり直し。`exit` を続けても、終わらない。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("a", .end_of_input, 0));
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("a", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, null), g.attempt("a", .exit, 7));
    try testing.expectEqual(@as(?u8, 7), g.attempt("a", .end_of_input, 0));
}

test "the quit guard asks again when the text changed after it asked, and a save keeps the status of exit" {
    var g: QuitGuard = .{};
    // 案内のあとに編集を足すと、足した変更は案内の対象でないので、もう一度尋ねる。
    try testing.expectEqual(@as(?u8, null), g.attempt("A", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, null), g.attempt("AB", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, 0), g.attempt("AB", .end_of_input, 0));
    // 案内のあとに保存して、さらに編集を足しても、もう一度尋ねる。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("A", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, null), g.attempt("B", .end_of_input, 0));
    // `exit` の案内のあとに保存すると、変更は無いが、`exit` の値で終わる。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("A", .exit, 3));
    try testing.expectEqual(@as(?u8, 3), g.attempt(null, .end_of_input, 0));
    // `exit` の案内のあとに編集を足すと、もう一度尋ねるが、終わるときは `exit` の値のままである。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("A", .exit, 4));
    try testing.expectEqual(@as(?u8, null), g.attempt("AB", .end_of_input, 0));
    try testing.expectEqual(@as(?u8, 4), g.attempt("AB", .end_of_input, 0));
    // 保存したあとの新しい `exit` は、その値で終わる。
    g.reset();
    try testing.expectEqual(@as(?u8, null), g.attempt("A", .exit, 3));
    try testing.expectEqual(@as(?u8, 6), g.attempt(null, .exit, 6));
}

test "colorEnabled is off only when NO_COLOR is set to something" {
    try testing.expect(colorEnabled(null));
    var none: std.process.Environ.Map = .init(testing.allocator);
    defer none.deinit();
    try testing.expect(colorEnabled(&none));
    var empty: std.process.Environ.Map = .init(testing.allocator);
    defer empty.deinit();
    try empty.put("NO_COLOR", "");
    try testing.expect(colorEnabled(&empty));
    var set: std.process.Environ.Map = .init(testing.allocator);
    defer set.deinit();
    try set.put("NO_COLOR", "1");
    try testing.expect(!colorEnabled(&set));
}

/// What `evalAndShow` needs for one evaluation, set up as `run` does, with small limits.
const Rig = struct {
    /// プログラムの `read` の読み手。null なら、コンソールの入力は無い。`start` の前に置く。
    console_in: ?*std.Io.Reader = null,
    options: Session.Options = .{},
    /// セッションが作られていて、`deinit` が要るか(作り直しに失敗すると偽)。
    live: bool = true,
    session: Session = undefined,
    hist: history.History = undefined,
    rec: recorder.Recorder = undefined,
    sinks: Sinks = undefined,

    /// 書き手は、置き場所が決まってから(`start`)作る。書き手は、自分の持ち主を指す。
    fn start(self: *Rig, limits: recorder.Limits) !void {
        self.hist = .init(testing.allocator);
        self.rec = .init(testing.allocator, &self.hist, limits);
        self.sinks = .init(&self.rec);
        self.options = .{ .console_in = self.console_in, .console_out = &self.sinks.output.writer, .console_err = &self.sinks.stderr.writer };
        try self.session.init(testing.allocator, self.options);
    }

    fn deinit(self: *Rig) void {
        if (self.live) self.session.deinit();
        self.rec.deinit();
        self.hist.deinit();
    }

    /// How the loop makes this session again (`run` gives the same).
    fn remake(self: *Rig) Remake {
        return .{ .options = &self.options, .live = &self.live };
    }

    /// Feeds `line` and evaluates it, as `run` does for a closed expression.
    fn eval(self: *Rig, line: []const u8) !?u8 {
        try testing.expectEqual(Session.Feed.ready, try self.session.feed(line));
        return evalAndShow(testing.allocator, &self.session, &self.hist, &self.rec, &self.sinks.value.writer, .pending, false, .{});
    }

    /// Checks the newest entry: its input, and its parts as kind and text.
    fn expectLast(self: *const Rig, input: []const u8, parts: []const struct { Kind, []const u8 }) !void {
        const entry = self.hist.last().?;
        try testing.expectEqualStrings(input, entry.input);
        try testing.expectEqual(parts.len, entry.parts.items.len);
        for (parts, entry.parts.items) |want, got| {
            try testing.expectEqual(want[0], got.kind);
            try testing.expectEqualStrings(want[1], got.text);
        }
    }
};

/// Limits that no test but the ones about limits reaches.
const roomy: recorder.Limits = .{ .output = 1 << 20, .stderr = 1 << 20 };

/// A clock for the tests that goes on by `step` nanoseconds each time it is read.
const StepClock = struct {
    now: i96 = 0,
    step: i96,
    reads: usize = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *StepClock = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        self.now += self.step;
        return self.now;
    }

    fn clock(self: *StepClock) Redraw.Clock {
        return .{ .ctx = self, .func = read };
    }
};

/// A pane on a scripted terminal of 24 rows, drawing into `out`, and a `Redraw` over it.
const RedrawRig = struct {
    script: lr.Script = .{ .bytes = "", .height = 24, .cols = 80 },
    out: std.Io.Writer.Allocating = undefined,
    pane: PaneTerminal = undefined,
    redraw: Redraw = undefined,

    fn start(self: *RedrawRig, rig: *Rig, clock: Redraw.Clock) void {
        self.out = .init(testing.allocator);
        self.pane = .{ .inner = self.script.terminal(), .out = &self.out.writer, .history = &rig.hist, .gpa = testing.allocator };
        self.redraw = .{ .pane = &self.pane, .rec = &rig.rec, .clock = clock };
    }

    fn deinit(self: *RedrawRig) void {
        self.pane.deinit();
        self.out.deinit();
    }

    /// Feeds `line` and evaluates it, as `run` does, with the redraw.
    fn eval(self: *RedrawRig, rig: *Rig, line: []const u8) !?u8 {
        try testing.expectEqual(Session.Feed.ready, try rig.session.feed(line));
        return evalAndShow(testing.allocator, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, .pending, false, .{ .redraw = &self.redraw });
    }
};

test "during a long evaluation, the screen is drawn again with what the evaluation has written so far" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 読むたびに間隔の半分だけ進む時計: 2回目の区切りで、間隔が過ぎる。
    var clock: StepClock = .{ .step = redraw_interval_ns / 2 };
    var r: RedrawRig = .{};
    r.start(&rig, clock.clock());
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval(&rig, "(import (scheme write))"));
    // 出力の語は、組の入力(画面に描かれる)に現れないよう、綴りを分けて作る。
    const source = "(begin (display (string-append \"fir\" \"st\")) (let loop ((i 0)) (if (< i 200000) (loop (+ i 1)))) (display (string-append \"la\" \"st\")))";
    try testing.expectEqual(@as(?u8, null), try r.eval(&rig, source));
    // 評価のあとには描かないので、画面にある `first` は、評価の途中に描いたものである。`last` は、まだ描いていない。
    const drawn = r.out.written();
    try testing.expect(std.mem.indexOf(u8, drawn, "first") != null);
    try testing.expect(std.mem.indexOf(u8, drawn, "last") == null);
    // 履歴の組は、描き直しの無い評価と同じ形である(出力は1つの断片に続く)。
    try rig.expectLast(source ++ "\n", &.{.{ .output, "firstlast" }});
    // 評価のあとは、口を外している。
    try testing.expectEqual(@as(?Session.Pause, null), rig.session.pause);
}

test "the screen is not drawn during an evaluation before the interval has passed since it began" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 時計が進まない: 区切りは来るが、間隔は過ぎない。
    var clock: StepClock = .{ .step = 0 };
    var r: RedrawRig = .{};
    r.start(&rig, clock.clock());
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval(&rig, "(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) i))"));
    try testing.expectEqualStrings("", r.out.written());
    // 区切りごとに時計を読んでいる(読まなければ、間隔の判定をしていない)。
    try testing.expect(clock.reads > 2);
}

/// A clock for the tests that gives the times in `times` one by one, then the last of them for ever.
const ListClock = struct {
    times: []const i96,
    next: usize = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *ListClock = @ptrCast(@alignCast(ctx));
        const t = self.times[@min(self.next, self.times.len - 1)];
        self.next += 1;
        return t;
    }

    fn clock(self: *ListClock) Redraw.Clock {
        return .{ .ctx = self, .func = read };
    }
};

test "the interval is counted from the end of the last draw, so a slow draw does not make the next one come at once" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    const i = redraw_interval_ns;
    // 読み取りの順: 始まり 0、区切り1 の判定 I(描く)、描いたあと 1.9I、区切り2 の判定 2.0I、区切り3 の判定 3.0I(描く)、
    // 描いたあと 3.9I、以降はずっと 3.9I。描いたあとから数えれば、区切り2 は 0.1I で描かず、描くのは2回である。
    // 判定の時刻から数えると、区切り2 も描く(描いたあとの読み取りを捨てても、読まなくても、3回になる)。
    var clock: ListClock = .{ .times = &.{ 0, i, @divExact(19 * i, 10), 2 * i, 3 * i, @divExact(39 * i, 10) } };
    var r: RedrawRig = .{};
    r.start(&rig, clock.clock());
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval(&rig, "(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) i))"));
    try testing.expectEqual(@as(usize, 2), r.redraw.draws);
}

/// A query of names for the tests that counts how many times it is asked.
const CountQuery = struct {
    asked: usize = 0,

    fn names(ctx: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        _ = prefix;
        const self: *CountQuery = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return alloc.alloc([]const u8, 0);
    }
};

test "a redraw during an evaluation does not ask for the names, and leaves the names pane out" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    var clock: StepClock = .{ .step = redraw_interval_ns };
    var r: RedrawRig = .{};
    r.start(&rig, clock.clock());
    defer r.deinit();
    // 80 桁では、名前の欄が出る。評価の外の描画は、欄のために問い合わせる(対照)。
    var query: CountQuery = .{};
    r.pane.query = .{ .ctx = &query, .func = CountQuery.names };
    r.pane.repaint();
    try testing.expectEqual(@as(usize, 1), query.asked);
    try testing.expectEqual(@as(?u8, null), try r.eval(&rig, "(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) i))"));
    try testing.expect(r.redraw.draws > 0);
    try testing.expectEqual(@as(usize, 1), query.asked);
    // 評価のあとの描画は、また問い合わせる。
    r.pane.repaint();
    try testing.expectEqual(@as(usize, 2), query.asked);
}

test "an evaluation makes an entry with its input, then the value; an input of several lines is kept as it was" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 2)"));
    try rig.expectLast("(+ 1 2)\n", &.{.{ .value, "3\n" }});
    try testing.expectEqual(@as(?u8, null), try rig.eval("(define\n  x 5)"));
    try rig.expectLast("(define\n  x 5)\n", &.{});
    // 組は、評価ごとに1つ。
    try testing.expectEqual(@as(usize, 2), rig.hist.live().len);
}

test "an error is an error part after the input, and the session goes on" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(car 5)"));
    const entry = rig.hist.last().?;
    try testing.expectEqualStrings("(car 5)\n", entry.input);
    try testing.expectEqual(@as(usize, 1), entry.parts.items.len);
    try testing.expectEqual(Kind.err, entry.parts.items[0].kind);
    try testing.expect(entry.parts.items[0].text.len > 1);
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 1)"));
    try rig.expectLast("(+ 1 1)\n", &.{.{ .value, "2\n" }});
}

test "an error whose place is in the input shows the line of the input and a mark; any other error is its description alone" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 (car 5))"));
    try rig.expectLast("(+ 1 (car 5))\n", &.{.{ .err, "wrong type of argument to car 5\n  1 | (+ 1 (car 5))\n           ^\n" }});
    // 位置の無い誤り(どのリストにも含まれない未束縛の変数)は、説明だけである。
    try testing.expectEqual(@as(?u8, null), try rig.eval("foo"));
    try rig.expectLast("foo\n", &.{.{ .err, "unbound variable: foo\n" }});
    // リストの中の未束縛の変数は、そのリストの始まりに印を付ける(ADR-0066)。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 foo)"));
    try rig.expectLast("(+ 1 foo)\n", &.{.{ .err, "unbound variable: foo\n  1 | (+ 1 foo)\n      ^\n" }});
    // 前の入力が展開した呼び出しの誤りは、今の入力に印を付けず、説明の前置きの位置を残す。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(define (f x) (car x))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(f 5)"));
    try rig.expectLast("(f 5)\n", &.{.{ .err, "1:15: wrong type of argument to car 5\n" }});
}

test "the program's output, the values and the standard error keep the order they were written in" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(display \"a\") 1 (display \"b\") 2"));
    try rig.expectLast("(display \"a\") 1 (display \"b\") 2\n", &.{
        .{ .output, "a" }, .{ .value, "1\n" }, .{ .output, "b" }, .{ .value, "2\n" },
    });
    try testing.expectEqual(@as(?u8, null), try rig.eval("(begin (display \"out\") (write-string \"err\\n\" (current-error-port)) (display \"more\") (car 1))"));
    const parts = rig.hist.last().?.parts.items;
    try testing.expectEqual(@as(usize, 4), parts.len);
    try testing.expectEqual(Kind.output, parts[0].kind);
    try testing.expectEqualStrings("out", parts[0].text);
    try testing.expectEqual(Kind.stderr, parts[1].kind);
    try testing.expectEqualStrings("err\n", parts[1].text);
    try testing.expectEqualStrings("more", parts[2].text);
    // 誤りは、プログラムの出力のあとに来る。
    try testing.expectEqual(Kind.err, parts[3].kind);
}

test "an output to the standard error that does not fit stops the evaluation, and the message names the standard error and its size" {
    var rig: Rig = .{};
    try rig.start(.{ .output = 1 << 20, .stderr = recorder.piece_cost + 25 });
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(let loop () (write-string \"0123456789\" (current-error-port)) (loop))"));
    const parts = rig.hist.last().?.parts.items;
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqual(Kind.stderr, parts[0].kind);
    try testing.expectEqualStrings("01234567890123456789" ++ "01234", parts[0].text);
    try testing.expectEqual(Kind.err, parts[1].kind);
    const stderr_message = std.fmt.comptimePrint("the output to the standard error does not fit in {d} bytes; the evaluation was stopped\n", .{recorder.piece_cost + 25});
    try testing.expectEqualStrings(stderr_message, parts[1].text);
}

test "an output that does not fit stops the evaluation, keeps what fit, and says so; the session goes on" {
    var rig: Rig = .{};
    try rig.start(.{ .output = recorder.piece_cost + 25, .stderr = 1 << 20 });
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(let loop () (display \"0123456789\") (loop))"));
    const parts = rig.hist.last().?.parts.items;
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqualStrings("01234567890123456789" ++ "01234", parts[0].text);
    const message = std.fmt.comptimePrint("the output does not fit in {d} bytes; the evaluation was stopped\n", .{recorder.piece_cost + 25});
    try testing.expectEqualStrings(message, parts[1].text);
    // 止めた評価のあとも、セッションは続き、定義も使える。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 20 22)"));
    try rig.expectLast("(+ 20 22)\n", &.{.{ .value, "42\n" }});
}

test "what an evaluation wrote to the standard error is not shown again by the next evaluation" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(write-string \"first\\n\" (current-error-port))"));
    try rig.expectLast("(write-string \"first\\n\" (current-error-port))\n", &.{.{ .stderr, "first\n" }});
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 1)"));
    try rig.expectLast("(+ 1 1)\n", &.{.{ .value, "2\n" }});
}

test "exit ends the loop with the status from its argument, and what it wrote is kept in the history" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write) (scheme process-context))"));
    try testing.expectEqual(@as(?u8, 3), try rig.eval("(begin (display \"bye\") (exit 3))"));
    try rig.expectLast("(begin (display \"bye\") (exit 3))\n", &.{.{ .output, "bye" }});
    // 下位8ビットだけが終了ステータスになる。
    try testing.expectEqual(@as(?u8, 1), try rig.eval("(exit 257)"));
}

/// Runs the loop on the lines of `input` with a reader that reads them as they are, and returns the status.
fn loopOn(rig: *Rig, input: []const u8, file: ?*file_pane.FilePane) !u8 {
    return loopWith(rig, input, file, null);
}

/// Runs the loop as `loopOn` does, with `first` asked for before the first read ends.
/// 読み手は、入力が尽きると、終わりを返し続ける。要求は、最初の終わりで評価される。
fn loopWith(rig: *Rig, input: []const u8, file: ?*file_pane.FilePane, first: ?EvalRequest) !u8 {
    var in: std.Io.Reader = .fixed(input);
    var reader: lr.LineReader = .{ .dumb = .{ .in = &in } };
    defer reader.deinit();
    var scroll: usize = 5;
    var request: ?EvalRequest = first;
    var out: std.Io.Writer.Discarding = .init(&.{});
    const status = try readEvalLoop(testing.allocator, &reader, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, &scroll, file, &request, &out.writer, false, .{ .remake = rig.remake() });
    try testing.expect(request == null);
    // 案内を出すか、式を確定すると、履歴の欄は末尾へ戻る。
    try testing.expectEqual(@as(usize, 0), scroll);
    return status;
}

/// How many times the history has the notice about unsaved changes.
fn unsavedNotices(hist: *const history.History) usize {
    var n: usize = 0;
    for (hist.live()) |entry| {
        for (entry.parts.items) |part| {
            if (part.kind == .note and std.mem.eql(u8, part.text, unsaved_message ++ "\n")) n += 1;
        }
    }
    return n;
}

test "the loop ends at the end of the input, and with the status of exit, when the file has no changes" {
    var tf: TestFile = undefined;
    try tf.init("(a)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(+ 1 2)\n", &tf.pane));
    try testing.expectEqual(@as(usize, 0), unsavedNotices(&rig.hist));
    try testing.expectEqual(@as(u8, 4), try loopOn(&rig, "(import (scheme process-context))\n(exit 4)\n(+ 1 1)\n", &tf.pane));
    try testing.expectEqual(@as(usize, 0), unsavedNotices(&rig.hist));
}

test "with unsaved changes, the loop shows the notice once and ends at the next end of the input" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    _ = try tf.pane.editor.handleKey(.{ .insert = 'x' });
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 入力の終わりが2回来る(読み手は、尽きたあとも終わりを返す)。1回目で案内を出し、2回目で終わる。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "", &tf.pane));
    try testing.expectEqual(@as(usize, 1), unsavedNotices(&rig.hist));
}

test "with unsaved changes, exit shows the notice and keeps its status, and a line in between asks again" {
    var tf: TestFile = undefined;
    try tf.init("");
    defer tf.deinit();
    _ = try tf.pane.editor.handleKey(.{ .insert = 'x' });
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 3), try loopOn(&rig, "(import (scheme process-context))\n(exit 3)\n", &tf.pane));
    try testing.expectEqual(@as(usize, 1), unsavedNotices(&rig.hist));
    // `exit` のあとに行を確定すると、確認はやり直しになる。入力の終わりで、もう一度案内を出し、そのときの値
    // (入力の終わりの 0)で終わる。
    var again: Rig = .{};
    try again.start(roomy);
    defer again.deinit();
    try testing.expectEqual(@as(u8, 0), try loopOn(&again, "(import (scheme process-context))\n(exit 3)\n(+ 1 1)\n", &tf.pane));
    try testing.expectEqual(@as(usize, 2), unsavedNotices(&again.hist));
}

/// The text of the last part of the newest entry.
fn lastPart(hist: *const history.History) history.Part {
    const parts = hist.last().?.parts.items;
    return parts[parts.len - 1];
}

test "evaluating the whole file counts its places in the file, labels the entry with the name, and remembers the error" {
    var tf: TestFile = undefined;
    try tf.init("(define (f x)\n  (car x))\n(f 5)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    try testing.expectEqualStrings("; a.scm\n", rig.hist.last().?.input);
    const part = lastPart(&rig.hist);
    try testing.expectEqual(Kind.err, part.kind);
    // 位置は、ファイルの中の行と桁で、説明の前置きにファイルの名前が付く。
    try testing.expect(std.mem.startsWith(u8, part.text, "a.scm:2:3: "));
    try testing.expectEqual(file_pane.Location{ .line = 2, .column = 3 }, tf.pane.error_place.?);
    // 評価したのは欄のテキストで、ファイルは変わらず、変更の印も付かない。
    try testing.expect(!tf.pane.editor.isModified());
}

test "evaluating the form at the cursor counts its places from where it starts in the file" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n\n(car 5)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 1つ目の式。値が出て、組の入力は式の本文である。誤りの位置は無い。
    tf.pane.editor.setCursor(0);
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("(+ 1 2)\n", rig.hist.last().?.input);
    try testing.expectEqualStrings("3\n", lastPart(&rig.hist).text);
    try testing.expect(tf.pane.error_place == null);
    // 3 行目の式。位置は、ファイルの 3 行目から数える。
    tf.pane.editor.setCursor(10);
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("(car 5)\n", rig.hist.last().?.input);
    try testing.expectEqual(file_pane.Location{ .line = 3, .column = 1 }, tf.pane.error_place.?);
}

test "the form at the cursor is read without the #!fold-case before it, and the whole file with it" {
    var tf: TestFile = undefined;
    try tf.init("#!fold-case\n(define x 1)\nX\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 全体の評価では、`X` を `x` と読む。
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    try testing.expectEqualStrings("1\n", lastPart(&rig.hist).text);
    // 式だけの評価では、前の `#!fold-case` が効かず、`X` は別の名前である(手引きに書いた制約)。
    tf.pane.editor.setCursor(25);
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("X\n", rig.hist.last().?.input);
    try testing.expectEqualStrings("unbound variable: X\n", lastPart(&rig.hist).text);
}

test "a reader error in the file is remembered at the start of the form that is not closed" {
    var tf: TestFile = undefined;
    try tf.init("(define x 1)\n  (car x\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    try testing.expectEqual(Kind.err, lastPart(&rig.hist).kind);
    try testing.expectEqual(file_pane.Location{ .line = 2, .column = 3 }, tf.pane.error_place.?);
}

test "the entry of a form that is not closed does not get an empty line after the newline it ends with" {
    var tf: TestFile = undefined;
    try tf.init("(car 1\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("(car 1\n", rig.hist.last().?.input);
}

test "with no form at the cursor, the history says so and nothing is evaluated" {
    var tf: TestFile = undefined;
    try tf.init("  ; only a comment\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("no expression at the cursor in a.scm\n", lastPart(&rig.hist).text);
    try testing.expectEqual(@as(usize, 1), rig.hist.live().len);
}

test "an error in the input pane that was raised in the file is remembered, and one of the input itself forgets it" {
    var tf: TestFile = undefined;
    try tf.init("(define (f x)\n  (car x))\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    try testing.expect(tf.pane.error_place == null);
    // 入力欄の `(f 5)` の誤りは、ファイルの中の `(car x)` で起きる。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(f 5)\n", &tf.pane));
    try testing.expectEqual(file_pane.Location{ .line = 2, .column = 3 }, tf.pane.error_place.?);
    // 入力そのものの誤りは、ファイルの位置ではないので、覚えていた位置を消す。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(car 1)\n", &tf.pane));
    try testing.expect(tf.pane.error_place == null);
}

test "an evaluation of the editor pane after the unsaved notice asks again at the next Ctrl-D" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    _ = try tf.pane.editor.handleKey(.{ .insert = ' ' });
    tf.pane.focused = false;
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 入力欄で Ctrl-D(案内)、Ctrl-X Ctrl-E(式の評価)、Ctrl-D(もう一度案内)。そのあと入力が尽きて終わる。
    var script: lr.Script = .{ .bytes = "\x04\x18\x05\x04", .height = 24, .cols = 80 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var request: ?EvalRequest = null;
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .history = &rig.hist, .gpa = testing.allocator, .file = &tf.pane, .request = &request };
    defer pane.deinit();
    var none: std.Io.Reader = .fixed("");
    var reader: lr.LineReader = .{ .rich = .{ .editor = .init(testing.allocator), .terminal = pane.terminal(), .fallback = .{ .in = &none } } };
    defer reader.deinit();
    pane.editor = &reader.rich.editor;
    try testing.expectEqual(@as(u8, 0), try readEvalLoop(testing.allocator, &reader, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, &pane.scroll, &tf.pane, &request, &out.writer, false, .{}));
    try testing.expectEqual(@as(usize, 2), unsavedNotices(&rig.hist));
}

test "exit in the evaluated file ends the loop with its status, as exit in the input pane does" {
    var tf: TestFile = undefined;
    try tf.init("(import (scheme process-context))\n(exit 6)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 6), try loopWith(&rig, "", &tf.pane, .file));
}

test "an error message with no input makes an entry of its own, and does not join the entry before it" {
    var hist: history.History = .init(testing.allocator);
    defer hist.deinit();
    try hist.begin("(+ 1 2)\n");
    try hist.add(.value, "3\n");
    try showError(testing.allocator, &hist, "the line does not fit in {s}", .{"the input"});
    try testing.expectEqual(@as(usize, 2), hist.live().len);
    try testing.expectEqual(@as(usize, 1), hist.live()[0].parts.items.len);
    try testing.expectEqualStrings("", hist.live()[1].input);
    try testing.expectEqual(Kind.err, hist.live()[1].parts.items[0].kind);
    try testing.expectEqualStrings("the line does not fit in the input\n", hist.live()[1].parts.items[0].text);
}

test "Ctrl-X Ctrl-R makes the environment again and evaluates the whole file: earlier definitions are gone, (scheme base) stays" {
    var tf: TestFile = undefined;
    try tf.init("(define x 1)\n(define y (+ x 1))\n");
    defer tf.deinit();
    tf.pane.focused = false;
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 入力欄で定義した名前と、取り込んだライブラリ。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(define old 5)"));
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .fresh));
    // 作り直したことの案内と、ファイルの全体の評価の組が並ぶ。
    const live = rig.hist.live();
    const notice = live[live.len - 2];
    try testing.expectEqualStrings("the environment was made again\n", notice.parts.items[0].text);
    try testing.expectEqualStrings("; a.scm\n", live[live.len - 1].input);
    // ファイルの定義はあり、入力欄の定義と取り込みは無い。`(scheme base)` の名前は残る。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(list x y)"));
    try rig.expectLast("(list x y)\n", &.{.{ .value, "(1 2)\n" }});
    try testing.expectEqual(@as(?u8, null), try rig.eval("old"));
    try rig.expectLast("old\n", &.{.{ .err, "unbound variable: old\n" }});
    try testing.expectEqual(@as(?u8, null), try rig.eval("(display 1)"));
    try rig.expectLast("(display 1)\n", &.{.{ .err, "unbound variable: display\n  1 | (display 1)\n      ^\n" }});
    // 編集の欄のテキストは、そのままである。
    try testing.expectEqualStrings("(define x 1)\n(define y (+ x 1))\n", tf.pane.editor.text());
}

test "making the environment again keeps the lines of an expression that is still open" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(Session.Feed.more, try rig.session.feed("(define (f a)"));
    try testing.expectEqual(Session.Feed.more, try rig.session.feed("  (+ a"));
    try rig.remake().run(testing.allocator, &rig.session);
    try testing.expectEqualStrings("(define (f a)\n  (+ a\n", rig.session.pendingText());
    // 保留の続きを足せば、式は閉じて、評価できる。
    try testing.expectEqual(Session.Feed.ready, try rig.session.feed("1))"));
    try testing.expectEqual(@as(?u8, null), try evalAndShow(testing.allocator, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, .pending, false, .{}));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(f 2)"));
    try rig.expectLast("(f 2)\n", &.{.{ .value, "3\n" }});
}

test "without a way to make the session again, Ctrl-X Ctrl-R says so and keeps the definitions" {
    var tf: TestFile = undefined;
    try tf.init("(define x 1)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(define old 5)"));
    var in: std.Io.Reader = .fixed("");
    var reader: lr.LineReader = .{ .dumb = .{ .in = &in } };
    defer reader.deinit();
    var scroll: usize = 0;
    var request: ?EvalRequest = .fresh;
    var out: std.Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(u8, 0), try readEvalLoop(testing.allocator, &reader, &rig.session, &rig.hist, &rig.rec, &rig.sinks.value.writer, &scroll, &tf.pane, &request, &out.writer, false, .{}));
    // 案内を出し、全体の評価もしない(作り直したことにならないため)。
    var said = false;
    for (rig.hist.live()) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.input, "; a.scm\n"));
        for (entry.parts.items) |part| {
            if (std.mem.eql(u8, part.text, "the environment cannot be made again here\n")) said = true;
        }
    }
    try testing.expect(said);
    try testing.expectEqual(@as(?u8, null), try rig.eval("old"));
    try rig.expectLast("old\n", &.{.{ .value, "5\n" }});
}

test "when the session cannot be made again, it is left out of the cleanup, and nothing is freed twice or kept" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // 保留があれば、作り直しの前に写しを取る(1つ目の確保)。2つ目の確保(作り直しの中)で、メモリが尽きる。
    try testing.expectEqual(Session.Feed.more, try rig.session.feed("(define (f a)"));
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, rig.remake().run(failing.allocator(), &rig.session));
    try testing.expect(failing.has_induced_failure);
    // 持ち主は、作り直せなかったセッションを片付けない(`Rig.deinit` が `live` を見る)。漏れは `testing.allocator` が見る。
    try testing.expect(!rig.live);
}

test "an empty line, or one of spaces and tabs, with nothing pending adds no entry" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "\n \t\n(+ 1 2)\n", null));
    const live = rig.hist.live();
    try testing.expectEqual(@as(usize, 1), live.len);
    try testing.expectEqualStrings("(+ 1 2)\n", live[0].input);
    // 式の途中の空の行は、保留に入る(式を閉じない)。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "(+ 1\n\n2)\n", null));
    try rig.expectLast("(+ 1\n\n2)\n", &.{.{ .value, "3\n" }});
    // コメントだけの行は、これまでどおり評価する(組が足される)。
    try testing.expectEqual(@as(u8, 0), try loopOn(&rig, "; note\n", null));
    try testing.expectEqualStrings("; note\n", rig.hist.last().?.input);
}

test "an error of the reader in the input pane has the line of the input and a mark under its place" {
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 2) )"));
    const parts = rig.hist.last().?.parts.items;
    const err = parts[parts.len - 1];
    try testing.expectEqual(Kind.err, err.kind);
    // 閉じ括弧は、入力の 9 桁目である。
    try testing.expect(std.mem.endsWith(u8, err.text, "\n  1 | (+ 1 2) )\n              ^\n"));
    // 説明の文面は、これまでどおりである(位置の前置きは付けない)。
    try testing.expect(std.mem.startsWith(u8, err.text, rig.session.diagnostic()));
}

test "an error of the reader in the file of the editor pane has no mark, since the entry's input is not the file" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2) )\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .file));
    const parts = rig.hist.last().?.parts.items;
    const err = parts[parts.len - 1];
    try testing.expectEqual(Kind.err, err.kind);
    try testing.expectEqualStrings(rig.session.diagnostic(), err.text[0 .. err.text.len - 1]);
    // 位置は、Ctrl-X ` で移れるように覚えている。
    try testing.expect(tf.pane.error_place != null);
}

test "the entry of a form of several lines has its first line and ... as its input; a form of one line is as it was" {
    var tf: TestFile = undefined;
    try tf.init("(define (f x)\n  (* x x))\n(f 3)\n");
    defer tf.deinit();
    var rig: Rig = .{};
    try rig.start(roomy);
    defer rig.deinit();
    // カーソルは先頭(1つ目の式)にある。
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try testing.expectEqualStrings("(define (f x) ...\n", rig.hist.last().?.input);
    // 1行の式は、そのままである。
    tf.pane.editor.setCursor(tf.pane.editor.text().len - 2);
    try testing.expectEqual(@as(u8, 0), try loopWith(&rig, "", &tf.pane, .form));
    try rig.expectLast("(f 3)\n", &.{.{ .value, "9\n" }});
}

test "formLabel drops the spaces and tabs at the end of the first line before the ..." {
    const label = try formLabel(testing.allocator, "(define (g x) \t\n  x)\n");
    defer testing.allocator.free(label);
    try testing.expectEqualStrings("(define (g x) ...\n", label);
    // 改行で終わらない1行の式には、改行を足す。
    const one = try formLabel(testing.allocator, "(g 1)");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("(g 1)\n", one);
}

test "exitStatus keeps the low 8 bits of the exit code" {
    try testing.expectEqual(@as(u8, 3), exitStatus(3));
    try testing.expectEqual(@as(u8, 255), exitStatus(-1));
    try testing.expectEqual(@as(u8, 0), exitStatus(256));
}

/// A session whose program reads its console input from the input pane, on a scripted terminal of 24 rows (12b).
const InputRig = struct {
    buf: [64]u8 = undefined,
    input: ConsoleInput = undefined,
    rig: Rig = .{},
    script: lr.Script = undefined,
    out: std.Io.Writer.Allocating = undefined,
    pane: PaneTerminal = undefined,
    none: std.Io.Reader = .fixed(""),
    reader: lr.LineReader = undefined,

    /// `typing` は、端末に打つバイトである。`file` があれば、編集の欄を置く。
    fn start(self: *InputRig, typing: []const u8, file: ?*file_pane.FilePane) !void {
        self.input = .init(&self.buf);
        self.rig.console_in = &self.input.reader;
        try self.rig.start(roomy);
        self.script = .{ .bytes = typing, .height = 24, .cols = 80 };
        self.out = .init(testing.allocator);
        self.pane = .{ .inner = self.script.terminal(), .out = &self.out.writer, .history = &self.rig.hist, .gpa = testing.allocator, .file = file };
        self.reader = .{ .rich = .{ .editor = .init(testing.allocator), .terminal = self.pane.terminal(), .fallback = .{ .in = &self.none } } };
        self.pane.editor = &self.reader.rich.editor;
        self.input.attach(&self.reader, &self.pane, &self.rig.rec, &self.out.writer, self.rig.session.interruptRequest());
    }

    /// Feeds `line` and evaluates it, as `run` does, with the console input.
    fn eval(self: *InputRig, line: []const u8) !?u8 {
        try testing.expectEqual(Session.Feed.ready, try self.rig.session.feed(line));
        return evalAndShow(testing.allocator, &self.rig.session, &self.rig.hist, &self.rig.rec, &self.rig.sinks.value.writer, .pending, false, .{ .console = &self.input });
    }

    fn deinit(self: *InputRig) void {
        self.input.deinit(testing.allocator);
        self.reader.deinit();
        self.pane.deinit();
        self.out.deinit();
        self.rig.deinit();
    }
};

test "a read of the program takes a line typed in the input pane, and the line is kept in the history" {
    var r: InputRig = .{};
    try r.start("(1 2 3)\r", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme write) (scheme read))"));
    // 出力の語は、組の入力に現れないよう、綴りを分けて作る。
    try testing.expectEqual(@as(?u8, null), try r.eval("(begin (display (string-append \"na\" \"me? \")) (read))"));
    try r.rig.expectLast("(begin (display (string-append \"na\" \"me? \")) (read))\n", &.{
        .{ .output, "name? " },
        .{ .typed, "(1 2 3)\n" },
        .{ .value, "(1 2 3)\n" },
    });
    // 読み取りの間、入力欄は読み取りのプロンプトを描き、打った文字が見える。描く前に、それまでの出力が履歴に出ている。
    const drawn = r.out.written();
    const at = std.mem.indexOf(u8, drawn, program_prompt ++ "(1 2 3)") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, drawn[0..at], "name? ") != null);
    // 評価のあとの描画で、読んだ行は、履歴の欄に `< ` の印で描かれる。描画は入力欄を消すので、この行は履歴の欄のものである。
    const before = r.out.written().len;
    r.pane.repaint();
    const frame = r.out.written()[before..];
    try testing.expect(std.mem.indexOf(u8, frame, "< (1 2 3)") != null);
}

test "read-line takes the line, read-char waits for a whole line and leaves the rest for the next read" {
    var r: InputRig = .{};
    try r.start("abc\rxyz\r", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme write))"));
    // 1行目の最初の文字を読み、残りの "bc" と改行は、次の read-line が読む。2行目は、その次の read-line が読む。
    try testing.expectEqual(@as(?u8, null), try r.eval("(list (read-char) (read-line) (read-line))"));
    try r.rig.expectLast("(list (read-char) (read-line) (read-line))\n", &.{
        .{ .typed, "abc\nxyz\n" },
        .{ .value, "(#\\a \"bc\" \"xyz\")\n" },
    });
}

test "what the program left unread is dropped when the evaluation ends, so the next read takes a new line" {
    var r: InputRig = .{};
    try r.start("(1 2 3)\rnext\r", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme read))"));
    // `read` は、データの後ろの改行を読み残す。
    try testing.expectEqual(@as(?u8, null), try r.eval("(read)"));
    // 読み残しを捨てるので、次の評価の read-line は、空の行でなく、入力欄で打つ次の行を読む。
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "next\n" }, .{ .value, "\"next\"\n" } });
}

test "a line longer than the buffer of the reader is read whole, and its unread rest is dropped as well" {
    var r: InputRig = .{};
    const long: [150]u8 = @splat('a');
    try r.start(long ++ "\r" ++ long ++ "\rnext\r", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    // 読み手のバッファ(64 バイト)より長い行も、続けて読めば全体を読める。
    try testing.expectEqual(@as(?u8, null), try r.eval("(list (read-char) (string-length (read-line)))"));
    try r.rig.expectLast("(list (read-char) (string-length (read-line)))\n", &.{ .{ .typed, long ++ "\n" }, .{ .value, "(#\\a 149)\n" } });
    // 1文字だけ読んだ評価のあと、バッファに入りきらなかった行の残りも捨てる。
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-char)"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "next\n" }, .{ .value, "\"next\"\n" } });
}

test "Ctrl-D on an empty input line is the end for the rest of the evaluation, and the next evaluation reads again" {
    var r: InputRig = .{};
    try r.start("\x04" ++ "again\r", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    // 同じ評価の2つ目の読み取りも、入力欄で読まずに、入力の終わりを受け取る。
    try testing.expectEqual(@as(?u8, null), try r.eval("(list (eof-object? (read-line)) (eof-object? (read-line)))"));
    try r.rig.expectLast("(list (eof-object? (read-line)) (eof-object? (read-line)))\n", &.{.{ .value, "(#t #t)\n" }});
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "again\n" }, .{ .value, "\"again\"\n" } });
}

test "Ctrl-C in the input pane while the program reads stops the evaluation, and keeps the definitions" {
    var r: InputRig = .{};
    try r.start("ab\x03", null);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme write))"));
    // 中断されなければ、読み取りの結果を書いて、`after` まで進む。
    try testing.expectEqual(@as(?u8, null), try r.eval("(define kept 1) (write (read-line)) (display \"after\")"));
    const entry = r.rig.hist.last().?;
    try testing.expectEqual(Kind.note, entry.parts.items[entry.parts.items.len - 1].kind);
    try testing.expectEqualStrings("interrupted\n", entry.parts.items[entry.parts.items.len - 1].text);
    for (entry.parts.items) |part| try testing.expect(part.kind != .output);
    // 要求は降り、定義は残る。
    try testing.expect(!r.rig.session.interruptRequest().load(.monotonic));
    try testing.expectEqual(@as(?u8, null), try r.eval("kept"));
    try r.rig.expectLast("kept\n", &.{.{ .value, "1\n" }});
}

test "read and read-string take the end at once from one Ctrl-D, without another line" {
    // `read` と `read-string` は、1回の呼び出しの中で2回、読み手を足す。2回目が入力欄で読めば、`xyz` を読む。
    for ([_][]const u8{ "(eof-object? (read))", "(eof-object? (read-string 3))" }) |source| {
        var r: InputRig = .{};
        try r.start("\x04" ++ "xyz\r", null);
        defer r.deinit();
        try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme read))"));
        try testing.expectEqual(@as(?u8, null), try r.eval(source));
        const entry = r.rig.hist.last().?;
        try testing.expectEqual(@as(usize, 1), entry.parts.items.len);
        try testing.expectEqualStrings("#t\n", entry.parts.items[0].text);
    }
}

test "read and read-string stop at once on Ctrl-C, without another line" {
    for ([_][]const u8{ "(write (read))", "(write (read-string 3))" }) |source| {
        var r: InputRig = .{};
        try r.start("ab\x03" ++ "xyz\r", null);
        defer r.deinit();
        try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base) (scheme write) (scheme read))"));
        try testing.expectEqual(@as(?u8, null), try r.eval(source));
        // 中断のあとに、入力欄でもう1行を読まない(読めば、`xyz` が読んだ行として残る)。
        const entry = r.rig.hist.last().?;
        try testing.expectEqual(@as(usize, 1), entry.parts.items.len);
        try testing.expectEqual(Kind.note, entry.parts.items[0].kind);
        try testing.expectEqualStrings("interrupted\n", entry.parts.items[0].text);
    }
}

test "while the program reads, Ctrl-X o and Ctrl-X ` keep the keys in the input pane, and the evaluation keys ask for nothing" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    tf.pane.focused = false;
    tf.pane.error_place = .{ .line = 1, .column = 1 };
    var r: InputRig = .{};
    // Ctrl-X o、Ctrl-X `、Ctrl-X Ctrl-E、Ctrl-X Ctrl-B のあとに `abc` と Enter。どれかで編集の欄へ移れば、`abc` は
    // ファイルに入り、評価の要求が出れば、読み取りは入力の終わりで終わる。
    try r.start("\x18o\x18`\x18\x05\x18\x02abc\r", &tf.pane);
    defer r.deinit();
    var slot: ?EvalRequest = null;
    r.pane.request = &slot;
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "abc\n" }, .{ .value, "\"abc\"\n" } });
    try testing.expectEqualStrings("(+ 1 2)\n", tf.pane.editor.text());
    try testing.expect(!tf.pane.focused);
    try testing.expect(slot == null);
    // 読み取りのあとは、評価の要求の置き場所が戻り、編集の欄へ移るキーも効く。
    try testing.expect(r.pane.request == &slot);
    try testing.expect(!r.pane.reading);
}

test "a line typed for the program scrolls the history back to its end" {
    var r: InputRig = .{};
    // PageUp で上へスクロールしてから、行を打つ。
    try r.start("\x1b[5~x\r", null);
    defer r.deinit();
    for (0..100) |_| {
        try r.rig.hist.begin("1\n");
        try r.rig.hist.add(.value, "1\n");
    }
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "x\n" }, .{ .value, "\"x\"\n" } });
    try testing.expectEqual(@as(usize, 0), r.pane.scroll);
}

test "the line being typed that an evaluation of the editor pane put aside stays aside while the program reads" {
    var r: InputRig = .{};
    try r.start("x\r", null);
    defer r.deinit();
    try r.pane.restore.appendSlice(testing.allocator, "draft");
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    // 書きかけの行は、プログラムの入力に混ざらず、次の式の読み始めのために残る。
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "x\n" }, .{ .value, "\"x\"\n" } });
    try testing.expectEqualStrings("draft", r.pane.restore.items);
}

test "while the program reads, Enter takes the line as it is and Tab does not ask the session for names" {
    var r: InputRig = .{};
    // 閉じていない括弧の行も、Enter で確定する。Tab は補完を問い合わせない(問い合わせれば、候補の一覧を描く)。
    try r.start("(car\t\r", null);
    defer r.deinit();
    var query: CountQuery = .{};
    r.pane.query = .{ .ctx = &query, .func = CountQuery.names };
    r.reader.setComplete(.{ .ctx = &query, .func = CountQuery.names });
    // 式の完結判定は、いつも「閉じていない」と答える。問い合わせれば、Enter は確定せずに改行を入れる。
    var open: AlwaysOpen = .{};
    r.reader.setIncomplete(.{ .ctx = &open, .func = AlwaysOpen.isIncomplete });
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "(car\t\n" }, .{ .value, "\"(car\\t\"\n" } });
    try testing.expectEqual(@as(usize, 0), query.asked);
    try testing.expectEqual(@as(usize, 0), open.asked);
    // 読み取りのあとは、欄の問い合わせと補完と完結判定が戻る。
    try testing.expect(r.pane.query != null);
    try testing.expect(r.reader.rich.editor.complete != null);
    try testing.expect(r.reader.rich.editor.incomplete != null);
}

/// A check of completeness for the tests that always says the text is open, and counts how often it is asked.
const AlwaysOpen = struct {
    asked: usize = 0,

    fn isIncomplete(ctx: *anyopaque, text: []const u8) bool {
        _ = text;
        const self: *AlwaysOpen = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return true;
    }
};

test "while the program reads, the keys go to the input pane even when the editor pane had them, and come back after" {
    var tf: TestFile = undefined;
    try tf.init("(+ 1 2)\n");
    defer tf.deinit();
    tf.pane.focused = true;
    var r: InputRig = .{};
    try r.start("typed\r", &tf.pane);
    defer r.deinit();
    try testing.expectEqual(@as(?u8, null), try r.eval("(import (scheme base))"));
    try testing.expectEqual(@as(?u8, null), try r.eval("(read-line)"));
    try r.rig.expectLast("(read-line)\n", &.{ .{ .typed, "typed\n" }, .{ .value, "\"typed\"\n" } });
    // 編集の欄のテキストは変わらず、焦点は戻る。
    try testing.expectEqualStrings("(+ 1 2)\n", tf.pane.editor.text());
    try testing.expect(tf.pane.focused);
}
