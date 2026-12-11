//! Windows console boundary of the line editor: raw mode, byte input, terminal width.
//!
//! 行編集(docs/plans/0021-stage7-8-early-parts.md の 7i、ADR-0049)の中で、Windows の OS に
//! 触れるコードはこのファイルに閉じる。境界は `term_posix.zig`(7h)と同じである。
//!
//! - `isInteractive`: 入力と出力の両方がコンソールか。そうでなければ、呼び出し側は `dumb` を使う。
//! - `RawMode.enter` と `RawMode.leave`: 生モードに入る、元に戻す。
//! - `RawMode.read`: 入力から複数バイトを読む。
//! - `RawMode.enableBracketedPaste`: 括弧つき貼り付け(9d)を有効にする。戻す経路は、生モードと同じ。
//! - `columns`: コンソールの幅(列数)を取る。
//! - `rows`: コンソールの見えている窓の高さ(行数)を取る。分からないときは null である。
//!
//! 違いは `RawMode.enter` の引数だけである。Windows のコンソールは、入力と出力のハンドルが別の
//! モードを持つので、両方を受け取る。
//!
//! Windows 以外では、コンパイルは通り、`isInteractive` は常に false、`RawMode.enter` は
//! `error.Unsupported` を返す。モードの計算(`rawInputMode` など)は純粋な関数なので、どの OS でも
//! テストできる。
//!
//! 元に戻す経路は3つある。正常(`defer raw.leave()`)、コンソールの終了イベント(`Ctrl-Break`、
//! ウィンドウを閉じる、ログオフ、シャットダウン。ハンドラが戻してから既定の処理に任せる)、panic
//! (`restoreActive`)である。コンソールのモードは、プロセスが終わっても親のシェルに残りうる。

const std = @import("std");
const builtin = @import("builtin");

/// Whether this OS has a raw mode implementation here.
pub const supported = builtin.os.tag == .windows;

/// 端末の幅が分からないときに、呼び出し側が使う列数。
pub const default_columns: u16 = 80;

/// Windows の `HANDLE`(`std.os.windows.HANDLE` と同じ型)。Windows 以外でも宣言できるよう、
/// 標準ライブラリの型名を使わずに書く。
pub const Handle = *anyopaque;

pub const EnterError = error{
    /// この OS では生モードを実装していない。
    Unsupported,
    /// 入力か出力が、コンソールでない。
    NotATerminal,
    /// すでに別の `RawMode` が有効である(戻す対象を1つに保つため、同時には1つだけ持てる)。
    AlreadyActive,
    /// コンソールのモードを読み書きできなかった。
    Unexpected,
};

pub const ReadError = error{
    /// 読み取りに失敗した(コンソールが切れたなど)。呼び出し側は入力の終わりとして扱ってよい。
    InputOutput,
    Unexpected,
};

const ENABLE_PROCESSED_INPUT: u32 = 0x0001;
const ENABLE_LINE_INPUT: u32 = 0x0002;
const ENABLE_ECHO_INPUT: u32 = 0x0004;
const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
const ENABLE_PROCESSED_OUTPUT: u32 = 0x0001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;

/// UTF-8 のコードページ。
const CP_UTF8: u32 = 65001;

/// The input mode that raw mode sets. Kept as a pure function so it can be tested on any OS.
///
/// Why: 行入力(`ENABLE_LINE_INPUT`)とエコーを切り、`ENABLE_PROCESSED_INPUT` も切る。切ると
/// `Ctrl-C` は、シグナル(コンソールの終了イベント)にならず 0x03 のバイトで届く(7h の
/// `ISIG` と同じ。7j が、編集中の行を捨てる操作に割り当てる)。`ENABLE_VIRTUAL_TERMINAL_INPUT` を
/// 立てると、矢印キーなどが VT のシーケンス(`ESC [ A` など)で届き、7a のキー解読がそのまま読める。
/// 他のビット(`ENABLE_QUICK_EDIT_MODE` など)は、利用者の設定なので変えない。
pub fn rawInputMode(base: u32) u32 {
    var m = base;
    m &= ~(ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT);
    m |= ENABLE_VIRTUAL_TERMINAL_INPUT;
    return m;
}

