//! B14: the vertical pipeline (source, parse, semantic, elaborate, O1, numbering, output) and the `okcircom`
//! command that publishes its artifacts. B15: explicit dispatch into the registered feature lanes. B27: `--wtns`
//! runs the witness on the same compilation and publishes `.wtns` with the artifacts.
const std = @import("std");
pub const api = @import("api");
pub const driver = @import("driver");
pub const lanes = @import("api/lanes.zig");
const source = @import("source");
const lexer = @import("lexer");
const semantic = @import("semantic");
const elaborate = @import("elaborate");
const o1 = @import("o1");
const numbering = @import("numbering");
const output = @import("output");
const functions = @import("functions");
const arrays = @import("arrays");
const sugar = @import("sugar");
const tags = @import("tags");
const buses = @import("buses");
const witness_codegen = @import("witness_codegen");
const witness_runtime = @import("witness_runtime");
const witness_io = @import("witness_io");
const wasm = @import("wasm");
const cpp = @import("cpp/root.zig");

const Lane = api.features.Lane;

/// Feature handlers the pipeline dispatches to, by lane (docs/contracts/features-v1.md).
pub const Features = struct {
    lowering: std.EnumArray(Lane, api.features.Lowering) = .initFill(.{}),
    semantic: semantic.Extensions = semantic.no_extensions,
    elaboration: elaborate.Extensions = elaborate.no_extensions,
};

/// The handlers every feature lane exports; `compile`, `compileSources`, `compileFiles` and `okcircom` use them.
pub const registered_features: Features = .{
    .lowering = .init(.{ .functions = functions.lowering, .arrays = arrays.lowering, .sugar = sugar.lowering, .tags = tags.lowering, .buses = buses.lowering }),
    .semantic = .init(.{ .functions = functions.analysis, .arrays = arrays.analysis, .sugar = sugar.analysis, .tags = tags.analysis, .buses = buses.analysis }),
    .elaboration = .init(.{ .functions = functions.elaboration, .arrays = arrays.elaboration, .sugar = sugar.elaboration, .tags = tags.elaboration, .buses = buses.elaboration }),
};

const cli = driver.cli;
const console = driver.console;

/// Source resolution limits for `compileFiles`.
pub const default_max_bytes: u64 = 1 << 30;
pub const default_max_files: u32 = 1 << 16;

pub const Request = struct {
    entry: []const u8,
    include_dirs: []const []const u8 = &.{},
    options: api.CompileOptions = .{},
    max_bytes: u64 = default_max_bytes,
    max_files: u32 = default_max_files,
    /// Required when `options.observer` is set.
    clock: ?driver.Clock = null,
    /// Keep the O1 substitution log in `Compiled.substitutions`, for `--simplification_substitution`.
    substitution_log: bool = false,
    /// A generator that observes the compilation's elaboration, for `wasmFiles` and `cppFiles`.
    observed: ?*Observed = null,
    /// Lay out `.r1cs` and `.sym` in `Compiled.streamed` instead of encoding them, for the CLI to write in pieces.
    stream_outputs: bool = false,
    /// Takes the O2 substitution log's batches while O2 runs, with `substitution_log`.
    log_stream: ?LogStream = null,
};

/// `o1.full.Options.prefix` for a compilation; `stop` is called before a failed compilation frees the log.
pub const LogStream = struct { prefix: o1.full.Options.Prefix, stop: *const fn (*anyopaque) void };

/// The wasm and C producers' generator; with `parallel` it also takes the program's `parallel` marks, which
/// only the C producer reads. A successful compilation leaves it the sources and the parsed program, alive
/// until `deinit` as they are while `wasmFiles` and `cppFiles` produce.
pub const Observed = struct {
    generator: *wasm.Generator,
    parallel: bool = false,
    sources: ?api.Owned([]const api.Source) = null,
    program: ?api.Owned(api.Program) = null,

    pub fn deinit(self: *Observed) void {
        if (self.program) |*owner| owner.deinit();
        if (self.sources) |*owner| owner.deinit();
        self.program = null;
        self.sources = null;
    }
};

/// The first failure: its stage, the lane's error code name and static message, and its location rendered
/// as `path:line:column` while the sources were still alive (empty when unknown).
pub const Report = struct {
    stage: api.Stage = .source,
    code: []const u8 = "",
    message: []const u8 = "",
    location_buffer: [512]u8 = undefined,
    location_len: usize = 0,
    /// Where `console` and the stages' reproductions of circom's reports are allocated (B41); null keeps only
    /// okcircom's own diagnostic.
    arena: ?std.mem.Allocator = null,
    /// Circom's stderr for the failure, before `previous errors were found`: its warnings and error reports as
    /// `codespan` renders them, in order. Empty when the failing stage does not reproduce circom's report.
    console: []const u8 = "",
    /// `--verbose`, set by the caller: constraint generation prints each `log` it runs (B41).
    verbose: bool = false,
    /// `--inspect`, set by the caller: constraint generation adds circom's T3002, CA01 and CA02 warnings.
    inspect: bool = false,
    /// The `log` lines constraint generation printed before the failure, under `verbose`.
    stdout: []const u8 = "",

    pub fn location(self: *const Report) []const u8 {
        return self.location_buffer[0..self.location_len];
    }
};

pub const Compiled = struct {
    /// Without symbols after an O1 or O2 compilation that did not keep its elaboration, unless `streamed`: `sym` holds them.
    circuit: api.ArtifactCircuit,
    /// Final-wire witness extraction map: entry `w` is the original signal whose value is wire `w`.
    wire_signals: []const api.SignalId,
    /// Empty when `streamed`.
    r1cs: []const u8,
    sym: []const u8,
    /// Under `Request.stream_outputs`: how `.r1cs` and `.sym` are written from `circuit`.
    streamed: ?Streamed = null,
    /// Template specializations elaborated (the reference's DAG nodes), as its `template instances` line.
    template_instances: usize = 0,
    /// Paths of the sources without `pragma circom`, in load order: the reference warns P1004 for each.
    unversioned: []const []const u8 = &.{},
    /// Circom's stderr for the compilation (B41): P1004 and the constraint generation warnings, rendered.
    console: []const u8 = "",
    /// Under `Report.verbose`, the `log` lines constraint generation printed, before `template instances`.
    stdout: []const u8 = "",
    /// The program has a `log` statement, which the reference prints at compile time under `--verbose`.
    logs: bool = false,
    /// The O1 substitution log over original signal IDs, when `Request.substitution_log` asked for it
    /// (empty at O0, where the reference writes an empty log); under `Request.log_stream`, the entries after the batches.
    substitutions: []const api.Substitution = &.{},
};

/// `.r1cs` and `.sym` checked and laid out, not written.
pub const Streamed = struct {
    r1cs: output.R1csLayout,
    sym: output.SymbolsLayout,
    /// Where `.sym` takes its symbols' names from, when they carry none.
    names: ?output.SymbolNames,
    /// The elaboration `names` borrow, handed over by an O1 or O2 compilation that did not keep it; whoever writes
    /// `.sym` frees it.
    elaborated: ?api.Owned(api.Elaborated) = null,
    /// The terms of an O1 or O2 circuit's rows, handed over as `elaborated` is; whoever writes `.r1cs` frees them
    /// once nothing else reads them.
    terms: ?std.heap.ArenaAllocator = null,
};

const Tracker = struct {
    observer: ?api.Observer,
    clock: ?driver.Clock,
    report: ?*Report,
    sources: []const api.Source = &.{},
    /// Reports circom prints before a later stage's failure: the P1004 warnings of the parsed sources.
    prelude: []const api.Reference = &.{},
    /// `CompileOptions.no_init`, for the parser.
    no_init: bool = false,
    /// `CompileOptions.optimization`, which names the simplification stage on the progress display.
    optimization: @FieldType(api.CompileOptions, "optimization") = .O1,

    fn init(options: api.CompileOptions, clock: ?driver.Clock, report: ?*Report) api.Failure!Tracker {
        if (options.observer != null and clock == null) return error.InvalidCircuit;
        return .{ .observer = options.observer, .clock = clock, .report = report, .no_init = options.no_init, .optimization = options.optimization };
    }

    fn begin(self: *const Tracker, stage: api.Stage) void {
        if (self.observer != null) driver.observe(self.observer, self.clock.?, stage, .begin);
        api.progress.begin(switch (stage) {
            .source => "read sources",
            .parse => "parse",
            .semantic => "check",
            .elaborate => "constraint generation",
            .o1 => if (self.optimization == .O2) "simplification O2" else "simplification O1",
            .numbering => "numbering",
            .output => "lay out r1cs and sym",
            .witness => "generate project",
        }, 0);
    }

    fn end(self: *const Tracker, stage: api.Stage) void {
        if (self.observer != null) driver.observe(self.observer, self.clock.?, stage, .end);
        api.progress.finish();
    }

    /// Records `err` at `stage` with the lane's code and diagnostic, if it reported one, and returns it.
    fn fail(self: *const Tracker, stage: api.Stage, err: api.Failure, code: []const u8, diagnostic: ?api.Diagnostic) api.Failure {
        return self.failAfter(stage, err, code, diagnostic, &.{});
    }

    /// `fail` after the stage reported `warnings`, which circom prints before its error.
    fn failAfter(self: *const Tracker, stage: api.Stage, err: api.Failure, code: []const u8, diagnostic: ?api.Diagnostic, warnings: []const api.Reference) api.Failure {
        if (self.observer != null) driver.observe(self.observer, self.clock.?, stage, .failed);
        api.progress.finish();
        const out = self.report orelse return err;
        out.* = .{ .stage = stage, .code = if (code.len > 0) code else @errorName(err), .message = if (diagnostic) |d| d.message else "", .arena = out.arena, .verbose = out.verbose, .inspect = out.inspect, .stdout = out.stdout };
        if (out.arena) |arena| if (diagnostic) |found| if (found.reference) |reference| {
            out.console = renderReports(arena, self.sources, &.{ self.prelude, warnings, &.{reference}, found.following }) catch "";
        };
        const span = (diagnostic orelse return err).span orelse return err;
        out.location_len = locate(&out.location_buffer, self.sources, span).len;
        return err;
    }
};

/// `reports` rendered as circom's `Report::print_reports` prints them, naming each source by its path's `{:?}`.
fn renderReports(arena: std.mem.Allocator, sources: []const api.Source, reports: []const []const api.Reference) error{ OutOfMemory, WriteFailed }![]const u8 {
    const files = try arena.alloc(driver.report.File, sources.len);
    for (files, sources) |*file, src| file.* = .{ .name = try driver.report.quoted(arena, src.path), .source = src.bytes };
    var text: std.Io.Writer.Allocating = .init(arena);
    for (reports) |group| for (group) |reference| try driver.report.write(arena, &text.writer, files, reference);
    return text.written();
}

