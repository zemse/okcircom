//! Re-rolls unrolled known loops. The elaborator unrolls every known loop, so a body or function can hold
//! long runs of statements that differ only in their numbers: signal offsets, slots, constants, sites and
//! registers. A run of equal-shaped iterations becomes one `repeat` statement whose body is the first
//! iteration and whose numbers that change come per iteration from `base + stride * i` or a table. Passes
//! repeat, so loops around rolled loops roll too. The statements run, and fail, exactly as before.
//!
//! A register or local the iteration owns (every mention inside it, first written before any read on
//! every path) is shared by all iterations. Any other one must be the same in every iteration, or it
//! varies and the frame becomes an array (`indexed`).
const std = @import("std");
const ir = @import("ir.zig");

const Allocator = std.mem.Allocator;
const Error = error{OutOfMemory};

pub const Unit = struct {
    registers: u32,
    locals: u32,
    /// The body's slots; empty in a function.
    slots: []const ir.Slot,
};

pub const Rolled = struct { code: ir.Block, indexed: bool };

/// Smallest run worth a loop: iterations times statements per iteration, nested ones included.
const min_weight = 8;
/// Longest iteration tried, in statements of the block.
const max_period = 4096;
/// Periods tried per position.
const max_candidates = 32;
/// Passes over one block: each can roll loops around the previous pass's loops.
const max_passes = 8;
/// Statements a unit needs before its registers and locals may vary. Varying ones move the whole frame
/// to an array, which costs the scalar code of small units more than rolling saves.
const varying_statements = 4096;

const none = std.math.maxInt(usize);

/// Rolls `code`, a body's or function's block, and its nested blocks. Output lives in `arena`;
/// `scratch` backs temporary state.
pub fn unit(arena: Allocator, scratch: Allocator, code: ir.Block, info: Unit) Error!Rolled {
    const storage = @as(usize, info.registers) + info.locals;
    var roller: Roller = .{
        .arena = arena,
        .scratch_state = .init(scratch),
        .step_state = .init(scratch),
        .info = info,
        .total = try scratch.alloc(u32, storage),
        .pinned = try scratch.alloc(bool, storage),
        .seen = try scratch.alloc(bool, storage),
        .definite = try scratch.alloc(bool, storage),
        .lo = try scratch.alloc(u32, storage),
        .hi = try scratch.alloc(u32, storage),
        .count = try scratch.alloc(u32, storage),
    };
    defer roller.scratch_state.deinit();
    defer roller.step_state.deinit();
    defer roller.touched.deinit(scratch);
    defer {
        scratch.free(roller.total);
        scratch.free(roller.pinned);
        scratch.free(roller.seen);
        scratch.free(roller.definite);
        scratch.free(roller.lo);
        scratch.free(roller.hi);
        scratch.free(roller.count);
    }
    @memset(roller.total, 0);
    @memset(roller.pinned, false);
    @memset(roller.seen, false);
    @memset(roller.count, 0);
    roller.varying = blockSize(code) >= varying_statements;
    var totals: Counter = .{ .roller = &roller, .into = .total };
    _ = try walkBlock(Counter, &totals, info.slots, code, true);
    const rolled = try roller.block(code);
    return .{ .code = rolled, .indexed = roller.indexed };
}

const Kind = enum(u8) { shape, number, register, local, variable, define, table };

const Atom = struct {
    kind: Kind,
    /// The register or local belongs to its iteration only.
    private: bool = false,
    value: u64,
};

/// The statements of one iteration as a flat list of atoms, in walk order.
const Atoms = struct {
    list: std.ArrayList(Atom) = .empty,
    tables: std.ArrayList([]const u32) = .empty,
};

const Run = struct {
    period: usize,
    count: usize,
    iterations: []const Atoms,
};

