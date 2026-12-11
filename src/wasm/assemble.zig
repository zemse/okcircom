//! The text-to-binary step of `circom --wasm` (`wat_to_wasm`, circom/src/compilation_user.rs): `wast` 39.0.0's
//! `parser::parse::<Wat>` then `Module::encode`, for the subset of the text format Circom's generator writes.
//! Sections come in `encode_fields` order (type, import, func, table, memory, export, elem, code, data), then
//! the `name` section of `find_names`: function names, parameter and local names, type, table and elem names.
//! Locals are run-length grouped by type, memory arguments use the natural alignment, and a text the subset
//! does not cover fails as `error.Unsupported` rather than being encoded differently.
const std = @import("std");

pub const Error = error{ OutOfMemory, Unsupported };

const ValType = enum(u8) { i32 = 0x7f, i64 = 0x7e, f32 = 0x7d, f64 = 0x7c };

const Token = union(enum) { open, close, atom: []const u8, string: []const u8 };

const Lexer = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Lexer) Error!?Token {
        while (self.at < self.text.len) {
            const c = self.text[self.at];
            if (c == ' ' or c == '\n' or c == '\t' or c == '\r') {
                self.at += 1;
            } else if (c == ';' and self.at + 1 < self.text.len and self.text[self.at + 1] == ';') {
                while (self.at < self.text.len and self.text[self.at] != '\n') self.at += 1;
            } else if (c == '(' and self.at + 1 < self.text.len and self.text[self.at + 1] == ';') {
                const end = std.mem.indexOfPos(u8, self.text, self.at + 2, ";)") orelse return error.Unsupported;
                self.at = end + 2;
            } else break;
        }
        if (self.at >= self.text.len) return null;
        const c = self.text[self.at];
        switch (c) {
            '(' => {
                self.at += 1;
                return .open;
            },
            ')' => {
                self.at += 1;
                return .close;
            },
            '"' => {
                const start = self.at + 1;
                var i = start;
                while (i < self.text.len and self.text[i] != '"') : (i += 1) {
                    if (self.text[i] == '\\') i += 1;
                }
                if (i >= self.text.len) return error.Unsupported;
                self.at = i + 1;
                return .{ .string = self.text[start..i] };
            },
            else => {
                const start = self.at;
                while (self.at < self.text.len) : (self.at += 1) {
                    const d = self.text[self.at];
                    if (d == ' ' or d == '\n' or d == '\t' or d == '\r' or d == '(' or d == ')' or d == '"' or d == ';') break;
                }
                return .{ .atom = self.text[start..self.at] };
            },
        }
    }
};

/// A parsed S-expression: an atom, a string or a list.
const Sexp = union(enum) {
    atom: []const u8,
    string: []const u8,
    list: []const Sexp,

    fn isAtom(self: Sexp, text: []const u8) bool {
        return self == .atom and std.mem.eql(u8, self.atom, text);
    }

    fn head(self: Sexp) ?[]const u8 {
        if (self != .list or self.list.len == 0 or self.list[0] != .atom) return null;
        return self.list[0].atom;
    }
};

fn parseList(arena: std.mem.Allocator, lexer: *Lexer) Error![]const Sexp {
    var items: std.ArrayList(Sexp) = .empty;
    while (try lexer.next()) |token| switch (token) {
        .open => try items.append(arena, .{ .list = try parseList(arena, lexer) }),
        .close => return items.items,
        .atom => |text| try items.append(arena, .{ .atom = text }),
        .string => |text| try items.append(arena, .{ .string = text }),
    };
    return error.Unsupported;
}

fn uleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u64) Error!void {
    var v = value;
    while (true) {
        const byte: u8 = @truncate(v & 0x7f);
        v >>= 7;
        if (v == 0) return out.append(gpa, byte);
        try out.append(gpa, byte | 0x80);
    }
}

fn sleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: i64) Error!void {
    var v = value;
    while (true) {
        const byte: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7f);
        v >>= 7;
        if ((v == 0 and byte & 0x40 == 0) or (v == -1 and byte & 0x40 != 0)) return out.append(gpa, byte);
        try out.append(gpa, byte | 0x80);
    }
}

fn name(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) Error!void {
    try uleb(out, gpa, text.len);
    try out.appendSlice(gpa, text);
}

