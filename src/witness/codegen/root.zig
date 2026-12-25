//! B33/B34: native witness generators. `lower` turns a validated witness plan, its circuit's signal
//! table and final wire map into the backend-neutral `ir.Program`; `generateZig` and `generateRust`
//! emit it as a standalone Zig or cargo project whose binary and library compute the same `.wtns` as
//! the B23 interpreter with B25 io.
//! Generation fails closed: a request the lowering cannot represent is rejected, never approximated.
const std = @import("std");
const api = @import("api");
pub const ir = @import("ir.zig");
const lowering = @import("lower.zig");
pub const zig = @import("zig.zig");
pub const rust = @import("rust.zig");
/// The generated project's Montgomery field for BN128, okcircom's own `prime.zig`; `Field` takes any modulus.
pub const field = @import("runtime/field.zig").Active;
pub const Field = @import("runtime/field.zig").Field;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub const Request = lowering.Request;
pub const Reason = lowering.Reason;
pub const Rejection = lowering.Rejection;
pub const File = zig.File;
pub const terminates = lowering.terminates;

pub const Project = struct {
    /// The project directory name, `<name>_zig` or `<name>_rust`.
    directory: []const u8,
    /// Paths relative to the project directory, in a fixed order.
    files: []const File,
};

/// The lowered program, or `InvalidCircuit` with `rejection` set.
pub fn lower(allocator: std.mem.Allocator, request: Request, rejection: ?*Rejection) api.Failure!api.Owned(ir.Program) {
    return lowering.lower(allocator, request, rejection);
}

/// The Zig project for `request`, named after `name` (the entry file's stem). The bytes depend only on
/// the request and the name.
pub fn generateZig(allocator: std.mem.Allocator, request: Request, name: []const u8, rejection: ?*Rejection) api.Failure!api.Owned(Project) {
    var program = try lower(allocator, request, rejection);
    defer program.deinit();
    var owned = try api.Owned(Project).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const files = zig.emit(arena, program.value, name) catch return error.OutOfMemory;
    owned.value = .{ .directory = try std.mem.concat(arena, u8, &.{ try zig.executableName(arena, name), "_zig" }), .files = files };
    return owned;
}

/// The cargo project for `request`, named after `name` (the entry file's stem). The bytes depend only
/// on the request and the name.
pub fn generateRust(allocator: std.mem.Allocator, request: Request, name: []const u8, rejection: ?*Rejection) api.Failure!api.Owned(Project) {
    var program = try lower(allocator, request, rejection);
    defer program.deinit();
    var owned = try api.Owned(Project).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const files = rust.emit(arena, program.value, name) catch return error.OutOfMemory;
    owned.value = .{ .directory = try std.mem.concat(arena, u8, &.{ try rust.executableName(arena, name), "_rust" }), .files = files };
    return owned;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
    _ = @import("roll.zig");
    _ = @import("pack.zig");
    _ = @import("classes.zig");
}
