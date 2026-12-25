//! Circom v2.2.3 `--O1` simplification (constraint_list/src/constraint_simplification.rs `simplification`
//! with `flag_s` set and no rounds, fed by dag/src/map_to_constraint_list.rs).
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");

const Map = algebra.Map;
const Row = algebra.Constraint;
const Substitution = algebra.Substitution;
const expression = algebra.expression;
const constraint = algebra.constraint;

/// Which reference list produced a final row. Final rows are published group by group in this order.
pub const Group = enum {
    /// Non-linear rows still quadratic after the equality and constant frames (ConstraintStorage first).
    non_linear,
    /// Non-linear rows that `fix_constraint` turned linear (`obtain_and_simplify_non_linear` result).
    became_linear,
    /// Equalities kept between protected signals (`eq_simplification` constraints).
    retained_equality,
    /// Constant equalities on protected signals (`constant_eq_simplification` constraints).
    retained_constant,
    /// General linear rows, kept under O1 instead of eliminated.
    linear,
};

pub const Origin = struct {
    group: Group,
    /// Raw constraint index, or null for a synthesized `s - representative` row of a larger cluster.
    raw: ?u32,
};

/// What O1 did to one original signal.
pub const Fate = enum {
    kept,
    /// Replaced by its equality-cluster representative (single-assignment frame).
    equality,
    /// Replaced by a constant (constant-assignment frame).
    constant,
    /// Not protected and absent from every final row (`rebuild_witness` with `remove_unused`).
    unused,
};

pub const Detailed = struct {
    result: api.O1Result,
    /// Parallel to `result.constraints`.
    origins: []const Origin,
    /// Indexed by original signal ID.
    fates: []const Fate,
    /// Signals that keep a wire, ascending; position is the reference compacted wire ID.
    witness: []const api.SignalId,
    /// The reference's logged `no_private_inputs_witness`. The header still uses the raw count.
    private_inputs_witness: u32,
    /// The `--simplification_substitution` log, unflattened: equality substitutions (one-row clusters in
    /// cluster order, then larger clusters in cluster order, each ascending), then constant substitutions
    /// in row order, repeats included. The reference orders larger clusters by thread completion and
    /// hash-set iteration, so only this pinned order is deterministic.
    log: []const api.Substitution = &.{},
};

const none = std.math.maxInt(u32);

pub fn signalId(index: usize) api.SignalId {
    return @fromBackingInt(@as(u32, @intCast(index)));
}

/// `take_cloned_signals_ordered`: distinct non-constant keys of A, B and C, ascending. Zero-valued
/// entries count.
pub fn signalsOf(gpa: std.mem.Allocator, row: Row, list: *std.ArrayList(api.SignalId)) error{OutOfMemory}!void {
    list.clearRetainingCapacity();
    try list.ensureTotalCapacity(gpa, termCount(row));
    list.items.len = signalsInto(row, list.allocatedSlice()).len;
}

/// Entries of A, B and C together: room enough for `signalsInto`.
pub fn termCount(row: Row) usize {
    return row.a.count() + row.b.count() + row.c.count();
}

/// `signalsOf` written to the front of `buffer`, which holds at least `termCount(row)` entries.
pub fn signalsInto(row: Row, buffer: []api.SignalId) []api.SignalId {
    var list: std.ArrayList(api.SignalId) = .initBuffer(buffer);
    for ([_]Map{ row.a, row.b, row.c }) |map| {
        for (map.keys()) |signal| if (signal != expression.constant) list.appendAssumeCapacity(signal);
    }
    sortDistinct(&list);
    return list.items;
}

fn lessSignal(_: void, left: api.SignalId, right: api.SignalId) bool {
    return left.index() < right.index();
}

/// Sorts `list` ascending and drops repeats.
fn sortDistinct(list: *std.ArrayList(api.SignalId)) void {
    std.mem.sortUnstable(api.SignalId, list.items, {}, lessSignal);
    var kept: usize = 0;
    for (list.items) |signal| {
        if (kept != 0 and list.items[kept - 1] == signal) continue;
        list.items[kept] = signal;
        kept += 1;
    }
    list.shrinkRetainingCapacity(kept);
}

