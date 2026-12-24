//! Arithmetic and comparison on the real numbers
//! (docs/design/numerics-and-unicode.md の「演算の階層と伝播」).
//!
//! 二項演算は、両オペランドの階層のうち高い方に揃えてから計算する。階層は fixnum、bignum、
//! ratnum、flonum の順である。正確な数と不正確な数の演算は、正確な側を flonum にして計算
//! する(不正確さの伝播。R7RS 6.2.2)。結果の正規化は `number.zig` の生成関数が行うので、
//! このファイルは `Value` の数のバリアントを直接作らない(flonum を除く)。
//!
//! 引数は数(fixnum、bignum、ratnum、flonum、compnum)である。型の検査は呼び出し側
//! (`src/prim/arith.zig`)が行う。順序の比較(`compare`)は実数だけを扱う。
//!
//! 作業領域は、`Heap.Charged` から取り、演算の間だけ上限に照らす(計画書 0018 の
//! 「演算の作業領域」)。断られたら `HeapLimit` になる。作業領域を使わない経路
//! (fixnum 同士、flonum が絡む fixnum)は、計上の準備もしない。

const std = @import("std");
const value_mod = @import("../value.zig");
const heap_mod = @import("../heap.zig");
const bigint = @import("bigint.zig");
const exact = @import("exact.zig");
const number = @import("number.zig");
const tier = @import("../tier.zig");

const Value = value_mod.Value;
const Heap = heap_mod.Heap;
const Const = bigint.Const;
const Managed = bigint.Managed;
const Limb = bigint.Limb;
const Mutable = std.math.big.int.Mutable;
const Complex = std.math.Complex(f64);

/// `OutOfRange` is an argument of the right type that the operation cannot take, such as the
/// exact value of an infinity.
pub const Error = heap_mod.Error || error{ DivisionByZero, OutOfRange };

/// The four arithmetic operations.
pub const Op = enum { add, sub, mul, div };

/// `a op b`, for numbers of any of the five kinds.
///
/// 除数が正確な0なら、被除数が不正確でも `DivisionByZero` である。`(/ 1 0.0)` は `+inf.0`。
/// 正確な数と不正確な数の積は、正確な側が0でも不正確になる(`(* 0 +inf.0)` は `+nan.0`。
/// R7RS 6.2.6 は0と `+nan.0` のどちらも許す)。
///
/// 複素数は、実部と虚部を実数の演算で計算し、`number.makeRectangular` で正規化する(虚部が
/// 正確な0なら実数、部分の正確性はそろえる)。和と差は部分ごと、積は `(a+bi)(c+di) =
/// (ac-bd) + (ad+bc)i`、商は分母の共役を掛けて `|c+di|^2` で割る。不正確な数を含む商で、途中の
/// 値があふれるか、小さすぎて桁が落ちうるときは、2 の累乗でそろえてから割る(`needsScaling`)。片方が実数のときは、
/// 実数を各部に掛けるか割る(`(* +inf.0+1.0i 2)` が `+inf.0+2.0i` になり、`inf * 0` の
/// `+nan.0` を作らない)。
pub fn apply(h: *Heap, op: Op, a: Value, b: Value) Error!Value {
    std.debug.assert(number.isNumber(a) and number.isNumber(b));
    if (try fastApply(op, a, b)) |v| return v;
    return counted(Value, applyWork, h, .{ op, a, b });
}

fn applyWork(h: *Heap, gpa: std.mem.Allocator, op: Op, a: Value, b: Value) Error!Value {
    if (a.kind() == .compnum or b.kind() == .compnum) return complexApply(h, gpa, op, a, b);
    return applyIn(h, gpa, op, a, b);
}

/// Runs `f(h, gpa, args...)` with a work area from `Heap.Charged`, held to the limit while it
/// runs; a refusal of the work area is `HeapLimit`.
///
/// Why: 作業領域の計上は入れ子になる(`Heap.beginCounting`)。この関数は、作業領域を使う
/// 入口だけが呼ぶ。
pub fn counted(comptime T: type, comptime f: anytype, h: *Heap, args: anytype) Error!T {
    h.external_refused = false;
    const before = h.beginCounting(true);
    defer h.endCounting(before);
    var charged: heap_mod.Charged = .{ .heap = h, .backing = h.backing };
    return @call(.auto, f, .{ h, charged.allocator() } ++ args) catch |e| switch (e) {
        error.OutOfMemory => if (h.external_refused) error.HeapLimit else error.OutOfMemory,
        else => |other| other,
    };
}

/// The result of an operation on two real numbers that takes no work area (two fixnums with a
/// fixnum result, or a flonum with a number that is exactly an `f64`), or null.
fn fastApply(op: Op, a: Value, b: Value) Error!?Value {
    if (a.asFixnum()) |x| if (b.asFixnum()) |y| if (fixnumOp(op, x, y)) |v| return v;
    if (fastFloat(a)) |x| if (fastFloat(b)) |y| if (a.asFlonum() != null or b.asFlonum() != null) {
        if (op == .div and isExactZero(b)) return error.DivisionByZero;
        return .fromFlonum(floatOp(op, x, y));
    };
    return null;
}

/// `a op b` for two real numbers, inside a work area.
fn realApply(h: *Heap, gpa: std.mem.Allocator, op: Op, a: Value, b: Value) Error!Value {
    if (try fastApply(op, a, b)) |v| return v;
    return applyIn(h, gpa, op, a, b);
}

/// `-a`.
///
/// 不正確な0の符号を保つ(`(- 0.0)` は `-0.0`)。`0 - a` では `0.0` になってしまう。
/// 複素数は、実部と虚部のそれぞれを反転する。
pub fn negate(h: *Heap, a: Value) Error!Value {
    std.debug.assert(number.isNumber(a));
    if (a.asFlonum()) |x| return .fromFlonum(-x);
    if (a.kind() == .compnum) return counted(Value, negateComplex, h, .{a});
    return apply(h, .sub, .fromFixnum(0), a);
}

fn negateComplex(h: *Heap, gpa: std.mem.Allocator, a: Value) Error!Value {
    const c = a.asCompnum().?;
    return number.makeRectangular(h, gpa, try negateReal(h, gpa, c.real), try negateReal(h, gpa, c.imag));
}

fn negateReal(h: *Heap, gpa: std.mem.Allocator, v: Value) Error!Value {
    if (v.asFlonum()) |x| return .fromFlonum(-x);
    return realApply(h, gpa, .sub, .fromFixnum(0), v);
}

/// How `a` and `b` order, or null if they do not (a NaN is among them). Both are real numbers.
///
/// 正確な数と不正確な数は、flonum を正確な有理数にして比べる。`f64` に寄せて比べると、
/// `=` が推移的でなくなる(R7RS 6.2.2 は推移的であることを求める)。
pub fn compare(h: *Heap, a: Value, b: Value) Error!?std.math.Order {
    std.debug.assert(isReal(a) and isReal(b));
    if (a.asFixnum()) |x| if (b.asFixnum()) |y| return std.math.order(x, y);
    if (fastFloat(a)) |x| if (fastFloat(b)) |y| return orderFloat(x, y);
    return counted(?std.math.Order, compareWork, h, .{ a, b });
}

fn compareWork(_: *Heap, gpa: std.mem.Allocator, a: Value, b: Value) Error!?std.math.Order {
    return compareIn(gpa, a, b);
}

/// Whether `a` and `b` are `=` (R7RS 6.2.6), for numbers of any of the five kinds.
///
/// 複素数は、実部どうしと虚部どうしが、どちらも正確な値で等しいときに等しい。実数の虚部は
/// 正確な0である(`(= 1.0+0.0i 1.0)` は真)。NaN を含む部分は等しくない。
pub fn numEqual(h: *Heap, a: Value, b: Value) Error!bool {
    std.debug.assert(number.isNumber(a) and number.isNumber(b));
    if (a.kind() != .compnum and b.kind() != .compnum) return (try compare(h, a, b)) == .eq;
    return counted(bool, numEqualComplex, h, .{ a, b });
}

fn numEqualComplex(_: *Heap, gpa: std.mem.Allocator, a: Value, b: Value) Error!bool {
    const x = partsOf(a);
    const y = partsOf(b);
    if ((try compareIn(gpa, x.re, y.re)) != .eq) return false;
    return (try compareIn(gpa, x.im, y.im)) == .eq;
}

/// The real and the imaginary part of a number; a real number has an exact zero for its
/// imaginary part.
const Parts = struct { re: Value, im: Value };

fn partsOf(v: Value) Parts {
    if (v.asCompnum()) |c| return .{ .re = c.real, .im = c.imag };
    return .{ .re = v, .im = .fromFixnum(0) };
}

fn complexApply(h: *Heap, gpa: std.mem.Allocator, op: Op, a: Value, b: Value) Error!Value {
    const x = partsOf(a);
    const y = partsOf(b);
    const a_complex = a.kind() == .compnum;
    const b_complex = b.kind() == .compnum;
    var re: Value = undefined;
    var im: Value = undefined;
    switch (op) {
        .add, .sub => {
            re = try realApply(h, gpa, op, x.re, y.re);
            // 実数の虚部は正確な0である。0 を足し引きすると、-0.0 の符号が変わるので、
            // 複素数でない側の虚部は演算に加えない。
            im = if (!b_complex)
                x.im
            else if (!a_complex)
                (if (op == .add) y.im else try negateReal(h, gpa, y.im))
            else
                try realApply(h, gpa, op, x.im, y.im);
        },
        .mul => {
            if (!b_complex) {
                re = try realApply(h, gpa, .mul, x.re, b);
                im = try realApply(h, gpa, .mul, x.im, b);
            } else if (!a_complex) {
                re = try realApply(h, gpa, .mul, a, y.re);
                im = try realApply(h, gpa, .mul, a, y.im);
            } else {
                const ac = try realApply(h, gpa, .mul, x.re, y.re);
                const bd = try realApply(h, gpa, .mul, x.im, y.im);
                const ad = try realApply(h, gpa, .mul, x.re, y.im);
                const bc = try realApply(h, gpa, .mul, x.im, y.re);
                re = try realApply(h, gpa, .sub, ac, bd);
                im = try realApply(h, gpa, .add, ad, bc);
            }
        },
        .div => {
            if (!b_complex) {
                re = try realApply(h, gpa, .div, x.re, b);
                im = try realApply(h, gpa, .div, x.im, b);
            } else {
                // (a+bi)/(c+di) = ((ac+bd) + (bc-ad)i) / (c^2+d^2)
                const cc = try realApply(h, gpa, .mul, y.re, y.re);
                const dd = try realApply(h, gpa, .mul, y.im, y.im);
                const norm = try realApply(h, gpa, .add, cc, dd);
                if (!isExact(a) or !isExact(b)) {
                    const u: Complex = .init(try number.toFlonum(gpa, x.re), try number.toFlonum(gpa, x.im));
                    const v: Complex = .init(try number.toFlonum(gpa, y.re), try number.toFlonum(gpa, y.im));
                    if (needsScaling(u, v, try number.toFlonum(gpa, norm))) {
                        const q = divideScaled(u, v);
                        return number.makeRectangular(h, gpa, .fromFlonum(q.re), .fromFlonum(q.im));
                    }
                }
                const ac = try realApply(h, gpa, .mul, x.re, y.re);
                const bd = try realApply(h, gpa, .mul, x.im, y.im);
                const bc = try realApply(h, gpa, .mul, x.im, y.re);
                const ad = try realApply(h, gpa, .mul, x.re, y.im);
                re = try realApply(h, gpa, .div, try realApply(h, gpa, .add, ac, bd), norm);
                im = try realApply(h, gpa, .div, try realApply(h, gpa, .sub, bc, ad), norm);
            }
        },
    }
    return number.makeRectangular(h, gpa, re, im);
}

