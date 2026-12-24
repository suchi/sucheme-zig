//! Powers, integer square roots and rationalization of the real numbers
//! (docs/design/numerics-and-unicode.md の「べき乗と平方根と rationalize」).
//!
//! 計算は `ops.zig` の演算と `bigint.zig` の上に書く。作業領域は `ops.counted` が `Heap.Charged`
//! から取り、演算の間だけヒープの上限に照らす。引数は数で、型の検査は呼び出し側
//! (`src/prim/number.zig`)が行う。

const std = @import("std");
const value_mod = @import("../value.zig");
const heap_mod = @import("../heap.zig");
const bigint = @import("bigint.zig");
const number = @import("number.zig");
const ops = @import("ops.zig");
const complex = @import("complex.zig");
const tier = @import("../tier.zig");

const Value = value_mod.Value;
const Heap = heap_mod.Heap;
const Const = bigint.Const;
const Managed = bigint.Managed;

/// `WrongType` is an argument of a kind the operation does not take, such as a complex
/// exponent that is not an integer.
pub const Error = ops.Error || error{WrongType};

/// `(expt z1 z2)`: `z1` raised to the power `z2` (R7RS 6.2.6).
///
/// 指数が正確な整数のときは、底の種類によらず計算する。正確な底はべき乗を正確な数で、
/// flonum の底は `std.math.pow` で、複素数の底は2乗の繰り返しで求める。指数が正確な0なら、
/// 底が flonum の 0.0(`-0.0` を含む)のときだけ不正確な 1.0、そうでなければ正確な 1 である(R7RS 6.2.6)。
/// 複素数の `0.0+0.0i` は特例に含めず、正確な 1 を返す。
///
/// 指数が有理数か flonum なら、底の実数を flonum にして `std.math.pow` で計算する(結果は
/// 不正確な数)。負の底と整数でない指数は、極形式で複素数になる。複素数の指数と、複素数の
/// 底に対する整数でない指数は、`exp(z2 log z1)` で計算する(`complex.expt`)。
///
/// 結果が上限を超える正確なべき乗は、`HeapLimit` である。確保の前に大きさを見積もるので、
/// `(expt 2 (expt 10 12))` で長い計算を続けない。断るのはメモリの上限だけで、上限に収まる
/// 範囲の時間は、結果の桁数の約2乗で伸びる(docs/design/open-questions.md)。
pub fn expt(h: *Heap, base: Value, exponent: Value) Error!Value {
    std.debug.assert(number.isNumber(base) and number.isNumber(exponent));
    if (exponent.asFixnum()) |n| if (n == 0) {
        // 0.0 の 0 乗は不正確な 1.0 である(R7RS 6.2.6 の 0.0^z は、不正確な結果で 0^z と同様)。
        if (base.asFlonum()) |x| if (x == 0) return .fromFlonum(1.0);
        return .fromFixnum(1);
    };
    if (exponent.kind() == .compnum) return complex.expt(h, base, exponent);
    if (ops.isExactInteger(exponent)) return exptInteger(h, base, exponent);
    if (base.kind() == .compnum) return exptComplexByFloat(h, base, exponent);
    return ops.counted(Value, exptRealWork, h, .{ base, exponent });
}

fn exptInteger(h: *Heap, base: Value, exponent: Value) Error!Value {
    if (base.asFlonum()) |x| {
        const y = (try ops.toInexact(h, exponent)).asFlonum().?;
        return .fromFlonum(std.math.pow(f64, x, y));
    }
    const negative = isNegativeInteger(exponent);
    if (base.kind() == .compnum) {
        const n = exponent.asFixnum() orelse return error.OutOfRange;
        return exptComplex(h, base, n);
    }
    if (isZero(base)) return if (negative) error.DivisionByZero else base;
    if (base.asFixnum()) |b| {
        if (b == 1) return base;
        if (b == -1) return .fromFixnum(if (isOddInteger(exponent)) -1 else 1);
    }
    const magnitude: u64 = if (exponent.asFixnum()) |n|
        @abs(n)
    else
        exponent.asBignum().?.toConst().abs().toInt(u64) catch return error.HeapLimit;
    return ops.counted(Value, exptExactWork, h, .{ base, magnitude, negative });
}

