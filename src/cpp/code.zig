//! The `<stem>.cpp` text: each bucket's `produce_c` (compiler/src/intermediate_representation), the template
//! and function bodies (circuit_design/template.rs, function.rs) and `Circuit::write_c` (circuit.rs), over
//! B39's IR. A template that is `parallel`, or created by a `parallel` call, gets `_create_parallel` and
//! `_run_parallel`, its body produced with `parallel` set (B40b).
const std = @import("std");
const wasm = @import("wasm");

const ir = wasm.ir;
const Inst = ir.Inst;
const Allocator = std.mem.Allocator;

/// Lines as `merge_code` joins them, each followed by a newline: a body's text is written once, in place.
const Lines = struct {
    text: std.ArrayList(u8) = .empty,

    const empty: Lines = .{};

    fn line(self: *Lines, a: Allocator, text: []const u8) Error!void {
        try self.text.ensureUnusedCapacity(a, text.len + 1);
        self.text.appendSliceAssumeCapacity(text);
        self.text.appendAssumeCapacity('\n');
    }

    fn print(self: *Lines, a: Allocator, comptime fmt: []const u8, args: anytype) Error!void {
        try self.text.print(a, fmt ++ "\n", args);
    }

    fn lines(self: *Lines, a: Allocator, list: []const []const u8) Error!void {
        for (list) |text| try self.line(a, text);
    }

    fn extend(self: *Lines, a: Allocator, other: Lines) Error!void {
        try self.text.appendSlice(a, other.text.items);
    }
};

pub const Error = error{OutOfMemory};

/// An `extern_c` custom template's call (template.rs `is_extern_c`): its arguments, each value by its
/// constant's index, and its io signals, outputs first, by position and lengths.
pub const ExternC = struct {
    arguments: []const struct { name: []const u8, dims: []const usize, constants: []const usize },
    signals: []const struct { name: []const u8, position: usize, dims: []const usize },
};

pub const Template = struct {
    header: []const u8,
    name: []const u8,
    extern_c: ?ExternC = null,
    id: usize,
    inputs: usize,
    number_of_components: usize,
    var_stack_depth: usize,
    expression_depth: usize,
    code: []const *Inst,
    outputs: usize = 0,
    /// `is_parallel || is_parallel_component`, and `!is_parallel && is_not_parallel_component`.
    parallel: bool = false,
    sequential: bool = true,
    has_parallel_sub_cmp: bool = false,
};

pub const Function = struct {
    header: []const u8,
    name: []const u8,
    var_stack_depth: usize,
    expression_depth: usize,
    code: []const *Inst,
};

pub const Circuit = struct {
    main_header: []const u8,
    main_inputs: usize,
    main_outputs: usize,
    total_signals: usize,
    number_of_components: usize,
    input_hashmap_size: usize,
    witness_size: usize,
    constants: usize,
    io_map_size: usize,
    bus_instances: usize = 0,
    /// The reference never sets it: `run` calls main's sequential functions even when only the parallel
    /// ones exist (a `template parallel` main).
    main_is_parallel: bool = false,
    /// `size_32_bit <= 2` includes `fr.hpp` in the circuit file.
    small_field: bool,
    /// The goldilocks producer: field elements are `u64` values, constants `ull` literals.
    goldilocks: bool = false,
    /// The constants' decimal residues, in `FieldTracker` order (goldilocks inlines them).
    constant_values: []const []const u8 = &.{},
    sanity_check: u2,
    strings: []const []const u8,
    templates: []const Template,
    functions: []const Function,
};

/// `build_callable` up to its body, which the caller writes before `callableEnd`.
fn callableStart(a: Allocator, out: *Lines, header: []const u8, params: []const []const u8) Error!void {
    try out.text.print(a, "{s}({s}){{\n", .{ header, try std.mem.join(a, ",", params) });
}

fn callableEnd(a: Allocator, out: *Lines) Error!void {
    try out.text.appendSlice(a, "}\n");
}

/// `build_conditional` without an else branch, over the body's merged text.
fn conditional(a: Allocator, cond: []const u8, body: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(a, "if({s}){{\n{s}\n}}", .{ cond, body });
}

fn setList(a: Allocator, items: []const usize) Error![]const u8 {
    if (items.len == 0) return "{}";
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    for (items, 0..) |item, k| {
        if (k > 0) try out.append(a, ',');
        try out.print(a, "{d}", .{item});
    }
    try out.append(a, '}');
    return out.items;
}

fn frOp(op: ir.Op) []const u8 {
    return switch (op) {
        .add => "Fr_add",
        .div => "Fr_div",
        .mul => "Fr_mul",
        .sub => "Fr_sub",
        .pow => "Fr_pow",
        .int_div => "Fr_idiv",
        .mod => "Fr_mod",
        .shift_l => "Fr_shl",
        .shift_r => "Fr_shr",
        .lesser_eq => "Fr_leq",
        .greater_eq => "Fr_geq",
        .lesser => "Fr_lt",
        .greater => "Fr_gt",
        .eq => "Fr_eq",
        .not_eq => "Fr_neq",
        .bool_or => "Fr_lor",
        .bool_and => "Fr_land",
        .bit_or => "Fr_bor",
        .bit_and => "Fr_band",
        .bit_xor => "Fr_bxor",
        .prefix_sub => "Fr_neg",
        .bool_not => "Fr_lnot",
        .complement => "Fr_bnot",
        .to_address, .mul_address, .add_address => unreachable,
    };
}

const subcomponent_counter = "ctx->componentMemory[mySubcomponents[cmp_index_ref]].inputCounter";

/// The four lines that start a subcomponent's thread; `gap` is the spacing after `return`, which differs
/// between circom's buckets.
fn threadStart(a: Allocator, out: *Lines, name: []const u8, gap: []const u8) Error!void {
    try out.print(a, "ctx->componentMemory[ctx_index].sbct[cmp_index_ref] = std::thread({s},mySubcomponents[cmp_index_ref],ctx);", .{name});
    try out.line(a, "std::unique_lock<std::mutex> lkt(ctx->numThreadMutex);");
    try out.print(a, "ctx->ntcvs.wait(lkt, [ctx]() {{return{s}ctx->numThread <  ctx->maxThread; }});", .{gap});
    try out.line(a, "ctx->numThread++;");
}

