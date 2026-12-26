const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const source = @import("source");

// Expectations transcribe the pinned parser/src/lang.lalrpop terminals (literal terminals beat equal-length
// regex matches, longest match wins) and parser_logic.rs `preprocess`. Reading-derived until B04/B22 confirm.
const Expected = struct { lane.Kind, []const u8 };

fn from(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(@intCast(7)), .path = "fixture.circom", .bytes = bytes };
}

fn expectTokens(bytes: []const u8, expected: []const Expected) !void {
    const src = from(bytes);
    var owned = try lane.tokenize(std.testing.allocator, src);
    defer owned.deinit();
    const tokens = owned.value;
    try std.testing.expectEqual(expected.len + 1, tokens.len);
    for (expected, tokens[0..expected.len]) |want, token| {
        try std.testing.expectEqual(want[0], token.kind);
        try std.testing.expectEqualStrings(want[1], try token.span.bytes(src));
    }
    const eof = tokens[tokens.len - 1];
    try std.testing.expectEqual(.eof, eof.kind);
    try std.testing.expectEqual(src.id, eof.span.source);
    try std.testing.expectEqual(@as(u32, @intCast(bytes.len)), eof.span.start);
    try std.testing.expectEqual(eof.span.start, eof.span.end);
}

fn expectInvalid(bytes: []const u8, at: u32) !void {
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(error.InvalidSource, lane.tokenizeReport(std.testing.allocator, from(bytes), &diagnostic));
    try std.testing.expectEqual(.invalid_source, diagnostic.kind);
    try std.testing.expectEqual(at, diagnostic.span.?.start);
}

test "lane is implemented and shares the source lane's spelling table" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
    try std.testing.expect(lane.Spelling == source.lexical.Spelling);
}

test "every grammar terminal lexes alone to its own spelling" {
    for (@typeInfo(lane.Spelling).@"enum".field_names) |name| {
        const value = std.meta.stringToEnum(lane.Spelling, name).?;
        const src = from(name);
        var owned = try lane.tokenize(std.testing.allocator, src);
        defer owned.deinit();
        try std.testing.expectEqual(@as(usize, 2), owned.value.len);
        try std.testing.expectEqual(lane.kindOf(value), owned.value[0].kind);
        try std.testing.expectEqual(value, (try lane.spelling(src, owned.value[0])).?);
    }
    try std.testing.expectEqual(@as(usize, 24), count: {
        var keywords: usize = 0;
        for (@typeInfo(lane.Spelling).@"enum".field_names) |name| keywords += @intFromBool(std.meta.stringToEnum(lane.Spelling, name).?.isKeyword());
        break :count keywords;
    });
}

test "operators use the longest match" {
    try expectTokens("a<==b c==>d e<--f g-->h i===j", &.{
        .{ .identifier, "a" }, .{ .operator, "<==" }, .{ .identifier, "b" },
        .{ .identifier, "c" }, .{ .operator, "==>" }, .{ .identifier, "d" },
        .{ .identifier, "e" }, .{ .operator, "<--" }, .{ .identifier, "f" },
        .{ .identifier, "g" }, .{ .operator, "-->" }, .{ .identifier, "h" },
        .{ .identifier, "i" }, .{ .operator, "===" }, .{ .identifier, "j" },
    });
    try expectTokens("<-x ===> !== -->= x--y **= ** \\= \\ <<= >>= << >> && || ~ ? :", &.{
        .{ .operator, "<" },  .{ .operator, "-" },   .{ .identifier, "x" }, .{ .operator, "===" }, .{ .operator, ">" },
        .{ .operator, "!=" }, .{ .operator, "=" },   .{ .operator, "-->" }, .{ .operator, "=" },   .{ .identifier, "x" },
        .{ .operator, "--" }, .{ .identifier, "y" }, .{ .operator, "**=" }, .{ .operator, "**" },  .{ .operator, "\\=" },
        .{ .operator, "\\" }, .{ .operator, "<<=" }, .{ .operator, ">>=" }, .{ .operator, "<<" },  .{ .operator, ">>" },
        .{ .operator, "&&" }, .{ .operator, "||" },  .{ .operator, "~" },   .{ .operator, "?" },   .{ .operator, ":" },
    });
}

