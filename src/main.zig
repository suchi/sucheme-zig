//! Native entry point.
//!
//! この doc コメントがコマンドラインと終了ステータスの契約である。
//! AGENTS.md と段階の計画書は、これを書き写さずに参照する。
//!
//! | 引数 | 振る舞い | 終了ステータス |
//! | --- | --- | --- |
//! | `--version` | 名前とバージョンを stdout に出す | 0 |
//! | `--help`, `-h` | 使い方を stdout に出す | 0 |
//! | 未知のオプション(2文字以上で `-` から始まるもの) | stderr にその名前を出す | 64 |
//! | `-I` が最後の引数で、ディレクトリが続かない | stderr にそのオプションの名前を出す | 64 |
//! | なし、または `-I <dir>` だけ(繰り返せる) | stdin が尽きるまで REPL を走らせる | 0 |
//! | `--tui`(`-I <dir>` が前後にあってもよい) | 端末の画面を履歴の欄と入力欄に分けて、REPL を走らせる(下の「全画面の REPL」)。入力が尽きたか、`exit` で終わる | 0 か、`exit` の引数から決まる値の下位8ビット |
//! | `--tui` で、stdin か stdout が端末でない | stderr に `error: --tui needs a terminal on standard input and output` を出す。普通の REPL にはしない | 69 |
//! | `--tui <file>`(`-I <dir>` は、`--tui` の前後に置けるが、ファイルより前に限る。ファイルは `--tui` より後ろ) | ファイルを上の編集の欄に開き、その下に履歴の欄と入力欄を置いて、REPL を走らせる(下の「全画面の REPL」)。ファイルが無ければ、空で開き、保存で作る | 上の `--tui` の行と同じ |
//! | 同上で、ファイルを開けない・読めない・1 MiB を超える・UTF-8 でない・行の終わりが LF と CR LF で混ざる・LF の続かない CR がある | 画面を出さずに、stderr に `error: cannot read <file>: ` と理由を出す | 66 |
//! | 同上で、ファイルの後ろに引数が続く | stderr に、`--tui` がファイルの後ろに何も取らないことを出す | 64 |
//! | `<file>`(`-I <dir>` が前にあってもよい) | ファイルのプログラムを最後まで実行する | 0 |
//! | 同上で、実行時エラーが起きた | stderr に `error: ` と説明を出して、そこで止める。プログラムの出力も stdout に書けなければ、続けて `error: cannot write to standard output` を出す | 1 |
//! | 同上で、プログラムの出力を stdout に書けない(閉じている、満杯、パイプの先が閉じた) | stderr に `error: cannot write to standard output` を出して、そこで止める | 74 |
//! | 同上で、ファイルを開けない・読めない・大きすぎる | stderr に `cannot read <file>: ` と理由を出す | 66 |
//! | 同上で、プログラムが `exit` か `emergency-exit` を呼んだ | プログラムの出力を書き出して、そこで止める(`exit` は `dynamic-wind` の `after` を呼んでから) | `exit` の引数から決まる値(docs/design/platform-and-web.md の表)の下位8ビット |
//! | `<file>` の後ろに引数が続く | 引数を、`-` で始まるものも含めて、プログラムへの引数として `(command-line)` に渡し、ファイルのプログラムを実行する | 上の行と同じ |
//! | `-`(`-I <dir>` が前にあってもよい) | 標準入力の全体を入力の終わりまで読んでから、それをプログラムとして、`<file>` と同じ規則で最後まで実行する。実行時エラー、標準出力に書けないこと、`exit` は、上の `<file>` の各行と同じである | 上の `<file>` の各行と同じ |
//! | 同上で、標準入力を読めない・1 MiB を超える | stderr に `error: cannot read <stdin>: ` と理由を出す | 66 |
//! | `-` の後ろに引数が続く | `<file>` の後ろと同じく、`-` で始まるものも含めて、プログラムへの引数として `(command-line)` に渡す | 上の `-` の行と同じ |
//! | `<file>` かプログラムへの引数、または `--tui <file>` のファイルの名前が UTF-8 でない | stderr に、何番目の引数かを出す | 64 |
//! | `--tui` のあとの最初の名前が `-` | stderr に、`--tui` が標準入力の端末を使うので、そこからプログラムを読めないことを出す。端末の検査(上の 69 の行)より先に断る | 64 |
//!
//! 要求を決める最初の引数が優先される。このため `--version --bogus` はバージョンを
//! 出し、`--bogus --version` は未知のオプションとしてその名前を出す。未知の
//! オプションも要求を決める。それ以降の引数は調べない。`--tui` だけは要求を決めず、REPL の画面を
//! 全画面にする指定である。前後の引数は、`--tui` が無いときと同じ規則で調べる(`--tui --version` は
//! バージョンを出し、`--tui --bogus` は未知のオプションとして、`--tui -I` はディレクトリのない
//! `-I` として、どちらも 64 で断る)。`--tui` のあとの最初の名前は、`-` でなければ、編集の欄に開くファイルで、
//! プログラムへの引数を取らないので、その後ろの引数は、どんなものでも断る。`--tui` より前に名前が
//! あれば、これまでどおりファイルの実行で、`--tui` はプログラムへの引数になる。
//!
//! `-I <dir>` は、ライブラリのファイルの探索ルートを足す。`import` が名指すライブラリは、
//! 登録表に無ければ、探索ルートの配下の `foo/bar.sld`(`(foo bar)` の場合)から読まれる。
//! 探索ルートは、作業ディレクトリが先頭で、`-I` の指定が書いた順に続く。ファイルは、
//! 先に持っているルートのものが使われる。`-I` の次の引数は、`-` で始まっていても
//! ディレクトリの名前である。`-I<dir>` の続けた形は無く、未知のオプションになる。
//! 開けないルートは、何も持たないものとして読み飛ばす。環境変数は読まない。
//! ルートの配下のリンクは辿らない。ルートそのものはリンクでもよい。
//!
//! ファイルのプログラムは、REPL と同じ初期環境(`(scheme base)`)で、先頭から1つずつ
//! 評価する。R7RS 5.1 のプログラムは `import` で始まるが、始まらなくてもよい。式の値は
//! 出力しない。プログラムが現在の出力ポートに書いたもの(`display`、`write-string` など)は
//! stdout に出る。`current-error-port` への書き込みは stderr に出る(スライス 5t)。書くたびに、
//! 先にそれまでの stdout への出力を書き出すので、端末の上では書いた順に並ぶ。REPL でも同じである。
//! プログラムの `read` や `read-char` は、標準入力から読む(スライス 5l)。
//! `(command-line)` は、ファイルの名前とプログラムへの引数の文字列のリストで、`sucheme prog.scm a b`
//! なら `("prog.scm" "a" "b")` である。`get-environment-variable` はプロセスの環境変数を読み、
//! 値が UTF-8 でなければ条件を送出する(docs/design/platform-and-web.md の検証の表)。標準ライブラリのファイルは `-I` の
//! 探索ルートから読まれる(作業ディレクトリが先頭で、プログラムのファイルのあるディレクトリは
//! 足されない)。ファイルの大きさの上限は 1 MiB(`max_program_bytes`)で、
//! UTF-8 でなければ実行時エラーである。
//!
//! 標準入力のプログラム(`-`。スライス 13a)は、入力の終わりまで全体を読んでから、ファイルの
//! プログラムと同じ道(`runFile` の、読み取りのあとの部分)で実行する。大きさの上限、終了ステータス、
//! `exit` の扱いは、ファイルと同じである。誤りの位置のファイル名は `<stdin>`(`stdin_name`)で、
//! `(command-line)` は `-` から始まる(`sucheme - a b` なら `("-" "a" "b")`)。プログラムの `read` や
//! `read-char` は、すぐに入力の終わりを返す。標準入力が端末で、入力の終わり(`Ctrl-D`)のあとに打ったものも
//! 渡さない。プログラムの後ろにデータを続けて、プログラムから読ませることはできない。
//!
//! 診断は stderr に出し、この段階で応えられない要求は非ゼロで終了する。
//! `sucheme prog.scm && echo ok` が、プログラムを実行しないまま ok を出すことを
//! 防ぐためである。
//!
//! REPL は、プロンプト `> ` と各結果を stdout に、エラーを stderr に
//! `error: ` と `unbound variable: foo` のようなメッセージとして書く。エラーが
//! 終わらせるのはその式の評価であり、REPL ではない。`;` から行末までは行コメント
//! で、コメントだけの行は何も出力しない。式が複数の値を返したときは、1行に1つずつ書く。
//! 0個なら何も書かず、未規定値の要素も、最上位の未規定値と同じく書かない。
//!
//! 閉じていない式(リストやベクタの途中、`'` の直後、ドットの直後、閉じていない
//! 文字列)で終わる行は、継続行になる(ADR-0014)。継続行のプロンプトは
//! `... ` で、次の行が、保留している入力の続きとして足される。足すとき改行を
//! 戻すので、複数行の文字列リテラルは改行を含む。式が閉じたところで、保留の全体を
//! 評価する。複数の式を含む行は、最後の式が閉じるまで評価されない。閉じた先頭の
//! 式の出力も、そのときまで遅れる。端末でない入力では、継続を取り消す手段は無い。
//!
//! 標準入力と標準出力の両方が POSIX の端末のときは、行を編集できる読み手で読む
//! (ADR-0049、`src/line_editor/line_reader.zig`)。1行を読む間だけ端末を生モードにし、
//! 評価の間は元に戻す。プロンプトと行は、再描画のエスケープシーケンスつきで stdout に書く。
//! 空の行の `Ctrl-D` は入力の終わりで、`Ctrl-C` は編集中の行と保留を捨てて、新しい
//! プロンプトに戻る(終了ステータスは変わらない)。評価中の `Ctrl-C` は、評価だけを止める(スライス
//! 9e-2、ADR-0057)。標準エラーに `interrupted` を出して、新しいプロンプトに戻る。それまでの定義は
//! 残り、`dynamic-wind` の `after` は走らず、`guard` は捕まえない。止められるのは、機械が1歩ごとに
//! 印を見る区間である。マクロの展開、リーダ、入れ子の実行(ライブラリの本体)、1歩の中で長く走る
//! 組み込みの手続き、標準入力を待つ `read` の間は、印が降りないので、2回目の `Ctrl-C` が
//! sucheme を終える(信号で終わる)。パイプやファイルの入力と、ファイルの実行では、`Ctrl-C` は、
//! これまでどおり信号で sucheme を終える。評価の出力が改行で終わらなかったときは、改行を足してから
//! プロンプトを描く(出力を上書きしないため)。閉じた式は、継続行を改行でつないだ1項目
//! として、履歴に残る。履歴は、環境変数 `SUCHEME_HISTORY` のパス(無ければホームの下の
//! `.sucheme_history`。空文字は、設定されていないものとして扱う。ホームは POSIX が `HOME`、Windows が `USERPROFILE`)のファイルへ、
//! 1項目ずつ追記し、起動時に読む(`src/line_editor/history_file.zig`)。保存先が決まらないとき、
//! ファイルを読み書きできないときは、保存せずに続ける。それ以外(パイプ、ファイル)は、行をそのまま読む。
//!
//! 全画面の REPL(`--tui`。スライス 10b と 10c、`src/tui/`)は、端末の代替画面を使い、上から履歴の欄、
//! 区切り線、入力欄の3つに分ける。履歴の欄は、評価した式と、そこから出たもの(結果の値、プログラムの
//! 出力、標準エラーへの出力、エラー)を、組にして、行の先頭の印で見分けて、下に流して見せる。
//! `PageUp` と `PageDown` で上下にスクロールする。入力欄は、上の行を編集できる読み手(`Ctrl-C`、`Ctrl-D`、履歴、
//! 補完、複数行の編集)をそのまま使う。評価は `Session` を通して行い、評価中の `Ctrl-C` は評価だけを
//! 止める。端末の大きさが変わると、画面を描き直す(待ち時間つきの定期確認なので、気づくまでに最大で
//! 0.1秒かかる)。画面が 6 行か 20 桁に満たないときは、案内の1行だけを出す。終わるとき(正常、
//! `exit`、信号、panic)は、代替画面を出て、端末を元に戻す。制約: 評価の間は画面が更新されず、端末は
//! 元の設定(エコーあり)に戻るので、打鍵が画面に出うる。評価中のプログラムの `read` は標準入力から
//! 読む。`Tab` の候補の一覧は、入力欄の中に出る(欄の高さで切れる)。Windows のコンソールでの動作は、
//! 実機では確かめていない。
//!
//! `--tui <file>`(スライス 11d)は、履歴の欄の上に、ファイルの編集の欄と状態の行(ファイルの名前、
//! 変更の印 `*`、カーソルの行と桁)を置く。キーは、はじめ編集の欄に入り、`Ctrl-X o` で入力欄との間を
//! 移る。編集の欄のキーは、入力欄の行編集と同じ Emacs 風で、`Enter` は改行を入れる。`Ctrl-X Ctrl-S` で、
//! 開いたときの行の終わり方のまま保存し、結果を履歴の欄に出す。画面が 10 行か 20 桁に満たないときは、
//! 焦点のある欄だけを描く。保存していない変更があるときに、入力欄の空行の `Ctrl-D` か `exit`(と
//! `emergency-exit`)で終わろうとすると、1回は終わらずに案内を出し、続く `Ctrl-D` で終わる(`exit` の
//! 終了ステータスは保つ)。案内のあとにテキストが変わったときは、もう一度案内を出す。`Ctrl-X Ctrl-E` は
//! カーソルの最上位の式を、`Ctrl-X Ctrl-B` はテキストの全体を、入力欄と同じ環境で、ファイルの中の位置から
//! 評価する(スライス 11e)。`` Ctrl-X ` `` は、最後の評価の誤りが開いたファイルの中にあれば、その位置へ移る。
//!
//! 構文エラー(`)` だけの行、`(a . )`、`#z`)は、続きを足しても直らないので、
//! 継続行にならずにその行で報告される。
//!
//! 行がエスケープや文字の途中で終わっても、継続行にならないことがある。REPL は
//! 保留に必ず改行を足すので、その改行がエスケープや文字の一部として読まれるからである。
//! 最上位の行末の `#\` は、改行文字 `#\newline` になる(R7RS 7.1.1 の
//! `#\<any character>` は改行を許す)。文字列の行末の `\` と `\x41` は、`\` + 改行、
//! `\x41` + 改行として読まれて、`error: invalid escape in string` になる。リーダは
//! 文字列の行継続 `\<行末>` をまだ読めない。
//!
//! 保留の合計は、改行を含めて 65536 バイト(`max_line`)までである。超えたら
//! `error: the input does not fit in 65536 bytes, newline included` を報告して、
//! 保留を捨てる。捨てた式の残りの行は新しい入力として読まれる。その中で完結した
//! 断片は、そのまま評価される(`set!` や `define` の副作用も起きる)。閉じていない
//! 断片は継続行になり、構文エラーの断片はエラーを報告する。上限を超えさせた行
//! そのものも、丸ごと捨てられる。その行に、保留が閉じたあとの新しい入力になる
//! はずだった部分があっても失われる(保留が上限の直前のとき、行 `) 7` は
//! `)` で保留を閉じ、`7` を新しい入力にするはずだが、行ごと捨てられて `7` は評価されない)。
//! 1行が `max_line` に収まらないときも、報告して読み飛ばし、保留を捨てる。
//!
//! 入力が尽きたとき、保留が残っていれば `error: unexpected end of input` を
//! stderr に書いて終わる。保留が無ければ何も書かない。どちらの場合も、
//! プロンプトの行を終わらせる改行を stdout に書く。
//!
//! エラーのあとも終了ステータスは 0 のままである。REPL は入力の残りを読み進めた
//! からである。入力が尽きたときの `unexpected end of input` も同じである。
//!
//! `exit` か `emergency-exit` を呼んだ式は、REPL を終わらせる。それまでの出力を書き出し、
//! 残りの入力は読まない。終了ステータスは、ファイルの実行と同じく、`exit` の引数から決まる。
//! REPL の `(command-line)` は、処理系の名前だけの `("sucheme")` である(WASM でコマンドラインが
//! 設定されていないときと同じ形)。

