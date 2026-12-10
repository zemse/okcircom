//! How long the differential runner keeps rerunning the reference where circom's output varies by run (hash map
//! order of reports, O2 row order). A plain check takes `runs` reference runs; while okcircom's output is a
//! plausible variant (the same reports or rows in another order) and the runs have not yet settled the question,
//! it goes on, up to four times as many: two equally likely orders show one side in all 8 runs about once in 128.
const std = @import("std");

/// The longest a plausible variant is rechecked, as a multiple of `runs`.
pub const plausible_factor = 4;

/// Whether to take reference run `index` (the first run, index 0, is already taken), given `runs` for a plain check,
/// whether okcircom's output is a plausible variant, and whether the runs so far settle it.
pub fn more(index: usize, runs: u32, plausible: bool, settled: bool) bool {
    if (index < runs) return true;
    return plausible and !settled and index < @as(usize, runs) * plausible_factor;
}

test "a plain check takes its runs and a plausible variant goes on until settled or four times as many" {
    var taken: usize = 0;
    var index: usize = 1;
    while (more(index, 8, false, false)) : (index += 1) taken += 1;
    try std.testing.expectEqual(@as(usize, 7), taken);
    taken = 0;
    index = 1;
    while (more(index, 8, true, false)) : (index += 1) taken += 1;
    try std.testing.expectEqual(@as(usize, 31), taken);
    try std.testing.expect(more(7, 8, true, true));
    try std.testing.expect(!more(8, 8, true, true));
    try std.testing.expect(more(8, 8, true, false));
    try std.testing.expect(!more(1, 1, false, false));
    try std.testing.expect(more(1, 1, true, false));
    try std.testing.expect(!more(4, 1, true, false));
}

/// How many distinct reference stderrs, equal but for the names on their `Missing input` lines, let okcircom's name
/// pass without a run printing it. Circom names the first entry of a `std::collections::HashMap` (or, with tags,
/// `HashSet`) of unassigned inputs, keyed by a `RandomState` drawn per process, so the name is not deterministic and
/// cannot be matched. The runs (8 * `plausible_factor` by default) go on until one prints okcircom's name; with k
/// unassigned inputs all 32 miss a real one `((k - 1) / k)^32` of the time, 1e-4 at k = 4, so with fewer variants
/// than this okcircom's name must be printed.
pub const missing_variants = 4;

const missing_markers = [_][]const u8{ "Missing input: ", "Missing input (with tags): " };

/// Whether `a` and `b` are the same text except for the input named on their `Missing input` lines (at least one).
pub fn sameBesidesMissing(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '\n');
    var right = std.mem.splitScalar(u8, b, '\n');
    var named = false;
    while (true) {
        const x = left.next();
        const y = right.next();
        if (x == null or y == null) return x == null and y == null and named;
        if (std.mem.eql(u8, x.?, y.?)) continue;
        if (!sameLineBesidesMissing(x.?, y.?)) return false;
        named = true;
    }
}

fn sameLineBesidesMissing(x: []const u8, y: []const u8) bool {
    for (missing_markers) |marker| {
        const i = std.mem.indexOf(u8, x, marker) orelse continue;
        const j = std.mem.indexOf(u8, y, marker) orelse continue;
        if (!std.mem.eql(u8, x[0..i], y[0..j])) return false;
        const p = i + marker.len;
        const q = j + marker.len;
        const m = p + identifier(x[p..]);
        const n = q + identifier(y[q..]);
        return m != p and n != q and std.mem.eql(u8, x[m..], y[n..]);
    }
    return false;
}

fn identifier(text: []const u8) usize {
    for (text, 0..) |c, i| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return i;
    return text.len;
}

