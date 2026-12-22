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
/// `okcircom o2-substitution`: the substitution log to and from `.okcircomsub`.
pub const okcircomsub = @import("okcircomsub.zig");
/// Chunked loops on worker threads.
pub const lanes = @import("lanes.zig");

pub fn checkSupport() api.Failure!void {}

/// Serializes a final, already-numbered circuit; rows reference original signals resolved through `signal_to_wire`.
/// Rows are encoded in chunks on worker threads; a failure is the one a single pass in row order meets first.
pub fn r1cs(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    return r1cs_format.encode(allocator, circuit) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            var encoder: Encoder = .init(allocator);
            defer encoder.deinit();
            return encodeR1cs(&encoder, allocator, circuit);
        },
    };
}

/// Like `r1cs` on one thread, reusing the encoder's scratch across calls.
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

/// `.sym`, encoded in chunks on worker threads.
pub fn symbols(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    return sym_format.encode(allocator, circuit, null);
}

/// Where `symbolsNamed` takes the symbols' names from.
pub const SymbolNames = sym_format.Names;

/// `symbols` for symbols without names, each written from `names` as the lanes encode it.
pub fn symbolsNamed(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: SymbolNames) api.Failure!api.Owned([]const u8) {
    return sym_format.encode(allocator, circuit, names);
}

/// Where `streamR1cs` writes the pieces of `.r1cs`.
pub const R1csLayout = r1cs_format.Layout;

/// Checks a circuit as `r1cs` does, failing as it does, and lays out the file in `allocator` without writing it.
pub fn r1csLayout(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!R1csLayout {
    return r1cs_format.measure(allocator, circuit) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            var encoder: Encoder = .init(allocator);
            defer encoder.deinit();
            _ = try encoder.check(circuit);
            return err;
        },
    };
}

/// `r1cs`'s bytes for a laid out circuit, handed in pieces to `out.put(offset, bytes)`, from the lanes.
pub const streamR1cs = r1cs_format.stream;

/// Where `streamSymbols` writes the pieces of `.sym`.
pub const SymbolsLayout = sym_format.Layout;

/// Checks a circuit as `symbols` (or, with `names`, `symbolsNamed`) does and lays out the file in `allocator`.
pub const symbolsLayout = sym_format.measure;

/// The `.sym` bytes for a laid out circuit and the same `names`, handed in pieces to `out.put(offset, bytes)`.
pub const streamSymbols = sym_format.stream;

test {
    _ = r1cs_format;
    _ = sym_format;
    _ = json;
    _ = decimal;
    _ = constraints_bin;
    _ = okcircomsub;
    _ = lanes;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
