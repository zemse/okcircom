const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const lexer = @import("lexer");

// Expectations transcribe the pinned parser/src/lang.lalrpop statement, declaration, definition and pragma
// rules. Reading-derived until B04/B22 confirm them against the oracle. Expressions come from the deterministic
// `Expression` adapter below, not B07, which this lane does not import.

/// Caller-owned pool, name table and retained payload storage shared by the fragments under test.
const Pool = struct {
    retained: std.mem.Allocator,
    nodes: std.ArrayList(api.Node) = .empty,
    names: std.ArrayList([]const u8) = .empty,

    fn append(context: *anyopaque, value: api.Node) api.ParseError!api.NodeId {
        const self: *Pool = @ptrCast(@alignCast(context));
        const gpa = self.retained;
        var copy = value;
        switch (copy.data) {
            .call => |*call| call.arguments = try gpa.dupe(api.NodeId, call.arguments),
            .block => |*items| items.* = try gpa.dupe(api.NodeId, items.*),
            .declaration => |*declaration| {
                declaration.dimensions = try gpa.dupe(api.NodeId, declaration.dimensions);
                declaration.tags = try gpa.dupe(api.NameId, declaration.tags);
            },
            .log_statement, .initialization, .tuple => |*items| items.* = try gpa.dupe(api.NodeId, items.*),
            .template => |*template| template.parameters = try gpa.dupe(api.NameId, template.parameters),
            .function => |*function| function.parameters = try gpa.dupe(api.NameId, function.parameters),
            .bus_definition => |*bus| bus.parameters = try gpa.dupe(api.NameId, bus.parameters),
            .main => |*main| main.public_inputs = try gpa.dupe(api.NameId, main.public_inputs),
            else => {},
        }
        const id = try api.NodeId.fromIndex(self.nodes.items.len);
        try self.nodes.append(gpa, copy);
        return id;
    }

    fn intern(context: *anyopaque, bytes: []const u8) api.ParseError!api.NameId {
        const self: *Pool = @ptrCast(@alignCast(context));
        for (self.names.items, 0..) |spelling, index| if (std.mem.eql(u8, spelling, bytes)) return api.NameId.fromIndex(index);
        const id = try api.NameId.fromIndex(self.names.items.len);
        try self.names.append(self.retained, try self.retained.dupe(u8, bytes));
        return id;
    }

    fn lookup(context: *anyopaque, id: api.NameId) []const u8 {
        const self: *Pool = @ptrCast(@alignCast(context));
        return self.names.items[id.index()];
    }

    fn node(self: *const Pool, id: api.NodeId) api.Node {
        return self.nodes.items[id.index()];
    }

    fn name(self: *const Pool, id: api.NameId) []const u8 {
        return self.names.items[id.index()];
    }
};

