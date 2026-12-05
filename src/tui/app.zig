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
//!
//! この版の制約: 評価の間は、画面が更新されず、端末が元の設定(エコーあり)に戻るので、打鍵のエコーが
//! 画面に出うる。評価中のプログラムの `read` は標準入力から読む(入力欄は使わない)。

const std = @import("std");
const sucheme = @import("sucheme");
const line_editor = @import("../line_editor/root.zig");
const screen = @import("screen.zig");
const history = @import("history.zig");
const recorder = @import("recorder.zig");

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
    history: *const history.History,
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

    /// The panes for the size the terminal has now. 高さが分からないときは、24 行とみなす。
    fn currentLayout(self: *const PaneTerminal) screen.Layout {
        return screen.layout(self.inner.rows() orelse 24, self.inner.columns());
    }

    /// Draws the whole screen. 書き込みの失敗は、描けなかっただけなので、読み取りの側では扱わない
    /// (出力が閉じていれば、次の描画か、読み手の描画が、同じ失敗を報告する)。
    fn repaint(self: *PaneTerminal) void {
        // 履歴が許す範囲に詰められた位置を、覚え直す(末尾より下、先頭より上へは行かない)。
        self.scroll = screen.draw(self.out, self.gpa, self.currentLayout(), self.history, .{ .scroll = self.scroll, .color = self.color }) catch return;
        self.out.flush() catch return;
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
        self.repaint();
    }

    fn finishFn(ctx: *anyopaque) void {
        const self: *PaneTerminal = @ptrCast(@alignCast(ctx));
        self.inner.finish();
    }

    fn readByteFn(ctx: *anyopaque) lr.ReadByteError!?u8 {
        const self: *PaneTerminal = @ptrCast(@alignCast(ctx));
        if (self.ahead_pos < self.ahead_len) {
            const b = self.ahead[self.ahead_pos];
            self.ahead_pos += 1;
            return b;
        }
        // `ESC` のあとが `[ 5 ~` か `[ 6 ~` なら、ページの移動である。違う時点で、読んだ分を戻して、`ESC` を返す。
        // 行編集も、未完の列のあとの1バイトを待つので、ここで待っても、打鍵の扱いは変わらない。
        // 列の途中で大きさの変化に中断されたときは、読んだ分を `partial` に覚え、次の読み取りが続きを照合する。
        var seq: [4]u8 = self.partial;
        var n: usize = self.partial_len;
        self.partial_len = 0;
        if (n == 0) {
            const first = (try self.readInner()) orelse return null;
            if (first != 0x1B) return first;
            seq[0] = 0x1B;
            n = 1;
        }
        while (n < seq.len) {
            const b = (self.readInner() catch |e| {
                self.partial = seq;
                self.partial_len = n;
                return e;
            }) orelse {
                // 入力が尽きた。読んだ分は、`ESC` に続けて返し、そのあとで入力の終わりになる。
                self.putBack(seq[1..n]);
                return 0x1B;
            };
            const ok = switch (n) {
                1 => b == '[',
                2 => b == '5' or b == '6',
                else => b == '~',
            };
            if (!ok) {
                seq[n] = b;
                self.putBack(seq[1 .. n + 1]);
                return 0x1B;
            }
            seq[n] = b;
            n += 1;
        }
        self.page(seq[2] == '5');
        return error.Resized;
    }

    fn columnsFn(ctx: *anyopaque) usize {
        const self: *const PaneTerminal = @ptrCast(@alignCast(ctx));
        return self.inner.columns();
    }

    fn rowsFn(ctx: *anyopaque) ?usize {
        const self: *const PaneTerminal = @ptrCast(@alignCast(ctx));
        return self.currentLayout().input_rows;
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
};

/// Exit status when the screen cannot be set up.
pub const exit_unavailable: u8 = 69;

/// The status the exit code of `exit` gives: its low 8 bits.
fn exitStatus(code: i32) u8 {
    return @truncate(@as(u32, @bitCast(code)));
}