const std = @import("std");
const builtin = @import("builtin");
const sucheme = @import("sucheme");
const Session = sucheme.Session;
const line_editor = @import("line_editor/root.zig");
const LineReader = line_editor.line_reader.LineReader;
const eval_interrupt = line_editor.eval_interrupt;
pub const tui = @import("tui/root.zig");

/// The panic handler: puts the terminal back from raw mode, then panics as usual.
///
/// 行の編集中(生モードの間)に panic すると、端末が生モードのまま残る(7h の残り)。
pub const panic = std.debug.FullPanic(panicRestoringTerminal);

fn panicRestoringTerminal(msg: []const u8, first_trace_addr: ?usize) noreturn {
    line_editor.line_reader.term_os.restoreActive();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// What the command line asked for.
pub const Request = union(enum) {
    version,
    help,
    repl,
    /// The full-screen REPL (`--tui`).
    tui,
    /// The full-screen REPL with the file named by the argument at this index open in the editor pane
    /// (`--tui <file>`).
    tui_file: usize,
    /// `--tui <file>` with this argument after the file. The full-screen REPL takes nothing after its file.
    tui_extra_argument: []const u8,
    /// Run the program in the file named by the argument at this index; the
    /// arguments after it are the program's.
    run_file: usize,
    /// Run the program read from stdin; the argument at this index is the `-` that asks for it, and the
    /// arguments after it are the program's.
    run_stdin: usize,
    /// `--tui -`. The full-screen REPL needs the terminal on stdin, so it cannot read a program there.
    tui_stdin,
    /// An option this program does not know.
    ///
    /// 診断がその名前を出せるように運ぶ。「未実装」と「打ち間違い」は別の
    /// 失敗であり、1つの状態では区別できない。
    unknown_option: []const u8,
    /// An option that needs a directory after it and has none.
    missing_argument: []const u8,
};

/// Entry layer.
///
/// ここで確保するものは、docs/design/architecture.md の計上の不変条件の対象外である。
/// アリーナが持つのは引数ベクタと出力バッファで、どちらも起動と終了にしか要らない。
/// Scheme の値はここでは確保しない。REPL は `sucheme` に、1行の評価中に要るものの
/// ための行ごとのアリーナを渡す。また `Interpreter` には、プログラムのオブジェクト
/// (ペア、クロージャ、呼び出しのフレーム、継続。コレクタが解放し、`Options.limit`
/// の上限内に収まる)を汎用アロケータから確保させ、シンボル・定義・コードのための
/// 専用のアリーナも持たせる。アリーナの中身はセッションが終わるまで解放されない。
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [512]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    // 既定の位置指定モードでなくストリーミングを使う。位置指定モードは
    // オフセット 0 から始まるので、`sucheme --version >> log` の先頭を
    // 上書きしてしまう。

    var stdout = std.Io.File.Writer.initStreaming(.stdout(), io, &out_buf);
    var stderr = std.Io.File.Writer.initStreaming(.stderr(), io, &err_buf);
    const out = &stdout.interface;
    const err = &stderr.interface;

    // 診断は stderr に出し、終了ステータスは非ゼロにする。`sucheme prog.scm &&
    // echo ok` が、プログラムを実行しないまま ok を出してはならない。
    // `args` は空になりうる。POSIX は argc = 0 の execve を許す。その場合
    // `args[1..]` は境界違反のパニックになり、上の契約が「なし」に約束する
    // 終了にならない。
    const rest = if (args.len > 1) args[1..] else &[_][]const u8{};
    const request = classify(rest);
    switch (request) {
        .version => {
            try out.print("{s} {s}\n", .{ sucheme.name, sucheme.version });
            try out.flush();
        },
        .help => {
            try out.print(
                "{s} {s}\n\nUsage: {s} [--version] [--help|-h] [--tui] [-I <dir>]... [<file>|-]\n\n" ++
                    "With no argument, reads expressions from stdin and prints their values.\n" ++
                    "--tui runs the REPL on a full screen (it needs a terminal). With a file after it,\n" ++
                    "the file is opened for editing above the REPL; Ctrl-X o moves between them,\n" ++
                    "Ctrl-X Ctrl-S saves the file, Ctrl-X Ctrl-E evaluates the form at the cursor,\n" ++
                    "Ctrl-X Ctrl-B the whole file, and Ctrl-X ` goes to the place of the last error.\n" ++
                    "With a file, runs the program in it; what the program writes goes to stdout,\n" ++
                    "and the values of its expressions are not printed.\n" ++
                    "With -, reads the whole program from stdin first, then runs it as it runs a file.\n" ++
                    "-I <dir> adds a directory to search for the files of libraries; the working\n" ++
                    "directory is searched first.\n" ++
                    "Only the core of the language is bound for now; see docs/roadmap.md.\n",
                .{ sucheme.name, sucheme.version, sucheme.name },
            );
            try out.flush();
        },
        .tui_extra_argument => |arg| {
            try err.print("{s}: option {s} takes one file and nothing after it, but {s} follows the file\n", .{ sucheme.name, tui_option, arg });
            try err.print("Run with --help for the options available now.\n", .{});
            try err.flush();
            std.process.exit(exit_usage);
        },
        .tui => try runTui(init, rest, null, out, err),
        .tui_file => |index| try runTui(init, rest[0..index], .{ .name = rest[index], .index = index }, out, err),
        .repl => {
            var in_buf: [max_line]u8 = undefined;
            var stdin = std.Io.File.Reader.initStreaming(.stdin(), io, &in_buf);
            const roots = try searchRoots(init.arena.allocator(), rest);
            // Why: `init.gpa` は Debug と ReleaseSafe で `SafeAllocator` になり、確保ごとに
            // `mmap` する。ヒープの掃引で解放すると領域が断片化し、`vm.max_map_count`(Linux の
            // 既定は 65530)を超えて `munmap` が `ENOMEM` を返す。標準ライブラリの `munmap` は
            // それを `unreachable` として扱うので、大きなリストを複数リストの `map` に渡すだけで
            // 異常終了した(tests/cli-slow/multi-list-map.scm)。上限はヒープの `Options.limit` が
            // 見るので、ここでは確保の速さと断片化に強い `smp_allocator` を使う。
            // 代償として、Debug でも二重解放や範囲外の検出と、終了時のリーク検査は失う
            // (単体テストは `std.testing.allocator` のままなので、リーク検査は残る)。
            // `smp_allocator` は複数スレッドのターゲットだけで使える。WASI のような単一
            // スレッドのターゲットは、この実行ファイルの対象ではない(docs/adr/0009)。
            // 入力と出力の両方が端末(POSIX の端末か、Windows のコンソール)なら、行を編集できる読み手を使う(ADR-0049)。
            var terminal: line_editor.line_reader.OsTerminal = .{
                .in = &stdin.interface,
                .in_fd = std.Io.File.stdin().handle,
                .out_fd = std.Io.File.stdout().handle,
            };
            // `rich` は、端末への書き込みが行の途中で終わったかを覚えるため、stdout と stderr を
            // `LineTracker` に通す(`line_reader.LineStart` の Why)。
            const interactive = line_editor.line_reader.term_os.isInteractive(io);
            var line_start: line_editor.line_reader.LineStart = .{};
            var out_tracker: line_editor.line_reader.LineTracker = .init(out, &line_start);
            var err_tracker: line_editor.line_reader.LineTracker = .init(err, &line_start);
            var reader: LineReader = if (interactive) .{ .rich = .{
                .editor = .init(std.heap.smp_allocator),
                .terminal = terminal.terminal(),
                .fallback = .{ .in = &stdin.interface },
                .line_start = &line_start,
            } } else .{ .dumb = .{ .in = &stdin.interface } };
            defer reader.deinit();
            // 履歴の保存先が決まれば、読み込んで、以後の項目を追記する(7n)。決まらなければ保存しない。
            if (interactive) {
                if (try line_editor.history_file.resolvePath(init.arena.allocator(), init.environ_map)) |history_path| {
                    try reader.attachHistoryFile(io, history_path);
                }
            }
            const repl_out = if (interactive) &out_tracker.interface else out;
            const repl_err = if (interactive) &err_tracker.interface else err;
            const status = try replLines(std.heap.smp_allocator, .{ .io = io, .roots = roots }, .{ .variables = init.environ_map }, &reader, &stdin.interface, repl_out, repl_err);
            if (status != 0) std.process.exit(status);
        },
        .run_file, .run_stdin => |index| {
            const command_line = programCommandLine(rest, index);
            if (firstInvalidArgument(command_line)) |i| {
                // 番号は、プログラムの名前を 0 とする引数の位置である(`rest` は argv[1..])。
                try err.print("{s}: argument {d} is not valid UTF-8\n", .{ sucheme.name, index + 1 + i });
                try err.flush();
                std.process.exit(exit_usage);
            }
            const roots = try searchRoots(init.arena.allocator(), rest[0..index]);
            const files: sucheme.resolve.Files = .{ .io = io, .roots = roots };
            const process: Process = .{ .command_line = command_line, .variables = init.environ_map };
            const status = if (request == .run_stdin) status: {
                var in_buf: [max_line]u8 = undefined;
                var stdin = std.Io.File.Reader.initStreaming(.stdin(), io, &in_buf);
                break :status try runStdin(std.heap.smp_allocator, files, process, &stdin, out, err);
            } else try runFile(std.heap.smp_allocator, files, rest[index], process, out, err);
            if (status != 0) std.process.exit(status);
        },
        .tui_stdin => {
            try err.print("{s}: option {s} needs the terminal on standard input, so it cannot read a program from there\n", .{ sucheme.name, tui_option });
            try err.print("Run with --help for the options available now.\n", .{});
            try err.flush();
            std.process.exit(exit_usage);
        },
        .missing_argument => |opt| {
            try err.print("{s}: option {s} needs a directory\n", .{ sucheme.name, opt });
            try err.print("Run with --help for the options available now.\n", .{});
            try err.flush();
            std.process.exit(exit_usage);
        },
        .unknown_option => |opt| {
            try err.print("{s}: unknown option {s}\n", .{ sucheme.name, opt });
            try err.print("Run with --help for the options available now.\n", .{});
            try err.flush();
            std.process.exit(exit_usage);
        },
    }
}

/// The file `--tui` opens: its name, and the index of the name in the arguments after the program name.
pub const TuiFile = struct {
    name: []const u8,
    index: usize,
};

/// What `--tui` finds before it shows the screen: the exit status when it refuses, or the file it opened
/// (null without a file).
pub const TuiStart = union(enum) {
    refuse: u8,
    ready: ?tui.file_pane.FilePane,
};

/// Checks what `--tui` needs before it shows the screen, in this order: a terminal (69), a file name that is
/// valid UTF-8 (64), and a file it can open (66). 断るときは、理由を `err` に書く。
///
/// 端末の検査を先にするので、端末でなければ、ファイルを読まずに断る。ファイルは、画面を出す前に開く
/// (計画書 0033 の決定1)。
pub fn startTui(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, interactive: bool, file: ?TuiFile, err: *std.Io.Writer) std.Io.Writer.Error!TuiStart {
    // 画面を描くには、入力と出力の両方が端末(POSIX の端末か、Windows のコンソール)でなければならない。
    // 普通の REPL に黙って落とさない(指定が効かないことが見えなくなるため)。
    if (!interactive) {
        try err.print("error: {s} needs a terminal on standard input and output\n", .{tui_option});
        try err.flush();
        return .{ .refuse = tui.app.exit_unavailable };
    }
    const f = file orelse return .{ .ready = null };
    if (firstInvalidArgument(&.{f.name}) != null) {
        // 番号は、プログラムの名前を 0 とする引数の位置である。
        try err.print("{s}: argument {d} is not valid UTF-8\n", .{ sucheme.name, f.index + 1 });
        try err.flush();
        return .{ .refuse = exit_usage };
    }
    const opened = tui.file_pane.FilePane.open(gpa, io, dir, f.name) catch |e| {
        try err.print("error: cannot read {s}: {s}\n", .{ f.name, tui.file_pane.describeOpenError(e) });
        try err.flush();
        return .{ .refuse = exit_no_input };
    };
    return .{ .ready = opened };
}

/// Runs the full-screen REPL, with `file` open in the editor pane when it is given.
/// `options` は、`-I` を探す引数で、ファイルの名前より前のものである。
fn runTui(init: std.process.Init, options: []const []const u8, file: ?TuiFile, out: *std.Io.Writer, err: *std.Io.Writer) !void {
    const io = init.io;
    const interactive = line_editor.line_reader.term_os.isInteractive(io);
    var opened: ?tui.file_pane.FilePane = switch (try startTui(std.heap.smp_allocator, io, std.Io.Dir.cwd(), interactive, file, err)) {
        .refuse => |status| std.process.exit(status),
        .ready => |f| f,
    };
    defer if (opened) |*f| f.deinit();
    const pane: ?*tui.file_pane.FilePane = if (opened) |*f| f else null;
    var in_buf: [max_line]u8 = undefined;
    var stdin = std.Io.File.Reader.initStreaming(.stdin(), io, &in_buf);
    const roots = try searchRoots(init.arena.allocator(), options);
    const history_path = try line_editor.history_file.resolvePath(init.arena.allocator(), init.environ_map);
    const status = try tui.app.run(std.heap.smp_allocator, .{
        .io = io,
        .files = .{ .io = io, .roots = roots },
        .environ = init.environ_map,
        .history_path = history_path,
        .file = pane,
    }, &stdin.interface, out, err);
    if (status != 0) std.process.exit(status);
}

