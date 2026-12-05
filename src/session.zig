//! Session: the entry a presentation layer uses to run Scheme (ADR-0059).
//!
//! 表示の層(ネイティブの REPL、これから足す TUI)は、`Interpreter` の内部を直接触らず、この型を通して
//! 使う。端末にも画面にも触れず、信号も扱わない。入力(行、補完と完結判定の問い合わせ、中断の要求)を受け、
//! 出力(結果とプログラムの出力は、渡された書き手へ。誤りの説明、継続行かどうか、束縛名は、値で)を返す。
//! プロセスの内に閉じた Zig の型で、プロセスをまたぐ通信の形は決めない(ADR-0059 の決定3)。
//!
//! 持つもの: 評価(一度に走らせる機械の歩数を区切り、中断の要求を見る)、継続行の保留と完結判定、
//! 補完の候補の問い合わせ。持たないもの: プロンプト、`error: ` などの文面、履歴、端末、信号。
//! それらは表示の層が決める。

const std = @import("std");
const sucheme = @import("sucheme.zig");
const resolve = @import("resolve.zig");
const positions = @import("positions.zig");

/// The most bytes of pending input a session holds, newline included.
///
/// 継続行で保留する入力の合計の上限である。収まらない入力は、`feed` が `.overflow` で断る。
pub const max_input = 64 * 1024;

/// The machine steps one slice of an evaluation runs before the session looks at the evaluation again.
///
/// Why: 周回のたびに、`stepEval` の出入り(予算の設定、停止した機械のレジスタの書き出しと
/// 読み戻し、GC の確認)の費用がかかる。値が小さいほど、その費用が評価の費用に占める割合が
/// 増える。大きくしても、割り込みへの応答は遅れない。割り込みの印は、機械が1歩ごとに見て
/// 返る(`Machine.step`)ので、応答の遅れは周回の長さでなく、1歩の長さで決まる(ADR-0057)。
/// 値を決めた測定は、9e-1 と 9e-2 の PR にある。
pub const eval_step_budget: u64 = 10_000;

comptime {
    // 0 では、周回が1歩も進まない。
    std.debug.assert(eval_step_budget > 0);
}

/// A place in the input: a line and a column, both counted from 1, the column in characters.
pub const Location = positions.Location;

/// What `Session.init` takes besides the allocator.
pub const Options = struct {
    /// Where the files of libraries are opened from, or null for none.
    files: ?resolve.Files = null,
    /// What the program's `read` reads from, or null for no console input.
    console_in: ?*std.Io.Reader = null,
    /// Where the program's console output (`display` and the like) writes to, or null to write where the results go.
    ///
    /// 表示の層が、プログラムの出力と結果の値を見分けるために渡す(スライス 10c)。同じ書き手を渡すか、null
    /// なら、これまでどおり、結果と同じ書き手に、書いた順に並ぶ。
    console_out: ?*std.Io.Writer = null,
    /// Where the program's `current-error-port` writes to, or null to write where the results go.
    console_err: ?*std.Io.Writer = null,
    /// What `(command-line)` gives: the name of the interpreter for a session without a program.
    command_line: []const []const u8 = &.{sucheme.name},
    /// The variables `(get-environment-variable)` reads, or null for none.
    environ: ?*const std.process.Environ.Map = null,
};

/// How `Session.eval` ended, when it did not fail to write.
pub const Outcome = union(enum) {
    /// Every datum was evaluated.
    finished,
    /// A request in `interruptRequest` stopped the evaluation. Definitions stay; `dynamic-wind`'s `after`
    /// does not run and `guard` does not catch it (ADR-0057).
    interrupted,
    /// An error ended the evaluation; `diagnostic` describes it.
    failed,
    /// The program called `exit` or `emergency-exit` with this code.
    exited: i32,
};

