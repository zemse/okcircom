//! `okcircom o2-substitution`: the substitution log `--simplification_substitution` writes at O1 or O2
//! (`<stem>_substitutions.json`, Circom's or okcircom's) to and from `.okcircomsub`, its compact binary form
//! (docs/design/okcircomsub-v1.md). Depends on `std` alone.
const std = @import("std");

const Writer = std.Io.Writer;
const flate = std.compress.flate;

pub const magic = "ocsb";
pub const version: u8 = 1;

/// The deflate level, pinned so a log packs to the same bytes every time.
const level: flate.Compress.Options = .level_6;

/// The zlib streams after the header, in file order.
pub const Stream = enum { coefficients, keys, lengths, signals, indexes };
const streams = std.enums.values(Stream).len;

pub const Error = error{ InvalidLog, InvalidFormat, UnsupportedVersion, OutOfMemory };

/// Why `pack` or `unpack` rejected its input.
pub const Diagnostic = struct {
    /// The log's line and column, from 1, for `error.InvalidLog`.
    line: u64 = 0,
    column: u64 = 0,
    /// The stream at fault, for `error.InvalidFormat`.
    stream: ?Stream = null,
    message: []const u8 = "",
};

/// 2^256 - 1, the largest coefficient a table entry holds.
const max_coefficient = "115792089237316195423570985008687907853269984665640564039457584007913129639935";

/// Reads the log's fixed layout, `{\n`, then `"<signal>" : {"<signal>":"<coefficient>",...}` lines joined by
/// `,\n`, then `\n}` and at most one newline.
const Scanner = struct {
    log: []const u8,
    at: usize = 0,
    line: u64 = 1,
    line_start: usize = 0,
    diagnostic: *Diagnostic,

    fn fail(self: *Scanner, message: []const u8) Error {
        self.diagnostic.* = .{ .line = self.line, .column = self.at - self.line_start + 1, .message = message };
        return error.InvalidLog;
    }

    fn skip(self: *Scanner, text: []const u8) bool {
        if (!std.mem.startsWith(u8, self.log[self.at..], text)) return false;
        self.at += text.len;
        return true;
    }

    fn expect(self: *Scanner, comptime text: []const u8) Error!void {
        if (!self.skip(text)) return self.fail("expected `" ++ text ++ "`");
    }

    fn peek(self: *const Scanner) ?u8 {
        return if (self.at < self.log.len) self.log[self.at] else null;
    }

    fn digits(self: *Scanner, comptime what: []const u8) Error![]const u8 {
        const start = self.at;
        while (self.at < self.log.len and self.log[self.at] -% '0' < 10) self.at += 1;
        const text = self.log[start..self.at];
        if (text.len == 0) return self.fail("expected " ++ what);
        if (text.len > 1 and text[0] == '0') {
            self.at = start;
            return self.fail(what ++ " has a leading zero");
        }
        return text;
    }

    /// `"<signal>"`, a `u64` in decimal.
    fn signal(self: *Scanner) Error!u64 {
        try self.expect("\"");
        const start = self.at;
        const text = try self.digits("a signal number");
        const value = std.fmt.parseInt(u64, text, 10) catch {
            self.at = start;
            return self.fail("a signal number past 2^64 - 1");
        };
        try self.expect("\"");
        return value;
    }

    /// `"<coefficient>"`, at most 2^256 - 1 in decimal.
    fn coefficient(self: *Scanner) Error![]const u8 {
        try self.expect("\"");
        const start = self.at;
        const text = try self.digits("a coefficient");
        if (text.len > max_coefficient.len or (text.len == max_coefficient.len and std.mem.order(u8, text, max_coefficient) == .gt)) {
            self.at = start;
            return self.fail("a coefficient past 2^256 - 1");
        }
        try self.expect("\"");
        return text;
    }
};

/// Distinct coefficient texts to their uses, then to their table index once ranked.
const Coefficients = std.StringHashMapUnmanaged(u64);

/// Checks the whole log, counts each coefficient's uses and records each entry's line start.
fn scan(allocator: std.mem.Allocator, log: []const u8, diagnostic: *Diagnostic, coefficients: *Coefficients, starts: *std.ArrayList(u64)) Error!u64 {
    var scanner: Scanner = .{ .log = log, .diagnostic = diagnostic };
    try scanner.expect("{\n");
    scanner.line = 2;
    scanner.line_start = scanner.at;
    var max_key: u64 = 0;
    if (!scanner.skip("}")) while (true) {
        try starts.append(allocator, scanner.at);
        max_key = @max(max_key, try scanner.signal());
        try scanner.expect(" : {");
        if (!scanner.skip("}")) while (true) {
            _ = try scanner.signal();
            try scanner.expect(":");
            const found = try coefficients.getOrPut(allocator, try scanner.coefficient());
            if (!found.found_existing) found.value_ptr.* = 0;
            found.value_ptr.* += 1;
            if (scanner.skip(",")) continue;
            try scanner.expect("}");
            break;
        };
        if (scanner.skip(",\n")) {
            scanner.line += 1;
            scanner.line_start = scanner.at;
            continue;
        }
        if (scanner.peek() != '\n') return scanner.fail("expected `,\\n` or `\\n}`");
        scanner.at += 1;
        scanner.line += 1;
        scanner.line_start = scanner.at;
        try scanner.expect("}");
        break;
    };
    _ = scanner.skip("\n");
    if (scanner.at != log.len) return scanner.fail("expected the end of the log");
    return max_key;
}

