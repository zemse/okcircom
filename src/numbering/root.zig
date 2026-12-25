//! B14: final wire numbering. Compacts a raw circuit and its O1 result into the artifact circuit the B06
//! writers serialize, as the reference does when it rebuilds the witness (`rebuild_witness` with
//! `remove_unused`) and exports R1CS and symbols. The maps are filled on the lanes, so each allocator passed in
//! must be thread-safe.
const std = @import("std");
const api = @import("api");
const witness_plan = @import("witness_plan");
const lanes = @import("output").lanes;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// `--O0`: every original signal keeps a wire, wire ID equal to signal ID, over the raw rows.
pub fn identity(allocator: std.mem.Allocator, raw: api.RawCircuit) api.Failure!api.Owned(api.ArtifactCircuit) {
    var owned = try api.Owned(api.ArtifactCircuit).init(allocator);
    errdefer owned.deinit();
    try checkRaw(raw);
    const kept = try owned.arena.allocator().alloc(api.SignalId, raw.signalCount());
    for (kept, 0..) |*signal, index| signal.* = try api.SignalId.fromIndex(index);
    owned.value = try assemble(owned.arena.allocator(), raw, raw.constraints, kept, .copy, .copy);
    return owned;
}

/// `--O1`: a surviving signal keeps a wire when it is protected or occurs in a final row; wires follow
/// ascending original signal ID. Eliminated and unused signals keep their symbol with no wire, so an
/// unused private input loses its wire and an unused public input keeps one. Header counts stay the raw
/// counts (outputs, public inputs, private inputs, labels), not counts of surviving wires.
pub fn number(allocator: std.mem.Allocator, raw: api.RawCircuit, simplified: api.O1Result) api.Failure!api.Owned(api.ArtifactCircuit) {
    var owned = try api.Owned(api.ArtifactCircuit).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    owned.value = try assemble(arena, raw, simplified.constraints, try keptSignals(arena, raw, simplified), .copy, .copy);
    return owned;
}

/// `--O2`: `simplified.constraints` over the wires `kept`, ascending, as the O2 pass decided them (a signal
/// can keep its wire with no row left on it). Rejects an unsorted list or a row term on a signal without a wire.
pub fn numberKept(allocator: std.mem.Allocator, raw: api.RawCircuit, simplified: api.O1Result, kept: []const api.SignalId) api.Failure!api.Owned(api.ArtifactCircuit) {
    return numberKeptNames(allocator, raw, simplified, kept, .copy, .copy);
}

/// Whether symbol names are copied into the artifact or are `raw`'s own, valid while `raw` lives, or whether the
/// artifact has no symbols, which `.sym` then writes from `raw`'s signals (`output.SymbolNames.derived`).
pub const Names = enum { copy, borrow, derive };

/// Whether the rows' terms are copied into the artifact or are `simplified`'s own, valid while they live.
pub const Rows = enum { copy, borrow };

/// `numberKept` with the symbol names as `names` says and the rows as `rows` says.
pub fn numberKeptNames(allocator: std.mem.Allocator, raw: api.RawCircuit, simplified: api.O1Result, kept: []const api.SignalId, names: Names, rows: Rows) api.Failure!api.Owned(api.ArtifactCircuit) {
    var owned = try api.Owned(api.ArtifactCircuit).init(allocator);
    errdefer owned.deinit();
    try checkRaw(raw);
    if (kept.len == 0 or kept[0].index() != 0) return error.InvalidCircuit;
    for (kept[1..], kept[0 .. kept.len - 1]) |signal, prior| {
        if (signal.index() <= prior.index() or signal.index() >= raw.signalCount()) return error.InvalidCircuit;
    }
    const arena = owned.arena.allocator();
    owned.value = try assemble(arena, raw, simplified.constraints, kept, names, rows);
    const terms: Terms = .{ .rows = owned.value.constraints, .signal_to_wire = owned.value.signal_to_wire, .plan = .of(owned.value.constraints.len, row_chunk) };
    try lanes.run(allocator, terms.plan, &terms, Terms.check);
    return owned;
}