const Producer = struct {
    a: Allocator,
    circuit: *const Circuit,
    /// The body being produced is a `_run_parallel`.
    parallel: bool = false,
    /// A `log` argument is being produced: `set_arena_size::visit_log` sizes a clone, so its calls keep
    /// `translate.rs`'s arena of 200.
    in_log: bool = false,

    /// A parallel run announces `size` outputs from `index` on (a single one without `+i`).
    fn announce(self: *Producer, out: *Lines, index: []const u8, each: bool) Error!void {
        const at = if (each) try std.fmt.allocPrint(self.a, "{s}+i", .{index}) else index;
        try self.print(out, "ctx->componentMemory[ctx_index].mutexes[{s}].lock();", .{at});
        try self.print(out, "ctx->componentMemory[ctx_index].outputIsSet[{s}]=true;", .{at});
        try self.print(out, "ctx->componentMemory[ctx_index].mutexes[{s}].unlock();", .{at});
        try self.print(out, "ctx->componentMemory[ctx_index].cvs[{s}].notify_all();", .{at});
    }

    /// Waits for `size` outputs of a parallel subcomponent from `src` on, after the caller's opening brace.
    fn awaitOutputs(self: *Producer, out: *Lines, src: []const u8, size: []const u8) Error!void {
        try self.print(out, "int aux2 = {s};", .{src});
        try self.print(out, "for (int i = 0; i < {s}; i++) {{", .{size});
        try self.push(out, "ctx->numThreadMutex.lock();");
        try self.push(out, "ctx->numThread--;");
        try self.push(out, "ctx->numThreadMutex.unlock();");
        try self.push(out, "ctx->ntcvs.notify_one();");
        try self.push(out, "std::unique_lock<std::mutex> lk(ctx->componentMemory[mySubcomponents[cmp_index_ref_load]].mutexes[aux2 + i]);");
        try self.push(out, "ctx->componentMemory[mySubcomponents[cmp_index_ref_load]].cvs[aux2 + i].wait(lk, [ctx,mySubcomponents,cmp_index_ref_load,aux2, i]() {return ctx->componentMemory[mySubcomponents[cmp_index_ref_load]].outputIsSet[aux2 + i];});");
        try self.push(out, "std::unique_lock<std::mutex> lkt(ctx->numThreadMutex);");
        try self.push(out, "ctx->ntcvs.wait(lkt, [ctx]() {return ctx->numThread <  ctx->maxThread; });");
        try self.push(out, "ctx->numThread++;");
        try self.push(out, "}");
        try self.push(out, "}");
    }

    fn print(self: *Producer, out: *Lines, comptime fmt: []const u8, args: anytype) Error!void {
        try out.print(self.a, fmt, args);
    }

    fn push(self: *Producer, out: *Lines, line: []const u8) Error!void {
        try out.line(self.a, line);
    }

    fn arenaSize(self: *Producer, symbol: []const u8) usize {
        if (self.in_log) return 200;
        for (self.circuit.functions) |f| if (std.mem.eql(u8, f.header, symbol)) return f.var_stack_depth;
        return 0;
    }

    /// `produce_c`: appends the prologue to `out` and returns the result expression.
    fn produce(self: *Producer, out: *Lines, inst: *const Inst) Error![]const u8 {
        const a = self.a;
        switch (inst.*) {
            .value => |v| return switch (v.parse_as) {
                .u32 => std.fmt.allocPrint(a, "{d}", .{v.value}),
                .bigint => if (self.circuit.goldilocks)
                    std.fmt.allocPrint(a, "{s}ull", .{self.circuit.constant_values[v.value]})
                else
                    std.fmt.allocPrint(a, "&circuitConstants[{d}]", .{v.value}),
            },
            .mapped => unreachable,
            .compute => |c| return self.compute(out, c),
            .load => |l| return self.load(out, l),
            .store => |s| {
                try self.store(out, s);
                return "";
            },
            .branch => |b| {
                const cond = try self.produce(out, b.cond);
                try out.text.print(a, "if(Fr_isTrue({s})){{\n", .{cond});
                const start = out.text.items.len;
                for (b.yes) |i| _ = try self.produce(out, i);
                // `merge_code` of no lines is one newline.
                if (out.text.items.len == start) try out.text.append(a, '\n');
                try out.text.append(a, '}');
                // Every line ends in a newline, so an else branch without lines left only its opening.
                const opening = "else{\n";
                const mark = out.text.items.len;
                try out.text.appendSlice(a, opening);
                for (b.no) |i| _ = try self.produce(out, i);
                if (out.text.items.len == mark + opening.len) out.text.shrinkRetainingCapacity(mark) else try out.text.append(a, '}');
                try out.text.append(a, '\n');
                return "";
            },
            .loop => |l| {
                var cond_code: Lines = .empty;
                const cond = try self.produce(&cond_code, l.cond);
                try out.extend(a, cond_code);
                try out.text.print(a, "while(Fr_isTrue({s})){{\n", .{cond});
                const start = out.text.items.len;
                for (l.body) |i| _ = try self.produce(out, i);
                try out.extend(a, cond_code);
                if (out.text.items.len == start) try out.text.append(a, '\n');
                try out.text.appendSlice(a, "}\n");
                return "";
            },
            .assert => |s| {
                if (s.constraint and self.circuit.sanity_check < 1) return "";
                try self.push(out, "{");
                const value = try self.produce(out, s.evaluate);
                try self.print(out, "if (!Fr_isTrue({s})) std::cout << \"Failed assert in template/function \" << myTemplateName << \" line {d}. \" <<  \"Followed trace of components: \" << ctx->getTrace(myId) << std::endl;", .{ value, s.line });
                try self.print(out, "assert(Fr_isTrue({s}));", .{value});
                try self.push(out, "}");
                return "";
            },
            .log => |l| {
                for (l.args, 0..) |arg, k| {
                    switch (arg) {
                        .exp => |e| {
                            const value = blk: {
                                const saved = self.in_log;
                                self.in_log = true;
                                defer self.in_log = saved;
                                break :blk try self.produce(out, e);
                            };
                            try self.push(out, "{");
                            try self.print(out, "char* temp = Fr_element2str({s});", .{value});
                            try self.push(out, "printf(\"%s\",temp);");
                            try self.push(out, "delete [] temp;");
                            try self.push(out, "}");
                        },
                        .string => |id| {
                            try self.push(out, "{");
                            try self.print(out, "printf(\"{s}\");", .{self.circuit.strings[id]});
                            try self.push(out, "}");
                        },
                    }
                    if (k != l.args.len - 1) {
                        try self.push(out, "{");
                        try self.push(out, "printf(\" \");");
                        try self.push(out, "}");
                    }
                }
                try self.push(out, "{");
                try self.push(out, "printf(\"\\n\");");
                try self.push(out, "}");
                return "";
            },
            .create => |c| {
                try self.create(out, c);
                return "";
            },
            .call => |c| return self.call(out, c),
            .@"return" => |r| {
                try self.push(out, "// return bucket");
                const src = try self.produce(out, r.value);
                if (r.size > 1 and self.circuit.goldilocks) {
                    try self.print(out, "Fr_copyn(&destination,&{s},std::min({d},destination_size));", .{ src, r.size });
                } else if (r.size > 1) {
                    try self.print(out, "Fr_copyn(destination,{s},std::min({d},destination_size));", .{ src, r.size });
                } else try self.print(out, "Fr_copy(destination,{s});", .{src});
                try self.push(out, "return;");
                return "";
            },
        }
    }

    fn compute(self: *Producer, out: *Lines, c: anytype) Error![]const u8 {
        const a = self.a;
        var operands: std.ArrayList([]const u8) = .empty;
        for (c.stack) |s| try operands.append(a, try self.produce(out, s));
        switch (c.op) {
            .add_address => return std.fmt.allocPrint(a, "({s} + {s})", .{ operands.items[0], operands.items[1] }),
            .mul_address => return std.fmt.allocPrint(a, "({s} * {s})", .{ operands.items[0], operands.items[1] }),
            .to_address => return std.fmt.allocPrint(a, "Fr_toInt({s})", .{try std.mem.join(a, ",", operands.items)}),
            // Goldilocks operations are expressions over `u64` values.
            .eq => if (self.circuit.goldilocks) {
                const size = try self.sizeOption(out, "size_eq", c.eq_size, c.eq_multiple, "cmp_index_ref_load");
                if (!std.mem.eql(u8, size, "1")) return std.fmt.allocPrint(a, "Fr_eq(&{s},&{s},{s})", .{ operands.items[0], operands.items[1], size });
                return std.fmt.allocPrint(a, "Fr_eq({s})", .{try std.mem.join(a, ",", operands.items)});
            },
            else => if (self.circuit.goldilocks) return std.fmt.allocPrint(a, "{s}({s})", .{ frOp(c.op), try std.mem.join(a, ",", operands.items) }),
        }
        switch (c.op) {
            .add_address, .mul_address, .to_address => unreachable,
            .eq => {
                const result = try std.fmt.allocPrint(a, "&expaux[{d}]", .{c.op_aux_no});
                try self.push(out, "{{");
                try self.print(out, "Fr_eq({s},{s}); // line circom {d}", .{ result, try std.mem.join(a, ",", operands.items), c.line });
                const size = try self.sizeOption(out, "size_eq", c.eq_size, c.eq_multiple, "cmp_index_ref_load");
                if (!std.mem.eql(u8, size, "1")) {
                    try self.push(out, "index_multiple_eq = 1;");
                    try self.print(out, "while(index_multiple_eq < {s} && Fr_isTrue({s})) {{", .{ size, result });
                    var shifted: std.ArrayList([]const u8) = .empty;
                    for (operands.items) |o| try shifted.append(a, try std.fmt.allocPrint(a, "{s} + index_multiple_eq", .{o}));
                    try self.print(out, "Fr_eq({s},{s}); // line circom {d}", .{ result, try std.mem.join(a, ",", shifted.items), c.line });
                    try self.push(out, "index_multiple_eq++;");
                    try self.push(out, "}");
                }
                try self.push(out, "}}");
                return result;
            },
            else => {
                const result = try std.fmt.allocPrint(a, "&expaux[{d}]", .{c.op_aux_no});
                try self.print(out, "{s}({s},{s}); // line circom {d}", .{ frOp(c.op), result, try std.mem.join(a, ",", operands.items), c.line });
                return result;
            },
        }
    }

    fn load(self: *Producer, out: *Lines, l: anytype) Error![]const u8 {
        const a = self.a;
        var cmp: []const u8 = "";
        if (l.address == .subcmp) cmp = try self.produce(out, l.address.subcmp.cmp);
        const src = if (l.location.* == .mapped) blk: {
            const m = l.location.mapped;
            const def = try std.fmt.allocPrint(a, "ctx->templateInsId2IOSignalInfo[ctx->componentMemory[mySubcomponents[{s}]].templateId].defs[{d}]", .{ cmp, m.signal_code });
            var access = try std.fmt.allocPrint(a, "{s}.offset", .{def});
            var cur_def = def;
            for (m.accesses) |item| switch (item) {
                .indexed => |ix| {
                    var index = try self.produce(out, ix.indexes[0]);
                    for (ix.indexes[1..], 1..) |i, k| {
                        const next = try self.produce(out, i);
                        index = try std.fmt.allocPrint(a, "({s})*({s}.lengths[{d}])+{s}", .{ index, cur_def, k - 1, next });
                    }
                    if (ix.symbol_dim > ix.indexes.len) {
                        try self.print(out, "//There is a difference {d};", .{ix.symbol_dim - ix.indexes.len});
                        for (ix.indexes.len..ix.symbol_dim) |k| index = try std.fmt.allocPrint(a, "{s}*{s}.lengths[{d}]", .{ index, cur_def, k - 1 });
                    }
                    access = try std.fmt.allocPrint(a, "{s}+({s})*{s}.size", .{ access, index, cur_def });
                },
                .qualified => |field| {
                    cur_def = try std.fmt.allocPrint(a, "ctx->busInsId2FieldInfo[{s}.busId].defs[{d}]", .{ cur_def, field });
                    access = try std.fmt.allocPrint(a, "{s}+{s}.offset", .{ access, cur_def });
                },
            };
            break :blk access;
        } else try self.produce(out, l.location);
        const amp = self.reference();
        return switch (l.address) {
            .variable => std.fmt.allocPrint(a, "{s}lvar[{s}]", .{ amp, src }),
            .signal => std.fmt.allocPrint(a, "{s}signalValues[mySignalStart + {s}]", .{ amp, src }),
            .subcmp => |sub| blk: {
                try self.print(out, "cmp_index_ref_load = {s};", .{cmp});
                try self.print(out, "cmp_index_ref_load = {s};", .{cmp});
                if (sub.output) {
                    if (sub.parallel) |uniform| {
                        if (uniform) {
                            try self.push(out, "{");
                            try self.awaitOutputs(out, src, try self.sizeOption(out, "size_load", l.size, l.multiple, cmp));
                        }
                    } else {
                        const size = try self.sizeOption(out, "size_load", l.size, l.multiple, cmp);
                        try self.print(out, "if (mySubcomponentsParallel[{s}]){{", .{cmp});
                        try self.push(out, "{");
                        try self.awaitOutputs(out, src, size);
                        try self.push(out, "}");
                    }
                }
                break :blk std.fmt.allocPrint(a, "{s}ctx->signalValues[ctx->componentMemory[mySubcomponents[{s}]].signalStart + {s}]", .{ amp, cmp, src });
            },
        };
    }

    /// A `SizeOption` as C: a number, or for a mixed component signal a map `name` from template instance to
    /// size, declared in `out`, indexed by the template of the subcomponent in slot `cmp`.
    fn sizeOption(self: *Producer, out: *Lines, name: []const u8, size: usize, sizes: ir.Sizes, cmp: []const u8) Error![]const u8 {
        if (sizes.len == 0) return std.fmt.allocPrint(self.a, "{d}", .{size});
        var list: std.ArrayList(u8) = .empty;
        try list.append(self.a, '{');
        for (sizes, 0..) |entry, k| try list.print(self.a, "{s}{{{d},{d}}}", .{ if (k > 0) "," else "", entry[0], entry[1] });
        try list.append(self.a, '}');
        try self.print(out, "std::map<int,int> {s} {s};", .{ name, list.items });
        return std.fmt.allocPrint(self.a, "{s}[ctx->componentMemory[mySubcomponents[{s}]].templateId]", .{ name, cmp });
    }

    /// The destination of a store or call: its prologue goes to `out`; returns the index and, for a
    /// subcomponent, the template header expression `_run` is called by.
    fn destination(self: *Producer, out: *Lines, location: *const Inst) Error!struct { []const u8, ?[]const u8 } {
        const a = self.a;
        if (location.* != .mapped) return .{ try self.produce(out, location), null };
        const m = location.mapped;
        const template_id = "ctx->componentMemory[mySubcomponents[cmp_index_ref]].templateId";
        var access = try std.fmt.allocPrint(a, "ctx->templateInsId2IOSignalInfo[{s}].defs[{d}].offset", .{ template_id, m.signal_code });
        if (m.accesses.len > 0) {
            try self.push(out, "{");
            try self.print(out, "uint map_accesses_aux[{d}];", .{m.accesses.len});
            try self.push(out, "{");
            try self.print(out, "IOFieldDef *cur_def = &(ctx->templateInsId2IOSignalInfo[{s}].defs[{d}]);", .{ template_id, m.signal_code });
            for (m.accesses, 0..) |item, position| {
                switch (item) {
                    .indexed => |ix| {
                        try self.push(out, "{");
                        try self.print(out, "uint map_index_aux[{d}];", .{ix.indexes.len});
                        const first = try self.produce(out, ix.indexes[0]);
                        try self.print(out, "map_index_aux[0]={s};", .{first});
                        var index: []const u8 = "map_index_aux[0]";
                        for (ix.indexes[1..], 1..) |i, k| {
                            const next = try self.produce(out, i);
                            try self.print(out, "map_index_aux[{d}]={s};", .{ k, next });
                            index = try std.fmt.allocPrint(a, "({s})*cur_def->lengths[{d}]+map_index_aux[{d}]", .{ index, k - 1, k });
                        }
                        if (ix.symbol_dim > ix.indexes.len) {
                            try self.print(out, "//There is a difference {d};", .{ix.symbol_dim - ix.indexes.len});
                            for (ix.indexes.len..ix.symbol_dim) |k| index = try std.fmt.allocPrint(a, "{s}*cur_def->lengths[{d}]", .{ index, k - 1 });
                        }
                        try self.print(out, "map_accesses_aux[{d}] = {s}*cur_def->size;", .{ position, index });
                        try self.push(out, "}");
                    },
                    .qualified => |field| {
                        try self.print(out, "cur_def = &(ctx->busInsId2FieldInfo[cur_def->busId].defs[{d}]);", .{field});
                        try self.print(out, "map_accesses_aux[{d}] = cur_def->offset;", .{position});
                    },
                }
                access = try std.fmt.allocPrint(a, "{s}+map_accesses_aux[{d}]", .{ access, position });
            }
            try self.push(out, "}");
        }
        return .{ access, template_id };
    }

    /// `&` before a field element's storage, which goldilocks reads and writes as a `u64` value.
    fn reference(self: *Producer) []const u8 {
        return if (self.circuit.goldilocks) "" else "&";
    }

    fn target(self: *Producer, address: ir.Address, index: []const u8) Error![]const u8 {
        const amp = self.reference();
        return switch (address) {
            .variable => std.fmt.allocPrint(self.a, "{s}lvar[{s}]", .{ amp, index }),
            .signal => std.fmt.allocPrint(self.a, "{s}signalValues[mySignalStart + {s}]", .{ amp, index }),
            .subcmp => std.fmt.allocPrint(self.a, "{s}ctx->signalValues[ctx->componentMemory[mySubcomponents[cmp_index_ref]].signalStart + {s}]", .{ amp, index }),
        };
    }

    /// After a store into a subcomponent input: the counter update and, on the last input, the run.
    /// `gap` is the spacing a call bucket's thread start has after `return` when the component is known to
    /// run in parallel.
    fn runSubcomponent(self: *Producer, out: *Lines, address: ir.Address, size: []const u8, mapped: ?[]const u8, gap: []const u8) Error!void {
        if (address != .subcmp or !address.subcmp.input) return;
        const sub = address.subcmp;
        const sanity = self.circuit.sanity_check;
        if (sub.status == .no_last) {
            if (sub.needs_decrement or sanity >= 2) {
                try self.push(out, "// no need to run sub component");
                try self.print(out, "{s} -= {s};", .{ subcomponent_counter, size });
                if (sanity >= 2) try self.print(out, "assert({s} > 0);", .{subcomponent_counter});
            }
            return;
        }
        const run = if (mapped) |id|
            try std.fmt.allocPrint(self.a, "(*_functionTable[{s}])(mySubcomponents[cmp_index_ref],ctx);", .{id})
        else
            try std.fmt.allocPrint(self.a, "{s}_run(mySubcomponents[cmp_index_ref],ctx);", .{sub.header});
        const run_parallel = if (mapped) |id|
            try std.fmt.allocPrint(self.a, "(*_functionTableParallel[{s}])", .{id})
        else
            try std.fmt.allocPrint(self.a, "{s}_run_parallel", .{sub.header});
        const uniform = sub.parallel orelse {
            // Known only when the component is created: both cases, chosen at run time.
            const decrease = try std.fmt.allocPrint(self.a, "{s} -= {s}", .{ subcomponent_counter, size });
            try self.push(out, "if (mySubcomponentsParallel[cmp_index_ref]){");
            for ([_]bool{ true, false }) |threaded| {
                var instructions: Lines = .empty;
                if (threaded) try threadStart(self.a, &instructions, run_parallel, " ") else try instructions.line(self.a, run);
                if (sub.status == .last) {
                    try self.push(out, "// need to run sub component");
                    if (sub.needs_decrement or sanity >= 2) {
                        try self.print(out, "{s};", .{decrease});
                        if (sanity >= 2) try self.print(out, "assert(!({s}));", .{subcomponent_counter});
                    }
                    try out.extend(self.a, instructions);
                } else {
                    try self.push(out, "// run sub component if needed");
                    try self.push(out, try conditional(self.a, try std.fmt.allocPrint(self.a, "!({s})", .{decrease}), instructions.text.items));
                }
                try self.push(out, if (threaded) "} else {" else "}");
            }
            return;
        };
        if (uniform) {
            var instructions: Lines = .empty;
            try threadStart(self.a, &instructions, run_parallel, gap);
            if (sub.status == .unknown) {
                try self.push(out, "// run sub component if needed");
                try self.push(out, try conditional(self.a, try std.fmt.allocPrint(self.a, "!({s} -= {s})", .{ subcomponent_counter, size }), instructions.text.items));
                return;
            }
            try self.push(out, "// need to run sub component");
            if (sanity >= 2) {
                try self.print(out, "{s} -= {s};", .{ subcomponent_counter, size });
                try self.print(out, "assert(!({s}));", .{subcomponent_counter});
            }
            try out.extend(self.a, instructions);
            return;
        }
        if (sub.status == .unknown) {
            try self.push(out, "// run sub component if needed");
            try self.push(out, try conditional(self.a, try std.fmt.allocPrint(self.a, "!({s} -= {s})", .{ subcomponent_counter, size }), try std.fmt.allocPrint(self.a, "{s}\n", .{run})));
            return;
        }
        try self.push(out, "// need to run sub component");
        if (sanity >= 2) {
            try self.print(out, "{s} -= {s};", .{ subcomponent_counter, size });
            try self.print(out, "assert(!({s}));", .{subcomponent_counter});
        }
        try self.push(out, run);
    }

    fn store(self: *Producer, out: *Lines, s: anytype) Error!void {
        const a = self.a;
        if (s.address == .subcmp) {
            const cmp = try self.produce(out, s.address.subcmp.cmp);
            try self.push(out, "{");
            try self.print(out, "uint cmp_index_ref = {s};", .{cmp});
        }
        const src_cmp = if (s.src_cmp) |c| try self.produce(out, c) else "";
        const dest_size = try self.sizeOption(out, "size_store", s.size, s.multiple, "cmp_index_ref");
        const src_size = try self.sizeOption(out, "size_src_store", s.src_size, s.src_multiple, src_cmp);
        const size = if (s.multiple.len == 0 and s.src_multiple.len == 0)
            try std.fmt.allocPrint(a, "{d}", .{@min(s.size, s.src_size)})
        else
            try std.fmt.allocPrint(a, "std::min({s}, {s})", .{ dest_size, src_size });
        const index, const mapped = try self.destination(out, s.location);
        const dest = try self.target(s.address, index);
        const goldilocks = self.circuit.goldilocks;
        // A parallel run announces each output it stores.
        const announced = self.parallel and s.address == .signal and s.dest_is_output;
        if (announced) try self.push(out, "{");
        if (!goldilocks) {
            try self.push(out, "{");
            try self.print(out, "PFrElement aux_dest = {s};", .{dest});
        }
        try self.push(out, "// load src");
        const src = try self.produce(out, s.src);
        try self.push(out, "// end load src");
        if (!std.mem.eql(u8, size, "1") and !std.mem.eql(u8, size, "0")) {
            if (goldilocks) {
                try self.print(out, "Fr_copyn(&{s},&{s},{s});", .{ dest, src, size });
            } else try self.print(out, "Fr_copyn(aux_dest,{s},{s});", .{ src, size });
            if (announced) {
                try self.push(out, "{");
                try self.print(out, "for (int i = 0; i < {s}; i++) {{", .{size});
                try self.announce(out, index, true);
                try self.push(out, "}");
                try self.push(out, "}");
                try self.push(out, "}");
            }
        } else {
            if (goldilocks) {
                try self.print(out, "{s} = {s};", .{ dest, src });
            } else try self.print(out, "Fr_copy(aux_dest,{s});", .{src});
            if (announced) {
                try self.announce(out, index, false);
                try self.push(out, "}");
            }
        }
        if (!goldilocks) try self.push(out, "}");
        try self.runSubcomponent(out, s.address, size, mapped, " ");
        if (s.location.* == .mapped and s.location.mapped.accesses.len > 0) try self.push(out, "}");
        if (s.address == .subcmp) try self.push(out, "}");
    }

    fn call(self: *Producer, out: *Lines, c: Inst.Call) Error![]const u8 {
        const a = self.a;
        try self.push(out, "{\n");
        try self.push(out, "// start of call bucket");
        const goldilocks = self.circuit.goldilocks;
        const amp = self.reference();
        try self.print(out, "{s} lvarcall[{d}];", .{ if (goldilocks) "u64" else "FrElement", self.arenaSize(c.symbol) });
        var count: usize = 0;
        for (c.arguments, c.argument_sizes, 0..) |argument, size, k| {
            try self.print(out, "// copying argument {d}", .{k});
            const src = try self.produce(out, argument);
            if (size > 1 and goldilocks) {
                try self.print(out, "Fr_copyn(&lvarcall[{d}],&{s},{d});", .{ count, src, size });
            } else if (size > 1) {
                try self.print(out, "Fr_copyn(&lvarcall[{d}],{s},{d});", .{ count, src, size });
            } else try self.print(out, "Fr_copy({s}lvarcall[{d}],{s});", .{ amp, count, src });
            try self.print(out, "// end copying argument {d}", .{k});
            count += size;
        }
        var result: []const u8 = "";
        if (c.final) |f| {
            if (f.address == .subcmp) {
                const cmp = try self.produce(out, f.address.subcmp.cmp);
                try self.push(out, "{");
                try self.print(out, "uint cmp_index_ref = {s};", .{cmp});
            }
            const size = try self.sizeOption(out, "size_store", f.size, f.multiple, "cmp_index_ref");
            const index, const mapped = try self.destination(out, f.location);
            const dest = try self.target(f.address, index);
            try self.print(out, "{s}(ctx,lvarcall,myId,{s},{s});", .{ c.symbol, dest, size });
            if (f.location.* == .mapped and f.location.mapped.accesses.len > 0) try self.push(out, "}");
            if (self.parallel and f.address == .signal and f.dest_is_output) {
                if (!std.mem.eql(u8, size, "0")) {
                    try self.push(out, "{");
                    try self.print(out, "for (int i = 0; i < {s}; i++) {{", .{size});
                    try self.announce(out, index, true);
                    try self.push(out, "}");
                    try self.push(out, "}");
                } else try self.announce(out, index, false);
            }
            try self.runSubcomponent(out, f.address, size, mapped, "  ");
            if (f.address == .subcmp) try self.push(out, "}");
        } else {
            result = try std.fmt.allocPrint(a, "{s}expaux[{d}]", .{ amp, c.op_aux_no });
            try self.print(out, "{s}(ctx,lvarcall,myId,{s},1);", .{ c.symbol, result });
        }
        try self.push(out, "// end call bucket");
        try self.push(out, "}\n");
        return result;
    }

    fn create(self: *Producer, out: *Lines, c: Inst.Create) Error!void {
        const a = self.a;
        const complete = c.defined_positions.len == c.number_of_cmp;
        const index = try self.produce(out, c.cmp);
        try self.push(out, "{");
        var aux_create: []const u8 = index;
        var aux_cmp_num: []const u8 = try std.fmt.allocPrint(a, "{d}+ctx_index+1", .{c.component_offset});
        var csoffset: []const u8 = try std.fmt.allocPrint(a, "mySignalStart+{d}", .{c.signal_offset});
        var offset: []const u8 = "";
        if (c.number_of_cmp > 1) {
            try self.print(out, "uint aux_create = {s};", .{index});
            try self.print(out, "int aux_cmp_num = {s};", .{aux_cmp_num});
            try self.print(out, "uint csoffset = {s};", .{csoffset});
            try self.print(out, "uint aux_dimensions[{d}] = {s};", .{ c.dims.len, try setList(a, c.dims) });
            aux_create = "aux_create";
            aux_cmp_num = "aux_cmp_num";
            csoffset = "csoffset";
            offset = "+ i";
        }
        // Not uniform with respect to parallelism: each position's status, read where it is created.
        const varies = c.uniform_parallel == null;
        if (varies) {
            var flags: std.ArrayList(u8) = .empty;
            try flags.append(a, '{');
            for (c.parallel_positions, 0..) |flag, k| try flags.print(a, "{s}{s}", .{ if (k > 0) "," else "", if (flag) "true" else "false" });
            try flags.append(a, '}');
            try self.print(out, "bool aux_parallel[{d}] = {s};", .{ c.number_of_cmp, if (c.parallel_positions.len == 0) "{}" else flags.items });
        }
        if (complete) {
            if (c.number_of_cmp != 1) {
                try self.print(out, "for (uint i = 0; i < {d}; i++) {{", .{c.number_of_cmp});
                if (varies) try self.push(out, "bool status_parallel = aux_parallel[i];");
            } else if (varies) try self.push(out, "bool status_parallel = aux_parallel[0];");
        } else {
            try self.print(out, "uint aux_positions [{d}]= {s};", .{ c.defined_positions.len, try setList(a, c.defined_positions) });
            if (c.number_of_cmp != 1) {
                try self.print(out, "for (uint i_aux = 0; i_aux < {d}; i_aux++) {{", .{c.defined_positions.len});
                try self.push(out, "uint i = aux_positions[i_aux];");
                if (varies) try self.push(out, "bool status_parallel = aux_parallel[i_aux];");
            } else {
                try self.push(out, "uint i = aux_positions[0];");
                if (varies) try self.push(out, "bool status_parallel = aux_parallel[0];");
            }
        }
        if (c.number_of_cmp > 1) {
            try self.print(out, "std::string new_cmp_name = \"{s}\"+ctx->generate_position_array(aux_dimensions, {d}, i);", .{ c.name, c.dims.len });
        } else try self.print(out, "std::string new_cmp_name = \"{s}\";", .{c.name});
        if (c.uniform_parallel) |uniform| {
            if (c.mixed_not_uniform_parallel) try self.print(out, "mySubcomponentsParallel[{s}{s}] = {s};", .{ aux_create, offset, if (uniform) "true" else "false" });
            try self.print(out, "{s}_create{s}({s},{s},ctx,new_cmp_name,myId);", .{ c.symbol, if (uniform) "_parallel" else "", csoffset, aux_cmp_num });
        } else {
            try self.print(out, "mySubcomponentsParallel[{s}{s}] = status_parallel;", .{ aux_create, offset });
            try self.print(out, "if (status_parallel) {s}_create_parallel({s},{s},ctx,new_cmp_name,myId);", .{ c.symbol, csoffset, aux_cmp_num });
            try self.print(out, "else {s}_create({s},{s},ctx,new_cmp_name,myId);", .{ c.symbol, csoffset, aux_cmp_num });
        }
        try self.print(out, "mySubcomponents[{s}{s}] = {s};", .{ aux_create, offset, aux_cmp_num });
        if (c.number_of_cmp != 1) {
            try self.print(out, "csoffset += {d} ;", .{c.signal_offset_jump});
            try self.print(out, "aux_cmp_num += {d};", .{c.component_offset_jump});
            try self.push(out, "}");
        }
        try self.push(out, "}");
    }

    /// `produce_c_parallel_case`: the template's create and run functions, for threads when `parallel`.
    fn template(self: *Producer, out: *Lines, t: Template, parallel: bool) Error!void {
        const a = self.a;
        self.parallel = parallel;
        defer self.parallel = false;
        const suffix = if (parallel) "_parallel" else "";
        var create_body: Lines = .empty;
        try self.print(&create_body, "ctx->componentMemory[coffset].templateId = {d};", .{t.id});
        try self.print(&create_body, "ctx->componentMemory[coffset].templateName = \"{s}\";", .{t.name});
        try self.push(&create_body, "ctx->componentMemory[coffset].signalStart = soffset;");
        try self.print(&create_body, "ctx->componentMemory[coffset].inputCounter = {d};", .{t.inputs});
        try self.push(&create_body, "ctx->componentMemory[coffset].componentName = componentName;");
        try self.push(&create_body, "ctx->componentMemory[coffset].idFather = componentFather;");
        if (t.number_of_components > 0) {
            try self.print(&create_body, "ctx->componentMemory[coffset].subcomponents = new uint[{d}]{{0}};", .{t.number_of_components});
        } else try self.push(&create_body, "ctx->componentMemory[coffset].subcomponents = new uint[0];");
        if (t.has_parallel_sub_cmp) {
            try self.print(&create_body, "ctx->componentMemory[coffset].sbct = new std::thread[{d}];", .{t.number_of_components});
            try self.print(&create_body, "ctx->componentMemory[coffset].subcomponentsParallel = new bool[{d}];", .{t.number_of_components});
        }
        if (parallel) {
            try self.print(&create_body, "ctx->componentMemory[coffset].outputIsSet = new bool[{d}]();", .{t.outputs});
            try self.print(&create_body, "ctx->componentMemory[coffset].mutexes = new std::mutex[{d}];", .{t.outputs});
            try self.print(&create_body, "ctx->componentMemory[coffset].cvs = new std::condition_variable[{d}];", .{t.outputs});
        }
        if (t.inputs == 0) try self.print(&create_body, "{s}_run(coffset,ctx);", .{t.header});
        try callableStart(a, out, try std.fmt.allocPrint(a, "void {s}_create{s}", .{ t.header, suffix }), &create_params);
        try out.extend(a, create_body);
        try callableEnd(a, out);
        try out.text.append(a, '\n');

        try callableStart(a, out, try std.fmt.allocPrint(a, "void {s}_run{s}", .{ t.header, suffix }), &run_params);
        if (self.circuit.goldilocks) {
            try self.push(out, "u64* signalValues = ctx->signalValues;");
            try self.print(out, "u64 expaux[{d}];", .{t.expression_depth});
            try self.print(out, "u64 lvar[{d}];", .{t.var_stack_depth});
        } else {
            try self.push(out, "FrElement* circuitConstants = ctx->circuitConstants;");
            try self.push(out, "FrElement* signalValues = ctx->signalValues;");
            try self.print(out, "FrElement expaux[{d}];", .{t.expression_depth});
            try self.print(out, "FrElement lvar[{d}];", .{t.var_stack_depth});
        }
        try out.lines(a, &.{
            "u64 mySignalStart = ctx->componentMemory[ctx_index].signalStart;",
            "std::string myTemplateName = ctx->componentMemory[ctx_index].templateName;",
            "std::string myComponentName = ctx->componentMemory[ctx_index].componentName;",
            "u64 myFather = ctx->componentMemory[ctx_index].idFather;",
            "u64 myId = ctx_index;",
            "u32* mySubcomponents = ctx->componentMemory[ctx_index].subcomponents;",
            "bool* mySubcomponentsParallel = ctx->componentMemory[ctx_index].subcomponentsParallel;",
            "std::string* listOfTemplateMessages = ctx->listOfTemplateMessages;",
            "uint sub_component_aux;",
            "uint index_multiple_eq;",
            "int cmp_index_ref_load = -1;",
        });
        if (t.extern_c) |e| {
            try self.push(out, "{");
            var arguments: std.ArrayList([]const u8) = .empty;
            for (e.arguments) |arg| {
                var refs: std.ArrayList([]const u8) = .empty;
                for (arg.constants) |c| try refs.append(a, try std.fmt.allocPrint(a, "&circuitConstants[{d}]", .{c}));
                if (arg.dims.len == 0) {
                    try arguments.append(a, refs.items[0]);
                    continue;
                }
                var dims: std.ArrayList(u8) = .empty;
                for (arg.dims, 0..) |d, k| try dims.print(a, "{s}{d}", .{ if (k > 0) ", " else "", d });
                try self.print(out, "FrElement* arg_{s}[{s}] = {{{s}}};", .{ arg.name, dims.items, try std.mem.join(a, ",", refs.items) });
                try arguments.append(a, try std.fmt.allocPrint(a, "arg_{s}", .{arg.name}));
            }
            for (e.signals) |signal| {
                try self.print(out, "uint size_{s}[{d}] = {s};", .{ signal.name, signal.dims.len, try setList(a, signal.dims) });
                try arguments.append(a, try std.fmt.allocPrint(a, "&signalValues[mySignalStart + {d}]", .{signal.position}));
                try arguments.append(a, try std.fmt.allocPrint(a, "size_{s}", .{signal.name}));
            }
            try self.print(out, "{s}({s});", .{ t.name, try std.mem.join(a, ",", arguments.items) });
            try self.push(out, "}");
        } else for (t.code) |i| _ = try self.produce(out, i);
        // The threads of its subcomponents are joined; a thread announces every output and gives its turn.
        if (t.number_of_components > 0 and t.has_parallel_sub_cmp) {
            try self.push(out, "{");
            try self.print(out, "for (uint i = 0; i < {d}; i++) {{", .{t.number_of_components});
            try self.push(out, "if (ctx->componentMemory[ctx_index].sbct[i].joinable()) {");
            try self.push(out, "ctx->componentMemory[ctx_index].sbct[i].join();");
            try self.push(out, "}");
            try self.push(out, "}");
            try self.push(out, "}");
        }
        if (parallel) {
            try self.print(out, "for (uint i = 0; i < {d}; i++) {{", .{t.outputs});
            try self.push(out, "ctx->componentMemory[ctx_index].mutexes[i].lock();");
            try self.push(out, "ctx->componentMemory[ctx_index].outputIsSet[i]=true;");
            try self.push(out, "ctx->componentMemory[ctx_index].mutexes[i].unlock();");
            try self.push(out, "ctx->componentMemory[ctx_index].cvs[i].notify_all();");
            try self.push(out, "}");
            try self.push(out, "ctx->numThreadMutex.lock();");
            try self.push(out, "ctx->numThread--;");
            try self.push(out, "ctx->numThreadMutex.unlock();");
            try self.push(out, "ctx->ntcvs.notify_one();");
        }
        try self.print(out, "for (uint i = 0; i < {d}; i++){{", .{t.number_of_components});
        try self.push(out, "uint index_subc = ctx->componentMemory[ctx_index].subcomponents[i];");
        try self.push(out, "if (index_subc != 0){");
        if (self.circuit.sanity_check >= 2) try self.push(out, "assert(!(ctx->componentMemory[index_subc].inputCounter));");
        try self.push(out, "release_memory_component(ctx,index_subc);");
        try self.push(out, "}");
        try self.push(out, "}");
        try callableEnd(a, out);
        try out.text.append(a, '\n');
    }

    fn function(self: *Producer, out: *Lines, f: Function) Error!void {
        const params: []const []const u8 = if (self.circuit.goldilocks) &function_params_64 else &function_params;
        try callableStart(self.a, out, try std.fmt.allocPrint(self.a, "void {s}", .{f.header}), params);
        if (self.circuit.goldilocks) {
            try self.print(out, "u64 expaux[{d}];", .{f.expression_depth});
        } else {
            try self.push(out, "FrElement* circuitConstants = ctx->circuitConstants;");
            try self.print(out, "FrElement expaux[{d}];", .{f.expression_depth});
        }
        try self.print(out, "std::string myTemplateName = \"{s}\";", .{f.name});
        try self.push(out, "u64 myId = componentFather;");
        for (f.code) |i| _ = try self.produce(out, i);
        try callableEnd(self.a, out);
        try out.text.append(self.a, '\n');
    }
};

