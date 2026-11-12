const std = @import("std");
const api = @import("api");
const ir = api.witness;
pub const check = @import("check.zig");
pub const print = @import("print.zig");

pub const Register = ir.Register;
pub const Local = ir.Local;
pub const BodyId = ir.BodyId;
pub const BlockId = ir.BlockId;
pub const Slot = ir.Slot;
pub const FunctionId = ir.FunctionId;
pub const Function = ir.Function;
pub const Opcode = ir.Opcode;
pub const SignalKind = ir.SignalKind;
pub const SignalRef = ir.SignalRef;
pub const Origin = ir.Origin;
pub const Trigger = ir.Trigger;
pub const LogArgument = ir.LogArgument;
pub const Instruction = ir.Instruction;
pub const Body = ir.Body;
pub const Instance = ir.Instance;
pub const Policy = ir.Policy;
pub const Plan = ir.Plan;
pub const Reason = ir.Reason;
pub const Rejection = ir.Rejection;
pub const write = print.write;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Validates a plan; `rejection` receives the first structural failure.
pub fn validate(allocator: std.mem.Allocator, plan: Plan, rejection: ?*Rejection) api.Failure!void {
    return check.check(allocator, plan, rejection);
}

/// Deep-copies every borrowed slice, names and log text included, into one owned arena.
pub fn clone(allocator: std.mem.Allocator, plan: Plan) api.Failure!api.Owned(Plan) {
    var owned = try api.Owned(Plan).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const bodies = try arena.alloc(Body, plan.bodies.len);
    for (bodies, plan.bodies) |*copy, body| {
        copy.* = body;
        copy.name = try arena.dupe(u8, body.name);
        copy.signals = try arena.dupe(SignalKind, body.signals);
        copy.components = try arena.dupe(BodyId, body.components);
        copy.blocks = try copyBlocks(arena, body.blocks);
    }
    const functions = try arena.alloc(Function, plan.functions.len);
    for (functions, plan.functions) |*copy, function| {
        copy.* = function;
        copy.name = try arena.dupe(u8, function.name);
        copy.blocks = try copyBlocks(arena, function.blocks);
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
    owned.value.functions = functions;
    return owned;
}

fn copyBlocks(arena: std.mem.Allocator, blocks: []const []const Instruction) error{OutOfMemory}![]const []const Instruction {
    const copies = try arena.alloc([]const Instruction, blocks.len);
    for (copies, blocks) |*block_copy, block| {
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
            .call => |*op| {
                op.arguments = try arena.dupe(ir.Register, op.arguments);
                op.results = try arena.dupe(ir.Register, op.results);
            },
            .@"return" => |values| item.* = .{ .@"return" = try arena.dupe(ir.Register, values) },
            else => {},
        };
        block_copy.* = instructions;
    }
    return copies;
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
    _ = check;
    _ = print;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
