//! POSIX terminal boundary of the line editor: raw mode, byte input, terminal width.
//!
//! 行編集(docs/plans/0021-stage7-8-early-parts.md の 7h、ADR-0049)の中で、OS に触れる
//! コードはこのファイルに閉じる。境界は次のとおりである。Windows 版(7i の `term_windows.zig`)は、
//! 同じ形の関数を持つ(`RawMode.enter` だけ、入力と出力の2つのハンドルを取る)。
//!
//! - `isInteractive`: 入力と出力の両方が端末か。端末でなければ、呼び出し側は `dumb` を使う。
//! - `RawMode.enter` と `RawMode.leave`: 生モードに入る、元に戻す。
//! - `RawMode.read`: 入力から複数バイトを読む。
//! - `RawMode.enableBracketedPaste`: 括弧つき貼り付け(9d)を有効にする。戻す経路は、生モードと同じ。
//! - `columns`: 端末の幅(列数)を取る。
//! - `rows`: 端末の高さ(行数)を取る。分からないときは null で、呼び出し側はこれまでどおりに描く。
//! - `AltScreen.enter` と `AltScreen.leave`: 代替画面に入る、出る(TUI。スライス 10b)。生モードとは別の
//!   持ち主で、続いている間は、信号のハンドラも入れておく。戻す経路は、生モードと同じである。
//! - `waitReadable`: 入力が読めるようになるか、時間が切れるまで待つ(画面の大きさの変化を、定期的に確かめるため)。
//!
//! Windows などの未対応の OS では、コンパイルは通り、`isInteractive` は常に false、
//! `RawMode.enter` は `error.Unsupported` を返す。
//!
//! 生モードで端末が戻らなくなることが、このファイルで一番の危険である。括弧つき貼り付けの有効化
//! (`CSI ? 2004 h`)も、端末の状態を変えるので、同じ経路で無効化(`CSI ? 2004 l`)する。
//! 元に戻す経路は4つある。
//!
//! - 正常: 呼び出し側が `defer raw.leave()` を置く。`leave` は何度呼んでも安全である。
//! - 信号: `SIGINT` `SIGTERM` `SIGHUP` `SIGQUIT` のハンドラが、端末を戻し、既定の動作に戻して
//!   自分に同じ信号を送り直す(終了の状態は、信号で死んだものになる)。
//! - 一時停止: `SIGTSTP` のハンドラが、止まる前に同じ復元を行い、再開で入り直す(`onStopSignal`。
//!   スライス 11f)。再開したことは `takeResumed` で読める。
//! - panic: `restoreActive` が信号のハンドラと同じ復元を行う。`src/main.zig` の panic
//!   ハンドラから呼ぶ(組み込みは 7j)。
//! - 異常終了(`SIGKILL` など): 捕まえられないので戻せない。端末を使う側のシェルで `stty sane`
//!   が要る。ここでは対策できない。

const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

/// Whether this OS has a raw mode implementation here.
///
/// Why: Windows のコンソールは termios を持たない。`term_windows.zig`(7i)が受け持つので、ここでは
/// コンパイルだけを通す。wasm の実行ファイルはこのファイルに届かないが、届いても通るようにしておく。
pub const supported = switch (builtin.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

/// 端末の幅が分からないときに、呼び出し側が使う列数。
pub const default_columns: u16 = 80;

pub const EnterError = error{
    /// この OS では生モードを実装していない。
    Unsupported,
    /// 入力が端末でない。
    NotATerminal,
    /// すでに別の `RawMode` が有効である(戻す対象を1つに保つため、同時には1つだけ持てる)。
    AlreadyActive,
    /// 端末の属性を読み書きできなかった(端末が切れた場合を含む)。
    Unexpected,
};

pub const ReadError = error{
    /// 読み取りに失敗した(端末が切れたなど)。呼び出し側は入力の終わりとして扱ってよい。
    InputOutput,
    Unexpected,
};

const Termios = if (supported) posix.termios else void;

/// Whether both stdin and stdout are terminals, which is when the rich editor can run.
///
/// Why: 入力だけが端末で出力がパイプのとき(`sucheme | tee log`)、エスケープシーケンスが
/// ログに混ざる。両方が端末のときだけ使う。`File.isTty` の失敗(取り消し)は、端末でないとみなす。
pub fn isInteractive(io: std.Io) bool {
    if (!supported) return false;
    const in_tty = std.Io.File.stdin().isTty(io) catch return false;
    const out_tty = std.Io.File.stdout().isTty(io) catch return false;
    return in_tty and out_tty;
}

/// Returns the width in columns of the terminal behind `fd`, or null when it cannot be told
/// (not a terminal, or the terminal reports 0).
pub fn columns(fd: posix.fd_t) ?u16 {
    if (!supported) return null;
    var ws: posix.winsize = undefined;
    const rc = ioctlWinsize(fd, &ws);
    if (rc != 0) return null;
    if (ws.col == 0) return null;
    return ws.col;
}

/// Returns the height in rows of the terminal behind `fd`, or null when it cannot be told
/// (not a terminal, or the terminal reports 0).
///
/// `columns` と同じ `ioctl(TIOCGWINSZ)` の結果の `row` を読む(`std.posix.winsize` の定義は、
/// `row`、`col`、`xpixel`、`ypixel` の順の4つの `u16` である)。呼び出しは1回のシステムコールで、
/// 描画のたびに呼んでよい費用かは、9c-2 が測る。
pub fn rows(fd: posix.fd_t) ?u16 {
    if (!supported) return null;
    var ws: posix.winsize = undefined;
    const rc = ioctlWinsize(fd, &ws);
    if (rc != 0) return null;
    if (ws.row == 0) return null;
    return ws.row;
}

fn ioctlWinsize(fd: posix.fd_t, ws: *posix.winsize) usize {
    // Why: libc を使わない Linux(musl の静的ビルド)では `system.ioctl` は生のシステムコールで、
    // 戻り値は errno 込みの `usize` である。libc を使う OS では可変長引数の C 関数で、失敗は
    // -1 を返す。どちらも「0 なら成功」で揃える。
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        const rc = std.os.linux.ioctl(fd, posix.T.IOCGWINSZ, @intFromPtr(ws));
        return if (posix.errno(rc) == .SUCCESS) 0 else 1;
    } else {
        const rc = posix.system.ioctl(fd, @as(c_int, @intCast(posix.T.IOCGWINSZ)), ws);
        return if (rc == 0) 0 else 1;
    }
}

