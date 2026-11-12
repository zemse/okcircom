const std = @import("std");
const api = @import("api");
const source = @import("source");
const lexer = @import("lexer");

const Spelling = source.lexical.Spelling;
const Data = @FieldType(api.Node, "data");
const DiagnosticKind = @FieldType(api.Diagnostic, "kind");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn parse(context: *api.ParseContext) api.ParseError!api.NodeId {
    return parseReport(context, null);
}

/// Parses one `ParseExpression` of the pinned parser/src/lang.lalrpop at the cursor, leaving the first token
/// that cannot extend it unconsumed. Parentheses produce no node. Each node spans its first through last token,
/// enclosing parentheses of an operand included, as the reference's infix `@L`/`@R` metas do. Nested
/// parentheses, brackets and call arguments count against `max_depth`. On a failure raised here, a non-null
/// `report` receives the offending span; sink and name-table failures propagate without one.
pub fn parseReport(context: *api.ParseContext, report: ?*api.Diagnostic) api.ParseError!api.NodeId {
    var parser: Parser = .{ .context = context, .report = report };
    return (try parser.expression()).node;
}

const Binary = struct { Spelling, api.Operator };

/// Infix tiers from loosest to tightest (`Expression12` down to `Expression3`). Every tier is left-recursive,
/// so all of them, `**` and the comparisons included, associate to the left.
const tiers = [_][]const Binary{
    &.{.{ .@"||", .logical_or }},
    &.{.{ .@"&&", .logical_and }},
    &.{ .{ .@"==", .equal }, .{ .@"!=", .not_equal }, .{ .@"<", .less }, .{ .@">", .greater }, .{ .@"<=", .less_equal }, .{ .@">=", .greater_equal } },
    &.{.{ .@"|", .bit_or }},
    &.{.{ .@"^", .bit_xor }},
    &.{.{ .@"&", .bit_and }},
    &.{ .{ .@"<<", .shift_left }, .{ .@">>", .shift_right } },
    &.{ .{ .@"+", .add }, .{ .@"-", .sub } },
    &.{ .{ .@"*", .mul }, .{ .@"/", .field_div }, .{ .@"\\", .integer_div }, .{ .@"%", .remainder } },
    &.{.{ .@"**", .power }},
};

/// A node with the token range it was parsed from, including any enclosing parentheses.
const Parsed = struct { node: api.NodeId, first: usize, last: usize };

