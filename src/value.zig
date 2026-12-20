//! The Scheme value.
//!
//! タグ付き共用体である(ADR-0002)。種別の全体は docs/design/runtime.md の表に
//! あり、各種別は、それを最初に作るスライスで加わる。スライス 1a は固定長の整数、
//! 1b は未規定値、1c は真偽値・空リスト・シンボル・ペア、1d は2種類の手続きを持ち、
//! 1e は未定義の変数の目印を加える。スライス 1f は条件オブジェクトと、コア IR と
//! 継続のレイアウトを加える。この2つは値ではないが、同じようにたどられる。
//! スライス 1g は、ペア・クロージャ・フレーム・継続フレーム・引数リストを GC ヒープ
//! (src/heap.zig)に置く。スライス 1h は文字・文字列・ベクタを加える。スライス 2b は
//! 条件オブジェクトを GC ヒープに移す。スライス 2i は、展開器の構文環境(値ではない
//! が GC ヒープにある)を加え、スライス 2j は大域変数の束縛セル(同じく GC ヒープに
//! ある)を加える。スライス 2h は、レコードとレコード型を加える。スライス 2k は、
//! マクロのテンプレートが導入した識別子である別名と、マクロを加える。別名は値の変種
//! だが、展開器の中だけにあり、機械には届かない。スライス 2g は、パラメータを加える。
//! スライス 3f は、EOF の値(即値)と約束を加える。
//! GC がたどるものすべてのレイアウトをここで定義するので、それらをすべて知って
//! いなければならない場所は、このファイル1つである(docs/design/architecture.md)。
//!
//! このファイルの外のコードは、共用体のタグで switch しない。`kind` に問い合わせ、
//! アクセサ経由で読む。こうすると、表現を差し替え可能に保ったまま、`Kind` に対する
//! `switch` が、新しい種別を扱うべき箇所をすべて列挙してくれる。

const std = @import("std");
const SymbolId = @import("symbol.zig").SymbolId;
// ポインタ越しに名指すだけで、`Heap` のレイアウトには依存しない。
const Heap = @import("heap.zig").Heap;

