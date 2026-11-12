//! B04 foundation corpus: original sources, planned manifests and goldens captured from
//! the pinned Circom v2.2.3 reference under both --O0 and --O1, plus B15's O1 adversarial cases.
//! Tests need no reference binary.
const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");
const reference = @import("reference");
const artifact_diff = @import("artifact_diff");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// One source program, captured once per mode. `diagnostic` must appear in a non-accepted stderr.
pub const Base = struct { name: []const u8, classification: manifest.Classification, diagnostic: []const u8 = "", libs: []const []const u8 = &.{} };
pub const Case = struct { id: []const u8, mode: @FieldType(manifest.Manifest, "mode"), base: Base };

const nested_libs = [_][]const u8{ "lib/inner.circom", "lib/outer.circom" };
pub const bases = [_]Base{
    .{ .name = "alias_graph", .classification = .accepted },
    .{ .name = "arith_basic", .classification = .accepted },
    .{ .name = "arith_bitwise_shift", .classification = .accepted },
    .{ .name = "arith_compare", .classification = .accepted },
    .{ .name = "arith_compound", .classification = .accepted },
    .{ .name = "cancellation_zero", .classification = .accepted },
    .{ .name = "components_nested", .classification = .accepted, .libs = &nested_libs },
    .{ .name = "components_simple", .classification = .accepted },
    .{ .name = "constants_folding", .classification = .accepted },
    .{ .name = "io_private_only", .classification = .accepted },
    .{ .name = "io_public_outputs_only", .classification = .accepted },
    .{ .name = "linear_quadratic", .classification = .accepted },
    .{ .name = "numbering_256", .classification = .accepted },
    .{ .name = "numbering_65536", .classification = .accepted },
    .{ .name = "probe_conflicting_constants", .classification = .accepted },
    .{ .name = "probe_mod_zero", .classification = .reference_crash, .diagnostic = "panicked at" },
    .{ .name = "probe_shift_left_2pow64", .classification = .rejected, .diagnostic = "Division by zero" },
    .{ .name = "probe_shift_moderate", .classification = .accepted },
    .{ .name = "probe_shift_right_2pow64", .classification = .rejected, .diagnostic = "Division by zero" },
    .{ .name = "public_private_io", .classification = .accepted },
    .{ .name = "reject_dimension_mismatch", .classification = .rejected, .diagnostic = "mismatched dimensions" },
    .{ .name = "reject_duplicate_assignment", .classification = .rejected, .diagnostic = "Signal has been already assigned" },
    .{ .name = "reject_field_div_zero", .classification = .rejected, .diagnostic = "Division by zero" },
    .{ .name = "reject_index_out_of_bounds", .classification = .rejected, .diagnostic = "Out of bounds exception" },
    .{ .name = "reject_int_div_zero", .classification = .rejected, .diagnostic = "Division by zero" },
    .{ .name = "reject_missing_include", .classification = .rejected, .diagnostic = "error[P1014]" },
    .{ .name = "reject_nonquadratic", .classification = .rejected, .diagnostic = "Non quadratic constraints are not allowed!" },
    .{ .name = "reject_unknown_branch", .classification = .rejected, .diagnostic = "error[T2005]" },
    .{ .name = "reject_unknown_division", .classification = .rejected, .diagnostic = "Non quadratic constraints are not allowed!" },
    .{ .name = "row_grouping", .classification = .accepted },
};

/// B15 O1 adversarial cases (alias clusters across component boundaries reaching protected signals,
/// cancellation through aliases), recorded by the active host oracle in `repeatability-b15.json`.
pub const o1_bases = [_]Base{
    .{ .name = "alias_cancellation", .classification = .accepted },
    .{ .name = "alias_cross_component", .classification = .accepted },
    .{ .name = "alias_cross_cycle", .classification = .accepted },
    .{ .name = "alias_protected_cluster", .classification = .accepted },
};

