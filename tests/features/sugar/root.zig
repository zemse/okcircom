//! B18 syntax sugar: reference fixtures captured from the pinned Circom v2.2.3 host oracle (`repeatability.json`),
//! lowering equivalences against hand-desugared core programs, and the `_` handlers through the stage adapters.
//! Accepted scalar cases must reproduce the golden `.r1cs` and `.sym` bytes; rejections must fail for the
//! reference's reason; cases needing arrays or loops wait for B19 and may only match exactly or fail closed.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const manifest = @import("manifest");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

const testing = std.testing;

const Expect = enum {
    /// Scalar, loop-free and accepted by the reference: byte-identical artifacts.
    exact,
    /// Rejected by the reference: `InvalidSource` with `code`, the reference stderr naming `diagnostic`.
    rejected,
    /// Needs arrays (B17) or loops (B16) as well; exact acceptance belongs to B19.
    waiting,
};

const Base = struct { name: []const u8, expect: Expect, code: []const u8 = "", diagnostic: []const u8 = "" };

const bases = [_]Base{
    .{ .name = "anonymous_positional", .expect = .exact },
    .{ .name = "anonymous_named", .expect = .exact },
    .{ .name = "anonymous_statement", .expect = .exact },
    .{ .name = "tuples", .expect = .exact },
    .{ .name = "parallel", .expect = .exact },
    .{ .name = "underscore", .expect = .exact },
    .{ .name = "reject_anonymous_main", .expect = .rejected, .code = "lowering", .diagnostic = "The main component cannot contain an anonymous call" },
    .{ .name = "reject_anonymous_input_count", .expect = .rejected, .code = "lowering", .diagnostic = "The number of template input signals must coincide with the number of input parameters" },
    .{ .name = "reject_anonymous_operator", .expect = .rejected, .code = "lowering", .diagnostic = "Anonymous components only admit the use of the operator <==" },
    .{ .name = "reject_anonymous_unknown_input", .expect = .rejected, .code = "lowering", .diagnostic = "does not have an input signal named z" },
    .{ .name = "reject_anonymous_unknown_template", .expect = .rejected, .code = "lowering", .diagnostic = "The template Missing does not exist" },
    .{ .name = "reject_anonymous_operation", .expect = .rejected, .code = "lowering", .diagnostic = "An anonymous component cannot be used in the middle of an operation" },
    .{ .name = "reject_anonymous_witness", .expect = .rejected, .code = "lowering", .diagnostic = "Anonymous components only admit the use of the operator <==" },
    .{ .name = "reject_anonymous_statement_output", .expect = .rejected, .code = "lowering", .diagnostic = "This expression must be a tuple or an anonymous component" },
    .{ .name = "reject_anonymous_constraint", .expect = .rejected, .code = "lowering", .diagnostic = "An anonymous component cannot be used with operator ===" },
    .{ .name = "reject_anonymous_condition", .expect = .rejected, .code = "lowering", .diagnostic = "An anonymous component cannot be used inside a condition" },
    .{ .name = "reject_anonymous_function", .expect = .rejected, .code = "lowering", .diagnostic = "Functions cannot contain calls to anonymous templates" },
    .{ .name = "reject_tuple_count", .expect = .rejected, .code = "lowering", .diagnostic = "The number of elements in both tuples does not coincide" },
    .{ .name = "reject_tuple_value", .expect = .rejected, .code = "lowering", .diagnostic = "This expression must be a tuple or an anonymous component" },
    .{ .name = "reject_tuple_substitution", .expect = .rejected, .code = "lowering", .diagnostic = "Left-side of the statement is not a tuple" },
    .{ .name = "reject_tuple_operation", .expect = .rejected, .code = "lowering", .diagnostic = "A tuple cannot be used in the middle of an operation" },
    .{ .name = "reject_tuple_element", .expect = .rejected, .code = "lowering", .diagnostic = "The elements of the receiving tuple must be signals or variables." },
    .{ .name = "reject_tuple_target", .expect = .rejected, .code = "lowering", .diagnostic = "This expression must be a tuple, a component, a signal or a variable" },
    .{ .name = "reject_parallel_main", .expect = .rejected, .code = "lowering", .diagnostic = "the main component should be a template" },
    .{ .name = "reject_underscore_component", .expect = .rejected, .code = "must_be_arithmetic", .diagnostic = "error[T2047]" },
    .{ .name = "waiting_anonymous_arrays", .expect = .waiting },
    .{ .name = "waiting_anonymous_loop", .expect = .waiting },
    .{ .name = "waiting_tuple_arrays", .expect = .waiting },
};

const File = struct { path: []const u8, bytes: []const u8 };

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
fn sugarOnly() circom.Features {
    var features: circom.Features = .{};
    features.lowering.set(.sugar, lane.lowering);
    features.semantic.set(.sugar, lane.analysis);
    features.elaboration.set(.sugar, lane.elaboration);
    return features;
}

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
    try testing.expect(lane.lowering.lowerFn != null and lane.analysis.node != null and lane.elaboration.statement != null);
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

