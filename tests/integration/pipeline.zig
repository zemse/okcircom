//! B14 exit gate: the standalone pipeline against the B04 foundation goldens. Every case runs the invocation
//! its manifest recorded (`circom` replaced by okcircom) three ways: `compileSources` over the embedded
//! sources, the in-process CLI `run` and the built executable, both against a scratch directory. In-scope
//! accepted cases must reproduce the golden `.r1cs` and `.sym` bytes exactly; reference rejections and
//! programs outside the core subset must exit non-zero with no output files.
const std = @import("std");
const api = @import("api");
const core = @import("circom");
const manifest = @import("manifest");
const artifact_diff = @import("artifact_diff");
const build_options = @import("build_options");
const parallel = @import("parallel.zig");

const testing = std.testing;
const Dir = std.Io.Dir;

const Expect = enum {
    /// Reference-accepted core program: byte-identical artifacts.
    exact,
    /// Reference rejection inside the core subset: rejected, no artifacts.
    rejected,
    /// Programs outside the supported language: `UnsupportedFeature`, no artifacts.
    unsupported,
};

const Base = struct { name: []const u8, expect: Expect, libs: []const []const u8 = &.{} };

const bases = [_]Base{
    .{ .name = "alias_graph", .expect = .exact },
    .{ .name = "arith_compound", .expect = .exact },
    .{ .name = "cancellation_zero", .expect = .exact },
    .{ .name = "components_simple", .expect = .exact },
    .{ .name = "constants_folding", .expect = .exact },
    .{ .name = "io_private_only", .expect = .exact },
    .{ .name = "io_public_outputs_only", .expect = .exact },
    .{ .name = "linear_quadratic", .expect = .exact },
    .{ .name = "numbering_65536", .expect = .exact },
    .{ .name = "probe_conflicting_constants", .expect = .exact },
    .{ .name = "public_private_io", .expect = .exact },
    // B15 O1 adversarial cases.
    .{ .name = "alias_cancellation", .expect = .exact },
    .{ .name = "alias_cross_component", .expect = .exact },
    .{ .name = "alias_cross_cycle", .expect = .exact },
    .{ .name = "alias_protected_cluster", .expect = .exact },
    .{ .name = "reject_dimension_mismatch", .expect = .rejected },
    .{ .name = "reject_index_out_of_bounds", .expect = .rejected },
    .{ .name = "reject_nonquadratic", .expect = .rejected },
    .{ .name = "reject_unknown_division", .expect = .rejected },
    .{ .name = "reject_unknown_branch", .expect = .rejected },
    .{ .name = "reject_duplicate_assignment", .expect = .rejected },
    .{ .name = "reject_missing_include", .expect = .rejected },
    .{ .name = "arith_basic", .expect = .exact },
    .{ .name = "arith_bitwise_shift", .expect = .exact },
    .{ .name = "arith_compare", .expect = .exact },
    .{ .name = "components_nested", .expect = .exact, .libs = &.{ "lib/inner.circom", "lib/outer.circom" } },
    .{ .name = "numbering_256", .expect = .exact },
    .{ .name = "probe_shift_moderate", .expect = .exact },
    .{ .name = "row_grouping", .expect = .exact },
    .{ .name = "reject_field_div_zero", .expect = .rejected },
    .{ .name = "reject_int_div_zero", .expect = .rejected },
    // The reference panics (exit 101) on `probe_mod_zero` and rejects the 2^64 shifts; both mean no artifacts.
    .{ .name = "probe_mod_zero", .expect = .rejected },
    .{ .name = "probe_shift_left_2pow64", .expect = .rejected },
    .{ .name = "probe_shift_right_2pow64", .expect = .rejected },
};

const File = struct { path: []const u8, bytes: []const u8 };

