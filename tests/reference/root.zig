const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");
const lane = @import("lane");
const io = std.testing.io;
const Dir = std.Io.Dir;

const cases = [_][]const u8{ "multiplier", "alias_chain", "linear_constant", "public_mix", "nested_component", "rejected_cubic" };
const planned_json = .{
    @embedFile("fixtures/multiplier/manifest.json"),
    @embedFile("fixtures/alias_chain/manifest.json"),
    @embedFile("fixtures/linear_constant/manifest.json"),
    @embedFile("fixtures/public_mix/manifest.json"),
    @embedFile("fixtures/nested_component/manifest.json"),
    @embedFile("fixtures/rejected_cubic/manifest.json"),
};
const multiplier_source = @embedFile("fixtures/multiplier/sources/main.circom");
const FixtureSource = struct { case: []const u8, path: []const u8, bytes: []const u8 };
const fixture_sources = [_]FixtureSource{
    .{ .case = "multiplier", .path = "sources/main.circom", .bytes = multiplier_source },
    .{ .case = "alias_chain", .path = "sources/main.circom", .bytes = @embedFile("fixtures/alias_chain/sources/main.circom") },
    .{ .case = "linear_constant", .path = "sources/main.circom", .bytes = @embedFile("fixtures/linear_constant/sources/main.circom") },
    .{ .case = "public_mix", .path = "sources/main.circom", .bytes = @embedFile("fixtures/public_mix/sources/main.circom") },
    .{ .case = "nested_component", .path = "sources/main.circom", .bytes = @embedFile("fixtures/nested_component/sources/main.circom") },
    .{ .case = "nested_component", .path = "lib/square.circom", .bytes = @embedFile("fixtures/nested_component/lib/square.circom") },
    .{ .case = "rejected_cubic", .path = "sources/main.circom", .bytes = @embedFile("fixtures/rejected_cubic/sources/main.circom") },
};

const CapturedFile = struct { path: []const u8, bytes: []const u8 };
const Captured = struct { json: []const u8, files: []const CapturedFile };

fn captured(comptime name: []const u8, comptime paths: []const []const u8) Captured {
    comptime var files: [paths.len]CapturedFile = undefined;
    inline for (paths, &files) |path, *file| file.* = .{ .path = path, .bytes = @embedFile("captures/" ++ name ++ "/" ++ path) };
    const frozen = files;
    return .{ .json = @embedFile("captures/" ++ name ++ "/manifest.json"), .files = &frozen };
}

fn embedded(fixture: Captured, path: []const u8) ![]const u8 {
    for (fixture.files) |file| if (std.mem.eql(u8, file.path, path)) return file.bytes;
    return error.TestUnexpectedResult;
}

const accepted_files = [_][]const u8{ "sources/main.circom", "capture/stdout", "capture/stderr", "out/main.r1cs", "out/main.sym" };
const captures = [_]Captured{
    captured("multiplier", &accepted_files),
    captured("alias_chain", &accepted_files),
    captured("linear_constant", &accepted_files),
    captured("public_mix", &accepted_files),
    captured("nested_component", &(accepted_files ++ .{"lib/square.circom"})),
    captured("rejected_cubic", &.{ "sources/main.circom", "capture/stdout", "capture/stderr" }),
};