/// The output mode that raw mode sets.
///
/// Why: 再描画が出す `CSI` のシーケンスを解釈させるために、`ENABLE_VIRTUAL_TERMINAL_PROCESSING` を
/// 立てる。`DISABLE_NEWLINE_AUTO_RETURN` は立てない(`\n` で行頭へ戻る既存の出力を保つ。標準ライブラリの
/// `enableAnsiEscapeCodes` も同じ理由で立てない)。
pub fn rawOutputMode(base: u32) u32 {
    return base | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING;
}

/// `GetConsoleScreenBufferInfo` の結果。
const ScreenBufferInfo = extern struct {
    size_x: i16,
    size_y: i16,
    cursor_x: i16,
    cursor_y: i16,
    attributes: u16,
    window_left: i16,
    window_top: i16,
    window_right: i16,
    window_bottom: i16,
    max_x: i16,
    max_y: i16,
};

/// The visible width of the console window, or null when the info is not usable.
///
/// Why: バッファの幅(`size_x`)ではなく、見えているウィンドウの幅を使う。バッファは、ウィンドウより
/// 広いことがある(横にスクロールする設定)。そのとき、バッファの幅で描くと、行が見える範囲を超える。
fn visibleColumns(info: ScreenBufferInfo) ?u16 {
    const w = @as(i32, info.window_right) - @as(i32, info.window_left) + 1;
    if (w <= 0 or w > std.math.maxInt(u16)) return null;
    return @intCast(w);
}

/// The visible height of the console window in rows, or null when the info is not usable.
///
/// Why: バッファの高さ(`size_y`)ではなく、見えているウィンドウの高さを使う。バッファは、スクロールバック
/// を含むので、ウィンドウよりずっと高い。バッファの高さを窓の大きさに使うと、画面に収まらない。
/// `visibleColumns` と同じ `GetConsoleScreenBufferInfo` の結果(`window_top` と `window_bottom`)から取る。
fn visibleRows(info: ScreenBufferInfo) ?u16 {
    const h = @as(i32, info.window_bottom) - @as(i32, info.window_top) + 1;
    if (h <= 0 or h > std.math.maxInt(u16)) return null;
    return @intCast(h);
}

const Bool = i32;

/// kernel32 の関数。`std.os.windows` は、これらのコンソール関数を公開していない(0.17.0)。
/// Why: 宣言は、参照されたときだけ解析される。Windows 以外のビルドは、ここに届かない。
const k32 = struct {
    extern "kernel32" fn GetConsoleMode(console: Handle, mode: *u32) callconv(.winapi) Bool;
    extern "kernel32" fn SetConsoleMode(console: Handle, mode: u32) callconv(.winapi) Bool;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCP(cp: u32) callconv(.winapi) Bool;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) Bool;
    extern "kernel32" fn GetConsoleScreenBufferInfo(console: Handle, info: *ScreenBufferInfo) callconv(.winapi) Bool;
    extern "kernel32" fn ReadFile(file: Handle, buf: [*]u8, len: u32, read: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) Bool;
    extern "kernel32" fn WriteFile(file: Handle, buf: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) Bool;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) Bool, add: Bool) callconv(.winapi) Bool;
    extern "kernel32" fn WaitForSingleObject(handle: Handle, milliseconds: u32) callconv(.winapi) u32;
};

const WAIT_OBJECT_0: u32 = 0;
const WAIT_ABANDONED: u32 = 0x00000080;
const WAIT_TIMEOUT: u32 = 0x00000102;
const WAIT_FAILED: u32 = 0xFFFFFFFF;

const ERROR_BROKEN_PIPE: u32 = 109;

fn stdHandle(comptime which: enum { in, out }) Handle {
    const file = switch (which) {
        .in => std.Io.File.stdin(),
        .out => std.Io.File.stdout(),
    };
    return file.handle;
}

fn isConsole(h: Handle) bool {
    if (!supported) return false;
    var mode: u32 = undefined;
    return k32.GetConsoleMode(h, &mode) != 0;
}

/// Whether both stdin and stdout are consoles, which is when the rich editor can run.
///
/// Why: mintty や Cygwin の疑似端末、パイプ、ファイルは、コンソールではない。そこでは `dumb` を使う。
pub fn isInteractive(io: std.Io) bool {
    _ = io;
    if (!supported) return false;
    return isConsole(stdHandle(.in)) and isConsole(stdHandle(.out));
}

