//! The indentation of a new line in the editor pane (docs/plans/0034-phase12-tui-for-daily-use.md, 12c).
//!
//! 編集の欄で `Enter` を押したときの、新しい行の字下げの桁を決める純粋な部品である(計画書 0034 の決定4)。
//! 規則は次のとおりで、見るのはカーソルの前のテキストだけである。
//!
//! - カーソルの前で閉じていない括弧が無いときは、0 桁(1 桁目)。
//! - カーソルが、文字列、縦棒の識別子、ブロックコメント、文字の本体の中にあるときは、0 桁。字下げの空白が、
//!   文字列などの中身になるのを避ける。
//! - 閉じていない最も内側の開き括弧の直後の語が、本体を持つ形の名前(`body_forms`)なら、括弧の桁から 2 桁。
//! - そうでなければ、最初の要素と同じ行に2つ目の要素があれば、2つ目の要素の桁(`(display (sq 3)` のあとは
//!   `(sq` の桁)。2つ目が無ければ、最初の要素の桁。括弧と同じ行に要素が無い(括弧が行末にある、または
//!   コメントだけが続く)ときは、括弧の次の桁。どの要素も、カーソルより前で終わるものだけを数える。
//!
//! 桁は、行の先頭からタブ位置で数える(`editor_view.column`)。括弧を数える規則は、行編集の括弧の対応と同じで、
//! `line_editor/parens.zig` の `enclosing` に任せる。

const std = @import("std");
const parens = @import("../line_editor/parens.zig");
const view = @import("editor_view.zig");

/// The names of the forms whose body is indented by two columns from their parenthesis.
///
/// Why: R7RS の構文のうち、本体(または節の並び)を持つものである。`if` や `cond` のように、引数が並ぶ形は
/// 入れない(2つ目の要素にそろえる)。利用者のマクロには効かない(計画書 0034 の決定4の欠点)。
pub const body_forms = [_][]const u8{
    "begin",
    "case",
    "case-lambda",
    "define",
    "define-library",
    "define-record-type",
    "define-syntax",
    "define-values",
    "delay",
    "delay-force",
    "do",
    "guard",
    "lambda",
    "let",
    "let*",
    "let*-values",
    "let-syntax",
    "let-values",
    "letrec",
    "letrec*",
    "letrec-syntax",
    "parameterize",
    "syntax-rules",
    "unless",
    "when",
};

/// The column, counted from 0, at which the line after a line break at `cursor` starts.
pub fn column(text: []const u8, cursor: usize) usize {
    const end = @min(cursor, text.len);
    const found = parens.enclosing(text, end);
    if (found.in_token) return 0;
    const open = found.open orelse return 0;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..open], '\n')) |i| i + 1 else 0;
    const open_col = view.column(text, line_start, open);
    // 括弧の直後の語。
    var word_end = open + 1;
    while (word_end < end and !isDelimiter(text[word_end])) word_end += 1;
    if (isBodyForm(text[open + 1 .. word_end])) return open_col + 2;
    // 括弧の後ろの最初の要素(同じ行の、カーソルより前)。
    const first = skipBlanks(text, open + 1, end);
    if (!startsElement(text, first, end)) return open_col + 1;
    const first_col = view.column(text, line_start, first);
    // 最初の要素と同じ行の、2つ目の要素。最初の要素がカーソルより前で終わらなければ、無いとみなす。
    const after = elementEnd(text, first, end) orelse return first_col;
    const second = skipBlanks(text, after, end);
    if (!startsElement(text, second, end)) return first_col;
    // 最初の要素が行をまたぐときは、2つ目の要素は最初の要素と同じ行に無い。
    if (std.mem.indexOfAny(u8, text[first..second], "\n\r") != null) return first_col;
    return view.column(text, line_start, second);
}