/// The input flags that raw mode turns off or sets. Kept as a pure function so it can be tested
/// without a terminal.
///
/// Why: 出力の加工(`OPOST`)は残す。再描画以外の出力(評価結果や `display`)が、これまでどおり
/// `\n` で改行できるようにするためである。`ICRNL` は切るので、Enter は 0x0D で届く
/// (Ctrl-J は 0x0A)。7a のキー解読は、両方を Enter として扱う。`ISIG` を切るので、Ctrl-C は
/// 信号にならず 0x03 のバイトで届く(7j が、編集中の行を捨てる操作に割り当てる)。
pub fn makeRaw(base: Termios) Termios {
    if (!supported) return base;
    var t = base;
    t.iflag.BRKINT = false;
    t.iflag.ICRNL = false;
    t.iflag.INPCK = false;
    t.iflag.ISTRIP = false;
    t.iflag.IXON = false;
    t.cflag.CSIZE = .CS8;
    t.lflag.ECHO = false;
    t.lflag.ICANON = false;
    t.lflag.IEXTEN = false;
    t.lflag.ISIG = false;
    // 1バイトが届くまで待つ(時間切れなし)。Esc だけのキーと、Esc で始まる列の区別は、
    // 7a が「続きを待つ」で扱う。
    t.cc[@backingInt(posix.V.MIN)] = 1;
    t.cc[@backingInt(posix.V.TIME)] = 0;
    return t;
}

/// The terminal state that signal handlers and `restoreActive` put back.
///
/// Why: 信号のハンドラは引数を持てないので、戻す対象はプロセス全体の状態に置く。同時に有効に
/// できるのは1つだけにして、`enter` が `AlreadyActive` で拒む。`active_fd` が -1 でない間だけ、
/// `active_saved` は有効である。
var active_fd: std.atomic.Value(i32) = .init(-1);
var active_saved: Termios = undefined;

/// Signals that restore the terminal and then end the process.
const fatal_signals = [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT };

var previous_actions: [fatal_signals.len]posix.Sigaction = undefined;

/// Puts the terminal back to the state `RawMode.enter` saved, when raw mode is active.
///
/// 信号のハンドラからも呼ばれるので、メモリの確保や標準ライブラリの入出力を使わない。
/// 有効でなければ何もしない。
pub fn restoreActive() void {
    if (!supported) return;
    disableBracketedPaste();
    leaveAlternateScreen();
    const fd = active_fd.load(.acquire);
    if (fd < 0) return;
    posix.tcsetattr(fd, .DRAIN, active_saved) catch {};
}

/// 括弧つき貼り付けを有効にする、無効にする、端末への列(DEC の私的モード 2004)。
pub const bracketed_paste_on = "\x1b[?2004h";
pub const bracketed_paste_off = "\x1b[?2004l";

/// 括弧つき貼り付けを有効にした出力の fd。有効でなければ -1 である。
///
/// Why: 戻す経路(信号のハンドラ、panic)は引数を持てないので、`active_fd` と同じく、プロセス全体の
/// 状態に置く。戻す側は `swap` で -1 にして、二重に書かない。
var paste_fd: std.atomic.Value(i32) = .init(-1);

/// 端末に `bytes` を書く。信号のハンドラからも呼ばれるので、メモリの確保や標準ライブラリの入出力を
/// 使わない。失敗は無視する(戻せない端末には、できることが無い)。
fn writeRaw(fd: posix.fd_t, bytes: []const u8) void {
    if (!supported) return;
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        _ = std.os.linux.write(fd, bytes.ptr, bytes.len);
    } else {
        _ = posix.system.write(fd, bytes.ptr, bytes.len);
    }
}

/// Turns bracketed paste off on the terminal where it was turned on. Does nothing otherwise.
fn disableBracketedPaste() void {
    const fd = paste_fd.swap(-1, .acq_rel);
    if (fd < 0) return;
    writeRaw(fd, bracketed_paste_off);
}

/// 代替画面(alternate screen)に入る、出る列(DEC の私的モード 1049)。
///
/// 出る列は、先にスクロール領域を解き(`CSI r`)、カーソルを表示に戻してから(`CSI ? 25 h`)、
/// 代替画面を出る。TUI が領域の設定やカーソルの非表示を残したまま、元の画面に戻らないためである。
pub const alt_screen_on = "\x1b[?1049h";
pub const alt_screen_off = "\x1b[r\x1b[?25h\x1b[?1049l";