/// A `wast` integer literal: optional sign, decimal or `0x` hexadecimal, `_` separators.
fn integer(text: []const u8, comptime bits: u16) Error!i64 {
    var digits = text;
    var negative = false;
    if (digits.len > 0 and (digits[0] == '-' or digits[0] == '+')) {
        negative = digits[0] == '-';
        digits = digits[1..];
    }
    var base: u8 = 10;
    if (std.mem.startsWith(u8, digits, "0x")) {
        base = 16;
        digits = digits[2..];
    }
    if (digits.len == 0) return error.Unsupported;
    var magnitude: u128 = 0;
    for (digits) |c| {
        if (c == '_') continue;
        const d = std.fmt.charToDigit(c, base) catch return error.Unsupported;
        magnitude = magnitude * base + d;
        if (magnitude > (@as(u128, 1) << bits)) return error.Unsupported;
    }
    const Unsigned = @Int(.unsigned, bits);
    const Signed = @Int(.signed, bits);
    if (negative) {
        if (magnitude > (@as(u128, 1) << (bits - 1))) return error.Unsupported;
        const wrapped: Unsigned = @truncate((~magnitude +% 1) & std.math.maxInt(Unsigned));
        return @as(Signed, @bitCast(wrapped));
    }
    if (magnitude > std.math.maxInt(Unsigned)) return error.Unsupported;
    return @as(Signed, @bitCast(@as(Unsigned, @intCast(magnitude))));
}

fn unsigned(text: []const u8) Error!u32 {
    const value = try integer(text, 64);
    return std.math.cast(u32, value) orelse error.Unsupported;
}

/// The bytes of a text-format string, escapes decoded.
fn stringBytes(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c != '\\') {
            try out.append(gpa, c);
            continue;
        }
        i += 1;
        if (i >= text.len) return error.Unsupported;
        switch (text[i]) {
            't' => try out.append(gpa, '\t'),
            'n' => try out.append(gpa, '\n'),
            'r' => try out.append(gpa, '\r'),
            '"' => try out.append(gpa, '"'),
            '\'' => try out.append(gpa, '\''),
            '\\' => try out.append(gpa, '\\'),
            'u' => {
                // `\u{hexnum}`, the UTF-8 encoding of a scalar value; `_` may separate digits.
                if (i + 1 >= text.len or text[i + 1] != '{') return error.Unsupported;
                i += 2;
                var value: u32 = 0;
                var digits: usize = 0;
                while (i < text.len and text[i] != '}') : (i += 1) {
                    if (text[i] == '_' and digits > 0 and i + 1 < text.len and text[i + 1] != '}' and text[i + 1] != '_') continue;
                    const digit = std.fmt.charToDigit(text[i], 16) catch return error.Unsupported;
                    value = std.math.add(u32, std.math.mul(u32, value, 16) catch return error.Unsupported, digit) catch return error.Unsupported;
                    digits += 1;
                }
                if (i >= text.len or digits == 0) return error.Unsupported;
                const scalar = std.math.cast(u21, value) orelse return error.Unsupported;
                var buffer: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(scalar, &buffer) catch return error.Unsupported;
                try out.appendSlice(gpa, buffer[0..length]);
            },
            else => {
                if (i + 1 >= text.len) return error.Unsupported;
                const hi = std.fmt.charToDigit(text[i], 16) catch return error.Unsupported;
                const lo = std.fmt.charToDigit(text[i + 1], 16) catch return error.Unsupported;
                try out.append(gpa, hi * 16 + lo);
                i += 1;
            },
        }
    }
}

fn valType(text: []const u8) Error!ValType {
    return std.meta.stringToEnum(ValType, text) orelse error.Unsupported;
}

const Immediate = enum { none, block, depth, call, call_indirect, local, i32, i64, memarg, memory };
const Op = struct { code: u8, immediate: Immediate = .none, align_log: u8 = 0 };

fn op(code: u8) Op {
    return .{ .code = code };
}

fn mem(code: u8, align_log: u8) Op {
    return .{ .code = code, .immediate = .memarg, .align_log = align_log };
}

