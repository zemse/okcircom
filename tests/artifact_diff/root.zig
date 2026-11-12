const std = @import("std");
const api = @import("api");
const lane = @import("lane");

const testing = std.testing;
const minus_one: u256 = api.field_modulus - 1;

const Term = struct { u32, u256 };
const Row = struct { a: []const Term, b: []const Term, c: []const Term };
const Fixture = struct {
    wires: u32 = 4,
    public_outputs: u32 = 1,
    public_inputs: u32 = 1,
    private_inputs: u32 = 1,
    labels: u64 = 6,
    rows: []const Row = &base_rows,
    wire_to_label: []const u64 = &.{ 0, 1, 2, 5 },
    header_first: bool = false,
};

const base_rows = [_]Row{
    .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 3, 1 }}, .c = &.{.{ 1, 1 }} },
    .{ .a = &.{ .{ 0, 5 }, .{ 2, minus_one } }, .b = &.{.{ 0, 1 }}, .c = &.{} },
    .{ .a = &.{.{ 3, 7 }}, .b = &.{.{ 1, 2 }}, .c = &.{ .{ 0, 3 }, .{ 2, 1 } } },
};

const symbols_text =
    "0,0,0,one\n" ++
    "1,1,0,main.out\n" ++
    "2,2,0,main.in\n" ++
    "3,-1,1,main.sub.tmp\n" ++
    "4,-1,1,main.sub.x\n" ++
    "5,3,0,main.priv\n";

fn int(list: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try list.appendSlice(testing.allocator, &bytes);
}

fn section(list: *std.ArrayList(u8), kind: u32, content: []const u8) !void {
    try int(list, u32, kind);
    try int(list, u64, content.len);
    try list.appendSlice(testing.allocator, content);
}

/// Synthetic encoder written for these tests from the iden3 format; it does not share code with any candidate writer.
fn build(fixture: Fixture) ![]u8 {
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(testing.allocator);
    try int(&header, u32, 32);
    try int(&header, u256, api.field_modulus);
    for ([_]u32{ fixture.wires, fixture.public_outputs, fixture.public_inputs, fixture.private_inputs }) |value| try int(&header, u32, value);
    try int(&header, u64, fixture.labels);
    try int(&header, u32, @intCast(fixture.rows.len));
    var constraints: std.ArrayList(u8) = .empty;
    defer constraints.deinit(testing.allocator);
    for (fixture.rows) |row| {
        for ([_][]const Term{ row.a, row.b, row.c }) |terms| {
            try int(&constraints, u32, @intCast(terms.len));
            for (terms) |term| {
                try int(&constraints, u32, term[0]);
                try int(&constraints, u256, term[1]);
            }
        }
    }
    var labels: std.ArrayList(u8) = .empty;
    defer labels.deinit(testing.allocator);
    for (fixture.wire_to_label) |label| try int(&labels, u64, label);
    var file: std.ArrayList(u8) = .empty;
    errdefer file.deinit(testing.allocator);
    try file.appendSlice(testing.allocator, "r1cs");
    try int(&file, u32, 1);
    try int(&file, u32, 3);
    if (fixture.header_first) try section(&file, 1, header.items);
    try section(&file, 2, constraints.items);
    if (!fixture.header_first) try section(&file, 1, header.items);
    try section(&file, 3, labels.items);
    return file.toOwnedSlice(testing.allocator);
}

const Explained = struct {
    difference: api.Difference,
    location: lane.Location,
    text: [512]u8 = undefined,
    length: usize = 0,

    fn message(self: *const Explained) []const u8 {
        return self.text[0..self.length];
    }
};

fn differ(kind: api.ArtifactKind, expected: []const u8, actual: []const u8) !Explained {
    const difference = (try lane.compare(testing.allocator, kind, expected, actual)) orelse return error.TestUnexpectedResult;
    var result: Explained = .{ .difference = difference, .location = (try lane.locate(kind, expected, actual)).? };
    try testing.expectEqualDeep(difference, result.location.difference);
    var writer: std.Io.Writer = .fixed(&result.text);
    try lane.explain(&writer, result.location, expected, actual);
    result.length = writer.end;
    return result;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in \"{s}\"\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn patch(bytes: []u8, offset: usize, comptime T: type, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}

test "lane support is enabled" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
}