/// `x / y` for two pairs of `f64`.
///
/// 途中の値があふれるか、小さすぎて桁が落ちうるときだけ、両方を 2 の累乗でそろえてから割る
/// (docs/design/numerics-and-unicode.md)。
pub fn divideInexact(x: Complex, y: Complex) Complex {
    const norm = normOf(y);
    return if (needsScaling(x, y, norm)) divideScaled(x, y) else divideByNorm(x, y, norm);
}

/// `c^2+d^2`.
fn normOf(y: Complex) f64 {
    return y.re * y.re + y.im * y.im;
}

/// `((ac+bd) + (bc-ad)i) / norm`, with `norm` the `c^2+d^2` of `y`.
fn divideByNorm(x: Complex, y: Complex, norm: f64) Complex {
    return .init((x.re * y.re + x.im * y.im) / norm, (x.im * y.re - x.re * y.im) / norm);
}

/// Whether `divideByNorm` overflows on the way to `x / y`, or could lose digits of the larger part
/// to underflow. `norm` is the `c^2+d^2` that the division would use.
///
/// 上の側は、途中の値を実際に求めて、あふれるかを見る。あふれなければ、これまでの値を変えない。
/// 分母を引数で受けるのは、正確な数の `c^2+d^2` は、正確に求めてから丸めるので、`f64` で求めた値と
/// 末尾の桁が違い、片方だけがあふれうるためである。
///
/// 下の側は、`X` と `Y` を被除数と除数の、絶対値が大きい方の部分として、大きさで決める。
/// `Y >= 2^-511` なら `Y^2` は、`XY >= 2^-1022` ならその積は、最小の正規化数(`2^-1022`)以上で、
/// 末尾の桁は `2^-1074` 以上である。小さい方の項が非正規化数に潰れて失う分は `2^-1075` 以下、つまり
/// 末尾の桁の半分以下で、普通の丸めと変わらない。商の大きい方の部分の分子は `XY` の `1/√2` 倍以上
/// なので、これで足りる。小さい方の項だけで決まる、商の小さい方の部分は、桁が落ちることがある。
///
/// Why: 余分にそろえると、小さい方の部分が潰れて、正しい値が変わることがある。0、無限大、NaN は
/// そろえられず、結果は `divideByNorm` の式で決まる(R7RS は規定しない)。
fn needsScaling(x: Complex, y: Complex, norm: f64) bool {
    for ([_]f64{ x.re, x.im, y.re, y.im }) |part| if (!std.math.isFinite(part)) return false;
    const x_size = @max(@abs(x.re), @abs(x.im));
    const y_size = @max(@abs(y.re), @abs(y.im));
    if (x_size == 0 or y_size == 0) return false;
    if (y_size < 0x1p-511 or x_size * y_size < 0x1p-1022) return true;
    const steps = [_]f64{ norm, x.re * y.re + x.im * y.im, x.im * y.re - x.re * y.im };
    return for (steps) |step| {
        if (!std.math.isFinite(step)) break true;
    } else false;
}

/// `x / y` with the larger part of each brought between 1/2 and 1 by a power of two first. Both
/// are finite and not zero.
///
/// 大きい方の部分に比べて極端に小さい部分は、そろえると 0 か非正規化数になり、失われるか桁が
/// 落ちることがある。
fn divideScaled(x: Complex, y: Complex) Complex {
    const j = std.math.frexp(@max(@abs(x.re), @abs(x.im))).exponent;
    const k = std.math.frexp(@max(@abs(y.re), @abs(y.im))).exponent;
    const v = timesPowerOfTwo(y, -k);
    const q = divideByNorm(timesPowerOfTwo(x, -j), v, normOf(v));
    return timesPowerOfTwo(q, j - k);
}

fn timesPowerOfTwo(z: Complex, exponent: i32) Complex {
    // Why: `std.math.ldexp`(Zig 0.17.0)は、0 と正の指数に 0 でない値を返す
    // (`src/num/complex.zig` の `scale2` に記録がある)。0 はそのまま返す。
    return .init(
        if (z.re == 0) z.re else std.math.ldexp(z.re, exponent),
        if (z.im == 0) z.im else std.math.ldexp(z.im, exponent),
    );
}

fn isReal(v: Value) bool {
    return switch (v.kind()) {
        .fixnum, .bignum, .ratnum, .flonum => true,
        else => false,
    };
}

fn isExactZero(v: Value) bool {
    return if (v.asFixnum()) |n| n == 0 else false;
}

/// The value of `v` as an `f64` when that takes no allocation and no rounding: a flonum, or a
/// fixnum that is exactly representable.
fn fastFloat(v: Value) ?f64 {
    if (v.asFlonum()) |x| return x;
    if (v.asFixnum()) |n| {
        if (n >= -max_exact_float and n <= max_exact_float) return @floatFromInt(n);
    }
    return null;
}

/// The largest magnitude up to which every integer is an `f64`.
const max_exact_float: i64 = 1 << 53;

fn floatOp(op: Op, x: f64, y: f64) f64 {
    return switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => x / y,
    };
}

fn orderFloat(x: f64, y: f64) ?std.math.Order {
    if (std.math.isNan(x) or std.math.isNan(y)) return null;
    return std.math.order(x, y);
}

/// `x op y` as a fixnum, or null when the result is not one (an overflow, an inexact quotient, or
/// a zero divisor, which the general path reports).
fn fixnumOp(op: Op, x: i64, y: i64) ?Value {
    switch (op) {
        .add => {
            const r = @addWithOverflow(x, y);
            return if (r[1] == 0) .fromFixnum(r[0]) else null;
        },
        .sub => {
            const r = @subWithOverflow(x, y);
            return if (r[1] == 0) .fromFixnum(r[0]) else null;
        },
        .mul => {
            const r = @mulWithOverflow(x, y);
            return if (r[1] == 0) .fromFixnum(r[0]) else null;
        },
        .div => {
            if (y == 0 or (x == std.math.minInt(i64) and y == -1)) return null;
            return if (@rem(x, y) == 0) .fromFixnum(@divExact(x, y)) else null;
        },
    }
}

fn applyIn(h: *Heap, gpa: std.mem.Allocator, op: Op, a: Value, b: Value) Error!Value {
    if (a.asFlonum() != null or b.asFlonum() != null) {
        // 正確な0の除数は fixnum なので、`apply` の速い経路がすでに断っている。
        std.debug.assert(!(op == .div and isExactZero(b)));
        const x = try number.toFlonum(gpa, a);
        const y = try number.toFlonum(gpa, b);
        return .fromFlonum(floatOp(op, x, y));
    }
    var ra: Rational = undefined;
    ra.set(a);
    var rb: Rational = undefined;
    rb.set(b);
    switch (op) {
        .add, .sub => {
            if (ra.integer and rb.integer) return fromManaged(h, try addOrSub(gpa, op, ra.n, rb.n));
            var left = try bigint.mul(gpa, ra.n, rb.d);
            defer left.deinit();
            var right = try bigint.mul(gpa, rb.n, ra.d);
            defer right.deinit();
            var sum = try addOrSub(gpa, op, left.toConst(), right.toConst());
            defer sum.deinit();
            var d = try bigint.mul(gpa, ra.d, rb.d);
            defer d.deinit();
            return number.makeRatio(h, gpa, sum.toConst(), d.toConst());
        },
        .mul => {
            if (ra.integer and rb.integer) return fromManaged(h, try bigint.mul(gpa, ra.n, rb.n));
            var n = try bigint.mul(gpa, ra.n, rb.n);
            defer n.deinit();
            var d = try bigint.mul(gpa, ra.d, rb.d);
            defer d.deinit();
            return number.makeRatio(h, gpa, n.toConst(), d.toConst());
        },
        .div => {
            if (rb.n.eqlZero()) return error.DivisionByZero;
            var n = try bigint.mul(gpa, ra.n, rb.d);
            defer n.deinit();
            var d = try bigint.mul(gpa, ra.d, rb.n);
            defer d.deinit();
            return number.makeRatio(h, gpa, n.toConst(), d.toConst());
        },
    }
}

fn addOrSub(gpa: std.mem.Allocator, op: Op, a: Const, b: Const) bigint.Error!Managed {
    return if (op == .add) bigint.add(gpa, a, b) else bigint.sub(gpa, a, b);
}

/// The integer in `m` as a number, and `m` given back.
fn fromManaged(h: *Heap, m: Managed) Error!Value {
    var owned = m;
    defer owned.deinit();
    return number.fromInteger(h, owned.toConst());
}

fn compareIn(gpa: std.mem.Allocator, a: Value, b: Value) Error!?std.math.Order {
    if (a.asFlonum()) |x| {
        if (b.asFlonum()) |y| return orderFloat(x, y);
        const reversed = try compareFloatWithExact(gpa, x, b) orelse return null;
        return reversed;
    }
    if (b.asFlonum()) |y| {
        const o = try compareFloatWithExact(gpa, y, a) orelse return null;
        return o.invert();
    }
    var ra: Rational = undefined;
    ra.set(a);
    var rb: Rational = undefined;
    rb.set(b);
    return try orderRational(gpa, ra, rb);
}

/// How the flonum `x` orders against the exact number `e`, or null if `x` is a NaN.
fn compareFloatWithExact(gpa: std.mem.Allocator, x: f64, e: Value) Error!?std.math.Order {
    if (std.math.isNan(x)) return null;
    if (std.math.isInf(x)) return if (x > 0) .gt else .lt;
    var magnitude = try exact.fromF64(gpa, x);
    defer magnitude.deinit();
    if (std.math.signbit(x) and !magnitude.numerator.eqlZero()) magnitude.numerator.negate();
    const rx: Rational = .{ .n = magnitude.numerator.toConst(), .d = magnitude.denominator.toConst(), .integer = false };
    var re: Rational = undefined;
    re.set(e);
    return try orderRational(gpa, rx, re);
}

fn orderRational(gpa: std.mem.Allocator, a: Rational, b: Rational) Error!std.math.Order {
    if (a.integer and b.integer) return a.n.order(b.n);
    var left = try bigint.mul(gpa, a.n, b.d);
    defer left.deinit();
    var right = try bigint.mul(gpa, b.n, a.d);
    defer right.deinit();
    return left.toConst().order(right.toConst());
}