/// What `Session.feed` made of a line.
pub const Feed = enum {
    /// The pending input is an expression that is still open: more lines are wanted.
    more,
    /// The pending input is closed: `pendingText` is what to show in the history, and `evalPending` runs it.
    ready,
    /// The line did not fit with what was pending (`max_input`). Nothing is pending now.
    overflow,
};

const Session = @This();

interp: sucheme.Interpreter,
/// Holds what one evaluation needs while it runs; it is reset before each evaluation.
arena: std.heap.ArenaAllocator,
/// 保留の判定と、`isIncomplete` の問い合わせが共有する。同じ入力の判定は、前回の止まった所から読み続ける。
incremental: sucheme.IncrementalCheck,
/// 継続行の保留。エントリ層は確保を起動と終了に限るので、固定長にする。
pending: [max_input]u8,
kept: usize,

// 型そのものがこのファイルである(`sucheme.Session`)。型の名前の下に、次の宣言が並ぶ。

/// Starts a session in place.
pub fn init(self: *Session, gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!void {
    self.arena = .init(gpa);
    errdefer self.arena.deinit();
    try self.interp.initWithFiles(gpa, .{}, options.files);
    errdefer self.interp.deinit();
    self.interp.ctx.heap.command_line = options.command_line;
    self.interp.ctx.heap.process_environ = options.environ;
    // プログラムの `read` は、表示の層がまだ読んでいない行から読む(suchi/sucheme-zig#230)。
    self.interp.console_in = options.console_in;
    // `current-error-port` への書き込みは、診断と同じ書き手に出す(スライス 5t)。
    self.interp.console_err = options.console_err;
    self.interp.console_out = options.console_out;
    self.incremental = .init(gpa);
    self.kept = 0;
}

pub fn deinit(self: *Session) void {
    self.incremental.deinit();
    self.interp.deinit();
    self.arena.deinit();
}

/// The flag a presentation sets to ask the running evaluation to stop.
///
/// 信号のハンドラなど、評価の外から立てる。立てる仕組み(信号、キー入力)は表示の層が持つ。
/// 機械が1歩ごとに見て、評価だけを捨てる(`Outcome.interrupted`)。
pub fn interruptRequest(self: *Session) *std.atomic.Value(bool) {
    return &self.interp.ctx.interrupt;
}

/// Adds `line` and the newline `takeDelimiter` dropped to the pending input, and says whether it is closed.
///
/// 足すたびに保留の全体を判定に渡すが、読むのは足した分だけである(前回の止まった所から読み続ける)。
/// `.overflow` では、その行も、それまでの保留も捨てる。続きを読んでも、保留していた式の残りが分からない。
pub fn feed(self: *Session, line: []const u8) error{OutOfMemory}!Feed {
    if (self.kept + line.len + 1 > max_input) {
        self.kept = 0;
        return .overflow;
    }
    @memcpy(self.pending[self.kept..][0..line.len], line);
    self.pending[self.kept + line.len] = '\n';
    self.kept += line.len + 1;
    if (try self.incremental.check(self.pending[0..self.kept])) return .more;
    return .ready;
}

/// Whether some input is pending: an expression that was started and not closed.
pub fn hasPending(self: *const Session) bool {
    return self.kept != 0;
}

/// The pending input, valid until the next `feed`, `discardPending` or `evalPending`.
pub fn pendingText(self: *const Session) []const u8 {
    return self.pending[0..self.kept];
}

/// Drops the pending input.
pub fn discardPending(self: *Session) void {
    self.kept = 0;
}

/// Whether `text` ends inside a datum that more input could finish.
///
/// 行を編集する読み手が `Enter` で問う。保留の判定と同じ関数を、同じ状態で呼ぶ。確保に失敗したら、
/// 閉じたとみなす。行は確定し、そのあとの評価が同じエラーを返す。
pub fn isIncomplete(self: *Session, text: []const u8) bool {
    return self.incremental.check(text) catch false;
}

/// The names bound at the top level that start with `prefix`, sorted. The caller frees the slice.
///
/// 名前の文字列は、次の評価まで有効である。呼び出し側は、問い合わせの直後に使って捨てる。
pub fn boundNames(self: *const Session, alloc: std.mem.Allocator, prefix: []const u8) error{OutOfMemory}![]const []const u8 {
    return self.interp.boundNames(alloc, prefix);
}

/// Evaluates the pending input, and drops it however the evaluation ends.
pub fn evalPending(self: *Session, out: *std.Io.Writer) error{WriteFailed}!Outcome {
    defer self.kept = 0;
    return self.eval(self.pending[0..self.kept], out);
}

/// Evaluates every datum in `source`, writing each result and what the program writes to `out`.
///
/// 各回には、評価中に要るものためのまっさらなアリーナを使う。リーダが作るものと定義が保持するものは
/// そこに入らず、インタプリタの中でセッションの終わりまで生きる。`failed` のときは、`diagnostic` が
/// 説明する。それより前に書いた結果は、書かれたままである。出力の書き出し(`flush`)は、呼び出し側の
/// 書き手の持ち主が決める。
pub fn eval(self: *Session, source: []const u8, out: *std.Io.Writer) error{WriteFailed}!Outcome {
    _ = self.arena.reset(.retain_capacity);
    const end = evalInSlices(&self.interp, self.arena.allocator(), source, out, eval_step_budget) catch |e| switch (e) {
        error.WriteFailed => return error.WriteFailed,
        error.Exited => return .{ .exited = self.interp.ctx.exit_code },
        else => return .failed,
    };
    return switch (end) {
        .finished => .finished,
        .interrupted => .interrupted,
    };
}

/// The description of the error the last evaluation ended with, valid until the next evaluation.
pub fn diagnostic(self: *const Session) []const u8 {
    return self.interp.diagnostic();
}

/// Where in the input of the last evaluation its error was raised, or null when that is not known (an unbound
/// variable, a syntax error of the reader) or is in a file that has a name.
///
/// 行と桁は 1 から数え、桁は文字(コードポイント)で数える。入力は、`eval` に渡した文字列である(`evalPending`
/// では `pendingText` だった文字列)。`diagnostic` の前置きと同じ位置を、文字列に頼らず値で返す。
pub fn diagnosticAt(self: *const Session) ?positions.Location {
    return self.interp.diagnosticInputAt();
}

/// The description of the error the last evaluation ended with, without the place `diagnosticAt` returns.
///
/// `diagnosticAt` が null のときは、`diagnostic` と同じである(ファイルの名前つきの位置は、本文に残る)。
pub fn diagnosticMessage(self: *const Session) []const u8 {
    return self.interp.diagnosticMessage();
}

/// How `evalInSlices` ended, when it did not fail.
const EvalEnd = enum {
    /// Every datum was evaluated.
    finished,
    /// The machine saw a request in `Context.interrupt`, and the evaluation was dropped.
    interrupted,
};

/// Evaluates every datum in `source`, as `Interpreter.evalPrint` does, but `budget` machine steps at a
/// time: the evaluation gives control back to this loop between slices.
///
/// 出力、誤り、`diagnostic` は `evalPrint` と同じである。機械が割り込みの印(`Context.interrupt`)を
/// 見て `interrupted` で戻ったら、評価だけを捨てて(`abortEval`)`.interrupted` を返す。定義は
/// 残り、`dynamic-wind` の `after` は走らず、`guard` は捕まえない(ADR-0057)。
fn evalInSlices(interp: *sucheme.Interpreter, arena: std.mem.Allocator, source: []const u8, out: *std.Io.Writer, budget: u64) sucheme.Error!EvalEnd {
    try interp.beginEval(arena, source, out);
    while (true) switch (try interp.stepEval(budget)) {
        .done => return .finished,
        .more => {},
        .interrupted => {
            interp.abortEval();
            return .interrupted;
        },
        // Why: 入力待ちを返すのは、ホストの入力(`useHostInput`)を使う WASM だけである(ADR-0055 の
        // 決定2)。ネイティブは標準入力の読み手を持つので、読み取りは待たずに読む。
        .needs_input => unreachable,
    };
}

// ---- テスト ----

/// What one evaluation of `source` left behind: the output, how it ended, and the description.
const Evaluated = struct {
    out: []u8,
    ended: []const u8,
    diagnostic: []u8,

    fn deinit(self: Evaluated) void {
        std.testing.allocator.free(self.out);
        std.testing.allocator.free(self.diagnostic);
    }
};

/// Evaluates `source` in a new interpreter, `budget` machine steps at a time, or all at once with
/// `evalPrint` when `budget` is null.
fn evaluated(source: []const u8, budget: ?u64) !Evaluated {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: sucheme.Interpreter = undefined;
    try interp.initWithFiles(std.testing.allocator, .{}, null);
    defer interp.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var ended: []const u8 = "ok";
    var failed: ?sucheme.Error = null;
    if (budget) |b| {
        _ = evalInSlices(&interp, arena.allocator(), source, &out.writer, b) catch |e| {
            failed = e;
        };
    } else interp.evalPrint(arena.allocator(), source, &out.writer) catch |e| {
        failed = e;
    };
    if (failed) |e| ended = @errorName(e);
    return .{
        .out = try std.testing.allocator.dupe(u8, out.written()),
        .ended = ended,
        .diagnostic = try std.testing.allocator.dupe(u8, interp.diagnostic()),
    };
}

test "evaluating a few steps at a time ends as evalPrint ends, with the same output and description, however the budget cuts it" {
    const programs = [_][]const u8{
        "(+ 1 2) (* 3 4)",
        "(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1))))) (f 100) (values 1 2) (values) 'last",
        "(let loop ((i 0)) (if (< i 1000) (loop (+ i 1)) i))",
        "(import (scheme write)) (display \"a\") 1 (display \"b\") (car 1) 2",
        "(import (scheme process-context) (scheme write)) (display \"x\") (dynamic-wind (lambda () #f) (lambda () (exit 3)) (lambda () (display \"w\"))) 9",
        "(foo)",
        "1 )",
        "(define-library (t a) (export v) (import (scheme base)) (begin (define v 5))) (import (t a)) v",
        "",
    };
    for (programs) |source| {
        const want = try evaluated(source, null);
        defer want.deinit();
        for ([_]u64{ 1, 2, 3, 7, 50, eval_step_budget }) |budget| {
            const got = try evaluated(source, budget);
            defer got.deinit();
            try std.testing.expectEqualStrings(want.out, got.out);
            try std.testing.expectEqualStrings(want.ended, got.ended);
            try std.testing.expectEqualStrings(want.diagnostic, got.diagnostic);
        }
    }
}

test "an evaluation longer than one slice gives control back after eval_step_budget steps, and goes on from there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: sucheme.Interpreter = undefined;
    try interp.initWithFiles(std.testing.allocator, .{}, null);
    defer interp.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try interp.beginEval(arena.allocator(), "(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) i))", &out.writer);
    try std.testing.expectEqual(.more, try interp.stepEval(eval_step_budget));
    var rounds: usize = 1;
    while (try interp.stepEval(eval_step_budget) == .more) rounds += 1;
    try std.testing.expect(rounds > 1);
    try std.testing.expectEqualStrings("200000\n", out.written());
}

