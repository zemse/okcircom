//! Token-level mutations of a generated program (B41c), so the differential runner reaches circom's parse errors:
//! one to three edits, each deleting, duplicating, swapping, replacing, inserting before or truncating after one
//! token. Tokens are split roughly (words, numbers, strings, the grammar's operators, any other character);
//! exact lexing is the compilers' business. The same seed and source always give the same bytes.
const std = @import("std");

pub const Edit = enum { delete, duplicate, swap, replace, insert, truncate };

pub const Malformed = struct {
    source: []u8,
    /// The first edit applied, for the reproducer record.
    edit: Edit,
    edits: u8,
};

/// Terminals and junk a replacement or insertion draws from: grammar terminals, near misses and characters no
/// terminal starts with.
const vocabulary = [_][]const u8{
    ";",       ",",     "(",         ")",   "{",        "}",      "[",      "]",      ".",        "=",        "<==",    "==>",
    "<--",     "-->",   "===",       "+",   "*",        "?",      ":",      "++",     "--",       "+=",       "signal", "input",
    "output",  "var",   "component", "if",  "else",     "for",    "while",  "return", "template", "function", "main",   "pragma",
    "include", "log",   "assert",    "bus", "parallel", "custom", "public", "_",      "x",        "1",        "0x1f",   "\"s\"",
    "@",       "#",     "$",         "`",   "'",        "\"",     "\u{e9}", "\\",     "/*",       "//",       "<===",   "=>",
    "circom",  "2.0.0", "extern_c",
};

const operators = [_][]const u8{ "<==", "==>", "<--", "-->", "===", "**=", "<<=", ">>=", "\\=", "==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "**", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=" };

const Span = struct { start: usize, end: usize };

fn split(arena: std.mem.Allocator, source: []const u8) error{OutOfMemory}![]Span {
    var spans: std.ArrayList(Span) = .empty;
    var at: usize = 0;
    while (at < source.len) {
        const c = source[at];
        if (std.ascii.isWhitespace(c)) {
            at += 1;
            continue;
        }
        var end = at + 1;
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') {
            while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '_' or source[end] == '$')) end += 1;
        } else if (c == '"') {
            while (end < source.len and source[end] != '"' and source[end] != '\n') end += 1;
            if (end < source.len and source[end] == '"') end += 1;
        } else for (operators) |operator| {
            if (std.mem.startsWith(u8, source[at..], operator)) {
                end = at + operator.len;
                break;
            }
        }
        try spans.append(arena, .{ .start = at, .end = end });
        at = end;
    }
    return spans.items;
}

/// `source` with one to three token edits drawn from `seed`; swapping the last token deletes it. The caller owns
/// the result.
pub fn malform(allocator: std.mem.Allocator, seed: u64, source: []const u8) error{OutOfMemory}!Malformed {
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x6a09e667f3bcc909);
    const random = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var current: []const u8 = try arena.dupe(u8, source);
    const edits: u8 = 1 + random.uintLessThan(u8, 3);
    var first: Edit = .delete;
    for (0..edits) |index| {
        const spans = try split(arena, current);
        if (spans.len == 0) break;
        const edit = std.enums.values(Edit)[random.uintLessThan(usize, std.enums.values(Edit).len)];
        if (index == 0) first = edit;
        const at = random.uintLessThan(usize, spans.len);
        const token = spans[at];
        const word = vocabulary[random.uintLessThan(usize, vocabulary.len)];
        const next = if (at + 1 < spans.len) spans[at + 1] else token;
        current = switch (edit) {
            .delete => try std.mem.concat(arena, u8, &.{ current[0..token.start], current[token.end..] }),
            .duplicate => try std.mem.concat(arena, u8, &.{ current[0..token.end], " ", current[token.start..] }),
            .swap => if (at + 1 == spans.len) current[0..token.start] else try std.mem.concat(arena, u8, &.{ current[0..token.start], current[next.start..next.end], current[token.end..next.start], current[token.start..token.end], current[next.end..] }),
            .replace => try std.mem.concat(arena, u8, &.{ current[0..token.start], word, current[token.end..] }),
            .insert => try std.mem.concat(arena, u8, &.{ current[0..token.start], word, " ", current[token.start..] }),
            .truncate => current[0..token.end],
        };
        if (edit == .truncate) break;
    }
    return .{ .source = try allocator.dupe(u8, current), .edit = first, .edits = edits };
}

test "malformation is deterministic and changes the program" {
    const allocator = std.testing.allocator;
    const source = "template A() {\n    signal input a;\n    signal output b;\n    b <== a * a;\n}\ncomponent main = A();\n";
    var changed: usize = 0;
    for (0..200) |seed| {
        const first = try malform(allocator, seed, source);
        defer allocator.free(first.source);
        const second = try malform(allocator, seed, source);
        defer allocator.free(second.source);
        try std.testing.expectEqualStrings(first.source, second.source);
        if (!std.mem.eql(u8, first.source, source)) changed += 1;
    }
    try std.testing.expect(changed > 180);
}
