//! Collects what an evaluation writes into the history, tagged with the stream it came from.
//!
//! 評価は、結果の値、プログラムの出力、`current-error-port` への出力を、3つの書き手(`Sink`)に書く。
//! 3つは、1つの `Recorder` を共有し、書かれた順に、種別つきで `History` に溜まる。端末には書かない。
//! 1回の評価が溜められるバイト数には上限があり(`Limits`)、超えたら、書き込みを失敗させて評価を止める。

const std = @import("std");
const history = @import("history.zig");

const Allocator = std.mem.Allocator;
const Kind = history.Kind;
const History = history.History;

/// Which of the two limits a write ran into.
pub const Stream = enum {
    /// The values and the program's console output share one limit.
    output,
    /// What the program wrote to `current-error-port`.
    stderr,
};

/// The most bytes one evaluation can write, per group of streams.
pub const Limits = struct {
    output: usize,
    stderr: usize,
};

/// What a new piece (a change of kind) costs against its limit, besides its bytes.
///
/// Why: 種別が変わるたびに、履歴に新しい断片ができ、バイト数のほかに、断片の管理の費用がかかる。
/// 1バイトずつ、種別を交互に書く式が、上限の中で、断片を数百万個作らないように、断片の始まりに、
/// 固定の費用を数える。
pub const piece_cost: usize = 64;

pub const Recorder = struct {
    gpa: Allocator,
    history: *History,
    limits: Limits,
    used_output: usize = 0,
    used_stderr: usize = 0,
    /// What has been written since the last `flush`, all of `pending_kind`.
    pending: std.ArrayList(u8) = .empty,
    pending_kind: Kind = .output,
    /// Whether this evaluation has started a piece of `pending_kind` that a write of the same kind continues.
    ///
    /// Why: 評価の途中の `flush`(12a の描き直し)で `pending` が空になっても、同じ種別の続きは同じ断片である。
    /// 費用を数え直すと、同じ出力が、描き直しの回数で上限に当たるかどうかが変わる。`reset` で降ろす。
    piece_open: bool = false,
    /// The limit that stopped a write, or null. Cleared by `reset`.
    overflowed: ?Stream = null,

    pub fn init(gpa: Allocator, h: *History, limits: Limits) Recorder {
        return .{ .gpa = gpa, .history = h, .limits = limits };
    }

    pub fn deinit(self: *Recorder) void {
        self.pending.deinit(self.gpa);
    }

    /// Starts counting for a new evaluation. What is pending stays; call `flush` first.
    pub fn reset(self: *Recorder) void {
        self.used_output = 0;
        self.used_stderr = 0;
        self.overflowed = null;
        self.piece_open = false;
    }

    /// Moves what is pending into the history, and makes the next write start a new piece: the caller adds a part
    /// of its own to the newest entry in between (12b, a line the program read).
    pub fn breakPiece(self: *Recorder) Allocator.Error!void {
        try self.flush();
        self.piece_open = false;
    }

    /// Moves what is pending into the newest entry of the history.
    pub fn flush(self: *Recorder) Allocator.Error!void {
        if (self.pending.items.len == 0) return;
        defer self.pending.clearRetainingCapacity();
        try self.history.add(self.pending_kind, self.pending.items);
    }

    /// Writes `bytes` as `kind`. Writes what fits and fails with `WriteFailed` when the limit is reached.
    fn write(self: *Recorder, kind: Kind, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        const stream: Stream = if (kind == .stderr) .stderr else .output;
        const used = if (stream == .stderr) &self.used_stderr else &self.used_output;
        const limit = if (stream == .stderr) self.limits.stderr else self.limits.output;
        const starts_piece = !self.piece_open or self.pending_kind != kind;
        if (self.pending.items.len > 0 and self.pending_kind != kind) self.flush() catch return error.WriteFailed;
        const cost: usize = if (starts_piece) piece_cost else 0;
        const room = limit -| (used.* +| cost);
        const fit = @min(bytes.len, room);
        if (starts_piece and used.* +| cost > limit) {
            self.overflowed = stream;
            return error.WriteFailed;
        }
        used.* += cost + fit;
        self.pending_kind = kind;
        self.piece_open = true;
        self.pending.appendSlice(self.gpa, bytes[0..fit]) catch return error.WriteFailed;
        if (fit < bytes.len) {
            self.overflowed = stream;
            return error.WriteFailed;
        }
    }
};

