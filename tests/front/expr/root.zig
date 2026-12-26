const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const lexer = @import("lexer");

// Expectations transcribe the pinned parser/src/lang.lalrpop expression tiers (`ParseExpression` through
// `Expression0`). Reading-derived until B04/B22 confirm them against the oracle.

/// Caller-owned pool, name table and retained payload storage shared by the fragment under test.
const Pool = struct {
    retained: std.mem.Allocator,
    nodes: std.ArrayList(api.Node) = .empty,
    names: std.ArrayList([]const u8) = .empty,

    fn append(context: *anyopaque, value: api.Node) api.ParseError!api.NodeId {
        const self: *Pool = @ptrCast(@alignCast(context));
        var copy = value;
        switch (copy.data) {
            .call => |*call| call.arguments = try self.retained.dupe(api.NodeId, call.arguments),
            .array_literal, .tuple => |*items| items.* = try self.retained.dupe(api.NodeId, items.*),
            .anonymous_component => |*anonymous| {
                anonymous.arguments = try self.retained.dupe(api.NodeId, anonymous.arguments);
                anonymous.inputs = try self.retained.dupe(api.ComponentInput, anonymous.inputs);
            },
            else => {},
        }
        const id = try api.NodeId.fromIndex(self.nodes.items.len);
        try self.nodes.append(self.retained, copy);
        return id;
    }

    fn intern(context: *anyopaque, bytes: []const u8) api.ParseError!api.NameId {
        const self: *Pool = @ptrCast(@alignCast(context));
        for (self.names.items, 0..) |name, index| if (std.mem.eql(u8, name, bytes)) return api.NameId.fromIndex(index);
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
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    pool: Pool,
    sources: [1]api.Source,
    cursor: api.TokenCursor,

    /// `allocator` backs the pool and the scratch allocator; tokens come from a separate testing allocation.
    fn init(self: *Fixture, allocator: std.mem.Allocator, bytes: []const u8) !void {
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        self.pool = .{ .retained = self.arena.allocator() };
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
        };
    }

    fn rest(self: *const Fixture) []const u8 {
        const token = self.cursor.tokens[self.cursor.position];
        return self.sources[0].bytes[token.span.start..];
    }

    fn text(self: *const Fixture, id: api.NodeId) ![]const u8 {
        return self.pool.node(id).span.bytes(self.sources[0]);
    }

    fn render(self: *const Fixture, out: *std.ArrayList(u8), id: api.NodeId) !void {
        const gpa = std.testing.allocator;
        switch (self.pool.node(id).data) {
            .number => |span| try out.appendSlice(gpa, try span.bytes(self.sources[0])),
            .name => |name| try out.appendSlice(gpa, self.pool.names.items[name.index()]),
            .unary => |unary| {
                try out.print(gpa, "({s} ", .{symbol(unary.op)});
                try self.render(out, unary.operand);
                try out.append(gpa, ')');
            },
            .binary => |binary| {
                try out.print(gpa, "({s} ", .{symbol(binary.op)});
                try self.render(out, binary.left);
                try out.append(gpa, ' ');
                try self.render(out, binary.right);
                try out.append(gpa, ')');
            },
            .conditional => |conditional| {
                try out.appendSlice(gpa, "(? ");
                try self.render(out, conditional.condition);
                try out.append(gpa, ' ');
                try self.render(out, conditional.yes);
                try out.append(gpa, ' ');
                try self.render(out, conditional.no);
                try out.append(gpa, ')');
            },
            .call => |call| {
                try out.appendSlice(gpa, "(call ");
                try self.render(out, call.callee);
                for (call.arguments) |argument| {
                    try out.append(gpa, ' ');
                    try self.render(out, argument);
                }
                try out.append(gpa, ')');
            },
            .index => |index| {
                try out.appendSlice(gpa, "([] ");
                try self.render(out, index.base);
                try out.append(gpa, ' ');
                try self.render(out, index.index);
                try out.append(gpa, ')');
            },
            .member => |member| {
                try out.appendSlice(gpa, "(. ");
                try self.render(out, member.base);
                try out.print(gpa, " {s})", .{self.pool.names.items[member.name.index()]});
            },
            .underscore => try out.append(gpa, '_'),
            .parallel => |operand| {
                try out.appendSlice(gpa, "(parallel ");
                try self.render(out, operand);
                try out.append(gpa, ')');
            },
            .array_literal, .tuple => |items| {
                try out.appendSlice(gpa, if (self.pool.node(id).data == .tuple) "(tuple" else "(array");
                for (items) |item| {
                    try out.append(gpa, ' ');
                    try self.render(out, item);
                }
                try out.append(gpa, ')');
            },
            .anonymous_component => |anonymous| {
                try out.print(gpa, "(anon {s} (", .{self.pool.names.items[anonymous.template.index()]});
                for (anonymous.arguments, 0..) |argument, index| {
                    if (index > 0) try out.append(gpa, ' ');
                    try self.render(out, argument);
                }
                try out.appendSlice(gpa, ") (");
                for (anonymous.inputs, 0..) |input, index| {
                    if (index > 0) try out.append(gpa, ' ');
                    if (input.name) |name| try out.print(gpa, "{s} {t} ", .{ self.pool.names.items[name.index()], input.kind });
                    try self.render(out, input.value);
                }
                try out.appendSlice(gpa, "))");
            },
            else => return error.UnexpectedNode,
        }
    }
};

