//! The `okcircom` command's progress display (`api.progress`), drawn by `std.Progress` on stderr while stderr
//! is a terminal whose `TERM` is not `dumb` and `--no-progress` is not given, and the console streams that erase
//! it before each line they print. `std.Progress` only draws on stderr. It draws and erases while it holds
//! stderr's lock, so a stream that holds that lock while it writes never meets a drawn display.
const std = @import("std");
const api = @import("api");

const Writer = std.Io.Writer;

/// The display's `okcircom` node, `none` while it is off.
pub var root: std.Progress.Node = .none;

/// Starts the display with `total` stages, which start under its root; the process's only call.
pub fn start(io: std.Io, total: usize) void {
    root = std.Progress.start(io, .{ .root_name = "okcircom", .estimated_total_items = total });
    api.progress.parent = root;
}

/// Erases the display for good; nothing after this draws it again.
pub fn stop() void {
    api.progress.finish();
    api.progress.parent = .none;
    root.end();
    root = .none;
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