/// The P1004 warning `produce_version_warning_report` gives a source without `pragma circom`.
fn versionWarning(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!api.Reference {
    const name = try driver.report.quoted(arena, path);
    const notes = try arena.alloc([]const u8, 1);
    notes[0] = try std.fmt.allocPrint(arena, "At the beginning of file {s}, you should add the directive \"pragma circom <Version>\", to indicate which compiler version you are using.", .{name});
    return .{ .severity = .warning, .code = "P1004", .message = try std.fmt.allocPrint(arena, "File {s} does not include pragma version. Assuming pragma version 2.2.3", .{name}), .notes = notes };
}

/// `span` as `path:line:column` in `buffer`; empty when it lies outside `sources` or does not fit.
fn locate(buffer: []u8, sources: []const api.Source, span: api.Span) []const u8 {
    if (span.source.index() >= sources.len) return "";
    const src = sources[span.source.index()];
    if (span.start > src.bytes.len) return "";
    const before = src.bytes[0..span.start];
    const line = std.mem.count(u8, before, "\n") + 1;
    const column = span.start - (if (std.mem.lastIndexOfScalar(u8, before, '\n')) |at| at + 1 else 0) + 1;
    return std.fmt.bufPrint(buffer, "{s}:{d}:{d}", .{ src.path, line, column }) catch "";
}

/// Resolves and compiles the entry once as `compileWitnessFiles` does, then generates the Zig witness
/// generator project for its witness plan, named after the entry's file stem. Nothing is written. A plan
/// the generator cannot represent fails with `InvalidCircuit` at stage `witness`, `rejection` set.
pub fn generateZig(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report, rejection: ?*witness_codegen.Rejection) api.Failure!api.Owned(witness_codegen.Project) {
    return generateWitness(allocator, io, request, report, rejection, .zig);
}

/// `generateZig` for the cargo witness generator project (B34).
pub fn generateRust(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report, rejection: ?*witness_codegen.Rejection) api.Failure!api.Owned(witness_codegen.Project) {
    return generateWitness(allocator, io, request, report, rejection, .rust);
}

const Backend = enum { zig, rust };

fn generateWitness(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report, rejection: ?*witness_codegen.Rejection, backend: Backend) api.Failure!api.Owned(witness_codegen.Project) {
    var planned = request;
    planned.substitution_log = false;
    planned.observed = null;
    planned.stream_outputs = false;
    planned.log_stream = null;
    var built = try compileWitnessFiles(allocator, io, planned, report);
    defer built.deinit();
    return generateProject(allocator, request.options, request.clock, report, built, std.fs.path.stem(request.entry), backend, rejection);
}

/// The `backend` witness generator project for `built`'s witness plan, named after `stem`, as stage `witness`.
fn generateProject(allocator: std.mem.Allocator, options: api.CompileOptions, clock: ?driver.Clock, report: ?*Report, built: Witnessed, stem: []const u8, backend: Backend, rejection: ?*witness_codegen.Rejection) api.Failure!api.Owned(witness_codegen.Project) {
    var tracker: Tracker = try .init(options, clock, report);
    tracker.sources = built.sources.value;
    tracker.begin(.witness);
    var failed: witness_codegen.Rejection = .{ .reason = .invalid_plan };
    const generate_request: witness_codegen.Request = .{
        .plan = built.elaborated.value.witness,
        .signals = built.elaborated.value.circuit.signals,
        .wire_signals = built.compiled.value.wire_signals,
    };
    const project = switch (backend) {
        .zig => witness_codegen.generateZig(allocator, generate_request, stem, &failed),
        .rust => witness_codegen.generateRust(allocator, generate_request, stem, &failed),
    } catch |err| {
        if (rejection) |out| out.* = failed;
        return tracker.fail(.witness, err, if (err == error.InvalidCircuit) @tagName(failed.reason) else "", .{ .kind = .invalid_source, .span = null, .message = switch (backend) {
            .zig => "cannot generate the Zig witness generator",
            .rust => "cannot generate the Rust witness generator",
        } });
    };
    tracker.end(.witness);
    return project;
}

/// Compiles a parsed program into the numbered artifact circuit. Instrumentation needs `compileSources` or
/// `compileFiles`, which take a clock; an observer here is rejected.
pub fn compile(allocator: std.mem.Allocator, program: api.Program, options: api.CompileOptions) api.Failure!api.Owned(api.ArtifactCircuit) {
    if (api.prime != options.field) api.prime = options.field;
    api.threads = options.threads;
    var owned = try api.Owned(api.ArtifactCircuit).init(allocator);
    errdefer owned.deinit();
    const tracker: Tracker = try .init(options, null, null);
    owned.value = try lower(owned.arena.allocator(), allocator, &tracker, program, options, &registered_features);
    return owned;
}

/// Resolves the entry and its includes from the filesystem, then runs `compileSources`.
pub fn compileFiles(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report) api.Failure!api.Owned(Compiled) {
    var sources = try resolveSources(allocator, io, request, report);
    errdefer sources.deinit();
    const compiled = try compileKeeping(allocator, sources.value, request.options, request.clock, report, &registered_features, null, request.substitution_log, request.observed, request.stream_outputs, request.log_stream);
    if (request.observed) |o| o.sources = sources else sources.deinit();
    return compiled;
}

/// A compilation that keeps what running its witness needs: the sources (for fault locations) and the
/// elaborated circuit with its witness plan, its raw rows freed and, at O1 and O2, only its main inputs in the
/// signal table, alongside the artifacts.
pub const Witnessed = struct {
    sources: api.Owned([]const api.Source),
    compiled: api.Owned(Compiled),
    elaborated: api.Owned(api.Elaborated),

    pub fn deinit(self: *Witnessed) void {
        self.elaborated.deinit();
        self.compiled.deinit();
        self.sources.deinit();
    }
};

/// `compileFiles` that keeps the sources and the elaboration, elaborating once; the artifacts are the same.
pub fn compileWitnessFiles(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report) api.Failure!Witnessed {
    var sources = try resolveSources(allocator, io, request, report);
    errdefer sources.deinit();
    var elaborated: api.Owned(api.Elaborated) = undefined;
    const compiled = try compileKeeping(allocator, sources.value, request.options, request.clock, report, &registered_features, &elaborated, request.substitution_log, request.observed, request.stream_outputs, request.log_stream);
    return .{ .sources = sources, .compiled = compiled, .elaborated = elaborated };
}

fn resolveSources(allocator: std.mem.Allocator, io: std.Io, request: Request, report: ?*Report) api.Failure!api.Owned([]const api.Source) {
    const tracker: Tracker = try .init(request.options, request.clock, report);
    tracker.begin(.source);
    var missing: ?source.Missing = if (report) |out| if (out.arena) |arena| .{ .arena = arena } else null else null;
    const source_start = api.phases.begin();
    const sources = source.resolveNaming(allocator, io, .{
        .entry = request.entry,
        .include_dirs = request.include_dirs,
        .max_bytes = request.max_bytes,
        .max_files = request.max_files,
    }, if (missing) |*out| out else null) catch |err| {
        // B41c: circom parses each file before it looks for the next, so a parse error in one comes first, and
        // so does a pragma version error in a file it finished; the file whose include is missing stops first.
        if (missing) |found| {
            var scratch_state = std.heap.ArenaAllocator.init(allocator);
            defer scratch_state.deinit();
            const tokens = try scratch_state.allocator().alloc([]const api.Token, found.loaded.len);
            const versioned = found.loaded.len - @intFromBool(err == error.InvalidSource and found.loaded.len > 0);
            if (try firstFileFailure(allocator, found.arena, scratch_state.allocator(), found.loaded, tokens, versioned)) |rejection| {
                var parsed = tracker;
                parsed.sources = found.loaded;
                return parsed.fail(.parse, rejection.err, parseCode(rejection.err), rejection.diagnostic);
            }
        }
        var diagnostic: api.Diagnostic = .{ .kind = .io, .span = null, .message = switch (err) {
            error.InvalidSource => "included file not found",
            error.Io => "cannot read the input file",
            error.CapacityExceeded => "source limits exceeded",
            else => "",
        } };
        // `find_file`'s FileOs report per path tried, and `produce_report_with_message(IncludeNotFound, name)`.
        if (missing) |found| if (err == error.Io and found.unreadable.len > 0) {
            const reports = try found.arena.alloc(api.Reference, found.unreadable.len);
            for (reports, found.unreadable) |*slot, path| slot.* = .{ .code = "P1006", .message = try std.fmt.allocPrint(found.arena, "Could not open file {s}", .{try driver.report.quoted(found.arena, path)}) };
            diagnostic.reference = reports[reports.len - 1];
            return tracker.failAfter(.source, err, "", diagnostic, reports[0 .. reports.len - 1]);
        };
        if (missing) |found| if (err == error.InvalidSource) {
            const notes = try found.arena.alloc([]const u8, 1);
            notes[0] = "Consider using compilation option -l to indicate include paths";
            diagnostic.reference = .{ .code = "P1014", .message = try std.fmt.allocPrint(found.arena, " The file {s} to be included has not been found", .{found.name}), .notes = notes };
        };
        return tracker.fail(.source, err, "", diagnostic);
    };
    api.phases.end("source", source_start);
    tracker.end(.source);
    return sources;
}

/// Lexes, parses, checks, elaborates, simplifies (under `--O1`), numbers and serializes `sources`, whose IDs
/// index the slice and whose first entry is the main file. Fails before producing any bytes on any error.
pub fn compileSources(allocator: std.mem.Allocator, sources: []const api.Source, options: api.CompileOptions, clock: ?driver.Clock, report: ?*Report) api.Failure!api.Owned(Compiled) {
    return compileSourcesWith(allocator, sources, options, clock, report, &registered_features);
}

/// `compileSources` dispatching to `features` instead of the registered handlers: the test adapter that
/// lets a feature lane run its handlers through the whole pipeline.
pub fn compileSourcesWith(allocator: std.mem.Allocator, sources: []const api.Source, options: api.CompileOptions, clock: ?driver.Clock, report: ?*Report, features: *const Features) api.Failure!api.Owned(Compiled) {
    return compileKeeping(allocator, sources, options, clock, report, features, null, false, null, false, null);
}

/// `compileSourcesWith`; on success `keep`, if set, receives the elaboration the artifacts were numbered from,
/// without its raw rows, and with `substitution_log` the O1 log is kept in `Compiled.substitutions`; `observed`
/// sees the elaboration.
/// With `stream_outputs`, `.r1cs` and `.sym` are checked and laid out in `Compiled.streamed`, not encoded.
/// `log_stream` takes the O2 log's batches as `Request.log_stream` says.
fn compileKeeping(allocator: std.mem.Allocator, sources: []const api.Source, options: api.CompileOptions, clock: ?driver.Clock, report: ?*Report, features: *const Features, keep: ?*api.Owned(api.Elaborated), substitution_log: bool, observed: ?*Observed, stream_outputs: bool, log_stream: ?LogStream) api.Failure!api.Owned(Compiled) {
    if (api.prime != options.field) api.prime = options.field;
    api.threads = options.threads;
    var owned = try api.Owned(Compiled).init(allocator);
    errdefer owned.deinit();
    errdefer if (log_stream) |stream| stream.stop(stream.prefix.context);
    const arena = owned.arena.allocator();
    var tracker: Tracker = try .init(options, clock, report);
    tracker.sources = sources;

    var program = try parse(allocator, &tracker, sources);
    errdefer program.deinit();
    const unversioned, const logs = try consoleFacts(arena, program.value);
    const prelude = try arena.alloc(api.Reference, unversioned.len);
    for (prelude, unversioned) |*warning, path| warning.* = try versionWarning(arena, path);
    tracker.prelude = prelude;

    // The lowering erases `parallel`, so its marks are read from the parsed program.
    if (observed) |o| if (o.parallel) {
        o.generator.parallel = try wasm.generate.Parallel.of(o.generator.arena, program.value);
    };
    var printed: Printed = .{};
    // Only a kept elaboration needs its witness plan; the artifacts read its body count. An O1 or O2 circuit's
    // symbols borrow the names, so they and the signal table are built only for `.sym`; the witness reads a table
    // of the main inputs alone. O1 and O2 place the raw rows from their nodes' rows as they read them.
    const borrowed = options.optimization != .O0;
    var elaborated = try elaborateObserving(allocator, &tracker, program.value, features, arena, &printed, if (observed) |o| o.generator.observer() else null, .{ .plan = keep != null, .names = !borrowed, .constraints = !borrowed });
    const console_text = renderReports(arena, sources, &.{ prelude, printed.warnings }) catch |err| {
        elaborated.deinit();
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Io;
    };
    const template_instances = elaborated.value.witness.bodies.len;
    var substitutions: []const api.Substitution = &.{};
    // O1 and O2 free the raw rows once they read them; a kept elaboration needs only its plan and signals.
    const release: o1.full.Options.Release = .{ .context = &elaborated.value, .call = struct {
        fn call(context: *anyopaque) void {
            const value: *api.Elaborated = @ptrCast(@alignCast(context));
            value.release();
        }
    }.call };
    // `.sym` writes an O1 or O2 circuit's symbols from the signals when it builds their names.
    const derived = borrowed and elaborated.value.circuit.names != null;
    const simplify_start = api.phases.begin();
    var kept: ?[]const api.SignalId = null;
    // A streamed O1 or O2 circuit's terms go apart from `arena`, to be freed once `.r1cs` is written.
    var terms: ?std.heap.ArenaAllocator = if (stream_outputs and keep == null and borrowed) .init(std.heap.page_allocator) else null;
    errdefer if (terms) |*owner| owner.deinit();
    var circuit = numberCircuit(arena, allocator, &tracker, elaborated.value.circuit, options, if (substitution_log) &substitutions else null, if (derived) .derive else .borrow, release, if (substitution_log) if (log_stream) |stream| stream.prefix else null else null, &kept, if (terms) |*owner| owner.allocator() else null) catch |err| {
        elaborated.deinit();
        return err;
    };
    api.phases.end("simplify", simplify_start);
    // A kept elaboration's raw rows go here at O0, whose numbering copied them.
    if (keep != null) elaborated.value.release();
    // Without `keep`, the elaboration is freed before serialization, or once `.sym` is written when an O1 or O2
    // circuit's symbols borrow its names.
    var freed = false;
    if (keep == null and !borrowed) {
        const free_start = api.phases.begin();
        elaborated.deinit();
        api.phases.end("elaborate.free", free_start);
        freed = true;
    }
    errdefer if (!freed) elaborated.deinit();

    tracker.begin(.output);
    const extraction_start = api.phases.begin();
    const wire_signals = kept orelse (numbering.extraction(arena, circuit) catch |err| return tracker.fail(.output, err, "", null)).value;
    api.phases.end("extraction", extraction_start);
    // Symbols borrowing the elaboration's (empty) names are written with names from their parts.
    const names: ?output.SymbolNames = if (freed) null else if (elaborated.value.circuit.names) |names| .{ .names = names, .derived = derived } else null;
    var r1cs: []const u8 = "";
    var sym: []const u8 = "";
    var streamed: ?Streamed = null;
    if (stream_outputs) {
        const r1cs_start = api.phases.begin();
        const r1cs_layout = output.r1csLayout(arena, circuit) catch |err| return tracker.fail(.output, err, "", null);
        api.phases.end("r1cs.layout", r1cs_start);
        const sym_start = api.phases.begin();
        const sym_layout = output.symbolsLayout(arena, circuit, names) catch |err| return tracker.fail(.output, err, "", null);
        api.phases.end("sym.layout", sym_start);
        streamed = .{ .r1cs = r1cs_layout, .sym = sym_layout, .names = names, .terms = terms };
        terms = null;
    } else {
        r1cs = (output.r1cs(arena, circuit) catch |err| return tracker.fail(.output, err, "", null)).value;
        sym = ((if (names) |found| output.symbolsNamed(arena, circuit, found) else output.symbols(arena, circuit)) catch |err| return tracker.fail(.output, err, "", null)).value;
    }
    tracker.end(.output);
    if (keep == null and borrowed) {
        // A streamed `.sym` still reads the names: the elaboration goes with the layouts.
        if (streamed) |*layouts| {
            layouts.elaborated = elaborated;
        } else {
            elaborated.deinit();
            circuit.symbols = &.{};
        }
        freed = true;
    }
    owned.value = .{ .circuit = circuit, .wire_signals = wire_signals, .r1cs = r1cs, .sym = sym, .streamed = streamed, .template_instances = template_instances, .unversioned = unversioned, .console = console_text, .stdout = printed.logs, .logs = logs, .substitutions = substitutions };
    if (keep) |out| {
        // The errdefer above frees the elaboration on a failure.
        if (elaborated.value.circuit.names) |signal_names| elaborated.value.circuit.signals = try inputTable(elaborated.arena.allocator(), elaborated.value, signal_names);
        out.* = elaborated;
    }
    if (observed) |o| o.program = program else program.deinit();
    return owned;
}

/// The main inputs of an elaboration that built no signal table, as the witness and the generators read them:
/// main's signals come first, its outputs, public inputs and private inputs in that order, each labelled by its ID.
fn inputTable(arena: std.mem.Allocator, elaborated: api.Elaborated, names: api.SignalNames) api.Failure![]const api.Signal {
    const public_end = 1 + @as(usize, elaborated.circuit.public_outputs) + elaborated.circuit.public_inputs;
    const instance = try api.InstanceId.fromIndex(names.instances[0].node);
    const table = try arena.alloc(api.Signal, elaborated.witness.input_signals.len);
    for (table, elaborated.witness.input_signals) |*slot, id| slot.* = .{
        .id = id,
        .label = id.index(),
        .instance = instance,
        .name = try names.name(arena, id.index()),
        .kind = if (id.index() < public_end) .public_input else .private_input,
    };
    return table;
}

/// What the console needs from the parsed program: the sources without a version pragma (a root `pragma`
/// other than `pragma custom_templates`), copied into `arena`, and whether any `log` statement exists.
fn consoleFacts(arena: std.mem.Allocator, program: api.Program) error{OutOfMemory}!struct { []const []const u8, bool } {
    const versioned = try arena.alloc(bool, program.sources.len);
    @memset(versioned, false);
    for (program.roots) |root| {
        const node = program.nodes[root.index()];
        if (node.data != .pragma or node.span.source.index() >= versioned.len) continue;
        const text = node.data.pragma.bytes(program.sources[node.span.source.index()]) catch continue;
        if (!std.mem.eql(u8, text, "custom_templates")) versioned[node.span.source.index()] = true;
    }
    var unversioned: std.ArrayList([]const u8) = .empty;
    for (program.sources, versioned) |src, found| {
        if (!found) try unversioned.append(arena, try arena.dupe(u8, src.path));
    }
    const logs = for (program.nodes) |node| {
        if (node.data == .log_statement) break true;
    } else false;
    return .{ unversioned.items, logs };
}

/// The pipeline up to elaboration with `features`, for tests that inspect the raw circuit or the witness
/// plan: sources, parsing, lane lowerings, semantic analysis and elaboration, failing as `compileSourcesWith`.
pub fn elaborateSourcesWith(allocator: std.mem.Allocator, sources: []const api.Source, report: ?*Report, features: *const Features) api.Failure!api.Owned(api.Elaborated) {
    return elaborateSourcesOptions(allocator, sources, .{}, report, features);
}

/// `elaborateSourcesWith` under `options`, so `--no_init` leaves variables unset as `compileSources` does.
/// The observer is not called.
pub fn elaborateSourcesOptions(allocator: std.mem.Allocator, sources: []const api.Source, options: api.CompileOptions, report: ?*Report, features: *const Features) api.Failure!api.Owned(api.Elaborated) {
    var unobserved = options;
    unobserved.observer = null;
    var tracker: Tracker = try .init(unobserved, null, report);
    tracker.sources = sources;
    var program = try parse(allocator, &tracker, sources);
    defer program.deinit();
    return elaborateProgram(allocator, &tracker, program.value, features, if (report) |out| out.arena else null, null);
}

/// B39: `<stem>_js/` as `circom --wasm`/`--wat` writes it, for an already compiled request. The circuit is
/// elaborated again under the wasm generator's observer; `error.UnsupportedFeature` with `reason` set when it
/// uses a construct the generator does not reproduce, `error.Io` with `support.failure` set when Circom's
/// support files cannot be had.
pub const WasmFiles = struct { wat: ?[]const u8, wasm: ?[]const u8, witness_calculator: []const u8, generate_witness: []const u8, inputs_log: ?[2][]const u8 = null, ir_log: ?[]const IrLogFile = null };

/// A file of `ir_log/`, which `--irout` writes in the working directory.
pub const IrLogFile = wasm.Generator.LogFile;

/// Finds Circom's support files for `wasmFiles` and `cppFiles`.
pub const SupportLoader = wasm.support.Loader;

/// What `wasmFiles` produces.
pub const WasmWant = struct { wat: bool, wasm: bool, inputs: bool = false, irout: bool = false };

/// `<stem>_js/`'s files from a generator that observed the compilation's elaboration (`Request.observed`). The
/// files are produced in `arena`, which no other thread may use meanwhile; the generator is only read, so
/// `cppFiles` may run beside this. With both `.wat` and `.wasm` the commented text is rendered once and the
/// module encoded from it, as the assembler skips comments.
pub fn wasmFiles(arena: std.mem.Allocator, allocator: std.mem.Allocator, support: *SupportLoader, generator: *const wasm.Generator, wire_signals: []const api.SignalId, want: WasmWant, reason: *[]const u8) api.Failure!WasmFiles {
    const files = wasm.loadFiles(arena, support, generator.prime) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSupport => return error.Io,
    };
    var out: WasmFiles = .{ .wat = null, .wasm = null, .witness_calculator = files.witness_calculator, .generate_witness = files.generate_witness };
    if (want.inputs and generator.reason == null) out.inputs_log = try generator.inputsLog(arena);
    if (want.irout) out.ir_log = generator.irLog(arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        reason.* = generator.reason orelse "this circuit";
        return error.UnsupportedFeature;
    };
    if (!want.wat and !want.wasm) return out;
    // The text only the module needs is freed once it is encoded.
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const text_start = api.phases.begin();
    const text = generator.wat(if (want.wat) arena else scratch_state.allocator(), wire_signals, files.support, want.wat) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        reason.* = generator.reason orelse "this circuit";
        return error.UnsupportedFeature;
    };
    api.phases.end("wasm.text", text_start);
    if (want.wat) out.wat = text;
    if (want.wasm) {
        const assemble_start = api.phases.begin();
        defer api.phases.end("wasm.assemble", assemble_start);
        const module = wasm.assemble(allocator, text) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            reason.* = "text the assembler does not encode";
            return error.UnsupportedFeature;
        };
        defer allocator.free(module);
        out.wasm = try arena.dupe(u8, module);
    }
    return out;
}

