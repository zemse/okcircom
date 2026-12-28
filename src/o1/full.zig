//! Circom v2.2.3 `--O2` and `--O2round N` (constraint_list/src/constraint_simplification.rs `simplification`
//! with `flag_s` clear): O1's equality and constant frames, then linear elimination cluster by cluster
//! (circom_algebra/src/simplification_utils.rs `full_simplification`), repeated in rounds over the non-linear
//! rows that the substitutions make linear.
//!
//! The reference simplifies clusters on a thread pool and collects them in completion order, and keeps each
//! cluster's substitutions in a `HashMap`. okcircom pins one order: clusters in cluster order, each with its
//! substitutions by ascending signal, and the lowest eliminated signal first where the reference takes
//! whichever its hash map yields.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
const field = @import("field");
const o1 = @import("simplify.zig");

const Map = algebra.Map;
const Row = algebra.Constraint;
const Substitution = algebra.Substitution;
const expression = algebra.expression;
const constraint = algebra.constraint;
const Forbidden = o1.Forbidden;
const signalId = o1.signalId;

pub const Options = struct {
    /// `--O2round N`, or the unbounded rounds of `--O2`; the first pass counts as one.
    rounds: usize = std.math.maxInt(usize),
    /// `--use_old_simplification_heuristics`: never the fewest-occurrences elimination.
    old_heuristics: bool = false,
    /// False for `--O1` (the reference's `flag_s`): no linear pass and no rounds, the linear rows kept after the
    /// retained equalities and constants.
    linear: bool = true,
    /// Called once the circuit's rows are read for the last time, after the framing: the caller may free them.
    release: ?Release = null,
    /// Where the log and its terms go instead of `out`. The lanes allocate from it at once, so it must be thread-safe.
    log: ?std.mem.Allocator = null,
    /// Where `simplifyFull` allocates the result and witness instead of its own arena, which keeps a log without `log`.
    out: ?std.mem.Allocator = null,
    /// Where the result rows' terms go instead of `out`, so the caller can free them before the rest.
    terms: ?std.mem.Allocator = null,
    /// Called on this thread with each run of log entries nothing later changes or moves, which the taker then owns:
    /// the equality substitutions, then the constant ones, then the first linear pass's.
    prefix: ?Prefix = null,

    pub const Release = struct { context: *anyopaque, call: *const fn (*anyopaque) void };
    pub const Prefix = struct { context: *anyopaque, call: *const fn (*anyopaque, Batch) void };

    /// Log entries handed over at `first`, the position of `entries[0]` in the log; the taker calls `free` once it
    /// has written them.
    pub const Batch = struct {
        entries: []const api.Substitution,
        first: usize,
        held: ?*Holding = null,

        pub fn free(self: Batch) void {
            if (self.held) |held| held.release();
        }
    };

    /// The arenas holding a batch and its terms, unmapped once its last user releases it: the taker, and for the
    /// first linear pass's batch also O2, whose linear frame reads it.
    pub const Holding = struct {
        arenas: [max_lanes + 1]std.heap.ArenaAllocator.State = @splat(.init),
        users: std.atomic.Value(u32),

        fn release(self: *Holding) void {
            if (self.users.fetchSub(1, .acq_rel) != 1) return;
            for (self.arenas) |arena| arena.promote(std.heap.page_allocator).deinit();
            std.heap.page_allocator.destroy(self);
        }
    };
};

/// Under `Options.prefix`, the log entries not handed over yet: they and their terms grow in `arena` and the lanes'
/// log arenas, which go to the taker with them.
const Handing = struct {
    prefix: Options.Prefix,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    handed: usize = 0,

    /// Hands `log` over with the arenas that hold it, which `users` release; `log` and the arenas start empty
    /// again. Returns the arenas, for a second user.
    fn hand(self: *Handing, log: *std.ArrayList(api.Substitution), lanes: []Lane, users: u32) error{OutOfMemory}!*Options.Holding {
        const held = try std.heap.page_allocator.create(Options.Holding);
        held.* = .{ .users = .init(users) };
        held.arenas[0] = self.arena.state;
        self.arena = .init(std.heap.page_allocator);
        for (lanes, held.arenas[1..][0..lanes.len]) |*lane, *arena| {
            arena.* = lane.log.state;
            lane.log = .init(std.heap.page_allocator);
        }
        const batch: Options.Batch = .{ .entries = log.items, .first = self.handed, .held = held };
        self.handed += log.items.len;
        log.* = .empty;
        self.prefix.call(self.prefix.context, batch);
        return held;
    }

    /// Frees what was not handed over, while the lanes' log arenas are page-mapped.
    fn deinit(self: *Handing, lanes: []Lane) void {
        self.arena.deinit();
        for (lanes) |*lane| lane.log.deinit();
    }
};

pub const Full = struct {
    result: api.O1Result,
    /// Signals that keep a wire, ascending; position is the compacted wire ID.
    witness: []const api.SignalId,
    /// The reference's logged `no_private_inputs_witness`.
    private_inputs_witness: u32,
    /// The `--simplification_substitution` log: O1's equality and constant substitutions, then every linear
    /// substitution, pass by pass, in the pinned order; under `Options.prefix`, only the entries not handed over.
    log: []const api.Substitution,
};

/// `full_simplification` switches to the fewest-occurrences heuristic for clusters of this many rows or more
/// (and fewer than `max_cluster`).
pub const min_cluster = 350;
pub const max_cluster = 1000000;

const Held = struct { coefficient: u256, to: Map };

/// What a linear pass yields: substitutions in log order and the rows left over protected signals.
const Pass = struct {
    substitutions: std.ArrayList(Substitution) = .empty,
    remaining: std.ArrayList(Row) = .empty,
};

const State = struct {
    gpa: std.mem.Allocator,
    forbidden: Forbidden,
    old_heuristics: bool,
    signal_count: usize,
    log: *std.ArrayList(api.Substitution),
    /// Where `log` grows.
    log_list: std.mem.Allocator,
    /// Where the log's terms go.
    out: std.mem.Allocator,
    /// Scratch for the fewest-occurrences heuristic, indexed by signal: `deleted_symbols`.
    eliminated: std.DynamicBitSetUnmanaged,
    /// Scratch for `buildClusters`, indexed by signal, `none` between passes, so a round costs its rows only.
    signal_to_cluster: []u32,
    /// Scratch for one cluster, reset after it: what `simplifyCluster` keeps is copied to `gpa`.
    cluster: *std.heap.ArenaAllocator,
    /// Scratch for `nonOverlapping`, this thread's.
    signals: *Signals,
    /// `Signals.positions` of every lane's and this thread's, mapped for a pass.
    positions: []u32,
    /// Worker lanes for `parallelPass`; empty runs every pass on this thread.
    lanes: []Lane = &.{},
    /// Whether the lanes keep what a pass makes in their read arenas rather than their result arenas.
    lanes_read: bool = false,
    /// Whether a pass's substitutions go to the log alone, where the linear frame reads them: the first pass's.
    logged_only: bool = false,

    fn takeable(self: *const State, signal: api.SignalId) bool {
        return !self.forbidden.has(signal);
    }
};

fn lessSignal(_: void, left: api.SignalId, right: api.SignalId) bool {
    return left.index() < right.index();
}

/// Ascending signal. Map keys are unique, so an unstable sort gives the one order a stable sort would.
fn sortBySignal(comptime V: type, map: *std.AutoArrayHashMapUnmanaged(api.SignalId, V)) void {
    const Context = struct {
        keys: []const api.SignalId,
        pub fn lessThan(self: @This(), left: usize, right: usize) bool {
            return self.keys[left].index() < self.keys[right].index();
        }
    };
    map.sortUnstable(Context{ .keys = map.keys() });
    const keys = map.keys();
    for (keys[0..keys.len -| 1], keys[@min(keys.len, 1)..]) |left, right| std.debug.assert(left.index() < right.index());
}

/// `clear_signal_from_linear_not_normalized` of C for `out`, merged with an earlier substitution for `out`
/// (`treat_constraint_3`/`_4`): the C of the scaled difference of both right-hand sides, cleaned of zero
/// entries, written into `into` in one pass. Entry order is the reference's: the earlier right-hand side
/// first unless it is a lone constant, then the new signals of C. `added`, if given, receives the signals not in C.
/// C's signals are found through `Signals.slot`, which is zero again on return.
fn mergeConflict(gpa: std.mem.Allocator, table: *Signals, into: *Map, held: Held, c: Map, out: api.SignalId, added: ?*std.ArrayList(api.SignalId)) api.Failure!void {
    for (c.keys(), 1..) |signal, at| table.at(signal).slot = @intCast(at);
    defer for (c.keys()) |signal| {
        table.at(signal).slot = 0;
    };
    const at_out = table.at(out).slot;
    if (at_out == 0) return error.InvalidCircuit;
    const coefficient = c.values()[at_out - 1];
    if (coefficient == 0) return error.InvalidCircuit;
    const right = try field.prepare(field.neg(coefficient));
    const left = try field.prepare(held.coefficient);
    into.clearRetainingCapacity();
    try into.ensureTotalCapacity(gpa, held.to.count() + c.count());
    if (held.to.count() > 1) {
        // A signal of C met in the earlier right-hand side loses its slot, so the pass over C skips it.
        for (held.to.keys(), held.to.values()) |signal, value| {
            var merged = try field.mulPrepared(value, right);
            const own: ?u256 = if (signal == out) null else own: {
                const entry = table.at(signal);
                if (entry.slot == 0) break :own null;
                defer entry.slot = 0;
                break :own c.values()[entry.slot - 1];
            };
            if (own) |known| merged = field.sub(merged, try field.mulPrepared(known, left));
            if (merged == 0) continue;
            into.putAssumeCapacity(signal, merged);
            if (added) |list| if (own == null and signal != out) try list.append(gpa, signal);
        }
        for (c.keys(), c.values()) |signal, value| {
            if (signal == out or table.at(signal).slot == 0) continue;
            const merged = field.neg(try field.mulPrepared(value, left));
            if (merged != 0) into.putAssumeCapacity(signal, merged);
        }
        return;
    }
    // A lone constant earlier right-hand side is a number, so C keeps its own order.
    std.debug.assert(held.to.count() == 1 and held.to.keys()[0] == expression.constant);
    const number = try field.mulPrepared(held.to.values()[0], right);
    for (c.keys(), c.values()) |signal, value| {
        if (signal == out) continue;
        var merged = field.neg(try field.mulPrepared(value, left));
        if (signal == expression.constant) merged = field.add(merged, number);
        if (merged != 0) into.putAssumeCapacity(signal, merged);
    }
    if (table.at(expression.constant).slot == 0 and number != 0) {
        into.putAssumeCapacity(expression.constant, number);
        if (added) |list| try list.append(gpa, expression.constant);
    }
}

/// The C of the row being eliminated. A signal's coefficient is `scale` times its stored value, so a merge with an
/// earlier substitution (`treat_constraint_3`/`_4`), which rescales all of C, changes `scale` and rewrites only the
/// signals of the earlier right-hand side. Entries keep the reference's order in a doubly linked list.
const Work = struct {
    /// One past each live signal's node in `Signals.slot`, cleared by `release` before any other use of the slots.
    table: *Signals,
    keys: std.ArrayList(api.SignalId) = .empty,
    values: std.ArrayList(u256) = .empty,
    prev: std.ArrayList(u32) = .empty,
    next: std.ArrayList(u32) = .empty,
    /// Live nodes in no order, for scans; `at` is each node's position in it.
    live: std.ArrayList(u32) = .empty,
    at: std.ArrayList(u32) = .empty,
    head: u32 = none,
    tail: u32 = none,
    scale: u256 = 1,
    /// The inverse of `scale`.
    inverse: u256 = 1,
    /// Whether a stored value may be zero; only a loaded row's can, and the next merge drops them.
    zeroes: bool = false,

    fn load(self: *Work, gpa: std.mem.Allocator, c: Map) error{OutOfMemory}!void {
        self.release();
        inline for (.{ &self.keys, &self.values, &self.prev, &self.next, &self.live, &self.at }) |list| list.clearRetainingCapacity();
        self.head = none;
        self.tail = none;
        self.scale = 1;
        self.inverse = 1;
        self.zeroes = false;
        for (c.keys(), c.values()) |signal, value| {
            self.link(try self.node(gpa, signal, value), self.tail);
            if (value == 0) self.zeroes = true;
        }
    }

    fn count(self: *const Work) usize {
        return self.live.items.len;
    }

    fn contains(self: *const Work, signal: api.SignalId) bool {
        return self.table.at(signal).slot != 0;
    }

    fn slot(self: *const Work, signal: api.SignalId) ?u32 {
        const at = self.table.at(signal).slot;
        return if (at == 0) null else at - 1;
    }

    /// Clears the live signals' slots and forgets them.
    fn release(self: *Work) void {
        for (self.live.items) |id| self.table.at(self.keys.items[id]).slot = 0;
        self.live.clearRetainingCapacity();
    }

    fn signals(self: *const Work) WorkSignals {
        return .{ .work = self };
    }

    fn node(self: *Work, gpa: std.mem.Allocator, signal: api.SignalId, value: u256) error{OutOfMemory}!u32 {
        const id: u32 = @intCast(self.keys.items.len);
        try self.keys.append(gpa, signal);
        try self.values.append(gpa, value);
        try self.prev.append(gpa, none);
        try self.next.append(gpa, none);
        try self.at.append(gpa, @intCast(self.live.items.len));
        try self.live.append(gpa, id);
        self.table.at(signal).slot = id + 1;
        return id;
    }

    /// Links `id` after `after`, or first for `none`.
    fn link(self: *Work, id: u32, after: u32) void {
        const prev = self.prev.items;
        const next = self.next.items;
        const following = if (after == none) self.head else next[after];
        prev[id] = after;
        next[id] = following;
        if (after == none) self.head = id else next[after] = id;
        if (following == none) self.tail = id else prev[following] = id;
    }

    fn unlink(self: *Work, id: u32) void {
        const prev = self.prev.items[id];
        const next = self.next.items[id];
        if (prev == none) self.head = next else self.next.items[prev] = next;
        if (next == none) self.tail = prev else self.prev.items[next] = prev;
    }

    fn remove(self: *Work, id: u32) void {
        self.unlink(id);
        const position = self.at.items[id];
        const last = self.live.pop().?;
        if (last != id) {
            self.live.items[position] = last;
            self.at.items[last] = position;
        }
        self.table.at(self.keys.items[id]).slot = 0;
    }

    fn coefficient(self: *const Work, id: u32) error{NonCanonical}!u256 {
        return field.mul(self.values.items[id], self.scale);
    }

    /// Drops every zero stored value, the constant one too unless `keep_constant`.
    fn dropZeroes(self: *Work, keep_constant: bool) void {
        if (!self.zeroes) return;
        self.zeroes = false;
        var id = self.head;
        while (id != none) {
            const next = self.next.items[id];
            if (self.values.items[id] == 0 and !(keep_constant and self.keys.items[id] == expression.constant)) self.remove(id);
            id = next;
        }
    }

    /// `clear_signal_from_linear_not_normalized` of C for `out`, merged with the earlier substitution `held` for
    /// `out`: the C of the scaled difference of both right-hand sides, cleaned of zero entries. Its order is the
    /// reference's: the earlier right-hand side first unless it is a lone constant, then the other signals of C.
    /// `held_inverse` is the inverse of `held.coefficient`.
    fn merge(self: *Work, gpa: std.mem.Allocator, held: Held, held_inverse: u256, out: u32) api.Failure!void {
        const coefficient_out = try self.coefficient(out);
        if (coefficient_out == 0) return error.InvalidCircuit;
        // The merged C is `-held.coefficient * C + right * held.to`, with `right` the negated coefficient of `out`.
        self.scale = field.neg(try field.mul(held.coefficient, self.scale));
        self.inverse = field.neg(try field.mul(held_inverse, self.inverse));
        const factor = try field.prepare(try field.mul(field.neg(coefficient_out), self.inverse));
        self.remove(out);
        if (held.to.count() > 1) {
            self.dropZeroes(false);
            var placed: u32 = none;
            for (held.to.keys(), held.to.values()) |signal, value| {
                const added = try field.mulPrepared(value, factor);
                if (self.slot(signal)) |id| {
                    const merged = field.add(self.values.items[id], added);
                    if (merged == 0) {
                        self.remove(id);
                        continue;
                    }
                    self.values.items[id] = merged;
                    self.unlink(id);
                    self.link(id, placed);
                    placed = id;
                } else if (added != 0) {
                    const id = try self.node(gpa, signal, added);
                    self.link(id, placed);
                    placed = id;
                }
            }
            return;
        }
        // A lone constant earlier right-hand side is a number, so C keeps its own order.
        std.debug.assert(held.to.count() == 1 and held.to.keys()[0] == expression.constant);
        self.dropZeroes(true);
        const number = try field.mulPrepared(held.to.values()[0], factor);
        if (self.slot(expression.constant)) |id| {
            const merged = field.add(self.values.items[id], number);
            if (merged == 0) self.remove(id) else self.values.items[id] = merged;
        } else if (number != 0) {
            self.link(try self.node(gpa, expression.constant, number), self.tail);
        }
    }

    /// C as a map, in order, at exactly its size.
    fn map(self: *const Work, gpa: std.mem.Allocator, skip: u32) error{ OutOfMemory, NonCanonical }!Map {
        var result: Map = .empty;
        if (self.count() == 0) return result;
        try result.entries.setCapacity(gpa, self.count());
        result.entries.len = self.count();
        const prepared = try field.prepare(self.scale);
        var kept: usize = 0;
        var id = self.head;
        while (id != none) : (id = self.next.items[id]) {
            if (id == skip) continue;
            result.keys()[kept] = self.keys.items[id];
            result.values()[kept] = try field.mulPrepared(self.values.items[id], prepared);
            kept += 1;
        }
        result.entries.len = kept;
        try result.reIndex(gpa);
        return result;
    }

    /// The held substitution `clear_signal_from_linear_not_normalized` gives for `out` of C.
    fn clear(self: *const Work, gpa: std.mem.Allocator, out: u32) api.Failure!Held {
        const coefficient_out = try self.coefficient(out);
        if (coefficient_out == 0) return error.InvalidCircuit;
        var to = try self.map(gpa, out);
        try expression.ensureConstant(gpa, &to);
        return .{ .coefficient = field.neg(coefficient_out), .to = to };
    }
};

const WorkSignals = struct {
    work: *const Work,
    position: usize = 0,

    fn next(self: *WorkSignals) ?api.SignalId {
        if (self.position == self.work.live.items.len) return null;
        defer self.position += 1;
        return self.work.keys.items[self.work.live.items[self.position]];
    }
};

/// `take_signal_3`: the largest unprotected signal of C.
fn largest(state: *const State, c: Map) ?api.SignalId {
    var found: ?api.SignalId = null;
    for (c.keys()) |signal| {
        if (!state.takeable(signal)) continue;
        if (found == null or signal.index() > found.?.index()) found = signal;
    }
    return found;
}

/// Copies `source` into `into`, keeping its capacity.
fn copyInto(gpa: std.mem.Allocator, into: *Map, source: Map) error{OutOfMemory}!void {
    into.clearRetainingCapacity();
    try into.ensureTotalCapacity(gpa, source.count());
    for (source.keys(), source.values()) |signal, value| into.putAssumeCapacity(signal, value);
}

fn copyRow(gpa: std.mem.Allocator, into: *Row, source: Row) error{OutOfMemory}!void {
    try copyInto(gpa, &into.a, source.a);
    try copyInto(gpa, &into.b, source.b);
    try copyInto(gpa, &into.c, source.c);
}

/// `row` copied at exactly its size, for a row kept at rest.
fn exactRow(gpa: std.mem.Allocator, row: Row) error{OutOfMemory}!Row {
    return .{ .a = try expression.cloneExact(gpa, row.a), .b = try expression.cloneExact(gpa, row.b), .c = try expression.cloneExact(gpa, row.c) };
}

/// A row being rewritten under the frames, with its scratch in `work`, which the next row's `init` resets. Dropping an
/// entry rebuilds a map's index, so scratch kept across rows would keep every index it built.
const Rewrite = struct {
    gpa: std.mem.Allocator,
    row: Row = .{ .a = .empty, .b = .empty, .c = .empty },
    alias: Map = .empty,
    signals: std.ArrayList(api.SignalId) = .empty,

    fn init(work: *std.heap.ArenaAllocator) Rewrite {
        _ = work.reset(.retain_capacity);
        return .{ .gpa = work.allocator() };
    }
};

