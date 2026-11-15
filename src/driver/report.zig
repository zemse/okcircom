//! Circom v2.2.3's error and warning reports, byte for byte: `Report::print_reports`
//! (program_structure/src/program_library/error_definition.rs) emits each through `codespan-reporting` 0.9.5's
//! rich renderer (src/term/views.rs, renderer.rs) with the default `Config` and `termcolor` 1.1.3 ANSI colours,
//! which `ColorChoice::Always` writes whether or not stderr is a terminal.
const std = @import("std");
const api = @import("api");

const Writer = std.Io.Writer;

/// A source as circom's `FileLibrary` names it: the path's Rust `{:?}` (quoted) and its bytes.
pub const File = struct { name: []const u8, source: []const u8 };

/// Renders `report`, whose label spans index `files` by source ID; `gpa` holds the per-line label lists.
pub fn write(gpa: std.mem.Allocator, writer: *Writer, files: []const File, report: api.Reference) error{ OutOfMemory, WriteFailed }!void {
    var renderer: Renderer = .{ .writer = writer, .severity = report.severity };
    try renderer.rich(gpa, files, report);
}

/// Rust's `{:?}` of a path string: quoted, with `"`, `\` and control characters escaped.
pub fn debugQuoted(writer: *Writer, text: []const u8) Writer.Error!void {
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0 => try writer.writeAll("\\0"),
        1...8, 11, 12, 14...31, 127 => try writer.print("\\u{{{x}}}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

/// `debugQuoted` into a new string.
pub fn quoted(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: Writer.Allocating = .init(allocator);
    debugQuoted(&out.writer, text) catch return error.OutOfMemory;
    return out.written();
}

// ------------------------------------------------------------------ styles (config.rs, termcolor)

const plain = "\x1b[0m";
const Style = enum { header, header_message, primary, secondary, line_number, border, note };

const Renderer = struct {
    writer: *Writer,
    severity: api.Reference.Severity,

    fn color(self: *Renderer, style: Style) Writer.Error!void {
        try self.writer.writeAll(switch (style) {
            .header => switch (self.severity) {
                .@"error" => plain ++ "\x1b[1m\x1b[38;5;9m",
                .warning => plain ++ "\x1b[1m\x1b[38;5;11m",
            },
            .header_message => plain ++ "\x1b[1m",
            .primary => switch (self.severity) {
                .@"error" => plain ++ "\x1b[31m",
                .warning => plain ++ "\x1b[33m",
            },
            .secondary, .line_number, .border, .note => plain ++ "\x1b[34m",
        });
    }

    fn label(self: *Renderer, primary: bool) Writer.Error!void {
        try self.color(if (primary) .primary else .secondary);
    }

    fn reset(self: *Renderer) Writer.Error!void {
        try self.writer.writeAll(plain);
    }

    fn spaces(self: *Renderer, count: usize) Writer.Error!void {
        try self.writer.splatByteAll(' ', count);
    }

    // -------------------------------------------------------------- views.rs

    const Single = struct { primary: bool, start: usize, end: usize, message: []const u8 };
    const MultiKind = union(enum) { top_left, top: usize, left, bottom: struct { end: usize, message: []const u8 } };
    const Multi = struct { index: usize, primary: bool, kind: MultiKind };
    const Line = struct {
        index: usize,
        number: usize,
        start: usize,
        end: usize,
        singles: std.ArrayList(Single) = .empty,
        multis: std.ArrayList(Multi) = .empty,
    };
    const Labeled = struct {
        file: usize,
        start: usize,
        location: Location,
        multis: usize = 0,
        /// Sorted by line index, as the reference's `BTreeMap`.
        lines: std.ArrayList(Line) = .empty,

        fn line(self: *Labeled, gpa: std.mem.Allocator, file: File, index: usize) error{OutOfMemory}!*Line {
            var at: usize = 0;
            while (at < self.lines.items.len and self.lines.items[at].index < index) at += 1;
            if (at < self.lines.items.len and self.lines.items[at].index == index) return &self.lines.items[at];
            const range = lineRange(file.source, index);
            try self.lines.insert(gpa, at, .{ .index = index, .number = index + 1, .start = range[0], .end = range[1] });
            return &self.lines.items[at];
        }
    };

    fn rich(self: *Renderer, gpa: std.mem.Allocator, files: []const File, report: api.Reference) error{ OutOfMemory, WriteFailed }!void {
        var labeled: std.ArrayList(Labeled) = .empty;
        defer {
            for (labeled.items) |*entry| {
                for (entry.lines.items) |*line| {
                    line.singles.deinit(gpa);
                    line.multis.deinit(gpa);
                }
                entry.lines.deinit(gpa);
            }
            labeled.deinit(gpa);
        }
        var outer: usize = 0;
        var inline_label: [1]api.Reference.Label = undefined;
        const leading: []const api.Reference.Label = if (report.first) |found| blk: {
            inline_label[0] = found;
            break :blk &inline_label;
        } else &.{};
        for ([_][]const api.Reference.Label{ leading, report.labels }) |group| {
            for (group) |entry| {
                const file_index = entry.span.source.index();
                if (file_index >= files.len) continue;
                const file = files[file_index];
                const start: usize = @min(entry.span.start, file.source.len);
                const end: usize = @min(@max(entry.span.end, start), file.source.len);
                const start_line = lineIndex(file.source, start);
                const end_line = lineIndex(file.source, end);
                outer = @max(outer, digits(start_line + 1));
                outer = @max(outer, digits(end_line + 1));
                const target = for (labeled.items) |*item| {
                    if (item.file == file_index) {
                        if (item.start > start) {
                            item.start = start;
                            item.location = location(file.source, start);
                        }
                        break item;
                    }
                } else blk: {
                    try labeled.append(gpa, .{ .file = file_index, .start = start, .location = location(file.source, start) });
                    break :blk &labeled.items[labeled.items.len - 1];
                };
                const start_range = lineRange(file.source, start_line);
                if (start_line == end_line) {
                    const line = try target.line(gpa, file, start_line);
                    const label_start = start - start_range[0];
                    var label_end = end - start_range[0];
                    const at = binarySearch(line.singles.items, label_start, label_end);
                    if (label_end == label_start) label_end = label_start + 1;
                    try line.singles.insert(gpa, at, .{ .primary = entry.primary, .start = label_start, .end = label_end, .message = entry.message });
                } else {
                    const index = target.multis;
                    target.multis += 1;
                    const prefix = std.mem.trim(u8, file.source[start_range[0]..start], &std.ascii.whitespace);
                    const first = try target.line(gpa, file, start_line);
                    try first.multis.append(gpa, .{ .index = index, .primary = entry.primary, .kind = if (prefix.len == 0) .top_left else .{ .top = start - start_range[0] } });
                    for (start_line + 1..end_line) |middle| {
                        outer = @max(outer, digits(middle + 1));
                        const line = try target.line(gpa, file, middle);
                        try line.multis.append(gpa, .{ .index = index, .primary = entry.primary, .kind = .left });
                    }
                    const end_range = lineRange(file.source, end_line);
                    const last = try target.line(gpa, file, end_line);
                    try last.multis.append(gpa, .{ .index = index, .primary = entry.primary, .kind = .{ .bottom = .{ .end = end - end_range[0], .message = entry.message } } });
                }
            }
        }

        try self.header(report.code, report.message);
        for (labeled.items, 0..) |item, position| {
            const file = files[item.file];
            if (item.lines.items.len > 0) {
                try self.snippetStart(outer, file.name, item.location);
                try self.snippetEmpty(outer, item.multis, &.{});
            }
            for (item.lines.items, 0..) |line, at| {
                try self.snippetSource(outer, line.number, file.source[line.start..line.end], line.singles.items, item.multis, line.multis.items);
                if (at + 1 < item.lines.items.len) {
                    const next = item.lines.items[at + 1].index;
                    if (next - line.index == 2) {
                        const range = lineRange(file.source, line.index + 1);
                        try self.snippetSource(outer, line.index + 2, file.source[range[0]..range[1]], &.{}, item.multis, &.{});
                    } else if (next - line.index != 1) {
                        try self.snippetBreak(outer, item.multis);
                    }
                }
            }
            if (position + 1 < labeled.items.len or report.notes.len > 0) try self.snippetEmpty(outer, item.multis, &.{});
        }
        for (report.notes) |note| try self.snippetNote(outer, note);
        try self.writer.writeByte('\n');
    }

    // -------------------------------------------------------------- renderer.rs

    fn header(self: *Renderer, code: []const u8, message: []const u8) Writer.Error!void {
        try self.color(.header);
        try self.writer.writeAll(switch (self.severity) {
            .@"error" => "error",
            .warning => "warning",
        });
        try self.writer.print("[{s}]", .{code});
        try self.color(.header_message);
        try self.writer.print(": {s}", .{message});
        try self.reset();
        try self.writer.writeByte('\n');
    }

    fn snippetStart(self: *Renderer, outer: usize, name: []const u8, at: Location) Writer.Error!void {
        try self.outerGutter(outer);
        try self.color(.border);
        try self.writer.writeAll("┌─");
        try self.reset();
        try self.writer.print(" {s}:{d}:{d}\n", .{ name, at.line, at.column });
    }

    fn snippetSource(self: *Renderer, outer: usize, number: usize, raw: []const u8, singles: []const Single, multis_count: usize, multis: []const Multi) Writer.Error!void {
        const source = std.mem.trimEnd(u8, raw, "\n\r\x00");
        {
            try self.color(.line_number);
            try self.writer.splatByteAll(' ', outer -| digits(number));
            try self.writer.print("{d}", .{number});
            try self.reset();
            try self.writer.writeByte(' ');
            try self.borderLeft();
            var next: usize = 0;
            for (0..multis_count) |column| {
                if (next < multis.len and multis[next].index == column) {
                    const multi = multis[next];
                    switch (multi.kind) {
                        .top_left => try self.multiTopLeft(multi.primary),
                        .top => try self.spaces(2),
                        .left, .bottom => try self.multiLeft(multi.primary, null),
                    }
                    next += 1;
                } else try self.spaces(2);
            }
            try self.writer.writeByte(' ');
            var in_primary = false;
            var metrics: Metrics = .{ .source = source };
            while (metrics.next()) |char| {
                const range_start = char.byte;
                const range_end = char.byte + char.len;
                var is_primary = false;
                for (singles) |single| {
                    if (single.primary and overlaps(single.start, single.end, range_start, range_end)) is_primary = true;
                }
                for (multis) |multi| {
                    if (!multi.primary) continue;
                    switch (multi.kind) {
                        .top => |top| if (range_start >= top) {
                            is_primary = true;
                        },
                        .top_left, .left => is_primary = true,
                        .bottom => |bottom| if (range_end <= bottom.end) {
                            is_primary = true;
                        },
                    }
                }
                if (is_primary and !in_primary) {
                    try self.color(.primary);
                    in_primary = true;
                } else if (!is_primary and in_primary) {
                    try self.reset();
                    in_primary = false;
                }
                if (char.code == '\t') try self.spaces(char.width) else try self.writer.writeAll(source[char.byte..range_end]);
            }
            if (in_primary) try self.reset();
            try self.writer.writeByte('\n');
        }

        if (singles.len > 0) {
            var messages: usize = 0;
            var max_start: usize = 0;
            var max_end: usize = 0;
            var trailing: ?usize = null;
            for (singles, 0..) |single, index| {
                if (single.message.len > 0) messages += 1;
                max_start = @max(max_start, single.start);
                max_end = @max(max_end, single.end);
                if (single.end == max_end) trailing = if (single.message.len == 0) null else index;
            }
            if (trailing) |index| {
                for (singles, 0..) |single, other| {
                    if (other != index and overlaps(singles[index].start, singles[index].end, single.start, single.end)) {
                        trailing = null;
                        break;
                    }
                }
            }
            try self.outerGutter(outer);
            try self.borderLeft();
            try self.innerGutter(multis_count, multis);
            try self.writer.writeByte(' ');
            var previous: ?bool = null;
            var metrics: Metrics = .{ .source = source, .placeholder = true };
            while (metrics.next()) |char| {
                var current: ?bool = null;
                for (singles) |single| {
                    if (overlaps(single.start, single.end, char.byte, char.byte + char.len)) current = (current orelse false) or single.primary;
                }
                if (!std.meta.eql(previous, current)) {
                    if (current) |primary| try self.label(primary) else try self.reset();
                }
                const caret: ?u8 = if (current) |primary| (if (primary) '^' else '-') else if (char.byte < max_end) ' ' else null;
                if (caret) |byte| try self.writer.splatByteAll(byte, char.width);
                previous = current;
            }
            if (previous != null) try self.reset();
            if (trailing) |index| {
                try self.writer.writeByte(' ');
                try self.label(singles[index].primary);
                try self.writer.writeAll(singles[index].message);
                try self.reset();
            }
            try self.writer.writeByte('\n');
            if (messages > @intFromBool(trailing != null)) {
                try self.outerGutter(outer);
                try self.borderLeft();
                try self.innerGutter(multis_count, multis);
                try self.writer.writeByte(' ');
                try self.caretPointers(max_start, singles, trailing, source, source.len);
                try self.writer.writeByte('\n');
                var index = singles.len;
                while (index > 0) {
                    index -= 1;
                    const single = singles[index];
                    if (single.message.len == 0 or trailing == index) continue;
                    try self.outerGutter(outer);
                    try self.borderLeft();
                    try self.innerGutter(multis_count, multis);
                    try self.writer.writeByte(' ');
                    try self.caretPointers(max_start, singles, trailing, source, single.start);
                    try self.label(single.primary);
                    try self.writer.writeAll(single.message);
                    try self.reset();
                    try self.writer.writeByte('\n');
                }
            }
        }

        for (multis, 0..) |multi, multi_index| {
            const end, const message: ?[]const u8 = switch (multi.kind) {
                .top_left, .left => continue,
                .top => |top| .{ top, null },
                .bottom => |bottom| .{ bottom.end, bottom.message },
            };
            try self.outerGutter(outer);
            try self.borderLeft();
            var underline: ?struct { primary: bool, top: bool } = null;
            var next: usize = 0;
            for (0..multis_count) |column| {
                if (next < multis.len and multis[next].index == column) {
                    const other = multis[next];
                    const position = next;
                    const under: ?bool = if (underline) |u| u.primary else null;
                    switch (other.kind) {
                        .top_left, .left => try self.multiLeft(other.primary, under),
                        .top => if (multi_index > position) {
                            try self.multiLeft(other.primary, under);
                        } else if (multi_index == position) {
                            underline = .{ .primary = other.primary, .top = true };
                            try self.multiTopLeft(multi.primary);
                        } else try self.innerGutterColumn(underline),
                        .bottom => if (multi_index < position) {
                            try self.multiLeft(other.primary, under);
                        } else if (multi_index == position) {
                            underline = .{ .primary = other.primary, .top = false };
                            try self.multiBottomLeft(multi.primary);
                        } else try self.innerGutterColumn(underline),
                    }
                    next += 1;
                } else try self.innerGutterColumn(underline);
            }
            try self.label(multi.primary);
            var metrics: Metrics = .{ .source = source };
            if (message) |text| {
                while (metrics.next()) |char| {
                    if (char.byte >= end) break;
                    for (0..char.width) |_| try self.writer.writeAll("─");
                }
                try self.writer.writeByte(if (multi.primary) '^' else '\'');
                if (text.len > 0) try self.writer.print(" {s}", .{text});
            } else {
                while (metrics.next()) |char| {
                    if (char.byte >= end + 1) break;
                    for (0..char.width) |_| try self.writer.writeAll("─");
                }
                try self.writer.writeByte(if (multi.primary) '^' else '\'');
            }
            try self.reset();
            try self.writer.writeByte('\n');
        }
    }

    fn snippetEmpty(self: *Renderer, outer: usize, multis_count: usize, multis: []const Multi) Writer.Error!void {
        try self.outerGutter(outer);
        try self.borderLeft();
        try self.innerGutter(multis_count, multis);
        try self.writer.writeByte('\n');
    }

    fn snippetBreak(self: *Renderer, outer: usize, multis_count: usize) Writer.Error!void {
        try self.outerGutter(outer);
        try self.color(.border);
        try self.writer.writeAll("·");
        try self.reset();
        try self.innerGutter(multis_count, &.{});
        try self.writer.writeByte('\n');
    }

    fn snippetNote(self: *Renderer, outer: usize, message: []const u8) Writer.Error!void {
        var lines = Lines{ .text = message };
        var first = true;
        while (lines.next()) |line| {
            try self.outerGutter(outer);
            if (first) {
                try self.color(.note);
                try self.writer.writeByte('=');
                try self.reset();
            } else try self.writer.writeByte(' ');
            first = false;
            try self.writer.print(" {s}\n", .{line});
        }
    }

    fn outerGutter(self: *Renderer, outer: usize) Writer.Error!void {
        try self.spaces(outer + 1);
    }

    fn borderLeft(self: *Renderer) Writer.Error!void {
        try self.color(.border);
        try self.writer.writeAll("│");
        try self.reset();
    }

    fn caretPointers(self: *Renderer, max_start: usize, singles: []const Single, trailing: ?usize, source: []const u8, limit: usize) Writer.Error!void {
        var metrics: Metrics = .{ .source = source };
        while (metrics.next()) |char| {
            if (char.byte >= limit) break;
            var style: ?bool = null;
            for (singles, 0..) |single, index| {
                if (single.message.len == 0 or trailing == index) continue;
                if (single.start >= char.byte and single.start < char.byte + char.len) style = (style orelse false) or single.primary;
            }
            var count = char.width;
            if (style) |primary| {
                try self.label(primary);
                try self.writer.writeAll("│");
                try self.reset();
                count -|= 1;
            }
            if (char.byte <= max_start) try self.spaces(count);
        }
    }

    fn multiLeft(self: *Renderer, primary: bool, underline: ?bool) Writer.Error!void {
        if (underline) |style| {
            try self.label(style);
            try self.writer.writeAll("─");
            try self.reset();
        } else try self.writer.writeByte(' ');
        try self.label(primary);
        try self.writer.writeAll("│");
        try self.reset();
    }

    fn multiTopLeft(self: *Renderer, primary: bool) Writer.Error!void {
        try self.writer.writeByte(' ');
        try self.label(primary);
        try self.writer.writeAll("╭");
        try self.reset();
    }

    fn multiBottomLeft(self: *Renderer, primary: bool) Writer.Error!void {
        try self.writer.writeByte(' ');
        try self.label(primary);
        try self.writer.writeAll("╰");
        try self.reset();
    }

    fn innerGutterColumn(self: *Renderer, underline: anytype) Writer.Error!void {
        if (underline) |u| {
            try self.label(u.primary);
            try self.writer.writeAll("──");
            try self.reset();
        } else try self.spaces(2);
    }

    fn innerGutter(self: *Renderer, multis_count: usize, multis: []const Multi) Writer.Error!void {
        var next: usize = 0;
        for (0..multis_count) |column| {
            if (next < multis.len and multis[next].index == column) {
                switch (multis[next].kind) {
                    .top_left, .left, .bottom => try self.multiLeft(multis[next].primary, null),
                    .top => try self.spaces(2),
                }
                next += 1;
            } else try self.spaces(2);
        }
    }
};

// ------------------------------------------------------------------ files.rs and helpers

const Location = struct { line: usize, column: usize };

/// `SimpleFile::line_index`: the line holding `byte`, counting line starts at 0 and after each `\n`.
fn lineIndex(source: []const u8, byte: usize) usize {
    var line: usize = 0;
    for (source[0..@min(byte, source.len)]) |char| {
        if (char == '\n') line += 1;
    }
    return line;
}

/// `SimpleFile::line_range`: from the line's start to the next line's start (or the end of the source).
fn lineRange(source: []const u8, index: usize) [2]usize {
    var start: usize = 0;
    var line: usize = 0;
    while (line < index) : (line += 1) {
        const newline = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse return .{ source.len, source.len };
        start = newline + 1;
    }
    const end = if (std.mem.indexOfScalarPos(u8, source, start, '\n')) |newline| newline + 1 else source.len;
    return .{ start, end };
}

/// `Files::location`: one-based line, and one-based column counted in characters.
fn location(source: []const u8, byte: usize) Location {
    const line = lineIndex(source, byte);
    const range = lineRange(source, line);
    const end = @min(byte, range[1], source.len);
    var column: usize = 0;
    var at = range[0];
    while (at < end) : (at += 1) {
        if (at + 1 >= source.len or (source[at + 1] & 0xc0) != 0x80) column += 1;
    }
    return .{ .line = line + 1, .column = column + 1 };
}

fn digits(value: usize) usize {
    var count: usize = 0;
    var rest = value;
    while (rest != 0) : (rest /= 10) count += 1;
    return count;
}

fn overlaps(a_start: usize, a_end: usize, b_start: usize, b_end: usize) bool {
    return @max(a_start, b_start) < @min(a_end, b_end);
}

/// Rust's `slice::binary_search_by` on `(start, end)`, `Ok` and `Err` alike giving the insertion index.
fn binarySearch(singles: []const Renderer.Single, start: usize, end: usize) usize {
    const Order = std.math.Order;
    const key = struct {
        fn compare(item: Renderer.Single, s: usize, e: usize) Order {
            const first = std.math.order(item.start, s);
            return if (first != .eq) first else std.math.order(item.end, e);
        }
    };
    var size = singles.len;
    if (size == 0) return 0;
    var base: usize = 0;
    while (size > 1) {
        const half = size / 2;
        const mid = base + half;
        if (key.compare(singles[mid], start, end) != .gt) base = mid;
        size -= half;
    }
    const order = key.compare(singles[base], start, end);
    return if (order == .eq) base else base + @intFromBool(order == .lt);
}

/// `str::lines`: split at `\n`, dropping one trailing `\r` per line and the empty piece after a final `\n`.
const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Lines) ?[]const u8 {
        if (self.at >= self.text.len) return null;
        const end = std.mem.indexOfScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
        const line = self.text[self.at..end];
        self.at = end + 1;
        return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
    }
};