/// `wasmFiles` for a thread of its own, with the arguments and the outcome.
const WasmJob = struct {
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    support: *SupportLoader,
    generator: *const wasm.Generator,
    wire_signals: []const api.SignalId,
    want: WasmWant,
    threads: usize,
    reason: []const u8 = "",
    result: ?api.Failure!WasmFiles = null,

    fn run(self: *WasmJob) void {
        api.threads = self.threads;
        const wasm_start = api.phases.begin();
        defer api.phases.end("wasm", wasm_start);
        self.result = wasmFiles(self.arena, self.allocator, self.support, self.generator, self.wire_signals, self.want, &self.reason);
    }
};

/// B40: `<stem>_cpp/` as `circom --c` writes it, from a generator that observed the compilation's elaboration
/// with the `parallel` marks (`Request.observed`); `error.UnsupportedFeature` with `reason` set outside the C
/// subset, `error.Io` with `loader.failure` set when Circom's support files cannot be had. With `inputs_log`,
/// also the `--inputs` logs, and with `ir_log` the `--irout` files. The files are produced in a scratch arena
/// over `allocator` and copied into `arena`.
pub fn cppFiles(arena: std.mem.Allocator, allocator: std.mem.Allocator, loader: *SupportLoader, generator: *const wasm.Generator, wire_signals: []const api.SignalId, options: cpp.Options, inputs_log: ?*?[2][]const u8, ir_log: ?*?[]const IrLogFile, reason: *[]const u8) api.Failure!cpp.Output {
    const support = cpp.loadSupport(loader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSupport => return error.Io,
    };
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const produced = cpp.generate(scratch_state.allocator(), generator, wire_signals, support, options, reason) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => {
            if (reason.len == 0) reason.* = "this circuit";
            return error.UnsupportedFeature;
        },
    };
    if (inputs_log) |slot| slot.* = try generator.inputsLog(arena);
    if (ir_log) |slot| slot.* = generator.irLog(arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        reason.* = generator.reason orelse "this circuit";
        return error.UnsupportedFeature;
    };
    const files = try arena.alloc(cpp.File, produced.support.len);
    for (files, produced.support) |*copy, file| copy.* = .{ .name = try arena.dupe(u8, file.name), .bytes = try arena.dupe(u8, file.bytes) };
    const notices = try arena.alloc([]const u8, produced.notices.len);
    for (notices, produced.notices) |*copy, notice| copy.* = try arena.dupe(u8, notice);
    return .{ .circuit = try arena.dupe(u8, produced.circuit), .data = try arena.dupe(u8, produced.data), .support = files, .notices = notices };
}

/// Creates `folder`, removing an existing folder first, and writes files into it; a failure sets `fault`.
const Folder = struct {
    io: std.Io,
    path: []const u8,
    dir: std.Io.Dir,
    fault: *driver.files.Fault,

    fn replace(io: std.Io, path: []const u8, fault: *driver.files.Fault) !Folder {
        const cwd = std.Io.Dir.cwd();
        if (cwd.statFile(io, path, .{})) |stat| {
            if (stat.kind == .directory) cwd.deleteTree(io, path) catch |err| {
                fault.set("cannot remove the previous folder", path, "", err);
                return err;
            };
        } else |_| {}
        const dir = create(io, path) catch |err| {
            fault.set("cannot create the folder", path, "", err);
            return err;
        };
        return .{ .io = io, .path = path, .dir = dir, .fault = fault };
    }

    fn create(io: std.Io, path: []const u8) !std.Io.Dir {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDir(io, path, .default_dir);
        return cwd.openDir(io, path, .{});
    }

    /// `name` is borrowed by `fault`.
    fn write(self: Folder, name: []const u8, bytes: []const u8) !void {
        driver.files.writeFile(self.io, self.dir, name, bytes) catch |err| {
            self.fault.set("cannot write", self.path, name, err);
            return err;
        };
    }

    fn close(self: Folder) void {
        self.dir.close(self.io);
    }
};

/// Writes `ir_log/` as `produce_debug_output` does: an existing folder is removed first.
fn writeIrLog(io: std.Io, files: []const IrLogFile, fault: *driver.files.Fault) !void {
    const folder: Folder = try .replace(io, "ir_log", fault);
    defer folder.close();
    for (files) |file| try folder.write(file.name, file.bytes);
}

/// Writes `<stem>_cpp/` as `write_c` does: an existing folder is removed first.
fn writeCpp(arena: std.mem.Allocator, io: std.Io, c_folder: []const u8, stem: []const u8, files: cpp.Output, fault: *driver.files.Fault) !void {
    const folder: Folder = try .replace(io, c_folder, fault);
    defer folder.close();
    for (files.support) |file| try folder.write(file.name, file.bytes);
    try folder.write(try cli.stemName(arena, stem, ".dat"), files.data);
    try folder.write(try cli.stemName(arena, stem, ".cpp"), files.circuit);
}

/// Writes `<stem>_js/` as `write_wasm` does: an existing folder is removed first, then the JS files and the
/// requested modules.
fn writeWasm(arena: std.mem.Allocator, io: std.Io, js_folder: []const u8, stem: []const u8, files: WasmFiles, fault: *driver.files.Fault) !void {
    const folder: Folder = try .replace(io, js_folder, fault);
    defer folder.close();
    try folder.write("generate_witness.js", files.generate_witness);
    try folder.write("witness_calculator.js", files.witness_calculator);
    if (files.wat) |text| try folder.write(try cli.stemName(arena, stem, ".wat"), text);
    if (files.wasm) |bytes| try folder.write(try cli.stemName(arena, stem, ".wasm"), bytes);
}

fn parse(allocator: std.mem.Allocator, tracker: *const Tracker, sources: []const api.Source) api.Failure!api.Owned(api.Program) {
    tracker.begin(.parse);
    const parse_start = api.phases.begin();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const tokens = try scratch_state.allocator().alloc([]const api.Token, sources.len);
    const kept = if (tracker.report) |out| out.arena else null;
    if (try parseChecking(allocator, tracker, kept, scratch_state.allocator(), sources, tokens)) |program| {
        api.phases.end("parse", parse_start);
        tracker.end(.parse);
        return program;
    }
    if (try firstFileFailure(allocator, kept, scratch_state.allocator(), sources, tokens, 0)) |rejection|
        return tracker.fail(.parse, rejection.err, parseCode(rejection.err), rejection.diagnostic);
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "", .arena = if (tracker.report) |out| out.arena else null };
    const tree_start = api.phases.begin();
    const program = semantic.parseWith(allocator, sources, tokens, &diagnostic, tracker.no_init) catch |err| return tracker.fail(.parse, err, parseCode(err), diagnostic);
    api.phases.end("parse.tree", tree_start);
    api.phases.end("parse", parse_start);
    tracker.end(.parse);
    return program;
}

const Rejection = struct { err: api.Failure, diagnostic: api.Diagnostic };

/// Sources of fewer bytes in all are checked on the calling thread, each before it is lexed.
const parallel_check_bytes = if (@import("builtin").is_test) 0 else 32 * 1024;

/// circom's parser over every source on worker threads, largest first, keeping only whether all accept.
const Checks = struct {
    sources: []const api.Source,
    order: []const usize,
    next: std.atomic.Value(usize) = .init(0),
    /// Set on a rejection, an allocation failure or a lexical error: the caller then runs the checks again in
    /// circom's order, so the workers stop.
    stop: std.atomic.Value(bool) = .init(false),
    elapsed: std.atomic.Value(u64) = .init(0),

    fn run(self: *Checks) void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        while (!self.stop.load(.monotonic)) {
            const at = self.next.fetchAdd(1, .monotonic);
            if (at >= self.order.len) return;
            const start = api.phases.begin();
            const checked = lexer.lalrpop.check(scratch.allocator(), self.sources[self.order[at]]) catch {
                self.stop.store(true, .monotonic);
                return;
            };
            _ = self.elapsed.fetchAdd(api.phases.begin() - start, .monotonic);
            if (checked == .rejected) self.stop.store(true, .monotonic);
            _ = scratch.reset(.retain_capacity);
        }
    }
};