pub const Classified = struct {
    constant_equalities: std.ArrayList(u32) = .empty,
    equalities: std.ArrayList(u32) = .empty,
    linear: std.ArrayList(u32) = .empty,
    non_linear: std.ArrayList(u32) = .empty,
};

/// `map_tree`: constant equality, then equality, then linear; anything else is non-linear and
/// stays in the DAG encoding. The raw order is already the reference's DAG tree order.
pub fn classify(gpa: std.mem.Allocator, rows: []const Row) error{OutOfMemory}!Classified {
    var lists: Classified = .{};
    for (rows, 0..) |row, index| {
        const id: u32 = @intCast(index);
        if (row.isConstantEquality()) {
            try lists.constant_equalities.append(gpa, id);
        } else if (row.isEquality()) {
            try lists.equalities.append(gpa, id);
        } else if (row.isLinear()) {
            try lists.linear.append(gpa, id);
        } else {
            try lists.non_linear.append(gpa, id);
        }
    }
    return lists;
}

/// The rows `buildClusters` and `simplifyEqualities` read, by raw index: whether one is empty, its signals as
/// `signalsOf` lists them, and a copy of it.
pub const RowSource = struct {
    rows: []const Row,

    pub fn isEmpty(self: RowSource, member: u32) bool {
        return self.rows[member].isEmpty();
    }

    pub fn signals(self: RowSource, gpa: std.mem.Allocator, member: u32, list: *std.ArrayList(api.SignalId)) error{OutOfMemory}!void {
        try signalsOf(gpa, self.rows[member], list);
    }

    pub fn row(self: RowSource, gpa: std.mem.Allocator, member: u32) api.Failure!Row {
        return self.rows[member].clone(gpa);
    }
};

/// `build_clusters`: union of rows sharing a signal. A merge appends the older cluster after the
/// destination's rows; surviving clusters are listed by arena slot, the slot of their newest row.
/// `rows` is a `RowSource` or has its methods.
pub fn buildClusters(gpa: std.mem.Allocator, rows: anytype, members: []const u32, signal_count: usize) error{OutOfMemory}![]const []const u32 {
    var chains: Chains = .{};
    try chains.ensureUnusedCapacity(gpa, members.len);
    const signal_to_cluster = try gpa.alloc(u32, signal_count);
    @memset(signal_to_cluster, none);
    var signals: std.ArrayList(api.SignalId) = .empty;
    for (members) |member| {
        if (rows.isEmpty(member)) continue;
        try rows.signals(gpa, member, &signals);
        const dest = try chains.add(gpa, member);
        for (signals.items) |signal| {
            const previous = signal_to_cluster[signal.index()];
            signal_to_cluster[signal.index()] = dest;
            if (previous != none) chains.merge(previous, dest);
        }
    }
    return chains.collect(gpa);
}

