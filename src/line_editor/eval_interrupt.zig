//! Interrupt request for an evaluation in the interactive REPL: `SIGINT` on POSIX, `Ctrl-C` console event on Windows.
//!
//! 対話の REPL は、1行を読む間だけ端末を生モードにし、評価の間は元に戻す。元の端末では `Ctrl-C` が
//! 信号(Windows ではコンソールの制御イベント)になる。このファイルは、評価の間だけ、その `Ctrl-C` を
//! 受けるハンドラを入れ、割り込みの印(`Interpreter.ctx.interrupt`)を立てる。評価を捨てるのは
//! 印を見た側(`src/main.zig` の `evalInSlices`)で、ハンドラは印を立てるだけである(ADR-0057)。
//!
//! - `arm`: ハンドラを入れる。評価を始める前に呼ぶ。
//! - `disarm`: 前のハンドラに戻す。何度呼んでも安全である。
//!
//! 印が降りないうちに2回目の `Ctrl-C` が来たら、ハンドラは既定の動作に戻し、プロセスを終わらせる。
//! 印は機械が1歩ごとに見て降ろすので、降りないのは、機械の歩の外(マクロの展開、リーダ、入れ子の
//! 実行、長く走る組み込みの手続き)にいる間である。止まらない評価から抜ける手段を残すためである。
//!
//! 起動時に `SIGINT` が無視されていた場合(`nohup` やバックグラウンド実行)は、ハンドラを入れず、
//! 無視のままにする。利用者が頼んだ振る舞いを壊さないためである(`term_posix.zig` と同じ規則)。
//!
//! Windows と POSIX 以外では、コンパイルは通り、`arm` は何もしない。

const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

/// 2回目の `Ctrl-C` で、端末を戻すために呼ぶ(`restoreActive`)。
///
/// Why: 全画面の表示(TUI)は、評価の間も代替画面とスクロール領域を持つ。2回目の `Ctrl-C` は、この
/// ファイルのハンドラがプロセスを終わらせるので、端末の部品のハンドラ(`term_posix.zig` の
/// `onFatalSignal`)に届かず、代替画面が残る。生モードも代替画面も無いときは、何もしない。
const term_os = if (builtin.os.tag == .windows) @import("term_windows.zig") else @import("term_posix.zig");

/// Whether this OS has an implementation here.
pub const supported = switch (builtin.os.tag) {
    .wasi, .freestanding => false,
    else => true,
};

/// The flag a request sets: `Context.interrupt` of the interpreter that is evaluating.
pub const Request = std.atomic.Value(bool);

/// The address of the flag the handler sets, or 0 when not armed.
///
/// Why: ハンドラは引数を持てないので、立てる対象はプロセス全体の状態に置く。アドレスを整数で持つのは、
/// 信号のハンドラから読める、ロックの無い原子的な値にするためである。
var target: std.atomic.Value(usize) = .init(0);

/// Sets the flag, and reports whether it was set already (the second `Ctrl-C` before the flag was taken down).
///
/// 対象が無い(`arm` が呼ばれていない、または `disarm` のあと)ときは、何もせず偽を返す。
fn raiseRequest() bool {
    const addr = target.load(.acquire);
    if (addr == 0) return false;
    const flag: *Request = @ptrFromInt(addr);
    return flag.swap(true, .monotonic);
}

// ---- POSIX ----

var previous_action: posix.Sigaction = undefined;
var installed: bool = false;

fn onSigint(sig: posix.SIG) callconv(.c) void {
    if (!raiseRequest()) return;
    // 印が降りないままの2回目。端末を戻してから、既定の動作に戻して、同じ信号を自分に送り直す
    // (`term_posix.zig` の `onFatalSignal` と同じ形。親のシェルから見た終了の状態が、信号で死んだものになる)。
    term_os.restoreActive();
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &dfl, null);
    posix.raise(sig) catch {};
}

// ---- Windows ----

const Bool = i32;

/// kernel32 の関数。`term_windows.zig` と同じく、`std.os.windows` が公開していないものを宣言する。
/// Why: 宣言は、参照されたときだけ解析される。Windows 以外のビルドは、ここに届かない。
const k32 = struct {
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) Bool, add: Bool) callconv(.winapi) Bool;
};