test "reference fixtures: exact artifacts, the reference's rejections, and waiting cases exact or closed" {
    const registered = circom.registered_features;
    const alone = sugarOnly();
    for (cases) |case| {
        for ([_]*const circom.Features{ &registered, &alone }) |features| {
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
                .waiting => {
                    if (result) |compiled| {
                        var owned = compiled;
                        defer owned.deinit();
                        try expectBytes(case, "r1cs", case.r1cs, owned.value.r1cs);
                        try expectBytes(case, "sym", case.sym, owned.value.sym);
                    } else |err| {
                        errdefer std.debug.print("{s}: {t} at {t}/{s}: {s}\n", .{ case.id, err, report.stage, report.code, report.message });
                        try testing.expectEqual(error.UnsupportedFeature, err);
                    }
                },
            }
        }
    }
}

const no_features: circom.Features = .{};

/// Compiles `sugar` with this lane alone and `plain` with no feature handlers; both must give the same bytes.
fn expectLowersTo(sugar: []const u8, plain: []const u8) !void {
    const features = sugarOnly();
    for ([_]@FieldType(api.CompileOptions, "optimization"){ .O0, .O1 }) |optimization| {
        var report: circom.Report = .{};
        var expected = circom.compileSourcesWith(testing.allocator, &.{source("main.circom", plain)}, .{ .optimization = optimization }, null, &report, &no_features) catch |err| {
            std.debug.print("plain: {t} at {t}/{s}: {s} {s}\n", .{ err, report.stage, report.code, report.message, report.location() });
            return err;
        };
        defer expected.deinit();
        var actual = circom.compileSourcesWith(testing.allocator, &.{source("main.circom", sugar)}, .{ .optimization = optimization }, null, &report, &features) catch |err| {
            std.debug.print("sugar: {t} at {t}/{s}: {s} {s}\n", .{ err, report.stage, report.code, report.message, report.location() });
            return err;
        };
        defer actual.deinit();
        try testing.expectEqualSlices(u8, expected.value.r1cs, actual.value.r1cs);
        try testing.expectEqualSlices(u8, expected.value.sym, actual.value.sym);
    }
}

test "anonymous components lower to hoisted components named by line and byte offset, inputs in name order" {
    try expectLowersTo(
        \\template A() { signal input y; signal input x; signal output o; o <== x * y + y; }
        \\template T() {
        \\    signal input a;
        \\    signal input b;
        \\    signal output o;
        \\    o <== A()(a, A()(b, a));
        \\}
        \\component main = T();
    ,
        \\template A() { signal input y; signal input x; signal output o; o <== x * y + y; }
        \\template T() {
        \\    component A_6_169; component A_6_176;
        \\    signal input a;
        \\    signal input b;
        \\    signal output o;
        \\    A_6_169 = A(); A_6_176 = A(); A_6_176.x <== a; A_6_176.y <== b; A_6_169.x <== A_6_176.o; A_6_169.y <== a;
        \\    o <== A_6_169.o;
        \\}
        \\component main = T();
    );
}

test "outputs become tuples, multiple substitutions single ones, and '_' adds nothing" {
    try expectLowersTo(
        \\template P() { signal input b; signal input a; signal output hi; signal output lo; hi <== a * b; lo <== a - b; }
        \\template T() {
        \\    signal input a;
        \\    signal output x;
        \\    signal output y;
        \\    (x, _) <== P()(b <== a, a <== 3);
        \\    var (p, q) = (2, 5);
        \\    ((y), _) <== (a * p + q, a * a);
        \\    _ <== a * a;
        \\}
        \\component main = T();
    ,
        \\template P() { signal input b; signal input a; signal output hi; signal output lo; hi <== a * b; lo <== a - b; }
        \\template T() {
        \\    component P_6_205;
        \\    signal input a;
        \\    signal output x;
        \\    signal output y;
        \\    P_6_205 = P(); P_6_205.a <== 3; P_6_205.b <== a;
        \\    x <== P_6_205.hi;
        \\    var p; var q; p = 2; q = 5;
        \\    y <== a * p + q;
        \\}
        \\component main = T();
    );
}

test "parallel templates, calls and anonymous components lower to their plain forms" {
    try expectLowersTo(
        \\template parallel S() { signal input in; signal output out; out <== in * in; }
        \\template T() { signal input a; signal output o; component s = parallel S(); s.in <== a; o <== parallel S()(s.out); }
        \\component main = T();
    ,
        \\template S() { signal input in; signal output out; out <== in * in; }
        \\template T() { component S_2_182; signal input a; signal output o; component s = S(); s.in <== a; S_2_182 = S(); S_2_182.in <== s.out; o <== S_2_182.out; }
        \\component main = T();
    );
}

fn expectRejected(bytes: []const u8, expected: anyerror, code: []const u8, message: []const u8) !void {
    const features = sugarOnly();
    var report: circom.Report = .{};
    try testing.expectError(expected, circom.compileSourcesWith(testing.allocator, &.{source("main.circom", bytes)}, .{}, null, &report, &features));
    try testing.expectEqualStrings(code, report.code);
    try testing.expectEqual(api.Stage.semantic, report.stage);
    try testing.expectEqualStrings(message, report.message);
}