pub const cases = expand: {
    const all = bases ++ o1_bases;
    var list: [all.len * 2]Case = undefined;
    for (all, 0..) |base, index| {
        list[2 * index] = .{ .id = base.name ++ "_o0", .mode = .O0, .base = base };
        list[2 * index + 1] = .{ .id = base.name ++ "_o1", .mode = .O1, .base = base };
    }
    break :expand list;
};

const File = struct { path: []const u8, bytes: []const u8 };
const Embedded = struct { plan: []const u8, golden: []const u8, sources: []const File, captured: []const File };

fn sourcePaths(comptime base: Base) []const []const u8 {
    return &[_][]const u8{"sources/main.circom"} ++ base.libs;
}

fn tree(comptime root: []const u8, comptime paths: []const []const u8) []const File {
    comptime var files: [paths.len]File = undefined;
    inline for (paths, &files) |path, *file| file.* = .{ .path = path, .bytes = @embedFile(root ++ path) };
    const frozen = files;
    return &frozen;
}

fn embed(comptime case: Case) Embedded {
    const sources = sourcePaths(case.base);
    const streams = [_][]const u8{ reference.stdout_path, reference.stderr_path };
    const artifacts = [_][]const u8{ "out/main.r1cs", "out/main.sym" };
    const captured = if (case.base.classification == .accepted) sources ++ streams ++ artifacts else sources ++ streams;
    return .{
        .plan = @embedFile("fixtures/" ++ case.id ++ "/manifest.json"),
        .golden = @embedFile("captures/" ++ case.id ++ "/manifest.json"),
        .sources = tree("fixtures/" ++ case.id ++ "/", sources),
        .captured = tree("captures/" ++ case.id ++ "/", captured),
    };
}

const embedded = embedded: {
    @setEvalBranchQuota(100_000);
    var list: [cases.len]Embedded = undefined;
    for (cases, &list) |case, *entry| entry.* = embed(case);
    break :embedded list;
};

fn find(files: []const File, path: []const u8) ![]const u8 {
    for (files) |file| if (std.mem.eql(u8, file.path, path)) return file.bytes;
    return error.TestUnexpectedResult;
}