/// Returns the visible width in columns of the console behind `out`, or null when it cannot be told.
pub fn columns(out: Handle) ?u16 {
    if (!supported) return null;
    var info: ScreenBufferInfo = undefined;
    if (k32.GetConsoleScreenBufferInfo(out, &info) == 0) return null;
    return visibleColumns(info);
}

/// Returns the visible height in rows of the console behind `out`, or null when it cannot be told.
///
/// 呼び出しは `GetConsoleScreenBufferInfo` の1回で、描画のたびに呼んでよい費用かは、9c-2 が測る。
pub fn rows(out: Handle) ?u16 {
    if (!supported) return null;
    var info: ScreenBufferInfo = undefined;
    if (k32.GetConsoleScreenBufferInfo(out, &info) == 0) return null;
    return visibleRows(info);
}

/// 戻す対象。コンソールの終了イベントのハンドラは引数を持てないので、プロセス全体の状態に置く。
/// `active` が true の間だけ、他の値は有効である。同時に有効にできるのは1つだけで、`enter` が
/// `AlreadyActive` で拒む。
const Saved = struct {
    in: Handle,
    out: Handle,
    in_mode: u32,
    out_mode: u32,
    in_cp: u32,
    out_cp: u32,
};

var active: std.atomic.Value(bool) = .init(false);
var active_saved: Saved = undefined;
var ctrl_handler_installed: bool = false;

/// 括弧つき貼り付けの有効化と無効化の列(`term_posix.zig` と同じ)。
pub const bracketed_paste_on = "\x1b[?2004h";
pub const bracketed_paste_off = "\x1b[?2004l";

/// 括弧つき貼り付けを有効にしているか。`restore` が、有効にしていたときだけ無効の列を書く。
var paste_enabled: std.atomic.Value(bool) = .init(false);

fn writeConsole(h: Handle, bytes: []const u8) void {
    if (!supported) return;
    var n: u32 = 0;
    _ = k32.WriteFile(h, bytes.ptr, @intCast(bytes.len), &n, null);
}

/// The console calls the restore paths make: kernel32 on Windows.
///
/// Why: 戻す経路の呼び出しの順(列を書く、モードを戻す)を、Windows の実機なしで試すため、呼び出しを
/// 型の引数で差し替えられるようにする。テストは、呼び出しを記録する型を渡す。
const KernelConsole = struct {
    fn setMode(h: Handle, mode: u32) void {
        _ = k32.SetConsoleMode(h, mode);
    }
    fn setInputCodePage(cp: u32) void {
        _ = k32.SetConsoleCP(cp);
    }
    fn setOutputCodePage(cp: u32) void {
        _ = k32.SetConsoleOutputCP(cp);
    }
    fn write(h: Handle, bytes: []const u8) void {
        writeConsole(h, bytes);
    }
};

fn restore(comptime C: type, s: Saved) void {
    // 出力のモードを戻す前に書く(VT の処理が有効なうちに、列を解釈させる)。
    if (paste_enabled.swap(false, .acq_rel)) C.write(s.out, bracketed_paste_off);
    C.setMode(s.in, s.in_mode);
    C.setMode(s.out, s.out_mode);
    C.setInputCodePage(s.in_cp);
    C.setOutputCodePage(s.out_cp);
}

/// Puts the console back to the state `RawMode.enter` saved, when raw mode is active.
///
/// 終了イベントのハンドラ(別のスレッドで走る)からも呼ばれるので、メモリの確保や標準ライブラリの
/// 入出力を使わない。有効でなければ何もしない。
pub fn restoreActive() void {
    if (!supported) return;
    restoreActiveWith(KernelConsole);
}

fn restoreActiveWith(comptime C: type) void {
    // Why: 生モードを先に戻し、そのあとで代替画面を出る(ADR-0062 の決定4)。代替画面は、入る前のモード(VT の処理が無効でも
    // ありうる)を持ち、生モードは、代替画面に入ったあとのモード(VT が有効)を保存している。逆の順にすると、
    // 最後に生モードの保存したモードが残り、VT の処理が有効なまま、シェルへ戻る。この順なら、括弧つき
    // 貼り付けを無効にする列も、代替画面を出る列も、VT の処理が有効なうちに書ける。
    // `swap` で印を降ろすので、このあとで読み取りの側が `RawMode.leave` に進んでも(コンソールの終了
    // イベントのハンドラは別のスレッドで走る)、保存したモードを戻し直さない。
    if (active.swap(false, .acq_rel)) restore(C, active_saved);
    leaveAlternateScreen(C);
}