fn symbol(op: api.Operator) []const u8 {
    return switch (op) {
        .add => "+",
        .sub, .negate => "-",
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
        .bit_not => "~",
        .equal => "==",
        .not_equal => "!=",
        .less => "<",
        .less_equal => "<=",
        .greater => ">",
        .greater_equal => ">=",
        .logical_and => "&&",
        .logical_or => "||",
        .logical_not => "!",
    };
}

/// Parses `bytes`, checks the rendered tree, and that parsing stopped at `rest` with depth restored.
fn expectParse(bytes: []const u8, tree: []const u8, rest: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parse(&context);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try fixture.render(&out, root);
    try std.testing.expectEqualStrings(tree, out.items);
    try std.testing.expectEqualStrings(rest, fixture.rest());
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

fn expectTree(bytes: []const u8, tree: []const u8) !void {
    return expectParse(bytes, tree, "");
}

/// Expects `err` with a diagnostic of `kind` whose span text starts at `at`.
fn expectFailure(bytes: []const u8, err: api.ParseError, kind: @FieldType(api.Diagnostic, "kind"), at: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(err, lane.parseReport(&context, &diagnostic));
    try std.testing.expectEqual(kind, diagnostic.kind);
    const span = diagnostic.span.?;
    try std.testing.expectEqualStrings(at, bytes[span.start..][0..at.len]);
    try std.testing.expect(diagnostic.message.len > 0);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

test "lane is implemented" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
}

test "primaries: literals, names, accesses and calls" {
    try expectTree("42", "42");
    try expectTree("0x1fAB", "0x1fAB");
    try expectTree("$a_1", "$a_1");
    try expectTree("a[i][j]", "([] ([] a i) j)");
    try expectTree("c.out", "(. c out)");
    try expectTree("c[i].out", "(. ([] c i) out)");
    try expectTree("c[i].out[j].x", "(. ([] (. ([] c i) out) j) x)");
    try expectTree("a[i + 1][b ? 1 : 2]", "([] ([] a (+ i 1)) (? b 1 2))");
    try expectTree("f()", "(call f)");
    try expectTree("f(a, b + 1, g(c))", "(call f a (+ b 1) (call g c))");
    try expectTree("f(a ? b : c)", "(call f (? a b c))");
    try expectTree("((a))", "a");
}

test "binary tiers follow Expression12 through Expression3" {
    try expectTree("a + b * c", "(+ a (* b c))");
    try expectTree("a * b + c", "(+ (* a b) c)");
    try expectTree("a * b / c \\ d % e", "(% (\\ (/ (* a b) c) d) e)");
    try expectTree("a - b + c - d", "(- (+ (- a b) c) d)");
    try expectTree("a << b + c", "(<< a (+ b c))");
    try expectTree("a >> b << c", "(<< (>> a b) c)");
    try expectTree("a & b << c", "(& a (<< b c))");
    try expectTree("a | b ^ c & d", "(| a (^ b (& c d)))");
    try expectTree("a & b ^ c | d", "(| (^ (& a b) c) d)");
    try expectTree("a || b && c", "(|| a (&& b c))");
    try expectTree("a && b || c && d", "(|| (&& a b) (&& c d))");
    try expectTree("a == b && c != d", "(&& (== a b) (!= c d))");
    try expectTree("(a + b) * c", "(* (+ a b) c)");
}

test "circom quirk: bitwise operators bind tighter than comparisons" {
    // Expression10 (comparisons) sits above Expression9..7 (| ^ &), unlike C.
    try expectTree("a & b == c", "(== (& a b) c)");
    try expectTree("a == b & c", "(== a (& b c))");
    try expectTree("x | y < z", "(< (| x y) z)");
    try expectTree("x ^ y != 0", "(!= (^ x y) 0)");
}

test "circom quirk: comparisons share one left-associative tier and chain" {
    // Expression10 = InfixOpTier<ParseCmpOpCodes, Expression9>.
    try expectTree("a < b < c", "(< (< a b) c)");
    try expectTree("a == b != c", "(!= (== a b) c)");
    try expectTree("a < b == c", "(== (< a b) c)");
    try expectTree("a == b < c", "(< (== a b) c)");
    try expectTree("a >= b <= c > d", "(> (<= (>= a b) c) d)");
}

test "circom quirk: ** is left-associative and binds looser than prefix operators" {
    // Expression3 = InfixOpTier<ParseExp, Expression2>; Expression2 is the prefix tier.
    try expectTree("a ** b ** c", "(** (** a b) c)");
    try expectTree("-a ** b", "(** (- a) b)");
    try expectTree("a ** -b", "(** a (- b))");
    try expectTree("a ** -b ** c", "(** (** a (- b)) c)");
    try expectTree("2 * 3 ** 2", "(* 2 (** 3 2))");
    try expectTree("-a * b", "(* (- a) b)");
    try expectTree("a * -b", "(* a (- b))");
    try expectTree("a - -b", "(- a (- b))");
}

test "prefix operators apply to an Expression1 operand only" {
    try expectTree("!a == b", "(== (! a) b)");
    try expectTree("~a & b", "(& (~ a) b)");
    try expectParse("-f(x)[0]", "(- (call f x))", "[0]");
    try expectTree("-c[i].out", "(- (. ([] c i) out))");
    try expectTree("-(-a)", "(- (- a))");
    try expectTree("!(~a)", "(! (~ a))");
    // Expression2 = PrefixOpTier<_, Expression1>: an unparenthesized prefix cannot follow another.
    try expectFailure("- -a", error.InvalidSource, .invalid_source, "-a");
    try expectFailure("!~a", error.InvalidSource, .invalid_source, "~a");
    try expectFailure("a * - !b", error.InvalidSource, .invalid_source, "!b");
    try expectFailure("--a", error.InvalidSource, .invalid_source, "--a");
}

test "circom quirk: conditional operands are Expression12 and do not nest unparenthesized" {
    // Expression13 = Expression12 "?" Expression12 ":" Expression12, reachable only from ParseExpression1.
    try expectTree("a ? b : c", "(? a b c)");
    try expectTree("a || b ? c + d : e && f", "(? (|| a b) (+ c d) (&& e f))");
    try expectTree("a + b ? c : d", "(? (+ a b) c d)");
    try expectTree("a ? (b ? c : d) : (e ? f : g)", "(? a (? b c d) (? e f g))");
    try expectTree("a + (b ? c : d)", "(+ a (? b c d))");
    try expectParse("a ? b : c ? d : e", "(? a b c)", "? d : e");
    try expectParse("a ? b : c + d ? e : f", "(? a b (+ c d))", "? e : f");
    try expectFailure("a ? b ? c : d : e", error.InvalidSource, .invalid_source, "? c");
    try expectFailure("a ? b", error.InvalidSource, .invalid_source, "");
    try expectFailure("a ? b; c", error.InvalidSource, .invalid_source, ";");
}

test "the first non-expression token is left unconsumed" {
    try expectParse("a + b;", "(+ a b)", ";");
    try expectParse("a <== b * c", "a", "<== b * c");
    try expectParse("out[i] <-- x", "([] out i)", "<-- x");
    try expectParse("a.b === c", "(. a b)", "=== c");
    try expectParse("a<-b", "(< a (- b))", "");
    try expectParse("a++", "a", "++");
    try expectParse("x += 1", "x", "+= 1");
    try expectParse("f(a)[0]", "(call f a)", "[0]");
    try expectParse("a.b(1)", "(. a b)", "(1)");
    try expectParse("a b", "a", "b");
    try expectParse("1)", "1", ")");
}

test "malformed expressions fail with spans" {
    try expectFailure("", error.InvalidSource, .invalid_source, "");
    try expectFailure("a +", error.InvalidSource, .invalid_source, "");
    try expectFailure("a + * b", error.InvalidSource, .invalid_source, "* b");
    try expectFailure("+a", error.InvalidSource, .invalid_source, "+a");
    try expectFailure("(a", error.InvalidSource, .invalid_source, "");
    try expectFailure("(a;", error.InvalidSource, .invalid_source, ";");
    try expectFailure("()", error.InvalidSource, .invalid_source, ")");
    try expectFailure("a[1", error.InvalidSource, .invalid_source, "");
    try expectFailure("a[]", error.InvalidSource, .invalid_source, "]");
    try expectFailure("f(a,)", error.InvalidSource, .invalid_source, ")");
    try expectFailure("f(a b)", error.InvalidSource, .invalid_source, "b)");
    try expectFailure("f(,a)", error.InvalidSource, .invalid_source, ",a");
    try expectFailure("c.", error.InvalidSource, .invalid_source, "");
    try expectFailure("c.1", error.InvalidSource, .invalid_source, "1");
    try expectFailure("c.main", error.InvalidSource, .invalid_source, "main");
    try expectFailure("c.(x)", error.InvalidSource, .invalid_source, "(x)");
    try expectFailure(")", error.InvalidSource, .invalid_source, ")");
    try expectFailure("\"s\"", error.InvalidSource, .invalid_source, "\"s\"");
    try expectFailure("signal", error.InvalidSource, .invalid_source, "signal");
    try expectFailure("a + parallel b", error.InvalidSource, .invalid_source, "parallel");
}

test "feature syntax parses into its nodes" {
    try expectTree("[1, 2]", "(array 1 2)");
    try expectTree("a + [1]", "(+ a (array 1))");
    // Accesses apply to `ParseVariable` only, so an inline array takes no index.
    try expectParse("[[a], [b, c]][0]", "(array (array a) (array b c))", "[0]");
    try expectTree("(a, b)", "(tuple a b)");
    try expectTree("f((a, (b), c))", "(call f (tuple a b c))");
    try expectTree("T(1)(x)", "(anon T (1) (x))");
    try expectTree("T()()", "(anon T () ())");
    try expectTree("T()(a <== x, b = 1, c <-- y)", "(anon T () (a constrain_left x b variable 1 c witness_left y))");
    try expectTree("parallel T(1)(x)", "(parallel (anon T (1) (x)))");
    try expectTree("(parallel T(1)(x))", "(parallel (anon T (1) (x)))");
    try expectTree("_", "_");
    try expectTree("a + _", "(+ a _)");
    try expectFailure("[]", error.InvalidSource, .invalid_source, "]");
    try expectFailure("[1, 2", error.InvalidSource, .invalid_source, "");
    try expectFailure("(a, )", error.InvalidSource, .invalid_source, ")");
    try expectFailure("T()(a <== x, y)", error.InvalidSource, .invalid_source, "y");
    try expectFailure("T()(y, a <== x)", error.InvalidSource, .invalid_source, "a <==");

    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "(a, b) + T(1)(x)");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parse(&context);
    const sum = fixture.pool.node(root).data.binary;
    try std.testing.expectEqualStrings("(a, b)", try fixture.text(sum.left));
    try std.testing.expectEqualStrings("T(1)(x)", try fixture.text(sum.right));
}

