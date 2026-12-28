//! A thin layer over `std.math.big.int` for the numeric tower's bignums
//! (docs/plans/0018-phase4-numeric-tower-unicode.md, slice 4c).
//!
//! 入力は `Const`、出力は呼び出し側が渡した割り当て器で確保した `Managed` である。
//! ヒープにも `Value` にも触れない純粋な層で、結果を `Value` に写すのは
//! `src/num/number.zig` の仕事になる。この層が std をそのまま使わずに包む理由は
//! 次の3つである。
//!
//! - std の `Managed` の演算は `*const Managed` を取り、`Const` を渡せない。
//! - 多桁の積など、零を負の符号で返しうる演算がある。この層の結果は、零を常に
//!   正にそろえる。
//! - 結果の大きさを確保の前に見積もる関数は std に無い。ヒープの上限に照らして
//!   から確保するために要る。

const std = @import("std");
const tier = @import("../tier.zig");

const Allocator = std.mem.Allocator;

pub const Limb = std.math.big.Limb;
pub const Const = std.math.big.int.Const;
pub const Managed = std.math.big.int.Managed;
pub const Error = Allocator.Error;

/// How a quotient is rounded (R7RS 6.2.6: `floor/` and `truncate/`).
pub const Rounding = enum { floor, truncate };

/// The quotient and remainder of `divide`.
pub const DivResult = struct { q: Managed, r: Managed };

const limb_bits = @bitSizeOf(Limb);

/// The number of limbs of the shorter factor above which the standard library multiplies by
/// Karatsuba's method (`llmulacc` in std/math/big/int.zig).
const karatsuba_threshold = 48;

/// The limbs the temporaries of the recursion may take beyond the sum of the factors' limbs: one
/// limb of rounding at each level of the recursion.
const karatsuba_slack = 64;

/// 長さ capacity の限界値列を持つ零を作る。
fn zeroed(gpa: Allocator, capacity: usize) Error!Managed {
    return Managed.initCapacity(gpa, capacity);
}

/// 演算の結果を r に書き戻す。
///
/// Why: 多桁の積などは、零を負の符号で返しうる。この層の結果は、零を常に正にそろえる。
fn finish(r: *Managed, m: std.math.big.int.Mutable) void {
    r.setMetadata(m.positive or m.eqlZero(), m.len);
}

/// Returns `a + b`.
pub fn add(gpa: Allocator, a: Const, b: Const) Error!Managed {
    var r = try zeroed(gpa, @max(a.limbs.len, b.limbs.len) + 1);
    errdefer r.deinit();
    var m = r.toMutable();
    m.add(a, b);
    finish(&r, m);
    return r;
}

/// Returns `a - b`.
pub fn sub(gpa: Allocator, a: Const, b: Const) Error!Managed {
    var r = try zeroed(gpa, @max(a.limbs.len, b.limbs.len) + 1);
    errdefer r.deinit();
    var m = r.toMutable();
    m.sub(a, b);
    finish(&r, m);
    return r;
}

/// Returns `a * b`.
///
/// Why: 標準ライブラリの乗算は、桁数が `karatsuba_threshold` を超えると Karatsuba 法で一時領域を
/// 確保するが、その確保が断られると、エラーにせず 2乗の学校式に黙って切り替える。ヒープの上限
/// が一時領域を断る場面では、結果の確保も断られるので、長い時間を使ったあとに失敗する
/// (上限の近くの 18万バイト級の平方で、成功なら約2秒のところ、断るまでに約15秒かかった。
/// 2026-10-23 の独立レビュー)。そこで、先頭の段の一時領域(2つの因数の桁数の和に収まる)を
/// 先に試し取りして、断られたら計算の前に `OutOfMemory` にする。
///
/// 因数の桁数が偏ると、標準ライブラリの再帰は、長い側を短くしないまま段を重ねるので、一時領域の
/// 合計が桁数の和を超える(51906 限界値と 1038 限界値で、和の約4.8倍。2026-12-27 の測定)。
/// そこで、長さの違う積は、長さの等しい積に分ける(`mulInto`)。長さの等しい積の一時領域は
/// 桁数の和に収まり、分けた積の作業領域も、上の試し取りに収まる。
///
/// 残る例外が1つある。標準ライブラリは、値を半分に分けたとき、上位の0の限界値を除く。限界値の
/// 単位で長い0の並びを含む値では、長さの等しい積の中でも長さが偏り、一時領域が断られて、その
/// 部分積だけが学校式に切り替わることがある。結果は正しい。
pub fn mul(gpa: Allocator, a: Const, b: Const) Error!Managed {
    const len = a.limbs.len + b.limbs.len;
    var r = try zeroed(gpa, len);
    errdefer r.deinit();
    var m = r.toMutable();
    if (@min(a.limbs.len, b.limbs.len) > karatsuba_threshold) {
        try ensureRoom(gpa, len + karatsuba_slack);
        try mulInto(gpa, r.limbs[0..len], a.limbs, b.limbs);
        m.normalize(len);
        m.positive = a.positive == b.positive;
    } else {
        m.mulNoAlias(a, b, null);
    }
    finish(&r, m);
    return r;
}

/// Writes `a * b` over the whole of `r`, whose length is the sum of the factors' lengths.
///
/// 長い側を、短い側と同じ長さに分け、部分積を下から順に `r` へ書く。次の部分積は、前の部分積の
/// 上の半分(短い側と同じ長さ)と重なるので、重なる分を控えてから書き、控えを足す。余りの部分は、
/// 長短を入れ替えて同じことをする。
///
/// 作業領域は、2つの因数の長さの和(と `karatsuba_slack`)に収まる。短い側の長さを n とすると、
/// 最初の積(長さ n どうし)には 2n が要る。そのあとの長さ p(n 以下)の部分の積には、控えの n と、
/// 積の n+p が要る。長い側は n+p 以上なので、どちらも和を超えない。
fn mulInto(gpa: Allocator, r: []Limb, a: []const Limb, b: []const Limb) Error!void {
    const long, const short = if (a.len >= b.len) .{ a, b } else .{ b, a };
    std.debug.assert(r.len == long.len + short.len);
    if (short.len <= karatsuba_threshold or long.len == short.len) {
        var m: std.math.big.int.Mutable = .{ .limbs = r, .positive = true, .len = r.len };
        m.mulNoAlias(.{ .limbs = long, .positive = true }, .{ .limbs = short, .positive = true }, gpa);
        return;
    }
    try mulInto(gpa, r[0 .. 2 * short.len], long[0..short.len], short);
    const overlap = try gpa.alloc(Limb, short.len);
    defer gpa.free(overlap);
    var i = short.len;
    while (i < long.len) : (i += short.len) {
        const part = long[i..@min(i + short.len, long.len)];
        const product = r[i..][0 .. part.len + short.len];
        @memcpy(overlap, product[0..short.len]);
        try mulInto(gpa, product, part, short);
        addLimbs(product, overlap);
    }
}

/// Returns the quotient and the remainder of `a / b`.
///
/// `b` は0でない。`.floor` の剰余は `b` と同じ符号、`.truncate` の剰余は `a` と
/// 同じ符号になる(R7RS 6.2.6 の `floor/` と `truncate/`)。
pub fn divide(gpa: Allocator, a: Const, b: Const, rounding: Rounding) Error!DivResult {
    std.debug.assert(!b.eqlZero());
    // std が示す上限である。商は a の限界値数、剰余は b の限界値数に収まる(floor で
    // 商を1つ戻しても、商の大きさは a を超えない)。
    var q = try zeroed(gpa, a.limbs.len);
    errdefer q.deinit();
    var r = try zeroed(gpa, b.limbs.len);
    errdefer r.deinit();
    const scratch = try gpa.alloc(Limb, std.math.big.int.calcDivLimbsBufferLen(a.limbs.len, b.limbs.len));
    defer gpa.free(scratch);
    var mq = q.toMutable();
    var mr = r.toMutable();
    switch (rounding) {
        .floor => mq.divFloor(&mr, a, b, scratch),
        .truncate => mq.divTrunc(&mr, a, b, scratch),
    }
    finish(&q, mq);
    finish(&r, mr);
    return .{ .q = q, .r = r };
}

/// Returns the greatest common divisor of `a` and `b`, never negative.
///
/// `gcd(0, 0)` は0である(R7RS 6.2.6)。
pub fn gcd(gpa: Allocator, a: Const, b: Const) Error!Managed {
    var r = try zeroed(gpa, @max(a.limbs.len, b.limbs.len));
    errdefer r.deinit();
    var scratch: std.array_list.Managed(Limb) = .init(gpa);
    defer scratch.deinit();
    var m = r.toMutable();
    try m.gcd(a, b, &scratch);
    finish(&r, m);
    return r;
}

/// Returns `base` raised to `exponent`.
///
/// 0、1、-1 の底は、どんな指数でも計算できる。それ以外の底は、`limbsForPow` が
/// null を返さない指数に限る(u32 に収まる指数)。
///
/// 結果が `pow_split_limbs` を超える見込みなら、`mul` を通す平方の繰り返しで計算する
/// (`powByMul`)。標準ライブラリの累乗は、平方を学校式だけで行うので、時間が結果の桁数の2乗で
/// 伸びる(7の累乗で、結果の長さが2倍になると約4.2倍。2026-12-27 の測定)。
///
/// 確保のピークは、結果の大きさ(`limbsForPow`)の約2.5倍、底が `karatsuba_threshold` より長い
/// ときは約3倍になる。その領域が断られたら、標準ライブラリの累乗に切り替える。結果用と作業用に
/// 同じ大きさ(std の `calcPowLimbsBufferLen`)を取り、ピークは約2倍で済む。
/// 上限との照合に `limbsForPow` だけを使う呼び出し側(4d、4e)は、2倍の分を見込むこと。
///
/// Why: 切り替えずに断ると、これまで計算できた累乗が、上限の近くで断られるようになる。
/// 切り替えたときの時間は、これまでと同じである。切り替えは、上限までの残りだけで決まる。
/// 回収できるごみが残っていて残りが足りないときも、GC を試さずに切り替わる(GC は、機械の
/// ステップの境目だけで走る。ADR-0031)。既定の上限(256 MiB)では、結果の見積りが約5.3 MiB を
/// 超えるときだけ起こりうる(計算上の値で、測っていない)。断られたら GC を要求して手続きを
/// 呼び直す案は、機械の変更が要るので見送った(docs/design/open-questions.md)。切り替えたあとで
/// ホストのメモリが尽きると、誤りは上限の超過(`HeapLimit`)として報告されることがある。
pub fn pow(gpa: Allocator, base: Const, exponent: u64) Error!Managed {
    if (exponent == 0 or isUnit(base)) {
        // 0^0 = 1、0^n = 0、1^n = 1、(-1)^n = ±1。std の pow は指数を u32 で受け取る。
        const odd = exponent & 1 == 1;
        const v: i8 = if (exponent == 0) 1 else if (base.eqlZero()) 0 else if (!base.positive and odd) -1 else 1;
        return Managed.initSet(gpa, v);
    }
    std.debug.assert(limbsForPow(base, exponent) != null);
    const e: u32 = @intCast(exponent);
    const needed = std.math.big.int.calcPowLimbsBufferLen(base.bitCountAbs(), e);
    if (needed > pow_split_limbs) {
        const extra = if (base.limbs.len > karatsuba_threshold) needed else needed / 2;
        if (ensureRoom(gpa, 2 * needed + extra + karatsuba_slack)) |_| {
            return powByMul(gpa, base, e);
        } else |_| {}
    }
    return powStandard(gpa, base, e);
}

/// `pow` by repeated squaring through `mul`, from the top bit of the exponent down.
///
/// 結果が `pow_split_limbs` に収まる間の、指数の上の桁の分は、標準ライブラリで計算する。
fn powByMul(gpa: Allocator, base: Const, e: u32) Error!Managed {
    const bits = base.bitCountAbs();
    var rest: u5 = 0;
    while (e >> rest > 1 and std.math.big.int.calcPowLimbsBufferLen(bits, e >> rest) > pow_split_limbs) rest += 1;
    var r = try powStandard(gpa, base, e >> rest);
    errdefer r.deinit();
    while (rest > 0) {
        rest -= 1;
        const square = try mulForPow(gpa, r.toConst(), r.toConst());
        r.deinit();
        r = square;
        if ((e >> rest) & 1 == 1) {
            const product = try mulForPow(gpa, r.toConst(), base);
            r.deinit();
            r = product;
        }
    }
    return r;
}

