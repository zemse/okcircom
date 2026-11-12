//! Test-only longest-match tokenizer standing in for B05's `lexer.tokenize`, which the elaborate lane's build
//! graph does not import; a copy of tests/semantic/scan.zig. It covers the terminals the fixtures use:
//! identifiers, keywords, decimal and hex numbers, strings, `//` and `/* */` comments, and every fixed symbol
//! of the pinned grammar.
const std = @import("std");
const api = @import("api");

const keywords = [_][]const u8{
    "assert",   "bus",      "circom", "component", "custom", "custom_templates", "else", "extern_c",
    "for",      "function", "if",     "include",   "input",  "log",              "main", "output",
    "parallel", "pragma",   "public", "return",    "signal", "template",         "var",  "while",
};

const symbols = [_][]const u8{
    "(",   ")", "[",  "]",   "{",   "}",  ",",  ";",   ":",  ".",  "?",   "!",   "!=",  "~", "+",  "++",
    "+=",  "-", "--", "-=",  "-->", "*",  "**", "**=", "*=", "/",  "/=",  "\\",  "\\=", "%", "%=", "^",
    "^=",  "&", "&&", "&=",  "|",   "||", "|=", "<",   "<=", "<<", "<<=", "<--", "<==", ">", ">=", ">>",
    ">>=", "=", "==", "===", "==>",
};

const punctuation = "()[]{},;.";

fn identifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$';
}

pub fn tokenize(allocator: std.mem.Allocator, src: api.Source) ![]api.Token {
    const bytes = src.bytes;
    var tokens: std.ArrayList(api.Token) = .empty;
    errdefer tokens.deinit(allocator);
    var index: usize = 0;
    while (true) {
        while (index < bytes.len) {
            if (std.ascii.isWhitespace(bytes[index])) {
                index += 1;
            } else if (std.mem.startsWith(u8, bytes[index..], "//")) {
                index = std.mem.indexOfScalarPos(u8, bytes, index, '\n') orelse bytes.len;
            } else if (std.mem.startsWith(u8, bytes[index..], "/*")) {
                index = (std.mem.indexOfPos(u8, bytes, index + 2, "*/") orelse return error.InvalidSource) + 2;
            } else break;
        }
        const start = index;
        if (start == bytes.len) {
            try tokens.append(allocator, .{ .kind = .eof, .span = .{ .source = src.id, .start = @intCast(start), .end = @intCast(start) } });
            return tokens.toOwnedSlice(allocator);
        }
        var kind: @FieldType(api.Token, "kind") = undefined;
        const byte = bytes[start];
        if (std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$') {
            while (index < bytes.len and identifierByte(bytes[index])) index += 1;
            const word = bytes[start..index];
            kind = .identifier;
            if (std.mem.eql(u8, word, "_")) kind = .punctuation;
            for (keywords) |keyword| if (std.mem.eql(u8, word, keyword)) {
                kind = .keyword;
            };
        } else if (std.ascii.isDigit(byte)) {
            index += 1;
            if (byte == '0' and index < bytes.len and bytes[index] == 'x') {
                index += 1;
                while (index < bytes.len and std.ascii.isHex(bytes[index])) index += 1;
            } else {
                while (index < bytes.len and std.ascii.isDigit(bytes[index])) index += 1;
            }
            kind = .number;
        } else if (byte == '"') {
            index = (std.mem.indexOfScalarPos(u8, bytes, start + 1, '"') orelse return error.InvalidSource) + 1;
            kind = .string;
        } else {
            var best: usize = 0;
            for (symbols) |symbol| if (symbol.len > best and std.mem.startsWith(u8, bytes[start..], symbol)) {
                best = symbol.len;
            };
            if (best == 0) return error.InvalidSource;
            index += best;
            kind = if (best == 1 and std.mem.indexOfScalar(u8, punctuation, byte) != null) .punctuation else .operator;
        }
        try tokens.append(allocator, .{ .kind = kind, .span = .{ .source = src.id, .start = @intCast(start), .end = @intCast(index) } });
    }
}
