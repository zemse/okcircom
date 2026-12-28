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
    return elaborateBuilding(allocator, program, report, extensions, .{});
}

/// What an elaboration builds beyond the raw circuit's signals and rows.
pub const Build = struct {
    /// Without it the witness plan keeps one empty body per template instance and no instances or functions.
    plan: bool = true,
    /// Without it the signals' names stay empty and the raw circuit's `names` builds them.
    names: bool = true,
    /// Without it the raw circuit's `constraints` stay empty and its `rows` place them on demand.
    constraints: bool = true,
};

/// `elaborateWith` building what `build` asks for.
pub fn elaborateBuilding(allocator: std.mem.Allocator, program: api.TypedProgram, report: ?*Report, extensions: *const Extensions, build: Build) api.Failure!api.Owned(api.Elaborated) {
    var owned = try api.Owned(api.Elaborated).init(allocator);
    owned.value.rows = null;
    errdefer owned.deinit();
    // In pages of its own, unmapped on return: macOS's malloc keeps freed memory in the footprint, where the later
    // stages, which map theirs, would not reuse it.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var stack: Stack = .{ .child = allocator };
    defer stack.deinit();
    var frames: Stack = .{ .child = allocator };
    defer frames.deinit();
    // In pages too, unmapped once the execution ends: the assembly needs none of it.
    var raw: Stack = .{ .child = std.heap.page_allocator };
    defer raw.deinit();
    var executor: execute.Executor = .{ .scratch = scratch.allocator(), .stack = &stack, .frames = &frames, .rows = &raw, .program = program.program, .report = report, .extensions = extensions };
    if (!build.plan) executor.codeless = scratch.allocator();
    const execute_start = api.phases.begin();
    const main = try executor.prepare();
    const root = try executor.run(main);
    api.phases.end("elaborate.execute", execute_start);
    raw.deinit();
    raw = .{ .child = std.heap.page_allocator };
    // `compute_vct`'s errors: with an arena the caller reports them after `template instances`, which leaves
    // out the warnings of `--inspect`.
    if (executor.invalid_length) |span| {
        if (report == null or report.?.arena == null) return executor.fail(.invalid_array_size, span);
    } else if (report) |out| if (out.inspect) if (out.arena) |arena| try inspect.analyse(arena, executor.nodes.items, &out.warnings);
    // The rows and their terms, or the nodes' rows that place them, get an arena of their own, in pages, so the
    // compilation can unmap them once O2 read them.
    const rows = try owned.arena.allocator().create(std.heap.ArenaAllocator);
    rows.* = .init(std.heap.page_allocator);
    owned.value.rows = rows;
    // Without a witness plan the assembly reads no more of the execution than the nodes' shapes and flattened
    // rows, kept here, so the execution's scratch is unmapped before the rows are filled.
    var shapes = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer shapes.deinit();
    const assemble_start = api.phases.begin();
    const assembled = try assemble(owned.arena.allocator(), rows.allocator(), if (build.plan) scratch.allocator() else shapes.allocator(), executor.nodes.items, root, executor.custom_gates, build, if (build.plan) null else &scratch);
    owned.value = assembled;
    owned.value.rows = rows;
    const functions = try owned.arena.allocator().alloc(ir.Function, if (build.plan) executor.functions.items.len else 0);
    for (functions, executor.functions.items[0..functions.len]) |*copy, function| {
        copy.* = function;
        copy.name = try owned.arena.allocator().dupe(u8, function.name);
        copy.blocks = try copyBlocks(owned.arena.allocator(), function.blocks);
    }
    owned.value.witness.functions = functions;
    api.phases.end("elaborate.assemble", assemble_start);
    return owned;
}

