//! Lowers a validated plan, its circuit's signal table and final wire map into `ir.Program`.
const std = @import("std");
const api = @import("api");
const witness_plan = @import("witness_plan");
const ir = @import("ir.zig");
const roll = @import("roll.zig");

const plan_ir = api.witness;

pub const Request = struct {
    plan: plan_ir.Plan,
    /// The elaborated circuit's signals: main inputs and their names come from here.
    signals: []const api.Signal,
    /// Final wire to original signal, as `numbering.extraction` returns it.
    wire_signals: []const api.SignalId,
};

/// Why lowering refused a request. Generation fails closed on every one of them.
pub const Reason = enum {
    /// `witness_plan.validate` rejected the plan; `plan` holds its rejection.
    invalid_plan,
    /// The signal table's main inputs are not the plan's `input_signals`.
    inputs_mismatch,
    /// The wire map is empty, does not start at constant one or names a missing signal.
    invalid_wires,
    /// A function has more parameters than locals, which the interpreter faults at every call.
    function_parameters,
};

pub const Rejection = struct {
    reason: Reason,
    plan: ?plan_ir.Rejection = null,
    function: ?u32 = null,
};

const SiteKey = struct { function: u32, block: u32, instruction: u32, source: u32, start: u32, end: u32 };

const Lowering = struct {
    arena: std.mem.Allocator,
    plan: plan_ir.Plan,
    constants: std.ArrayList(u256) = .empty,
    pool: std.AutoHashMapUnmanaged(u256, u32) = .empty,
    sites: std.ArrayList(ir.Site) = .empty,
    site_ids: std.AutoHashMapUnmanaged(SiteKey, u32) = .empty,
    blocks: []const []const plan_ir.Instruction = &.{},
    function: ?u32 = null,

    /// Equal sites share one ID, so bodies with the same code lower to the same statements.
    fn site(self: *Lowering, block: usize, instruction: usize, span: ?api.Span) error{OutOfMemory}!ir.Number {
        return .fixed(try self.siteId(block, instruction, span));
    }

    fn siteId(self: *Lowering, block: usize, instruction: usize, span: ?api.Span) error{OutOfMemory}!u32 {
        const value: ir.Site = .{ .function = self.function, .block = @intCast(block), .instruction = @intCast(instruction), .span = span };
        const none = std.math.maxInt(u32);
        const key: SiteKey = .{
            .function = value.function orelse none,
            .block = value.block,
            .instruction = value.instruction,
            .source = if (span) |s| @intCast(s.source.index()) else none,
            .start = if (span) |s| s.start else none,
            .end = if (span) |s| s.end else none,
        };
        const entry = try self.site_ids.getOrPut(self.arena, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.sites.items.len);
            try self.sites.append(self.arena, value);
        }
        return entry.value_ptr.*;
    }

    fn constant(self: *Lowering, value: api.FieldElement) error{OutOfMemory}!ir.Number {
        const residue = std.mem.readInt(u256, &value.little_endian, .little);
        const entry = try self.pool.getOrPut(self.arena, residue);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.constants.items.len);
            try self.constants.append(self.arena, residue);
        }
        return .fixed(entry.value_ptr.*);
    }

    fn registers(self: *Lowering, list: []const plan_ir.Register) error{OutOfMemory}![]const ir.Number {
        const out = try self.arena.alloc(ir.Number, list.len);
        for (out, list) |*slot, register| slot.* = reg(register);
        return out;
    }

    fn lowerBlock(self: *Lowering, id: usize) error{OutOfMemory}!ir.Block {
        var out: std.ArrayList(ir.Statement) = .empty;
        for (self.blocks[id], 0..) |instruction, position| {
            const statement = try self.lowerStatement(id, position, instruction);
            try out.append(self.arena, statement);
            if (terminates(statement)) break;
        }
        return out.items;
    }

    fn lowerStatement(self: *Lowering, block_id: usize, position: usize, instruction: plan_ir.Instruction) error{OutOfMemory}!ir.Statement {
        return switch (instruction) {
            .constant => |op| .{ .constant = .{ .result = reg(op.result), .constant = try self.constant(op.value) } },
            .load_local => |op| .{ .load_local = .{ .result = reg(op.result), .local = .fixed(@intCast(op.local.index())) } },
            .store_local => |op| .{ .store_local = .{ .local = .fixed(@intCast(op.local.index())), .value = reg(op.value) } },
            .load_signal => |op| .{ .load_signal = .{ .result = reg(op.result), .address = address(op.signal), .site = try self.site(block_id, position, op.span) } },
            .store_signal => |op| .{ .store_signal = .{ .address = address(op.signal), .value = reg(op.value), .trigger = op.trigger, .site = try self.site(block_id, position, op.span) } },
            .unary => |op| .{ .unary = .{ .result = reg(op.result), .opcode = op.opcode, .operand = reg(op.operand) } },
            .binary => |op| .{ .binary = .{ .result = reg(op.result), .opcode = op.opcode, .left = reg(op.left), .right = reg(op.right), .site = try self.site(block_id, position, op.span) } },
            .check_constraint => |op| .{ .check_constraint = .{ .left = reg(op.left), .right = reg(op.right), .site = try self.site(block_id, position, op.span) } },
            .assert => |op| .{ .assert = .{ .condition = reg(op.condition), .site = try self.site(block_id, position, op.span) } },
            .branch => |op| .{ .branch = .{
                .condition = reg(op.condition),
                .then = try self.lowerBlock(op.then.index()),
                .otherwise = if (op.otherwise) |otherwise| try self.lowerBlock(otherwise.index()) else &.{},
            } },
            .loop => |op| .{ .loop = .{ .header = try self.lowerBlock(op.header.index()), .condition = reg(op.condition), .body = try self.lowerBlock(op.body.index()) } },
            .create_component => |op| .{ .create_component = .{ .slot = .fixed(@intCast(op.slot.index())), .site = try self.site(block_id, position, op.span) } },
            .log => |arguments| blk: {
                const out = try self.arena.alloc(ir.LogArgument, arguments.len);
                for (out, arguments) |*slot, argument| slot.* = switch (argument) {
                    .value => |register| .{ .value = reg(register) },
                    .text => |text| .{ .text = try self.arena.dupe(u8, text) },
                };
                break :blk .{ .log = .{ .arguments = out, .site = try self.site(block_id, position, null) } };
            },
            .call => |op| .{ .call = .{
                .function = @intCast(op.function.index()),
                .arguments = try self.registers(op.arguments),
                .results = try self.registers(op.results),
                .site = try self.site(block_id, position, op.span),
            } },
            .@"return" => |values| .{ .@"return" = .{ .values = try self.registers(values), .site = try self.site(block_id, position, null) } },
        };
    }
};