test "valid fixture decodes in Circom physical section order" {
    const bytes = try build(.{});
    defer testing.allocator.free(bytes);
    var decoded = try lane.decode(testing.allocator, bytes);
    defer decoded.deinit();
    const value = decoded.value;
    try testing.expectEqual(@as(usize, 3), value.sections.len);
    try testing.expectEqualSlices(u32, &.{ 2, 1, 3 }, &.{ value.sections[0].kind, value.sections[1].kind, value.sections[2].kind });
    try testing.expectEqual(@as(u64, 24), value.sections[0].offset);
    try testing.expectEqual(value.sections[0].offset + value.sections[0].length + 12, value.sections[1].offset);
    try testing.expectEqual(@as(u64, 64), value.sections[1].length);
    try testing.expectEqual(@as(u64, bytes.len), value.sections[2].offset + value.sections[2].length);
    try testing.expectEqual(api.DecodedHeader{ .field_bytes = 32, .modulus = value.header.modulus, .wires = 4, .public_outputs = 1, .public_inputs = 1, .private_inputs = 1, .labels = 6, .constraints = 3 }, value.header);
    try testing.expectEqual(api.field_modulus, std.mem.readInt(u256, &value.header.modulus, .little));
    try testing.expectEqualSlices(u64, &.{ 0, 1, 2, 5 }, value.wire_to_label);
    try testing.expectEqual(@as(usize, 3), value.rows.len);
    try testing.expectEqual(@as(usize, 2), value.rows[1].a.len);
    try testing.expectEqual(@as(u32, 2), value.rows[1].a[1].wire);
    try testing.expectEqual(minus_one, std.mem.readInt(u256, &value.rows[1].a[1].coefficient, .little));
    try testing.expectEqual(@as(usize, 0), value.rows[1].c.len);
    try testing.expectEqual(@as(u32, 3), value.rows[2].a[0].wire);
    try testing.expectEqual(@as(?lane.OrderViolation, null), lane.orderViolation(value));

    const header_first = try build(.{ .header_first = true });
    defer testing.allocator.free(header_first);
    var conventional = try lane.decode(testing.allocator, header_first);
    defer conventional.deinit();
    try testing.expectEqual(@as(u32, 1), conventional.value.sections[0].kind);
    try testing.expectEqualDeep(value.rows, conventional.value.rows);
    const result = try differ(.r1cs, bytes, header_first);
    try testing.expectEqual(@as(u64, 12), result.difference.byte_offset);
    try testing.expectEqual(@as(?u32, 0), result.difference.section);
    try testing.expectEqual(lane.Field.section_kind, result.location.field);
    try expectContains(result.message(), "section_kind: expected 2, actual 1");
}

test "self diff passes for identical artifacts" {
    const bytes = try build(.{});
    defer testing.allocator.free(bytes);
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    try testing.expectEqual(@as(?api.Difference, null), try lane.compare(testing.allocator, .r1cs, bytes, copy));
    try testing.expectEqual(@as(?api.Difference, null), try lane.compare(testing.allocator, .sym, symbols_text, symbols_text));
    try testing.expectEqual(@as(?api.Difference, null), try lane.compare(testing.allocator, .r1cs, "", ""));
    try testing.expectError(error.UnsupportedFeature, lane.compare(testing.allocator, .wtns, bytes, bytes));
}

test "changed coefficient is localized to its row term" {
    const expected = try build(.{});
    defer testing.allocator.free(expected);
    const rows = [_]Row{ base_rows[0], .{ .a = &.{ .{ 0, 5 }, .{ 2, 1 } }, .b = &.{.{ 0, 1 }}, .c = &.{} }, base_rows[2] };
    const actual = try build(.{ .rows = &rows });
    defer testing.allocator.free(actual);
    const result = try differ(.r1cs, expected, actual);
    try testing.expectEqual(api.Difference{ .byte_offset = result.difference.byte_offset, .section = 0, .row = 1, .term = 1 }, result.difference);
    try testing.expectEqual(lane.Field.coefficient, result.location.field);
    try testing.expectEqual(@as(?lane.Factor, .a), result.location.factor);
    try expectContains(result.message(), "section 0 (kind 2), row 1, factor a, term 1 (row term 1), coefficient: expected 21888242871839275222246405745257275088548364400416034343698204186575808495616, actual 1");
}

