//! B39: `circom --wasm` and `--wat`. `assemble` is the reference's `wat_to_wasm` (the `wast` 39 encoder) for the
//! text Circom's generator writes; see docs/design/wasm-v1.md for the stages that produce that text.
const std = @import("std");
const api = @import("api");

pub const assembler = @import("assemble.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// The binary module `wast` 39 encodes from the text `wat`; `error.Unsupported` outside the generator's subset.
pub fn assemble(allocator: std.mem.Allocator, wat: []const u8) assembler.Error![]u8 {
    return assembler.assemble(allocator, wat);
}

test {
    std.testing.refAllDecls(@This());
}
