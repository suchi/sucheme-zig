//! The top-level forms of the text in the editor pane, and the one to evaluate at the cursor (docs/plans/0033-phase11-editor.md, 11e).
//!
//! 編集の欄のテキストから、最上位の式(データ)の範囲を見つける純粋な部品である。評価するのはリーダで、ここは
//! 範囲を切り出すだけなので、字句の規則は、範囲の境界を決めるのに要る分だけを持つ(`line_editor/parens.zig`
//! と同じ考え)。文字列、縦棒の識別子、文字、行コメント、ブロックコメント、データコメント(`#;`)、略記の前置き
//! (`'` `` ` `` `,` `,@`)、ベクタとバイトベクタの開き(`#(` `#u8(`)を見分ける。
//!
//! 閉じていない式(括弧の閉じ忘れ、閉じていない文字列)は、テキストの末尾までを範囲とする。評価すると、
//! リーダがその誤りを、位置つきで報告する。

const std = @import("std");

/// A part of the text: the bytes from `start` up to `end`.
pub const Range = struct {
    start: usize,
    end: usize,
};

/// The top-level form to evaluate for `cursor`: the one that contains it, or else the last one that ends at or
/// before it. null when there is neither.
///
/// 「含む」は、始まりからカーソルまでがその式の中にあること(始まりの位置を含み、終わりの位置を含まない)。
/// カーソルが閉じ括弧の直後にあるときは、その式を選ぶ(打ち終えた直後に評価するため)。
pub fn formAt(text: []const u8, cursor: usize) ?Range {
    var forms: Forms = .{ .text = text };
    var before: ?Range = null;
    while (forms.next()) |r| {
        // 終わりを先に見る。間に空白の無い次の式(`(a)(b)` の `(b)`)は、カーソルの位置から始まるが、選ばない。
        if (r.end == cursor) return r;
        if (r.start <= cursor and cursor < r.end) return r;
        if (r.end < cursor) before = r else break;
    }
    return before;
}