test "sameBesidesMissing ignores only the name of the missing input" {
    const reset = "\x1b[0m";
    try std.testing.expect(sameBesidesMissing("e\n Missing input: x" ++ reset ++ "\nz\n", "e\n Missing input: y" ++ reset ++ "\nz\n"));
    try std.testing.expect(sameBesidesMissing("e\n Missing input (with tags): in" ++ reset ++ "\n", "e\n Missing input (with tags): b_2" ++ reset ++ "\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\nz\n", "e\n Missing input: x\nz\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\nz\n", "e\n Missing input: y\nw\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x" ++ reset ++ "\n", "e\n Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input (with tags): x\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "f\n Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("a Missing input: x\n", "b Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input: \n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input: y\nmore\n"));
    try std.testing.expect(!sameBesidesMissing("e\nz\n", "f\nz\n"));
}

/// How many distinct reference stderrs, equal but for circom's `Component X is created but not all its inputs are
/// initialized` report's component and span, let okcircom's component pass without a run printing it. Circom names
/// the first partly wired component of a scope in `HashMap` order (`environment_check_all_components_assigned`), so
/// with k of them each run names one at random: probes with 5, 3 and 4 gave 5, 3 and 4 variants in 32 runs each, no
/// name under 4 times. As for `missing_variants`, all 32 runs miss a real one `((k - 1) / k)^32` of the time, 1e-4 at
/// k = 4.
pub const unassigned_variants = 4;

const unassigned_opening = "Component ";
const unassigned_closing = " is created but not all its inputs are initialized";
/// codespan's note marker, after the report's gutter indent.
const note_marker = "\x1b[0m\x1b[34m=\x1b[0m ";

/// Circom's one `Component X is created but not all its inputs are initialized` report in a stderr, cut into the
/// parts `sameBesidesUnassigned` compares.
const Unassigned = struct {
    /// Everything before the report's first line.
    before: []const u8,
    /// The report's first line before and after the component's name.
    prefix: []const u8,
    name: []const u8,
    suffix: []const u8,
    /// The codespan block from its `┌─` line to the line before the note.
    span: []const u8,
    /// The gutter indent: the spaces opening the `┌─` line.
    indent: usize,
    /// The note lines (`= call trace:` and the trace), up to the blank line closing the report.
    notes: []const u8,
    after: []const u8,

    fn parse(text: []const u8) ?Unassigned {
        const close = std.mem.indexOf(u8, text, unassigned_closing) orelse return null;
        if (std.mem.indexOfPos(u8, text, close + 1, unassigned_closing) != null) return null;
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..close], '\n')) |end| end + 1 else 0;
        const opening = std.mem.lastIndexOf(u8, text[start..close], unassigned_opening) orelse return null;
        const name_start = start + opening + unassigned_opening.len;
        if (identifier(text[name_start..close]) != close - name_start or close == name_start) return null;
        const span_start = (std.mem.indexOfScalarPos(u8, text, close, '\n') orelse return null) + 1;
        var lines = std.mem.splitScalar(u8, text[span_start..], '\n');
        const opener = lines.first();
        const indent = std.mem.indexOfNone(u8, opener, " ") orelse return null;
        if (indent == 0 or std.mem.indexOf(u8, opener, "┌─") == null) return null;
        var at = span_start + opener.len + 1;
        const notes_start = while (lines.next()) |line| : (at += line.len + 1) {
            if (line.len == 0) return null;
            if (std.mem.startsWith(u8, line[@min(indent, line.len)..], note_marker)) break at;
        } else return null;
        const notes_end = if (std.mem.indexOfPos(u8, text, notes_start, "\n\n")) |end| end + 1 else text.len;
        return .{
            .before = text[0..start],
            .prefix = text[start..name_start],
            .name = text[name_start..close],
            .suffix = text[close..span_start],
            .span = text[span_start..notes_start],
            .indent = indent,
            .notes = text[notes_start..notes_end],
            .after = text[notes_end..],
        };
    }
};

/// The component `text`'s one `Component X is created but not all its inputs are initialized` report names, if it
/// holds one.
pub fn unassignedName(text: []const u8) ?[]const u8 {
    return if (Unassigned.parse(text)) |report| report.name else null;
}

