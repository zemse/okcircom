const std = @import("std");
const builtin = @import("builtin");
const lanes = @import("src/api/lanes.zig");

/// Lanes the `circom` pipeline module imports: the core stages, then the feature lanes it dispatches to.
const pipeline = [_][]const u8{ "source", "lexer", "semantic", "elaborate", "o1", "numbering", "output", "functions", "arrays", "sugar", "tags", "buses", "witness_codegen", "witness_runtime", "witness_io", "wasm" };

/// The corpora lane tests read at run time rather than embed, by lane (see `addInputs`).
const lane_inputs = [_]struct { []const u8, []const []const u8 }{
    .{ "field", &.{"tests/corpus/primes"} },
    .{ "language_audit", &.{ "tests/corpus/adversarial/fixtures", "tests/corpus/diagnostics/cases", "tests/corpus/diagnostics/goldens.json" } },
    // The constraint-satisfaction sweep reads every `tests/{corpus,features}/*/captures`.
    .{ "witness_runtime", &.{ "tests/corpus", "tests/features" } },
    .{ "witness_io", &.{ "tests/witness/io/golden", "tests/witness/io/primes" } },
    .{ "real_corpus", &.{ "tests/corpus/real/circomlib/witness", "tests/corpus/real/projects/sources", "tests/corpus/real/projects-primes" } },
};