/// Walks the text once and yields its top-level forms in order. データコメントで捨てた式は、返さない。
pub const Forms = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(self: *Forms) ?Range {
        // `#;` の数だけ、続く式を捨てる。
        var discard: usize = 0;
        while (true) {
            self.skipAtmosphere();
            if (self.pos >= self.text.len) return null;
            const t = self.text;
            if (t[self.pos] == '#' and self.pos + 1 < t.len and t[self.pos + 1] == ';') {
                self.pos += 2;
                discard += 1;
                continue;
            }
            if (t[self.pos] == ')') {
                // 対応する `(` の無い `)` は、式ではない。読み飛ばす(評価すれば、リーダが誤りを報告する)。
                self.pos += 1;
                continue;
            }
            const start = self.pos;
            self.skipDatum();
            if (discard > 0) {
                discard -= 1;
                continue;
            }
            return .{ .start = start, .end = self.pos };
        }
    }

    /// Skips whitespace and comments, and stops at the start of something else.
    fn skipAtmosphere(self: *Forms) void {
        const t = self.text;
        while (self.pos < t.len) {
            const c = t[self.pos];
            if (isWhitespace(c)) {
                self.pos += 1;
            } else if (c == ';') {
                self.skipLine();
            } else if (c == '#' and self.pos + 1 < t.len and t[self.pos + 1] == '|') {
                self.skipBlockComment();
            } else return;
        }
    }

    /// Skips one datum, with what it prefixes. 閉じていなければ、テキストの末尾まで進む。
    fn skipDatum(self: *Forms) void {
        const t = self.text;
        var depth: usize = 0;
        while (self.pos < t.len) {
            const c = t[self.pos];
            switch (c) {
                '(' => {
                    depth += 1;
                    self.pos += 1;
                    continue;
                },
                ')' => {
                    self.pos += 1;
                    if (depth == 0) return; // 式の外の `)` には来ない(`next` が読み飛ばす)。
                    depth -= 1;
                    if (depth == 0) return;
                    continue;
                },
                '\'', '`' => {
                    // 前置きは、続く式と1つである。
                    self.pos += 1;
                    continue;
                },
                ',' => {
                    self.pos += if (self.pos + 1 < t.len and t[self.pos + 1] == '@') 2 else 1;
                    continue;
                },
                '"', '|' => self.skipQuoted(c),
                ';' => {
                    self.skipLine();
                    continue;
                },
                '#' => {
                    const n: u8 = if (self.pos + 1 < t.len) t[self.pos + 1] else 0;
                    switch (n) {
                        '|' => {
                            self.skipBlockComment();
                            continue;
                        },
                        ';' => {
                            // データコメントは、続く式ごと空白と同じに扱う。前置きの直後(`'#;a b`)でも、
                            // 捨てる式を数えず、その次の式までを1つにする(リーダと同じ読み方)。
                            self.pos += 2;
                            self.skipAtmosphere();
                            self.skipDatum();
                            continue;
                        },
                        '\\' => self.skipCharacter(),
                        '(' => {
                            self.pos += 1;
                            continue;
                        },
                        'u' => if (std.mem.startsWith(u8, t[self.pos..], "#u8(")) {
                            self.pos += 3;
                            continue;
                        } else self.skipAtom(),
                        '0'...'9' => {
                            // データのラベル(`#0=`)は、`'` と同じく、続く式の前置きである。参照(`#0#`)は原子。
                            var i = self.pos + 1;
                            while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
                            if (i < t.len and t[i] == '=') {
                                self.pos = i + 1;
                                continue;
                            }
                            self.skipAtom();
                        },
                        else => self.skipAtom(),
                    }
                },
                else => if (isWhitespace(c)) {
                    self.pos += 1;
                    continue;
                } else self.skipAtom(),
            }
            // 1つのトークンを読み終えた。括弧の外なら、式はここで終わる。
            if (depth == 0) return;
        }
    }

    fn skipLine(self: *Forms) void {
        while (self.pos < self.text.len and self.text[self.pos] != '\n') self.pos += 1;
    }

    /// 文字列(`"`)か縦棒の識別子(`|`)。バックスラッシュは次のバイトを読み飛ばす。
    fn skipQuoted(self: *Forms, mark: u8) void {
        const t = self.text;
        self.pos += 1;
        while (self.pos < t.len) {
            const c = t[self.pos];
            self.pos += 1;
            if (c == mark) return;
            if (c == '\\') self.pos = @min(self.pos + 1, t.len);
        }
    }

    /// ネストするブロックコメント。閉じていなければ、末尾まで進む。
    fn skipBlockComment(self: *Forms) void {
        const t = self.text;
        var depth: usize = 0;
        while (self.pos + 1 < t.len) {
            if (t[self.pos] == '#' and t[self.pos + 1] == '|') {
                depth += 1;
                self.pos += 2;
            } else if (t[self.pos] == '|' and t[self.pos + 1] == '#') {
                depth -= 1;
                self.pos += 2;
                if (depth == 0) return;
            } else self.pos += 1;
        }
        self.pos = t.len;
    }

    /// `#\` と、その次の1文字と、区切りまでの続き(`#\space`、`#\x41`)。`#\(` の `(` は文字である。
    fn skipCharacter(self: *Forms) void {
        const t = self.text;
        self.pos += 2;
        if (self.pos >= t.len) return;
        self.pos += std.unicode.utf8ByteSequenceLength(t[self.pos]) catch 1;
        self.pos = @min(self.pos, t.len);
        while (self.pos < t.len and !isDelimiter(t[self.pos])) self.pos += 1;
    }

    fn skipAtom(self: *Forms) void {
        const t = self.text;
        self.pos += 1;
        while (self.pos < t.len and !isDelimiter(t[self.pos])) self.pos += 1;
    }
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

fn isDelimiter(c: u8) bool {
    return isWhitespace(c) or c == '(' or c == ')' or c == '"' or c == ';' or c == '|';
}

// ---- tests ----

const testing = std.testing;

test {
    std.testing.refAllDecls(@This());
}