/// 代替画面に入る、出る列(`term_posix.zig` と同じ)。
pub const alt_screen_on = "\x1b[?1049h";
pub const alt_screen_off = "\x1b[r\x1b[?25h\x1b[?1049l";

/// 代替画面に入っているか。`leaveAlternateScreen` が、入っていたときだけ出る列を書く。
var alt_active: std.atomic.Value(bool) = .init(false);
/// 代替画面に入った出力のハンドルと、入る前の出力のモード。`alt_active` が true の間だけ有効である。
var alt_out: Handle = undefined;
var alt_saved_mode: u32 = 0;

/// Leaves the alternate screen, and puts the output mode back. Does nothing when it was not entered.
///
/// 終了イベントのハンドラ(別のスレッドで走る)からも呼ばれるので、メモリの確保や標準ライブラリの
/// 入出力を使わない。出る列は、VT の処理が有効なうちに書き、そのあとでモードを戻す。
fn leaveAlternateScreen(comptime C: type) void {
    if (!alt_active.swap(false, .acq_rel)) return;
    C.write(alt_out, alt_screen_off);
    C.setMode(alt_out, alt_saved_mode);
}

/// コンソールの終了イベントのハンドラを使っている持ち主の数(`RawMode` と `AltScreen`)。
var ctrl_users: u32 = 0;

fn acquireCtrlHandler() void {
    if (ctrl_users == 0) {
        if (k32.SetConsoleCtrlHandler(onCtrlEvent, 1) != 0) ctrl_handler_installed = true;
    }
    ctrl_users += 1;
}

fn releaseCtrlHandler() void {
    if (ctrl_users == 0) return;
    ctrl_users -= 1;
    if (ctrl_users == 0 and ctrl_handler_installed) {
        _ = k32.SetConsoleCtrlHandler(onCtrlEvent, 0);
        ctrl_handler_installed = false;
    }
}

/// The alternate screen of a full-screen presentation (the TUI). `term_posix.zig` の `AltScreen` と同じ形である。
///
/// 出力のハンドルの VT の処理を有効にしてから入り(`RawMode` は1行ごとに出入りして、そのたびに出力の
/// モードを保存して戻すので、先に有効にしておくと、戻る先も有効になる)、`leave` で元のモードに戻す。
/// 動作は、Windows の実機では確かめていない(スライス 9y と同じ扱い)。
pub const AltScreen = struct {
    left: bool = false,

    pub fn enter(out: Handle) EnterError!AltScreen {
        if (!supported) return error.Unsupported;
        if (alt_active.load(.acquire)) return error.AlreadyActive;
        var mode: u32 = undefined;
        if (k32.GetConsoleMode(out, &mode) == 0) return error.NotATerminal;
        alt_out = out;
        alt_saved_mode = mode;
        if (k32.SetConsoleMode(out, rawOutputMode(mode)) == 0) return error.Unexpected;
        alt_active.store(true, .release);
        acquireCtrlHandler();
        writeConsole(out, alt_screen_on);
        return .{};
    }

    /// Leaves the alternate screen and removes the event handler. Safe to call more than once.
    pub fn leave(self: *AltScreen) void {
        if (!supported) return;
        if (self.left) return;
        self.left = true;
        leaveAlternateScreen(KernelConsole);
        releaseCtrlHandler();
    }
};

/// Waits until the console input `in` has input, or `timeout_ms` milliseconds pass. Returns whether there is input.
///
/// 入力のハンドルは、読めるイベントが溜まると待ちを抜ける。キー以外のイベントでも抜けうるかは、
/// 実機では確かめていない(抜けたあとの `ReadFile` が止まる可能性は、9y と同じく未確認である)。
/// 待ちが失敗したときも、真を返す(`readableAfterWait`)。
pub fn waitReadable(in: Handle, timeout_ms: u32) bool {
    if (!supported) return true;
    return readableAfterWait(k32.WaitForSingleObject(in, timeout_ms));
}

/// Reports whether the process stopped and went on again: never, on the Windows console.
///
/// `term_posix.zig` の `takeResumed` と同じ形の境界である。Windows のコンソールには、`SIGTSTP` にあたる
/// 一時停止が無い。
pub fn takeResumed() bool {
    return false;
}