const Roller = struct {
    arena: Allocator,
    /// Lives for one pass over a block.
    scratch_state: std.heap.ArenaAllocator,
    /// Lives for one position of a pass: its candidates and the run rolled there.
    step_state: std.heap.ArenaAllocator,
    info: Unit,
    /// Fixed mentions of each register, then each local, in the unit.
    total: []u32,
    /// Some varying number addresses it.
    pinned: []bool,
    /// Per block being rolled: seen, first mention a write that always runs, first and last
    /// statement mentioning it, and mentions.
    seen: []bool,
    definite: []bool,
    lo: []u32,
    hi: []u32,
    count: []u32,
    touched: std.ArrayList(u32) = .empty,
    next_id: u32 = 0,
    indexed: bool = false,
    /// Registers and locals may vary.
    varying: bool = false,

    fn scratch(self: *Roller) Allocator {
        return self.scratch_state.allocator();
    }

    fn step(self: *Roller) Allocator {
        return self.step_state.allocator();
    }

    fn id(self: *Roller) u32 {
        defer self.next_id += 1;
        return self.next_id;
    }

    /// Rolls the nested blocks of `code`, then `code` itself.
    fn block(self: *Roller, code: ir.Block) Error!ir.Block {
        const copy = try self.arena.alloc(ir.Statement, code.len);
        for (copy, code) |*out, statement| {
            out.* = switch (statement) {
                .branch => |op| .{ .branch = .{ .condition = op.condition, .then = try self.block(op.then), .otherwise = try self.block(op.otherwise) } },
                .loop => |op| .{ .loop = .{ .header = try self.block(op.header), .condition = op.condition, .body = try self.block(op.body) } },
                else => statement,
            };
        }
        var current: ir.Block = copy;
        for (0..max_passes) |_| {
            current = try self.pass(current) orelse break;
        }
        return current;
    }

    /// One pass over `code`: every run found, left to right. Null when nothing rolled.
    fn pass(self: *Roller, code: ir.Block) Error!?ir.Block {
        if (code.len < 2) return null;
        _ = self.scratch_state.reset(.retain_capacity);
        const scratch_allocator = self.scratch();
        try self.countBlock(code);
        const hashes = try scratch_allocator.alloc(u64, code.len);
        const flat = try scratch_allocator.alloc(usize, code.len + 1);
        flat[0] = 0;
        for (code, hashes, 0..) |statement, *hash, position| {
            var hasher: Hasher = .{};
            _ = try walk(Hasher, &hasher, self.info.slots, statement, true);
            hash.* = hasher.state.final();
            flat[position + 1] = flat[position] + flatSize(statement);
        }
        const next = try scratch_allocator.alloc(usize, code.len);
        var last: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        var position = code.len;
        while (position > 0) {
            position -= 1;
            const entry = try last.getOrPut(scratch_allocator, hashes[position]);
            next[position] = if (entry.found_existing) entry.value_ptr.* else none;
            entry.value_ptr.* = position;
        }
        // Per period, the first position `x` at or after the last check with `hashes[x] != hashes[x + period]`.
        var ends: std.AutoHashMapUnmanaged(usize, usize) = .empty;

        var out: std.ArrayList(ir.Statement) = .empty;
        var changed = false;
        var start: usize = 0;
        while (start < code.len) {
            _ = self.step_state.reset(.retain_capacity);
            const run = try self.best(code, hashes, flat, next, &ends, start);
            if (run) |found| {
                const statement = try self.roll(code, start, found);
                try out.append(self.arena, statement);
                start += found.period * found.count;
                changed = true;
            } else {
                try out.append(self.arena, code[start]);
                start += 1;
            }
        }
        // Discard the per-block marks.
        for (self.touched.items) |x| {
            self.seen[x] = false;
            self.count[x] = 0;
        }
        self.touched.clearRetainingCapacity();
        if (!changed) return null;
        return out.items;
    }

    /// Records, for every register and local `code` mentions, its first and last statement, its
    /// mentions and whether the first is a write that always runs.
    fn countBlock(self: *Roller, code: ir.Block) Error!void {
        for (self.touched.items) |x| {
            self.seen[x] = false;
            self.count[x] = 0;
        }
        self.touched.clearRetainingCapacity();
        var counter: Counter = .{ .roller = self, .into = .block };
        for (code, 0..) |statement, position| {
            counter.position = @intCast(position);
            _ = try walk(Counter, &counter, self.info.slots, statement, true);
        }
    }

    /// The register or local mentioned only by statements `[from, to)` of the block, first written by a
    /// statement that always runs.
    fn private(self: *Roller, x: u32, from: usize, to: usize) bool {
        return !self.pinned[x] and self.seen[x] and self.definite[x] and self.count[x] == self.total[x] and self.lo[x] >= from and self.hi[x] < to;
    }

    const Candidate = struct { period: usize, count: usize, weight: usize };

    /// The run starting at `start` covering the most statements, if one is worth rolling.
    fn best(self: *Roller, code: ir.Block, hashes: []const u64, flat: []const usize, next: []const usize, ends: *std.AutoHashMapUnmanaged(usize, usize), start: usize) Error!?Run {
        const scratch_allocator = self.scratch();
        const step_allocator = self.step();
        var candidates: std.ArrayList(Candidate) = .empty;
        var at = next[start];
        var tried: usize = 0;
        while (at != none and at - start <= max_period and tried < max_candidates) : (at = next[at]) {
            tried += 1;
            const period = at - start;
            const entry = try ends.getOrPut(scratch_allocator, period);
            if (!entry.found_existing or entry.value_ptr.* <= start) {
                var x = start;
                while (x + period < code.len and hashes[x] == hashes[x + period]) x += 1;
                entry.value_ptr.* = x;
            }
            // Iterations whose statements all match the first's hashes.
            const count = (entry.value_ptr.* - start) / period + 1;
            if (count < 2) continue;
            const weight = count * (flat[start + period] - flat[start]);
            if (weight < min_weight) continue;
            try candidates.append(step_allocator, .{ .period = period, .count = count, .weight = weight });
        }
        std.mem.sort(Candidate, candidates.items, {}, struct {
            fn more(_: void, a: Candidate, b: Candidate) bool {
                return a.weight > b.weight or (a.weight == b.weight and a.period < b.period);
            }
        }.more);
        var found: ?Run = null;
        var found_weight: usize = 0;
        for (candidates.items) |candidate| {
            if (candidate.weight <= found_weight) break;
            const run = try self.verify(code, start, candidate.period, candidate.count);
            if (run.count < 2) continue;
            const weight = run.count * (flat[start + candidate.period] - flat[start]);
            if (weight < min_weight or weight <= found_weight) continue;
            found = run;
            found_weight = weight;
        }
        return found;
    }

    fn collect(self: *Roller, code: ir.Block, from: usize, period: usize) Error!Atoms {
        var collector: Collector = .{ .roller = self, .from = from, .to = from + period };
        for (code[from .. from + period]) |statement| _ = try walk(Collector, &collector, self.info.slots, statement, true);
        return collector.atoms;
    }

    /// How many of the `count` iterations of `period` statements from `start` share the first's shape,
    /// with their atoms.
    fn verify(self: *Roller, code: ir.Block, start: usize, period: usize, count: usize) Error!Run {
        const scratch_allocator = self.step();
        var iterations: std.ArrayList(Atoms) = .empty;
        const first = try self.collect(code, start, period);
        try iterations.append(scratch_allocator, first);
        var registers: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        var backwards: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        var variables: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        var variables_back: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        iteration: for (1..count) |k| {
            const atoms = try self.collect(code, start + k * period, period);
            if (atoms.list.items.len != first.list.items.len) break;
            registers.clearRetainingCapacity();
            backwards.clearRetainingCapacity();
            variables.clearRetainingCapacity();
            variables_back.clearRetainingCapacity();
            for (first.list.items, atoms.list.items, 0..) |a, b, position| {
                if (a.kind != b.kind) break :iteration;
                switch (a.kind) {
                    .shape => if (a.value != b.value) break :iteration,
                    .number => {},
                    .register, .local => {
                        if (a.private != b.private) break :iteration;
                        if (!a.private and a.value != b.value and !self.varying) break :iteration;
                        if (a.private) {
                            // Unified with the kind, so registers and locals never collide.
                            const key_b = b.value | (@as(u64, @backingInt(b.kind)) << 32);
                            const key_a = a.value | (@as(u64, @backingInt(a.kind)) << 32);
                            if (!try bijective(scratch_allocator, &registers, &backwards, key_b, key_a)) break :iteration;
                        }
                    },
                    .define => if (!try bijective(scratch_allocator, &variables, &variables_back, b.value, a.value)) break :iteration,
                    .variable => if ((variables.get(b.value) orelse break :iteration) != a.value) break :iteration,
                    .table => {
                        const ta = first.tables.items[a.value];
                        const tb = atoms.tables.items[b.value];
                        if (ta.len != tb.len) break :iteration;
                        // Different tables merge into one, indexed through a varying base: the
                        // variable's base two atoms back must be a fixed number.
                        if (!std.mem.eql(u32, ta, tb) and (position < 2 or first.list.items[position - 2].kind != .number)) break :iteration;
                    },
                }
            }
            try iterations.append(scratch_allocator, atoms);
        }
        return .{ .period = period, .count = iterations.items.len, .iterations = iterations.items };
    }

    /// Replaces the run with one `repeat` statement.
    fn roll(self: *Roller, code: ir.Block, start: usize, run: Run) Error!ir.Statement {
        const scratch_allocator = self.step();
        const first = run.iterations[0];
        const atoms = first.list.items;
        // Values per atom and iteration.
        const values = try scratch_allocator.alloc([]u32, atoms.len);
        for (values, 0..) |*row, position| {
            row.* = try scratch_allocator.alloc(u32, run.count);
            for (row.*, run.iterations) |*value, iteration| value.* = @truncate(iteration.list.items[position].value);
        }
        const replacements = try scratch_allocator.alloc(Replacement, atoms.len);
        @memset(replacements, .keep);
        // Merged tables first: they shift their bases.
        for (atoms, 0..) |atom, position| {
            if (atom.kind != .table) continue;
            const table = first.tables.items[atom.value];
            var equal = true;
            for (run.iterations[1..]) |iteration| equal = equal and std.mem.eql(u32, table, iteration.tables.items[iteration.list.items[position].value]);
            if (equal) continue;
            const merged = try self.arena.alloc(u32, table.len * run.count);
            for (run.iterations, 0..) |iteration, k| {
                @memcpy(merged[k * table.len ..][0..table.len], iteration.tables.items[iteration.list.items[position].value]);
                values[position - 2][k] += @intCast(k * table.len);
            }
            replacements[position] = .{ .table = merged };
        }
        var variables: std.ArrayList(ir.Variable) = .empty;
        var shared: std.StringHashMapUnmanaged(u32) = .empty;
        for (atoms, 0..) |atom, position| {
            switch (atom.kind) {
                .number, .register, .local => {},
                else => continue,
            }
            if (atom.private) continue;
            const row = values[position];
            var equal = true;
            for (row[1..]) |value| equal = equal and value == row[0];
            if (equal) {
                if (atom.kind == .number) replacements[position] = .{ .number = .fixed(row[0]) };
                continue;
            }
            if (atom.kind != .number) {
                self.indexed = true;
                const offset: u32 = if (atom.kind == .local) self.info.registers else 0;
                for (row) |value| self.pinned[offset + value] = true;
            }
            const entry = try shared.getOrPut(scratch_allocator, std.mem.sliceAsBytes(row));
            if (!entry.found_existing) {
                entry.value_ptr.* = self.id();
                try variables.append(self.arena, try self.variable(entry.value_ptr.*, row));
            }
            replacements[position] = .{ .number = .{ .first = row[0], .variable = entry.value_ptr.* } };
        }
        var rebuilder: Rebuilder = .{ .allocator = self.arena, .replacements = replacements };
        const body = try self.arena.alloc(ir.Statement, run.period);
        for (body, code[start .. start + run.period]) |*out, statement| out.* = try walk(Rebuilder, &rebuilder, self.info.slots, statement, true);
        std.debug.assert(rebuilder.next == replacements.len);
        const statement: ir.Statement = .{ .repeat = .{ .id = self.id(), .count = @intCast(run.count), .variables = variables.items, .body = body } };
        // The run's mentions leave the totals; the repeat's join them.
        var remove: Counter = .{ .roller = self, .into = .total, .sign = -1 };
        for (code[start .. start + run.period * run.count]) |old| _ = try walk(Counter, &remove, self.info.slots, old, true);
        var add: Counter = .{ .roller = self, .into = .total };
        _ = try walk(Counter, &add, self.info.slots, statement, true);
        return statement;
    }

    /// `values` as `base + stride * i`, or a table.
    fn variable(self: *Roller, identifier: u32, values: []const u32) Error!ir.Variable {
        const delta = @as(i64, values[1]) - values[0];
        var affine = delta >= std.math.minInt(i32) and delta <= std.math.maxInt(i32);
        for (values, 0..) |value, k| affine = affine and @as(i64, value) == @as(i64, values[0]) + delta * @as(i64, @intCast(k));
        if (affine) return .{ .id = identifier, .base = .fixed(values[0]), .stride = @intCast(delta) };
        return .{ .id = identifier, .base = .fixed(0), .stride = 1, .table = try self.arena.dupe(u32, values) };
    }
};

