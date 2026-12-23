//! B21 buses lane: original fixtures captured from the pinned reference on the host (`repeatability.json`), run
//! through the public pipeline with the registered handlers. Accepted cases must reproduce the golden `.r1cs` and
//! `.sym` bytes; reference rejections must be rejected with the reference's report code. Tests need no
//! reference binary.
const std = @import("std");
const lane = @import("lane");
const circom = @import("circom");
const api = @import("api");
const manifest = @import("manifest");
const witness_plan = @import("witness_plan");

const testing = std.testing;

/// `code` is the lane's report code of a rejection and `reference` the reference's, as its stderr prints it.
const Base = struct { name: []const u8, code: []const u8 = "", reference: []const u8 = "" };

const bases = [_]Base{
    .{ .name = "bus_anonymous" },
    .{ .name = "bus_components" },
    .{ .name = "bus_edges" },
    .{ .name = "bus_equality" },
    .{ .name = "bus_field_order" },
    .{ .name = "bus_flatten" },
    .{ .name = "bus_inline_arrays" },
    .{ .name = "bus_inline_arrays_tags" },
    .{ .name = "bus_main_arrays" },
    .{ .name = "bus_nested" },
    .{ .name = "bus_params" },
    .{ .name = "bus_tags_components" },
    .{ .name = "bus_tags_deferred" },
    .{ .name = "bus_tags_nested" },
    .{ .name = "bus_tags_own" },
    .{ .name = "unknown_bus_access" },
    .{ .name = "reject_bus_component_output", .code = "assignment_output", .reference = "T3001" },
    .{ .name = "reject_bus_different_instances", .code = "mismatched_dimensions", .reference = "T3001" },
    .{ .name = "reject_bus_different_types", .code = "wrong_types_in_assign_operation_different_bus", .reference = "T2059" },
    .{ .name = "reject_bus_dimensions", .code = "assign_different_dimensions", .reference = "T2061" },
    .{ .name = "reject_bus_equality_signal", .code = "must_be_bus", .reference = "BU06" },
    .{ .name = "reject_bus_equality_types", .code = "must_be_same_bus", .reference = "BU05" },
    .{ .name = "reject_bus_inline_bus_signal", .code = "invalid_array_type_b_and_signal", .reference = "T2034" },
    .{ .name = "reject_bus_inline_different_buses", .code = "invalid_array_type_different_buses", .reference = "T2034" },
    .{ .name = "reject_bus_inline_instances", .code = "different_buses_inline", .reference = "T3001" },
    .{ .name = "reject_bus_inline_sizes", .code = "multiple_sizes_inline_buses", .reference = "T3001" },
    .{ .name = "reject_bus_input_field", .code = "assignment_input", .reference = "T3001" },
    .{ .name = "reject_bus_invalid_statement", .code = "undefined_bus", .reference = "T2052" },
    .{ .name = "reject_bus_main_tagged_field", .code = "main_component_with_tags", .reference = "T2051" },
    .{ .name = "reject_bus_main_tagged_input", .code = "main_component_with_tags", .reference = "T2051" },
    .{ .name = "reject_bus_partially_assigned", .code = "signal_assigned_twice", .reference = "T3001" },
    .{ .name = "reject_bus_switch_to_signal", .code = "wrong_types_in_assign_operation_bus", .reference = "T2059" },
    .{ .name = "reject_bus_tag_after_array", .code = "invalid_tag_access_after_array", .reference = "T2049" },
    .{ .name = "reject_bus_tag_after_init", .code = "tag_after_init", .reference = "T3001" },
    .{ .name = "reject_bus_tag_input", .code = "tag_input", .reference = "T3001" },
    .{ .name = "reject_bus_tag_input_accessed", .code = "input_tag_cannot_be_accessed_outside", .reference = "T2048-C" },
    .{ .name = "reject_bus_tag_input_twice", .code = "tag_input_twice", .reference = "T3001" },
    .{ .name = "reject_bus_tag_missing", .code = "missing_tags", .reference = "T3001" },
    .{ .name = "reject_bus_tag_non_valid", .code = "non_valid_tag_assignment", .reference = "T2062" },
    .{ .name = "reject_bus_tag_not_found", .code = "invalid_tag_access", .reference = "T2048" },
    .{ .name = "reject_bus_tag_not_initialized", .code = "tag_not_initialized", .reference = "T3001" },
    .{ .name = "reject_bus_tag_output_modified", .code = "output_tag_cannot_be_modified_outside", .reference = "T2048-A" },
    .{ .name = "reject_bus_tag_signal_operator", .code = "assign_non_signal_with_signal_operator", .reference = "T2055" },
    .{ .name = "reject_bus_tag_twice", .code = "tag_twice", .reference = "T3001" },
    .{ .name = "reject_bus_tag_unassigned", .code = "unassigned_component_inputs", .reference = "T3001" },
    .{ .name = "reject_bus_tag_unreachable", .code = "unreachable_tags", .reference = "T2049" },
    .{ .name = "reject_bus_tag_waiting_read", .code = "missing_inputs", .reference = "T3001" },
    .{ .name = "reject_bus_to_signal", .code = "wrong_types_in_assign_operation_bus", .reference = "T2059" },
    .{ .name = "reject_bus_uninitialized", .code = "uninitialized_signal", .reference = "T3001" },
    .{ .name = "reject_bus_unknown_component_input", .code = "unknown_template_assignment", .reference = "T2O461-A" },
    .{ .name = "reject_bus_unknown_field", .code = "invalid_tag_access", .reference = "T2048" },
    .{ .name = "reject_bus_unknown_index_constraint", .code = "non_quadratic", .reference = "T20462" },
    .{ .name = "reject_bus_unknown_parameter", .code = "unknown_bus", .reference = "T20467" },
    .{ .name = "reject_bus_wrong_arguments", .code = "bus_wrong_number_of_arguments", .reference = "BU01" },
};

