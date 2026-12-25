//! The `.wat` text: `Circuit::write_wasm` (circuit_design/circuit.rs) with the `WASMProducer` memory layout
//! (code_producers/src/wasm_elements/mod.rs), the runtime functions of `wasm_code_generator.rs`, each
//! template's `_create` and `_run` (circuit_design/template.rs) and every bucket's `produce_wasm`. Comments
//! are written only for `--wat` (`needs_comments`).
const std = @import("std");
const ir = @import("ir.zig");
const translate = @import("translate.zig");
const pieces = @import("pieces.zig");

const Inst = ir.Inst;

pub const Error = error{ OutOfMemory, Unsupported };

pub const InputInfo = struct { name: []const u8, start: usize, size: usize };

/// `IODef`: an io signal of an instance in a mixed array.
pub const IoDef = struct { code: usize, offset: usize, lengths: []const usize, size: usize, bus: ?usize = null };
/// `FieldData` of a bus instance's field: `size` is one element's.
pub const FieldDef = struct { offset: usize, dims: []const usize, size: usize, bus: ?usize };

pub const Function = struct { header: []const u8, var_stack_depth: usize, expression_depth: usize, code: []const *Inst };

pub const Template = struct {
    header: []const u8,
    id: usize,
    number_of_inputs: usize,
    number_of_components: usize,
    var_stack_depth: usize,
    expression_depth: usize,
    code: []const *Inst,
};

/// The prime-specific text Circom includes verbatim.
pub const Support = struct { types: []const u8, code: []const u8, data: []const u8 };

pub const Circuit = struct {
    prime: u256,
    /// `size_32_bit`: 32-bit limbs of a field element.
    limbs: usize,
    /// 1948 for every prime but goldilocks (412).
    fr_memory_size: usize,
    version: [3]usize = .{ 2, 2, 3 },
    main_header: []const u8,
    main_inputs: usize,
    main_outputs: usize,
    input_list: []const InputInfo,
    witness: []const usize,
    total_signals: usize,
    component_tree_size: usize,
    template_count: usize,
    messages: []const []const u8,
    strings: []const []const u8 = &.{},
    /// The tracker's constants, in insertion order.
    constants: []const u256,
    templates: []const Template,
    functions: []const Function = &.{},
    /// Per template instance, its io table when created in a mixed array.
    io_map: []const ?[]const IoDef = &.{},
    /// Per bus instance, its fields in declaration order (`busid_field_info`).
    buses: []const []const FieldDef = &.{},
    comments: bool,
    support: Support,

    const message_buffer = 256;
    const message_bytes = 240;

    fn fieldBytes(self: Circuit) usize {
        return (self.limbs + 2) * 4;
    }
    fn hashEntries(self: Circuit) usize {
        const n = self.input_list.len;
        var pow: usize = 1;
        // `2^ceil(log2(n))` as f32, at least 256.
        if (n > 1) {
            const log = std.math.log2(@as(f32, @floatFromInt(n)));
            pow = std.math.pow(usize, 2, @intFromFloat(@ceil(log)));
        }
        return @max(pow, 256);
    }
    fn rawPrimeStart(self: Circuit) usize {
        return 4 + self.fr_memory_size;
    }
    fn sharedStart(self: Circuit) usize {
        return 4 * self.limbs + 8 + self.rawPrimeStart();
    }
    fn hashStart(self: Circuit) usize {
        return 4 * self.limbs + 8 + self.sharedStart();
    }
    fn remainingInputs(self: Circuit) usize {
        return self.hashStart() + self.hashEntries() * 16;
    }
    fn setMapStart(self: Circuit) usize {
        return self.remainingInputs() + 4;
    }
    fn witnessStart(self: Circuit) usize {
        return self.setMapStart() + 4 * self.main_inputs;
    }
    fn signalFreePos(self: Circuit) usize {
        return self.witnessStart() + 4 * self.witness.len;
    }
    fn signalStart(self: Circuit) usize {
        return self.signalFreePos() + 4;
    }
    fn componentFreePos(self: Circuit) usize {
        return (2 + self.limbs) * (4 * self.total_signals) + self.signalStart();
    }
    fn componentTreeStart(self: Circuit) usize {
        return self.componentFreePos() + 4;
    }
    fn templateIoStart(self: Circuit) usize {
        return self.componentTreeStart() + self.component_tree_size * 4;
    }
    fn ioToInfoStart(self: Circuit) usize {
        return self.templateIoStart() + self.template_count * 4;
    }
    fn ioSignals(self: Circuit) usize {
        var n: usize = 0;
        for (self.io_map) |entry| if (entry) |list| {
            n += list.len;
        };
        return n;
    }
    fn ioInfoSize(self: Circuit) usize {
        var n: usize = 0;
        for (self.io_map) |entry| if (entry) |list| for (list) |s| {
            n += if (s.lengths.len == 0) 1 else s.lengths.len + 1;
            if (s.bus != null) n += 1;
        };
        return n * 4;
    }
    fn ioInfoStart(self: Circuit) usize {
        return self.ioToInfoStart() + self.ioSignals() * 4;
    }
    fn busToFieldStart(self: Circuit) usize {
        return self.ioInfoStart() + self.ioInfoSize();
    }
    fn fieldToInfoStart(self: Circuit) usize {
        return self.busToFieldStart() + self.buses.len * 4;
    }
    fn fieldInfoStart(self: Circuit) usize {
        var n: usize = 0;
        for (self.buses) |fields| n += fields.len;
        return self.fieldToInfoStart() + n * 4;
    }
    fn messageCounter(self: Circuit) usize {
        var n: usize = 0;
        for (self.buses) |fields| for (fields) |f| {
            n += if (f.dims.len == 0) 1 else f.dims.len + 1;
            if (f.bus != null) n += 1;
        };
        return self.fieldInfoStart() + n * 4;
    }
    fn messageBufferStart(self: Circuit) usize {
        return self.messageCounter() + 4;
    }
    fn messageListStart(self: Circuit) usize {
        return self.messageBufferStart() + message_buffer;
    }
    fn stringListStart(self: Circuit) usize {
        return self.messageListStart() + message_bytes * self.messages.len;
    }
    fn constantsStart(self: Circuit) usize {
        return self.stringListStart() + message_bytes * self.strings.len;
    }
    fn varStackStart(self: Circuit) usize {
        return self.constantsStart() + self.fieldBytes() * self.constants.len;
    }
};

const Layout = struct {
    bus_to_field_start: usize = 0,
    message_counter: usize = 0,
    message_buffer_start: usize = 0,
    string_list_start: usize = 0,
    constants_start: usize = 0,

    fn of(c: *const Circuit) Layout {
        return .{
            .bus_to_field_start = c.busToFieldStart(),
            .message_counter = c.messageCounter(),
            .message_buffer_start = c.messageBufferStart(),
            .string_list_start = c.stringListStart(),
            .constants_start = c.constantsStart(),
        };
    }
};

const Writer = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    circuit: *const Circuit,
    /// The starts the buckets read, each a walk over the io map and the buses, computed once.
    layout: Layout = .{},

    fn line(self: *Writer, text: []const u8) Error!void {
        try self.out.appendSlice(self.arena, text);
        try self.out.append(self.arena, '\n');
    }
    fn print(self: *Writer, comptime fmt: []const u8, args: anytype) Error!void {
        try self.out.print(self.arena, fmt, args);
        try self.out.append(self.arena, '\n');
    }
    fn comment(self: *Writer, text: []const u8) Error!void {
        if (self.circuit.comments) try self.line(text);
    }
    fn constant(self: *Writer, value: anytype) Error!void {
        try self.print("i32.const {d}", .{value});
    }
    fn get(self: *Writer, local: []const u8) Error!void {
        try self.print("local.get {s}", .{local});
    }
    fn set(self: *Writer, local: []const u8) Error!void {
        try self.print("local.set {s}", .{local});
    }
    fn tee(self: *Writer, local: []const u8) Error!void {
        try self.print("local.tee {s}", .{local});
    }
    fn call(self: *Writer, name: []const u8) Error!void {
        try self.print("call {s}", .{name});
    }
    fn load(self: *Writer, offset: ?usize) Error!void {
        if (offset) |o| try self.print("i32.load offset={d}", .{o}) else try self.line("i32.load");
    }
    fn store(self: *Writer, offset: ?usize) Error!void {
        if (offset) |o| try self.print("i32.store offset={d}", .{o}) else try self.line("i32.store");
    }
};

