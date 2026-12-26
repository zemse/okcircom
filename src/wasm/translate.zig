//! `translate_code` (intermediate_representation/translate.rs) for one template instance, walking okcircom's
//! syntax tree of the template body with what circom's passes would have done to it first: `apply_unused`
//! and `apply_computed` from the instance's execution analysis, `component_preprocess` (component
//! declarations and assignments dropped) and the `sugar_cleaner` splits the v1 subset needs (initialization
//! blocks flattened, variable arrays zeroed cell by cell). Anything else fails as `error.Unsupported` with a
//! reason, so a circuit is generated exactly or not at all.
const std = @import("std");
const api = @import("api");
const ir = @import("ir.zig");
const functions = @import("functions.zig");
const lengths = @import("lengths.zig");
const decimal = @import("output").decimal;

const Inst = ir.Inst;
const Data = @FieldType(api.Node, "data");

pub const Error = error{ OutOfMemory, Unsupported };

/// `ValuePOS` of execution_data/analysis.rs.
pub const Computed = union(enum) { top, value: u256 };

/// Multiplicative hashing of a node index, far cheaper than Wyhash for the lookup every evaluated expression
/// makes; nothing iterates the maps keyed so.
pub const NodeContext = struct {
    pub fn hash(_: NodeContext, key: api.NodeId) u64 {
        return @as(u64, @backingInt(key)) *% 0x9E3779B97F4A7C15;
    }

    pub fn eql(_: NodeContext, a: api.NodeId, b: api.NodeId) bool {
        return a == b;
    }
};

pub fn NodeMap(comptime V: type) type {
    return std.HashMapUnmanaged(api.NodeId, V, NodeContext, std.hash_map.default_max_load_percentage);
}

pub const Analysis = struct {
    reached: NodeMap(void) = .empty,
    computed: NodeMap(Computed) = .empty,
    /// The numbers a node `computed` joins to top took, null once one was no number or they grew past
    /// `max_seen`: what a call of a function whose lengths vary runs over (B64c).
    seen: NodeMap(?[]const u256) = .empty,

    pub const max_seen = 16;

    /// Adds the value `computed` saw for `id`, `old` its entry before.
    pub fn see(self: *Analysis, arena: std.mem.Allocator, id: api.NodeId, old: Computed, new: Computed) error{OutOfMemory}!void {
        const first = switch (old) {
            .top => {
                const entry = self.seen.getPtr(id) orelse return;
                const list = entry.* orelse return;
                const value = switch (new) {
                    .top => {
                        entry.* = null;
                        return;
                    },
                    .value => |v| v,
                };
                if (std.mem.indexOfScalar(u256, list, value) != null) return;
                entry.* = if (list.len >= max_seen) null else try std.mem.concat(arena, u256, &.{ list, &.{value} });
                return;
            },
            .value => |v| v,
        };
        const value = switch (new) {
            .top => return self.seen.put(arena, id, null),
            .value => |v| v,
        };
        if (value != first) try self.seen.put(arena, id, try arena.dupe(u256, &.{ first, value }));
    }

    pub fn known(self: *const Analysis, id: api.NodeId) ?u256 {
        const entry = self.computed.get(id) orelse return null;
        return switch (entry) {
            .top => null,
            .value => |v| v,
        };
    }

    pub fn isReached(self: *const Analysis, id: api.NodeId) bool {
        return self.reached.contains(id);
    }
};

/// The `string_table` of `log` strings, in first-insertion order.
pub const Strings = struct {
    list: std.ArrayList([]const u8) = .empty,
    lookup: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn insert(self: *Strings, arena: std.mem.Allocator, source_text: []const u8) Error!usize {
        const text = try arena.dupe(u8, source_text);
        if (self.lookup.get(text)) |id| return id;
        const id = self.list.items.len;
        try self.list.append(arena, text);
        try self.lookup.put(arena, text, id);
        return id;
    }
};

/// `ConstantTracker<String>`: decimal constants in first-insertion order. `{d}` is one to one, so the
/// lookup by value finds what a lookup by text would.
pub const Tracker = struct {
    list: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(u256) = .empty,
    lookup: std.AutoHashMapUnmanaged(u256, usize) = .empty,

    pub fn insert(self: *Tracker, arena: std.mem.Allocator, value: u256) Error!usize {
        const entry = try self.lookup.getOrPut(arena, value);
        if (entry.found_existing) return entry.value_ptr.*;
        const id = self.list.items.len;
        const text = try arena.alloc(u8, decimal.length(value));
        decimal.write(text, value);
        try self.list.append(arena, text);
        try self.values.append(arena, value);
        entry.value_ptr.* = id;
        return id;
    }
};

/// The producers' Montgomery form of a residue, `n * 2^b mod p` with `b` the prime's bits rounded up to whole
/// 64-bit limbs: one Montgomery product (CIOS over the prime's limbs) by `2^2b mod p`.
pub const Montgomery = struct {
    modulus: u256,
    p: [4]u64,
    limbs: usize,
    /// `-p^-1 mod 2^64`.
    inverse: u64,
    r2: u256,

    pub fn init(prime: u256) Montgomery {
        const limbs = (256 - @as(usize, @clz(prime)) + 63) / 64;
        const r1: u256 = @intCast((@as(u512, 1) << @intCast(64 * limbs)) % prime);
        const p: [4]u64 = @bitCast(prime);
        // An odd number is its own inverse mod 8; each Newton step doubles the correct low bits, 3 to 96.
        var inverse: u64 = p[0];
        for (0..5) |_| inverse *%= 2 -% p[0] *% inverse;
        return .{ .modulus = prime, .p = p, .limbs = limbs, .inverse = 0 -% inverse, .r2 = @intCast(@as(u512, r1) * r1 % prime) };
    }

    /// `n * 2^b mod p` for `n < p`.
    pub fn of(self: Montgomery, n: u256) u256 {
        return self.product(n, self.r2);
    }

    fn product(self: Montgomery, a: u256, b: u256) u256 {
        const s = self.limbs;
        const x: [4]u64 = @bitCast(a);
        const y: [4]u64 = @bitCast(b);
        var t: [6]u64 = @splat(0);
        for (0..s) |i| {
            var carry: u64 = 0;
            for (0..s) |j| {
                const v = @as(u128, x[j]) * y[i] + t[j] + carry;
                t[j] = @truncate(v);
                carry = @truncate(v >> 64);
            }
            var v = @as(u128, t[s]) + carry;
            t[s] = @truncate(v);
            t[s + 1] = @truncate(v >> 64);
            const m = t[0] *% self.inverse;
            v = @as(u128, m) * self.p[0] + t[0];
            carry = @truncate(v >> 64);
            for (1..s) |j| {
                v = @as(u128, m) * self.p[j] + t[j] + carry;
                t[j - 1] = @truncate(v);
                carry = @truncate(v >> 64);
            }
            v = @as(u128, t[s]) + carry;
            t[s - 1] = @truncate(v);
            t[s] = t[s + 1] + @as(u64, @truncate(v >> 64));
        }
        var result: u256 = 0;
        for (0..s) |j| result |= @as(u256, t[j]) << @intCast(64 * j);
        if (t[s] == 0 and result < self.modulus) return result;
        // The difference is below the modulus, so it is exact in the low `s` limbs.
        const mask: u256 = if (s == 4) std.math.maxInt(u256) else (@as(u256, 1) << @intCast(64 * s)) - 1;
        return (result -% self.modulus) & mask;
    }
};

pub const Kind = enum { input, output, intermediate };

/// A `Wire` of an instance, in wire order: a `TBus` has its bus instance, `dims` its array lengths and
/// `size` every cell.
pub const Wire = struct { name: []const u8, kind: Kind, dims: []const usize, local_id: usize, size: usize, bus: ?usize = null };

/// A `FieldInfo` of a bus instance: `size` is the whole field's, `element` one element's (a field of no
/// elements keeps it, where the reference divides by zero), `offset` its first cell in the bus.
pub const Field = struct { name: []const u8, dims: []const usize, size: usize, element: usize, offset: usize, bus: ?usize };

/// A `BusInstance`: its fields in declaration order, a field's position its `field_id`.
pub const Bus = struct { fields: []const Field, size: usize };

/// One instance as the code needs to see its subcomponents.
pub const Child = struct { header: []const u8, template: []const u8, wires: []const Wire, inputs: usize };

pub const Component = struct {
    name: []const u8,
    dims: []const usize,
    /// The child instance of every created cell, or null for a mixed array.
    instance: ?usize,
    /// The cluster's creation, for a used component.
    create: ?Inst.Create,
    /// A mixed array: its instances, its template's name and one creation per created cell, with `cmp`
    /// the cell's offset from the array's first slot.
    instances: []const usize = &.{},
    template: []const u8 = "",
    mixed: []const Inst.Create = &.{},
    /// Declared for an anonymous call (`is_anonymous`).
    anonymous: bool = false,
    /// `uniform_parallel_value` of the component's cells.
    parallel: ?bool = false,
};

pub const Parameter = struct { name: []const u8, dims: []const usize, values: []const u256 };

pub const Input = struct {
    program: api.Program,
    body: api.NodeId,
    /// In name order (circom's `BTreeMap` of parameter instances).
    parameters: []const Parameter,
    wires: []const Wire,
    /// Used components, in declaration order.
    components: []const Component,
    children: []const Child,
    /// The bus instances so far, by bus ID.
    buses: []const Bus = &.{},
    analysis: *const Analysis,
    message_id: usize,
    no_init: bool,
};

pub const Output = struct { code: []*Inst, var_stack_depth: usize, expression_depth: usize };

const Symbol = struct {
    name: []const u8,
    kind: enum { variable, signal, component },
    address: usize,
    dims: []const usize,
    size: usize,
    component: usize = 0,
    bus: ?usize = null,
    /// An output signal of the template.
    output: bool = false,
    /// Bit k: dimension k of a function variable differs between runs (`functions.Lengths`).
    varying: u64 = 0,
    /// The `line` and `message_id` of the symbol's access instruction.
    origin: ir.Origin = .{},
};

const call_in_computation = "a call kept as an operand";