fn exptExactWork(h: *Heap, gpa: std.mem.Allocator, base: Value, magnitude: u64, negative: bool) ops.Error!Value {
    var r: ops.Rational = undefined;
    r.set(base);
    // 見積りが null なら、指数が u32 を超え、結果は確保できる大きさではない。
    _ = bigint.limbsForPow(r.n, magnitude) orelse return error.HeapLimit;
    if (!r.integer) _ = bigint.limbsForPow(r.d, magnitude) orelse return error.HeapLimit;
    var n = try bigint.pow(gpa, r.n, magnitude);
    defer n.deinit();
    if (r.integer) {
        if (!negative) return number.fromInteger(h, n.toConst());
        return number.makeRatio(h, gpa, ops.one, n.toConst());
    }
    var d = try bigint.pow(gpa, r.d, magnitude);
    defer d.deinit();
    if (negative) return number.makeRatio(h, gpa, d.toConst(), n.toConst());
    return number.makeRatio(h, gpa, n.toConst(), d.toConst());
}

/// `base` to the power `n` by repeated squaring, for a complex `base`.
fn exptComplex(h: *Heap, base: Value, n: i64) Error!Value {
    var result: Value = .fromFixnum(1);
    var square = base;
    var k: u64 = @abs(n);
    while (k > 0) {
        if (k & 1 == 1) result = try ops.apply(h, .mul, result, square);
        k >>= 1;
        if (k > 0) square = try ops.apply(h, .mul, square, square);
    }
    if (n < 0) return ops.apply(h, .div, .fromFixnum(1), result);
    return result;
}

/// A complex `base` to a rational or inexact power: an integral flonum is taken by repeated
/// squaring, anything else by `exp` and `log`.
fn exptComplexByFloat(h: *Heap, base: Value, exponent: Value) Error!Value {
    const y = exponent.asFlonum() orelse return complex.expt(h, base, exponent);
    // NaN は `y != @floor(y)` で、無限大は絶対値の比較で、ここに入る前に外れる。
    if (y != @floor(y) or @abs(y) >= 9223372036854775808.0) return complex.expt(h, base, exponent);
    const power = try exptComplex(h, base, @intFromFloat(y));
    return ops.toInexact(h, power);
}

/// A real `base` to a rational or inexact power.
fn exptRealWork(h: *Heap, gpa: std.mem.Allocator, base: Value, exponent: Value) ops.Error!Value {
    const x = try number.toFlonum(gpa, base);
    const y = try number.toFlonum(gpa, exponent);
    if (std.math.isNan(y)) return .fromFlonum(y);
    if (isZero(base)) {
        // 0 の正の累乗は 0、負の累乗は正確な 0 による除算である。
        if (y < 0) return error.DivisionByZero;
        if (y == 0) return .fromFlonum(1.0);
        return if (ops.isExact(exponent)) base else .fromFlonum(0.0);
    }
    if (x < 0 and std.math.isFinite(y) and y != @floor(y)) {
        // 負の実数の整数でない累乗は、極形式 |x|^y (cos(pi y) + i sin(pi y)) の複素数である。
        const magnitude = std.math.pow(f64, -x, y);
        const angle = std.math.pi * y;
        return number.makeRectangular(h, gpa, .fromFlonum(magnitude * @cos(angle)), .fromFlonum(magnitude * @sin(angle)));
    }
    return .fromFlonum(std.math.pow(f64, x, y));
}

fn isZero(v: Value) bool {
    return if (v.asFixnum()) |n| n == 0 else false;
}

fn isNegativeInteger(v: Value) bool {
    if (v.asFixnum()) |n| return n < 0;
    return !v.asBignum().?.toConst().positive;
}

