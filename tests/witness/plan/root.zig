const std = @import("std");
const api = @import("api");
const lane = @import("lane");

// Plans are hand-built from Circom v2.2.3 witness-generator semantics (compiler/src/intermediate_representation):
// original signal order is outputs, inputs, intermediates per component, main first. Nothing here executes a plan.
const testing = std.testing;
const gpa = testing.allocator;
const Plan = lane.Plan;
const Body = lane.Body;
const Instance = lane.Instance;
const Instruction = lane.Instruction;
const SignalKind = lane.SignalKind;

fn r(index: u32) lane.Register {
    return @fromBackingInt(index);
}

fn v(index: u32) lane.Local {
    return @fromBackingInt(index);
}

fn k(index: u32) lane.BlockId {
    return @fromBackingInt(index);
}

fn b(index: u32) lane.BodyId {
    return @fromBackingInt(index);
}

fn c(index: u32) lane.Slot {
    return @fromBackingInt(index);
}

fn s(index: u32) api.SignalId {
    return @fromBackingInt(index);
}

fn inst(index: u32) api.InstanceId {
    return @fromBackingInt(index);
}

fn t(index: u32) api.TemplateId {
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

fn own(offset: u32) lane.SignalRef {
    return .{ .offset = offset };
}

fn sub(slot: u32, offset: u32) lane.SignalRef {
    return .{ .owner = .{ .component = c(slot) }, .offset = offset };
}

fn render(plan: Plan, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try lane.write(&writer, plan);
    return writer.buffered();
}

fn expectRejected(plan: Plan, reason: lane.Reason) !lane.Rejection {
    var rejection: lane.Rejection = undefined;
    try testing.expectError(error.InvalidCircuit, lane.validate(gpa, plan, &rejection));
    try testing.expectEqual(reason, rejection.reason);
    return rejection;
}

/// One main instance of one body; signal IDs are 1..n in layout order.
const Single = struct {
    ids: [8]api.SignalId = undefined,
    inputs: [8]api.SignalId = undefined,
    bodies: [1]Body = undefined,
    instances: [1]Instance = undefined,

    fn plan(self: *Single, kinds: []const SignalKind, blocks: []const []const Instruction, registers: u32, locals: u32) Plan {
        var count: usize = 0;
        for (kinds, 0..) |kind, index| {
            self.ids[index] = s(@intCast(index + 1));
            if (kind == .input) {
                self.inputs[count] = self.ids[index];
                count += 1;
            }
        }
        self.bodies = .{.{ .name = "T", .template = t(0), .signals = kinds, .components = &.{}, .registers = registers, .locals = locals, .blocks = blocks }};
        self.instances = .{.{ .body = b(0), .signals = self.ids[0..kinds.len], .components = &.{} }};
        return .{ .bodies = &self.bodies, .instances = &self.instances, .main = inst(0), .signal_count = @intCast(kinds.len + 1), .input_signals = self.inputs[0..count] };
    }
};

// template Multiplier() { signal input a; signal input b; signal output c; c <== a * b; }
const multiplier_kinds = [_]SignalKind{ .output, .input, .input };
const multiplier_code = [_]Instruction{
    .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(10) } },
    .{ .load_signal = .{ .result = r(1), .signal = own(2), .span = at(14) } },
    .{ .binary = .{ .result = r(2), .opcode = .mul, .left = r(0), .right = r(1), .span = at(12) } },
    .{ .store_signal = .{ .signal = own(0), .value = r(2), .origin = .constrained, .span = at(5) } },
};
const multiplier_blocks = [_][]const Instruction{&multiplier_code};

// template Main() { signal input x; signal input y; signal output z;
//   component m = Multiplier(); m.a <== x; m.b <== y; z <== m.c; }
const main_kinds = [_]SignalKind{ .output, .input, .input };
const main_code = [_]Instruction{
    .{ .create_component = .{ .slot = c(0), .span = at(40) } },
    .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(50) } },
    .{ .store_signal = .{ .signal = sub(0, 1), .value = r(0), .origin = .constrained, .trigger = .unknown, .span = at(45) } },
    .{ .load_signal = .{ .result = r(1), .signal = own(2), .span = at(60) } },
    .{ .store_signal = .{ .signal = sub(0, 2), .value = r(1), .origin = .constrained, .trigger = .last, .span = at(55) } },
    .{ .load_signal = .{ .result = r(2), .signal = sub(0, 0), .span = at(70) } },
    .{ .store_signal = .{ .signal = own(0), .value = r(2), .origin = .constrained, .span = at(65) } },
};
const main_blocks = [_][]const Instruction{&main_code};
const nested_bodies = [_]Body{
    .{ .name = "Main", .template = t(1), .signals = &main_kinds, .components = &.{b(1)}, .registers = 3, .locals = 0, .blocks = &main_blocks },
    .{ .name = "Multiplier", .template = t(0), .signals = &multiplier_kinds, .components = &.{}, .registers = 3, .locals = 0, .blocks = &multiplier_blocks },
};
const nested_instances = [_]Instance{
    .{ .body = b(0), .signals = &.{ s(1), s(2), s(3) }, .components = &.{inst(1)} },
    .{ .body = b(1), .signals = &.{ s(4), s(5), s(6) }, .components = &.{} },
};
const nested: Plan = .{ .bodies = &nested_bodies, .instances = &nested_instances, .main = inst(0), .signal_count = 7, .input_signals = &.{ s(2), s(3) } };

