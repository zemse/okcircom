//! B41c: circom's parse errors as `parser_logic::parse_file` reports them. The pinned parser is LALRPOP 0.19.12's
//! table-driven `ParseAst` machine (the `lalrpop_table` module the build generates), run lazily over the
//! `regex` lexer's tokens of the comment-blanked source, with `lalrpop_util::state_machine`'s error recovery:
//! every `!` alternative of `lang.lalrpop` that pushes a report, the reports of the actions that push one on a valid parse (`x;`,
//! `++x`, a second pragma), and a fatal `ParseError` printed with `{:?}`, which replaces every other report.
//! It builds no syntax tree; okcircom's own parser does, once this one accepts.
const std = @import("std");
const api = @import("api");
const table = @import("lalrpop_table");

/// Whether the build found circom's reference build and generated its parser tables; without them `check`
/// returns `unknown` for every source, so okcircom's own parser reports.
pub const available = @hasDecl(table, "action");

pub const Outcome = union(enum) {
    /// `parse_file` returns an AST.
    accepted,
    /// The reports `parse_file` returns, in its order.
    rejected: []const api.Reference,
    /// The reference panics (`0x` with no digits, a version number past `usize`, an `unreachable!`), or the
    /// source is not UTF-8, which circom rejects before parsing, or the tables are not `available`; the
    /// caller reports its own error.
    unknown,
};

/// Runs `parse_file` over `src`. Strings live in `arena`.
pub fn check(arena: std.mem.Allocator, src: api.Source) error{OutOfMemory}!Outcome {
    if (comptime !available) return .unknown;
    if (!std.unicode.utf8ValidateSlice(src.bytes) or src.bytes.len > std.math.maxInt(u32)) return .unknown;
    const text = switch (try preprocess(arena, src.bytes)) {
        .text => |text| text,
        .unclosed => |at| return .{ .rejected = try one(arena, src, "P1005", "unterminated /* */", at, at, "Comment starts here") },
    };
    var parser: Parser = .{ .arena = arena, .text = text };
    const fatal = parser.parse() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Panic => return .unknown,
    } orelse {
        if (parser.reports.items.len == 0) return .accepted;
        const reports = try arena.alloc(api.Reference, parser.reports.items.len);
        for (reports, parser.reports.items) |*slot, found| slot.* = try reference(arena, src, found.code, found.message, found.start, found.end, found.label);
        return .{ .rejected = reports };
    };
    var message: std.ArrayList(u8) = .empty;
    try parser.debug(&message, fatal);
    const at: [2]usize = switch (fatal) {
        .invalid_token => |location| .{ location, location },
        .unrecognized_token => |found| .{ found.token.start, found.token.end },
        .extra_token => |found| .{ found.token.start, found.token.end },
        .unrecognized_eof => .{ 0, 0 },
    };
    return .{ .rejected = try one(arena, src, "P1012", message.items, at[0], at[1], "here") };
}

fn one(arena: std.mem.Allocator, src: api.Source, code: []const u8, message: []const u8, start: usize, end: usize, label: []const u8) error{OutOfMemory}![]const api.Reference {
    const reports = try arena.alloc(api.Reference, 1);
    reports[0] = try reference(arena, src, code, message, start, end, label);
    return reports;
}

fn reference(arena: std.mem.Allocator, src: api.Source, code: []const u8, message: []const u8, start: usize, end: usize, label: []const u8) error{OutOfMemory}!api.Reference {
    const labels = try arena.alloc(api.Reference.Label, 1);
    labels[0] = .{ .span = .{ .source = src.id, .start = @intCast(start), .end = @intCast(end) }, .message = label };
    return .{ .code = code, .message = message, .labels = labels };
}

