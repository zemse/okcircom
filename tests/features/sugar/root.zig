//! B18 syntax sugar: lowering equivalences against hand-desugared core programs, malformed sugar rejections
//! and the `_` handlers through the stage adapters.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

const testing = std.testing;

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