pub const fixnum_limbs = std.math.big.int.calcTwosCompLimbCount(@bitSizeOf(i64));
pub const one_limbs = [_]Limb{1};
pub const one: Const = .{ .limbs = &one_limbs, .positive = true };

/// An exact real number as a numerator and a positive denominator, not necessarily in lowest
/// terms; the limbs of a fixnum are kept in the struct.
pub const Rational = struct {
    n: Const,
    d: Const,
    integer: bool,
    n_limbs: [fixnum_limbs]Limb = undefined,
    d_limbs: [fixnum_limbs]Limb = undefined,

    /// Makes `self` the exact number `v`: a fixnum, a bignum or a ratnum.
    pub fn set(self: *Rational, v: Value) void {
        if (v.asRatnum()) |r| {
            self.n = integerConst(r.numerator, &self.n_limbs);
            self.d = integerConst(r.denominator, &self.d_limbs);
            self.integer = false;
        } else {
            self.n = integerConst(v, &self.n_limbs);
            self.d = one;
            self.integer = true;
        }
    }
};

pub fn integerConst(v: Value, buffer: *[fixnum_limbs]Limb) Const {
    if (v.asFixnum()) |n| return Mutable.init(buffer, n).toConst();
    return v.asBignum().?.toConst();
}

// ---- integer division and abs (slice 4g-2) ----

/// Which of the integer divisions `integerDivide` computes.
///
/// `truncate_*` は0に向かって丸める除算で、余りの符号は被除数に従う(R7RS の `quotient`
/// `remainder`)。`floor_*` は負の無限大に向かって丸める除算で、余りの符号は除数に従う
/// (R7RS の `modulo`)。
pub const Division = enum { truncate_quotient, truncate_remainder, floor_quotient, floor_remainder };

fn isFloorDivision(kind: Division) bool {
    return kind == .floor_quotient or kind == .floor_remainder;
}

fn isQuotient(kind: Division) bool {
    return kind == .truncate_quotient or kind == .floor_quotient;
}

/// The integer division `kind` of the integers `a` and `b` (R7RS 6.2.6).
///
/// 引数は整数(`isIntegerNumber`)で、型の検査は呼び出し側が行う。片方でも不正確(flonum)
/// なら結果も不正確である(`(truncate/ -5.0 -2)` の商は 2.0、余りは -1.0)。除数が正確な
/// 0でも不正確な0でも `DivisionByZero` である。bignum も扱い、最小の fixnum を -1 で割った
/// 商 2^63 は bignum になる。
pub fn integerDivide(h: *Heap, kind: Division, a: Value, b: Value) Error!Value {
    std.debug.assert(isIntegerNumber(a) and isIntegerNumber(b));
    if (a.asFixnum()) |x| if (b.asFixnum()) |y| {
        if (y == 0) return error.DivisionByZero;
        if (x != std.math.minInt(i64) or y != -1) return .fromFixnum(fixnumDivide(kind, x, y));
    };
    if (a.asFlonum() != null or b.asFlonum() != null) {
        if (isZeroNumber(b)) return error.DivisionByZero;
        if (fastFloat(a)) |x| if (fastFloat(b)) |y| if (@abs(x) < two_53) {
            return .fromFlonum(floatDivide(kind, x, y));
        };
    }
    return counted(Value, integerDivideWork, h, .{ kind, a, b });
}

/// 2^53。これ未満の整数は、`f64` で正確に表せ、その差と商も正確に計算できる。除数の大きさは問わない
/// (被除数が小さければ、商は 0 で、余りは被除数か、除数を足した値になり、除数が大きくても
/// 正確な計算を丸めた値と一致する)。
const two_53: f64 = 9007199254740992.0;

fn isZeroNumber(v: Value) bool {
    if (v.asFlonum()) |x| return x == 0;
    return v.asFixnum() == 0;
}

/// `x` divided by `y` for fixnums that are not `minInt(i64) / -1`; `y` is not zero.
fn fixnumDivide(kind: Division, x: i64, y: i64) i64 {
    // 128ビットで計算する。最小の fixnum を -1 で割ったときの剰余は 0 で、64ビットでは
    // 除算そのものがあふれる。ここには来ないが、床除算の剰余の定義式の積も 64ビットでは
    // あふれうる。
    const n: i128 = x;
    const d: i128 = y;
    const result: i128 = switch (kind) {
        .truncate_quotient => @divTrunc(n, d),
        .truncate_remainder => @rem(n, d),
        .floor_quotient => @divFloor(n, d),
        // R7RS の floor-remainder(`modulo`)は n - d * floor(n / d) と定義される。
        .floor_remainder => n - d * @divFloor(n, d),
    };
    return @intCast(result);
}

/// The division of two integral `f64`s, the dividend of magnitude below 2^53.
///
/// 剰余の `@rem` は正確で、被除数から剰余を引いた値は除数の倍数だから、商は正確に求まる。
/// 零の符号は、商では被除数と除数の符号が異なれば負、剰余では truncate なら被除数、
/// floor なら除数に従う。
fn floatDivide(kind: Division, x: f64, y: f64) f64 {
    var r = @rem(x, y);
    var q = (x - r) / y;
    if (isFloorDivision(kind) and r != 0 and (r < 0) != (y < 0)) {
        r += y;
        q -= 1;
    }
    if (isQuotient(kind)) {
        return if (q == 0) (if (std.math.signbit(x) != std.math.signbit(y)) -0.0 else 0.0) else q;
    }
    if (r == 0) {
        const sign_of = if (isFloorDivision(kind)) y else x;
        return if (std.math.signbit(sign_of)) -0.0 else 0.0;
    }
    return r;
}

fn integerDivideWork(h: *Heap, gpa: std.mem.Allocator, kind: Division, a: Value, b: Value) Error!Value {
    const inexact = a.asFlonum() != null or b.asFlonum() != null;
    const ea = if (a.asFlonum()) |x| try exactFromFloat(h, gpa, x) else a;
    const eb = if (b.asFlonum()) |x| try exactFromFloat(h, gpa, x) else b;
    var buf_a: [fixnum_limbs]Limb = undefined;
    var buf_b: [fixnum_limbs]Limb = undefined;
    const ca = integerConst(ea, &buf_a);
    const cb = integerConst(eb, &buf_b);
    if (cb.eqlZero()) return error.DivisionByZero;
    var qr = try bigint.divide(gpa, ca, cb, if (isFloorDivision(kind)) .floor else .truncate);
    defer qr.q.deinit();
    defer qr.r.deinit();
    const picked = if (isQuotient(kind)) qr.q else qr.r;
    if (!inexact) return number.fromInteger(h, picked.toConst());
    const x = try exact.ratioToF64(gpa, picked.toConst(), one);
    if (x != 0) return .fromFlonum(x);
    // 結果が0のときの符号は、浮動小数点の場合(`floatDivide`)と同じ規則に従う。
    const negative = if (isQuotient(kind))
        isNegativeInteger(a) != isNegativeInteger(b)
    else
        isNegativeInteger(if (isFloorDivision(kind)) b else a);
    return .fromFlonum(if (negative) -0.0 else 0.0);
}

fn isNegativeInteger(v: Value) bool {
    if (v.asFlonum()) |x| return std.math.signbit(x);
    if (v.asFixnum()) |n| return n < 0;
    return !v.asBignum().?.toConst().positive;
}

/// The absolute value of the real number `v` (R7RS 6.2.6).
///
/// `(abs -0.0)` は `0.0` である。最小の fixnum の絶対値は bignum になる。
pub fn absNumber(h: *Heap, v: Value) Error!Value {
    std.debug.assert(isReal(v));
    if (v.asFlonum()) |x| return .fromFlonum(@abs(x));
    if (v.asFixnum()) |n| if (n >= 0) return v;
    if (v.kind() != .fixnum and (try compare(h, v, .fromFixnum(0))).? != .lt) return v;
    return negate(h, v);
}

// ---- predicates, exactness, rounding, extremes (slice 4g-1) ----

/// Whether the number `v` is exact. A complex number is exact when its parts are (they are
/// both exact or both flonums).
pub fn isExact(v: Value) bool {
    std.debug.assert(number.isNumber(v));
    if (v.asCompnum()) |c| return c.real.asFlonum() == null;
    return v.asFlonum() == null;
}

/// Whether `v` is a number with no imaginary part: R7RS 6.2.6 `real?`. A complex number with an
/// inexact zero imaginary part is not (`(real? -2.5+0.0i)` is false).
pub fn isRealNumber(v: Value) bool {
    return isReal(v);
}

/// Whether `v` is a rational number: an exact real, or a finite flonum.
pub fn isRationalNumber(v: Value) bool {
    if (v.asFlonum()) |x| return std.math.isFinite(x);
    return isReal(v);
}

/// Whether `v` is an integer: an exact integer, or a finite flonum with an integral value.
pub fn isIntegerNumber(v: Value) bool {
    if (v.asFlonum()) |x| return std.math.isFinite(x) and x == @floor(x);
    return v.kind() == .fixnum or v.kind() == .bignum;
}

/// Whether `v` is an exact integer.
pub fn isExactInteger(v: Value) bool {
    return v.kind() == .fixnum or v.kind() == .bignum;
}

/// The exact number equal to `v`: R7RS 6.2.6 `exact`.
///
/// 無限大と NaN には正確な値が無いので `OutOfRange` である(R7RS 6.2.6 は、そのような引数
/// を誤りとする実装を許す)。複素数は、実部と虚部のそれぞれを正確にする。
pub fn toExact(h: *Heap, v: Value) Error!Value {
    std.debug.assert(number.isNumber(v));
    if (isExact(v)) return v;
    return counted(Value, toExactWork, h, .{v});
}

fn toExactWork(h: *Heap, gpa: std.mem.Allocator, v: Value) Error!Value {
    if (v.asCompnum()) |c| {
        const re = try exactFromFloat(h, gpa, c.real.asFlonum().?);
        const im = try exactFromFloat(h, gpa, c.imag.asFlonum().?);
        return number.makeRectangular(h, gpa, re, im);
    }
    return exactFromFloat(h, gpa, v.asFlonum().?);
}

fn exactFromFloat(h: *Heap, gpa: std.mem.Allocator, x: f64) Error!Value {
    if (!std.math.isFinite(x)) return error.OutOfRange;
    if (x == @trunc(x) and @abs(x) < 9223372036854775808.0) return .fromFixnum(@intFromFloat(x));
    var m = try exact.fromF64(gpa, x);
    defer m.deinit();
    if (std.math.signbit(x)) m.numerator.negate();
    return number.makeRatio(h, gpa, m.numerator.toConst(), m.denominator.toConst());
}