/// 代替画面に入った出力の fd。入っていなければ -1 である。
///
/// Why: 生モードは1行を読むたびに出入りする(`RawMode.leave`)ので、代替画面を生モードの出入りに
/// 結ぶと、評価の間に画面が戻る。代替画面は `AltScreen` が別に持つ。戻す経路(信号のハンドラ、panic)は
/// 引数を持てないので、`paste_fd` と同じく、プロセス全体の状態に置き、戻す側が `swap` で -1 にして
/// 二重に書かない。
var alt_fd: std.atomic.Value(i32) = .init(-1);

/// Leaves the alternate screen on the terminal where it was entered. Does nothing otherwise.
fn leaveAlternateScreen() void {
    const fd = alt_fd.swap(-1, .acq_rel);
    if (fd < 0) return;
    writeRaw(fd, alt_screen_off);
}

fn onFatalSignal(sig: posix.SIG) callconv(.c) void {
    restoreActive();
    // 既定の動作に戻して、同じ信号を自分に送り直す。ハンドラの中で `exit` を呼ぶより、
    // 親のシェルから見た終了の状態が、信号で死んだものになる。
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &dfl, null);
    posix.raise(sig) catch {};
}

/// A terminal in raw mode.
pub const RawMode = struct {
    fd: posix.fd_t,
    saved: Termios,
    left: bool = false,

    /// Puts the terminal behind `fd` (normally stdin) in raw mode and installs the signal handlers
    /// that put it back.
    pub fn enter(fd: posix.fd_t) EnterError!RawMode {
        if (!supported) return error.Unsupported;
        if (active_fd.load(.acquire) >= 0) return error.AlreadyActive;
        const saved = posix.tcgetattr(fd) catch |e| switch (e) {
            error.NotATerminal => return error.NotATerminal,
            else => return error.Unexpected,
        };
        active_saved = saved;
        active_fd.store(fd, .release);
        errdefer active_fd.store(-1, .release);
        posix.tcsetattr(fd, .DRAIN, makeRaw(saved)) catch return error.Unexpected;
        acquireHandlers();
        return .{ .fd = fd, .saved = saved };
    }

    /// Puts the terminal back and restores the signal handlers. Safe to call more than once.
    pub fn leave(self: *RawMode) void {
        if (!supported) return;
        if (self.left) return;
        self.left = true;
        disableBracketedPaste();
        posix.tcsetattr(self.fd, .DRAIN, self.saved) catch {};
        releaseHandlers();
        active_fd.store(-1, .release);
    }

    /// Turns bracketed paste on, on the terminal behind `out`. `leave`, a fatal signal and
    /// `restoreActive` turn it off again.
    ///
    /// 生モードの間だけ有効にする。評価の間は端末が元の設定に戻るので、評価中のプログラムの出力と
    /// `read` は、貼り付けの印を受け取らない。対応しない端末は、この列を無視する(貼り付けは
    /// これまでどおり、1文字ずつ届く)。
    pub fn enableBracketedPaste(self: *const RawMode, out: posix.fd_t) void {
        if (!supported) return;
        if (self.left) return;
        // 先に印を立てる。書いたあとで信号が来ても、戻す側が無効にする列を書く。
        paste_fd.store(out, .release);
        writeRaw(out, bracketed_paste_on);
    }

    /// Reads at least one byte, up to `buf.len`. Returns 0 at the end of input.
    pub fn read(self: *const RawMode, buf: []u8) ReadError!usize {
        if (!supported) return 0;
        return posix.read(self.fd, buf) catch |e| switch (e) {
            error.InputOutput, error.NotOpenForReading, error.ConnectionResetByPeer, error.SocketUnconnected => error.InputOutput,
            else => error.Unexpected,
        };
    }
};

/// The alternate screen of a full-screen presentation (the TUI).
///
/// 生モード(`RawMode`)とは別の持ち主である。生モードは1行ごとに出入りし、評価の間は端末が元の
/// 設定に戻るが、代替画面は、`leave` まで続く。続く間は、致命的な信号のハンドラも入れておく
/// (評価の間に `SIGTERM` が来ても、代替画面から戻れるように)。元に戻す経路は、生モードと同じく
/// 正常(`leave`)、信号、panic(`restoreActive`)である。
pub const AltScreen = struct {
    out: posix.fd_t,
    left: bool = false,

    /// Enters the alternate screen of the terminal behind `out`, and installs the signal handlers that leave it.
    pub fn enter(out: posix.fd_t) EnterError!AltScreen {
        if (!supported) return error.Unsupported;
        if (alt_fd.load(.acquire) >= 0) return error.AlreadyActive;
        // 先に印を立てる。書いたあとで信号が来ても、戻す側が出る列を書く。
        alt_fd.store(out, .release);
        acquireHandlers();
        writeRaw(out, alt_screen_on);
        return .{ .out = out };
    }

    /// Leaves the alternate screen and puts the previous signal handlers back. Safe to call more than once.
    pub fn leave(self: *AltScreen) void {
        if (!supported) return;
        if (self.left) return;
        self.left = true;
        leaveAlternateScreen();
        releaseHandlers();
    }
};

/// Waits until `fd` has input to read, or `timeout_ms` milliseconds pass. Returns whether there is input.
///
/// 待ちが失敗したときも、真を返す。呼び出し側は、続けて読み、失敗は読み取りが報告する。
pub fn waitReadable(fd: posix.fd_t, timeout_ms: i32) bool {
    if (!supported) return true;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = posix.poll(&fds, timeout_ms) catch return true;
    return n > 0;
}