fn expectFile(files: []const File, record: manifest.File) !void {
    const bytes = try find(files, record.path);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try std.testing.expectEqualStrings(record.sha256, &reference.hex(digest));
    try std.testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

fn golden(comptime id: []const u8, path: []const u8) ![]const u8 {
    inline for (cases, embedded) |case, entry| {
        if (comptime std.mem.eql(u8, case.id, id)) return find(entry.captured, path);
    }
    comptime unreachable;
}

fn parseOracle(allocator: std.mem.Allocator) !std.json.Parsed(manifest.Oracle) {
    return std.json.parseFromSlice(manifest.Oracle, allocator, reference.oracle_json, .{ .allocate = .alloc_always });
}

test "lane is registered as implemented" {
    const lane = @This();
    try std.testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}

test "planned fixtures validate, pin the oracle and hash their committed sources" {
    const oracle = try parseOracle(std.testing.allocator);
    defer oracle.deinit();
    const pinned = try std.json.Stringify.valueAlloc(std.testing.allocator, oracle.value, .{});
    defer std.testing.allocator.free(pinned);
    for (cases, embedded) |case, entry| {
        const parsed = try manifest.parse(std.testing.allocator, entry.plan);
        defer parsed.deinit();
        const value = parsed.value;
        try std.testing.expectEqualStrings(case.id, value.case_id);
        try std.testing.expect(value.capture == null and value.environment.len == 0);
        try std.testing.expectEqual(case.mode, value.mode);
        try std.testing.expectEqual(case.base.classification, value.expected);
        const invocation = try reference.checkInvocation(value);
        try std.testing.expectEqualStrings("out", invocation.output_dir);
        try std.testing.expectEqualStrings("main", invocation.stem);
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, value.oracle, .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(pinned, actual);
        try std.testing.expectEqual(entry.sources.len, value.sources.len);
        for (value.sources) |source| try expectFile(entry.sources, source.file);
    }
}

test "goldens match their plans, committed bytes and the repeatability record" {
    // B04 goldens come from the B01 Linux oracle; B15's from the active host oracle.
    const record = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("repeatability.json"), .{});
    defer record.deinit();
    const recorded = try std.json.parseFromSlice(manifest.Oracle, std.testing.allocator, reference.equivalent_oracle_json, .{});
    defer recorded.deinit();
    try std.testing.expectEqualStrings(recorded.value.binary_sha256, record.value.object.get("oracle_binary_sha256").?.string);
    const b15 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("repeatability-b15.json"), .{});
    defer b15.deinit();
    const active = try parseOracle(std.testing.allocator);
    defer active.deinit();
    try std.testing.expectEqualStrings(active.value.binary_sha256, b15.value.object.get("oracle_binary_sha256").?.string);
    const summaries = try std.mem.concat(std.testing.allocator, std.json.Value, &.{ record.value.object.get("cases").?.array.items, b15.value.object.get("cases").?.array.items });
    defer std.testing.allocator.free(summaries);
    try std.testing.expectEqual(cases.len, summaries.len);
    for (cases, embedded, summaries) |case, entry, summary_value| {
        const parsed = try manifest.parse(std.testing.allocator, entry.golden);
        defer parsed.deinit();
        var value = parsed.value;
        const capture = value.capture.?;
        var sample: [96]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&sample, "{s}.0", .{case.id}), capture.sample_id);
        try std.testing.expectEqual(case.base.classification, capture.classification);
        try std.testing.expectEqual(value.expected, capture.classification);
        var declared: usize = 2 + capture.artifacts.len;
        for (value.sources) |source| {
            try expectFile(entry.captured, source.file);
            try std.testing.expectEqualStrings(try find(entry.sources, source.file.path), try find(entry.captured, source.file.path));
            declared += 1;
        }
        try expectFile(entry.captured, capture.stdout);
        try expectFile(entry.captured, capture.stderr);
        for (capture.artifacts) |artifact| try expectFile(entry.captured, artifact.file);
        try std.testing.expectEqual(entry.captured.len, declared);
        const stderr = try find(entry.captured, reference.stderr_path);
        switch (capture.classification) {
            .accepted => try std.testing.expectEqual(@as(usize, 0), stderr.len),
            .rejected => try std.testing.expectEqual(@as(?i32, 1), capture.exit_code),
            .reference_crash => try std.testing.expectEqual(@as(?i32, reference.panic_exit_code), capture.exit_code),
            .unsupported, .reference_timeout => return error.TestUnexpectedResult,
        }
        if (capture.classification != .accepted) try std.testing.expect(std.mem.indexOf(u8, stderr, case.base.diagnostic) != null);

        const summary = summary_value.object;
        try std.testing.expectEqualStrings(case.id, summary.get("case_id").?.string);
        try std.testing.expectEqualStrings(@tagName(capture.classification), summary.get("classification").?.string);
        try std.testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        try std.testing.expect(summary.get("runs").?.integer >= 3);
        try std.testing.expectEqualStrings(capture.stdout.sha256, summary.get("stdout_sha256").?.string);
        try std.testing.expectEqualStrings(capture.stderr.sha256, summary.get("stderr_sha256").?.string);
        if (capture.classification == .accepted) {
            try std.testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try std.testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        } else {
            try std.testing.expect(summary.get("r1cs_sha256").? == .null and summary.get("sym_sha256").? == .null);
        }

        try reference.checkGoldenOracle(std.testing.allocator, value);
        value.capture = null;
        const planned = try manifest.parse(std.testing.allocator, entry.plan);
        defer planned.deinit();
        value.oracle = planned.value.oracle;
        const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, planned.value, .{});
        defer std.testing.allocator.free(expected);
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "accepted goldens decode, keep reference term order and self-compare exactly" {
    for (cases, embedded) |case, entry| {
        if (case.base.classification != .accepted) continue;
        const r1cs = try find(entry.captured, "out/main.r1cs");
        const sym = try find(entry.captured, "out/main.sym");
        var decoded = try artifact_diff.decode(std.testing.allocator, r1cs);
        defer decoded.deinit();
        const header = decoded.value.header;
        try std.testing.expectEqual(@as(?artifact_diff.OrderViolation, null), artifact_diff.orderViolation(decoded.value));
        try std.testing.expectEqual(@as(usize, header.constraints), decoded.value.rows.len);
        try std.testing.expectEqual(@as(usize, header.wires), decoded.value.wire_to_label.len);
        var symbols = try artifact_diff.symbols(std.testing.allocator, sym);
        defer symbols.deinit();
        // Every label except constant one has a symbol; surviving wires are the non-null entries.
        try std.testing.expectEqual(header.labels, @as(u64, symbols.value.len) + 1);
        var surviving: u32 = 0;
        for (symbols.value) |symbol| surviving += @intFromBool(symbol.wire != null);
        try std.testing.expectEqual(header.wires, surviving + 1);
        if (case.mode == .O0) try std.testing.expectEqual(header.labels, @as(u64, header.wires));

        inline for (.{ api.ArtifactKind.r1cs, api.ArtifactKind.sym }) |kind| {
            const bytes = if (kind == .r1cs) r1cs else sym;
            try std.testing.expectEqual(@as(?api.Difference, null), try artifact_diff.compare(std.testing.allocator, kind, bytes, bytes));
            const altered = try std.testing.allocator.dupe(u8, bytes);
            defer std.testing.allocator.free(altered);
            altered[altered.len - 1] ^= 1;
            const difference = (try artifact_diff.compare(std.testing.allocator, kind, bytes, altered)).?;
            try std.testing.expectEqual(@as(u64, bytes.len - 1), difference.byte_offset);
        }
    }
}