/// A writer that, once it is given `trigger`, sets the interrupt request of the session; it keeps what it was given.
///
/// 評価の途中(`display` の書き込みの時点)に、割り込みの要求を立てるための試験の道具である。
/// 書き込みは、機械の歩の間に起きるので、要求は、次の歩の前に見える。
const RequestOnWrite = struct {
    session: *Session,
    trigger: []const u8,
    seen: std.Io.Writer.Allocating,
    fired: bool = false,
    interface: std.Io.Writer,

    fn init(session: *Session, trigger: []const u8) RequestOnWrite {
        return .{
            .session = session,
            .trigger = trigger,
            .seen = .init(std.testing.allocator),
            .interface = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        };
    }

    fn deinit(self: *RequestOnWrite) void {
        self.seen.deinit();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RequestOnWrite = @fieldParentPtr("interface", w);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.seen.writer.writeAll(d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.seen.writer.writeAll(last) catch return error.WriteFailed;
            n += last.len;
        }
        if (!self.fired and std.mem.indexOf(u8, self.seen.written(), self.trigger) != null) {
            self.fired = true;
            self.session.interruptRequest().store(true, .monotonic);
        }
        return n;
    }
};

test "a request in interruptRequest stops the evaluation only: definitions stay, dynamic-wind and guard do not see it" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    // どの予算の切り方でも、止まる。出力が評価の途中で起きるので、止まるのは、その後である。
    // 予算は `eval` が決めるので、ここでは、1歩ごとに戻る `evalInSlices` を直接使う。
    for ([_]u64{ 1, 3, eval_step_budget }) |budget| {
        var t: RequestOnWrite = .init(&session, "go");
        defer t.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const end = try evalInSlices(&session.interp, arena.allocator(), "(import (scheme base) (scheme write)) (define a 1) (dynamic-wind (lambda () (display \"in \")) (lambda () (guard (e (#t (display \"caught \"))) (display \"go\") (let loop () (loop)))) (lambda () (display \" after\")))", &t.interface, budget);
        try std.testing.expectEqual(.interrupted, end);
        // `after` も、`guard` の節も走らない。
        try std.testing.expectEqualStrings("in go", t.seen.written());
        try std.testing.expect(t.fired);
        // 要求は、捨てられた評価のものとして降りている。
        try std.testing.expect(!session.interruptRequest().load(.monotonic));
        // 定義は残り、次の評価は、止められずに最後まで進む。
        var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer after.deinit();
        try std.testing.expectEqual(.finished, try evalInSlices(&session.interp, arena.allocator(), "a (+ 1 2)", &after.writer, budget));
        try std.testing.expectEqualStrings("1\n3\n", after.written());
    }
}

