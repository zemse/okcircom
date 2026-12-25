//! The Rust backend: emits a standalone cargo project (std only, edition 2021) from an `ir.Program`.
//! It follows the Zig backend: each body becomes one function over Montgomery-form locals, components
//! run as direct calls, constants are emitted in Montgomery form, long bodies run as chunks over a frame,
//! and the static runtime files (a Rust port of the Zig runtime and of the witness io lane) are copied
//! in. Function specializations that differ only in their sites and callees share one function, which
//! takes the specialization's ID (`classes.zig`); registers and locals that feed integer operations
//! hold canonical residues instead of Montgomery ones, and functions take and return values in the
//! forms their code holds them in, so values convert only where a form changes. The code is shaped
//! so that `cargo clippy -- -D warnings` passes: no `+ 0`, no tail `return`, no loop that never loops,
//! collapsed nested `if`s and no unused items. Output depends only on the program.
const std = @import("std");
const api = @import("api");
const ir = @import("ir.zig");
const lower = @import("lower.zig");
const zig_backend = @import("zig.zig");
const pack = @import("pack.zig");
const classes = @import("classes.zig");

pub const File = zig_backend.File;

/// The runtime sources every project copies, at their project paths.
pub const static_files = [_]File{
    .{ .path = "src/main.rs", .bytes = @embedFile("runtime_rust/main.rs") },
    .{ .path = "src/lib.rs", .bytes = @embedFile("runtime_rust/lib.rs") },
    .{ .path = "src/runtime.rs", .bytes = @embedFile("runtime_rust/runtime.rs") },
    .{ .path = "src/field.rs", .bytes = @embedFile("runtime_rust/field.rs") },
    .{ .path = "src/input.rs", .bytes = @embedFile("runtime_rust/input.rs") },
    .{ .path = "src/wtns.rs", .bytes = @embedFile("runtime_rust/wtns.rs") },
};

const Writer = std.Io.Writer;
const Error = Writer.Error || error{OutOfMemory};

/// `name` limited to `[A-Za-z0-9_-]` (cargo target names take no `.`), other bytes replaced by `_`;
/// never empty and never a directory cargo reserves under `target/release`.
pub fn executableName(arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    if (name.len == 0) return "witness";
    const out = try arena.dupe(u8, name);
    for (out) |*byte| {
        if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '-') byte.* = '_';
    }
    for ([_][]const u8{ "build", "deps", "examples", "incremental" }) |reserved| {
        if (std.mem.eql(u8, out, reserved)) return std.mem.concat(arena, u8, &.{ out, "_" });
    }
    return out;
}

/// The files of the generated project, paths relative to its root, in a fixed order.
pub fn emit(arena: std.mem.Allocator, program: ir.Program, name: []const u8) Error![]const File {
    const exe = try executableName(arena, name);
    var files: std.ArrayList(File) = .empty;
    try files.append(arena, .{ .path = "Cargo.toml", .bytes = try manifestFile(arena, exe) });
    try files.appendSlice(arena, &static_files);
    try files.append(arena, .{ .path = "src/prime.rs", .bytes = try primeFile(arena, program.prime) });
    try files.append(arena, .{ .path = "src/circuit.rs", .bytes = try circuitFile(arena, program, exe) });
    return files.items;
}

/// Limbs of `prime`'s Montgomery residues: one below 2^64, four otherwise.
fn limbCount(prime: api.Prime) usize {
    return if (prime.modulus() < 1 << 64) 1 else 4;
}

/// A Rust `Fe` literal: the value's little-endian limbs.
fn fe(w: *Writer, prime: api.Prime, value: u256) Writer.Error!void {
    try w.writeByte('[');
    for (0..limbCount(prime)) |index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("0x{x}", .{@as(u64, @truncate(value >> @intCast(64 * index)))});
    }
    try w.writeByte(']');
}

/// `prime.rs`: the modulus and Montgomery constants the static `field.rs` computes with.
pub fn primeFile(arena: std.mem.Allocator, prime: api.Prime) Error![]const u8 {
    const Constants = struct { inv: u64, r2: u256, r3: u256, one: u256, mask: u256 };
    const constants: Constants = switch (prime) {
        inline else => |known| comptime blk: {
            const p = known.modulus();
            const width = 64 * if (p < 1 << 64) 1 else 4;
            var x: u64 = 1;
            for (0..6) |_| x = x *% (2 -% @as(u64, @truncate(p)) *% x);
            break :blk Constants{
                .inv = 0 -% x,
                .r2 = @as(u256, @intCast((@as(u1024, 1) << 2 * width) % p)),
                .r3 = @as(u256, @intCast((@as(u1024, 1) << 3 * width) % p)),
                .one = @as(u256, @intCast((@as(u1024, 1) << width) % p)),
                .mask = std.math.maxInt(u256) >> (256 - known.bits()),
            };
        },
    };
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print(
        \\//! The prime this witness generator computes in, as `circom --prime` names it, and its Montgomery
        \\//! constants.
        \\pub const NAME: &str = "{t}";
        \\pub const LIMBS: usize = {d};
        \\/// Bit length of the modulus, the width of `~` and of left-shift truncation.
        \\pub const BITS: u32 = {d};
        \\
    , .{ prime, limbCount(prime), prime.bits() });
    const entries = [_]struct { []const u8, []const u8, u256 }{
        .{ "", "MODULUS", prime.modulus() },
        .{ "/// `2^(128 * LIMBS) mod p`.\n", "R2", constants.r2 },
        .{ "/// `2^(192 * LIMBS) mod p`.\n", "R3", constants.r3 },
        .{ "/// One in Montgomery form.\n", "ONE", constants.one },
        .{ "/// `p / 2`: residues above it are negative for comparisons, and shift amounts above it shift the other way.\n", "HALF", prime.modulus() / 2 },
        .{ "/// `2^BITS - 1`.\n", "MASK", constants.mask },
    };
    for (entries) |entry| {
        try w.print("{s}pub const {s}: [u64; LIMBS] = ", .{ entry[0], entry[1] });
        try fe(w, prime, entry[2]);
        try w.writeAll(";\n");
        if (std.mem.eql(u8, entry[1], "MODULUS")) try w.print("/// `-p^-1 mod 2^64`.\npub const INV: u64 = 0x{x};\n", .{constants.inv});
    }
    return out.written();
}

fn manifestFile(arena: std.mem.Allocator, exe: []const u8) Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    try out.writer.print(
        \\# Generated by okcircom. `cargo build --release` builds the witness calculator
        \\# target/release/{s}; the `witness` library crate is the API. Standard library only.
        \\[package]
        \\name = "witness-{s}"
        \\version = "0.0.0"
        \\edition = "2021"
        \\publish = false
        \\autobins = false
        \\autoexamples = false
        \\autotests = false
        \\autobenches = false
        \\
        \\[workspace]
        \\
        \\[lib]
        \\name = "witness"
        \\path = "src/lib.rs"
        \\
        \\[[bin]]
        \\name = "{s}"
        \\path = "src/main.rs"
        \\
        \\[dependencies]
        \\
        \\[profile.release]
        \\opt-level = 3
        \\panic = "abort"
        \\
    , .{ exe, exe, exe });
    return out.written();
}

fn list(w: *Writer, decl: []const u8, values: []const u32) Writer.Error!void {
    try w.print("pub static {s}: [u32; {d}] = [", .{ decl, values.len });
    for (values, 0..) |value, position| {
        if (position % 16 == 0) try w.writeAll("\n   ");
        try w.print(" {d},", .{value});
    }
    try w.writeAll("\n];\n");
}

/// `pub static <decl>: rt::Packed`, `table` packed in rows of `width` words.
fn packedTable(arena: std.mem.Allocator, w: *Writer, decl: []const u8, width: u32, table: []const u32) Error!void {
    const value = try pack.pack(arena, width, table);
    try w.print("pub static {s}: rt::Packed = rt::Packed {{ width: {d}, rows: {d}", .{ decl, value.width, value.rows });
    for ([_][]const u8{ "starts", "periods", "offsets", "data" }, [_][]const u32{ value.starts, value.periods, value.offsets, value.data }) |field_name, words| {
        try w.print(", {s}: &[", .{field_name});
        for (words, 0..) |word, position| {
            if (position % 16 == 0) try w.writeAll("\n   ");
            try w.print(" {d},", .{word});
        }
        try w.writeAll("\n]");
    }
    try w.writeAll(" };\n");
}

/// A Rust byte string literal.
fn bytes(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeAll("b\"");
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(byte),
        else => try w.print("\\x{x:0>2}", .{byte}),
    };
    try w.writeByte('"');
}

/// A code comment holding `text` on one line.
fn comment(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |byte| try w.writeByte(if (byte >= ' ' and byte <= '~') byte else '?');
}

