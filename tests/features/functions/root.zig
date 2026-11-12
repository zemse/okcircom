//! B16 functions lane: functions, `return`, `while` and `for` through the registered pipeline, their
//! witness code and their failure bounds.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const semantic = @import("semantic");
const elaborate = @import("elaborate");
const witness_plan = @import("witness_plan");

const testing = std.testing;
const ir = api.witness;

fn source(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
}

/// A pass-through lowering that keeps a copy of the parsed program, so a test can run the semantic and
/// elaboration stages itself and inspect the witness plan.
const Capture = struct {
    arena: std.heap.ArenaAllocator,
    program: ?api.Program = null,

    fn lower(context: ?*anyopaque, _: std.mem.Allocator, program: api.Program, _: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        self.program = try semantic.copyProgram(self.arena.allocator(), program);
        return null;
    }
};

/// Elaborates `bytes` with the registered handlers and validates its witness plan.
fn plan(bytes: []const u8) !api.Owned(api.Elaborated) {
    var capture: Capture = .{ .arena = .init(testing.allocator) };
    defer capture.arena.deinit();
    var features = circom.registered_features;
    features.lowering.set(.buses, .{ .context = &capture, .lowerFn = Capture.lower });
    var compiled = try circom.compileSourcesWith(testing.allocator, &.{source(bytes)}, .{}, null, null, &features);
    compiled.deinit();
    var typed = try semantic.analyzeWith(testing.allocator, capture.program.?, null, &features.semantic);
    defer typed.deinit();
    var elaborated = try elaborate.elaborateWith(testing.allocator, typed.value, null, &features.elaboration);
    errdefer elaborated.deinit();
    var rejection: ir.Rejection = undefined;
    witness_plan.validate(testing.allocator, elaborated.value.witness, &rejection) catch |err| {
        std.debug.print("plan rejected: {any}\n", .{rejection});
        return err;
    };
    return elaborated;
}

fn count(blocks: []const []const ir.Instruction, tag: std.meta.Tag(ir.Instruction)) usize {
    var total: usize = 0;
    for (blocks) |block| for (block) |instruction| {
        total += @intFromBool(instruction == tag);
    };
    return total;
}

fn expectSame(with_lane: []const u8, without: []const u8) !void {
    var expected = try circom.compileSources(testing.allocator, &.{source(without)}, .{}, null, null);
    defer expected.deinit();
    var actual = try circom.compileSources(testing.allocator, &.{source(with_lane)}, .{}, null, null);
    defer actual.deinit();
    try testing.expectEqualSlices(u8, expected.value.r1cs, actual.value.r1cs);
    try testing.expectEqualSlices(u8, expected.value.sym, actual.value.sym);
}

test "lane is registered as implemented" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
    try testing.expect(lane.analysis.definition != null and lane.analysis.node != null);
    try testing.expect(lane.elaboration.definition != null and lane.elaboration.statement != null and lane.elaboration.expression != null);
    try testing.expect(lane.lowering.lowerFn == null);
}

test "loops and known calls produce the unrolled core circuit" {
    try expectSame(
        "function f(x) { return x * 2; } template T() { signal input a; signal output o[3]; for (var i = 0; i < 3; i++) { o[i] <== a * f(i); } } component main = T();",
        "template T() { signal input a; signal output o[3]; o[0] <== a * 0; o[1] <== a * 2; o[2] <== a * 4; } component main = T();",
    );
    try expectSame(
        "template T() { signal input a; signal output o; var i = 3; var s = 0; while (i > 0) { s += i; i--; } o <== a * s; } component main = T();",
        "template T() { signal input a; signal output o; o <== a * 6; } component main = T();",
    );
    try expectSame(
        "function sq(x) { return x * x; } template T() { signal input a; signal output o; o <== sq(a + 1); } component main = T();",
        "template T() { signal input a; signal output o; o <== (a + 1) * (a + 1); } component main = T();",
    );
}

test "a known call folds to constants and needs no witness function" {
    var elaborated = try plan("function f(n) { var r = 1; for (var i = 0; i < n; i++) r *= 2; return r; } template T() { signal input a; signal output o; o <== a * f(5); } component main = T();");
    defer elaborated.deinit();
    try testing.expectEqual(@as(usize, 0), elaborated.value.witness.functions.len);
    for (elaborated.value.witness.bodies) |body| try testing.expectEqual(@as(usize, 0), count(body.blocks, .call));
}