const create_params = [_][]const u8{ "uint soffset", "uint coffset", "Circom_CalcWit* ctx", "std::string componentName", "uint componentFather" };
const run_params = [_][]const u8{ "uint ctx_index", "Circom_CalcWit* ctx" };
const function_params = [_][]const u8{ "Circom_CalcWit* ctx", "FrElement* lvar", "uint componentFather", "FrElement* destination", "int destination_size" };
const function_params_64 = [_][]const u8{ "Circom_CalcWit* ctx", "u64 lvar[]", "uint componentFather", "u64& destination", "int destination_size" };

const release_memory_component = [_][]const u8{
    "void release_memory_component(Circom_CalcWit* ctx, uint pos) {{\n",
    "if (pos != 0){{\n",
    "if(ctx->componentMemory[pos].subcomponents)",
    "delete []ctx->componentMemory[pos].subcomponents;\n",
    "if(ctx->componentMemory[pos].subcomponentsParallel)",
    "delete []ctx->componentMemory[pos].subcomponentsParallel;\n",
    "if(ctx->componentMemory[pos].outputIsSet)",
    "delete []ctx->componentMemory[pos].outputIsSet;\n",
    "if(ctx->componentMemory[pos].mutexes)",
    "delete []ctx->componentMemory[pos].mutexes;\n",
    "if(ctx->componentMemory[pos].cvs)",
    "delete []ctx->componentMemory[pos].cvs;\n",
    "if(ctx->componentMemory[pos].sbct)",
    "delete []ctx->componentMemory[pos].sbct;\n",
    "}}\n\n",
    "}}\n\n",
};