test "committed reference captures match their planned fixtures, hashes and repeatability record" {
    const record = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("captures/repeatability.json"), .{});
    defer record.deinit();
    const recorded = try std.json.parseFromSlice(manifest.Oracle, std.testing.allocator, lane.equivalent_oracle_json, .{});
    defer recorded.deinit();
    try std.testing.expectEqualStrings(recorded.value.binary_sha256, record.value.object.get("oracle_binary_sha256").?.string);
    const summaries = record.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(cases.len, summaries.len);
    inline for (cases, planned_json, captures, 0..) |name, plan, capture_fixture, index| {
        const parsed = try manifest.parse(std.testing.allocator, capture_fixture.json);
        defer parsed.deinit();
        var value = parsed.value;
        const capture = value.capture.?;
        try std.testing.expectEqualStrings(name ++ ".0", capture.sample_id);
        try std.testing.expectEqual(value.expected, capture.classification);
        var declared: std.ArrayList(manifest.File) = .empty;
        defer declared.deinit(std.testing.allocator);
        for (value.sources) |source| try declared.append(std.testing.allocator, source.file);
        try declared.appendSlice(std.testing.allocator, &.{ capture.stdout, capture.stderr });
        for (capture.artifacts) |artifact| try declared.append(std.testing.allocator, artifact.file);
        try std.testing.expectEqual(capture_fixture.files.len, declared.items.len);
        for (declared.items) |file| {
            const bytes = try embedded(capture_fixture, file.path);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            try std.testing.expectEqualStrings(file.sha256, &lane.hex(digest));
            try std.testing.expectEqual(file.byte_length, @as(u64, bytes.len));
        }
        const summary = summaries[index].object;
        try std.testing.expectEqualStrings(name, summary.get("case_id").?.string);
        try std.testing.expectEqualStrings(@tagName(capture.classification), summary.get("classification").?.string);
        try std.testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        if (capture.classification == .accepted) {
            try std.testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try std.testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
            try std.testing.expectEqualStrings("r1cs", (try embedded(capture_fixture, "out/main.r1cs"))[0..4]);
        } else {
            try std.testing.expect(summary.get("r1cs_sha256").? == .null);
            try std.testing.expect(std.mem.indexOf(u8, try embedded(capture_fixture, "capture/stderr"), "Non quadratic constraints are not allowed!") != null);
        }
        try lane.checkGoldenOracle(std.testing.allocator, value);
        value.capture = null;
        const planned = try manifest.parse(std.testing.allocator, plan);
        defer planned.deinit();
        value.oracle = planned.value.oracle;
        const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, planned.value, .{});
        defer std.testing.allocator.free(expected);
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

const timeout_cases = [_][]const u8{ "timeout_shift_2pow32", "timeout_shift_2pow40" };
const timeout_files = [_][]const u8{ "sources/main.circom", "capture/stdout", "capture/stderr" };
const timeout_planned = .{ @embedFile("fixtures/timeout_shift_2pow32/manifest.json"), @embedFile("fixtures/timeout_shift_2pow40/manifest.json") };
const timeout_sources = .{ @embedFile("fixtures/timeout_shift_2pow32/sources/main.circom"), @embedFile("fixtures/timeout_shift_2pow40/sources/main.circom") };
const timeout_captures = [_]Captured{ captured("timeout_shift_2pow32", &timeout_files), captured("timeout_shift_2pow40", &timeout_files) };

test "committed timeout captures record their limit, no artifacts and their planned fixtures" {
    const oracle = try parseOracle(std.testing.allocator);
    defer oracle.deinit();
    inline for (timeout_cases, timeout_planned, timeout_sources, timeout_captures) |name, plan, source, capture_fixture| {
        const planned = try manifest.parse(std.testing.allocator, plan);
        defer planned.deinit();
        try std.testing.expectEqualStrings(name, planned.value.case_id);
        try std.testing.expectEqual(manifest.Classification.reference_timeout, planned.value.expected);
        try std.testing.expectEqualStrings(oracle.value.binary_sha256, planned.value.oracle.binary_sha256);
        _ = try lane.checkInvocation(planned.value);
        try std.testing.expectEqualStrings(source, try embedded(capture_fixture, "sources/main.circom"));

        const parsed = try manifest.parse(std.testing.allocator, capture_fixture.json);
        defer parsed.deinit();
        var value = parsed.value;
        const capture = value.capture.?;
        try std.testing.expectEqualStrings(name ++ ".0", capture.sample_id);
        try std.testing.expectEqual(manifest.Classification.reference_timeout, capture.classification);
        try std.testing.expectEqual(@as(?u64, 30_000), capture.timeout_ms);
        try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.TERM)), capture.signal);
        try std.testing.expectEqual(@as(usize, 0), capture.artifacts.len);
        for ([_]manifest.File{ value.sources[0].file, capture.stdout, capture.stderr }) |file| {
            const bytes = try embedded(capture_fixture, file.path);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            try std.testing.expectEqualStrings(file.sha256, &lane.hex(digest));
            try std.testing.expectEqual(file.byte_length, @as(u64, bytes.len));
        }
        try lane.checkGoldenOracle(std.testing.allocator, value);
        value.capture = null;
        value.oracle = planned.value.oracle;
        const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, planned.value, .{});
        defer std.testing.allocator.free(expected);
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "lane is registered as implemented" {
    try std.testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}