pub fn build(b: *std.Build) void {
    @setEvalBranchQuota(10000);
    comptime {
        if (!std.mem.eql(u8, builtin.zig_version_string, "0.17.1"))
            @compileError("Zig 0.17.1 is required; other toolchains are provisional only");
    }
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // B34 builds generated cargo projects in the lane tests and the `codegen-rust` gate.
    const cargo = b.option([]const u8, "cargo", "cargo executable for the Rust witness generator checks (default: cargo on PATH)") orelse "cargo";
    const api = b.addModule("api", .{ .root_source_file = b.path("src/api/root.zig"), .target = target, .optimize = optimize });
    const manifest = b.addModule("manifest", .{ .root_source_file = b.path("tests/manifests/root.zig"), .target = target, .optimize = optimize });
    const driver = b.addModule("driver", .{ .root_source_file = b.path("src/driver/root.zig"), .target = target, .optimize = optimize });
    driver.addImport("api", api);
    driver.addImport("manifest", manifest);
    // `--version` and `--help` name okcircom's own version, read from build.zig.zon.
    const version_options = b.addOptions();
    version_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    driver.addOptions("version_options", version_options);

    var modules: [lanes.entries.len]*std.Build.Module = undefined;
    inline for (lanes.entries, 0..) |lane, index| {
        modules[index] = b.addModule(lane.name, .{ .root_source_file = b.path(lane.source), .target = target, .optimize = optimize });
        modules[index].addImport("api", api);
        modules[index].addImport("manifest", manifest);
        modules[index].addImport("driver", driver);
    }
    // B33 embeds the witness io sources into generated projects.
    const io_sources = b.addWriteFiles();
    _ = io_sources.addCopyFile(b.path("src/witness/io/input.zig"), "input.zig");
    _ = io_sources.addCopyFile(b.path("src/witness/io/wtns.zig"), "wtns.zig");
    const io_source = b.createModule(.{ .root_source_file = io_sources.add("root.zig", "pub const input = @embedFile(\"input.zig\");\npub const wtns = @embedFile(\"wtns.zig\");\n") });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "witness_codegen")) mod.addImport("witness_io_source", io_source);
    }
    // B39 reads Circom's verbatim support files from a checkout at run time, else the cache or a download
    // (src/wasm/support.zig); none is committed.
    const root_path = b.root.joinString(b.graph.arena, "") catch @panic("OOM");
    const main_checkout = mainCheckout(b, root_path);
    const circom_source = b.option([]const u8, "circom_source", "circom 2.2.3 checkout whose wasm support files --wasm/--wat include and whose reference build gives the parser tables (default: the main checkout's tools/local/circom-v2.2.3)") orelse
        std.fs.path.join(b.graph.arena, &.{ main_checkout, "tools/local/circom-v2.2.3" }) catch @panic("OOM");
    const wasm_options = b.addOptions();
    wasm_options.addOption([]const u8, "circom_source", circom_source);
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "wasm")) mod.addOptions("wasm_options", wasm_options);
    }
    // B41c generates circom's parser tables from the same checkout's reference build (its pinned `lang.rs`) into
    // the cache: they derive from the GPL-3.0 grammar, so none is committed. Without a reference build there, the
    // lexer gets an empty table module and okcircom reports parse errors its own way (COMPATIBILITY.md).
    const no_tables = b.addWriteFiles().add("lalrpop_table.zig", "//! No reference build: circom's parser tables are absent.\n");
    const generated_parsers = generatedParsers(b, circom_source);
    const lalrpop_table = b.createModule(.{ .root_source_file = if (generated_parsers.len == 0) no_tables else blk: {
        const lalrpop_tables = b.addExecutable(.{ .name = "lalrpop-tables", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/reference/lalrpop_tables.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }) });
        const generate_tables = b.addRunArtifact(lalrpop_tables);
        generate_tables.addArg(circom_source);
        for (generated_parsers) |path| generate_tables.addFileInput(.{ .cwd_relative = path });
        break :blk generate_tables.addOutputFileArg("lalrpop_table.zig");
    } });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "lexer")) mod.addImport("lalrpop_table", lalrpop_table);
    }
    const core = b.addModule("circom", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    core.addImport("api", api);
    core.addImport("manifest", manifest);
    core.addImport("driver", driver);
    for (lanes.entries, modules) |lane, mod| {
        for (pipeline) |stage| {
            if (std.mem.eql(u8, stage, lane.name)) core.addImport(lane.name, mod);
        }
    }
    const exe = b.addExecutable(.{ .name = "okcircom", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "circom", .module = core }},
    }) });
    const main_options = b.addOptions();
    main_options.addOption(usize, "alloc_trace_frames", b.option(usize, "alloc_trace_frames", "stack frames a Debug okcircom records per allocation for its leak reports (default 0: leaks are reported without traces)") orelse 0);
    exe.root_module.addOptions("main_options", main_options);
    b.installArtifact(exe);

    const unit = b.step("unit", "Run core and all registered lane unit tests");
    const integration = b.step("integration", "Run pipeline, CLI and golden integration tests (no oracle required)");
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(unit);
    test_step.dependOn(integration);
    for ([_]*std.Build.Module{ api, manifest, driver, core }) |mod| {
        const tests = b.addTest(.{ .root_module = mod });
        unit.dependOn(&b.addRunArtifact(tests).step);
    }
    // Writes over 2 GiB to a temp file, so it stays out of `test`.
    const big_write = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/big_write/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "driver", .module = driver }},
    }) });
    b.step("big-write", "Write files over 2 GiB through the driver's file writers (needs 2 GiB of memory and 4 GiB of disk)").dependOn(&b.addRunArtifact(big_write).step);
    // One module, so the integration binaries and the lane tests that run cases on threads share one copy.
    const parallel = b.createModule(.{ .root_source_file = b.path("tests/integration/parallel.zig"), .target = target, .optimize = optimize });
    unit.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = parallel })).step);
    const all = b.createModule(.{ .root_source_file = b.path("tests/all.zig"), .target = target, .optimize = optimize });
    all.addImport("api", api);
    all.addImport("parallel", parallel);
    all.addImport("circom", core);
    all.addImport("manifest", manifest);
    const build_options = b.addOptions();
    build_options.addOptionPath("okcircom", exe.getEmittedBin());
    // B27 samples circomlib witnesses through the CLI when the clone exists; the test skips otherwise.
    const circomlib_clone = b.option([]const u8, "circomlib", "circomlib clone the circomlib, witness, codegen and B27 gates read (default: the main checkout's tools/local/circomlib)") orelse
        std.fs.path.join(b.graph.arena, &.{ main_checkout, "tools/local/circomlib" }) catch @panic("OOM");
    build_options.addOption([]const u8, "circomlib", circomlib_clone);
    // Without them okcircom's own parser reports, so the diagnostics goldens cannot match (B52).
    build_options.addOption(bool, "parser_tables", generated_parsers.len != 0);
    build_options.addOption([]const u8, "circom_source", circom_source);
    all.addOptions("build_options", build_options);
    inline for (lanes.entries, 0..) |lane, index| {
        const mod = modules[index];
        const tests = b.createModule(.{ .root_source_file = b.path(lane.tests), .target = target, .optimize = optimize });
        tests.addImport("lane", mod);
        tests.addImport("api", api);
        // Test adapters: lane tests may drive the whole pipeline with their own handlers.
        tests.addImport("circom", core);
        tests.addImport("manifest", manifest);
        tests.addImport("driver", driver);
        tests.addImport("parallel", parallel);
        if (comptime std.mem.eql(u8, lane.name, "language_audit")) mod.addImport("parallel", parallel);
        for (lane.dependencies) |dependency| {
            inline for (lanes.entries, 0..) |candidate, candidate_index| {
                if (std.mem.eql(u8, dependency, candidate.name)) {
                    mod.addImport(dependency, modules[candidate_index]);
                    tests.addImport(dependency, modules[candidate_index]);
                }
            }
        }
        if (comptime std.mem.eql(u8, lane.name, "lexer")) {
            const options = b.addOptions();
            options.addOption([]const u8, "circom_source", circom_source);
            tests.addOptions("parser_options", options);
        }
        if (comptime std.mem.eql(u8, lane.name, "witness_codegen")) {
            const options = b.addOptions();
            options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
            options.addOption([]const u8, "cargo_exe", cargo);
            tests.addOptions("codegen_options", options);
        }
        const step = b.step("test-" ++ lane.name, "Run " ++ lane.name ++ " unit tests");
        for ([_]*std.Build.Module{ mod, tests }) |test_mod| {
            const artifact = b.addTest(.{ .root_module = test_mod });
            const run = b.addRunArtifact(artifact);
            if (test_mod == tests) for (lane_inputs) |entry| {
                if (std.mem.eql(u8, entry[0], lane.name)) for (entry[1]) |path| addInputs(b, run, root_path, path);
            };
            step.dependOn(&run.step);
            unit.dependOn(&run.step);
        }
        all.addImport(lane.name, mod);
    }
    // The goldens these tests read at run time are no compile inputs: as file inputs of the run step, a changed
    // one reruns them.
    const run_all = b.addRunArtifact(b.addTest(.{ .root_module = all }));
    for ([_][]const u8{
        "tests/corpus/diagnostics/cases",
        "tests/corpus/primes/diagnostics/cases",
        "tests/corpus/json/primes",
        "tests/corpus/o2/primes",
        "tests/corpus/o2/variants/primes",
        "tests/corpus/foundation/captures",
        "tests/corpus/mixed/captures",
        "tests/corpus/adversarial/captures",
        "tests/corpus/custom/captures",
        "tests/features/arrays/captures",
        "tests/features/buses/captures",
        "tests/features/functions/captures",
        "tests/features/sugar/captures",
        "tests/features/tags/captures",
        "tests/witness/io/golden",
        "tests/corpus/real/circomlib/captures",
        "tests/corpus/real/circomlib/fixtures",
        "tests/corpus/real/circomlib/witness",
        "tests/corpus/real/o2.json",
    }) |path| addInputs(b, run_all, root_path, path);
    // The circomlib witness sample includes the clone's circuits, so an edited clone reruns it too.
    const clone_circuits = std.fs.path.join(b.graph.arena, &.{ circomlib_clone, "circuits" }) catch @panic("OOM");
    if (dependOnDirectory(b, clone_circuits)) {
        addInputs(b, run_all, "", clone_circuits);
    } else if (!dependOnDirectory(b, circomlib_clone)) {
        if (std.fs.path.dirname(circomlib_clone)) |parent| _ = dependOnDirectory(b, parent);
    }
    integration.dependOn(&run_all.step);
    // The console goldens run on their own test binary, beside `all.zig` rather than after it.
    const console = b.createModule(.{ .root_source_file = b.path("tests/console.zig"), .target = target, .optimize = optimize });
    console.addImport("circom", core);
    console.addImport("manifest", manifest);
    console.addImport("parallel", parallel);
    console.addOptions("build_options", build_options);
    const console_tests = b.addTest(.{ .root_module = console });
    const run_console = b.addRunArtifact(console_tests);
    for ([_][]const u8{
        "tests/corpus/foundation/captures",
        "tests/corpus/mixed/captures",
        "tests/corpus/adversarial/captures",
        "tests/corpus/custom/captures",
    }) |path| addInputs(b, run_console, root_path, path);
    integration.dependOn(&run_console.step);
    // A passing run step that writes to stderr gets a stray `failed command:` line, so the console tests leave
    // their totals beside the test binary and this step prints them to stdout, also when the run is cached.
    const console_totals = b.addSystemCommand(&.{"cat"});
    for ([_][]const u8{ "console-cli.txt", "console-corpus.txt" }) |name| console_totals.addFileArg(console_tests.getEmittedBinDirectory().path(b, name));
    console_totals.stdio = .inherit;
    console_totals.step.dependOn(&run_console.step);
    integration.dependOn(&console_totals.step);
    // Compiles a 6000-component circuit 15 times per flag set, so it stays out of `test`.
    const threads = b.createModule(.{ .root_source_file = b.path("tests/integration/threads.zig"), .target = target, .optimize = optimize });
    threads.addOptions("build_options", build_options);
    b.step("threads", "Check that every --threads count writes the same artifacts and console lines as a run without it").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = threads })).step);
    // The parser check alone over the empty table module, so a build without a reference build keeps compiling.
    const standalone_parser = b.createModule(.{ .root_source_file = b.path("src/front/lexer/lalrpop.zig"), .target = target, .optimize = optimize });
    standalone_parser.addImport("api", api);
    standalone_parser.addImport("lalrpop_table", b.createModule(.{ .root_source_file = no_tables }));
    unit.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = standalone_parser })).step);

    // B22 differential runner: needs the reference binary (`--reference` or CIRCOM), so it stays out of `test`.
    const differential = b.addExecutable(.{ .name = "differential", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/generator/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    inline for (lanes.entries, 0..) |lane, index| {
        if (comptime std.mem.eql(u8, lane.name, "language_audit") or std.mem.eql(u8, lane.name, "reference"))
            differential.root_module.addImport(lane.name, modules[index]);
    }
    // Without parser tables okcircom gives its own parse errors, so the malformed share cannot match (B52).
    const differential_options = b.addOptions();
    differential_options.addOption(bool, "parser_tables", generated_parsers.len != 0);
    differential_options.addOption([]const u8, "circom_source", circom_source);
    differential.root_module.addOptions("differential_options", differential_options);
    const run_differential = b.addRunArtifact(differential);
    run_differential.addFileArg(exe.getEmittedBin());
    run_differential.addPassthruArgs();
    b.step("differential", "Compare okcircom with the reference on generated programs (needs --reference or CIRCOM)").dependOn(&run_differential.step);
    // The runner's own helpers (codegen input JSON, failed lines) need no reference.
    unit.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = differential.root_module })).step);

    // B24 circomlib gate: needs the ignored circomlib clone, so it stays out of `test`.
    const circomlib = b.addExecutable(.{ .name = "circomlib", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/real/gate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "manifest", .module = manifest }},
    }) });
    inline for (lanes.entries, 0..) |lane, index| {
        if (comptime std.mem.eql(u8, lane.name, "reference")) circomlib.root_module.addImport(lane.name, modules[index]);
    }
    const run_circomlib = b.addRunArtifact(circomlib);
    run_circomlib.addFileArg(exe.getEmittedBin());
    run_circomlib.addDirectoryArg(b.path("tests/corpus/real"));
    run_circomlib.addArg(circomlib_clone);
    run_circomlib.addPassthruArgs();
    b.step("circomlib", "Compare okcircom with the captured reference on circomlib wrappers and the real-world corpora (needs the main checkout's tools/local/circomlib and tools/local/real-src clones, see tools/README.md)").dependOn(&run_circomlib.step);
    // C1: the real-world corpora runs the wasm and cpp-witness gates share with the circomlib gate.
    const real_projects = b.createModule(.{ .root_source_file = b.path("tests/corpus/real/projects.zig"), .target = target, .optimize = optimize });
    inline for (lanes.entries, 0..) |lane, index| {
        if (comptime std.mem.eql(u8, lane.name, "reference")) real_projects.addImport(lane.name, modules[index]);
    }

    // B39 wasm gate: needs Circom's support files (`circom_source`) and, for circomlib, the clone.
    const wasm_gate = b.addExecutable(.{ .name = "wasm-gate", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/wasm/gate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "projects", .module = real_projects }},
    }) });
    const run_wasm = b.addRunArtifact(wasm_gate);
    run_wasm.addFileArg(exe.getEmittedBin());
    run_wasm.addArg(b.root.joinString(b.graph.arena, "") catch @panic("OOM"));
    run_wasm.addArg(circomlib_clone);
    run_wasm.addArg(std.fs.path.join(b.graph.arena, &.{ root_path, ".zig-cache/wasm-gate" }) catch @panic("OOM"));
    run_wasm.has_side_effects = true;
    run_wasm.addPassthruArgs();
    b.step("wasm", "Compare okcircom's --wasm/--wat output with the captured reference (needs circom_source; circomlib and real-world corpora cases need the clones)").dependOn(&run_wasm.step);
    const wasm_witness = b.addExecutable(.{ .name = "wasm-witness", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/wasm/witness.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_wasm_witness = b.addRunArtifact(wasm_witness);
    run_wasm_witness.addFileArg(exe.getEmittedBin());
    run_wasm_witness.addArg(b.root.joinString(b.graph.arena, "") catch @panic("OOM"));
    run_wasm_witness.addArg(circomlib_clone);
    run_wasm_witness.addArg(b.option([]const u8, "node", "node binary the wasm-witness gate runs generate_witness.js with (default: node on PATH)") orelse "node");
    run_wasm_witness.addArg(std.fs.path.join(b.graph.arena, &.{ root_path, ".zig-cache/wasm-witness" }) catch @panic("OOM"));
    run_wasm_witness.has_side_effects = true;
    run_wasm_witness.addPassthruArgs();
    b.step("wasm-witness", "Run okcircom's --wasm output under node on the witness corpora and compare the .wtns with the reference's").dependOn(&run_wasm_witness.step);

    // B40 C++ gate: needs Circom's C support files (`circom_source`) and, for circomlib, the clone.
    const cpp_gate = b.addExecutable(.{ .name = "cpp-gate", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/cpp/gate.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_cpp = b.addRunArtifact(cpp_gate);
    run_cpp.addFileArg(exe.getEmittedBin());
    run_cpp.addArg(b.root.joinString(b.graph.arena, "") catch @panic("OOM"));
    run_cpp.addArg(circomlib_clone);
    run_cpp.addArg(std.fs.path.join(b.graph.arena, &.{ root_path, ".zig-cache/cpp-gate" }) catch @panic("OOM"));
    run_cpp.has_side_effects = true;
    run_cpp.addPassthruArgs();
    b.step("cpp", "Compare okcircom's --c output with the captured reference (needs circom_source; circomlib cases need the clone)").dependOn(&run_cpp.step);
    // B40a: builds the --c --no_asm output natively, with nlohmann/json and GMP under `cpp_prefix`.
    const cpp_witness = b.addExecutable(.{ .name = "cpp-witness", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/cpp/witness.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "projects", .module = real_projects }},
    }) });
    const run_cpp_witness = b.addRunArtifact(cpp_witness);
    run_cpp_witness.addFileArg(exe.getEmittedBin());
    run_cpp_witness.addArg(b.root.joinString(b.graph.arena, "") catch @panic("OOM"));
    run_cpp_witness.addArg(circomlib_clone);
    run_cpp_witness.addArg(b.option([]const u8, "make", "make the cpp-witness gate runs the generated Makefile with (default: make on PATH)") orelse "make");
    run_cpp_witness.addArg(b.option([]const u8, "cxx", "C++ compiler the cpp-witness gate builds the generated code with (default: c++ on PATH)") orelse "c++");
    run_cpp_witness.addArg(b.option([]const u8, "cpp_prefix", "prefix whose include/ holds nlohmann/json.hpp and gmp.h and whose lib/ holds GMP, for the cpp-witness gate (default /opt/homebrew)") orelse "/opt/homebrew");
    run_cpp_witness.addArg(std.fs.path.join(b.graph.arena, &.{ root_path, ".zig-cache/cpp-witness" }) catch @panic("OOM"));
    run_cpp_witness.has_side_effects = true;
    run_cpp_witness.addPassthruArgs();
    b.step("cpp-witness", "Build okcircom's --c --no_asm output, run it on the witness corpora and the real-world corpora inputs and compare the .wtns with the reference's").dependOn(&run_cpp_witness.step);

    // B26a circomlib witness gate: the same clone, okcircom's witness interpreter in process, no node.
    const circomlib_witness = b.addExecutable(.{ .name = "circomlib-witness", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/corpus/real/witness_gate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "api", .module = api }, .{ .name = "circom", .module = core }, .{ .name = "manifest", .module = manifest } },
    }) });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "witness_io") or std.mem.eql(u8, lane.name, "reference")) circomlib_witness.root_module.addImport(lane.name, mod);
    }
    const run_circomlib_witness = b.addRunArtifact(circomlib_witness);
    run_circomlib_witness.addDirectoryArg(b.path("tests/corpus/real"));
    run_circomlib_witness.addArg(circomlib_clone);
    run_circomlib_witness.addPassthruArgs();
    b.step("circomlib-witness", "Compare okcircom witnesses with the reference's on circomlib wrappers (needs the main checkout's tools/local/circomlib clone)").dependOn(&run_circomlib_witness.step);

    // B33 Zig backend gate: builds every generated project with this zig, so it stays out of `test`.
    const codegen_gate = b.addExecutable(.{ .name = "codegen-zig", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/witness/codegen/gate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "api", .module = api }, .{ .name = "manifest", .module = manifest }, .{ .name = "circom", .module = core } },
    }) });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "witness_codegen")) codegen_gate.root_module.addImport("lane", mod);
        if (std.mem.eql(u8, lane.name, "witness_io") or std.mem.eql(u8, lane.name, "witness_runtime")) codegen_gate.root_module.addImport(lane.name, mod);
    }
    const run_codegen_gate = b.addRunArtifact(codegen_gate);
    run_codegen_gate.addArg("zig");
    run_codegen_gate.addArg(b.graph.zig_exe);
    run_codegen_gate.addFileArg(exe.getEmittedBin());
    run_codegen_gate.addArg(b.root.joinString(b.graph.arena, ".") catch @panic("OOM"));
    run_codegen_gate.addPassthruArgs();
    b.step("codegen-zig", "Build every generated Zig witness generator and compare its witnesses with the interpreter's").dependOn(&run_codegen_gate.step);
    // B34: the same gate over generated cargo projects, built and linted with `cargo`.
    const run_codegen_rust = b.addRunArtifact(codegen_gate);
    run_codegen_rust.addArg("rust");
    run_codegen_rust.addArg(cargo);
    run_codegen_rust.addFileArg(exe.getEmittedBin());
    run_codegen_rust.addArg(b.root.joinString(b.graph.arena, ".") catch @panic("OOM"));
    run_codegen_rust.addPassthruArgs();
    b.step("codegen-rust", "Build and lint every generated Rust witness generator and compare its witnesses with the interpreter's").dependOn(&run_codegen_rust.step);
    // B33a: both backends over the B26a circomlib witness goldens; needs the circomlib clone.
    const codegen_circomlib = b.addExecutable(.{ .name = "codegen-circomlib", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/witness/codegen/circomlib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "api", .module = api }, .{ .name = "manifest", .module = manifest }, .{ .name = "circom", .module = core } },
    }) });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "witness_codegen")) codegen_circomlib.root_module.addImport("lane", mod);
        if (std.mem.eql(u8, lane.name, "witness_io") or std.mem.eql(u8, lane.name, "witness_runtime") or std.mem.eql(u8, lane.name, "source")) codegen_circomlib.root_module.addImport(lane.name, mod);
    }
    const run_codegen_circomlib = b.addRunArtifact(codegen_circomlib);
    run_codegen_circomlib.addArg(b.graph.zig_exe);
    run_codegen_circomlib.addArg(cargo);
    run_codegen_circomlib.addDirectoryArg(b.path("tests/corpus/real"));
    run_codegen_circomlib.addArg(circomlib_clone);
    run_codegen_circomlib.addPassthruArgs();
    b.step("codegen-circomlib", "Build the generated Zig and Rust witness generators of the circomlib wrappers and compare them with the interpreter and the reference (needs the main checkout's tools/local/circomlib clone)").dependOn(&run_codegen_circomlib.step);
    const codegen_bench = b.addExecutable(.{ .name = "codegen-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/witness/codegen/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "api", .module = api }, .{ .name = "circom", .module = core } },
    }) });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "source") or std.mem.eql(u8, lane.name, "witness_io")) codegen_bench.root_module.addImport(lane.name, mod);
    }
    const run_codegen_bench = b.addRunArtifact(codegen_bench);
    run_codegen_bench.addPassthruArgs();
    b.step("codegen-bench", "Time the witness interpreter on one circuit and input (see reports/witness-codegen)").dependOn(&run_codegen_bench.step);

    // Profiling probes (reports/bench/headroom.md): in-process stage timers and machine intrinsics.
    const probes_step = b.step("profile-probes", "Build the stage, pipeline and intrinsics probes of tools/profile (reports/bench/headroom.md)");
    for ([_][]const u8{ "stage-probe", "pipeline-probe", "intrinsics-probe" }, [_][]const u8{ "tools/profile/stages.zig", "tools/profile/pipeline.zig", "tools/profile/intrinsics.zig" }) |name, path| {
        const probe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "circom", .module = core }},
        }) });
        for (lanes.entries, modules) |lane, mod| {
            if (std.mem.eql(u8, lane.name, "output") or std.mem.eql(u8, lane.name, "source") or std.mem.eql(u8, lane.name, "field")) probe.root_module.addImport(lane.name, mod);
        }
        probes_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    }

    // `--json-bin` reader (docs/design/constraints-bin-v1.md) and its round-trip gate over the `--json` goldens.
    const constraints_bin = b.addExecutable(.{ .name = "constraints-bin", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/constraints_bin/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const constraints_bin_gate = b.addExecutable(.{ .name = "constraints-bin-gate", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/constraints_bin/gate.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "output")) {
            constraints_bin.root_module.addImport(lane.name, mod);
            constraints_bin_gate.root_module.addImport(lane.name, mod);
        }
        if (std.mem.eql(u8, lane.name, "reference")) constraints_bin_gate.root_module.addImport(lane.name, mod);
    }
    const run_constraints_bin = b.addRunArtifact(constraints_bin);
    run_constraints_bin.addPassthruArgs();
    b.step("constraints-bin", "Read a --json-bin file: dump FILE.bin prints its --json text, info FILE.bin its counts, check FILE.bin FILE.json compares").dependOn(&run_constraints_bin.step);
    const run_constraints_bin_gate = b.addRunArtifact(constraints_bin_gate);
    run_constraints_bin_gate.addFileArg(exe.getEmittedBin());
    run_constraints_bin_gate.addArg(b.root.joinString(b.graph.arena, "") catch @panic("OOM"));
    run_constraints_bin_gate.addArg(circomlib_clone);
    run_constraints_bin_gate.has_side_effects = true;
    run_constraints_bin_gate.addPassthruArgs();
    b.step("constraints-bin-gate", "Check that every --json golden case's --json-bin file reads back as the --json file of the same run (circomlib cases need the clone)").dependOn(&run_constraints_bin_gate.step);

    // B28 benchmark runner: times the pinned reference against this okcircom, so it stays out of `test`.
    const bench_options = b.addOptions();
    bench_options.addOptionPath("okcircom", exe.getEmittedBin());
    bench_options.addOption([]const u8, "optimize", @tagName(optimize));
    bench_options.addOption([]const u8, "root", b.root.joinString(b.graph.arena, ".") catch @panic("OOM"));
    bench_options.addOption([]const u8, "circomlib", circomlib_clone);
    bench_options.addOption([]const u8, "zig", b.graph.zig_exe);
    const bench = b.addExecutable(.{ .name = "okcircom-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "manifest", .module = manifest }},
    }) });
    bench.root_module.addOptions("bench_options", bench_options);
    for (lanes.entries, modules) |lane, mod| {
        if (std.mem.eql(u8, lane.name, "bench") or std.mem.eql(u8, lane.name, "reference")) bench.root_module.addImport(lane.name, mod);
    }
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Time the pinned reference against okcircom (docs/bench-protocol.md; build with -Doptimize=ReleaseFast)");
    bench_step.dependOn(&b.addInstallArtifact(bench, .{}).step);
    bench_step.dependOn(&run_bench.step);

    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("tests"), b.path("tools/reference"), b.path("tools/artifact_diff"), b.path("tools/language_audit"), b.path("tools/generator"), b.path("tools/witness_reference"), b.path("tools/bench"), b.path("tools/profile"), b.path("tools/constraints_bin") }, .check = true });
    b.step("fmt", "Check Zig formatting").dependOn(&fmt.step);
}