/// The entry line at `start` without its separator.
fn lineAt(log: []const u8, start: usize) []const u8 {
    const end = std.mem.indexOfScalarPos(u8, log, start, '\n') orelse log.len;
    return if (log[end - 1] == ',') log[start .. end - 1] else log[start..end];
}

/// `"<digits>"` at `at` in an already scanned log: the value and the index past the closing quote.
fn numberAt(log: []const u8, at: usize) struct { u64, usize } {
    var value: u64 = 0;
    var index = at + 1;
    while (log[index] != '"') : (index += 1) value = value * 10 + (log[index] - '0');
    return .{ value, index + 1 };
}

/// Orders entries by key, then by line text so equal keys sort the same whatever the log's order.
fn Entries(comptime Packed: type) type {
    return struct {
        log: []const u8,
        shift: std.math.Log2Int(Packed),

        fn key(self: @This(), entry: Packed) u64 {
            return @intCast(entry >> self.shift);
        }

        fn start(self: @This(), entry: Packed) usize {
            return @intCast(entry & ((@as(Packed, 1) << self.shift) - 1));
        }

        fn lessText(self: @This(), left: Packed, right: Packed) bool {
            return std.mem.order(u8, lineAt(self.log, self.start(left)), lineAt(self.log, self.start(right))) == .lt;
        }

        /// Each entry as its key above its line start, sorted.
        /// `entries` may be `starts` itself.
        fn sort(self: @This(), entries: []Packed, starts: []const u64) void {
            for (entries, starts) |*entry, at| entry.* = (@as(Packed, numberAt(self.log, at)[0]) << self.shift) | at;
            std.sort.pdq(Packed, entries, {}, std.sort.asc(Packed));
            var run: usize = 0;
            while (run < entries.len) {
                var end = run + 1;
                while (end < entries.len and self.key(entries[end]) == self.key(entries[run])) end += 1;
                if (end - run > 1) std.sort.pdq(Packed, entries[run..end], self, lessText);
                run = end;
            }
        }

        fn emit(self: @This(), entries: []const Packed, coefficients: *const Coefficients, columns: *Columns) Writer.Error!void {
            try columns.count(entries.len);
            for (entries) |entry| {
                try columns.entry(self.key(entry));
                var at = self.start(entry);
                at = numberAt(self.log, at)[1] + " : {".len;
                while (self.log[at] != '}') {
                    const signal, at = numberAt(self.log, at);
                    const begin = at + ":\"".len;
                    const end = std.mem.indexOfScalarPos(u8, self.log, begin, '"').?;
                    try columns.term(signal, coefficients.get(self.log[begin..end]).?);
                    at = end + 1;
                    if (self.log[at] == ',') at += 1;
                }
                try columns.end();
            }
        }
    };
}

/// One zlib stream compressed into memory. Pinned: `compress` points at `out`.
const Deflated = struct {
    out: Writer.Allocating,
    window: []u8,
    compress: flate.Compress,

    fn init(self: *Deflated, allocator: std.mem.Allocator) error{OutOfMemory}!void {
        self.out = try .initCapacity(allocator, 1 << 16);
        errdefer self.out.deinit();
        self.window = try allocator.alloc(u8, flate.max_window_len);
        self.compress = flate.Compress.init(&self.out.writer, self.window, .zlib, level) catch return error.OutOfMemory;
    }

    fn deinit(self: *Deflated, allocator: std.mem.Allocator) void {
        allocator.free(self.window);
        self.out.deinit();
    }

    fn writer(self: *Deflated) *Writer {
        return &self.compress.writer;
    }
};

