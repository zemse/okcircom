const std = @import("std");
const circom = @import("circom");

pub fn main(init: std.process.Init) u8 {
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    // Streaming, not positional: a redirected or appended stdout/stderr is written at its current offset.
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const arena = init.arena.allocator();
    const all = init.minimal.args.toSlice(arena) catch {
        stderr.interface.writeAll("okcircom: error[OutOfMemory]: cannot read arguments\n") catch {};
        stderr.interface.flush() catch {};
        return circom.exit_failure;
    };
    const terminal = std.Io.File.stderr().isTty(init.io) catch false;
    const term = init.environ_map.get("TERM");
    const console: circom.Console = .{
        .program = if (all.len > 0) programName(all[0]) else "circom compiler",
        .color = terminal and !(term != null and std.mem.eql(u8, term.?, "dumb")),
    };
    const args = arena.alloc([]const u8, if (all.len > 0) all.len - 1 else 0) catch return circom.exit_failure;
    for (args, 1..) |*arg, index| arg.* = all[index];
    return circom.runConsole(init.gpa, init.io, console, args, &stdout.interface, &stderr.interface);
}

/// clap's `bin_name`: the file name of `argv[0]`, or its app name `circom compiler` when there is none.
fn programName(argv0: []const u8) []const u8 {
    const name = std.fs.path.basename(argv0);
    return if (name.len == 0 or std.mem.eql(u8, name, "..")) "circom compiler" else name;
}
