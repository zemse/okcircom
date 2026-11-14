const std = @import("std");
const api = @import("api");
const lane = @import("lane");

// Hand-built plans run against hand-computed values and an independent big-integer check. Original
// signal order follows the plan tests: outputs, inputs, intermediates per component, main first.
const testing = std.testing;
const gpa = testing.allocator;
const ir = api.witness;
const Instruction = ir.Instruction;
const SignalKind = ir.SignalKind;

test {
    _ = @import("sweep.zig");
}

const p: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

fn r(index: u32) ir.Register {
    return @fromBackingInt(index);
}

fn v(index: u32) ir.Local {
    return @fromBackingInt(index);
}

fn k(index: u32) ir.BlockId {
    return @fromBackingInt(index);
}

fn s(index: u32) api.SignalId {
    return @fromBackingInt(index);
}

fn at(start: u32) api.Span {
    return .{ .source = @fromBackingInt(0), .start = start, .end = start + 1 };
}

fn number(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

fn own(offset: u32) ir.SignalRef {
    return .{ .offset = offset };
}

fn sub(slot: u32, offset: u32) ir.SignalRef {
    return .{ .owner = .{ .component = @fromBackingInt(slot) }, .offset = offset };
}

fn constant(result: u32, value: u256) Instruction {
    return .{ .constant = .{ .result = r(result), .value = number(value) } };
}

fn load(result: u32, signal: ir.SignalRef) Instruction {
    return .{ .load_signal = .{ .result = r(result), .signal = signal, .span = at(result) } };
}

fn store(signal: ir.SignalRef, value: u32) Instruction {
    return .{ .store_signal = .{ .signal = signal, .value = r(value), .origin = .witness, .span = at(100 + value) } };
}

fn feed(slot: u32, offset: u32, value: u32, trigger: ir.Trigger) Instruction {
    return .{ .store_signal = .{ .signal = sub(slot, offset), .value = r(value), .origin = .constrained, .trigger = trigger, .span = at(200 + offset) } };
}

fn binary(result: u32, opcode: ir.Opcode, left: u32, right: u32) Instruction {
    return .{ .binary = .{ .result = r(result), .opcode = opcode, .left = r(left), .right = r(right), .span = at(300 + result) } };
}

fn input(signal: u32, value: u256) api.SignalValue {
    return .{ .signal = s(signal), .value = number(value) };
}

/// One main instance of one body; signal IDs are 1..n in layout order.
const Single = struct {
    ids: [64]api.SignalId = undefined,
    inputs: [64]api.SignalId = undefined,
    bodies: [1]ir.Body = undefined,
    instances: [1]ir.Instance = undefined,

    fn plan(self: *Single, kinds: []const SignalKind, blocks: []const []const Instruction, registers: u32, locals: u32) ir.Plan {
        var count: usize = 0;
        for (kinds, 0..) |kind, index| {
            self.ids[index] = s(@intCast(index + 1));
            if (kind == .input) {
                self.inputs[count] = self.ids[index];
                count += 1;
            }
        }
        self.bodies = .{.{ .name = "T", .template = @fromBackingInt(0), .signals = kinds, .components = &.{}, .registers = registers, .locals = locals, .blocks = blocks }};
        self.instances = .{.{ .body = @fromBackingInt(0), .signals = self.ids[0..kinds.len], .components = &.{} }};
        return .{ .bodies = &self.bodies, .instances = &self.instances, .main = @fromBackingInt(0), .signal_count = @intCast(kinds.len + 1), .input_signals = self.inputs[0..count] };
    }
};

fn run(plan: ir.Plan, inputs: []const api.SignalValue) ![]const api.FieldElement {
    var owned = try lane.execute(gpa, plan, inputs);
    defer owned.deinit();
    return try gpa.dupe(api.FieldElement, owned.value);
}

fn expectFault(plan: ir.Plan, inputs: []const api.SignalValue, options: lane.Options, expected: anyerror, reason: lane.Reason) !lane.Fault {
    var fault: lane.Fault = undefined;
    try testing.expectError(expected, lane.executeWith(gpa, plan, inputs, options, &fault));
    try testing.expectEqual(reason, fault.reason);
    return fault;
}

test "registration is enabled" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
}

