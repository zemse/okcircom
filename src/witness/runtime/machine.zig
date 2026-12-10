//! The interpreter loop. Control flow uses explicit frame and cursor stacks on the heap, so neither
//! component nesting, call depth nor block nesting recurses on the native stack.
const std = @import("std");
const api = @import("api");
const field = @import("field");
const ir = api.witness;
const root = @import("root.zig");

const Fault = root.Fault;
const Reason = root.Reason;
const Options = root.Options;

const zero: api.FieldElement = .{ .little_endian = @splat(0) };
const one: api.FieldElement = .{ .little_endian = .{1} ++ @as([31]u8, @splat(0)) };

const Code = struct { blocks: []const []const ir.Instruction, registers: u32, locals: u32 };

const Owner = union(enum) { instance: api.InstanceId, function: ir.FunctionId };

const Frame = struct {
    code: Code,
    owner: Owner,
    /// First register cell; locals follow the registers.
    base: usize,
    /// First cursor of this frame.
    cursors: usize,
    /// The caller's registers receiving a function's results.
    results: []const ir.Register = &.{},
};

/// A position in one block. A loop's header and body cursors carry the loop so their end can test or repeat it.
const Cursor = struct {
    block: u32,
    pc: u32 = 0,
    phase: enum { plain, header, body } = .plain,
    header: u32 = 0,
    condition: ir.Register = @fromBackingInt(0),
    body: u32 = 0,
};

/// Per-instance input-counter state, as the reference's `componentMemory`.
const Component = struct {
    created: bool = false,
    ran: bool = false,
    remaining: u32 = 0,
};

const Failure = api.Failure;

