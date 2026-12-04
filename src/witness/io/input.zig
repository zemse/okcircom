//! The input protocol of the reference `--wasm` runtime: `JSON.parse` of the input file, then
//! `witness_calculator.js` `qualify_input`, `fnvHash` lookup in the main-input table, `flatArray` size
//! checks and `normalize` (`BigInt(n) % p`, negatives lifted), and the wasm `setInputSignal` counter.
//! Values are reduced, never rejected for range. Checks run in the reference's order, so the first
//! rejection is the one the reference reports.
const std = @import("std");
const api = @import("api");

/// The active prime's modulus.
fn p() u256 {
    return api.modulus();
}

pub const Reason = enum {
    /// `JSON.parse` fails: `SyntaxError: ` and V8's message, held as the subject.
    syntax,
    /// A null reaches `qualify_input` (`TypeError: Cannot convert undefined or null to object`).
    null_value,
    /// Flattened array elements of different `typeof` (`Types are not the same in the key K`).
    mixed_types,
    /// `Not enough values for input signal K`.
    not_enough_values,
    /// `Too many values for input signal K`; also any non-empty value under a name the table lacks
    /// while the size the reference reads for it is zero (see `inputsReport`).
    too_many_values,
    /// `Signal K not found`: a name the table lacks, read after a negative input (see `inputsReport`).
    signal_not_found,
    /// A JSON number that is not an integer, or overflows to Infinity (`RangeError`).
    not_integer,
    /// A string `BigInt` rejects (`SyntaxError: Cannot convert S to a BigInt`).
    not_bigint,
    /// A set after the wasm counter reached zero, only reachable through aliased bus names
    /// (`Error: Error: Too many signals set.`).
    too_many_signals,
    /// `Not all inputs have been set. Only N out of M`.
    not_all_set,
    /// Nesting deep enough that `qualify_input` or `flatArray` overflows V8's stack (see `Qualifier`)
    /// (`RangeError: Maximum call stack size exceeded`).
    stack_overflow,
};

/// The first rejection. `subject` is V8's message for `syntax`, otherwise the qualified key or the
/// string `BigInt` rejected, as WTF-8, cut at a code point to the buffer.
pub const Rejection = struct {
    reason: Reason,
    subject_buffer: [1 << 16]u8 = undefined,
    subject_len: usize = 0,
    /// The rejected JSON number, for `not_integer`.
    number: f64 = 0,
    /// Values set and the main-input count, for `not_all_set`.
    set: u64 = 0,
    total: u64 = 0,

    pub fn subject(self: *const Rejection) []const u8 {
        return self.subject_buffer[0..self.subject_len];
    }

    /// Fills `out` in place, so recursive callers keep no buffer on the stack.
    noinline fn fill(out: *Rejection, reason: Reason, text: []const u8) void {
        out.reason = reason;
        out.number, out.set, out.total = .{ 0, 0, 0 };
        var len = @min(text.len, out.subject_buffer.len);
        while (len < text.len and len > 0 and text[len] & 0xC0 == 0x80) len -= 1;
        out.subject_len = len;
        @memcpy(out.subject_buffer[0..len], text[0..len]);
    }

    /// The reference's error line as node prints it, for example
    /// `Error: Too many values for input signal a`.
    pub fn format(self: *const Rejection, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const parts: [2][]const u8 = switch (self.reason) {
            .syntax => .{ "SyntaxError: ", "" },
            .null_value => .{ "TypeError: Cannot convert undefined or null to object", "" },
            .mixed_types => .{ "Error: Types are not the same in the key ", "" },
            .not_enough_values => .{ "Error: Not enough values for input signal ", "" },
            .too_many_values => .{ "Error: Too many values for input signal ", "" },
            .signal_not_found => .{ "Error: Signal ", " not found" },
            .not_integer => {
                try writer.writeAll("RangeError: The number ");
                try jsNumber(writer, self.number);
                return writer.writeAll(" cannot be converted to a BigInt because it is not an integer");
            },
            .not_bigint => .{ "SyntaxError: Cannot convert ", " to a BigInt" },
            .too_many_signals => .{ "Error: Error: Too many signals set.", "" },
            .not_all_set => return writer.print("Error: Not all inputs have been set. Only {d} out of {d}", .{ self.set, self.total }),
            .stack_overflow => .{ "RangeError: Maximum call stack size exceeded", "" },
        };
        try writer.writeAll(parts[0]);
        try writeText(writer, self.subject());
        try writer.writeAll(parts[1]);
    }
};

