//! Witness state and the checked signal, component and arithmetic steps generated code calls. Every
//! check and its order follow the okcircom witness interpreter, so a failing run reports the same fault.
const std = @import("std");
const field = @import("field.zig").Active;
const circuit = @import("circuit.zig");

pub const Fe = field.Fe;

/// Fault reasons, named as the interpreter's (`witness_runtime.Reason`).
pub const Reason = enum {
    uninitialized_signal,
    signal_reassigned,
    signal_unassigned,
    index_out_of_range,
    component_not_created,
    component_recreated,
    component_rerun,
    input_counter,
    assert_failed,
    constraint_failed,
    division_by_zero,
    missing_return,
    log_failed,
    depth_limit,
};

pub const Span = struct { source: u32, start: u32, end: u32 };

/// A fault position: the plan block and instruction, the function holding it and its span.
pub const Site = struct { function: ?u32, block: u32, instruction: u32, span: ?Span };

/// Decodes `circuit.sites`: six words per site, `maxInt(u32)` for an absent function or span.
pub fn siteAt(site: u32) Site {
    var words: [6]u32 = undefined;
    for (&words, 0..) |*word, position| word.* = circuit.sites.get(site, @intCast(position));
    const absent = std.math.maxInt(u32);
    return .{
        .function = if (words[0] == absent) null else words[0],
        .block = words[1],
        .instruction = words[2],
        .span = if (words[3] == absent) null else .{ .source = words[3], .start = words[4], .end = words[5] },
    };
}

/// A table of `rows` rows of `width` words in periodic segments, as okcircom packs it: segment `k`
/// covers rows from `starts[k]` to the next start, and its row `j` (counted from the start) is template
/// row `j % periods[k]` plus `j / periods[k]` times the segment's step, word by word with wrapping. The
/// templates and then the step start at `data[offsets[k]]`.
pub const Packed = struct {
    width: u32,
    rows: u32,
    starts: []const u32,
    periods: []const u32,
    offsets: []const u32,
    data: []const u32,

    pub fn get(self: *const Packed, row: u32, word: u32) u32 {
        var low: usize = 0;
        var high: usize = self.starts.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (self.starts[middle] <= row) low = middle else high = middle;
        }
        return self.at(low, row, word);
    }

    fn at(self: *const Packed, segment: usize, row: u32, word: u32) u32 {
        const j = row - self.starts[segment];
        const period = self.periods[segment];
        const offset = self.offsets[segment];
        const template = self.data[offset + (j % period) * self.width + word];
        const step = self.data[offset + period * self.width + word];
        return template +% (j / period) *% step;
    }

    /// The first word of every row, in order.
    pub fn iterator(self: *const Packed) Iterator {
        return .{ .table = self };
    }

    pub const Iterator = struct {
        table: *const Packed,
        segment: usize = 0,
        row: u32 = 0,

        pub fn next(self: *Iterator) ?u32 {
            const table = self.table;
            if (self.row >= table.rows) return null;
            while (self.segment + 1 < table.starts.len and table.starts[self.segment + 1] <= self.row) self.segment += 1;
            defer self.row += 1;
            return table.at(self.segment, self.row, 0);
        }
    };
};

/// Where a run stopped. Unset fields do not apply; `signal` is an original signal ID.
pub const Fault = struct {
    reason: Reason,
    span: ?Span = null,
    instance: ?u32 = null,
    function: ?u32 = null,
    block: ?u32 = null,
    instruction: ?u32 = null,
    signal: ?u32 = null,

    /// One line: `reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`,
    /// unset fields as `-`.
    pub fn format(self: *const Fault, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("reason={t}", .{self.reason});
        inline for (.{ "instance", "function", "block", "instruction", "signal" }) |name| {
            if (@field(self, name)) |value| try writer.print(" " ++ name ++ "={d}", .{value}) else try writer.writeAll(" " ++ name ++ "=-");
        }
        if (self.span) |span| try writer.print(" span={d}:{d}-{d}", .{ span.source, span.start, span.end }) else try writer.writeAll(" span=-");
    }
};

pub const Error = error{Fault};

/// The frame of function code, which belongs to no instance.
pub const none: u32 = std.math.maxInt(u32);

pub const Input = struct { name: []const u8, label: u64, signal: u32, cell: u32, public: bool };

pub const LogArgument = union(enum) { value: Fe, text: []const u8 };

/// Storage preallocated for one run; nothing allocates while it runs.
pub const State = struct {
    signals: []Fe,
    assigned: []bool,
    created: []bool,
    ran: []bool,
    remaining: []u32,
    /// Registers and locals of the chunked bodies.
    frames: []Fe,
    constraint_checks: bool,
    /// Faults a read before any store, a second store and (in `calculate`) a signal never assigned,
    /// where the reference reads zero, overwrites and leaves zero.
    strict: bool,
    log: ?*std.Io.Writer,
    fault: Fault = .{ .reason = .uninitialized_signal },
    /// Running component bodies and function calls, the interpreter's live frames.
    depth: u32 = 0,
};

