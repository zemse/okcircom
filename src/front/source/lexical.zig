const std = @import("std");

// Character classes and comment handling follow parser/src/lang.lalrpop and parser_logic.rs `preprocess` at the pinned revision.
// They live here, not in the lexer, because include resolution scans file heads before the lexer lane exists in the build graph.

/// Every fixed terminal of the pinned grammar; each tag name is the exact spelling.
pub const Spelling = enum {
    assert,
    bus,
    circom,
    component,
    custom,
    custom_templates,
    @"else",
    extern_c,
    @"for",
    function,
    @"if",
    include,
    input,
    log,
    main,
    output,
    parallel,
    pragma,
    public,
    @"return",
    signal,
    template,
    @"var",
    @"while",
    @"_",
    @"(",
    @")",
    @"[",
    @"]",
    @"{",
    @"}",
    @",",
    @";",
    @":",
    @".",
    @"?",
    @"!",
    @"!=",
    @"~",
    @"+",
    @"++",
    @"+=",
    @"-",
    @"--",
    @"-=",
    @"-->",
    @"*",
    @"**",
    @"**=",
    @"*=",
    @"/",
    @"/=",
    @"\\",
    @"\\=",
    @"%",
    @"%=",
    @"^",
    @"^=",
    @"&",
    @"&&",
    @"&=",
    @"|",
    @"||",
    @"|=",
    @"<",
    @"<=",
    @"<<",
    @"<<=",
    @"<--",
    @"<==",
    @">",
    @">=",
    @">>",
    @">>=",
    @"=",
    @"==",
    @"===",
    @"==>",

    pub fn text(self: Spelling) []const u8 {
        return @tagName(self);
    }

    /// Keywords are reserved: the grammar's literal terminals win over equal-length identifiers.
    pub fn isKeyword(self: Spelling) bool {
        return std.ascii.isAlphabetic(self.text()[0]);
    }
};

const symbols = blk: {
    const names = @typeInfo(Spelling).@"enum".field_names;
    var list: [names.len]Spelling = undefined;
    var n = 0;
    for (names) |name| {
        const value = @field(Spelling, name);
        if (value.isKeyword()) continue;
        list[n] = value;
        n += 1;
    }
    const result = list[0..n].*;
    break :blk result;
};

/// Keyword named by an identifier spelling.
pub fn keyword(bytes: []const u8) ?Spelling {
    const value = std.meta.stringToEnum(Spelling, bytes) orelse return null;
    return if (value.isKeyword()) value else null;
}

/// The symbols by first byte, longest first.
const symbols_by_first = blk: {
    @setEvalBranchQuota(256 * symbols.len * 8);
    var table: [256][]const Spelling = @splat(&.{});
    for (0..256) |first| {
        var list: [symbols.len]Spelling = undefined;
        var n = 0;
        for (symbols) |value| {
            if (value.text()[0] != first) continue;
            var at = n;
            while (at > 0 and list[at - 1].text().len < value.text().len) : (at -= 1) list[at] = list[at - 1];
            list[at] = value;
            n += 1;
        }
        const found = list[0..n].*;
        table[first] = &found;
    }
    break :blk table;
};

/// Longest symbol terminal starting at `index`.
pub fn symbol(bytes: []const u8, index: usize) ?Spelling {
    for (symbols_by_first[bytes[index]]) |value| {
        if (std.mem.startsWith(u8, bytes[index..], value.text())) return value;
    }
    return null;
}

/// Byte length of the `char::is_whitespace` code point at `index`, or zero. Assumes valid UTF-8.
pub fn whitespace(bytes: []const u8, index: usize) usize {
    if (bytes[index] < 0x80) return switch (bytes[index]) {
        0x09...0x0d, 0x20 => 1,
        else => 0,
    };
    const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return 0;
    if (index + length > bytes.len) return 0;
    const point = std.unicode.utf8Decode(bytes[index..][0..length]) catch return 0;
    return switch (point) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => length,
        else => 0,
    };
}