fn parseOracle(allocator: std.mem.Allocator) !std.json.Parsed(manifest.Oracle) {
    return std.json.parseFromSlice(manifest.Oracle, allocator, lane.oracle_json, .{ .allocate = .alloc_always });
}

test "committed oracle records are the pinned release and match their provenance" {
    inline for (.{ .{ lane.oracle_json, lane.provenance_json, "oracle.json" }, .{ lane.equivalent_oracle_json, lane.equivalent_provenance_json, "oracle-linux.json" } }) |pair| {
        const oracle = try std.json.parseFromSlice(manifest.Oracle, std.testing.allocator, pair[0], .{ .allocate = .alloc_always });
        defer oracle.deinit();
        try std.testing.expectEqualStrings("v2.2.3", oracle.value.release);
        try std.testing.expectEqualStrings(api.oracle_revision, oracle.value.revision);
        const provenance = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, pair[1], .{});
        defer provenance.deinit();
        try std.testing.expectEqualStrings(pair[2], provenance.value.object.get("oracle").?.string);
        const source = provenance.value.object.get("source").?.object;
        const build = provenance.value.object.get("build").?.object;
        try std.testing.expectEqualStrings(api.oracle_revision, source.get("tag_commit").?.string);
        try std.testing.expectEqualStrings(api.oracle_revision, source.get("checkout_head").?.string);
        try std.testing.expectEqualStrings("4dd2d29caf7eb31a2e4c2aed32348f05a31ec45b", source.get("tree").?.string);
        try std.testing.expectEqualStrings(oracle.value.source_sha256, source.get("archive_sha256").?.string);
        try std.testing.expectEqualStrings(oracle.value.binary_sha256, build.get("binary_sha256").?.string);
        try std.testing.expectEqualStrings("circom compiler 2.2.3", build.get("version_output").?.string);
    }
}

test "equivalence record names both oracles and covers every committed reference capture" {
    const record = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lane.equivalence_json, .{});
    defer record.deinit();
    const root = record.value.object;
    try std.testing.expectEqualStrings("oracle.json", root.get("active_oracle").?.string);
    try std.testing.expectEqualStrings("oracle-linux.json", root.get("equivalent_oracle").?.string);
    // 6 accepted or rejected, 2 timeout and 60 foundation captures.
    try std.testing.expectEqual(@as(usize, 68), root.get("cases").?.array.items.len);
    const golden = try manifest.parse(std.testing.allocator, captures[0].json);
    defer golden.deinit();
    try lane.checkGoldenOracle(std.testing.allocator, golden.value);
    var altered = golden.value;
    var capture = altered.capture.?;
    capture.stdout.sha256 = capture.stderr.sha256;
    altered.capture = capture;
    try std.testing.expectError(error.InvalidManifest, lane.checkGoldenOracle(std.testing.allocator, altered));
    altered = golden.value;
    altered.case_id = "unrecorded";
    try std.testing.expectError(error.InvalidManifest, lane.checkGoldenOracle(std.testing.allocator, altered));
    altered = golden.value;
    altered.oracle.binary_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
    try std.testing.expectError(error.InvalidManifest, lane.checkGoldenOracle(std.testing.allocator, altered));
}

test "planned fixtures validate, pin the oracle and hash their committed sources" {
    const oracle = try parseOracle(std.testing.allocator);
    defer oracle.deinit();
    inline for (cases, planned_json) |name, json| {
        const parsed = try manifest.parse(std.testing.allocator, json);
        defer parsed.deinit();
        const value = parsed.value;
        try std.testing.expectEqualStrings(name, value.case_id);
        try std.testing.expect(value.capture == null and value.mode == .O1 and value.environment.len == 0);
        const invocation = try lane.checkInvocation(value);
        try std.testing.expectEqualStrings("out", invocation.output_dir);
        try std.testing.expectEqualStrings("main", invocation.stem);
        const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, oracle.value, .{});
        defer std.testing.allocator.free(expected);
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, value.oracle, .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        var matched: usize = 0;
        for (fixture_sources) |fixture| {
            if (!std.mem.eql(u8, fixture.case, name)) continue;
            matched += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(fixture.bytes, &digest, .{});
            const source = for (value.sources) |source| {
                if (std.mem.eql(u8, source.file.path, fixture.path)) break source;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(&lane.hex(digest), source.file.sha256);
            try std.testing.expectEqual(@as(u64, fixture.bytes.len), source.file.byte_length);
        }
        try std.testing.expectEqual(value.sources.len, matched);
    }
}

