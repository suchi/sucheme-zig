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
//! - 出力欄: 評価の結果、プログラムの出力、誤りの説明を、端末へは書かず、いったんバッファに受けて、
//!   行に分けて `Transcript` に足す。次の読み始めに、全体を描き直す。
//!
//! この版の制約: 評価の間は、画面が更新されず、端末が元の設定(エコーあり)に戻るので、打鍵のエコーが
//! 画面に出うる。評価中のプログラムの `read` は標準入力から読む(入力欄は使わない)。結果と誤りの出力は、
//! 見分けずに、書いた順(結果、続いて標準エラー)で並ぶ。履歴のスクロールと見分けは 10c の範囲である。

const std = @import("std");
const sucheme = @import("sucheme");
const line_editor = @import("../line_editor/root.zig");
const screen = @import("screen.zig");

const Session = sucheme.Session;
const Allocator = std.mem.Allocator;
const lr = line_editor.line_reader;
const term_os = lr.term_os;

/// The prompt for the first line of an expression, and for the lines that follow while it is open.
pub const prompt = "> ";
pub const continuation_prompt = "... ";

/// The terminal wrapped for the input pane: the editor sees a terminal as high as the pane, and the whole
/// screen is drawn when reading starts and when the size changes.
///
/// 行編集は、描く位置を、カーソルの現在位置から数える。入力欄の先頭にカーソルを置くのは、画面を描く
/// 関数(`screen.draw`)で、ここでは、読み始め(`begin`)と、大きさの変化(`readByte` の `Resized`)の
/// あとに呼ぶ。大きさの変化を受けた読み手は、描画の状態を捨てて描き直す(`Editor.read`)。
pub const PaneTerminal = struct {
    inner: lr.Terminal,
    out: *std.Io.Writer,
    transcript: *const screen.Transcript,
    gpa: Allocator,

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
        screen.draw(self.out, self.gpa, self.currentLayout(), self.transcript) catch return;
        self.out.flush() catch return;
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
        return self.inner.readByte() catch |e| switch (e) {
            error.Resized => {
                self.repaint();
                return error.Resized;
            },
            error.ReadFailed => return error.ReadFailed,
        };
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

    var transcript: screen.Transcript = .init(gpa);
    defer transcript.deinit();
    // 評価の出力は、端末へ書かず、ここに受ける。`current-error-port` への書き込みも、別のバッファに受ける。
    // 大きさを決めて固定する。収まらない出力は、評価を止める(`evalAndShow`)。
    const result_buffer = try gpa.alloc(u8, max_output_bytes);
    defer gpa.free(result_buffer);
    var result: std.Io.Writer = .fixed(result_buffer);
    const diagnostics_buffer = try gpa.alloc(u8, max_diagnostic_bytes);
    defer gpa.free(diagnostics_buffer);
    var diagnostics: std.Io.Writer = .fixed(diagnostics_buffer);

    var session: Session = undefined;
    try session.init(gpa, .{
        .files = options.files,
        .console_in = stdin,
        .console_err = &diagnostics,
        .environ = options.environ,
    });
    defer session.deinit();

    var pane: PaneTerminal = .{ .inner = os_terminal.terminal(), .out = out, .transcript = &transcript, .gpa = gpa };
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
                try transcript.append("error: the line does not fit in the input\n");
                session.discardPending();
                continue;
            },
        };
        switch (try session.feed(line)) {
            .more => continue,
            .overflow => {
                try showLine(gpa, &transcript, "error: the input does not fit in {d} bytes, newline included", .{Session.max_input});
                continue;
            },
            .ready => {},
        }
        try reader.addHistory(session.pendingText());
        if (try evalAndShow(gpa, &session, &transcript, &result, &diagnostics, true)) |status| return status;
    }
    return 0;
}

/// The most bytes the output of one evaluation can take, and the most it can write to `current-error-port`.
///
/// Why: 出力欄に見えるのは末尾の数行だけだが、評価の間、出力はバッファに溜まる。上限が無いと、出力し続ける
/// 式が、メモリを使い続け、評価のあとの描き直しを遅らせる。収まらなくなったら、評価を止める。
pub const max_output_bytes: usize = 1024 * 1024;
pub const max_diagnostic_bytes: usize = 64 * 1024;

