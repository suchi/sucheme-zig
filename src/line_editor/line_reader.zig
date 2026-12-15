//! Line reader of the REPL: the plain reader and the editing reader.
//!
//! REPL が1行ずつ読む入口(7j、ADR-0014、ADR-0049)。`LineReader` は2つの形を持つ。
//!
//! - `dumb`: これまでの素朴な読み取り。プロンプトを書き、改行までを読む。端末でない入力
//!   (パイプ、ファイル)はこちらである。
//! - `rich`: 端末の生モードで1バイトずつ読み、Emacs の標準のキー割り当てで1行を編集する。
//!   入力と出力の両方が端末(POSIX の端末、または Windows のコンソール)のときに使う。
//!
//! 完結判定(`sucheme.isIncomplete`)の呼び出しは、どちらの形でも REPL が持つ。`dumb` は1行を
//! 返し、式が閉じていないときは、REPL が継続行のプロンプトで次の行を読む。
//!
//! `rich` の編集バッファは複数行である(7m)。`Enter` で式が閉じていないときは、バッファに改行を
//! 挿入して編集を続け、確定した前の行にもカーソルで戻れる。閉じたかどうかは、REPL が渡す
//! 判定(`Incomplete`、`LineReader.setIncomplete`)に問い合わせる。判定は REPL が `repl` の保留に
//! 使うのと同じ関数(`sucheme.isIncomplete`)を、同じ形(全体と末尾の改行)で呼ぶ。判定を渡さない
//! ときは、`Enter` はいつも行を確定し、`dumb` と同じく REPL が続きを読む。返す `Result.line` は、
//! 閉じた式の全体で、論理行の間に `\n` を含みうる。末尾にも `\n` が残りうる(空の最終行を残したまま
//! `Enter` で確定したとき。`(a` の `Enter` のあとに、1行目へ戻って `)` を打つ、など)。REPL は、`dumb` の1行と
//! 同じに保留へ足し、`isIncomplete` を呼ぶ。判定が同じなので、閉じていないと返ることは無い。
//!
//! 生モードは、1行を読む間だけ有効にする。評価の間は元の端末の設定に戻すので、プログラムの
//! 出力と `read` は、これまでどおりの端末で動く。評価中の `Ctrl-C` は `SIGINT`(Windows は
//! コンソールの制御イベント)になる。`src/main.zig` が、評価の間だけ `eval_interrupt` のハンドラを
//! 入れ、評価だけを止める(ADR-0057)。
//!
//! 単独の `ESC` に時間切れを置かない。`ESC` は、次のキーと組で `Alt` の列として読む
//! (`ESC b` は `Alt-B` と同じ)。Emacs の `ESC` の前置と同じ振る舞いである。
//! Why: 時間切れには、入力を待つ時間を区切る OS の呼び出しが要り、それは 7h の境界
//! (`term_posix.zig`)の外になる。核の割り当てには、単独の `Esc` を使うキーが無い。

const std = @import("std");
const Allocator = std.mem.Allocator;

const keys = @import("keys.zig");
const Key = keys.Key;
const buffer = @import("buffer.zig");
const Buffer = buffer.Buffer;
const kill_ring = @import("kill_ring.zig");
const KillRing = kill_ring.KillRing;
const undo_mod = @import("undo.zig");
const UndoStack = undo_mod.UndoStack;
const history_mod = @import("history.zig");
const History = history_mod.History;
const history_file = @import("history_file.zig");
const parens = @import("parens.zig");
const complete_mod = @import("complete.zig");
const render = @import("render.zig");
const term_posix = @import("term_posix.zig");
const term_windows = @import("term_windows.zig");
const builtin = @import("builtin");

/// What one call of `read` gives.
pub const Result = union(enum) {
    /// `dumb` では、改行を除いた1行。`rich` では、閉じた式の全体で、論理行の間と、末尾にも `\n` を
    /// 含みうる(空の最終行を残したまま `Enter` で確定したとき)。
    /// 次の `read` まで有効である。
    line: []const u8,
    /// 入力の終わり(`dumb` で入力が尽きた、`rich` で空の行の `Ctrl-D`)。
    end,
    /// `Ctrl-C` で、編集中の行が捨てられた。REPL は保留も捨てて、新しいプロンプトに戻る。
    interrupted,
    /// 行が読み取りの上限に収まらず、読み飛ばした(`dumb` だけ)。
    too_long,
};

pub const ReadError = std.Io.Reader.Error || std.Io.Writer.Error || Allocator.Error;

/// The most bytes one bracketed paste can bring into the line. 超えた貼り付けは、全体を捨てる。
///
/// Why: REPL と TUI は、保留の入力を、確定の改行を含めて 64 KiB(`Session.max_input`、`src/main.zig` の
/// `max_line`)までしか受けない。貼り付けだけの行が評価できるよう、改行の 1 バイトを引いた。それより長い
/// 貼り付けは、入れても評価できないので、溜めない。行にほかの文字や続きの行があるときは、この上限に
/// 収まっても、評価の上限を超えることがある(そのときは、REPL と TUI が上限の誤りを出す)。
pub const max_paste: usize = 64 * 1024 - 1;

/// The plain reader: writes the prompt and reads up to the newline.
pub const Dumb = struct {
    in: *std.Io.Reader,
    /// 長すぎる行を読み飛ばす途中で入力が尽きた。次の `read` は、プロンプトを書かずに終わる。
    ended: bool = false,

    pub fn read(self: *Dumb, out: *std.Io.Writer, prompt: []const u8) ReadError!Result {
        if (self.ended) return .end;
        try out.writeAll(prompt);
        try out.flush();
        const line = self.in.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                // 続きを読んでも、その行の残りは使えない。改行まで捨てる。
                _ = self.in.discardDelimiterInclusive('\n') catch |d| switch (d) {
                    error.EndOfStream => self.ended = true,
                    error.ReadFailed => return error.ReadFailed,
                };
                return .too_long;
            },
            error.ReadFailed => return error.ReadFailed,
        } orelse return .end;
        return .{ .line = line };
    }
};

/// What `Terminal.readByte` can fail with besides the end of input.
pub const ReadByteError = error{
    ReadFailed,
    /// 端末の大きさが変わった。バイトは読んでいない。
    Resized,
};

/// The terminal under the editing reader. 生モードの出入り、1バイトの読み取り、幅を受け持つ。
///
/// 本物の端末(`OsTerminal`)と、テストの台本の端末の、2つの実装がある。
pub const Terminal = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// 生モードに入る。入れなければ `error.Unavailable` を返し、呼び出し側は `dumb` で読む。
        begin: *const fn (ctx: *anyopaque) error{Unavailable}!void,
        /// 生モードを出る。
        finish: *const fn (ctx: *anyopaque) void,
        /// 1バイトを読む。入力の終わりは null である。`error.Resized` は、端末の大きさが変わったことを
        /// 伝える(バイトは読んでいない)。受けた読み手は、描画の状態を捨てて描き直し、読み続ける。
        readByte: *const fn (ctx: *anyopaque) ReadByteError!?u8,
        /// 端末の桁数。
        columns: *const fn (ctx: *anyopaque) usize,
        /// 端末の高さ(行数)。分からないときは null で、呼び出し側は高さを仮定せずにこれまでどおり描く。
        /// 問い合わせのたびに OS に尋ねる(端末の大きさは描画の間に変わりうる)。
        rows: *const fn (ctx: *anyopaque) ?usize,
    };

    pub fn begin(self: Terminal) error{Unavailable}!void {
        return self.vtable.begin(self.ctx);
    }
    pub fn finish(self: Terminal) void {
        self.vtable.finish(self.ctx);
    }
    /// 公開するのは、端末を包む部品(TUI)が、中の端末の `Resized` を受けて、包んだ側へ渡すためである。
    pub fn readByte(self: Terminal) ReadByteError!?u8 {
        return self.vtable.readByte(self.ctx);
    }
    pub fn columns(self: Terminal) usize {
        return self.vtable.columns(self.ctx);
    }
    /// 描画のたびに、窓の高さを尋ねる(9c-2)。
    pub fn rows(self: Terminal) ?usize {
        return self.vtable.rows(self.ctx);
    }
};

/// The OS-specific terminal module: `term_windows` on Windows, `term_posix` elsewhere.
///
/// Why: 2つのモジュールは、同じ形の境界(`RawMode`、`columns`、`rows`、`default_columns`)を持つ。違いは
/// `RawMode.enter` の引数だけで、Windows は入力と出力のハンドルを取る。
pub const term_os = if (builtin.os.tag == .windows) term_windows else term_posix;

/// The terminal behind stdin and stdout (a POSIX terminal, or a Windows console).
pub const OsTerminal = struct {
    /// REPL の標準入力の読み手。評価中のプログラムの `read` がここに読み溜めたバイトを、
    /// 端末から読む前に使う(先に打たれた入力を失わないため)。
    in: *std.Io.Reader,
    in_fd: std.posix.fd_t,
    out_fd: std.posix.fd_t,
    raw: ?term_os.RawMode = null,
    /// 真なら、入力を待つあいだ `watch_interval_ms` ごとに端末の大きさを見て、変わったら
    /// `error.Resized` で読み取りから戻る(TUI。スライス 10b)。偽なら、これまでどおり、入力が来るまで待つ。
    watch_size: bool = false,
    /// 最後に見た大きさ(高さ、幅)。`begin` が取り、変化を見つけるたびに取り直す。
    last_size: [2]usize = .{ 0, 0 },

    /// How often the size is looked at while waiting for input, in milliseconds.
    ///
    /// Why: 信号(`SIGWINCH`)やコンソールのイベントを使わず、待ち時間つきで入力を待って、時間が切れるたびに
    /// 大きさを比べる。どの OS でも同じ形で、台本の端末でも試せる。代償は、変化に気づくまでの最大の遅れと、
    /// 待っている間の毎秒 10 回の起床である。
    pub const watch_interval_ms = 100;

    fn currentSize(self: *const OsTerminal) [2]usize {
        return .{ term_os.rows(self.out_fd) orelse 0, term_os.columns(self.out_fd) orelse 0 };
    }

    pub fn terminal(self: *OsTerminal) Terminal {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Terminal.VTable = .{
        .begin = beginFn,
        .finish = finishFn,
        .readByte = readByteFn,
        .columns = columnsFn,
        .rows = rowsFn,
    };

    fn beginFn(ctx: *anyopaque) error{Unavailable}!void {
        const self: *OsTerminal = @ptrCast(@alignCast(ctx));
        self.raw = (if (builtin.os.tag == .windows)
            term_os.RawMode.enter(self.in_fd, self.out_fd)
        else
            term_os.RawMode.enter(self.in_fd)) catch return error.Unavailable;
        // 括弧つき貼り付け(9d)。戻すのは `RawMode.leave`、信号、panic の復元で、生モードと同じ経路である。
        self.raw.?.enableBracketedPaste(self.out_fd);
        if (self.watch_size) {
            self.last_size = self.currentSize();
            // 読み始めには、包む側が画面の全体を描くので、評価の間に止まって再開した印は、ここで捨てる
            // (残すと、最初の待ちで、もう1回描き直す)。
            _ = term_os.takeResumed();
        }
    }

    fn finishFn(ctx: *anyopaque) void {
        const self: *OsTerminal = @ptrCast(@alignCast(ctx));
        if (self.raw) |*r| r.leave();
        self.raw = null;
    }

    fn readByteFn(ctx: *anyopaque) ReadByteError!?u8 {
        const self: *OsTerminal = @ptrCast(@alignCast(ctx));
        if (self.in.bufferedLen() > 0) {
            const b = self.in.buffered()[0];
            self.in.toss(1);
            return b;
        }
        const raw = &(self.raw orelse return null);
        if (self.watch_size) {
            while (true) {
                const ready = term_os.waitReadable(self.in_fd, watch_interval_ms);
                // Why: 止まって再開したあと(`SIGTSTP`。スライス 11f)は、止まっている間にシェルが画面に書いたので、
                // 大きさが同じでも、全体を描き直す。待ちの結果より先に見るのは、入力が溜まっていても、描き直しを
                // 先にするためである。待ちの中で再開しても、`std.posix.poll` は中断(`EINTR`)で戻らずに待ち直す
                // ので、描き直しは、最大で `watch_interval_ms` 遅れる。
                if (term_os.takeResumed()) return error.Resized;
                if (ready) break;
                const now = self.currentSize();
                if (now[0] != self.last_size[0] or now[1] != self.last_size[1]) {
                    self.last_size = now;
                    return error.Resized;
                }
            }
        }
        // Why: 1バイトずつ読む。`Enter` のあとに続けて届いたバイト(貼り付けた複数の行)を、
        // ここに読み溜めずに端末に残すと、評価中のプログラムの `read` が、その続きを読める。
        var b: [1]u8 = undefined;
        const n = raw.read(&b) catch |e| switch (e) {
            // 端末が切れた。入力の終わりとして扱う(`term_posix.ReadError` の約束)。
            error.InputOutput => return null,
            error.Unexpected => return error.ReadFailed,
        };
        if (n == 0) return null;
        return b[0];
    }

    fn columnsFn(ctx: *anyopaque) usize {
        const self: *OsTerminal = @ptrCast(@alignCast(ctx));
        return term_os.columns(self.out_fd) orelse term_os.default_columns;
    }

    fn rowsFn(ctx: *anyopaque) ?usize {
        const self: *OsTerminal = @ptrCast(@alignCast(ctx));
        const h = term_os.rows(self.out_fd) orelse return null;
        return h;
    }
};

/// The check the editor asks on `Enter`: is the text typed so far an unfinished expression?
///
/// REPL が `sucheme.isIncomplete` を包んで渡す。`text` は、REPL が保留に持つ形と同じ、編集中の
/// 全体と末尾の改行である。確保などで判定できなかったときは、偽(閉じたとみなす)を返す。
/// そのとき行は確定し、REPL が同じ判定を行って、エラーを出す。
pub const Incomplete = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, text: []const u8) bool,

    fn isIncomplete(self: Incomplete, text: []const u8) bool {
        return self.func(self.ctx, text);
    }
};

