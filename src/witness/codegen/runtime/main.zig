//! Generated witness calculator: `<name> <input.json> <witness.wtns> [--strict] [--repeat N]`. The `.wtns`
//! file is written only when the whole run succeeds. `--strict` faults a signal read before it is
//! assigned, assigned twice or never assigned, which the reference reads as zero, overwrites or leaves
//! zero. `--repeat N` first runs the calculation N more times and prints the median and minimum
//! in-process time (JSON to `.wtns` bytes) to stderr.
//!
//! `log` output goes to stdout, as the reference's witness_calculator.js prints it. Exit status and stderr:
//!   0  success, nothing on stderr
//!   1  the input protocol rejected the JSON: the reference runtime's error line, for example
//!      `Error: Too many values for input signal a`
//!   2  the run faulted: `fault: reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`
//!   3  usage error
//!   4  the input or output file cannot be read or written
//!   5  out of memory
const std = @import("std");
const witness = @import("witness");

/// Native stack of the thread that runs the calculation: function calls nest up to `max_depth` deep,
/// as the interpreter's frames do.
const stack_size = 1 << 30;

pub fn main(init: std.process.Init) u8 {
    var status: u8 = 5;
    const thread = std.Thread.spawn(.{ .stack_size = stack_size }, calculate, .{ init, &status }) catch return 5;
    thread.join();
    return status;
}

fn calculate(init: std.process.Init, status: *u8) void {
    status.* = run(init);
}

fn run(init: std.process.Init) u8 {
    var err_buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const err = &stderr.interface;
    defer err.flush() catch {};
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    defer stdout.interface.flush() catch {};
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 5;
    var strict = false;
    var repeat: usize = 0;
    var usage = args.len < 3;
    var at: usize = 3;
    while (!usage and at < args.len) : (at += 1) {
        if (std.mem.eql(u8, args[at], "--strict") and !strict) {
            strict = true;
        } else if (std.mem.eql(u8, args[at], "--repeat") and repeat == 0 and at + 1 < args.len) {
            at += 1;
            repeat = std.fmt.parseUnsigned(usize, args[at], 10) catch 0;
            usage = repeat == 0;
        } else usage = true;
    }
    if (usage) {
        err.print("usage: {s} <input.json> <witness.wtns> [--strict] [--repeat N]\n", .{witness.name}) catch {};
        return 3;
    }
    const gpa = init.gpa;
    const cwd = std.Io.Dir.cwd();
    const json = cwd.readFileAlloc(init.io, args[1], gpa, .unlimited) catch |e| {
        err.print("error: cannot read {s}: {t}\n", .{ args[1], e }) catch {};
        return 4;
    };
    defer gpa.free(json);
    if (repeat > 0) {
        const times = gpa.alloc(u64, repeat) catch return 5;
        defer gpa.free(times);
        for (times) |*time| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            const bytes = witness.wtnsFromJson(gpa, json, .{ .strict = strict }, null) catch break;
            time.* = @intCast(start.durationTo(std.Io.Timestamp.now(init.io, .awake)).toNanoseconds());
            gpa.free(bytes);
        } else {
            std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
            err.print("time: runs={d} median_ms={d:.3} min_ms={d:.3}\n", .{ repeat, @as(f64, @floatFromInt(times[repeat / 2])) / 1e6, @as(f64, @floatFromInt(times[0])) / 1e6 }) catch {};
        }
    }
    var failed: witness.Failed = undefined;
    const bytes = witness.wtnsFromJson(gpa, json, .{ .strict = strict, .log = &stdout.interface }, &failed) catch |e| switch (e) {
        error.OutOfMemory => {
            err.writeAll("error: out of memory\n") catch {};
            return 5;
        },
        error.InvalidInput, error.Fault => switch (failed) {
            .input => |rejection| {
                err.print("{f}\n", .{rejection}) catch {};
                return 1;
            },
            .runtime => |fault| {
                err.print("fault: {f}\n", .{fault}) catch {};
                return 2;
            },
        },
    };
    defer gpa.free(bytes);
    writeFile(init.io, cwd, args[2], bytes) catch |e| {
        err.print("error: cannot write {s}: {t}\n", .{ args[2], e }) catch {};
        return 4;
    };
    return 0;
}

/// `Dir.writeFile` in chunks of at most `0x7ffff000` bytes: Darwin's `writev` fails with EINVAL past
/// `maxInt(i32)` bytes, and Zig 0.17.1's streaming file write passes the whole slice as one iovec.
fn writeFile(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8) std.Io.Dir.WriteFileError!void {
    const file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);
    var index: usize = 0;
    while (index < bytes.len) {
        const end = index + @min(bytes.len - index, 0x7ffff000);
        try file.writeStreamingAll(io, bytes[index..end]);
        index = end;
    }
}