test "keyword near misses are identifiers and keywords are reserved" {
    try expectTokens("iff If signals custom_template custom_templatesx extern extern_c1 _if $main mainn component2 a$b", &.{
        .{ .identifier, "iff" },             .{ .identifier, "If" },                .{ .identifier, "signals" },
        .{ .identifier, "custom_template" }, .{ .identifier, "custom_templatesx" }, .{ .identifier, "extern" },
        .{ .identifier, "extern_c1" },       .{ .identifier, "_if" },               .{ .identifier, "$main" },
        .{ .identifier, "mainn" },           .{ .identifier, "component2" },        .{ .identifier, "a$b" },
    });
    try expectTokens("main public circom custom extern_c custom_templates", &.{
        .{ .keyword, "main" },   .{ .keyword, "public" },   .{ .keyword, "circom" },
        .{ .keyword, "custom" }, .{ .keyword, "extern_c" }, .{ .keyword, "custom_templates" },
    });
    try expectTokens("_ __ _1 $_x", &.{
        .{ .punctuation, "_" }, .{ .punctuation, "_" }, .{ .punctuation, "_" }, .{ .punctuation, "_" }, .{ .number, "1" }, .{ .identifier, "$_x" },
    });
    try expectInvalid("a $", 2);
    try expectInvalid("$1", 0);
    try expectInvalid("x = 1 @ 2", 6);
    try expectInvalid("caf\u{e9}", 3);
    try expectInvalid("#include", 0);
}

test "number literals and malformed numbers" {
    try expectInvalid("0 007 0x 0", 6);
    try expectTokens("0x1fAB 0xFFg 0X1 123abc 1.5 0x0x1", &.{
        .{ .number, "0x1fAB" }, .{ .number, "0xFF" },    .{ .identifier, "g" }, .{ .number, "0" },      .{ .identifier, "X1" },
        .{ .number, "123" },    .{ .identifier, "abc" }, .{ .number, "1" },     .{ .punctuation, "." }, .{ .number, "5" },
        .{ .number, "0x0" },    .{ .identifier, "x1" },
    });
    try expectInvalid("1 0x", 2);
    try expectInvalid("0xg", 0);
    const src = from("0xff 42");
    var owned = try lane.tokenize(std.testing.allocator, src);
    defer owned.deinit();
    const hex = try lane.number(src, owned.value[0]);
    try std.testing.expectEqual(@as(u8, 16), hex.radix);
    try std.testing.expectEqualStrings("ff", hex.digits);
    const decimal = try lane.number(src, owned.value[1]);
    try std.testing.expectEqual(@as(u8, 10), decimal.radix);
    try std.testing.expectEqualStrings("42", decimal.digits);
    try std.testing.expectError(error.InvalidSource, lane.number(src, owned.value[2]));
}

test "string literals see comment blanking but no escapes" {
    try expectTokens("\"\" \"a b\" \"a\\\" \"x/*\"*/y\"", &.{
        .{ .string, "\"\"" }, .{ .string, "\"a b\"" }, .{ .string, "\"a\\\"" }, .{ .string, "\"x/*\"*/y\"" },
    });
    const src = from("include \"a/*\n*/b.circom\";");
    var owned = try lane.tokenize(std.testing.allocator, src);
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 4), owned.value.len);
    const value = try lane.string(std.testing.allocator, src, owned.value[1]);
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("a     b.circom", value);
    try std.testing.expectError(error.InvalidSource, lane.string(std.testing.allocator, src, owned.value[0]));
    try expectInvalid("x \"abc", 2);
    try expectInvalid("\"a\nb\"", 0);
    try expectInvalid("\"a//b\"", 0);
    try expectInvalid("\"a/*b\"", 0);
}

test "comments are blanked wherever the preprocessor sees them" {
    try expectTokens("a//b\nc/*d\ne*/f/**/g/*/ */h/***/i", &.{
        .{ .identifier, "a" }, .{ .identifier, "c" }, .{ .identifier, "f" }, .{ .identifier, "g" }, .{ .identifier, "h" }, .{ .identifier, "i" },
    });
    try expectTokens("1//2\n3 */ /", &.{ .{ .number, "1" }, .{ .number, "3" }, .{ .operator, "*" }, .{ .operator, "/" }, .{ .operator, "/" } });
    try expectTokens("a/*/* nested */b*/", &.{ .{ .identifier, "a" }, .{ .identifier, "b" }, .{ .operator, "*" }, .{ .operator, "/" } });
    try expectTokens("x // unterminated line comment", &.{.{ .identifier, "x" }});
    try expectTokens("", &.{});
    try expectInvalid("a /* open", 1);
    try expectInvalid("/*", 0);
}

