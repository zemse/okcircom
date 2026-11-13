//! B15 feature dispatch: `compileSourcesWith` routes lowering, every semantic walk and elaboration through
//! injected lane handlers, and the registered (declining) handlers keep feature constructs unsupported.
//! The handlers here are test adapters, not feature semantics.
const std = @import("std");
const api = @import("api");
const core = @import("circom");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

const testing = std.testing;

fn source(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
}

/// Whether `id` is a call of the zero-argument name `one`, which no template defines.
fn callsOne(program: api.Program, id: api.NodeId) bool {
    const node = program.nodes[id.index()];
    if (node.data != .call or node.data.call.arguments.len != 0) return false;
    const callee = program.nodes[node.data.call.callee.index()];
    return callee.data == .name and std.mem.eql(u8, program.names[callee.data.name.index()], "one");
}

/// A stand-in functions lane: `one()` is the constant 1 in every semantic walk and in elaboration.
const One = struct {
    offered: usize = 0,

    fn node(context: ?*anyopaque, analyzer: *semantic.Analyzer, visit: semantic.Visit, id: api.NodeId) api.Failure!?semantic.Outcome {
        const self: *One = @ptrCast(@alignCast(context.?));
        self.offered += 1;
        if (!callsOne(analyzer.program, id)) return null;
        return switch (visit) {
            .shape, .symbols, .uses => .none,
            .inference => .{ .template = null },
            .types => .{ .folded = .{ .arithmetic = 0 } },
            .tag => .{ .knownness = .known },
            .unknown_index => .{ .flag = false },
            .constant => .{ .constant = null },
            .wires, .returns, .infer, .apply_inference, .knownness, .execution => null,
        };
    }

    fn expression(_: ?*anyopaque, executor: *elaborate.Executor, frame: *elaborate.Frame, id: api.NodeId) api.Failure!?elaborate.Value {
        if (!callsOne(executor.program, id)) return null;
        return try executor.scalar(.{ .number = 1 }, try executor.constant(frame, 1));
    }
};

test "registered feature handlers decline and feature constructs fail closed" {
    const cases = [_][]const u8{
        "template T() { signal input {binary} a; signal output o; o <== a; } component main = T();",
    };
    for (cases) |bytes| {
        errdefer std.debug.print("case {s}\n", .{bytes});
        var report: core.Report = .{};
        try testing.expectError(error.UnsupportedFeature, core.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report));
        try testing.expectEqualStrings("unsupported_feature", report.code);
        try testing.expect(report.message.len > 0);
    }
}

test "semantic and elaboration handlers are offered every node and can claim a construct" {
    const with_one = "template T() { signal input a; signal output o; o <== a * one() + one(); } component main = T();";
    const literal = "template T() { signal input a; signal output o; o <== a * 1 + 1; } component main = T();";
    var report: core.Report = .{};
    // Without a handler `one()` is an undeclared callable, as the reference reports it.
    try testing.expectError(error.InvalidSource, core.compileSources(testing.allocator, &.{source(with_one)}, .{}, null, &report));
    try testing.expectEqualStrings("non_existent_symbol", report.code);

    var one: One = .{};
    var features = core.registered_features;
    features.semantic.set(.functions, .{ .context = &one, .node = One.node });
    features.elaboration.set(.functions, .{ .expression = One.expression });
    var expected = try core.compileSources(testing.allocator, &.{source(literal)}, .{}, null, null);
    defer expected.deinit();
    var actual = try core.compileSourcesWith(testing.allocator, &.{source(with_one)}, .{}, null, &report, &features);
    defer actual.deinit();
    try testing.expectEqualSlices(u8, expected.value.r1cs, actual.value.r1cs);
    try testing.expectEqualSlices(u8, expected.value.sym, actual.value.sym);
    try testing.expect(one.offered > 0);
}