/// Whether the result of `WaitForSingleObject` lets the caller go on to read.
///
/// 時間切れ(`WAIT_TIMEOUT`)のときだけ偽を返す。待ちが失敗したとき(`WAIT_FAILED`)も真を返し、呼び出し側は
/// 続けて読み、失敗は読み取りが報告する(`term_posix.zig` の `waitReadable` と同じ約束)。偽を返すと、
/// 呼び出し側の待ちのループ(`OsTerminal.readByteFn`)が、すぐ返る失敗を待ち時間なしで繰り返す。
fn readableAfterWait(result: u32) bool {
    return result != WAIT_TIMEOUT;
}

/// Restores the console on `Ctrl-Break`, closing the window, logoff and shutdown, then lets the
/// default handling end the process (returns FALSE).
fn onCtrlEvent(event: u32) callconv(.winapi) Bool {
    switch (event) {
        1, 2, 5, 6 => restoreActive(),
        else => {},
    }
    return 0;
}

/// A console in raw mode.
pub const RawMode = struct {
    saved: Saved,
    left: bool = false,

    /// Puts the console in raw mode. `in` is the input handle (normally stdin) and `out` the output
    /// handle (normally stdout).
    pub fn enter(in: Handle, out: Handle) EnterError!RawMode {
        if (!supported) return error.Unsupported;
        if (active.load(.acquire)) return error.AlreadyActive;
        var in_mode: u32 = undefined;
        var out_mode: u32 = undefined;
        if (k32.GetConsoleMode(in, &in_mode) == 0) return error.NotATerminal;
        if (k32.GetConsoleMode(out, &out_mode) == 0) return error.NotATerminal;
        const saved: Saved = .{
            .in = in,
            .out = out,
            .in_mode = in_mode,
            .out_mode = out_mode,
            .in_cp = k32.GetConsoleCP(),
            .out_cp = k32.GetConsoleOutputCP(),
        };
        active_saved = saved;
        active.store(true, .release);
        errdefer {
            restore(KernelConsole, saved);
            active.store(false, .release);
        }
        // Why: VT の入力は、入力のコードページの文字として届く。UTF-8 にしないと、ASCII でない文字が
        // 7a のキー解読に届かない。出力も、再描画が UTF-8 で書くので揃える。どちらも、`leave` が戻す。
        _ = k32.SetConsoleCP(CP_UTF8);
        _ = k32.SetConsoleOutputCP(CP_UTF8);
        if (k32.SetConsoleMode(in, rawInputMode(in_mode)) == 0) return error.Unexpected;
        if (k32.SetConsoleMode(out, rawOutputMode(out_mode)) == 0) return error.Unexpected;
        acquireCtrlHandler();
        return .{ .saved = saved };
    }

    /// Puts the console back and removes the event handler. Safe to call more than once.
    pub fn leave(self: *RawMode) void {
        if (!supported) return;
        if (self.left) return;
        self.leaveWith(KernelConsole);
        releaseCtrlHandler();
    }

    fn leaveWith(self: *RawMode, comptime C: type) void {
        self.left = true;
        // `restoreActive` が先に戻していたら(印が降りていたら)、戻し直さない。
        if (active.swap(false, .acq_rel)) restore(C, self.saved);
    }

    /// Turns bracketed paste on, on the console `out`. `leave`, a console event and `restoreActive`
    /// turn it off again (through `restore`).
    ///
    /// Why: `rawOutputMode` が VT の処理を有効にしているので、列は端末(Windows Terminal など)へ
    /// 届く。対応しない端末(古いコンソールのホスト)は、列を無視するので、貼り付けは、これまでどおり
    /// 1文字ずつ届く。この関数の動作は、Windows の実機では確かめていない(9y)。
    pub fn enableBracketedPaste(self: *const RawMode, out: Handle) void {
        if (!supported) return;
        if (self.left) return;
        paste_enabled.store(true, .release);
        writeConsole(out, bracketed_paste_on);
    }

    /// Reads at least one byte, up to `buf.len`. Returns 0 at the end of input.
    pub fn read(self: *const RawMode, buf: []u8) ReadError!usize {
        if (!supported) return 0;
        if (buf.len == 0) return 0;
        var n: u32 = 0;
        const len: u32 = @intCast(@min(buf.len, std.math.maxInt(u32)));
        if (k32.ReadFile(self.saved.in, buf.ptr, len, &n, null) == 0) {
            return switch (k32.GetLastError()) {
                ERROR_BROKEN_PIPE => 0,
                else => error.InputOutput,
            };
        }
        return n;
    }
};

