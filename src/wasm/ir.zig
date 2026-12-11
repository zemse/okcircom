//! Circom's intermediate representation (compiler/src/intermediate_representation), for the buckets the v1
//! subset produces, and its `ir_processing` passes: `reduce_stack` folds address arithmetic on known
//! numbers and `build_stack` numbers the expression slots (`op_aux_no`) and returns the stack depth.
const std = @import("std");

pub const ValueType = enum { u32, bigint };

pub const Op = enum {
    mul,
    div,
    add,
    sub,
    pow,
    int_div,
    mod,
    shift_l,
    shift_r,
    lesser_eq,
    greater_eq,
    lesser,
    greater,
    eq,
    not_eq,
    bool_or,
    bool_and,
    bit_or,
    bit_and,
    bit_xor,
    prefix_sub,
    bool_not,
    complement,
    to_address,
    mul_address,
    add_address,

    pub fn isAddress(self: Op) bool {
        return self == .to_address or self == .mul_address or self == .add_address;
    }

    /// `OperatorType::to_string`, as the `;; OP(...)` comment prints it.
    pub fn text(self: Op) []const u8 {
        return switch (self) {
            .mul => "MUL",
            .div => "DIV",
            .add => "ADD",
            .sub => "SUB",
            .pow => "POW",
            .int_div => "INT_DIV",
            .mod => "MOD",
            .shift_l => "SHIFT_L",
            .shift_r => "SHIFT_R",
            .lesser_eq => "LESSER_EQ",
            .greater_eq => "GREATER_EQ",
            .lesser => "LESSER",
            .greater => "GREATER",
            .eq => "EQ",
            .not_eq => "NOT_EQ",
            .bool_or => "BOOL_OR",
            .bool_and => "BOOL_AND",
            .bit_or => "BITOR",
            .bit_and => "BITAND",
            .bit_xor => "BITXOR",
            .prefix_sub => "PREFIX_SUB",
            .bool_not => "BOOL_NOT",
            .complement => "COMPLEMENT",
            .to_address => "TO_ADDRESS",
            .mul_address => "MUL_ADDRESS",
            .add_address => "ADD_ADDRESS",
        };
    }

    /// The `$Fr_*` runtime function of a field operation.
    pub fn runtime(self: Op) []const u8 {
        return switch (self) {
            .add => "$Fr_add",
            .div => "$Fr_div",
            .mul => "$Fr_mul",
            .sub => "$Fr_sub",
            .pow => "$Fr_pow",
            .int_div => "$Fr_idiv",
            .mod => "$Fr_mod",
            .shift_l => "$Fr_shl",
            .shift_r => "$Fr_shr",
            .lesser_eq => "$Fr_leq",
            .greater_eq => "$Fr_geq",
            .lesser => "$Fr_lt",
            .greater => "$Fr_gt",
            .eq => "$Fr_eq",
            .not_eq => "$Fr_neq",
            .bool_or => "$Fr_lor",
            .bool_and => "$Fr_land",
            .bit_or => "$Fr_bor",
            .bit_and => "$Fr_band",
            .bit_xor => "$Fr_bxor",
            .prefix_sub => "$Fr_neg",
            .bool_not => "$Fr_lnot",
            .complement => "$Fr_bnot",
            .to_address, .mul_address, .add_address => unreachable,
        };
    }
};

pub const Address = union(enum) {
    variable,
    signal,
    /// A subcomponent's signal: the component's slot, and the header of its instance (unused for a mixed
    /// array, whose location is `mapped`).
    /// B40: the component's name, whether the signal is an input, and `build_inputs_info`'s status.
    /// `anonymous`: the component of an anonymous call, whose inputs `build_inputs_info` follows by name.
    /// B40b: whether the signal is an output, and `uniform_parallel_value`: whether every created cell of
    /// the component runs in parallel, null when they differ.
    subcmp: struct { cmp: *Inst, header: []const u8, name: []const u8 = "", input: bool = false, status: Status = .unknown, needs_decrement: bool = true, anonymous: bool = false, output: bool = false, parallel: ?bool = false },
};