/// JavaScript `Number::toString` of a finite non-integer or an infinity.
fn jsNumber(writer: *std.Io.Writer, x: f64) std.Io.Writer.Error!void {
    if (std.math.isInf(x)) return writer.writeAll(if (x < 0) "-Infinity" else "Infinity");
    var buffer: [64]u8 = undefined;
    // Shortest round-trip digits as `d.ddde±x`.
    const scientific = std.fmt.bufPrint(&buffer, "{e}", .{@abs(x)}) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, scientific, 'e').?;
    var digits_buffer: [32]u8 = undefined;
    var k: usize = 0;
    for (scientific[0..e_at]) |c| if (c != '.') {
        digits_buffer[k] = c;
        k += 1;
    };
    while (k > 1 and digits_buffer[k - 1] == '0') k -= 1;
    const digits = digits_buffer[0..k];
    const n = (std.fmt.parseInt(i32, scientific[e_at + 1 ..], 10) catch unreachable) + 1;
    if (x < 0) try writer.writeByte('-');
    const kk: i32 = @intCast(k);
    if (kk <= n and n <= 21) {
        try writer.writeAll(digits);
        for (0..@intCast(n - kk)) |_| try writer.writeByte('0');
    } else if (0 < n and n <= 21) {
        try writer.print("{s}.{s}", .{ digits[0..@intCast(n)], digits[@intCast(n)..] });
    } else if (-6 < n and n <= 0) {
        try writer.writeAll("0.");
        for (0..@intCast(-n)) |_| try writer.writeByte('0');
        try writer.writeAll(digits);
    } else {
        try writer.writeByte(digits[0]);
        if (k > 1) try writer.print(".{s}", .{digits[1..]});
        try writer.print("e{c}{d}", .{ @as(u8, if (n - 1 < 0) '-' else '+'), @abs(n - 1) });
    }
}

/// A parsed JSON value. Object members are in `Object.keys` order with duplicates merged as `JSON.parse`
/// merges them: the last value at the first key's position. Strings and keys are WTF-8, so a lone
/// surrogate survives as in V8.
const Value = union(enum) {
    null,
    boolean: bool,
    /// The number's JSON text.
    number: []const u8,
    string: []const u8,
    array: []const Value,
    object: []const Member,

    const Member = struct { key: []const u8, value: Value };

    /// JavaScript `typeof`.
    fn kind(self: Value) enum { object, boolean, number, string } {
        return switch (self) {
            .null, .array, .object => .object,
            .boolean => .boolean,
            .number => .number,
            .string => .string,
        };
    }
};

/// `readFileSync(path, "utf8")`: the bytes as UTF-16 code units, each maximal invalid UTF-8
/// subsequence replaced by U+FFFD as the WHATWG decoder (and V8's) replaces it.
fn decode(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u16 {
    // No byte decodes to more than one unit, and four bytes to at most two.
    var out: std.ArrayList(u16) = try .initCapacity(arena, bytes.len);
    var needed: u2 = 0;
    var seen: u2 = 0;
    var codepoint: u21 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    var index: usize = 0;
    while (index < bytes.len) {
        const byte = bytes[index];
        if (needed == 0) {
            index += 1;
            switch (byte) {
                0x00...0x7F => out.appendAssumeCapacity(byte),
                0xC2...0xDF => {
                    needed = 1;
                    codepoint = byte & 0x1F;
                },
                0xE0...0xEF => {
                    if (byte == 0xE0) lower = 0xA0;
                    if (byte == 0xED) upper = 0x9F;
                    needed = 2;
                    codepoint = byte & 0x0F;
                },
                0xF0...0xF4 => {
                    if (byte == 0xF0) lower = 0x90;
                    if (byte == 0xF4) upper = 0x8F;
                    needed = 3;
                    codepoint = byte & 0x07;
                },
                else => out.appendAssumeCapacity(0xFFFD),
            }
            continue;
        }
        if (byte < lower or byte > upper) {
            // The sequence so far is replaced and this byte starts over.
            needed, seen, lower, upper = .{ 0, 0, 0x80, 0xBF };
            out.appendAssumeCapacity(0xFFFD);
            continue;
        }
        lower, upper = .{ 0x80, 0xBF };
        index += 1;
        codepoint = (codepoint << 6) | (byte & 0x3F);
        seen += 1;
        if (seen < needed) continue;
        needed, seen = .{ 0, 0 };
        if (codepoint < 0x10000) {
            out.appendAssumeCapacity(@intCast(codepoint));
        } else {
            out.appendAssumeCapacity(@intCast(0xD800 + ((codepoint - 0x10000) >> 10)));
            out.appendAssumeCapacity(@intCast(0xDC00 + (codepoint & 0x3FF)));
        }
    }
    if (needed != 0) out.appendAssumeCapacity(0xFFFD);
    return out.items;
}

/// UTF-16 code units as WTF-8: a surrogate pair as its code point, a lone surrogate as itself.
fn wtf8(arena: std.mem.Allocator, units: []const u16) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, units.len * 3);
    var index: usize = 0;
    while (index < units.len) : (index += 1) {
        var codepoint: u21 = units[index];
        if (codepoint >= 0xD800 and codepoint < 0xDC00 and index + 1 < units.len and units[index + 1] >= 0xDC00 and units[index + 1] < 0xE000) {
            codepoint = 0x10000 + ((codepoint - 0xD800) << 10) + (units[index + 1] - 0xDC00);
            index += 1;
        }
        var buffer: [4]u8 = undefined;
        out.appendSliceAssumeCapacity(buffer[0 .. std.unicode.wtf8Encode(codepoint, &buffer) catch unreachable]);
    }
    return out.items;
}