/// `parser_logic::preprocess`: comments blanked to spaces byte for byte, or the `block_start` of an unclosed
/// block comment, which counts characters and is then used as a byte offset.
fn preprocess(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!union(enum) { text: []const u8, unclosed: usize } {
    var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len);
    var state: enum { code, line, block } = .code;
    var location: usize = 0;
    var block_start: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (true) {
        // Runs with no `/`, `\n` or `*` the state cares about pass through whole; neither byte occurs inside a
        // multibyte sequence.
        const stop: u8 = switch (state) {
            .code => '/',
            .line => '\n',
            .block => '*',
        };
        const run_end = std.mem.indexOfScalarPos(u8, bytes, view.i, stop) orelse bytes.len;
        if (run_end > view.i) {
            const run = bytes[view.i..run_end];
            location += std.unicode.utf8CountCodepoints(run) catch unreachable;
            if (state == .code) try out.appendSlice(arena, run) else try out.appendNTimes(arena, ' ', run.len);
            view.i = run_end;
        }
        const c0 = view.nextCodepointSlice() orelse break;
        location += 1;
        switch (state) {
            .code => if (c0[0] == '/') {
                location += 1;
                const c1 = view.nextCodepointSlice() orelse {
                    try out.append(arena, '/');
                    break;
                };
                if (c1[0] == '/') {
                    state = .line;
                    try out.appendSlice(arena, "  ");
                } else if (c1[0] == '*') {
                    block_start = location;
                    state = .block;
                    try out.appendSlice(arena, "  ");
                } else {
                    try out.append(arena, '/');
                    try out.appendSlice(arena, c1);
                }
            } else try out.appendSlice(arena, c0),
            .line => if (c0[0] == '\n') {
                try out.append(arena, '\n');
                state = .code;
            } else try out.appendNTimes(arena, ' ', c0.len),
            .block => if (c0[0] == '*') {
                location += 1;
                var next = view.nextCodepointSlice();
                while (next != null and next.?[0] == '*') {
                    try out.append(arena, ' ');
                    location += 1;
                    next = view.nextCodepointSlice();
                }
                if (next) |c| {
                    if (c[0] == '/') {
                        try out.appendSlice(arena, "  ");
                        state = .code;
                    } else {
                        try out.append(arena, ' ');
                        try out.appendNTimes(arena, ' ', c.len);
                    }
                }
            } else try out.appendNTimes(arena, ' ', c0.len),
        }
    }
    if (state == .block) return .{ .unclosed = block_start };
    return .{ .text = out.items };
}

/// A token of the `regex` lexer: `terminal` is its column in the action table.
const Token = struct { start: usize, end: usize, terminal: u8 };

/// `Token(n, _)`'s `n`: the four regex terminals, then the literals in terminal order.
fn lexerIndex(terminal: u8) usize {
    const literals = table.terminals.len - 4;
    return if (terminal < literals) terminal + 4 else terminal - literals;
}

/// `lalrpop_util::lexer::Matcher`'s next item: the longest match of any terminal, a later one winning a tie,
/// with a whitespace run (`\s*`, the last pattern) skipped and an empty one an `InvalidToken`.
fn lex(text: []const u8, from: usize) union(enum) { token: Token, eof, invalid: usize } {
    var at = from;
    while (true) {
        if (at == text.len) return .eof;
        var longest: usize = 0;
        var terminal: u8 = 0;
        const literals = table.terminals.len - 4;
        for (candidates[text[at]]) |lexer_index| {
            const column: u8 = @intCast(if (lexer_index < 4) literals + lexer_index else lexer_index - 4);
            const length = match(text[at..], column);
            if (length > 0 and length >= longest) {
                longest = length;
                terminal = column;
            }
        }
        const blank = whitespace(text[at..]);
        if (blank >= longest) {
            if (blank == 0) return .{ .invalid = at };
            at += blank;
            continue;
        }
        return .{ .token = .{ .start = at, .end = at + longest, .terminal = terminal } };
    }
}

/// Each literal terminal's text: its name without the quotes, `\\` read as `\`.
const literal_texts = blk: {
    @setEvalBranchQuota(100_000);
    var texts: [table.terminals.len - 4][]const u8 = undefined;
    for (&texts, table.terminals[0 .. table.terminals.len - 4]) |*slot, name| {
        var spelled: []const u8 = "";
        var index: usize = 1;
        while (index < name.len - 1) : (index += 1) {
            if (name[index] == '\\') index += 1;
            spelled = spelled ++ name[index .. index + 1];
        }
        const copy = spelled[0..spelled.len].*;
        slot.* = &copy;
    }
    break :blk texts;
};

