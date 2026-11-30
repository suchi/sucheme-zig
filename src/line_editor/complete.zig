//! Completion of identifiers for the line editor: the word at the cursor, the common prefix, the list.
//!
//! 入出力にも端末にも触れない純粋な関数だけを置く(9b-2)。候補の取得は、行編集の外(REPL が
//! `Interpreter.boundNames` を包んで渡す)にある。ここは、カーソルの直前の語の切り出しと、
//! 候補の共通の接頭辞と、一覧の描き方を決める。

const std = @import("std");
const width = @import("width.zig").width;

/// The part of the text that `Tab` completes: `text[start..end]`, where `end` is the cursor.
pub const Word = struct {
    start: usize,
    end: usize,
};

/// Whether `c` ends a token of the reader: white space, a parenthesis, a quote, a comma, `;` and `"`.
///
/// `|` は区切りに数えない。`|` を含む語は、補完の対象にしない(`wordAt`)。
fn isDelimiter(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0C, '(', ')', '"', ';', '\'', '`', ',' => true,
        else => false,
    };
}

/// Returns the word before the cursor, or null when `Tab` has nothing to complete there.
///
/// null になるのは、カーソルの直前が区切りか行頭のとき、文字列、行コメント、ブロックコメント、
/// `|...|` の記号の中のとき、語が `#` で始まるとき(`#t`、`#\a`、`#!fold-case`)、語が `|` か
/// `\` を含むときである。文字列と記号の中の `\` は、次の1文字を飛ばす。文字 `#\(` と `#\"` は、
/// 区切りや文字列の始まりとして数えない。
///
/// Why: テキストの先頭から字句を数えるのは、カーソルの位置だけからは、文字列の中かが分からない
/// ためである。編集中の行は短いので、毎回の走査で足りる。
pub fn wordAt(text: []const u8, cursor: usize) ?Word {
    const end = @min(cursor, text.len);
    const State = enum { normal, string, line_comment, block_comment, bar };
    var state: State = .normal;
    var depth: usize = 0; // ブロックコメントの入れ子
    var token: ?usize = null; // いまの語の先頭
    var i: usize = 0;
    while (i < end) {
        const c = text[i];
        switch (state) {
            .normal => {
                if (c == '#' and i + 1 < end and text[i + 1] == '|') {
                    state = .block_comment;
                    depth = 1;
                    token = null;
                    i += 2;
                    continue;
                }
                if (c == '#' and i + 1 < end and text[i + 1] == ';') {
                    // データコメントの印。行コメントではなく、区切りである。
                    token = null;
                    i += 2;
                    continue;
                }
                if (c == ',' and i + 1 < end and text[i + 1] == '@') {
                    // `,@` は、1つの記号である。`@` を語の一部に数えない。
                    token = null;
                    i += 2;
                    continue;
                }
                if (c == '#' and i + 1 < end and text[i + 1] == '\\') {
                    // 文字の名前。次の1文字(UTF-8 の続きを含む)は、区切りでも語の一部である。
                    if (token == null) token = i;
                    // `#\` と、その次の1文字(UTF-8 の続きのバイトを含む)を飛ばす。
                    i += 3;
                    while (i < end and text[i] & 0xC0 == 0x80) i += 1;
                    continue;
                }
                switch (c) {
                    '"' => {
                        state = .string;
                        token = null;
                    },
                    ';' => {
                        state = .line_comment;
                        token = null;
                    },
                    '|' => {
                        state = .bar;
                        if (token == null) token = i;
                    },
                    else => if (isDelimiter(c)) {
                        token = null;
                    } else if (token == null) {
                        token = i;
                    },
                }
                i += 1;
            },
            .string => {
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == '"') state = .normal;
                i += 1;
            },
            .bar => {
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == '|') state = .normal;
                i += 1;
            },
            .line_comment => {
                if (c == '\n') state = .normal;
                i += 1;
            },
            .block_comment => {
                if (c == '|' and i + 1 < end and text[i + 1] == '#') {
                    depth -= 1;
                    i += 2;
                    if (depth == 0) state = .normal;
                    continue;
                }
                if (c == '#' and i + 1 < end and text[i + 1] == '|') {
                    depth += 1;
                    i += 2;
                    continue;
                }
                i += 1;
            },
        }
    }
    if (state != .normal) return null;
    const start = token orelse return null;
    // `\` で飛ばした先がカーソルを越えたときは、カーソルは文字の途中にはない(境界は呼び出し側が保つ)。
    if (start >= end) return null;
    const word = text[start..end];
    if (word[0] == '#') return null;
    if (std.mem.indexOfAny(u8, word, "|\\") != null) return null;
    return .{ .start = start, .end = end };
}

/// Whether `name` can be written as it is, without `|...|`: it has no delimiter, `|`, `\`, or
/// control character. 補完は、名前をそのまま挿入するので、書き直しが要る名前は候補に入れない。
pub fn isPlainName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '#') return false;
    for (name) |c| {
        if (isDelimiter(c) or c == '|' or c == '\\' or c < 0x20 or c == 0x7F) return false;
    }
    return true;
}