/// Whether `a` and `b` are the same text except for the component and span of their one `Component X is created but
/// not all its inputs are initialized` report. The note lines may differ only in the gutter indent, which follows the
/// width of the span's line number.
pub fn sameBesidesUnassigned(a: []const u8, b: []const u8) bool {
    const x = Unassigned.parse(a) orelse return false;
    const y = Unassigned.parse(b) orelse return false;
    if (!std.mem.eql(u8, x.before, y.before) or !std.mem.eql(u8, x.prefix, y.prefix) or
        !std.mem.eql(u8, x.suffix, y.suffix) or !std.mem.eql(u8, x.after, y.after)) return false;
    if (std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.span, y.span)) return false;
    var left = std.mem.splitScalar(u8, x.notes, '\n');
    var right = std.mem.splitScalar(u8, y.notes, '\n');
    while (true) {
        const p = left.next();
        const q = right.next();
        if (p == null or q == null) return p == null and q == null;
        if (!unindented(p.?, x.indent) or !unindented(q.?, y.indent)) return false;
        if (!std.mem.eql(u8, p.?[@min(x.indent, p.?.len)..], q.?[@min(y.indent, q.?.len)..])) return false;
    }
}

fn unindented(line: []const u8, indent: usize) bool {
    for (line[0..@min(indent, line.len)]) |c| if (c != ' ') return false;
    return true;
}

/// Whether the span of `text`'s `Component X is created but not all its inputs are initialized` report is one
/// circom could print for that component in `source`: a single-line codespan block whose `┌─` line and gutter name
/// the same line and column, whose excerpt is that line of `source`, and whose underline starts at that column and
/// is `component X ...` or `X[...] = ...` (circom's span is the component's declaration or its `X[i] = T()`
/// assignment), and the source does not plainly wire every input of X, or of the element `X[k]` an assignment with a
/// literal index makes (`fullyWired`), since circom gives the span of the first cell left partly wired.
pub fn unassignedFits(source: []const u8, text: []const u8) bool {
    const report = Unassigned.parse(text) orelse return false;
    var lines = std.mem.splitScalar(u8, report.span, '\n');
    var buffers: [5][1024]u8 = undefined;
    var plains: [5][]const u8 = undefined;
    for (&plains, &buffers) |*line, *buffer| line.* = plain(buffer, lines.next() orelse return false) orelse return false;
    if (lines.next()) |rest| if (rest.len != 0 or lines.next() != null) return false;
    const opener = plains[0][report.indent..];
    if (!std.mem.startsWith(u8, opener, "┌─ ")) return false;
    const colon = std.mem.lastIndexOfScalar(u8, opener, ':') orelse return false;
    const line_colon = std.mem.lastIndexOfScalar(u8, opener[0..colon], ':') orelse return false;
    const row = std.fmt.parseUnsigned(usize, opener[line_colon + 1 .. colon], 10) catch return false;
    const column = std.fmt.parseUnsigned(usize, opener[colon + 1 ..], 10) catch return false;
    const bar = "│";
    for ([_][]const u8{ plains[1], plains[4] }) |line| {
        const rest = gutter(line, report.indent) orelse return false;
        if (std.mem.indexOfNone(u8, rest, " ") != null) return false;
    }
    const numbered = std.mem.trimStart(u8, plains[2], " ");
    const number = std.mem.indexOfScalar(u8, numbered, ' ') orelse return false;
    if (plains[2].len - numbered.len + number != report.indent - 1) return false;
    if ((std.fmt.parseUnsigned(usize, numbered[0..number], 10) catch return false) != row) return false;
    if (!std.mem.startsWith(u8, numbered[number..], " " ++ bar ++ " ")) return false;
    const excerpt = numbered[number + bar.len + 2 ..];
    var source_lines = std.mem.splitScalar(u8, source, '\n');
    var wanted: []const u8 = "";
    for (0..row) |_| wanted = source_lines.next() orelse return false;
    if (!std.mem.eql(u8, excerpt, wanted) or column == 0) return false;
    const marks_gutter = gutter(plains[3], report.indent) orelse return false;
    if (!std.mem.startsWith(u8, marks_gutter, " ")) return false;
    const marks = marks_gutter[1..];
    const first = std.mem.indexOfScalar(u8, marks, '^') orelse return false;
    const count = std.mem.indexOfNone(u8, marks[first..], "^") orelse return false;
    if (first != column - 1 or !std.mem.eql(u8, marks[first + count ..], " found here")) return false;
    if (std.mem.indexOfNone(u8, marks[0..first], " ") != null or first + count > wanted.len) return false;
    const underlined = wanted[first .. first + count];
    if (std.mem.startsWith(u8, underlined, "component ")) {
        const declared = std.mem.trimStart(u8, underlined["component ".len..], " ");
        if (!std.mem.startsWith(u8, declared, report.name) or identifier(declared[report.name.len..]) != 0) return false;
        return !fullyWired(source, row, report.name, declared[report.name.len..]);
    }
    if (!std.mem.startsWith(u8, underlined, report.name)) return false;
    var rest = underlined[report.name.len..];
    var indexes: usize = 0;
    while (std.mem.startsWith(u8, rest, "[")) : (indexes += 1) rest = rest[(std.mem.indexOfScalar(u8, rest, ']') orelse return false) + 1 ..];
    const element = underlined[0 .. underlined.len - rest.len];
    const trimmed = std.mem.trimStart(u8, rest, " ");
    if (!std.mem.startsWith(u8, trimmed, "=") or std.mem.startsWith(u8, trimmed, "==")) return false;
    if (indexes != 1) return true;
    const index = element[report.name.len + 1 .. element.len - 1];
    if (index.len == 0 or std.mem.indexOfNone(u8, index, "0123456789") != null) return true;
    return !fullyWired(source, row, element, rest);
}