/// The query the editor asks on `Tab`: the names, starting with `prefix`, that complete a word (9b-2).
///
/// REPL が `Interpreter.boundNames` を包んで渡す。返すのは、`alloc` で確保した一覧で、呼び出し側が
/// 解放する。名前の文字列は、次の評価(の GC)までしか有効でない。編集の間は評価が走らないので、
/// 行編集は、問い合わせの直後に使い、すぐ捨てる(評価をはさんで持たない)。確保に失敗したときは、
/// `error.OutOfMemory` を返す。
pub const Complete = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8,

    fn names(self: Complete, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        return self.func(self.ctx, alloc, prefix);
    }
};

/// Where `Editor` saves its history: the file, and the `std.Io` to reach it.
pub const HistoryStore = struct {
    io: std.Io,
    path: []const u8,
};

/// The editing state that lives across lines: the history and the kill ring.
pub const Editor = struct {
    gpa: Allocator,
    history: History,
    kill: KillRing,
    buf: Buffer,
    undo: UndoStack,
    /// 1行の間だけの状態。`read` の中で作って捨てる。
    browser: ?history_mod.Browser = null,
    search: ?history_mod.Search = null,
    view: render.State = .{},
    /// `Enter` で、式が閉じたかを問い合わせる。null なら、いつも行を確定する。
    incomplete: ?Incomplete = null,
    /// 2行目以降の論理行のプロンプト。
    continuation_prompt: []const u8 = "... ",
    /// 上下の移動を続けるあいだ保つ列(文字数)。ほかのキーで捨てる。
    goal_col: ?usize = null,
    /// 履歴の保存先(7n)。null なら保存しない。
    store: ?HistoryStore = null,
    /// 括弧つき貼り付けの本文の途中か(9d)。1行の間だけの状態で、`read` の頭で戻す。
    pasting: bool = false,
    /// 貼り付けの本文。終わりの印で、1回でバッファに入れる(描画も1回で済む)。
    paste_text: std.ArrayList(u8) = .empty,
    /// 直前の貼り付けの文字が `CR` だった。続く `LF` は、同じ改行の一部として捨てる。
    paste_cr: bool = false,
    /// 貼り付けの本文の上限(バイト)。`max_paste` で、試験が小さくする。
    paste_limit: usize = max_paste,
    /// 貼り付けの本文が上限を超えた。終わりの印で、何も入れずに捨てる。
    paste_overflow: bool = false,
    /// `Tab` で、候補を問い合わせる(9b-2)。null なら、`Tab` はいつも文字として入る。
    complete: ?Complete = null,
    /// 直前のキーが、補完の `Tab` だった。続けて `Tab` を押して、補う文字が無いとき、候補を一覧する。
    /// ほかのキーで偽に戻る。
    tab_streak: bool = false,
    /// 一覧する候補(`handleTab` が置き、`read` が書いて解放する)。名前は、次の評価まで有効である。
    listing: ?[]const []const u8 = null,

    pub fn init(gpa: Allocator) Editor {
        return .{
            .gpa = gpa,
            .history = .init(gpa, history_mod.default_max_items),
            .kill = .init(gpa, kill_ring.default_max_entries),
            .buf = .init(gpa),
            .undo = .init(gpa, undo_mod.default_max_entries),
        };
    }

    pub fn deinit(self: *Editor) void {
        self.endSearch();
        if (self.browser) |*b| b.deinit();
        self.paste_text.deinit(self.gpa);
        self.dropListing();
        self.undo.deinit();
        self.buf.deinit();
        self.kill.deinit();
        self.history.deinit();
        self.* = undefined;
    }

    /// Records one closed expression in the history. 行を改行でつないだ全体を1項目にする。
    ///
    /// 保存先があれば、記録した項目を1つだけファイルへ追記する(失敗は無視する)。
    pub fn addHistory(self: *Editor, text: []const u8) Allocator.Error!void {
        if (!try self.history.add(text)) return;
        if (self.store) |s| history_file.append(self.gpa, s.io, s.path, self.history.get(self.history.len() - 1));
    }

    /// Loads the history file at `path` and saves the entries recorded from now on to it (7n).
    /// `path` は、このエディタより長く生きるものを渡す(複製しない)。
    pub fn attachHistoryFile(self: *Editor, io: std.Io, path: []const u8) Allocator.Error!void {
        try history_file.load(self.gpa, io, path, &self.history);
        self.store = .{ .io = io, .path = path };
    }

    /// Reads one line from `term`, which is already in raw mode, drawing on `out`.
    pub fn read(self: *Editor, term: Terminal, out: *std.Io.Writer, prompt: []const u8) (ReadError || error{ReadFailed})!Result {
        try self.setText("");
        self.kill.breakChain();
        self.view = .{};
        self.goal_col = null;
        self.pasting = false;
        self.paste_text.clearRetainingCapacity();
        self.paste_cr = false;
        self.paste_overflow = false;
        self.tab_streak = false;
        self.dropListing();
        self.browser = .init(self.gpa, &self.history);
        defer {
            self.endSearch();
            if (self.browser) |*b| b.deinit();
            self.browser = null;
        }
        // 解読の途中のバイト。`keys.decode` は、`max_csi_len` を超える前に必ず決着する。
        var pending: [keys.max_csi_len]u8 = undefined;
        var n: usize = 0;
        try self.draw(term, out, prompt, true);
        while (true) {
            const byte = (term.readByte() catch |e| switch (e) {
                error.ReadFailed => return error.ReadFailed,
                // 端末の大きさが変わった。端末を包んだ側が画面を作り直し、描く位置を決め直している。
                // 前回の描画の状態(カーソルの行、窓の先頭)は、もう当たらないので捨てて、描き直す。
                error.Resized => {
                    self.view = .{};
                    try self.draw(term, out, prompt, true);
                    continue;
                },
            }) orelse {
                // 入力が尽きた(端末が切れた)。編集中の行は捨てて終わる。
                return .end;
            };
            pending[n] = byte;
            n += 1;
            while (n > 0) {
                // 貼り付けの本文が `ESC O` で終わると、続く終わりの印の `ESC` まで、`ESC O ESC` の
                // 3バイトの不明な列として解読が消費する。終わりの印が消えて、貼り付けが終わらなくなる。
                // 本文の `ESC O` は使わない(どのみち捨てる)ので、2バイトだけ捨てて、`ESC` を残す。
                if (self.pasting and n >= 3 and pending[0] == 0x1B and pending[1] == 'O' and pending[2] == 0x1B) {
                    shift(&pending, &n, 2);
                    continue;
                }
                switch (keys.decode(pending[0..n])) {
                    .need_more => break,
                    .invalid => |k| shift(&pending, &n, k),
                    .key => |d| {
                        shift(&pending, &n, d.consumed);
                        switch (try self.handleKey(d.key)) {
                            .none => {},
                            .redraw => try self.draw(term, out, prompt, true),
                            .ring => {
                                try self.draw(term, out, prompt, true);
                                try out.writeAll(bell);
                                try out.flush();
                            },
                            .list => try self.writeListing(term, out, prompt),
                            .accept => {
                                self.buf.moveToEnd();
                                try self.draw(term, out, prompt, false);
                                try out.writeAll("\n");
                                try out.flush();
                                return .{ .line = self.buf.text() };
                            },
                            .end => return .end,
                            .interrupt => {
                                self.endSearch();
                                self.buf.moveToEnd();
                                try self.draw(term, out, prompt, false);
                                try out.writeAll("^C\n");
                                try out.flush();
                                return .interrupted;
                            },
                        }
                    },
                }
            }
        }
    }

    /// `ring` は、描き直してから端末のベルを鳴らす(上限を超えて捨てた貼り付け)。
    const Action = enum { none, redraw, ring, list, accept, end, interrupt };

    /// The bell (BEL). 画面には何も描かず、端末が音か点滅で知らせる。
    const bell = "\x07";

    fn dropListing(self: *Editor) void {
        if (self.listing) |l| self.gpa.free(l);
        self.listing = null;
    }

    /// 候補の一覧を、編集中の行の下に書き、行を描き直す(9b-2)。
    ///
    /// 編集の行を、カーソルを末尾に置いて全体を描き(確定と同じ形)、改行してから一覧を書く。そのあと、
    /// 前回の描画の状態を捨てて、カーソルを戻して描き直す。窓の描画(9c-2)でも、一覧の前に全体が
    /// 一度書かれるので、一覧の上の行は重複しない。
    fn writeListing(self: *Editor, term: Terminal, out: *std.Io.Writer, prompt: []const u8) std.Io.Writer.Error!void {
        const names = self.listing orelse return;
        defer self.dropListing();
        const cursor = self.buf.cursor;
        self.buf.moveToEnd();
        try self.draw(term, out, prompt, false);
        try out.writeAll("\n");
        try complete_mod.writeList(out, names, term.columns(), term.rows());
        self.buf.setCursor(cursor) catch {};
        self.view = .{};
        try self.draw(term, out, prompt, true);
    }

    /// `Tab`: カーソルの直前の語を、最上位の束縛名で補う(9b-2)。
    ///
    /// 補えるのは、候補の共通の接頭辞が語より長いときで、その差を挿入する。補えず、候補が複数あり、
    /// 直前のキーも補完の `Tab` だったときは、候補を一覧する。語が無いとき(語の直後でない、文字列や
    /// コメントの中)と、問い合わせが無いときは、これまでどおり、`Tab` を文字として入れる。
    /// 候補が無いとき、補う物が無く候補が1つのときは、何もしない。
    fn handleTab(self: *Editor) Allocator.Error!Action {
        const hook = self.complete orelse return self.insertTab();
        const word = complete_mod.wordAt(self.buf.text(), self.buf.cursor) orelse return self.insertTab();
        const prefix = self.buf.text()[word.start..word.end];
        // 名前は、問い合わせの直後に使って捨てる。評価は、この間に走らない。
        const all = try hook.names(self.gpa, prefix);
        defer self.gpa.free(all);
        // そのまま書けない名前(`|a b|` が要るもの)は、候補に入れない。
        var kept: std.ArrayList([]const u8) = .empty;
        defer kept.deinit(self.gpa);
        for (all) |name| {
            if (complete_mod.isPlainName(name) and std.mem.startsWith(u8, name, prefix)) try kept.append(self.gpa, name);
        }
        if (kept.items.len == 0) return .none;
        const was_streak = self.tab_streak;
        self.tab_streak = true;
        const common = complete_mod.commonPrefix(kept.items);
        if (common.len > prefix.len) {
            try check(self.undo.insertSlice(&self.buf, common[prefix.len..]));
            self.kill.breakChain();
            return .redraw;
        }
        if (kept.items.len > 1 and was_streak) {
            // 一覧は `read` が書いて解放する。
            self.listing = try kept.toOwnedSlice(self.gpa);
            return .list;
        }
        return .none;
    }

    fn insertTab(self: *Editor) Allocator.Error!Action {
        try check(self.undo.insertTyped(&self.buf, "\t"));
        self.kill.breakChain();
        return .redraw;
    }

    fn shift(pending: *[keys.max_csi_len]u8, n: *usize, k: usize) void {
        std.mem.copyForwards(u8, pending[0 .. n.* - k], pending[k..n.*]);
        n.* -= k;
    }

    /// `mark` が偽なら、対応する括弧を反転しない。行を確定するか捨てる最後の描画に使う。
    /// 端末の画面に残る行に、反転した括弧を残さないためである。
    fn draw(self: *Editor, term: Terminal, out: *std.Io.Writer, prompt: []const u8, mark: bool) std.Io.Writer.Error!void {
        var v: render.View = .{
            .prompt = prompt,
            .continuation = self.continuation_prompt,
            .text = self.buf.text(),
            .cursor = self.buf.cursor,
            .cols = term.columns(),
            // 高さは描画のたびに尋ねる(大きさは描画の間に変わりうる)。確定と中断の最後の描画
            // (`mark` が偽)は、全体を一度だけ描くので、窓にしない(9c-2)。
            .rows = if (mark) term.rows() else null,
        };
        if (self.search) |*s| {
            const query = s.text();
            if (s.current()) |entry| {
                v.text = entry;
                v.cursor = s.matchOffset() orelse 0;
            }
            v.search = .{ .query = query, .failed = query.len > 0 and s.current() == null };
        } else {
            // 対応する括弧を反転する(7e)。逐次検索の間は、見つかった項目を見せるだけなので強調しない。
            if (mark) v.highlight = parens.matching(v.text, v.cursor);
        }
        self.view = try render.render(out, v, self.view);
        try out.flush();
    }

    fn handleKey(self: *Editor, key: Key) Allocator.Error!Action {
        const vertical = switch (key) {
            .arrow => |a| a == .up or a == .down,
            .ctrl => |c| c == 0x0E or c == 0x10,
            else => false,
        };
        if (!vertical) self.goal_col = null;
        // 補完の `Tab` の連なりは、ほかのキーで切れる(`Tab` だけが、`handleTab` で立て直す)。
        if (!(key == .ctrl and key.ctrl == 0x09)) self.tab_streak = false;
        if (self.search != null) {
            if (try self.handleSearchKey(key)) |action| return action;
        }
        if (self.pasting) return self.handlePasteKey(key);
        switch (key) {
            .insert => |cp| {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                try check(self.undo.insertTyped(&self.buf, tmp[0..len]));
                self.kill.breakChain();
            },
            .ctrl => |c| return self.handleCtrl(c),
            .alt => |c| return self.handleAlt(c),
            .arrow => |a| switch (a) {
                .left => self.move(Buffer.moveBackwardChar),
                .right => self.move(Buffer.moveForwardChar),
                .up => try self.moveVertical(.up),
                .down => try self.moveVertical(.down),
            },
            .home => self.move(Buffer.moveToLineStart),
            .end => self.move(Buffer.moveToLineEnd),
            .delete => try self.deleteRange(self.buf.rangeForwardChar()),
            // 貼り付けの本文は、終わりの印まで溜める(9d)。始まりまで描かないので、再描画は要らない。
            .paste_begin => {
                self.pasting = true;
                self.paste_text.clearRetainingCapacity();
                self.paste_cr = false;
                self.paste_overflow = false;
                return .none;
            },
            // 始まりの印が無い終わりの印と、割り当ての無い列は無視する。
            .paste_end, .unknown => return .none,
        }
        return .redraw;
    }

    /// 貼り付けの本文のキー(9d)。文字、改行、`Tab` は、そのまま溜める。ほかのキーは本文でも
    /// 命令でもないので捨てる。ただし `Ctrl-C` だけは、終わりの印が届かない端末からも抜けられるよう、
    /// 行を捨てる命令として効かせる。
    ///
    /// Why: `CR`、`LF`、`CRLF` はどれも1つの改行にする(バッファは `\r` を持てない)。端末は、
    /// 貼り付けの改行を `CR` で送ることが多い。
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
                    self.pasting = false;
                    self.paste_text.clearRetainingCapacity();
                    return .interrupt;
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
                self.pasting = false;
                // 上限を超えた貼り付けは、溜めた本文を捨ててある(`gather`)ので、何も入らない。捨てたことは、
                // 行が変わらないだけでは分からないので、ベルで知らせる。
                if (self.paste_text.items.len > 0) {
                    try check(self.undo.insertSlice(&self.buf, self.paste_text.items));
                    self.paste_text.clearRetainingCapacity();
                }
                self.kill.breakChain();
                return if (self.paste_overflow) .ring else .redraw;
            },
            else => {},
        }
        return .none;
    }

    /// Adds `bytes` to the paste, unless that would take it past `paste_limit`; then the paste is dropped whole.
    /// Why: 上限が無いと、終わりの印が届かない端末や、大きすぎる貼り付けで、本文を際限なく溜める(12f、計画書 0034 の
    /// T10)。上限を超えたら、溜めた本文を捨て、その貼り付けの残りも溜めない。一部だけを入れることはしない(TUI の
    /// 編集の欄と同じ)。
    fn gather(self: *Editor, bytes: []const u8) Allocator.Error!void {
        if (self.paste_overflow) return;
        if (self.paste_text.items.len + bytes.len > self.paste_limit) {
            self.paste_overflow = true;
            self.paste_text.clearAndFree(self.gpa);
            return;
        }
        try self.paste_text.appendSlice(self.gpa, bytes);
    }

    fn handleCtrl(self: *Editor, c: u8) Allocator.Error!Action {
        switch (c) {
            0x01 => self.move(Buffer.moveToLineStart), // Ctrl-A
            0x02 => self.move(Buffer.moveBackwardChar), // Ctrl-B
            0x03 => return .interrupt, // Ctrl-C
            0x04 => { // Ctrl-D
                if (self.buf.text().len == 0) return .end;
                try self.deleteRange(self.buf.rangeForwardChar());
            },
            0x05 => self.move(Buffer.moveToLineEnd), // Ctrl-E
            0x06 => self.move(Buffer.moveForwardChar), // Ctrl-F
            0x08, 0x7F => try self.deleteRange(self.buf.rangeBackwardChar()), // Backspace
            0x0A, 0x0D => return self.enter(), // Enter
            0x0B => try check(self.kill.killToEnd(&self.buf, &self.undo)), // Ctrl-K
            0x0E => try self.moveVertical(.down), // Ctrl-N
            0x10 => try self.moveVertical(.up), // Ctrl-P
            0x12 => { // Ctrl-R
                self.breakChains();
                self.search = .init(self.gpa, &self.history);
            },
            0x14 => { // Ctrl-T
                _ = try self.undo.transpose(&self.buf);
                self.kill.breakChain();
            },
            0x15 => try check(self.kill.killToStart(&self.buf, &self.undo)), // Ctrl-U
            0x17 => try check(self.kill.killBackwardSpaceWord(&self.buf, &self.undo)), // Ctrl-W
            0x19 => try check(self.kill.yank(&self.buf, &self.undo)), // Ctrl-Y
            0x1F => { // Ctrl-_
                _ = self.undo.undo(&self.buf) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // 記録が合わなくなった。`undo` が記録を捨てたので、続けられる。
                    error.InvalidRange => {},
                };
                self.kill.breakChain();
            },
            // 問い合わせが無い、または語の直後でないときは、貼り付けたコードの字下げを残すため、
            // 文字として入れる(`handleTab`)。
            0x09 => return self.handleTab(),
            else => return .none,
        }
        return .redraw;
    }

    fn handleAlt(self: *Editor, c: u21) Allocator.Error!Action {
        switch (c) {
            'b' => self.move(Buffer.moveBackwardWord),
            'f' => self.move(Buffer.moveForwardWord),
            'd' => try check(self.kill.killForwardWord(&self.buf, &self.undo)),
            'y' => try check(self.kill.yankPop(&self.buf, &self.undo)),
            0x7F, 0x08 => try check(self.kill.kill(&self.buf, self.buf.rangeBackwardWord(), .backward, &self.undo)), // Alt-Backspace
            // `ESC` のあとの制御キー(`Enter`、`Ctrl-C` など)は、そのキーとして効かせる。
            // Why: `ESC` に時間切れが無いので、`Esc` を押したあとの次のキーが消えないようにする。
            0...0x07, 0x09...0x1A, 0x1C...0x1F => return self.handleCtrl(@intCast(c)),
            else => return .none,
        }
        return .redraw;
    }

    /// 逐次検索の間のキー。検索を続けるなら、その動作を返す。検索を終えて、キーを通常の
    /// 割り当てで処理させるなら null を返す。
    fn handleSearchKey(self: *Editor, key: Key) Allocator.Error!?Action {
        const s = &self.search.?;
        switch (key) {
            .insert => |cp| {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &tmp) catch return .none;
                try s.append(tmp[0..len]);
                return .redraw;
            },
            .ctrl => |c| switch (c) {
                0x12 => {
                    s.olderMatch();
                    return .redraw;
                },
                0x08, 0x7F => {
                    s.backspace();
                    return .redraw;
                },
                0x07 => { // Ctrl-G: 検索をやめ、元の行に戻る。
                    self.endSearch();
                    return .redraw;
                },
                0x03 => return .interrupt,
                else => {},
            },
            else => {},
        }
        // それ以外のキーは、見つかった項目を行に入れて検索を終え、通常の割り当てで処理する。
        if (s.current()) |entry| {
            const at = s.matchOffset() orelse 0;
            try self.setText(entry);
            self.buf.setCursor(at) catch {};
        }
        self.endSearch();
        return null;
    }

    fn endSearch(self: *Editor) void {
        if (self.search) |*s| s.deinit();
        self.search = null;
    }

    /// `Enter`: 式が閉じていれば行を確定し、閉じていなければ、カーソルの位置に改行を入れて続ける。
    fn enter(self: *Editor) Allocator.Error!Action {
        const hook = self.incomplete orelse return .accept;
        const text = self.buf.text();
        // REPL が保留に持つ形(全体と末尾の改行)で問い合わせる。
        const whole = try self.gpa.alloc(u8, text.len + 1);
        defer self.gpa.free(whole);
        @memcpy(whole[0..text.len], text);
        whole[text.len] = '\n';
        if (!hook.isIncomplete(whole)) return .accept;
        try check(self.undo.insertSlice(&self.buf, "\n"));
        self.kill.breakChain();
        return .redraw;
    }

    const Direction = enum { up, down };

    /// 上下の矢印と `Ctrl-P` `Ctrl-N`: 論理行をまたいで動く。先頭の行の上、最後の行の下では、
    /// 履歴を呼び出す(呼び出した複数行の項目の中も、行をまたいで動ける)。
    fn moveVertical(self: *Editor, dir: Direction) Allocator.Error!void {
        const goal = self.goal_col orelse self.buf.column(self.buf.cursor);
        const moved = switch (dir) {
            .up => self.buf.moveUpLine(goal),
            .down => self.buf.moveDownLine(goal),
        };
        if (moved) {
            self.goal_col = goal;
            self.breakChains();
            return;
        }
        self.goal_col = null;
        switch (dir) {
            .up => try self.recallOlder(),
            .down => try self.recallNewer(),
        }
    }

    fn recallOlder(self: *Editor) Allocator.Error!void {
        const b = &(self.browser orelse return);
        if (try b.older(self.buf.text())) |entry| try self.setText(entry);
        self.breakChains();
    }

    fn recallNewer(self: *Editor) Allocator.Error!void {
        const b = &(self.browser orelse return);
        if (b.newer()) |entry| try self.setText(entry);
        self.breakChains();
    }

    /// 行を置き換える(履歴の呼び出し)。取り消しの記録は捨てる。
    fn setText(self: *Editor, s: []const u8) Allocator.Error!void {
        self.undo.clear();
        _ = self.buf.replaceRange(.{ .start = 0, .end = self.buf.text().len }, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // 履歴の項目は、呼び出せるもの(`\r` を含まない)だけが来る。来たら行を変えない。
            error.InvalidUtf8, error.CarriageReturn, error.InvalidRange => {},
        };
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
/// Why: ほかの失敗(不正な UTF-8、改行、範囲の外)は、入力が解読済みの1文字で、範囲が部品の
/// 返した境界なので起きない。起きたときは、部品がバッファを変えない約束なので、無視して続ける。
fn check(result: anytype) Allocator.Error!void {
    _ = result catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// Whether the last byte written to the terminal ended a line.
///
/// Why: 再描画は行頭(`CR`)から描き直すので、改行で終わらない出力(`(display "a")`)のあとに
/// そのまま描くと、その出力を上書きして消す。`rich` は、端末への書き込み(stdout と stderr)を
/// `LineTracker` に通して、行の途中で終わっていたら、改行を足してからプロンプトを描く。
pub const LineStart = struct {
    at_start: bool = true,
};

/// A writer that passes bytes to `inner` and records in `state` whether the last one was `\n`.
///
/// 自分の緩衝は持たない(書いた順に `inner` へ渡すので、最後のバイトが正しく決まる)。
/// `flush` は `inner` を書き出す。`interface` は動かさずに使う(`@fieldParentPtr` で戻るため)。
pub const LineTracker = struct {
    inner: *std.Io.Writer,
    state: *LineStart,
    interface: std.Io.Writer,

    pub fn init(inner: *std.Io.Writer, state: *LineStart) LineTracker {
        return .{ .inner = inner, .state = state, .interface = .{ .buffer = &.{}, .vtable = &vtable } };
    }

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush };

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LineTracker = @fieldParentPtr("interface", w);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.inner.writeAll(d);
            self.note(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.inner.writeAll(last);
            self.note(last);
            n += last.len;
        }
        return n;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *LineTracker = @fieldParentPtr("interface", w);
        try self.inner.flush();
    }

    fn note(self: *LineTracker, d: []const u8) void {
        if (d.len > 0) self.state.at_start = d[d.len - 1] == '\n';
    }
};