fn bijective(allocator: Allocator, forward: *std.AutoHashMapUnmanaged(u64, u64), backward: *std.AutoHashMapUnmanaged(u64, u64), from: u64, to: u64) Error!bool {
    const there = try forward.getOrPut(allocator, from);
    if (there.found_existing) return there.value_ptr.* == to;
    there.value_ptr.* = to;
    const back = try backward.getOrPut(allocator, to);
    if (back.found_existing) return back.value_ptr.* == from;
    back.value_ptr.* = from;
    return true;
}

/// Statements `statement` stands for, nested ones included.
fn flatSize(statement: ir.Statement) usize {
    return 1 + switch (statement) {
        .branch => |op| blockSize(op.then) + blockSize(op.otherwise),
        .loop => |op| blockSize(op.header) + blockSize(op.body),
        .repeat => |op| op.count * blockSize(op.body),
        else => 0,
    };
}

fn blockSize(code: ir.Block) usize {
    var size: usize = 0;
    for (code) |statement| size += flatSize(statement);
    return size;
}

const Replacement = union(enum) {
    keep,
    number: ir.Number,
    table: []const u32,
};

/// Hashes a statement's shape: everything but its numbers' values.
const Hasher = struct {
    state: std.hash.Wyhash = .init(0),
    const rebuild = false;

    fn add(self: *Hasher, value: u64) void {
        self.state.update(std.mem.asBytes(&value));
    }
    fn shape(self: *Hasher, value: u64) Error!void {
        self.add(value);
    }
    fn number(self: *Hasher, n: ir.Number) Error!ir.Number {
        self.add(if (n.variable == null) 1 else 2);
        return n;
    }
    fn storage(self: *Hasher, n: ir.Number, local: bool, write: bool, definite: bool) Error!ir.Number {
        _ = write;
        _ = definite;
        self.add(if (local) 3 else 4);
        return n;
    }
    fn define(self: *Hasher, identifier: u32) Error!void {
        _ = identifier;
        self.add(5);
    }
    fn table(self: *Hasher, values: ?[]const u32) Error!?[]const u32 {
        self.add(if (values) |t| t.len else none);
        return values;
    }
};

