//! B20 signal tags: original fixtures captured from the pinned Circom v2.2.3 host oracle (`repeatability.json`),
//! run through the public pipeline with the registered handlers. Accepted cases must reproduce the golden `.r1cs`
//! and `.sym` bytes and the reference's template instance count (one instance per template, parameters and input
//! tag values); rejections must fail for the reference's reason. Tests need no reference binary.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const manifest = @import("manifest");
const witness_plan = @import("witness_plan");
const elaborate = @import("elaborate");

const testing = std.testing;

const Expect = enum {
    /// Accepted by the reference: byte-identical artifacts.
    exact,
    /// Rejected by the reference: `InvalidSource` with `code`, the reference stderr naming `diagnostic`.
    rejected,
};

/// `alone` is false for cases that also need the functions, arrays, sugar or buses lane, which run with every lane
/// registered.
const Base = struct { name: []const u8, expect: Expect, code: []const u8 = "", diagnostic: []const u8 = "", alone: bool = true };

const bases = [_]Base{
    .{ .name = "tags_anonymous", .expect = .exact, .alone = false },
    .{ .name = "tags_arrays", .expect = .exact, .alone = false },
    .{ .name = "tags_deferred_branches", .expect = .exact },
    .{ .name = "tags_deferred_inputs", .expect = .exact },
    .{ .name = "tags_main_loop", .expect = .exact, .alone = false },
    .{ .name = "tags_main_takeover", .expect = .exact, .alone = false },
    .{ .name = "tags_nested", .expect = .exact },
    .{ .name = "tags_propagation", .expect = .exact, .alone = false },
    .{ .name = "tags_specialization", .expect = .exact },
    .{ .name = "tags_valued", .expect = .exact, .alone = false },
    .{ .name = "tags_values_in_expressions", .expect = .exact, .alone = false },
    .{ .name = "tags_witness_loop", .expect = .exact, .alone = false },
    .{ .name = "tags_with_buses", .expect = .exact, .alone = false },
    .{ .name = "reject_tags_after_array", .expect = .rejected, .code = "invalid_tag_access_after_array", .diagnostic = "error[T2049]" },
    .{ .name = "reject_tags_after_init", .expect = .rejected, .code = "tag_after_init", .diagnostic = "tags cannot be assigned to a signal already initialized" },
    .{ .name = "reject_tags_dimensions", .expect = .rejected, .code = "assign_different_dimensions", .diagnostic = "error[T2061]", .alone = false },
    .{ .name = "reject_tags_input", .expect = .rejected, .code = "tag_input", .diagnostic = "this tag belongs to an input which already got a value" },
    .{ .name = "reject_tags_input_accessed", .expect = .rejected, .code = "input_tag_cannot_be_accessed_outside", .diagnostic = "error[T2048-C]" },
    .{ .name = "reject_tags_input_twice", .expect = .rejected, .code = "tag_input_twice", .diagnostic = "tags required by the input signal always have to have the same value" },
    .{ .name = "reject_tags_main_inputs", .expect = .rejected, .code = "main_component_with_tags", .diagnostic = "error[T2051]" },
    .{ .name = "reject_tags_main_unassigned", .expect = .rejected, .code = "unassigned_component_inputs", .diagnostic = "Component c is created but not all its inputs are initialized", .alone = false },
    .{ .name = "reject_tags_missing", .expect = .rejected, .code = "missing_tags", .diagnostic = "Missing tag: input signal in requires tag maxbit" },
    .{ .name = "reject_tags_missing_input_tags", .expect = .rejected, .code = "missing_inputs", .diagnostic = "not all its inputs with tags initialized" },
    // The reference rejects an unknown tag value in type analysis (T2062), which has no semantic code here;
    // elaboration rejects it for the same reason.
    .{ .name = "reject_tags_non_valid", .expect = .rejected, .code = "non_valid_tag_assignment", .diagnostic = "error[T2062]" },
    .{ .name = "reject_tags_not_found", .expect = .rejected, .code = "invalid_tag_access", .diagnostic = "error[T2048]" },
    .{ .name = "reject_tags_not_initialized", .expect = .rejected, .code = "tag_not_initialized", .diagnostic = "Tag value has not been previously initialized" },
    .{ .name = "reject_tags_output_modified", .expect = .rejected, .code = "output_tag_cannot_be_modified_outside", .diagnostic = "error[T2048-A]" },
    .{ .name = "reject_tags_signal_operator", .expect = .rejected, .code = "assign_non_signal_with_signal_operator", .diagnostic = "error[T2055]" },
    .{ .name = "reject_tags_twice", .expect = .rejected, .code = "tag_twice", .diagnostic = "this tag already got a value" },
    .{ .name = "reject_tags_unassigned", .expect = .rejected, .code = "unassigned_component_inputs", .diagnostic = "Component b is created but not all its inputs are initialized" },
    .{ .name = "reject_tags_unreachable", .expect = .rejected, .code = "unreachable_tags", .diagnostic = "error[T2049]" },
    .{ .name = "reject_tags_variable", .expect = .rejected, .code = "invalid_tag_access", .diagnostic = "error[T2048]" },
    .{ .name = "reject_tags_witness_missing", .expect = .rejected, .code = "missing_tags", .diagnostic = "Missing tag: input signal in requires tag binary" },
};