/// Exit status for a program that stopped with an error.
pub const exit_runtime_error: u8 = 1;

/// Exit status for a program file that cannot be read.
///
/// 66 は sysexits.h の EX_NOINPUT である。
pub const exit_no_input: u8 = 66;

/// Exit status for a command line this program cannot parse.
///
/// 64 は sysexits.h の EX_USAGE で、ここで慣習に最も近いものである。
pub const exit_usage: u8 = 64;

/// Exit status for a program whose output could not be written to stdout.
///
/// 74 は sysexits.h の EX_IOERR である。
pub const exit_io_error: u8 = 74;

/// What the program sees of its process: its command line, and the variables
/// of its environment (R7RS 6.14).
pub const Process = struct {
    /// The file of the program and the arguments after it, each valid UTF-8, or
    /// just the name of the interpreter for the REPL.
    command_line: []const []const u8 = &.{sucheme.name},
    /// The variables of the environment, or null for none (the tests).
    variables: ?*const std.process.Environ.Map = null,

    /// Puts them where the primitives of `interp` read them.
    fn give(self: Process, interp: *sucheme.Interpreter) void {
        interp.ctx.heap.command_line = self.command_line;
        interp.ctx.heap.process_environ = self.variables;
    }
};

/// What `(command-line)` gives for the arguments after the program name, `rest`,
/// when `classify` found the program's file at `index`: the file and every
/// argument after it.
pub fn programCommandLine(rest: []const []const u8, index: usize) []const []const u8 {
    return rest[index..];
}

/// The index in `command_line` of the first argument that is not valid UTF-8,
/// or null when they all are.
/// Why: 引数は Scheme の文字列になるので、起動時に UTF-8 を検査する
/// (docs/design/platform-and-web.md の検証の表)。Windows で対になっていない
/// サロゲートは、Zig が WTF-8 の3バイトで渡すので、ここで断られる。
pub fn firstInvalidArgument(command_line: []const []const u8) ?usize {
    for (command_line, 0..) |arg, i| {
        if (!std.unicode.utf8ValidateSlice(arg)) return i;
    }
    return null;
}

/// The exit status for the exit code `code` of `exit`: its low 8 bits, which is
/// what the system keeps of it (docs/design/platform-and-web.md, the table of
/// `exit`).
fn exitStatus(code: i32) u8 {
    return @truncate(@as(u32, @bitCast(code)));
}

/// The option that adds a directory to search for the files of libraries.
pub const include_option = "-I";

/// The option that runs the full-screen REPL.
pub const tui_option = "--tui";

/// The argument that, in the place of a file, asks for the program on stdin.
pub const stdin_argument = "-";

/// The name the program on stdin goes by in the places of its errors.
pub const stdin_name = "<stdin>";

/// Classifies the arguments after the program name.
pub fn classify(args: []const []const u8) Request {
    // `--tui` は、要求を決めずに、REPL の画面を全画面にする指定である。続く引数は、ほかのオプションと同じに
    // 調べる(未知のオプションと、ディレクトリのない `-I` は、診断を出して断る)。
    var tui_mode = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--version")) return .version;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .help;
        if (std.mem.eql(u8, arg, tui_option)) {
            tui_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, include_option)) {
            // 次の引数は、`-` で始まっていても、ディレクトリの名前である。
            if (i + 1 == args.len) return .{ .missing_argument = arg };
            i += 1;
            continue;
        }
        // 先頭が `-` で一致しないものは、ファイル名でなく打ち間違いである。
        if (arg.len > 1 and arg[0] == '-') return .{ .unknown_option = arg };
        // `-` だけは、慣習どおり、標準入力のプログラムを指す。全画面の REPL は、標準入力の端末を使うので、
        // そこからプログラムもファイルも読めない。
        if (std.mem.eql(u8, arg, stdin_argument)) {
            if (tui_mode) return .tui_stdin;
            return .{ .run_stdin = i };
        }
        // 全画面の REPL では、最初の名前は、編集の欄に開くファイルで、その後ろには何も取らない。
        if (tui_mode) {
            if (i + 1 < args.len) return .{ .tui_extra_argument = args[i + 1] };
            return .{ .tui_file = i };
        }
        // 最初の名前がプログラムのファイルで、その後ろは、プログラムへの引数である
        // (`command-line`)。オプションとしては読まない。
        return .{ .run_file = i };
    }
    return if (tui_mode) .tui else .repl;
}

/// The directories the files of libraries are searched in: the working directory,
/// then each `-I` of `args`, in order.
/// `args` は、`classify` が REPL と判定したもの、またはファイルの実行か `--tui <file>` と判定したときのファイル名の
/// 前までか、標準入力のプログラムと判定したときの `-` の前までである。
pub fn searchRoots(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(arena, ".");
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (!std.mem.eql(u8, args[i], include_option)) continue;
        i += 1;
        try roots.append(arena, args[i]);
    }
    return roots.items;
}

/// The size of the REPL's line buffer, newline included.
///
/// 収まらない行は、報告してから読み飛ばす。継続行で保留する入力の合計の上限も、
/// これと同じ値である(`Session.max_input`)。
pub const max_line = Session.max_input;

/// The prompt for the first line of an expression.
pub const prompt = "> ";

/// The prompt for the lines that follow while an expression is open.
pub const continuation_prompt = "... ";

/// Reads lines from `in` until it ends, and evaluates and prints each expression.
///
/// 閉じていない式の行は、`sucheme.isIncomplete` が偽になるまで保留に足して
/// 続きを読み、完結したところで評価する。各回には、評価中に要るものためのまっさらな
/// アリーナを使う。リーダが作るものと定義が保持するものはそこに入らず、
/// インタプリタの中でセッションの終わりまで生きる。
/// 返すのは終了ステータスで、`exit` で終わったときのほかは 0 である。
pub fn repl(gpa: std.mem.Allocator, files: ?sucheme.resolve.Files, process: Process, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var reader: LineReader = .{ .dumb = .{ .in = in } };
    defer reader.deinit();
    return replLines(gpa, files, process, &reader, in, out, err);
}

/// The check `rich` asks on `Enter`; it asks the session, which also decides when the pending text is closed.
const IncompleteCheck = struct {
    session: *Session,

    fn isIncomplete(ctx: *anyopaque, text: []const u8) bool {
        const self: *IncompleteCheck = @ptrCast(@alignCast(ctx));
        return self.session.isIncomplete(text);
    }
};

/// The query `rich` asks on `Tab`: the names bound at the top level that start with the prefix (9b-2).
const CompleteQuery = struct {
    session: *const Session,

    /// 名前の文字列は、次の評価まで有効である。読み手は、問い合わせの直後に使って捨てる。
    fn names(ctx: *anyopaque, alloc: std.mem.Allocator, prefix: []const u8) std.mem.Allocator.Error![]const []const u8 {
        const self: *CompleteQuery = @ptrCast(@alignCast(ctx));
        return self.session.boundNames(alloc, prefix);
    }
};

/// What the REPL says on stderr when an evaluation was stopped by `Ctrl-C`.
///
/// 端末は、`Ctrl-C` を `^C` とエコーして、その行にカーソルを残す。行を改めてから知らせる。
/// 先に出力を書き出すのは、評価が書いたものが、この知らせより前に見えるようにするためである。
const interrupted_notice = "\ninterrupted\n";

fn reportInterrupted(out: *std.Io.Writer, err: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.flush();
    try err.writeAll(interrupted_notice);
    try err.flush();
}

/// Evaluates the pending input of `session`; when `watch`, a `Ctrl-C` during the evaluation sets the
/// session's interrupt request (`eval_interrupt`), and the evaluation stops.
///
/// `watch` は対話の REPL(`rich`)のときだけ真にする。パイプやファイルの入力と、ファイルの実行では、
/// `Ctrl-C` は、これまでどおり信号で sucheme を終える。信号は端末の仕組みなので、`Session` は知らず、
/// ここで、評価の間だけ、要求の印へつなぐ。
fn evalWatched(session: *Session, out: *std.Io.Writer, watch: bool) std.Io.Writer.Error!Session.Outcome {
    if (watch) eval_interrupt.arm(session.interruptRequest());
    defer if (watch) eval_interrupt.disarm();
    return session.evalPending(out);
}

/// Runs the REPL over the lines `reader` gives; `in` is what the program's `read` reads.
///
/// `reader` が `rich` のときは、閉じていない式を読み手が編集バッファの中で続け(7m)、閉じた
/// 式の全体を1つの行として返す。閉じた式は、行を改行でつないだ1項目として履歴に記録する。
/// `Ctrl-C`(`interrupted`)は、保留を捨てて新しいプロンプトに戻る。
pub fn replLines(gpa: std.mem.Allocator, files: ?sucheme.resolve.Files, process: Process, reader: *LineReader, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var session: Session = undefined;
    // プログラムの `read` は、REPL がまだ読んでいない行から読む(suchi/sucheme-zig#230)。
    // `current-error-port` への書き込みは、診断と同じ stderr に出す(スライス 5t)。
    try session.init(gpa, .{
        .files = files,
        .console_in = in,
        .console_err = err,
        .command_line = process.command_line,
        .environ = process.variables,
    });
    defer session.deinit();
    // 編集できる読み手には、`Enter` で式が閉じたかを、保留と同じ判定で答えさせる。閉じていない
    // 式は、読み手の編集バッファの中で続き(複数行の編集)、閉じたときに全体が1つの行として返る。
    // 返った全体は、下で `dumb` の1行と同じに保留へ足し、同じ判定を通る。
    // 注意: `incomplete_ctx` はこの関数のスタックにあり、読み手は関数を出たあとも指したままである。
    // 戻ったあとに同じ読み手を使う呼び出しを足すときは、判定を外す(または作り直す)こと。
    var incomplete_ctx: IncompleteCheck = .{ .session = &session };
    reader.setIncomplete(.{ .ctx = &incomplete_ctx, .func = IncompleteCheck.isIncomplete });
    // `Tab` の補完は、評価と同じセッションの束縛名を引く。
    // 注意: `complete_ctx` も `incomplete_ctx` と同じく、この関数のスタックにあり、読み手は関数を出たあとも
    // 指したままである。戻ったあとに同じ読み手を使う呼び出しを足すときは、補完の問い合わせも外す(または作り直す)こと。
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
                try err.print("error: the line does not fit in {d} bytes, newline included\n", .{max_line});
                try err.flush();
                // 続きを読んでも、保留していた式の残りが分からない。保留も捨てる。
                session.discardPending();
                continue;
            },
        };
        // `takeDelimiter` は改行を落とす。`feed` が、複数行の文字列リテラルが改行を含むように戻す。
        switch (try session.feed(line)) {
            .more => continue,
            .overflow => {
                // 保留は、`feed` が捨てた。
                try err.print("error: the input does not fit in {d} bytes, newline included\n", .{max_line});
                try err.flush();
                continue;
            },
            .ready => {},
        }
        try reader.addHistory(session.pendingText());
        const outcome = try evalWatched(&session, out, reader.* == .rich);
        switch (outcome) {
            .finished => {},
            // `exit` は REPL を終わらせる。それまでの出力を書き出し、残りの入力は読まない。
            .exited => |code| {
                try out.flush();
                return exitStatus(code);
            },
            .failed => {
                // エラーより前に書いた結果を先に出す。端末で2つのストリームの
                // 順序が保たれるようにするためである。
                try out.flush();
                try err.print("error: {s}\n", .{session.diagnostic()});
                try err.flush();
            },
            .interrupted => try reportInterrupted(out, err),
        }
    }
    // プロンプトの行を終わらせる。シェルのプロンプトがその行に続かないようにするためである。
    try out.writeAll("\n");
    try out.flush();
    // 入力が尽きたとき保留が残っていれば、その式はもう閉じられない。
    // 終了ステータスは変えない。エラーで終わったのは、REPL でなくその式である。
    if (session.hasPending()) {
        try err.writeAll("error: unexpected end of input\n");
        try err.flush();
    }
    return 0;
}

/// The size of the largest program file, in bytes.
///
/// Why: ライブラリのファイルの上限(`library.max_file_bytes`)と同じ値にする。ファイルは
/// 全体をメモリに読むので、上限が要る。
pub const max_program_bytes = 1024 * 1024;

/// The text of the file `path`, which the caller frees.
///
/// Why: `readFileAlloc` の上限は、ちょうど上限の大きさのファイルを断った。ライブラリの
/// ファイルの読み取り(src/syntax/source.zig)と同じ、開いて `allocRemaining` する形にする。
fn readProgram(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader: std.Io.File.Reader = .init(file, io, &buffer);
    return reader.interface.allocRemaining(gpa, .limited(max_program_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StreamTooLong,
        error.ReadFailed => return reader.err orelse error.ReadFailed,
    };
}

/// Runs the program in the file `path`, and returns the exit status.
///
/// ファイルの全体を読み、先頭から1つずつ評価する。式の値は出力しない。最初のエラーで
/// 止め、エラーより前の評価の副作用はそのまま残る。プログラムがコンソールに書いたもの
/// (`display` など)は `out` に書き、エラーの説明は `err` に書く。
pub fn runFile(gpa: std.mem.Allocator, files: sucheme.resolve.Files, path: []const u8, process: Process, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const source = readProgram(gpa, files.io, path) catch |e| {
        try err.print("error: cannot read {s}: {s}\n", .{ path, if (e == error.StreamTooLong) "the file is larger than 1 MiB" else @errorName(e) });
        try err.flush();
        return exit_no_input;
    };
    defer gpa.free(source);
    // プログラムの `read` と `read-char` は、標準入力から読む(suchi/sucheme-zig#230)。
    var in_buf: [max_line]u8 = undefined;
    var stdin = std.Io.File.Reader.initStreaming(.stdin(), files.io, &in_buf);
    return runSource(gpa, files, path, source, process, &stdin.interface, out, err);
}

/// Runs the program read from `in`, the standard input, to its end, and returns the exit status.
///
/// 入力の終わりまで全体を読んでから、`runFile` と同じ道で走らせる(計画書 0035 の決定2)。誤りの位置の
/// ファイル名は `stdin_name` である。読めない入力と、`max_program_bytes` を超える入力は、66 で断る。
pub fn runStdin(gpa: std.mem.Allocator, files: sucheme.resolve.Files, process: Process, in: *std.Io.File.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    return runInput(gpa, files, process, &in.interface, &in.err, out, err);
}

/// The size of the buffer of the ended input the program on stdin reads.
/// 中身は常に空なので、先読みの検査を通る大きさがあればよい。
const ended_buffer_size = 4096;

/// Runs the program read from `in` to its end, as `runStdin` does; `cause` is where the reader under `in`
/// keeps why a read failed.
fn runInput(gpa: std.mem.Allocator, files: sucheme.resolve.Files, process: Process, in: *std.Io.Reader, cause: *const ?std.Io.File.Reader.Error, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const source = in.allocRemaining(gpa, .limited(max_program_bytes)) catch |e| {
        const why = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => "the input is larger than 1 MiB",
            // 包みの `ReadFailed` でなく、読み取りの誤りそのものの名前を出す(`readProgram` と同じ)。
            error.ReadFailed => if (cause.*) |read_err| @errorName(read_err) else @errorName(e),
        };
        try err.print("error: cannot read {s}: {s}\n", .{ stdin_name, why });
        try err.flush();
        return exit_no_input;
    };
    defer gpa.free(source);
    // プログラムの `read` と `read-char` には、終わりを覚えた空の入力を渡す。読み終えた `in` を渡すと、
    // 端末では、入力の終わり(行頭の `Ctrl-D`)のあとに打ったものを読んでしまう。`std.Io.File.Reader` は
    // 入力の終わりを覚えず、読むたびに読み直すからである。
    // Why: `std.Io.Reader.ending` はバッファの大きさが 0 で、プログラムの `read` は、コンソールの読み手の
    // バッファで先読みするので、「datum longer than the input buffer」になった。空のバッファを持たせる。
    var ended_buffer: [ended_buffer_size]u8 = undefined;
    var ended: std.Io.Reader = .{ .vtable = std.Io.Reader.ending_instance.vtable, .buffer = &ended_buffer, .seek = 0, .end = 0 };
    return runSource(gpa, files, stdin_name, source, process, &ended, out, err);
}