const nested_text =
    \\plan signals=7 main=i0 inputs=[s2 s3] constraint_checks=enforce
    \\body b0 "Main" template=t1 registers=3 locals=0
    \\  signals [output input input]
    \\  slots [b1]
    \\  k0:
    \\    create c0 @0:40..41
    \\    r0 = load self[1] @0:50..51
    \\    store.constrained c0[1] = r0 trigger=unknown @0:45..46
    \\    r1 = load self[2] @0:60..61
    \\    store.constrained c0[2] = r1 trigger=last @0:55..56
    \\    r2 = load c0[0] @0:70..71
    \\    store.constrained self[0] = r2 @0:65..66
    \\body b1 "Multiplier" template=t0 registers=3 locals=0
    \\  signals [output input input]
    \\  slots []
    \\  k0:
    \\    r0 = load self[1] @0:10..11
    \\    r1 = load self[2] @0:14..15
    \\    r2 = mul r0, r1 @0:12..13
    \\    store.constrained self[0] = r2 @0:5..6
    \\instance i0 body=b0 signals=[s1 s2 s3] components=[i1]
    \\instance i1 body=b1 signals=[s4 s5 s6] components=[]
    \\
;

test "lane support is enabled" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
}

test "opcodes keep field and Circom integer operations distinct" {
    try testing.expectEqual(api.Operator.field_div, lane.Opcode.div.operator());
    try testing.expectEqual(api.Operator.integer_div, lane.Opcode.int_div.operator());
    try testing.expectEqual(api.Operator.remainder, lane.Opcode.mod.operator());
    try testing.expectEqual(lane.Opcode.Domain.field, lane.Opcode.div.domain());
    try testing.expectEqual(lane.Opcode.Domain.integer, lane.Opcode.int_div.domain());
    try testing.expectEqual(lane.Opcode.Domain.integer, lane.Opcode.shr.domain());
    try testing.expectEqual(lane.Opcode.Domain.integer, lane.Opcode.complement.domain());
    try testing.expectEqual(lane.Opcode.Domain.comparison, lane.Opcode.lt.domain());
    try testing.expectEqual(lane.Opcode.Domain.logical, lane.Opcode.bool_not.domain());
    for ([_]lane.Opcode{ .div, .int_div, .mod, .shl, .shr }) |opcode| try testing.expect(opcode.canFail());
    for ([_]lane.Opcode{ .add, .sub, .mul, .pow, .neg, .bit_and, .lt, .eq, .bool_or }) |opcode| try testing.expect(!opcode.canFail());
    try testing.expectEqual(lane.Opcode.lt, lane.Opcode.fromOperator(.less));
}

test "multiplier plan validates" {
    var single: Single = .{};
    const plan = single.plan(&multiplier_kinds, &multiplier_blocks, 3, 0);
    try lane.validate(gpa, plan, null);
    try testing.expectEqualSlices(api.SignalId, &.{ s(2), s(3) }, plan.input_signals);
}

test "alias chain keeps every original signal assignment" {
    // signal input a; signal x; signal y; signal output o; x <== a; y <== x; o <== y;
    const kinds = [_]SignalKind{ .output, .input, .intermediate, .intermediate };
    const code = [_]Instruction{
        .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } },
        .{ .store_signal = .{ .signal = own(2), .value = r(0), .origin = .constrained, .span = at(2) } },
        .{ .load_signal = .{ .result = r(0), .signal = own(2), .span = at(3) } },
        .{ .store_signal = .{ .signal = own(3), .value = r(0), .origin = .constrained, .span = at(4) } },
        .{ .load_signal = .{ .result = r(0), .signal = own(3), .span = at(5) } },
        .{ .store_signal = .{ .signal = own(0), .value = r(0), .origin = .constrained, .span = at(6) } },
    };
    var single: Single = .{};
    const plan = single.plan(&kinds, &.{&code}, 1, 0);
    try lane.validate(gpa, plan, null);
    // O1 may merge x and y into a or o; extraction still reads computed originals through the final mapping.
    var map = try lane.wireSignals(gpa, plan.signal_count, &.{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2), null, null });
    defer map.deinit();
    try testing.expectEqualSlices(api.SignalId, &.{ s(0), s(1), s(2) }, map.value);
}

test "nested component plan validates and prints its input-triggered shape" {
    try lane.validate(gpa, nested, null);
    var buffer: [2048]u8 = undefined;
    try testing.expectEqualStrings(nested_text, try render(nested, &buffer));
    try testing.expectEqual(@as(u32, 2), nested_bodies[1].inputCount());
}