/// The longest prefix that every name in `names` starts with (empty for no names).
///
/// UTF-8 の文字の途中では切らない。
pub fn commonPrefix(names: []const []const u8) []const u8 {
    if (names.len == 0) return "";
    const first = names[0];
    var len = first.len;
    for (names[1..]) |n| {
        const m = @min(len, n.len);
        var k: usize = 0;
        while (k < m and first[k] == n[k]) k += 1;
        len = k;
    }
    // 次のバイトが文字の続きなら、その文字の手前まで戻る。
    while (len > 0 and len < first.len and first[len] & 0xC0 == 0x80) len -= 1;
    return first[0..len];
}

/// The most candidates `writeList` lists when the terminal height is unknown, in lines.
pub const unknown_height_lines: usize = 24;

/// The columns `name` takes on the screen.
fn nameWidth(name: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        const n = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        if (i + n > name.len) {
            w += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(name[i .. i + n]) catch {
            w += 1;
            i += 1;
            continue;
        };
        w += width(cp);
        i += n;
    }
    return w;
}

/// How `writeList` lays the names out: the columns of one line and the lines.
const Layout = struct {
    col_width: usize,
    per_line: usize,
    lines: usize,
};

fn layout(names: []const []const u8, cols: usize) Layout {
    var widest: usize = 0;
    for (names) |n| widest = @max(widest, nameWidth(n));
    const col_width = widest + 2;
    const per_line = @max(1, cols / col_width);
    return .{ .col_width = col_width, .per_line = per_line, .lines = (names.len + per_line - 1) / per_line };
}

/// Writes `names` in columns, filled down each column, and ends with a newline; or only their
/// number when the lines would not fit in the terminal height.
///
/// 収まるのは、一覧の行数に、一覧の前のプロンプトの行と、描き直す編集の行(各1行)を足した数が、
/// 高さ以内のときである。高さが分からないとき(`rows` が null)は、`unknown_height_lines` 行とみなす。
/// 名前は、端末の幅を超えるものも、1行に1つで書く(折り返しは端末に任せる)。
pub fn writeList(w: *std.Io.Writer, names: []const []const u8, cols: usize, rows: ?usize) std.Io.Writer.Error!void {
    const l = layout(names, cols);
    const height = rows orelse unknown_height_lines;
    if (l.lines + 2 > height) {
        try w.print("{d} candidates\n", .{names.len});
        return;
    }
    var row: usize = 0;
    while (row < l.lines) : (row += 1) {
        var c: usize = 0;
        while (c < l.per_line) : (c += 1) {
            const idx = c * l.lines + row;
            if (idx >= names.len) break;
            try w.writeAll(names[idx]);
            // 行の最後の名前の後ろには、空白を足さない。
            const next = (c + 1) * l.lines + row;
            if (c + 1 < l.per_line and next < names.len) {
                var pad = l.col_width - nameWidth(names[idx]);
                while (pad > 0) : (pad -= 1) try w.writeByte(' ');
            }
        }
        try w.writeByte('\n');
    }
}

// ---- tests ----

const testing = std.testing;

test {
    std.testing.refAllDecls(@This());
}

fn expectWord(text: []const u8, cursor: usize, expected: ?[]const u8) !void {
    const got = wordAt(text, cursor);
    if (expected) |e| {
        const wd = got orelse return error.TestExpectedWord;
        try testing.expectEqualStrings(e, text[wd.start..wd.end]);
        try testing.expectEqual(cursor, wd.end);
    } else {
        try testing.expect(got == null);
    }
}

test "wordAt cuts the word before the cursor at the delimiters of the reader" {
    try expectWord("car", 3, "car");
    try expectWord("(car", 4, "car");
    try expectWord("(+ 1 (call-with", 15, "call-with");
    try expectWord("'foo", 4, "foo");
    try expectWord("`(a ,b", 6, "b");
    try expectWord("(list a\nbc", 10, "bc");
    // カーソルの右は見ない。
    try expectWord("(display)", 5, "disp");
    try expectWord("λx", 3, "λx");
}

test "wordAt gives nothing when the cursor is not right after a word" {
    try expectWord("", 0, null);
    try expectWord("(", 1, null);
    try expectWord("(a ", 3, null);
    try expectWord("(a)", 3, null);
    try expectWord("(a\n", 3, null);
    try expectWord("  ", 2, null);
}

test "wordAt does not complete in a string, a comment or a bar symbol" {
    try expectWord("\"abc", 4, null);
    try expectWord("(display \"he", 12, null);
    // 閉じた文字列のあとは、補完する。
    try expectWord("(a \"b\" c", 8, "c");
    // 文字列の中の `\"` は、文字列を閉じない。
    try expectWord("\"a\\\"b", 5, null);
    try expectWord("\"a\\\"b\" c", 8, "c");
    try expectWord("; car", 5, null);
    try expectWord("; x\ncar", 7, "car");
    try expectWord("#| car", 6, null);
    try expectWord("#| a #| b |# car", 16, null);
    try expectWord("#| a |# car", 11, "car");
    try expectWord("|a b", 4, null);
    try expectWord("|a b| c", 7, "c");
    try expectWord("|a\\|b", 5, null);
}