/// 止まって再開したことの印。`onStopSignal` が再開のあとに立て、`takeResumed` が降ろす。
var resumed: std.atomic.Value(bool) = .init(false);

/// Reports whether the process stopped and went on again since the last call, and takes the report down.
///
/// 止まっている間に、端末は元の画面に戻り、シェルが書くので、再開したら画面の全体を描き直す必要がある。
/// 読み取りの待ち(`OsTerminal.readByteFn`)が、これを見て `error.Resized` で戻る。
pub fn takeResumed() bool {
    return resumed.swap(false, .acq_rel);
}

/// Puts the terminal back, stops the process as `SIGTSTP` would, and on going on again enters the alternate
/// screen, raw mode and bracketed paste again.
///
/// Why(ADR-0062 の決定1と2): 評価の間の端末は、元の設定(`ISIG` が有効)なので、`Ctrl-Z` は `SIGTSTP` になる。既定の動作で
/// 止まると、代替画面とスクロール領域のまま、シェルに戻る。止まるのは、このハンドラの中である。既定の
/// 動作に戻し、ハンドラの間は塞がれている `SIGTSTP` を通して、自分に送り直す。再開(`SIGCONT`)で、
/// ここから続き、端末に入り直して、ハンドラを入れ直す。再開の処理をこのハンドラの続きに置くので、
/// `SIGCONT` には別のハンドラを入れない(`SIGSTOP` で止まったときは、端末を戻していないので、入り直す
/// 必要もない)。孤立したプロセスグループでは、送り直しても止まらないので、そのまま入り直す。
fn onStopSignal(sig: posix.SIG) callconv(.c) void {
    const raw_fd = active_fd.load(.acquire);
    const alt_out = alt_fd.load(.acquire);
    const paste_out = paste_fd.load(.acquire);
    // 止まる直前の端末の設定。再開で、これを書き戻す。
    // Why: 生モードの印(`active_fd`)が立っていても、端末が生モードとは限らない。`RawMode.leave` は、
    // 端末を元の設定に戻してから印を降ろすので、その間に止まると、`makeRaw` の値で入り直すと、評価の間も
    // 生モードのまま残る。止まる直前の値なら、どの時点で止まっても、その時点の設定に戻る。
    const term_fd = if (raw_fd >= 0) raw_fd else alt_out;
    const before_stop: ?Termios = if (term_fd >= 0) (posix.tcgetattr(term_fd) catch null) else null;
    restoreActive();
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &dfl, null);
    var set = posix.sigemptyset();
    posix.sigaddset(&set, sig);
    var old_set: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.UNBLOCK, &set, &old_set);
    posix.raise(sig) catch {};
    // ここで止まり、再開でここから続く。
    posix.sigprocmask(posix.SIG.SETMASK, &old_set, null);
    const again = stopAction();
    posix.sigaction(sig, &again, null);
    // 端末の設定を、列を書くより先に書き戻す。
    // Why: 背景(`bg`)で再開したときは、端末の設定の変更が `SIGTTOU` を起こし、前景に戻るまで、ここで
    // 止まる。列を先に書くと、`TOSTOP` が無効(Linux の既定)の端末では、背景のまま代替画面に切り替わる。
    // 代替画面だけのとき(評価の間)も、同じ設定を書き戻して、同じ止まり方にする。
    if (before_stop) |t| posix.tcsetattr(term_fd, .DRAIN, t) catch {};
    if (alt_out >= 0) {
        alt_fd.store(alt_out, .release);
        writeRaw(alt_out, alt_screen_on);
    }
    if (paste_out >= 0) {
        paste_fd.store(paste_out, .release);
        writeRaw(paste_out, bracketed_paste_on);
    }
    resumed.store(true, .release);
}