/// Runs the program `source`, named `name` in the places of its errors, with `in` as the port its `read`
/// reads; returns the exit status.
fn runSource(gpa: std.mem.Allocator, files: sucheme.resolve.Files, name: []const u8, source: []const u8, process: Process, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var interp: sucheme.Interpreter = undefined;
    try interp.initWithFiles(gpa, .{}, files);
    defer interp.deinit();
    // 展開時のエラーには、ファイルの中の位置を前置する(docs/design/frontend.md の位置情報)。
    interp.file_name = name;
    // 式の値は捨て、プログラムの出力だけを `out` に書く(スライス 5i)。
    interp.console_out = out;
    // `current-error-port` への書き込みは、stderr に出す(スライス 5t)。
    interp.console_err = err;
    interp.console_in = in;
    process.give(&interp);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    interp.evalPrint(arena.allocator(), source, &discard.writer) catch |e| switch (e) {
        // 式の値は捨てているので、ここに来る書き込みの失敗は、プログラムの出力の標準出力である。
        error.WriteFailed => return cannotWriteOutput(err),
        // Why: 書き出せなければ、それを伝える。`exit` が伝えた値は、正常な終了を示していても、
        // 出力が失われたことを隠すので使わない(`exit 0` で 74 にする)。
        error.Exited => {
            out.flush() catch return cannotWriteOutput(err);
            return exitStatus(interp.ctx.exit_code);
        },
        else => {
            // 端末では、プログラムの出力がエラーの説明より前に見えるよう、先に書き出す。
            // 書き出せなくても、元のエラーの説明は隠さない。終了コードは実行時エラーのままにする。
            const flushed = if (out.flush()) true else |_| false;
            try err.print("error: {s}\n", .{interp.diagnostic()});
            if (!flushed) try err.writeAll(cannot_write_output);
            try err.flush();
            return exit_runtime_error;
        },
    };
    out.flush() catch return cannotWriteOutput(err);
    return 0;
}

/// What the diagnostic is when the program's output cannot be written to stdout.
const cannot_write_output = "error: cannot write to standard output\n";

/// Reports that the program's output could not be written, and gives the exit status.
/// Why: 標準出力が閉じているか満杯か、パイプの先が読み終えている(`| head -c 0`)。どれも
/// プログラムの誤りでなく出力先の失敗なので、実行時エラー(1)と分けて、入出力の誤り(74)にする。
/// パイプの先が閉じた場合も、黙らずに同じ診断を出す。失敗の種類を見分けずに済み、出力が
/// 欠けたことが分かるからである。
fn cannotWriteOutput(err: *std.Io.Writer) !u8 {
    try err.writeAll(cannot_write_output);
    try err.flush();
    return exit_io_error;
}

test "classify recognises --version" {
    try std.testing.expect(classify(&.{"--version"}) == .version);
}

test "classify recognises --help and -h" {
    try std.testing.expect(classify(&.{"--help"}) == .help);
    try std.testing.expect(classify(&.{"-h"}) == .help);
}

test "classify runs the REPL with no argument and the file for a name" {
    try std.testing.expect(classify(&.{}) == .repl);
    try std.testing.expectEqual(@as(usize, 0), classify(&.{"foo.scm"}).run_file);
}

test "classify takes a bare dash as the program on stdin, not as an unknown option" {
    try std.testing.expectEqual(@as(usize, 0), classify(&.{"-"}).run_stdin);
    // 後ろは、ファイルの名前の後ろと同じく、プログラムへの引数である。オプションとしては読まない。
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "-", "x" }).run_stdin);
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "-", "--version", "--tui" }).run_stdin);
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "-", "-" }).run_stdin);
    // `-I <dir>` は前に置ける。位置が、検索ルートの終わりである。
    try std.testing.expectEqual(@as(usize, 2), classify(&.{ "-I", "lib", "-", "a" }).run_stdin);
    // `-I` の次の `-` は、ディレクトリの名前である。
    try std.testing.expect(classify(&.{ "-I", "-" }) == .repl);
    try std.testing.expectEqual(@as(usize, 2), classify(&.{ "-I", "-", "prog.scm" }).run_file);
    // ファイルの名前の後ろの `-` は、プログラムへの引数である。
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "prog.scm", "-" }).run_file);
    // 要求を決める最初の引数が優先される。
    try std.testing.expect(classify(&.{ "--version", "-" }) == .version);
    try std.testing.expectEqualStrings("--bogus", classify(&.{ "--bogus", "-" }).unknown_option);
    // 1文字増えると、またオプションになる。
    try std.testing.expect(classify(&.{"-x"}) == .unknown_option);
}

test "classify distinguishes a mistyped option from a file name" {
    const r = classify(&.{"--verison"});
    try std.testing.expect(r == .unknown_option);
    try std.testing.expectEqualStrings("--verison", r.unknown_option);
}

test "classify prefers a recognised option over a later unknown one" {
    try std.testing.expect(classify(&.{ "--version", "--bogus" }) == .version);
}

test "classify takes -I and the directory after it as the search roots, not as a request" {
    try std.testing.expect(classify(&.{ "-I", "lib" }) == .repl);
    try std.testing.expect(classify(&.{ "-I", "a", "-I", "b" }) == .repl);
    // 次の引数は、`-` で始まっていても、ディレクトリの名前である。
    try std.testing.expect(classify(&.{ "-I", "--version" }) == .repl);
    try std.testing.expect(classify(&.{ "-I", "-x" }) == .repl);
    // 名前が続けば、ファイルの実行を求めている。名前の位置が、検索ルートの終わりである。
    try std.testing.expectEqual(@as(usize, 2), classify(&.{ "-I", "lib", "prog.scm" }).run_file);
    // 名前の後ろは、プログラムへの引数である。`-I` も、その1つになる。
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "prog.scm", "-I", "lib" }).run_file);
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "prog.scm", "--version" }).run_file);
    try std.testing.expectEqual(@as(usize, 2), classify(&.{ "-I", "lib", "prog.scm", "x", "-" }).run_file);
    // 要求を決める最初の引数が優先される。
    try std.testing.expect(classify(&.{ "-I", "lib", "--version" }) == .version);
    try std.testing.expect(classify(&.{ "-I", "lib", "-h" }) == .help);
    const unknown = classify(&.{ "-I", "lib", "--bogus" });
    try std.testing.expectEqualStrings("--bogus", unknown.unknown_option);
    try std.testing.expect(classify(&.{ "--version", "-I" }) == .version);
}

test "classify recognises --tui, with -I before or after it" {
    try std.testing.expect(classify(&.{"--tui"}) == .tui);
    try std.testing.expect(classify(&.{ "-I", "lib", "--tui" }) == .tui);
    try std.testing.expect(classify(&.{ "--tui", "-I", "lib" }) == .tui);
    // `-I` の次の引数は、`-` で始まらなくても、ファイルではなくディレクトリである。
    try std.testing.expect(classify(&.{ "--tui", "-I", "prog.scm" }) == .tui);
    // 繰り返しても同じである。
    try std.testing.expect(classify(&.{ "--tui", "--tui" }) == .tui);
}

test "classify checks the arguments after --tui as it does without it" {
    // 未知のオプションと、ディレクトリのない `-I` は、`--tui` の前後を問わず、断る。
    try std.testing.expectEqualStrings("--bogus", classify(&.{ "--tui", "--bogus" }).unknown_option);
    try std.testing.expectEqualStrings("--bogus", classify(&.{ "--bogus", "--tui" }).unknown_option);
    try std.testing.expectEqualStrings("-I", classify(&.{ "--tui", "-I" }).missing_argument);
    try std.testing.expectEqualStrings("-I", classify(&.{ "-I", "--tui", "-I" }).missing_argument);
    // `-I` の次の引数が `--tui` のときは、ディレクトリの名前で、`--tui` の指定ではない。
    try std.testing.expect(classify(&.{ "-I", "--tui" }) == .repl);
    // `--tui` のあとの `-` は、編集の欄に開くファイルでも、標準入力のプログラムでもなく、断る要求である
    // (TUI は標準入力の端末を要る)。後ろに引数があっても同じで、`-I` が前後にあっても同じである。
    try std.testing.expect(classify(&.{ "--tui", "-" }) == .tui_stdin);
    try std.testing.expect(classify(&.{ "--tui", "-", "x" }) == .tui_stdin);
    try std.testing.expect(classify(&.{ "-I", "lib", "--tui", "-" }) == .tui_stdin);
    try std.testing.expect(classify(&.{ "--tui", "-I", "lib", "-" }) == .tui_stdin);
    // `--tui` の次の `-I` の後ろの `-` は、ディレクトリである。
    try std.testing.expectEqual(@as(usize, 3), classify(&.{ "--tui", "-I", "-", "prog.scm" }).tui_file);
    // `-` が先なら、後ろの `--tui` は、プログラムへの引数である。
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "-", "--tui" }).run_stdin);
    // 情報を出す要求は、`--tui` の前後を問わず、先に出る。
    try std.testing.expect(classify(&.{ "--tui", "--version" }) == .version);
    try std.testing.expect(classify(&.{ "--tui", "-h" }) == .help);
}

test "classify takes the first name after --tui as the file of the editor pane" {
    try std.testing.expectEqual(@as(usize, 1), classify(&.{ "--tui", "prog.scm" }).tui_file);
    try std.testing.expectEqual(@as(usize, 3), classify(&.{ "--tui", "-I", "lib", "prog.scm" }).tui_file);
    try std.testing.expectEqual(@as(usize, 3), classify(&.{ "-I", "lib", "--tui", "prog.scm" }).tui_file);
    // `-I` の次の引数は、ファイルでなくディレクトリである。
    try std.testing.expectEqual(@as(usize, 3), classify(&.{ "--tui", "-I", "a.scm", "b.scm" }).tui_file);
    // ファイルの前の `--tui` は、プログラムへの引数でなく、`--tui` である。名前が先なら、ファイルの実行である。
    try std.testing.expectEqual(@as(usize, 0), classify(&.{ "prog.scm", "--tui" }).run_file);
}

test "startTui checks the terminal first, then the name, then the file, and opens a file that is there or not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "d", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.scm", .data = "(a)\n" });
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // 端末でなければ、名前もファイルも見ずに 69 で断る(開けないディレクトリの名前でも、UTF-8 でない名前でも)。
    var e1: std.Io.Writer.Allocating = .init(gpa);
    defer e1.deinit();
    try std.testing.expectEqual(TuiStart{ .refuse = 69 }, try startTui(gpa, io, tmp.dir, false, .{ .name = "d", .index = 1 }, &e1.writer));
    try std.testing.expectEqualStrings("error: --tui needs a terminal on standard input and output\n", e1.written());
    var e2: std.Io.Writer.Allocating = .init(gpa);
    defer e2.deinit();
    try std.testing.expectEqual(TuiStart{ .refuse = 69 }, try startTui(gpa, io, tmp.dir, false, .{ .name = "\xff", .index = 1 }, &e2.writer));
    // 名前が UTF-8 でなければ、ファイルを開かずに 64 で断る。番号は、プログラムの名前を 0 とする位置である。
    var e3: std.Io.Writer.Allocating = .init(gpa);
    defer e3.deinit();
    try std.testing.expectEqual(TuiStart{ .refuse = 64 }, try startTui(gpa, io, tmp.dir, true, .{ .name = "\xff", .index = 3 }, &e3.writer));
    try std.testing.expectEqualStrings("sucheme: argument 4 is not valid UTF-8\n", e3.written());
    // 開けないファイルは 66 で断る。
    var e4: std.Io.Writer.Allocating = .init(gpa);
    defer e4.deinit();
    try std.testing.expectEqual(TuiStart{ .refuse = 66 }, try startTui(gpa, io, tmp.dir, true, .{ .name = "d", .index = 1 }, &e4.writer));
    try std.testing.expect(std.mem.startsWith(u8, e4.written(), "error: cannot read d: "));
    // ファイルがあれば開き、無ければ空で開く。ファイルを付けなければ、何も開かない。
    var e5: std.Io.Writer.Allocating = .init(gpa);
    defer e5.deinit();
    var some = try startTui(gpa, io, tmp.dir, true, .{ .name = "a.scm", .index = 1 }, &e5.writer);
    defer some.ready.?.deinit();
    try std.testing.expectEqualStrings("(a)\n", some.ready.?.editor.text());
    var none = try startTui(gpa, io, tmp.dir, true, .{ .name = "new.scm", .index = 1 }, &e5.writer);
    defer none.ready.?.deinit();
    try std.testing.expectEqualStrings("", none.ready.?.editor.text());
    try std.testing.expect((try startTui(gpa, io, tmp.dir, true, null, &e5.writer)).ready == null);
    try std.testing.expectEqualStrings("", e5.written());
}

test "classify refuses an argument after the file of --tui, whatever it is" {
    try std.testing.expectEqualStrings("x", classify(&.{ "--tui", "-I", "lib", "prog.scm", "x" }).tui_extra_argument);
    try std.testing.expectEqualStrings("--version", classify(&.{ "--tui", "prog.scm", "--version" }).tui_extra_argument);
    try std.testing.expectEqualStrings("-I", classify(&.{ "--tui", "prog.scm", "-I", "lib" }).tui_extra_argument);
}

