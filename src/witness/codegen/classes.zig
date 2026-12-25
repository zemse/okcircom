//! Groups a program's functions whose code is the same up to their own fault sites and the identity of
//! the functions they call. The plan specializes a function per call, and each specialization numbers
//! its sites afresh (a site names its function), so specializations of one source function lower to
//! statements that differ only in site numbers and callee IDs. A backend emits one function per group
//! and passes the specialization's ID at run time: faults report it, and calls look their callee up.
//!
//! A function's sites are a contiguous range when the lowering allocated them while lowering that
//! function alone (`start`, `count`); its code is then compared with site numbers taken relative to its
//! first site. Groups are the coarsest partition where members have equal relative code and their
//! call statements, in walk order, call members of equal groups (partition refinement, so recursion
//! is handled).
const std = @import("std");
const ir = @import("ir.zig");

const none = std.math.maxInt(u32);

pub const Classes = struct {
    /// Per function: the smallest function ID of its group, or `none` when not reached.
    rep: []const u32,
    /// Per function: its first site, when `contiguous`.
    start: []const u32,
    /// Per function: its number of sites.
    count: []const u32,
    /// Every reached function's sites are a contiguous range and every body site comes before them,
    /// so a site table can keep the body sites and each representative's range only.
    contiguous: bool,
    /// Sites below this belong to bodies (when `contiguous`).
    body_sites: u32,
    /// Per function: the callee of each call statement, in walk order.
    callees: []const []const u32,
};

/// Groups the functions marked in `reached`; every callee of a reached function must be reached.
pub fn group(arena: std.mem.Allocator, program: ir.Program, reached: []const bool) error{OutOfMemory}!Classes {
    const n = program.functions.len;
    const start = try arena.alloc(u32, n);
    const count = try arena.alloc(u32, n);
    const last = try arena.alloc(u32, n);
    @memset(start, none);
    @memset(count, 0);
    @memset(last, 0);
    var body_sites: u32 = 0;
    var first_function_site: u32 = none;
    for (program.sites, 0..) |site, index| {
        const at: u32 = @intCast(index);
        if (site.function) |function| {
            if (start[function] == none) start[function] = at;
            count[function] += 1;
            last[function] = at;
            first_function_site = @min(first_function_site, at);
        } else body_sites = at + 1;
    }
    var contiguous = first_function_site == none or body_sites <= first_function_site;
    const relative = try arena.alloc(bool, n);
    for (relative, start, count, last, reached) |*rel, first, sites, final, live| {
        rel.* = live and sites > 0 and final - first + 1 == sites;
        if (live and sites > 0 and !rel.*) contiguous = false;
    }

    const callees = try arena.alloc([]const u32, n);
    const class = try arena.alloc(u32, n);
    @memset(class, none);
    var classes: u32 = 0;
    {
        var digests: std.AutoHashMapUnmanaged([32]u8, u32) = .empty;
        var hasher: Hasher = .{ .arena = arena };
        for (program.functions, 0..) |function, id| {
            callees[id] = &.{};
            if (!reached[id]) continue;
            const digest = try hasher.function(function, @intCast(id), if (relative[id]) start[id] else null);
            callees[id] = hasher.callees.items;
            const entry = try digests.getOrPut(arena, digest);
            if (!entry.found_existing) {
                entry.value_ptr.* = classes;
                classes += 1;
            }
            class[id] = entry.value_ptr.*;
        }
    }
    // Refine by the callees' groups until no group splits.
    const next = try arena.alloc(u32, n);
    var key: std.ArrayList(u32) = .empty;
    while (true) {
        var keys: std.StringHashMapUnmanaged(u32) = .empty;
        var split: u32 = 0;
        for (0..n) |id| {
            next[id] = none;
            if (!reached[id]) continue;
            key.clearRetainingCapacity();
            try key.append(arena, class[id]);
            for (callees[id]) |callee| try key.append(arena, class[callee]);
            const entry = try keys.getOrPut(arena, std.mem.sliceAsBytes(key.items));
            if (!entry.found_existing) {
                entry.key_ptr.* = try arena.dupe(u8, std.mem.sliceAsBytes(key.items));
                entry.value_ptr.* = split;
                split += 1;
            }
            next[id] = entry.value_ptr.*;
        }
        @memcpy(class, next);
        if (split == classes) break;
        classes = split;
    }
    const first = try arena.alloc(u32, classes);
    @memset(first, none);
    const rep = try arena.alloc(u32, n);
    for (rep, class, 0..) |*out, c, id| {
        if (c == none) {
            out.* = none;
            continue;
        }
        if (first[c] == none) first[c] = @intCast(id);
        out.* = first[c];
    }
    return .{ .rep = rep, .start = start, .count = count, .contiguous = contiguous, .body_sites = body_sites, .callees = callees };
}

