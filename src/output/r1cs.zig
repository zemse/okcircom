const std = @import("std");
const api = @import("api");
const field = @import("field");
const lanes = @import("lanes.zig");

pub const magic = "r1cs";
pub const format_version: u32 = 1;
pub const header_kind: u32 = 1;
pub const constraints_kind: u32 = 2;
pub const wire_to_label_kind: u32 = 3;
/// B42: written after the others when the main file has `pragma custom_templates`.
pub const custom_gates_used_kind: u32 = 4;
pub const custom_gates_applied_kind: u32 = 5;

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

/// One term to sort: its key, wire and index in the combination.
const Entry = struct {
    key: u64,
    wire: u32,
    term: u32,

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
        const wires = try checkWires(circuit);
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
        const custom = try customLengths(circuit);
        const sections = if (circuit.custom_gates != null) 2 * section_record_length + custom[0] + custom[1] else 0;
        return std.math.add(u64, preamble_length + 3 * section_record_length + headerLength() + labels + sections, constraints) catch error.CapacityExceeded;
    }

    /// Writes the complete file; on error the writer may hold a partial prefix that the caller must discard.
    pub fn write(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
        return self.writeChecked(circuit, writer, try self.check(circuit));
    }

    /// `write` for a circuit `check` accepted with `length`, without validating its rows again.
    pub fn writeChecked(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer, length: u64) api.Failure!void {
        const wires = try wireCount(circuit);
        const labels = @as(u64, wires) * 8;
        const custom = try customLengths(circuit);
        const sections = if (circuit.custom_gates != null) 2 * section_record_length + custom[0] + custom[1] else 0;
        const constraints = length - preamble_length - 3 * section_record_length - headerLength() - labels - sections;
        emit(self, circuit, writer, wires, constraints, custom) catch |err| return switch (err) {
            error.WriteFailed => error.Io,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn writeCombination(self: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer, value: api.LinearCombination) (std.Io.Writer.Error || error{OutOfMemory})!void {
        self.entries.clearRetainingCapacity();
        try self.entries.ensureTotalCapacity(self.allocator, value.terms.len);
        for (value.terms, 0..) |term, index| {
            const wire: u32 = @intCast(circuit.signal_to_wire[term.signal.index()].?.index());
            self.entries.appendAssumeCapacity(.{ .key = termKey(wire), .wire = wire, .term = @intCast(index) });
        }
        // `check` rejects a wire twice in one combination, so keys are distinct and an unstable sort gives the
        // stable order.
        if (self.entries.items.len > 1) std.mem.sortUnstable(Entry, self.entries.items, {}, Entry.less);
        try writeSorted(writer, value, self.entries.items);
    }
};

fn emit(encoder: *Encoder, circuit: api.ArtifactCircuit, writer: *std.Io.Writer, wires: u32, constraints: u64, custom: [2]u64) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try writeStart(writer, circuit, constraints);
    for (circuit.constraints) |row| {
        try encoder.writeCombination(circuit, writer, row.a);
        try encoder.writeCombination(circuit, writer, row.b);
        try encoder.writeCombination(circuit, writer, row.c);
    }
    try writeRest(writer, circuit, wires, custom);
}

/// Everything before the rows: the preamble and the constraints section's record.
fn writeStart(writer: *std.Io.Writer, circuit: api.ArtifactCircuit, constraints: u64) std.Io.Writer.Error!void {
    comptime std.debug.assert(section_order[0] == constraints_kind and section_order[1] == header_kind and section_order[2] == wire_to_label_kind);
    try writer.writeAll(magic);
    try writer.writeInt(u32, format_version, .little);
    const sections: u32 = if (circuit.custom_gates != null) section_order.len + 2 else section_order.len;
    try writer.writeInt(u32, sections, .little);
    try writer.writeInt(u32, constraints_kind, .little);
    try writer.writeInt(u64, constraints, .little);
}