fn circuitFile(arena: std.mem.Allocator, program: ir.Program, exe: []const u8) Error![]const u8 {
    var emitter: Emitter = .{ .arena = arena, .program = program };
    try emitter.reach();
    try emitter.group();
    try emitter.deriveAbis();
    var code: Writer.Allocating = .init(arena);
    const c = &code.writer;
    try c.print(
        \\
        \\/// Runs main and every component it triggers.
        \\pub fn run(s: &mut State) -> Step<()> {{
        \\    s.created[MAIN as usize] = true;
        \\    s.ran[MAIN as usize] = true;
        \\    body_{d}(s, MAIN)
        \\}}
        \\
    , .{program.instances[program.main].body});
    for (program.bodies, 0..) |body, id| {
        if (emitter.body_reached[id]) try emitter.body(c, body, @intCast(id));
    }
    for (program.functions, 0..) |function, id| {
        if (emitter.function_reached[id] and emitter.classes.rep[id] == id) try emitter.function(c, function, @intCast(id));
    }

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\//! Generated by okcircom from the circuit's witness plan; do not edit.
        \\// Registers start at zero and keep the plan's dead stores, which rustc reports as unused assignments.
        \\#![allow(unused_assignments)]
        \\
    );
    if (emitter.uses_constants or emitter.uses_canonical_constants) emitter.uses_fe = true;
    if (emitter.uses_field) try w.writeAll("use crate::field;\n");
    if (emitter.uses_fe) try w.writeAll("use crate::field::Fe;\n");
    try w.writeAll("use crate::runtime::{self as rt, State, Step};\n\n");
    try w.writeAll("pub const NAME: &str = ");
    try w.writeByte('"');
    try w.writeAll(exe);
    try w.writeAll("\";\n");
    try w.print("pub const CELLS: usize = {d};\n", .{program.cells});
    try w.print("pub const MAIN: u32 = {d};\n", .{program.main});
    try w.print("pub const CONSTRAINT_CHECKS: bool = {};\n", .{program.constraint_checks});
    const bases = try arena.alloc(u32, program.instances.len);
    const starts = try arena.alloc(u32, program.instances.len);
    for (program.instances, bases, starts) |instance, *base, *start| {
        base.* = instance.base;
        start.* = instance.children;
    }
    try w.writeAll("/// Instance to its first storage cell.\n");
    try list(w, "BASES", bases);
    try w.writeAll("/// Instance to its first entry in `CHILDREN`, one entry per slot.\n");
    try list(w, "CHILD_STARTS", starts);
    try list(w, "CHILDREN", program.children);
    try w.writeAll("/// Storage cell to original signal ID.\n");
    try packedTable(arena, w, "ORIGINAL", 1, program.original);
    try w.writeAll("/// Original signal ID to storage cell.\n");
    try packedTable(arena, w, "CELL_OF", 1, program.cell_of);
    try w.writeAll("/// Final wire to storage cell.\n");
    try packedTable(arena, w, "WIRES", 1, program.wires);
    try w.print("pub const WIRE_COUNT: usize = {d};\n", .{program.wires.len});
    try w.print("/// Main inputs in label order.\npub static INPUTS: [rt::Input; {d}] = [\n", .{program.inputs.len});
    for (program.inputs) |input| {
        try w.writeAll("    rt::Input { name: ");
        try bytes(w, input.name);
        try w.print(", label: {d}, signal: {d}, cell: {d}, public: {} }},\n", .{ input.label, input.signal, input.cell, input.public });
    }
    try w.writeAll("];\n");
    try w.writeAll("/// Fault sites, six words each: function, block, instruction, span source, start and end, with\n/// `u32::MAX` for an absent function or span.\n");
    try packedTable(arena, w, "SITES", 6, try pack.siteWords(arena, emitter.sites));
    try w.writeAll("/// Frame cells of each chunked body.\n");
    try list(w, "FRAME_CELLS", emitter.frames.items);
    if (emitter.calls.items.len > 0) {
        try w.writeAll("/// Function to its first entry in `CALLS`, for functions whose code is shared and whose callees differ.\n");
        try list(w, "CALL_AT", emitter.call_at);
        try w.writeAll("/// The callee of each call statement of a function, in order.\n");
        try list(w, "CALLS", emitter.calls.items);
    }
    for (emitter.table_list.items, 0..) |values, id| {
        try w.writeAll("/// Numbers of a rolled loop, one per iteration.\n");
        try list(w, try std.fmt.allocPrint(arena, "TBL_{d}", .{id}), values);
    }
    if (emitter.uses_constants) {
        try w.print("/// The constant pool in Montgomery form, for constants a rolled loop varies.\nstatic CONSTS: [Fe; {d}] = [\n", .{program.constants.len});
        for (program.constants) |constant| {
            try w.writeAll("    ");
            try fe(w, program.prime, ir.montgomery(program.prime, constant));
            try w.writeAll(",\n");
        }
        try w.writeAll("];\n");
    }
    if (emitter.uses_canonical_constants) {
        try w.print("/// The constant pool as canonical residues, for constants a rolled loop varies.\nstatic CANONICAL: [Fe; {d}] = [\n", .{program.constants.len});
        for (program.constants) |constant| {
            try w.writeAll("    ");
            try fe(w, program.prime, constant);
            try w.writeAll(",\n");
        }
        try w.writeAll("];\n");
    }
    try w.writeAll(code.written());
    return out.written();
}

/// Rounds of `Emitter.deriveAbis` at most.
const abi_rounds = 6;

/// Top-level statements per function of a long body.
const chunk_statements = 64;

/// A condition register tested nonzero (`positive`) or zero.
const Condition = struct { register: ir.Number, positive: bool };

const Branch = @FieldType(ir.Statement, "branch");

/// How a register or local holds its value: in Montgomery form, as signals do, or as the canonical
/// residue, which integer and comparison operations take without converting.
const Form = enum { mont, canonical };

/// The forms a function takes its arguments and returns its results in: those its own code holds the
/// parameters and returned values in, so a call converts only where the caller holds the other form.
const Abi = struct { parameters: []const Form, results: []const Form };

const Uses = struct { s: bool = false, inst: bool = false, base: bool = false, kids: bool = false, out: bool = false, args: bool = false, f: bool = false, fid: bool = false };

/// Union-find over a unit's variables (registers, then locals) with each group's vote for canonical
/// form: positive wants canonical.
const Votes = struct {
    parent: []u32,
    canonical: []i64,
    registers: u32,
    /// Per function, the representative whose `Abi` calls use; arguments, results, parameters and
    /// returned values vote for it. Unset while the ABIs are being derived: they then vote nothing.
    rep: []const u32 = &.{},
    abi: ?[]const Abi = null,
    /// The `Abi` of the function voting, if any.
    own: ?Abi = null,
    /// Forms of a first round: a product's factors then vote for the form its result took, since two
    /// canonical factors multiply as integers when small and a mixed product is canonical.
    products: ?[]const Form = null,

    fn find(self: *Votes, variable: u32) u32 {
        var at = variable;
        while (self.parent[at] != at) {
            self.parent[at] = self.parent[self.parent[at]];
            at = self.parent[at];
        }
        return at;
    }

    fn position(self: *Votes, n: ir.Number, local: bool) ?u32 {
        if (n.variable != null) return null;
        return if (local) self.registers + n.first else n.first;
    }

    fn join(self: *Votes, a: ir.Number, a_local: bool, b: ir.Number, b_local: bool) void {
        const x = self.find(self.position(a, a_local) orelse return);
        const y = self.find(self.position(b, b_local) orelse return);
        if (x == y) return;
        const low = @min(x, y);
        const high = @max(x, y);
        self.parent[high] = low;
        self.canonical[low] += self.canonical[high];
    }

    fn want(self: *Votes, n: ir.Number, local: bool, form: Form, weight: i64) void {
        const root = self.find(self.position(n, local) orelse return);
        self.canonical[root] += if (form == .canonical) weight else -weight;
    }

    fn block(self: *Votes, code: ir.Block, weight: i64) void {
        for (code) |statement| switch (statement) {
            .constant, .create_component, .assert => {},
            .load_local => |op| self.join(op.result, false, op.local, true),
            .store_local => |op| self.join(op.local, true, op.value, false),
            .load_signal => |op| {
                self.want(op.result, false, .mont, weight);
                if (op.address.index) |index| self.want(index, false, .canonical, weight);
            },
            .store_signal => |op| {
                self.want(op.value, false, .mont, weight);
                if (op.address.index) |index| self.want(index, false, .canonical, weight);
            },
            .unary => |op| switch (op.opcode) {
                .neg => self.join(op.result, false, op.operand, false),
                .complement => {
                    self.want(op.operand, false, .canonical, weight);
                    self.want(op.result, false, .canonical, weight);
                },
                else => {},
            },
            .binary => |op| switch (op.opcode) {
                .add, .sub => {
                    self.join(op.result, false, op.left, false);
                    self.join(op.result, false, op.right, false);
                },
                .eq, .ne => self.join(op.left, false, op.right, false),
                .mul => if (self.products) |forms| {
                    if (op.result.variable == null) {
                        const form = forms[op.result.first];
                        self.want(op.left, false, form, weight);
                        self.want(op.right, false, form, weight);
                    }
                },
                .div => for ([_]ir.Number{ op.result, op.left, op.right }) |n| self.want(n, false, .mont, weight),
                .pow => {
                    self.want(op.left, false, .mont, weight);
                    self.want(op.right, false, .canonical, weight);
                    self.want(op.result, false, .mont, weight);
                },
                .int_div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor => for ([_]ir.Number{ op.result, op.left, op.right }) |n| self.want(n, false, .canonical, weight),
                .lt, .le, .gt, .ge => {
                    self.want(op.left, false, .canonical, weight);
                    self.want(op.right, false, .canonical, weight);
                },
                else => {},
            },
            .check_constraint => |op| self.join(op.left, false, op.right, false),
            .branch => |op| {
                self.block(op.then, weight);
                self.block(op.otherwise, weight);
            },
            .loop => |op| {
                const inner = weight *| 16;
                self.block(op.header, inner);
                self.block(op.body, inner);
            },
            .log => |op| for (op.arguments) |argument| switch (argument) {
                .value => |value| self.want(value, false, .mont, weight),
                .text => {},
            },
            .call => |op| if (self.abi) |abis| {
                const abi = abis[self.rep[op.function]];
                for (op.arguments, abi.parameters) |argument, form| self.want(argument, false, form, weight);
                for (op.results, abi.results) |result, form| self.want(result, false, form, weight);
            },
            .@"return" => |op| if (self.own) |abi| {
                for (op.values, abi.results) |value, form| self.want(value, false, form, weight);
            },
            .repeat => |op| self.block(op.body, weight *| op.count),
        };
    }
};