// Every opcode on x = 7, y = 3, then signed and shift boundaries on x = -1 (p - 1).
const ops = [_]ir.Opcode{ .add, .sub, .mul, .div, .pow, .int_div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor, .eq, .ne, .lt, .le, .gt, .ge, .bool_and, .bool_or };
const op_kinds = kinds: {
    var list: [ops.len + 5]SignalKind = undefined;
    @memset(list[0 .. ops.len + 3], .output);
    list[ops.len + 3] = .input;
    list[ops.len + 4] = .input;
    break :kinds list;
};
const op_code = code: {
    var list: [2 + 2 * ops.len + 6]Instruction = undefined;
    list[0] = load(0, own(ops.len + 3));
    list[1] = load(1, own(ops.len + 4));
    for (ops, 0..) |opcode, index| {
        list[2 + 2 * index] = binary(2 + index, opcode, 0, 1);
        list[3 + 2 * index] = store(own(index), 2 + index);
    }
    const tail = 2 + 2 * ops.len;
    list[tail] = .{ .unary = .{ .result = r(40), .opcode = .neg, .operand = r(0) } };
    list[tail + 1] = store(own(ops.len), 40);
    list[tail + 2] = .{ .unary = .{ .result = r(41), .opcode = .complement, .operand = r(0) } };
    list[tail + 3] = store(own(ops.len + 1), 41);
    list[tail + 4] = .{ .unary = .{ .result = r(42), .opcode = .bool_not, .operand = r(0) } };
    list[tail + 5] = store(own(ops.len + 2), 42);
    break :code list;
};
const op_blocks = [_][]const Instruction{&op_code};

fn operations(x: u256, y: u256) ![]const api.FieldElement {
    var single: Single = .{};
    const plan = single.plan(&op_kinds, &op_blocks, 43, 0);
    return run(plan, &.{ input(ops.len + 4, x), input(ops.len + 5, y) });
}

test "every opcode agrees with hand-computed values" {
    const out = try operations(7, 3);
    defer gpa.free(out);
    // 7 / 3 is 7 * 3^-1; 3^-1 = (2p + 1) / 3.
    const third = (2 * p + 1) / 3;
    const expected = [_]u256{ 10, 4, 21, (7 * third) % p, 343, 2, 1, 56, 0, 3, 7, 4, 0, 1, 0, 0, 1, 1, 1, 1, p - 7, (1 << 254) - 1 - 7 - p, 0 };
    try testing.expectEqual(1, residue(out[0]));
    for (expected, out[1 .. expected.len + 1]) |want, got| try testing.expectEqual(want, residue(got));
    try testing.expectEqual(7, residue(out[expected.len + 1]));
}

test "signed comparisons and runtime shift boundaries" {
    const minus_one = try operations(p - 1, 1);
    defer gpa.free(minus_one);
    // -1 < 1, -1 \ 1 is the residue itself, -1 % 1 = 0.
    try testing.expectEqual(1, residue(minus_one[1 + 14]));
    try testing.expectEqual(0, residue(minus_one[1 + 16]));
    try testing.expectEqual(p - 1, residue(minus_one[1 + 5]));
    // A shift by -1 is a shift the other way: x << -1 == x >> 1.
    const back = try operations(8, p - 1);
    defer gpa.free(back);
    try testing.expectEqual(4, residue(back[1 + 7]));
    try testing.expectEqual(16, residue(back[1 + 8]));
    // Fr_shl/Fr_shr give zero from 254 on, where compile time reports division by zero from 2^64.
    const far = try operations(8, 1 << 64);
    defer gpa.free(far);
    try testing.expectEqual(0, residue(far[1 + 7]));
    try testing.expectEqual(0, residue(far[1 + 8]));
    const masked = try operations(3, 253);
    defer gpa.free(masked);
    try testing.expectEqual(1 << 253, residue(masked[1 + 7]));
}

test "field division by zero gives zero as the reference's Fr_div does" {
    for ([_]u256{ 5, 0 }) |numerator| {
        const code = [_]Instruction{ load(0, own(1)), constant(1, 0), binary(2, .div, 0, 1), store(own(0), 2) };
        const blocks = [_][]const Instruction{&code};
        var single: Single = .{};
        const values = try run(single.plan(&.{ .output, .input }, &blocks, 3, 0), &.{input(2, numerator)});
        defer gpa.free(values);
        try testing.expectEqual(0, residue(values[1]));
    }
}

test "integer division by zero fails at its span without values" {
    for ([_]ir.Opcode{ .int_div, .mod }) |opcode| {
        const code = [_]Instruction{ load(0, own(1)), constant(1, 0), binary(2, opcode, 0, 1), store(own(0), 2) };
        const blocks = [_][]const Instruction{&code};
        var single: Single = .{};
        const plan = single.plan(&.{ .output, .input }, &blocks, 3, 0);
        const fault = try expectFault(plan, &.{input(2, 5)}, .{}, error.DivisionByZero, .division_by_zero);
        try testing.expectEqual(at(302), fault.span.?);
        try testing.expectEqual(@as(?api.InstanceId, @fromBackingInt(0)), fault.instance);
        try testing.expectEqual(@as(u32, 2), fault.instruction.?);
        try testing.expectEqual(@as(?api.SignalId, null), fault.signal);
    }
}