/// The editing reader: the editor, the terminal, and the plain reader to fall back on.
pub const Rich = struct {
    editor: Editor,
    terminal: Terminal,
    /// 生モードに入れなかったときに使う。
    fallback: Dumb,
    /// 端末への書き込みが行の途中で終わっているか。null なら調べない(改行を足さない)。
    line_start: ?*const LineStart = null,

    pub fn read(self: *Rich, out: *std.Io.Writer, prompt: []const u8) ReadError!Result {
        self.terminal.begin() catch return self.fallback.read(out, prompt);
        defer self.terminal.finish();
        if (self.line_start) |ls| {
            if (!ls.at_start) try out.writeAll("\n");
        }
        return self.editor.read(self.terminal, out, prompt);
    }
};

/// The reader the REPL uses: `dumb` or `rich`.
pub const LineReader = union(enum) {
    dumb: Dumb,
    rich: Rich,

    pub fn deinit(self: *LineReader) void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| r.editor.deinit(),
        }
    }

    /// Reads one line after writing `prompt`.
    pub fn read(self: *LineReader, out: *std.Io.Writer, prompt: []const u8) ReadError!Result {
        return switch (self.*) {
            .dumb => |*d| d.read(out, prompt),
            .rich => |*r| r.read(out, prompt),
        };
    }

    /// Sets the check `rich` asks on `Enter` (see `Incomplete`). `dumb` has no use for it.
    pub fn setIncomplete(self: *LineReader, hook: Incomplete) void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| r.editor.incomplete = hook,
        }
    }

    /// Sets the query `rich` asks on `Tab` (see `Complete`). `dumb` has no use for it.
    pub fn setComplete(self: *LineReader, hook: Complete) void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| r.editor.complete = hook,
        }
    }

    /// Sets the prompt of the second and later lines of an expression that `rich` edits.
    pub fn setContinuationPrompt(self: *LineReader, prompt: []const u8) void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| r.editor.continuation_prompt = prompt,
        }
    }

    /// Loads the history file at `path`, and saves to it from now on. `dumb` keeps no history.
    pub fn attachHistoryFile(self: *LineReader, io: std.Io, path: []const u8) Allocator.Error!void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| try r.editor.attachHistoryFile(io, path),
        }
    }

    /// Records a closed expression in the history. `dumb` keeps none.
    pub fn addHistory(self: *LineReader, text: []const u8) Allocator.Error!void {
        switch (self.*) {
            .dumb => {},
            .rich => |*r| try r.editor.addHistory(text),
        }
    }
};