const Emitter = struct {
    arena: std.mem.Allocator,
    program: ir.Program,
    body_reached: []bool = &.{},
    function_reached: []bool = &.{},
    /// Per code unit: variables read and written by its statements. With `indexed` every one counts
    /// as both: they live in the frame `f`, which rustc does not track per element.
    reads: []bool = &.{},
    writes: []bool = &.{},
    /// Registers come first in `reads` and `writes`, then locals.
    registers: u32 = 0,
    indexed: bool = false,
    uses: Uses = .{},
    in_function: bool = false,
    function_results: u32 = 0,
    slots: []const ir.Slot = &.{},
    /// Variables of the unit's repeats that emitted code reads.
    used: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Emitted body text to the first body with it.
    bodies: std.StringHashMapUnmanaged(u32) = .empty,
    /// Cells of each chunked body's frame.
    frames: std.ArrayList(u32) = .empty,
    /// Repeat tables by content, numbered in first-use order.
    tables: std.StringHashMapUnmanaged(u32) = .empty,
    table_list: std.ArrayList([]const u32) = .empty,
    /// Some varying constant reads the Montgomery constant table.
    uses_constants: bool = false,
    uses_field: bool = false,
    uses_fe: bool = false,
    classes: classes.Classes = undefined,
    /// Per variable of the body or function being emitted (registers, then locals): its form.
    forms: []const Form = &.{},
    /// Per representative function, its `Abi`.
    abis: []const Abi = &.{},
    /// The `Abi` of the function being emitted.
    own: Abi = .{ .parameters = &.{}, .results = &.{} },
    /// Some varying constant reads the canonical constant table.
    uses_canonical_constants: bool = false,
    /// Per representative function: the functions sharing its code.
    members: [][]const u32 = &.{},
    /// The emitted site table; a representative's sites move down by `shift`.
    sites: []const ir.Site = &.{},
    first_site: []u32 = &.{},
    shift: u32 = 0,
    /// The emitted function's call statements, by site, to their position.
    call_positions: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Per function, its first entry in `calls` (zero when it has none).
    call_at: []u32 = &.{},
    calls: std.ArrayList(u32) = .empty,
    /// Per representative: its members' callees are in `calls`.
    tabled: []bool = &.{},
    /// The representative being emitted.
    current: u32 = 0,
    /// Emitting a chunk of a function, whose `return` gives `Ok(true)`.
    chunk_return: bool = false,

    /// Marks the bodies and functions a run can reach from main; only those are emitted, since rustc
    /// reports unused functions.
    fn reach(self: *Emitter) error{OutOfMemory}!void {
        self.body_reached = try self.arena.alloc(bool, self.program.bodies.len);
        self.function_reached = try self.arena.alloc(bool, self.program.functions.len);
        @memset(self.body_reached, false);
        @memset(self.function_reached, false);
        var bodies: std.ArrayList(u32) = .empty;
        var functions: std.ArrayList(u32) = .empty;
        const first = self.program.instances[self.program.main].body;
        self.body_reached[first] = true;
        try bodies.append(self.arena, first);
        while (true) {
            if (bodies.pop()) |id| {
                const code = self.program.bodies[id];
                try self.reachBlock(code.code, code.slots, &bodies, &functions);
            } else if (functions.pop()) |id| {
                try self.reachBlock(self.program.functions[id].code, &.{}, &bodies, &functions);
            } else break;
        }
    }

    /// Groups the reached functions sharing code (`classes.zig`) and lays out the site table: body
    /// sites, then each representative's own, so specializations' sites are not emitted.
    fn group(self: *Emitter) error{OutOfMemory}!void {
        const program = self.program;
        self.classes = try classes.group(self.arena, program, self.function_reached);
        var members: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
        for (self.classes.rep, 0..) |rep, id| {
            if (rep == std.math.maxInt(u32)) continue;
            const entry = try members.getOrPut(self.arena, rep);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(self.arena, @intCast(id));
        }
        self.members = try self.arena.alloc([]const u32, program.functions.len);
        @memset(self.members, &.{});
        for (members.keys(), members.values()) |rep, list_of| self.members[rep] = list_of.items;
        self.call_at = try self.arena.alloc(u32, program.functions.len);
        @memset(self.call_at, 0);
        self.tabled = try self.arena.alloc(bool, program.functions.len);
        @memset(self.tabled, false);
        self.first_site = try self.arena.alloc(u32, program.functions.len);
        @memcpy(self.first_site, self.classes.start);
        if (!self.classes.contiguous) {
            self.sites = program.sites;
            return;
        }
        var sites: std.ArrayList(ir.Site) = .empty;
        try sites.appendSlice(self.arena, program.sites[0..self.classes.body_sites]);
        for (self.classes.rep, 0..) |rep, id| {
            if (rep != id or self.classes.count[id] == 0) continue;
            self.first_site[id] = @intCast(sites.items.len);
            const start = self.classes.start[id];
            try sites.appendSlice(self.arena, program.sites[start .. start + self.classes.count[id]]);
        }
        self.sites = sites.items;
    }

    /// Derives every representative's `Abi` from the forms its code chooses: first with calls,
    /// parameters and returns voting nothing, then again with them voting for the previous round's
    /// ABIs, until no ABI changes (at most `abi_rounds` rounds).
    fn deriveAbis(self: *Emitter) error{OutOfMemory}!void {
        for (0..abi_rounds) |_| {
            const abis = try self.abiRound();
            const settled = self.abis.len > 0 and for (abis, self.abis) |new, old| {
                if (!std.mem.eql(Form, new.parameters, old.parameters) or !std.mem.eql(Form, new.results, old.results)) break false;
            } else true;
            self.abis = abis;
            if (settled) return;
        }
    }

    fn abiRound(self: *Emitter) error{OutOfMemory}![]const Abi {
        const abis = try self.arena.alloc(Abi, self.program.functions.len);
        for (abis, self.program.functions, 0..) |*abi, code, id| {
            abi.* = .{ .parameters = &.{}, .results = &.{} };
            if (self.classes.rep[id] != id) continue;
            const own: ?Abi = if (self.abis.len > 0) self.abis[id] else null;
            const forms = try self.chooseForms(code.code, code.registers, code.locals, own, code.indexed);
            const parameters = try self.arena.alloc(Form, code.parameters);
            @memcpy(parameters, forms[code.registers..][0..code.parameters]);
            const votes = try self.arena.alloc(i64, code.results);
            @memset(votes, 0);
            returnVotes(code.code, forms, code.indexed, votes);
            const results = try self.arena.alloc(Form, code.results);
            for (results, votes) |*form, vote| form.* = if (vote > 0) .canonical else .mont;
            abi.* = .{ .parameters = parameters, .results = results };
        }
        return abis;
    }

    fn returnVotes(block: ir.Block, forms: []const Form, indexed: bool, votes: []i64) void {
        for (block) |statement| switch (statement) {
            .@"return" => |op| for (op.values, votes) |value, *vote| {
                const form: Form = if (indexed or value.variable != null) .mont else forms[value.first];
                vote.* += if (form == .canonical) 1 else -1;
            },
            .branch => |op| {
                returnVotes(op.then, forms, indexed, votes);
                returnVotes(op.otherwise, forms, indexed, votes);
            },
            .loop => |op| {
                returnVotes(op.header, forms, indexed, votes);
                returnVotes(op.body, forms, indexed, votes);
            },
            .repeat => |op| returnVotes(op.body, forms, indexed, votes),
            else => {},
        };
    }

    fn reachBlock(self: *Emitter, block: ir.Block, slots: []const ir.Slot, bodies: *std.ArrayList(u32), functions: *std.ArrayList(u32)) error{OutOfMemory}!void {
        for (block) |statement| switch (statement) {
            .store_signal => |op| if (op.address.slot) |slot| {
                if (op.trigger != .not_last) try self.reachBody(slots[slot.first].body, bodies);
            },
            .create_component => |op| if (slots[op.slot.first].inputs == 0) try self.reachBody(slots[op.slot.first].body, bodies),
            .call => |op| if (!self.function_reached[op.function]) {
                self.function_reached[op.function] = true;
                try functions.append(self.arena, op.function);
            },
            .branch => |op| {
                try self.reachBlock(op.then, slots, bodies, functions);
                try self.reachBlock(op.otherwise, slots, bodies, functions);
            },
            .loop => |op| {
                try self.reachBlock(op.header, slots, bodies, functions);
                try self.reachBlock(op.body, slots, bodies, functions);
            },
            .repeat => |op| try self.reachBlock(op.body, slots, bodies, functions),
            else => {},
        };
    }

    fn reachBody(self: *Emitter, id: u32, bodies: *std.ArrayList(u32)) error{OutOfMemory}!void {
        if (self.body_reached[id]) return;
        self.body_reached[id] = true;
        try bodies.append(self.arena, id);
    }

    fn reset(self: *Emitter, registers: u32, locals: u32, indexed: bool) error{OutOfMemory}!void {
        self.registers = registers;
        self.indexed = indexed;
        self.reads = try self.arena.alloc(bool, registers + locals);
        self.writes = try self.arena.alloc(bool, registers + locals);
        @memset(self.reads, indexed);
        @memset(self.writes, indexed);
        self.uses = .{};
        self.used.clearRetainingCapacity();
    }

    /// Chooses each variable's form for code over `registers` and `locals`: variables an addition,
    /// subtraction, negation, copy or equality joins share one, and each group takes the form most of
    /// its weighted uses and definitions want (canonical for integer operations, comparisons and
    /// indexes, Montgomery for signals and `log`, the callee's or own ABI for arguments, results,
    /// parameters and returned values). A second round adds the factors' votes for their product's
    /// first-round form. Indexed code keeps Montgomery form throughout.
    fn chooseForms(self: *Emitter, code: ir.Block, registers: u32, locals: u32, own: ?Abi, indexed: bool) error{OutOfMemory}![]const Form {
        const count = registers + locals;
        const forms = try self.arena.alloc(Form, count);
        @memset(forms, .mont);
        if (indexed or count == 0) return forms;
        var votes: Votes = .{
            .parent = try self.arena.alloc(u32, count),
            .canonical = try self.arena.alloc(i64, count),
            .registers = registers,
            .rep = self.classes.rep,
            .abi = if (self.abis.len > 0) self.abis else null,
            .own = own,
        };
        for (0..2) |round| {
            for (votes.parent, 0..) |*parent, variable| parent.* = @intCast(variable);
            @memset(votes.canonical, 0);
            if (round == 1) votes.products = try self.arena.dupe(Form, forms);
            if (own) |abi| for (abi.parameters, 0..) |form, local| votes.want(.{ .first = @intCast(local) }, true, form, 1);
            votes.block(code, 1);
            for (forms, 0..) |*form, variable| {
                form.* = if (votes.canonical[votes.find(@intCast(variable))] > 0) .canonical else .mont;
            }
        }
        return forms;
    }

    /// The form of register (`local` false) or local `n`.
    fn formOf(self: *Emitter, n: ir.Number, local: bool) Form {
        if (self.indexed or n.variable != null) return .mont;
        return self.forms[if (local) self.registers + n.first else n.first];
    }

    /// Register `n` in form `want`, converted when it is held in the other.
    fn operand(self: *Emitter, w: *Writer, n: ir.Number, want: Form) Error!void {
        const held = self.formOf(n, false);
        if (held == want) return self.reg(w, n);
        self.uses_field = true;
        try w.writeAll(if (want == .mont) "field::to_mont(" else "field::from_mont(");
        try self.reg(w, n);
        try w.writeAll(")");
    }

    /// Opens a value of form `natural` assigned to `result`: a conversion when `result` holds the
    /// other form. `closeValue` closes it.
    fn openValue(self: *Emitter, w: *Writer, result: ir.Number, natural: Form) Error!bool {
        if (self.formOf(result, false) == natural) return false;
        self.uses_field = true;
        try w.writeAll(if (natural == .mont) "field::from_mont(" else "field::to_mont(");
        return true;
    }

    fn allMont(forms: []const Form) bool {
        for (forms) |form| if (form != .mont) return false;
        return true;
    }

    /// The conversion into `form`.
    fn convert(form: Form) []const u8 {
        return if (form == .mont) "to_mont" else "from_mont";
    }

    fn closeValue(w: *Writer, converted: bool) Writer.Error!void {
        if (converted) try w.writeAll(")");
    }

    /// The variable of register `n` (fixed outside indexed units).
    fn r(n: ir.Number) u32 {
        return n.first;
    }

    /// The variable of local `n`.
    fn l(self: *Emitter, n: ir.Number) u32 {
        return self.registers + n.first;
    }

    /// Marks `variable` read by emitted code; true when it was not yet.
    fn read(self: *Emitter, variable: u32) bool {
        if (self.indexed or self.reads[variable]) return false;
        self.reads[variable] = true;
        return true;
    }

    fn write(self: *Emitter, variable: u32) void {
        if (self.indexed) return;
        self.writes[variable] = true;
    }

    /// `\` and `%` fault on a zero divisor, so they run even when their result is unused.
    fn checked(opcode: ir.Opcode) bool {
        return opcode == .int_div or opcode == .mod;
    }

    /// Whether `statement` emits code: a pure statement does only when something reads its result
    /// (rustc reports variables assigned but never read), a branch only when an arm emits code.
    fn emits(self: *Emitter, statement: ir.Statement) bool {
        if (self.indexed) return true;
        return switch (statement) {
            .constant => |op| self.reads[r(op.result)],
            .load_local => |op| self.reads[r(op.result)],
            .store_local => |op| self.reads[self.l(op.local)],
            .unary => |op| self.reads[r(op.result)],
            .binary => |op| self.reads[r(op.result)] or checked(op.opcode),
            .branch => |op| self.effective(op.then) or self.effective(op.otherwise),
            .repeat => |op| self.effective(op.body),
            else => true,
        };
    }

    fn effective(self: *Emitter, block: ir.Block) bool {
        for (block) |statement| if (self.emits(statement)) return true;
        return false;
    }

    /// The branch that is the only statement of `block` emitting code, if any.
    fn sole(self: *Emitter, block: ir.Block) ?Branch {
        var found: ?Branch = null;
        for (block) |statement| if (self.emits(statement)) {
            if (found != null or statement != .branch) return null;
            found = statement.branch;
        };
        return found;
    }

    /// Records which registers and locals the unit's emitted code reads and writes: the least
    /// fixpoint of reads by code that runs for its effects and by pure code whose result is read.
    /// With `framed`, everything written is read by the write-back to the frame.
    fn scan(self: *Emitter, block: ir.Block, framed: bool) void {
        if (self.indexed) return;
        while (true) {
            var changed = self.scanPass(block);
            if (framed) for (self.reads, self.writes) |*rd, wr| {
                if (wr and !rd.*) {
                    rd.* = true;
                    changed = true;
                }
            };
            if (!changed) return;
        }
    }

    fn scanPass(self: *Emitter, block: ir.Block) bool {
        var changed = false;
        for (block) |statement| switch (statement) {
            .constant => |op| self.write(r(op.result)),
            .load_local => |op| {
                self.write(r(op.result));
                if (self.reads[r(op.result)]) changed = self.read(self.l(op.local)) or changed;
            },
            .store_local => |op| {
                self.write(self.l(op.local));
                if (self.reads[self.l(op.local)]) changed = self.read(r(op.value)) or changed;
            },
            .load_signal => |op| {
                if (op.address.index) |index| changed = self.read(r(index)) or changed;
                self.write(r(op.result));
            },
            .store_signal => |op| {
                if (op.address.index) |index| changed = self.read(r(index)) or changed;
                changed = self.read(r(op.value)) or changed;
            },
            .unary => |op| {
                self.write(r(op.result));
                if (self.reads[r(op.result)]) changed = self.read(r(op.operand)) or changed;
            },
            .binary => |op| {
                self.write(r(op.result));
                if (self.reads[r(op.result)] or checked(op.opcode)) {
                    changed = self.read(r(op.left)) or changed;
                    changed = self.read(r(op.right)) or changed;
                }
            },
            .check_constraint => |op| {
                changed = self.read(r(op.left)) or changed;
                changed = self.read(r(op.right)) or changed;
            },
            .assert => |op| changed = self.read(r(op.condition)) or changed,
            .branch => |op| {
                changed = self.scanPass(op.then) or changed;
                changed = self.scanPass(op.otherwise) or changed;
                if (self.emits(statement)) changed = self.read(r(op.condition)) or changed;
            },
            .loop => |op| {
                changed = self.scanPass(op.header) or changed;
                changed = self.read(r(op.condition)) or changed;
                changed = self.scanPass(op.body) or changed;
            },
            .create_component => {},
            .log => |op| for (op.arguments) |argument| switch (argument) {
                .value => |register| changed = self.read(r(register)) or changed,
                .text => {},
            },
            .call => |op| {
                for (op.arguments) |argument| changed = self.read(r(argument)) or changed;
                for (op.results) |result| self.write(r(result));
            },
            .@"return" => |op| if (self.in_function) for (op.values) |value| {
                changed = self.read(r(value)) or changed;
            },
            .repeat => |op| changed = self.scanPass(op.body) or changed,
        };
        return changed;
    }

    /// The name of fixed variable `variable`: `rN` for registers, `lN` for locals, or its frame cell.
    fn name(self: *Emitter, w: *Writer, variable: u32) Writer.Error!void {
        if (self.indexed) {
            self.uses.f = true;
            return w.print("f[{d}]", .{variable});
        }
        if (variable < self.registers) try w.print("r{d}", .{variable}) else try w.print("l{d}", .{variable - self.registers});
    }

    /// Writes number `n`: its value, or the variable holding it.
    fn num(self: *Emitter, w: *Writer, n: ir.Number) Error!void {
        if (n.variable) |variable| {
            try self.used.put(self.arena, variable, {});
            try w.print("v{d}", .{variable});
        } else try w.print("{d}", .{n.first});
    }

    fn reg(self: *Emitter, w: *Writer, n: ir.Number) Error!void {
        if (n.variable) |variable| {
            self.uses.f = true;
            try self.used.put(self.arena, variable, {});
            return w.print("f[v{d} as usize]", .{variable});
        }
        return self.name(w, n.first);
    }

    fn loc(self: *Emitter, w: *Writer, n: ir.Number) Error!void {
        if (n.variable) |variable| {
            self.uses.f = true;
            try self.used.put(self.arena, variable, {});
            return w.print("f[{d} + v{d} as usize]", .{ self.registers, variable });
        }
        return self.name(w, self.l(n));
    }

    /// The first of `list` when it is consecutive fixed registers, more than one.
    fn consecutive(numbers: []const ir.Number) ?u32 {
        if (numbers.len < 2) return null;
        for (numbers, 0..) |n, position| {
            if (n.variable != null or n.first != numbers[0].first + position) return null;
        }
        return numbers[0].first;
    }

    fn body(self: *Emitter, w: *Writer, code: ir.Body, id: u32) Error!void {
        self.in_function = false;
        self.shift = 0;
        self.forms = try self.chooseForms(code.code, code.registers, code.locals, null, code.indexed);
        self.slots = code.slots;
        try w.writeAll("\n/// ");
        try comment(w, code.name);
        if (code.code.len <= chunk_statements and !code.indexed) {
            const text = try self.unit(code.code, code.registers, code.locals, false, false);
            // Specializations whose code came out identical share one function.
            const entry = try self.bodies.getOrPut(self.arena, text);
            if (entry.found_existing) {
                try w.print("\nfn body_{d}(s: &mut State, inst: u32) -> Step<()> {{\n    body_{d}(s, inst)\n}}\n", .{ id, entry.value_ptr.* });
                return;
            }
            entry.value_ptr.* = id;
            // The body counts as one frame while it runs, whichever way it returns.
            try w.print("\nfn body_{d}(s: &mut State, inst: u32) -> Step<()> {{\n    s.depth += 1;\n    let ran = run_{d}(s, inst);\n    s.depth -= 1;\n    ran\n}}\n", .{ id, id });
            try w.print("\nfn run_{d}({s}: &mut State, {s}: u32) -> Step<()> {{\n", .{ id, if (self.uses.s) "s" else "_s", if (self.uses.inst) "inst" else "_inst" });
            try w.writeAll(text);
            try w.writeAll("}\n");
            return;
        }
        // A long or indexed body runs as chunks over a frame in `State::frames`, which bounds the
        // size of each function rustc optimizes. A body never runs nested in itself, so one frame
        // each.
        const cells = code.registers + code.locals;
        const frame_id: u32 = @intCast(self.frames.items.len);
        try self.frames.append(self.arena, cells);
        var chunks: u32 = 0;
        var start: usize = 0;
        while (start < code.code.len) : (start += chunk_statements) {
            const end = @min(start + chunk_statements, code.code.len);
            const text = try self.unit(code.code[start..end], code.registers, code.locals, true, code.indexed);
            var any = self.uses.f;
            if (!code.indexed) for (self.reads, self.writes) |rd, wr| {
                any = any or rd or wr;
            };
            self.uses_fe = true;
            try w.print("\n#[inline(never)]\nfn body_{d}_{d}({s}: &mut State, {s}: u32, {s}: &mut [Fe]) -> Step<()> {{\n", .{ id, chunks, if (self.uses.s) "s" else "_s", if (self.uses.inst) "inst" else "_inst", if (any) "f" else "_f" });
            try w.writeAll(text);
            try w.writeAll("}\n");
            chunks += 1;
        }
        try w.print("\nfn body_{d}(s: &mut State, inst: u32) -> Step<()> {{\n    s.depth += 1;\n    let mut f = std::mem::take(&mut s.frames[{d}]);\n", .{ id, frame_id });
        for (0..chunks) |chunk| try w.print("    body_{d}_{d}(s, inst, &mut f)?;\n", .{ id, chunk });
        try w.print("    s.frames[{d}] = f;\n    s.depth -= 1;\n    Ok(())\n}}\n", .{frame_id});
    }

    /// The text of one body function, or of one chunk reading and writing back its registers and
    /// locals through the frame `f` (or, `indexed`, using it directly).
    fn unit(self: *Emitter, statements: ir.Block, registers: u32, locals: u32, framed: bool, indexed: bool) Error![]const u8 {
        try self.reset(registers, locals, indexed);
        self.scan(statements, framed);
        var code_text: Writer.Allocating = .init(self.arena);
        const returns = lower.blockTerminates(statements);
        try self.emitBlock(&code_text.writer, statements, 1, returns and !framed);
        var text: Writer.Allocating = .init(self.arena);
        const t = &text.writer;
        if (self.uses.base) try t.writeAll("    let base = rt::base(inst);\n");
        if (self.uses.kids) try t.writeAll("    let kids = rt::kids(inst);\n");
        if (self.uses.base or self.uses.kids) self.uses.inst = true;
        if (!indexed) for (self.reads, self.writes, 0..) |rd, wr, variable| {
            if (!rd) continue;
            try t.print("    let {s}", .{if (wr) "mut " else ""});
            try self.name(t, @intCast(variable));
            if (framed) {
                try t.print(" = f[{d}];\n", .{variable});
            } else {
                self.uses_field = true;
                try t.writeAll(" = field::ZERO;\n");
            }
        };
        try t.writeAll(code_text.written());
        if (framed and !indexed) {
            for (self.writes, 0..) |wr, variable| if (wr) {
                try t.print("    f[{d}] = ", .{variable});
                try self.name(t, @intCast(variable));
                try t.writeAll(";\n");
            };
        }
        if (!returns or framed) try t.writeAll("    Ok(())\n");
        return text.written();
    }

    fn function(self: *Emitter, w: *Writer, code: ir.Function, id: u32) Error!void {
        try self.reset(code.registers, code.locals, code.indexed);
        self.shift = self.classes.start[id] -% self.first_site[id];
        self.current = id;
        self.own = self.abis[id];
        self.forms = try self.chooseForms(code.code, code.registers, code.locals, self.own, code.indexed);
        self.call_positions.clearRetainingCapacity();
        try classes.callPositions(self.arena, code.code, &self.call_positions);
        self.in_function = true;
        self.function_results = code.results;
        self.slots = &.{};
        if (code.indexed and code.code.len > chunk_statements) return self.chunkedFunction(w, code, id);
        self.scan(code.code, false);
        var text: Writer.Allocating = .init(self.arena);
        try self.emitBlock(&text.writer, code.code, 1, !code.falls_through);
        if (code.falls_through) {
            self.uses.s = true;
            self.uses.fid = true;
            try text.writer.writeAll("    Err(rt::missing_return(s, fid))\n");
        }
        try w.writeAll("\n/// ");
        try comment(w, code.name);
        self.uses_fe = true;
        var parameters: Writer.Allocating = .init(self.arena);
        if (code.indexed) {
            // Registers, then locals, the parameters first among them.
            self.uses_field = true;
            try parameters.writer.print("    let mut f = [field::ZERO; {d}];\n", .{code.registers + code.locals});
            if (code.parameters > 0) {
                self.uses.args = true;
                try parameters.writer.print("    f[{d}..{d}].copy_from_slice(args);\n", .{ code.registers, code.registers + code.parameters });
            }
        } else for (0..code.parameters) |local| {
            const variable: u32 = @intCast(code.registers + local);
            if (!self.reads[variable]) continue;
            self.uses.args = true;
            try parameters.writer.print("    let {s}", .{if (self.writes[variable]) "mut " else ""});
            try self.name(&parameters.writer, variable);
            if (self.forms[variable] != self.own.parameters[local]) {
                self.uses_field = true;
                try parameters.writer.print(" = field::{s}(args[{d}]);\n", .{ convert(self.forms[variable]), local });
            } else try parameters.writer.print(" = args[{d}];\n", .{local});
        }
        // A recursive function may pass the state only to itself (clippy's `only_used_in_recursion`);
        // it must still take it, as every function does.
        if (self.callsItself(code.code, id)) try w.writeAll("\n#[allow(clippy::only_used_in_recursion)]");
        try w.print("\nfn func_{d}({s}: &mut State, {s}: u32, {s}: &[Fe; {d}]) -> Step<[Fe; {d}]> {{\n", .{
            id,
            if (self.uses.s) "s" else "_s",
            if (self.uses.fid) "fid" else "_fid",
            if (self.uses.args) "args" else "_args",
            code.parameters,
            code.results,
        });
        try w.writeAll(parameters.written());
        if (!code.indexed) for (self.reads, self.writes, 0..) |rd, wr, variable| {
            if (!rd) continue;
            if (variable >= code.registers and variable < code.registers + code.parameters) continue;
            self.uses_field = true;
            try w.print("    let {s}", .{if (wr) "mut " else ""});
            try self.name(w, @intCast(variable));
            try w.writeAll(" = field::ZERO;\n");
        };
        try w.writeAll(text.written());
        try w.writeAll("}\n");
    }

    /// A long indexed function: its frame lives in the function, which runs its top-level statements
    /// in chunks of `chunk_statements`, each a function of its own that returns whether the code
    /// returned. As for bodies, this bounds what rustc optimizes per function.
    fn chunkedFunction(self: *Emitter, w: *Writer, code: ir.Function, id: u32) Error!void {
        self.uses_fe = true;
        self.uses_field = true;
        self.chunk_return = true;
        defer self.chunk_return = false;
        var chunks: u32 = 0;
        var start: usize = 0;
        while (start < code.code.len) : (start += chunk_statements) {
            const end = @min(start + chunk_statements, code.code.len);
            self.uses = .{};
            self.used.clearRetainingCapacity();
            const returns = end == code.code.len and !code.falls_through;
            var text: Writer.Allocating = .init(self.arena);
            try self.emitBlock(&text.writer, code.code[start..end], 1, returns);
            if (!returns) try text.writer.writeAll("    Ok(false)\n");
            try w.print("\n#[inline(never)]\nfn func_{d}_{d}({s}: &mut State, {s}: u32, {s}: &mut [Fe], {s}: &mut [Fe; {d}]) -> Step<bool> {{\n", .{
                id,
                chunks,
                if (self.uses.s) "s" else "_s",
                if (self.uses.fid) "fid" else "_fid",
                if (self.uses.f) "f" else "_f",
                if (self.uses.out) "out" else "_out",
                code.results,
            });
            try w.writeAll(text.written());
            try w.writeAll("}\n");
            chunks += 1;
        }
        try w.writeAll("\n/// ");
        try comment(w, code.name);
        try w.print("\nfn func_{d}(s: &mut State, fid: u32, {s}: &[Fe; {d}]) -> Step<[Fe; {d}]> {{\n", .{ id, if (code.parameters > 0) "args" else "_args", code.parameters, code.results });
        // Registers, then locals, the parameters first among them.
        try w.print("    let mut f = [field::ZERO; {d}];\n    let mut out = [field::ZERO; {d}];\n", .{ code.registers + code.locals, code.results });
        if (code.parameters > 0) try w.print("    f[{d}..{d}].copy_from_slice(args);\n", .{ code.registers, code.registers + code.parameters });
        for (0..chunks) |chunk| {
            if (chunk + 1 == chunks and !code.falls_through) {
                try w.print("    func_{d}_{d}(s, fid, &mut f, &mut out)?;\n    Ok(out)\n}}\n", .{ id, chunk });
                return;
            }
            try w.print("    if func_{d}_{d}(s, fid, &mut f, &mut out)? {{\n        return Ok(out);\n    }}\n", .{ id, chunk });
        }
        try w.writeAll("    Err(rt::missing_return(s, fid))\n}\n");
    }

    fn callsItself(self: *Emitter, block: ir.Block, id: u32) bool {
        for (block) |statement| switch (statement) {
            .call => |op| if (self.classes.rep[op.function] == id) return true,
            .branch => |op| if (self.callsItself(op.then, id) or self.callsItself(op.otherwise, id)) return true,
            .loop => |op| if (self.callsItself(op.header, id) or self.callsItself(op.body, id)) return true,
            .repeat => |op| if (self.callsItself(op.body, id)) return true,
            else => {},
        };
        return false;
    }

    fn frame(self: *Emitter) []const u8 {
        if (self.in_function) {
            self.uses.fid = true;
            return "rt::FN | fid";
        }
        self.uses.inst = true;
        return "inst";
    }

    /// `, frame, site)?`, closing a runtime call.
    fn tail(self: *Emitter, w: *Writer, site: ir.Number) Error!void {
        try w.print(", {s}, ", .{self.frame()});
        try self.siteNumber(w, site);
        try w.writeAll(")?");
    }

    /// A site number, moved to the emitted site table.
    fn siteNumber(self: *Emitter, w: *Writer, n: ir.Number) Error!void {
        if (n.variable == null or self.shift == 0) return self.num(w, if (n.variable == null) .fixed(n.first -% self.shift) else n);
        try self.num(w, n);
        try w.print(" - {d}", .{self.shift});
    }

    /// The function ID a call passes: the callee's, or in shared code, the callee of the running
    /// specialization `fid`: itself, or looked up in `CALLS`.
    fn callee(self: *Emitter, w: *Writer, op: @FieldType(ir.Statement, "call")) Error!void {
        if (!self.in_function) return w.print("{d}", .{op.function});
        const position = self.call_positions.get(classes.numberKey(op.site)).?;
        const members = self.members[self.current];
        const first = self.classes.callees[members[0]][position];
        var same = true;
        var itself = true;
        for (members) |member| {
            const target = self.classes.callees[member][position];
            same = same and target == first;
            itself = itself and target == member;
        }
        if (same) return w.print("{d}", .{first});
        self.uses.fid = true;
        if (itself) return w.writeAll("fid");
        if (!self.tabled[self.current]) {
            self.tabled[self.current] = true;
            for (members) |member| {
                self.call_at[member] = @intCast(self.calls.items.len);
                try self.calls.appendSlice(self.arena, self.classes.callees[member]);
            }
        }
        try w.writeAll("CALLS[CALL_AT[fid as usize] as usize");
        if (position > 0) try w.print(" + {d}", .{position});
        try w.writeAll("]");
    }

    fn indent(w: *Writer, depth: u32) Writer.Error!void {
        for (0..depth) |_| try w.writeAll("    ");
    }

    /// Emits `statements`; with `tail`, the block always returns and its last statement is the
    /// function's value, written without `return` (clippy's `needless_return`).
    fn emitBlock(self: *Emitter, w: *Writer, statements: ir.Block, depth: u32, tail_value: bool) Error!void {
        for (statements, 0..) |statement, position| try self.emitStatement(w, statement, depth, tail_value and position + 1 == statements.len);
    }

    /// `name + offset`, without a zero offset (clippy's `identity_op`).
    fn plus(self: *Emitter, w: *Writer, base: []const u8, offset: ir.Number) Error!void {
        try w.writeAll(base);
        if (offset.variable != null or offset.first != 0) {
            try w.writeAll(" + ");
            try self.num(w, offset);
        }
    }

    fn cell(self: *Emitter, w: *Writer, at: ir.Address) Error!void {
        try self.plus(w, if (at.slot != null) "rt::base(k)" else "base", at.offset);
        if (at.index != null) try w.writeAll(" + i");
    }

    /// Starts a signal access: the index check, then the child's creation check (a store's only), in a
    /// scope of their own when either applies. Leaves the line of the access itself indented; returns its depth.
    fn open(self: *Emitter, w: *Writer, at: ir.Address, site: ir.Number, depth: u32, load: bool) Error!u32 {
        self.uses.s = true;
        if (at.slot == null) self.uses.base = true;
        try indent(w, depth);
        if (at.index == null and at.slot == null) return depth;
        try w.writeAll("{\n");
        if (at.index) |index| {
            try indent(w, depth + 1);
            try w.writeAll(if (self.formOf(index, false) == .canonical) "let i = rt::index_canonical(s, " else "let i = rt::index(s, ");
            try self.reg(w, index);
            try w.writeAll(", ");
            try self.num(w, at.extent);
            try self.tail(w, site);
            try w.writeAll(";\n");
        }
        if (at.slot) |slot| {
            self.uses.kids = true;
            try indent(w, depth + 1);
            if (load) {
                try w.writeAll("let k = rt::bound(");
                try self.plus(w, "kids", slot);
                try w.writeAll(");\n");
            } else {
                try w.writeAll("let k = rt::child(s, ");
                try self.plus(w, "kids", slot);
                try self.tail(w, site);
                try w.writeAll(";\n");
            }
        }
        try indent(w, depth + 1);
        return depth + 1;
    }

    fn close(w: *Writer, at: ir.Address, depth: u32) Writer.Error!void {
        if (at.index == null and at.slot == null) return;
        try indent(w, depth);
        try w.writeAll("}\n");
    }

    /// `rN = ` when the plan reads `rN` later, else nothing: the value is dropped.
    fn assign(self: *Emitter, w: *Writer, register: ir.Number) Error!void {
        if (!self.indexed and !self.reads[r(register)]) return;
        try self.reg(w, register);
        try w.writeAll(" = ");
    }

    /// `assign`, then `openValue` when the value is kept.
    fn assignValue(self: *Emitter, w: *Writer, register: ir.Number, natural: Form) Error!bool {
        if (!self.indexed and !self.reads[r(register)]) return false;
        try self.assign(w, register);
        return self.openValue(w, register, natural);
    }

    fn emitStatement(self: *Emitter, w: *Writer, statement: ir.Statement, depth: u32, tail_value: bool) Error!void {
        switch (statement) {
            .constant => |op| {
                if (!self.emits(statement)) return;
                try indent(w, depth);
                try self.assign(w, op.result);
                const canonical = self.formOf(op.result, false) == .canonical;
                if (op.constant.variable != null) {
                    if (canonical) self.uses_canonical_constants = true else self.uses_constants = true;
                    try w.writeAll(if (canonical) "CANONICAL[" else "CONSTS[");
                    try self.num(w, op.constant);
                    try w.writeAll(" as usize];\n");
                    return;
                }
                const value = self.program.constants[op.constant.first];
                try fe(w, self.program.prime, if (canonical) value else ir.montgomery(self.program.prime, value));
                try w.writeAll(";\n");
            },
            .load_local => |op| {
                if (!self.emits(statement)) return;
                try indent(w, depth);
                try self.assign(w, op.result);
                try self.loc(w, op.local);
                try w.writeAll(";\n");
            },
            .store_local => |op| {
                if (!self.emits(statement)) return;
                try indent(w, depth);
                try self.loc(w, op.local);
                try w.writeAll(" = ");
                try self.reg(w, op.value);
                try w.writeAll(";\n");
            },
            .load_signal => |op| {
                if (op.address.slot != null and op.address.index == null) {
                    self.uses.s = true;
                    self.uses.kids = true;
                    try indent(w, depth);
                    const converted = try self.assignValue(w, op.result, .mont);
                    try w.writeAll("rt::load_child(s, ");
                    try self.plus(w, "kids", op.address.slot.?);
                    try w.writeAll(", ");
                    try self.num(w, op.address.offset);
                    try self.tail(w, op.site);
                    try closeValue(w, converted);
                    try w.writeAll(";\n");
                    return;
                }
                _ = try self.open(w, op.address, op.site, depth, true);
                const converted = try self.assignValue(w, op.result, .mont);
                try w.writeAll("rt::load(s, ");
                try self.cell(w, op.address);
                try self.tail(w, op.site);
                try closeValue(w, converted);
                try w.writeAll(";\n");
                try close(w, op.address, depth);
            },
            .store_signal => |op| {
                const trigger = switch (op.trigger) {
                    .none, .unknown => "Unknown",
                    .last => "Last",
                    .not_last => "NotLast",
                };
                if (op.address.slot != null and op.address.index == null) {
                    self.uses.s = true;
                    self.uses.kids = true;
                    const slot = op.address.slot.?;
                    try indent(w, depth);
                    if (op.trigger != .not_last) try w.writeAll("if let Some(k) = ");
                    try w.writeAll("rt::store_child(s, ");
                    try self.plus(w, "kids", slot);
                    try w.writeAll(", ");
                    try self.num(w, op.address.offset);
                    try w.writeAll(", ");
                    try self.operand(w, op.value, .mont);
                    try w.print(", rt::Trigger::{s}", .{trigger});
                    try self.tail(w, op.site);
                    if (op.trigger == .not_last) try w.writeAll(";\n") else try w.print(" {{\n", .{});
                    if (op.trigger != .not_last) {
                        try indent(w, depth + 1);
                        try w.print("body_{d}(s, k)?;\n", .{self.slots[slot.first].body});
                        try indent(w, depth);
                        try w.writeAll("}\n");
                    }
                    return;
                }
                const inner = try self.open(w, op.address, op.site, depth, false);
                if (op.address.slot) |slot| {
                    if (op.trigger != .not_last) try w.writeAll("if ");
                    try w.writeAll("rt::store_input(s, k, ");
                    try self.cell(w, op.address);
                    try w.writeAll(", ");
                    try self.operand(w, op.value, .mont);
                    try w.print(", rt::Trigger::{s}", .{trigger});
                    try self.tail(w, op.site);
                    if (op.trigger == .not_last) {
                        try w.writeAll(";\n");
                    } else {
                        try w.writeAll(" {\n");
                        try indent(w, inner + 1);
                        try w.writeAll("rt::run(s, k");
                        try self.tail(w, op.site);
                        try w.writeAll(";\n");
                        try indent(w, inner + 1);
                        try w.print("body_{d}(s, k)?;\n", .{self.slots[slot.first].body});
                        try indent(w, inner);
                        try w.writeAll("}\n");
                    }
                } else {
                    try w.writeAll("rt::store(s, ");
                    try self.cell(w, op.address);
                    try w.writeAll(", ");
                    try self.operand(w, op.value, .mont);
                    try self.tail(w, op.site);
                    try w.writeAll(";\n");
                }
                try close(w, op.address, depth);
            },
            .unary => |op| {
                if (!self.emits(statement)) return;
                self.uses_field = true;
                try indent(w, depth);
                switch (op.opcode) {
                    .neg => {
                        try self.assign(w, op.result);
                        try w.writeAll("field::neg(");
                        try self.reg(w, op.operand);
                        try w.writeAll(")");
                    },
                    .complement => {
                        const converted = try self.assignValue(w, op.result, .canonical);
                        try w.writeAll("field::complement_canonical(");
                        try self.operand(w, op.operand, .canonical);
                        try w.writeAll(")");
                        try closeValue(w, converted);
                    },
                    .bool_not => {
                        try self.assign(w, op.result);
                        try w.writeAll(if (self.formOf(op.result, false) == .canonical) "field::flag(" else "field::boolean(");
                        try self.reg(w, op.operand);
                        try w.writeAll(" == field::ZERO)");
                    },
                    else => unreachable,
                }
                try w.writeAll(";\n");
            },
            .binary => |op| {
                // Field `/` by zero gives zero; `\` and `%` by zero fault.
                if (!self.emits(statement)) return;
                self.uses_field = true;
                try indent(w, depth);
                try self.binary(w, op);
                try w.writeAll(";\n");
            },
            .check_constraint => |op| {
                self.uses.s = true;
                try indent(w, depth);
                try w.writeAll("rt::constraint(s, ");
                try self.reg(w, op.left);
                try w.writeAll(", ");
                try self.reg(w, op.right);
                try self.tail(w, op.site);
                try w.writeAll(";\n");
            },
            .assert => |op| {
                self.uses.s = true;
                try indent(w, depth);
                try w.writeAll("rt::assert_true(s, ");
                try self.reg(w, op.condition);
                try self.tail(w, op.site);
                try w.writeAll(";\n");
            },
            .branch => |op| try self.branch(w, op.condition, op.then, op.otherwise, depth, tail_value),
            .loop => |op| {
                if (lower.blockTerminates(op.header)) {
                    // The header always returns, so the loop never repeats.
                    try self.emitBlock(w, op.header, depth, tail_value);
                } else if (lower.blockTerminates(op.body)) {
                    // Neither does a loop whose body always returns (clippy's `never_loop`).
                    try self.emitBlock(w, op.header, depth, false);
                    try self.branch(w, op.condition, op.body, &.{}, depth, false);
                } else {
                    try indent(w, depth);
                    try w.writeAll("loop {\n");
                    try self.emitBlock(w, op.header, depth + 1, false);
                    self.uses_field = true;
                    try indent(w, depth + 1);
                    try w.writeAll("if ");
                    try self.reg(w, op.condition);
                    try w.writeAll(" == field::ZERO {\n");
                    try indent(w, depth + 2);
                    try w.writeAll("break;\n");
                    try indent(w, depth + 1);
                    try w.writeAll("}\n");
                    try self.emitBlock(w, op.body, depth + 1, false);
                    try indent(w, depth);
                    try w.writeAll("}\n");
                }
            },
            .create_component => |op| {
                self.uses.s = true;
                self.uses.kids = true;
                const slot = self.slots[op.slot.first];
                try indent(w, depth);
                if (slot.inputs == 0) try w.writeAll("if let Some(k) = ");
                try w.writeAll("rt::create_child(s, ");
                try self.plus(w, "kids", op.slot);
                try w.print(", {d}", .{slot.inputs});
                try self.tail(w, op.site);
                if (slot.inputs > 0) {
                    try w.writeAll(";\n");
                } else {
                    try w.print(" {{\n", .{});
                    try indent(w, depth + 1);
                    try w.print("body_{d}(s, k)?;\n", .{slot.body});
                    try indent(w, depth);
                    try w.writeAll("}\n");
                }
            },
            .log => |op| {
                self.uses.s = true;
                try indent(w, depth);
                try w.writeAll("rt::log(s, &[");
                for (op.arguments, 0..) |argument, position| {
                    if (position > 0) try w.writeAll(", ");
                    switch (argument) {
                        .value => |register| {
                            try w.writeAll("rt::LogArgument::Value(");
                            try self.operand(w, register, .mont);
                            try w.writeAll(")");
                        },
                        .text => |text| {
                            try w.writeAll("rt::LogArgument::Text(");
                            try bytes(w, text);
                            try w.writeAll(")");
                        },
                    }
                }
                try w.writeAll("]");
                try self.tail(w, op.site);
                try w.writeAll(";\n");
            },
            .call => |op| {
                self.uses.s = true;
                var kept = self.indexed and op.results.len > 0;
                for (op.results) |result| kept = kept or (!self.indexed and self.reads[r(result)]);
                try indent(w, depth);
                try w.writeAll("rt::enter(s");
                try self.tail(w, op.site);
                try w.writeAll(";\n");
                try indent(w, depth);
                if (kept) {
                    try w.print("{{\n", .{});
                    try indent(w, depth + 1);
                    try w.writeAll("let out_ = ");
                }
                const abi = self.abis[self.classes.rep[op.function]];
                try w.print("func_{d}(s, ", .{self.classes.rep[op.function]});
                try self.callee(w, op);
                try w.writeAll(", ");
                if (self.indexed and consecutive(op.arguments) != null and allMont(abi.parameters)) {
                    self.uses.f = true;
                    const first = consecutive(op.arguments).?;
                    try w.print("f[{d}..{d}].try_into().unwrap()", .{ first, first + op.arguments.len });
                } else {
                    try w.writeAll("&[");
                    for (op.arguments, abi.parameters, 0..) |argument, form, position| {
                        if (position > 0) try w.writeAll(", ");
                        try self.operand(w, argument, form);
                    }
                    try w.writeAll("]");
                }
                try w.writeAll(")?;\n");
                try indent(w, depth + @intFromBool(kept));
                try w.writeAll("s.depth -= 1;\n");
                if (kept) {
                    if (self.indexed and consecutive(op.results) != null and allMont(abi.results)) {
                        const first = consecutive(op.results).?;
                        try indent(w, depth + 1);
                        try w.print("f[{d}..{d}].copy_from_slice(&out_);\n", .{ first, first + op.results.len });
                    } else for (op.results, 0..) |result, position| {
                        if (!self.indexed and !self.reads[r(result)]) continue;
                        try indent(w, depth + 1);
                        try self.reg(w, result);
                        const form = self.formOf(result, false);
                        if (form != abi.results[position]) {
                            self.uses_field = true;
                            try w.print(" = field::{s}(out_[{d}]);\n", .{ convert(form), position });
                        } else try w.print(" = out_[{d}];\n", .{position});
                    }
                    try indent(w, depth);
                    try w.writeAll("}\n");
                }
            },
            .@"return" => |op| {
                // Function code returns its values; a chunk of a long function writes them to `out`.
                var values: Writer.Allocating = .init(self.arena);
                if (self.in_function) {
                    const v = &values.writer;
                    if (self.indexed and consecutive(op.values) != null) {
                        const first = consecutive(op.values).?;
                        try v.print("f[{d}..{d}]", .{ first, first + op.values.len });
                    } else {
                        try v.writeAll("[");
                        for (op.values, self.own.results, 0..) |value, form, position| {
                            if (position > 0) try v.writeAll(", ");
                            try self.operand(v, value, form);
                        }
                        try v.writeAll("]");
                    }
                }
                const consecutive_values = self.in_function and self.indexed and consecutive(op.values) != null;
                try indent(w, depth);
                if (self.chunk_return) {
                    if (op.values.len > 0) {
                        self.uses.out = true;
                        if (consecutive_values) {
                            try w.print("out.copy_from_slice(&{s});\n", .{values.written()});
                        } else try w.print("*out = {s};\n", .{values.written()});
                        try indent(w, depth);
                    }
                    try w.writeAll(if (tail_value) "Ok(true)\n" else "return Ok(true);\n");
                } else if (self.in_function) {
                    try w.writeAll(if (tail_value) "Ok(" else "return Ok(");
                    try w.writeAll(values.written());
                    if (consecutive_values) try w.writeAll(".try_into().unwrap()");
                    try w.writeAll(if (tail_value) ")\n" else ");\n");
                } else try w.writeAll(if (tail_value) "Ok(())\n" else "return Ok(());\n");
            },
            .repeat => |op| {
                if (!self.emits(statement)) return;
                var inner: Writer.Allocating = .init(self.arena);
                try self.emitBlock(&inner.writer, op.body, depth + 1, false);
                var head: Writer.Allocating = .init(self.arena);
                const h = &head.writer;
                var counter = false;
                // A variable's base is fixed or a variable of an enclosing repeat, declared outside
                // this one.
                for (op.variables) |variable| {
                    if (!self.used.contains(variable.id)) continue;
                    counter = true;
                    try indent(h, depth + 1);
                    try h.print("let v{d} = ", .{variable.id});
                    if (variable.table) |values| {
                        try h.print("TBL_{d}[", .{try self.table(values)});
                        const simple = variable.base.variable == null and variable.base.first == 0 and variable.stride == 1;
                        if (!simple) try h.writeAll("(");
                        try self.affine(h, variable, op.id);
                        if (!simple) try h.writeAll(")");
                        try h.writeAll(" as usize];\n");
                    } else {
                        try self.affine(h, variable, op.id);
                        try h.writeAll(";\n");
                    }
                }
                try indent(w, depth);
                if (counter) try w.print("for c{d} in 0..{d}u32 {{\n", .{ op.id, op.count }) else try w.print("for _ in 0..{d} {{\n", .{op.count});
                try w.writeAll(head.written());
                try w.writeAll(inner.written());
                try indent(w, depth);
                try w.writeAll("}\n");
            },
        }
    }

    /// The assignment of a binary operation, without its `;`, in the forms its operands and result
    /// are held in.
    fn binary(self: *Emitter, w: *Writer, op: @FieldType(ir.Statement, "binary")) Error!void {
        const left = self.formOf(op.left, false);
        const right = self.formOf(op.right, false);
        const result = self.formOf(op.result, false);
        switch (op.opcode) {
            .add, .sub => {
                // Joined: the operands and the result share a form.
                try self.assign(w, op.result);
                try w.print("field::{s}(", .{if (op.opcode == .add) "add" else "sub"});
                try self.reg(w, op.left);
                try w.writeAll(", ");
                try self.reg(w, op.right);
                try w.writeAll(")");
            },
            .mul => {
                // A Montgomery product with one canonical factor is canonical.
                const natural: Form = if (left == right and left == .canonical) result else if (left == right) .mont else .canonical;
                const converted = try self.assignValue(w, op.result, natural);
                try w.writeAll(if (left == .canonical and right == .canonical) (if (result == .canonical) "field::mul_canonical(" else "field::mul_to_mont(") else "field::mul(");
                try self.reg(w, op.left);
                try w.writeAll(", ");
                try self.reg(w, op.right);
                try w.writeAll(")");
                try closeValue(w, converted);
            },
            .div => try self.call2(w, op, "field::div(", .mont, .mont, false),
            .pow => {
                const converted = try self.assignValue(w, op.result, .mont);
                try w.writeAll(if (right == .canonical) "field::pow(" else "field::power(");
                try self.operand(w, op.left, .mont);
                try w.writeAll(", ");
                try self.reg(w, op.right);
                try w.writeAll(")");
                try closeValue(w, converted);
            },
            .int_div => try self.call2(w, op, "field::int_div_canonical(", .canonical, .canonical, true),
            .mod => try self.call2(w, op, "field::modulo_canonical(", .canonical, .canonical, true),
            .shl => try self.call2(w, op, "field::shl_canonical(", .canonical, .canonical, false),
            .shr => try self.call2(w, op, "field::shr_canonical(", .canonical, .canonical, false),
            .bit_and => try self.call2(w, op, "field::bit_and_canonical(", .canonical, .canonical, false),
            .bit_or => try self.call2(w, op, "field::bit_or_canonical(", .canonical, .canonical, false),
            .bit_xor => try self.call2(w, op, "field::bit_xor_canonical(", .canonical, .canonical, false),
            .eq, .ne, .bool_and, .bool_or, .lt, .le, .gt, .ge => {
                try self.assign(w, op.result);
                try w.writeAll(if (result == .canonical) "field::flag(" else "field::boolean(");
                switch (op.opcode) {
                    .eq, .ne => {
                        // Joined: both operands share a form.
                        try self.reg(w, op.left);
                        try w.writeAll(if (op.opcode == .eq) " == " else " != ");
                        try self.reg(w, op.right);
                    },
                    .bool_and, .bool_or => {
                        try self.reg(w, op.left);
                        try w.writeAll(if (op.opcode == .bool_and) " != field::ZERO && " else " != field::ZERO || ");
                        try self.reg(w, op.right);
                        try w.writeAll(" != field::ZERO");
                    },
                    else => {
                        try w.print("field::{s}_canonical(", .{@tagName(op.opcode)});
                        try self.operand(w, op.left, .canonical);
                        try w.writeAll(", ");
                        try self.operand(w, op.right, .canonical);
                        try w.writeAll(")");
                    },
                }
                try w.writeAll(")");
            },
            .neg, .complement, .bool_not => unreachable,
        }
    }

    /// `result = open(operands)`, the operands converted to `want_left` and `want_right` and the
    /// result produced in `want_left`'s form; `checked` operations fault through `rt::arith`.
    fn call2(self: *Emitter, w: *Writer, op: @FieldType(ir.Statement, "binary"), open_text: []const u8, want_left: Form, want_right: Form, is_checked: bool) Error!void {
        const converted = try self.assignValue(w, op.result, want_left);
        if (is_checked) {
            self.uses.s = true;
            try w.writeAll("rt::arith(s, ");
        }
        try w.writeAll(open_text);
        try self.operand(w, op.left, want_left);
        try w.writeAll(", ");
        try self.operand(w, op.right, want_right);
        try w.writeAll(")");
        if (is_checked) try self.tail(w, op.site);
        try closeValue(w, converted);
    }

    /// `base + stride * counter`, as a u32 expression without identity operations.
    fn affine(self: *Emitter, w: *Writer, variable: ir.Variable, counter: u32) Error!void {
        const magnitude = @abs(variable.stride);
        const zero = variable.base.variable == null and variable.base.first == 0;
        if (!zero) {
            try self.num(w, variable.base);
            try w.writeAll(if (variable.stride < 0) " - " else " + ");
        }
        try w.print("c{d}", .{counter});
        if (magnitude != 1) try w.print(" * {d}", .{magnitude});
    }

    fn table(self: *Emitter, values: []const u32) error{OutOfMemory}!u32 {
        const entry = try self.tables.getOrPut(self.arena, std.mem.sliceAsBytes(values));
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.table_list.items.len);
            try self.table_list.append(self.arena, values);
        }
        return entry.value_ptr.*;
    }

    /// The truth of `register` when `known` decides it.
    fn decided(known: []const Condition, register: ir.Number) ?bool {
        for (known) |condition| {
            if (condition.register.first == register.first and condition.register.variable == register.variable) return condition.positive;
        }
        return null;
    }

    /// Emits a branch as an `if` chain: an empty arm is negated away, a sole nested `if` without `else`
    /// joins its parent's condition (clippy's `collapsible_if`), a sole `if` in an `else` becomes
    /// `else if` (`collapsible_else_if`), and a register already tested along the chain is decided
    /// (`ifs_same_cond`). Arms equal to the `else` collapse to the one block (`if_same_then_else`).
    fn branch(self: *Emitter, w: *Writer, condition: ir.Number, then: ir.Block, otherwise: ir.Block, depth: u32, tail_value: bool) Error!void {
        const Arm = struct { conditions: []const Condition, text: []const u8 };
        var arms: std.ArrayList(Arm) = .empty;
        var final: ?[]const u8 = null;
        // Conditions known false in the `else` of the arms so far, as the truth they imply.
        var known_false: std.ArrayList(Condition) = .empty;
        var current: struct { condition: ir.Number, then: ir.Block, otherwise: ir.Block } = .{ .condition = condition, .then = then, .otherwise = otherwise };
        while (true) {
            if (decided(known_false.items, current.condition)) |truth| {
                const block = if (truth) current.then else current.otherwise;
                if (self.sole(block)) |inner| {
                    current = .{ .condition = inner.condition, .then = inner.then, .otherwise = inner.otherwise };
                    continue;
                }
                if (self.effective(block)) final = try self.blockText(block, depth + 1, tail_value);
                break;
            }
            var first: Condition = .{ .register = current.condition, .positive = true };
            var arm_then = current.then;
            var arm_otherwise = current.otherwise;
            if (!self.effective(arm_then)) {
                if (!self.effective(arm_otherwise)) break;
                arm_then = arm_otherwise;
                arm_otherwise = &.{};
                first.positive = false;
            } else if (!self.effective(arm_otherwise)) arm_otherwise = &.{};
            var conditions: std.ArrayList(Condition) = .empty;
            try conditions.append(self.arena, first);
            if (arm_otherwise.len == 0 and !tail_value) {
                while (self.sole(arm_then)) |inner| {
                    if (decided(conditions.items, inner.condition)) |truth| {
                        arm_then = if (truth) inner.then else inner.otherwise;
                        continue;
                    }
                    const then_emits = self.effective(inner.then);
                    const otherwise_emits = self.effective(inner.otherwise);
                    if (then_emits and otherwise_emits) break;
                    try conditions.append(self.arena, .{ .register = inner.condition, .positive = then_emits });
                    arm_then = if (then_emits) inner.then else inner.otherwise;
                }
                if (!self.effective(arm_then)) break;
            }
            try arms.append(self.arena, .{ .conditions = conditions.items, .text = try self.blockText(arm_then, depth + 1, tail_value) });
            if (arm_otherwise.len == 0) break;
            if (self.sole(arm_otherwise)) |inner| {
                if (conditions.items.len == 1) try known_false.append(self.arena, .{ .register = first.register, .positive = !first.positive });
                current = .{ .condition = inner.condition, .then = inner.then, .otherwise = inner.otherwise };
                continue;
            }
            final = try self.blockText(arm_otherwise, depth + 1, tail_value);
            break;
        }
        if (arms.items.len == 0) {
            if (final) |block| {
                try indent(w, depth);
                try w.writeAll("{\n");
                try w.writeAll(block);
                try indent(w, depth);
                try w.writeAll("}\n");
            }
            return;
        }
        if (final) |block| {
            if (std.mem.eql(u8, arms.items[arms.items.len - 1].text, block)) {
                arms.items.len -= 1;
                if (arms.items.len == 0) {
                    try indent(w, depth);
                    try w.writeAll("{\n");
                    try w.writeAll(block);
                    try indent(w, depth);
                    try w.writeAll("}\n");
                    return;
                }
            }
        }
        self.uses_field = true;
        try indent(w, depth);
        for (arms.items, 0..) |arm, position| {
            try w.writeAll(if (position == 0) "if " else " else if ");
            for (arm.conditions, 0..) |test_condition, at| {
                if (at > 0) try w.writeAll(" && ");
                try self.reg(w, test_condition.register);
                try w.writeAll(if (test_condition.positive) " != field::ZERO" else " == field::ZERO");
            }
            try w.writeAll(" {\n");
            try w.writeAll(arm.text);
            try indent(w, depth);
            try w.writeAll("}");
        }
        if (final) |block| {
            try w.writeAll(" else {\n");
            try w.writeAll(block);
            try indent(w, depth);
            try w.writeAll("}");
        }
        try w.writeAll("\n");
    }

    fn blockText(self: *Emitter, block: ir.Block, depth: u32, tail_value: bool) Error![]const u8 {
        var out: Writer.Allocating = .init(self.arena);
        try self.emitBlock(&out.writer, block, depth, tail_value);
        return out.written();
    }
};