/// The five streams as they are written: the coefficient table, then the entries in file order. Pinned.
const Columns = struct {
    deflated: [streams]Deflated,
    ready: usize,
    /// The last entry's key, the last term's signal and the entry's term count so far.
    key: u64 = 0,
    signal: u64 = 0,
    length: u64 = 0,

    fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*Columns {
        const self = try allocator.create(Columns);
        self.* = .{ .deflated = undefined, .ready = 0 };
        errdefer self.destroy(allocator);
        while (self.ready < streams) : (self.ready += 1) try self.deflated[self.ready].init(allocator);
        return self;
    }

    fn destroy(self: *Columns, allocator: std.mem.Allocator) void {
        for (self.deflated[0..self.ready]) |*deflated| deflated.deinit(allocator);
        allocator.destroy(self);
    }

    fn stream(self: *Columns, which: Stream) *Writer {
        return self.deflated[@backingInt(which)].writer();
    }

    fn table(self: *Columns, ranked: []const Ranked) Writer.Error!void {
        const out = self.stream(.coefficients);
        try out.writeUleb128(ranked.len);
        for (ranked) |coefficient| {
            var bytes: [32]u8 = undefined;
            std.mem.writeInt(u256, &bytes, coefficient.value, .little);
            const length = (256 - @clz(coefficient.value) + 7) / 8;
            try out.writeByte(@intCast(length));
            try out.writeAll(bytes[0..length]);
        }
    }

    fn count(self: *Columns, entries: usize) Writer.Error!void {
        try self.stream(.keys).writeUleb128(entries);
    }

    fn entry(self: *Columns, key: u64) Writer.Error!void {
        try self.stream(.keys).writeUleb128(key - self.key);
        self.key = key;
        self.signal = key;
        self.length = 0;
    }

    /// A term of the current entry, its coefficient by table index.
    fn term(self: *Columns, signal: u64, index: u64) Writer.Error!void {
        const gap: i64 = @bitCast(signal -% self.signal);
        try self.stream(.signals).writeUleb128(@as(u64, @bitCast((gap << 1) ^ (gap >> 63))));
        self.signal = signal;
        try self.stream(.indexes).writeUleb128(index);
        self.length += 1;
    }

    fn end(self: *Columns) Writer.Error!void {
        try self.stream(.lengths).writeUleb128(self.length);
    }

    /// Ends the streams and writes the file: magic, version, stream lengths, streams.
    fn finish(self: *Columns, writer: *Writer) (error{OutOfMemory} || Writer.Error)!void {
        for (&self.deflated) |*deflated| {
            deflated.compress.finish() catch return error.OutOfMemory;
            deflated.out.writer.flush() catch return error.OutOfMemory;
        }
        try writer.writeAll(magic);
        try writer.writeByte(version);
        for (&self.deflated) |*deflated| try writer.writeUleb128(deflated.out.written().len);
        for (&self.deflated) |*deflated| try writer.writeAll(deflated.out.written());
    }
};

/// Ranks coefficients by use, most used first, ties by smaller value first.
const Ranked = struct {
    value: u256,
    uses: u64,
    /// The log's text of the value, for `pack`.
    text: []const u8 = "",

    fn less(_: void, left: Ranked, right: Ranked) bool {
        if (left.uses != right.uses) return left.uses > right.uses;
        return left.value < right.value;
    }
};

/// Writes the `.okcircomsub` form of `log`, a substitution log. The output depends only on the log's multiset of
/// lines, not on their order. On `error.InvalidLog` nothing has been written and `diagnostic` says where.
pub fn pack(allocator: std.mem.Allocator, log: []const u8, writer: *Writer, diagnostic: *Diagnostic) (Error || Writer.Error)!void {
    var coefficients: Coefficients = .empty;
    defer coefficients.deinit(allocator);
    var starts: std.ArrayList(u64) = .empty;
    defer starts.deinit(allocator);
    const max_key = try scan(allocator, log, diagnostic, &coefficients, &starts);

    const ranked = try allocator.alloc(Ranked, coefficients.count());
    defer allocator.free(ranked);
    var iterator = coefficients.iterator();
    for (ranked) |*slot| {
        const found = iterator.next().?;
        slot.* = .{ .value = std.fmt.parseInt(u256, found.key_ptr.*, 10) catch unreachable, .uses = found.value_ptr.*, .text = found.key_ptr.* };
    }
    std.sort.pdq(Ranked, ranked, {}, Ranked.less);
    for (ranked, 0..) |coefficient, index| coefficients.getPtr(coefficient.text).?.* = index;

    const columns = try Columns.create(allocator);
    defer columns.destroy(allocator);
    compress(allocator, log, max_key, starts.items, ranked, &coefficients, columns) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    try columns.finish(writer);
}

fn compress(allocator: std.mem.Allocator, log: []const u8, max_key: u64, starts: []u64, ranked: []const Ranked, coefficients: *const Coefficients, columns: *Columns) (error{OutOfMemory} || Writer.Error)!void {
    try columns.table(ranked);
    // Key and line start share one integer, a u64 when they fit.
    const start_bits = 64 - @clz(@as(u64, log.len));
    const key_bits = 64 - @clz(max_key);
    if (start_bits + key_bits <= 64) {
        try sortAndEmit(u64, allocator, log, start_bits, starts, coefficients, columns);
    } else {
        try sortAndEmit(u128, allocator, log, start_bits, starts, coefficients, columns);
    }
}

fn sortAndEmit(comptime Packed: type, allocator: std.mem.Allocator, log: []const u8, start_bits: u32, starts: []u64, coefficients: *const Coefficients, columns: *Columns) (error{OutOfMemory} || Writer.Error)!void {
    const order: Entries(Packed) = .{ .log = log, .shift = @intCast(start_bits) };
    // A u64 entry takes its line start's place.
    const entries = if (Packed == u64) starts else try allocator.alloc(Packed, starts.len);
    defer if (Packed != u64) allocator.free(entries);
    order.sort(entries, starts);
    try order.emit(entries, coefficients, columns);
}