/// `wasm_hexa`: `n` bytes of `value`, little endian, as `\xx` escapes.
fn hexa(arena: std.mem.Allocator, out: *std.ArrayList(u8), n: usize, value: u256) Error!void {
    const digits = "0123456789abcdef";
    var v = value;
    const escapes = try out.addManyAsSlice(arena, 3 * n);
    for (0..n) |k| {
        const byte: u8 = @truncate(v);
        escapes[3 * k ..][0..3].* = .{ '\\', digits[byte >> 4], digits[byte & 15] };
        v >>= 8;
    }
    if (v != 0) return error.Unsupported;
}

/// Circom's `lines()` of an included file joined with newlines, ending in one.
fn included(w: *Writer, text: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var lines: std.ArrayList([]const u8) = .empty;
    while (it.next()) |l| try lines.append(w.arena, std.mem.trimEnd(u8, l, "\r"));
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0 and std.mem.endsWith(u8, text, "\n")) _ = lines.pop();
    for (lines.items) |l| try w.line(l);
}

/// The module text; the functions and templates are rendered on up to `lanes` threads and joined in order.
pub fn wat(arena: std.mem.Allocator, c: *const Circuit, lanes: usize) Error![]const u8 {
    var w: Writer = .{ .arena = arena, .circuit = c, .layout = .of(c) };
    try w.out.appendSlice(arena, "(module");
    // generate_imports_list
    try w.line("(import \"runtime\" \"exceptionHandler\" (func $exceptionHandler (type $_t_i32)))");
    try w.line("(import \"runtime\" \"printErrorMessage\" (func $printErrorMessage (type $_t_void)))");
    try w.line("(import \"runtime\" \"writeBufferMessage\" (func $writeBufferMessage (type $_t_void)))");
    try w.line("(import \"runtime\" \"showSharedRWMemory\" (func $showSharedRWMemory (type $_t_void)))");
    try w.print("(memory {d})", .{(c.varStackStart() + 65535) / 65536 + 10});
    try included(&w, c.support.types);
    for ([_][]const u8{
        "(type $_t_void (func ))",
        "(type $_t_ri32 (func  (result i32)))",
        "(type $_t_i32 (func  (param i32)))",
        "(type $_t_i32ri32 (func  (param i32) (result i32)))",
        "(type $_t_i64ri32 (func  (param i64) (result i32)))",
        "(type $_t_i32i32 (func  (param i32 i32)))",
        "(type $_t_i32i32ri32 (func  (param i32 i32) (result i32)))",
        "(type $_t_i32i32i32  (func  (param i32 i32 i32)))",
    }) |l| try w.line(l);
    for ([_][]const u8{ "memory\" (memory 0)", "getVersion", "getMinorVersion", "getPatchVersion", "getSharedRWMemoryStart", "readSharedRWMemory", "writeSharedRWMemory", "init", "setInputSignal", "getInputSignalSize", "getRawPrime", "getFieldNumLen32", "getWitnessSize", "getInputSize", "getWitness", "getMessageChar" }, 0..) |name, i| {
        if (i == 0) try w.line("(export \"memory\" (memory 0))") else try w.print("(export \"{s}\" (func ${s}))", .{ name, name });
    }
    try included(&w, c.support.code);
    try runtime(&w);
    try bodies(&w, lanes);
    // generate_table_of_template_runs
    try w.print("(table $runsmap {d} {d} funcref)", .{ c.templates.len, c.templates.len });
    try w.line("(elem $runsmap (i32.const 0)");
    for (c.templates) |t| try w.print(" ${s}_run", .{t.header});
    try w.line(")");
    try included(&w, c.support.data);
    try data(&w);
    try w.out.append(arena, ')');
    return w.out.items;
}

/// Every function, then every template, as `function` and `template` render them one after another.
fn bodies(w: *Writer, lanes: usize) Error!void {
    const count = w.circuit.functions.len + w.circuit.templates.len;
    try pieces.render(Error, w.arena, &w.out, count, lanes, w, struct {
        fn body(base: *const Writer, a: std.mem.Allocator, index: usize, text: *std.ArrayList(u8)) Error!void {
            const c = base.circuit;
            var lane: Writer = .{ .arena = a, .out = text.*, .circuit = c, .layout = base.layout };
            defer text.* = lane.out;
            if (index < c.functions.len) return function(&lane, c.functions[index]);
            return template(&lane, c.templates[index - c.functions.len]);
        }
    }.body);
}