test "every node spans its tokens, including operand parentheses" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "  ( a + b ) * -c[i].out ? f(x, 1) : 0x2 ;");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    const root = try lane.parse(&context);
    try std.testing.expectEqualStrings("( a + b ) * -c[i].out ? f(x, 1) : 0x2", try fixture.text(root));
    const conditional = fixture.pool.node(root).data.conditional;
    try std.testing.expectEqualStrings("( a + b ) * -c[i].out", try fixture.text(conditional.condition));
    try std.testing.expectEqualStrings("f(x, 1)", try fixture.text(conditional.yes));
    try std.testing.expectEqualStrings("0x2", try fixture.text(conditional.no));
    const product = fixture.pool.node(conditional.condition).data.binary;
    try std.testing.expectEqualStrings("a + b", try fixture.text(product.left));
    try std.testing.expectEqualStrings("-c[i].out", try fixture.text(product.right));
    const member = fixture.pool.node(fixture.pool.node(product.right).data.unary.operand).data.member;
    try std.testing.expectEqualStrings("c[i]", try fixture.text(member.base));
    try std.testing.expectEqualStrings("c", try fixture.text(fixture.pool.node(member.base).data.index.base));
    const call = fixture.pool.node(conditional.yes).data.call;
    try std.testing.expectEqualStrings("f", try fixture.text(call.callee));
    try std.testing.expectEqual(@as(usize, 2), call.arguments.len);
    try std.testing.expectEqualStrings("1", try fixture.text(call.arguments[1]));
    try std.testing.expectEqualStrings(";", fixture.rest());
    for (fixture.pool.nodes.items) |node| try std.testing.expectEqual(fixture.sources[0].id, node.span.source);
}