/// The held substitution `clear_signal_from_linear_not_normalized` gives for `out` of C.
fn clear(gpa: std.mem.Allocator, c: Map, out: api.SignalId) api.Failure!Held {
    const cleared = try constraint.clearSignalNotNormalized(gpa, .{ .a = .empty, .b = .empty, .c = c }, out);
    return .{ .coefficient = cleared.coefficient, .to = cleared.substitution.to };
}

/// `substitution_process_3`: rows from the last, each eliminating its largest unprotected signal. A row's C is
/// worked in `work`, merged into `spare` and swapped back.
fn process3(state: *State, rows: []const Row, holder: *std.AutoArrayHashMapUnmanaged(api.SignalId, Held), pass: *Pass) api.Failure!void {
    const gpa = state.cluster.allocator();
    var work: Map = .empty;
    var spare: Map = .empty;
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        if (!rows[index].isLinear()) return error.InvalidCircuit;
        try copyInto(gpa, &work, rows[index].c);
        while (work.count() != 0) {
            const out = largest(state, work) orelse {
                try pass.remaining.append(state.gpa, .{ .a = .empty, .b = .empty, .c = try expression.cloneExact(state.gpa, work) });
                break;
            };
            if (holder.get(out)) |held| {
                try mergeConflict(gpa, state.signals, &spare, held, work, out, null);
                std.mem.swap(Map, &work, &spare);
                continue;
            }
            try holder.put(gpa, out, try clear(gpa, work, out));
            break;
        }
    }
}

/// `SignalsInformation`'s occurrence counts, kept in `Signals`.
const Occurrences = struct {
    signals: *Signals,

    fn get(self: Occurrences, signal: api.SignalId) ?u32 {
        const seen = self.signals.at(signal).seen;
        return if (seen == 0) null else seen - 1;
    }

    fn put(self: Occurrences, signal: api.SignalId, count: u32) void {
        self.signals.at(signal).seen = count + 1;
    }

    fn remove(self: Occurrences, signal: api.SignalId) void {
        self.signals.at(signal).seen = 0;
    }
};

/// `SignalsInformation::remove_constraint`. Each row is forgotten once and counted once, so no count drops below zero.
fn forget(state: *const State, occurrences: *const Occurrences, c: Map) void {
    for (c.keys()) |signal| {
        if (!state.takeable(signal)) continue;
        const entry = occurrences.signals.at(signal);
        if (entry.seen == 0) continue;
        std.debug.assert(entry.seen > 1);
        entry.seen -= 1;
    }
}

const MapSignals = struct {
    keys: []const api.SignalId,
    position: usize = 0,

    fn next(self: *MapSignals) ?api.SignalId {
        if (self.position == self.keys.len) return null;
        defer self.position += 1;
        return self.keys[self.position];
    }
};

/// `take_signal_4`: an eliminated signal of C if there is one (the lowest; the reference takes the first its
/// hash map yields), else the unprotected signal of fewest occurrences, the largest among equals. `signals_of_c`
/// yields the signals of C in any order.
fn fewest(state: *const State, occurrences: *const Occurrences, signals_of_c: anytype) api.Failure!?api.SignalId {
    var eliminated: ?api.SignalId = null;
    var found: ?api.SignalId = null;
    var count: u32 = 0;
    var signals = signals_of_c;
    while (signals.next()) |signal| {
        if (!state.takeable(signal)) continue;
        if (state.eliminated.isSet(signal.index())) {
            if (eliminated == null or signal.index() < eliminated.?.index()) eliminated = signal;
            continue;
        }
        const seen = occurrences.get(signal) orelse return error.InvalidCircuit;
        if (found == null or seen < count or (seen == count and signal.index() > found.?.index())) {
            found = signal;
            count = seen;
        }
    }
    return eliminated orelse found;
}

/// `fewest` for a long C, whose signals wait in a heap in its order of preference. The counts and the eliminated
/// signals stay put while one row is worked, so a merge pushes only the signals it adds, and a signal that left C
/// is skipped when it surfaces.
const Fewest = struct {
    heap: std.ArrayList(Choice) = .empty,

    const Choice = struct { rank: u64, signal: api.SignalId };

    /// Eliminated signals first, lowest first, then fewest occurrences, largest first; null for a protected signal.
    fn rank(state: *const State, occurrences: *const Occurrences, signal: api.SignalId) api.Failure!?u64 {
        if (!state.takeable(signal)) return null;
        if (state.eliminated.isSet(signal.index())) return signal.index();
        const seen = occurrences.get(signal) orelse return error.InvalidCircuit;
        // A count is at most the cluster's rows, below `max_cluster`.
        std.debug.assert(seen < 1 << 31);
        return (1 << 63) | (@as(u64, seen) << 32) | (std.math.maxInt(u32) - @as(u32, @intCast(signal.index())));
    }

    /// Fills the heap with the signals `signals_of_c` yields.
    fn load(self: *Fewest, gpa: std.mem.Allocator, state: *const State, occurrences: *const Occurrences, signals_of_c: anytype) api.Failure!void {
        self.heap.clearRetainingCapacity();
        var signals = signals_of_c;
        while (signals.next()) |signal| {
            const ranked = try rank(state, occurrences, signal) orelse continue;
            try self.heap.append(gpa, .{ .rank = ranked, .signal = signal });
        }
        var at = self.heap.items.len / 2;
        while (at > 0) {
            at -= 1;
            self.down(at);
        }
    }

    /// Pushes the signals a merge added to C.
    fn push(self: *Fewest, gpa: std.mem.Allocator, state: *const State, occurrences: *const Occurrences, added: []const api.SignalId) api.Failure!void {
        for (added) |signal| {
            const ranked = try rank(state, occurrences, signal) orelse continue;
            try self.heap.append(gpa, .{ .rank = ranked, .signal = signal });
            var at = self.heap.items.len - 1;
            const items = self.heap.items;
            while (at > 0) {
                const parent = (at - 1) / 2;
                if (items[parent].rank <= items[at].rank) break;
                std.mem.swap(Choice, &items[parent], &items[at]);
                at = parent;
            }
        }
    }

    /// The preferred signal `c` holds; it leaves the heap, as it leaves C once merged or eliminated.
    fn next(self: *Fewest, c: anytype) ?api.SignalId {
        while (self.heap.items.len != 0) {
            const top = self.heap.items[0].signal;
            const last = self.heap.pop().?;
            if (self.heap.items.len != 0) {
                self.heap.items[0] = last;
                self.down(0);
            }
            if (c.contains(top)) return top;
        }
        return null;
    }

    fn down(self: *Fewest, start: usize) void {
        const items = self.heap.items;
        var at = start;
        while (true) {
            const left = 2 * at + 1;
            if (left >= items.len) return;
            const child = if (left + 1 < items.len and items[left + 1].rank < items[left].rank) left + 1 else left;
            if (items[at].rank <= items[child].rank) return;
            std.mem.swap(Choice, &items[at], &items[child]);
            at = child;
        }
    }
};

/// A C of at least this many signals picks through `Fewest` rather than a scan.
const fewest_heap_min = 64;

/// `substitution_process_4`: first every signal occurring in one row only, ascending, from that row; then the
/// remaining rows from the last. `holder` receives the eliminated signals in that order.
fn process4(state: *State, rows: []const Row, holder: *std.AutoArrayHashMapUnmanaged(api.SignalId, Held), pass: *Pass) api.Failure!void {
    const gpa = state.cluster.allocator();
    for (rows) |row| if (!row.isLinear()) return error.InvalidCircuit;
    // Rows the first phase took, which the second skips.
    var taken: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, rows.len);
    // The counts and each signal's first row, in `Signals`, which every signal met is cleared of at the end.
    const occurrences: Occurrences = .{ .signals = state.signals };
    var met: std.ArrayList(api.SignalId) = .empty;
    defer for (met.items) |signal| {
        const entry = state.signals.at(signal);
        entry.seen = 0;
        entry.first = 0;
    };
    for (rows, 0..) |row, position| {
        for (row.c.keys()) |signal| {
            if (!state.takeable(signal)) continue;
            const entry = state.signals.at(signal);
            if (entry.seen != 0) {
                entry.seen += 1;
            } else {
                try met.append(gpa, signal);
                entry.seen = 2;
                entry.first = @intCast(position);
            }
        }
    }
    var uniques: std.ArrayList(api.SignalId) = .empty;
    for (met.items) |signal| if (occurrences.get(signal) == 1) try uniques.append(gpa, signal);
    std.mem.sortUnstable(api.SignalId, uniques.items, {}, lessSignal);
    for (uniques.items) |signal| {
        const position = state.signals.at(signal).first;
        if (taken.isSet(position) or rows[position].isEmpty()) continue;
        const actual = rows[position].c;
        taken.set(position);
        forget(state, &occurrences, actual);
        try holder.put(gpa, signal, try clear(gpa, actual, signal));
        occurrences.remove(signal);
        state.eliminated.set(signal.index());
    }
    // A row's C is worked in `work` and merged into `spare`, until a C long against the substitution it merges
    // with moves to `lazy`, which rescales by a factor and needs the held coefficients inverted.
    var work: Map = .empty;
    var spare: Map = .empty;
    var lazy: Work = .{ .table = state.signals };
    defer lazy.release();
    var choice: Fewest = .{};
    var added: std.ArrayList(api.SignalId) = .empty;
    // The inverses of the held coefficients, by holder position, as far as a lazy merge has needed them.
    var held_inverses: std.ArrayList(u256) = .empty;
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        if (taken.isSet(index)) continue;
        try copyInto(gpa, &work, rows[index].c);
        forget(state, &occurrences, rows[index].c);
        var is_lazy = false;
        // `mergeConflict` finds C's signals through the slots a lazy C holds.
        defer if (is_lazy) lazy.release();
        var heaped = false;
        while (if (is_lazy) lazy.count() != 0 else work.count() != 0) {
            if (!heaped and (if (is_lazy) lazy.count() else work.count()) >= fewest_heap_min) {
                if (is_lazy) try choice.load(gpa, state, &occurrences, lazy.signals()) else try choice.load(gpa, state, &occurrences, MapSignals{ .keys = work.keys() });
                heaped = true;
            }
            const found = if (heaped)
                (if (is_lazy) choice.next(&lazy) else choice.next(&work))
            else if (is_lazy)
                try fewest(state, &occurrences, lazy.signals())
            else
                try fewest(state, &occurrences, MapSignals{ .keys = work.keys() });
            const out = found orelse {
                const c = if (is_lazy) try lazy.map(state.gpa, none) else try expression.cloneExact(state.gpa, work);
                try pass.remaining.append(state.gpa, .{ .a = .empty, .b = .empty, .c = c });
                break;
            };
            if (holder.getIndex(out)) |position| {
                const held = holder.values()[position];
                if (!is_lazy and work.count() >= lazy_min and work.count() > lazy_ratio * held.to.count()) {
                    try lazy.load(gpa, work);
                    is_lazy = true;
                }
                if (is_lazy) {
                    if (position >= held_inverses.items.len) try invert(gpa, holder, &held_inverses);
                    const nodes = lazy.keys.items.len;
                    try lazy.merge(gpa, held, held_inverses.items[position], lazy.slot(out).?);
                    if (heaped) try choice.push(gpa, state, &occurrences, lazy.keys.items[nodes..]);
                } else {
                    added.clearRetainingCapacity();
                    try mergeConflict(gpa, state.signals, &spare, held, work, out, if (heaped) &added else null);
                    std.mem.swap(Map, &work, &spare);
                    if (heaped) try choice.push(gpa, state, &occurrences, added.items);
                }
                continue;
            }
            state.eliminated.set(out.index());
            occurrences.remove(out);
            try holder.put(gpa, out, if (is_lazy) try lazy.clear(gpa, lazy.slot(out).?) else try clear(gpa, work, out));
            break;
        }
    }
}

/// A C of at least `lazy_min` signals and more than `lazy_ratio` times the substitution it merges with moves to
/// `Work`, where a merge costs about the substitution's length instead of C's.
const lazy_min = 64;
const lazy_ratio = 4;

/// Appends to `held_inverses` the inverse of every held coefficient past it, with one field inversion
/// (`multi_inv`). Substitutions are only appended to `holder`, so positions stay put.
fn invert(gpa: std.mem.Allocator, holder: *const std.AutoArrayHashMapUnmanaged(api.SignalId, Held), held_inverses: *std.ArrayList(u256)) api.Failure!void {
    const held = holder.values()[held_inverses.items.len..];
    const coefficients = try gpa.alloc(u256, held.len);
    for (held, coefficients) |entry, *coefficient| coefficient.* = entry.coefficient;
    try held_inverses.appendSlice(gpa, try inverses(gpa, coefficients));
}

/// `modular_arithmetic::multi_inv`: every inverse from one field inversion.
fn inverses(gpa: std.mem.Allocator, values: []const u256) api.Failure![]u256 {
    const partials = try gpa.alloc(u256, values.len + 1);
    partials[0] = 1;
    for (values, 0..) |value, index| partials[index + 1] = try field.mul(partials[index], value);
    var inverse = try field.div(1, partials[values.len]);
    const result = try gpa.alloc(u256, values.len);
    var index = values.len;
    while (index > 0) {
        index -= 1;
        result[index] = try field.mul(partials[index], inverse);
        inverse = try field.mul(inverse, values[index]);
    }
    return result;
}

/// `normalize_substitutions`: the factor each held right-hand side is scaled by, its coefficient's inverse, by holder
/// position; `nonOverlapping` scales them.
fn normalize(gpa: std.mem.Allocator, holder: *const std.AutoArrayHashMapUnmanaged(api.SignalId, Held)) api.Failure![]const u256 {
    const coefficients = try gpa.alloc(u256, holder.count());
    for (holder.values(), coefficients) |held, *coefficient| coefficient.* = held.coefficient;
    const factors = try inverses(gpa, coefficients);
    for (holder.keys(), holder.values()) |signal, held| {
        // A held right-hand side has a constant entry, so it is a number or linear, and either scales entrywise.
        std.debug.assert(held.to.contains(expression.constant));
        if (held.to.contains(signal)) return error.InvalidCircuit;
    }
    return factors;
}

/// Scratch of `process4` and `nonOverlapping` per signal of the cluster being simplified, zero outside them. A
/// signal's entry is at its position in `positions` when `owners` holds the signal there. The lanes share one
/// `positions`: the clusters they simplify at once share no signal but the constant, whose entry is kept apart.
const Signals = struct {
    positions: []u32 = &.{},
    entries: std.ArrayList(Entry) = .empty,
    owners: std.ArrayList(api.SignalId) = .empty,
    constant: Entry = .{},

    const Entry = struct {
        /// One past the position of the signal's done substitution.
        done: u32 = 0,
        /// One past the position of the signal's entry in the right-hand side being composed.
        slot: u32 = 0,
        /// One past the signal's occurrence count in `process4`, zero for none.
        seen: u32 = 0,
        /// The first row of `process4`'s cluster the signal occurs in.
        first: u32 = 0,
    };

    /// Starts a cluster of at most `count` signals besides the constant, every entry zero.
    fn begin(self: *Signals, positions: []u32, count: usize) error{OutOfMemory}!void {
        self.positions = positions;
        self.entries.clearRetainingCapacity();
        self.owners.clearRetainingCapacity();
        try self.entries.ensureTotalCapacity(std.heap.page_allocator, count);
        try self.owners.ensureTotalCapacity(std.heap.page_allocator, count);
        self.constant = .{};
    }

    inline fn at(self: *Signals, signal: api.SignalId) *Entry {
        if (signal == expression.constant) return &self.constant;
        const position = &self.positions[signal.index()];
        if (position.* < self.owners.items.len and self.owners.items[position.*] == signal) return &self.entries.items[position.*];
        position.* = @intCast(self.owners.items.len);
        self.owners.appendAssumeCapacity(signal);
        self.entries.appendAssumeCapacity(.{});
        return &self.entries.items[position.*];
    }

    fn deinit(self: *Signals) void {
        self.entries.deinit(std.heap.page_allocator);
        self.owners.deinit(std.heap.page_allocator);
        self.* = .{};
    }
};

/// Unmaps the tables of this thread and the lanes and their shared positions; a later pass maps them again.
fn releaseTables(state: *State) void {
    state.signals.deinit();
    for (state.lanes) |*lane| lane.signals.deinit();
    unmapTable(u32, &state.positions);
    api.settle();
}

/// `create_nonoverlapping_substitutions` (`steps` by ascending signal) or `_4` (`steps` newest first): each held
/// right-hand side normalized by its factor, with the earlier ones substituted in, in that order, each at exactly its
/// size in `keep`. `steps` lists holder positions.
fn nonOverlapping(gpa: std.mem.Allocator, keep: std.mem.Allocator, signals: *Signals, holder: *const std.AutoArrayHashMapUnmanaged(api.SignalId, Held), factors: []const u256, steps: []const u32) api.Failure![]Substitution {
    const done = try gpa.alloc(Substitution, steps.len);
    var filled: usize = 0;
    defer for (done[0..filled]) |substitution| {
        signals.at(substitution.from).done = 0;
    };
    var composing: Composing = .{};
    for (done, steps, 1..) |*substitution, position, step| {
        const signal = holder.keys()[position];
        substitution.* = .{ .from = signal, .to = try composing.run(gpa, keep, signals, done[0..filled], holder.values()[position].to, factors[position]) };
        signals.at(signal).done = @intCast(step);
        filled = step;
    }
    return done;
}

/// A right-hand side being composed, its entries in order, `Signals.slot` of each signal pointing at its live entry.
/// A removed signal leaves its entry behind, marked in `removed`.
const Composing = struct {
    keys: std.ArrayList(api.SignalId) = .empty,
    values: std.ArrayList(u256) = .empty,
    removed: std.ArrayList(bool) = .empty,
    live: usize = 0,

    /// `to` scaled by `factor` (`scale`), with every done substitution of a signal it had composed in, in the order of
    /// its signals (`apply_substitution` each: raw, so zero entries stay), at exactly its size in `keep`.
    fn run(self: *Composing, gpa: std.mem.Allocator, keep: std.mem.Allocator, signals: *Signals, done: []const Substitution, to: Map, factor: u256) api.Failure!Map {
        const first = for (to.keys(), 0..) |key, at| {
            if (signals.at(key).done != 0) break at;
        } else {
            var result = try expression.cloneExact(keep, to);
            try expression.scale(&result, factor);
            return result;
        };
        self.keys.clearRetainingCapacity();
        self.values.clearRetainingCapacity();
        self.removed.clearRetainingCapacity();
        try self.keys.appendSlice(gpa, to.keys());
        try self.values.ensureTotalCapacity(gpa, to.count());
        try self.removed.appendNTimes(gpa, false, to.count());
        self.live = to.count();
        const prepared_factor = try field.prepare(factor);
        for (to.values()) |value| self.values.appendAssumeCapacity(try field.mulPrepared(value, prepared_factor));
        for (self.keys.items, 1..) |key, at| signals.at(key).slot = @intCast(at);
        errdefer for (self.keys.items) |key| {
            signals.at(key).slot = 0;
        };
        for (to.keys()[first..]) |key| {
            const position = signals.at(key).done;
            if (position == 0) continue;
            const applied = done[position - 1].to;
            try self.add(gpa, signals, expression.constant, 0);
            const entry = signals.at(key);
            if (entry.slot == 0) continue;
            const at = entry.slot - 1;
            entry.slot = 0;
            self.removed.items[at] = true;
            self.live -= 1;
            const prepared = try field.prepare(self.values.items[at]);
            for (applied.keys(), applied.values()) |signal, coefficient| try self.add(gpa, signals, signal, try field.mulPrepared(coefficient, prepared));
            if (!applied.contains(expression.constant)) try self.add(gpa, signals, expression.constant, 0);
        }
        var result: Map = .empty;
        try result.entries.setCapacity(keep, self.live);
        result.entries.len = self.live;
        var kept: usize = 0;
        for (self.keys.items, self.values.items, self.removed.items) |key, value, removed| {
            if (removed) continue;
            signals.at(key).slot = 0;
            result.keys()[kept] = key;
            result.values()[kept] = value;
            kept += 1;
        }
        try result.reIndex(keep);
        return result;
    }

    /// `addTerm`: adds into the live entry of `signal`, or appends one.
    fn add(self: *Composing, gpa: std.mem.Allocator, signals: *Signals, signal: api.SignalId, value: u256) error{OutOfMemory}!void {
        const entry = signals.at(signal);
        if (entry.slot != 0) {
            self.values.items[entry.slot - 1] = field.add(self.values.items[entry.slot - 1], value);
            return;
        }
        try self.keys.append(gpa, signal);
        try self.values.append(gpa, value);
        try self.removed.append(gpa, false);
        self.live += 1;
        entry.slot = @intCast(self.keys.items.len);
    }
};

