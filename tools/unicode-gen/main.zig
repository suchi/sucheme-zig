//! Generates src/unicode/tables.zig and src/unicode/width_tables.zig from the Unicode Character
//! Database files in tools/unicode-gen/ucd/.
//!
//! 既定の動作は比較である。入力から生成した結果を、コミット済みの2つの表(src/unicode/tables.zig と
//! src/unicode/width_tables.zig)と照らし合わせ、差があれば非ゼロで終了する。`zig build check-unicode` がこれを走らせる。
//! 書き込みは `--write` で行う(`zig build generate-unicode` が渡す)。
//! 比較を既定にするのは、tools/extract-r7rs-required と同じ理由である。引数を1つ落とした
//! 呼び出しが、検査から書き換えに変わってはならない。
//!
//! 入力のファイルは、ucd/SHA256SUMS に記録したハッシュと照合してから読む。ハッシュを
//! 照合しないと、入力を書き換えて生成物も合わせて書き換えた変更が、比較を通ってしまう。
//! ビルド時にネットワークへは出ない(docs/design/numerics-and-unicode.md)。
//!
//! 判断(引数の読み方、ハッシュの照合、比較、書き込む内容)は入出力を持たない関数
//! (`parseArgs`、`execute`)に置き、`main` はファイルを読み書きして結果を表示するだけにする。
//! 判断を単体テストで固定するためである。固定しないと、比較の既定を書き込みに変えても、比較を
//! 先頭の半分だけにしても、ハッシュの不一致を無視しても、`check-unicode` は緑のまま通る。

const std = @import("std");
const ucd = @import("ucd.zig");
const emit = @import("emit.zig");

const ucd_dir = "tools/unicode-gen/ucd";
const sums_name = "SHA256SUMS";
const out_path = "src/unicode/tables.zig";
/// 幅の表は WASM に載らないので、別のファイルに置く。
const width_out_path = "src/unicode/width_tables.zig";

/// The input files, in the order SHA256SUMS lists them.
const input_names = [_][]const u8{
    "UnicodeData.txt",
    "DerivedCoreProperties.txt",
    "PropList.txt",
    "SpecialCasing.txt",
    "CaseFolding.txt",
    "EastAsianWidth.txt",
};

pub const Verdict = enum { ok, missing, mismatch };

/// Looks `name` up in a `sha256sum` listing ("<hex>  <name>" per line) and checks `data` against it.
pub fn verifySum(sums: []const u8, name: []const u8, data: []const u8) Verdict {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);

    var found = false;
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        // "<64 桁の16進>  <名前>"。区切りは空白2つ(sha256sum のテキストモード)。
        if (line.len < actual.len + 3) continue;
        if (!std.mem.eql(u8, line[actual.len .. actual.len + 2], "  ")) continue;
        if (!std.mem.eql(u8, line[actual.len + 2 ..], name)) continue;
        found = true;
        if (std.mem.eql(u8, line[0..actual.len], &actual)) return .ok;
    }
    return if (found) .mismatch else .missing;
}

pub const Mode = enum { check, write };

pub const Args = union(enum) {
    mode: Mode,
    /// The first argument that is neither `--check` nor `--write`.
    unknown: []const u8,
};

/// Reads the arguments after the program name. Without `--write` the mode is a comparison.
pub fn parseArgs(args: []const []const u8) Args {
    var mode: Mode = .check;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) continue;
        if (std.mem.eql(u8, arg, "--write")) {
            mode = .write;
            continue;
        }
        return .{ .unknown = arg };
    }
    return .{ .mode = mode };
}

/// The contents of the input files, in the order of `input_names`.
pub const Texts = [input_names.len][]const u8;