/// Counts fixed register and local mentions into the unit totals or the block marks.
const Counter = struct {
    roller: *Roller,
    into: enum { total, block },
    sign: i2 = 1,
    /// The block statement being walked.
    position: u32 = 0,
    const rebuild = false;

    fn shape(_: *Counter, _: u64) Error!void {}
    fn number(_: *Counter, n: ir.Number) Error!ir.Number {
        return n;
    }
    fn define(_: *Counter, _: u32) Error!void {}
    fn table(_: *Counter, values: ?[]const u32) Error!?[]const u32 {
        return values;
    }
    fn storage(self: *Counter, n: ir.Number, local: bool, write: bool, definite: bool) Error!ir.Number {
        if (n.variable != null) return n;
        const roller = self.roller;
        const x = n.first + if (local) roller.info.registers else 0;
        switch (self.into) {
            .total => {
                if (self.sign > 0) roller.total[x] += 1 else roller.total[x] -= 1;
            },
            .block => {
                if (!roller.seen[x]) {
                    roller.seen[x] = true;
                    roller.definite[x] = write and definite;
                    roller.lo[x] = self.position;
                    try roller.touched.append(roller.scratch_state.child_allocator, x);
                }
                roller.hi[x] = self.position;
                roller.count[x] += 1;
            },
        }
        return n;
    }
};

