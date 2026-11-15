//! B13: core template elaboration. Executes the program like Circom v2.2.3 constraint generation and
//! publishes the raw circuit the reference DAG exports (dag/src/r1cs_porting.rs, sym_porting.rs) plus the
//! witness plan, as separate products.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
pub const execute = @import("execute.zig");
pub const inspect = @import("inspect.zig");
const Stack = @import("stack.zig").Stack;

const ir = api.witness;

pub const Code = execute.Code;
pub const Report = execute.Report;
pub const Executor = execute.Executor;
pub const Frame = execute.Frame;
pub const Value = execute.Value;
pub const Handler = execute.Handler;
pub const Extensions = execute.Extensions;
pub const no_extensions = execute.no_extensions;
pub const max_depth = execute.max_depth;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn elaborate(allocator: std.mem.Allocator, program: api.TypedProgram) api.Failure!api.Owned(api.Elaborated) {
    return elaborateReport(allocator, program, null);
}

/// Elaborates a typed core program. Rejections the reference raises during constraint generation
/// return `InvalidSource` with a T3001 `Code`; unsupported constructs return `UnsupportedFeature`.
/// On failure a non-null `report` receives the code and span of the first error in execution order.
///
/// Signal IDs are the reference DAG signal numbers, so the raw circuit equals the `--O0` export: constant
/// one is zero, then each component's outputs, inputs (main's public ones first) and intermediates in
/// declaration order, followed by its subcomponents sorted by name then index, depth first. A signal's
/// `instance` is its template specialization's DAG node, numbered in execution completion order (the
/// `.sym` node column); names are the full `.sym` names. Rows are each component's constraints in
/// generation order, depth first in the same order, after `clean_constraints` removed zero entries and
/// empty rows. Witness instances follow the same depth-first order with main first; their bodies are
/// indexed like the DAG nodes.
pub fn elaborateReport(allocator: std.mem.Allocator, program: api.TypedProgram, report: ?*Report) api.Failure!api.Owned(api.Elaborated) {
    return elaborateWith(allocator, program, report, &no_extensions);
}

/// `elaborateReport` with feature handlers offered every statement and expression first
/// (docs/contracts/features-v1.md).
pub fn elaborateWith(allocator: std.mem.Allocator, program: api.TypedProgram, report: ?*Report, extensions: *const Extensions) api.Failure!api.Owned(api.Elaborated) {
    var owned = try api.Owned(api.Elaborated).init(allocator);
    errdefer owned.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var stack: Stack = .{ .child = allocator };
    defer stack.deinit();
    var frames: Stack = .{ .child = allocator };
    defer frames.deinit();
    var executor: execute.Executor = .{ .scratch = scratch.allocator(), .stack = &stack, .frames = &frames, .program = program.program, .report = report, .extensions = extensions };
    const main = try executor.prepare();
    const root = try executor.run(main);
    if (report) |out| if (out.inspect) if (out.arena) |arena| try inspect.analyse(arena, executor.nodes.items, &out.warnings);
    owned.value = try assemble(owned.arena.allocator(), executor.nodes.items, root, executor.custom_gates);
    const functions = try owned.arena.allocator().alloc(ir.Function, executor.functions.items.len);
    for (functions, executor.functions.items) |*copy, function| {
        copy.* = function;
        copy.name = try owned.arena.allocator().dupe(u8, function.name);
        copy.blocks = try copyBlocks(owned.arena.allocator(), function.blocks);
    }
    owned.value.witness.functions = functions;
    return owned;
}