const Case = struct {
    id: []const u8,
    base: Base,
    plan: []const u8,
    golden: []const u8,
    source: []const u8,
    captured_source: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn embed(comptime base: Base, comptime id: []const u8) Case {
    const captured = "captures/" ++ id ++ "/";
    var case: Case = .{
        .id = id,
        .base = base,
        .plan = @embedFile("fixtures/" ++ id ++ "/manifest.json"),
        .golden = @embedFile(captured ++ "manifest.json"),
        .source = @embedFile("fixtures/" ++ id ++ "/sources/main.circom"),
        .captured_source = @embedFile(captured ++ "sources/main.circom"),
        .stdout = @embedFile(captured ++ "capture/stdout"),
        .stderr = @embedFile(captured ++ "capture/stderr"),
    };
    if (!std.mem.startsWith(u8, id, "reject_")) {
        case.r1cs = @embedFile(captured ++ "out/main.r1cs");
        case.sym = @embedFile(captured ++ "out/main.sym");
    }
    return case;
}

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: [bases.len * 2]Case = undefined;
    for (bases, 0..) |base, index| {
        list[2 * index] = embed(base, base.name ++ "_o0");
        list[2 * index + 1] = embed(base, base.name ++ "_o1");
    }
    break :cases list;
};

fn expectDigest(record: manifest.File, bytes: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqualStrings(record.sha256, &std.fmt.bytesToHex(digest, .lower));
    try testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

fn source(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
}

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
    try testing.expect(lane.analysis.definition != null and lane.analysis.node != null);
    try testing.expect(lane.elaboration.definition != null and lane.elaboration.statement != null and lane.elaboration.expression != null);
}

test "goldens match their plans, committed bytes and the repeatability record" {
    const record = try std.json.parseFromSlice(std.json.Value, testing.allocator, @embedFile("repeatability.json"), .{});
    defer record.deinit();
    const oracle = record.value.object.get("oracle_binary_sha256").?.string;
    const summaries = record.value.object.get("cases").?.array.items;
    try testing.expectEqual(cases.len, summaries.len);
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan = try manifest.parse(testing.allocator, case.plan);
        defer plan.deinit();
        const golden = try manifest.parse(testing.allocator, case.golden);
        defer golden.deinit();
        try testing.expectEqualStrings(case.id, plan.value.case_id);
        try testing.expect(plan.value.capture == null);
        try testing.expectEqualStrings(oracle, plan.value.oracle.binary_sha256);
        try testing.expectEqualStrings(oracle, golden.value.oracle.binary_sha256);
        try testing.expectEqualStrings(case.source, case.captured_source);
        try expectDigest(plan.value.sources[0].file, case.source);

        const capture = golden.value.capture.?;
        try testing.expectEqual(plan.value.expected, capture.classification);
        try expectDigest(capture.stdout, case.stdout);
        try expectDigest(capture.stderr, case.stderr);
        switch (capture.classification) {
            .accepted => {
                try testing.expectEqual(@as(usize, 2), capture.artifacts.len);
                try expectDigest(capture.artifacts[0].file, case.r1cs);
                try expectDigest(capture.artifacts[1].file, case.sym);
            },
            .rejected => {
                try testing.expectEqual(@as(?i32, 1), capture.exit_code);
                try testing.expectEqual(@as(usize, 0), capture.artifacts.len);
                const reported = try std.fmt.allocPrint(testing.allocator, "error[{s}]", .{case.base.reference});
                defer testing.allocator.free(reported);
                try testing.expect(std.mem.indexOf(u8, case.stderr, reported) != null);
            },
            else => return error.TestUnexpectedResult,
        }

        var summary: ?std.json.ObjectMap = null;
        for (summaries) |item| {
            if (std.mem.eql(u8, item.object.get("case_id").?.string, case.id)) summary = item.object;
        }
        const entry = summary orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(@tagName(capture.classification), entry.get("classification").?.string);
        try testing.expectEqual(@as(i64, 1), entry.get("distinct_outcomes").?.integer);
        try testing.expect(entry.get("runs").?.integer >= 3);
        try testing.expectEqualStrings(capture.stdout.sha256, entry.get("stdout_sha256").?.string);
        try testing.expectEqualStrings(capture.stderr.sha256, entry.get("stderr_sha256").?.string);
        if (capture.classification == .accepted) {
            try testing.expectEqualStrings(capture.artifacts[0].file.sha256, entry.get("r1cs_sha256").?.string);
            try testing.expectEqualStrings(capture.artifacts[1].file.sha256, entry.get("sym_sha256").?.string);
        }
    }
}