const Assembly = struct {
    arena: std.mem.Allocator,
    nodes: []const execute.Node,
    root: u32,
    /// Empty without names: `api.RawCircuit.signal` derives them from `paths`.
    signals: []api.Signal,
    /// Sized by `Sizes` and filled in visit order; empty when `placed` places them.
    rows: []api.Constraint,
    terms: []api.Term,
    /// Without constraints, per instance its node, signal offset and first row.
    placed: []api.RawRows.Instance = &.{},
    instances: []ir.Instance,
    /// Whether the witness plan is built: its instances here, the bodies and function copies in `assemble`.
    plan: bool,
    /// Without names, each instance's parent, first signal, node and label, for `api.SignalNames`, and per node its
    /// edges' labels.
    paths: []api.SignalNames.Instance = &.{},
    labels: []const []const []const u8 = &.{},
    /// Per node, its subtree's sizes; a subtree of at most `grain` rows and terms goes to a lane.
    subtree: []const Sizes,
    /// Per node, its own rows flattened, which every visit of the node copies.
    flats: []const Flat,
    grain: usize = 0,
    /// B42: per node, its custom gate's index (`find_indexes`; empty without custom nodes), the custom
    /// components met so far and their signals, protected past main's.
    gates: []const ?u32 = &.{},
    uses: std.ArrayList(api.CustomGates.Use) = .empty,
    protected: std.ArrayList(api.SignalId) = .empty,

    /// Visits one component subtree at `offset`, filling from `at` on; returns its witness instance. Its path is
    /// `path` with names, else its parent's and `label`. With `tasks`, subtrees of at most `grain` rows and terms and
    /// the chunks of a node of more than `chunk_rows` rows are left there, `at` moved past them.
    fn visit(self: *Assembly, arena: std.mem.Allocator, at: *Cursor, node_index: u32, offset: u32, path: []const u8, parent: u32, label: []const u8, tasks: ?*std.ArrayList(Task)) api.Failure!api.InstanceId {
        const node = self.nodes[node_index];
        const instance = try api.InstanceId.fromIndex(at.instance);
        at.instance += 1;
        const main = node_index == self.root and offset == 0;
        if (self.paths.len > 0) self.paths[instance.index()] = .{ .parent = parent, .first = offset + 1, .node = node_index, .label = label };
        if (self.placed.len > 0) self.placed[instance.index()] = .{ .node = node_index, .offset = offset, .first = @intCast(at.row) };
        const owned = try arena.alloc(api.SignalId, if (self.plan or node.custom != null) node.locals.len else 0);
        if (self.paths.len == 0 or owned.len > 0) for (node.locals, 1..) |local, position| {
            const id = offset + @as(u32, @intCast(position));
            const signal: api.SignalId = @fromBackingInt(id);
            if (owned.len > 0) owned[position - 1] = signal;
            if (self.paths.len > 0) continue;
            self.signals[id] = .{
                .id = signal,
                .label = id,
                .instance = try api.InstanceId.fromIndex(node_index),
                .name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, local.name }),
                .kind = if (!main) .internal else switch (local.kind) {
                    .output => .public_output,
                    .input => if (local.public) .public_input else .private_input,
                    .intermediate => .internal,
                },
            };
        };
        // A custom component's signals are never simplified away (`map_tree`'s `forbidden`); its use lists
        // them in declaration order.
        if (node.custom) |custom| {
            try self.protected.appendSlice(arena, owned);
            const signals = try arena.alloc(api.SignalId, custom.ordered.len);
            for (signals, custom.ordered) |*signal, local| signal.* = @fromBackingInt(offset + local);
            if (self.gates[node_index]) |gate| try self.uses.append(arena, .{ .gate = gate, .signals = signals });
        }
        const own = self.subtree[node_index];
        if (tasks) |list| if (own.chunks.len > 0) {
            for (own.chunks, 0..) |start, chunk| try list.append(arena, .{ .node = node_index, .offset = offset, .at = .{ .row = at.row + chunk * chunk_rows, .term = at.term + start }, .chunk = @intCast(chunk) });
            at.row += self.flats[node_index].counts.len;
            at.term += own.own_terms;
        };
        if (tasks == null or own.chunks.len == 0) self.fill(at, node_index, 0, self.flats[node_index].counts.len, offset);
        const children = try arena.alloc(api.InstanceId, if (self.plan) node.edges.len else 0);
        for (node.edges, 0..) |edge, position| {
            const child_path = if (self.paths.len > 0) "" else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, edge.label });
            const child_label = if (self.paths.len > 0) self.labels[node_index][position] else "";
            const sizes = self.subtree[edge.child];
            if (tasks) |list| if (sizes.rows + sizes.terms <= self.grain) {
                try list.append(arena, .{ .node = edge.child, .offset = offset + edge.in_number, .path = child_path, .parent = @intCast(instance.index()), .label = child_label, .at = at.* });
                if (self.plan) children[position] = try api.InstanceId.fromIndex(at.instance);
                at.row += sizes.rows;
                at.term += sizes.terms;
                at.instance += sizes.instances;
                continue;
            };
            const child = try self.visit(arena, at, edge.child, offset + edge.in_number, child_path, @intCast(instance.index()), child_label, tasks);
            if (self.plan) children[position] = child;
        }
        if (!self.plan) return instance;
        const components = try arena.alloc(api.InstanceId, node.slot_edges.len);
        for (node.slot_edges, components) |edge, *slot| slot.* = children[edge];
        self.instances[instance.index()] = .{ .body = try ir.BodyId.fromIndex(node_index), .signals = owned, .components = components };
        return instance;
    }

    /// Fills the rows `begin..end` of node `node_index` at `offset`, their terms shifted as `apply_offset`: the
    /// constant key stays zero.
    fn fill(self: *Assembly, at: *Cursor, node_index: u32, begin: usize, end: usize, offset: u32) void {
        const flat = self.flats[node_index];
        const sizes = self.subtree[node_index];
        const from = if (begin == 0) 0 else sizes.chunks[begin / chunk_rows];
        const to = if (end == flat.counts.len) sizes.own_terms else sizes.chunks[end / chunk_rows];
        if (self.placed.len > 0) {
            at.row += end - begin;
            at.term += to - from;
            return;
        }
        const terms = self.terms[at.term..][0 .. to - from];
        for (terms, flat.terms[from..to]) |*term, local| term.* = .{
            .signal = if (local.signal.index() == 0) local.signal else @fromBackingInt(@as(u32, @intCast(local.signal.index())) + offset),
            .coefficient = local.coefficient,
        };
        var next = at.term;
        for (self.rows[at.row..][0 .. end - begin], flat.counts[begin..end], self.nodes[node_index].spans[begin..end]) |*row, counts, span| {
            const a = self.terms[next..][0..counts[0]];
            const b = self.terms[next + counts[0] ..][0..counts[1]];
            const c = self.terms[next + counts[0] + counts[1] ..][0..counts[2]];
            row.* = .{ .a = .{ .terms = a }, .b = .{ .terms = b }, .c = .{ .terms = c }, .span = span };
            next += counts[0] + counts[1] + counts[2];
        }
        at.row += end - begin;
        at.term = next;
    }

    /// Visits the subtrees `tasks` left on up to `lanes` threads; each fills its own range. The tasks go in one run
    /// per lane, of about equal rows and terms, which its lane takes first and the others after their own: lanes
    /// that fault in fresh pages near each other contend in the kernel.
    fn run(self: *Assembly, tasks: []const Task, lanes: usize) api.Failure!void {
        const Work = struct {
            assembly: *Assembly,
            tasks: []const Task,
            failures: []?api.Failure,
            /// Per run, its next task and its end.
            next: []std.atomic.Value(usize),
            ends: []const usize,

            fn work(state: *@This(), first: usize) void {
                // Each lane allocates through an arena of its own over the shared one, whose memory it stays in, so
                // lanes do not contend for the shared arena's nodes.
                var lane: std.heap.ArenaAllocator = .init(state.assembly.arena);
                var run_index = first;
                for (0..state.ends.len) |_| {
                    defer run_index = (run_index + 1) % state.ends.len;
                    while (true) {
                        const index = state.next[run_index].fetchAdd(1, .monotonic);
                        if (index >= state.ends[run_index]) break;
                        const task = state.tasks[index];
                        var at = task.at;
                        if (task.chunk) |chunk| {
                            const begin = @as(usize, chunk) * chunk_rows;
                            state.assembly.fill(&at, task.node, begin, @min(state.assembly.flats[task.node].counts.len, begin + chunk_rows), task.offset);
                            continue;
                        }
                        _ = state.assembly.visit(lane.allocator(), &at, task.node, task.offset, task.path, task.parent, task.label, null) catch |err| {
                            state.failures[index] = err;
                        };
                    }
                }
            }
        };
        const failures = try self.arena.alloc(?api.Failure, tasks.len);
        @memset(failures, null);
        const count = @min(lanes, tasks.len);
        // Tasks fill in order, so a task's first row and term place it.
        const next = try self.arena.alloc(std.atomic.Value(usize), count);
        const ends = try self.arena.alloc(usize, count);
        const total = self.subtree[self.root].rows + self.subtree[self.root].terms;
        var index: usize = 0;
        for (next, ends, 1..) |*start, *end, run_index| {
            start.* = .init(index);
            while (index < tasks.len and (tasks[index].at.row + tasks[index].at.term) * count < total * run_index) index += 1;
            end.* = if (run_index == count) tasks.len else index;
        }
        var work: Work = .{ .assembly = self, .tasks = tasks, .failures = failures, .next = next, .ends = ends };
        const threads = try self.arena.alloc(std.Thread, count -| 1);
        var started: usize = 0;
        for (threads, 1..) |*thread, first| {
            thread.* = std.Thread.spawn(.{}, Work.work, .{ &work, first }) catch break;
            started += 1;
        }
        work.work(0);
        for (threads[0..started]) |thread| thread.join();
        for (failures) |failure| if (failure) |err| return err;
    }
};