test "names are interned in the shared table" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "a + c.a * a[b]");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    _ = try lane.parse(&context);
    try std.testing.expectEqual(@as(usize, 3), fixture.pool.names.items.len);
    try std.testing.expectEqualStrings("a", fixture.pool.names.items[0]);
    try std.testing.expectEqualStrings("c", fixture.pool.names.items[1]);
    try std.testing.expectEqualStrings("b", fixture.pool.names.items[2]);
}

test "nesting depth is limited and restored" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "((a)) + f(g(b)) * c[d[e]]");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    context.max_depth = 2;
    _ = try lane.parse(&context);
    try std.testing.expectEqual(@as(u32, 0), context.depth);

    for ([_][]const u8{ "(((a)))", "f(g(h(a)))", "a[b[c[d]]]", "f((g(a)))", "(a[f(b)])" }) |bytes| {
        var deep: Fixture = undefined;
        try deep.init(std.testing.allocator, bytes);
        defer deep.deinit();
        var deep_context = deep.context(std.testing.allocator);
        deep_context.max_depth = 2;
        var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
        try std.testing.expectError(error.CapacityExceeded, lane.parseReport(&deep_context, &diagnostic));
        try std.testing.expectEqual(.capacity, diagnostic.kind);
        try std.testing.expectEqual(@as(u32, 0), deep_context.depth);
    }
}