/// Whether `source` plainly wires every input of the component `name` (or the element `name`, `X[k]`) made on line
/// `row` as `name = T(...)`, `after` being that statement past the name: `T`'s inputs are all `signal input`s, scalar
/// or of one dimension that is a literal or a parameter `T(...)` passes a literal, and each input, or each element
/// `input[i]` of an array input, is assigned as `name.input <==` (or `<--`, `==> name.input`, `--> name.input`) in
/// the template holding `row`. Circom never reports such a component, but a bus input, an element of a component
/// array made in a loop, or anything not written so, is never taken as wired.
fn fullyWired(source: []const u8, row: usize, name: []const u8, after: []const u8) bool {
    var rest = std.mem.trimStart(u8, after, " ");
    if (!std.mem.startsWith(u8, rest, "=") or std.mem.startsWith(u8, rest, "==")) return false;
    rest = std.mem.trimStart(u8, rest[1..], " ");
    const template = rest[0..identifier(rest)];
    if (template.len == 0 or !std.mem.startsWith(u8, rest[template.len..], "(")) return false;
    const arguments: ?[]const u8 = if (std.mem.indexOfScalar(u8, rest, ')')) |end| if (std.mem.indexOfScalar(u8, rest[template.len + 1 .. end], '(') == null) rest[template.len + 1 .. end] else null else null;
    const parameters = templateParameters(source, template) orelse "";
    const inputs = templateLines(source, template) orelse return false;
    const scope = scopeLines(source, row) orelse return false;
    var lines = std.mem.splitScalar(u8, inputs, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (!hasWord(line, "input")) continue;
        var declared = std.mem.trimStart(u8, line, " ");
        if (!std.mem.startsWith(u8, declared, "signal input ")) return false;
        declared = std.mem.trimStart(u8, declared["signal input ".len..], " ");
        if (std.mem.startsWith(u8, declared, "{")) {
            declared = std.mem.trimStart(u8, declared[(std.mem.indexOfScalar(u8, declared, '}') orelse return false) + 1 ..], " ");
        }
        const input = declared[0..identifier(declared)];
        if (input.len == 0) return false;
        const tail = std.mem.trim(u8, declared[input.len..], " ");
        if (std.mem.startsWith(u8, tail, "[")) {
            const close = std.mem.indexOfScalar(u8, tail, ']') orelse return false;
            if (!std.mem.eql(u8, std.mem.trim(u8, tail[close + 1 ..], " "), ";")) return false;
            const length = dimension(std.mem.trim(u8, tail[1..close], " "), parameters, arguments) orelse return false;
            if (length == 0 or length > 64) return false;
            for (0..length) |item| {
                var buffer: [96]u8 = undefined;
                const cell = std.fmt.bufPrint(&buffer, "{s}[{d}]", .{ input, item }) catch return false;
                if (!assigned(scope, name, cell)) return false;
            }
            count += 1;
            continue;
        }
        if (!std.mem.eql(u8, tail, ";")) return false;
        if (!assigned(scope, name, input)) return false;
        count += 1;
    }
    return count > 0;
}

