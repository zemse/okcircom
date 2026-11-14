const std = @import("std");
const circom = @import("circom");

pub fn main(init: std.process.Init) u8 {
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    // Streaming, not positional: a redirected or appended stdout/stderr is written at its current offset.
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const arena = init.arena.allocator();
    const args = arguments(arena, init.minimal.args) catch {
        stderr.interface.writeAll("okcircom: error[OutOfMemory]: cannot read arguments\n") catch {};
        stderr.interface.flush() catch {};
        return circom.exit_failure;
    };
    return circom.run(init.gpa, init.io, args, &stdout.interface, &stderr.interface);
}

/// Arguments after the program name.
fn arguments(arena: std.mem.Allocator, args: std.process.Args) ![]const []const u8 {
    const all = try args.toSlice(arena);
    const list = try arena.alloc([]const u8, if (all.len > 0) all.len - 1 else 0);
    for (list, 1..) |*arg, index| arg.* = all[index];
    return list;
}