/// Flattens one iteration into atoms.
const Collector = struct {
    roller: *Roller,
    from: usize,
    to: usize,
    atoms: Atoms = .{},
    const rebuild = false;

    fn push(self: *Collector, atom: Atom) Error!void {
        try self.atoms.list.append(self.roller.step(), atom);
    }
    fn shape(self: *Collector, value: u64) Error!void {
        try self.push(.{ .kind = .shape, .value = value });
    }
    fn number(self: *Collector, n: ir.Number) Error!ir.Number {
        if (n.variable) |v| try self.push(.{ .kind = .variable, .value = v }) else try self.push(.{ .kind = .number, .value = n.first });
        return n;
    }
    fn storage(self: *Collector, n: ir.Number, local: bool, write: bool, definite: bool) Error!ir.Number {
        _ = write;
        _ = definite;
        if (n.variable) |v| {
            try self.push(.{ .kind = .variable, .value = v });
            return n;
        }
        const x = n.first + if (local) self.roller.info.registers else 0;
        try self.push(.{ .kind = if (local) .local else .register, .value = n.first, .private = self.roller.private(x, self.from, self.to) });
        return n;
    }
    fn define(self: *Collector, identifier: u32) Error!void {
        try self.push(.{ .kind = .define, .value = identifier });
    }
    fn table(self: *Collector, values: ?[]const u32) Error!?[]const u32 {
        if (values) |t| {
            try self.push(.{ .kind = .table, .value = self.atoms.tables.items.len });
            try self.atoms.tables.append(self.roller.step(), t);
        } else try self.shape(none);
        return values;
    }
};

