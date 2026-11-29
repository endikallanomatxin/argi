//! Pending initialization evidence at a verified initialized-prefix boundary.
const std = @import("std");

/// Coordinates are assigned by the analysis. The boundary denotes a
/// snapshot of the old end, not a fresh load of the length field.
pub fn Publication(comptime Domain: type, comptime Boundary: type) type {
    return struct {
        const Self = @This();
        const Witness = struct { domain: Domain, boundary: Boundary };

        pending: ?Witness = null,

        /// Call after a successful ownership transfer at the exact end of
        /// this domain. Earlier evidence may be forgotten conservatively.
        pub fn initialized(self: *Self, domain: Domain, boundary: Boundary) void {
            self.pending = .{ .domain = domain, .boundary = boundary };
        }

        /// Call after proving that the new length is the old end plus one.
        /// A witness can justify only one publication.
        pub fn publish(self: *Self, domain: Domain, boundary: Boundary) bool {
            if (!std.meta.eql(self.pending orelse return false, Witness{ .domain = domain, .boundary = boundary })) return false;
            self.pending = null;
            return true;
        }

        /// Losing the association with the old length or backing also
        /// loses the permission to publish it as initialized.
        pub fn invalidate(self: *Self) void {
            self.pending = null;
        }

        pub fn join(left: Self, right: Self) Self {
            return if (std.meta.eql(left.pending, right.pending)) left else .{};
        }
    };
}

const g = @import("../global/graph.zig");

pub const BoundaryIncrement = struct {
    receiver: g.GlobalBindingId,
    field: u32,
    snapshot: g.GlobalBindingId,
};

/// Match the scalar relationship in a potential publication. A caller
/// still needs a reaching definition for the snapshot, overflow proof,
/// and a matching initialized slot before consuming a witness.
pub fn boundaryIncrement(graph: *const g.GlobalSemanticGraph, node: g.GlobalNodeId) ?BoundaryIncrement {
    const store = graph.node(node).content;
    if (store != .pointer_assignment) return null;
    const address = graph.node(store.pointer_assignment.pointer).content;
    if (address != .address_of) return null;
    const destination = fieldPath(graph, address.address_of) orelse return null;
    const rhs = graph.node(store.pointer_assignment.value).content;
    if (rhs != .binary_operation or rhs.binary_operation.operator != .addition) return null;
    const left = graph.node(rhs.binary_operation.left).content;
    const right = graph.node(rhs.binary_operation.right).content;
    if (left != .binding_use or right != .int_literal or right.int_literal != 1) return null;
    const binding = graph.binding(left.binding_use);
    if (binding.deferred_initialization) return null;
    const source = fieldPath(graph, binding.initialization orelse return null) orelse return null;
    if (!std.meta.eql(destination, source)) return null;
    return .{ .receiver = source.receiver, .field = source.field, .snapshot = left.binding_use };
}

const FieldPath = struct { receiver: g.GlobalBindingId, field: u32 };

fn fieldPath(graph: *const g.GlobalSemanticGraph, node: g.GlobalNodeId) ?FieldPath {
    const field = graph.node(node).content;
    if (field != .struct_field_access) return null;
    const base = graph.node(field.struct_field_access.value).content;
    if (base != .dereference) return null;
    const receiver = graph.node(base.dereference.pointer).content;
    if (receiver != .binding_use) return null;
    return .{ .receiver = receiver.binding_use, .field = field.struct_field_access.field_index };
}

test "safety prefix publication needs the exact write on every incoming path" {
    const Evidence = Publication(u8, u8);
    var written: Evidence = .{};
    try std.testing.expect(!written.publish(1, 4));
    written.initialized(1, 4);
    try std.testing.expect(!written.publish(2, 4));
    try std.testing.expect(!written.publish(1, 5));

    var different: Evidence = .{};
    different.initialized(1, 5);
    var merged = written.join(different);
    try std.testing.expect(!merged.publish(1, 4));
    merged = written.join(.{});
    try std.testing.expect(!merged.publish(1, 4));
    merged = written.join(written);
    try std.testing.expect(merged.publish(1, 4));
    try std.testing.expect(!merged.publish(1, 4));

    written.invalidate();
    try std.testing.expect(!written.publish(1, 4));
}