/// WTF-8 as node writes a string to a stream: UTF-8, each lone surrogate (or a cut sequence) as U+FFFD.
fn writeText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var index: usize = 0;
    while (index < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        if (index + width > text.len) return writer.writeAll("\u{FFFD}");
        const slice = text[index .. index + width];
        index += width;
        // Three-byte encodings of U+D800 to U+DFFF.
        if (width == 3 and slice[0] == 0xED and slice[1] >= 0xA0) {
            try writer.writeAll("\u{FFFD}");
        } else try writer.writeAll(slice);
    }
}

/// `JSON.parse` as V8 runs it: the same grammar, and on failure V8's message for the same position.
const Parser = struct {
    arena: std.mem.Allocator,
    source: []const u16,
    at: usize = 0,
    /// V8's `SyntaxError` message, set with `error.Syntax`.
    message: []const u8 = "",

    const Error = error{ OutOfMemory, Syntax };

    fn current(self: *const Parser) ?u16 {
        return if (self.at < self.source.len) self.source[self.at] else null;
    }

    fn is(self: *const Parser, c: u8) bool {
        return if (self.current()) |unit| unit == c else false;
    }

    fn digit(self: *const Parser) bool {
        return if (self.current()) |unit| unit >= '0' and unit <= '9' else false;
    }

    fn skipDigits(self: *Parser) void {
        while (self.digit()) self.at += 1;
    }

    fn skipSpace(self: *Parser) void {
        while (self.current()) |unit| switch (unit) {
            ' ', '\t', '\n', '\r' => self.at += 1,
            else => return,
        };
    }

    /// `Check`: skips whitespace and consumes `c` if it is next.
    fn check(self: *Parser, c: u8) bool {
        self.skipSpace();
        if (!self.is(c)) return false;
        self.at += 1;
        return true;
    }

    /// `Expect`: consumes `c` or fails with `message`.
    fn expect(self: *Parser, c: u8, message: []const u8) Error!void {
        if (!self.is(c)) return self.fail(message);
        self.at += 1;
    }

    fn expectNext(self: *Parser, c: u8, message: []const u8) Error!void {
        self.skipSpace();
        return self.expect(c, message);
    }

    /// `ReportUnexpectedToken` with a message of its own: `message`, then the cursor's position and V8's line and
    /// column (`\r\n`, `\r` and `\n` end a line).
    fn fail(self: *Parser, message: []const u8) Error {
        var line: usize = 1;
        var line_start: usize = 0;
        var index: usize = 0;
        while (index < self.at) : (index += 1) {
            if (self.source[index] == '\r' and index + 1 < self.at and self.source[index + 1] == '\n') index += 1;
            if (self.source[index] == '\r' or self.source[index] == '\n') {
                line += 1;
                line_start = index + 1;
            }
        }
        self.message = try std.fmt.allocPrint(self.arena, "{s} at position {d} (line {d} column {d})", .{ message, self.at, line, 1 + self.at - line_start });
        return error.Syntax;
    }

    /// `ReportUnexpectedCharacter`: the message V8 looks up for the character at the cursor. Context
    /// is the whole source up to 20 units, otherwise 10 units either side of the cursor.
    fn unexpected(self: *Parser) Error {
        const c = self.current() orelse {
            self.message = "Unexpected end of JSON input";
            return error.Syntax;
        };
        switch (c) {
            '"' => return self.fail("Unexpected string in JSON"),
            '-', '0'...'9' => return self.fail("Unexpected number in JSON"),
            else => {},
        }
        var text: std.Io.Writer.Allocating = .init(self.arena);
        self.describe(&text.writer, c) catch return error.OutOfMemory;
        self.message = text.written();
        return error.Syntax;
    }

    fn describe(self: *const Parser, writer: *std.Io.Writer, c: u16) std.Io.Writer.Error!void {
        const source = self.source;
        for ([_][]const u8{ "[object Object]", "undefined", "Infinity", "NaN" }) |special| {
            if (source.len != special.len) continue;
            for (source, special) |unit, byte| {
                if (unit != byte) break;
            } else {
                try writer.writeByte('"');
                try writeUnits(writer, source);
                return writer.writeAll("\" is not valid JSON");
            }
        }
        const context = 10;
        const pos = self.at;
        try writer.writeAll("Unexpected token '");
        try writeUnits(writer, &.{c});
        try writer.writeAll("', ");
        if (source.len <= 2 * context) {
            try writer.writeByte('"');
            try writeUnits(writer, source);
            try writer.writeAll("\"");
        } else if (pos < context) {
            try writer.writeByte('"');
            try writeUnits(writer, source[0 .. pos + context]);
            try writer.writeAll("\"...");
        } else if (pos < source.len - context) {
            try writer.writeAll("...\"");
            try writeUnits(writer, source[pos - context .. pos + context]);
            try writer.writeAll("\"...");
        } else {
            try writer.writeAll("...\"");
            try writeUnits(writer, source[pos - context ..]);
            try writer.writeAll("\"");
        }
        try writer.writeAll(" is not valid JSON");
    }

    /// `ScanLiteral`, the first character matched already.
    fn literal(self: *Parser, word: []const u8) Error!void {
        for (word[1..]) |c| {
            self.at += 1;
            if (!self.is(c)) return self.unexpected();
        }
        self.at += 1;
    }

    /// `ParseJsonNumber`: the number's text.
    fn number(self: *Parser) Error![]const u8 {
        const start = self.at;
        if (self.is('-')) self.at += 1;
        if (self.is('0')) {
            self.at += 1;
            if (self.digit()) return self.fail("Unexpected number in JSON");
        } else {
            if (!self.digit()) return self.fail("No number after minus sign in JSON");
            self.skipDigits();
        }
        if (self.is('.')) {
            self.at += 1;
            if (!self.digit()) return self.fail("Unterminated fractional number in JSON");
            self.skipDigits();
        }
        if (self.is('e') or self.is('E')) {
            self.at += 1;
            if (self.is('+') or self.is('-')) self.at += 1;
            if (!self.digit()) return self.fail("Exponent part is missing a number in JSON");
            self.skipDigits();
        }
        const text = try self.arena.alloc(u8, self.at - start);
        for (text, self.source[start..self.at]) |*byte, unit| byte.* = @intCast(unit);
        return text;
    }

    /// `ScanJsonString` after the opening quote: the string as WTF-8.
    fn string(self: *Parser) Error![]const u8 {
        var units: std.ArrayList(u16) = .empty;
        while (true) {
            const c = self.current() orelse return self.fail("Unterminated string in JSON");
            switch (c) {
                '"' => break,
                '\\' => {
                    self.at += 1;
                    const escape = self.current() orelse return self.unexpected();
                    if (escape > 0xFF) return self.unexpected();
                    try units.append(self.arena, switch (escape) {
                        '"', '\\', '/' => escape,
                        'b' => 0x08,
                        'f' => 0x0C,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => unit: {
                            var value: u16 = 0;
                            for (0..4) |_| {
                                self.at += 1;
                                const hex = self.current() orelse return self.fail("Bad Unicode escape in JSON");
                                if (hex > 0x7F) return self.fail("Bad Unicode escape in JSON");
                                value = value * 16 + (std.fmt.charToDigit(@intCast(hex), 16) catch return self.fail("Bad Unicode escape in JSON"));
                            }
                            break :unit value;
                        },
                        else => return self.fail("Bad escaped character in JSON"),
                    });
                },
                0x00...0x1F => return self.fail("Bad control character in string literal in JSON"),
                else => try units.append(self.arena, c),
            }
            self.at += 1;
        }
        self.at += 1;
        return wtf8(self.arena, units.items);
    }

    /// An open array (`key` unused) or object, as V8's continuation stack holds it.
    const Open = struct {
        object: bool,
        key: []const u8 = "",
        items: std.ArrayList(Value) = .empty,
        members: std.ArrayList(Value.Member) = .empty,
        positions: std.StringHashMapUnmanaged(usize) = .empty,
    };

    /// `ParseJsonValue`, iterative as V8's is, so nesting depth is bounded by memory only.
    fn document(self: *Parser) Error!Value {
        var open: std.ArrayList(Open) = .empty;
        while (true) {
            self.skipSpace();
            const c = self.current() orelse return self.unexpected();
            var value: Value = switch (c) {
                '"' => string: {
                    self.at += 1;
                    break :string .{ .string = try self.string() };
                },
                '-', '0'...'9' => .{ .number = try self.number() },
                '{' => object: {
                    self.at += 1;
                    if (self.check('}')) break :object .{ .object = &.{} };
                    try self.expectNext('"', "Expected property name or '}' in JSON");
                    const key = try self.string();
                    try self.expectNext(':', "Expected ':' after property name in JSON");
                    try open.append(self.arena, .{ .object = true, .key = key });
                    continue;
                },
                '[' => array: {
                    self.at += 1;
                    if (self.check(']')) break :array .{ .array = &.{} };
                    try open.append(self.arena, .{ .object = false });
                    continue;
                },
                't' => literal: {
                    try self.literal("true");
                    break :literal .{ .boolean = true };
                },
                'f' => literal: {
                    try self.literal("false");
                    break :literal .{ .boolean = false };
                },
                'n' => literal: {
                    try self.literal("null");
                    break :literal .null;
                },
                else => return self.unexpected(),
            };
            // Stores the value into the innermost open array or object, closing those that end.
            while (open.items.len > 0) {
                const top = &open.items[open.items.len - 1];
                if (top.object) {
                    const entry = try top.positions.getOrPut(self.arena, top.key);
                    if (entry.found_existing) {
                        top.members.items[entry.value_ptr.*].value = value;
                    } else {
                        entry.value_ptr.* = top.members.items.len;
                        try top.members.append(self.arena, .{ .key = top.key, .value = value });
                    }
                    if (self.check(',')) {
                        try self.expectNext('"', "Expected double-quoted property name in JSON");
                        top.key = try self.string();
                        try self.expectNext(':', "Expected ':' after property name in JSON");
                        break;
                    }
                    try self.expect('}', "Expected ',' or '}' after property value in JSON");
                    // Array-index keys first, ascending; the rest in insertion order.
                    std.mem.sort(Value.Member, top.members.items, {}, struct {
                        fn less(_: void, a: Value.Member, b: Value.Member) bool {
                            const x = arrayIndex(a.key) orelse return false;
                            const y = arrayIndex(b.key) orelse return true;
                            return x < y;
                        }
                    }.less);
                    value = .{ .object = top.members.items };
                } else {
                    try top.items.append(self.arena, value);
                    if (self.check(',')) break;
                    try self.expect(']', "Expected ',' or ']' after array element in JSON");
                    value = .{ .array = top.items.items };
                }
                _ = open.pop();
            } else return value;
        }
    }
};