/// `StatusInput`: whether a store into a subcomponent input is the last one before it runs.
pub const Status = enum { last, no_last, unknown };

/// `SizeOption::Multiple`: a mixed component signal's size in each template instance created in its array,
/// as (instance, size); the size fields beside it hold the number of entries, as circom's producers count them.
pub const Sizes = []const [2]usize;

/// `OperatorType::Eq`'s text, `EQ` around `SizeOption`'s derived `Debug`.
pub fn writeEq(w: *std.Io.Writer, size: usize, sizes: Sizes) std.Io.Writer.Error!void {
    if (sizes.len == 0) return w.print("EQ(Single({d}))", .{size});
    try w.writeAll("EQ(Multiple([");
    for (sizes, 0..) |entry, k| try w.print("{s}({d}, {d})", .{ if (k > 0) ", " else "", entry[0], entry[1] });
    try w.writeAll("]))");
}

/// A bucket's `line` and `message_id` (`template_id` in `--irout`).
pub const Origin = struct { line: usize = 0, message_id: usize = 0 };

pub const Inst = union(enum) {
    value: struct { parse_as: ValueType, value: usize, op_aux_no: usize = 0, line: usize = 0, message_id: usize = 0 },
    /// `LocationRule::Mapped` of a mixed component array's signal, used as a location.
    mapped: struct { signal_code: usize, accesses: []const MapAccess },
    /// `eq_size` is `Eq(SizeOption::Single(n))` for `.eq`, or with `eq_multiple` the number of its entries.
    /// `line` is the expression's, which the C producer prints.
    compute: struct { op: Op, eq_size: usize = 1, eq_multiple: Sizes = &.{}, op_aux_no: usize = 0, line: usize = 0, message_id: usize = 0, stack: []*Inst },
    /// `size` is the cells read (`InstrContext`), which a parallel subcomponent's outputs are awaited by.
    load: struct { address: Address, location: *Inst, size: usize = 1, multiple: Sizes = &.{}, line: usize = 0, message_id: usize = 0 },
    /// `dest_is_output`: a store to an output signal of the template, which a parallel run announces.
    /// `multiple` and `src_multiple` are the sizes of a mixed component signal, `src_cmp` the source's slot.
    store: struct { line: usize, message_id: usize, address: Address, location: *Inst, size: usize, src_size: usize, src: *Inst, dest_is_output: bool = false, multiple: Sizes = &.{}, src_multiple: Sizes = &.{}, src_cmp: ?*Inst = null },
    branch: struct { cond: *Inst, yes: []*Inst, no: []*Inst, line: usize = 0, message_id: usize = 0 },
    loop: struct { line: usize, message_id: usize = 0, cond: *Inst, body: []*Inst },
    /// `constraint` is `is_constraint_equality` (a `===`), which the C producer drops at `--sanity_check 0`.
    assert: struct { line: usize, message_id: usize, evaluate: *Inst, constraint: bool = false },
    log: struct { args: []const LogArg, line: usize = 0, message_id: usize = 0 },
    create: Create,
    call: Call,
    @"return": struct { size: usize, value: *Inst, line: usize = 0, message_id: usize = 0 },

    /// `AccessType`: the indexes into a signal or a bus field of `symbol_dim` dimensions, or a bus field.
    pub const MapAccess = union(enum) { indexed: struct { indexes: []*Inst, symbol_dim: usize }, qualified: usize };

    pub const Call = struct {
        line: usize,
        message_id: usize,
        symbol: []const u8,
        argument_sizes: []const usize,
        arguments: []*Inst,
        /// Null for a call inside an expression (`ReturnType::Intermediate`).
        final: ?Final,
        op_aux_no: usize = 0,
    };
    pub const Final = struct { address: Address, location: *Inst, size: usize, dest_is_output: bool = false, multiple: Sizes = &.{} };

    pub const LogArg = union(enum) { exp: *Inst, string: usize };

    pub const Create = struct {
        message_id: usize,
        symbol: []const u8,
        cmp: *Inst,
        signal_offset: usize,
        number_of_cmp: usize,
        /// Flattened positions of the created cells, ascending.
        defined_positions: []const usize,
        signal_offset_jump: usize,
        has_inputs: bool,
        /// B40: `name_subcomponent`, `dimensions`, and the cluster's DAG component offset and jump.
        name: []const u8 = "",
        dims: []const usize = &.{},
        component_offset: usize = 0,
        component_offset_jump: usize = 0,
        /// B40b: whether each defined position runs in parallel, `uniform_parallel` when they all agree, and
        /// `is_part_mixed_array_not_uniform_parallel` for a cell of a mixed array whose cells differ.
        parallel_positions: []const bool = &.{},
        uniform_parallel: ?bool = false,
        mixed_not_uniform_parallel: bool = false,
    };
};