fn skipBlanks(text: []const u8, from: usize, end: usize) usize {
    var i = from;
    while (i < end and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return i;
}

/// Whether an element starts at `i`: not the end, a line break, or a comment.
fn startsElement(text: []const u8, i: usize, end: usize) bool {
    if (i >= end) return false;
    const c = text[i];
    if (c == '\n' or c == '\r' or c == ';' or c == ')') return false;
    if (c == '#' and i + 1 < end and (text[i + 1] == '|' or text[i + 1] == ';')) return false;
    return true;
}

/// Where the element that starts at `i` ends, or null when it does not end before `end`.
///
/// 引用の前置き(`'` `` ` `` `,` `,@`)と `#` の付いた括弧(`#(` `#u8(`)は、続く括弧までを1つの要素とする。
/// 文字列は閉じる `"` まで、それ以外は区切り文字までである。
fn elementEnd(text: []const u8, i: usize, end: usize) ?usize {
    var j = i;
    while (j < end and (text[j] == '\'' or text[j] == '`' or text[j] == ',' or text[j] == '@')) j += 1;
    if (j + 1 < end and text[j] == '#' and text[j + 1] == '(') j += 1;
    if (j + 3 < end and std.mem.startsWith(u8, text[j..], "#u8(")) j += 3;
    if (j >= end) return null;
    switch (text[j]) {
        '(' => {
            const close = parens.matching(text, j) orelse return null;
            return if (close < end) close + 1 else null;
        },
        '"' => {
            var k = j + 1;
            while (k < end) : (k += 1) {
                if (text[k] == '\\') {
                    k += 1;
                } else if (text[k] == '"') return k + 1;
            }
            return null;
        },
        else => {
            var k = j;
            // `#\(` のような文字は、最初の1文字が区切り文字でも要素の一部である。
            if (k + 2 < end and text[k] == '#' and text[k + 1] == '\\') k += 3;
            while (k < end and !isDelimiter(text[k])) k += 1;
            return k;
        },
    }
}

fn isBodyForm(word: []const u8) bool {
    for (body_forms) |name| {
        if (std.mem.eql(u8, name, word)) return true;
    }
    return false;
}

// Why: リーダの区切り文字と同じである(`line_editor/parens.zig` の `isDelimiter` と同じ写し)。
fn isDelimiter(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '|' or c == '(' or c == ')' or c == '"' or c == ';';
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

/// `@` の位置で改行したときの字下げの桁を比べる。`@` はテキストに入らない(`|` は縦棒の識別子に使う)。
fn expectColumn(expected: usize, marked: []const u8) !void {
    const bar = std.mem.indexOfScalar(u8, marked, '@').?;
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..bar], marked[0..bar]);
    @memcpy(buf[bar .. marked.len - 1], marked[bar + 1 ..]);
    const got = column(buf[0 .. marked.len - 1], bar);
    testing.expectEqual(expected, got) catch |e| {
        std.debug.print("column of {f}\n", .{std.zig.fmtString(marked)});
        return e;
    };
}

test "no open parenthesis before the cursor gives the first column" {
    try expectColumn(0, "@");
    try expectColumn(0, "(define x 1)@");
    try expectColumn(0, "(a) (b)@");
    try expectColumn(0, "  foo@");
    // 余分な `)` は、何も開かない。
    try expectColumn(0, "(a))@");
}

test "a body form indents two columns from its parenthesis" {
    try expectColumn(2, "(define (sq x)@");
    try expectColumn(2, "(lambda (x)@");
    try expectColumn(2, "(let ((a 1))@");
    try expectColumn(2, "(let*@");
    try expectColumn(2, "(define-record-type point@");
    try expectColumn(2, "(when ok@");
    try expectColumn(4, "(let ((a 1))\n  (when ok@");
    // 括弧の桁は、行の先頭から数える。
    try expectColumn(5, "   (lambda ()@");
    for (body_forms) |name| {
        var buf: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "(f (x)\n   ({s} a@", .{name});
        try expectColumn(5, s);
    }
}