/// The interpreter's `Limits.max_depth`.
pub const max_depth: u32 = 1 << 16;

/// A function call's frame, failing as the interpreter does past `max_depth` live frames.
pub fn enter(s: *State, frame: u32, site: u32) Error!void {
    if (s.depth >= max_depth) return fail(s, .depth_limit, frame, site, false, null);
    s.depth += 1;
}

/// Records a fault at `site` of `frame` (an instance, or `none` in function code).
pub noinline fn fail(s: *State, reason: Reason, frame: u32, site: u32, spanned: bool, cell: ?u32) Error {
    const at = siteAt(site);
    s.fault = .{
        .reason = reason,
        .span = if (spanned) at.span else null,
        .instance = if (frame == none) null else frame,
        .function = at.function,
        .block = at.block,
        .instruction = at.instruction,
        .signal = if (cell) |c| circuit.original.get(c, 0) else null,
    };
    return error.Fault;
}

pub fn index(s: *State, value: Fe, extent: u32, frame: u32, site: u32) Error!u32 {
    return field.index(value, extent) orelse fail(s, .index_out_of_range, frame, site, true, null);
}

/// The instance bound at `children[entry]`, which must have been created.
pub fn child(s: *State, entry: u32, frame: u32, site: u32) Error!u32 {
    const instance = circuit.children[entry];
    if (!s.created[instance]) return fail(s, .component_not_created, frame, site, true, null);
    return instance;
}

/// The instance bound at `children[entry]`, created or not: circom creates a component at its
/// declaration, so a load before `c = T()` reads the current values.
pub fn bound(entry: u32) u32 {
    return circuit.children[entry];
}

pub fn base(instance: u32) u32 {
    return circuit.bases[instance];
}

pub fn load(s: *State, cell: u32, frame: u32, site: u32) Error!Fe {
    if (s.strict and !s.assigned[cell]) return fail(s, .uninitialized_signal, frame, site, true, cell);
    return s.signals[cell];
}

pub fn store(s: *State, cell: u32, value: Fe, frame: u32, site: u32) Error!void {
    if (s.strict and s.assigned[cell]) return fail(s, .signal_reassigned, frame, site, true, cell);
    s.signals[cell] = value;
    s.assigned[cell] = true;
}

pub const Trigger = enum { unknown, last, not_last };

/// Stores a child input and steps its counter; true when the child must run now.
pub fn storeInput(s: *State, instance: u32, cell: u32, value: Fe, comptime trigger: Trigger, frame: u32, site: u32) Error!bool {
    try store(s, cell, value, frame, site);
    if (s.ran[instance] or s.remaining[instance] == 0) return fail(s, .input_counter, frame, site, true, cell);
    s.remaining[instance] -= 1;
    switch (trigger) {
        .not_last => {
            if (s.remaining[instance] == 0) return fail(s, .input_counter, frame, site, true, cell);
            return false;
        },
        .last => {
            if (s.remaining[instance] != 0) return fail(s, .input_counter, frame, site, true, cell);
            return true;
        },
        .unknown => return s.remaining[instance] == 0,
    }
}

/// Marks `instance` created; true when it has no inputs and must run now.
pub fn create(s: *State, instance: u32, inputs: u32, frame: u32, site: u32) Error!bool {
    if (s.created[instance]) return fail(s, .component_recreated, frame, site, true, null);
    s.created[instance] = true;
    s.remaining[instance] = inputs;
    return inputs == 0;
}

/// Marks `instance` run; the caller then calls its body.
pub fn run(s: *State, instance: u32, frame: u32, site: u32) Error!void {
    if (s.ran[instance]) return fail(s, .component_rerun, frame, site, false, null);
    s.ran[instance] = true;
}

/// `bound`, then `load` at `offset` in it.
pub noinline fn loadChild(s: *State, entry: u32, offset: u32, frame: u32, site: u32) Error!Fe {
    const instance = bound(entry);
    return load(s, base(instance) + offset, frame, site);
}

/// `child`, then `storeInput` at `offset` in it; returns the child, marked run, when it must run now.
pub noinline fn storeChild(s: *State, entry: u32, offset: u32, value: Fe, comptime trigger: Trigger, frame: u32, site: u32) Error!?u32 {
    const instance = try child(s, entry, frame, site);
    if (!try storeInput(s, instance, base(instance) + offset, value, trigger, frame, site)) return null;
    try run(s, instance, frame, site);
    return instance;
}

/// `create` for the child at `children[entry]`; returns it, marked run, when it must run now.
pub noinline fn createChild(s: *State, entry: u32, inputs: u32, frame: u32, site: u32) Error!?u32 {
    const instance = circuit.children[entry];
    if (!try create(s, instance, inputs, frame, site)) return null;
    try run(s, instance, frame, site);
    return instance;
}