/// Calls of `block` in walk order (the order `group` lists callees in), by their site number.
pub fn callPositions(arena: std.mem.Allocator, block: ir.Block, positions: *std.AutoHashMapUnmanaged(u64, u32)) error{OutOfMemory}!void {
    for (block) |statement| switch (statement) {
        .call => |op| try positions.put(arena, numberKey(op.site), positions.count()),
        .branch => |op| {
            try callPositions(arena, op.then, positions);
            try callPositions(arena, op.otherwise, positions);
        },
        .loop => |op| {
            try callPositions(arena, op.header, positions);
            try callPositions(arena, op.body, positions);
        },
        .repeat => |op| try callPositions(arena, op.body, positions),
        else => {},
    };
}

pub fn numberKey(n: ir.Number) u64 {
    return @as(u64, n.variable orelse none) << 32 | n.first;
}

const site_role: u8 = 1;
const other_role: u8 = 2;

const Hasher = struct {
    arena: std.mem.Allocator,
    sha: std.crypto.hash.sha2.Sha256 = undefined,
    /// First site of the function when its sites are compared relative to it.
    start: ?u32 = null,
    /// Variable ID to the roles its values play: site numbers, other numbers or both.
    roles: std.AutoHashMapUnmanaged(u32, u8) = .empty,
    callees: std.ArrayList(u32) = .empty,

    fn function(self: *Hasher, code: ir.Function, id: u32, start: ?u32) error{OutOfMemory}![32]u8 {
        self.sha = .init(.{});
        self.roles = .empty;
        self.callees = .empty;
        try self.collectBlock(code.code);
        // A variable's base plays its role too, or indexes a table.
        var changed = true;
        while (changed) {
            changed = false;
            changed = try self.propagate(code.code) or changed;
        }
        self.start = start;
        var mixed = false;
        var roles = self.roles.valueIterator();
        while (roles.next()) |role| mixed = mixed or role.* == site_role | other_role;
        // Without a relative form the function only groups with itself.
        if (start == null or mixed) {
            self.start = null;
            self.int(id);
        }
        self.int(code.parameters);
        self.int(code.results);
        self.int(code.registers);
        self.int(code.locals);
        self.int(@intFromBool(code.indexed));
        self.int(@intFromBool(code.falls_through));
        self.site(.fixed(code.end_site));
        try self.block(code.code);
        var digest: [32]u8 = undefined;
        self.sha.final(&digest);
        return digest;
    }

    fn int(self: *Hasher, value: u64) void {
        self.sha.update(std.mem.asBytes(&value));
    }

    fn mark(self: *Hasher, n: ir.Number, role: u8) error{OutOfMemory}!void {
        const variable = n.variable orelse return;
        const entry = try self.roles.getOrPut(self.arena, variable);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* |= role;
    }

    fn marks(self: *Hasher, list: []const ir.Number) error{OutOfMemory}!void {
        for (list) |n| try self.mark(n, other_role);
    }

    fn markAddress(self: *Hasher, at: ir.Address) error{OutOfMemory}!void {
        if (at.slot) |slot| try self.mark(slot, other_role);
        try self.mark(at.offset, other_role);
        if (at.index) |index| try self.mark(index, other_role);
        try self.mark(at.extent, other_role);
    }

    fn collectBlock(self: *Hasher, code: ir.Block) error{OutOfMemory}!void {
        for (code) |statement| switch (statement) {
            .constant => |op| try self.marks(&.{ op.result, op.constant }),
            .load_local => |op| try self.marks(&.{ op.result, op.local }),
            .store_local => |op| try self.marks(&.{ op.local, op.value }),
            .load_signal => |op| {
                try self.mark(op.result, other_role);
                try self.markAddress(op.address);
                try self.mark(op.site, site_role);
            },
            .store_signal => |op| {
                try self.markAddress(op.address);
                try self.mark(op.value, other_role);
                try self.mark(op.site, site_role);
            },
            .unary => |op| try self.marks(&.{ op.result, op.operand }),
            .binary => |op| {
                try self.marks(&.{ op.result, op.left, op.right });
                try self.mark(op.site, site_role);
            },
            .check_constraint => |op| {
                try self.marks(&.{ op.left, op.right });
                try self.mark(op.site, site_role);
            },
            .assert => |op| {
                try self.mark(op.condition, other_role);
                try self.mark(op.site, site_role);
            },
            .branch => |op| {
                try self.mark(op.condition, other_role);
                try self.collectBlock(op.then);
                try self.collectBlock(op.otherwise);
            },
            .loop => |op| {
                try self.collectBlock(op.header);
                try self.mark(op.condition, other_role);
                try self.collectBlock(op.body);
            },
            .create_component => |op| {
                try self.mark(op.slot, other_role);
                try self.mark(op.site, site_role);
            },
            .log => |op| {
                for (op.arguments) |argument| switch (argument) {
                    .value => |value| try self.mark(value, other_role),
                    .text => {},
                };
                try self.mark(op.site, site_role);
            },
            .call => |op| {
                try self.marks(op.arguments);
                try self.marks(op.results);
                try self.mark(op.site, site_role);
            },
            .@"return" => |op| {
                try self.marks(op.values);
                try self.mark(op.site, site_role);
            },
            .repeat => |op| try self.collectBlock(op.body),
        };
    }

    fn propagate(self: *Hasher, code: ir.Block) error{OutOfMemory}!bool {
        var changed = false;
        for (code) |statement| switch (statement) {
            .branch => |op| {
                changed = try self.propagate(op.then) or changed;
                changed = try self.propagate(op.otherwise) or changed;
            },
            .loop => |op| {
                changed = try self.propagate(op.header) or changed;
                changed = try self.propagate(op.body) or changed;
            },
            .repeat => |op| {
                changed = try self.propagate(op.body) or changed;
                for (op.variables) |variable| {
                    const base = variable.base.variable orelse continue;
                    const role = if (variable.table != null) other_role else self.roles.get(variable.id) orelse 0;
                    const before = self.roles.get(base) orelse 0;
                    if (before | role != before) {
                        try self.roles.put(self.arena, base, before | role);
                        changed = true;
                    }
                }
            },
            else => {},
        };
        return changed;
    }

    fn number(self: *Hasher, n: ir.Number) void {
        if (n.variable) |variable| {
            self.int(1);
            self.int(variable);
        } else {
            self.int(0);
            self.int(n.first);
        }
    }

    fn numbers(self: *Hasher, list: []const ir.Number) void {
        self.int(list.len);
        for (list) |n| self.number(n);
    }

    /// A site number, relative to the function's first site when it has a relative form.
    fn site(self: *Hasher, n: ir.Number) void {
        if (n.variable == null) {
            if (self.start) |first| return self.number(.fixed(n.first -% first));
        }
        self.number(n);
    }

    fn optional(self: *Hasher, n: ?ir.Number) void {
        if (n) |value| {
            self.int(1);
            self.number(value);
        } else self.int(0);
    }

    fn address(self: *Hasher, at: ir.Address) void {
        self.optional(at.slot);
        self.number(at.offset);
        self.optional(at.index);
        self.number(at.extent);
    }

    fn block(self: *Hasher, code: ir.Block) error{OutOfMemory}!void {
        self.int(code.len);
        for (code) |statement| {
            self.int(@backingInt(statement));
            switch (statement) {
                .constant => |op| self.numbers(&.{ op.result, op.constant }),
                .load_local => |op| self.numbers(&.{ op.result, op.local }),
                .store_local => |op| self.numbers(&.{ op.local, op.value }),
                .load_signal => |op| {
                    self.number(op.result);
                    self.address(op.address);
                    self.site(op.site);
                },
                .store_signal => |op| {
                    self.address(op.address);
                    self.number(op.value);
                    self.int(@backingInt(op.trigger));
                    self.site(op.site);
                },
                .unary => |op| {
                    self.int(@backingInt(op.opcode));
                    self.numbers(&.{ op.result, op.operand });
                },
                .binary => |op| {
                    self.int(@backingInt(op.opcode));
                    self.numbers(&.{ op.result, op.left, op.right });
                    self.site(op.site);
                },
                .check_constraint => |op| {
                    self.numbers(&.{ op.left, op.right });
                    self.site(op.site);
                },
                .assert => |op| {
                    self.number(op.condition);
                    self.site(op.site);
                },
                .branch => |op| {
                    self.number(op.condition);
                    try self.block(op.then);
                    try self.block(op.otherwise);
                },
                .loop => |op| {
                    try self.block(op.header);
                    self.number(op.condition);
                    try self.block(op.body);
                },
                .create_component => |op| {
                    self.number(op.slot);
                    self.site(op.site);
                },
                .log => |op| {
                    self.int(op.arguments.len);
                    for (op.arguments) |argument| switch (argument) {
                        .value => |value| {
                            self.int(0);
                            self.number(value);
                        },
                        .text => |text| {
                            self.int(1);
                            self.int(text.len);
                            self.sha.update(text);
                        },
                    };
                    self.site(op.site);
                },
                .call => |op| {
                    try self.callees.append(self.arena, op.function);
                    self.numbers(op.arguments);
                    self.numbers(op.results);
                    self.site(op.site);
                },
                .@"return" => |op| {
                    self.numbers(op.values);
                    self.site(op.site);
                },
                .repeat => |op| {
                    self.int(op.id);
                    self.int(op.count);
                    self.int(op.variables.len);
                    for (op.variables) |variable| self.repeatVariable(variable);
                    try self.block(op.body);
                },
            }
        }
    }

    /// A repeat variable; the values of one that only numbers sites are relative.
    fn repeatVariable(self: *Hasher, v: ir.Variable) void {
        const sites = self.start != null and (self.roles.get(v.id) orelse 0) == site_role;
        const first = self.start orelse 0;
        self.int(v.id);
        self.int(@as(u32, @bitCast(v.stride)));
        if (v.table) |values| {
            self.int(1);
            self.number(v.base);
            self.int(values.len);
            for (values) |value| self.int(if (sites) value -% first else value);
        } else {
            self.int(0);
            if (sites and v.base.variable == null) self.number(.fixed(v.base.first -% first)) else self.number(v.base);
        }
    }
};

