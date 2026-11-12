const std = @import("std");
const api = @import("api");
pub const instruction = @import("instruction.zig");
pub const check = @import("check.zig");
pub const core = @import("core.zig");
pub const print = @import("print.zig");

pub const Register = instruction.Register;
pub const Local = instruction.Local;
pub const BodyId = instruction.BodyId;
pub const BlockId = instruction.BlockId;
pub const Slot = instruction.Slot;
pub const Opcode = instruction.Opcode;
pub const SignalKind = instruction.SignalKind;
pub const SignalRef = instruction.SignalRef;
pub const Origin = instruction.Origin;
pub const Trigger = instruction.Trigger;
pub const LogArgument = instruction.LogArgument;
pub const Instruction = instruction.Instruction;
pub const Body = instruction.Body;
pub const Instance = instruction.Instance;
pub const Policy = instruction.Policy;
pub const Plan = instruction.Plan;
pub const Reason = check.Reason;
pub const Rejection = check.Rejection;
pub const write = print.write;
pub const writeCore = print.writeCore;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Validates the straight-line core plan without allocating.
pub fn validate(plan: api.WitnessPlan) api.Failure!void {
    return core.validate(plan);
}

/// Validates a full plan; `rejection` receives the first structural failure.
pub fn validatePlan(allocator: std.mem.Allocator, plan: Plan, rejection: ?*Rejection) api.Failure!void {
    return check.check(allocator, plan, rejection);
}

/// Deep-copies every borrowed slice, names and log text included, into one owned arena.
pub fn clone(allocator: std.mem.Allocator, plan: Plan) api.Failure!api.Owned(Plan) {
    var owned = try api.Owned(Plan).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const bodies = try arena.alloc(Body, plan.bodies.len);
    for (bodies, plan.bodies) |*copy, body| {
        const blocks = try arena.alloc([]const Instruction, body.blocks.len);
        for (blocks, body.blocks) |*block_copy, block| {
            const instructions = try arena.dupe(Instruction, block);
            for (instructions) |*item| switch (item.*) {
                .log => |arguments| {
                    const copied = try arena.dupe(LogArgument, arguments);
                    for (copied) |*argument| switch (argument.*) {
                        .text => |bytes| argument.* = .{ .text = try arena.dupe(u8, bytes) },
                        .value => {},
                    };
                    item.* = .{ .log = copied };
                },
                else => {},
            };
            block_copy.* = instructions;
        }
        copy.* = body;
        copy.name = try arena.dupe(u8, body.name);
        copy.signals = try arena.dupe(SignalKind, body.signals);
        copy.components = try arena.dupe(BodyId, body.components);
        copy.blocks = blocks;
    }
    const instances = try arena.alloc(Instance, plan.instances.len);
    for (instances, plan.instances) |*copy, instance| copy.* = .{
        .body = instance.body,
        .signals = try arena.dupe(api.SignalId, instance.signals),
        .components = try arena.dupe(api.InstanceId, instance.components),
    };
    owned.value = plan;
    owned.value.bodies = bodies;
    owned.value.instances = instances;
    owned.value.input_signals = try arena.dupe(api.SignalId, plan.input_signals);
    return owned;
}

/// Extraction map from the final numbering: entry `w` is the original signal whose computed value
/// is final wire `w`. Requires one entry per original signal, constant one on wire zero, and
/// surviving wires that are dense and distinct. Eliminated signals are computed but not extracted.
pub fn wireSignals(allocator: std.mem.Allocator, signal_count: u32, signal_to_wire: []const ?api.WireId) api.Failure!api.Owned([]const api.SignalId) {
    if (signal_to_wire.len != signal_count or signal_count == 0) return error.InvalidCircuit;
    const first = signal_to_wire[0] orelse return error.InvalidCircuit;
    if (first.index() != 0) return error.InvalidCircuit;
    var wires: usize = 0;
    for (signal_to_wire) |wire| wires += @intFromBool(wire != null);
    var owned = try api.Owned([]const api.SignalId).init(allocator);
    errdefer owned.deinit();
    const map = try owned.arena.allocator().alloc(api.SignalId, wires);
    // Signal IDs are below `signal_count`, so the largest ID cannot name a real signal.
    const unset: api.SignalId = @fromBackingInt(std.math.maxInt(u32));
    @memset(map, unset);
    for (signal_to_wire, 0..) |maybe, index| {
        const wire = maybe orelse continue;
        if (wire.index() >= wires or map[wire.index()] != unset) return error.InvalidCircuit;
        map[wire.index()] = try api.SignalId.fromIndex(index);
    }
    owned.value = map;
    return owned;
}

test {
    _ = instruction;
    _ = check;
    _ = core;
    _ = print;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