/// A node's own rows with their terms in one run, signals node-local and coefficients encoded, and per row
/// its a, b and c term counts.
const Flat = struct {
    terms: []api.Term,
    /// Per row, where its terms start.
    starts: []u32,
    counts: [][3]u32,

    /// Flattens every node's rows, a node of more than `chunk_rows` rows in chunks, on up to `lanes` threads.
    fn of(scratch: std.mem.Allocator, nodes: []const execute.Node, subtree: []const Sizes, lanes: usize) error{OutOfMemory}![]const Flat {
        const flats = try scratch.alloc(Flat, nodes.len);
        var pieces: std.ArrayList([2]u32) = .empty;
        var total: usize = 0;
        for (nodes, subtree, flats, 0..) |node, sizes, *flat, index| {
            flat.* = .{ .terms = try scratch.alloc(api.Term, sizes.own_terms), .starts = try scratch.alloc(u32, node.rows.len), .counts = try scratch.alloc([3]u32, node.rows.len) };
            for (0..@max(sizes.chunks.len, 1)) |chunk| try pieces.append(scratch, .{ @intCast(index), @intCast(chunk) });
            total += sizes.own_terms;
        }
        const Work = struct {
            nodes: []const execute.Node,
            subtree: []const Sizes,
            flats: []const Flat,
            pieces: []const [2]u32,
            next: std.atomic.Value(usize) = .init(0),

            fn work(state: *@This()) void {
                while (true) {
                    const index = state.next.fetchAdd(1, .monotonic);
                    if (index >= state.pieces.len) return;
                    const node_index, const chunk = state.pieces[index];
                    const rows = state.nodes[node_index].rows;
                    const begin = @as(usize, chunk) * chunk_rows;
                    const from = if (chunk == 0) 0 else state.subtree[node_index].chunks[chunk];
                    state.flats[node_index].fill(rows[begin..@min(rows.len, begin + chunk_rows)], begin, from);
                }
            }
        };
        var work: Work = .{ .nodes = nodes, .subtree = subtree, .flats = flats, .pieces = pieces.items };
        var threads: [max_lanes - 1]std.Thread = undefined;
        var started: usize = 0;
        if (total >= 1 << 16) for (threads[0..@min(lanes, max_lanes, pieces.items.len) -| 1]) |*thread| {
            thread.* = std.Thread.spawn(.{}, Work.work, .{&work}) catch break;
            started += 1;
        };
        work.work();
        for (threads[0..started]) |thread| thread.join();
        return flats;
    }

    /// Flattens `rows`, the node's from row `begin` on, into its terms from `from` on.
    fn fill(self: Flat, rows: []const algebra.Constraint, begin: usize, from: usize) void {
        var next = from;
        for (rows, self.counts[begin..][0..rows.len], self.starts[begin..][0..rows.len]) |row, *counts, *start| {
            start.* = @intCast(next);
            counts.* = .{ @intCast(row.a.count()), @intCast(row.b.count()), @intCast(row.c.count()) };
            for ([_]algebra.Map{ row.a, row.b, row.c }) |map| {
                for (self.terms[next..][0..map.count()], map.keys(), map.values()) |*term, signal, coefficient| term.* = .{ .signal = signal, .coefficient = algebra.expression.element(coefficient) };
                next += map.count();
            }
        }
    }
};