/// Every MVP instruction this subset encodes, with `wast` 39's legacy spellings.
const opcodes = std.StaticStringMap(Op).initComptime(.{
    .{ "unreachable", op(0x00) },                                    .{ "nop", op(0x01) },
    .{ "block", Op{ .code = 0x02, .immediate = .block } },           .{ "loop", Op{ .code = 0x03, .immediate = .block } },
    .{ "if", Op{ .code = 0x04, .immediate = .block } },              .{ "else", op(0x05) },
    .{ "end", op(0x0b) },                                            .{ "br", Op{ .code = 0x0c, .immediate = .depth } },
    .{ "br_if", Op{ .code = 0x0d, .immediate = .depth } },           .{ "return", op(0x0f) },
    .{ "call", Op{ .code = 0x10, .immediate = .call } },             .{ "call_indirect", Op{ .code = 0x11, .immediate = .call_indirect } },
    .{ "drop", op(0x1a) },                                           .{ "select", op(0x1b) },
    .{ "local.get", Op{ .code = 0x20, .immediate = .local } },       .{ "get_local", Op{ .code = 0x20, .immediate = .local } },
    .{ "local.set", Op{ .code = 0x21, .immediate = .local } },       .{ "set_local", Op{ .code = 0x21, .immediate = .local } },
    .{ "local.tee", Op{ .code = 0x22, .immediate = .local } },       .{ "tee_local", Op{ .code = 0x22, .immediate = .local } },
    .{ "i32.load", mem(0x28, 2) },                                   .{ "i64.load", mem(0x29, 3) },
    .{ "i32.load8_s", mem(0x2c, 0) },                                .{ "i32.load8_u", mem(0x2d, 0) },
    .{ "i32.load16_s", mem(0x2e, 1) },                               .{ "i32.load16_u", mem(0x2f, 1) },
    .{ "i64.load8_s", mem(0x30, 0) },                                .{ "i64.load8_u", mem(0x31, 0) },
    .{ "i64.load16_s", mem(0x32, 1) },                               .{ "i64.load16_u", mem(0x33, 1) },
    .{ "i64.load32_s", mem(0x34, 2) },                               .{ "i64.load32_u", mem(0x35, 2) },
    .{ "i32.store", mem(0x36, 2) },                                  .{ "i64.store", mem(0x37, 3) },
    .{ "i32.store8", mem(0x3a, 0) },                                 .{ "i32.store16", mem(0x3b, 1) },
    .{ "i64.store8", mem(0x3c, 0) },                                 .{ "i64.store16", mem(0x3d, 1) },
    .{ "i64.store32", mem(0x3e, 2) },                                .{ "memory.size", Op{ .code = 0x3f, .immediate = .memory } },
    .{ "current_memory", Op{ .code = 0x3f, .immediate = .memory } }, .{ "memory.grow", Op{ .code = 0x40, .immediate = .memory } },
    .{ "grow_memory", Op{ .code = 0x40, .immediate = .memory } },    .{ "i32.const", Op{ .code = 0x41, .immediate = .i32 } },
    .{ "i64.const", Op{ .code = 0x42, .immediate = .i64 } },         .{ "i32.eqz", op(0x45) },
    .{ "i32.eq", op(0x46) },                                         .{ "i32.ne", op(0x47) },
    .{ "i32.lt_s", op(0x48) },                                       .{ "i32.lt_u", op(0x49) },
    .{ "i32.gt_s", op(0x4a) },                                       .{ "i32.gt_u", op(0x4b) },
    .{ "i32.le_s", op(0x4c) },                                       .{ "i32.le_u", op(0x4d) },
    .{ "i32.ge_s", op(0x4e) },                                       .{ "i32.ge_u", op(0x4f) },
    .{ "i64.eqz", op(0x50) },                                        .{ "i64.eq", op(0x51) },
    .{ "i64.ne", op(0x52) },                                         .{ "i64.lt_s", op(0x53) },
    .{ "i64.lt_u", op(0x54) },                                       .{ "i64.gt_s", op(0x55) },
    .{ "i64.gt_u", op(0x56) },                                       .{ "i64.le_s", op(0x57) },
    .{ "i64.le_u", op(0x58) },                                       .{ "i64.ge_s", op(0x59) },
    .{ "i64.ge_u", op(0x5a) },                                       .{ "i32.clz", op(0x67) },
    .{ "i32.ctz", op(0x68) },                                        .{ "i32.popcnt", op(0x69) },
    .{ "i32.add", op(0x6a) },                                        .{ "i32.sub", op(0x6b) },
    .{ "i32.mul", op(0x6c) },                                        .{ "i32.div_s", op(0x6d) },
    .{ "i32.div_u", op(0x6e) },                                      .{ "i32.rem_s", op(0x6f) },
    .{ "i32.rem_u", op(0x70) },                                      .{ "i32.and", op(0x71) },
    .{ "i32.or", op(0x72) },                                         .{ "i32.xor", op(0x73) },
    .{ "i32.shl", op(0x74) },                                        .{ "i32.shr_s", op(0x75) },
    .{ "i32.shr_u", op(0x76) },                                      .{ "i32.rotl", op(0x77) },
    .{ "i32.rotr", op(0x78) },                                       .{ "i64.clz", op(0x79) },
    .{ "i64.ctz", op(0x7a) },                                        .{ "i64.popcnt", op(0x7b) },
    .{ "i64.add", op(0x7c) },                                        .{ "i64.sub", op(0x7d) },
    .{ "i64.mul", op(0x7e) },                                        .{ "i64.div_s", op(0x7f) },
    .{ "i64.div_u", op(0x80) },                                      .{ "i64.rem_s", op(0x81) },
    .{ "i64.rem_u", op(0x82) },                                      .{ "i64.and", op(0x83) },
    .{ "i64.or", op(0x84) },                                         .{ "i64.xor", op(0x85) },
    .{ "i64.shl", op(0x86) },                                        .{ "i64.shr_s", op(0x87) },
    .{ "i64.shr_u", op(0x88) },                                      .{ "i64.rotl", op(0x89) },
    .{ "i64.rotr", op(0x8a) },                                       .{ "i32.wrap_i64", op(0xa7) },
    .{ "i32.wrap/i64", op(0xa7) },                                   .{ "i64.extend_i32_s", op(0xac) },
    .{ "i64.extend_s/i32", op(0xac) },                               .{ "i64.extend_i32_u", op(0xad) },
    .{ "i64.extend_u/i32", op(0xad) },
});