/// A term of an entry as `packEntries` reads it.
pub const Term = struct { signal: u64, coefficient: u256 };

/// Writes the `.okcircomsub` form of a log held as entries: the bytes `pack` writes for the log they print as,
/// without that text. `log` has `len()`, `key(index)` and `terms(index, allocator, list)`, which replaces the
/// list's items with the entry's terms in ascending signal order, each signal once, and may fail.
pub fn packEntries(allocator: std.mem.Allocator, log: anytype, writer: *Writer) !void {
    var terms: std.ArrayList(Term) = .empty;
    defer terms.deinit(allocator);
    var uses: std.AutoHashMapUnmanaged(u256, u64) = .empty;
    defer uses.deinit(allocator);
    var max_key: u64 = 0;
    for (0..log.len()) |index| {
        max_key = @max(max_key, log.key(index));
        try log.terms(index, allocator, &terms);
        for (terms.items) |item| {
            const found = try uses.getOrPut(allocator, item.coefficient);
            if (!found.found_existing) found.value_ptr.* = 0;
            found.value_ptr.* += 1;
        }
    }

    const ranked = try allocator.alloc(Ranked, uses.count());
    defer allocator.free(ranked);
    var iterator = uses.iterator();
    for (ranked) |*slot| {
        const found = iterator.next().?;
        slot.* = .{ .value = found.key_ptr.*, .uses = found.value_ptr.* };
    }
    std.sort.pdq(Ranked, ranked, {}, Ranked.less);
    for (ranked, 0..) |coefficient, index| uses.getPtr(coefficient.value).?.* = index;

    const columns = try Columns.create(allocator);
    defer columns.destroy(allocator);
    try columns.table(ranked);
    // Key and entry index share one integer, a u64 when they fit.
    const index_bits = 64 - @clz(@as(u64, log.len()));
    if (index_bits + (64 - @clz(max_key)) <= 64) {
        try emitEntries(u64, allocator, log, index_bits, &uses, &terms, columns);
    } else {
        try emitEntries(u128, allocator, log, index_bits, &uses, &terms, columns);
    }
    try columns.finish(writer);
}

/// `packEntries`'s entries in `pack`'s order: by key, then by line text.
fn emitEntries(comptime Packed: type, allocator: std.mem.Allocator, log: anytype, index_bits: u32, indexes: *const std.AutoHashMapUnmanaged(u256, u64), terms: *std.ArrayList(Term), columns: *Columns) !void {
    const shift: std.math.Log2Int(Packed) = @intCast(index_bits);
    const entries = try allocator.alloc(Packed, log.len());
    defer allocator.free(entries);
    for (entries, 0..) |*entry, index| entry.* = (@as(Packed, log.key(index)) << shift) | index;
    std.sort.pdq(Packed, entries, {}, std.sort.asc(Packed));
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(allocator);
    var ties: std.ArrayList(Tie) = .empty;
    defer ties.deinit(allocator);
    var run: usize = 0;
    while (run < entries.len) {
        var end = run + 1;
        while (end < entries.len and entries[end] >> shift == entries[run] >> shift) end += 1;
        if (end - run > 1) {
            // Equal keys: each entry's line text after the key, as the log prints it, decides.
            lines.clearRetainingCapacity();
            ties.clearRetainingCapacity();
            for (entries[run..end]) |entry| {
                const begin = lines.items.len;
                try log.terms(@intCast(entry & ((@as(Packed, 1) << shift) - 1)), allocator, terms);
                try lines.append(allocator, '{');
                for (terms.items, 0..) |item, at| try lines.print(allocator, "{s}\"{d}\":\"{d}\"", .{ if (at == 0) "" else ",", item.signal, item.coefficient });
                try lines.append(allocator, '}');
                try ties.append(allocator, .{ .entry = entry, .begin = begin, .end = lines.items.len });
            }
            std.sort.pdq(Tie, ties.items, lines.items, Tie.less);
            for (entries[run..end], ties.items) |*entry, tie| entry.* = @intCast(tie.entry);
        }
        run = end;
    }

    try columns.count(entries.len);
    for (entries) |entry| {
        const index: usize = @intCast(entry & ((@as(Packed, 1) << shift) - 1));
        try columns.entry(log.key(index));
        try log.terms(index, allocator, terms);
        for (terms.items) |item| try columns.term(item.signal, indexes.get(item.coefficient).?);
        try columns.end();
    }
}

/// An entry among others of its key, with its line text in a shared buffer.
const Tie = struct {
    entry: u128,
    begin: usize,
    end: usize,

    fn less(text: []const u8, left: Tie, right: Tie) bool {
        return std.mem.order(u8, text[left.begin..left.end], text[right.begin..right.end]) == .lt;
    }
};

