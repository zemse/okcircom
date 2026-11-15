//! B41c: `lalrpop-tables CIRCOM_SOURCE OUT_ZIG` reads the parser LALRPOP 0.19.12 generated for the pinned
//! reference (`CIRCOM_SOURCE/target/release/build/parser-*/out/lang.rs`, from `parser/src/lang.lalrpop`) and
//! writes the tables of its `ParseAst` state machine as Zig: the terminal names `__expected_tokens` prints, the
//! action and EOF action tables, `__goto`, and each reduction's pop count, produced nonterminal and production,
//! with the semantic action kinds `src/front/lexer/lalrpop.zig` reproduces. The build runs it into its cache
//! (`-Dcircom_source`); the tables derive from circom's GPL-3.0 grammar, so they are never committed. It fails
//! unless some `lang.rs` there has the pinned SHA-256, and on any layout it does not recognise rather than guess.
//! Never builds the reference.
const std = @import("std");
const Dir = std.Io.Dir;

/// `lang.rs` as `cargo build --release --locked` generates it at circom v2.2.3
/// (ad44e915a12bb047b05745c2884aad9cc8326bc6), LALRPOP 0.19.12.
pub const lang_rs_sha256 = "0c5b2c0fd5274a010b59cd67c341f76ee7dea6b85633f70551901b616e2ce691";

const Reduce = struct { pop: u32 = 0, nonterminal: u32 = 0, accept: bool = false, production: []const u8 = "" };
const Goto = struct { nonterminal: u32, default: i32, cases: std.ArrayList([2]i32) = .empty };

/// The semantic action a reduction runs, by its production as the generated comment spells it.
fn kind(production: []const u8, pop: u32) []const u8 {
    const exact = [_]struct { []const u8, []const u8 }{
        .{ "Semicolon = error", "missing_semicolon" },
        .{ "ParseStatement2 = error, Semicolon", "statement_error" },
        .{ "ParseStatement2 = ParseExpression, Semicolon", "expression_statement" },
        .{ "ParsePragma = \"pragma\", \"circom\", Version, Semicolon", "pragma_version" },
        .{ "ParsePragma = \"pragma\", \"circom\", error, Semicolon", "pragma_version_error" },
        .{ "ParsePragma = \"pragma\", \"custom_templates\", Semicolon", "pragma_custom" },
        .{ "ParsePragma = \"pragma\", error, Semicolon", "pragma_error" },
        .{ "ParseInclude = \"include\", error, Semicolon", "include_error" },
        .{ "ParseSubstitution = \"++\", ParseVariable", "prefix_increment" },
        .{ "ParseSubstitution = \"--\", ParseVariable", "prefix_decrement" },
        .{ "ParsePragma+ = ParsePragma+, ParsePragma", "pragma_append" },
        .{ "Expression0 = \"(\", ParseExpression, \")\"", "parenthesized" },
    };
    for (exact) |entry| if (std.mem.eql(u8, production, entry[0])) return entry[1];
    if (std.mem.startsWith(u8, production, "ParseAst =")) return "ast";
    if (std.mem.startsWith(u8, production, "ParseVariable = IDENTIFIER")) return "variable";
    if (std.mem.startsWith(u8, production, "HEXNUMBER =")) return "hex_number";
    if (std.mem.startsWith(u8, production, "SMALL_DECNUMBER =")) return "small_number";
    if (std.mem.startsWith(u8, production, "Expression1 = IDENTIFIER, \"(\"") and std.mem.indexOf(u8, production, "\")\", \"(\"") != null) return "anonymous";
    return if (pop == 1) "copy" else "plain";
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.log.err(fmt, args);
    std.process.exit(1);
}

fn integers(arena: std.mem.Allocator, lines: []const []const u8, start: *usize) ![]i32 {
    var out: std.ArrayList(i32) = .empty;
    while (start.* < lines.len) : (start.* += 1) {
        const line = std.mem.trim(u8, lines[start.*], " ");
        if (std.mem.eql(u8, line, "];")) return out.items;
        if (std.mem.startsWith(u8, line, "//") or line.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, line, ", ");
        while (fields.next()) |field| try out.append(arena, try std.fmt.parseInt(i32, field, 10));
    }
    fail("unterminated table", .{});
}