/// UTF-16 code units as UTF-8, each lone surrogate as U+FFFD.
fn writeUnits(writer: *std.Io.Writer, units: []const u16) std.Io.Writer.Error!void {
    var index: usize = 0;
    while (index < units.len) : (index += 1) {
        var codepoint: u21 = units[index];
        if (codepoint >= 0xD800 and codepoint < 0xDC00 and index + 1 < units.len and units[index + 1] >= 0xDC00 and units[index + 1] < 0xE000) {
            codepoint = 0x10000 + ((codepoint - 0xD800) << 10) + (units[index + 1] - 0xDC00);
            index += 1;
        } else if (codepoint >= 0xD800 and codepoint < 0xE000) codepoint = 0xFFFD;
        try writer.printUnicodeCodepoint(codepoint);
    }
}

/// `JSON.parse(text)`; on `error.Syntax` V8's message is in `message`.
fn parse(arena: std.mem.Allocator, json: []const u8, message: *[]const u8) error{ OutOfMemory, Syntax }!Value {
    var parser: Parser = .{ .arena = arena, .source = try decode(arena, json) };
    errdefer message.* = parser.message;
    const root = try parser.document();
    parser.skipSpace();
    if (parser.current() != null) return parser.fail("Unexpected non-whitespace character after JSON");
    return root;
}