/// The inexact number nearest to `v`: R7RS 6.2.6 `inexact`.
///
/// 巨大な正確数は無限大になりうる。複素数は、実部と虚部のそれぞれを不正確にする。
pub fn toInexact(h: *Heap, v: Value) Error!Value {
    std.debug.assert(number.isNumber(v));
    if (!isExact(v)) return v;
    if (v.asFixnum()) |n| return .fromFlonum(@floatFromInt(n));
    return counted(Value, toInexactWork, h, .{v});
}

fn toInexactWork(h: *Heap, gpa: std.mem.Allocator, v: Value) Error!Value {
    if (v.asCompnum()) |c| {
        const re: Value = .fromFlonum(try number.toFlonum(gpa, c.real));
        const im: Value = .fromFlonum(try number.toFlonum(gpa, c.imag));
        return number.makeRectangular(h, gpa, re, im);
    }
    return .fromFlonum(try number.toFlonum(gpa, v));
}

/// How a real number is rounded to an integer (R7RS 6.2.6).
pub const Rounding = enum { floor, ceiling, truncate, round };

/// `v` rounded to an integer, exact if `v` is exact and inexact if it is a flonum.
///
/// `round` は、同じ近さの2つの整数のうち偶数のほうへ丸める(`(round 2.5)` は 2.0、
/// `(round 7/2)` は 4。R7RS 6.2.6)。
pub fn roundNumber(h: *Heap, mode: Rounding, v: Value) Error!Value {
    std.debug.assert(isReal(v));
    if (v.asFlonum()) |x| return .fromFlonum(roundFloat(mode, x));
    if (v.kind() != .ratnum) return v;
    return counted(Value, roundRatioWork, h, .{ mode, v });
}

fn roundFloat(mode: Rounding, x: f64) f64 {
    return switch (mode) {
        .floor => @floor(x),
        .ceiling => @ceil(x),
        .truncate => @trunc(x),
        // 同じ近さのときは、x / 2 を丸めた2倍が偶数の側である(2.5 は 2、3.5 は 4、-0.5 は -0.0)。
        .round => if (@abs(x - @trunc(x)) == 0.5) 2.0 * @round(x / 2.0) else @round(x),
    };
}

fn roundRatioWork(h: *Heap, gpa: std.mem.Allocator, mode: Rounding, v: Value) Error!Value {
    var r: Rational = undefined;
    r.set(v);
    var qr = try bigint.divide(gpa, r.n, r.d, .floor);
    defer qr.q.deinit();
    defer qr.r.deinit();
    // 比は整数でないので、0 < 剰余 < 分母。商は床である。
    const up = switch (mode) {
        .floor => false,
        .ceiling => true,
        .truncate => !r.n.positive,
        .round => blk: {
            var twice = try bigint.add(gpa, qr.r.toConst(), qr.r.toConst());
            defer twice.deinit();
            break :blk switch (twice.toConst().order(r.d)) {
                .lt => false,
                .gt => true,
                .eq => qr.q.toConst().isOdd(),
            };
        },
    };
    if (!up) return number.fromInteger(h, qr.q.toConst());
    var next = try bigint.add(gpa, qr.q.toConst(), one);
    defer next.deinit();
    return number.fromInteger(h, next.toConst());
}

/// The numerator of the rational number `v` (R7RS 6.2.6). The numerator of a flonum is a flonum.
pub fn numeratorOf(h: *Heap, v: Value) Error!Value {
    std.debug.assert(isRationalNumber(v));
    if (v.asRatnum()) |r| return r.numerator;
    if (v.asFlonum() == null) return v;
    const exact_value = try toExact(h, v);
    return toInexact(h, try numeratorOf(h, exact_value));
}

/// The denominator of the rational number `v` (R7RS 6.2.6). The denominator of a flonum is a
/// flonum.
pub fn denominatorOf(h: *Heap, v: Value) Error!Value {
    std.debug.assert(isRationalNumber(v));
    if (v.asRatnum()) |r| return r.denominator;
    if (v.asFlonum() == null) return .fromFixnum(1);
    const exact_value = try toExact(h, v);
    return toInexact(h, try denominatorOf(h, exact_value));
}

/// Which end `extreme` finds.
pub const End = enum { max, min };

/// The largest or smallest of the real numbers `args` (at least one): R7RS 6.2.6 `max` and `min`.
///
/// 引数に不正確な数があれば、結果は不正確である(`(max 3 2.0)` は 3.0)。NaN があれば NaN
/// である(R7RS 6.2.6 は規定しない)。比較は正確な値で行う。
pub fn extreme(h: *Heap, end: End, args: []const Value) Error!Value {
    std.debug.assert(args.len >= 1);
    var best = args[0];
    var inexact = false;
    var has_nan = false;
    for (args) |a| {
        if (a.asFlonum()) |x| {
            inexact = true;
            if (std.math.isNan(x)) has_nan = true;
        }
    }
    if (has_nan) return .fromFlonum(std.math.nan(f64));
    for (args[1..]) |a| {
        const order = (try compare(h, a, best)).?;
        if (order == (if (end == .max) std.math.Order.gt else std.math.Order.lt)) best = a;
    }
    return if (inexact) toInexact(h, best) else best;
}

// ---- tests ----

test {
    std.testing.refAllDecls(@This());
}

const testing = std.testing;

fn read(h: *Heap, text: []const u8) !Value {
    return (try number.parse(h, text, 10)) orelse return error.NotANumber;
}

fn show(v: Value) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try number.write(&aw.writer, testing.allocator, v, 10);
    return try aw.toOwnedSlice();
}

fn expectOp(h: *Heap, op: Op, a: []const u8, b: []const u8, expected: []const u8) !void {
    const got = try apply(h, op, try read(h, a), try read(h, b));
    const text = try show(got);
    defer testing.allocator.free(text);
    testing.expectEqualStrings(expected, text) catch |e| {
        std.debug.print("({s} {s} {s}): expected {s}, got {s}\n", .{ @tagName(op), a, b, expected, text });
        return e;
    };
}

fn expectOrder(h: *Heap, a: []const u8, b: []const u8, expected: ?std.math.Order) !void {
    const got = try compare(h, try read(h, a), try read(h, b));
    testing.expectEqual(expected, got) catch |e| {
        std.debug.print("(compare {s} {s}): expected {any}, got {any}\n", .{ a, b, expected, got });
        return e;
    };
}

test "fixnum arithmetic stays a fixnum, and overflows into a bignum" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .add, "1", "2", "3");
    try expectOp(&h, .sub, "1", "2", "-1");
    try expectOp(&h, .mul, "6", "7", "42");
    try expectOp(&h, .add, "9223372036854775807", "1", "9223372036854775808");
    try expectOp(&h, .sub, "-9223372036854775808", "1", "-9223372036854775809");
    try expectOp(&h, .mul, "4294967296", "4294967296", "18446744073709551616");
    try expectOp(&h, .mul, "-9223372036854775808", "-1", "9223372036854775808");
    try expectOp(&h, .div, "-9223372036854775808", "-1", "9223372036854775808");
}

test "a bignum result that fits a fixnum becomes one" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const big = try read(&h, "9223372036854775808");
    const back = try apply(&h, .sub, big, .fromFixnum(1));
    try testing.expectEqual(value_mod.Kind.fixnum, back.kind());
    try expectOp(&h, .sub, "18446744073709551616", "18446744073709551615", "1");
    try expectOp(&h, .add, "-9223372036854775809", "1", "-9223372036854775808");
    const min = try apply(&h, .add, try read(&h, "-9223372036854775809"), .fromFixnum(1));
    try testing.expectEqual(value_mod.Kind.fixnum, min.kind());
}

test "division of exact numbers makes a ratio in lowest terms, and an integer when it comes to one" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1", "2", "1/2");
    try expectOp(&h, .div, "6", "4", "3/2");
    try expectOp(&h, .div, "6", "3", "2");
    try expectOp(&h, .div, "6", "-4", "-3/2");
    try expectOp(&h, .div, "-6", "-4", "3/2");
    try expectOp(&h, .div, "0", "5", "0");
    try expectOp(&h, .div, "18446744073709551616", "18446744073709551616", "1");
    try expectOp(&h, .div, "18446744073709551616", "4", "4611686018427387904");
    try expectOp(&h, .div, "1", "18446744073709551616", "1/18446744073709551616");
    try expectOp(&h, .div, "1/2", "1/3", "3/2");
    try expectOp(&h, .div, "1/2", "-1/2", "-1");
    try expectOp(&h, .div, "3", "1/3", "9");
}

test "addition and multiplication of ratios" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .add, "1/3", "2/3", "1");
    try expectOp(&h, .add, "1/2", "1/3", "5/6");
    try expectOp(&h, .sub, "1/2", "1/3", "1/6");
    try expectOp(&h, .sub, "1/2", "1/2", "0");
    try expectOp(&h, .add, "1/2", "1", "3/2");
    try expectOp(&h, .add, "1", "-1/2", "1/2");
    try expectOp(&h, .mul, "2/3", "3/2", "1");
    try expectOp(&h, .mul, "2/3", "3", "2");
    try expectOp(&h, .mul, "-1/2", "-1/2", "1/4");
    try expectOp(&h, .mul, "1/18446744073709551616", "18446744073709551616", "1");
    try expectOp(&h, .add, "1/18446744073709551616", "1/18446744073709551616", "1/9223372036854775808");
}

test "an exact number and an inexact number give an inexact number" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .add, "1", "0.5", "1.5");
    try expectOp(&h, .add, "0.5", "1/2", "1.0");
    try expectOp(&h, .mul, "18446744073709551616", "0.5", "9223372036854776000.0");
    try expectOp(&h, .sub, "1/3", "0.5", "-0.16666666666666669");
    try expectOp(&h, .div, "1", "0.5", "2.0");
    try expectOp(&h, .div, "1", "0.0", "+inf.0");
    try expectOp(&h, .div, "-1", "0.0", "-inf.0");
    try expectOp(&h, .div, "0.0", "0.0", "+nan.0");
    try expectOp(&h, .mul, "0", "+inf.0", "+nan.0");
    try expectOp(&h, .mul, "0", "1.5", "0.0");
    try expectOp(&h, .add, "+inf.0", "-inf.0", "+nan.0");
    try expectOp(&h, .add, "9007199254740993", "0.0", "9007199254740992.0");
}

test "a zero divisor that is exact is an error, whatever the dividend" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][]const u8{ "1", "0", "1/2", "1.5", "0.0", "+inf.0", "18446744073709551616" }) |dividend| {
        try testing.expectError(error.DivisionByZero, apply(&h, .div, try read(&h, dividend), .fromFixnum(0)));
    }
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "negate keeps the sign of an inexact zero" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "0.0", "-0.0" },
        .{ "-0.0", "0.0" },
        .{ "5", "-5" },
        .{ "-9223372036854775808", "9223372036854775808" },
        .{ "9223372036854775808", "-9223372036854775808" },
        .{ "1/2", "-1/2" },
        .{ "0", "0" },
    }) |case| {
        const got = try negate(&h, try read(&h, case[0]));
        const text = try show(got);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
}