pub const Value = union(enum) {
    fixnum: i64,
    boolean: bool,
    /// The empty list `()`.
    empty_list,
    symbol: SymbolId,
    /// A pair.
    /// GC ヒープにある。
    pair: *Pair,
    /// A procedure implemented in Zig.
    primitive: *const Primitive,
    /// A procedure made by `lambda`.
    closure: *Closure,
    /// What an expression with no useful value returns, such as `define`.
    /// 最上位の値としては REPL が出力しない(`Interpreter` の判定)。ペアやベクタの
    /// 要素になったときは、プリンタが `#<unspecified>` と書く。
    unspecified,
    /// What a local variable holds between the start of its body and its
    /// definition (R7RS 5.3.2 binds the names of a body as `letrec*` does).
    /// 変数がこれを保持している間に読むとエラーになるので、この目印が値として
    /// プログラムに届くことはない。
    uninitialized,
    /// What a Scheme error is: an object that says what went wrong (R7RS 6.11).
    /// GC ヒープにある。
    condition: *Condition,
    /// A character: a Unicode scalar value (R7RS 6.6), so never a surrogate.
    character: u21,
    /// A string.
    /// GC ヒープにある。
    string: *String,
    /// A vector.
    /// GC ヒープにある。
    vector: *Vector,
    /// A bytevector: a fixed-length sequence of bytes (R7RS 6.9).
    /// GC ヒープにある。
    bytevector: *Bytevector,
    /// An identifier that a macro's template put into its output (ADR-0019).
    /// GC ヒープにある。展開の途中だけに現れる。`quote` の中のものは定数にする時点で
    /// 元のシンボルに戻すので、機械には届かない。
    alias: *Alias,
    /// A record: an instance of a record type (R7RS 5.5).
    /// GC ヒープにある。
    record: *Record,
    /// A record type: what `%make-record-type` makes, and what the record
    /// primitives check a record against.
    /// GC ヒープにある。
    record_type: *RecordType,
    /// A continuation that `call/cc` captured (R7RS 6.10): a procedure that
    /// takes the computation back to where it was captured.
    /// GC ヒープにある。
    continuation: *Continuation,
    /// A parameter object that `make-parameter` made (R7RS 4.2.6): a procedure
    /// of no arguments that returns the value `parameterize` gave it.
    /// GC ヒープにある。
    parameter: *Parameter,
    /// What `values` returns when it is not given exactly one value: the values
    /// of a computation that has more or fewer than one (R7RS 6.10).
    /// GC ヒープにある。1個を要求しない継続(受け手など)だけが受け取り、それ以外の継続に
    /// 届くと誤りになるので、変数やデータに入ることはない(docs/design/runtime.md の複数値)。
    multiple_values: *MultipleValues,
    /// The end-of-file object that `eof-object` returns (R7RS 6.13.2): what the
    /// input procedures return when they have no more to read.
    /// 値そのものがすべてなので、どの EOF の値も同じである。
    eof,
    /// A promise that `make-promise` or `delay` made (R7RS 4.2.5): a computation
    /// that `force` runs once and remembers.
    /// GC ヒープにある。
    promise: *Promise,
    /// An inexact real number: an IEEE 754 double (R7RS 6.2.3).
    /// 即値である。`fixnum` と同じ大きさなので、値の大きさは変わらない。
    flonum: f64,
    /// An exact integer outside the range of a fixnum.
    /// GC ヒープにある。作るのは src/num/ の正規化だけである(段階4で入る)。
    bignum: *Bignum,
    /// An exact rational number that is not an integer.
    /// GC ヒープにある。作るのは src/num/ の正規化だけである(段階4で入る)。
    ratnum: *Ratnum,
    /// A complex number whose imaginary part is not an exact zero.
    /// GC ヒープにある。作るのは src/num/ の正規化だけである(段階4で入る)。
    compnum: *Compnum,
    /// A port: a source of input or a sink of output (R7RS 6.13).
    /// GC ヒープにある。
    port: *Port,
    environment: *Environment,

    /// The empty list.
    /// 同名の定数はバリアントと衝突するので、バリアントとは別の名前にしてある。
    pub const empty_list_value: Value = .empty_list;

    /// The unspecified value.
    /// 同じ理由で、バリアントとは別の名前にしてある。
    pub const unspecified_value: Value = .unspecified;

    /// The marker of a variable that is not defined yet.
    /// 同じ理由で、バリアントとは別の名前にしてある。
    pub const uninitialized_value: Value = .uninitialized;

    /// The end-of-file object.
    /// 同じ理由で、バリアントとは別の名前にしてある。
    pub const eof_value: Value = .eof;

    pub fn fromFixnum(n: i64) Value {
        return .{ .fixnum = n };
    }

    pub fn fromBool(b: bool) Value {
        return .{ .boolean = b };
    }

    pub fn fromSymbol(id: SymbolId) Value {
        return .{ .symbol = id };
    }

    pub fn fromPrimitive(p: *const Primitive) Value {
        return .{ .primitive = p };
    }

    pub fn fromClosure(c: *Closure) Value {
        return .{ .closure = c };
    }

    pub fn fromCondition(c: *Condition) Value {
        return .{ .condition = c };
    }

    /// The character `c`, which must be a scalar value (`isScalarValue`).
    pub fn fromCharacter(c: u21) Value {
        std.debug.assert(isScalarValue(c));
        return .{ .character = c };
    }

    pub fn fromString(s: *String) Value {
        return .{ .string = s };
    }

    pub fn fromVector(v: *Vector) Value {
        return .{ .vector = v };
    }

    pub fn fromBytevector(b: *Bytevector) Value {
        return .{ .bytevector = b };
    }

    pub fn fromAlias(a: *Alias) Value {
        return .{ .alias = a };
    }

    pub fn fromRecord(r: *Record) Value {
        return .{ .record = r };
    }

    pub fn fromRecordType(t: *RecordType) Value {
        return .{ .record_type = t };
    }

    pub fn fromContinuation(c: *Continuation) Value {
        return .{ .continuation = c };
    }

    pub fn fromParameter(p: *Parameter) Value {
        return .{ .parameter = p };
    }

    pub fn fromMultipleValues(m: *MultipleValues) Value {
        return .{ .multiple_values = m };
    }

    pub fn fromPromise(p: *Promise) Value {
        return .{ .promise = p };
    }

    pub fn fromFlonum(x: f64) Value {
        return .{ .flonum = x };
    }

    pub fn fromBignum(b: *Bignum) Value {
        return .{ .bignum = b };
    }

    pub fn fromRatnum(r: *Ratnum) Value {
        return .{ .ratnum = r };
    }

    pub fn fromCompnum(c: *Compnum) Value {
        return .{ .compnum = c };
    }

    pub fn fromPort(p: *Port) Value {
        return .{ .port = p };
    }

    pub fn fromEnvironment(e: *Environment) Value {
        return .{ .environment = e };
    }

    /// Whether the value refers to an object in the GC heap, which the collector
    /// has to be told about if the value is kept anywhere it cannot see.
    pub fn pointsIntoHeap(self: Value) bool {
        return switch (self) {
            .pair, .closure, .string, .vector, .bytevector, .condition, .alias, .record, .record_type, .continuation, .multiple_values, .parameter, .promise, .bignum, .ratnum, .compnum, .port, .environment => true,
            .fixnum, .boolean, .empty_list, .symbol, .primitive, .unspecified, .uninitialized, .character, .eof, .flonum => false,
        };
    }

    pub fn kind(self: Value) Kind {
        return switch (self) {
            .fixnum => .fixnum,
            .boolean => .boolean,
            .empty_list => .empty_list,
            .symbol => .symbol,
            .pair => .pair,
            .primitive => .primitive,
            .closure => .closure,
            .unspecified => .unspecified,
            .uninitialized => .uninitialized,
            .condition => .condition,
            .character => .character,
            .string => .string,
            .vector => .vector,
            .bytevector => .bytevector,
            .alias => .alias,
            .record => .record,
            .record_type => .record_type,
            .continuation => .continuation,
            .parameter => .parameter,
            .multiple_values => .multiple_values,
            .eof => .eof,
            .promise => .promise,
            .flonum => .flonum,
            .bignum => .bignum,
            .ratnum => .ratnum,
            .compnum => .compnum,
            .port => .port,
            .environment => .environment,
        };
    }

    /// The integer, or null when the value is not a fixnum.
    pub fn asFixnum(self: Value) ?i64 {
        return switch (self) {
            .fixnum => |n| n,
            else => null,
        };
    }

    /// The symbol, or null when the value is not one.
    pub fn asSymbol(self: Value) ?SymbolId {
        return switch (self) {
            .symbol => |id| id,
            else => null,
        };
    }

    /// The pair, or null when the value is not one.
    pub fn asPair(self: Value) ?*Pair {
        return switch (self) {
            .pair => |p| p,
            else => null,
        };
    }

    /// The primitive, or null when the value is not one.
    pub fn asPrimitive(self: Value) ?*const Primitive {
        return switch (self) {
            .primitive => |p| p,
            else => null,
        };
    }

    /// The closure, or null when the value is not one.
    pub fn asClosure(self: Value) ?*Closure {
        return switch (self) {
            .closure => |c| c,
            else => null,
        };
    }

    /// The condition, or null when the value is not one.
    pub fn asCondition(self: Value) ?*Condition {
        return switch (self) {
            .condition => |c| c,
            else => null,
        };
    }

    /// The character, or null when the value is not one.
    pub fn asCharacter(self: Value) ?u21 {
        return switch (self) {
            .character => |c| c,
            else => null,
        };
    }

    /// The string, or null when the value is not one.
    pub fn asString(self: Value) ?*String {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    /// The vector, or null when the value is not one.
    pub fn asVector(self: Value) ?*Vector {
        return switch (self) {
            .vector => |v| v,
            else => null,
        };
    }

    /// The bytevector, or null when the value is not one.
    pub fn asBytevector(self: Value) ?*Bytevector {
        return switch (self) {
            .bytevector => |b| b,
            else => null,
        };
    }

    /// The alias, or null when the value is not one.
    pub fn asAlias(self: Value) ?*Alias {
        return switch (self) {
            .alias => |a| a,
            else => null,
        };
    }

    /// The record, or null when the value is not one.
    pub fn asRecord(self: Value) ?*Record {
        return switch (self) {
            .record => |r| r,
            else => null,
        };
    }

    /// The record type, or null when the value is not one.
    pub fn asRecordType(self: Value) ?*RecordType {
        return switch (self) {
            .record_type => |t| t,
            else => null,
        };
    }

    /// The continuation, or null when the value is not one.
    pub fn asContinuation(self: Value) ?*Continuation {
        return switch (self) {
            .continuation => |c| c,
            else => null,
        };
    }

    /// The parameter object, or null when the value is not one.
    pub fn asParameter(self: Value) ?*Parameter {
        return switch (self) {
            .parameter => |p| p,
            else => null,
        };
    }

    /// The multiple values, or null when the value is not them.
    pub fn asMultipleValues(self: Value) ?*MultipleValues {
        return switch (self) {
            .multiple_values => |m| m,
            else => null,
        };
    }

    /// The promise, or null when the value is not one.
    pub fn asPromise(self: Value) ?*Promise {
        return switch (self) {
            .promise => |p| p,
            else => null,
        };
    }

    /// The double, or null when the value is not a flonum.
    pub fn asFlonum(self: Value) ?f64 {
        return switch (self) {
            .flonum => |x| x,
            else => null,
        };
    }

    /// The bignum, or null when the value is not one.
    pub fn asBignum(self: Value) ?*Bignum {
        return switch (self) {
            .bignum => |b| b,
            else => null,
        };
    }

    /// The ratnum, or null when the value is not one.
    pub fn asRatnum(self: Value) ?*Ratnum {
        return switch (self) {
            .ratnum => |r| r,
            else => null,
        };
    }

    /// The compnum, or null when the value is not one.
    pub fn asCompnum(self: Value) ?*Compnum {
        return switch (self) {
            .compnum => |c| c,
            else => null,
        };
    }

    /// The port, or null when the value is not one.
    pub fn asPort(self: Value) ?*Port {
        return switch (self) {
            .port => |p| p,
            else => null,
        };
    }

    /// The environment specifier, or null when the value is not one.
    pub fn asEnvironment(self: Value) ?*Environment {
        return switch (self) {
            .environment => |e| e,
            else => null,
        };
    }

    /// Whether a conditional takes the consequent.
    /// `#f` 以外のすべての値は真で、空リストと 0 も含む(R7RS 6.3)。
    pub fn isTrue(self: Value) bool {
        return switch (self) {
            .boolean => |b| b,
            else => true,
        };
    }

    /// Whether `a` and `b` are the same value in the sense of `eqv?` (R7RS 6.1).
    /// 整数・真偽値・空リスト・シンボル・文字は値で比べ、ペア・文字列・ベクタ・手続き
    /// は同じオブジェクトかで比べる。種別が違えば偽である。内容が同じ別々のペアや
    /// 文字列は偽で、それを比べるのは `equal?` である。値の表現を隠すため、この
    /// ファイルの外は共用体のタグを見ずにこれを使う。
    ///
    /// 空の文字列と空のベクタは、R7RS が未規定とするので、同一性で比べる。
    pub fn isEqv(a: Value, b: Value) bool {
        return switch (a) {
            .fixnum => |x| b.asFixnum() == x,
            .boolean => |x| switch (b) {
                .boolean => |y| x == y,
                else => false,
            },
            .empty_list => b.kind() == .empty_list,
            .symbol => |x| b.asSymbol() == x,
            .character => |x| b.asCharacter() == x,
            .unspecified => b.kind() == .unspecified,
            .uninitialized => b.kind() == .uninitialized,
            .pair => |x| b.asPair() == x,
            .string => |x| b.asString() == x,
            .vector => |x| b.asVector() == x,
            .bytevector => |x| b.asBytevector() == x,
            .primitive => |x| b.asPrimitive() == x,
            .closure => |x| b.asClosure() == x,
            .condition => |x| b.asCondition() == x,
            .alias => |x| b.asAlias() == x,
            .record => |x| b.asRecord() == x,
            .record_type => |x| b.asRecordType() == x,
            .continuation => |x| b.asContinuation() == x,
            .parameter => |x| b.asParameter() == x,
            .multiple_values => |x| b.asMultipleValues() == x,
            .eof => b.kind() == .eof,
            .promise => |x| b.asPromise() == x,
            // ビット列で比べる。`(eqv? 0.0 -0.0)` は偽で、同じビット列の NaN は真になる
            // (R7RS 6.1 は NaN どうしを未規定とする)。
            .flonum => |x| if (b.asFlonum()) |y| @as(u64, @bitCast(x)) == @as(u64, @bitCast(y)) else false,
            // 正規化した数は、同じ値なら表現も同じである(bignum は fixnum の範囲に入らず、
            // ratnum の分母は1でなく互いに素、compnum の虚部は正確な0でない)。だから部分を
            // `eqv?` で比べれば足りる。正確さが違う部分(`1+2i` と `1.0+2i`)は、部分の
            // `eqv?` が偽にするので、数としても eqv? でない(R7RS 6.1)。
            .bignum => |x| if (b.asBignum()) |y| x == y or x.toConst().eql(y.toConst()) else false,
            .ratnum => |x| if (b.asRatnum()) |y| x == y or (x.numerator.isEqv(y.numerator) and x.denominator.isEqv(y.denominator)) else false,
            .compnum => |x| if (b.asCompnum()) |y| x == y or (x.real.isEqv(y.real) and x.imag.isEqv(y.imag)) else false,
            .port => |x| b.asPort() == x,
            .environment => |x| b.asEnvironment() == x,
        };
    }

    /// Whether `a` and `b` are the same value in the sense of `eq?` (R7RS 6.1).
    ///
    /// Why: R7RS 6.1 は、数と文字の `eq?` を実装依存とし、真を返してよいのは `eqv?` が
    /// 真のときだけとする。fixnum と flonum は即値なので値(flonum はビット列)で比べ、
    /// bignum、ratnum、compnum は同じオブジェクトかで比べる。中身が同じ別のオブジェクトは
    /// `eqv?` が真で `eq?` が偽になる(docs/plans/0018-phase4-numeric-tower-unicode.md の
    /// 合意を求める点の6)。
    pub fn isEq(a: Value, b: Value) bool {
        return switch (a) {
            .bignum => |x| b.asBignum() == x,
            .ratnum => |x| b.asRatnum() == x,
            .compnum => |x| b.asCompnum() == x,
            else => a.isEqv(b),
        };
    }
};

/// The object an error is: what kind of error, the message, and the objects
/// the message is about (R7RS 6.11).
/// GC ヒープにある(スライス 2b)。上限に達していても作れるよう、作る地点は送出の
/// ための予約領域から確保する(`Context.makeCondition`)。
pub const Condition = struct {
    kind: ConditionKind,
    /// A string.
    message: Value,
    /// A list, empty when the message is about nothing in particular.
    irritants: Value,

    /// The text of the message.
    pub fn messageText(self: *const Condition) []const u8 {
        return self.message.asString().?.bytes;
    }
};

/// Which of the predicates of R7RS 6.11 a condition answers to.
/// `error-object?` はすべてに真で、`read-error?` と `file-error?` はそれぞれ1つに真である。
pub const ConditionKind = enum { @"error", read, file };

pub const Pair = struct {
    car: Value,
    cdr: Value,
};

/// A string: its characters as UTF-8, which the creator guarantees is valid
/// (ADR-0008), and whether all of them are ASCII.
/// バイト列は、ヒープが所有し、計上するペイロードである。
pub const String = struct {
    bytes: []u8,
    /// Whether every character is ASCII, so that character `n` is byte `n`.
    /// 計算するのは、`Heap` の文字列を作る経路の末尾(`linkString`)と、内容を差し替える
    /// `replaceStringBytes` の2か所だけである。ここで既定値を持たないのは、計算し忘れた
    /// 作り方が、黙って誤った答えを返すのを避けるためである。同じ幅の文字に置き換える書き込み
    /// (ASCII を ASCII へ、同じ幅の非 ASCII へ)は、この印を変えない。印が変わるのは、文字の
    /// 幅が変わる書き込みで、それは必ず `replaceStringBytes` を通る。
    /// GC の走査にも、ヒープの計上にも関わらない(計上するのはバイト列の長さである)。
    is_ascii: bool,

    /// The number of characters, which is the number of bytes when they are all
    /// ASCII.
    /// ASCII だけなら定数時間で、そうでなければ UTF-8 の先頭バイトを数える。
    pub fn length(self: *const String) usize {
        if (self.is_ascii) return self.bytes.len;
        var count: usize = 0;
        for (self.bytes) |b| {
            // 後続バイト(0b10xxxxxx)は文字の途中なので数えない。
            if (b & 0xC0 != 0x80) count += 1;
        }
        return count;
    }

    /// Where the characters `start` up to `end` are in `bytes`: the offset of the first
    /// byte of character `start`, and the offset after character `end - 1`. `start` must
    /// not be more than `end`, and `end` not more than `length`.
    /// ASCII だけなら位置がそのままバイトの位置で、そうでなければ先頭から走査する。
    /// `start` が `end` に等しければ、同じ位置を2つ返す。`end` が `length` に等しければ、
    /// 終わりは `bytes.len` である。
    pub fn byteSpan(self: *const String, start: usize, end: usize) struct { from: usize, to: usize } {
        std.debug.assert(start <= end);
        if (self.is_ascii) {
            std.debug.assert(end <= self.bytes.len);
            return .{ .from = start, .to = end };
        }
        var from: usize = 0;
        var offset: usize = 0;
        var index: usize = 0;
        while (true) {
            if (index == start) from = offset;
            if (index == end) return .{ .from = from, .to = offset };
            // バイト列は妥当な UTF-8 なので、先頭バイトが幅を決める。
            offset += std.unicode.utf8ByteSequenceLength(self.bytes[offset]) catch unreachable;
            index += 1;
        }
    }

    /// The character at `index`, counted in characters, or null when `index` is
    /// not less than `length`.
    /// ASCII だけなら添字がそのままバイトの位置で、そうでなければ先頭から走査する。
    pub fn charAt(self: *const String, index: usize) ?u21 {
        if (self.is_ascii) {
            if (index >= self.bytes.len) return null;
            return self.bytes[index];
        }
        var it = std.unicode.Utf8View.initUnchecked(self.bytes).iterator();
        var skipped: usize = 0;
        while (skipped < index) : (skipped += 1) _ = it.nextCodepointSlice() orelse return null;
        return it.nextCodepoint();
    }
};

/// Whether every byte of `bytes` is ASCII.
/// 妥当な UTF-8 では、最上位ビットが立つバイトがあれば、ASCII でない文字がある。
pub fn allAscii(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

/// A vector: its elements in order.
/// 要素は、ヒープが所有し、計上するペイロードで、GC はそれをたどる。
pub const Vector = struct {
    items: []Value,
};

/// A bytevector: its bytes in order (R7RS 6.9).
/// バイト列は、ヒープが所有し、計上するペイロードで、GC はたどらない(ヒープオブジェクトを
/// 指さない)。文字列と違い、内容に条件がなく、書き込みは長さを変えない。
pub const Bytevector = struct {
    bytes: []u8,
};

/// A record type: its name, and how many fields its records have.
/// フィールドは添字で読み書きする。フィールドの名前から添字を求めるのは、段階3の
/// `define-record-type` の展開であり、型はフィールドの名前を持たない
/// (docs/plans/0014-phase2-core-language.md の 2h の節)。型の同一性はオブジェクトの
/// 同一性で、名前が同じでも別の型である。
pub const RecordType = struct {
    /// The name the type was made with, for the printer.
    name: SymbolId,
    field_count: u32,
};

/// A record: its type, and the values of its fields in order.
/// フィールドの値は、ヒープが所有し、計上するペイロードで、GC はそれをたどる。
/// 個数は型の `field_count` と等しい。
pub const Record = struct {
    record_type: *RecordType,
    fields: []Value,
};

/// The values of a computation that returns other than one value: what the
/// registers hold from `values` until a continuation takes them apart.
/// 個数は 0 か 2 以上である(1個の値は、それ自身で運ぶ)。要素は、ヒープが所有し、
/// 計上するペイロードで、GC はそれをたどる。
pub const MultipleValues = struct {
    items: []Value,
};

/// A digit of a bignum in base 2 to the power of its bit width.
pub const Limb = std.math.big.Limb;

/// An exact integer too large for a fixnum: its magnitude, least significant
/// limb first, and its sign.
/// 限界値列は、ヒープが所有し、計上するペイロードで、GC はたどらない。作ったあとは
/// 変えない。演算は `std.math.big.int.Managed` を作業領域で使い、結果をここへ写す。
/// Why: `Managed` は割り当て器を持つので、走査の分類(src/trace.zig)を通らず、演算の
/// たびに自分で伸びて上限の照合を受けない。変えない列なら、確保の1回で大きさが決まり、
/// 文字列と同じ経路で計上できる(docs/plans/0018-phase4-numeric-tower-unicode.md の
/// 合意を求める点の5)。正規化した数では、`i64` に収まる値を持たない。
pub const Bignum = struct {
    limbs: []Limb,
    positive: bool,

    /// The integer as the standard library reads one.
    pub fn toConst(self: *const Bignum) std.math.big.int.Const {
        return .{ .limbs = self.limbs, .positive = self.positive };
    }
};

/// An exact rational number: a numerator and a denominator, each a fixnum or
/// a bignum.
/// 正規化した数では、分母は正で1でなく、分子と互いに素である。
pub const Ratnum = struct {
    numerator: Value,
    denominator: Value,
};

/// A complex number in rectangular form: a real part and an imaginary part,
/// each a real number.
/// 正規化した数では、虚部は正確な0でない。
pub const Compnum = struct {
    real: Value,
    imag: Value,
};

/// A port: which way its data flows, whether the data is characters or bytes,
/// whether it is still open, the case folding of the reader that reads from it,
/// and what holds the data (R7RS 6.13).
/// 裏付け(`backing`)の各バリアントは、ポートの種類を足すスライスが足す
/// (docs/plans/0019-phase5-ports-and-io.md)。裏付けが持つ領域は、ヒープが所有し、
/// 計上するペイロードである。GC がたどるものを持たない。
pub const Port = struct {
    direction: Direction,
    element: Element,
    /// Whether the port has not been closed (R7RS 6.13.1 `close-port`).
    open: bool = true,
    /// Whether `read` folds the case of identifiers and character names, which
    /// `#!fold-case` and `#!no-fold-case` change (R7RS 2.1).
    /// 状態はポートごとに持つ(docs/design/frontend.md)。既定は畳み込まない。
    fold_case: bool = false,
    backing: Backing,

    pub const Direction = enum { input, output };

    /// Whether the port carries characters or bytes (R7RS 6.13: textual and
    /// binary ports).
    pub const Element = enum { textual, binary };

    pub const Backing = union(enum) {
        /// The bytes of a string port or a bytevector port, held in the port.
        memory: Memory,
        /// One of the console's streams: standard input, output or error (R7RS 6.13.1).
        /// 領域を持たない。書き込みは、`Console.sinkFor` が選ぶ書き手に直接書く(src/prim/port.zig)。
        console: Stream,
        /// A file the host has open, through a buffer the port holds (R7RS 6.13.1
        /// `open-input-file` and the like).
        file: File,
    };

    /// Which of the console's streams a console port is.
    pub const Stream = enum { input, output, error_output };

    /// The data of a port that reads from or writes to memory.
    /// Why: 入力のポートは、開くときに、文字列の UTF-8 のバイト列(またはバイトベクタの中身)を
    /// 写して持つ。元の文字列が `string-set!` で変わっても、読む位置が文字の途中を指さない
    /// (docs/plans/0019-phase5-ports-and-io.md の合意を求める点の3)。出力のポートは、
    /// 伸びる領域に書く。
    pub const Memory = struct {
        /// The region the port owns: for an input port, a copy of what it reads;
        /// for an output port, room for what has been written and more.
        bytes: []u8,
        /// How many bytes of `bytes` hold data. An input port holds data in all of them.
        len: usize,
        /// For an input port, where in `bytes` the next byte to read is.
        /// 出力のポートでは使わず、0 のままである。
        pos: usize = 0,
    };

    /// The data of a port on a file: which of the host's open files it is, and the
    /// buffer between the file and the program.
    /// Why: ファイルそのもの(`std.Io.File`)をポートに置かず、ホストの表(src/platform/)の
    /// 番号を置く。GC の走査(src/trace.zig)は、ヒープの型と純粋なデータだけをたどり、
    /// ホストのポインタを持つ型を受け付けない。番号は、閉じるまで表の1つの欄を指す。
    /// バッファは固定の大きさで、ヒープが計上し、回収のときに返す
    /// (docs/plans/0019-phase5-ports-and-io.md の合意を求める点の1)。
    pub const File = struct {
        /// The slot of the host's table of open files that holds the file.
        id: u32,
        /// The buffer the port owns. Its size is fixed when the port is opened.
        buffer: []u8,
        /// For an input port, how many bytes of `buffer` hold data read from the
        /// file; for an output port, how many hold data not yet written to it.
        len: usize = 0,
        /// For an input port, where in `buffer` the next byte to read is.
        /// 出力のポートでは使わず、0 のままである。
        pos: usize = 0,
        /// For an input port, whether the file has given its last byte.
        at_end: bool = false,
    };
};

/// Whether `cp` is a Unicode scalar value: from 0 to #xD7FF or from #xE000 to
/// #x10FFFF (R7RS 6.6), the code points a character can be.
/// 数から文字を作るものはすべて、まずこれを問い合わせる。そのため、サロゲートや範囲外
/// の数は Scheme のエラーになり、UTF-8 にならない文字列が作られることはない。
pub fn isScalarValue(cp: u32) bool {
    return cp <= 0xD7FF or (cp >= 0xE000 and cp <= 0x10FFFF);
}

/// The ways a primitive can fail.
/// プリミティブとともに増える。評価器が説明しなければならない失敗は、ここで名前を
/// 付ける。機械が条件に写す(`Machine.apply`)。メッセージの形は、ここにある名前ごとに
/// 1つである。
pub const PrimitiveError = error{
    /// An argument is not of the type the primitive takes.
    WrongType,
    /// A number of arguments the primitive does not take, such as `(-)`.
    /// 機械が、`Primitive` の個数の範囲から返す。プリミティブの本体は、その範囲を検査
    /// しない。例外は、受け取る個数がほかの引数で決まるプリミティブで、本体がそれを
    /// 検査して返す(`%make-record` は、型のフィールドの数だけ値を受け取る)。
    WrongArgumentCount,
    /// The divisor is zero.
    DivisionByZero,
    /// An argument is of the right type but outside what the primitive takes,
    /// such as an index past the end of a vector.
    OutOfRange,
    /// The object to write to is a constant: the data of a literal, or the string
    /// `symbol->string` returned (R7RS 3.4). R7RS 4.1.2 makes it an error to alter one.
    /// `prim/immutable.zig` の `requireMutable` が返す。
    Immutable,
    /// The port to read from or write to has been closed (R7RS 6.13.1 `close-port`).
    PortClosed,
    /// A file could not be opened, deleted, read or written (R7RS 6.13.1, 6.14).
    /// 機械は、`file-error?` が真になる条件に写す(R7RS 6.11)。どの操作かは、手続きの名前が示す。
    FileError,
    /// A file could not be opened because the system had no descriptor left.
    /// 機械は、次の境目で回収してから、同じ呼び出しを1回だけ適用し直す(`Machine.apply`)。
    /// 回収が、到達できなくなった開いたポートを閉じるからである。2回目も尽きていれば、
    /// `FileError` と同じ条件にする。
    FilesExhausted,
    /// What a port holds is not the external representation of a datum (R7RS 6.13.2
    /// `read`).
    /// 機械は、`read-error?` が真になる条件に写す(R7RS 6.11)。読めない理由の文言は、
    /// プリミティブが `Services.reason` に置く。
    Unreadable,
    /// The console's input has nothing more to read yet, and the host may still give some.
    /// 条件にならない。機械は、呼び出しを保存して制御を戻し、入力が届いたら、同じ呼び出しを
    /// やり直す(`Machine.apply`)。そのため、返すプリミティブは、返す前に何も消費しない。
    WouldWait,
    /// What the host gave is not valid UTF-8, so it cannot be a string (R7RS 6.14
    /// `get-environment-variable`).
    InvalidUtf8,
    /// The host could not take what was written to the console.
    /// 条件にならない。機械はそのまま返す(WASM の出力バッファが満杯のときなど)。
    WriteFailed,
    /// The allocation would take the heap past its limit.
    /// `Heap` のエラーと同じ名前である。そのまま返してよい。
    HeapLimit,
    /// The host has no memory left.
    /// 条件にならない。機械はそのまま返す。
    OutOfMemory,
};

/// What the machine gives a primitive besides its arguments: the means to
/// allocate.
/// プリミティブは `heap` の API(`cons` `createString` `createVector`)だけで確保し、
/// `std.mem.Allocator` を直接使わない。GC は機械のステップの境目で走り、プリミティブの
/// 途中では走らない(ADR-0031)。
pub const Services = struct {
    /// Where the objects a primitive makes are allocated, and counted.
    heap: *Heap,
    /// Memory a primitive needs only while it runs. It is the arena the machine puts
    /// the arguments in, and is outside the accounting of the heap. A primitive
    /// frees what it takes before it returns, in the reverse order of taking it.
    /// 1行ぶんのアリーナなので、`free` が効くのは最後の確保だけである。
    scratch: std.mem.Allocator,
    /// The console's ports and where what is written to them goes, or null when there
    /// is no console (the tests of the primitives).
    console: ?*Console = null,
    /// The dynamic point the call is made at, which decides the values of the
    /// parameters (`parameterValue`).
    /// ポートを省略した呼び出しは、ここから現在のポートを引く(R7RS 6.13.1)。
    dyn: ?*const DynPoint = null,
    /// Where a primitive that fails with `Unreadable` puts the text that says why, or
    /// null when nothing takes it (the tests of the primitives).
    /// 文言は、プログラムの寿命の間ある文字列(`reader.describe` が返すもの)に限る。
    reason: ?*[]const u8 = null,
};

/// The parameters that are the current ports, and where the console's output goes.
/// `Context` が持ち、パラメータを GC のルートにする。パラメータは、最初に求められたときに作る
/// (null はまだ作っていないこと)。`sink` と `error_sink` は、`Interpreter` が実行の間だけ置く。
/// 標準出力は `sink` に書き、標準エラーは `error_sink` があればそこに、無ければ `sink` に書く
/// (スライス 5t。WASM と Scheme のテストのランナーは `error_sink` を置かず、結果と同じ順に並ぶ)。
pub const Console = struct {
    input: ?*Parameter = null,
    output: ?*Parameter = null,
    error_output: ?*Parameter = null,
    sink: ?*std.Io.Writer = null,
    error_sink: ?*std.Io.Writer = null,

    /// The writer what is written to the console's `stream` goes to, or null when
    /// nothing takes it.
    pub fn sinkFor(self: *const Console, stream: Port.Stream) ?*std.Io.Writer {
        return switch (stream) {
            .error_output => self.error_sink orelse self.sink,
            .input, .output => self.sink,
        };
    }

    /// Whether what is written to `stream` goes to a writer of its own, apart from
    /// the one the standard output goes to.
    /// 別の書き手に書くときは、端末の上で順序が崩れないように、書く前に標準出力の書き手を
    /// 書き出し、書いたあとに自分の書き手を書き出す(src/prim/port.zig の `ConsoleWrite`)。
    pub fn separate(self: *const Console, stream: Port.Stream) bool {
        const own = self.error_sink orelse return false;
        return stream == .error_output and own != self.sink;
    }
};

/// A procedure implemented in Zig.
/// それらの表は prim/ にある(`prim/table.zig` が全体を1つの配列にする)。
///
/// 引数の個数の範囲は、省略できない。省略時の既定を可変長にすると、書き忘れた関数が
/// 範囲外の添字を読む。個数は機械が呼び出しの前に検査する(`Machine.apply`)ので、
/// 本体が受け取る `args` は、必ずこの範囲に収まる。
pub const Primitive = struct {
    /// The type of the function that is the primitive.
    pub const Fn = *const fn (services: *const Services, args: []const Value) PrimitiveError!Value;

    /// What the primitive does when it is applied.
    /// 純粋プリミティブと機械操作プリミティブは、呼び出しの規約が違う。前者は `Services`
    /// と引数から値を返し、後者は機械のレジスタを書き換える(docs/design/runtime.md の
    /// 機械操作プリミティブ)。後者の操作は `Machine.apply` にあり、ここには名前だけを置く。
    pub const Body = union(enum) {
        /// A function from the arguments to a value.
        pure: Fn,
        /// An operation the machine carries out on its registers.
        machine: MachineOp,
    };

    name: []const u8,
    /// The fewest arguments the primitive takes.
    min_args: u8,
    /// The most arguments the primitive takes, or null when there is no limit.
    max_args: ?u8,
    body: Body,

    /// Whether the primitive takes `count` arguments.
    pub fn acceptsCount(self: *const Primitive, count: usize) bool {
        if (count < self.min_args) return false;
        const max = self.max_args orelse return true;
        return count <= max;
    }
};

/// The operations of the machine that a primitive can name as its body.
/// 段階2の機械操作プリミティブはすべて変種になっている。`exit` はスライス 5m が、`eval` と
/// `environment` はスライス 5o が足した(docs/design/runtime.md)。
pub const MachineOp = enum {
    /// `(apply proc arg1 ... args)` (R7RS 6.10).
    apply,
    /// `(with-exception-handler handler thunk)` (R7RS 6.11).
    with_exception_handler,
    /// `(raise obj)` (R7RS 6.11).
    raise,
    /// `(raise-continuable obj)` (R7RS 6.11).
    raise_continuable,
    /// `(error message obj ...)` (R7RS 6.11): makes a condition and raises it
    /// as `raise` does.
    @"error",
    /// `(call-with-current-continuation proc)` and `(call/cc proc)` (R7RS
    /// 6.10).
    call_cc,
    /// `(dynamic-wind before thunk after)` (R7RS 6.10).
    dynamic_wind,
    /// `(make-parameter init)` and `(make-parameter init converter)` (R7RS
    /// 4.2.6).
    make_parameter,
    /// `(values obj ...)` (R7RS 6.10).
    values,
    /// `(call-with-values producer consumer)` (R7RS 6.10).
    call_with_values,
    /// `(force promise)` (R7RS 4.2.5).
    force,
    /// `(features)` (R7RS 6.14): the feature identifiers of the build, as a new list of
    /// symbols.
    features,
    /// `(exit)` and `(exit obj)` (R7RS 6.14): runs the `after` of every
    /// `dynamic-wind` it is in, and ends the run with `error.Exited`.
    exit,
    /// `(emergency-exit)` and `(emergency-exit obj)` (R7RS 6.14): ends the run with
    /// `error.Exited` at once, calling no `after`.
    emergency_exit,
    /// `(eval expr-or-def environment-specifier)` (R7RS 6.12): expands the datum in
    /// the environment and evaluates it in the place of the call.
    eval,
    /// `(environment list1 ...)` (R7RS 6.12): a new environment specifier for what
    /// the import sets bring, which no definition may change.
    /// 輸入集合の評価がライブラリの本体を走らせうるので、機械操作プリミティブである
    /// (`Context.Suspended`)。
    environment,
    /// `(load filename)` and `(load filename environment-specifier)` (R7RS 6.14):
    /// reads the file, and expands and runs its forms one at a time in the
    /// environment (`Kont.Step.load_next`).
    load,
};

/// A procedure made by `lambda`: what the expression means, and the frame it was
/// evaluated in.
/// 呼び出しは `env` を親とするフレームを作り、本体の変数は、そのフレームと、その
/// 親のフレームたちから、レキシカルアドレスで見つかる。
pub const Closure = struct {
    lambda: *const Lambda,
    env: ?*Frame,
};

/// The variables of one call, in the slots the expander assigned: the
/// parameters, then the names the body defines at its start.
/// 余りの引数を受ける仮引数があれば、そのスロットは必須の仮引数の直後にある。
/// `parent` は、クロージャが作られたフレームである。
pub const Frame = struct {
    values: []Value,
    parent: ?*Frame,
};

/// Where a local variable lives: how many frames out from the one being run, and
/// which slot in that frame.
/// 展開器がこれを解決する(docs/design/runtime.md の「環境」)。`u32` は、あふれたとき
/// 展開器が実装制限(R7RS 1.3.2)として報告する幅である。
pub const Address = struct {
    depth: u32,
    index: u32,
};

/// A node of the core IR: what the expander produces and the machine runs
/// (docs/design/runtime.md).
/// ノードは不変で、ノードは配下のノードをポインタで参照する。ノードは GC ヒープの
/// オブジェクトで(ADR-0040)、列(`sequence` と `Call.operands`)は持ち主のノードの
/// ペイロードとして数え、持ち主と一緒に返す(`Heap.allocAttached`)。列を2つのノードで
/// 共有しない。
pub const Node = union(enum) {
    /// A literal, or the datum of a `quote`.
    constant: Value,
    local_ref: LocalRef,
    /// A global variable: the cell the expander resolved its name to.
    global_ref: GlobalRef,
    /// `set!` of a local variable.
    /// 変数は値を持っていなければならない。
    local_set: LocalAssign,
    /// The definition of a local variable, at the start of a body.
    /// `uninitialized` を保持しているスロットに、最初の値を与える。
    local_define: LocalAssign,
    global_set: GlobalAssign,
    global_define: GlobalAssign,
    /// `(parameterize ((param value) ...) body ...)` (R7RS 4.2.6).
    parameterize: *const Parameterize,
    @"if": If,
    /// `begin` and the body of a `lambda`: one or more nodes, the last one's
    /// value is the value of the sequence.
    sequence: []const *const Node,
    lambda: *const Lambda,
    call: Call,
};

/// What a `parameterize` means: the bindings, and the body to run in the
/// extent of the new values.
/// 本体は、引数の無い `lambda` の本体と同じ形で展開してある。本体は定義を先頭に置ける
/// (R7RS 4.2.6 の本体は `<body>` である)ので、その定義の置き場が要る。機械は、クロージャを
/// 作らずに、`parameterize` を評価したフレームの子として、そのためのフレームを作って
/// 本体を走らせる。
pub const Parameterize = struct {
    /// In the order they were written; may be empty.
    bindings: []const ParameterBinding,
    /// Only `frame_size` and `body` are used: it takes no parameters.
    body: *const Lambda,
};

/// One `(param value)` of a `parameterize`.
pub const ParameterBinding = struct {
    param: *const Node,
    value: *const Node,
};

/// A local variable read.
/// 名前は、スロットがまだ未初期化のときのメッセージ用である。
pub const LocalRef = struct {
    address: Address,
    name: SymbolId,
};

pub const LocalAssign = struct {
    address: Address,
    name: SymbolId,
    value: *const Node,
};

/// A global variable read: the cell, and where the read was written.
pub const GlobalRef = struct {
    cell: *Cell,
    /// The place of the innermost form around the read that the reader recorded, for
    /// the message when the variable is unbound (ADR-0066).
    /// 名前そのものの位置ではない。リーダはリストの始まりにだけ位置を記録する。位置は、
    /// 展開の誤りと同じく、展開器が形式として展開した外側のものから引き継ぐ。束縛の並びや節は
    /// 形式でないので数えず、マクロの出力の参照は、マクロを使った形式の位置になる。大きさは
    /// `Call` より小さく、`Node` の大きさは変わらない。
    at: Spot = .none,
};

/// `set!` or the definition of a global variable: the cell to give the value.
/// 展開器が、REPL の束縛の表の規則でセルを選んである(src/env.zig)。
pub const GlobalAssign = struct {
    cell: *Cell,
    value: *const Node,
    /// For `set!`: where the form was written, for the message when the variable is
    /// unbound (`GlobalRef.at`). `define` は未束縛の誤りを起こさないので、持たない。
    at: Spot = .none,
};

pub const If = struct {
    condition: *const Node,
    consequent: *const Node,
    /// Null when the form had none; a false condition then gives the
    /// unspecified value.
    alternative: ?*const Node,
};

/// What a `lambda` expression means, apart from the frame it is evaluated in.
pub const Lambda = struct {
    /// The number of required parameters: those before the dot, or all of them
    /// when there is no dot.
    /// `rest` が偽なら、呼び出しの引数の個数はこれと等しくなければならない。
    arity: u32,
    /// Whether the procedure takes more arguments than `arity` (R7RS 4.1.4).
    /// 真なら、`arity` 個を超えた引数を呼び出しのたびに新しいリストにして、
    /// 必須の仮引数の直後のスロットに入れる。`(lambda args ...)` は `arity` が 0 で
    /// これが真である。
    rest: bool = false,
    /// The number of slots of a call's frame: the required parameters, the rest
    /// parameter if there is one, then the names the body defines at its start.
    frame_size: u32,
    body: *const Node,
    /// Whether the procedure was expanded from the standard library embedded in the
    /// executable, whose calls have no places (ADR-0054 の決定3)。
    /// 位置を持つ呼び出しがこの手続きに入るとき、機械が継続に呼び出しの位置の印を積む
    /// (`Kont.Step.spot_mark`、ADR-0066 の決定7)。
    spotless: bool = false,

    /// Whether a call with `count` arguments matches the parameters.
    pub fn acceptsCount(self: *const Lambda, count: usize) bool {
        if (self.rest) return count >= self.arity;
        return count == self.arity;
    }
};

/// A procedure call.
/// 演算子を最初に評価し、次にオペランドを左から右へ評価する。
pub const Call = struct {
    operator: *const Node,
    operands: []const *const Node,
    /// Where the form of the call was read, for the message of an error the call raises.
    at: Spot = .none,
};

/// A place in a file, packed in 8 bytes: which file, and the line and the column in it,
/// both counted from 1 (src/positions.zig).
/// 節点に持たせる位置である(ADR-0054)。`Node` は共用体なので、この大きさがすべての節点の
/// 大きさに入る。ファイルは `Context.source_names` の番号である。行 0 は「位置なし」で、幅に収まらない
/// 位置も位置なしにする(誤った位置を出さない)。
pub const Spot = packed struct(u64) {
    file: u16,
    line: u24,
    column: u24,

    /// No place: what a node the reader did not read has.
    pub const none: Spot = .{ .file = 0, .line = 0, .column = 0 };

    /// The place at `line` and `column` of the file numbered `file`, or none when one of
    /// them does not fit.
    pub fn init(file: u32, line: u32, column: u32) Spot {
        const f = std.math.cast(u16, file) orelse return .none;
        const l = std.math.cast(u24, line) orelse return .none;
        const c = std.math.cast(u24, column) orelse return .none;
        if (l == 0) return .none;
        return .{ .file = f, .line = l, .column = c };
    }

    pub fn isNone(self: Spot) bool {
        return self.line == 0;
    }
};

/// Values already evaluated for a call, most recent first.
/// 不変なので、呼び出しがオペランドを評価している間に捕捉された継続は、何度でも
/// 再開でき、そのたびに同じオペランドから始まる(ADR-0004)。
pub const Args = struct {
    value: Value,
    next: ?*const Args,
};

/// One frame of the continuation: what to do with the value that arrives, and
/// the frame to do it in.
/// フレームは鎖をなし、一度作られたら変更されない。そのため、継続を定数時間で
/// 捕捉できる。
pub const Kont = struct {
    next: ?*const Kont,
    /// The local frame to resume in.
    env: ?*Frame,
    /// The number of frames in the chain from this one, itself included.
    depth: usize,
    step: Step,

    pub const Step = union(enum) {
        /// The value is the condition of this `if`.
        /// 節点は `Node.@"if"` の変種でなければならない。フレームは節点の内部の部分でなく、
        /// 節点そのものを指す。節点が GC ヒープに移ったときに、フレームから節点を辿れるようにするためである。
        /// 次の `local_set` `local_define` `global_set` `global_define` `call` も同じである。
        /// 種類と変種の対応は型では守られず、取り違えると安全ビルドで共用体の変種の検査が止める。
        branch: *const Node,
        /// The value is dropped, and the nodes of this sequence run next.
        /// 空にならない。シーケンスの最後のノードは、この継続フレームがすでに無い状態で
        /// 実行される。これにより、末尾位置の呼び出しはフレームを消費しない。
        sequence: SequenceStep,
        local_set: *const Node,
        local_define: *const Node,
        global_set: *const Node,
        global_define: *const Node,
        /// The value is the next one of the call: the operator first, then each
        /// operand.
        /// `args` には、それより前に届いた値が入る。
        call: CallStep,
        /// The value is what the body of a dynamic extent returned; the dynamic
        /// point goes back to this one, and the value passes on as it is.
        /// `with-exception-handler` と `parameterize` が、点を積む前の点を持たせて置く
        /// (docs/design/runtime.md の動的範囲の通常終了)。
        dynamic_exit: ?*const DynPoint,
        /// The value passes on as it is: the frame only keeps the place of a call that
        /// entered a procedure without places of its own (ADR-0066 の決定7)。
        /// 埋め込みの標準ライブラリの手続きと、手続きを呼ぶ機械操作のプリミティブに、位置を持つ
        /// 呼び出しが入るときに積む。位置の無い誤りが最外へ出るとき、継続の最も内側のこの印の
        /// 位置を出す。継続の先頭がすでに印なら、積まずに置き換えるので、末尾呼び出しの空間は
        /// 変わらない。
        spot_mark: Spot,
        /// The value is what a handler called by `raise` or `raise-continuable`
        /// returned.
        handler_return: HandlerReturn,
        /// The value is what the `before` of a `dynamic-wind` returned: the wind
        /// point goes on, and the thunk is called.
        /// 値は捨てる(docs/design/runtime.md の複数値の表の「捨てる」群)。
        wind_before: WindBefore,
        /// The value is what the thunk of a `dynamic-wind` returned: the wind
        /// point comes off, and its `after` is called.
        /// R7RS 6.10 は `after` を `thunk` の動的範囲の外で呼ぶとするので、点を外してから呼ぶ。
        wind_body: *const DynPoint,
        /// The value is what the `after` of a `dynamic-wind` returned; it is
        /// dropped, and this value, which the thunk returned, passes on.
        wind_after: Value,
        /// The value is what an `after` or a `before` called while a
        /// continuation is invoked returned; it is dropped, and the rewind goes
        /// on by one point (docs/design/runtime.md, the progress of a rewind).
        rewind: RewindStep,
        /// The value is what the producer of a `call-with-values` returned: one
        /// value, or the values of a multiple-values object. They are the
        /// arguments of this procedure, the consumer, which is called in the
        /// continuation of the `call-with-values`.
        values_receiver: Value,
        /// The value is what the procedure of this promise returned, which `force`
        /// called: a promise, whose state goes into this one's, and then `force`
        /// goes on with this promise (R7RS 7.3, `force`).
        force_thunk: *Promise,
        /// The value is dropped, and the operands of a call go on being lined up:
        /// a chunk of the operands that are left come from `rest`, and the call is
        /// applied once none is left.
        /// `apply` と `call-with-values` が、個数がデータで決まる引数の並べ直しを、
        /// 境目を挟む複数のステップに分けるために積む。このフレームが継続に載っている間、
        /// 作りかけの鎖と残りの引数は継続から辿れるので、GC のルートは増えない(ADR-0035)。
        /// 呼び出しを適用するときはこのフレームが外れているので、呼ばれるものは末尾呼び出し
        /// である。
        spread: Spread,
        /// The value is what a form of a file that `load` reads returned; it is
        /// dropped, and the next form is expanded and run.
        /// 形式を1つずつ展開するのは、前の形式の定義とマクロを次の形式の展開に効かせ、
        /// 途中の形式が誤りでも前の形式を実行済みにするためである(REPL と同じ)。最後の形式は、
        /// このフレームが残っていない状態で走るので、`load` の継続で評価される。
        load_next: LoadStep,

        /// `make-parameter` called its converter, and the value is what it
        /// returned, which becomes the initial value of the new parameter.
        /// 持つのは変換手続きである(docs/design/runtime.md の「必要なフレームの種類」)。
        make_parameter: Value,
        /// The value is the parameter of a binding of a `parameterize`; the value
        /// expression of the binding runs next.
        parameterize_param: ParameterizeStep,
        /// The value is the new value of a binding; its converter is called if
        /// the parameter has one, and the binding is made at once if not.
        parameterize_value: ParameterizeBound,
        /// The value is what the converter of a binding returned; the binding is
        /// made with it, without a second conversion.
        /// 変換手続きの戻りと値の式の戻りは、同じ形で1個の値を受け取る。区別しないと、変換を
        /// 2回するか、しないかになる(docs/design/runtime.md の `parameterize` の3つの局面)。
        parameterize_convert: ParameterizeBound,
        /// Whether a value that arrives at a frame of this kind must be one
        /// value: a `multiple_values` object is an error there (docs/design/runtime.md,
        /// the table of multiple values).
        /// Why: 網羅的な `switch` にしてあるのは、新しいフレームの種類を足す人が、複数値の
        /// 表の5群のどれに属するかを決めずにコンパイルを通せないようにするためである。
        /// 捨てる群(`sequence` `wind_before` `spread`)、そのまま渡す群(`dynamic_exit` `handler_return`
        /// `wind_body` `spot_mark`)、受け取る群(`values_receiver`)、無視する群(`wind_after` `rewind`)は
        /// 個数を検査しない。それ以外は1個を要求する。`make-parameter` と `parameterize` の
        /// 4つのフレームは、パラメータ、初期値、新しい値、変換手続きの戻りという、1個の値を
        /// 受け取る位置なので、この群に入る。
        pub fn requiresOneValue(step: Step) bool {
            return switch (step) {
                .branch, .local_set, .local_define, .global_set, .global_define, .call => true,
                .make_parameter, .parameterize_param, .parameterize_value, .parameterize_convert => true,
                .sequence, .wind_before, .spread, .load_next => false,
                .dynamic_exit, .handler_return, .wind_body, .spot_mark => false,
                .values_receiver => false,
                .wind_after, .rewind => false,
                .force_thunk => true,
            };
        }
    };

    /// The forms of a file that `load` reads and has not run yet (`Step.load_next`).
    pub const LoadStep = struct {
        /// The forms still to run, a list that is not empty.
        rest: Value,
        /// The environment specifier the forms run in.
        where: *const Environment,
        /// The file name `load` was given, a string.
        /// 各形式の展開の間、ファイルの中の `include` がこのファイルを基準にするよう、
        /// 名前から読んでいるファイルを作り直す(`Context.sources`)。
        name: Value,
    };

    /// A call whose operands are being lined up (`Step.spread`).
    pub const Spread = struct {
        /// The operands lined up so far, the latest first, with the operator at the
        /// end, as `Machine.apply` takes them.
        chain: *const Args,
        /// How many operands `chain` holds, not counting the operator.
        count: usize,
        /// What the operands still to line up come from: a list, or a
        /// multiple-values object, from `index` on.
        /// 空のリストか、`index` が末尾に達した複数値のオブジェクトなら、残りは無い。
        rest: Value,
        index: usize,
        /// Whether the call is the one made again after a collection, because the
        /// system had no file descriptor left (`Machine.apply`).
        /// 印をフレームに持たせるのは、フレームが送出で捨てられたときに、印も一緒に消える
        /// ようにするためである。
        retry: bool = false,

        /// Takes the next operand off `rest`, or null when none is left.
        pub fn takeNext(self: *Spread) ?Value {
            if (self.rest.asMultipleValues()) |m| {
                if (self.index == m.items.len) return null;
                self.index += 1;
                return m.items[self.index - 1];
            }
            const cell = self.rest.asPair() orelse return null;
            self.rest = cell.cdr;
            return cell.car;
        }

        /// Whether no operand is left in `rest`.
        pub fn isDone(self: Spread) bool {
            if (self.rest.asMultipleValues()) |m| return self.index == m.items.len;
            return self.rest.asPair() == null;
        }
    };

    /// Where a `parameterize` is, between the evaluation of its expressions.
    /// 3つのフレームの状態は、不変のまま、起動のたびに共有される。束縛の点は、すべて変換した
    /// あとで列に積む。それまでに作った点は `pending` の鎖に持ち、列のレジスタは書き換えない。
    /// 変換手続きと式は、`parameterize` の外の動的環境で走る。
    pub const ParameterizeStep = struct {
        node: *const Parameterize,
        /// The binding the value belongs to.
        index: u32,
        /// The points of the bindings made so far, the latest first; the first one
        /// is on the dynamic point the `parameterize` started at.
        pending: ?*const DynPoint,
    };

    /// `ParameterizeStep`, and the parameter of the binding it is about.
    pub const ParameterizeBound = struct {
        node: *const Parameterize,
        index: u32,
        pending: ?*const DynPoint,
        param: *Parameter,
    };

    pub const WindBefore = struct {
        /// The point the `dynamic-wind` puts on once `before` returns.
        point: *const DynPoint,
        /// What runs in the extent of `point`.
        thunk: Value,
    };

    pub const RewindStep = struct {
        /// What every frame of one invocation shares.
        state: *const Rewind,
        /// The link of the path whose `before` returned, so that its point goes
        /// on next; null when the rewind is still leaving the points between
        /// the invocation and the common ancestor.
        entered: ?*const WindPath,
        /// The dynamic point this frame was put on at, and where the dynamic
        /// state is when its value arrives.
        /// 巻き戻しの位置は列のレジスタそのものである(docs/design/runtime.md)。これは、
        /// フレームが値を受け取るときの列が、フレームを積んだときの列と同じであるという
        /// 機械の不変条件を、安全ビルドで確かめるためだけに持つ。
        at: ?*const DynPoint,
    };

    pub const HandlerReturn = struct {
        /// The dynamic point of the raise, before the shift was put on it.
        /// `raise-continuable` なら、ここに戻してから値を渡す。
        dyn: ?*const DynPoint,
        /// What was raised.
        /// `raise` のハンドラが戻ったときの二次例外の irritant にする。
        raised: Value,
        /// Whether the raise was `raise-continuable`.
        /// 偽なら、ハンドラが戻ることは二次例外である(R7RS 6.11)。
        continuable: bool,
    };

    /// Where a `sequence` is: the node, and the position of the node that runs next.
    /// Why: 列の残りを部分スライスで持つと、所有する節点を辿れない。節点と位置で持てば、
    /// フレームから列の節点に到達できる。
    pub const SequenceStep = struct {
        /// A `Node.sequence`.
        node: *const Node,
        /// Less than the length of the sequence, and not zero.
        next: u32,
    };

    pub const CallStep = struct {
        /// A `Node.call`.
        call: *const Node,
        args: ?*const Args,
        /// How many values `args` holds.
        received: usize,
    };
};

/// One point of the dynamic state: the list of what the dynamic extents around
/// the running code have put in place, innermost first (ADR-0016).
/// 点は不変で、親へのリンクで連なる。機械のレジスタが最も内側の点を指し、`null` は
/// 何も置かれていない状態である。現在の例外ハンドラは独立したレジスタでなく、この列から
/// `currentHandler` で導く。パラメータの値も、この列から `parameterValue` で引く。
pub const DynPoint = struct {
    parent: ?*const DynPoint,
    /// The number of points from this one out, itself included.
    /// 継続の起動で共通祖先を求めるために持つ(2e)。`u32` で足りるのは、点が1つ数十
    /// バイトで、ヒープの上限(`heap.max_host_limit` の 1 GiB)に 2^32 個は入らないから
    /// である。
    depth: u32,
    /// The handler point that is the current exception handler at this point,
    /// or null when there is none.
    /// 点を作るときに決め、以後変えない。ハンドラの点では自分自身、ハンドラ切り替えの
    /// 点では切り替え先、それ以外の点では親のものである(ADR-0016 の表)。
    current_handler: ?*const DynPoint,
    kind: Variant,

    pub const Variant = union(enum) {
        /// Installed by `with-exception-handler`: inside this point, the
        /// procedure is the current exception handler.
        handler: Value,
        /// Put on by `raise` and `raise-continuable` while a handler runs: the
        /// current handler becomes this handler point, the one that was current
        /// when the handler being called was installed (R7RS 6.11).
        handler_shift: ?*const DynPoint,
        /// Put on by `dynamic-wind` once `before` returns, and taken off
        /// before `after` is called (R7RS 6.10).
        /// 継続の起動で、この点を出るときに `after` を、入るときに `before` を呼ぶ。どちらも
        /// この点の親の列で呼ぶ(docs/design/runtime.md の巻き戻しの進行)。
        wind: Wind,
        /// Put on by `parameterize`: inside this point, the parameter has this
        /// value (R7RS 4.2.6).
        /// 継続の起動では、退出でも進入でも何も呼ばない。点を外すのは列のレジスタを戻すことで、
        /// 目標の列が点を含むなら、着いたときに列ごと戻る。
        parameter: ParameterValue,
    };

    pub const Wind = struct {
        before: Value,
        after: Value,
    };

    /// The value a `parameterize` gave a parameter, which is what the
    /// conversion procedure returned.
    pub const ParameterValue = struct {
        param: *Parameter,
        value: Value,
    };
};

/// The innermost point that `a` and `b` both have, themselves included, or
/// null when they have none in common.
/// 深い側を浅い側の深さまで上り、それから両方を1つずつ上る(docs/design/runtime.md の
/// 動的状態)。点は親へのリンクしか持たないので、深さが要る。
pub fn commonAncestor(a: ?*const DynPoint, b: ?*const DynPoint) ?*const DynPoint {
    var x = a;
    var y = b;
    while (depthOf(x) > depthOf(y)) x = x.?.parent;
    while (depthOf(y) > depthOf(x)) y = y.?.parent;
    while (x != y) {
        x = x.?.parent;
        y = y.?.parent;
    }
    return x;
}

/// The depth of `point`: 0 for no point.
fn depthOf(point: ?*const DynPoint) u32 {
    const p = point orelse return 0;
    return p.depth;
}

/// Whether a wind point lies from `from` out to `ancestor`, `from` included
/// and `ancestor` not.
/// `ancestor` は `from` 自身か、その外側の点か、null でなければならない。
pub fn windBetween(from: ?*const DynPoint, ancestor: ?*const DynPoint) bool {
    var it = from;
    while (it != ancestor) {
        const p = it.?;
        if (p.kind == .wind) return true;
        it = p.parent;
    }
    return false;
}

/// A parameter object: the value it was made with, and the procedure that
/// converts the values `parameterize` gives it.
/// 値は作られたときのもので、変えない。`parameterize` の間の値は、動的状態の列の点にある
/// (`parameterValue`)。変換手続きが無いパラメータは、`null` を持つ。
pub const Parameter = struct {
    /// What the parameter has outside every `parameterize`: the initial value,
    /// converted if there is a converter.
    value: Value,
    /// The conversion procedure, or null when `make-parameter` was not given one.
    converter: ?Value,
};

/// A promise: what `force` computes once, or the value it has already computed
/// (R7RS 4.2.5).
/// R7RS 7.3 の参考実装では、約束は(強制済みかの印、値か手続き)の組を指す箱で、強制の途中で
/// 返ってきた約束と元の約束が同じ箱を共有する。ここでは、箱を別のオブジェクトにせず、共有を
/// `forward` で表す。`forward` を持つ約束は、その先の約束と同じ状態を指す別名で、自分の
/// `done` と `value` は使わない。状態を持つ約束(根)は `forward` が null である。
pub const Promise = struct {
    /// Whether `value` is the result, and not a procedure that computes it.
    done: bool,
    /// The result when `done`, and otherwise the procedure of no arguments that
    /// `force` calls, which returns a promise (`delay-force`).
    /// 別名のときは使わず、未規定値を持つ。持ち続けると、強制済みの手続きが回収できない。
    value: Value,
    /// The promise whose state this one shares, or null when this one holds it.
    forward: ?*Promise = null,

    /// The promise that holds the state `self` shares: `self` itself, or where
    /// the `forward` links lead.
    /// たどった別名は、根を直接指すようにつなぎ直す(経路の圧縮)。つなぎ直さないと、状態を
    /// 持つ約束を次々に別の約束へ併合したあとの1回の参照が、併合の数に比例する。
    pub fn root(self: *Promise) *Promise {
        var r = self;
        while (r.forward) |next| r = next;
        var it = self;
        while (it.forward) |next| {
            it.forward = r;
            it = next;
        }
        return r;
    }
};

/// What `call/cc` captures: the continuation and the dynamic state of the
/// call (docs/design/runtime.md, the full continuation).
/// 継続のフレームと動的点はどちらも不変なので、捕捉は2つのポインタを写すだけで、何度でも
/// 起動できる。現在の例外ハンドラは列から導くので、ほかに保存するものは無い(ADR-0016)。
pub const Continuation = struct {
    kont: ?*const Kont,
    dyn: ?*const DynPoint,
};

/// What every frame of one invocation of a continuation shares: where it
/// goes, the value it takes there, and the point where leaving ends and
/// entering starts.
/// 起動ごとに1つ作り、変えない。巻き戻しの途中の `after` と `before` の中で捕捉した継続を
/// 後で起動しても、フレームが指すこれは変わっていないので、その時点から正しく再開する。
pub const Rewind = struct {
    /// Where the value goes, or null for the outermost continuation of the
    /// run, to which the value is delivered as raised (an unhandled raise,
    /// docs/design/runtime.md).
    target: ?*const Continuation,
    value: Value,
    /// The innermost point that the dynamic state of the invocation and of
    /// the target have in common.
    ancestor: ?*const DynPoint,
    /// Whether the rewind is for `exit`, which ends the run instead of raising
    /// when it reaches the outermost continuation; `target` is then null.
    exiting: bool = false,
};

/// One link of the path a rewind enters: the wind points from the common
/// ancestor in to the target, outermost first.
/// 列は親へのリンクしか持たないので、退出を終えたときに目標から上って作る。作った後は
/// 変えず、進入の各段のフレームが共有する。`before` を呼ぶ必要のない点(ハンドラの点など)
/// は入れない。それらは、次の wind 点の親を列に入れるときと、目標の列を入れるときに入る。
pub const WindPath = struct {
    point: *const DynPoint,
    next: ?*const WindPath,
};

/// The current exception handler at `point`: a handler point, or null when no
/// handler is installed.
/// 列は起動直後に空(`null`)である。省略可能型を直接展開せず、必ずこれを通す。空のときに
/// 展開すると、ハンドラの無い状態での送出が安全ビルドで panic する(docs/design/runtime.md
/// の動的状態)。
pub fn currentHandler(point: ?*const DynPoint) ?*const DynPoint {
    const p = point orelse return null;
    return p.current_handler;
}

/// The value of `param` at `point`: what the innermost `parameterize` around it
/// gave, or the value the parameter was made with when there is none.
/// 列を内側から外側へたどって、最初に見つかったそのパラメータの点の値を返す。
pub fn parameterValue(point: ?*const DynPoint, param: *const Parameter) Value {
    var it = point;
    while (it) |p| : (it = p.parent) switch (p.kind) {
        .parameter => |b| if (b.param == param) return b.value,
        .handler, .handler_shift, .wind => {},
    };
    return param.value;
}

/// The depth a point put on `parent` has.
pub fn depthAbove(parent: ?*const DynPoint) u32 {
    const p = parent orelse return 1;
    return p.depth + 1;
}

/// The types of the objects that live in the GC heap.
/// それらへのポインタは、GC がたどる参照である(src/trace.zig)。順序は、ヒープが
/// 種別に番号を振る順序である。
/// コアIRの節点(`Node`、`Lambda`、`Parameterize`)もここにある(ADR-0040)。節点は展開器が
/// 作り、コードを指すもの(機械の制御のレジスタ、クロージャ、継続のフレーム)から辿られる。
pub const heap_types = [_]type{ Pair, Closure, Frame, Kont, Args, String, Vector, Condition, SyntacticEnv, SyntacticBinding, LocalBinding, Cell, DynPoint, Alias, Macro, RecordType, Record, Continuation, Rewind, WindPath, MultipleValues, Parameter, Library, Export, Promise, Bytevector, Bignum, Ratnum, Compnum, Node, Lambda, Parameterize, Port, Environment };

/// The types that are not in the GC heap but are pointed to from it: the
/// procedures implemented in Zig.
/// それらへのポインタはたどらない。
pub const code_types = [_]type{Primitive};

/// What a value is, without how it is stored.
pub const Kind = enum { fixnum, boolean, empty_list, symbol, pair, primitive, closure, unspecified, uninitialized, condition, character, string, vector, alias, record, record_type, continuation, multiple_values, parameter, eof, promise, bytevector, flonum, bignum, ratnum, compnum, port, environment };

/// The special forms: the syntax the expander turns into core IR itself
/// (ADR-0019).
/// 名前は予約語ではなく、REPL の最上位の束縛である(src/syntax/env.zig)。
pub const Special = enum { define, quote, @"if", lambda, begin, @"set!", @"define-syntax", @"syntax-rules", @"let-syntax", @"letrec-syntax", @"syntax-error", parameterize, include, @"include-ci", @"cond-expand" };

/// The auxiliary syntax: identifiers that are not expressions by themselves and
/// that other syntax reads as literals (R7RS 4.2.1, 4.2.8, 4.3.2).
/// R7RS 付録A の `(scheme base)` が 6 個をエクスポートする。意味を持たせることで、
/// インポートと改名の対象になり、リテラルの照合が、綴りでなく束縛の同一性で決まる。
pub const Auxiliary = enum {
    ellipsis,
    underscore,
    @"else",
    @"=>",
    unquote,
    @"unquote-splicing",

    /// How the identifier is written.
    pub fn spelling(self: Auxiliary) []const u8 {
        return switch (self) {
            .ellipsis => "...",
            .underscore => "_",
            .@"else" => "else",
            .@"=>" => "=>",
            .unquote => "unquote",
            .@"unquote-splicing" => "unquote-splicing",
        };
    }
};

/// What an identifier means where it is used (ADR-0019,
/// docs/design/frontend.md).
/// ADR-0019 の6種のうち、パターン変数は変種にしない。照合器とテンプレート展開器
/// (src/syntax/rules.zig)が規則ごとの表で引き、構文環境に束縛しないからである
/// (ADR-0019 の 2026-10-13 の追記)。
pub const Denotation = union(enum) {
    special: Special,
    local: *LocalBinding,
    /// A global variable: the cell that holds its value.
    global: *Cell,
    /// A macro: its transformer and the environment it was defined in.
    macro: *Macro,
    /// An auxiliary syntax: it has no meaning of its own, and the identifiers
    /// that mean the same one match as literals.
    auxiliary: Auxiliary,
};

/// A syntactic environment: the bindings of one rib, and the environment
/// around it.
/// GC ヒープにある。展開の途中では GC が走らない(ADR-0031)ので、展開器が作った
/// 環境はルートにしない。コア IR の節点は環境を指さないので、展開が終われば到達
/// できなくなり、回収される。
pub const SyntacticEnv = struct {
    parent: ?*SyntacticEnv,
    /// How many ribs there are from the top level to this environment, this
    /// one included.
    /// 最上位は 0 で、`lambda` の rib は外側より 1 大きい。局所変数の字句アドレスの
    /// 深さは、参照する側の環境のこの値から、束縛した rib のこの値を引いたものである。
    rib_depth: u32,
    /// How many environments the chain from this one to its outermost has, this
    /// one included.
    /// 識別子の解決がたどる長さで、展開器が上限を置く(`src/syntax/expand.zig` の
    /// `max_depth`)。rib を持たない環境(`let-syntax`)も数える。
    nesting: u32 = 0,
    /// The bindings, the newest first.
    /// 探索は先頭から線形に進む。同じ識別子を束縛し直すと、後のものが前のものを隠す。
    bindings: ?*SyntacticBinding,
    /// The library whose top level this environment is the root of; null for any
    /// environment that is not the root of a library body.
    /// REPL の最上位に根の環境は無く、親の無い環境は REPL のものである。ライブラリの本体の
    /// 環境は、すべてこの根に行き着く。識別子が最上位まで解決されたとき、どの最上位の表を
    /// 引くかは、根のこの値で決まる(`src/syntax/env.zig` の `resolve`)。
    library: ?*Library = null,
    /// The table of an environment specifier whose top level this environment is
    /// the root of (R7RS 6.12 `environment`); null for any other environment.
    /// `library` と同じく、識別子が最上位まで解決されたときに引く表を決める
    /// (`src/syntax/env.zig` の `topTable`)。表はヒープの外にあるので、番号で指す
    /// (`Context.environments`)。
    environment: ?EnvironmentTable = null,
};

/// Which table of `Context.environments` the top level of an environment
/// specifier is.
pub const EnvironmentTable = enum(u32) { _ };

/// An environment specifier (R7RS 6.12): what `environment` and
/// `interaction-environment` return, and what `eval` expands and evaluates in.
/// `root` は、`environment` が作った最上位の表を指す根の環境で、`interaction-environment` の
/// 値では null(REPL の最上位)である。表は、根が回収されるときに解放される
/// (`Context.environments`)。`environment` の束縛は変更できない(R7RS 6.12)。
pub const Environment = struct {
    root: ?*SyntacticEnv,
    mutable: bool,
};

/// One binding of a syntactic environment: an identifier and what it means.
pub const SyntacticBinding = struct {
    /// The identifier: a symbol or an alias.
    id: Value,
    denotation: Denotation,
    next: ?*SyntacticBinding,
};

/// A library that a program defined (R7RS 5.6, docs/design/frontend.md, the
/// library system).
/// GC ヒープにある。`Context` の登録表が、定義されたライブラリをすべて指すので、回収される
/// のは、定義に失敗して表から外れたライブラリだけである。最上位の束縛の表は、ハッシュ表なので
/// ヒープの外にあり(`src/env.zig` の `Global`)、登録表の `tables` が `table` で引く。
pub const Library = struct {
    /// The name: a list of identifiers and non-negative integers.
    name: Value,
    state: State,
    /// What the library exports, the newest first.
    /// 本体の処理が終わるまでは空で、`export` の解決がここに作る。
    exports: ?*Export,
    /// The environment the forms of the library body are expanded in.
    root: ?*SyntacticEnv,
    /// Which table of the registry holds the bindings of the library's top level.
    table: TableId,

    pub const State = enum {
        /// The body is being processed. Importing the library meets itself.
        loading,
        loaded,
    };
};

/// Which table of the registry a library's top level is.
pub const TableId = enum(u32) { _ };

/// One export of a library: the name it is imported under, and what it means.
/// 名前は、独立に所有した文字列である。シンボルを共有すると、シンボル表が弱い表になったとき
/// (`(export (rename internal external))` の `external` はどの束縛にも入らない)、解放済みの
/// 名前を引くことになる。ヒープの文字列は、ヒープが数え、回収する。
pub const Export = struct {
    name: *String,
    denotation: Denotation,
    /// Whether the library itself imported the binding it exports.
    imported: bool,
    next: ?*Export,
};

/// A local variable as the expander sees it: the rib that binds it, and its
/// slot in the frame of a call.
/// 束縛ごとに1つ作り、意味が同じかはこのオブジェクトが同じかで判定する
/// (ADR-0019)。深さは最上位から数えた絶対値であり、利用側からの相対値ではない。
pub const LocalBinding = struct {
    rib_depth: u32,
    index: u32,
};

/// The location of a global variable (docs/design/runtime.md, the cells of the
/// global bindings).
/// GC ヒープにある。セルに届くのは、最上位の束縛の表と、セルを指すコアIRの節点
/// (GC ヒープにある。ADR-0040)である。表から外れたセルは、指す節点が持つ。例外は、
/// 置き換えた時点で値の無かったセルで、ライブラリの本体の終わりに未束縛として報告する
/// ために、表の `displaced_unbound` が持つ(src/env.zig、ADR-0042)。
pub const Cell = struct {
    /// The name, for the message of an error.
    name: SymbolId,
    /// The value, or `uninitialized` while the variable is unbound.
    /// 大域変数には「未初期化」の段階が無いので、局所変数の未初期化の目印を、未束縛の
    /// 目印として使う。参照と `set!` は、どちらもこの値を1か所で調べる。
    value: Value,
};

/// An identifier that a macro's template introduced (docs/design/frontend.md,
/// the syntactic environment and identifiers).
/// 別名が束縛されていない環境で解決すると、内側の識別子を `env` で解決する。同じ識別子
/// かどうかは、内側、印、環境の3つで決める(src/syntax/env.zig の `boundIdentifierEq`)。
pub const Alias = struct {
    /// The identifier the template had: a symbol, or an alias of an outer
    /// expansion.
    inner: Value,
    /// The environment the macro was defined in; null is the top level.
    env: ?*SyntacticEnv,
    /// Which application of a macro made the alias.
    /// 適用ごとに新しい値を割り当て、同じ値を2回割り当てない(`Context.newMark`)。
    mark: u64,
};

/// A macro: the rules of its `syntax-rules` and the environment it was
/// defined in.
/// 段階2の変換子は `syntax-rules` だけである。変換子を呼ぶ箇所は
/// src/syntax/rules.zig の `transform` の1か所で、手続き的マクロに広げるときの境界になる。
pub const Macro = struct {
    /// The kind of transformer.
    kind: TransformerKind = .syntax_rules,
    /// The literals: a list of identifiers.
    literals: Value,
    /// The rules: a list of `(pattern template)`.
    /// 形は定義の時点で `rules.compile` が検査してある。
    rules: Value,
    /// Where the identifiers of the patterns and templates are resolved; null is
    /// the top level.
    env: ?*SyntacticEnv,
    /// The identifier that `(syntax-rules ellipsis (literal ...) rule ...)` names
    /// as the ellipsis, or null for `...`.
    /// 指定したとき、`...` はふつうの識別子である。
    ellipsis: ?Value = null,

    /// The kinds of transformer a macro can have.
    /// 段階2は `syntax-rules` だけである。Scheme の手続きを変換子にする種類は、要求が
    /// 出るまで足さない(docs/plans/0014-phase2-core-language.md の 2k の節)。
    pub const TransformerKind = enum { syntax_rules };
};

test {
    std.testing.refAllDecls(@This());
}

test "the current handler of no point is none, and of a point is the one the point holds" {
    try std.testing.expectEqual(null, currentHandler(null));
    var handler: DynPoint = .{ .parent = null, .depth = 1, .current_handler = null, .kind = .{ .handler = .fromFixnum(0) } };
    handler.current_handler = &handler;
    try std.testing.expectEqual(&handler, currentHandler(&handler).?);
    const shift: DynPoint = .{ .parent = &handler, .depth = 2, .current_handler = null, .kind = .{ .handler_shift = null } };
    try std.testing.expectEqual(null, currentHandler(&shift));
}

test "a point is one deeper than its parent, and the first is at depth 1" {
    try std.testing.expectEqual(1, depthAbove(null));
    const p: DynPoint = .{ .parent = null, .depth = 3, .current_handler = null, .kind = .{ .handler_shift = null } };
    try std.testing.expectEqual(4, depthAbove(&p));
}

/// A chain of points for the tests of the dynamic state: `a` at depth 1,
/// `b` a wind point on it, `c` a handler point on `b`, and `d` a wind point
/// on `a` beside `b`.
const TestPoints = struct {
    a: DynPoint = .{ .parent = null, .depth = 1, .current_handler = null, .kind = .{ .handler_shift = null } },
    b: DynPoint = undefined,
    c: DynPoint = undefined,
    d: DynPoint = undefined,

    fn link(self: *TestPoints) void {
        const wind: DynPoint.Variant = .{ .wind = .{ .before = .fromFixnum(0), .after = .fromFixnum(0) } };
        self.b = .{ .parent = &self.a, .depth = 2, .current_handler = null, .kind = wind };
        self.c = .{ .parent = &self.b, .depth = 3, .current_handler = null, .kind = .{ .handler = .fromFixnum(0) } };
        self.d = .{ .parent = &self.a, .depth = 2, .current_handler = null, .kind = wind };
    }
};

test "the common ancestor of two points is the innermost point they share" {
    var t: TestPoints = .{};
    t.link();
    try std.testing.expectEqual(null, commonAncestor(null, null));
    try std.testing.expectEqual(null, commonAncestor(&t.c, null));
    try std.testing.expectEqual(null, commonAncestor(null, &t.d));
    try std.testing.expectEqual(&t.c, commonAncestor(&t.c, &t.c).?);
    // 一方が他方の外側なら、外側の点である。深さが違うので、深い側を先に上る。
    try std.testing.expectEqual(&t.b, commonAncestor(&t.c, &t.b).?);
    try std.testing.expectEqual(&t.b, commonAncestor(&t.b, &t.c).?);
    // 枝が分かれていれば、分かれる前の点である。深さが違っても同じである。
    try std.testing.expectEqual(&t.a, commonAncestor(&t.c, &t.d).?);
    try std.testing.expectEqual(&t.a, commonAncestor(&t.d, &t.c).?);
    try std.testing.expectEqual(&t.a, commonAncestor(&t.b, &t.d).?);
    // 根の違う2つの点は、共通の点を持たない。
    var other: DynPoint = .{ .parent = null, .depth = 1, .current_handler = null, .kind = .{ .handler_shift = null } };
    try std.testing.expectEqual(null, commonAncestor(&t.c, &other));
}

test "a wind point between a point and an ancestor is found, the point included and the ancestor not" {
    var t: TestPoints = .{};
    t.link();
    try std.testing.expect(!windBetween(null, null));
    try std.testing.expect(!windBetween(&t.c, &t.c));
    // `c` 自身はハンドラの点で、その外の `b` が wind 点である。
    try std.testing.expect(windBetween(&t.c, &t.a));
    try std.testing.expect(windBetween(&t.c, null));
    // 始めの点は数え、終わりの点は数えない。
    try std.testing.expect(windBetween(&t.b, &t.a));
    try std.testing.expect(!windBetween(&t.c, &t.b));
    try std.testing.expect(!windBetween(&t.a, null));
}

test "a fixnum reads back as itself" {
    const v: Value = .fromFixnum(-7);
    try std.testing.expectEqual(Kind.fixnum, v.kind());
    try std.testing.expectEqual(-7, v.asFixnum().?);
}

test "a fixnum holds the full i64 range" {
    try std.testing.expectEqual(std.math.maxInt(i64), Value.fromFixnum(std.math.maxInt(i64)).asFixnum().?);
    try std.testing.expectEqual(std.math.minInt(i64), Value.fromFixnum(std.math.minInt(i64)).asFixnum().?);
}

test "the unspecified value is not a fixnum" {
    const v = Value.unspecified_value;
    try std.testing.expectEqual(Kind.unspecified, v.kind());
    try std.testing.expect(v.asFixnum() == null);
}

test "only #f is false" {
    try std.testing.expect(!Value.fromBool(false).isTrue());
    try std.testing.expect(Value.fromBool(true).isTrue());
    try std.testing.expect(Value.fromFixnum(0).isTrue());
    try std.testing.expect(Value.empty_list_value.isTrue());
    try std.testing.expect(Value.unspecified_value.isTrue());
    try std.testing.expect(Value.fromSymbol(@fromBackingInt(@intCast(0))).isTrue());
}

test "the uninitialized marker is its own kind, and is true like any value but #f" {
    const v = Value.uninitialized_value;
    try std.testing.expectEqual(Kind.uninitialized, v.kind());
    try std.testing.expect(v.asFixnum() == null);
    try std.testing.expect(v.asClosure() == null);
    try std.testing.expect(v.isTrue());
    try std.testing.expect(Value.unspecified_value.kind() != v.kind());
}

test "a condition is its own kind, a heap object, and carries its message" {
    var bytes = "went wrong".*;
    var message: String = .{ .bytes = &bytes, .is_ascii = true };
    var c: Condition = .{ .kind = .@"error", .message = .fromString(&message), .irritants = .empty_list_value };
    const v: Value = .fromCondition(&c);
    try std.testing.expectEqual(Kind.condition, v.kind());
    try std.testing.expectEqualStrings("went wrong", v.asCondition().?.messageText());
    try std.testing.expect(v.pointsIntoHeap());
    try std.testing.expect(v.asFixnum() == null);
    try std.testing.expect(v.asClosure() == null);
    try std.testing.expect(Value.fromFixnum(1).asCondition() == null);
    try std.testing.expect(v.isTrue());
}

test "a character holds a scalar value and answers only to its own accessor" {
    const c: Value = .fromCharacter(0x3BB);
    try std.testing.expectEqual(Kind.character, c.kind());
    try std.testing.expectEqual(0x3BB, c.asCharacter().?);
    try std.testing.expect(c.asFixnum() == null);
    try std.testing.expect(c.asString() == null);
    try std.testing.expect(Value.fromFixnum(0x3BB).asCharacter() == null);
    try std.testing.expect(c.isTrue());
    try std.testing.expect(!c.pointsIntoHeap());
    try std.testing.expectEqual(0x10FFFF, Value.fromCharacter(0x10FFFF).asCharacter().?);
}

test "isScalarValue refuses the surrogates and what is past the range" {
    try std.testing.expect(isScalarValue(0));
    try std.testing.expect(isScalarValue(0xD7FF));
    try std.testing.expect(!isScalarValue(0xD800));
    try std.testing.expect(!isScalarValue(0xDFFF));
    try std.testing.expect(isScalarValue(0xE000));
    try std.testing.expect(isScalarValue(0x10FFFF));
    try std.testing.expect(!isScalarValue(0x110000));
}

test "a string and a vector are heap objects, each answering to its own accessor" {
    var bytes = [_]u8{ 'h', 'i' };
    var s: String = .{ .bytes = &bytes, .is_ascii = true };
    const sv: Value = .fromString(&s);
    try std.testing.expectEqual(Kind.string, sv.kind());
    try std.testing.expectEqualStrings("hi", sv.asString().?.bytes);
    try std.testing.expect(sv.pointsIntoHeap());
    try std.testing.expect(sv.asVector() == null);
    var items = [_]Value{.fromFixnum(1)};
    var v: Vector = .{ .items = &items };
    const vv: Value = .fromVector(&v);
    try std.testing.expectEqual(Kind.vector, vv.kind());
    try std.testing.expectEqual(1, vv.asVector().?.items[0].asFixnum().?);
    try std.testing.expect(vv.pointsIntoHeap());
    try std.testing.expect(vv.asString() == null);
    try std.testing.expect(vv.isTrue() and sv.isTrue());
}

test "a bytevector is a heap object of its own kind, and no other value answers to its accessor" {
    var octets = [_]u8{ 0, 255 };
    var b: Bytevector = .{ .bytes = &octets };
    const bv: Value = .fromBytevector(&b);
    try std.testing.expectEqual(Kind.bytevector, bv.kind());
    try std.testing.expectEqual(&b, bv.asBytevector().?);
    try std.testing.expectEqual(255, bv.asBytevector().?.bytes[1]);
    try std.testing.expect(bv.pointsIntoHeap());
    try std.testing.expect(bv.isTrue());
    try std.testing.expect(bv.asVector() == null);
    try std.testing.expect(bv.asString() == null);
    try std.testing.expect(Value.fromFixnum(1).asBytevector() == null);
    var items = [_]Value{.fromFixnum(1)};
    var v: Vector = .{ .items = &items };
    try std.testing.expect(Value.fromVector(&v).asBytevector() == null);
}

test "a record and a record type are heap objects, each answering to its own accessor" {
    var t: RecordType = .{ .name = @fromBackingInt(@intCast(2)), .field_count = 1 };
    const tv: Value = .fromRecordType(&t);
    try std.testing.expectEqual(Kind.record_type, tv.kind());
    try std.testing.expectEqual(&t, tv.asRecordType().?);
    try std.testing.expect(tv.pointsIntoHeap());
    try std.testing.expect(tv.asRecord() == null);
    var fields = [_]Value{.fromFixnum(4)};
    var r: Record = .{ .record_type = &t, .fields = &fields };
    const rv: Value = .fromRecord(&r);
    try std.testing.expectEqual(Kind.record, rv.kind());
    try std.testing.expectEqual(&r, rv.asRecord().?);
    try std.testing.expect(rv.pointsIntoHeap());
    try std.testing.expect(rv.asRecordType() == null);
    try std.testing.expect(rv.asVector() == null);
    try std.testing.expect(Value.fromFixnum(1).asRecord() == null);
    try std.testing.expect(Value.fromFixnum(1).asRecordType() == null);
    try std.testing.expect(rv.isTrue() and tv.isTrue());
}

test "a continuation is a heap object of its own kind" {
    var k: Continuation = .{ .kont = null, .dyn = null };
    const v: Value = .fromContinuation(&k);
    try std.testing.expectEqual(Kind.continuation, v.kind());
    try std.testing.expectEqual(&k, v.asContinuation().?);
    try std.testing.expect(v.pointsIntoHeap());
    try std.testing.expect(v.asClosure() == null);
    try std.testing.expect(Value.fromFixnum(1).asContinuation() == null);
    try std.testing.expect(v.isTrue());
}

test "a parameter is a heap object of its own kind" {
    var param: Parameter = .{ .value = .fromFixnum(1), .converter = null };
    const v: Value = .fromParameter(&param);
    try std.testing.expectEqual(Kind.parameter, v.kind());
    try std.testing.expectEqual(&param, v.asParameter().?);
    try std.testing.expect(v.pointsIntoHeap());
    try std.testing.expect(v.asClosure() == null);
    try std.testing.expect(v.asContinuation() == null);
    try std.testing.expect(Value.fromFixnum(1).asParameter() == null);
    try std.testing.expect(v.isTrue());
}

/// A chain of points for the tests of the value of a parameter: `a` puts 10 on
/// `first`, `b` is a handler point on it, `c` puts 20 on `first` on `b`, and `d`
/// puts 30 on `second` on `c`.
const ParameterPoints = struct {
    first: Parameter = .{ .value = .{ .fixnum = 1 }, .converter = null },
    second: Parameter = .{ .value = .{ .fixnum = 2 }, .converter = null },
    third: Parameter = .{ .value = .{ .fixnum = 3 }, .converter = null },
    a: DynPoint = undefined,
    b: DynPoint = undefined,
    c: DynPoint = undefined,
    d: DynPoint = undefined,

    fn link(self: *ParameterPoints) void {
        self.a = .{ .parent = null, .depth = 1, .current_handler = null, .kind = .{ .parameter = .{ .param = &self.first, .value = .fromFixnum(10) } } };
        self.b = .{ .parent = &self.a, .depth = 2, .current_handler = null, .kind = .{ .handler_shift = null } };
        self.c = .{ .parent = &self.b, .depth = 3, .current_handler = null, .kind = .{ .parameter = .{ .param = &self.first, .value = .fromFixnum(20) } } };
        self.d = .{ .parent = &self.c, .depth = 4, .current_handler = null, .kind = .{ .parameter = .{ .param = &self.second, .value = .fromFixnum(30) } } };
    }
};

test "the value of a parameter is the innermost point that holds it, or the value it was made with" {
    var t: ParameterPoints = .{};
    t.link();
    // 点が無ければ、作られたときの値である。
    try std.testing.expectEqual(1, parameterValue(null, &t.first).asFixnum().?);
    try std.testing.expectEqual(3, parameterValue(&t.d, &t.third).asFixnum().?);
    // 最も内側のそのパラメータの点が勝つ。外側の点は隠れる。
    try std.testing.expectEqual(10, parameterValue(&t.a, &t.first).asFixnum().?);
    try std.testing.expectEqual(20, parameterValue(&t.c, &t.first).asFixnum().?);
    try std.testing.expectEqual(20, parameterValue(&t.d, &t.first).asFixnum().?);
    // 別のパラメータの点は読み飛ばし、ハンドラの点も読み飛ばす。
    try std.testing.expectEqual(10, parameterValue(&t.b, &t.first).asFixnum().?);
    try std.testing.expectEqual(2, parameterValue(&t.c, &t.second).asFixnum().?);
    try std.testing.expectEqual(30, parameterValue(&t.d, &t.second).asFixnum().?);
}

test "multiple values are a heap object of their own kind" {
    var items = [_]Value{ .fromFixnum(1), .fromFixnum(2) };
    var m: MultipleValues = .{ .items = &items };
    const v: Value = .fromMultipleValues(&m);
    try std.testing.expectEqual(Kind.multiple_values, v.kind());
    try std.testing.expectEqual(&m, v.asMultipleValues().?);
    try std.testing.expect(v.pointsIntoHeap());
    try std.testing.expect(v.asVector() == null);
    try std.testing.expect(Value.fromFixnum(1).asMultipleValues() == null);
}

test "the end-of-file object is an immediate of its own kind" {
    const v: Value = .eof_value;
    try std.testing.expectEqual(Kind.eof, v.kind());
    try std.testing.expect(!v.pointsIntoHeap());
    try std.testing.expect(v.isTrue());
    try std.testing.expect(v.isEqv(.eof_value));
    try std.testing.expect(v.asFixnum() == null);
    try std.testing.expect(v.asPromise() == null);
    try std.testing.expect(Value.fromFixnum(0).kind() != Kind.eof);
}

test "a promise is a heap object of its own kind" {
    var p: Promise = .{ .done = false, .value = .unspecified_value, .forward = null };
    const v: Value = .fromPromise(&p);
    try std.testing.expectEqual(Kind.promise, v.kind());
    try std.testing.expectEqual(&p, v.asPromise().?);
    try std.testing.expect(v.pointsIntoHeap());
    try std.testing.expect(v.asClosure() == null);
    try std.testing.expect(v.asParameter() == null);
    try std.testing.expect(Value.fromFixnum(1).asPromise() == null);
    try std.testing.expect(v.isTrue());
}

test "a promise that holds its state is its own root, and one that shares the state of another leads to it" {
    var a: Promise = .{ .done = false, .value = .unspecified_value, .forward = null };
    var b: Promise = .{ .done = false, .value = .unspecified_value, .forward = &a };
    var c: Promise = .{ .done = false, .value = .unspecified_value, .forward = &b };
    try std.testing.expectEqual(&a, a.root());
    try std.testing.expectEqual(&a, b.root());
    try std.testing.expectEqual(&a, c.root());
}

test "a flonum is an immediate of its own kind, and eqv? compares its bits" {
    const v: Value = .fromFlonum(1.5);
    try std.testing.expectEqual(Kind.flonum, v.kind());
    try std.testing.expectEqual(1.5, v.asFlonum().?);
    try std.testing.expect(!v.pointsIntoHeap());
    try std.testing.expect(v.isTrue());
    try std.testing.expect(v.asFixnum() == null);
    try std.testing.expect(Value.fromFixnum(1).asFlonum() == null);
    try std.testing.expect(Value.fromFlonum(1.5).isEqv(.fromFlonum(1.5)));
    // 正確な 1 と不正確な 1.0 は eqv? でない(R7RS 6.1)。
    try std.testing.expect(!Value.fromFlonum(1.0).isEqv(.fromFixnum(1)));
    try std.testing.expect(!Value.fromFixnum(1).isEqv(.fromFlonum(1.0)));
    // ビット列で比べるので、負のゼロは正のゼロと eqv? でない(R7RS 6.1 の例)。
    try std.testing.expect(!Value.fromFlonum(0.0).isEqv(.fromFlonum(-0.0)));
    // NaN どうしは R7RS 6.1 が未規定とする。ビット列が同じなら真である。
    const nan = std.math.nan(f64);
    try std.testing.expect(Value.fromFlonum(nan).isEqv(.fromFlonum(nan)));
}

test "a value takes two words, so a flonum fits beside a fixnum" {
    // Why: flonum を即値に置くと決めた(docs/plans/0018-phase4-numeric-tower-unicode.md)。
    // 値が大きくなると、すべてのフレームとベクタの計上が増える。
    try std.testing.expectEqual(16, @sizeOf(Value));
}

test "a port is a heap object of its own kind, and eqv? compares it by identity" {
    var bytes_a = [_]u8{ 'h', 'i' };
    var bytes_b = [_]u8{ 'h', 'i' };
    var a: Port = .{ .direction = .input, .element = .textual, .backing = .{ .memory = .{ .bytes = &bytes_a, .len = 2 } } };
    // 向きも種類も中身も a と同じで、別の場所にある。
    var b: Port = a;
    b.backing.memory.bytes = &bytes_b;
    const pv: Value = .fromPort(&a);
    try std.testing.expectEqual(Kind.port, pv.kind());
    try std.testing.expectEqual(&a, pv.asPort().?);
    try std.testing.expect(pv.pointsIntoHeap());
    try std.testing.expect(pv.isTrue());
    try std.testing.expect(pv.asBytevector() == null);
    try std.testing.expect(pv.asString() == null);
    try std.testing.expect(Value.fromFixnum(1).asPort() == null);
    try std.testing.expect(pv.isEqv(.fromPort(&a)));
    try std.testing.expect(!pv.isEqv(.fromPort(&b)));
    try std.testing.expect(pv.isEq(.fromPort(&a)));
    try std.testing.expect(!pv.isEq(.fromPort(&b)));
    // 作ったばかりのポートは開いていて、大文字と小文字を畳み込まない。
    try std.testing.expect(a.open);
    try std.testing.expect(!a.fold_case);
    try std.testing.expectEqual(0, a.backing.memory.pos);
}

test "a bignum, a ratnum and a compnum are heap objects, each answering to its own accessor" {
    var limbs = [_]Limb{ 0, 1 };
    var b: Bignum = .{ .limbs = &limbs, .positive = false };
    const bv: Value = .fromBignum(&b);
    try std.testing.expectEqual(Kind.bignum, bv.kind());
    try std.testing.expectEqual(&b, bv.asBignum().?);
    try std.testing.expect(bv.pointsIntoHeap());
    try std.testing.expect(bv.isTrue());
    try std.testing.expect(bv.asFixnum() == null);
    try std.testing.expect(bv.asRatnum() == null);
    try std.testing.expect(bv.isEqv(.fromBignum(&b)));
    try std.testing.expect(!bv.isEqv(.fromFixnum(0)));
    const big = b.toConst();
    try std.testing.expectEqualSlices(Limb, &limbs, big.limbs);
    try std.testing.expect(!big.positive);

    var r: Ratnum = .{ .numerator = .fromFixnum(1), .denominator = .fromFixnum(3) };
    const rv: Value = .fromRatnum(&r);
    try std.testing.expectEqual(Kind.ratnum, rv.kind());
    try std.testing.expectEqual(&r, rv.asRatnum().?);
    try std.testing.expect(rv.pointsIntoHeap());
    try std.testing.expect(rv.asBignum() == null);
    try std.testing.expect(rv.asCompnum() == null);
    try std.testing.expect(rv.isEqv(.fromRatnum(&r)));
    try std.testing.expect(!rv.isEqv(bv));

    var c: Compnum = .{ .real = .fromFixnum(1), .imag = .fromFlonum(2.0) };
    const cv: Value = .fromCompnum(&c);
    try std.testing.expectEqual(Kind.compnum, cv.kind());
    try std.testing.expectEqual(&c, cv.asCompnum().?);
    try std.testing.expect(cv.pointsIntoHeap());
    try std.testing.expect(cv.asRatnum() == null);
    try std.testing.expect(cv.asFlonum() == null);
    try std.testing.expect(cv.isEqv(.fromCompnum(&c)));
    try std.testing.expect(!cv.isEqv(rv));

    // 中身が同じ別のオブジェクトは eqv? で、eq? でない(スライス 4j)。
    var b2: Bignum = .{ .limbs = &limbs, .positive = false };
    var r2: Ratnum = r;
    var c2: Compnum = c;
    try std.testing.expect(bv.isEqv(.fromBignum(&b2)));
    try std.testing.expect(rv.isEqv(.fromRatnum(&r2)));
    try std.testing.expect(cv.isEqv(.fromCompnum(&c2)));
    try std.testing.expect(!bv.isEq(.fromBignum(&b2)));
    try std.testing.expect(!rv.isEq(.fromRatnum(&r2)));
    try std.testing.expect(!cv.isEq(.fromCompnum(&c2)));
    try std.testing.expect(bv.isEq(.fromBignum(&b)));
    // 中身が違えば eqv? でない。
    var limbs3 = [_]Limb{ 1, 1 };
    var b3: Bignum = .{ .limbs = &limbs3, .positive = false };
    var b4: Bignum = .{ .limbs = &limbs, .positive = true };
    try std.testing.expect(!bv.isEqv(.fromBignum(&b3)));
    try std.testing.expect(!bv.isEqv(.fromBignum(&b4)));
    var r3: Ratnum = .{ .numerator = .fromFixnum(2), .denominator = .fromFixnum(3) };
    var r4: Ratnum = .{ .numerator = .fromFixnum(1), .denominator = .fromFixnum(5) };
    try std.testing.expect(!rv.isEqv(.fromRatnum(&r3)));
    try std.testing.expect(!rv.isEqv(.fromRatnum(&r4)));
    // 複素数は実部と虚部を eqv? で比べる。正確さが違えば別である。
    var c3: Compnum = .{ .real = .fromFixnum(2), .imag = .fromFlonum(2.0) };
    var c4: Compnum = .{ .real = .fromFixnum(1), .imag = .fromFlonum(3.0) };
    var c5: Compnum = .{ .real = .fromFlonum(1.0), .imag = .fromFlonum(2.0) };
    try std.testing.expect(!cv.isEqv(.fromCompnum(&c3)));
    try std.testing.expect(!cv.isEqv(.fromCompnum(&c4)));
    try std.testing.expect(!cv.isEqv(.fromCompnum(&c5)));
}

test "ratnum and compnum parts that are equal bignums in different objects are eqv?, and not eq?" {
    var limbs = [_]Limb{ 0, 1 };
    var b1: Bignum = .{ .limbs = &limbs, .positive = true };
    var b2: Bignum = .{ .limbs = &limbs, .positive = true };
    // 部分は `eqv?` で比べる。`eq?` で比べると、別のオブジェクトの bignum が別になる。
    var r1: Ratnum = .{ .numerator = .fromFixnum(1), .denominator = .fromBignum(&b1) };
    var r2: Ratnum = .{ .numerator = .fromFixnum(1), .denominator = .fromBignum(&b2) };
    try std.testing.expect(Value.fromRatnum(&r1).isEqv(.fromRatnum(&r2)));
    try std.testing.expect(!Value.fromRatnum(&r1).isEq(.fromRatnum(&r2)));
    var r3: Ratnum = .{ .numerator = .fromBignum(&b1), .denominator = .fromFixnum(3) };
    var r4: Ratnum = .{ .numerator = .fromBignum(&b2), .denominator = .fromFixnum(3) };
    try std.testing.expect(Value.fromRatnum(&r3).isEqv(.fromRatnum(&r4)));
    try std.testing.expect(!Value.fromRatnum(&r3).isEq(.fromRatnum(&r4)));
    var c1: Compnum = .{ .real = .fromBignum(&b1), .imag = .fromFixnum(1) };
    var c2: Compnum = .{ .real = .fromBignum(&b2), .imag = .fromFixnum(1) };
    try std.testing.expect(Value.fromCompnum(&c1).isEqv(.fromCompnum(&c2)));
    try std.testing.expect(!Value.fromCompnum(&c1).isEq(.fromCompnum(&c2)));
    var c3: Compnum = .{ .real = .fromFixnum(1), .imag = .fromBignum(&b1) };
    var c4: Compnum = .{ .real = .fromFixnum(1), .imag = .fromBignum(&b2) };
    try std.testing.expect(Value.fromCompnum(&c3).isEqv(.fromCompnum(&c4)));
    try std.testing.expect(!Value.fromCompnum(&c3).isEq(.fromCompnum(&c4)));
}

test "eq? holds of a flonum with the same bits, and of nothing else that differs" {
    // Why: R7RS 6.1 は数の `eq?` を実装依存とする。flonum は即値なので、`eqv?` と同じく
    // ビット列で比べる。
    try std.testing.expect(Value.fromFlonum(1.5).isEq(.fromFlonum(1.5)));
    try std.testing.expect(!Value.fromFlonum(1.5).isEq(.fromFlonum(2.5)));
    try std.testing.expect(!Value.fromFlonum(0.0).isEq(.fromFlonum(-0.0)));
    try std.testing.expect(!Value.fromFlonum(1.0).isEq(.fromFixnum(1)));
}

test "finding the root links the promises it passes straight to the root" {
    var a: Promise = .{ .done = false, .value = .unspecified_value, .forward = null };
    var b: Promise = .{ .done = false, .value = .unspecified_value, .forward = &a };
    var c: Promise = .{ .done = false, .value = .unspecified_value, .forward = &b };
    var d: Promise = .{ .done = false, .value = .unspecified_value, .forward = &c };
    try std.testing.expectEqual(&a, d.root());
    try std.testing.expectEqual(&a, d.forward.?);
    try std.testing.expectEqual(&a, c.forward.?);
    try std.testing.expectEqual(&a, b.forward.?);
    try std.testing.expect(a.forward == null);
}

test "only the frames that take one value ask for exactly one" {
    const node: Node = .{ .constant = .unspecified_value };
    const if_node: Node = .{ .@"if" = .{ .condition = &node, .consequent = &node, .alternative = null } };
    const assign: Node = .{ .local_set = .{ .address = .{ .depth = 0, .index = 0 }, .name = @fromBackingInt(@intCast(0)), .value = &node } };
    const global: Node = .{ .global_set = .{ .cell = undefined, .value = &node } };
    const call: Node = .{ .call = .{ .operator = &node, .operands = &.{} } };
    const sequence: Node = .{ .sequence = &.{ &node, &node } };
    const point: DynPoint = .{ .parent = null, .depth = 1, .current_handler = null, .kind = .{ .handler_shift = null } };
    const rewind: Rewind = .{ .target = null, .value = .unspecified_value, .ancestor = null };
    var parameter: Parameter = .{ .value = .unspecified_value, .converter = null };
    var promise: Promise = .{ .done = false, .value = .unspecified_value, .forward = null };
    const spread_args: Args = .{ .value = .unspecified_value, .next = null };
    const asks_one = [_]Kont.Step{
        .{ .branch = &if_node },
        .{ .local_set = &assign },
        .{ .local_define = &assign },
        .{ .global_set = &global },
        .{ .global_define = &global },
        .{ .call = .{ .call = &call, .args = null, .received = 0 } },
        .{ .make_parameter = .unspecified_value },
        .{ .parameterize_param = .{ .node = undefined, .index = 0, .pending = null } },
        .{ .parameterize_value = .{ .node = undefined, .index = 0, .pending = null, .param = &parameter } },
        .{ .parameterize_convert = .{ .node = undefined, .index = 0, .pending = null, .param = &parameter } },
        .{ .force_thunk = &promise },
    };
    for (asks_one) |step| try std.testing.expect(step.requiresOneValue());
    const takes_any = [_]Kont.Step{
        .{ .sequence = .{ .node = &sequence, .next = 1 } },
        .{ .dynamic_exit = null },
        .{ .spot_mark = .none },
        .{ .handler_return = .{ .dyn = null, .raised = .unspecified_value, .continuable = true } },
        .{ .wind_before = .{ .point = &point, .thunk = .unspecified_value } },
        .{ .wind_body = &point },
        .{ .wind_after = .unspecified_value },
        .{ .rewind = .{ .state = &rewind, .entered = null, .at = null } },
        .{ .values_receiver = .unspecified_value },
        .{ .spread = .{ .chain = &spread_args, .count = 0, .rest = .empty_list_value, .index = 0 } },
    };
    for (takes_any) |step| try std.testing.expect(!step.requiresOneValue());
}

test "allAscii looks at every byte" {
    try std.testing.expect(allAscii(""));
    try std.testing.expect(allAscii("abc\x00\x7f"));
    try std.testing.expect(!allAscii("\x80"));
    try std.testing.expect(!allAscii("abc\xff"));
    try std.testing.expect(!allAscii("あ"));
    try std.testing.expect(!allAscii("abcdefghijklあ"));
}

test "a string counts and indexes its characters, not its bytes" {
    const Case = struct { text: []const u8, characters: []const u21 };
    const cases = [_]Case{
        .{ .text = "", .characters = &.{} },
        .{ .text = "a", .characters = &.{'a'} },
        .{ .text = "abc", .characters = &.{ 'a', 'b', 'c' } },
        .{ .text = "あいう", .characters = &.{ 0x3042, 0x3044, 0x3046 } },
        .{ .text = "aあb", .characters = &.{ 'a', 0x3042, 'b' } },
        // 1バイトから4バイトまでの文字が混ざる。
        .{ .text = "aλあ𐀀z", .characters = &.{ 'a', 0x3BB, 0x3042, 0x10000, 'z' } },
        .{ .text = "𐀀𐀀", .characters = &.{ 0x10000, 0x10000 } },
        .{ .text = "\u{80}\u{7ff}\u{800}\u{ffff}\u{10ffff}", .characters = &.{ 0x80, 0x7FF, 0x800, 0xFFFF, 0x10FFFF } },
    };
    for (cases) |c| {
        var bytes: [64]u8 = undefined;
        @memcpy(bytes[0..c.text.len], c.text);
        // 本来のフラグ(ASCII だけなら立つ)と、立てない場合の両方の経路が同じ答えを返す。
        // ASCII の文字列で立てないのは、走査の経路を試すためである。
        for ([_]bool{ allAscii(c.text), false }) |flag| {
            const s: String = .{ .bytes = bytes[0..c.text.len], .is_ascii = flag };
            try std.testing.expectEqual(c.characters.len, s.length());
            for (c.characters, 0..) |ch, i| try std.testing.expectEqual(ch, s.charAt(i).?);
            try std.testing.expectEqual(null, s.charAt(c.characters.len));
            try std.testing.expectEqual(null, s.charAt(c.characters.len + 1));
            try std.testing.expectEqual(null, s.charAt(std.math.maxInt(usize)));
        }
    }
}

test "each kind answers only to its own accessor" {
    const sym: Value = .fromSymbol(@fromBackingInt(@intCast(3)));
    try std.testing.expectEqual(Kind.symbol, sym.kind());
    try std.testing.expectEqual(@as(SymbolId, @fromBackingInt(@intCast(3))), sym.asSymbol().?);
    try std.testing.expect(sym.asFixnum() == null);
    try std.testing.expect(sym.asPair() == null);
    try std.testing.expect(Value.fromFixnum(1).asSymbol() == null);
    try std.testing.expectEqual(Kind.boolean, Value.fromBool(true).kind());
    try std.testing.expectEqual(Kind.empty_list, Value.empty_list_value.kind());
}

test "procedures answer only to their own accessor" {
    const prim: Primitive = .{ .name = "p", .min_args = 0, .max_args = 0, .body = .{ .pure = struct {
        fn f(_: *const Services, _: []const Value) PrimitiveError!Value {
            return .unspecified_value;
        }
    }.f } };
    const pv: Value = .fromPrimitive(&prim);
    try std.testing.expectEqual(Kind.primitive, pv.kind());
    try std.testing.expectEqualStrings("p", pv.asPrimitive().?.name);
    try std.testing.expect(pv.asClosure() == null);
    try std.testing.expect(pv.isTrue());
    const body: Node = .{ .constant = .unspecified_value };
    const lambda: Lambda = .{ .arity = 0, .frame_size = 0, .body = &body };
    var closure: Closure = .{ .lambda = &lambda, .env = null };
    const cv: Value = .fromClosure(&closure);
    try std.testing.expectEqual(Kind.closure, cv.kind());
    try std.testing.expectEqual(&closure, cv.asClosure().?);
    try std.testing.expect(cv.asPrimitive() == null);
    try std.testing.expect(Value.fromFixnum(1).asClosure() == null);
}

test "a node tree and a continuation chain can be built from the layouts" {
    const x: SymbolId = @fromBackingInt(@intCast(0));
    const one: Node = .{ .constant = .fromFixnum(1) };
    const reference: Node = .{ .local_ref = .{ .address = .{ .depth = 1, .index = 2 }, .name = x } };
    const operands = [_]*const Node{&one};
    const call: Node = .{ .call = .{ .operator = &reference, .operands = &operands } };
    try std.testing.expectEqual(1, call.call.operands[0].constant.asFixnum().?);
    try std.testing.expectEqual(2, call.call.operator.local_ref.address.index);
    const branch: Node = .{ .@"if" = .{ .condition = &one, .consequent = &one, .alternative = null } };
    const base: Kont = .{ .next = null, .env = null, .depth = 1, .step = .{ .branch = &branch } };
    const top: Kont = .{ .next = &base, .env = null, .depth = base.depth + 1, .step = .{ .call = .{ .call = &call, .args = null, .received = 0 } } };
    try std.testing.expectEqual(2, top.depth);
    try std.testing.expectEqual(&base, top.next.?);
}

test "a primitive takes the numbers of arguments from its minimum to its maximum" {
    const nop = struct {
        fn f(_: *const Services, _: []const Value) PrimitiveError!Value {
            return .unspecified_value;
        }
    }.f;
    const one_or_two: Primitive = .{ .name = "a", .min_args = 1, .max_args = 2, .body = .{ .pure = &nop } };
    try std.testing.expect(!one_or_two.acceptsCount(0));
    try std.testing.expect(one_or_two.acceptsCount(1));
    try std.testing.expect(one_or_two.acceptsCount(2));
    try std.testing.expect(!one_or_two.acceptsCount(3));
    const none: Primitive = .{ .name = "b", .min_args = 0, .max_args = 0, .body = .{ .pure = &nop } };
    try std.testing.expect(none.acceptsCount(0));
    try std.testing.expect(!none.acceptsCount(1));
    // 上限がなければ、`u8` を超える個数でも受け付ける。
    const any: Primitive = .{ .name = "c", .min_args = 0, .max_args = null, .body = .{ .pure = &nop } };
    try std.testing.expect(any.acceptsCount(0));
    try std.testing.expect(any.acceptsCount(1000));
    const two_or_more: Primitive = .{ .name = "d", .min_args = 2, .max_args = null, .body = .{ .pure = &nop } };
    try std.testing.expect(!two_or_more.acceptsCount(1));
    try std.testing.expect(two_or_more.acceptsCount(2));
    try std.testing.expect(two_or_more.acceptsCount(1000));
    // `u8` の上限は、usize の個数と比べても回り込まない。
    const max: Primitive = .{ .name = "e", .min_args = 0, .max_args = 255, .body = .{ .pure = &nop } };
    try std.testing.expect(max.acceptsCount(255));
    try std.testing.expect(!max.acceptsCount(256));
}

test "a lambda takes exactly its arity, or with a rest parameter its arity or more" {
    const body: Node = .{ .constant = .unspecified_value };
    const two: Lambda = .{ .arity = 2, .frame_size = 2, .body = &body };
    try std.testing.expect(!two.acceptsCount(1));
    try std.testing.expect(two.acceptsCount(2));
    try std.testing.expect(!two.acceptsCount(3));
    const none: Lambda = .{ .arity = 0, .frame_size = 0, .body = &body };
    try std.testing.expect(none.acceptsCount(0));
    try std.testing.expect(!none.acceptsCount(1));
    // `(lambda (a b . r) ...)`: 2 個ちょうどから受け付け、上限はない。
    const two_or_more: Lambda = .{ .arity = 2, .rest = true, .frame_size = 3, .body = &body };
    try std.testing.expect(!two_or_more.acceptsCount(0));
    try std.testing.expect(!two_or_more.acceptsCount(1));
    try std.testing.expect(two_or_more.acceptsCount(2));
    try std.testing.expect(two_or_more.acceptsCount(3));
    try std.testing.expect(two_or_more.acceptsCount(1000));
    // `(lambda args ...)`: 0 個から受け付ける。
    const any: Lambda = .{ .arity = 0, .rest = true, .frame_size = 1, .body = &body };
    try std.testing.expect(any.acceptsCount(0));
    try std.testing.expect(any.acceptsCount(1000));
    // `u32` の個数は、usize の個数と比べても回り込まない。
    const wide: Lambda = .{ .arity = std.math.maxInt(u32), .frame_size = std.math.maxInt(u32), .body = &body };
    try std.testing.expect(wide.acceptsCount(std.math.maxInt(u32)));
    try std.testing.expect(!wide.acceptsCount(@as(usize, std.math.maxInt(u32)) + 1));
}

/// One of each kind of value, and a second distinct object for each kind that
/// lives in a place. The tests of `isEqv` compare every pair of them.
const Samples = struct {
    pair_a: Pair = .{ .car = .{ .fixnum = 1 }, .cdr = .empty_list },
    // 中身が pair_a と同じで、別の場所にある。
    pair_b: Pair = .{ .car = .{ .fixnum = 1 }, .cdr = .empty_list },
    bytes_a: [2]u8 = .{ 'h', 'i' },
    bytes_b: [2]u8 = .{ 'h', 'i' },
    string_a: String = undefined,
    string_b: String = undefined,
    items_a: [1]Value = .{.{ .fixnum = 1 }},
    items_b: [1]Value = .{.{ .fixnum = 1 }},
    vector_a: Vector = undefined,
    vector_b: Vector = undefined,
    // 中身が同じ2つのバイトベクタ。
    octets_a: [2]u8 = .{ 1, 2 },
    octets_b: [2]u8 = .{ 1, 2 },
    bytevector_a: Bytevector = undefined,
    bytevector_b: Bytevector = undefined,
    prim_a: Primitive = .{ .name = "a", .min_args = 0, .max_args = 0, .body = .{ .pure = &nop } },
    prim_b: Primitive = .{ .name = "a", .min_args = 0, .max_args = 0, .body = .{ .pure = &nop } },
    body: Node = .{ .constant = .unspecified },
    lambda: Lambda = undefined,
    closure_a: Closure = undefined,
    closure_b: Closure = undefined,
    message: String = undefined,
    condition_a: Condition = undefined,
    condition_b: Condition = undefined,
    // 名前とフィールドの数が同じ2つの型。
    record_type_a: RecordType = .{ .name = @fromBackingInt(@intCast(0)), .field_count = 1 },
    record_type_b: RecordType = .{ .name = @fromBackingInt(@intCast(0)), .field_count = 1 },
    fields_a: [1]Value = .{.{ .fixnum = 1 }},
    fields_b: [1]Value = .{.{ .fixnum = 1 }},
    record_a: Record = undefined,
    record_b: Record = undefined,
    // 同じ継続と列を捕捉した2つの継続。
    continuation_a: Continuation = .{ .kont = null, .dyn = null },
    continuation_b: Continuation = .{ .kont = null, .dyn = null },
    // 値も変換手続きも同じ2つのパラメータ。
    parameter_a: Parameter = .{ .value = .{ .fixnum = 1 }, .converter = null },
    parameter_b: Parameter = .{ .value = .{ .fixnum = 1 }, .converter = null },
    // 中身が同じ2つの複数値。
    values_items_a: [2]Value = .{ .{ .fixnum = 1 }, .{ .fixnum = 2 } },
    values_items_b: [2]Value = .{ .{ .fixnum = 1 }, .{ .fixnum = 2 } },
    multiple_values_a: MultipleValues = undefined,
    multiple_values_b: MultipleValues = undefined,
    // 状態が同じ2つの約束。
    promise_a: Promise = .{ .done = true, .value = .{ .fixnum = 1 }, .forward = null },
    promise_b: Promise = .{ .done = true, .value = .{ .fixnum = 1 }, .forward = null },
    // 向きも種類も中身も同じ2つのポート。
    port_a: Port = undefined,
    port_b: Port = undefined,

    fn nop(_: *const Services, _: []const Value) PrimitiveError!Value {
        return .unspecified_value;
    }

    /// Fills in what points into the struct itself. The struct must not move
    /// after this.
    fn link(self: *Samples) void {
        self.string_a = .{ .bytes = &self.bytes_a, .is_ascii = true };
        self.string_b = .{ .bytes = &self.bytes_b, .is_ascii = true };
        self.vector_a = .{ .items = &self.items_a };
        self.vector_b = .{ .items = &self.items_b };
        self.bytevector_a = .{ .bytes = &self.octets_a };
        self.bytevector_b = .{ .bytes = &self.octets_b };
        self.lambda = .{ .arity = 0, .frame_size = 0, .body = &self.body };
        self.closure_a = .{ .lambda = &self.lambda, .env = null };
        self.closure_b = .{ .lambda = &self.lambda, .env = null };
        self.message = .{ .bytes = &self.bytes_a, .is_ascii = true };
        // 中身が同じ2つの条件。
        self.condition_a = .{ .kind = .@"error", .message = .fromString(&self.message), .irritants = .empty_list_value };
        self.condition_b = .{ .kind = .@"error", .message = .fromString(&self.message), .irritants = .empty_list_value };
        // 型もフィールドの値も同じ2つのレコード。
        self.record_a = .{ .record_type = &self.record_type_a, .fields = &self.fields_a };
        self.record_b = .{ .record_type = &self.record_type_a, .fields = &self.fields_b };
        self.multiple_values_a = .{ .items = &self.values_items_a };
        self.multiple_values_b = .{ .items = &self.values_items_b };
        self.port_a = .{ .direction = .input, .element = .textual, .backing = .{ .memory = .{ .bytes = &self.bytes_a, .len = 2 } } };
        self.port_b = .{ .direction = .input, .element = .textual, .backing = .{ .memory = .{ .bytes = &self.bytes_b, .len = 2 } } };
    }

    /// Every sample, each different from all the others in the sense of `eqv?`.
    fn all(self: *Samples) [43]Value {
        return .{
            .fromFixnum(0),
            .fromFixnum(1),
            .fromFixnum(97),
            .fromFixnum(std.math.maxInt(i64)),
            .fromFixnum(std.math.minInt(i64)),
            .fromBool(true),
            .fromBool(false),
            .empty_list_value,
            .fromSymbol(@fromBackingInt(@intCast(0))),
            .fromSymbol(@fromBackingInt(@intCast(1))),
            .unspecified_value,
            .uninitialized_value,
            .fromCharacter('a'),
            .fromCharacter('b'),
            .{ .pair = &self.pair_a },
            .{ .pair = &self.pair_b },
            .fromString(&self.string_a),
            .fromString(&self.string_b),
            .fromVector(&self.vector_a),
            .fromVector(&self.vector_b),
            .fromBytevector(&self.bytevector_a),
            .fromBytevector(&self.bytevector_b),
            .fromPrimitive(&self.prim_a),
            .fromPrimitive(&self.prim_b),
            .fromClosure(&self.closure_a),
            .fromClosure(&self.closure_b),
            .fromCondition(&self.condition_a),
            .fromCondition(&self.condition_b),
            .fromRecordType(&self.record_type_a),
            .fromRecordType(&self.record_type_b),
            .fromRecord(&self.record_a),
            .fromRecord(&self.record_b),
            .fromContinuation(&self.continuation_a),
            .fromContinuation(&self.continuation_b),
            .fromParameter(&self.parameter_a),
            .fromParameter(&self.parameter_b),
            .fromMultipleValues(&self.multiple_values_a),
            .fromMultipleValues(&self.multiple_values_b),
            .eof_value,
            .fromPromise(&self.promise_a),
            .fromPromise(&self.promise_b),
            .fromPort(&self.port_a),
            .fromPort(&self.port_b),
        };
    }
};

test "a value is eqv? to itself and to nothing else among the samples" {
    var s: Samples = .{};
    s.link();
    const all = s.all();
    for (all, 0..) |a, i| {
        for (all, 0..) |b, j| {
            try std.testing.expectEqual(i == j, a.isEqv(b));
        }
    }
}

test "values of the kinds that are compared by what they are are eqv? when built apart" {
    try std.testing.expect(Value.fromFixnum(-7).isEqv(.fromFixnum(-7)));
    try std.testing.expect(Value.fromBool(true).isEqv(.fromBool(true)));
    try std.testing.expect(Value.fromBool(false).isEqv(.fromBool(false)));
    try std.testing.expect(Value.fromCharacter(0x3BB).isEqv(.fromCharacter(0x3BB)));
    const id: SymbolId = @fromBackingInt(@intCast(5));
    try std.testing.expect(Value.fromSymbol(id).isEqv(.fromSymbol(id)));
    try std.testing.expect(Value.empty_list_value.isEqv(.empty_list_value));
    try std.testing.expect(Value.unspecified_value.isEqv(.unspecified_value));
}

test "the same object is eqv? to itself, but an object with the same contents is not" {
    var s: Samples = .{};
    s.link();
    const pair: Value = .{ .pair = &s.pair_a };
    try std.testing.expect(pair.isEqv(.{ .pair = &s.pair_a }));
    try std.testing.expect(!pair.isEqv(.{ .pair = &s.pair_b }));
    const string: Value = .fromString(&s.string_a);
    try std.testing.expect(string.isEqv(.fromString(&s.string_a)));
    try std.testing.expect(!string.isEqv(.fromString(&s.string_b)));
    const vector: Value = .fromVector(&s.vector_a);
    try std.testing.expect(vector.isEqv(.fromVector(&s.vector_a)));
    try std.testing.expect(!vector.isEqv(.fromVector(&s.vector_b)));
    const bytes: Value = .fromBytevector(&s.bytevector_a);
    try std.testing.expect(bytes.isEqv(.fromBytevector(&s.bytevector_a)));
    try std.testing.expect(!bytes.isEqv(.fromBytevector(&s.bytevector_b)));
}

test "eq? agrees with eqv? on every pair of the samples" {
    // Why: R7RS 6.1 は、`eq?` が真を返してよいのは `eqv?` が真のときだけとする。サンプルには
    // 中身が同じ別のヒープの数が無いので、2つは一致する。分かれる組は、数の種類ごとのテストで確かめる。
    var s: Samples = .{};
    s.link();
    const all = s.all();
    for (all) |a| {
        for (all) |b| try std.testing.expectEqual(a.isEqv(b), a.isEq(b));
    }
}

test "a spot keeps the file, the line and the column, and is none when one does not fit" {
    const s: Spot = .init(3, 12, 7);
    try std.testing.expect(!s.isNone());
    try std.testing.expectEqual(3, s.file);
    try std.testing.expectEqual(12, s.line);
    try std.testing.expectEqual(7, s.column);
    // 幅の最大は収まり、1つ超えると位置なしになる。
    try std.testing.expect(!Spot.init(65535, 16777215, 16777215).isNone());
    try std.testing.expect(Spot.init(65536, 1, 1).isNone());
    try std.testing.expect(Spot.init(0, 16777216, 1).isNone());
    try std.testing.expect(Spot.init(0, 1, 16777216).isNone());
    // 行は 1 から数えるので、行 0 は位置なしの印と区別できない。
    try std.testing.expect(Spot.init(0, 0, 5).isNone());
    try std.testing.expect(Spot.none.isNone());
}

test "a call node without a place has none, and the spot is 8 bytes" {
    const operator: Node = .{ .constant = .unspecified_value };
    const call: Node = .{ .call = .{ .operator = &operator, .operands = &.{} } };
    try std.testing.expect(call.call.at.isNone());
    try std.testing.expectEqual(8, @sizeOf(Spot));
    // 位置は、すべての節点の大きさに入る(共用体)。一番大きい変種は、位置を持つ `Call` と、
    // 3つのポインタを持つ変種で、タグのぶんが足される(ADR-0054 の測定)。
    try std.testing.expectEqual(40, @sizeOf(Node));
    try std.testing.expectEqual(32, @sizeOf(Call));
}
