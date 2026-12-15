//! The editor pane on the TUI's screen: the opened file, its editor, and the status row (docs/plans/0033-phase11-editor.md, 11d).
//!
//! `sucheme --tui <file>` で開いたファイルの、編集の部品(`editor.zig`)と、ファイルの名前、行の終わり方を
//! まとめて持つ。画面のどこに描くかは `screen.split` と `screen.editorOnly` が決め、キーをどちらの欄に渡すかは
//! `app.zig` の `PaneTerminal` が決める。この部品は、開く、保存する、欄と状態の行を描く、の3つだけを行う。
//!
//! 状態の行: 編集の欄の下の1行に、ファイルの名前、変更の印(`*`)、カーソルの行と桁(1 から数える。桁は
//! タブ位置で数えた表示の桁)を書き、残りを線で埋める。焦点が編集の欄にあるときは `=`、無いときは `-` で
//! 埋める(色に頼らずに、焦点のある欄を見分けるため)。

const std = @import("std");
const sucheme = @import("sucheme");
const editor_mod = @import("editor.zig");
const view = @import("editor_view.zig");
const editor_file = @import("editor_file.zig");
const screen = @import("screen.zig");
const width = @import("../line_editor/width.zig");

const Allocator = std.mem.Allocator;
const Editor = editor_mod.Editor;

pub const OpenError = editor_file.LoadError || editor_mod.SetTextError;

