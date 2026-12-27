//! Elementary functions of the complex numbers, and the parts of a complex number
//! (docs/design/numerics-and-unicode.md の「複素数の初等関数」).
//!
//! 計算は `f64` の対 `std.math.complex.Complex(f64)` で行い、結果は部分が flonum の複素数
//! (`number.makeRectangular` が正規化する)である。例外は、正確な複素数の `sqrt` と
//! `magnitude` で、結果が正確な数になるときは正確な数を返す。実数の引数で結果が実数に
//! ならないときの関数(負の数の `log`、`[-1, 1]` の外の `asin` と `acos`)も、ここが担う。
//!
//! 引数は数である(型の検査は呼び出し側 `src/prim/` が行う)。作業領域は `ops.counted` を
//! 通して、ヒープの上限に計上する。

const std = @import("std");
const value_mod = @import("../value.zig");
const heap_mod = @import("../heap.zig");
const number = @import("number.zig");
const ops = @import("ops.zig");
const elementary = @import("elementary.zig");
const power = @import("power.zig");

const Value = value_mod.Value;
const Heap = heap_mod.Heap;
const cx = std.math.complex;

pub const Error = elementary.Error;

/// A complex number as a pair of `f64`.
pub const C = cx.Complex(f64);

/// The functions `apply` computes.
pub const Fn = enum { sqrt, exp, log, sin, cos, tan, asin, acos, atan };

/// `f(z)` for a number `z`, as a complex number whose parts are flonums, except that the square
/// root of an exact complex number is exact when it has an exact root.
///
/// 実数の `z` は、結果が複素数になるときだけ渡す(負の数の `log`、`[-1, 1]` の外の `asin` と
/// `acos`、負の数の `sqrt` は呼び出し側が実数の経路で扱う)。実数の `asin` と `acos` の定義域の
/// 外は、R7RS 6.2.6 の式 `-i log(iz + sqrt(1 - z^2))` に実数の `sqrt` と `log` を当てた値を返す
/// (`(asin 2)` は `1.5707963267948966-1.3169578969248166i`)。複素数の型の引数(虚部が不正確な
/// 0 を含む)は、`std.math.complex` の値である。
pub fn apply(h: *Heap, f: Fn, z: Value) Error!Value {
    if (f == .sqrt) if (z.asCompnum()) |c| {
        if (try sqrtExact(h, c.real, c.imag)) |root| return root;
        if (c.real.asFlonum() == null) {
            const beyond = try toC(h, z);
            const m = @max(@abs(beyond.re), @abs(beyond.im));
            if (!std.math.isFinite(m) or m < 1e-100) return fromC(h, try sqrtBeyondF64(h, c.real, c.imag));
        }
    };
    const is_real = z.kind() != .compnum;
    const c = try toC(h, z);
    const r: C = switch (f) {
        .sqrt => sqrtC(principalSqrtArgument(c)),
        .exp => cx.exp(c),
        .log => try logOf(h, z),
        .sin => cx.sin(c),
        .cos => cx.cos(c),
        .tan => cx.tan(c),
        .atan => atanC(c),
        .asin => if (is_real and @abs(c.re) > 1.0) asinOutside(c.re) else asinC(c),
        .acos => if (is_real and @abs(c.re) > 1.0) acosOutside(c.re) else acosC(c),
    };
    return fromC(h, r);
}

/// `c` with a negative zero imaginary part turned into a positive zero when the real part is negative.
///
/// R7RS 6.2.6 の `sqrt` は、結果の実部が正であるか、実部が0で虚部が非負であるとしている。負の実軸の
/// 下側(虚部が -0.0)の引数も、上側と同じ `+i` 側の根にする(C99 の共役対称の根は `-i` 側になる)。
/// `asin` と `acos` が使う `sqrtC` は、共役対称に頼る式なので、この変換は `sqrt` の手続きだけに掛ける。
fn principalSqrtArgument(c: C) C {
    if (c.re < 0 and c.im == 0) return C.init(c.re, 0.0);
    return c;
}

/// The principal square root of `c`.
///
/// 大きさが 1e-100 以下の引数は、2 の偶数乗で拡大してから `std.math.complex.sqrt` に渡し、根を戻す
/// (2 の冪の掛け算は正確で、根は指数を半分にする)。`std.math.complex` の根は、非正規化数の
/// 虚部(`0.0+5e-324i`)のように小さい引数で、答えが `f64` に収まるのに無限大か 0 を返す。
/// 大きい引数(`f64` の最大に近い値を含む)は、そのまま正しい値を返すことを、テストで確かめた。
fn sqrtC(c: C) C {
    const m = @max(@abs(c.re), @abs(c.im));
    if (m == 0 or !std.math.isFinite(m) or m > 1e-100) return cx.sqrt(c);
    const half: i32 = @divTrunc(std.math.ilogb(m), 2);
    const r = cx.sqrt(C.init(scale2(c.re, -2 * half), scale2(c.im, -2 * half)));
    return .init(scale2(r.re, half), scale2(r.im, half));
}

