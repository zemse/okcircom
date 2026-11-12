//! B18 feature lane: tuples, `_`, anonymous components, `parallel` and multiple substitutions (docs/contracts/features-v1.md). Bootstrap stub: every handler
//! declines, so these constructs fail as `UnsupportedFeature`.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const bootstrap_stub = true;

pub fn checkSupport() api.Failure!void {
    return error.UnsupportedFeature;
}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{};
pub const elaboration: elaborate.Handler = .{};

test "unsupported bootstrap root" {
    try std.testing.expectError(error.UnsupportedFeature, checkSupport());
    std.testing.refAllDecls(@This());
}
