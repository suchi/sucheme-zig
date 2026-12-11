//! Loading and saving the file of the editor pane (docs/plans/0033-phase11-editor.md, 11c).
//!
//! 編集の欄のファイルを読み、検査し、保存する部品である。`Session` はファイルを開かないので、ファイルの
//! 読み書きは表示の層のこの部品が行う(計画書 0033 の「層の分け方」)。画面には触れない。
//!
//! 読み込みの規則(計画書 0033 の決定7):
//! - 大きさの上限は 1 MiB(`max_file_bytes`。プログラムのファイルと同じ)。
//! - UTF-8 だけを開く。正しくない列があれば、開かずに断る。
//! - 行の終わりは、すべて LF か、すべて CR LF のどちらかでなければならない。混ざったファイルと、LF の続かない
//!   CR を含むファイルは、開かずに断る。CR LF のファイルは、バッファの中では LF にして持ち、保存で CR LF に
//!   戻す。改行の無いファイルは LF として扱う。
//! - 最後の行の改行の有無は、バッファのテキストの末尾の LF として、そのまま残る(読み込みと保存で変えない)。
//! - ファイルが無いときは、空のテキストで開き、保存で作る(決定1)。
//!
//! 保存は、同じディレクトリの一時ファイルに書き、ディスクへ書き出してから、元の名前へ改名する
//! (`std.Io.Dir.createFileAtomic`)。書き込みの途中で止まっても、元のファイルは壊れない。一時ファイルには、
//! 作ったあとに、元のファイルの許可(permissions)を付け直す(umask の影響を受けない)。新しいファイルの許可は
//! 固定しない。所有者は引き継がない。改名で置き換えるので、元の名前がシンボリックリンクのときはリンクが通常の
//! ファイルに置き換わり、ハードリンクは切れる。Windows での改名と許可の付け直しの動作は、実機では確かめて
//! いない(計画書 0033 の決定9)。

const std = @import("std");
const editor = @import("editor.zig");

const Allocator = std.mem.Allocator;

/// The size of the largest file the pane opens or saves, in bytes.
///
/// Why: 編集の欄のテキストの上限(`editor.max_bytes`)と同じにする。CR LF のファイルは、保存すると
/// テキストより大きくなるので、保存のときにも上限を確かめる(`encode`)。
pub const max_file_bytes: usize = editor.max_bytes;

/// How the lines of a file end.
pub const LineEnding = enum { lf, crlf };

pub const DecodeError = error{
    OutOfMemory,
    /// The bytes are not valid UTF-8.
    InvalidUtf8,
    /// Some lines end with LF and others with CR LF.
    MixedLineEndings,
    /// A CR that no LF follows.
    LoneCarriageReturn,
};

/// The text of a file as the pane holds it: lines end with LF only.
pub const Decoded = struct {
    /// LF だけで行が終わるテキスト。呼び出し側が解放する。
    text: []u8,
    /// How the lines of the file ended, to be put back when it is saved.
    line_ending: LineEnding,
};

/// Checks the bytes of a file and turns them into the text the pane holds.
pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Decoded {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    var lf: usize = 0;
    var crlf: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        switch (bytes[i]) {
            '\r' => {
                if (i + 1 >= bytes.len or bytes[i + 1] != '\n') return error.LoneCarriageReturn;
                crlf += 1;
                i += 1;
            },
            '\n' => lf += 1,
            else => {},
        }
    }
    if (lf > 0 and crlf > 0) return error.MixedLineEndings;
    if (crlf == 0) return .{ .text = try gpa.dupe(u8, bytes), .line_ending = .lf };
    const text = try gpa.alloc(u8, bytes.len - crlf);
    var n: usize = 0;
    for (bytes) |b| {
        if (b == '\r') continue;
        text[n] = b;
        n += 1;
    }
    return .{ .text = text, .line_ending = .crlf };
}

pub const EncodeError = error{
    OutOfMemory,
    /// The bytes of the file would be larger than `max_file_bytes`.
    TooLarge,
};

/// The bytes of the file for `text` (whose lines end with LF), with the lines ending as `line_ending` says.
/// 呼び出し側が解放する。
pub fn encode(gpa: Allocator, text: []const u8, line_ending: LineEnding) EncodeError![]u8 {
    const extra = switch (line_ending) {
        .lf => 0,
        .crlf => std.mem.countScalar(u8, text, '\n'),
    };
    const size = text.len + extra;
    if (size > max_file_bytes) return error.TooLarge;
    const bytes = try gpa.alloc(u8, size);
    var n: usize = 0;
    for (text) |b| {
        if (b == '\n' and line_ending == .crlf) {
            bytes[n] = '\r';
            n += 1;
        }
        bytes[n] = b;
        n += 1;
    }
    return bytes;
}