pub const Result = union(enum) {
    /// A comparison found the table equal to what the input generates. The payload is the Unicode version.
    matches: []const u8,
    /// A write was asked for. `source` is what `out_path` must contain, `width_source` what `width_out_path` must.
    generated: struct { version: []const u8, source: []const u8, width_source: []const u8 },
    /// SHA256SUMS does not list the file. The payload is the file name.
    sum_missing: []const u8,
    /// The file differs from its hash in SHA256SUMS. The payload is the file name.
    sum_mismatch: []const u8,
    /// The files do not read as the Unicode data.
    unreadable: ucd.Error,
    /// A comparison found no table. The payload is the path of the table.
    table_missing: []const u8,
    /// A comparison found a table that is not what the input generates. The payload is the path of the table.
    table_differs: []const u8,

    /// Whether the program exits with status 0.
    pub fn succeeded(self: Result) bool {
        return switch (self) {
            .matches, .generated => true,
            else => false,
        };
    }
};

/// The tables already in the repository. A table that cannot be read is null.
pub const Existing = struct {
    tables: ?[]const u8 = null,
    width_tables: ?[]const u8 = null,
};

/// Decides what a run does with the input files and the tables already in the repository.
///
/// 入力はハッシュを照合してから読む。比較では、2つの表の全体が、それぞれ生成結果と一致することを
/// 求める。書き込みでは、`existing` を見ない。
pub fn execute(
    gpa: std.mem.Allocator,
    mode: Mode,
    sums: []const u8,
    texts: Texts,
    existing: Existing,
) !Result {
    for (input_names, texts) |name, text| {
        switch (verifySum(sums, name, text)) {
            .ok => {},
            .missing => return .{ .sum_missing = name },
            .mismatch => return .{ .sum_mismatch = name },
        }
    }
    const data = ucd.parseAll(gpa, .{
        .unicode_data = texts[0],
        .derived_core_properties = texts[1],
        .prop_list = texts[2],
        .special_casing = texts[3],
        .case_folding = texts[4],
        .east_asian_width = texts[5],
    }) catch |err| return .{ .unreadable = err };
    const generated = try emit.render(gpa, data);
    const width_generated = try emit.renderWidth(gpa, data);

    switch (mode) {
        .check => {
            const have = existing.tables orelse return .{ .table_missing = out_path };
            if (!std.mem.eql(u8, have, generated)) return .{ .table_differs = out_path };
            const have_width = existing.width_tables orelse return .{ .table_missing = width_out_path };
            if (!std.mem.eql(u8, have_width, width_generated)) return .{ .table_differs = width_out_path };
            return .{ .matches = data.version };
        },
        .write => return .{ .generated = .{
            .version = data.version,
            .source = generated,
            .width_source = width_generated,
        } },
    }
}

fn writeFile(io: std.Io, cwd: std.Io.Dir, path: []const u8, data: []const u8) !void {
    var file = try cwd.createFile(io, path, .{});
    defer file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = file.writer(io, &wbuf);
    try fw.interface.writeAll(data);
    try fw.interface.flush();
}