fn find(lines: []const []const u8, from: usize, needle: []const u8) usize {
    var at = from;
    while (at < lines.len) : (at += 1) if (std.mem.eql(u8, std.mem.trim(u8, lines[at], " "), needle)) return at;
    fail("missing `{s}`", .{needle});
}

/// The `lang.rs` under `source`'s reference build with the pinned digest.
fn pinned(arena: std.mem.Allocator, io: std.Io, source: []const u8) ![]const u8 {
    const builds = try std.fs.path.join(arena, &.{ source, "target/release/build" });
    var dir = Dir.cwd().openDir(io, builds, .{ .iterate = true }) catch
        fail("circom's generated parser is missing: no {s}; build the pinned reference there (tools/README.md) or pass -Dcircom_source", .{builds});
    defer dir.close(io);
    var found: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "parser-")) continue;
        const path = try std.fs.path.join(arena, &.{ entry.name, "out/lang.rs" });
        const text = dir.readFileAlloc(io, path, arena, .limited(1 << 26)) catch continue;
        found += 1;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        if (std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), lang_rs_sha256)) return text;
    }
    if (found == 0) fail("circom's generated parser is missing: no parser-*/out/lang.rs under {s}; build the pinned reference there (tools/README.md) or pass -Dcircom_source", .{builds});
    fail("circom's generated parser under {s} differs: no parser-*/out/lang.rs has SHA-256 {s}", .{ builds, lang_rs_sha256 });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) fail("usage: {s} CIRCOM_SOURCE OUT_ZIG", .{if (args.len > 0) args[0] else "lalrpop-tables"});
    const cwd = Dir.cwd();
    const text = try pinned(arena, io, args[1]);
    var all: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| try all.append(arena, line);
    if (!std.mem.startsWith(u8, all.items[0], "// auto-generated: \"lalrpop 0.19.12\"")) fail("not a LALRPOP 0.19.12 parser", .{});
    const first = find(all.items, 0, "mod __parse__ParseAst {");
    const last = find(all.items, first, "pub use self::__parse__ParseAst::ParseAstParser;");
    const lines = all.items[first..last];

    var at = find(lines, 0, "const __ACTION: &[i16] = &[") + 1;
    const action = try integers(arena, lines, &at);
    at = find(lines, at, "const __EOF_ACTION: &[i16] = &[") + 1;
    const eof_action = try integers(arena, lines, &at);
    const states = eof_action.len;
    if (action.len % states != 0) fail("action table is not rectangular", .{});
    const width = action.len / states;
    var width_line: [64]u8 = undefined;
    _ = find(lines, 0, try std.fmt.bufPrint(&width_line, "__ACTION[(state as usize) * {d} + integer]", .{width}));

    // `__goto`: `nt => state,` or `nt => match state { a | b => s, _ => d, },`, then `_ => 0,`.
    var gotos: std.ArrayList(Goto) = .empty;
    at = find(lines, at, "fn __goto(state: i16, nt: usize) -> i16 {") + 2;
    while (true) : (at += 1) {
        const line = std.mem.trim(u8, lines[at], " ");
        if (std.mem.eql(u8, line, "_ => 0,")) break;
        const arrow = std.mem.indexOf(u8, line, " => ") orelse fail("goto line `{s}`", .{line});
        const nonterminal = try std.fmt.parseInt(u32, line[0..arrow], 10);
        const rest = line[arrow + 4 ..];
        if (std.mem.eql(u8, rest, "match state {")) {
            var entry: Goto = .{ .nonterminal = nonterminal, .default = -1 };
            while (true) {
                at += 1;
                const case = std.mem.trim(u8, lines[at], " ");
                if (std.mem.eql(u8, case, "},")) break;
                const split_at = std.mem.indexOf(u8, case, " => ") orelse fail("goto case `{s}`", .{case});
                const target = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, case[split_at + 4 ..], ","), 10);
                if (std.mem.eql(u8, case[0..split_at], "_")) {
                    entry.default = target;
                    continue;
                }
                var from = std.mem.tokenizeAny(u8, case[0..split_at], " |");
                while (from.next()) |state| {
                    // `a..=b` ranges as well as single states.
                    const range = std.mem.indexOf(u8, state, "..=");
                    const low = try std.fmt.parseInt(i32, if (range) |split_range| state[0..split_range] else state, 10);
                    const high = if (range) |split_range| try std.fmt.parseInt(i32, state[split_range + 3 ..], 10) else low;
                    var each = low;
                    while (each <= high) : (each += 1) try entry.cases.append(arena, .{ each, target });
                }
            }
            if (entry.default < 0) fail("goto {d} has no default", .{nonterminal});
            try gotos.append(arena, entry);
        } else {
            try gotos.append(arena, .{ .nonterminal = nonterminal, .default = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, rest, ","), 10) });
        }
    }

    // `__expected_tokens`' terminal names, in terminal order.
    var terminals: std.ArrayList([]const u8) = .empty;
    at = find(lines, at, "const __TERMINAL: &[&str] = &[") + 1;
    while (true) : (at += 1) {
        const line = std.mem.trim(u8, lines[at], " ");
        if (std.mem.eql(u8, line, "];")) break;
        if (!std.mem.startsWith(u8, line, "r###\"") or !std.mem.endsWith(u8, line, "\"###,")) fail("terminal `{s}`", .{line});
        try terminals.append(arena, line[5 .. line.len - 5]);
    }
    if (terminals.items.len + 1 != width) fail("{d} terminals for {d} columns", .{ terminals.items.len, width });

    // The lexer's `Token(n, _)` numbering: the four regex terminals first, then the literals.
    at = find(lines, at, "match *__token {") + 1;
    for (0..terminals.items.len) |index| {
        const lexer_index = if (index < terminals.items.len - 4) index + 4 else index - (terminals.items.len - 4);
        var expect: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&expect, "Token({d}, _) if true => Some({d}),", .{ lexer_index, index });
        if (!std.mem.eql(u8, std.mem.trim(u8, lines[at + index], " "), want)) fail("token mapping `{s}`", .{lines[at + index]});
    }

    // `__simulate_reduce`: each reduction's pop count and nonterminal, or the accepting one.
    var reduces: std.ArrayList(Reduce) = .empty;
    at = find(lines, at, "match __reduce_index {") + 1;
    while (true) : (at += 1) {
        const line = std.mem.trim(u8, lines[at], " ");
        if (std.mem.startsWith(u8, line, "_ => panic!")) break;
        const arrow = std.mem.indexOf(u8, line, " => ") orelse fail("simulate line `{s}`", .{line});
        const index = try std.fmt.parseInt(u32, line[0..arrow], 10);
        if (index != reduces.items.len) fail("reduction {d} out of order", .{index});
        if (std.mem.eql(u8, line[arrow + 4 ..], "__state_machine::SimulatedReduce::Accept,")) {
            try reduces.append(arena, .{ .accept = true });
            continue;
        }
        const pop_line = std.mem.trim(u8, lines[at + 2], " ");
        const nt_line = std.mem.trim(u8, lines[at + 3], " ");
        if (!std.mem.startsWith(u8, pop_line, "states_to_pop: ") or !std.mem.startsWith(u8, nt_line, "nonterminal_produced: ")) fail("simulate entry {d}", .{index});
        try reduces.append(arena, .{
            .pop = try std.fmt.parseInt(u32, std.mem.trimEnd(u8, pop_line["states_to_pop: ".len..], ","), 10),
            .nonterminal = try std.fmt.parseInt(u32, std.mem.trimEnd(u8, nt_line["nonterminal_produced: ".len..], ","), 10),
        });
        at += 5;
    }

    // Productions, from each `__reduceN`'s comment and the accepting reduction's inline one.
    for (lines, 0..) |line, index| {
        const trimmed = std.mem.trim(u8, line, " ");
        const comment = if (std.mem.startsWith(u8, trimmed, "pub(crate) fn __reduce") and std.mem.endsWith(u8, trimmed, "<")) blk: {
            const number = std.fmt.parseInt(usize, trimmed["pub(crate) fn __reduce".len .. trimmed.len - 1], 10) catch continue;
            var look = index + 1;
            while (!std.mem.startsWith(u8, std.mem.trim(u8, lines[look], " "), "// ")) look += 1;
            break :blk .{ number, std.mem.trim(u8, lines[look], " ") };
        } else if (std.mem.startsWith(u8, trimmed, "// __ParseAst = ParseAst => ActionFn(")) blk: {
            for (reduces.items, 0..) |entry, number| if (entry.accept) break :blk .{ number, trimmed };
            fail("no accepting reduction", .{});
        } else continue;
        const body = comment[1]["// ".len..];
        const end = std.mem.lastIndexOf(u8, body, " => ActionFn(") orelse fail("production `{s}`", .{body});
        const production = std.mem.trimEnd(u8, body[0..end], " ");
        if (comment[0] >= reduces.items.len or reduces.items[comment[0]].production.len != 0) fail("reduction {d} named twice", .{comment[0]});
        reduces.items[comment[0]].production = production;
    }
    for (reduces.items, 0..) |entry, index| if (entry.production.len == 0) fail("reduction {d} has no production", .{index});

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena,
        \\//! Generated at build time by tools/reference/lalrpop_tables.zig (B41c) from the `ParseAst` parser LALRPOP
        \\//! 0.19.12 generated for the pinned circom v2.2.3 (ad44e915a12bb047b05745c2884aad9cc8326bc6,
        \\//! `parser/src/lang.lalrpop`, GPL-3.0), `lang.rs` SHA-256 {s}. Never committed. Shifts are
        \\//! `state + 1`, reductions `-(index + 1)`, errors 0.
        \\
        \\pub const states = {d};
        \\/// Terminal columns; the last is LALRPOP's `error`.
        \\pub const width = {d};
        \\
        \\/// `__expected_tokens`' names, in terminal order.
        \\pub const terminals = [_][]const u8{{
        \\
    , .{ lang_rs_sha256, states, width });
    for (terminals.items) |name| {
        try out.appendSlice(arena, "    \"");
        for (name) |byte| switch (byte) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            else => try out.append(arena, byte),
        };
        try out.appendSlice(arena, "\",\n");
    }
    try out.appendSlice(arena, "};\n\n/// `__ACTION`, one row per state.\npub const action = [states][width]i16{\n");
    for (0..states) |state| {
        try out.appendSlice(arena, "    .{ ");
        for (action[state * width .. (state + 1) * width], 0..) |value, column| try out.print(arena, "{s}{d}", .{ if (column == 0) "" else ", ", value });
        try out.appendSlice(arena, " },\n");
    }
    try out.appendSlice(arena, "};\n\n/// `__EOF_ACTION`.\npub const eof_action = [states]i16{ ");
    for (eof_action, 0..) |value, index| try out.print(arena, "{s}{d}", .{ if (index == 0) "" else ", ", value });
    try out.appendSlice(arena,
        \\ };
        \\
        \\/// `__goto` for one nonterminal: `default` unless the state is listed.
        \\pub const Goto = struct { nonterminal: u16, default: i16, cases: []const [2]i16 = &.{} };
        \\pub const gotos = [_]Goto{
        \\
    );
    for (gotos.items) |entry| {
        try out.print(arena, "    .{{ .nonterminal = {d}, .default = {d}", .{ entry.nonterminal, entry.default });
        if (entry.cases.items.len > 0) {
            try out.appendSlice(arena, ", .cases = &.{ ");
            for (entry.cases.items, 0..) |case, index| try out.print(arena, "{s}.{{ {d}, {d} }}", .{ if (index == 0) "" else ", ", case[0], case[1] });
            try out.appendSlice(arena, " }");
        }
        try out.appendSlice(arena, " },\n");
    }
    try out.appendSlice(arena,
        \\};
        \\
        \\/// The semantic action of a reduction that `lalrpop.zig` reproduces; `copy` keeps a one-symbol right side's
        \\/// facts, `plain` keeps none.
        \\pub const Kind = enum { plain, copy, accept, missing_semicolon, statement_error, expression_statement, pragma_version, pragma_version_error, pragma_custom, pragma_error, include_error, prefix_increment, prefix_decrement, pragma_append, parenthesized, ast, variable, hex_number, small_number, anonymous };
        \\pub const Reduce = struct { pop: u8, nonterminal: u16, kind: Kind };
        \\
        \\/// `__simulate_reduce` and `__reduce`, by reduction index.
        \\pub const reduces = [_]Reduce{
        \\
    );
    for (reduces.items) |entry| {
        try out.print(arena, "    .{{ .pop = {d}, .nonterminal = {d}, .kind = .{s} }}, // ", .{ entry.pop, entry.nonterminal, if (entry.accept) "accept" else kind(entry.production, entry.pop) });
        try out.appendSlice(arena, entry.production);
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, "};\n");
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out.items });
}