/// Where a visit writes next: its row, term and witness instance.
const Cursor = struct { row: usize = 0, term: usize = 0, instance: usize = 0 };

/// A subtree left for a lane: its node, signal offset, path (or parent and label) and where it starts filling;
/// with `chunk`, only that chunk of the node's own rows.
const Task = struct { node: u32, offset: u32, path: []const u8 = "", parent: u32 = 0, label: []const u8 = "", at: Cursor, chunk: ?u32 = null };

/// Lanes that fill the raw circuit's subtrees.
const max_lanes = 12;

/// A node with more rows of its own than this leaves them to lanes in chunks of this many.
const chunk_rows = 1 << 13;

/// The rows, terms and witness instances of the whole tree, counted per node over its subtree; a node's
/// children finish, so are numbered, before it.
const Sizes = struct {
    rows: usize = 0,
    terms: usize = 0,
    instances: usize = 0,
    /// The node's own terms and, past `chunk_rows` rows of its own, where each chunk's terms start in them.
    own_terms: usize = 0,
    chunks: []const usize = &.{},

    fn of(arena: std.mem.Allocator, nodes: []const execute.Node) error{OutOfMemory}![]const Sizes {
        const subtree = try arena.alloc(Sizes, nodes.len);
        for (nodes, subtree, 0..) |node, *slot, index| {
            slot.* = .{ .rows = node.rows.len, .instances = 1 };
            const chunks = try arena.alloc(usize, if (node.rows.len > chunk_rows) std.math.divCeil(usize, node.rows.len, chunk_rows) catch unreachable else 0);
            for (node.rows, 0..) |row, position| {
                if (position % chunk_rows == 0 and chunks.len > 0) chunks[position / chunk_rows] = slot.terms;
                slot.terms += row.a.count() + row.b.count() + row.c.count();
            }
            slot.own_terms = slot.terms;
            slot.chunks = chunks;
            for (node.edges) |edge| {
                std.debug.assert(edge.child < index);
                const child = subtree[edge.child];
                slot.rows += child.rows;
                slot.terms += child.terms;
                slot.instances += child.instances;
            }
        }
        return subtree;
    }
};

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
        const parameters = try arena.alloc(api.FieldElement, custom.parameters.len);
        for (parameters, custom.parameters) |*parameter, value| parameter.* = algebra.expression.element(value);
        try gates.append(arena, .{ .name = try arena.dupe(u8, node.name), .parameters = parameters });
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