test "swapped A and B orientation fails" {
    const expected = try build(.{});
    defer testing.allocator.free(expected);
    const rows = [_]Row{ .{ .a = base_rows[0].b, .b = base_rows[0].a, .c = base_rows[0].c }, base_rows[1], base_rows[2] };
    const actual = try build(.{ .rows = &rows });
    defer testing.allocator.free(actual);
    var left = try lane.decode(testing.allocator, expected);
    defer left.deinit();
    var right = try lane.decode(testing.allocator, actual);
    defer right.deinit();
    const result = try differ(.r1cs, expected, actual);
    try testing.expectEqual(@as(?u64, 0), result.difference.row);
    try testing.expectEqual(@as(?u64, 0), result.difference.term);
    try testing.expectEqual(lane.Field.wire, result.location.field);
    try expectContains(result.message(), "row 0, factor a, term 0 (row term 0), wire: expected 2, actual 3");
}

test "reordered rows fail at the first moved row" {
    const expected = try build(.{});
    defer testing.allocator.free(expected);
    const rows = [_]Row{ base_rows[0], base_rows[2], base_rows[1] };
    const actual = try build(.{ .rows = &rows });
    defer testing.allocator.free(actual);
    const result = try differ(.r1cs, expected, actual);
    try testing.expectEqual(@as(?u64, 1), result.difference.row);
    try testing.expectEqual(lane.Field.term_count, result.location.field);
    try expectContains(result.message(), "row 1, factor a, term_count: expected 2, actual 1");
}

test "changed label mapping and header counts are localized" {
    const expected = try build(.{});
    defer testing.allocator.free(expected);
    const relabeled = try build(.{ .wire_to_label = &.{ 0, 1, 2, 4 } });
    defer testing.allocator.free(relabeled);
    const result = try differ(.r1cs, expected, relabeled);
    try testing.expectEqual(@as(?u32, 2), result.difference.section);
    try testing.expectEqual(@as(?u64, 3), result.difference.label);
    try testing.expectEqual(@as(u64, expected.len - 8), result.difference.byte_offset);
    try expectContains(result.message(), "section 2 (kind 3), wire 3 label, label: expected 5, actual 4");

    const recounted = try build(.{ .private_inputs = 0 });
    defer testing.allocator.free(recounted);
    const header = try differ(.r1cs, expected, recounted);
    try testing.expectEqual(@as(?u32, 1), header.difference.section);
    try testing.expectEqual(lane.Field.private_inputs, header.location.field);
    try expectContains(header.message(), "private_inputs: expected 1, actual 0");
}

test "numeric and little-endian byte-key term orders are distinguished, never normalized" {
    var map: [300]u64 = undefined;
    for (&map, 0..) |*label, index| label.* = index;
    const byte_key = [_]Row{.{ .a = &.{ .{ 0, 1 }, .{ 256, 2 }, .{ 1, 3 } }, .b = &.{.{ 0, 1 }}, .c = &.{} }};
    const numeric = [_]Row{.{ .a = &.{ .{ 0, 1 }, .{ 1, 3 }, .{ 256, 2 } }, .b = &.{.{ 0, 1 }}, .c = &.{} }};
    const expected = try build(.{ .wires = 300, .labels = 300, .rows = &byte_key, .wire_to_label = &map });
    defer testing.allocator.free(expected);
    const actual = try build(.{ .wires = 300, .labels = 300, .rows = &numeric, .wire_to_label = &map });
    defer testing.allocator.free(actual);
    var left = try lane.decode(testing.allocator, expected);
    defer left.deinit();
    var right = try lane.decode(testing.allocator, actual);
    defer right.deinit();
    try testing.expectEqual(@as(?lane.OrderViolation, null), lane.orderViolation(left.value));
    try testing.expectEqual(lane.OrderViolation{ .row = 0, .factor = .a, .term = 2 }, lane.orderViolation(right.value).?);
    const result = try differ(.r1cs, expected, actual);
    try testing.expectEqual(@as(?u64, 1), result.difference.term);
    try expectContains(result.message(), "wire: expected 256, actual 1");
    const duplicate = [_]api.DecodedTerm{ .{ .wire = 4, .coefficient = @splat(0) }, .{ .wire = 4, .coefficient = @splat(0) } };
    try testing.expectEqual(@as(?usize, 1), lane.termOrderViolation(&duplicate));
}