test "comparing exact numbers" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOrder(&h, "1", "2", .lt);
    try expectOrder(&h, "2", "1", .gt);
    try expectOrder(&h, "2", "2", .eq);
    try expectOrder(&h, "18446744073709551616", "18446744073709551617", .lt);
    try expectOrder(&h, "-18446744073709551616", "9223372036854775807", .lt);
    try expectOrder(&h, "9223372036854775808", "9223372036854775807", .gt);
    try expectOrder(&h, "1/3", "1/2", .lt);
    try expectOrder(&h, "-1/3", "-1/2", .gt);
    try expectOrder(&h, "1/2", "1", .lt);
    try expectOrder(&h, "3/2", "1", .gt);
    try expectOrder(&h, "18446744073709551616", "37/2", .gt);
    try expectOrder(&h, "1/3", "1/3", .eq);
}

test "comparing exactly across exactness, so that = is transitive" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    // 2^53 + 1 は f64 で表せない。f64 に寄せて比べると、これらが等しくなる。
    try expectOrder(&h, "9007199254740993", "9007199254740992.0", .gt);
    try expectOrder(&h, "9007199254740992.0", "9007199254740993", .lt);
    try expectOrder(&h, "9007199254740992", "9007199254740992.0", .eq);
    // 負の側の境界。-2^53 - 1 も、f64 に寄せると -2^53 と等しくなってしまう。
    try expectOrder(&h, "-9007199254740993", "-9007199254740992.0", .lt);
    try expectOrder(&h, "-9007199254740992.0", "-9007199254740993", .gt);
    try expectOrder(&h, "-9007199254740992", "-9007199254740992.0", .eq);
    try expectOrder(&h, "18446744073709551616", "1.8446744073709552e19", .eq);
    try expectOrder(&h, "18446744073709551617", "1.8446744073709552e19", .gt);
    try expectOrder(&h, "1/3", "0.3333333333333333", .gt);
    try expectOrder(&h, "1/2", "0.5", .eq);
    try expectOrder(&h, "-1/2", "-0.5", .eq);
    try expectOrder(&h, "0", "-0.0", .eq);
    try expectOrder(&h, "0.0", "-0.0", .eq);
    try expectOrder(&h, "1", "1.5", .lt);
    try expectOrder(&h, "-1", "-1.5", .gt);
}

test "comparing with infinities and NaN" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOrder(&h, "+inf.0", "18446744073709551616", .gt);
    try expectOrder(&h, "-inf.0", "-18446744073709551616", .lt);
    try expectOrder(&h, "18446744073709551616", "+inf.0", .lt);
    try expectOrder(&h, "1/2", "+inf.0", .lt);
    try expectOrder(&h, "5", "-inf.0", .gt);
    try expectOrder(&h, "+inf.0", "+inf.0", .eq);
    try expectOrder(&h, "+inf.0", "-inf.0", .gt);
    try expectOrder(&h, "+nan.0", "1", null);
    try expectOrder(&h, "1", "+nan.0", null);
    try expectOrder(&h, "+nan.0", "+nan.0", null);
    try expectOrder(&h, "+nan.0", "18446744073709551616", null);
    try expectOrder(&h, "1/2", "+nan.0", null);
}

fn expectEqual(h: *Heap, a: []const u8, b: []const u8, expected: bool) !void {
    const got = try numEqual(h, try read(h, a), try read(h, b));
    testing.expectEqual(expected, got) catch |e| {
        std.debug.print("(= {s} {s}): expected {any}, got {any}\n", .{ a, b, expected, got });
        return e;
    };
}

fn expectNegate(h: *Heap, a: []const u8, expected: []const u8) !void {
    const text = try show(try negate(h, try read(h, a)));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "complex numbers add and subtract part by part, and become real when the imaginary part is zero" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .add, "1+2i", "3+4i", "4+6i");
    try expectOp(&h, .sub, "1+2i", "3+4i", "-2-2i");
    try expectOp(&h, .add, "1+2i", "1-2i", "2");
    try expectOp(&h, .sub, "1+2i", "1+2i", "0");
    try expectOp(&h, .add, "1+2i", "3", "4+2i");
    try expectOp(&h, .add, "3", "1+2i", "4+2i");
    try expectOp(&h, .sub, "3", "1+2i", "2-2i");
    try expectOp(&h, .sub, "1+2i", "3", "-2+2i");
    try expectOp(&h, .add, "1/2+1/3i", "1/2-1/3i", "1");
    try expectOp(&h, .add, "18446744073709551616+i", "18446744073709551616-i", "36893488147419103232");
}

test "a complex number with an inexact part gives an inexact one, and an inexact zero part stays" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .add, "1+2i", "0.5", "1.5+2.0i");
    try expectOp(&h, .add, "1.5+2.5i", "1", "2.5+2.5i");
    try expectOp(&h, .sub, "1.5+2.5i", "1.5+2.5i", "0.0+0.0i");
    try expectOp(&h, .add, "1+2i", "0.5+0.5i", "1.5+2.5i");
    // 複素数でない側の虚部は演算に加えないので、虚部の -0.0 の符号が変わらない。
    try expectOp(&h, .add, "1.0-0.0i", "2", "3.0-0.0i");
    try expectOp(&h, .sub, "1.0-0.0i", "2", "-1.0-0.0i");
    try expectOp(&h, .sub, "2", "1.0+3.0i", "1.0-3.0i");
}

test "complex numbers multiply by the four products, and by a real number part by part" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .mul, "1+2i", "3+4i", "-5+10i");
    try expectOp(&h, .mul, "1+2i", "1-2i", "5");
    try expectOp(&h, .mul, "+i", "+i", "-1");
    try expectOp(&h, .mul, "1+2i", "2", "2+4i");
    try expectOp(&h, .mul, "2", "1+2i", "2+4i");
    try expectOp(&h, .mul, "1+2i", "0", "0");
    try expectOp(&h, .mul, "0", "1+2i", "0");
    try expectOp(&h, .mul, "1/2+1/3i", "6", "3+2i");
    try expectOp(&h, .mul, "1.5+2.5i", "2", "3.0+5.0i");
    try expectOp(&h, .mul, "18446744073709551616+i", "18446744073709551616-i", "340282366920938463463374607431768211457");
    // 実数を掛けるときは各部に掛けるので、無限大と 0 の積の `+nan.0` を作らない。
    try expectOp(&h, .mul, "+inf.0+1.0i", "2", "+inf.0+2.0i");
    try expectOp(&h, .mul, "2", "+inf.0+1.0i", "+inf.0+2.0i");
}

test "complex numbers divide by the conjugate, and by a real number part by part" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1+2i", "3+4i", "11/25+2/25i");
    try expectOp(&h, .div, "1", "+i", "-i");
    try expectOp(&h, .div, "+i", "+i", "1");
    try expectOp(&h, .div, "1+2i", "2", "1/2+i");
    try expectOp(&h, .div, "1+2i", "1+2i", "1");
    try expectOp(&h, .div, "5", "1+2i", "1-2i");
    try expectOp(&h, .div, "1.0+2.0i", "3.0+4.0i", "0.44+0.08i");
    try expectOp(&h, .div, "1.0+2.0i", "2", "0.5+1.0i");
}

test "dividing a complex number by an exact zero is an error, and by an inexact zero is not" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][]const u8{ "1+2i", "1.5+2.5i", "18446744073709551616+i" }) |dividend| {
        try testing.expectError(error.DivisionByZero, apply(&h, .div, try read(&h, dividend), .fromFixnum(0)));
    }
    try expectOp(&h, .div, "1.5+2.5i", "0.0", "+inf.0+inf.0i");
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "complex arithmetic gives +nan.0 where an exact zero part meets an infinity, and where it divides by a complex zero" {
    // 設計文書に記録した、R7RS が規定しない結果。実数との積の `(* 0 +inf.0)` と同じ扱いである。
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .mul, "+i", "+inf.0+1.0i", "+nan.0+inf.0i");
    try expectOp(&h, .div, "+inf.0", "+i", "+nan.0-inf.0i");
    try expectOp(&h, .div, "1+2i", "0.0+0.0i", "+nan.0+nan.0i");
}

test "dividing inexact complex numbers keeps the signs of the zeros, whichever part of the divisor is larger" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1.0+1.0i", "-1.0-1.0i", "-1.0+0.0i");
    try expectOp(&h, .div, "0.0+0.0i", "-1.0+1.0i", "0.0-0.0i");
    try expectOp(&h, .div, "-0.0-0.0i", "1.0+1.0i", "-0.0+0.0i");
    try expectOp(&h, .div, "2.0+4.0i", "-1.0-2.0i", "-2.0+0.0i");
    try expectOp(&h, .div, "0.0+0.0i", "-1.0+2.0i", "0.0-0.0i");
    try expectOp(&h, .div, "1.0+2.0i", "2.0+0.0i", "0.5+1.0i");
    try expectOp(&h, .div, "1.0+2.0i", "0.0+2.0i", "1.0-0.5i");
    try expectOp(&h, .div, "1.0+2.0i", "0.0-2.0i", "-1.0+0.5i");
}

test "a complex quotient with one exact side is the quotient of the flonums" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1.0+2.0i", "3+4i", "0.44+0.08i");
    try expectOp(&h, .div, "1+2i", "3.0+4.0i", "0.44+0.08i");
    try expectOp(&h, .div, "5.0", "1+2i", "1.0-2.0i");
    try expectOp(&h, .div, "5", "1.0+2.0i", "1.0-2.0i");
    try expectOp(&h, .div, "1.0+2.0i", "1/2+1/2i", "3.0+1.0i");
    // 正確な側も、2 の累乗でそろえる判定に入る。
    try expectOp(&h, .div, "1e200+1e200i", "#e1e200+1e200i", "1.0+0.0i");
    try expectOp(&h, .div, "#e1e200+1e200i", "1e200+1e200i", "1.0+0.0i");
}

/// Checks the quotient of two complex numbers with random parts, whose exponents are at most
/// `y_exponent` in the divisor, and at most `x_exponent` from it in the dividend, against the
/// quotient of their exact values.
///
/// 差は、商の大きい方の部分に対する比で見る。小さい方の部分は桁落ちで相対誤差が大きくなりうる。
fn expectNearExact(x_exponent: i32, y_exponent: i32, spread: i32, rounds: usize) !void {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0015);
    const rand = prng.random();
    for (0..rounds) |_| {
        const base = rand.intRangeAtMost(i32, -y_exponent, y_exponent);
        const shift = rand.intRangeAtMost(i32, -x_exponent, x_exponent);
        var parts: [4]f64 = undefined;
        for (&parts, 0..) |*p, i| {
            const mantissa = (1.0 + rand.float(f64)) * @as(f64, if (rand.boolean()) 1 else -1);
            // 実部と虚部の大きさを離し、大きい方がどちらにもなるようにする。
            const down = rand.intRangeAtMost(i32, 0, spread);
            p.* = std.math.ldexp(mantissa, base + (if (i < 2) shift else 0) - (if (rand.boolean()) down else 0));
        }
        try expectQuotientNear(&h, parts);
    }
}