// ---- tests ----

const testing = std.testing;

test "rawInputMode turns off line input, echo and processed input, turns on VT input, and keeps the rest" {
    const quick_edit: u32 = 0x0040;
    const base = ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | quick_edit;
    const raw = rawInputMode(base);
    try testing.expectEqual(@as(u32, 0), raw & ENABLE_PROCESSED_INPUT);
    try testing.expectEqual(@as(u32, 0), raw & ENABLE_LINE_INPUT);
    try testing.expectEqual(@as(u32, 0), raw & ENABLE_ECHO_INPUT);
    try testing.expect(raw & ENABLE_VIRTUAL_TERMINAL_INPUT != 0);
    try testing.expect(raw & quick_edit != 0);
    // すでに立っていても、そのままである。
    try testing.expectEqual(raw, rawInputMode(raw));
}

test "rawOutputMode turns on VT processing and keeps the rest" {
    const wrap_at_eol: u32 = 0x0002;
    const raw = rawOutputMode(wrap_at_eol);
    try testing.expect(raw & ENABLE_VIRTUAL_TERMINAL_PROCESSING != 0);
    try testing.expect(raw & ENABLE_PROCESSED_OUTPUT != 0);
    try testing.expect(raw & wrap_at_eol != 0);
    // DISABLE_NEWLINE_AUTO_RETURN(0x8)は立てない。
    try testing.expectEqual(@as(u32, 0), raw & 0x8);
}

test "visibleColumns uses the window, not the buffer, and rejects an empty window" {
    var info = std.mem.zeroes(ScreenBufferInfo);
    info.size_x = 300;
    info.window_left = 10;
    info.window_right = 129;
    try testing.expectEqual(@as(?u16, 120), visibleColumns(info));
    info.window_left = 0;
    info.window_right = 79;
    try testing.expectEqual(@as(?u16, 80), visibleColumns(info));
    info.window_right = -1;
    try testing.expectEqual(@as(?u16, null), visibleColumns(info));
}

test "visibleRows uses the window, not the buffer, and rejects an empty window" {
    var info = std.mem.zeroes(ScreenBufferInfo);
    // スクロールバックを含むバッファは高く、見えている窓は 30 行である。
    info.size_y = 9001;
    info.window_top = 100;
    info.window_bottom = 129;
    try testing.expectEqual(@as(?u16, 30), visibleRows(info));
    info.window_top = 0;
    info.window_bottom = 23;
    try testing.expectEqual(@as(?u16, 24), visibleRows(info));
    info.window_bottom = -1;
    try testing.expectEqual(@as(?u16, null), visibleRows(info));
    // 幅の計算とは独立である。
    info.window_left = 0;
    info.window_right = 79;
    info.window_bottom = 0;
    try testing.expectEqual(@as(?u16, 1), visibleRows(info));
    try testing.expectEqual(@as(?u16, 80), visibleColumns(info));
    // i16 の端から端は 65536 で、u16 に収まらない。変換で落ちずに、使えない値として扱う。
    info.window_top = std.math.minInt(i16);
    info.window_bottom = std.math.maxInt(i16);
    info.window_left = std.math.minInt(i16);
    info.window_right = std.math.maxInt(i16);
    try testing.expectEqual(@as(?u16, null), visibleRows(info));
    try testing.expectEqual(@as(?u16, null), visibleColumns(info));
    // 収まる最大(65535)は、そのまま返す。
    info.window_top = std.math.minInt(i16) + 1;
    info.window_left = std.math.minInt(i16) + 1;
    try testing.expectEqual(@as(?u16, 65535), visibleRows(info));
    try testing.expectEqual(@as(?u16, 65535), visibleColumns(info));
}

