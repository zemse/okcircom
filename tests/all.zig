const std = @import("std");
const core = @import("circom");
const api = @import("api");
const manifest = @import("manifest");

const modules = .{
    @import("reference"),
    @import("artifact_diff"),
    @import("field"),
    @import("source"),
    @import("lexer"),
    @import("output"),
    @import("expr"),
    @import("program"),
    @import("algebra"),
    @import("semantic"),
    @import("o1"),
    @import("witness_plan"),
    @import("elaborate"),
    @import("numbering"),
    @import("functions"),
    @import("arrays"),
    @import("sugar"),
    @import("tags"),
    @import("buses"),
    @import("language_audit"),
    @import("witness_runtime"),
    @import("witness_io"),
    @import("witness_reference"),
    @import("witness_codegen"),
    @import("wasm"),
    @import("bench"),
    @import("profile"),
    @import("foundation"),
    @import("real_corpus"),
    @import("witness_corpus"),
};

test "every lane root is registered and bootstrap stubs reject" {
    try std.testing.expectEqual(core.lanes.entries.len, modules.len);
    inline for (modules) |lane| {
        if (lane.bootstrap_stub) {
            try std.testing.expectError(error.UnsupportedFeature, lane.checkSupport());
        } else {
            try lane.checkSupport();
        }
    }
}

test "an empty program is rejected and the manifest schema stays at the API version" {
    try std.testing.expectError(error.InvalidSource, core.compile(std.testing.allocator, .{ .sources = &.{}, .names = &.{}, .nodes = &.{}, .roots = &.{} }, .{}));
    const example = try manifest.parse(std.testing.allocator, @embedFile("manifests/example-v1.json"));
    defer example.deinit();
    try std.testing.expectEqual(@as(u32, api.version), example.value.schema_version);
}

test {
    _ = @import("integration/root.zig");
    _ = @import("integration/pipeline.zig");
    _ = @import("integration/features.zig");
    _ = @import("integration/mixed.zig");
    _ = @import("integration/custom.zig");
    _ = @import("integration/witness.zig");
    _ = @import("features/arrays/witness.zig");
    _ = @import("features/functions/witness.zig");
    _ = @import("features/buses/witness.zig");
}