/// A file read for the pane.
pub const Loaded = struct {
    decoded: Decoded,
    /// The file was there. When it was not, the text is empty and saving creates the file.
    exists: bool,

    pub fn deinit(self: Loaded, gpa: Allocator) void {
        gpa.free(self.decoded.text);
    }
};

pub const LoadError = DecodeError || std.Io.File.OpenError || std.Io.File.Reader.Error || error{
    /// The file is larger than `max_file_bytes`.
    TooLarge,
};

/// Reads and checks the file `path` in `dir`. A file that is not there gives an empty text.
///
/// Why: `readFileAlloc` の上限は、ちょうど上限の大きさのファイルを断った。プログラムのファイルの
/// 読み取り(`src/main.zig` の `readProgram`)と同じ、開いて `allocRemaining` する形にする。
pub fn load(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) LoadError!Loaded {
    const file = dir.openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{ .decoded = .{ .text = try gpa.alloc(u8, 0), .line_ending = .lf }, .exists = false },
        else => |other| return other,
    };
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader: std.Io.File.Reader = .init(file, io, &buffer);
    const bytes = reader.interface.allocRemaining(gpa, .limited(max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        error.ReadFailed => return reader.err orelse error.Unexpected,
    };
    defer gpa.free(bytes);
    return .{ .decoded = try decode(gpa, bytes), .exists = true };
}

pub const SaveError = EncodeError || std.Io.Dir.CreateFileAtomicError || std.Io.File.Writer.Error ||
    std.Io.File.Atomic.ReplaceError || std.Io.Dir.StatFileError || std.Io.File.SetPermissionsError ||
    std.Io.File.SyncError;

/// Writes `text` (whose lines end with LF) to the file `path` in `dir`, with the lines ending as `line_ending`
/// says. The file is written in full to a temporary file in the same directory, which then takes its name.
/// 失敗したときは、元のファイルを変えない。
pub fn save(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, text: []const u8, line_ending: LineEnding) SaveError!void {
    const bytes = try encode(gpa, text, line_ending);
    defer gpa.free(bytes);
    // 新しいファイルの許可は固定しない(既定の許可から、プロセスの umask を引いたもの)。
    const original: ?std.Io.File.Permissions = if (dir.statFile(io, path, .{})) |st| st.permissions else |e| switch (e) {
        error.FileNotFound => null,
        else => |other| return other,
    };
    var atomic = try dir.createFileAtomic(io, path, .{ .permissions = original orelse .default_file, .replace = true });
    defer atomic.deinit(io);
    // Why: 作るときの許可は umask で削られる(0o664 が 0o644 になる)。元のファイルの許可を、作ったあとに
    // 付け直す(umask の影響を受けない)。
    if (original) |p| try atomic.file.setPermissions(io, p);
    try atomic.file.writeStreamingAll(io, bytes);
    // 改名の前に、中身をディスクに書き出す(電源断のあとに、改名だけが残って中身が空になるのを防ぐ)。
    try atomic.file.sync(io);
    try atomic.replace(io);
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

fn expectDecoded(expected_text: []const u8, expected_ending: LineEnding, bytes: []const u8) !void {
    const d = try decode(testing.allocator, bytes);
    defer testing.allocator.free(d.text);
    try testing.expectEqualStrings(expected_text, d.text);
    try testing.expectEqual(expected_ending, d.line_ending);
}

test "decode keeps LF files, turns CR LF files into LF, and keeps whether the last line ends" {
    try expectDecoded("a\nb\n", .lf, "a\nb\n");
    try expectDecoded("a\nb", .lf, "a\nb");
    try expectDecoded("a\nb\n", .crlf, "a\r\nb\r\n");
    try expectDecoded("a\nb", .crlf, "a\r\nb");
    // 改行の無いファイルと空のファイルは LF。
    try expectDecoded("abc", .lf, "abc");
    try expectDecoded("", .lf, "");
    // UTF-8 の BOM は、文字として残る。
    try expectDecoded("\u{FEFF}x\n", .crlf, "\u{FEFF}x\r\n");
}

test "decode refuses invalid UTF-8, mixed line endings and a CR with no LF after it" {
    try testing.expectError(error.InvalidUtf8, decode(testing.allocator, "a\xffb"));
    try testing.expectError(error.InvalidUtf8, decode(testing.allocator, "\xe3\x81"));
    try testing.expectError(error.MixedLineEndings, decode(testing.allocator, "a\r\nb\nc"));
    try testing.expectError(error.MixedLineEndings, decode(testing.allocator, "a\nb\r\n"));
    try testing.expectError(error.LoneCarriageReturn, decode(testing.allocator, "a\rb"));
    try testing.expectError(error.LoneCarriageReturn, decode(testing.allocator, "a\r"));
    try testing.expectError(error.LoneCarriageReturn, decode(testing.allocator, "a\r\r\n"));
}

test "encode puts the line endings back, and refuses a file past the limit" {
    const lf = try encode(testing.allocator, "a\nb", .lf);
    defer testing.allocator.free(lf);
    try testing.expectEqualStrings("a\nb", lf);
    const crlf = try encode(testing.allocator, "a\nb\n", .crlf);
    defer testing.allocator.free(crlf);
    try testing.expectEqualStrings("a\r\nb\r\n", crlf);
    // 上限ちょうどは書ける。CR を足すと上限を超えるテキストは断る。
    const full = try testing.allocator.alloc(u8, max_file_bytes);
    defer testing.allocator.free(full);
    @memset(full, 'x');
    const ok = try encode(testing.allocator, full, .crlf);
    testing.allocator.free(ok);
    full[0] = '\n';
    const lf_full = try encode(testing.allocator, full, .lf);
    testing.allocator.free(lf_full);
    try testing.expectError(error.TooLarge, encode(testing.allocator, full, .crlf));
}

test "decode and encode round-trip the bytes of a file" {
    const samples = [_][]const u8{ "", "x", "a\nb\n", "a\r\nb", "\r\n\r\n", "あ\r\nい\r\n" };
    for (samples) |s| {
        const d = try decode(testing.allocator, s);
        defer testing.allocator.free(d.text);
        const back = try encode(testing.allocator, d.text, d.line_ending);
        defer testing.allocator.free(back);
        try testing.expectEqualStrings(s, back);
    }
}

test "load reads a file, gives an empty text for a missing one, and refuses one past the limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.scm", .data = "(a)\r\n(b)\r\n" });
    const got = try load(testing.allocator, io, tmp.dir, "crlf.scm");
    defer got.deinit(testing.allocator);
    try testing.expect(got.exists);
    try testing.expectEqualStrings("(a)\n(b)\n", got.decoded.text);
    try testing.expectEqual(LineEnding.crlf, got.decoded.line_ending);

    const missing = try load(testing.allocator, io, tmp.dir, "new.scm");
    defer missing.deinit(testing.allocator);
    try testing.expect(!missing.exists);
    try testing.expectEqualStrings("", missing.decoded.text);

    const big = try testing.allocator.alloc(u8, max_file_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.scm", .data = big });
    try testing.expectError(error.TooLarge, load(testing.allocator, io, tmp.dir, "big.scm"));
    try tmp.dir.writeFile(io, .{ .sub_path = "fits.scm", .data = big[0..max_file_bytes] });
    const fits = try load(testing.allocator, io, tmp.dir, "fits.scm");
    defer fits.deinit(testing.allocator);
    try testing.expectEqual(max_file_bytes, fits.decoded.text.len);

    try tmp.dir.writeFile(io, .{ .sub_path = "mixed.scm", .data = "a\r\nb\n" });
    try testing.expectError(error.MixedLineEndings, load(testing.allocator, io, tmp.dir, "mixed.scm"));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.scm", .data = "\xff" });
    try testing.expectError(error.InvalidUtf8, load(testing.allocator, io, tmp.dir, "bad.scm"));
}