/// `char_metrics` with `unicode-width` 0.1 widths and a tab width of 4; `placeholder` appends the zero-width
/// `'\0'` the caret line iterates to after the source.
const Metrics = struct {
    source: []const u8,
    placeholder: bool = false,
    at: usize = 0,
    column: usize = 0,
    done: bool = false,

    const Char = struct { byte: usize, len: usize, code: u21, width: usize };

    fn next(self: *Metrics) ?Char {
        if (self.at >= self.source.len) {
            if (!self.placeholder or self.done) return null;
            self.done = true;
            return .{ .byte = self.source.len, .len = 1, .code = 0, .width = 1 };
        }
        const len: usize = std.unicode.utf8ByteSequenceLength(self.source[self.at]) catch 1;
        const end = @min(self.at + len, self.source.len);
        const code: u21 = std.unicode.utf8Decode(self.source[self.at..end]) catch 0xfffd;
        const width: usize = if (code == '\t') 4 - (self.column % 4) else charWidth(code);
        const char: Char = .{ .byte = self.at, .len = end - self.at, .code = code, .width = width };
        self.column += width;
        self.at = end;
        return char;
    }
};

/// `UnicodeWidthChar::width(..).unwrap_or(0)` for the common cases: control characters 0, combining marks and
/// zero-width format characters (the byte order mark included) 0, East Asian wide and fullwidth ranges 2,
/// everything else 1.
fn charWidth(code: u21) usize {
    if (code < 0x20 or (code >= 0x7f and code < 0xa0)) return 0;
    if ((code >= 0x300 and code <= 0x36f) or (code >= 0x200b and code <= 0x200f) or (code >= 0x2060 and code <= 0x2064) or code == 0xfeff) return 0;
    if ((code >= 0x1100 and code <= 0x115f) or (code >= 0x2e80 and code <= 0xa4cf and code != 0x303f) or
        (code >= 0xac00 and code <= 0xd7a3) or (code >= 0xf900 and code <= 0xfaff) or (code >= 0xfe30 and code <= 0xfe4f) or
        (code >= 0xff00 and code <= 0xff60) or (code >= 0xffe0 and code <= 0xffe6) or (code >= 0x1f300 and code <= 0x1f64f) or
        (code >= 0x1f900 and code <= 0x1f9ff) or (code >= 0x20000 and code <= 0x3fffd)) return 2;
    return 1;
}