const Case = struct {
    id: []const u8,
    expect: Expect,
    manifest: []const u8,
    sources: []const File,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn embedCase(comptime base: Base, comptime mode: []const u8) Case {
    const id = base.name ++ "_" ++ mode;
    const root = "../corpus/foundation/captures/" ++ id ++ "/";
    const paths = [_][]const u8{"sources/main.circom"} ++ base.libs;
    var sources: [paths.len]File = undefined;
    for (paths, &sources) |path, *file| file.* = .{ .path = path, .bytes = @embedFile(root ++ path) };
    const frozen = sources;
    var case: Case = .{ .id = id, .expect = base.expect, .manifest = @embedFile(root ++ "manifest.json"), .sources = &frozen };
    if (base.expect == .exact) {
        case.r1cs = @embedFile(root ++ "out/main.r1cs");
        case.sym = @embedFile(root ++ "out/main.sym");
    }
    return case;
}

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: [bases.len * 2]Case = undefined;
    for (bases, 0..) |base, index| {
        list[2 * index] = embedCase(base, "o0");
        list[2 * index + 1] = embedCase(base, "o1");
    }
    break :cases list;
};

/// The recorded reference argv without its program name.
fn arguments(arena: std.mem.Allocator, case: Case) ![]const []const u8 {
    const parsed = try manifest.parse(arena, case.manifest);
    const argv = parsed.value.argv;
    try testing.expectEqualStrings("circom", argv[0]);
    return argv[1..];
}

fn optimization(arena: std.mem.Allocator, case: Case) !@FieldType(api.CompileOptions, "optimization") {
    const parsed = try manifest.parse(arena, case.manifest);
    return switch (parsed.value.mode) {
        .O0 => .O0,
        .O1 => .O1,
    };
}

fn expectBytes(arena: std.mem.Allocator, case: Case, kind: api.ArtifactKind, expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    const difference = try artifact_diff.compare(arena, kind, expected, actual);
    std.debug.print("{s} {t} differs: {any}\n", .{ case.id, kind, difference });
    return error.TestUnexpectedResult;
}

/// Materializes the case's sources and an empty `out` directory, as the reference capture did.
fn stage(dir: Dir, case: Case) !void {
    for (case.sources) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(testing.io, parent);
        try dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
    }
    try dir.createDirPath(testing.io, "out");
}

/// `out` must hold exactly the golden artifacts for an exact case and nothing otherwise.
fn expectOutput(arena: std.mem.Allocator, dir: Dir, case: Case) !void {
    var out = try dir.openDir(testing.io, "out", .{ .iterate = true });
    defer out.close(testing.io);
    var entries: usize = 0;
    var iterator = out.iterate();
    while (try iterator.next(testing.io)) |entry| {
        entries += 1;
        if (case.expect != .exact) {
            std.debug.print("{s}: unexpected output {s}\n", .{ case.id, entry.name });
            return error.TestUnexpectedResult;
        }
    }
    if (case.expect != .exact) return;
    try testing.expectEqual(@as(usize, 2), entries);
    try expectBytes(arena, case, .r1cs, case.r1cs, try out.readFileAlloc(testing.io, "main.r1cs", arena, .limited(1 << 24)));
    try expectBytes(arena, case, .sym, case.sym, try out.readFileAlloc(testing.io, "main.sym", arena, .limited(1 << 24)));
}

test "compileSources reproduces in-scope goldens and fails closed elsewhere" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        // Include resolution needs the filesystem; the CLI tests below cover it.
        if (case.sources.len > 1 or std.mem.startsWith(u8, case.id, "reject_missing_include")) continue;
        const src: api.Source = .{ .id = @fromBackingInt(0), .path = case.sources[0].path, .bytes = case.sources[0].bytes };
        var report: core.Report = .{};
        const result = core.compileSources(testing.allocator, &.{src}, .{ .optimization = try optimization(arena, case) }, null, &report);
        switch (case.expect) {
            .exact => {
                var compiled = result catch |err| {
                    std.debug.print("{s}: {t} at {t}/{s}: {s}\n", .{ case.id, err, report.stage, report.code, report.message });
                    return err;
                };
                defer compiled.deinit();
                try expectBytes(arena, case, .r1cs, case.r1cs, compiled.value.r1cs);
                try expectBytes(arena, case, .sym, case.sym, compiled.value.sym);
                // The extraction map lists the original signal on each final wire.
                try testing.expectEqual(compiled.value.circuit.wire_to_label.len, compiled.value.wire_signals.len);
                for (compiled.value.wire_signals, compiled.value.circuit.wire_to_label) |signal, label| try testing.expectEqual(@as(u64, signal.index()), label);
            },
            .rejected => try testing.expectError(error.InvalidSource, result),
            .unsupported => try testing.expectError(error.UnsupportedFeature, result),
        }
    }
}