pub const Translator = struct {
    arena: std.mem.Allocator,
    input: Input,
    tracker: *Tracker,
    strings: *Strings,
    functions: *functions.Functions,
    /// A function body: no execution analysis, nothing dropped or folded.
    function_mode: bool = false,
    /// The runs of the function instance being translated, when its lengths vary between runs (B64c).
    record: ?*const functions.Record = null,
    /// The instance each call of a function whose lengths vary resolves to, by call (B64c).
    varying_calls: std.AutoHashMapUnmanaged(api.NodeId, usize) = .empty,
    /// Calls `sugar_cleaner` moves into a fresh variable before their statement, by node.
    auto: std.AutoHashMapUnmanaged(api.NodeId, usize) = .empty,
    /// Nested array literals by the shape their enclosing literal gives them (type inference's concrete
    /// dimensions), which `extend_array` pads them to.
    literal_dims: std.AutoHashMapUnmanaged(api.NodeId, []const usize) = .empty,
    /// The fresh variables holding the zero rows a short literal of arrays is padded with, and the one
    /// holding the level below a row, by literal.
    pad_rows: std.AutoHashMapUnmanaged(struct { literal: api.NodeId, index: usize }, usize) = .empty,
    pad_levels: std.AutoHashMapUnmanaged(api.NodeId, struct { address: usize, dims: []const usize }) = .empty,
    /// The declaration being translated gets its value from a later substitution of its own statement.
    valued: bool = false,
    /// Branches and loop bodies whose extensions went before their `if` or `while`.
    hoisted: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// `inside_mixed_component`: extending the indexes of an access to a mixed component array.
    inside_mixed: bool = false,
    /// Set with `error.Unsupported`.
    reason: *[]const u8,
    symbols: std.ArrayList(Symbol) = .empty,
    /// Each indexed symbol name's innermost position; `declare` indexes once more than 32 symbols are not.
    latest: std.StringHashMapUnmanaged(u32) = .empty,
    /// One past the position each indexed symbol shadows, zero if none; its length is how many are indexed.
    shadows: std.ArrayList(u32) = .empty,
    var_stack: usize = 0,
    max_var_stack: usize = 0,
    code: std.ArrayList(*Inst) = .empty,
    /// The `line` and `message_id` of the statement or expression being translated.
    origin: ir.Origin = .{},
    line_starts: std.AutoHashMapUnmanaged(api.SourceId, []const u32) = .empty,

    fn unsupported(self: *Translator, why: []const u8) Error {
        self.reason.* = why;
        return error.Unsupported;
    }

    fn node(self: *Translator, id: api.NodeId) Error!api.Node {
        if (id.index() >= self.input.program.nodes.len) return self.unsupported("malformed program");
        return self.input.program.nodes[id.index()];
    }

    fn nameText(self: *Translator, id: api.NameId) []const u8 {
        return self.input.program.names[id.index()];
    }

    /// `FileLibrary::get_line`: the 1-based line of the span's first byte.
    fn line(self: *Translator, span: api.Span) Error!usize {
        const starts = self.line_starts.get(span.source) orelse blk: {
            const source = for (self.input.program.sources) |s| {
                if (s.id == span.source) break s;
            } else return self.unsupported("malformed span");
            var list: std.ArrayList(u32) = .empty;
            try list.append(self.arena, 0);
            for (source.bytes, 0..) |c, i| if (c == '\n') try list.append(self.arena, @intCast(i + 1));
            try self.line_starts.put(self.arena, span.source, list.items);
            break :blk list.items;
        };
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (starts[mid] <= span.start) lo = mid else hi = mid;
        }
        return lo + 1;
    }

    fn reached(self: *Translator, id: api.NodeId) bool {
        return self.function_mode or self.input.analysis.isReached(id);
    }

    fn knownValue(self: *Translator, id: api.NodeId) ?u256 {
        if (self.function_mode) return null;
        // The nodes the sugar lane adds for a loop's counter share the loop's `Meta` in the reference, so
        // its analysis joins their values (0, 1, the counter) and never finds one of them known.
        if (id.index() < self.input.program.nodes.len) {
            const n = self.input.program.nodes[id.index()];
            if ((n.data == .binary or n.data == .literal) and (self.loopSpan(n.span) catch false)) return null;
            if (n.data == .name and isCounter(self.nameText(n.data.name))) return null;
        }
        return self.input.analysis.known(id);
    }

    fn reserveVariable(self: *Translator, size: usize) usize {
        const start = self.var_stack;
        self.var_stack += size;
        self.max_var_stack = @max(self.max_var_stack, self.var_stack);
        return start;
    }

    fn find(self: *Translator, name: []const u8) ?*Symbol {
        var i = self.symbols.items.len;
        while (i > self.shadows.items.len) {
            i -= 1;
            if (std.mem.eql(u8, self.symbols.items[i].name, name)) return &self.symbols.items[i];
        }
        return &self.symbols.items[self.latest.get(name) orelse return null];
    }

    fn declare(self: *Translator, symbol: Symbol) error{OutOfMemory}!void {
        try self.symbols.append(self.arena, symbol);
        if (self.symbols.items.len - self.shadows.items.len <= 32) return;
        try self.shadows.ensureTotalCapacity(self.arena, self.symbols.items.len);
        for (self.symbols.items[self.shadows.items.len..], self.shadows.items.len..) |held, position| {
            const slot = try self.latest.getOrPut(self.arena, held.name);
            self.shadows.appendAssumeCapacity(if (slot.found_existing) slot.value_ptr.* + 1 else 0);
            slot.value_ptr.* = @intCast(position);
        }
    }

    fn truncate(self: *Translator, len: usize) void {
        while (self.shadows.items.len > len) {
            const name = self.symbols.items[self.shadows.items.len - 1].name;
            const shadowed = self.shadows.pop().?;
            if (shadowed == 0) _ = self.latest.remove(name) else self.latest.getPtr(name).?.* = shadowed - 1;
        }
        self.symbols.shrinkRetainingCapacity(len);
    }

    /// The line of `span` in this template or function.
    fn here(self: *Translator, span: api.Span) Error!ir.Origin {
        return .{ .line = try self.line(span), .message_id = self.input.message_id };
    }

    fn u32Value(self: *Translator, value: usize) Error!*Inst {
        return self.u32At(self.origin, value);
    }

    fn u32At(self: *Translator, origin: ir.Origin, value: usize) Error!*Inst {
        return ir.new(self.arena, .{ .value = .{ .parse_as = .u32, .value = value, .line = origin.line, .message_id = origin.message_id } });
    }

    fn bigValue(self: *Translator, value: u256) Error!*Inst {
        return self.bigAt(self.origin, value);
    }

    fn bigAt(self: *Translator, origin: ir.Origin, value: u256) Error!*Inst {
        return ir.new(self.arena, .{ .value = .{ .parse_as = .bigint, .value = try self.tracker.insert(self.arena, value), .line = origin.line, .message_id = origin.message_id } });
    }

    fn compute(self: *Translator, op: ir.Op, stack: []const *Inst) Error!*Inst {
        return self.computeAt(self.origin, op, stack);
    }

    fn computeAt(self: *Translator, origin: ir.Origin, op: ir.Op, stack: []const *Inst) Error!*Inst {
        return ir.new(self.arena, .{ .compute = .{ .op = op, .line = origin.line, .message_id = origin.message_id, .stack = try self.arena.dupe(*Inst, stack) } });
    }

    /// A field operation of the expression at `span`, with its line.
    fn lineCompute(self: *Translator, op: ir.Op, stack: []const *Inst, span: api.Span) Error!*Inst {
        return self.computeAt(try self.here(span), op, stack);
    }

    fn loadBucket(self: *Translator, address: ir.Address, location: *Inst, size: usize) Error!*Inst {
        return ir.new(self.arena, .{ .load = .{ .address = address, .location = location, .size = size, .line = self.origin.line, .message_id = self.origin.message_id } });
    }

    fn loadProcessed(self: *Translator, processed: Processed) Error!*Inst {
        const load = try self.loadBucket(processed.address, processed.location, processed.length);
        load.load.multiple = processed.multiple;
        return load;
    }

    pub fn run(self: *Translator) Error!Output {
        // `initialize_components`, `initialize_signals`, `initialize_constants`: components and signals
        // take their own stacks, template arguments the first variables, stored in name order.
        var component_address: usize = 0;
        for (self.input.components, 0..) |component, index| {
            try self.declare(.{ .name = component.name, .kind = .component, .address = component_address, .dims = component.dims, .size = product(component.dims), .component = index, .origin = .{ .message_id = self.input.message_id } });
            component_address += product(component.dims);
        }
        var signal_address: usize = 0;
        for (self.input.wires) |wire| {
            try self.declare(.{ .name = wire.name, .kind = .signal, .address = signal_address, .dims = wire.dims, .size = wire.size, .bus = wire.bus, .output = wire.kind == .output, .origin = .{ .message_id = self.input.message_id } });
            signal_address += wire.size;
        }
        for (self.input.parameters) |parameter| {
            const size = product(parameter.dims);
            const address = self.reserveVariable(size);
            try self.declare(.{ .name = parameter.name, .kind = .variable, .address = address, .dims = parameter.dims, .size = size });
            for (parameter.values, 0..) |value, index| {
                const src_cid = try self.tracker.insert(self.arena, value);
                // `initialize_constants`: every bucket has line 0 and message 0.
                const location = try self.computeAt(.{}, .add_address, &.{ try self.u32At(.{}, address), try self.u32At(.{}, index) });
                const src = try ir.new(self.arena, .{ .value = .{ .parse_as = .bigint, .value = src_cid } });
                try self.code.append(self.arena, try ir.new(self.arena, .{ .store = .{ .line = 0, .message_id = 0, .address = .variable, .location = location, .size = 1, .src_size = 1, .src = src } }));
            }
        }
        // `create_components`: one bucket per uniform cluster.
        for (self.input.components) |component| {
            const address = self.find(component.name).?.address;
            for (component.mixed) |cell| {
                var create = cell;
                const origin: ir.Origin = .{ .message_id = self.input.message_id };
                create.cmp = try self.computeAt(origin, .add_address, &.{ try self.u32At(origin, address), try self.u32At(origin, cell.signal_offset_jump) });
                create.signal_offset_jump = 0;
                try self.code.append(self.arena, try ir.new(self.arena, .{ .create = create }));
            }
            var create = component.create orelse continue;
            create.cmp = try self.u32At(.{ .message_id = self.input.message_id }, address);
            try self.code.append(self.arena, try ir.new(self.arena, .{ .create = create }));
        }
        const body = try self.node(self.input.body);
        if (body.data != .block) return self.unsupported("malformed template body");

        try self.block(body.data.block, &self.code);
        const code = self.code.items;
        try ir.inputsInfo(self.arena, code);
        ir.reduceList(code);
        const depth = ir.buildList(code, 0) catch return self.unsupported(call_in_computation);
        return .{ .code = code, .var_stack_depth = self.max_var_stack, .expression_depth = depth };
    }

    /// `translate_code` of a function instance: parameters take the first variables.
    pub fn runFunction(self: *Translator, instance: functions.Instance) Error!Output {
        self.function_mode = true;
        const expanded = self.functions.expand(self.arena, self.input.program, instance.node, self.input.no_init) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return self.unsupported(functions.refusal(e, "a function constant that expands without end")),
        };
        self.input.body = expanded.body;
        self.input.program.nodes = expanded.nodes;
        self.record = instance.record;
        for (instance.params) |p| {
            const size = product(p.dims);
            const address = self.reserveVariable(size);
            try self.declare(.{ .name = p.name, .kind = .variable, .address = address, .dims = p.dims, .size = size });
        }
        const body = try self.node(self.input.body);
        if (body.data != .block) return self.unsupported("malformed function body");
        try self.block(body.data.block, &self.code);
        const code = self.code.items;
        ir.reduceList(code);
        const depth = ir.buildList(code, 0) catch return self.unsupported(call_in_computation);
        return .{ .code = code, .var_stack_depth = self.max_var_stack, .expression_depth = depth };
    }

    // ---------------------------------------------------------------- apply_unused

    /// `clean_dead_code`'s result: whether the statement is empty once cleaned.
    fn empty(self: *Translator, id: api.NodeId) Error!bool {
        if (self.function_mode) return false;
        const n = try self.node(id);
        switch (n.data) {
            .block => |items| {
                for (items) |item| {
                    if (self.reached(item) and !try self.empty(item)) return false;
                }
                return true;
            },
            .while_statement => |loop| return self.empty(loop.body),
            .for_statement => return false,
            .if_statement => |branch| {
                if (!try self.empty(branch.yes)) return false;
                if (branch.no) |no| return self.empty(no);
                return true;
            },
            else => return false,
        }
    }

    /// `For` is `Block[init, While(cond, Block[body, step])]`: the loop is dropped when `[body, step]`
    /// cleans to nothing.
    fn forLoopEmpty(self: *Translator, body: api.NodeId, step: api.NodeId) Error!bool {
        if (self.function_mode) return false;
        if (self.reached(body) and !try self.empty(body)) return false;
        return !self.reached(step);
    }

    // ---------------------------------------------------------------- statements

    fn block(self: *Translator, items: []const api.NodeId, out: *std.ArrayList(*Inst)) Error!void {
        const saved_vars = self.var_stack;
        const saved_symbols = self.symbols.items.len;
        for (items, 0..) |item, position| {
            if (!self.reached(item)) continue;
            if (try self.empty(item)) continue;
            self.valued = try self.valuedLater(items, position);
            try self.statement(item, out);
        }
        self.truncate(saved_symbols);
        self.var_stack = saved_vars;
    }

    /// Whether the declaration at `position` is one of a statement that gives it a value in a separate
    /// substitution (a tuple declaration with a value, a variable assigned an anonymous component): the
    /// parser then adds no zero store for a scalar (`split_declaration_into_single_nodes*`).
    fn valuedLater(self: *Translator, items: []const api.NodeId, position: usize) Error!bool {
        const first = try self.node(items[position]);
        if (first.data != .declaration) return false;
        for (items[position + 1 ..]) |next| {
            const n = try self.node(next);
            if (!std.meta.eql(n.span, first.span)) return false;
            if (n.data != .declaration) return true;
        }
        return false;
    }

    /// A branch or loop body: a block keeps its scope, any other statement runs as its own, reached or not
    /// (`clean_dead_code` only drops the unreached statements of a block).
    fn bodyOf(self: *Translator, id: api.NodeId) Error![]*Inst {
        var out: std.ArrayList(*Inst) = .empty;
        const n = try self.node(id);
        if (n.data == .block) {
            try self.block(n.data.block, &out);
        } else {
            try self.statement(id, &out);
        }
        return out.items;
    }

    fn statement(self: *Translator, id: api.NodeId, out: *std.ArrayList(*Inst)) Error!void {
        const n = try self.node(id);
        const saved = self.origin;
        defer self.origin = saved;
        self.origin = try self.here(n.span);
        try self.produceVcf(id);
        try self.extract(id, out);
        switch (n.data) {
            .block => |items| try self.block(items, out),
            .initialization => |items| for (items, 0..) |item, position| {
                self.valued = try self.valuedLater(items, position);
                try self.statement(item, out);
            },
            .declaration => |d| try self.declaration(id, d, n.span, out),
            .assignment => |a| {
                // `_ <== value` is an `UnderscoreSubstitution`: no function instance, no code. Only templates
                // have them removed (`component_preprocess`); in a function, where type inference panics in
                // the reference, okcircom drops it the same way.
                if ((try self.node(a.target)).data == .underscore) return;
                // `component_preprocess` drops tag assignments; reads of tags are constants.
                if (try self.isTagTarget(a.target)) return;
                if (try self.isComponentTarget(a.target)) {
                    // `produce_vcf` sees the template call before `component_preprocess` drops it.
                    try self.discover(a.value);
                    return;
                }
                try self.substitution(a.target, a.value, n.span, out);
            },
            .constraint => |c| try self.constraintEquality(c.left, c.right, n.span, out),
            .if_statement => |branch| {
                if (self.knownValue(branch.condition)) |value| {
                    // `apply_unused` keeps the branch taken, as a statement of its own.
                    const taken = if (value != 0) branch.yes else branch.no orelse return;
                    const items = try self.bodyOf(taken);
                    try out.appendSlice(self.arena, items);
                    return;
                }
                const cond = try self.expression(branch.condition);
                const yes = try self.bodyOf(branch.yes);
                const no: []*Inst = if (branch.no) |no| try self.bodyOf(no) else &.{};
                try out.append(self.arena, try ir.new(self.arena, .{ .branch = .{ .cond = cond, .yes = yes, .no = no, .line = try self.line(n.span), .message_id = self.input.message_id } }));
            },
            .for_statement => |loop| {
                const saved_vars = self.var_stack;
                const saved_symbols = self.symbols.items.len;
                if (self.reached(loop.initializer)) try self.statement(loop.initializer, out);
                if (!try self.forLoopEmpty(loop.body, loop.step)) {
                    try self.discover(loop.condition);
                    var pending: std.ArrayList(Pending) = .empty;
                    try self.extendFiltered(loop.condition, &pending);
                    try self.emitPending(pending.items, out);
                    const cond = try self.expression(loop.condition);
                    var items: std.ArrayList(*Inst) = .empty;
                    const inner_vars = self.var_stack;
                    const inner_symbols = self.symbols.items.len;
                    // A body creating anonymous components is `[body, counter increment]` under the loop's own
                    // span; the reference wraps the `while` body `[body, step]`, so the step comes between.
                    const body = try self.node(loop.body);
                    if (body.data == .block and body.data.block.len == 2 and body.span.start == n.span.start and body.span.end == n.span.end) {
                        const wrapped = body.data.block;
                        if (self.reached(wrapped[0]) and !try self.empty(wrapped[0])) try self.statement(wrapped[0], &items);
                        if (self.reached(loop.step)) try self.statement(loop.step, &items);
                        if (self.reached(wrapped[1])) try self.statement(wrapped[1], &items);
                    } else {
                        if (self.reached(loop.body) and !try self.empty(loop.body)) try self.statement(loop.body, &items);
                        if (self.reached(loop.step)) try self.statement(loop.step, &items);
                    }
                    self.truncate(inner_symbols);
                    self.var_stack = inner_vars;
                    try out.append(self.arena, try ir.new(self.arena, .{ .loop = .{ .line = try self.line(n.span), .message_id = self.input.message_id, .cond = cond, .body = items.items } }));
                }
                self.truncate(saved_symbols);
                self.var_stack = saved_vars;
            },
            .return_statement => |value| {
                const v = value orelse return self.unsupported("a return without a value");
                const line_no = try self.line(n.span);
                const vn = try self.node(v);
                if (vn.data == .call) {
                    // `map_returns`: the call goes into a fresh variable, which is returned.
                    const dims = try self.typeOf(v);
                    const size = product(dims);
                    const address = self.reserveVariable(size);
                    const location = try self.u32Value(address);
                    try out.append(self.arena, try self.callBucket(v, .{ .address = .variable, .location = location, .size = size }, line_no));
                    const load = try self.loadBucket(.variable, try self.u32Value(address), 1);
                    try out.append(self.arena, try ir.new(self.arena, .{ .@"return" = .{ .size = size, .value = load, .line = line_no, .message_id = self.input.message_id } }));
                    return;
                }
                if (vn.data == .array_literal or vn.data == .conditional) {
                    const dims = try self.typeOf(v);
                    const size = product(dims);
                    const address = self.reserveVariable(size);
                    try self.storeValue(.{ .auto = .{ .address = address, .dims = dims } }, v, n.span, out);
                    const load = try self.loadBucket(.variable, try self.u32Value(address), 1);
                    try out.append(self.arena, try ir.new(self.arena, .{ .@"return" = .{ .size = size, .value = load, .line = line_no, .message_id = self.input.message_id } }));
                    return;
                }
                const size = (try self.expressionSize(v)).size;
                const value_inst = try self.expression(v);
                try out.append(self.arena, try ir.new(self.arena, .{ .@"return" = .{ .size = size, .value = value_inst, .line = line_no, .message_id = self.input.message_id } }));
            },
            .assert_statement => |argument| {
                const line_no = try self.line(n.span);
                const evaluate = try self.expression(argument);
                try out.append(self.arena, try ir.new(self.arena, .{ .assert = .{ .line = line_no, .message_id = self.input.message_id, .evaluate = evaluate } }));
            },
            .log_statement => |arguments| {
                var args: std.ArrayList(Inst.LogArg) = .empty;
                for (arguments) |argument| {
                    const item = try self.node(argument);
                    if (item.data == .string) {
                        const source = for (self.input.program.sources) |s| {
                            if (s.id == item.data.string.source) break s;
                        } else return self.unsupported("malformed span");
                        const text = item.data.string.bytes(source) catch return self.unsupported("malformed span");
                        if (text.len < 2) return self.unsupported("malformed string");
                        // `split_string`: 230-byte pieces, none for an empty string.
                        var rest = text[1 .. text.len - 1];
                        while (rest.len > 0) {
                            const piece = rest[0..@min(230, rest.len)];
                            rest = rest[piece.len..];
                            try args.append(self.arena, .{ .string = try self.strings.insert(self.arena, piece) });
                        }
                    } else {
                        try args.append(self.arena, .{ .exp = try self.expression(argument) });
                    }
                }
                try out.append(self.arena, try ir.new(self.arena, .{ .log = .{ .args = args.items, .line = try self.line(n.span), .message_id = self.input.message_id } }));
            },
            .while_statement => |loop| {
                const cond = try self.expression(loop.condition);
                const items = try self.bodyOf(loop.body);
                try out.append(self.arena, try ir.new(self.arena, .{ .loop = .{ .line = try self.line(n.span), .message_id = self.input.message_id, .cond = cond, .body = items } }));
            },
            else => return self.unsupported("a statement outside the v1 wasm subset"),
        }
    }

    fn declaration(self: *Translator, id: api.NodeId, d: @FieldType(Data, "declaration"), span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        const valued = self.valued;
        self.valued = false;
        switch (d.kind) {
            .component => {
                if (d.initializer) |value| try self.discover(value);
                return;
            },
            .signal_input, .signal_output, .signal_internal => {
                if (d.initializer) |value| {
                    try self.extractValue(value, out);
                    try self.storeTo(.{ .name = d.name, .indexes = &.{} }, value, span, out);
                }
                return;
            },
            .variable => {},
        }
        var dims: std.ArrayList(usize) = .empty;
        var varying: u64 = 0;
        if (self.function_mode) {
            const found = self.functionLengths(id, d.dimensions) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| return self.unsupported(functions.refusal(e, "a function variable dimension that is not constant")),
            };
            try dims.appendSlice(self.arena, found.dims);
            varying = found.varying;
        } else for (d.dimensions) |dim| {
            const value = self.knownValue(dim) orelse return self.unsupported("a variable dimension unknown at generation");
            try dims.append(self.arena, std.math.cast(usize, value) orelse return self.unsupported("a huge variable dimension"));
        }
        const size = product(dims.items);
        const address = self.reserveVariable(size);
        try self.declare(.{ .name = self.nameText(d.name), .kind = .variable, .address = address, .dims = dims.items, .size = size, .origin = try self.here(span), .varying = varying });
        // `split_declaration_into_single_nodes`: zero first unless initialized (scalars) or `--no_init`. The
        // counter of a loop creating anonymous components is declared by `build_declaration`, without it.
        if (!self.input.no_init and (d.initializer == null or dims.items.len > 0) and !(valued and dims.items.len == 0) and !try self.loopSpan(span)) {
            const line_no = try self.line(span);
            if (dims.items.len == 0) {
                try self.zeroStore(address, &.{}, null, line_no, out);
            } else if (dims.items.len == 1) {
                for (0..dims.items[0]) |k| try self.zeroStore(address, dims.items, k, line_no, out);
            } else {
                // The nested uniform array of zeros: `sugar_cleaner` moves each inner level into a fresh
                // variable, innermost first, and copies it into every cell of the next level.
                var previous: ?struct { usize, []const usize } = null;
                var level = dims.items.len - 1;
                while (level > 0) : (level -= 1) {
                    const inner = dims.items[level..];
                    const auto_address = self.reserveVariable(product(inner));
                    for (0..inner[0]) |k| try self.levelStore(auto_address, inner, k, previous, line_no, out);
                    previous = .{ auto_address, inner };
                }
                for (0..dims.items[0]) |k| try self.levelStore(address, dims.items, k, previous, line_no, out);
            }
        }
        if (d.initializer) |value| {
            // The initializing substitution follows the zeroing one, its extractions just before it.
            try self.extractValue(value, out);
            try self.storeTo(.{ .name = d.name, .indexes = &.{}, .node = id }, value, span, out);
        }
    }

    /// A function variable's lengths: `handle_function_constants` leaves them constant, except in an instance
    /// whose lengths vary between runs (B64c), laid out at the greatest lengths its runs gave. A declaration
    /// no run reached there has no cells.
    fn functionLengths(self: *Translator, id: api.NodeId, dimensions: []const api.NodeId) functions.Error!functions.Lengths {
        if (self.record) |record| if (record.lengths.get(id)) |found| return found;
        const dims = try self.arena.alloc(usize, dimensions.len);
        for (dimensions, dims) |dim, *length| {
            length.* = functions.dimension(self.functions, self.arena, self.input.program, dim, self.input.no_init) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => if (self.record != null) 0 else return err,
            };
        }
        return .{ .dims = dims, .varying = 0 };
    }

    /// What `count` indexes leave of a function variable whose lengths vary between runs, where a varying
    /// length remains: the shape every run gave the access, whose cells lead the greatest lengths' layout
    /// when only its first length is shorter. Null for any other access, and for one no run reached.
    fn varyingShape(self: *Translator, symbol: Symbol, count: usize, access: ?api.NodeId) Error!?[]const usize {
        if (symbol.varying == 0 or count >= 64 or symbol.varying >> @intCast(count) == 0) return null;
        const record = self.record orelse return null;
        const found = record.shapes.get(access orelse return null) orelse return null;
        const shape = found orelse return self.unsupported("a whole array of a function variable whose length differs between runs");
        const rest = symbol.dims[count..];
        if (shape.len != rest.len or (rest.len > 0 and !std.mem.eql(usize, shape[1..], rest[1..]))) return self.unsupported("a whole array of a function variable shorter than its layout in an inner length");
        return shape;
    }

    /// Whether a span is a loop statement's, which the sugar lane gives the statements it adds for the
    /// loop's anonymous components.
    fn loopSpan(self: *Translator, span: api.Span) Error!bool {
        const source = for (self.input.program.sources) |s| {
            if (s.id == span.source) break s;
        } else return self.unsupported("malformed span");
        if (span.start > source.bytes.len) return self.unsupported("malformed span");
        const text = source.bytes[span.start..];
        for ([_][]const u8{ "for", "while" }) |keyword| {
            if (!std.mem.startsWith(u8, text, keyword)) continue;
            // The keyword, not a name it begins.
            if (text.len == keyword.len) return true;
            const next = text[keyword.len];
            if (!std.ascii.isAlphanumeric(next) and next != '_' and next != '$') return true;
        }
        return false;
    }

    /// `v = 0` or `v[k] = 0` from a variable's zero initialization.
    fn zeroStore(self: *Translator, address: usize, dims: []const usize, index: ?usize, line_no: usize, out: *std.ArrayList(*Inst)) Error!void {
        const size = product(dims);
        var stack: std.ArrayList(*Inst) = .empty;
        var length: usize = size;
        if (index) |k| {
            length /= dims[0];
            try stack.append(self.arena, try self.compute(.mul_address, &.{ try self.u32Value(length), try self.toUsize(try self.bigValue(k)) }));
        }
        try stack.append(self.arena, try self.u32Value(address));
        const location = try self.fold(stack.items);
        const src = try self.bigValue(0);
        try out.append(self.arena, try ir.new(self.arena, .{ .store = .{ .line = line_no, .message_id = self.input.message_id, .address = .variable, .location = location, .size = length, .src_size = 1, .src = src } }));
    }

    /// `v[k] = inner` for one level of a nested zero array: zero at the innermost level, else a copy of the
    /// next inner level's variable.
    fn levelStore(self: *Translator, address: usize, dims: []const usize, k: usize, inner: ?struct { usize, []const usize }, line_no: usize, out: *std.ArrayList(*Inst)) Error!void {
        const level = inner orelse return self.zeroStore(address, dims, k, line_no, out);
        const length = product(dims) / dims[0];
        const index = try self.toUsize(try self.bigValue(k));
        const location = try self.fold(&.{ try self.compute(.mul_address, &.{ try self.u32Value(length), index }), try self.u32Value(address) });
        const src = try self.loadBucket(.variable, try self.u32Value(level[0]), 1);
        try out.append(self.arena, try ir.new(self.arena, .{ .store = .{ .line = line_no, .message_id = self.input.message_id, .address = .variable, .location = location, .size = length, .src_size = product(level[1]), .src = src } }));
    }

    /// A store to a tag of one of the template's own signals or buses.
    fn isTagTarget(self: *Translator, target: api.NodeId) Error!bool {
        if ((try self.node(target)).data != .member) return false;
        const access = try self.accessOf(target);
        const symbol = self.find(self.nameText(access.name)) orelse return false;
        if (symbol.kind != .signal) return false;
        return (try self.walk(.{ .dims = symbol.dims, .size = symbol.size, .bus = symbol.bus }, access.indexes.len, access.members, 0)).tag;
    }

    fn isComponentTarget(self: *Translator, target: api.NodeId) Error!bool {
        const access = try self.accessOf(target);
        const symbol = self.find(self.nameText(access.name)) orelse return self.unsupported("an unknown symbol");
        return symbol.kind == .component and access.members.len == 0;
    }

    // ---------------------------------------------------------------- accesses

    const Member = struct { name: api.NameId, indexes: []const api.NodeId };

    const Access = struct {
        name: api.NameId,
        /// Indexes before the first member (or all of them without one).
        indexes: []const api.NodeId,
        /// A component's signal, then bus fields (or a tag), each with the indexes after it.
        members: []const Member = &.{},
        /// The access node, or the declaration a variable's initializer stores through.
        node: ?api.NodeId = null,
    };

    fn accessOf(self: *Translator, id: api.NodeId) Error!Access {
        const Step = union(enum) { index: api.NodeId, member: api.NameId };
        var steps: std.ArrayList(Step) = .empty;
        var current = id;
        const name = while (true) {
            const n = try self.node(current);
            switch (n.data) {
                .name => |name| break name,
                .index => |ix| {
                    try steps.append(self.arena, .{ .index = ix.index });
                    current = ix.base;
                },
                .member => |m| {
                    try steps.append(self.arena, .{ .member = m.name });
                    current = m.base;
                },
                else => return self.unsupported("an access outside the v1 wasm subset"),
            }
        };
        std.mem.reverse(Step, steps.items);
        var first: ?[]const api.NodeId = null;
        var members: std.ArrayList(Member) = .empty;
        var indexes: std.ArrayList(api.NodeId) = .empty;
        var member: api.NameId = undefined;
        for (steps.items) |step| switch (step) {
            .index => |index| try indexes.append(self.arena, index),
            .member => |next| {
                if (first == null) first = indexes.items else try members.append(self.arena, .{ .name = member, .indexes = indexes.items });
                indexes = .empty;
                member = next;
            },
        };
        if (first == null) return .{ .name = name, .indexes = indexes.items, .node = id };
        try members.append(self.arena, .{ .name = member, .indexes = indexes.items });
        return .{ .name = name, .indexes = first.?, .members = members.items, .node = id };
    }

    /// The lengths, cells and bus instance of a wire, a bus field or what indexing leaves of one.
    const Shape = struct { dims: []const usize, size: usize, bus: ?usize };

    /// `BusAccessInfo`: a field read of a bus.
    const BusAccess = struct { offset: usize, field_id: usize, size: usize, dims: []const usize };

    const Walked = struct {
        /// What every index and field leaves.
        rest: Shape,
        accesses: []const BusAccess,
        /// The last member is no field: a tag.
        tag: bool = false,
    };

    fn indexed(self: *Translator, shape: Shape, count: usize) Error!Shape {
        if (count > shape.dims.len) return self.unsupported("too many indexes");
        var size = shape.size;
        for (shape.dims[0..count]) |length| {
            if (length == 0) return self.unsupported("an index into an empty array");
            size /= length;
        }
        return .{ .dims = shape.dims[count..], .size = size, .bus = shape.bus };
    }

    /// The bus fields `members` read from a wire of shape `start` indexed `first` times, each indexed by its
    /// own indexes and the last by `extra` more (`ProcessedSymbol::new`).
    fn walk(self: *Translator, start: Shape, first: usize, members: []const Member, extra: usize) Error!Walked {
        var current = try self.indexed(start, first);
        var accesses: std.ArrayList(BusAccess) = .empty;
        var partial = false;
        for (members, 0..) |member, k| {
            const text = self.nameText(member.name);
            const field_id: ?usize = if (current.bus) |bus| for (self.input.buses[bus].fields, 0..) |field, position| {
                if (std.mem.eql(u8, field.name, text)) break position;
            } else null else null;
            const id = field_id orelse {
                if (k + 1 != members.len or member.indexes.len != 0) return self.unsupported("a member access on a signal");
                return .{ .rest = current, .accesses = accesses.items, .tag = true };
            };
            // Only a tag is read through a bus array that is not indexed.
            if (current.dims.len != 0) partial = true;
            const field = self.input.buses[current.bus.?].fields[id];
            try accesses.append(self.arena, .{ .offset = field.offset, .field_id = id, .size = field.size, .dims = field.dims });
            current = try self.indexed(.{ .dims = field.dims, .size = field.size, .bus = field.bus }, member.indexes.len);
        }
        if (partial) return self.unsupported("a field of a bus array");
        return .{ .rest = try self.indexed(current, extra), .accesses = accesses.items };
    }

    /// `ProcessedSymbol`: the address type, location and length of an access.
    /// `multiple`: a mixed component signal's `SizeOption::Multiple`, `length` then its number of entries,
    /// and `cmp` the component's slot (`get_variable_size`'s address).
    const Processed = struct { address: ir.Address, location: *Inst, length: usize, output: bool = false, multiple: ir.Sizes = &.{}, cmp: ?*Inst = null };

    fn process(self: *Translator, access: Access) Error!Processed {
        return self.processWith(access, &.{});
    }

    /// `process` with constant indexes after the access's own, as `rhe_array_case` appends them.
    fn processWith(self: *Translator, access: Access, extra: []const usize) Error!Processed {
        const symbol = (self.find(self.nameText(access.name)) orelse return self.unsupported("an unknown symbol")).*;
        // Every index in source order: the constants they add keep the reference's order.
        var groups: std.ArrayList([]const *Inst) = .empty;
        var first: std.ArrayList(*Inst) = .empty;
        for (access.indexes) |index| try first.append(self.arena, try self.expression(index));
        if (access.members.len == 0) for (extra) |k| try first.append(self.arena, try self.bigValue(k));
        if (symbol.kind != .component) try groups.append(self.arena, first.items);
        for (access.members, 0..) |member, position| {
            var group: std.ArrayList(*Inst) = .empty;
            for (member.indexes) |index| try group.append(self.arena, try self.expression(index));
            if (position + 1 == access.members.len) for (extra) |k| try group.append(self.arena, try self.bigValue(k));
            try groups.append(self.arena, group.items);
        }
        if (symbol.kind == .component) {
            if (access.members.len == 0) return self.unsupported("a component used as a value");
            const component = self.input.components[symbol.component];
            const field = self.nameText(access.members[0].name);
            const instances: []const usize = if (component.instance) |instance| &.{instance} else component.instances;
            var found: ?struct { wire: Wire, walked: Walked } = null;
            // The size in each instance. Circom lists them in its `HashSet`'s order, which varies between
            // runs; okcircom lists them by instance.
            const sizes = try self.arena.alloc([2]usize, instances.len);
            var equal = true;
            for (instances, sizes) |instance, *entry| {
                const wire = for (self.input.children[instance].wires) |w| {
                    if (std.mem.eql(u8, w.name, field)) break w;
                } else return self.unsupported("an unknown component signal");
                const walked = try self.walk(.{ .dims = wire.dims, .size = wire.size, .bus = wire.bus }, access.members[0].indexes.len, access.members[1..], extra.len);
                if (walked.tag) return self.unsupported("a tag of a component signal read as a value");
                entry.* = .{ instance, walked.rest.size };
                if (found) |f| {
                    if (f.walked.rest.size != walked.rest.size) equal = false;
                } else found = .{ .wire = wire, .walked = walked };
            }
            std.mem.sort([2]usize, sizes, {}, struct {
                fn less(_: void, x: [2]usize, y: [2]usize) bool {
                    return x[0] < y[0];
                }
            }.less);
            const multiple: ir.Sizes = if (equal) &.{} else sizes;
            const wire = (found orelse return self.unsupported("a mixed component array")).wire;
            const walked = found.?.walked;
            const cmp = try self.fullAddress(symbol.origin, symbol.address, symbol.dims, symbol.size, &.{}, &.{first.items});
            if (component.instance) |instance| {
                // The child's signal addresses come from its own `initialize_signals`.
                const location = try self.fullAddress(.{ .message_id = instance }, wire.local_id, wire.dims, wire.size, walked.accesses, groups.items);
                return .{ .address = .{ .subcmp = .{ .cmp = cmp, .header = self.input.children[instance].header, .name = component.name, .input = wire.kind == .input, .anonymous = component.anonymous, .output = wire.kind == .output, .parallel = component.parallel } }, .location = location, .length = walked.rest.size };
            }
            // A signal of a mixed component array: `LocationRule::Mapped` by the signal's position in its
            // template's first instance, the indexes and bus fields left for the run-time io tables.
            const db = for (self.input.children) |child| {
                if (std.mem.eql(u8, child.template, component.template)) break child;
            } else return self.unsupported("a mixed component array");
            const code = for (db.wires, 0..) |w, k| {
                if (std.mem.eql(u8, w.name, field)) break k;
            } else return self.unsupported("an unknown component signal");
            var accesses: std.ArrayList(Inst.MapAccess) = .empty;
            for (groups.items, 0..) |group, position| {
                if (group.len > 0) {
                    const filtered = try self.arena.alloc(*Inst, group.len);
                    for (filtered, group) |*slot, index| slot.* = try self.toUsize(index);
                    try accesses.append(self.arena, .{ .indexed = .{ .indexes = filtered, .symbol_dim = if (position == 0) wire.dims.len else walked.accesses[position - 1].dims.len } });
                }
                if (position + 1 != groups.items.len) try accesses.append(self.arena, .{ .qualified = walked.accesses[position].field_id });
            }
            const location = try ir.new(self.arena, .{ .mapped = .{ .signal_code = code, .accesses = accesses.items } });
            return .{ .address = .{ .subcmp = .{ .cmp = cmp, .header = "", .name = component.name, .input = db.wires[code].kind == .input, .anonymous = component.anonymous, .output = db.wires[code].kind == .output, .parallel = component.parallel } }, .location = location, .length = if (equal) walked.rest.size else multiple.len, .multiple = multiple, .cmp = cmp };
        }
        const walked = try self.walk(.{ .dims = symbol.dims, .size = symbol.size, .bus = symbol.bus }, access.indexes.len, access.members, extra.len);
        if (walked.tag) return self.unsupported("a tag read as a value");
        const length = if (try self.varyingShape(symbol, access.indexes.len + extra.len, access.node)) |shape| product(shape) else walked.rest.size;
        const location = try self.fullAddress(symbol.origin, symbol.address, symbol.dims, symbol.size, walked.accesses, groups.items);
        return .{ .address = if (symbol.kind == .variable) .variable else .signal, .location = location, .length = length, .output = symbol.output };
    }

    /// `compute_full_address`: the wire's own indexes, then every bus field's offset and indexes.
    /// `origin` is the symbol's access instruction's, which every jump and offset copies.
    fn fullAddress(self: *Translator, origin: ir.Origin, at: usize, dims: []const usize, size: usize, accesses: []const BusAccess, groups: []const []const *Inst) Error!*Inst {
        var stack: std.ArrayList(*Inst) = .empty;
        try self.jumps(&stack, origin, dims, size, groups[0]);
        for (accesses, groups[1..]) |access, group| {
            if (access.offset != 0) try stack.append(self.arena, try self.u32At(origin, access.offset));
            try self.jumps(&stack, origin, access.dims, access.size, group);
        }
        try stack.append(self.arena, try self.u32At(origin, at));
        return self.fold(stack.items);
    }

    fn jumps(self: *Translator, stack: *std.ArrayList(*Inst), origin: ir.Origin, dims: []const usize, size: usize, indexes: []const *Inst) Error!void {
        var linear = size;
        for (indexes, 0..) |index, k| {
            if (k >= dims.len) return self.unsupported("too many indexes");
            if (dims[k] == 0) return self.unsupported("an index into an empty array");
            linear /= dims[k];
            try stack.append(self.arena, try self.computeAt(origin, .mul_address, &.{ try self.u32At(origin, linear), try self.toUsize(index) }));
        }
    }

    /// Each `ADD_ADDRESS` takes the line and message of the instruction it adds last.
    fn fold(self: *Translator, stack: []const *Inst) Error!*Inst {
        const last = stack[stack.len - 1];
        if (stack.len == 1) return last;
        return self.computeAt(ir.originOf(last), .add_address, &.{ try self.fold(stack[0 .. stack.len - 1]), last });
    }

    /// `indexing_instructions_filter` for one index.
    fn toUsize(self: *Translator, index: *Inst) Error!*Inst {
        if (self.usizeCheck(index)[0]) return self.convert(index);
        return self.computeAt(ir.originOf(index), .to_address, &.{index});
    }

    fn usizeCheck(self: *Translator, index: *Inst) [2]bool {
        switch (index.*) {
            .value => |v| switch (v.parse_as) {
                .u32 => return .{ true, v.value < 100 },
                .bigint => {
                    const parsed = std.math.cast(u64, self.tracker.values.items[v.value]) orelse return .{ false, false };
                    return .{ true, parsed < 100 };
                },
            },
            .compute => |c| switch (c.op) {
                .add => return .{ self.usizeAll(c.stack)[0], false },
                .mul => {
                    const all = self.usizeAll(c.stack);
                    return .{ all[0] and all[1], false };
                },
                else => return .{ false, false },
            },
            else => return .{ true, false },
        }
    }

    fn usizeAll(self: *Translator, stack: []const *Inst) [2]bool {
        var all = true;
        var non_small: usize = 0;
        for (stack) |s| {
            const usize_s, const small = self.usizeCheck(s);
            all = all and usize_s;
            if (!small) non_small += 1;
        }
        return .{ all, non_small <= 1 };
    }

    fn convert(self: *Translator, index: *Inst) Error!*Inst {
        switch (index.*) {
            .value => |*v| {
                if (v.parse_as == .bigint) {
                    v.value = @intCast(self.tracker.values.items[v.value]);
                    v.parse_as = .u32;
                }
                return index;
            },
            .compute => |*c| {
                for (c.stack) |*s| s.* = try self.convert(s.*);
                c.op = if (c.op == .add) .add_address else .mul_address;
                return index;
            },
            else => return self.computeAt(ir.originOf(index), .to_address, &.{index}),
        }
    }

    // ---------------------------------------------------------------- substitutions

    fn substitution(self: *Translator, target: api.NodeId, value: api.NodeId, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        const access = try self.accessOf(target);
        try self.storeTo(access, value, span, out);
    }

    const Dest = union(enum) {
        access: struct { access: Access, extra: []const usize = &.{} },
        auto: struct { address: usize, dims: []const usize, extra: []const usize = &.{} },

        fn with(self: Dest, arena: std.mem.Allocator, k: usize) error{OutOfMemory}!Dest {
            switch (self) {
                .access => |a| return .{ .access = .{ .access = a.access, .extra = try std.mem.concat(arena, usize, &.{ a.extra, &.{k} }) } },
                .auto => |a| return .{ .auto = .{ .address = a.address, .dims = a.dims, .extra = try std.mem.concat(arena, usize, &.{ a.extra, &.{k} }) } },
            }
        }
    };

    fn processDest(self: *Translator, dest: Dest) Error!Processed {
        switch (dest) {
            .access => |a| return self.processWith(a.access, a.extra),
            .auto => |a| {
                var indexes: std.ArrayList(*Inst) = .empty;
                for (a.extra) |k| try indexes.append(self.arena, try self.bigValue(k));
                var length = product(a.dims);
                for (0..a.extra.len) |k| length /= a.dims[k];
                return .{ .address = .variable, .location = try self.fullAddress(self.origin, a.address, a.dims, product(a.dims), &.{}, &.{indexes.items}), .length = length };
            },
        }
    }

    fn storeTo(self: *Translator, access: Access, value: api.NodeId, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        return self.storeValue(.{ .access = .{ .access = access } }, value, span, out);
    }

    /// `into_single_substitution`: an array literal stores element by element, an inline switch becomes a
    /// branch with one store in each arm, a call writes its result in place.
    fn storeValue(self: *Translator, target: Dest, value: api.NodeId, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        const value_node = try self.node(value);
        const saved = self.origin;
        defer self.origin = saved;
        self.origin = try self.here(span);
        if (self.knownValue(value) == null and !self.auto.contains(value)) switch (value_node.data) {
            .array_literal => |elements| {
                for (elements, 0..) |element, k| {
                    const e = try self.node(element);
                    if (self.knownValue(element) == null and (e.data == .array_literal or e.data == .conditional) and !self.auto.contains(element)) return self.unsupported("a nested array literal");
                    try self.storeValue(try target.with(self.arena, k), element, span, out);
                }
                // `extend_array`: a nested literal shorter than its shape gets zero elements.
                const dims = try self.typeOf(value);
                if (elements.len < dims[0]) {
                    if (dims.len > 1) {
                        // Each missing row is a fresh variable of zeros `extend_array` filled before.
                        for (elements.len..dims[0]) |k| {
                            const address = self.pad_rows.get(.{ .literal = value, .index = k }) orelse return self.unsupported("a short nested array literal of arrays");
                            const dest = try self.processDest(try target.with(self.arena, k));
                            try out.append(self.arena, try ir.new(self.arena, .{ .store = .{
                                .line = try self.line(span),
                                .message_id = self.input.message_id,
                                .address = dest.address,
                                .location = dest.location,
                                .size = dest.length,
                                .src_size = product(dims[1..]),
                                .src = try self.loadBucket(.variable, try self.u32Value(address), 1),
                                .dest_is_output = dest.output,
                                .multiple = dest.multiple,
                            } }));
                        }
                        return;
                    }
                    for (elements.len..dims[0]) |k| {
                        const dest = try self.processDest(try target.with(self.arena, k));
                        try out.append(self.arena, try ir.new(self.arena, .{ .store = .{
                            .line = try self.line(span),
                            .message_id = self.input.message_id,
                            .address = dest.address,
                            .location = dest.location,
                            .size = dest.length,
                            .src_size = 1,
                            .src = try self.bigValue(0),
                            .dest_is_output = dest.output,
                            .multiple = dest.multiple,
                        } }));
                    }
                }
                return;
            },
            .conditional => |choice| {
                const cond = try self.expression(choice.condition);
                var yes: std.ArrayList(*Inst) = .empty;
                try self.storeValue(target, choice.yes, span, &yes);
                var no: std.ArrayList(*Inst) = .empty;
                try self.storeValue(target, choice.no, span, &no);
                try out.append(self.arena, try ir.new(self.arena, .{ .branch = .{ .cond = cond, .yes = yes.items, .no = no.items, .line = self.origin.line, .message_id = self.origin.message_id } }));
                return;
            },
            else => {},
        };
        const dest = try self.processDest(target);
        if (self.knownValue(value) == null and (try self.node(value)).data == .call and !self.auto.contains(value)) {
            try out.append(self.arena, try self.callBucket(value, .{ .address = dest.address, .location = dest.location, .size = dest.length, .dest_is_output = dest.output, .multiple = dest.multiple }, try self.line(span)));
            return;
        }
        const src_size = try self.expressionSize(value);
        const src = try self.expression(value);
        try out.append(self.arena, try ir.new(self.arena, .{ .store = .{
            .line = try self.line(span),
            .message_id = self.input.message_id,
            .address = dest.address,
            .location = dest.location,
            .size = dest.length,
            .src_size = src_size.size,
            .src = src,
            .dest_is_output = dest.output,
            .multiple = dest.multiple,
            .src_multiple = src_size.multiple,
            .src_cmp = src_size.cmp,
        } }));
    }

    const Size = struct { size: usize, multiple: ir.Sizes = &.{}, cmp: ?*Inst = null };

    /// `get_expression_size`: one cell except for a variable access, translated for its indexes' constants;
    /// a mixed component signal of several sizes also gives its component's slot.
    fn expressionSize(self: *Translator, id: api.NodeId) Error!Size {
        if (self.knownValue(id) != null) return .{ .size = 1 };
        if (self.auto.contains(id)) return .{ .size = product(try self.autoDims(id)) };
        const n = try self.node(id);
        switch (n.data) {
            .name, .index, .member => {
                const processed = try self.process(try self.accessOf(id));
                return .{ .size = processed.length, .multiple = processed.multiple, .cmp = if (processed.multiple.len > 0) processed.cmp else null };
            },
            else => return .{ .size = 1 },
        }
    }

    /// `into_single_constraint_equality`: an array literal on either side compares element by element, its
    /// elements on the left, with the other side's elements (a literal's, or a variable's by index).
    fn constraintEquality(self: *Translator, left: api.NodeId, right: api.NodeId, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        if (try self.literalElements(left)) |elements| return self.arrayEquality(elements, right, span, out);
        if (try self.literalElements(right)) |elements| return self.arrayEquality(elements, left, span, out);
        return self.singleEquality(.{ .node = left }, .{ .node = right }, span, out);
    }

    fn literalElements(self: *Translator, id: api.NodeId) Error!?[]const api.NodeId {
        if (self.knownValue(id) != null or self.auto.contains(id)) return null;
        return switch ((try self.node(id)).data) {
            .array_literal => |elements| elements,
            else => null,
        };
    }

    fn arrayEquality(self: *Translator, elements: []const api.NodeId, other: api.NodeId, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        if (try self.literalElements(other)) |others| {
            if (others.len < elements.len) return self.unsupported("an array literal compared with a shorter one");
            for (elements, others[0..elements.len]) |element, value| try self.singleEquality(.{ .node = element }, .{ .node = value }, span, out);
            return;
        }
        if (self.knownValue(other) != null) return;
        // Any other expression leaves no constraint (`lhe_array_ce`).
        switch ((try self.node(other)).data) {
            .name, .index, .member => {
                const access = try self.accessOf(other);
                for (elements, 0..) |element, index| try self.singleEquality(.{ .node = element }, .{ .element = .{ .node = other, .access = access, .index = index } }, span, out);
            },
            else => {},
        }
    }

    /// A side of a `===`: an expression, or one element of a variable.
    const Side = union(enum) { node: api.NodeId, element: struct { node: api.NodeId, access: Access, index: usize } };

    fn sideExpression(self: *Translator, side: Side) Error!*Inst {
        switch (side) {
            .node => |id| return self.expression(id),
            .element => |e| {
                const processed = try self.processWith(e.access, &.{e.index});
                // `lhe_array_ce` keeps the variable's own meta.
                const saved = self.origin;
                defer self.origin = saved;
                self.origin = try self.here((try self.node(e.node)).span);
                return self.loadProcessed(processed);
            },
        }
    }

    fn singleEquality(self: *Translator, left: Side, right: Side, span: api.Span, out: *std.ArrayList(*Inst)) Error!void {
        const line_no = try self.line(span);
        const length: Size = switch (right) {
            .node => |id| blk: {
                if (self.knownValue(id) != null) break :blk .{ .size = 1 };
                // A fresh variable `sugar_cleaner` moved the element into.
                if (self.auto.contains(id)) break :blk .{ .size = product(try self.autoDims(id)) };
                const right_node = try self.node(id);
                if (right_node.data != .name and right_node.data != .index and right_node.data != .member) break :blk .{ .size = 1 };
                const processed = try self.process(try self.accessOf(id));
                break :blk .{ .size = processed.length, .multiple = processed.multiple };
            },
            .element => |e| blk: {
                const processed = try self.processWith(e.access, &.{e.index});
                break :blk .{ .size = processed.length, .multiple = processed.multiple };
            },
        };
        const lhe = try self.sideExpression(left);
        const rhe = try self.sideExpression(right);
        const equality = try ir.new(self.arena, .{ .compute = .{ .op = .eq, .eq_size = length.size, .eq_multiple = length.multiple, .line = line_no, .message_id = self.input.message_id, .stack = try self.arena.dupe(*Inst, &.{ lhe, rhe }) } });
        try out.append(self.arena, try ir.new(self.arena, .{ .assert = .{ .line = line_no, .message_id = self.input.message_id, .evaluate = equality, .constraint = true } }));
    }

    // ---------------------------------------------------------------- expressions

    fn expression(self: *Translator, id: api.NodeId) Error!*Inst {
        const n = try self.node(id);
        const saved = self.origin;
        defer self.origin = saved;
        self.origin = try self.here(n.span);
        // A read of the counter the sugar lane declares for a loop's anonymous components has the loop's meta,
        // as its declaration does.
        if (n.data == .name and isCounter(self.nameText(n.data.name))) {
            if (self.find(self.nameText(n.data.name))) |symbol| self.origin = symbol.origin;
        }
        if (self.knownValue(id)) |value| return self.bigValue(value);
        if (self.auto.get(id)) |address| return self.loadBucket(.variable, try self.u32Value(address), 1);
        switch (n.data) {
            .number, .literal => {
                return self.bigValue(functions.literal(self.input.program, id) catch return self.unsupported("a malformed number"));
            },
            .call => {
                return self.callBucket(id, null, try self.line(n.span));
            },
            .name, .index, .member => {
                const processed = try self.process(try self.accessOf(id));
                return self.loadProcessed(processed);
            },
            .unary => |u| {
                const op: ir.Op = switch (u.op) {
                    .negate => .prefix_sub,
                    .logical_not => .bool_not,
                    .bit_not => .complement,
                    else => return self.unsupported("an operator outside the subset"),
                };
                const operand = try self.expression(u.operand);
                return self.lineCompute(op, &.{operand}, n.span);
            },
            .binary => |b| {
                const op = try binaryOp(self, b.op);
                const lhe = try self.expression(b.left);
                var rhe: *Inst = undefined;
                if (op == .pow and try self.sameOperands(b.left, b.right)) {
                    // sugar_cleaner `extend_infix`: `x ** x` becomes `x ** (0 + x)`.
                    const zero = try self.bigValue(0);
                    rhe = try self.lineCompute(.add, &.{ zero, try self.expression(b.right) }, n.span);
                } else {
                    rhe = try self.expression(b.right);
                }
                return self.lineCompute(op, &.{ lhe, rhe }, n.span);
            },
            else => return self.unsupported("an expression outside the v1 wasm subset"),
        }
    }

    // ---------------------------------------------------------------- calls

    /// `produce_vcf_expr` for an expression no code is generated from: its function calls get instances.
    fn discover(self: *Translator, id: api.NodeId) Error!void {
        if (self.knownValue(id) != null) return;
        const n = try self.node(id);
        switch (n.data) {
            .call => |c| {
                for (c.arguments) |arg| try self.discover(arg);
                const target = try self.node(c.callee);
                if (target.data == .name and functions.find(self.input.program, self.nameText(target.data.name)) != null) _ = try self.callee(id);
            },
            .unary => |u| try self.discover(u.operand),
            .binary => |b| {
                try self.discover(b.left);
                try self.discover(b.right);
            },
            .conditional => |choice| {
                try self.discover(choice.yes);
                try self.discover(choice.no);
            },
            .array_literal => |elements| for (elements) |element| try self.discover(element),
            .index => |ix| {
                try self.discover(ix.base);
                try self.discover(ix.index);
            },
            .member => |m| try self.discover(m.base),
            .parallel => |value| try self.discover(value),
            else => {},
        }
    }

    /// `produce_vcf_stmt` of one statement's own expressions, before `sugar_cleaner` moves any call out: a
    /// substitution's value before its target's indexes, a condition before the bodies, which come as statements.
    fn produceVcf(self: *Translator, id: api.NodeId) Error!void {
        const n = try self.node(id);
        switch (n.data) {
            .declaration => |d| {
                for (d.dimensions) |dim| try self.discover(dim);
                if (d.initializer) |value| try self.discover(value);
            },
            .assignment => |a| {
                if ((try self.node(a.target)).data == .underscore) return;
                try self.discover(a.value);
                try self.discoverIndexes(a.target);
            },
            .constraint => |c| {
                try self.discover(c.left);
                try self.discover(c.right);
            },
            // `apply_unused` left only the branch taken of a known condition.
            .if_statement => |b| if (self.knownValue(b.condition)) |value| {
                try self.produceVcfBody(if (value != 0) b.yes else b.no orelse return);
            } else {
                try self.discover(b.condition);
                try self.produceVcfBody(b.yes);
                if (b.no) |no| try self.produceVcfBody(no);
            },
            .while_statement => |l| {
                try self.discover(l.condition);
                try self.produceVcfBody(l.body);
            },
            .return_statement => |value| if (value) |v| try self.discover(v),
            .assert_statement => |argument| try self.discover(argument),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.node(argument)).data != .string) try self.discover(argument);
            },
            else => {},
        }
    }

    /// `produce_vcf_stmt` of a branch or loop body, before `extract` moves the calls of a body that is no
    /// block out ahead of the bodies' earlier calls. A block's variables are in scope for the walk only; a
    /// dimension unknown here ends its block's walk, whose later calls get instances when translated.
    fn produceVcfBody(self: *Translator, id: api.NodeId) Error!void {
        const n = try self.node(id);
        switch (n.data) {
            .block => |items| {
                const saved_symbols = self.symbols.items.len;
                defer self.truncate(saved_symbols);
                for (items) |item| {
                    if (!self.reached(item) or try self.empty(item)) continue;
                    if (!try self.produceVcfItem(item)) return;
                }
            },
            .assignment, .constraint, .return_statement, .assert_statement, .log_statement, .if_statement, .while_statement => try self.produceVcf(id),
            else => {},
        }
    }

    /// One statement of a block in `produceVcfBody`, a variable it declares added to the symbols; false where
    /// the walk stops.
    fn produceVcfItem(self: *Translator, id: api.NodeId) Error!bool {
        const n = try self.node(id);
        switch (n.data) {
            .initialization => |items| for (items) |item| {
                if (!try self.produceVcfItem(item)) return false;
            },
            .declaration => |d| {
                try self.produceVcf(id);
                if (d.kind != .variable) return true;
                var dims: std.ArrayList(usize) = .empty;
                var varying: u64 = 0;
                if (self.function_mode) {
                    const found = self.functionLengths(id, d.dimensions) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return false,
                    };
                    try dims.appendSlice(self.arena, found.dims);
                    varying = found.varying;
                } else for (d.dimensions) |dim| {
                    try dims.append(self.arena, std.math.cast(usize, self.knownValue(dim) orelse return false) orelse return false);
                }
                try self.declare(.{ .name = self.nameText(d.name), .kind = .variable, .address = 0, .dims = dims.items, .size = product(dims.items), .varying = varying });
            },
            .for_statement => |loop| {
                if (self.reached(loop.initializer) and !try self.produceVcfItem(loop.initializer)) return false;
                if (try self.forLoopEmpty(loop.body, loop.step)) return true;
                try self.discover(loop.condition);
                // The body of a loop creating anonymous components holds the step, as `statement` orders it.
                const body = try self.node(loop.body);
                if (body.data == .block and body.data.block.len == 2 and body.span.start == n.span.start and body.span.end == n.span.end) {
                    const wrapped = body.data.block;
                    if (self.reached(wrapped[0]) and !try self.empty(wrapped[0])) try self.produceVcfBody(wrapped[0]);
                    if (self.reached(loop.step)) try self.produceVcfBody(loop.step);
                    if (self.reached(wrapped[1])) try self.produceVcfBody(wrapped[1]);
                    return true;
                }
                if (self.reached(loop.body) and !try self.empty(loop.body)) try self.produceVcfBody(loop.body);
                if (self.reached(loop.step)) try self.produceVcfBody(loop.step);
            },
            else => try self.produceVcfBody(id),
        }
        return true;
    }

    /// `produce_vcf_substitution`'s walk of the target's `ArrayAccess`es, in source order.
    fn discoverIndexes(self: *Translator, id: api.NodeId) Error!void {
        const n = try self.node(id);
        switch (n.data) {
            .index => |ix| {
                try self.discoverIndexes(ix.base);
                try self.discover(ix.index);
            },
            .member => |m| try self.discoverIndexes(m.base),
            else => {},
        }
    }

    /// The function instance a call resolves to, by its arguments' shapes (`map_to_params`).
    fn callee(self: *Translator, id: api.NodeId) Error!usize {
        const c = (try self.node(id)).data.call;
        const target = try self.node(c.callee);
        if (target.data != .name) return self.unsupported("a call through an expression");
        const root = functions.find(self.input.program, self.nameText(target.data.name)) orelse return self.unsupported("a call of a template as a value");
        const definition = (try self.node(root)).data.function;
        if (definition.parameters.len != c.arguments.len) return self.unsupported("a call with the wrong arity");
        if (try self.functions.isVarying(self.arena, self.input.program, root, self.input.no_init)) return self.varyingCallee(id, root, c.arguments);
        var params: std.ArrayList(functions.Param) = .empty;
        for (c.arguments, definition.parameters) |arg, name| {
            try params.append(self.arena, .{ .name = self.nameText(name), .dims = try self.typeOf(arg) });
        }
        return self.functions.instance(self.arena, self.input.program, root, params.items, self.input.no_init) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return self.unsupported(functions.refusal(e, "a function result shape outside the subset")),
        };
    }

    /// The instance of a call of a function whose lengths vary between runs (B64c): in a function, the one its
    /// runs recorded; in a template, the one a run over what the instance knows of the arguments gives.
    fn varyingCallee(self: *Translator, id: api.NodeId, root: api.NodeId, arguments: []const api.NodeId) Error!usize {
        if (self.function_mode) {
            const record = self.record orelse return self.unsupported("a call of a function whose lengths vary");
            const found = record.calls.get(id) orelse return self.unsupported("a call of a function whose lengths vary that no run at generation reaches");
            return found orelse self.unsupported("a call whose instance differs between runs at generation");
        }
        if (self.varying_calls.get(id)) |known| return known;
        // Each scalar argument runs over every number the instance's execution gave it, in a loop each
        // iteration's; all their combinations must resolve to one instance.
        const values = try self.arena.alloc(lengths.Value, arguments.len);
        const choices = try self.arena.alloc([]const ?u256, arguments.len);
        var combinations: usize = 1;
        for (arguments, values, choices) |argument, *value, *choice| {
            value.* = try lengths.unknownOf(self.arena, try self.typeOf(argument));
            choice.* = &.{null};
            if (value.dims.len != 0) continue;
            if (self.input.analysis.computed.get(argument)) |computed| switch (computed) {
                .value => |v| choice.* = try self.arena.dupe(?u256, &.{v}),
                .top => if (self.input.analysis.seen.get(argument)) |found| if (found) |numbers| {
                    const list = try self.arena.alloc(?u256, numbers.len);
                    for (list, numbers) |*slot, number| slot.* = number;
                    choice.* = list;
                },
            };
            combinations = std.math.mul(usize, combinations, choice.len) catch return self.unsupported("a call of a function whose lengths vary over too many argument values");
        }
        if (combinations > 256) return self.unsupported("a call of a function whose lengths vary over too many argument values");
        var found: ?usize = null;
        for (0..combinations) |combination| {
            var rest = combination;
            for (values, choices) |value, choice| if (value.dims.len == 0) {
                value.cells[0] = choice[rest % choice.len];
                rest /= choice.len;
            };
            var analyzer: lengths.Analyzer = .{ .arena = self.arena, .program = self.input.program, .functions = self.functions, .no_init = self.input.no_init, .reason = self.reason };
            const index = try analyzer.run(root, values);
            if (found) |other| if (other != index) return self.unsupported("a call whose instance differs between runs at generation");
            found = index;
        }
        try self.varying_calls.put(self.arena, id, found.?);
        return found.?;
    }

    /// Whether a function's body reaches a `log` or an `assert`, which circom's analysis keeps from folding.
    fn hasEffects(self: *Translator, root: api.NodeId) Error!bool {
        const definition = (try self.node(root)).data.function;
        return self.effects(definition.body);
    }

    fn effects(self: *Translator, id: api.NodeId) Error!bool {
        const n = try self.node(id);
        return switch (n.data) {
            .log_statement, .assert_statement => true,
            .block, .initialization => |items| for (items) |item| {
                if (try self.effects(item)) break true;
            } else false,
            .if_statement => |b| try self.effects(b.yes) or (if (b.no) |no| try self.effects(no) else false),
            .while_statement => |l| try self.effects(l.body),
            .for_statement => |l| try self.effects(l.body),
            else => false,
        };
    }

    fn callBucket(self: *Translator, id: api.NodeId, final: ?Inst.Final, line_no: usize) Error!*Inst {
        const c = (try self.node(id)).data.call;
        var sizes: std.ArrayList(usize) = .empty;
        var args: std.ArrayList(*Inst) = .empty;
        for (c.arguments) |arg| {
            try sizes.append(self.arena, product(try self.typeOf(arg)));
            try args.append(self.arena, try self.expression(arg));
        }
        const index = try self.callee(id);
        const header = self.functions.list.items[index].header;
        return ir.new(self.arena, .{ .call = .{
            .line = line_no,
            .message_id = self.input.message_id,
            .symbol = header,
            .argument_sizes = sizes.items,
            .arguments = args.items,
            .final = final,
        } });
    }

    /// The shape an access designates.
    fn accessShape(self: *Translator, id: api.NodeId) Error!Shape {
        const access = try self.accessOf(id);
        const symbol = self.find(self.nameText(access.name)) orelse return self.unsupported("an unknown symbol");
        if (symbol.kind == .component) {
            if (access.members.len == 0) return self.unsupported("a component used as a value");
            const component = self.input.components[symbol.component];
            const child = self.input.children[component.instance orelse component.instances[0]];
            const field = self.nameText(access.members[0].name);
            for (child.wires) |w| if (std.mem.eql(u8, w.name, field)) {
                const rest = (try self.walk(.{ .dims = w.dims, .size = w.size, .bus = w.bus }, access.members[0].indexes.len, access.members[1..], 0)).rest;
                if (component.instance != null) return rest;
                return self.mixedShape(component.instances, access.members, rest);
            };
            return self.unsupported("an unknown component signal");
        }
        if (try self.varyingShape(symbol.*, access.indexes.len, access.node)) |shape| return .{ .dims = shape, .size = product(shape), .bus = null };
        return (try self.walk(.{ .dims = symbol.dims, .size = symbol.size, .bus = symbol.bus }, access.indexes.len, access.members, 0)).rest;
    }

    /// `build_component_info`'s shape of a mixed array's signal, which merges the instances: a field's lengths
    /// are the greatest (`std::cmp::max` of the vectors, which compares them lexicographically) and a bus's
    /// size the largest. `first` is the shape in the first instance.
    fn mixedShape(self: *Translator, instances: []const usize, members: []const Member, first: Shape) Error!Shape {
        var dims: []const usize = &.{};
        var buses: std.ArrayList(?usize) = .empty;
        for (instances) |instance| {
            const wire = for (self.input.children[instance].wires) |w| {
                if (std.mem.eql(u8, w.name, self.nameText(members[0].name))) break w;
            } else return self.unsupported("an unknown component signal");
            if (std.mem.order(usize, wire.dims, dims) == .gt) dims = wire.dims;
            try buses.append(self.arena, wire.bus);
        }
        var count = members[0].indexes.len;
        for (members[1..]) |member| {
            var next: []const usize = &.{};
            var found = false;
            for (buses.items) |*bus| {
                const id = bus.* orelse continue;
                bus.* = null;
                for (self.input.buses[id].fields) |f| if (std.mem.eql(u8, f.name, self.nameText(member.name))) {
                    if (std.mem.order(usize, f.dims, next) == .gt) next = f.dims;
                    bus.* = f.bus;
                    found = true;
                };
            }
            // A tag: the walk of the first instance already gave its shape.
            if (!found) return first;
            dims = next;
            count = member.indexes.len;
        }
        if (count > dims.len) return self.unsupported("too many indexes");
        var bus_size: usize = 0;
        var bus: ?usize = null;
        for (buses.items) |id| if (id) |b| {
            bus = b;
            bus_size = @max(bus_size, self.input.buses[b].size);
        };
        return .{ .dims = dims[count..], .size = product(dims[count..]) * (if (bus == null) 1 else bus_size), .bus = bus };
    }

    /// The shape of the fresh variable `sugar_cleaner` moves an expression into: a bus value's variable holds
    /// every signal of the buses it copies.
    fn autoDims(self: *Translator, id: api.NodeId) Error![]const usize {
        const dims = try self.typeOf(id);
        if (self.knownValue(id) != null) return dims;
        // The first arm of an inline switch, or the first element of an inline array, gives the bus.
        var arm = id;
        while (true) switch ((try self.node(arm)).data) {
            .conditional => |choice| arm = choice.yes,
            .array_literal => |elements| if (elements.len > 0) {
                arm = elements[0];
            } else break,
            else => break,
        };
        switch ((try self.node(arm)).data) {
            .name, .index, .member => {
                const shape = try self.accessShape(arm);
                const count = product(shape.dims);
                if (shape.bus != null and count != 0) return std.mem.concat(self.arena, usize, &.{ dims, &.{shape.size / count} });
            },
            else => {},
        }
        return dims;
    }

    /// `cast_type_expression`: the shape of an expression's value.
    fn typeOf(self: *Translator, id: api.NodeId) Error![]const usize {
        if (self.knownValue(id) != null) return &.{};
        const n = try self.node(id);
        switch (n.data) {
            .name, .index, .member => return (try self.accessShape(id)).dims,
            .call => {
                const index = try self.callee(id);
                return self.functions.list.items[index].returns;
            },
            .array_literal => |elements| {
                if (self.literal_dims.get(id)) |dims| return dims;
                var inner: std.ArrayList(usize) = .empty;
                for (elements, 0..) |element, k| {
                    const t = try self.typeOf(element);
                    if (k == 0) {
                        try inner.appendSlice(self.arena, t);
                    } else for (inner.items, 0..) |*d, j| {
                        if (j < t.len) d.* = @max(d.*, t[j]);
                    }
                }
                return std.mem.concat(self.arena, usize, &.{ &.{elements.len}, inner.items });
            },
            .conditional => |choice| return self.typeOf(choice.yes),
            else => return &.{},
        }
    }

    /// `sugar_cleaner`: every call that is not the whole right-hand side of its statement moves into a fresh
    /// variable (declared, then assigned the call) just before the statement, innermost first.
    fn extract(self: *Translator, id: api.NodeId, out: *std.ArrayList(*Inst)) Error!void {
        // Already moved before the `if` or `while` whose body it is.
        if (self.hoisted.contains(id)) return;
        var pending: std.ArrayList(Pending) = .empty;
        try self.extendStatement(id, &pending);
        try self.emitPending(pending.items, out);
    }

    /// `extend_statement`: what the statement leaves before itself. A block keeps its own; a branch or a
    /// loop body that is no block hands its extensions to the `if` or `while`, before the condition's, so
    /// they run once and whatever the condition is.
    fn extendStatement(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        const n = try self.node(id);
        switch (n.data) {
            .assignment => |a| {
                if ((try self.node(a.target)).data == .underscore) return;
                if (try self.isComponentTarget(a.target) or try self.isTagTarget(a.target)) return;
                try self.extendTop(a.value, pending);
                try self.extendIndexes(a.target, pending);
            },
            .constraint => |c| {
                try self.extendTop(c.left, pending);
                try self.extendTop(c.right, pending);
                // A call or an inline switch kept as a side panics in the reference (`build_stack.rs:68`,
                // `translate.rs:824`); okcircom moves it out as an operand's. Beside an array literal it gives
                // no code (`lhe_array_ce`).
                if (try self.literalElements(c.left) == null and try self.literalElements(c.right) == null) {
                    try self.filterKept(c.left, true, pending);
                    try self.filterKept(c.right, true, pending);
                }
            },
            .return_statement => |value| if (value) |v| try self.extendTop(v, pending),
            .assert_statement => |argument| {
                try self.extendTop(argument, pending);
                try self.filterKept(argument, false, pending);
            },
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.node(argument)).data == .string) continue;
                try self.extendTop(argument, pending);
                try self.filterKept(argument, false, pending);
            },
            .if_statement => |b| if (self.knownValue(b.condition)) |value| {
                // `apply_unused` left the branch taken in the statement's place.
                const taken = if (value != 0) b.yes else b.no orelse return;
                try self.hoist(taken, pending);
            } else {
                try self.hoist(b.yes, pending);
                if (b.no) |no| try self.hoist(no, pending);
                try self.extendFiltered(b.condition, pending);
            },
            .while_statement => |l| {
                try self.hoist(l.body, pending);
                try self.extendFiltered(l.condition, pending);
            },
            else => {},
        }
    }

    fn hoist(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        switch ((try self.node(id)).data) {
            .assignment, .constraint, .return_statement, .assert_statement, .log_statement, .if_statement, .while_statement => {},
            else => return,
        }
        try self.hoisted.put(self.arena, id, {});
        try self.extendStatement(id, pending);
    }

    fn extractValue(self: *Translator, value: api.NodeId, out: *std.ArrayList(*Inst)) Error!void {
        var pending: std.ArrayList(Pending) = .empty;
        try self.extendTop(value, &pending);
        try self.emitPending(pending.items, out);
    }

    /// What `sugar_cleaner` moves into a fresh variable before a statement: an expression, or the zeros
    /// `extend_array` pads a short literal of arrays with, `levels` the uniform arrays below a row (innermost
    /// first, once per literal) and `row` the row at `index`.
    const Pending = union(enum) { node: api.NodeId, levels: api.NodeId, row: struct { literal: api.NodeId, index: usize } };

    fn emitPending(self: *Translator, items: []const Pending, out: *std.ArrayList(*Inst)) Error!void {
        const saved = self.origin;
        defer self.origin = saved;
        for (items) |item| {
            const call = switch (item) {
                .node => |id| id,
                .levels => |literal| {
                    const dims = (try self.typeOf(literal))[1..];
                    const line_no = try self.line((try self.node(literal)).span);
                    self.origin = try self.here((try self.node(literal)).span);
                    var previous: ?struct { usize, []const usize } = null;
                    var level = dims.len - 1;
                    while (level > 0) : (level -= 1) {
                        const inner = dims[level..];
                        const address = self.reserveVariable(product(inner));
                        for (0..inner[0]) |k| try self.levelStore(address, inner, k, previous, line_no, out);
                        previous = .{ address, inner };
                    }
                    if (previous) |p| try self.pad_levels.put(self.arena, literal, .{ .address = p[0], .dims = p[1] });
                    continue;
                },
                .row => |row| {
                    const dims = (try self.typeOf(row.literal))[1..];
                    const line_no = try self.line((try self.node(row.literal)).span);
                    self.origin = try self.here((try self.node(row.literal)).span);
                    const address = self.reserveVariable(product(dims));
                    const previous: ?struct { usize, []const usize } = if (self.pad_levels.get(row.literal)) |p| .{ p.address, p.dims } else null;
                    for (0..dims[0]) |k| try self.levelStore(address, dims, k, previous, line_no, out);
                    try self.pad_rows.put(self.arena, .{ .literal = row.literal, .index = row.index }, address);
                    continue;
                },
            };
            const call_node = try self.node(call);
            const dims = try self.autoDims(call);
            const size = product(dims);
            const address = self.reserveVariable(size);
            const call_line = try self.line(call_node.span);
            // `rmv_sugar`: the fresh variable's declaration and assignment take the expression's meta.
            self.origin = try self.here(call_node.span);
            if (call_node.data == .call) {
                const location = try self.u32Value(address);
                try out.append(self.arena, try self.callBucket(call, .{ .address = .variable, .location = location, .size = size }, call_line));
            } else {
                try self.storeValue(.{ .auto = .{ .address = address, .dims = dims } }, call, call_node.span, out);
            }
            try self.auto.put(self.arena, call, address);
        }
    }

    /// `extend_expression` of a statement's own expression, which stays in place.
    fn extendTop(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        if (self.knownValue(id) != null) return;
        const n = try self.node(id);
        switch (n.data) {
            .call => |c| {
                for (c.arguments) |arg| try self.extendTop(arg, pending);
                for (c.arguments) |arg| try self.filter(arg, pending);
            },
            .unary => |u| {
                try self.extendTop(u.operand, pending);
                try self.filter(u.operand, pending);
            },
            .binary => |b| {
                try self.extendTop(b.left, pending);
                try self.extendTop(b.right, pending);
                try self.filter(b.left, pending);
                try self.filter(b.right, pending);
            },
            .name, .index, .member => try self.extendAccess(id, pending),
            .conditional => |choice| {
                // `extend_switch` leaves the condition alone, so a call or a switch there reaches
                // `translate.rs` and the reference panics; okcircom moves them out as an `if` condition's.
                try self.extendFiltered(choice.condition, pending);
                try self.extendTop(choice.yes, pending);
                try self.extendTop(choice.no, pending);
                try self.filter(choice.yes, pending);
                try self.filter(choice.no, pending);
            },
            .array_literal => |elements| {
                const dims = try self.typeOf(id);
                for (elements) |element| {
                    if ((try self.node(element)).data == .array_literal) try self.literal_dims.put(self.arena, element, dims[1..]);
                }
                for (elements) |element| try self.extendTop(element, pending);
                const short = elements.len < dims[0] and dims.len > 1;
                if (short) try pending.append(self.arena, .{ .levels = id });
                for (elements) |element| try self.filter(element, pending);
                if (short) for (elements.len..dims[0]) |k| try pending.append(self.arena, .{ .row = .{ .literal = id, .index = k } });
            },
            else => {},
        }
    }

    fn extendFiltered(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        try self.extendTop(id, pending);
        try self.filter(id, pending);
    }

    /// `extend_variable`: the indexes of an access, each extended then filtered, and the access itself
    /// extracted when it reads a mixed component array inside an index of another.
    fn extendAccess(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        const mixed = try self.isMixed(id);
        const outer = self.inside_mixed;
        self.inside_mixed = outer or mixed;
        try self.extendIndexes(id, pending);
        self.inside_mixed = outer;
        if (outer and mixed) try pending.append(self.arena, .{ .node = id });
    }

    /// The indexes of an access, each extended then filtered.
    fn extendIndexes(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        const access = try self.accessOf(id);
        for (access.indexes) |index| try self.extendFiltered(index, pending);
        for (access.members) |member| for (member.indexes) |index| try self.extendFiltered(index, pending);
    }

    /// Whether an access names a component array of mixed instances (`ClusterType::Mixed`).
    fn isMixed(self: *Translator, id: api.NodeId) Error!bool {
        const access = try self.accessOf(id);
        const symbol = self.find(self.nameText(access.name)) orelse return false;
        return symbol.kind == .component and self.input.components[symbol.component].instance == null;
    }

    /// `sugar_filter` of one element: a call is extracted.
    fn filter(self: *Translator, id: api.NodeId, pending: *std.ArrayList(Pending)) Error!void {
        if (self.knownValue(id) != null) return;
        switch ((try self.node(id)).data) {
            .call, .conditional, .array_literal => try pending.append(self.arena, .{ .node = id }),
            else => {},
        }
    }

    /// What `sugar_cleaner` keeps in place where `translate.rs` cannot take it, moved out as `sugar_filter`
    /// would: an inline switch, or a call with `calls` (a side of `===`).
    fn filterKept(self: *Translator, id: api.NodeId, calls: bool, pending: *std.ArrayList(Pending)) Error!void {
        if (self.knownValue(id) != null) return;
        switch ((try self.node(id)).data) {
            .conditional => try pending.append(self.arena, .{ .node = id }),
            .call => if (calls) try pending.append(self.arena, .{ .node = id }),
            else => {},
        }
    }

    /// `extend_infix`'s match: two variables of one name whatever their accesses, or two numbers of one value
    /// (the parser reduced them).
    fn sameOperands(self: *Translator, left: api.NodeId, right: api.NodeId) Error!bool {
        const l_data = (try self.node(left)).data;
        const r_data = (try self.node(right)).data;
        if ((l_data == .number or l_data == .literal) and (r_data == .number or r_data == .literal)) {
            const l_value = functions.literal(self.input.program, left) catch return self.unsupported("a malformed number");
            const r_value = functions.literal(self.input.program, right) catch return self.unsupported("a malformed number");
            return l_value == r_value;
        }
        const l_known = self.knownValue(left);
        const r_known = self.knownValue(right);
        if (l_known != null and r_known != null) return l_known.? == r_known.?;
        if (l_known != null or r_known != null) return false;
        const l_name = try self.accessName(left) orelse return false;
        const r_name = try self.accessName(right) orelse return false;
        return std.mem.eql(u8, self.nameText(l_name), self.nameText(r_name));
    }

    /// The variable an access reads, through its indexes and members; null for any other expression.
    fn accessName(self: *Translator, id: api.NodeId) Error!?api.NameId {
        var current = id;
        while (true) switch ((try self.node(current)).data) {
            .name => |name| return name,
            .index => |ix| current = ix.base,
            .member => |m| current = m.base,
            else => return null,
        };
    }
};