/// Injected stand-in for B07: `operand (op operand)*` with one left-associative tier, where an operand is a
/// number, `-operand`, a parenthesized expression, a call, or a name with `[index]`/`.member` accesses. It
/// stops at the first token that cannot extend the expression and rejects strings, as the contract requires.
const Expression = struct {
    calls: usize = 0,

    fn parse(state: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        const self: *Expression = @ptrCast(@alignCast(state));
        self.calls += 1;
        return (try expression(context)).node;
    }

    const Result = struct { node: api.NodeId, first: usize, last: usize };

    fn spellingAt(context: *api.ParseContext) api.ParseError!?lexer.Spelling {
        const cursor = context.cursor;
        if (cursor.position >= cursor.tokens.len) return error.InvalidSource;
        return lexer.spelling(context.sources[0], cursor.tokens[cursor.position]) catch error.InvalidSource;
    }

    fn append(context: *api.ParseContext, first: usize, last: usize, data: @FieldType(api.Node, "data")) api.ParseError!Result {
        const tokens = context.cursor.tokens;
        const span: api.Span = .{ .source = tokens[first].span.source, .start = tokens[first].span.start, .end = tokens[last].span.end };
        return .{ .node = try context.sink.append(.{ .span = span, .data = data }), .first = first, .last = last };
    }

    fn expect(context: *api.ParseContext, value: lexer.Spelling) api.ParseError!usize {
        if (try spellingAt(context) != value) return error.InvalidSource;
        context.cursor.position += 1;
        return context.cursor.position - 1;
    }

    fn expression(context: *api.ParseContext) api.ParseError!Result {
        var left = try operand(context);
        while (try spellingAt(context)) |value| {
            const op: api.Operator = switch (value) {
                .@"+" => .add,
                .@"-" => .sub,
                .@"*" => .mul,
                .@"/" => .field_div,
                .@"**" => .power,
                .@"<" => .less,
                .@">" => .greater,
                .@"==" => .equal,
                .@"&&" => .logical_and,
                else => break,
            };
            context.cursor.position += 1;
            const right = try operand(context);
            left = try append(context, left.first, right.last, .{ .binary = .{ .op = op, .left = left.node, .right = right.node } });
        }
        return left;
    }

    fn operand(context: *api.ParseContext) api.ParseError!Result {
        const cursor = context.cursor;
        const first = cursor.position;
        if (first >= cursor.tokens.len) return error.InvalidSource;
        const token = cursor.tokens[first];
        switch (token.kind) {
            .number => {
                cursor.position += 1;
                return append(context, first, first, .{ .number = token.span });
            },
            .identifier => {
                cursor.position += 1;
                const name = try context.names.internFn(context.names.context, token.span.bytes(context.sources[0]) catch return error.InvalidSource);
                var result = try append(context, first, first, .{ .name = name });
                if (try spellingAt(context) == .@"(") {
                    cursor.position += 1;
                    var arguments: std.ArrayList(api.NodeId) = .empty;
                    defer arguments.deinit(context.scratch_allocator);
                    if (try spellingAt(context) != .@")") while (true) {
                        try arguments.append(context.scratch_allocator, (try expression(context)).node);
                        if (try spellingAt(context) != .@",") break;
                        cursor.position += 1;
                    };
                    const close = try expect(context, .@")");
                    return append(context, first, close, .{ .call = .{ .callee = result.node, .arguments = arguments.items } });
                }
                while (try spellingAt(context)) |value| switch (value) {
                    .@"[" => {
                        cursor.position += 1;
                        const index = try expression(context);
                        const close = try expect(context, .@"]");
                        result = try append(context, first, close, .{ .index = .{ .base = result.node, .index = index.node } });
                    },
                    .@"." => {
                        cursor.position += 1;
                        const member = cursor.tokens[cursor.position];
                        if (member.kind != .identifier) return error.InvalidSource;
                        cursor.position += 1;
                        const member_name = try context.names.internFn(context.names.context, member.span.bytes(context.sources[0]) catch return error.InvalidSource);
                        result = try append(context, first, cursor.position - 1, .{ .member = .{ .base = result.node, .name = member_name } });
                    },
                    else => break,
                };
                return result;
            },
            else => {},
        }
        switch ((try spellingAt(context)) orelse return error.InvalidSource) {
            .@"-" => {
                cursor.position += 1;
                const inner = try operand(context);
                return append(context, first, inner.last, .{ .unary = .{ .op = .negate, .operand = inner.node } });
            },
            .@"(" => {
                cursor.position += 1;
                const inner = try expression(context);
                const close = try expect(context, .@")");
                return .{ .node = inner.node, .first = first, .last = close };
            },
            else => return error.InvalidSource,
        }
    }
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    pool: Pool,
    expression: Expression,
    sources: [1]api.Source,
    cursor: api.TokenCursor,

    /// `allocator` backs the pool and the scratch allocator; tokens come from a separate testing allocation.
    fn init(self: *Fixture, allocator: std.mem.Allocator, bytes: []const u8) !void {
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        self.pool = .{ .retained = self.arena.allocator() };
        self.expression = .{};
        self.sources = .{.{ .id = @fromBackingInt(@intCast(0)), .path = "fixture.circom", .bytes = bytes }};
        var tokens = try lexer.tokenize(std.testing.allocator, self.sources[0]);
        defer tokens.deinit();
        self.cursor = .{ .tokens = try self.arena.allocator().dupe(api.Token, tokens.value) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }

    fn context(self: *Fixture, scratch: std.mem.Allocator) api.ParseContext {
        return .{
            .scratch_allocator = scratch,
            .cursor = &self.cursor,
            .sink = .{ .context = &self.pool, .appendFn = Pool.append },
            .sources = &self.sources,
            .names = .{ .context = &self.pool, .internFn = Pool.intern, .lookupFn = Pool.lookup },
            .expression = .{ .context = &self.expression, .parseFn = Expression.parse },
        };
    }

    fn rest(self: *const Fixture) []const u8 {
        const token = self.cursor.tokens[self.cursor.position];
        return self.sources[0].bytes[token.span.start..];
    }

    fn text(self: *const Fixture, id: api.NodeId) ![]const u8 {
        return self.pool.node(id).span.bytes(self.sources[0]);
    }

    fn list(self: *const Fixture, out: *std.ArrayList(u8), head: []const u8, items: []const api.NodeId) anyerror!void {
        try out.print(std.testing.allocator, "({s}", .{head});
        for (items) |item| {
            try out.append(std.testing.allocator, ' ');
            try self.render(out, item);
        }
        try out.append(std.testing.allocator, ')');
    }

    fn names(self: *const Fixture, out: *std.ArrayList(u8), items: []const api.NameId) !void {
        try out.append(std.testing.allocator, '(');
        for (items, 0..) |item, index| {
            if (index > 0) try out.append(std.testing.allocator, ' ');
            try out.appendSlice(std.testing.allocator, self.pool.name(item));
        }
        try out.append(std.testing.allocator, ')');
    }

    /// S-expression rendering. Assignments render as `(op target value)` whatever the source direction.
    fn render(self: *const Fixture, out: *std.ArrayList(u8), id: api.NodeId) anyerror!void {
        const gpa = std.testing.allocator;
        const source = self.sources[0];
        switch (self.pool.node(id).data) {
            .number, .string => |span| try out.appendSlice(gpa, try span.bytes(source)),
            .literal => |value| try out.print(gpa, "#{d}", .{std.mem.readInt(u256, &value.little_endian, .little)}),
            .name => |name| try out.appendSlice(gpa, self.pool.name(name)),
            .unary => |unary| try self.list(out, "-", &.{unary.operand}),
            .initialization => |items| try self.list(out, "init", items),
            .tuple => |items| try self.list(out, "tuple", items),
            .binary => |binary| try self.list(out, symbol(binary.op), &.{ binary.left, binary.right }),
            .call => |call| {
                try out.print(gpa, "(call {s}", .{try self.text(call.callee)});
                for (call.arguments) |argument| {
                    try out.append(gpa, ' ');
                    try self.render(out, argument);
                }
                try out.append(gpa, ')');
            },
            .index => |index| try self.list(out, "[]", &.{ index.base, index.index }),
            .member => |member| {
                try out.appendSlice(gpa, "(. ");
                try self.render(out, member.base);
                try out.print(gpa, " {s})", .{self.pool.name(member.name)});
            },
            .block => |items| try self.list(out, "block", items),
            .declaration => |declaration| {
                try out.print(gpa, "({s} {s}", .{ @tagName(declaration.kind), self.pool.name(declaration.name) });
                if (declaration.bus) |bus| {
                    try out.appendSlice(gpa, " bus=");
                    try self.render(out, bus);
                }
                if (declaration.tags.len > 0) {
                    try out.append(gpa, ' ');
                    try self.names(out, declaration.tags);
                }
                for (declaration.dimensions) |dimension| {
                    try out.appendSlice(gpa, " [");
                    try self.render(out, dimension);
                    try out.append(gpa, ']');
                }
                if (declaration.initializer) |initializer| {
                    try out.appendSlice(gpa, " = ");
                    try self.render(out, initializer);
                }
                try out.append(gpa, ')');
            },
            .assignment => |assignment| try self.list(out, switch (assignment.kind) {
                .variable => "=",
                .witness_left => "<--",
                .witness_right => "-->",
                .constrain_left => "<==",
                .constrain_right => "==>",
            }, &.{ assignment.target, assignment.value }),
            .constraint => |constraint| try self.list(out, "===", &.{ constraint.left, constraint.right }),
            .if_statement => |statement| if (statement.no) |no|
                try self.list(out, "if", &.{ statement.condition, statement.yes, no })
            else
                try self.list(out, "if", &.{ statement.condition, statement.yes }),
            .while_statement => |statement| try self.list(out, "while", &.{ statement.condition, statement.body }),
            .for_statement => |statement| try self.list(out, "for", &.{ statement.initializer, statement.condition, statement.step, statement.body }),
            .return_statement => |value| try self.list(out, "return", &.{value.?}),
            .assert_statement => |value| try self.list(out, "assert", &.{value}),
            .log_statement => |arguments| try self.list(out, "log", arguments),
            .template => |template| {
                try out.print(gpa, "(template {s}{s}{s}{s} ", .{ if (template.custom) "custom " else "", if (template.extern_c) "extern_c " else "", if (template.parallel) "parallel " else "", self.pool.name(template.name) });
                try self.names(out, template.parameters);
                try out.append(gpa, ' ');
                try self.render(out, template.body);
                try out.append(gpa, ')');
            },
            .bus_definition => |bus| {
                try out.print(gpa, "(bus {s} ", .{self.pool.name(bus.name)});
                try self.names(out, bus.parameters);
                try out.append(gpa, ' ');
                try self.render(out, bus.body);
                try out.append(gpa, ')');
            },
            .function => |function| {
                try out.print(gpa, "(function {s} ", .{self.pool.name(function.name)});
                try self.names(out, function.parameters);
                try out.append(gpa, ' ');
                try self.render(out, function.body);
                try out.append(gpa, ')');
            },
            .main => |main| {
                try out.appendSlice(gpa, "(main ");
                try self.names(out, main.public_inputs);
                try out.append(gpa, ' ');
                try self.render(out, main.initializer);
                try out.append(gpa, ')');
            },
            .pragma => |span| try out.print(gpa, "(pragma {s})", .{try span.bytes(source)}),
            .include => |span| try out.print(gpa, "(include {s})", .{try span.bytes(source)}),
            else => return error.UnexpectedNode,
        }
    }
};

fn symbol(op: api.Operator) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .field_div => "/",
        .integer_div => "\\",
        .remainder => "%",
        .power => "**",
        .shift_left => "<<",
        .shift_right => ">>",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .less => "<",
        .greater => ">",
        .equal => "==",
        .logical_and => "&&",
        else => "?",
    };
}

