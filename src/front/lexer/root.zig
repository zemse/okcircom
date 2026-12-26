const std = @import("std");
const api = @import("api");
const source = @import("source");
const lexical = source.lexical;

pub const Spelling = lexical.Spelling;
pub const Kind = @FieldType(api.Token, "kind");
/// Circom's own parse errors (B41c).
pub const lalrpop = @import("lalrpop.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub fn tokenize(allocator: std.mem.Allocator, src: api.Source) api.Failure!api.Owned([]const api.Token) {
    return tokenizeReport(allocator, src, null);
}

/// Longest-match tokenization of the pinned grammar's terminals after reference comment blanking. On failure,
/// a non-null `report` receives the failing span: a token start, or the scan start of an unclosed comment.
pub fn tokenizeReport(allocator: std.mem.Allocator, src: api.Source, report: ?*api.Diagnostic) api.Failure!api.Owned([]const api.Token) {
    var owned = try api.Owned([]const api.Token).init(allocator);
    errdefer owned.deinit();
    const bytes = src.bytes;
    if (bytes.len > std.math.maxInt(u32)) return fail(report, .capacity, src, bytes.len, "source exceeds 32-bit spans", error.CapacityExceeded);
    if (!std.unicode.utf8ValidateSlice(bytes)) return fail(report, .invalid_source, src, 0, "source is not UTF-8", error.InvalidSource);

    var tokens: std.ArrayList(api.Token) = .empty;
    var index: usize = 0;
    while (true) {
        const start = lexical.trivia(bytes, index) catch return unclosed(report, src, index);
        _ = try api.TokenId.fromIndex(tokens.items.len);
        if (start == bytes.len) {
            try tokens.append(owned.arena.allocator(), .{ .kind = .eof, .span = span(src, start, start) });
            break;
        }
        const token = scan(bytes, start) catch |err| return fail(report, .invalid_source, src, start, switch (err) {
            error.InvalidToken => "invalid token",
            error.EmptyHex => "hexadecimal literal without digits",
            error.UnterminatedString => "unterminated string",
            error.UnclosedComment => return unclosed(report, src, start),
        }, error.InvalidSource);
        try tokens.append(owned.arena.allocator(), .{ .kind = token.kind, .span = span(src, start, token.end) });
        index = token.end;
    }
    owned.value = tokens.items;
    return owned;
}

fn span(src: api.Source, start: usize, end: usize) api.Span {
    return .{ .source = src.id, .start = @intCast(start), .end = @intCast(end) };
}

fn fail(report: ?*api.Diagnostic, kind: @FieldType(api.Diagnostic, "kind"), src: api.Source, at: usize, message: []const u8, err: api.Failure) api.Failure {
    if (report) |out| out.* = .{ .kind = kind, .span = if (at <= std.math.maxInt(u32)) span(src, at, src.bytes.len) else null, .message = message, .arena = out.arena };
    return err;
}

/// An unclosed block comment, with circom's P1005 report at `preprocess`'s `block_start`.
fn unclosed(report: ?*api.Diagnostic, src: api.Source, at: usize) api.Failure {
    const err = fail(report, .invalid_source, src, at, "unclosed block comment", error.InvalidSource);
    if (report) |out| {
        const start: u32 = @intCast(@min(blockStart(src.bytes), src.bytes.len));
        out.reference = .{ .code = "P1005", .message = "unterminated /* */", .first = .{ .span = .{ .source = src.id, .start = start, .end = start }, .message = "Comment starts here" } };
    }
    return err;
}