const Case = struct {
    id: []const u8,
    base: Base,
    optimization: @FieldType(api.CompileOptions, "optimization"),
    plan: []const u8,
    golden: []const u8,
    source: []const u8,
    captured_source: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn embed(comptime base: Base, comptime mode: []const u8) Case {
    const id = base.name ++ "_" ++ mode;
    const fixture = "fixtures/" ++ id ++ "/";
    const capture = "captures/" ++ id ++ "/";
    var case: Case = .{
        .id = id,
        .base = base,
        .optimization = if (std.mem.eql(u8, mode, "o0")) .O0 else .O1,
        .plan = @embedFile(fixture ++ "manifest.json"),
        .golden = @embedFile(capture ++ "manifest.json"),
        .source = @embedFile(fixture ++ "sources/main.circom"),
        .captured_source = @embedFile(capture ++ "sources/main.circom"),
        .stdout = @embedFile(capture ++ "capture/stdout"),
        .stderr = @embedFile(capture ++ "capture/stderr"),
    };
    if (base.expect != .rejected) {
        case.r1cs = @embedFile(capture ++ "out/main.r1cs");
        case.sym = @embedFile(capture ++ "out/main.sym");
    }
    return case;
}

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: [bases.len * 2]Case = undefined;
    for (bases, 0..) |base, index| {
        list[2 * index] = embed(base, "o0");
        list[2 * index + 1] = embed(base, "o1");
    }
    break :cases list;
};

const record_json = @embedFile("repeatability.json");

fn digest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

fn expectFile(record: manifest.File, bytes: []const u8) !void {
    try testing.expectEqualStrings(record.sha256, &digest(bytes));
    try testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

fn source(path: []const u8, bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(0), .path = path, .bytes = bytes };
}

/// The registered handlers of this lane alone, so these tests hold whatever the other lanes do.
fn tagsOnly() circom.Features {
    var features: circom.Features = .{};
    features.lowering.set(.tags, lane.lowering);
    features.semantic.set(.tags, lane.analysis);
    features.elaboration.set(.tags, lane.elaboration);
    return features;
}

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
    try testing.expect(lane.analysis.node != null and lane.elaboration.statement != null and lane.elaboration.expression != null);
}

