const std = @import("std");
const api = @import("api");
const expr = @import("expr");
const program = @import("program");
const analysis = @import("analysis.zig");

pub const Code = analysis.Code;
pub const Report = analysis.Report;
pub const Analyzer = analysis.Analyzer;
pub const Visit = analysis.Visit;
pub const Outcome = analysis.Outcome;
pub const Handler = analysis.Handler;
pub const Phase = analysis.Phase;
pub const Scope = analysis.Scope;
pub const isAccess = analysis.isAccess;
pub const arraySize = analysis.arraySize;
pub const Extensions = analysis.Extensions;
pub const no_extensions = analysis.no_extensions;
pub const max_depth = analysis.max_depth;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn analyze(allocator: std.mem.Allocator, input: api.Program) api.Failure!api.Owned(api.TypedProgram) {
    return analyzeReport(allocator, input, null);
}

/// Binds and checks a core program, mirroring the pinned type_analysis passes, and returns a standalone copy
/// with its type table and bindings. Functions, loops, tags, buses and array template arguments fail as
/// `UnsupportedFeature`; rejections return `InvalidSource`. On failure a non-null `report` receives the code
/// and span of the first error in reference phase order.
///
/// Type 0 is `field` (variables and parameters) and type 1 is `signal`. A `component` type's `TemplateId`
/// is the template's position among the program's template definitions in root order. Array dimensions are
/// the values of closed literal expressions, null when a length depends on parameters (resolved per instance
/// by elaboration). Bindings are sorted by node:
/// one per declaration of a reached template, one per template parameter on the template node, and one per
/// name use with the declared type of the symbol it resolves to and its knownness before that statement.
/// Templates main never reaches get no bindings, as the reference drops them after type checking, and neither
/// does a component never assigned a template call.
pub fn analyzeReport(allocator: std.mem.Allocator, input: api.Program, report: ?*Report) api.Failure!api.Owned(api.TypedProgram) {
    return analyzeWith(allocator, input, report, &no_extensions);
}

/// `analyzeReport` with feature handlers offered every node first (docs/contracts/features-v1.md).
pub fn analyzeWith(allocator: std.mem.Allocator, input: api.Program, report: ?*Report, extensions: *const Extensions) api.Failure!api.Owned(api.TypedProgram) {
    var owned = try api.Owned(api.TypedProgram).init(allocator);
    errdefer owned.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var analyzer: analysis.Analyzer = .{
        .scratch = scratch.allocator(),
        .retained = owned.arena.allocator(),
        .program = try copyProgram(owned.arena.allocator(), input),
        .report = report,
        .extensions = extensions,
    };
    owned.value = try analyzer.run();
    return owned;
}

pub fn parse(allocator: std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token) api.Failure!api.Owned(api.Program) {
    return parseReport(allocator, sources, tokens, null);
}

/// Parses each source's tokens through EOF with B08's program parser, injecting B07's expression parser, into
/// one node pool and name table. `tokens[i]` lexes `sources[i]`, and source IDs index `sources`. Roots keep
/// source order. On a parse failure a non-null `report` receives the parser's diagnostic.
pub fn parseReport(allocator: std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token, report: ?*api.Diagnostic) api.Failure!api.Owned(api.Program) {
    return parseWith(allocator, sources, tokens, report, false);
}

/// `parseReport`, under `--no_init` when `no_init`.
pub fn parseWith(allocator: std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token, report: ?*api.Diagnostic, no_init: bool) api.Failure!api.Owned(api.Program) {
    if (tokens.len != sources.len) {
        if (report) |out| out.* = .{ .kind = .invalid_source, .span = null, .message = "one token list is required per source" };
        return error.InvalidSource;
    }
    var owned = try api.Owned(api.Program).init(allocator);
    errdefer owned.deinit();
    const retained = owned.arena.allocator();
    const copies = try retained.alloc(api.Source, sources.len);
    for (sources, copies, 0..) |src, *copy, index| {
        if (src.id.index() != index) {
            if (report) |out| out.* = .{ .kind = .invalid_source, .span = null, .message = "source IDs must index the source list" };
            return error.InvalidSource;
        }
        copy.* = try copySource(retained, src);
    }
    var pool: Pool = .{ .retained = retained };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var adapter: Expression = .{ .report = report };
    var roots: std.ArrayList(api.NodeId) = .empty;
    for (tokens) |list| {
        var cursor: api.TokenCursor = .{ .tokens = list };
        var context: api.ParseContext = .{
            .scratch_allocator = scratch.allocator(),
            .cursor = &cursor,
            .sink = .{ .context = &pool, .appendFn = Pool.append },
            .sources = copies,
            .names = .{ .context = &pool, .internFn = Pool.intern, .lookupFn = Pool.lookup },
            .expression = .{ .context = &adapter, .parseFn = Expression.parse },
            .no_init = no_init,
        };
        var parsed = try program.parseProgramReport(allocator, &context, report);
        defer parsed.deinit();
        try roots.appendSlice(retained, parsed.value);
        _ = scratch.reset(.retain_capacity);
    }
    owned.value = .{ .sources = copies, .names = pool.names.items, .nodes = pool.nodes.items, .roots = roots.items };
    return owned;
}