/// Per first byte, the lexer indexes, ascending, of the terminals whose match can start with it.
const candidates: [256][]const u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    var lists: [256][]const u8 = undefined;
    for (&lists, 0..) |*slot, byte| {
        var list: []const u8 = &.{};
        for (0..table.terminals.len) |lexer_index| {
            const starts = switch (lexer_index) {
                0 => byte == '"',
                1 => byte == '0',
                2 => byte == '$' or byte == '_' or std.ascii.isAlphabetic(byte),
                3 => std.ascii.isDigit(byte),
                else => literal_texts[lexer_index - 4][0] == byte,
            };
            if (starts) list = list ++ [_]u8{lexer_index};
        }
        const copy = list[0..list.len].*;
        slot.* = &copy;
    }
    break :blk lists;
};

/// The length of terminal `column`'s match at the start of `text`, 0 for none.
fn match(text: []const u8, column: u8) usize {
    const literals = table.terminals.len - 4;
    if (column < literals) {
        const spelled = literal_texts[column];
        return if (std.mem.startsWith(u8, text, spelled)) spelled.len else 0;
    }
    switch (column - literals) {
        // r#"\"[^\"\\n]*\""#
        0 => {
            if (text.len == 0 or text[0] != '"') return 0;
            var end: usize = 1;
            while (end < text.len and text[end] != '"' and text[end] != '\n') end += 1;
            return if (end < text.len and text[end] == '"') end + 1 else 0;
        },
        // r#"0x[0-9A-Fa-f]*"#
        1 => {
            if (!std.mem.startsWith(u8, text, "0x")) return 0;
            var end: usize = 2;
            while (end < text.len and std.ascii.isHex(text[end])) end += 1;
            return end;
        },
        // r#"[$_]*[a-zA-Z][a-zA-Z$_0-9]*"#
        2 => {
            var end: usize = 0;
            while (end < text.len and (text[end] == '$' or text[end] == '_')) end += 1;
            if (end == text.len or !std.ascii.isAlphabetic(text[end])) return 0;
            end += 1;
            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '$' or text[end] == '_')) end += 1;
            return end;
        },
        // r#"[0-9]+"#
        3 => {
            var end: usize = 0;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
            return end;
        },
        else => unreachable,
    }
}

/// The bytes of the Unicode `White_Space` run at the start of `text`, as `regex`'s `\s*` matches it.
fn whitespace(text: []const u8) usize {
    var end: usize = 0;
    while (end < text.len) {
        switch (text[end]) {
            0x09...0x0d, 0x20 => {
                end += 1;
                continue;
            },
            0x00...0x08, 0x0e...0x1f, 0x21...0x7f => return end,
            else => {},
        }
        const length = std.unicode.utf8ByteSequenceLength(text[end]) catch return end;
        if (end + length > text.len) return end;
        const c = std.unicode.utf8Decode(text[end .. end + length]) catch return end;
        const blank = switch (c) {
            0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
            else => false,
        };
        if (!blank) return end;
        end += length;
    }
    return end;
}

/// A `ParseError` that ends the parse.
const Fatal = union(enum) {
    unrecognized_token: struct { token: Token, state: i16 },
    unrecognized_eof: struct { location: usize, state: i16 },
    invalid_token: usize,
    extra_token: struct { token: Token },
};

/// What a stack symbol carries for the actions that report: whether an expression is `AnonymousComp`, a
/// `ParseVariable`'s name, a `ParsePragma+` list, an `error`'s `ErrorRecovery`.
const Symbol = struct {
    start: u32,
    end: u32,
    anonymous: bool = false,
    name: ?[2]u32 = null,
    pragma: ?u32 = null,
    recovery: ?u32 = null,
};