fn isOddInteger(v: Value) bool {
    if (v.asFixnum()) |n| return n & 1 == 1;
    return v.asBignum().?.toConst().limbs[0] & 1 == 1;
}

/// The integer square root of the exact integer `n`, which is not negative: the largest `s`
/// with `s * s <= n` (R7RS 6.2.6 `exact-integer-sqrt`, whose second value is `n - s * s`).
pub fn integerSqrt(h: *Heap, n: Value) Error!Value {
    std.debug.assert(ops.isExactInteger(n));
    std.debug.assert(!isNegativeInteger(n));
    if (n.asFixnum()) |small| return .fromFixnum(smallSqrt(@intCast(small)));
    return ops.counted(Value, integerSqrtWork, h, .{n});
}

/// The integer square root of a number of 63 bits or fewer.
fn smallSqrt(n: u64) i64 {
    var s: u64 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))));
    // 浮動小数点の平方根は、平方数の1つ手前の数で、根を1だけ大きく返しうる
    // (9223372030926249000 は 3037000498 の2乗を超えるが、`f64` に丸めると 3037000499 の2乗になる)。
    // 小さく返すことは、63ビット以下の数では起きない(平方数が `f64` に丸められても、
    // 平方根の丸めが根に戻す)。
    while (@as(u128, s) * s > n) s -= 1;
    return @intCast(s);
}

fn integerSqrtWork(h: *Heap, gpa: std.mem.Allocator, n: Value) ops.Error!Value {
    var root = try bigint.sqrt(gpa, n.asBignum().?.toConst());
    defer root.deinit();
    return number.fromInteger(h, root.toConst());
}

/// `(rationalize x y)`: the simplest rational number that differs from `x` by no more than `y`
/// (R7RS 6.2.6).
///
/// 「最も単純」は、分母が最小で、同じ分母なら分子の絶対値が最小の有理数である。`x - |y|` から
/// `x + |y|` までの区間の連分数展開で求める。区間が0をまたぐなら 0 である。引数に flonum が
/// あれば、正確に計算して結果を flonum にする。`y` が無限大なら、`x` が有限のとき 0.0 で、
/// `x` も無限大なら NaN である。`x` が無限大で `y` が有限なら `x` で、NaN があれば NaN である
/// (原文は規定しない)。
pub fn rationalize(h: *Heap, x: Value, y: Value) Error!Value {
    const inexact = x.asFlonum() != null or y.asFlonum() != null;
    if (inexact) {
        const fx = x.asFlonum();
        const fy = y.asFlonum();
        if ((fx != null and std.math.isNan(fx.?)) or (fy != null and std.math.isNan(fy.?))) return .fromFlonum(std.math.nan(f64));
        if (fy != null and std.math.isInf(fy.?)) {
            if (fx != null and std.math.isInf(fx.?)) return .fromFlonum(std.math.nan(f64));
            return .fromFlonum(0.0);
        }
        if (fx != null and std.math.isInf(fx.?)) return x;
    }
    const exact_x = try ops.toExact(h, x);
    var exact_y = try ops.toExact(h, y);
    if ((try ops.compare(h, exact_y, .fromFixnum(0))).? == .lt) exact_y = try ops.negate(h, exact_y);
    const lo = try ops.apply(h, .sub, exact_x, exact_y);
    const hi = try ops.apply(h, .add, exact_x, exact_y);
    const zero: Value = .fromFixnum(0);
    const result: Value = blk: {
        if ((try ops.compare(h, lo, zero)).? == .gt) break :blk try simplestBetween(h, lo, hi);
        if ((try ops.compare(h, hi, zero)).? == .lt) break :blk try ops.negate(h, try simplestBetween(h, try ops.negate(h, hi), try ops.negate(h, lo)));
        break :blk zero;
    };
    return if (inexact) ops.toInexact(h, result) else result;
}