/// A file opened in the editor pane.
pub const FilePane = struct {
    editor: Editor,
    /// The name the file was opened with. Saving writes to it. 呼び出し側が、この部品より長く持つ。
    path: []const u8,
    line_ending: editor_file.LineEnding,
    io: std.Io,
    dir: std.Io.Dir,
    /// Whether the keys go to the editor pane (else to the input pane).
    focused: bool = true,
    /// Where in this file the last evaluation's error was raised, or null (11e). `` Ctrl-X ` `` moves there.
    error_place: ?Location = null,
    /// A short notice the status row shows after the name (12f): the result of a save, the notice before quitting.
    /// 低い画面では履歴の欄が見えないので、同じ結果を状態の行にも出す。編集の欄が次のキーを受けたとき、
    /// 次の評価と、入力欄で行を確定したときに消す。
    notice_buf: [notice_bytes]u8 = undefined,
    notice_len: usize = 0,
    /// Whether the notice is the one before quitting (`quit_notice_input` or `quit_notice_editor`).
    /// 文言は、キーがどちらの欄にあるかで変わるので、描くときに選ぶ。
    quit_notice: bool = false,

    /// Reads the file `path` in `dir`; a file that is not there opens as an empty text, and saving creates it.
    pub fn open(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!FilePane {
        const loaded = try editor_file.load(gpa, io, dir, path);
        defer loaded.deinit(gpa);
        var e: Editor = .init(gpa);
        errdefer e.deinit();
        try e.setText(loaded.decoded.text);
        return .{ .editor = e, .path = path, .line_ending = loaded.decoded.line_ending, .io = io, .dir = dir };
    }

    pub fn deinit(self: *FilePane) void {
        self.editor.deinit();
        self.* = undefined;
    }

    /// Writes the text to the file, with the line ending it was opened with, and marks it saved.
    pub fn save(self: *FilePane) editor_file.SaveError!void {
        try editor_file.save(self.editor.gpa, self.io, self.dir, self.path, self.editor.text(), self.line_ending);
        try self.editor.markSaved();
    }

    /// Sets the notice of the status row. 置き場所に入らない分は、文字の境界で切る。
    pub fn setNotice(self: *FilePane, text: []const u8) void {
        var n = @min(text.len, notice_bytes);
        // 切った所が文字の途中なら、その文字の始まりまで戻す(続きのバイトは 0b10xxxxxx)。
        while (n < text.len and n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(self.notice_buf[0..n], text[0..n]);
        self.notice_len = n;
        self.quit_notice = false;
    }

    /// Sets the notice before quitting with unsaved changes.
    pub fn setQuitNotice(self: *FilePane) void {
        self.notice_len = 0;
        self.quit_notice = true;
    }

    pub fn clearNotice(self: *FilePane) void {
        self.notice_len = 0;
        self.quit_notice = false;
    }

    /// The notice the status row shows now, or "".
    pub fn notice(self: *const FilePane) []const u8 {
        if (self.quit_notice) return if (self.focused) quit_notice_editor else quit_notice_input;
        return self.notice_buf[0..self.notice_len];
    }

    /// What the status row shows now.
    pub fn status(self: *const FilePane) Status {
        const text = self.editor.text();
        const cursor = self.editor.buf.cursor;
        const line = view.lineIndex(text, cursor);
        const start = view.lineStartAt(text, line) orelse 0;
        return .{
            .name = self.path,
            .modified = self.editor.isModified(),
            .line = line + 1,
            .col = view.column(text, start, cursor) + 1,
            .focused = self.focused,
            .prompt = self.editor.promptView(),
            .notice = self.notice(),
        };
    }

    /// Draws the pane in `area`, `cols` wide, with its status row, and returns where its cursor is on the screen.
    /// カーソルは動かさない(欄を描いたあと、どこに置くかは呼び出し側が決める)。
    pub fn draw(self: *FilePane, w: *std.Io.Writer, area: screen.EditorArea, cols: usize) std.Io.Writer.Error!view.Cursor {
        // 対応する括弧は、キーが欄に来ているときだけ示す(焦点の無い欄には、カーソルが無い)。
        self.editor.show_match = self.focused;
        const at = try self.editor.draw(w, area.top, area.rows, cols);
        if (area.status_row != 0) try writeStatus(w, area.status_row, cols, self.status());
        return at;
    }
};

/// A place in the text: a line and a column, both counted from 1, the column in characters (code points), as the
/// session counts them (`Session.Location`).
pub const Location = sucheme.Session.Location;

/// The place of byte `pos` of `text`. `pos` は文字の境界である。
pub fn locationOf(text: []const u8, pos: usize) Location {
    const line = view.lineIndex(text, pos);
    const start = view.lineStartAt(text, line) orelse 0;
    const column = std.unicode.utf8CountCodepoints(text[start..pos]) catch pos - start;
    return .{ .line = @intCast(line + 1), .column = @intCast(column + 1) };
}

/// The byte of `text` at `place`. 行がテキストより後ろなら、テキストの末尾に、桁が行より後ろなら、行末に寄せる。
pub fn posOf(text: []const u8, place: Location) usize {
    if (place.line == 0) return 0;
    const start = view.lineStartAt(text, place.line - 1) orelse return text.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    var pos = start;
    var k: usize = 1;
    while (k < place.column and pos < end) : (k += 1) {
        pos += std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
    }
    return @min(pos, end);
}

/// What the status row shows.
pub const Status = struct {
    name: []const u8,
    modified: bool,
    /// 1 から数えた行と、表示の桁。
    line: usize,
    col: usize,
    focused: bool,
    /// The search or the go-to-line prompt in progress (12d). その間は、名前と位置の代わりに、これを出す。
    prompt: ?editor_mod.PromptView = null,
    /// A short notice (12f). 空でなければ、位置の代わりに、名前のあとに出す。問い合わせの間は出さない。
    notice: []const u8 = "",
};

/// The most bytes of a notice on the status row. 状態の行は1行なので、長い案内は切れる。
pub const notice_bytes = 96;

/// The notice before quitting with unsaved changes, while the keys go to the input pane (12f).
pub const quit_notice_input = "unsaved: Ctrl-D again quits";

/// The same notice while the keys go to the editor pane, where `Ctrl-D` deletes a character.
/// Why: 編集の欄の `Ctrl-D` は1文字を消すので、入力欄の文言に従うと、テキストが変わり、確認もやり直しになる。
/// 先に入力欄へ移るキーを示す。
/// 40 桁の画面で、変更の印と並べても切れない長さにした。
pub const quit_notice_editor = "unsaved: Ctrl-X o, Ctrl-D quits";

/// Writes the status row at `row`, `cols` cells wide: the name, the mark of a change, the line and the column,
/// and a line to the right edge. 問い合わせの間は、その見出しと打った文字を出す。収まらない部分は切る。
/// 名前と問い合わせの制御文字は `?` にする。
pub fn writeStatus(w: *std.Io.Writer, row: usize, cols: usize, s: Status) std.Io.Writer.Error!void {
    try w.print("\x1b[{d};1H", .{row});
    const fill: u8 = if (s.focused) '=' else '-';
    var used: usize = 0;
    try put(w, &.{ fill, fill, ' ' }, &used, cols);
    if (s.prompt) |p| {
        try put(w, p.label, &used, cols);
        try put(w, p.query, &used, cols);
        try put(w, " ", &used, cols);
        try w.splatByteAll(fill, cols - used);
        return;
    }
    if (s.notice.len > 0) {
        // 狭い行では、案内を先に収め、名前は残りの幅に入る分だけを出す(案内の要点が切れないように)。
        const tail = @as(usize, if (s.modified) 2 else 0) + 1 + cells(s.notice) + 1;
        const name_limit = used + (if (cols > used + tail) cols - used - tail else 0);
        try put(w, s.name, &used, name_limit);
        if (s.modified) try put(w, " *", &used, cols);
        try put(w, " ", &used, cols);
        try put(w, s.notice, &used, cols);
        try put(w, " ", &used, cols);
        try w.splatByteAll(fill, cols - used);
        return;
    }
    try put(w, s.name, &used, cols);
    if (s.modified) try put(w, " *", &used, cols);
    var buf: [64]u8 = undefined;
    try put(w, std.fmt.bufPrint(&buf, " L{d} C{d} ", .{ s.line, s.col }) catch "", &used, cols);
    try w.splatByteAll(fill, cols - used);
}

/// Writes the characters of `text` that fit in the cells left before `cols`, and counts them in `used`.
/// 収まらない文字に着いたら、残りを書かない。
fn put(w: *std.Io.Writer, text: []const u8, used: *usize, cols: usize) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const c = charAt(text, i);
        if (used.* + c.cells > cols) return;
        if (c.control) try w.writeByte('?') else try w.writeAll(text[i..c.end]);
        used.* += c.cells;
        i = c.end;
    }
}