/// The exit status is the return value of `main`, so that no call to `exit` hides in the flow
/// that `run` carries out.
pub fn main(init: std.process.Init) !u8 {
    const gpa = init.arena.allocator();
    const io = init.io;

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.initStreaming(.stdout(), io, &buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const argv = try init.minimal.args.toSlice(gpa);
    return run(gpa, io, std.Io.Dir.cwd(), argv[1..], out);
}

/// Carries out one invocation with `cwd` as the repository root and returns the exit status.
///
/// 0 は成功、1 は検査の失敗や読めない入力、2 は未知の引数である。メッセージは `out` に書く。
/// 失敗を終了コードで返すので、単体テストが一時ディレクトリの上で流れ全体を通して固定する。
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    args: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const mode = switch (parseArgs(args)) {
        .mode => |m| m,
        .unknown => |arg| {
            try out.print("unknown argument {s}\n", .{arg});
            try out.print("usage: unicode-gen [--check | --write]\n", .{});
            return 2;
        },
    };

    var dir = cwd.openDir(io, ucd_dir, .{}) catch |err| {
        try out.print("cannot open {s}: {t}\n", .{ ucd_dir, err });
        try out.print("run this from the repository root\n", .{});
        return 1;
    };
    defer dir.close(io);

    const sums = dir.readFileAlloc(io, sums_name, gpa, .unlimited) catch |err| {
        try out.print("cannot read {s}/{s}: {t}\n", .{ ucd_dir, sums_name, err });
        return 1;
    };

    var texts: Texts = undefined;
    for (input_names, 0..) |name, i| {
        texts[i] = dir.readFileAlloc(io, name, gpa, .unlimited) catch |err| {
            try out.print("cannot read {s}/{s}: {t}\n", .{ ucd_dir, name, err });
            return 1;
        };
    }

    // 書き込みでは、いまの表を読まない。読めなかった理由は、比較の失敗を表示するときに使う。
    var read_error: ?anyerror = null;
    var existing: Existing = .{};
    if (mode == .check) {
        existing.tables = cwd.readFileAlloc(io, out_path, gpa, .unlimited) catch |err| blk: {
            if (read_error == null) read_error = err;
            break :blk null;
        };
        existing.width_tables = cwd.readFileAlloc(io, width_out_path, gpa, .unlimited) catch |err| blk: {
            if (read_error == null) read_error = err;
            break :blk null;
        };
    }

    const result = try execute(gpa, mode, sums, texts, existing);
    switch (result) {
        .sum_missing => |name| try out.print("{s}/{s} does not list {s}\n", .{ ucd_dir, sums_name, name }),
        .sum_mismatch => |name| try out.print("{s}/{s} differs from the hash in {s}\n", .{ ucd_dir, name, sums_name }),
        .unreadable => |err| try out.print("cannot read the Unicode data: {t}\n", .{err}),
        .table_missing => |path| {
            if (read_error) |err| {
                try out.print("cannot read {s}: {t}\n", .{ path, err });
            } else {
                try out.print("cannot read {s}\n", .{path});
            }
            try out.print("run `zig build generate-unicode` and commit the result\n", .{});
        },
        .table_differs => |path| {
            try out.print("{s} is not what {s} generates\n", .{ path, ucd_dir });
            try out.print("run `zig build generate-unicode` and commit the result\n", .{});
        },
        .matches => |version| {
            try out.print("{s} matches Unicode {s}\n", .{ out_path, version });
            try out.print("{s} matches Unicode {s}\n", .{ width_out_path, version });
        },
        .generated => |g| {
            try cwd.createDirPath(io, "src/unicode");
            try writeFile(io, cwd, out_path, g.source);
            try writeFile(io, cwd, width_out_path, g.width_source);
            try out.print("wrote {s} from Unicode {s}\n", .{ out_path, g.version });
            try out.print("wrote {s} from Unicode {s}\n", .{ width_out_path, g.version });
        },
    }
    return if (result.succeeded()) 0 else 1;
}

test "verifySum accepts the matching line only" {
    const data = "abc";
    // sha256("abc")
    const hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    const sums = "# comment\n" ++ hex ++ "  A.txt\n" ++ hex ++ "  B.txt\n";
    try std.testing.expectEqual(Verdict.ok, verifySum(sums, "A.txt", data));
    try std.testing.expectEqual(Verdict.mismatch, verifySum(sums, "A.txt", "abd"));
    try std.testing.expectEqual(Verdict.missing, verifySum(sums, "C.txt", data));
    // 名前の前方一致や、区切りの空白が1つの行は受け付けない。
    try std.testing.expectEqual(Verdict.missing, verifySum(sums, "A", data));
    try std.testing.expectEqual(Verdict.missing, verifySum(hex ++ " A.txt\n", "A.txt", data));
}