const ctrl_c_event: u32 = 0;

/// Sets the request on `Ctrl-C`. Runs on another thread of the process.
///
/// 1回目は処理したことにして(TRUE)、プロセスを終わらせない。印が降りないままの2回目は、処理しない
/// (FALSE)ので、既定の処理が走り、プロセスが終わる。`Ctrl-Break` など、他のイベントにも触れない。
fn onCtrlEvent(event: u32) callconv(.winapi) Bool {
    if (event != ctrl_c_event) return 0;
    if (!raiseRequest()) return 1;
    // 印が降りないままの2回目。既定の処理がプロセスを終わらせる前に、端末を戻す。
    term_os.restoreActive();
    return 0;
}

// ---- boundary ----

/// Starts routing `Ctrl-C` to `flag`: it is set when the key is pressed.
///
/// 評価を始める前(印を降ろしてから)に呼ぶ。すでに有効なら、対象を差し替える。
pub fn arm(flag: *Request) void {
    if (!supported) return;
    // Why: 前の評価の終わり際に届いた要求は、機械が見ないまま印に残りうる。残ったまま新しい評価の
    // 最初の `Ctrl-C` が来ると、「印が降りないうちの2回目」と判定され、プロセスが終わる。対象を
    // 差す前に降ろして、新しい評価の1回目を1回目として扱う(ADR-0057)。
    flag.store(false, .monotonic);
    target.store(@intFromPtr(flag), .release);
    if (builtin.os.tag == .windows) {
        if (!installed) installed = k32.SetConsoleCtrlHandler(onCtrlEvent, 1) != 0;
        return;
    }
    if (installed) return;
    var old: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &old);
    // 無視されていた信号は、そのままにする(上の doc コメント)。印は立たず、`Ctrl-C` は何も起こさない。
    if (old.handler.handler == posix.SIG.IGN) return;
    previous_action = old;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSigint },
        .mask = posix.sigemptyset(),
        // `SA_RESTART` を付けない。入力待ちの `read` を、`EINTR` で戻らせるためである。
        .flags = 0,
    };
    posix.sigaction(.INT, &act, null);
    installed = true;
}

/// Whether `arm` has pointed the handler at a flag and `disarm` has not taken it back.
///
/// 起動時に `SIGINT` が無視されていて、ハンドラを入れなかったときも、真である(対象は差している)。
pub fn isArmed() bool {
    return target.load(.acquire) != 0;
}

/// Puts back what `arm` replaced. Safe to call more than once, and when `arm` did nothing.
pub fn disarm() void {
    if (!supported) return;
    target.store(0, .release);
    if (!installed) return;
    installed = false;
    if (builtin.os.tag == .windows) {
        _ = k32.SetConsoleCtrlHandler(onCtrlEvent, 0);
        return;
    }
    posix.sigaction(.INT, &previous_action, null);
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

/// `SIGINT` の設定を、試験の前に既定に揃える。起動したプロセスが無視にしていても、引き継がない
/// (docs/review/process-lessons.md の `term_posix` の件)。戻す設定を返す。
fn sigintToDefault() posix.Sigaction {
    var old: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &old);
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &dfl, null);
    return old;
}

test "a pressed Ctrl-C sets the flag, and disarm puts the previous handler back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const old = sigintToDefault();
    defer posix.sigaction(.INT, &old, null);
    var flag: Request = .init(false);
    arm(&flag);
    defer disarm();
    var during: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &during);
    try testing.expect(during.handler.handler == onSigint);
    try testing.expect(during.flags & std.os.linux.SA.RESTART == 0);
    try posix.raise(.INT);
    try testing.expect(flag.load(.monotonic));
    disarm();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.DFL);
    // 2回呼んでも害は無い。
    disarm();
}

test "arm takes down a request left over from the previous evaluation, so the first Ctrl-C of the new one is a first" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const old = sigintToDefault();
    defer posix.sigaction(.INT, &old, null);
    var flag: Request = .init(true);
    arm(&flag);
    defer disarm();
    try testing.expect(!flag.load(.monotonic));
    // 1回目として扱われ、プロセスは終わらずに、印が立つ。
    try posix.raise(.INT);
    try testing.expect(flag.load(.monotonic));
}

