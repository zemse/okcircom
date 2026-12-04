const std = @import("std");
const api = @import("api");
const lane = @import("lane");

// Input-protocol cases follow behaviour observed from the pinned reference's `generate_witness.js`
// (tools/witness_reference); `golden.zig` replays the committed reference captures.
const testing = std.testing;
const gpa = testing.allocator;

test {
    _ = @import("wtns.zig");
    _ = @import("golden.zig");
}

const p: u256 = api.field_modulus;

test "support is enabled" {
    try lane.checkSupport();
}

fn signal(id: u32, name: []const u8, kind: @FieldType(api.Signal, "kind")) api.Signal {
    return .{ .id = @fromBackingInt(id), .label = id, .instance = @fromBackingInt(0), .name = name, .kind = kind };
}

/// `template T() { signal input a; signal input b[2]; signal output c; }` with `a` public.
const plain = [_]api.Signal{
    signal(0, "one", .constant),
    signal(1, "main.c", .public_output),
    signal(2, "main.a", .public_input),
    signal(3, "main.b[0]", .private_input),
    signal(4, "main.b[1]", .private_input),
};

/// `bus P() { signal x; signal y[2]; }` and `input P() b[2]; signal input k;`.
const bused = [_]api.Signal{
    signal(0, "one", .constant),
    signal(1, "main.o", .public_output),
    signal(2, "main.b[0].x", .private_input),
    signal(3, "main.b[0].y[0]", .private_input),
    signal(4, "main.b[0].y[1]", .private_input),
    signal(5, "main.b[1].x", .private_input),
    signal(6, "main.b[1].y[0]", .private_input),
    signal(7, "main.b[1].y[1]", .private_input),
    signal(8, "main.k", .private_input),
};

fn expectValues(signals: []const api.Signal, json: []const u8, expected: []const u256) !void {
    var rejection: lane.Rejection = undefined;
    var owned = lane.inputsReport(gpa, json, signals, &rejection) catch |err| {
        std.debug.print("{s}: {t} {f}\n", .{ json, err, rejection });
        return err;
    };
    defer owned.deinit();
    try testing.expectEqual(expected.len, owned.value.len);
    for (expected, owned.value) |want, got| try testing.expectEqual(want, std.mem.readInt(u256, &got.value.little_endian, .little));
}

fn expectRejection(signals: []const api.Signal, json: []const u8, message: []const u8) !void {
    var rejection: lane.Rejection = undefined;
    try testing.expectError(error.InvalidCircuit, lane.inputsReport(gpa, json, signals, &rejection));
    const text = try std.fmt.allocPrint(gpa, "{f}", .{rejection});
    defer gpa.free(text);
    try testing.expectEqualStrings(message, text);
}

test "values: decimal and hex strings, numbers, booleans, signs and reduction" {
    try expectValues(&plain, "{\"a\":\"3\",\"b\":[4,5]}", &.{ 3, 4, 5 });
    try expectValues(&plain, "{\"a\":\"0x10\",\"b\":[true,false]}", &.{ 16, 1, 0 });
    try expectValues(&plain, "{\"a\":\"0b11\",\"b\":[\"0o7\",\"0X1f\"]}", &.{ 3, 7, 31 });
    try expectValues(&plain, "{\"a\":\"\",\"b\":[\"  7 \",\"-1\"]}", &.{ 0, 7, p - 1 });
    try expectValues(&plain, "{\"a\":\"+5\",\"b\":[1,2]}", &.{ 5, 1, 2 });
    try expectValues(&plain, "{\"a\":\"\\u00a03\\u2028\",\"b\":[1,2]}", &.{ 3, 1, 2 });
    try expectValues(&plain, "{\"a\":-1,\"b\":[-0,1e2]}", &.{ p - 1, 0, 100 });
    // p + 1 and -p - 1 reduce; 2^64 + 1 as a double is 2^64.
    try expectValues(&plain, "{\"a\":\"21888242871839275222246405745257275088548364400416034343698204186575808495618\",\"b\":[\"-21888242871839275222246405745257275088548364400416034343698204186575808495618\",\"18446744073709551617\"]}", &.{ 1, p - 1, (1 << 64) + 1 });
    try expectValues(&plain, "{\"a\":18446744073709551617,\"b\":[0,0]}", &.{ 1 << 64, 0, 0 });
    // 1e300 as a double, reduced.
    const big: u1024 = @intFromFloat(@as(f64, 1e300));
    try expectValues(&plain, "{\"a\":1e300,\"b\":[0,0]}", &.{ @intCast(big % p), 0, 0 });
}