test "wordAt reads #; as a datum comment mark and ,@ as one mark, not as a comment and a word" {
    try expectWord("(list #;1 ca", 12, "ca");
    try expectWord("(list #;(a) ca", 14, "ca");
    try expectWord("`(a ,@ca", 8, "ca");
    try expectWord("`(a ,@", 6, null);
    try expectWord("`(a ,ca", 7, "ca");
}

test "wordAt does not take a token that is not an identifier" {
    try expectWord("#t", 2, null);
    try expectWord("#\\a", 3, null);
    try expectWord("#!fold-case", 11, null);
    try expectWord("#(a", 3, "a");
    // `|` や `\` を含む語は、そのまま足せない。
    try expectWord("a|b|c", 5, null);
    try expectWord("ab|c d|", 7, null);
}

test "wordAt does not take the delimiters of a character literal for the start of a string or a comment" {
    try expectWord("(list #\\\" car", 13, "car");
    try expectWord("(list #\\; car", 13, "car");
    try expectWord("(list #\\( car", 13, "car");
    try expectWord("(list #\\| car", 13, "car");
    try expectWord("(list #\\λ car", 14, "car");
    // 文字の途中のカーソル。
    try expectWord("(list #\\\"", 9, null);
}

test "commonPrefix of the candidates" {
    try testing.expectEqualStrings("", commonPrefix(&.{}));
    try testing.expectEqualStrings("car", commonPrefix(&.{"car"}));
    try testing.expectEqualStrings("call", commonPrefix(&.{ "call-with", "call/cc" }));
    try testing.expectEqualStrings("a", commonPrefix(&.{ "a", "ab", "abc" }));
    try testing.expectEqualStrings("", commonPrefix(&.{ "x", "y" }));
    try testing.expectEqualStrings("car", commonPrefix(&.{ "car", "car", "car" }));
    // UTF-8 の文字の途中では切らない(λ = CE BB、μ = CE BC)。
    try testing.expectEqualStrings("a", commonPrefix(&.{ "aλ", "aμ" }));
    try testing.expectEqualStrings("aλ", commonPrefix(&.{ "aλx", "aλy" }));
}

test "isPlainName rejects the names that need bars" {
    try testing.expect(isPlainName("call/cc"));
    try testing.expect(isPlainName("list->vector"));
    try testing.expect(isPlainName("λ"));
    try testing.expect(!isPlainName(""));
    try testing.expect(!isPlainName("a b"));
    try testing.expect(!isPlainName("a(b"));
    try testing.expect(!isPlainName("a|b"));
    try testing.expect(!isPlainName("a\\b"));
    try testing.expect(!isPlainName("a\nb"));
    try testing.expect(!isPlainName("a\tb"));
    try testing.expect(!isPlainName("a\x01b"));
    try testing.expect(!isPlainName("a\x7fb"));
    try testing.expect(!isPlainName("#a"));
}

fn listOf(names: []const []const u8, cols: usize, rows: ?usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try writeList(&out.writer, names, cols, rows);
    return out.toOwnedSlice();
}

test "writeList fills the columns down and trims the end of each line" {
    const names: []const []const u8 = &.{ "aa", "bb", "cc", "dd", "ee" };
    // 幅 10、列の幅 4 なら 1 行に 2 つ、3 行。
    const got = try listOf(names, 10, 24);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("aa  dd\nbb  ee\ncc\n", got);
}

test "writeList puts one name on a line when the terminal is narrow" {
    const got = try listOf(&.{ "aaaa", "bb" }, 3, 24);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("aaaa\nbb\n", got);
}

test "writeList gives only the number when the lines do not fit in the height" {
    const names: []const []const u8 = &.{ "a", "b", "c", "d" };
    // 幅 3、列の幅 3 なら 1 行に 1 つ、4 行。4 + 2 <= 6 で収まり、5 では収まらない。
    const fits = try listOf(names, 3, 6);
    defer testing.allocator.free(fits);
    try testing.expectEqualStrings("a\nb\nc\nd\n", fits);
    const over = try listOf(names, 3, 5);
    defer testing.allocator.free(over);
    try testing.expectEqualStrings("4 candidates\n", over);
}

test "writeList assumes a height when it is unknown" {
    var names: [unknown_height_lines]([]const u8) = undefined;
    for (&names) |*n| n.* = "a";
    const over = try listOf(&names, 3, null);
    defer testing.allocator.free(over);
    try testing.expectEqualStrings("24 candidates\n", over);
    const fits = try listOf(names[0 .. unknown_height_lines - 2], 3, null);
    defer testing.allocator.free(fits);
    try testing.expectEqual(unknown_height_lines - 2, std.mem.count(u8, fits, "\n"));
}

test "writeList pads by the screen width of a wide name" {
    // 全角の名前は2桁。列の幅は 4 + 2 = 6。
    const got = try listOf(&.{ "あい", "b", "c", "d" }, 12, 24);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("あい  c\nb     d\n", got);
}