test "an interrupt is not an error: the evaluation ends without a diagnostic, and the session goes on" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var t: RequestOnWrite = .init(&session, "go");
    defer t.deinit();
    const outcome = try session.eval("(import (scheme write)) (display \"go\") (car 1)", &t.interface);
    // 誤りの `(car 1)` へは進まない(進めば `failed` になる)。
    try std.testing.expect(t.fired);
    try std.testing.expectEqual(.interrupted, outcome);
    try std.testing.expectEqualStrings("", session.diagnostic());
    // 続く評価は、止められずに進む。
    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(+ 1 2)", &after.writer));
    try std.testing.expectEqualStrings("3\n", after.written());
}

test "eval ends as finished, failed or exited, and a failure leaves the output before it and a description" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(define x 40) (+ x 2) (values 1 2)", &out.writer));
    try std.testing.expectEqualStrings("42\n1\n2\n", out.written());
    out.clearRetainingCapacity();
    try std.testing.expectEqual(.failed, try session.eval("1 (car 2) 3", &out.writer));
    try std.testing.expectEqualStrings("1\n", out.written());
    try std.testing.expectEqualStrings("1:3: wrong type of argument to car 2", session.diagnostic());
    // 定義は、誤りのあとも残る。
    out.clearRetainingCapacity();
    try std.testing.expectEqual(.finished, try session.eval("x", &out.writer));
    try std.testing.expectEqualStrings("40\n", out.written());
    // 次の評価の成功で、説明は残らない。
    try std.testing.expectEqual(.failed, try session.eval("(foo)", &out.writer));
    try std.testing.expectEqualStrings("unbound variable: foo", session.diagnostic());
    try std.testing.expectEqual(Outcome{ .exited = 300 }, try session.eval("(import (scheme process-context)) (exit 300)", &out.writer));
}