// x ** 65537, x / y, (x * y + 5) \ 7, (x ^ y) % y, ~x & y over large residues, checked with std.math.big.
test "independent big-integer arithmetic check" {
    const code = [_]Instruction{
        load(0, own(5)),
        load(1, own(6)),
        constant(2, 65537),
        binary(3, .pow, 0, 2),
        store(own(0), 3),
        binary(4, .div, 0, 1),
        store(own(1), 4),
        binary(5, .mul, 0, 1),
        constant(6, 5),
        binary(7, .add, 5, 6),
        constant(8, 7),
        binary(9, .int_div, 7, 8),
        store(own(2), 9),
        binary(10, .bit_xor, 0, 1),
        binary(11, .mod, 10, 1),
        store(own(3), 11),
        .{ .unary = .{ .result = r(12), .opcode = .complement, .operand = r(0) } },
        binary(13, .bit_and, 12, 1),
        store(own(4), 13),
    };
    const blocks = [_][]const Instruction{&code};
    var prng: std.Random.DefaultPrng = .init(0x23);
    for (0..8) |_| {
        const x = prng.random().int(u256) % p;
        const y = prng.random().int(u256) % p | 1;
        var single: Single = .{};
        const plan = single.plan(&.{ .output, .output, .output, .output, .output, .input, .input }, &blocks, 14, 0);
        const out = try run(plan, &.{ input(6, x), input(7, y) });
        defer gpa.free(out);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const modulus = try big(a, p);
        const bx = try big(a, x);
        const by = try big(a, y);
        try testing.expectEqual(try modPow(a, bx, try big(a, 65537), modulus), residue(out[1]));
        const inverse = try modPow(a, by, try big(a, p - 2), modulus);
        try testing.expectEqual(try mulMod(a, bx, try big(a, inverse), modulus), residue(out[2]));
        const product = try mulMod(a, bx, by, modulus);
        try testing.expectEqual(((product + 5) % p) / 7, residue(out[3]));
        const xored = x ^ y;
        try testing.expectEqual((if (xored >= p) xored - p else xored) % y, residue(out[4]));
        const flipped = ((1 << 254) - 1) - x;
        try testing.expectEqual((if (flipped >= p) flipped - p else flipped) & y, residue(out[5]));
    }
}

fn big(a: std.mem.Allocator, value: u256) !std.math.big.int.Managed {
    return std.math.big.int.Managed.initSet(a, value);
}

fn mulMod(a: std.mem.Allocator, x: std.math.big.int.Managed, y: std.math.big.int.Managed, modulus: std.math.big.int.Managed) !u256 {
    var product = try std.math.big.int.Managed.init(a);
    try product.mul(&x, &y);
    var quotient = try std.math.big.int.Managed.init(a);
    var remainder = try std.math.big.int.Managed.init(a);
    try quotient.divFloor(&remainder, &product, &modulus);
    return remainder.toInt(u256);
}

fn modPow(a: std.mem.Allocator, base: std.math.big.int.Managed, exponent: std.math.big.int.Managed, modulus: std.math.big.int.Managed) !u256 {
    var result = try big(a, 1);
    var square = try base.clone();
    const bits = try exponent.toInt(u256);
    var position: u9 = 0;
    while (position < 256) : (position += 1) {
        if ((bits >> @intCast(position)) & 1 == 1) result = try big(a, try mulMod(a, result, square, modulus));
        square = try big(a, try mulMod(a, square, square, modulus));
    }
    return result.toInt(u256);
}

// template Multiplier() { signal input a; signal input b; signal output c; c <== a * b; }
// template Main() { signal input x; signal input y; signal output z;
//   component m = Multiplier(); m.a <== x; m.b <== y; z <== m.c; }
// Original IDs: main z=1 x=2 y=3, child c=4 a=5 b=6.
const multiplier_code = [_]Instruction{ load(0, own(1)), load(1, own(2)), binary(2, .mul, 0, 1), store(own(0), 2) };
const multiplier_blocks = [_][]const Instruction{&multiplier_code};
const io_kinds = [_]SignalKind{ .output, .input, .input };