test "shapes: nesting flattens, order and duplicates follow JSON.parse" {
    try expectValues(&plain, "{\"a\":3,\"b\":[[4],[5]]}", &.{ 3, 4, 5 });
    try expectValues(&plain, "{\"b\":[1,2],\"a\":[3]}", &.{ 3, 1, 2 });
    try expectValues(&plain, "{\"a\":3,\"a\":4,\"b\":[1,2]}", &.{ 4, 1, 2 });
    // Unknown names with no values set nothing; `__proto__` is never a key.
    try expectValues(&plain, "{\"zz\":[],\"a\":3,\"b\":[1,2],\"__proto__\":9}", &.{ 3, 1, 2 });
}

test "rejections match the reference messages" {
    try expectRejection(&plain, "{\"a\":3,\"b\":[4,5],\"zz\":1}", "Error: Too many values for input signal zz");
    try expectRejection(&plain, "{\"a\":3}", "Error: Not all inputs have been set. Only 1 out of 3");
    try expectRejection(&plain, "{\"a\":3,\"b\":[4,5,6]}", "Error: Too many values for input signal b");
    try expectRejection(&plain, "{\"a\":[],\"b\":[1,2]}", "Error: Not enough values for input signal a");
    try expectRejection(&plain, "{\"a\":1.5,\"b\":[1,2]}", "RangeError: The number 1.5 cannot be converted to a BigInt because it is not an integer");
    try expectRejection(&plain, "{\"a\":1e400,\"b\":[1,2]}", "RangeError: The number Infinity cannot be converted to a BigInt because it is not an integer");
    try expectRejection(&plain, "{\"a\":3,\"b\":[4,\"5\"]}", "Error: Types are not the same in the key b");
    try expectRejection(&plain, "{\"a\":null,\"b\":[1,2]}", "TypeError: Cannot convert undefined or null to object");
    try expectRejection(&plain, "{\"a\":\"-0x1\",\"b\":[1,2]}", "SyntaxError: Cannot convert -0x1 to a BigInt");
    try expectRejection(&plain, "{\"a\":\"1e3\",\"b\":[1,2]}", "SyntaxError: Cannot convert 1e3 to a BigInt");
    // Array-index keys come first.
    try expectRejection(&plain, "{\"b\":[1,2],\"a\":3,\"1\":3}", "Error: Too many values for input signal 1");
    try expectRejection(&plain, "{\"a\":{\"x\":3},\"b\":[1,2]}", "Error: Too many values for input signal a.x");
    try expectRejection(&plain, "[1,2,3]", "Error: Too many values for input signal ");
    try expectRejection(&plain, "{\"a\":3,\"b\":{\"0\":1,\"1\":2}}", "Error: Too many values for input signal b.0");
    try expectRejection(&plain, "{\"a\":3,\"b\":[1,2]", "SyntaxError: Expected ',' or '}' after property value in JSON at position 16 (line 1 column 17)");
    try expectRejection(&plain, "", "SyntaxError: Unexpected end of JSON input");
    try expectRejection(&plain, "{\"a\":3,\"b\":[1,2]} x", "SyntaxError: Unexpected non-whitespace character after JSON at position 18 (line 1 column 19)");
    try expectRejection(&plain, "null", "TypeError: Cannot convert undefined or null to object");
    // An unknown name after an input above (p - 1) / 2 reads a negative size.
    try expectRejection(&plain, "{\"b\":[\"-1\",\"2\"],\"zz\":[],\"a\":3}", "Error: Signal zz not found");
    try expectValues(&plain, "{\"b\":[\"10944121435919637611123202872628637544274182200208017171849102093287904247808\",\"2\"],\"zz\":[],\"a\":3}", &.{ 3, (p - 1) / 2, 2 });
    try expectRejection(&plain, "{\"b\":[\"10944121435919637611123202872628637544274182200208017171849102093287904247809\",\"2\"],\"zz\":[],\"a\":3}", "Error: Signal zz not found");
}