test "an error in the input gives its place as a value, and the message without it; one without a place gives the whole description" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // 3 行目の 6 桁目。全角の文字は 1 桁と数える。
    try std.testing.expectEqual(.failed, try session.eval("(define (f x)\n  (+ 1\n     (car x)))\n\"\u{3042}\u{3044}\" (f 5)", &out.writer));
    try std.testing.expectEqual(positions.Location{ .line = 3, .column = 6 }, session.diagnosticAt().?);
    try std.testing.expectEqualStrings("wrong type of argument to car 5", session.diagnosticMessage());
    try std.testing.expectEqualStrings("3:6: wrong type of argument to car 5", session.diagnostic());
    try std.testing.expectEqual(.failed, try session.eval("\"\u{3042}\u{3044}\" (car 7)", &out.writer));
    try std.testing.expectEqual(positions.Location{ .line = 1, .column = 6 }, session.diagnosticAt().?);
    // 位置の無い誤り(未束縛の変数、リーダの誤り)は、位置を返さず、本文は説明の全体である。
    try std.testing.expectEqual(.failed, try session.eval("(foo)", &out.writer));
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings("unbound variable: foo", session.diagnosticMessage());
    try std.testing.expectEqual(.failed, try session.eval(")", &out.writer));
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings("unexpected )", session.diagnosticMessage());
    // 次の評価の成功で、位置は残らない。
    try std.testing.expectEqual(.failed, try session.eval("(car 1)", &out.writer));
    try std.testing.expect(session.diagnosticAt() != null);
    try std.testing.expectEqual(.finished, try session.eval("1", &out.writer));
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings("", session.diagnosticMessage());
}