fn lessFrom(_: void, left: Substitution, right: Substitution) bool {
    return left.from.index() < right.from.index();
}

/// `full_simplification` of one cluster, appending its substitutions by ascending signal and its rows over
/// protected signals in elimination order. Under `State.logged_only` only the log keeps the substitutions.
fn simplifyCluster(state: *State, rows: []const Row, pass: *Pass) api.Failure!void {
    const gpa = state.cluster.allocator();
    const keep = if (state.logged_only) gpa else state.gpa;
    defer _ = state.cluster.reset(.{ .retain_with_limit = cluster_retained });
    var count: usize = 0;
    for (rows) |row| count += o1.termCount(row);
    try state.signals.begin(state.positions, count);
    const fewest_occurrences = rows.len >= min_cluster and rows.len < max_cluster and !state.old_heuristics;
    var holder: std.AutoArrayHashMapUnmanaged(api.SignalId, Held) = .empty;
    var done: []Substitution = undefined;
    if (fewest_occurrences) {
        try process4(state, rows, &holder, pass);
        for (holder.keys()) |signal| state.eliminated.unset(signal.index());
        const factors = try normalize(gpa, &holder);
        // `process4` holds the substitutions in elimination order: newest first is the holder backwards.
        const newest_first = try gpa.alloc(u32, holder.count());
        for (newest_first, 0..) |*position, step| position.* = @intCast(holder.count() - 1 - step);
        done = try nonOverlapping(gpa, keep, state.signals, &holder, factors, newest_first);
    } else {
        try process3(state, rows, &holder, pass);
        const factors = try normalize(gpa, &holder);
        const ascending = try gpa.alloc(u32, holder.count());
        for (ascending, 0..) |*position, step| position.* = @intCast(step);
        std.mem.sortUnstable(u32, ascending, holder.keys(), struct {
            fn less(keys: []const api.SignalId, left: u32, right: u32) bool {
                return keys[left].index() < keys[right].index();
            }
        }.less);
        done = try nonOverlapping(gpa, keep, state.signals, &holder, factors, ascending);
    }
    // Signals are unique, so an unstable sort gives the one order a stable sort would.
    std.mem.sortUnstable(Substitution, done, {}, lessFrom);
    for (done) |kept| {
        if (!state.logged_only) try pass.substitutions.append(state.gpa, kept);
        try state.log.append(state.log_list, .{ .signal = kept.from, .value = try algebra.combinationFrom(state.out, kept.to) });
    }
}

const none = std.math.maxInt(u32);

/// Bytes of the cluster scratch kept between clusters.
const cluster_retained = 64 << 20;

/// At most this many threads simplify the clusters of one pass.
const max_lanes = 12;

/// A pass over at least this many rows simplifies its clusters on `State.lanes`.
const parallel_pass_rows = 10_000;

/// One worker of `parallelPass`. Its arenas live until O2 ends, since the frames and rounds read the substitutions
/// and rows it keeps; the log's terms go to `log`, so the join takes only the entries.
const Lane = struct {
    /// A cluster's scratch, and the framings' work arena while no cluster is simplified.
    cluster: std.heap.ArenaAllocator,
    results: std.heap.ArenaAllocator,
    /// The rows of the band being read, then the first linear pass and the framing's scratch; see `run`.
    read: std.heap.ArenaAllocator,
    /// A child of O2's log allocator, never freed here: its memory belongs to the log. Page-mapped while
    /// `Handing` hands it over.
    log: std.heap.ArenaAllocator,
    /// `State.eliminated` for this lane; a cluster unsets what it sets, so the lane reuses it.
    eliminated: std.DynamicBitSetUnmanaged = .{},
    signals: Signals = .{},
    cluster_rows: std.ArrayList(Row) = .empty,

    fn init(signal_count: usize, log: std.mem.Allocator) error{OutOfMemory}!Lane {
        var lane: Lane = .{ .cluster = .init(std.heap.page_allocator), .results = .init(std.heap.page_allocator), .read = .init(std.heap.page_allocator), .log = .init(log) };
        errdefer lane.deinit();
        lane.eliminated = try .initEmpty(lane.results.allocator(), signal_count);
        return lane;
    }

    fn deinit(self: *Lane) void {
        self.signals.deinit();
        self.cluster.deinit();
        self.results.deinit();
        self.read.deinit();
    }
};

/// What one cluster of `parallelPass` yields, joined in cluster order.
const Outcome = struct {
    pass: Pass = .{},
    log: std.ArrayList(api.Substitution) = .empty,
    failure: ?api.Failure = null,
};

const Shared = struct {
    state: *const State,
    rows: []const Row,
    clusters: []const []const u32,
    /// Cluster positions, largest first.
    order: []const u32,
    outcomes: []Outcome,
    next: std.atomic.Value(usize) = .init(0),
};

fn worker(shared: *Shared, lane: *Lane) void {
    var state = shared.state.*;
    state.gpa = if (state.lanes_read) lane.read.allocator() else lane.results.allocator();
    state.out = lane.log.allocator();
    state.log_list = state.gpa;
    state.cluster = &lane.cluster;
    state.signals = &lane.signals;
    state.eliminated = lane.eliminated;
    state.lanes = &.{};
    while (true) {
        const position = shared.next.fetchAdd(1, .monotonic);
        if (position >= shared.order.len) return;
        const index = shared.order[position];
        const outcome = &shared.outcomes[index];
        state.log = &outcome.log;
        lane.cluster_rows.clearRetainingCapacity();
        for (shared.clusters[index]) |member| lane.cluster_rows.append(state.gpa, shared.rows[member]) catch |err| {
            outcome.failure = err;
            break;
        };
        if (outcome.failure != null) continue;
        simplifyCluster(&state, lane.cluster_rows.items, &outcome.pass) catch |err| {
            outcome.failure = err;
        };
    }
}

/// `linear_simplification` on the reference's thread pool: every cluster on some lane, largest first, then the
/// results in cluster order, as a pass on one thread would append them. The order and the outcomes go to `scratch`.
fn parallelPass(state: *State, scratch: std.mem.Allocator, rows: []const Row, clusters: []const []const u32) api.Failure!Pass {
    const gpa = state.gpa;
    const order = try scratch.alloc(u32, clusters.len);
    for (order, 0..) |*position, index| position.* = @intCast(index);
    std.mem.sortUnstable(u32, order, clusters, struct {
        fn larger(all: []const []const u32, left: u32, right: u32) bool {
            return all[left].len > all[right].len or (all[left].len == all[right].len and left < right);
        }
    }.larger);
    const outcomes = try scratch.alloc(Outcome, clusters.len);
    @memset(outcomes, .{});
    var shared: Shared = .{ .state = state, .rows = rows, .clusters = clusters, .order = order, .outcomes = outcomes };
    const threads = try scratch.alloc(std.Thread, state.lanes.len - 1);
    var started: usize = 0;
    for (threads, state.lanes[1..]) |*thread, *lane| {
        thread.* = std.Thread.spawn(.{}, worker, .{ &shared, lane }) catch break;
        started += 1;
    }
    worker(&shared, &state.lanes[0]);
    for (threads[0..started]) |thread| thread.join();

    var pass: Pass = .{};
    for (outcomes) |outcome| if (outcome.failure) |failure| return failure;
    for (outcomes) |outcome| {
        try pass.substitutions.appendSlice(gpa, outcome.pass.substitutions.items);
        try pass.remaining.appendSlice(gpa, outcome.pass.remaining.items);
        try state.log.appendSlice(state.log_list, outcome.log.items);
    }
    return pass;
}

/// Every row's `signalsOf` list, at `offsets[row]` in `flat` with `lengths[row]` entries.
const RowSignals = struct {
    rows: []const Row,
    offsets: []const usize,
    lengths: []u32,
    flat: []api.SignalId,

    fn fill(self: *const RowSignals, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
        for (begin..end) |index| {
            const list = o1.signalsInto(self.rows[index], self.flat[self.offsets[index]..self.offsets[index + 1]]);
            self.lengths[index] = @intCast(list.len);
        }
    }

    fn of(self: *const RowSignals, index: usize) []const api.SignalId {
        return self.flat[self.offsets[index]..][0..self.lengths[index]];
    }
};

/// O1's `buildClusters` over every row of `rows` into `gpa`, with the signal table kept in `state`. The rows' signal
/// lists are listed on the lanes first; the merges stay in row order on this thread.
fn buildClusters(state: *State, gpa: std.mem.Allocator, rows: []const Row) api.Failure![]const []const u32 {
    // A small pass, as in most later rounds, lists into `gpa` rather than paying a map and unmap per array.
    const scratch = if (rows.len < parallel_rows) gpa else std.heap.page_allocator;
    const offsets = try scratch.alloc(usize, rows.len + 1);
    defer scratch.free(offsets);
    var total: usize = 0;
    for (rows, offsets[0..rows.len]) |row, *offset| {
        offset.* = total;
        total += o1.termCount(row);
    }
    offsets[rows.len] = total;
    const lengths = try scratch.alloc(u32, rows.len);
    defer scratch.free(lengths);
    const flat = try scratch.alloc(api.SignalId, total);
    defer scratch.free(flat);
    const listing: RowSignals = .{ .rows = rows, .offsets = offsets, .lengths = lengths, .flat = flat };
    try forRows(state.lanes, gpa, rows.len, &listing, RowSignals.fill);

    var chains: o1.Chains = .{};
    try chains.ensureUnusedCapacity(gpa, rows.len);
    var touched: std.ArrayList(api.SignalId) = .empty;
    for (rows, 0..) |row, member| {
        if (row.isEmpty()) continue;
        const dest = try chains.add(gpa, @intCast(member));
        for (listing.of(member)) |signal| {
            const previous = state.signal_to_cluster[signal.index()];
            state.signal_to_cluster[signal.index()] = dest;
            if (previous != none) chains.merge(previous, dest) else try touched.append(gpa, signal);
        }
    }
    for (touched.items) |signal| state.signal_to_cluster[signal.index()] = none;
    return chains.collect(gpa);
}

/// `linear_simplification`: `build_clusters` over `rows`, then every cluster in cluster order. The clusters of a
/// large pass are unmapped at its end.
fn linearPass(state: *State, rows: []const Row) api.Failure!Pass {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    // A small pass, as in most later rounds, keeps them in `state.gpa` rather than paying a map and unmap.
    const scratch = if (rows.len < parallel_rows) state.gpa else arena.allocator();
    var pass: Pass = .{};
    const clusters_start = api.phases.begin();
    const clusters = try buildClusters(state, scratch, rows);
    if (state.lanes_read and api.phases.enabled) {
        api.phases.end("o2.first.clusters", clusters_start);
        var widest: usize = 0;
        for (clusters) |cluster| widest = @max(widest, cluster.len);
        api.phases.count("o2.first.clusters", clusters.len);
        api.phases.count("o2.first.max_cluster_rows", widest);
    }
    if (state.lanes.len > 1 and clusters.len > 1 and rows.len >= parallel_pass_rows) return parallelPass(state, scratch, rows, clusters);
    var cluster_rows: std.ArrayList(Row) = .empty;
    for (clusters) |cluster| {
        cluster_rows.clearRetainingCapacity();
        for (cluster) |member| try cluster_rows.append(scratch, rows[member]);
        try simplifyCluster(state, cluster_rows.items, &pass);
    }
    return pass;
}

/// A substitution frame indexed by signal: `slots` holds a position in `values`, or `none`.
const Frame = FrameOf(Map);
/// The linear frame, whose right-hand sides are the first pass's log entries.
const TermFrame = FrameOf([]const api.Term);

fn FrameOf(comptime Value: type) type {
    return struct {
        slots: []u32,
        values: std.ArrayList(Value) = .empty,

        /// `slots` is mapped on its own, so `deinit` unmaps it before the scratch arena goes.
        fn init(lanes: []Lane, gpa: std.mem.Allocator, signal_count: usize) error{OutOfMemory}!@This() {
            const slots = try mapTable(u32, signal_count);
            errdefer std.heap.page_allocator.free(slots);
            try setAll(u32, lanes, gpa, slots, none);
            return .{ .slots = slots };
        }

        fn deinit(self: *@This()) void {
            unmapTable(u32, &self.slots);
        }

        fn get(self: *const @This(), signal: api.SignalId) ?Value {
            const slot = self.slots[signal.index()];
            return if (slot == none) null else self.values.items[slot];
        }

        /// A later right-hand side for the same signal replaces the earlier one.
        fn put(self: *@This(), gpa: std.mem.Allocator, signal: api.SignalId, to: Value) error{OutOfMemory}!void {
            const slot = &self.slots[signal.index()];
            if (slot.* != none) {
                self.values.items[slot.*] = to;
                return;
            }
            slot.* = @intCast(self.values.items.len);
            try self.values.append(gpa, to);
        }

        /// `fast_encoded_constraint_substitution` with this frame, returning whether any substitution applied.
        /// Frames are flat, so application order is immaterial.
        fn apply(self: *const @This(), gpa: std.mem.Allocator, row: *Row, signals: *std.ArrayList(api.SignalId)) api.Failure!bool {
            try o1.signalsOf(gpa, row.*, signals);
            var applied = false;
            for (signals.items) |signal| {
                const to = self.get(signal) orelse continue;
                try constraint.substitute(gpa, row, .{ .from = signal, .to = to });
                applied = true;
            }
            return applied;
        }
    };
}

/// `SignalToConstraints`: per signal the storage rows it reached, first occurrences in order. A signal stays a
/// key once added, even when no row keeps it, and keeps its wire (`rebuild_witness`). The rows of the first
/// storage are `first[offsets[s]..offsets[s + 1]]`, ascending; rows reached later follow in `later`. `offsets` and
/// `first` are mapped on their own, unmapped by `release` once no row is looked up.
const Occurring = struct {
    offsets: []u32,
    first: []u32,
    later: std.AutoHashMapUnmanaged(api.SignalId, std.ArrayList(u32)) = .empty,
    /// The (signal, row) pairs in `later`.
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    present: std.DynamicBitSetUnmanaged,

    /// With the lanes, the rows are counted and listed in chunks with atomic adds per signal, and each signal's rows
    /// sorted after.
    fn init(lanes: []Lane, gpa: std.mem.Allocator, signal_count: usize, storage: []const Row) api.Failure!Occurring {
        if (lanes.len < 2 or storage.len < @max(parallel_rows, 1)) return initSerial(gpa, signal_count, storage);
        var present: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, signal_count);
        var offsets = try mapTable(u32, signal_count + 1);
        errdefer unmapTable(u32, &offsets);
        try setAll(u32, lanes, gpa, offsets, 0);
        var listing: Listing = .{ .storage = storage, .offsets = offsets, .cursor = offsets[1..] };
        try forRows(lanes, gpa, storage.len, &listing, Listing.count);
        // The counts summed into offsets per part of `signal_part` signals, whole words of `present`, then the
        // parts' sums, then each part from the sum before it.
        var summing: Summing = .{ .offsets = offsets, .present = &present, .sums = try gpa.alloc(u64, (signal_count + signal_part - 1) / signal_part), .cursor = try mapTable(u32, signal_count) };
        defer unmapTable(u32, &summing.cursor);
        try forParts(lanes, gpa, summing.sums.len, &summing, Summing.total);
        var total: u64 = 0;
        for (summing.sums) |*sum| {
            total += sum.*;
            sum.* = total - sum.*;
        }
        if (total > std.math.maxInt(u32)) return error.CapacityExceeded;
        try forParts(lanes, gpa, summing.sums.len, &summing, Summing.prefix);
        listing.first = try mapTable(u32, offsets[signal_count]);
        errdefer unmapTable(u32, &listing.first);
        listing.cursor = summing.cursor;
        try forRows(lanes, gpa, storage.len, &listing, Listing.fill);
        try forRows(lanes, gpa, signal_count, &listing, Listing.sort);
        return .{ .offsets = offsets, .first = listing.first, .present = present };
    }

    fn initSerial(gpa: std.mem.Allocator, signal_count: usize, storage: []const Row) api.Failure!Occurring {
        var present: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, signal_count);
        var offsets = try mapTable(u32, signal_count + 1);
        errdefer unmapTable(u32, &offsets);
        @memset(offsets, 0);
        // The last row counted per signal, so a signal in several factors of one row counts once.
        var last = try mapTable(u32, signal_count);
        defer unmapTable(u32, &last);
        @memset(last, none);
        for (storage, 0..) |row, position| {
            const id: u32 = @intCast(position);
            for ([_]Map{ row.a, row.b, row.c }) |map| for (map.keys()) |signal| {
                if (signal == expression.constant or last[signal.index()] == id) continue;
                last[signal.index()] = id;
                present.set(signal.index());
                offsets[signal.index() + 1] += 1;
            };
        }
        for (offsets[1..], offsets[0 .. offsets.len - 1]) |*offset, previous| {
            offset.* = std.math.add(u32, offset.*, previous) catch return error.CapacityExceeded;
        }
        const first = try mapTable(u32, offsets[signal_count]);
        const cursor = last;
        @memcpy(cursor, offsets[0..signal_count]);
        for (storage, 0..) |row, position| {
            const id: u32 = @intCast(position);
            for ([_]Map{ row.a, row.b, row.c }) |map| for (map.keys()) |signal| {
                if (signal == expression.constant) continue;
                const at = &cursor[signal.index()];
                if (at.* > offsets[signal.index()] and first[at.* - 1] == id) continue;
                first[at.*] = id;
                at.* += 1;
            };
        }
        return .{ .offsets = offsets, .first = first, .present = present };
    }

    /// `init`'s sums over the counts in `offsets[1..]`, and each signal's first position in `cursor`.
    const Summing = struct {
        offsets: []u32,
        present: *std.DynamicBitSetUnmanaged,
        /// Per part, its sum, then the sum of the parts before it.
        sums: []u64,
        cursor: []u32,

        fn total(self: *Summing, _: *Lane, part: usize) void {
            const begin = part * signal_part;
            const end = @min(begin + signal_part, self.cursor.len);
            var sum: u64 = 0;
            for (self.offsets[begin + 1 .. end + 1], begin..) |count, index| {
                if (count != 0) self.present.set(index);
                sum += count;
            }
            self.sums[part] = sum;
        }

        fn prefix(self: *Summing, _: *Lane, part: usize) void {
            const begin = part * signal_part;
            const end = @min(begin + signal_part, self.cursor.len);
            var sum: u32 = @intCast(self.sums[part]);
            for (self.offsets[begin + 1 .. end + 1], self.cursor[begin..end]) |*offset, *first| {
                first.* = sum;
                sum += offset.*;
                offset.* = sum;
            }
        }
    };

    /// `init` on the lanes: a row adds itself once to each of its signals at that signal's atomic cursor.
    const Listing = struct {
        storage: []const Row,
        offsets: []u32,
        /// The count per signal, then the next free position of each signal in `first`.
        cursor: []u32,
        first: []u32 = &.{},

        /// Each signal of `row` once, in factor order; `body(signal)` for each.
        fn each(row: Row, context: anytype, comptime body: fn (@TypeOf(context), usize) void) void {
            const maps = [_]Map{ row.a, row.b, row.c };
            for (maps, 0..) |map, factor| for (map.keys()) |signal| {
                if (signal == expression.constant) continue;
                const earlier = for (maps[0..factor]) |other| {
                    if (other.contains(signal)) break true;
                } else false;
                if (!earlier) body(context, signal.index());
            };
        }

        fn count(self: *Listing, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
            for (self.storage[begin..end]) |row| each(row, self.cursor, struct {
                fn add(cursor: []u32, index: usize) void {
                    _ = @atomicRmw(u32, &cursor[index], .Add, 1, .monotonic);
                }
            }.add);
        }

        fn fill(self: *Listing, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
            for (self.storage[begin..end], begin..) |row, position| {
                const At = struct {
                    listing: *Listing,
                    id: u32,

                    fn put(at: @This(), index: usize) void {
                        at.listing.first[@atomicRmw(u32, &at.listing.cursor[index], .Add, 1, .monotonic)] = at.id;
                    }
                };
                each(row, At{ .listing = self, .id = @intCast(position) }, At.put);
            }
        }

        fn sort(self: *Listing, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
            for (begin..end) |index| {
                const rows = self.first[self.offsets[index]..self.offsets[index + 1]];
                if (rows.len > 1) std.mem.sortUnstable(u32, rows, {}, std.sort.asc(u32));
            }
        }
    };

    fn release(self: *Occurring) void {
        unmapTable(u32, &self.offsets);
        unmapTable(u32, &self.first);
    }

    fn firstRows(self: *const Occurring, signal: api.SignalId) []const u32 {
        return self.first[self.offsets[signal.index()]..self.offsets[signal.index() + 1]];
    }

    /// Appends the rows `signal` reached, in order, to `list`.
    fn rowsOf(self: *const Occurring, gpa: std.mem.Allocator, signal: api.SignalId, list: *std.ArrayList(u32)) error{OutOfMemory}!void {
        try list.appendSlice(gpa, self.firstRows(signal));
        if (self.later.get(signal)) |rows| try list.appendSlice(gpa, rows.items);
    }

    fn add(self: *Occurring, gpa: std.mem.Allocator, signal: api.SignalId, row: u32) error{OutOfMemory}!void {
        self.present.set(signal.index());
        const rows = self.firstRows(signal);
        var low: usize = 0;
        var high: usize = rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (rows[middle] < row) low = middle + 1 else high = middle;
        }
        if (low < rows.len and rows[low] == row) return;
        const key = (@as(u64, signal.index()) << 32) | row;
        if ((try self.seen.getOrPut(gpa, key)).found_existing) return;
        const entry = try self.later.getOrPut(gpa, signal);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(gpa, row);
    }

    /// Marks the signals of a row stored after the rounds; no later lookup reads its rows.
    fn mark(self: *Occurring, row: Row) void {
        for ([_]Map{ row.a, row.b, row.c }) |map| {
            for (map.keys()) |signal| if (signal != expression.constant) self.present.set(signal.index());
        }
    }
};