test "classify lets --version and --help win over --tui, wherever --tui is" {
    try std.testing.expect(classify(&.{ "--version", "--tui" }) == .version);
    try std.testing.expect(classify(&.{ "--tui", "--version" }) == .version);
}

test "classify reports -I without a directory, and does not accept the attached form" {
    const last = classify(&.{"-I"});
    try std.testing.expectEqualStrings("-I", last.missing_argument);
    try std.testing.expectEqualStrings("-I", classify(&.{ "-I", "a", "-I" }).missing_argument);
    // `-I` の次の引数が、ディレクトリとして使われるので、`-I -I` は欠けていない。
    try std.testing.expect(classify(&.{ "-I", "-I" }) == .repl);
    // 続けた形は、未知のオプションである。
    try std.testing.expectEqualStrings("-Ilib", classify(&.{"-Ilib"}).unknown_option);
}

test "searchRoots puts the working directory first, then each -I in order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const none = try searchRoots(arena.allocator(), &.{});
    try std.testing.expectEqual(1, none.len);
    try std.testing.expectEqualStrings(".", none[0]);
    const roots = try searchRoots(arena.allocator(), &.{ "-I", "b", "-I", "a", "-I", "b" });
    try std.testing.expectEqual(4, roots.len);
    for ([_][]const u8{ ".", "b", "a", "b" }, roots) |want, have| try std.testing.expectEqualStrings(want, have);
    // ディレクトリの名前が `-I` でも、2つめの `-I` は新しい指定ではない。
    const odd = try searchRoots(arena.allocator(), &.{ "-I", "-I", "x" });
    try std.testing.expectEqual(2, odd.len);
    try std.testing.expectEqualStrings("-I", odd[1]);
}

/// Runs the REPL over `input` and returns what it wrote to stdout and stderr.
fn replOver(input: []const u8, out_buf: []u8, err_buf: []u8) !struct { out: []const u8, err: []const u8 } {
    var in: std.Io.Reader = .fixed(input);
    var out: std.Io.Writer = .fixed(out_buf);
    var err: std.Io.Writer = .fixed(err_buf);
    _ = try repl(std.testing.allocator, null, .{}, &in, &out, &err);
    return .{ .out = out.buffered(), .err = err.buffered() };
}

test "exit in the repl ends it, after the output so far and the after of dynamic-wind, with the status it gives" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    var in: std.Io.Reader = .fixed("(import (scheme process-context) (scheme write))\n(display \"a\")\n(dynamic-wind (lambda () #f) (lambda () (exit 300)) (lambda () (display \"b\")))\n(display \"never\")\n");
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    // 300 の下位8ビットは 44 である。
    try std.testing.expectEqual(@as(u8, 44), try repl(std.testing.allocator, null, .{}, &in, &out, &err));
    try std.testing.expectEqualStrings("> > a> b", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
    // 引数の無い REPL の `command-line` は、処理系の名前だけである。
    const r = try replOver("(import (scheme process-context)) (command-line)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> (\"sucheme\")\n> \n", r.out);
}

test "runFile gives the program its command line and its variables, and ends with the status exit gives" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prog.scm", .data =
        \\(import (scheme base) (scheme write) (scheme process-context))
        \\(write (command-line))
        \\(write (get-environment-variable "SUCHEME_TEST"))
        \\(write (get-environment-variable "SUCHEME_NONE"))
        \\(write (assoc "SUCHEME_TEST" (get-environment-variables)))
        \\(exit (length (command-line)))
        \\(display "never")
    });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, "prog.scm" });
    defer std.testing.allocator.free(path);
    var variables: std.process.Environ.Map = .init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("SUCHEME_TEST", "値");
    // 値が UTF-8 でない項目は、複数形の結果から除かれる。
    try variables.put("SUCHEME_BAD", "\xff");
    var ob: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&ob);
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    const command_line = [_][]const u8{ "prog.scm", "a", "-I" };
    const status = try runFile(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, path, .{ .command_line = &command_line, .variables = &variables }, &out, &err);
    try std.testing.expectEqual(@as(u8, 3), status);
    try std.testing.expectEqualStrings("(\"prog.scm\" \"a\" \"-I\")\"値\"#f(\"SUCHEME_TEST\" . \"値\")", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
}

test "a variable whose value is not UTF-8 raises from get-environment-variable" {
    var variables: std.process.Environ.Map = .init(std.testing.allocator);
    defer variables.deinit();
    try variables.put("SUCHEME_BAD", "\xff");
    // 名前が UTF-8 でない項目も、複数形の結果から除かれる。残るのは妥当な1件だけである。
    // Why: 名前は、対になっていないサロゲート(WTF-8 では妥当で、UTF-8 では不正)にする。
    // Windows の `Environ.Map.put` は、名前が WTF-8 として妥当であることを表明するので、`"\xff"` は
    // 置けない(層2 の Windows のジョブで表明に当たった)。Windows で実際に渡りうる不正な名前もこの形である。
    try variables.put("\xed\xa0\x80", "ok");
    try variables.put("SUCHEME_GOOD", "ok");
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    var in: std.Io.Reader = .fixed("(import (scheme process-context)) (get-environment-variable \"SUCHEME_BAD\")\n(get-environment-variables)\n");
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    try std.testing.expectEqual(@as(u8, 0), try repl(std.testing.allocator, null, .{ .variables = &variables }, &in, &out, &err));
    try std.testing.expectEqualStrings("> > ((\"SUCHEME_GOOD\" . \"ok\"))\n> \n", out.buffered());
    try std.testing.expectEqualStrings("error: 1:35: value is not valid UTF-8 in get-environment-variable \"SUCHEME_BAD\"\n", err.buffered());
}

test "the command line of a program is its file and every argument after it, and an argument that is not UTF-8 is found" {
    const rest = [_][]const u8{ "-I", "lib", "prog.scm", "a", "-" };
    const index = classify(&rest).run_file;
    const command_line = programCommandLine(&rest, index);
    try std.testing.expectEqual(@as(usize, 3), command_line.len);
    for ([_][]const u8{ "prog.scm", "a", "-" }, command_line) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as(?usize, null), firstInvalidArgument(&.{ "prog.scm", "α" }));
    try std.testing.expectEqual(@as(?usize, 2), firstInvalidArgument(&.{ "prog.scm", "a", "\xff" }));
    try std.testing.expectEqual(@as(?usize, 0), firstInvalidArgument(&.{ "\xed\xa0\x80", "a" }));
    // 断るときの終了ステータスは、sysexits.h の EX_USAGE である(doc コメントの契約の表)。
    try std.testing.expectEqual(@as(u8, 64), exit_usage);
}

test "runFile reports that stdout could not take the output when the program exits, even with 0" {
    var room: [64]u8 = undefined;
    var out = failingStdout(&room);
    var eb: [256]u8 = undefined;
    const r = try runProgramTo("(import (scheme base) (scheme write) (scheme process-context))\n(display \"hi\")\n(exit 0)\n", &out, &eb);
    try std.testing.expectEqual(exit_io_error, r.status);
    try std.testing.expectEqualStrings("error: cannot write to standard output\n", r.err);
}

test "the exit status of exit is the low 8 bits of its code" {
    try std.testing.expectEqual(@as(u8, 0), exitStatus(0));
    try std.testing.expectEqual(@as(u8, 255), exitStatus(-1));
    try std.testing.expectEqual(@as(u8, 0), exitStatus(256));
    try std.testing.expectEqual(@as(u8, 255), exitStatus(std.math.maxInt(i32)));
}

/// A writer that, once it is given `trigger`, sends `SIGINT` (Linux); it keeps what it was given.
///
/// 評価の途中(`display` の書き込みの時点)に、端末の `Ctrl-C` の代わりの信号を送るための試験の道具である。
/// 書き込みは、機械の歩の間に起きるので、要求は、次の歩の前に見える。
const Trigger = struct {
    trigger: []const u8,
    seen: std.Io.Writer.Allocating,
    fired: bool = false,
    /// The `SIGINT` handler installed when the trigger fired.
    handler_at_fire: ?std.posix.Sigaction = null,
    /// Whether `eval_interrupt` was armed when the trigger fired.
    armed_at_fire: ?bool = null,
    interface: std.Io.Writer,

    fn init(trigger: []const u8) Trigger {
        return .{
            .trigger = trigger,
            .seen = .init(std.testing.allocator),
            .interface = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        };
    }

    fn deinit(self: *Trigger) void {
        self.seen.deinit();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Trigger = @fieldParentPtr("interface", w);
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
            self.armed_at_fire = eval_interrupt.isArmed();
            if (builtin.os.tag == .linux) {
                var current: std.posix.Sigaction = undefined;
                std.posix.sigaction(.INT, null, &current);
                self.handler_at_fire = current;
                // 実際の信号を送る(ハンドラが入っていれば、印が立つ)。
                std.posix.raise(.INT) catch {};
            }
        }
        return n;
    }
};

test "a Ctrl-C during a watched evaluation stops it through the signal handler, and an unwatched one leaves the handler alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // 起動したプロセスの `SIGINT` の設定を引き継がない。無視されていると、ハンドラが入らない
    // (docs/review/process-lessons.md の `term_posix` の件)。
    var saved: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &saved);
    defer std.posix.sigaction(.INT, &saved, null);
    const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &dfl, null);

    var session: Session = undefined;
    try session.init(std.testing.allocator, .{});
    defer session.deinit();
    var t: Trigger = .init("go");
    defer t.deinit();
    try std.testing.expectEqual(.ready, try session.feed("(import (scheme write)) (display \"go\") (let loop () (loop))"));
    const end = try evalWatched(&session, &t.interface, true);
    try std.testing.expectEqual(.interrupted, end);
    // 評価の間はハンドラが入り、終わると、前の設定に戻っている。
    try std.testing.expect(t.handler_at_fire.?.handler.handler != std.posix.SIG.DFL);
    try std.testing.expectEqual(true, t.armed_at_fire.?);
    try std.testing.expect(!eval_interrupt.isArmed());
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &after);
    try std.testing.expect(after.handler.handler == std.posix.SIG.DFL);

    // 見ない評価では、ハンドラを入れない。信号は送らず、そのときの設定だけを見る。
    var quiet: Trigger = .init("go");
    defer quiet.deinit();
    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &ign, null);
    // 信号を送ると、無視されて評価は止まらない。有限の式にして、設定だけを確かめる。
    try std.testing.expectEqual(.ready, try session.feed("(import (scheme write)) (display \"go\")"));
    const finished = try evalWatched(&session, &quiet.interface, false);
    try std.testing.expectEqual(.finished, finished);
    try std.testing.expect(quiet.handler_at_fire.?.handler.handler == std.posix.SIG.IGN);
    try std.testing.expectEqual(false, quiet.armed_at_fire.?);
}

/// A writer that records whether `eval_interrupt` was armed when the program wrote `trigger`.
const ArmProbe = struct {
    trigger: []const u8,
    armed_at_write: ?bool = null,
    interface: std.Io.Writer,

    fn init(trigger: []const u8) ArmProbe {
        return .{ .trigger = trigger, .interface = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ArmProbe = @fieldParentPtr("interface", w);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            if (std.mem.indexOf(u8, d, self.trigger) != null) self.armed_at_write = eval_interrupt.isArmed();
            n += d.len;
        }
        const last = data[data.len - 1];
        if (std.mem.indexOf(u8, last, self.trigger) != null) self.armed_at_write = eval_interrupt.isArmed();
        return n + last.len * splat;
    }
};

test "the repl over a plain reader (a pipe or a file) does not arm the interrupt handler during an evaluation" {
    var in: std.Io.Reader = .fixed("(import (scheme write))\n(display \"go\")\n");
    var probe: ArmProbe = .init("go");
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var reader: LineReader = .{ .dumb = .{ .in = &in } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &probe.interface, &err.writer);
    // 評価が `go` を書いた時点で、ハンドラの対象は差されていない。書かれたこと自体も確かめる。
    try std.testing.expectEqual(false, probe.armed_at_write.?);
    try std.testing.expect(!eval_interrupt.isArmed());
}

test "the notice for a stopped evaluation is on stderr after a line break, and the output so far is flushed first" {
    var out_buf: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [64]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try out.writeAll("abc");
    try reportInterrupted(&out, &err);
    try std.testing.expectEqualStrings("\ninterrupted\n", err.buffered());
    try std.testing.expectEqualStrings("abc", out.buffered());
}

test "the repl goes on through an evaluation that takes more than one slice" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 反復は予算の何倍もの歩数を使うので、評価は何周かに分かれる。値は最後の周で書かれる。
    const r = try replOver("(import (scheme write))\n(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) (begin (display \"done \") i)))\n(+ 1 2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > done 200000\n> 3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "an error after a slice boundary is reported with what was written before it, and the repl goes on" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(import (scheme write))\n(let loop ((i 0)) (if (< i 200000) (loop (+ i 1)) (begin (display \"before \") (car i))))\n42\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > before > 42\n> \n", r.out);
    try std.testing.expectEqualStrings("error: 1:78: wrong type of argument to car 200000\n", r.err);
}

test "read and read-line in the repl take the lines the repl has not read yet" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // `(read)` は次の行のデータを取り、REPL はその行を評価しない。データの後ろの改行は残るので、
    // REPL は次に空の行を読み、プロンプトだけを出す。
    const r = try replOver("(import (scheme read)) (read)\n(a b)\n(read-line)\nthe line\n(eof-object? (read))\n", &ob, &eb);
    try std.testing.expectEqualStrings("> (a b)\n> > \"the line\"\n> #t\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl prints each line's results after a prompt" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1 2)\n1 2\n", &ob, &eb);
    try std.testing.expectEqualStrings("> 3\n> 1\n2\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl reads a last line with no newline" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1 2)", &ob, &eb);
    try std.testing.expectEqualStrings("> 3\n> \n", r.out);
}

test "repl prints nothing for a line of only a comment and goes on" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("; コメント\n(+ 1 2) ; 足す\n;\n\n  ; 空白つき\n42\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > 3\n> > > > 42\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl reports an error and goes on to the next line" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 閉じていない式は継続行になるので、ここでは使わない。構文エラーは継続せず、
    // その行で報告される。
    const r = try replOver("(foo)\n)\n42\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > > 42\n> \n", r.out);
    try std.testing.expectEqualStrings("error: 1:1: unbound variable: foo\nerror: unexpected )\n", r.err);
}