/// Checks `(parts[0] + parts[1] i) / (parts[2] + parts[3] i)` against the quotient of the exact
/// values.
fn expectQuotientNear(h: *Heap, parts: [4]f64) !void {
    const x = try number.makeRectangular(h, testing.allocator, .fromFlonum(parts[0]), .fromFlonum(parts[1]));
    const y = try number.makeRectangular(h, testing.allocator, .fromFlonum(parts[2]), .fromFlonum(parts[3]));
    const got = partsOf(try apply(h, .div, x, y));
    const true_quotient = partsOf(try apply(h, .div, try toExact(h, x), try toExact(h, y)));
    const re = try number.toFlonum(testing.allocator, true_quotient.re);
    const im = try number.toFlonum(testing.allocator, true_quotient.im);
    const size = @max(@abs(re), @abs(im));
    const off = @max(@abs(got.re.asFlonum().? - re), @abs(got.im.asFlonum().? - im));
    errdefer std.debug.print("{any}: got {e} {e}, expected {e} {e}\n", .{ parts, got.re.asFlonum().?, got.im.asFlonum().?, re, im });
    try testing.expect(off <= 4 * std.math.floatEps(f64) * size);
}

test "an inexact complex quotient is near the exact one, for divisors of a moderate size" {
    try expectNearExact(100, 100, 40, 500);
}

test "an inexact complex quotient is near the exact one, for divisors whose square is out of the range" {
    try expectNearExact(100, 900, 40, 500);
}

test "a complex quotient that fits is finite, however large or small the divisor is" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1e200+1e200i", "1e200+1e200i", "1.0+0.0i");
    try expectOp(&h, .div, "1e-200+1e-200i", "1e-200+1e-200i", "1.0+0.0i");
    try expectOp(&h, .div, "1e-200", "-1e-200+1e-200i", "-0.5-0.5i");
    try expectOp(&h, .div, "1e308+1e308i", "1e308+1e308i", "1.0+0.0i");
    try expectOp(&h, .div, "1.7976931348623157e308-1.7976931348623157e308i", "1.7976931348623157e308+1.7976931348623157e308i", "0.0-1.0i");
}

test "the parts of a complex quotient are scaled only outside the range where the products are safe" {
    const scales = struct {
        fn scales(x: Complex, y: Complex) bool {
            return needsScaling(x, y, normOf(y));
        }
    }.scales;
    const at = struct {
        fn at(x: f64, y: f64) bool {
            // 大きい方の部分が、実部にあるときと虚部にあるときで同じである。
            const other = needsScaling(.init(0, -x), .init(0, -y), y * y);
            std.debug.assert(needsScaling(.init(-x, 0), .init(-y, 0), y * y) == other);
            return other;
        }
    }.at;
    const up = 1 + std.math.floatEps(f64);
    const down = 1 - std.math.floatEps(f64);
    // 除数の境目。積は範囲の中に置く。
    try testing.expect(!at(1, 0x1p512 * down));
    try testing.expect(at(1, 0x1p512));
    try testing.expect(!at(1, 0x1p-511));
    try testing.expect(at(1, 0x1p-511 * down));
    // 積の境目。除数は範囲の中に置く。
    try testing.expect(!at(std.math.floatMax(f64), 1));
    try testing.expect(at(std.math.floatMax(f64), up));
    try testing.expect(!at(0x1p-1022, 1));
    try testing.expect(at(0x1p-1022 * down, 1));
    // 分母は、渡した値で決める。
    try testing.expect(needsScaling(.init(1, 1), .init(1, 1), std.math.inf(f64)));
    // 項は1つずつ有限で、和だけがあふれるとき。順に、分母、実部の分子、虚部の分子である。
    try testing.expect(scales(.init(1, 1), .init(0x1.8p511, 0x1.8p511)));
    try testing.expect(scales(.init(0x1p1023, 0x1p1023), .init(1, 1)));
    try testing.expect(scales(.init(0x1p1023, 0x1p1023), .init(1, -1)));
    // 積そのものが、あふれるときと、0 に潰れるとき。
    try testing.expect(at(0x1p1000, 0x1p500));
    try testing.expect(at(0x1p-1000, 0x1p-400));
    // 0、無限大、NaN はそろえない。
    const inf = std.math.inf(f64);
    const nan = std.math.nan(f64);
    try testing.expect(!at(0, 0x1p600));
    try testing.expect(!at(0x1p600, 0));
    for ([_]f64{ inf, nan }) |special| {
        try testing.expect(!scales(.init(special, 1), .init(0x1p600, 1)));
        try testing.expect(!scales(.init(1, special), .init(0x1p600, 1)));
        try testing.expect(!scales(.init(1, 1), .init(special, 0x1p600)));
        try testing.expect(!scales(.init(1, 1), .init(0x1p600, special)));
    }
}

test "a complex quotient is near the exact one on both sides of each edge of the scaling" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    // 部分の大きさがそろった組を、境目の両側に置く。
    const edges = [_][2]f64{ .{ 1, 0x1p511 }, .{ 1, 0x1p-511 }, .{ 0x1p1022, 1 }, .{ 0x1p-1022, 1 }, .{ 0x1p512, 0x1p511 }, .{ 0x1p-511, 0x1p-511 } };
    for (edges) |edge| for ([_]f64{ 0.5, 0.9, 1, 1.1, 1.9, 2 }) |t| for ([_]f64{ 1, -1, 0.7 }) |s| {
        try expectQuotientNear(&h, .{ edge[0] * t, edge[0] * t * s, edge[1], edge[1] * 0.9 });
        try expectQuotientNear(&h, .{ edge[0], edge[0] * s, edge[1] * t, edge[1] * t });
    };
}

test "a complex quotient near the largest number" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectQuotientNear(&h, .{ 1e308, 1e308, 0.75, 0.75 });
    try expectQuotientNear(&h, .{ 1.7e308, -1.7e308, 1.5, 0.1 });
    // 商が範囲を超えるときは、無限大である。
    try expectOp(&h, .div, "1e308+1e308i", "0.1+0.1i", "+inf.0+0.0i");
    // 除数が非正規化数でも、商が範囲に収まれば求まる。
    try expectQuotientNear(&h, .{ 3e-320, 1e-300, 5e-324, 1.5e-310 });
}

test "a part of a complex quotient far smaller than the other is lost when the parts are scaled" {
    // 受け入れた制約である(docs/design/numerics-and-unicode.md)。実部の真の値は約 1e-180 である。
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const lost = partsOf(try apply(&h, .div, try read(&h, "0.0+1e300i"), try read(&h, "1e150+1e-180i")));
    try testing.expectEqual(0, lost.re.asFlonum().?);
    try testing.expect(@abs(lost.im.asFlonum().? / 1e150 - 1) < 1e-15);
    // この組はそろえないので、失われない。
    const kept = partsOf(try apply(&h, .div, try read(&h, "0.0+1e150i"), try read(&h, "1e100+1e-180i")));
    try testing.expect(@abs(kept.re.asFlonum().? / 1e-230 - 1) < 1e-15);
    // そろえない組でも、積が 0 に潰れれば失われる(真の値は約 1e-70)。
    try expectOp(&h, .div, "1e-200+1.0i", "1e-130+0.0i", "0.0+9.999999999999999e+129i");
}

test "a complex quotient whose steps do not overflow is not scaled, and its smaller part stays" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "0.1+5e307i", "1.0+0.0i", "0.1+5.0e+307i");
    try expectOp(&h, .div, "0.1+1.7976931348623157e308i", "1.0+0.0i", "0.1+1.7976931348623157e+308i");
    try expectOp(&h, .div, "0.1+1.7976931348623157e308i", "1+0.0i", "0.1+1.7976931348623157e+308i");
    try expectOp(&h, .div, "1e-154+1e155i", "5e-153+0.0i", "0.019999999999999997+2.0e+307i");
    try expectOp(&h, .div, "1e-20+5e307i", "1.0+0.0i", "1.0e-20+5.0e+307i");
    try expectOp(&h, .div, "1e-157+1e155i", "1e-146+0.0i", "1.0e-11+9.999999999999999e+300i");
    try expectOp(&h, .div, "1.0+1.0i", "#e1e-150+3e-150i", "4.0e+149-2.0000000000000003e+149i");
}

test "a complex quotient is scaled when only the rounded exact norm overflows" {
    // 除数の部分は正確で、`f64` で求めた `c^2+d^2` は有限だが、正確に求めて丸めると無限大になる。
    // そろえないと、商が 0 に潰れる。
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const tiny = try toExact(&h, .fromFlonum(6.838622501101396e136));
    const c = try apply(&h, .add, try toExact(&h, .fromFlonum(8.789369869415885e153)), tiny);
    const d = try apply(&h, .add, try toExact(&h, .fromFlonum(1.0125032878210113e154)), tiny);
    const norm = try apply(&h, .add, try apply(&h, .mul, c, c), try apply(&h, .mul, d, d));
    try testing.expect(std.math.isInf(try number.toFlonum(testing.allocator, norm)));
    const y = try number.makeRectangular(&h, testing.allocator, c, d);
    const parts: Complex = .init(try number.toFlonum(testing.allocator, c), try number.toFlonum(testing.allocator, d));
    try testing.expect(std.math.isFinite(normOf(parts)));
    const x = try read(&h, "3.977936491938767e-12-5.876037423081595e-12i");
    const got = partsOf(try apply(&h, .div, x, y));
    const want = divideScaled(.init(3.977936491938767e-12, -5.876037423081595e-12), parts);
    try testing.expectEqual(want.re, got.re.asFlonum().?);
    try testing.expectEqual(want.im, got.im.asFlonum().?);
    try testing.expect(got.re.asFlonum().? != 0 and got.im.asFlonum().? != 0);
}

test "scaling keeps the zeros with their signs, and takes the size from either part" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "1e-300+1e300i", "1e300+1e300i", "0.5+0.5i");
    try expectOp(&h, .div, "1e300+1e-300i", "1e300+1e300i", "0.5-0.5i");
    try expectOp(&h, .div, "1e150+1e150i", "1e-155+1e-155i", "1.0e+305+0.0i");
    try expectOp(&h, .div, "-0.0+1e300i", "1e300-0.0i", "-0.0+1.0i");
    try expectOp(&h, .div, "1e300-0.0i", "1e300+0.0i", "1.0-0.0i");
}

test "a quotient of exact complex numbers is exact, also where flonums would be scaled" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "#e1e200+1e200i", "#e1e200+1e200i", "1");
    try expectOp(&h, .div, "#e1e-200+1e-200i", "#e1e-200-1e-200i", "+i");
}