/// `a * b`, by the schoolbook method when most limbs of the shorter factor are zero.
///
/// Why: 標準ライブラリの学校式は、短い側の0の限界値を飛ばすので、`2^640000 + 1` のような0の
/// 多い底の累乗では、Karatsuba 法より大幅に速い(30乗で約12ミリ秒対約250ミリ秒。2026-12-28)。
///
/// 4分の1は、測った値から選んだ。平方で2つの方法が同じ速さになる、0でない限界値の割合は、
/// 60 限界値で約6割、200 から 1000 で約3分の1、5000 で約15%、25000 で約8%である。長い値では
/// 4分の1でも学校式の方が遅い(25000 限界値で約2.6倍)。値は、0でない限界値を均等に散らして、
/// 一般の学校式で測った。平方には、標準ライブラリの累乗と同じ、平方専用の学校式を使うので、
/// 標準ライブラリの累乗だけで計算していたときより、平方が遅くなることはない。
fn mulForPow(gpa: Allocator, a: Const, b: Const) Error!Managed {
    const shorter = if (a.limbs.len < b.limbs.len) a.limbs else b.limbs;
    const nonzero = shorter.len - std.mem.countScalar(Limb, shorter, 0);
    return if (nonzero <= shorter.len / 4) schoolbook(gpa, a, b) else mul(gpa, a, b);
}

/// `a * b` by the schoolbook method alone.
///
/// Why: 同じ値どうしの積は、平方専用の計算にする。掛け算が約半分で済み、0でない限界値が上位に
/// 固まっていると、さらに少ない(25000 限界値の上位の12分の1だけが0でない平方で、約20倍の差)。
/// 専用の計算は、結果の領域が1限界値多く要る。
fn schoolbook(gpa: Allocator, a: Const, b: Const) Error!Managed {
    const square = a.limbs.ptr == b.limbs.ptr and a.limbs.len == b.limbs.len;
    var r = try zeroed(gpa, a.limbs.len + b.limbs.len + @intFromBool(square));
    var m = r.toMutable();
    if (square) {
        m.sqrNoAlias(a, null);
        m.positive = a.positive == b.positive;
    } else {
        m.mulNoAlias(a, b, null);
    }
    finish(&r, m);
    return r;
}

/// `pow` by the standard library.
fn powStandard(gpa: Allocator, base: Const, e: u32) Error!Managed {
    const needed = std.math.big.int.calcPowLimbsBufferLen(base.bitCountAbs(), e);
    var r = try zeroed(gpa, @max(needed, base.limbs.len));
    errdefer r.deinit();
    const scratch = try gpa.alloc(Limb, needed);
    defer gpa.free(scratch);
    var m = r.toMutable();
    m.pow(base, e, scratch);
    finish(&r, m);
    return r;
}

/// Returns the integer square root of `a`: the largest `s` with `s * s <= a`.
///
/// `a` は負でない。確保は、結果用(`a` の限界値数の約半分)と、std が示す作業用で、
/// 作業用は返る前に解放する。
pub fn sqrt(gpa: Allocator, a: Const) Error!Managed {
    std.debug.assert(a.positive or a.eqlZero());
    if (a.eqlZero()) return Managed.initSet(gpa, 0);
    var r = try zeroed(gpa, (a.limbs.len - 1) / 2 + 1);
    errdefer r.deinit();
    const scratch = try gpa.alloc(Limb, std.math.big.int.calcSqrtLimbsBufferLen(a.bitCountAbs()));
    defer gpa.free(scratch);
    var m = r.toMutable();
    m.sqrt(a, scratch);
    finish(&r, m);
    return r;
}

/// The number of limbs of a power up to which the standard library computes it.
///
/// Why: 7の累乗で測ると(2026-12-27)、350 限界値までは標準ライブラリの方が速く、700 限界値では
/// 同じ速さで、それより長いと `mul` を通す方が速い。下位に0が並ぶ10の累乗では、境目がもっと長い
/// (`10^50000` で約15%遅く、`10^100000` で速い。2026-12-28)が、差は0.1ミリ秒以下である。
const pow_split_limbs = 350;

/// 0、1、-1 のいずれか。
fn isUnit(a: Const) bool {
    return a.eqlZero() or (a.limbs.len == 1 and a.limbs[0] == 1);
}

/// Reads an unsigned digit string in `radix` (2 to 36).
///
/// 数字は呼び出し側(`src/num/syntax.zig` の `scan`)が検査済みでなければならない。
/// 大文字と小文字を区別しない。先頭の0は許す。符号と区切りは受け付けない。
///
/// `parse_split_digits` 桁以下は std の方法(桁数の2乗)で読み、それより長い列は半分に
/// 分けて読む(ADR-0068)。伸びは `mul` の伸びに桁数の対数を掛けた程度である。入力の長さの
/// 上限は呼び出し側が持つこと。
pub fn parseDigits(gpa: Allocator, spelling: []const u8, radix: u8) Error!Managed {
    std.debug.assert(radix >= 2 and radix <= 36);
    for (spelling) |ch| std.debug.assert(if (std.fmt.charToDigit(ch, radix)) |_| true else |_| false);
    if (spelling.len <= parse_split_digits) return parseShort(gpa, spelling, radix);
    // Why: 先頭の0を残すと、上の半分の値が短くなって積が偏り、Karatsuba 法の一時領域が、下の
    // 試し取りの大きさを超えることがある。
    const digits = std.mem.trimStart(u8, spelling, "0");
    if (digits.len <= parse_split_digits) return parseShort(gpa, digits, radix);
    const split: Split = .init(digits.len, parse_split_digits);
    // Why: 作業領域を断られるなら、計算の前に断られるようにする(`mul` と同じ試し取り)。
    // 確保のピークは、結果の限界値数の4倍に収まる(累乗が1倍、半分の値が2つで1倍、積が1倍、
    // 積の一時領域が1倍)。
    try ensureRoom(gpa, 4 * split.limbs(radix) + small_slack + product_slack);
    var powers: Powers = try .init(gpa, radix, split);
    defer powers.deinit();
    return parseSplit(gpa, digits, radix, split.leaf_digits, powers.items[0..powers.len]);
}

/// `parseDigits` の、桁の列を分けない場合。
fn parseShort(gpa: Allocator, digits: []const u8, radix: u8) Error!Managed {
    var r = try zeroed(gpa, limbsForDigits(digits.len, radix) + 1);
    errdefer r.deinit();
    var m = r.toMutable();
    m.setString(radix, digits) catch unreachable;
    finish(&r, m);
    return r;
}

/// 桁の列を、下の `leaf_digits * 2^(powers.len - 1)` 桁と残りに分け、上の値に累乗を掛けて
/// 下の値を足す。再帰の深さは `powers.len`(桁数の対数)である。
fn parseSplit(gpa: Allocator, digits: []const u8, radix: u8, leaf_digits: usize, powers: []const Managed) Error!Managed {
    if (powers.len == 0) return parseShort(gpa, digits, radix);
    const rest = powers[0 .. powers.len - 1];
    const low_len = leaf_digits << @intCast(rest.len);
    // 葉の桁数を切り上げるので、先頭の葉は、短いか、空になることがある。
    if (digits.len <= low_len) return parseSplit(gpa, digits, radix, leaf_digits, rest);
    var high = try parseSplit(gpa, digits[0 .. digits.len - low_len], radix, leaf_digits, rest);
    defer high.deinit();
    var low = try parseSplit(gpa, digits[digits.len - low_len ..], radix, leaf_digits, rest);
    defer low.deinit();
    var product = try mul(gpa, high.toConst(), powers[rest.len].toConst());
    defer product.deinit();
    return add(gpa, product.toConst(), low.toConst());
}

/// Writes `a` in `radix` (2 to 36) with lowercase digits and a leading `-`
/// for a negative value.
///
/// 2のべき以外の基数では、`write_split_limbs` 限界値以下は std の方法(限界値数の2乗)で
/// 書き、それより大きい値は基数の累乗で上下に割って書く(ADR-0068)。伸びは `mul` の伸びに
/// 桁数の対数を掛けた程度である。結果の大きさに上限を置くのは呼び出し側の役目である。
pub fn toString(gpa: Allocator, a: Const, radix: u8) Error![]u8 {
    std.debug.assert(radix >= 2 and radix <= 36);
    if (std.math.isPowerOfTwo(radix)) return toStringPowerOfTwo(gpa, a, radix);
    if (a.limbs.len <= write_split_limbs) return a.toStringAlloc(gpa, radix, .lower);
    return toStringSplit(gpa, a, radix, .init(digitsUpperBound(a, radix), write_leaf_digits));
}

// 切り替えの値は、10進の乱数の桁で測って決めた(2026-12-24、x86_64 の ReleaseSafe)。どれも、
// 半分から2倍に変えても、時間の差は測定の揺れと同じ程度である。

/// The most digits `parseDigits` reads without splitting them.
///
/// 1000桁では分けても同じ速さで、2000桁では分ける方が1割ほど、5000桁では4割ほど速い。
const parse_split_digits = 1000;

/// The most limbs `toString` writes without splitting the value.
///
/// Why: 時間だけなら、もっと小さい値でも分ける方が速い(600桁で3倍ほど)。これより小さい値では、
/// 区画の端数のために、std の方法より多くの作業領域が要ることがあり、それまで書けたヒープの
/// 上限で断られうる。
const write_split_limbs = 64;

/// The most digits of a leaf of `toStringSplit`.
const write_leaf_digits = 400;

/// The limbs of the divisor from which `toStringSplit` divides by a reciprocal.
///
/// 積2回の時間が、std の除算の時間に並ぶ長さである。
const reciprocal_limbs = 500;

/// 確保のピークの見積りに足す限界値数。`Managed` の最小の確保(4限界値)と、除算の作業領域の
/// 端数の分である。
const small_slack = 16;

/// Karatsuba 法の試し取りの分と、逆数の守りの桁の分(段ごとに数限界値)。
const product_slack: usize = karatsuba_slack + 64;

/// 作業領域が断られるなら、計算の前に断られるように、同じ大きさを一度取って返す。
fn ensureRoom(gpa: Allocator, limbs: usize) Error!void {
    gpa.free(try gpa.alloc(Limb, limbs));
}

/// How a run of digits is cut: into `2^levels` leaves of `leaf_digits` digits each.
///
/// Why: 葉の桁数を先に決めて倍々にすると、一番上の累乗が値とほぼ同じ長さになることがあり、
/// 上下の長さが偏って、累乗の領域も増える。桁数を2のべきで割って葉の桁数を決めると、
/// どの段でも上下の長さがそろう。
const Split = struct {
    leaf_digits: usize,
    levels: usize,

    fn init(digit_count: usize, most_leaf_digits: usize) Split {
        var levels: usize = 0;
        while (std.math.shr(usize, digit_count - 1, levels) >= most_leaf_digits) levels += 1;
        return .{ .leaf_digits = std.math.shr(usize, digit_count - 1, levels) + 1, .levels = levels };
    }

    /// The limbs that hold the value of any leaf.
    fn leafLimbs(self: Split, radix: u8) usize {
        return limbsForDigits(self.leaf_digits, radix);
    }

    /// The limbs of all the leaves.
    fn limbs(self: Split, radix: u8) usize {
        return self.leafLimbs(radix) << @intCast(self.levels);
    }
};

/// The powers of the radix that the levels of a `Split` need: `items[k]` is
/// `radix ^ (leaf_digits * 2^k)`.
const Powers = struct {
    items: [limb_bits]Managed = undefined,
    len: usize = 0,

    fn init(gpa: Allocator, radix: u8, split: Split) Error!Powers {
        var self: Powers = .{};
        errdefer self.deinit();
        const radix_limbs = [_]Limb{radix};
        while (self.len < split.levels) {
            self.items[self.len] = if (self.len == 0)
                try pow(gpa, .{ .limbs = &radix_limbs, .positive = true }, split.leaf_digits)
            else
                try mul(gpa, self.items[self.len - 1].toConst(), self.items[self.len - 1].toConst());
            self.len += 1;
        }
        return self;
    }

    fn deinit(self: *Powers) void {
        for (self.items[0..self.len]) |*p| p.deinit();
    }
};

/// The reciprocals of `Powers`, for the levels where the divisor is long enough to use one.
const Reciprocals = struct {
    items: [limb_bits]?Managed = @splat(null),

    fn init(gpa: Allocator, powers: *const Powers) Error!Reciprocals {
        var self: Reciprocals = .{};
        errdefer self.deinit();
        for (powers.items[0..powers.len], 0..) |p, k| {
            if (p.len() < reciprocal_limbs) continue;
            self.items[k] = if (k > 0 and self.items[k - 1] != null)
                try reciprocalOfSquare(gpa, self.items[k - 1].?.toConst(), powers.items[k - 1].len(), p.toConst())
            else
                try reciprocal(gpa, p.toConst());
        }
        return self;
    }

    fn deinit(self: *Reciprocals) void {
        for (&self.items) |*item| if (item.*) |*r| r.deinit();
    }
};

/// `B^(2k+1) / p` を切り捨てた値(B は限界値の基数、k は `p` の限界値数)。std の除算で求める。
fn reciprocal(gpa: Allocator, p: Const) Error!Managed {
    const one = try gpa.alloc(Limb, 2 * p.limbs.len + 2);
    defer gpa.free(one);
    @memset(one, 0);
    one[one.len - 1] = 1;
    var d = try divide(gpa, .{ .limbs = one, .positive = true }, p, .truncate);
    d.r.deinit();
    return d.q;
}