/// Makes `run` rerun when the file at `path` (relative to the build root `root`, or absolute), or any file under
/// it, changes, and the configure phase rerun when a file under it is added or removed.
fn addInputs(b: *std.Build, run: *std.Build.Step.Run, root: []const u8, path: []const u8) void {
    const io = b.graph.io;
    const full = std.fs.path.join(b.graph.arena, &.{ root, path }) catch @panic("OOM");
    var dir = std.Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return run.addFileInput(inputPath(b, path)),
        else => std.debug.panic("cannot open the test input {s}: {t}", .{ full, err }),
    };
    defer dir.close(io);
    b.dependOnDirectoryContents(inputPath(b, path));
    var walker = dir.walk(b.graph.arena) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(io) catch |err| std.debug.panic("cannot list the test input {s}: {t}", .{ full, err })) |entry| {
        const sub_path = b.pathJoin(&.{ path, entry.path });
        switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(inputPath(b, sub_path)),
            .file => run.addFileInput(inputPath(b, sub_path)),
            else => {},
        }
    }
}

/// `path` under the build root, or as given when absolute (an external clone).
fn inputPath(b: *std.Build, path: []const u8) std.Build.LazyPath {
    return if (std.fs.path.isAbsolute(path)) .{ .cwd_relative = path } else b.path(path);
}