/// Parses `bytes` as a program and checks the rendered roots, one per line, with depth restored.
fn expectProgram(bytes: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(gpa, bytes);
    defer fixture.deinit();
    var context = fixture.context(gpa);
    var roots = try lane.parseProgram(gpa, &context);
    defer roots.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (roots.value, 0..) |root, index| {
        if (index > 0) try out.append(gpa, '\n');
        try fixture.render(&out, root);
    }
    try std.testing.expectEqualStrings(expected, out.items);
    try std.testing.expectEqual(.eof, fixture.cursor.tokens[fixture.cursor.position].kind);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

/// Parses `body` as the statements of a block and checks the rendered block.
fn expectBody(body: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try std.fmt.allocPrint(gpa, "template T() {{ {s} }}", .{body});
    defer gpa.free(bytes);
    const tree = try std.fmt.allocPrint(gpa, "(template T () (block {s}))", .{expected});
    defer gpa.free(tree);
    try expectProgram(bytes, tree);
}

/// Parses one statement and checks the rendered node and the unconsumed rest.
fn expectStatement(bytes: []const u8, tree: []const u8, rest: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parseStatement(&context);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try fixture.render(&out, root);
    try std.testing.expectEqualStrings(tree, out.items);
    try std.testing.expectEqualStrings(rest, fixture.rest());
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

/// Expects a program failure with a diagnostic of `kind` whose span text starts at `at`.
fn expectFailure(bytes: []const u8, err: api.ParseError, kind: @FieldType(api.Diagnostic, "kind"), at: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(err, lane.parseProgramReport(std.testing.allocator, &context, &diagnostic));
    try std.testing.expectEqual(kind, diagnostic.kind);
    const span = diagnostic.span.?;
    try std.testing.expectEqualStrings(at, bytes[span.start..][0..at.len]);
    try std.testing.expect(diagnostic.message.len > 0);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

/// `expectFailure` for statements inside a template body.
fn expectBodyFailure(body: []const u8, err: api.ParseError, kind: @FieldType(api.Diagnostic, "kind"), at: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try std.fmt.allocPrint(gpa, "template T() {{ {s} }}", .{body});
    defer gpa.free(bytes);
    try expectFailure(bytes, err, kind, at);
}

test "lane is implemented" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
}

test "a core program keeps its items in source order" {
    try expectProgram(
        \\pragma circom 2.1.6;
        \\include "lib/a.circom";
        \\include "b.circom";
        \\function sq(x) { return x * x; }
        \\template Mul(n) {
        \\    signal input a[n];
        \\    signal output c;
        \\    var acc = 1;
        \\    for (var i = 0; i < n; i += 1) { acc *= a[i]; }
        \\    c <-- acc;
        \\    c === acc;
        \\}
        \\template Empty() {}
        \\component main {public [a]} = Mul(sq(2));
    ,
        \\(pragma 2.1.6)
        \\(include "lib/a.circom")
        \\(include "b.circom")
        \\(function sq (x) (block (return (* x x))))
        \\(template Mul (n) (block (signal_input a [n]) (signal_output c) (variable acc = 1) (for (variable i = 0) (< i n) (= i (+ i 1)) (block (= acc (* acc ([] a i))))) (<-- c acc) (=== c acc)))
        \\(template Empty () (block))
        \\(main (a) (call Mul (call sq 2)))
    );
    try expectProgram("", "");
    try expectProgram("component main = T();", "(main () (call T))");
    try expectProgram("template A() {} template B(x, y) {} function f() { return 0; }", "(template A () (block))\n(template B (x y) (block))\n(function f () (block (return 0)))");
}

test "declarations: kinds, dimensions and initializers" {
    try expectBody("var x;", "(variable x)");
    try expectBody("var x = 1;", "(variable x = 1)");
    try expectBody("var x[2][n + 1] = y;", "(variable x [2] [(+ n 1)] = y)");
    try expectBody("signal input in[2];", "(signal_input in [2])");
    try expectBody("signal output out;", "(signal_output out)");
    try expectBody("signal s;", "(signal_internal s)");
    try expectBody("component c = T(1);", "(component c = (call T 1))");
    try expectBody("component c[n];", "(component c [n])");
}

test "declarations split per symbol in source order" {
    // `split_declaration_into_single_nodes`: each symbol is a declaration, followed by the substitution of an
    // initialized signal. Var and component initializers stay on their declaration node.
    try expectBody("var a, b = 2, c[3];", "(variable a) (variable b = 2) (variable c [3])");
    try expectBody("component a, b = T();", "(component a) (component b = (call T))");
    try expectBody("signal input a, b;", "(signal_input a) (signal_input b)");
    try expectBody("signal output o <== a * b;", "(signal_output o) (<== o (* a b))");
    try expectBody("signal s[2] <-- x;", "(signal_internal s [2]) (<-- s x)");
    try expectBody("signal a, b <== x, c;", "(signal_internal a) (signal_internal b) (<== b x) (signal_internal c)");
    try expectBody("signal a <-- x, b <-- y;", "(signal_internal a) (<-- a x) (signal_internal b) (<-- b y)");
}

test "every node of a split declaration spans the declaration without its semicolon" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "{ signal output o[2] <== x, p ; }");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parseStatement(&context);
    const items = fixture.pool.node(root).data.block;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    for (items) |item| try std.testing.expectEqualStrings("signal output o[2] <== x, p", try fixture.text(item));
    const assignment = fixture.pool.node(items[1]).data.assignment;
    try std.testing.expectEqualStrings("o", try fixture.text(assignment.target));
    try std.testing.expectEqualStrings("x", try fixture.text(assignment.value));
    try std.testing.expectEqualStrings("{ signal output o[2] <== x, p ; }", try fixture.text(root));
}

