//! sucheme: an R7RS-small Scheme interpreter.
//!
//! インタプリタの公開の入口である。各段階のスライスが、読んで評価できるものを
//! 増やしていく。スライスの進み具合は docs/roadmap.md の「現在地」が指す計画書に、
//! 育っていく先のモジュールは docs/design/architecture.md にある。

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// Implementation name reported by `(features)` and the `--version` output.
pub const name = build_options.name;

/// Project version.
///
/// build.zig.zon の `.version` が唯一の正であり、build.zig がビルドオプションとして
/// そのまま渡す。
pub const version = build_options.version;

/// The GC heap, and the options that bound it.
pub const heap = @import("heap.zig");
pub const host_input = @import("host_input.zig");

const reader = @import("reader.zig");
const positions_mod = @import("positions.zig");

/// Whether `source` ends inside a datum that more input could finish.
///
/// REPL の継続行の判定である(ADR-0014)。定義は `reader.isIncomplete` にある。
pub const isIncomplete = reader.isIncomplete;

/// `isIncomplete` for a text that grows line by line; it reads only what was added.
///
/// 定義は `reader.Incremental` にある。判定は `isIncomplete` と同じである。
pub const IncrementalCheck = reader.Incremental;

/// The entry a presentation layer runs Scheme through: evaluation, pending lines and the completeness
/// check, and the names for completion, without a terminal or a screen (ADR-0059).
///
/// 型の定義は `session.zig` にある。表示の層は、`Interpreter` でなくこれだけを知る。
pub const Session = @import("session.zig");

const expand = @import("syntax/expand.zig");
const library = @import("syntax/library.zig");
/// Opens the files of libraries.
pub const resolve = @import("resolve.zig");
const machine = @import("machine.zig");
const context = @import("context.zig");
const platform = @import("platform/native.zig");
const printer = @import("printer.zig");
const value = @import("value.zig");
const tier = @import("tier.zig");
// Why: 4c の純粋な層は、まだ呼び手が無い。単体テストの集合に載せるためだけの参照で、
// 4e が number.zig から呼ぶようになったら、この行は要らなくなる。
const bigint = @import("num/bigint.zig");
// Why: 4b の flonum.zig も同じ。4e が number.zig から呼ぶまでの、単体テストの集合に載せる参照。
const flonum = @import("num/flonum.zig");
// Why: 4e-1 の exact.zig も同じ。number.zig が呼ぶまでの、単体テストの集合に載せる参照。
const exact = @import("num/exact.zig");
/// Unicode property lookups, including `displayWidth`.
///
/// Why: 行編集(`src/line_editor`)は別のモジュールで、`../unicode/props.zig` を直接は
/// 読み込めない(モジュールの根の外になる)。9a-2 で、文字幅の表をここから引く。
/// 使われない実行ファイル(WASM)には、表が載らない。
pub const unicode = @import("unicode/props.zig");
const embedded_lib = @import("embedded_lib");

/// The files under `lib/`, which every interpreter searches before the files beneath
/// its roots (src/resolve.zig).
/// `build.zig` が作る `embedded_lib` の一覧を、リゾルバの型に写す。内容は実行ファイルの
/// 読み取り専用の領域にあり、インタプリタは複製しない。
const embedded_files = blk: {
    var out: [embedded_lib.files.len]resolve.EmbeddedFile = undefined;
    for (embedded_lib.files, 0..) |f, i| out[i] = .{ .path = f.path, .data = f.data };
    break :blk out;
};

/// The embedded files as the resolver takes them.
const embedded: resolve.Embedded = .{ .files = &embedded_files };

/// Every way `evalPrint` can fail.
///
/// `Raised` は Scheme のエラーで、送出された値はコンテキストにあり、`diagnostic` が
/// それを説明する。リーダのエラーとホストの失敗も `diagnostic` が説明する。
pub const Error = reader.Error || expand.Error || machine.Error || printer.Error;

/// One interpreter: what outlives a single line of input.
///
/// リーダが作るデータ、展開器が作るコード、プログラムが実行中に作るものは GC ヒープに
/// あり、そのヒープは `gpa` が供給し、オプションが上限を定める。シンボルテーブルは、
/// ヒープが `gpa` から確保する。大域環境とライブラリの表は、`gpa` から確保して上限に
/// 数える(`Context.resident`)。
/// インタプリタ専用のアリーナにあるのは、`(sucheme core)` の表(`Context.core`)である。
/// コンテキストはアリーナの中を指すので、インタプリタはその場で初期化し、あとで
/// コピーしない。
pub const Interpreter = struct {
    arena: std.heap.ArenaAllocator,
    ctx: context.Context,
    /// Where the description of the error the last `evalPrint` returned is
    /// written.
    /// 呼び出しのアリーナとヒープの外(`gpa`)にあるので、アリーナの解放にも GC にも
    /// 左右されない。書くたびに中身を入れ替え、`deinit` で返す。
    diagnostic_buffer: std.ArrayList(u8),
    /// What `diagnostic` returns: the contents of `diagnostic_buffer`, or a fixed
    /// text when the buffer could not hold the description.
    diagnostic_text: []const u8,
    /// The name of the file the input of `evalPrint` is read from, or null for the
    /// lines of the REPL and of WASM.
    /// 名前があれば、展開時のエラーの説明に、その形式を読んだ位置を前置する。文字列は
    /// 呼び出し側が持つ。
    file_name: ?[]const u8,
    /// Where in its file the input of the next evaluation starts: the place of its first character.
    /// 既定は 1 行目の 1 桁目である。エディタが、ファイルの一部(カーソルのある式)を評価するとき、
    /// 位置をファイルの中の行と桁で数えるために置く(ADR-0061)。リーダは、ここから数え始める。
    /// 始まりの桁は、入力の 1 行目にだけ効く。
    input_start: positions_mod.Location,
    /// Whether the next `evalPrint` reads identifiers folded to lower case.
    /// `#!fold-case` と `#!no-fold-case` は、同じポートの後続のデータに効く(R7RS 2.1)。REPL の
    /// 入力は行ごとに `evalPrint` へ渡るので、各呼び出しがこの状態で読み始め、読み終えた
    /// 状態を書き戻す(スライス 6r)。ファイルの実行は 1 回の呼び出しで全体を読むので、
    /// 初期値の偽で始まり、挙動は変わらない。
    fold_case: bool,
    /// Where in a file the error the last `evalPrint` returned was raised, if
    /// it is known.
    error_at: ?ErrorAt,
    /// Where in the input itself (a file of no name: a line of the REPL, of WASM, the standard input) the error the
    /// last evaluation ended with was raised, and where in `diagnostic_text` its message starts after the place.
    /// 表示の層が、位置を文字列から取り出さずに使うために覚える(スライス 10e)。ファイルの名前がある位置
    /// (ライブラリのファイルなど)は、入力の中の位置ではないので、覚えない。
    diagnostic_input: ?InputAt,
    /// Where what the program writes to the console goes, or null for the writer that
    /// `evalPrint` writes the results to.
    /// ファイルの実行は、式の値を捨てるが、プログラムの出力は標準出力に出す(src/main.zig の
    /// `runFile`)。REPL と WASM と test-scheme は null のままで、結果と出力が同じ順に並ぶ。
    console_out: ?*std.Io.Writer,
    /// Where what the program writes to the console's error port goes, or null for
    /// the writer the output port writes to.
    /// ネイティブの REPL とファイルの実行は、標準エラーの書き手を置く(src/main.zig、スライス 5t)。
    /// WASM と test-scheme は null のままで、標準エラーへの書き込みも結果と同じ順に並ぶ。
    console_err: ?*std.Io.Writer,
    /// Where the console's input port reads from, or null when the console has no input
    /// (WASM, the tests).
    /// REPL は、行を読むのと同じ読み手を置く(src/main.zig の `repl`)。プログラムの `read` は、
    /// REPL がまだ読んでいない行から読む。ファイルの実行は、標準入力を置く(suchi/sucheme-zig#230)。
    console_in: ?*std.Io.Reader,
    /// What the host gave the console to read, which `provideInput` and `provideEof` add to.
    /// 評価をまたいで残る。読まれなかった分は、次の評価が読む。終端は、`deinit` まで残る。
    console_host: host_input.HostInput,
    /// Whether the console's input is `console_host`, rather than `console_in`: a read that
    /// finds it empty waits for the host (WASM; `useHostInput`).
    console_host_attached: bool,
    /// The evaluation `beginEval` started and `stepEval` has not finished, or null.
    /// インタプリタと同じく、その場から動かさない(位置の表と機械が、この中を指す)。
    eval: ?Eval,

    /// What an evaluation keeps between two calls of `stepEval`: the reader, the table of
    /// positions, the machine of the form being run, and what it put in the context to
    /// restore at the end.
    /// Why: `evalPrint` の局所変数だったものである。評価を歩数ごとに区切って再開するために、
    /// 呼び出しをまたいで持つ(ADR-0053)。
    const Eval = struct {
        arena: std.mem.Allocator,
        out: *std.Io.Writer,
        reader: reader.Reader,
        table: positions_mod.Table,
        recording: ?reader.Sink.Recording,
        machine: machine.Machine,
        previous_sink: ?*std.Io.Writer,
        previous_error_sink: ?*std.Io.Writer,
        previous_input: ?*std.Io.Reader,
        previous_host: ?*host_input.HostInput,
    };

    /// How `stepEval` gave control back.
    pub const EvalStatus = enum {
        /// Every form has been evaluated, and the evaluation is over.
        done,
        /// The budget ran out; `stepEval` goes on from here.
        more,
        /// The request in `Context.interrupt` was seen; `stepEval` goes on from here, or
        /// `abortEval` drops the evaluation.
        interrupted,
        /// A read has no input yet. `provideInput` or `provideEof` gives some, and `stepEval`
        /// then makes the same read again (`Machine.Outcome.needs_input`, ADR-0055).
        needs_input,
    };

    /// `current` says that the place is in the input of the evaluation itself (the nameless file of this
    /// evaluation), and not in an earlier one: a call that was expanded by an earlier input has the place of
    /// that input.
    const ErrorAt = struct { file: []const u8, location: positions_mod.Location, current: bool };
    const InputAt = struct { location: positions_mod.Location, body: usize };

    pub fn init(self: *Interpreter, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        return self.initWithOptions(gpa, .{});
    }

    pub fn initWithOptions(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options) error{OutOfMemory}!void {
        return self.initWithFiles(gpa, options, null);
    }

    /// Initializes an interpreter whose top level is the standard environment: what
    /// `(scheme base)` exports (R7RS 5.7), and that opens the files of libraries with
    /// `files`, or has no file system when `files` is null.
    /// `files` の探索ルートの文字列は、インタプリタが解放されるまで、呼び出し側が持つ。
    /// ヒープの上限が、標準ライブラリを読み込むのに足りないときは、`OutOfMemory` である。
    pub fn initWithFiles(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options, files: ?resolve.Files) error{OutOfMemory}!void {
        try self.build(gpa, options, files);
        errdefer self.deinit();
        try self.installStandardEnvironment();
    }

    /// Initializes an interpreter whose top level imports everything `(sucheme core)`
    /// exports, and that has no library loaded.
    /// Why: 機械や展開器の単体テストは、標準ライブラリを読み込む費用と、上限の小ささへの制約を
    /// 受けずに、コアの特殊形式とプリミティブを直接使う。製品の経路は、これを使わない。
    pub fn initCore(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options) error{OutOfMemory}!void {
        return self.initCoreWithFiles(gpa, options, null);
    }

    pub fn initCoreWithOptions(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options) error{OutOfMemory}!void {
        return self.initCoreWithFiles(gpa, options, null);
    }

    pub fn initCoreWithFiles(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options, files: ?resolve.Files) error{OutOfMemory}!void {
        try self.build(gpa, options, files);
        // 単体テストは、`define-library` の本体と `import` に、コアを直接使う。
        self.ctx.core_open = true;
    }

    /// Initializes an interpreter whose top level has no binding at all: what a program
    /// sees is what it imports.
    /// Why: 準拠マトリクスは、標準ライブラリごとに、その輸出だけを数える。最上位に標準環境が
    /// あると、別のライブラリの輸出を、数えようとしているライブラリの分に数えてしまう。
    pub fn initBare(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options) error{OutOfMemory}!void {
        try self.initBareWithFiles(gpa, options, null);
    }

    /// `initBare`, opening files with `files`, or with no file system when `files`
    /// is null (`initWithFiles`).
    /// 準拠スイートのランナーが、ファイルの手続き(R7RS 6.14)をネイティブの経路で試すために使う。
    pub fn initBareWithFiles(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options, files: ?resolve.Files) error{OutOfMemory}!void {
        try self.build(gpa, options, files);
        self.ctx.globals.base = null;
    }

    fn build(self: *Interpreter, gpa: std.mem.Allocator, options: heap.Options, files: ?resolve.Files) error{OutOfMemory}!void {
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        self.ctx = try .initWithOptions(self.arena.allocator(), gpa, options);
        self.ctx.files = files;
        // ファイルの表は、ライブラリのファイルを開けるホストだけが持つ。表をアリーナに置くのは、
        // ヒープが表を指すので、コンテキストを動かしても表のアドレスが変わらないようにするため
        // である。
        if (files) |f| {
            const t = try self.arena.allocator().create(platform.FileTable);
            t.* = .init(f.io, gpa);
            self.ctx.file_table = t;
            self.ctx.heap.files = t.host();
        }
        self.ctx.embedded = embedded;
        self.diagnostic_buffer = .empty;
        self.diagnostic_text = "";
        self.file_name = null;
        self.input_start = .{};
        self.fold_case = false;
        self.error_at = null;
        self.diagnostic_input = null;
        self.console_out = null;
        self.console_err = null;
        self.console_in = null;
        self.console_host = .{};
        self.console_host_attached = false;
        self.eval = null;
    }

    /// Replaces the top level that imports `(sucheme core)` with one that imports
    /// `(scheme base)` (R7RS 5.7).
    ///
    /// Why: REPL の最上位は、標準ライブラリが輸出するものだけを見る。`%` で始まる内部の名前は
    /// 見えない。標準ライブラリの読み込みは、ストレスモード(1ステップごとの GC)でも通常の
    /// 進め方で行う。毎回のインタプリタの作成が、ストレスのかかった読み込みで遅くなると、
    /// ケースごとにインタプリタを作るテストの費用が何倍にもなるからである。読み込んだあとの
    /// プログラムの実行は、ストレスモードのままである。
    fn installStandardEnvironment(self: *Interpreter) error{OutOfMemory}!void {
        const stress = self.ctx.heap.options.stress;
        self.ctx.heap.options.stress = false;
        defer self.ctx.heap.options.stress = stress;
        self.ctx.globals.base = null;
        var scratch: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer scratch.deinit();
        var discard: std.Io.Writer.Discarding = .init(&.{});
        self.evalPrint(scratch.allocator(), "(import (scheme base))", &discard.writer) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // 上限が小さくて読み込めない、または、埋め込みの標準ライブラリが壊れている。
            // 後者はビルドのテストが見つける。ここでは、作れないインタプリタとして報告する。
            else => return error.OutOfMemory,
        };
    }

    pub fn deinit(self: *Interpreter) void {
        // 入力の領域は、ヒープの常駐の割り当て器から取ったので、ヒープより先に返す。
        self.console_host.deinit(self.ctx.heap.residentAllocator());
        self.diagnostic_buffer.deinit(self.arena.child_allocator);
        self.ctx.deinit();
        self.arena.deinit();
    }

    /// Reads every datum in `source`, evaluates each in turn, and writes each
    /// result followed by a newline to `out`.
    ///
    /// 最初のエラーで止まる。それより前に書いた結果は書かれたままで、エラーは
    /// `diagnostic` が説明する。この呼び出しが実行中にだけ要るものは `arena` から
    /// 取り、呼び出し側が丸ごと解放する。リーダが作るデータと展開器が作るコードは
    /// ヒープにあり、何かが参照している間は生きる。
    pub fn evalPrint(self: *Interpreter, arena: std.mem.Allocator, source: []const u8, out: *std.Io.Writer) Error!void {
        try self.beginEval(arena, source, out);
        // 割り込みの要求は見ない(ネイティブの挙動と周回の費用を変えない)。予算は使い切れない。
        while (try self.runEval(std.math.maxInt(u64), false) != .done) {}
    }

    /// Starts evaluating every datum in `source`, as `evalPrint` does, and returns
    /// before the first step; `stepEval` runs it.
    ///
    /// `arena` と `source` と `out` は、評価が終わる(`stepEval` が `done` か誤りを返す、または
    /// `abortEval` を呼ぶ)まで、呼び出し側が保持する。評価は同時に1つだけである。
    pub fn beginEval(self: *Interpreter, arena: std.mem.Allocator, source: []const u8, out: *std.Io.Writer) Error!void {
        std.debug.assert(self.eval == null);
        self.startEval(arena, source, out) catch |e| {
            self.keepDiagnostic(arena, e);
            return e;
        };
    }

    fn startEval(self: *Interpreter, arena: std.mem.Allocator, source: []const u8, out: *std.Io.Writer) Error!void {
        // Why: 割り込みの要求は、走っている評価に向けたものである。評価の無い間に立った要求
        // (遅れて届いた停止など)が、次の評価を始まりで中断しないよう、ここで捨てる。
        // 評価が終わったあとに立った要求も、次の始まりで捨てるので、終わりで降ろす必要は無い。
        // `abortEval` は、捨てる評価の分を降ろす。
        self.ctx.interrupt.store(false, .monotonic);
        // 前の行が送出した値は、ここで手放す。この行の GC が回収する。
        self.ctx.clearDiagnostic();
        self.diagnostic_text = "";
        self.error_at = null;
        self.diagnostic_input = null;
        // 名前のない入力の位置は、評価ごとに別の番号になる(`positions.Names.nextInput`)。
        self.ctx.source_names.nextInput();
        // Why: 文字列・文字・シンボル名は妥当な UTF-8 であり(ADR-0008)、プログラムの
        // バイト列が入ってくるのはここ1か所だけである。検査は標準ライブラリのものを
        // 使い、不正になりうる形を並べたりしない(docs/design/platform-and-web.md)。
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        self.eval = .{
            .arena = arena,
            .out = out,
            .reader = .init(source),
            // 位置の表は、1つの形式を読んでから展開し終えるまでの作業表である(docs/design/frontend.md
            // の位置情報)。入力にファイルの名前が無くても作る。`include` が読むファイルの位置を記録する。
            .table = .init(arena),
            .recording = null,
            .machine = .init(&self.ctx, arena),
            // コンソールのポートは、評価の間だけ、この書き手に書く(src/port.zig)。結果の表示と
            // 同じ書き手なので、書いた順に並ぶ。標準エラーと入力も、評価の間だけ置く。
            .previous_sink = self.ctx.console.sink,
            .previous_error_sink = self.ctx.console.error_sink,
            .previous_input = self.ctx.heap.console_input,
            .previous_host = self.ctx.heap.console_host,
        };
        const e = &self.eval.?;
        errdefer self.endEval();
        self.ctx.console.sink = self.console_out orelse out;
        self.ctx.console.error_sink = self.console_err;
        self.ctx.heap.console_input = self.console_in;
        self.ctx.heap.console_host = if (self.console_host_attached) &self.console_host else null;
        e.reader.fold_case = self.fold_case;
        e.reader.cursor.location = self.input_start;
        self.ctx.positions = &e.table;
        // ファイルを持たない入力(REPL の行、標準入力、WASM の入力)も、空の名前のファイルとして
        // 位置を記録する。診断は、名前が空なら、ファイルを書かない(ADR-0054)。
        e.recording = .{ .table = &e.table, .file = try e.table.addFile(self.file_name orelse "") };
    }

    /// Advances the evaluation `beginEval` started by at most `budget` machine steps
    /// (`Machine.step`), and gives control back with how far it got.
    ///
    /// 誤りで終わるときは、`evalPrint` と同じく、`diagnostic` が説明する。`done` と誤りで
    /// 評価は終わる。`more` と `interrupted` のあとは、もう一度呼べば続きから進む。その間の
    /// GC は、停止した機械のレジスタを辿る(`Context.parked`)。`import` と `define-library` の
    /// 形式は、予算を数えず、1回で済ませる。
    pub fn stepEval(self: *Interpreter, budget: u64) Error!EvalStatus {
        return self.runEval(budget, true);
    }

    /// Drops the evaluation `beginEval` started, which has not finished.
    /// 停止中の機械は捨てる。それまでの定義と出力は残る。
    pub fn abortEval(self: *Interpreter) void {
        if (self.eval == null) return;
        self.endEval();
        // 捨てた評価に向けた要求は、残さない。
        self.ctx.interrupt.store(false, .monotonic);
    }

    /// `stepEval`, with `watch` whether the request in `Context.interrupt` is looked at.
    fn runEval(self: *Interpreter, budget: u64, comptime watch: bool) Error!EvalStatus {
        const e = &self.eval.?;
        const arena = e.arena;
        var left = budget;
        const status = self.advanceEval(e, &left, watch) catch |err| {
            self.endEval();
            // 機械が送出した誤り(`located` を通らないもの)は、適用していた呼び出しの位置を持つ。
            if (err == error.Raised and self.error_at == null) self.error_at = self.callSpotAt();
            self.keepDiagnostic(arena, err);
            return err;
        };
        if (status == .done) self.endEval();
        return status;
    }

    /// Restores what `beginEval` put in the context, and drops the evaluation.
    fn endEval(self: *Interpreter) void {
        const e = &self.eval.?;
        self.ctx.parked = null;
        // エラーで止まっても、そこまでに読んだ指令の効果は残す。
        self.fold_case = e.reader.fold_case;
        self.ctx.positions = null;
        self.ctx.console.sink = e.previous_sink;
        self.ctx.console.error_sink = e.previous_error_sink;
        self.ctx.heap.console_input = e.previous_input;
        self.ctx.heap.console_host = e.previous_host;
        self.eval = null;
    }

    fn advanceEval(self: *Interpreter, e: *Eval, left: *u64, comptime watch: bool) Error!EvalStatus {
        const table = &e.table;
        while (true) {
            if (e.machine.active) switch (try e.machine.stepCounting(left, watch)) {
                .done => |v| {
                    // 最上位の REPL は、複数値を受け取る(docs/design/runtime.md の複数値の表)。
                    // 値を1行に1つずつ書き、0個なら何も書かない。
                    if (v.asMultipleValues()) |multiple| {
                        for (multiple.items) |item| try self.printResult(e.out, item);
                    } else try self.printResult(e.out, v);
                },
                .more => return .more,
                .interrupted => return .interrupted,
                .needs_input => return .needs_input,
            };
            // 前の形式の位置は、もう引かない。鍵のペアを、ルートとして持ち続けないためでもある。
            table.by_pair.clearRetainingCapacity();
            // 2つの形の間では、コンテキストが持つもの以外は何も保持していない。
            // このためここもセーフポイントである。エラーで終わった行のゴミも、
            // 次の行を読む前にここで回収される。
            if (self.ctx.heap.shouldCollect()) self.ctx.collectIdle();
            // 読んだものはその行より長生きする。`quote` が定義に渡せるからである。
            const sink: reader.Sink = .{ .heap = &self.ctx.heap, .positions = e.recording };
            const read = e.reader.next(e.arena, sink) catch |err| return self.readFailed(e, err);
            const form = read orelse return .done;
            // `import` と `define-library` は最上位の形式で、何も表示しない。
            if (library.topLevelForm(&self.ctx, form)) |kind| {
                // 表と作業領域は上限に数える(ADR-0040)。断られた確保は `OutOfMemory` に見えるので、
                // 上限の超過に変える。
                self.ctx.heap.external_refused = false;
                const done = switch (kind) {
                    .import => library.importIntoRepl(&self.ctx, e.arena, form),
                    .define_library => library.defineLibrary(&self.ctx, e.arena, form),
                };
                done catch |err| return self.located(self.ctx.limitFailure(err), table, form);
                continue;
            }
            const node = expand.expand(&self.ctx, e.arena, form) catch |err| return self.located(err, table, form);
            // 形式ごとに新しい機械で始める。`peak_depth` と呼び直しの印を、形式をまたいで残さない。
            e.machine = .init(&self.ctx, e.arena);
            // Why: 入力待ちで制御を戻せるのは、`stepEval` のように、呼び直せる呼び出し元だけである。
            // `evalPrint` は、完了まで回すので、待てない(待つ読み取りは Scheme の誤りになる)。
            e.machine.suspendable = watch;
            e.machine.begin(node);
        }
    }

    /// Makes the console's input the host's: a read that finds nothing left waits for
    /// `provideInput`, until `provideEof` says there is no more.
    /// ブラウザ(WASM)が使う。ネイティブは、標準入力の読み手(`console_in`)を置く。
    pub fn useHostInput(self: *Interpreter) void {
        self.console_host_attached = true;
    }

    /// Gives the console's input `bytes`, which must be valid UTF-8 (the caller checks).
    /// 領域はヒープの上限に数える。収まらなければ `HeapLimit` で、入力は変わらない。
    /// 終端のあとに渡した分は捨てる(`HostInput.provide`)。
    pub fn provideInput(self: *Interpreter, bytes: []const u8) error{ HeapLimit, OutOfMemory }!void {
        const h = &self.ctx.heap;
        h.external_refused = false;
        self.console_host.provide(h.residentAllocator(), bytes) catch
            return if (h.external_refused) error.HeapLimit else error.OutOfMemory;
    }

    /// Says that the console's input has no more: once what is held is read, every read
    /// gets the end.
    pub fn provideEof(self: *Interpreter) void {
        self.console_host.end();
    }

    /// The message for the error the last `evalPrint` returned.
    ///
    /// 次の呼び出しまで有効である。
    pub fn diagnostic(self: *const Interpreter) []const u8 {
        return self.diagnostic_text;
    }

    /// Writes the description of `e` for `diagnostic`: the value raised if
    /// there is one, or what the failure is.
    /// 送出された値は、条件オブジェクトならメッセージと irritant を、それ以外は
    /// `write` の形で書く(docs/design/runtime.md の未処理例外)。リーダの失敗と
    /// ホストの失敗は、ヒープに条件を作らずに説明する。プリンタの作業領域は、ヒープの上限に
    /// 数える確保で持つ(スライス 5j)ので、2つ目の引数は使わない。
    fn keepDiagnostic(self: *Interpreter, _: std.mem.Allocator, e: Error) void {
        self.diagnostic_buffer.clearRetainingCapacity();
        self.diagnostic_input = null;
        var input: ?InputAt = null;
        var w: std.Io.Writer.Allocating = .fromArrayList(self.arena.child_allocator, &self.diagnostic_buffer);
        const written = if (self.ctx.raised) |v| blk: {
            if (self.error_at) |at| {
                const printed = if (at.file.len == 0)
                    w.writer.print("{d}:{d}: ", .{ at.location.line, at.location.column })
                else
                    w.writer.print("{s}:{d}:{d}: ", .{ at.file, at.location.line, at.location.column });
                printed catch |failed| break :blk failed;
                // 前の入力が展開した呼び出しの位置は、今の入力の位置ではない。本文に前置きを残す。
                if (at.file.len == 0 and at.current) input = .{ .location = at.location, .body = w.written().len };
            }
            break :blk describeRaised(&w.writer, &self.ctx.heap, v);
        } else w.writer.writeAll(describe(e));
        self.diagnostic_buffer = w.toArrayList();
        if (written) |_| {
            self.diagnostic_text = self.diagnostic_buffer.items;
            self.diagnostic_input = input;
        } else |_| self.diagnostic_text = "out of memory";
    }

    /// Where in the input the error the last evaluation ended with was raised, or null when the place is not
    /// known or is in a file that has a name (`diagnostic` then names the file).
    ///
    /// 行と桁は 1 から数え、桁は文字(コードポイント)で数える。入力は、`beginEval` に渡した文字列である。
    /// `input_start` を置いた評価では、その位置から数える。
    pub fn diagnosticInputAt(self: *const Interpreter) ?positions_mod.Location {
        const at = self.diagnostic_input orelse return null;
        return at.location;
    }

    /// A place in a file: the name of the file, empty for the input of an evaluation that has no name, and the
    /// line and the column.
    pub const Place = struct { file: []const u8, location: positions_mod.Location };

    /// Where the error the last evaluation ended with was raised, with the name of its file, or null when the place
    /// is not known or is in an earlier nameless input.
    ///
    /// 名前のあるファイルの位置も返す(`diagnosticInputAt` は返さない)。名前のない入力の位置は、この評価の入力の
    /// ものだけを返す。前の入力が展開した呼び出しの位置は、どの入力のものか区別できないので返さない。名前の
    /// 文字列は、次の評価まで有効である(ADR-0061)。
    pub fn diagnosticPlace(self: *const Interpreter) ?Place {
        // `error_at` は、評価が値を送出して終わったときと、リーダが読めなかったとき(`readFailed`)だけ置かれ、
        // 評価の始まりで消える(`startEval`)。
        const at = self.error_at orelse return null;
        if (at.file.len == 0 and !at.current) return null;
        return .{ .file = at.file, .location = at.location };
    }

    /// The message of `diagnostic` without the place `diagnosticInputAt` returns, or the whole of `diagnostic`
    /// when there is no such place.
    pub fn diagnosticMessage(self: *const Interpreter) []const u8 {
        const at = self.diagnostic_input orelse return self.diagnostic_text;
        return self.diagnostic_text[at.body..];
    }

    /// Sets the most steps one top-level form may take, or null for no limit.
    ///
    /// 上限に達した形式は、`evalPrint` が `error.StepLimit` を返して終わる。ハンドラでは
    /// 捕まえられない。準拠スイートの実行器が、止まらないテストを打ち切るために使う
    /// (計画書 0024)。既定は上限なしである。
    pub fn setStepLimit(self: *Interpreter, limit: ?u64) void {
        self.ctx.step_limit = limit;
    }

    /// Whether `identifier` is bound: a global binding, or a special form.
    ///
    /// 準拠マトリクス(tools/coverage-report)が使う。名前を引くだけで、シンボルを
    /// インターンせず、セルも作らない。読まれただけの名前はシンボル表にあるが、束縛
    /// ではない。答えは REPL の最上位の束縛の表から出す(src/env.zig)。特殊形式は
    /// 最上位の構文の束縛で、変数はセルに値があるときだけ束縛済みである。
    pub fn isBound(self: *const Interpreter, identifier: []const u8) bool {
        const id = self.ctx.heap.symbols.lookup(identifier) orelse return false;
        return self.ctx.globals.isBound(id);
    }

    /// The names, starting with `prefix`, that are bound at the top level (those
    /// for which `isBound` is true), sorted by their bytes. The caller frees the slice.
    ///
    /// REPL の補完の候補に使う。セルもシンボルも作らず、ヒープの上限に計上しない一時的な
    /// 一覧である。名前の文字列はシンボル表の記憶域を指し、次の評価までの間だけ有効である
    /// (評価の中の GC が、使われなくなった名前を解放しうる)。`(sucheme core)` を直接
    /// 見る入口(`initCore`)では、`%` で始まる内部の名前は含めない(`Global.boundNames`)。
    /// 除くのは、`Core` を最初から見ている最上位の、取り込み前の名前だけである。`(import
    /// (only (sucheme core) %make-promise))` のように、利用者が明示して取り込んだ名前は、
    /// 自分で定義した `%own` と同じく、束縛として一覧に出る。
    /// 呼び出し側は、補完の直前に取得し、評価をはさんで保持しない。
    pub fn boundNames(self: *const Interpreter, alloc: std.mem.Allocator, prefix: []const u8) error{OutOfMemory}![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(alloc);
        try self.ctx.globals.boundNames(alloc, &self.ctx.heap.symbols, prefix, &list);
        return list.toOwnedSlice(alloc);
    }

    /// `e`, the error that processing the top-level form `form` failed with, after
    /// keeping where it was raised for `diagnostic`.
    /// 展開器がより内側の形式の位置を記録していなければ、最上位の形式の位置にする。ライブラリの
    /// 宣言の誤りなど、展開器の外で送出したものは、こちらになる。
    fn located(self: *Interpreter, e: Error, table: *const positions_mod.Table, form: value.Value) Error {
        if (e != error.Raised) return e;
        self.ctx.noteRaisedAt(table.of(form));
        // 実行した呼び出しが誤りを送出していれば(ライブラリの本体を走らせたときなど)、その位置を使う。
        if (self.callSpotAt()) |at| {
            self.error_at = at;
        } else if (self.ctx.raisedPosition()) |p| {
            // 展開の誤りの位置は、この評価の入力の表から引いたものである。
            self.error_at = .{ .file = table.fileName(p.file), .location = p.location, .current = true };
        }
        return e;
    }

    /// Keeps where in the input the reader failed, when `err` is a syntax error, and returns `err`.
    ///
    /// 位置は `diagnosticPlace` だけが返す(スライス 11g)。説明の文面(`keepDiagnostic` は、送出された値の
    /// ない誤りに前置きを付けない)、`diagnosticInputAt` と `diagnosticMessage` は変えない。REPL、`--tui`、
    /// WASM の出力を変えないためである(ADR-0061 の決定4)。名前は、この評価の位置の表にある写しを使う。
    fn readFailed(self: *Interpreter, e: *Eval, err: reader.Error) reader.Error {
        const syntax: reader.SyntaxError = switch (err) {
            error.OutOfMemory, error.HeapLimit => return err,
            else => |s| s,
        };
        const offset = e.reader.failedAt(syntax);
        // 読み手の `cursor` は、記録した位置までしか進まず、戻れないので、始まりから数え直す。誤りのときだけである。
        var cursor: positions_mod.Cursor = .{ .location = self.input_start };
        const recording = e.recording orelse return err;
        self.error_at = .{
            .file = e.table.fileName(recording.file),
            .location = cursor.locate(e.reader.src, offset),
            .current = true,
        };
        return err;
    }

    /// Where the call that raised the value raised is, when it has a place.
    /// 名前はコンテキストの表にあり、インタプリタが解放されるまで有効である。
    fn callSpotAt(self: *const Interpreter) ?ErrorAt {
        const spot = self.ctx.raisedCallSpot() orelse return null;
        return .{
            .file = self.ctx.source_names.nameOf(spot.file),
            .location = .{ .line = spot.line, .column = spot.column },
            .current = self.ctx.source_names.isCurrentInput(spot.file),
        };
    }

    /// Writes `v`, a result of a form, and a newline, unless it is the
    /// unspecified value.
    /// 定義は何も出力しない。最上位の未規定値も表示しない。データの中の未規定値は、
    /// プリンタが `#<unspecified>` と書く。複数値の1つが未規定値のときも、1つの結果と
    /// して同じく表示しない。
    /// 循環した結果も止まらずに書く(`write` の形。スライス 5j)。プリンタの作業領域が上限に
    /// 収まらなければ、`HeapLimit` で、ヒープの上限の誤りになる。
    fn printResult(self: *Interpreter, out: *std.Io.Writer, v: value.Value) Error!void {
        if (v.kind() == .unspecified) return;
        try printer.print(out, &self.ctx.heap, &self.ctx.heap.symbols, v, .write);
        try out.writeByte('\n');
    }
};

