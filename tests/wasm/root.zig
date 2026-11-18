//! B39 unit tests: the `wast` 39 encoding of the text subset Circom's wasm generator writes.
const std = @import("std");
const lane = @import("lane");

const testing = std.testing;

fn expectAssembles(text: []const u8, expected: []const u8) !void {
    const bytes = try lane.assemble(testing.allocator, text);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

test "a function with a named type, parameter and export, then the name section" {
    try expectAssembles(
        \\(module(type $t (func  (param i32) (result i32)))
        \\(export "f" (func $f))
        \\(func $f (type $t)
        \\ (param $x i32)
        \\(result i32)
        \\;; a comment
        \\local.get $x
        \\)
        \\)
    ,
        "\x00asm\x01\x00\x00\x00" ++
            "\x01\x06\x01\x60\x01\x7f\x01\x7f" ++
            "\x03\x02\x01\x00" ++
            "\x07\x05\x01\x01f\x00\x00" ++
            "\x0a\x06\x01\x04\x00\x20\x00\x0b" ++
            "\x00\x19\x04name" ++ "\x01\x04\x01\x00\x01f" ++ "\x02\x06\x01\x00\x01\x00\x01x" ++ "\x04\x04\x01\x00\x01t",
    );
}

test "locals group by type, memory arguments take the natural alignment, constants are signed LEB128" {
    try expectAssembles(
        \\(module(type $v (func ))
        \\(memory 2)
        \\(func (type $v)
        \\ (local i32) (local i32) (local i64)
        \\i32.const -1
        \\i64.const 0xFFFFFFFF
        \\i64.store offset=8
        \\i32.const 4294967295
        \\i32.load8_u
        \\drop
        \\)
        \\(data (i32.const 16) "\01a\00" "b")
        \\)
    ,
        "\x00asm\x01\x00\x00\x00" ++
            "\x01\x04\x01\x60\x00\x00" ++
            "\x03\x02\x01\x00" ++
            "\x05\x03\x01\x00\x02" ++
            "\x0a\x19\x01\x17\x02\x02\x7f\x01\x7e" ++
            "\x41\x7f" ++ "\x42\xff\xff\xff\xff\x0f" ++ "\x37\x03\x08" ++ "\x41\x7f" ++ "\x2d\x00\x00" ++ "\x1a" ++ "\x0b" ++
            "\x0b\x0a\x01\x00\x41\x10\x0b\x04\x01a\x00b" ++
            "\x00\x0b\x04name" ++ "\x04\x04\x01\x00\x01v",
    );
}

test "text outside the subset fails rather than encoding differently" {
    try testing.expectError(error.Unsupported, lane.assemble(testing.allocator, "(module (func $f (type $missing)))"));
    try testing.expectError(error.Unsupported, lane.assemble(testing.allocator, "(module (global i32))"));
    try testing.expectError(error.Unsupported, lane.assemble(testing.allocator, "(module"));
}

test "a data string decodes \\u{hexnum} to the UTF-8 of its scalar value" {
    try expectAssembles(
        \\(module(memory 1)
        \\(data (i32.const 0) "\u{263a}\u{e9}\u{1_0000}\41")
        \\)
    ,
        "\x00asm\x01\x00\x00\x00" ++
            "\x05\x03\x01\x00\x01" ++
            "\x0b\x10\x01\x00\x41\x00\x0b\x0a\xe2\x98\xba\xc3\xa9\xf0\x90\x80\x80\x41",
    );
    try testing.expectError(error.Unsupported, lane.assemble(testing.allocator, "(module (memory 1) (data (i32.const 0) \"\\u{d800}\"))"));
    try testing.expectError(error.Unsupported, lane.assemble(testing.allocator, "(module (memory 1) (data (i32.const 0) \"\\u{}\"))"));
}