/// The length a dimension `text` gives: a decimal literal, or a parameter named in `parameters` whose argument in
/// `arguments` (both comma separated, in order, null when the call's arguments hold a parenthesis) is one.
fn dimension(text: []const u8, parameters: []const u8, maybe_arguments: ?[]const u8) ?usize {
    if (std.fmt.parseUnsigned(usize, text, 10)) |length| return length else |_| {}
    if (text.len == 0 or identifier(text) != text.len) return null;
    const arguments = maybe_arguments orelse return null;
    var names = std.mem.splitScalar(u8, parameters, ',');
    var values = std.mem.splitScalar(u8, arguments, ',');
    while (names.next()) |parameter| {
        const value = values.next() orelse return null;
        if (std.mem.eql(u8, std.mem.trim(u8, parameter, " "), text)) return std.fmt.parseUnsigned(usize, std.mem.trim(u8, value, " "), 10) catch null;
    }
    return null;
}

/// The parameter list of `template name(...) {`, if `source` declares it so.
fn templateParameters(source: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "template ")) continue;
        const declared = std.mem.trimStart(u8, line["template ".len..], " ");
        if (!std.mem.startsWith(u8, declared, name) or !std.mem.startsWith(u8, declared[name.len..], "(")) continue;
        const close = std.mem.indexOfScalar(u8, declared, ')') orelse return null;
        return declared[name.len + 1 .. close];
    }
    return null;
}

/// The body of `template name(...) {`, up to its closing `}` line, if `source` declares it so.
fn templateLines(source: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "template ")) continue;
        const declared = std.mem.trimStart(u8, line["template ".len..], " ");
        if (!std.mem.startsWith(u8, declared, name) or !std.mem.startsWith(u8, declared[name.len..], "(")) continue;
        const start = lines.index orelse return null;
        const end = std.mem.indexOfPos(u8, source, start - 1, "\n}\n") orelse return null;
        return source[@min(start, end)..end];
    }
    return null;
}

/// The template holding line `row` (counted from 1): from the last `template ` line at or before it to the first
/// `}` line after it.
fn scopeLines(source: []const u8, row: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var start: ?usize = null;
    var at: usize = 0;
    for (0..row) |_| {
        const line = lines.next() orelse return null;
        if (std.mem.startsWith(u8, line, "template ")) start = at;
        at += line.len + 1;
    }
    const end = std.mem.indexOfPos(u8, source, at -| 1, "\n}\n") orelse return null;
    return source[start orelse return null .. end];
}

/// Whether `text` holds `word` between non-identifier characters.
fn hasWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| : (from = at + 1) {
        const end = at + word.len;
        if (at > 0 and identifier(text[at - 1 .. at]) == 1) continue;
        if (end < text.len and identifier(text[end .. end + 1]) == 1) continue;
        return true;
    }
    return false;
}