test "any other form lines up with its second element on the same line" {
    try expectColumn(9, "(display x@");
    try expectColumn(4, "(if (< a b)@");
    try expectColumn(3, "(f (g x)@");
    try expectColumn(9, "(display (sq 3)@");
    try expectColumn(4, "'(1 2@");
    try expectColumn(4, "#(1 2@");
    // 3つ目以降の要素があっても、2つ目にそろえる。
    try expectColumn(3, "(f a b c@");
    // 括弧の後ろの空白とタブを飛ばす。
    try expectColumn(5, "(  a b@");
    try expectColumn(12, "(\tfoo bar@");
    try expectColumn(16, "(f\t\ta b@");
    // 語の一部だけが本体を持つ形の名前と同じでも、そろえるだけである。
    try expectColumn(14, "(define-thing a@");
    try expectColumn(6, "(lets a@");
    // 2つ目の要素の種類: 文字列、引用、ベクタ、バイトベクタ、文字。
    try expectColumn(3, "(f \"a b\"@");
    try expectColumn(3, "(f '(a b)@");
    try expectColumn(3, "(f `x@");
    try expectColumn(3, "(f #(1)@");
    try expectColumn(3, "(f #\\(@");
    // 最初の要素の種類: 括弧、引用、文字列、文字、ベクタ、バイトベクタ。
    try expectColumn(16, "((lambda (x) x) 3@");
    try expectColumn(6, "('(a) b@");
    try expectColumn(7, "(\"a b\" c@");
    try expectColumn(5, "(#\\( c@");
    try expectColumn(6, "(#(1) c@");
    try expectColumn(8, "(#u8(1) c@");
    try expectColumn(7, "(\"a\\\"\" c@");
}

test "without a second element on the same line, the first element is the column" {
    try expectColumn(1, "(f@");
    try expectColumn(1, "(display@");
    // 束縛の並びの中は、最初の束縛にそろう。
    try expectColumn(6, "(let ((a 1)@");
    // 括弧の直後の別の括弧も、最初の要素である。
    try expectColumn(1, "((lambda (x) x)@");
    // 2つ目の前のコメントは、要素ではない。
    try expectColumn(1, "(a ; (b@");
    try expectColumn(1, "(a #| (b |#@");
    try expectColumn(1, "(a #;@");
    // 2つ目の要素は、最初の要素と同じ行にあるものだけ。
    try expectColumn(1, "(f\n   x@");
    // 最初の要素が行をまたぐとき(括弧、文字列、引用、バイトベクタ)。
    try expectColumn(1, "((lambda (x)\n   x) 3@");
    try expectColumn(1, "(\"a\nb\" c@");
    try expectColumn(1, "('(a\n  b) c@");
    try expectColumn(1, "(#u8(1\n 2) x@");
    // 最初の要素がカーソルで終わるとき。
    try expectColumn(1, "(#u8@");
    try expectColumn(1, "(#\\(@");
}

test "a parenthesis at the end of its line, or followed only by a comment, indents one column past it" {
    try expectColumn(1, "(@");
    try expectColumn(4, "(a (@");
    try expectColumn(1, "(\n@");
    try expectColumn(1, "(  ; note@");
    try expectColumn(5, "(a b\n    (@");
    // 括弧の直後のカーソルでは、後ろの要素は次の行へ移るので、見ない。
    try expectColumn(1, "(@foo bar)");
    // 語はカーソルの前で切る。後ろに続く `define` は、本体を持つ形の名前として見ない。
    try expectColumn(1, "(@define x)");
}

test "the cursor inside a string, a block comment or an identifier in bars gives the first column" {
    try expectColumn(0, "(display \"a@");
    try expectColumn(0, "(a #| x@");
    try expectColumn(0, "(a |x@");
    // 閉じた文字列のあとは、括弧で決まる。
    try expectColumn(9, "(display \"a\"@");
    // コメントの中の括弧は数えない。
    try expectColumn(1, "(a ; (b@");
    try expectColumn(1, "(a #| (b |#@");
}

test "columns are counted with tab stops and wide characters" {
    try expectColumn(10, "\t(define x@");
    try expectColumn(11, "\t(f x@");
    try expectColumn(5, "(あ (b@");
    try expectColumn(3, "あ(f@");
}

test "the cursor past the end of the text counts as its end" {
    try testing.expectEqual(@as(usize, 2), column("(define", 100));
}