fn twoLevel(main_blocks: []const []const Instruction) ir.Plan {
    const Static = struct {
        var bodies: [2]ir.Body = undefined;
        var instances: [2]ir.Instance = undefined;
        const main_ids = [_]api.SignalId{ s(1), s(2), s(3) };
        const child_ids = [_]api.SignalId{ s(4), s(5), s(6) };
        const children = [_]api.InstanceId{@fromBackingInt(1)};
        const slots = [_]ir.BodyId{@fromBackingInt(1)};
    };
    Static.bodies = .{
        .{ .name = "Main", .template = @fromBackingInt(1), .signals = &io_kinds, .components = &Static.slots, .registers = 3, .locals = 0, .blocks = main_blocks },
        .{ .name = "Multiplier", .template = @fromBackingInt(0), .signals = &io_kinds, .components = &.{}, .registers = 3, .locals = 0, .blocks = &multiplier_blocks },
    };
    Static.instances = .{
        .{ .body = @fromBackingInt(0), .signals = &Static.main_ids, .components = &Static.children },
        .{ .body = @fromBackingInt(1), .signals = &Static.child_ids, .components = &.{} },
    };
    return .{ .bodies = &Static.bodies, .instances = &Static.instances, .main = @fromBackingInt(0), .signal_count = 7, .input_signals = Static.main_ids[1..] };
}

test "input counters run a component on its last input" {
    for ([_]ir.Trigger{ .not_last, .unknown }) |first| {
        const code = [_]Instruction{ .{ .create_component = .{ .slot = @fromBackingInt(0), .span = at(1) } }, load(0, own(1)), feed(0, 1, 0, first), load(1, own(2)), feed(0, 2, 1, if (first == .unknown) .unknown else .last), load(2, sub(0, 0)), store(own(0), 2) };
        const blocks = [_][]const Instruction{&code};
        const out = try run(twoLevel(&blocks), &.{ input(3, 6), input(2, 5) });
        defer gpa.free(out);
        const expected = [_]u256{ 1, 30, 5, 6, 30, 5, 6 };
        for (expected, out) |want, got| try testing.expectEqual(want, residue(got));
    }
}

test "component faults name the store" {
    const create: Instruction = .{ .create_component = .{ .slot = @fromBackingInt(0), .span = at(1) } };
    const inputs = [_]api.SignalValue{ input(2, 5), input(3, 6) };
    {
        // A store before creation.
        const code = [_]Instruction{ load(0, own(1)), feed(0, 1, 0, .not_last) };
        const fault = try expectFault(twoLevel(&.{&code}), &inputs, .{}, error.InvalidCircuit, .component_not_created);
        try testing.expectEqual(at(201), fault.span.?);
    }
    {
        // `last` while one input is still missing, and `not_last` on the final input.
        const early = [_]Instruction{ create, load(0, own(1)), feed(0, 1, 0, .last) };
        _ = try expectFault(twoLevel(&.{&early}), &inputs, .{}, error.InvalidCircuit, .input_counter);
        const late = [_]Instruction{ create, load(0, own(1)), feed(0, 1, 0, .not_last), feed(0, 2, 0, .not_last) };
        const fault = try expectFault(twoLevel(&.{&late}), &inputs, .{}, error.InvalidCircuit, .input_counter);
        try testing.expectEqual(s(6), fault.signal.?);
    }
    {
        // Reading an output of a component that never ran: zero, as the reference reads it, or a fault
        // under `strict`.
        const code = [_]Instruction{ create, load(0, own(1)), feed(0, 1, 0, .not_last), load(2, sub(0, 0)), store(own(0), 2) };
        const fault = try expectFault(twoLevel(&.{&code}), &inputs, .{ .strict = true }, error.InvalidCircuit, .uninitialized_signal);
        try testing.expectEqual(s(4), fault.signal.?);
        var owned = try lane.execute(gpa, twoLevel(&.{&code}), &inputs);
        defer owned.deinit();
        try testing.expectEqual(0, residue(owned.value[1]));
        try testing.expectEqual(5, residue(owned.value[5]));
        try testing.expectEqual(0, residue(owned.value[4]));
    }
    {
        const code = [_]Instruction{ create, create };
        _ = try expectFault(twoLevel(&.{&code}), &inputs, .{}, error.InvalidCircuit, .component_recreated);
    }
    {
        // Everything ran but main's output was never stored.
        const code = [_]Instruction{ create, load(0, own(1)), feed(0, 1, 0, .not_last), feed(0, 2, 0, .last) };
        const fault = try expectFault(twoLevel(&.{&code}), &inputs, .{ .strict = true }, error.InvalidCircuit, .signal_unassigned);
        try testing.expectEqual(s(1), fault.signal.?);
        var owned = try lane.execute(gpa, twoLevel(&.{&code}), &inputs);
        defer owned.deinit();
        try testing.expectEqual(0, residue(owned.value[1]));
    }
}

