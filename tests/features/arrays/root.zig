//! B17 arrays lane: original fixtures captured from the pinned reference on the host (`repeatability.json`),
//! run through the public pipeline with the registered handlers. Accepted cases must reproduce the golden
//! `.r1cs` and `.sym` bytes; reference rejections must be rejected. Tests need no reference binary.
const std = @import("std");
const lane = @import("lane");
const circom = @import("circom");
const api = @import("api");
const manifest = @import("manifest");
const witness_plan = @import("witness_plan");

const testing = std.testing;

const bases = [_][]const u8{
    "array_literal_signals",
    "array_literal_values",
    "array_main_args",
    "array_template_args",
    "array_weak_stores",
    "array_zero_size",
    "component_array_order",
    "unknown_index_reads",
    "unknown_index_writes",
    "unknown_partial_rows",
    "unknown_partial_signals",
    "unknown_switch_arrays",
    "stale_loop_reads",
    "many_template_calls",
    "reject_array_component_element",
    "reject_array_main_nonhomogeneous",
    "reject_array_nonhomogeneous",
    "reject_array_operator",
    "reject_array_read_out_of_bounds",
    "reject_array_signal_larger",
    "reject_array_signal_smaller",
    "reject_array_size_not_usize",
    "reject_array_unknown_index_constraint",
    "reject_array_unknown_template_arg",
    "reject_array_unknown_write_shape",
    "reject_component_array_out_of_bounds",
    "reject_unknown_partial_argument",
    "reject_unknown_switch_argument",
};

const Case = struct {
    id: []const u8,
    plan: []const u8,
    golden: []const u8,
    source: []const u8,
    captured_source: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn embed(comptime id: []const u8) Case {
    const captured = "captures/" ++ id ++ "/";
    var case: Case = .{
        .id = id,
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
        list[2 * index] = embed(base ++ "_o0");
        list[2 * index + 1] = embed(base ++ "_o1");
    }
    break :cases list;
};

fn expectDigest(record: manifest.File, bytes: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqualStrings(record.sha256, &std.fmt.bytesToHex(digest, .lower));
    try testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
    try testing.expect(lane.lowering.lowerFn != null and lane.analysis.node != null);
    try testing.expect(lane.elaboration.statement != null and lane.elaboration.expression != null);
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

test "the public pipeline reproduces accepted goldens and rejects the reference's rejections" {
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
            .rejected => try testing.expectError(error.InvalidSource, result),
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

test "an inline array whose first element is folded compiles when every row has the same lengths" {
    // A folded element (an inline switch over arrays with an unknown condition, or a partial read through an
    // unknown index) is one cell at constraint generation; first in an inline array whose later rows are arrays,
    // it panics the reference (execute.rs, index out of bounds). Its rows are those of the source.
    const sources = [_][]const u8{
        "template T() { signal input a; signal output o; var v[2][2] = [a == 1 ? [1, 2] : [3, 4], [5, 6]]; o <-- v[1][0]; o === a; } component main = T();",
        "template T() { signal input a; signal output o; var v[2][2] = [[1, 2], [3, 4]]; var w[2][2] = [v[a], [5, 6]]; o <-- w[1][0]; o === a; } component main = T();",
    };
    for (sources) |bytes| {
        errdefer std.debug.print("source {s}\n", .{bytes});
        const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
        var compiled = try circom.compileSources(testing.allocator, &.{src}, .{}, null, null);
        compiled.deinit();
    }
}

test "array forms that crash the reference fail closed" {
    const sources = [_][]const u8{
        // A whole signal of a component array whose instances declare it with different lengths, read through an
        // unknown index first in an inline array whose next row is an array: its row length depends on the run.
        "template S(n) { signal input in; signal output q[n]; for (var i = 0; i < n; i++) q[i] <== in; } template T() { signal input a; signal output o; component c[2]; for (var j = 0; j < 2; j++) { c[j] = S(j + 1); c[j].in <== a; } var k = a > 1 ? 1 : 0; var v[2][2] = [c[k].q, [1, 2]]; o <-- v[1][1]; } component main = T();",
    };
    for (sources) |bytes| {
        errdefer std.debug.print("source {s}\n", .{bytes});
        var report: circom.Report = .{};
        const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
        try testing.expectError(error.UnsupportedFeature, circom.compileSources(testing.allocator, &.{src}, .{}, null, &report));
        try testing.expectEqualStrings("unsupported_feature", report.code);
    }
}

test "repeated compilations give identical bytes" {
    // The semantic registry is per analysis: a second run of the same program must not see the first's state.
    const case = cases[6];
    try testing.expectEqualStrings("array_template_args_o0", case.id);
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source };
    for (0..3) |_| {
        var compiled = try circom.compileSources(testing.allocator, &.{src}, .{ .optimization = .O0 }, null, null);
        defer compiled.deinit();
        try testing.expectEqualSlices(u8, case.r1cs, compiled.value.r1cs);
        try testing.expectEqualSlices(u8, case.sym, compiled.value.sym);
    }
}

test "many templates calling functions keep the lane's per-template state" {
    // B50: the state was a map that a call's lookup grew inside the call's frame, freed with the frame when
    // its result was known; the eighth template then corrupted it.
    const count = 64;
    const bytes = comptime bytes: {
        @setEvalBranchQuota(1_000_000);
        var text: []const u8 = "pragma circom 2.0.0;\n";
        var sum: []const u8 = "0";
        for (0..count) |k| {
            text = text ++ std.fmt.comptimePrint("function f{d}(x) {{ return x + {d}; }}\n", .{ k, k });
            text = text ++ std.fmt.comptimePrint("template T{d}() {{ signal input a; signal output c; var v = f{d}(1); c <== a * v; }}\n", .{ k, k });
            sum = sum ++ std.fmt.comptimePrint(" + c{d}.c", .{k});
        }
        text = text ++ "template Main() { signal input x; signal output z;\n";
        for (0..count) |k| text = text ++ std.fmt.comptimePrint("component c{d} = T{d}(); c{d}.a <== x;\n", .{ k, k, k });
        break :bytes text ++ "z <== " ++ sum ++ "; }\ncomponent main = Main();\n";
    };
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
    for ([_]@FieldType(api.CompileOptions, "optimization"){ .O0, .O1 }) |optimization| {
        var first = try circom.compileSources(testing.allocator, &.{src}, .{ .optimization = optimization }, null, null);
        defer first.deinit();
        var second = try circom.compileSources(testing.allocator, &.{src}, .{ .optimization = optimization }, null, null);
        defer second.deinit();
        try testing.expectEqualSlices(u8, first.value.r1cs, second.value.r1cs);
        try testing.expectEqualSlices(u8, first.value.sym, second.value.sym);
    }
}