test "save writes the file with its line endings, creates a missing one, and keeps the permissions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "f.scm", .data = "old\r\n" });
    try save(testing.allocator, io, tmp.dir, "f.scm", "new\nline", .crlf);
    const back = try tmp.dir.readFileAlloc(io, "f.scm", testing.allocator, .limited(100));
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("new\r\nline", back);

    try save(testing.allocator, io, tmp.dir, "created.scm", "x\n", .lf);
    const created = try tmp.dir.readFileAlloc(io, "created.scm", testing.allocator, .limited(100));
    defer testing.allocator.free(created);
    try testing.expectEqualStrings("x\n", created);

    if (@import("builtin").os.tag != .windows) {
        // グループに書き込みを許す許可は、作るときの umask(多くは 0o022)で削られるので、付け直しを確かめられる。
        const mode: std.Io.File.Permissions = .fromMode(0o664);
        try tmp.dir.setFilePermissions(io, "f.scm", mode, .{});
        try save(testing.allocator, io, tmp.dir, "f.scm", "again\n", .crlf);
        const st = try tmp.dir.statFile(io, "f.scm", .{});
        try testing.expectEqual(mode.toMode() & 0o777, st.permissions.toMode() & 0o777);
    }
}

test "a save that is refused leaves the file as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "f.scm", .data = "keep\n" });
    const full = try testing.allocator.alloc(u8, max_file_bytes);
    defer testing.allocator.free(full);
    @memset(full, '\n');
    try testing.expectError(error.TooLarge, save(testing.allocator, io, tmp.dir, "f.scm", full, .crlf));
    const back = try tmp.dir.readFileAlloc(io, "f.scm", testing.allocator, .limited(100));
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("keep\n", back);
}