/// Parses then analyzes. A parse failure reports `syntax`, `unsupported_feature` or `capacity`.
pub fn check(allocator: std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token, report: ?*Report) api.Failure!api.Owned(api.TypedProgram) {
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "parse failed" };
    var parsed = parseReport(allocator, sources, tokens, &diagnostic) catch |err| {
        if (report) |out| out.* = .{ .code = switch (err) {
            error.UnsupportedFeature => .unsupported_feature,
            error.CapacityExceeded => .capacity,
            else => .syntax,
        }, .diagnostic = diagnostic };
        return err;
    };
    defer parsed.deinit();
    return analyzeReport(allocator, parsed.value, report);
}

/// Node pool and name interner shared by the program and expression parsers.
const Pool = struct {
    retained: std.mem.Allocator,
    nodes: std.ArrayList(api.Node) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    lookup_table: std.StringHashMapUnmanaged(api.NameId) = .empty,

    fn append(context: *anyopaque, value: api.Node) api.ParseError!api.NodeId {
        const self: *Pool = @ptrCast(@alignCast(context));
        const id = try api.NodeId.fromIndex(self.nodes.items.len);
        try self.nodes.append(self.retained, try copyNode(self.retained, value));
        return id;
    }

    fn intern(context: *anyopaque, bytes: []const u8) api.ParseError!api.NameId {
        const self: *Pool = @ptrCast(@alignCast(context));
        if (self.lookup_table.get(bytes)) |id| return id;
        const id = try api.NameId.fromIndex(self.names.items.len);
        const copy = try self.retained.dupe(u8, bytes);
        try self.names.append(self.retained, copy);
        try self.lookup_table.put(self.retained, copy, id);
        return id;
    }

    fn lookup(context: *anyopaque, id: api.NameId) []const u8 {
        const self: *Pool = @ptrCast(@alignCast(context));
        return self.names.items[id.index()];
    }
};

const Expression = struct {
    report: ?*api.Diagnostic,

    fn parse(state: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        const self: *Expression = @ptrCast(@alignCast(state));
        return expr.parseReport(context, self.report);
    }
};

/// Copies a node's variable-length payloads into `allocator`.
pub fn copyNode(allocator: std.mem.Allocator, value: api.Node) error{OutOfMemory}!api.Node {
    var copy = value;
    switch (copy.data) {
        .call => |*call| call.arguments = try allocator.dupe(api.NodeId, call.arguments),
        .block => |*items| items.* = try allocator.dupe(api.NodeId, items.*),
        .declaration => |*declaration| {
            declaration.dimensions = try allocator.dupe(api.NodeId, declaration.dimensions);
            declaration.tags = try allocator.dupe(api.NameId, declaration.tags);
        },
        .log_statement, .initialization, .array_literal, .tuple => |*items| items.* = try allocator.dupe(api.NodeId, items.*),
        .anonymous_component => |*anonymous| {
            anonymous.arguments = try allocator.dupe(api.NodeId, anonymous.arguments);
            anonymous.inputs = try allocator.dupe(api.ComponentInput, anonymous.inputs);
        },
        .template => |*template| template.parameters = try allocator.dupe(api.NameId, template.parameters),
        .function => |*function| function.parameters = try allocator.dupe(api.NameId, function.parameters),
        .bus_definition => |*bus| bus.parameters = try allocator.dupe(api.NameId, bus.parameters),
        .main => |*main| main.public_inputs = try allocator.dupe(api.NameId, main.public_inputs),
        else => {},
    }
    return copy;
}

/// Copies a source, its include list included, into `allocator`.
pub fn copySource(allocator: std.mem.Allocator, src: api.Source) error{OutOfMemory}!api.Source {
    return .{
        .id = src.id,
        .path = try allocator.dupe(u8, src.path),
        .bytes = try allocator.dupe(u8, src.bytes),
        .includes = if (src.includes) |ids| try allocator.dupe(api.SourceId, ids) else null,
    };
}

/// Copies a program, sources and names included, into `allocator`.
pub fn copyProgram(allocator: std.mem.Allocator, input: api.Program) error{OutOfMemory}!api.Program {
    const sources = try allocator.alloc(api.Source, input.sources.len);
    for (input.sources, sources) |src, *copy| copy.* = try copySource(allocator, src);
    const names = try allocator.alloc([]const u8, input.names.len);
    for (input.names, names) |name, *copy| copy.* = try allocator.dupe(u8, name);
    const nodes = try allocator.alloc(api.Node, input.nodes.len);
    for (input.nodes, nodes) |node, *copy| copy.* = try copyNode(allocator, node);
    return .{ .sources = sources, .names = names, .nodes = nodes, .roots = try allocator.dupe(api.NodeId, input.roots) };
}

fn testSource(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(@intCast(0)), .path = "main.circom", .bytes = bytes };
}

test "lane root dispatch" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}