test "a syntax error found while expanding gives its place in this input, also after an earlier input" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(define x 1)", &out.writer));
    // 展開の誤りの位置は、この評価の入力の表から引くので、前の入力があっても、いまの入力の位置である。
    try std.testing.expectEqual(.failed, try session.eval("x\n  (if)", &out.writer));
    try std.testing.expectEqual(positions.Location{ .line = 2, .column = 3 }, session.diagnosticAt().?);
    try std.testing.expectEqualStrings("bad if: expected (if test consequent) or (if test consequent alternative)", session.diagnosticMessage());
    try std.testing.expectEqualStrings("2:3: bad if: expected (if test consequent) or (if test consequent alternative)", session.diagnostic());
}

test "a runtime error in a call that an earlier input expanded has no place in this input, and keeps its place in the message" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(define (f x)\n  (+ 1 (car x)))", &out.writer));
    // `(car x)` の位置(2 行目の 8 桁目)は、定義した入力のものである。今の入力は 1 行で、位置を持たない。
    try std.testing.expectEqual(.failed, try session.eval("(f 5)", &out.writer));
    try std.testing.expectEqualStrings("2:8: wrong type of argument to car 5", session.diagnostic());
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings(session.diagnostic(), session.diagnosticMessage());
    // 今の入力の呼び出しは、今の入力の位置を持つ。前の入力の定義があっても、同じである。
    try std.testing.expectEqual(.failed, try session.eval("(car 7)", &out.writer));
    try std.testing.expectEqual(positions.Location{ .line = 1, .column = 1 }, session.diagnosticAt().?);
    // 同じ入力で定義して呼べば、位置は今の入力のものである。
    try std.testing.expectEqual(.failed, try session.eval("(define (g x)\n  (+ 1 (car x)))\n(g 5)", &out.writer));
    try std.testing.expectEqual(positions.Location{ .line = 2, .column = 8 }, session.diagnosticAt().?);
    // その定義を、次の入力で呼ぶと、また前の入力の位置である。
    try std.testing.expectEqual(.failed, try session.eval("(g 6)", &out.writer));
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings("2:8: wrong type of argument to car 6", session.diagnostic());
}