// ---- tests ----

const testing = std.testing;

/// A scripted terminal for the tests.
///
/// 打つバイト列を先頭から1つずつ返し、幅は固定である。`src/main.zig` の REPL のテストも使う。
pub const Script = struct {
    bytes: []const u8,
    pos: usize = 0,
    cols: usize = 80,
    /// 高さ。null は「分からない」である(既定。これまでのテストの描画は、高さを仮定しない)。
    height: ?usize = null,
    began: usize = 0,
    finished: usize = 0,
    refuse: bool = false,
    /// 設定すると、`pos` がこの位置に来たとき、1回だけ `error.Resized` を返す(大きさの変化の試験)。
    /// 返す直前に、`height` と `cols` を `resize_to` に変える。
    resize_at: ?usize = null,
    resize_to: struct { height: ?usize, cols: usize } = .{ .height = null, .cols = 80 },

    pub fn terminal(self: *Script) Terminal {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Terminal.VTable = .{
        .begin = beginFn,
        .finish = finishFn,
        .readByte = readByteFn,
        .columns = columnsFn,
        .rows = rowsFn,
    };

    fn beginFn(ctx: *anyopaque) error{Unavailable}!void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.refuse) return error.Unavailable;
        self.began += 1;
    }
    fn finishFn(ctx: *anyopaque) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.finished += 1;
    }
    fn readByteFn(ctx: *anyopaque) ReadByteError!?u8 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.resize_at) |at| {
            if (self.pos == at) {
                self.resize_at = null;
                self.height = self.resize_to.height;
                self.cols = self.resize_to.cols;
                return error.Resized;
            }
        }
        if (self.pos >= self.bytes.len) return null;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }
    fn columnsFn(ctx: *anyopaque) usize {
        const self: *Script = @ptrCast(@alignCast(ctx));
        return self.cols;
    }
    fn rowsFn(ctx: *anyopaque) ?usize {
        const self: *Script = @ptrCast(@alignCast(ctx));
        return self.height;
    }
};

/// 台本を打ち、返った結果を集める。`.line` の中身は複製して返す。
const Run = struct {
    results: std.ArrayList(Outcome) = .empty,
    out: std.Io.Writer.Allocating,

    const Outcome = union(enum) { line: []u8, end, interrupted, too_long };

    fn deinit(self: *Run) void {
        for (self.results.items) |r| switch (r) {
            .line => |l| testing.allocator.free(l),
            else => {},
        };
        self.results.deinit(testing.allocator);
        self.out.deinit();
    }

    fn line(self: *const Run, i: usize) []const u8 {
        return switch (self.results.items[i]) {
            .line => |l| l,
            else => "<not a line>",
        };
    }
};

/// 台本が尽きるまで(または `max` 回)読む。各行の閉じた全体を履歴に記録する。
fn runScript(editor: *Editor, bytes: []const u8, max: usize) !Run {
    var script: Script = .{ .bytes = bytes };
    var run: Run = .{ .out = .init(testing.allocator) };
    errdefer run.deinit();
    var i: usize = 0;
    while (i < max) : (i += 1) {
        const r = try editor.read(script.terminal(), &run.out.writer, "> ");
        switch (r) {
            .line => |l| {
                try editor.addHistory(l);
                try run.results.append(testing.allocator, .{ .line = try testing.allocator.dupe(u8, l) });
            },
            .end => {
                try run.results.append(testing.allocator, .end);
                break;
            },
            .interrupted => try run.results.append(testing.allocator, .interrupted),
            .too_long => try run.results.append(testing.allocator, .too_long),
        }
    }
    return run;
}

fn expectLines(bytes: []const u8, expected: []const []const u8) !void {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, bytes, expected.len);
    defer run.deinit();
    try testing.expectEqual(expected.len, run.results.items.len);
    for (expected, 0..) |e, i| try testing.expectEqualStrings(e, run.line(i));
}

test "typed characters make the line, and Enter as CR or LF ends it" {
    try expectLines("abc\r(+ 1 2)\n", &.{ "abc", "(+ 1 2)" });
}

test "a resize in the middle of a line redraws it from a fresh state and keeps the text (10b)" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // 括弧つき貼り付けで2行の入力を作る(描画のあと、カーソルは2行目にある)。そこで大きさが変わり、
    // 続けて "c" と Enter を打つ。
    const pasted = "\x1b[200~a\nb\x1b[201~";
    var script: Script = .{ .bytes = pasted ++ "c\r", .height = 10, .cols = 80, .resize_at = pasted.len, .resize_to = .{ .height = 3, .cols = 40 } };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const r = try editor.read(script.terminal(), &out.writer, "> ");
    try testing.expectEqualStrings("a\nbc", r.line);
    // 上へ戻る `CSI A` は、前回の描画のカーソルの行(2行目)があるときだけ出る。大きさの変化のあとの描画は、
    // 前回の状態を捨てて、先頭から描くので、出さない。出るのは、そのあとの "c" の描画と、確定の描画の2回だけである。
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\x1b[1A"));
    try testing.expectEqual(@as(?usize, 3), script.height);
}

test "the line accepts UTF-8 characters" {
    try expectLines("λx\r", &.{"λx"});
}

test "Ctrl-A, Ctrl-E, Ctrl-B and Ctrl-F move the cursor" {
    // abc で Ctrl-A して x、Ctrl-E して y、Ctrl-B して z、Ctrl-A Ctrl-F して w。
    try expectLines("abc\x01x\x05y\x02z\x01\x06w\r", &.{"xwabczy"});
}

test "arrows, Home and End move the cursor" {
    try expectLines("abc\x1b[D\x1b[Dx\x1b[Hy\x1b[Fz\x1b[C\x1bOHw\r", &.{"wyaxbcz"});
}

test "Backspace and Delete remove a character, and do nothing at the edge" {
    // Backspace は 0x7F と 0x08 の両方。行頭の Backspace と行末の Delete は何もしない。
    try expectLines("abcd\x7f\x08\x01\x7f\x1b[3~\r", &.{"b"});
}

test "Ctrl-D deletes the character at the cursor on a line with text" {
    try expectLines("abc\x01\x04\r", &.{"bc"});
}

test "Ctrl-D on an empty line ends the input, and at the end of a line with text does nothing" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // Ctrl-D のあとにも打鍵を残す。台本の終わりで止まったのと区別するため。
    var run = try runScript(&editor, "ab\x04\r\x04x\r", 5);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 2), run.results.items.len);
    try testing.expectEqualStrings("ab", run.line(0));
    try testing.expect(run.results.items[1] == .end);
}

test "Ctrl-C drops the line and reports the interrupt, and the next line starts empty" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "abc\x03x\r", 5);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .interrupted);
    try testing.expectEqualStrings("x", run.line(1));
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "^C\n") != null);
}

test "the end of input in the middle of a line ends the input" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "abc", 5);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 1), run.results.items.len);
    try testing.expect(run.results.items[0] == .end);
}

test "Ctrl-K and Ctrl-Y cut to the end and paste it back" {
    try expectLines("abcd\x01\x06\x0b\x01\x19\r", &.{"bcda"});
}

test "Ctrl-U cuts to the start, Ctrl-W cuts the word before the cursor" {
    try expectLines("ab cd\x17\x19\x19\r", &.{"ab cdcd"});
    try expectLines("ab cd\x02\x15\x05\x19\r", &.{"dab c"});
}

test "consecutive kills join in one entry, and a move between them splits it" {
    // Ctrl-W を2回続けると、"ab cd" 全体が1項目になる。
    try expectLines("ab cd\x17\x17\x19\r", &.{"ab cd"});
    // 間に移動(Ctrl-E)が入ると、2項目になり、Ctrl-Y は最後の "ab " だけを貼る。
    try expectLines("ab cd\x17\x05\x17\x19\r", &.{"ab "});
}

test "a typed character between kills splits them" {
    try expectLines("ab cd\x17x\x7f\x17\x19\r", &.{"ab "});
}

test "Alt-Y after Ctrl-Y replaces the paste with the older entry" {
    try expectLines("one\x15two\x15\x19\x1by\r", &.{"one"});
}

test "Ctrl-T swaps the characters around the cursor" {
    try expectLines("abc\x02\x14\r", &.{"acb"});
}

test "Alt-B, Alt-F, Alt-D and Alt-Backspace work on words, and ESC then a key is the same as Alt" {
    try expectLines("foo bar\x1bbx\r", &.{"foo xbar"});
    try expectLines("foo bar\x01\x1bfx\r", &.{"foox bar"});
    try expectLines("foo bar\x01\x1bd\r", &.{" bar"});
    try expectLines("foo bar\x1b\x7f\r", &.{"foo "});
}

test "Ctrl-_ undoes typing as one group, and a move closes the group" {
    try expectLines("abc\x1f\r", &.{""});
    try expectLines("ab\x02\x06c\x1f\r", &.{"ab"});
}

test "Ctrl-_ undoes a kill" {
    try expectLines("abc\x15\x1f\r", &.{"abc"});
}

test "Tab goes into the line as a character" {
    try expectLines("a\tb\r", &.{"a\tb"});
}

test "keys with no binding and invalid bytes leave the line as it is" {
    try expectLines("a\x1b[1;5C\x1b[2~\x00\xffb\r", &.{"ab"});
}

test "Up and Ctrl-P go to older entries, Down and Ctrl-N come back to the line being typed" {
    // 4行目のあとの履歴は one、two、one なので、最後は two に上がって one に下りる。
    try expectLines("one\rtwo\r\x1b[A\r\x10\x10\r\x10\x10\x0e\r", &.{ "one", "two", "two", "one", "one" });
    // 履歴を出て、打ちかけの行に戻る。
    try expectLines("one\rdraft\x1b[A\x1b[B\r", &.{ "one", "draft" });
}

test "Up with no history leaves the line as it is" {
    try expectLines("ab\x1b[A\r", &.{"ab"});
}

test "the history skips an entry with a carriage return, which the buffer cannot hold" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.addHistory("one");
    try editor.addHistory("(display \"a\rb\")");
    var run = try runScript(&editor, "\x1b[A\r", 1);
    defer run.deinit();
    try testing.expectEqualStrings("one", run.line(0));
    try testing.expectEqual(@as(usize, 3), editor.history.len());
}

test "Ctrl-R finds the newest entry with the text, again goes older, and Enter takes it" {
    try expectLines("(car x)\r(cdr x)\r\x12x)\r", &.{ "(car x)", "(cdr x)", "(cdr x)" });
    try expectLines("(car x)\r(cdr x)\r\x12x)\x12\r", &.{ "(car x)", "(cdr x)", "(car x)" });
}

test "Ctrl-R then a move key takes the entry and moves in it" {
    // 見つかった "(cdr x)" の一致の位置(x の前)にカーソルを置き、Ctrl-E で行末へ動いて足す。
    try expectLines("(cdr x)\r\x12cdr\x05 ;\r", &.{ "(cdr x)", "(cdr x) ;" });
}

test "Ctrl-G leaves the search and goes back to the line" {
    try expectLines("(cdr x)\rab\x12cdr\x07c\r", &.{ "(cdr x)", "abc" });
}