test "fixtures and goldens match their plans, committed bytes and the repeatability record" {
    const record = try std.json.parseFromSlice(std.json.Value, testing.allocator, record_json, .{});
    defer record.deinit();
    const oracle = record.value.object.get("oracle_binary_sha256").?.string;
    try testing.expect(std.mem.startsWith(u8, oracle, "96b5c221"));
    const summaries = record.value.object.get("cases").?.array.items;
    try testing.expectEqual(cases.len, summaries.len);
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan = try manifest.parse(testing.allocator, case.plan);
        defer plan.deinit();
        try testing.expectEqualStrings(case.id, plan.value.case_id);
        try testing.expect(plan.value.capture == null);
        try testing.expectEqualStrings(oracle, plan.value.oracle.binary_sha256);
        try testing.expectEqual(@as(manifest.Classification, if (case.base.expect == .rejected) .rejected else .accepted), plan.value.expected);
        try testing.expectEqual(@as(usize, 1), plan.value.sources.len);
        try expectFile(plan.value.sources[0].file, case.source);
        try testing.expectEqualStrings(case.source, case.captured_source);

        const golden = try manifest.parse(testing.allocator, case.golden);
        defer golden.deinit();
        const capture = golden.value.capture.?;
        try testing.expectEqual(plan.value.expected, capture.classification);
        try testing.expectEqual(@as(u32, 0), capture.repetition);
        try expectFile(capture.stdout, case.stdout);
        try expectFile(capture.stderr, case.stderr);
        if (case.base.expect == .rejected) {
            try testing.expectEqual(@as(?i32, 1), capture.exit_code);
            try testing.expectEqual(@as(usize, 0), capture.artifacts.len);
            try testing.expect(std.mem.indexOf(u8, case.stderr, case.base.diagnostic) != null);
        } else {
            try testing.expectEqual(@as(usize, 0), case.stderr.len);
            try testing.expectEqual(@as(usize, 2), capture.artifacts.len);
            try expectFile(capture.artifacts[0].file, case.r1cs);
            try expectFile(capture.artifacts[1].file, case.sym);
        }

        const summary = for (summaries) |item| {
            if (std.mem.eql(u8, item.object.get("case_id").?.string, case.id)) break item.object;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings(@tagName(capture.classification), summary.get("classification").?.string);
        try testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        try testing.expect(summary.get("runs").?.integer >= 3);
        try testing.expectEqualStrings(capture.stdout.sha256, summary.get("stdout_sha256").?.string);
        try testing.expectEqualStrings(capture.stderr.sha256, summary.get("stderr_sha256").?.string);
        if (case.base.expect == .rejected) {
            try testing.expect(summary.get("r1cs_sha256").? == .null and summary.get("sym_sha256").? == .null);
        } else {
            try testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        }
    }
}

fn expectBytes(case: Case, kind: []const u8, expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    std.debug.print("{s}: {s} differs ({d} expected bytes, {d} actual)\n", .{ case.id, kind, expected.len, actual.len });
    return error.TestUnexpectedResult;
}

test "reference fixtures: exact artifacts and the reference's rejections" {
    const registered = circom.registered_features;
    const alone = tagsOnly();
    for (cases) |case| {
        for ([_]*const circom.Features{ &registered, &alone }) |features| {
            if (features == &alone and !case.base.alone) continue;
            var report: circom.Report = .{};
            const result = circom.compileSourcesWith(testing.allocator, &.{source("sources/main.circom", case.source)}, .{ .optimization = case.optimization }, null, &report, features);
            switch (case.base.expect) {
                .exact => {
                    var compiled = result catch |err| {
                        std.debug.print("{s}: {t} at {t}/{s}: {s} {s}\n", .{ case.id, err, report.stage, report.code, report.message, report.location() });
                        return err;
                    };
                    defer compiled.deinit();
                    try expectBytes(case, "r1cs", case.r1cs, compiled.value.r1cs);
                    try expectBytes(case, "sym", case.sym, compiled.value.sym);
                },
                .rejected => {
                    if (result) |compiled| {
                        var owned = compiled;
                        owned.deinit();
                        std.debug.print("{s}: accepted\n", .{case.id});
                        return error.TestUnexpectedResult;
                    } else |err| {
                        errdefer std.debug.print("{s}: {t} at {t}/{s}: {s}\n", .{ case.id, err, report.stage, report.code, report.message });
                        try testing.expectEqual(error.InvalidSource, err);
                        try testing.expectEqualStrings(case.base.code, report.code);
                        try testing.expect(report.message.len > 0 and report.location().len > 0);
                    }
                },
            }
        }
    }
}