test "witness-only assignment, constraint checks and asserts stay separate" {
    // signal input a; signal inv; signal output o;
    // inv <-- a != 0 ? 1 / a : 0; o <== a * inv; a * inv === 1; assert(a != 0);
    const kinds = [_]SignalKind{ .output, .input, .intermediate };
    const entry = [_]Instruction{
        .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } },
        .{ .constant = .{ .result = r(1), .value = number(0) } },
        .{ .binary = .{ .result = r(2), .opcode = .ne, .left = r(0), .right = r(1), .span = at(2) } },
        .{ .branch = .{ .condition = r(2), .then = k(1), .otherwise = k(2) } },
        .{ .load_signal = .{ .result = r(3), .signal = own(2), .span = at(3) } },
        .{ .binary = .{ .result = r(4), .opcode = .mul, .left = r(0), .right = r(3), .span = at(4) } },
        .{ .store_signal = .{ .signal = own(0), .value = r(4), .origin = .constrained, .span = at(5) } },
        .{ .constant = .{ .result = r(5), .value = number(1) } },
        .{ .check_constraint = .{ .left = r(4), .right = r(5), .span = at(6) } },
        .{ .assert = .{ .condition = r(2), .span = at(7) } },
        .{ .log = &.{ .{ .text = "inv\n" }, .{ .value = r(3) } } },
    };
    const yes = [_]Instruction{
        .{ .constant = .{ .result = r(3), .value = number(1) } },
        .{ .binary = .{ .result = r(3), .opcode = .div, .left = r(3), .right = r(0), .span = at(8) } },
        .{ .store_signal = .{ .signal = own(2), .value = r(3), .origin = .witness, .span = at(9) } },
    };
    const no = [_]Instruction{
        .{ .store_signal = .{ .signal = own(2), .value = r(1), .origin = .witness, .span = at(10) } },
    };
    var single: Single = .{};
    var plan = single.plan(&kinds, &.{ &entry, &yes, &no }, 6, 0);
    try lane.validate(gpa, plan, null);
    plan.policy.constraint_checks = .skip;
    try lane.validate(gpa, plan, null);
    var buffer: [2048]u8 = undefined;
    const printed = try render(plan, &buffer);
    try testing.expect(std.mem.indexOf(u8, printed, "constraint_checks=skip") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "    store.witness self[2] = r3 @0:9..10\n") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "    check_constraint r4, r5 @0:6..7\n") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "    log \"inv\\x0a\", r3\n") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "    branch r2 then=k1 else=k2\n") != null);

    // `<==` under a condition that depends on a signal is not a valid witness plan.
    const constrained = [_]Instruction{
        .{ .store_signal = .{ .signal = own(2), .value = r(1), .origin = .constrained, .span = at(10) } },
    };
    const rejection = try expectRejected(single.plan(&kinds, &.{ &entry, &yes, &constrained }, 6, 0), .constrained_under_unknown_control);
    try testing.expectEqual(k(2), rejection.block.?);
    try testing.expectEqual(@as(u32, 0), rejection.instruction.?);
}

test "known loops index signal arrays and loop-carried unknownness is found" {
    // signal input in[3]; signal output out[3]; for (var i = 0; i < 3; i++) out[i] <-- in[i];
    const kinds = [_]SignalKind{ .output, .output, .output, .input, .input, .input };
    const entry = [_]Instruction{
        .{ .constant = .{ .result = r(0), .value = number(0) } },
        .{ .store_local = .{ .local = v(0), .value = r(0) } },
        .{ .loop = .{ .header = k(1), .condition = r(2), .body = k(2) } },
    };
    const header = [_]Instruction{
        .{ .load_local = .{ .result = r(1), .local = v(0) } },
        .{ .constant = .{ .result = r(2), .value = number(3) } },
        .{ .binary = .{ .result = r(2), .opcode = .lt, .left = r(1), .right = r(2), .span = at(1) } },
    };
    const body = [_]Instruction{
        .{ .load_signal = .{ .result = r(3), .signal = .{ .offset = 3, .index = r(1), .extent = 3 }, .span = at(2) } },
        .{ .store_signal = .{ .signal = .{ .offset = 0, .index = r(1), .extent = 3 }, .value = r(3), .origin = .witness, .span = at(3) } },
        .{ .constant = .{ .result = r(4), .value = number(1) } },
        .{ .binary = .{ .result = r(4), .opcode = .add, .left = r(1), .right = r(4), .span = at(4) } },
        .{ .store_local = .{ .local = v(0), .value = r(4) } },
    };
    var single: Single = .{};
    try lane.validate(gpa, single.plan(&kinds, &.{ &entry, &header, &body }, 5, 1), null);
    var buffer: [2048]u8 = undefined;
    const printed = try render(single.plan(&kinds, &.{ &entry, &header, &body }, 5, 1), &buffer);
    try testing.expect(std.mem.indexOf(u8, printed, "    loop header=k1 while r2 body=k2\n") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "    r3 = load self[3+r1<3] @0:2..3\n") != null);

    // `i = in[0]` makes `i` unknown on the second iteration only; the fixed point still rejects the index.
    var tainted = body;
    tainted[4] = .{ .store_local = .{ .local = v(0), .value = r(3) } };
    const rejection = try expectRejected(single.plan(&kinds, &.{ &entry, &header, &tainted }, 5, 1), .unknown_index);
    try testing.expectEqual(k(2), rejection.block.?);
    try testing.expectEqual(@as(u32, 0), rejection.instruction.?);

    // Registers written inside a loop do not survive it.
    const after = entry ++ [_]Instruction{.{ .assert = .{ .condition = r(3), .span = at(5) } }};
    _ = try expectRejected(single.plan(&kinds, &.{ &after, &header, &body }, 5, 1), .undefined_register);
}