/// The simplest rational number in the closed interval from `lo` to `hi`, `0 < lo <= hi`.
///
/// 両端を分子と分母の整数の組で持ち、ユークリッドの互除法と同じ形で連分数の項を1つずつ求め、
/// 項を得るたびに収束分数の漸化式を1歩進める。項ごとの約分(gcd)をせず、途中の値を `Value`
/// にもしない。再帰にしないのは、巨大な有理数の連分数が長く、再帰の深さが入力の大きさに比例
/// するためである。時間の上限ではない(上限に収まる範囲の時間は、桁数の約2乗で伸びる。
/// docs/design/open-questions.md)。
fn simplestBetween(h: *Heap, lo: Value, hi: Value) Error!Value {
    return ops.counted(Value, simplestBetweenWork, h, .{ lo, hi });
}

fn simplestBetweenWork(h: *Heap, gpa: std.mem.Allocator, lo: Value, hi: Value) ops.Error!Value {
    var r: ops.Rational = undefined;
    r.set(lo);
    var lo_n = try r.n.toManaged(gpa);
    defer lo_n.deinit();
    var lo_d = try r.d.toManaged(gpa);
    defer lo_d.deinit();
    r.set(hi);
    var hi_n = try r.n.toManaged(gpa);
    defer hi_n.deinit();
    var hi_d = try r.d.toManaged(gpa);
    defer hi_d.deinit();

    var p: Convergent = try .init(gpa, 0, 1);
    defer p.deinit();
    var q: Convergent = try .init(gpa, 1, 0);
    defer q.deinit();
    while (true) {
        var low = try bigint.divide(gpa, lo_n.toConst(), lo_d.toConst(), .floor);
        defer low.q.deinit();
        defer low.r.deinit();
        var high = try bigint.divide(gpa, hi_n.toConst(), hi_d.toConst(), .floor);
        defer high.q.deinit();
        defer high.r.deinit();
        const whole = low.r.eqlZero();
        const last = whole or !low.q.toConst().eql(high.q.toConst());
        if (last and !whole) {
            // 整数部が違うなら、下端の次の整数が区間に入る。
            const next = try bigint.add(gpa, low.q.toConst(), ops.one);
            low.q.deinit();
            low.q = next;
        }
        try p.step(gpa, low.q.toConst());
        try q.step(gpa, low.q.toConst());
        // Why: 収束分数は既約だが、比の値を作る関数は `number.makeRatio` に限る(number.zig の冒頭)
        // ので、最後に1回だけ約分が走る。
        if (last) return number.makeRatio(h, gpa, p.current.toConst(), q.current.toConst());
        // 区間が整数部を共有するなら、小数部の逆数の区間で続ける。逆数で両端が入れ替わる:
        // 次の下端は (上端の分母 / 上端の余り)、次の上端は (下端の分母 / 下端の余り) である。
        // 上端は下端以上で、下端は整数でないので、どちらの余りも正である。
        std.mem.swap(Managed, &lo_n, &hi_d);
        std.mem.swap(Managed, &hi_n, &lo_d);
        std.mem.swap(Managed, &lo_d, &high.r);
        std.mem.swap(Managed, &hi_d, &low.r);
    }
}

/// The numerators, or the denominators, of the last two convergents of a continued fraction:
/// each is the term times the one before it, plus the one before that.
const Convergent = struct {
    previous: Managed,
    current: Managed,

    fn init(gpa: std.mem.Allocator, previous: u1, current: u1) bigint.Error!Convergent {
        var first = try Managed.initSet(gpa, previous);
        errdefer first.deinit();
        return .{ .previous = first, .current = try Managed.initSet(gpa, current) };
    }

    fn deinit(self: *Convergent) void {
        self.previous.deinit();
        self.current.deinit();
    }

    fn step(self: *Convergent, gpa: std.mem.Allocator, term: Const) bigint.Error!void {
        var product = try bigint.mul(gpa, term, self.current.toConst());
        defer product.deinit();
        const next = try bigint.add(gpa, product.toConst(), self.previous.toConst());
        self.previous.deinit();
        self.previous = self.current;
        self.current = next;
    }
};