/// `square = p^2` の、`reciprocal` と同じ形の逆数。`half` は `p`(k 限界値)の逆数である。
///
/// Why: `half^2` は、`square` の逆数のほぼ半分の桁まで正しい。そこからニュートン法を1回
/// 進めると、全部の桁が正しくなる。段ごとに1回で済むので、繰り返しは要らない。
///
/// 誤差: X = B^(2n+1) / square(n は `square` の限界値数)とし、`half` の誤差を e とする
/// (0 <= 真の値 - half <= e)。
/// - `x`(half^2 を X の桁にそろえて切り捨てた値)は、X を超えない。
/// - x + x(X - x)/X = X - (X - x)^2 / X なので、結果も X を超えない。
/// - (X - x)^2 / X は 4e^2/B 程度で、切り捨てる分(下の `drop` の2つと最後の商)を足しても、
///   結果の誤差は、e が2以下なら2に届かない。最初の段は1未満なので、どの段でも2未満である。
/// 逆数は、最下位に1限界値の守りの桁を持つ(指数の +1)。守りの桁が無いと、4e^2/B の割り算が
/// 無くなり、誤差が段ごとに2乗で増える。
fn reciprocalOfSquare(gpa: Allocator, half: Const, k: usize, square: Const) Error!Managed {
    const n = square.limbs.len;
    std.debug.assert(k >= 4 and (n == 2 * k or n == 2 * k - 1));
    var half_squared = try mul(gpa, half, half);
    defer half_squared.deinit();
    // half^2 は B^(4k+2) / square に、X は B^(2n+1) / square に当たる。
    const x = trimmed(half_squared.toConst().limbs[4 * k + 1 - 2 * n ..]);

    // error_term = B^(2n+1) - x * square = (X - x) * square。x が X に近いので、短い。
    var error_term = try mul(gpa, x, square);
    defer error_term.deinit();
    const window = error_term.limbs[0 .. 2 * n + 1];
    @memset(window[@min(error_term.len(), window.len)..], 0);
    negateLimbs(window);

    // x * error_term / B^(2n+1) は、半分の桁まで求めれば足りる。
    const drop_error = n - 2;
    const drop_x = n - k - 3;
    var correction = try mul(gpa, trimmed(x.limbs[drop_x..]), trimmed(window[drop_error..]));
    defer correction.deinit();
    return add(gpa, x, above(correction.toConst(), 2 * n + 1 - drop_x - drop_error));
}

/// The leaves of the magnitude of `a`, the lowest first, in `split.leafLimbs(radix)` limbs each.
///
/// 値を、葉の幅の区画の列に置き、上の段から順に、区画の組をその場で「余り、商」に置き換える。
fn splitValue(gpa: Allocator, a: Const, radix: u8, split: Split) Error![]Limb {
    const width = split.leafLimbs(radix);
    var powers: Powers = try .init(gpa, radix, split);
    defer powers.deinit();
    var reciprocals: Reciprocals = try .init(gpa, &powers);
    defer reciprocals.deinit();
    // 逆数を作る間は値の写しを持たない。持つと、確保のピークが1倍増える。
    const slots = try gpa.alloc(Limb, split.limbs(radix));
    errdefer gpa.free(slots);
    store(slots, a);
    var level = split.levels;
    while (level > 0) {
        level -= 1;
        const inverse: ?Const = if (reciprocals.items[level]) |r| r.toConst() else null;
        const pair = width << @intCast(level + 1);
        var at: usize = 0;
        while (at < slots.len) : (at += pair) {
            try divideSlot(gpa, slots[at..][0..pair], powers.items[level].toConst(), inverse);
        }
    }
    return slots;
}

/// `toString` の、値を分けて書く場合。`a` は0でなく、`split` の桁数に収まる。
fn toStringSplit(gpa: Allocator, a: Const, radix: u8, split: Split) Error![]u8 {
    const width = split.leafLimbs(radix);
    const total = split.limbs(radix);
    // Why: 断られるなら、計算の前に断られるようにする(`mul` と同じ試し取り)。確保のピークは、
    // 割る間は値の5倍で、書く間は区画と文字列と先頭の葉の写しである。5倍の内訳は、逆数を使う
    // なら区画、累乗、逆数、積、積の一時領域が1倍ずつ、使わないなら区画と累乗が1倍ずつと、std の
    // 除算の商と余りと作業領域が3倍である。
    const dividing = 5 * total + if (total / 2 >= reciprocal_limbs) product_slack else 0;
    const writing = total + ((split.leaf_digits << @intCast(split.levels)) + split.leaf_digits) / @sizeOf(Limb);
    try ensureRoom(gpa, @max(dividing, writing) + small_slack);

    const slots = try splitValue(gpa, a, radix, split);
    defer gpa.free(slots);

    // 葉の桁数を切り上げるので、段が多いと、先頭の葉がいくつか0になる。
    var top = total - width;
    while (trimmed(slots[top..][0..width]).eqlZero()) top -= width;
    const first = try gpa.alloc(u8, split.leaf_digits);
    defer gpa.free(first);
    writeLeaf(slots[top..][0..width], first, radix);
    const head = std.mem.trimStart(u8, first, "0");
    const sign_len: usize = @intFromBool(!a.positive);
    const text = try gpa.alloc(u8, sign_len + head.len + top / width * split.leaf_digits);
    if (sign_len == 1) text[0] = '-';
    @memcpy(text[sign_len..][0..head.len], head);
    var end = text.len;
    var at: usize = 0;
    while (at < top) : (at += width) {
        writeLeaf(slots[at..][0..width], text[end - split.leaf_digits .. end], radix);
        end -= split.leaf_digits;
    }
    return text;
}

/// Replaces the value of `slot` by its quotient by `p`, in the upper half of `slot`, and its
/// remainder, in the lower half.
///
/// 値は `p^2` より小さく、`p` は `slot` の半分に収まる。`inverse` は `p` の逆数(`reciprocal`)で、
/// 無ければ std の除算を使う。
///
/// 逆数を使う除算は Barrett の方法である(Handbook of Applied Cryptography の 14.42)。k を `p` の
/// 限界値数、v を値、m を守りの桁を落とした逆数とすると、floor(v / B^(k-1)) * m / B^(k+1) は、
/// 商を超えず、不足は数個に収まる。不足の分だけ、余りから `p` を引き直す。
fn divideSlot(gpa: Allocator, slot: []Limb, p: Const, inverse: ?Const) Error!void {
    const half = slot.len / 2;
    const k = p.limbs.len;
    const low = slot[0..half];
    const high = slot[half..];
    const value = trimmed(slot);
    if (value.orderAbs(p) == .lt) return;
    const m = inverse orelse {
        var d = try divide(gpa, value, p, .truncate);
        defer d.q.deinit();
        defer d.r.deinit();
        store(low, d.r.toConst());
        store(high, d.q.toConst());
        return;
    };

    // 余りは B^(k+1) を法として求めるので、値の下の k + 1 限界値だけを残せば、商を上に置ける。
    var top = slot[k];
    {
        var scaled = try mul(gpa, trimmed(value.limbs[k - 1 ..]), trimmed(m.limbs[1..]));
        defer scaled.deinit();
        store(high, above(scaled.toConst(), k + 1));
    }
    var product = try mul(gpa, trimmed(high), p);
    defer product.deinit();
    @memset(product.limbs[product.len()..], 0);
    const rest = low[0..k];
    top = top -% product.limbs[k] -% subtractLimbs(rest, product.limbs[0..k]);
    while (top != 0 or trimmed(rest).orderAbs(p) != .lt) {
        top -= subtractLimbs(rest, p.limbs);
        for (high) |*limb| {
            limb.* +%= 1;
            if (limb.* != 0) break;
        }
    }
    @memset(low[k..], 0);
}

/// Writes the value of `limbs` in exactly `out.len` digits, and leaves zero in `limbs`.
///
/// std の方法と同じく、限界値の半分の幅で割って、数桁ずつ切り出す(2倍の幅の割り算を避ける)。
/// std の `toString` を使わないのは、上位の0を書かず、作業領域を別に要るからである。
fn writeLeaf(limbs: []Limb, out: []u8, radix: u8) void {
    const half_bits = limb_bits / 2;
    const HalfLimb = std.math.big.HalfLimb;
    const digits_per_pass = std.math.log(HalfLimb, radix, std.math.maxInt(HalfLimb));
    const divisor = std.math.pow(Limb, radix, digits_per_pass);
    var len = limbs.len;
    var end = out.len;
    while (end > 0) {
        while (len > 0 and limbs[len - 1] == 0) len -= 1;
        var rem: Limb = 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            const high = rem << half_bits | limbs[i] >> half_bits;
            const low = (high % divisor) << half_bits | (limbs[i] & std.math.maxInt(HalfLimb));
            limbs[i] = (high / divisor) << half_bits | low / divisor;
            rem = low % divisor;
        }
        for (0..@min(digits_per_pass, end)) |_| {
            end -= 1;
            out[end] = std.fmt.digitToChar(@intCast(rem % radix), .lower);
            rem /= radix;
        }
        std.debug.assert(rem == 0);
    }
    std.debug.assert(trimmed(limbs).eqlZero());
}

/// An upper bound on the digits of `a` in `radix`, at most a few digits over.
fn digitsUpperBound(a: Const, radix: u8) usize {
    const bits: f64 = @floatFromInt(a.bitCountAbs());
    return @as(usize, @intFromFloat(bits / @log2(@as(f64, @floatFromInt(radix))))) + 2;
}

/// 上位の0の限界値を除いた、`limbs` の値。`limbs` は空でない。
fn trimmed(limbs: []const Limb) Const {
    var len = limbs.len;
    while (len > 1 and limbs[len - 1] == 0) len -= 1;
    return .{ .limbs = limbs[0..len], .positive = true };
}

/// `a` を `count` 限界値だけ右へずらした値。
fn above(a: Const, count: usize) Const {
    const zero = [_]Limb{0};
    return if (a.limbs.len > count) trimmed(a.limbs[count..]) else .{ .limbs = &zero, .positive = true };
}

/// `a` を `limbs` に写し、残りを0にする。
fn store(limbs: []Limb, a: Const) void {
    @memcpy(limbs[0..a.limbs.len], a.limbs);
    @memset(limbs[a.limbs.len..], 0);
}

/// `r` から同じ長さの `a` を引き、上位への借りを返す。
fn subtractLimbs(r: []Limb, a: []const Limb) Limb {
    var borrow: Limb = 0;
    for (r, a) |*x, y| {
        const first = @subWithOverflow(x.*, y);
        const second = @subWithOverflow(first[0], borrow);
        x.* = second[0];
        borrow = first[1] | second[1];
    }
    return borrow;
}

/// `r` に、`r` より長くない `a` を足す。和は `r` に収まる。
fn addLimbs(r: []Limb, a: []const Limb) void {
    var carry: Limb = 0;
    for (r[0..a.len], a) |*x, y| {
        const first = @addWithOverflow(x.*, y);
        const second = @addWithOverflow(first[0], carry);
        x.* = second[0];
        carry = first[1] | second[1];
    }
    for (r[a.len..]) |*x| {
        if (carry == 0) break;
        const sum = @addWithOverflow(x.*, carry);
        x.* = sum[0];
        carry = sum[1];
    }
    std.debug.assert(carry == 0);
}

/// `limbs` を、`B^limbs.len` を法とする符号を替えた値に置き換える。
fn negateLimbs(limbs: []Limb) void {
    var carry: Limb = 1;
    for (limbs) |*limb| {
        const sum = @addWithOverflow(~limb.*, carry);
        limb.* = sum[0];
        carry = sum[1];
    }
}

/// 基数が2のべきのときの `toString`。
///
/// Why: Zig 0.17.0 の `Const.toString` は、2のべきの基数で、限界値ごとに桁を切り出し、
/// 限界値の境目を桁が跨ぐ場合(64 が log2(基数) で割り切れない基数8と32)を扱わない。
/// 基数8で3限界値の値を書くと、2限界値目以降の桁がずれた別の列になる(実機で確認した。
/// `parseDigits` の結果を16進で書くと正しいので、誤りは書き出しの側にある)。上流で
/// 直っているかは未確認である。直っても、この関数は桁の切り出しを限界値の境目をまたいで
/// 行うだけなので、残して害はない。基数2と16は std でも正しいが、経路を1つにするため
/// 2のべきは全部ここを通す。
fn toStringPowerOfTwo(gpa: Allocator, a: Const, radix: u8) Error![]u8 {
    if (a.eqlZero()) return gpa.dupe(u8, "0");
    const width: usize = std.math.log2_int(u8, radix);
    const digit_count = (a.bitCountAbs() + width - 1) / width;
    const sign_len: usize = @intFromBool(!a.positive);
    const out = try gpa.alloc(u8, sign_len + digit_count);
    if (sign_len == 1) out[0] = '-';
    for (0..digit_count) |i| {
        const offset = (digit_count - 1 - i) * width;
        out[sign_len + i] = std.fmt.digitToChar(bitsAt(a.limbs, offset, width), .lower);
    }
    return out;
}

