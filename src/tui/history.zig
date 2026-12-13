//! The history pane's data: the evaluations of a TUI session, each as an input and what came out of it.
//!
//! 10b の出力欄は、行の配列だった。10c は、評価ごとの「組」(`Entry`)にする。組は、入力の文字列と、出てきたものの
//! 断片(`Part`)の列である。断片には種別があり(`Kind`)、表示の側が、入力、プログラムの出力、評価の結果の値、
//! 誤りを見分けて描く。端末にも画面にも触れない。
//!
//! 文字列は、受け取ったままの生のバイトで持つ。端末へ渡せる形にする作業(`screen.zig` の `sanitize`)は、
//! 描くときに、見える行だけに行う。足す費用は、バイト数に比例するだけで、行の数や長さに依らない。

const std = @import("std");

const Allocator = std.mem.Allocator;

/// What a piece of the history is. The screen shows each kind in its own way.
pub const Kind = enum {
    /// What was typed: the closed expression, which can take several lines.
    input,
    /// What the program wrote to its console output (`display` and the like).
    output,
    /// What the program wrote to `current-error-port`.
    stderr,
    /// A line the program read from the input pane while it ran (12b).
    typed,
    /// The value an expression gave.
    value,
    /// The description of the error that ended the evaluation.
    err,
    /// What the TUI says about the evaluation (`interrupted`, a limit that was hit).
    note,
};

/// A run of text of one kind. Consecutive writes of one kind are one part, so `(display "a") (display "b")` is `ab`.
pub const Part = struct {
    kind: Kind,
    text: []u8,
};

/// One evaluation: the input (empty for a message that came with no input), then what came out, in order.
pub const Entry = struct {
    input: []u8,
    parts: std.ArrayList(Part) = .empty,
    /// The bytes this entry holds: the input and every part.
    bytes: usize = 0,

    fn deinit(self: *Entry, gpa: Allocator) void {
        gpa.free(self.input);
        for (self.parts.items) |p| gpa.free(p.text);
        self.parts.deinit(gpa);
    }
};

/// The most entries the history keeps; older entries are dropped.
pub const default_max_entries: usize = 1000;

/// The most bytes the history keeps in all; older entries are dropped. The newest entry is always kept.
///
/// Why: 1回の評価の出力は上限(`app.max_output_bytes`)で抑えられるが、組の個数だけで抑えると、大きな出力が
/// 並んだときの合計が大きくなる。個数と合計の両方で上限を持つ。
pub const default_max_bytes: usize = 8 * 1024 * 1024;

/// The entries of a session, oldest first.
///
/// 先頭の削除を、先頭の位置(`head`)を進めるだけにする。削除した分が溜まったら、まとめて詰める。
/// 1つ削除するたびに残り全部を動かす形(10b の `Transcript` の `orderedRemove(0)`)にしない。
pub const History = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The first live entry in `entries`; the ones before it are already freed.
    head: usize = 0,
    /// The bytes the live entries hold.
    bytes: usize = 0,
    max_entries: usize = default_max_entries,
    max_bytes: usize = default_max_bytes,

    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *History) void {
        for (self.live()) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    /// The entries that are kept, oldest first.
    pub fn live(self: *const History) []Entry {
        return self.entries.items[self.head..];
    }

    /// The newest entry, or null when there is none.
    pub fn last(self: *const History) ?*Entry {
        const l = self.live();
        return if (l.len == 0) null else &l[l.len - 1];
    }

    /// Starts an entry for `input`, which may be empty. Older entries are dropped past the limits.
    pub fn begin(self: *History, input: []const u8) Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, input);
        errdefer self.gpa.free(owned);
        try self.entries.append(self.gpa, .{ .input = owned, .bytes = owned.len });
        self.bytes += owned.len;
        self.trim();
    }

    /// Adds `text` of `kind` to the newest entry, or to a new entry with no input when there is none.
    ///
    /// 直前の断片と同じ種別なら、その断片に続ける。空の `text` は何もしない。
    pub fn add(self: *History, kind: Kind, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        if (self.last() == null) try self.begin("");
        const entry = self.last().?;
        if (entry.parts.items.len > 0) {
            const tail = &entry.parts.items[entry.parts.items.len - 1];
            if (tail.kind == kind) {
                tail.text = try self.gpa.realloc(tail.text, tail.text.len + text.len);
                @memcpy(tail.text[tail.text.len - text.len ..], text);
                entry.bytes += text.len;
                self.bytes += text.len;
                self.trim();
                return;
            }
        }
        const owned = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned);
        try entry.parts.append(self.gpa, .{ .kind = kind, .text = owned });
        entry.bytes += text.len;
        self.bytes += text.len;
        self.trim();
    }

    /// Drops the oldest entries while there are too many or they hold too many bytes. The newest stays.
    fn trim(self: *History) void {
        while (self.live().len > 1 and (self.live().len > self.max_entries or self.bytes > self.max_bytes)) {
            const e = &self.entries.items[self.head];
            self.bytes -= e.bytes;
            e.deinit(self.gpa);
            self.head += 1;
        }
        // 削除済みの分が、生きている分より多くなったら詰める。1回の費用は生きている分に比例し、
        // 詰めるのは、その数だけ削除したあとなので、1つの削除あたりの費用は一定である。
        if (self.head > 0 and self.head >= self.live().len) {
            const n = self.live().len;
            std.mem.copyForwards(Entry, self.entries.items[0..n], self.entries.items[self.head..]);
            self.entries.shrinkRetainingCapacity(n);
            self.head = 0;
        }
    }
};