test "JSON.parse failures carry V8's message" {
    try expectRejection(&plain, "{\"a\":3,\"b\":[01,2]}", "SyntaxError: Unexpected number in JSON at position 13 (line 1 column 14)");
    try expectRejection(&plain, "{\"a\":\"\\u12\"}", "SyntaxError: Bad Unicode escape in JSON at position 10 (line 1 column 11)");
    try expectRejection(&plain, "[\"\\", "SyntaxError: Unexpected end of JSON input");
    try expectRejection(&plain, "{\"a\" 1}", "SyntaxError: Expected ':' after property name in JSON at position 5 (line 1 column 6)");
    try expectRejection(&plain, "{\"a\":\n1\r\n,x}", "SyntaxError: Expected double-quoted property name in JSON at position 10 (line 3 column 2)");
    try expectRejection(&plain, "-", "SyntaxError: No number after minus sign in JSON at position 1 (line 1 column 2)");
    try expectRejection(&plain, "[1.e]", "SyntaxError: Unterminated fractional number in JSON at position 3 (line 1 column 4)");
    try expectRejection(&plain, "[1e+]", "SyntaxError: Exponent part is missing a number in JSON at position 4 (line 1 column 5)");
    try expectRejection(&plain, "\"a\x01\"", "SyntaxError: Bad control character in string literal in JSON at position 2 (line 1 column 3)");
    try expectRejection(&plain, "\"a\\x\"", "SyntaxError: Bad escaped character in JSON at position 3 (line 1 column 4)");
    try expectRejection(&plain, "NaN", "SyntaxError: \"NaN\" is not valid JSON");
    try expectRejection(&plain, "trUe", "SyntaxError: Unexpected token 'U', \"trUe\" is not valid JSON");
    // Context: the whole source up to 20 code units, otherwise 10 either side of the token.
    try expectRejection(&plain, "{\"a\":3,\n\"b\":[1,2,]}", "SyntaxError: Unexpected token ']', \"{\"a\":3,\n\"b\":[1,2,]}\" is not valid JSON");
    try expectRejection(&plain, "[x                   ]", "SyntaxError: Unexpected token 'x', \"[x         \"... is not valid JSON");
    try expectRejection(&plain, "[          x         ]", "SyntaxError: Unexpected token 'x', ...\"          x         \"... is not valid JSON");
    try expectRejection(&plain, "[                   x", "SyntaxError: Unexpected token 'x', ...\"          x\" is not valid JSON");
    // The file is read as node decodes UTF-8: a byte order mark is a character, invalid bytes and
    // lone surrogates print as U+FFFD.
    try expectRejection(&plain, "\u{FEFF}{\"a\":3}", "SyntaxError: Unexpected token '\u{FEFF}', \"\u{FEFF}{\"a\":3}\" is not valid JSON");
    try expectRejection(&plain, "{\"a\":\"\xff\xfe1\",\"b\":[1,2]}", "SyntaxError: Cannot convert \u{FFFD}\u{FFFD}1 to a BigInt");
    try expectRejection(&plain, "{\"a\":3,\"b\":[1,2],\"c\xc3\":1}", "Error: Too many values for input signal c\u{FFFD}");
    try expectRejection(&plain, "{\"a\":3,\"b\":[1,2],\"\\ud800\":1}", "Error: Too many values for input signal \u{FFFD}");
    try expectValues(&plain, "{\"a\":3,\"b\":[1,2],\"\\ud83d\":[],\"\xf0\x9f\x98\x80\":[]}", &.{ 3, 1, 2 });
}