test "every truncation is rejected and still differs" {
    const bytes = try build(.{});
    defer testing.allocator.free(bytes);
    for (0..bytes.len) |length| {
        try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, bytes[0..length]));
        const difference = (try lane.compare(testing.allocator, .r1cs, bytes, bytes[0..length])).?;
        try testing.expectEqual(@as(u64, length), difference.byte_offset);
    }
    const cut = try differ(.r1cs, bytes, bytes[0..30]);
    try testing.expectEqual(api.Difference{ .byte_offset = 30, .section = 0, .row = 0, .term = 0 }, cut.difference);
    try expectContains(cut.message(), "wire: expected 2, actual truncated after 2 bytes");
    try testing.expectError(error.InvalidSource, lane.symbols(testing.allocator, symbols_text[0 .. symbols_text.len - 1]));
    const difference = (try lane.compare(testing.allocator, .sym, symbols_text, symbols_text[0 .. symbols_text.len - 3])).?;
    try testing.expectEqual(@as(?u64, 5), difference.symbol);
}

test "invalid lengths, indexes and sections are rejected" {
    const valid = try build(.{});
    defer testing.allocator.free(valid);
    const bytes = try testing.allocator.dupe(u8, valid);
    defer testing.allocator.free(bytes);
    var decoded = try lane.decode(testing.allocator, valid);
    defer decoded.deinit();
    const constraints = decoded.value.sections[0];
    const header = decoded.value.sections[1];
    const labels = decoded.value.sections[2];
    const Case = struct { offset: u64, width: u8, value: u256, failure: anyerror };
    const cases = [_]Case{
        .{ .offset = 0, .width = 1, .value = 'R', .failure = error.InvalidSource },
        .{ .offset = 4, .width = 4, .value = 2, .failure = error.UnsupportedFeature },
        .{ .offset = 8, .width = 4, .value = 4, .failure = error.InvalidSource },
        .{ .offset = 8, .width = 4, .value = 2, .failure = error.InvalidSource },
        .{ .offset = 8, .width = 4, .value = std.math.maxInt(u32), .failure = error.InvalidSource },
        .{ .offset = 12, .width = 4, .value = 9, .failure = error.InvalidSource },
        .{ .offset = 12, .width = 4, .value = 4, .failure = error.UnsupportedFeature },
        .{ .offset = 12, .width = 4, .value = 1, .failure = error.InvalidSource },
        .{ .offset = labels.offset - 12, .width = 4, .value = 2, .failure = error.InvalidSource },
        .{ .offset = 16, .width = 8, .value = constraints.length + 1, .failure = error.InvalidSource },
        .{ .offset = 16, .width = 8, .value = constraints.length - 1, .failure = error.InvalidSource },
        .{ .offset = 16, .width = 8, .value = std.math.maxInt(u64), .failure = error.InvalidSource },
        .{ .offset = header.offset - 8, .width = 8, .value = 65, .failure = error.InvalidSource },
        .{ .offset = labels.offset - 8, .width = 8, .value = 24, .failure = error.InvalidSource },
        .{ .offset = header.offset, .width = 4, .value = 48, .failure = error.UnsupportedFeature },
        .{ .offset = header.offset + 4, .width = 32, .value = api.field_modulus - 2, .failure = error.UnsupportedFeature },
        .{ .offset = header.offset + 36, .width = 4, .value = 2, .failure = error.InvalidSource },
        .{ .offset = header.offset + 36, .width = 4, .value = 7, .failure = error.InvalidSource },
        .{ .offset = header.offset + 40, .width = 4, .value = 3, .failure = error.InvalidSource },
        .{ .offset = header.offset + 52, .width = 8, .value = 3, .failure = error.InvalidSource },
        .{ .offset = header.offset + 60, .width = 4, .value = 4, .failure = error.InvalidSource },
        .{ .offset = header.offset + 60, .width = 4, .value = 2, .failure = error.InvalidSource },
        .{ .offset = header.offset + 60, .width = 4, .value = std.math.maxInt(u32), .failure = error.InvalidSource },
        .{ .offset = constraints.offset, .width = 4, .value = std.math.maxInt(u32), .failure = error.InvalidSource },
        .{ .offset = constraints.offset + 4, .width = 4, .value = 4, .failure = error.InvalidSource },
        .{ .offset = constraints.offset + 8, .width = 32, .value = api.field_modulus, .failure = error.NonCanonical },
        .{ .offset = constraints.offset + 8, .width = 32, .value = std.math.maxInt(u256), .failure = error.NonCanonical },
        .{ .offset = labels.offset + 24, .width = 8, .value = 6, .failure = error.InvalidSource },
    };
    for (cases) |case| {
        @memcpy(bytes, valid);
        const at: usize = @intCast(case.offset);
        switch (case.width) {
            1 => bytes[at] = @intCast(case.value),
            4 => patch(bytes, at, u32, @intCast(case.value)),
            8 => patch(bytes, at, u64, @intCast(case.value)),
            32 => patch(bytes, at, u256, case.value),
            else => unreachable,
        }
        if (lane.decode(testing.allocator, bytes)) |owned| {
            var decoded_case = owned;
            decoded_case.deinit();
            std.debug.print("decoded corrupted case at offset {d}\n", .{case.offset});
            return error.TestUnexpectedResult;
        } else |failure| {
            if (failure != case.failure) std.debug.print("case at offset {d}: {t}\n", .{ case.offset, failure });
            try testing.expectEqual(case.failure, failure);
            try testing.expect((try lane.compare(testing.allocator, .r1cs, valid, bytes)) != null);
        }
    }
}