test "the mode bits are the values the Windows documentation gives" {
    // Why: 定数を書き間違えても、他のテストは同じ定数で比べるので気づかない。文書の値を
    // リテラルで固定する(ENABLE_PROCESSED_INPUT など。公式文書の「SetConsoleMode」の表)。
    try testing.expectEqual(@as(u32, 0x0001), ENABLE_PROCESSED_INPUT);
    try testing.expectEqual(@as(u32, 0x0002), ENABLE_LINE_INPUT);
    try testing.expectEqual(@as(u32, 0x0004), ENABLE_ECHO_INPUT);
    try testing.expectEqual(@as(u32, 0x0200), ENABLE_VIRTUAL_TERMINAL_INPUT);
    try testing.expectEqual(@as(u32, 0x0001), ENABLE_PROCESSED_OUTPUT);
    try testing.expectEqual(@as(u32, 0x0004), ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    try testing.expectEqual(@as(u32, 65001), CP_UTF8);
    try testing.expectEqual(@as(u32, 109), ERROR_BROKEN_PIPE);
}

test "only a timed-out wait keeps the caller waiting; a failed or abandoned wait lets it read and see the failure" {
    // Why: 待ちが失敗したとき(`WAIT_FAILED`)に偽を返すと、`OsTerminal.readByteFn` の待ちのループは、
    // 待ち時間なしで回り続ける(失敗はすぐ返るため)。POSIX の `waitReadable` と同じく、時間切れのとき
    // だけ偽にして、ほかは読み取りに進ませ、失敗は読み取りに報告させる。
    try testing.expect(readableAfterWait(WAIT_OBJECT_0));
    try testing.expect(!readableAfterWait(WAIT_TIMEOUT));
    try testing.expect(readableAfterWait(WAIT_FAILED));
    try testing.expect(readableAfterWait(WAIT_ABANDONED));
    // 値は公式文書(WaitForSingleObject の戻り値の表)のもの。定数の書き間違いを、リテラルで固定する。
    try testing.expectEqual(@as(u32, 0x00000000), WAIT_OBJECT_0);
    try testing.expectEqual(@as(u32, 0x00000080), WAIT_ABANDONED);
    try testing.expectEqual(@as(u32, 0x00000102), WAIT_TIMEOUT);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), WAIT_FAILED);
}

test "visibleColumns gives 1 for a window one column wide" {
    var info = std.mem.zeroes(ScreenBufferInfo);
    info.window_left = 5;
    info.window_right = 5;
    try testing.expectEqual(@as(?u16, 1), visibleColumns(info));
}

test "ScreenBufferInfo has the layout of CONSOLE_SCREEN_BUFFER_INFO" {
    try testing.expectEqual(@as(usize, 22), @sizeOf(ScreenBufferInfo));
    try testing.expectEqual(@as(usize, 10), @offsetOf(ScreenBufferInfo, "window_left"));
    try testing.expectEqual(@as(usize, 14), @offsetOf(ScreenBufferInfo, "window_right"));
}

test "on an OS without this backend, nothing is interactive and enter is unsupported" {
    if (supported) return error.SkipZigTest;
    try testing.expect(!isInteractive(testing.io));
    try testing.expectError(error.Unsupported, RawMode.enter(@ptrFromInt(8), @ptrFromInt(8)));
    try testing.expectEqual(@as(?u16, null), columns(@ptrFromInt(8)));
    try testing.expectEqual(@as(?u16, null), rows(@ptrFromInt(8)));
    restoreActive();
}

test "on Windows, enter refuses a handle that is not a console, and leaves nothing active" {
    if (!supported) return error.SkipZigTest;
    const bad: Handle = std.os.windows.INVALID_HANDLE_VALUE;
    try testing.expectError(error.NotATerminal, RawMode.enter(bad, bad));
    try testing.expect(!active.load(.acquire));
    try testing.expectEqual(@as(?u16, null), columns(bad));
    try testing.expectEqual(@as(?u16, null), rows(bad));
}

test "restoreActive does nothing when raw mode is not active" {
    restoreActive();
}

/// A console that records what the restore paths do, so their order can be tried on any OS.
///
/// 出力のモードを追い、VT の処理が無効な間に列を書いたら数える(そのとき、列は解釈されずに文字として出る)。
const RecordingConsole = struct {
    const in_handle: Handle = @ptrFromInt(0x10);
    const out_handle: Handle = @ptrFromInt(0x20);
    var in_mode: u32 = 0;
    var out_mode: u32 = 0;
    var writes_without_vt: usize = 0;
    var written_buf: [256]u8 = undefined;
    var written_len: usize = 0;

    fn reset(in_m: u32, out_m: u32) void {
        in_mode = in_m;
        out_mode = out_m;
        writes_without_vt = 0;
        written_len = 0;
    }
    fn written() []const u8 {
        return written_buf[0..written_len];
    }
    fn setMode(h: Handle, mode: u32) void {
        if (h == in_handle) in_mode = mode;
        if (h == out_handle) out_mode = mode;
    }
    fn setInputCodePage(cp: u32) void {
        _ = cp;
    }
    fn setOutputCodePage(cp: u32) void {
        _ = cp;
    }
    fn write(h: Handle, bytes: []const u8) void {
        if (h != out_handle) return;
        if (out_mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING == 0) writes_without_vt += 1;
        @memcpy(written_buf[written_len..][0..bytes.len], bytes);
        written_len += bytes.len;
    }
};

