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
    /// `JSON.parse` fails (`SyntaxError`). Also invalid UTF-8 and unpaired `\u` surrogates, which the
    /// reference decodes or keeps and this parser rejects.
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
};

/// The first rejection. `subject` is the qualified key, or the string `BigInt` rejected, truncated to
/// the buffer.
pub const Rejection = struct {
    reason: Reason,
    subject_buffer: [256]u8 = undefined,
    subject_len: usize = 0,
    /// The rejected JSON number, for `not_integer`.
    number: f64 = 0,
    /// Values set and the main-input count, for `not_all_set`.
    set: u64 = 0,
    total: u64 = 0,

    pub fn subject(self: *const Rejection) []const u8 {
        return self.subject_buffer[0..self.subject_len];
    }

    fn init(reason: Reason, text: []const u8) Rejection {
        var out: Rejection = .{ .reason = reason };
        out.subject_len = @min(text.len, out.subject_buffer.len);
        @memcpy(out.subject_buffer[0..out.subject_len], text[0..out.subject_len]);
        return out;
    }

    /// The reference's error line as node prints it, for example
    /// `Error: Too many values for input signal a`. `syntax` renders without V8's parser detail.
    pub fn format(self: *const Rejection, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const text = self.subject();
        switch (self.reason) {
            .syntax => try writer.writeAll("SyntaxError"),
            .null_value => try writer.writeAll("TypeError: Cannot convert undefined or null to object"),
            .mixed_types => try writer.print("Error: Types are not the same in the key {s}", .{text}),
            .not_enough_values => try writer.print("Error: Not enough values for input signal {s}", .{text}),
            .too_many_values => try writer.print("Error: Too many values for input signal {s}", .{text}),
            .signal_not_found => try writer.print("Error: Signal {s} not found", .{text}),
            .not_integer => {
                try writer.writeAll("RangeError: The number ");
                try jsNumber(writer, self.number);
                try writer.writeAll(" cannot be converted to a BigInt because it is not an integer");
            },
            .not_bigint => try writer.print("SyntaxError: Cannot convert {s} to a BigInt", .{text}),
            .too_many_signals => try writer.writeAll("Error: Error: Too many signals set."),
            .not_all_set => try writer.print("Error: Not all inputs have been set. Only {d} out of {d}", .{ self.set, self.total }),
        }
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
/// merges them: the last value at the first key's position.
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

const Parser = struct {
    arena: std.mem.Allocator,
    scanner: std.json.Scanner,

    fn value(self: *Parser) error{ OutOfMemory, Syntax }!Value {
        const token = self.scanner.nextAlloc(self.arena, .alloc_always) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Syntax,
        };
        return self.from(token);
    }

    fn from(self: *Parser, token: std.json.Token) error{ OutOfMemory, Syntax }!Value {
        switch (token) {
            .null => return .null,
            .true => return .{ .boolean = true },
            .false => return .{ .boolean = false },
            .allocated_number => |text| return .{ .number = text },
            .allocated_string => |text| return .{ .string = text },
            .array_begin => {
                var items: std.ArrayList(Value) = .empty;
                while (true) {
                    const next = self.scanner.nextAlloc(self.arena, .alloc_always) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.Syntax,
                    };
                    if (next == .array_end) break;
                    try items.append(self.arena, try self.from(next));
                }
                return .{ .array = items.items };
            },
            .object_begin => {
                var members: std.ArrayList(Value.Member) = .empty;
                var positions: std.StringHashMapUnmanaged(usize) = .empty;
                while (true) {
                    const next = self.scanner.nextAlloc(self.arena, .alloc_always) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.Syntax,
                    };
                    const key = switch (next) {
                        .object_end => break,
                        .allocated_string => |text| text,
                        else => return error.Syntax,
                    };
                    const member = try self.value();
                    const entry = try positions.getOrPut(self.arena, key);
                    if (entry.found_existing) {
                        members.items[entry.value_ptr.*].value = member;
                    } else {
                        entry.value_ptr.* = members.items.len;
                        try members.append(self.arena, .{ .key = key, .value = member });
                    }
                }
                // Array-index keys first, ascending; the rest in insertion order.
                std.mem.sort(Value.Member, members.items, {}, struct {
                    fn less(_: void, a: Value.Member, b: Value.Member) bool {
                        const x = arrayIndex(a.key) orelse return false;
                        const y = arrayIndex(b.key) orelse return true;
                        return x < y;
                    }
                }.less);
                return .{ .object = members.items };
            },
            else => return error.Syntax,
        }
    }
};