fn stopAction() posix.Sigaction {
    return .{
        .handler = .{ .handler = onStopSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
}

var previous_stop_action: posix.Sigaction = undefined;
var stop_installed: bool = false;

/// ハンドラを使っている持ち主の数(`RawMode` と `AltScreen`)。0 から 1 になるときに入れ、0 に戻るときに外す。
var handler_users: u32 = 0;

fn acquireHandlers() void {
    handler_users += 1;
    if (handler_users == 1) installHandlers();
}

fn releaseHandlers() void {
    if (handler_users == 0) return;
    handler_users -= 1;
    if (handler_users == 0) removeHandlers();
}

/// どの信号に、このファイルのハンドラを入れたか。`leave` が戻す対象である。
var installed: [fatal_signals.len]bool = @splat(false);

/// Installs the handlers, except for a signal the process was told to ignore.
///
/// Why: `nohup` や、シェルのバックグラウンド実行は、`SIGHUP` や `SIGINT` を無視にして起動する。
/// 無視を上書きすると、利用者が頼んだ振る舞い(端末が閉じても死なない)を、行編集が壊す。
/// 無視されている信号は、そのままにする(端末は、通常の終了では `leave` が戻す)。
fn installHandlers() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onFatalSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for (fatal_signals, 0..) |sig, i| {
        posix.sigaction(sig, null, &previous_actions[i]);
        if (previous_actions[i].handler.handler == posix.SIG.IGN) {
            installed[i] = false;
            continue;
        }
        posix.sigaction(sig, &act, null);
        installed[i] = true;
    }
    // 一時停止(`SIGTSTP`)も、同じ規則で入れる。無視されていたら、そのままにする。
    posix.sigaction(.TSTP, null, &previous_stop_action);
    if (previous_stop_action.handler.handler == posix.SIG.IGN) {
        stop_installed = false;
    } else {
        const stop = stopAction();
        posix.sigaction(.TSTP, &stop, null);
        stop_installed = true;
    }
}

fn removeHandlers() void {
    for (fatal_signals, 0..) |sig, i| {
        if (!installed[i]) continue;
        posix.sigaction(sig, &previous_actions[i], null);
        installed[i] = false;
    }
    if (stop_installed) {
        posix.sigaction(.TSTP, &previous_stop_action, null);
        stop_installed = false;
    }
}

// ---- tests ----

const testing = std.testing;

test "makeRaw turns off echo, line mode, signals and input translation, and keeps output processing" {
    if (!supported) return error.SkipZigTest;
    var base = std.mem.zeroes(posix.termios);
    base.iflag.BRKINT = true;
    base.iflag.ICRNL = true;
    base.iflag.INPCK = true;
    base.iflag.ISTRIP = true;
    base.iflag.IXON = true;
    base.oflag.OPOST = true;
    base.lflag.ECHO = true;
    base.lflag.ICANON = true;
    base.lflag.IEXTEN = true;
    base.lflag.ISIG = true;
    const raw = makeRaw(base);
    try testing.expect(!raw.iflag.BRKINT);
    try testing.expect(!raw.iflag.ICRNL);
    try testing.expect(!raw.iflag.INPCK);
    try testing.expect(!raw.iflag.ISTRIP);
    try testing.expect(!raw.iflag.IXON);
    try testing.expect(raw.oflag.OPOST);
    try testing.expect(!raw.lflag.ECHO);
    try testing.expect(!raw.lflag.ICANON);
    try testing.expect(!raw.lflag.IEXTEN);
    try testing.expect(!raw.lflag.ISIG);
    try testing.expectEqual(posix.CSIZE.CS8, raw.cflag.CSIZE);
    try testing.expectEqual(@as(u8, 1), raw.cc[@backingInt(posix.V.MIN)]);
    try testing.expectEqual(@as(u8, 0), raw.cc[@backingInt(posix.V.TIME)]);
}

test "enter refuses an input that is not a terminal, and leaves nothing active" {
    if (!supported) return error.SkipZigTest;
    // /dev/null は端末ではない。
    const fd = try posix.openatZ(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
    defer _ = posix.system.close(fd);
    try testing.expectError(error.NotATerminal, RawMode.enter(fd));
    try testing.expect(active_fd.load(.acquire) < 0);
    try testing.expectEqual(@as(?u16, null), columns(fd));
    try testing.expectEqual(@as(?u16, null), rows(fd));
}

/// A pseudo terminal pair for the tests (Linux only). The slave side is the terminal under test.
///
/// `line_reader.zig` のテストも使う(`OsTerminal` を通して値が届くことの確認)ので、公開する。
pub const Pty = struct {
    master: posix.fd_t,
    slave: posix.fd_t,

    pub fn open() !Pty {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        const master = posix.openatZ(posix.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch return error.SkipZigTest;
        errdefer _ = posix.system.close(master);
        var unlock: c_int = 0;
        if (std.os.linux.ioctl(master, std.os.linux.T.IOCSPTLCK, @intFromPtr(&unlock)) != 0) return error.SkipZigTest;
        var n: c_uint = 0;
        if (std.os.linux.ioctl(master, std.os.linux.T.IOCGPTN, @intFromPtr(&n)) != 0) return error.SkipZigTest;
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/pts/{d}", .{n}, 0) catch unreachable;
        const slave = posix.openatZ(posix.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch return error.SkipZigTest;
        return .{ .master = master, .slave = slave };
    }

    pub fn close(self: Pty) void {
        _ = posix.system.close(self.slave);
        _ = posix.system.close(self.master);
    }

    /// 親の側(端末に書かれたもの)のバイトを、`want` バイトに届くまで読む。届かないまま 1 秒待った
    /// ら、そこまでを返す(届くはずのバイトが無いときに、テストが止まらないようにする)。`want` が 0
    /// なら、書かれていないことの確認なので、0.2 秒だけ待って、届いたものを返す。
    ///
    /// Why: 疑似端末の出力は、書いた直後に親の側へ届くとは限らない(カーネルの別のスレッドが運ぶ)ので、
    /// 1回の読み取りでは、後ろの列が欠けることがある。
    pub fn readWritten(self: Pty, buf: []u8, want: usize) ![]u8 {
        var got: usize = 0;
        while (got < @max(want, 1)) {
            var fds = [_]posix.pollfd{.{ .fd = self.master, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, if (want == 0) 200 else 1000) == 0) break;
            got += try posix.read(self.master, buf[got..]);
        }
        return buf[0..got];
    }

    pub fn setSize(self: Pty, height: u16, width: u16) !void {
        var ws: posix.winsize = .{ .row = height, .col = width, .xpixel = 0, .ypixel = 0 };
        if (std.os.linux.ioctl(self.slave, posix.T.IOCSWINSZ, @intFromPtr(&ws)) != 0) return error.SkipZigTest;
    }
};

test "on a pseudo terminal, enter switches to raw mode and leave restores every attribute" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    const before = try posix.tcgetattr(pty.slave);
    var raw = try RawMode.enter(pty.slave);
    const during = try posix.tcgetattr(pty.slave);
    try testing.expect(!during.lflag.ICANON);
    try testing.expect(!during.lflag.ECHO);
    try testing.expect(!during.lflag.ISIG);
    try testing.expect(!during.iflag.ICRNL);
    // 二重に有効にはできない。
    try testing.expectError(error.AlreadyActive, RawMode.enter(pty.slave));
    raw.leave();
    const after = try posix.tcgetattr(pty.slave);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&after));
    // leave は何度でも呼べ、そのあとにまた入れる。
    raw.leave();
    var again = try RawMode.enter(pty.slave);
    again.leave();
}

test "on a pseudo terminal, read returns the bytes typed, unchanged, without waiting for a newline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    defer raw.leave();
    // Ctrl-C(0x03)、Ctrl-A、Enter(0x0D)は、変換も信号もなしにそのまま届く。
    const typed = "\x03\x01\r\x1b[A";
    try testing.expectEqual(typed.len, std.os.linux.write(pty.master, typed.ptr, typed.len));
    var buf: [16]u8 = undefined;
    var got: usize = 0;
    while (got < typed.len) got += try raw.read(buf[got..]);
    try testing.expectEqualSlices(u8, typed, buf[0..got]);
}