fn factorsHave(row: api.DecodedRow, wire: u32) bool {
    for ([_][]const api.DecodedTerm{ row.a, row.b, row.c }) |factor| {
        for (factor) |term| if (term.wire == wire) return true;
    }
    return false;
}

fn rowHas(row: api.DecodedRow, wires: []const u32) bool {
    for (wires) |wire| if (!factorsHave(row, wire)) return false;
    return true;
}

fn widest(decoded: api.DecodedR1cs) usize {
    var width: usize = 0;
    for (decoded.rows) |row| width = @max(width, row.a.len, row.b.len, row.c.len);
    return width;
}

test "boundary goldens cross the serialized boundaries they claim" {
    inline for (.{ "numbering_256_o0", "numbering_256_o1" }) |id| {
        var decoded = try artifact_diff.decode(std.testing.allocator, try golden(id, "out/main.r1cs"));
        defer decoded.deinit();
        try std.testing.expect(decoded.value.header.wires > 256 and decoded.value.header.labels > 256 and decoded.value.header.constraints > 256);
        try std.testing.expect(widest(decoded.value) > 256);
        const crossing = for (decoded.value.rows) |row| {
            if (rowHas(row, &.{ 255, 256 })) break true;
        } else false;
        try std.testing.expect(crossing);
    }
    {
        var decoded = try artifact_diff.decode(std.testing.allocator, try golden("numbering_65536_o0", "out/main.r1cs"));
        defer decoded.deinit();
        try std.testing.expect(decoded.value.header.wires > 65536);
        try std.testing.expect(rowHas(decoded.value.rows[0], &.{ 1, 2, 255, 256, 65535, 65536 }));
    }
    {
        var decoded = try artifact_diff.decode(std.testing.allocator, try golden("numbering_65536_o1", "out/main.r1cs"));
        defer decoded.deinit();
        try std.testing.expect(decoded.value.header.wires < 256 and decoded.value.header.labels > 65536);
        const high = for (decoded.value.wire_to_label) |label| {
            if (label >= 65536) break true;
        } else false;
        try std.testing.expect(high);
    }
}