test "a complex quotient of a moderate size is the one the plain formula gives, to the last bit" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "10.0", "1.0+3.0i", "1.0-3.0i");
    try expectOp(&h, .div, "1.0+49.0i", "49.0-1.0i", "0.0+1.0i");
    // 小さい整数の商は、正確な商を丸めた値に等しい。
    var i: usize = 0;
    while (i < 7 * 7 * 7 * 7) : (i += 1) {
        const parts = [_]i64{ @intCast(i % 7), @intCast(i / 7 % 7), @intCast(i / 49 % 7), @intCast(i / 343) };
        if (parts[2] == 3 and parts[3] == 3) continue;
        var exact_parts: [4]Value = undefined;
        var float_parts: [4]Value = undefined;
        for (parts, 0..) |p, k| {
            exact_parts[k] = .fromFixnum(p - 3);
            float_parts[k] = .fromFlonum(@floatFromInt(p - 3));
        }
        const x = try number.makeRectangular(&h, testing.allocator, float_parts[0], float_parts[1]);
        const y = try number.makeRectangular(&h, testing.allocator, float_parts[2], float_parts[3]);
        const u = try number.makeRectangular(&h, testing.allocator, exact_parts[0], exact_parts[1]);
        const v = try number.makeRectangular(&h, testing.allocator, exact_parts[2], exact_parts[3]);
        const got = partsOf(try apply(&h, .div, x, y));
        const want = partsOf(try apply(&h, .div, u, v));
        try testing.expectEqual(try number.toFlonum(testing.allocator, want.re), got.re.asFlonum().?);
        try testing.expectEqual(try number.toFlonum(testing.allocator, want.im), got.im.asFlonum().?);
    }
}

test "a complex quotient with an infinite part" {
    // R7RS は規定しない。
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectOp(&h, .div, "+inf.0+1.0i", "1.0+1.0i", "+inf.0-inf.0i");
    try expectOp(&h, .div, "1.0+2.0i", "+inf.0+1.0i", "+nan.0+nan.0i");
    try expectOp(&h, .div, "0.0+inf.0i", "-2.0+5e-324i", "+inf.0-inf.0i");
    try expectOp(&h, .div, "1.0+2.0i", "+inf.0+inf.0i", "+nan.0+nan.0i");
    try expectOp(&h, .div, "+inf.0+1.0i", "0.0+0.0i", "+nan.0+nan.0i");
    try expectOp(&h, .div, "1.0+2.0i", "0.0+0.0i", "+nan.0+nan.0i");
    try expectOp(&h, .div, "1.0+2.0i", "+nan.0+1.0i", "+nan.0+nan.0i");
    try expectOp(&h, .div, "1.0+2.0i", "1.0+nan.0i", "+nan.0+nan.0i");
}

test "negating a complex number negates both parts, and keeps the sign of an inexact zero" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectNegate(&h, "1+2i", "-1-2i");
    try expectNegate(&h, "+i", "-i");
    try expectNegate(&h, "1.5-2.5i", "-1.5+2.5i");
    try expectNegate(&h, "1.0+0.0i", "-1.0-0.0i");
    try expectNegate(&h, "1/2+1/3i", "-1/2-1/3i");
    // 実部が不正確な 0 のときも符号を反転する(`0 - z` では 0.0 のままになる)。
    try expectNegate(&h, "0.0+1.0i", "-0.0-1.0i");
}

test "= on complex numbers compares both parts exactly" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectEqual(&h, "1+2i", "1+2i", true);
    try expectEqual(&h, "1+2i", "1+3i", false);
    try expectEqual(&h, "1+2i", "2+2i", false);
    try expectEqual(&h, "1+2i", "1", false);
    try expectEqual(&h, "1", "1+2i", false);
    try expectEqual(&h, "1+2i", "1.0+2.0i", true);
    try expectEqual(&h, "1.0+0.0i", "1.0", true);
    try expectEqual(&h, "1.0-0.0i", "1.0", true);
    try expectEqual(&h, "1", "1.0+0.0i", true);
    try expectEqual(&h, "+nan.0+1.0i", "+nan.0+1.0i", false);
    try expectEqual(&h, "1.0+nan.0i", "1.0+nan.0i", false);
    try expectEqual(&h, "1/2+1/3i", "0.5+0.3333333333333333i", false);
    try expectEqual(&h, "18446744073709551616+i", "18446744073709551616+i", true);
    try expectEqual(&h, "18446744073709551616+i", "18446744073709551617+i", false);
    // 実数どうしは `compare` と同じである。
    try expectEqual(&h, "1", "1.0", true);
    try expectEqual(&h, "+nan.0", "+nan.0", false);
    try expectEqual(&h, "9007199254740993", "9007199254740992.0", false);
}

test "the work area of a complex operation is given back" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const text = try googol(300);
    defer testing.allocator.free(text);
    const z = try apply(&h, .add, try read(&h, text), try read(&h, "+i"));
    const w = try read(&h, "1/3+1/7i");
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        _ = try apply(&h, .mul, z, z);
        _ = try apply(&h, .div, z, w);
        _ = try apply(&h, .add, z, w);
        _ = try negate(&h, z);
        _ = try numEqual(&h, z, w);
    }
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

fn expectUnary(h: *Heap, comptime f: anytype, input: []const u8, expected: []const u8) !void {
    const got = try f(h, try read(h, input));
    const text = try show(got);
    defer testing.allocator.free(text);
    testing.expectEqualStrings(expected, text) catch |e| {
        std.debug.print("{s}: expected {s}, got {s}\n", .{ input, expected, text });
        return e;
    };
}

fn roundWith(comptime mode: Rounding) fn (*Heap, Value) Error!Value {
    return struct {
        fn call(h: *Heap, v: Value) Error!Value {
            return roundNumber(h, mode, v);
        }
    }.call;
}

test "exact gives the exact value of a flonum, and of the parts of a complex number" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][2][]const u8{
        .{ "0.5", "1/2" },
        .{ "-1.5", "-3/2" },
        .{ "0.1", "3602879701896397/36028797018963968" },
        .{ "2.0", "2" },
        .{ "-0.0", "0" },
        .{ "1e20", "100000000000000000000" },
        .{ "9223372036854775808.0", "9223372036854775808" },
        .{ "-9223372036854775808.0", "-9223372036854775808" },
        .{ "1/3", "1/3" },
        .{ "18446744073709551616", "18446744073709551616" },
        .{ "1.5+2.5i", "3/2+5/2i" },
        .{ "1.0+0.0i", "1" },
        .{ "1+2i", "1+2i" },
    }) |case| try expectUnary(&h, toExact, case[0], case[1]);
    const big = try toExact(&h, try read(&h, "1e300"));
    try testing.expectEqual(value_mod.Kind.bignum, big.kind());
    const small = try toExact(&h, try read(&h, "4611686018427387904.0"));
    try testing.expectEqual(value_mod.Kind.fixnum, small.kind());
}

test "exact refuses an infinity and a NaN, in either part of a complex number" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][]const u8{ "+inf.0", "-inf.0", "+nan.0", "1.0+inf.0i", "+nan.0+1.0i" }) |text| {
        try testing.expectError(error.OutOfRange, toExact(&h, try read(&h, text)));
    }
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "inexact gives the nearest flonum, and an infinity for a number too large" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][2][]const u8{
        .{ "1/3", "0.3333333333333333" },
        .{ "5", "5.0" },
        .{ "-7", "-7.0" },
        .{ "9007199254740993", "9007199254740992.0" },
        .{ "9007199254740995", "9007199254740996.0" },
        .{ "18446744073709551616", "18446744073709552000.0" },
        .{ "0.5", "0.5" },
        .{ "1+2i", "1.0+2.0i" },
        .{ "1/2+1/4i", "0.5+0.25i" },
        .{ "1.5+2.5i", "1.5+2.5i" },
    }) |case| try expectUnary(&h, toInexact, case[0], case[1]);
    const text = try googol(400);
    defer testing.allocator.free(text);
    const huge = try toInexact(&h, try read(&h, text));
    try testing.expect(std.math.isInf(huge.asFlonum().?));
}

test "floor, ceiling and truncate of flonums and of ratios" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][4][]const u8{
        // 入力, floor, ceiling, truncate
        .{ "2.5", "2.0", "3.0", "2.0" },
        .{ "-2.5", "-3.0", "-2.0", "-2.0" },
        .{ "-0.5", "-1.0", "-0.0", "-0.0" },
        .{ "3.0", "3.0", "3.0", "3.0" },
        .{ "+inf.0", "+inf.0", "+inf.0", "+inf.0" },
        .{ "-inf.0", "-inf.0", "-inf.0", "-inf.0" },
        .{ "7/2", "3", "4", "3" },
        .{ "-7/2", "-4", "-3", "-3" },
        .{ "1/3", "0", "1", "0" },
        .{ "-1/3", "-1", "0", "0" },
        .{ "5", "5", "5", "5" },
        .{ "-18446744073709551616", "-18446744073709551616", "-18446744073709551616", "-18446744073709551616" },
        .{ "36893488147419103233/2", "18446744073709551616", "18446744073709551617", "18446744073709551616" },
        .{ "-36893488147419103233/2", "-18446744073709551617", "-18446744073709551616", "-18446744073709551616" },
    }) |case| {
        try expectUnary(&h, roundWith(.floor), case[0], case[1]);
        try expectUnary(&h, roundWith(.ceiling), case[0], case[2]);
        try expectUnary(&h, roundWith(.truncate), case[0], case[3]);
    }
    const nan = try roundNumber(&h, .round, try read(&h, "+nan.0"));
    try testing.expect(std.math.isNan(nan.asFlonum().?));
    // 結果が fixnum に収まれば fixnum である。
    const back = try roundNumber(&h, .floor, try read(&h, "9223372036854775809/2"));
    try testing.expectEqual(value_mod.Kind.fixnum, back.kind());
}

test "round goes to the even integer when two are as near" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const round = roundWith(.round);
    for ([_][2][]const u8{
        .{ "2.5", "2.0" },
        .{ "3.5", "4.0" },
        .{ "-2.5", "-2.0" },
        .{ "-3.5", "-4.0" },
        .{ "0.5", "0.0" },
        .{ "1.5", "2.0" },
        .{ "-0.5", "-0.0" },
        .{ "-0.4", "-0.0" },
        .{ "2.4999999999999996", "2.0" },
        .{ "2.5000000000000004", "3.0" },
        .{ "4503599627370497.0", "4503599627370497.0" },
        .{ "7/2", "4" },
        .{ "5/2", "2" },
        .{ "-7/2", "-4" },
        .{ "-5/2", "-2" },
        .{ "1/2", "0" },
        .{ "3/2", "2" },
        .{ "-1/2", "0" },
        .{ "1/3", "0" },
        .{ "2/3", "1" },
        .{ "-2/3", "-1" },
        .{ "-1/3", "0" },
        .{ "36893488147419103233/2", "18446744073709551616" },
        .{ "36893488147419103235/2", "18446744073709551618" },
        .{ "7", "7" },
    }) |case| try expectUnary(&h, round, case[0], case[1]);
}