fn runtime(w: *Writer) Error!void {
    const c = w.circuit;
    // desp_io_subcomponent_generator
    try w.line("(func $getOffsetIOSubComponet (type $_t_i32i32ri32)");
    try w.line(" (param $comp i32)");
    try w.line(" (param $ios i32)");
    try w.line("(result i32)");
    try w.constant(c.templateIoStart());
    try w.get("$comp");
    try w.line("i32.add");
    try w.load(null);
    try w.get("$ios");
    try w.constant(4);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.load(null);
    try w.line(")");
    // get_version_generator
    for ([_][]const u8{ "getVersion", "getMinorVersion", "getPatchVersion" }, c.version) |name, v| {
        try w.print("(func ${s} (type $_t_ri32)", .{name});
        try w.constant(v);
        try w.line(")");
    }
    try w.line("(func $getSharedRWMemoryStart (type $_t_ri32)");
    try w.line("(result i32)");
    try w.constant(c.sharedStart());
    try w.line(")");
    try w.line("(func $readSharedRWMemory (type $_t_i32ri32)");
    try w.line(" (param $p i32)");
    try w.line("(result i32)");
    try w.constant(c.sharedStart());
    try w.get("$p");
    try w.constant(4);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.load(null);
    try w.line(")");
    try w.line("(func $writeSharedRWMemory (type $_t_i32i32)");
    try w.line(" (param $p i32)");
    try w.line(" (param $v i32)");
    try w.constant(c.sharedStart());
    try w.get("$p");
    try w.constant(4);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.get("$v");
    try w.store(null);
    try w.line(")");
    // reserve_stack_fr_function_generator
    try w.line("(func $reserveStackFr (type $_t_i32ri32)");
    try w.line(" (param $nbytes i32)");
    try w.line("(result i32)");
    try w.line(" (local $inistack i32)");
    try w.line(" (local $newbsize i32)");
    try w.line(" (local $memorybsize i32)");
    try w.constant(0);
    try w.load(null);
    try w.set("$inistack");
    try w.get("$inistack");
    try w.get("$nbytes");
    try w.line("i32.add");
    try w.set("$newbsize");
    try w.constant(0);
    try w.get("$newbsize");
    try w.store(null);
    try w.line("memory.size");
    try w.constant(16);
    try w.line("i32.shl");
    try w.set("$memorybsize");
    try w.get("$newbsize");
    try w.get("$memorybsize");
    try w.line("i32.gt_u");
    try w.line("if");
    try w.get("$newbsize");
    try w.get("$memorybsize");
    try w.line("i32.sub");
    try w.constant(65535);
    try w.line("i32.add");
    try w.constant(16);
    try w.line("i32.shr_u");
    try w.line("memory.grow");
    try w.constant(-1);
    try w.line("i32.eq");
    try w.line("if");
    try w.constant(5);
    try w.call("$exceptionHandler");
    try w.line("end");
    try w.line("end");
    try w.get("$inistack");
    try w.line(")");
    // init_generator
    try w.line("(func $init (type $_t_i32)");
    try w.line(" (param $t i32)");
    try w.line(" (local $i i32)");
    try w.line(" (local $merror i32)");
    try w.constant(c.remainingInputs());
    try w.line(";; Number of Main inputs");
    try w.constant(c.main_inputs);
    try w.store(null);
    try w.constant(c.setMapStart());
    try w.set("$i");
    try w.line("block");
    try w.line("loop");
    try w.get("$i");
    try w.constant(c.setMapStart() + 4 * c.main_inputs);
    try w.line("i32.eq");
    try w.line("br_if 1");
    try w.get("$i");
    try w.constant(0);
    try w.store(null);
    try w.get("$i");
    try w.constant(4);
    try w.line("i32.add");
    try w.set("$i");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
    try w.constant(c.componentFreePos());
    try w.constant(c.componentTreeStart());
    try w.store(null);
    try w.constant(c.signalStart() + 1 * c.fieldBytes());
    try w.print("call ${s}_create", .{c.main_header});
    try w.line("drop");
    if (c.main_inputs == 0) {
        try w.constant(c.componentTreeStart());
        try w.print("call ${s}_run", .{c.main_header});
        try w.tee("$merror");
        try w.line("if");
        try w.get("$merror");
        try w.call("$exceptionHandler");
        try w.line("end");
    }
    try w.line(")");
    // get_input_signal_map_position_generator
    const ones = c.hashEntries() - 1;
    try w.line("(func $getInputSignalMapPosition (type $_t_i64ri32)");
    try w.line(" (param $hn i64)");
    try w.line("(result i32)");
    try w.line(" (local $ini i32)");
    try w.line(" (local $i i32)");
    try w.line(" (local $aux i32)");
    try w.get("$hn");
    try w.line("i32.wrap_i64");
    try w.constant(ones);
    try w.line("i32.and");
    try w.set("$ini");
    try w.get("$ini");
    try w.set("$i");
    try w.line("block");
    try w.line("loop");
    try w.constant(c.hashStart());
    try w.get("$i");
    try w.constant(16);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.set("$aux");
    try w.get("$aux");
    try w.line("i64.load");
    try w.get("$hn");
    try w.line("i64.eq");
    try w.line("if");
    try w.get("$aux");
    try w.line("return");
    try w.line("end");
    try w.get("$aux");
    try w.line("i64.load");
    try w.line("i64.eqz");
    try w.line("if");
    try w.constant(0);
    try w.line("return");
    try w.line("end");
    try w.get("$i");
    try w.constant(1);
    try w.line("i32.add");
    try w.constant(ones);
    try w.line("i32.and");
    try w.set("$i");
    try w.get("$i");
    try w.get("$ini");
    try w.line("i32.eq");
    try w.line("if");
    try w.constant(0);
    try w.line("return");
    try w.line("end");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
    try w.constant(0);
    try w.line(")");
    // check_if_input_signal_set_generator
    try w.line("(func $checkIfInputSignalSet (type $_t_i32ri32)");
    try w.line(" (param $sip i32)");
    try w.line("(result i32)");
    try w.constant(c.setMapStart());
    try w.get("$sip");
    try w.line("i32.add");
    try w.load(null);
    try w.line(")");
    // set_input_signal_generator
    const shared_fr = c.sharedStart() - 8;
    try w.line("(func $setInputSignal (type $_t_i32i32i32)");
    try w.line(" (param $hmsb i32)");
    try w.line(" (param $hlsb i32)");
    try w.line(" (param $pos i32)");
    try w.line(" (local $ns i32) ;; number of signals to set");
    try w.line(" (local $mp i32) ;; map position");
    try w.line(" (local $sip i32) ;; signal+position number");
    try w.line(" (local $sipm i32) ;; position in the signal memory");
    try w.line(" (local $vint i32)");
    try w.line(" (local $merror i32)");
    try w.constant(c.remainingInputs());
    try w.load(null);
    try w.set("$ns");
    try w.get("$ns");
    try w.line("i32.eqz");
    try w.line("if");
    try w.constant(2);
    try w.call("$exceptionHandler");
    try w.line("else");
    try hashOf(w);
    try w.call("$getInputSignalMapPosition");
    try w.tee("$mp");
    try w.line("i32.eqz");
    try w.line("if");
    try w.constant(1);
    try w.call("$exceptionHandler");
    try w.line("else");
    try w.get("$pos");
    try w.get("$mp");
    try w.load(12);
    try w.line("i32.ge_u");
    try w.line("if");
    try w.constant(6);
    try w.call("$exceptionHandler");
    try w.line("else");
    try w.get("$mp");
    try w.load(8);
    try w.get("$pos");
    try w.line("i32.add");
    try w.tee("$sip");
    try w.constant(c.main_outputs + 1);
    try w.line("i32.sub");
    try w.call("$checkIfInputSignalSet");
    try w.line("if");
    try w.constant(3);
    try w.call("$exceptionHandler");
    try w.line("else");
    try w.get("$sip");
    try w.constant(c.fieldBytes());
    try w.line("i32.mul");
    try w.constant(c.signalStart());
    try w.line("i32.add");
    try w.set("$sipm");
    try w.get("$sipm");
    try w.constant(shared_fr);
    try w.call("$Fr_toInt");
    try w.set("$vint");
    try w.get("$vint");
    try w.store(null);
    try w.get("$sipm");
    try w.constant(0);
    try w.store(4);
    try w.get("$sipm");
    try w.constant(8);
    try w.line("i32.add");
    try w.call("$Fr_int_zero");
    try w.get("$sipm");
    try w.constant(shared_fr);
    try w.call("$Fr_eqR");
    try w.line("if");
    try w.get("$sipm");
    try w.get("$vint");
    try w.store(null);
    try w.get("$sipm");
    try w.constant(0);
    try w.store(4);
    try w.get("$sipm");
    try w.constant(8);
    try w.line("i32.add");
    try w.call("$Fr_int_zero");
    try w.line("else");
    try w.get("$sipm");
    try w.constant(shared_fr);
    try w.call("$Fr_copy");
    try w.line("end");
    try w.get("$ns");
    try w.constant(-1);
    try w.line("i32.add");
    try w.set("$ns");
    try w.constant(c.remainingInputs());
    try w.get("$ns");
    try w.store(null);
    try w.get("$ns");
    try w.line("i32.eqz");
    try w.line("if");
    try w.constant(c.componentTreeStart());
    try w.print("call ${s}_run", .{c.main_header});
    try w.tee("$merror");
    try w.line("if");
    try w.get("$merror");
    try w.call("$exceptionHandler");
    try w.line("end");
    try w.line("end");
    for (0..4) |_| try w.line("end");
    try w.line(")");
    // get_input_signal_size_generator
    try w.line("(func $getInputSignalSize (type $_t_i32i32ri32)");
    try w.line(" (param $hmsb i32)");
    try w.line(" (param $hlsb i32)");
    try w.line("(result i32)");
    try hashOf(w);
    try w.call("$getInputSignalMapPosition");
    try w.load(12);
    try w.line(")");
    try w.line("(func $getRawPrime (type $_t_void)");
    try w.constant(c.rawPrimeStart());
    try w.constant(c.sharedStart());
    try w.call("$Fr_int_copy");
    try w.line(")");
    try w.line("(func $getFieldNumLen32 (type $_t_ri32)");
    try w.line("(result i32)");
    try w.constant(c.limbs);
    try w.line(")");
    try w.line("(func $getInputSize (type $_t_ri32)");
    try w.line("(result i32)");
    try w.constant(c.main_inputs);
    try w.line(")");
    try w.line("(func $getWitnessSize (type $_t_ri32)");
    try w.line("(result i32)");
    try w.constant(c.witness.len);
    try w.line(")");
    // get_witness_generator
    try w.line("(func $getWitness (type $_t_i32)");
    try w.line(" (param $p i32)");
    try w.line(" (local $c i32)");
    try w.constant(c.witnessStart());
    try w.get("$p");
    try w.constant(2);
    try w.line("i32.shl");
    try w.line("i32.add");
    try w.load(null);
    try w.constant(c.limbs * 4 + 8);
    try w.line("i32.mul");
    try w.constant(c.signalStart());
    try w.line("i32.add");
    try w.set("$c");
    try w.constant(shared_fr);
    try w.get("$c");
    try w.call("$Fr_copy");
    try w.constant(shared_fr);
    try w.call("$Fr_toLongNormal");
    try w.line(")");
    // copy_32_in_shared_rw_memory_generator
    try w.line("(func $copy32inSharedRWMemory (type $_t_i32)");
    try w.line(" (param $p i32)");
    try w.constant(c.sharedStart());
    try w.get("$p");
    try w.store(null);
    try w.constant(c.sharedStart());
    try w.constant(0);
    try w.store(4);
    var i: usize = 1;
    while (i < c.limbs / 2) : (i += 1) {
        try w.constant(c.sharedStart());
        try w.line("i64.const 0");
        try w.print("i64.store offset={d}", .{8 * i});
    }
    try w.line(")");
    try w.line("(func $copyFr2SharedRWMemory (type $_t_i32)");
    try w.line(" (param $p i32)");
    try w.constant(shared_fr);
    try w.get("$p");
    try w.call("$Fr_copy");
    try w.constant(shared_fr);
    try w.call("$Fr_toLongNormal");
    try w.line(")");
    // get_message_char_generator
    try w.line("(func $getMessageChar (type $_t_ri32)");
    try w.line(" (local $c i32)");
    try w.constant(c.messageCounter());
    try w.load(null);
    try w.set("$c");
    try w.get("$c");
    try w.constant(Circuit.message_buffer);
    try w.line("i32.ge_u");
    try w.line("if");
    try w.constant(0);
    try w.line("return");
    try w.line("else");
    try w.constant(c.messageBufferStart());
    try w.get("$c");
    try w.line("i32.add");
    try w.line("i32.load8_u");
    try w.constant(c.messageCounter());
    try w.get("$c");
    try w.constant(1);
    try w.line("i32.add");
    try w.store(null);
    try w.line("return");
    try w.line("end");
    try w.constant(0);
    try w.line(")");
    try bufferMessage(w);
    try logMessage(w);
}

