//! Structural validation and knownness analysis of `Plan`. Nothing is executed: run-time failures
//! (division by zero, reads before assignment, input-counter states) stay with the interpreter.
const std = @import("std");
const api = @import("api");
const ir = api.witness;
const Reason = ir.Reason;
const Rejection = ir.Rejection;

/// Nested blocks deeper than this are rejected as `CapacityExceeded` rather than recursing further.
pub const max_depth: u32 = 1024;

/// Ordered so that joining two defined cells takes the maximum.
const Cell = enum(u2) { undefined, known, unknown };

fn join(a: Cell, b: Cell) Cell {
    if (a == .undefined or b == .undefined) return .undefined;
    return @fromBackingInt(@intCast(@max(@backingInt(a), @backingInt(b))));
}

fn taint(value: Cell, control: Cell) Cell {
    return if (control == .unknown) .unknown else value;
}

const At = struct { block: ir.BlockId, instruction: u32 };

const Checker = struct {
    plan: ir.Plan,
    scratch: std.mem.Allocator,
    rejection: ?*Rejection,
    body_id: ir.BodyId = undefined,
    body: ir.Body = undefined,
    /// Set while checking function code; `body` then carries its blocks and counts with no signals.
    function: ?ir.FunctionId = null,
    depth: u32 = 0,

    fn fail(self: *Checker, rejection: Rejection) error{InvalidCircuit} {
        if (self.rejection) |out| out.* = rejection;
        return error.InvalidCircuit;
    }

    fn failAt(self: *Checker, at: At, reason: Reason) error{InvalidCircuit} {
        if (self.function) |function| return self.fail(.{ .reason = reason, .function = function, .block = at.block, .instruction = at.instruction });
        return self.fail(.{ .reason = reason, .body = self.body_id, .block = at.block, .instruction = at.instruction });
    }

    fn registerCell(self: *Checker, at: At, register: ir.Register) error{InvalidCircuit}!usize {
        if (register.index() >= self.body.registers) return self.failAt(at, .register_out_of_range);
        return register.index();
    }

    fn localCell(self: *Checker, at: At, local: ir.Local) error{InvalidCircuit}!usize {
        if (local.index() >= self.body.locals) return self.failAt(at, .local_out_of_range);
        return @as(usize, self.body.registers) + local.index();
    }

    fn read(self: *Checker, at: At, state: []const Cell, register: ir.Register) error{InvalidCircuit}!Cell {
        const cell = state[try self.registerCell(at, register)];
        if (cell == .undefined) return self.failAt(at, .undefined_register);
        return cell;
    }

    fn write(self: *Checker, at: At, state: []Cell, register: ir.Register, value: Cell, control: Cell) error{InvalidCircuit}!void {
        state[try self.registerCell(at, register)] = taint(value, control);
    }

    fn span(self: *Checker, at: At, value: api.Span) error{InvalidCircuit}!void {
        if (value.start > value.end) return self.failAt(at, .invalid_span);
    }

    fn signal(self: *Checker, at: At, state: []const Cell, ref: ir.SignalRef) error{InvalidCircuit}!ir.SignalKind {
        const layout = switch (ref.owner) {
            .self => self.body.signals,
            .component => |slot| blk: {
                if (slot.index() >= self.body.components.len) return self.failAt(at, .slot_out_of_range);
                break :blk self.plan.bodies[self.body.components[slot.index()].index()].signals;
            },
        };
        if (ref.extent == 0 or (ref.index == null and ref.extent != 1)) return self.failAt(at, .signal_offset);
        const end = @as(u64, ref.offset) + ref.extent;
        if (end > layout.len) return self.failAt(at, .signal_offset);
        const kind = layout[ref.offset];
        for (layout[ref.offset..@intCast(end)]) |other| {
            if (other != kind) return self.failAt(at, .signal_kind_mixed);
        }
        if (ref.index) |index| {
            if (try self.read(at, state, index) != .known) return self.failAt(at, .unknown_index);
        }
        return kind;
    }

    fn walk(self: *Checker, id: ir.BlockId, state: []Cell, control: Cell) api.Failure!void {
        if (self.depth >= max_depth) return error.CapacityExceeded;
        self.depth += 1;
        defer self.depth -= 1;
        for (self.body.blocks[id.index()], 0..) |instruction, position| {
            const at: At = .{ .block = id, .instruction = @intCast(position) };
            if (self.function != null) switch (instruction) {
                .load_signal, .store_signal, .create_component, .check_constraint => return self.failAt(at, .signal_in_function),
                else => {},
            };
            switch (instruction) {
                .constant => |op| {
                    _ = api.FieldElement.fromCanonical(op.value.little_endian) catch return self.failAt(at, .noncanonical_constant);
                    try self.write(at, state, op.result, .known, control);
                },
                .load_local => |op| {
                    const value = state[try self.localCell(at, op.local)];
                    if (value == .undefined) return self.failAt(at, .undefined_local);
                    try self.write(at, state, op.result, value, control);
                },
                .store_local => |op| {
                    const value = try self.read(at, state, op.value);
                    state[try self.localCell(at, op.local)] = taint(value, control);
                },
                .load_signal => |op| {
                    try self.span(at, op.span);
                    const kind = try self.signal(at, state, op.signal);
                    if (op.signal.owner == .component and kind == .intermediate) return self.failAt(at, .load_component_intermediate);
                    try self.write(at, state, op.result, .unknown, control);
                },
                .store_signal => |op| {
                    try self.span(at, op.span);
                    _ = try self.read(at, state, op.value);
                    const kind = try self.signal(at, state, op.signal);
                    switch (op.signal.owner) {
                        .self => {
                            if (kind == .input) return self.failAt(at, .store_own_input);
                            if (op.trigger != .none) return self.failAt(at, .trigger_mismatch);
                        },
                        .component => {
                            if (kind != .input) return self.failAt(at, .store_component_target);
                            if (op.trigger == .none) return self.failAt(at, .trigger_mismatch);
                        },
                    }
                    if (op.origin == .constrained and control == .unknown) return self.failAt(at, .constrained_under_unknown_control);
                },
                .unary => |op| {
                    if (!op.opcode.unary()) return self.failAt(at, .opcode_arity);
                    try self.write(at, state, op.result, try self.read(at, state, op.operand), control);
                },
                .binary => |op| {
                    if (op.opcode.unary()) return self.failAt(at, .opcode_arity);
                    try self.span(at, op.span);
                    const value = join(try self.read(at, state, op.left), try self.read(at, state, op.right));
                    try self.write(at, state, op.result, value, control);
                },
                .check_constraint => |op| {
                    try self.span(at, op.span);
                    _ = try self.read(at, state, op.left);
                    _ = try self.read(at, state, op.right);
                },
                .assert => |op| {
                    try self.span(at, op.span);
                    _ = try self.read(at, state, op.condition);
                },
                .branch => |op| {
                    const inner = taint(try self.read(at, state, op.condition), control);
                    const yes = try self.scratch.dupe(Cell, state);
                    try self.walk(op.then, yes, inner);
                    const no = try self.scratch.dupe(Cell, state);
                    if (op.otherwise) |otherwise| try self.walk(otherwise, no, inner);
                    for (state, yes, no) |*cell, a, b| cell.* = join(a, b);
                },
                .loop => |op| try self.loop(at, state, control, op.header, op.condition, op.body),
                .create_component => |op| {
                    try self.span(at, op.span);
                    if (op.slot.index() >= self.body.components.len) return self.failAt(at, .slot_out_of_range);
                    if (control == .unknown) return self.failAt(at, .component_under_unknown_control);
                },
                .log => |arguments| for (arguments) |argument| switch (argument) {
                    .value => |register| _ = try self.read(at, state, register),
                    .text => {},
                },
                .call => |op| {
                    try self.span(at, op.span);
                    if (op.function.index() >= self.plan.functions.len) return self.failAt(at, .function_out_of_range);
                    const callee = self.plan.functions[op.function.index()];
                    if (op.arguments.len != callee.parameters or op.results.len != callee.results) return self.failAt(at, .call_arity);
                    // Functions read no signal, so a result is unknown only when an argument is.
                    var value: Cell = .known;
                    for (op.arguments) |argument| value = join(value, try self.read(at, state, argument));
                    for (op.results) |result| try self.write(at, state, result, value, control);
                },
                .@"return" => |values| {
                    const function = self.function orelse return self.failAt(at, .return_outside_function);
                    if (values.len != self.plan.functions[function.index()].results) return self.failAt(at, .return_arity);
                    for (values) |register| _ = try self.read(at, state, register);
                },
            }
        }
    }

    /// Iterates to a fixed point: a cell only moves from known to unknown, so this terminates.
    fn loop(self: *Checker, at: At, state: []Cell, control: Cell, header: ir.BlockId, condition: ir.Register, body: ir.BlockId) api.Failure!void {
        const entry = try self.scratch.dupe(Cell, state);
        const tested = try self.scratch.alloc(Cell, state.len);
        const iterated = try self.scratch.alloc(Cell, state.len);
        while (true) {
            @memcpy(tested, entry);
            try self.walk(header, tested, control);
            const inner = taint(try self.read(at, tested, condition), control);
            @memcpy(iterated, tested);
            try self.walk(body, iterated, inner);
            var changed = false;
            for (entry, iterated) |*cell, next| {
                const merged = join(cell.*, next);
                changed = changed or merged != cell.*;
                cell.* = merged;
            }
            if (!changed) break;
        }
        for (state, tested) |*cell, exit| cell.* = join(cell.*, exit);
    }
};