/// One zlib stream of the file, inflated as it is read. Pinned: `decompress` points at `input`.
const Inflated = struct {
    input: std.Io.Reader,
    window: []u8,
    decompress: flate.Decompress,
    stream: Stream,

    fn init(self: *Inflated, allocator: std.mem.Allocator, stream: Stream, bytes: []const u8) error{OutOfMemory}!void {
        self.input = .fixed(bytes);
        self.window = try allocator.alloc(u8, flate.max_window_len);
        self.decompress = .init(&self.input, .zlib, self.window);
        self.stream = stream;
    }

    fn fail(self: *Inflated, diagnostic: *Diagnostic, message: []const u8) Error {
        diagnostic.* = .{ .stream = self.stream, .message = message };
        return error.InvalidFormat;
    }

    fn byte(self: *Inflated, diagnostic: *Diagnostic) Error!u8 {
        return self.decompress.reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => self.fail(diagnostic, "ends early"),
            error.ReadFailed => self.corrupt(diagnostic),
        };
    }

    fn corrupt(self: *Inflated, diagnostic: *Diagnostic) Error {
        return self.fail(diagnostic, if (self.decompress.err) |cause| switch (cause) {
            error.WrongZlibChecksum => "fails its checksum",
            error.EndOfStream => "is truncated",
            else => "is not a valid zlib stream",
        } else "is not a valid zlib stream");
    }

    /// Unsigned LEB128 in its shortest form, at most 2^64 - 1.
    fn varint(self: *Inflated, diagnostic: *Diagnostic) Error!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const next = try self.byte(diagnostic);
            const bits: u64 = next & 0x7f;
            if (shift == 63 and bits > 1) return self.fail(diagnostic, "holds a number past 2^64 - 1");
            value |= bits << @intCast(shift);
            if (next & 0x80 == 0) {
                if (next == 0 and shift > 0) return self.fail(diagnostic, "holds a number not in its shortest form");
                return value;
            }
            shift += 7;
            if (shift > 63) return self.fail(diagnostic, "holds a number past 2^64 - 1");
        }
    }

    /// The stream ends here, its checksum holds and its bytes are used up.
    fn finish(self: *Inflated, diagnostic: *Diagnostic) Error!void {
        if (self.decompress.reader.takeByte()) |_| {
            return self.fail(diagnostic, "has data after its last value");
        } else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return self.corrupt(diagnostic),
        }
        if (self.input.bufferedLen() != 0) return self.fail(diagnostic, "has bytes after its zlib stream");
    }
};

/// `value` in decimal.
fn writeNumber(writer: *Writer, value: u64) Writer.Error!void {
    var buffer: [20]u8 = undefined;
    var at: usize = buffer.len;
    var rest = value;
    while (true) {
        at -= 1;
        buffer[at] = @intCast('0' + rest % 10);
        rest /= 10;
        if (rest == 0) break;
    }
    try writer.writeAll(buffer[at..]);
}

/// Writes the substitution log `file`, a `.okcircomsub`, stands for: Circom's layout with the entries sorted by
/// signal. On an error, `diagnostic` says what is wrong; the log written so far is incomplete.
pub fn unpack(allocator: std.mem.Allocator, file: []const u8, writer: *Writer, diagnostic: *Diagnostic) (Error || Writer.Error)!void {
    if (file.len < magic.len + 1 or !std.mem.eql(u8, file[0..magic.len], magic)) {
        diagnostic.* = .{ .message = "not a .okcircomsub file" };
        return error.InvalidFormat;
    }
    if (file[magic.len] != version) {
        diagnostic.* = .{ .message = "an unknown .okcircomsub version" };
        return error.UnsupportedVersion;
    }
    var header: std.Io.Reader = .fixed(file[magic.len + 1 ..]);
    var lengths: [streams]usize = undefined;
    for (&lengths) |*length| {
        const value = header.takeLeb128(u64) catch {
            diagnostic.* = .{ .message = "a truncated header" };
            return error.InvalidFormat;
        };
        length.* = std.math.cast(usize, value) orelse header.bufferedLen() + 1;
    }
    var offset = file.len - header.bufferedLen();
    var total: usize = 0;
    for (lengths) |length| total +|= length;
    if (total != header.bufferedLen()) {
        diagnostic.* = .{ .message = if (total > header.bufferedLen()) "truncated" else "has bytes after its last stream" };
        return error.InvalidFormat;
    }

    const inflated = try allocator.create([streams]Inflated);
    defer allocator.destroy(inflated);
    var ready: usize = 0;
    defer for (inflated[0..ready]) |*stream| allocator.free(stream.window);
    while (ready < streams) : (ready += 1) {
        try inflated[ready].init(allocator, @fromBackingInt(@as(u3, @intCast(ready))), file[offset..][0..lengths[ready]]);
        offset += lengths[ready];
    }
    const table, const keys, const counts, const signals, const indexes = .{ &inflated[0], &inflated[1], &inflated[2], &inflated[3], &inflated[4] };

    // Each coefficient's decimal text, printed once.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(allocator);
    const count = try table.varint(diagnostic);
    for (0..count) |_| {
        const length = try table.byte(diagnostic);
        if (length > 32) return table.fail(diagnostic, "holds a coefficient wider than 32 bytes");
        var bytes: [32]u8 = @splat(0);
        for (bytes[0..length]) |*slot| slot.* = try table.byte(diagnostic);
        if (length > 0 and bytes[length - 1] == 0) return table.fail(diagnostic, "holds a coefficient with a trailing zero byte");
        try text.print(allocator, "{d}", .{std.mem.readInt(u256, &bytes, .little)});
        try ends.append(allocator, text.items.len);
    }
    try table.finish(diagnostic);

    const entries = try keys.varint(diagnostic);
    try writer.writeAll("{\n");
    var key: u64 = 0;
    for (0..entries) |entry| {
        key = std.math.add(u64, key, try keys.varint(diagnostic)) catch return keys.fail(diagnostic, "holds a key past 2^64 - 1");
        if (entry > 0) try writer.writeAll(",\n");
        try writer.writeByte('"');
        try writeNumber(writer, key);
        try writer.writeAll("\" : {");
        var last = key;
        for (0..try counts.varint(diagnostic)) |term| {
            const zigzag = try signals.varint(diagnostic);
            last +%= (zigzag >> 1) ^ (0 -% (zigzag & 1));
            const index = try indexes.varint(diagnostic);
            if (index >= ends.items.len) return indexes.fail(diagnostic, "holds an index past the coefficient table");
            const at: usize = @intCast(index);
            try writer.writeAll(if (term == 0) "\"" else ",\"");
            try writeNumber(writer, last);
            try writer.writeAll("\":\"");
            try writer.writeAll(text.items[if (at == 0) 0 else ends.items[at - 1]..ends.items[at]]);
            try writer.writeByte('"');
        }
        try writer.writeByte('}');
    }
    try writer.writeAll(if (entries == 0) "}" else "\n}");
    for (inflated) |*stream| try stream.finish(diagnostic);
}

