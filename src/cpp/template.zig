//! The handlebars 4.3.3 subset Circom renders its C templates with (`generic/fr.cpp`, `generic/fr.hpp`, the
//! makefiles): `{{expr}}` HTML-escaped, `{{#if}}`/`{{else}}`/`{{/if}}`, `{{#each}}` with `this`, `@index` and
//! `@last`, the helpers `inc`, `dec` and `elements`, and standalone block lines removed with their newline.
const std = @import("std");

const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, InvalidTemplate };

pub const Value = union(enum) {
    boolean: bool,
    int: u64,
    text: []const u8,
    ints: []const u64,
    texts: []const []const u8,
};

pub const Binding = struct { []const u8, Value };

const Node = union(enum) {
    text: []const u8,
    expr: []const u8,
    @"if": struct { cond: []const u8, yes: []const Node, no: []const Node },
    each: struct { list: []const u8, body: []const Node },
};

const Token = union(enum) { text: []const u8, expr: []const u8, open_if: []const u8, open_each: []const u8, @"else", close };

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

fn tokenize(a: Allocator, source: []const u8) Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var pos: usize = 0;
    // Start of the text not yet emitted.
    var text_start: usize = 0;
    while (std.mem.indexOfPos(u8, source, pos, "{{")) |open| {
        const close = std.mem.indexOfPos(u8, source, open + 2, "}}") orelse return error.InvalidTemplate;
        const inner = std.mem.trim(u8, source[open + 2 .. close], " ");
        var token: Token = undefined;
        var block = true;
        if (std.mem.startsWith(u8, inner, "#if ")) {
            token = .{ .open_if = std.mem.trim(u8, inner[4..], " ") };
        } else if (std.mem.startsWith(u8, inner, "#each ")) {
            token = .{ .open_each = std.mem.trim(u8, inner[6..], " ") };
        } else if (std.mem.eql(u8, inner, "else")) {
            token = .@"else";
        } else if (std.mem.startsWith(u8, inner, "/")) {
            token = .close;
        } else {
            token = .{ .expr = inner };
            block = false;
        }
        var text_end = open;
        var next = close + 2;
        if (block) {
            // Standalone: only whitespace around the tag on its line.
            var line_start = open;
            while (line_start > text_start and isSpace(source[line_start - 1])) line_start -= 1;
            var line_end = next;
            while (line_end < source.len and isSpace(source[line_end])) line_end += 1;
            const starts_line = line_start == 0 or source[line_start - 1] == '\n';
            const ends_line = line_end == source.len or source[line_end] == '\n';
            if (starts_line and ends_line) {
                text_end = line_start;
                next = if (line_end < source.len) line_end + 1 else line_end;
            }
        }
        if (text_end > text_start) try tokens.append(a, .{ .text = source[text_start..text_end] });
        try tokens.append(a, token);
        pos = next;
        text_start = next;
    }
    if (text_start < source.len) try tokens.append(a, .{ .text = source[text_start..] });
    return tokens.items;
}

const Parser = struct {
    a: Allocator,
    tokens: []const Token,
    at: usize = 0,

    /// Nodes until a close or else at this level, which is left unconsumed.
    fn nodes(self: *Parser) Error![]const Node {
        var list: std.ArrayList(Node) = .empty;
        while (self.at < self.tokens.len) {
            const token = self.tokens[self.at];
            switch (token) {
                .close, .@"else" => break,
                .text => |t| try list.append(self.a, .{ .text = t }),
                .expr => |e| try list.append(self.a, .{ .expr = e }),
                .open_if => |cond| {
                    self.at += 1;
                    const yes = try self.nodes();
                    var no: []const Node = &.{};
                    if (self.at < self.tokens.len and self.tokens[self.at] == .@"else") {
                        self.at += 1;
                        no = try self.nodes();
                    }
                    if (self.at >= self.tokens.len or self.tokens[self.at] != .close) return error.InvalidTemplate;
                    try list.append(self.a, .{ .@"if" = .{ .cond = cond, .yes = yes, .no = no } });
                },
                .open_each => |name| {
                    self.at += 1;
                    const body = try self.nodes();
                    if (self.at >= self.tokens.len or self.tokens[self.at] != .close) return error.InvalidTemplate;
                    try list.append(self.a, .{ .each = .{ .list = name, .body = body } });
                },
            }
            self.at += 1;
        }
        return list.items;
    }
};

const Frame = struct { this: ?Value = null, index: u64 = 0, last: bool = false };