/// The `error` a recovery wraps: `UnrecognizedToken`'s token span, or `UnrecognizedEOF`.
const Recovery = struct { eof: bool, start: usize, end: usize };
const Pragma = struct { kind: enum { version, custom, unrecognized }, start: usize, end: usize, previous: ?u32 };
const Found = struct { code: []const u8, message: []const u8, start: usize, end: usize, label: []const u8 };

const Next = union(enum) { token: Token, eof, done: ?Fatal };

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    position: usize = 0,
    last_location: usize = 0,
    states: std.ArrayList(i16) = .empty,
    symbols: std.ArrayList(Symbol) = .empty,
    recoveries: std.ArrayList(Recovery) = .empty,
    pragmas: std.ArrayList(Pragma) = .empty,
    reports: std.ArrayList(Found) = .empty,

    const Error = error{ OutOfMemory, Panic };

    fn top(self: *Parser) i16 {
        return self.states.items[self.states.items.len - 1];
    }

    fn action(state: i16, terminal: usize) i16 {
        return table.action[@intCast(state)][terminal];
    }

    fn errorAction(state: i16) i16 {
        return table.action[@intCast(state)][table.width - 1];
    }

    /// `__goto` by state and nonterminal: an entry's first matching case, else its default, else 0.
    const gotos: [table.states][nonterminals]i16 = blk: {
        @setEvalBranchQuota(10_000_000);
        var dense: [table.states][nonterminals]i16 = @splat(@splat(0));
        for (table.gotos) |entry| {
            for (&dense) |*row| row[entry.nonterminal] = entry.default;
            var index = entry.cases.len;
            while (index > 0) {
                index -= 1;
                dense[@intCast(entry.cases[index][0])][entry.nonterminal] = entry.cases[index][1];
            }
        }
        break :blk dense;
    };

    const nonterminals = blk: {
        var count: usize = 0;
        for (table.gotos) |entry| count = @max(count, entry.nonterminal + 1);
        for (table.reduces) |rule| count = @max(count, rule.nonterminal + 1);
        break :blk count;
    };

    fn goto(state: i16, nonterminal: u16) i16 {
        return gotos[@intCast(state)][nonterminal];
    }

    fn nextToken(self: *Parser) Next {
        switch (lex(self.text, self.position)) {
            .eof => {
                self.position = self.text.len;
                return .eof;
            },
            .invalid => |at| return .{ .done = .{ .invalid_token = at } },
            .token => |token| {
                self.position = token.end;
                self.last_location = token.end;
                return .{ .token = token };
            },
        }
    }

    fn unrecognized(self: *Parser, token: ?Token, state: i16) Fatal {
        if (token) |found| return .{ .unrecognized_token = .{ .token = found, .state = state } };
        return .{ .unrecognized_eof = .{ .location = self.last_location, .state = state } };
    }

    /// `Parser::parse`: null when the parse reached `ParseAst`.
    fn parse(self: *Parser) Error!?Fatal {
        try self.states.append(self.arena, 0);
        shift: while (true) {
            var lookahead = switch (self.nextToken()) {
                .token => |token| token,
                .eof => return self.parseEof(),
                .done => |fatal| return fatal,
            };
            while (true) {
                const next = action(self.top(), lookahead.terminal);
                if (next > 0) {
                    try self.states.append(self.arena, next - 1);
                    try self.symbols.append(self.arena, .{ .start = @intCast(lookahead.start), .end = @intCast(lookahead.end) });
                    continue :shift;
                } else if (next < 0) {
                    if (try self.reduce(@intCast(-(next + 1)), lookahead.start)) return .{ .extra_token = .{ .token = lookahead } };
                } else switch (try self.recover(lookahead)) {
                    .token => |token| lookahead = token,
                    .eof => return self.parseEof(),
                    .done => |fatal| return fatal,
                }
            }
        }
    }

    fn parseEof(self: *Parser) Error!?Fatal {
        while (true) {
            const next = table.eof_action[@intCast(self.top())];
            if (next < 0) {
                if (try self.reduce(@intCast(-(next + 1)), null)) return null;
            } else switch (try self.recover(null)) {
                .token => return error.Panic,
                .done => |fatal| return fatal,
                .eof => {},
            }
        }
    }

    /// `Parser::error_recovery`.
    fn recover(self: *Parser, first: ?Token) Error!Next {
        var lookahead = first;
        const failure = self.unrecognized(lookahead, self.top());
        var dropped: std.ArrayList(Token) = .empty;
        while (true) {
            const next = errorAction(self.top());
            if (next >= 0) break;
            if (try self.reduce(@intCast(-(next + 1)), if (lookahead) |token| token.start else null)) return .{ .done = null };
        }
        const count = self.states.items.len;
        const found = find: while (true) {
            var index = count;
            while (index > 0) {
                index -= 1;
                const next = errorAction(self.states.items[index]);
                if (next > 0 and try self.accepts(next - 1, self.states.items[0 .. index + 1], lookahead)) break :find index;
            }
            const dropping = lookahead orelse return .{ .done = failure };
            try dropped.append(self.arena, dropping);
            switch (self.nextToken()) {
                .token => |token| lookahead = token,
                .eof => lookahead = null,
                .done => |fatal| return .{ .done = fatal },
            }
        };
        const start = if (found < self.symbols.items.len)
            self.symbols.items[found].start
        else if (dropped.items.len > 0)
            dropped.items[0].start
        else if (found > 0)
            self.symbols.items[found - 1].end
        else
            0;
        const end = if (dropped.items.len > 0)
            dropped.items[dropped.items.len - 1].end
        else if (count - 1 > found)
            self.symbols.items[self.symbols.items.len - 1].end
        else if (lookahead) |token|
            token.start
        else
            start;
        self.states.shrinkRetainingCapacity(found + 1);
        self.symbols.shrinkRetainingCapacity(found);
        try self.states.append(self.arena, errorAction(self.states.items[found]) - 1);
        const recovery: u32 = @intCast(self.recoveries.items.len);
        try self.recoveries.append(self.arena, switch (failure) {
            .unrecognized_token => |found_token| .{ .eof = false, .start = found_token.token.start, .end = found_token.token.end },
            else => .{ .eof = true, .start = 0, .end = 0 },
        });
        try self.symbols.append(self.arena, .{ .start = @intCast(start), .end = @intCast(end), .recovery = recovery });
        return if (lookahead) |token| .{ .token = token } else .eof;
    }

    /// `Parser::accepts`: whether `state`, pushed above `below`, shifts the lookahead after its reductions.
    fn accepts(self: *Parser, state: i16, below: []const i16, lookahead: ?Token) Error!bool {
        var stack: std.ArrayList(i16) = .empty;
        defer stack.deinit(self.arena);
        try stack.appendSlice(self.arena, below);
        try stack.append(self.arena, state);
        while (true) {
            const current = stack.items[stack.items.len - 1];
            const next = if (lookahead) |token| action(current, token.terminal) else table.eof_action[@intCast(current)];
            if (next == 0) return false;
            if (next > 0) return true;
            const rule = table.reduces[@intCast(-(next + 1))];
            if (rule.kind == .accept) return true;
            stack.shrinkRetainingCapacity(stack.items.len - rule.pop);
            try stack.append(self.arena, goto(stack.items[stack.items.len - 1], rule.nonterminal));
        }
    }

    /// `__reduce` with the reporting actions' effects; true on the accepting reduction.
    fn reduce(self: *Parser, index: usize, lookahead_start: ?usize) Error!bool {
        const rule = table.reduces[index];
        if (rule.kind == .accept) return true;
        const popped = self.symbols.items[self.symbols.items.len - rule.pop ..];
        var symbol: Symbol = if (rule.pop == 0) blk: {
            const at: u32 = if (lookahead_start) |start| @intCast(start) else if (self.symbols.items.len > 0) self.symbols.items[self.symbols.items.len - 1].end else 0;
            break :blk .{ .start = at, .end = at };
        } else .{ .start = popped[0].start, .end = popped[popped.len - 1].end };
        switch (rule.kind) {
            .plain, .accept => {},
            .copy => {
                const kept = popped[0];
                symbol.anonymous = kept.anonymous;
                symbol.name = kept.name;
                symbol.pragma = kept.pragma;
                symbol.recovery = kept.recovery;
            },
            .parenthesized => symbol.anonymous = popped[1].anonymous,
            .anonymous => symbol.anonymous = true,
            .variable => symbol.name = .{ popped[0].start, popped[0].end },
            .missing_semicolon => try self.report("P1008", "Missing semicolon", popped[0].start, popped[0].end, "A semicolon is needed here"),
            .statement_error => try self.report("P1012", "illegal expression", popped[0].start, popped[1].end, "here"),
            .expression_statement => if (!popped[0].anonymous) try self.report("P1012", "illegal expression", popped[0].start, popped[1].end, "here"),
            .pragma_version, .pragma_custom => symbol.pragma = try self.pragma(if (rule.kind == .pragma_version) .version else .custom, symbol),
            .pragma_version_error, .pragma_error, .include_error => {
                const recovery = self.recoveries.items[popped[if (rule.kind == .pragma_version_error) 2 else 1].recovery.?];
                // `match <>.error { UnrecognizedToken { .. } => .., _ => unreachable!() }`
                if (recovery.eof) return error.Panic;
                switch (rule.kind) {
                    .pragma_version_error => try self.report("P1010", "unrecognized version argument in pragma directive", recovery.start, recovery.end, "this argument"),
                    .pragma_error => try self.report("P1011", "unrecognized argument in pragma directive", recovery.start, recovery.end, "this argument"),
                    else => try self.report("P1009", "unrecognized argument in include directive", recovery.start, recovery.end, "this argument"),
                }
                if (rule.kind != .include_error) symbol.pragma = try self.pragma(.unrecognized, symbol);
            },
            .prefix_increment, .prefix_decrement => {
                const name = popped[1].name orelse return error.Panic;
                const spelled = self.text[name[0]..name[1]];
                const operator = if (rule.kind == .prefix_increment) "++" else "--";
                try self.report("P1012", try std.fmt.allocPrint(self.arena, "illegal expression: circom language does not admit the {s}{s} operator, use {s}{s} instead", .{ operator, spelled, spelled, operator }), popped[0].start, popped[1].end, "here");
            },
            .pragma_append => {
                const last = self.pragmas.items[popped[1].pragma.?];
                symbol.pragma = @intCast(self.pragmas.items.len);
                try self.pragmas.append(self.arena, .{ .kind = last.kind, .start = last.start, .end = last.end, .previous = popped[0].pragma });
            },
            .ast => if (rule.pop > 0) if (popped[0].pragma) |head| {
                // `AST::new`: a second version or custom templates pragma is a P1013, in source order.
                var order: std.ArrayList(Pragma) = .empty;
                var cursor: ?u32 = head;
                while (cursor) |at| : (cursor = self.pragmas.items[at].previous) try order.append(self.arena, self.pragmas.items[at]);
                std.mem.reverse(Pragma, order.items);
                var version = false;
                var custom = false;
                for (order.items) |entry| switch (entry.kind) {
                    .version => if (version) try self.report("P1013", "Multiple pragma directives", entry.start, entry.end, "here") else {
                        version = true;
                    },
                    .custom => if (custom) try self.report("P1013", "Multiple pragma directives", entry.start, entry.end, "here") else {
                        custom = true;
                    },
                    .unrecognized => {},
                };
            },
            // `BigInt::parse_bytes(..).expect("failed to parse base16")` on `0x`.
            .hex_number => if (popped[0].end - popped[0].start == 2) return error.Panic,
            // `usize::from_str(..).expect("failed to parse number")`.
            .small_number => _ = std.fmt.parseInt(u64, self.text[popped[0].start..popped[0].end], 10) catch return error.Panic,
        }
        if (rule.pop == 0) {
            try self.symbols.append(self.arena, symbol);
            try self.states.append(self.arena, goto(self.top(), rule.nonterminal));
            return false;
        }
        // The result takes the first popped slot, so neither stack grows.
        const at = self.symbols.items.len - rule.pop;
        self.symbols.items[at] = symbol;
        self.symbols.items.len = at + 1;
        self.states.items.len = at + 2;
        self.states.items[at + 1] = goto(self.states.items[at], rule.nonterminal);
        return false;
    }

    fn pragma(self: *Parser, kind: @FieldType(Pragma, "kind"), symbol: Symbol) Error!u32 {
        const index: u32 = @intCast(self.pragmas.items.len);
        try self.pragmas.append(self.arena, .{ .kind = kind, .start = symbol.start, .end = symbol.end, .previous = null });
        return index;
    }

    fn report(self: *Parser, code: []const u8, message: []const u8, start: usize, end: usize, label: []const u8) Error!void {
        try self.reports.append(self.arena, .{ .code = code, .message = message, .start = start, .end = end, .label = label });
    }

    /// `ParseError`'s derived `Debug`.
    fn debug(self: *Parser, out: *std.ArrayList(u8), fatal: Fatal) error{OutOfMemory}!void {
        switch (fatal) {
            .invalid_token => |location| try out.print(self.arena, "InvalidToken {{ location: {d} }}", .{location}),
            .unrecognized_token => |found| {
                try out.appendSlice(self.arena, "UnrecognizedToken { token: ");
                try self.tokenText(out, found.token);
                try out.appendSlice(self.arena, ", expected: ");
                try self.expected(out, found.state);
                try out.appendSlice(self.arena, " }");
            },
            .unrecognized_eof => |found| {
                try out.print(self.arena, "UnrecognizedEOF {{ location: {d}, expected: ", .{found.location});
                try self.expected(out, found.state);
                try out.appendSlice(self.arena, " }");
            },
            .extra_token => |found| {
                try out.appendSlice(self.arena, "ExtraToken { token: ");
                try self.tokenText(out, found.token);
                try out.appendSlice(self.arena, " }");
            },
        }
    }

    fn tokenText(self: *Parser, out: *std.ArrayList(u8), found: Token) error{OutOfMemory}!void {
        try out.print(self.arena, "({d}, Token({d}, ", .{ found.start, lexerIndex(found.terminal) });
        try quote(self.arena, out, self.text[found.start..found.end]);
        try out.print(self.arena, "), {d})", .{found.end});
    }

    /// `__expected_tokens`: every terminal with an action in `state`.
    fn expected(self: *Parser, out: *std.ArrayList(u8), state: i16) error{OutOfMemory}!void {
        try out.append(self.arena, '[');
        var first = true;
        for (table.terminals, 0..) |name, column| {
            if (action(state, column) == 0) continue;
            if (!first) try out.appendSlice(self.arena, ", ");
            first = false;
            try quote(self.arena, out, name);
        }
        try out.append(self.arena, ']');
    }
};

/// `<str as Debug>::fmt`. Printability follows Rust's tables for ASCII and the common non-ASCII cases: C1
/// controls, the soft hyphen, combining marks, zero-width and bidirectional controls and the byte order mark
/// are escaped as `\u{..}`; every other character is printed as is.
fn quote(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    try out.append(arena, '"');
    var view = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (view.nextCodepointSlice()) |slice| {
        const c = std.unicode.utf8Decode(slice) catch unreachable;
        switch (c) {
            0 => try out.appendSlice(arena, "\\0"),
            '\t' => try out.appendSlice(arena, "\\t"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '"' => try out.appendSlice(arena, "\\\""),
            1...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f...0x9f, 0xad, 0x300...0x36f, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x2064, 0xfe00...0xfe0f, 0xfeff => try out.print(arena, "\\u{{{x}}}", .{c}),
            else => try out.appendSlice(arena, slice),
        }
    }
    try out.append(arena, '"');
}

test "check defers to okcircom's parser without the tables" {
    if (comptime available) return;
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "t.circom", .bytes = "template {" };
    try std.testing.expect(try check(std.testing.allocator, src) == .unknown);
}
