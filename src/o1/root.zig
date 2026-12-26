//! B11: Circom v2.2.3 `--O1` over a raw circuit in reference DAG tree order. Rows, substitutions and
//! survivors keep original signal IDs; B14 owns compaction and numbering.
const std = @import("std");
const api = @import("api");
pub const simplification = @import("simplify.zig");
/// `--O2` and `--O2round N`.
pub const full = @import("full.zig");

pub const Group = simplification.Group;
pub const Origin = simplification.Origin;
pub const Fate = simplification.Fate;
pub const Detailed = simplification.Detailed;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn simplify(allocator: std.mem.Allocator, circuit: api.RawCircuit) api.Failure!api.Owned(api.O1Result) {
    var owned = try api.Owned(api.O1Result).init(allocator);
    errdefer owned.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer {
        const free_start = api.phases.begin();
        scratch.deinit();
        api.phases.end("o1.free", free_start);
    }
    const detailed = try simplification.run(scratch.allocator(), circuit);
    const copy_start = api.phases.begin();
    owned.value = try copyResult(owned.arena.allocator(), detailed.result);
    api.phases.end("o1.copy", copy_start);
    return owned;
}

/// `simplify` plus the remapping evidence: row groups and raw sources, per-signal fates, the
/// reference witness order and the logged private-input witness count.
pub fn simplifyDetailed(allocator: std.mem.Allocator, circuit: api.RawCircuit) api.Failure!api.Owned(Detailed) {
    var owned = try api.Owned(Detailed).init(allocator);
    errdefer owned.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const detailed = try simplification.run(scratch.allocator(), circuit);
    const arena = owned.arena.allocator();
    owned.value = .{
        .result = try copyResult(arena, detailed.result),
        .origins = try arena.dupe(Origin, detailed.origins),
        .fates = try arena.dupe(Fate, detailed.fates),
        .witness = try arena.dupe(api.SignalId, detailed.witness),
        .private_inputs_witness = detailed.private_inputs_witness,
        .log = try copySubstitutions(arena, detailed.log),
    };
    return owned;
}

/// `simplify` plus the `--simplification_substitution` log (`Detailed.log`).
pub const Logged = struct { result: api.O1Result, log: []const api.Substitution };

pub fn simplifyLogged(allocator: std.mem.Allocator, circuit: api.RawCircuit) api.Failure!api.Owned(Logged) {
    var owned = try api.Owned(Logged).init(allocator);
    errdefer owned.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer {
        const free_start = api.phases.begin();
        scratch.deinit();
        api.phases.end("o1.free", free_start);
    }
    const detailed = try simplification.run(scratch.allocator(), circuit);
    const arena = owned.arena.allocator();
    const copy_start = api.phases.begin();
    owned.value = .{ .result = try copyResult(arena, detailed.result), .log = try copySubstitutions(arena, detailed.log) };
    api.phases.end("o1.copy", copy_start);
    return owned;
}

/// `--O2` and `--O2round N` (`full.run`): the result, the wires it keeps and the substitution log. `allocator`
/// must be thread-safe, since the lanes allocate the log from it at once when `options.log` is null.
pub fn simplifyFull(allocator: std.mem.Allocator, circuit: api.RawCircuit, options: full.Options) api.Failure!api.Owned(full.Full) {
    var owned = try api.Owned(full.Full).init(allocator);
    errdefer owned.deinit();
    // Mapped from the pages, so o2.free returns them: a malloc may keep large blocks it frees.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer {
        const free_start = api.phases.begin();
        scratch.deinit();
        api.phases.end("o2.free", free_start);
    }
    var own = options;
    if (own.out != null and own.log == null) own.log = owned.arena.allocator();
    owned.value = try full.run(scratch.allocator(), options.out orelse owned.arena.allocator(), circuit, own);
    return owned;
}

pub fn copySubstitutions(arena: std.mem.Allocator, source: []const api.Substitution) error{OutOfMemory}![]const api.Substitution {
    const copied = try arena.alloc(api.Substitution, source.len);
    for (source, copied) |from, *to| to.* = .{ .signal = from.signal, .value = try copyCombination(arena, from.value) };
    return copied;
}

fn copyCombination(arena: std.mem.Allocator, value: api.LinearCombination) error{OutOfMemory}!api.LinearCombination {
    return .{ .terms = try arena.dupe(api.Term, value.terms) };
}

