//! Exact reference transfers from the specialized semantic graph.
const std = @import("std");
const graph = @import("../global/graph.zig");
const slots = @import("finite_slots.zig");
const Flow = @import("structured_flow.zig").Flow;

pub const ReferenceSlot = struct {
    binding: graph.GlobalBindingId,
    receiver: usize,
    region: usize,
};

/// The frame builder certifies the exact initialized region for each
/// reference input. The solver still checks liveness and authority.
pub const Resolver = struct {
    semantic: *const graph.GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    references: []const ReferenceSlot,

    pub fn resolve(self: Resolver, _: usize, action: Flow.Block.Action, _: Flow.Edge) !Flow.ResolvedEdge {
        const expression = switch (action) {
            .none => return .{},
            .leave_scope => |block| {
                const scope = self.semantic.blocks.items[@intFromEnum(block)];
                if (scope.ret_val != null) return error.UnsupportedFiniteGraphAction;
                return .{};
            },
            .statement => |statement| statement,
            .condition => |condition| condition.expression,
            else => return error.UnsupportedFiniteGraphAction,
        };
        return switch (self.semantic.node(expression).content) {
            .dereference => |dereference| self.read(dereference.pointer),
            .assignment => |assignment| if (action == .statement)
                self.copy(assignment.binding, assignment.value)
            else
                error.UnsupportedFiniteGraphAction,
            else => error.UnsupportedFiniteGraphAction,
        };
    }

    fn referenceSlot(self: Resolver, binding: graph.GlobalBindingId) !ReferenceSlot {
        const ty = self.semantic.binding(binding).ty;
        if (self.semantic.semanticType(ty) != .pointer) return error.UnsupportedFiniteGraphAction;
        for (self.references) |reference| {
            if (reference.binding == binding) return reference;
        }
        return error.UnresolvedFiniteGraphReference;
    }

    fn referenceExpression(self: Resolver, expression: graph.GlobalNodeId) !ReferenceSlot {
        const node = self.semantic.node(expression).content;
        if (node != .binding_use) return error.UnsupportedFiniteGraphAction;
        return self.referenceSlot(node.binding_use);
    }

    fn read(self: Resolver, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const reference = try self.referenceExpression(expression);
        return self.operations(&.{.{ .require_observation = .{
            .receiver = reference.receiver,
            .destination = reference.receiver,
            .region = reference.region,
        } }});
    }

    fn copy(self: Resolver, binding: graph.GlobalBindingId, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        if (self.semantic.binding(binding).mutability == .constant) return error.UnsupportedFiniteGraphAction;
        const source = try self.referenceExpression(expression);
        const destination = try self.referenceSlot(binding);
        // A fixed exact region cannot represent a retargeted reference.
        if (source.region != destination.region) return error.UnresolvedFiniteGraphReference;
        return self.operations(&.{
            .{ .require_access = .{ .slot = source.receiver, .mode = .read } },
            .{ .require_initialized = source.receiver },
            .{ .require_access = .{ .slot = destination.receiver, .mode = .write } },
            .{ .copy_reference = .{ .destination = destination.receiver, .source = source.receiver, .definite = true } },
        });
    }

    fn operations(self: Resolver, sequence: []const slots.Slots.Transfer) !Flow.ResolvedEdge {
        return .{ .operations = try self.allocator.dupe(slots.Slots.Transfer, sequence) };
    }
};

test "safety finite graph validates reference copies and subsequent reads in order" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const binding: graph.GlobalBindingId = @enumFromInt(0);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = binding } },
        .{ .source = source, .ty = boolean, .content = .{ .dereference = .{ .pointer = @enumFromInt(0), .ty = boolean, .pointer_type = pointer } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(1));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);

    for ([_]enum { current, historical, loaned }{ .current, .historical, .loaned }) |entry| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const initial = try slots.Slots.initEntry(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1 });
        initial.observeCurrent(0, 0);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned) initial.suspendAccess(1, 0, true);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{.{ .binding = binding, .receiver = 0, .region = 1 }},
        };
        var failure: ?slots.Program.Failure = null;
        const result = flow.solveSlots(a, headers, initial, resolver, &failure, .{});
        if (entry == .current) {
            try result;
            try std.testing.expect(headers[flow.normal_exit] != null);
        } else {
            try std.testing.expectError(error.UnprovedObservation, result);
            try std.testing.expectEqual(flow.entry, failure.?.block);
        }
    }

    // Assign a fresh observation of the same region to an older slot. A
    // sibling reference to that region must continue to observe its old epoch.
    const destination: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer, .mutability = .variable });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = @enumFromInt(0) } } },
        .{ .source = source, .ty = pointer, .content = .{ .binding_use = destination } },
        .{ .source = source, .ty = boolean, .content = .{ .dereference = .{ .pointer = @enumFromInt(3), .ty = boolean, .pointer_type = pointer } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(4) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 1, .len = 2 } });
    const copied_flow = try Flow.lower(a, &semantic, @enumFromInt(1));
    defer copied_flow.deinit(a);
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 1, .len = 1 } });
    const assignment_flow = try Flow.lower(a, &semantic, @enumFromInt(2));
    defer assignment_flow.deinit(a);

    for ([_]enum { current, historical, uninitialized, loaned_destination }{ .current, .historical, .uninitialized, .loaned_destination }) |entry| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const initial = try slots.Slots.initEntry(a, .{ .slots = 4, .producers = 1, .receipt_sites = 1 });
        initial.observeCurrent(1, 0);
        initial.observeCurrent(3, 0);
        initial.age(0);
        if (entry != .uninitialized) initial.observeCurrent(0, 0);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned_destination) initial.suspendAccess(1, 0, true);
        const selected_flow = if (entry == .uninitialized or entry == .loaned_destination) assignment_flow else copied_flow;
        const headers = try a.alloc(?slots.Slots, selected_flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{
                .{ .binding = binding, .receiver = 0, .region = 2 },
                .{ .binding = destination, .receiver = 1, .region = 2 },
            },
        };
        var failure: ?slots.Program.Failure = null;
        const result = selected_flow.solveSlots(a, headers, initial, resolver, &failure, .{});
        switch (entry) {
            .current => {
                try result;
                const state = headers[copied_flow.normal_exit].?;
                try std.testing.expect(state.observation(1, 0).provesCurrent());
                try std.testing.expect(state.observation(3, 0).historical);
            },
            .historical => {
                try std.testing.expectError(error.UnprovedObservation, result);
                try std.testing.expect(failure.?.block != selected_flow.entry);
            },
            .uninitialized => {
                try std.testing.expectError(error.UnprovedObservation, result);
                try std.testing.expectEqual(selected_flow.entry, failure.?.block);
            },
            .loaned_destination => {
                try std.testing.expectError(error.UnprovedAuthority, result);
                try std.testing.expectEqual(selected_flow.entry, failure.?.block);
            },
        }
    }
}