test "an error whose place is in a named file keeps the place in its message and gives no place in the input" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    // 名前のあるファイルの位置は、入力の中の位置ではない。`Interpreter.file_name` が名前を置く。
    session.interp.file_name = "prog.scm";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.failed, try session.eval("(car 1)", &out.writer));
    try std.testing.expectEqualStrings("prog.scm:1:1: wrong type of argument to car 1", session.diagnostic());
    try std.testing.expectEqual(@as(?positions.Location, null), session.diagnosticAt());
    try std.testing.expectEqualStrings(session.diagnostic(), session.diagnosticMessage());
}

test "the arena of an evaluation is reset for the next one, so its size does not grow with the number of evaluations" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (0..2) |_| try std.testing.expectEqual(.finished, try session.eval("(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1))))) (f 50)", &out.writer));
    const warm = session.arena.queryCapacity();
    for (0..100) |_| try std.testing.expectEqual(.finished, try session.eval("(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1))))) (f 50)", &out.writer));
    try std.testing.expect(warm > 0);
    try std.testing.expect(session.arena.queryCapacity() <= warm * 2);
}

test "eval reports a write that failed, as an error and not as an outcome" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var buf: [1]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.WriteFailed, session.eval("123456", &out));
}

test "feed holds the lines of an open expression, and says ready once the whole is closed, with the newlines kept" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    try std.testing.expect(!session.hasPending());
    try std.testing.expectEqual(.more, try session.feed("(+ 1"));
    try std.testing.expect(session.hasPending());
    try std.testing.expectEqual(.more, try session.feed(""));
    try std.testing.expectEqual(.ready, try session.feed("2)"));
    try std.testing.expectEqualStrings("(+ 1\n\n2)\n", session.pendingText());
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.evalPending(&out.writer));
    try std.testing.expectEqualStrings("3\n", out.written());
    // 評価のあと、保留は空である。
    try std.testing.expect(!session.hasPending());
    try std.testing.expectEqualStrings("", session.pendingText());
}

test "feed says ready at once for a closed line and for a syntax error, which more lines would not mend" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    try std.testing.expectEqual(.ready, try session.feed("(+ 1 2)"));
    session.discardPending();
    try std.testing.expectEqual(.ready, try session.feed(")"));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // 構文エラーも評価の誤りであり、保留は捨てられる。
    try std.testing.expectEqual(.failed, try session.evalPending(&out.writer));
    try std.testing.expectEqualStrings("unexpected )", session.diagnostic());
    try std.testing.expect(!session.hasPending());
}

test "discardPending drops what was kept, and the next line starts a new expression" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    try std.testing.expectEqual(.more, try session.feed("(+ 1"));
    session.discardPending();
    try std.testing.expect(!session.hasPending());
    try std.testing.expectEqual(.ready, try session.feed("5"));
    try std.testing.expectEqualStrings("5\n", session.pendingText());
}

test "feed drops the pending input and the line that does not fit by max_input, and fits one of exactly max_input bytes" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    const pad = try std.testing.allocator.alloc(u8, max_input);
    defer std.testing.allocator.free(pad);
    @memset(pad, ' ');
    // "(" と改行の 2 バイトと、空白と改行で、ちょうど max_input バイトになる。
    try std.testing.expectEqual(.more, try session.feed("("));
    try std.testing.expectEqual(.more, try session.feed(pad[0 .. max_input - 4]));
    try std.testing.expectEqual(max_input - 1, session.pendingText().len);
    // 残り 1 バイトでは、空の行(改行だけ)が収まる。
    try std.testing.expectEqual(.more, try session.feed(""));
    try std.testing.expectEqual(max_input, session.pendingText().len);
    // 1 バイトでも超えれば、断り、保留も捨てる。
    try std.testing.expectEqual(.overflow, try session.feed(""));
    try std.testing.expect(!session.hasPending());
    // 1 行だけで超えるときも、同じである。
    try std.testing.expectEqual(.overflow, try session.feed(pad));
    try std.testing.expect(!session.hasPending());
}