/// Copies the first iteration, replacing its numbers in atom order.
const Rebuilder = struct {
    allocator: Allocator,
    replacements: []const Replacement,
    next: usize = 0,
    const rebuild = true;

    fn arena(self: *Rebuilder) Allocator {
        return self.allocator;
    }

    fn take(self: *Rebuilder) Replacement {
        defer self.next += 1;
        return self.replacements[self.next];
    }
    fn shape(self: *Rebuilder, _: u64) Error!void {
        self.next += 1;
    }
    fn number(self: *Rebuilder, n: ir.Number) Error!ir.Number {
        return switch (self.take()) {
            .keep => n,
            .number => |replaced| replaced,
            .table => unreachable,
        };
    }
    fn storage(self: *Rebuilder, n: ir.Number, _: bool, _: bool, _: bool) Error!ir.Number {
        return self.number(n);
    }
    fn define(self: *Rebuilder, _: u32) Error!void {
        self.next += 1;
    }
    fn table(self: *Rebuilder, values: ?[]const u32) Error!?[]const u32 {
        if (values == null) {
            self.next += 1;
            return null;
        }
        return switch (self.take()) {
            .keep => values,
            .table => |replaced| replaced,
            .number => unreachable,
        };
    }
};

/// Visits `statement`'s shape and numbers in a fixed order, reads before writes; with `V.rebuild`,
/// returns the statement with the numbers `V` returns. `definite` is whether it always runs once its
/// block is entered.
fn walk(comptime V: type, v: *V, slots: []const ir.Slot, statement: ir.Statement, definite: bool) Error!ir.Statement {
    try v.shape(@backingInt(std.meta.activeTag(statement)));
    switch (statement) {
        .constant => |op| {
            const constant = try v.number(op.constant);
            const result = try v.storage(op.result, false, true, definite);
            return .{ .constant = .{ .result = result, .constant = constant } };
        },
        .load_local => |op| {
            const local = try v.storage(op.local, true, false, definite);
            const result = try v.storage(op.result, false, true, definite);
            return .{ .load_local = .{ .result = result, .local = local } };
        },
        .store_local => |op| {
            const value = try v.storage(op.value, false, false, definite);
            const local = try v.storage(op.local, true, true, definite);
            return .{ .store_local = .{ .local = local, .value = value } };
        },
        .load_signal => |op| {
            const at = try address(V, v, slots, op.address, definite);
            const site = try v.number(op.site);
            const result = try v.storage(op.result, false, true, definite);
            return .{ .load_signal = .{ .result = result, .address = at, .site = site } };
        },
        .store_signal => |op| {
            const at = try address(V, v, slots, op.address, definite);
            const value = try v.storage(op.value, false, false, definite);
            try v.shape(@backingInt(op.trigger));
            const site = try v.number(op.site);
            return .{ .store_signal = .{ .address = at, .value = value, .trigger = op.trigger, .site = site } };
        },
        .unary => |op| {
            try v.shape(@backingInt(op.opcode));
            const operand = try v.storage(op.operand, false, false, definite);
            const result = try v.storage(op.result, false, true, definite);
            return .{ .unary = .{ .result = result, .opcode = op.opcode, .operand = operand } };
        },
        .binary => |op| {
            try v.shape(@backingInt(op.opcode));
            const left = try v.storage(op.left, false, false, definite);
            const right = try v.storage(op.right, false, false, definite);
            const site = try v.number(op.site);
            const result = try v.storage(op.result, false, true, definite);
            return .{ .binary = .{ .result = result, .opcode = op.opcode, .left = left, .right = right, .site = site } };
        },
        .check_constraint => |op| {
            const left = try v.storage(op.left, false, false, definite);
            const right = try v.storage(op.right, false, false, definite);
            const site = try v.number(op.site);
            return .{ .check_constraint = .{ .left = left, .right = right, .site = site } };
        },
        .assert => |op| {
            const condition = try v.storage(op.condition, false, false, definite);
            const site = try v.number(op.site);
            return .{ .assert = .{ .condition = condition, .site = site } };
        },
        .branch => |op| {
            const condition = try v.storage(op.condition, false, false, definite);
            const then = try walkBlock(V, v, slots, op.then, false);
            const otherwise = try walkBlock(V, v, slots, op.otherwise, false);
            return .{ .branch = .{ .condition = condition, .then = then, .otherwise = otherwise } };
        },
        .loop => |op| {
            // The header runs at least once, but it may return before the condition.
            const header = try walkBlock(V, v, slots, op.header, false);
            const condition = try v.storage(op.condition, false, false, false);
            const body = try walkBlock(V, v, slots, op.body, false);
            return .{ .loop = .{ .header = header, .condition = condition, .body = body } };
        },
        .create_component => |op| {
            const slot = try slotNumber(V, v, slots, op.slot);
            const site = try v.number(op.site);
            return .{ .create_component = .{ .slot = slot, .site = site } };
        },
        .log => |op| {
            try v.shape(op.arguments.len);
            const arguments = if (V.rebuild) try v.arena().alloc(ir.LogArgument, op.arguments.len) else undefined;
            for (op.arguments, 0..) |argument, position| {
                try v.shape(@backingInt(std.meta.activeTag(argument)));
                const out: ir.LogArgument = switch (argument) {
                    .value => |register| .{ .value = try v.storage(register, false, false, definite) },
                    .text => |text| blk: {
                        try v.shape(std.hash.Wyhash.hash(0, text));
                        break :blk argument;
                    },
                };
                if (V.rebuild) arguments[position] = out;
            }
            const site = try v.number(op.site);
            return .{ .log = .{ .arguments = if (V.rebuild) arguments else op.arguments, .site = site } };
        },
        .call => |op| {
            try v.shape(op.function);
            const arguments = try numbers(V, v, op.arguments, false, definite);
            const site = try v.number(op.site);
            const results = try numbers(V, v, op.results, true, definite);
            return .{ .call = .{ .function = op.function, .arguments = arguments, .results = results, .site = site } };
        },
        .@"return" => |op| {
            const values = try numbers(V, v, op.values, false, definite);
            const site = try v.number(op.site);
            return .{ .@"return" = .{ .values = values, .site = site } };
        },
        .repeat => |op| {
            try v.shape(op.count);
            try v.shape(op.variables.len);
            const variables = if (V.rebuild) try v.arena().alloc(ir.Variable, op.variables.len) else undefined;
            for (op.variables, 0..) |variable, position| {
                try v.define(variable.id);
                const base = try v.number(variable.base);
                try v.shape(@as(u32, @bitCast(variable.stride)));
                const table = try v.table(variable.table);
                if (V.rebuild) variables[position] = .{ .id = variable.id, .base = base, .stride = variable.stride, .table = table };
            }
            // The body runs at least twice.
            const body = try walkBlock(V, v, slots, op.body, definite);
            return .{ .repeat = .{ .id = op.id, .count = op.count, .variables = if (V.rebuild) variables else op.variables, .body = body } };
        },
    }
}