test "the in-process CLI publishes exactly the goldens or nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try stage(tmp.dir, case);
        // `run` resolves paths against the process working directory; prefix them with the scratch directory.
        const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
        const recorded = try arguments(arena, case);
        const args = try arena.alloc([]const u8, recorded.len);
        for (recorded, args, 0..) |arg, *copy, index| {
            const path = index == 0 or std.mem.eql(u8, recorded[index - 1], "-o") or std.mem.eql(u8, recorded[index - 1], "-l");
            copy.* = if (path) try std.mem.concat(arena, u8, &.{ root, arg }) else arg;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var err: std.Io.Writer.Allocating = .init(arena);
        const status = core.run(testing.allocator, testing.io, args, &out.writer, &err.writer);
        if ((status == 0) != (case.expect == .exact)) {
            std.debug.print("{s}: exit {d}\n{s}", .{ case.id, status, err.written() });
            return error.TestUnexpectedResult;
        }
        if (case.expect != .exact) {
            try testing.expectEqual(core.exit_failure, status);
            try testing.expect(err.written().len > 0);
        }
        try expectOutput(arena, tmp.dir, case);
    }
}

fn executable(arena: std.mem.Allocator) ![]const u8 {
    return Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
}

test "the built executable publishes exactly the goldens or nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    try parallel.checkAll(arena, cases.len, Run{ .arena = arena, .exe = exe }, Run.once);
}

/// The executable over the cases, on `parallel.forEach`'s threads.
const Run = struct {
    arena: std.mem.Allocator,
    exe: []const u8,

    fn once(run: Run, index: usize) anyerror!void {
        const case = cases[index];
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try stage(tmp.dir, case);
        const argv = try std.mem.concat(run.arena, []const u8, &.{ &.{run.exe}, try arguments(run.arena, case) });
        const result = try std.process.run(run.arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        const expected: std.process.Child.Term = .{ .exited = if (case.expect == .exact) 0 else core.exit_failure };
        if (!std.meta.eql(expected, result.term)) {
            std.debug.print("{s}: {any}\n{s}", .{ case.id, result.term, result.stderr });
            return error.TestUnexpectedResult;
        }
        if (case.expect == .exact) try testing.expectEqual(@as(usize, 0), result.stderr.len);
        try expectOutput(run.arena, tmp.dir, case);
    }

    /// Two more separate processes for an exact case.
    fn twice(run: Run, index: usize) anyerror!void {
        const case = cases[index];
        if (case.expect != .exact) return;
        for (0..2) |_| {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try stage(tmp.dir, case);
            const argv = try std.mem.concat(run.arena, []const u8, &.{ &.{run.exe}, try arguments(run.arena, case) });
            const result = try std.process.run(run.arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
            try expectOutput(run.arena, tmp.dir, case);
        }
    }
};

test "repeated executable runs publish identical bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    // The single run above already matched the goldens; two more separate processes per exact case.
    try parallel.checkAll(arena, cases.len, Run{ .arena = arena, .exe = exe }, Run.twice);
}

test "a rejected compilation leaves prior output untouched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const rejected = cases[2 * 15];
    try testing.expectEqual(Expect.rejected, rejected.expect);
    try stage(tmp.dir, rejected);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out/main.r1cs", .data = "prior r1cs" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out/main.sym", .data = "prior sym" });
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, try arguments(arena, rejected) });
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqual(std.process.Child.Term{ .exited = core.exit_failure }, result.term);
    try testing.expectEqualStrings("prior r1cs", try tmp.dir.readFileAlloc(testing.io, "out/main.r1cs", arena, .limited(64)));
    try testing.expectEqualStrings("prior sym", try tmp.dir.readFileAlloc(testing.io, "out/main.sym", arena, .limited(64)));
}

