/// Prerequisites of every feature lane: the stages whose handler contracts it implements and their
/// value types (docs/contracts/features-v1.md).
const features = [_][]const u8{ "semantic", "elaborate", "witness_plan", "field", "algebra" };

pub const Entry = struct { name: []const u8, bucket: []const u8, source: []const u8, tests: []const u8, dependencies: []const []const u8 = &.{} };
pub const entries = [_]Entry{
    .{ .name = "reference", .bucket = "B01", .source = "tools/reference/root.zig", .tests = "tests/reference/root.zig" },
    .{ .name = "artifact_diff", .bucket = "B02", .source = "tools/artifact_diff/root.zig", .tests = "tests/artifact_diff/root.zig" },
    .{ .name = "field", .bucket = "B03", .source = "src/field/root.zig", .tests = "tests/field/root.zig" },
    .{ .name = "source", .bucket = "B05", .source = "src/front/source/root.zig", .tests = "tests/front/source/root.zig" },
    .{ .name = "lexer", .bucket = "B05", .source = "src/front/lexer/root.zig", .tests = "tests/front/lexer/root.zig", .dependencies = &.{"source"} },
    .{ .name = "output", .bucket = "B06", .source = "src/output/root.zig", .tests = "tests/output/root.zig", .dependencies = &.{ "artifact_diff", "field" } },
    .{ .name = "expr", .bucket = "B07", .source = "src/front/expr/root.zig", .tests = "tests/front/expr/root.zig", .dependencies = &.{ "source", "lexer" } },
    .{ .name = "program", .bucket = "B08", .source = "src/front/program/root.zig", .tests = "tests/front/program/root.zig", .dependencies = &.{ "source", "lexer" } },
    .{ .name = "algebra", .bucket = "B09", .source = "src/algebra/root.zig", .tests = "tests/algebra/root.zig", .dependencies = &.{"field"} },
    .{ .name = "semantic", .bucket = "B10", .source = "src/semantic/root.zig", .tests = "tests/semantic/root.zig", .dependencies = &.{ "field", "expr", "program", "source", "lexer" } },
    .{ .name = "o1", .bucket = "B11", .source = "src/o1/root.zig", .tests = "tests/o1/root.zig", .dependencies = &.{ "artifact_diff", "algebra", "field" } },
    .{ .name = "witness_plan", .bucket = "B12", .source = "src/witness/plan/root.zig", .tests = "tests/witness/plan/root.zig", .dependencies = &.{"algebra"} },
    .{ .name = "elaborate", .bucket = "B13", .source = "src/elaborate/root.zig", .tests = "tests/elaborate/root.zig", .dependencies = &.{ "semantic", "witness_plan", "field", "algebra", "o1", "artifact_diff", "output", "lexer" } },
    .{ .name = "numbering", .bucket = "B14", .source = "src/numbering/root.zig", .tests = "tests/numbering/root.zig", .dependencies = &.{ "output", "o1", "elaborate", "witness_plan", "artifact_diff" } },
    .{ .name = "functions", .bucket = "B16", .source = "src/features/functions/root.zig", .tests = "tests/features/functions/root.zig", .dependencies = &features },
    .{ .name = "arrays", .bucket = "B17", .source = "src/features/arrays/root.zig", .tests = "tests/features/arrays/root.zig", .dependencies = &features },
    .{ .name = "sugar", .bucket = "B18", .source = "src/features/sugar/root.zig", .tests = "tests/features/sugar/root.zig", .dependencies = &features },
    .{ .name = "tags", .bucket = "B20", .source = "src/features/tags/root.zig", .tests = "tests/features/tags/root.zig", .dependencies = &features },
    .{ .name = "buses", .bucket = "B21", .source = "src/features/buses/root.zig", .tests = "tests/features/buses/root.zig", .dependencies = &(features ++ .{"tags"}) },
    .{ .name = "language_audit", .bucket = "B22", .source = "tools/language_audit/root.zig", .tests = "tests/corpus/adversarial/root.zig" },
    .{ .name = "witness_runtime", .bucket = "B23", .source = "src/witness/runtime/root.zig", .tests = "tests/witness/runtime/root.zig", .dependencies = &.{ "witness_plan", "field" } },
    .{ .name = "witness_io", .bucket = "B25", .source = "src/witness/io/root.zig", .tests = "tests/witness/io/root.zig", .dependencies = &.{ "witness_runtime", "field" } },
    .{ .name = "witness_reference", .bucket = "B25", .source = "tools/witness_reference/root.zig", .tests = "tools/witness_reference/root.zig" },
    .{ .name = "witness_lower", .bucket = "B26", .source = "src/witness/lower/root.zig", .tests = "tests/witness/lower/root.zig", .dependencies = &.{ "witness_runtime", "witness_io" } },
    .{ .name = "witness_codegen", .bucket = "B33", .source = "src/witness/codegen/root.zig", .tests = "tests/witness/codegen/root.zig", .dependencies = &.{ "witness_plan", "field", "witness_runtime", "witness_io" } },
    .{ .name = "wasm", .bucket = "B39", .source = "src/wasm/root.zig", .tests = "tests/wasm/root.zig", .dependencies = &.{ "elaborate", "functions", "buses", "output" } },
    .{ .name = "bench", .bucket = "B28", .source = "tools/bench/root.zig", .tests = "tests/bench/root.zig", .dependencies = &.{ "reference", "artifact_diff" } },
    .{ .name = "profile", .bucket = "B29", .source = "tools/profile/root.zig", .tests = "tools/profile/root.zig", .dependencies = &.{"bench"} },
    .{ .name = "foundation", .bucket = "B04", .source = "tests/corpus/foundation/root.zig", .tests = "tests/corpus/foundation/root.zig", .dependencies = &.{ "reference", "artifact_diff" } },
    .{ .name = "real_corpus", .bucket = "B24", .source = "tests/corpus/real/root.zig", .tests = "tests/corpus/real/root.zig", .dependencies = &.{ "reference", "artifact_diff", "numbering" } },
    .{ .name = "witness_corpus", .bucket = "B27", .source = "tests/corpus/witness/root.zig", .tests = "tests/corpus/witness/root.zig", .dependencies = &.{ "witness_runtime", "witness_io", "numbering" } },
};