test "isIncomplete answers as the pending check does, for a text the editor asks about" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    try std.testing.expect(session.isIncomplete("(+ 1\n"));
    try std.testing.expect(!session.isIncomplete("(+ 1 2)\n"));
    try std.testing.expect(!session.isIncomplete(")\n"));
    // 問い合わせは、保留に触れない。
    try std.testing.expect(!session.hasPending());
    // 保留の判定と問い合わせを交互に呼んでも、判定は変わらない。
    try std.testing.expectEqual(.more, try session.feed("(list 1"));
    try std.testing.expect(session.isIncomplete("(list 1 2\n"));
    try std.testing.expect(!session.isIncomplete("(list 1 2)\n"));
    try std.testing.expectEqual(.ready, try session.feed("2)"));
}

test "boundNames lists the names the session has bound, sorted, including the definitions of earlier lines" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(define zzz-b 1) (define zzz-a 2)", &out.writer));
    const names = try session.boundNames(std.testing.allocator, "zzz-");
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("zzz-a", names[0]);
    try std.testing.expectEqualStrings("zzz-b", names[1]);
    const none = try session.boundNames(std.testing.allocator, "no-such-prefix-");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "the options reach the program: the command line, the error port and what read reads" {
    var in: std.Io.Reader = .fixed("(a b)\n");
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    const command_line = [_][]const u8{ "prog.scm", "x" };
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{ .console_in = &in, .console_err = &err.writer, .command_line = &command_line });
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(import (scheme process-context) (scheme read) (scheme write)) (command-line) (read) (write-string \"to-err\" (current-error-port))", &out.writer));
    try std.testing.expectEqualStrings("(\"prog.scm\" \"x\")\n(a b)\n", out.written());
    try std.testing.expectEqualStrings("to-err", err.written());
}

/// A writer that appends what it is given to a shared list, each piece after a tag naming the writer.
///
/// 結果の書き手とプログラムの出力の書き手の、書かれた順序を見る試験の道具である。
const Tagged = struct {
    writer: std.Io.Writer,
    log: *std.ArrayList(u8),
    tag: u8,

    fn init(log: *std.ArrayList(u8), tag: u8) Tagged {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .log = log, .tag = tag };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Tagged = @fieldParentPtr("writer", w);
        var n: usize = 0;
        for (data, 0..) |piece, i| {
            const times = if (i == data.len - 1) splat else 1;
            for (0..times) |_| {
                self.log.appendSlice(std.testing.allocator, &.{ '[', self.tag, ':' }) catch return error.WriteFailed;
                self.log.appendSlice(std.testing.allocator, piece) catch return error.WriteFailed;
                self.log.append(std.testing.allocator, ']') catch return error.WriteFailed;
                n += piece.len;
            }
        }
        return n;
    }
};

test "with a console output writer, the program's output and the values go to their own writers, and keep the order they were written in" {
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    var results: Tagged = .init(&log, 'v');
    var console: Tagged = .init(&log, 'o');
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{ .console_out = &console.writer });
    defer session.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(import (scheme write)) (display \"a\") 1 (display \"b\") 2", &results.writer));
    // 出力、値、出力、値の順に、書き手ごとの印つきで並ぶ。
    try std.testing.expectEqualStrings("[o:a][v:1][v:\n][o:b][v:2][v:\n]", log.items);
}

test "without a console output writer, the output and the values share the writer of the results, as before" {
    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(.finished, try session.eval("(import (scheme write)) (display \"a\") 1 (display \"b\") 2", &out.writer));
    try std.testing.expectEqualStrings("a1\nb2\n", out.written());
}

test {
    std.testing.refAllDecls(@This());
}