test "a component without inputs runs at creation" {
    const Static = struct {
        const consts = [_]Instruction{ constant(0, 9), store(own(0), 0) };
        const consts_blocks = [_][]const Instruction{&consts};
        const main = [_]Instruction{ .{ .create_component = .{ .slot = @fromBackingInt(0), .span = at(1) } }, load(0, sub(0, 0)), store(own(0), 0) };
        const main_blocks = [_][]const Instruction{&main};
        const bodies = [_]ir.Body{
            .{ .name = "Main", .template = @fromBackingInt(1), .signals = &.{.output}, .components = &.{@fromBackingInt(1)}, .registers = 1, .locals = 0, .blocks = &main_blocks },
            .{ .name = "Nine", .template = @fromBackingInt(0), .signals = &.{.output}, .components = &.{}, .registers = 1, .locals = 0, .blocks = &consts_blocks },
        };
        const instances = [_]ir.Instance{
            .{ .body = @fromBackingInt(0), .signals = &.{s(1)}, .components = &.{@fromBackingInt(1)} },
            .{ .body = @fromBackingInt(1), .signals = &.{s(2)}, .components = &.{} },
        };
    };
    const out = try run(.{ .bodies = &Static.bodies, .instances = &Static.instances, .main = @fromBackingInt(0), .signal_count = 3, .input_signals = &.{} }, &.{});
    defer gpa.free(out);
    try testing.expectEqual(9, residue(out[1]));
    try testing.expectEqual(9, residue(out[2]));
}

// var acc = 0; for (var i = 0; i < n; i++) { if (i % 2 == 0) acc += i; else acc += 10; } out <-- acc;
// with locals acc (0) and i (1).
const loop_header = [_]Instruction{ .{ .load_local = .{ .result = r(5), .local = v(1) } }, binary(2, .lt, 5, 0) };

test "loops, branches and locals" {
    const entry = [_]Instruction{
        load(0, own(1)),
        constant(1, 0),
        .{ .store_local = .{ .local = v(0), .value = r(1) } },
        .{ .store_local = .{ .local = v(1), .value = r(1) } },
        .{ .loop = .{ .header = k(1), .condition = r(2), .body = k(2) } },
        .{ .load_local = .{ .result = r(1), .local = v(0) } },
        store(own(0), 1),
    };
    const body = [_]Instruction{
        .{ .load_local = .{ .result = r(5), .local = v(1) } },
        constant(6, 2),
        binary(7, .mod, 5, 6),
        constant(8, 0),
        binary(9, .eq, 7, 8),
        .{ .branch = .{ .condition = r(9), .then = k(3), .otherwise = k(4) } },
        constant(6, 1),
        binary(7, .add, 5, 6),
        .{ .store_local = .{ .local = v(1), .value = r(7) } },
    };
    const even = [_]Instruction{ .{ .load_local = .{ .result = r(10), .local = v(0) } }, binary(11, .add, 10, 5), .{ .store_local = .{ .local = v(0), .value = r(11) } } };
    const odd = [_]Instruction{ .{ .load_local = .{ .result = r(10), .local = v(0) } }, constant(12, 10), binary(11, .add, 10, 12), .{ .store_local = .{ .local = v(0), .value = r(11) } } };
    const blocks = [_][]const Instruction{ &entry, &loop_header, &body, &even, &odd };
    for ([_][2]u256{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 10 }, .{ 7, 42 } }) |case| {
        var single: Single = .{};
        const out = try run(single.plan(&.{ .output, .input }, &blocks, 13, 2), &.{input(2, case[0])});
        defer gpa.free(out);
        try testing.expectEqual(case[1], residue(out[1]));
    }
}