test "a failed publication keeps the files published before it, as circom does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const accepted = cases[0];
    try testing.expectEqual(Expect.exact, accepted.expect);
    try stage(tmp.dir, accepted);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out/main.r1cs", .data = "prior r1cs" });
    // A directory where the symbols file belongs fails the run after `.r1cs` replaced the prior one.
    try tmp.dir.createDirPath(testing.io, "out/main.sym");
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, try arguments(arena, accepted) });
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqual(std.process.Child.Term{ .exited = core.exit_failure }, result.term);
    try testing.expect(std.mem.startsWith(u8, try tmp.dir.readFileAlloc(testing.io, "out/main.r1cs", arena, .limited(1 << 20)), "r1cs"));
    var out = try tmp.dir.openDir(testing.io, "out", .{ .iterate = true });
    defer out.close(testing.io);
    var entries: usize = 0;
    var iterator = out.iterate();
    while (try iterator.next(testing.io)) |_| entries += 1;
    try testing.expectEqual(@as(usize, 2), entries);
}

test "unsupported flags and a missing output directory fail closed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try stage(tmp.dir, cases[0]);
    const invocations = [_]struct { []const []const u8, u8 }{
        .{ &.{ "sources/main.circom", "--r1cs", "--strict-witness", "-o", "out" }, core.exit_failure },
        .{ &.{ "sources/main.circom", "--r1cs", "--prime", "bn254", "-o", "out" }, core.exit_failure },
        .{ &.{ "sources/main.circom", "--r1cs", "--zzz", "-o", "out" }, core.exit_failure },
        .{ &.{ "sources/main.circom", "--r1cs", "--sym", "-o", "missing" }, core.exit_failure },
    };
    for (invocations) |invocation| {
        const args, const status = invocation;
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, args });
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        try testing.expectEqual(std.process.Child.Term{ .exited = status }, result.term);
        try testing.expect(result.stderr.len > 0);
    }
    try expectOutput(arena, tmp.dir, .{ .id = "flags", .expect = .rejected, .manifest = "", .sources = &.{} });
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "missing", .{}));
}

test "parallel marks in a main with inline-array arguments give --c alone and --wasm with --c the same C" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Main's inline-array argument makes the arrays lane run a copy of `Main`, whose `parallel` marks are the
    // statements of `Main` it shares.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data =
        \\pragma circom 2.2.3;
        \\template Sq() { signal input x; signal output o; o <== x * x; }
        \\template Main(k) { signal input a; signal output o; component s = parallel Sq(); s.x <== a * k[0]; o <== s.o + k[1]; }
        \\component main = Main([2, 3]);
        \\
    });
    var results: [3]std.process.RunResult = undefined;
    for ([_][]const []const u8{ &.{"--wasm"}, &.{"--c"}, &.{ "--wasm", "--c" } }, &results, 0..) |flags, *result, index| {
        const out = try std.fmt.allocPrint(arena, "o{d}", .{index});
        try tmp.dir.createDir(testing.io, out, .default_dir);
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ exe, "c.circom" }, flags, &.{ "-o", out } });
        result.* = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
    }
    // Without Circom's support files (`circom_source`) neither producer runs.
    if (!std.meta.eql(results[0].term, std.process.Child.Term{ .exited = 0 })) return error.SkipZigTest;
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, results[1].term);
    try testing.expectEqual(results[1].term, results[2].term);
    const alone = try tmp.dir.readFileAlloc(testing.io, "o1/c_cpp/c.cpp", arena, .limited(1 << 20));
    const both = try tmp.dir.readFileAlloc(testing.io, "o2/c_cpp/c.cpp", arena, .limited(1 << 20));
    try testing.expectEqualStrings(alone, both);
    try testing.expect(std.mem.indexOf(u8, alone, "Sq_0_run_parallel") != null);
}