test "columns reads the width of a pseudo terminal, and null when it reports 0" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    try pty.setSize(24, 132);
    try testing.expectEqual(@as(?u16, 132), columns(pty.slave));
    try pty.setSize(24, 0);
    try testing.expectEqual(@as(?u16, null), columns(pty.slave));
}

test "rows reads the height of a pseudo terminal, follows a resize, and null when it reports 0" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    try pty.setSize(40, 132);
    try testing.expectEqual(@as(?u16, 40), rows(pty.slave));
    // 描画の間に端末の大きさが変わっても、次の問い合わせは新しい値を返す(決定4)。
    try pty.setSize(12, 132);
    try testing.expectEqual(@as(?u16, 12), rows(pty.slave));
    try pty.setSize(0, 132);
    try testing.expectEqual(@as(?u16, null), rows(pty.slave));
}

test "restoreActive puts the terminal back, as the signal handler and a panic hook do" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    const before = try posix.tcgetattr(pty.slave);
    var raw = try RawMode.enter(pty.slave);
    defer raw.leave();
    restoreActive();
    const after = try posix.tcgetattr(pty.slave);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&after));
}

test "bracketed paste is turned on after raw mode, and leave turns it off, once (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    raw.enableBracketedPaste(pty.slave);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(bracketed_paste_on, try pty.readWritten(&buf, bracketed_paste_on.len));
    raw.leave();
    try testing.expectEqualStrings(bracketed_paste_off, try pty.readWritten(&buf, bracketed_paste_off.len));
    // 2回目の `leave` と `restoreActive` は、もう書かない。
    raw.leave();
    restoreActive();
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "restoreActive turns bracketed paste off, as a panic hook does, and the later leave does not write again (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    defer raw.leave();
    raw.enableBracketedPaste(pty.slave);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(bracketed_paste_on, try pty.readWritten(&buf, bracketed_paste_on.len));
    restoreActive();
    try testing.expectEqualStrings(bracketed_paste_off, try pty.readWritten(&buf, bracketed_paste_off.len));
    raw.leave();
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "bracketed paste is not turned on after leave, and nothing is left to turn off (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    raw.leave();
    raw.enableBracketedPaste(pty.slave);
    try testing.expect(paste_fd.load(.acquire) < 0);
    restoreActive();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "leave writes nothing when bracketed paste was never turned on (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    raw.leave();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "a fatal signal turns bracketed paste off before it ends the process (9d)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |sig| {
        const pty = try Pty.open();
        defer pty.close();
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        if (rc == 0) {
            // 子: 無視されている信号を、既定の動作に揃える(上の同種のテストと同じ理由)。
            const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
            posix.sigaction(sig, &dfl, null);
            const raw = RawMode.enter(pty.slave) catch linux.exit_group(98);
            raw.enableBracketedPaste(pty.slave);
            _ = linux.kill(linux.getpid(), sig);
            linux.exit_group(99);
        }
        var status: i32 = 0;
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
        const st: u32 = @bitCast(status);
        try testing.expect(linux.W.IFSIGNALED(st));
        try testing.expectEqual(sig, linux.W.TERMSIG(st));
        var buf: [64]u8 = undefined;
        const both = bracketed_paste_on ++ bracketed_paste_off;
        try testing.expectEqualStrings(both, try pty.readWritten(&buf, both.len));
    }
}

test "restoreActive does nothing when raw mode is not active" {
    restoreActive();
}

test "AltScreen writes the enter sequence, and leave writes the leave sequence once (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var alt = try AltScreen.enter(pty.slave);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(alt_screen_on, try pty.readWritten(&buf, alt_screen_on.len));
    // 二重に入れない。
    try testing.expectError(error.AlreadyActive, AltScreen.enter(pty.slave));
    alt.leave();
    try testing.expectEqualStrings(alt_screen_off, try pty.readWritten(&buf, alt_screen_off.len));
    // 2回目の `leave` と `restoreActive` は、もう書かない。
    alt.leave();
    restoreActive();
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "restoreActive leaves the alternate screen without raw mode being active, and the later leave writes nothing (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var alt = try AltScreen.enter(pty.slave);
    defer alt.leave();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(alt_screen_on, try pty.readWritten(&buf, alt_screen_on.len));
    // 評価の間のように、生モードが無くても、panic のフックは代替画面から戻す。
    try testing.expect(active_fd.load(.acquire) < 0);
    restoreActive();
    try testing.expectEqualStrings(alt_screen_off, try pty.readWritten(&buf, alt_screen_off.len));
    alt.leave();
    try testing.expectEqualStrings("", try pty.readWritten(&buf, 0));
}