fn packedLog(log: []const u8) ![]u8 {
    var out: Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    var diagnostic: Diagnostic = .{};
    try pack(std.testing.allocator, log, &out.writer, &diagnostic);
    return out.toOwnedSlice();
}

fn unpacked(bytes: []const u8) ![]u8 {
    var out: Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    var diagnostic: Diagnostic = .{};
    try unpack(std.testing.allocator, bytes, &out.writer, &diagnostic);
    return out.toOwnedSlice();
}

const sample = "{\n\"40\" : {\"0\":\"5\",\"12\":\"3\"},\n\"7\" : {},\n\"224\" : {},\n\"10\" : {\"2\":\"1\",\"13\":\"21888242871839275222246405745257275088548364400416034343698204186575808495616\"},\n\"224\" : {}\n}";

test "a log unpacks sorted by signal, duplicates kept, in Circom's layout" {
    const bytes = try packedLog(sample);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(magic, bytes[0..magic.len]);
    const text = try unpacked(bytes);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\n\"7\" : {},\n\"10\" : {\"2\":\"1\",\"13\":\"21888242871839275222246405745257275088548364400416034343698204186575808495616\"},\n\"40\" : {\"0\":\"5\",\"12\":\"3\"},\n\"224\" : {},\n\"224\" : {}\n}", text);
    // The unpacked log packs to the same bytes.
    const again = try packedLog(text);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
}

test "an empty log is Circom's `{\\n}`, with or without a final newline" {
    const bytes = try packedLog("{\n}");
    defer std.testing.allocator.free(bytes);
    const text = try unpacked(bytes);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\n}", text);
    const newline = try packedLog("{\n}\n");
    defer std.testing.allocator.free(newline);
    try std.testing.expectEqualSlices(u8, bytes, newline);
}

test "the coefficient table ranks by use, then by value" {
    const log = "{\n\"9\" : {\"1\":\"7\",\"2\":\"300\",\"3\":\"7\",\"4\":\"0\",\"5\":\"20\",\"6\":\"300\"}\n}";
    const bytes = try packedLog(log);
    defer std.testing.allocator.free(bytes);
    var header: std.Io.Reader = .fixed(bytes[magic.len + 1 ..]);
    const table_length = try header.takeLeb128(u64);
    for (0..streams - 1) |_| _ = try header.takeLeb128(u64);
    var input: std.Io.Reader = .fixed(header.buffered()[0..@intCast(table_length)]);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&input, .zlib, &window);
    const table = try decompress.reader.allocRemaining(std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(table);
    // 7 and 300 twice (smaller first), then 0 and 20 once; 300 is two bytes little endian, 0 is empty.
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 7, 2, 0x2c, 0x01, 0, 1, 20 }, table);
}