/// `apply_substitution_to_map`: every substitution, in order, on the storage rows its signal reached; rows
/// that become linear are taken out of storage, in the order they first did.
fn applyToStorage(gpa: std.mem.Allocator, storage: []Row, occurring: *Occurring, substitutions: []const Substitution) api.Failure![]Row {
    var linear_ids: std.ArrayList(u32) = .empty;
    var targets: std.ArrayList(u32) = .empty;
    var keys: std.ArrayList(api.SignalId) = .empty;
    for (substitutions) |substitution| {
        if (!occurring.present.isSet(substitution.from.index())) continue;
        targets.clearRetainingCapacity();
        try occurring.rowsOf(gpa, substitution.from, &targets);
        keys.clearRetainingCapacity();
        try keys.appendSlice(gpa, substitution.to.keys());
        for (targets.items) |id| {
            const row = &storage[id];
            try constraint.substitute(gpa, row, substitution);
            try constraint.fix(gpa, row);
            if (row.isLinear()) try linear_ids.append(gpa, id);
            for (keys.items) |signal| try occurring.add(gpa, signal, id);
        }
    }
    var linear: std.ArrayList(Row) = .empty;
    for (linear_ids.items) |id| {
        const row = storage[id];
        if (row.isEmpty()) continue;
        try linear.append(gpa, row);
        storage[id] = .{ .a = .empty, .b = .empty, .c = .empty };
    }
    return linear.items;
}

/// A loop over this many rows or more runs in chunks on the lanes.
const parallel_rows = 10_000;
const row_chunk = 2048;

/// Runs `body(context, lane, part)` once for every part in `[0, parts)`, the parts taken in order by the lanes.
fn forParts(lanes: []Lane, gpa: std.mem.Allocator, parts: usize, context: anytype, comptime body: fn (@TypeOf(context), *Lane, usize) void) error{OutOfMemory}!void {
    const Context = @TypeOf(context);
    const Parts = struct {
        context: Context,
        parts: usize,
        next: std.atomic.Value(usize) = .init(0),

        fn work(self: *@This(), lane: *Lane) void {
            while (true) {
                const part = self.next.fetchAdd(1, .monotonic);
                if (part >= self.parts) return;
                body(self.context, lane, part);
            }
        }
    };
    var shared: Parts = .{ .context = context, .parts = parts };
    const threads = try gpa.alloc(std.Thread, lanes.len - 1);
    var started: usize = 0;
    for (threads, lanes[1..]) |*thread, *lane| {
        thread.* = std.Thread.spawn(.{}, Parts.work, .{ &shared, lane }) catch break;
        started += 1;
    }
    shared.work(&lanes[0]);
    for (threads[0..started]) |thread| thread.join();
}

/// Elements per part of `setAll` and of the passes over the signals.
const signal_part = 1 << 16;

/// `@memset(items, value)`, on the lanes in parts of `signal_part` elements for a large table, whose new pages each
/// lane then touches at once.
fn setAll(comptime T: type, lanes: []Lane, gpa: std.mem.Allocator, items: []T, value: T) error{OutOfMemory}!void {
    if (lanes.len < 2 or items.len < 2 * signal_part) return @memset(items, value);
    const Parts = struct {
        items: []T,
        value: T,

        fn set(self: *const @This(), _: *Lane, part: usize) void {
            const begin = part * signal_part;
            @memset(self.items[begin..@min(begin + signal_part, self.items.len)], self.value);
        }
    };
    try forParts(lanes, gpa, (items.len + signal_part - 1) / signal_part, &Parts{ .items = items, .value = value }, Parts.set);
}

/// A table of `run` mapped on its own, so it can be unmapped at its last use: the scratch arena returns nothing
/// before O2 ends.
fn mapTable(comptime T: type, count: usize) error{OutOfMemory}![]T {
    return std.heap.page_allocator.alloc(T, count);
}

/// Unmaps a table of `mapTable` and leaves it empty, so a later call does nothing.
fn unmapTable(comptime T: type, table: *[]T) void {
    std.heap.page_allocator.free(table.*);
    table.* = &.{};
}

/// Runs `body(context, allocator, begin, end)` over the rows `[0, count)`: on this thread with `gpa`, or in chunks of
/// `row_chunk` on the lanes with each lane's result arena. A chunk stops at its first failure; the failure of the
/// lowest failing chunk is returned, as a loop on one thread would stop at it.
fn forRows(lanes: []Lane, gpa: std.mem.Allocator, count: usize, context: anytype, comptime body: fn (@TypeOf(context), std.mem.Allocator, usize, usize) api.Failure!void) api.Failure!void {
    const Context = @TypeOf(context);
    const Body = struct {
        fn call(self: Context, results: std.mem.Allocator, _: std.mem.Allocator, _: *std.heap.ArenaAllocator, begin: usize, end: usize) api.Failure!void {
            return body(self, results, begin, end);
        }
    };
    return forReadRows(lanes, gpa, gpa, 0, count, context, Body.call);
}

/// `forRows` over the rows `[first, end)`, chunked from `first`, whose body also gets `read` on this thread or the
/// lane's read arena, and a work arena: a new one on this thread, or the lane's cluster arena, which no cluster uses
/// meanwhile, so a chunk reuses the pages the lane's earlier chunks touched.
fn forReadRows(lanes: []Lane, gpa: std.mem.Allocator, read: std.mem.Allocator, first: usize, end: usize, context: anytype, comptime body: fn (@TypeOf(context), std.mem.Allocator, std.mem.Allocator, *std.heap.ArenaAllocator, usize, usize) api.Failure!void) api.Failure!void {
    if (lanes.len < 2 or end - first < @max(parallel_rows, 1)) {
        var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer work.deinit();
        return body(context, gpa, read, &work, first, end);
    }
    const Context = @TypeOf(context);
    const Chunks = struct {
        context: Context,
        first: usize,
        end: usize,
        failures: []?api.Failure,

        fn work(self: *const @This(), lane: *Lane, chunk: usize) void {
            const begin = self.first + chunk * row_chunk;
            body(self.context, lane.results.allocator(), lane.read.allocator(), &lane.cluster, begin, @min(begin + row_chunk, self.end)) catch |err| {
                self.failures[chunk] = err;
            };
        }
    };
    const failures = try gpa.alloc(?api.Failure, (end - first + row_chunk - 1) / row_chunk);
    @memset(failures, null);
    const chunks: Chunks = .{ .context = context, .first = first, .end = end, .failures = failures };
    try forParts(lanes, gpa, failures.len, &chunks, Chunks.work);
    for (failures) |failure| if (failure) |err| return err;
}

/// Clusters per part of `parallelEqualities`.
const cluster_part = 2048;

/// `o1.simplifyEqualities` on the lanes, in parts of `cluster_part` clusters: each part's lists grow in its lane's
/// cluster arena and its retained rows in the lane's result arena, and the parts join in part order. A part stops
/// at its first failure; the failure of the lowest failing part is returned.
fn parallelEqualities(
    lanes: []Lane,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    out: std.mem.Allocator,
    source: EqualitySource,
    clusters: []const []const u32,
    forbidden: Forbidden,
    representative: []?api.SignalId,
    retained: *std.ArrayList(o1.Retained),
    log: *std.ArrayList(api.Substitution),
) api.Failure!void {
    const Parts = struct {
        source: EqualitySource,
        clusters: []const []const u32,
        forbidden: Forbidden,
        representative: []?api.SignalId,
        aliases: []api.Term,
        lists: []o1.EqualityLists,
        failures: []?api.Failure,

        fn work(self: *const @This(), lane: *Lane, part: usize) void {
            const begin = part * cluster_part;
            const end = @min(begin + cluster_part, self.clusters.len);
            for (self.clusters[begin..end], self.aliases[begin..end]) |cluster, *alias| {
                o1.equalityCluster(lane.cluster.allocator(), lane.results.allocator(), self.source, cluster, self.forbidden, self.representative, alias, &self.lists[part]) catch |err| {
                    self.failures[part] = err;
                    return;
                };
            }
        }
    };
    const part_count = (clusters.len + cluster_part - 1) / cluster_part;
    const parts: Parts = .{
        .source = source,
        .clusters = clusters,
        .forbidden = forbidden,
        .representative = representative,
        .aliases = try out.alloc(api.Term, clusters.len),
        .lists = try scratch.alloc(o1.EqualityLists, part_count),
        .failures = try scratch.alloc(?api.Failure, part_count),
    };
    @memset(parts.lists, .{});
    @memset(parts.failures, null);
    try forParts(lanes, scratch, part_count, &parts, Parts.work);
    for (parts.failures) |failure| if (failure) |err| return err;
    var count: usize = 0;
    for (parts.lists) |lists| count += lists.singles.items.len + lists.larger.items.len;
    // Larger clusters run on the reference's thread pool and are logged after every one-row cluster.
    try log.ensureUnusedCapacity(out, count);
    for (parts.lists) |lists| log.appendSliceAssumeCapacity(lists.singles.items);
    for (parts.lists) |lists| log.appendSliceAssumeCapacity(lists.larger.items);
    for (parts.lists) |lists| try retained.appendSlice(gpa, lists.retained.items);
    for (lanes) |*lane| _ = lane.cluster.reset(.{ .retain_with_limit = cluster_retained });
}

/// `o1.buildClusters` over the equality rows on the lanes. A cluster is a component of the signals the rows join,
/// and `build_clusters` lists each by the slot of its newest row, so the clusters here are listed by their last
/// row. A cluster's rows are ascending rather than in chain order: `o1.equalityCluster` sorts their signals.
const EqualityClusters = struct {
    pairs: []const [2]api.SignalId,
    /// The equality rows, ascending.
    members: []const u32,
    /// Per signal, its union-find parent, or `none` at a root, the least signal of its component; then, at a
    /// root, its cluster.
    parent: []u32,
    /// Per root, one past the position in `members` of its component's last row.
    last: []u32,
    /// Per position in `members`, its row's root, then its cluster.
    of: []u32,
    /// Per part of `row_chunk` positions, how many clusters end in it, then the first of them.
    heads: []u32,
    /// Per cluster, its row count, then the next free position in `flat`.
    cursor: []u32 = &.{},
    /// Per cluster, where its rows start in `flat`, and the end last.
    starts: []u32 = &.{},
    flat: []u32 = &.{},
    clusters: [][]const u32 = &.{},

    fn run(lanes: []Lane, gpa: std.mem.Allocator, pairs: []const [2]api.SignalId, members: []const u32, signal_count: usize) error{OutOfMemory}![]const []const u32 {
        const parts = (members.len + row_chunk - 1) / row_chunk;
        var self: EqualityClusters = .{
            .pairs = pairs,
            .members = members,
            .parent = try gpa.alloc(u32, signal_count),
            .last = try gpa.alloc(u32, signal_count),
            .of = try gpa.alloc(u32, members.len),
            .heads = try gpa.alloc(u32, parts),
        };
        try forParts(lanes, gpa, (signal_count + signal_part - 1) / signal_part, &self, blank);
        try forParts(lanes, gpa, parts, &self, unite);
        try forParts(lanes, gpa, parts, &self, settle);
        try forParts(lanes, gpa, parts, &self, ends);
        var cluster_count: u32 = 0;
        for (self.heads) |*first| {
            cluster_count += first.*;
            first.* = cluster_count - first.*;
        }
        self.cursor = try gpa.alloc(u32, cluster_count);
        @memset(self.cursor, 0);
        try forParts(lanes, gpa, parts, &self, number);
        try forParts(lanes, gpa, parts, &self, tally);
        self.starts = try gpa.alloc(u32, @as(usize, cluster_count) + 1);
        var start: u32 = 0;
        for (self.cursor, self.starts[0..cluster_count]) |*next, *first| {
            first.* = start;
            start += next.*;
            next.* = first.*;
        }
        self.starts[cluster_count] = start;
        self.flat = try gpa.alloc(u32, members.len);
        try forParts(lanes, gpa, parts, &self, fill);
        self.clusters = try gpa.alloc([]const u32, cluster_count);
        try forParts(lanes, gpa, (cluster_count + row_chunk - 1) / row_chunk, &self, list);
        return self.clusters;
    }

    fn positions(self: *const EqualityClusters, part: usize) []const u32 {
        const begin = part * row_chunk;
        return self.members[begin..@min(begin + row_chunk, self.members.len)];
    }

    fn blank(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * signal_part;
        const end = @min(begin + signal_part, self.parent.len);
        @memset(self.parent[begin..end], none);
        @memset(self.last[begin..end], 0);
    }

    /// The root of `signal`, halving its path; a write lost to another lane only leaves the path longer, since
    /// every parent is a lesser signal of the same component.
    fn find(self: *const EqualityClusters, signal: u32) u32 {
        var current = signal;
        while (true) {
            const next = @atomicLoad(u32, &self.parent[current], .monotonic);
            if (next == none) return current;
            const after = @atomicLoad(u32, &self.parent[next], .monotonic);
            if (after == none) return next;
            @atomicStore(u32, &self.parent[current], after, .monotonic);
            current = after;
        }
    }

    /// Joins the components of each row's two signals, the greater root under the lesser.
    fn unite(self: *EqualityClusters, _: *Lane, part: usize) void {
        for (self.positions(part)) |member| {
            var left: u32 = @intCast(self.pairs[member][0].index());
            var right: u32 = @intCast(self.pairs[member][1].index());
            while (true) {
                left = self.find(left);
                right = self.find(right);
                if (left == right) break;
                const high = @max(left, right);
                const low = @min(left, right);
                if (@cmpxchgWeak(u32, &self.parent[high], none, low, .monotonic, .monotonic) == null) break;
                left = high;
                right = low;
            }
        }
    }

    fn settle(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        for (self.positions(part), self.of[begin..][0..self.positions(part).len], begin..) |member, *of, position| {
            of.* = self.find(@intCast(self.pairs[member][0].index()));
            _ = @atomicRmw(u32, &self.last[of.*], .Max, @intCast(position + 1), .monotonic);
        }
    }

    fn ends(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        var heads: u32 = 0;
        for (self.of[begin..][0..self.positions(part).len], begin..) |of, position| {
            if (self.last[of] == position + 1) heads += 1;
        }
        self.heads[part] = heads;
    }

    /// Numbers the clusters by their last rows; no root's parent is read after `settle`.
    fn number(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        var next = self.heads[part];
        for (self.of[begin..][0..self.positions(part).len], begin..) |of, position| {
            if (self.last[of] != position + 1) continue;
            self.parent[of] = next;
            next += 1;
        }
    }

    fn tally(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        for (self.of[begin..][0..self.positions(part).len]) |*of| {
            of.* = self.parent[of.*];
            _ = @atomicRmw(u32, &self.cursor[of.*], .Add, 1, .monotonic);
        }
    }

    fn fill(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        for (self.positions(part), self.of[begin..][0..self.positions(part).len]) |member, of| {
            self.flat[@atomicRmw(u32, &self.cursor[of], .Add, 1, .monotonic)] = member;
        }
    }

    /// Each cluster's rows, ascending.
    fn list(self: *EqualityClusters, _: *Lane, part: usize) void {
        const begin = part * row_chunk;
        const end = @min(begin + row_chunk, self.clusters.len);
        for (self.clusters[begin..end], begin..) |*cluster, index| {
            const rows = self.flat[self.starts[index]..self.starts[index + 1]];
            if (rows.len > 1) std.mem.sortUnstable(u32, rows, {}, std.sort.asc(u32));
            cluster.* = rows;
        }
    }
};

/// Deletes every signal with a representative; a chunk of `row_chunk` signals sets whole words of `deleted`.
const Aliased = struct {
    representative: []const ?api.SignalId,
    deleted: *std.DynamicBitSetUnmanaged,

    fn delete(self: *const Aliased, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
        for (self.representative[begin..end], begin..) |target, index| if (target != null) self.deleted.set(index);
    }
};

const Kind = enum { constant_equality, equality, linear, non_linear };

/// `Reading.kinds` into the kind lists, in raw row order: an equality row by its raw index, any other by its slot.
/// A chunk of `row_chunk` rows fills its part of each list from `Reading.kinds_in`, and of `sources` the non-linear
/// rows' raw indexes, and lists in `kept` its equalities between protected signals, with their C terms copied.
const Sorting = struct {
    reading: *const Reading,
    raw: *const Raw,
    forbidden: Forbidden,
    lists: [4][]u32,
    /// Parallel to the non-linear list.
    sources: []u32,
    /// Per chunk.
    kept: []std.ArrayList(EqualitySource.Kept),

    fn fill(self: *Sorting, gpa: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
        if (begin == end) return;
        const chunk = begin / row_chunk;
        var next = self.reading.kinds_in[chunk];
        var slot = self.reading.slots[chunk];
        for (self.reading.kinds[begin..end], begin..) |kind, index| {
            const at = &next[@backingInt(kind)];
            if (kind == .equality) {
                self.lists[@backingInt(kind)][at.*] = @intCast(index);
                at.* += 1;
                const pair = self.reading.pairs[index];
                if (self.forbidden.has(pair[0]) and self.forbidden.has(pair[1])) {
                    var walk: Raw.Walk = .init(self.raw, index);
                    const raw = walk.row();
                    const c = try gpa.alloc(api.Term, raw.c.len);
                    for (c, raw.c) |*copy, entry| copy.* = .{ .signal = raw.place(entry.signal), .coefficient = entry.coefficient };
                    try self.kept[chunk].append(gpa, .{ .index = @intCast(index), .c = .{ .terms = c } });
                }
                continue;
            }
            if (kind == .non_linear) self.sources[at.*] = @intCast(index);
            self.lists[@backingInt(kind)][at.*] = @intCast(slot);
            at.* += 1;
            slot += 1;
        }
    }
};

/// The raw rows are read in at most this many bands, each at least `band_min_rows` long.
const read_bands = 8;
const band_min_rows = 100 * parallel_rows;

/// The raw rows read into maps, equality rows as their two signals, and each row's `map_tree` list. Only the
/// other rows get a slot in `rows`, in row order; the linear ones are read into the read arenas, the non-linear ones
/// left empty for the framing to read.
const Reading = struct {
    raw: *const Raw,
    signal_count: usize,
    pairs: [][2]api.SignalId,
    kinds: []Kind,
    /// Per chunk of `row_chunk` raw rows, how many get a slot, then the first slot.
    slots: []usize,
    /// Per chunk, how many rows of each kind it holds, then the first position of each in its kind's list.
    kinds_in: [][4]u32,
    rows: []Row = &.{},

    fn classify(self: *Reading, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
        var walk: Raw.Walk = .init(self.raw, begin);
        for (self.pairs[begin..end], self.kinds[begin..end], begin..) |*pair, *kind, position| {
            const raw = walk.row();
            const combinations = [_][]const api.Term{ raw.a, raw.b, raw.c };
            for (combinations) |terms| try (api.LinearCombination{ .terms = terms }).validate();
            for (combinations) |terms| {
                for (terms) |entry| if (raw.place(entry.signal).index() >= self.signal_count) return error.InvalidCircuit;
            }
            if (equalityOf(raw)) |signals| {
                pair.* = signals;
                kind.* = .equality;
                self.kinds_in[position / row_chunk][@backingInt(Kind.equality)] += 1;
                continue;
            }
            self.slots[position / row_chunk] += 1;
            // `map_tree` as `o1.classify`, equalities aside; the signals of a raw row are distinct.
            const linear = raw.a.len == 0 and raw.b.len == 0;
            const constant = for (raw.c) |entry| {
                if (entry.signal == expression.constant) break true;
            } else false;
            kind.* = if (linear and raw.c.len == @as(usize, if (constant) 2 else 1)) .constant_equality else if (linear) .linear else .non_linear;
            self.kinds_in[position / row_chunk][@backingInt(kind.*)] += 1;
        }
    }

    fn read(self: *Reading, _: std.mem.Allocator, into: std.mem.Allocator, _: *std.heap.ArenaAllocator, begin: usize, end: usize) api.Failure!void {
        if (begin == end) return;
        var slot = self.slots[begin / row_chunk];
        var walk: Raw.Walk = .init(self.raw, begin);
        for (self.kinds[begin..end]) |kind| {
            const raw = walk.row();
            if (kind == .equality) continue;
            self.rows[slot] = if (kind == .non_linear) .{ .a = .empty, .b = .empty, .c = .empty } else try raw.read(into);
            slot += 1;
        }
    }
};