fn hashOf(w: *Writer) Error!void {
    try w.get("$hmsb");
    try w.line("i64.extend_i32_u");
    try w.line("i64.const 32");
    try w.line("i64.shl");
    try w.get("$hlsb");
    try w.line("i64.extend_i32_u");
    try w.line("i64.or");
}

/// The copy loop of `build_buffer_message_generator` and `build_log_message_generator`.
fn copyMessage(w: *Writer) Error!void {
    const c = w.circuit;
    try w.line("block");
    try w.line("loop");
    try w.constant(Circuit.message_bytes + c.messageBufferStart());
    try w.get("$em");
    try w.line("i32.eq");
    try w.line("br_if 1");
    try w.get("$em");
    try w.line("i32.load8_u");
    try w.set("$mc");
    try w.get("$mc");
    try w.line("i32.eqz");
    try w.line("br_if 1");
    try w.get("$bm");
    try w.get("$mc");
    try w.line("i32.store8");
    try w.get("$em");
    try w.constant(1);
    try w.line("i32.add");
    try w.set("$em");
    try bumpBuffer(w);
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
}

fn bumpBuffer(w: *Writer) Error!void {
    try w.get("$bm");
    try w.constant(1);
    try w.line("i32.add");
    try w.set("$bm");
}

fn fillBuffer(w: *Writer) Error!void {
    const c = w.circuit;
    try w.line("block");
    try w.line("loop");
    try w.get("$bm");
    try w.constant(c.messageBufferStart() + Circuit.message_buffer);
    try w.line("i32.eq");
    try w.line("br_if 1");
    try w.get("$bm");
    try w.constant(0);
    try w.line("i32.store8");
    try bumpBuffer(w);
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
    try w.constant(c.messageCounter());
    try w.constant(0);
    try w.store(null);
    try w.line(")");
}

fn bufferMessage(w: *Writer) Error!void {
    const c = w.circuit;
    try w.line("(func $buildBufferMessage (type $_t_i32i32)");
    try w.line(" (param $m i32)");
    try w.line(" (param $l i32)");
    try w.line(" (local $em i32)");
    try w.line(" (local $bm i32)");
    try w.line(" (local $mc i32)");
    try w.line(" (local $p10 i32)");
    try w.constant(c.messageListStart());
    try w.get("$m");
    try w.constant(Circuit.message_bytes);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.set("$em");
    try w.constant(c.messageBufferStart());
    try w.set("$bm");
    try copyMessage(w);
    for ([_][]const u8{ "0x20", "0x6C", "0x69", "0x6E", "0x65", "0x3A", "0x20" }) |char| {
        try w.get("$bm");
        try w.print("i32.const {s}", .{char});
        try w.line("i32.store8");
        try bumpBuffer(w);
    }
    try w.constant(1);
    try w.set("$p10");
    try w.line("block");
    try w.line("loop");
    try w.get("$p10");
    try w.constant(10);
    try w.line("i32.mul");
    try w.get("$l");
    try w.line("i32.gt_u");
    try w.line("br_if 1");
    try w.get("$p10");
    try w.constant(10);
    try w.line("i32.mul");
    try w.set("$p10");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
    try w.line("block");
    try w.line("loop");
    try w.get("$p10");
    try w.line("i32.eqz");
    try w.line("br_if 1");
    try w.get("$bm");
    try w.get("$l");
    try w.get("$p10");
    try w.line("i32.div_u");
    try w.line("i32.const 0x30");
    try w.line("i32.add");
    try w.line("i32.store8");
    try bumpBuffer(w);
    try w.get("$l");
    try w.get("$p10");
    try w.line("i32.rem_u");
    try w.set("$l");
    try w.get("$p10");
    try w.constant(10);
    try w.line("i32.div_u");
    try w.set("$p10");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
    try fillBuffer(w);
}

fn logMessage(w: *Writer) Error!void {
    const c = w.circuit;
    try w.line("(func $buildLogMessage (type $_t_i32)");
    try w.line(" (param $m i32)");
    try w.line(" (local $em i32)");
    try w.line(" (local $bm i32)");
    try w.line(" (local $mc i32)");
    try w.get("$m");
    try w.set("$em");
    try w.constant(c.messageBufferStart());
    try w.set("$bm");
    try copyMessage(w);
    try fillBuffer(w);
}