test "malformed sugar is rejected at its span; anonymous components in loops fail closed" {
    const header = "template A() { signal input x; signal output o; o <== x; } template N() { signal input x; x === 1; }\n";
    try expectRejected(header ++ "template T() { signal input a; (a, _, _) <== (1, 2); } component main = T();", error.InvalidSource, "lowering", "The number of elements in both tuples does not coincide");
    try expectRejected(header ++ "template T() { signal input a; A()(a); } component main = T();", error.InvalidSource, "lowering", "This expression must be a tuple or an anonymous component");
    try expectRejected(header ++ "template T() { signal input a; signal output o; o <== N()(a); } component main = T();", error.InvalidSource, "lowering", "Left-side of the statement is not a tuple");
    try expectRejected(header ++ "template T() { signal input a; signal output o; o <== A()(y <== a); } component main = T();", error.InvalidSource, "lowering", "The template does not have an input signal with this name");
    try expectRejected(header ++ "template T() { signal input a; signal output o; o <== A()(a, a); } component main = T();", error.InvalidSource, "lowering", "The number of template input signals must coincide with the number of input parameters ");
    try expectRejected(header ++ "template T() { signal input a; signal output o; log(A()(a)); o <== a; } component main = T();", error.InvalidSource, "lowering", "An anonymous component cannot be used inside a log");
    try expectRejected(header ++ "template T() { signal input a; signal output o; o <== a; assert((a, a)); } component main = T();", error.InvalidSource, "lowering", "A tuple cannot be used in a return ");
    try expectRejected(header ++ "template T() { signal input a; signal output o; var i = 0; while (i < 1) { o <== A()(a); i++; } } component main = T();", error.UnsupportedFeature, "lowering", "anonymous components inside loops are not supported");
}

test "a program without sugar is left unchanged" {
    const plain: api.Program = .{ .sources = &.{}, .names = &.{}, .nodes = &.{}, .roots = &.{} };
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try testing.expect(try lane.lowering.lowerFn.?(null, testing.allocator, plain, &diagnostic) == null);
}

// `template T() { signal input a; _ <== a; } component main = T();` without the lowering: the handlers alone
// carry `_` through `semantic.analyzeWith` and `elaborate.elaborateWith`.
test "the '_' handlers carry an underscore substitution through analysis and elaboration" {
    const bytes = "template T() { signal input a; _ <== a; } component main = T();";
    const src = source("main.circom", bytes);
    const at = struct {
        fn span(start: u32, end: u32) api.Span {
            return .{ .source = @fromBackingInt(0), .start = start, .end = end };
        }
    }.span;
    const T: api.NameId = @fromBackingInt(0);
    const a: api.NameId = @fromBackingInt(1);
    const node = struct {
        fn id(index: u32) api.NodeId {
            return @fromBackingInt(index);
        }
    }.id;
    const nodes = [_]api.Node{
        .{ .span = at(15, 30), .data = .{ .declaration = .{ .kind = .signal_input, .name = a, .dimensions = &.{}, .initializer = null } } },
        .{ .span = at(31, 32), .data = .underscore },
        .{ .span = at(37, 38), .data = .{ .name = a } },
        .{ .span = at(31, 38), .data = .{ .assignment = .{ .kind = .constrain_left, .target = node(1), .value = node(2) } } },
        .{ .span = at(13, 41), .data = .{ .block = &.{ node(0), node(3) } } },
        .{ .span = at(0, 41), .data = .{ .template = .{ .name = T, .parameters = &.{}, .body = node(4) } } },
        .{ .span = at(59, 60), .data = .{ .name = T } },
        .{ .span = at(59, 62), .data = .{ .call = .{ .callee = node(6), .arguments = &.{} } } },
        .{ .span = at(42, 63), .data = .{ .main = .{ .public_inputs = &.{}, .initializer = node(7) } } },
    };
    const program: api.Program = .{ .sources = &.{src}, .names = &.{ "T", "a" }, .nodes = &nodes, .roots = &.{ node(5), node(8) } };

    var checked: semantic.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try testing.expectError(error.UnsupportedFeature, semantic.analyzeWith(testing.allocator, program, &checked, &semantic.no_extensions));
    try testing.expectEqual(semantic.Code.unsupported_feature, checked.code);

    var analyses = semantic.no_extensions;
    analyses.set(.sugar, lane.analysis);
    var typed = try semantic.analyzeWith(testing.allocator, program, &checked, &analyses);
    defer typed.deinit();
    var executions = elaborate.no_extensions;
    executions.set(.sugar, lane.elaboration);
    var executed: elaborate.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var elaborated = try elaborate.elaborateWith(testing.allocator, typed.value, &executed, &executions);
    defer elaborated.deinit();
    // One input and no constraint: `_ <== a` only reads `a`.
    try testing.expectEqual(@as(usize, 0), elaborated.value.circuit.constraints.len);
}