test "definite assignment joins branch arms" {
    const kinds = [_]SignalKind{.output};
    const entry = [_]Instruction{
        .{ .constant = .{ .result = r(0), .value = number(1) } },
        .{ .branch = .{ .condition = r(0), .then = k(1), .otherwise = k(2) } },
        .{ .load_local = .{ .result = r(1), .local = v(0) } },
        .{ .store_signal = .{ .signal = own(0), .value = r(1), .origin = .constrained, .span = at(1) } },
    };
    const assign = [_]Instruction{.{ .store_local = .{ .local = v(0), .value = r(0) } }};
    var single: Single = .{};
    try lane.validate(gpa, single.plan(&kinds, &.{ &entry, &assign, &assign }, 2, 1), null);
    _ = try expectRejected(single.plan(&kinds, &.{ &entry, &assign, &.{} }, 2, 1), .undefined_local);
    var one_armed = entry;
    one_armed[1] = .{ .branch = .{ .condition = r(0), .then = k(1) } };
    _ = try expectRejected(single.plan(&kinds, &.{ &one_armed, &assign }, 2, 1), .undefined_local);
}

test "components cannot be created under unknown control" {
    const kinds = [_]SignalKind{ .output, .input, .input };
    const entry = [_]Instruction{
        .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } },
        .{ .branch = .{ .condition = r(0), .then = k(1) } },
    };
    const create = [_]Instruction{.{ .create_component = .{ .slot = c(0), .span = at(2) } }};
    const bodies = [_]Body{
        .{ .name = "Main", .template = t(1), .signals = &kinds, .components = &.{b(1)}, .registers = 1, .locals = 0, .blocks = &.{ &entry, &create } },
        nested_bodies[1],
    };
    const plan: Plan = .{ .bodies = &bodies, .instances = &nested_instances, .main = inst(0), .signal_count = 7, .input_signals = &.{ s(2), s(3) } };
    _ = try expectRejected(plan, .component_under_unknown_control);
}

test "signal access shapes are rejected" {
    const kinds = [_]SignalKind{ .output, .input, .intermediate, .intermediate };
    const Case = struct { Instruction, lane.Reason };
    const cases = [_]Case{
        .{ .{ .store_signal = .{ .signal = own(1), .value = r(0), .origin = .witness, .span = at(0) } }, .store_own_input },
        .{ .{ .store_signal = .{ .signal = own(0), .value = r(0), .origin = .witness, .trigger = .last, .span = at(0) } }, .trigger_mismatch },
        .{ .{ .store_signal = .{ .signal = own(4), .value = r(0), .origin = .witness, .span = at(0) } }, .signal_offset },
        .{ .{ .store_signal = .{ .signal = .{ .offset = 0, .extent = 2 }, .value = r(0), .origin = .witness, .span = at(0) } }, .signal_offset },
        .{ .{ .store_signal = .{ .signal = .{ .offset = 0, .index = r(0), .extent = 0 }, .value = r(0), .origin = .witness, .span = at(0) } }, .signal_offset },
        .{ .{ .store_signal = .{ .signal = .{ .offset = 3, .index = r(0), .extent = 2 }, .value = r(0), .origin = .witness, .span = at(0) } }, .signal_offset },
        .{ .{ .store_signal = .{ .signal = .{ .offset = 1, .index = r(0), .extent = 2 }, .value = r(0), .origin = .witness, .span = at(0) } }, .signal_kind_mixed },
        .{ .{ .store_signal = .{ .signal = sub(0, 1), .value = r(0), .origin = .witness, .trigger = .last, .span = at(0) } }, .slot_out_of_range },
        .{ .{ .load_signal = .{ .result = r(1), .signal = own(0), .span = .{ .source = @fromBackingInt(0), .start = 2, .end = 1 } } }, .invalid_span },
        .{ .{ .store_signal = .{ .signal = own(0), .value = r(1), .origin = .witness, .span = at(0) } }, .undefined_register },
        .{ .{ .store_signal = .{ .signal = own(0), .value = r(9), .origin = .witness, .span = at(0) } }, .register_out_of_range },
        .{ .{ .load_local = .{ .result = r(1), .local = v(3) } }, .local_out_of_range },
        .{ .{ .load_local = .{ .result = r(1), .local = v(0) } }, .undefined_local },
        .{ .{ .unary = .{ .result = r(1), .opcode = .add, .operand = r(0) } }, .opcode_arity },
        .{ .{ .binary = .{ .result = r(1), .opcode = .neg, .left = r(0), .right = r(0), .span = at(0) } }, .opcode_arity },
        .{ .{ .constant = .{ .result = r(1), .value = .{ .little_endian = @splat(0xff) } } }, .noncanonical_constant },
        .{ .{ .create_component = .{ .slot = c(0), .span = at(0) } }, .slot_out_of_range },
        .{ .{ .branch = .{ .condition = r(0), .then = k(0) } }, .block_order },
        .{ .{ .branch = .{ .condition = r(0), .then = k(5) } }, .block_out_of_range },
    };
    for (cases) |case| {
        const code = [_]Instruction{ .{ .constant = .{ .result = r(0), .value = number(1) } }, case[0] };
        var single: Single = .{};
        const rejection = try expectRejected(single.plan(&kinds, &.{&code}, 2, 1), case[1]);
        try testing.expectEqual(b(0), rejection.body.?);
        try testing.expectEqual(k(0), rejection.block.?);
        try testing.expectEqual(@as(u32, 1), rejection.instruction.?);
    }
}