pub const Machine = struct {
    plan: ir.Plan,
    options: Options,
    fault: ?*Fault,
    scratch: std.mem.Allocator,
    signals: []api.FieldElement,
    assigned: []bool,
    components: []Component,
    cells: std.ArrayList(api.FieldElement) = .empty,
    defined: std.ArrayList(bool) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    cursors: std.ArrayList(Cursor) = .empty,
    steps: u64 = 0,
    /// Bytes held by signal storage and component state; stacks are added as they grow.
    fixed_bytes: usize,
    /// Position of the instruction being executed, for faults.
    at: struct { block: u32 = 0, instruction: u32 = 0 } = .{},

    pub fn init(scratch: std.mem.Allocator, plan: ir.Plan, options: Options, fault: ?*Fault) Failure!Machine {
        const signal_bytes = std.math.mul(usize, plan.signal_count, @sizeOf(api.FieldElement) + @sizeOf(bool)) catch return error.CapacityExceeded;
        const component_bytes = std.math.mul(usize, plan.instances.len, @sizeOf(Component)) catch return error.CapacityExceeded;
        const fixed = std.math.add(usize, signal_bytes, component_bytes) catch return error.CapacityExceeded;
        if (fixed > options.limits.max_memory) {
            if (fault) |out| out.* = .{ .reason = .memory_limit };
            return error.CapacityExceeded;
        }
        const machine: Machine = .{
            .plan = plan,
            .options = options,
            .fault = fault,
            .scratch = scratch,
            .signals = try scratch.alloc(api.FieldElement, plan.signal_count),
            .assigned = try scratch.alloc(bool, plan.signal_count),
            .components = try scratch.alloc(Component, plan.instances.len),
            .fixed_bytes = fixed,
        };
        @memset(machine.signals, zero);
        @memset(machine.assigned, false);
        @memset(machine.components, .{});
        machine.signals[0] = one;
        machine.assigned[0] = true;
        return machine;
    }

    /// Records a fault at the current instruction of the innermost frame.
    fn fail(self: *Machine, reason: Reason, span: ?api.Span, signal: ?api.SignalId) Failure {
        if (self.fault) |out| {
            out.* = .{ .reason = reason, .span = span, .signal = signal };
            if (self.frames.items.len > 0) {
                switch (self.frames.items[self.frames.items.len - 1].owner) {
                    .instance => |instance| out.instance = instance,
                    .function => |function| out.function = function,
                }
                out.block = @fromBackingInt(self.at.block);
                out.instruction = self.at.instruction;
            }
        }
        return switch (reason) {
            .division_by_zero => error.DivisionByZero,
            .step_limit, .depth_limit, .memory_limit => error.CapacityExceeded,
            else => error.InvalidCircuit,
        };
    }

    fn memoryUsed(self: *const Machine) usize {
        return self.fixed_bytes +| (self.cells.items.len *| (@sizeOf(api.FieldElement) + @sizeOf(bool))) +|
            (self.frames.items.len *| @sizeOf(Frame)) +| (self.cursors.items.len *| @sizeOf(Cursor));
    }

    fn pushCursor(self: *Machine, cursor: Cursor) Failure!void {
        try self.cursors.append(self.scratch, cursor);
        if (self.memoryUsed() > self.options.limits.max_memory) return self.fail(.memory_limit, null, null);
    }

    fn pushFrame(self: *Machine, code: Code, owner: Owner, results: []const ir.Register) Failure!*Frame {
        if (self.frames.items.len >= self.options.limits.max_depth) return self.fail(.depth_limit, null, null);
        const cells = @as(usize, code.registers) + code.locals;
        const base = self.cells.items.len;
        try self.cells.appendNTimes(self.scratch, zero, cells);
        try self.defined.appendNTimes(self.scratch, false, cells);
        try self.frames.append(self.scratch, .{ .code = code, .owner = owner, .base = base, .cursors = self.cursors.items.len, .results = results });
        if (self.memoryUsed() > self.options.limits.max_memory) return self.fail(.memory_limit, null, null);
        try self.pushCursor(.{ .block = 0 });
        return &self.frames.items[self.frames.items.len - 1];
    }

    fn popFrame(self: *Machine) void {
        const frame = self.frames.pop().?;
        self.cells.shrinkRetainingCapacity(frame.base);
        self.defined.shrinkRetainingCapacity(frame.base);
        self.cursors.shrinkRetainingCapacity(frame.cursors);
    }

    fn top(self: *Machine) *Frame {
        return &self.frames.items[self.frames.items.len - 1];
    }

    fn read(self: *Machine, register: ir.Register) Failure!api.FieldElement {
        const frame = self.top();
        if (register.index() >= frame.code.registers) return self.fail(.uninitialized_register, null, null);
        const cell = frame.base + register.index();
        if (!self.defined.items[cell]) return self.fail(.uninitialized_register, null, null);
        return self.cells.items[cell];
    }

    fn write(self: *Machine, register: ir.Register, value: api.FieldElement) Failure!void {
        const frame = self.top();
        if (register.index() >= frame.code.registers) return self.fail(.uninitialized_register, null, null);
        const cell = frame.base + register.index();
        self.cells.items[cell] = value;
        self.defined.items[cell] = true;
    }

    fn localCell(self: *Machine, local: ir.Local) Failure!usize {
        const frame = self.top();
        if (local.index() >= frame.code.locals) return self.fail(.uninitialized_local, null, null);
        return frame.base + frame.code.registers + local.index();
    }

    fn instanceOf(self: *Machine) api.InstanceId {
        return self.top().owner.instance;
    }

    /// The original signal a body-local reference addresses, with its index checked against the extent. A
    /// `load` may read a component not created yet: the reference creates a component at its declaration,
    /// so an inline switch arm read before `c = T()` reads the signal's current value.
    fn resolve(self: *Machine, ref: ir.SignalRef, load: bool, span: api.Span) Failure!struct { signal: api.SignalId, child: ?api.InstanceId } {
        var offset: u64 = ref.offset;
        if (ref.index) |index| {
            const position = residue(try self.read(index));
            if (position >= ref.extent) return self.fail(.index_out_of_range, span, null);
            offset += @intCast(position);
        }
        const instance = self.plan.instances[self.instanceOf().index()];
        switch (ref.owner) {
            .self => return .{ .signal = instance.signals[@intCast(offset)], .child = null },
            .component => |slot| {
                const child = instance.components[slot.index()];
                if (!load and !self.components[child.index()].created) return self.fail(.component_not_created, span, null);
                return .{ .signal = self.plan.instances[child.index()].signals[@intCast(offset)], .child = child };
            },
        }
    }

    fn runInstance(self: *Machine, instance: api.InstanceId) Failure!void {
        const state = &self.components[instance.index()];
        if (state.ran) return self.fail(.component_rerun, null, null);
        state.ran = true;
        const body = self.plan.bodies[self.plan.instances[instance.index()].body.index()];
        _ = try self.pushFrame(.{ .blocks = body.blocks, .registers = body.registers, .locals = body.locals }, .{ .instance = instance }, &.{});
    }

    fn step(self: *Machine) Failure!void {
        self.steps += 1;
        if (self.steps > self.options.limits.max_steps) return self.fail(.step_limit, null, null);
    }

    /// Runs main and every component it triggers to completion.
    pub fn run(self: *Machine) Failure!void {
        self.components[self.plan.main.index()].created = true;
        try self.runInstance(self.plan.main);
        while (self.frames.items.len > 0) {
            const frame = self.top();
            if (self.cursors.items.len == frame.cursors) {
                if (frame.owner == .function) return self.fail(.missing_return, null, null);
                self.popFrame();
                continue;
            }
            const cursor = &self.cursors.items[self.cursors.items.len - 1];
            const block = frame.code.blocks[cursor.block];
            if (cursor.pc == block.len) {
                try self.finishBlock();
                continue;
            }
            self.at = .{ .block = cursor.block, .instruction = cursor.pc };
            cursor.pc += 1;
            try self.step();
            try self.execute(block[self.at.instruction]);
        }
    }

    fn finishBlock(self: *Machine) Failure!void {
        const cursor = &self.cursors.items[self.cursors.items.len - 1];
        switch (cursor.phase) {
            .plain => _ = self.cursors.pop(),
            .header => {
                try self.step();
                if (truth(try self.read(cursor.condition))) {
                    cursor.* = .{ .block = cursor.body, .phase = .body, .header = cursor.header, .condition = cursor.condition, .body = cursor.body };
                } else _ = self.cursors.pop();
            },
            .body => cursor.* = .{ .block = cursor.header, .phase = .header, .header = cursor.header, .condition = cursor.condition, .body = cursor.body },
        }
    }

    fn execute(self: *Machine, instruction: ir.Instruction) Failure!void {
        switch (instruction) {
            .constant => |op| try self.write(op.result, op.value),
            .load_local => |op| {
                const cell = try self.localCell(op.local);
                if (!self.defined.items[cell]) return self.fail(.uninitialized_local, null, null);
                try self.write(op.result, self.cells.items[cell]);
            },
            .store_local => |op| {
                const value = try self.read(op.value);
                const cell = try self.localCell(op.local);
                self.cells.items[cell] = value;
                self.defined.items[cell] = true;
            },
            .load_signal => |op| {
                const target = try self.resolve(op.signal, true, op.span);
                if (self.options.strict and !self.assigned[target.signal.index()]) return self.fail(.uninitialized_signal, op.span, target.signal);
                try self.write(op.result, self.signals[target.signal.index()]);
            },
            .store_signal => |op| try self.storeSignal(op.signal, try self.read(op.value), op.trigger, op.span),
            .unary => |op| try self.write(op.result, field.unary(op.opcode.operator(), try self.read(op.operand)) catch |err| return self.arithmetic(err, null)),
            .binary => |op| try self.write(op.result, try self.binary(op.opcode, try self.read(op.left), try self.read(op.right), op.span)),
            .check_constraint => |op| {
                const left = try self.read(op.left);
                const right = try self.read(op.right);
                if (self.plan.policy.constraint_checks == .enforce and !std.mem.eql(u8, &left.little_endian, &right.little_endian))
                    return self.fail(.constraint_failed, op.span, null);
            },
            .assert => |op| if (!truth(try self.read(op.condition))) return self.fail(.assert_failed, op.span, null),
            .branch => |op| {
                if (truth(try self.read(op.condition))) {
                    try self.pushCursor(.{ .block = @intCast(op.then.index()) });
                } else if (op.otherwise) |otherwise| try self.pushCursor(.{ .block = @intCast(otherwise.index()) });
            },
            .loop => |op| try self.pushCursor(.{ .block = @intCast(op.header.index()), .phase = .header, .header = @intCast(op.header.index()), .condition = op.condition, .body = @intCast(op.body.index()) }),
            .create_component => |op| {
                const child = self.plan.instances[self.instanceOf().index()].components[op.slot.index()];
                const state = &self.components[child.index()];
                if (state.created) return self.fail(.component_recreated, op.span, null);
                state.created = true;
                state.remaining = self.plan.bodies[self.plan.instances[child.index()].body.index()].inputCount();
                if (state.remaining == 0) try self.runInstance(child);
            },
            .log => |arguments| try self.log(arguments),
            .call => |op| {
                const function = self.plan.functions[op.function.index()];
                if (op.arguments.len != function.parameters or function.parameters > function.locals) return self.fail(.invalid_plan, op.span, null);
                const caller = self.frames.items.len - 1;
                _ = try self.pushFrame(.{ .blocks = function.blocks, .registers = function.registers, .locals = function.locals }, .{ .function = op.function }, op.results);
                const callee = self.top();
                const first = callee.base + callee.code.registers;
                for (op.arguments, 0..) |argument, position| {
                    const cell = self.frames.items[caller].base + argument.index();
                    if (argument.index() >= self.frames.items[caller].code.registers or !self.defined.items[cell])
                        return self.fail(.uninitialized_register, op.span, null);
                    self.cells.items[first + position] = self.cells.items[cell];
                    self.defined.items[first + position] = true;
                }
            },
            .@"return" => |values| {
                const frame = self.top();
                if (frame.owner != .function or values.len != frame.results.len) return self.fail(.invalid_plan, null, null);
                const results = frame.results;
                // Values are copied out before the callee's cells are released.
                const returned = try self.scratch.alloc(api.FieldElement, values.len);
                defer self.scratch.free(returned);
                for (returned, values) |*slot, register| slot.* = try self.read(register);
                self.popFrame();
                for (results, returned) |register, value| try self.write(register, value);
            },
        }
    }

    fn storeSignal(self: *Machine, ref: ir.SignalRef, value: api.FieldElement, trigger: ir.Trigger, span: api.Span) Failure!void {
        const target = try self.resolve(ref, false, span);
        const id = target.signal.index();
        if (self.options.strict and self.assigned[id]) return self.fail(.signal_reassigned, span, target.signal);
        self.signals[id] = value;
        self.assigned[id] = true;
        const child = target.child orelse return;
        const state = &self.components[child.index()];
        if (state.ran or state.remaining == 0) return self.fail(.input_counter, span, target.signal);
        state.remaining -= 1;
        switch (trigger) {
            .none => return self.fail(.invalid_plan, span, null),
            // The reference's sanity checks: `assert(counter > 0)` after a non-last store, `assert(!counter)` after the last.
            .not_last => if (state.remaining == 0) return self.fail(.input_counter, span, target.signal),
            .last => {
                if (state.remaining != 0) return self.fail(.input_counter, span, target.signal);
                try self.runInstance(child);
            },
            .unknown => if (state.remaining == 0) try self.runInstance(child),
        }
    }

    fn binary(self: *Machine, opcode: ir.Opcode, left: api.FieldElement, right: api.FieldElement, span: api.Span) Failure!api.FieldElement {
        return field.binary(opcode.operator(), left, right) catch |err| switch (err) {
            // The reference runtime (`Fr_shl`/`Fr_shr`) yields zero for shift amounts of the modulus bit length or more either way,
            // where the compile-time evaluator reports division by zero from 2^64. Its field `/` (`Fr_div`)
            // by zero also yields zero; only `\` and `%` trap.
            error.DivisionByZero => switch (opcode) {
                .shl, .shr, .div => zero,
                else => self.fail(.division_by_zero, span, null),
            },
            else => self.arithmetic(err, span),
        };
    }

    fn arithmetic(self: *Machine, err: Failure, span: ?api.Span) Failure {
        return switch (err) {
            error.DivisionByZero => self.fail(.division_by_zero, span, null),
            error.NonCanonical => self.fail(.invalid_plan, span, null),
            else => err,
        };
    }

    /// The reference's `log` as its witness_calculator.js prints it: values in decimal, text through
    /// `logText`, an item preceded by one space when the line so far is not empty, then a newline.
    fn log(self: *Machine, arguments: []const ir.LogArgument) Failure!void {
        const values = try self.scratch.alloc(api.FieldElement, arguments.len);
        defer self.scratch.free(values);
        for (arguments, 0..) |argument, position| switch (argument) {
            .value => |register| values[position] = try self.read(register),
            .text => {},
        };
        const out = self.options.log orelse return;
        var line: Line = .{ .out = out };
        for (arguments, 0..) |argument, position| switch (argument) {
            .value => {
                var digits: [80]u8 = undefined;
                line.item(std.fmt.bufPrint(&digits, "{d}", .{residue(values[position])}) catch unreachable) catch return self.fail(.log_failed, null, null);
            },
            .text => |bytes| logText(&line, bytes) catch return self.fail(.log_failed, null, null),
        };
        out.writeByte('\n') catch return self.fail(.log_failed, null, null);
    }
};

