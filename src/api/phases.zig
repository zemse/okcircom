//! Opt-in phase timing for the `okcircom` command: with `OKCIRCOM_PHASES=path` its spans and counters are kept
//! in a fixed table, from any thread, and appended to `path` as JSON lines when it exits. Off, every probe is a
//! branch on `enabled` and nothing else.
const std = @import("std");

/// Set by `start` before the command runs, never after.
pub var enabled: bool = false;
/// Statements and expressions constraint generation ran, counted only when `enabled`; it runs on one thread.
pub var statements: u64 = 0;
pub var expressions: u64 = 0;

const capacity = 4096;
const Entry = struct { name: []const u8, start: u64, end: u64, thread: u64, counter: bool };

var entries: [capacity]Entry = undefined;
var used: std.atomic.Value(usize) = .init(0);
var io: std.Io = undefined;
var path: []const u8 = "";
var origin: u64 = 0;
var run: i96 = 0;

/// Turns timing on, appending to `to` at `finish`; its zero is now.
pub fn start(with: std.Io, to: []const u8) void {
    io = with;
    path = to;
    run = std.Io.Timestamp.now(with, .real).toNanoseconds();
    origin = clock();
    enabled = true;
}

fn clock() u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

/// Nanoseconds since `start`, or 0 when off: the start of a span `end` closes.
pub inline fn begin() u64 {
    return if (enabled) clock() - origin else 0;
}

/// Records the span `name` from `since` to now.
pub inline fn end(comptime name: []const u8, since: u64) void {
    if (enabled) put(.{ .name = name, .start = since, .end = clock() - origin, .thread = std.Thread.getCurrentId(), .counter = false });
}

/// Records `value` as the counter `name`.
pub inline fn count(comptime name: []const u8, value: u64) void {
    if (enabled) put(.{ .name = name, .start = 0, .end = value, .thread = std.Thread.getCurrentId(), .counter = true });
}

fn put(entry: Entry) void {
    const index = used.fetchAdd(1, .monotonic);
    if (index < capacity) entries[index] = entry;
}

/// Appends what was recorded to the file `start` named, once every thread finished; a failure is dropped, so the
/// command's output and status stay as without timing.
pub fn finish(gpa: std.mem.Allocator) void {
    if (!enabled) return;
    const total = clock() - origin;
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    write(&text.writer, total) catch return;
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive }) catch return;
    defer file.close(io);
    const length = file.length(io) catch return;
    file.writePositionalAll(io, text.written(), length) catch return;
}

fn write(out: *std.Io.Writer, total: u64) std.Io.Writer.Error!void {
    for (entries[0..@min(used.load(.monotonic), capacity)]) |entry| {
        if (entry.counter) {
            try out.print("{{\"run\":{d},\"counter\":\"{s}\",\"value\":{d}}}\n", .{ run, entry.name, entry.end });
        } else {
            try out.print("{{\"run\":{d},\"phase\":\"{s}\",\"start_ns\":{d},\"ns\":{d},\"thread\":{d}}}\n", .{ run, entry.name, entry.start, entry.end - entry.start, entry.thread });
        }
    }
    const extra = [_]struct { []const u8, u64 }{ .{ "elaborate.statements", statements }, .{ "elaborate.expressions", expressions }, .{ "dropped", used.load(.monotonic) -| capacity } };
    for (extra) |counter| try out.print("{{\"run\":{d},\"counter\":\"{s}\",\"value\":{d}}}\n", .{ run, counter[0], counter[1] });
    try out.print("{{\"run\":{d},\"phase\":\"total\",\"start_ns\":0,\"ns\":{d},\"thread\":{d}}}\n", .{ run, total, std.Thread.getCurrentId() });
}

test "probes record nothing while off" {
    const before = used.load(.monotonic);
    end("probe", begin());
    count("probe", 1);
    try std.testing.expectEqual(@as(u64, 0), begin());
    try std.testing.expectEqual(before, used.load(.monotonic));
}