test "subcomponent access shapes are rejected" {
    const Case = struct { Instruction, lane.Reason };
    const cases = [_]Case{
        .{ .{ .store_signal = .{ .signal = sub(0, 1), .value = r(0), .origin = .constrained, .span = at(0) } }, .trigger_mismatch },
        .{ .{ .store_signal = .{ .signal = sub(0, 0), .value = r(0), .origin = .constrained, .trigger = .unknown, .span = at(0) } }, .store_component_target },
        .{ .{ .store_signal = .{ .signal = sub(1, 1), .value = r(0), .origin = .constrained, .trigger = .unknown, .span = at(0) } }, .slot_out_of_range },
        .{ .{ .load_signal = .{ .result = r(1), .signal = sub(0, 3), .span = at(0) } }, .load_component_intermediate },
    };
    const child_kinds = [_]SignalKind{ .output, .input, .input, .intermediate };
    const child_code = [_]Instruction{};
    for (cases) |case| {
        const code = [_]Instruction{ .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } }, case[0] };
        const bodies = [_]Body{
            .{ .name = "Main", .template = t(1), .signals = &main_kinds, .components = &.{b(1)}, .registers = 2, .locals = 0, .blocks = &.{&code} },
            .{ .name = "Child", .template = t(0), .signals = &child_kinds, .components = &.{}, .registers = 0, .locals = 0, .blocks = &.{&child_code} },
        };
        const instances = [_]Instance{
            nested_instances[0],
            .{ .body = b(1), .signals = &.{ s(4), s(5), s(6), s(7) }, .components = &.{} },
        };
        const plan: Plan = .{ .bodies = &bodies, .instances = &instances, .main = inst(0), .signal_count = 8, .input_signals = &.{ s(2), s(3) } };
        const rejection = try expectRejected(plan, case[1]);
        try testing.expectEqual(@as(u32, 1), rejection.instruction.?);
    }
}

test "block trees are rejected when shared, unreferenced or missing" {
    const kinds = [_]SignalKind{.output};
    const entry = [_]Instruction{
        .{ .constant = .{ .result = r(0), .value = number(1) } },
        .{ .branch = .{ .condition = r(0), .then = k(1), .otherwise = k(1) } },
    };
    var single: Single = .{};
    _ = try expectRejected(single.plan(&kinds, &.{ &entry, &.{} }, 1, 0), .block_shared);
    const looped = [_]Instruction{
        .{ .constant = .{ .result = r(0), .value = number(1) } },
        .{ .loop = .{ .header = k(1), .condition = r(0), .body = k(1) } },
    };
    _ = try expectRejected(single.plan(&kinds, &.{ &looped, &.{} }, 1, 0), .block_shared);
    const rejection = try expectRejected(single.plan(&kinds, &.{ &.{}, &.{} }, 1, 0), .block_unreferenced);
    try testing.expectEqual(k(1), rejection.block.?);
    _ = try expectRejected(single.plan(&kinds, &.{}, 1, 0), .missing_entry_block);
}

test "loop condition must be written by its header" {
    const kinds = [_]SignalKind{.output};
    const entry = [_]Instruction{.{ .loop = .{ .header = k(1), .condition = r(0), .body = k(2) } }};
    var single: Single = .{};
    const rejection = try expectRejected(single.plan(&kinds, &.{ &entry, &.{}, &.{} }, 1, 0), .undefined_register);
    try testing.expectEqual(k(0), rejection.block.?);
}

fn nestBranches(depth: usize) !void {
    const blocks = try gpa.alloc([]const Instruction, depth + 1);
    defer gpa.free(blocks);
    const code = try gpa.alloc(Instruction, depth + 1);
    defer gpa.free(code);
    code[0] = .{ .constant = .{ .result = r(0), .value = number(1) } };
    for (0..depth) |index| code[index + 1] = .{ .branch = .{ .condition = r(0), .then = k(@intCast(index + 1)) } };
    blocks[0] = code[0..2];
    for (1..depth) |index| blocks[index] = code[index + 1 .. index + 2];
    blocks[depth] = &.{};
    const kinds = [_]SignalKind{.output};
    var single: Single = .{};
    try lane.validate(gpa, single.plan(&kinds, blocks, 1, 0), null);
}

test "deep block nesting is bounded" {
    // `depth` branches nest `depth + 1` blocks.
    try nestBranches(lane.check.max_depth - 1);
    try testing.expectError(error.CapacityExceeded, nestBranches(lane.check.max_depth));
}

/// Tracks the peak of live bytes allocated through it.
const Peak = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *Peak, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Peak = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grow(memory.len, new_len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Peak = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

test "a long run of branches validates in memory linear in its cells" {
    // An unrolled `if (i > x) s += 1;` per iteration, as a known loop of a called function gives: each
    // branch writes a register of its own, so copying the state per branch grew with the square of `count`.
    const count = 4000;
    const code = try gpa.alloc(Instruction, count + 1);
    defer gpa.free(code);
    const arms = try gpa.alloc(Instruction, count);
    defer gpa.free(arms);
    const blocks = try gpa.alloc([]const Instruction, count + 1);
    defer gpa.free(blocks);
    code[0] = .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } };
    for (0..count) |index| {
        code[index + 1] = .{ .branch = .{ .condition = r(0), .then = k(@intCast(index + 1)) } };
        arms[index] = .{ .constant = .{ .result = r(@intCast(index + 1)), .value = number(index) } };
        blocks[index + 1] = arms[index .. index + 1];
    }
    blocks[0] = code;
    const kinds = [_]SignalKind{ .output, .input };
    var single: Single = .{};
    var peak: Peak = .{ .child = gpa };
    try lane.validate(peak.allocator(), single.plan(&kinds, blocks, count + 1, 0), null);
    // About 32 MB with a state copy per branch.
    try testing.expect(peak.peak < 64 * count);
}

