//! B20 feature lane: signal tags and tag access (docs/contracts/features-v1.md). `semantic.zig` extends the
//! type and knownness walks and `elaborate.zig` carries tag values through constraint generation, including
//! components specialized by the tag values of their inputs; both after the pinned reference.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const analysis_handler = @import("semantic.zig");
pub const elaboration_handler = @import("elaborate.zig");

/// A tag and its value, null when it has none; sets are sorted by tag spelling.
pub const TagValue = elaboration_handler.TagValue;
/// The tags a value carries in a frame this lane runs (null: none), for the buses lane.
pub const valueTags = elaboration_handler.valueTags;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{ .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .statement = elaboration_handler.statement, .expression = elaboration_handler.expression };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
