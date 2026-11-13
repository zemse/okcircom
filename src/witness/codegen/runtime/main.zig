//! Generated witness calculator: `<name> <input.json> <witness.wtns>`. The `.wtns` file is written only
//! when the whole run succeeds.
//!
//! Exit status and stderr:
//!   0  success, nothing printed
//!   1  the input protocol rejected the JSON: the reference runtime's error line, for example
//!      `Error: Too many values for input signal a`
//!   2  the run faulted: `fault: reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`
//!   3  usage error
//!   4  the input or output file cannot be read or written
//!   5  out of memory
const std = @import("std");
const witness = @import("witness");

pub fn main(init: std.process.Init) u8 {
    var err_buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &err_buffer);
    const err = &stderr.interface;
    defer err.flush() catch {};
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 5;
    if (args.len != 3) {
        err.print("usage: {s} <input.json> <witness.wtns>\n", .{witness.name}) catch {};
        return 3;
    }
    const gpa = init.gpa;
    const cwd = std.Io.Dir.cwd();
    const json = cwd.readFileAlloc(init.io, args[1], gpa, .unlimited) catch |e| {
        err.print("error: cannot read {s}: {t}\n", .{ args[1], e }) catch {};
        return 4;
    };
    defer gpa.free(json);
    var failed: witness.Failed = undefined;
    const bytes = witness.wtnsFromJson(gpa, json, .{ .log = err }, &failed) catch |e| switch (e) {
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
    cwd.writeFile(init.io, .{ .sub_path = args[2], .data = bytes }) catch |e| {
        err.print("error: cannot write {s}: {t}\n", .{ args[2], e }) catch {};
        return 4;
    };
    return 0;
}