test "assignments and constraints" {
    try expectStatement("a = b;", "(= a b)", "");
    try expectStatement("a <-- b;", "(<-- a b)", "");
    try expectStatement("c.in[i] <== x * y;", "(<== ([] (. c in) i) (* x y))", "");
    try expectStatement("x * y --> c.out;", "(--> (. c out) (* x y))", "");
    try expectStatement("x ==> out[0];", "(==> ([] out 0) x)", "");
    try expectStatement("a * b === c + 1;", "(=== (* a b) (+ c 1))", "");
    try expectStatement("a = b; c", "(= a b)", "c");
}

test "compound assignments desugar into a fresh variable parse" {
    // `assign_with_op_shortcut`: `x op= e` becomes `x = x op e`, re-parsing the variable for the operand.
    const cases = [_][2][]const u8{
        .{ "x += 1;", "(= x (+ x 1))" },
        .{ "x -= 1;", "(= x (- x 1))" },
        .{ "x *= y;", "(= x (* x y))" },
        .{ "x /= y;", "(= x (/ x y))" },
        .{ "x \\= y;", "(= x (\\ x y))" },
        .{ "x %= y;", "(= x (% x y))" },
        .{ "x **= y;", "(= x (** x y))" },
        .{ "x <<= y;", "(= x (<< x y))" },
        .{ "x >>= y;", "(= x (>> x y))" },
        .{ "x &= y;", "(= x (& x y))" },
        .{ "x |= y;", "(= x (| x y))" },
        .{ "x ^= y;", "(= x (^ x y))" },
        .{ "a[i].b += c;", "(= (. ([] a i) b) (+ (. ([] a i) b) c))" },
    };
    for (cases) |case| try expectStatement(case[0], case[1], "");

    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "a[i] += c;");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parseStatement(&context);
    const assignment = fixture.pool.node(root).data.assignment;
    const binary = fixture.pool.node(assignment.value).data.binary;
    try std.testing.expect(binary.left != assignment.target);
    // The operand takes the statement meta, as `assign_with_op_shortcut` gives it.
    try std.testing.expectEqualStrings("a[i] += c", try fixture.text(binary.left));
    try std.testing.expectEqualStrings("a[i] += c", try fixture.text(assignment.value));
    try std.testing.expectEqualStrings("a[i] += c", try fixture.text(root));
}

test "control flow statements" {
    try expectStatement("if (a) x = 1;", "(if a (= x 1))", "");
    try expectStatement("if (a) x = 1; else x = 2;", "(if a (= x 1) (= x 2))", "");
    try expectStatement("if (a) { x = 1; } else if (b) { x = 2; } else { x = 3; }", "(if a (block (= x 1)) (if b (block (= x 2)) (block (= x 3))))", "");
    try expectStatement("while (i < n) i += 1;", "(while (< i n) (= i (+ i 1)))", "");
    try expectStatement("for (i = 0; i < n; i += 1) { s += i; }", "(for (= i 0) (< i n) (= i (+ i 1)) (block (= s (+ s i))))", "");
    try expectStatement("for (var i = 0; i < n; i = i + 1) s = s + i;", "(for (variable i = 0) (< i n) (= i (+ i 1)) (= s (+ s i)))", "");
    try expectStatement("return a + 1;", "(return (+ a 1))", "");
    try expectStatement("assert(a == b);", "(assert (== a b))", "");
    try expectStatement("log(a, b + 1);", "(log a (+ b 1))", "");
    try expectStatement("log();", "(log)", "");
    try expectStatement("{ var x; { x = 1; } }", "(block (variable x) (block (= x 1)))", "");
    try expectStatement("{}", "(block)", "");
}

test "statement spans follow the reference metas" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator,
        \\{ a <== b ; c === d ; return e ; assert ( f ) ; log ( g ) ; if ( h ) i = 1 ; else { } for ( j = 0 ; j < 1 ; j += 1 ) k = 1 ; }
    );
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const items = fixture.pool.node(try lane.parseStatement(&context)).data.block;
    const expected = [_][]const u8{
        "a <== b", // ParseSubstitution meta stops before Semicolon.
        "c === d ;", // The constraint, return, assert and log metas include it.
        "return e ;",
        "assert ( f ) ;",
        "log ( g ) ;",
        "if ( h ) i = 1 ; else { }",
        "for ( j = 0 ; j < 1 ; j += 1 ) k = 1 ;",
    };
    try std.testing.expectEqual(expected.len, items.len);
    for (items, expected) |item, text| try std.testing.expectEqualStrings(text, try fixture.text(item));
    const loop = fixture.pool.node(items[6]).data.for_statement;
    try std.testing.expectEqualStrings("k = 1", try fixture.text(loop.body));
    try std.testing.expectEqualStrings("j += 1", try fixture.text(loop.step));
}

test "definition, pragma, include and main spans" {
    const bytes =
        \\pragma circom 2 . 0 . 3 ;
        \\include "x.circom" ;
        \\template T ( a ) { }
        \\component main { public [ a ] } = T ( 1 ) ;
    ;
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var roots = try lane.parseProgram(std.testing.allocator, &context);
    defer roots.deinit();
    const expected = [_][]const u8{ "pragma circom 2 . 0 . 3 ;", "include \"x.circom\" ;", "template T ( a ) { }", "component main { public [ a ] } = T ( 1 ) ;" };
    for (roots.value, expected) |root, text| try std.testing.expectEqualStrings(text, try fixture.text(root));
    try std.testing.expectEqualStrings("2 . 0 . 3", try fixture.pool.node(roots.value[0]).data.pragma.bytes(fixture.sources[0]));
    try std.testing.expectEqualStrings("\"x.circom\"", try fixture.pool.node(roots.value[1]).data.include.bytes(fixture.sources[0]));
    for (fixture.pool.nodes.items) |node| try std.testing.expectEqual(fixture.sources[0].id, node.span.source);
}

test "circom quirk: top-level items come in pragma, include, definition, main order" {
    // ParseAst (lang.lalrpop:86-87) is ParsePragma* ParseInclude* ParseDefinition* ParseMainComponent?.
    try expectFailure("include \"a\"; pragma circom 2.0.0;", error.InvalidSource, .invalid_source, "pragma");
    try expectFailure("template T() {} include \"a\";", error.InvalidSource, .invalid_source, "include");
    try expectFailure("template T() {} pragma circom 2.0.0;", error.InvalidSource, .invalid_source, "pragma");
    try expectFailure("component main = T(); template T() {}", error.InvalidSource, .invalid_source, "template");
    try expectFailure("component main = T(); component main = T();", error.InvalidSource, .invalid_source, "component");
    try expectFailure("component c = T();", error.InvalidSource, .invalid_source, "c");
    try expectFailure("var x;", error.InvalidSource, .invalid_source, "var");
    try expectProgram("pragma circom 2.0.0; include \"a\"; include \"b\";", "(pragma 2.0.0)\n(include \"a\")\n(include \"b\")");
}