/// The constant-equality rows under the single-assignment frame, each then kept when its signal is protected or
/// solved for it, on the lanes in chunks of `row_chunk` rows. Only the frame, the kept rows and the log, which the
/// caller fills in row order, depend on the order.
const Constants = struct {
    rows: []Row,
    members: []const u32,
    representative: []const ?api.SignalId,
    forbidden: Forbidden,
    outcomes: []Solved,

    const Solved = union(enum) {
        kept: Row,
        cleared: struct { signal: api.SignalId, to: Map, value: api.LinearCombination },
        /// Under the frame (`aliasing`) or after; a loop on one thread frames every row before it solves any.
        failed: struct { err: api.Failure, aliasing: bool },
    };

    /// The failure a loop on one thread would meet first: the lowest row failing under the frame, else the lowest
    /// row failing after.
    fn run(self: *Constants, lanes: []Lane, gpa: std.mem.Allocator, log: std.mem.Allocator) api.Failure!void {
        if (lanes.len < 2 or self.members.len < @max(parallel_rows, 1)) {
            self.solve(gpa, log, 0, self.members.len);
        } else {
            try forParts(lanes, gpa, (self.members.len + row_chunk - 1) / row_chunk, self, part);
        }
        var later: ?api.Failure = null;
        for (self.outcomes) |outcome| if (outcome == .failed) {
            if (outcome.failed.aliasing) return outcome.failed.err;
            if (later == null) later = outcome.failed.err;
        };
        if (later) |err| return err;
    }

    fn part(self: *Constants, lane: *Lane, index: usize) void {
        const begin = index * row_chunk;
        self.solve(lane.results.allocator(), lane.log.allocator(), begin, @min(begin + row_chunk, self.members.len));
    }

    /// The rows `[begin, end)`, each stopping at its failure.
    fn solve(self: *Constants, gpa: std.mem.Allocator, log: std.mem.Allocator, begin: usize, end: usize) void {
        var alias: Map = .empty;
        var signals: std.ArrayList(api.SignalId) = .empty;
        for (self.members[begin..end], self.outcomes[begin..end]) |index, *outcome| {
            const row = &self.rows[index];
            const aliased = o1.applyAliases(gpa, row, self.representative, &alias, &signals) catch |err| {
                outcome.* = .{ .failed = .{ .err = err, .aliasing = true } };
                continue;
            };
            if (aliased) constraint.fix(gpa, row) catch |err| {
                outcome.* = .{ .failed = .{ .err = err, .aliasing = true } };
                continue;
            };
            outcome.* = self.clear(gpa, log, row.*, &signals) catch |err| .{ .failed = .{ .err = err, .aliasing = false } };
        }
    }

    fn clear(self: *const Constants, gpa: std.mem.Allocator, log: std.mem.Allocator, row: Row, signals: *std.ArrayList(api.SignalId)) api.Failure!Solved {
        try o1.signalsOf(gpa, row, signals);
        const signal = signals.pop() orelse return error.InvalidCircuit;
        if (self.forbidden.has(signal)) return .{ .kept = try exactRow(gpa, row) };
        const cleared = try constraint.clearSignal(gpa, row, signal);
        return .{ .cleared = .{ .signal = signal, .to = cleared.to, .value = try algebra.combinationFrom(log, cleared.to) } };
    }
};

/// Entries a factor of `Fused` holds in place and finds by scanning; a longer factor moves to the work allocator and
/// finds its signals by an index.
const fused_small = 32;

/// A row under the frames as `o1.applyAliases`, `Frame.apply` and `constraint.fix` leave it, worked on each factor's
/// entries in insertion order: a substituted entry leaves a hole, so the others keep their positions, and a lookup
/// scans a short factor or reads a long one's index. A row that `fix` would fold between frames goes back to those
/// functions, which then start from the row as it was.
const Fused = struct {
    factors: [3]Factor = undefined,
    /// The signals of the row a pass's frame maps.
    found: std.ArrayList(api.SignalId) = .empty,
    /// Where long factors, their indexes and `found` grow; the caller resets it before each row.
    gpa: std.mem.Allocator = undefined,

    const hole: api.SignalId = @fromBackingInt(none);

    const Factor = struct {
        small_keys: [fused_small]api.SignalId,
        small_values: [fused_small]u256,
        /// The entries, in `small_*` or grown in the work allocator.
        keys: []api.SignalId,
        values: []u256,
        len: usize,
        /// Each signal's position, for a factor longer than `fused_small`.
        index: std.AutoHashMapUnmanaged(api.SignalId, u32),
        indexed: bool,

        fn load(self: *Factor, gpa: std.mem.Allocator, map: Map) error{OutOfMemory}!void {
            self.len = map.count();
            self.indexed = false;
            if (self.len <= fused_small) {
                self.keys = &self.small_keys;
                self.values = &self.small_values;
            } else {
                self.keys = try gpa.alloc(api.SignalId, 2 * self.len);
                self.values = try gpa.alloc(u256, 2 * self.len);
            }
            @memcpy(self.keys[0..self.len], map.keys());
            @memcpy(self.values[0..self.len], map.values());
            if (self.len > fused_small) try self.reIndex(gpa);
        }

        fn reIndex(self: *Factor, gpa: std.mem.Allocator) error{OutOfMemory}!void {
            self.index = .empty;
            self.indexed = true;
            try self.index.ensureTotalCapacity(gpa, @intCast(self.len));
            for (self.keys[0..self.len], 0..) |signal, at| if (signal != hole) self.index.putAssumeCapacity(signal, @intCast(at));
        }

        fn find(self: *const Factor, signal: api.SignalId) ?usize {
            if (self.indexed) return if (self.index.get(signal)) |at| at else null;
            return std.mem.indexOfScalar(api.SignalId, self.keys[0..self.len], signal);
        }

        fn append(self: *Factor, gpa: std.mem.Allocator, signal: api.SignalId, value: u256) error{OutOfMemory}!void {
            if (self.len == self.keys.len) {
                const keys = try gpa.alloc(api.SignalId, 2 * self.len);
                const values = try gpa.alloc(u256, 2 * self.len);
                @memcpy(keys[0..self.len], self.keys[0..self.len]);
                @memcpy(values[0..self.len], self.values[0..self.len]);
                self.keys = keys;
                self.values = values;
            }
            self.keys[self.len] = signal;
            self.values[self.len] = value;
            self.len += 1;
            if (self.indexed) {
                try self.index.put(gpa, signal, @intCast(self.len - 1));
            } else if (self.len > fused_small) {
                try self.reIndex(gpa);
            }
        }

        /// `expression.addTerm`.
        fn add(self: *Factor, gpa: std.mem.Allocator, signal: api.SignalId, value: u256) error{OutOfMemory}!void {
            if (self.find(signal)) |at| {
                self.values[at] = field.add(self.values[at], value);
                return;
            }
            try self.append(gpa, signal, field.add(0, value));
        }

        fn drop(self: *Factor, at: usize) void {
            if (self.indexed) _ = self.index.remove(self.keys[at]);
            self.keys[at] = hole;
        }

        /// `expression.removeZeroes`, the holes with the zero entries.
        fn removeZeroes(self: *Factor, gpa: std.mem.Allocator) error{OutOfMemory}!void {
            var kept: usize = 0;
            for (self.keys[0..self.len], self.values[0..self.len]) |signal, value| {
                if (signal == hole or value == 0) continue;
                self.keys[kept] = signal;
                self.values[kept] = value;
                kept += 1;
            }
            self.len = kept;
            if (self.indexed) try self.reIndex(gpa);
        }

        fn constantOnly(self: *const Factor) bool {
            return self.len == 1 and self.keys[0] == expression.constant;
        }

        /// The factor at exactly its size, as `expression.cloneExact`; it holds no hole.
        fn exact(self: *const Factor, gpa: std.mem.Allocator) error{OutOfMemory}!Map {
            var copy: Map = .empty;
            if (self.len == 0) return copy;
            try copy.entries.setCapacity(gpa, self.len);
            copy.entries.len = self.len;
            @memcpy(copy.keys(), self.keys[0..self.len]);
            @memcpy(copy.values(), self.values[0..self.len]);
            try copy.reIndex(gpa);
            return copy;
        }
    };

    /// The frame of one pass: the single-assignment frame as each signal's representative, a `Frame` or a
    /// `TermFrame`.
    const Source = union(enum) { aliases: []const ?api.SignalId, frame: *const Frame, terms: *const TermFrame };

    /// Takes `row`, growing in `gpa`.
    fn load(self: *Fused, gpa: std.mem.Allocator, row: Row) error{OutOfMemory}!void {
        self.gpa = gpa;
        self.found = .empty;
        for (&self.factors, [_]Map{ row.a, row.b, row.c }) |*factor, map| try factor.load(gpa, map);
    }

    /// Substitutes every signal of the row that `source` maps, ascending, as `constraint.substitute` does: each
    /// factor gets its constant entry, then a factor holding the signal drops it and adds its right-hand side scaled.
    /// With `fix`, the row is fixed after when any substitution applied. Returns false when that fix would fold.
    fn pass(self: *Fused, source: Source, fix: bool) api.Failure!bool {
        self.found.clearRetainingCapacity();
        for (&self.factors) |*factor| for (factor.keys[0..factor.len]) |signal| {
            if (signal == hole) continue;
            const mapped = switch (source) {
                .aliases => |representative| representative[signal.index()] != null,
                .frame => |frame| frame.slots[signal.index()] != none,
                .terms => |frame| frame.slots[signal.index()] != none,
            };
            if (mapped) try self.found.append(self.gpa, signal);
        };
        if (self.found.items.len == 0) return true;
        std.mem.sortUnstable(api.SignalId, self.found.items, {}, lessSignal);
        for (&self.factors) |*factor| {
            if (factor.find(expression.constant) == null) try factor.append(self.gpa, expression.constant, 0);
        }
        var previous = hole;
        for (self.found.items) |signal| {
            if (signal == previous) continue;
            previous = signal;
            var alias = [1]api.SignalId{undefined};
            const keys: []const api.SignalId, const values: []const u256, const terms: []const api.Term = switch (source) {
                .aliases => |representative| blk: {
                    alias[0] = representative[signal.index()].?;
                    break :blk .{ &alias, &.{1}, &.{} };
                },
                .frame => |frame| blk: {
                    const to = frame.values.items[frame.slots[signal.index()]];
                    break :blk .{ to.keys(), to.values(), &.{} };
                },
                .terms => |frame| .{ &.{}, &.{}, frame.values.items[frame.slots[signal.index()]] },
            };
            for (&self.factors) |*factor| {
                const at = factor.find(signal) orelse continue;
                const prepared = try field.prepare(factor.values[at]);
                factor.drop(at);
                for (keys, values) |key, coefficient| try factor.add(self.gpa, key, try field.mulPrepared(coefficient, prepared));
                for (terms) |entry| try factor.add(self.gpa, entry.signal, try field.mulPrepared(expression.residue(entry.coefficient), prepared));
            }
        }
        if (fix) {
            for (&self.factors) |*factor| try factor.removeZeroes(self.gpa);
            if (self.factors[0].len == 0 or self.factors[1].len == 0) {
                self.factors[0].len = 0;
                self.factors[1].len = 0;
            } else if (self.factors[0].constantOnly() or self.factors[1].constantOnly()) {
                return false;
            }
        }
        return true;
    }

    /// The row into `gpa` at its size, fixed first with `fix`; a fold is done by `constraint.fix` in the work
    /// allocator.
    fn finish(self: *Fused, gpa: std.mem.Allocator, fix: bool) api.Failure!Row {
        if (fix) {
            for (&self.factors) |*factor| try factor.removeZeroes(self.gpa);
            if (self.factors[0].len == 0 or self.factors[1].len == 0) {
                self.factors[0].len = 0;
                self.factors[1].len = 0;
            } else if (self.factors[0].constantOnly() or self.factors[1].constantOnly()) {
                var row: Row = .{ .a = try self.factors[0].exact(self.gpa), .b = try self.factors[1].exact(self.gpa), .c = try self.factors[2].exact(self.gpa) };
                try constraint.fix(self.gpa, &row);
                return exactRow(gpa, row);
            }
        }
        return .{ .a = try self.factors[0].exact(gpa), .b = try self.factors[1].exact(gpa), .c = try self.factors[2].exact(gpa) };
    }
};

/// Linear rows per part of `LinearFraming.run` on the lanes: a long row costs quadratically in its terms to rewrite.
const linear_part = 64;

/// The linear rows under the equality and constant frames. A row they rewrite is rewritten in a work arena and
/// copied back at its size into `read` or its lane's read arena, which are reset after the framing.
const LinearFraming = struct {
    rows: []Row,
    members: []const u32,
    representative: []const ?api.SignalId,
    constant_frame: *const Frame,
    failures: []?api.Failure = &.{},

    /// On the lanes in parts of `linear_part` rows; the failure of the lowest failing part is returned.
    fn run(self: *LinearFraming, lanes: []Lane, gpa: std.mem.Allocator, read: std.mem.Allocator) api.Failure!void {
        if (lanes.len < 2 or self.members.len <= linear_part) {
            var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer work.deinit();
            return self.apply(read, &work, 0, self.members.len);
        }
        self.failures = try gpa.alloc(?api.Failure, (self.members.len + linear_part - 1) / linear_part);
        @memset(self.failures, null);
        try forParts(lanes, gpa, self.failures.len, self, part);
        for (self.failures) |failure| if (failure) |err| return err;
    }

    fn part(self: *LinearFraming, lane: *Lane, index: usize) void {
        const begin = index * linear_part;
        self.apply(lane.read.allocator(), &lane.cluster, begin, @min(begin + linear_part, self.members.len)) catch |err| {
            self.failures[index] = err;
        };
    }

    fn apply(self: *const LinearFraming, read: std.mem.Allocator, work: *std.heap.ArenaAllocator, begin: usize, end: usize) api.Failure!void {
        var fused: Fused = .{};
        for (self.members[begin..end]) |index| {
            const row = &self.rows[index];
            if (!self.rewrites(row.*)) continue;
            _ = work.reset(.retain_capacity);
            try fused.load(work.allocator(), row.*);
            if (try fused.pass(.{ .aliases = self.representative }, true) and try fused.pass(.{ .frame = self.constant_frame }, true)) {
                row.* = try fused.finish(read, false);
                continue;
            }
            var rewrite: Rewrite = .init(work);
            try copyRow(rewrite.gpa, &rewrite.row, row.*);
            if (try o1.applyAliases(rewrite.gpa, &rewrite.row, self.representative, &rewrite.alias, &rewrite.signals)) try constraint.fix(rewrite.gpa, &rewrite.row);
            if (try self.constant_frame.apply(rewrite.gpa, &rewrite.row, &rewrite.signals)) try constraint.fix(rewrite.gpa, &rewrite.row);
            row.* = try exactRow(read, rewrite.row);
        }
    }

    /// Whether either frame maps a signal of `row`.
    fn rewrites(self: *const LinearFraming, row: Row) bool {
        for ([_]Map{ row.a, row.b, row.c }) |map| for (map.keys()) |signal| {
            if (self.representative[signal.index()] != null or self.constant_frame.slots[signal.index()] != none) return true;
        };
        return false;
    }
};

/// The non-linear rows, read from the raw circuit, under the equality, constant and linear frames, each fixed.
const Framing = struct {
    rows: []Row,
    members: []const u32,
    /// Parallel to `members`, their raw rows.
    sources: []const u32,
    raw: *const Raw,
    representative: []const ?api.SignalId,
    constant_frame: *const Frame,
    linear_frame: *const TermFrame,

    /// A row is read, rewritten when a frame maps a signal of it and fixed in `work`, then copied into `gpa` at its
    /// size.
    fn apply(self: *Framing, gpa: std.mem.Allocator, _: std.mem.Allocator, work: *std.heap.ArenaAllocator, begin: usize, end: usize) api.Failure!void {
        if (begin == end) return;
        var fused: Fused = .{};
        var walk: Raw.Walk = .init(self.raw, self.sources[begin]);
        for (self.members[begin..end], self.sources[begin..end]) |index, source| {
            const row = &self.rows[index];
            walk.seek(source);
            _ = work.reset(.retain_capacity);
            row.* = try walk.row().read(work.allocator());
            if (!self.rewrites(row.*)) {
                try constraint.fix(work.allocator(), row);
                row.* = try exactRow(gpa, row.*);
                continue;
            }
            try fused.load(work.allocator(), row.*);
            _ = try fused.pass(.{ .aliases = self.representative }, false);
            _ = try fused.pass(.{ .frame = self.constant_frame }, false);
            _ = try fused.pass(.{ .terms = self.linear_frame }, false);
            row.* = try fused.finish(gpa, true);
        }
    }

    /// Whether any frame maps a signal of `row`.
    fn rewrites(self: *const Framing, row: Row) bool {
        for ([_]Map{ row.a, row.b, row.c }) |map| for (map.keys()) |signal| {
            if (self.representative[signal.index()] != null or self.constant_frame.slots[signal.index()] != none or self.linear_frame.slots[signal.index()] != none) return true;
        };
        return false;
    }
};

/// `algebra.publish` of every non-empty storage row into `out`: the rows in one block, their terms in one block per
/// chunk of `row_chunk` storage rows.
const Publishing = struct {
    storage: []const Row,
    /// Per chunk, how many rows it publishes, then where they start.
    rows: []usize,
    /// Per chunk, how many terms it publishes.
    terms: []usize,
    published: []api.Constraint = &.{},
    blocks: [][]api.Term = &.{},

    fn count(self: *Publishing, _: std.mem.Allocator, begin: usize, end: usize) api.Failure!void {
        for (self.storage[begin..end], begin..) |row, position| {
            if (row.isEmpty()) continue;
            self.rows[position / row_chunk] += 1;
            self.terms[position / row_chunk] += row.a.count() + row.b.count() + row.c.count();
        }
    }

    /// The rows `[begin, end)`; those of `begin`'s chunk before it are counted from their headers alone.
    fn fill(self: *Publishing, _: std.mem.Allocator, _: std.mem.Allocator, _: *std.heap.ArenaAllocator, begin: usize, end: usize) api.Failure!void {
        if (begin == end) return;
        var kept = self.rows[begin / row_chunk];
        var block = self.blocks[begin / row_chunk];
        for (self.storage[begin - begin % row_chunk .. begin]) |row| {
            if (row.isEmpty()) continue;
            kept += 1;
            block = block[row.a.count() + row.b.count() + row.c.count() ..];
        }
        for (self.storage[begin..end], begin..) |row, position| {
            if (position % row_chunk == 0) block = self.blocks[position / row_chunk];
            if (row.isEmpty()) continue;
            self.published[kept] = .{ .a = combination(&block, row.a), .b = combination(&block, row.b), .c = combination(&block, row.c), .span = null };
            kept += 1;
        }
    }

    /// `algebra.combinationFrom` into the front of `block`, which then starts after it.
    fn combination(block: *[]api.Term, map: Map) api.LinearCombination {
        const terms = block.*[0..map.count()];
        block.* = block.*[terms.len..];
        for (terms, map.keys(), map.values()) |*entry, signal, coefficient|
            entry.* = .{ .signal = signal, .coefficient = expression.element(coefficient) };
        return .{ .terms = terms };
    }
};

