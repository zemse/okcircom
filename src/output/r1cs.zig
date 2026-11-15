const std = @import("std");
const api = @import("api");
const field = @import("field");

pub const magic = "r1cs";
pub const format_version: u32 = 1;
pub const header_kind: u32 = 1;
pub const constraints_kind: u32 = 2;
pub const wire_to_label_kind: u32 = 3;

/// Coefficient width: the active prime's modulus rounded up to whole 64-bit words, as the reference's
/// `port_r1cs` computes it.
pub fn fieldBytes() u32 {
    return api.prime.bytes();
}

pub fn headerLength() u64 {
    return 4 + @as(u64, fieldBytes()) + 4 * 4 + 8 + 4;
}

pub fn termLength() u64 {
    return 4 + @as(u64, fieldBytes());
}
/// Circom's O1 exporter writes the constraints section before the header.
pub const section_order = [_]u32{ constraints_kind, header_kind, wire_to_label_kind };
const preamble_length: u64 = 4 + 4 + 4;
const section_record_length: u64 = 4 + 8;

/// Orders like Circom's sorted minimal little-endian wire byte vectors: each byte present ranks above an absent one.
pub fn termKey(wire: u32) u64 {
    const length = @max(1, (32 - @clz(wire) + 7) / 8);
    var key: u64 = 0;
    for (0..4) |index| {
        const byte: u64 = @as(u8, @truncate(wire >> @intCast(index * 8)));
        key = key << 9 | if (index < length) byte + 1 else 0;
    }
    return key;
}

const Entry = struct {
    key: u64,
    wire: u32,
    coefficient: [32]u8,

    fn less(_: void, left: Entry, right: Entry) bool {
        return left.key < right.key;
    }
};

/// Reusable scratch for duplicate detection and per-factor term sorting.
pub const Encoder = struct {
    allocator: std.mem.Allocator,
    seen: std.ArrayList(u64) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    stamp: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Encoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Encoder) void {
        self.seen.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Validates the final circuit and returns its exact encoded length without writing.
    pub fn check(self: *Encoder, circuit: api.ArtifactCircuit) api.Failure!u64 {
        const wires = try wireCount(circuit);
        if (wires == 0 or circuit.wire_to_label[0] != 0) return error.InvalidCircuit;
        if (@as(u64, circuit.public_outputs) + circuit.public_inputs >= wires or wires > circuit.label_count) return error.InvalidCircuit;
        for (circuit.wire_to_label) |label| if (label >= circuit.label_count) return error.InvalidCircuit;
        for (circuit.signal_to_wire) |wire| if (wire) |id| if (id.index() >= wires) return error.InvalidCircuit;
        _ = std.math.cast(u32, circuit.constraints.len) orelse return error.CapacityExceeded;
        try self.seen.resize(self.allocator, wires);
        @memset(self.seen.items, 0);
        self.stamp = 0;
        var constraints: u64 = 0;
        for (circuit.constraints) |row| {
            for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
                _ = std.math.cast(u32, combination.terms.len) orelse return error.CapacityExceeded;
                self.stamp += 1;
                for (combination.terms) |term| {
                    const wire = try resolve(circuit, term.signal);
                    if (self.seen.items[wire] == self.stamp) return error.InvalidCircuit;
                    self.seen.items[wire] = self.stamp;
                    _ = try field.encode(term.coefficient);
                }
                constraints = std.math.add(u64, constraints, 4 + combination.terms.len * termLength()) catch return error.CapacityExceeded;
            }
        }
        const labels = @as(u64, wires) * 8;
        return std.math.add(u64, preamble_length + 3 * section_record_length + headerLength() + labels, constraints) catch error.CapacityExceeded;
    }

    /// Writes the complete file; on error the writer may hold a partial prefix that the caller must discard.
    pub fn write(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
        const length = try self.check(circuit);
        const wires = try wireCount(circuit);
        const labels = @as(u64, wires) * 8;
        const constraints = length - preamble_length - 3 * section_record_length - headerLength() - labels;
        self.emit(circuit, writer, wires, constraints) catch |err| return switch (err) {
            error.WriteFailed => error.Io,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn emit(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer, wires: u32, constraints: u64) (std.Io.Writer.Error || error{OutOfMemory})!void {
        try writer.writeAll(magic);
        try writer.writeInt(u32, format_version, .little);
        try writer.writeInt(u32, section_order.len, .little);
        for (section_order) |kind| {
            try writer.writeInt(u32, kind, .little);
            switch (kind) {
                constraints_kind => {
                    try writer.writeInt(u64, constraints, .little);
                    for (circuit.constraints) |row| {
                        try self.writeCombination(circuit, writer, row.a);
                        try self.writeCombination(circuit, writer, row.b);
                        try self.writeCombination(circuit, writer, row.c);
                    }
                },
                header_kind => {
                    try writer.writeInt(u64, headerLength(), .little);
                    try writer.writeInt(u32, fieldBytes(), .little);
                    var modulus: [32]u8 = undefined;
                    std.mem.writeInt(u256, &modulus, api.modulus(), .little);
                    try writer.writeAll(modulus[0..fieldBytes()]);
                    try writer.writeInt(u32, wires, .little);
                    try writer.writeInt(u32, circuit.public_outputs, .little);
                    try writer.writeInt(u32, circuit.public_inputs, .little);
                    try writer.writeInt(u32, circuit.private_inputs, .little);
                    try writer.writeInt(u64, circuit.label_count, .little);
                    try writer.writeInt(u32, @intCast(circuit.constraints.len), .little);
                },
                wire_to_label_kind => {
                    try writer.writeInt(u64, @as(u64, wires) * 8, .little);
                    for (circuit.wire_to_label) |label| try writer.writeInt(u64, label, .little);
                },
                else => unreachable,
            }
        }
    }

    fn writeCombination(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer, value: api.LinearCombination) (std.Io.Writer.Error || error{OutOfMemory})!void {
        self.entries.clearRetainingCapacity();
        try self.entries.ensureTotalCapacity(self.allocator, value.terms.len);
        for (value.terms) |term| {
            const wire: u32 = @intCast(circuit.signal_to_wire[term.signal.index()].?.index());
            self.entries.appendAssumeCapacity(.{ .key = termKey(wire), .wire = wire, .coefficient = term.coefficient.little_endian });
        }
        std.mem.sort(Entry, self.entries.items, {}, Entry.less);
        try writer.writeInt(u32, @intCast(value.terms.len), .little);
        for (self.entries.items) |entry| {
            try writer.writeInt(u32, entry.wire, .little);
            try writer.writeAll(entry.coefficient[0..fieldBytes()]);
        }
    }
};

fn wireCount(circuit: api.ArtifactCircuit) api.Failure!u32 {
    return std.math.cast(u32, circuit.wire_to_label.len) orelse error.CapacityExceeded;
}

fn resolve(circuit: api.ArtifactCircuit, signal: api.SignalId) api.Failure!u32 {
    if (signal.index() >= circuit.signal_to_wire.len) return error.InvalidCircuit;
    const wire = circuit.signal_to_wire[signal.index()] orelse return error.InvalidCircuit;
    return @intCast(wire.index());
}

test "term keys follow minimal little-endian byte order" {
    try std.testing.expect(termKey(0) < termKey(1));
    try std.testing.expect(termKey(256) < termKey(1));
    try std.testing.expect(termKey(65536) < termKey(256));
    try std.testing.expect(termKey(1) < termKey(257));
    try std.testing.expect(termKey(257) < termKey(255));
    try std.testing.expect(termKey(255) < termKey(65535));
}