/// `build_clusters`' arena of `LinkedList`s: slot `i` holds one row, and a cluster is a chain of slots from
/// its root's `head` to its `tail`, so a merge appends the older cluster in constant time.
pub const Chains = struct {
    member: std.ArrayList(u32) = .empty,
    next: std.ArrayList(u32) = .empty,
    head: std.ArrayList(u32) = .empty,
    tail: std.ArrayList(u32) = .empty,
    /// Union-find parent of each slot; a root's chain is its cluster.
    current: std.ArrayList(u32) = .empty,

    /// Room for `count` more slots.
    pub fn ensureUnusedCapacity(self: *Chains, gpa: std.mem.Allocator, count: usize) error{OutOfMemory}!void {
        for ([_]*std.ArrayList(u32){ &self.member, &self.next, &self.head, &self.tail, &self.current }) |list| try list.ensureUnusedCapacity(gpa, count);
    }

    /// A one-row cluster in a new slot.
    pub fn add(self: *Chains, gpa: std.mem.Allocator, member: u32) error{OutOfMemory}!u32 {
        const slot: u32 = @intCast(self.member.items.len);
        try self.member.append(gpa, member);
        try self.next.append(gpa, none);
        try self.head.append(gpa, slot);
        try self.tail.append(gpa, slot);
        try self.current.append(gpa, slot);
        return slot;
    }

    fn find(self: *Chains, origin: u32) u32 {
        const current = self.current.items;
        var root = origin;
        while (current[root] != root) root = current[root];
        var walk = origin;
        while (current[walk] != root) {
            const next = current[walk];
            current[walk] = root;
            walk = next;
        }
        return root;
    }

    /// Appends the cluster of `src` after the cluster of `dest`.
    pub fn merge(self: *Chains, src: u32, dest: u32) void {
        const root_dest = self.find(dest);
        const root_src = self.find(src);
        if (root_src == root_dest) return;
        const head = self.head.items;
        const tail = self.tail.items;
        if (head[root_src] != none) {
            if (head[root_dest] == none) {
                head[root_dest] = head[root_src];
            } else {
                self.next.items[tail[root_dest]] = head[root_src];
            }
            tail[root_dest] = tail[root_src];
            head[root_src] = none;
        }
        self.current.items[root_src] = root_dest;
    }

    /// Every non-empty cluster by slot, each row in chain order.
    pub fn collect(self: *const Chains, gpa: std.mem.Allocator) error{OutOfMemory}![]const []const u32 {
        const flat = try gpa.alloc(u32, self.member.items.len);
        var clusters: std.ArrayList([]const u32) = .empty;
        var used: usize = 0;
        for (self.head.items) |first| {
            if (first == none) continue;
            const start = used;
            var slot = first;
            while (slot != none) : (slot = self.next.items[slot]) {
                flat[used] = self.member.items[slot];
                used += 1;
            }
            try clusters.append(gpa, flat[start..used]);
        }
        return clusters.items;
    }
};

pub const Forbidden = struct {
    bits: std.DynamicBitSetUnmanaged,

    pub fn has(self: Forbidden, signal: api.SignalId) bool {
        return self.bits.isSet(signal.index());
    }
};

pub const Retained = struct { row: Row, raw: ?u32 };

/// `eq_cluster_simplification` for every cluster. A one-row cluster keeps its row when both signals
/// are protected, else maps the unprotected one to the other (or the larger ID to the smaller). A
/// larger cluster uses the least protected signal as representative, else the least signal, and keeps
/// `s - representative` for every other protected `s`, ascending. `rows` is a `RowSource` or has its methods.
pub fn simplifyEqualities(
    gpa: std.mem.Allocator,
    /// The lists of one-row and larger clusters' substitutions and their scratch, freed by the caller once
    /// `log` holds them.
    scratch: std.mem.Allocator,
    /// The log and its terms go here, the retained rows to `gpa`.
    out: std.mem.Allocator,
    rows: anytype,
    clusters: []const []const u32,
    forbidden: Forbidden,
    representative: []?api.SignalId,
    retained: *std.ArrayList(Retained),
    log: *std.ArrayList(api.Substitution),
) api.Failure!void {
    const aliases = try out.alloc(api.Term, clusters.len);
    var lists: EqualityLists = .{ .retained = retained.* };
    for (clusters, aliases) |cluster, *alias| try equalityCluster(scratch, gpa, rows, cluster, forbidden, representative, alias, &lists);
    retained.* = lists.retained;
    // Larger clusters run on the reference's thread pool and are logged after every one-row cluster.
    try log.ensureUnusedCapacity(out, lists.singles.items.len + lists.larger.items.len);
    log.appendSliceAssumeCapacity(lists.singles.items);
    log.appendSliceAssumeCapacity(lists.larger.items);
}

/// What `equalityCluster` adds to, and its scratch.
pub const EqualityLists = struct {
    retained: std.ArrayList(Retained) = .empty,
    /// The substitutions of one-row clusters, logged before those of larger clusters.
    singles: std.ArrayList(api.Substitution) = .empty,
    larger: std.ArrayList(api.Substitution) = .empty,
    signals: std.ArrayList(api.SignalId) = .empty,
    protected: std.ArrayList(api.SignalId) = .empty,
    removable: std.ArrayList(api.SignalId) = .empty,
};