test "duplicate wires, duplicate sections, missing sections and trailing bytes are rejected" {
    const rows = [_]Row{.{ .a = &.{ .{ 1, 1 }, .{ 1, 2 } }, .b = &.{}, .c = &.{} }};
    const duplicate_wire = try build(.{ .rows = &rows });
    defer testing.allocator.free(duplicate_wire);
    try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, duplicate_wire));
    const repeated = [_]Row{.{ .a = &.{.{ 1, 1 }}, .b = &.{.{ 1, 2 }}, .c = &.{.{ 1, 3 }} }};
    const reused = try build(.{ .rows = &repeated });
    defer testing.allocator.free(reused);
    var accepted = try lane.decode(testing.allocator, reused);
    accepted.deinit();

    const valid = try build(.{});
    defer testing.allocator.free(valid);
    var sections: std.ArrayList(u8) = .empty;
    defer sections.deinit(testing.allocator);
    try sections.appendSlice(testing.allocator, valid);
    try section(&sections, 3, valid[valid.len - 32 ..]);
    patch(sections.items, 8, u32, 4);
    try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, sections.items));
    sections.items.len = valid.len;
    try section(&sections, 7, "");
    try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, sections.items));
    patch(sections.items, 8, u32, 3);
    try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, sections.items));
    const located = try differ(.r1cs, valid, sections.items);
    try testing.expectEqual(lane.Field.trailing, located.location.field);
    try testing.expectEqual(@as(?u32, null), located.difference.section);
    patch(sections.items, 8, u32, 2);
    try testing.expectError(error.InvalidSource, lane.decode(testing.allocator, sections.items[0..valid.len]));
}