const Renderer = struct {
    a: Allocator,
    bindings: []const Binding,
    out: std.ArrayList(u8) = .empty,

    fn lookup(self: *Renderer, frame: Frame, name: []const u8) Error!Value {
        if (std.mem.eql(u8, name, "@index")) return .{ .int = frame.index };
        if (std.mem.eql(u8, name, "@last")) return .{ .boolean = frame.last };
        if (std.mem.eql(u8, name, "this")) return frame.this orelse error.InvalidTemplate;
        // Inside `#each` a name is looked up on the element, a number here, so it is undefined: falsy, empty.
        if (frame.this != null) return .{ .text = "" };
        for (self.bindings) |b| if (std.mem.eql(u8, b[0], name)) return b[1];
        return error.InvalidTemplate;
    }

    /// One expression: a path, `(expr)`, or a helper applied to the rest.
    fn eval(self: *Renderer, frame: Frame, text: []const u8) Error!Value {
        const expr = std.mem.trim(u8, text, " ");
        if (expr.len > 1 and expr[0] == '(' and expr[expr.len - 1] == ')') return self.eval(frame, expr[1 .. expr.len - 1]);
        const space = std.mem.indexOfScalar(u8, expr, ' ') orelse return self.lookup(frame, expr);
        const helper = expr[0..space];
        const argument = try self.eval(frame, expr[space + 1 ..]);
        if (std.mem.eql(u8, helper, "inc")) return .{ .int = (if (argument == .int) argument.int else return error.InvalidTemplate) + 1 };
        if (std.mem.eql(u8, helper, "dec")) return .{ .int = (if (argument == .int) argument.int else return error.InvalidTemplate) - 1 };
        if (std.mem.eql(u8, helper, "elements")) return .{ .text = try std.mem.join(self.a, ",", if (argument == .texts) argument.texts else return error.InvalidTemplate) };
        return error.InvalidTemplate;
    }

    fn escaped(self: *Renderer, text: []const u8) Error!void {
        for (text) |c| switch (c) {
            '<' => try self.out.appendSlice(self.a, "&lt;"),
            '>' => try self.out.appendSlice(self.a, "&gt;"),
            '&' => try self.out.appendSlice(self.a, "&amp;"),
            '"' => try self.out.appendSlice(self.a, "&quot;"),
            '\'' => try self.out.appendSlice(self.a, "&#x27;"),
            '`' => try self.out.appendSlice(self.a, "&#x60;"),
            '=' => try self.out.appendSlice(self.a, "&#x3D;"),
            else => try self.out.append(self.a, c),
        };
    }

    fn render(self: *Renderer, frame: Frame, list: []const Node) Error!void {
        for (list) |node| switch (node) {
            .text => |t| try self.out.appendSlice(self.a, t),
            .expr => |e| switch (try self.eval(frame, e)) {
                .int => |n| try self.out.print(self.a, "{d}", .{n}),
                .text => |t| try self.escaped(t),
                .boolean => |b| try self.out.appendSlice(self.a, if (b) "true" else "false"),
                else => return error.InvalidTemplate,
            },
            .@"if" => |b| {
                const truthy = switch (try self.eval(frame, b.cond)) {
                    .boolean => |v| v,
                    .int => |n| n != 0,
                    .text => |t| t.len > 0,
                    .ints => |l| l.len > 0,
                    .texts => |l| l.len > 0,
                };
                try self.render(frame, if (truthy) b.yes else b.no);
            },
            .each => |e| switch (try self.eval(frame, e.list)) {
                .ints => |items| for (items, 0..) |item, k| try self.render(.{ .this = .{ .int = item }, .index = k, .last = k + 1 == items.len }, e.body),
                .texts => |items| for (items, 0..) |item, k| try self.render(.{ .this = .{ .text = item }, .index = k, .last = k + 1 == items.len }, e.body),
                else => return error.InvalidTemplate,
            },
        };
    }
};

pub fn render(a: Allocator, source: []const u8, bindings: []const Binding) Error![]const u8 {
    var parser: Parser = .{ .a = a, .tokens = try tokenize(a, source) };
    const tree = try parser.nodes();
    if (parser.at != parser.tokens.len) return error.InvalidTemplate;
    var renderer: Renderer = .{ .a = a, .bindings = bindings };
    try renderer.render(.{}, tree);
    return renderer.out.items;
}

pub fn makefile(a: Allocator, source: []const u8, run_name: []const u8, has_parallelism: bool) error{OutOfMemory}![]const u8 {
    return render(a, source, &.{ .{ "run_name", .{ .text = run_name } }, .{ "has_parallelism", .{ .boolean = has_parallelism } } }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTemplate => unreachable,
    };
}