// for (var i = 0; i < n; i++) { acc += i; s[i] <-- i + 1; } t <-- acc;  where s has two cells and n is a
// known bound; the index is known but checked against the extent at run time.
fn indexed(bound: u256, options: lane.Options, fault: ?*lane.Fault) !api.Owned([]const api.FieldElement) {
    const entry = [_]Instruction{
        constant(0, bound),
        constant(1, 0),
        .{ .store_local = .{ .local = v(0), .value = r(1) } },
        .{ .store_local = .{ .local = v(1), .value = r(1) } },
        .{ .loop = .{ .header = k(1), .condition = r(2), .body = k(2) } },
        .{ .load_local = .{ .result = r(1), .local = v(0) } },
        store(own(0), 1),
    };
    const body = [_]Instruction{
        .{ .load_local = .{ .result = r(5), .local = v(1) } },
        .{ .load_local = .{ .result = r(10), .local = v(0) } },
        binary(11, .add, 10, 5),
        .{ .store_local = .{ .local = v(0), .value = r(11) } },
        constant(6, 1),
        binary(7, .add, 5, 6),
        .{ .store_signal = .{ .signal = .{ .offset = 1, .index = r(5), .extent = 2 }, .value = r(7), .origin = .witness, .span = at(8) } },
        .{ .store_local = .{ .local = v(1), .value = r(7) } },
    };
    const blocks = [_][]const Instruction{ &entry, &loop_header, &body };
    var single: Single = .{};
    return lane.executeWith(gpa, single.plan(&.{ .intermediate, .intermediate, .intermediate }, &blocks, 13, 2), &.{}, options, fault);
}

test "indexes are checked against their extent" {
    var owned = try indexed(2, .{}, null);
    defer owned.deinit();
    const expected = [_]u256{ 1, 1, 1, 2 };
    for (expected, owned.value) |want, got| try testing.expectEqual(want, residue(got));
    var fault: lane.Fault = undefined;
    try testing.expectError(error.InvalidCircuit, indexed(3, .{}, &fault));
    try testing.expectEqual(lane.Reason.index_out_of_range, fault.reason);
    try testing.expectEqual(at(8), fault.span.?);
    // One iteration leaves the second cell unassigned: zero, or a fault under `strict`.
    try testing.expectError(error.InvalidCircuit, indexed(1, .{ .strict = true }, &fault));
    try testing.expectEqual(lane.Reason.signal_unassigned, fault.reason);
    try testing.expectEqual(s(3), fault.signal.?);
    var zeroed = try indexed(1, .{}, null);
    defer zeroed.deinit();
    try testing.expectEqual(0, residue(zeroed.value[3]));
    try testing.expectEqual(1, residue(zeroed.value[2]));
}

// function fact(n) { if (n == 0) return 1; return n * fact(n - 1); }  with two results: (n!, n).
const fact_entry = [_]Instruction{
    .{ .load_local = .{ .result = r(0), .local = v(0) } },
    constant(1, 0),
    binary(2, .eq, 0, 1),
    .{ .branch = .{ .condition = r(2), .then = k(1), .otherwise = k(2) } },
};
const fact_base = [_]Instruction{ constant(3, 1), .{ .@"return" = &.{ r(3), r(0) } } };
const fact_step = [_]Instruction{
    constant(3, 1),
    binary(4, .sub, 0, 3),
    .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{r(4)}, .results = &.{ r(5), r(6) }, .span = at(7) } },
    binary(7, .mul, 0, 5),
    .{ .@"return" = &.{ r(7), r(0) } },
};
const fact_blocks = [_][]const Instruction{ &fact_entry, &fact_base, &fact_step };
const functions = [_]ir.Function{.{ .name = "fact", .parameters = 1, .results = 2, .registers = 8, .locals = 1, .blocks = &fact_blocks }};

fn factorialPlan(single: *Single, blocks: []const []const Instruction, fns: []const ir.Function) ir.Plan {
    var plan = single.plan(&.{ .output, .output, .input }, blocks, 3, 0);
    plan.functions = fns;
    return plan;
}

const call_main = [_]Instruction{
    load(0, own(2)),
    .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{r(0)}, .results = &.{ r(1), r(2) }, .span = at(3) } },
    store(own(0), 1),
    store(own(1), 2),
};

test "recursive calls return flattened results" {
    var single: Single = .{};
    const out = try run(factorialPlan(&single, &.{&call_main}, &functions), &.{input(3, 10)});
    defer gpa.free(out);
    try testing.expectEqual(3628800, residue(out[1]));
    try testing.expectEqual(10, residue(out[2]));

    // Depth: main plus 11 calls for fact(10).
    var limited: Single = .{};
    const fault = try expectFault(factorialPlan(&limited, &.{&call_main}, &functions), &.{input(3, 10)}, .{ .limits = .{ .max_depth = 11 } }, error.CapacityExceeded, .depth_limit);
    try testing.expectEqual(@as(?ir.FunctionId, @fromBackingInt(0)), fault.function);
    var enough: Single = .{};
    const fine = try lane.executeWith(gpa, factorialPlan(&enough, &.{&call_main}, &functions), &.{input(3, 10)}, .{ .limits = .{ .max_depth = 12 } }, null);
    var owned = fine;
    owned.deinit();
}