fn withArgv(allocator: std.mem.Allocator, argv: []const []const u8) !manifest.Manifest {
    const parsed = try manifest.parse(allocator, planned_json[4]);
    var value = parsed.value;
    value.argv = try allocator.dupe([]const u8, argv);
    return value;
}

test "invocation checks fail closed on unmodelled or inconsistent arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const good = [_][]const u8{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" };
    _ = try lane.checkInvocation(try withArgv(allocator, &good));
    const reordered = [_][]const u8{ "circom", "-o", "build/o1", "--O1", "-l", "lib", "--sym", "--prime", "bn128", "--r1cs", "sources/main.circom" };
    try std.testing.expectEqualStrings("build/o1", (try lane.checkInvocation(try withArgv(allocator, &reordered))).output_dir);
    const bad = [_][]const []const u8{
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out", "--wasm" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bls12381", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out", "-o", "out" },
        &.{ "circom", "sources/main.circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" },
        &.{ "circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" },
        &.{ "/usr/bin/circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "sources" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "lib/out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "capture" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "capture/out" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "manifest.json" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime" },
        &.{ "circom", "sources/main.circom", "--r1cs", "--sym", "--O1", "--prime", "bn128", "-l", "lib", "-o", "out", "--inspect" },
    };
    for (bad) |argv| try std.testing.expectError(error.InvalidManifest, lane.checkInvocation(try withArgv(allocator, argv)));
    var value = try withArgv(allocator, &good);
    value.entry = "lib/square.circom";
    try std.testing.expectError(error.InvalidManifest, lane.checkInvocation(value));
}

test "classification requires evidence for crashes" {
    const panic_text = "thread 'main' panicked at src/main.rs:1:1:\nboom\n";
    const accepted = try lane.classify(.{ .exited = 0 }, "");
    try std.testing.expectEqual(manifest.Classification.accepted, accepted.classification);
    try std.testing.expectEqual(@as(?i32, 0), accepted.exit_code);
    try std.testing.expectEqual(manifest.Classification.rejected, (try lane.classify(.{ .exited = 1 }, "error[T3001]")).classification);
    try std.testing.expectEqual(manifest.Classification.rejected, (try lane.classify(.{ .exited = 101 }, "no panic message")).classification);
    try std.testing.expectEqual(manifest.Classification.rejected, (try lane.classify(.{ .exited = 1 }, panic_text)).classification);
    const panic = try lane.classify(.{ .exited = 101 }, panic_text);
    try std.testing.expectEqual(manifest.Classification.reference_crash, panic.classification);
    try std.testing.expectEqual(@as(?i32, 101), panic.exit_code);
    const signal = try lane.classify(.{ .signal = .ABRT }, "");
    try std.testing.expectEqual(manifest.Classification.reference_crash, signal.classification);
    try std.testing.expectEqual(@as(?i32, null), signal.exit_code);
    try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.ABRT)), signal.signal);
    try std.testing.expectError(error.Io, lane.classify(.{ .stopped = .STOP }, ""));
    try std.testing.expectError(error.Io, lane.classify(.{ .unknown = 7 }, ""));
    const expired = try lane.classifyTimeout(.{ .signal = .KILL });
    try std.testing.expectEqual(manifest.Classification.reference_timeout, expired.classification);
    try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.KILL)), expired.signal);
    try std.testing.expectEqual(manifest.Classification.reference_timeout, (try lane.classifyTimeout(.{ .exited = 0 })).classification);
    try std.testing.expectError(error.Io, lane.classifyTimeout(.{ .stopped = .STOP }));
}