test "parseArgs: without --write the mode is a comparison" {
    try std.testing.expectEqual(Mode.check, parseArgs(&.{}).mode);
    try std.testing.expectEqual(Mode.check, parseArgs(&.{"--check"}).mode);
    try std.testing.expectEqual(Mode.write, parseArgs(&.{"--write"}).mode);
    // --check は書き込みを取り消さない。
    try std.testing.expectEqual(Mode.write, parseArgs(&.{ "--write", "--check" }).mode);
    try std.testing.expectEqualStrings("--wite", parseArgs(&.{"--wite"}).unknown);
    try std.testing.expectEqualStrings("x", parseArgs(&.{ "--check", "x", "--write" }).unknown);
}

const real_data = @import("real_data.zig");

fn realTexts() Texts {
    const in = real_data.inputs;
    return .{ in.unicode_data, in.derived_core_properties, in.prop_list, in.special_casing, in.case_folding, in.east_asian_width };
}

/// The table the vendored input generates.
fn generatedTable(arena: std.mem.Allocator) ![]const u8 {
    const r = try execute(arena, .write, real_data.sums, realTexts(), .{});
    try std.testing.expect(r == .generated);
    return r.generated.source;
}

/// The width table the vendored input generates.
fn generatedWidthTable(arena: std.mem.Allocator) ![]const u8 {
    const r = try execute(arena, .write, real_data.sums, realTexts(), .{});
    try std.testing.expect(r == .generated);
    return r.generated.width_source;
}

/// Both tables, as the repository holds them when they are in step with the input.
fn generatedExisting(arena: std.mem.Allocator) !Existing {
    return .{ .tables = try generatedTable(arena), .width_tables = try generatedWidthTable(arena) };
}

test "execute: a comparison accepts the table the input generates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);

    const r = try execute(arena, .check, real_data.sums, realTexts(), have);
    try std.testing.expect(r == .matches);
    try std.testing.expectEqualStrings("18.0.0", r.matches);
    try std.testing.expect(r.succeeded());
}

test "execute: a comparison rejects a table that differs anywhere" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);
    const names = [_][]const u8{ out_path, width_out_path };
    const tables = [_][]const u8{ have.tables.?, have.width_tables.? };
    try std.testing.expect(tables[0].len > 1000);
    try std.testing.expect(tables[1].len > 1000);

    // どちらの表も、他方が正しくても、1つ違えば不一致になる。違った表の名前が payload に入る。
    for (tables, names, 0..) |table, name, which| {
        const other = Existing{ .tables = have.tables, .width_tables = have.width_tables };
        // 先頭、前半の最後、後半の最初、最後の1バイトを書き換える。比較が一部だけを見ても通らない。
        const positions = [_]usize{ 0, table.len / 2 - 1, table.len / 2, table.len - 1 };
        for (positions) |at| {
            const copy = try arena.dupe(u8, table);
            copy[at] ^= 1;
            var e = other;
            if (which == 0) e.tables = copy else e.width_tables = copy;
            const r = try execute(arena, .check, real_data.sums, realTexts(), e);
            errdefer std.debug.print("{s} byte {d}\n", .{ name, at });
            try std.testing.expect(r == .table_differs);
            try std.testing.expectEqualStrings(name, r.table_differs);
            try std.testing.expect(!r.succeeded());
        }
        // 短くなった表と、長くなった表と、空の表。
        const variants = [_][]const u8{
            table[0 .. table.len - 1],
            try std.mem.concat(arena, u8, &.{ table, "\n" }),
            "",
        };
        for (variants) |v| {
            var e = other;
            if (which == 0) e.tables = v else e.width_tables = v;
            const r = try execute(arena, .check, real_data.sums, realTexts(), e);
            try std.testing.expect(r == .table_differs);
            try std.testing.expectEqualStrings(name, r.table_differs);
        }
    }
}