/// The declaration of an `extern_c` template's function, which `collect_template_headers` also prints.
pub fn externHeader(a: Allocator, circuit: *const Circuit, t: Template) Error![]const u8 {
    const e = t.extern_c.?;
    const element = if (circuit.goldilocks) "uint64_t" else "FrElement*";
    var params: std.ArrayList([]const u8) = .empty;
    for (e.arguments) |arg| try params.append(a, try std.fmt.allocPrint(a, "{s} {s}{s} ", .{ element, arg.name, if (arg.dims.len > 0) "[]" else "" }));
    for (e.signals) |signal| {
        try params.append(a, try std.fmt.allocPrint(a, "{s} {s} ", .{ if (circuit.goldilocks) "uint64_t*" else "FrElement*", signal.name }));
        try params.append(a, try std.fmt.allocPrint(a, "uint* size_{s} ", .{signal.name}));
    }
    return std.fmt.allocPrint(a, "void {s}({s});", .{ t.name, try std.mem.join(a, ",", params.items) });
}

/// `Circuit::write_c`: the whole `<stem>.cpp`; the functions and templates are produced on up to `lanes` threads.
pub fn write(a: Allocator, circuit: *const Circuit, lanes: usize) Error![]const u8 {
    var producer: Producer = .{ .a = a, .circuit = circuit };
    var code: Lines = .empty;
    try code.lines(a, &.{ "#include <stdio.h>", "#include <iostream>", "#include <assert.h>", "#include \"circom.hpp\"", "#include \"calcwit.hpp\"" });
    if (circuit.small_field) try code.line(a, "#include \"fr.hpp\"");
    for (circuit.templates) |t| {
        for ([_]struct { bool, []const u8 }{ .{ t.parallel, "_parallel" }, .{ t.sequential, "" } }) |variant| {
            if (!variant[0]) continue;
            try producer.print(&code, "void {s}_create{s}(uint soffset,uint coffset,Circom_CalcWit* ctx,std::string componentName,uint componentFather);", .{ t.header, variant[1] });
            try producer.print(&code, "void {s}_run{s}(uint ctx_index,Circom_CalcWit* ctx);", .{ t.header, variant[1] });
        }
        if (t.extern_c != null) try code.line(a, try externHeader(a, circuit, t));
    }
    for (circuit.functions) |f| {
        const params: []const []const u8 = if (circuit.goldilocks) &function_params_64 else &function_params;
        try producer.print(&code, "void {s}({s});", .{ f.header, try std.mem.join(a, ",", params) });
    }
    var table: std.ArrayList(u8) = .empty;
    var parallel_table: std.ArrayList(u8) = .empty;
    for (circuit.templates, 0..) |t, k| {
        const separator = if (k > 0) "," else "";
        if (t.sequential) try table.print(a, "{s}\n{s}_run", .{ separator, t.header }) else try table.print(a, "{s}\nNULL", .{separator});
        if (t.parallel) try parallel_table.print(a, "{s}\n{s}_run_parallel", .{ separator, t.header }) else try parallel_table.print(a, "{s}\nNULL", .{separator});
    }
    try producer.print(&code, "Circom_TemplateFunction _functionTable[{d}] = {{ {s} }};", .{ circuit.templates.len, table.items });
    try producer.print(&code, "Circom_TemplateFunction _functionTableParallel[{d}] = {{ {s} }};", .{ circuit.templates.len, parallel_table.items });
    try producer.print(&code, "uint get_main_input_signal_start() {{return {d};}}\n", .{circuit.main_outputs + 1});
    try producer.print(&code, "uint get_main_input_signal_no() {{return {d};}}\n", .{circuit.main_inputs});
    try producer.print(&code, "uint get_total_signal_no() {{return {d};}}\n", .{circuit.total_signals});
    try producer.print(&code, "uint get_number_of_components() {{return {d};}}\n", .{circuit.number_of_components});
    try producer.print(&code, "uint get_size_of_input_hashmap() {{return {d};}}\n", .{circuit.input_hashmap_size});
    try producer.print(&code, "uint get_size_of_witness() {{return {d};}}\n", .{circuit.witness_size});
    try producer.print(&code, "uint get_size_of_constants() {{return {d};}}\n", .{circuit.constants});
    try producer.print(&code, "uint get_size_of_io_map() {{return {d};}}\n", .{circuit.io_map_size});
    try producer.print(&code, "uint get_size_of_bus_field_map() {{return {d};}}\n", .{circuit.bus_instances});
    try code.lines(a, &release_memory_component);

    // The header lines, then each function and template variant as its own line.
    var out = code;
    try out.text.appendSlice(a, "// function declarations\n");
    try wasm.pieces.render(Error, a, &out.text, circuit.functions.len, lanes, circuit, struct {
        fn body(c: *const Circuit, scratch: Allocator, index: usize, text: *std.ArrayList(u8)) Error!void {
            var lane: Producer = .{ .a = scratch, .circuit = c };
            var lines: Lines = .{ .text = text.* };
            defer text.* = lines.text;
            try lane.function(&lines, c.functions[index]);
        }
    }.body);
    try out.text.appendSlice(a, "// template declarations\n");
    try wasm.pieces.render(Error, a, &out.text, circuit.templates.len, lanes, circuit, struct {
        fn body(c: *const Circuit, scratch: Allocator, index: usize, text: *std.ArrayList(u8)) Error!void {
            const t = c.templates[index];
            var lane: Producer = .{ .a = scratch, .circuit = c };
            var lines: Lines = .{ .text = text.* };
            defer text.* = lines.text;
            if (t.parallel) try lane.template(&lines, t, true);
            if (t.sequential) try lane.template(&lines, t, false);
            // `merge_code` of no lines is one newline.
            if (!t.parallel and !t.sequential) try lines.text.append(scratch, '\n');
        }
    }.body);
    const main_suffix = if (circuit.main_is_parallel) "_parallel" else "";
    const create_call = try std.fmt.allocPrint(a, "{s}_create{s}(1,0,ctx,\"main\",0);", .{ circuit.main_header, main_suffix });
    const run_call = if (circuit.main_inputs > 0)
        try std.fmt.allocPrint(a, "{s}_run{s}(0,ctx);", .{ circuit.main_header, main_suffix })
    else
        "// no input signals, the creation will automatically execute";
    try callableStart(a, &out, "void run", &.{"Circom_CalcWit* ctx"});
    try out.lines(a, &.{ create_call, run_call });
    try callableEnd(a, &out);
    try out.text.append(a, '\n');
    return out.text.items;
}