/// `is_equality` of a validated raw row: its two non-constant signals, ascending, when C is exactly those with
/// opposite coefficients and A and B are empty.
fn equalityOf(raw: Raw.Placed) ?[2]api.SignalId {
    if (raw.a.len != 0 or raw.b.len != 0 or raw.c.len != 2) return null;
    const first = raw.c[0];
    const second = raw.c[1];
    if (first.signal == expression.constant or second.signal == expression.constant) return null;
    if (field.neg(expression.residue(second.coefficient)) != expression.residue(first.coefficient)) return null;
    // Placing keeps the order of the signals, the constant one aside.
    const low, const high = if (first.signal.index() < second.signal.index()) .{ first.signal, second.signal } else .{ second.signal, first.signal };
    return .{ raw.place(low), raw.place(high) };
}

/// `algebra.mapFrom` of terms already validated, each signal placed at `offset`, at exactly their size.
fn mapOf(gpa: std.mem.Allocator, terms: []const api.Term, offset: u32) error{OutOfMemory}!Map {
    var map: Map = .empty;
    if (terms.len == 0) return map;
    try map.entries.setCapacity(gpa, terms.len);
    map.entries.len = terms.len;
    for (map.keys(), map.values(), terms) |*signal, *value, entry| {
        signal.* = api.RawRows.place(entry.signal, offset);
        value.* = expression.residue(entry.coefficient);
    }
    try map.reIndex(gpa);
    return map;
}

/// The raw rows `run` reads: `circuit.constraints`, or without them the rows `circuit.rows` places.
const Raw = struct {
    constraints: []const api.Constraint,
    view: ?api.RawRows,

    fn of(circuit: api.RawCircuit) Raw {
        return .{ .constraints = circuit.constraints, .view = circuit.rows };
    }

    fn count(self: *const Raw) usize {
        return if (self.view) |view| view.count else self.constraints.len;
    }

    /// A raw row as its terms, whose signals are placed at `offset`.
    const Placed = struct {
        a: []const api.Term,
        b: []const api.Term,
        c: []const api.Term,
        offset: u32 = 0,

        fn place(self: Raw.Placed, signal: api.SignalId) api.SignalId {
            return api.RawRows.place(signal, self.offset);
        }

        /// The row as maps in `gpa`.
        fn read(self: Raw.Placed, gpa: std.mem.Allocator) error{OutOfMemory}!algebra.Constraint {
            return .{ .a = try mapOf(gpa, self.a, self.offset), .b = try mapOf(gpa, self.b, self.offset), .c = try mapOf(gpa, self.c, self.offset) };
        }
    };

    /// The raw rows from `index` on, in order.
    const Walk = struct {
        raw: *const Raw,
        index: usize,
        /// With a view, the instance holding `index`.
        instance: usize = 0,

        fn init(raw: *const Raw, index: usize) Walk {
            return .{ .raw = raw, .index = index, .instance = if (raw.view) |view| view.instanceOf(index) else 0 };
        }

        /// Moves on to the row `index`, at or after the current one.
        fn seek(self: *Walk, index: usize) void {
            std.debug.assert(index >= self.index);
            self.index = index;
        }

        /// The current row; the walk moves past it.
        fn row(self: *Walk) Raw.Placed {
            const index = self.index;
            self.index += 1;
            const view = self.raw.view orelse {
                const raw = self.raw.constraints[index];
                return .{ .a = raw.a.terms, .b = raw.b.terms, .c = raw.c.terms };
            };
            const instances = view.instances;
            while (self.instance + 1 < instances.len and instances[self.instance + 1].first <= index) self.instance += 1;
            const at = instances[self.instance];
            const flat = view.flats[at.node];
            const local = index - at.first;
            const counts = flat.counts[local];
            const terms = flat.terms[flat.starts[local]..];
            return .{ .a = terms[0..counts[0]], .b = terms[counts[0]..][0..counts[1]], .c = terms[counts[0] + counts[1] ..][0..counts[2]], .offset = at.offset };
        }
    };
};

/// O2's equality rows for `o1.buildClusters` and `o1.simplifyEqualities`: by raw index, the two signals of an
/// equality row, and the row itself built only when it is kept. Only a row whose two signals are both protected is
/// kept, so only those rows' C terms are copied from the raw circuit, in `kept`.
const EqualitySource = struct {
    pairs: [][2]api.SignalId,
    /// Ascending raw index.
    kept: []const Kept,

    const Kept = struct { index: u32, c: api.LinearCombination };

    pub fn isEmpty(_: EqualitySource, _: u32) bool {
        return false;
    }

    pub fn signals(self: EqualitySource, gpa: std.mem.Allocator, member: u32, list: *std.ArrayList(api.SignalId)) error{OutOfMemory}!void {
        list.clearRetainingCapacity();
        try list.appendSlice(gpa, &self.pairs[member]);
    }

    pub fn row(self: EqualitySource, gpa: std.mem.Allocator, member: u32) api.Failure!Row {
        const at = std.sort.binarySearch(Kept, self.kept, member, struct {
            fn order(index: u32, kept: Kept) std.math.Order {
                return std.math.order(index, kept.index);
            }
        }.order) orelse return error.InvalidCircuit;
        return .{ .a = .empty, .b = .empty, .c = try mapOf(gpa, self.kept[at].c.terms, 0) };
    }
};

/// Runs O2 on `circuit`, or O1 without `options.linear`. The result and witness are allocated in `out`, the log in `options.log` or `out`, and
/// everything else in `gpa`; all are intended to be arenas. The lanes allocate the log from `options.log` or `out`
/// at once, so that allocator must be thread-safe.
pub fn run(gpa: std.mem.Allocator, out: std.mem.Allocator, circuit: api.RawCircuit, options: Options) api.Failure!Full {
    const signal_count = circuit.signalCount();
    _ = try api.SignalId.fromIndex(signal_count);
    if (signal_count == 0) return error.InvalidCircuit;

    var forbidden: Forbidden = .{ .bits = try .initEmpty(gpa, signal_count) };
    forbidden.bits.set(0);
    for (circuit.protected_signals) |signal| {
        if (signal.index() >= signal_count) return error.InvalidCircuit;
        forbidden.bits.set(signal.index());
    }

    const log_out = options.log orelse out;
    const lane_count = api.laneCount(max_lanes);
    var lanes: std.ArrayList(Lane) = .empty;
    defer for (lanes.items) |*lane| lane.deinit();
    var handing: ?Handing = if (options.prefix) |prefix| .{ .prefix = prefix } else null;
    defer if (handing) |*held| held.deinit(lanes.items);
    if (lane_count > 1) {
        try lanes.ensureTotalCapacity(gpa, lane_count);
        for (0..lane_count) |_| lanes.appendAssumeCapacity(try .init(signal_count, if (handing != null) std.heap.page_allocator else log_out));
    }
    // The handed entries and their terms grow in `handing`'s arenas until the first linear pass is handed over.
    var log_list = if (handing) |*held| held.arena.allocator() else log_out;

    // Equality rows stay as their two signals; every other row gets its maps.
    const raw: Raw = .of(circuit);
    const raw_count = raw.count();
    api.progress.step("read rows", raw_count);
    var phase = api.phases.begin();
    var reading: Reading = .{
        .raw = &raw,
        .signal_count = signal_count,
        .pairs = try mapTable([2]api.SignalId, raw_count),
        .kinds = &.{},
        .slots = try gpa.alloc(usize, (raw_count + row_chunk - 1) / row_chunk),
        .kinds_in = try gpa.alloc([4]u32, (raw_count + row_chunk - 1) / row_chunk),
    };
    defer unmapTable([2]api.SignalId, &reading.pairs);
    reading.kinds = try mapTable(Kind, raw_count);
    defer unmapTable(Kind, &reading.kinds);
    @memset(reading.slots, 0);
    @memset(reading.kinds_in, @splat(0));
    try forRows(lanes.items, gpa, raw_count, &reading, Reading.classify);
    api.phases.end("o2.classify", phase);
    phase = api.phases.begin();
    var slot_count: usize = 0;
    for (reading.slots) |*first| {
        slot_count += first.*;
        first.* = slot_count - first.*;
    }
    reading.rows = try gpa.alloc(Row, slot_count);
    // The rows are read band by band, a band's into `read` on this thread and the lanes' read arenas, whose states
    // then move to `bands`. The framing reads a band's non-linear rows from the raw circuit, then unmaps the band's
    // arenas, whose linear rows are dead by then.
    var read = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer read.deinit();
    var bands: std.ArrayList(std.heap.ArenaAllocator.State) = .empty;
    defer for (bands.items) |band| band.promote(std.heap.page_allocator).deinit();
    const band_rows = row_chunk * @max((reading.slots.len + read_bands - 1) / read_bands, (band_min_rows + row_chunk - 1) / row_chunk);
    const band_count = (raw_count + band_rows - 1) / band_rows;
    try bands.ensureTotalCapacity(gpa, band_count * (lanes.items.len + 1));
    for (0..band_count) |band| {
        try forReadRows(lanes.items, gpa, read.allocator(), band * band_rows, @min((band + 1) * band_rows, raw_count), &reading, Reading.read);
        for (lanes.items) |*lane| {
            bands.appendAssumeCapacity(lane.read.state);
            lane.read = .init(std.heap.page_allocator);
        }
        bands.appendAssumeCapacity(read.state);
        read = .init(std.heap.page_allocator);
        api.progress.addRows(@min((band + 1) * band_rows, raw_count) - band * band_rows);
    }
    const rows = reading.rows;
    api.phases.end("o2.read", phase);
    phase = api.phases.begin();
    // Equality rows by raw index, the others by slot.
    var totals: [4]u32 = @splat(0);
    for (reading.kinds_in) |*first| for (first, &totals) |*count, *total| {
        total.* += count.*;
        count.* = total.* - count.*;
    };
    var sorting: Sorting = .{ .reading = &reading, .raw = &raw, .forbidden = forbidden, .lists = undefined, .sources = &.{}, .kept = try gpa.alloc(std.ArrayList(EqualitySource.Kept), reading.slots.len) };
    for (&sorting.lists) |*list| list.* = &.{};
    defer for (&sorting.lists) |*list| unmapTable(u32, list);
    for (&sorting.lists, totals) |*list, total| list.* = try mapTable(u32, total);
    defer unmapTable(u32, &sorting.sources);
    sorting.sources = try mapTable(u32, totals[@backingInt(Kind.non_linear)]);
    @memset(sorting.kept, .empty);
    try forRows(lanes.items, gpa, raw_count, &sorting, Sorting.fill);
    const lists: o1.Classified = .{
        .constant_equalities = .fromOwnedSlice(sorting.lists[@backingInt(Kind.constant_equality)]),
        .equalities = .fromOwnedSlice(sorting.lists[@backingInt(Kind.equality)]),
        .linear = .fromOwnedSlice(sorting.lists[@backingInt(Kind.linear)]),
        .non_linear = .fromOwnedSlice(sorting.lists[@backingInt(Kind.non_linear)]),
    };
    var kept_equalities: std.ArrayList(EqualitySource.Kept) = .empty;
    for (sorting.kept) |kept| try kept_equalities.appendSlice(gpa, kept.items);
    const equalities: EqualitySource = .{ .pairs = reading.pairs, .kept = kept_equalities.items };
    unmapTable(Kind, &reading.kinds);
    api.phases.end("o2.lists", phase);
    api.phases.count("o2.rows", raw_count);
    api.phases.count("o2.rows.equality", lists.equalities.items.len);
    api.phases.count("o2.rows.constant", lists.constant_equalities.items.len);
    api.phases.count("o2.rows.linear", lists.linear.items.len);
    api.phases.count("o2.rows.non_linear", lists.non_linear.items.len);
    phase = api.phases.begin();

    api.progress.stepOver("equality rows", lists.equalities.items.len);
    var deleted: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, signal_count);
    var log: std.ArrayList(api.Substitution) = .empty;

    // Single-assignment frame, as O1.
    var retained_equalities: std.ArrayList(o1.Retained) = .empty;
    var representative = try mapTable(?api.SignalId, signal_count);
    defer unmapTable(?api.SignalId, &representative);
    try setAll(?api.SignalId, lanes.items, gpa, representative, null);
    {
        // The clusters and their lists are unmapped once the frame and the log hold what they give.
        var equality = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer equality.deinit();
        const scratch = equality.allocator();
        const clusters_start = api.phases.begin();
        const parallel = lanes.items.len > 1 and lists.equalities.items.len >= @max(parallel_rows, 1);
        const clusters = if (parallel)
            try EqualityClusters.run(lanes.items, scratch, reading.pairs, lists.equalities.items, signal_count)
        else
            try o1.buildClusters(scratch, equalities, lists.equalities.items, signal_count);
        api.phases.end("o2.equalities.clusters", clusters_start);
        if (parallel) {
            try parallelEqualities(lanes.items, gpa, scratch, log_list, equalities, clusters, forbidden, representative, &retained_equalities, &log);
        } else {
            try o1.simplifyEqualities(gpa, scratch, log_list, equalities, clusters, forbidden, representative, &retained_equalities, &log);
        }
    }
    unmapTable([2]api.SignalId, &reading.pairs);
    unmapTable(u32, &sorting.lists[@backingInt(Kind.equality)]);
    const deleted_start = api.phases.begin();
    if (handing) |*held| _ = try held.hand(&log, lanes.items, 1);
    const aliased: Aliased = .{ .representative = representative, .deleted = &deleted };
    try forRows(lanes.items, gpa, signal_count, &aliased, Aliased.delete);
    api.phases.end("o2.equalities.deleted", deleted_start);
    api.phases.end("o2.equalities", phase);
    api.progress.stepOver("rows in the constant and linear frames", lists.constant_equalities.items.len + lists.linear.items.len);
    phase = api.phases.begin();
    var constants: Constants = .{
        .rows = rows,
        .members = lists.constant_equalities.items,
        .representative = representative,
        .forbidden = forbidden,
        .outcomes = try gpa.alloc(Constants.Solved, lists.constant_equalities.items.len),
    };
    try constants.run(lanes.items, gpa, log_list);

    // Constant-assignment frame: a later constant for the same signal replaces an earlier one.
    var lconst: std.ArrayList(Row) = .empty;
    for (retained_equalities.items) |retained| try lconst.append(gpa, retained.row);
    var constant_frame: Frame = try .init(lanes.items, gpa, signal_count);
    defer constant_frame.deinit();
    for (constants.outcomes) |outcome| switch (outcome) {
        .kept => |row| try lconst.append(gpa, row),
        .cleared => |cleared| {
            try constant_frame.put(gpa, cleared.signal, cleared.to);
            deleted.set(cleared.signal.index());
            try log.append(log_list, .{ .signal = cleared.signal, .value = cleared.value });
        },
        .failed => unreachable,
    };
    if (handing) |*held| _ = try held.hand(&log, lanes.items, 1);
    unmapTable(u32, &sorting.lists[@backingInt(Kind.constant_equality)]);
    api.phases.end("o2.frames.constant", phase);
    const linear_framing_start = api.phases.begin();
    var linear_framing: LinearFraming = .{ .rows = rows, .members = lists.linear.items, .representative = representative, .constant_frame = &constant_frame };
    try linear_framing.run(lanes.items, gpa, read.allocator());
    api.phases.end("o2.frames.linear", linear_framing_start);

    api.phases.end("o2.frames", phase);
    phase = api.phases.begin();
    var cluster = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer cluster.deinit();
    var signals: Signals = .{};
    defer signals.deinit();
    var state: State = .{
        .gpa = gpa,
        .forbidden = forbidden,
        .old_heuristics = options.old_heuristics,
        .signal_count = signal_count,
        .log = &log,
        .log_list = log_list,
        .out = log_list,
        .eliminated = try .initEmpty(gpa, signal_count),
        .signal_to_cluster = try mapTable(u32, signal_count),
        .cluster = &cluster,
        .signals = &signals,
        .positions = try mapTable(u32, signal_count),
    };
    defer unmapTable(u32, &state.positions);
    defer unmapTable(u32, &state.signal_to_cluster);
    try setAll(u32, lanes.items, gpa, state.signal_to_cluster, none);
    state.lanes = lanes.items;

    // First linear pass over the classified linear rows. Its substitutions serve only the linear frame, so the lanes
    // keep them in their read arenas, unmapped after the framing.
    // Under O1 the linear rows are all remaining rows of a pass that substitutes nothing.
    var linear_rows = try mapTable(Row, lists.linear.items.len);
    defer unmapTable(Row, &linear_rows);
    for (lists.linear.items, linear_rows) |index, *row| row.* = rows[index];
    unmapTable(u32, &sorting.lists[@backingInt(Kind.linear)]);
    var first: Pass = .{ .remaining = .fromOwnedSlice(linear_rows) };
    const first_start = log.items.len;
    if (options.linear) {
        api.progress.stepOver("linear rows, first pass", linear_rows.len);
        state.lanes_read = true;
        state.logged_only = true;
        first = try linearPass(&state, linear_rows);
        state.lanes_read = false;
        state.logged_only = false;
    }
    // The linear frame reads the first pass's entries: under `handing`, until the framing releases them.
    const first_log = log.items[first_start..];
    var first_held: ?*Options.Holding = null;
    defer if (first_held) |held| held.release();
    // The rounds' entries stay in the log the run returns.
    if (handing) |*held| {
        first_held = try held.hand(&log, lanes.items, 2);
        held.arena.deinit();
        handing = null;
        for (lanes.items) |*lane| lane.log = .init(log_out);
        log_list = log_out;
        state.log_list = log_out;
        state.out = log_out;
    }
    api.phases.end("o2.first", phase);
    phase = api.phases.begin();
    // Only a cluster reads the signal-indexed tables: they are unmapped for the framing, and the rounds map theirs.
    releaseTables(&state);
    api.phases.end("o2.tables", phase);
    phase = api.phases.begin();
    var linear_frame: TermFrame = try .init(lanes.items, gpa, signal_count);
    defer linear_frame.deinit();
    for (first_log) |entry| {
        deleted.set(entry.signal.index());
        try linear_frame.put(gpa, entry.signal, entry.value.terms);
    }
    for (first.remaining.items) |row| try lconst.append(gpa, try exactRow(gpa, row));
    unmapTable(Row, &linear_rows);
    api.phases.end("o2.framing.frame", phase);
    const bands_start = api.phases.begin();
    api.progress.step("non-linear rows", lists.non_linear.items.len);

    // Non-linear rows under the three frames; rows that become linear feed the rounds. The others move to the
    // front of `rows`, which nothing reads after this, and are the storage in place.
    var linear: std.ArrayList(Row) = .empty;
    var framing: Framing = .{ .rows = rows, .members = lists.non_linear.items, .sources = sorting.sources, .raw = &raw, .representative = representative, .constant_frame = &constant_frame, .linear_frame = &linear_frame };
    // A band's framed rows go to arenas of their own, its lanes' and `framed`'s, kept in `stored` until the band is
    // published. `band_ends` holds where each band's members end, then its rows in storage.
    var stored: std.ArrayList(std.heap.ArenaAllocator.State) = .empty;
    defer for (stored.items) |band| band.promote(std.heap.page_allocator).deinit();
    try stored.ensureTotalCapacity(gpa, band_count * (lanes.items.len + 1));
    const band_ends = try gpa.alloc(usize, band_count);
    const results = try gpa.alloc(std.heap.ArenaAllocator.State, lanes.items.len);
    for (lanes.items, results) |*lane, *held| {
        held.* = lane.results.state;
        lane.results = .init(std.heap.page_allocator);
    }
    {
        defer for (lanes.items, results) |*lane, held| {
            lane.results.deinit();
            lane.results = held.promote(std.heap.page_allocator);
        };
        var member: usize = 0;
        for (0..band_count) |band| {
            const band_first = member;
            const chunk_end = (band + 1) * band_rows / row_chunk;
            const slot_end = if (chunk_end < reading.slots.len) reading.slots[chunk_end] else slot_count;
            while (member < lists.non_linear.items.len and lists.non_linear.items[member] < slot_end) member += 1;
            var framed = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            errdefer framed.deinit();
            try forReadRows(lanes.items, framed.allocator(), read.allocator(), band_first, member, &framing, Framing.apply);
            for (lanes.items) |*lane| {
                stored.appendAssumeCapacity(lane.results.state);
                lane.results = .init(std.heap.page_allocator);
            }
            stored.appendAssumeCapacity(framed.state);
            band_ends[band] = member;
            api.progress.addRows(member - band_first);
            for (bands.items[band * (lanes.items.len + 1) ..][0 .. lanes.items.len + 1]) |*arena| {
                arena.promote(std.heap.page_allocator).deinit();
                arena.* = .init;
            }
        }
        std.debug.assert(member == lists.non_linear.items.len);
    }
    unmapTable(?api.SignalId, &representative);
    constant_frame.deinit();
    linear_frame.deinit();
    if (first_held) |held| held.release();
    first_held = null;
    unmapTable(u32, &sorting.sources);
    api.phases.end("o2.framing.bands", bands_start);
    const release_start = api.phases.begin();
    // Every row is a map of its own or a kept equality's copy from here on.
    if (options.release) |release| release.call(release.context);
    api.phases.end("o2.release", release_start);
    const split_start = api.phases.begin();
    for (lanes.items) |*lane| {
        _ = lane.read.reset(.free_all);
        lane.cluster_rows = .empty;
    }
    _ = read.reset(.free_all);
    api.phases.end("o2.framing.free", split_start);
    var kept: usize = 0;
    var band_at: usize = 0;
    for (lists.non_linear.items, 0..) |index, position| {
        while (band_at < band_count and band_ends[band_at] == position) : (band_at += 1) band_ends[band_at] = kept;
        const row = rows[index];
        if (row.isLinear()) {
            if (!row.isEmpty()) try linear.append(gpa, row);
        } else {
            std.debug.assert(kept <= index);
            rows[kept] = row;
            kept += 1;
        }
    }
    while (band_at < band_count) : (band_at += 1) band_ends[band_at] = kept;
    unmapTable(u32, &sorting.lists[@backingInt(Kind.non_linear)]);
    var storage: std.ArrayList(Row) = .fromOwnedSlice(rows);
    storage.shrinkRetainingCapacity(kept);
    var rounds = if (options.linear) options.rounds else 0;
    if (rounds > 0) rounds -= 1;
    api.phases.end("o2.framing.split", split_start);
    api.phases.end("o2.framing", phase);
    phase = api.phases.begin();

    var occurring: Occurring = try .init(lanes.items, gpa, signal_count, storage.items);
    defer occurring.release();
    api.phases.end("o2.occurring", phase);
    phase = api.phases.begin();
    var current = linear.items;
    var passes: u64 = 0;
    if (rounds > 0 and current.len > 0) {
        api.progress.step("rounds", if (rounds == std.math.maxInt(usize)) 0 else rounds);
        state.positions = try mapTable(u32, signal_count);
    }
    while (rounds > 0 and current.len > 0) {
        passes += 1;
        const pass = try linearPass(&state, current);
        for (pass.substitutions.items) |substitution| deleted.set(substitution.from.index());
        try lconst.appendSlice(gpa, pass.remaining.items);
        current = try applyToStorage(gpa, storage.items, &occurring, pass.substitutions.items);
        rounds -= 1;
        api.progress.addRows(1);
    }
    // Only `present` is read after the rounds.
    occurring.release();
    unmapTable(u32, &state.signal_to_cluster);
    api.phases.end("o2.rounds", phase);
    api.phases.count("o2.rounds", passes);
    phase = api.phases.begin();
    // No cluster is simplified after the rounds: the cluster arenas they retain are unmapped before publishing.
    for (lanes.items) |*lane| _ = lane.cluster.reset(.free_all);
    _ = cluster.reset(.free_all);
    releaseTables(&state);

    for (current) |row| {
        occurring.mark(row);
        try storage.append(gpa, row);
    }
    for (lconst.items) |retained| {
        var row = try exactRow(gpa, retained);
        try constraint.fix(gpa, &row);
        occurring.mark(row);
        try storage.append(gpa, row);
    }

    api.phases.end("o2.publish.tail", phase);
    api.progress.stepOver("rows published", storage.items.len);
    const witness_start = api.phases.begin();
    // `rebuild_witness` with `remove_unused`: a signal not deleted keeps its wire when it is forbidden or occurs, and
    // is deleted otherwise, a word of signals at a time.
    const word_bits = @bitSizeOf(usize);
    const words = (signal_count + word_bits - 1) / word_bits;
    const tail: usize = if (signal_count % word_bits == 0) std.math.maxInt(usize) else (@as(usize, 1) << @intCast(signal_count % word_bits)) - 1;
    var wires: usize = 0;
    for (deleted.masks[0..words], forbidden.bits.masks[0..words], occurring.present.masks[0..words], 1..) |*gone, banned, present, next| {
        const valid = if (next == words) tail else std.math.maxInt(usize);
        const keep = ~gone.* & (banned | present) & valid;
        gone.* = ~keep & valid;
        wires += @popCount(keep);
    }
    const witness = try out.alloc(api.SignalId, wires);
    var listed: usize = 0;
    for (deleted.masks[0..words], 1..) |gone, next| {
        var keep = ~gone & if (next == words) tail else std.math.maxInt(usize);
        while (keep != 0) : (keep &= keep - 1) {
            witness[listed] = signalId((next - 1) * word_bits + @ctz(keep));
            listed += 1;
        }
    }
    const first_input = @as(usize, circuit.public_outputs) + 1;
    const last_input = @as(usize, circuit.public_outputs) + circuit.public_inputs + circuit.private_inputs;
    var deleted_inputs: u32 = 0;
    for (first_input..last_input + 1) |index| {
        if (index < signal_count and deleted.isSet(index)) deleted_inputs += 1;
    }
    if (deleted_inputs > circuit.private_inputs) return error.InvalidCircuit;

    api.phases.end("o2.publish.witness", witness_start);
    var publishing: Publishing = .{
        .storage = storage.items,
        .rows = try gpa.alloc(usize, (storage.items.len + row_chunk - 1) / row_chunk),
        .terms = try gpa.alloc(usize, (storage.items.len + row_chunk - 1) / row_chunk),
    };
    @memset(publishing.rows, 0);
    @memset(publishing.terms, 0);
    try forRows(lanes.items, gpa, storage.items.len, &publishing, Publishing.count);
    var row_count: usize = 0;
    for (publishing.rows) |*rows_at| {
        row_count += rows_at.*;
        rows_at.* = row_count - rows_at.*;
    }
    publishing.published = try out.alloc(api.Constraint, row_count);
    publishing.blocks = try gpa.alloc([]api.Term, publishing.terms.len);
    for (publishing.blocks, publishing.terms) |*block, terms| block.* = try (options.terms orelse out).alloc(api.Term, terms);
    // The rows after the framed ones first, since they may hold terms of any band, then band by band, each band's
    // arenas unmapped once its rows are copied.
    try forReadRows(lanes.items, gpa, gpa, kept, storage.items.len, &publishing, Publishing.fill);
    var band_first: usize = 0;
    for (band_ends, 0..) |band_end, band| {
        try forReadRows(lanes.items, gpa, gpa, band_first, band_end, &publishing, Publishing.fill);
        for (stored.items[band * (lanes.items.len + 1) ..][0 .. lanes.items.len + 1]) |*arena| {
            arena.promote(std.heap.page_allocator).deinit();
            arena.* = .init;
        }
        band_first = band_end;
    }
    api.phases.end("o2.publish", phase);
    api.phases.count("o2.rows.out", row_count);
    return .{
        .result = .{ .constraints = publishing.published, .substitutions = &.{}, .surviving_signals = witness },
        .witness = witness,
        .private_inputs_witness = circuit.private_inputs - deleted_inputs,
        .log = log.items,
    };
}