test "execute: a comparison finds no table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(arena, .check, real_data.sums, realTexts(), .{});
    try std.testing.expect(r == .table_missing);
    try std.testing.expectEqualStrings(out_path, r.table_missing);
    try std.testing.expect(!r.succeeded());

    // 幅の表だけが無い。
    const only_tables = Existing{ .tables = try generatedTable(arena) };
    const w = try execute(arena, .check, real_data.sums, realTexts(), only_tables);
    try std.testing.expect(w == .table_missing);
    try std.testing.expectEqualStrings(width_out_path, w.table_missing);
    // 属性の表だけが無い。
    const only_width = Existing{ .width_tables = try generatedWidthTable(arena) };
    const t = try execute(arena, .check, real_data.sums, realTexts(), only_width);
    try std.testing.expect(t == .table_missing);
    try std.testing.expectEqualStrings(out_path, t.table_missing);
}

test "execute: a write returns the source whatever the table holds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try generatedTable(arena);
    const width_table = try generatedWidthTable(arena);

    const r = try execute(arena, .write, real_data.sums, realTexts(), .{ .tables = "not the table", .width_tables = "nor this" });
    try std.testing.expect(r.succeeded());
    try std.testing.expect(r == .generated);
    try std.testing.expectEqualStrings(table, r.generated.source);
    try std.testing.expectEqualStrings(width_table, r.generated.width_source);
    try std.testing.expectEqualStrings("18.0.0", r.generated.version);
}

test "execute: an input that differs from its hash stops both modes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);

    for (input_names, 0..) |name, i| {
        var texts = realTexts();
        // 末尾の1バイトだけを変える。ハッシュは全体を覆うので、構文を壊さない変更でも止まる。
        const copy = try arena.dupe(u8, texts[i]);
        copy[copy.len - 1] ^= 1;
        texts[i] = copy;
        errdefer std.debug.print("{s}\n", .{name});
        for ([_]Mode{ .check, .write }) |mode| {
            const r = try execute(arena, mode, real_data.sums, texts, have);
            try std.testing.expect(r == .sum_mismatch);
            try std.testing.expectEqualStrings(name, r.sum_mismatch);
            try std.testing.expect(!r.succeeded());
        }
    }
}

test "execute: a hash that does not match the input stops, and so does a missing line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);

    // 記録の側を変える。先頭の1桁を書き換えた行は、入力と合わなくなる。
    const bad = try arena.dupe(u8, real_data.sums);
    bad[0] = if (bad[0] == '0') '1' else '0';
    const r = try execute(arena, .check, bad, realTexts(), have);
    try std.testing.expect(r == .sum_mismatch);
    try std.testing.expectEqualStrings(input_names[0], r.sum_mismatch);

    // 一覧に載っていないファイル。先頭の行を落とす。
    const rest = real_data.sums[std.mem.indexOfScalar(u8, real_data.sums, '\n').? + 1 ..];
    const m = try execute(arena, .write, rest, realTexts(), .{});
    try std.testing.expect(m == .sum_missing);
    try std.testing.expectEqualStrings(input_names[0], m.sum_missing);
    try std.testing.expect(!m.succeeded());
}

test "execute: an input that is not the Unicode data is reported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // ハッシュを合わせた偽の入力。版の行が無いので、読み取りが止まる。
    var texts = realTexts();
    texts[1] = "not a UCD file\n";
    var sums: std.ArrayList(u8) = .empty;
    for (input_names, texts) |name, text| {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        try sums.print(arena, "{x}  {s}\n", .{ &digest, name });
    }
    const r = try execute(arena, .check, sums.items, texts, .{ .tables = "x", .width_tables = "x" });
    try std.testing.expect(r == .unreadable);
    try std.testing.expect(!r.succeeded());
}