/// The `template instances` count the reference prints on stdout.
fn instances(stdout: []const u8) !usize {
    const label = "template instances";
    const start = std.mem.indexOf(u8, stdout, label) orelse return error.TestUnexpectedResult;
    // The label is colored; the count follows the colon.
    var position = (std.mem.indexOfScalarPos(u8, stdout, start, ':') orelse return error.TestUnexpectedResult) + 1;
    while (position < stdout.len and stdout[position] == ' ') position += 1;
    var end = position;
    while (end < stdout.len and std.ascii.isDigit(stdout[end])) end += 1;
    return std.fmt.parseInt(usize, stdout[position..end], 10);
}

test "accepted fixtures specialize like the reference and elaborate to valid witness plans" {
    for (cases) |case| {
        if (case.base.expect != .exact or case.optimization != .O0) continue;
        errdefer std.debug.print("case {s}\n", .{case.id});
        const src = source("sources/main.circom", case.source);
        var first = try circom.elaborateSourcesWith(testing.allocator, &.{src}, null, &circom.registered_features);
        defer first.deinit();
        try testing.expectEqual(try instances(case.stdout), first.value.witness.bodies.len);
        var rejection: api.witness.Rejection = undefined;
        witness_plan.validate(testing.allocator, first.value.witness, &rejection) catch |err| {
            std.debug.print("witness plan rejected: {any}\n", .{rejection});
            return err;
        };
        // The same instances in the same order on every run.
        var second = try circom.elaborateSourcesWith(testing.allocator, &.{src}, null, &circom.registered_features);
        defer second.deinit();
        try testing.expectEqual(first.value.witness.bodies.len, second.value.witness.bodies.len);
        for (first.value.witness.bodies, second.value.witness.bodies) |a, b| {
            try testing.expectEqualStrings(a.name, b.name);
            try testing.expectEqual(a.signals.len, b.signals.len);
        }
    }
}

test "tag forms the lane cannot follow fail closed" {
    const header =
        \\template Src(n) { signal input a; signal output {maxbit} o; o.maxbit = n; o <== a + n; }
        \\template Bound() { signal input {maxbit} in; signal output {maxbit} out; out.maxbit = in.maxbit + 1; out <== in * in.maxbit; }
        \\
    ;
    const sources = [_][]const u8{
        // A '<==' write in a loop body without braces is the arrays lane's, before this one.
        header ++ "template Copy() { signal input {maxbit} in[2]; signal output {maxbit} out[2]; for (var i = 0; i < 2; i++) out[i] <== in[i]; }\n" ++
            "template M() { signal input x; signal output o; component s = Src(3); s.a <== x; component c = Copy(); c.in[0] <== s.o; c.in[1] <== s.o; o <== c.out[0] * c.out.maxbit; } component main = M();",
        // A component with tagged inputs created inside main's loop, with no later statement of main that lets
        // the lane check its inputs at the end of main.
        header ++ "template M() { signal input x[2]; component s[2]; component c[2]; for (var i = 0; i < 2; i++) { s[i] = Src(i + 2); s[i].a <== x[i]; c[i] = Bound(); c[i].in <== s[i].o; } } component main = M();",
    };
    for (sources) |bytes| {
        errdefer std.debug.print("source {s}\n", .{bytes});
        var report: circom.Report = .{};
        try testing.expectError(error.UnsupportedFeature, circom.compileSources(testing.allocator, &.{source("main.circom", bytes)}, .{}, null, &report));
        try testing.expectEqualStrings("unsupported_feature", report.code);
    }
}