const recursive_code = [_]Instruction{};
const cycle_bodies = nested_bodies ++ [_]Body{
    .{ .name = "R", .template = t(2), .signals = &multiplier_kinds, .components = &.{b(2)}, .registers = 0, .locals = 0, .blocks = &.{&recursive_code} },
    .{ .name = "Other", .template = t(3), .signals = &multiplier_kinds, .components = &.{}, .registers = 0, .locals = 0, .blocks = &.{&recursive_code} },
};

test "component trees, layouts and signal ownership are rejected" {
    const Mutation = enum { main_child, unreachable_child, cycle, child_body, layout, owned_twice, unowned, constant_owned, signal_range, inputs, main_range, instance_range, body_range, empty };
    const cases = [_]struct { Mutation, lane.Reason }{
        .{ .main_child, .component_tree },
        .{ .unreachable_child, .component_tree },
        .{ .cycle, .component_tree },
        .{ .child_body, .child_body_mismatch },
        .{ .layout, .layout_mismatch },
        .{ .owned_twice, .signal_owned_twice },
        .{ .unowned, .signal_unowned },
        .{ .constant_owned, .signal_constant_owned },
        .{ .signal_range, .signal_out_of_range },
        .{ .inputs, .input_signals_mismatch },
        .{ .main_range, .main_out_of_range },
        .{ .instance_range, .instance_out_of_range },
        .{ .body_range, .body_out_of_range },
        .{ .empty, .empty_signal_table },
    };
    for (cases) |case| {
        var plan = nested;
        var instances = nested_instances;
        var extra = [_]Instance{ nested_instances[0], nested_instances[1], nested_instances[1] };
        var cycle_instances = [_]Instance{
            nested_instances[0],
            nested_instances[1],
            .{ .body = b(2), .signals = &.{ s(7), s(8), s(9) }, .components = &.{} },
            .{ .body = b(2), .signals = &.{ s(10), s(11), s(12) }, .components = &.{} },
        };
        var replaced = false;
        switch (case[0]) {
            .main_child => instances[0].components = &.{inst(0)},
            .unreachable_child => {
                extra[2].signals = &.{ s(7), s(8), s(9) };
                plan.instances = &extra;
                plan.signal_count = 10;
                replaced = true;
            },
            .cycle => {
                // i2 and i3 are each other's only child, so neither is reachable from main.
                cycle_instances[2].components = &.{inst(3)};
                cycle_instances[3].components = &.{inst(2)};
                plan.bodies = &cycle_bodies;
                plan.instances = &cycle_instances;
                plan.signal_count = 13;
                replaced = true;
            },
            .child_body => {
                // Same layout as the slot's body, but a different body.
                plan.bodies = &cycle_bodies;
                instances[1].body = b(3);
            },
            .layout => instances[1].signals = &.{ s(4), s(5) },
            .owned_twice => instances[1].signals = &.{ s(4), s(5), s(1) },
            .unowned => plan.signal_count = 8,
            .constant_owned => instances[1].signals = &.{ s(4), s(5), s(0) },
            .signal_range => instances[1].signals = &.{ s(4), s(5), s(7) },
            .inputs => plan.input_signals = &.{ s(3), s(2) },
            .main_range => plan.main = inst(2),
            .instance_range => instances[0].components = &.{inst(5)},
            .body_range => instances[1].body = b(4),
            .empty => plan.signal_count = 0,
        }
        if (!replaced) plan.instances = &instances;
        _ = try expectRejected(plan, case[1]);
    }
}