/// Evaluates the pending input of `session`; a `Ctrl-C` during the evaluation sets its interrupt request.
fn evalWatched(session: *Session, out: *std.Io.Writer) std.Io.Writer.Error!Session.Outcome {
    line_editor.eval_interrupt.arm(session.interruptRequest());
    defer line_editor.eval_interrupt.disarm();
    return session.evalPending(out);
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

    var session: Session = undefined;
    try session.init(gpa, .{
        .files = options.files,
        .console_in = stdin,
        .console_out = &sinks.output.writer,
        .console_err = &sinks.stderr.writer,
        .environ = options.environ,
    });
    defer session.deinit();

    var pane: PaneTerminal = .{
        .inner = os_terminal.terminal(),
        .out = out,
        .history = &hist,
        .gpa = gpa,
        .color = colorEnabled(options.environ),
    };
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
    reader.setContinuationPrompt(continuation_prompt);

    while (true) {
        const line = switch (try reader.read(out, if (!session.hasPending()) prompt else continuation_prompt)) {
            .line => |l| l,
            .end => break,
            .interrupted => {
                session.discardPending();
                continue;
            },
            .too_long => {
                try showError(gpa, &hist, "the line does not fit in the input", .{});
                session.discardPending();
                continue;
            },
        };
        // 式を確定したら、履歴は末尾へ戻る(これから出る結果が見える)。
        pane.scroll = 0;
        switch (try session.feed(line)) {
            .more => continue,
            .overflow => {
                try showError(gpa, &hist, "the input does not fit in {d} bytes, newline included", .{Session.max_input});
                continue;
            },
            .ready => {},
        }
        try reader.addHistory(session.pendingText());
        if (try evalAndShow(gpa, &session, &hist, &rec, &sinks.value.writer, true)) |status| return status;
    }
    return 0;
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

/// Evaluates the pending input of `session`, and adds the input, what it wrote and how it ended to `hist`.
/// Returns the exit status when the program called `exit`, and null otherwise.
///
/// `value` は、結果の値の書き手で、プログラムの出力と標準エラーの書き手とともに、`rec` に書く。上限に
/// 達したとき、評価は止まり、そこまでに書いたものを残して、止めたことを書く。`watch` が真のとき、評価の間の
/// `Ctrl-C` が評価を止める。
fn evalAndShow(gpa: Allocator, session: *Session, hist: *history.History, rec: *recorder.Recorder, value: *std.Io.Writer, comptime watch: bool) !?u8 {
    try hist.begin(session.pendingText());
    rec.reset();
    const evaluated = if (watch) evalWatched(session, value) else session.evalPending(value);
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
        .failed => try addError(gpa, hist, "{s}", .{session.diagnostic()}),
        .interrupted => try hist.add(.note, "interrupted\n"),
    }
    return null;
}

/// Adds an error message, as an error line, to the newest entry.
fn addError(gpa: Allocator, hist: *history.History, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const text = try std.fmt.allocPrint(gpa, fmt ++ "\n", args);
    defer gpa.free(text);
    try hist.add(.err, text);
}

/// Adds an error message that came with no input, as an entry of its own.
fn showError(gpa: Allocator, hist: *history.History, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    try hist.begin("");
    try addError(gpa, hist, fmt, args);
}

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
    session: Session = undefined,
    hist: history.History = undefined,
    rec: recorder.Recorder = undefined,
    sinks: Sinks = undefined,

    /// 書き手は、置き場所が決まってから(`start`)作る。書き手は、自分の持ち主を指す。
    fn start(self: *Rig, limits: recorder.Limits) !void {
        self.hist = .init(testing.allocator);
        self.rec = .init(testing.allocator, &self.hist, limits);
        self.sinks = .init(&self.rec);
        try self.session.init(testing.allocator, .{ .console_out = &self.sinks.output.writer, .console_err = &self.sinks.stderr.writer });
    }

    fn deinit(self: *Rig) void {
        self.session.deinit();
        self.rec.deinit();
        self.hist.deinit();
    }

    /// Feeds `line` and evaluates it, as `run` does for a closed expression.
    fn eval(self: *Rig, line: []const u8) !?u8 {
        try testing.expectEqual(Session.Feed.ready, try self.session.feed(line));
        return evalAndShow(testing.allocator, &self.session, &self.hist, &self.rec, &self.sinks.value.writer, false);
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

test "exitStatus keeps the low 8 bits of the exit code" {
    try testing.expectEqual(@as(u8, 3), exitStatus(3));
    try testing.expectEqual(@as(u8, 255), exitStatus(-1));
    try testing.expectEqual(@as(u8, 0), exitStatus(256));
}