test "isArmed is true between arm and disarm only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const old = sigintToDefault();
    defer posix.sigaction(.INT, &old, null);
    var flag: Request = .init(false);
    try testing.expect(!isArmed());
    arm(&flag);
    try testing.expect(isArmed());
    disarm();
    try testing.expect(!isArmed());
}

test "after disarm, a request does not reach the flag" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const old = sigintToDefault();
    defer posix.sigaction(.INT, &old, null);
    var flag: Request = .init(false);
    arm(&flag);
    disarm();
    // ハンドラは外れている。印への書き込みも、対象を外した時点で届かない。
    try testing.expect(!raiseRequest());
    try testing.expect(!flag.load(.monotonic));
}

test "a Ctrl-C ignored when armed stays ignored, and sets nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const old = sigintToDefault();
    defer posix.sigaction(.INT, &old, null);
    const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &ign, null);
    var flag: Request = .init(false);
    arm(&flag);
    defer disarm();
    var during: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &during);
    try testing.expect(during.handler.handler == posix.SIG.IGN);
    try posix.raise(.INT);
    try testing.expect(!flag.load(.monotonic));
    disarm();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.IGN);
}

test "a second Ctrl-C while the flag is still set ends the process by the signal, and one after the flag was taken down does not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    // 子の終わり方を、(1) 印を降ろさずに2回、(2) 間に印を降ろして2回、の2通りで見る。
    for ([_]bool{ false, true }) |taken_down_between| {
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        if (rc == 0) {
            // 子: 起動したプロセスの設定を引き継がないよう、先に既定に揃える(上の `sigintToDefault`)。
            // 何かが違えば、信号で死なずに、終了の状態 99 で終わる。
            _ = sigintToDefault();
            var flag: Request = .init(false);
            arm(&flag);
            _ = linux.kill(linux.getpid(), .INT);
            if (taken_down_between) flag.store(false, .monotonic);
            _ = linux.kill(linux.getpid(), .INT);
            // ここに来たのは、2回目で死ななかった場合。印が降りていたなら、それが正しい。
            linux.exit_group(if (taken_down_between and flag.load(.monotonic)) 0 else 99);
        }
        var status: i32 = 0;
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
        const st: u32 = @bitCast(status);
        if (taken_down_between) {
            try testing.expect(linux.W.IFEXITED(st));
            try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(st));
        } else {
            try testing.expect(linux.W.IFSIGNALED(st));
            try testing.expectEqual(@as(posix.SIG, .INT), linux.W.TERMSIG(st));
        }
    }
}

test "a second Ctrl-C leaves the alternate screen before it ends the process (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const term_posix = @import("term_posix.zig");
    const pty = try term_posix.Pty.open();
    defer pty.close();
    const rc = linux.fork();
    if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
    if (rc == 0) {
        // 子: 評価の間のように、代替画面に入り、生モードは無い。印を降ろさずに `SIGINT` を2回受ける。
        _ = sigintToDefault();
        _ = term_posix.AltScreen.enter(pty.slave) catch linux.exit_group(98);
        var flag: Request = .init(false);
        arm(&flag);
        _ = linux.kill(linux.getpid(), .INT);
        _ = linux.kill(linux.getpid(), .INT);
        linux.exit_group(99);
    }
    var status: i32 = 0;
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
    const st: u32 = @bitCast(status);
    try testing.expect(linux.W.IFSIGNALED(st));
    try testing.expectEqual(@as(posix.SIG, .INT), linux.W.TERMSIG(st));
    var buf: [64]u8 = undefined;
    const both = term_posix.alt_screen_on ++ term_posix.alt_screen_off;
    try testing.expectEqualStrings(both, try pty.readWritten(&buf, both.len));
}

test "raiseRequest sets the flag and reports whether it was set already, on any OS" {
    // 両方の OS のハンドラが使う、印の立て方。Windows のハンドラ自体(`onCtrlEvent`)は、実機でしか
    // 試せない(9y)。
    var flag: Request = .init(false);
    target.store(@intFromPtr(&flag), .release);
    defer target.store(0, .release);
    try testing.expect(!raiseRequest());
    try testing.expect(flag.load(.monotonic));
    try testing.expect(raiseRequest());
    flag.store(false, .monotonic);
    try testing.expect(!raiseRequest());
}