/// `parse` with circom's checks on worker threads while this one lexes into `tokens` and builds the tree. Null
/// when the checks run on this thread, or when one rejects or a source fails to lex, where `firstFileFailure`
/// decides which failure circom reports first.
fn parseChecking(allocator: std.mem.Allocator, tracker: *const Tracker, kept: ?std.mem.Allocator, scratch: std.mem.Allocator, sources: []const api.Source, tokens: [][]const api.Token) api.Failure!?api.Owned(api.Program) {
    if (comptime !lexer.lalrpop.available) return null;
    const workers = api.laneCount(sources.len + 1) -| 1;
    if (workers == 0) return null;
    var bytes: usize = 0;
    for (sources) |src| bytes += src.bytes.len;
    if (bytes < parallel_check_bytes) return null;
    const order = try scratch.alloc(usize, sources.len);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, sources, struct {
        fn larger(all: []const api.Source, a: usize, b: usize) bool {
            return all[a].bytes.len > all[b].bytes.len;
        }
    }.larger);
    var checks: Checks = .{ .sources = sources, .order = order };
    const threads = try scratch.alloc(?std.Thread, @min(workers, sources.len));
    for (threads) |*thread| thread.* = std.Thread.spawn(.{}, Checks.run, .{&checks}) catch null;
    var joined = false;
    defer if (!joined) for (threads) |thread| if (thread) |t| t.join();
    const lex_start = api.phases.begin();
    for (sources, tokens) |src, *list| {
        var lexical: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
        const lexed = lexer.tokenizeReport(scratch, src, &lexical) catch |err| {
            checks.stop.store(true, .monotonic);
            return if (err == error.OutOfMemory) err else null;
        };
        list.* = lexed.value;
    }
    api.phases.count("parse.lex_ns", api.phases.begin() - lex_start);
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "", .arena = kept };
    const tree_start = api.phases.begin();
    const parsed = semantic.parseWith(allocator, sources, tokens, &diagnostic, tracker.no_init);
    api.phases.end("parse.tree", tree_start);
    // A worker that failed to spawn leaves its share to this thread.
    checks.run();
    for (threads) |thread| if (thread) |t| t.join();
    joined = true;
    api.phases.count("parse.lalrpop_ns", checks.elapsed.load(.monotonic));
    if (checks.stop.load(.monotonic)) {
        if (parsed) |program| {
            var owned = program;
            owned.deinit();
        } else |err| if (err == error.OutOfMemory) return err;
        return null;
    }
    return parsed catch |err| return tracker.fail(.parse, err, parseCode(err), diagnostic);
}

/// circom's `run_parser` (parser/src/lib.rs) takes one file at a time: `parse_file`'s reports, then, once its
/// includes resolve, `check_number_version` and `check_custom_gates_version`, before the next file. Lexes each
/// source into `tokens` and returns the first failure in that order, where the first `versioned` sources
/// reach their version checks, as do the ones before a source circom's parser rejects. Reports live in `kept`.
fn firstFileFailure(allocator: std.mem.Allocator, kept: ?std.mem.Allocator, scratch: std.mem.Allocator, sources: []const api.Source, tokens: [][]const api.Token, versioned: usize) api.Failure!?Rejection {
    var checking: u64 = 0;
    var lexing: u64 = 0;
    for (sources, tokens, 0..) |src, *list, index| {
        // B41c: circom's parser runs first, so its reports, recovered or fatal, are the ones printed.
        const check_start = api.phases.begin();
        const checked = try lexer.lalrpop.check(kept orelse scratch, src);
        checking += api.phases.begin() - check_start;
        switch (checked) {
            .accepted, .unknown => {},
            .rejected => |found| return try versionFailure(allocator, kept, sources[0..index], tokens[0..index]) orelse .{ .err = error.InvalidSource, .diagnostic = .{
                .kind = .invalid_source,
                .span = found[0].labels[0].span,
                .message = if (kept != null) found[0].message else "circom's parser rejects the source",
                .reference = if (kept != null) found[0] else null,
                .following = if (kept != null) found[1..] else &.{},
            } },
        }
        var lexical: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" };
        const lex_start = api.phases.begin();
        // The token list lives in the scratch arena, never deinitialized separately.
        const lexed = lexer.tokenizeReport(scratch, src, &lexical) catch |err| return .{ .err = err, .diagnostic = lexical };
        list.* = lexed.value;
        lexing += api.phases.begin() - lex_start;
    }
    api.phases.count("parse.lalrpop_ns", checking);
    api.phases.count("parse.lex_ns", lexing);
    return versionFailure(allocator, kept, sources[0..versioned], tokens[0..versioned]);
}

/// The program parser's failure over `sources`, whose version checks it makes at each file's end.
fn versionFailure(allocator: std.mem.Allocator, kept: ?std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token) api.Failure!?Rejection {
    if (sources.len == 0) return null;
    var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "", .arena = kept };
    var parsed = semantic.parseReport(allocator, sources, tokens, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .err = err, .diagnostic = diagnostic },
    };
    parsed.deinit();
    return null;
}

/// Parse failures use `semantic.check`'s codes.
fn parseCode(err: api.Failure) []const u8 {
    return @tagName(switch (err) {
        error.UnsupportedFeature => semantic.Code.unsupported_feature,
        error.CapacityExceeded => semantic.Code.capacity,
        error.InvalidSource => semantic.Code.syntax,
        else => return @errorName(err),
    });
}

/// Feature lowering and semantic analysis through numbering. The circuit is allocated in `arena`;
/// intermediates in `allocator`.
fn lower(arena: std.mem.Allocator, allocator: std.mem.Allocator, tracker: *const Tracker, parsed: api.Program, options: api.CompileOptions, features: *const Features) api.Failure!api.ArtifactCircuit {
    var elaborated = try elaborateProgram(allocator, tracker, parsed, features, null, null);
    defer elaborated.deinit();
    return numberCircuit(arena, allocator, tracker, elaborated.value.circuit, options, null, .copy, null, null, null, null);
}

/// What constraint generation printed in a successful run: its warnings and, under `--verbose`, its `log` lines.
const Printed = struct { warnings: []const api.Reference = &.{}, logs: []const u8 = "" };

/// Feature lowerings, semantic analysis and elaboration; the result is allocated in `allocator`. With
/// `references`, the stages reproduce circom's reports there and `printed` receives what constraint
/// generation printed in a successful run.
fn elaborateProgram(allocator: std.mem.Allocator, tracker: *const Tracker, parsed: api.Program, features: *const Features, references: ?std.mem.Allocator, printed: ?*Printed) api.Failure!api.Owned(api.Elaborated) {
    return elaborateObserving(allocator, tracker, parsed, features, references, printed, null, .{});
}

fn elaborateObserving(allocator: std.mem.Allocator, tracker: *const Tracker, parsed: api.Program, features: *const Features, references: ?std.mem.Allocator, printed: ?*Printed, observer: ?elaborate.execute.Observer, build: elaborate.Build) api.Failure!api.Owned(api.Elaborated) {
    const reports = references orelse if (tracker.report) |out| out.arena else null;
    tracker.begin(.semantic);
    // Lane lowerings run in lane order, each on the previous result; failures report code `lowering`. A
    // lowering's message may be formatted, so it lives in the report's arena, which outlives the compilation.
    const kept = if (tracker.report) |out| out.arena else null;
    var lowered: ?api.Owned(api.Program) = null;
    defer if (lowered) |*owner| owner.deinit();
    const lower_start = api.phases.begin();
    for (&features.lowering.values) |*lowering| {
        const hook = lowering.lowerFn orelse continue;
        var diagnostic: api.Diagnostic = .{ .kind = .invalid_source, .span = null, .message = "", .arena = kept };
        const current = if (lowered) |owner| owner.value else parsed;
        const next = hook(lowering.context, allocator, current, &diagnostic) catch |err| return tracker.fail(.semantic, err, "lowering", diagnostic);
        if (next) |result| {
            if (lowered) |*owner| owner.deinit();
            lowered = result;
        }
    }
    const program = if (lowered) |owner| owner.value else parsed;
    api.phases.end("lower", lower_start);
    const semantic_start = api.phases.begin();
    var checked: semantic.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" }, .arena = reports };
    var typed = semantic.analyzeWith(allocator, program, &checked, &features.semantic) catch |err| return tracker.fail(.semantic, err, @tagName(checked.code), checked.diagnostic);
    defer typed.deinit();
    api.phases.end("semantic", semantic_start);
    tracker.end(.semantic);

    tracker.begin(.elaborate);
    // Circom prints the type analysis warnings (CG01) before constraint generation runs.
    var executed: elaborate.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" }, .arena = reports, .verbose = if (tracker.report) |out| out.verbose else false, .inspect = if (tracker.report) |out| out.inspect else false, .observer = observer, .warnings = checked.warnings };
    const elaborate_start = api.phases.begin();
    var elaborated = elaborate.elaborateBuilding(allocator, typed.value, &executed, &features.elaboration, build) catch |err| {
        // The logs live in the compilation's arena, freed with the failure.
        if (tracker.report) |out| out.stdout = if (out.arena) |keep| keep.dupe(u8, executed.logs.items) catch "" else "";
        return tracker.failAfter(.elaborate, err, @tagName(executed.code), executed.diagnostic, executed.warnings.items);
    };
    // `compute_vct` reports the template lengths runs computed differently, before `run_preprocessing` panics
    // on a tag read without a value. Where the reference panics in `export` on another tag read, a function
    // length `manage_functions` evaluates with nothing in scope, or a call of a function assigning `_`,
    // okcircom goes on.
    if (executed.lengths.items.len > 0 or executed.refused != null) {
        const instances = elaborated.value.witness.bodies.len;
        elaborated.deinit();
        const refused = if (executed.lengths.items.len > 0) null else executed.refused;
        const panic = refused orelse return errorsAfterInstances(tracker, instances, executed.warnings.items, executed.logs.items, executed.lengths.items);
        // Circom panics in `export`, before it prints the CA01 and CA02 warnings of `--inspect`.
        return panicAfterInstances(tracker, instances, elaborate.inspect.beforeAnalysis(executed.warnings.items), executed.logs.items, panic.construct, panic.span);
    }
    if (printed) |out| out.* = .{ .warnings = executed.warnings.items, .logs = executed.logs.items };
    api.phases.end("elaborate", elaborate_start);
    tracker.end(.elaborate);
    return elaborated;
}

/// Errors circom reports after it printed the `log` lines, `template instances` and its warnings.
fn errorsAfterInstances(tracker: *const Tracker, instances: usize, warnings: []const api.Reference, logs: []const u8, errors: []const api.Reference) api.Failure {
    const first = errors[0].first orelse return error.InvalidSource;
    const err = tracker.fail(.elaborate, error.InvalidSource, "invalid_array_size", .{ .kind = .invalid_source, .span = first.span, .message = errors[0].message });
    const out = tracker.report orelse return err;
    const arena = out.arena orelse return err;
    var stdout: std.Io.Writer.Allocating = .init(arena);
    stdout.writer.writeAll(logs) catch return err;
    console.templateInstances(&stdout.writer, instances) catch return err;
    out.stdout = stdout.written();
    out.console = renderReports(arena, tracker.sources, &.{ tracker.prelude, warnings, errors }) catch return err;
    return err;
}

/// A construct the reference panics on (exit 101, which okcircom does not reproduce) after it printed the
/// `log` lines, `template instances` and its warnings: the failure keeps them, then refuses.
fn panicAfterInstances(tracker: *const Tracker, instances: usize, warnings: []const api.Reference, logs: []const u8, construct: []const u8, span: api.Span) api.Failure {
    const err = tracker.fail(.elaborate, error.UnsupportedFeature, "unsupported_feature", .{ .kind = .unsupported, .span = span, .message = construct });
    const out = tracker.report orelse return err;
    const arena = out.arena orelse return err;
    var stdout: std.Io.Writer.Allocating = .init(arena);
    stdout.writer.writeAll(logs) catch return err;
    console.templateInstances(&stdout.writer, instances) catch return err;
    const reports = renderReports(arena, tracker.sources, &.{ tracker.prelude, warnings }) catch return err;
    out.stdout = stdout.written();
    out.console = std.fmt.allocPrint(arena, "{s}okcircom: error[UnsupportedFeature]: the reference panics on {s}, so okcircom refuses it\n", .{ reports, construct }) catch return err;
    return err;
}

/// With `log`, an O1 or O2 run also stores its substitution log there, allocated in `arena`. An O1 or O2 circuit's
/// symbol names are `raw`'s under `names` `.borrow`; its rows are published in `arena` and not copied again.
/// `prefix` takes the O2 log's batches while O2 runs. With `wires`, an O1 or O2 run also stores the
/// circuit's extraction map there: its signals that keep a wire, in `arena`. With `terms`, an O1 or O2 run's row terms
/// go there instead of `arena`.
fn numberCircuit(arena: std.mem.Allocator, allocator: std.mem.Allocator, tracker: *const Tracker, raw: api.RawCircuit, options: api.CompileOptions, log: ?*[]const api.Substitution, names: numbering.Names, release: ?o1.full.Options.Release, prefix: ?o1.full.Options.Prefix, wires: ?*?[]const api.SignalId, terms: ?std.mem.Allocator) api.Failure!api.ArtifactCircuit {
    switch (options.optimization) {
        .O0 => {
            tracker.begin(.numbering);
            const numbering_start = api.phases.begin();
            // The result lives in `arena`, never deinitialized separately.
            const numbered = numbering.identity(arena, raw) catch |err| return tracker.fail(.numbering, err, "", null);
            api.phases.end("numbering", numbering_start);
            tracker.end(.numbering);
            return numbered.value;
        },
        .O1, .O2 => {
            tracker.begin(.o1);
            const o1_start = api.phases.begin();
            // The log and the rows go straight to `arena`, whose allocator is thread-safe.
            var simplified = o1.simplifyFull(allocator, raw, .{ .rounds = options.rounds, .old_heuristics = options.old_heuristics, .linear = options.optimization == .O2, .release = release, .log = if (log != null) arena else null, .out = arena, .terms = terms, .prefix = prefix }) catch |err| return tracker.fail(.o1, err, "", null);
            defer simplified.deinit();
            if (options.optimization == .O2) api.phases.end("o2", o1_start) else api.phases.end("o1", o1_start);
            tracker.end(.o1);
            if (log) |out| out.* = simplified.value.log;
            tracker.begin(.numbering);
            const numbering_start = api.phases.begin();
            const numbered = numbering.numberKeptNames(arena, raw, simplified.value.result, simplified.value.witness, names, .borrow) catch |err| return tracker.fail(.numbering, err, "", null);
            // Wire `w` is the `w`th kept signal, published in `arena` with the rows.
            if (wires) |out| out.* = simplified.value.witness;
            api.phases.end("numbering", numbering_start);
            tracker.end(.numbering);
            return numbered.value;
        },
    }
}