pub fn arith(s: *State, result: field.Error!Fe, frame: u32, site: u32) Error!Fe {
    return result catch fail(s, .division_by_zero, frame, site, true, null);
}

pub fn constraint(s: *State, left: Fe, right: Fe, frame: u32, site: u32) Error!void {
    if (s.constraint_checks and left != right) return fail(s, .constraint_failed, frame, site, true, null);
}

pub fn assert(s: *State, condition: Fe, frame: u32, site: u32) Error!void {
    if (condition == 0) return fail(s, .assert_failed, frame, site, true, null);
}

/// The interpreter reports the last instruction it ran here; this names only the function.
pub fn missingReturn(s: *State, site: u32) Error {
    s.fault = .{ .reason = .missing_return, .function = siteAt(site).function };
    return error.Fault;
}

/// The reference's `log` as its witness_calculator.js prints it: values in decimal, text through
/// `logText`, an item preceded by one space when the line so far is not empty, then a newline.
pub fn log(s: *State, arguments: []const LogArgument, frame: u32, site: u32) Error!void {
    const out = s.log orelse return;
    write(out, arguments) catch return fail(s, .log_failed, frame, site, false, null);
}

fn write(out: *std.Io.Writer, arguments: []const LogArgument) std.Io.Writer.Error!void {
    var line: Line = .{ .out = out };
    for (arguments) |argument| switch (argument) {
        .value => |value| {
            var digits: [80]u8 = undefined;
            try line.item(std.fmt.bufPrint(&digits, "{d}", .{field.fromMont(value)}) catch unreachable);
        },
        .text => |bytes| try logText(&line, bytes),
    };
    try out.writeByte('\n');
}

/// One `log` line being written. `empty` is whether the reference's buffered line is still "".
const Line = struct {
    out: *std.Io.Writer,
    empty: bool = true,

    /// Appends one item of decoded bytes, each byte printed as the UTF-8 of the code point it is in
    /// the JS string (`String.fromCharCode` per byte). An item that is exactly a newline ends the line.
    fn item(self: *Line, bytes: []const u8) std.Io.Writer.Error!void {
        if (std.mem.eql(u8, bytes, "\n")) {
            try self.out.writeByte('\n');
            self.empty = true;
            return;
        }
        if (!self.empty) try self.out.writeByte(' ');
        for (bytes) |byte| {
            if (byte < 0x80) try self.out.writeByte(byte) else try self.out.writeAll(&.{ 0xc0 | (byte >> 6), 0x80 | (byte & 0x3f) });
        }
        self.empty = self.empty and bytes.len == 0;
    }
};

/// A `log` string as the reference emits it: the source text split into items of 230 bytes (none
/// when empty), each embedded in a WAT data string, so `\t \n \r \" \' \\`, `\hh` and `\u{h}`
/// escapes apply, and read back up to its first zero byte.
fn logText(line: *Line, source: []const u8) std.Io.Writer.Error!void {
    var rest = source;
    while (rest.len > 0) {
        const chunk = rest[0..@min(rest.len, 230)];
        rest = rest[chunk.len..];
        var decoded: [230]u8 = undefined;
        var len: usize = 0;
        var at: usize = 0;
        decode: while (at < chunk.len) {
            var byte = chunk[at];
            at += 1;
            if (byte == '\\' and at < chunk.len) {
                const escape = chunk[at];
                at += 1;
                switch (escape) {
                    't' => byte = '\t',
                    'n' => byte = '\n',
                    'r' => byte = '\r',
                    '"', '\'', '\\' => byte = escape,
                    'u' => if (unicodeEscape(chunk, &at)) |code| {
                        var utf8: [4]u8 = undefined;
                        const size = std.unicode.utf8Encode(code, &utf8) catch 0;
                        for (utf8[0..size]) |unit| {
                            if (unit == 0) break :decode;
                            decoded[len] = unit;
                            len += 1;
                        }
                        continue;
                    } else {
                        at -= 1;
                    },
                    else => if (at < chunk.len and std.ascii.isHex(escape) and std.ascii.isHex(chunk[at])) {
                        byte = std.fmt.parseInt(u8, chunk[at - 1 .. at + 1], 16) catch unreachable;
                        at += 1;
                    } else {
                        at -= 1;
                    },
                }
            }
            if (byte == 0) break :decode;
            decoded[len] = byte;
            len += 1;
        }
        try line.item(decoded[0..len]);
    }
}

/// Parses `{h...}` after `\u` at `at.*`, advancing past it; null when malformed.
fn unicodeEscape(chunk: []const u8, at: *usize) ?u21 {
    if (at.* >= chunk.len or chunk[at.*] != '{') return null;
    const close = std.mem.indexOfScalarPos(u8, chunk, at.*, '}') orelse return null;
    const code = std.fmt.parseInt(u21, chunk[at.* + 1 .. close], 16) catch return null;
    at.* = close + 1;
    return code;
}