/// The most bytes a description writes of the values it shows: the irritants
/// of a condition, or a value raised that is not a condition.
/// Why: プリミティブの失敗の irritant は呼び出しの引数なので、長いリストやベクタがそのまま
/// 診断に入りうる。WASM の境界は診断の一行を固定の大きさのバッファに書く(`src/wasm.zig` の
/// `sucheme_eval_begin`)。値の部分を切るのは、ふつうのメッセージの一行がそこに収まるためで
/// ある。診断そのものはメッセージを切らない。メッセージが長すぎて一行が収まらないときは、
/// 境界の側が一行を切る(`errorLine`)。
pub const shown_value_bytes = 128;

/// Writes `v`, a value raised, as `diagnostic` shows it.
/// 値の部分は `shown_value_bytes` までで切り、切ったら `...` を付ける。プリンタの作業領域が
/// ヒープの上限に収まらないときも、そこまでで切る。上限の誤りの説明を書くときに、ヒープは
/// 上限の際にあるからである。
fn describeRaised(out: *std.Io.Writer, h: *heap.Heap, v: value.Value) printer.Error!void {
    var buf: [shown_value_bytes]u8 = undefined;
    var shown: std.Io.Writer = .fixed(&buf);
    const written = if (v.asCondition()) |c| blk: {
        // メッセージは文字列のはずだが、文字列でなくても panic せずに write の形で書く
        // (docs/design/runtime.md の未処理例外は、報告の経路で停止しないことを求める)。
        if (c.message.asString()) |text| try out.writeAll(text.bytes) else break :blk printer.print(&shown, h, &h.symbols, c.message, .write);
        break :blk writeIrritants(&shown, h, c.irritants);
    } else printer.print(&shown, h, &h.symbols, v, .write);
    written catch |e| switch (e) {
        error.WriteFailed, error.HeapLimit => {
            try out.writeAll(wholeCharacters(shown.buffered()));
            return out.writeAll("...");
        },
        else => return e,
    };
    try out.writeAll(shown.buffered());
}

/// `bytes`, valid UTF-8 cut short at some byte, without the character the cut
/// fell in.
/// 診断は妥当な UTF-8 でなければならない(ADR-0008)。最後の先頭バイトから始まる列が、
/// その先頭バイトが示す長さに足りなければ、その列を落とす。
fn wholeCharacters(bytes: []const u8) []const u8 {
    var start = bytes.len;
    // 後続バイト(0b10xxxxxx)をさかのぼり、最後の文字の先頭を探す。文字は4バイトまでである。
    while (start > 0 and bytes.len - start < 4) {
        start -= 1;
        if (bytes[start] & 0xC0 != 0x80) break;
    }
    if (start == bytes.len) return bytes;
    const need = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return bytes[0..start];
    return if (bytes.len - start < need) bytes[0..start] else bytes;
}

/// The line `error: <message>` and a newline, written in `buf`; when it does
/// not fit, the message is cut short at a character and `...` is put after it.
/// WASM の境界は、診断の一行を固定の大きさのバッファに書く(`src/wasm.zig` の
/// `sucheme_eval_begin`)。収まらない一行も、メッセージを失わずに、読める先頭を残す。
/// `message` は妥当な UTF-8 で、`buf` は `error: ...` と改行が入る大きさでなければならない。
pub fn errorLine(buf: []u8, message: []const u8) []const u8 {
    const prefix = "error: ";
    const cut_suffix = "...\n";
    std.debug.assert(buf.len >= prefix.len + cut_suffix.len);
    if (std.fmt.bufPrint(buf, prefix ++ "{s}\n", .{message})) |line| return line else |_| {}
    const kept = wholeCharacters(message[0 .. buf.len - prefix.len - cut_suffix.len]);
    return std.fmt.bufPrint(buf, prefix ++ "{s}" ++ cut_suffix, .{kept}) catch unreachable;
}

/// Writes each of `irritants`, a list, after a space.
/// irritant のリストの cdr が循環していても、書き出す先が満杯になったところで止まる。
fn writeIrritants(out: *std.Io.Writer, h: *heap.Heap, irritants: value.Value) printer.Error!void {
    var it = irritants;
    while (it.asPair()) |p| : (it = p.cdr) {
        try out.writeByte(' ');
        try printer.print(out, h, &h.symbols, p.car, .write);
    }
}

/// The message for an error that nothing described more closely.
fn describe(e: Error) []const u8 {
    return switch (e) {
        error.Incomplete,
        error.UnexpectedCloseParen,
        error.MissingDatum,
        error.MissingCommentedDatum,
        error.UnexpectedDot,
        error.InvalidEscape,
        error.InvalidSymbolEscape,
        error.InvalidCharacter,
        error.InvalidUtf8,
        error.InvalidToken,
        error.IntegerOutOfRange,
        error.InvalidByte,
        error.UndefinedLabel,
        error.DuplicateLabel,
        error.MissingLabeledDatum,
        error.CircularCode,
        => |syntax| reader.describe(syntax),
        error.OutOfMemory => "out of memory",
        // 予約も尽きて条件を作れなかったときも、上限に達したことを伝える。
        error.HeapLimit, error.ReserveExhausted => context.heap_limit_message,
        error.StepLimit => "step limit exceeded",
        else => @errorName(e),
    };
}

test {
    std.testing.refAllDecls(@This());
    _ = bigint;
    _ = flonum;
    _ = exact;
    _ = unicode;
}

fn evalPrinted(src: []const u8) ![]const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var w: std.Io.Writer = .fixed(&S.buf);
    try interp.evalPrint(arena.allocator(), src, &w);
    return w.buffered();
}

test "a fold-case directive on one line of the REPL applies to the lines after it, until no-fold-case" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "'Abc\n", &w);
    try interp.evalPrint(arena.allocator(), "#!fold-case\n", &w);
    try interp.evalPrint(arena.allocator(), "'Abc\n", &w);
    try interp.evalPrint(arena.allocator(), "(eq? 'Abc 'aBC)\n", &w);
    try interp.evalPrint(arena.allocator(), "#!no-fold-case\n", &w);
    try interp.evalPrint(arena.allocator(), "'Abc\n", &w);
    try std.testing.expectEqualStrings("Abc\nabc\n#t\nAbc\n", w.buffered());
}

/// What `stepEval` writes for `src`, `budget` steps at a time, and how many times control
/// came back with `more`. 制御が戻るたびに、停止した機械のレジスタだけをルートにして GC する。
fn steppedOutput(interp: *Interpreter, arena: std.mem.Allocator, src: []const u8, budget: u64, out: *std.Io.Writer, yields: *usize) !void {
    try interp.beginEval(arena, src, out);
    while (true) switch (try interp.stepEval(budget)) {
        .done => return,
        .more => {
            yields.* += 1;
            interp.ctx.collectIdle();
        },
        .interrupted, .needs_input => return error.TestUnexpectedResult,
    };
}

const stepped_programs = [_][]const u8{
    "(define (fact n) (if (= n 0) 1 (* n (fact (- n 1))))) (fact 10) (write-string \"hi\") (values 1 2) (values)",
    "(define k #f) (+ 1 (call/cc (lambda (c) (set! k c) 1))) (define n 0) (if (< n 2) (begin (set! n (+ n 1)) (k n)) 'end)",
    "(import (scheme base)) (define-library (x) (import (scheme base)) (export f) (begin (define (f) 5))) (import (x)) (f)",
    "(with-exception-handler (lambda (e) 10) (lambda () (+ 1 (raise-continuable 'oops))))",
    "(define (loop n) (if (= n 0) 'ok (loop (- n 1)))) (loop 300) (let-values (((a b) (values 1 2))) (+ a b))",
};

test "evaluating a few steps at a time writes what evalPrint writes, however the budget cuts it, with a collection at every pause" {
    for (stepped_programs) |src| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var base: Interpreter = undefined;
        try base.init(std.testing.allocator);
        defer base.deinit();
        var expected_buf: [512]u8 = undefined;
        var expected: std.Io.Writer = .fixed(&expected_buf);
        try base.evalPrint(arena.allocator(), src, &expected);
        for ([_]u64{ 1, 2, 7, 100 }) |budget| {
            var interp: Interpreter = undefined;
            try interp.initWithOptions(std.testing.allocator, .{ .stress = true });
            defer interp.deinit();
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            var yields: usize = 0;
            try steppedOutput(&interp, arena.allocator(), src, budget, &w, &yields);
            try std.testing.expectEqualStrings(expected.buffered(), w.buffered());
            if (budget <= 2) try std.testing.expect(yields > 0);
            try std.testing.expect(interp.eval == null);
        }
    }
}

test "one budget is shared by the forms of a stepped evaluation, so a call gives control back inside a long input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (0..100) |_| try source.appendSlice(std.testing.allocator, "(+ 1 1) ");
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), source.items, &w);
    // 1つの形式は数歩で終わる。予算が形式をまたいで共有されなければ、最初の呼び出しが全体を走る。
    try std.testing.expectEqual(.more, try interp.stepEval(100));
    try std.testing.expect(w.buffered().len < 200);
    var calls: usize = 1;
    while (try interp.stepEval(100) != .done) calls += 1;
    try std.testing.expect(calls >= 3);
    try std.testing.expectEqual(200, w.buffered().len);
}

/// The deepest the continuation of the running form got after `first` steps, and
/// after `second` more, of `source`, whose last form does not end.
fn steppedDepths(source: []const u8, first: u64, second: u64) ![2]usize {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), source, &w);
    defer interp.abortEval();
    try std.testing.expectEqual(.more, try interp.stepEval(first));
    const early = interp.eval.?.machine.peak_depth;
    try std.testing.expectEqual(.more, try interp.stepEval(second));
    return .{ early, interp.eval.?.machine.peak_depth };
}

test "a call with a place to a procedure without places, in tail position, keeps the continuation at the same depth" {
    // 位置を持つ呼び出しが、位置を持たない手続き(機械の操作と、埋め込みの標準ライブラリ)を
    // 呼ぶと、継続に印の枠を積む(ADR-0066)。末尾の位置で繰り返しても、印は置き換わり、
    // 継続は深くならない。終わらないループを、歩数で区切って測る。
    const loops = [_][]const u8{
        "(define (spin n) (apply spin (list (+ n 1)))) (spin 0)",
        "(define (spin n) (call-with-values (lambda () (+ n 1)) spin)) (spin 0)",
        "(define (spin n) (apply apply spin (list (list (+ n 1))))) (spin 0)",
    };
    for (loops) |source| {
        const depths = try steppedDepths(source, 2_000, 200_000);
        try std.testing.expectEqual(depths[0], depths[1]);
    }
    // 対照: 末尾でない呼び出しのループは、歩数に比例して深くなる。上の比較が、深さを測れて
    // いることを確かめる。
    const growing = try steppedDepths("(define (grow n) (+ 1 (apply grow (list (+ n 1))))) (grow 0)", 2_000, 200_000);
    try std.testing.expect(growing[1] > growing[0] + 1000);
}

test "an error in a stepped evaluation ends it, is described as evalPrint describes it, and the next one runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), "(define x 1) (car x)", &w);
    while (true) {
        const status = interp.stepEval(1) catch |e| {
            try std.testing.expectEqual(error.Raised, e);
            break;
        };
        try std.testing.expectEqual(.more, status);
    }
    try std.testing.expect(interp.eval == null);
    try std.testing.expect(interp.ctx.parked == null);
    try std.testing.expect(std.mem.indexOf(u8, interp.diagnostic(), "car") != null);
    // 誤りの前の定義は残り、次の評価は走る。
    try interp.evalPrint(arena.allocator(), "x", &w);
    try std.testing.expectEqualStrings("1\n", w.buffered());
}

test "an error in a stepped evaluation says the place of the call, whatever the budget and the collections" {
    for ([_]bool{ false, true }) |stress| for ([_]u64{ 1, 7, 1000 }) |budget| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var interp: Interpreter = undefined;
        try interp.init(std.testing.allocator);
        defer interp.deinit();
        interp.ctx.heap.options.stress = stress;
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        // 止まっている間も、位置と組の値は回収されない。
        try interp.beginEval(arena.allocator(), "(define (f x)\n  (car x))\n(f 5)", &w);
        while (true) {
            const status = interp.stepEval(budget) catch |e| {
                try std.testing.expectEqual(error.Raised, e);
                break;
            };
            try std.testing.expectEqual(.more, status);
        }
        try expectDiagnostic("2:3: wrong type of argument to car 5", interp.diagnostic());
        // 次の評価は、前の位置を引き継がない。
        try interp.beginEval(arena.allocator(), "(undefined-name 1)", &w);
        while (true) {
            _ = interp.stepEval(budget) catch break;
        }
        try expectDiagnostic("unbound variable: undefined-name", interp.diagnostic());
    };
}

test "an interrupted evaluation goes on where it was, or is dropped with its definitions kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), "(define y 5) (define (spin) (spin)) (spin)", &w);
    // 止まらない形式の途中で、割り込みの要求を立てる。
    var interrupted = false;
    var rounds: usize = 0;
    while (!interrupted) : (rounds += 1) {
        if (rounds == 20) interp.ctx.interrupt.store(true, .monotonic);
        switch (try interp.stepEval(100)) {
            .more => {},
            .interrupted => interrupted = true,
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(interp.ctx.parked != null);
    // 続けられる。
    try std.testing.expectEqual(.more, try interp.stepEval(100));
    interp.abortEval();
    try std.testing.expect(interp.eval == null);
    try std.testing.expect(interp.ctx.parked == null);
    try interp.evalPrint(arena.allocator(), "y", &w);
    try std.testing.expectEqualStrings("5\n", w.buffered());
}

test "an interrupt request belongs to the evaluation that is running: begin and the end of one take it down" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // 評価が無い間に立った要求は、次の評価を中断しない。
    interp.ctx.interrupt.store(true, .monotonic);
    try interp.beginEval(arena.allocator(), "(define (spin) (spin)) (spin)", &w);
    try std.testing.expect(!interp.ctx.interrupt.load(.monotonic));
    try std.testing.expectEqual(.more, try interp.stepEval(10));
    // 予算 0 でも、要求は先に見られる(予算の尽きより前)。
    interp.ctx.interrupt.store(true, .monotonic);
    try std.testing.expectEqual(.interrupted, try interp.stepEval(0));
    // 捨てるときも、要求を残さない。
    interp.ctx.interrupt.store(true, .monotonic);
    interp.abortEval();
    try std.testing.expect(!interp.ctx.interrupt.load(.monotonic));
    // 評価が終わったあとに立った要求も、次の評価の始まりで捨てる。
    interp.ctx.interrupt.store(true, .monotonic);
    try interp.beginEval(arena.allocator(), "2", &w);
    try std.testing.expectEqual(.done, try interp.stepEval(10));
}

test "the step limit ends a stepped evaluation with StepLimit and a description" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.setStepLimit(1000);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), "(let loop () (loop))", &w);
    while (true) {
        _ = interp.stepEval(64) catch |e| {
            try std.testing.expectEqual(error.StepLimit, e);
            break;
        };
    }
    try expectDiagnostic("step limit exceeded", interp.diagnostic());
}

// ---- 入力待ち(スライス 8f-1、ADR-0055) ----

/// What the host gives when a read waits: some bytes, or the end.
const Feed = union(enum) { text: []const u8, eof };

/// One evaluation of a waiting test: its input, what the host gives each time a read waits,
/// the output it writes, and how many times it waits.
const Round = struct { src: []const u8, feeds: []const Feed = &.{}, out: []const u8, waits: usize };

/// Evaluates `round` `budget` steps at a time, gives it `feeds` one at a time whenever a read
/// waits, and collects at every pause, so that only the registers that the machine parked
/// keep what the call that waited needs. Returns how many times it waited.
fn runRound(interp: *Interpreter, arena: std.mem.Allocator, round: Round, budget: u64, out: *std.Io.Writer) !usize {
    try interp.beginEval(arena, round.src, out);
    var next: usize = 0;
    var waits: usize = 0;
    while (true) {
        const status = interp.stepEval(budget) catch |e| {
            std.debug.print("{s}: {s}\n", .{ round.src, interp.diagnostic() });
            return e;
        };
        switch (status) {
            .done => return waits,
            .more => interp.ctx.collectIdle(),
            .interrupted => return error.TestUnexpectedResult,
            .needs_input => {
                waits += 1;
                interp.ctx.collectIdle();
                if (next == round.feeds.len) return error.TestUnexpectedResult;
                switch (round.feeds[next]) {
                    .text => |bytes| try interp.provideInput(bytes),
                    .eof => interp.provideEof(),
                }
                next += 1;
            },
        }
    }
}

/// Runs the rounds in one interpreter whose console input is the host's, for each budget.
fn expectRounds(rounds: []const Round) !void {
    for ([_]u64{ 1, 3, 1000 }) |budget| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var interp: Interpreter = undefined;
        try interp.initWithOptions(std.testing.allocator, .{ .stress = true });
        defer interp.deinit();
        interp.useHostInput();
        var discard: std.Io.Writer.Discarding = .init(&.{});
        try interp.evalPrint(arena.allocator(), "(import (scheme write) (scheme read))", &discard.writer);
        for (rounds) |round| {
            var buf: [256]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            const waits = try runRound(&interp, arena.allocator(), round, budget, &w);
            try std.testing.expectEqualStrings(round.out, w.buffered());
            try std.testing.expectEqual(round.waits, waits);
        }
    }
}

// 入力待ちを起こす読み取りは、待つ前に何も消費しない。待ったあとにやり直す呼び出しが、結果を
// 返すことと、読み取りが読み進めた分の入力が、そのあとの読み取りに残ることを、読み取りの種類ごとに
// 固定する。

test "read-char waits for input, and reads what arrives, a multibyte character whole" {
    try expectRounds(&.{
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "λx" }}, .out = "#\\λ", .waits = 1 },
        // 渡された分の残りは、次の読み取りが先に読む。待たない。
        .{ .src = "(write (read-char))", .out = "#\\x", .waits = 0 },
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "y" }}, .out = "#\\y", .waits = 1 },
    });
}

test "a character that arrives in pieces is waited for whole, by read-char and by read-line" {
    // WASM は、1回に渡すバイト列を妥当な UTF-8 に限る。ここは、境界の検査に頼らない防御である。
    try expectRounds(&.{
        .{ .src = "(write (read-char))", .feeds = &.{ .{ .text = "\xCE" }, .{ .text = "\xBB" } }, .out = "#\\\u{3bb}", .waits = 2 },
        .{ .src = "(write (read-line))", .feeds = &.{ .{ .text = "a\xCE" }, .{ .text = "\xBB\n" } }, .out = "\"a\u{3bb}\"", .waits = 2 },
    });
}

test "char-ready? is false while only the start of a character has arrived" {
    try expectRounds(&.{
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "x\xCE" }}, .out = "#\\x", .waits = 1 },
        .{ .src = "(write (char-ready?))", .out = "#f", .waits = 0 },
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "\xBB" }}, .out = "#\\\u{3bb}", .waits = 1 },
        .{ .src = "(write (char-ready?))", .out = "#f", .waits = 0 },
    });
}

test "peek-char waits, and reads past nothing" {
    try expectRounds(&.{
        .{ .src = "(write (peek-char)) (write (peek-char)) (write (read-char))", .feeds = &.{.{ .text = "k" }}, .out = "#\\k#\\k#\\k", .waits = 1 },
    });
}

test "read-line waits until the end of the line arrives, and keeps what it has seen for the retry" {
    try expectRounds(&.{
        // 行の終わりが無い間は、何も読まない。渡された分がたまり、改行が来たところで1回で読む。
        .{ .src = "(write (read-line))", .feeds = &.{ .{ .text = "ab" }, .{ .text = "cd\nrest" } }, .out = "\"abcd\"", .waits = 2 },
        // 次の行の頭は、前の読み取りの残りである。終端が来れば、改行の無い最後の行になる。
        .{ .src = "(write (read-line))", .feeds = &.{.eof}, .out = "\"rest\"", .waits = 1 },
        .{ .src = "(write (eof-object? (read-line)))", .out = "#t", .waits = 0 },
    });
}

test "read-line does not end a line at a carriage return until it knows whether a line feed follows" {
    try expectRounds(&.{
        .{ .src = "(write (read-line)) (write (read-line))", .feeds = &.{ .{ .text = "ab\r" }, .{ .text = "\ncd\n" } }, .out = "\"ab\"\"cd\"", .waits = 2 },
        .{ .src = "(write (read-line))", .feeds = &.{ .{ .text = "x\r" }, .{ .text = "y\n" } }, .out = "\"x\"", .waits = 2 },
        // 復帰のあとが改行でなければ、その文字は次の行の頭である。
        .{ .src = "(write (read-line))", .out = "\"y\"", .waits = 0 },
    });
}