/// Lays out a repository root in `tmp`: the vendored inputs and, if given, the tables.
fn layOut(tmp: *std.testing.TmpDir, texts: Texts, existing: Existing) !void {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ucd_dir);
    var dir = try tmp.dir.openDir(io, ucd_dir, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = sums_name, .data = real_data.sums });
    for (input_names, texts) |name, text| try dir.writeFile(io, .{ .sub_path = name, .data = text });
    if (existing.tables != null or existing.width_tables != null) try tmp.dir.createDirPath(io, "src/unicode");
    if (existing.tables) |t| try tmp.dir.writeFile(io, .{ .sub_path = out_path, .data = t });
    if (existing.width_tables) |t| try tmp.dir.writeFile(io, .{ .sub_path = width_out_path, .data = t });
}

/// Runs the whole flow in `tmp`, and expects `status` and a fragment of the message.
fn expectRun(
    arena: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    args: []const []const u8,
    status: u8,
    message: []const u8,
) !void {
    var output: std.Io.Writer.Allocating = .init(arena);
    const got = try run(arena, std.testing.io, tmp.dir, args, &output.writer);
    errdefer std.debug.print("output: {s}\n", .{output.written()});
    try std.testing.expectEqual(status, got);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), message) != null);
}

test "run: a comparison exits 0 for the table the input generates and 1 for any other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, realTexts(), have);
    // 引数なしと --check は、どちらも比較である。
    try expectRun(arena, &tmp, &.{}, 0, "matches Unicode 18.0.0");
    try expectRun(arena, &tmp, &.{"--check"}, 0, "matches Unicode 18.0.0");
    // 成功の表示は、2つの生成物のどちらについても出る。
    try expectRun(arena, &tmp, &.{}, 0, "src/unicode/tables.zig matches Unicode 18.0.0");
    try expectRun(arena, &tmp, &.{}, 0, "src/unicode/width_tables.zig matches Unicode 18.0.0");

    // 末尾の1バイトを変えた表。比較の失敗は終了コード 1 になる。違った表の名前が出る。
    const broken = try arena.dupe(u8, have.tables.?);
    broken[broken.len - 1] ^= 1;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = out_path, .data = broken });
    try expectRun(arena, &tmp, &.{}, 1, "src/unicode/tables.zig is not what");
    try expectRun(arena, &tmp, &.{"--check"}, 1, "generate-unicode");

    // 幅の表だけが違う。属性の表が正しくても、比較は通らない。
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = out_path, .data = have.tables.? });
    const broken_width = try arena.dupe(u8, have.width_tables.?);
    broken_width[broken_width.len - 1] ^= 1;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = width_out_path, .data = broken_width });
    try expectRun(arena, &tmp, &.{}, 1, "src/unicode/width_tables.zig is not what");
}

test "run: a comparison exits 1 when there is no table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, realTexts(), .{});
    try expectRun(arena, &tmp, &.{}, 1, "cannot read src/unicode/tables.zig");

    // 属性の表はあり、幅の表だけが無い。
    const have = try generatedExisting(arena);
    try tmp.dir.createDirPath(std.testing.io, "src/unicode");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = out_path, .data = have.tables.? });
    try expectRun(arena, &tmp, &.{}, 1, "cannot read src/unicode/width_tables.zig");
}

test "run: --write writes the table, replaces a broken one, and the next comparison agrees" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, realTexts(), .{});
    try expectRun(arena, &tmp, &.{"--write"}, 0, "wrote src/unicode/tables.zig from Unicode 18.0.0");
    try expectRun(arena, &tmp, &.{"--write"}, 0, "wrote src/unicode/width_tables.zig from Unicode 18.0.0");
    const written = try tmp.dir.readFileAlloc(io, out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.tables.?, written);
    const written_width = try tmp.dir.readFileAlloc(io, width_out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.width_tables.?, written_width);
    try expectRun(arena, &tmp, &.{}, 0, "matches");

    try tmp.dir.writeFile(io, .{ .sub_path = out_path, .data = "not the table" });
    try tmp.dir.writeFile(io, .{ .sub_path = width_out_path, .data = "not the table" });
    try expectRun(arena, &tmp, &.{"--write"}, 0, "wrote");
    const again = try tmp.dir.readFileAlloc(io, out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.tables.?, again);
    const again_width = try tmp.dir.readFileAlloc(io, width_out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.width_tables.?, again_width);
}