/// A writer of one kind into a `Recorder`. It has no buffer: every write goes to the recorder at once, so the
/// order between the sinks is the order the program wrote in.
pub const Sink = struct {
    writer: std.Io.Writer,
    recorder: *Recorder,
    kind: Kind,

    pub fn init(recorder: *Recorder, kind: Kind) Sink {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .recorder = recorder, .kind = kind };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Sink = @fieldParentPtr("writer", w);
        var consumed: usize = 0;
        for (data, 0..) |piece, i| {
            const times = if (i == data.len - 1) splat else 1;
            for (0..times) |_| {
                try self.recorder.write(self.kind, piece);
                consumed += piece.len;
            }
        }
        return consumed;
    }
};

// ---- tests ----

const testing = std.testing;

test {
    // 他のファイルを読み込むファイルは、自分の宣言のテストを走らせる(`check-docs` の規則)。
    std.testing.refAllDecls(@This());
}

/// A recorder with its three sinks, for the tests.
const Rig = struct {
    h: History,
    rec: Recorder = undefined,
    values: Sink = undefined,
    output: Sink = undefined,
    stderr: Sink = undefined,

    fn start(self: *Rig, limits: Limits) void {
        self.h = .init(testing.allocator);
        self.rec = .init(testing.allocator, &self.h, limits);
        self.values = .init(&self.rec, .value);
        self.output = .init(&self.rec, .output);
        self.stderr = .init(&self.rec, .stderr);
    }

    fn deinit(self: *Rig) void {
        self.rec.deinit();
        self.h.deinit();
    }
};

test "the sinks write into the history in the order of the writes, and a run of one kind is one piece" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = 1000, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("input");
    try rig.output.writer.writeAll("a");
    try rig.output.writer.writeAll("b");
    try rig.values.writer.writeAll("1\n");
    try rig.stderr.writer.writeAll("e");
    try rig.output.writer.writeAll("c");
    try rig.rec.flush();
    const parts = rig.h.last().?.parts.items;
    try testing.expectEqual(@as(usize, 4), parts.len);
    try testing.expectEqualStrings("ab", parts[0].text);
    try testing.expectEqual(Kind.output, parts[0].kind);
    try testing.expectEqualStrings("1\n", parts[1].text);
    try testing.expectEqual(Kind.value, parts[1].kind);
    try testing.expectEqual(Kind.stderr, parts[2].kind);
    try testing.expectEqualStrings("c", parts[3].text);
}

test "a write past the output limit keeps what fits, fails, and names the output as the limit" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 4, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    try testing.expectError(error.WriteFailed, rig.output.writer.writeAll("abcdefgh"));
    try rig.rec.flush();
    try testing.expectEqual(@as(?Stream, .output), rig.rec.overflowed);
    try testing.expectEqualStrings("abcd", rig.h.last().?.parts.items[0].text);
}

test "the output limit is shared by the values and the console output, and the standard error has its own" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = 2 * piece_cost + 4, .stderr = piece_cost + 100 });
    defer rig.deinit();
    try rig.h.begin("");
    try rig.output.writer.writeAll("ab");
    try rig.values.writer.writeAll("cd");
    // 出力の枠は使い切った。標準エラーは、別の枠なので、書ける。
    try rig.stderr.writer.writeAll("err");
    try testing.expectError(error.WriteFailed, rig.output.writer.writeAll("x"));
    try testing.expectEqual(@as(?Stream, .output), rig.rec.overflowed);
    rig.rec.reset();
    try testing.expectEqual(@as(?Stream, null), rig.rec.overflowed);
}

test "the standard error limit names the standard error" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = 1000, .stderr = piece_cost + 3 });
    defer rig.deinit();
    try rig.h.begin("");
    try testing.expectError(error.WriteFailed, rig.stderr.writer.writeAll("abcd"));
    try testing.expectEqual(@as(?Stream, .stderr), rig.rec.overflowed);
}