/// The output mode of the console before the TUI started, in these tests: VT processing off.
const original_in_mode: u32 = ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT;
const original_out_mode: u32 = ENABLE_PROCESSED_OUTPUT | 0x0002;

/// Puts the process state where it is while the TUI reads a line: `AltScreen.enter` saved the original output
/// mode and turned VT processing on, then `RawMode.enter` saved that mode and turned on raw mode and bracketed
/// paste. Returns the `RawMode` the reader holds.
fn setUpReadingInTui() RawMode {
    alt_out = RecordingConsole.out_handle;
    alt_saved_mode = original_out_mode;
    alt_active.store(true, .release);
    const saved: Saved = .{
        .in = RecordingConsole.in_handle,
        .out = RecordingConsole.out_handle,
        .in_mode = original_in_mode,
        .out_mode = rawOutputMode(original_out_mode),
        .in_cp = 437,
        .out_cp = 437,
    };
    active_saved = saved;
    active.store(true, .release);
    paste_enabled.store(true, .release);
    RecordingConsole.reset(rawInputMode(original_in_mode), rawOutputMode(original_out_mode));
    return .{ .saved = saved };
}

fn tearDownTuiState() void {
    alt_active.store(false, .release);
    active.store(false, .release);
    paste_enabled.store(false, .release);
}

test "a panic or a console event while the TUI reads a line puts the original output mode back (ADR-0060 decision 3)" {
    _ = setUpReadingInTui();
    defer tearDownTuiState();
    restoreActiveWith(RecordingConsole);
    try testing.expectEqual(original_out_mode, RecordingConsole.out_mode);
    try testing.expectEqual(original_in_mode, RecordingConsole.in_mode);
    // 列は、どちらも VT の処理が有効なうちに書く。
    try testing.expectEqual(@as(usize, 0), RecordingConsole.writes_without_vt);
    try testing.expectEqualStrings(bracketed_paste_off ++ alt_screen_off, RecordingConsole.written());
}

test "the reader leaving raw mode after a console event has restored the console does not turn VT processing back on" {
    // コンソールの終了イベントのハンドラは別のスレッドで走り、その間に、読み取りが失敗した主のスレッドが
    // `RawMode.leave` に進みうる。
    var raw = setUpReadingInTui();
    defer tearDownTuiState();
    restoreActiveWith(RecordingConsole);
    raw.leaveWith(RecordingConsole);
    try testing.expectEqual(original_out_mode, RecordingConsole.out_mode);
    try testing.expectEqualStrings(bracketed_paste_off ++ alt_screen_off, RecordingConsole.written());
}

test "the normal way out of the TUI, leaving raw mode and then the alternate screen, puts the original output mode back" {
    var raw = setUpReadingInTui();
    defer tearDownTuiState();
    raw.leaveWith(RecordingConsole);
    try testing.expectEqual(rawOutputMode(original_out_mode), RecordingConsole.out_mode);
    leaveAlternateScreen(RecordingConsole);
    try testing.expectEqual(original_out_mode, RecordingConsole.out_mode);
    try testing.expectEqual(@as(usize, 0), RecordingConsole.writes_without_vt);
    try testing.expectEqualStrings(bracketed_paste_off ++ alt_screen_off, RecordingConsole.written());
}

test "a panic or a console event while the TUI evaluates, with raw mode left, puts the original output mode back" {
    var raw = setUpReadingInTui();
    defer tearDownTuiState();
    raw.leaveWith(RecordingConsole);
    RecordingConsole.reset(original_in_mode, rawOutputMode(original_out_mode));
    restoreActiveWith(RecordingConsole);
    try testing.expectEqual(original_out_mode, RecordingConsole.out_mode);
    try testing.expectEqual(@as(usize, 0), RecordingConsole.writes_without_vt);
    try testing.expectEqualStrings(alt_screen_off, RecordingConsole.written());
}