const Func = struct {
    id: ?[]const u8,
    type_index: u32,
    /// Parameter and local names, by local index.
    names: std.ArrayList(struct { u32, []const u8 }) = .empty,
    locals: std.ArrayList(ValType) = .empty,
    local_ids: std.StringHashMapUnmanaged(u32) = .empty,
    body: []const Sexp = &.{},
};

const Module = struct {
    types: std.ArrayList([]const u8) = .empty,
    type_names: std.ArrayList(struct { u32, []const u8 }) = .empty,
    type_ids: std.StringHashMapUnmanaged(u32) = .empty,
    imports: std.ArrayList(u8) = .empty,
    import_count: u32 = 0,
    funcs: std.ArrayList(Func) = .empty,
    func_names: std.ArrayList(struct { u32, []const u8 }) = .empty,
    func_ids: std.StringHashMapUnmanaged(u32) = .empty,
    tables: std.ArrayList(u8) = .empty,
    table_count: u32 = 0,
    table_names: std.ArrayList(struct { u32, []const u8 }) = .empty,
    table_ids: std.StringHashMapUnmanaged(u32) = .empty,
    memories: std.ArrayList(u8) = .empty,
    memory_count: u32 = 0,
    exports: std.ArrayList(Sexp) = .empty,
    elems: std.ArrayList(Sexp) = .empty,
    elem_names: std.ArrayList(struct { u32, []const u8 }) = .empty,
    datas: std.ArrayList(Sexp) = .empty,
};

fn id(item: []const Sexp, at: usize) ?[]const u8 {
    if (at < item.len and item[at] == .atom and item[at].atom.len > 1 and item[at].atom[0] == '$') return item[at].atom[1..];
    return null;
}