/// `limbs` を下位から並べたビット列の、offset ビット目から width ビット(width は limb_bits 未満)。
fn bitsAt(limbs: []const Limb, offset: usize, width: usize) u8 {
    const index = offset / limb_bits;
    const bit: std.math.Log2Int(Limb) = @intCast(offset % limb_bits);
    var v: Limb = limbs[index] >> bit;
    if (bit != 0 and index + 1 < limbs.len) {
        v |= limbs[index + 1] << @intCast(limb_bits - @as(usize, bit));
    }
    const mask = (@as(Limb, 1) << @intCast(width)) - 1;
    return @intCast(v & mask);
}

/// log2(radix) を 1024 倍して切り上げた値。`limbsForDigits` が整数だけで上限を求める。
const log2_radix_x1024: [37]u32 = blk: {
    var t: [37]u32 = @splat(0);
    for (2..37) |r| t[r] = @intFromFloat(@ceil(@log2(@as(f64, @floatFromInt(r))) * 1024));
    break :blk t;
};

/// An upper bound on the limbs of the value `digit_count` digits in `radix` can have.
///
/// 基数が2のべきなら誤差は高々1限界値、10では約0.1%である。桁数が `usize` の
/// 上限に近くてもあふれない。
pub fn limbsForDigits(digit_count: usize, radix: u8) usize {
    std.debug.assert(radix >= 2 and radix <= 36);
    const bits = @as(u128, digit_count) * log2_radix_x1024[radix] / 1024;
    return @intCast(bits / limb_bits + 1);
}

/// An upper bound on the limbs of `base ^ exponent`, or null when `pow` cannot compute it.
///
/// 0、1、-1 の底は指数によらず1を返す。それ以外の底は、指数が u32 に収まり、
/// 大きさが `usize` に収まるときだけ値を返す。上限は、底のビット数 × 指数を使うので、
/// 実際より最大で指数ビットだけ大きい(3 の累乗なら約26%)。見積りは確保の上限との
/// 照合に使うだけなので、大きめに出てよい。数えるのは結果の限界値数だけで、`pow` の
/// 作業用の確保は含まない(`pow` の doc コメントを参照)。
pub fn limbsForPow(base: Const, exponent: u64) ?usize {
    if (exponent == 0 or isUnit(base)) return 1;
    if (exponent > std.math.maxInt(u32)) return null;
    const bits = std.math.mul(usize, base.bitCountAbs(), @intCast(exponent)) catch return null;
    // `pow` が使う `calcPowLimbsBufferLen` は、限界値の数に切り上げるために `limb_bits - 1` を
    // 足す。足してあふれる大きさは計算できない(32ビットの `usize` で `2^2147483647` が当たる)。
    _ = std.math.add(usize, bits, limb_bits - 1) catch return null;
    return bits / limb_bits + 1;
}

test {
    std.testing.refAllDecls(@This());
}

const testing = std.testing;
const tgpa = testing.allocator;

const edge_values = [_]i64{
    0,                        1,                        -1,
    2,                        -2,                       3,
    -3,                       7,                        -7,
    10,                       -10,                      255,
    256,                      65535,                    65536,
    1 << 32,                  -(1 << 32),               1_000_000_007,
    -999_999_999_999,         std.math.maxInt(i64),     std.math.minInt(i64),
    std.math.maxInt(i64) - 1, std.math.minInt(i64) + 1,
};

fn fromInt(v: anytype) !Managed {
    return Managed.initSet(tgpa, v);
}

/// 零は長さ1の正の値で、最上位の限界値は0でない。
fn expectNormalized(m: Managed) !void {
    const c = m.toConst();
    if (c.eqlZero()) {
        try testing.expect(m.isPositive());
        try testing.expectEqual(@as(usize, 1), c.limbs.len);
    } else {
        try testing.expect(c.limbs[c.limbs.len - 1] != 0);
    }
}

fn expectValue(want: i128, got: Managed) !void {
    try expectNormalized(got);
    try testing.expectEqual(want, try got.toInt(i128));
}

fn checkPair(a: i64, b: i64) !void {
    var ma = try fromInt(a);
    defer ma.deinit();
    var mb = try fromInt(b);
    defer mb.deinit();
    const wa: i128 = a;
    const wb: i128 = b;

    var s = try add(tgpa, ma.toConst(), mb.toConst());
    defer s.deinit();
    try expectValue(wa + wb, s);

    var d = try sub(tgpa, ma.toConst(), mb.toConst());
    defer d.deinit();
    try expectValue(wa - wb, d);

    var p = try mul(tgpa, ma.toConst(), mb.toConst());
    defer p.deinit();
    try expectValue(wa * wb, p);

    if (b != 0) {
        var f = try divide(tgpa, ma.toConst(), mb.toConst(), .floor);
        defer f.q.deinit();
        defer f.r.deinit();
        try expectValue(@divFloor(wa, wb), f.q);
        try expectValue(@mod(wa, wb), f.r);

        var t = try divide(tgpa, ma.toConst(), mb.toConst(), .truncate);
        defer t.q.deinit();
        defer t.r.deinit();
        try expectValue(@divTrunc(wa, wb), t.q);
        try expectValue(@rem(wa, wb), t.r);
    }

    var g = try gcd(tgpa, ma.toConst(), mb.toConst());
    defer g.deinit();
    try expectValue(refGcd(@abs(wa), @abs(wb)), g);
}

fn refGcd(a: u128, b: u128) i128 {
    var x = a;
    var y = b;
    while (y != 0) {
        const t = x % y;
        x = y;
        y = t;
    }
    return @intCast(x);
}

test "mul refuses before it computes when the temporaries of Karatsuba's method are refused" {
    // 結果の確保(1回目)は通り、一時領域(2回目)は断られる。断られたら、2乗の方法に黙って
    // 切り替えず、エラーにする。
    const limbs = 100;
    var storage: [limbs]Limb = undefined;
    @memset(&storage, std.math.maxInt(Limb));
    const a: Const = .{ .limbs = &storage, .positive = true };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, mul(failing.allocator(), a, a));
    // 小さい乗算は一時領域を取らないので、同じ条件でも通る。
    var small_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var small = try mul(small_failing.allocator(), .{ .limbs = storage[0..48], .positive = true }, .{ .limbs = storage[0..48], .positive = true });
    small.deinit();
    // 断られなければ、積は正しい: (2^(64n) - 1)^2 = 2^(128n) - 2^(64n+1) + 1。
    var product = try mul(std.testing.allocator, a, a);
    defer product.deinit();
    try std.testing.expectEqual(2 * limbs, product.len());
    try std.testing.expectEqual(@as(Limb, 1), product.limbs[0]);
    try std.testing.expectEqual(@as(Limb, 0), product.limbs[1]);
    try std.testing.expectEqual(std.math.maxInt(Limb) - 1, product.limbs[limbs]);
    try std.testing.expectEqual(std.math.maxInt(Limb), product.limbs[2 * limbs - 1]);
}

test "mul asks for the whole probe, and only when the shorter factor is long enough" {
    // 大きさで断る割り当て器(250 limb 分の固定の領域。`Limb` の幅によらない)を使い、試し取りの
    // 大きさと条件を固定する。
    var storage: [100]Limb = undefined;
    @memset(&storage, std.math.maxInt(Limb));
    const long: Const = .{ .limbs = &storage, .positive = true };
    const short: Const = .{ .limbs = storage[0..10], .positive = true };
    const budget_limbs = 250;
    var buffer: [budget_limbs * @sizeOf(Limb)]u8 align(@alignOf(Limb)) = undefined;
    // 100 桁 x 100 桁: 結果は 200 桁で入るが、試し取り(264 桁)は入らない。
    {
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        try std.testing.expectError(error.OutOfMemory, mul(fixed.allocator(), long, long));
    }
    // 100 桁 x 10 桁: 短い方が閾値以下なので、試し取りをしない。学校式で、領域は結果の分だけ。
    {
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        var product = try mul(fixed.allocator(), long, short);
        defer product.deinit();
        try std.testing.expectEqual(110, product.len());
    }
}

/// Random limbs, all bits set, or random limbs with zeros in the middle half.
const Shape = enum { random, largest, gap };

/// `limbs` を、`shape` の値で埋める。最上位の限界値は0でない。
fn fillLimbs(rand: std.Random, limbs: []Limb, shape: Shape) void {
    rand.bytes(std.mem.sliceAsBytes(limbs));
    if (shape == .largest) @memset(limbs, std.math.maxInt(Limb));
    if (shape == .gap) @memset(limbs[limbs.len / 4 .. limbs.len - limbs.len / 4], 0);
    limbs[limbs.len - 1] |= 1;
}

/// 長さの組の全部で、積が学校式と一致し、試し取りの大きさがちょうど通る上限では、途中で一度も
/// 断られない。
fn unbalancedProductChecks(lengths: []const usize) !void {
    var prng: std.Random.DefaultPrng = .init(0x14b_0001);
    const rand = prng.random();
    const storage = try tgpa.alloc(Limb, 2 * std.mem.max(usize, lengths));
    defer tgpa.free(storage);
    for (lengths) |m| for (lengths) |n| for (std.enums.values(Shape)) |shape| {
        fillLimbs(rand, storage[0..m], shape);
        fillLimbs(rand, storage[m..][0..n], shape);
        const a: Const = .{ .limbs = storage[0..m], .positive = false };
        const b: Const = .{ .limbs = storage[m..][0..n], .positive = true };
        var expected = try schoolbook(tgpa, a, b);
        defer expected.deinit();
        var limited: Limited = .{ .limit = (2 * (m + n) + karatsuba_slack) * @sizeOf(Limb) };
        var product = try mul(limited.allocator(), a, b);
        defer product.deinit();
        try expectNormalized(product);
        try testing.expect(product.toConst().eql(expected.toConst()));
        // 途中に0が並ぶ値では、標準ライブラリが、分けた値の上位の0を除くので、釣り合った積の
        // 中でも長さが偏り、断られることがある。
        if (shape != .gap) try testing.expectEqual(0, limited.refusals);
        if (@min(m, n) > karatsuba_threshold) {
            // 1バイトでも足りなければ、計算の前に断る。
            var under: Limited = .{ .limit = limited.limit - 1 };
            try testing.expectError(error.OutOfMemory, mul(under.allocator(), a, b));
            // 結果、試し取り、控えのほかに、平衡な積のそれぞれが一時領域を確保する。学校式に
            // 切り替わっていれば、確保はこれより少ない。
            const blocks = @max(m, n) / @min(m, n);
            if (shape != .gap) try testing.expect(limited.grants >= 2 + blocks + @intFromBool(m != n));
        }
    };
}

test "addLimbs carries through the limbs above the shorter number" {
    const top = std.math.maxInt(Limb);
    var r = [_]Limb{ top, top, top, top, 5, 6 };
    addLimbs(&r, &.{ 1, 0 });
    try testing.expectEqualSlices(Limb, &.{ 0, 0, 0, 0, 6, 6 }, &r);
    // 桁上がりを足すだけで繰り上がる限界値と、2つの和で繰り上がる限界値。
    var s = [_]Limb{ top, 0, 7 };
    addLimbs(&s, &.{ top, top });
    try testing.expectEqualSlices(Limb, &.{ top - 1, 0, 8 }, &s);
}

test "products of factors of unlike lengths agree with the schoolbook method, and stay in the room asked for" {
    try unbalancedProductChecks(&.{ 1, 2, 47, 48, 49, 50, 73, 74, 75, 96, 97, 98, 99, 146, 147, 148, 200, 333 });
}

test "products of long factors of unlike lengths agree with the schoolbook method" {
    try tier.slow();
    try unbalancedProductChecks(&.{ 49, 500, 749, 750, 751, 999, 1000, 1001, 1499, 1500, 1501, 1999, 2000, 2001, 7300 });
}

test "a product refused at any point leaves nothing behind" {
    var prng: std.Random.DefaultPrng = .init(0x14b_0002);
    var storage: [400]Limb = undefined;
    fillLimbs(prng.random(), storage[0..250], .random);
    fillLimbs(prng.random(), storage[250..], .random);
    const a: Const = .{ .limbs = storage[0..250], .positive = true };
    const b: Const = .{ .limbs = storage[250..], .positive = true };
    var expected = try schoolbook(tgpa, a, b);
    defer expected.deinit();
    var refused: usize = 0;
    for (0..1000) |i| {
        var failing = testing.FailingAllocator.init(tgpa, .{ .fail_index = i });
        if (mul(failing.allocator(), a, b)) |p| {
            var product = p;
            defer product.deinit();
            try testing.expect(product.toConst().eql(expected.toConst()));
            if (!failing.has_induced_failure) break;
        } else |_| refused += 1;
    } else return error.TestUnexpectedResult;
    // 結果、試し取り、足し込みの控え。
    try testing.expect(refused >= 3);
}

test "add, sub, mul, divide and gcd agree with i128 on the edge values" {
    for (edge_values) |a| {
        for (edge_values) |b| try checkPair(a, b);
    }
}