test "read-string waits until k characters have arrived, or the end, and reads nothing before" {
    try expectRounds(&.{
        // 長さ 0 は、何も読まないので、入力が空で終端も無くても、待たない。
        .{ .src = "(write (read-string 0))", .out = "\"\"", .waits = 0 },
        .{ .src = "(write (read-string 3))", .feeds = &.{ .{ .text = "a" }, .{ .text = "bcde" } }, .out = "\"abc\"", .waits = 2 },
        // 終端は、足りない分を待たずに、あるだけを返す。そのあとは終端のオブジェクトである。
        .{ .src = "(write (read-string 5)) (write (eof-object? (read-string 5)))", .feeds = &.{.eof}, .out = "\"de\"#t", .waits = 1 },
        // 長さ 0 は、何も読まないので、待たない。
        .{ .src = "(write (read-string 0))", .out = "\"\"", .waits = 0 },
    });
}

test "read waits while the datum is not complete, and while a token could go on" {
    try expectRounds(&.{
        .{ .src = "(write (read))", .feeds = &.{ .{ .text = "(1 2" }, .{ .text = " 3)" } }, .out = "(1 2 3)", .waits = 2 },
        // 渡された分の終わりのトークンは、続くかもしれないので、閉じるまで待つ。
        .{ .src = "(write (read))", .feeds = &.{ .{ .text = "abc" }, .{ .text = " " } }, .out = "abc", .waits = 2 },
        // 先頭のデータは、後ろに続きがあれば、待たずに読める。残りは次の読み取りのものである。
        .{ .src = "(write (list (read) (read)))", .feeds = &.{.{ .text = "1 2 3" }}, .out = "(1 2)", .waits = 1 },
        .{ .src = "(write (read))", .feeds = &.{.{ .text = "\n" }}, .out = "3", .waits = 1 },
        // 空白だけのときは待つ。終端が来れば、終端のオブジェクトである。
        .{ .src = "(write (eof-object? (read)))", .feeds = &.{ .{ .text = "  ; note" }, .eof }, .out = "#t", .waits = 2 },
    });
}

test "char-ready? answers without waiting" {
    try expectRounds(&.{
        .{ .src = "(write (char-ready?))", .out = "#f", .waits = 0 },
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "q" }}, .out = "#\\q", .waits = 1 },
        .{ .src = "(write (char-ready?))", .out = "#f", .waits = 0 },
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "rs" }}, .out = "#\\r", .waits = 1 },
        .{ .src = "(write (char-ready?))", .out = "#t", .waits = 0 },
        .{ .src = "(write (read-char))", .out = "#\\s", .waits = 0 },
        .{ .src = "(write (char-ready?))", .out = "#f", .waits = 0 },
        .{ .src = "(write (read-char))", .feeds = &.{.eof}, .out = "#<eof>", .waits = 1 },
        .{ .src = "(write (char-ready?))", .out = "#t", .waits = 0 },
    });
}

test "after the end every read gets the end, in every evaluation, and input given later is dropped" {
    try expectRounds(&.{
        .{ .src = "(write (read-char))", .feeds = &.{.{ .text = "a" }}, .out = "#\\a", .waits = 1 },
        .{ .src = "(write (read-char))", .feeds = &.{.eof}, .out = "#<eof>", .waits = 1 },
        .{ .src = "(write (list (eof-object? (read-char)) (eof-object? (peek-char)) (eof-object? (read-line)) (eof-object? (read-string 2)) (eof-object? (read))))", .out = "(#t #t #t #t #t)", .waits = 0 },
    });
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.useHostInput();
    interp.provideEof();
    try interp.provideInput("late");
    try std.testing.expectEqualStrings("", interp.console_host.pending());
}

test "the binary reads do not reach the console, which is a textual port, so they never wait" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.useHostInput();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for ([_][]const u8{ "(read-u8)", "(peek-u8)", "(read-bytevector 1)", "(u8-ready?)" }) |src| {
        try interp.beginEval(arena.allocator(), src, &w);
        try std.testing.expectError(error.Raised, stepToEnd(&interp));
        try std.testing.expect(std.mem.indexOf(u8, interp.diagnostic(), "wrong type") != null);
    }
}

fn stepToEnd(interp: *Interpreter) !void {
    while (true) switch (try interp.stepEval(100)) {
        .done => return,
        .more => {},
        .interrupted, .needs_input => return error.TestUnexpectedResult,
    };
}

test "a read that waits keeps what the call needs: the operands made before, the handlers and the winders" {
    try expectRounds(&.{
        // 引数の途中の値(文字列)は、待つ間も継続が持つ。
        .{ .src = "(write (list (make-string 2 #\\x) (read-char) (string #\\y)))", .feeds = &.{.{ .text = "a" }}, .out = "(\"xx\" #\\a \"y\")", .waits = 1 },
        // 末尾位置の読み取り。
        .{ .src = "(define (f) (read-char)) (write (f))", .feeds = &.{.{ .text = "b" }}, .out = "#\\b", .waits = 1 },
        // ハンドラの中で待つ。
        .{ .src = "(write (with-exception-handler (lambda (e) (char->integer (read-char))) (lambda () (+ 1 (raise-continuable 'x)))))", .feeds = &.{.{ .text = "a" }}, .out = "98", .waits = 1 },
        // `dynamic-wind` の after で待つ。巻き戻しは、待ったあとに続く。
        .{ .src = "(write (dynamic-wind (lambda () #f) (lambda () 'body) (lambda () (write (read-char)))))", .feeds = &.{.{ .text = "z" }}, .out = "#\\zbody", .waits = 1 },
        // 継続の脱出が呼ぶ after で待つ。
        .{ .src = "(write (call/cc (lambda (k) (dynamic-wind (lambda () #f) (lambda () (k 'out)) (lambda () (write (read-char)))))))", .feeds = &.{.{ .text = "w" }}, .out = "#\\wout", .waits = 1 },
        // 送出された値をハンドラに渡す経路(`raise`)でも待つ。ハンドラが戻るので、二次の誤りになる。
        .{ .src = "(guard (c (#t (write (error-object? c)))) (with-exception-handler read-char (lambda () (raise (current-input-port)))))", .feeds = &.{.{ .text = "q" }}, .out = "#t", .waits = 1 },
        // 待つ呼び出しは、`call/cc` で捕まえた継続のもとで、複数回やり直せる。
        .{ .src = "(define n 0) (define k #f) (let* ((a (call/cc (lambda (c) (set! k c) 'first))) (b (read-char))) (write (list a b))) (set! n (+ n 1)) (if (< n 2) (k 'again))", .feeds = &.{ .{ .text = "a" }, .{ .text = "b" } }, .out = "(first #\\a)(again #\\b)", .waits = 2 },
    });
}

test "an evaluation that waits can be dropped, and what it defined stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.useHostInput();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.beginEval(arena.allocator(), "(define z 7) (read-char)", &w);
    try std.testing.expectEqual(.needs_input, try interp.stepEval(100));
    try std.testing.expect(interp.ctx.parked != null);
    // 待っている間に、もう一度呼んでも、待ちのままである(入力が届いていない)。
    try std.testing.expectEqual(.needs_input, try interp.stepEval(100));
    interp.abortEval();
    try std.testing.expect(interp.eval == null);
    try std.testing.expect(interp.ctx.parked == null);
    try std.testing.expect(interp.ctx.heap.console_host == null);
    try interp.evalPrint(arena.allocator(), "z", &w);
    try std.testing.expectEqualStrings("7\n", w.buffered());
}

test "a read cannot wait where the host cannot be given control back: a library body, or evalPrint" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.useHostInput();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(read-char)", &w));
    try std.testing.expect(std.mem.indexOf(u8, interp.diagnostic(), "cannot wait for input in read-char") != null);
    // ライブラリの本体は、入れ子の実行で走る。ここでは待てない。誤りは `guard` が受け取れる。
    try interp.beginEval(arena.allocator(), "(define-library (w) (import (scheme base)) (export x) (begin (define x (guard (e (#t 'could-not-wait)) (read-char))))) (import (w)) (import (scheme write)) (write x)", &w);
    try stepToEnd(&interp);
    try std.testing.expectEqualStrings("could-not-wait", w.buffered());
}

test "the input the host gives counts against the limit of the heap, until it is read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.useHostInput();
    // 最初の呼び出しの展開が、位置のファイル名の表に、空の名前を1つ載せる(ADR-0054)。計上は、それを含めて数える。
    var warm: [8]u8 = undefined;
    var warm_out: std.Io.Writer = .fixed(&warm);
    try interp.evalPrint(arena.allocator(), "(+ 1 1)", &warm_out);
    const before = interp.ctx.heap.resident;
    try interp.provideInput("0123456789");
    try std.testing.expect(interp.ctx.heap.resident >= before + 10);
    // 上限に収まらない入力は断り、持っているものは変えない。
    const limit = interp.ctx.heap.options.limit;
    interp.ctx.heap.options.limit = interp.ctx.heap.held() + 16;
    const big: [4096]u8 = @splat('x');
    try std.testing.expectError(error.HeapLimit, interp.provideInput(&big));
    try std.testing.expectEqualStrings("0123456789", interp.console_host.pending());
    interp.ctx.heap.options.limit = limit;
    // 読み終えると、計上は戻る。
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(string-length (read-string 10))", &w);
    try std.testing.expectEqual(before, interp.ctx.heap.resident);
}

test "a fold-case directive survives an error later in the same input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "#!fold-case (car 1)", &w));
    try interp.evalPrint(arena.allocator(), "'Abc\n", &w);
    try std.testing.expectEqualStrings("abc\n", w.buffered());
}

test "a fold-case directive survives a reader error in the same input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // 閉じていない括弧で、リーダが失敗する。指令はその前に読んである。
    try std.testing.expectError(error.Incomplete, interp.evalPrint(arena.allocator(), "(#!fold-case", &w));
    try interp.evalPrint(arena.allocator(), "'Abc\n", &w);
    try std.testing.expectEqualStrings("abc\n", w.buffered());
}

test "isBound answers for the primitives, the special forms and nothing else" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    // プリミティブは大域環境の束縛、特殊形式は REPL の最上位の構文の束縛である。
    try std.testing.expect(interp.isBound("+"));
    try std.testing.expect(interp.isBound(">="));
    for ([_][]const u8{ "define", "quote", "if", "lambda", "begin", "set!", "define-syntax", "syntax-rules", "let-syntax", "letrec-syntax", "syntax-error", "parameterize", "else", "=>", "_", "...", "unquote", "unquote-splicing" }) |keyword| {
        try std.testing.expect(interp.isBound(keyword));
    }
    // Why: 未束縛の例は、どの段階でも束縛されない名前にする。R7RS の名前は、いつか束縛される
    // (`car` はスライス 1k で、`call/cc` は段階2で束縛される)ので、例に使うとそのたびに落ちる。
    try std.testing.expect(!interp.isBound("no-such-procedure"));
    try std.testing.expect(!interp.isBound("frobnicate"));
    try std.testing.expect(!interp.isBound(""));
    // 名前の綴りが完全に一致するものだけを束縛済みとする。
    try std.testing.expect(!interp.isBound("++"));
    try std.testing.expect(!interp.isBound("Define"));
}

test "isBound follows definitions, and a name that was only read is not bound" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // リーダはシンボルをインターンするが、インターンは束縛ではない。
    try interp.evalPrint(arena.allocator(), "'seen", &w);
    try std.testing.expect(!interp.isBound("seen"));
    // 仮引数は局所の束縛で、最上位の束縛ではない。
    try interp.evalPrint(arena.allocator(), "((lambda (zork) zork) 1)", &w);
    try std.testing.expect(!interp.isBound("zork"));
    try interp.evalPrint(arena.allocator(), "(define x 1)", &w);
    try std.testing.expect(interp.isBound("x"));
    // 失敗した行が定義しなかった名前は束縛されない。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(define y nope)", &w));
    try std.testing.expect(!interp.isBound("y"));
}

test "boundNames of the standard environment lists exactly the bound names, sorted, without internal ones" {
    for ([_]bool{ false, true }) |stress| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var interp: Interpreter = undefined;
        try interp.initWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        // 定義と、名前を読んだだけの行と、失敗した定義。
        try interp.evalPrint(arena.allocator(), "(define zebra-mine 1)", &w);
        try interp.evalPrint(arena.allocator(), "'only-read", &w);
        try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(define zebra-failed nope)", &w));
        const cells = interp.ctx.heap.countOf(value.Cell);
        const symbols = interp.ctx.heap.symbols.entries.items.len;

        const all = try interp.boundNames(std.testing.allocator, "");
        defer std.testing.allocator.free(all);
        // 並び順は、バイト順で、重複が無い。
        for (all[1..], 0..) |next, i| try std.testing.expect(std.mem.lessThan(u8, all[i], next));
        // 列挙したものは束縛済みで、内部の名前(`%`)は無い。
        for (all) |bound| {
            try std.testing.expect(interp.isBound(bound));
            try std.testing.expect(!std.mem.startsWith(u8, bound, "%"));
        }
        // 標準環境のプリミティブ、手続き、特殊形式、補助構文、マクロ、定義した名前が入る。
        for ([_][]const u8{ "car", "map", "define", "else", "cond", "zebra-mine" }) |wanted| try expectListed(all, wanted);
        for ([_][]const u8{ "only-read", "zebra-failed", "no-such-name" }) |absent| try std.testing.expect(!listed(all, absent));

        const z = try interp.boundNames(std.testing.allocator, "zebra");
        defer std.testing.allocator.free(z);
        try std.testing.expectEqual(1, z.len);
        try std.testing.expectEqualStrings("zebra-mine", z[0]);
        const none = try interp.boundNames(std.testing.allocator, "zebra-mine-");
        defer std.testing.allocator.free(none);
        try std.testing.expectEqual(0, none.len);
        // 接頭辞は先頭の一致である。語の途中の一致(`zebra-mine` の `mine`)は拾わない。
        const inner = try interp.boundNames(std.testing.allocator, "mine");
        defer std.testing.allocator.free(inner);
        try std.testing.expectEqual(0, inner.len);

        // 列挙は、セルもシンボルも作らない。
        try std.testing.expectEqual(cells, interp.ctx.heap.countOf(value.Cell));
        try std.testing.expectEqual(symbols, interp.ctx.heap.symbols.entries.items.len);
    }
}

test "boundNames does not make the cells of the primitives, and leaves out the internal names of the core" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    const cells = interp.ctx.heap.countOf(value.Cell);
    const used = interp.ctx.heap.symbols.charged;
    const all = try interp.boundNames(std.testing.allocator, "");
    defer std.testing.allocator.free(all);
    try expectListed(all, "car");
    try expectListed(all, "if");
    // `(sucheme core)` のプリミティブには `%make-promise` のような内部の名前があり、`isBound` は
    // 真だが、補完の候補には出さない。
    try std.testing.expect(interp.isBound("%make-promise"));
    try std.testing.expect(!listed(all, "%make-promise"));
    try std.testing.expectEqual(cells, interp.ctx.heap.countOf(value.Cell));
    try std.testing.expectEqual(used, interp.ctx.heap.symbols.charged);
    // 列挙のあとも、プリミティブは初めて引かれるまでセルを持たない。
    try std.testing.expectEqual(0, cells);
    // 利用者が明示して取り込んだ `%` の名前は、自分の束縛なので出る。
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(import (only (sucheme core) %make-promise))", &w);
    const after = try interp.boundNames(std.testing.allocator, "%");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqual(1, after.len);
    try std.testing.expectEqualStrings("%make-promise", after[0]);
}

test "boundNames gives back what it took when an allocation fails" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    // 失敗の位置を進める。確保が失敗する間は OutOfMemory で、漏れない(テストの
    // アロケータが検出する)。失敗しなくなったら、結果は正しい。
    // Why: 接頭辞を空にして名前を多くし、リストの伸長を何度も起こす。伸長の途中の失敗では、
    // リストがそれまでの記憶域を持っているので、`errdefer` が返さなければ漏れる。その場での
    // 拡張(`resize`)は `fail_index` に数えられないので、`resize_fail_index` で必ず失敗させ、
    // 新しい確保に替えさせる。
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const names = interp.boundNames(failing.allocator(), "") catch |e| {
            try std.testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        defer failing.allocator().free(names);
        try expectListed(names, "car");
        // 伸長の途中で失敗する位置が、少なくとも1つあった。
        try std.testing.expect(fail_index > 2);
        break;
    }
}

test "boundNames of a bare top level is empty until something is imported" {
    var interp: Interpreter = undefined;
    try interp.initBare(std.testing.allocator, .{});
    defer interp.deinit();
    const none = try interp.boundNames(std.testing.allocator, "");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(0, none.len);
}

fn listed(names: []const []const u8, wanted: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, wanted)) return true;
    return false;
}

fn expectListed(names: []const []const u8, wanted: []const u8) !void {
    if (!listed(names, wanted)) {
        std.debug.print("not listed: {s}\n", .{wanted});
        return error.TestExpectedEqual;
    }
}

test "a failed import binds nothing, and a successful one is kept for the next line" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    try expectLinePrints(&interp, "(define-syntax kar (syntax-rules () ((_) 'macro)))", "");
    try expectLineFails(&interp, "(import (rename (only (sucheme core) car) (car kar)) (only (sucheme core) nope))", "bad import: nope is not exported by the import set");
    // 先の集合は束縛されず、REPL のマクロはそのままである。
    try expectLinePrints(&interp, "(kar)", "macro\n");
    try expectLinePrints(&interp, "(import (rename (only (sucheme core) car) (car kar)))", "");
    try expectLinePrints(&interp, "(kar '(1 2))", "1\n");
}

test "a library whose definition fails leaves nothing behind, and the same definition can be tried again" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        const definition = "(define-library (t a) (export f) (import (sucheme core)) (begin (define (f) 1) (define x (car 5))))";
        // 実行の誤り、展開の誤り、本体の終わりの未束縛の識別子のどれも、登録を残さない。
        try expectLineFails(&interp, definition, "wrong type of argument to car 5");
        try expectLineFails(&interp, "(import (t a))", "unknown library: (t a)");
        try expectLineFails(&interp, "(define-library (t a) (export f) (import (sucheme core)) (begin (if)))", "bad if: expected (if test consequent) or (if test consequent alternative)");
        try expectLineFails(&interp, "(import (t a))", "unknown library: (t a)");
        try expectLineFails(&interp, "(define-library (t a) (export f) (import (only (sucheme core) define)) (begin (define (f) (g))))", "unbound identifier in library (t a): g");
        try expectLineFails(&interp, "(import (t a))", "unknown library: (t a)");
        // REPL の最上位には、何も束縛されない。
        try expectLineFails(&interp, "f", "unbound variable: f");
        try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
        // 失敗したライブラリのオブジェクトは、次の GC で回収される。
        interp.ctx.collectIdle();
        try std.testing.expectEqual(0, interp.ctx.heap.countOf(value.Library));
        try std.testing.expectEqual(0, interp.ctx.heap.countOf(value.Export));
        // 同じ名前で、正しい定義が通る。
        try expectLinePrints(&interp, "(define-library (t a) (export f) (import (sucheme core)) (begin (define (f) 1)))", "");
        try expectLinePrints(&interp, "(import (t a)) (f)", "1\n");
        try std.testing.expectEqual(1, interp.ctx.libraries.list.items.len);
        // 定義し直すことはできない。
        try expectLineFails(&interp, "(define-library (t a) (export) (import (sucheme core)))", "bad define-library: the library (t a) is already defined");
        try expectLinePrints(&interp, "(f)", "1\n");
    }
}

test "a closure that a failed library handed to a live library keeps reaching its cells" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        // 生きているライブラリ (t a) が、ほかのライブラリのクロージャを状態に残せる。
        try expectLinePrints(&interp, "(define-library (t a) (export register! run-all) (import (sucheme core)) (begin (define handlers '()) (define (register! f) (set! handlers (cons f handlers))) (define (run-all) (if (null? handlers) 'none ((car handlers))))))", "");
        // (t b) は、自分のセル x を指すクロージャを (t a) に渡してから失敗する。
        try expectLineFails(&interp, "(define-library (t b) (export) (import (sucheme core) (t a)) (begin (define x (list 42)) (register! (lambda () (car x))) (car 5)))", "wrong type of argument to car 5");
        try expectLinePrints(&interp, "(import (t a))", "");
        // Why: x のセルを指すのは、失敗した (t b) の表と、(t a) が持つクロージャのコードである。
        // どちらかがセルを持ち続けなければ、回収されて、次の行が解放済みの値を読む(スライス
        // 3o-3 から、コードは GC ヒープにあり、クロージャのコードからセルが辿られる)。
        interp.ctx.collectIdle();
        interp.ctx.collectIdle();
        try expectLinePrints(&interp, "(run-all)", "42\n");
    }
}

test "the libraries, their exports and the macros they define survive the collections between lines, and a closure the library kept still reaches its cells" {
    for ([_]bool{ false, true }) |stress| {
        for ([_]usize{ 4096, 0 }) |capacity| {
            var interp: Interpreter = undefined;
            try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress, .work_capacity = capacity });
            defer interp.deinit();
            try expectLinePrints(&interp, "(define-library (t a) (export bump! get twice) (import (sucheme core)) (begin (define n (list 0)) (define (bump!) (set! n (list (+ (car n) 1)))) (define (get) (car n)) (define-syntax twice (syntax-rules () ((_ e) (begin e e))))))", "");
            try expectLinePrints(&interp, "(import (t a))", "");
            interp.ctx.collectIdle();
            try expectLinePrints(&interp, "(bump!) (twice (bump!)) (get)", "3\n");
            interp.ctx.collectIdle();
            try expectLinePrints(&interp, "(bump!) (get)", "4\n");
            // ライブラリと、書き出し(名前、意味、次)と、本体の環境が残っている。
            try std.testing.expectEqual(1, interp.ctx.heap.countOf(value.Library));
            try std.testing.expectEqual(3, interp.ctx.heap.countOf(value.Export));
            try std.testing.expectEqual(1, interp.ctx.libraries.list.items.len);
        }
    }
}

test "a library that imports another loads from the registry, and a library under a small heap limit ends with the heap's error" {
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 256 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    try expectLinePrints(&interp, "(define-library (t a) (export f) (import (sucheme core)) (begin (define (f) 1)))", "");
    try expectLinePrints(&interp, "(define-library (t b) (export g) (import (sucheme core) (t a)) (begin (define (g) (+ (f) 1))))", "");
    try expectLinePrints(&interp, "(import (t b)) (g)", "2\n");
    // 本体が上限まで確保し続けると、その行だけが終わり、ライブラリは登録されない。
    try expectLineFails(&interp, "(define-library (t c) (export) (import (sucheme core)) (begin (define (grow acc) (grow (cons 1 acc))) (grow '())))", "heap limit exceeded");
    try expectLineFails(&interp, "(import (t c))", "unknown library: (t c)");
    try expectLinePrints(&interp, "(g)", "2\n");
}

/// Starts `interp` on the files beneath `tree`, the way the tests of the libraries
/// that are files do.
fn initOnTree(interp: *Interpreter, tree: *resolve.Tree, stress: bool) !void {
    try interp.initCoreWithFiles(std.testing.allocator, .{ .stress = stress }, .{ .io = std.testing.io, .roots = &tree.roots });
}

test "a library that is not defined is read from the file of its name beneath a root" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("foo/bar.sld", "(define-library (foo bar) (export f) (import (sucheme core)) (begin (define (f) 1)))");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (foo bar)) (f)", "1\n");
        try std.testing.expectEqual(1, interp.ctx.libraries.list.items.len);
    }
}

/// Writes the file of the library `name` beneath `tree`: a `define-library` form
/// that exports `export`, imports `(sucheme core)` and what `imports` lists, and
/// has `body`.
fn writeLibrary(tree: *resolve.Tree, comptime path: []const u8, comptime library_name: []const u8, comptime imports: []const u8, comptime body: []const u8) !void {
    try tree.write(path, "(define-library " ++ library_name ++ " (export) (import (sucheme core) " ++ imports ++ ") (begin " ++ body ++ "))");
}

test "a library whose file imports other libraries loads them in order, each once" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        // (t a) -> (t b) と (t c)、(t b) -> (t c)。(t c) は2経路から届く。
        try tree.write("t/c.sld", "(define-library (t c) (export count-c) (import (sucheme core)) (begin (define n 0) (set! n (+ n 1)) (define (count-c) n)))");
        try tree.write("t/b.sld", "(define-library (t b) (export (rename b-up up)) (import (sucheme core) (t c)) (begin (define (b-up) (+ 10 (count-c)))))");
        try tree.write("t/a.sld", "(define-library (t a) (export a-up) (import (sucheme core) (t b) (t c)) (begin (define (a-up) (+ (up) (count-c)))))");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t a)) (a-up)", "12\n");
        try std.testing.expectEqual(3, interp.ctx.libraries.list.items.len);
        // 読み込んだライブラリは、登録表にある。ファイルが無くなっても、同じライブラリを使う。
        try tree.tmp.dir.deleteTree(std.testing.io, "t");
        try expectLinePrints(&interp, "(import (t b)) (up)", "11\n");
        // 本体は1回しか走らない。
        try expectLinePrints(&interp, "(import (t c)) (count-c)", "1\n");
        try std.testing.expectEqual(3, interp.ctx.libraries.list.items.len);
    }
}

test "a library defined at the REPL is not looked for in a file" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/a.sld", "(define-library (t a) (export f) (import (sucheme core)) (begin (define (f) 'file)))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(define-library (t a) (export f) (import (sucheme core)) (begin (define (f) 'repl)))", "");
    try expectLinePrints(&interp, "(import (t a)) (f)", "repl\n");
}

test "a file that defines another library than the one asked for is refused, the case of a letter too" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/a.sld", "(define-library (t b) (export) (import (sucheme core)))");
    try tree.write("t/c.sld", "(define-library (t C) (export) (import (sucheme core)))");
    try tree.write("t/d.sld", "(define-library (t d))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(import (t a))", "bad import: the file of the library (t a) defines the library (t b)");
    try expectLineFails(&interp, "(import (t c))", "bad import: the file of the library (t c) defines the library (t C)");
    // 照合に失敗したファイルは、何も登録しない。
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
    // 名前が合えば、ほかの宣言が無くてもよい。
    try expectLinePrints(&interp, "(import (t d))", "");
}

test "a file that is not exactly one define-library form is refused, and says why" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/empty.sld", "  ; nothing\n");
    try tree.write("t/plain.sld", "(define x 1)");
    try tree.write("t/two.sld", "(define-library (t two)) (define-library (t three))");
    try tree.write("t/open.sld", "(define-library (t open)");
    try tree.write("t/bad.sld", "(define-library (t bad) #z)");
    try tree.write("t/utf.sld", "(define-library (t utf)) \xff");
    try tree.write("t/dir.sld/inner", "x");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(import (t empty))", "cannot load the library (t empty): its file is empty");
    try expectLineFails(&interp, "(import (t plain))", "cannot load the library (t plain): its file must hold one (define-library ...) form");
    try expectLineFails(&interp, "(import (t two))", "cannot load the library (t two): its file holds more than one form");
    try expectLineFails(&interp, "(import (t open))", "cannot load the library (t open): unexpected end of input");
    try expectLineFails(&interp, "(import (t bad))", "cannot load the library (t bad): unreadable token");
    try expectLineFails(&interp, "(import (t utf))", "cannot load the library (t utf): its file is not valid UTF-8");
    // ディレクトリは、ファイルではないので、見つからない。
    try expectLineFails(&interp, "(import (t dir))", "unknown library: (t dir)");
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
}

test "an include at the REPL reads the file beneath the working directory, in order" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("a.scm", "(define x 1)");
        try tree.write("b.scm", "(define y (+ x 10)) (define (twice n) (* n 2))");
        try tree.write("sub/c.scm", "(define z (twice y))");
        try tree.write("empty.scm", "; nothing\n");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(include \"a.scm\")", "");
        try expectLinePrints(&interp, "x", "1\n");
        // 複数のファイルは、書いた順に読まれ、後のものは前のものの定義を使える。
        try expectLinePrints(&interp, "(include \"b.scm\" \"sub/c.scm\") z", "22\n");
        // データの無いファイルは、何もしない。
        try expectLinePrints(&interp, "(include \"empty.scm\")", "");
        try expectLinePrints(&interp, "(begin (include \"a.scm\") x)", "1\n");
        // 式の位置でも、ファイルの式の値が、その位置の値になる。
        try tree.write("e.scm", "(+ n 1)");
        try expectLinePrints(&interp, "((lambda (n) (include \"e.scm\")) 5)", "6\n");
        // 読み込みの失敗は、その行を打ち切るだけで、次の行は読める。
        try expectLineFails(&interp, "(include \"missing.scm\")", "bad include: missing.scm: no such file");
        try expectLinePrints(&interp, "x", "1\n");
    }
}