test "numerator and denominator of a ratio, an integer and a flonum" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    for ([_][3][]const u8{
        .{ "6/4", "3", "2" },
        .{ "-3/2", "-3", "2" },
        .{ "5", "5", "1" },
        .{ "-18446744073709551616", "-18446744073709551616", "1" },
        .{ "1/18446744073709551616", "1", "18446744073709551616" },
        .{ "0.5", "1.0", "2.0" },
        .{ "-0.75", "-3.0", "4.0" },
        .{ "6.0", "6.0", "1.0" },
        .{ "0.0", "0.0", "1.0" },
    }) |case| {
        try expectUnary(&h, numeratorOf, case[0], case[1]);
        try expectUnary(&h, denominatorOf, case[0], case[2]);
    }
}

fn expectExtreme(h: *Heap, end: End, inputs: []const []const u8, expected: []const u8) !void {
    var values: [8]Value = undefined;
    for (inputs, 0..) |t, i| values[i] = try read(h, t);
    const text = try show(try extreme(h, end, values[0..inputs.len]));
    defer testing.allocator.free(text);
    testing.expectEqualStrings(expected, text) catch |e| {
        std.debug.print("{s} of {s}: expected {s}, got {s}\n", .{ @tagName(end), inputs[0], expected, text });
        return e;
    };
}

test "max and min compare exactly, and give an inexact result when an argument is inexact" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    try expectExtreme(&h, .max, &.{"5"}, "5");
    try expectExtreme(&h, .max, &.{ "1", "2", "3" }, "3");
    try expectExtreme(&h, .max, &.{ "3", "2", "1" }, "3");
    try expectExtreme(&h, .min, &.{ "3", "1", "2" }, "1");
    try expectExtreme(&h, .min, &.{ "1/2", "1/3" }, "1/3");
    try expectExtreme(&h, .max, &.{ "1/2", "1/3" }, "1/2");
    try expectExtreme(&h, .max, &.{ "1", "2.0" }, "2.0");
    try expectExtreme(&h, .max, &.{ "3", "2.0" }, "3.0");
    try expectExtreme(&h, .min, &.{ "1", "2.0" }, "1.0");
    try expectExtreme(&h, .min, &.{ "3", "2.0" }, "2.0");
    try expectExtreme(&h, .max, &.{ "18446744073709551616", "5" }, "18446744073709551616");
    try expectExtreme(&h, .max, &.{ "18446744073709551616", "1e30" }, "1.0e+30");
    try expectExtreme(&h, .max, &.{ "-inf.0", "-5" }, "-5.0");
    try expectExtreme(&h, .min, &.{ "+inf.0", "5" }, "5.0");
    // 正確な比較: 2^53 + 1 は 2^53.0 より大きい。
    // 引数がすべて正確で、2^53 を超えて近接する整数は、正確な値で比べる。
    try expectExtreme(&h, .max, &.{ "18446744073709551616", "18446744073709551617" }, "18446744073709551617");
    try expectExtreme(&h, .min, &.{ "18446744073709551617", "18446744073709551616" }, "18446744073709551616");
    try expectExtreme(&h, .max, &.{ "9007199254740993", "9007199254740992.0" }, "9007199254740992.0");
    try expectExtreme(&h, .min, &.{ "9007199254740993", "9007199254740994.0" }, "9007199254740992.0");
    // NaN は、どの位置でも結果を NaN にする。
    try expectExtreme(&h, .max, &.{ "1", "+nan.0", "3" }, "+nan.0");
    try expectExtreme(&h, .min, &.{ "+nan.0", "1" }, "+nan.0");
    try expectExtreme(&h, .max, &.{ "1", "2", "+nan.0" }, "+nan.0");
}

test "the predicates of the numeric tower" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const Row = struct { text: []const u8, exact: bool, real: bool, rational: bool, integer: bool, exact_integer: bool };
    for ([_]Row{
        .{ .text = "5", .exact = true, .real = true, .rational = true, .integer = true, .exact_integer = true },
        .{ .text = "18446744073709551616", .exact = true, .real = true, .rational = true, .integer = true, .exact_integer = true },
        .{ .text = "1/3", .exact = true, .real = true, .rational = true, .integer = false, .exact_integer = false },
        .{ .text = "2.0", .exact = false, .real = true, .rational = true, .integer = true, .exact_integer = false },
        .{ .text = "2.5", .exact = false, .real = true, .rational = true, .integer = false, .exact_integer = false },
        .{ .text = "-0.0", .exact = false, .real = true, .rational = true, .integer = true, .exact_integer = false },
        .{ .text = "1e300", .exact = false, .real = true, .rational = true, .integer = true, .exact_integer = false },
        .{ .text = "+inf.0", .exact = false, .real = true, .rational = false, .integer = false, .exact_integer = false },
        .{ .text = "-inf.0", .exact = false, .real = true, .rational = false, .integer = false, .exact_integer = false },
        .{ .text = "+nan.0", .exact = false, .real = true, .rational = false, .integer = false, .exact_integer = false },
        .{ .text = "1+2i", .exact = true, .real = false, .rational = false, .integer = false, .exact_integer = false },
        .{ .text = "1.5+2.5i", .exact = false, .real = false, .rational = false, .integer = false, .exact_integer = false },
        // R7RS 6.2.6: `(real? -2.5+0.0i)` は偽である。
        .{ .text = "-2.5+0.0i", .exact = false, .real = false, .rational = false, .integer = false, .exact_integer = false },
    }) |row| {
        const v = try read(&h, row.text);
        testing.expectEqual(row.exact, isExact(v)) catch |e| {
            std.debug.print("exact? {s}\n", .{row.text});
            return e;
        };
        try testing.expectEqual(row.real, isRealNumber(v));
        try testing.expectEqual(row.rational, isRationalNumber(v));
        try testing.expectEqual(row.integer, isIntegerNumber(v));
        try testing.expectEqual(row.exact_integer, isExactInteger(v));
    }
    // 数でない値は、どの述語でも偽である。
    try testing.expect(!isRealNumber(.unspecified_value));
    try testing.expect(!isRationalNumber(.fromBool(true)));
    try testing.expect(!isIntegerNumber(.empty_list_value));
    try testing.expect(!isExactInteger(.fromCharacter('a')));
}

fn googol(len: usize) ![]u8 {
    const s = try testing.allocator.alloc(u8, len + 1);
    @memset(s, '0');
    s[0] = '1';
    return s;
}

test "the work area is given back" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const text = try googol(400);
    defer testing.allocator.free(text);
    const big = try read(&h, text);
    const seven = try read(&h, "7");
    const third = try read(&h, "1/3");
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        _ = try apply(&h, .mul, big, big);
        _ = try apply(&h, .div, big, seven);
        _ = try apply(&h, .add, big, third);
        _ = try compare(&h, big, third);
        _ = try compare(&h, big, try read(&h, "1e300"));
    }
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "a limit that refuses the work area gives HeapLimit, and leaves nothing counted" {
    var h: Heap = .init(testing.allocator, .{ .limit = 64 * 1024 });
    defer h.deinit();
    const text = try googol(5000);
    defer testing.allocator.free(text);
    const big = try read(&h, text);
    // 積は、2倍の大きさのlimbsを要する。上限の残りに入らない大きさまで、くり返し掛ける。
    var x = big;
    var refused = false;
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        x = apply(&h, .mul, x, x) catch |e| {
            try testing.expectEqual(error.HeapLimit, e);
            refused = true;
            break;
        };
    }
    try testing.expect(refused);
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "a work area beyond the limit is refused even when the result is small" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const text = try googol(3000);
    defer testing.allocator.free(text);
    const a = try read(&h, text);
    const b = try read(&h, text);
    const ratio_text = try std.fmt.allocPrint(testing.allocator, "1/{s}", .{text});
    defer testing.allocator.free(ratio_text);
    const ratio = try read(&h, ratio_text);
    // 結果(0 と比較の答え)は小さいが、作業領域(limbs)は上限に入らない。
    h.options.limit = h.held() + 256;
    try testing.expectError(error.HeapLimit, apply(&h, .sub, a, b));
    try testing.expectError(error.HeapLimit, compare(&h, a, ratio));
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
    h.options.limit = heap_mod.default_limit;
    try expectOp(&h, .sub, text, text, "0");
    try testing.expectEqual(std.math.Order.gt, (try compare(&h, a, ratio)).?);
}

test "a backing allocator that fails is OutOfMemory, even after a refusal by the limit" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Heap = .init(failing.allocator(), .{});
    defer h.deinit();
    const text = try googol(3000);
    defer testing.allocator.free(text);
    const a = try read(&h, text);
    const b = try read(&h, text);
    // 数を読むのは、`fail_index` を決める前に済ませる(あとでは読むこと自体が失敗する)。
    const third = try read(&h, "1/3");
    h.options.limit = h.held() + 256;
    try testing.expectError(error.HeapLimit, apply(&h, .mul, a, b));
    h.options.limit = heap_mod.default_limit;
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, apply(&h, .mul, a, b));
    h.options.limit = h.held() + 256;
    try testing.expectError(error.HeapLimit, compare(&h, a, third));
    h.options.limit = heap_mod.default_limit;
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, compare(&h, a, third));
}

test "the work area of a complex operation is held to the limit, like a real one" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const text = try googol(3000);
    defer testing.allocator.free(text);
    // z = 10^3000 + 10^3000 i。
    const zt = try std.fmt.allocPrint(testing.allocator, "{s}+{s}i", .{ text, text });
    defer testing.allocator.free(zt);
    const z = try read(&h, zt);
    // 実部が 10^3000、虚部が 1/3 の数と、実部が 1/10^3000 の数。実部の比較に、作業領域が要る。
    const at = try std.fmt.allocPrint(testing.allocator, "{s}+1/3i", .{text});
    defer testing.allocator.free(at);
    const bt = try std.fmt.allocPrint(testing.allocator, "1/{s}+1/3i", .{text});
    defer testing.allocator.free(bt);
    const a = try read(&h, at);
    const b = try read(&h, bt);
    // 実数の逆数を掛ける。結果(1+i)は小さいが、各部の積と約分の一時領域(限界値列)は大きい。
    const inv_text = try std.fmt.allocPrint(testing.allocator, "1/{s}", .{text});
    defer testing.allocator.free(inv_text);
    const inv = try read(&h, inv_text);
    h.options.limit = h.held() + 256;
    try testing.expectError(error.HeapLimit, apply(&h, .mul, z, inv));
    try testing.expectError(error.HeapLimit, numEqual(&h, a, b));
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
    h.options.limit = heap_mod.default_limit;
    const product = try apply(&h, .mul, z, inv);
    const shown = try show(product);
    defer testing.allocator.free(shown);
    try testing.expectEqualStrings("1+i", shown);
    try testing.expect(!(try numEqual(&h, a, b)));
}