test "a multi-line label renders as the reference's P1008" {
    const source = "pragma circom 2.2.3;\n\ntemplate T() {\n    signal input a;\n    signal output o;\n    o <== a * a;\n}\n\ncomponent main = T();\ncomponent main = T();\n";
    const expected = "\x1b[0m\x1b[1m\x1b[38;5;9merror[P1008]\x1b[0m\x1b[1m: Missing semicolon\x1b[0m\n   \x1b[0m\x1b[34m┌─\x1b[0m \"sources/main.circom\":9:21\n   \x1b[0m\x1b[34m│\x1b[0m  \n\x1b[0m\x1b[34m 9\x1b[0m \x1b[0m\x1b[34m│\x1b[0m   component main = T()\x1b[0m\x1b[31m;\x1b[0m\n   \x1b[0m\x1b[34m│\x1b[0m \x1b[0m\x1b[31m╭\x1b[0m\x1b[0m\x1b[31m─────────────────────^\x1b[0m\n\x1b[0m\x1b[34m10\x1b[0m \x1b[0m\x1b[34m│\x1b[0m \x1b[0m\x1b[31m│\x1b[0m \x1b[0m\x1b[31mcomponent main = T();\x1b[0m\n   \x1b[0m\x1b[34m│\x1b[0m \x1b[0m\x1b[31m╰\x1b[0m\x1b[0m\x1b[31m─────────────────────^ A semicolon is needed here\x1b[0m\n\n";
    const start: u32 = @intCast(std.mem.indexOf(u8, source, "();\ncomponent").? + 2);
    const end: u32 = @intCast(source.len - 1);
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const files = [_]File{.{ .name = "\"sources/main.circom\"", .source = source }};
    try write(std.testing.allocator, &out.writer, &files, .{ .code = "P1008", .message = "Missing semicolon", .first = .{ .span = .{ .source = @fromBackingInt(0), .start = start, .end = end }, .message = "A semicolon is needed here" } });
    try std.testing.expectEqualStrings(expected, out.written());
}

test "notes go under the bullet when a report has no labels" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(std.testing.allocator, &out.writer, &.{}, .{ .code = "P1014", .message = " The file a.circom to be included has not been found", .notes = &.{"Consider using compilation option -l to indicate include paths"} });
    try std.testing.expectEqualStrings("\x1b[0m\x1b[1m\x1b[38;5;9merror[P1014]\x1b[0m\x1b[1m:  The file a.circom to be included has not been found\x1b[0m\n \x1b[0m\x1b[34m=\x1b[0m Consider using compilation option -l to indicate include paths\n\n", out.written());
}