test "a macro the included file defines is used by the forms after it" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("m.scm", "(define-syntax twice (syntax-rules () ((_ e) (* 2 e)))) (define v (twice 21))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(include \"m.scm\") v", "42\n");
    try expectLinePrints(&interp, "(twice 4)", "8\n");
}

test "a file name of an include is relative to the file that includes it, in a library too" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("p/q/lib.sld", "(define-library (p q lib) (export f g h) (import (sucheme core)) " ++
            "(include \"helper.scm\") (begin (include \"../up.scm\") (define (h) (+ (f) (g)))))");
        try tree.write("p/q/helper.scm", "(define (f) 1)");
        try tree.write("p/up.scm", "(define (g) 20)");
        // 同じ名前のファイルが作業ディレクトリにあっても、ライブラリのファイルのディレクトリが先である。
        try tree.write("helper.scm", "(define (f) 1000)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (p q lib)) (h)", "21\n");
        // ライブラリの外では、作業ディレクトリが基準に戻る。
        try expectLinePrints(&interp, "(include \"helper.scm\") (f)", "1000\n");
    }
}

test "include-library-declarations reads the declarations of a library from files" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/lib.sld", "(define-library (t lib) (include-library-declarations \"decls.scm\" \"more.scm\") (begin (define (g) (+ 1 (f)))))");
        try tree.write("t/decls.scm", "(export f g) (import (sucheme core))");
        // 宣言のファイルの中の `include` は、そのファイルのディレクトリが基準になる。
        try tree.write("t/more.scm", "(begin (define (f) (offset)))  (include \"sub/off.scm\")");
        try tree.write("t/sub/off.scm", "(define (offset) 41)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t lib)) (g)", "42\n");
    }
}

test "a name that only a pending export of an included declaration file holds survives the body of the library" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/lib.sld", "(define-library (t lib) (include-library-declarations \"decls.scm\") (begin (define (f) 1)) (include \"body.scm\"))");
        // 外部名 `exported-name` は、この宣言のファイルのデータと、保留の一覧にしか無い。
        try tree.write("t/decls.scm", "(export (rename f exported-name)) (import (sucheme core))");
        // 本体のファイルが、新しい名前を作る。名前が回収されていれば、その ID を使う。
        try tree.write("t/body.scm", "(define y1 1) (define y2 2) (define y3 3) (define y4 4)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t lib)) (exported-name)", "1\n");
    }
}

test "a pending export name survives a library that the declarations load on the way" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        // 宣言の途中で、別のライブラリをファイルから読み込む。その定義が終わっても、外側の
        // ライブラリの保留の名前は残っていなければならない。
        try tree.write("t/lib.sld", "(define-library (t lib) (include-library-declarations \"decls.scm\") (import (t other)) (begin (define (f) (g))) (include \"body.scm\"))");
        try tree.write("t/decls.scm", "(export (rename f exported-name)) (import (sucheme core))");
        try tree.write("t/other.sld", "(define-library (t other) (export g) (import (sucheme core)) (begin (define (g) 1)))");
        try tree.write("t/body.scm", "(define y1 1) (define y2 2) (define y3 3) (define y4 4)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t lib)) (exported-name)", "1\n");
        // 定義が終われば、保留の名前は残らない。
        try std.testing.expectEqual(0, interp.ctx.libraries.pending_names.items.len);
    }
}

test "the internal name of an export that nothing defines is still the name when the body ends" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/lib.sld", "(define-library (t lib) (include-library-declarations \"decls.scm\") (begin (define (f) 1)) (include \"body.scm\"))");
        try tree.write("t/decls.scm", "(export f (rename undefined-internal other-external)) (import (sucheme core))");
        try tree.write("t/body.scm", "(define y1 1) (define y2 2) (define y3 3) (define y4 4)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLineFails(&interp, "(import (t lib))", "unbound identifier in library (t lib): undefined-internal");
        // 失敗した定義も、保留の名前を残さない。
        try std.testing.expectEqual(0, interp.ctx.libraries.pending_names.items.len);
    }
}

/// Collects, and then makes names that nothing refers to, so that the ids the
/// collection freed are taken by other names.
/// Why: 回収した ID は次に作る名前が使う。印の漏れで ID を誤って回収しても、別の名前が作られ
/// なければ、元の名前が残って見えるので、漏れが検出されない。
fn churnSymbols(interp: *Interpreter) !void {
    interp.ctx.collectIdle();
    var buf: [24]u8 = undefined;
    for (0..64) |i| _ = try interp.ctx.heap.intern(std.fmt.bufPrint(&buf, "churn-{d}", .{i}) catch unreachable);
}

test "the symbols a program holds survive the collections, whatever holds them" {
    for ([_]bool{ false, true }) |stress| {
        for ([_]usize{ 4096, 0 }) |capacity| {
            var interp: Interpreter = undefined;
            try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress, .work_capacity = capacity });
            defer interp.deinit();
            // 名前を持つものが、それぞれ1つずつ、別の名前を持つ。
            //   foo: 大域変数のセルの名前。
            //   m: マクロの束縛のキー。マクロ自身は名前を持たない。
            //   abc: コードの定数のシンボル。
            //   b: 局所変数を読む節点の名前。未初期化のメッセージが使う。
            //   point: レコード型の名前。
            try expectLinePrints(&interp, "(define foo 1) (define-syntax m (syntax-rules () ((_) 42))) (define (f) 'abc) (define (h) (define a b) (define b 1) a) (define t (%make-record-type 'point 2))", "");
            try churnSymbols(&interp);
            try expectLinePrints(&interp, "foo (m) (f) t", "1\n42\nabc\n#<record-type point>\n");
            try expectLineFails(&interp, "(h)", "variable used before its definition: b");
            try churnSymbols(&interp);
            try churnSymbols(&interp);
            // 起動時に登録した名前は、`Core` の表のキーでしかない。使われる前でも回収されない。
            try expectLinePrints(&interp, "(vector-ref (vector 5 6) 1)", "6\n");
            try expectLinePrints(&interp, "foo (m) (f) t", "1\n42\nabc\n#<record-type point>\n");
            try expectLineFails(&interp, "(h)", "variable used before its definition: b");
            // 名前はどれも、元の ID のまま引ける。
            for ([_][]const u8{ "foo", "m", "abc", "b", "point", "vector-ref" }) |spelling| {
                const id = interp.ctx.heap.symbols.lookup(spelling) orelse return error.TestUnexpectedResult;
                try std.testing.expectEqualStrings(spelling, interp.ctx.heap.symbols.nameOf(id));
            }
        }
    }
}

test "a library whose definition fails gives back everything its table took" {
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{});
    defer interp.deinit();
    // 参照してからインポートした `car` は、値の無いまま置き換えたセルとして表が持ち、本体の
    // 終わりに未束縛として報告される。その失敗で、表は束縛も2つのリストも返す。
    try expectLineFails(&interp, "(define-library (t a) (export f) (import (only (sucheme core) define)) (begin (define (f) (car 1))) (import (only (sucheme core) car)))", "unbound identifier in library (t a): car");
    const tables = interp.ctx.libraries.tables.items;
    const table = tables[tables.len - 1];
    try std.testing.expectEqual(0, table.bindings.count());
    try std.testing.expectEqual(0, table.bindings.capacity());
    try std.testing.expectEqual(0, table.displaced_unbound.capacity);
    try std.testing.expectEqual(0, table.replaced.capacity);
}

test "a variable that a define-syntax replaced is still there for the code made before" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        try expectLinePrints(&interp, "(define (g) (cons 'old-g 1)) (define (h) (g))", "");
        // `g` の表の束縛はマクロになる。前に展開した `h` のコードは、元のセルを指し続ける
        // (R7RS 5.4)。セルを持つのは、そのコードだけである。
        try expectLinePrints(&interp, "(define-syntax g (syntax-rules () ((_) 'macro)))", "");
        try churnSymbols(&interp);
        try expectLinePrints(&interp, "(h) (g)", "(old-g . 1)\nmacro\n");
    }
}

test "a circular constant of the code is marked once, survives the collections, and goes with the code" {
    for ([_]bool{ false, true }) |stress| {
        for ([_]usize{ 4096, 1, 0 }) |capacity| {
            var interp: Interpreter = undefined;
            try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress, .work_capacity = capacity });
            defer interp.deinit();
            // 定数の循環するリスト(R7RS 2.4)は、コードの節点だけが持つ。マークは印で循環を止める。
            try expectLinePrints(&interp, "(define (f) '#0=(1 circular-only . #0#))", "");
            try churnSymbols(&interp);
            try expectLinePrints(&interp, "(car (cdr (cdr (cdr (f))))) (eq? (f) (cdr (cdr (f))))", "circular-only\n#t\n");
            // 手続きを置き換えると、循環するリストを持つものは無くなり、名前ごと回収される。
            try expectLinePrints(&interp, "(set! f #f)", "");
            interp.ctx.collectIdle();
            try std.testing.expect(interp.ctx.heap.symbols.lookup("circular-only") == null);
        }
    }
}

test "a symbol made from a string stays the symbol of its name at every work list capacity" {
    for ([_]bool{ false, true }) |stress| {
        for ([_]usize{ 4096, 1, 0 }) |capacity| {
            var interp: Interpreter = undefined;
            try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress, .work_capacity = capacity });
            defer interp.deinit();
            try expectLinePrints(&interp, "(eq? 'abc (string->symbol \"abc\"))", "#t\n");
            // 名前から作ったシンボルだけが持つ名前は、値が持つ間は残る。
            try expectLinePrints(&interp, "(define z (string->symbol \"only-by-string\")) (define v (vector z))", "");
            try churnSymbols(&interp);
            try churnSymbols(&interp);
            try expectLinePrints(&interp, "(eq? 'abc (string->symbol \"abc\")) (symbol->string z) (eq? z (vector-ref v 0))", "#t\n\"only-by-string\"\n#t\n");
            try expectLinePrints(&interp, "(eq? z (string->symbol \"only-by-string\")) (eq? z 'only-by-string)", "#t\n#t\n");
            // 値を手放すと、名前を持つのは、走り終えた行のコードの定数 `'only-by-string` だけになる。
            // コードは GC ヒープにあり、届くものが無いので、名前ごと回収される(ADR-0040)。
            try expectLinePrints(&interp, "(set! z #f) (set! v #f)", "");
            interp.ctx.collectIdle();
            try std.testing.expect(interp.ctx.heap.symbols.lookup("only-by-string") == null);
        }
    }
}

test "a symbol that is not held is reclaimed, with the memory its name took" {
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{});
    defer interp.deinit();
    const before = interp.ctx.heap.held();
    try expectLinePrints(&interp, "(quote some-name-nothing-keeps)", "some-name-nothing-keeps\n");
    try std.testing.expect(interp.ctx.heap.held() > before);
    // 定数を持つのは、その行のコードだけである。行が終わればコードに届くものは無く、
    // 定数の名前も回収される(ADR-0040)。
    interp.ctx.collectIdle();
    try std.testing.expect(interp.ctx.heap.symbols.lookup("some-name-nothing-keeps") == null);
    // 読まれただけで、何にも使われない名前は、回収される。展開に失敗した形式の名前が、その例である。
    try expectLineFails(&interp, "(if read-only-name)", "bad if: expected (if test consequent) or (if test consequent alternative)");
    try std.testing.expect(interp.ctx.heap.symbols.lookup("read-only-name") != null);
    interp.ctx.collectIdle();
    try std.testing.expect(interp.ctx.heap.symbols.lookup("read-only-name") == null);
}

test "a file that includes itself, or is included by a file it includes, is refused" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("self.scm", "(include \"self.scm\")");
    try tree.write("a.scm", "(define a 1) (include \"b.scm\")");
    try tree.write("b.scm", "(define b 2) (include \"./a.scm\")");
    try tree.write("t/lib.sld", "(define-library (t lib) (export) (import (sucheme core)) (include \"lib.sld\"))");
    try tree.write("t/via.sld", "(define-library (t via) (export) (import (sucheme core)) (begin (include \"loop.scm\")))");
    try tree.write("t/loop.scm", "(include \"../t/via.sld\")");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // 含んだファイルの中の誤りは、REPL の行でも、そのファイルの中の位置を前置する。
    try expectLineFailsInTree(&interp, &tree, "(include \"self.scm\")", "self.scm:1:1", "bad include: self.scm includes itself, directly or through other files");
    try expectLineFailsInTree(&interp, &tree, "(include \"a.scm\")", "b.scm:1:14", "bad include: ./a.scm includes itself, directly or through other files");
    // ライブラリのファイル自身を含むことも、同じ鎖である。
    try expectLineFails(&interp, "(import (t lib))", "bad include: lib.sld includes itself, directly or through other files");
    try expectLineFailsInTree(&interp, &tree, "(import (t via))", "t/loop.scm:1:1", "bad include: ../t/via.sld includes itself, directly or through other files");
    // 失敗のあとは、読んでいる最中のファイルが空に戻り、同じ名前をもう一度含める。
    try std.testing.expectEqual(0, interp.ctx.sources.items.len);
    try tree.write("self.scm", "(define fixed 1)");
    try expectLinePrints(&interp, "(include \"self.scm\") fixed", "1\n");
}

test "the same file may be included twice, one after the other, but a chain of files is bounded" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("once.scm", "(define n (if (eq? 'n 'n) 1 2))");
    // 長さ 64 の鎖(最初のファイルを入れて 64 個)は読めて、もう 1 つ長いと実装制限になる。
    const max = source_limit();
    var name_buf: [32]u8 = undefined;
    for (0..max + 1) |i| {
        const file_name = try std.fmt.bufPrint(&name_buf, "c{d}.scm", .{i});
        var body_buf: [64]u8 = undefined;
        const body = if (i < max)
            try std.fmt.bufPrint(&body_buf, "(include \"c{d}.scm\")", .{i + 1})
        else
            "(define end 1)";
        try tree.write(file_name, body);
    }
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(include \"once.scm\" \"once.scm\") n", "1\n");
    var expected: [128]u8 = undefined;
    var where: [32]u8 = undefined;
    try expectLineFailsInTree(&interp, &tree, "(include \"c0.scm\")", try std.fmt.bufPrint(&where, "c{d}.scm:1:1", .{max - 1}), try std.fmt.bufPrint(&expected, "implementation restriction: files include one another more than {d} deep, at c{d}.scm", .{ max, max }));
    // 1つ短い鎖は読める。
    try tree.write(try std.fmt.bufPrint(&name_buf, "c{d}.scm", .{max - 1}), "(define end 1)");
    try expectLinePrints(&interp, "(include \"c0.scm\") end", "1\n");
}

fn source_limit() usize {
    return @import("syntax/source.zig").max_open_files;
}

test "a macro the first of two included files defines is used by the second, in the order they are named" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("m.scm", "(define-syntax twice (syntax-rules () ((_ e) (* 2 e))))");
    try tree.write("use.scm", "(define v (twice 21))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(include \"m.scm\" \"use.scm\") v", "42\n");
    // 逆の順に書くと、マクロはまだ定義されていない(別のインタプリタで確かめる。マクロは残る)。
    var reversed: Interpreter = undefined;
    try initOnTree(&reversed, &tree, false);
    defer reversed.deinit();
    try expectLineFails(&reversed, "(include \"use.scm\" \"m.scm\") v", "unbound variable: twice");
}

test "a macro that expands to an include reads the file, and the include is the special form it was written as" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("a.scm", "(define x 7)");
    try tree.write("e.scm", "(+ 1 2)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(define-syntax inc (syntax-rules () ((_ f) (include f))))", "");
    try expectLinePrints(&interp, "(inc \"a.scm\") x", "7\n");
    // 利用者が `include` を別の束縛で隠しても、マクロが導入した `include` は特殊形式のままである。
    try expectLinePrints(&interp, "(define (use include) (inc \"e.scm\") include) (use 3)", "3\n");
}

test "the search goes through the roots in order, and an include is read beneath the root that has the library" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        // 第2のルートだけが、ライブラリを持つ。同じ名前の `h.scm` が、第1のルートにもある。
        try tree.write("one/lib/h.scm", "(define (h) 'from-the-first-root)");
        try tree.write("two/lib/x.sld", "(define-library (lib x) (export g) (import (sucheme core)) " ++
            "(include \"h.scm\") (begin (define (g) (h))))");
        // 読んだファイルの中の `include` も、そのファイルのあるルートを基準にする。
        try tree.write("one/lib/h2.scm", "(define (h2) 'from-the-first-root)");
        try tree.write("two/lib/h.scm", "(include \"h2.scm\") (define (h) (h2))");
        try tree.write("two/lib/h2.scm", "(define (h2) 'from-the-second-root)");
        const roots = [_][]const u8{ try tree.at(arena.allocator(), "one"), try tree.at(arena.allocator(), "two") };
        var interp: Interpreter = undefined;
        try interp.initCoreWithFiles(std.testing.allocator, .{ .stress = stress }, .{ .io = std.testing.io, .roots = &roots });
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (lib x)) (g)", "from-the-second-root\n");
        // REPL の `include` は、第1のルートを基準にする。
        try expectLinePrints(&interp, "(include \"lib/h.scm\") (h)", "from-the-first-root\n");
    }
}

test "the data of an include are held to the limit of the heap, from the first file on" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    // 100 KB の式の並びは、約 50000 個の節点になる。
    const ones = try std.testing.allocator.alloc(u8, 100 * 1024);
    defer std.testing.allocator.free(ones);
    for (ones, 0..) |*b, i| b.* = if (i % 2 == 0) '1' else ' ';
    try tree.write("ones.scm", ones);
    // Why: 標準環境の初期化が使うヒープは、束縛が増えるにつれて増える。固定の上限だと、束縛を足すたびに
    // 初期化が収まらなくなる(4g-1 で 512 KiB が足りなくなった)。上限は、既定の上限で初期化した
    // 直後の使用量に余裕を足して決める。余裕は、100 KB の式の並び(約 50000 個の節点)では超える大きさにする。
    const base_held = blk: {
        var baseline: Interpreter = undefined;
        try baseline.initWithFiles(std.testing.allocator, .{}, .{ .io = std.testing.io, .roots = &tree.roots });
        defer baseline.deinit();
        break :blk baseline.ctx.heap.held();
    };
    const margin = 128 * 1024;
    var small: Interpreter = undefined;
    try small.initWithFiles(std.testing.allocator, .{ .limit = base_held + margin }, .{ .io = std.testing.io, .roots = &tree.roots });
    defer small.deinit();
    // 小さい上限では、マクロの適用が無くても、ヒープの上限のエラーで終わり、次の行は読める。
    try expectLineFails(&small, "(include \"ones.scm\")", "heap limit exceeded");
    try expectLinePrints(&small, "(+ 1 2)", "3\n");
    // 既定の上限では、通る。名前を並べても、合計が上限を超えれば、同じエラーになる。
    var normal: Interpreter = undefined;
    try initOnTree(&normal, &tree, false);
    defer normal.deinit();
    try expectLinePrints(&normal, "(include \"ones.scm\") 5", "1\n5\n");
}

test "a file name of an include that leaves the root, is absolute, or cannot be a file is refused" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("sub/in.scm", "(define x 1)");
    try tree.write("outside.scm", "(define leaked 1)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // ルートは、作業ディレクトリに当たる木の根である。その外へは出られない。
    try expectLineFails(&interp, "(include \"../outside.scm\")", "bad include: ../outside.scm: the file name goes up out of the directory the files are searched in");
    try expectLineFails(&interp, "(include \"/etc/passwd\")", "bad include: /etc/passwd: the file name must not be an absolute path");
    try expectLineFails(&interp, "(include \"\")", "bad include: : the file name is empty");
    try expectLineFails(&interp, "(include \"sub/\")", "bad include: sub/: the file name names a directory, not a file");
    try expectLineFails(&interp, "(include \"sub\")", "bad include: sub: no such file");
    try expectLineFails(&interp, "(include \"a\\\\b.scm\")", "bad include: a\\b.scm: a component of the file name has a character that is not allowed");
    try expectLineFails(&interp, "(include \"con.scm\")", "bad include: con.scm: a component of the file name is the name of a device");
    // 内側から `..` で戻る名前は、ルートの中なら読める。
    try expectLinePrints(&interp, "(include \"sub/../outside.scm\") leaked", "1\n");
}

test "an include does not follow a link, and reads nothing where there is no file system" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("real/a.scm", "(define x 1)");
    try tree.link("real", "alias", true);
    try tree.link("real/a.scm", "linked.scm", false);
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(include \"alias/a.scm\")", "bad include: alias/a.scm: the file, or a directory on the way to it, is a link");
    try expectLineFails(&interp, "(include \"linked.scm\")", "bad include: linked.scm: the file, or a directory on the way to it, is a link");
    var bare: Interpreter = undefined;
    try bare.init(std.testing.allocator);
    defer bare.deinit();
    try expectLineFails(&bare, "(include \"real/a.scm\")", "bad include: this interpreter has no files to read: real/a.scm");
}

test "an included file that is not valid text or does not read is refused with the name of the include" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("bad.scm", "(define x \xff)");
    try tree.write("open.scm", "(define x");
    try tree.write("hash.scm", "(define x #z)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(include \"bad.scm\")", "cannot include bad.scm: its file is not valid UTF-8");
    try expectLineFails(&interp, "(include \"open.scm\")", "cannot include open.scm: unexpected end of input");
    try expectLineFails(&interp, "(include \"hash.scm\")", "cannot include hash.scm: unreadable token");
    // 失敗した読み込みは、何も定義しない。
    try expectLineFails(&interp, "x", "unbound variable: x");
}

test "a cond-expand declaration of a library is chosen by the same requirements, and nests" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithFiles(std.testing.allocator, .{ .stress = stress }, null);
        defer interp.deinit();
        try expectLinePrints(&interp, "(define-library (t a) (export x y z) (import (sucheme core)) " ++
            "(cond-expand ((and r7rs (not no-such-feature)) (begin (define x 1)) " ++
            "(cond-expand (sucheme (begin (define y 5))) (else (begin (define y 6))))) " ++
            "(else (begin (define x 2) (define y 3)))) " ++
            "(cond-expand (no-such-feature (begin (define z 'no))) (else (begin (define z 'yes)))))", "");
        try expectLinePrints(&interp, "(import (t a)) (list x y z)", "(1 5 yes)\n");
        // どの節も当てはまらず `else` も無い宣言は、何も足さない。
        try expectLinePrints(&interp, "(define-library (t b) (export) (import (sucheme core)) (cond-expand (no-such-feature (begin (define q 1)))))", "");
        try expectLinePrints(&interp, "(import (t b))", "");
    }
}

test "a cond-expand that is malformed is refused, whichever part of the requirement would have decided" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    const clause = "bad cond-expand: a clause is (<feature requirement> <body> ...) or (else <body> ...)";
    const requirement = "bad cond-expand: a feature requirement is an identifier or a list that starts with library, and, or or not";
    try expectLineFails(&interp, "(cond-expand r7rs)", clause);
    try expectLineFails(&interp, "(cond-expand ())", clause);
    try expectLineFails(&interp, "(cond-expand (else 1) (r7rs 2))", "bad cond-expand: the else clause must be the last");
    try expectLineFails(&interp, "(cond-expand (5 1))", requirement);
    try expectLineFails(&interp, "(cond-expand ((frob a) 1))", requirement);
    try expectLineFails(&interp, "(cond-expand (() 1))", requirement);
    try expectLineFails(&interp, "(cond-expand ((not) 1))", "bad cond-expand: expected (not <feature requirement>)");
    try expectLineFails(&interp, "(cond-expand ((not a b) 1))", "bad cond-expand: expected (not <feature requirement>)");
    try expectLineFails(&interp, "(cond-expand ((library) 1))", "bad cond-expand: expected (library <library name>)");
    try expectLineFails(&interp, "(cond-expand ((library (a) (b)) 1))", "bad cond-expand: expected (library <library name>)");
    try expectLineFails(&interp, "(cond-expand ((library 5) 1))", "bad library name: a name is a non-empty list of identifiers and non-negative integers");
    try expectLineFails(&interp, "(cond-expand ((and r7rs . x) 1))", "bad cond-expand: a feature requirement must be a proper list");
    // 部分の要求は、短絡せずにすべて調べる。前の部分が決めていても、後ろの誤りは見逃さない。
    try expectLineFails(&interp, "(cond-expand ((or r7rs (frob)) 1))", requirement);
    try expectLineFails(&interp, "(cond-expand ((and no-such-feature (frob)) 1))", requirement);
    // 当てはまる節の本体が、その位置で誤りなら、その誤りが出る。
    try expectLineFails(&interp, "(cond-expand (r7rs (frob)))", "unbound variable: frob");
    // 要求は、当てはまる節より後ろの節まで調べない。
    try expectLinePrints(&interp, "(cond-expand (r7rs 1) ((frob) 2))", "1\n");
    // 当てはまる節の本体が不正なリストなら、式の位置でも最上位でも宣言でも誤りである。
    const improper = "bad syntax: a form must be a proper list";
    try expectLineFails(&interp, "(cond-expand (r7rs 1 . 2))", improper);
    try expectLineFails(&interp, "(cond-expand (no-such-feature 1) (else 1 . 2))", improper);
    try expectLineFails(&interp, "(define-library (t improper) (export) (import (sucheme core)) (cond-expand (r7rs (export) . x)))", "bad cond-expand: expected a proper list");
}

test "the nesting of a feature requirement is bounded, and a chain at the bound is read" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    const max = @import("syntax/cond_expand.zig").max_depth;
    var buffer: [1024]u8 = undefined;
    for ([_]usize{ max, max + 1 }) |depth| {
        var w: std.Io.Writer = .fixed(&buffer);
        try w.writeAll("(cond-expand (");
        for (0..depth) |_| try w.writeAll("(not ");
        try w.writeAll("r7rs");
        for (0..depth) |_| try w.writeAll(")");
        try w.writeAll(" 'yes) (else 'no))");
        if (depth <= max) {
            // `not` を偶数回で、元の真偽に戻る。
            try expectLinePrints(&interp, w.buffered(), if (depth % 2 == 0) "yes\n" else "no\n");
        } else {
            var expected: [128]u8 = undefined;
            try expectLineFails(&interp, w.buffered(), try std.fmt.bufPrint(&expected, "implementation restriction: feature requirements are nested more than {d} deep", .{max}));
        }
    }
}

test "a library is available to a requirement when its file can be opened, and the file is not read" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    // 読み込めば、本体が誤りになる。要求が読み込むなら、先頭の行が誤りで終わる。
    try tree.write("foo/bar.sld", "(define-library (foo bar) (export) (import (sucheme core)) (begin (car 5)))");
    try tree.write("foo/dir.sld/inner", "x");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(cond-expand ((library (foo bar)) 'yes) (else 'no))", "yes\n");
    try expectLinePrints(&interp, "(cond-expand ((library (foo baz)) 'yes) (else 'no))", "no\n");
    try expectLinePrints(&interp, "(cond-expand ((library (foo dir)) 'yes) (else 'no))", "no\n");
    // 名前がファイルの名前にならなければ、偽である。誤りにはしない。
    try expectLinePrints(&interp, "(cond-expand ((library (con)) 'yes) (else 'no))", "no\n");
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
    // 読み込みは、インポートがする。
    // 本体の呼び出し `(car 5)` の位置は、ライブラリのファイルの中である(ADR-0054)。
    try expectLineFailsInTree(&interp, &tree, "(import (foo bar))", "foo/bar.sld:1:67", "wrong type of argument to car 5");
}