fn walkBlock(comptime V: type, v: *V, slots: []const ir.Slot, code: ir.Block, definite: bool) Error!ir.Block {
    try v.shape(code.len);
    const out = if (V.rebuild) try v.arena().alloc(ir.Statement, code.len) else undefined;
    for (code, 0..) |statement, position| {
        const walked = try walk(V, v, slots, statement, definite);
        if (V.rebuild) out[position] = walked;
    }
    return if (V.rebuild) out else code;
}

fn numbers(comptime V: type, v: *V, list: []const ir.Number, write: bool, definite: bool) Error![]const ir.Number {
    try v.shape(list.len);
    const out = if (V.rebuild) try v.arena().alloc(ir.Number, list.len) else undefined;
    for (list, 0..) |n, position| {
        const walked = try v.storage(n, false, write, definite);
        if (V.rebuild) out[position] = walked;
    }
    return if (V.rebuild) out else list;
}

fn address(comptime V: type, v: *V, slots: []const ir.Slot, at: ir.Address, definite: bool) Error!ir.Address {
    try v.shape(@as(u64, @intFromBool(at.slot != null)) | @as(u64, @intFromBool(at.index != null)) << 1);
    const slot = if (at.slot) |n| try slotNumber(V, v, slots, n) else null;
    const offset = try v.number(at.offset);
    const index = if (at.index) |n| try v.storage(n, false, false, definite) else null;
    const extent = try v.number(at.extent);
    return .{ .slot = slot, .offset = offset, .index = index, .extent = extent };
}