fn checkBlocks(checker: *Checker, scratch: std.mem.Allocator) api.Failure!void {
    const body = checker.body;
    if (body.blocks.len == 0) {
        if (checker.function) |function| return checker.fail(.{ .reason = .missing_entry_block, .function = function });
        return checker.fail(.{ .reason = .missing_entry_block, .body = checker.body_id });
    }
    const referenced = try scratch.alloc(bool, body.blocks.len);
    @memset(referenced, false);
    for (body.blocks, 0..) |block, parent| {
        for (block, 0..) |instruction, position| {
            const at: At = .{ .block = try ir.BlockId.fromIndex(parent), .instruction = @intCast(position) };
            var children: [2]?ir.BlockId = .{ null, null };
            switch (instruction) {
                .branch => |op| children = .{ op.then, op.otherwise },
                .loop => |op| children = .{ op.header, op.body },
                else => {},
            }
            for (children) |maybe| {
                const child = maybe orelse continue;
                if (child.index() >= body.blocks.len) return checker.failAt(at, .block_out_of_range);
                if (child.index() <= parent) return checker.failAt(at, .block_order);
                if (referenced[child.index()]) return checker.failAt(at, .block_shared);
                referenced[child.index()] = true;
            }
        }
    }
    for (referenced[1..], 1..) |seen, index| {
        if (!seen) {
            const block = try ir.BlockId.fromIndex(index);
            if (checker.function) |function| return checker.fail(.{ .reason = .block_unreferenced, .function = function, .block = block });
            return checker.fail(.{ .reason = .block_unreferenced, .body = checker.body_id, .block = block });
        }
    }
}