/// The cells `put` takes for the whole of `text`.
fn cells(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = charAt(text, i);
        n += c.cells;
        i = c.end;
    }
    return n;
}

/// The character of `text` at byte `i`: where it ends, how many cells it takes, and whether it is a control.
/// 制御文字は `?` の1桁で描く。
fn charAt(text: []const u8, i: usize) struct { end: usize, cells: usize, control: bool } {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    const end = @min(i + len, text.len);
    const cp = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
    const control = cp < 0x20 or (cp >= 0x7F and cp <= 0x9F);
    return .{ .end = end, .cells = if (control) 1 else width.width(cp), .control = control };
}

/// What the error of `FilePane.open` says, after `cannot read <file>: `.
pub fn describeOpenError(e: OpenError) []const u8 {
    return switch (e) {
        error.TooLarge => "the file is larger than 1 MiB",
        error.InvalidUtf8 => "the file is not UTF-8",
        error.MixedLineEndings => "some lines end with LF and others with CR LF",
        error.LoneCarriageReturn, error.CarriageReturn => "the file has a CR that no LF follows",
        else => @errorName(e),
    };
}

/// What the error of `FilePane.save` says, after `cannot save <file>: `.
pub fn describeSaveError(e: editor_file.SaveError) []const u8 {
    return switch (e) {
        error.TooLarge => "the file would be larger than 1 MiB",
        else => @errorName(e),
    };
}

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

fn statusText(cols: usize, s: Status) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try writeStatus(&out.writer, 5, cols, s);
    return out.toOwnedSlice();
}