test "repl joins the lines of an unfinished expression and prompts for each" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1\n2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... 3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl reads a definition over several lines, then goes on" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(define (f x)\n  (+ x 1))\n(f 1)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... > 2\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl keeps asking while the expression stays open" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 入れ子と空行。空行も継続の一部である。
    const r = try replOver("(+ 1\n\n  (+ 2\n3))\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... ... ... 6\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
    // `'` の直後。
    const q = try replOver("'\n(a)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... (a)\n> \n", q.out);
    // ドットの直後。
    const d = try replOver("'(1 .\n2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... (1 . 2)\n> \n", d.out);
    // ベクタの途中。
    const v = try replOver("'#(1\n2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... #(1 2)\n> \n", v.out);
    try std.testing.expectEqualStrings("", v.err);
}

test "repl keeps the newline between lines, so a string can span them" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("\"a\nb\"\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... \"a\\nb\"\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl does not count a paren in a comment or a string when it decides to continue" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1 ; )\n2)\n(quote \")\"\n)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... 3\n> ... \")\"\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl reports a syntax error at once instead of asking for more" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver(")\n(a . )\n#z\n(a ')\n(+ 1 2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > > > > 3\n> \n", r.out);
    try std.testing.expectEqualStrings(
        "error: unexpected )\nerror: unexpected .\nerror: unreadable token\nerror: quote needs a datum\n",
        r.err,
    );
}

test "repl drops what it kept when the expression ends in an error" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(foo\n)\n42\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... > 42\n> \n", r.out);
    try std.testing.expectEqualStrings("error: 1:1: unbound variable: foo\n", r.err);
}