/// One `log` line being written. `empty` is whether the reference's buffered line is still "".
const Line = struct {
    out: *std.Io.Writer,
    empty: bool = true,

    /// Appends one item of decoded bytes, each byte printed as the UTF-8 of the code point it is in
    /// the JS string (`String.fromCharCode` per byte). An item that is exactly a newline ends the line.
    fn item(self: *Line, bytes: []const u8) std.Io.Writer.Error!void {
        if (std.mem.eql(u8, bytes, "\n")) {
            try self.out.writeByte('\n');
            self.empty = true;
            return;
        }
        if (!self.empty) try self.out.writeByte(' ');
        for (bytes) |byte| {
            if (byte < 0x80) try self.out.writeByte(byte) else try self.out.writeAll(&.{ 0xc0 | (byte >> 6), 0x80 | (byte & 0x3f) });
        }
        self.empty = self.empty and bytes.len == 0;
    }
};

/// A `log` string as the reference emits it: the source text split into items of 230 bytes (none
/// when empty), each embedded in a WAT data string, so `\t \n \r \" \' \\`, `\hh` and `\u{h}`
/// escapes apply, and read back up to its first zero byte.
fn logText(line: *Line, source: []const u8) std.Io.Writer.Error!void {
    var rest = source;
    while (rest.len > 0) {
        const chunk = rest[0..@min(rest.len, 230)];
        rest = rest[chunk.len..];
        var decoded: [230]u8 = undefined;
        var len: usize = 0;
        var at: usize = 0;
        decode: while (at < chunk.len) {
            var byte = chunk[at];
            at += 1;
            if (byte == '\\' and at < chunk.len) {
                const escape = chunk[at];
                at += 1;
                switch (escape) {
                    't' => byte = '\t',
                    'n' => byte = '\n',
                    'r' => byte = '\r',
                    '"', '\'', '\\' => byte = escape,
                    'u' => if (unicodeEscape(chunk, &at)) |code| {
                        var utf8: [4]u8 = undefined;
                        const size = std.unicode.utf8Encode(code, &utf8) catch 0;
                        for (utf8[0..size]) |unit| {
                            if (unit == 0) break :decode;
                            decoded[len] = unit;
                            len += 1;
                        }
                        continue;
                    } else {
                        at -= 1;
                    },
                    else => if (at < chunk.len and std.ascii.isHex(escape) and std.ascii.isHex(chunk[at])) {
                        byte = std.fmt.parseInt(u8, chunk[at - 1 .. at + 1], 16) catch unreachable;
                        at += 1;
                    } else {
                        at -= 1;
                    },
                }
            }
            if (byte == 0) break :decode;
            decoded[len] = byte;
            len += 1;
        }
        try line.item(decoded[0..len]);
    }
}

/// Parses `{h...}` after `\u` at `at.*`, advancing past it; null when malformed.
fn unicodeEscape(chunk: []const u8, at: *usize) ?u21 {
    if (at.* >= chunk.len or chunk[at.*] != '{') return null;
    const close = std.mem.indexOfScalarPos(u8, chunk, at.*, '}') orelse return null;
    const code = std.fmt.parseInt(u21, chunk[at.* + 1 .. close], 16) catch return null;
    at.* = close + 1;
    return code;
}

pub fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

fn truth(value: api.FieldElement) bool {
    return residue(value) != 0;
}
