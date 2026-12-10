//! Runner driver: `reference-runner MANIFEST FIXTURE_ROOT CAPTURE_ROOT EXECUTABLE [REPETITIONS [TIMEOUT_MS]]`.
//! Each repetition is a separate reference process and a separately published run.
//! TIMEOUT_MS defaults to `reference.default_timeout_ms` and is printed with every run.
//! A panic message's thread id, new on every run, is captured as `{thread}` (`cli_capture.threadless`).
const std = @import("std");
const reference = @import("root.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 5 or args.len > 7) {
        std.log.err("usage: {s} MANIFEST FIXTURE_ROOT CAPTURE_ROOT EXECUTABLE [REPETITIONS [TIMEOUT_MS]]", .{if (args.len > 0) args[0] else "reference-runner"});
        std.process.exit(2);
    }
    const repetitions = if (args.len >= 6) try std.fmt.parseUnsigned(u32, args[5], 10) else 1;
    const limits: reference.Limits = .{ .timeout_ms = if (args.len == 7) try std.fmt.parseUnsigned(u64, args[6], 10) else reference.default_timeout_ms };
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.gpa, .limited(1 << 20));
    defer init.gpa.free(bytes);
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    for (0..repetitions) |_| {
        var owner = try reference.runIo(init.gpa, init.io, .{ .manifest_json = bytes, .fixture_root = args[2], .capture_root = args[3], .executable = args[4] }, limits);
        defer owner.deinit();
        const capture = owner.value.capture.?;
        try out.print("{s} {t}", .{ capture.sample_id, capture.classification });
        if (capture.exit_code) |code| try out.print(" exit={d}", .{code}) else try out.print(" signal={d}", .{capture.signal.?});
        for (capture.artifacts) |artifact| try out.print(" {t}={s}", .{ artifact.kind, artifact.file.sha256 });
        try out.print(" stdout={s} stderr={s} timeout_ms={d}\n", .{ capture.stdout.sha256, capture.stderr.sha256, limits.timeout_ms });
        try out.flush();
    }
}