/// A slot varies only between children of the same body and input count.
fn slotNumber(comptime V: type, v: *V, slots: []const ir.Slot, n: ir.Number) Error!ir.Number {
    const slot = slots[n.first];
    try v.shape(slot.body);
    try v.shape(slot.inputs);
    return v.number(n);
}

test "a run of equal-shaped iterations rolls into one repeat with affine and table numbers" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // r_k = load(base + 10 + k); store(base + 40 + c_k, r_k), with c_k irregular.
    const irregular = [_]u32{ 3, 1, 4, 1, 5, 9 };
    var code: std.ArrayList(ir.Statement) = .empty;
    for (irregular, 0..) |c, k| {
        const r: u32 = @intCast(k);
        try code.append(arena, .{ .load_signal = .{ .result = .fixed(r), .address = .{ .slot = null, .offset = .fixed(10 + r), .index = null, .extent = .fixed(1) }, .site = .fixed(2 * r) } });
        try code.append(arena, .{ .store_signal = .{ .address = .{ .slot = null, .offset = .fixed(40 + c), .index = null, .extent = .fixed(1) }, .value = .fixed(r), .trigger = .none, .site = .fixed(2 * r + 1) } });
    }
    const rolled = try unit(arena, testing.allocator, code.items, .{ .registers = 6, .locals = 0, .slots = &.{} });
    try testing.expect(!rolled.indexed);
    try testing.expectEqual(@as(usize, 1), rolled.code.len);
    const repeat = rolled.code[0].repeat;
    try testing.expectEqual(@as(u32, 6), repeat.count);
    try testing.expectEqual(@as(usize, 2), repeat.body.len);
    // Register 0 is private and shared; offsets and sites vary.
    const load = repeat.body[0].load_signal;
    try testing.expectEqual(@as(?u32, null), load.result.variable);
    try testing.expectEqual(@as(u32, 0), load.result.first);
    var tables: usize = 0;
    for (repeat.variables) |variable| {
        if (variable.table) |table| {
            tables += 1;
            try testing.expectEqualSlices(u32, &.{ 43, 41, 44, 41, 45, 49 }, table);
        }
    }
    try testing.expectEqual(@as(usize, 1), tables);
}

test "registers read after the run vary and make the frame indexed" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Large enough for varying registers; small units keep scalar frames.
    const n = varying_statements;
    var code: std.ArrayList(ir.Statement) = .empty;
    const arguments = try arena.alloc(ir.Number, n);
    for (0..n) |k| {
        const r: u32 = @intCast(k);
        try code.append(arena, .{ .load_signal = .{ .result = .fixed(r), .address = .{ .slot = null, .offset = .fixed(r), .index = null, .extent = .fixed(1) }, .site = .fixed(r) } });
        arguments[k] = .fixed(r);
    }
    try code.append(arena, .{ .call = .{ .function = 0, .arguments = arguments, .results = &.{}, .site = .fixed(n) } });
    const rolled = try unit(arena, testing.allocator, code.items, .{ .registers = n, .locals = 0, .slots = &.{} });
    try testing.expect(rolled.indexed);
    try testing.expectEqual(@as(usize, 2), rolled.code.len);
    try testing.expectEqual(@as(u32, n), rolled.code[0].repeat.count);
    try testing.expect(rolled.code[0].repeat.body[0].load_signal.result.variable != null);
}