/// Exit status of every failure, as Circom's `previous errors were found` and clap's errors use.
pub const exit_failure: u8 = 1;

/// How `okcircom` was invoked, for the parts of its console that depend on it.
pub const Console = struct {
    /// clap's program name in usage lines: the base name of `argv[0]`.
    program: []const u8 = "okcircom",
    /// clap colours its own errors when stderr is a terminal and `TERM` is not `dumb`.
    color: bool = false,
    /// The process environment, which locates Circom's support files (`wasm.support.Locations.fromEnviron`).
    environ: ?*const std.process.Environ.Map = null,
    /// stderr is a terminal whose `TERM` is not `dumb`, and `out` and `err` erase the progress display before
    /// they write (`driver.progress.Stream`): a compilation draws the display there unless `--no-progress`.
    progress: bool = false,
};

/// `runConsole` as the program `okcircom` with uncoloured clap errors.
pub fn run(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) u8 {
    return runConsole(allocator, io, .{}, args, out, err);
}

/// Runs `okcircom` with `args` (without the program name) against the working directory as `circom` runs:
/// the same argument parsing, input checks, stdout and stderr lines and exit status for what okcircom
/// implements, and an explicit failure naming the owning backlog bucket for any requested Circom feature it
/// does not. Artifacts are published only after the whole compilation succeeded, then one file at a time in
/// Circom's order; when one cannot be written, those before it stay with their lines, as in Circom.
/// With `--wtns`, the witness runs on the same compilation (its `log` output goes to `out` after the
/// `template instances` line) and is published after Circom's files; a prior `<stem>.wtns` is removed before
/// anything runs, so no failure leaves a stale witness, while a failed compilation or witness leaves prior
/// `.r1cs` and `.sym` as they were.
pub fn runConsole(allocator: std.mem.Allocator, io: std.Io, invocation: Console, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) u8 {
    defer out.flush() catch {};
    defer err.flush() catch {};
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return invoke(allocator, arena, io, invocation, args, out, err) catch {
        complain(err, "OutOfMemory", "out of memory", "");
        return failedRun(err);
    };
}

fn failedRun(err: *std.Io.Writer) u8 {
    console.failed(err) catch {};
    return exit_failure;
}

/// `std.fs::metadata(path).is_file()` and `.is_dir()`, following symbolic links.
const Probe = struct {
    io: std.Io,

    fn kind(self: Probe, path: []const u8) ?std.Io.File.Kind {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return stat.kind;
    }

    pub fn isFile(self: Probe, path: []const u8) bool {
        return self.kind(path) == .file;
    }

    pub fn isDir(self: Probe, path: []const u8) bool {
        return path.len > 0 and self.kind(path) == .directory;
    }
};

fn invoke(allocator: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, invocation: Console, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) error{OutOfMemory}!u8 {
    if (args.len > 0 and std.mem.eql(u8, args[0], cli.substitution_command)) return substitutionCommand(allocator, io, invocation, args[1..], out, err);
    const parsed = try cli.parse(arena, args);
    const matches = switch (parsed) {
        .help => {
            cli.writeHelp(out, invocation.program) catch {};
            return 0;
        },
        .version => {
            out.writeAll(cli.version) catch {};
            return 0;
        },
        .usage_error => |failure| {
            cli.writeError(err, invocation.program, invocation.color, failure) catch {};
            return exit_failure;
        },
        .matches => |*matches| matches,
    };
    var reserved: ?[]const u8 = null;
    const settled = try cli.settle(arena, matches, Probe{ .io = io }, &reserved);
    if (reserved) |stem| console.reserved(out, stem) catch {};
    const request_command = switch (settled) {
        .invalid => |why| {
            console.problem(err, why.message(), if (why == .input) matches.input.? else null) catch {};
            return failedRun(err);
        },
        .command => |found| found,
    };
    if (cli.missing(request_command)) |gap| {
        err.print("okcircom: error[UnsupportedFeature]: {s} is not implemented yet (owner {s})\n", .{ gap.flag, gap.bucket }) catch {};
        return failedRun(err);
    }
    if (request_command.threadCount() == null) {
        // As `complain`, but an empty count keeps the `: ` before it.
        err.print("okcircom: error[InvalidArgument]: --threads takes a whole number from 1: {s}\n", .{request_command.threads.?}) catch {};
        return failedRun(err);
    }
    return compileCommand(allocator, arena, io, invocation, request_command, out, err);
}

/// `okcircom o2-substitution`: packs a substitution log into `.okcircomsub` or unpacks one. The output appears
/// whole, replacing any file there, or not at all.
fn substitutionCommand(allocator: std.mem.Allocator, io: std.Io, invocation: Console, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) error{OutOfMemory}!u8 {
    const command = switch (cli.parseSubstitution(args)) {
        .help => {
            out.print("USAGE:\n    {s}{s}", .{ invocation.program, cli.substitution_help }) catch {};
            return 0;
        },
        .usage_error => |message| {
            err.print("okcircom: error[InvalidArgument]: {s} {s}\n\nFor more information try {s} {s} --help\n", .{ cli.substitution_command, message, invocation.program, cli.substitution_command }) catch {};
            return exit_failure;
        },
        .command => |found| found,
    };
    const input = std.Io.Dir.cwd().readFileAlloc(io, command.input, allocator, .unlimited) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            complain(err, @errorName(e), "cannot read", command.input);
            return exit_failure;
        },
    };
    defer allocator.free(input);
    var atomic = std.Io.Dir.cwd().createFileAtomic(io, command.output, .{ .replace = true }) catch |e| {
        complain(err, @errorName(e), "cannot write", command.output);
        return exit_failure;
    };
    defer atomic.deinit(io);
    var buffer: [1 << 16]u8 = undefined;
    var writer = atomic.file.writerStreaming(io, &buffer);
    var diagnostic: output.okcircomsub.Diagnostic = .{};
    const converted = switch (command.direction) {
        .from_circom => output.okcircomsub.pack(allocator, input, &writer.interface, &diagnostic),
        .to_circom => output.okcircomsub.unpack(allocator, input, &writer.interface, &diagnostic),
    };
    converted catch |e| {
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => complain(err, if (writer.err) |cause| @errorName(cause) else "WriteFailed", "cannot write", command.output),
            error.InvalidLog => err.print("okcircom: error[InvalidLog]: line {d}, column {d}: {s}: {s}\n", .{ diagnostic.line, diagnostic.column, diagnostic.message, command.input }) catch {},
            error.InvalidFormat, error.UnsupportedVersion => if (diagnostic.stream) |stream| {
                err.print("okcircom: error[{s}]: the {t} stream {s}: {s}\n", .{ @errorName(e), stream, diagnostic.message, command.input }) catch {};
            } else complain(err, @errorName(e), diagnostic.message, command.input),
        }
        return exit_failure;
    };
    writer.interface.flush() catch {
        complain(err, if (writer.err) |cause| @errorName(cause) else "WriteFailed", "cannot write", command.output);
        return exit_failure;
    };
    atomic.replace(io) catch |e| {
        complain(err, @errorName(e), "cannot write", command.output);
        return exit_failure;
    };
    console.written(out, command.output) catch {};
    return 0;
}