/// Rows per chunk of `Terms.check`, and signals per chunk of `Assembly.fill`.
const row_chunk = 2048;
const signal_chunk = 1 << 16;

/// The rows `numberKeptNames` checks on the lanes, a chunk of rows at a time.
const Terms = struct {
    rows: []const api.Constraint,
    signal_to_wire: []const ?api.WireId,
    plan: lanes.Plan,

    /// Fails on a term whose signal has no wire.
    fn check(self: *const Terms, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        for (self.rows[self.plan.begin(chunk)..self.plan.end(chunk)]) |row| {
            for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
                for (combination.terms) |term| {
                    if (term.signal.index() >= self.signal_to_wire.len or self.signal_to_wire[term.signal.index()] == null) return error.InvalidCircuit;
                }
            }
        }
    }
};

/// The O1 signals that keep a wire, ascending; position is the final wire ID. Rejects a result that
/// eliminates a protected signal, lists a survivor twice, substitutes a survivor or keeps a row term on a
/// non-surviving signal.
pub fn keptSignals(allocator: std.mem.Allocator, raw: api.RawCircuit, simplified: api.O1Result) api.Failure![]api.SignalId {
    try checkRaw(raw);
    const count = raw.signalCount();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var surviving = try std.DynamicBitSetUnmanaged.initEmpty(scratch, count);
    var used = try std.DynamicBitSetUnmanaged.initEmpty(scratch, count);
    for (simplified.surviving_signals) |signal| {
        if (signal.index() >= count or surviving.isSet(signal.index())) return error.InvalidCircuit;
        surviving.set(signal.index());
    }
    used.set(0);
    for (raw.protected_signals) |signal| {
        if (signal.index() >= count) return error.InvalidCircuit;
        used.set(signal.index());
    }
    if (!surviving.isSet(0)) return error.InvalidCircuit;
    var protected = used.iterator(.{});
    while (protected.next()) |index| if (!surviving.isSet(index)) return error.InvalidCircuit;
    for (simplified.substitutions) |substitution| {
        if (substitution.signal.index() >= count or surviving.isSet(substitution.signal.index())) return error.InvalidCircuit;
    }
    for (simplified.constraints) |row| {
        for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
            for (combination.terms) |term| {
                if (term.signal.index() >= count or !surviving.isSet(term.signal.index())) return error.InvalidCircuit;
                used.set(term.signal.index());
            }
        }
    }
    const kept = try allocator.alloc(api.SignalId, used.count());
    var iterator = used.iterator(.{});
    for (kept) |*signal| signal.* = try api.SignalId.fromIndex(iterator.next().?);
    return kept;
}

/// Witness extraction map for `circuit`: entry `w` is the original signal whose value is final wire `w`.
pub fn extraction(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const api.SignalId) {
    const count = std.math.cast(u32, circuit.signal_to_wire.len) orelse return error.CapacityExceeded;
    return witness_plan.wireSignals(allocator, count, circuit.signal_to_wire);
}

/// The counts' checks; `assemble` checks each signal's ID.
fn checkRaw(raw: api.RawCircuit) api.Failure!void {
    _ = try api.SignalId.fromIndex(raw.signalCount());
    if (raw.signalCount() == 0 or raw.signal(0).kind != .constant) return error.InvalidCircuit;
    const io = @as(u64, raw.public_outputs) + raw.public_inputs + raw.private_inputs;
    if (io >= raw.signalCount() or raw.label_count < raw.signalCount()) return error.InvalidCircuit;
}