test "Backspace in the search shortens the query" {
    try expectLines("(car x)\r(cdr x)\r\x12ca\x7f\x7fcd\r", &.{ "(car x)", "(cdr x)", "(cdr x)" });
}

test "Ctrl-C in the search drops the line" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "x\r\x12x\x03", 3);
    defer run.deinit();
    try testing.expect(run.results.items[1] == .interrupted);
}

test "the search shows its label and the query" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "(cdr x)\r\x12cd\x12zz\r", 2);
    defer run.deinit();
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "(reverse-i-search)`cd': (cdr x)") != null);
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "(failed reverse-i-search)`cdzz'") != null);
}

test "the line is drawn after the prompt, and Enter ends it with a newline" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "ab\r", 1);
    defer run.deinit();
    const w = run.out.written();
    try testing.expect(std.mem.indexOf(u8, w, "> ab") != null);
    try testing.expect(std.mem.endsWith(u8, w, "\n"));
}

test "the kill ring lasts across lines" {
    try expectLines("abc\x15\rx\x19\r", &.{ "", "xabc" });
}

test "Rich enters raw mode for each line and leaves it, even at the end" {
    var script: Script = .{ .bytes = "a\r\x04" };
    var in: std.Io.Reader = .fixed("");
    var lr: LineReader = .{ .rich = .{ .editor = .init(testing.allocator), .terminal = script.terminal(), .fallback = .{ .in = &in } } };
    defer lr.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqualStrings("a", (try lr.read(&out.writer, "> ")).line);
    try testing.expect(try lr.read(&out.writer, "> ") == .end);
    try testing.expectEqual(@as(usize, 2), script.began);
    try testing.expectEqual(@as(usize, 2), script.finished);
}

test "Rich reads with the plain reader when the terminal refuses raw mode" {
    var script: Script = .{ .bytes = "", .refuse = true };
    var in: std.Io.Reader = .fixed("plain\n");
    var lr: LineReader = .{ .rich = .{ .editor = .init(testing.allocator), .terminal = script.terminal(), .fallback = .{ .in = &in } } };
    defer lr.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqualStrings("plain", (try lr.read(&out.writer, "> ")).line);
    try testing.expectEqualStrings("> ", out.written());
    try testing.expectEqual(@as(usize, 0), script.finished);
}

test "Dumb writes the prompt, reads lines, and ends with the input" {
    var in: std.Io.Reader = .fixed("a\nb");
    var lr: LineReader = .{ .dumb = .{ .in = &in } };
    defer lr.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqualStrings("a", (try lr.read(&out.writer, "> ")).line);
    try testing.expectEqualStrings("b", (try lr.read(&out.writer, "... ")).line);
    try testing.expect(try lr.read(&out.writer, "> ") == .end);
    try testing.expectEqualStrings("> ... > ", out.written());
    // dumb は履歴を持たない。
    try lr.addHistory("a");
}

test "Dumb skips a line too long for its buffer, and ends without a prompt when the input ends in it" {
    var src: std.Io.Reader = .fixed("0123456789\nok\n0123456789");
    // 読み取りの窓を小さくするため、短い緩衝の読み手を重ねる。
    var small_buf: [4]u8 = undefined;
    var limited = src.limited(.unlimited, &small_buf);
    var lr: LineReader = .{ .dumb = .{ .in = &limited.interface } };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try lr.read(&out.writer, "> ") == .too_long);
    try testing.expectEqualStrings("ok", (try lr.read(&out.writer, "> ")).line);
    try testing.expect(try lr.read(&out.writer, "> ") == .too_long);
    try testing.expect(try lr.read(&out.writer, "> ") == .end);
    try testing.expectEqualStrings("> > > ", out.written());
}

test "OsTerminal reads the bytes buffered in the reader before the terminal" {
    var in: std.Io.Reader = .fixed("xy");
    try in.fill(2);
    // 開いていない fd。Windows の `fd_t` はハンドルなので、整数の -1 は書けない。
    const no_fd: std.posix.fd_t = if (@import("builtin").os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1;
    var pt: OsTerminal = .{ .in = &in, .in_fd = no_fd, .out_fd = no_fd };
    const t = pt.terminal();
    try testing.expectEqual(@as(?u8, 'x'), try t.readByte());
    try testing.expectEqual(@as(?u8, 'y'), try t.readByte());
    // 生モードでないとき(端末を読まない)は、入力の終わりである。
    try testing.expectEqual(@as(?u8, null), try t.readByte());
    try testing.expectEqual(@as(usize, term_os.default_columns), t.columns());
    // 端末でない fd の高さは、既定値でなく「分からない」である(高さを仮定しない)。
    try testing.expectEqual(@as(?usize, null), t.rows());
}

test "OsTerminal carries the size of a pseudo terminal through the Terminal boundary" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    var in: std.Io.Reader = .fixed("");
    var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave };
    const t = pt.terminal();
    try pty.setSize(37, 101);
    try testing.expectEqual(@as(?usize, 37), t.rows());
    try testing.expectEqual(@as(usize, 101), t.columns());
    // 大きさの変更は、次の問い合わせに届く(描画の間に端末の大きさが変わる場合)。
    try pty.setSize(9, 55);
    try testing.expectEqual(@as(?usize, 9), t.rows());
    try testing.expectEqual(@as(usize, 55), t.columns());
    // 高さが報告されないときは、既定値でなく null である。
    try pty.setSize(0, 55);
    try testing.expectEqual(@as(?usize, null), t.rows());
}

test "OsTerminal turns bracketed paste on with raw mode, and off when the line is done (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    var in: std.Io.Reader = .fixed("");
    var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave };
    const t = pt.terminal();
    try t.begin();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(term_posix.bracketed_paste_on, try pty.readWritten(&buf, term_posix.bracketed_paste_on.len));
    t.finish();
    try testing.expectEqualStrings(term_posix.bracketed_paste_off, try pty.readWritten(&buf, term_posix.bracketed_paste_off.len));
}

test "OsTerminal that watches the size returns Resized on a change of either side, and the typed bytes otherwise (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    try pty.setSize(24, 80);
    var in: std.Io.Reader = .fixed("");
    var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave, .watch_size = true };
    const t = pt.terminal();
    try t.begin();
    defer t.finish();
    // 大きさが変わらないうちは、打ったバイトがそのまま届く。
    try testing.expectEqual(@as(usize, 1), std.os.linux.write(pty.master, "x", 1));
    try testing.expectEqual(@as(?u8, 'x'), try t.readByte());
    // 高さだけの変化と、幅だけの変化は、それぞれ1回ずつ `Resized` になる。
    try pty.setSize(10, 80);
    try testing.expectError(error.Resized, t.readByte());
    try pty.setSize(10, 100);
    try testing.expectError(error.Resized, t.readByte());
    // 変化が無ければ、続けて `Resized` にならない。次の入力は、バイトとして届く。
    try testing.expectEqual(@as(usize, 1), std.os.linux.write(pty.master, "y", 1));
    try testing.expectEqual(@as(?u8, 'y'), try t.readByte());
}

test "OsTerminal that watches the size returns Resized once after the process stopped and went on again (11f)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    try pty.setSize(24, 80);
    const rc = linux.fork();
    if (std.posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
    if (rc == 0) {
        // 子: 自分のプロセスグループに移る(孤立したグループの `SIGTSTP` は止まらない。`term_posix.zig` の
        // 同種の試験と同じ理由)。
        _ = linux.setpgid(0, 0);
        const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.TSTP, &dfl, null);
        var in: std.Io.Reader = .fixed("");
        var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave, .watch_size = true };
        const t = pt.terminal();
        t.begin() catch linux.exit_group(98);
        // 打ったバイトが届いている。読む前に、外から止められて、再開した。大きさは変わっていない。
        // Why: 入力を先に置くのは、印を見ない読み取りが、`Resized` で戻らずに入力を待ち続けて、試験が
        // 止まらないようにするためである(そのときは、バイトが返り、97 で終わる)。
        _ = linux.write(pty.master, "q", 1);
        _ = linux.kill(linux.getpid(), .TSTP);
        if (t.readByte()) |_| linux.exit_group(97) else |e| if (e != error.Resized) linux.exit_group(96);
        // 印は1回で降りる。次は、打ったバイトが届く。
        const b = t.readByte() catch linux.exit_group(95);
        if (b != 'q') linux.exit_group(94);
        t.finish();
        linux.exit_group(0);
    }
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(@intCast(rc), .KILL);
        var s: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &s, 0);
    };
    var status: i32 = 0;
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, linux.W.UNTRACED));
    var st: u32 = @bitCast(status);
    try testing.expect(linux.W.IFSTOPPED(st));
    _ = linux.kill(@intCast(rc), .CONT);
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
    reaped = true;
    st = @bitCast(status);
    try testing.expect(linux.W.IFEXITED(st));
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(st));
}

test "OsTerminal does not draw again at the first wait after a stop during an evaluation, since begin has drawn (11f)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    try pty.setSize(24, 80);
    const rc = linux.fork();
    if (std.posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
    if (rc == 0) {
        _ = linux.setpgid(0, 0);
        const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.TSTP, &dfl, null);
        // 評価の間のように、代替画面だけを持ち、生モードは無い。そこで止まって、再開した。
        var alt = term_posix.AltScreen.enter(pty.slave) catch linux.exit_group(98);
        _ = linux.kill(linux.getpid(), .TSTP);
        var in: std.Io.Reader = .fixed("");
        var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave, .watch_size = true };
        const t = pt.terminal();
        t.begin() catch linux.exit_group(97);
        _ = linux.write(pty.master, "q", 1);
        const b = t.readByte() catch linux.exit_group(96);
        if (b != 'q') linux.exit_group(95);
        t.finish();
        alt.leave();
        linux.exit_group(0);
    }
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(@intCast(rc), .KILL);
        var s: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &s, 0);
    };
    var status: i32 = 0;
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, linux.W.UNTRACED));
    var st: u32 = @bitCast(status);
    try testing.expect(linux.W.IFSTOPPED(st));
    _ = linux.kill(@intCast(rc), .CONT);
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
    reaped = true;
    st = @bitCast(status);
    try testing.expect(linux.W.IFEXITED(st));
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(st));
}

test "OsTerminal that does not watch the size keeps waiting for input, and gives the bytes typed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try term_posix.Pty.open();
    defer pty.close();
    try pty.setSize(24, 80);
    var in: std.Io.Reader = .fixed("");
    var pt: OsTerminal = .{ .in = &in, .in_fd = pty.slave, .out_fd = pty.slave };
    const t = pt.terminal();
    try t.begin();
    defer t.finish();
    // 大きさの変化は、見ていないので、`Resized` にならない。
    try pty.setSize(10, 100);
    try testing.expectEqual(@as(usize, 1), std.os.linux.write(pty.master, "z", 1));
    try testing.expectEqual(@as(?u8, 'z'), try t.readByte());
}

test "Script reports the height it was given, and null by default" {
    var s: Script = .{ .bytes = "" };
    try testing.expectEqual(@as(?usize, null), s.terminal().rows());
    s.height = 24;
    try testing.expectEqual(@as(?usize, 24), s.terminal().rows());
}

test "Ctrl-D on a line of one character deletes it, and does not end the input" {
    try expectLines("a\x01\x04\r", &.{""});
}

test "Enter in the middle of the line leaves the cursor after the whole line" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "abc\x01\r", 1);
    defer run.deinit();
    // プロンプト "> " の2桁と "abc" の3桁のあと(5桁目)に、カーソルを置いてから改行する。
    try testing.expect(std.mem.endsWith(u8, run.out.written(), "\r\x1b[5C\n"));
}

test "the search with an empty query is not shown as failed" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "x\r\x12\x07\r", 2);
    defer run.deinit();
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "(reverse-i-search)`': ") != null);
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "failed") == null);
}

test "ESC then Ctrl-C drops the line too" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "ab\x1b\x03", 1);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .interrupted);
}

test "Ctrl-C in the search draws the line, not the search, before it is dropped" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "x\r\x12x\x03", 2);
    defer run.deinit();
    try testing.expect(std.mem.endsWith(u8, run.out.written(), "\r\x1b[J> \r\x1b[2C^C\n"));
}

test "every edit that is not a kill or a yank ends the run of kills" {
    try expectLines("ab cd\x17\x12\x07\x17\x19\r", &.{"ab "}); // Ctrl-R と Ctrl-G
    try expectLines("ab cd\x17\x14\x17\x19\r", &.{"a b"}); // Ctrl-T
    try expectLines("ab cd\x17\x1f\x17\x19\r", &.{"ab cd"}); // Ctrl-_
    try expectLines("ab cd\x17\t\x17\x19\r", &.{"ab \t"}); // Tab
    try expectLines("ab cd\x17\x7f\x17\x19\r", &.{"ab"}); // Backspace
    try expectLines("ab cd\x17\x1b[3~\x17\x19\r", &.{"ab "}); // Delete
    try expectLines("xy z\rab\x17\x1b[A\x17\x19\r", &.{ "xy z", "xy z" }); // Up
    try expectLines("one\rab\x1b[A\x17\x1b[B\x17\x19\r", &.{ "one", "ab" }); // Down
}