fn binaryOp(self: *Translator, op: api.Operator) Error!ir.Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .field_div => .div,
        .integer_div => .int_div,
        .remainder => .mod,
        .power => .pow,
        .shift_left => .shift_l,
        .shift_right => .shift_r,
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        .equal => .eq,
        .not_equal => .not_eq,
        .less => .lesser,
        .less_equal => .lesser_eq,
        .greater => .greater,
        .greater_equal => .greater_eq,
        .logical_and => .bool_and,
        .logical_or => .bool_or,
        else => self.unsupported("an operator outside the subset"),
    };
}

/// `anon_var_{line}_{offset}`: the counter the sugar lane declares for a loop creating anonymous components.
fn isCounter(name: []const u8) bool {
    const prefix = "anon_var_";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    var parts = std.mem.splitScalar(u8, name[prefix.len..], '_');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return count == 2;
}

pub fn product(dims: []const usize) usize {
    var p: usize = 1;
    for (dims) |d| p *= d;
    return p;
}

test {
    std.testing.refAllDecls(functions);
}

test "the Montgomery form is n * 2^b mod p at every prime" {
    for (std.meta.tags(api.Prime)) |prime| {
        const p = prime.modulus();
        const b: u9 = @intCast(((@as(usize, prime.bits()) + 63) / 64) * 64);
        const field = Montgomery.init(p);
        var state: u256 = 0x9e3779b97f4a7c15f39cc0605cedc8341082276bf3a27251f86c6a11d0c18e95;
        const fixed = [_]u256{ 0, 1, 2, p / 2, p / 2 + 1, p - 2, p - 1, 0xffffffff, 1 << 63, (1 << 64) % p };
        for (0..fixed.len + 200) |k| {
            const n = if (k < fixed.len) fixed[k] else blk: {
                state = state *% 6364136223846793005 +% 1442695040888963407;
                state ^= state >> 77;
                break :blk state % p;
            };
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, n) << b) % p)), field.of(n));
        }
    }
}

test "the tracker numbers each constant once and keeps its decimal text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tracker: Tracker = .{};
    const values = [_]u256{ 0, 7, api.modulus() - 1, 7, 1 << 200, 0, api.modulus() - 1 };
    const ids = [_]usize{ 0, 1, 2, 1, 3, 0, 2 };
    for (values, ids) |value, id| try std.testing.expectEqual(id, try tracker.insert(arena, value));
    try std.testing.expectEqual(@as(usize, 4), tracker.list.items.len);
    for (tracker.list.items, tracker.values.items) |text, value| {
        var buffer: [80]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "{d}", .{value}), text);
    }
}