// Unit tests over small raw circuits: signal 0 is constant one, then the outputs, the private inputs and
// the internal signals.

const testing = std.testing;

fn term(signal: u32, value: u256) api.Term {
    return .{ .signal = @fromBackingInt(signal), .coefficient = expression.element(value) };
}

fn lc(terms: []const api.Term) api.LinearCombination {
    return .{ .terms = terms };
}

fn testCircuit(arena: std.mem.Allocator, signal_count: u32, outputs: u32, private_inputs: u32, rows: []const api.Constraint) !api.RawCircuit {
    const signals = try arena.alloc(api.Signal, signal_count);
    for (signals, 0..) |*signal, index| signal.* = .{
        .id = @fromBackingInt(@as(u32, @intCast(index))),
        .label = index,
        .instance = @fromBackingInt(0),
        .name = "",
        .kind = if (index == 0) .constant else if (index <= outputs) .public_output else if (index <= outputs + private_inputs) .private_input else .internal,
    };
    const protected = try arena.alloc(api.SignalId, outputs + 1);
    for (protected, 0..) |*signal, index| signal.* = @fromBackingInt(@as(u32, @intCast(index)));
    return .{ .signals = signals, .constraints = rows, .protected_signals = protected, .public_outputs = outputs, .public_inputs = 0, .private_inputs = private_inputs, .label_count = signal_count };
}

fn coefficientOf(combination: api.LinearCombination, signal: u32) ?u256 {
    for (combination.terms) |entry| if (entry.signal.index() == signal) return expression.residue(entry.coefficient);
    return null;
}

fn isLinearRow(row: api.Constraint) bool {
    return row.a.terms.len == 0 and row.b.terms.len == 0;
}

test "a linear row eliminates its largest unprotected signal into the non-linear rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // s3 + 2*s2 + 5 = 0 and s2 * s3 = s1, with s1 the output and s2 a private input.
    const rows = [_]api.Constraint{
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(3, 1), term(2, 2), term(0, 5) }) },
        .{ .a = lc(&.{term(2, 1)}), .b = lc(&.{term(3, 1)}), .c = lc(&.{term(1, 1)}) },
    };
    const full = try run(arena, arena, try testCircuit(arena, 4, 1, 1, &rows), .{});
    try testing.expectEqual(@as(usize, 1), full.log.len);
    try testing.expectEqual(@as(usize, 3), full.log[0].signal.index());
    try testing.expectEqual(field.neg(5), coefficientOf(full.log[0].value, 0).?);
    try testing.expectEqual(field.neg(2), coefficientOf(full.log[0].value, 2).?);
    try testing.expectEqual(@as(usize, 1), full.result.constraints.len);
    const row = full.result.constraints[0];
    try testing.expectEqual(field.neg(2), coefficientOf(row.b, 2).?);
    try testing.expectEqual(field.neg(5), coefficientOf(row.b, 0).?);
    try testing.expectEqualSlices(api.SignalId, &.{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2) }, full.witness);
    try testing.expectEqual(@as(u32, 1), full.private_inputs_witness);
}

test "a row made linear feeds the next round, and the round limit stores it unsolved" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // s5 = 0 (a constant equality), then s2 + s5 = 3 gives s2 = 3, which makes s2 * s3 = s4 linear.
    const rows = [_]api.Constraint{
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(2, 1), term(5, 1), term(0, field.neg(3)) }) },
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{term(5, 1)}) },
        .{ .a = lc(&.{term(2, 1)}), .b = lc(&.{term(3, 1)}), .c = lc(&.{term(4, 1)}) },
        .{ .a = lc(&.{term(4, 1)}), .b = lc(&.{term(4, 1)}), .c = lc(&.{term(1, 1)}) },
    };
    const circuit = try testCircuit(arena, 6, 1, 0, &rows);
    const unbounded = try run(arena, arena, circuit, .{});
    try testing.expectEqual(@as(usize, 3), unbounded.log.len);
    try testing.expectEqual(@as(usize, 5), unbounded.log[0].signal.index());
    try testing.expectEqual(@as(usize, 2), unbounded.log[1].signal.index());
    try testing.expectEqual(@as(usize, 4), unbounded.log[2].signal.index());
    try testing.expectEqual(@as(usize, 1), unbounded.result.constraints.len);
    const one_round = try run(arena, arena, circuit, .{ .rounds = 1 });
    try testing.expectEqual(@as(usize, 2), one_round.log.len);
    try testing.expectEqual(@as(usize, 2), one_round.result.constraints.len);
    try testing.expect(!isLinearRow(one_round.result.constraints[0]));
    try testing.expect(isLinearRow(one_round.result.constraints[1]));
}

test "an eliminated signal met again merges both rows into one over protected signals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // s1 + s3 + 7 = 0 and s2 + s3 + 7 = 0 with s1 and s2 outputs leave s1 - s2 = 0.
    const rows = [_]api.Constraint{
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(1, 1), term(3, 1), term(0, 7) }) },
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(2, 1), term(3, 1), term(0, 7) }) },
    };
    const full = try run(arena, arena, try testCircuit(arena, 4, 2, 0, &rows), .{});
    try testing.expectEqual(@as(usize, 1), full.log.len);
    try testing.expectEqual(@as(usize, 3), full.log[0].signal.index());
    try testing.expectEqual(@as(usize, 1), full.result.constraints.len);
    const row = full.result.constraints[0];
    try testing.expect(coefficientOf(row.c, 3) == null);
    try testing.expect(coefficientOf(row.c, 0) == null);
    try testing.expectEqual(field.neg(coefficientOf(row.c, 2).?), coefficientOf(row.c, 1).?);
    // s3 occurs in no stored row, so it loses its wire.
    try testing.expectEqualSlices(api.SignalId, &.{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2) }, full.witness);
}

test "a substitution keeps the zero coefficients composing the earlier ones leaves, by row order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // s6 = 3 and s5 + s6 = 3 make s5 = 0, so (s5 + 1) * s2 = s4 - s3 and s5 * s1 = s4 both turn linear in
    // one round. Taking s4 from the first of them leaves s4 = s3 + s2, composed with s3 = -s2 into a zero
    // s2 term, as `raw_substitution` keeps it; taking it from the second leaves s4 = 0.
    const constant = api.Constraint{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(6, 1), term(0, field.neg(3)) }) };
    const zero = api.Constraint{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{ term(5, 1), term(6, 1), term(0, field.neg(3)) }) };
    const sum = api.Constraint{ .a = lc(&.{ term(5, 1), term(0, 1) }), .b = lc(&.{term(2, 1)}), .c = lc(&.{ term(4, 1), term(3, field.neg(1)) }) };
    const product = api.Constraint{ .a = lc(&.{term(5, 1)}), .b = lc(&.{term(1, 1)}), .c = lc(&.{term(4, 1)}) };
    for ([_][4]api.Constraint{ .{ constant, zero, sum, product }, .{ constant, zero, product, sum } }, [_]bool{ true, false }) |rows, kept| {
        const full = try run(arena, arena, try testCircuit(arena, 7, 2, 0, &rows), .{});
        try testing.expectEqual(@as(usize, 4), full.log.len);
        try testing.expectEqual(@as(usize, 3), full.log[2].signal.index());
        try testing.expectEqual(field.neg(1), coefficientOf(full.log[2].value, 2).?);
        try testing.expectEqual(@as(usize, 4), full.log[3].signal.index());
        try testing.expectEqual(@as(u256, 0), coefficientOf(full.log[3].value, 0).?);
        if (kept) {
            try testing.expectEqual(@as(u256, 0), coefficientOf(full.log[3].value, 2).?);
        } else {
            try testing.expect(coefficientOf(full.log[3].value, 2) == null);
        }
    }
}

/// No right-hand side mentions an eliminated signal, and substituting them all into every linear row
/// leaves only protected signals.
fn checkElimination(arena: std.mem.Allocator, circuit: api.RawCircuit, full: Full, protected_count: usize) !void {
    var eliminated: std.AutoArrayHashMapUnmanaged(api.SignalId, Map) = .empty;
    for (full.log) |substitution| try eliminated.put(arena, substitution.signal, try algebra.mapFrom(arena, substitution.value));
    for (full.log) |substitution| {
        for (substitution.value.terms) |entry| try testing.expect(!eliminated.contains(entry.signal));
    }
    for (circuit.constraints) |raw| {
        var row: Row = .{ .a = .empty, .b = .empty, .c = try algebra.mapFrom(arena, raw.c) };
        for (eliminated.keys(), eliminated.values()) |from, to| try constraint.substitute(arena, &row, .{ .from = from, .to = to });
        try constraint.fix(arena, &row);
        for (row.c.keys()) |signal| try testing.expect(signal.index() < protected_count);
    }
}

/// Outputs s1 and s2, then `length` rows over three distinct signals, row `i` on s(i+3), s(i+4) (s1 for the
/// last) and a random earlier or protected one, so every row joins one cluster.
fn chainCircuit(arena: std.mem.Allocator, length: u32, seed: u64) !api.RawCircuit {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const signal_count = length + 3;
    const rows = try arena.alloc(api.Constraint, length);
    for (rows, 0..) |*row, index| {
        const own: u32 = @intCast(index + 3);
        const next: u32 = if (own + 1 < signal_count) own + 1 else 1;
        const pick = random.intRangeAtMost(u32, 2, own);
        const other: u32 = if (pick == own or pick == next) 2 else pick;
        const terms = try arena.alloc(api.Term, 3);
        terms[0] = term(own, random.intRangeAtMost(u256, 1, 1000));
        terms[1] = term(next, random.intRangeAtMost(u256, 1, 1000));
        terms[2] = term(other, random.intRangeAtMost(u256, 1, 1000));
        row.* = .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(terms) };
    }
    return testCircuit(arena, signal_count, 2, 0, rows);
}

test "both heuristics leave non-overlapping substitutions that solve every linear row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]u32{ 12, min_cluster - 1, min_cluster + 40 }) |length| {
        for ([_]bool{ false, true }) |old| {
            const circuit = try chainCircuit(arena, length, length);
            const full = try run(arena, arena, circuit, .{ .old_heuristics = old });
            try checkElimination(arena, circuit, full, 3);
        }
    }
}

/// Outputs s1..s4 with s1 = s2, a one-row cluster kept since both are protected, and s3 = s5, s5 = s6, s6 = s4, a
/// larger one that keeps s4 - s3; then `groups` times x = y, y + 2*z + 5 = 0 and x * z = w over internal signals.
fn groupCircuit(arena: std.mem.Allocator, groups: u32) !api.RawCircuit {
    var rows: std.ArrayList(api.Constraint) = .empty;
    const minus = field.neg(1);
    for ([_][2]u32{ .{ 1, 2 }, .{ 3, 5 }, .{ 5, 6 }, .{ 6, 4 } }) |pair| {
        try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(pair[0], 1), term(pair[1], minus) })) });
    }
    for (0..groups) |group| {
        const x: u32 = @intCast(7 + 4 * group);
        try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(x, 1), term(x + 1, minus) })) });
        try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(x + 1, 1), term(x + 2, 2), term(0, 5) })) });
        try rows.append(arena, .{ .a = lc(try arena.dupe(api.Term, &.{term(x, 1)})), .b = lc(try arena.dupe(api.Term, &.{term(x + 2, 1)})), .c = lc(try arena.dupe(api.Term, &.{term(x + 3, 1)})) });
    }
    return testCircuit(arena, 7 + 4 * groups, 4, 0, rows.items);
}

test "the batches handed over, then the log returned, are the whole log in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Copies each batch out before freeing it, as a taker writes it before freeing it.
    const Handed = struct {
        arena: std.mem.Allocator,
        log: std.ArrayList(api.Substitution) = .empty,
        batches: usize = 0,
        fn call(context: *anyopaque, batch: Options.Batch) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            defer batch.free();
            std.debug.assert(batch.first == self.log.items.len);
            for (batch.entries) |entry| {
                const terms = self.arena.dupe(api.Term, entry.value.terms) catch @panic("OOM");
                self.log.append(self.arena, .{ .signal = entry.signal, .value = .{ .terms = terms } }) catch @panic("OOM");
            }
            self.batches += 1;
        }
    };
    // The larger circuits list their equalities and run their first linear pass on the lanes.
    for ([_]api.RawCircuit{ try groupCircuit(arena, 6), try groupCircuit(arena, parallel_rows), try chainCircuit(arena, min_cluster + 40, min_cluster + 40) }) |circuit| {
        const expected = try run(arena, arena, circuit, .{});
        var handed: Handed = .{ .arena = arena };
        const full = try run(arena, arena, circuit, .{ .prefix = .{ .context = &handed, .call = Handed.call } });
        try testing.expectEqual(@as(usize, 3), handed.batches);
        try handed.log.appendSlice(arena, full.log);
        try testing.expectEqualDeep(expected.log, handed.log.items);
    }
}