test "Ctrl-W cuts back to a space, past other punctuation" {
    try expectLines("a foo-bar\x17\r", &.{"a "});
}

test "Alt-Backspace also comes as ESC 0x08, and repeated ones join backwards" {
    try expectLines("foo bar\x1b\x08\r", &.{"foo "});
    try expectLines("foo bar\x1b\x7f\x1b\x7f\x19\r", &.{"foo bar"});
}

test "Backspace as 0x08 shortens the search query too" {
    try expectLines("(car x)\r(cdr x)\r\x12ca\x08\x08cd\r", &.{ "(car x)", "(cdr x)", "(cdr x)" });
}

test "leaving the search puts the cursor where the query matched" {
    try expectLines("(cdr x)\r\x12x\x06Z\r", &.{ "(cdr x)", "(cdr xZ)" });
}

test "the search draws the cursor at the match" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "(cdr x)\r\x12x\x07\r", 2);
    defer run.deinit();
    // ラベル "(reverse-i-search)`x': " の23桁に、一致の位置5を足した28桁。
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\r\x1b[28C") != null);
}

test "the parenthesis that matches the one next to the cursor is drawn in reverse video" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // `(a b)` を打つと、カーソルは `)` の直後にあり、相手の `(` を反転する。
    var run = try runScript(&editor, "(a b)\x03", 1);
    defer run.deinit();
    // 打っている途中の描画には、反転がある。
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\r\x1b[J> \x1b[7m(\x1b[27ma b)\r\x1b[7C") != null);
}

test "an empty last line left in the buffer comes back as a trailing newline" {
    // `(a` の Enter で空の2行目ができ、1行目へ戻って `)` で閉じてから Enter で確定する。
    try expectMultiLines("(a\r\x10\x05)\r", &.{"(a)\n"});
}

test "up and down go on from where the cursor is, not from the column kept before a history recall" {
    // 先に1行目へ動いて列(5)を覚え、先頭の行の上で履歴を呼び出す。呼び出した項目の中の上矢印は、
    // 呼び出した直後のカーソルの列(3)から始まる。覚えていた列(5)を引き継がない。
    const entry = "(xxxxxxx\nyyyyyyy\nzz)";
    try expectMultiLines("(xxxxxxx\ryyyyyyy\rzz)\r(a\rbcdef\x1b[A\x1b[A\x1b[A!\r", &.{ entry, "(xxxxxxx\nyyy!yyyy\nzz)" });
}

test "the matching parenthesis is found across lines, and drawn on its own row" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    // `)` を打った直後、カーソルは 2 行目にあり、相手の `(` は 1 行目にある。
    var run = try runScript(&editor, "(a\rb)\x03", 1);
    defer run.deinit();
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\r\x1b[J> \x1b[7m(\x1b[27ma\r\n... b)") != null);
}

test "the last drawing of a line that Enter accepts or Ctrl-C drops has no reverse video" {
    // 確定した行と捨てた行は、端末の画面に残る。反転した括弧を残さない。
    for ([_][]const u8{ "(a b)\r", "(a b)\x03" }) |script| {
        var editor: Editor = .init(testing.allocator);
        defer editor.deinit();
        var run = try runScript(&editor, script, 1);
        defer run.deinit();
        const out = run.out.written();
        // 最後の描画は、最後の `\r CSI J >` から末尾まで。
        const last = std.mem.lastIndexOf(u8, out, "\r\x1b[J> ") orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, out[last..], "\x1b[7m") == null);
        try testing.expect(std.mem.indexOf(u8, out[last..], "a b)") != null);
        // その前の描画(`)` を打った直後)には、反転がある。
        try testing.expect(std.mem.indexOf(u8, out[0..last], "\x1b[7m") != null);
    }
}

test "no parenthesis is highlighted when the cursor is not next to one, or the match has no partner" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "(a b\x03", 1);
    defer run.deinit();
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\x1b[7m") == null);
}

test "the search shows the entry without highlighting a parenthesis" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // 検索の間は、見つかった項目のカーソルが `(` の上にあっても、強調しない。
    var run = try runScript(&editor, "(cdr x)\r\x12(\x03", 2);
    defer run.deinit();
    const out = run.out.written();
    const label = std.mem.indexOf(u8, out, "(reverse-i-search)`(") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, out[label..], "\x1b[7m") == null);
}

test "recalling an entry drops the undo records of the line typed before" {
    try expectLines("one\rabc\x1b[A\x1f\r", &.{ "one", "one" });
}

test "an invalid CSI is dropped up to the offending byte, which is then read as a key" {
    try expectLines("a\x1b[1\x01b\r", &.{"ba"});
}

test "after ESC ESC, the second ESC starts the next key" {
    try expectLines("foo bar\x1b\x1bbx\r", &.{"foo xbar"});
}

test "Ctrl-C puts the cursor after the line before it writes ^C" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, "abc\x01\x03", 1);
    defer run.deinit();
    try testing.expect(std.mem.endsWith(u8, run.out.written(), "\r\x1b[5C^C\n"));
}

test "ESC then a control key works as that key, so Enter after Esc still ends the line" {
    try expectLines("ab\x1b\r", &.{"ab"});
    try expectLines("ab\x1b\x01x\r", &.{"xab"});
}

test "LineTracker passes the bytes on and records whether the last one ended a line" {
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var state: LineStart = .{};
    var t: LineTracker = .init(&sink.writer, &state);
    const w = &t.interface;
    try w.writeAll("tail");
    try testing.expect(!state.at_start);
    try w.print("{d}\n", .{42});
    try testing.expect(state.at_start);
    try w.writeAll("");
    try testing.expect(state.at_start);
    try w.splatByteAll('x', 3);
    try testing.expect(!state.at_start);
    try w.flush();
    try testing.expectEqualStrings("tail42\nxxx", sink.written());
}

test "Rich starts a new line before the prompt when the output so far ends inside a line" {
    var script: Script = .{ .bytes = "a\rb\r" };
    var in: std.Io.Reader = .fixed("");
    var state: LineStart = .{};
    var lr: LineReader = .{ .rich = .{ .editor = .init(testing.allocator), .terminal = script.terminal(), .fallback = .{ .in = &in }, .line_start = &state } };
    defer lr.deinit();
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var t: LineTracker = .init(&sink.writer, &state);
    _ = try lr.read(&t.interface, "> ");
    // 行の確定は改行で終わるので、次のプロンプトの前には何も足さない。
    try t.interface.writeAll("out\n");
    const before = sink.written().len;
    _ = try lr.read(&t.interface, "> ");
    try testing.expect(std.mem.startsWith(u8, sink.written()[before..], "\r\x1b[J> "));
    // 改行で終わらない出力のあとは、改行を足してから描く。
    try t.interface.writeAll("tail");
    script.bytes = "c\r";
    script.pos = 0;
    const before2 = sink.written().len;
    _ = try lr.read(&t.interface, "> ");
    try testing.expect(std.mem.startsWith(u8, sink.written()[before2..], "\n\r\x1b[J> "));
}

test "LineTracker.drain writes the last slice splat times, and an empty slice leaves the state" {
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var state: LineStart = .{};
    var t: LineTracker = .init(&sink.writer, &state);
    const w = &t.interface;
    try testing.expectEqual(@as(usize, 5), try w.vtable.drain(w, &.{ "ab", "c" }, 3));
    try testing.expectEqualStrings("abccc", sink.written());
    try testing.expect(!state.at_start);
    // 最後の要素が改行で終わり、続く空の要素は状態を変えない。
    try testing.expectEqual(@as(usize, 2), try w.vtable.drain(w, &.{ "d\n", "" }, 1));
    try testing.expect(state.at_start);
    // splat が 0 なら、最後の要素は書かれない。
    try testing.expectEqual(@as(usize, 1), try w.vtable.drain(w, &.{ "e", "\n" }, 0));
    try testing.expect(!state.at_start);
    try testing.expectEqualStrings("abcccd\ne", sink.written());
}

// ---- 複数行の編集(7m) ----

/// テスト用の判定。開き括弧が閉じ括弧より多ければ、閉じていないとする。受け取った最後の
/// テキストを覚える。
const ParenCheck = struct {
    last: [256]u8 = undefined,
    last_len: usize = 0,
    calls: usize = 0,

    fn incomplete(self: *ParenCheck) Incomplete {
        return .{ .ctx = self, .func = isOpen };
    }

    fn isOpen(ctx: *anyopaque, text: []const u8) bool {
        const self: *ParenCheck = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        @memcpy(self.last[0..text.len], text);
        self.last_len = text.len;
        var depth: isize = 0;
        for (text) |c| switch (c) {
            '(' => depth += 1,
            ')' => depth -= 1,
            else => {},
        };
        return depth > 0;
    }

    fn lastText(self: *const ParenCheck) []const u8 {
        return self.last[0..self.last_len];
    }
};

fn expectMultiLines(bytes: []const u8, expected: []const []const u8) !void {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var run = try runScript(&editor, bytes, expected.len);
    defer run.deinit();
    try testing.expectEqual(expected.len, run.results.items.len);
    for (expected, 0..) |e, i| try testing.expectEqualStrings(e, run.line(i));
}

test "Enter on an unfinished expression inserts a newline and goes on editing" {
    try expectMultiLines("(+ 1\r2\r3)\r", &.{"(+ 1\n2\n3)"});
    try expectMultiLines("(a)\r(b\rc)\r", &.{ "(a)", "(b\nc)" });
}

test "the check gets the whole text and a final newline, as the REPL keeps its pending text" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var run = try runScript(&editor, "(a\rb)\r", 1);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 2), paren.calls);
    try testing.expectEqualStrings("(a\nb)\n", paren.lastText());
}

test "Enter in the middle of an unfinished expression splits the line at the cursor" {
    try expectMultiLines("(ab\x02\r\x05)\r", &.{"(a\nb)"});
}

test "with no check, Enter always ends the line, as for the plain reader" {
    try expectLines("(a\rb)\r", &.{ "(a", "b)" });
}

test "the second and later lines are drawn after the continuation prompt" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var run = try runScript(&editor, "(a\rb)\r", 1);
    defer run.deinit();
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\r\n... b") != null);
    editor.continuation_prompt = ">> ";
    var run2 = try runScript(&editor, "(a\rb)\r", 1);
    defer run2.deinit();
    try testing.expect(std.mem.indexOf(u8, run2.out.written(), "\r\n>> b") != null);
}

const paste_on = "\x1b[200~";
const paste_off = "\x1b[201~";

test "a bracketed paste inserts Enter and Tab as they are, and Enter after it ends the line (9d)" {
    // 貼り付けの中の `CR`、`LF`、`Tab` は、確定でも補完でもなく、改行と字下げとして入る。
    try expectMultiLines(paste_on ++ "(a)\r(b\r\tc)" ++ paste_off ++ "\r", &.{"(a)\n(b\n\tc)"});
    // 複数の式を貼ると、各行で確定せず、貼り付けのあとの `Enter` でまとめて確定する。
    try expectLines(paste_on ++ "(a)\n(b)" ++ paste_off ++ "\r", &.{"(a)\n(b)"});
    // 貼り付けの前後に打った文字とつながる。
    try expectLines("x" ++ paste_on ++ "1\r2" ++ paste_off ++ "y\r", &.{"x1\n2y"});
}

test "a pasted CRLF is one newline" {
    try expectLines(paste_on ++ "a\r\nb\n\rc" ++ paste_off ++ "\r", &.{"a\nb\n\nc"});
}

test "the editor draws nothing while a paste goes on, and once at its end (9d)" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var script: Script = .{ .bytes = paste_on ++ "(a\rb\rc)" ++ paste_off ++ "\r" };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    // 描画は、最初の1回、貼り付けの終わりの1回、確定の最後の1回の3回である。
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "\x1b[J"));
}

test "a paste is one step of undo" {
    try expectLines("ab" ++ paste_on ++ "c\rd" ++ paste_off ++ "\x1f\r", &.{"ab"});
}

test "other keys inside a paste are not taken as commands, and Ctrl-C still drops the line" {
    // 矢印、`Ctrl-A`、`Alt` の列は、本文ではなく、無視する。本文の後ろに続けて入る。
    try expectLines(paste_on ++ "a\x1b[Db\x01c\x1bxd" ++ paste_off ++ "\r", &.{"abcd"});
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // 終わりの印が届かないまま `Ctrl-C` が来ても、行を捨てて抜けられる。次の行に貼り付けは持ち越さない。
    var run = try runScript(&editor, paste_on ++ "ab\x03" ++ "x\r", 2);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .interrupted);
    try testing.expectEqualStrings("x", run.line(1));
}

test "a paste that ends the input keeps nothing, and the end marker alone does nothing" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var run = try runScript(&editor, paste_on ++ "ab", 1);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .end);
    try expectLines(paste_off ++ "z\r", &.{"z"});
}