/// Evaluates the pending input of `session`, and adds the input, what it wrote and how it ended to `transcript`.
/// Returns the exit status when the program called `exit`, and null otherwise.
///
/// `result` と `diagnostics` は、固定の大きさの書き手である。収まらなくなったとき、評価は誤りで止まり、
/// そこまでに書いたものを足して、止めたことを書く。`watch` が真のとき、評価の間の `Ctrl-C` が評価を止める。
fn evalAndShow(gpa: Allocator, session: *Session, transcript: *screen.Transcript, result: *std.Io.Writer, diagnostics: *std.Io.Writer, comptime watch: bool) !?u8 {
    try transcript.appendPrefixed(prompt, continuation_prompt, session.pendingText());
    result.end = 0;
    diagnostics.end = 0;
    const evaluated = if (watch) evalWatched(session, result) else session.evalPending(result);
    const outcome: ?Session.Outcome = evaluated catch |e| switch (e) {
        error.WriteFailed => null,
    };
    try transcript.append(result.buffered());
    try transcript.append(diagnostics.buffered());
    switch (outcome orelse {
        // 書き込みに失敗した書き手は、容量いっぱいまで書いて止まる(`std.Io.Writer.fixed`)ので、満杯の方が原因である。
        // 満杯でない書き手を、原因にしない。結果の書き手が満杯なら、そちらを先に疑う。
        if (result.end == result.buffer.len) {
            try showLine(gpa, transcript, "error: the output does not fit in {d} bytes; the evaluation was stopped", .{result.buffer.len});
        } else {
            try showLine(gpa, transcript, "error: the output to the standard error does not fit in {d} bytes; the evaluation was stopped", .{diagnostics.buffer.len});
        }
        return null;
    }) {
        .finished => {},
        .exited => |code| return exitStatus(code),
        .failed => try showLine(gpa, transcript, "error: {s}", .{session.diagnostic()}),
        .interrupted => try transcript.append("interrupted\n"),
    }
    return null;
}

/// Adds one formatted line to `transcript`.
fn showLine(gpa: Allocator, transcript: *screen.Transcript, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const text = try std.fmt.allocPrint(gpa, fmt ++ "\n", args);
    defer gpa.free(text);
    try transcript.append(text);
}

// ---- tests ----

const testing = std.testing;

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
    var transcript: screen.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try transcript.append("> (+ 1 1)\n2\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .transcript = &transcript, .gpa = testing.allocator };
    var editor: line_editor.line_reader.Editor = .init(testing.allocator);
    defer editor.deinit();
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectEqual(@as(?usize, screen.input_height), term.rows());
    // 画面は、区切り線と入力欄の領域を含めて、1回描かれている。
    const frame = out.written();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[20;1H2\x1b[K") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[22;24r\x1b[22;1H\x1b[J") != null);
    // 行編集は、その高さで描き、行を返す。
    const r = try editor.read(term, &out.writer, prompt);
    try testing.expectEqualStrings("(+ 1 2)", r.line);
}

test "a resize redraws the whole screen for the new size before the editor draws again" {
    var script: lr.Script = .{ .bytes = "ab\r", .height = 24, .cols = 80, .resize_at = 1, .resize_to = .{ .height = 10, .cols = 40 } };
    var transcript: screen.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .transcript = &transcript, .gpa = testing.allocator };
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
    var transcript: screen.Transcript = .init(testing.allocator);
    defer transcript.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pane: PaneTerminal = .{ .inner = scripted(&script), .out = &out.writer, .transcript = &transcript, .gpa = testing.allocator };
    const term = pane.terminal();
    try term.begin();
    defer term.finish();
    try testing.expectEqual(@as(?usize, 1), term.rows());
    try testing.expect(std.mem.indexOf(u8, out.written(), "terminal too small") != null);
}

/// What `evalAndShow` needs for one evaluation, set up as `run` does, with small buffers.
const Rig = struct {
    session: Session = undefined,
    transcript: screen.Transcript,
    result_buffer: [64]u8 = undefined,
    diagnostics_buffer: [64]u8 = undefined,
    result: std.Io.Writer = undefined,
    diagnostics: std.Io.Writer = undefined,

    /// 評価に使う書き手は、置き場所が決まってから(`start`)作る。書き手は、自分の持ち主のバッファを指す。
    fn start(self: *Rig) !void {
        self.transcript = .init(testing.allocator);
        self.result = .fixed(&self.result_buffer);
        self.diagnostics = .fixed(&self.diagnostics_buffer);
        try self.session.init(testing.allocator, .{ .console_err = &self.diagnostics });
    }

    fn deinit(self: *Rig) void {
        self.session.deinit();
        self.transcript.deinit();
    }

    /// Feeds `line` and evaluates it, as `run` does for a closed expression.
    fn eval(self: *Rig, line: []const u8) !?u8 {
        try testing.expectEqual(Session.Feed.ready, try self.session.feed(line));
        return evalAndShow(testing.allocator, &self.session, &self.transcript, &self.result, &self.diagnostics, false);
    }

    fn expectLines(self: *const Rig, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, self.transcript.lines.items.len);
        for (expected, self.transcript.lines.items) |e, line| try testing.expectEqualStrings(e, line);
    }
};