test "circom quirk: a pragma circom newer than 2.2.3, or of another major, is rejected" {
    // parser/src/lib.rs check_number_version: the same major, then minor and patch no newer than the compiler's.
    try expectProgram("pragma circom 2.2.3;", "(pragma 2.2.3)");
    try expectProgram("pragma circom 2.2.0;", "(pragma 2.2.0)");
    try expectProgram("pragma circom 2.1.9;", "(pragma 2.1.9)");
    try expectProgram("pragma circom 2.0.0;", "(pragma 2.0.0)");
    try expectFailure("pragma circom 2.2.4;", error.InvalidSource, .invalid_source, "2.2.4");
    try expectFailure("pragma circom 2.3.0;", error.InvalidSource, .invalid_source, "2.3.0");
    try expectFailure("pragma circom 3.0.0;", error.InvalidSource, .invalid_source, "3.0.0");
    try expectFailure("pragma circom 1.9.9;", error.InvalidSource, .invalid_source, "1.9.9");
    try expectFailure("pragma circom 2.2.4; template T() {}", error.InvalidSource, .invalid_source, "2.2.4");
    // A parse error in the file is reported before the version check.
    try expectFailure("pragma circom 2.2.4; template T() { a <== ; }", error.InvalidSource, .invalid_source, ";");
}

test "circom quirk: two pragma circom directives in one file are rejected" {
    try expectFailure("pragma circom 2.0.0; pragma circom 2.0.0;", error.InvalidSource, .invalid_source, "pragma circom 2.0.0;");
    try expectFailure("pragma circom 2.2.3;\npragma circom 2.1.0; include \"a\";", error.InvalidSource, .invalid_source, "pragma circom 2.1.0");
    // The duplicate is reported before the version check.
    try expectFailure("pragma circom 2.2.4; pragma circom 2.2.4;", error.InvalidSource, .invalid_source, "pragma circom 2.2.4;");
}

test "circom quirk: template parentheses are optional, function parentheses are not" {
    // lang.lalrpop:122 requires "(" for functions; :129 takes ParseParenthesisArguments? for templates.
    try expectProgram("template T { signal input a; }", "(template T () (block (signal_input a)))");
    try expectFailure("function f { return 1; }", error.InvalidSource, .invalid_source, "{");
    try expectFailure("template T(a,) {}", error.InvalidSource, .invalid_source, ")");
    try expectFailure("template T(a b) {}", error.InvalidSource, .invalid_source, "b");
}

test "circom quirk: signal type may precede the signal keyword" {
    // SignalHeader (lang.lalrpop:178-191) also admits ParseSignalType "signal".
    try expectBody("input signal a; output signal b[2];", "(signal_input a) (signal_output b [2])");
    // `input input`: the second `input` is neither `signal` nor a bus type.
    try expectBodyFailure("input input signal a;", error.InvalidSource, .invalid_source, "input");
}

test "circom quirk: a signal declaration list is all <-- or all plain and <==" {
    // SignalSymbol rule (lang.lalrpop:344) mixes plain and <== symbols; SignalSimpleSymbol rule (:351) is all <--.
    try expectBodyFailure("signal a <-- x, b;", error.InvalidSource, .invalid_source, "b;");
    try expectBodyFailure("signal a, b <-- x;", error.InvalidSource, .invalid_source, "b <--");
    try expectBodyFailure("signal a <== x, b <-- y;", error.InvalidSource, .invalid_source, "b <--");
    try expectBodyFailure("signal a = x;", error.InvalidSource, .invalid_source, "= x");
    try expectBodyFailure("var a <== x;", error.InvalidSource, .invalid_source, "<== x");
    try expectBodyFailure("component c <-- T();", error.InvalidSource, .invalid_source, "<--");
}

test "circom quirk: parentheses keep a substitution target but not a compound one" {
    // ParseSubstitution (lang.lalrpop:379) takes a ParseExpression target, and "(" ParseExpression ")" is the
    // inner Variable; the compound rules (:400-440) take a bare ParseVariable.
    try expectStatement("(a) = b;", "(= a b)", "");
    try expectStatement("((c.x[1])) <== b;", "(<== ([] (. c x) 1) b)", "");
    try expectStatement("b ==> (a);", "(==> a b)", "");
    try expectBodyFailure("(a) += b;", error.InvalidSource, .invalid_source, "(a)");
    try expectBodyFailure("(a)++;", error.InvalidSource, .invalid_source, "(a)");
    try expectBodyFailure("a + b += 1;", error.InvalidSource, .invalid_source, "a + b");
    try expectBodyFailure("f(x) *= 2;", error.InvalidSource, .invalid_source, "f(x)");
}

test "circom quirk: for and while bodies cannot be an unbraced if or a declaration" {
    // Both loops take a ParseStatement2 body (lang.lalrpop:495-503), which has no if and no declaration.
    try expectBodyFailure("for (i = 0; i < 2; i += 1) if (a) x = 1;", error.InvalidSource, .invalid_source, "if (a)");
    try expectBodyFailure("while (a) if (b) x = 1;", error.InvalidSource, .invalid_source, "if (b)");
    try expectBodyFailure("while (a) var x;", error.InvalidSource, .invalid_source, "var x");
    try expectBody("while (a) { if (b) x = 1; }", "(while a (block (if b (= x 1))))");
    try expectBody("if (a) while (b) x = 1; else for (i = 0; i < 1; i += 1) x = 2;", "(if a (while b (= x 1)) (for (= i 0) (< i 1) (= i (+ i 1)) (= x 2)))");
}

test "circom quirk: declarations appear only directly in blocks and for initializers" {
    // ParseDeclaration is reachable from ParseStatement3 (lang.lalrpop:547) and the for header (:496) only.
    try expectBodyFailure("if (a) var x = 1;", error.InvalidSource, .invalid_source, "var x");
    try expectBodyFailure("if (a) x = 1; else signal s;", error.InvalidSource, .invalid_source, "signal s");
    try expectBody("for (var i = 0; i < 2; i += 1) {}", "(for (variable i = 0) (< i 2) (= i (+ i 1)) (block))");
    try expectBody("for (signal s; s < 2; s <-- 1) {}", "(for (signal_internal s) (< s 2) (<-- s 1) (block))");
}

test "circom quirk: else binds to the nearest unmatched if" {
    // ParseStmt0NB / ParseStatement1 (lang.lalrpop:478-493) resolve the dangling else.
    try expectStatement("if (a) if (b) x = 1; else x = 2;", "(if a (if b (= x 1) (= x 2)))", "");
    try expectStatement("if (a) { if (b) x = 1; } else x = 2;", "(if a (block (if b (= x 1))) (= x 2))", "");
    try expectStatement("if (a) x = 1; else if (b) x = 2; else x = 3;", "(if a (= x 1) (if b (= x 2) (= x 3)))", "");
}

