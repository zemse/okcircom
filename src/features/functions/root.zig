//! B16 feature lane: functions, calls and returns, `while` and `for` (docs/contracts/features-v1.md).
//! `analysis.zig` extends every semantic walk and `elaboration.zig` executes them, both after the pinned
//! reference; no lowering is needed.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");
const analysis_handler = @import("analysis.zig");
const elaboration_handler = @import("elaboration.zig");
/// `handle_function_constants`, which the `--wasm` and `--c` generators apply to function bodies too.
pub const constants = @import("constants.zig");
/// What the reference panics on in functions after `template instances`.
pub const panics = @import("panics.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Iterations one loop may run before elaboration fails with `CapacityExceeded`.
pub const max_iterations = elaboration_handler.max_iterations;

/// Sets this thread's loop iteration bound and returns the previous one.
pub fn setIterationLimit(limit: usize) usize {
    const previous = elaboration_handler.iteration_limit;
    elaboration_handler.iteration_limit = limit;
    return previous;
}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = analysis_handler.handler;
pub const elaboration: elaborate.Handler = elaboration_handler.handler;

test "lane root dispatch" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