/// A fixture tree, a fake reference executable and an empty capture root inside a test directory.
const Harness = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    json: []const u8,
    limits: lane.Limits = lane.default_limits,

    fn init(script: []const u8) !Harness {
        var self: Harness = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .base = undefined, .json = undefined };
        errdefer self.deinit();
        const allocator = self.arena.allocator();
        self.base = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&self.tmp.sub_path});
        try self.tmp.dir.createDirPath(io, "fixture/sources");
        try self.tmp.dir.createDirPath(io, "capture");
        try self.tmp.dir.createDirPath(io, "bin");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "fixture/sources/main.circom", .data = multiplier_source });
        const body = try std.fmt.allocPrint(allocator, "#!/bin/sh\n{s}\n", .{script});
        try self.tmp.dir.writeFile(io, .{ .sub_path = "bin/circom", .data = body, .flags = .{ .permissions = .executable_file } });
        const binary = try lane.record(allocator, io, self.tmp.dir, "bin/circom");
        var value = (try manifest.parse(allocator, planned_json[0])).value;
        value.oracle.binary_sha256 = binary.sha256;
        self.json = try std.json.Stringify.valueAlloc(allocator, value, .{});
        return self;
    }

    fn deinit(self: *Harness) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Harness, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/{s}", .{ self.base, sub });
    }

    fn request(self: *Harness) !api.ReferenceRequest {
        return .{ .manifest_json = self.json, .fixture_root = try self.path("fixture"), .capture_root = try self.path("capture"), .executable = try self.path("bin/circom") };
    }

    fn run(self: *Harness) api.Failure!api.Owned(manifest.Manifest) {
        return lane.runIo(std.testing.allocator, io, try self.request(), self.limits);
    }

    fn mutate(self: *Harness, comptime edit: fn (*manifest.Manifest) void) !void {
        var value = (try manifest.parse(self.arena.allocator(), self.json)).value;
        edit(&value);
        self.json = try std.json.Stringify.valueAlloc(self.arena.allocator(), value, .{});
    }

    fn exists(self: *Harness, sub: []const u8) bool {
        _ = self.tmp.dir.statFile(io, sub, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn read(self: *Harness, sub: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, sub, self.arena.allocator(), .limited(1 << 20));
    }

    /// Confirms no staging directory or pending pointer survived.
    fn expectClean(self: *Harness) !void {
        var staging = self.tmp.dir.openDir(io, "capture/staging", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer staging.close(io);
        var entries = staging.iterate();
        try std.testing.expectEqual(@as(?Dir.Entry, null), try entries.next(io));
        var root = try self.tmp.dir.openDir(io, "capture", .{ .iterate = true });
        defer root.close(io);
        var names = root.iterate();
        while (try names.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, lane.pointer_name ++ "."));
    }
};

const accept_script =
    \\printf 'compiled\n'
    \\printf 'r1cs-bytes' > out/main.r1cs
    \\printf 'sym-bytes' > out/main.sym
;