/// With `execution`, the arena of `executed`'s nodes, which `scratch` is not: it is freed once the nodes' shapes are
/// copied to `scratch`, before the rows are filled.
fn assemble(arena: std.mem.Allocator, rows: std.mem.Allocator, scratch: std.mem.Allocator, executed: []const execute.Node, root: u32, custom_gates: bool, build: Build, execution: ?*std.heap.ArenaAllocator) api.Failure!api.Elaborated {
    const plan = build.plan;
    const names = build.names;
    const placing = !build.constraints;
    var nodes = executed;
    const main = nodes[root];
    const count = std.math.add(u32, main.total, 1) catch return error.CapacityExceeded;
    _ = try api.SignalId.fromIndex(count);
    const signals = try arena.alloc(api.Signal, if (names) count else 0);
    if (names) signals[0] = .{ .id = @fromBackingInt(0), .label = 0, .instance = @fromBackingInt(0), .name = "", .kind = .constant };
    const gates, const gate_indexes = try customGates(arena, nodes);
    const subtree = try Sizes.of(arena, nodes);
    const sizes = subtree[root];
    if (placing) _ = std.math.cast(u32, sizes.rows) orelse return error.CapacityExceeded;
    const lanes: usize = api.laneCount(max_lanes);
    var assembly: Assembly = .{
        .arena = arena,
        .nodes = nodes,
        .root = root,
        .signals = signals,
        .rows = try rows.alloc(api.Constraint, if (placing) 0 else sizes.rows),
        .terms = try rows.alloc(api.Term, if (placing) 0 else sizes.terms),
        .placed = if (placing) try rows.alloc(api.RawRows.Instance, sizes.instances) else &.{},
        .instances = try arena.alloc(ir.Instance, if (plan) sizes.instances else 0),
        .plan = plan,
        .gates = gate_indexes,
        .paths = if (names) &.{} else try arena.alloc(api.SignalNames.Instance, sizes.instances),
        .subtree = subtree,
        // Placed rows read the flats until they are released with them.
        .flats = try Flat.of(if (placing) rows else scratch, nodes, subtree, lanes),
    };
    const local_names = if (names) &.{} else try localNames(arena, nodes);
    if (!names) assembly.labels = try edgeLabels(arena, nodes);
    const inputs = try arena.alloc(api.SignalId, main.inputs);
    var position: usize = 0;
    for (main.locals, 1..) |local, id| {
        if (local.kind != .input) continue;
        inputs[position] = @fromBackingInt(@as(u32, @intCast(id)));
        position += 1;
    }
    if (execution) |state| {
        std.debug.assert(!plan);
        nodes = try shapesOf(scratch, nodes, names);
        assembly.nodes = nodes;
        state.deinit();
        state.* = .init(std.heap.page_allocator);
        api.settle();
    }
    // Subtrees fill disjoint ranges, so they go to lanes when names, the bulk of eager allocations, wait and no
    // custom component appends to the ordered lists.
    const parallel = !names and gate_indexes.len == 0 and lanes > 1 and sizes.rows + sizes.terms >= 1 << 16;
    assembly.grain = (sizes.rows + sizes.terms) / (lanes * 16);
    var tasks: std.ArrayList(Task) = .empty;
    var at: Cursor = .{};
    const top = api.phases.begin();
    const main_instance = try assembly.visit(arena, &at, root, 0, "main", 0, "main", if (parallel) &tasks else null);
    api.phases.end("assemble.top", top);
    std.debug.assert(at.row == sizes.rows and at.term == sizes.terms and at.instance == sizes.instances);
    const filled = api.phases.begin();
    if (tasks.items.len > 0) try assembly.run(tasks.items, lanes);
    api.phases.end("assemble.lanes", filled);

    const base = 1 + main.outputs + main.public_inputs;
    const protected = try arena.alloc(api.SignalId, base + assembly.protected.items.len);
    for (protected[0..base], 0..) |*signal, index| signal.* = @fromBackingInt(@as(u32, @intCast(index)));
    @memcpy(protected[base..], assembly.protected.items);
    const bodies = try arena.alloc(ir.Body, nodes.len);
    for (nodes, bodies) |node, *body| body.* = if (plan) try copyBody(arena, node.body) else .{ .name = "", .template = node.body.template, .signals = &.{}, .components = &.{}, .registers = 0, .locals = 0, .blocks = &.{} };
    var placed: ?api.RawRows = null;
    if (placing) {
        const flats = try rows.alloc(api.RawRows.Flat, nodes.len);
        for (flats, assembly.flats) |*view, flat| view.* = .{ .terms = flat.terms, .starts = flat.starts, .counts = flat.counts };
        placed = .{ .flats = flats, .instances = assembly.placed, .count = sizes.rows };
    }
    return .{
        .circuit = .{
            .signals = signals,
            .constraints = assembly.rows,
            .protected_signals = protected,
            .public_outputs = main.outputs,
            .public_inputs = main.public_inputs,
            .private_inputs = main.inputs - main.public_inputs,
            .label_count = count,
            .custom_gates = if (custom_gates) .{ .gates = gates, .uses = assembly.uses.items } else null,
            .names = if (names) null else .{ .instances = assembly.paths, .count = count, .locals = local_names },
            .rows = placed,
        },
        .witness = .{
            .bodies = bodies,
            .instances = assembly.instances,
            .main = main_instance,
            .signal_count = count,
            .input_signals = inputs,
        },
    };
}