/// The array index a canonical numeric key names (`0` to `2^32 - 2`).
fn arrayIndex(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    const value = std.fmt.parseUnsigned(u64, key, 10) catch return null;
    if (value >= std.math.maxInt(u32)) return null;
    return @intCast(value);
}

const Leaf = struct { key: []const u8, value: Value };

/// `qualify_input` into `input1`: an ordered map from qualified key to the value assigned there.
///
/// It also tracks the reference's JavaScript stack, which the recursion of `qualify_input`,
/// `qualify_input_list` and `flatArray`'s `fillArray` overflows on deep nesting, in quarters of a
/// `fillArray` frame above the first `qualify_input`: an object member costs 14 (`qualify_input`,
/// `forEach` and its callback), a `qualify_input_list` call 7, the `qualify_input` it calls on an
/// element 7, each `fillArray` frame 4, and more than 31182 overflows. Fitted to where the pinned node
/// overflows on nested arrays, nested objects and arrays inside objects; node's own boundary moves by a
/// level with the process's environment (the working directory), and after about 100 nested lists of
/// objects V8 optimizes `qualify_input_list` into smaller frames, which this does not follow.
const Qualifier = struct {
    arena: std.mem.Allocator,
    leaves: std.ArrayList(Leaf) = .empty,
    positions: std.StringHashMapUnmanaged(usize) = .empty,
    rejection: *Rejection,

    const stack_limit = 31182;
    const member_frames = 14;
    const list_frame = 7;
    const fill_frame = 4;

    fn assign(self: *Qualifier, key: []const u8, value: Value) error{OutOfMemory}!void {
        // `input1["__proto__"] = v` sets the prototype, not a key.
        if (std.mem.eql(u8, key, "__proto__")) return;
        const entry = try self.positions.getOrPut(self.arena, key);
        if (entry.found_existing) {
            self.leaves.items[entry.value_ptr.*].value = value;
        } else {
            entry.value_ptr.* = self.leaves.items.len;
            try self.leaves.append(self.arena, .{ .key = key, .value = value });
        }
    }

    /// `qualify_input` with `stack` in use, its own frame included.
    fn qualify(self: *Qualifier, prefix: []const u8, value: Value, stack: u32) error{ OutOfMemory, Rejected }!void {
        if (stack > stack_limit) return self.reject(.stack_overflow, "");
        switch (value) {
            .array => {
                if (!fillFits(value, stack_limit - stack)) return self.reject(.stack_overflow, "");
                var flat: std.ArrayList(Value) = .empty;
                try flatten(self.arena, &flat, value);
                if (flat.items.len > 0) {
                    const kind = flat.items[0].kind();
                    for (flat.items[1..]) |item| if (item.kind() != kind) return self.reject(.mixed_types, prefix);
                    if (kind == .object) return self.qualifyList(prefix, value, stack + list_frame);
                }
                try self.assign(prefix, value);
            },
            .null => return self.reject(.null_value, ""),
            .object => |members| for (members) |member| {
                const key = if (prefix.len == 0) member.key else try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ prefix, member.key });
                try self.qualify(key, member.value, stack + member_frames);
            },
            else => try self.assign(prefix, value),
        }
    }

    fn qualifyList(self: *Qualifier, prefix: []const u8, value: Value, stack: u32) error{ OutOfMemory, Rejected }!void {
        if (stack > stack_limit) return self.reject(.stack_overflow, "");
        switch (value) {
            .array => |items| for (items, 0..) |item, index| {
                try self.qualifyList(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ prefix, index }), item, stack + list_frame);
            },
            else => try self.qualify(prefix, value, stack + list_frame),
        }
    }

    /// Whether `flatArray(value)`'s deepest `fillArray` frame fits in `room`.
    fn fillFits(value: Value, room: u32) bool {
        if (room < fill_frame) return false;
        switch (value) {
            .array => |items| for (items) |item| if (!fillFits(item, room - fill_frame)) return false,
            else => {},
        }
        return true;
    }

    fn reject(self: *Qualifier, reason: Reason, text: []const u8) error{Rejected} {
        self.rejection.fill(reason, text);
        return error.Rejected;
    }
};