/// The `line` and `message_id` of an expression bucket, which `compute_full_address` and `fold` copy.
pub fn originOf(inst: *const Inst) Origin {
    return switch (inst.*) {
        .value => |v| .{ .line = v.line, .message_id = v.message_id },
        .compute => |c| .{ .line = c.line, .message_id = c.message_id },
        .load => |l| .{ .line = l.line, .message_id = l.message_id },
        .call => |c| .{ .line = c.line, .message_id = c.message_id },
        else => .{},
    };
}

pub fn new(arena: std.mem.Allocator, inst: Inst) error{OutOfMemory}!*Inst {
    const slot = try arena.create(Inst);
    slot.* = inst;
    return slot;
}

/// `build_inputs_info::visit_list`, run before `reduce`: marks each store or call into a subcomponent input
/// as the last before the component runs, not the last, or unknown, and whether it decrements the input
/// counter. Instructions are visited last first; a slot is known when it is a plain number.
pub fn inputsInfo(arena: std.mem.Allocator, list: []*Inst) error{OutOfMemory}!void {
    var info: Inputs = .{ .arena = arena };
    try info.visitList(list, false);
}

const Inputs = struct {
    arena: std.mem.Allocator,
    /// `LastInfoMap` by slot: needs_decrement and found_last.
    status: std.AutoHashMapUnmanaged(usize, struct { decrement: bool, found_last: bool }) = .empty,
    /// Components a store reached through an unknown slot.
    unknown: std.StringHashMapUnmanaged(void) = .empty,
    /// Anonymous components whose last store was found.
    anonymous: std.StringHashMapUnmanaged(void) = .empty,

    fn visitList(self: *Inputs, list: []*Inst, inside_loop: bool) error{OutOfMemory}!void {
        var level: std.AutoHashMapUnmanaged(usize, void) = .empty;
        var k = list.len;
        while (k > 0) {
            k -= 1;
            switch (list[k].*) {
                .branch => |b| {
                    try self.visitList(b.yes, true);
                    try self.visitList(b.no, true);
                },
                .loop => |l| try self.visitList(l.body, true),
                .store => |*s| if (s.size != 0) try self.visitAddress(&s.address, &level, inside_loop),
                .call => |*c| if (c.final) |*f| if (f.size != 0) try self.visitAddress(&f.address, &level, inside_loop),
                else => {},
            }
        }
    }

    fn visitAddress(self: *Inputs, address: *Address, level: *std.AutoHashMapUnmanaged(usize, void), inside_loop: bool) error{OutOfMemory}!void {
        if (address.* != .subcmp or !address.subcmp.input) return;
        const sub = &address.subcmp;
        if (sub.anonymous) {
            // The first store met, the last to run, runs the component; none decrements.
            const entry = try self.anonymous.getOrPut(self.arena, sub.name);
            sub.status = if (entry.found_existing) .no_last else .last;
            sub.needs_decrement = false;
            return;
        }
        if (sub.cmp.* != .value) {
            sub.status = .unknown;
            sub.needs_decrement = true;
            try self.unknown.put(self.arena, sub.name, {});
            return;
        }
        const slot = sub.cmp.value.value;
        if (self.status.getPtr(slot)) |last| {
            if (last.found_last) {
                sub.status = .no_last;
                sub.needs_decrement = last.decrement;
            } else if (level.contains(slot)) {
                sub.status = .no_last;
                sub.needs_decrement = true;
            } else {
                sub.status = .unknown;
                sub.needs_decrement = true;
                if (inside_loop) try level.put(self.arena, slot, {}) else last.found_last = true;
            }
            return;
        }
        if (inside_loop) {
            sub.status = .unknown;
            sub.needs_decrement = true;
            try self.status.put(self.arena, slot, .{ .decrement = true, .found_last = false });
            try level.put(self.arena, slot, {});
            return;
        }
        const known = !self.unknown.contains(sub.name);
        sub.status = if (known) .last else .unknown;
        sub.needs_decrement = !known;
        try self.status.put(self.arena, slot, .{ .decrement = !known, .found_last = true });
    }
};

