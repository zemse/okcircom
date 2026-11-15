//! B18 feature lane: tuples, `_`, anonymous components, `parallel` and multiple substitutions (docs/contracts/features-v1.md).
//! The lowering (`lower.zig`) rewrites them into core nodes as the reference parser does; the handlers below give
//! the one construct left, `_` as an assignment target (`UnderscoreSubstitution`), its checks and execution.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");
pub const lower = @import("lower.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{ .lowerFn = lower.lower };
pub const analysis: semantic.Handler = .{ .definition = definition, .node = node };
pub const elaboration: elaborate.Handler = .{ .statement = statement };

/// `_ op value`: the assignment of an underscore target, or null.
fn underscore(program: api.Program, id: api.NodeId) ?@FieldType(@FieldType(api.Node, "data"), "assignment") {
    if (id.index() >= program.nodes.len) return null;
    const data = program.nodes[id.index()].data;
    if (data != .assignment) return null;
    const target = data.assignment.target;
    if (target.index() >= program.nodes.len or program.nodes[target.index()].data != .underscore) return null;
    return data.assignment;
}

/// A `template parallel` reaching analysis without the lowering: the flag only steers code generation.
fn definition(_: ?*anyopaque, analyzer: *semantic.Analyzer, id: api.NodeId) api.Failure!bool {
    const data = (try analyzer.get(id)).data;
    return data == .template and data.template.parallel;
}

/// `UnderscoreSubstitution` in each walk: symbol_analysis.rs and type_check.rs visit the value, which must
/// not be a component; unknown_known_analysis.rs counts `<==` as a constraint whose value may not use an
/// unknown index. It declares and assigns nothing.
fn node(_: ?*anyopaque, analyzer: *semantic.Analyzer, visit: semantic.Visit, id: api.NodeId) api.Failure!?semantic.Outcome {
    const assignment = underscore(analyzer.program, id) orelse return null;
    switch (visit) {
        .shape, .symbols => _ = try analyzer.visitExpression(visit, assignment.value),
        .types => if (try analyzer.outcome(.folded, try analyzer.visitExpression(visit, assignment.value)) == .template)
            return analyzer.reject(.must_be_arithmetic, (try analyzer.get(assignment.value)).span, "T2047: the value of an underscore substitution must be arithmetic, not a component"),
        .knownness => |state| {
            try analyzer.recordUses(state.scope, assignment.value);
            _ = try analyzer.tag(state.scope, assignment.value);
            var exit: @FieldType(semantic.Outcome, "exit") = .{};
            if (assignment.kind == .constrain_left or assignment.kind == .constrain_right) {
                exit.constraints = true;
                if (try analyzer.unknownIndex(state.scope, assignment.value))
                    return analyzer.reject(.non_quadratic, (try analyzer.get(assignment.value)).span, "T20462: using an unknown index makes the constraint non-quadratic");
            }
            return .{ .exit = exit };
        },
        .wires, .returns, .infer, .apply_inference, .execution => {},
        .inference, .tag, .unknown_index, .uses, .constant => return null,
    }
    return .none;
}

/// `UnderscoreSubstitution` in execute.rs: the value is evaluated and dropped; it adds no constraint.
fn statement(_: ?*anyopaque, executor: *elaborate.Executor, frame: *elaborate.Frame, id: api.NodeId) api.Failure!bool {
    const assignment = underscore(executor.program, id) orelse return false;
    const value = try executor.eval(frame, assignment.value);
    // `_ <== value` counts its signals as used for `--inspect`.
    if (assignment.kind == .constrain_left or assignment.kind == .constrain_right) for (value.cells) |cell| {
        try elaborate.execute.collectSignals(executor.scratch, cell.value, &frame.underscored);
    };
    return true;
}

test "lane root dispatch" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