fn data(w: *Writer) Error!void {
    const c = w.circuit;
    const a = w.arena;
    var buf: std.ArrayList(u8) = .empty;
    try hexa(a, &buf, 4, c.varStackStart());
    try w.print("(data (i32.const 0) \"{s}\")", .{buf.items});
    buf.clearRetainingCapacity();
    try hexa(a, &buf, c.limbs * 4, c.prime);
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.rawPrimeStart(), buf.items });
    try w.print("(data (i32.const {d}) \"\\00\\00\\00\\00\\00\\00\\00\\80\")", .{c.sharedStart() - 8});
    // generate_hash_map
    const entries = c.hashEntries();
    const map = try a.alloc(struct { u64, usize, usize }, entries);
    @memset(map, .{ 0, 0, 0 });
    for (c.input_list) |input| {
        const h = fnv1a(input.name);
        var p: usize = @intCast(h % entries);
        while (map[p][1] != 0) p = (p + 1) % entries;
        map[p] = .{ h, input.start, input.size };
    }
    buf.clearRetainingCapacity();
    for (map) |entry| {
        try hexa(a, &buf, 8, entry[0]);
        try hexa(a, &buf, 4, entry[1]);
        try hexa(a, &buf, 4, entry[2]);
    }
    try w.line(";; hash_map");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.hashStart(), buf.items });
    buf.clearRetainingCapacity();
    for (c.witness) |s| try hexa(a, &buf, 4, s);
    try w.line(";; witness_to_signal_list");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.witnessStart(), buf.items });
    buf.clearRetainingCapacity();
    try hexa(a, &buf, c.limbs * 4, 1);
    try w.line(";; signal memory");
    try w.print("(data (i32.const {d}) \"\\00\\00\\00\\00\\00\\00\\00\\80{s}\")", .{ c.signalStart(), buf.items });
    buf.clearRetainingCapacity();
    var io_pointer = c.ioToInfoStart();
    for (0..c.template_count) |t| {
        const entry = if (t < c.io_map.len) c.io_map[t] else null;
        if (entry) |list| {
            try hexa(a, &buf, 4, io_pointer);
            io_pointer += list.len * 4;
        } else try hexa(a, &buf, 4, 0);
    }
    try w.line(";; template_instance_to_io_signal");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.templateIoStart(), buf.items });
    buf.clearRetainingCapacity();
    var info_pointer = c.ioInfoStart();
    for (c.io_map) |entry| if (entry) |list| for (list) |s| {
        try hexa(a, &buf, 4, info_pointer);
        info_pointer += if (s.lengths.len == 0) 4 else s.lengths.len * 4 + 4;
        if (s.bus != null) info_pointer += 4;
    };
    try w.line(";; io_signals_to_info");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.ioToInfoStart(), buf.items });
    buf.clearRetainingCapacity();
    for (c.io_map) |entry| if (entry) |list| for (list) |s| {
        try hexa(a, &buf, 4, s.offset * c.fieldBytes());
        if (s.lengths.len > 0) {
            for (s.lengths[1..]) |l| try hexa(a, &buf, 4, l);
            try hexa(a, &buf, 4, s.size);
        }
        if (s.bus) |id| try hexa(a, &buf, 4, id);
    };
    try w.line(";; io_signals_info");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.ioInfoStart(), buf.items });
    buf.clearRetainingCapacity();
    var field_pointer = c.fieldToInfoStart();
    for (c.buses) |fields| {
        try hexa(a, &buf, 4, field_pointer);
        field_pointer += fields.len * 4;
    }
    try w.line(";; bus_instance_to_field");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.busToFieldStart(), buf.items });
    buf.clearRetainingCapacity();
    var field_info_pointer = c.fieldInfoStart();
    for (c.buses) |fields| for (fields) |f| {
        try hexa(a, &buf, 4, field_info_pointer);
        field_info_pointer += if (f.dims.len == 0) 4 else f.dims.len * 4 + 4;
        if (f.bus != null) field_info_pointer += 4;
    };
    try w.line(";; field_to_info");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.fieldToInfoStart(), buf.items });
    buf.clearRetainingCapacity();
    for (c.buses) |fields| for (fields) |f| {
        try hexa(a, &buf, 4, f.offset * c.fieldBytes());
        if (f.dims.len > 0) {
            for (f.dims[1..]) |l| try hexa(a, &buf, 4, l);
            try hexa(a, &buf, 4, f.size);
        }
        if (f.bus) |id| try hexa(a, &buf, 4, id);
    };
    try w.line(";; field_info");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.fieldInfoStart(), buf.items });
    try w.line(";; messages_in_bytes");
    for (c.messages, 0..) |m, k| {
        const text = if (m.len < Circuit.message_bytes) m else m[0 .. Circuit.message_bytes - 1];
        try w.print("(data (i32.const {d}) \"{s}\\00\")", .{ c.messageListStart() + k * Circuit.message_bytes, text });
    }
    for (c.strings, 0..) |s, k| {
        const text = if (s.len < Circuit.message_bytes) s else s[0 .. Circuit.message_bytes - 1];
        try w.print("(data (i32.const {d}) \"{s}\\00\")", .{ c.stringListStart() + k * Circuit.message_bytes, text });
    }
    // generate_data_constants: short values as small integers, all in Montgomery form.
    buf.clearRetainingCapacity();
    const p = c.prime;
    const half = p / 2;
    const field = translate.Montgomery.init(p);
    for (c.constants) |value| {
        const n = if (value >= p) value % p else value;
        const signed_small = if (n > half) p - n <= 2147483648 else n <= 2147483647;
        if (signed_small) {
            const v: u32 = if (n > half) @truncate(@as(u256, 0x100000000) - (p - n)) else @truncate(n);
            try hexa(a, &buf, 4, v);
            try buf.appendSlice(a, "\\00\\00\\00\\40");
        } else {
            try buf.appendSlice(a, "\\00\\00\\00\\00\\00\\00\\00\\C0");
        }
        try hexa(a, &buf, c.limbs * 4, field.of(n));
    }
    try w.line(";; constants");
    try w.print("(data (i32.const {d}) \"{s}\")", .{ c.constantsStart(), buf.items });
}

fn fnv1a(text: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (text) |byte| {
        h ^= byte;
        h *%= 1099511628211;
    }
    return h;
}

// ------------------------------------------------------------------------ templates

fn template(w: *Writer, t: Template) Error!void {
    const c = w.circuit;
    try w.print("(func ${s}_create (type $_t_i32ri32)", .{t.header});
    try w.line(" (param $signaloffset i32)");
    try w.line("(result i32)");
    try w.line(" (local $offset i32)");
    try w.line(" (local $merror i32)");
    try w.constant(c.componentFreePos());
    try w.load(null);
    try w.set("$offset");
    try w.get("$offset");
    try w.constant(t.id);
    try w.store(null);
    try w.get("$offset");
    try w.get("$signaloffset");
    try w.store(4);
    try w.get("$offset");
    try w.constant(t.number_of_inputs);
    try w.store(8);
    try w.constant(c.componentFreePos());
    try w.get("$offset");
    try w.constant(12 + t.number_of_components * 4);
    try w.line("i32.add");
    try w.store(null);
    try w.get("$offset");
    try w.line(")");
    try w.print("(func ${s}_run (type $_t_i32ri32)", .{t.header});
    try w.line(" (param $offset i32)");
    try w.line("(result i32)");
    for ([_][]const u8{ "$cstack", "$signalstart", "$subcmp", "$subcmpload", "$ioinfo", "$lvar", "$expaux", "$temp", "$aux0", "$aux1", "$aux2", "$counter", "$storeaux1", "$storeaux2", "$copycounter", "$calllvar", "$createloopsubcmp", "$createloopoffset", "$createloopcounter", "$merror", "$resultsize" }) |local| {
        try w.print(" (local {s} i32)", .{local});
    }
    try w.constant(0);
    try w.load(null);
    try w.set("$lvar");
    try w.get("$lvar");
    const var_bytes = t.var_stack_depth * c.fieldBytes();
    try w.constant(var_bytes);
    try w.line("i32.add");
    try w.set("$expaux");
    try w.constant(var_bytes + t.expression_depth * c.fieldBytes());
    try w.call("$reserveStackFr");
    try w.set("$cstack");
    try w.comment(";; start of the template code");
    try w.get("$offset");
    try w.constant(4);
    try w.line("i32.add");
    try w.load(null);
    try w.set("$signalstart");
    for (t.code) |inst| try bucket(w, inst);
    try w.constant(0);
    try w.get("$cstack");
    try w.store(null);
    try w.constant(0);
    try w.line(")");
}

fn function(w: *Writer, f: Function) Error!void {
    const c = w.circuit;
    try w.print("(func ${s} (type $_t_i32i32ri32)", .{f.header});
    try w.line("(param $resultaddress i32)");
    try w.line("(param $resultsize i32)");
    try w.line("(result i32)");
    for ([_][]const u8{ "$cstack", "$lvar", "$expaux", "$temp", "$aux0", "$aux1", "$aux2", "$counter", "$storeaux1", "$storeaux2", "$copycounter", "$calllvar" }) |local| {
        try w.print("(local {s} i32)", .{local});
    }
    try w.line(" (local $merror i32)");
    try w.constant(0);
    try w.load(null);
    try w.set("$lvar");
    try w.get("$lvar");
    const var_bytes = f.var_stack_depth * c.fieldBytes();
    try w.constant(var_bytes);
    try w.line("i32.add");
    try w.set("$expaux");
    try w.constant(var_bytes + f.expression_depth * c.fieldBytes());
    try w.call("$reserveStackFr");
    try w.set("$cstack");
    try w.comment(";; start of the function code");
    for (f.code) |inst| try bucket(w, inst);
    try w.constant(0);
    try w.line(")");
}