test "corrupt unequal files keep a byte mismatch" {
    const valid = try build(.{});
    defer testing.allocator.free(valid);
    const result = try differ(.r1cs, valid, "r1cX");
    try testing.expectEqual(@as(u64, 3), result.difference.byte_offset);
    try testing.expectEqual(lane.Field.magic, result.location.field);
    try expectContains(result.message(), "magic: expected 0x72316373, actual 0x72316358");
    const empty = (try lane.compare(testing.allocator, .r1cs, "", valid)).?;
    try testing.expectEqual(api.Difference{ .byte_offset = 0 }, empty);

    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const mutated = try testing.allocator.dupe(u8, valid);
    defer testing.allocator.free(mutated);
    for (0..2000) |_| {
        @memcpy(mutated, valid);
        const flips = random.intRangeAtMost(usize, 1, 3);
        for (0..flips) |_| mutated[random.uintLessThan(usize, mutated.len)] ^= @as(u8, 1) << random.int(u3);
        const length = if (random.boolean()) mutated.len else random.uintLessThan(usize, mutated.len);
        if (lane.decode(testing.allocator, mutated[0..length])) |owned| {
            var decoded = owned;
            decoded.deinit();
        } else |_| {}
        const difference = try lane.compare(testing.allocator, .r1cs, valid, mutated[0..length]);
        try testing.expectEqual(std.mem.eql(u8, valid, mutated[0..length]), difference == null);
        if (difference != null) {
            var text: [512]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&text);
            try lane.explain(&writer, (try lane.locate(.r1cs, valid, mutated[0..length])).?, valid, mutated[0..length]);
        }
    }
}

test "symbol files decode and changed mappings are localized" {
    var decoded = try lane.symbols(testing.allocator, symbols_text);
    defer decoded.deinit();
    const records = decoded.value;
    try testing.expectEqual(@as(usize, 6), records.len);
    try testing.expectEqual(@as(u64, 3), records[3].label);
    try testing.expectEqual(@as(?api.WireId, null), records[3].wire);
    try testing.expectEqual(@as(usize, 1), records[3].instance.index());
    try testing.expectEqualStrings("main.sub.tmp", records[3].name);
    try testing.expectEqual(@as(usize, 3), records[5].wire.?.index());
    try testing.expect(records[5].name.ptr != symbols_text[symbols_text.len - 10 ..].ptr);

    var empty = try lane.symbols(testing.allocator, "");
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.value.len);
    var commas = try lane.symbols(testing.allocator, "7,-1,4294967295,main.t[0],x\n");
    defer commas.deinit();
    try testing.expectEqualStrings("main.t[0],x", commas.value[0].name);

    const changed = "0,0,0,one\n1,1,0,main.out\n2,2,0,main.in\n3,4,1,main.sub.tmp\n4,-1,1,main.sub.x\n5,3,0,main.priv\n";
    const result = try differ(.sym, symbols_text, changed);
    try testing.expectEqual(@as(?u64, 3), result.difference.symbol);
    try testing.expectEqual(lane.Field.symbol_wire, result.location.field);
    try expectContains(result.message(), "symbol 3, symbol_wire: expected \"-1\", actual \"4\"");
    const renamed = "0,0,0,one\n1,1,0,main.out\n2,2,0,main.inp\n";
    const name = try differ(.sym, symbols_text, renamed);
    try testing.expectEqual(@as(?u64, 2), name.difference.symbol);
    try expectContains(name.message(), "symbol_name: expected \"main.in\", actual \"main.inp\"");
}

test "malformed symbol records are rejected" {
    const invalid = [_][]const u8{ "1,2,3,name", "1,2,3,\n", "1,2,3\n", "1,2\n", "\n", "01,2,3,a\n", "1,-2,3,a\n", "1,-0,3,a\n", "1,+2,3,a\n", "1,2, 3,a\n", "x,2,3,a\n", "1,,3,a\n" };
    for (invalid) |text| try testing.expectError(error.InvalidSource, lane.symbols(testing.allocator, text));
    try testing.expectError(error.CapacityExceeded, lane.symbols(testing.allocator, "1,4294967296,3,a\n"));
    try testing.expectError(error.CapacityExceeded, lane.symbols(testing.allocator, "18446744073709551616,1,3,a\n"));
    try testing.expectError(error.CapacityExceeded, lane.symbols(testing.allocator, "1,1,4294967296,a\n"));
}

fn decodeAll(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var decoded = try lane.decode(allocator, bytes);
    decoded.deinit();
    var records = try lane.symbols(allocator, symbols_text);
    records.deinit();
}

test "decoders propagate allocation failures without leaks" {
    const bytes = try build(.{});
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, decodeAll, .{bytes});
}