const Parser = struct {
    context: *api.ParseContext,
    report: ?*api.Diagnostic,

    fn fail(self: *Parser, kind: DiagnosticKind, span: ?api.Span, message: []const u8, err: api.ParseError) api.ParseError {
        if (self.report) |out| out.* = .{ .kind = kind, .span = span, .message = message };
        return err;
    }

    fn current(self: *Parser) api.ParseError!api.Token {
        const cursor = self.context.cursor;
        if (cursor.position >= cursor.tokens.len) return self.fail(.invalid_source, null, "token cursor past the end of input", error.InvalidSource);
        return cursor.tokens[cursor.position];
    }

    /// EOF is never consumed.
    fn advance(self: *Parser) void {
        const cursor = self.context.cursor;
        if (cursor.tokens[cursor.position].kind != .eof) cursor.position += 1;
    }

    fn sourceOf(self: *Parser, token: api.Token) api.ParseError!api.Source {
        const index = token.span.source.index();
        const sources = self.context.sources;
        if (index >= sources.len or sources[index].id != token.span.source)
            return self.fail(.invalid_source, token.span, "token names an unknown source", error.InvalidSource);
        return sources[index];
    }

    /// Terminal of the current token, or null for identifiers, numbers, strings and EOF.
    fn peek(self: *Parser) api.ParseError!?Spelling {
        const token = try self.current();
        return lexer.spelling(try self.sourceOf(token), token) catch
            return self.fail(.invalid_source, token.span, "token span outside its source", error.InvalidSource);
    }

    fn expect(self: *Parser, value: Spelling, message: []const u8) api.ParseError!usize {
        const at = self.context.cursor.position;
        if (try self.peek() != value) return self.fail(.invalid_source, (try self.current()).span, message, error.InvalidSource);
        self.advance();
        return at;
    }

    fn append(self: *Parser, first: usize, last: usize, data: Data) api.ParseError!Parsed {
        const tokens = self.context.cursor.tokens;
        const start = tokens[first].span;
        const end = tokens[last].span;
        if (start.source != end.source) return self.fail(.invalid_source, end, "expression spans more than one source", error.InvalidSource);
        const node = try self.context.sink.append(.{ .span = .{ .source = start.source, .start = start.start, .end = end.end }, .data = data });
        return .{ .node = node, .first = first, .last = last };
    }

    fn intern(self: *Parser, token: api.Token) api.ParseError!api.NameId {
        const bytes = token.span.bytes(try self.sourceOf(token)) catch
            return self.fail(.invalid_source, token.span, "token span outside its source", error.InvalidSource);
        const names = self.context.names;
        return names.internFn(names.context, bytes);
    }

    /// `ParseExpression` below a bracket, parenthesis or argument list, counted against the depth limit.
    fn nested(self: *Parser) api.ParseError!Parsed {
        const context = self.context;
        if (context.depth >= context.max_depth)
            return self.fail(.capacity, (try self.current()).span, "expression nesting exceeds the depth limit", error.CapacityExceeded);
        context.depth += 1;
        defer context.depth -= 1;
        return self.expression();
    }

    /// `ParseExpression`: `parallel` (`Expression14`) or `ParseExpression1`.
    fn expression(self: *Parser) api.ParseError!Parsed {
        if (try self.peek() == .parallel)
            return self.fail(.unsupported, (try self.current()).span, "parallel expressions are not supported", error.UnsupportedFeature);
        return self.conditional();
    }

    /// `Expression13`: every operand is an `Expression12`, so conditionals nest only inside parentheses.
    fn conditional(self: *Parser) api.ParseError!Parsed {
        const condition = try self.binary(0);
        if (try self.peek() != .@"?") return condition;
        self.advance();
        const yes = try self.binary(0);
        _ = try self.expect(.@":", "expected ':' in conditional expression");
        const no = try self.binary(0);
        return self.append(condition.first, no.last, .{ .conditional = .{ .condition = condition.node, .yes = yes.node, .no = no.node } });
    }

    fn binary(self: *Parser, tier: usize) api.ParseError!Parsed {
        if (tier == tiers.len) return self.prefix();
        var left = try self.binary(tier + 1);
        while (operator(tiers[tier], try self.peek())) |op| {
            self.advance();
            const right = try self.binary(tier + 1);
            left = try self.append(left.first, right.last, .{ .binary = .{ .op = op, .left = left.node, .right = right.node } });
        }
        return left;
    }

    /// `Expression2`: one prefix operator applied to an `Expression1`, so prefix operators do not nest unparenthesized.
    fn prefix(self: *Parser) api.ParseError!Parsed {
        const op: api.Operator = switch ((try self.peek()) orelse return self.primary()) {
            .@"-" => .negate,
            .@"!" => .logical_not,
            .@"~" => .bit_not,
            else => return self.primary(),
        };
        const first = self.context.cursor.position;
        self.advance();
        const operand = try self.primary();
        return self.append(first, operand.last, .{ .unary = .{ .op = op, .operand = operand.node } });
    }

    /// `Expression1` and `Expression0`.
    fn primary(self: *Parser) api.ParseError!Parsed {
        const at = self.context.cursor.position;
        const token = try self.current();
        switch (token.kind) {
            .number => {
                self.advance();
                return self.append(at, at, .{ .number = token.span });
            },
            .identifier => return self.variable(),
            else => {},
        }
        const value = (try self.peek()) orelse return self.fail(.invalid_source, token.span, "expected expression", error.InvalidSource);
        return switch (value) {
            .@"(" => self.parenthesized(),
            .@"[" => self.fail(.unsupported, token.span, "array literal expressions are not supported", error.UnsupportedFeature),
            ._ => self.fail(.unsupported, token.span, "underscore expressions are not supported", error.UnsupportedFeature),
            .@"-", .@"!", .@"~" => self.fail(.invalid_source, token.span, "prefix operators do not nest; parenthesize the operand", error.InvalidSource),
            else => self.fail(.invalid_source, token.span, "expected expression", error.InvalidSource),
        };
    }

    /// `"(" ParseExpression ")"`; a comma makes it a `TwoElemsListable` tuple.
    fn parenthesized(self: *Parser) api.ParseError!Parsed {
        const tokens = self.context.cursor.tokens;
        const open = self.context.cursor.position;
        self.advance();
        const inner = try self.nested();
        if (try self.peek() == .@",") {
            const comma = tokens[self.context.cursor.position].span;
            const span: ?api.Span = if (comma.source == tokens[open].span.source) .{ .source = comma.source, .start = tokens[open].span.start, .end = comma.end } else comma;
            return self.fail(.unsupported, span, "tuple expressions are not supported", error.UnsupportedFeature);
        }
        const close = try self.expect(.@")", "expected ')' after expression");
        return .{ .node = inner.node, .first = open, .last = close };
    }

    /// `ParseVariable` (a name and any `[index]`/`.member` accesses) or an `IDENTIFIER "(" Listable? ")"` call.
    fn variable(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        const name = try self.intern(try self.current());
        self.advance();
        var result = try self.append(first, first, .{ .name = name });
        if (try self.peek() == .@"(") return self.call(result);
        while (try self.peek()) |value| switch (value) {
            .@"[" => {
                self.advance();
                const index = try self.nested();
                const close = try self.expect(.@"]", "expected ']' after array index");
                result = try self.append(first, close, .{ .index = .{ .base = result.node, .index = index.node } });
            },
            .@"." => {
                self.advance();
                const at = self.context.cursor.position;
                const member = try self.current();
                if (member.kind != .identifier) return self.fail(.invalid_source, member.span, "expected member name after '.'", error.InvalidSource);
                const member_name = try self.intern(member);
                self.advance();
                result = try self.append(first, at, .{ .member = .{ .base = result.node, .name = member_name } });
            },
            else => break,
        };
        return result;
    }

    fn call(self: *Parser, callee: Parsed) api.ParseError!Parsed {
        const scratch = self.context.scratch_allocator;
        self.advance();
        var arguments: std.ArrayList(api.NodeId) = .empty;
        defer arguments.deinit(scratch);
        if (try self.peek() != .@")") while (true) {
            const argument = try self.nested();
            try arguments.append(scratch, argument.node);
            if (try self.peek() != .@",") break;
            self.advance();
        };
        const close = try self.expect(.@")", "expected ',' or ')' in call arguments");
        if (try self.peek() == .@"(")
            return self.fail(.unsupported, (try self.current()).span, "anonymous component expressions are not supported", error.UnsupportedFeature);
        return self.append(callee.first, close, .{ .call = .{ .callee = callee.node, .arguments = arguments.items } });
    }
};

fn operator(tier: []const Binary, value: ?Spelling) ?api.Operator {
    for (tier) |entry| if (value == entry[0]) return entry[1];
    return null;
}

test "lane root dispatch" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
