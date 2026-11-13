//! The subset of okcircom's `api` module that the copied witness io sources (`input.zig`, `wtns.zig`) use.
const std = @import("std");

pub const field_modulus: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

pub const Failure = error{ OutOfMemory, CapacityExceeded, InvalidSource, UnsupportedFeature, InvalidCircuit, NonCanonical, DivisionByZero, Io, InvalidManifest };

pub const SignalId = enum(u32) {
    _,

    pub fn index(self: SignalId) usize {
        return @backingInt(self);
    }
};

pub const FieldElement = struct {
    little_endian: [32]u8,

    pub fn fromCanonical(bytes: [32]u8) error{NonCanonical}!FieldElement {
        if (std.mem.readInt(u256, &bytes, .little) >= field_modulus)
            return error.NonCanonical;
        return .{ .little_endian = bytes };
    }
};

pub const Signal = struct {
    id: SignalId,
    label: u64,
    name: []const u8,
    kind: enum { constant, public_output, public_input, private_input, internal },
};

pub const SignalValue = struct { signal: SignalId, value: FieldElement };

pub fn Owned(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!@This() {
            const arena = try allocator.create(std.heap.ArenaAllocator);
            arena.* = std.heap.ArenaAllocator.init(allocator);
            return .{ .arena = arena, .value = undefined };
        }

        pub fn deinit(self: *@This()) void {
            const allocator = self.arena.child_allocator;
            self.arena.deinit();
            allocator.destroy(self.arena);
            self.* = undefined;
        }
    };
}