test "nesting deep enough to overflow V8's stack is a RangeError" {
    var buffer: [40000]u8 = undefined;
    for ([_]struct { usize, bool }{ .{ 7791, false }, .{ 7792, true } }) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"a\":1,\"b\":");
        for (0..case[0]) |_| try writer.writeByte('[');
        try writer.writeByte('1');
        for (0..case[0]) |_| try writer.writeByte(']');
        try writer.writeByte('}');
        try expectRejection(&plain, writer.buffered(), if (case[1]) "RangeError: Maximum call stack size exceeded" else "Error: Not enough values for input signal b");
    }
    for ([_]struct { usize, bool }{ .{ 2226, false }, .{ 2227, true } }) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"a\":1,\"b\":[1,2],\"x\":");
        for (0..case[0]) |_| try writer.writeAll("{\"y\":");
        try writer.writeByte('1');
        for (0..case[0]) |_| try writer.writeByte('}');
        try writer.writeByte('}');
        var key: [40000]u8 = undefined;
        var key_writer: std.Io.Writer = .fixed(&key);
        try key_writer.writeAll("Error: Too many values for input signal x");
        for (0..case[0]) |_| try key_writer.writeAll(".y");
        try expectRejection(&plain, writer.buffered(), if (case[1]) "RangeError: Maximum call stack size exceeded" else key_writer.buffered());
    }
}

test "buses: qualified, whole and aliased names" {
    const ordered = [_]u256{ 1, 2, 3, 4, 5, 6, 7 };
    try expectValues(&bused, "{\"b\":[{\"x\":1,\"y\":[2,3]},{\"x\":4,\"y\":[5,6]}],\"k\":7}", &ordered);
    try expectValues(&bused, "{\"b\":[1,2,3,4,5,6],\"k\":7}", &ordered);
    try expectValues(&bused, "{\"b[0].x\":1,\"b[0].y\":[2,3],\"b[1].x\":4,\"b[1].y\":[5,6],\"k\":7}", &ordered);
    try expectValues(&bused, "{\"b[0]\":{\"x\":1,\"y\":[2,3]},\"b\":[{},{\"x\":4,\"y\":[5,6]}],\"k\":7}", &ordered);
    // `b` then `b[0].x` completes the counter of seven with `k` unset, so `k` stays zero.
    try expectValues(&bused, "{\"b\":[1,2,3,4,5,6],\"b[0].x\":9}", &.{ 9, 2, 3, 4, 5, 6, 0 });
    try expectRejection(&bused, "{\"b\":[1,2,3,4,5,6],\"b[0].x\":9,\"k\":7}", "Error: Error: Too many signals set.");
    try expectRejection(&bused, "{\"b[0].x\":1,\"b[0].y\":[2,3],\"b[1]\":[4,5,6],\"k\":7}", "Error: Too many values for input signal b[1]");
}

test "no inputs" {
    const none = [_]api.Signal{ signal(0, "one", .constant), signal(1, "main.o", .public_output) };
    try expectValues(&none, "{}", &.{});
    try expectValues(&none, "[]", &.{});
    try expectValues(&none, "{\"a\":[]}", &.{});
    try expectRejection(&none, "{\"a\":1}", "Error: Too many values for input signal a");
    try expectRejection(&none, "5", "Error: Too many values for input signal ");
}

test "rejections leak nothing under allocation failure" {
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var owned = lane.inputs(allocator, "{\"b\":[[\"1\"],[\"0x2\"]],\"a\":3}", &plain) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return err,
            };
            owned.deinit();
        }
    }.run, .{});
}