test "straight-line plans validate, print and reject malformed instructions" {
    // c <== a * b with inputs s2/s3 and output s1; constant one is a constant, not a signal address.
    const code = [_]Instruction{
        .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(1) } },
        .{ .load_signal = .{ .result = r(1), .signal = own(2), .span = at(2) } },
        .{ .binary = .{ .result = r(2), .opcode = .mul, .left = r(0), .right = r(1), .span = at(3) } },
        .{ .store_signal = .{ .signal = own(0), .value = r(2), .origin = .constrained, .span = at(4) } },
        .{ .constant = .{ .result = r(3), .value = number(1) } },
        .{ .unary = .{ .result = r(4), .opcode = .bool_not, .operand = r(3) } },
        .{ .constant = .{ .result = r(5), .value = number(7) } },
        .{ .load_signal = .{ .result = r(6), .signal = own(0), .span = at(5) } },
        .{ .assert = .{ .condition = r(6), .span = at(6) } },
    };
    var single: Single = .{};
    const plan = single.plan(&multiplier_kinds, &.{&code}, 7, 0);
    try lane.validate(gpa, plan, null);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        \\plan signals=4 main=i0 inputs=[s2 s3] constraint_checks=enforce
        \\body b0 "T" template=t0 registers=7 locals=0
        \\  signals [output input input]
        \\  slots []
        \\  k0:
        \\    r0 = load self[1] @0:1..2
        \\    r1 = load self[2] @0:2..3
        \\    r2 = mul r0, r1 @0:3..4
        \\    store.constrained self[0] = r2 @0:4..5
        \\    r3 = const 1
        \\    r4 = bool_not r3
        \\    r5 = const 7
        \\    r6 = load self[0] @0:5..6
        \\    assert r6 @0:6..7
        \\instance i0 body=b0 signals=[s1 s2 s3] components=[]
        \\
    , try render(plan, &buffer));

    const Case = struct { usize, Instruction, lane.Reason };
    const cases = [_]Case{
        .{ 0, .{ .load_signal = .{ .result = r(0), .signal = own(3), .span = at(1) } }, .signal_offset },
        .{ 2, .{ .binary = .{ .result = r(2), .opcode = .neg, .left = r(0), .right = r(1), .span = at(3) } }, .opcode_arity },
        .{ 2, .{ .binary = .{ .result = r(2), .opcode = .mul, .left = r(0), .right = r(2), .span = at(3) } }, .undefined_register },
        .{ 5, .{ .unary = .{ .result = r(4), .opcode = .sub, .operand = r(3) } }, .opcode_arity },
        .{ 3, .{ .store_signal = .{ .signal = own(1), .value = r(2), .origin = .constrained, .span = at(4) } }, .store_own_input },
        .{ 3, .{ .store_signal = .{ .signal = own(3), .value = r(2), .origin = .constrained, .span = at(4) } }, .signal_offset },
        .{ 8, .{ .assert = .{ .condition = r(7), .span = at(6) } }, .register_out_of_range },
        .{ 6, .{ .constant = .{ .result = r(5), .value = .{ .little_endian = @splat(0xff) } } }, .noncanonical_constant },
    };
    for (cases) |case| {
        var mutated = code;
        mutated[case[0]] = case[1];
        const rejection = try expectRejected(single.plan(&multiplier_kinds, &.{&mutated}, 7, 0), case[2]);
        try testing.expectEqual(@as(u32, @intCast(case[0])), rejection.instruction.?);
    }
    var bad = plan;
    bad.signal_count = 0;
    _ = try expectRejected(bad, .empty_signal_table);
    for ([_][]const api.SignalId{ &.{ s(2), s(2) }, &.{s(0)}, &.{s(4)} }) |inputs| {
        bad = plan;
        bad.input_signals = inputs;
        _ = try expectRejected(bad, .input_signals_mismatch);
    }
    // Constant one has no layout address, so no instance may own it.
    var instances = single.instances;
    instances[0].signals = &.{ s(0), s(2), s(3) };
    bad = plan;
    bad.instances = &instances;
    _ = try expectRejected(bad, .signal_constant_owned);

    // Whether a signal is read before its store, or stored twice, depends on run-time control flow,
    // so structural validation leaves both to execution.
    const Deferred = struct { usize, Instruction };
    const deferred = [_]Deferred{
        .{ 0, .{ .load_signal = .{ .result = r(0), .signal = own(0), .span = at(1) } } },
        .{ 8, .{ .store_signal = .{ .signal = own(0), .value = r(6), .origin = .witness, .span = at(6) } } },
    };
    for (deferred) |case| {
        var mutated = code;
        mutated[case[0]] = case[1];
        try lane.validate(gpa, single.plan(&multiplier_kinds, &.{&mutated}, 7, 0), null);
    }
}

test "extraction maps final wires to original signals" {
    const none: ?api.WireId = null;
    const w = struct {
        fn wire(index: u32) ?api.WireId {
            return @fromBackingInt(index);
        }
    }.wire;
    var map = try lane.wireSignals(gpa, 6, &.{ w(0), w(1), none, w(3), none, w(2) });
    defer map.deinit();
    try testing.expectEqualSlices(api.SignalId, &.{ s(0), s(1), s(5), s(3) }, map.value);
    const invalid = [_][]const ?api.WireId{
        &.{ w(0), w(1) },
        &.{ none, w(0), w(1) },
        &.{ w(1), w(0), w(2) },
        &.{ w(0), w(1), w(1) },
        &.{ w(0), w(2), none },
    };
    for (invalid) |mapping| {
        const count: u32 = if (mapping.len == 2) 3 else @intCast(mapping.len);
        try testing.expectError(error.InvalidCircuit, lane.wireSignals(gpa, count, mapping));
    }
    try testing.expectError(error.InvalidCircuit, lane.wireSignals(gpa, 0, &.{}));
}

test "clones own every slice" {
    var kinds = multiplier_kinds;
    var code = main_code;
    const text = try gpa.dupe(u8, "message");
    defer gpa.free(text);
    var arguments = [_]lane.LogArgument{ .{ .text = text }, .{ .value = r(0) } };
    var with_log = code ++ [_]Instruction{.{ .log = &arguments }};
    var blocks = [_][]const Instruction{&with_log};
    var name = "Main".*;
    var bodies = nested_bodies;
    bodies[0].name = &name;
    bodies[0].signals = &kinds;
    bodies[0].blocks = &blocks;
    var signals = [_]api.SignalId{ s(1), s(2), s(3) };
    var instances = nested_instances;
    instances[0].signals = &signals;
    var inputs = [_]api.SignalId{ s(2), s(3) };
    var plan = nested;
    plan.bodies = &bodies;
    plan.instances = &instances;
    plan.input_signals = &inputs;

    var copy = try lane.clone(gpa, plan);
    defer copy.deinit();
    var before: [4096]u8 = undefined;
    const expected = try gpa.dupe(u8, try render(plan, &before));
    defer gpa.free(expected);

    kinds[0] = .intermediate;
    code[0] = .{ .assert = .{ .condition = r(0), .span = at(0) } };
    with_log[0] = code[0];
    @memset(text, 'x');
    arguments[1] = .{ .value = r(2) };
    name[0] = 'X';
    bodies[0].registers = 0;
    signals[0] = s(6);
    instances[0].components = &.{};
    inputs[0] = s(1);

    try lane.validate(gpa, copy.value, null);
    var after: [4096]u8 = undefined;
    try testing.expectEqualStrings(expected, try render(copy.value, &after));
    try testing.expect(std.mem.indexOf(u8, expected, "log \"message\", r0\n") != null);
}