test "malformed logs are rejected with their line and column" {
    const cases = [_]struct { []const u8, u64, u64 }{
        .{ "", 1, 1 },
        .{ "{\n", 2, 1 },
        .{ "{\n\"1\" : {}", 2, 9 },
        .{ "{\n\"1\" : {},\n}", 3, 1 },
        .{ "{\n\"01\" : {}\n}", 2, 2 },
        .{ "{\n\"1\" : {\"2\":\"03\"}\n}", 2, 13 },
        .{ "{\n\"1\": {}\n}", 2, 4 },
        .{ "{\n\"1\" : {\"2\":3}\n}", 2, 12 },
        .{ "{\n\"18446744073709551616\" : {}\n}", 2, 2 },
        .{ "{\n\"1\" : {\"2\":\"115792089237316195423570985008687907853269984665640564039457584007913129639936\"}\n}", 2, 13 },
        .{ "{\n\"1\" : {}\n}\n\n", 3, 3 },
        .{ "{\n\"1\" : {\"2\":\"1\",}\n}", 2, 16 },
    };
    for (cases) |case| {
        const log, const line, const column = case;
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidLog, pack(std.testing.allocator, log, &out.writer, &diagnostic));
        try std.testing.expectEqual(line, diagnostic.line);
        try std.testing.expectEqual(column, diagnostic.column);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
    }
    // 2^256 - 1 and 2^64 - 1 are the largest accepted.
    const widest = try packedLog("{\n\"18446744073709551615\" : {\"18446744073709551615\":\"" ++ max_coefficient ++ "\",\"0\":\"0\"}\n}");
    defer std.testing.allocator.free(widest);
    const text = try unpacked(widest);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\n\"18446744073709551615\" : {\"18446744073709551615\":\"" ++ max_coefficient ++ "\",\"0\":\"0\"}\n}", text);
}

test "every truncation and every single byte change of a file is rejected or decodes to a valid log" {
    const bytes = try packedLog(sample);
    defer std.testing.allocator.free(bytes);
    for (0..bytes.len) |length| {
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var diagnostic: Diagnostic = .{};
        try std.testing.expect(std.meta.isError(unpack(std.testing.allocator, bytes[0..length], &out.writer, &diagnostic)));
        try std.testing.expect(diagnostic.message.len > 0);
    }
    const changed = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(changed);
    var random: std.Random.DefaultPrng = .init(1);
    for (0..changed.len) |at| for (0..8) |_| {
        @memcpy(changed, bytes);
        changed[at] ^= random.random().intRangeAtMost(u8, 1, 255);
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var diagnostic: Diagnostic = .{};
        if (unpack(std.testing.allocator, changed, &out.writer, &diagnostic)) {
            // Whatever decodes is a log that packs back to a file.
            const again = try packedLog(out.written());
            std.testing.allocator.free(again);
        } else |err| {
            try std.testing.expect(err != error.OutOfMemory);
            try std.testing.expect(diagnostic.message.len > 0);
        }
    };
}

test "a mutated or truncated log packs to its own lines or is rejected" {
    const alphabet = "{}\":, \n0123456789a";
    var random: std.Random.DefaultPrng = .init(3);
    const rng = random.random();
    const changed = try std.testing.allocator.dupe(u8, sample);
    defer std.testing.allocator.free(changed);
    for (0..4000) |_| {
        @memcpy(changed, sample);
        for (0..rng.uintAtMost(usize, 3)) |_| changed[rng.uintLessThan(usize, changed.len)] = alphabet[rng.uintLessThan(usize, alphabet.len)];
        const log = if (rng.boolean()) changed else changed[0..rng.uintAtMost(usize, changed.len)];
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var diagnostic: Diagnostic = .{};
        if (pack(std.testing.allocator, log, &out.writer, &diagnostic)) {
            const text = try unpacked(out.written());
            defer std.testing.allocator.free(text);
            try expectSameLines(std.mem.trimEnd(u8, log, "\n"), text);
        } else |err| {
            try std.testing.expectEqual(error.InvalidLog, err);
            try std.testing.expect(diagnostic.line > 0 and diagnostic.message.len > 0);
        }
    }
}