fn copyResult(arena: std.mem.Allocator, result: api.O1Result) error{OutOfMemory}!api.O1Result {
    const rows = try arena.alloc(api.Constraint, result.constraints.len);
    for (result.constraints, rows) |source, *row| row.* = .{
        .a = try copyCombination(arena, source.a),
        .b = try copyCombination(arena, source.b),
        .c = try copyCombination(arena, source.c),
        .span = source.span,
    };
    return .{ .constraints = rows, .substitutions = try copySubstitutions(arena, result.substitutions), .surviving_signals = try arena.dupe(api.SignalId, result.surviving_signals) };
}

/// Rebuilds the raw circuit O1 consumes from decoded `--O0` artifacts. The O0 exporter writes the same
/// DAG tree rows that O1 classifies, in the same order, with the identity wire map; that map is
/// required here. Signal IDs are labels. Names and instances come from the first symbol per label.
/// Protected signals are constant one, the outputs and the public inputs.
pub fn fromDecoded(allocator: std.mem.Allocator, decoded: api.DecodedR1cs, symbols: []const api.Symbol) api.Failure!api.Owned(api.RawCircuit) {
    var owned = try api.Owned(api.RawCircuit).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const header = decoded.header;
    if (header.labels != header.wires or decoded.wire_to_label.len != header.wires) return error.InvalidCircuit;
    for (decoded.wire_to_label, 0..) |label, wire| if (label != wire) return error.InvalidCircuit;
    const count = std.math.cast(usize, header.labels) orelse return error.CapacityExceeded;
    _ = try api.SignalId.fromIndex(count);
    const outputs = header.public_outputs;
    const public_inputs = header.public_inputs;
    const private_inputs = header.private_inputs;
    if (count == 0 or @as(u64, outputs) + public_inputs + private_inputs >= count) return error.InvalidCircuit;

    const signals = try arena.alloc(api.Signal, count);
    for (signals, 0..) |*signal, index| signal.* = .{
        .id = @fromBackingInt(@as(u32, @intCast(index))),
        .label = index,
        .instance = @fromBackingInt(0),
        .name = "",
        .kind = if (index == 0)
            .constant
        else if (index <= outputs)
            .public_output
        else if (index <= outputs + public_inputs)
            .public_input
        else if (index <= outputs + public_inputs + private_inputs)
            .private_input
        else
            .internal,
    };
    const named = try allocator.alloc(bool, count);
    defer allocator.free(named);
    @memset(named, false);
    for (symbols) |symbol| {
        if (symbol.label >= count) return error.InvalidCircuit;
        const index: usize = @intCast(symbol.label);
        if (named[index]) continue;
        named[index] = true;
        signals[index].name = try arena.dupe(u8, symbol.name);
        signals[index].instance = symbol.instance;
    }

    const protected = try arena.alloc(api.SignalId, 1 + outputs + public_inputs);
    for (protected, 0..) |*signal, index| signal.* = @fromBackingInt(@as(u32, @intCast(index)));

    const rows = try arena.alloc(api.Constraint, decoded.rows.len);
    for (decoded.rows, rows) |source, *row| row.* = .{
        .a = try combination(arena, source.a),
        .b = try combination(arena, source.b),
        .c = try combination(arena, source.c),
    };
    owned.value = .{
        .signals = signals,
        .constraints = rows,
        .protected_signals = protected,
        .public_outputs = outputs,
        .public_inputs = public_inputs,
        .private_inputs = private_inputs,
        .label_count = header.labels,
    };
    return owned;
}

fn combination(arena: std.mem.Allocator, terms: []const api.DecodedTerm) api.Failure!api.LinearCombination {
    const result = try arena.alloc(api.Term, terms.len);
    for (terms, result) |term, *entry| entry.* = .{
        .signal = @fromBackingInt(term.wire),
        .coefficient = try api.FieldElement.fromCanonical(term.coefficient),
    };
    return .{ .terms = result };
}

test "o1 root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(simplification);
    std.testing.refAllDecls(full);
}

test "decoded identity map is required" {
    const decoded: api.DecodedR1cs = .{
        .header = .{ .field_bytes = 32, .modulus = @splat(0), .wires = 2, .public_outputs = 0, .public_inputs = 0, .private_inputs = 1, .labels = 2, .constraints = 0 },
        .sections = &.{},
        .rows = &.{},
        .wire_to_label = &.{ 0, 0 },
    };
    try std.testing.expectError(error.InvalidCircuit, fromDecoded(std.testing.allocator, decoded, &.{}));
}
