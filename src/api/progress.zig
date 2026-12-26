//! The live progress display of the `okcircom` command on a terminal: `std.Progress` nodes under `okcircom`, one
//! per stage, each stage's steps under it and the lanes writing outputs side by side, drawn on stderr by
//! `std.Progress`'s own thread. Off, every probe is a `none` node, which does nothing.
const std = @import("std");

const Node = std.Progress.Node;

/// Where stages start: `okcircom`'s root node while the command shows progress, else `none`. Set on the main
/// thread between stages, never while a stage runs.
pub var parent: Node = .none;
/// The stage the main thread runs, and its current step.
var stage: Node = .none;
var step_node: Node = .none;
/// Rows the current step's lanes finished.
var rows: std.atomic.Value(usize) = .init(0);

/// Starts the stage `name` under `parent`, with `total` items when known (0 when not).
pub fn begin(name: []const u8, total: usize) void {
    if (parent.index == .none) return;
    finish();
    stage = parent.start(name, total);
}

/// Ends the stage and its step.
pub fn finish() void {
    if (stage.index == .none) return;
    step_node.end();
    step_node = .none;
    stage.end();
    stage = .none;
}

/// One item of the stage done, from any thread.
pub fn completeOne() void {
    stage.completeOne();
}

/// Ends the stage's step and starts the step `name`, with `total` rows when known (0 when not).
pub fn step(name: []const u8, total: usize) void {
    if (stage.index == .none) return;
    step_node.end();
    rows.store(0, .monotonic);
    step_node = stage.start(name, total);
}

/// `step` for a step that does not count its rows as they go: `count` shows in its name.
pub fn stepOver(comptime name: []const u8, count: usize) void {
    if (stage.index == .none) return;
    step_node.end();
    rows.store(0, .monotonic);
    step_node = stage.startFmt(0, "{d} " ++ name, .{count});
}

/// `count` more rows of the step done, from any lane. Lanes finishing at once may show a smaller count until
/// the next one.
pub fn addRows(count: usize) void {
    if (step_node.index == .none) return;
    step_node.setCompletedItems(rows.fetchAdd(count, .monotonic) + count);
}

test "probes do nothing while off" {
    begin("parse", 3);
    step("classify", 10);
    stepOver("rows", 10);
    addRows(4);
    completeOne();
    finish();
    try std.testing.expect(stage.index == .none and step_node.index == .none);
    try std.testing.expectEqual(@as(usize, 0), rows.load(.monotonic));
}