/// Everything after the rows: the header, the wire labels and the custom gate sections.
fn writeRest(writer: *std.Io.Writer, circuit: api.ArtifactCircuit, wires: u32, custom: [2]u64) std.Io.Writer.Error!void {
    try writer.writeInt(u32, header_kind, .little);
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
    try writer.writeInt(u32, wire_to_label_kind, .little);
    try writer.writeInt(u64, @as(u64, wires) * 8, .little);
    for (circuit.wire_to_label) |label| try writer.writeInt(u64, label, .little);
    const gates = circuit.custom_gates orelse return;
    // `write_custom_gates_usages`: each gate's name, NUL, parameter count and parameters.
    try writer.writeInt(u32, custom_gates_used_kind, .little);
    try writer.writeInt(u64, custom[0], .little);
    try writer.writeInt(u32, @intCast(gates.gates.len), .little);
    for (gates.gates) |gate| {
        try writer.writeAll(gate.name);
        try writer.writeByte(0);
        try writer.writeInt(u32, @intCast(gate.parameters.len), .little);
        for (gate.parameters) |parameter| try writer.writeAll(parameter.little_endian[0..fieldBytes()]);
    }
    // `write_custom_gates_applications`: each use's gate index, signal count and wires.
    try writer.writeInt(u32, custom_gates_applied_kind, .little);
    try writer.writeInt(u64, custom[1], .little);
    try writer.writeInt(u32, @intCast(gates.uses.len), .little);
    for (gates.uses) |use| {
        try writer.writeInt(u32, use.gate, .little);
        try writer.writeInt(u32, @intCast(use.signals.len), .little);
        for (use.signals) |signal| try writer.writeInt(u64, @intCast(circuit.signal_to_wire[signal.index()].?.index()), .little);
    }
}

/// A combination's term count, then its terms in `entries` order.
fn writeSorted(writer: *std.Io.Writer, value: api.LinearCombination, entries: []const Entry) std.Io.Writer.Error!void {
    try writer.writeInt(u32, @intCast(value.terms.len), .little);
    for (entries) |entry| {
        try writer.writeInt(u32, entry.wire, .little);
        try writer.writeAll(value.terms[entry.term].coefficient.little_endian[0..fieldBytes()]);
    }
}

/// The checks `check` makes before the rows; returns the wire count.
fn checkWires(circuit: api.ArtifactCircuit) api.Failure!u32 {
    const wires = try checkCounts(circuit);
    const count = @max(circuit.signal_to_wire.len, circuit.wire_to_label.len);
    const maps: Maps = .{ .circuit = circuit, .wires = wires, .plan = .{ .count = count, .size = @max(count, 1), .chunks = 1 } };
    try maps.check(undefined, 0);
    _ = std.math.cast(u32, circuit.constraints.len) orelse return error.CapacityExceeded;
    return wires;
}