/// Builds an artifact: `kept` ascending gives the wires, rows are copied unless `borrowed` says so, every
/// non-constant signal keeps its symbol with its original label and full name, copied unless `names` borrows it.
/// Rejects a signal whose ID is not its index.
fn assemble(arena: std.mem.Allocator, raw: api.RawCircuit, rows: []const api.Constraint, kept: []const api.SignalId, names: Names, borrowed: Rows) api.Failure!api.ArtifactCircuit {
    const assembly: Assembly = .{
        .raw = raw,
        .kept = kept,
        .names = names,
        .arena = arena,
        .signal_to_wire = try arena.alloc(?api.WireId, raw.signalCount()),
        .wire_to_label = try arena.alloc(u64, kept.len),
        .symbols = if (names == .derive) &.{} else try arena.alloc(api.Symbol, raw.signalCount() - 1),
        .plan = .of(raw.signalCount(), signal_chunk),
    };
    try lanes.run(arena, assembly.plan, &assembly, Assembly.fill);
    return .{
        .constraints = if (borrowed == .borrow) rows else try copyRows(arena, rows),
        .signal_to_wire = assembly.signal_to_wire,
        .wire_to_label = assembly.wire_to_label,
        .symbols = assembly.symbols,
        .public_outputs = raw.public_outputs,
        .public_inputs = raw.public_inputs,
        .private_inputs = raw.private_inputs,
        .label_count = raw.label_count,
        .custom_gates = if (raw.custom_gates) |custom| try copyCustomGates(arena, custom, assembly.signal_to_wire) else null,
    };
}

/// The maps `assemble` fills on the lanes, a chunk of signals at a time.
const Assembly = struct {
    raw: api.RawCircuit,
    kept: []const api.SignalId,
    names: Names,
    arena: std.mem.Allocator,
    signal_to_wire: []?api.WireId,
    wire_to_label: []u64,
    symbols: []api.Symbol,
    plan: lanes.Plan,

    /// The chunk's signals' wires and symbols, and the labels of its kept signals' wires.
    fn fill(self: *const Assembly, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        const begin = self.plan.begin(chunk);
        // The first kept signal at or past `begin`.
        var wire: usize = 0;
        var end: usize = self.kept.len;
        while (wire < end) {
            const middle = wire + (end - wire) / 2;
            if (self.kept[middle].index() < begin) wire = middle + 1 else end = middle;
        }
        for (begin..self.plan.end(chunk)) |index| {
            // Derived signals' labels are their indexes.
            const label = if (self.raw.signals.len == 0) index else held: {
                const signal = self.raw.signals[index];
                if (signal.id.index() != index) return error.InvalidCircuit;
                break :held signal.label;
            };
            self.signal_to_wire[index] = if (wire < self.kept.len and self.kept[wire].index() == index) kept: {
                self.wire_to_label[wire] = label;
                wire += 1;
                break :kept try api.WireId.fromIndex(wire - 1);
            } else null;
            if (index == 0 or self.names == .derive) continue;
            const signal = self.raw.signal(index);
            self.symbols[index - 1] = .{
                .label = signal.label,
                .wire = self.signal_to_wire[index],
                .instance = signal.instance,
                .name = if (self.names == .borrow) signal.name else try self.arena.dupe(u8, signal.name),
            };
        }
    }
};

/// Copies `rows` and their terms into `arena`.
fn copyRows(arena: std.mem.Allocator, rows: []const api.Constraint) api.Failure![]api.Constraint {
    const copies = try arena.alloc(api.Constraint, rows.len);
    for (rows, copies) |row, *copy| copy.* = .{
        .a = .{ .terms = try arena.dupe(api.Term, row.a.terms) },
        .b = .{ .terms = try arena.dupe(api.Term, row.b.terms) },
        .c = .{ .terms = try arena.dupe(api.Term, row.c.terms) },
        .span = row.span,
    };
    return copies;
}