/// The checkout that holds `tools/local`: for a linked git worktree anywhere (`.git` is a file naming
/// `<main>/.git/worktrees/<name>`), its main checkout; else the part before `/.claude/worktrees/`, or `root_path`.
fn mainCheckout(b: *std.Build, root_path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, root_path, "/");
    const dot_git = std.fs.path.join(b.graph.arena, &.{ trimmed, ".git" }) catch @panic("OOM");
    if (std.Io.Dir.cwd().readFileAlloc(b.graph.io, dot_git, b.graph.arena, .limited(4096))) |text| {
        const gitdir = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.startsWith(u8, gitdir, "gitdir: /")) {
            if (std.mem.lastIndexOf(u8, gitdir, "/.git/worktrees/")) |at| return gitdir["gitdir: ".len..at];
        }
    } else |_| {}
    return if (std.mem.indexOf(u8, trimmed, "/.claude/worktrees/")) |at| trimmed[0..at] else trimmed;
}

/// The `lang.rs` files under `source`'s reference build that tools/reference/lalrpop_tables.zig chooses from.
/// Every directory listed or looked into is a configure dependency, so the cached configuration is redone when
/// the reference build appears, disappears or gains or loses a parser.
fn generatedParsers(b: *std.Build, source: []const u8) []const []const u8 {
    const io = b.graph.io;
    if (!dependOnDirectory(b, source)) {
        if (std.fs.path.dirname(source)) |parent| _ = dependOnDirectory(b, parent);
        return &.{};
    }
    var builds: []const u8 = source;
    for ([_][]const u8{ "target", "release", "build" }) |name| {
        builds = std.fs.path.join(b.graph.arena, &.{ builds, name }) catch @panic("OOM");
        if (!dependOnDirectory(b, builds)) return &.{};
    }
    var dir = std.Io.Dir.cwd().openDir(io, builds, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "parser-")) continue;
        const parser = std.fs.path.join(b.graph.arena, &.{ builds, entry.name }) catch @panic("OOM");
        if (!dependOnDirectory(b, parser)) continue;
        const out = std.fs.path.join(b.graph.arena, &.{ parser, "out" }) catch @panic("OOM");
        if (!dependOnDirectory(b, out)) continue;
        const path = std.fs.path.join(b.graph.arena, &.{ out, "lang.rs" }) catch @panic("OOM");
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        found.append(b.graph.arena, path) catch @panic("OOM");
    }
    return found.items;
}

/// Whether `path` is a directory, recording its entries as a configure dependency when it is (Zig only tracks paths
/// that exist, so a missing one is caught by its parent's entries).
fn dependOnDirectory(b: *std.Build, path: []const u8) bool {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    b.dependOnDirectoryContents(.{ .cwd_relative = path });
    return true;
}
