//! B21 feature lane: bus definitions, bus signals and field access (docs/contracts/features-v1.md). Bus
//! signals flatten into named cells through `OwnSignal.layout`; tags of buses and bus fields are typed,
//! checked and elaborated through the tags lane's API.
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
pub const analysis: semantic.Handler = .{ .definition = analysis_handler.definition, .phase = analysis_handler.phase, .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .definition = elaboration_handler.definition, .statement = elaboration_handler.statement, .expression = elaboration_handler.expression };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