test "unicode whitespace separates tokens and spans are byte offsets" {
    const bytes = "a\u{a0}b\u{3000}\u{2028}c\r\n\t\x0bd\x0ce\u{85}f";
    try expectTokens(bytes, &.{ .{ .identifier, "a" }, .{ .identifier, "b" }, .{ .identifier, "c" }, .{ .identifier, "d" }, .{ .identifier, "e" }, .{ .identifier, "f" } });
    const src = from(bytes);
    var owned = try lane.tokenize(std.testing.allocator, src);
    defer owned.deinit();
    try std.testing.expectEqual(@as(u32, 3), owned.value[1].span.start);
    try std.testing.expectEqual(@as(u32, 10), owned.value[2].span.start);
    try expectInvalid("\u{feff}a", 0);
    try expectInvalid("a\u{200b}b", 1);
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
    try std.testing.expectError(error.InvalidSource, lane.tokenizeReport(std.testing.allocator, from("a\xffb"), &diagnostic));
}

test "future-feature syntax tokenizes" {
    try expectTokens(
        \\pragma custom_templates;
        \\bus B() { signal {binary} x[2]; }
        \\template custom parallel T() { input B() b; log("v", b.x[0]); assert(1); }
        \\component main {public [a]} = T()(x, _);
        \\(a, b) = (c, _);
    , &.{
        .{ .keyword, "pragma" },   .{ .keyword, "custom_templates" }, .{ .punctuation, ";" },
        .{ .keyword, "bus" },      .{ .identifier, "B" },             .{ .punctuation, "(" },
        .{ .punctuation, ")" },    .{ .punctuation, "{" },            .{ .keyword, "signal" },
        .{ .punctuation, "{" },    .{ .identifier, "binary" },        .{ .punctuation, "}" },
        .{ .identifier, "x" },     .{ .punctuation, "[" },            .{ .number, "2" },
        .{ .punctuation, "]" },    .{ .punctuation, ";" },            .{ .punctuation, "}" },
        .{ .keyword, "template" }, .{ .keyword, "custom" },           .{ .keyword, "parallel" },
        .{ .identifier, "T" },     .{ .punctuation, "(" },            .{ .punctuation, ")" },
        .{ .punctuation, "{" },    .{ .keyword, "input" },            .{ .identifier, "B" },
        .{ .punctuation, "(" },    .{ .punctuation, ")" },            .{ .identifier, "b" },
        .{ .punctuation, ";" },    .{ .keyword, "log" },              .{ .punctuation, "(" },
        .{ .string, "\"v\"" },     .{ .punctuation, "," },            .{ .identifier, "b" },
        .{ .punctuation, "." },    .{ .identifier, "x" },             .{ .punctuation, "[" },
        .{ .number, "0" },         .{ .punctuation, "]" },            .{ .punctuation, ")" },
        .{ .punctuation, ";" },    .{ .keyword, "assert" },           .{ .punctuation, "(" },
        .{ .number, "1" },         .{ .punctuation, ")" },            .{ .punctuation, ";" },
        .{ .punctuation, "}" },    .{ .keyword, "component" },        .{ .keyword, "main" },
        .{ .punctuation, "{" },    .{ .keyword, "public" },           .{ .punctuation, "[" },
        .{ .identifier, "a" },     .{ .punctuation, "]" },            .{ .punctuation, "}" },
        .{ .operator, "=" },       .{ .identifier, "T" },             .{ .punctuation, "(" },
        .{ .punctuation, ")" },    .{ .punctuation, "(" },            .{ .identifier, "x" },
        .{ .punctuation, "," },    .{ .punctuation, "_" },            .{ .punctuation, ")" },
        .{ .punctuation, ";" },    .{ .punctuation, "(" },            .{ .identifier, "a" },
        .{ .punctuation, "," },    .{ .identifier, "b" },             .{ .punctuation, ")" },
        .{ .operator, "=" },       .{ .punctuation, "(" },            .{ .identifier, "c" },
        .{ .punctuation, "," },    .{ .punctuation, "_" },            .{ .punctuation, ")" },
        .{ .punctuation, ";" },
    });
}