test "add, sub, mul, divide and gcd agree with i128 on random i64 values" {
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0001);
    const rand = prng.random();
    for (0..2000) |_| {
        const a = rand.int(i64);
        // 桁数の違う組と、同じ符号の組が偏らないよう、小さい値も混ぜる。
        const b = if (rand.boolean()) rand.int(i64) else rand.intRangeAtMost(i64, -1000, 1000);
        try checkPair(a, b);
        try checkPair(b, a);
    }
}

test "a zero result is positive even when the operand signs differ" {
    var big = try parseDigits(tgpa, "123456789012345678901234567890", 10);
    defer big.deinit();
    big.negate();
    var zero = try fromInt(0);
    defer zero.deinit();

    var p = try mul(tgpa, zero.toConst(), big.toConst());
    defer p.deinit();
    try expectValue(0, p);

    var q = try mul(tgpa, big.toConst(), zero.toConst());
    defer q.deinit();
    try expectValue(0, q);

    var s = try sub(tgpa, big.toConst(), big.toConst());
    defer s.deinit();
    try expectValue(0, s);

    var d = try divide(tgpa, big.toConst(), big.toConst(), .floor);
    defer d.q.deinit();
    defer d.r.deinit();
    try expectValue(1, d.q);
    try expectValue(0, d.r);

    var g = try gcd(tgpa, zero.toConst(), zero.toConst());
    defer g.deinit();
    try expectValue(0, g);
}

test "gcd with zero and with a multi-limb operand" {
    var big = try parseDigits(tgpa, "340282366920938463463374607431768211456", 10); // 2^128
    defer big.deinit();
    big.negate();
    var zero = try fromInt(0);
    defer zero.deinit();
    var twelve = try fromInt(12);
    defer twelve.deinit();

    var g1 = try gcd(tgpa, zero.toConst(), big.toConst());
    defer g1.deinit();
    try expectNormalized(g1);
    try testing.expect(g1.toConst().eql(big.toConst().abs()));

    var g2 = try gcd(tgpa, big.toConst(), twelve.toConst());
    defer g2.deinit();
    try expectValue(4, g2);
}

test "divide by a multi-limb divisor rounds as R7RS 6.2.6 describes" {
    // -(2^100 + 1) を 2^64 で割る。
    var a = try parseDigits(tgpa, "1267650600228229401496703205377", 10);
    defer a.deinit();
    a.negate();
    var b = try fromInt(@as(u128, 1) << 64);
    defer b.deinit();

    var f = try divide(tgpa, a.toConst(), b.toConst(), .floor);
    defer f.q.deinit();
    defer f.r.deinit();
    // floor: q = -(2^36) - 1、r = 2^64 - 1
    try expectValue(-(@as(i128, 1) << 36) - 1, f.q);
    try expectValue((@as(i128, 1) << 64) - 1, f.r);

    var t = try divide(tgpa, a.toConst(), b.toConst(), .truncate);
    defer t.q.deinit();
    defer t.r.deinit();
    try expectValue(-(@as(i128, 1) << 36), t.q);
    try expectValue(-1, t.r);
}

/// 10進の乱数列から、桁数 digit_count の符号つきの値を作る。
fn randomValue(rand: std.Random, digit_count: usize) !Managed {
    const text = try tgpa.alloc(u8, digit_count);
    defer tgpa.free(text);
    for (text, 0..) |*ch, i| ch.* = '0' + rand.intRangeAtMost(u8, if (i == 0) 1 else 0, 9);
    var m = try parseDigits(tgpa, text, 10);
    if (rand.boolean()) m.negate();
    return m;
}

fn expectSignOf(want_positive: bool, m: Managed) !void {
    if (!m.eqlZero()) try testing.expectEqual(want_positive, m.isPositive());
}

test "divide of multi-limb values satisfies q * b + r == a with the rounding's remainder sign" {
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0005);
    const rand = prng.random();
    for (0..300) |_| {
        // Managed の最小の確保は4限界値なので、それを超える桁数も混ぜる。
        var a = try randomValue(rand, rand.intRangeAtMost(usize, 1, 200));
        defer a.deinit();
        var b = try randomValue(rand, rand.intRangeAtMost(usize, 1, 120));
        defer b.deinit();
        inline for (.{ Rounding.floor, Rounding.truncate }) |mode| {
            var d = try divide(tgpa, a.toConst(), b.toConst(), mode);
            defer d.q.deinit();
            defer d.r.deinit();
            try expectNormalized(d.q);
            try expectNormalized(d.r);
            var qb = try mul(tgpa, d.q.toConst(), b.toConst());
            defer qb.deinit();
            var sum = try add(tgpa, qb.toConst(), d.r.toConst());
            defer sum.deinit();
            try testing.expect(sum.toConst().eql(a.toConst()));
            try testing.expectEqual(std.math.Order.lt, d.r.toConst().orderAbs(b.toConst()));
            try expectSignOf(if (mode == .floor) b.isPositive() else a.isPositive(), d.r);
        }
    }
}

test "gcd of multi-limb values divides both and is divisible by the common factor" {
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0006);
    const rand = prng.random();
    for (0..100) |_| {
        var f = try randomValue(rand, rand.intRangeAtMost(usize, 1, 80));
        defer f.deinit();
        var x = try randomValue(rand, rand.intRangeAtMost(usize, 1, 80));
        defer x.deinit();
        var y = try randomValue(rand, rand.intRangeAtMost(usize, 1, 80));
        defer y.deinit();
        var fx = try mul(tgpa, f.toConst(), x.toConst());
        defer fx.deinit();
        var fy = try mul(tgpa, f.toConst(), y.toConst());
        defer fy.deinit();
        var g = try gcd(tgpa, fx.toConst(), fy.toConst());
        defer g.deinit();
        try expectNormalized(g);
        try testing.expect(g.isPositive());
        // gcd(f x, f y) は f の倍数で、f x と f y を割り切る。
        for ([_]Managed{ f, fx, fy }, 0..) |m, i| {
            var d = try divide(tgpa, if (i == 0) g.toConst() else m.toConst(), if (i == 0) f.toConst() else g.toConst(), .truncate);
            defer d.q.deinit();
            defer d.r.deinit();
            try testing.expect(d.r.eqlZero());
        }
        // 0 との gcd は絶対値になる。
        var zero = try fromInt(0);
        defer zero.deinit();
        var g0 = try gcd(tgpa, zero.toConst(), fx.toConst());
        defer g0.deinit();
        try testing.expect(g0.toConst().eql(fx.toConst().abs()));
    }
}

test "log2_radix_x1024 is the smallest upper bound of log2(radix) * 1024" {
    // radix^1024 <= 2^table[radix] < 2 * radix^1024 を、整数だけで確かめる。
    for (2..37) |r| {
        var base = try fromInt(r);
        defer base.deinit();
        var p = try pow(tgpa, base.toConst(), 1024);
        defer p.deinit();
        var upper = try fromInt(1);
        defer upper.deinit();
        try upper.shiftLeft(&upper, log2_radix_x1024[r]);
        var lower = try fromInt(1);
        defer lower.deinit();
        try lower.shiftLeft(&lower, log2_radix_x1024[r] - 1);
        try testing.expect(p.toConst().order(upper.toConst()) != .gt);
        try testing.expectEqual(std.math.Order.gt, p.toConst().order(lower.toConst()));
    }
}

test "sqrt gives the largest root whose square does not exceed the number" {
    var zero = try fromInt(@as(i64, 0));
    defer zero.deinit();
    var r0 = try sqrt(tgpa, zero.toConst());
    defer r0.deinit();
    try expectValue(0, r0);
    var k: i128 = 1;
    while (k < (1 << 60)) : (k = k * 3 + 1) {
        for ([_]i128{ k * k - 1, k * k, k * k + 1 }) |n| {
            var mn = try Managed.initSet(tgpa, n);
            defer mn.deinit();
            var r = try sqrt(tgpa, mn.toConst());
            defer r.deinit();
            const expected: i128 = @intCast(std.math.sqrt(@as(u128, @intCast(n))));
            try expectValue(expected, r);
        }
    }
}

test "pow agrees with repeated multiplication in i128" {
    var base: i64 = -9;
    while (base <= 9) : (base += 1) {
        var mb = try fromInt(base);
        defer mb.deinit();
        var expected: i128 = 1;
        var exp: u64 = 0;
        while (exp <= 40) : (exp += 1) {
            var p = try pow(tgpa, mb.toConst(), exp);
            defer p.deinit();
            try expectValue(expected, p);
            expected = std.math.mul(i128, expected, base) catch break;
        }
    }
}

test "pow of zero, one and minus one accepts any exponent" {
    var zero = try fromInt(0);
    defer zero.deinit();
    var one = try fromInt(1);
    defer one.deinit();
    var minus_one = try fromInt(-1);
    defer minus_one.deinit();
    const huge: u64 = (1 << 40) + 1;

    var p0 = try pow(tgpa, zero.toConst(), 0);
    defer p0.deinit();
    try expectValue(1, p0);
    var p1 = try pow(tgpa, zero.toConst(), huge);
    defer p1.deinit();
    try expectValue(0, p1);
    var p2 = try pow(tgpa, one.toConst(), huge);
    defer p2.deinit();
    try expectValue(1, p2);
    var p3 = try pow(tgpa, minus_one.toConst(), huge);
    defer p3.deinit();
    try expectValue(-1, p3);
    var p4 = try pow(tgpa, minus_one.toConst(), huge - 1);
    defer p4.deinit();
    try expectValue(1, p4);
}

test "pow of a multi-limb base equals repeated multiplication" {
    var base = try parseDigits(tgpa, "123456789012345678901234567890", 10);
    defer base.deinit();
    base.negate();
    var acc = try fromInt(1);
    defer acc.deinit();
    for (0..12) |e| {
        var p = try pow(tgpa, base.toConst(), e);
        defer p.deinit();
        try expectNormalized(p);
        try testing.expect(p.toConst().eql(acc.toConst()));
        const next = try mul(tgpa, acc.toConst(), base.toConst());
        acc.deinit();
        acc = next;
    }
}

/// `base` to the power `e` by the standard library alone.
fn standardPow(gpa: Allocator, base: Const, e: u32) !Managed {
    const needed = std.math.big.int.calcPowLimbsBufferLen(base.bitCountAbs(), e);
    var r = try zeroed(gpa, needed);
    errdefer r.deinit();
    const scratch = try gpa.alloc(Limb, needed);
    defer gpa.free(scratch);
    var m = r.toMutable();
    m.pow(base, e, scratch);
    finish(&r, m);
    return r;
}

/// 標準ライブラリの累乗と一致する。標準ライブラリの方法で足りた上限なら計算でき、上限に余裕が
/// あれば、長い結果は `mul` を通して作る。
fn powChecks(base: Const, exponents: []const u32) !void {
    for (exponents) |e| {
        var standard: Limited = .{ .limit = std.math.maxInt(usize) };
        var expected = try standardPow(standard.allocator(), base, e);
        defer expected.deinit();
        var free: Limited = .{ .limit = std.math.maxInt(usize) };
        var tight: Limited = .{ .limit = standard.peak };
        for ([_]*Limited{ &free, &tight }) |limited| {
            var p = try pow(limited.allocator(), base, e);
            defer p.deinit();
            try expectNormalized(p);
            try testing.expect(p.toConst().eql(expected.toConst()));
        }
        // 試し取りの大きさが、そのあとのピークに足りる。
        if (free.grants > 2) try testing.expect(free.peak <= free.first);
        try testing.expectEqual(expected.len() > 2 * pow_split_limbs, free.grants > 2);
        // 短い底では、試し取りは標準ライブラリのピーク(結果の2倍)の約1.25倍までである。
        // 大きすぎると、上限の近くで標準ライブラリの方法に戻る範囲が広がる。
        if (free.grants > 2 and base.limbs.len <= karatsuba_threshold) {
            try testing.expect(free.first <= standard.peak / 4 * 5 + 2 * karatsuba_slack * @sizeOf(Limb));
            // 平方の Karatsuba 法は、段ごとに一時領域を確保する。学校式だけなら、確保は10回に届かない。
            try testing.expect(free.grants > 30);
        }
    }
}

test "pow of a long result refused at any point leaves nothing behind" {
    const seven = [_]Limb{7};
    const base: Const = .{ .limbs = &seven, .positive = true };
    const e = 4 * pow_split_limbs * limb_bits / 3 + 1;
    var refused: usize = 0;
    for (0..1000) |i| {
        var failing = testing.FailingAllocator.init(tgpa, .{ .fail_index = i });
        if (pow(failing.allocator(), base, e)) |p| {
            var power = p;
            power.deinit();
            if (!failing.has_induced_failure) break;
        } else |_| refused += 1;
    } else return error.TestUnexpectedResult;
    try testing.expect(refused > 3);
}