fn compileCommand(allocator: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, invocation: Console, cmd: cli.Command, out: *std.Io.Writer, err: *std.Io.Writer) error{OutOfMemory}!u8 {
    // The stages, each once: sources, parse, check, constraint generation, simplification, numbering, layout,
    // the outputs, the witness and each witness generator project.
    const display = invocation.progress and !cmd.no_progress;
    if (display) driver.progress.start(io, 7 + @as(usize, @intFromBool(cmd.simplification != .O0)) + @intFromBool(cmd.wtns != null) + @intFromBool(cmd.zig) + @intFromBool(cmd.rust));
    defer driver.progress.stop();
    // Circom's support files are found (and downloaded) first, so a run without them writes nothing.
    var support: SupportLoader = .init(arena, io, if (invocation.environ) |environ| try .fromEnviron(arena, environ) else .{});
    defer support.deinit();
    if (cmd.wasm or cmd.wat) _ = wasm.loadFiles(arena, &support, cmd.prime) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSupport => return missingSupport(err, wasmFlags(cmd), support.failure),
    };
    if (cmd.c) _ = cpp.loadSupport(&support) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSupport => return missingSupport(err, "--c", support.failure),
    };
    if (cmd.wtns != null) removeStaleWitness(allocator, io, cmd) catch |e| {
        complainFile(err, e, "cannot remove the previous witness in", cmd.output_dir);
        return failedRun(err);
    };
    var report: Report = .{ .arena = arena, .verbose = cmd.verbose, .inspect = cmd.inspect };
    var request: Request = .{
        .entry = cmd.entry,
        .include_dirs = cmd.include_dirs,
        .options = cmd.options(),
        .substitution_log = cmd.simplification_substitution or cmd.okcircomsub,
        .stream_outputs = true,
    };
    // The wasm and C producers read one generator that observes the compilation's elaboration; its arena is
    // freed once they copied their files out.
    var generator_state = std.heap.ArenaAllocator.init(allocator);
    defer generator_state.deinit();
    var generator: wasm.Generator = .{ .arena = generator_state.allocator(), .no_init = request.options.no_init, .prime = request.options.field };
    var observed: Observed = .{ .generator = &generator, .parallel = cmd.c };
    defer observed.deinit();
    if (cmd.wasm or cmd.wat or cmd.c) request.observed = &observed;
    var json: []const u8 = "";
    if (cmd.wtns) |path| json = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(default_max_bytes)) catch |e| {
        complainFile(err, e, "cannot read the witness input", path);
        return failedRun(err);
    };
    var witnessed: ?Witnessed = null;
    defer if (witnessed) |*built| built.deinit();
    var plain: ?api.Owned(Compiled) = null;
    defer if (plain) |*owner| owner.deinit();
    var emission: Emission = .{ .allocator = allocator, .io = io, .command = cmd, .threads = request.options.threads };
    defer emission.deinit();
    // O2 hands the substitution log over a batch at a time, which is written and freed while O2 goes on;
    // `--okcircomsub` packs the whole log.
    if (cmd.simplification_substitution and !cmd.okcircomsub and request.options.optimization == .O2 and request.options.threads != 1) request.log_stream = emission.logStream();
    const compile_start = api.phases.begin();
    // The witness and the generator projects read the one compilation's witness plan.
    if (cmd.wtns != null or cmd.zig or cmd.rust) {
        witnessed = compileWitnessFiles(allocator, io, request, &report) catch |e| return reportFailure(out, err, cmd, &report, e);
    } else {
        plain = compileFiles(allocator, io, request, &report) catch |e| return reportFailure(out, err, cmd, &report, e);
    }
    api.phases.end("compile", compile_start);
    const compiled = if (witnessed) |built| built.compiled.value else plain.?.value;
    // A node per file or folder written; those written at once are siblings.
    const outputs = api.progress.parent.start("write outputs", @as(usize, @intFromBool(cmd.r1cs)) + @intFromBool(cmd.sym) + @intFromBool(cmd.json) + @intFromBool(cmd.simplification_substitution) + @intFromBool(cmd.wtns != null) + @intFromBool(cmd.json_bin) + @intFromBool(cmd.okcircomsub) + @intFromBool(cmd.wasm or cmd.wat) + @intFromBool(cmd.c));
    emission.progress = outputs;
    const wasm_node = if (cmd.wasm or cmd.wat) outputs.startFmt(0, "{s}_js", .{cmd.stem}) else std.Progress.Node.none;
    const cpp_node = if (cmd.c) outputs.startFmt(0, "{s}_cpp", .{cmd.stem}) else std.Progress.Node.none;
    const start_start = api.phases.begin();
    try emission.start(compiled);
    api.phases.end("emit.start", start_start);
    // The wasm producer runs on its own thread beside the C producer, each in its own arena.
    var wasm_state = std.heap.ArenaAllocator.init(allocator);
    defer wasm_state.deinit();
    var cpp_state = std.heap.ArenaAllocator.init(allocator);
    defer cpp_state.deinit();
    var wasm_job: WasmJob = .{
        .arena = wasm_state.allocator(),
        .allocator = allocator,
        .support = &support,
        .generator = &generator,
        .wire_signals = compiled.wire_signals,
        .want = .{ .wat = cmd.wat, .wasm = cmd.wasm, .inputs = cmd.inputs, .irout = cmd.irout },
        .threads = api.threads,
    };
    const wasm_thread: ?std.Thread = if ((cmd.wasm or cmd.wat) and cmd.c and request.options.threads != 1) std.Thread.spawn(.{}, WasmJob.run, .{&wasm_job}) catch null else null;
    if ((cmd.wasm or cmd.wat) and wasm_thread == null) wasm_job.run();
    var cpp_reason: []const u8 = "";
    var cpp_inputs_log: ?[2][]const u8 = null;
    var cpp_ir_log: ?[]const IrLogFile = null;
    var cpp_result: ?api.Failure!cpp.Output = null;
    if (cmd.c) {
        const c_start = api.phases.begin();
        defer api.phases.end("c", c_start);
        cpp_result = cppFiles(cpp_state.allocator(), allocator, &support, &generator, compiled.wire_signals, .{ .stem = cmd.stem, .sanity_check = cmd.sanity_check, .no_asm = cmd.no_asm, .prime = cmd.prime }, if (cmd.inputs) &cpp_inputs_log else null, if (cmd.irout) &cpp_ir_log else null, &cpp_reason);
    }
    if (wasm_thread) |thread| thread.join();
    var wasm_files: ?WasmFiles = null;
    if (wasm_job.result) |result| {
        wasm_files = result catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (e == error.UnsupportedFeature) {
                err.print("okcircom: error[UnsupportedFeature]: --wasm and --wat for {s} are not implemented yet (owner B39)\n", .{wasm_job.reason}) catch {};
                return failedRun(err);
            }
            if (e == error.Io) return missingSupport(err, wasmFlags(cmd), support.failure);
            return reportFailure(out, err, cmd, &report, e);
        };
    }
    var inputs_log: ?[2][]const u8 = if (wasm_files) |files| files.inputs_log else null;
    var ir_log: ?[]const IrLogFile = if (wasm_files) |files| files.ir_log else null;
    var cpp_files: ?cpp.Output = null;
    if (cpp_result) |result| {
        cpp_files = result catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (e == error.UnsupportedFeature) {
                err.print("okcircom: error[UnsupportedFeature]: --c for {s} is not implemented yet (owner B40)\n", .{cpp_reason}) catch {};
                return failedRun(err);
            }
            if (e == error.Io) return missingSupport(err, "--c", support.failure);
            return reportFailure(out, err, cmd, &report, e);
        };
        if (cpp_inputs_log) |logs| inputs_log = logs;
        if (cpp_ir_log) |files| ir_log = files;
    }
    // Both producers copied their files out.
    const generator_start = api.phases.begin();
    observed.deinit();
    generator_state.deinit();
    generator_state = .init(allocator);
    api.phases.end("generator.free", generator_start);
    driver.files.writeChunks(out, compiled.stdout) catch {};
    driver.files.writeChunks(err, compiled.console) catch {};
    console.templateInstances(out, compiled.template_instances) catch {};

    var witness_bytes: ?[]const u8 = null;
    if (witnessed) |built| if (cmd.wtns != null) {
        const witness_node = api.progress.parent.start("witness", 0);
        defer witness_node.end();
        const elaborated = built.elaborated.value;
        var fault: witness_io.Failed = .{ .runtime = .{ .reason = .invalid_plan } };
        var witness = witness_io.generate(allocator, elaborated.witness, elaborated.circuit.signals, compiled.wire_signals, json, .{ .strict = cmd.strict_witness, .log = out }, &fault) catch |e| {
            out.flush() catch {};
            return witnessFailure(err, cmd.wtns.?, built.sources.value, fault, e);
        };
        defer witness.deinit();
        witness_bytes = try arena.dupe(u8, witness.value);
    };
    var projects: [2]?[]const u8 = .{ null, null };
    for ([_]struct { bool, Backend, []const u8 }{ .{ cmd.zig, .zig, "cannot write the Zig project into" }, .{ cmd.rust, .rust, "cannot write the Rust project into" } }, &projects) |entry, *name| {
        if (!entry[0]) continue;
        // The project's generation shows under the project's node.
        const project_node = driver.progress.root.startFmt(0, "{t} project", .{entry[1]});
        defer project_node.end();
        api.progress.parent = project_node;
        defer api.progress.parent = driver.progress.root;
        var project = generateProject(allocator, request.options, request.clock, &report, witnessed.?, std.fs.path.stem(request.entry), entry[1], null) catch |e| return reportFailure(out, err, cmd, &report, e);
        defer project.deinit();
        writeProject(io, cmd.output_dir, project.value) catch |e| {
            complainFile(err, e, entry[2], cmd.output_dir);
            return failedRun(err);
        };
        name.* = try arena.dupe(u8, project.value.directory);
    }
    const debug_start = api.phases.begin();
    const debug = debugFiles(arena, cmd, compiled, &emission) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return failedOutput(arena, err, cmd, &emission.fault, e);
    };
    api.phases.end("emit.debug", debug_start);
    const finish_start = api.phases.begin();
    if (cmd.r1cs or cmd.sym or witness_bytes != null or cmd.json or cmd.simplification_substitution or cmd.json_bin or cmd.okcircomsub) emission.finish(compiled, witness_bytes, debug) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        // As Circom, which writes its outputs one after another: those before the failed one stay, with their lines.
        const published = emission.published();
        for (published) |artifact| try writtenLine(arena, out, cmd, compiled, artifact.metadata.kind);
        // Circom's line, except where it panics instead: it unwraps `File::create` of the substitution log.
        const fault = &emission.fault;
        const log = emission.count > published.len and emission.artifacts[published.len].metadata.kind == .json_substitutions and
            (fault.name.len == 0 or std.mem.eql(u8, fault.name, emission.artifacts[published.len].metadata.path));
        if (e == error.Io and !log) console.problem(err, "Could not write the output in the given path", null) catch {};
        return failedOutput(arena, err, cmd, fault, e);
    };
    api.phases.end("emit.finish", finish_start);
    // Circom writes the substitution log during simplification, before every other output.
    for (emission.published()) |artifact| switch (artifact.metadata.kind) {
        .wtns, .constraints_bin, .okcircomsub => {},
        else => |kind| try writtenLine(arena, out, cmd, compiled, kind),
    };
    // `build_circuit` writes the `--inputs` logs into the working directory before the C and wasm folders.
    if (inputs_log) |logs| {
        for ([_][]const u8{ "log_input_signals.txt", "log_input_signals_new.txt" }, logs) |name, bytes| driver.files.writeFile(io, std.Io.Dir.cwd(), name, bytes) catch |e| {
            complainFile(err, e, "cannot write the input log", name);
            return failedRun(err);
        };
    }
    // `produce_debug_output` then replaces `ir_log/` in the working directory; a failure there fails the run.
    if (ir_log) |files| writeIrLog(io, files, &emission.fault) catch |e| return failedOutput(arena, err, cmd, &emission.fault, e);
    if (cpp_files) |files| {
        const c_folder = try cli.outputPath(arena, cmd.output_dir, try std.mem.concat(arena, u8, &.{ cmd.stem, "_cpp" }));
        // `write_c` drops its error (`map_err(|_| {})`); okcircom names it.
        const write_start = api.phases.begin();
        writeCpp(arena, io, c_folder, cmd.stem, files, &emission.fault) catch |e| return failedOutput(arena, err, cmd, &emission.fault, e);
        api.phases.end("c.write", write_start);
        cpp_node.end();
        for (files.notices) |notice| out.writeAll(notice) catch {};
        const c_file = try cli.outputPath(arena, c_folder, try cli.stemName(arena, cmd.stem, ".cpp"));
        const dat_file = try cli.outputPath(arena, c_folder, try cli.stemName(arena, cmd.stem, ".dat"));
        console.written(out, try std.fmt.allocPrint(arena, "{s} and {s}", .{ c_file, dat_file })) catch {};
        console.written(out, try std.fmt.allocPrint(arena, "{s}/{s}", .{ c_folder, cpp.supportLine(cmd.no_asm, cmd.prime) })) catch {};
    }
    if (wasm_files) |files| {
        const stem = cmd.stem;
        const js_folder = try cli.outputPath(arena, cmd.output_dir, try std.mem.concat(arena, u8, &.{ stem, "_js" }));
        // `write_wasm` drops its error too.
        const write_start = api.phases.begin();
        writeWasm(arena, io, js_folder, stem, files, &emission.fault) catch |e| return failedOutput(arena, err, cmd, &emission.fault, e);
        api.phases.end("wasm.write", write_start);
        wasm_node.end();
        if (files.wat != null) console.written(out, try cli.outputPath(arena, js_folder, try cli.stemName(arena, cmd.stem, ".wat"))) catch {};
        if (files.wasm != null) console.written(out, try cli.outputPath(arena, js_folder, try cli.stemName(arena, cmd.stem, ".wasm"))) catch {};
    }
    // Extensions, after Circom's own lines.
    if (witness_bytes != null) try writtenLine(arena, out, cmd, compiled, .wtns);
    if (cmd.json_bin) try writtenLine(arena, out, cmd, compiled, .constraints_bin);
    if (cmd.okcircomsub) try writtenLine(arena, out, cmd, compiled, .okcircomsub);
    for (projects) |project| {
        const directory = project orelse continue;
        console.written(out, try cli.outputPath(arena, cmd.output_dir, try std.mem.concat(arena, u8, &.{ directory, "/" }))) catch {};
    }
    outputs.end();
    console.okay(out) catch {};
    // On stderr, and only where the progress display may be drawn, so piped output stays Circom's.
    if (display) if (driver.progress.memory(io)) |memory| {
        out.flush() catch {};
        console.peakMemory(err, memory.peak) catch {};
    };
    return 0;
}

/// The console line for a published artifact, with the `--r1cs` summary before the `.r1cs` line.
fn writtenLine(arena: std.mem.Allocator, out: *std.Io.Writer, cmd: cli.Command, compiled: Compiled, kind: api.ArtifactKind) error{OutOfMemory}!void {
    const suffix = switch (kind) {
        .json_substitutions => substitutions_suffix,
        .r1cs => ".r1cs",
        .sym => ".sym",
        .json_constraints => constraints_suffix,
        .wtns => ".wtns",
        .constraints_bin => constraints_bin_suffix,
        .okcircomsub => okcircomsub_suffix,
    };
    const path = try cli.outputPath(arena, cmd.output_dir, try cli.stemName(arena, cmd.stem, suffix));
    if (kind == .r1cs) console.Summary.of(compiled.circuit).write(out) catch {};
    (if (kind == .json_constraints) console.constraintsWritten(out, path) else console.written(out, path)) catch {};
}

fn reportFailure(out: *std.Io.Writer, err: *std.Io.Writer, cmd: cli.Command, report: *const Report, e: api.Failure) u8 {
    driver.files.writeChunks(out, report.stdout) catch {};
    if (report.console.len > 0) {
        driver.files.writeChunks(err, report.console) catch {};
        return failedRun(err);
    }
    const location = report.location();
    err.print("okcircom: error[{t}/{s}]: {s}{s}{s}\n", .{ report.stage, report.code, if (report.message.len > 0) report.message else @errorName(e), if (location.len > 0) " at " else "", location }) catch {};
    if (location.len == 0) err.print("  --> {s}\n", .{cmd.entry}) catch {};
    return failedRun(err);
}

/// Prints a failed witness run: the reference runtime's error line when it has one (`witness_calculator.js`
/// as node prints it), then okcircom's classification. Computed values never appear.
fn witnessFailure(err: *std.Io.Writer, input_path: []const u8, sources: []const api.Source, fault: witness_io.Failed, e: api.Failure) u8 {
    if (e == error.OutOfMemory) {
        complain(err, "OutOfMemory", "out of memory", "");
        return failedRun(err);
    }
    switch (fault) {
        .input => |rejection| err.print("{f}\nokcircom: error[input/{t}]: the input JSON is rejected\n  --> {s}\n", .{ rejection, rejection.reason, input_path }) catch {},
        .runtime => |runtime| {
            const reference: []const u8 = switch (runtime.reason) {
                .assert_failed, .constraint_failed => "Error: Error: Assert Failed.\n",
                .division_by_zero => "Error: RuntimeError: divide by zero\n",
                else => "",
            };
            var buffer: [512]u8 = undefined;
            const location = if (runtime.span) |span| locate(&buffer, sources, span) else "";
            err.print("{s}okcircom: error[witness/{t}]: {s}{s}{s}\n", .{ reference, runtime.reason, faultMessage(runtime.reason), if (location.len > 0) " at " else "", location }) catch {};
            if (location.len == 0 and sources.len > 0) err.print("  --> {s}\n", .{sources[0].path}) catch {};
        },
    }
    return failedRun(err);
}

fn faultMessage(reason: witness_runtime.Reason) []const u8 {
    return switch (reason) {
        .invalid_plan => "the witness plan is invalid",
        .input_out_of_range, .input_not_main_input, .input_duplicate, .input_missing, .input_noncanonical => "the inputs do not match the witness plan",
        .uninitialized_signal => "a signal is read before it is assigned",
        .uninitialized_register, .uninitialized_local => "a variable is read before it is assigned",
        .signal_reassigned => "a signal is assigned twice",
        .signal_unassigned => "a signal is never assigned",
        .index_out_of_range => "a run-time index is out of range",
        .component_not_created => "a component is used before it is created",
        .component_recreated => "a component is created twice",
        .component_rerun => "a component runs twice",
        .input_counter => "a component input store fails the reference's sanity check",
        .assert_failed => "assert failed",
        .constraint_failed => "a === check failed",
        .division_by_zero => "integer division or remainder by zero",
        .missing_return => "a function ends without return",
        .step_limit => "the run exceeds 2^32 steps",
        .depth_limit => "the run exceeds 65536 nested frames",
        .memory_limit => "the run exceeds 2^31 bytes of storage",
        .log_failed => "cannot write log output",
    };
}

/// The no-stale-witness policy: an existing `<stem>.wtns` file or symlink in the output directory is removed
/// before the run, so a failure at any later point leaves none. A missing output directory is left to fail
/// later; a directory at that name makes the publication refuse.
fn removeStaleWitness(allocator: std.mem.Allocator, io: std.Io, command: cli.Command) !void {
    var dir = std.Io.Dir.cwd().openDir(io, command.output_dir, .{}) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return,
        else => return e,
    };
    defer dir.close(io);
    const name = try cli.stemName(allocator, command.stem, ".wtns");
    defer allocator.free(name);
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    if (stat.kind == .directory) return;
    try dir.deleteFile(io, name);
}

/// Writes the project's files under `<output_dir>/<directory>/`, replacing files of the same name.
fn writeProject(io: std.Io, output_dir: []const u8, project: witness_codegen.Project) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, output_dir, .{});
    defer dir.close(io);
    try dir.createDirPath(io, project.directory);
    var root = try dir.openDir(io, project.directory, .{});
    defer root.close(io);
    for (project.files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try root.createDirPath(io, parent);
        try driver.files.writeFile(io, root, file.path, file.bytes);
    }
}

/// The wasm flags a run names in its errors.
fn wasmFlags(cmd: cli.Command) []const u8 {
    if (cmd.wasm and cmd.wat) return "--wasm and --wat";
    return if (cmd.wasm) "--wasm" else "--wat";
}