/// `eq_cluster_simplification` of one cluster, as `simplifyEqualities` describes it. Every substitution of the
/// cluster maps to the same representative and shares `alias`, set here, as its value. Retained rows are built
/// in `keep` and the lists grow in `gpa`.
pub fn equalityCluster(
    gpa: std.mem.Allocator,
    keep: std.mem.Allocator,
    rows: anytype,
    cluster: []const u32,
    forbidden: Forbidden,
    representative: []?api.SignalId,
    alias: *api.Term,
    lists: *EqualityLists,
) api.Failure!void {
    const value: api.LinearCombination = .{ .terms = alias[0..1] };
    if (cluster.len == 1) {
        try rows.signals(gpa, cluster[0], &lists.signals);
        if (lists.signals.items.len != 2) return error.InvalidCircuit;
        const s0 = lists.signals.items[0];
        const s1 = lists.signals.items[1];
        if (forbidden.has(s0) and forbidden.has(s1)) {
            try lists.retained.append(keep, .{ .row = try rows.row(keep, cluster[0]), .raw = cluster[0] });
            return;
        }
        const from = if (forbidden.has(s1)) s0 else s1;
        const rh = if (forbidden.has(s1)) s1 else s0;
        representative[from.index()] = rh;
        alias.* = .{ .signal = rh, .coefficient = expression.element(1) };
        try lists.singles.append(gpa, .{ .signal = from, .value = value });
        return;
    }
    const protected = &lists.protected;
    const removable = &lists.removable;
    protected.clearRetainingCapacity();
    removable.clearRetainingCapacity();
    for (cluster) |member| {
        try rows.signals(gpa, member, &lists.signals);
        for (lists.signals.items) |signal| try (if (forbidden.has(signal)) protected else removable).append(gpa, signal);
    }
    sortDistinct(protected);
    sortDistinct(removable);
    const rh = if (protected.items.len != 0) protected.orderedRemove(0) else removable.orderedRemove(0);
    for (protected.items) |signal| {
        var difference = try expression.sub(keep, .{ .signal = signal }, .{ .signal = rh });
        defer difference.deinit(keep);
        try lists.retained.append(keep, .{ .row = (try constraint.fromExpression(keep, difference)).?, .raw = null });
    }
    alias.* = .{ .signal = rh, .coefficient = expression.element(1) };
    try lists.larger.ensureUnusedCapacity(gpa, removable.items.len);
    for (removable.items) |signal| {
        representative[signal.index()] = rh;
        lists.larger.appendAssumeCapacity(.{ .signal = signal, .value = value });
    }
}

/// `fast_encoded_constraint_substitution` with the single-assignment frame held as each signal's
/// representative: every row signal with one becomes `1 * representative`, built in the reused `alias`.
/// Returns whether any applied.
pub fn applyAliases(gpa: std.mem.Allocator, row: *Row, representative: []const ?api.SignalId, alias: *Map, signals: *std.ArrayList(api.SignalId)) api.Failure!bool {
    try signalsOf(gpa, row.*, signals);
    var applied = false;
    for (signals.items) |signal| {
        const rh = representative[signal.index()] orelse continue;
        alias.clearRetainingCapacity();
        try alias.put(gpa, rh, 1);
        try constraint.substitute(gpa, row, .{ .from = signal, .to = alias.* });
        applied = true;
    }
    return applied;
}

/// `fast_encoded_constraint_substitution` with one frame: substitutes every row signal the frame
/// maps, returning whether any applied. Frames are flat, so application order is immaterial.
pub fn applyFrame(gpa: std.mem.Allocator, row: *Row, frame: []const ?Map, signals: *std.ArrayList(api.SignalId)) api.Failure!bool {
    try signalsOf(gpa, row.*, signals);
    var applied = false;
    for (signals.items) |signal| {
        const to = frame[signal.index()] orelse continue;
        try constraint.substitute(gpa, row, .{ .from = signal, .to = to });
        applied = true;
    }
    return applied;
}