test "a function falling off its end fails" {
    // Validation accepts a body that only returns on one branch.
    const entry = [_]Instruction{ .{ .load_local = .{ .result = r(0), .local = v(0) } }, .{ .branch = .{ .condition = r(0), .then = k(1) } } };
    const ret = [_]Instruction{.{ .@"return" = &.{r(0)} }};
    const blocks = [_][]const Instruction{ &entry, &ret };
    const half = [_]ir.Function{.{ .name = "half", .parameters = 1, .results = 1, .registers = 1, .locals = 1, .blocks = &blocks }};
    const main = [_]Instruction{
        load(0, own(1)),
        .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{r(0)}, .results = &.{r(1)}, .span = at(3) } },
        store(own(0), 1),
    };
    var single: Single = .{};
    var plan = single.plan(&.{ .output, .input }, &.{&main}, 2, 0);
    plan.functions = &half;
    const out = try run(plan, &.{input(2, 4)});
    defer gpa.free(out);
    try testing.expectEqual(4, residue(out[1]));
    const fault = try expectFault(plan, &.{input(2, 0)}, .{}, error.InvalidCircuit, .missing_return);
    try testing.expectEqual(@as(?ir.FunctionId, @fromBackingInt(0)), fault.function);
}

test "asserts always run and === follows the policy" {
    const code = [_]Instruction{
        load(0, own(1)),
        constant(1, 3),
        .{ .check_constraint = .{ .left = r(0), .right = r(1), .span = at(5) } },
        binary(2, .lt, 0, 1),
        .{ .assert = .{ .condition = r(2), .span = at(6) } },
        store(own(0), 0),
    };
    var single: Single = .{};
    var plan = single.plan(&.{ .output, .input }, &.{&code}, 3, 0);
    const failed = try expectFault(plan, &.{input(2, 2)}, .{}, error.InvalidCircuit, .constraint_failed);
    try testing.expectEqual(at(5), failed.span.?);
    plan.policy.constraint_checks = .skip;
    const out = try run(plan, &.{input(2, 2)});
    defer gpa.free(out);
    try testing.expectEqual(2, residue(out[1]));
    const asserted = try expectFault(plan, &.{input(2, 4)}, .{}, error.InvalidCircuit, .assert_failed);
    try testing.expectEqual(at(6), asserted.span.?);
}

test "inputs are explicit, complete and canonical" {
    var single: Single = .{};
    const code = [_]Instruction{ load(0, own(1)), store(own(0), 0) };
    const plan = single.plan(&.{ .output, .input, .intermediate }, &.{&code}, 1, 0);
    _ = try expectFault(plan, &.{}, .{}, error.InvalidCircuit, .input_missing);
    _ = try expectFault(plan, &.{ input(2, 1), input(2, 1) }, .{}, error.InvalidCircuit, .input_duplicate);
    _ = try expectFault(plan, &.{input(3, 1)}, .{}, error.InvalidCircuit, .input_not_main_input);
    _ = try expectFault(plan, &.{input(0, 1)}, .{}, error.InvalidCircuit, .input_not_main_input);
    _ = try expectFault(plan, &.{input(9, 1)}, .{}, error.InvalidCircuit, .input_out_of_range);
    _ = try expectFault(plan, &.{input(2, p)}, .{}, error.InvalidCircuit, .input_noncanonical);
    // The intermediate is never stored.
    const fault = try expectFault(plan, &.{input(2, 1)}, .{ .strict = true }, error.InvalidCircuit, .signal_unassigned);
    try testing.expectEqual(s(3), fault.signal.?);
}

test "reads before assignment and repeated stores read zero and overwrite, or fail under strict" {
    var single: Single = .{};
    const early = [_]Instruction{ load(0, own(1)), store(own(0), 0), constant(1, 4), store(own(1), 1) };
    const early_plan = single.plan(&.{ .output, .intermediate }, &.{&early}, 2, 0);
    _ = try expectFault(early_plan, &.{}, .{ .strict = true }, error.InvalidCircuit, .uninitialized_signal);
    var read = try lane.execute(gpa, early_plan, &.{});
    defer read.deinit();
    try testing.expectEqual(0, residue(read.value[1]));
    try testing.expectEqual(4, residue(read.value[2]));
    var twice: Single = .{};
    const repeated = [_]Instruction{ constant(0, 1), store(own(0), 0), constant(1, 7), store(own(0), 1) };
    const twice_plan = twice.plan(&.{.output}, &.{&repeated}, 2, 0);
    const fault = try expectFault(twice_plan, &.{}, .{ .strict = true }, error.InvalidCircuit, .signal_reassigned);
    try testing.expectEqual(s(1), fault.signal.?);
    var last = try lane.execute(gpa, twice_plan, &.{});
    defer last.deinit();
    try testing.expectEqual(7, residue(last.value[1]));
}