test "run: an input that differs from its hash exits 1 and leaves the table alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var texts = realTexts();
    const copy = try arena.dupe(u8, texts[2]);
    copy[copy.len - 1] ^= 1;
    texts[2] = copy;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, texts, .{ .tables = "old table", .width_tables = "old width table" });
    try expectRun(arena, &tmp, &.{}, 1, "PropList.txt differs from the hash");
    try expectRun(arena, &tmp, &.{"--write"}, 1, "PropList.txt differs from the hash");
    // 書き込みも止まるので、表はそのままである。
    const kept = try tmp.dir.readFileAlloc(io, out_path, arena, .unlimited);
    try std.testing.expectEqualStrings("old table", kept);
    const kept_width = try tmp.dir.readFileAlloc(io, width_out_path, arena, .unlimited);
    try std.testing.expectEqualStrings("old width table", kept_width);
}

test "run: a missing input directory and an unknown argument exit with their own status" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectRun(arena, &tmp, &.{}, 1, "run this from the repository root");
    try expectRun(arena, &tmp, &.{"--wite"}, 2, "unknown argument --wite");
    try expectRun(arena, &tmp, &.{ "--check", "--wite" }, 2, "usage: unicode-gen");
}

test "run: a missing SHA256SUMS or a missing input file exits 1 and names the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const texts = realTexts();

    // 入力のディレクトリはあるが、ハッシュの一覧が無い。
    var bare = std.testing.tmpDir(.{});
    defer bare.cleanup();
    try bare.dir.createDirPath(io, ucd_dir);
    try expectRun(arena, &bare, &.{}, 1, "cannot read tools/unicode-gen/ucd/SHA256SUMS");

    // 入力が1つ無い。どれが無くても、そのファイルの名前で止まる。
    for (input_names, 0..) |name, missing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, ucd_dir);
        var dir = try tmp.dir.openDir(io, ucd_dir, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = sums_name, .data = real_data.sums });
        for (input_names, texts, 0..) |present, text, i| {
            if (i != missing) try dir.writeFile(io, .{ .sub_path = present, .data = text });
        }
        const message = try std.fmt.allocPrint(arena, "cannot read {s}/{s}", .{ ucd_dir, name });
        try expectRun(arena, &tmp, &.{}, 1, message);
    }
}

test "run: a SHA256SUMS that lacks a line for an input exits 1 and names the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 先頭ではない行(PropList.txt)を落とす。
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, real_data.sums, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "PropList.txt") != null) continue;
        try kept.print(arena, "{s}\n", .{line});
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, realTexts(), .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ucd_dir ++ "/" ++ sums_name, .data = kept.items });
    try expectRun(arena, &tmp, &.{}, 1, "does not list PropList.txt");
    try expectRun(arena, &tmp, &.{"--write"}, 1, "does not list PropList.txt");
}

test "run: --write leaves nothing of an older table that was longer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = try generatedExisting(arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try layOut(&tmp, realTexts(), .{
        .tables = try std.mem.concat(arena, u8, &.{ have.tables.?, "tail" }),
        .width_tables = try std.mem.concat(arena, u8, &.{ have.width_tables.?, "tail" }),
    });
    try expectRun(arena, &tmp, &.{"--write"}, 0, "wrote");
    const written = try tmp.dir.readFileAlloc(std.testing.io, out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.tables.?, written);
    const written_width = try tmp.dir.readFileAlloc(std.testing.io, width_out_path, arena, .unlimited);
    try std.testing.expectEqualStrings(have.width_tables.?, written_width);
}

test {
    std.testing.refAllDecls(@This());
    _ = ucd;
    _ = emit;
    _ = real_data;
    _ = @import("full_range.zig");
}