/// `x * 2^k`.
///
/// Why: `std.math.ldexp`(Zig 0.17.0)は、0 を渡すと 0 でない値を返す(`ldexp(0.0, 664)` が
/// 9.45e-125 になった)。2 の冪の掛け算で求める。
fn scale2(x: f64, k: i32) f64 {
    if (x == 0 or !std.math.isFinite(x)) return x;
    var r = x;
    var n = k;
    while (n > 1000) : (n -= 1000) r *= 0x1p1000;
    while (n < -1000) : (n += 1000) r *= 0x1p-1000;
    return r * @as(f64, @bitCast(@as(u64, @intCast(n + 1023)) << 52));
}

/// The square root of the exact complex number `re + im i` whose parts do not fit an `f64`
/// (`(sqrt (make-rectangular (expt 10 400) (expt 10 400)))`), as `f64`.
///
/// 部分を正確な `2^(2k)` で割って `f64` に収まる大きさにし、根を `2^k` 倍する。
fn sqrtBeyondF64(h: *Heap, re: Value, im: Value) Error!C {
    const l = @max(try lnAbs(h, re), try lnAbs(h, im));
    const e: i64 = @intFromFloat(@floor(l / std.math.ln2));
    const half = @divTrunc(e, 2);
    const factor = try power.expt(h, .fromFixnum(2), .fromFixnum(2 * half));
    const scaled: C = .init(
        try elementary.toF64(h, try ops.apply(h, .div, re, factor)),
        try elementary.toF64(h, try ops.apply(h, .div, im, factor)),
    );
    const r = sqrtC(scaled);
    const k: i32 = @intCast(half);
    var root: C = .init(scale2(r.re, k), scale2(r.im, k));
    // 縮めた虚部が `f64` で 0 か非正規化数になる(実部に比べて極端に小さい)ときは、根の小さい方の
    // 部分を、正確な値 `im / 2^half` を、大きい方の部分(縮めた根)の2倍で割って求める
    // (`(sqrt (make-rectangular (expt 10 400) 1))` の虚部は約 5.0e-201)。
    if (@abs(scaled.im) < 1e-300) {
        const small = try elementary.toF64(h, try ops.apply(h, .div, im, try power.expt(h, .fromFixnum(2), .fromFixnum(half))));
        if (scaled.re > 0) root.im = small / (2.0 * r.re) else root.re = @abs(small) / (2.0 * @abs(r.im));
    }
    return root;
}

/// `log |v|` of the exact real number `v`; `-inf` for 0.
fn lnAbs(h: *Heap, v: Value) Error!f64 {
    if (isZero(v)) return -std.math.inf(f64);
    return elementary.ln(h, try ops.absNumber(h, v));
}

/// The arctangent of `c`: `0.5 atan2(2x, 1 - x^2 - y^2) + 0.25 i log((x^2 + (y+1)^2) / (x^2 + (y-1)^2))`.
///
/// `std.math.complex.atan` は、実部が小さいか虚部が大きいとき、虚部の絶対値が 1 を超える入力で実部の
/// 符号を取り違えたり、虚部が NaN になったりする(`(atan 0.0+2.0i)`)。ここでは、分母の `1 - y^2`
/// を `(1 - y)(1 + y)` で桁落ちなく求め、大きさが 1e8 以上の引数は 1/s で縮めて桁あふれを避ける。
/// 虚部は、`±i` の近くでは2つの距離の対数の差、それ以外は `log1p` で求める。
fn atanC(c: C) C {
    const x = c.re;
    const y = c.im;
    const s = @max(1.0, @max(@abs(x), @abs(y)));
    const u = x / s;
    const v = y / s;
    const re = if (s < 1e8)
        0.5 * std.math.atan2(2.0 * x, (1.0 - y) * (1.0 + y) - x * x)
    else
        0.5 * std.math.atan2(2.0 * u / s, 1.0 / (s * s) - u * u - v * v);
    const near = std.math.hypot(x, y + 1.0);
    const far = std.math.hypot(x, y - 1.0);
    const im = if (near < 0.5 or far < 0.5)
        0.5 * (@log(near) - @log(far))
    else blk: {
        const w = (y - 1.0) / s;
        break :blk 0.25 * std.math.log1p(4.0 * v / (s * (u * u + w * w)));
    };
    return .init(re, im);
}