/// Circom's support files could not be had for `flags`.
fn missingSupport(err: *std.Io.Writer, flags: []const u8, failure: wasm.support.Failure) u8 {
    const needs = if (std.mem.indexOf(u8, flags, " and ") == null) "needs" else "need";
    if (failure.override) {
        err.print("okcircom: error[MissingSupport]: {s} {s} circom 2.2.3's support files and OKCIRCOM_CIRCOM_SOURCE does not have them ({s}). Set it to a circom v2.2.3 checkout, or unset it to download them.\n", .{ flags, needs, failure.reason }) catch {};
    } else {
        err.print("okcircom: error[MissingSupport]: {s} {s} circom 2.2.3's support files and could not download them ({s}). Connect to the internet once, or set OKCIRCOM_CIRCOM_SOURCE to a circom v2.2.3 checkout.\n", .{ flags, needs, failure.reason }) catch {};
    }
    return failedRun(err);
}

fn complain(err: *std.Io.Writer, name: []const u8, message: []const u8, argument: []const u8) void {
    err.print("okcircom: error[{s}]: {s}{s}{s}\n", .{ name, message, if (argument.len > 0) ": " else "", argument }) catch {};
}

/// `complain` for a failed file operation on `path`, with the reason in words.
fn complainFile(err: *std.Io.Writer, e: anyerror, action: []const u8, path: []const u8) void {
    err.print("okcircom: error[{s}]: {s} {s}: {s}\n", .{ @errorName(e), action, path, driver.files.reason(e) }) catch {};
}

/// Names the output that failed and why, from `fault` when a file operation set it, else from `e`.
fn failedOutput(arena: std.mem.Allocator, err: *std.Io.Writer, cmd: cli.Command, fault: *const driver.files.Fault, e: anyerror) error{OutOfMemory}!u8 {
    if (!fault.isSet()) {
        complainFile(err, e, "cannot write the outputs in", cmd.output_dir);
        return failedRun(err);
    }
    const folder = if (fault.folder.len > 0) fault.folder else cmd.output_dir;
    complainFile(err, fault.err, fault.action, if (fault.name.len > 0) try cli.outputPath(arena, folder, fault.name) else folder);
    return failedRun(err);
}

/// Circom's `--json` and `--simplification_substitution` file names after the output stem.
const constraints_suffix = "_constraints.json";
const substitutions_suffix = "_substitutions.json";
/// The `--json-bin` extension's file name after the output stem.
const constraints_bin_suffix = "_constraints.bin";
/// The `--okcircomsub` extension's file name after the output stem.
const okcircomsub_suffix = ".okcircomsub";

/// The requested `--json`, `--json-bin` and `--okcircomsub` file contents, in `arena`.
const Debug = struct { constraints: ?[]const u8 = null, constraints_bin: ?[]const u8 = null, okcircomsub: ?[]const u8 = null };

fn debugFiles(arena: std.mem.Allocator, command: cli.Command, compiled: Compiled, emission: *Emission) api.Failure!Debug {
    var debug: Debug = .{};
    if (command.json) debug.constraints = (output.json.constraints(arena, compiled.circuit) catch |e| return emission.unrendered(constraints_suffix, e)).value;
    if (command.simplification_substitution) try emission.rendered();
    if (command.json_bin) debug.constraints_bin = (output.constraints_bin.constraints(arena, command.prime, .smaller, compiled.circuit) catch |e| return emission.unrendered(constraints_bin_suffix, e)).value;
    if (command.okcircomsub) {
        // Packed from the log itself, so no substitutions file is rendered for it.
        const pack_start = api.phases.begin();
        var owned = output.json.substitutionsPacked(emission.allocator, compiled.substitutions) catch |e| return emission.unrendered(okcircomsub_suffix, e);
        defer owned.deinit();
        debug.okcircomsub = try arena.dupe(u8, owned.value);
        api.phases.end("emit.okcircomsub", pack_start);
    }
    return debug;
}

/// The requested artifacts, and the witness when `--wtns` ran, staged in the existing output directory and
/// published one by one in Circom's order. `start` stages on a thread while the wasm and C producers run: the
/// lanes write each chunk of the substitutions file at its offset as they render it, while `.r1cs` and `.sym`
/// are written on a thread of their own, rendered chunk by chunk at their offsets when the compilation laid
/// them out (`Compiled.streamed`). Under `logStream` the staging and the substitutions file start during O2,
/// each batch O2 hands over written and freed by a thread of its own after the one before. `finish` writes the
/// rest and commits, and reports a failure of either step; `published` says which files are in place.
const Emission = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    command: cli.Command,
    /// `CompileOptions.threads`, which each thread writing the artifacts sets as its `api.threads`.
    threads: usize = 0,
    log: []const api.Substitution = &.{},
    /// Rendering the substitutions file failed; reported before any write failure.
    render_failure: ?api.Failure = null,
    dir: ?std.Io.Dir = null,
    directory: driver.files.Directory = undefined,
    names: [driver.files.max_artifacts][]u8 = @splat(&[_]u8{}),
    unrendered_name: []u8 = &.{},
    artifacts: [driver.files.max_artifacts]driver.Artifact = undefined,
    count: usize = 0,
    /// The first `staged` artifacts are `start`'s.
    staged: usize = 0,
    thread: ?std.Thread = null,
    failure: ?api.Failure = null,
    /// The file and the system's error behind the first failure.
    fault: driver.files.Fault = .{},
    /// The staged substitutions file while its chunks are written, and whether a write to it failed.
    substitutions: ?std.Io.File = null,
    substitutions_failed: std.atomic.Value(bool) = .init(false),
    /// Whether `take` staged the directory and the substitutions file.
    staged_early: bool = false,
    /// The thread writing the last batch `take` was handed, and how many log entries were handed; `log` holds the
    /// entries after them.
    early: ?std.Thread = null,
    handed: usize = 0,
    /// The log entries whose lines are written, and where those lines end.
    lines: usize = 0,
    lines_end: u64 = 1,
    /// The compilation's circuit and layouts, when `.r1cs` and `.sym` are streamed; this owns their elaboration.
    circuit: api.ArtifactCircuit = undefined,
    streamed: ?Streamed = null,
    committed: bool = false,
    /// The progress display's node for the outputs, set before `start`; each file written shows under it.
    progress: std.Progress.Node = .none,

    const Entry = struct { bool, api.ArtifactKind, []const u8, []const u8 };

    /// The publication order; `start` takes the first three. The substitutions file is streamed, never held.
    fn requested(command: cli.Command, compiled: Compiled, wtns: ?[]const u8, debug: Debug) [7]Entry {
        return .{
            .{ command.simplification_substitution, .json_substitutions, substitutions_suffix, "" },
            .{ command.r1cs, .r1cs, ".r1cs", compiled.r1cs },
            .{ command.sym, .sym, ".sym", compiled.sym },
            .{ debug.constraints != null, .json_constraints, constraints_suffix, debug.constraints orelse "" },
            .{ wtns != null, .wtns, ".wtns", wtns orelse "" },
            .{ debug.constraints_bin != null, .constraints_bin, constraints_bin_suffix, debug.constraints_bin orelse "" },
            .{ debug.okcircomsub != null, .okcircomsub, okcircomsub_suffix, debug.okcircomsub orelse "" },
        };
    }

    fn add(self: *Emission, entries: []const Entry) error{OutOfMemory}!void {
        for (entries) |entry| {
            const wanted, const kind, const extension, const bytes = entry;
            if (!wanted) continue;
            self.names[self.count] = try cli.stemName(self.allocator, self.command.stem, extension);
            self.artifacts[self.count] = .{ .metadata = .{ .kind = kind, .path = self.names[self.count], .byte_length = bytes.len }, .bytes = bytes };
            self.count += 1;
        }
    }

    fn start(self: *Emission, compiled: Compiled) error{OutOfMemory}!void {
        self.log = compiled.substitutions;
        self.circuit = compiled.circuit;
        self.streamed = compiled.streamed;
        // Only `.sym` reads the elaboration.
        if (!self.command.sym) self.release();
        // `take` added the substitutions file.
        try self.add(requested(self.command, compiled, null, .{})[self.count..3]);
        if (self.streamed) |layouts| for (self.artifacts[0..self.count]) |*artifact| switch (artifact.metadata.kind) {
            .r1cs => artifact.metadata.byte_length = layouts.r1cs.length,
            .sym => artifact.metadata.byte_length = layouts.sym.length,
            else => {},
        };
        if (self.dir != null) self.directory.progress = self.progress;
        if (self.count == 0) return;
        self.staged = self.count;
        // `--threads 1` writes them here, before the rest of the run.
        if (self.threads == 1) return self.work();
        self.thread = std.Thread.spawn(.{}, work, .{self}) catch blk: {
            self.work();
            break :blk null;
        };
    }

    fn work(self: *Emission) void {
        api.threads = self.threads;
        if (!self.staged_early) {
            const stage_start = api.phases.begin();
            self.stage();
            api.phases.end("emit.stage", stage_start);
            if (!self.command.simplification_substitution) return self.writeStaged();
            // The substitutions file is created first, keeping the publication order.
            self.createSubstitutions();
        }
        const writer: ?std.Thread = if (self.failure == null and self.staged > 1 and self.threads != 1) std.Thread.spawn(.{}, writeStaged, .{self}) catch null else null;
        const node = self.progress.start(self.artifacts[0].metadata.path, 0);
        const render_start = api.phases.begin();
        const length = self.streamRest();
        api.phases.end("emit.substitutions", render_start);
        if (self.substitutions) |file| {
            const sync_start = api.phases.begin();
            if (!self.substitutions_failed.load(.monotonic)) file.sync(self.io) catch |err| self.substitutionsFault(err);
            file.close(self.io);
            api.phases.end("emit.substitutions.sync", sync_start);
            self.substitutions = null;
        }
        node.end();
        if (writer) |thread| thread.join() else self.writeStaged();
        self.artifacts[0].metadata.byte_length = length catch |err| {
            self.render_failure = err;
            return;
        };
        if (self.substitutions_failed.load(.monotonic) and self.failure == null) self.failure = error.Io;
    }

    fn createSubstitutions(self: *Emission) void {
        if (self.failure != null) return;
        self.substitutions = self.directory.create(self.artifacts[0].metadata) catch |err| {
            self.failure = err;
            return;
        };
        self.put(0, "{");
    }

    /// The lines of the log entries no batch thread wrote, after theirs, then the closing line; returns the
    /// file's length.
    fn streamRest(self: *Emission) api.Failure!usize {
        self.joinEarly();
        if (self.render_failure) |err| return err;
        const end = try output.json.streamSubstitutionLines(self.allocator, self.log, self.handed, self.lines_end, self);
        self.put(end, "\n}");
        return std.math.cast(usize, end + 2) orelse error.CapacityExceeded;
    }

    fn logStream(self: *Emission) LogStream {
        return .{ .prefix = .{ .context = self, .call = take }, .stop = stopEarly };
    }

    /// Takes a batch of the O2 log on O2's thread: stages the directory and the substitutions file at the first,
    /// then writes the batch on a thread that waits for the one before, and frees it.
    fn take(context: *anyopaque, batch: o1.full.Options.Batch) void {
        const self: *Emission = @ptrCast(@alignCast(context));
        std.debug.assert(batch.first == self.handed);
        if (batch.entries.len == 0) return batch.free();
        self.handed += batch.entries.len;
        if (!self.staged_early) {
            self.add(&.{.{ true, .json_substitutions, substitutions_suffix, "" }}) catch {
                self.render_failure = error.OutOfMemory;
                return batch.free();
            };
            self.staged_early = true;
            const stage_start = api.phases.begin();
            self.stage();
            api.phases.end("emit.stage", stage_start);
            self.createSubstitutions();
        }
        if (self.substitutions == null) return batch.free();
        self.early = std.Thread.spawn(.{}, streamBatch, .{ self, self.early, batch }) catch {
            streamBatch(self, self.early, batch);
            self.early = null;
            return;
        };
    }

    /// Writes and syncs the lines of `batch` once the thread before, if any, wrote those before them, then frees it.
    fn streamBatch(self: *Emission, before: ?std.Thread, batch: o1.full.Options.Batch) void {
        api.threads = self.threads;
        defer batch.free();
        if (before) |thread| thread.join();
        if (self.render_failure != null or self.substitutions_failed.load(.monotonic)) return;
        std.debug.assert(batch.first == self.lines);
        const render_start = api.phases.begin();
        self.lines_end = output.json.streamSubstitutionLines(self.allocator, batch.entries, batch.first, self.lines_end, self) catch |err| {
            self.render_failure = err;
            return;
        };
        self.lines += batch.entries.len;
        api.phases.end("emit.substitutions.early", render_start);
        // macOS keeps the written pages until a sync, which would then flush them beside `.r1cs` and `.sym`.
        const sync_start = api.phases.begin();
        if (self.substitutions) |file| file.sync(self.io) catch |err| self.substitutionsFault(err);
        api.phases.end("emit.substitutions.early.sync", sync_start);
    }

    fn joinEarly(self: *Emission) void {
        if (self.early) |thread| thread.join();
        self.early = null;
    }

    /// Before a failed compilation frees the log: the batch threads drop their writes and are waited for.
    fn stopEarly(context: *anyopaque) void {
        const self: *Emission = @ptrCast(@alignCast(context));
        self.substitutions_failed.store(true, .monotonic);
        self.joinEarly();
    }

    fn substitutionsFault(self: *Emission, err: anyerror) void {
        self.fault.set("cannot write", "", self.artifacts[0].metadata.path, err);
        self.substitutions_failed.store(true, .monotonic);
    }

    /// Writes a rendered piece of the substitutions file, from any lane; after a failed write the rest are dropped.
    pub fn put(self: *Emission, offset: u64, bytes: []const u8) void {
        const file = self.substitutions orelse return;
        if (self.substitutions_failed.load(.monotonic)) return;
        driver.files.writePositionalAll(self.io, file, bytes, offset) catch |err| self.substitutionsFault(err);
    }

    fn stage(self: *Emission) void {
        self.dir = std.Io.Dir.cwd().openDir(self.io, self.command.output_dir, .{}) catch |err| {
            self.fault.set("cannot open the output folder", "", "", err);
            self.failure = error.Io;
            return;
        };
        self.directory = .init(self.io, self.dir.?);
        self.directory.progress = self.progress;
        self.directory.fault = &self.fault;
        driver.begin(self.directory.publication(), &.{}) catch |err| {
            self.failure = err;
        };
    }

    /// Writes `start`'s artifacts after the streamed substitutions file, then frees the elaboration.
    fn writeStaged(self: *Emission) void {
        api.threads = self.threads;
        defer self.release();
        if (self.failure != null) return;
        const first = @intFromBool(self.command.simplification_substitution);
        if (self.streamed == null) {
            driver.extend(self.directory.publication(), self.artifacts[0..first], self.artifacts[first..self.staged]) catch |err| {
                self.failure = err;
            };
            return;
        }
        // As `driver.extend`, a failure aborts the publication. The files are created in publication order, then
        // written at the same time, each from lanes of its own.
        var files: [2]Pieces = undefined;
        var count: usize = 0;
        defer for (files[0..count]) |*file| file.file.close(self.io);
        for (self.artifacts[first..self.staged]) |artifact| {
            files[count] = .{ .io = self.io, .kind = artifact.metadata.kind, .path = artifact.metadata.path, .fault = &self.fault, .file = self.directory.create(artifact.metadata) catch |err| return self.abandon(err) };
            count += 1;
        }
        const helper: ?std.Thread = if (count == 2 and self.threads != 1) std.Thread.spawn(.{}, writeStreamed, .{ self, &files[0] }) catch null else null;
        for (files[0..count], 0..) |*file, index| if (index > 0 or helper == null) self.writeStreamed(file);
        if (helper) |thread| thread.join();
        for (files[0..count]) |file| if (file.failure) |err| return self.abandon(err);
    }

    fn abandon(self: *Emission, err: api.Failure) void {
        self.directory.publication().abortFn(&self.directory);
        self.failure = err;
    }

    /// Writes the staged `.r1cs` or `.sym` chunk by chunk from the lanes, and syncs it.
    fn writeStreamed(self: *Emission, file: *Pieces) void {
        api.threads = self.threads;
        const layouts = &self.streamed.?;
        const length = if (file.kind == .r1cs) layouts.r1cs.length else layouts.sym.length;
        // In KiB written.
        file.node = self.progress.start(file.path, length >> 10);
        defer file.node.end();
        // Sized first, so the lanes write inside the file instead of each extending it. Where that fails the
        // writes say why: a full disk is only `Unexpected` here.
        file.file.setLength(self.io, length) catch {};
        const render_start = api.phases.begin();
        (switch (file.kind) {
            .r1cs => output.streamR1cs(self.allocator, self.circuit, layouts.r1cs, file),
            .sym => output.streamSymbols(self.allocator, self.circuit, layouts.names, layouts.sym, file),
            else => unreachable,
        }) catch |err| {
            self.fault.set("cannot produce", "", file.path, err);
            file.failure = err;
            return;
        };
        if (file.kind == .r1cs) api.phases.end("emit.r1cs", render_start) else api.phases.end("emit.sym", render_start);
        // The debug files read the rows' terms after this.
        if (file.kind == .r1cs and !self.command.json and !self.command.json_bin) self.releaseTerms();
        if (file.failed.load(.monotonic)) {
            file.failure = error.Io;
            return;
        }
        const sync_start = api.phases.begin();
        file.file.sync(self.io) catch |err| {
            self.fault.set("cannot write", "", file.path, err);
            file.failure = error.Io;
        };
        if (file.kind == .r1cs) api.phases.end("emit.r1cs.sync", sync_start) else api.phases.end("emit.sym.sync", sync_start);
    }

    /// A staged file written in pieces at their offsets, from any lane; after a failed write the rest are dropped.
    const Pieces = struct {
        io: std.Io,
        kind: api.ArtifactKind,
        path: []const u8,
        file: std.Io.File,
        fault: *driver.files.Fault,
        failed: std.atomic.Value(bool) = .init(false),
        failure: ?api.Failure = null,
        node: std.Progress.Node = .none,
        written: std.atomic.Value(u64) = .init(0),

        pub fn put(self: *Pieces, offset: u64, bytes: []const u8) void {
            if (self.failed.load(.monotonic)) return;
            driver.files.writePositionalAll(self.io, self.file, bytes, offset) catch |err| {
                self.fault.set("cannot write", "", self.path, err);
                self.failed.store(true, .monotonic);
            };
            if (self.node.index != .none) self.node.setCompletedItems((self.written.fetchAdd(bytes.len, .monotonic) + bytes.len) >> 10);
        }
    };

    /// Frees the elaboration a streamed `.sym` borrows its names from, once nothing writes from it.
    fn release(self: *Emission) void {
        const layouts = if (self.streamed) |*found| found else return;
        const release_start = api.phases.begin();
        if (layouts.elaborated) |*owner| {
            owner.deinit();
            api.phases.end("emit.release", release_start);
        }
        layouts.elaborated = null;
    }

    /// Frees the terms of the rows `.r1cs` is written from.
    fn releaseTerms(self: *Emission) void {
        const layouts = if (self.streamed) |*found| found else return;
        const release_start = api.phases.begin();
        if (layouts.terms) |*owner| {
            owner.deinit();
            api.phases.end("emit.release.terms", release_start);
        }
        layouts.terms = null;
    }

    fn join(self: *Emission) void {
        const join_start = api.phases.begin();
        if (self.thread) |thread| thread.join();
        if (self.thread != null) api.phases.end("emit.join", join_start);
        self.thread = null;
    }

    /// Waits for the substitutions file; fails as rendering it did.
    fn rendered(self: *Emission) api.Failure!void {
        self.join();
        if (self.render_failure) |err| return self.unrendered(substitutions_suffix, err);
    }

    /// Records that the file named by `suffix` could not be rendered.
    fn unrendered(self: *Emission, suffix: []const u8, err: api.Failure) api.Failure {
        if (err == error.OutOfMemory) return err;
        // Kept until `deinit`, as the published names are.
        self.unrendered_name = try cli.stemName(self.allocator, self.command.stem, suffix);
        self.fault.set("cannot produce", "", self.unrendered_name, err);
        return err;
    }

    fn finish(self: *Emission, compiled: Compiled, wtns: ?[]const u8, debug: Debug) api.Failure!void {
        self.join();
        if (self.failure) |err| return err;
        if (self.dir == null) self.stage();
        if (self.failure) |err| return err;
        const all = requested(self.command, compiled, wtns, debug);
        var rest: [all.len]Entry = undefined;
        var count: usize = 0;
        var skipped: usize = 0;
        for (all) |entry| {
            if (entry[0] and skipped < self.staged) {
                std.debug.assert(entry[1] == self.artifacts[skipped].metadata.kind);
                skipped += 1;
                continue;
            }
            rest[count] = entry;
            count += 1;
        }
        try self.add(rest[0..count]);
        const commit_start = api.phases.begin();
        try driver.complete(self.directory.publication(), self.artifacts[0..self.staged], self.artifacts[self.staged..self.count]);
        api.phases.end("emit.commit", commit_start);
        self.committed = true;
    }

    /// The artifacts in place, in publication order: all of them after `finish`, or those before a failed one.
    fn published(self: *const Emission) []const driver.Artifact {
        if (self.dir == null) return &.{};
        return self.artifacts[0..self.directory.published];
    }

    /// Removes what is still staged unless `finish` committed it.
    fn deinit(self: *Emission) void {
        self.join();
        self.joinEarly();
        if (self.substitutions) |file| file.close(self.io);
        self.substitutions = null;
        self.release();
        self.releaseTerms();
        if (self.dir) |dir| {
            if (!self.committed) self.directory.publication().abortFn(&self.directory);
            dir.close(self.io);
        }
        for (self.names) |name| self.allocator.free(name);
        self.allocator.free(self.unrendered_name);
    }
};