test "pow of long results agrees with the standard library, in no more room than it took" {
    for ([_]Limb{ 3, 7, 10, 255, std.math.maxInt(Limb) }) |v| {
        const limbs = [_]Limb{v};
        const per_limb = (limb_bits - 1) / @as(usize, std.math.log2_int(Limb, v));
        const base: Const = .{ .limbs = &limbs, .positive = v != 7 };
        const long: u32 = @intCast(3 * pow_split_limbs * per_limb);
        try powChecks(base, &.{ 1, 2, 3, 100, long, long + 1, long | 0xff });
    }
    // 長い底では、底を掛ける積も Karatsuba 法になる。
    var prng: std.Random.DefaultPrng = .init(0x14b_0003);
    var storage: [pow_split_limbs + 60]Limb = undefined;
    for ([_]usize{ 2, karatsuba_threshold, karatsuba_threshold + 1, 60, pow_split_limbs + 60 }) |len| {
        fillLimbs(prng.random(), storage[0..len], .random);
        const e: u32 = @intCast(3 * pow_split_limbs / len + 1);
        try powChecks(.{ .limbs = storage[0..len], .positive = false }, &.{ 2, 3, e, e + 1 });
    }
    // 両端の限界値だけが0でない底。途中の値も0が多い。
    @memset(storage[1..59], 0);
    const sparse: Const = .{ .limbs = storage[0..60], .positive = true };
    try powChecks(sparse, &.{ 2, 3, 40, 41 });
    // 0の多い値は、平方も、底を掛ける積も学校式で計算する。Karatsuba 法なら、段ごとに確保する。
    // 両端を1にするのは、途中の値の0を多く保つためである。
    storage[0] = 1;
    storage[59] = 1;
    var limited: Limited = .{ .limit = std.math.maxInt(usize) };
    var power = try pow(limited.allocator(), sparse, 41);
    defer power.deinit();
    try testing.expect(limited.grants < 10);
}

test "schoolbook squares and multiplies in the room of the result alone" {
    var prng: std.Random.DefaultPrng = .init(0x14b_0004);
    var storage: [140]Limb = undefined;
    for ([_]Shape{ .random, .largest, .gap }) |shape| for ([_]usize{ 1, 2, 60, 70 }) |len| {
        fillLimbs(prng.random(), storage[0..len], shape);
        @memcpy(storage[70..][0..len], storage[0..len]);
        const a: Const = .{ .limbs = storage[0..len], .positive = false };
        // 同じ値の写しとの積は、平方専用の計算を通らない。
        const copy: Const = .{ .limbs = storage[70..][0..len], .positive = false };
        var expected = try schoolbook(tgpa, a, copy);
        defer expected.deinit();
        for ([_]Const{ a, a.negate() }) |b| {
            // 標準ライブラリの整数は、少なくとも4限界値を確保する。
            var limited: Limited = .{ .limit = @max(4, 2 * len + 1) * @sizeOf(Limb) };
            var product = try schoolbook(limited.allocator(), a, b);
            defer product.deinit();
            try expectNormalized(product);
            try testing.expectEqual(b.positive, !product.isPositive());
            try testing.expect(product.toConst().eqlAbs(expected.toConst()));
        }
    };
}

test "mulForPow uses the schoolbook method only when a quarter of the shorter factor or less is not zero" {
    var storage: [240]Limb = undefined;
    for ([_]usize{ 1, 25, 26, 100 }) |nonzero| {
        @memset(&storage, std.math.maxInt(Limb));
        @memset(storage[0 .. 100 - nonzero], 0);
        const sparse: Const = .{ .limbs = storage[0..100], .positive = true };
        const dense: Const = .{ .limbs = storage[100..], .positive = false };
        var expected = try mul(tgpa, sparse, dense);
        defer expected.deinit();
        for ([_][2]Const{ .{ sparse, dense }, .{ dense, sparse } }) |factors| {
            var limited: Limited = .{ .limit = std.math.maxInt(usize) };
            var product = try mulForPow(limited.allocator(), factors[0], factors[1]);
            defer product.deinit();
            try expectNormalized(product);
            try testing.expect(product.toConst().eql(expected.toConst()));
            // 学校式は、結果のほかに何も確保しない。
            try testing.expectEqual(nonzero <= 25, limited.grants == 1);
        }
    }
}

fn refToString(buf: []u8, v: i128, radix: u8) []const u8 {
    var i: usize = buf.len;
    var rest: u128 = @abs(v);
    if (rest == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (rest != 0) {
        i -= 1;
        buf[i] = std.fmt.digitToChar(@intCast(rest % radix), .lower);
        rest /= radix;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..];
}

test "toString and parseDigits round-trip i64 values in radix 2, 8, 10 and 16" {
    for ([_]u8{ 2, 8, 10, 16 }) |radix| {
        var prng: std.Random.DefaultPrng = .init(@as(u64, 0x4c4c_0002) + radix);
        const rand = prng.random();
        var samples: [edge_values.len + 500]i64 = undefined;
        @memcpy(samples[0..edge_values.len], &edge_values);
        for (samples[edge_values.len..]) |*s| s.* = rand.int(i64) >> rand.intRangeAtMost(u6, 0, 62);

        for (samples) |v| {
            var m = try fromInt(v);
            defer m.deinit();
            const s = try toString(tgpa, m.toConst(), radix);
            defer tgpa.free(s);
            var buf: [130]u8 = undefined;
            try testing.expectEqualStrings(refToString(&buf, v, radix), s);

            const digits = if (v < 0) s[1..] else s;
            var back = try parseDigits(tgpa, digits, radix);
            defer back.deinit();
            if (v < 0) back.negate();
            try expectValue(v, back);
        }
    }
}

test "parseDigits accepts upper case, leading zeros and the empty-looking zero" {
    var a = try parseDigits(tgpa, "FfA0", 16);
    defer a.deinit();
    try expectValue(0xffa0, a);

    var b = try parseDigits(tgpa, "000", 10);
    defer b.deinit();
    try expectValue(0, b);

    var c = try parseDigits(tgpa, "0001011", 2);
    defer c.deinit();
    try expectValue(11, c);
}

fn roundTripLong(rand: std.Random, digit_count: usize, radix: u8) !void {
    const text = try tgpa.alloc(u8, digit_count);
    defer tgpa.free(text);
    for (text, 0..) |*ch, i| {
        const lo: u8 = if (i == 0) 1 else 0;
        ch.* = std.fmt.digitToChar(rand.intRangeAtMost(u8, lo, radix - 1), .lower);
    }
    var m = try parseDigits(tgpa, text, radix);
    defer m.deinit();
    try expectNormalized(m);
    try testing.expect(m.len() <= limbsForDigits(digit_count, radix));
    const s = try toString(tgpa, m.toConst(), radix);
    defer tgpa.free(s);
    try testing.expectEqualStrings(text, s);
}

test "long digit strings round-trip in radix 2, 8, 10 and 16" {
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0003);
    const rand = prng.random();
    // 8 と 32 は、桁が限界値の境目を跨ぐ(toStringPowerOfTwo の Why を参照)。
    for ([_]u8{ 2, 4, 8, 10, 16, 32, 36 }) |radix| {
        for ([_]usize{ 1, 2, 18, 19, 20, 21, 22, 23, 63, 64, 65, 200 }) |n| try roundTripLong(rand, n, radix);
    }
}

test "limbsForDigits is an upper bound and is not wasteful" {
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0004);
    const rand = prng.random();
    for ([_]u8{ 2, 8, 10, 16 }) |radix| {
        for ([_]usize{ 1, 10, 64, 1000 }) |n| {
            // 最大の値(全桁が最大の数字)で、見積りが足りるかを見る。
            const text = try tgpa.alloc(u8, n);
            defer tgpa.free(text);
            @memset(text, std.fmt.digitToChar(radix - 1, .lower));
            var m = try parseDigits(tgpa, text, radix);
            defer m.deinit();
            const bound = limbsForDigits(n, radix);
            try testing.expect(m.len() <= bound);
            // 余りは数限界値以内。大きな n では、真の値の 2% 未満の余裕に収まる。
            if (n >= 1000) try testing.expect(bound <= m.len() + m.len() / 50 + 1);
        }
    }
    _ = rand;
    try testing.expectEqual(@as(usize, 1), limbsForDigits(0, 10));
    // 桁数が極端に大きくても、あふれずに大きな値を返す。
    try testing.expect(limbsForDigits(std.math.maxInt(usize), 10) > std.math.maxInt(usize) / 128);
}

test "limbsForDigits covers the largest value of every radix and length" {
    for (2..37) |r| {
        const radix: u8 = @intCast(r);
        const text = try tgpa.alloc(u8, 400);
        defer tgpa.free(text);
        @memset(text, std.fmt.digitToChar(radix - 1, .lower));
        for (1..401) |n| {
            var m = try parseDigits(tgpa, text[0..n], radix);
            defer m.deinit();
            try testing.expect(m.len() <= limbsForDigits(n, radix));
        }
    }
}

test "add and sub carry across more than the minimum allocation" {
    // 2^320 - 1 は5限界値で、1を足すと6限界値になる(Managed の最小の確保は4限界値)。
    var f_digits: [80]u8 = undefined;
    @memset(&f_digits, 'f');
    var max = try parseDigits(tgpa, &f_digits, 16);
    defer max.deinit();
    var one = try fromInt(1);
    defer one.deinit();
    var pow2 = try fromInt(1);
    defer pow2.deinit();
    try pow2.shiftLeft(&pow2, 320);

    var s = try add(tgpa, max.toConst(), one.toConst());
    defer s.deinit();
    try expectNormalized(s);
    try testing.expect(s.toConst().eql(pow2.toConst()));

    var s2 = try add(tgpa, one.toConst(), max.toConst());
    defer s2.deinit();
    try testing.expect(s2.toConst().eql(pow2.toConst()));

    // 1 - (-(2^320 - 1)) = 2^320、-(2^320 - 1) - 1 = -2^320
    var neg_max = try max.clone();
    defer neg_max.deinit();
    neg_max.negate();
    var d = try sub(tgpa, one.toConst(), neg_max.toConst());
    defer d.deinit();
    try testing.expect(d.toConst().eql(pow2.toConst()));

    var d2 = try sub(tgpa, neg_max.toConst(), one.toConst());
    defer d2.deinit();
    try expectNormalized(d2);
    try testing.expect(d2.toConst().eql(pow2.toConst().negate()));
}

test "limbsForPow is an upper bound and reports what pow cannot compute" {
    var base = try fromInt(@as(i128, -3));
    defer base.deinit();
    for ([_]u64{ 0, 1, 2, 63, 64, 65, 100, 1000 }) |e| {
        var p = try pow(tgpa, base.toConst(), e);
        defer p.deinit();
        const bound = limbsForPow(base.toConst(), e).?;
        try testing.expect(p.len() <= bound);
        // 底のビット数で見積もるので、3 のようにビット数が log2 より大きい底では緩い。
        try testing.expect(bound <= p.len() + p.len() / 3 + 2);
    }

    var wide = try parseDigits(tgpa, "340282366920938463463374607431768211456", 10);
    defer wide.deinit();
    // 2^128 の 2^40 乗は、指数が u32 に収まらないので、pow は計算できない。
    try testing.expectEqual(@as(?usize, null), limbsForPow(wide.toConst(), 1 << 40));
    // 指数が u32 に収まれば、ビット数 × 指数から求める。usize が32ビットなら、あふれて null。
    const max_exp = std.math.maxInt(u32);
    const expected: ?usize = if (@sizeOf(usize) == 8) 129 * max_exp / limb_bits + 1 else null;
    try testing.expectEqual(expected, limbsForPow(wide.toConst(), max_exp));

    // 32ビットの `usize` では、ビット数 × 指数が収まっても、限界値の数への切り上げであふれる
    // ことがある。2 のビット数は2なので、積は `2^32 - 32` と `2^32 - 30` である。
    const two: Const = .{ .limbs = &.{2}, .positive = true };
    try testing.expect(limbsForPow(two, (1 << 31) - 16) != null);
    try testing.expectEqual(@sizeOf(usize) == 8, limbsForPow(two, (1 << 31) - 15) != null);

    var one = try fromInt(1);
    defer one.deinit();
    try testing.expectEqual(@as(?usize, 1), limbsForPow(one.toConst(), std.math.maxInt(u64)));
    var zero = try fromInt(0);
    defer zero.deinit();
    try testing.expectEqual(@as(?usize, 1), limbsForPow(zero.toConst(), std.math.maxInt(u64)));
}

test "allocation failure in every operation leaves nothing behind" {
    try testing.checkAllAllocationFailures(tgpa, allocationProbe, .{});
}

