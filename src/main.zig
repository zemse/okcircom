const std = @import("std");
const builtin = @import("builtin");
const circom = @import("circom");
const main_options = @import("main_options");

pub fn main(init: std.process.Init) u8 {
    // `OKCIRCOM_PHASES=path` appends the run's phase timings to `path`; read once, before anything runs.
    if (init.environ_map.get("OKCIRCOM_PHASES")) |path| circom.api.phases.start(init.io, path);
    // In Debug std.start's allocator unwinds 7 frames on every allocation; this one still reports leaks.
    var debug_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = main_options.alloc_trace_frames });
    defer if (builtin.mode == .debug) {
        _ = debug_allocator.deinit();
    };
    const gpa = if (builtin.mode == .debug) debug_allocator.allocator() else init.gpa;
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
    const color = terminal and !(term != null and std.mem.eql(u8, term.?, "dumb"));
    const console: circom.Console = .{
        .program = if (all.len > 0) programName(all[0]) else "circom compiler",
        .color = color,
        .environ = init.environ_map,
        .progress = color,
    };
    // Where the progress display may be drawn, the console streams erase it before they write.
    var stdout_stream: circom.driver.progress.Stream = .init(init.io, .stdout(), &out_buffer);
    var stderr_stream: circom.driver.progress.Stream = .init(init.io, .stderr(), &err_buffer);
    const out = if (console.progress) &stdout_stream.interface else &stdout.interface;
    const err = if (console.progress) &stderr_stream.interface else &stderr.interface;
    const args = arena.alloc([]const u8, if (all.len > 0) all.len - 1 else 0) catch return circom.exit_failure;
    for (args, 1..) |*arg, index| arg.* = all[index];
    const status = circom.runConsole(gpa, init.io, console, args, out, err);
    circom.api.phases.finish(gpa);
    return status;
}

/// clap's `bin_name`: the file name of `argv[0]`, or its app name `circom compiler` when there is none.
fn programName(argv0: []const u8) []const u8 {
    const name = std.fs.path.basename(argv0);
    return if (name.len == 0 or std.mem.eql(u8, name, "..")) "circom compiler" else name;
}