test {
    _ = cpp;
}

test "an empty program is rejected rather than compiled" {
    try std.testing.expectError(error.InvalidSource, compile(std.testing.allocator, .{ .sources = &.{}, .names = &.{}, .nodes = &.{}, .roots = &.{} }, .{}));
}

test "an observer without a clock is refused" {
    const Fake = struct {
        fn event(_: *anyopaque, _: api.Stage, _: api.StageEvent, _: u64) void {}
    };
    var context: u8 = 0;
    const options: api.CompileOptions = .{ .observer = .{ .context = &context, .eventFn = Fake.event } };
    try std.testing.expectError(error.InvalidCircuit, compileSources(std.testing.allocator, &.{}, options, null, null));
}

test "stages report begin and end in pipeline order" {
    const Recorder = struct {
        events: [32]struct { api.Stage, api.StageEvent } = undefined,
        count: usize = 0,
        ticks: u64 = 0,
        fn event(raw: *anyopaque, stage: api.Stage, kind: api.StageEvent, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.events[self.count] = .{ stage, kind };
            self.count += 1;
        }
        fn now(raw: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ticks += 1;
            return self.ticks;
        }
    };
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = "template T() { signal input a; signal output b; b <== a * a; } component main = T();" };
    var recorder: Recorder = .{};
    const options: api.CompileOptions = .{ .observer = .{ .context = &recorder, .eventFn = Recorder.event } };
    var compiled = try compileSources(std.testing.allocator, &.{src}, options, .{ .context = &recorder, .nowFn = Recorder.now }, null);
    defer compiled.deinit();
    const expected = [_]api.Stage{ .parse, .semantic, .elaborate, .o1, .numbering, .output };
    try std.testing.expectEqual(expected.len * 2, recorder.count);
    for (expected, 0..) |stage, index| {
        try std.testing.expectEqual(stage, recorder.events[2 * index][0]);
        try std.testing.expectEqual(api.StageEvent.begin, recorder.events[2 * index][1]);
        try std.testing.expectEqual(api.StageEvent.end, recorder.events[2 * index + 1][1]);
    }
    try std.testing.expectEqual(@as(u64, expected.len * 2), recorder.ticks);
}

test "failures report their stage and location" {
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "custom.circom", .bytes = "pragma custom_templates;\ntemplate custom T() { signal input a; a === 1; } component main = T();" };
    var report: Report = .{};
    try std.testing.expectError(error.InvalidSource, compileSources(std.testing.allocator, &.{src}, .{}, null, &report));
    try std.testing.expectEqual(api.Stage.semantic, report.stage);
    try std.testing.expectEqualStrings("custom_gate_constraint", report.code);
    try std.testing.expect(std.mem.startsWith(u8, report.location(), "custom.circom:2:"));
}

test "parse failures are the same with circom's checks on worker threads" {
    const valid = "template T() { signal input a; signal output b; b <== a * a; }\n";
    const rejected = "template U() { signal input a a; }\n";
    const unlexed = "function f() { return 0x; }\n";
    const cases = [_][3][]const u8{
        .{ valid, rejected, valid },
        .{ rejected, valid, rejected },
        .{ unlexed, valid, rejected },
        .{ valid, unlexed, rejected },
        .{ valid, valid, "component main = T(;\n" },
    };
    for (cases) |bytes| {
        var sources: [3]api.Source = undefined;
        for (&sources, bytes, [_][]const u8{ "a.circom", "b.circom", "c.circom" }, 0..) |*src, text, path, index| src.* = .{ .id = @fromBackingInt(@intCast(index)), .path = path, .bytes = text };
        var messages: [2][]const u8 = undefined;
        var locations: [2][]const u8 = undefined;
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        for ([_]usize{ 1, 4 }, 0..) |threads, attempt| {
            var report: Report = .{ .arena = arena_state.allocator() };
            if (compileSources(std.testing.allocator, &sources, .{ .threads = threads }, null, &report)) |compiled| {
                var owned = compiled;
                owned.deinit();
                return error.TestUnexpectedResult;
            } else |_| {}
            try std.testing.expectEqual(api.Stage.parse, report.stage);
            messages[attempt] = report.message;
            locations[attempt] = try arena_state.allocator().dupe(u8, report.location());
        }
        try std.testing.expectEqualStrings(messages[0], messages[1]);
        try std.testing.expectEqualStrings(locations[0], locations[1]);
    }
}

test "a compilation failing after O2 handed the substitution log over leaves nothing staged or published" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const output_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(output_dir);
    const command: cli.Command = .{ .entry = "main.circom", .include_dirs = &.{}, .simplification = .{ .O2 = 0 }, .prime = .bn128, .sanity_check = 0, .output_dir = output_dir, .stem = "main", .r1cs = true, .sym = true, .json = false, .simplification_substitution = true, .wasm = false, .wat = false, .c = false, .no_asm = false, .no_init = false, .verbose = false, .inspect = false, .old_heuristics = false, .irout = false, .inputs = false, .parallel = false, .wtns = null, .strict_witness = false, .zig = false, .rust = false, .json_bin = false, .okcircomsub = false };
    const log = try allocator.alloc(api.Substitution, 25_000);
    defer allocator.free(log);
    const term: api.Term = .{ .signal = @fromBackingInt(1), .coefficient = .{ .little_endian = @splat(7) } };
    for (log, 0..) |*substitution, index| substitution.* = .{ .signal = @fromBackingInt(@as(u32, @intCast(index + 2))), .value = .{ .terms = (&term)[0..1] } };
    var emission: Emission = .{ .allocator = allocator, .io = std.testing.io, .command = command };
    const stream = emission.logStream();
    stream.prefix.call(stream.prefix.context, .{ .entries = log[0..10], .first = 0 });
    stream.prefix.call(stream.prefix.context, .{ .entries = log[10..], .first = 10 });
    try std.testing.expect(emission.staged_early and emission.handed == log.len);
    var entries = tmp.dir.iterate();
    try std.testing.expect(try entries.next(std.testing.io) != null);
    // As `compileKeeping` on a failure: the writers stop before the log is freed, then the staging goes.
    stream.stop(stream.prefix.context);
    emission.deinit();
    entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(std.testing.io));
}