/// `flatArray`.
fn flatten(arena: std.mem.Allocator, out: *std.ArrayList(Value), value: Value) error{OutOfMemory}!void {
    switch (value) {
        .array => |items| for (items) |item| try flatten(arena, out, item),
        else => try out.append(arena, value),
    }
}

/// `fnvHash` over the key's UTF-16 code units: FNV-1a 64, one code unit per round. `key` is WTF-8.
pub fn fnv(key: []const u8) u64 {
    var hash: u64 = 0xCBF29CE484222325;
    var view = std.unicode.Wtf8View.initUnchecked(key).iterator();
    while (view.nextCodepoint()) |codepoint| {
        if (codepoint < 0x10000) {
            hash = (hash ^ codepoint) *% 0x100000001B3;
        } else {
            const offset = codepoint - 0x10000;
            hash = (hash ^ (0xD800 + (offset >> 10))) *% 0x100000001B3;
            hash = (hash ^ (0xDC00 + (offset & 0x3FF))) *% 0x100000001B3;
        }
    }
    return hash;
}

fn mulMod(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * b) % p());
}

/// `normalize`: `BigInt(n) % p`, lifted when negative.
fn normalize(value: Value) error{ NotInteger, NotBigInt }!u256 {
    return switch (value) {
        .boolean => |b| @intFromBool(b),
        .number => |text| fromNumber(std.fmt.parseFloat(f64, text) catch return error.NotInteger),
        .string => |text| fromString(text),
        // Unreachable: qualification rejects null and recurses into objects and arrays.
        else => error.NotBigInt,
    };
}

fn fromNumber(x: f64) error{NotInteger}!u256 {
    if (!std.math.isFinite(x) or @trunc(x) != x) return error.NotInteger;
    const magnitude = @abs(x);
    if (magnitude == 0) return 0;
    const bits: u64 = @bitCast(magnitude);
    const exponent: i32 = @intCast(bits >> 52);
    const mantissa: u256 = (bits & ((1 << 52) - 1)) | (1 << 52);
    const shift = exponent - 1075;
    var reduced: u256 = undefined;
    if (shift < 0) {
        reduced = mantissa >> @intCast(-shift);
    } else {
        reduced = mantissa;
        for (0..@intCast(shift)) |_| reduced = mulMod(reduced, 2);
    }
    return negate(reduced % p(), x < 0);
}

fn negate(value: u256, negative: bool) u256 {
    return if (negative and value != 0) p() - value else value;
}