test "the raw rows are not read once released" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Overwrites every raw term in place, as freeing the rows would leave them.
    const Garble = struct {
        fn call(context: *anyopaque) void {
            const circuit: *const api.RawCircuit = @ptrCast(@alignCast(context));
            const garbage: api.Term = .{ .signal = @fromBackingInt(0x7fff_ffff), .coefficient = .{ .little_endian = @splat(0xa5) } };
            for (circuit.constraints) |row| {
                for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| @memset(@constCast(combination.terms), garbage);
            }
        }
    };
    // The larger circuit lists its equalities and runs its first linear pass on the lanes.
    for ([_]u32{ 6, parallel_rows }) |groups| {
        const expected = try run(arena, arena, try groupCircuit(arena, groups), .{});
        var circuit = try groupCircuit(arena, groups);
        const full = try run(arena, arena, circuit, .{ .release = .{ .context = &circuit, .call = Garble.call } });
        try testing.expectEqual(@as(u32, 0x7fff_ffff), circuit.constraints[0].c.terms[0].signal.index());
        try testing.expectEqualDeep(expected.result, full.result);
        try testing.expectEqualSlices(api.SignalId, expected.witness, full.witness);
        try testing.expectEqual(expected.private_inputs_witness, full.private_inputs_witness);
        try testing.expectEqualDeep(expected.log, full.log);
        // s1 - s2 and s4 - s3 are kept.
        var kept: usize = 0;
        for (full.result.constraints) |row| {
            if (row.c.terms.len == 2 and coefficientOf(row.c, 1) != null and coefficientOf(row.c, 2) != null) kept += 1;
            if (row.c.terms.len == 2 and coefficientOf(row.c, 3) != null and coefficientOf(row.c, 4) != null) kept += 1;
        }
        try testing.expectEqual(@as(usize, 2), kept);
    }
}

test "multi_inv agrees with single inversions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const values = [_]u256{ 1, 2, 3, api.modulus() - 1, 123456789 };
    const result = try inverses(arena_state.allocator(), &values);
    for (values, result) |value, inverse| try testing.expectEqual(@as(u256, 1), try field.mul(value, inverse));
    try testing.expectEqual(@as(usize, 0), (try inverses(arena_state.allocator(), &.{})).len);
}

test "sortBySignal orders a large map by ascending signal with values kept beside their keys" {
    var map: std.AutoArrayHashMapUnmanaged(api.SignalId, u32) = .empty;
    defer map.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(7);
    for (0..5000) |_| {
        const index = prng.random().uintLessThan(u32, 100_000);
        try map.put(testing.allocator, signalId(index), index * 3);
    }
    sortBySignal(u32, &map);
    for (map.keys(), map.values(), 0..) |signal, value, position| {
        try testing.expectEqual(signal.index() * 3, value);
        if (position > 0) try testing.expect(map.keys()[position - 1].index() < signal.index());
        try testing.expectEqual(value, map.get(signal).?);
    }
}

test "nonOverlapping composes entry for entry as one apply_substitution after another, zero entries kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    const signal_count = 40;
    const values = [_]u256{ 0, 1, 2, 5, field.neg(1), field.neg(3) };
    var signals: Signals = .{};
    defer signals.deinit();
    for (0..300) |_| {
        // Held substitutions for some of signals 1 to 29, over any signal but their own and the constant, first or
        // last, so composing removes signals, cancels entries to zero and brings removed signals back.
        var holder: std.AutoArrayHashMapUnmanaged(api.SignalId, Held) = .empty;
        for (1..30) |index| {
            if (random.uintLessThan(u32, 3) == 0) continue;
            var to: Map = .empty;
            if (random.boolean()) try to.put(arena, expression.constant, values[random.uintLessThan(usize, values.len)]);
            for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
                const signal = random.intRangeLessThan(u32, 1, signal_count);
                if (signal == index) continue;
                try expression.addTerm(arena, &to, signalId(signal), values[random.uintLessThan(usize, values.len)]);
            }
            try expression.ensureConstant(arena, &to);
            try holder.put(arena, signalId(@intCast(index)), .{ .coefficient = random.intRangeAtMost(u256, 1, 9), .to = to });
        }
        const factors = try normalize(arena, &holder);
        const ascending = try arena.alloc(u32, holder.count());
        for (ascending, 0..) |*position, step| position.* = @intCast(step);
        const shuffled = try arena.dupe(u32, ascending);
        random.shuffle(u32, shuffled);
        for ([_][]const u32{ ascending, shuffled }) |steps| {
            // The reference: each right-hand side cloned and scaled, a snapshot of its signals, then `compose` for
            // each done one.
            var expected: std.AutoArrayHashMapUnmanaged(api.SignalId, Substitution) = .empty;
            for (steps) |position| {
                const signal = holder.keys()[position];
                var substitution: Substitution = .{ .from = signal, .to = try holder.values()[position].to.clone(arena) };
                try expression.scale(&substitution.to, factors[position]);
                const snapshot = try arena.dupe(api.SignalId, substitution.to.keys());
                for (snapshot) |key| if (expected.get(key)) |applied| try substitution.compose(arena, applied);
                try expected.put(arena, signal, substitution);
            }
            try signals.begin(try arena.alloc(u32, signal_count), signal_count);
            const done = try nonOverlapping(arena, arena, &signals, &holder, factors, steps);
            try testing.expectEqual(expected.count(), done.len);
            for (expected.values(), done) |want, got| {
                try testing.expectEqual(want.from, got.from);
                try testing.expectEqualSlices(api.SignalId, want.to.keys(), got.to.keys());
                try testing.expectEqualSlices(u256, want.to.values(), got.to.values());
                for (got.to.keys(), got.to.values()) |signal, value| try testing.expectEqual(value, got.to.get(signal).?);
            }
            for (0..signal_count) |index| try testing.expectEqual(Signals.Entry{}, signals.at(signalId(@intCast(index))).*);
        }
    }
}

test "Fewest picks what a scan of C picks while merges take signals out and put new ones in" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(13);
    const random = prng.random();
    const signal_count = 400;
    var cluster = std.heap.ArenaAllocator.init(testing.allocator);
    defer cluster.deinit();
    var log: std.ArrayList(api.Substitution) = .empty;
    var signals: Signals = .{};
    var state: State = .{
        .gpa = arena,
        .forbidden = .{ .bits = try .initEmpty(arena, signal_count) },
        .old_heuristics = false,
        .signal_count = signal_count,
        .log = &log,
        .log_list = arena,
        .out = arena,
        .eliminated = try .initEmpty(arena, signal_count),
        .signal_to_cluster = &.{},
        .cluster = &cluster,
        .signals = &signals,
        .positions = try arena.alloc(u32, signal_count),
    };
    try signals.begin(state.positions, signal_count);
    defer signals.deinit();
    const occurrences: Occurrences = .{ .signals = &signals };
    for (1..signal_count) |index| {
        // Few distinct counts, so ties between signals are common.
        switch (index % 7) {
            0 => state.forbidden.bits.set(index),
            1 => state.eliminated.set(index),
            else => occurrences.put(signalId(@intCast(index)), random.uintLessThan(u32, 4)),
        }
    }
    var choice: Fewest = .{};
    for (0..50) |_| {
        var c: Map = .empty;
        for (0..random.intRangeAtMost(usize, 1, 150)) |_| try c.put(arena, signalId(random.intRangeLessThan(u32, 1, signal_count)), 1);
        try choice.load(arena, &state, &occurrences, MapSignals{ .keys = c.keys() });
        while (true) {
            const want = try fewest(&state, &occurrences, MapSignals{ .keys = c.keys() });
            try testing.expectEqual(want, choice.next(&c));
            const out = want orelse break;
            // A merge: `out` and some other signals leave, some signals come in, perhaps ones that left before.
            _ = c.orderedRemove(out);
            for (0..random.uintLessThan(usize, 3)) |_| if (c.count() > 0) {
                _ = c.orderedRemove(c.keys()[random.uintLessThan(usize, c.count())]);
            };
            var added: std.ArrayList(api.SignalId) = .empty;
            for (0..random.uintLessThan(usize, 4)) |_| {
                const signal = signalId(random.intRangeLessThan(u32, 1, signal_count));
                if (signal == out or c.contains(signal)) continue;
                try c.put(arena, signal, 1);
                try added.append(arena, signal);
            }
            try choice.push(arena, &state, &occurrences, added.items);
        }
    }
}

test "buildClusters on the lanes lists the clusters o1.buildClusters lists on one thread" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const signal_count = 40_000;
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    const rows = try arena.alloc(Row, parallel_rows + 3 * row_chunk + 17);
    for (rows, 0..) |*row, index| {
        row.* = .{ .a = .empty, .b = .empty, .c = .empty };
        if (index % 97 == 0) continue;
        if (index % 89 == 0) try row.a.put(arena, expression.constant, 1);
        for (0..random.uintAtMost(usize, 4)) |_| try row.b.put(arena, signalId(random.intRangeLessThan(u32, 1, signal_count)), 1);
        for (0..1 + random.uintAtMost(usize, 3)) |_| try row.c.put(arena, signalId(random.intRangeLessThan(u32, 1, signal_count)), 2);
    }
    const members = try arena.alloc(u32, rows.len);
    for (members, 0..) |*member, index| member.* = @intCast(index);
    const expected = try o1.buildClusters(arena, o1.RowSource{ .rows = rows }, members, signal_count);

    var log: std.ArrayList(api.Substitution) = .empty;
    var cluster = std.heap.ArenaAllocator.init(testing.allocator);
    defer cluster.deinit();
    var lanes: [4]Lane = undefined;
    for (&lanes) |*lane| lane.* = try .init(signal_count, arena);
    defer for (&lanes) |*lane| lane.deinit();
    var signals: Signals = .{};
    defer signals.deinit();
    for ([_][]Lane{ &.{}, lanes[0..2], &lanes }) |pass_lanes| {
        var state: State = .{
            .gpa = arena,
            .forbidden = .{ .bits = try .initEmpty(arena, signal_count) },
            .old_heuristics = false,
            .signal_count = signal_count,
            .log = &log,
            .log_list = arena,
            .out = arena,
            .eliminated = try .initEmpty(arena, signal_count),
            .signal_to_cluster = try arena.alloc(u32, signal_count),
            .cluster = &cluster,
            .signals = &signals,
            .positions = try arena.alloc(u32, signal_count),
            .lanes = pass_lanes,
        };
        @memset(state.signal_to_cluster, none);
        for (0..2) |_| {
            const clusters = try buildClusters(&state, arena, rows);
            try testing.expectEqual(expected.len, clusters.len);
            for (expected, clusters) |want, got| try testing.expectEqualSlices(u32, want, got);
            for (state.signal_to_cluster) |slot| try testing.expectEqual(none, slot);
        }
    }
}

/// `count` random rows over `signal_count` signals, four of them outputs and four private inputs: equalities, some
/// between protected signals, constants, linear rows of up to six signals and non-linear rows.
fn mixedCircuit(arena: std.mem.Allocator, signal_count: u32, count: usize, seed: u64) !api.RawCircuit {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const minus = field.neg(1);
    const rows = try arena.alloc(api.Constraint, count);
    for (rows) |*row| {
        var picked: [6]u32 = undefined;
        const width: usize = switch (random.uintLessThan(u32, 10)) {
            0...2 => 2,
            3 => 1,
            4, 5 => 3 + random.uintAtMost(usize, 3),
            else => 6,
        };
        for (picked[0..width], 0..) |*signal, index| {
            signal.* = random.intRangeLessThan(u32, 1, if (width == 2 and random.uintLessThan(u32, 8) == 0) 9 else signal_count);
            while (std.mem.indexOfScalar(u32, picked[0..index], signal.*) != null) signal.* = random.intRangeLessThan(u32, 1, signal_count);
        }
        const terms = try arena.alloc(api.Term, width + 1);
        for (terms[0..width], picked[0..width]) |*entry, signal| entry.* = term(signal, random.intRangeAtMost(u256, 1, 1000));
        terms[width] = term(0, random.intRangeAtMost(u256, 1, 1000));
        row.* = switch (width) {
            2 => .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(picked[0], 1), term(picked[1], minus) })) },
            1 => .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(terms[0..2]) },
            6 => .{ .a = lc(terms[0..2]), .b = lc(terms[2..3]), .c = lc(terms[3..7]) },
            else => .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(terms[0 .. width + random.uintAtMost(usize, 1)]) },
        };
    }
    return testCircuit(arena, signal_count, 4, 4, rows);
}

test "without the linear pass, the rows, wires and log are O1's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const threads = api.threads;
    defer api.threads = threads;
    // The larger circuits read and frame their rows on the lanes, unless on one thread; the largest also lists its
    // equality clusters there.
    for ([_]usize{ 0, 1 }) |lanes| {
        api.threads = lanes;
        for ([_][2]u32{ .{ 60, 200 }, .{ 2000, 3 * parallel_rows }, .{ 4000, 4 * parallel_rows } }, 0..) |size, seed| {
            const circuit = try mixedCircuit(arena, size[0], size[1], seed);
            const expected = try o1.run(arena, circuit);
            const full = try run(arena, arena, circuit, .{ .linear = false });
            try testing.expectEqualDeep(expected.result.constraints, full.result.constraints);
            try testing.expectEqualSlices(api.SignalId, expected.witness, full.witness);
            try testing.expectEqual(expected.private_inputs_witness, full.private_inputs_witness);
            try testing.expectEqualDeep(expected.log, full.log);
        }
    }
}

test "a row under the frames on Fused is the row the substitutions and fix leave, entry for entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    const signal_count = 160;
    const values = [_]u256{ 0, 1, 2, 7, field.neg(1), field.neg(2) };
    // Signals 1 to 15 are kept; each of the others is aliased to a kept signal, set to a constant, or mapped to a
    // combination of kept signals, zero coefficients among them.
    const representative = try arena.alloc(?api.SignalId, signal_count);
    @memset(representative, null);
    var constant_frame: Frame = try .init(&.{}, arena, signal_count);
    defer constant_frame.deinit();
    var linear_frame: Frame = try .init(&.{}, arena, signal_count);
    defer linear_frame.deinit();
    // The same right-hand sides as log entries, as the framing reads the first pass's.
    var term_frame: TermFrame = try .init(&.{}, arena, signal_count);
    defer term_frame.deinit();
    for (16..signal_count) |index| {
        switch (index % 4) {
            0 => representative[index] = signalId(random.intRangeLessThan(u32, 1, 16)),
            1 => {
                var to: Map = .empty;
                if (index % 8 != 1) try to.put(arena, expression.constant, values[random.uintLessThan(usize, values.len)]);
                try constant_frame.put(arena, signalId(index), to);
            },
            2 => {
                var to: Map = .empty;
                for (0..1 + random.uintAtMost(usize, 4)) |_| try to.put(arena, signalId(random.uintLessThan(u32, 16)), values[random.uintLessThan(usize, values.len)]);
                try linear_frame.put(arena, signalId(index), to);
                try term_frame.put(arena, signalId(index), (try algebra.combinationFrom(arena, to)).terms);
            },
            else => {},
        }
    }
    var work = std.heap.ArenaAllocator.init(testing.allocator);
    defer work.deinit();
    var fused_rows: usize = 0;
    for (0..4000) |round| {
        var row: Row = .{ .a = .empty, .b = .empty, .c = .empty };
        const width: usize = if (round % 25 == 0) 90 else 6;
        for ([_]*Map{ &row.a, &row.b, &row.c }, 0..) |map, factor| {
            if (factor < 2 and round % 7 == factor) {
                try map.put(arena, expression.constant, values[1 + random.uintLessThan(usize, values.len - 1)]);
                continue;
            }
            for (0..random.uintAtMost(usize, width)) |_| try map.put(arena, signalId(random.uintLessThan(u32, signal_count)), values[random.uintLessThan(usize, values.len)]);
        }
        // As `Framing.apply`, then as `LinearFraming.apply` on the row's C.
        for ([_]bool{ false, true }) |linear| {
            if (linear) {
                row.a = .empty;
                row.b = .empty;
            }
            var rewrite: Rewrite = .init(&work);
            try copyRow(rewrite.gpa, &rewrite.row, row);
            const aliased = try o1.applyAliases(rewrite.gpa, &rewrite.row, representative, &rewrite.alias, &rewrite.signals);
            if (linear and aliased) try constraint.fix(rewrite.gpa, &rewrite.row);
            const constants = try constant_frame.apply(rewrite.gpa, &rewrite.row, &rewrite.signals);
            if (linear and constants) try constraint.fix(rewrite.gpa, &rewrite.row);
            if (!linear) {
                _ = try linear_frame.apply(rewrite.gpa, &rewrite.row, &rewrite.signals);
                try constraint.fix(rewrite.gpa, &rewrite.row);
            }
            const expected = try exactRow(arena, rewrite.row);

            var fused: Fused = .{};
            try fused.load(work.allocator(), row);
            if (!try fused.pass(.{ .aliases = representative }, linear)) continue;
            if (!try fused.pass(.{ .frame = &constant_frame }, linear)) continue;
            if (!linear) _ = try fused.pass(.{ .terms = &term_frame }, false);
            const got = try fused.finish(arena, !linear);
            fused_rows += 1;
            for ([_]Map{ expected.a, expected.b, expected.c }, [_]Map{ got.a, got.b, got.c }) |want, have| {
                try testing.expectEqualSlices(api.SignalId, want.keys(), have.keys());
                try testing.expectEqualSlices(u256, want.values(), have.values());
            }
        }
    }
    try testing.expect(fused_rows > 6000);
}

test "the equality clusters on the lanes are o1.buildClusters' clusters in its order, each with its rows ascending" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var lanes: [4]Lane = undefined;
    for (&lanes) |*lane| lane.* = try .init(1, arena);
    defer for (&lanes) |*lane| lane.deinit();
    // A narrow signal range makes large clusters, a wide one mostly one-row clusters.
    for ([_]u32{ 3_000, 60_000 }) |signal_count| {
        const pairs = try arena.alloc([2]api.SignalId, 3 * parallel_rows);
        for (pairs) |*pair| {
            const first = random.intRangeLessThan(u32, 1, signal_count);
            var second = random.intRangeLessThan(u32, 1, signal_count);
            while (second == first) second = random.intRangeLessThan(u32, 1, signal_count);
            pair.* = .{ signalId(@min(first, second)), signalId(@max(first, second)) };
        }
        var members: std.ArrayList(u32) = .empty;
        for (0..pairs.len) |index| if (index % 5 != 0) try members.append(arena, @intCast(index));
        const source: EqualitySource = .{ .pairs = pairs, .kept = &.{} };
        const expected = try o1.buildClusters(arena, source, members.items, signal_count);
        for ([_][]Lane{ lanes[0..2], &lanes }) |pass_lanes| {
            const clusters = try EqualityClusters.run(pass_lanes, arena, pairs, members.items, signal_count);
            try testing.expectEqual(expected.len, clusters.len);
            for (expected, clusters) |want, got| {
                const sorted = try arena.dupe(u32, want);
                std.mem.sortUnstable(u32, sorted, {}, std.sort.asc(u32));
                try testing.expectEqualSlices(u32, sorted, got);
            }
        }
    }
}

test "O2 on the lanes gives what it gives on one thread" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const threads = api.threads;
    defer api.threads = threads;
    const circuit = try mixedCircuit(arena, 4000, 4 * parallel_rows, 9);
    api.threads = 1;
    const expected = try run(arena, arena, circuit, .{});
    api.threads = 4;
    const full = try run(arena, arena, circuit, .{});
    try testing.expectEqualDeep(expected.result.constraints, full.result.constraints);
    try testing.expectEqualSlices(api.SignalId, expected.witness, full.witness);
    try testing.expectEqual(expected.private_inputs_witness, full.private_inputs_witness);
    try testing.expectEqualDeep(expected.log, full.log);
}

test "the constant rows on the lanes give the frame, log and failure they give on one thread" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const threads = api.threads;
    defer api.threads = threads;
    // Each row sets a signal that an equality aliases; every 97th signal is set twice, the later constant replacing
    // the earlier, and with `failing` one row's signal has a zero coefficient, so its aliased row has no signal.
    const count = parallel_rows + 3 * row_chunk;
    for ([_]bool{ false, true }) |failing| {
        var rows: std.ArrayList(api.Constraint) = .empty;
        for (0..count) |index| {
            const signal: u32 = @intCast(4 + 2 * index);
            const value: u256 = if (failing and index == count - 5) 0 else 1;
            try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(signal, 1), term(signal + 1, field.neg(1)) })) });
            try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(signal + 1, value), term(0, field.neg(@intCast(index + 1))) })) });
            if (index % 97 == 0) try rows.append(arena, .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(try arena.dupe(api.Term, &.{ term(signal + 1, 1), term(0, field.neg(7)) })) });
        }
        const circuit = try testCircuit(arena, @intCast(6 + 2 * count), 2, 0, rows.items);
        api.threads = 1;
        const expected = run(arena, arena, circuit, .{});
        api.threads = 4;
        const full = run(arena, arena, circuit, .{});
        if (failing) {
            try testing.expectError(error.InvalidCircuit, expected);
            try testing.expectError(error.InvalidCircuit, full);
            continue;
        }
        const want = try expected;
        const got = try full;
        try testing.expectEqualDeep(want.result.constraints, got.result.constraints);
        try testing.expectEqualSlices(api.SignalId, want.witness, got.witness);
        try testing.expectEqualDeep(want.log, got.log);
        try testing.expect(want.log.len > count);
    }
}