/// Copies the custom gates into `arena`; every custom component signal is protected, so each keeps a wire.
fn copyCustomGates(arena: std.mem.Allocator, custom: api.CustomGates, signal_to_wire: []const ?api.WireId) api.Failure!api.CustomGates {
    const gates = try arena.alloc(api.CustomGates.Gate, custom.gates.len);
    for (gates, custom.gates) |*copy, gate| copy.* = .{ .name = try arena.dupe(u8, gate.name), .parameters = try arena.dupe(api.FieldElement, gate.parameters) };
    const uses = try arena.alloc(api.CustomGates.Use, custom.uses.len);
    for (uses, custom.uses) |*copy, use| {
        if (use.gate >= gates.len) return error.InvalidCircuit;
        for (use.signals) |signal| {
            if (signal.index() >= signal_to_wire.len or signal_to_wire[signal.index()] == null) return error.InvalidCircuit;
        }
        copy.* = .{ .gate = use.gate, .signals = try arena.dupe(api.SignalId, use.signals) };
    }
    return .{ .gates = gates, .uses = uses };
}

test "maps filled on the lanes match one pass in signal order" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = 3 * signal_chunk + 77;
    const signals = try arena.alloc(api.Signal, count);
    for (signals, 0..) |*signal, index| signal.* = .{ .id = @fromBackingInt(@intCast(index)), .label = 2 * index, .instance = @fromBackingInt(@intCast(index % 5)), .name = "x", .kind = if (index == 0) .constant else .internal };
    var kept: std.ArrayList(api.SignalId) = .empty;
    for (0..count) |index| if (index % 3 == 0 or index == count - 1) try kept.append(arena, @fromBackingInt(@intCast(index)));
    const term = struct {
        fn of(signal: usize) api.Term {
            return .{ .signal = @fromBackingInt(@intCast(signal)), .coefficient = .{ .little_endian = @splat(0) } };
        }
    }.of;
    const rows = try arena.alloc(api.Constraint, 3 * row_chunk);
    for (rows, 0..) |*row, index| row.* = .{ .a = .{ .terms = try arena.dupe(api.Term, &.{term(3 * (index % (count / 3)))}) }, .b = .{ .terms = &.{} }, .c = .{ .terms = &.{} } };
    const raw: api.RawCircuit = .{ .signals = signals, .constraints = &.{}, .protected_signals = &.{}, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = 2 * count };
    const simplified: api.O1Result = .{ .constraints = rows, .substitutions = &.{}, .surviving_signals = &.{} };
    var numbered = try numberKeptNames(arena, raw, simplified, kept.items, .borrow, .borrow);
    defer numbered.deinit();
    const circuit = numbered.value;
    var wire: usize = 0;
    for (circuit.signal_to_wire, 0..) |found, index| {
        const expected: ?api.WireId = if (wire < kept.items.len and kept.items[wire].index() == index) @fromBackingInt(@intCast(wire)) else null;
        try std.testing.expectEqual(expected, found);
        if (expected != null) {
            try std.testing.expectEqual(@as(u64, 2 * index), circuit.wire_to_label[wire]);
            wire += 1;
        }
        if (index == 0) continue;
        try std.testing.expectEqual(api.Symbol{ .label = 2 * index, .wire = expected, .instance = @fromBackingInt(@intCast(index % 5)), .name = "x" }, circuit.symbols[index - 1]);
    }
    try std.testing.expectEqual(kept.items.len, wire);
    // A signal out of place, and a term without a wire, in a later chunk.
    signals[2 * signal_chunk + 5].id = @fromBackingInt(1);
    try std.testing.expectError(error.InvalidCircuit, numberKeptNames(arena, raw, simplified, kept.items, .borrow, .borrow));
    signals[2 * signal_chunk + 5].id = @fromBackingInt(2 * signal_chunk + 5);
    rows[2 * row_chunk + 9].c.terms = try arena.dupe(api.Term, &.{term(1)});
    try std.testing.expectError(error.InvalidCircuit, numberKeptNames(arena, raw, simplified, kept.items, .borrow, .borrow));
}

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