test "hand-built core program binds and types" {
    // template T() { signal input x; } component main = T();
    const src = testSource("template T() { signal input x; } component main = T();");
    const at: api.Span = .{ .source = src.id, .start = 0, .end = 1 };
    const nodes = [_]api.Node{
        .{ .span = at, .data = .{ .declaration = .{ .kind = .signal_input, .name = @fromBackingInt(1), .dimensions = &.{}, .initializer = null } } },
        .{ .span = at, .data = .{ .block = &.{@fromBackingInt(0)} } },
        .{ .span = at, .data = .{ .template = .{ .name = @fromBackingInt(0), .parameters = &.{}, .body = @fromBackingInt(1) } } },
        .{ .span = at, .data = .{ .name = @fromBackingInt(0) } },
        .{ .span = at, .data = .{ .call = .{ .callee = @fromBackingInt(3), .arguments = &.{} } } },
        .{ .span = at, .data = .{ .main = .{ .public_inputs = &.{}, .initializer = @fromBackingInt(4) } } },
    };
    const input: api.Program = .{ .sources = &.{src}, .names = &.{ "T", "x" }, .nodes = &nodes, .roots = &.{ @fromBackingInt(2), @fromBackingInt(5) } };
    var typed = try analyze(std.testing.allocator, input);
    defer typed.deinit();
    try std.testing.expectEqual(@as(usize, 1), typed.value.bindings.len);
    try std.testing.expectEqual(api.Knownness.unknown, typed.value.bindings[0].knownness);
    try std.testing.expectEqual(api.Type.signal, typed.value.types[typed.value.bindings[0].value_type.index()]);
}

test "malformed node references fail closed" {
    const src = testSource("x");
    const at: api.Span = .{ .source = src.id, .start = 0, .end = 1 };
    const nodes = [_]api.Node{.{ .span = at, .data = .{ .main = .{ .public_inputs = &.{}, .initializer = @fromBackingInt(9) } } }};
    var report: Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try std.testing.expectError(error.InvalidSource, analyzeReport(std.testing.allocator, .{ .sources = &.{src}, .names = &.{}, .nodes = &nodes, .roots = &.{@fromBackingInt(0)} }, &report));
    try std.testing.expectEqual(Code.malformed_program, report.code);
}

test "cyclic expressions exhaust the depth limit" {
    const src = testSource("x");
    const at: api.Span = .{ .source = src.id, .start = 0, .end = 1 };
    const nodes = [_]api.Node{
        .{ .span = at, .data = .{ .unary = .{ .op = .negate, .operand = @fromBackingInt(0) } } },
        .{ .span = at, .data = .{ .main = .{ .public_inputs = &.{}, .initializer = @fromBackingInt(0) } } },
    };
    var report: Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try std.testing.expectError(error.CapacityExceeded, analyzeReport(std.testing.allocator, .{ .sources = &.{src}, .names = &.{}, .nodes = &nodes, .roots = &.{@fromBackingInt(1)} }, &report));
    try std.testing.expectEqual(Code.capacity, report.code);
}

test "an indexed scope finds what a linear scan finds through shadowing, pops and restores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const Entry = struct { name: api.NameId, value: u32 };
    var scope: Scope(Entry) = .{};
    var saved: std.ArrayList(struct { entries: []const Entry, marks: []const usize }) = .empty;
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    try scope.push(gpa);
    for (0..20_000) |step| {
        switch (random.uintLessThan(u8, 16)) {
            0 => try scope.push(gpa),
            1 => if (scope.marks.items.len > 1) scope.pop(),
            // The if statement's copy, then its restore once a branch has changed only values.
            2 => try saved.append(gpa, .{ .entries = try gpa.dupe(Entry, scope.entries.items), .marks = try gpa.dupe(usize, scope.marks.items) }),
            3 => if (saved.pop()) |before| if (std.mem.eql(usize, before.marks, scope.marks.items) and before.entries.len <= scope.entries.items.len and for (before.entries, scope.entries.items[0..before.entries.len]) |a, b| {
                if (a.name != b.name) break false;
            } else true) try scope.restore(gpa, before.entries),
            4 => if (scope.entries.items.len > 0) {
                scope.entries.items[random.uintLessThan(usize, scope.entries.items.len)].value +%= 1;
            },
            else => try scope.append(gpa, .{ .name = @fromBackingInt(random.uintLessThan(u32, 300)), .value = @intCast(step) }),
        }
        const name: api.NameId = @fromBackingInt(random.uintLessThan(u32, 300));
        const start = scope.marks.items[scope.marks.items.len - 1];
        var expected: ?usize = null;
        var index = scope.entries.items.len;
        while (index > 0) {
            index -= 1;
            if (scope.entries.items[index].name == name) {
                expected = index;
                break;
            }
        }
        const found = scope.find(name);
        try std.testing.expectEqual(expected, if (found) |entry| entry - scope.entries.items.ptr else null);
        try std.testing.expectEqual(expected != null and expected.? >= start, scope.inInnermost(name));
    }
}