/// `parser_logic::preprocess`'s `block_start` for the comment left open: the count of characters up to and
/// including its `/*`, which the reference then uses as a byte offset.
fn blockStart(bytes: []const u8) usize {
    var state: enum { code, line, block } = .code;
    var location: usize = 0;
    var block_start: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (view.nextCodepoint()) |c0| {
        location += 1;
        switch (state) {
            .code => if (c0 == '/') {
                location += 1;
                const c1 = view.nextCodepoint() orelse break;
                if (c1 == '/') state = .line else if (c1 == '*') {
                    block_start = location;
                    state = .block;
                }
            },
            .line => if (c0 == '\n') {
                state = .code;
            },
            .block => if (c0 == '*') {
                location += 1;
                var next = view.nextCodepoint();
                while (next == '*') {
                    location += 1;
                    next = view.nextCodepoint();
                }
                if (next == '/') state = .code;
            },
        }
    }
    return block_start;
}

const ScanError = error{ InvalidToken, EmptyHex } || lexical.StringError;

fn scan(bytes: []const u8, start: usize) ScanError!struct { kind: Kind, end: usize } {
    if (lexical.identifier(bytes, start)) |end|
        return .{ .kind = if (lexical.keyword(bytes[start..end]) != null) .keyword else .identifier, .end = end };
    if (lexical.number(bytes, start)) |found| {
        // The reference's HEXNUMBER action panics on `0x` with no digits.
        if (found.radix == 16 and found.end == start + 2) return error.EmptyHex;
        return .{ .kind = .number, .end = found.end };
    }
    if (bytes[start] == '"') return .{ .kind = .string, .end = try lexical.string(bytes, start) };
    const value = lexical.symbol(bytes, start) orelse return error.InvalidToken;
    return .{ .kind = kindOf(value), .end = start + value.text().len };
}

pub fn kindOf(value: Spelling) Kind {
    if (value.isKeyword()) return .keyword;
    return switch (value) {
        .@"(", .@")", .@"[", .@"]", .@"{", .@"}", .@",", .@";", .@".", ._ => .punctuation,
        else => .operator,
    };
}

/// Terminal of a keyword, operator or punctuation token.
pub fn spelling(src: api.Source, token: api.Token) error{InvalidSpan}!?Spelling {
    return switch (token.kind) {
        .keyword => std.meta.stringToEnum(Spelling, try token.span.bytes(src)),
        .operator, .punctuation => {
            const bytes = try token.span.bytes(src);
            if (bytes.len == 0) return null;
            const value = lexical.symbol(bytes, 0) orelse return null;
            return if (value.text().len == bytes.len) value else null;
        },
        else => null,
    };
}

pub const Number = struct { radix: u8, digits: []const u8 };

/// Unprefixed digits of a number token, in the form `field.parse` accepts.
pub fn number(src: api.Source, token: api.Token) error{ InvalidSpan, InvalidSource }!Number {
    const bytes = try token.span.bytes(src);
    if (token.kind != .number or bytes.len == 0) return error.InvalidSource;
    if (std.mem.startsWith(u8, bytes, "0x")) return .{ .radix = 16, .digits = bytes[2..] };
    return .{ .radix = 10, .digits = bytes };
}

/// Contents of a string token as the reference reads them, with block comments inside blanked to spaces.
pub fn string(allocator: std.mem.Allocator, src: api.Source, token: api.Token) error{ InvalidSpan, InvalidSource, OutOfMemory }![]u8 {
    _ = try token.span.bytes(src);
    if (token.kind != .string) return error.InvalidSource;
    return lexical.stringValue(allocator, src.bytes, token.span.start) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnterminatedString, error.UnclosedComment => error.InvalidSource,
    };
}

test "lexer root dispatch" {
    try checkSupport();
    const src: api.Source = .{ .id = @fromBackingInt(@intCast(0)), .path = "t.circom", .bytes = "a <== 0x1f;" };
    var owned = try tokenize(std.testing.allocator, src);
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 5), owned.value.len);
    try std.testing.expectEqual(Spelling.@"<==", (try spelling(src, owned.value[1])).?);
    try std.testing.expectEqualStrings("1f", (try number(src, owned.value[2])).digits);
    std.testing.refAllDecls(@This());
}