/// The arcsine of `c`: `atan2(x, Re(s1 s2)) + i asinh(Im(conj(s1) s2))`, with `s1 = sqrt(1 - c)` and
/// `s2 = sqrt(1 + c)` (Kahan の式)。
///
/// `std.math.complex.asin` は、小さい引数で虚部を失い(`(asin 1e-20+1e-20i)`)、大きい引数で
/// 有限の答えがあるのに無限大を返す。Kahan の式は、`iz + sqrt(1 - z^2)` の桁落ちが無く、
/// 平面の全体で `cmath` の値と一致した。実軸の外側(`x > 1`)で虚部が `+0.0` の引数は、実数の
/// `asin` と同じ側(虚部が負)に切れる。
fn asinC(c: C) C {
    const s1 = sqrtC(C.init(1.0 - c.re, -c.im));
    const s2 = sqrtC(C.init(1.0 + c.re, c.im));
    return .init(std.math.atan2(c.re, s1.mul(s2).re), std.math.asinh(C.init(s1.re, -s1.im).mul(s2).im));
}

/// The arccosine of `c`: `2 atan2(Re s1, Re s2) + i asinh(Im(conj(s2) s1))`.
fn acosC(c: C) C {
    const s1 = sqrtC(C.init(1.0 - c.re, -c.im));
    const s2 = sqrtC(C.init(1.0 + c.re, c.im));
    return .init(2.0 * std.math.atan2(s1.re, s2.re), std.math.asinh(C.init(s2.re, -s2.im).mul(s1).im));
}

/// `asin x` for a real `x` with `|x| > 1`: `±pi/2 - i sgn(x) acosh |x|`.
fn asinOutside(x: f64) C {
    return .init(std.math.copysign(@as(f64, std.math.pi / 2.0), x), -std.math.copysign(std.math.acosh(@abs(x)), x));
}

/// `acos x` for a real `x` with `|x| > 1`: `pi/2 - asin x`.
fn acosOutside(x: f64) C {
    return .init(if (x > 0) 0.0 else std.math.pi, std.math.copysign(std.math.acosh(@abs(x)), x));
}

/// The natural logarithm of the number `z`, as a pair of `f64`.
///
/// 負の実数は `log |x| + pi i`、`-0.0` も同じ(R7RS 6.2.6 は `(log -0.0)` を `-inf.0+πi` とする)。
/// 正の実数と正確な 0 は、虚部が `0.0` である(`log 0` は `-inf.0`)。複素数は、`log |z|` と
/// 角を成分にする。
///
/// 正確な複素数で、部分が `f64` に収まらない(無限大になる)か、0 でない部分が `f64` の
/// 最小の正規化数に満たない(0 に潰れるか、非正規化数で精度を失う)ときは、`log |z|` を `0.5 * ln(re^2 + im^2)` で求める。2乗の和は正確な数で、
/// `elementary.ln` は `f64` に収まらない正確な数の対数を整数の演算で扱う。それ以外は `logAbs` の
/// ままなので、範囲内の値は変わらない。
pub fn logOf(h: *Heap, z: Value) Error!C {
    if (z.asCompnum()) |c| {
        const re = try elementary.toF64(h, c.real);
        const im = try elementary.toF64(h, c.imag);
        const angle_of = try elementary.atan2(h, c.imag, c.real);
        if (c.real.asFlonum() == null and (!fitsF64(c.real, re) or !fitsF64(c.imag, im))) {
            return .init(0.5 * try elementary.ln(h, try sumOfSquares(h, c.real, c.imag)), angle_of);
        }
        return .init(logAbs(re, im), angle_of);
    }
    const negative = if (z.asFlonum()) |x|
        std.math.signbit(x) and !std.math.isNan(x)
    else
        (try ops.compare(h, z, .fromFixnum(0))).? == .lt;
    const imag: f64 = if (negative) std.math.pi else 0.0;
    if (z.asFlonum()) |x| return .init(@log(@abs(x)), imag);
    if (z.asFixnum()) |n| if (n == 0) return .init(-std.math.inf(f64), imag);
    return .init(try elementary.ln(h, if (negative) try ops.negate(h, z) else z), imag);
}