fn reg(register: plan_ir.Register) ir.Number {
    return .fixed(@intCast(register.index()));
}

fn address(ref: plan_ir.SignalRef) ir.Address {
    return .{
        .slot = switch (ref.owner) {
            .self => null,
            .component => |slot| .fixed(@intCast(slot.index())),
        },
        .offset = .fixed(ref.offset),
        .index = if (ref.index) |index| reg(index) else null,
        .extent = .fixed(ref.extent),
    };
}

/// Whether control never continues past `statement`.
pub fn terminates(statement: ir.Statement) bool {
    return switch (statement) {
        .@"return" => true,
        .branch => |op| blockTerminates(op.then) and blockTerminates(op.otherwise),
        // A header that always returns never reaches the condition test.
        .loop => |op| blockTerminates(op.header),
        // A run that returned in its first iteration would have no second one.
        .repeat => false,
        else => false,
    };
}

pub fn blockTerminates(block: ir.Block) bool {
    return block.len > 0 and terminates(block[block.len - 1]);
}

fn reject(out: ?*Rejection, rejection: Rejection) api.Failure {
    if (out) |slot| slot.* = rejection;
    return error.InvalidCircuit;
}

/// Lowers `request` into an owned program, or fails with `InvalidCircuit` and `rejection` set.
pub fn lower(allocator: std.mem.Allocator, request: Request, rejection: ?*Rejection) api.Failure!api.Owned(ir.Program) {
    const plan = request.plan;
    var plan_rejection: plan_ir.Rejection = undefined;
    witness_plan.validate(allocator, plan, &plan_rejection) catch |err| {
        if (err == error.InvalidCircuit) return reject(rejection, .{ .reason = .invalid_plan, .plan = plan_rejection });
        return err;
    };
    for (plan.functions, 0..) |function, id| {
        if (function.parameters > function.locals) return reject(rejection, .{ .reason = .function_parameters, .function = @intCast(id) });
    }

    var owned = try api.Owned(ir.Program).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();

    // Storage: each instance's layout is one run of cells. A plan whose instances already own
    // consecutive original IDs keeps them as cells.
    var contiguous = true;
    for (plan.instances) |instance| {
        for (instance.signals, 0..) |signal, position| {
            if (signal.index() != instance.signals[0].index() + position) contiguous = false;
        }
    }
    const instances = try arena.alloc(ir.Instance, plan.instances.len);
    const original = try arena.alloc(u32, plan.signal_count);
    const cell_of = try arena.alloc(u32, plan.signal_count);
    original[0] = 0;
    cell_of[0] = 0;
    var next_cell: u32 = 1;
    var children: std.ArrayList(u32) = .empty;
    for (instances, plan.instances) |*out, instance| {
        const base: u32 = if (contiguous and instance.signals.len > 0) @intCast(instance.signals[0].index()) else next_cell;
        out.* = .{ .body = @intCast(instance.body.index()), .base = base, .children = @intCast(children.items.len) };
        for (instance.signals, 0..) |signal, position| {
            const cell: u32 = base + @as(u32, @intCast(position));
            original[cell] = @intCast(signal.index());
            cell_of[signal.index()] = cell;
        }
        next_cell += @intCast(instance.signals.len);
        for (instance.components) |child| try children.append(arena, @intCast(child.index()));
    }

    // Main inputs in label order, which must be exactly the plan's inputs.
    var inputs: std.ArrayList(ir.Input) = .empty;
    for (request.signals) |signal| switch (signal.kind) {
        .public_input, .private_input => {
            if (signal.id.index() >= plan.signal_count) return reject(rejection, .{ .reason = .inputs_mismatch });
            try inputs.append(arena, .{
                .name = try arena.dupe(u8, signal.name),
                .label = signal.label,
                .signal = @intCast(signal.id.index()),
                .cell = cell_of[signal.id.index()],
                .public = signal.kind == .public_input,
            });
        },
        else => {},
    };
    std.mem.sort(ir.Input, inputs.items, {}, struct {
        fn less(_: void, a: ir.Input, b: ir.Input) bool {
            return a.label < b.label;
        }
    }.less);
    if (inputs.items.len != plan.input_signals.len) return reject(rejection, .{ .reason = .inputs_mismatch });
    for (plan.input_signals) |signal| {
        for (inputs.items) |input| {
            if (input.signal == signal.index()) break;
        } else return reject(rejection, .{ .reason = .inputs_mismatch });
    }

    if (request.wire_signals.len == 0 or request.wire_signals[0].index() != 0) return reject(rejection, .{ .reason = .invalid_wires });
    const wires = try arena.alloc(u32, request.wire_signals.len);
    for (wires, request.wire_signals) |*wire, signal| {
        if (signal.index() >= plan.signal_count) return reject(rejection, .{ .reason = .invalid_wires });
        wire.* = cell_of[signal.index()];
    }

    var lowering: Lowering = .{ .arena = arena, .plan = plan };
    const bodies = try arena.alloc(ir.Body, plan.bodies.len);
    for (bodies, plan.bodies) |*out, body| {
        const slots = try arena.alloc(ir.Slot, body.components.len);
        for (slots, body.components) |*slot, child| slot.* = .{ .body = @intCast(child.index()), .inputs = plan.bodies[child.index()].inputCount() };
        lowering.blocks = body.blocks;
        lowering.function = null;
        const rolled = try roll.unit(arena, allocator, try lowering.lowerBlock(0), .{ .registers = body.registers, .locals = body.locals, .slots = slots });
        out.* = .{
            .name = try arena.dupe(u8, body.name),
            .signals = @intCast(body.signals.len),
            .inputs = body.inputCount(),
            .slots = slots,
            .registers = body.registers,
            .locals = body.locals,
            .code = rolled.code,
            .indexed = rolled.indexed,
        };
    }
    const functions = try arena.alloc(ir.Function, plan.functions.len);
    for (functions, plan.functions, 0..) |*out, function, id| {
        lowering.blocks = function.blocks;
        lowering.function = @intCast(id);
        const code = try lowering.lowerBlock(0);
        const rolled = try roll.unit(arena, allocator, code, .{ .registers = function.registers, .locals = function.locals, .slots = &.{} });
        out.* = .{
            .name = try arena.dupe(u8, function.name),
            .parameters = function.parameters,
            .results = function.results,
            .registers = function.registers,
            .locals = function.locals,
            .code = rolled.code,
            .indexed = rolled.indexed,
            .falls_through = !blockTerminates(code),
            .end_site = try lowering.siteId(0, function.blocks[0].len, null),
        };
    }

    owned.value = .{
        .prime = api.prime,
        .constants = lowering.constants.items,
        .cells = plan.signal_count,
        .original = original,
        .cell_of = cell_of,
        .instances = instances,
        .children = children.items,
        .main = @intCast(plan.main.index()),
        .inputs = inputs.items,
        .wires = wires,
        .bodies = bodies,
        .functions = functions,
        .sites = lowering.sites.items,
        .constraint_checks = plan.policy.constraint_checks == .enforce,
    };
    return owned;
}