test "the tag state API follows perform_tag_propagation, compute_propagated_tags and the tag T3001 reports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var report: elaborate.Report = undefined;
    var ex: elaborate.Executor = .{
        .scratch = arena.allocator(),
        .program = .{ .sources = &.{}, .names = &.{ "max", "bin", "extra" }, .nodes = &.{}, .roots = &.{} },
        .report = &report,
    };
    const max: api.NameId = @fromBackingInt(0);
    const bin: api.NameId = @fromBackingInt(1);
    const extra: api.NameId = @fromBackingInt(2);
    const at: api.Span = .{ .source = @fromBackingInt(0), .start = 0, .end = 0 };

    // An output of two cells declaring `max` and `bin`, sorted by spelling.
    const out = try lane.declareTags(&ex, &.{ max, bin }, 2, false, &.{});
    try testing.expectEqual(bin, out.tags.items[0].name);
    try lane.writeTagValue(&ex, out, max, .{ .number = 7 }, false, false, at);
    try testing.expectError(error.InvalidSource, lane.writeTagValue(&ex, out, max, .{ .number = 8 }, false, false, at));
    try testing.expectEqual(elaborate.Code.tag_twice, report.code);
    try testing.expectError(error.InvalidSource, lane.writeTagValue(&ex, out, bin, .non_quadratic, false, false, at));
    try testing.expectEqual(elaborate.Code.non_valid_tag_assignment, report.code);

    // The first cell carries `bin` = 1 and an extra tag: `bin` takes the value, `max` keeps the user's, and the
    // extra tag is added. Until the second cell lands only the user's value is readable.
    try lane.assignTags(&ex, out, &.{ .{ .name = bin, .value = 1 }, .{ .name = extra, .value = null } }, 1);
    try testing.expectEqual(@as(u256, 7), try lane.tagValue(&ex, out, max, at));
    try testing.expectError(error.InvalidSource, lane.tagValue(&ex, out, bin, at));
    try testing.expectEqual(elaborate.Code.tag_not_initialized, report.code);
    const partial = try lane.carriedTags(&ex, out);
    try testing.expectEqual(@as(usize, 2), partial.len);
    try testing.expectEqual(@as(?u256, null), partial[0].value);
    try testing.expectError(error.InvalidSource, lane.writeTagValue(&ex, out, bin, .{ .number = 1 }, false, false, at));
    try testing.expectEqual(elaborate.Code.tag_after_init, report.code);

    // The second cell carries `bin` = 2: a different value clears `bin`, and the extra tag, missing, goes.
    try lane.assignTags(&ex, out, &.{.{ .name = bin, .value = 2 }}, 1);
    const complete = try lane.carriedTags(&ex, out);
    try testing.expectEqual(@as(usize, 2), complete.len);
    try testing.expectEqual(bin, complete[0].name);
    try testing.expectEqual(@as(?u256, null), complete[0].value);
    try testing.expectEqual(@as(?u256, 7), complete[1].value);

    // An input starts complete with its instance's values and never takes a tag value.
    const input = try lane.declareTags(&ex, &.{max}, 3, true, &.{.{ .name = max, .value = 4 }});
    try testing.expectEqual(@as(u256, 4), try lane.tagValue(&ex, input, max, at));
    try testing.expectError(error.InvalidSource, lane.writeTagValue(&ex, input, max, .{ .number = 1 }, true, false, at));
    try testing.expectEqual(elaborate.Code.tag_input, report.code);
    try testing.expectError(error.InvalidSource, lane.writeTagValue(&ex, out, max, .{ .number = 1 }, false, true, at));
    try testing.expectEqual(elaborate.Code.tag_assignment_in_unknown, report.code);
}

test "a program without tags never reaches the lane's state" {
    const bytes = "template T() { signal input a; signal output o; o <== a * a; } component main = T();";
    var with = try circom.compileSources(testing.allocator, &.{source("main.circom", bytes)}, .{}, null, null);
    defer with.deinit();
    const none: circom.Features = .{};
    var without = try circom.compileSourcesWith(testing.allocator, &.{source("main.circom", bytes)}, .{}, null, null, &none);
    defer without.deinit();
    try testing.expectEqualSlices(u8, without.value.r1cs, with.value.r1cs);
    try testing.expectEqualSlices(u8, without.value.sym, with.value.sym);
}