const Assembly = struct {
    arena: std.mem.Allocator,
    nodes: []const execute.Node,
    root: u32,
    signals: []api.Signal,
    rows: std.ArrayList(api.Constraint) = .empty,
    instances: std.ArrayList(ir.Instance) = .empty,
    /// B42: per node, its custom gate's index (`find_indexes`; empty without custom nodes), the custom
    /// components met so far and their signals, protected past main's.
    gates: []const ?u32 = &.{},
    uses: std.ArrayList(api.CustomGates.Use) = .empty,
    protected: std.ArrayList(api.SignalId) = .empty,

    /// Visits one component subtree at `offset`; returns its witness instance.
    fn visit(self: *Assembly, node_index: u32, offset: u32, path: []const u8) api.Failure!api.InstanceId {
        const node = self.nodes[node_index];
        const instance = try api.InstanceId.fromIndex(self.instances.items.len);
        try self.instances.append(self.arena, undefined);
        const main = node_index == self.root and offset == 0;
        const owned = try self.arena.alloc(api.SignalId, node.locals.len);
        for (node.locals, owned, 1..) |local, *slot, position| {
            const id = offset + @as(u32, @intCast(position));
            slot.* = @fromBackingInt(id);
            self.signals[id] = .{
                .id = slot.*,
                .label = id,
                .instance = try api.InstanceId.fromIndex(node_index),
                .name = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, local.name }),
                .kind = if (!main) .internal else switch (local.kind) {
                    .output => .public_output,
                    .input => if (local.public) .public_input else .private_input,
                    .intermediate => .internal,
                },
            };
        }
        // A custom component's signals are never simplified away (`map_tree`'s `forbidden`); its use lists
        // them in declaration order.
        if (node.custom) |custom| {
            try self.protected.appendSlice(self.arena, owned);
            const signals = try self.arena.alloc(api.SignalId, custom.ordered.len);
            for (signals, custom.ordered) |*signal, local| signal.* = @fromBackingInt(offset + local);
            if (self.gates[node_index]) |gate| try self.uses.append(self.arena, .{ .gate = gate, .signals = signals });
        }
        for (node.rows, node.spans) |row, span| try self.rows.append(self.arena, .{
            .a = try shifted(self.arena, row.a, offset),
            .b = try shifted(self.arena, row.b, offset),
            .c = try shifted(self.arena, row.c, offset),
            .span = span,
        });
        const children = try self.arena.alloc(api.InstanceId, node.edges.len);
        for (node.edges, children) |edge, *child| {
            const child_path = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, edge.label });
            child.* = try self.visit(edge.child, offset + edge.in_number, child_path);
        }
        const components = try self.arena.alloc(api.InstanceId, node.slot_edges.len);
        for (node.slot_edges, components) |edge, *slot| slot.* = children[edge];
        self.instances.items[instance.index()] = .{ .body = try ir.BodyId.fromIndex(node_index), .signals = owned, .components = components };
        return instance;
    }
};

/// `apply_offset`: the constant key stays zero.
fn shifted(arena: std.mem.Allocator, map: algebra.Map, offset: u32) error{OutOfMemory}!api.LinearCombination {
    const terms = try arena.alloc(api.Term, map.count());
    for (terms, map.keys(), map.values()) |*term, signal, coefficient| term.* = .{
        .signal = if (signal.index() == 0) signal else @fromBackingInt(@as(u32, @intCast(signal.index())) + offset),
        .coefficient = algebra.expression.element(coefficient),
    };
    return .{ .terms = terms };
}

/// B42 `r1cs_porting.rs`: the custom gates of `nodes` in node order, and per node its gate's index, the first
/// gate with the same instantiation name (template, each argument's cells, input tag values).
fn customGates(arena: std.mem.Allocator, nodes: []const execute.Node) error{OutOfMemory}!struct { []const api.CustomGates.Gate, []const ?u32 } {
    for (nodes) |node| {
        if (node.custom != null) break;
    } else return .{ &.{}, &.{} };
    var gates: std.ArrayList(api.CustomGates.Gate) = .empty;
    var first: std.ArrayList(u32) = .empty;
    const indexes = try arena.alloc(?u32, nodes.len);
    for (nodes, indexes, 0..) |node, *slot, index| {
        slot.* = null;
        const custom = node.custom orelse continue;
        const position: u32 = @intCast(gates.items.len);
        const name = node.name[0 .. std.mem.indexOfScalar(u8, node.name, '$') orelse node.name.len];
        const parameters = try arena.alloc(api.FieldElement, custom.parameters.len);
        for (parameters, custom.parameters) |*parameter, value| parameter.* = algebra.expression.element(value);
        try gates.append(arena, .{ .name = try arena.dupe(u8, name), .parameters = parameters });
        try first.append(arena, @intCast(index));
        slot.* = for (first.items, 0..) |earlier, gate| {
            if (sameInstantiation(nodes[earlier], node)) break @as(u32, @intCast(gate));
        } else position;
    }
    return .{ gates.items, indexes };
}