test {
    std.testing.refAllDecls(@This());
}

const testing = std.testing;

/// The fraction `n / d` of two fixnums.
fn fraction(h: *Heap, n: i64, d: i64) !Value {
    return ops.apply(h, .div, .fromFixnum(n), .fromFixnum(d));
}

/// Checks `(rationalize a/b c/d)` against a search over every denominator from 1 up.
///
/// `b` と `d` は正である。`a/b` 自身が区間に入るので、探す分母は `b` までで足りる。
fn expectSimplest(h: *Heap, a: i64, b: i64, c: i64, d: i64) !void {
    const distance: i64 = @intCast(@abs(c));
    const lo = a * d - distance * b;
    const hi = a * d + distance * b;
    var q: i64 = 1;
    const p = while (q <= b) : (q += 1) {
        // 分母 q の分子の範囲。絶対値が最小の分子を採る。
        const least = -@divFloor(-lo * q, b * d);
        const most = @divFloor(hi * q, b * d);
        if (least <= most) break if (least > 0) least else if (most < 0) most else 0;
    } else return error.NothingWithinTheDistance;
    errdefer std.debug.print("(rationalize {d}/{d} {d}/{d}): expected {d}/{d}\n", .{ a, b, c, d, p, q });
    const got = try rationalize(h, try fraction(h, a, b), try fraction(h, c, d));
    try testing.expect(try ops.numEqual(h, got, try fraction(h, p, q)));
    // 整数の結果は fixnum に正規化されている。
    try testing.expectEqual(if (q == 1) value_mod.Kind.fixnum else value_mod.Kind.ratnum, got.kind());
}

test "rationalize agrees with a search over the denominators for every small fraction and distance" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    // 負の x、負の y、0 の y、0 をまたぐ区間、端が整数の区間のすべてを含む。
    var b: i64 = 1;
    while (b <= 7) : (b += 1) {
        var a: i64 = -15;
        while (a <= 15) : (a += 1) {
            var d: i64 = 1;
            while (d <= 5) : (d += 1) {
                var c: i64 = -3;
                while (c <= 3) : (c += 1) try expectSimplest(&h, a, b, c, d);
            }
        }
    }
}

test "rationalize agrees with a search over the denominators for long continued fractions" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    var prng: std.Random.DefaultPrng = .init(0x4c4c_0014);
    const rand = prng.random();
    for (0..1000) |_| {
        const b = rand.intRangeAtMost(i64, 1, 1000);
        const a = rand.intRangeAtMost(i64, -5000, 5000);
        const c = rand.intRangeAtMost(i64, -3, 3);
        try expectSimplest(&h, a, b, c, rand.intRangeAtMost(i64, 1, 1_000_000));
    }
}

/// The ratio of the Fibonacci numbers `F(n + 1) / F(n)`, whose continued fraction is `n - 1`
/// terms, all 1 but the last, which is 2, and the distance `1 / (3 F(n)^2)`, within which
/// nothing is simpler.
const Golden = struct {
    x: Value,
    y: Value,

    fn init(h: *Heap, n: usize) !Golden {
        var low: Value = .fromFixnum(1);
        var high: Value = .fromFixnum(1);
        for (1..n) |_| {
            const next = try ops.apply(h, .add, low, high);
            low = high;
            high = next;
        }
        const square = try ops.apply(h, .mul, low, low);
        return .{
            .x = try ops.apply(h, .div, high, low),
            .y = try ops.apply(h, .div, .fromFixnum(1), try ops.apply(h, .mul, .fromFixnum(3), square)),
        };
    }
};