/// `checkWires` with the maps checked on the lanes.
fn checkWiresOn(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!u32 {
    const wires = try checkCounts(circuit);
    const maps: Maps = .{ .circuit = circuit, .wires = wires, .plan = .of(@max(circuit.signal_to_wire.len, circuit.wire_to_label.len), map_chunk) };
    try lanes.run(allocator, maps.plan, &maps, Maps.check);
    _ = std.math.cast(u32, circuit.constraints.len) orelse return error.CapacityExceeded;
    return wires;
}

/// The checks `checkWires` makes before the maps'; returns the wire count.
fn checkCounts(circuit: api.ArtifactCircuit) api.Failure!u32 {
    const wires = try wireCount(circuit);
    if (wires == 0 or circuit.wire_to_label[0] != 0) return error.InvalidCircuit;
    if (@as(u64, circuit.public_outputs) + circuit.public_inputs >= wires or wires > circuit.label_count) return error.InvalidCircuit;
    return wires;
}

/// Entries per chunk of `Maps.check`.
const map_chunk = 1 << 16;

/// `signal_to_wire` and `wire_to_label` checked a chunk of entries at a time: every label below the label count and
/// every wire below the wire count.
const Maps = struct {
    circuit: api.ArtifactCircuit,
    wires: u32,
    plan: lanes.Plan,

    fn check(self: *const Maps, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        const labels = self.circuit.wire_to_label;
        const signals = self.circuit.signal_to_wire;
        const begin, const end = .{ self.plan.begin(chunk), self.plan.end(chunk) };
        for (labels[@min(begin, labels.len)..@min(end, labels.len)]) |label| if (label >= self.circuit.label_count) return error.InvalidCircuit;
        for (signals[@min(begin, signals.len)..@min(end, signals.len)]) |wire| if (wire) |id| if (id.index() >= self.wires) return error.InvalidCircuit;
    }
};

/// Rows per chunk of the constraints section.
const row_chunk = 2048;

/// The constraints section of `encode` in chunks of rows: each chunk's length, then each chunk checked and written
/// at its offset.
const Rows = struct {
    circuit: api.ArtifactCircuit,
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    buffer: []u8 = &.{},

    fn rows(self: *const Rows, chunk: usize) []const api.Constraint {
        return self.circuit.constraints[self.plan.begin(chunk)..self.plan.end(chunk)];
    }

    fn measure(self: *const Rows, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        var terms: u64 = 0;
        for (self.rows(chunk)) |row| terms += row.a.terms.len + row.b.terms.len + row.c.terms.len;
        const bytes = std.math.mul(u64, terms, termLength()) catch return error.CapacityExceeded;
        self.lengths[chunk] = std.math.add(u64, 3 * 4 * @as(u64, self.rows(chunk).len), bytes) catch return error.CapacityExceeded;
    }

    /// `measure`, then the checks `write` makes, without sorting or writing: a combination fails when `write`
    /// would, though not always with its error, which `Encoder.check` gives.
    fn check(self: *const Rows, scratch: std.mem.Allocator, chunk: usize) api.Failure!void {
        try self.measure(scratch, chunk);
        var wires: std.ArrayList(u32) = .empty;
        defer wires.deinit(scratch);
        for (self.rows(chunk)) |row| {
            for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
                _ = std.math.cast(u32, combination.terms.len) orelse return error.CapacityExceeded;
                wires.clearRetainingCapacity();
                try wires.ensureTotalCapacity(scratch, combination.terms.len);
                for (combination.terms) |term| {
                    wires.appendAssumeCapacity(try resolve(self.circuit, term.signal));
                    _ = try field.encode(term.coefficient);
                }
                // A wire twice in one combination; distinct wires have distinct `termKey`s.
                const items = wires.items;
                if (items.len <= 16) {
                    for (items, 0..) |wire, index| for (items[index + 1 ..]) |other| if (wire == other) return error.InvalidCircuit;
                } else {
                    std.mem.sortUnstable(u32, items, {}, std.sort.asc(u32));
                    for (items[1..], items[0 .. items.len - 1]) |wire, prior| if (wire == prior) return error.InvalidCircuit;
                }
            }
        }
    }

    fn write(self: *const Rows, scratch: std.mem.Allocator, chunk: usize) api.Failure!void {
        try self.renderInto(scratch, chunk, self.buffer[self.offsets[chunk]..][0..self.lengths[chunk]]);
    }

    /// Checks the chunk's rows and writes them into `bytes`, their exact length.
    fn renderInto(self: *const Rows, scratch: std.mem.Allocator, chunk: usize, bytes: []u8) api.Failure!void {
        var writer: std.Io.Writer = .fixed(bytes);
        try self.render(scratch, chunk, &writer);
        std.debug.assert(writer.end == bytes.len);
    }

    /// Checks the chunk's rows and writes them.
    fn render(self: *const Rows, scratch: std.mem.Allocator, chunk: usize, writer: *std.Io.Writer) api.Failure!void {
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(scratch);
        for (self.rows(chunk)) |row| {
            for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
                _ = std.math.cast(u32, combination.terms.len) orelse return error.CapacityExceeded;
                entries.clearRetainingCapacity();
                try entries.ensureTotalCapacity(scratch, combination.terms.len);
                for (combination.terms, 0..) |term, index| {
                    const wire = try resolve(self.circuit, term.signal);
                    _ = try field.encode(term.coefficient);
                    entries.appendAssumeCapacity(.{ .key = termKey(wire), .wire = wire, .term = @intCast(index) });
                }
                if (entries.items.len > 1) {
                    std.mem.sortUnstable(Entry, entries.items, {}, Entry.less);
                    for (entries.items[1..], entries.items[0 .. entries.items.len - 1]) |entry, prior| {
                        if (entry.key == prior.key) return error.InvalidCircuit;
                    }
                }
                writeSorted(writer, combination, entries.items) catch return error.Io;
            }
        }
    }
};

