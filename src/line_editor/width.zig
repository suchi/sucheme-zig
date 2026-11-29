//! Display width of a code point, for the line editor (docs/plans/0021-stage7-8-early-parts.md, 7f).
//!
//! 再描画(7g)は、文字の表示幅を、この `width` 経由でしか求めない。表は、L4 の
//! `src/unicode/props.zig` の `displayWidth`(9a-1 の生成物)を引く(9a-2)。

const std = @import("std");
const unicode = @import("sucheme").unicode;

/// Returns the number of terminal columns a code point takes: 0, 1 or 2.
///
/// 制御文字(C0、DEL、C1)は0。それ以外は `displayWidth` の値で、East_Asian_Width が W か F の
/// 文字は2、一般カテゴリが Mn、Me、Cf の文字は0、残り(曖昧(A)を含む)は1。
///
/// Why: 制御文字は、表では「それ以外」で1になる。しかし、この関数は制御文字を桁を持たない
/// 文字として扱う(7f から変えない)。画面に出る形(`^A` など)は render.zig が決める。
pub fn width(cp: u21) u2 {
    if (cp < 0x20) return 0; // C0 の制御文字
    if (cp >= 0x7f and cp < 0xa0) return 0; // DEL と C1 の制御文字
    return unicode.displayWidth(cp);
}

/// Returns the number of columns `render.zig` actually draws for a code point.
///
/// C0 と DEL は `^A` のような2桁の記号、C1 は U+FFFD の1桁で、それ以外は `width` である。
/// 編集バッファの上下の移動が、画面の桁と同じ桁で数えるために使う(9a-2)。
pub fn cellWidth(cp: u21) u2 {
    if (cp < 0x20 or cp == 0x7f) return 2;
    if (cp >= 0x80 and cp < 0xa0) return 1;
    return width(cp);
}

test "ASCII printable characters take one column, from the space to the tilde" {
    var cp: u21 = 0x20;
    while (cp <= 0x7e) : (cp += 1) {
        try std.testing.expectEqual(@as(u2, 1), width(cp));
    }
}

test "control characters take no column: C0, DEL and C1" {
    var cp: u21 = 0;
    while (cp < 0x20) : (cp += 1) try std.testing.expectEqual(@as(u2, 0), width(cp));
    try std.testing.expectEqual(@as(u2, 0), width(0x7f));
    cp = 0x80;
    while (cp < 0xa0) : (cp += 1) try std.testing.expectEqual(@as(u2, 0), width(cp));
}

test "the code points on either side of the control ranges take one column" {
    try std.testing.expectEqual(@as(u2, 1), width(0x20));
    try std.testing.expectEqual(@as(u2, 1), width(0x7e));
    try std.testing.expectEqual(@as(u2, 1), width(0xa0));
}

test "wide characters (East_Asian_Width W and F) take two columns" {
    try std.testing.expectEqual(@as(u2, 2), width(0x3042)); // ひらがな「あ」
    try std.testing.expectEqual(@as(u2, 2), width(0x4e00)); // 漢字
    try std.testing.expectEqual(@as(u2, 2), width(0xac00)); // ハングル
    try std.testing.expectEqual(@as(u2, 2), width(0xff21)); // 全角の英字(F)
    try std.testing.expectEqual(@as(u2, 2), width(0x1f600)); // 絵文字(W)
    try std.testing.expectEqual(@as(u2, 2), width(0x20000)); // 拡張漢字
    try std.testing.expectEqual(@as(u2, 1), width(0xff71)); // 半角カナ(H)は1
}

test "combining and format characters (Mn, Me, Cf) take no column" {
    try std.testing.expectEqual(@as(u2, 0), width(0x0301)); // 結合アクセント
    try std.testing.expectEqual(@as(u2, 0), width(0x0488)); // 囲む結合文字(Me)
    try std.testing.expectEqual(@as(u2, 0), width(0x200b)); // ゼロ幅スペース(Cf)
    try std.testing.expectEqual(@as(u2, 0), width(0x3099)); // W でもあるが、Mn を優先して0
}

test "ambiguous and other characters take one column" {
    try std.testing.expectEqual(@as(u2, 1), width(0x00a1)); // 曖昧(A)
    try std.testing.expectEqual(@as(u2, 1), width(0x03b1)); // ギリシャ文字(A)
    try std.testing.expectEqual(@as(u2, 1), width(0x0903)); // Mc は幅を持つ
    try std.testing.expectEqual(@as(u2, 1), width(0x10ffff));
}

test "cellWidth matches how render.zig draws: control characters as two-column carets" {
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x00));
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x09));
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x1f));
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x7f));
    try std.testing.expectEqual(@as(u2, 1), cellWidth(0x80)); // C1 は U+FFFD で1桁
    try std.testing.expectEqual(@as(u2, 1), cellWidth(0x9f));
    try std.testing.expectEqual(@as(u2, 1), cellWidth('a'));
    try std.testing.expectEqual(@as(u2, 2), cellWidth(0x3042));
    try std.testing.expectEqual(@as(u2, 0), cellWidth(0x0301));
}