test "circom quirk: empty, expression and prefix-increment statements are errors" {
    // `! Semicolon` (lang.lalrpop:533), the non-anonymous `lhe ;` arm (:519-529) and `++`/`--` before a
    // variable (:442-456) all push a report.
    try expectBodyFailure(";", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("a;", error.InvalidSource, .invalid_source, "a;");
    try expectBodyFailure("f(x);", error.InvalidSource, .invalid_source, "f(x)");
    try expectBodyFailure("++a;", error.InvalidSource, .invalid_source, "++a");
    try expectBodyFailure("--a;", error.InvalidSource, .invalid_source, "--a");
}

test "circom quirk: a missing semicolon is an error, not a recovery" {
    // The Semicolon nonterminal (lang.lalrpop:29-32) records MissingSemicolon instead of accepting.
    try expectBodyFailure("a = b }", error.InvalidSource, .invalid_source, "}");
    try expectBodyFailure("var x }", error.InvalidSource, .invalid_source, "}");
    try expectBodyFailure("a === b }", error.InvalidSource, .invalid_source, "}");
    try expectFailure("pragma circom 2.0.0 include \"a\";", error.InvalidSource, .invalid_source, "include");
    try expectFailure("include \"a\"", error.InvalidSource, .invalid_source, "");
}

test "circom quirk: pragma versions are three decimal SMALL_DECNUMBER components" {
    // Version (lang.lalrpop:860-863) is SMALL_DECNUMBER "." SMALL_DECNUMBER "." SMALL_DECNUMBER, separate
    // tokens; the reference panics on a component above usize.
    try expectProgram("pragma circom 2 .1. 0;", "(pragma 2 .1. 0)");
    try expectProgram("pragma circom 02.01.00;", "(pragma 02.01.00)");
    try expectFailure("pragma circom 2.1;", error.InvalidSource, .invalid_source, ";");
    try expectFailure("pragma circom 2.1.0.1;", error.InvalidSource, .invalid_source, ".1;");
    try expectFailure("pragma circom 0x2.1.0;", error.InvalidSource, .invalid_source, "0x2");
    try expectFailure("pragma circom;", error.InvalidSource, .invalid_source, ";");
    try expectFailure("pragma circom 99999999999999999999.0.0;", error.InvalidSource, .invalid_source, "99999");
    try expectFailure("pragma other;", error.InvalidSource, .invalid_source, "other");
    try expectFailure("pragma \"2.0.0\";", error.InvalidSource, .invalid_source, "\"2");
}

test "circom quirk: the main public list is a non-empty identifier list" {
    // ParsePublicList (lang.lalrpop:100-102) wraps IdentifierListDef (:21-27), which has no empty form.
    try expectProgram("component main {public [a, b]} = T();", "(main (a b) (call T))");
    try expectFailure("component main {public []} = T();", error.InvalidSource, .invalid_source, "]");
    try expectFailure("component main {public [a,]} = T();", error.InvalidSource, .invalid_source, "]");
    try expectFailure("component main {public a} = T();", error.InvalidSource, .invalid_source, "a}");
    try expectFailure("component main {[a]} = T();", error.InvalidSource, .invalid_source, "[a]");
    try expectFailure("component main = T()", error.InvalidSource, .invalid_source, "");
}

test "circom quirk: return needs a value and log admits empty and whole-string arguments" {
    // `"return" ParseExpression Semicolon` (lang.lalrpop:505); ParseStatementLog/LogListable (:539-545, :607-633).
    try expectBodyFailure("return;", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("log(a,);", error.InvalidSource, .invalid_source, ")");
    try expectBodyFailure("log(\"a\" b);", error.InvalidSource, .invalid_source, "b");
    try expectBody("log(a, \"s\"); log(\"s\", a); log(\"v\"); log();", "(log a \"s\") (log \"s\" a) (log \"v\") (log)");
}

test "circom quirk: a for step is a substitution and the header needs both semicolons" {
    // lang.lalrpop:496-500: init and condition end with Semicolon, the step is a bare ParseSubstitution.
    try expectBodyFailure("for (i = 0; i < 2; i += 1;) {}", error.InvalidSource, .invalid_source, ";)");
    try expectBodyFailure("for (i = 0, i < 2; i += 1) {}", error.InvalidSource, .invalid_source, ",");
    try expectBodyFailure("for (i = 0; i < 2; i) {}", error.InvalidSource, .invalid_source, ")");
    try expectBodyFailure("for (i = 0; i < 2; i === 1) {}", error.InvalidSource, .invalid_source, "===");
}

test "custom templates parse with their pragma and modifiers in grammar order" {
    // lang.lalrpop:55 and :129 (B42); the semantic stage checks the pragma chain and the body.
    try expectProgram("pragma custom_templates;", "(pragma custom_templates)");
    try expectProgram("template custom T() {}", "(template custom T () (block))");
    try expectProgram("template extern_c T() {}", "(template extern_c T () (block))");
    try expectProgram("template custom extern_c parallel T(a) {}", "(template custom extern_c parallel T (a) (block))");
    try expectFailure("template parallel custom T() {}", error.InvalidSource, .invalid_source, "custom");
    try expectFailure("template extern_c custom T() {}", error.InvalidSource, .invalid_source, "custom");
    try expectFailure("pragma custom_templates; pragma custom_templates;", error.InvalidSource, .invalid_source, "pragma");
    try expectFailure("pragma circom 2.0.5; pragma custom_templates;", error.InvalidSource, .invalid_source, "2.0.5");
}

test "a template's parameter span is its parentheses, or the gap before its body" {
    var fixture: Fixture = undefined;
    const bytes = "template T  { } template U( a ) { }";
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var roots = try lane.parseProgram(std.testing.allocator, &context);
    defer roots.deinit();
    const first = fixture.pool.node(roots.value[0]).data.template.parameter_span.?;
    const second = fixture.pool.node(roots.value[1]).data.template.parameter_span.?;
    try std.testing.expectEqualStrings("  ", bytes[first.start..first.end]);
    try std.testing.expectEqualStrings("( a )", bytes[second.start..second.end]);
}

test "bus definitions and every BusHeader form parse into bus nodes" {
    // lang.lalrpop:137 and `BusHeader` (:193-232); later stages accept or reject them (B21).
    try expectProgram("bus B() { signal x; }", "(bus B () (block (signal_internal x)))");
    try expectProgram("bus P(n) { signal a[n]; B b; }", "(bus P (n) (block (signal_internal a [n]) (signal_internal b bus=B)))");
    try expectProgram("bus Q { signal x; }", "(bus Q () (block (signal_internal x)))");
    try expectBody("B x;", "(signal_internal x bus=B)");
    try expectBody("B(1, f(2)) output x;", "(signal_output x bus=(call B 1 (call f 2)))");
    try expectBody("B {binary} x;", "(signal_internal x bus=B (binary))");
    try expectBody("input B() b[2];", "(signal_input b bus=(call B) [2])");
    try expectBody("output B b <== c;", "(signal_output b bus=B) (<== b c)");
    try expectBody("B input {t} x, y;", "(signal_input x bus=B (t)) (signal_input y bus=B (t))");
    try expectBodyFailure("input B(1 b;", error.InvalidSource, .invalid_source, "b");
}

test "feature syntax parses into its nodes for later stages to accept or reject" {
    try expectProgram("template parallel T() {}", "(template parallel T () (block))");
    try expectBody("signal {binary} x; signal input {a, b} x[2];", "(signal_internal x (binary)) (signal_input x (a b) [2])");
    try expectBody("signal output {t} y <== z;", "(signal_output y (t)) (<== y z)");
    // `split_declaration_into_single_nodes_and_multisubstitution`: declarations, then one multiple substitution.
    try expectBody("var (a, b) = c;", "(variable a) (variable b) (= (tuple a b) c)");
    try expectBody("signal (a, b[2]) <== f();", "(signal_internal a) (signal_internal b [2]) (<== (tuple a b) (call f))");
    try expectBody("component (a);", "(component a)");
    try expectBody("var (a) = 1;", "(variable a) (= a 1)");
    try expectBody("signal input {t} (a, b);", "(signal_input a (t)) (signal_input b (t))");
    // `ast_shortcuts::plusplus`/`subsub`.
    try expectBody("x++; c.a[1]--;", "(= x (+ x #1)) (= ([] (. c a) 1) (- ([] (. c a) 1) #1))");
    // `MultSubstitution` targets stay assignments; semantic analysis accepts tuples and rejects the rest.
    try expectBody("a + b <== c;", "(<== (+ a b) c)");
    try expectBody("c --> f(x);", "(--> (call f x) c)");
    try expectBody("for (var i = 0, j = 0; i < 2; i += 1) {}", "(for (init (variable i = 0) (variable j = 0)) (< i 2) (= i (+ i 1)) (block))");
    try expectBody("for (signal s <== 1; s < 2; s <-- 1) {}", "(for (init (signal_internal s) (<== s 1)) (< s 2) (<-- s 1) (block))");

    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "var a, b; x");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const node = try lane.parseStatement(&context);
    try std.testing.expectEqualStrings("var a, b", try fixture.text(node));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try fixture.render(&out, node);
    try std.testing.expectEqualStrings("(init (variable a) (variable b))", out.items);
    try std.testing.expectEqualStrings("x", fixture.rest());
    try expectStatement("var a = 1; x", "(variable a = 1)", "x");
}

test "a missing expression adapter is unsupported" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "template T() { a <== b; }");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    context.expression = null;
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(error.UnsupportedFeature, lane.parseProgramReport(std.testing.allocator, &context, &diagnostic));
    try std.testing.expectEqualStrings("a", try diagnostic.span.?.bytes(fixture.sources[0]));
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