/// The file `Encoder.write` produces, with the rows checked and written in chunks on the lanes. A failure may come
/// from a later row than the first failing one, which `Encoder.check` finds.
pub fn encode(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    const wires = try checkWiresOn(allocator, circuit);
    const plan: lanes.Plan = .of(circuit.constraints.len, row_chunk);
    const lengths = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(lengths);
    const offsets = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(offsets);
    var rows: Rows = .{ .circuit = circuit, .plan = plan, .lengths = lengths, .offsets = offsets };
    try lanes.run(allocator, plan, &rows, Rows.measure);
    const layout = try place(circuit, &rows, wires);
    const length = std.math.cast(usize, layout.length) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    const bytes = try owner.arena.allocator().alloc(u8, length);
    rows.buffer = bytes;
    var head: std.Io.Writer = .fixed(bytes[0..layout.start]);
    writeStart(&head, circuit, layout.rows_end - layout.start) catch return error.Io;
    try lanes.run(allocator, plan, &rows, Rows.write);
    var tail: std.Io.Writer = .fixed(bytes[layout.rows_end..]);
    writeRest(&tail, circuit, wires, layout.custom) catch return error.Io;
    std.debug.assert(tail.end == tail.buffer.len);
    owner.value = bytes;
    return owner;
}

/// Where `stream` writes the file's pieces: the measured chunks of rows and the file's length. Fails as `encode`
/// would, with every row checked.
pub const Layout = struct {
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    wires: u32,
    custom: [2]u64,
    /// Where the rows start and end.
    start: u64,
    rows_end: u64,
    length: u64,
};