/// End of a comment opened at `index`, or null when none opens there. A line comment keeps its newline.
pub fn comment(bytes: []const u8, index: usize) error{UnclosedComment}!?usize {
    if (index + 1 >= bytes.len or bytes[index] != '/') return null;
    return switch (bytes[index + 1]) {
        '/' => std.mem.indexOfScalarPos(u8, bytes, index + 2, '\n') orelse bytes.len,
        '*' => if (std.mem.indexOfPos(u8, bytes, index + 2, "*/")) |close| close + 2 else error.UnclosedComment,
        else => null,
    };
}

/// Index after whitespace and comments.
pub fn trivia(bytes: []const u8, index: usize) error{UnclosedComment}!usize {
    var at = index;
    while (at < bytes.len) {
        if (try comment(bytes, at)) |end| {
            at = end;
        } else {
            const length = whitespace(bytes, at);
            if (length == 0) break;
            at += length;
        }
    }
    return at;
}

/// End of `[$_]*[a-zA-Z][a-zA-Z$_0-9]*` at `index`.
pub fn identifier(bytes: []const u8, index: usize) ?usize {
    var at = index;
    while (at < bytes.len and (bytes[at] == '$' or bytes[at] == '_')) at += 1;
    if (at == bytes.len or !std.ascii.isAlphabetic(bytes[at])) return null;
    at += 1;
    while (at < bytes.len and (std.ascii.isAlphanumeric(bytes[at]) or bytes[at] == '$' or bytes[at] == '_')) at += 1;
    return at;
}

/// Decimal `[0-9]+` or hexadecimal `0x[0-9A-Fa-f]*` at `index`, whichever is longer.
pub fn number(bytes: []const u8, index: usize) ?struct { end: usize, radix: u8 } {
    if (index == bytes.len or !std.ascii.isDigit(bytes[index])) return null;
    var at = index;
    if (std.mem.startsWith(u8, bytes[index..], "0x")) {
        at += 2;
        while (at < bytes.len and std.ascii.isHex(bytes[at])) at += 1;
        return .{ .end = at, .radix = 16 };
    }
    while (at < bytes.len and std.ascii.isDigit(bytes[at])) at += 1;
    return .{ .end = at, .radix = 10 };
}

pub const StringError = error{ UnterminatedString, UnclosedComment };

/// End of the `"[^"\n]*"` literal at `index`, as seen after comment blanking. The preprocessor ignores
/// quotes, so `//` inside a literal ends the line and `/* */` inside one becomes spaces, newlines included.
pub fn string(bytes: []const u8, index: usize) StringError!usize {
    return walkString(bytes, index, null);
}

/// Literal contents between the quotes with comment bytes replaced by spaces, as the reference reads them.
pub fn stringValue(allocator: std.mem.Allocator, bytes: []const u8, index: usize) (StringError || error{OutOfMemory})![]u8 {
    const end = try string(bytes, index);
    const value = try allocator.dupe(u8, bytes[index + 1 .. end - 1]);
    errdefer allocator.free(value);
    _ = try walkString(bytes, index, value);
    return value;
}

fn walkString(bytes: []const u8, index: usize, blank: ?[]u8) StringError!usize {
    std.debug.assert(bytes[index] == '"');
    var at = index + 1;
    while (at < bytes.len) {
        if (try comment(bytes, at)) |end| {
            if (blank) |out| @memset(out[at - index - 1 .. end - index - 1], ' ');
            at = end;
            continue;
        }
        switch (bytes[at]) {
            '"' => return at + 1,
            '\n' => return error.UnterminatedString,
            else => at += 1,
        }
    }
    return error.UnterminatedString;
}

test "spellings are unique and symbols use the longest match" {
    try std.testing.expectEqual(Spelling.@"<==", symbol("<==>", 0).?);
    try std.testing.expectEqual(Spelling.@"<", symbol("<-x", 0).?);
    try std.testing.expectEqual(Spelling.@"\\=", symbol("\\=", 0).?);
    try std.testing.expectEqual(@as(?Spelling, null), symbol("$", 0));
    try std.testing.expectEqual(Spelling.@"else", keyword("else").?);
    try std.testing.expectEqual(@as(?Spelling, null), keyword("("));
    try std.testing.expectEqual(@as(?Spelling, null), keyword("elses"));
}