/// `(func (param ...) (result ...))` as the type section encodes it.
fn funcType(arena: std.mem.Allocator, items: []const Sexp) Error![]const u8 {
    var params: std.ArrayList(u8) = .empty;
    var results: std.ArrayList(u8) = .empty;
    var param_count: u32 = 0;
    var result_count: u32 = 0;
    for (items) |item| {
        const head = item.head() orelse return error.Unsupported;
        const is_param = std.mem.eql(u8, head, "param");
        if (!is_param and !std.mem.eql(u8, head, "result")) return error.Unsupported;
        for (item.list[1..], 1..) |entry, index| {
            if (is_param and index == 1 and id(item.list, 1) != null) continue;
            if (entry != .atom) return error.Unsupported;
            const t = try valType(entry.atom);
            if (is_param) {
                try params.append(arena, @backingInt(t));
                param_count += 1;
            } else {
                try results.append(arena, @backingInt(t));
                result_count += 1;
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, 0x60);
    try uleb(&out, arena, param_count);
    try out.appendSlice(arena, params.items);
    try uleb(&out, arena, result_count);
    try out.appendSlice(arena, results.items);
    return out.items;
}

fn typeUse(m: *Module, item: Sexp) Error!u32 {
    if (!std.mem.eql(u8, item.head() orelse "", "type") or item.list.len != 2) return error.Unsupported;
    const ref = id(item.list, 1) orelse return unsigned(item.list[1].atom);
    return m.type_ids.get(ref) orelse error.Unsupported;
}

fn constExpr(out: *std.ArrayList(u8), gpa: std.mem.Allocator, item: Sexp) Error!void {
    if (!std.mem.eql(u8, item.head() orelse "", "i32.const") or item.list.len != 2 or item.list[1] != .atom) return error.Unsupported;
    try out.append(gpa, 0x41);
    try sleb(out, gpa, try integer(item.list[1].atom, 32));
    try out.append(gpa, 0x0b);
}

fn section(out: *std.ArrayList(u8), gpa: std.mem.Allocator, code: u8, count: u32, body: []const u8) Error!void {
    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(gpa);
    try uleb(&tmp, gpa, count);
    try tmp.appendSlice(gpa, body);
    try out.append(gpa, code);
    try uleb(out, gpa, tmp.items.len);
    try out.appendSlice(gpa, tmp.items);
}

fn nameMap(out: *std.ArrayList(u8), gpa: std.mem.Allocator, entries: []const struct { u32, []const u8 }) Error!void {
    try uleb(out, gpa, entries.len);
    for (entries) |entry| {
        try uleb(out, gpa, entry[0]);
        try name(out, gpa, entry[1]);
    }
}

fn subsection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, code: u8, body: []const u8) Error!void {
    try out.append(gpa, code);
    try uleb(out, gpa, body.len);
    try out.appendSlice(gpa, body);
}

fn instructions(arena: std.mem.Allocator, m: *Module, f: *const Func, out: *std.ArrayList(u8)) Error!void {
    var i: usize = 0;
    const body = f.body;
    while (i < body.len) : (i += 1) {
        const item = body[i];
        if (item != .atom) return error.Unsupported;
        const entry = opcodes.get(item.atom) orelse return error.Unsupported;
        try out.append(arena, entry.code);
        switch (entry.immediate) {
            .none => {},
            .block => {
                // `(result T)`: a block of one value; the size selections of mixed component signals.
                const head = if (i + 1 < body.len) body[i + 1].head() else null;
                if (head != null and std.mem.eql(u8, head.?, "result")) {
                    const list = body[i + 1].list;
                    if (list.len != 2 or list[1] != .atom) return error.Unsupported;
                    try out.append(arena, @backingInt(try valType(list[1].atom)));
                    i += 1;
                } else try out.append(arena, 0x40);
            },
            .memory => try out.append(arena, 0x00),
            .depth => {
                i += 1;
                if (i >= body.len or body[i] != .atom) return error.Unsupported;
                try uleb(out, arena, try unsigned(body[i].atom));
            },
            .local => {
                i += 1;
                if (i >= body.len or body[i] != .atom) return error.Unsupported;
                const ref = id(body, i);
                const index = if (ref) |r| f.local_ids.get(r) orelse return error.Unsupported else try unsigned(body[i].atom);
                try uleb(out, arena, index);
            },
            .call => {
                i += 1;
                if (i >= body.len or body[i] != .atom) return error.Unsupported;
                const ref = id(body, i);
                const index = if (ref) |r| m.func_ids.get(r) orelse return error.Unsupported else try unsigned(body[i].atom);
                try uleb(out, arena, index);
            },
            .call_indirect => {
                // `call_indirect $table (type $t)`: the type index, then the table index.
                var table: u32 = 0;
                i += 1;
                if (i < body.len and body[i] == .atom) {
                    const ref = id(body, i) orelse return error.Unsupported;
                    table = m.table_ids.get(ref) orelse return error.Unsupported;
                    i += 1;
                }
                if (i >= body.len) return error.Unsupported;
                try uleb(out, arena, try typeUse(m, body[i]));
                try uleb(out, arena, table);
            },
            .i32 => {
                i += 1;
                if (i >= body.len or body[i] != .atom) return error.Unsupported;
                try sleb(out, arena, try integer(body[i].atom, 32));
            },
            .i64 => {
                i += 1;
                if (i >= body.len or body[i] != .atom) return error.Unsupported;
                try sleb(out, arena, try integer(body[i].atom, 64));
            },
            .memarg => {
                var at: u32 = 0;
                var alignment: u32 = entry.align_log;
                while (i + 1 < body.len and body[i + 1] == .atom) {
                    const next = body[i + 1].atom;
                    if (std.mem.startsWith(u8, next, "offset=")) {
                        at = try unsigned(next["offset=".len..]);
                    } else if (std.mem.startsWith(u8, next, "align=")) {
                        alignment = std.math.log2_int(u32, try unsigned(next["align=".len..]));
                    } else break;
                    i += 1;
                }
                try uleb(out, arena, alignment);
                try uleb(out, arena, at);
            },
        }
    }
}

/// The binary module `wast` 39 encodes from `text`.
pub fn assemble(gpa: std.mem.Allocator, text: []const u8) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lexer: Lexer = .{ .text = text };
    const first = (try lexer.next()) orelse return error.Unsupported;
    if (first != .open) return error.Unsupported;
    const top = try parseList(arena, &lexer);
    if ((try lexer.next()) != null) return error.Unsupported;
    if (top.len == 0 or !top[0].isAtom("module")) return error.Unsupported;
    var m: Module = .{};

    // Types first, so every later field can resolve its type use.
    for (top[1..]) |field| {
        if (!std.mem.eql(u8, field.head() orelse return error.Unsupported, "type")) continue;
        const items = field.list;
        const index: u32 = @intCast(m.types.items.len);
        var at: usize = 1;
        if (id(items, 1)) |ident| {
            try m.type_ids.put(arena, ident, index);
            try m.type_names.append(arena, .{ index, ident });
            at = 2;
        }
        if (at + 1 != items.len or !std.mem.eql(u8, items[at].head() orelse "", "func")) return error.Unsupported;
        try m.types.append(arena, try funcType(arena, items[at].list[1..]));
    }
    var func_index: u32 = 0;
    var elem_index: u32 = 0;
    for (top[1..]) |field| {
        const head = field.head().?;
        const items = field.list;
        if (std.mem.eql(u8, head, "type")) {
            continue;
        } else if (std.mem.eql(u8, head, "import")) {
            if (items.len != 4 or items[1] != .string or items[2] != .string) return error.Unsupported;
            const desc = items[3];
            if (!std.mem.eql(u8, desc.head() orelse "", "func")) return error.Unsupported;
            try name(&m.imports, arena, items[1].string);
            try name(&m.imports, arena, items[2].string);
            try m.imports.append(arena, 0x00);
            var at: usize = 1;
            if (id(desc.list, 1)) |ident| {
                try m.func_ids.put(arena, ident, func_index);
                try m.func_names.append(arena, .{ func_index, ident });
                at = 2;
            }
            if (at + 1 != desc.list.len) return error.Unsupported;
            try uleb(&m.imports, arena, try typeUse(&m, desc.list[at]));
            m.import_count += 1;
            func_index += 1;
        } else if (std.mem.eql(u8, head, "func")) {
            var f: Func = .{ .id = id(items, 1), .type_index = 0 };
            var at: usize = if (f.id != null) 2 else 1;
            if (f.id) |ident| {
                try m.func_ids.put(arena, ident, func_index);
                try m.func_names.append(arena, .{ func_index, ident });
            }
            if (at >= items.len) return error.Unsupported;
            f.type_index = try typeUse(&m, items[at]);
            at += 1;
            var local: u32 = 0;
            while (at < items.len) : (at += 1) {
                const entry_head = items[at].head() orelse break;
                const is_param = std.mem.eql(u8, entry_head, "param");
                const is_local = std.mem.eql(u8, entry_head, "local");
                if (!is_param and !is_local and !std.mem.eql(u8, entry_head, "result")) break;
                if (!is_param and !is_local) continue;
                const list = items[at].list;
                if (id(list, 1)) |ident| {
                    if (list.len != 3) return error.Unsupported;
                    try f.local_ids.put(arena, ident, local);
                    try f.names.append(arena, .{ local, ident });
                    if (is_local) try f.locals.append(arena, try valType(list[2].atom));
                    local += 1;
                } else for (list[1..]) |t| {
                    if (t != .atom) return error.Unsupported;
                    if (is_local) try f.locals.append(arena, try valType(t.atom));
                    local += 1;
                }
            }
            f.body = items[at..];
            try m.funcs.append(arena, f);
            func_index += 1;
        } else if (std.mem.eql(u8, head, "table")) {
            var at: usize = 1;
            if (id(items, 1)) |ident| {
                try m.table_ids.put(arena, ident, m.table_count);
                try m.table_names.append(arena, .{ m.table_count, ident });
                at = 2;
            }
            if (items.len != at + 3 or !items[at + 2].isAtom("funcref")) return error.Unsupported;
            try m.tables.append(arena, 0x70);
            try m.tables.append(arena, 0x01);
            try uleb(&m.tables, arena, try unsigned(items[at].atom));
            try uleb(&m.tables, arena, try unsigned(items[at + 1].atom));
            m.table_count += 1;
        } else if (std.mem.eql(u8, head, "memory")) {
            if (items.len == 2) {
                try m.memories.append(arena, 0x00);
                try uleb(&m.memories, arena, try unsigned(items[1].atom));
            } else if (items.len == 3) {
                try m.memories.append(arena, 0x01);
                try uleb(&m.memories, arena, try unsigned(items[1].atom));
                try uleb(&m.memories, arena, try unsigned(items[2].atom));
            } else return error.Unsupported;
            m.memory_count += 1;
        } else if (std.mem.eql(u8, head, "export")) {
            try m.exports.append(arena, field);
        } else if (std.mem.eql(u8, head, "elem")) {
            if (id(items, 1)) |ident| try m.elem_names.append(arena, .{ elem_index, ident });
            try m.elems.append(arena, field);
            elem_index += 1;
        } else if (std.mem.eql(u8, head, "data")) {
            try m.datas.append(arena, field);
        } else return error.Unsupported;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    var body: std.ArrayList(u8) = .empty;

    if (m.types.items.len > 0) {
        for (m.types.items) |t| try body.appendSlice(arena, t);
        try section(&out, gpa, 1, @intCast(m.types.items.len), body.items);
    }
    if (m.import_count > 0) try section(&out, gpa, 2, m.import_count, m.imports.items);
    if (m.funcs.items.len > 0) {
        body.clearRetainingCapacity();
        for (m.funcs.items) |f| try uleb(&body, arena, f.type_index);
        try section(&out, gpa, 3, @intCast(m.funcs.items.len), body.items);
    }
    if (m.table_count > 0) try section(&out, gpa, 4, m.table_count, m.tables.items);
    if (m.memory_count > 0) try section(&out, gpa, 5, m.memory_count, m.memories.items);
    if (m.exports.items.len > 0) {
        body.clearRetainingCapacity();
        for (m.exports.items) |field| {
            const items = field.list;
            if (items.len != 3 or items[1] != .string) return error.Unsupported;
            try name(&body, arena, items[1].string);
            const desc = items[2];
            const kind = desc.head() orelse return error.Unsupported;
            if (desc.list.len != 2 or desc.list[1] != .atom) return error.Unsupported;
            if (std.mem.eql(u8, kind, "func")) {
                try body.append(arena, 0x00);
                const ref = id(desc.list, 1);
                try uleb(&body, arena, if (ref) |r| m.func_ids.get(r) orelse return error.Unsupported else try unsigned(desc.list[1].atom));
            } else if (std.mem.eql(u8, kind, "memory")) {
                try body.append(arena, 0x02);
                try uleb(&body, arena, try unsigned(desc.list[1].atom));
            } else if (std.mem.eql(u8, kind, "table")) {
                try body.append(arena, 0x01);
                const ref = id(desc.list, 1);
                try uleb(&body, arena, if (ref) |r| m.table_ids.get(r) orelse return error.Unsupported else try unsigned(desc.list[1].atom));
            } else return error.Unsupported;
        }
        try section(&out, gpa, 7, @intCast(m.exports.items.len), body.items);
    }
    if (m.elems.items.len > 0) {
        body.clearRetainingCapacity();
        for (m.elems.items) |field| {
            const items = field.list;
            var at: usize = if (id(items, 1) != null) 2 else 1;
            var table: u32 = 0;
            if (at < items.len and std.mem.eql(u8, items[at].head() orelse "", "table")) {
                const t = items[at].list;
                if (t.len != 2) return error.Unsupported;
                table = if (id(t, 1)) |r| m.table_ids.get(r) orelse return error.Unsupported else try unsigned(t[1].atom);
                at += 1;
            }
            if (at >= items.len) return error.Unsupported;
            var offset = items[at];
            if (std.mem.eql(u8, offset.head() orelse "", "offset")) {
                if (offset.list.len != 2) return error.Unsupported;
                offset = offset.list[1];
            }
            at += 1;
            if (at < items.len and items[at].isAtom("func")) at += 1;
            if (table == 0) {
                try body.append(arena, 0x00);
                try constExpr(&body, arena, offset);
            } else {
                try body.append(arena, 0x02);
                try uleb(&body, arena, table);
                try constExpr(&body, arena, offset);
                try body.append(arena, 0x00);
            }
            try uleb(&body, arena, items.len - at);
            for (items[at..]) |ref| {
                if (ref != .atom) return error.Unsupported;
                const r = id(&.{ref}, 0);
                try uleb(&body, arena, if (r) |n| m.func_ids.get(n) orelse return error.Unsupported else try unsigned(ref.atom));
            }
        }
        try section(&out, gpa, 9, @intCast(m.elems.items.len), body.items);
    }
    if (m.funcs.items.len > 0) {
        body.clearRetainingCapacity();
        var code: std.ArrayList(u8) = .empty;
        for (m.funcs.items) |*f| {
            code.clearRetainingCapacity();
            var runs: std.ArrayList(struct { u32, ValType }) = .empty;
            for (f.locals.items) |t| {
                if (runs.items.len > 0 and runs.items[runs.items.len - 1][1] == t) {
                    runs.items[runs.items.len - 1][0] += 1;
                } else try runs.append(arena, .{ 1, t });
            }
            try uleb(&code, arena, runs.items.len);
            for (runs.items) |run| {
                try uleb(&code, arena, run[0]);
                try code.append(arena, @backingInt(run[1]));
            }
            try instructions(arena, &m, f, &code);
            try code.append(arena, 0x0b);
            try uleb(&body, arena, code.items.len);
            try body.appendSlice(arena, code.items);
        }
        try section(&out, gpa, 10, @intCast(m.funcs.items.len), body.items);
    }
    if (m.datas.items.len > 0) {
        body.clearRetainingCapacity();
        var bytes: std.ArrayList(u8) = .empty;
        for (m.datas.items) |field| {
            const items = field.list;
            var at: usize = if (id(items, 1) != null) 2 else 1;
            if (at >= items.len) return error.Unsupported;
            var offset = items[at];
            if (std.mem.eql(u8, offset.head() orelse "", "offset")) {
                if (offset.list.len != 2) return error.Unsupported;
                offset = offset.list[1];
            }
            at += 1;
            try body.append(arena, 0x00);
            try constExpr(&body, arena, offset);
            bytes.clearRetainingCapacity();
            for (items[at..]) |piece| {
                if (piece != .string) return error.Unsupported;
                try stringBytes(&bytes, arena, piece.string);
            }
            try uleb(&body, arena, bytes.items.len);
            try body.appendSlice(arena, bytes.items);
        }
        try section(&out, gpa, 11, @intCast(m.datas.items.len), body.items);
    }

    // The `name` section of `find_names`.
    body.clearRetainingCapacity();
    var sub: std.ArrayList(u8) = .empty;
    if (m.func_names.items.len > 0) {
        try nameMap(&sub, arena, m.func_names.items);
        try subsection(&body, arena, 1, sub.items);
    }
    var with_locals: u32 = 0;
    for (m.funcs.items) |f| {
        if (f.names.items.len > 0) with_locals += 1;
    }
    if (with_locals > 0) {
        sub.clearRetainingCapacity();
        try uleb(&sub, arena, with_locals);
        for (m.funcs.items, 0..) |f, index| {
            if (f.names.items.len == 0) continue;
            try uleb(&sub, arena, m.import_count + index);
            try nameMap(&sub, arena, f.names.items);
        }
        try subsection(&body, arena, 2, sub.items);
    }
    if (m.type_names.items.len > 0) {
        sub.clearRetainingCapacity();
        try nameMap(&sub, arena, m.type_names.items);
        try subsection(&body, arena, 4, sub.items);
    }
    if (m.table_names.items.len > 0) {
        sub.clearRetainingCapacity();
        try nameMap(&sub, arena, m.table_names.items);
        try subsection(&body, arena, 5, sub.items);
    }
    if (m.elem_names.items.len > 0) {
        sub.clearRetainingCapacity();
        try nameMap(&sub, arena, m.elem_names.items);
        try subsection(&body, arena, 8, sub.items);
    }
    if (body.items.len > 0) {
        var custom: std.ArrayList(u8) = .empty;
        try name(&custom, arena, "name");
        try custom.appendSlice(arena, body.items);
        try out.append(gpa, 0);
        try uleb(&out, gpa, custom.items.len);
        try out.appendSlice(gpa, custom.items);
    }
    return out.toOwnedSlice(gpa);
}
