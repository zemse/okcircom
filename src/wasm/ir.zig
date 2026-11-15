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
    subcmp: struct { cmp: *Inst, header: []const u8 },
};

pub const Inst = union(enum) {
    value: struct { parse_as: ValueType, value: usize, op_aux_no: usize = 0 },
    /// `LocationRule::Mapped` of a mixed component array's signal, used as a location.
    mapped: struct { signal_code: usize, indexes: []*Inst, symbol_dim: usize },
    /// `eq_size` is `Eq(SizeOption::Single(n))` for `.eq`.
    compute: struct { op: Op, eq_size: usize = 1, op_aux_no: usize = 0, stack: []*Inst },
    load: struct { address: Address, location: *Inst },
    store: struct { line: usize, message_id: usize, address: Address, location: *Inst, size: usize, src_size: usize, src: *Inst },
    branch: struct { cond: *Inst, yes: []*Inst, no: []*Inst },
    loop: struct { line: usize, cond: *Inst, body: []*Inst },
    assert: struct { line: usize, message_id: usize, evaluate: *Inst },
    log: []const LogArg,
    create: Create,
    call: Call,
    @"return": struct { size: usize, value: *Inst },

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
    pub const Final = struct { address: Address, location: *Inst, size: usize };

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
    };
};

pub fn new(arena: std.mem.Allocator, inst: Inst) error{OutOfMemory}!*Inst {
    const slot = try arena.create(Inst);
    slot.* = inst;
    return slot;
}

/// `reduce_stack::reduce_instruction`, in place.
pub fn reduce(inst: *Inst) void {
    switch (inst.*) {
        .value => {},
        .mapped => |m| reduceList(m.indexes),
        .compute => |*c| {
            for (c.stack) |s| reduce(s);
            if (!c.op.isAddress() or c.op == .to_address) return;
            const a = c.stack[0].*;
            const b = c.stack[1].*;
            if (a == .value and b == .value and a.value.parse_as == .u32 and b.value.parse_as == .u32) {
                const folded = if (c.op == .mul_address) a.value.value * b.value.value else a.value.value + b.value.value;
                inst.* = .{ .value = .{ .parse_as = .u32, .value = folded, .op_aux_no = c.op_aux_no } };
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
        .log => |args| for (args) |arg| switch (arg) {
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

/// `build_stack::build_list`: the expression stack depth.
pub fn buildList(list: []*Inst, fresh: usize) usize {
    var max: usize = 0;
    for (list) |i| max = @max(max, build(i, fresh));
    return max;
}

fn build(inst: *Inst, fresh: usize) usize {
    return switch (inst.*) {
        .mapped => unreachable,
        .branch => |b| @max(build(b.cond, fresh), @max(buildList(b.yes, fresh), buildList(b.no, fresh))),
        .compute => buildCompute(inst, fresh),
        .load => buildLoad(inst, fresh)[0],
        .loop => |l| @max(build(l.cond, fresh), buildList(l.body, fresh)),
        .store => |s| @max(@max(build(s.src, fresh), buildAddressInst(s.location, fresh)[0]), buildAddressType(s.address, fresh)[0]),
        .value => |*v| blk: {
            v.op_aux_no = fresh;
            break :blk fresh + 1;
        },
        .assert => |a| build(a.evaluate, fresh),
        .log => |args| blk: {
            var max: usize = 0;
            for (args) |arg| switch (arg) {
                .exp => |e| max = @max(max, build(e, fresh)),
                .string => {},
            };
            break :blk max;
        },
        .create => |c| build(c.cmp, fresh),
        .call => |*c| buildCall(c, fresh),
        .@"return" => |r| build(r.value, fresh),
    };
}

fn buildCall(c: *Inst.Call, start: usize) usize {
    var fresh = start;
    var max = fresh;
    if (c.final) |f| {
        max = @max(buildAddressType(f.address, fresh)[0], buildAddressInst(f.location, fresh)[0]);
    } else {
        c.op_aux_no = fresh;
        fresh += 1;
    }
    for (c.arguments) |a| {
        fresh += 1;
        max = @max(max, build(a, fresh));
    }
    return max;
}

fn buildInComputation(inst: *Inst, fresh: usize) [2]usize {
    return switch (inst.*) {
        .call => .{ build(inst, fresh), fresh + 1 },
        .compute => .{ buildCompute(inst, fresh), fresh + 1 },
        .load => buildLoad(inst, fresh),
        .value => |*v| blk: {
            v.op_aux_no = fresh;
            break :blk .{ fresh + 1, fresh + 1 };
        },
        else => unreachable,
    };
}

fn buildCompute(inst: *Inst, start: usize) usize {
    const c = &inst.compute;
    std.debug.assert(!c.op.isAddress());
    c.op_aux_no = start;
    var fresh = start + 1;
    var max = fresh;
    for (c.stack) |s| {
        const depth, const next = buildInComputation(s, fresh);
        max = @max(max, depth);
        fresh = next;
    }
    return max;
}

fn buildLoad(inst: *Inst, fresh: usize) [2]usize {
    const l = inst.load;
    const v0, const f0 = buildAddressType(l.address, fresh);
    const v1, const f1 = buildAddressInst(l.location, f0);
    return .{ @max(v0, v1), f1 };
}

fn buildAddressType(address: Address, fresh: usize) [2]usize {
    switch (address) {
        .subcmp => |s| {
            const depth, const next = buildAddressInst(s.cmp, fresh);
            return .{ @max(fresh, depth), next };
        },
        else => return .{ fresh, fresh },
    }
}

fn buildAddressInst(inst: *Inst, start: usize) [2]usize {
    switch (inst.*) {
        .value => return .{ 0, start },
        .mapped => |m| {
            var fresh = start;
            var max = start;
            for (m.indexes) |i| {
                const depth, const next = buildAddressInst(i, fresh);
                max = @max(max, depth);
                fresh = next;
            }
            return .{ max, fresh };
        },
        .compute => |c| {
            var fresh = start;
            var max = start;
            for (c.stack) |s| {
                const depth, const next = if (c.op == .to_address) buildInComputation(s, fresh) else buildAddressInst(s, fresh);
                max = @max(max, depth);
                fresh = next;
            }
            return .{ max, fresh };
        },
        else => unreachable,
    }
}