/// What the assembly reads of `nodes` once their rows are flattened, without a witness plan, in `arena`: their locals,
/// with names when `names`, edges, row spans and custom signals.
fn shapesOf(arena: std.mem.Allocator, nodes: []const execute.Node, names: bool) error{OutOfMemory}![]const execute.Node {
    const copies = try arena.alloc(execute.Node, nodes.len);
    for (copies, nodes) |*copy, node| {
        const locals = try arena.dupe(execute.Local, node.locals);
        for (locals) |*local| local.name = if (names) try arena.dupe(u8, local.name) else "";
        const edges = try arena.dupe(execute.Edge, node.edges);
        for (edges) |*edge| edge.label = try arena.dupe(u8, edge.label);
        copy.* = .{
            .template = node.template,
            .name = "",
            .params = &.{},
            .locals = locals,
            .declared = &.{},
            .outputs = node.outputs,
            .inputs = node.inputs,
            .public_inputs = node.public_inputs,
            .total = node.total,
            .edges = edges,
            .rows = &.{},
            .spans = try arena.dupe(?api.Span, node.spans),
            .body = .{ .name = "", .template = node.body.template, .signals = &.{}, .components = &.{}, .registers = 0, .locals = 0, .blocks = &.{} },
            .slot_edges = &.{},
            .custom = if (node.custom) |custom| .{ .arguments = &.{}, .parameters = &.{}, .tags = &.{}, .ordered = try arena.dupe(u32, custom.ordered) } else null,
        };
    }
    return copies;
}

/// Per node, its edges' labels, copied out of the executor's scratch.
fn edgeLabels(arena: std.mem.Allocator, nodes: []const execute.Node) error{OutOfMemory}![]const []const []const u8 {
    const table = try arena.alloc([]const []const u8, nodes.len);
    for (table, nodes) |*labels, node| {
        const copies = try arena.alloc([]const u8, node.edges.len);
        for (copies, node.edges) |*copy, edge| copy.* = try arena.dupe(u8, edge.label);
        labels.* = copies;
    }
    return table;
}

/// Per node, its locals' names, copied out of the executor's scratch.
fn localNames(arena: std.mem.Allocator, nodes: []const execute.Node) error{OutOfMemory}![]const []const []const u8 {
    const table = try arena.alloc([]const []const u8, nodes.len);
    for (table, nodes) |*names, node| {
        const copies = try arena.alloc([]const u8, node.locals.len);
        for (copies, node.locals) |*copy, local| copy.* = try arena.dupe(u8, local.name);
        names.* = copies;
    }
    return table;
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