test "pathological inputs stay within the depth limit and bounds" {
    const gpa = std.testing.allocator;
    const opens = try gpa.alloc(u8, 100_000);
    defer gpa.free(opens);
    @memset(opens, '(');
    try expectFailure(opens, error.CapacityExceeded, .capacity, "(");

    var chain: std.ArrayList(u8) = .empty;
    defer chain.deinit(gpa);
    for (0..20_000) |_| try chain.appendSlice(gpa, "a ** -b + ");
    try chain.appendSlice(gpa, "c");
    var fixture: Fixture = undefined;
    try fixture.init(gpa, chain.items);
    defer fixture.deinit();
    var context = fixture.context(gpa);
    const root = try lane.parse(&context);
    try std.testing.expectEqual(chain.items.len, (try fixture.text(root)).len);
    try std.testing.expectEqual(.add, fixture.pool.node(root).data.binary.op);
}

test "a cursor without EOF or past the end fails without reading out of bounds" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "a +");
    defer fixture.deinit();
    fixture.cursor.tokens = fixture.cursor.tokens[0..2];
    var context = fixture.context(std.testing.allocator);
    try std.testing.expectError(error.InvalidSource, lane.parse(&context));
    fixture.cursor = .{ .tokens = fixture.cursor.tokens, .position = 5 };
    try std.testing.expectError(error.InvalidSource, lane.parse(&context));
    fixture.cursor = .{ .tokens = &.{} };
    try std.testing.expectError(error.InvalidSource, lane.parse(&context));
}