fn checkInstances(checker: *Checker, scratch: std.mem.Allocator) api.Failure!void {
    const plan = checker.plan;
    const parents = try scratch.alloc(bool, plan.instances.len);
    @memset(parents, false);
    for (plan.instances, 0..) |instance, index| {
        const id = try api.InstanceId.fromIndex(index);
        if (instance.body.index() >= plan.bodies.len) return checker.fail(.{ .reason = .body_out_of_range, .instance = id });
        const body = plan.bodies[instance.body.index()];
        if (instance.signals.len != body.signals.len or instance.components.len != body.components.len)
            return checker.fail(.{ .reason = .layout_mismatch, .instance = id });
    }
    for (plan.instances, 0..) |instance, index| {
        const id = try api.InstanceId.fromIndex(index);
        for (instance.components, plan.bodies[instance.body.index()].components) |child, expected| {
            if (child.index() >= plan.instances.len) return checker.fail(.{ .reason = .instance_out_of_range, .instance = id });
            if (child == plan.main or parents[child.index()]) return checker.fail(.{ .reason = .component_tree, .instance = child });
            if (plan.instances[child.index()].body != expected) return checker.fail(.{ .reason = .child_body_mismatch, .instance = id });
            parents[child.index()] = true;
        }
    }
    // One parent per non-main instance; reachability from main then rules out cycles.
    const reached = try scratch.alloc(bool, plan.instances.len);
    @memset(reached, false);
    const queue = try scratch.alloc(api.InstanceId, plan.instances.len);
    queue[0] = plan.main;
    reached[plan.main.index()] = true;
    var length: usize = 1;
    var next: usize = 0;
    while (next < length) : (next += 1) {
        for (plan.instances[queue[next].index()].components) |child| {
            reached[child.index()] = true;
            queue[length] = child;
            length += 1;
        }
    }
    for (reached, 0..) |seen, index| {
        if (!seen) return checker.fail(.{ .reason = .component_tree, .instance = try api.InstanceId.fromIndex(index) });
    }
}