test "asking whether a library is available does not leave its file open" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("foo/bar.sld", "(define-library (foo bar) (export) (import (sucheme core)))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // 開いたままにすると、記述子が尽きて開けなくなり、要求は偽になる。上限を低くして、繰り返す。
    const original = try std.posix.getrlimit(.NOFILE);
    try std.posix.setrlimit(.NOFILE, .{ .cur = @min(64, original.max), .max = original.max });
    defer std.posix.setrlimit(.NOFILE, original) catch {};
    for (0..300) |_| try expectLinePrints(&interp, "(cond-expand ((library (foo bar)) 'yes) (else 'no))", "yes\n");
}

test "a macro can expand to a cond-expand, and the names inside it are read as they were written" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    try expectLinePrints(&interp, "(define-syntax pick (syntax-rules () ((_ a b) (cond-expand ((and r7rs (not no-such-feature)) a) (else b)))))", "");
    try expectLinePrints(&interp, "(pick 1 2)", "1\n");
    // 利用者が、`and` や `else` と同じ綴りの変数を持っていても、要求の綴りには関係しない。
    try expectLinePrints(&interp, "((lambda (and else r7rs) (pick 1 2)) 7 8 9)", "1\n");
    // 特殊形式の名前は予約語ではない。
    try expectLinePrints(&interp, "((lambda (cond-expand) cond-expand) 5)", "5\n");
}

test "include-ci reads the file with identifiers and character names folded, and an include does not" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("b.scm", "(DEFINE (F X) X)");
        try tree.write("lits.scm", "(Define c1 #\\A) (DEFINE C2 #\\NEWLINE) (define s \"MiXed\") (define C3 #\\X41)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        // 最初の失敗するテスト。
        try expectLinePrints(&interp, "(include-ci \"b.scm\") (f 1)", "1\n");
        // 同じファイルを `include` で読むと、畳み込まれず、`DEFINE` は未束縛である。
        try expectLineFails(&interp, "(include \"b.scm\")", "unbound variable: DEFINE");
        // 文字リテラルと文字列は畳み込まない。文字名と16進の `x` は畳み込む。
        try expectLinePrints(&interp, "(include-ci \"lits.scm\") (list c1 c2 s c3)", "(#\\A #\\newline \"MiXed\" #\\A)\n");
        // 複数のファイルは、どれも畳み込んで読み、後のものは前のものの定義を使える。
        try tree.write("m1.scm", "(DEFINE M1 1)");
        try tree.write("m2.scm", "(DEFINE M2 (+ M1 1))");
        try expectLinePrints(&interp, "(include-ci \"m1.scm\" \"m2.scm\") m2", "2\n");
        // 式の位置でも、同じである。
        try tree.write("e.scm", "(IF #T 1 2)");
        try expectLineFails(&interp, "(include-ci \"e.scm\")", "cannot include-ci e.scm: unreadable token");
        try tree.write("e2.scm", "(IF #t (QUOTE Abc) 2)");
        try expectLinePrints(&interp, "((lambda (n) (include-ci \"e2.scm\")) 5)", "abc\n");
        // 畳み込みは、読むファイルだけに効く。
        try expectLinePrints(&interp, "(quote Abc)", "Abc\n");
    }
}

test "the file that an include-ci file includes is read as an include reads it, and an include-ci there folds" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("outer.scm", "(INCLUDE \"plain.scm\") (Include-CI \"folded.scm\")");
    try tree.write("plain.scm", "(define Plain-Name 'p)");
    try tree.write("folded.scm", "(DEFINE Folded-Name 'f)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // `outer.scm` の `INCLUDE` は畳み込まれて `include` になる。`plain.scm` は畳み込まずに読む。
    // 畳み込んだ読み手の `Include-CI` は `include-ci` で、`folded.scm` の名前は小文字になる。
    try expectLinePrints(&interp, "(include-ci \"outer.scm\") (list Plain-Name folded-name)", "(p f)\n");
    try expectLineFails(&interp, "plain-name", "unbound variable: plain-name");
    try expectLineFails(&interp, "Folded-Name", "unbound variable: Folded-Name");
}

test "an include-ci declaration of a library folds the file, and a library keeps its own names" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/ci.sld", "(define-library (t ci) (export f g) (import (sucheme core)) (include-ci \"ci-body.scm\") (begin (define (g) (f))))");
        try tree.write("t/ci-body.scm", "(DEFINE (F) 7)");
        try tree.write("t/decls.scm", "(EXPORT h) (Import (sucheme core)) (BEGIN (define (h) 3))");
        try tree.write("t/decl.sld", "(define-library (t decl) (include-library-declarations \"decls.scm\"))");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t ci)) (list (f) (g))", "(7 7)\n");
        // 名前が複数あっても、どのファイルも畳み込んで読む。
        try tree.write("t/ci2.sld", "(define-library (t ci2) (export u v) (import (sucheme core)) (include-ci \"u.scm\" \"v.scm\"))");
        try tree.write("t/u.scm", "(DEFINE (U) 1)");
        try tree.write("t/v.scm", "(DEFINE (V) (+ (U) 1))");
        try expectLinePrints(&interp, "(import (t ci2)) (v)", "2\n");
        // 宣言の綴りは畳み込まない。`include-library-declarations` は、畳み込む版を持たない。
        try expectLineFails(&interp, "(import (t decl))", "bad define-library: EXPORT is not a library declaration");
    }
}

test "include-ci refuses a file name and a file as include does, and says its own name" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("open.scm", "(define x");
    try tree.write("hash.scm", "(define x #z)");
    try tree.write("greek.scm", "(define \xce\xbb 1)");
    try tree.write("greek-ci.scm", "(DEFINE \xce\x9b 2)");
    try tree.write("self.scm", "(include-ci \"self.scm\")");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(include-ci)", "bad include-ci: expected (include-ci <file name> ...)");
    try expectLineFails(&interp, "(include-ci 1)", "bad include-ci: a file name must be a string");
    try expectLineFails(&interp, "(include-ci \"missing.scm\")", "bad include-ci: missing.scm: no such file");
    try expectLineFails(&interp, "(include-ci \"../x.scm\")", "bad include-ci: ../x.scm: the file name goes up out of the directory the files are searched in");
    try expectLineFails(&interp, "(include-ci \"open.scm\")", "cannot include-ci open.scm: unexpected end of input");
    try expectLineFails(&interp, "(include-ci \"hash.scm\")", "cannot include-ci hash.scm: unreadable token");
    try expectLineFailsInTree(&interp, &tree, "(include-ci \"self.scm\")", "self.scm:1:1", "bad include-ci: self.scm includes itself, directly or through other files");
    // ASCII でない文字の識別子は、どちらの読み手も読める(スライス 4u4)。畳み込む読み手は
    // 大文字のラムダ(U+039B)を小文字にするので、`greek-ci.scm` の定義は `λ` を束縛する。
    try expectLinePrints(&interp, "(include \"greek.scm\") \u{3BB}", "1\n");
    try expectLinePrints(&interp, "(include-ci \"greek-ci.scm\") \u{3BB}", "2\n");
    var bare: Interpreter = undefined;
    try bare.init(std.testing.allocator);
    defer bare.deinit();
    try expectLineFails(&bare, "(include-ci \"a.scm\")", "bad include-ci: this interpreter has no files to read: a.scm");
}

test "the clause of a cond-expand that applies may include a file, in an expression and in a library" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("native.scm", "(define where 'native)");
    try tree.write("other.scm", "(define where 'other)");
    try tree.write("t/lib.sld", "(define-library (t lib) (export w) (import (sucheme core)) " ++
        "(cond-expand (no-such-feature (include \"missing.scm\")) (else (include \"w.scm\"))))");
    try tree.write("t/w.scm", "(define w 'from-the-clause)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(cond-expand ((and r7rs (not wasm)) (include \"native.scm\")) (else (include \"other.scm\"))) where", "native\n");
    try expectLinePrints(&interp, "(import (t lib)) w", "from-the-clause\n");
}

test "the definitions of a file an include reads at the start of a body are definitions of the body" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("defs.scm", "(define a 1) (define b 2)");
        try tree.write("tail.scm", "(define c 3) (+ c 1)");
        try tree.write("more.scm", "(define d (+ a b))");
        try tree.write("empty.scm", "; nothing\n");
        try tree.write("ci.scm", "(DEFINE (F) 7)");
        try tree.write("late.scm", "(define e 5)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        // 最初の失敗するテスト。
        try expectLinePrints(&interp, "((lambda () (include \"defs.scm\") (+ a b)))", "3\n");
        // ファイルの定義のあとの式は、本体の式である。
        try expectLinePrints(&interp, "((lambda () (include \"tail.scm\")))", "4\n");
        // 複数のファイルは書いた順に読まれ、前の定義と後の定義が同じ本体に並ぶ。
        try expectLinePrints(&interp, "((lambda () (define z 0) (include \"defs.scm\" \"more.scm\") (list z d)))", "(0 3)\n");
        try expectLinePrints(&interp, "((lambda () (include \"empty.scm\") (define y 1) y))", "1\n");
        try expectLinePrints(&interp, "((lambda () (include-ci \"ci.scm\") (f)))", "7\n");
        // 本体の局所変数なので、最上位には現れない。
        try expectLineFails(&interp, "a", "unbound variable: a");
        // cond-expand の節の include も、本体の定義になる。
        try expectLinePrints(&interp, "((lambda () (cond-expand (r7rs (include \"defs.scm\"))) (+ a b)))", "3\n");
        // 式の後ろの定義は、ファイルから来ても誤りである。
        try expectLineFailsInTree(&interp, &tree, "((lambda () 0 (include \"late.scm\") e))", "late.scm:1:1", "bad define: a definition is only allowed at the top level or at the start of a body");
        try expectLineFailsInTree(&interp, &tree, "((lambda () (define a 0) (include \"defs.scm\") a))", "defs.scm:1:1", "bad define: a is already defined earlier in this body");
        // ファイルの中身が式だけでも、今までどおり値になる。
        try tree.write("e.scm", "(+ n 1)");
        try expectLinePrints(&interp, "((lambda (n) (include \"e.scm\")) 5)", "6\n");
        try expectLinePrints(&interp, "(let-syntax () (include \"defs.scm\") (+ a b))", "3\n");
    }
}

test "a file an include reads at the start of a body is the base of the names its forms include, then and later" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        // 本体を走査するあいだに読むファイル(`inner.scm`)と、走査のあとで定義の値を展開する
        // ときに読むファイル(`val.scm`)の両方が、`sub/` を基準にする。
        try tree.write("sub/outer.scm", "(include \"inner.scm\") (define (g) (include \"val.scm\")) (define c (+ i 1))");
        try tree.write("sub/inner.scm", "(define i 1)");
        try tree.write("sub/val.scm", "42");
        try tree.write("val.scm", "'top");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "((lambda () (include \"sub/outer.scm\") (list c (g))))", "(2 42)\n");
        // ファイルのあとの形式は、含んだ側の基準に戻る。
        try expectLinePrints(&interp, "((lambda () (include \"sub/outer.scm\") (define (h) (include \"val.scm\")) (list (g) (h))))", "(42 top)\n");
        // 定義の並びがファイルの途中で終わっても、残りの形式はファイルを基準にする。
        try tree.write("sub/mid.scm", "(define j 1) (list j (include \"val.scm\"))");
        try expectLinePrints(&interp, "((lambda () (include \"sub/mid.scm\")))", "(1 42)\n");
        try expectLinePrints(&interp, "((lambda () (include \"sub/mid.scm\") (include \"val.scm\")))", "top\n");
        // 走査がファイルを読み終えて続くと、次の include は含んだ側の基準に戻る。
        try tree.write("sub/a.scm", "(define p 2)");
        try tree.write("sub/b.scm", "'sub-b");
        try tree.write("b.scm", "'top-b");
        try expectLinePrints(&interp, "((lambda () (include \"sub/a.scm\") (include \"b.scm\")))", "top-b\n");
        // 名前が複数の include で、定義の並びが前のファイルで終わっても、まだ走査していない後ろの
        // ファイルの形式は、そのファイルを基準にし、そのあとは含んだ側に戻る。
        try tree.write("sub/t1.scm", "1");
        try tree.write("sub/t2.scm", "(include \"b.scm\")");
        try expectLinePrints(&interp, "((lambda () (include \"sub/t1.scm\" \"sub/t2.scm\")))", "sub-b\n");
        try expectLinePrints(&interp, "((lambda () (include \"sub/t1.scm\" \"sub/t2.scm\") (include \"b.scm\")))", "top-b\n");
        try std.testing.expectEqual(0, interp.ctx.sources.items.len);
        try expectLinePrints(&interp, "(include \"sub/t1.scm\")", "1\n");
        // 空のファイルだけを含む本体には、式が無い。
        try tree.write("empty.scm", "; nothing\n");
        try expectLineFails(&interp, "((lambda () (include \"empty.scm\")))", "bad lambda: a body needs an expression after its definitions");
    }
}

test "an include at the start of a body refuses a file that includes itself, and says where in the file" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("loop.scm", "(define q 1) (include \"loop.scm\")");
    try tree.write("bad.scm", "(define r 1) (define)");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFailsInTree(&interp, &tree, "((lambda () (include \"loop.scm\") q))", "loop.scm:1:14", "bad include: loop.scm includes itself, directly or through other files");
    try expectLineFailsInTree(&interp, &tree, "((lambda () (include \"bad.scm\") r))", "bad.scm:1:14", "bad define: expected (define name expression)");
    try expectLineFails(&interp, "((lambda () (include \"missing.scm\") 1))", "bad include: missing.scm: no such file");
    // 失敗のあとは、読んでいる最中のファイルが空に戻る。
    try std.testing.expectEqual(0, interp.ctx.sources.items.len);
    try tree.write("loop.scm", "(define q 1)");
    try expectLinePrints(&interp, "((lambda () (include \"loop.scm\") q))", "1\n");
}

test "features returns the identifiers of the build in the order of its list, as a new list each time" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const joined = try std.mem.join(a, " ", @import("features.zig").names);
    const expected = try std.fmt.allocPrint(a, "({s})\n", .{joined});
    try expectLinePrints(&interp, "(features)", expected);
    try expectLinePrints(&interp, "(car (features))", "r7rs\n");
}

test "the nesting of the cond-expand declarations of a library is bounded, and a chain at the bound is read" {
    const max = library.max_declaration_depth;
    var buffer: [2048]u8 = undefined;
    for ([_]usize{ max - 1, max }) |depth| {
        var interp: Interpreter = undefined;
        try interp.initCore(std.testing.allocator, .{});
        defer interp.deinit();
        var w: std.Io.Writer = .fixed(&buffer);
        try w.writeAll("(define-library (t deep) (export) (import (sucheme core)) ");
        for (0..depth) |_| try w.writeAll("(cond-expand (r7rs ");
        try w.writeAll("(export)");
        for (0..depth) |_| try w.writeAll("))");
        try w.writeAll(")");
        if (depth < max) {
            try expectLinePrints(&interp, w.buffered(), "");
        } else {
            var expected: [128]u8 = undefined;
            try expectLineFails(&interp, w.buffered(), try std.fmt.bufPrint(&expected, "implementation restriction: library declarations are nested more than {d} deep", .{max}));
        }
    }
}

test "a file of the largest size is read, and one byte more is refused before it is read" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    const blank = try std.testing.allocator.alloc(u8, library.max_file_bytes + 1);
    defer std.testing.allocator.free(blank);
    @memset(blank, ' ');
    try tree.write("t/fits.sld", blank[0..library.max_file_bytes]);
    try tree.write("t/over.sld", blank);
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // 空白だけのファイルは、読まれて、空だと言われる。大きさの上限の手前で拒否されない。
    try expectLineFails(&interp, "(import (t fits))", "cannot load the library (t fits): its file is empty");
    var expected: [128]u8 = undefined;
    try expectLineFails(&interp, "(import (t over))", try std.fmt.bufPrint(&expected, "cannot load the library (t over): its file is larger than {d} bytes", .{library.max_file_bytes}));
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
}

test "a library that cannot be loaded leaves nothing behind, and an error inside its body reaches the importer" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/good.sld", "(define-library (t good) (export g) (import (sucheme core)) (begin (define (g) 1)))");
        try tree.write("t/bad.sld", "(define-library (t bad) (export) (import (sucheme core) (t good)) (begin (car 5)))");
        try tree.write("t/outer.sld", "(define-library (t outer) (export) (import (sucheme core) (t bad)))");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        try expectLineFailsInTree(&interp, &tree, "(import (t outer))", "t/bad.sld:1:74", "wrong type of argument to car 5");
        // 成功した依存は残り、失敗した2つは残らない。
        try std.testing.expectEqual(1, interp.ctx.libraries.list.items.len);
        try expectLinePrints(&interp, "(import (t good)) (g)", "1\n");
        // 直したファイルは、もう一度読まれる。
        try tree.write("t/bad.sld", "(define-library (t bad) (export) (import (sucheme core) (t good)) (begin (g)))");
        try expectLinePrints(&interp, "(import (t outer))", "");
        try std.testing.expectEqual(3, interp.ctx.libraries.list.items.len);
    }
}

test "libraries that import each other through files are a circular import" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try writeLibrary(&tree, "t/a.sld", "(t a)", "(t b)", "");
    try writeLibrary(&tree, "t/b.sld", "(t b)", "(t a)", "");
    try writeLibrary(&tree, "t/self.sld", "(t self)", "(t self)", "");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    try expectLineFails(&interp, "(import (t a))", "bad import: circular import of the library (t a)");
    try expectLineFails(&interp, "(import (t self))", "bad import: circular import of the library (t self)");
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
}

test "a chain of files that import one another is loaded to a depth, and refused beyond it" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    // 深さの上限 `max_load_depth` のうち、REPL の `import` が1つ使う。
    const fits = library.max_load_depth - 1;
    var path_buf: [32]u8 = undefined;
    var next_buf: [32]u8 = undefined;
    var text_buf: [160]u8 = undefined;
    for (0..fits + 1) |i| {
        const path = try std.fmt.bufPrint(&path_buf, "chain/l{d}.sld", .{i});
        const next = if (i == fits) "" else try std.fmt.bufPrint(&next_buf, "(chain l{d})", .{i + 1});
        const text = try std.fmt.bufPrint(&text_buf, "(define-library (chain l{d}) (export up{d}) (import (sucheme core) {s}) (begin (define (up{d}) {d})))", .{ i, i, next, i, i });
        try tree.write(path, text);
    }
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // 末尾(l{fits})は上限の外で、その1つ前までが入る。
    var expected_fail: [128]u8 = undefined;
    try expectLineFails(&interp, "(import (chain l0))", try std.fmt.bufPrint(&expected_fail, "implementation restriction: libraries import one another more than {d} deep, at (chain l{d})", .{ library.max_load_depth, fits }));
    try std.testing.expectEqual(0, interp.ctx.libraries.list.items.len);
    // 末尾を、何も import しない形にすれば、鎖の全体が入る。
    const last = try std.fmt.bufPrint(&path_buf, "chain/l{d}.sld", .{fits - 1});
    const text = try std.fmt.bufPrint(&text_buf, "(define-library (chain l{d}) (export up{d}) (import (sucheme core)) (begin (define (up{d}) {d})))", .{ fits - 1, fits - 1, fits - 1, fits - 1 });
    try tree.write(last, text);
    try expectLinePrints(&interp, "(import (chain l0)) (up0)", "0\n");
    try std.testing.expectEqual(fits, interp.ctx.libraries.list.items.len);
}

test "a link where a library file should be is refused, and the libraries of other roots stay reachable" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("outside/t/evil.sld", "(define-library (t evil) (export) (import (sucheme core)))");
    try tree.write("root/t/ok.sld", "(define-library (t ok) (export) (import (sucheme core)))");
    try tree.link("../../outside/t/evil.sld", "root/t/evil.sld", false);
    try tree.link("../outside/t", "root/t2", true);
    const root = try tree.at(std.testing.allocator, "root");
    defer std.testing.allocator.free(root);
    var interp: Interpreter = undefined;
    try interp.initCoreWithFiles(std.testing.allocator, .{}, .{ .io = std.testing.io, .roots = &.{root} });
    defer interp.deinit();
    try expectLineFails(&interp, "(import (t evil))", "cannot load the library (t evil): its file, or a directory on the way to it, is a link");
    try expectLineFails(&interp, "(import (t2 evil))", "cannot load the library (t2 evil): its file, or a directory on the way to it, is a link");
    try expectLinePrints(&interp, "(import (t ok))", "");
}

test "a name that cannot be a file is refused with the reason, with a file system and without" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var with: Interpreter = undefined;
    try initOnTree(&with, &tree, false);
    defer with.deinit();
    var without: Interpreter = undefined;
    try without.init(std.testing.allocator);
    defer without.deinit();
    for ([_]*Interpreter{ &with, &without }) |interp| {
        try expectLineFails(interp, "(import (CON))", "unknown library: (CON): a library with that name cannot be a file, because a component is the name of a device");
        try expectLineFails(interp, "(import (foo con.scm))", "unknown library: (foo con.scm): a library with that name cannot be a file, because a component is the name of a device");
        try expectLineFails(interp, "(import (a -1))", "bad library name: a name is a non-empty list of identifiers and non-negative integers");
        // 縦棒で囲んだ識別子は、リーダが段階5まで読めない。ここでは、読める綴りだけを確かめる。
        try expectLineFails(interp, "(import (foo bar.))", "unknown library: (foo bar.): a library with that name cannot be a file, because a component starts or ends with a dot");
        try expectLineFails(interp, "(import (foo +))", "unknown library: (foo +): a library with that name cannot be a file, because a component has a character other than A-Z a-z 0-9 - _ .");
    }
    // 検証を通る名前は、ファイルシステムが無ければ見つからないだけで、あっても無ければ同じである。
    try expectLineFails(&with, "(import (foo bar))", "unknown library: (foo bar)");
    try expectLineFails(&without, "(import (foo bar))", "unknown library: (foo bar)");
}

test "evalPrint writes each result on its own line" {
    try std.testing.expectEqualStrings("3\n", try evalPrinted("(+ 1 2)"));
    try std.testing.expectEqualStrings("1\n-2\n", try evalPrinted("1 -2"));
    try std.testing.expectEqualStrings("", try evalPrinted("  "));
}

test "evalPrint writes the values of a form one to a line, and nothing for no values" {
    try std.testing.expectEqualStrings("1\n2\n", try evalPrinted("(values 1 2)"));
    try std.testing.expectEqualStrings("", try evalPrinted("(values)"));
    try std.testing.expectEqualStrings("5\n", try evalPrinted("(values 5)"));
    // 複数値の1つが未規定値なら、最上位の未規定値と同じく書かない。
    try std.testing.expectEqualStrings("1\n", try evalPrinted("(values (if #f #f) 1)"));
    // 続く形式は、複数値のあとも続く。
    try std.testing.expectEqualStrings("1\n2\n3\n", try evalPrinted("(values 1 2) 3"));
}

test "multiple values that reach a continuation taking one value are reported, and the next line runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // 1個を要求する継続に届いた複数値は、誤りとして報告され、次の行は影響を受けない。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(+ 1 (values 1 2))", &w));
    try expectDiagnostic("wrong number of values: expected 1, got 2", interp.diagnostic());
    try interp.evalPrint(arena.allocator(), "(+ 1 2)", &w);
    try std.testing.expectEqualStrings("3\n", w.buffered());
}

test "evalPrint stops at the first error and describes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "1 (foo) 2", &w));
    try std.testing.expectEqualStrings("1\n", w.buffered());
    try expectDiagnostic("unbound variable: foo", interp.diagnostic());
}

test "an error the expander raises in a named file says where, at the innermost form read" {
    // ストレスモードでは、形式の間の機械のステップごとに GC が走る。表の鍵のペアは、そのたびに
    // ルートとして残る。
    for ([_]bool{ false, true }) |stress| try expectPlacesOfErrors(stress);
}

fn expectPlacesOfErrors(stress: bool) !void {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{ .stress = stress });
    defer interp.deinit();
    interp.file_name = "prog.scm";
    const cases = [_]struct { line: []const u8, message: []const u8 }{
        // 誤りのある形式そのものの位置。2つ目の形式は2行目にある。
        .{ .line = "(define x 1)\n  (if)", .message = "prog.scm:2:3: bad if: expected (if test consequent) or (if test consequent alternative)" },
        // 外側の形式でなく、内側の形式の位置。
        .{ .line = "(define (f)\n  (lambda (x x) x))", .message = "prog.scm:2:3: bad lambda: duplicate parameter: x" },
        // ペアでない形式は位置を持たないので、それを含む形式の位置。
        .{ .line = "(define y\n   (car if))", .message = "prog.scm:2:4: if is a syntactic keyword and cannot be used as a variable" },
        // マクロの出力は位置を持たないので、マクロを使った形式の位置。
        .{ .line = "(define-syntax m (syntax-rules () ((_) (if))))\n(m)", .message = "prog.scm:2:1: bad if: expected (if test consequent) or (if test consequent alternative)" },
        // マクロの引数として渡した形式は、読んだペアのままなので、その位置。
        .{ .line = "(define-syntax n (syntax-rules () ((_ e) (list e))))\n(n\n (lambda))", .message = "prog.scm:3:2: bad lambda: expected (lambda (name ...) body ...)" },
        // 本体の先頭の形式(定義と、定義かどうかを決めるマクロの使用)も、内側の形式の位置。
        .{ .line = "(define (f)\n  (define))", .message = "prog.scm:2:3: bad define: expected (define name expression)" },
        .{ .line = "(define (f)\n  (define a 1)\n  (define a 2) a)", .message = "prog.scm:3:3: bad define: a is already defined earlier in this body" },
        .{ .line = "(define (f)\n  (begin\n   (define)) 1)", .message = "prog.scm:3:4: bad define: expected (define name expression)" },
        .{ .line = "(define-syntax m (syntax-rules () ((_) (if))))\n(define (f)\n  (m))", .message = "prog.scm:3:3: bad if: expected (if test consequent) or (if test consequent alternative)" },
        .{ .line = "(define-syntax b (syntax-rules () ((_) (begin (if)))))\n(define (f)\n  (b))", .message = "prog.scm:3:3: bad if: expected (if test consequent) or (if test consequent alternative)" },
        // 本体の先頭の cond-expand の節の中身も、begin と同じく、cond-expand の形式の位置。
        .{ .line = "(define-syntax c (syntax-rules () ((_) (cond-expand (r7rs (if))))))\n(define (f)\n  (c))", .message = "prog.scm:3:3: bad if: expected (if test consequent) or (if test consequent alternative)" },
    };
    for (cases) |c| try expectLineFails(&interp, c.line, c.message);
}

test "a reader error, and an error of a node that is not a call, say no place" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    interp.file_name = "prog.scm";
    // どのリストにも含まれない変数の参照は、位置を持たない(ADR-0066)。
    try expectLineFailsUnplaced(&interp, "(define x 1)\n  nope", "unbound variable: nope");
    // 入力そのものの読み取りの誤りは、位置を持たない。
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.UnexpectedCloseParen, interp.evalPrint(arena.allocator(), "(define x 1)\n)", &w));
    try std.testing.expect(std.mem.indexOf(u8, interp.diagnostic(), ":") == null);
}

test "an unbound variable says the place of the innermost form around it, which the read was written in" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCore(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        interp.file_name = "prog.scm";
        // 参照を含む最も内側の、展開器が形式として展開したものの位置である(ADR-0066 の決定2)。
        // 桁は名前でなく、形式の始まり。
        try expectLineFails(&interp, "(define x 1)\n(list 1\n  nope)", "prog.scm:2:1: unbound variable: nope");
        try expectLineFails(&interp, "(list 1\n  (vector 2\n    nope))", "prog.scm:2:3: unbound variable: nope");
        // `set!` の対象の誤りは、`set!` の形式の位置。
        try expectLineFails(&interp, "\n (set! nope 1)", "prog.scm:2:2: unbound variable: nope");
        // 手続きの本体の参照は、本体の中の位置で、呼び出した側の位置ではない。
        try expectLineFails(&interp, "(define (g y)\n  (+ y undefined-name))\n(g 1)", "prog.scm:2:3: unbound variable: undefined-name");
        // マクロの出力の参照は、テンプレートでなく、マクロを使った形式の位置(展開の誤りと同じ引き継ぎ)。
        // テンプレートの1行目の位置は出さない。
        try expectLineFails(&interp, "(define-syntax m (syntax-rules () ((_) (+ 1 missing))))\n  (m)", "prog.scm:2:3: unbound variable: missing");
        // マクロの引数として渡した参照は、読んだリストのままなので、その位置。
        try expectLineFails(&interp, "(define-syntax n (syntax-rules () ((_ e) (list e))))\n(n\n (+ 1 missing))", "prog.scm:3:2: unbound variable: missing");
    }
}