test "malformed statements and definitions fail with spans" {
    try expectFailure("template {}", error.InvalidSource, .invalid_source, "{}");
    try expectFailure("template T() signal a;", error.InvalidSource, .invalid_source, "signal");
    try expectFailure("template T() {", error.InvalidSource, .invalid_source, "");
    try expectFailure("template T() { a <== b; ", error.InvalidSource, .invalid_source, "");
    try expectFailure("function f(1) {}", error.InvalidSource, .invalid_source, "1");
    try expectFailure("template T() {} }", error.InvalidSource, .invalid_source, "}");
    try expectFailure("include x;", error.InvalidSource, .invalid_source, "x;");
    try expectFailure("component main = ;", error.InvalidSource, .invalid_source, ";");
    try expectFailure("component main T();", error.InvalidSource, .invalid_source, "T()");
    try expectFailure("\"x\"", error.InvalidSource, .invalid_source, "\"x\"");
    try expectFailure("42", error.InvalidSource, .invalid_source, "42");
    try expectBodyFailure("signal input;", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("var 1;", error.InvalidSource, .invalid_source, "1");
    try expectBodyFailure("var x[2;", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("var a,;", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("component main = T();", error.InvalidSource, .invalid_source, "main");
    try expectBodyFailure("a <== b <== c;", error.InvalidSource, .invalid_source, "<== c");
    try expectBody("a b;", "(signal_internal b bus=a)");
    try expectBodyFailure("a = b c;", error.InvalidSource, .invalid_source, "c;");
    try expectBodyFailure("a < b;", error.InvalidSource, .invalid_source, "a < b");
    try expectBodyFailure("if a { }", error.InvalidSource, .invalid_source, "a");
    try expectBodyFailure("if (a) { } else", error.InvalidSource, .invalid_source, "}");
    try expectBodyFailure("while (a) ;", error.InvalidSource, .invalid_source, ";");
    try expectBodyFailure("assert a;", error.InvalidSource, .invalid_source, "a");
    try expectBodyFailure("assert(a)", error.InvalidSource, .invalid_source, "}");
    try expectBodyFailure("log a;", error.InvalidSource, .invalid_source, "a");
    try expectBodyFailure("else x = 1;", error.InvalidSource, .invalid_source, "else");
    try expectBodyFailure("template U() {}", error.InvalidSource, .invalid_source, "template");
}

test "statement nesting depth is limited and restored" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "{ if (a) { x = 1; } }");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    // The outer block, the if branch, the inner block, and each expression adapter call take a level.
    context.max_depth = 4;
    _ = try lane.parseStatement(&context);
    try std.testing.expectEqual(@as(u32, 0), context.depth);

    fixture.cursor.position = 0;
    context.max_depth = 3;
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(error.CapacityExceeded, lane.parseStatementReport(&context, &diagnostic));
    try std.testing.expectEqual(.capacity, diagnostic.kind);
    try std.testing.expectEqual(@as(u32, 0), context.depth);

    for ([_][]const u8{ "{{{{ }}}}", "if (a) if (b) if (c) if (d) x = 1;", "while (a) while (b) while (c) while (d) x = 1;" }) |bytes| {
        var deep: Fixture = undefined;
        try deep.init(std.testing.allocator, bytes);
        defer deep.deinit();
        var deep_context = deep.context(std.testing.allocator);
        deep_context.max_depth = 3;
        try std.testing.expectError(error.CapacityExceeded, lane.parseStatementReport(&deep_context, &diagnostic));
        try std.testing.expectEqual(.capacity, diagnostic.kind);
        try std.testing.expectEqual(@as(u32, 0), deep_context.depth);
    }
}

test "pathological inputs stay within the depth limit and bounds" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, "template T() ");
    for (0..100_000) |_| try bytes.appendSlice(gpa, "{ if (a) ");
    try expectFailure(bytes.items, error.CapacityExceeded, .capacity, "{");

    bytes.clearRetainingCapacity();
    try bytes.appendSlice(gpa, "template T() { ");
    for (0..20_000) |_| try bytes.appendSlice(gpa, "x += 1; var y[2] = 0; ");
    try bytes.appendSlice(gpa, "}");
    var fixture: Fixture = undefined;
    try fixture.init(gpa, bytes.items);
    defer fixture.deinit();
    var context = fixture.context(gpa);
    var roots = try lane.parseProgram(gpa, &context);
    defer roots.deinit();
    const body = fixture.pool.node(fixture.pool.node(roots.value[0]).data.template.body).data.block;
    try std.testing.expectEqual(@as(usize, 40_000), body.len);
}