fn checkSignals(checker: *Checker, scratch: std.mem.Allocator) api.Failure!void {
    const plan = checker.plan;
    const owned = try scratch.alloc(bool, plan.signal_count);
    @memset(owned, false);
    for (plan.instances, 0..) |instance, index| {
        const id = try api.InstanceId.fromIndex(index);
        for (instance.signals) |signal| {
            if (signal.index() >= plan.signal_count) return checker.fail(.{ .reason = .signal_out_of_range, .instance = id });
            if (signal.index() == 0) return checker.fail(.{ .reason = .signal_constant_owned, .instance = id });
            if (owned[signal.index()]) return checker.fail(.{ .reason = .signal_owned_twice, .instance = id });
            owned[signal.index()] = true;
        }
    }
    for (owned[1..]) |seen| if (!seen) return checker.fail(.{ .reason = .signal_unowned });
    const main = plan.instances[plan.main.index()];
    var position: usize = 0;
    for (plan.bodies[main.body.index()].signals, main.signals) |kind, signal| {
        if (kind != .input) continue;
        if (position >= plan.input_signals.len or plan.input_signals[position] != signal)
            return checker.fail(.{ .reason = .input_signals_mismatch, .instance = plan.main });
        position += 1;
    }
    if (position != plan.input_signals.len) return checker.fail(.{ .reason = .input_signals_mismatch, .instance = plan.main });
}

/// Rejects malformed plans with `InvalidCircuit`, recording the first failure in `rejection`.
/// Scratch is taken from `allocator` and released before returning.
pub fn check(allocator: std.mem.Allocator, plan: ir.Plan, rejection: ?*Rejection) api.Failure!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var checker: Checker = .{ .plan = plan, .scratch = scratch, .rejection = rejection };
    if (plan.signal_count == 0) return checker.fail(.{ .reason = .empty_signal_table });
    if (plan.main.index() >= plan.instances.len) return checker.fail(.{ .reason = .main_out_of_range });
    for (plan.bodies, 0..) |body, index| {
        checker.body_id = try ir.BodyId.fromIndex(index);
        checker.body = body;
        for (body.components) |child| {
            if (child.index() >= plan.bodies.len) return checker.fail(.{ .reason = .body_out_of_range, .body = checker.body_id });
        }
        try checkBlocks(&checker, scratch);
    }
    try checkInstances(&checker, scratch);
    try checkSignals(&checker, scratch);
    for (plan.bodies, 0..) |body, index| {
        checker.body_id = try ir.BodyId.fromIndex(index);
        checker.body = body;
        const cells = std.math.add(usize, body.registers, body.locals) catch return error.CapacityExceeded;
        const state = try scratch.alloc(Cell, cells);
        @memset(state, .undefined);
        try checker.walk(@fromBackingInt(0), state, .known);
    }
    for (plan.functions, 0..) |function, index| {
        checker.function = try ir.FunctionId.fromIndex(index);
        checker.body = .{ .name = function.name, .template = @fromBackingInt(0), .signals = &.{}, .components = &.{}, .registers = function.registers, .locals = function.locals, .blocks = function.blocks };
        try checkBlocks(&checker, scratch);
        if (function.parameters > function.locals) return checker.fail(.{ .reason = .local_out_of_range, .function = checker.function });
        const cells = std.math.add(usize, function.registers, function.locals) catch return error.CapacityExceeded;
        const state = try scratch.alloc(Cell, cells);
        @memset(state, .undefined);
        // Arguments may be unknown at any call site.
        @memset(state[function.registers..][0..function.parameters], .unknown);
        try checker.walk(@fromBackingInt(0), state, .known);
    }
    checker.function = null;
}