test "an error a call raises says the place of the call, in a named file or in an input with no file" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCore(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        interp.file_name = "prog.scm";
        // 型の誤り。誤りを起こした呼び出し `(car x)` の位置である。
        try expectLineFails(&interp, "(define x 1)\n(car x)", "prog.scm:2:1: wrong type of argument to car 1");
        // 最も内側の呼び出し。外側の `(+ 1 ...)` ではなく `(car x)` が失敗する。
        try expectLineFails(&interp, "(define x 1)\n(+ 1\n  (car x))", "prog.scm:3:3: wrong type of argument to car 1");
        // 引数の個数の誤りは、呼び出しの側の位置である。
        try expectLineFails(&interp, "(define (f a) a)\n  (f 1 2)", "prog.scm:2:3: wrong number of arguments: expected 1, got 2");
        // 手続きの本体の中の誤りは、本体の中の呼び出しの位置である。
        try expectLineFails(&interp, "(define (g y)\n (vector-ref y 0))\n(g 5)", "prog.scm:2:2: wrong type of argument to vector-ref 5 0");
        // `error` と `raise` は、呼び出しの位置を持つ。
        try expectLineFails(&interp, "\n\n   (error \"boom\" 1)", "prog.scm:3:4: boom 1");
        try expectLineFails(&interp, "(raise 'oops)", "prog.scm:1:1: oops");
        // 位置は誤りごとに持ち、次の行の誤りには残らない。
        try expectLineFails(&interp, "(car 1)", "prog.scm:1:1: wrong type of argument to car 1");
        try expectLineFails(&interp, "(raise 'again)", "prog.scm:1:1: again");
        // ファイルの名前が無い入力(REPL と WASM の行)は、ファイル名なしで、行と桁を書く。
        interp.file_name = null;
        try expectLineFails(&interp, "\n  (if)", "2:3: bad if: expected (if test consequent) or (if test consequent alternative)");
        try expectLineFails(&interp, "(define x 1)\n (car x)", "2:2: wrong type of argument to car 1");
    }
}

test "an error that a guard re-raises keeps the place of the call that raised it, and one a library procedure raises has the place of the call to it" {
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.file_name = "prog.scm";
    // どの節にも合わない `guard` は、同じ値を、位置を持たない呼び出しで再送出する。元の位置が残る。
    try expectLineFails(&interp, "(guard (e (#f 1)) (car 5))", "prog.scm:1:19: wrong type of argument to car 5");
    // 標準ライブラリの手続きの中の誤りは、その手続きを呼んだ呼び出しの位置を持つ(ADR-0066)。
    try expectLineFails(&interp, "(list 1 (list-ref '(a b) 5))", "prog.scm:1:9: argument out of range in list-ref (a b) 5");
}

test "an error a call in the body of a library raises says the place in the library file, not that of the import" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/bad.sld", "(define-library (t bad) (export) (import (sucheme core)) (begin (car 5)))");
    var interp: Interpreter = undefined;
    try initOnTree(&interp, &tree, false);
    defer interp.deinit();
    // 実行したファイルの `import` の形式にも位置があるが、誤りを起こした呼び出しの位置が優先する。
    interp.file_name = "prog.scm";
    try expectLineFailsInTree(&interp, &tree, "\n (import (t bad))", "t/bad.sld:1:65", "wrong type of argument to car 5");
}

test "a call the reader did not read, the output of a macro, raises with no place" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    interp.file_name = "prog.scm";
    // 展開した呼び出し `(car 1)` はテンプレートのペアで、位置を持たない。使用の側の `(m)` の位置も
    // 引き継がない。
    try expectLineFailsUnplaced(&interp, "(define-syntax m (syntax-rules () ((_) (car 1))))\n(m)", "wrong type of argument to car 1");
    // マクロの引数として渡した呼び出しは、読んだペアのままなので、その位置を持つ。
    try expectLineFails(&interp, "(define-syntax n (syntax-rules () ((_ e) (list e))))\n(n\n (car 1))", "prog.scm:3:2: wrong type of argument to car 1");
}

test "an error raised outside the expander says the place of the top-level form" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    interp.file_name = "prog.scm";
    // ライブラリの宣言の誤りは、展開器の外で送出するので、最上位の形式の位置になる。
    try expectLineFails(&interp, "1\n (define-library (t a)\n (bogus))", "prog.scm:2:2: bad define-library: bogus is not a library declaration");
}

test "an expansion error in the file of a library, or in a file its declarations read, says the place in that file" {
    for ([_]bool{ false, true }) |stress| {
        var tree: resolve.Tree = undefined;
        try tree.init(std.testing.allocator);
        defer tree.deinit(std.testing.allocator);
        try tree.write("t/e.sld", "(define-library (t e) (export) (import (sucheme core))\n (begin\n   (if)))");
        try tree.write("t/i.sld", "(define-library (t i) (export) (import (sucheme core)) (include \"i-body.scm\"))");
        try tree.write("t/i-body.scm", "(define x 1)\n\n  (lambda)");
        var interp: Interpreter = undefined;
        try initOnTree(&interp, &tree, stress);
        defer interp.deinit();
        // ファイルの名前が無い REPL の行から読み込んでも、ライブラリのファイルの位置が付く。
        try expectLineFailsInTree(&interp, &tree, "(import (t e))", "t/e.sld:3:4", "bad if: expected (if test consequent) or (if test consequent alternative)");
        try expectLineFailsInTree(&interp, &tree, "(import (t i))", "t/i-body.scm:3:3", "bad lambda: expected (lambda (name ...) body ...)");
    }
}

test "evalPrint describes a reader error, and a later success clears the message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Incomplete, interp.evalPrint(arena.allocator(), "(+ 1", &w));
    try expectDiagnostic("unexpected end of input", interp.diagnostic());
    try interp.evalPrint(arena.allocator(), "1", &w);
    try expectDiagnostic("", interp.diagnostic());
}

test "a definition survives into the next call, and prints nothing itself" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define x 41)", &w);
    try std.testing.expectEqualStrings("", w.buffered());
    try interp.evalPrint(arena.allocator(), "(+ x 1)", &w);
    try std.testing.expectEqualStrings("42\n", w.buffered());
}

test "a failed line keeps the definitions made before it and not the one that failed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(define a 1) (define b nope)", &w));
    try interp.evalPrint(arena.allocator(), "a", &w);
    try std.testing.expectEqualStrings("1\n", w.buffered());
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "b", &w));
    try expectDiagnostic("unbound variable: b", interp.diagnostic());
}

test "two interpreters do not share definitions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var one: Interpreter = undefined;
    try one.init(std.testing.allocator);
    defer one.deinit();
    var two: Interpreter = undefined;
    try two.init(std.testing.allocator);
    defer two.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try one.evalPrint(arena.allocator(), "(define x 1)", &w);
    try std.testing.expectError(error.Raised, two.evalPrint(arena.allocator(), "x", &w));
}

test "a closure keeps its frame after the line that made it is gone" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    {
        // 最初の行のアリーナは、クロージャを呼ぶ前に解放される。
        var first: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer first.deinit();
        try interp.evalPrint(first.allocator(), "(define make (lambda (n) (lambda () (set! n (+ n 1)) n))) (define next (make 40))", &w);
    }
    var second: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer second.deinit();
    try interp.evalPrint(second.allocator(), "(next) (next)", &w);
    try std.testing.expectEqualStrings("41\n42\n", w.buffered());
}

test "a continuation captured on an earlier line runs the rest of the form it was captured in, and no line after it" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const lines = [_][]const u8{
        "(define k #f) (define log '()) (define (note x) (set! log (cons x log)))",
        // 捕捉した行の式は、定義と、その後ろの式である。
        "(define r (+ 1 (dynamic-wind (lambda () (note 'in)) (lambda () (call/cc (lambda (c) (set! k c) 0))) (lambda () (note 'out))))) (note 'after-the-define)",
        "r",
        // 後の行で起動すると、捕捉した式(定義)の残りだけが走る。wind 点へ再入するので
        // `before` が、出るときに `after` が呼ばれる。捕捉した行の後ろの式と、起動した行の
        // 後ろの式は走らない。起動した式の値は、捕捉した式の値(定義なので何も出ない)になる。
        "(begin (k 10) (note 'not-reached))",
        "r log",
    };
    for (lines) |line| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try interp.evalPrint(arena.allocator(), line, &w);
    }
    try std.testing.expectEqualStrings("1\n11\n(out in after-the-define out in)\n", w.buffered());
}

test "a line that ends at the limit of the heap does not end the session" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 256 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define (forever n) (+ 1 (forever n))) (define keep 42)", &w);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(forever 0)", &w));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    // 失敗した行がヒープに残したものはゴミであり、次の行は読む前にそれを
    // 回収することから始まる。
    try interp.evalPrint(arena.allocator(), "(+ 1 2) keep", &w);
    try std.testing.expectEqualStrings("3\n42\n", w.buffered());
    try expectDiagnostic("", interp.diagnostic());
    // もう一度。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(forever 0)", &w));
    try interp.evalPrint(arena.allocator(), "(+ 20 22)", &w);
    try std.testing.expectEqualStrings("3\n42\n42\n", w.buffered());
}

test "a datum too large for the heap is refused with the same message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 1024, .min_threshold = 512 });
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.HeapLimit, interp.evalPrint(arena.allocator(), "'(1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30)", &w));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    // 収まらなかったデータはゴミであり、小さいものなら収まる。
    try interp.evalPrint(arena.allocator(), "'(1 2)", &w);
    try std.testing.expectEqualStrings("(1 2)\n", w.buffered());
}

/// The source of a library `(t big)` that exports `count` variables named `n0`,
/// `n1`, and so on, in memory owned by `a`.
fn bigLibrary(a: std.mem.Allocator, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("(define-library (t big) (export");
    for (0..count) |i| try out.writer.print(" n{d}", .{i});
    try out.writer.writeAll(") (import (sucheme core)) (begin");
    for (0..count) |i| try out.writer.print(" (define n{d} {d})", .{ i, i });
    try out.writer.writeAll("))");
    return out.toOwnedSlice();
}

test "the tables of the libraries count against the limit, and one that does not fit is the error heap limit exceeded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 512 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try interp.evalPrint(a, try bigLibrary(a, 200), &discard.writer);
    // インポートしただけのライブラリも、名前の全部を自分の表に写す。その表が計上に入る。
    const before = interp.ctx.heap.resident;
    try interp.evalPrint(a, "(define-library (u 0) (export) (import (t big)))", &discard.writer);
    try std.testing.expect(interp.ctx.heap.resident >= before + 200 * @sizeOf(@import("symbol.zig").SymbolId));
    // 表は回収されないので、同じ定義を重ねると、いつか上限に収まらなくなる。
    var failed = false;
    for (1..1000) |i| {
        const src = try std.fmt.allocPrint(a, "(define-library (u {d}) (export) (import (t big)))", .{i});
        interp.evalPrint(a, src, &discard.writer) catch |e| {
            try std.testing.expectEqual(error.Raised, e);
            try expectDiagnostic("heap limit exceeded", interp.diagnostic());
            failed = true;
            break;
        };
    }
    // 表は生きているデータと同じで、回収されない。上限はほぼ埋まったままになり、以後の行は、
    // 生きているデータで上限が埋まったときと同じく、上限の超過で終わる。
    try std.testing.expect(failed);
    try std.testing.expect(interp.ctx.heap.held() <= interp.ctx.heap.options.limit + interp.ctx.heap.options.raise_reserve);
}

test "the work of nested modifiers of an import counts against the limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 512 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try interp.evalPrint(a, try bigLibrary(a, 200), &discard.writer);
    // 段ごとに 200 個の名前を写すので、作業は段の数に比例して伸びる。上限は 512 KiB である。
    var spec: std.Io.Writer.Allocating = .init(a);
    try spec.writer.writeAll("(import ");
    for (0..400) |_| try spec.writer.writeAll("(prefix ");
    try spec.writer.writeAll("(t big)");
    for (0..400) |_| try spec.writer.writeAll(" p)");
    try spec.writer.writeAll(")");
    try std.testing.expectError(error.Raised, interp.evalPrint(a, spec.written(), &discard.writer));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    // 数えた作業は、行が終われば数えない。浅い入れ子は通る。
    try std.testing.expectEqual(0, interp.ctx.heap.external);
    try interp.evalPrint(a, "(import (prefix (prefix (t big) p) q))", &discard.writer);
    var buf: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(a, "qpn7", &w);
    try std.testing.expectEqualStrings("7\n", w.buffered());
}

/// An import set of `(t big)` under `depth` nested `prefix` modifiers, in memory
/// owned by `a`.
fn deepPrefix(a: std.mem.Allocator, depth: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (0..depth) |_| try out.writer.writeAll("(prefix ");
    try out.writer.writeAll("(t big)");
    for (0..depth) |_| try out.writer.writeAll(" p)");
    return out.toOwnedSlice();
}

/// The deepest nesting of `prefix` over `(t big)` that one import of one set can
/// take under the limit of `interp`, found by trying deeper sets until one is
/// refused.
fn deepestPrefix(interp: *Interpreter, a: std.mem.Allocator) !usize {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var depth: usize = 8;
    while (depth < 4096) : (depth += 8) {
        const src = try std.fmt.allocPrint(a, "(import {s})", .{try deepPrefix(a, depth)});
        interp.evalPrint(a, src, &discard.writer) catch {
            try expectDiagnostic("heap limit exceeded", interp.diagnostic());
            return depth - 8;
        };
    }
    return error.TestUnexpectedResult;
}

test "the work of all the sets of one import counts against the limit until they are bound" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 512 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try interp.evalPrint(a, try bigLibrary(a, 200), &discard.writer);
    const depth = (try deepestPrefix(&interp, a)) / 4;
    // 1つの集合の作業は上限の4分の1ほどで、1つなら通る。
    const one = try deepPrefix(a, depth);
    try interp.evalPrint(a, try std.fmt.allocPrint(a, "(import {s})", .{one}), &discard.writer);
    // 同じ集合を8つ並べると、どの集合の作業も束縛し終えるまで残るので、上限に収まらない。
    var many: std.Io.Writer.Allocating = .init(a);
    try many.writer.writeAll("(import");
    for (0..8) |_| try many.writer.print(" {s}", .{one});
    try many.writer.writeAll(")");
    try std.testing.expectError(error.Raised, interp.evalPrint(a, many.written(), &discard.writer));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    try std.testing.expectEqual(0, interp.ctx.heap.external);
}

test "the imports of libraries that one import loads from their files count together" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/big.sld", try bigLibrary(a, 200));
    var interp: Interpreter = undefined;
    try interp.initCoreWithFiles(std.testing.allocator, .{ .limit = 512 * 1024, .min_threshold = 16 * 1024 }, .{ .io = std.testing.io, .roots = &tree.roots });
    defer interp.deinit();
    const depth = (try deepestPrefix(&interp, a)) / 2;
    // 4つのライブラリが、それぞれ上限の半分ほどの作業をする `import` を宣言する。1つの
    // `import` がそれらを読み込むと、内側の作業は同じ1行の作業領域に残るので、外側に数え続ける。
    for (1..5) |i| {
        const path = try std.fmt.allocPrint(a, "t/a{d}.sld", .{i});
        const src = try std.fmt.allocPrint(a, "(define-library (t a{d}) (export) (import {s}))", .{ i, try deepPrefix(a, depth) });
        try tree.write(path, src);
    }
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try interp.evalPrint(a, "(import (t a1))", &discard.writer);
    try std.testing.expectError(error.Raised, interp.evalPrint(a, "(import (t a2) (t a3) (t a4))", &discard.writer));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    try std.testing.expectEqual(0, interp.ctx.heap.external);
}

/// How many names the library of the test of a refused import exports.
const prefixed_import_names = 500;

test "an import the limit refuses part way through binding binds none of its names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 8 * 1024 * 1024 });
    defer interp.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try interp.evalPrint(a, try bigLibrary(a, prefixed_import_names), &discard.writer);
    // ライブラリを定義した後で、上限を、生きている量のすぐ上から少しずつ上げて、同じ
    // `import` を試す。断られる場所は、はじめは集合の評価の途中で、上限が上がると束縛の途中
    // (表を伸ばす確保)になり、最後に通る。どの回でも、REPL の最上位に新しい名前が1つも
    // 残ってはならない。
    // Why: 上限ごとにインタプリタを作り直してライブラリを定義すると、GC の閾値の効き方で
    // 定義が通る上限が単調でなく、試す回数も多くなる。
    var refused: usize = 0;
    var room: usize = 0;
    while (room < 1024 * 1024) : (room += 256) {
        interp.ctx.collectIdle();
        interp.ctx.heap.options.limit = interp.ctx.heap.held() + room;
        interp.evalPrint(a, "(import (prefix (t big) p:))", &discard.writer) catch {
            try expectDiagnostic("heap limit exceeded", interp.diagnostic());
            refused += 1;
            for (0..prefixed_import_names) |i| {
                const prefixed = try std.fmt.allocPrint(a, "p:n{d}", .{i});
                const id = interp.ctx.heap.symbols.lookup(prefixed) orelse continue;
                try std.testing.expectEqual(null, interp.ctx.globals.lookup(id));
            }
            continue;
        };
        break;
    }
    try std.testing.expect(refused > 0);
    try std.testing.expect(room < 1024 * 1024);
}

test "the work of nested modifiers counts against the limit when the library they modify is loaded from its file by the same import" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/big.sld", try bigLibrary(a, 200));
    var interp: Interpreter = undefined;
    try interp.initCoreWithFiles(std.testing.allocator, .{ .limit = 512 * 1024, .min_threshold = 16 * 1024 }, .{ .io = std.testing.io, .roots = &tree.roots });
    defer interp.deinit();
    // ライブラリのファイルの読み込みは、本体を展開して走らせる。展開が外側の計上と検査の状態を
    // 戻さなければ、読み込みのあとの修飾子の作業は、検査されずに伸びる。
    var spec: std.Io.Writer.Allocating = .init(a);
    try spec.writer.writeAll("(import ");
    for (0..400) |_| try spec.writer.writeAll("(prefix ");
    try spec.writer.writeAll("(t big)");
    for (0..400) |_| try spec.writer.writeAll(" p)");
    try spec.writer.writeAll(")");
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.Raised, interp.evalPrint(a, spec.written(), &discard.writer));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
}

test "the data of a quoted list survives the collections between the lines that use it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = true });
    defer interp.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define xs '(1 2 3)) (define (get) '(4 5 6))", &w);
    try interp.evalPrint(arena.allocator(), "xs (get)", &w);
    try std.testing.expectEqualStrings("(1 2 3)\n(4 5 6)\n", w.buffered());
}

test "input that is not valid UTF-8 is refused whole, and the next line is read" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // これらは、それぞれ違う理由で不正である。単独の継続バイト、冗長な
    // エンコード、サロゲート(WTF-8 が対にならない UTF-16 サロゲートに使う
    // もの)、どの列も始まらないバイト、途中で切れた列。

    for ([_][]const u8{ "1 \x80", "\xC0\x80", "\xED\xA0\x80", "\xFF", "\xE3\x81" }) |src| {
        try std.testing.expectError(error.InvalidUtf8, interp.evalPrint(arena.allocator(), src, &w));
        try std.testing.expectEqualStrings("", w.buffered());
        try expectDiagnostic("invalid UTF-8 input", interp.diagnostic());
    }
    try interp.evalPrint(arena.allocator(), "(+ 1 2)", &w);
    try std.testing.expectEqualStrings("3\n", w.buffered());
}

/// Evaluates `line` on `interp` and expects it to fail with `message`.
fn expectLineFails(interp: *Interpreter, line: []const u8, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), line, &w));
    try expectDiagnostic(message, interp.diagnostic());
}

/// Evaluates `line` on `interp` and expects it to fail with exactly `message`, which has no
/// place before it: an error with no place must not get one (ADR-0054).
fn expectLineFailsUnplaced(interp: *Interpreter, line: []const u8, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), line, &w));
    try std.testing.expectEqualStrings(message, interp.diagnostic());
}

/// Evaluates `line` on `interp` and expects it to fail with `message`, raised
/// in the file of `tree` at `where` (`<path>:<line>:<column>`).
fn expectLineFailsInTree(interp: *Interpreter, tree: *const resolve.Tree, line: []const u8, where: []const u8, message: []const u8) !void {
    var buf: [512]u8 = undefined;
    try expectLineFails(interp, line, try std.fmt.bufPrint(&buf, "{s}/{s}: {s}", .{ tree.path, where, message }));
}

/// Evaluates `line` on `interp` and expects it to write `output`.
fn expectLinePrints(interp: *Interpreter, line: []const u8, output: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    interp.evalPrint(arena.allocator(), line, &w) catch |e| {
        // 落ちた行と、その誤りの説明を出す。どのケースかが、テストの名前だけでは分からない。
        std.debug.print("{s}\n  failed with: {s}\n", .{ line, interp.diagnostic() });
        return e;
    };
    try std.testing.expectEqualStrings(output, w.buffered());
}

test "the table of an environment specifier is freed once nothing reaches it, and its slot is used again" {
    // Why: `environment` は呼ぶたびに新しい最上位の表を作る(スライス 5o)。表はヒープの外に
    // あるので、根に届かなくなった GC で解放しないと、繰り返すループで増え続ける。ストレス
    // モードは境目ごとに回収するので、捨てた指定子の表はすぐに解放され、次の表が同じ欄を使う。
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.testing.allocator, .{ .stress = true });
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    try expectLinePrints(&interp, "(let loop ((i 0)) (if (< i 20) (begin (eval '(car '(1)) (environment '(only (scheme base) car quote))) (loop (+ i 1))) 'done))", "done\n");
    try std.testing.expect(interp.ctx.environments.slots.items.len <= 3);
    // 生きている指定子の表は解放しない。指定子を持ったまま回収を挟んでも、同じ束縛を引く。
    try expectLinePrints(&interp, "(define kept (environment '(only (scheme base) car quote)))", "");
    try expectLinePrints(&interp, "(let loop ((i 0)) (if (< i 20) (begin (environment '(scheme base)) (loop (+ i 1))) (eval '(car '(7)) kept)))", "7\n");
}

test "repeating environment keeps the resident account level" {
    // Why: 繰り返し呼んで常駐のメモリが伸びたのは、計上の不足ではなかった。表は数えられ、GC で
    // 回収される(docs/plans/0019-phase5-ports-and-io.md の「環境の表の GC の圧力の割り当て」)。
    // この事実を固定する。常駐の計上が、回数に比例して伸びれば、ここで落ちる。
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.testing.allocator, .{});
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    const loop = "(let loop ((i 0)) (if (< i 300) (begin (environment '(scheme base)) (loop (+ i 1))) 'done))";
    try expectLinePrints(&interp, loop, "done\n");
    const level = interp.ctx.heap.held();
    try expectLinePrints(&interp, loop, "done\n");
    try expectLinePrints(&interp, loop, "done\n");
    // 表の大きさは、数 MiB には届かない。2 回の繰り返しで、1 MiB も伸びない。
    try std.testing.expect(interp.ctx.heap.held() < level + 1024 * 1024);
    try std.testing.expect(interp.ctx.environments.slots.items.len < 200);
}

/// The resident set of this process, in bytes, where the host tells it.
fn residentSetBytes() ?usize {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    const fd = linux.open("/proc/self/statm", .{}, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var buf: [128]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    // 1 つ目が仮想サイズ、2 つ目が常駐のページ数である。
    var fields = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = fields.next() orelse return null;
    const pages = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null;
    return pages * std.heap.pageSize();
}

test "environment called 200000 times keeps the resident set level" {
    // Why: `smp_allocator` を下にして繰り返すと、大きな表の領域が再利用されず、200000 回で
    // 700 MiB に伸びた。上限(256 MiB)を超えても `heap limit exceeded` にならなかった。
    // CPU の数が少ない実行機では、もとから伸びないので、この検査は伸びを見つけない。
    // 仕組みの検査は src/heap.zig の単体テストにある。
    try tier.slow();
    const before = residentSetBytes() orelse return error.SkipZigTest;
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.heap.smp_allocator, .{});
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    try expectLinePrints(&interp, "(let loop ((i 0)) (if (< i 200000) (begin (environment '(scheme base)) (loop (+ i 1))) 'done))", "done\n");
    const after = residentSetBytes() orelse return error.SkipZigTest;
    try std.testing.expect(after < before + 64 * 1024 * 1024);
}

test "the import sets environment is given stay alive while it loads a library" {
    // Why: `environment` は、まだ読んでいないライブラリを読む間、入れ子の機械を走らせ、
    // その中で GC が走る。実行時に組んだ輸入集合は、外側の機械の引数(`Context.suspended`
    // の `args`)からしか届かない。ストレスモードは境目ごとに回収するので、引数を辿らない
    // と、読み終えたあとの輸入集合の解釈が、回収されたペアを読む。
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.testing.allocator, .{ .stress = true });
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    try expectLinePrints(&interp, "(eval '(display \"hi\") (environment (list 'only (list 'scheme (string->symbol \"write\")) (string->symbol \"display\"))))", "hi");
}

test "environment keeps a tail caller alive while loading a library" {
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.testing.allocator, .{ .stress = true });
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    try expectLinePrints(&interp, "((lambda (kept) (eval '(display \"hi\") (environment '(scheme base) '(scheme write)))) 1)", "hi");
}

test "environment does not pile up its work in the scratch arena of the program" {
    // Why: ファイルの実行は、プログラム全体を1つのアリーナで走らせ、終わるまで捨てない。
    // `environment` の輸入集合の評価(1回あたり数十 KiB。査読の測定)をそこに置くと、呼ぶ
    // たびに伸びる。1つの形式の中で繰り返して、アリーナの容量が回数に比例しないことを見る。
    var interp: Interpreter = undefined;
    try interp.initWithOptions(std.testing.allocator, .{});
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme eval))", "");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(let loop ((i 0)) (if (< i 30) (begin (eval '(car '(1)) (environment '(scheme base))) (loop (+ i 1))) 'done))", &w);
    try std.testing.expectEqualStrings("done\n", w.buffered());
    try std.testing.expect(arena.queryCapacity() <= 64 * 1024);
}

test "every primitive reports a wrong argument count, and the next line is read" {
    // 行ごとの列は REPL の読み取りと同じ形である(tests/scheme/ は1ケース1行で、
    // この続行を書けない)。表から数えるので、足したプリミティブは自動で含まれる。
    const table = @import("prim/table.zig");
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        try expectLinePrints(&interp, "(define keep (list 1 \"あ\" #(2)))", "");
        var checked: usize = 0;
        for (table.all) |p| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(std.testing.allocator);
            try line.print(std.testing.allocator, "({s}", .{p.name});
            if (p.min_args > 0) {
                // 下限に1つ足りない。
                for (0..p.min_args - 1) |_| try line.appendSlice(std.testing.allocator, " 1");
            } else if (p.max_args) |max| {
                // 上限を1つ超える。
                for (0..@as(usize, max) + 1) |_| try line.appendSlice(std.testing.allocator, " 1");
            } else continue; // 何個でも取る(`+` `*` `list` `vector`)。
            try line.append(std.testing.allocator, ')');
            var expected: std.ArrayList(u8) = .empty;
            defer expected.deinit(std.testing.allocator);
            try expected.print(std.testing.allocator, "wrong number of arguments to {s}", .{p.name});
            // irritant は、呼び出しに渡した引数である。
            for (0..std.mem.count(u8, line.items, " 1")) |_| try expected.appendSlice(std.testing.allocator, " 1");
            try expectLineFails(&interp, line.items, expected.items);
            // エラーのあとも、定義と評価が続く。
            try expectLinePrints(&interp, "(+ 1 2)", "3\n");
            checked += 1;
        }
        try std.testing.expect(checked > 0);
        try expectLinePrints(&interp, "keep", "(1 \"あ\" #(2))\n");
    }
}