test "the status row has the name, the mark of a change, the line and the column, and a line to the edge" {
    const focused = try statusText(30, .{ .name = "a.scm", .modified = true, .line = 3, .col = 5, .focused = true });
    defer testing.allocator.free(focused);
    try testing.expectEqualStrings("\x1b[5;1H== a.scm * L3 C5 =============", focused);
    const other = try statusText(30, .{ .name = "a.scm", .modified = false, .line = 1, .col = 1, .focused = false });
    defer testing.allocator.free(other);
    try testing.expectEqualStrings("\x1b[5;1H-- a.scm L1 C1 ---------------", other);
}

test "the status row is cut to a narrow screen, and a wide character that does not fit is left out" {
    const cut = try statusText(8, .{ .name = "abcdef.scm", .modified = true, .line = 1, .col = 1, .focused = false });
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("\x1b[5;1H-- abcde", cut);
    // 全角の文字は 2 桁。7 桁目からは入らないので、書かない(続く ` L1 C1 ` の空白が 1 桁だけ入る)。
    const wide = try statusText(7, .{ .name = "abcあ", .modified = false, .line = 1, .col = 1, .focused = false });
    defer testing.allocator.free(wide);
    try testing.expectEqualStrings("\x1b[5;1H-- abc ", wide);
    const wide8 = try statusText(8, .{ .name = "abcあ", .modified = false, .line = 1, .col = 1, .focused = false });
    defer testing.allocator.free(wide8);
    try testing.expectEqualStrings("\x1b[5;1H-- abcあ", wide8);
    // 制御文字は `?` にする。
    const ctl = try statusText(12, .{ .name = "a\x1bb", .modified = false, .line = 1, .col = 1, .focused = false });
    defer testing.allocator.free(ctl);
    try testing.expectEqualStrings("\x1b[5;1H-- a?b L1 C1", ctl);
}

test "a pane opens a file, keeps its line ending, and saves it back; a missing file opens empty and is created" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.scm", .data = "(a)\r\n(b)\r\n" });
    var pane = try FilePane.open(testing.allocator, testing.io, tmp.dir, "a.scm");
    defer pane.deinit();
    try testing.expectEqualStrings("(a)\n(b)\n", pane.editor.text());
    try testing.expect(!pane.editor.isModified());
    try testing.expectEqual(editor_file.LineEnding.crlf, pane.line_ending);
    _ = try pane.editor.handleKey(.{ .insert = 'x' });
    try testing.expect(pane.editor.isModified());
    try pane.save();
    try testing.expect(!pane.editor.isModified());
    const saved = try tmp.dir.readFileAlloc(testing.io, "a.scm", testing.allocator, .unlimited);
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("x(a)\r\n(b)\r\n", saved);

    var fresh = try FilePane.open(testing.allocator, testing.io, tmp.dir, "new.scm");
    defer fresh.deinit();
    try testing.expectEqualStrings("", fresh.editor.text());
    _ = try fresh.editor.handleKey(.{ .insert = 'y' });
    try fresh.save();
    const created = try tmp.dir.readFileAlloc(testing.io, "new.scm", testing.allocator, .unlimited);
    defer testing.allocator.free(created);
    try testing.expectEqualStrings("y", created);
}

test "a file that cannot be opened in the pane is refused with a reason" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mixed.scm", .data = "a\nb\r\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.scm", .data = "\xff" });
    const mixed = FilePane.open(testing.allocator, testing.io, tmp.dir, "mixed.scm");
    try testing.expectError(error.MixedLineEndings, mixed);
    try testing.expectEqualStrings("some lines end with LF and others with CR LF", describeOpenError(error.MixedLineEndings));
    try testing.expectError(error.InvalidUtf8, FilePane.open(testing.allocator, testing.io, tmp.dir, "bad.scm"));
    try testing.expectEqualStrings("the file is not UTF-8", describeOpenError(error.InvalidUtf8));
}

