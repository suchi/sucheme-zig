//! The TUI: a full-screen presentation of the REPL (docs/plans/0032-phase10-tui-and-presentation-layers.md).
//!
//! TUI の部品をまとめるテストの根である。表示の層は、評価を `sucheme.Session` だけを通して行う
//! (ADR-0059)。`sucheme` モジュールの外に置くのは、WASM に端末の制御を入れないためである。
//! `src/main.zig` が取り込む。新しい部品のファイルは、ここに `pub const` で足す。

const std = @import("std");

pub const history = @import("history.zig");
pub const recorder = @import("recorder.zig");
pub const screen = @import("screen.zig");
pub const names = @import("names.zig");
pub const caret = @import("caret.zig");
pub const app = @import("app.zig");
pub const editor = @import("editor.zig");
pub const editor_view = @import("editor_view.zig");
pub const editor_file = @import("editor_file.zig");
pub const file_pane = @import("file_pane.zig");
pub const form = @import("form.zig");
pub const indent = @import("indent.zig");

test {
    std.testing.refAllDecls(@This());
}