test "the signal handlers stay while either of raw mode and the alternate screen is held (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.TERM, &dfl, null);
    var alt = try AltScreen.enter(pty.slave);
    var raw = try RawMode.enter(pty.slave);
    // 生モードだけが先に出ても(1行を読み終えるたびに起こる)、ハンドラは残る。
    raw.leave();
    var during: posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &during);
    try testing.expect(during.handler.handler == onFatalSignal);
    alt.leave();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.DFL);
}

test "a fatal signal during the alternate screen, with raw mode left, leaves the alternate screen before the process ends (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |sig| {
        const pty = try Pty.open();
        defer pty.close();
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        if (rc == 0) {
            const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
            posix.sigaction(sig, &dfl, null);
            _ = AltScreen.enter(pty.slave) catch linux.exit_group(98);
            // 評価の間のように、生モードに入って出たあとで、信号を受ける。
            var raw = RawMode.enter(pty.slave) catch linux.exit_group(97);
            raw.leave();
            _ = linux.kill(linux.getpid(), sig);
            linux.exit_group(99);
        }
        var status: i32 = 0;
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
        const st: u32 = @bitCast(status);
        try testing.expect(linux.W.IFSIGNALED(st));
        try testing.expectEqual(sig, linux.W.TERMSIG(st));
        var buf: [64]u8 = undefined;
        const both = alt_screen_on ++ alt_screen_off;
        try testing.expectEqualStrings(both, try pty.readWritten(&buf, both.len));
    }
}

test "a stop signal leaves the alternate screen and raw mode before the process stops, and a continue enters them again (11f)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    // 評価の間(代替画面だけ)と、読み取りの間(代替画面と生モード)の2通り。
    for ([_]bool{ false, true }) |reading| {
        const pty = try Pty.open();
        defer pty.close();
        const before = try posix.tcgetattr(pty.slave);
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        if (rc == 0) {
            // 子: 自分のプロセスグループに移る。Why: 親のいない(孤立した)プロセスグループの `SIGTSTP` は、
            // カーネルが止めずに捨てる(POSIX の job control の規則)。テストを走らせるプロセスのグループが
            // 孤立しているかは、起動のしかたで変わるので、親(別のグループ、同じセッション)を持つグループにする。
            _ = linux.setpgid(0, 0);
            const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
            posix.sigaction(.TSTP, &dfl, null);
            posix.sigaction(.CONT, &dfl, null);
            _ = AltScreen.enter(pty.slave) catch linux.exit_group(98);
            if (reading) {
                const raw = RawMode.enter(pty.slave) catch linux.exit_group(97);
                raw.enableBracketedPaste(pty.slave);
            }
            _ = linux.kill(linux.getpid(), .TSTP);
            // 再開したあと。読み取りの間なら、生モードに戻っている。
            if (reading) {
                const t = posix.tcgetattr(pty.slave) catch linux.exit_group(96);
                if (t.lflag.ICANON) linux.exit_group(95);
            }
            // 再開の印が立ち、1回で降りる(読み取りが、画面を描き直すために見る)。
            if (!takeResumed()) linux.exit_group(94);
            if (takeResumed()) linux.exit_group(93);
            // 次の `Ctrl-Z` にも備えて、ハンドラが入り直している。
            var now: posix.Sigaction = undefined;
            posix.sigaction(.TSTP, null, &now);
            if (now.handler.handler != onStopSignal) linux.exit_group(92);
            // 再開のあとも、戻す経路(panic のフックや信号)が、入り直した代替画面と括弧つき貼り付けを知っている。
            restoreActive();
            linux.exit_group(0);
        }
        var reaped = false;
        defer if (!reaped) {
            // 子が止まったまま残らないようにする(試験が落ちた場合)。
            _ = linux.kill(@intCast(rc), .KILL);
            var s: i32 = 0;
            _ = linux.waitpid(@intCast(rc), &s, 0);
        };
        var status: i32 = 0;
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, linux.W.UNTRACED));
        var st: u32 = @bitCast(status);
        try testing.expect(linux.W.IFSTOPPED(st));
        try testing.expectEqual(posix.SIG.TSTP, linux.W.STOPSIG(st));
        var buf: [64]u8 = undefined;
        // 止まる前に、括弧つき貼り付けを無効にし、代替画面を出る。
        const until_stop = if (reading)
            alt_screen_on ++ bracketed_paste_on ++ bracketed_paste_off ++ alt_screen_off
        else
            alt_screen_on ++ alt_screen_off;
        try testing.expectEqualStrings(until_stop, try pty.readWritten(&buf, until_stop.len));
        // 止まっている間、端末は元の設定である。
        const stopped = try posix.tcgetattr(pty.slave);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&stopped));
        _ = linux.kill(@intCast(rc), .CONT);
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
        reaped = true;
        st = @bitCast(status);
        try testing.expect(linux.W.IFEXITED(st));
        try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(st));
        const after_resume = if (reading)
            alt_screen_on ++ bracketed_paste_on ++ bracketed_paste_off ++ alt_screen_off
        else
            alt_screen_on ++ alt_screen_off;
        try testing.expectEqualStrings(after_resume, try pty.readWritten(&buf, after_resume.len));
    }
}