test "an evaluation adds the input with its prompt, then the result" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 2)"));
    try rig.expectLines(&.{ "> (+ 1 2)", "3" });
    // 閉じた式が複数の行にまたがるときは、2行目から継続のプロンプトを付ける。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(define\n  x 5)"));
    try rig.expectLines(&.{ "> (+ 1 2)", "3", "> (define", "...   x 5)" });
}

test "an error adds its description after the input, and the session goes on" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(car 5)"));
    try testing.expectEqual(@as(usize, 2), rig.transcript.lines.items.len);
    try testing.expectEqualStrings("> (car 5)", rig.transcript.lines.items[0]);
    try testing.expect(std.mem.startsWith(u8, rig.transcript.lines.items[1], "error: "));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 1)"));
    try testing.expectEqualStrings("2", rig.transcript.lines.items[rig.transcript.lines.items.len - 1]);
}

test "what the program wrote comes before the error that ended it, and the standard error output follows the result" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(begin (display \"out\") (write-string \"err\\n\" (current-error-port)) (car 1))"));
    const lines = rig.transcript.lines.items;
    try testing.expectEqualStrings("out", lines[lines.len - 4 + 1]);
    try testing.expectEqualStrings("err", lines[lines.len - 4 + 2]);
    try testing.expect(std.mem.startsWith(u8, lines[lines.len - 1], "error: "));
}

test "an output to the standard error that does not fit stops the evaluation, and the message names the standard error and its size" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    // 標準エラーの書き手は 64 バイト。結果の書き手(同じく 64 バイト)には、何も書かない。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(let loop () (write-string \"0123456789\" (current-error-port)) (loop))"));
    const lines = rig.transcript.lines.items;
    try testing.expect(std.mem.startsWith(u8, lines[lines.len - 2], "0123456789"));
    try testing.expectEqualStrings("error: the output to the standard error does not fit in 64 bytes; the evaluation was stopped", lines[lines.len - 1]);
    // 結果の書き手が溢れたときは、結果の出力としての文言である(上のテストと同じ容量)。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(let loop () (display \"0123456789\") (loop))"));
    try testing.expectEqualStrings("error: the output does not fit in 64 bytes; the evaluation was stopped", rig.transcript.lines.items[rig.transcript.lines.items.len - 1]);
}

test "what an evaluation wrote to the standard error is not shown again by the next evaluation" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(write-string \"first\\n\" (current-error-port))"));
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 1 1)"));
    try rig.expectLines(&.{ "> (import (scheme write))", "> (write-string \"first\\n\" (current-error-port))", "first", "> (+ 1 1)", "2" });
}

test "exit ends the loop with the status from its argument, and what it wrote is kept in the transcript" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write) (scheme process-context))"));
    try testing.expectEqual(@as(?u8, 3), try rig.eval("(begin (display \"bye\") (exit 3))"));
    const lines = rig.transcript.lines.items;
    try testing.expectEqualStrings("bye", lines[lines.len - 1]);
    // 下位8ビットだけが終了ステータスになる。
    try testing.expectEqual(@as(?u8, 1), try rig.eval("(exit 257)"));
}

test "an output that does not fit stops the evaluation, keeps what fit, and says so; the session goes on" {
    var rig: Rig = .{ .transcript = undefined };
    try rig.start();
    defer rig.deinit();
    try testing.expectEqual(@as(?u8, null), try rig.eval("(import (scheme write))"));
    // 結果の書き手は 64 バイト。止まらずに出し続ける式で、上限に届く。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(let loop () (display \"0123456789\") (loop))"));
    const lines = rig.transcript.lines.items;
    try testing.expect(std.mem.startsWith(u8, lines[lines.len - 2], "0123456789"));
    try testing.expect(std.mem.startsWith(u8, lines[lines.len - 1], "error: the output does not fit in "));
    // 止めた評価のあとも、セッションは続き、定義も使える。
    try testing.expectEqual(@as(?u8, null), try rig.eval("(+ 20 22)"));
    try testing.expectEqualStrings("42", rig.transcript.lines.items[rig.transcript.lines.items.len - 1]);
}

test "exitStatus keeps the low 8 bits of the exit code" {
    try testing.expectEqual(@as(u8, 3), exitStatus(3));
    try testing.expectEqual(@as(u8, 255), exitStatus(-1));
    try testing.expectEqual(@as(u8, 0), exitStatus(256));
}