/// The texts of the top-level forms of `text`, joined with `|`.
fn formsOf(text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var forms: Forms = .{ .text = text };
    var first = true;
    while (forms.next()) |r| {
        if (!first) try out.append(testing.allocator, '|');
        first = false;
        try out.appendSlice(testing.allocator, text[r.start..r.end]);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectForms(text: []const u8, expected: []const u8) !void {
    const got = try formsOf(text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "the top-level forms are lists, atoms and the prefixed forms, with comments and space between them" {
    try expectForms("(define x 1)\n(f x) y 42\n", "(define x 1)|(f x)|y|42");
    try expectForms("'(a b) `(c ,d ,@e) ,x", "'(a b)|`(c ,d ,@e)|,x");
    try expectForms("; comment (not a form)\n(a) #| (b) #| nested |# |# (c)", "(a)|(c)");
    try expectForms("#(1 2) #u8(3) #t #\\a", "#(1 2)|#u8(3)|#t|#\\a");
    try expectForms("", "");
    try expectForms("  ; only a comment\n", "");
}

test "parentheses inside strings, bar identifiers, characters and comments do not count" {
    try expectForms("(display \")(\") (x)", "(display \")(\")|(x)");
    try expectForms("(f |a)b|) (g)", "(f |a)b|)|(g)");
    try expectForms("(list #\\( #\\)) (h)", "(list #\\( #\\))|(h)");
    // 文字の括弧が対にならなくても、括弧として数えない。
    try expectForms("(list #\\() (h)", "(list #\\()|(h)");
    try expectForms("#\\) (h)", "#\\)|(h)");
    try expectForms("(a ; )\n b) (c)", "(a ; )\n b)|(c)");
    try expectForms("(s \"\\\"(\") (t)", "(s \"\\\"(\")|(t)");
}

test "a datum comment drops the form after it, at the top level and inside a list" {
    try expectForms("#;(a) (b)", "(b)");
    try expectForms("#; #;(a) (b) (c)", "(c)");
    try expectForms("(x #;(y) z) (w)", "(x #;(y) z)|(w)");
    // 前置きの直後のデータコメントは、捨てる式を前置きの相手に数えない。
    try expectForms("'#;a b (c)", "'#;a b|(c)");
    try expectForms("'#; #;a b c (d)", "'#; #;a b c|(d)");
    // リストの中の捨てる式の括弧も、対で閉じる。
    try expectForms("(x #;(y (z)) w) (v)", "(x #;(y (z)) w)|(v)");
}

test "the delimiters and the other spellings at the top level" {
    // 空白のうちタブと CR も、式を区切る。
    try expectForms("(a)\t(b)", "(a)|(b)");
    try expectForms("a\r\nb", "a|b");
    // 原子は、`|`、`;`、`"` の手前で終わる。
    // (区切りの `|` のあとに、縦棒の識別子 `|b c|` が続く。)
    try expectForms("a|b c|", "a||b c|");
    try expectForms("abc;x\n(y)", "abc|(y)");
    try expectForms("a\"b\"", "a|\"b\"");
    // 名前のある文字は、区切りまでが1つの式である。
    try expectForms("#\\space (h)", "#\\space|(h)");
    // 閉じていないブロックコメントは、末尾までがコメントである。
    try expectForms("(a) #| abc", "(a)");
    // リストの中のブロックコメントの括弧と縦棒は、数えない。
    try expectForms("(a #| x|y ) |# b) (c)", "(a #| x|y ) |# b)|(c)");
    // 最上位の `,@` は、続く式の前置きである。
    try expectForms(",@(a b) (c)", ",@(a b)|(c)");
    // `#u8` の直後に `(` が無ければ、`#u8` は原子である。
    try expectForms("#u8 (1)", "#u8|(1)");
}

test "a datum label is a prefix of the datum it labels" {
    try expectForms("#0=(a . #0#) x", "#0=(a . #0#)|x");
    try expectForms("'#12=(1 2 . #12#) (y)", "'#12=(1 2 . #12#)|(y)");
    // 参照(`#0#`)と、`=` の無い数字は、前置きではない。
    try expectForms("#0# x", "#0#|x");
    try expectForms("#1 (z)", "#1|(z)");
}

test "an unclosed form runs to the end of the text, and a stray close is not a form" {
    try expectForms("(a) (b (c)", "(a)|(b (c)");
    try expectForms("\"abc", "\"abc");
    try expectForms(") (a)", "(a)");
}

test "formAt picks the form around the cursor, or else the last one that ended before it" {
    const text = "(define x 1)\n\n(f x)  ; c\n";
    // 式の中。始まりの位置も中である。
    try testing.expectEqual(Range{ .start = 0, .end = 12 }, formAt(text, 0).?);
    try testing.expectEqual(Range{ .start = 0, .end = 12 }, formAt(text, 5).?);
    // 閉じ括弧の直後は、その式。間に空白の無い次の式があっても、その式である。
    try testing.expectEqual(Range{ .start = 0, .end = 12 }, formAt(text, 12).?);
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, formAt("(a)(b)", 3).?);
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, formAt("(a)\"s\"", 3).?);
    try testing.expectEqual(Range{ .start = 3, .end = 6 }, formAt("(a)(b)", 4).?);
    // 式の間の空行は、前の式。
    try testing.expectEqual(Range{ .start = 0, .end = 12 }, formAt(text, 13).?);
    try testing.expectEqual(Range{ .start = 14, .end = 19 }, formAt(text, 15).?);
    // 後ろのコメントの中も、前の式。
    try testing.expectEqual(Range{ .start = 14, .end = 19 }, formAt(text, 23).?);
    try testing.expectEqual(Range{ .start = 14, .end = 19 }, formAt(text, text.len).?);
    // 最初の式より前には、式が無い。
    try testing.expect(formAt("  (a)", 1) == null);
    try testing.expect(formAt("", 0) == null);
}