fn callBucket(w: *Writer, cb: Inst.Call) Error!void {
    const c = w.circuit;
    try w.comment(";; call bucket");
    if (cb.arguments.len > 0) {
        try w.constant(0);
        try w.load(null);
        try w.set("$calllvar");
        var count: usize = 0;
        for (cb.arguments, cb.argument_sizes, 0..) |arg, size, i| {
            if (c.comments) try w.print(";; copying argument {d}", .{i});
            try w.get("$calllvar");
            try w.constant(count);
            try w.line("i32.add");
            if (size > 1) try w.set("$storeaux1");
            try bucket(w, arg);
            if (size == 1) {
                try w.call("$Fr_copy");
            } else {
                try w.set("$storeaux2");
                try w.constant(size);
                try copyLoop(w);
            }
            if (c.comments) try w.print(";; end copying argument {d}", .{i});
            count += size * c.fieldBytes();
        }
    }
    if (cb.final) |f| {
        const mapped = f.location.* == .mapped;
        if (mapped) {
            try mappedDestination(w, f.address.subcmp.cmp, f.location.mapped, false);
        } else {
            try w.comment(";; getting result address");
            try bucket(w, f.location);
            try w.constant(c.fieldBytes());
            try w.line("i32.mul");
            switch (f.address) {
                .variable => try w.get("$lvar"),
                .signal => try w.get("$signalstart"),
                .subcmp => |sub| {
                    try subcomponentBlock(w, sub.cmp);
                    try w.tee("$subcmp");
                    try w.constant(4);
                    try w.line("i32.add");
                    try w.load(null);
                },
            }
            try w.line("i32.add");
        }
        if (f.multiple.len > 0) {
            try w.get("$subcmp");
            try sizeSelection(w, f.multiple);
            try w.tee("$resultsize");
        } else try w.constant(f.size);
        try w.print("call ${s}", .{cb.symbol});
        try runError(w, cb.message_id, cb.line);
        switch (f.address) {
            .subcmp => |sub| {
                try w.comment(";; decrease counter");
                try w.get("$subcmp");
                try w.get("$subcmp");
                try w.load(8);
                if (f.multiple.len > 0) try w.get("$resultsize") else try w.constant(f.size);
                try w.line("i32.sub");
                try w.store(8);
                try w.comment(";; check if run is needed");
                try w.get("$subcmp");
                try w.load(8);
                try w.line("i32.eqz");
                try w.line("if");
                try w.comment(";; run sub component");
                try w.get("$subcmp");
                try runSubcomponent(w, sub.header, mapped);
                try runError(w, cb.message_id, cb.line);
                try w.comment(";; end run sub component");
                try w.line("end");
            },
            else => {},
        }
    } else {
        try w.get("$expaux");
        try w.constant(cb.op_aux_no);
        try w.line("i32.add");
        try w.constant(1);
        try w.print("call ${s}", .{cb.symbol});
        try w.tee("$merror");
        try w.line("if");
        try w.call("$printErrorMessage");
        try w.get("$merror");
        try w.line("return");
        try w.line("end");
        try w.get("$expaux");
        try w.constant(cb.op_aux_no);
        try w.line("i32.add");
    }
    try w.comment(";; end call bucket");
}

/// The `$copycounter` loop of `$storeaux2` into `$storeaux1`, the count already on the stack.
fn copyLoop(w: *Writer) Error!void {
    const s = w.circuit.fieldBytes();
    try w.set("$copycounter");
    try w.line("block");
    try w.line("loop");
    try w.get("$copycounter");
    try w.line("i32.eqz");
    try w.line("br_if 1");
    try w.get("$storeaux1");
    try w.get("$storeaux2");
    try w.call("$Fr_copy");
    try w.get("$copycounter");
    try w.constant(1);
    try w.line("i32.sub");
    try w.set("$copycounter");
    try w.get("$storeaux1");
    try w.constant(s);
    try w.line("i32.add");
    try w.set("$storeaux1");
    try w.get("$storeaux2");
    try w.constant(s);
    try w.line("i32.add");
    try w.set("$storeaux2");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
}

fn returnBucket(w: *Writer, size: usize, value: *const Inst) Error!void {
    const s = w.circuit.fieldBytes();
    try w.comment(";; return bucket");
    if (size == 1) {
        try w.get("$resultaddress");
        try bucket(w, value);
        try w.call("$Fr_copy");
    } else {
        try bucket(w, value);
        try w.set("$storeaux2");
        try w.line("block");
        try w.line("loop");
        try w.get("$resultsize");
        try w.line("i32.eqz");
        try w.line("br_if 1");
        try w.get("$resultaddress");
        try w.get("$storeaux2");
        try w.call("$Fr_copy");
        try w.get("$resultsize");
        try w.constant(1);
        try w.line("i32.sub");
        try w.set("$resultsize");
        try w.get("$resultaddress");
        try w.constant(s);
        try w.line("i32.add");
        try w.set("$resultaddress");
        try w.get("$storeaux2");
        try w.constant(s);
        try w.line("i32.add");
        try w.set("$storeaux2");
        try w.line("br 0");
        try w.line("end");
        try w.line("end");
    }
    try w.constant(0);
    try w.get("$cstack");
    try w.store(null);
    try w.constant(0);
    try w.line("return");
    try w.comment(";; end of return bucket");
}

fn bucket(w: *Writer, inst: *const Inst) Error!void {
    const c = w.circuit;
    switch (inst.*) {
        .value => |v| {
            try w.comment(";; value bucket");
            switch (v.parse_as) {
                .u32 => try w.constant(v.value),
                .bigint => try w.constant(v.value * c.fieldBytes() + w.layout.constants_start),
            }
            try w.comment(";; end of value bucket");
        },
        .compute => |cb| {
            try w.comment(";; compute bucket");
            const field_op = !cb.op.isAddress();
            if (field_op) try slot(w, cb.op_aux_no);
            for (cb.stack) |s| try bucket(w, s);
            if (c.comments) {
                if (cb.op == .eq) {
                    var text: std.Io.Writer.Allocating = .init(w.arena);
                    ir.writeEq(&text.writer, cb.eq_size, cb.eq_multiple) catch return error.OutOfMemory;
                    try w.print(";; OP({s})", .{text.written()});
                } else try w.print(";; OP({s})", .{cb.op.text()});
            }
            switch (cb.op) {
                .add_address => try w.line("i32.add"),
                .mul_address => try w.line("i32.mul"),
                .to_address => try w.call("$Fr_toInt"),
                .eq => if (cb.eq_multiple.len == 0 and cb.eq_size == 1) try w.call("$Fr_eq") else try multipleEq(w, cb.eq_size, cb.eq_multiple),
                else => try w.call(cb.op.runtime()),
            }
            if (field_op) try slot(w, cb.op_aux_no);
            try w.comment(";; end of compute bucket");
        },
        .mapped => unreachable,
        .load => |l| if (l.location.* == .mapped) try mappedLoad(w, l.address.subcmp.cmp, l.location.mapped) else {
            try w.comment(";; load bucket");
            try bucket(w, l.location);
            try w.constant(c.fieldBytes());
            try w.line("i32.mul");
            switch (l.address) {
                .variable => try w.get("$lvar"),
                .signal => try w.get("$signalstart"),
                .subcmp => |s| {
                    try w.comment(";; is subcomponent");
                    try subcomponentBlock(w, s.cmp);
                    try w.constant(4);
                    try w.line("i32.add");
                    try w.load(null);
                },
            }
            try w.line("i32.add");
            try w.comment(";; end of load bucket");
        },
        .store => |s| try storeBucket(w, s),
        .branch => |b| {
            try w.comment(";; branch bucket");
            if (b.yes.len > 0) {
                try bucket(w, b.cond);
                try w.call("$Fr_isTrue");
                try w.line("if");
                for (b.yes) |i| try bucket(w, i);
                if (b.no.len > 0) {
                    try w.line("else");
                    for (b.no) |i| try bucket(w, i);
                }
                try w.line("end");
            } else if (b.no.len > 0) {
                try bucket(w, b.cond);
                try w.call("$Fr_isTrue");
                try w.line("i32.eqz");
                try w.line("if");
                for (b.no) |i| try bucket(w, i);
                try w.line("end");
            }
            try w.comment(";; end of branch bucket");
        },
        .loop => |l| {
            if (c.comments) try w.print(";; loop bucket. Line {d}", .{l.line});
            try w.line("block");
            try w.line("loop");
            try bucket(w, l.cond);
            try w.call("$Fr_isTrue");
            try w.line("i32.eqz");
            try w.line("br_if 1");
            for (l.body) |i| try bucket(w, i);
            try w.line("br 0");
            try w.line("end");
            try w.line("end");
            try w.comment(";; end of loop bucket");
        },
        .assert => |a| {
            try w.comment(";; assert bucket");
            try bucket(w, a.evaluate);
            try w.call("$Fr_isTrue");
            try w.line("i32.eqz");
            try w.line("if");
            try w.constant(a.message_id);
            try w.constant(a.line);
            try w.call("$buildBufferMessage");
            try w.call("$printErrorMessage");
            try w.constant(4);
            try w.line("return");
            try w.line("end");
            try w.comment(";; end of assert bucket");
        },
        .log => |l| {
            try w.comment(";; log bucket");
            for (l.args) |arg| switch (arg) {
                .exp => |e| {
                    try bucket(w, e);
                    try w.call("$copyFr2SharedRWMemory");
                    try w.call("$showSharedRWMemory");
                },
                .string => |id| {
                    try w.constant(w.layout.string_list_start + id * Circuit.message_bytes);
                    try w.call("$buildLogMessage");
                    try w.call("$writeBufferMessage");
                },
            };
            try w.constant(w.layout.message_buffer_start);
            try w.line("i32.const 0x0000000a");
            try w.store(null);
            try w.constant(w.layout.message_counter);
            try w.constant(0);
            try w.store(null);
            try w.call("$writeBufferMessage");
            try w.comment(";; end of log bucket");
        },
        .create => |cr| try createBucket(w, cr),
        .call => |cb| try callBucket(w, cb),
        .@"return" => |r| try returnBucket(w, r.size, r.value),
    }
}