test "accepted capture publishes artifacts, streams and pointer, then repeats into a new run" {
    var harness = try Harness.init(accept_script);
    defer harness.deinit();
    var first = try harness.run();
    defer first.deinit();
    const capture = first.value.capture.?;
    try std.testing.expectEqualStrings("multiplier.0", capture.sample_id);
    try std.testing.expectEqual(@as(u32, 0), capture.repetition);
    try std.testing.expectEqual(manifest.Classification.accepted, capture.classification);
    try std.testing.expectEqual(@as(?i32, 0), capture.exit_code);
    try std.testing.expectEqual(@as(usize, 2), capture.artifacts.len);
    try std.testing.expectEqualStrings("out/main.r1cs", capture.artifacts[0].file.path);
    try std.testing.expectEqual(@as(u64, 10), capture.artifacts[0].file.byte_length);
    try std.testing.expectEqualStrings("out/main.sym", capture.artifacts[1].file.path);
    try std.testing.expectEqualStrings(lane.stdout_path, capture.stdout.path);
    try std.testing.expectEqual(@as(u64, 9), capture.stdout.byte_length);
    try std.testing.expectEqual(@as(u64, 0), capture.stderr.byte_length);
    try std.testing.expectEqual(@as(?u64, lane.default_timeout_ms), capture.timeout_ms);
    try std.testing.expectEqualStrings("circom", first.value.argv[0]);
    try std.testing.expectEqualStrings("compiled\n", try harness.read("capture/runs/multiplier.0/capture/stdout"));
    try std.testing.expectEqualStrings("runs/multiplier.0/manifest.json\n", try harness.read("capture/current"));
    try harness.expectClean();

    var second = try harness.run();
    defer second.deinit();
    try std.testing.expectEqualStrings("multiplier.1", second.value.capture.?.sample_id);
    try std.testing.expectEqual(@as(u32, 1), second.value.capture.?.repetition);
    try std.testing.expectEqualStrings("runs/multiplier.1/manifest.json\n", try harness.read("capture/current"));

    var capture_root = try harness.tmp.dir.openDir(io, "capture", .{});
    defer capture_root.close(io);
    var published = try lane.current(std.testing.allocator, io, capture_root);
    defer published.deinit();
    try std.testing.expectEqualStrings("multiplier.1", published.value.capture.?.sample_id);
    for ([_][]const u8{ "runs/multiplier.0", "runs/multiplier.1" }, [_]*api.Owned(manifest.Manifest){ &first, &second }) |dir, owner| {
        var run_dir = try capture_root.openDir(io, dir, .{});
        defer run_dir.close(io);
        try lane.verify(std.testing.allocator, io, run_dir, owner.value);
        const stored = try run_dir.readFileAlloc(io, lane.manifest_name, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(stored);
        const reparsed = try manifest.parse(std.testing.allocator, stored);
        defer reparsed.deinit();
        try std.testing.expectEqualStrings(owner.value.capture.?.sample_id, reparsed.value.capture.?.sample_id);
    }
    try harness.tmp.dir.writeFile(io, .{ .sub_path = "capture/runs/multiplier.0/out/main.sym", .data = "tampered" });
    var tampered = try capture_root.openDir(io, "runs/multiplier.0", .{});
    defer tampered.close(io);
    try std.testing.expectError(error.InvalidManifest, lane.verify(std.testing.allocator, io, tampered, first.value));
}

test "rejected, panicking and signalled references publish empty artifact lists" {
    const Expectation = struct { script: []const u8, classification: manifest.Classification, exit_code: ?i32, signal: ?u32 };
    const expectations = [_]Expectation{
        .{ .script = "printf partial > out/main.r1cs\nprintf 'error[T3001]\\n' >&2\nexit 1", .classification = .rejected, .exit_code = 1, .signal = null },
        .{ .script = "printf \"thread 'main' panicked at src/lib.rs:1:1:\\n\" >&2\nexit 101", .classification = .reference_crash, .exit_code = 101, .signal = null },
        .{ .script = "printf 'not a panic\\n' >&2\nexit 101", .classification = .rejected, .exit_code = 101, .signal = null },
        .{ .script = "printf r > out/main.r1cs\nkill -ABRT $$", .classification = .reference_crash, .exit_code = null, .signal = @backingInt(std.posix.SIG.ABRT) },
    };
    for (expectations) |expectation| {
        var harness = try Harness.init(expectation.script);
        defer harness.deinit();
        var owner = try harness.run();
        defer owner.deinit();
        const capture = owner.value.capture.?;
        try std.testing.expectEqual(expectation.classification, capture.classification);
        try std.testing.expectEqual(expectation.exit_code, capture.exit_code);
        try std.testing.expectEqual(expectation.signal, capture.signal);
        try std.testing.expectEqual(@as(usize, 0), capture.artifacts.len);
        try std.testing.expectEqual(@as(?manifest.Counts, null), capture.counts);
        try std.testing.expect(!harness.exists("capture/runs/multiplier.0/out"));
        try std.testing.expect(harness.exists("capture/runs/multiplier.0/sources/main.circom"));
        try std.testing.expectEqualStrings("runs/multiplier.0/manifest.json\n", try harness.read("capture/current"));
        try harness.expectClean();
    }
}

test "success without exactly the requested regular artifacts publishes nothing" {
    const scripts = [_][]const u8{
        "printf r > out/main.r1cs",
        accept_script ++ "\nprintf x > out/main.wasm",
        "printf r > out/main.r1cs\nln -s main.r1cs out/main.sym",
        "printf r > out/main.r1cs\nmkdir out/main.sym",
    };
    for (scripts) |script| {
        var harness = try Harness.init(script);
        defer harness.deinit();
        try std.testing.expectError(error.InvalidCircuit, harness.run());
        try std.testing.expect(!harness.exists("capture/runs/multiplier.0"));
        try std.testing.expect(!harness.exists("capture/current"));
        try harness.expectClean();
    }
}

test "a failed later run keeps the prior complete capture published" {
    var harness = try Harness.init(accept_script ++ "\nif [ -e ../../../marker ]; then rm out/main.sym; fi");
    defer harness.deinit();
    var first = try harness.run();
    first.deinit();
    try harness.tmp.dir.writeFile(io, .{ .sub_path = "marker", .data = "" });
    try std.testing.expectError(error.InvalidCircuit, harness.run());
    try std.testing.expectEqualStrings("runs/multiplier.0/manifest.json\n", try harness.read("capture/current"));
    try std.testing.expect(!harness.exists("capture/runs/multiplier.1"));
    try harness.expectClean();
}

test "pointer replacement failure removes the unreferenced run" {
    var harness = try Harness.init(accept_script);
    defer harness.deinit();
    try harness.tmp.dir.createDirPath(io, "capture/current/occupied");
    try std.testing.expectError(error.Io, harness.run());
    try std.testing.expect(!harness.exists("capture/runs/multiplier.0"));
    try harness.expectClean();
}

test "oracle, source and manifest mismatches are rejected before execution" {
    const marker = "touch ../../../ran\n" ++ accept_script;
    {
        var harness = try Harness.init(marker);
        defer harness.deinit();
        try harness.mutate(struct {
            fn edit(value: *manifest.Manifest) void {
                value.oracle.binary_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
            }
        }.edit);
        try std.testing.expectError(error.InvalidManifest, harness.run());
        try std.testing.expect(!harness.exists("ran") and !harness.exists("capture/runs"));
    }
    {
        var harness = try Harness.init(marker);
        defer harness.deinit();
        try harness.tmp.dir.writeFile(io, .{ .sub_path = "fixture/sources/main.circom", .data = "changed" });
        try std.testing.expectError(error.InvalidSource, harness.run());
        try std.testing.expect(!harness.exists("ran") and !harness.exists("capture/runs"));
    }
    {
        var harness = try Harness.init(marker);
        defer harness.deinit();
        try harness.tmp.dir.deleteFile(io, "fixture/sources/main.circom");
        try harness.tmp.dir.writeFile(io, .{ .sub_path = "elsewhere.circom", .data = multiplier_source });
        try harness.tmp.dir.symLink(io, "../../elsewhere.circom", "fixture/sources/main.circom", .{});
        try std.testing.expectError(error.InvalidSource, harness.run());
        try harness.tmp.dir.deleteFile(io, "fixture/sources/main.circom");
        try harness.tmp.dir.deleteDir(io, "fixture/sources");
        try harness.tmp.dir.createDirPath(io, "real");
        try harness.tmp.dir.rename("elsewhere.circom", harness.tmp.dir, "real/main.circom", io);
        try harness.tmp.dir.symLink(io, "../real", "fixture/sources", .{ .is_directory = true });
        try std.testing.expectError(error.InvalidSource, harness.run());
        try std.testing.expect(!harness.exists("ran"));
    }
    {
        var harness = try Harness.init(marker);
        defer harness.deinit();
        var owner = try harness.run();
        try harness.mutate(struct {
            fn edit(value: *manifest.Manifest) void {
                value.capture = null;
            }
        }.edit);
        const published = try std.json.Stringify.valueAlloc(harness.arena.allocator(), owner.value, .{});
        owner.deinit();
        harness.json = published;
        try std.testing.expectError(error.InvalidManifest, harness.run());
        harness.json = "{";
        try std.testing.expectError(error.InvalidManifest, harness.run());
    }
}

test "the reference sees only declared environment overrides and declared sources" {
    var harness = try Harness.init("env | sort\nfind . -type f | sort >&2\n" ++ accept_script);
    defer harness.deinit();
    try harness.tmp.dir.writeFile(io, .{ .sub_path = "fixture/undeclared.circom", .data = "secret" });
    try harness.mutate(struct {
        fn edit(value: *manifest.Manifest) void {
            value.environment = &.{.{ .name = "CIRCOM_REFERENCE_PROBE", .value = "1" }};
        }
    }.edit);
    var owner = try harness.run();
    defer owner.deinit();
    const environment = try harness.read("capture/runs/multiplier.0/capture/stdout");
    try std.testing.expect(std.mem.indexOf(u8, environment, "CIRCOM_REFERENCE_PROBE=1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, environment, "HOME=") == null);
    try std.testing.expectEqualStrings("./capture/stderr\n./capture/stdout\n./sources/main.circom\n", try harness.read("capture/runs/multiplier.0/capture/stderr"));
}

/// Long enough for `sh` to start, write and install traps before expiry on a loaded host.
const short_limits: lane.Limits = .{ .timeout_ms = 2_000, .grace_ms = 100 };

/// Runs `script` under `sh` in its own process group beneath `dir`, as the runner spawns the reference.
fn waitScript(dir: Dir, script: []const u8, limits: lane.Limits) !lane.Waited {
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = .{ .dir = dir }, .stdin = .ignore, .pgid = 0 });
    return lane.waitBounded(io, &child, limits);
}

test "bounded wait reaps prompt exits and signals the whole group on expiry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exited = try waitScript(tmp.dir, "exit 3", short_limits);
    try std.testing.expect(!exited.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, exited.term);

    const start = std.Io.Timestamp.now(io, .awake);
    const terminated = try waitScript(tmp.dir, "sleep 30", short_limits);
    try std.testing.expect(terminated.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, terminated.term);
    try std.testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);

    // The leader and a background member both ignore SIGTERM; SIGKILL reaches the group.
    const killed = try waitScript(tmp.dir, "(trap '' TERM; sleep 3; touch survivor) & trap '' TERM; sleep 30", short_limits);
    try std.testing.expect(killed.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, killed.term);
    try io.sleep(.fromMilliseconds(1_500), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "survivor", .{}));
}