fn sameInstantiation(left: execute.Node, right: execute.Node) bool {
    const a = left.custom.?;
    const b = right.custom.?;
    if (left.template != right.template or a.arguments.len != b.arguments.len or !std.mem.eql(u256, a.tags, b.tags)) return false;
    for (a.arguments, b.arguments) |x, y| if (!std.mem.eql(u256, x, y)) return false;
    return true;
}

fn assemble(arena: std.mem.Allocator, nodes: []const execute.Node, root: u32, custom_gates: bool) api.Failure!api.Elaborated {
    const main = nodes[root];
    const count = std.math.add(u32, main.total, 1) catch return error.CapacityExceeded;
    _ = try api.SignalId.fromIndex(count);
    const signals = try arena.alloc(api.Signal, count);
    signals[0] = .{ .id = @fromBackingInt(0), .label = 0, .instance = @fromBackingInt(0), .name = "", .kind = .constant };
    const gates, const gate_indexes = try customGates(arena, nodes);
    var assembly: Assembly = .{ .arena = arena, .nodes = nodes, .root = root, .signals = signals, .gates = gate_indexes };
    const main_instance = try assembly.visit(root, 0, "main");

    const base = 1 + main.outputs + main.public_inputs;
    const protected = try arena.alloc(api.SignalId, base + assembly.protected.items.len);
    for (protected[0..base], 0..) |*signal, index| signal.* = @fromBackingInt(@as(u32, @intCast(index)));
    @memcpy(protected[base..], assembly.protected.items);
    const inputs = try arena.alloc(api.SignalId, main.inputs);
    var position: usize = 0;
    for (main.locals, 1..) |local, id| {
        if (local.kind != .input) continue;
        inputs[position] = @fromBackingInt(@as(u32, @intCast(id)));
        position += 1;
    }
    const bodies = try arena.alloc(ir.Body, nodes.len);
    for (nodes, bodies) |node, *body| body.* = try copyBody(arena, node.body);
    return .{
        .circuit = .{
            .signals = signals,
            .constraints = assembly.rows.items,
            .protected_signals = protected,
            .public_outputs = main.outputs,
            .public_inputs = main.public_inputs,
            .private_inputs = main.inputs - main.public_inputs,
            .label_count = count,
            .custom_gates = if (custom_gates) .{ .gates = gates, .uses = assembly.uses.items } else null,
        },
        .witness = .{
            .bodies = bodies,
            .instances = assembly.instances.items,
            .main = main_instance,
            .signal_count = count,
            .input_signals = inputs,
        },
    };
}

fn copyBody(arena: std.mem.Allocator, body: ir.Body) error{OutOfMemory}!ir.Body {
    var copy = body;
    copy.name = try arena.dupe(u8, body.name);
    copy.signals = try arena.dupe(ir.SignalKind, body.signals);
    copy.components = try arena.dupe(ir.BodyId, body.components);
    copy.blocks = try copyBlocks(arena, body.blocks);
    return copy;
}

fn copyBlocks(arena: std.mem.Allocator, blocks: []const []const ir.Instruction) error{OutOfMemory}![]const []const ir.Instruction {
    const copies = try arena.alloc([]const ir.Instruction, blocks.len);
    for (blocks, copies) |block, *copy| {
        const instructions = try arena.dupe(ir.Instruction, block);
        for (instructions) |*instruction| switch (instruction.*) {
            .log => |arguments| {
                const texts = try arena.dupe(ir.LogArgument, arguments);
                for (texts) |*argument| switch (argument.*) {
                    .text => |bytes| argument.* = .{ .text = try arena.dupe(u8, bytes) },
                    .value => {},
                };
                instruction.* = .{ .log = texts };
            },
            .call => |*op| {
                op.arguments = try arena.dupe(ir.Register, op.arguments);
                op.results = try arena.dupe(ir.Register, op.results);
            },
            .@"return" => |values| instruction.* = .{ .@"return" = try arena.dupe(ir.Register, values) },
            else => {},
        };
        copy.* = instructions;
    }
    return copies;
}

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(execute);
    std.testing.refAllDecls(@import("stack.zig"));
}
