const std = @import("std");
const api = @import("api");
const r1cs_format = @import("r1cs.zig");
const sym_format = @import("sym.zig");

pub const bootstrap_stub = false;

pub const Encoder = r1cs_format.Encoder;
pub const termKey = r1cs_format.termKey;
pub const section_order = r1cs_format.section_order;
pub const writeSymbols = sym_format.write;
pub const symbolsLength = sym_format.check;
/// `--json` and `--simplification_substitution` files.
pub const json = @import("json.zig");
/// `u256` decimal text, as `{d}` prints it.
pub const decimal = @import("decimal.zig");
/// `--json-bin`: the `--json` rows in binary form, and its reader.
pub const constraints_bin = @import("constraints_bin.zig");

pub fn checkSupport() api.Failure!void {}

/// Serializes a final, already-numbered circuit; rows reference original signals resolved through `signal_to_wire`.
pub fn r1cs(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    var encoder: Encoder = .init(allocator);
    defer encoder.deinit();
    return encodeR1cs(&encoder, allocator, circuit);
}

/// Like `r1cs`, reusing the encoder's scratch across calls.
pub fn encodeR1cs(encoder: *Encoder, allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    const length = std.math.cast(usize, try encoder.check(circuit)) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    const bytes = try owner.arena.allocator().alloc(u8, length);
    var writer: std.Io.Writer = .fixed(bytes);
    try encoder.writeChecked(circuit, &writer, length);
    std.debug.assert(writer.end == length);
    owner.value = bytes;
    return owner;
}

pub fn symbols(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    const length = std.math.cast(usize, try sym_format.check(circuit)) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    const bytes = try owner.arena.allocator().alloc(u8, length);
    var writer: std.Io.Writer = .fixed(bytes);
    try sym_format.writeChecked(circuit, &writer);
    std.debug.assert(writer.end == length);
    owner.value = bytes;
    return owner;
}

test {
    _ = r1cs_format;
    _ = sym_format;
    _ = json;
    _ = decimal;
    _ = constraints_bin;
    _ = @import("lanes.zig");
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
