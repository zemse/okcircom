//! B20 feature lane: signal tags and tag access (docs/contracts/features-v1.md). `semantic.zig` extends the
//! type and knownness walks and `elaborate.zig` carries tag values through constraint generation, including
//! components specialized by the tag values of their inputs; both after the pinned reference.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const elaborate = @import("elaborate");

pub const analysis_handler = @import("semantic.zig");
pub const elaboration_handler = @import("elaborate.zig");
/// What the reference panics on after `template instances`: tag reads and `_` in called functions.
pub const panics = @import("panics.zig");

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

// Bus tags (B21c): `TagWire` values, `BusTagInfo` states kept per frame, and bus inputs of components
// waiting for tagged inputs.

/// The tags a value carries, a bus value's fields' included.
pub const TagWire = elaboration_handler.TagWire;
pub const WireField = elaboration_handler.WireField;
pub const wireField = elaboration_handler.wireField;
/// The tag state of a bus or bus field (`BusTagInfo`).
pub const BusTags = elaboration_handler.BusTags;
pub const FieldTags = elaboration_handler.FieldTags;
pub const fieldTags = elaboration_handler.fieldTags;
/// `environment_shortcut_add_bus_*` with `collect_info_tags`, and `generate_tags_data` for an input.
pub const declareBus = elaboration_handler.declareBus;
pub const busFromWire = elaboration_handler.busFromWire;
/// `compute_propagated_tags_bus` and `perform_tag_propagation_bus`.
pub const carriedWire = elaboration_handler.carriedWire;
pub const propagateBus = elaboration_handler.propagateBus;
/// The states of a frame this lane runs, the wires its instance's inputs received and the tags of values.
pub const tracked = elaboration_handler.tracked;
pub const busTags = elaboration_handler.busTags;
pub const putBusTags = elaboration_handler.putBusTags;
pub const inputWire = elaboration_handler.inputWire;
pub const valueWire = elaboration_handler.valueWire;
/// Components: bus wires of waiting cells, deferred bus input stores, input checks and wire tags.
pub const Pending = elaboration_handler.Pending;
pub const Deferred = elaboration_handler.Deferred;
pub const busMember = elaboration_handler.busMember;
pub const waitingCell = elaboration_handler.waitingCell;
pub const deferBusInput = elaboration_handler.deferBusInput;
pub const deferMisplaced = elaboration_handler.deferMisplaced;
pub const checkBusInput = elaboration_handler.checkBusInput;
pub const componentWire = elaboration_handler.componentWire;
pub const missingTags = elaboration_handler.missingTags;
pub const armTag = elaboration_handler.armTag;
pub const armRead = elaboration_handler.armRead;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Handlers the core pipeline registers for this lane (`circom.registered_features`).
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{ .phase = analysis_handler.phase, .node = analysis_handler.node };
pub const elaboration: elaborate.Handler = .{ .statement = elaboration_handler.statement, .expression = elaboration_handler.expression, .finish = elaboration_handler.finish };

test "lane root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
