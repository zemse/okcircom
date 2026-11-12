//! Deterministic line-oriented text for fixtures: `s` original signals, `i` instances, `b` bodies,
//! `k` blocks, `r` registers, `v` locals, `c` slots, `t` templates. Spans print as
//! `@source:start..end`, constants as decimal residues.
const std = @import("std");
const api = @import("api");
const ir = @import("instruction.zig");

const Writer = std.Io.Writer;

fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

fn span(writer: *Writer, value: api.Span) Writer.Error!void {
    try writer.print(" @{d}:{d}..{d}", .{ value.source.index(), value.start, value.end });
}

fn signal(writer: *Writer, ref: ir.SignalRef) Writer.Error!void {
    switch (ref.owner) {
        .self => try writer.writeAll("self"),
        .component => |slot| try writer.print("c{d}", .{slot.index()}),
    }
    try writer.print("[{d}", .{ref.offset});
    if (ref.index) |index| try writer.print("+r{d}<{d}", .{ index.index(), ref.extent });
    try writer.writeByte(']');
}

fn text(writer: *Writer, bytes: []const u8) Writer.Error!void {
    try writer.writeByte('"');
    for (bytes) |byte| {
        if (byte < 0x20 or byte >= 0x7f or byte == '"' or byte == '\\')
            try writer.print("\\x{x:0>2}", .{byte})
        else
            try writer.writeByte(byte);
    }
    try writer.writeByte('"');
}

fn instruction(writer: *Writer, value: ir.Instruction) Writer.Error!void {
    switch (value) {
        .constant => |op| try writer.print("r{d} = const {d}", .{ op.result.index(), residue(op.value) }),
        .load_local => |op| try writer.print("r{d} = local v{d}", .{ op.result.index(), op.local.index() }),
        .store_local => |op| try writer.print("v{d} = r{d}", .{ op.local.index(), op.value.index() }),
        .load_signal => |op| {
            try writer.print("r{d} = load ", .{op.result.index()});
            try signal(writer, op.signal);
            try span(writer, op.span);
        },
        .store_signal => |op| {
            try writer.print("store.{t} ", .{op.origin});
            try signal(writer, op.signal);
            try writer.print(" = r{d}", .{op.value.index()});
            if (op.trigger != .none) try writer.print(" trigger={t}", .{op.trigger});
            try span(writer, op.span);
        },
        .unary => |op| try writer.print("r{d} = {t} r{d}", .{ op.result.index(), op.opcode, op.operand.index() }),
        .binary => |op| {
            try writer.print("r{d} = {t} r{d}, r{d}", .{ op.result.index(), op.opcode, op.left.index(), op.right.index() });
            try span(writer, op.span);
        },
        .check_constraint => |op| {
            try writer.print("check_constraint r{d}, r{d}", .{ op.left.index(), op.right.index() });
            try span(writer, op.span);
        },
        .assert => |op| {
            try writer.print("assert r{d}", .{op.condition.index()});
            try span(writer, op.span);
        },
        .branch => |op| {
            try writer.print("branch r{d} then=k{d}", .{ op.condition.index(), op.then.index() });
            if (op.otherwise) |otherwise| try writer.print(" else=k{d}", .{otherwise.index()});
        },
        .loop => |op| try writer.print("loop header=k{d} while r{d} body=k{d}", .{ op.header.index(), op.condition.index(), op.body.index() }),
        .create_component => |op| {
            try writer.print("create c{d}", .{op.slot.index()});
            try span(writer, op.span);
        },
        .log => |arguments| {
            try writer.writeAll("log");
            for (arguments, 0..) |argument, index| {
                try writer.writeAll(if (index == 0) " " else ", ");
                switch (argument) {
                    .value => |register| try writer.print("r{d}", .{register.index()}),
                    .text => |bytes| try text(writer, bytes),
                }
            }
        },
    }
    try writer.writeByte('\n');
}

fn list(writer: *Writer, comptime prefix: []const u8, items: anytype) Writer.Error!void {
    try writer.writeByte('[');
    for (items, 0..) |item, index| {
        if (index != 0) try writer.writeByte(' ');
        try writer.print(prefix ++ "{d}", .{item.index()});
    }
    try writer.writeByte(']');
}

pub fn write(writer: *Writer, plan: ir.Plan) Writer.Error!void {
    try writer.print("plan signals={d} main=i{d} inputs=", .{ plan.signal_count, plan.main.index() });
    try list(writer, "s", plan.input_signals);
    try writer.print(" constraint_checks={t}\n", .{plan.policy.constraint_checks});
    for (plan.bodies, 0..) |body, index| {
        try writer.print("body b{d} ", .{index});
        try text(writer, body.name);
        try writer.print(" template=t{d} registers={d} locals={d}\n  signals [", .{ body.template.index(), body.registers, body.locals });
        for (body.signals, 0..) |kind, position| {
            if (position != 0) try writer.writeByte(' ');
            try writer.print("{t}", .{kind});
        }
        try writer.writeAll("]\n  slots ");
        try list(writer, "b", body.components);
        try writer.writeByte('\n');
        for (body.blocks, 0..) |block, block_index| {
            try writer.print("  k{d}:\n", .{block_index});
            for (block) |value| {
                try writer.writeAll("    ");
                try instruction(writer, value);
            }
        }
    }
    for (plan.instances, 0..) |instance, index| {
        try writer.print("instance i{d} body=b{d} signals=", .{ index, instance.body.index() });
        try list(writer, "s", instance.signals);
        try writer.writeAll(" components=");
        try list(writer, "i", instance.components);
        try writer.writeByte('\n');
    }
}

pub fn writeCore(writer: *Writer, plan: api.WitnessPlan) Writer.Error!void {
    try writer.print("core signals={d} values={d} inputs=", .{ plan.signal_count, plan.value_count });
    try list(writer, "s", plan.input_signals);
    try writer.writeByte('\n');
    for (plan.instructions) |value| {
        try writer.writeAll("  ");
        switch (value) {
            .constant => |op| try writer.print("%{d} = const {d}", .{ op.result.index(), residue(op.value) }),
            .load_signal => |op| try writer.print("%{d} = load s{d}", .{ op.result.index(), op.signal.index() }),
            .unary => |op| try writer.print("%{d} = {t} %{d}", .{ op.result.index(), op.op, op.operand.index() }),
            .binary => |op| try writer.print("%{d} = {t} %{d}, %{d}", .{ op.result.index(), op.op, op.left.index(), op.right.index() }),
            .store_signal => |op| try writer.print("store s{d} = %{d}", .{ op.signal.index(), op.value.index() }),
            .assert_value => |operand| try writer.print("assert %{d}", .{operand.index()}),
        }
        try writer.writeByte('\n');
    }
}