/// `reduce_stack::reduce_instruction`, in place.
pub fn reduce(inst: *Inst) void {
    switch (inst.*) {
        .value => {},
        .mapped => |m| for (m.accesses) |access| switch (access) {
            .indexed => |i| reduceList(i.indexes),
            .qualified => {},
        },
        .compute => |*c| {
            for (c.stack) |s| reduce(s);
            if (!c.op.isAddress() or c.op == .to_address) return;
            const a = c.stack[0].*;
            const b = c.stack[1].*;
            if (a == .value and b == .value and a.value.parse_as == .u32 and b.value.parse_as == .u32) {
                const folded = if (c.op == .mul_address) a.value.value * b.value.value else a.value.value + b.value.value;
                // A copy first: `c` points into `inst`, which the new value overwrites as it is built.
                const value: Inst = .{ .value = .{ .parse_as = .u32, .value = folded, .op_aux_no = c.op_aux_no, .line = c.line, .message_id = c.message_id } };
                inst.* = value;
            }
        },
        .load => |*l| {
            reduceAddress(&l.address);
            reduce(l.location);
        },
        .store => |*s| {
            reduceAddress(&s.address);
            reduce(s.location);
            reduce(s.src);
        },
        .branch => |b| {
            reduce(b.cond);
            reduceList(b.yes);
            reduceList(b.no);
        },
        .loop => |l| {
            reduce(l.cond);
            reduceList(l.body);
        },
        .assert => |a| reduce(a.evaluate),
        .log => |l| for (l.args) |arg| switch (arg) {
            .exp => |e| reduce(e),
            .string => {},
        },
        .create => |c| reduce(c.cmp),
        .call => |*c| {
            reduceList(c.arguments);
            if (c.final) |*f| {
                reduce(f.location);
                reduceAddress(&f.address);
            }
        },
        .@"return" => |r| reduce(r.value),
    }
}

fn reduceAddress(address: *Address) void {
    switch (address.*) {
        .subcmp => |s| reduce(s.cmp),
        else => {},
    }
}

pub fn reduceList(list: []*Inst) void {
    for (list) |i| reduce(i);
}

/// `build_stack::build_list`: the expression stack depth. A call among an operation's operands, such as a whole
/// side of `===`, reaches the reference's `unreachable!()` (`build_stack.rs:68`).
pub fn buildList(list: []*Inst, fresh: usize) error{CallInComputation}!usize {
    var max: usize = 0;
    for (list) |i| max = @max(max, try build(i, fresh));
    return max;
}