/// Whether `scope` assigns `component.input` as `component.input <==` or `<--`, or `==> component.input` or `-->`.
fn assigned(scope: []const u8, component: []const u8, input: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, scope, from, component)) |at| : (from = at + 1) {
        if (at > 0 and (identifier(scope[at - 1 .. at]) == 1 or scope[at - 1] == '.')) continue;
        var rest = scope[at + component.len ..];
        if (!std.mem.startsWith(u8, rest, ".") or !std.mem.startsWith(u8, rest[1..], input)) continue;
        rest = rest[1 + input.len ..];
        if (rest.len > 0 and identifier(rest[0..1]) == 1) continue;
        rest = std.mem.trimStart(u8, rest, " ");
        if (std.mem.startsWith(u8, rest, "<==") or std.mem.startsWith(u8, rest, "<--")) return true;
        const before = std.mem.trimEnd(u8, scope[0..at], " ");
        if (std.mem.endsWith(u8, before, "==>") or std.mem.endsWith(u8, before, "-->")) return true;
    }
    return false;
}

/// What follows `indent` spaces and codespan's `│` opening `line`, if they open it.
fn gutter(line: []const u8, indent: usize) ?[]const u8 {
    if (line.len < indent or std.mem.indexOfNone(u8, line[0..indent], " ") != null) return null;
    if (!std.mem.startsWith(u8, line[indent..], "│")) return null;
    return line[indent + "│".len ..];
}

/// `line` without its ANSI escapes, in `buffer`; null if it does not fit.
fn plain(buffer: []u8, line: []const u8) ?[]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == 0x1b) {
            const end = std.mem.indexOfScalarPos(u8, line, index, 'm') orelse return null;
            index = end + 1;
            continue;
        }
        if (len == buffer.len) return null;
        buffer[len] = line[index];
        len += 1;
        index += 1;
    }
    return buffer[0..len];
}

/// A probe-shaped circom stderr reporting `name` with its span on `row` from `column` (`indent` the gutter): the
/// excerpt is `before`, `marked` (underlined) and `after`, then the note's `trace`.
fn unassignedReport(comptime name: []const u8, comptime row: []const u8, comptime column: []const u8, comptime indent: []const u8, comptime before: []const u8, comptime marked: []const u8, comptime after: []const u8, comptime trace: []const u8) []const u8 {
    const blue = "\x1b[0m\x1b[34m";
    const red = "\x1b[0m\x1b[31m";
    const carets: [marked.len]u8 = @splat('^');
    return comptime "\x1b[0m\x1b[1m\x1b[38;5;9merror[T3001]\x1b[0m\x1b[1m: Component " ++ name ++ " is created but not all its inputs are initialized\x1b[0m\n" ++
        indent ++ blue ++ "┌─\x1b[0m \"main.circom\":" ++ row ++ ":" ++ column ++ "\n" ++
        indent ++ blue ++ "│\x1b[0m\n" ++
        blue ++ row ++ "\x1b[0m " ++ blue ++ "│\x1b[0m " ++ before ++ red ++ marked ++ "\x1b[0m" ++ after ++ "\n" ++
        indent ++ blue ++ "│\x1b[0m " ++ before ++ red ++ &carets ++ "\x1b[0m " ++ red ++ "found here\x1b[0m\n" ++
        indent ++ blue ++ "│\x1b[0m\n" ++
        indent ++ blue ++ "=\x1b[0m call trace:\n" ++ trace ++ "\n\x1b[31mprevious errors were found\x1b[0m\n";
}