test "random logs round trip whatever their entry order" {
    var random: std.Random.DefaultPrng = .init(7);
    const rng = random.random();
    for (0..40) |_| {
        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |line| std.testing.allocator.free(line);
            lines.deinit(std.testing.allocator);
        }
        for (0..rng.uintAtMost(usize, 30)) |_| {
            var line: Writer.Allocating = .init(std.testing.allocator);
            defer line.deinit();
            try line.writer.print("\"{d}\" : {{", .{rng.uintAtMost(u64, if (rng.boolean()) 50 else std.math.maxInt(u64))});
            for (0..rng.uintAtMost(usize, 5)) |term| {
                const value: u256 = switch (rng.uintLessThan(u8, 3)) {
                    0 => rng.uintAtMost(u8, 3),
                    1 => rng.int(u256),
                    else => rng.int(u64),
                };
                try line.writer.print("{s}\"{d}\":\"{d}\"", .{ if (term == 0) "" else ",", rng.uintAtMost(u64, if (rng.boolean()) 100 else std.math.maxInt(u64)), value });
            }
            try line.writer.writeByte('}');
            try lines.append(std.testing.allocator, try line.toOwnedSlice());
            // Some repeated lines, as Circom logs a signal twice.
            if (rng.uintLessThan(u8, 5) == 0) try lines.append(std.testing.allocator, try std.testing.allocator.dupe(u8, lines.getLast()));
        }
        var first: ?[]u8 = null;
        defer if (first) |bytes| std.testing.allocator.free(bytes);
        for (0..3) |_| {
            rng.shuffle([]u8, lines.items);
            const log = try joinLog(lines.items);
            defer std.testing.allocator.free(log);
            const bytes = try packedLog(log);
            const text = unpacked(bytes) catch |err| {
                std.testing.allocator.free(bytes);
                return err;
            };
            defer std.testing.allocator.free(text);
            try expectSameLines(log, text);
            if (first) |earlier| {
                defer std.testing.allocator.free(bytes);
                try std.testing.expectEqualSlices(u8, earlier, bytes);
            } else first = bytes;
        }
    }
}

/// Entries for `packEntries`, each its key and terms.
const TestLog = struct {
    keys: []const u64,
    terms_of: []const []const Term,

    fn len(self: TestLog) usize {
        return self.keys.len;
    }

    fn key(self: TestLog, index: usize) u64 {
        return self.keys[index];
    }

    fn terms(self: TestLog, index: usize, allocator: std.mem.Allocator, list: *std.ArrayList(Term)) !void {
        list.clearRetainingCapacity();
        try list.appendSlice(allocator, self.terms_of[index]);
    }
};

fn lessTerm(_: void, left: Term, right: Term) bool {
    return left.signal < right.signal;
}

test "entries pack to the bytes of the log they print as" {
    var random: std.Random.DefaultPrng = .init(11);
    const rng = random.random();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..60) |round| {
        var keys: std.ArrayList(u64) = .empty;
        var terms: std.ArrayList([]const Term) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        for (0..if (round == 0) 0 else rng.uintAtMost(usize, 40)) |_| {
            // Small keys often, so some repeat with other terms.
            const key = rng.uintAtMost(u64, if (rng.boolean()) 8 else std.math.maxInt(u64));
            var signals: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
            for (0..rng.uintAtMost(usize, 5)) |_| try signals.put(arena, rng.uintAtMost(u64, if (rng.boolean()) 100 else std.math.maxInt(u64)), {});
            const entry = try arena.alloc(Term, signals.count());
            for (entry, signals.keys()) |*term, signal| term.* = .{ .signal = signal, .coefficient = switch (rng.uintLessThan(u8, 3)) {
                0 => rng.uintAtMost(u8, 3),
                1 => rng.int(u256),
                else => rng.int(u64),
            } };
            std.sort.pdq(Term, entry, {}, lessTerm);
            var line: Writer.Allocating = .init(arena);
            try line.writer.print("\"{d}\" : {{", .{key});
            for (entry, 0..) |term, at| try line.writer.print("{s}\"{d}\":\"{d}\"", .{ if (at == 0) "" else ",", term.signal, term.coefficient });
            try line.writer.writeByte('}');
            // Some repeated entries, as Circom logs a signal twice.
            for (0..if (rng.uintLessThan(u8, 5) == 0) 2 else 1) |_| {
                try keys.append(arena, key);
                try terms.append(arena, entry);
                try lines.append(arena, line.written());
            }
        }
        const log = try joinLog(lines.items);
        defer std.testing.allocator.free(log);
        const expected = try packedLog(log);
        defer std.testing.allocator.free(expected);
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try packEntries(std.testing.allocator, TestLog{ .keys = keys.items, .terms_of = terms.items }, &out.writer);
        try std.testing.expectEqualSlices(u8, expected, out.written());
    }
}

fn joinLog(lines: []const []const u8) ![]u8 {
    var log: Writer.Allocating = .init(std.testing.allocator);
    errdefer log.deinit();
    try log.writer.writeAll("{\n");
    for (lines, 0..) |line, index| try log.writer.print("{s}{s}", .{ if (index == 0) "" else ",\n", line });
    try log.writer.writeAll(if (lines.len == 0) "}" else "\n}");
    return log.toOwnedSlice();
}

/// The two logs hold the same lines, separators aside, in any order.
fn expectSameLines(left: []const u8, right: []const u8) !void {
    var sides: [2]std.ArrayList([]const u8) = .{ .empty, .empty };
    defer for (&sides) |*side| side.deinit(std.testing.allocator);
    for ([_][]const u8{ left, right }, &sides) |log, *side| {
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| try side.append(std.testing.allocator, std.mem.trimEnd(u8, line, ","));
        std.sort.pdq([]const u8, side.items, {}, lessString);
    }
    try std.testing.expectEqual(sides[0].items.len, sides[1].items.len);
    for (sides[0].items, sides[1].items) |a, b| try std.testing.expectEqualStrings(a, b);
}

fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}