test "the public pipeline reproduces accepted goldens and rejects with the reference's codes" {
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan = try manifest.parse(testing.allocator, case.plan);
        defer plan.deinit();
        const src: api.Source = .{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source };
        const optimization: @FieldType(api.CompileOptions, "optimization") = switch (plan.value.mode) {
            .O0 => .O0,
            .O1 => .O1,
        };
        var report: circom.Report = .{};
        const result = circom.compileSources(testing.allocator, &.{src}, .{ .optimization = optimization }, null, &report);
        switch (plan.value.expected) {
            .accepted => {
                var compiled = result catch |err| {
                    std.debug.print("{t} at {t}/{s}: {s} {s}\n", .{ err, report.stage, report.code, report.message, report.location() });
                    return err;
                };
                defer compiled.deinit();
                try testing.expectEqualSlices(u8, case.r1cs, compiled.value.r1cs);
                try testing.expectEqualSlices(u8, case.sym, compiled.value.sym);
            },
            .rejected => {
                try testing.expectError(error.InvalidSource, result);
                try testing.expectEqualStrings(case.base.code, report.code);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "accepted fixtures elaborate to valid witness plans" {
    for (cases) |case| {
        if (std.mem.startsWith(u8, case.id, "reject_") or std.mem.endsWith(u8, case.id, "_o1")) continue;
        errdefer std.debug.print("case {s}\n", .{case.id});
        const src: api.Source = .{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source };
        var elaborated = try circom.elaborateSourcesWith(testing.allocator, &.{src}, null, &circom.registered_features);
        defer elaborated.deinit();
        var rejection: api.witness.Rejection = undefined;
        witness_plan.validate(testing.allocator, elaborated.value.witness, &rejection) catch |err| {
            std.debug.print("witness plan rejected: {any}\n", .{rejection});
            return err;
        };
    }
}

test "bus forms left unsupported fail closed" {
    const sources = [_][]const u8{
        // A whole bus of a component array read through an unknown index, as the value of a store through one.
        "bus B() { signal x; } template C() { B output out; out.x <== 1; } template T() { signal input i; component c[2]; c[0] = C(); c[1] = C(); B output o[2]; o[i] <-- c[i].out; } component main = T();",
    };
    for (sources) |bytes| {
        errdefer std.debug.print("source {s}\n", .{bytes});
        var report: circom.Report = .{};
        try testing.expectError(error.UnsupportedFeature, circom.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report));
        try testing.expectEqualStrings("unsupported_feature", report.code);
    }
}

test "an inline array of bus arrays of no elements stores nothing" {
    // The reference panics comparing their first buses (memory_slice.rs:378).
    const bytes = "bus B() { signal x; } template T() { input B() p[0]; input B() q[0]; output B() o[2][0]; o <== [p, q]; } component main = T();";
    var compiled = try circom.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, null);
    defer compiled.deinit();
    try testing.expectEqualStrings("", compiled.value.sym);
}

test "bus knownness reports come before every template's" {
    // unknown_known_analysis.rs runs on every reached bus, then on the templates: T20467 inside `B` comes before
    // T20460 of `T`, though `T` is defined first (reference, 3 of 3 runs).
    const bytes = "template T() { signal input i; var v[i]; B() b; } bus B2(n) { signal s[n]; } bus B() { signal x; B2(x) z; } component main = T();";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var report: circom.Report = .{ .arena = arena.allocator() };
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report));
    const bus = std.mem.indexOf(u8, report.console, "error[T20467]") orelse return error.TestUnexpectedResult;
    const template = std.mem.indexOf(u8, report.console, "error[T20460]") orelse return error.TestUnexpectedResult;
    try testing.expect(bus < template);
}

test "an indexed bus element stores through the buses lane" {
    // `bus_field_order` covers fields declared out of name order.
    const bytes = "bus B() { signal x; signal y; } template T() { B input b; B output o[1]; o[0] <== b; } component main = T();";
    var compiled = try circom.compileSources(testing.allocator, &.{source(bytes)}, .{ .optimization = .O0 }, null, null);
    defer compiled.deinit();
    try testing.expectEqualStrings("1,1,0,main.o[0].x\n2,2,0,main.o[0].y\n3,3,0,main.b.x\n4,4,0,main.b.y\n", compiled.value.sym);
}

test "repeated compilations give identical bytes" {
    // Lane state lives in the analyzer and executor: a second run of the same program must not see the first's.
    const case = cases[20];
    try testing.expectEqualStrings("bus_params_o0", case.id);
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source };
    for (0..3) |_| {
        var compiled = try circom.compileSources(testing.allocator, &.{src}, .{ .optimization = .O0 }, null, null);
        defer compiled.deinit();
        try testing.expectEqualSlices(u8, case.r1cs, compiled.value.r1cs);
        try testing.expectEqualSlices(u8, case.sym, compiled.value.sym);
    }
}
