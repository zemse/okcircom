//! B21 feature lane: bus definitions, bus signals and field access (docs/contracts/features-v1.md). Bus
//! signals flatten into named cells through `OwnSignal.layout`; tagged buses are typed far enough to report
//! T2051 for main and otherwise fail closed.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const analysis_handler = @import("semantic.zig");
pub const elaboration_handler = @import("elaborate.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{ .definition = analysis_handler.definition, .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .definition = elaboration_handler.definition, .statement = elaboration_handler.statement, .expression = elaboration_handler.expression };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