/// `$expaux + op_aux_no * field bytes`.
fn slot(w: *Writer, op_aux_no: usize) Error!void {
    try w.get("$expaux");
    try w.constant(op_aux_no * w.circuit.fieldBytes());
    try w.line("i32.add");
}

/// The subcomponent block address: `$offset + 12 + 4 * cmp`, loaded.
fn subcomponentBlock(w: *Writer, cmp: *const Inst) Error!void {
    try w.get("$offset");
    try w.constant(12);
    try w.line("i32.add");
    try bucket(w, cmp);
    try w.constant(4);
    try w.line("i32.mul");
    try w.line("i32.add");
    try w.load(null);
}

/// `create_if_selection` on the template id at the top of the stack: the size of a mixed component
/// signal in the subcomponent's template instance, 0 for any other.
fn sizeSelection(w: *Writer, sizes: ir.Sizes) Error!void {
    try w.load(null);
    try w.set("$aux0");
    for (sizes) |entry| {
        try w.get("$aux0");
        try w.constant(entry[0]);
        try w.line("i32.eq");
        try w.line("if (result i32)");
        try w.constant(entry[1]);
        try w.line("else");
    }
    try w.constant(0);
    for (sizes) |_| try w.line("end");
}

fn multipleEq(w: *Writer, length: usize, sizes: ir.Sizes) Error!void {
    const s = w.circuit.fieldBytes();
    if (sizes.len > 0) {
        try w.get("$subcmpload");
        try sizeSelection(w, sizes);
    } else try w.constant(length);
    try w.set("$counter");
    try w.set("$aux2");
    try w.set("$aux1");
    try w.set("$aux0");
    try w.line("block");
    try w.line("loop");
    try w.get("$aux0");
    try w.get("$aux1");
    try w.get("$aux2");
    try w.call("$Fr_eq");
    try w.get("$aux0");
    try w.call("$Fr_isTrue");
    try w.line("i32.eqz");
    try w.line("br_if 1");
    try w.get("$counter");
    try w.constant(1);
    try w.line("i32.sub");
    try w.tee("$counter");
    try w.line("i32.eqz");
    try w.line("br_if 1");
    try w.get("$aux1");
    try w.constant(s);
    try w.line("i32.add");
    try w.set("$aux1");
    try w.get("$aux2");
    try w.constant(s);
    try w.line("i32.add");
    try w.set("$aux2");
    try w.line("br 0");
    try w.line("end");
    try w.line("end");
}

fn storeBucket(w: *Writer, s: @FieldType(Inst, "store")) Error!void {
    const c = w.circuit;
    if (s.size == 0 or s.src_size == 0) return;
    if (c.comments) try w.print(";; store bucket. Line {d}", .{s.line});
    try w.comment(";; getting dest");
    const mapped = s.location.* == .mapped;
    if (mapped) {
        try mappedDestination(w, s.address.subcmp.cmp, s.location.mapped, true);
    } else {
        try bucket(w, s.location);
        try w.constant(c.fieldBytes());
        try w.line("i32.mul");
        switch (s.address) {
            .variable => try w.get("$lvar"),
            .signal => try w.get("$signalstart"),
            .subcmp => |sub| {
                try subcomponentBlock(w, sub.cmp);
                try w.tee("$subcmp");
                try w.constant(4);
                try w.line("i32.add");
                try w.load(null);
            },
        }
        try w.line("i32.add");
    }
    try w.comment(";; getting src");
    const single = (s.multiple.len == 0 and s.size == 1) or (s.src_multiple.len == 0 and s.src_size == 1);
    const known = s.multiple.len == 0 and s.src_multiple.len == 0;
    if (single) {
        try bucket(w, s.src);
        try w.call("$Fr_copy");
    } else {
        try w.set("$storeaux1");
        if (known) {
            try w.constant(@min(s.size, s.src_size));
        } else {
            if (s.multiple.len > 0) {
                try w.get("$subcmp");
                try sizeSelection(w, s.multiple);
            } else try w.constant(s.size);
            if (s.src_multiple.len > 0) {
                try subcomponentBlock(w, s.src_cmp.?);
                try sizeSelection(w, s.src_multiple);
            } else try w.constant(s.src_size);
            try w.tee("$aux0");
            try w.tee("$aux1");
            try w.line("i32.lt_u");
            try w.line("if (result i32)");
            try w.get("$aux0");
            try w.line("else");
            try w.get("$aux1");
            try w.line("end");
            try w.tee("$resultsize");
        }
        try w.set("$copycounter");
        try bucket(w, s.src);
        try w.set("$storeaux2");
        try w.line("block");
        try w.line("loop");
        try w.get("$copycounter");
        try w.line("i32.eqz");
        try w.line("br_if 1");
        try w.get("$storeaux1");
        try w.get("$storeaux2");
        try w.call("$Fr_copy");
        try w.get("$copycounter");
        try w.constant(1);
        try w.line("i32.sub");
        try w.set("$copycounter");
        try w.get("$storeaux1");
        try w.constant(c.fieldBytes());
        try w.line("i32.add");
        try w.set("$storeaux1");
        try w.get("$storeaux2");
        try w.constant(c.fieldBytes());
        try w.line("i32.add");
        try w.set("$storeaux2");
        try w.line("br 0");
        try w.line("end");
        try w.line("end");
    }
    switch (s.address) {
        .subcmp => |sub| {
            try w.comment(";; decrease counter");
            try w.get("$subcmp");
            try w.get("$subcmp");
            try w.load(8);
            if (single) {
                try w.constant(1);
            } else if (known) {
                try w.constant(@min(s.size, s.src_size));
            } else try w.get("$resultsize");
            try w.line("i32.sub");
            try w.store(8);
            try w.comment(";; check if run is needed");
            try w.get("$subcmp");
            try w.load(8);
            try w.line("i32.eqz");
            try w.line("if");
            try w.comment(";; run sub component");
            try w.get("$subcmp");
            try runSubcomponent(w, sub.header, mapped);
            try runError(w, s.message_id, s.line);
            try w.comment(";; end run sub component");
            try w.line("end");
        },
        else => {},
    }
    try w.comment(";; end of store bucket");
}

