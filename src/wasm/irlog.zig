//! `--irout`: `produce_debug_output` (compiler/src/compiler_interface.rs) writes every template and function
//! as the `to_string` of its buckets (compiler/src/intermediate_representation/*_bucket.rs), one per line.
const std = @import("std");
const ir = @import("ir.zig");

const Inst = ir.Inst;
const Writer = std.Io.Writer;

/// `TemplateCodeInfo::to_string` or `FunctionCodeInfo::to_string`: `kind` is `TEMPLATE` or `FUNCTION`.
pub fn body(arena: std.mem.Allocator, kind: []const u8, header: []const u8, code: []const *Inst) error{OutOfMemory}![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    write: {
        w.print("{s}({s})(\n", .{ kind, header }) catch break :write;
        for (code) |i| {
            bucket(arena, w, i) catch break :write;
            w.writeByte('\n') catch break :write;
        }
        w.writeByte(')') catch break :write;
        return out.written();
    }
    return error.OutOfMemory;
}

fn bucket(arena: std.mem.Allocator, w: *Writer, inst: *const Inst) Writer.Error!void {
    switch (inst.*) {
        .value => |v| try w.print("VALUE(line:{d},template_id:{d},as:{s},op_number:{d},value:{d})", .{ v.line, v.message_id, if (v.parse_as == .u32) "U32" else "BigInt", v.op_aux_no, v.value }),
        .mapped => try location(arena, w, inst, null),
        .load => |l| {
            try w.print("LOAD(line:{d},template_id:{d},address_type:", .{ l.line, l.message_id });
            try address(arena, w, l.address);
            try w.writeAll(",src:");
            try location(arena, w, l.location, l.address);
            try w.writeByte(')');
        },
        .store => |s| {
            try w.print("STORE(line:{d},template_id:{d},dest_type:", .{ s.line, s.message_id });
            try address(arena, w, s.address);
            try w.writeAll(",dest:");
            try location(arena, w, s.location, s.address);
            try w.writeAll(",src:");
            try bucket(arena, w, s.src);
            try w.writeByte(')');
        },
        .compute => |c| {
            try w.print("COMPUTE(line:{d},template_id:{d},op_number:{d},op:", .{ c.line, c.message_id, c.op_aux_no });
            if (c.op == .eq) try w.print("EQ(Single({d}))", .{c.eq_size}) else try w.writeAll(c.op.text());
            try w.writeAll(",stack:");
            for (c.stack) |s| {
                try bucket(arena, w, s);
                try w.writeByte(';');
            }
            try w.writeByte(')');
        },
        .call => |c| {
            try w.print("CALL(line:{d},template_id:{d},id:{s},return_type:", .{ c.line, c.message_id, c.symbol });
            if (c.final == null) try w.print("Intermediate({d})", .{c.op_aux_no}) else try w.writeAll("Final");
            try w.writeAll(",args:");
            for (c.arguments) |a| {
                try bucket(arena, w, a);
                try w.writeByte(',');
            }
            try w.writeByte(')');
        },
        .branch => |b| {
            try w.print("IF(line:{d},template_id:{d},cond:", .{ b.line, b.message_id });
            try bucket(arena, w, b.cond);
            try w.writeAll(",if:");
            try list(arena, w, b.yes);
            try w.writeAll(",else:");
            try list(arena, w, b.no);
            try w.writeByte(')');
        },
        .loop => |l| {
            try w.print("LOOP(line:{d},template_id:{d},cond:", .{ l.line, l.message_id });
            try bucket(arena, w, l.cond);
            try w.writeAll(",body:");
            try list(arena, w, l.body);
            try w.writeByte(')');
        },
        .@"return" => |r| {
            try w.print("RETURN(line: {d},template_id: {d},value: ", .{ r.line, r.message_id });
            try bucket(arena, w, r.value);
            try w.writeByte(')');
        },
        .assert => |a| {
            try w.print("ASSERT(line: {d},template_id: {d},evaluate: ", .{ a.line, a.message_id });
            try bucket(arena, w, a.evaluate);
            try w.writeByte(')');
        },
        // One `LOG(...)` per expression argument, none for a string.
        .log => |l| for (l.args) |arg| switch (arg) {
            .exp => |e| {
                try w.print("LOG(line: {d},template_id: {d},evaluate: ", .{ l.line, l.message_id });
                try bucket(arena, w, e);
                try w.writeByte(')');
            },
            .string => {},
        },
        .create => |c| {
            try w.print("CREATE_CMP(line:0,template_id:{d},name:{s},id_no:", .{ c.message_id, c.symbol });
            try bucket(arena, w, c.cmp);
            try w.writeByte(')');
        },
    }
}

fn list(arena: std.mem.Allocator, w: *Writer, code: []const *Inst) Writer.Error!void {
    for (code) |i| {
        try bucket(arena, w, i);
        try w.writeByte(';');
    }
}

/// `AddressType::to_string`.
fn address(arena: std.mem.Allocator, w: *Writer, a: ir.Address) Writer.Error!void {
    switch (a) {
        .variable => try w.writeAll("VARIABLE"),
        .signal => try w.writeAll("SIGNAL"),
        .subcmp => |s| {
            try w.writeAll("SUBCOMPONENT:");
            try bucket(arena, w, s.cmp);
            try w.writeByte(':');
            if (!s.input) return w.writeAll("NO_INPUT");
            const status = switch (s.status) {
                .last => "LAST",
                .no_last => "NO_LAST",
                .unknown => "UNKNOWN",
            };
            try w.print("status {s} needs decrement {}", .{ status, s.needs_decrement });
        },
    }
}

/// `LocationRule::to_string`: `Indexed` names the subcomponent's template instance, `Mapped` lists its
/// accesses with Rust's `{:?}` of a `Vec<String>`.
fn location(arena: std.mem.Allocator, w: *Writer, inst: *const Inst, a: ?ir.Address) Writer.Error!void {
    switch (inst.*) {
        .mapped => |m| {
            try w.print("MAPPED: ({d}, [", .{m.signal_code});
            for (m.accesses, 0..) |access, k| {
                if (k > 0) try w.writeAll(", ");
                try w.writeByte('"');
                // The access's text, escaped as `str::escape_debug` does.
                var text: Writer.Allocating = .init(arena);
                switch (access) {
                    .indexed => |i| {
                        try text.writer.print("Indexed({d},", .{i.symbol_dim});
                        for (i.indexes) |index| try bucket(arena, &text.writer, index);
                        try text.writer.writeByte(')');
                    },
                    .qualified => |field| try text.writer.print("field({d})", .{field}),
                }
                for (text.written()) |c| switch (c) {
                    '"' => try w.writeAll("\\\""),
                    '\\' => try w.writeAll("\\\\"),
                    '\n' => try w.writeAll("\\n"),
                    '\r' => try w.writeAll("\\r"),
                    '\t' => try w.writeAll("\\t"),
                    else => try w.writeByte(c),
                };
                try w.writeByte('"');
            }
            try w.writeAll("])");
        },
        else => {
            try w.writeAll("INDEXED: (");
            try bucket(arena, w, inst);
            const header = if (a) |known| switch (known) {
                .subcmp => |s| s.header,
                else => "",
            } else "";
            try w.print(", {s})", .{if (header.len > 0) header else "NONE"});
        },
    }
}
