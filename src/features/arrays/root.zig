//! B17 feature lane: inline arrays and the array forms the core leaves unsupported (docs/contracts/features-v1.md):
//! unknown indexes, shape-changing variable stores, array declarations of any size the reference accepts and
//! array template arguments of non-main components.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const analysis_handler = @import("semantic.zig");
pub const elaboration_handler = @import("elaborate.zig");
pub const lowering_handler = @import("lowering.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{ .lowerFn = lowering_handler.lower };
pub const analysis: semantic.Handler = .{ .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .statement = elaboration_handler.statement, .expression = elaboration_handler.expression, .finish = elaboration_handler.finish };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
