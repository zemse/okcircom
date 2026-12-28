//! The `okcircom` command's progress display (`api.progress`), drawn by `std.Progress` on stderr while stderr
//! is a terminal whose `TERM` is not `dumb` and `--no-progress` is not given, and the console streams that erase
//! it before each line they print. `std.Progress` only draws on stderr. It draws and erases while it holds
//! stderr's lock, so a stream that holds that lock while it writes never meets a drawn display.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api");

const Writer = std.Io.Writer;

/// The display's `okcircom` node, `none` while it is off.
pub var root: std.Progress.Node = .none;

/// Renames the root to show the process's memory, every `memory_period` while the display is on.
var memory_thread: ?std.Thread = null;
var memory_stop: std.atomic.Value(bool) = .init(false);
const memory_period = 250;
const memory_tick = 25;

/// Starts the display with `total` stages, which start under its root; the process's only call.
pub fn start(io: std.Io, total: usize) void {
    root = std.Progress.start(io, .{ .root_name = "okcircom", .estimated_total_items = total });
    api.progress.parent = root;
    if (root.index != .none) memory_thread = std.Thread.spawn(.{}, showMemory, .{io}) catch null;
}

/// Erases the display for good; nothing after this draws it again.
pub fn stop() void {
    if (memory_thread) |thread| {
        memory_stop.store(true, .release);
        thread.join();
        memory_thread = null;
    }
    api.progress.finish();
    api.progress.parent = .none;
    root.end();
    root = .none;
}

fn showMemory(io: std.Io) void {
    var name: [std.Progress.Node.max_name_len]u8 = undefined;
    var waited: u32 = memory_period;
    while (!memory_stop.load(.acquire)) : (waited += memory_tick) {
        if (waited >= memory_period) {
            waited = 0;
            if (memory(io)) |m| {
                const gib = 1024.0 * 1024.0 * 1024.0;
                const now: f64 = @as(f64, @floatFromInt(m.now)) / gib;
                const peak: f64 = @as(f64, @floatFromInt(m.peak)) / gib;
                root.setName(std.fmt.bufPrint(&name, "okcircom  RAM {d:.1} GiB, peak {d:.1} GiB", .{ now, peak }) catch "okcircom");
            }
        }
        io.sleep(.fromMilliseconds(memory_tick), .awake) catch return;
    }
}

/// The process's memory in bytes now and its peak so far: on macOS the physical footprint `/usr/bin/time -l`
/// reports, on Linux the resident set (`VmRSS`, `VmHWM`); null elsewhere or when it cannot be read.
pub fn memory(io: std.Io) ?struct { now: u64, peak: u64 } {
    switch (builtin.os.tag) {
        .macos => {
            var info: std.c.task_vm_info_data_t = undefined;
            var size = std.c.TASK.VM.INFO_COUNT;
            if (std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &size) != 0) return null;
            return .{ .now = info.phys_footprint, .peak = @intCast(@max(info.ledger_phys_footprint_peak, 0)) };
        },
        .linux => {
            var buffer: [4096]u8 = undefined;
            const status = std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buffer) catch return null;
            return .{ .now = statusKiB(status, "VmRSS:") orelse return null, .peak = statusKiB(status, "VmHWM:") orelse return null };
        },
        else => return null,
    }
}

/// The value in bytes of the `/proc/self/status` line starting with `key`, given there in kB.
fn statusKiB(status: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        const kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
        return kib * 1024;
    }
    return null;
}

/// A buffered stdout or stderr stream that erases the display before its bytes reach the file: each drain
/// writes while holding stderr's lock. The bytes and the points where they are written are a plain file
/// writer's with the same buffer.
pub const Stream = struct {
    io: std.Io,
    file: std.Io.File.Writer,
    interface: Writer,

    pub fn init(io: std.Io, file: std.Io.File, buffer: []u8) Stream {
        return .{ .io = io, .file = file.writerStreaming(io, &.{}), .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Stream = @alignCast(@fieldParentPtr("interface", w));
        const drawing = root.index != .none;
        if (drawing) _ = self.io.lockStderr(&.{}, null) catch return error.WriteFailed;
        defer if (drawing) self.io.unlockStderr();
        try self.file.interface.writeAll(w.buffered());
        w.end = 0;
        return self.file.interface.writeSplat(data, splat);
    }
};

test "status lines give their value in bytes" {
    const status = "Name:\tokcircom\nVmHWM:\t  2048 kB\nVmRSS:\t   512 kB\n";
    try std.testing.expectEqual(@as(?u64, 512 * 1024), statusKiB(status, "VmRSS:"));
    try std.testing.expectEqual(@as(?u64, 2048 * 1024), statusKiB(status, "VmHWM:"));
    try std.testing.expectEqual(@as(?u64, null), statusKiB(status, "VmSwap:"));
}

test "a stream writes what a plain file writer writes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer file.close(io);
    var buffer: [8]u8 = undefined;
    var stream: Stream = .init(io, file, &buffer);
    try stream.interface.writeAll("template instances: 3\n");
    try stream.interface.print("{s}{d}\n", .{ "wires: ", 12 });
    try stream.interface.splatByteAll('x', 20);
    try stream.interface.flush();
    var read: [64]u8 = undefined;
    const length = try file.readPositionalAll(io, &read, 0);
    try std.testing.expectEqualStrings("template instances: 3\nwires: 12\nxxxxxxxxxxxxxxxxxxxx", read[0..length]);
}