test "a paste longer than its limit is dropped whole, and one that fits goes in" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    editor.paste_limit = 4;
    // 5 バイトの貼り付けは、何も入れない。そのあとの打鍵は、ふだんどおり入る。4 バイトは入る。
    var run = try runScript(&editor, paste_on ++ "abcde" ++ paste_off ++ "x\r" ++ paste_on ++ "ab\rc" ++ paste_off ++ "\r", 2);
    defer run.deinit();
    try testing.expectEqualStrings("x", run.results.items[0].line);
    try testing.expectEqualStrings("ab\nc", run.results.items[1].line);
}

test "a paste that goes on past its limit stays dropped, and rings the bell once at its end" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    editor.paste_limit = 4;
    // 上限を超えたあとに続く "XY" も、入れない(超えた時点で溜めるのをやめる)。
    var run = try runScript(&editor, paste_on ++ "abcdeXY" ++ paste_off ++ "\r", 1);
    defer run.deinit();
    try testing.expectEqualStrings("", run.results.items[0].line);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, run.out.written(), "\x07"));
}

test "a paste that fits rings no bell, and a second paste in the same line goes in after what was typed" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    editor.paste_limit = 4;
    // 1つ目は上限を超えて捨て、2つ目と3つ目は入る。上限は、1回の貼り付けごとに数える。
    var run = try runScript(&editor, paste_on ++ "abcde" ++ paste_off ++ paste_on ++ "ab" ++ paste_off ++ "x" ++ paste_on ++ "cdef" ++ paste_off ++ "\r", 1);
    defer run.deinit();
    try testing.expectEqualStrings("abxcdef", run.results.items[0].line);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, run.out.written(), "\x07"));
}

test "a paste whose end marker never comes keeps no more than its limit" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    editor.paste_limit = 4;
    // 終わりの印が届かないまま、入力が尽きる。溜めた本文は、上限を超えない。
    var run = try runScript(&editor, paste_on ++ "abcdefghij", 1);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .end);
    try testing.expect(editor.paste_text.items.len <= 4);
}

test "a paste that ends with ESC O still ends at its end marker" {
    // `keys.decode` は `ESC O ESC` を3バイトの不明な列として消費する。貼り付けの間は、終わりの印の
    // `ESC` を食わせない。
    try expectLines(paste_on ++ "a\x1bO" ++ paste_off ++ "b\r", &.{"ab"});
}

test "the run of kills ends at the end of a paste" {
    // "cd" を切り取り、"X" を貼り、"X" を切り取る。連なりが切れていれば、別の項目になり、
    // `Ctrl-Y` は "X" だけを戻す(連なっていれば、"cd" も混ざる)。
    try expectLines("ab cd\x17" ++ paste_on ++ "X" ++ paste_off ++ "\x17\x19\r", &.{"ab X"});
}

test "a paste in the incremental search takes the found entry first" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.addHistory("(define x 1)");
    var run = try runScript(&editor, "\x12def" ++ paste_on ++ "!" ++ paste_off ++ "\r", 1);
    defer run.deinit();
    // 検索は、見つかった項目をバッファに入れて終わり、カーソルは一致の位置(`def` の前)にある。
    try testing.expectEqualStrings("(!define x 1)", run.line(0));
}

/// 同じ行を `n` 行、括弧が閉じない形で打つか貼る。端末への出力の長さを返す。
fn outputBytesOfTyping(n: usize, bracketed: bool) !usize {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    if (bracketed) try input.appendSlice(testing.allocator, paste_on);
    try input.append(testing.allocator, '(');
    // `ParenCheck` が全体を 256 バイトまでしか持たないので、行は短くする。
    for (0..n) |_| try input.appendSlice(testing.allocator, "ab\r");
    try input.append(testing.allocator, ')');
    if (bracketed) try input.appendSlice(testing.allocator, paste_off);
    try input.append(testing.allocator, '\r');
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var script: Script = .{ .bytes = input.items, .cols = 80 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    return out.written().len;
}

test "the output of a paste grows with its length, not with its square (9d)" {
    const small = try outputBytesOfTyping(30, true);
    const large = try outputBytesOfTyping(60, true);
    // 長さが2倍なら、出力は 2 倍に少し足したほど(確定の描画の全体)。2乗なら 4 倍になる。
    try testing.expect(large < small * 3);
    // 括弧つきでない入力(これまでの貼り付け)は、2乗で増える。比べる相手が本当に増えることの確認。
    const typed_small = try outputBytesOfTyping(30, false);
    const typed_large = try outputBytesOfTyping(60, false);
    try testing.expect(typed_large > typed_small * 3);
    try testing.expect(large * 10 < typed_large);
}

/// 台本を、高さ `height` の端末で打つ。描画ごとの区切り(`CSI J`)で出力を分け、各描画の改行の数の
/// 最大と、最後の描画の改行の数を返す。
fn drawnLineFeeds(height: ?usize, bytes: []const u8) !struct { max_before_last: usize, last: usize } {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var script: Script = .{ .bytes = bytes, .cols = 40, .height = height };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    var max_before_last: usize = 0;
    var last: usize = 0;
    var it = std.mem.splitSequence(u8, out.written(), "\x1b[J");
    _ = it.next(); // 最初の描画より前(空)
    while (it.next()) |seg| {
        const lf = std.mem.count(u8, seg, "\n");
        if (it.peek() != null) max_before_last = @max(max_before_last, lf);
        last = lf;
    }
    return .{ .max_before_last = max_before_last, .last = last };
}

test "the editor draws only a window of the terminal height while editing, and the whole text once on Enter (9c-2)" {
    const input = "(a\rb\rc\rd\re\rf)\r";
    // 高さが分からないときは、これまでどおり、編集中も全体を描く。
    const unknown = try drawnLineFeeds(null, input);
    try testing.expectEqual(@as(usize, 5), unknown.max_before_last);
    // 高さ 3 なら、編集中の描画は 3 行(改行 2 つ)まで。確定の最後の描画は、全体(改行 5 つ)と、
    // 行を終える改行 1 つ。
    const known = try drawnLineFeeds(3, input);
    try testing.expectEqual(@as(usize, 2), known.max_before_last);
    try testing.expectEqual(@as(usize, 6), known.last);
}

test "Up and Down move between the lines of the buffer, before and after the history" {
    // 2行目から上へ動いて 1 行目の末尾に "!"、下へ戻って 2 行目の末尾に "?"。
    try expectMultiLines("(f\rxyz\x1b[A!\x1b[B?)\r", &.{"(f!\nxyz?)"});
    try expectMultiLines("(f\rxyz\x10!\x0e?)\r", &.{"(f!\nxyz?)"}); // Ctrl-P と Ctrl-N
}

test "up and down keep the column through a short line" {
    // 6 列目から、1 文字の行を通って、先頭の行の同じ列へ。
    try expectMultiLines("(abcdef\rx\rabcdef\x1b[A\x1b[A!\x05)\r", &.{"(abcde!f)\nx\nabcdef"});
    // 列の記憶は、ほかのキーで捨てる。`Ctrl-B` のあとの上矢印は、動いた先の列(0)から始まる。
    try expectMultiLines("(abcdef\rx\rabcdef\x1b[A\x02\x1b[A!\x05)\r", &.{"!(abcdef)\nx\nabcdef"});
}

test "the column is kept through Down and Ctrl-P and Ctrl-N, not only Up" {
    try expectMultiLines("(abcdef\rx\rabcdef\x1b[A\x1b[A\x1b[B\x1b[B!)\r", &.{"(abcdef\nx\nabcdef!)"});
    try expectMultiLines("(abcdef\rx\rabcdef\x10\x10\x0e\x0e!)\r", &.{"(abcdef\nx\nabcdef!)"});
}

test "End goes to the end of its own line, not of the text" {
    try expectMultiLines("(ab\rcd\x10\x1b[F)\r", &.{"(ab)\ncd"});
}

test "the newline that Enter inserts, and a move between lines, end a run of kills" {
    // Ctrl-W で "b" を切り、Enter で改行を入れてから Ctrl-W。2つは1項目にならない。
    try expectMultiLines("(a b\x17\r\x17\x19)\r", &.{"(a \n)"});
    // 行をまたぐ移動のあとの切り取りも、前の切り取りとは別の項目である。
    try expectMultiLines("(x\ry z\x17\x1b[A\x17\x19)\r", &.{"(x)\ny "});
}

test "Ctrl-A and Ctrl-E, Home and End go to the start and end of the line" {
    try expectMultiLines("(ab\rcd\x01!\x05?\x1b[H<\x1b[F>\x1b[A\x1b[A)\r", &.{"(ab)\n<!cd?>"});
}

test "Backspace at the start of a line joins it to the line before" {
    try expectMultiLines("(a\rb\x01\x7f)\r", &.{"(a)b"});
}

test "Delete at the end of a line joins the next line, and Ctrl-K takes the newline there" {
    try expectMultiLines("(a\rb\x10\x05\x1b[3~)\r", &.{"(a)b"});
    try expectMultiLines("(a\rb\x10\x05\x0b)\r", &.{"(a)b"});
    // 行の途中では、行末までだけを切る。
    try expectMultiLines("(ab\rcd\x10\x01\x06\x0b)\r", &.{"()\ncd"});
}

test "Ctrl-U cuts to the start of the line only, and Ctrl-W stops at a line's words" {
    try expectMultiLines("(f\rab cd\x15)\r", &.{"(f\n)"});
    try expectMultiLines("(f\rab cd\x17)\r", &.{"(f\nab )"});
}

test "an entry of several lines in the history comes back whole, and can be edited line by line" {
    try expectMultiLines("(f\r1)\r\x1b[A\r", &.{ "(f\n1)", "(f\n1)" });
    // 呼び出した直後はカーソルが末尾にあり、次の上矢印は項目の中の前の行へ動く。
    try expectMultiLines("(f\r1)\r\x1b[A\x1b[A!\x1b[B\r", &.{ "(f\n1)", "(f!\n1)" });
    // 項目の先頭の行からさらに上へ動くと、1つ古い項目になる。
    try expectMultiLines("(old)\r(f\r1)\r\x1b[A\x1b[A\x1b[A\r", &.{ "(old)", "(f\n1)", "(old)" });
    // 下へ動くと、新しい側へ戻り、打ちかけの行に着く。
    try expectMultiLines("(f\r1)\rx\x1b[A\x1b[B\r", &.{ "(f\n1)", "x" });
}

test "Ctrl-R finds a multi-line entry and takes it" {
    try expectMultiLines("(f\r(g 1))\r\x12g\x05\r", &.{ "(f\n(g 1))", "(f\n(g 1))" });
}

test "Ctrl-D in a buffer of several lines deletes a character, and Ctrl-C drops all of it" {
    try expectMultiLines("(a\rb\x10\x04)\r", &.{"()\nb"});
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var run = try runScript(&editor, "(a\rb\x03x)\r", 2);
    defer run.deinit();
    try testing.expect(run.results.items[0] == .interrupted);
    try testing.expectEqualStrings("x)", run.line(1));
}

test "undo takes back the newline that Enter inserted" {
    try expectMultiLines("(a\rb\x1f\x1f)\r", &.{"(a)"});
}

test "a recalled multi-line entry is drawn on as many rows as it has lines" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.addHistory("(f\n 1\n 2)");
    var run = try runScript(&editor, "\x1b[A\r", 1);
    defer run.deinit();
    // 先頭へ戻る移動は、描いた行数に合わせる(3行を描いたあと、カーソルは 3 行目にある)。
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "> (f\r\n...  1\r\n...  2)") != null);
}

test "the redraw after moving up goes back to the first row" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var run = try runScript(&editor, "(f\r1\x1b[A", 1);
    defer run.deinit();
    // 上へ動いたあとの再描画は、カーソルが 2 行目にいた分(1行)だけ上へ戻ってから描く。
    try testing.expect(std.mem.indexOf(u8, run.out.written(), "\x1b[1A\r\x1b[J> (f") != null);
}

test "random keys keep the buffer valid and the editor away from crashing" {
    var prng: std.Random.DefaultPrng = .init(0x7e);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "(", ")", "あ", "\r", "\r", "\x1b[A", "\x1b[B", "\x01", "\x05", "\x0b", "\x15", "\x17", "\x19", "\x1f", "\x7f", "\x14", "\x04", "\x1b[3~", "\x02", "\x06", "\x12", "\x07" };
    var script_bytes: std.ArrayList(u8) = .empty;
    defer script_bytes.deinit(testing.allocator);
    for (0..40) |_| {
        script_bytes.clearRetainingCapacity();
        for (0..60) |_| try script_bytes.appendSlice(testing.allocator, pieces[random.uintLessThan(usize, pieces.len)]);
        try script_bytes.append(testing.allocator, '\x03'); // 最後は必ず終える
        var editor: Editor = .init(testing.allocator);
        defer editor.deinit();
        var paren: ParenCheck = .{};
        editor.incomplete = paren.incomplete();
        var script: Script = .{ .bytes = script_bytes.items, .cols = random.intRangeAtMost(usize, 5, 40) };
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        while (true) {
            const r = try editor.read(script.terminal(), &out.writer, "> ");
            switch (r) {
                .line => |l| {
                    try testing.expect(std.unicode.utf8ValidateSlice(l));
                    try testing.expect(std.mem.indexOfScalar(u8, l, '\r') == null);
                    try editor.addHistory(l);
                },
                .end => break,
                .interrupted, .too_long => {},
            }
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}

/// 一時のディレクトリの中の履歴ファイルのパス。ユーザーの履歴には触れない。
const TempHistory = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !TempHistory {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        const path = try std.Io.Dir.path.join(testing.allocator, &.{ dir, "history" });
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TempHistory) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn contents(self: *TempHistory) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, "history", testing.allocator, .limited(1 << 20));
    }
};