test "an error of each kind leaves the interpreter and its definitions usable" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        try expectLinePrints(&interp, "(define xs (list 1 2 3)) (define (len l) (if (null? l) 0 (+ 1 (len (cdr l)))))", "");
        const failures = [_]struct { line: []const u8, message: []const u8 }{
            .{ .line = "(car 1)", .message = "wrong type of argument to car 1" },
            .{ .line = "(vector-ref (vector 1) 1)", .message = "argument out of range in vector-ref #(1) 1" },
            .{ .line = "(string-ref \"あ\" 1)", .message = "argument out of range in string-ref \"あ\" 1" },
            .{ .line = "(integer->char 55296)", .message = "argument out of range in integer->char 55296" },
            .{ .line = "(quotient 1 0)", .message = "division by zero in quotient 1 0" },
            .{ .line = "(modulo 1 0)", .message = "division by zero in modulo 1 0" },
            .{ .line = "(quotient (/ 1 2) 2)", .message = "wrong type of argument to quotient 1/2 2" },
            .{ .line = "(/ 1 0)", .message = "division by zero in / 1 0" },
            .{ .line = "(length (cons 1 2))", .message = "wrong type of argument to length (1 . 2)" },
            .{ .line = "(len 5)", .message = "wrong type of argument to cdr 5" },
            .{ .line = "(vector-ref (vector 1) 4294967296)", .message = "argument out of range in vector-ref #(1) 4294967296" },
        };
        for (failures) |f| {
            try expectLineFails(&interp, f.line, f.message);
            // 失敗した行のデータはゴミになり、次の行の前に回収される。定義したものは残る。
            try expectLinePrints(&interp, "(len xs) xs", "3\n(1 2 3)\n");
        }
        // 1行の中のエラーは、その行の残りを評価しない。前の結果は残る。
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(len xs) (car 1) (len xs)", &w));
        try std.testing.expectEqualStrings("3\n", w.buffered());
    }
}

test "a primitive that runs the heap out of room ends only its line" {
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .limit = 256 * 1024, .min_threshold = 16 * 1024 });
    defer interp.deinit();
    try expectLinePrints(&interp, "(define (grow-cons n acc) (grow-cons (+ n 1) (cons n acc))) (define (grow-list acc) (grow-list (list acc acc))) (define (grow-vector acc) (grow-vector (vector acc 1 2))) (define keep 42)", "");
    for ([_][]const u8{ "(grow-cons 0 '())", "(grow-list '())", "(grow-vector '())" }) |line| {
        try expectLineFails(&interp, line, "heap limit exceeded");
        try expectLinePrints(&interp, "(+ keep 1)", "43\n");
    }
}

test "a reader error is described without making a condition in the heap" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.Incomplete, interp.evalPrint(arena.allocator(), "(+ 1", &w));
    try expectDiagnostic("unexpected end of input", interp.diagnostic());
    // 送出された値は無く、ヒープに条件は作られていない。
    try std.testing.expect(interp.ctx.raised == null);
    try std.testing.expectEqual(0, interp.ctx.heap.countOf(@import("value.zig").Condition));
}

test "the description outlives the arena of the call and the collections after it" {
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = true });
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(car 5)", &w));
    }
    interp.ctx.clearDiagnostic();
    interp.ctx.collectIdle();
    try expectDiagnostic("wrong type of argument to car 5", interp.diagnostic());
}

test "a condition kept as the value raised survives the collections until the next line clears it" {
    const Condition = @import("value.zig").Condition;
    for ([_]bool{ false, true }) |stress| {
        for ([_]usize{ 4096, 0 }) |capacity| {
            var interp: Interpreter = undefined;
            try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress, .work_capacity = capacity });
            defer interp.deinit();
            try expectLinePrints(&interp, "(define keep (list 1 2))", "");
            // ストレスモードが毎回 GC する範囲(短い実行)に収まるよう、行は短くしてある。
            try expectLineFails(&interp, "(define (f n) (if (= n 0) (car 5) (f (- n 1)))) (f 30)", "wrong type of argument to car 5");
            // 回収されずに残る経路: 失敗した行のあとの GC は、送出された値を残す。
            try std.testing.expectEqual(1, interp.ctx.heap.countOf(Condition));
            interp.ctx.collectIdle();
            try std.testing.expectEqual(1, interp.ctx.heap.countOf(Condition));
            try std.testing.expectEqualStrings("wrong type of argument to car", interp.ctx.diagnostic());
            // 回収される経路: 次の行は送出された値を空にしてから読む。ストレスモードでは、
            // その行の最初の GC が条件を回収する。
            try expectLinePrints(&interp, "keep", "(1 2)\n");
            if (!stress) interp.ctx.collectIdle();
            try std.testing.expectEqual(0, interp.ctx.heap.countOf(Condition));
            try std.testing.expect(interp.ctx.raised == null);
        }
    }
}

test "the value raised is described: a condition by its message and irritants, anything else as write shows it" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx = &interp.ctx;
    const text = try ctx.heap.createString("a\"b");
    const irritants = try ctx.heap.cons(.fromFixnum(42), try ctx.heap.cons(.fromString(text), .empty_list_value));
    ctx.raised = try ctx.makeCondition(.@"error", "bad {s}", .{"thing"}, irritants);
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("bad thing 42 \"a\\\"b\"", interp.diagnostic());
    // メッセージが文字列でない条件も、停止せずに書く。
    ctx.raised = .fromCondition(try ctx.heap.create(@import("value.zig").Condition, .{ .kind = .@"error", .message = .fromFixnum(7), .irritants = .empty_list_value }));
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("7", interp.diagnostic());
    // 条件でない値は、write の形で書く。
    ctx.raised = .fromFixnum(42);
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("42", interp.diagnostic());
    ctx.raised = irritants;
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("(42 \"a\\\"b\")", interp.diagnostic());
    // 何も送出されていなければ、失敗そのものを説明する。
    ctx.raised = null;
    interp.keepDiagnostic(arena.allocator(), error.ReserveExhausted);
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    interp.keepDiagnostic(arena.allocator(), error.Incomplete);
    try expectDiagnostic("unexpected end of input", interp.diagnostic());
}

test "a description whose values the printer cannot write within the limit keeps the message and cuts the values" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx = &interp.ctx;
    var list: value.Value = .empty_list_value;
    for (0..32) |_| list = try ctx.heap.cons(.fromFixnum(1), list);
    ctx.raised = try ctx.makeCondition(.@"error", "bad {s}", .{"thing"}, try ctx.heap.cons(list, .empty_list_value));
    // プリンタの表の確保が上限で断られる。
    ctx.heap.options.limit = ctx.heap.held() + 16;
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("bad thing ...", interp.diagnostic());
}

test "when the description cannot be allocated, the diagnostic says out of memory" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var interp: Interpreter = undefined;
    try interp.init(failing.allocator());
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx = &interp.ctx;
    ctx.raised = try ctx.makeCondition(.@"error", "bad {s}", .{"thing"}, .empty_list_value);
    // ここから先の確保はすべて失敗する。説明のバッファはまだ確保されていない。
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("out of memory", interp.diagnostic());
    // 確保できるようになれば、送出された値の説明に戻る。
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    interp.keepDiagnostic(arena.allocator(), error.Raised);
    try expectDiagnostic("bad thing", interp.diagnostic());
}

test "the values a description shows are cut after a bound, and the message is kept whole" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define (build n acc) (if (= n 0) acc (build (- n 1) (cons n acc))))", &w);
    // 長い引数の irritant は、上限で切って `...` を付ける。メッセージは切らない。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(length (build 1000 0))", &w));
    const d = unplaced(interp.diagnostic());
    try std.testing.expect(std.mem.startsWith(u8, d, "wrong type of argument to length (1 2 3 4 5 "));
    try std.testing.expect(std.mem.endsWith(u8, d, "..."));
    try std.testing.expectEqual("wrong type of argument to length".len + shown_value_bytes + "...".len, d.len);
    // 条件でない値も同じである。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(raise (build 1000 '()))", &w));
    try std.testing.expectEqual(shown_value_bytes + "...".len, unplaced(interp.diagnostic()).len);
    // 上限にちょうど収まる値は切らない。
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(std.testing.allocator);
    try line.appendSlice(std.testing.allocator, "(raise '");
    try line.appendNTimes(std.testing.allocator, 'x', shown_value_bytes);
    try line.append(std.testing.allocator, ')');
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), line.items, &w));
    try std.testing.expectEqual(shown_value_bytes, unplaced(interp.diagnostic()).len);
    // 長いメッセージは切らない。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "a-rather-long-name-that-is-not-bound-to-anything-at-all-in-this-interpreter-and-goes-on-for-a-long-while-longer-than-the-bound-on-values", &w));
    try expectDiagnostic("unbound variable: a-rather-long-name-that-is-not-bound-to-anything-at-all-in-this-interpreter-and-goes-on-for-a-long-while-longer-than-the-bound-on-values", interp.diagnostic());
}

test "a description cut in the middle of a character is cut before the character" {
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // 値の部分は ` "` で始まるので、3バイトの文字が上限をまたぐ位置は、前に置く ASCII の
    // 文字の数で決まる。0 から 2 個で、文字のどのバイトでも切れる場合を通す。
    for (0..3) |pad| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(std.testing.allocator);
        try line.appendSlice(std.testing.allocator, "(car \"");
        try line.appendNTimes(std.testing.allocator, 'a', pad);
        for (0..60) |_| try line.appendSlice(std.testing.allocator, "あ");
        try line.appendSlice(std.testing.allocator, "\")");
        try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), line.items, &w));
        const d = unplaced(interp.diagnostic());
        try std.testing.expect(std.unicode.utf8ValidateSlice(d));
        try std.testing.expect(std.mem.endsWith(u8, d, "あ..."));
        // 落とすのは、切れた文字の書けた分(2バイトまで)だけである。
        try std.testing.expect(d.len + 2 >= "wrong type of argument to car".len + shown_value_bytes + "...".len);
    }
}

test "an error line that fits is written whole, and one that does not is cut short with ..." {
    var buf: [32]u8 = undefined;
    const xs: [330]u8 = @splat('x');
    // `error: ` と改行を足して 32 バイトに収まるのは、24 バイトのメッセージまでである。
    try std.testing.expectEqualStrings("error: short\n", errorLine(&buf, "short"));
    try std.testing.expectEqualStrings("error: xxxxxxxxxxxxxxxxxxxxxxxx\n", errorLine(&buf, xs[0..24]));
    // 1バイト溢れると、切って `...` を付ける。一行はバッファにちょうど収まる。
    try std.testing.expectEqualStrings("error: xxxxxxxxxxxxxxxxxxxxx...\n", errorLine(&buf, xs[0..25]));
    try std.testing.expectEqualStrings("error: xxxxxxxxxxxxxxxxxxxxx...\n", errorLine(&buf, &xs));
    try std.testing.expectEqualStrings("error: \n", errorLine(&buf, ""));
}

test "an error line cut in the middle of a character is cut before the character" {
    var buf: [32]u8 = undefined;
    // メッセージは 21 バイトまで残る。3バイトの文字が切れ目をまたぐ位置は、前に置く ASCII の
    // 文字の数で決まる。0 から 2 個で、文字のどのバイトでも切れる場合を通す。
    for (0..3) |pad| {
        var message: std.ArrayList(u8) = .empty;
        defer message.deinit(std.testing.allocator);
        try message.appendNTimes(std.testing.allocator, 'a', pad);
        for (0..20) |_| try message.appendSlice(std.testing.allocator, "あ");
        const line = errorLine(&buf, message.items);
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        try std.testing.expect(std.mem.endsWith(u8, line, "あ...\n"));
        try std.testing.expect(line.len <= buf.len);
        // 落とすのは、切れた文字の書けた分(2バイトまで)だけである。
        try std.testing.expect(line.len + 2 >= buf.len);
    }
}

/// The bytes `a` has given out and not been given back.
fn held(a: *const std.testing.FailingAllocator) usize {
    return a.allocated_bytes - a.freed_bytes;
}

/// Evaluates the application of a macro that never stops, in an interpreter
/// whose heap is held to `limit`, and checks that the line ends at the limit and
/// that the memory behind the interpreter and the scratch arena stays near the
/// limit.
/// 計上しないときは、同じ上限で数倍から10倍のメモリを使う。計上すると、上限の1割ほどの
/// 余りで済む(アリーナの区切りと、節点のアロケータの切り上げ)。
fn expectBoundedExpansion(definition: []const u8, use: []const u8, limit: usize) !void {
    var gpa: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var scratch_gpa: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(scratch_gpa.allocator());
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCoreWithOptions(gpa.allocator(), .{ .limit = limit, .min_threshold = @min(limit / 4, 1024 * 1024) });
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), definition, &w);
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), use, &w));
    try expectDiagnostic("heap limit exceeded", interp.diagnostic());
    const total = held(&gpa) + held(&scratch_gpa);
    if (total > limit + limit / 4) {
        std.debug.print("held {d} bytes against a limit of {d}\n", .{ total, limit });
        return error.TestUnexpectedResult;
    }
    // 展開の作業領域の計上は、行が終わったら戻る。次の行は、普通に評価される。
    try std.testing.expectEqual(0, interp.ctx.heap.external);
    try interp.evalPrint(arena.allocator(), "(+ 1 2)", &w);
    try std.testing.expectEqualStrings("3\n", w.buffered());
}

test "a macro that never stops ends at the limit of the heap, with the memory of the expansion counted" {
    try expectBoundedExpansion("(define-syntax f (syntax-rules () ((_) (f))))", "(f)", 1024 * 1024);
}

test "a macro that grows what it expands to ends at the limit of the heap" {
    try expectBoundedExpansion("(define-syntax f (syntax-rules () ((_ x ...) (f x ... x ...))))", "(f 1)", 1024 * 1024);
}

test "a macro that nests what it expands to ends at the limit of the heap" {
    try expectBoundedExpansion("(define-syntax f (syntax-rules () ((_ x) (f (g x)))))", "(f 1)", 1024 * 1024);
}

test "slow: a macro that never stops ends at the limit of the default heap" {
    try tier.slow();
    try expectBoundedExpansion("(define-syntax f (syntax-rules () ((_) (f))))", "(f)", heap.default_limit);
}

test "a form that does not stop ends at the step limit, and the next form runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.setStepLimit(1000);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(let loop () (loop))", &w));
    try expectDiagnostic("step limit exceeded", interp.diagnostic());
    // 残りは形式ごとに戻るので、上限に達した次の形式も、上限いっぱいまで走れる。
    try interp.evalPrint(arena.allocator(), "(+ 1 2)", &w);
    try std.testing.expectEqualStrings("3\n", w.buffered());
    try expectDiagnostic("", interp.diagnostic());
}

test "a handler does not catch the step limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    interp.setStepLimit(1000);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // 捕まえられる誤りにすると、(chibi test) の test のように誤りを捕まえて続ける式が止まらない。
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(guard (e (#t 'caught)) (let loop () (loop)))", &w));
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(with-exception-handler (lambda (e) 'caught) (lambda () (let loop () (loop))))", &w));
    // 送出を捕まえるたびに続けるループも止まる。ハンドラへの受け渡しで残りを戻すと、ここが止まらない。
    interp.setStepLimit(100000);
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(let loop () (guard (e (#t 0)) (car '())) (loop))", &w));
    try std.testing.expectEqualStrings("", w.buffered());
}

test "the step limit ends a form without calling the after of a dynamic-wind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define x 0)", &w);
    interp.setStepLimit(1000);
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(dynamic-wind (lambda () #f) (lambda () (let loop () (loop))) (lambda () (set! x 1)))", &w));
    // 打ち切りは巻き戻しを通らない(ADR-0044)。
    try interp.evalPrint(arena.allocator(), "x", &w);
    try std.testing.expectEqualStrings("0\n", w.buffered());
}

test "the step limit lets a form take exactly that many steps" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // `(+ 1 2)` は、今の機械で 8 歩かかる(周回を数えて確かめた)。上限がその数なら通り、
    // 1つ少なければ止まる。機械の周回の作りが変わってこの数が変われば、ここも直す。
    const steps_for_sum = 8;
    interp.setStepLimit(steps_for_sum);
    try interp.evalPrint(arena.allocator(), "(+ 1 2)", &w);
    try std.testing.expectEqualStrings("3\n", w.buffered());
    interp.setStepLimit(steps_for_sum - 1);
    try std.testing.expectError(error.StepLimit, interp.evalPrint(arena.allocator(), "(+ 1 2)", &w));
}

test "with no step limit, a long loop runs to its end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define (count n) (if (= n 0) 'done (count (- n 1))))", &w);
    // 既定は上限なしである。`(count 1000)` は1回あたり 20 歩ほどで、下で外す上限の 1000 歩を
    // 十分に超える。歩数に比例して時間がかかるので、大きい既定の上限まで見る 100 万回の版は
    // 層2に置く。上限ちょうどの境目は "the step limit lets a form take exactly that many steps" が見る。
    try interp.evalPrint(arena.allocator(), "(count 1000)", &w);
    try std.testing.expectEqualStrings("done\n", w.buffered());
    interp.setStepLimit(1000);
    interp.setStepLimit(null);
    try interp.evalPrint(arena.allocator(), "(count 1000)", &w);
    try std.testing.expectEqualStrings("done\ndone\n", w.buffered());
}

test "slow: with no step limit, a loop of a million calls runs to its end" {
    try tier.slow();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var interp: Interpreter = undefined;
    try interp.initCore(std.testing.allocator, .{});
    defer interp.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try interp.evalPrint(arena.allocator(), "(define (count n) (if (= n 0) 'done (count (- n 1)))) (count 1000000)", &w);
    try std.testing.expectEqualStrings("done\n", w.buffered());
}

test "lines that refer to unknown names do not leave a cell each after a collection, and a name code still refers to keeps its cell" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        try expectLinePrints(&interp, "(define (later) unknown-later)", "");
        interp.ctx.collectIdle();
        const cells = interp.ctx.heap.countOf(value.Cell);
        var buf: [48]u8 = undefined;
        for (0..50) |i| try expectLinePrints(&interp, std.fmt.bufPrint(&buf, "(if #f unknown-{d})", .{i}) catch unreachable, "");
        interp.ctx.collectIdle();
        // 行のコードは死んでいるので、未束縛のセルと名前は表から外れて回収される。
        try std.testing.expectEqual(cells, interp.ctx.heap.countOf(value.Cell));
        try std.testing.expect(interp.ctx.heap.symbols.lookup("unknown-7") == null);
        // 生きている手続きが指す名前は、表に残り、後の定義がそのセルに値を入れる。
        try expectLinePrints(&interp, "(define unknown-later 5) (later)", "5\n");
    }
}

test "an unbound cell that an exported macro makes in a loaded library goes once no code points at it" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        // マクロの出力の自由な名前は、ライブラリの最上位で解決される。定義を終えたライブラリの
        // 表にできる未束縛のセルも、指すコードが無くなれば外れる。名前そのものは、マクロの
        // 規則のデータが持つので残る。
        try expectLinePrints(&interp, "(define-library (t m) (export m) (import (sucheme core)) (begin (define-syntax m (syntax-rules () ((_) (if #f lib-only-unknown))))))", "");
        try expectLinePrints(&interp, "(import (t m)) (m)", "");
        const lib = interp.ctx.libraries.list.items[interp.ctx.libraries.list.items.len - 1];
        const table = interp.ctx.libraries.tableOf(lib);
        const id = interp.ctx.heap.symbols.lookup("lib-only-unknown").?;
        // ストレスモードでは、行の途中の GC が、もう外している。
        if (!stress) try std.testing.expect(table.lookup(id) != null);
        interp.ctx.collectIdle();
        try std.testing.expectEqual(null, table.lookup(id));
    }
}

test "a library still reports a name that only dead code of its body refers to, whenever the collections run" {
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try interp.initCoreWithOptions(std.testing.allocator, .{ .stress = stress });
        defer interp.deinit();
        try expectLineFails(&interp, "(define-library (t a) (export) (import (sucheme core)) (begin (if #f car-typo)) (begin (define y1 1) (define y2 2)))", "unbound identifier in library (t a): car-typo");
    }
}

/// The program text `text` with each `{s}` replaced by the path of `file` beneath `tree`, written
/// as a Scheme string literal.
/// Why: 一時のディレクトリの絶対パスは、Windows では `\` を含む。文字列のリテラルに
/// そのまま埋めると、エスケープとして読まれる。
fn withFileName(a: std.mem.Allocator, tree: *const resolve.Tree, file: []const u8, text: []const u8) ![]const u8 {
    var literal: std.Io.Writer.Allocating = .init(a);
    try literal.writer.writeByte('"');
    for ([_][]const u8{ tree.path, "/", file }) |part| for (part) |c| {
        if (c == '\\' or c == '"') try literal.writer.writeByte('\\');
        try literal.writer.writeByte(c);
    };
    try literal.writer.writeByte('"');
    return std.mem.replaceOwned(u8, a, text, "{s}", literal.written());
}

/// An interpreter of the standard environment that opens files, on the files beneath `tree`.
fn initWithFileTable(interp: *Interpreter, tree: *resolve.Tree, stress: bool) !void {
    try interp.initWithFiles(std.testing.allocator, .{ .stress = stress }, .{ .io = std.testing.io, .roots = &tree.roots });
}

test "load runs the forms of a file one at a time in the REPL's top level" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    // マクロを定義した形式のあとの形式が、そのマクロを使う。形式を1つずつ展開するので通る。
    try tree.write("x.scm", "(define a 1)\n(define-syntax twice (syntax-rules () ((_ e) (+ e e))))\n(define (f) (twice a))\n");
    // 途中の形式が誤りでも、それより前の形式は走り終えている。
    try tree.write("bad.scm", "(define c 5)\n(car 1)\n(define d 6)\n");
    // ファイルの中の include は、そのファイルを基準にする。
    try tree.write("sub/a.scm", "(include \"b.scm\")\n(define from-a (+ from-b 1))\n");
    try tree.write("sub/b.scm", "(define from-b 41)\n");
    // load の中の load は、作業ディレクトリ(最初の探索ルート)を基準にする。
    try tree.write("outer.scm", "(load \"x.scm\")\n(define outer (f))\n");
    try tree.write("empty.scm", "; 形式が無い\n");
    // 環境を省略すると、REPL の最上位で REPL の規則で走る。インポートした名前を定義し直せる
    // (ライブラリの規則なら断る)。
    try tree.write("shadow.scm", "(define list 7)\n");
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (scheme load))", "");
        try expectLinePrints(&interp, "(load \"x.scm\") (list a (f) (twice 10))", "(1 2 20)\n");
        try expectLineFails(&interp, "(load \"bad.scm\")", "wrong type of argument to car 1");
        try expectLinePrints(&interp, "c", "5\n");
        try expectLineFails(&interp, "d", "unbound variable: d");
        try expectLinePrints(&interp, "(load \"sub/a.scm\") from-a", "42\n");
        try expectLinePrints(&interp, "(load \"outer.scm\") outer", "2\n");
        try expectLinePrints(&interp, "(load \"empty.scm\") 'done", "done\n");
        try expectLinePrints(&interp, "(load \"shadow.scm\") list", "7\n");
    }
}

test "load runs a file in the environment it is given" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("expr.scm", "(display \"side\")\n(display (car '(1 2)))\n");
    try tree.write("def.scm", "(define a 1)\n");
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme load) (scheme eval))", "");
    try expectLinePrints(&interp, "(load \"expr.scm\" (environment '(scheme base) '(scheme write)))", "side1");
    // `environment` の指定子は変更できないので、定義は断る。
    try expectLineFails(&interp, "(load \"def.scm\" (environment '(scheme base)))", "bad define: cannot define a in an immutable environment");
    // import は式でも定義でもないので、ファイルの中でも断る。
    try tree.write("imp.scm", "(import (scheme base))\n");
    try expectLineFails(&interp, "(load \"imp.scm\")", "bad load: import and define-library are not expressions or definitions");
}

test "load from the body of a library reads beneath the working directory, not beside the library" {
    // Why: ライブラリの本体を走らせている間は、そのファイルが読んでいる最中のファイルとして
    // 載っている。`include` はそこを基準にするが、`load` は手続きなので、呼ばれる時機によらず
    // 作業ディレクトリを基準にする(docs/design/frontend.md)。
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("t/ll.sld", "(define-library (t ll) (export) (import (scheme base) (scheme load)) (begin (load \"a.scm\")))");
    try tree.write("a.scm", "(define which 'working-directory)\n");
    try tree.write("t/a.scm", "(define which 'beside-the-library)\n");
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (t ll)) which", "working-directory\n");
    }
}

test "load refuses a name outside the roots and a file it cannot open with a file error" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("unreadable.scm", "(define x");
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme load))", "");
    // `sub` はディレクトリを指す名前で、これも `file-error` になる(文言は `no such file`。
    // `include` と同じ既存の振る舞い)。
    try tree.write("sub/x.scm", "1\n");
    const cases = [_][]const u8{ "../x.scm", "/etc/passwd", "nope.scm", "", "sub" };
    for (cases) |file_name| {
        var buf: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "(guard (e ((file-error? e) 'file-error)) (load \"{s}\"))", .{file_name});
        try expectLinePrints(&interp, line, "file-error\n");
    }
    // 読めないデータは、ファイル名を添えた誤りで、ファイルの誤りではない。
    try expectLineFails(&interp, "(load \"unreadable.scm\")", "cannot load unreadable.scm: unexpected end of input");
}

test "a file that loads itself in tail position runs in constant space" {
    // Why: 最後の形式は `load` の継続で走るので、自分を読み直す末尾のループは、継続も
    // ヒープも伸びない。読んだデータの位置を記録すると、トップレベルフォームの間の作業表が
    // データを GC のルートにして、読んだ量に比例して伸びた(`Machine.startLoad`)。
    // 上限を小さくして、比例して伸びれば上限に当たる回数を回す。
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("cnt.scm", "(set! n (+ n 1))\n(if (< n limit) (load \"cnt.scm\") n)\n");
    var interp: Interpreter = undefined;
    try interp.initWithFiles(std.testing.allocator, .{ .limit = 2 * 1024 * 1024 }, .{ .io = std.testing.io, .roots = &tree.roots });
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme load)) (define n 0) (define limit 3000)", "");
    try expectLinePrints(&interp, "(load \"cnt.scm\")", "3000\n");
}

test "a file written with with-output-to-file is read back with call-with-input-file" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, stress);
        defer interp.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try expectLinePrints(&interp, try withFileName(a, &tree, "out.txt", "(import (scheme file) (scheme write)) (with-output-to-file {s} (lambda () (write (list 1 \"two\" #\\3)) (newline) 'done))"), "done\n");
        try expectLinePrints(&interp, try withFileName(a, &tree, "out.txt", "(call-with-input-file {s} (lambda (p) (list (read-line p) (read-char p))))"), "(\"(1 \\\"two\\\" #\\\\3)\" #<eof>)\n");
        // バッファ(`file_buffer_size`)の2倍を超える出力は、バッファを2回満たして書き出され、
        // 読むときは、バッファを2回足す。ストレスモードはステップごとに回収するので、規模は
        // 境目を越える最小に近く保つ。
        try expectLinePrints(&interp, try withFileName(a, &tree, "long.txt", "(call-with-output-file {s} (lambda (p) (let loop ((i 0)) (if (< i 900) (begin (write-string \"0123456789\" p) (loop (+ i 1)))))))"), "");
        try expectLinePrints(&interp, try withFileName(a, &tree, "long.txt", "(call-with-input-file {s} (lambda (p) (let loop ((n 0)) (if (eof-object? (read-char p)) n (loop (+ n 1))))))"), "9000\n");
    }
}