/// Whether the exact number `v`, which `as_f64` is the `f64` of, is held by an `f64` without
/// overflowing or losing precision: not infinite, and not a nonzero number below the smallest
/// normal `f64` (a subnormal number has fewer digits, and 0 has none).
///
/// Why: 非正規化数は仮数部の桁が減るので、`10^-320` の `f64` は元の値から約 1e-5 の相対誤差を持ち、
/// `log` の実部が同じだけずれる。境界を最小の正規化数にして、そこから下は正確な数の経路にする。
fn fitsF64(v: Value, as_f64: f64) bool {
    if (!std.math.isFinite(as_f64)) return false;
    return @abs(as_f64) >= std.math.floatMin(f64) or v.asFixnum() == 0;
}

/// `log |re + im i|`, without overflowing in the sum of the squares.
fn logAbs(re: f64, im: f64) f64 {
    const a = @max(@abs(re), @abs(im));
    const b = @min(@abs(re), @abs(im));
    if (std.math.isNan(re) or std.math.isNan(im)) return if (std.math.isInf(a)) std.math.inf(f64) else std.math.nan(f64);
    if (a == 0) return -std.math.inf(f64);
    if (std.math.isInf(a)) return std.math.inf(f64);
    const ratio = b / a;
    return @log(a) + 0.5 * std.math.log1p(ratio * ratio);
}

/// `log z1 / log z2`, for numbers of which at least one is not a non-negative real number.
pub fn logBase(h: *Heap, z: Value, base: Value) Error!Value {
    return fromC(h, ops.divideInexact(try logOf(h, z), try logOf(h, base)));
}

/// `z1` raised to the power `z2`, for numbers of which at least one is complex, or the power is not
/// an integer: `exp(z2 log z1)` (R7RS 6.2.6). The result is inexact.
///
/// 底が 0(`0.0+0.0i` を含む)のとき、指数が 0 なら 1(不正確なら 1.0)、指数の実部が正なら 0 で、それ以外は `DivisionByZero` にする(原文は、
/// 0 の `z` 乗を『実部が正なら 0、そうでなければ誤り』とする)。正確な 0 は正確な 0、不正確な 0 は
/// 0.0 を返す。
pub fn expt(h: *Heap, base: Value, exponent: Value) Error!Value {
    if (isZero(base)) {
        // 0 の 0 乗は 1(原文の `0^z` は `(zero? z)` で 1)。どちらかが不正確なら 1.0。
        if (isZero(exponent)) return if (ops.isExact(base) and ops.isExact(exponent)) .fromFixnum(1) else .fromFlonum(1.0);
        const re = if (exponent.asCompnum()) |c| c.real else exponent;
        if ((try ops.compare(h, re, .fromFixnum(0))) != .gt) return error.DivisionByZero;
        return if (ops.isExact(base)) base else .fromFlonum(0.0);
    }
    const logarithm = try logOf(h, base);
    return fromC(h, cx.exp(logarithm.mul(try toC(h, exponent))));
}

fn isZero(v: Value) bool {
    if (v.asCompnum()) |c| return isZero(c.real) and isZero(c.imag);
    if (v.asFlonum()) |x| return x == 0;
    return if (v.asFixnum()) |n| n == 0 else false;
}

/// The exact square root of the exact complex number `re + im i` (`im` is not zero), or null if
/// a part of it is not rational.
///
/// 根は `sqrt((m + re) / 2) + sgn(im) sqrt((m - re) / 2) i` で、`m = sqrt(re^2 + im^2)`。
/// `m` と2つの根がすべて正確な数のときだけ、正確な数を返す。
fn sqrtExact(h: *Heap, re: Value, im: Value) Error!?Value {
    if (re.asFlonum() != null) return null;
    const m = try elementary.exactSqrt(h, try sumOfSquares(h, re, im)) orelse return null;
    const two: Value = .fromFixnum(2);
    const p = try ops.apply(h, .div, try ops.apply(h, .add, m, re), two);
    const q = try ops.apply(h, .div, try ops.apply(h, .sub, m, re), two);
    const real = try elementary.exactSqrt(h, p) orelse return null;
    var imag = try elementary.exactSqrt(h, q) orelse return null;
    if ((try ops.compare(h, im, .fromFixnum(0))).? == .lt) imag = try ops.negate(h, imag);
    return try rectangular(h, real, imag);
}

fn sumOfSquares(h: *Heap, re: Value, im: Value) Error!Value {
    return ops.apply(h, .add, try ops.apply(h, .mul, re, re), try ops.apply(h, .mul, im, im));
}

/// The magnitude of the number `z` (R7RS 6.2.6 `magnitude`).
///
/// 実数は `abs` と同じ。正確な複素数は `sqrt(re^2 + im^2)` で、平方数なら正確な数(`(magnitude 3+4i)`
/// は 5)。不正確な複素数は `hypot`。
pub fn magnitude(h: *Heap, z: Value) Error!Value {
    const c = z.asCompnum() orelse return ops.absNumber(h, z);
    if (c.real.asFlonum()) |re| return .fromFlonum(std.math.hypot(re, c.imag.asFlonum().?));
    return elementary.sqrt(h, try sumOfSquares(h, c.real, c.imag));
}