test "an expired reference publishes a timeout capture without artifacts and a zero limit is refused" {
    var harness = try Harness.init("printf r > out/main.r1cs\nprintf partial\nsleep 30");
    defer harness.deinit();
    harness.limits = short_limits;
    var owner = try harness.run();
    defer owner.deinit();
    const capture = owner.value.capture.?;
    try std.testing.expectEqual(manifest.Classification.reference_timeout, capture.classification);
    try std.testing.expectEqual(@as(?i32, null), capture.exit_code);
    try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.TERM)), capture.signal);
    try std.testing.expectEqual(@as(?u64, 2_000), capture.timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), capture.artifacts.len);
    try std.testing.expect(!harness.exists("capture/runs/multiplier.0/out"));
    try std.testing.expectEqualStrings("partial", try harness.read("capture/runs/multiplier.0/capture/stdout"));
    try std.testing.expectEqualStrings("runs/multiplier.0/manifest.json\n", try harness.read("capture/current"));
    try harness.expectClean();
    var run_dir = try harness.tmp.dir.openDir(io, "capture/runs/multiplier.0", .{});
    defer run_dir.close(io);
    try lane.verify(std.testing.allocator, io, run_dir, owner.value);
    harness.limits = .{ .timeout_ms = 0 };
    try std.testing.expectError(error.InvalidManifest, harness.run());
}

test "runner propagates allocation failure without publishing" {
    var harness = try Harness.init(accept_script);
    defer harness.deinit();
    var buffer: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&buffer);
    try std.testing.expectError(error.OutOfMemory, lane.runIo(failing.allocator(), io, try harness.request(), lane.default_limits));
    try std.testing.expectError(error.OutOfMemory, lane.run(failing.allocator(), try harness.request()));
    try std.testing.expect(!harness.exists("capture/runs"));
}