test "sameBesidesUnassigned ignores only the component and span of the unassigned-inputs report" {
    const source = "pragma circom 2.0.0;\n\ntemplate T() {\n    signal input a;\n    signal input b;\n    signal output c;\n    c <== a * b;\n}\n\ntemplate Main() {\n    signal input x;\n    component p = T();\n    component q = T();\n    component arr[2];\n    for (var i = 0; i < 2; i++) {\n        arr[i] = T();\n        arr[i].a <== x;\n    }\n    p.a <== x;\n    q.a <== x;\n}\n\ncomponent main = Main();\n";
    const trace = "     ->Main\n";
    const p = comptime unassignedReport("p", "12", "5", "   ", "    ", "component p = T()", ";", trace);
    const q = comptime unassignedReport("q", "13", "5", "   ", "    ", "component q = T()", ";", trace);
    const arr = unassignedReport("arr", "16", "9", "   ", "        ", "arr[i] = T()", ";", trace);
    try std.testing.expect(sameBesidesUnassigned(p, q));
    try std.testing.expect(sameBesidesUnassigned(q, arr));
    try std.testing.expectEqualStrings("arr", unassignedName(arr).?);
    try std.testing.expect(unassignedFits(source, p));
    try std.testing.expect(unassignedFits(source, q));
    try std.testing.expect(unassignedFits(source, arr));
    // A one-digit line number narrows the gutter, and with it the note's indent.
    const narrow = unassignedReport("q", "9", "5", "  ", "    ", "component q = T()", ";", "    ->Main\n");
    try std.testing.expect(sameBesidesUnassigned(p, narrow));
    try std.testing.expect(!sameBesidesUnassigned(p, unassignedReport("q", "9", "5", "  ", "    ", "component q = T()", ";", "     ->Main\n")));
    // Identical, or differing anywhere else: wording, another report, a line outside the block, one side lacking it.
    try std.testing.expect(!sameBesidesUnassigned(p, p));
    const reworded = try std.mem.replaceOwned(u8, std.testing.allocator, q, "is created", "was created");
    defer std.testing.allocator.free(reworded);
    try std.testing.expect(!sameBesidesUnassigned(p, reworded));
    try std.testing.expect(!sameBesidesUnassigned(p, "warning\n" ++ q));
    try std.testing.expect(!sameBesidesUnassigned(p, q ++ q));
    try std.testing.expect(!sameBesidesUnassigned(p, unassignedReport("q", "13", "5", "   ", "    ", "component q = T()", ";", "     ->Other\n")));
    try std.testing.expect(!sameBesidesUnassigned(p, "\x1b[0m\x1b[1m\x1b[38;5;9merror[T3001]\x1b[0m\x1b[1m: Missing input: b\x1b[0m\n"));
    try std.testing.expect(!sameBesidesUnassigned(p, q[0 .. q.len - 1]));
    try std.testing.expect(unassignedName("Component q was created") == null);
    // A name the source does not declare there, or a real name with another span, does not fit.
    try std.testing.expect(!unassignedFits(source, unassignedReport("zz", "13", "5", "   ", "    ", "component q = T()", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("q", "12", "5", "   ", "    ", "component p = T()", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("q", "14", "5", "   ", "    ", "component q = T()", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("q", "13", "6", "   ", "    ", "component q = T()", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("q", "20", "5", "   ", "    ", "q.a <== x", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("arr", "17", "9", "   ", "        ", "arr[i].a <== x", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("q", "13", "5", "   ", "    ", "component q = T()", "; ", trace)));
}

test "unassignedFits refuses a component whose inputs the source all wires" {
    const source = "pragma circom 2.0.0;\n\ntemplate T() {\n    signal input a;\n    signal input {binary} b;\n    signal output c;\n    c <== a * b;\n}\n\ntemplate U() {\n    signal input x[2];\n    signal output y;\n    y <== x[0] * x[1];\n}\n\ntemplate Other() {\n    signal input x;\n    component v = T();\n    v.a <== x;\n    v.b <== x;\n}\n\ntemplate Main() {\n    signal input x;\n    component p = T();\n    component w = T();\n    component v = T();\n    component u = U();\n    p.a <== x;\n    w.a <== x;\n    x ==> w.b;\n    vv.a <== x;\n    v.b <== x;\n    u.x[0] <== x;\n    u.x[1] <== x;\n}\n\ncomponent main = Main();\n";
    const trace = "     ->Main\n";
    try std.testing.expect(unassignedFits(source, unassignedReport("p", "25", "5", "   ", "    ", "component p = T()", ";", trace)));
    // `w` has both inputs wired, one each way, so circom never names it.
    try std.testing.expect(!unassignedFits(source, unassignedReport("w", "26", "5", "   ", "    ", "component w = T()", ";", trace)));
    // `vv.a` is not `v.a`, and `Other`'s `v` is wired in another scope.
    try std.testing.expect(unassignedFits(source, unassignedReport("v", "27", "5", "   ", "    ", "component v = T()", ";", trace)));
    // `u`'s array input has both elements wired.
    try std.testing.expect(!unassignedFits(source, unassignedReport("u", "28", "5", "   ", "    ", "component u = U()", ";", trace)));
    try std.testing.expect(!unassignedFits(source, unassignedReport("v", "18", "5", "   ", "    ", "component v = T()", ";", "     ->Other\n")));
}

test "unassignedFits refuses a wired element of a component array and a component whose array input is wired" {
    const source = "pragma circom 2.0.0;\n\ntemplate H(p) {\n    signal input x;\n    signal input y;\n    signal output z;\n    z <== (x + p) * y;\n}\n\ntemplate G(m) {\n    signal input x[m];\n    signal output y;\n    y <== x[0] * x[m - 1];\n}\n\ntemplate Main() {\n    signal input a;\n    component m0[2];\n    m0[0] = H(1);\n    m0[0].x <== a;\n    m0[0].y <== a;\n    m0[1] = H(2);\n    m0[1].x <== a;\n    component g = G(2);\n    g.x[0] <== a;\n    g.x[1] <== a;\n    component h = G(3);\n    h.x[0] <== a;\n    h.x[1] <== a;\n    component k[2];\n    for (var i = 0; i < 2; i++) {\n        k[i] = H(i);\n        k[i].x <== a;\n        k[i].y <== a;\n    }\n}\n\ncomponent main = Main();\n";
    const trace = "     ->Main\n";
    // Circom gives the span of the first cell left partly wired, `m0[1]`, never the wired `m0[0]`.
    try std.testing.expect(!unassignedFits(source, unassignedReport("m0", "19", "5", "   ", "    ", "m0[0] = H(1)", ";", trace)));
    try std.testing.expect(unassignedFits(source, unassignedReport("m0", "22", "5", "   ", "    ", "m0[1] = H(2)", ";", trace)));
    // `G(2)` has both elements of `x` wired, `G(3)` only two of three.
    try std.testing.expect(!unassignedFits(source, unassignedReport("g", "24", "5", "   ", "    ", "component g = G(2)", ";", trace)));
    try std.testing.expect(unassignedFits(source, unassignedReport("h", "27", "5", "   ", "    ", "component h = G(3)", ";", trace)));
    // An element made in a loop is never taken as wired.
    try std.testing.expect(unassignedFits(source, unassignedReport("k", "32", "9", "   ", "        ", "k[i] = H(i)", ";", trace)));
    try std.testing.expectEqual(@as(?usize, 3), dimension("3", "", ""));
    try std.testing.expectEqual(@as(?usize, 4), dimension("m", "a, m", "1, 4"));
    try std.testing.expectEqual(@as(?usize, null), dimension("m", "m", "n"));
    try std.testing.expectEqual(@as(?usize, null), dimension("q", "m", "2"));
    try std.testing.expectEqual(@as(?usize, null), dimension("m - 1", "m", "2"));
    try std.testing.expectEqual(@as(?usize, null), dimension("m", "m", null));
}