test "a cursor without EOF or past the end fails without reading out of bounds" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "template T() { a <== b; }");
    defer fixture.deinit();
    const tokens = fixture.cursor.tokens;
    for (0..tokens.len - 1) |cut| {
        fixture.cursor = .{ .tokens = tokens[0..cut] };
        var context = fixture.context(std.testing.allocator);
        try std.testing.expectError(error.InvalidSource, lane.parseProgram(std.testing.allocator, &context));
        try std.testing.expectEqual(@as(u32, 0), context.depth);
    }
    fixture.cursor = .{ .tokens = tokens, .position = tokens.len + 3 };
    var context = fixture.context(std.testing.allocator);
    try std.testing.expectError(error.InvalidSource, lane.parseStatement(&context));
    fixture.cursor = .{ .tokens = &.{} };
    try std.testing.expectError(error.InvalidSource, lane.parseProgram(std.testing.allocator, &context));
}

test "tokens from an unknown source are rejected" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "template T() {}");
    defer fixture.deinit();
    fixture.sources[0].id = @fromBackingInt(@intCast(3));
    var context = fixture.context(std.testing.allocator);
    try std.testing.expectError(error.InvalidSource, lane.parseProgram(std.testing.allocator, &context));
}

/// Expression adapter that consumes one token on its first call and two on every later call.
const Drifting = struct {
    calls: usize = 0,

    fn parse(state: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        const self: *Drifting = @ptrCast(@alignCast(state));
        self.calls += 1;
        const first = context.cursor.position;
        context.cursor.position += if (self.calls == 2) 2 else 1;
        return context.sink.append(.{ .span = context.cursor.tokens[first].span, .data = .{ .number = context.cursor.tokens[first].span } });
    }
};

/// Expression adapter that consumes nothing.
const Stuck = struct {
    fn parse(_: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        return context.sink.append(.{ .span = context.cursor.tokens[0].span, .data = .{ .number = context.cursor.tokens[0].span } });
    }
};

test "misbehaving expression adapters are rejected" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "x += 1 2;");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var drifting: Drifting = .{};
    context.expression = .{ .context = &drifting, .parseFn = Drifting.parse };
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    // The compound operand is rebuilt from the variable's tokens, not parsed again by the adapter.
    _ = try lane.parseStatementReport(&context, &diagnostic);
    try std.testing.expectEqual(@as(usize, 2), drifting.calls);

    fixture.cursor.position = 0;
    var unused: u8 = 0;
    context.expression = .{ .context = &unused, .parseFn = Stuck.parse };
    try std.testing.expectError(error.InvalidSource, lane.parseStatementReport(&context, &diagnostic));
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

const failure_program =
    \\pragma circom 2.1.0;
    \\include "a.circom";
    \\function f(a, b) { var s[2] = a; log(a, b); return s[0] + b; }
    \\template T(n) {
    \\    signal input a[n], b;
    \\    signal output c <== a[0] * b;
    \\    component k[n];
    \\    for (var i = 0; i < n; i += 1) { if (i > 0) { k[i] = T(i); } else assert(i == 0); }
    \\    while (n > 0) n -= 1;
    \\    c === b;
    \\}
    \\component main {public [a, b]} = T(f(1, 2));
;

fn parseAll(allocator: std.mem.Allocator) !void {
    var fixture: Fixture = undefined;
    try fixture.init(allocator, failure_program);
    defer fixture.deinit();
    var context = fixture.context(allocator);
    var roots = try lane.parseProgram(allocator, &context);
    defer roots.deinit();
    try std.testing.expectEqual(@as(usize, 5), roots.value.len);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

test "allocation failures propagate from the owner, sink, names and scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAll, .{});
}

test "lists use scratch only until the sink copies them" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, failure_program);
    defer fixture.deinit();

    var exhausted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failing = fixture.context(exhausted.allocator());
    try std.testing.expectError(error.OutOfMemory, lane.parseProgram(std.testing.allocator, &failing));

    fixture.cursor.position = 0;
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    var context = fixture.context(scratch_state.allocator());
    var roots = try lane.parseProgram(std.testing.allocator, &context);
    defer roots.deinit();
    _ = scratch_state.reset(.free_all);
    @memset(try scratch_state.allocator().alloc(u8, 1 << 16), 0xaa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    for (roots.value) |root| {
        try fixture.render(&out, root);
        try out.append(std.testing.allocator, '\n');
    }
    try std.testing.expectEqualStrings(
        \\(pragma 2.1.0)
        \\(include "a.circom")
        \\(function f (a b) (block (variable s [2] = a) (log a b) (return (+ ([] s 0) b))))
        \\(template T (n) (block (signal_input a [n]) (signal_input b) (signal_output c) (<== c (* ([] a 0) b)) (component k [n]) (for (variable i = 0) (< i n) (= i (+ i 1)) (block (if (> i 0) (block (= ([] k i) (call T i))) (assert (== i 0))))) (while (> n 0) (= n (- n 1))) (=== c b)))
        \\(main (a b) (call T (call f 1 2)))
        \\
    , out.items);
}

test "names are interned in the shared table" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "template T(a) { signal input a; var T = a; } component main {public [a]} = T(1);");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var roots = try lane.parseProgram(std.testing.allocator, &context);
    defer roots.deinit();
    try std.testing.expectEqual(@as(usize, 2), fixture.pool.names.items.len);
    try std.testing.expectEqualStrings("T", fixture.pool.names.items[0]);
    try std.testing.expectEqualStrings("a", fixture.pool.names.items[1]);
}

test "statements are injectable as the contracted statement fragment" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "{ signal input a; a <== b; }");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const Statement = struct {
        fn parse(_: *anyopaque, inner: *api.ParseContext) api.ParseError!api.NodeId {
            return lane.parseStatement(inner);
        }
    };
    var unused: u8 = 0;
    context.statement = .{ .context = &unused, .parseFn = Statement.parse };
    const root = try context.statement.?.parse(&context);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
    try std.testing.expectEqual(@as(usize, 2), fixture.pool.node(root).data.block.len);
    try std.testing.expectEqual(@as(usize, 2), fixture.expression.calls);
}