/// `common64/main.cpp` with the prime as `{p}ull`.
pub fn mainCpp64(a: Allocator, source: []const u8, p: u256) error{OutOfMemory}![]const u8 {
    return render(a, source, &.{.{ "prime", .{ .text = try std.fmt.allocPrint(a, "{d}ull", .{p}) } }}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTemplate => unreachable,
    };
}

fn bitLength(p: u256) u16 {
    return 256 - @as(u16, @clz(p));
}

pub fn frHpp(a: Allocator, source: []const u8, p: u256) error{OutOfMemory}![]const u8 {
    const n64: u64 = (bitLength(p) + 63) / 64;
    return render(a, source, &.{.{ "fr_n64", .{ .int = n64 } }}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTemplate => unreachable,
    };
}

/// `get_vector_of_u64`: the value's 64-bit limbs, least significant first, as `0x{:x}`.
fn limbs(a: Allocator, value: u256, n64: usize) error{OutOfMemory}![]const []const u8 {
    const list = try a.alloc([]const u8, n64);
    for (list, 0..) |*slot, k| slot.* = try std.fmt.allocPrint(a, "0x{x}", .{@as(u64, @truncate(value >> @intCast(64 * k)))});
    return list;
}

fn range(a: Allocator, from: u64, to: u64) error{OutOfMemory}![]const u64 {
    const list = try a.alloc(u64, to - from);
    for (list, 0..) |*slot, k| slot.* = from + k;
    return list;
}

pub fn frCpp(a: Allocator, source: []const u8, p: u256) error{OutOfMemory}![]const u8 {
    const pbits = bitLength(p);
    const n64: u64 = (pbits + 63) / 64;
    const nbits: u9 = @intCast(n64 * 64);
    // -p^-1 mod 2^64, by Newton iteration on the low limb.
    const low: u64 = @truncate(p);
    var inv: u64 = 1;
    for (0..7) |_| inv *%= 2 -% low *% inv;
    const np: u64 = 0 -% inv;
    const lbo_mask: u64 = @intCast(((@as(u128, 1) << 64) >> @intCast(nbits - pbits)) - 1);
    const r: u256 = @intCast((@as(u512, 1) << nbits) % p);
    const r2: u256 = @intCast((@as(u512, r) * r) % p);
    const r3: u256 = @intCast((@as(u512, r2) * r) % p);
    const top = p >> @intCast((n64 - 1) * 64);
    const cannot_optimize = top > ((@as(u256, 1) << 63) - 1) - 1;
    return render(a, source, &.{
        .{ "cannotOptimize", .{ .boolean = cannot_optimize } },
        .{ "list0n64", .{ .ints = try range(a, 0, n64) } },
        .{ "list0n64_1", .{ .ints = try range(a, 0, n64 - 1) } },
        .{ "list1n64", .{ .ints = try range(a, 1, n64) } },
        .{ "n64", .{ .int = n64 } },
        .{ "qbits", .{ .int = pbits } },
        .{ "lboMask", .{ .text = try std.fmt.allocPrint(a, "0x{x}", .{lbo_mask}) } },
        .{ "fr_np", .{ .text = try std.fmt.allocPrint(a, "0x{x}", .{np}) } },
        .{ "fr_q_list", .{ .texts = try limbs(a, p, n64) } },
        .{ "fr_r2_list", .{ .texts = try limbs(a, r2, n64) } },
        .{ "fr_r3_list", .{ .texts = try limbs(a, r3, n64) } },
        .{ "half_list", .{ .texts = try limbs(a, p / 2, n64) } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTemplate => unreachable,
    };
}

test "standalone block lines vanish, inline blocks stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try render(arena.allocator(), "a\n  {{#each xs}}\nx{{@index}}{{#if @last}}!{{/if}}\n  {{/each}}\nb {{#if t}}T{{else}}F{{/if}}\n", &.{ .{ "xs", .{ .ints = &.{ 5, 6 } } }, .{ "t", .{ .boolean = false } } });
    try std.testing.expectEqualStrings("a\nx0\nx1!\nb F\n", out);
}

test "a root name inside each is undefined" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try render(arena.allocator(), "{{#each xs}}{{#if t}}T{{else}}F{{/if}}{{/each}}{{#if t}}T{{/if}}", &.{ .{ "xs", .{ .ints = &.{ 1, 2 } } }, .{ "t", .{ .boolean = true } } });
    try std.testing.expectEqualStrings("FFT", out);
}