fn allocationProbe(alloc: Allocator) !void {
    var a = try parseDigits(alloc, "123456789012345678901234567890123", 10);
    defer a.deinit();
    var b = try parseDigits(alloc, "-0"[1..], 10);
    defer b.deinit();
    var seven = try Managed.initSet(alloc, 7);
    defer seven.deinit();

    var s = try add(alloc, a.toConst(), seven.toConst());
    defer s.deinit();
    var d = try sub(alloc, a.toConst(), seven.toConst());
    defer d.deinit();
    var p = try mul(alloc, a.toConst(), a.toConst());
    defer p.deinit();
    var f = try divide(alloc, p.toConst(), seven.toConst(), .floor);
    defer f.q.deinit();
    defer f.r.deinit();
    var t = try divide(alloc, p.toConst(), seven.toConst(), .truncate);
    defer t.q.deinit();
    defer t.r.deinit();
    var g = try gcd(alloc, p.toConst(), a.toConst());
    defer g.deinit();
    var w = try pow(alloc, a.toConst(), 5);
    defer w.deinit();
    const text = try toString(alloc, w.toConst(), 10);
    defer alloc.free(text);
}

/// n! を計算し、n! / (n - 1)! が n に、gcd(n!, (n - 1)!) が (n - 1)! になることを確かめる。
fn factorialChecks(n: u64) !void {
    var fact = try fromInt(1);
    defer fact.deinit();
    var prev = try fromInt(1);
    defer prev.deinit();
    var k: u64 = 2;
    while (k <= n) : (k += 1) {
        var m = try fromInt(k);
        defer m.deinit();
        const next = try mul(tgpa, fact.toConst(), m.toConst());
        prev.deinit();
        prev = fact;
        fact = next;
    }
    var nn = try fromInt(n);
    defer nn.deinit();
    var d = try divide(tgpa, fact.toConst(), prev.toConst(), .truncate);
    defer d.q.deinit();
    defer d.r.deinit();
    try testing.expect(d.q.toConst().eql(nn.toConst()));
    try testing.expect(d.r.toConst().eqlZero());

    var g = try gcd(tgpa, fact.toConst(), prev.toConst());
    defer g.deinit();
    try testing.expect(g.toConst().eql(prev.toConst()));

    const s = try toString(tgpa, fact.toConst(), 10);
    defer tgpa.free(s);
    var back = try parseDigits(tgpa, s, 10);
    defer back.deinit();
    try testing.expect(back.toConst().eql(fact.toConst()));
}

/// 3^e の10進の桁数は floor(e * log10(3)) + 1 で、toString と parseDigits が往復する。
fn powerOfThreeChecks(e: u32, expected_digits: usize) !void {
    var three = try fromInt(3);
    defer three.deinit();
    var p = try pow(tgpa, three.toConst(), e);
    defer p.deinit();
    try testing.expect(p.len() <= limbsForPow(three.toConst(), e).?);
    const s = try toString(tgpa, p.toConst(), 10);
    defer tgpa.free(s);
    try testing.expectEqual(expected_digits, s.len);
    var back = try parseDigits(tgpa, s, 10);
    defer back.deinit();
    try testing.expect(back.toConst().eql(p.toConst()));
}

test "factorial and power of three at a small scale" {
    try factorialChecks(60);
    // 3^1000 は478桁(1000 * log10(3) = 477.12...)。
    try powerOfThreeChecks(1000, 478);
}

test "factorial and power of three at a large scale" {
    try tier.slow();
    try factorialChecks(3000);
    // 3^100000 は47713桁(100000 * log10(3) = 47712.12...)。
    try powerOfThreeChecks(100_000, 47713);
}

/// An allocator that refuses to hold more than `limit` bytes, and counts what it granted.
const Limited = struct {
    limit: usize,
    held: usize = 0,
    peak: usize = 0,
    /// The size of the first allocation: what `ensureRoom` asked for.
    first: usize = 0,
    grants: usize = 0,
    refusals: usize = 0,

    fn allocator(self: *Limited) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Limited = @ptrCast(@alignCast(ptr));
        if (self.held + len > self.limit) {
            self.refusals += 1;
            return null;
        }
        self.held += len;
        self.peak = @max(self.peak, self.held);
        if (self.grants == 0) self.first = len;
        self.grants += 1;
        return tgpa.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Limited = @ptrCast(@alignCast(ptr));
        tgpa.rawFree(memory, alignment, ret_addr);
        self.held -= memory.len;
    }
};

/// A value of exactly `len` limbs, made from hexadecimal digits.
fn randomHexValue(rand: std.Random, len: usize) !Managed {
    const text = try tgpa.alloc(u8, len * limb_bits / 4);
    defer tgpa.free(text);
    for (text, 0..) |*ch, i| ch.* = std.fmt.digitToChar(rand.intRangeAtMost(u8, @intFromBool(i == 0), 15), .lower);
    return parseShort(tgpa, text, 16);
}

/// `toString` が std の書き出しと同じ列を書き、`parseDigits` がそれを読み戻す。
fn expectWritesAndReads(a: Const, radix: u8) !void {
    const expected = try a.toStringAlloc(tgpa, radix, .lower);
    defer tgpa.free(expected);
    const text = try toString(tgpa, a, radix);
    defer tgpa.free(text);
    try testing.expectEqualStrings(expected, text);
    var back = try parseDigits(tgpa, text[@intFromBool(!a.positive)..], radix);
    defer back.deinit();
    try expectNormalized(back);
    try testing.expect(back.toConst().eqlAbs(a));
}

test "toString and parseDigits agree with the standard library on both sides of the splits, in every radix" {
    var prng: std.Random.DefaultPrng = .init(0x14a_0001);
    const rand = prng.random();
    for (3..37) |r| {
        const radix: u8 = @intCast(r);
        if (std.math.isPowerOfTwo(radix)) continue;
        for ([_]usize{ write_split_limbs - 1, write_split_limbs, write_split_limbs + 1, 150 }) |len| {
            var v = try randomHexValue(rand, len);
            defer v.deinit();
            try expectWritesAndReads(v.toConst(), radix);
            v.negate();
            try expectWritesAndReads(v.toConst(), radix);
        }
    }
}

test "parseDigits agrees with the unsplit reading around every change in the number of levels" {
    var prng: std.Random.DefaultPrng = .init(0x14a_0002);
    const rand = prng.random();
    var text: [4 * parse_split_digits + 3]u8 = undefined;
    for ([_]u8{ 2, 3, 8, 10, 16, 36 }) |radix| {
        for (&text) |*ch| ch.* = std.fmt.digitToChar(rand.uintLessThan(u8, radix), .lower);
        // 先頭が0の列も、短い列と同じ値になる。
        text[0] = '0';
        for ([_]usize{ 1, 2, 4 }) |n| {
            for (n * parse_split_digits - 2..n * parse_split_digits + 3) |len| {
                var expected = try parseShort(tgpa, text[0..len], radix);
                defer expected.deinit();
                var v = try parseDigits(tgpa, text[0..len], radix);
                defer v.deinit();
                try expectNormalized(v);
                try testing.expect(v.toConst().eql(expected.toConst()));
            }
        }
    }
    @memset(&text, '0');
    var zero = try parseDigits(tgpa, &text, 10);
    defer zero.deinit();
    try expectValue(0, zero);
}

test "leading leaves may be short or empty" {
    // 葉の数が葉の桁数より多いと、先頭の葉が空になる。実際の葉の桁数では数万桁から起きるので、
    // 小さい葉で見る。
    const text = "98070605040302010098765432100000000000000123";
    for ([_]usize{ 1, 2, 3, 5, 9 }) |leaf_digits| {
        for (1..text.len + 1) |len| {
            const split: Split = .{ .leaf_digits = leaf_digits, .levels = 6 };
            if (len > leaf_digits << 6) continue;
            var expected = try parseShort(tgpa, text[0..len], 10);
            defer expected.deinit();
            var powers: Powers = try .init(tgpa, 10, split);
            defer powers.deinit();
            var v = try parseSplit(tgpa, text[0..len], 10, leaf_digits, powers.items[0..powers.len]);
            defer v.deinit();
            try testing.expect(v.toConst().eql(expected.toConst()));
            const written = try toStringSplit(tgpa, v.toConst(), 10, split);
            defer tgpa.free(written);
            try testing.expectEqualStrings(text[0..len], written);
        }
    }
}

test "long values are split, and long divisors get reciprocals" {
    // 結果は分けなくても同じなので、分けたことは確保の回数で見る。
    const text: [parse_split_digits + 1]u8 = @splat('7');
    for ([_]usize{ parse_split_digits, parse_split_digits + 1 }) |len| {
        var limited: Limited = .{ .limit = std.math.maxInt(usize) };
        var v = try parseDigits(limited.allocator(), text[0..len], 10);
        defer v.deinit();
        try testing.expectEqual(len > parse_split_digits, limited.grants > 1);
    }
    // 葉の桁数は、どの段でも上限を超えない。
    for ([_]usize{ 1, 400, 401, 800, 801, 51201, 1_000_000 }) |digits| {
        const split: Split = .init(digits, write_leaf_digits);
        try testing.expect(split.leaf_digits <= write_leaf_digits);
        try testing.expect(split.leaf_digits << @intCast(split.levels) >= digits);
        try testing.expect(split.levels == 0 or split.leaf_digits > write_leaf_digits / 2);
    }
    // 一番上の段の除数だけが、切り替えの長さをわずかに超える。
    const split: Split = .init(2 * reciprocal_limbs * limb_bits * 31 / 100, write_leaf_digits);
    var powers: Powers = try .init(tgpa, 10, split);
    defer powers.deinit();
    var reciprocals: Reciprocals = try .init(tgpa, &powers);
    defer reciprocals.deinit();
    try testing.expect(powers.items[powers.len - 1].len() >= reciprocal_limbs);
    for (powers.items[0..powers.len], 0..) |p, k| {
        try testing.expectEqual(p.len() >= reciprocal_limbs, reciprocals.items[k] != null);
    }
}

test "allocation failure at any point of the split conversions leaves nothing behind" {
    try testing.checkAllAllocationFailures(tgpa, splitAllocationProbe, .{});
}

/// 試し取りのあとで断られても、累乗、逆数、区画を残さない。Karatsuba 法に届かない長さで見る
/// (std は、一時領域の確保の失敗をエラーにしない)。
fn splitAllocationProbe(alloc: Allocator) !void {
    const text: [200]u8 = @splat('8');
    const split: Split = .{ .leaf_digits = 25, .levels = 3 };
    var v = v: {
        var powers: Powers = try .init(alloc, 10, split);
        defer powers.deinit();
        break :v try parseSplit(alloc, &text, 10, split.leaf_digits, powers.items[0..powers.len]);
    };
    defer v.deinit();
    alloc.free(try toStringSplit(alloc, v.toConst(), 10, split));

    var square = try mul(alloc, v.toConst(), v.toConst());
    defer square.deinit();
    var half = try reciprocal(alloc, v.toConst());
    defer half.deinit();
    var inverse = try reciprocalOfSquare(alloc, half.toConst(), v.len(), square.toConst());
    defer inverse.deinit();
    const slot = try alloc.alloc(Limb, 2 * v.len());
    defer alloc.free(slot);
    store(slot, square.toConst());
    try divideSlot(alloc, slot, v.toConst(), half.toConst());
    try testing.expect(trimmed(slot[v.len()..]).eql(v.toConst()));
}

test "negateLimbs carries through zero limbs" {
    var limbs = [_]Limb{ 0, 0, 5, 0 };
    negateLimbs(&limbs);
    const top = std.math.maxInt(Limb);
    try testing.expectEqualSlices(Limb, &.{ 0, 0, top - 4, top }, &limbs);
}

test "runs of zeros and of the largest digit are written whole" {
    // 10^k の前後と、間に長い0の並びがある値。葉と、上下の値が、0や最大になる。
    for ([_]usize{ 1300, 1599, 1600, 1601, 3199, 3200, 3201, 3333 }) |zeros| {
        const text = try tgpa.alloc(u8, zeros + 1);
        defer tgpa.free(text);
        for ([_][3]u8{ .{ '1', '0', '0' }, .{ '1', '0', '1' }, .{ '7', '0', '9' }, .{ '9', '9', '9' }, .{ '9', '9', '8' } }) |shape| {
            @memset(text, shape[1]);
            text[0] = shape[0];
            text[text.len - 1] = shape[2];
            for ([_]?usize{ null, 1, zeros / 2, zeros - 400 }) |mark| {
                const kept = if (mark) |i| text[i] else 0;
                if (mark) |i| text[i] = '5';
                defer if (mark) |i| {
                    text[i] = kept;
                };
                var v = try parseShort(tgpa, text, 10);
                defer v.deinit();
                const written = try toString(tgpa, v.toConst(), 10);
                defer tgpa.free(written);
                try testing.expectEqualStrings(text, written);
                var back = try parseDigits(tgpa, text, 10);
                defer back.deinit();
                try testing.expect(back.toConst().eql(v.toConst()));
            }
        }
    }
}

/// 逆数の `r` が、正しい値 `B^(2k+1) / p` 以下で、差が2未満である。
fn expectReciprocal(r: Const, p: Const) !void {
    var exact = try reciprocal(tgpa, p);
    defer exact.deinit();
    var short = try sub(tgpa, exact.toConst(), r);
    defer short.deinit();
    try testing.expect(short.isPositive());
    try testing.expect(short.toConst().orderAgainstScalar(2) == .lt);
}