/// A stand-in sugar lowering: `parallel e` becomes `e`, which is what it means for constraints.
const Unwrap = struct {
    fn lower(_: ?*anyopaque, allocator: std.mem.Allocator, program: api.Program, _: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
        var owned = try api.Owned(api.Program).init(allocator);
        errdefer owned.deinit();
        const copy = try semantic.copyProgram(owned.arena.allocator(), program);
        const nodes = try owned.arena.allocator().dupe(api.Node, copy.nodes);
        for (nodes) |*node| while (node.data == .parallel) {
            node.data = nodes[node.data.parallel.index()].data;
        };
        owned.value = copy;
        owned.value.nodes = nodes;
        return owned;
    }

    fn fail(_: ?*anyopaque, _: std.mem.Allocator, program: api.Program, diagnostic: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
        diagnostic.* = .{ .kind = .invalid_source, .span = program.nodes[0].span, .message = "lowering refused" };
        return error.InvalidSource;
    }
};

test "lowerings rewrite the program before semantic analysis" {
    const parallel = "template T() { signal input a; signal output o; o <== parallel a * a; } component main = T();";
    const plain = "template T() { signal input a; signal output o; o <== a * a; } component main = T();";
    var report: core.Report = .{};
    try testing.expectError(error.UnsupportedFeature, core.compileSources(testing.allocator, &.{source(parallel)}, .{}, null, &report));

    var features = core.registered_features;
    features.lowering.set(.sugar, .{ .lowerFn = Unwrap.lower });
    var expected = try core.compileSources(testing.allocator, &.{source(plain)}, .{}, null, null);
    defer expected.deinit();
    var actual = try core.compileSourcesWith(testing.allocator, &.{source(parallel)}, .{}, null, null, &features);
    defer actual.deinit();
    try testing.expectEqualSlices(u8, expected.value.r1cs, actual.value.r1cs);
    try testing.expectEqualSlices(u8, expected.value.sym, actual.value.sym);

    // A second lowering sees the first one's result; a failing lowering stops the compilation.
    features.lowering.set(.tags, .{ .lowerFn = Unwrap.fail });
    try testing.expectError(error.InvalidSource, core.compileSourcesWith(testing.allocator, &.{source(parallel)}, .{}, null, &report, &features));
    try testing.expectEqual(api.Stage.semantic, report.stage);
    try testing.expectEqualStrings("lowering", report.code);
    try testing.expect(std.mem.startsWith(u8, report.location(), "main.circom:1:"));
}

/// A stand-in buses lane for the flattening layout: `signal output x;` becomes one signal of two cells
/// named `x.a` and `x.b`, as a bus `x` with fields `a` and `b` is flattened.
const Flatten = struct {
    fn statement(_: ?*anyopaque, executor: *elaborate.Executor, frame: *elaborate.Frame, id: api.NodeId) api.Failure!bool {
        const node = try executor.get(id);
        if (node.data != .declaration or node.data.declaration.kind != .signal_output) return false;
        const states = try executor.scratch.alloc(elaborate.execute.Assignment, 2);
        @memset(states, .none);
        const index: u32 = @intCast(frame.signals.items.len);
        const name = try executor.canon(node.data.declaration.name, node.span);
        try frame.signals.append(executor.scratch, .{ .name = name, .kind = .output, .dims = &.{}, .first_key = try frame.key(2), .states = states, .layout = &.{ ".a", ".b" } });
        try frame.symbols.append(executor.scratch, .{ .name = name, .data = .{ .signal = index } });
        return true;
    }
};

test "a lane flattens a signal into named cells through OwnSignal.layout" {
    var features: core.Features = .{};
    features.elaboration.set(.buses, .{ .statement = Flatten.statement });
    var report: core.Report = .{};
    var compiled = try core.compileSourcesWith(testing.allocator, &.{source("template T() { signal input i; signal output x; x <== i; } component main = T();")}, .{ .optimization = .O0 }, null, &report, &features);
    defer compiled.deinit();
    try testing.expectEqualStrings("1,1,0,main.x.a\n2,2,0,main.x.b\n3,3,0,main.i\n", compiled.value.sym);
}

test "bus definitions and declarations parse and then fail closed without the buses lane" {
    const programs = [_][]const u8{
        "bus B() { signal x; } template T() { signal input a; signal output o; o <== a; } component main = T();",
        "bus B() { signal x; } template T() { B input b; signal output o; o <== b.x; } component main = T();",
    };
    for (programs) |bytes| {
        var report: core.Report = .{};
        try testing.expectError(error.UnsupportedFeature, core.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report));
        try testing.expectEqual(api.Stage.semantic, report.stage);
    }
}