/// ECMAScript `StringToBigInt`: surrounding `StrWhiteSpace`, an empty string as zero, a signed decimal,
/// or an unsigned `0x`/`0o`/`0b` literal.
fn fromString(raw: []const u8) error{NotBigInt}!u256 {
    const text = trimJs(raw);
    if (text.len == 0) return 0;
    var digits = text;
    var radix: u8 = 10;
    var negative = false;
    const prefixed: ?u8 = if (text.len >= 2 and text[0] == '0') switch (std.ascii.toLower(text[1])) {
        'x' => 16,
        'o' => 8,
        'b' => 2,
        else => null,
    } else null;
    if (prefixed) |base| {
        radix = base;
        digits = text[2..];
    } else if (text[0] == '+' or text[0] == '-') {
        negative = text[0] == '-';
        digits = text[1..];
    }
    if (digits.len == 0) return error.NotBigInt;
    var value: u256 = 0;
    for (digits) |c| {
        const digit = std.fmt.charToDigit(c, radix) catch return error.NotBigInt;
        value = @intCast((@as(u512, value) * radix + digit) % p());
    }
    return negate(value, negative);
}

/// Strips ECMAScript `WhiteSpace` and `LineTerminator` from both ends of UTF-8 text.
fn trimJs(text: []const u8) []const u8 {
    var start: usize = 0;
    var end = text.len;
    while (start < end) {
        const width = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        const codepoint = std.unicode.utf8Decode(text[start .. start + width]) catch break;
        if (!jsSpace(codepoint)) break;
        start += width;
    }
    while (end > start) {
        var begin = end - 1;
        while (begin > start and text[begin] & 0xC0 == 0x80) begin -= 1;
        const codepoint = std.unicode.utf8Decode(text[begin..end]) catch break;
        if (!jsSpace(codepoint)) break;
        end = begin;
    }
    return text[start..end];
}

fn jsSpace(c: u21) bool {
    return switch (c) {
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// One main-input table entry: a qualified name and the inputs it sets, as `main_input_list` builds it.
const Entry = struct { name: []const u8, hash: u64, inputs: []const u32 };

/// Builds the table from main inputs in label order: a leaf entry per signal, bus field or bus-array
/// element (`b`, `b[1].x`), then each whole top-level bus (`b`) when no leaf took the name.
fn table(arena: std.mem.Allocator, names: []const []const u8) error{ OutOfMemory, InvalidCircuit }![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lists: std.ArrayList(std.ArrayList(u32)) = .empty;
    var wholes: std.ArrayList([]const u8) = .empty;
    var whole_lists: std.ArrayList(std.ArrayList(u32)) = .empty;
    for (names, 0..) |full, position| {
        if (!std.mem.startsWith(u8, full, "main.")) return error.InvalidCircuit;
        const name = full["main.".len..];
        var leaf = name.len;
        while (leaf > 0 and name[leaf - 1] == ']') {
            leaf = std.mem.lastIndexOfScalar(u8, name[0..leaf], '[') orelse return error.InvalidCircuit;
        }
        const whole = name[0 .. std.mem.indexOfAny(u8, name, ".[") orelse name.len];
        const index: u32 = @intCast(position);
        try addTo(arena, &entries, &lists, name[0..leaf], index);
        if (std.mem.indexOfScalar(u8, name, '.') != null) {
            for (wholes.items, 0..) |existing, at| {
                if (std.mem.eql(u8, existing, whole)) {
                    try whole_lists.items[at].append(arena, index);
                    break;
                }
            } else {
                try wholes.append(arena, whole);
                var list: std.ArrayList(u32) = .empty;
                try list.append(arena, index);
                try whole_lists.append(arena, list);
            }
        }
    }
    for (wholes.items, whole_lists.items) |whole, list| {
        for (entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, whole)) break;
        } else {
            try entries.append(arena, .{ .name = whole, .hash = fnv(whole), .inputs = &.{} });
            try lists.append(arena, list);
        }
    }
    for (entries.items, lists.items) |*entry, list| entry.inputs = list.items;
    return entries.items;
}

fn addTo(arena: std.mem.Allocator, entries: *std.ArrayList(Entry), lists: *std.ArrayList(std.ArrayList(u32)), name: []const u8, index: u32) error{OutOfMemory}!void {
    for (entries.items, lists.items) |entry, *list| {
        if (std.mem.eql(u8, entry.name, name)) return list.append(arena, index);
    }
    try entries.append(arena, .{ .name = name, .hash = fnv(name), .inputs = &.{} });
    var list: std.ArrayList(u32) = .empty;
    try list.append(arena, index);
    try lists.append(arena, list);
}

/// The main inputs of `signals` (`public_input` and `private_input`), by label.
fn mainInputs(arena: std.mem.Allocator, signals: []const api.Signal) error{OutOfMemory}![]const api.Signal {
    var out: std.ArrayList(api.Signal) = .empty;
    for (signals) |signal| switch (signal.kind) {
        .public_input, .private_input => try out.append(arena, signal),
        else => {},
    };
    std.mem.sort(api.Signal, out.items, {}, struct {
        fn less(_: void, a: api.Signal, b: api.Signal) bool {
            return a.label < b.label;
        }
    }.less);
    return out.items;
}

