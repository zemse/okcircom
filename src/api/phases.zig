//! Opt-in phase timing for the `okcircom` command: with `OKCIRCOM_PHASES=path` its spans and counters are kept
//! in a fixed table, from any thread, and appended to `path` as JSON lines when it exits. Off, every probe is a
//! branch on `enabled` and nothing else. A span also records the memory in use when it ends.
const std = @import("std");
const builtin = @import("builtin");

/// Set by `start` before the command runs, never after.
pub var enabled: bool = false;
/// Statements and expressions constraint generation ran, counted only when `enabled`; it runs on one thread.
pub var statements: u64 = 0;
pub var expressions: u64 = 0;

const capacity = 4096;
const Entry = struct { name: []const u8, start: u64, end: u64, thread: u64, counter: bool, footprint: Footprint = .{} };
/// At a span's end, in bytes: the process's physical footprint and its peak so far, as `/usr/bin/time -l` reports
/// them, and what malloc has handed out, whose freed pages the footprint keeps; zero off macOS.
const Footprint = struct { now: u64 = 0, peak: u64 = 0, heap: u64 = 0 };
const MallocStatistics = extern struct { blocks_in_use: c_uint, size_in_use: usize, max_size_in_use: usize, size_allocated: usize };
extern "c" fn malloc_zone_statistics(zone: ?*anyopaque, stats: *MallocStatistics) void;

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
    if (enabled) put(.{ .name = name, .start = since, .end = clock() - origin, .thread = std.Thread.getCurrentId(), .counter = false, .footprint = footprint() });
}

/// Records `value` as the counter `name`.
pub inline fn count(comptime name: []const u8, value: u64) void {
    if (enabled) put(.{ .name = name, .start = 0, .end = value, .thread = std.Thread.getCurrentId(), .counter = true });
}

/// Where the next recorded entry goes, for `spans`.
pub fn mark() usize {
    return used.load(.monotonic);
}

/// The spans named `name` recorded since `from`, a `mark`.
pub fn spans(name: []const u8, from: usize) usize {
    var found: usize = 0;
    for (entries[@min(from, capacity)..@min(used.load(.monotonic), capacity)]) |entry| {
        if (!entry.counter and std.mem.eql(u8, entry.name, name)) found += 1;
    }
    return found;
}

fn footprint() Footprint {
    if (builtin.os.tag != .macos) return .{};
    var info: std.c.task_vm_info_data_t = undefined;
    var size = std.c.TASK.VM.INFO_COUNT;
    if (std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &size) != 0) return .{};
    var stats: MallocStatistics = undefined;
    malloc_zone_statistics(null, &stats);
    return .{ .now = info.phys_footprint, .peak = @intCast(@max(info.ledger_phys_footprint_peak, 0)), .heap = stats.size_in_use };
}

fn put(entry: Entry) void {
    const index = used.fetchAdd(1, .monotonic);
    if (index < capacity) entries[index] = entry;
}

/// Appends what was recorded to the file `start` named, once every thread finished; a failure is dropped, so the
/// command's output and status stay as without timing.
pub fn finish(gpa: std.mem.Allocator) void {
    if (!enabled) return;
    end("finish", begin());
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
            try out.print("{{\"run\":{d},\"phase\":\"{s}\",\"start_ns\":{d},\"ns\":{d},\"thread\":{d},\"footprint\":{d},\"peak\":{d},\"heap\":{d}}}\n", .{ run, entry.name, entry.start, entry.end - entry.start, entry.thread, entry.footprint.now, entry.footprint.peak, entry.footprint.heap });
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