test "a change of kind costs a piece, so alternating one-byte writes reach the limit" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = 4 * piece_cost, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    var i: usize = 0;
    var failed = false;
    while (i < 100) : (i += 1) {
        const sink = if (i % 2 == 0) &rig.output else &rig.values;
        sink.writer.writeAll("x") catch {
            failed = true;
            break;
        };
    }
    try testing.expect(failed);
    // 1断片は 64 + 1 バイトを数える。3つで 195、4つ目は 260 になり、上限の 256 を超える。
    try testing.expectEqual(@as(usize, 3), i);
}

test "a flush in the middle of a run of one kind does not start a new piece: the run costs one piece and stays one part" {
    // 評価の途中の描き直し(12a)は、区切りごとに flush する。flush で断片の費用を数え直すと、同じ出力が、
    // 描き直しの回数によって上限に当たったり当たらなかったりする。
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 6, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    try rig.output.writer.writeAll("abc");
    try rig.rec.flush();
    try rig.output.writer.writeAll("def");
    try rig.rec.flush();
    try testing.expectEqual(@as(?Stream, null), rig.rec.overflowed);
    const parts = rig.h.last().?.parts.items;
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqualStrings("abcdef", parts[0].text);
    // 種別が変われば、flush のあとでも、新しい断片である。
    try testing.expectError(error.WriteFailed, rig.values.writer.writeAll("1"));
}

test "breakPiece moves what is pending, and the next write of the same kind starts a new piece after the caller's part" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 6, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    try rig.output.writer.writeAll("abc");
    try rig.rec.breakPiece();
    // 呼び出し側が、自分の断片を足す(12b の読んだ行)。
    try rig.h.add(.typed, "x\n");
    // 続く出力は、新しい断片なので、費用を数え直し、上限(断片1つ分と 6 バイト)を超える。
    try testing.expectError(error.WriteFailed, rig.output.writer.writeAll("d"));
    try rig.rec.flush();
    const parts = rig.h.last().?.parts.items;
    try testing.expectEqualStrings("abc", parts[0].text);
    try testing.expectEqual(Kind.typed, parts[1].kind);
}

test "after reset, a write of the same kind as the last one starts a new piece and costs it again" {
    // 次の評価は、履歴の新しい組に書くので、前の評価の続きの断片ではない。
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 6, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    try rig.output.writer.writeAll("abc");
    try rig.rec.flush();
    rig.rec.reset();
    try rig.h.begin("");
    // 断片の費用を数え直すので、7 バイトは収まらない(数え直さなければ、収まる)。
    try testing.expectError(error.WriteFailed, rig.output.writer.writeAll("defghij"));
    try testing.expectEqual(@as(?Stream, .output), rig.rec.overflowed);
}

test "reset clears the use of the standard error and of the output, so the next evaluation has the whole limit again" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 6, .stderr = piece_cost + 6 });
    defer rig.deinit();
    try rig.h.begin("");
    // 枠の大部分を、それぞれに使う。
    try rig.stderr.writer.writeAll("123456");
    try rig.output.writer.writeAll("abcdef");
    try rig.rec.flush();
    rig.rec.reset();
    // reset のあとは、同じ量を、もう一度書ける。
    try rig.stderr.writer.writeAll("123456");
    try rig.output.writer.writeAll("abcdef");
    try testing.expectEqual(@as(?Stream, null), rig.rec.overflowed);
}

test "reset starts a new count, and what was pending is not lost" {
    var rig: Rig = .{ .h = undefined };
    rig.start(.{ .output = piece_cost + 3, .stderr = 1000 });
    defer rig.deinit();
    try rig.h.begin("");
    try rig.output.writer.writeAll("abc");
    try rig.rec.flush();
    rig.rec.reset();
    try rig.output.writer.writeAll("def");
    try rig.rec.flush();
    try testing.expectEqualStrings("abcdef", rig.h.last().?.parts.items[0].text);
}