/// Parses `json` as the reference does and returns one value per main input of `signals`, in label
/// order. On a reference rejection fails with `InvalidCircuit` and fills `rejection`. Aliased bus names
/// can complete the wasm counter while leaving an input unset; such an input is zero, as in the
/// reference's zero-initialized signal memory.
///
/// For a name the table lacks, the wasm `getInputSignalSize` reads the size at address 12, the type
/// word of the Fr scratch element at address 8. It stays zero until `setInputSignal`'s `Fr_toInt`
/// negates an input above (p - 1) / 2 there, which leaves the long-form type, a negative i32. So such a
/// name has size zero before any negative input and is `signal_not_found` after one. Main's own run
/// (once the counter reaches zero) can rewrite that word; this model ignores it.
pub fn inputsReport(allocator: std.mem.Allocator, json: []const u8, signals: []const api.Signal, rejection: ?*Rejection) api.Failure!api.Owned([]const api.SignalValue) {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // A caller without a record still needs one to fill.
    const record = rejection orelse try scratch.create(Rejection);
    const fail = struct {
        fn fail(out: *Rejection, reason: Reason, text: []const u8) api.Failure {
            out.fill(reason, text);
            return error.InvalidCircuit;
        }
    }.fail;

    const inputs = try mainInputs(scratch, signals);
    const names = try scratch.alloc([]const u8, inputs.len);
    for (names, inputs) |*name, signal| name.* = signal.name;
    const entries = try table(scratch, names);

    var message: []const u8 = "";
    const root = parse(scratch, json, &message) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => fail(record, .syntax, message),
    };
    var qualifier: Qualifier = .{ .arena = scratch, .rejection = record };
    qualifier.qualify("", root, 0) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Rejected => error.InvalidCircuit,
    };

    const values = try scratch.alloc(?u256, inputs.len);
    @memset(values, null);
    var remaining: u64 = inputs.len;
    var set: u64 = 0;
    var negative = false;
    for (qualifier.leaves.items) |leaf| {
        const hash = fnv(leaf.key);
        var targets: []const u32 = &.{};
        for (entries) |entry| {
            if (entry.hash == hash) {
                targets = entry.inputs;
                break;
            }
        } else if (negative) return fail(record, .signal_not_found, leaf.key);
        var flat: std.ArrayList(Value) = .empty;
        try flatten(scratch, &flat, leaf.value);
        if (flat.items.len < targets.len) return fail(record, .not_enough_values, leaf.key);
        if (flat.items.len > targets.len) return fail(record, .too_many_values, leaf.key);
        for (flat.items, targets) |item, target| {
            const value = normalize(item) catch |err| switch (err) {
                error.NotInteger => {
                    record.fill(.not_integer, "");
                    record.number = std.fmt.parseFloat(f64, item.number) catch 0;
                    return error.InvalidCircuit;
                },
                error.NotBigInt => return fail(record, .not_bigint, item.string),
            };
            if (remaining == 0) return fail(record, .too_many_signals, "");
            values[target] = value;
            negative = negative or value > (p() - 1) / 2;
            remaining -= 1;
            set += 1;
        }
    }
    if (set < inputs.len) {
        record.fill(.not_all_set, "");
        record.set = set;
        record.total = inputs.len;
        return error.InvalidCircuit;
    }

    var owned = try api.Owned([]const api.SignalValue).init(allocator);
    errdefer owned.deinit();
    const out = try owned.arena.allocator().alloc(api.SignalValue, inputs.len);
    for (out, inputs, values) |*slot, signal, value| {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value orelse 0, .little);
        slot.* = .{ .signal = signal.id, .value = .{ .little_endian = bytes } };
    }
    owned.value = out;
    return owned;
}

test "fnv matches the reference hash" {
    // fnvHash("") is the offset basis; "a" is one FNV-1a round.
    try std.testing.expectEqual(@as(u64, 0xCBF29CE484222325), fnv(""));
    try std.testing.expectEqual(@as(u64, 0xAF63DC4C8601EC8C), fnv("a"));
}

test "JavaScript number rendering" {
    var buffer: [64]u8 = undefined;
    for ([_]struct { f64, []const u8 }{
        .{ 1.5, "1.5" },
        .{ -0.25, "-0.25" },
        .{ 1.5e-7, "1.5e-7" },
        .{ 0.000001, "0.000001" },
        .{ 1.5e21, "1.5e+21" },
        .{ 123456.75, "123456.75" },
        .{ std.math.inf(f64), "Infinity" },
    }) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try jsNumber(&writer, case[0]);
        try std.testing.expectEqualStrings(case[1], writer.buffered());
    }
}