/// Where `prevLine` is in a piece of text: what has not been given yet is `rest`, the front of the text.
pub const Backward = struct {
    rest: []const u8,

    pub fn init(text: []const u8) Backward {
        return .{ .rest = text };
    }

    /// Gives the last line not yet given, without its newline, or null when there is none.
    ///
    /// 末尾の改行は、最後の行の終わりであり、空の行を作らない。途中の空の行は、行である。
    pub fn prev(self: *Backward) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var t = self.rest;
        if (t[t.len - 1] == '\n') t = t[0 .. t.len - 1];
        if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| {
            self.rest = t[0 .. i + 1];
            return t[i + 1 ..];
        }
        self.rest = "";
        return t;
    }

    /// Whether every line has been given.
    pub fn done(self: Backward) bool {
        return self.rest.len == 0;
    }
};

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

test "an entry holds its input, then what came out in order, and a write of the same kind continues the part" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try h.begin("(display \"a\")");
    try h.add(.output, "a");
    try h.add(.output, "b");
    try h.add(.value, "1\n");
    try h.add(.output, "c");
    const e = h.last().?;
    try testing.expectEqualStrings("(display \"a\")", e.input);
    try testing.expectEqual(@as(usize, 3), e.parts.items.len);
    try testing.expectEqualStrings("ab", e.parts.items[0].text);
    try testing.expectEqual(Kind.value, e.parts.items[1].kind);
    try testing.expectEqualStrings("c", e.parts.items[2].text);
    try testing.expectEqual(@as(usize, 13 + 2 + 2 + 1), e.bytes);
}

test "an empty write adds nothing, and a write with no entry makes an entry with no input" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try h.add(.note, "");
    try testing.expectEqual(@as(usize, 0), h.live().len);
    try h.add(.note, "hello");
    try testing.expectEqual(@as(usize, 1), h.live().len);
    try testing.expectEqualStrings("", h.last().?.input);
}

test "the history drops the oldest entries past its entry limit, and keeps the byte total of what is left" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    h.max_entries = 3;
    for ([_][]const u8{ "1", "22", "333", "4444", "55555" }) |s| try h.begin(s);
    try testing.expectEqual(@as(usize, 3), h.live().len);
    try testing.expectEqualStrings("333", h.live()[0].input);
    try testing.expectEqualStrings("55555", h.live()[2].input);
    try testing.expectEqual(@as(usize, 3 + 4 + 5), h.bytes);
}

test "the history drops the oldest entries past its byte limit, but never the newest" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    h.max_bytes = 10;
    try h.begin("aaaa");
    try h.begin("bbbb");
    try testing.expectEqual(@as(usize, 2), h.live().len);
    try h.begin("cccc");
    // 12 バイトは 10 を超えるので、いちばん古い組が落ちる。
    try testing.expectEqual(@as(usize, 2), h.live().len);
    try testing.expectEqualStrings("bbbb", h.live()[0].input);
    // 1つで上限を超えても、新しい組は残る。
    try h.add(.output, "0123456789abcdef");
    try testing.expectEqual(@as(usize, 1), h.live().len);
    try testing.expectEqualStrings("cccc", h.live()[0].input);
    try testing.expectEqual(@as(usize, 4 + 16), h.bytes);
}

test "the history keeps entries that hold exactly the byte limit, and exactly the entry limit" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    h.max_bytes = 8;
    h.max_entries = 2;
    try h.begin("aaaa");
    try h.begin("bbbb");
    try testing.expectEqual(@as(usize, 2), h.live().len);
    try testing.expectEqual(@as(usize, 8), h.bytes);
    // 1バイト超えると、いちばん古い組が落ちる。
    try h.add(.output, "x");
    try testing.expectEqual(@as(usize, 1), h.live().len);
}

test "a long run of drops keeps the order and the byte total, and compacts the entries" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    h.max_entries = 4;
    var buf: [8]u8 = undefined;
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        try h.begin(std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
        try h.add(.output, "x");
    }
    try testing.expectEqual(@as(usize, 4), h.live().len);
    try testing.expectEqualStrings("96", h.live()[0].input);
    try testing.expectEqualStrings("99", h.live()[3].input);
    // 削除済みの分が溜まり続けない。
    try testing.expect(h.entries.items.len <= 2 * h.max_entries);
    var total: usize = 0;
    for (h.live()) |e| total += e.bytes;
    try testing.expectEqual(total, h.bytes);
}

test "Backward gives the lines of a text from the last, and a final newline makes no empty line" {
    var b: Backward = .init("a\n\nb\n");
    try testing.expectEqualStrings("b", b.prev().?);
    try testing.expect(!b.done());
    try testing.expectEqualStrings("", b.prev().?);
    try testing.expectEqualStrings("a", b.prev().?);
    try testing.expect(b.done());
    try testing.expectEqual(@as(?[]const u8, null), b.prev());
    var no_newline: Backward = .init("x\ny");
    try testing.expectEqualStrings("y", no_newline.prev().?);
    try testing.expectEqualStrings("x", no_newline.prev().?);
    // 改行だけの文字列は、空の行が1つである。
    var only: Backward = .init("\n");
    try testing.expectEqualStrings("", only.prev().?);
    try testing.expectEqual(@as(?[]const u8, null), only.prev());
    var two: Backward = .init("\n\n");
    try testing.expectEqualStrings("", two.prev().?);
    try testing.expectEqualStrings("", two.prev().?);
    try testing.expectEqual(@as(?[]const u8, null), two.prev());
}