/// The angle of the number `z` in radians, from `-pi` to `pi` (R7RS 6.2.6 `angle`).
///
/// 正の実数と 0 の角は、正確な数なら正確な 0、flonum なら `0.0` である。負の実数の角は
/// `pi`(flonum)。`-0.0` の角は `pi`(原文の `(atan` の表で `y = +0.0`、`x = -0.0` の行)。
pub fn angle(h: *Heap, z: Value) Error!Value {
    if (z.asCompnum()) |c| return .fromFlonum(try elementary.atan2(h, c.imag, c.real));
    // `atan2(+0.0, x)`。定数の引数で `atan2` を展開すると、wasm32 の LLVM が定数プールを選べず
    // 異常終了するので、場合分けで書く。
    if (z.asFlonum()) |x| return .fromFlonum(if (std.math.isNan(x)) x else if (std.math.signbit(x)) std.math.pi else 0.0);
    if ((try ops.compare(h, z, .fromFixnum(0))).? == .lt) return .fromFlonum(std.math.pi);
    return .fromFixnum(0);
}

/// The `f64` pair of the number `z`.
fn toC(h: *Heap, z: Value) Error!C {
    if (z.asCompnum()) |c| return .init(try elementary.toF64(h, c.real), try elementary.toF64(h, c.imag));
    return .init(try elementary.toF64(h, z), 0.0);
}

/// The complex number with the flonum parts of `c`.
fn fromC(h: *Heap, c: C) Error!Value {
    return rectangular(h, .fromFlonum(c.re), .fromFlonum(c.im));
}

pub fn rectangular(h: *Heap, re: Value, im: Value) Error!Value {
    return ops.counted(Value, rectangularWork, h, .{ re, im });
}

fn rectangularWork(h: *Heap, gpa: std.mem.Allocator, re: Value, im: Value) number.Error!Value {
    return number.makeRectangular(h, gpa, re, im);
}

test {
    std.testing.refAllDecls(@This());
}

const test_support = @import("../prim/test_support.zig");

test "the exact square root of an exact complex number is exact only when its parts are rational" {
    var f: test_support.Fixture = undefined;
    f.init();
    defer f.deinit();
    const h = &f.heap;
    const exact = (try number.parse(h, "3+4i", 10)).?;
    const root = try apply(h, .sqrt, exact);
    try std.testing.expect(root.asCompnum().?.real.asFlonum() == null);
    const inexact = (try number.parse(h, "1+2i", 10)).?;
    try std.testing.expect((try apply(h, .sqrt, inexact)).asCompnum().?.real.asFlonum() != null);
}

test "the square root of a negative real with a negative zero imaginary part is on the positive side" {
    var f: test_support.Fixture = undefined;
    f.init();
    defer f.deinit();
    const h = &f.heap;
    const below = (try number.parse(h, "-1.0-0.0i", 10)).?;
    const root = (try apply(h, .sqrt, below)).asCompnum().?;
    try std.testing.expectEqual(@as(f64, 0.0), root.real.asFlonum().?);
    try std.testing.expectEqual(@as(f64, 1.0), root.imag.asFlonum().?);
    // 実部が正なら、虚部の -0.0 は根の虚部に残る。
    const right = (try number.parse(h, "1.0-0.0i", 10)).?;
    const kept = (try apply(h, .sqrt, right)).asCompnum().?;
    try std.testing.expect(std.math.signbit(kept.imag.asFlonum().?));
    // 実部が0の引数は、虚部の -0.0 も変えない。
    const zero = (try number.parse(h, "0.0-0.0i", 10)).?;
    const zero_root = (try apply(h, .sqrt, zero)).asCompnum().?;
    try std.testing.expect(std.math.signbit(zero_root.imag.asFlonum().?));
}

test "the angle of a real number follows its sign" {
    var f: test_support.Fixture = undefined;
    f.init();
    defer f.deinit();
    const h = &f.heap;
    try std.testing.expectEqual(0, (try angle(h, .fromFixnum(3))).asFixnum().?);
    try std.testing.expectEqual(std.math.pi, (try angle(h, .fromFixnum(-3))).asFlonum().?);
    try std.testing.expectEqual(std.math.pi, (try angle(h, .fromFlonum(-0.0))).asFlonum().?);
    try std.testing.expect(std.math.isNan((try angle(h, .fromFlonum(std.math.nan(f64)))).asFlonum().?));
}