/// Runs O1 on `circuit`; every allocation goes to `gpa`, intended to be an arena.
pub fn run(gpa: std.mem.Allocator, circuit: api.RawCircuit) api.Failure!Detailed {
    const signal_count = circuit.signalCount();
    _ = try api.SignalId.fromIndex(signal_count);
    if (signal_count == 0) return error.InvalidCircuit;

    var forbidden: Forbidden = .{ .bits = try .initEmpty(gpa, signal_count) };
    forbidden.bits.set(0);
    for (circuit.protected_signals) |signal| {
        if (signal.index() >= signal_count) return error.InvalidCircuit;
        forbidden.bits.set(signal.index());
    }

    var phase = api.phases.begin();
    const rows = try gpa.alloc(Row, circuit.constraints.len);
    for (circuit.constraints, rows) |raw, *row| {
        row.* = .{ .a = try algebra.mapFrom(gpa, raw.a), .b = try algebra.mapFrom(gpa, raw.b), .c = try algebra.mapFrom(gpa, raw.c) };
        for ([_]Map{ row.a, row.b, row.c }) |map| {
            for (map.keys()) |signal| if (signal.index() >= signal_count) return error.InvalidCircuit;
        }
    }

    const lists = try classify(gpa, rows);
    api.phases.end("o1.read", phase);
    phase = api.phases.begin();
    var signals: std.ArrayList(api.SignalId) = .empty;
    const fates = try gpa.alloc(Fate, signal_count);
    @memset(fates, .kept);

    // Single-assignment frame.
    var retained_equalities: std.ArrayList(Retained) = .empty;
    const representative = try gpa.alloc(?api.SignalId, signal_count);
    @memset(representative, null);
    const clusters = try buildClusters(gpa, RowSource{ .rows = rows }, lists.equalities.items, signal_count);
    var log: std.ArrayList(api.Substitution) = .empty;
    try simplifyEqualities(gpa, gpa, gpa, RowSource{ .rows = rows }, clusters, forbidden, representative, &retained_equalities, &log);
    const equality_frame = try gpa.alloc(?Map, signal_count);
    for (equality_frame, representative, fates) |*slot, target, *fate| {
        slot.* = null;
        if (target) |rh| {
            var map: Map = .empty;
            try map.put(gpa, rh, 1);
            slot.* = map;
            fate.* = .equality;
        }
    }
    for (lists.linear.items) |index| {
        if (try applyFrame(gpa, &rows[index], equality_frame, &signals)) try constraint.fix(gpa, &rows[index]);
    }
    for (lists.constant_equalities.items) |index| {
        if (try applyFrame(gpa, &rows[index], equality_frame, &signals)) try constraint.fix(gpa, &rows[index]);
    }

    api.phases.end("o1.equalities", phase);
    phase = api.phases.begin();
    // Constant-assignment frame: a later constant for the same signal replaces an earlier one.
    var retained_constants: std.ArrayList(Retained) = .empty;
    const constant_frame = try gpa.alloc(?Map, signal_count);
    @memset(constant_frame, null);
    for (lists.constant_equalities.items) |index| {
        try signalsOf(gpa, rows[index], &signals);
        const signal = signals.pop() orelse return error.InvalidCircuit;
        if (forbidden.has(signal)) {
            try retained_constants.append(gpa, .{ .row = rows[index], .raw = index });
        } else {
            const cleared = try constraint.clearSignal(gpa, rows[index], signal);
            constant_frame[signal.index()] = cleared.to;
            fates[signal.index()] = .constant;
            try log.append(gpa, .{ .signal = signal, .value = try algebra.combinationFrom(gpa, cleared.to) });
        }
    }
    for (lists.linear.items) |index| {
        if (try applyFrame(gpa, &rows[index], constant_frame, &signals)) try constraint.fix(gpa, &rows[index]);
    }

    api.phases.end("o1.constants", phase);
    phase = api.phases.begin();
    // Non-linear rows: both frames, then cleanup and reclassification.
    var non_linear: std.ArrayList(Retained) = .empty;
    var became_linear: std.ArrayList(Retained) = .empty;
    for (lists.non_linear.items) |index| {
        const row = &rows[index];
        _ = try applyFrame(gpa, row, equality_frame, &signals);
        _ = try applyFrame(gpa, row, constant_frame, &signals);
        try constraint.fix(gpa, row);
        try (if (row.isLinear()) &became_linear else &non_linear).append(gpa, .{ .row = row.*, .raw = index });
    }

    api.phases.end("o1.non_linear", phase);
    phase = api.phases.begin();
    // Storage order, final cleanup of the linear groups, then empty-row removal.
    var final: std.ArrayList(Retained) = .empty;
    var origins: std.ArrayList(Origin) = .empty;
    var used_bits: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, signal_count);
    var linear_rows: std.ArrayList(Retained) = .empty;
    for (lists.linear.items) |index| try linear_rows.append(gpa, .{ .row = rows[index], .raw = index });
    const groups = [_]struct { Group, []const Retained }{
        .{ .non_linear, non_linear.items },
        .{ .became_linear, became_linear.items },
        .{ .retained_equality, retained_equalities.items },
        .{ .retained_constant, retained_constants.items },
        .{ .linear, linear_rows.items },
    };
    for (groups) |entry| {
        const group, const members = entry;
        for (members) |member| {
            var row = member.row;
            if (group != .non_linear and group != .became_linear) try constraint.fix(gpa, &row);
            try signalsOf(gpa, row, &signals);
            for (signals.items) |signal| used_bits.set(signal.index());
            if (row.isEmpty()) continue;
            try final.append(gpa, .{ .row = row, .raw = member.raw });
            try origins.append(gpa, .{ .group = group, .raw = member.raw });
        }
    }

    // `rebuild_witness`.
    var witness: std.ArrayList(api.SignalId) = .empty;
    var survivors: std.ArrayList(api.SignalId) = .empty;
    for (fates, 0..) |*fate, index| {
        if (fate.* != .kept) continue;
        try survivors.append(gpa, signalId(index));
        if (!forbidden.bits.isSet(index) and !used_bits.isSet(index)) {
            fate.* = .unused;
        } else {
            try witness.append(gpa, signalId(index));
        }
    }
    const first_input = @as(u64, circuit.public_outputs) + 1;
    const last_input = @as(u64, circuit.public_outputs) + circuit.public_inputs + circuit.private_inputs;
    var deleted_inputs: u32 = 0;
    for (fates, 0..) |fate, index| {
        if (fate != .kept and index >= first_input and index <= last_input) deleted_inputs += 1;
    }
    if (deleted_inputs > circuit.private_inputs) return error.InvalidCircuit;

    // Flattened substitutions: an equality target that later took a constant resolves to it.
    var substitutions: std.ArrayList(api.Substitution) = .empty;
    for (fates, 0..) |fate, index| {
        const value = switch (fate) {
            .equality => blk: {
                const rh = representative[index].?;
                break :blk constant_frame[rh.index()] orelse equality_frame[index].?;
            },
            .constant => constant_frame[index].?,
            .kept, .unused => continue,
        };
        try substitutions.append(gpa, .{ .signal = signalId(index), .value = try algebra.combinationFrom(gpa, value) });
    }

    const published = try gpa.alloc(api.Constraint, final.items.len);
    for (final.items, published) |member, *row| {
        const span = if (member.raw) |raw| circuit.constraints[raw].span else null;
        row.* = try algebra.publish(gpa, member.row, span);
    }
    api.phases.end("o1.publish", phase);
    api.phases.count("o1.rows", rows.len);
    api.phases.count("o1.rows.equality", lists.equalities.items.len);
    api.phases.count("o1.rows.constant", lists.constant_equalities.items.len);
    api.phases.count("o1.rows.linear", lists.linear.items.len);
    api.phases.count("o1.rows.non_linear", lists.non_linear.items.len);
    api.phases.count("o1.rows.out", published.len);
    return .{
        .result = .{ .constraints = published, .substitutions = substitutions.items, .surviving_signals = survivors.items },
        .origins = origins.items,
        .fates = fates,
        .witness = witness.items,
        .private_inputs_witness = circuit.private_inputs - deleted_inputs,
        .log = log.items,
    };
}