test "locationOf and posOf turn a byte into a line and a column in characters, and back" {
    // 2 行目は、全角 1 文字(3 バイト)とタブのあとに `x`。桁はバイトでも表示の桁でもなく、文字で数える。
    const text = "ab\nあ\tx\n";
    try testing.expectEqual(Location{ .line = 1, .column = 1 }, locationOf(text, 0));
    try testing.expectEqual(Location{ .line = 2, .column = 1 }, locationOf(text, 3));
    try testing.expectEqual(Location{ .line = 2, .column = 3 }, locationOf(text, 7));
    try testing.expectEqual(@as(usize, 7), posOf(text, .{ .line = 2, .column = 3 }));
    try testing.expectEqual(@as(usize, 3), posOf(text, .{ .line = 2, .column = 1 }));
    // 行より後ろの桁は行末に、テキストより後ろの行は末尾に寄せる。
    try testing.expectEqual(@as(usize, 2), posOf(text, .{ .line = 1, .column = 50 }));
    try testing.expectEqual(text.len, posOf(text, .{ .line = 9, .column = 1 }));
    // 最後の行(改行のあとの空の行)も行である。
    try testing.expectEqual(text.len, posOf(text, .{ .line = 3, .column = 1 }));
}

test "the status of a pane counts the line and the display column of the cursor from 1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.scm", .data = "ab\n\tc\n" });
    var pane = try FilePane.open(testing.allocator, testing.io, tmp.dir, "a.scm");
    defer pane.deinit();
    // 2 行目の `c` の上: タブで 8 桁進むので、桁は 9。
    pane.editor.buf.cursor = 4;
    const s = pane.status();
    try testing.expectEqual(@as(usize, 2), s.line);
    try testing.expectEqual(@as(usize, 9), s.col);
    try testing.expect(!s.modified);
    try testing.expect(s.focused);
    // 描くと、欄の行と状態の行を書く。
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const at = try pane.draw(&out.writer, .{ .top = 1, .rows = 3, .status_row = 4 }, 20);
    try testing.expectEqual(@as(usize, 2), at.row);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[4;1H== a.scm L2 C9 ====") != null);
    // 状態の行が 0 なら、書かない。
    var quiet: std.Io.Writer.Allocating = .init(testing.allocator);
    defer quiet.deinit();
    _ = try pane.draw(&quiet.writer, .{ .top = 1, .rows = 1, .status_row = 0 }, 20);
    try testing.expect(std.mem.indexOf(u8, quiet.written(), "a.scm") == null);
}

