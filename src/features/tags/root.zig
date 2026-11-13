//! B20 feature lane: signal tags and tag access (docs/contracts/features-v1.md). `semantic.zig` extends the
//! type and knownness walks and `elaborate.zig` carries tag values through constraint generation, including
//! components specialized by the tag values of their inputs; both after the pinned reference.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const analysis_handler = @import("semantic.zig");
pub const elaboration_handler = @import("elaborate.zig");

// Tag API for the buses lane (B21): the reference's tag rules over one signal's or bus field's tag state.

/// A tag and its value, null when it has none; sets are sorted by tag spelling.
pub const TagValue = elaboration_handler.TagValue;
/// The tags a value carries in a frame this lane runs (null: none): the right side of a bus assignment.
pub const valueTags = elaboration_handler.valueTags;
/// One tag with its definition state, and the tag state of a signal or bus field.
pub const Tag = elaboration_handler.Tag;
pub const TagState = elaboration_handler.TagState;
/// A declared state (`environment_shortcut_add_*`), an input's with its instance's values.
pub const declareTags = elaboration_handler.declareTags;
/// An assignment of some cells carrying some tags (`perform_tag_propagation`).
pub const assignTags = elaboration_handler.assignTags;
/// The tags a read carries (`compute_propagated_tags`).
pub const carriedTags = elaboration_handler.carriedTags;
/// A tag read (`tag_not_initialized`) and a tag write (`tag_input`, `tag_assignment_in_unknown`,
/// `tag_after_init`, `non_valid_tag_assignment`, `tag_twice`).
pub const tagValue = elaboration_handler.tagValue;
pub const writeTagValue = elaboration_handler.writeTagValue;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{ .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .statement = elaboration_handler.statement, .expression = elaboration_handler.expression, .finish = elaboration_handler.finish };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