test "an entry the editor records is appended to the history file, one line each" {
    var t = try TempHistory.init();
    defer t.deinit();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.attachHistoryFile(testing.io, t.path);
    try editor.addHistory("(a)");
    try editor.addHistory("(f\n 1)");
    // 空の項目と、直前と同じ項目は、記録されないので、ファイルにも足されない。
    try editor.addHistory("  ");
    try editor.addHistory("(f\n 1)");
    const bytes = try t.contents();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("(a)\n(f\\n 1)\n", bytes);
}

test "an editor that attaches the history file starts with its entries, and does not write them back" {
    var t = try TempHistory.init();
    defer t.deinit();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "history", .data = "(old)\n(f\\n 1)\n" });
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.attachHistoryFile(testing.io, t.path);
    try testing.expectEqual(@as(usize, 2), editor.history.len());
    // 上矢印で、読み込んだ項目(複数行を含む)を呼び出せる。
    var run = try runScript(&editor, "\x1b[A\r", 1);
    defer run.deinit();
    try testing.expectEqualStrings("(f\n 1)", run.line(0));
    // 読み込んだだけでは、ファイルは変わらない(`runScript` が返した行は、履歴に1項目足すが、
    // 同じ項目なので記録されない)。
    const bytes = try t.contents();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("(old)\n(f\\n 1)\n", bytes);
}

test "the lines the editor reads are saved by a later editor" {
    var t = try TempHistory.init();
    defer t.deinit();
    {
        var first: Editor = .init(testing.allocator);
        defer first.deinit();
        try first.attachHistoryFile(testing.io, t.path);
        var run = try runScript(&first, "(a)\r(b)\r", 2);
        defer run.deinit();
        for (0..2) |i| try first.addHistory(run.line(i));
    }
    var second: Editor = .init(testing.allocator);
    defer second.deinit();
    try second.attachHistoryFile(testing.io, t.path);
    var run = try runScript(&second, "\x1b[A\x1b[A\r", 1);
    defer run.deinit();
    try testing.expectEqualStrings("(a)", run.line(0));
}

test "an editor with no history file, or one that cannot be written, goes on" {
    var t = try TempHistory.init();
    defer t.deinit();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    // 親のディレクトリが無いパス。読み込みも書き込みも失敗するが、止まらない。
    const missing = try std.Io.Dir.path.join(testing.allocator, &.{ t.path, "no", "history" });
    defer testing.allocator.free(missing);
    try editor.attachHistoryFile(testing.io, missing);
    try editor.addHistory("(a)");
    try testing.expectEqual(@as(usize, 1), editor.history.len());
}

test "an entry with a trailing newline is saved as one correct line" {
    var t = try TempHistory.init();
    defer t.deinit();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.attachHistoryFile(testing.io, t.path);
    try editor.addHistory("(f\n 1)\n");
    try editor.addHistory("(g)\r\n");
    const bytes = try t.contents();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("(f\\n 1)\n(g)\n", bytes);
}

// ---- 補完(9b-2) ----

/// 名前の集合を持ち、接頭辞で絞って返す問い合わせ。`boundNames` と同じく、バイト順に返す。
const NameSet = struct {
    names: []const []const u8,
    queries: usize = 0,

    fn complete(self: *NameSet) Complete {
        return .{ .ctx = self, .func = query };
    }

    fn query(ctx: *anyopaque, alloc: Allocator, prefix: []const u8) Allocator.Error![]const []const u8 {
        const self: *NameSet = @ptrCast(@alignCast(ctx));
        self.queries += 1;
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(alloc);
        for (self.names) |n| {
            if (std.mem.startsWith(u8, n, prefix)) try list.append(alloc, n);
        }
        return list.toOwnedSlice(alloc);
    }
};

const sample_names: []const []const u8 = &.{ "call-with-values", "call/cc", "car", "cdr", "display", "dynamic-wind" };

fn expectCompleted(names: []const []const u8, bytes: []const u8, expected: []const []const u8) !void {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = names };
    editor.complete = set.complete();
    var run = try runScript(&editor, bytes, expected.len);
    defer run.deinit();
    try testing.expectEqual(expected.len, run.results.items.len);
    for (expected, 0..) |e, i| try testing.expectEqualStrings(e, run.line(i));
}

test "Tab with one candidate completes the name" {
    try expectCompleted(sample_names, "(dis\t\r", &.{"(display"});
    try expectCompleted(sample_names, "(ca\x01\x06\x06\x06\x06\t\r", &.{"(ca"}); // 候補は2つ、補う文字はない
}

test "Tab with several candidates extends to their common prefix" {
    try expectCompleted(sample_names, "(cal\t\r", &.{"(call"});
    try expectCompleted(sample_names, "(c\t\r", &.{"(c"});
    // `d` は display と dynamic-wind の2つで、共通の接頭辞は `d` だけである。
    try expectCompleted(sample_names, "(d\t\r", &.{"(d"});
}

test "Tab completes the word before the cursor and leaves the text after it" {
    try expectCompleted(sample_names, "(dis 1)\x02\x02\x02\t\r", &.{"(display 1)"});
}

test "Tab with no candidate, or on a complete name, changes nothing" {
    try expectCompleted(sample_names, "(zzz\t\r", &.{"(zzz"});
    try expectCompleted(sample_names, "(car\t\r", &.{"(car"});
    try expectCompleted(sample_names, "(display\t\r", &.{"(display"});
}

test "Tab is a character where there is no word to complete" {
    try expectCompleted(sample_names, "\t\r", &.{"\t"});
    try expectCompleted(sample_names, "(car \t\r", &.{"(car \t"});
    try expectCompleted(sample_names, "(car)\t\r", &.{"(car)\t"});
    try expectCompleted(sample_names, "#t\t\r", &.{"#t\t"});
}

test "Tab does not complete in a string, a line comment or a bar symbol" {
    try expectCompleted(sample_names, "\"dis\t\r", &.{"\"dis\t"});
    try expectCompleted(sample_names, "; dis\t\r", &.{"; dis\t"});
    try expectCompleted(sample_names, "|dis\t\r", &.{"|dis\t"});
    // 閉じた文字列のあとは、補完する。
    try expectCompleted(sample_names, "\"a\" dis\t\r", &.{"\"a\" display"});
}

test "Tab is a character when there is no query" {
    try expectLines("(dis\t\r", &.{"(dis\t"});
}

test "a name that needs bars is not a candidate" {
    try expectCompleted(&.{ "a b", "a|c", "ax" }, "a\t\r", &.{"ax"});
}

test "Tab inside a bracketed paste is not a completion" {
    try expectCompleted(sample_names, paste_on ++ "(dis\t" ++ paste_off ++ "\r", &.{"(dis\t"});
    // 貼り付けのあとの `Tab` は、補完である。
    try expectCompleted(sample_names, paste_on ++ "(dis" ++ paste_off ++ "\t\r", &.{"(display"});
}

test "the query is asked on every completing Tab, and not for the Tab that goes in as a character" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    var run = try runScript(&editor, "(dis\t\t \t\r", 1);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 2), set.queries);
}

test "the second Tab lists the candidates under the line, and the line is drawn again" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    // 1回目は、補う文字が無いので何もしない。2回目で一覧する。
    var script: Script = .{ .bytes = "(call\t\t\r", .cols = 40 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const r = try editor.read(script.terminal(), &out.writer, "> ");
    try testing.expectEqualStrings("(call", r.line);
    const list = "\ncall-with-values  call/cc\n";
    const at = std.mem.indexOf(u8, out.written(), list) orelse return error.TestExpectedList;
    // 一覧は1回だけで、そのあとに行を描き直す。
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "call/cc"));
    try testing.expect(std.mem.indexOf(u8, out.written()[at + list.len ..], "> (call") != null);
}

test "the first Tab that cannot extend lists nothing, and another key between two Tabs resets the streak" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    var script: Script = .{ .bytes = "(call\t\x06\t\r", .cols = 40 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    try testing.expect(std.mem.indexOf(u8, out.written(), "call/cc\n") == null);
}

test "typing a character between two Tabs resets the streak, so the second Tab does not list" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    var script: Script = .{ .bytes = "(call\tx\x7f\t\r", .cols = 40 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const r = try editor.read(script.terminal(), &out.writer, "> ");
    try testing.expectEqualStrings("(call", r.line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "call/cc") == null);
}

test "after a list in a multi-line expression the line is drawn from a fresh state, with no move up" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    var script: Script = .{ .bytes = "(a\r(call\t\t", .cols = 40 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    const list = "call-with-values  call/cc\n";
    const at = std.mem.indexOf(u8, out.written(), list) orelse return error.TestExpectedList;
    const after = out.written()[at + list.len ..];
    // 一覧の下は、新しい行頭である。前回の状態が残っていれば、`CSI n A` で一覧の上へ戻ってしまう。
    try testing.expect(std.mem.indexOf(u8, after, "A") == null);
    try testing.expect(std.mem.indexOf(u8, after, "(call") != null);
}

test "many candidates are counted, not listed" {
    var many: [30][]const u8 = undefined;
    var bufs: [30][4]u8 = undefined;
    for (&many, 0..) |*m, i| m.* = std.fmt.bufPrint(&bufs[i], "x{d:0>2}", .{i}) catch unreachable;
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var set: NameSet = .{ .names = &many };
    editor.complete = set.complete();
    var script: Script = .{ .bytes = "x\t\t\r", .cols = 10, .height = 10 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const r = try editor.read(script.terminal(), &out.writer, "> ");
    try testing.expectEqualStrings("x", r.line);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\n30 candidates\n") != null);
}

test "the list under a windowed edit line is followed by a window, not by the whole text" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    var paren: ParenCheck = .{};
    editor.incomplete = paren.incomplete();
    var set: NameSet = .{ .names = sample_names };
    editor.complete = set.complete();
    // 高さ 5 の端末で、5 行を超える式の途中で一覧する。入力の終わりで読みを終えるので、一覧のあとの
    // 出力は、行の描き直しだけである。
    var script: Script = .{ .bytes = "(a\rb\rc\rd\re\rf\r(call\t\t", .cols = 40, .height = 5 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try editor.read(script.terminal(), &out.writer, "> ");
    const list = "call-with-values  call/cc\n";
    const at = std.mem.indexOf(u8, out.written(), list) orelse return error.TestExpectedList;
    const after = out.written()[at + list.len ..];
    try testing.expect(std.mem.indexOf(u8, after, "(call") != null);
    try testing.expect(std.mem.count(u8, after, "\n") <= 4);
}

test "completion agrees with the definition of a prefix on random names and lines" {
    var prng: std.Random.DefaultPrng = .init(0x9b2);
    const rand = prng.random();
    const alphabet = "ab-c";
    for (0..400) |_| {
        var storage: [12][5]u8 = undefined;
        var names: [12][]const u8 = undefined;
        const count = rand.uintAtMost(usize, 12);
        for (0..count) |i| {
            const len = 1 + rand.uintLessThan(usize, 4);
            for (0..len) |k| storage[i][k] = alphabet[rand.uintLessThan(usize, alphabet.len)];
            names[i] = storage[i][0..len];
        }
        std.mem.sort([]const u8, names[0..count], {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        var word: [3]u8 = undefined;
        const wlen = 1 + rand.uintLessThan(usize, 3);
        for (0..wlen) |k| word[k] = alphabet[rand.uintLessThan(usize, alphabet.len)];
        // 期待: 接頭辞の一致の定義から、候補を1文字ずつ数えて求める。
        var matches: [12][]const u8 = undefined;
        var m: usize = 0;
        for (names[0..count]) |n| {
            if (n.len >= wlen and std.mem.eql(u8, n[0..wlen], word[0..wlen])) {
                matches[m] = n;
                m += 1;
            }
        }
        var expected_len: usize = wlen;
        if (m > 0) {
            while (true) {
                const first = matches[0];
                if (expected_len >= first.len) break;
                var all = true;
                for (matches[1..m]) |n| {
                    if (expected_len >= n.len or n[expected_len] != first[expected_len]) all = false;
                }
                if (!all) break;
                expected_len += 1;
            }
        }
        const expected_text = if (m > 0) matches[0][0..expected_len] else word[0..wlen];
        var input: [8]u8 = undefined;
        @memcpy(input[0..wlen], word[0..wlen]);
        input[wlen] = '\t';
        input[wlen + 1] = '\r';
        var editor: Editor = .init(testing.allocator);
        defer editor.deinit();
        var set: NameSet = .{ .names = names[0..count] };
        editor.complete = set.complete();
        var run = try runScript(&editor, input[0 .. wlen + 2], 1);
        defer run.deinit();
        try testing.expectEqualStrings(expected_text, run.line(0));
    }
}