test "a stop signal between the two steps of RawMode.leave goes on with the terminal as it was just before the stop (11f)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const pty = try Pty.open();
    defer pty.close();
    const rc = linux.fork();
    if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
    if (rc == 0) {
        _ = linux.setpgid(0, 0);
        const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.TSTP, &dfl, null);
        const raw = RawMode.enter(pty.slave) catch linux.exit_group(98);
        // `leave` の手順をなぞる: 端末を元の設定に戻したところで(`active_fd` はまだ立っている)止まる。
        // 元の設定は `ISIG` が有効なので、この隙間の `Ctrl-Z` は信号になる。
        posix.tcsetattr(pty.slave, .DRAIN, raw.saved) catch linux.exit_group(97);
        _ = linux.kill(linux.getpid(), .TSTP);
        // 再開のあと、端末は止まる直前の設定(元の設定)のままで、生モードに入り直していない。
        const t = posix.tcgetattr(pty.slave) catch linux.exit_group(96);
        if (!t.lflag.ICANON or !t.lflag.ECHO or !t.lflag.ISIG) linux.exit_group(95);
        linux.exit_group(0);
    }
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(@intCast(rc), .KILL);
        var s: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &s, 0);
    };
    var status: i32 = 0;
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, linux.W.UNTRACED));
    var st: u32 = @bitCast(status);
    try testing.expect(linux.W.IFSTOPPED(st));
    _ = linux.kill(@intCast(rc), .CONT);
    try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
    reaped = true;
    st = @bitCast(status);
    try testing.expect(linux.W.IFEXITED(st));
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(st));
}

test "the stop signal handler is in while the alternate screen is held, and a stop signal ignored at the start stays ignored (11f)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.TSTP, &dfl, null);
    defer posix.sigaction(.TSTP, &dfl, null);
    var alt = try AltScreen.enter(pty.slave);
    var during: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, null, &during);
    try testing.expect(during.handler.handler == onStopSignal);
    alt.leave();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.DFL);
    // 起動時に無視されていたら(シェルが job control を使わないときなど)、入れない。
    posix.sigaction(.TSTP, &ign, null);
    var alt2 = try AltScreen.enter(pty.slave);
    posix.sigaction(.TSTP, null, &during);
    try testing.expect(during.handler.handler == posix.SIG.IGN);
    alt2.leave();
    posix.sigaction(.TSTP, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.IGN);
}

test "waitReadable times out with no input, and returns at once when there is input (10b)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var raw = try RawMode.enter(pty.slave);
    defer raw.leave();
    try testing.expect(!waitReadable(pty.slave, 10));
    const typed = "x";
    try testing.expectEqual(typed.len, std.os.linux.write(pty.master, typed.ptr, typed.len));
    try testing.expect(waitReadable(pty.slave, 1000));
}

test "a second leave on a finished RawMode does not disturb the raw mode that is active now" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    var first = try RawMode.enter(pty.slave);
    first.leave();
    var second = try RawMode.enter(pty.slave);
    defer second.leave();
    first.leave();
    try testing.expect(active_fd.load(.acquire) >= 0);
    try testing.expect(!(try posix.tcgetattr(pty.slave)).lflag.ICANON);
}

test "enter installs the signal handlers and leave puts the previous ones back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    // 前のテストの影響を受けないよう、既定の動作に揃えてから始める。
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.TERM, &dfl, null);
    var raw = try RawMode.enter(pty.slave);
    var during: posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &during);
    try testing.expect(during.handler.handler == onFatalSignal);
    raw.leave();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.DFL);
}

test "a signal that was ignored when raw mode began stays ignored, during and after" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pty = try Pty.open();
    defer pty.close();
    const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.HUP, &ign, null);
    defer posix.sigaction(.HUP, &dfl, null);
    var raw = try RawMode.enter(pty.slave);
    var during: posix.Sigaction = undefined;
    posix.sigaction(.HUP, null, &during);
    try testing.expect(during.handler.handler == posix.SIG.IGN);
    raw.leave();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.HUP, null, &after);
    try testing.expect(after.handler.handler == posix.SIG.IGN);
}

test "a fatal signal puts the terminal back and then ends the process by that signal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    // 一覧を `fatal_signals` から取らない(一覧から信号が落ちたときに、このテストが落ちるように)。
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |sig| {
        const pty = try Pty.open();
        defer pty.close();
        const before = try posix.tcgetattr(pty.slave);
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        if (rc == 0) {
            // 子: 生モードに入り、自分に信号を送る。ハンドラが戻して、同じ信号で死ぬはずである。
            // 何かが違えば、信号で死なずに、終了の状態 99 で終わる。
            //
            // Why: テストを動かすプロセスが、`SIGINT` や `SIGQUIT` を無視にして起動されることがある
            // (シェルのバックグラウンド実行 `&`、`nohup` など)。無視は fork した子にも引き継がれ、
            // `enter` は無視された信号にハンドラを入れない(上の「無視された信号はそのまま」の仕様)ので、
            // 子は信号で死なずに 99 で終わり、このテストが落ちる。検証したいのは、ハンドラが入った
            // ときの動作なので、子は入る前に既定の動作に揃える。無視の扱いは、別のテストが見ている。
            const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
            posix.sigaction(sig, &dfl, null);
            _ = RawMode.enter(pty.slave) catch linux.exit_group(98);
            _ = linux.kill(linux.getpid(), sig);
            linux.exit_group(99);
        }
        var status: i32 = 0;
        try testing.expectEqual(rc, linux.waitpid(@intCast(rc), &status, 0));
        const st: u32 = @bitCast(status);
        try testing.expect(linux.W.IFSIGNALED(st));
        try testing.expectEqual(sig, linux.W.TERMSIG(st));
        const after = try posix.tcgetattr(pty.slave);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&after));
    }
}