test "an unknown call reaches a witness function and an unknown loop becomes a witness loop" {
    var elaborated = try plan(
        \\function root(n) { if (n == 0) return 0; var r = 0; while (r * r < n) { r++; } return r; }
        \\template T() { signal input a; signal output o; var i = 0; var s = 1; while (i < a) { s *= 3; i++; } o <-- root(a) + s; o * o === a; }
        \\component main = T();
    );
    defer elaborated.deinit();
    const witness = elaborated.value.witness;
    try testing.expectEqual(@as(usize, 1), witness.functions.len);
    const function = witness.functions[0];
    try testing.expectEqualStrings("root", function.name);
    try testing.expectEqual(@as(u32, 1), function.parameters);
    try testing.expectEqual(@as(u32, 1), function.results);
    try testing.expectEqual(@as(usize, 1), count(function.blocks, .loop));
    try testing.expectEqual(@as(usize, 2), count(function.blocks, .@"return"));
    const main = witness.bodies[witness.instances[witness.main.index()].body.index()];
    try testing.expectEqual(@as(usize, 1), count(main.blocks, .call));
    try testing.expectEqual(@as(usize, 1), count(main.blocks, .loop));
}

test "witness-only recursion reaches one generalized function" {
    var elaborated = try plan(
        \\function steps(x, n) { if (x == 0) return n; return steps(x - 1, n + 1); }
        \\template T() { signal input a; signal output o; o <-- steps(a, 0); o * a === a; }
        \\component main = T();
    );
    defer elaborated.deinit();
    const functions = elaborated.value.witness.functions;
    try testing.expectEqual(@as(usize, 2), functions.len);
    // The generalized specialization calls itself.
    var recursive = false;
    for (functions, 0..) |function, index| for (function.blocks) |block| for (block) |instruction| {
        if (instruction == .call and instruction.call.function.index() == index) recursive = true;
    };
    try testing.expect(recursive);
}

test "nonterminating loops and recursion fail on their bounds" {
    var report: circom.Report = .{};
    const previous = lane.setIterationLimit(1000);
    defer _ = lane.setIterationLimit(previous);
    try testing.expectEqual(lane.max_iterations, previous);
    try testing.expectError(error.CapacityExceeded, circom.compileSources(testing.allocator, &.{source(
        "template T() { signal input a; signal output o; var i = 0; while (1) { i++; } o <== a; } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqual(api.Stage.elaborate, report.stage);
    try testing.expectEqualStrings("capacity", report.code);
    try testing.expectError(error.CapacityExceeded, circom.compileSources(testing.allocator, &.{source(
        "function f(x) { if (x == 0) return 0; return f(x + 1); } template T() { signal input a; signal output o; o <== a * f(1); } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("capacity", report.code);
    // Without a base case the reference cannot type the function at all (T2004).
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &.{source(
        "function f(x) { return f(x + 1); } template T() { signal input a; signal output o; o <== a * f(1); } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("uninitialized_symbol_in_expression", report.code);
}

test "static rejections report the reference stage" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "function f(x) { signal s; return x; } template T() { signal input a; signal output o; o <== f(a); } component main = T();", "non_existent_symbol" },
        .{ "function f(x) { if (x > 0) { return 1; } } template T() { signal output o; o <== f(1); } component main = T();", "template_with_return_statement" },
        .{ "function f(x) { return x; } function f(y) { return y; } template T() { signal output o; o <== f(1); } component main = T();", "same_symbol_declared_twice" },
        .{ "function T(x) { return x; } template T() { signal output o; o <== 1; } component main = T();", "same_symbol_declared_twice" },
        .{ "template T() { signal input a; signal output o; for (var i = 0; i < a; i++) { o <== a; } } component main = T();", "unreachable_constraints" },
        .{ "template T() { signal input a; signal output o; var i = 0; while (i < 2) { component c; i++; } o <== a; } component main = T();", "unreachable_signals" },
        .{ "template T() { signal input a; signal output o; var v[2]; while (v) { } o <== a; } component main = T();", "must_be_single_arithmetic" },
        .{ "function f(x) { return x; } template T() { signal output o; o <== f(1, 2); } component main = T();", "function_wrong_number_of_arguments" },
        .{ "function f(x) { return x + g(x); } template T() { signal output o; o <== f(1); } component main = T();", "non_existent_symbol" },
    };
    for (cases) |case| {
        const bytes, const code = case;
        errdefer std.debug.print("case {s}\n", .{bytes});
        var report: circom.Report = .{};
        const result = circom.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report);
        try testing.expectError(error.InvalidSource, result);
        try testing.expectEqualStrings(code, report.code);
    }
}

test "a return in a template is rejected before typing" {
    var report: circom.Report = .{};
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &.{source(
        "template T() { signal output o; var i = 0; while (i < 1) { return 1; } o <== 1; } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("template_with_return_statement", report.code);
}