test "a binary file holds the bytes written to it, and file-exists? and delete-file see it" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLinePrints(&interp, "(import (scheme file))", "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(file-exists? {s})"), "#f\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(let ((p (open-binary-output-file {s}))) (write-bytevector (bytevector 0 255 10) p) (close-port p))"), "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(file-exists? {s})"), "#t\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(let ((p (open-binary-input-file {s}))) (let ((b (read-bytevector 10 p))) (close-port p) (list b (binary-port? p))))"), "(#u8(0 255 10) #t)\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(delete-file {s})"), "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(file-exists? {s})"), "#f\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(guard (c ((file-error? c) 'gone)) (delete-file {s}))"), "gone\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "b.bin", "(guard (c ((file-error? c) 'missing)) (open-input-file {s}))"), "missing\n");
    // 開けなかったファイルの名前は、条件の irritant である。
    try expectLineFails(&interp, try withFileName(a, &tree, "none/x.txt", "(open-output-file {s})"), try withFileName(a, &tree, "none/x.txt", "file operation failed in open-output-file {s}"));
}

test "a file port that nothing reaches is written out and closed when it is collected, and at the end" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // ストレスモードは、ステップごとに回収する。次の行の評価の前に、ポートは回収される。
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, true);
        defer interp.deinit();
        try expectLinePrints(&interp, try withFileName(a, &tree, "lost.txt", "(import (scheme file)) (write-string \"abc\" (open-output-file {s})) 'ok"), "ok\n");
        try expectLinePrints(&interp, try withFileName(a, &tree, "lost.txt", "(call-with-input-file {s} (lambda (p) (read-string 10 p)))"), "\"abc\"\n");
        var open: usize = 0;
        for (interp.ctx.file_table.?.slots.items) |slot| open += @intFromBool(slot != null);
        try std.testing.expectEqual(0, open);
        try expectLinePrints(&interp, try withFileName(a, &tree, "kept.txt", "(define kept (open-output-file {s})) (write-string \"xyz\" kept)"), "");
    }
    // 解放のときに開いていたポートも、書き出して閉じる。
    const kept = try tree.tmp.dir.readFileAlloc(std.testing.io, "kept.txt", a, .unlimited);
    try std.testing.expectEqualStrings("xyz", kept);
}

/// The table of an interpreter, made to run out of descriptors once `limit` files
/// are open, for the tests of opening a file again after a collection.
const ScarceFiles = struct {
    inner: heap.Heap.FileHost,
    table: *platform.FileTable,
    limit: usize,
    refused: usize = 0,

    fn install(self: *ScarceFiles, interp: *Interpreter) void {
        self.inner = interp.ctx.heap.files.?;
        self.table = interp.ctx.file_table.?;
        var h = self.inner;
        h.context = self;
        h.open = open;
        h.read = read;
        h.write = write;
        h.close = close;
        h.delete = delete;
        h.exists = exists;
        interp.ctx.heap.files = h;
    }

    fn of(ctx_ptr: *anyopaque) *ScarceFiles {
        return @ptrCast(@alignCast(ctx_ptr));
    }

    fn open(ctx_ptr: *anyopaque, path: []const u8, direction: value.Port.Direction) error{ Exhausted, Refused, OutOfMemory }!u32 {
        const self = of(ctx_ptr);
        var open_count: usize = 0;
        for (self.table.slots.items) |slot| open_count += @intFromBool(slot != null);
        if (open_count >= self.limit) {
            self.refused += 1;
            return error.Exhausted;
        }
        return self.inner.open(self.inner.context, path, direction);
    }

    fn read(ctx_ptr: *anyopaque, id: u32, buffer: []u8) error{Io}!usize {
        return of(ctx_ptr).inner.read(of(ctx_ptr).inner.context, id, buffer);
    }

    fn write(ctx_ptr: *anyopaque, id: u32, bytes: []const u8) error{Io}!void {
        return of(ctx_ptr).inner.write(of(ctx_ptr).inner.context, id, bytes);
    }

    fn close(ctx_ptr: *anyopaque, id: u32) void {
        of(ctx_ptr).inner.close(of(ctx_ptr).inner.context, id);
    }

    fn delete(ctx_ptr: *anyopaque, path: []const u8) error{Refused}!void {
        return of(ctx_ptr).inner.delete(of(ctx_ptr).inner.context, path);
    }

    fn exists(ctx_ptr: *anyopaque, path: []const u8) bool {
        return of(ctx_ptr).inner.exists(of(ctx_ptr).inner.context, path);
    }
};

test "a file is opened again after a collection when the system has run out of descriptors" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    var scarce: ScarceFiles = .{ .inner = undefined, .table = undefined, .limit = 2 };
    scarce.install(&interp);
    try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", "(import (scheme file)) (call-with-output-file {s} (lambda (p) (write-string \"a\" p)))"), "");
    // 開いたまま手放したポートは、回収で閉じられ、記述子が空く。上限を超えて開き続けられる。
    const before = interp.ctx.heap.collections;
    try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", "(let loop ((i 0)) (if (< i 10) (begin (open-input-file {s}) (loop (+ i 1))) 'opened))"), "opened\n");
    try std.testing.expect(scarce.refused > 0);
    try std.testing.expect(interp.ctx.heap.collections - before >= scarce.refused);
    // 開いたポートがすべて届くところにあれば、回収しても空かない。呼び直しは1回だけで、
    // そのあとは file-error である。
    try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", "(define kept (list (open-input-file {s}) (open-input-file {s})))"), "");
    // 1回目の試みと、回収のあとの呼び直しの、2回だけ断られる。
    scarce.refused = 0;
    const collections = interp.ctx.heap.collections;
    try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", "(guard (c ((file-error? c) (error-object-message c))) (open-binary-input-file {s}))"), "\"file operation failed in open-binary-input-file\"\n");
    try std.testing.expectEqual(2, scarce.refused);
    try std.testing.expect(interp.ctx.heap.collections > collections);
    // 呼び直しの印は、次の呼び出しに残らない。
    try expectLinePrints(&interp, "(close-port (car kept)) (input-port? (open-input-string \"\"))", "#t\n");
    try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", "(input-port-open? (open-input-file {s}))"), "#t\n");
}

test "an output file is emptied when it is opened, and flush-output-port writes what its port holds" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme file))", "");
    // 長い中身のあとに短く書くと、後ろは残らない。
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-output-file {s} (lambda (p) (write-string \"long contents\" p)))"), "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-output-file {s} (lambda (p) (write-string \"short\" p)))"), "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-input-file {s} (lambda (p) (read-string 100 p)))"), "\"short\"\n");
    // 開いたままのポートの中身は、書き出すまでファイルに無い。
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(define out (open-output-file {s})) (write-string \"abc\" out)"), "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-input-file {s} (lambda (p) (eof-object? (read-char p))))"), "#t\n");
    try expectLinePrints(&interp, "(flush-output-port out)", "");
    try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-input-file {s} (lambda (p) (read-string 100 p)))"), "\"abc\"\n");
    try expectLinePrints(&interp, "(close-port out)", "");
}

test "closing a file port whose output cannot be written is a file error, and closes the port" {
    // Why: 書き出しが必ず失敗するファイルは、Linux の /dev/full である(書き込みが ENOSPC になる)。
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme file)) (define full (open-output-file \"/dev/full\")) (write-string \"a\" full)", "");
    try expectLinePrints(&interp, "(guard (c ((file-error? c) (error-object-message c))) (close-port full))", "\"file operation failed in close-port\"\n");
    try expectLinePrints(&interp, "(output-port-open? full)", "#f\n");
    // バッファより大きい書き込みは、閉じる前に失敗する。
    try expectLinePrints(&interp, "(define full2 (open-output-file \"/dev/full\")) (guard (c ((file-error? c) 'file)) (write-string (make-string 5000 #\\a) full2))", "file\n");
}

test "reading a file whose characters cross the end of the port's buffer, or are not UTF-8, keeps the characters whole" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // バッファ(`file_buffer_size`)の境目で、3バイトの文字「あ」が分かれる。
    const size = @import("prim/port.zig").file_buffer_size;
    const split = try a.alloc(u8, size - 2 + "あいう".len);
    @memset(split[0 .. size - 2], 'a');
    @memcpy(split[size - 2 ..], "あいう");
    try tree.write("split.txt", split);
    // 続きのバイトでない後続が、文字の途中に来る。
    try tree.write("bad.txt", &.{ 97, 255, 98 });
    // バイナリのファイルは、バッファより長い 5000 バイトにする。
    comptime std.debug.assert(size < 5000);
    const bytes = try a.alloc(u8, 5000);
    for (bytes, 0..) |*b, i| b.* = @truncate(i);
    try tree.write("bytes.bin", bytes);
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (scheme file))", "");
        // 文字の数は、`a` が size - 2 個と「あいう」の3つである。
        const count = try std.fmt.allocPrint(a, "({d} #t)\n", .{size + 1});
        const tail = try std.fmt.allocPrint(a, "(substring s {d} {d})", .{ size - 2, size + 1 });
        try expectLinePrints(&interp, try withFileName(a, &tree, "split.txt", try std.mem.concat(a, u8, &.{ "(let ((s (call-with-input-file {s} (lambda (p) (read-string 100000 p))))) (list (string-length s) (equal? ", tail, " \"あいう\")))" })), count);
        try expectLinePrints(&interp, try withFileName(a, &tree, "split.txt", try std.mem.concat(a, u8, &.{ "(let ((s (call-with-input-file {s} read-line))) (list (string-length s) (equal? ", tail, " \"あいう\")))" })), count);
        try expectLinePrints(&interp, try withFileName(a, &tree, "split.txt", "(call-with-input-file {s} (lambda (p) (let loop ((n 0) (last #f)) (let ((c (read-char p))) (if (eof-object? c) (list n (eqv? last #\\う)) (loop (+ n 1) c))))))"), count);
        // 境目の直前まで読むと、次の文字は、読み足してから覗ける。
        const before = try std.fmt.allocPrint(a, "(call-with-input-file {{s}} (lambda (p) (read-string {d} p) (list (char-ready? p) (eqv? (peek-char p) #\\あ) (eqv? (read-char p) #\\あ))))", .{size - 2});
        try expectLinePrints(&interp, try withFileName(a, &tree, "split.txt", before), "(#t #t #t)\n");
        // 読めないバイトは、1バイトずつ U+FFFD になる。
        try expectLinePrints(&interp, try withFileName(a, &tree, "bad.txt", "(equal? (call-with-input-file {s} read-line) (string #\\a (integer->char #xFFFD) #\\b))"), "#t\n");
        try expectLinePrints(&interp, try withFileName(a, &tree, "bad.txt", "(equal? (call-with-input-file {s} (lambda (p) (read-string 10 p))) (string #\\a (integer->char #xFFFD) #\\b))"), "#t\n");
        // バイナリのポートも、バッファを越えて読み足す。
        try expectLinePrints(&interp, try withFileName(a, &tree, "bytes.bin", "(call-with-port (open-binary-input-file {s}) (lambda (p) (let ((b (read-bytevector 100000 p))) (list (bytevector-length b) (bytevector-u8-ref b 4999) (eof-object? (read-u8 p))))))"), "(5000 135 #t)\n");
        try expectLinePrints(&interp, try withFileName(a, &tree, "bytes.bin", "(let ((b (make-bytevector 6000 0))) (call-with-port (open-binary-input-file {s}) (lambda (p) (list (read-bytevector! b p) (bytevector-u8-ref b 4999) (read-bytevector! b p)))))"), "(5000 135 #<eof>)\n");
    }
}

/// A file to read and what reading it with `check` prints, for the table of reads
/// across the end of a port's buffer.
const BoundaryCase = struct {
    /// What the file holds, made from the offset `n`, which falls on or next to an end
    /// of the buffer.
    contents: *const fn (a: std.mem.Allocator, n: usize) anyerror![]const u8,
    /// The program, in which `{s}` names the file.
    check: []const u8,
    /// What `check` prints, made from `n`.
    expected: *const fn (a: std.mem.Allocator, n: usize) anyerror![]const u8,
};

fn repeated(a: std.mem.Allocator, n: usize, tail: []const u8) ![]const u8 {
    const out = try a.alloc(u8, n + tail.len);
    @memset(out[0..n], 'a');
    @memcpy(out[n..], tail);
    return out;
}

const boundary_cases = [_]BoundaryCase{
    // 行の終わりが、境目の前後にある。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n, "\nnext\n");
            }
        }.f,
        .check = "(call-with-input-file {s} (lambda (p) (let* ((x (read-line p)) (y (read-line p))) (list (string-length x) y (eof-object? (read-line p))))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "({d} \"next\" #t)\n", .{n});
            }
        }.f,
    },
    // 復帰と改行の組が、境目で分かれうる。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n, "\r\nnext\n");
            }
        }.f,
        .check = "(call-with-input-file {s} (lambda (p) (let* ((x (read-line p)) (y (read-line p))) (list (string-length x) y (eof-object? (read-line p))))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "({d} \"next\" #t)\n", .{n});
            }
        }.f,
    },
    // 3バイトの文字が、境目で分かれうる。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n - 1, "あ\n");
            }
        }.f,
        .check = "(call-with-input-file {s} (lambda (p) (let ((x (read-line p))) (list (string-length x) (eqv? (string-ref x (- (string-length x) 1)) #\\あ)))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "({d} #t)\n", .{n});
            }
        }.f,
    },
    // 読めないバイトは、境目の前後でも U+FFFD になる。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n, "\xffb\n");
            }
        }.f,
        .check = "(call-with-input-file {s} (lambda (p) (let ((x (read-line p))) (list (string-length x) (char->integer (string-ref x (- (string-length x) 2)))))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "({d} 65533)\n", .{n + 2});
            }
        }.f,
    },
    // `read-string` は、終わりまでにある分を返し、そのあとは EOF である。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n, "");
            }
        }.f,
        .check = "(call-with-input-file {s} (lambda (p) (let* ((x (read-string 3 p)) (y (read-string 100000 p))) (list (string-length x) (string-length y) (eof-object? (read-string 1 p))))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "(3 {d} #t)\n", .{n - 3});
            }
        }.f,
    },
    // `read-bytevector` と `read-bytevector!` も同じである。
    .{
        .contents = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return repeated(a, n, "");
            }
        }.f,
        .check = "(call-with-port (open-binary-input-file {s}) (lambda (p) (let* ((x (read-bytevector 3 p)) (b (make-bytevector 100000 0)) (y (read-bytevector! b p))) (list (bytevector-length x) y (eof-object? (read-bytevector 1 p))))))",
        .expected = struct {
            fn f(a: std.mem.Allocator, n: usize) ![]const u8 {
                return std.fmt.allocPrint(a, "(3 {d} #t)\n", .{n - 3});
            }
        }.f,
    },
};

test "reads that cross an end of a file port's buffer give what the file holds" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme file))", "");
    const size = @import("prim/port.zig").file_buffer_size;
    for ([_]usize{ size - 1, size, size + 1, 2 * size, 2 * size + 1 }) |n| {
        for (boundary_cases) |c| {
            try tree.write("b.txt", try c.contents(a, n));
            const expected = try c.expected(a, n);
            const line = try withFileName(a, &tree, "b.txt", c.check);
            expectLinePrints(&interp, line, expected) catch |e| {
                std.debug.print("at offset {d}: {s}\n", .{ n, c.check });
                return e;
            };
        }
    }
    // 行の長さがバッファを割り切らないとき、どの行も割れない。
    var lines: std.ArrayList(u8) = .empty;
    for (0..100) |_| try lines.appendSlice(a, try repeated(a, 79, "\n"));
    try tree.write("lines.txt", lines.items);
    try expectLinePrints(&interp, try withFileName(a, &tree, "lines.txt", "(call-with-input-file {s} (lambda (p) (let loop ((n 0) (bad 0)) (let ((x (read-line p))) (if (eof-object? x) (list n bad) (loop (+ n 1) (if (= (string-length x) 79) bad (+ bad 1))))))))"), "(100 0)\n");
}

/// `n` spaces followed by `tail`.
fn spaced(a: std.mem.Allocator, n: usize, tail: []const u8) ![]const u8 {
    const out = try a.alloc(u8, n + tail.len);
    @memset(out[0..n], ' ');
    @memcpy(out[n..], tail);
    return out;
}

test "read takes the data of a file across the end of the port's buffer" {
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const size = @import("prim/port.zig").file_buffer_size;
    for ([_]bool{ false, true }) |stress| {
        var interp: Interpreter = undefined;
        try initWithFileTable(&interp, &tree, stress);
        defer interp.deinit();
        try expectLinePrints(&interp, "(import (scheme file) (scheme read))", "");
        const all = "(call-with-input-file {s} (lambda (p) (let loop ((acc '())) (let ((x (read p))) (if (eof-object? x) (reverse acc) (loop (cons x acc)))))))";
        // 識別子、多バイトの識別子、文字列、リストが、それぞれ境目をまたぐ。
        for ([_]usize{ size - 3, size - 1, size, size + 1 }) |n| {
            try tree.write("r.txt", try spaced(a, n, "abcdef λμν \"string\" (1 2 3) end"));
            try expectLinePrints(&interp, try withFileName(a, &tree, "r.txt", all), "(abcdef λμν \"string\" (1 2 3) end)\n");
        }
        // `#` で始まるトークンは、切れると `Incomplete` でなく、ほかの構文の誤りになりうる。
        // 満杯のバッファの終わりで切れても、読み足して読み直す。
        const hashed = "#t #true #(1) #x1F #u8(1) #e1.5 #\\x41 #\\newline";
        const hashed_out = "(#t #t #(1) 31 #u8(1) 3/2 #\\A #\\newline)\n";
        for (0..12) |shift| {
            try tree.write("h.txt", try spaced(a, size - 1 - shift, hashed));
            try expectLinePrints(&interp, try withFileName(a, &tree, "h.txt", all), hashed_out);
        }
        // 多バイト文字が、バッファの終わりで割れる。2バイトの `λ` は size - 2 個の空白のあとで、
        // 3バイトの `あ` は size - 3 個と size - 2 個の空白のあとで割れる。size - 1 個は割れない対照。
        for ([_]struct { usize, []const u8, []const u8 }{
            .{ size - 2, "(λ 1)", "((λ 1))\n" },
            .{ size - 1, "(λ 1)", "((λ 1))\n" },
            .{ size - 3, "(あ 1)", "((あ 1))\n" },
            .{ size - 2, "(あ 1)", "((あ 1))\n" },
        }) |c| {
            try tree.write("m.txt", try spaced(a, c[0], c[1]));
            try expectLinePrints(&interp, try withFileName(a, &tree, "m.txt", all), c[2]);
        }
        // ファイルが文字の途中で終わるときも、読めないバイトと同じく `read-error` である。
        const twice = "(call-with-input-file {s} (lambda (p) (let ((x (guard (c ((read-error? c) (error-object-message c))) (read p)))) (list x (guard (c ((read-error? c) (error-object-message c))) (read p))))))";
        try tree.write("e1.txt", "abc\xe3\x81");
        try expectLinePrints(&interp, try withFileName(a, &tree, "e1.txt", twice), "(\"invalid UTF-8 input in read\" \"invalid UTF-8 input in read\")\n");
        try tree.write("e2.txt", "(a) \xc3\xa9\xe3\x81");
        try expectLinePrints(&interp, try withFileName(a, &tree, "e2.txt", twice), "((a) \"invalid UTF-8 input in read\")\n");
        try tree.write("e3.txt", "(a \xe3");
        try expectLinePrints(&interp, try withFileName(a, &tree, "e3.txt", twice), "(\"invalid UTF-8 input in read\" \"invalid UTF-8 input in read\")\n");
        try tree.write("e4.txt", "(a)\xe3");
        try expectLinePrints(&interp, try withFileName(a, &tree, "e4.txt", twice), "((a) \"invalid UTF-8 input in read\")\n");
        // 行をまたぐブロックコメントは、境目の前後でも、1つの空白である。
        for ([_]usize{ size - 6, size - 3, size }) |n| {
            try tree.write("b.txt", try spaced(a, n, "#| a\n b |# x"));
            try expectLinePrints(&interp, try withFileName(a, &tree, "b.txt", all), "(x)\n");
        }
        // コメントと空白だけで手元が尽きても、続きのデータを読む。
        try tree.write("c.txt", try std.mem.concat(a, u8, &.{ "; comment\n", try spaced(a, size, "\nlast") }));
        try expectLinePrints(&interp, try withFileName(a, &tree, "c.txt", all), "(last)\n");
        // 1行がバッファより長い行コメントと、バッファの数倍の長さのデータは、バッファを伸ばして
        // 読む(suchi/sucheme-zig#230 の決定)。読んだあとのデータも続けて読める。
        const long_comment = try a.alloc(u8, 2 * size);
        @memset(long_comment, 'x');
        long_comment[0] = ';';
        try tree.write("lc.txt", try std.mem.concat(a, u8, &.{ long_comment, "\nafter" }));
        try expectLinePrints(&interp, try withFileName(a, &tree, "lc.txt", all), "(after)\n");
        var list: std.ArrayList(u8) = .empty;
        try list.append(a, '(');
        for (0..3 * size / 5) |i| try list.print(a, "{d:0>4} ", .{i % 10000});
        try list.appendSlice(a, ") tail");
        try tree.write("ld.txt", list.items);
        const count = try std.fmt.allocPrint(a, "({d} tail)\n", .{3 * size / 5});
        try expectLinePrints(&interp, try withFileName(a, &tree, "ld.txt", "(call-with-input-file {s} (lambda (p) (let* ((x (read p)) (y (read p))) (list (length x) y))))"), count);
        // 空白とコメントだけの残りは、EOF を返すときに読み終えたことになり、続く文字の読みも EOF である。
        try tree.write("s.txt", "  ; c\n");
        try expectLinePrints(&interp, try withFileName(a, &tree, "s.txt", "(call-with-input-file {s} (lambda (p) (let ((x (read p))) (list (eof-object? x) (eof-object? (read-char p))))))"), "(#t #t)\n");
        // `#!fold-case` は、ファイルのポートでも次の `read` に残る。
        try tree.write("f.txt", "#!fold-case ABC\nDEF");
        try expectLinePrints(&interp, try withFileName(a, &tree, "f.txt", all), "(abc def)\n");
        // 読めないバイトは、データがそこに掛かったときに `read-error` になる。その前のデータは読める。
        try tree.write("u.txt", "(a) \xff b");
        try expectLinePrints(&interp, try withFileName(a, &tree, "u.txt", "(call-with-input-file {s} (lambda (p) (let ((x (read p))) (list x (guard (c ((read-error? c) (error-object-message c))) (read p))))))"), "((a) \"invalid UTF-8 input in read\")\n");
        try tree.write("t.txt", "ab\xffc");
        try expectLinePrints(&interp, try withFileName(a, &tree, "t.txt", "(call-with-input-file {s} (lambda (p) (guard (c ((read-error? c) 'read)) (read p))))"), "read\n");
        // 閉じていないリストは、ファイルの終わりで `read-error` になる。
        try tree.write("i.txt", "(1 2");
        try expectLinePrints(&interp, try withFileName(a, &tree, "i.txt", "(call-with-input-file {s} (lambda (p) (guard (c ((read-error? c) (error-object-message c))) (read p))))"), "\"unexpected end of input in read\"\n");
    }
}

test "slow: read takes a datum many times longer than the buffer of a file port" {
    try tier.slow();
    var tree: resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Why: バッファを倍ずつ伸ばすので、読み直しはデータの長さの対数の回数で済む。数メガバイトの
    // データで、読み直しの回数が長さに比例しない(倍に伸ばさない形に戻ると、この規模で遅くなる)
    // ことと、伸ばしたバッファでも正しく読めることを見る。縮小版は、バッファの数倍のデータで
    // 層1 にある("read takes the data of a file across the end of the port's buffer")。
    const n = 1 << 19;
    var list: std.ArrayList(u8) = .empty;
    try list.append(a, '(');
    for (0..n) |i| try list.print(a, "{d} ", .{i % 1000});
    try list.appendSlice(a, ") tail");
    try tree.write("big.txt", list.items);
    var interp: Interpreter = undefined;
    try initWithFileTable(&interp, &tree, false);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme file) (scheme read))", "");
    const expected = try std.fmt.allocPrint(a, "({d} tail)\n", .{n});
    try expectLinePrints(&interp, try withFileName(a, &tree, "big.txt", "(call-with-input-file {s} (lambda (p) (let* ((x (read p)) (y (read p))) (list (length x) y))))"), expected);
}

test "slow: reading many small data from one large string port costs in proportion to their number" {
    try tier.slow();
    // Why: `read` が呼ぶたびに手元の全体を検査していたとき、この規模では数分かかった(5l の
    // 査読で見つかった)。今は、読んだ分に比例する。
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    try expectLinePrints(&interp, "(import (scheme read))", "");
    try expectLinePrints(&interp, "(define (make-input n) (let ((p (open-output-string))) (let loop ((i 0)) (if (< i n) (begin (write-string \"(a 1) \" p) (loop (+ i 1))))) (get-output-string p)))", "");
    try expectLinePrints(&interp, "(let ((p (open-input-string (make-input 100000)))) (let loop ((k 0)) (if (eof-object? (read p)) k (loop (+ k 1)))))", "100000\n");
}

test "evalPrint writes the error port to console_err while it runs, and puts back the writer that was there" {
    var interp: Interpreter = undefined;
    try interp.init(std.testing.allocator);
    defer interp.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [64]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    // 呼ぶ前から置いてある書き手(入れ子の呼び出しの外側にあたる)。実行の間は使わず、戻すと元に戻る。
    var outer_buf: [64]u8 = undefined;
    var outer: std.Io.Writer = .fixed(&outer_buf);
    interp.ctx.console.error_sink = &outer;
    interp.console_err = &err;
    try interp.evalPrint(arena.allocator(), "(write-string \"E\" (current-error-port)) 1", &out);
    try std.testing.expectEqualStrings("1\n", out.buffered());
    try std.testing.expectEqualStrings("E", err.buffered());
    try std.testing.expectEqualStrings("", outer.buffered());
    try std.testing.expectEqual(@as(?*std.Io.Writer, &outer), interp.ctx.console.error_sink);
    // 誤りで終わる行でも戻す。
    try std.testing.expectError(error.Raised, interp.evalPrint(arena.allocator(), "(write-string \"F\" (current-error-port)) (car 1)", &out));
    try std.testing.expectEqualStrings("EF", err.buffered());
    try std.testing.expectEqual(@as(?*std.Io.Writer, &outer), interp.ctx.console.error_sink);
    // `console_err` が無ければ、標準エラーへの書き込みも結果と同じ書き手に並ぶ。
    interp.console_err = null;
    try interp.evalPrint(arena.allocator(), "(write-string \"G\" (current-error-port)) 2", &out);
    try std.testing.expectEqualStrings("1\nG2\n", out.buffered());
    try std.testing.expectEqualStrings("", outer.buffered());
    try std.testing.expectEqual(@as(?*std.Io.Writer, &outer), interp.ctx.console.error_sink);
}

/// How long the place a description starts with is, `[<file>:]<line>:<column>: `, or 0
/// when it does not start with one.
fn placeLength(description: []const u8) usize {
    const end = std.mem.indexOf(u8, description, ": ") orelse return 0;
    const head = description[0..end];
    const column_at = std.mem.lastIndexOfScalar(u8, head, ':') orelse return 0;
    _ = std.fmt.parseInt(u32, head[column_at + 1 ..], 10) catch return 0;
    const rest = head[0..column_at];
    const line = if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| rest[i + 1 ..] else rest;
    _ = std.fmt.parseInt(u32, line, 10) catch return 0;
    return end + 2;
}

/// `description` without the place it starts with.
fn unplaced(description: []const u8) []const u8 {
    return description[placeLength(description)..];
}

/// Expects `found`, a description, to be `expected`. An `expected` that starts with no place
/// is compared with `found` after its place.
/// Why: ほとんどのテストは誤りの種類を見る。位置は、位置を書いた期待が固定する(ADR-0054)。
fn expectDiagnostic(expected: []const u8, found: []const u8) !void {
    const shown = if (placeLength(expected) != 0) found else unplaced(found);
    try std.testing.expectEqualStrings(expected, shown);
}