test "specializations differing only in sites and callee IDs share a group" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const leaf = struct {
        fn code(a: std.mem.Allocator, site: u32) ir.Block {
            const out = a.alloc(ir.Statement, 1) catch unreachable;
            out[0] = .{ .@"return" = .{ .values = &.{}, .site = .fixed(site) } };
            return out;
        }
    };
    const caller = struct {
        fn code(a: std.mem.Allocator, callee: u32, site: u32) ir.Block {
            const out = a.alloc(ir.Statement, 2) catch unreachable;
            out[0] = .{ .call = .{ .function = callee, .arguments = &.{}, .results = &.{}, .site = .fixed(site) } };
            out[1] = .{ .@"return" = .{ .values = &.{}, .site = .fixed(site + 1) } };
            return out;
        }
    };
    const function = struct {
        fn of(code: ir.Block, end_site: u32) ir.Function {
            return .{ .name = "f", .parameters = 0, .results = 0, .registers = 0, .locals = 0, .code = code, .indexed = false, .falls_through = false, .end_site = end_site };
        }
    };
    // Site 0 is a body's; f0 owns 1 to 3, f1 4 and 5, f2 6 to 8, f3 9 and 10.
    const sites = [_]ir.Site{
        .{ .function = null, .block = 0, .instruction = 0, .span = null },
        .{ .function = 0, .block = 0, .instruction = 0, .span = null },
        .{ .function = 0, .block = 0, .instruction = 1, .span = null },
        .{ .function = 0, .block = 0, .instruction = 2, .span = null },
        .{ .function = 1, .block = 0, .instruction = 0, .span = null },
        .{ .function = 1, .block = 0, .instruction = 1, .span = null },
        .{ .function = 2, .block = 0, .instruction = 0, .span = null },
        .{ .function = 2, .block = 0, .instruction = 1, .span = null },
        .{ .function = 2, .block = 0, .instruction = 2, .span = null },
        .{ .function = 3, .block = 0, .instruction = 0, .span = null },
        .{ .function = 3, .block = 0, .instruction = 1, .span = null },
    };
    const functions = [_]ir.Function{
        function.of(caller.code(arena, 1, 1), 3),
        function.of(leaf.code(arena, 4), 5),
        function.of(caller.code(arena, 3, 6), 8),
        function.of(leaf.code(arena, 9), 10),
    };
    const program: ir.Program = .{ .constants = &.{}, .cells = 1, .original = &.{}, .cell_of = &.{}, .instances = &.{}, .children = &.{}, .main = 0, .inputs = &.{}, .wires = &.{}, .bodies = &.{}, .functions = &functions, .sites = &sites, .constraint_checks = true };
    const classes = try group(arena, program, &.{ true, true, true, true });
    try testing.expectEqualSlices(u32, &.{ 0, 1, 0, 1 }, classes.rep);
    try testing.expect(classes.contiguous);
    try testing.expectEqual(@as(u32, 1), classes.body_sites);
    try testing.expectEqualSlices(u32, &.{3}, classes.callees[2]);
}