test "invalid plans are rejected before running" {
    var single: Single = .{};
    const code = [_]Instruction{store(own(0), 0)};
    const fault = try expectFault(single.plan(&.{.output}, &.{&code}, 1, 0), &.{}, .{}, error.InvalidCircuit, .invalid_plan);
    try testing.expectEqual(ir.Reason.undefined_register, fault.rejection.?.reason);
}

test "steps and memory are bounded" {
    // while (1) {}
    const entry = [_]Instruction{.{ .loop = .{ .header = k(1), .condition = r(0), .body = k(2) } }};
    const header = [_]Instruction{constant(0, 1)};
    const blocks = [_][]const Instruction{ &entry, &header, &.{} };
    var single: Single = .{};
    const plan = single.plan(&.{.intermediate}, &blocks, 1, 0);
    const fault = try expectFault(plan, &.{}, .{ .limits = .{ .max_steps = 1000 } }, error.CapacityExceeded, .step_limit);
    try testing.expectEqual(@as(?api.InstanceId, @fromBackingInt(0)), fault.instance);
    _ = try expectFault(plan, &.{}, .{ .limits = .{ .max_memory = 64 } }, error.CapacityExceeded, .memory_limit);

    var deep: Single = .{};
    _ = try expectFault(factorialPlan(&deep, &.{&call_main}, &functions), &.{input(3, 200)}, .{ .limits = .{ .max_memory = 4096 } }, error.CapacityExceeded, .memory_limit);
}

test "log writes the reference format" {
    const code = [_]Instruction{
        load(0, own(1)),
        .{ .log = &.{ .{ .text = "x is" }, .{ .value = r(0) }, .{ .text = "!" } } },
        .{ .unary = .{ .result = r(1), .opcode = .neg, .operand = r(0) } },
        .{ .log = &.{.{ .value = r(1) }} },
        store(own(0), 0),
    };
    var single: Single = .{};
    const plan = single.plan(&.{ .output, .input }, &.{&code}, 2, 0);
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var owned = try lane.executeWith(gpa, plan, &.{input(2, 3)}, .{ .log = &writer }, null);
    owned.deinit();
    try testing.expectEqualStrings("x is 3 !\n21888242871839275222246405745257275088548364400416034343698204186575808495614\n", writer.buffered());
}

test "log text decodes escapes and spaces items as the reference's JS does" {
    const code = [_]Instruction{
        load(0, own(1)),
        .{ .log = &.{ .{ .text = "" }, .{ .value = r(0) }, .{ .text = "" } } },
        .{ .log = &.{ .{ .text = "a" }, .{ .text = "" }, .{ .text = "b" } } },
        .{ .log = &.{ .{ .text = "\\n" }, .{ .value = r(0) } } },
        .{ .log = &.{ .{ .text = "\\t\\41\\\\\\u{e9}" }, .{ .text = "cut\\00here" }, .{ .value = r(0) } } },
        .{ .log = &.{ .{ .text = "\\00" }, .{ .value = r(0) } } },
        .{ .log = &.{.{ .text = "é" }} },
        store(own(0), 0),
    };
    var single: Single = .{};
    const plan = single.plan(&.{ .output, .input }, &.{&code}, 1, 0);
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var owned = try lane.executeWith(gpa, plan, &.{input(2, 3)}, .{ .log = &writer }, null);
    owned.deinit();
    try testing.expectEqualStrings("3\na b\n\n3\n\tA\\\xc3\x83\xc2\xa9 cut 3\n3\n\xc3\x83\xc2\xa9\n", writer.buffered());
}

test "wire extraction follows the surviving-wire map" {
    const values = [_]api.FieldElement{ number(1), number(10), number(20), number(30), number(40) };
    // Signals 2 and 4 eliminated by O1; wires 0..2 are signals 0, 1, 3.
    var owned = try lane.wires(gpa, &values, &.{ s(0), s(1), s(3) });
    defer owned.deinit();
    try testing.expectEqual(3, owned.value.len);
    try testing.expectEqual(30, residue(owned.value[2]));
    try testing.expectError(error.InvalidCircuit, lane.wires(gpa, &values, &.{ s(1), s(0) }));
    try testing.expectError(error.InvalidCircuit, lane.wires(gpa, &values, &.{ s(0), s(5) }));
}