fn build(inst: *Inst, fresh: usize) error{CallInComputation}!usize {
    return switch (inst.*) {
        .mapped => unreachable,
        .branch => |b| @max(try build(b.cond, fresh), @max(try buildList(b.yes, fresh), try buildList(b.no, fresh))),
        .compute => try buildCompute(inst, fresh),
        .load => (try buildLoad(inst, fresh))[0],
        .loop => |l| @max(try build(l.cond, fresh), try buildList(l.body, fresh)),
        .store => |s| @max(@max(try build(s.src, fresh), (try buildAddressInst(s.location, fresh))[0]), (try buildAddressType(s.address, fresh))[0]),
        .value => |*v| blk: {
            v.op_aux_no = fresh;
            break :blk fresh + 1;
        },
        .assert => |a| try build(a.evaluate, fresh),
        .log => |l| blk: {
            var max: usize = 0;
            for (l.args) |arg| switch (arg) {
                .exp => |e| max = @max(max, try build(e, fresh)),
                .string => {},
            };
            break :blk max;
        },
        .create => |c| try build(c.cmp, fresh),
        .call => |*c| try buildCall(c, fresh),
        .@"return" => |r| try build(r.value, fresh),
    };
}

fn buildCall(c: *Inst.Call, start: usize) error{CallInComputation}!usize {
    var fresh = start;
    var max = fresh;
    if (c.final) |f| {
        max = @max((try buildAddressType(f.address, fresh))[0], (try buildAddressInst(f.location, fresh))[0]);
    } else {
        c.op_aux_no = fresh;
        fresh += 1;
    }
    for (c.arguments) |a| {
        fresh += 1;
        max = @max(max, try build(a, fresh));
    }
    return max;
}

fn buildInComputation(inst: *Inst, fresh: usize) error{CallInComputation}![2]usize {
    return switch (inst.*) {
        .call => error.CallInComputation,
        .compute => .{ try buildCompute(inst, fresh), fresh + 1 },
        .load => try buildLoad(inst, fresh),
        .value => |*v| blk: {
            v.op_aux_no = fresh;
            break :blk .{ fresh + 1, fresh + 1 };
        },
        else => unreachable,
    };
}

fn buildCompute(inst: *Inst, start: usize) error{CallInComputation}!usize {
    const c = &inst.compute;
    std.debug.assert(!c.op.isAddress());
    c.op_aux_no = start;
    var fresh = start + 1;
    var max = fresh;
    for (c.stack) |s| {
        const depth, const next = try buildInComputation(s, fresh);
        max = @max(max, depth);
        fresh = next;
    }
    return max;
}

fn buildLoad(inst: *Inst, fresh: usize) error{CallInComputation}![2]usize {
    const l = inst.load;
    const v0, const f0 = try buildAddressType(l.address, fresh);
    const v1, const f1 = try buildAddressInst(l.location, f0);
    return .{ @max(v0, v1), f1 };
}

fn buildAddressType(address: Address, fresh: usize) error{CallInComputation}![2]usize {
    switch (address) {
        .subcmp => |s| {
            const depth, const next = try buildAddressInst(s.cmp, fresh);
            return .{ @max(fresh, depth), next };
        },
        else => return .{ fresh, fresh },
    }
}

fn buildAddressInst(inst: *Inst, start: usize) error{CallInComputation}![2]usize {
    switch (inst.*) {
        .value => return .{ 0, start },
        .mapped => |m| {
            var fresh = start;
            var max = start;
            for (m.accesses) |access| switch (access) {
                .indexed => |indexed| for (indexed.indexes) |i| {
                    const depth, const next = try buildAddressInst(i, fresh);
                    max = @max(max, depth);
                    fresh = next;
                },
                .qualified => {},
            };
            return .{ max, fresh };
        },
        .compute => |c| {
            var fresh = start;
            var max = start;
            for (c.stack) |s| {
                const depth, const next = if (c.op == .to_address) try buildInComputation(s, fresh) else try buildAddressInst(s, fresh);
                max = @max(max, depth);
                fresh = next;
            }
            return .{ max, fresh };
        },
        else => unreachable,
    }
}