/// `F(n + 1) / F(n)` comes back unchanged, and a wider distance gives an earlier ratio of the
/// sequence, on both sides of zero.
fn goldenChecks(n: usize) !void {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const golden: Golden = try .init(&h, n);
    try testing.expect(try ops.numEqual(&h, golden.x, try rationalize(&h, golden.x, golden.y)));
    try testing.expect(try ops.numEqual(&h, golden.x, try rationalize(&h, golden.x, .fromFixnum(0))));
    const minus = try ops.negate(&h, golden.x);
    try testing.expect(try ops.numEqual(&h, minus, try rationalize(&h, minus, golden.y)));
    // 途中の比 F(m + 1) / F(m) は、その距離の中で最も単純である。x との差は 1 / F(m)^2 より小さい。
    const part: Golden = try .init(&h, n / 2);
    const between = try ops.apply(&h, .sub, golden.x, part.x);
    try testing.expect(try ops.numEqual(&h, part.x, try rationalize(&h, golden.x, between)));
}

test "rationalize of a ratio of Fibonacci numbers, at a small scale" {
    try goldenChecks(60);
    try goldenChecks(301);
}

test "rationalize of a ratio of Fibonacci numbers, at a large scale" {
    try tier.slow();
    try goldenChecks(6000);
    try goldenChecks(20_001);
}

test "rationalize makes no number on the heap for the terms, and gives its work area back" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const golden: Golden = try .init(&h, 300);
    // 項ごとに数をヒープに作ると、299 項でこの上限を超える。
    h.options.limit = h.held() + 16 * 1024;
    try testing.expect(try ops.numEqual(&h, golden.x, try rationalize(&h, golden.x, golden.y)));
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "a limit that refuses the work area of rationalize gives HeapLimit, wherever it refuses" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const golden: Golden = try .init(&h, 100);
    var refused: usize = 0;
    var room: usize = 0;
    while (true) : (room += 64) {
        h.options.limit = h.held() + room;
        const got = rationalize(&h, golden.x, golden.y) catch |e| {
            try testing.expectEqual(error.HeapLimit, e);
            try testing.expectEqual(0, h.external);
            try testing.expect(!h.external_enforced);
            refused += 1;
            continue;
        };
        h.options.limit = heap_mod.default_limit;
        try testing.expect(try ops.numEqual(&h, golden.x, got));
        break;
    }
    try testing.expect(refused > 1);
}

test "the work area of the continued fraction itself is held to the limit" {
    var h: Heap = .init(testing.allocator, .{});
    defer h.deinit();
    const golden: Golden = try .init(&h, 1000);
    // Why: `rationalize` を通すと、区間の両端を作る演算のほうが大きな作業領域を取り、先に
    // 断られる。連分数の計算の計上を外しても気づけないので、両端を作ってから直接呼ぶ。
    const lo = try ops.apply(&h, .sub, golden.x, golden.y);
    const hi = try ops.apply(&h, .add, golden.x, golden.y);
    const before = h.held();
    try testing.expect(try ops.numEqual(&h, golden.x, try simplestBetween(&h, lo, hi)));
    // 結果の数はちょうど収まり、作業領域は収まらない上限にする。結果も収まらない上限では、
    // 結果を置くところで断られて、作業領域の計上を見たことにならない。
    h.options.limit = h.held() + (h.held() - before);
    try testing.expectError(error.HeapLimit, simplestBetween(&h, lo, hi));
    try testing.expectEqual(0, h.external);
    try testing.expect(!h.external_enforced);
}

test "an allocation that fails anywhere in rationalize is OutOfMemory, and leaves nothing behind" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var h: Heap = .init(failing.allocator(), .{});
    defer h.deinit();
    const golden: Golden = try .init(&h, 20);
    var failed: usize = 0;
    while (true) : (failed += 1) {
        failing.fail_index = failing.alloc_index + failed;
        const got = rationalize(&h, golden.x, golden.y) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expectEqual(0, h.external);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(try ops.numEqual(&h, golden.x, got));
        break;
    }
    // 19 項の1項ごとに、2回以上は確保する。
    try testing.expect(failed > 20);
}