/// Checks `circuit` as `encode` does and lays out the file it writes, in `allocator`, without writing it.
pub fn measure(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!Layout {
    const wires = try checkWiresOn(allocator, circuit);
    const plan: lanes.Plan = .of(circuit.constraints.len, row_chunk);
    var rows: Rows = .{ .circuit = circuit, .plan = plan, .lengths = try allocator.alloc(u64, plan.chunks), .offsets = try allocator.alloc(u64, plan.chunks) };
    try lanes.run(allocator, plan, &rows, Rows.check);
    return place(circuit, &rows, wires);
}

/// The layout of measured `rows`, laid out after the preamble.
fn place(circuit: api.ArtifactCircuit, rows: *Rows, wires: u32) api.Failure!Layout {
    const custom = try customLengths(circuit);
    const sections = if (circuit.custom_gates != null) 2 * section_record_length + custom[0] + custom[1] else 0;
    const start = preamble_length + section_record_length;
    const rows_end = try lanes.place(rows.offsets, rows.lengths, start);
    const length = std.math.add(u64, rows_end, 2 * section_record_length + headerLength() + @as(u64, wires) * 8 + sections) catch return error.CapacityExceeded;
    return .{ .plan = rows.plan, .lengths = rows.lengths, .offsets = rows.offsets, .wires = wires, .custom = custom, .start = start, .rows_end = rows_end, .length = length };
}

/// The bytes `encode` produces for a `measure`d circuit, handed in pieces to `out.put(offset, bytes)`: the rows
/// rendered on the lanes several chunks a piece (`lanes.stream`), the rest a buffer at a time on this thread.
pub fn stream(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, layout: Layout, out: anytype) api.Failure!void {
    var buffer: [1 << 16]u8 = undefined;
    var head: lanes.Placed(@TypeOf(out)) = .init(out, 0, &buffer);
    writeStart(&head.writer, circuit, layout.rows_end - layout.start) catch return error.Io;
    head.writer.flush() catch return error.Io;
    const rows: Rows = .{ .circuit = circuit, .plan = layout.plan, .lengths = layout.lengths, .offsets = layout.offsets };
    try lanes.stream(allocator, layout.plan, layout.lengths, layout.offsets, &rows, Rows.renderInto, out);
    var tail: lanes.Placed(@TypeOf(out)) = .init(out, layout.rows_end, &buffer);
    writeRest(&tail.writer, circuit, layout.wires, layout.custom) catch return error.Io;
    tail.writer.flush() catch return error.Io;
    std.debug.assert(tail.offset == layout.length);
}

/// Lengths of the custom gates used and applied sections, validating every use's gate and wires.
fn customLengths(circuit: api.ArtifactCircuit) api.Failure![2]u64 {
    const gates = circuit.custom_gates orelse return .{ 0, 0 };
    _ = std.math.cast(u32, gates.gates.len) orelse return error.CapacityExceeded;
    _ = std.math.cast(u32, gates.uses.len) orelse return error.CapacityExceeded;
    var used: u64 = 4;
    for (gates.gates) |gate| {
        if (std.mem.indexOfScalar(u8, gate.name, 0) != null) return error.InvalidCircuit;
        _ = std.math.cast(u32, gate.parameters.len) orelse return error.CapacityExceeded;
        for (gate.parameters) |parameter| _ = try field.encode(parameter);
        used = std.math.add(u64, used, gate.name.len + 1 + 4 + gate.parameters.len * @as(u64, fieldBytes())) catch return error.CapacityExceeded;
    }
    var applied: u64 = 4;
    for (gates.uses) |use| {
        if (use.gate >= gates.gates.len) return error.InvalidCircuit;
        _ = std.math.cast(u32, use.signals.len) orelse return error.CapacityExceeded;
        for (use.signals) |signal| _ = try resolve(circuit, signal);
        applied = std.math.add(u64, applied, 8 + use.signals.len * 8) catch return error.CapacityExceeded;
    }
    return .{ used, applied };
}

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

test "streamed pieces match the encoded file past the lane threshold" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wires = 20_000;
    const signal_to_wire = try arena.alloc(?api.WireId, wires);
    const wire_to_label = try arena.alloc(u64, wires);
    for (signal_to_wire, wire_to_label, 0..) |*wire, *label, index| {
        wire.* = @fromBackingInt(@intCast(index));
        label.* = index;
    }
    const term = struct {
        fn of(signal: usize, value: u64) api.Term {
            var bytes: [32]u8 = @splat(0);
            std.mem.writeInt(u64, bytes[0..8], value, .little);
            return .{ .signal = @fromBackingInt(@intCast(signal)), .coefficient = .{ .little_endian = bytes } };
        }
    }.of;
    const rows = try arena.alloc(api.Constraint, 25_000);
    for (rows, 0..) |*row, index| {
        const a = try arena.dupe(api.Term, &.{ term(1 + index % (wires - 1), index + 1), term(0, 3) });
        const b = try arena.dupe(api.Term, &.{term(1 + index * 3 % (wires - 1), 2)});
        row.* = .{ .a = .{ .terms = a }, .b = .{ .terms = b }, .c = .{ .terms = &.{} } };
    }
    const signals = try arena.dupe(api.SignalId, &.{ @fromBackingInt(1), @fromBackingInt(2) });
    const gates: api.CustomGates = .{ .gates = &.{.{ .name = "Gate", .parameters = &.{term(0, 5).coefficient} }}, .uses = &.{.{ .gate = 0, .signals = signals }} };
    var circuit: api.ArtifactCircuit = .{ .constraints = rows, .signal_to_wire = signal_to_wire, .wire_to_label = wire_to_label, .symbols = &.{}, .public_outputs = 1, .public_inputs = 1, .private_inputs = 1, .label_count = wires, .custom_gates = gates };
    for ([_]?api.CustomGates{ gates, null }) |custom| {
        circuit.custom_gates = custom;
        var expected = try encode(allocator, circuit);
        defer expected.deinit();
        const layout = try measure(arena, circuit);
        try std.testing.expect(layout.plan.chunks > 1);
        try std.testing.expectEqual(@as(u64, expected.value.len), layout.length);
        const streamed = try arena.alloc(u8, expected.value.len);
        @memset(streamed, 0);
        try stream(allocator, circuit, layout, &Pieces{ .buffer = streamed });
        try std.testing.expectEqualSlices(u8, expected.value, streamed);
    }
    // `measure` checks every row, as `encode` does when it writes them.
    rows[24_000].a.terms = try arena.dupe(api.Term, &.{ term(5, 1), term(5, 2) });
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, circuit));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, circuit));
    // Past the pairwise check's size too.
    const wide = try arena.alloc(api.Term, 40);
    for (wide, 0..) |*slot, index| slot.* = term(100 + index, 1);
    rows[24_000].a.terms = wide;
    _ = try measure(arena, circuit);
    wide[39] = term(100, 7);
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, circuit));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, circuit));
}