fn cloneAndValidate(allocator: std.mem.Allocator, plan: Plan) !void {
    var copy = try lane.clone(allocator, plan);
    defer copy.deinit();
    try lane.validate(allocator, copy.value, null);
}

fn mapWires(allocator: std.mem.Allocator, mapping: []const ?api.WireId) !void {
    var map = try lane.wireSignals(allocator, @intCast(mapping.len), mapping);
    map.deinit();
}

test "allocation failures propagate from clone, validation and extraction" {
    try testing.checkAllAllocationFailures(gpa, cloneAndValidate, .{nested});
    try testing.checkAllAllocationFailures(gpa, mapWires, .{@as([]const ?api.WireId, &.{ @fromBackingInt(0), null, @fromBackingInt(1) })});
    var buffer: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    try testing.expectError(error.OutOfMemory, lane.validate(fixed.allocator(), nested, null));
}

test "printing reports writer failure" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, lane.write(&writer, nested));
}

// function sq(x) { return x * x; } template T() { signal input a; signal output o; o <-- sq(a); }
test "function calls and returns validate, print and clone" {
    const square_code = [_]Instruction{
        .{ .load_local = .{ .result = r(0), .local = v(0) } },
        .{ .binary = .{ .result = r(1), .opcode = .mul, .left = r(0), .right = r(0), .span = at(30) } },
        .{ .@"return" = &.{r(1)} },
    };
    const functions = [_]lane.Function{.{ .name = "sq", .parameters = 1, .results = 1, .registers = 2, .locals = 1, .blocks = &.{&square_code} }};
    const code = [_]Instruction{
        .{ .load_signal = .{ .result = r(0), .signal = own(1), .span = at(60) } },
        .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{r(0)}, .results = &.{r(1)}, .span = at(57) } },
        .{ .store_signal = .{ .signal = own(0), .value = r(1), .origin = .witness, .span = at(52) } },
    };
    var single: Single = .{};
    var plan = single.plan(&.{ .output, .input }, &.{&code}, 2, 0);
    plan.functions = &functions;
    try lane.validate(gpa, plan, null);
    var buffer: [1024]u8 = undefined;
    const text = try render(plan, buffer[0..512]);
    try testing.expect(std.mem.indexOf(u8, text, "[r1] = call f0 [r0] @0:57..58\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "function f0 \"sq\" parameters=1 results=1 registers=2 locals=1\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "return [r1]\n") != null);
    var copy = try lane.clone(gpa, plan);
    defer copy.deinit();
    try testing.expectEqualStrings(text, try render(copy.value, buffer[512..]));

    // A call needs a defined function and matching arity; a return belongs to function code.
    const wrong_arity = [_]Instruction{ code[0], .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{ r(0), r(0) }, .results = &.{r(1)}, .span = at(57) } } };
    plan = single.plan(&.{ .output, .input }, &.{&wrong_arity}, 2, 0);
    plan.functions = &functions;
    _ = try expectRejected(plan, .call_arity);
    plan.functions = &.{};
    _ = try expectRejected(plan, .function_out_of_range);
    const stray = [_]Instruction{ code[0], .{ .@"return" = &.{r(0)} } };
    _ = try expectRejected(single.plan(&.{ .output, .input }, &.{&stray}, 1, 0), .return_outside_function);
    const short = [_]lane.Function{.{ .name = "sq", .parameters = 1, .results = 2, .registers = 2, .locals = 1, .blocks = &.{&square_code} }};
    plan = single.plan(&.{ .output, .input }, &.{&code}, 2, 0);
    plan.functions = &short;
    _ = try expectRejected(plan, .call_arity);
    const two = [_]Instruction{ code[0], .{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{r(0)}, .results = &.{ r(1), r(2) }, .span = at(57) } } };
    plan = single.plan(&.{ .output, .input }, &.{&two}, 3, 0);
    plan.functions = &short;
    const rejection = try expectRejected(plan, .return_arity);
    try testing.expectEqual(@as(?lane.FunctionId, @fromBackingInt(0)), rejection.function);
    const reads_signal = [_]Instruction{ .{ .load_signal = .{ .result = r(0), .signal = own(0), .span = at(1) } }, .{ .@"return" = &.{r(0)} } };
    const impure = [_]lane.Function{.{ .name = "f", .parameters = 0, .results = 1, .registers = 1, .locals = 0, .blocks = &.{&reads_signal} }};
    const call_impure = [_]Instruction{.{ .call = .{ .function = @fromBackingInt(0), .arguments = &.{}, .results = &.{r(0)}, .span = at(57) } }};
    plan = single.plan(&.{ .output, .input }, &.{&call_impure}, 1, 0);
    plan.functions = &impure;
    _ = try expectRejected(plan, .signal_in_function);
}
