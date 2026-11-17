const std = @import("std");
const api = @import("api");
const source = @import("source");
const lexer = @import("lexer");

const Spelling = source.lexical.Spelling;
const Data = @FieldType(api.Node, "data");
const DiagnosticKind = @FieldType(api.Diagnostic, "kind");
const DeclarationKind = @FieldType(@FieldType(Data, "declaration"), "kind");
const AssignmentKind = @FieldType(@FieldType(Data, "assignment"), "kind");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn parseStatement(context: *api.ParseContext) api.ParseError!api.NodeId {
    return parseStatementReport(context, null);
}

/// Parses one block-level `ParseStatement3` of the pinned parser/src/lang.lalrpop, terminator included.
/// A declaration that splits into several nodes (several symbols, a signal initialized with `<==`/`<--`, or
/// a tuple declaration) returns them as one `initialization` node. Failure reporting follows
/// `parseProgramReport`.
pub fn parseStatementReport(context: *api.ParseContext, report: ?*api.Diagnostic) api.ParseError!api.NodeId {
    var parser: Parser = .{ .context = context, .report = report };
    if (!try parser.declarationStart()) return (try parser.statement(.branch)).node;
    const node = try parser.grouped();
    _ = try parser.expect(.@";", "expected ';' after declaration");
    return node;
}

pub fn parseProgram(allocator: std.mem.Allocator, context: *api.ParseContext) api.Failure!api.Owned([]const api.NodeId) {
    return parseProgramReport(allocator, context, null);
}

/// Parses `ParseAst` through EOF: pragmas, then includes, then definitions, then at most one main component,
/// returning root nodes in source order. Statement nodes span what the reference metas cover, so `===`,
/// `return`, `assert`, `log`, pragma and main spans include their `;` while declarations and substitutions do
/// not. A declaration splits per symbol in source order (`split_declaration_into_single_nodes`); every node it
/// produces spans the whole declaration. Expressions come from the injected `context.expression`. On a failure,
/// a non-null `report` receives the offending span; an adapter failure reports the expression's first token
/// unless the adapter writes the same report, and sink and name-table failures propagate without one.
pub fn parseProgramReport(allocator: std.mem.Allocator, context: *api.ParseContext, report: ?*api.Diagnostic) api.Failure!api.Owned([]const api.NodeId) {
    var owned = try api.Owned([]const api.NodeId).init(allocator);
    errdefer owned.deinit();
    var roots: std.ArrayList(api.NodeId) = .empty;
    var parser: Parser = .{ .context = context, .report = report };
    try parser.program(owned.arena.allocator(), &roots);
    owned.value = roots.items;
    return owned;
}

const Version = struct { value: [3]u64, span: api.Span };

/// The compiler version a `pragma circom` is checked against (`check_number_version`): the same major, and a
/// minor and patch no newer than 2.2.3.
const compiler_version = struct {
    const major = 2;
    const minor = 2;
    const patch = 3;

    fn accepts(required: [3]u64) bool {
        return required[0] == major and (required[1] < minor or (required[1] == minor and required[2] <= patch));
    }
};

/// A node with the token range it was parsed from.
const Parsed = struct { node: api.NodeId, first: usize, last: usize };

/// Statement positions below a block. `ParseStatement0`/`ParseStatement1` (if branches) admit `if`;
/// `ParseStatement2` (for and while bodies) does not. Neither admits a declaration.
const Level = enum { branch, loop };

const Symbol = struct { name: usize, dimensions: [2]usize, initializer: ?api.NodeId };