/// `p` の逆数を使う `divideSlot` が、`p^2` より小さい値 `v` を、std の除算と同じ商と余りにする。
fn expectDivides(v: Const, p: Const, inverse: Const, half: usize) !void {
    const slot = try tgpa.alloc(Limb, 2 * half);
    defer tgpa.free(slot);
    store(slot, v);
    try divideSlot(tgpa, slot, p, inverse);
    var d = try divide(tgpa, v, p, .truncate);
    defer d.q.deinit();
    defer d.r.deinit();
    try testing.expect(trimmed(slot[0..half]).eql(d.r.toConst()));
    try testing.expect(trimmed(slot[half..]).eql(d.q.toConst()));
}

fn checkReciprocalDivision(rand: std.Random, p: Const, inverse: Const) !void {
    const k = p.limbs.len;
    const one_limbs = [_]Limb{1};
    const one: Const = .{ .limbs = &one_limbs, .positive = true };
    var square = try mul(tgpa, p, p);
    defer square.deinit();
    var most = try sub(tgpa, square.toConst(), one);
    defer most.deinit();
    var below = try sub(tgpa, p, one);
    defer below.deinit();
    for ([_]Const{ most.toConst(), p, below.toConst(), one }) |v| {
        try expectDivides(v, p, inverse, k);
        try expectDivides(v, p, inverse, k + 1);
    }
    for (0..6) |i| {
        // 商 * p と、その前後。商は、乱数か、上の桁が大きい値か、短い値にする。
        var q = try randomHexValue(rand, if (i % 3 == 2) 1 + k / 2 else k);
        defer q.deinit();
        if (i % 3 == 1) @memset(q.limbs[k / 2 .. q.len()], std.math.maxInt(Limb));
        var reduced = try divide(tgpa, q.toConst(), p, .truncate);
        defer reduced.q.deinit();
        defer reduced.r.deinit();
        var product = try mul(tgpa, reduced.r.toConst(), p);
        defer product.deinit();
        try expectDivides(product.toConst(), p, inverse, k);
        var more = try add(tgpa, product.toConst(), below.toConst());
        defer more.deinit();
        try expectDivides(more.toConst(), p, inverse, k);
        if (product.toConst().eqlZero()) continue;
        var less = try sub(tgpa, product.toConst(), one);
        defer less.deinit();
        try expectDivides(less.toConst(), p, inverse, k);
    }
}

test "reciprocals made by squaring stay within two of the true ones, and divide exactly" {
    var prng: std.Random.DefaultPrng = .init(0x14a_0003);
    const rand = prng.random();
    // 限界値の上の端と下の端では、2乗の限界値数が 2k と 2k - 1 に分かれる。
    for ([_]usize{ 4, 5, 7, 12 }) |k| {
        for ([_]Limb{ 1, 2, 0xffff, 1 << (limb_bits - 1), std.math.maxInt(Limb), 0 }) |high| {
            for ([_]?Limb{ 0, std.math.maxInt(Limb), null }) |fill| {
                var p = try randomHexValue(rand, k);
                defer p.deinit();
                if (fill) |f| @memset(p.limbs[0..k], f);
                if (high != 0) p.limbs[k - 1] = high;
                if (p.limbs[k - 1] == 0) continue;
                p.limbs[0] |= 1;
                var inverse = try reciprocal(tgpa, p.toConst());
                defer inverse.deinit();
                try checkReciprocalDivision(rand, p.toConst(), inverse.toConst());
                // 段を重ねても、誤差は増えない。
                for (0..3) |_| {
                    var square = try mul(tgpa, p.toConst(), p.toConst());
                    defer square.deinit();
                    const next = try reciprocalOfSquare(tgpa, inverse.toConst(), p.len(), square.toConst());
                    inverse.deinit();
                    inverse = next;
                    p.swap(&square);
                    try expectReciprocal(inverse.toConst(), p.toConst());
                }
                try checkReciprocalDivision(rand, p.toConst(), inverse.toConst());
            }
        }
    }
}

test "a quotient estimated two too small is corrected" {
    // p = B^k - B^(k/2) + 1、v = p^2 - p では、見積りの商が2つ足りない。
    for ([_]usize{ 4, 6, 8 }) |k| {
        var limbs: [8]Limb = @splat(0);
        limbs[0] = 1;
        @memset(limbs[k / 2 .. k], std.math.maxInt(Limb));
        const p: Const = .{ .limbs = limbs[0..k], .positive = true };
        var inverse = try reciprocal(tgpa, p);
        defer inverse.deinit();
        var square = try mul(tgpa, p, p);
        defer square.deinit();
        var v = try sub(tgpa, square.toConst(), p);
        defer v.deinit();
        try expectDivides(v.toConst(), p, inverse.toConst(), k);
    }
}

/// 逆数を使う長さの値で、書き出しと読み取りを確かめる。
fn reciprocalLengthChecks(len: usize) !void {
    var prng: std.Random.DefaultPrng = .init(0x14a_0004);
    var v = try randomHexValue(prng.random(), len);
    defer v.deinit();
    try expectWritesAndReads(v.toConst(), 10);
    // 上の段の余りが0に近い値にもする。
    @memset(v.limbs[len / 8 .. len / 2], 0);
    v.negate();
    try expectWritesAndReads(v.toConst(), 10);
}

test "a value long enough for reciprocals round-trips" {
    try reciprocalLengthChecks(2 * reciprocal_limbs + 60);
}

test "a value of a million digits round-trips" {
    try tier.slow();
    // 100万桁は、64ビットの限界値で51906個である。std の書き出しは数十秒かかるので比べない。
    var prng: std.Random.DefaultPrng = .init(0x14a_0005);
    var v = try randomHexValue(prng.random(), 52000 * 64 / limb_bits);
    defer v.deinit();
    const text = try toString(tgpa, v.toConst(), 10);
    defer tgpa.free(text);
    try testing.expect(text.len > 1_000_000);
    var back = try parseDigits(tgpa, text, 10);
    defer back.deinit();
    try testing.expect(back.toConst().eql(v.toConst()));
    // 分けない読み方(桁数の2乗)でも、同じ値になる。
    var slow_back = try parseShort(tgpa, text, 10);
    defer slow_back.deinit();
    try testing.expect(slow_back.toConst().eql(v.toConst()));
}

test "several levels of reciprocals agree with the standard library" {
    try tier.slow();
    try reciprocalLengthChecks(9000);
}

/// 上限を変えながら、書き出しと読み取りが、最初の確保で断られるか、最後まで通るかの
/// どちらかであることを確かめる。通る最小の上限は、計算を始めてからのピークを下回らない。
fn refusalChecks(len: usize) !void {
    var prng: std.Random.DefaultPrng = .init(0x14a_0006);
    var v = try randomHexValue(prng.random(), len);
    defer v.deinit();
    const text = try v.toConst().toStringAlloc(tgpa, 10, .lower);
    defer tgpa.free(text);
    const bytes = len * @sizeOf(Limb);
    var written = false;
    var read = false;
    var limit: usize = 0;
    while (limit <= 7 * bytes + 2048) : (limit += bytes / 16 + 1) {
        var limited: Limited = .{ .limit = limit };
        if (toString(limited.allocator(), v.toConst(), 10)) |s| {
            defer limited.allocator().free(s);
            try testing.expectEqualStrings(text, s);
            try testing.expectEqual(0, limited.refusals);
            written = true;
        } else |_| {
            try testing.expect(!written);
            try testing.expectEqual(0, limited.grants);
        }
        try testing.expectEqual(0, limited.held);

        limited = .{ .limit = limit };
        if (parseDigits(limited.allocator(), text, 10)) |parsed| {
            var m = parsed;
            defer m.deinit();
            try testing.expect(m.toConst().eql(v.toConst()));
            try testing.expectEqual(0, limited.refusals);
            read = true;
        } else |_| {
            try testing.expect(!read);
            try testing.expectEqual(0, limited.grants);
        }
        try testing.expectEqual(0, limited.held);
    }
    try testing.expect(written and read);
}

test "a refusal of the work area comes before the calculation starts" {
    for ([_]usize{ write_split_limbs + 1, 97, 130, 260 }) |len| try refusalChecks(len);
}

/// 試し取りの大きさが、そのあとのピークに足りる。基数3は、葉の桁数に対して文字列が大きく、
/// 書く間のピークが割る間のピークを超える。
fn roomChecks(lengths: []const usize) !void {
    var prng: std.Random.DefaultPrng = .init(0x14a_0009);
    for (lengths) |len| {
        for ([_]u8{ 3, 7, 10, 36 }) |radix| {
            var v = try randomHexValue(prng.random(), len);
            defer v.deinit();
            v.limbs[len - 1] = std.math.maxInt(Limb);
            var limited: Limited = .{ .limit = std.math.maxInt(usize) };
            const text = try toString(limited.allocator(), v.toConst(), radix);
            defer limited.allocator().free(text);
            try testing.expect(limited.peak <= limited.first);
            limited = .{ .limit = std.math.maxInt(usize), .held = limited.held };
            var back = try parseDigits(limited.allocator(), text, radix);
            defer back.deinit();
            try testing.expect(back.toConst().eql(v.toConst()));
            try testing.expect(limited.peak - text.len <= limited.first);
        }
    }
}

test "the room asked for at the start covers all that follows" {
    try roomChecks(&.{ write_split_limbs + 1, 101, 150, 287 });
}

test "the room asked for at the start covers the work on reciprocals" {
    try tier.slow();
    try roomChecks(&.{ 1008, 1020, 1023, 2296, 4023 });
}

test "reciprocals are chained from level to level, and a refusal leaves none behind" {
    // 逆数を2段作る長さ。
    const split: Split = .{ .leaf_digits = 9700, .levels = 2 };
    var powers: Powers = try .init(tgpa, 10, split);
    defer powers.deinit();
    var made = false;
    var refused_late = false;
    for (0..60) |i| {
        var limited: Limited = .{ .limit = i * 1000 };
        if (Reciprocals.init(limited.allocator(), &powers)) |r| {
            var reciprocals = r;
            defer reciprocals.deinit();
            if (!made) for (reciprocals.items[0..2], powers.items[0..2]) |inverse, p| {
                try expectReciprocal(inverse.?.toConst(), p.toConst());
            };
            made = true;
        } else |_| {
            // 1つめの逆数ができたあとの断りを含む。
            if (limited.grants > 4) refused_late = true;
        }
        try testing.expectEqual(0, limited.held);
    }
    try testing.expect(made and refused_late);
}

/// 先頭の `zeros` 桁が0の綴りを、試し取りの大きさを超えずに読む。
fn leadingZeroRoomChecks(digit_count: usize, zeros: usize) !void {
    var prng: std.Random.DefaultPrng = .init(0x14a_0008);
    const text = try tgpa.alloc(u8, digit_count);
    defer tgpa.free(text);
    for (text, 0..) |*ch, i| ch.* = if (i < zeros) '0' else '0' + prng.random().intRangeAtMost(u8, 1, 9);
    var limited: Limited = .{ .limit = std.math.maxInt(usize) };
    var v = try parseDigits(limited.allocator(), text, 10);
    defer v.deinit();
    try testing.expect(limited.peak <= limited.first);
    var expected = try parseShort(tgpa, text, 10);
    defer expected.deinit();
    try testing.expect(v.toConst().eql(expected.toConst()));
}

test "leading zeros do not make the reading take more room than it asked for" {
    // 上の半分が短い値になると、積が偏り、Karatsuba 法の一時領域が釣り合った積より大きくなる。
    for ([_]usize{ 1, 5000, 11000, 18750, 24999 }) |zeros| try leadingZeroRoomChecks(100_000, zeros);
    const zeros: [3 * parse_split_digits]u8 = @splat('0');
    var v = try parseDigits(tgpa, &zeros, 10);
    defer v.deinit();
    try expectValue(0, v);
}

test "a refusal of the work area of reciprocals comes before the calculation starts" {
    try tier.slow();
    for ([_]usize{ 2 * reciprocal_limbs - 20, 2 * reciprocal_limbs + 20, 1900, 2100, 4100 }) |len| try refusalChecks(len);
}

test "toString needs no more room than the standard library's method did" {
    // 分ける前の版が書けた上限では、分ける版も書ける。std の方法は、文字列(見積りの長さ)と
    // 作業領域を同時に持つ。
    var prng: std.Random.DefaultPrng = .init(0x14a_0007);
    const lengths = [_]usize{ write_split_limbs + 1, 70, 80, 90, 100, 129, 150, 200, 257, 400 };
    for (lengths) |len| {
        var v = try randomHexValue(prng.random(), len);
        defer v.deinit();
        const c = v.toConst();
        const before = c.sizeInBaseUpperBound(10) + std.math.big.int.calcToStringLimbsBufferLen(len, 10) * @sizeOf(Limb);
        var limited: Limited = .{ .limit = before };
        const s = try toString(limited.allocator(), c, 10);
        limited.allocator().free(s);
    }
}