test "the status row shows a notice after the name in place of the place, and a prompt wins over it" {
    const s = try statusText(30, .{ .name = "a.scm", .modified = true, .line = 3, .col = 5, .focused = true, .notice = "saved" });
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\x1b[5;1H== a.scm * saved =============", s);
    const p = try statusText(30, .{ .name = "a.scm", .modified = false, .line = 1, .col = 1, .focused = true, .notice = "saved", .prompt = .{ .label = "I-search: ", .query = "x" } });
    defer testing.allocator.free(p);
    try testing.expect(std.mem.indexOf(u8, p, "saved") == null);
}

test "on a narrow status row, the notice comes whole and the name takes what is left" {
    // 名前が長くても、案内の要点(末尾の quits)は切れない。名前は、残りの幅に入る分だけ出る。
    const s = try statusText(40, .{ .name = "a-long-file-name.scm", .modified = true, .line = 1, .col = 1, .focused = true, .notice = quit_notice_editor });
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\x1b[5;1H== a- * " ++ quit_notice_editor ++ " ", s);
    // 名前の入る余地が無ければ、名前を出さない。
    const none = try statusText(32, .{ .name = "a.scm", .modified = false, .line = 1, .col = 1, .focused = false, .notice = quit_notice_input });
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("\x1b[5;1H--  " ++ quit_notice_input ++ " ", none);
    // 幅に余裕があれば、名前は切らない。
    const roomy = try statusText(80, .{ .name = "a-long-file-name.scm", .modified = false, .line = 1, .col = 1, .focused = true, .notice = "saved" });
    defer testing.allocator.free(roomy);
    try testing.expect(std.mem.indexOf(u8, roomy, "== a-long-file-name.scm saved ==") != null);
}

test "the notice before quitting names the keys for the pane that has them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pane: FilePane = try .open(testing.allocator, testing.io, tmp.dir, "q.scm");
    defer pane.deinit();
    pane.setQuitNotice();
    try testing.expectEqualStrings(quit_notice_editor, pane.status().notice);
    pane.focused = false;
    try testing.expectEqualStrings(quit_notice_input, pane.status().notice);
    // ほかの案内に替えると、終わる前の案内ではなくなる。
    pane.setNotice("saved");
    pane.focused = true;
    try testing.expectEqualStrings("saved", pane.status().notice);
    pane.setQuitNotice();
    pane.clearNotice();
    try testing.expectEqualStrings("", pane.status().notice);
}

test "a notice of the pane is kept until it is cleared, and a long one is cut at a character" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pane: FilePane = try .open(testing.allocator, testing.io, tmp.dir, "n.scm");
    defer pane.deinit();
    try testing.expectEqualStrings("", pane.status().notice);
    pane.setNotice("saved");
    try testing.expectEqualStrings("saved", pane.status().notice);
    pane.clearNotice();
    try testing.expectEqualStrings("", pane.status().notice);
    // 置き場所より長い案内は、文字の境界で切る。「あ」は3バイトなので、1バイトずらすと、上限が文字の途中に来る。
    var long: [298]u8 = undefined;
    long[0] = 'a';
    for (0..99) |k| @memcpy(long[1 + k * 3 ..][0..3], "あ");
    pane.setNotice(&long);
    const kept = pane.status().notice;
    try testing.expect(kept.len <= notice_bytes);
    try testing.expect(kept.len > notice_bytes - 3);
    try testing.expect(std.unicode.utf8ValidateSlice(kept));
}

test "the status row shows the prompt in place of the name and the place, and cuts it at the edge" {
    const s = try statusText(30, .{ .name = "a.scm", .modified = true, .line = 3, .col = 5, .focused = true, .prompt = .{ .label = "I-search: ", .query = "de" } });
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\x1b[5;1H== I-search: de ==============", s);
    // 問い合わせの制御文字は `?` にし、収まらない部分は切る。
    const cut = try statusText(16, .{ .name = "a.scm", .modified = false, .line = 1, .col = 1, .focused = false, .prompt = .{ .label = "Goto line: ", .query = "1\x1b23" } });
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("\x1b[5;1H-- Goto line: 1?", cut);
}

test "a pane in a search shows the prompt on its status row" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.scm", .data = "(a)" });
    var pane = try FilePane.open(testing.allocator, testing.io, tmp.dir, "a.scm");
    defer pane.deinit();
    pane.editor.buf.cursor = 3;
    _ = try pane.editor.handleKey(.{ .ctrl = 0x12 });
    _ = try pane.editor.handleKey(.{ .insert = 'a' });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try pane.draw(&out.writer, .{ .top = 1, .rows = 1, .status_row = 2 }, 40);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2;1H== I-search backward: a ==") != null);
}

test "the matching parenthesis is shown only while the pane has the keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.scm", .data = "(a)" });
    var pane = try FilePane.open(testing.allocator, testing.io, tmp.dir, "a.scm");
    defer pane.deinit();
    pane.editor.buf.cursor = 3;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try pane.draw(&out.writer, .{ .top = 1, .rows = 1, .status_row = 0 }, 20);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 \x1b[7m(\x1b[27ma)", out.written());
    out.clearRetainingCapacity();
    pane.focused = false;
    _ = try pane.draw(&out.writer, .{ .top = 1, .rows = 1, .status_row = 0 }, 20);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[K1 (a)", out.written());
}