test "repeated tokenization is identical" {
    const src = from("template T() { signal input a; a * a === 1; } // end");
    var first = try lane.tokenize(std.testing.allocator, src);
    defer first.deinit();
    for (0..3) |_| {
        var again = try lane.tokenize(std.testing.allocator, src);
        defer again.deinit();
        try std.testing.expectEqualSlices(api.Token, first.value, again.value);
    }
}

fn tokenizeForFailures(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var owned = try lane.tokenize(allocator, from(bytes));
    defer owned.deinit();
    try std.testing.expect(owned.value.len > 32);
}

test "allocation failures propagate without leaks" {
    const bytes = "template T(n) { signal input in[n]; signal output out; var s = 0; for (var i = 0; i < n; i++) { s += in[i]; } out <== s; }";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, tokenizeForFailures, .{bytes});
}

test "resolved sources tokenize with their own identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.circom", .data = "include \"a.circom\";\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.circom", .data = "template A() {}\n" });
    var entry_buffer: [64]u8 = undefined;
    const entry = try std.fmt.bufPrint(&entry_buffer, ".zig-cache/tmp/{s}/main.circom", .{&tmp.sub_path});
    var sources = try source.resolve(std.testing.allocator, std.testing.io, .{ .entry = entry, .include_dirs = &.{}, .max_bytes = 1 << 20, .max_files = 8 });
    defer sources.deinit();
    for (sources.value) |src| {
        var tokens = try lane.tokenize(std.testing.allocator, src);
        defer tokens.deinit();
        for (tokens.value) |token| try std.testing.expectEqual(src.id, token.span.source);
    }
    try std.testing.expectEqual(@as(usize, 2), sources.value.len);
}

// B41c: circom's parser reports, transcribed from the pinned binary's output for the same sources. Without the
// tables (COMPATIBILITY.md section 9) every source is left to okcircom's own parser.
fn expectReports(bytes: []const u8, expected: []const struct { []const u8, []const u8, u32, u32 }) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const reports = switch (try lane.lalrpop.check(arena_state.allocator(), from(bytes))) {
        .rejected => |found| found,
        .unknown => if (!lane.lalrpop.available) return else return error.TestUnexpectedResult,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(expected.len, reports.len);
    for (expected, reports) |want, found| {
        try std.testing.expectEqualStrings(want[0], found.code);
        try std.testing.expectEqualStrings(want[1], found.message);
        try std.testing.expectEqual(want[2], found.labels[0].span.start);
        try std.testing.expectEqual(want[3], found.labels[0].span.end);
    }
}

test "circom's parser accepts valid programs and reports recovered and fatal errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const valid = try lane.lalrpop.check(arena_state.allocator(), from("pragma circom 2.0.0;\ntemplate A() { signal input a; }\ncomponent main = A();\n"));
    try std.testing.expect(valid == if (lane.lalrpop.available) .accepted else .unknown);
    try expectReports("template A() { signal input a; a ==> ; }", &.{.{ "P1012", "illegal expression", 31, 38 }});
    try expectReports("template A() { signal input a; @ }", &.{.{ "P1012", "InvalidToken { location: 31 }", 31, 31 }});
    try expectReports("template A( { \"str\tx\" }", &.{.{ "P1012", "UnrecognizedToken { token: (12, Token(76, \"{\"), 13), expected: [\"\\\")\\\"\", \"r#\\\"[$_]*[a-zA-Z][a-zA-Z$_0-9]*\\\"#\"] }", 12, 13 }});
    try expectReports("pragma circom", &.{.{ "P1012", "UnrecognizedEOF { location: 13, expected: [\"r#\\\"[0-9]+\\\"#\"] }", 0, 0 }});
    try expectReports("template A() { var x = 0; ++x; x; }", &.{
        .{ "P1012", "illegal expression: circom language does not admit the ++x operator, use x++ instead", 26, 29 },
        .{ "P1012", "illegal expression", 31, 33 },
    });
    try expectReports("pragma circom 2.0.0;\npragma circom 2.1.0;\n", &.{.{ "P1013", "Multiple pragma directives", 21, 41 }});
    try expectReports("/* open", &.{.{ "P1005", "unterminated /* */", 2, 2 }});
}

test "circom's parser panics are left to okcircom's own report" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect(try lane.lalrpop.check(arena_state.allocator(), from("template A() { var x = 0x; }")) == .unknown);
    try std.testing.expect(try lane.lalrpop.check(arena_state.allocator(), from("pragma circom 99999999999999999999.0.0;")) == .unknown);
}