test "repl prints nothing for a comment or a blank line while no expression is open" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("\n; c\n  \n(+ 1\n; c\n2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > > > ... ... 3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl evaluates a line with several expressions only once it is closed" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 閉じた先頭の式の出力も、行全体が閉じるまで出ない。
    const r = try replOver("1 (+ 1\n2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... 1\n3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl does not continue a line that ends inside a character or a hex escape" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // REPL は保留に改行を足すので、行末の `#\` は改行文字になる。
    const c = try replOver("#\\\n(+ 1 2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> #\\newline\n> 3\n> \n", c.out);
    try std.testing.expectEqualStrings("", c.err);
    // 行末の `\x41` は、改行と合わせて不正なエスケープになる。継続行にならず、
    // 次の行は新しい入力である。
    var ob2: [256]u8 = undefined;
    var eb2: [256]u8 = undefined;
    const x = try replOver("\"a\\x41\n(+ 1 2)\n", &ob2, &eb2);
    try std.testing.expectEqualStrings("> > 3\n> \n", x.out);
    try std.testing.expectEqualStrings("error: invalid escape in string\n", x.err);
}

test "repl continues a string whose line ends in a line continuation" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 行末の `\` は、保留に足した改行と合わせて行継続になる(R7RS 6.7)。文字列は閉じて
    // いないので、次の行を求め、次の行の先頭の空白は文字列に入らない。
    const b = try replOver("\"a\\\n   b\"\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... \"ab\"\n> \n", b.out);
    try std.testing.expectEqualStrings("", b.err);
}

test "repl reports unexpected end of input when the input ends inside an expression" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1\n", &ob, &eb);
    try std.testing.expectEqualStrings("> ... \n", r.out);
    try std.testing.expectEqualStrings("error: unexpected end of input\n", r.err);
    // 最後の行に改行が無くても、同じである。
    var ob2: [256]u8 = undefined;
    var eb2: [256]u8 = undefined;
    const r2 = try replOver("1\n(+ 1\n 2", &ob2, &eb2);
    try std.testing.expectEqualStrings("> 1\n> ... ... \n", r2.out);
    try std.testing.expectEqualStrings("error: unexpected end of input\n", r2.err);
}

test "repl does not report the end of input after a finished expression" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(+ 1\n2)", &ob, &eb);
    try std.testing.expectEqualStrings("> ... 3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

/// `n` spaces.
fn spaces(n: usize) ![]u8 {
    const s = try std.testing.allocator.alloc(u8, n);
    @memset(s, ' ');
    return s;
}

test "repl keeps an expression of exactly max_line bytes, newline included" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // "(+ 1\n" の 5 バイトと、空白と ")" と改行を足して max_line になる。
    const pad = try spaces(max_line - 7);
    defer std.testing.allocator.free(pad);
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ "(+ 1\n", pad, ")\n" });
    defer std.testing.allocator.free(input);
    const r = try replOver(input, &ob, &eb);
    try std.testing.expectEqualStrings("> ... 1\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl drops an expression that is one byte over max_line and reports it" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const pad = try spaces(max_line - 6);
    defer std.testing.allocator.free(pad);
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ "(+ 1\n", pad, ")\n7\n" });
    defer std.testing.allocator.free(input);
    const r = try replOver(input, &ob, &eb);
    try std.testing.expectEqualStrings("> ... > 7\n> \n", r.out);
    try std.testing.expectEqualStrings("error: the input does not fit in 65536 bytes, newline included\n", r.err);
}

test "repl reads the lines after a dropped expression as new input" {
    var ob: [1024]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 1024 バイトの空白の行を続けると、64 行目で上限を超える。残りの行は新しい入力になる。
    const blank = try spaces(1023);
    defer std.testing.allocator.free(blank);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(std.testing.allocator);
    try input.appendSlice(std.testing.allocator, "(\n");
    for (0..70) |_| {
        try input.appendSlice(std.testing.allocator, blank);
        try input.append(std.testing.allocator, '\n');
    }
    try input.appendSlice(std.testing.allocator, "7\n");
    const r = try replOver(input.items, &ob, &eb);
    try std.testing.expectEqualStrings("error: the input does not fit in 65536 bytes, newline included\n", r.err);
    try std.testing.expectEqual(64, std.mem.count(u8, r.out, "... "));
    try std.testing.expect(std.mem.endsWith(u8, r.out, "> 7\n> \n"));
}

test "repl drops the line that goes over max_line whole, even its part after the close" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    // 保留が max_line - 4 バイトのとき、行 ") 7" は改行を含めて 4 バイトで、ちょうど収まる。
    // `)` が式を閉じて 1 を出し、7 が評価される。
    const fits_pad = try spaces(max_line - 10);
    defer std.testing.allocator.free(fits_pad);
    const fits_input = try std.mem.concat(std.testing.allocator, u8, &.{ "(+ 1\n", fits_pad, "\n) 7\n" });
    defer std.testing.allocator.free(fits_input);
    const fits = try replOver(fits_input, &ob, &eb);
    try std.testing.expectEqualStrings("> ... ... 1\n7\n> \n", fits.out);
    try std.testing.expectEqualStrings("", fits.err);
    // 保留が 1 バイト増えると同じ行が超え、行ごと捨てられる。7 は評価されない。
    const over_pad = try spaces(max_line - 9);
    defer std.testing.allocator.free(over_pad);
    const over_input = try std.mem.concat(std.testing.allocator, u8, &.{ "(+ 1\n", over_pad, "\n) 7\n8\n" });
    defer std.testing.allocator.free(over_input);
    const over = try replOver(over_input, &ob, &eb);
    try std.testing.expectEqualStrings("> ... ... > 8\n> \n", over.out);
    try std.testing.expectEqualStrings("error: the input does not fit in 65536 bytes, newline included\n", over.err);
}

test "repl evaluates the finished pieces of a dropped expression" {
    var ob: [1024]u8 = undefined;
    var eb: [256]u8 = undefined;
    const blank = try spaces(1023);
    defer std.testing.allocator.free(blank);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(std.testing.allocator);
    try input.appendSlice(std.testing.allocator, "(define total 5)\n(begin\n");
    for (0..70) |_| {
        try input.appendSlice(std.testing.allocator, blank);
        try input.append(std.testing.allocator, '\n');
    }
    // 捨てた式 `(begin ...)` の尾である。`(set! total 0)` は完結しているので最上位で
    // 評価され、total が変わる。閉じ括弧は構文エラーとして報告される。
    try input.appendSlice(std.testing.allocator, "(set! total 0)\n)\ntotal\n");
    const r = try replOver(input.items, &ob, &eb);
    try std.testing.expectEqualStrings(
        "error: the input does not fit in 65536 bytes, newline included\nerror: unexpected )\n",
        r.err,
    );
    try std.testing.expect(std.mem.endsWith(u8, r.out, "> > > 0\n> \n"));
}

test "repl drops what it kept when a line is longer than it reads" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const long = try std.testing.allocator.alloc(u8, max_line + 1);
    defer std.testing.allocator.free(long);
    @memset(long, '1');
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ "(\n", long, "\n7\n" });
    defer std.testing.allocator.free(input);
    var in_buf: [max_line]u8 = undefined;
    var src: std.Io.Reader = .fixed(input);
    var in = src.limited(.unlimited, &in_buf);
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    _ = try repl(std.testing.allocator, null, .{}, &in.interface, &out, &err);
    // 保留の "(" は捨てられるので、7 は新しい入力として評価され、終わりでも報告されない。
    try std.testing.expectEqualStrings("> ... > 7\n> \n", out.buffered());
    try std.testing.expectEqualStrings("error: the line does not fit in 65536 bytes, newline included\n", err.buffered());
}

test "repl skips a line longer than it reads and goes on" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const long = try std.testing.allocator.alloc(u8, max_line + 1);
    defer std.testing.allocator.free(long);
    @memset(long, '1');
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ long, "\n7\n" });
    defer std.testing.allocator.free(input);
    // 固定リーダのバッファは入力の全体なので、上限になるのはリーダのではなく
    // stdin のバッファである。リーダに max_line のバッファを与える。

    var in_buf: [max_line]u8 = undefined;
    var src: std.Io.Reader = .fixed(input);
    var in = src.limited(.unlimited, &in_buf);
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    _ = try repl(std.testing.allocator, null, .{}, &in.interface, &out, &err);
    try std.testing.expectEqualStrings("> > 7\n> \n", out.buffered());
    try std.testing.expectEqualStrings("error: the line does not fit in 65536 bytes, newline included\n", err.buffered());
}

test "repl reads the longest line that fits, newline included" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const fits = try std.testing.allocator.alloc(u8, max_line);
    defer std.testing.allocator.free(fits);
    @memset(fits, ' ');
    fits[max_line - 2] = '5';
    fits[max_line - 1] = '\n';
    var in_buf: [max_line]u8 = undefined;
    var src: std.Io.Reader = .fixed(fits);
    var in = src.limited(.unlimited, &in_buf);
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    _ = try repl(std.testing.allocator, null, .{}, &in.interface, &out, &err);
    try std.testing.expectEqualStrings("> 5\n> \n", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
}

test "repl keeps a definition for the lines after it" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(define x 40)\n(+ x 2)\n(+ y 1)\n(define y 1)\n(+ x y)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > 42\n> > > 41\n> \n", r.out);
    try std.testing.expectEqualStrings("error: 1:1: unbound variable: y\n", r.err);
}

test "repl imports a library from a file beneath the roots it is given, and reports one that is not there" {
    var tree: sucheme.resolve.Tree = undefined;
    try tree.init(std.testing.allocator);
    defer tree.deinit(std.testing.allocator);
    try tree.write("foo/bar.sld", "(define-library (foo bar) (export f) (import (scheme base)) (begin (define (f) 7)))");
    var input: std.Io.Reader = .fixed("(import (foo bar))\n(f)\n(import (foo baz))\n(f)\n");
    var ob: [128]u8 = undefined;
    var eb: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&ob);
    var err: std.Io.Writer = .fixed(&eb);
    _ = try repl(std.testing.allocator, .{ .io = std.testing.io, .roots = &tree.roots }, .{}, &input, &out, &err);
    try std.testing.expectEqualStrings("> > 7\n> > 7\n> \n", out.buffered());
    try std.testing.expectEqualStrings("error: 1:1: unknown library: (foo baz)\n", err.buffered());
}

/// Writes `text` to a file in a fresh directory and runs it; returns the status and stderr.
fn runProgram(text: []const u8, err_buf: []u8) !struct { status: u8, err: []const u8 } {
    var ob: [256]u8 = undefined;
    const r = try runProgramWithOutput(text, &ob, err_buf);
    return .{ .status = r.status, .err = r.err };
}

/// Writes `text` to a file in a fresh directory and runs it; returns the status, stdout
/// and stderr.
fn runProgramWithOutput(text: []const u8, out_buf: []u8, err_buf: []u8) !struct { status: u8, out: []const u8, err: []const u8 } {
    var out: std.Io.Writer = .fixed(out_buf);
    const r = try runProgramTo(text, &out, err_buf);
    return .{ .status = r.status, .out = out.buffered(), .err = r.err };
}

/// Writes `text` to a file in a fresh directory and runs it with `out` as stdout;
/// returns the status and stderr.
fn runProgramTo(text: []const u8, out: *std.Io.Writer, err_buf: []u8) !struct { status: u8, err: []const u8 } {
    var err: std.Io.Writer = .fixed(err_buf);
    const status = try runProgramToBoth(text, out, &err);
    return .{ .status = status, .err = err.buffered() };
}

/// A writer that keeps up to `buffer` bytes and fails when it has to write them out,
/// like stdout that is closed or full.
fn failingStdout(buffer: []u8) std.Io.Writer {
    const failing = struct {
        fn drain(_: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
            return error.WriteFailed;
        }
    };
    return .{ .vtable = &.{ .drain = failing.drain }, .buffer = buffer };
}

/// What reaches a terminal, in the order the writers write it out.
const Terminal = struct {
    bytes: [512]u8 = undefined,
    len: usize = 0,

    fn shown(self: *const Terminal) []const u8 {
        return self.bytes[0..self.len];
    }

    fn append(self: *Terminal, bytes: []const u8) void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
};

/// A writer that keeps up to `buffer` bytes and puts them on `terminal` only when it writes
/// them out, like stdout or stderr that is buffered.
/// Why: `std.Io.Writer.fixed` の `flush` は何もしないので、書き出しを忘れても、書き出しの
/// 順序を誤っても、テストに見えない。
const TerminalWriter = struct {
    terminal: *Terminal,
    interface: std.Io.Writer,

    fn init(terminal: *Terminal, buffer: []u8) TerminalWriter {
        return .{ .terminal = terminal, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *TerminalWriter = @alignCast(@fieldParentPtr("interface", w));
        self.terminal.append(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.terminal.append(bytes);
            n += bytes.len;
        }
        for (0..splat) |_| {
            self.terminal.append(data[data.len - 1]);
            n += data[data.len - 1].len;
        }
        return n;
    }
};

/// Runs `text` from a file with `out` as stdout and `err` as stderr; returns the status.
fn runProgramToBoth(text: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prog.scm", .data = text });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, "prog.scm" });
    defer std.testing.allocator.free(path);
    return runFile(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, path, .{}, out, err);
}

test "runFile writes stderr out, after what the program wrote to stdout" {
    // 実行時エラー: プログラムの出力が先に見え、説明がそのあとに続く。
    // 標準エラーの領域は、説明が書き出すまで残るよう、説明より大きくする。
    var t1: Terminal = .{};
    var ob1: [16]u8 = undefined;
    var eb1: [128]u8 = undefined;
    var out1: TerminalWriter = .init(&t1, &ob1);
    var err1: TerminalWriter = .init(&t1, &eb1);
    const s1 = try runProgramToBoth("(import (scheme base) (scheme write))\n(display \"hello\")\n(car 1)\n", &out1.interface, &err1.interface);
    try std.testing.expectEqual(exit_runtime_error, s1);
    // 説明は、実行したファイルの位置(絶対パス:行:桁)から始まる(ADR-0054)。パスは OS で形が違うので、
    // 前後だけを見る。
    try std.testing.expect(std.mem.startsWith(u8, t1.shown(), "helloerror: "));
    try std.testing.expect(std.mem.endsWith(u8, t1.shown(), "prog.scm:3:1: wrong type of argument to car 1\n"));
    // 標準出力に書けない: 診断は書き出されている。
    var t2: Terminal = .{};
    var ob2: [4]u8 = undefined;
    var eb2: [128]u8 = undefined;
    var out2 = failingStdout(&ob2);
    var err2: TerminalWriter = .init(&t2, &eb2);
    const s2 = try runProgramToBoth("(import (scheme base) (scheme write))\n(display \"hello\")\n", &out2, &err2.interface);
    try std.testing.expectEqual(exit_io_error, s2);
    try std.testing.expectEqualStrings("error: cannot write to standard output\n", t2.shown());
    // 実行時エラーと重なる: 2つの説明が、どちらも書き出されている。
    var t3: Terminal = .{};
    var ob3: [64]u8 = undefined;
    var eb3: [128]u8 = undefined;
    var out3 = failingStdout(&ob3);
    var err3: TerminalWriter = .init(&t3, &eb3);
    const s3 = try runProgramToBoth("(import (scheme base) (scheme write))\n(display \"hello\")\n(car 1)\n", &out3, &err3.interface);
    try std.testing.expectEqual(exit_runtime_error, s3);
    try std.testing.expect(std.mem.startsWith(u8, t3.shown(), "error: "));
    try std.testing.expect(std.mem.endsWith(u8, t3.shown(), "prog.scm:3:1: wrong type of argument to car 1\nerror: cannot write to standard output\n"));
}

test "what a program writes to stdout and to the error port shows on the terminal in the order it was written" {
    // 標準出力の領域は、書き出さなければ全部ためられる大きさにする。順序が保たれるのは、
    // 標準エラーへの書き込みの前に標準出力を書き出すからで、領域が満ちたからではない。
    var t: Terminal = .{};
    var ob: [128]u8 = undefined;
    var eb: [128]u8 = undefined;
    var out: TerminalWriter = .init(&t, &ob);
    var err: TerminalWriter = .init(&t, &eb);
    const s = try runProgramToBoth("(import (scheme base) (scheme write))\n(display \"a\")\n(write-string \"B\" (current-error-port))\n(display \"c\")\n(write 'D (current-error-port))\n(display \"e\")\n", &out.interface, &err.interface);
    try std.testing.expectEqual(@as(u8, 0), s);
    try std.testing.expectEqualStrings("aBcDe", t.shown());
}

test "the repl writes what goes to the error port to stderr, in order with the prompts and the results" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(import (scheme base) (scheme write))\n(begin (display \"a\") (write-string \"B\" (current-error-port)) 1)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > a1\n> \n", r.out);
    try std.testing.expectEqualStrings("B", r.err);
    // 端末の上では、結果の前に、書いた順に並ぶ。
    var t: Terminal = .{};
    var tob: [256]u8 = undefined;
    var teb: [256]u8 = undefined;
    var out: TerminalWriter = .init(&t, &tob);
    var err: TerminalWriter = .init(&t, &teb);
    var in: std.Io.Reader = .fixed("(import (scheme base) (scheme write))\n(begin (display \"a\") (write-string \"B\" (current-error-port)) (display \"c\") 1)\n");
    _ = try repl(std.testing.allocator, null, .{}, &in, &out.interface, &err.interface);
    try std.testing.expectEqualStrings("> > aBc1\n> \n", t.shown());
}

test "runFile reports output it cannot write to stdout, and exits 74" {
    // 書き手の領域より多く書くと、プログラムの途中で書けなくなる。
    var small: [4]u8 = undefined;
    var out = failingStdout(&small);
    var eb: [256]u8 = undefined;
    const r = try runProgramTo("(import (scheme base) (scheme write))\n(display \"hello\")\n(display \"never\")\n", &out, &eb);
    try std.testing.expectEqual(exit_io_error, r.status);
    try std.testing.expectEqual(@as(u8, 74), exit_io_error);
    try std.testing.expectEqualStrings("error: cannot write to standard output\n", r.err);
    // 書いたものが領域に収まっても、終わりの書き出しで失敗すれば、同じである。
    var room: [64]u8 = undefined;
    var out2 = failingStdout(&room);
    const r2 = try runProgramTo("(import (scheme base) (scheme write))\n(display \"hi\")\n", &out2, &eb);
    try std.testing.expectEqual(exit_io_error, r2.status);
    try std.testing.expectEqualStrings("error: cannot write to standard output\n", r2.err);
}

test "runFile keeps the description of a runtime error when stdout cannot be written either" {
    var room: [64]u8 = undefined;
    var out = failingStdout(&room);
    var eb: [256]u8 = undefined;
    const r = try runProgramTo("(import (scheme base) (scheme write))\n(display \"hi\")\n(car 1)\n", &out, &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.err, "error: "));
    try std.testing.expect(std.mem.endsWith(u8, r.err, "prog.scm:3:1: wrong type of argument to car 1\nerror: cannot write to standard output\n"));
}

test "runFile writes what the program writes to the console to stdout, and not the values" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try runProgramWithOutput("(import (scheme base) (scheme write))\n(display \"hi\")\n(newline)\n42\n(write-string \"x\" (current-error-port))\n", &ob, &eb);
    try std.testing.expectEqual(@as(u8, 0), r.status);
    // 式の値 42 は書かない。標準エラーへの書き込みは、標準エラーに出る(スライス 5t)。
    try std.testing.expectEqualStrings("hi\n", r.out);
    try std.testing.expectEqualStrings("x", r.err);
}

test "runFile keeps what the program wrote before an error, ahead of the description" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try runProgramWithOutput("(import (scheme base) (scheme write))\n(display \"before\")\n(car 1)\n(display \"after\")\n", &ob, &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    try std.testing.expectEqualStrings("before", r.out);
    try std.testing.expect(std.mem.startsWith(u8, r.err, "error: "));
    try std.testing.expect(std.mem.endsWith(u8, r.err, "prog.scm:3:1: wrong type of argument to car 1\n"));
}

test "runFile runs a program that starts with an import, prints nothing, and exits 0" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(import (scheme base))\n(define x 41)\n(+ x 1)\n", &eb);
    try std.testing.expectEqual(@as(u8, 0), r.status);
    try std.testing.expectEqualStrings("", r.err);
}

test "runFile runs a program that does not start with an import, in the REPL's environment" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1)))))\n(f 10)\n", &eb);
    try std.testing.expectEqual(@as(u8, 0), r.status);
    try std.testing.expectEqualStrings("", r.err);
}

test "runFile stops at the first error with status 1, after the effects before it" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(define x 1)\n(car x)\n(undefined-after-the-error)\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    // 実行時の誤りも、誤りを起こした呼び出し `(car x)` の位置を持つ。
    try std.testing.expect(std.mem.startsWith(u8, r.err, "error: "));
    try std.testing.expect(std.mem.endsWith(u8, r.err, "prog.scm:2:1: wrong type of argument to car 1\n"));
}

test "runFile reports an unbound variable and a syntax error with status 1" {
    var eb: [256]u8 = undefined;
    const unbound = try runProgram("(foo)\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, unbound.status);
    try std.testing.expect(std.mem.startsWith(u8, unbound.err, "error: "));
    try std.testing.expect(std.mem.endsWith(u8, unbound.err, "prog.scm:1:1: unbound variable: foo\n"));
    const unclosed = try runProgram("(define x 1\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, unclosed.status);
    try std.testing.expect(std.mem.startsWith(u8, unclosed.err, "error: "));
}

test "runFile puts the place in the file before an error the expander raises" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(define x 1)\n(define (f)\n  (if))\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    // パスは一時ディレクトリの絶対パスで、形が OS で違う(Windows はドライブ文字で始まる)ので、
    // 名前のあとだけを見る。行と桁は、`(if)` の `(` の位置である。
    try std.testing.expect(std.mem.startsWith(u8, r.err, "error: "));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "error: prog.scm") == null);
    try std.testing.expect(std.mem.endsWith(u8, r.err, "prog.scm:3:3: bad if: expected (if test consequent) or (if test consequent alternative)\n"));
}

test "runFile reports a program that is not valid UTF-8 with status 1" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(define x \"\xff\")\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.err, "error: "));
}

test "runFile rejects (sucheme core), like the REPL does" {
    var eb: [256]u8 = undefined;
    const r = try runProgram("(import (sucheme core))\n", &eb);
    try std.testing.expectEqual(exit_runtime_error, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "(sucheme core)") != null);
}

test "runFile finds a library under a search root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "foo");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "foo/bar.sld",
        .data = "(define-library (foo bar) (export f) (import (scheme base)) (begin (define (f) 7)))",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prog.scm", .data = "(import (scheme base) (foo bar))\n(car (f))\n" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, "prog.scm" });
    defer std.testing.allocator.free(path);
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    var out: std.Io.Writer.Discarding = .init(&.{});
    const status = try runFile(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, path, .{}, &out.writer, &err);
    // `(f)` は 7 を返し、`(car 7)` が誤りになる。ライブラリが読めたことは、その誤りの種類で分かる。
    try std.testing.expectEqual(exit_runtime_error, status);
    try std.testing.expect(std.mem.startsWith(u8, err.buffered(), "error: "));
    try std.testing.expect(std.mem.endsWith(u8, err.buffered(), "prog.scm:2:1: wrong type of argument to car 7\n"));
}

test "runFile returns 66 for a file that is missing, and for a directory" {
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    var out: std.Io.Writer.Discarding = .init(&.{});
    const missing = try runFile(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{"."} }, "no-such-dir/no-such-file.scm", .{}, &out.writer, &err);
    try std.testing.expectEqual(exit_no_input, missing);
    try std.testing.expect(std.mem.startsWith(u8, err.buffered(), "error: cannot read no-such-dir/no-such-file.scm: "));
    var err2: std.Io.Writer = .fixed(&eb);
    const directory = try runFile(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{"."} }, ".", .{}, &out.writer, &err2);
    try std.testing.expectEqual(exit_no_input, directory);
}

test "runFile returns 66 for a file larger than the limit, and runs one at the limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const filler = try std.testing.allocator.alloc(u8, max_program_bytes + 1);
    defer std.testing.allocator.free(filler);
    @memset(filler, ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "over.scm", .data = filler });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fits.scm", .data = filler[0..max_program_bytes] });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const files: sucheme.resolve.Files = .{ .io = std.testing.io, .roots = &.{dir} };
    var eb: [256]u8 = undefined;
    for ([_]struct { name: []const u8, want: u8 }{ .{ .name = "over.scm", .want = exit_no_input }, .{ .name = "fits.scm", .want = 0 } }) |c| {
        const path = try std.fs.path.join(std.testing.allocator, &.{ dir, c.name });
        defer std.testing.allocator.free(path);
        var err: std.Io.Writer = .fixed(&eb);
        var out: std.Io.Writer.Discarding = .init(&.{});
        try std.testing.expectEqual(c.want, try runFile(std.testing.allocator, files, path, .{}, &out.writer, &err));
    }
}

/// Runs `text` as the program on stdin, read from a file the way `sucheme - < file` reads it, and returns the status.
fn runStdinText(text: []const u8, process: Process, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "in.scm", .data = text });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const file = try tmp.dir.openFile(std.testing.io, "in.scm", .{});
    defer file.close(std.testing.io);
    // パイプと同じく、位置を指定せずに先頭から順に読む。
    var buffer: [64]u8 = undefined;
    var in: std.Io.File.Reader = .initStreaming(file, std.testing.io, &buffer);
    return runStdin(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, process, &in, out, err);
}

test "runStdin runs the program on stdin with the arguments after the dash, and its read sees the end" {
    var ob: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&ob);
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    const command_line = [_][]const u8{ "-", "a", "--tui" };
    // プログラムの `read` と `read-char` は、読み終えた標準入力から読むので、ファイルの終わりを返す。
    const status = try runStdinText(
        \\(import (scheme base) (scheme write) (scheme read) (scheme process-context))
        \\(write (command-line))
        \\(write (eof-object? (read)))
        \\(write (eof-object? (read-char)))
        \\(exit 7)
        \\(display "never")
    , .{ .command_line = &command_line }, &out, &err);
    try std.testing.expectEqual(@as(u8, 7), status);
    try std.testing.expectEqualStrings("(\"-\" \"a\" \"--tui\")#t#t", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
}

/// A reader that, like a terminal, ends once and then gives more: `Ctrl-D` at the start of a line ends one read only.
const EndsOnce = struct {
    interface: std.Io.Reader,
    ended: bool = false,

    const more = "42\n";

    fn init(buffer: []u8) EndsOnce {
        return .{ .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = .{ w, limit };
        const self: *EndsOnce = @fieldParentPtr("interface", r);
        if (!self.ended) {
            self.ended = true;
            return error.EndOfStream;
        }
        @memcpy(r.buffer[0..more.len], more);
        r.seek = 0;
        r.end = more.len;
        return 0;
    }
};

test "the program on stdin reads the end, even from stdin that gives more after its end" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    // 入力の終わりまでがプログラムで、その後ろに続く `42` は、プログラムの `read` に渡らない。
    var buffer: [128]u8 = undefined;
    var in: EndsOnce = .init(&buffer);
    const program = "(import (scheme base) (scheme write) (scheme read))\n(write (read))\n(write (read-char))\n";
    @memcpy(buffer[0..program.len], program);
    in.interface.end = program.len;
    const no_cause: ?std.Io.File.Reader.Error = null;
    var ob: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&ob);
    var eb: [64]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    const status = try runInput(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, .{}, &in.interface, &no_cause, &out, &err);
    try std.testing.expectEqual(@as(u8, 0), status);
    try std.testing.expectEqualStrings("#<eof>#<eof>", out.buffered());
    try std.testing.expectEqualStrings("", err.buffered());
    // 対照: 読み手そのものは、終わりのあとに `42` を返す(試験の読み手が端末の形をしていること)。
    var after: [8]u8 = undefined;
    try std.testing.expectEqual(after.len, try in.interface.readSliceShort(&after));
    try std.testing.expectEqualStrings("42\n", after[0..3]);
}

test "runStdin names the place of an error <stdin>, and stops there with 1" {
    var ob: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&ob);
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    const status = try runStdinText("(import (scheme base) (scheme write))\n(display \"before\")\n  (car 1)\n(display \"after\")\n", .{}, &out, &err);
    try std.testing.expectEqual(exit_runtime_error, status);
    try std.testing.expectEqualStrings("before", out.buffered());
    try std.testing.expectEqualStrings("error: <stdin>:3:3: wrong type of argument to car 1\n", err.buffered());
}

test "runStdin returns 0 for an empty program" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    var eb: [64]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    try std.testing.expectEqual(@as(u8, 0), try runStdinText("", .{}, &out.writer, &err));
    try std.testing.expectEqualStrings("", err.buffered());
}

test "runStdin returns 66 for input larger than the limit, and runs input at the limit" {
    const filler = try std.testing.allocator.alloc(u8, max_program_bytes + 1);
    defer std.testing.allocator.free(filler);
    @memset(filler, ' ');
    var out: std.Io.Writer.Discarding = .init(&.{});
    var eb: [256]u8 = undefined;
    var over_err: std.Io.Writer = .fixed(&eb);
    try std.testing.expectEqual(exit_no_input, try runStdinText(filler, .{}, &out.writer, &over_err));
    try std.testing.expectEqualStrings("error: cannot read <stdin>: the input is larger than 1 MiB\n", over_err.buffered());
    var fits_err: std.Io.Writer = .fixed(&eb);
    try std.testing.expectEqual(@as(u8, 0), try runStdinText(filler[0..max_program_bytes], .{}, &out.writer, &fits_err));
    try std.testing.expectEqualStrings("", fits_err.buffered());
}

test "runStdin returns 66 for stdin that cannot be read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "d", .default_dir);
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    // ディレクトリは開けるが、読めない(`sucheme - < dir` の形)。
    // Why: Windows は、ディレクトリを読み取りのファイルとして開けないので、シェルもこの形の標準入力を作れない。
    const file = tmp.dir.openFile(std.testing.io, "d", .{}) catch |e| {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        return e;
    };
    defer file.close(std.testing.io);
    var buffer: [64]u8 = undefined;
    var in: std.Io.File.Reader = .initStreaming(file, std.testing.io, &buffer);
    var out: std.Io.Writer.Discarding = .init(&.{});
    var eb: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&eb);
    const status = try runStdin(std.testing.allocator, .{ .io = std.testing.io, .roots = &.{dir} }, .{}, &in, &out.writer, &err);
    try std.testing.expectEqual(exit_no_input, status);
    try std.testing.expect(std.mem.startsWith(u8, err.buffered(), "error: cannot read <stdin>: "));
    // 理由は、読み取りの誤りの名前である(`ReadFailed` のような包みの名前ではない)。
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "ReadFailed") == null);
    // Why: 名前は OS が返す誤りで決まる。Linux で確かめた形だけを、行の全体で固定する。
    if (builtin.os.tag == .linux) try std.testing.expectEqualStrings("error: cannot read <stdin>: IsDir\n", err.buffered());
}

/// 編集できる読み手で、台本の打鍵を REPL に通す。返すのは、REPL の出力(再描画の列を含む)と診断と、
/// 終わったあとの履歴の項目数である。
fn replRich(typed: []const u8, out: *std.Io.Writer.Allocating, err: *std.Io.Writer.Allocating) !usize {
    var script: line_editor.line_reader.Script = .{ .bytes = typed };
    var in: std.Io.Reader = .fixed("");
    var reader: LineReader = .{ .rich = .{
        .editor = .init(std.testing.allocator),
        .terminal = script.terminal(),
        .fallback = .{ .in = &in },
    } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &out.writer, &err.writer);
    // 生モードは、読んだ行ごとに入って出る。
    try std.testing.expectEqual(script.began, script.finished);
    return reader.rich.editor.history.len();
}

test "the editing repl evaluates an edited line, and continues an open expression on the next line" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // "(+ 1 2)" の 2 を Backspace で消して 3 にし、続く行で式を閉じる。
    const n = try replRich("(+ 1 2\x7f3\r)\r\x04", &out, &err);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "... ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n4\n") != null);
    try std.testing.expectEqualStrings("", err.written());
    // 閉じた式は、2行をつないだ1項目として記録される。
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "Ctrl-C in the editing repl drops what it kept, and the next expression starts afresh" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // "(+ 1" の保留は Ctrl-C で捨てられるので、"5" は継続でなく新しい式として評価される。
    const n = try replRich("(+ 1\r\x03" ++ "5\r\x04", &out, &err);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "^C\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n5\n") != null);
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "Ctrl-D in an open expression of the editing repl does nothing at the end of the text, and Ctrl-C drops the expression" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // 開いた式は編集バッファの中にあり、空でない。Ctrl-D は入力を終えず、続きを打てる。
    // Ctrl-C で捨てたあと、空の行の Ctrl-D で終わる。
    _ = try replRich("(+ 1\r\x04" ++ "1)\r\x03\x04", &out, &err);
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n2\n") != null);
}

test "the editing repl takes a multi-line expression as one, and a string literal keeps its newline" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // 文字列の中の Enter は、閉じていない式の中なので、文字列に改行が入る。
    const n = try replRich("(string-length \"a\rb\")\r\x04", &out, &err);
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n3\n") != null);
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "the editing repl recalls a multi-line expression with Up and evaluates it again" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    _ = try replRich("(define (f x)\r(* x 2))\r(f 4)\r\x1b[A\x1b[A\x1b[A\r(f 5)\r\x04", &out, &err);
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n8\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n10\n") != null);
}

test "the editing repl recalls the previous expression with Up" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    _ = try replRich("(define x 1)\r(set! x (+ x 1))\r\x1b[A\rx\r\x04", &out, &err);
    // set! を2回評価したので 3 になる。
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\n3\n\r\x1b[J> \r\x1b[2C\n"));
}

test "the editing repl keeps output that does not end a line, by starting the prompt on a new line" {
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var line_start: line_editor.line_reader.LineStart = .{};
    var out: line_editor.line_reader.LineTracker = .init(&sink.writer, &line_start);
    var script: line_editor.line_reader.Script = .{ .bytes = "(import (scheme write))\r(display \"tail\")\r\x04" };
    var in: std.Io.Reader = .fixed("");
    var reader: LineReader = .{ .rich = .{
        .editor = .init(std.testing.allocator),
        .terminal = script.terminal(),
        .fallback = .{ .in = &in },
        .line_start = &line_start,
    } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &out.interface, &err.writer);
    // "tail" のあとに改行が入ってから、次のプロンプトが行頭から描かれる。
    try std.testing.expect(std.mem.indexOf(u8, sink.written(), "tail\n\r\x1b[J> ") != null);
}

test "Tab in the editing repl completes the names the session has bound, including a definition made on an earlier line (9b-2)" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var script: line_editor.line_reader.Script = .{ .bytes = "(import (scheme base) (scheme write))\r(define zzz-long-name 7)\r(dis\t zzz-l\t)\r\x04" };
    var in: std.Io.Reader = .fixed("");
    var reader: LineReader = .{ .rich = .{
        .editor = .init(std.testing.allocator),
        .terminal = script.terminal(),
        .fallback = .{ .in = &in },
    } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &out.writer, &err.writer);
    try std.testing.expectEqualStrings("", err.written());
    // 補った式 `(display zzz-long-name)` が評価され、7 が出る。
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "7") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "(display zzz-long-name)") != null);
}

// 10a の特性化テスト。`Session` の切り出し(計画書 0032)の前に、REPL の出力を固定する。
// 期待値は、切り出しの前の実装が実際に出した値である。切り出しで変えてはならない。

test "repl writes each of several values on its own line, and nothing for none or for an unspecified value" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(values 1 2)\n(values)\n(if #f #f)\n(values 1 (if #f #f) 3)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> 1\n2\n> > > 1\n3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl writes the value of each kind of datum as write does" {
    var ob: [512]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("\"s\\n\"\n#\\a\n'sym\n'(1 \"x\" #\\b . 2)\n(vector 1 2)\n(lambda (x) x)\n3.5\n1/2\n", &ob, &eb);
    try std.testing.expectEqualStrings("> \"s\\n\"\n> #\\a\n> sym\n> (1 \"x\" #\\b . 2)\n> #(1 2)\n> #<procedure>\n> 3.5\n> 1/2\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

test "repl describes each kind of error on stderr, and goes on" {
    var ob: [256]u8 = undefined;
    var eb: [512]u8 = undefined;
    const r = try replOver("(car 1)\n(error \"boom\" 1 \"two\")\n(raise 'oops)\n(vector-ref (vector 1) 5)\n(undefined-name)\n(+ 1 2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > > > > > 3\n> \n", r.out);
    try std.testing.expectEqualStrings(
        "error: 1:1: wrong type of argument to car 1\n" ++
            "error: 1:1: boom 1 \"two\"\n" ++
            "error: 1:1: oops\n" ++
            "error: 1:1: argument out of range in vector-ref #(1) 5\n" ++
            "error: 1:1: unbound variable: undefined-name\n",
        r.err,
    );
}

test "repl keeps output that does not end a line, and the prompt follows it on the same line" {
    var ob: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const r = try replOver("(import (scheme write))\n(display \"x\")\n(begin (display \"y\") (newline))\n(+ 1 2)\n", &ob, &eb);
    try std.testing.expectEqualStrings("> > x> y\n> 3\n> \n", r.out);
    try std.testing.expectEqualStrings("", r.err);
}

/// A writer that raises `SIGINT` once it has been given `trigger`, and keeps what it was given.
///
/// 端末の `Ctrl-C` の代わりである。標準出力に書かれたものが、実際の信号を送る。
const RaiseOnWrite = struct {
    trigger: []const u8,
    seen: std.Io.Writer.Allocating,
    fired: bool = false,
    interface: std.Io.Writer,

    fn init(trigger: []const u8) RaiseOnWrite {
        return .{
            .trigger = trigger,
            .seen = .init(std.testing.allocator),
            .interface = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        };
    }

    fn deinit(self: *RaiseOnWrite) void {
        self.seen.deinit();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RaiseOnWrite = @fieldParentPtr("interface", w);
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
            if (builtin.os.tag == .linux) std.posix.raise(.INT) catch {};
        }
        return n;
    }
};

test "Ctrl-C during an evaluation in the editing repl stops it, says interrupted on stderr, and the repl goes on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // 起動したプロセスの `SIGINT` の設定を引き継がない(上の Ctrl-C の試験と同じ)。
    var saved: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &saved);
    defer std.posix.sigaction(.INT, &saved, null);
    const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &dfl, null);

    var out: RaiseOnWrite = .init("go!");
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // 入力のエコーに `go!` は現れない。評価が書いたときだけ、信号が立つ。
    var script: line_editor.line_reader.Script = .{ .bytes = "(import (scheme write))\r(begin (display (string-append \"g\" \"o!\")) (let loop () (loop)))\r(+ 1 2)\r\x04" };
    var in: std.Io.Reader = .fixed("");
    var reader: LineReader = .{ .rich = .{
        .editor = .init(std.testing.allocator),
        .terminal = script.terminal(),
        .fallback = .{ .in = &in },
    } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &out.interface, &err.writer);
    try std.testing.expect(out.fired);
    try std.testing.expectEqualStrings("\ninterrupted\n", err.written());
    // 中断のあとの式は、新しい入力として評価される。
    try std.testing.expect(std.mem.indexOf(u8, out.seen.written(), "\n3\n") != null);
    try std.testing.expect(!eval_interrupt.isArmed());
}

/// A buffered writer that logs what it drains as `<tag>text`, in one log shared with another writer.
///
/// 2つのストリームに、どの順に書き出されたか(`flush` の順)を見るための試験の道具である。
/// 溜まったものは、`flush` か、バッファが満杯になったときに、ログへ移る。
const OrderedSink = struct {
    log: *std.ArrayList(u8),
    tag: []const u8,
    buf: [256]u8 = undefined,
    interface: std.Io.Writer = undefined,

    fn start(self: *OrderedSink) void {
        self.interface = .{ .buffer = &self.buf, .vtable = &.{ .drain = drain } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *OrderedSink = @fieldParentPtr("interface", w);
        self.log.appendSlice(std.testing.allocator, self.tag) catch return error.WriteFailed;
        self.log.appendSlice(std.testing.allocator, w.buffered()) catch return error.WriteFailed;
        _ = w.consumeAll();
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.log.appendSlice(std.testing.allocator, d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.log.appendSlice(std.testing.allocator, last) catch return error.WriteFailed;
            n += last.len;
        }
        return n;
    }
};

test "the repl flushes the output so far before it writes the description of an error, and before it exits" {
    // 端末では、2つのストリームの順序が、書いた順に保たれなければならない。
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    var out: OrderedSink = .{ .log = &log, .tag = "<O>" };
    out.start();
    var err: OrderedSink = .{ .log = &log, .tag = "<E>" };
    err.start();
    var in: std.Io.Reader = .fixed("(import (scheme write))\n(begin (display \"mark\") (car 1))\n");
    var reader: LineReader = .{ .dumb = .{ .in = &in } };
    defer reader.deinit();
    _ = try replLines(std.testing.allocator, null, .{}, &reader, &in, &out.interface, &err.interface);
    const shown = std.mem.indexOf(u8, log.items, "mark") orelse return error.TestUnexpectedResult;
    const described = std.mem.indexOf(u8, log.items, "<E>error:") orelse return error.TestUnexpectedResult;
    try std.testing.expect(shown < described);

    var exit_log: std.ArrayList(u8) = .empty;
    defer exit_log.deinit(std.testing.allocator);
    var exit_out: OrderedSink = .{ .log = &exit_log, .tag = "<O>" };
    exit_out.start();
    var exit_err: OrderedSink = .{ .log = &exit_log, .tag = "<E>" };
    exit_err.start();
    var exit_in: std.Io.Reader = .fixed("(import (scheme process-context) (scheme write))\n(begin (display \"bye\") (exit 3))\n");
    var exit_reader: LineReader = .{ .dumb = .{ .in = &exit_in } };
    defer exit_reader.deinit();
    const status = try replLines(std.testing.allocator, null, .{}, &exit_reader, &exit_in, &exit_out.interface, &exit_err.interface);
    try std.testing.expectEqual(@as(u8, 3), status);
    // 返る前に書き出してあるので、`exit` までの出力は、ログに届いている。
    try std.testing.expect(std.mem.indexOf(u8, exit_log.items, "bye") != null);
}

test {
    std.testing.refAllDecls(@This());
}