/// The array index a canonical numeric key names (`0` to `2^32 - 2`).
fn arrayIndex(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    const value = std.fmt.parseUnsigned(u64, key, 10) catch return null;
    if (value >= std.math.maxInt(u32)) return null;
    return @intCast(value);
}

fn parse(arena: std.mem.Allocator, json: []const u8) error{ OutOfMemory, Syntax }!Value {
    if (!std.unicode.utf8ValidateSlice(json)) return error.Syntax;
    var parser: Parser = .{ .arena = arena, .scanner = .initCompleteInput(arena, json) };
    const root = try parser.value();
    const end = parser.scanner.next() catch return error.Syntax;
    if (end != .end_of_document) return error.Syntax;
    return root;
}

const Leaf = struct { key: []const u8, value: Value };

/// `qualify_input` into `input1`: an ordered map from qualified key to the value assigned there.
const Qualifier = struct {
    arena: std.mem.Allocator,
    leaves: std.ArrayList(Leaf) = .empty,
    positions: std.StringHashMapUnmanaged(usize) = .empty,
    rejection: ?Rejection = null,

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

    fn qualify(self: *Qualifier, prefix: []const u8, value: Value) error{ OutOfMemory, Rejected }!void {
        switch (value) {
            .array => {
                var flat: std.ArrayList(Value) = .empty;
                try flatten(self.arena, &flat, value);
                if (flat.items.len > 0) {
                    const kind = flat.items[0].kind();
                    for (flat.items[1..]) |item| if (item.kind() != kind) return self.reject(.init(.mixed_types, prefix));
                    if (kind == .object) return self.qualifyList(prefix, value);
                }
                try self.assign(prefix, value);
            },
            .null => return self.reject(.init(.null_value, "")),
            .object => |members| for (members) |member| {
                const key = if (prefix.len == 0) member.key else try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ prefix, member.key });
                try self.qualify(key, member.value);
            },
            else => try self.assign(prefix, value),
        }
    }

    fn qualifyList(self: *Qualifier, prefix: []const u8, value: Value) error{ OutOfMemory, Rejected }!void {
        switch (value) {
            .array => |items| for (items, 0..) |item, index| {
                try self.qualifyList(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ prefix, index }), item);
            },
            else => try self.qualify(prefix, value),
        }
    }

    fn reject(self: *Qualifier, rejection: Rejection) error{Rejected} {
        self.rejection = rejection;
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

/// `fnvHash` over the key's UTF-16 code units: FNV-1a 64, one code unit per round.
pub fn fnv(key: []const u8) u64 {
    var hash: u64 = 0xCBF29CE484222325;
    var view = std.unicode.Utf8View.initUnchecked(key).iterator();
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
    const fail = struct {
        fn fail(out: ?*Rejection, value: Rejection) api.Failure {
            if (out) |slot| slot.* = value;
            return error.InvalidCircuit;
        }
    }.fail;

    const inputs = try mainInputs(scratch, signals);
    const names = try scratch.alloc([]const u8, inputs.len);
    for (names, inputs) |*name, signal| name.* = signal.name;
    const entries = try table(scratch, names);

    const root = parse(scratch, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => fail(rejection, .init(.syntax, "")),
    };
    var qualifier: Qualifier = .{ .arena = scratch };
    qualifier.qualify("", root) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Rejected => fail(rejection, qualifier.rejection.?),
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
        } else if (negative) return fail(rejection, .init(.signal_not_found, leaf.key));
        var flat: std.ArrayList(Value) = .empty;
        try flatten(scratch, &flat, leaf.value);
        if (flat.items.len < targets.len) return fail(rejection, .init(.not_enough_values, leaf.key));
        if (flat.items.len > targets.len) return fail(rejection, .init(.too_many_values, leaf.key));
        for (flat.items, targets) |item, target| {
            const value = normalize(item) catch |err| return fail(rejection, switch (err) {
                error.NotInteger => blk: {
                    var out: Rejection = .init(.not_integer, "");
                    out.number = std.fmt.parseFloat(f64, item.number) catch 0;
                    break :blk out;
                },
                error.NotBigInt => .init(.not_bigint, item.string),
            });
            if (remaining == 0) return fail(rejection, .init(.too_many_signals, ""));
            values[target] = value;
            negative = negative or value > (p() - 1) / 2;
            remaining -= 1;
            set += 1;
        }
    }
    if (set < inputs.len) {
        var out: Rejection = .init(.not_all_set, "");
        out.set = set;
        out.total = inputs.len;
        return fail(rejection, out);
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