fn runSubcomponent(w: *Writer, header: []const u8, mapped: bool) Error!void {
    if (!mapped) return w.print("call ${s}_run", .{header});
    try w.get("$subcmp");
    try w.load(null);
    try w.line("call_indirect $runsmap (type $_t_i32ri32)");
}

/// The run-time offset of a mapped signal from its io table entry (load, store and call buckets).
fn mappedOffset(w: *Writer, m: @FieldType(Inst, "mapped"), store: bool) Error!void {
    const c = w.circuit;
    if (m.accesses.len == 0) {
        if (store) try w.line(";; has no indexes");
        try w.load(null);
        return;
    }
    if (store) try w.line(";; has indexes");
    try w.tee("$ioinfo");
    try w.load(null);
    // A bus: its instance follows the offset.
    if (m.accesses[0] == .qualified) {
        try w.get("$ioinfo");
        try w.load(4);
    }
    for (m.accesses, 0..) |access, position| {
        const more = position + 1 < m.accesses.len;
        switch (access) {
            .indexed => |ix| {
                var infopos: usize = 0;
                try bucket(w, ix.indexes[0]);
                for (ix.indexes[1..]) |index| {
                    try w.get("$ioinfo");
                    infopos += 4;
                    try w.load(infopos);
                    try w.line("i32.mul");
                    try bucket(w, index);
                    try w.line("i32.add");
                }
                if (ix.indexes.len > ix.symbol_dim) return error.Unsupported;
                const diff = ix.symbol_dim - ix.indexes.len;
                if (diff > 0) {
                    try w.get("$ioinfo");
                    infopos += 4;
                    try w.load(infopos);
                    for (1..diff) |_| {
                        try w.get("$ioinfo");
                        infopos += 4;
                        try w.load(infopos);
                        try w.line("i32.mul");
                    }
                }
                try w.constant(c.fieldBytes());
                try w.get("$ioinfo");
                infopos += 4;
                try w.load(infopos);
                try w.line("i32.mul");
                if (diff > 0) try w.line("i32.mul");
                try w.line("i32.mul");
                try w.line("i32.add");
                if (more) {
                    try w.get("$ioinfo");
                    infopos += 4;
                    try w.load(infopos);
                }
            },
            .qualified => |field| {
                try w.constant(4);
                try w.line("i32.mul");
                try w.load(w.layout.bus_to_field_start);
                try w.load(field * 4);
                if (more) try w.tee("$ioinfo");
                try w.load(null);
                try w.line("i32.add");
                if (more and m.accesses[position + 1] == .qualified) {
                    try w.get("$ioinfo");
                    try w.load(4);
                }
            },
        }
    }
}

/// A store or call destination in a mixed array: the signal address, `$subcmp` set.
fn mappedDestination(w: *Writer, cmp: *const Inst, m: @FieldType(Inst, "mapped"), store: bool) Error!void {
    const c = w.circuit;
    if (store) try w.comment(";; is subcomponent mapped") else try w.comment(";; is subcomponent");
    try subcomponentBlock(w, cmp);
    try w.tee("$subcmp");
    try w.load(null);
    try w.constant(4);
    try w.line("i32.mul");
    try w.load(c.templateIoStart());
    try w.load(m.signal_code * 4);
    try mappedOffset(w, m, store);
    try w.get("$subcmp");
    try w.constant(4);
    try w.line("i32.add");
    try w.load(null);
    try w.line("i32.add");
}

fn mappedLoad(w: *Writer, cmp: *const Inst, m: @FieldType(Inst, "mapped")) Error!void {
    const c = w.circuit;
    try w.comment(";; load bucket");
    try w.comment(";; is subcomponent mapped");
    try subcomponentBlock(w, cmp);
    try w.tee("$subcmpload");
    try w.load(4);
    try w.get("$subcmpload");
    try w.load(null);
    try w.constant(4);
    try w.line("i32.mul");
    try w.load(c.templateIoStart());
    try w.load(m.signal_code * 4);
    try mappedOffset(w, m, false);
    try w.line("i32.add");
    try w.comment(";; end of load bucket");
}

fn runError(w: *Writer, message_id: usize, line_no: usize) Error!void {
    try w.tee("$merror");
    try w.line("if");
    try w.constant(message_id);
    try w.constant(line_no);
    try w.call("$buildBufferMessage");
    try w.call("$printErrorMessage");
    try w.get("$merror");
    try w.line("return");
    try w.line("end");
}

fn createBucket(w: *Writer, cr: Inst.Create) Error!void {
    const c = w.circuit;
    try w.comment(";; create component bucket");
    try w.get("$offset");
    try w.constant(12);
    try w.line("i32.add");
    try bucket(w, cr.cmp);
    try w.constant(4);
    try w.line("i32.mul");
    try w.line("i32.add");
    if (cr.number_of_cmp > 1) try w.set("$createloopsubcmp");
    try w.constant(cr.signal_offset * c.fieldBytes());
    try w.get("$signalstart");
    try w.line("i32.add");
    if (cr.number_of_cmp == 1) {
        try w.print("call ${s}_create", .{cr.symbol});
        try createdStore(w, cr);
    } else {
        try w.set("$createloopoffset");
        if (cr.number_of_cmp == cr.defined_positions.len) {
            try w.constant(cr.number_of_cmp);
            try w.set("$createloopcounter");
            try w.line("block");
            try w.line("loop");
            try w.get("$createloopsubcmp");
            try w.get("$createloopoffset");
            try w.print("call ${s}_create", .{cr.symbol});
            try createdStore(w, cr);
            try w.get("$createloopcounter");
            try w.constant(1);
            try w.line("i32.sub");
            try w.set("$createloopcounter");
            try w.get("$createloopcounter");
            try w.line("i32.eqz");
            try w.line("br_if 1");
            try w.get("$createloopsubcmp");
            try w.constant(4);
            try w.line("i32.add");
            try w.set("$createloopsubcmp");
            try nextOffset(w, cr);
            try w.line("br 0");
            try w.line("end");
            try w.line("end");
        } else {
            if (cr.defined_positions[0] != 0) {
                try w.get("$createloopsubcmp");
                try w.constant(4 * cr.defined_positions[0]);
                try w.line("i32.add");
                try w.set("$createloopsubcmp");
            }
            try w.get("$createloopsubcmp");
            try w.get("$createloopoffset");
            try w.print("call ${s}_create", .{cr.symbol});
            try w.store(null);
            for (1..cr.defined_positions.len) |k| {
                try w.get("$createloopsubcmp");
                try w.constant(4 * (cr.defined_positions[k] - cr.defined_positions[k - 1]));
                try w.line("i32.add");
                try w.set("$createloopsubcmp");
                try nextOffset(w, cr);
                try w.get("$createloopsubcmp");
                try w.get("$createloopoffset");
                try w.print("call ${s}_create", .{cr.symbol});
                try w.store(null);
            }
        }
    }
    try w.comment(";; end create component bucket");
}

fn nextOffset(w: *Writer, cr: Inst.Create) Error!void {
    try w.get("$createloopoffset");
    try w.constant(cr.signal_offset_jump * w.circuit.fieldBytes());
    try w.line("i32.add");
    try w.set("$createloopoffset");
}

fn createdStore(w: *Writer, cr: Inst.Create) Error!void {
    if (cr.has_inputs) return w.store(null);
    try w.tee("$temp");
    try w.store(null);
    try w.get("$temp");
    try w.print("call ${s}_run", .{cr.symbol});
    try runError(w, cr.message_id, 0);
}