const Parser = struct {
    context: *api.ParseContext,
    report: ?*api.Diagnostic,

    fn fail(self: *Parser, kind: DiagnosticKind, span_: ?api.Span, message: []const u8, err: api.ParseError) api.ParseError {
        if (self.report) |out| out.* = .{ .kind = kind, .span = span_, .message = message, .arena = out.arena };
        return err;
    }

    /// `fail` with circom's report (B41): `code` and `title`, one primary `label` at `at` when given. The
    /// strings must be static: the report outlives the parse.
    fn failCircom(self: *Parser, span_: ?api.Span, message: []const u8, code: []const u8, title: []const u8, at: ?api.Span, label: []const u8) api.ParseError {
        const err = self.fail(.invalid_source, span_, message, error.InvalidSource);
        if (self.report) |out| out.reference = .{ .code = code, .message = title, .first = if (at) |where| .{ .span = where, .message = label } else null };
        return err;
    }

    /// P1012 as the reference's statement-level `! Semicolon` recovery reports it: from the statement's first
    /// token through the next `;`.
    /// The diagnostic is `fail`'s at `span_`, or the one already reported when `span_` is null.
    fn illegal(self: *Parser, first: usize, span_: ?api.Span, message: []const u8) api.ParseError {
        const err: api.ParseError = if (span_) |at| self.fail(.invalid_source, at, message, error.InvalidSource) else error.InvalidSource;
        const tokens = self.context.cursor.tokens;
        var last = @max(self.context.cursor.position, first);
        while (last + 1 < tokens.len and try self.spellingAt(last) != .@";") last += 1;
        if (last + 1 >= tokens.len and last > first) last -= 1;
        const whole = try self.span(first, last);
        if (self.report) |out| out.reference = .{ .code = "P1012", .message = "illegal expression", .first = .{ .span = whole, .message = "here" } };
        return err;
    }

    /// The P1008 report of the reference's recovery for tokens after the main component: from its `;` through
    /// the last token, which the recovery drops.
    fn trailing(self: *Parser, at: api.Span, main_semicolon: usize) api.ParseError {
        const tokens = self.context.cursor.tokens;
        const whole = try self.span(main_semicolon, if (tokens.len >= 2) tokens.len - 2 else main_semicolon);
        return self.failCircom(at, "the main component must be the last item", "P1008", "Missing semicolon", whole, "A semicolon is needed here");
    }

    /// `++x` or `--x` as a statement: the grammar's own P1012 report over the operator and the variable.
    fn prefixStep(self: *Parser, message: []const u8) api.ParseError {
        const tokens = self.context.cursor.tokens;
        const first = self.context.cursor.position;
        var last = first;
        if (last + 1 < tokens.len and tokens[last + 1].kind == .identifier) {
            last += 1;
            while (last + 1 < tokens.len) {
                const next = try self.spellingAt(last + 1);
                if (next == .@"[") {
                    var depth: usize = 0;
                    var at = last + 1;
                    while (at < tokens.len) : (at += 1) {
                        const spelled = try self.spellingAt(at);
                        if (spelled == .@"[") depth += 1;
                        if (spelled == .@"]") {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                    }
                    if (at >= tokens.len) break;
                    last = at;
                } else if (next == .@"." and last + 2 < tokens.len and tokens[last + 2].kind == .identifier) {
                    last += 2;
                } else break;
            }
        }
        const whole = try self.span(first, last);
        const err = self.fail(.invalid_source, whole, message, error.InvalidSource);
        const out = self.report orelse return err;
        const arena = out.arena orelse return err;
        if (last == first) return err;
        const operator = (try self.token(first)).span.bytes(try self.sourceOf(tokens[first])) catch return err;
        const name = tokens[first + 1].span.bytes(try self.sourceOf(tokens[first + 1])) catch return err;
        out.reference = .{
            .code = "P1012",
            .message = try std.fmt.allocPrint(arena, "illegal expression: circom language does not admit the {s}{s} operator, use {s}{s} instead", .{ operator, name, name, operator }),
            .first = .{ .span = whole, .message = "here" },
        };
        return err;
    }

    /// The P1008 report of the reference's `Semicolon` error recovery when the next token can continue: the
    /// gap from the end of the previous token to the start of the unexpected one.
    fn missingSemicolon(self: *Parser, message: []const u8) api.ParseError {
        const position = self.context.cursor.position;
        const next = (try self.current()).span;
        const previous = if (position > 0) (try self.token(position - 1)).span else next;
        const gap: api.Span = .{ .source = next.source, .start = if (previous.source == next.source) @min(previous.end, next.start) else next.start, .end = next.start };
        return self.failCircom(next, message, "P1008", "Missing semicolon", gap, "A semicolon is needed here");
    }

    fn token(self: *Parser, index: usize) api.ParseError!api.Token {
        const tokens = self.context.cursor.tokens;
        if (index >= tokens.len) return self.fail(.invalid_source, null, "token cursor past the end of input", error.InvalidSource);
        return tokens[index];
    }

    fn current(self: *Parser) api.ParseError!api.Token {
        return self.token(self.context.cursor.position);
    }

    /// EOF is never consumed.
    fn advance(self: *Parser) void {
        const cursor = self.context.cursor;
        if (cursor.tokens[cursor.position].kind != .eof) cursor.position += 1;
    }

    fn sourceOf(self: *Parser, value: api.Token) api.ParseError!api.Source {
        const index = value.span.source.index();
        const sources = self.context.sources;
        if (index >= sources.len or sources[index].id != value.span.source)
            return self.fail(.invalid_source, value.span, "token names an unknown source", error.InvalidSource);
        return sources[index];
    }

    /// Terminal of the token at `index`, or null for identifiers, numbers, strings and EOF.
    fn spellingAt(self: *Parser, index: usize) api.ParseError!?Spelling {
        const value = try self.token(index);
        return lexer.spelling(try self.sourceOf(value), value) catch
            return self.fail(.invalid_source, value.span, "token span outside its source", error.InvalidSource);
    }

    fn peek(self: *Parser) api.ParseError!?Spelling {
        return self.spellingAt(self.context.cursor.position);
    }

    fn expect(self: *Parser, value: Spelling, message: []const u8) api.ParseError!usize {
        const at = self.context.cursor.position;
        if (value == .@";" and try self.peek() != value) return self.missingSemicolon(message);
        if (try self.peek() != value) return self.fail(.invalid_source, (try self.current()).span, message, error.InvalidSource);
        self.advance();
        return at;
    }

    fn identifier(self: *Parser, message: []const u8) api.ParseError!usize {
        const at = self.context.cursor.position;
        const value = try self.current();
        if (value.kind != .identifier) return self.fail(.invalid_source, value.span, message, error.InvalidSource);
        self.advance();
        return at;
    }

    fn span(self: *Parser, first: usize, last: usize) api.ParseError!api.Span {
        const start = (try self.token(first)).span;
        const end = (try self.token(last)).span;
        if (start.source != end.source) return self.fail(.invalid_source, end, "construct spans more than one source", error.InvalidSource);
        return .{ .source = start.source, .start = start.start, .end = end.end };
    }

    fn append(self: *Parser, first: usize, last: usize, data: Data) api.ParseError!Parsed {
        const node = try self.context.sink.append(.{ .span = try self.span(first, last), .data = data });
        return .{ .node = node, .first = first, .last = last };
    }

    fn intern(self: *Parser, index: usize) api.ParseError!api.NameId {
        const value = try self.token(index);
        const bytes = value.span.bytes(try self.sourceOf(value)) catch
            return self.fail(.invalid_source, value.span, "token span outside its source", error.InvalidSource);
        const names = self.context.names;
        return names.internFn(names.context, bytes);
    }

    fn unsupported(self: *Parser, first: usize, last: usize, message: []const u8) api.ParseError {
        return self.fail(.unsupported, try self.span(first, last), message, error.UnsupportedFeature);
    }

    /// Takes one nesting level for a block or statement body; the caller restores it.
    fn enter(self: *Parser) api.ParseError!void {
        const context = self.context;
        if (context.depth >= context.max_depth)
            return self.fail(.capacity, (try self.current()).span, "statement nesting exceeds the depth limit", error.CapacityExceeded);
        context.depth += 1;
    }

    /// One `ParseExpression` through the injected fragment, which must consume at least one token. The report
    /// is primed with the expression's first token so an adapter failure has a span unless the adapter writes
    /// its own.
    fn expression(self: *Parser) api.ParseError!Parsed {
        const context = self.context;
        const first = context.cursor.position;
        const at = try self.current();
        const fragment = context.expression orelse
            return self.fail(.unsupported, at.span, "no expression parser is injected", error.UnsupportedFeature);
        if (context.depth >= context.max_depth)
            return self.fail(.capacity, at.span, "expression nesting exceeds the depth limit", error.CapacityExceeded);
        if (self.report) |out| out.* = .{ .kind = .invalid_source, .span = at.span, .message = "invalid expression", .arena = out.arena };
        const node = try fragment.parse(context);
        const end = context.cursor.position;
        if (end <= first or end > context.cursor.tokens.len)
            return self.fail(.invalid_source, at.span, "expression parser consumed no tokens", error.InvalidSource);
        return .{ .node = node, .first = first, .last = end - 1 };
    }

    fn program(self: *Parser, retained: std.mem.Allocator, roots: *std.ArrayList(api.NodeId)) api.ParseError!void {
        // `ParseAst`: ParsePragma* ParseInclude* ParseDefinition* ParseMainComponent?, in that fixed order.
        const Phase = enum { pragma, include, definition, main };
        var phase: Phase = .pragma;
        var version: ?Version = null;
        var custom = false;
        var main_semicolon: usize = 0;
        while (true) {
            const at = try self.current();
            if (at.kind == .eof) {
                // Reference order: the duplicate check runs at AST construction, the version check after the file parses.
                if (version) |found| if (!compiler_version.accepts(found.value)) {
                    const message = "pragma version is not supported by the compiler (version 2.2.3)";
                    const err = self.fail(.invalid_source, found.span, message, error.InvalidSource);
                    const out = self.report orelse return err;
                    const arena = out.arena orelse return err;
                    const path = self.context.sources[found.span.source.index()].path;
                    const v = found.value;
                    out.reference = .{ .code = "P1003", .message = try std.fmt.allocPrint(arena, "File \"{s}\" requires pragma version {d}.{d}.{d} that is not supported by the compiler (version 2.2.3)", .{ path, v[0], v[1], v[2] }) };
                    return err;
                };
                // `check_custom_gates_version`: custom templates need 2.0.6; without `pragma circom` the
                // compiler's 2.2.3 is checked, which passes.
                if (custom) if (version) |found| if (std.mem.order(u64, &found.value, &.{ 2, 0, 6 }) == .lt) {
                    const err = self.fail(.invalid_source, found.span, "custom templates need pragma version 2.0.6", error.InvalidSource);
                    const out = self.report orelse return err;
                    const arena = out.arena orelse return err;
                    const path = self.context.sources[found.span.source.index()].path;
                    const v = found.value;
                    out.reference = .{ .code = "CG05", .message = try std.fmt.allocPrint(arena, "File \"{s}\" requires at least version \"2.0.6\" to use custom templates (currently \"{d}.{d}.{d}\")", .{ path, v[0], v[1], v[2] }) };
                    return err;
                };
                return;
            }
            if (phase == .main) return self.trailing(at.span, main_semicolon);
            const value = (try self.peek()) orelse
                return self.fail(.invalid_source, at.span, "expected a pragma, include, definition or main component", error.InvalidSource);
            const root = switch (value) {
                .pragma => blk: {
                    if (phase != .pragma) return self.fail(.invalid_source, at.span, "pragmas must precede includes and definitions", error.InvalidSource);
                    const parsed = try self.pragma();
                    const repeated = if (parsed.version != null) version != null else custom;
                    if (repeated) {
                        const whole = try self.span(parsed.root.first, parsed.root.last);
                        return self.failCircom(at.span, "multiple pragma directives", "P1013", "Multiple pragma directives", whole, "here");
                    }
                    if (parsed.version) |found| version = found else custom = true;
                    break :blk parsed.root;
                },
                .include => blk: {
                    if (@backingInt(phase) > @backingInt(Phase.include))
                        return self.fail(.invalid_source, at.span, "includes must precede definitions", error.InvalidSource);
                    phase = .include;
                    break :blk try self.include();
                },
                .template, .function, .bus => blk: {
                    phase = .definition;
                    break :blk try self.definition();
                },
                .component => blk: {
                    phase = .main;
                    const parsed = try self.main();
                    main_semicolon = parsed.last;
                    break :blk parsed;
                },
                else => return self.fail(.invalid_source, at.span, "expected a pragma, include, definition or main component", error.InvalidSource),
            };
            try roots.append(retained, root.node);
        }
    }

    /// `ParsePragma`: `pragma circom Version;` yields the version span, `pragma custom_templates;` (B42) the
    /// `custom_templates` token.
    fn pragma(self: *Parser) api.ParseError!struct { root: Parsed, version: ?Version } {
        const first = self.context.cursor.position;
        self.advance();
        if (try self.peek() == .custom_templates) {
            const keyword = (try self.current()).span;
            self.advance();
            const semicolon = try self.expect(.@";", "expected ';' after pragma");
            return .{ .root = try self.append(first, semicolon, .{ .pragma = keyword }), .version = null };
        }
        if (try self.peek() != .circom) return self.failCircom((try self.current()).span, "unrecognized pragma", "P1011", "unrecognized argument in pragma directive", (try self.current()).span, "this argument");
        self.advance();
        const version = self.context.cursor.position;
        const major = try self.versionNumber();
        _ = try self.expect(.@".", "expected '.' in pragma version");
        const minor = try self.versionNumber();
        _ = try self.expect(.@".", "expected '.' in pragma version");
        const patch = try self.versionNumber();
        const last = self.context.cursor.position - 1;
        const semicolon = try self.expect(.@";", "expected ';' after pragma");
        const version_span = try self.span(version, last);
        return .{
            .root = try self.append(first, semicolon, .{ .pragma = version_span }),
            .version = .{ .value = .{ major, minor, patch }, .span = version_span },
        };
    }

    /// `SMALL_DECNUMBER`: a decimal token parsed as `usize`; the reference panics on overflow.
    fn versionNumber(self: *Parser) api.ParseError!u64 {
        const value = try self.current();
        const bytes = value.span.bytes(try self.sourceOf(value)) catch
            return self.fail(.invalid_source, value.span, "token span outside its source", error.InvalidSource);
        if (value.kind != .number or std.mem.startsWith(u8, bytes, "0x"))
            return self.failCircom(value.span, "expected a decimal pragma version number", "P1010", "unrecognized version argument in pragma directive", value.span, "this argument");
        const number = std.fmt.parseInt(u64, bytes, 10) catch
            return self.fail(.invalid_source, value.span, "pragma version number overflows", error.InvalidSource);
        self.advance();
        return number;
    }

    /// `ParseInclude`: the node payload is the string token, quotes included.
    fn include(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        const literal = try self.current();
        if (literal.kind != .string) return self.failCircom(literal.span, "expected a string after include", "P1009", "unrecognized argument in include directive", literal.span, "this argument");
        self.advance();
        const semicolon = try self.expect(.@";", "expected ';' after include");
        return self.append(first, semicolon, .{ .include = literal.span });
    }

    /// Takes the next token when it is `value`.
    fn optional(self: *Parser, value: Spelling) api.ParseError!bool {
        if (try self.peek() != value) return false;
        self.advance();
        return true;
    }

    /// `ParseDefinition`. Template and bus parentheses are optional; function parentheses are not. A template
    /// takes `custom`, `extern_c` and `parallel` in that order.
    fn definition(self: *Parser) api.ParseError!Parsed {
        const scratch = self.context.scratch_allocator;
        const first = self.context.cursor.position;
        const value = (try self.peek()).?;
        self.advance();
        const custom = value == .template and try self.optional(.custom);
        const extern_c = value == .template and try self.optional(.extern_c);
        const parallel = value == .template and try self.optional(.parallel);
        const name_token = try self.identifier("expected a definition name");
        const name = try self.intern(name_token);
        var parameters: std.ArrayList(api.NameId) = .empty;
        defer parameters.deinit(scratch);
        if (value == .function or try self.peek() == .@"(") try self.parameterList(&parameters);
        // `arg_location`: the parentheses, or the gap between the name and the body without them.
        const after = self.context.cursor.position;
        const parameter_span: api.Span = if (after > name_token + 1) try self.span(name_token + 1, after - 1) else gap: {
            const end = (try self.token(name_token)).span.end;
            break :gap .{ .source = (try self.current()).span.source, .start = end, .end = @max(end, (try self.current()).span.start) };
        };
        const body = try self.block();
        return self.append(first, body.last, switch (value) {
            .template => .{ .template = .{ .name = name, .parameters = parameters.items, .body = body.node, .parallel = parallel, .custom = custom, .extern_c = extern_c, .parameter_span = parameter_span } },
            .bus => .{ .bus_definition = .{ .name = name, .parameters = parameters.items, .body = body.node } },
            else => .{ .function = .{ .name = name, .parameters = parameters.items, .body = body.node } },
        });
    }

    /// `"(" IdentifierListDef? ")"`.
    fn parameterList(self: *Parser, out: *std.ArrayList(api.NameId)) api.ParseError!void {
        _ = try self.expect(.@"(", "expected '(' before parameters");
        if (try self.peek() == .@")") {
            self.advance();
            return;
        }
        try self.identifierList(out, "expected a parameter name");
        _ = try self.expect(.@")", "expected ',' or ')' in parameters");
    }

    /// `IdentifierListDef`: one or more comma-separated identifiers, no trailing comma.
    fn identifierList(self: *Parser, out: *std.ArrayList(api.NameId), message: []const u8) api.ParseError!void {
        while (true) {
            try out.append(self.context.scratch_allocator, try self.intern(try self.identifier(message)));
            if (try self.peek() != .@",") return;
            self.advance();
        }
    }

    /// `ParseMainComponent`: `component main {public [ids]}? = ParseExpression;`.
    fn main(self: *Parser) api.ParseError!Parsed {
        const scratch = self.context.scratch_allocator;
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.main, "expected 'main' after a top-level component");
        var public: std.ArrayList(api.NameId) = .empty;
        defer public.deinit(scratch);
        if (try self.peek() == .@"{") {
            self.advance();
            _ = try self.expect(.public, "expected 'public' in the main component signal list");
            _ = try self.expect(.@"[", "expected '[' after public");
            try self.identifierList(&public, "expected a public input name");
            _ = try self.expect(.@"]", "expected ',' or ']' in the public list");
            _ = try self.expect(.@"}", "expected '}' after the public list");
        }
        _ = try self.expect(.@"=", "expected '=' in the main component");
        const initializer = try self.expression();
        const semicolon = try self.expect(.@";", "expected ';' after the main component");
        return self.append(first, semicolon, .{ .main = .{ .public_inputs = public.items, .initializer = initializer.node } });
    }

    /// `ParseBlock`: `{ ParseStatement3* }`, declarations splicing their nodes in place.
    fn block(self: *Parser) api.ParseError!Parsed {
        const scratch = self.context.scratch_allocator;
        try self.enter();
        defer self.context.depth -= 1;
        const first = try self.expect(.@"{", "expected '{'");
        var items: std.ArrayList(api.NodeId) = .empty;
        defer items.deinit(scratch);
        while (try self.peek() != .@"}") {
            const at = try self.current();
            if (at.kind == .eof) return self.fail(.invalid_source, at.span, "expected '}'", error.InvalidSource);
            const start = self.context.cursor.position;
            self.blockItem(&items) catch |err| {
                // A statement-level syntax error the parser has no report for: the `! Semicolon` recovery.
                const out = self.report orelse return err;
                if (err != error.InvalidSource or out.reference != null) return err;
                return self.illegal(start, null, out.message);
            };
        }
        const close = self.context.cursor.position;
        self.advance();
        return self.append(first, close, .{ .block = items.items });
    }

    /// One `ParseStatement3` of a block, appended to `items`.
    fn blockItem(self: *Parser, items: *std.ArrayList(api.NodeId)) api.ParseError!void {
        if (try self.declarationStart()) {
            try self.declaration(items);
            _ = try self.expect(.@";", "expected ';' after declaration");
        } else {
            try items.append(self.context.scratch_allocator, (try self.statement(.branch)).node);
        }
    }

    /// Whether the cursor starts a `ParseDeclaration`, bus declarations (`B x`, `B(args) x`, `input B x`) included.
    fn declarationStart(self: *Parser) api.ParseError!bool {
        const at = self.context.cursor.position;
        if (try self.peek()) |value| return switch (value) {
            .@"var", .component, .signal, .input, .output => true,
            else => false,
        };
        if ((try self.current()).kind != .identifier) return false;
        var next = at + 1;
        if (try self.spellingAt(next) == .@"(") next = (try self.closing(next, std.math.maxInt(usize))) orelse return false;
        if ((try self.token(next)).kind == .identifier) return true;
        return switch ((try self.spellingAt(next)) orelse return false) {
            .input, .output, .@"{" => true,
            else => false,
        };
    }

    /// Index after the bracket or parenthesis that closes the one at `open`, searching below `end`.
    fn closing(self: *Parser, open: usize, end: usize) api.ParseError!?usize {
        var depth: usize = 0;
        var index = open;
        while (index < end) : (index += 1) {
            if ((try self.token(index)).kind == .eof) return null;
            switch ((try self.spellingAt(index)) orelse continue) {
                .@"(", .@"[" => depth += 1,
                .@")", .@"]" => {
                    depth -= 1;
                    if (depth == 0) return index + 1;
                },
                else => {},
            }
        }
        return null;
    }

    /// `ParseDeclaration` without its terminator, appending one declaration per symbol, each followed by the
    /// `<==`/`<--` assignment of an initialized signal. Var and component initializers stay on the declaration.
    fn declaration(self: *Parser, out: *std.ArrayList(api.NodeId)) api.ParseError!void {
        const scratch = self.context.scratch_allocator;
        const first = self.context.cursor.position;
        // `BusHeader`: the bus type, a name or call, before or after the optional `input`/`output`.
        var bus: ?api.NodeId = null;
        const kind: DeclarationKind = if (try self.peek()) |value| blk: {
            self.advance();
            break :blk switch (value) {
                .@"var" => .variable,
                .component => .component,
                .signal => try self.signalType() orelse .signal_internal,
                .input, .output => wire: {
                    if (try self.peek() == .signal) {
                        self.advance();
                    } else {
                        bus = try self.busType();
                    }
                    break :wire if (value == .input) .signal_input else .signal_output;
                },
                else => unreachable,
            };
        } else blk: {
            bus = try self.busType();
            break :blk try self.signalType() orelse .signal_internal;
        };
        const signal = kind != .variable and kind != .component;
        var tags: std.ArrayList(api.NameId) = .empty;
        defer tags.deinit(scratch);
        if (signal and try self.peek() == .@"{") {
            // `ParseTagsList`.
            self.advance();
            try self.identifierList(&tags, "expected a tag name");
            _ = try self.expect(.@"}", "expected ',' or '}' after signal tags");
        }
        if (bus == null and try self.peek() == .@"(") return self.tupleDeclaration(first, kind, tags.items, out);

        var symbols: std.ArrayList(Symbol) = .empty;
        defer symbols.deinit(scratch);
        var dimensions: std.ArrayList(api.NodeId) = .empty;
        defer dimensions.deinit(scratch);
        // A signal list is all `<--` (`SignalSimpleSymbol`) or all plain and `<==` (`SignalSymbol`).
        var witness: ?bool = null;
        while (true) {
            if ((try self.current()).kind != .identifier) return self.illegal(first, (try self.current()).span, "expected a declared name");
            const name = try self.identifier("expected a declared name");
            const start = dimensions.items.len;
            while (try self.peek() == .@"[") {
                self.advance();
                try dimensions.append(scratch, (try self.expression()).node);
                _ = try self.expect(.@"]", "expected ']' after array dimension");
            }
            var initializer: ?api.NodeId = null;
            var form = false;
            if (try self.peek()) |op| switch (op) {
                .@"=", .@"<==", .@"<--" => {
                    if (signal == (op == .@"="))
                        return self.fail(.invalid_source, (try self.current()).span, if (signal) "signals initialize with '<==' or '<--'" else "variables and components initialize with '='", error.InvalidSource);
                    form = op == .@"<--";
                    self.advance();
                    initializer = (try self.expression()).node;
                },
                else => {},
            };
            if (signal and (witness orelse form) != form)
                return self.fail(.invalid_source, (try self.token(name)).span, "a signal declaration cannot mix '<--' symbols with others", error.InvalidSource);
            witness = form;
            try symbols.append(scratch, .{ .name = name, .dimensions = .{ start, dimensions.items.len }, .initializer = initializer });
            if (try self.peek() != .@",") break;
            self.advance();
        }

        const last = self.context.cursor.position - 1;
        for (symbols.items) |symbol| {
            const name = try self.intern(symbol.name);
            const declared = try self.append(first, last, .{ .declaration = .{
                .kind = kind,
                .name = name,
                .dimensions = dimensions.items[symbol.dimensions[0]..symbol.dimensions[1]],
                .initializer = if (signal) null else symbol.initializer,
                .tags = tags.items,
                .bus = bus,
                .zeroed = !self.context.no_init,
            } });
            try out.append(scratch, declared.node);
            if (!signal) continue;
            const value_node = symbol.initializer orelse continue;
            const target = try self.append(symbol.name, symbol.name, .{ .name = name });
            const assigned = try self.append(first, last, .{ .assignment = .{
                .kind = if (witness == true) .witness_left else .constrain_left,
                .target = target.node,
                .value = value_node,
            } });
            try out.append(scratch, assigned.node);
        }
    }

    /// The bus type of a `BusHeader`: `B` as a name node or `B(args)` as a call node over its span.
    fn busType(self: *Parser) api.ParseError!api.NodeId {
        const first = self.context.cursor.position;
        const name = try self.intern(try self.identifier("expected a bus type"));
        const callee = try self.append(first, first, .{ .name = name });
        if (try self.peek() != .@"(") return callee.node;
        self.advance();
        var arguments: std.ArrayList(api.NodeId) = .empty;
        defer arguments.deinit(self.context.scratch_allocator);
        if (try self.peek() != .@")") while (true) {
            try arguments.append(self.context.scratch_allocator, (try self.expression()).node);
            if (try self.peek() != .@",") break;
            self.advance();
        };
        const close = try self.expect(.@")", "expected ',' or ')' in bus arguments");
        return (try self.append(first, close, .{ .call = .{ .callee = callee.node, .arguments = arguments.items } })).node;
    }

    /// `"(" SimpleSymbol ("," SimpleSymbol)* ")" TupleInitialization?` after the declaration header
    /// (`split_declaration_into_single_nodes_and_multisubstitution`): one declaration per symbol, then one
    /// assignment of the initializer to the single symbol or to the tuple of all symbols. Every node spans
    /// the whole declaration.
    fn tupleDeclaration(self: *Parser, first: usize, kind: DeclarationKind, tags: []const api.NameId, out: *std.ArrayList(api.NodeId)) api.ParseError!void {
        const scratch = self.context.scratch_allocator;
        self.advance();
        const Simple = struct { name: usize, dimensions: [2]usize };
        var symbols: std.ArrayList(Simple) = .empty;
        defer symbols.deinit(scratch);
        var dimensions: std.ArrayList(api.NodeId) = .empty;
        defer dimensions.deinit(scratch);
        while (true) {
            const name = try self.identifier("expected a declared name");
            const start = dimensions.items.len;
            while (try self.peek() == .@"[") {
                self.advance();
                try dimensions.append(scratch, (try self.expression()).node);
                _ = try self.expect(.@"]", "expected ']' after array dimension");
            }
            try symbols.append(scratch, .{ .name = name, .dimensions = .{ start, dimensions.items.len } });
            if (try self.peek() != .@",") break;
            self.advance();
        }
        _ = try self.expect(.@")", "expected ',' or ')' in a tuple declaration");
        var initializer: ?struct { api.AssignmentKind, api.NodeId } = null;
        if (try self.peek()) |op| switch (op) {
            .@"=", .@"<==", .@"<--" => {
                self.advance();
                const value = (try self.expression()).node;
                initializer = .{ switch (op) {
                    .@"=" => .variable,
                    .@"<--" => .witness_left,
                    else => .constrain_left,
                }, value };
            },
            else => {},
        };
        const last = self.context.cursor.position - 1;
        var targets: std.ArrayList(api.NodeId) = .empty;
        defer targets.deinit(scratch);
        for (symbols.items) |symbol| {
            const name = try self.intern(symbol.name);
            const declared = try self.append(first, last, .{ .declaration = .{
                .kind = kind,
                .name = name,
                .dimensions = dimensions.items[symbol.dimensions[0]..symbol.dimensions[1]],
                .initializer = null,
                .tags = tags,
                .zeroed = !self.context.no_init,
            } });
            try out.append(scratch, declared.node);
            try targets.append(scratch, (try self.append(symbol.name, symbol.name, .{ .name = name })).node);
        }
        const assignment = initializer orelse return;
        const target = if (targets.items.len == 1) targets.items[0] else (try self.append(first, last, .{ .tuple = targets.items })).node;
        const assigned = try self.append(first, last, .{ .assignment = .{ .kind = assignment[0], .target = target, .value = assignment[1] } });
        try out.append(scratch, assigned.node);
    }

    /// A declaration without its terminator as one node: the single node it splits into, or an
    /// `initialization` of all of them spanning the declaration.
    fn grouped(self: *Parser) api.ParseError!api.NodeId {
        const scratch = self.context.scratch_allocator;
        const first = self.context.cursor.position;
        var nodes: std.ArrayList(api.NodeId) = .empty;
        defer nodes.deinit(scratch);
        try self.declaration(&nodes);
        if (nodes.items.len == 1) return nodes.items[0];
        return (try self.append(first, self.context.cursor.position - 1, .{ .initialization = nodes.items })).node;
    }

    /// `ParseSignalType` after `signal`, consumed when present.
    fn signalType(self: *Parser) api.ParseError!?DeclarationKind {
        const kind: DeclarationKind = switch ((try self.peek()) orelse return null) {
            .input => .signal_input,
            .output => .signal_output,
            else => return null,
        };
        self.advance();
        return kind;
    }

    /// A non-declaration statement at `level`.
    fn statement(self: *Parser, level: Level) api.ParseError!Parsed {
        const at = try self.current();
        if (try self.peek()) |value| switch (value) {
            .@"if" => {
                if (level == .loop) return self.fail(.invalid_source, at.span, "a for or while body cannot be an unbraced if", error.InvalidSource);
                return self.ifStatement();
            },
            .@"for" => return self.forStatement(),
            .@"while" => return self.whileStatement(),
            .@"return" => return self.returnStatement(),
            .assert => return self.assertStatement(),
            .log => return self.logStatement(),
            .@"{" => return self.block(),
            .@"var", .component, .signal, .input, .output => return self.illegal(self.context.cursor.position, at.span, "declarations are only allowed directly inside a block"),
            .@";" => return self.illegal(self.context.cursor.position, at.span, "empty statements are not allowed"),
            .@"++", .@"--" => return self.prefixStep("prefix increment and decrement are not allowed; use x++ or x--"),
            else => {},
        };
        const left = try self.expression();
        if (try self.peek() == .@"===") {
            self.advance();
            const right = try self.expression();
            const semicolon = try self.expect(.@";", "expected ';' after constraint");
            return self.append(left.first, semicolon, .{ .constraint = .{ .left = left.node, .right = right.node } });
        }
        if (try self.peek() == .@";") {
            // Only an anonymous component is an expression statement (`build_anonymous_component_statement`).
            if (!try self.isAnonymous(left.first, left.last + 1))
                return self.illegal(left.first, try self.span(left.first, left.last), "expression statements are not allowed");
            const semicolon = self.context.cursor.position;
            self.advance();
            return .{ .node = left.node, .first = left.first, .last = semicolon };
        }
        const result = try self.substitutionAfter(left);
        // The node keeps the substitution meta; an enclosing statement's meta reaches the semicolon.
        const semicolon = try self.expect(.@";", "expected ';' after substitution");
        return .{ .node = result.node, .first = result.first, .last = semicolon };
    }

    /// A statement body, counted against the depth limit.
    fn nested(self: *Parser, level: Level) api.ParseError!Parsed {
        try self.enter();
        defer self.context.depth -= 1;
        return self.statement(level);
    }

    /// `ParseSubstitution` without its terminator.
    fn substitution(self: *Parser) api.ParseError!Parsed {
        return self.substitutionAfter(try self.expression());
    }

    fn substitutionAfter(self: *Parser, left: Parsed) api.ParseError!Parsed {
        const at = self.context.cursor.position;
        const value = (try self.peek()) orelse return self.fail(.invalid_source, (try self.current()).span, "expected an assignment operator", error.InvalidSource);
        switch (value) {
            .@"=", .@"<--", .@"<==" => {
                // A non-`Variable` target is a `MultSubstitution`, kept as an assignment to that expression.
                self.advance();
                const right = try self.expression();
                const kind: AssignmentKind = switch (value) {
                    .@"=" => .variable,
                    .@"<--" => .witness_left,
                    else => .constrain_left,
                };
                return self.append(left.first, right.last, .{ .assignment = .{ .kind = kind, .target = left.node, .value = right.node } });
            },
            .@"-->", .@"==>" => {
                self.advance();
                const right = try self.expression();
                const kind: AssignmentKind = if (value == .@"-->") .witness_right else .constrain_right;
                return self.append(left.first, right.last, .{ .assignment = .{ .kind = kind, .target = right.node, .value = left.node } });
            },
            .@"++", .@"--" => {
                // `ast_shortcuts::plusplus`/`subsub`: `x = x + 1` or `x = x - 1`; operand and one take the statement meta.
                try self.variable(left);
                const operand = try self.rebuilt(left, at);
                self.advance();
                var one: [32]u8 = @splat(0);
                one[0] = 1;
                const literal = try self.append(left.first, at, .{ .literal = .{ .little_endian = one } });
                const combined = try self.append(left.first, at, .{ .binary = .{ .op = if (value == .@"++") .add else .sub, .left = operand.node, .right = literal.node } });
                return self.append(left.first, at, .{ .assignment = .{ .kind = .variable, .target = left.node, .value = combined.node } });
            },
            else => {},
        }
        const op = compound(value) orelse return self.fail(.invalid_source, (try self.current()).span, "expected an assignment operator", error.InvalidSource);
        try self.variable(left);
        // `assign_with_op_shortcut`: `x op= e` is `x = x op e`, the operand a fresh parse with the statement meta.
        self.advance();
        const right = try self.expression();
        const after = self.context.cursor.position;
        const operand = try self.rebuilt(left, right.last);
        self.context.cursor.position = after;
        const combined = try self.append(left.first, right.last, .{ .binary = .{ .op = op, .left = operand.node, .right = right.node } });
        return self.append(left.first, right.last, .{ .assignment = .{ .kind = .variable, .target = left.node, .value = combined.node } });
    }

    /// A fresh parse of the variable tokens of `parsed`, leaving the cursor after them. As `build_variable(meta, ..)`
    /// in `assign_with_op_shortcut`, the name and its accesses span the statement through token `last`; index
    /// expressions keep their own spans.
    fn rebuilt(self: *Parser, parsed: Parsed, last: usize) api.ParseError!Parsed {
        self.context.cursor.position = parsed.first;
        self.advance();
        var node = (try self.append(parsed.first, last, .{ .name = try self.intern(parsed.first) })).node;
        while (self.context.cursor.position <= parsed.last) {
            if (try self.peek() == .@"[") {
                self.advance();
                const index = try self.expression();
                _ = try self.expect(.@"]", "expected ']' after array index");
                node = (try self.append(parsed.first, last, .{ .index = .{ .base = node, .index = index.node } })).node;
            } else {
                _ = try self.expect(.@".", "expected '[' or '.' in a variable");
                const member = self.context.cursor.position;
                if ((try self.current()).kind != .identifier) return self.fail(.invalid_source, (try self.current()).span, "expected member name after '.'", error.InvalidSource);
                self.advance();
                node = (try self.append(parsed.first, last, .{ .member = .{ .base = node, .name = try self.intern(member) } })).node;
            }
        }
        if (self.context.cursor.position != parsed.last + 1) return self.fail(.invalid_source, try self.span(parsed.first, parsed.last), "variable did not reparse to the same tokens", error.InvalidSource);
        return .{ .node = node, .first = parsed.first, .last = last };
    }

    /// Whether tokens `first..end` are `IDENTIFIER "(" ... ")" "(" ... ")"`, an anonymous component.
    fn isAnonymous(self: *Parser, first: usize, end: usize) api.ParseError!bool {
        if ((try self.token(first)).kind != .identifier or try self.spellingAt(first + 1) != .@"(") return false;
        const inputs = (try self.closing(first + 1, end)) orelse return false;
        if (inputs >= end or try self.spellingAt(inputs) != .@"(") return false;
        return try self.closing(inputs, end) == end;
    }

    /// `ParseVariable` target of a compound assignment, `++` or `--`; parentheses are not admitted.
    fn variable(self: *Parser, parsed: Parsed) api.ParseError!void {
        if (!try self.isVariable(parsed.first, parsed.last + 1))
            return self.fail(.invalid_source, try self.span(parsed.first, parsed.last), "expected a variable before a compound assignment", error.InvalidSource);
    }

    /// Whether tokens `first..end` are `IDENTIFIER ("[" ... "]" | "." IDENTIFIER)*`.
    fn isVariable(self: *Parser, first: usize, end: usize) api.ParseError!bool {
        if (first >= end or (try self.token(first)).kind != .identifier) return false;
        var index = first + 1;
        while (index < end) {
            switch ((try self.spellingAt(index)) orelse return false) {
                .@"[" => index = (try self.closing(index, end)) orelse return false,
                .@"." => {
                    if (index + 1 >= end or (try self.token(index + 1)).kind != .identifier) return false;
                    index += 2;
                },
                else => return false,
            }
        }
        return true;
    }

    /// Else binds to the nearest unmatched if (`ParseStmt0NB`/`ParseStatement1`).
    fn ifStatement(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.@"(", "expected '(' after if");
        const condition = try self.expression();
        _ = try self.expect(.@")", "expected ')' after if condition");
        const yes = try self.nested(.branch);
        var last = yes.last;
        var no: ?api.NodeId = null;
        if (try self.peek() == .@"else") {
            self.advance();
            const parsed = try self.nested(.branch);
            no = parsed.node;
            last = parsed.last;
        }
        return self.append(first, last, .{ .if_statement = .{ .condition = condition.node, .yes = yes.node, .no = no } });
    }

    /// `for (ParseDeclaration | ParseSubstitution; ParseExpression; ParseSubstitution) ParseStatement2`.
    fn forStatement(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.@"(", "expected '(' after for");
        const initializer = if (try self.declarationStart()) try self.grouped() else (try self.substitution()).node;
        _ = try self.expect(.@";", "expected ';' after for initializer");
        const condition = try self.expression();
        _ = try self.expect(.@";", "expected ';' after for condition");
        const step = try self.substitution();
        _ = try self.expect(.@")", "expected ')' after for step");
        const loop = try self.nested(.loop);
        return self.append(first, loop.last, .{ .for_statement = .{ .initializer = initializer, .condition = condition.node, .step = step.node, .body = loop.node } });
    }

    fn whileStatement(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.@"(", "expected '(' after while");
        const condition = try self.expression();
        _ = try self.expect(.@")", "expected ')' after while condition");
        const loop = try self.nested(.loop);
        return self.append(first, loop.last, .{ .while_statement = .{ .condition = condition.node, .body = loop.node } });
    }

    fn returnStatement(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        const value = try self.expression();
        const semicolon = try self.expect(.@";", "expected ';' after return");
        return self.append(first, semicolon, .{ .return_statement = value.node });
    }

    fn assertStatement(self: *Parser) api.ParseError!Parsed {
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.@"(", "expected '(' after assert");
        const value = try self.expression();
        _ = try self.expect(.@")", "expected ')' after assert argument");
        const semicolon = try self.expect(.@";", "expected ';' after assert");
        return self.append(first, semicolon, .{ .assert_statement = value.node });
    }

    /// `ParseStatementLog`: arguments are expressions or whole string literals (`string` nodes).
    fn logStatement(self: *Parser) api.ParseError!Parsed {
        const scratch = self.context.scratch_allocator;
        const first = self.context.cursor.position;
        self.advance();
        _ = try self.expect(.@"(", "expected '(' after log");
        var arguments: std.ArrayList(api.NodeId) = .empty;
        defer arguments.deinit(scratch);
        if (try self.peek() != .@")") while (true) {
            const at = self.context.cursor.position;
            if ((try self.current()).kind == .string) {
                self.advance();
                const next = try self.peek();
                if (next != .@"," and next != .@")")
                    return self.fail(.invalid_source, (try self.current()).span, "a log string must be a whole argument", error.InvalidSource);
                try arguments.append(scratch, (try self.append(at, at, .{ .string = (try self.token(at)).span })).node);
            } else try arguments.append(scratch, (try self.expression()).node);
            if (try self.peek() != .@",") break;
            self.advance();
        };
        _ = try self.expect(.@")", "expected ',' or ')' in log arguments");
        const semicolon = try self.expect(.@";", "expected ';' after log");
        return self.append(first, semicolon, .{ .log_statement = arguments.items });
    }
};

fn compound(value: Spelling) ?api.Operator {
    return switch (value) {
        .@"+=" => .add,
        .@"-=" => .sub,
        .@"*=" => .mul,
        .@"/=" => .field_div,
        .@"\\=" => .integer_div,
        .@"%=" => .remainder,
        .@"**=" => .power,
        .@"<<=" => .shift_left,
        .@">>=" => .shift_right,
        .@"&=" => .bit_and,
        .@"|=" => .bit_or,
        .@"^=" => .bit_xor,
        else => null,
    };
}

test "lane root dispatch" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
