//! B22 language audit: the seeded program generator and the line-based reducer behind the differential
//! runner (`zig build differential`, tools/generator). The grammar inventory and its gap cases live in
//! tests/corpus/adversarial. Nothing here needs the reference binary.
const std = @import("std");
const api = @import("api");

pub const generate = @import("generate.zig");
pub const reduce = @import("reduce.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

test {
    std.testing.refAllDecls(@This());
    _ = generate;
    _ = reduce;
}