test "maps checked on the lanes fail as one pass does" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wires = 3 * map_chunk + 5;
    const signal_to_wire = try arena.alloc(?api.WireId, wires + 7);
    const wire_to_label = try arena.alloc(u64, wires);
    for (signal_to_wire, 0..) |*wire, index| wire.* = if (index < wires) @fromBackingInt(@intCast(index)) else null;
    for (wire_to_label, 0..) |*label, index| label.* = index;
    const circuit: api.ArtifactCircuit = .{ .constraints = &.{}, .signal_to_wire = signal_to_wire, .wire_to_label = wire_to_label, .symbols = &.{}, .public_outputs = 1, .public_inputs = 1, .private_inputs = 1, .label_count = wires };
    const layout = try measure(arena, circuit);
    var expected = try encode(allocator, circuit);
    defer expected.deinit();
    try std.testing.expectEqual(@as(u64, expected.value.len), layout.length);
    var encoder: Encoder = .init(allocator);
    defer encoder.deinit();
    try std.testing.expectEqual(layout.length, try encoder.check(circuit));
    // A label past the label count, then a wire past the wire count, in a later chunk.
    wire_to_label[2 * map_chunk + 3] = wires;
    try std.testing.expectError(error.InvalidCircuit, measure(arena, circuit));
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, circuit));
    try std.testing.expectError(error.InvalidCircuit, encoder.check(circuit));
    wire_to_label[2 * map_chunk + 3] = 0;
    signal_to_wire[wires + 6] = @fromBackingInt(wires);
    try std.testing.expectError(error.InvalidCircuit, measure(arena, circuit));
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, circuit));
    try std.testing.expectError(error.InvalidCircuit, encoder.check(circuit));
}

/// A test sink for `stream`: each piece copied into `buffer` at its offset.
const Pieces = struct {
    buffer: []u8,
    pub fn put(self: *const Pieces, offset: u64, bytes: []const u8) void {
        @memcpy(self.buffer[offset..][0..bytes.len], bytes);
    }
};