test "tokens from an unknown source are rejected" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "a");
    defer fixture.deinit();
    fixture.sources[0].id = @fromBackingInt(@intCast(3));
    var context = fixture.context(std.testing.allocator);
    try std.testing.expectError(error.InvalidSource, lane.parse(&context));
}

fn parseAll(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(allocator, bytes);
    defer fixture.deinit();
    var context = fixture.context(allocator);
    _ = try lane.parse(&context);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

test "allocation failures propagate from the sink, names and scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAll, .{"f(g(a, b), c[1].d) + h() * k(x ? y : z)"});
}

test "argument lists use scratch only until the sink copies them" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "f(a, g(b, c), d)");
    defer fixture.deinit();

    var exhausted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failing = fixture.context(exhausted.allocator());
    try std.testing.expectError(error.OutOfMemory, lane.parse(&failing));

    fixture.cursor.position = 0;
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    var context = fixture.context(scratch_state.allocator());
    const root = try lane.parse(&context);
    _ = scratch_state.reset(.free_all);
    _ = try scratch_state.allocator().alloc(u8, 4096);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try fixture.render(&out, root);
    try std.testing.expectEqualStrings("(call f a (call g b c) d)", out.items);
}

/// Stand-in for a statement fragment: `IDENTIFIER <== expression ;` through the injected expression adapter.
const Statement = struct {
    fn parse(_: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        const target = try context.expression.?.parse(context);
        const tokens = context.cursor.tokens;
        const source = context.sources[0];
        if (!std.mem.eql(u8, try spellingAt(source, tokens[context.cursor.position]), "<==")) return error.InvalidSource;
        context.cursor.position += 1;
        const value = try context.expression.?.parse(context);
        if (!std.mem.eql(u8, try spellingAt(source, tokens[context.cursor.position]), ";")) return error.InvalidSource;
        const end = tokens[context.cursor.position].span.end;
        context.cursor.position += 1;
        return context.sink.append(.{
            .span = .{ .source = source.id, .start = tokens[0].span.start, .end = end },
            .data = .{ .assignment = .{ .kind = .constrain_left, .target = target, .value = value } },
        });
    }

    fn spellingAt(source: api.Source, token: api.Token) ![]const u8 {
        return token.span.bytes(source) catch error.InvalidSource;
    }
};

const Expression = struct {
    fn parse(_: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        return lane.parse(context);
    }
};

test "injected fragment adapters share the cursor, pool and depth" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, "c[i].in <== (a + b) * c[j].out;");
    defer fixture.deinit();
    var context = fixture.context(std.testing.allocator);
    var unused: u8 = 0;
    context.expression = .{ .context = &unused, .parseFn = Expression.parse };
    context.statement = .{ .context = &unused, .parseFn = Statement.parse };
    const root = try context.statement.?.parse(&context);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
    try std.testing.expectEqual(.eof, fixture.cursor.tokens[fixture.cursor.position].kind);
    const assignment = fixture.pool.node(root).data.assignment;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try fixture.render(&out, assignment.value);
    try std.testing.expectEqualStrings("(* (+ a b) (. ([] c j) out))", out.items);
    try std.testing.expectEqualStrings("c[i].in", try fixture.text(assignment.target));

    // Statement and expression adapters each take a level, then the parentheses take a third.
    fixture.cursor.position = 0;
    context.max_depth = 2;
    try std.testing.expectError(error.CapacityExceeded, context.statement.?.parse(&context));
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}
