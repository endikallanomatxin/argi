//! Exact reference transfers from the specialized semantic graph.
const std = @import("std");
const graph = @import("../global/graph.zig");
const slots = @import("finite_slots.zig");
const Flow = @import("structured_flow.zig").Flow;

pub const ReferenceSlot = struct {
    binding: graph.GlobalBindingId,
    receiver: usize,
};

pub const StorageSlot = struct {
    binding: graph.GlobalBindingId,
    region: usize,
    /// Generation producer for the binding's current storage.
    producer: usize,
};

/// The frame builder assigns slots and certifies entry referents.
/// The solver tracks subsequent reference values and checks their use.
pub const Resolver = struct {
    semantic: *const graph.GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    references: []const ReferenceSlot,
    storage: []const StorageSlot = &.{},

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
            .pointer_assignment => |assignment| if (action == .statement and assignment.cleanup_target == null)
                self.store(assignment.pointer, assignment.value)
            else
                error.UnsupportedFiniteGraphAction,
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
        return self.operations(&.{.{ .require_reference_read = reference.receiver }});
    }

    fn copy(self: Resolver, binding: graph.GlobalBindingId, expression: graph.GlobalNodeId) !Flow.ResolvedEdge {
        if (self.semantic.binding(binding).mutability == .constant) return error.UnsupportedFiniteGraphAction;
        const destination = try self.referenceSlot(binding);
        const rhs = self.semantic.node(expression).content;
        if (rhs == .address_of) return self.borrow(destination, rhs.address_of);
        const source = try self.referenceExpression(expression);
        return self.operations(&.{
            .{ .require_access = .{ .slot = source.receiver, .mode = .read } },
            .{ .require_initialized = source.receiver },
            .{ .require_access = .{ .slot = destination.receiver, .mode = .write } },
            .{ .copy_reference = .{ .destination = destination.receiver, .source = source.receiver, .definite = true } },
        });
    }

    fn borrow(self: Resolver, destination: ReferenceSlot, child: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const node = self.semantic.node(child).content;
        if (node != .binding_use) return error.UnsupportedFiniteGraphAction;
        const binding = self.semantic.binding(node.binding_use);
        const pointer = self.semantic.semanticType(self.semantic.binding(destination.binding).ty).pointer;
        if (binding.ty != pointer.child or (pointer.mutability == .read_write and binding.mutability == .constant))
            return error.UnsupportedFiniteGraphAction;
        for (self.storage) |storage| {
            if (storage.binding != node.binding_use) continue;
            return self.operations(&.{
                .{ .require_access = .{ .slot = storage.region, .mode = if (pointer.mutability == .read_write) .write else .read } },
                .{ .require_initialized = storage.region },
                .{ .require_access = .{ .slot = destination.receiver, .mode = .write } },
                .{ .observe = .{ .slot = destination.receiver, .producer = storage.producer, .region = storage.region } },
            });
        }
        return error.UnresolvedFiniteGraphReference;
    }

    fn store(self: Resolver, address_node: graph.GlobalNodeId, value_node: graph.GlobalNodeId) !Flow.ResolvedEdge {
        const address = try self.referenceExpression(address_node);
        const source = try self.referenceExpression(value_node);
        const address_type = self.semantic.semanticType(self.semantic.binding(address.binding).ty).pointer;
        if (address_type.mutability != .read_write or address_type.child != self.semantic.binding(source.binding).ty)
            return error.UnsupportedFiniteGraphAction;
        return self.operations(&.{.{ .store_reference = .{ .address = address.receiver, .source = source.receiver } }});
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
        const initial = try slots.Slots.initEntry(a, .{ .slots = 2, .producers = 1, .receipt_sites = 1, .reference_regions = &.{1} });
        try initial.observeReference(0, 0, 1);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned) initial.suspendAccess(1, 0, true);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{.{ .binding = binding, .receiver = 0 }},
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

    // A new referent replaces the destination snapshot. The sibling
    // retains the observation of its original region.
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
        const initial = try slots.Slots.initEntry(a, .{ .slots = 5, .producers = 1, .receipt_sites = 1, .reference_regions = &.{ 2, 4 } });
        try initial.observeReference(1, 0, 4);
        try initial.observeReference(3, 0, 4);
        initial.age(0);
        if (entry != .uninitialized) try initial.observeReference(0, 0, 2);
        if (entry == .historical) initial.age(0);
        if (entry == .loaned_destination) initial.suspendAccess(1, 0, true);
        if (entry == .current) initial.suspendAccess(4, 0, true);
        const selected_flow = if (entry == .uninitialized or entry == .loaned_destination) assignment_flow else copied_flow;
        const headers = try a.alloc(?slots.Slots, selected_flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const resolver: Resolver = .{
            .semantic = &semantic,
            .allocator = arena.allocator(),
            .references = &.{
                .{ .binding = binding, .receiver = 0 },
                .{ .binding = destination, .receiver = 1 },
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

    const pointer_to_pointer: graph.GlobalTypeId = @enumFromInt(2);
    const address_binding: graph.GlobalBindingId = @enumFromInt(2);
    try semantic.types.append(a, .{ .pointer = .{ .child = pointer, .mutability = .read_write } });
    try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = pointer_to_pointer, .mutability = .constant });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = pointer_to_pointer, .content = .{ .binding_use = address_binding } },
        .{ .source = source, .ty = null, .content = .{ .pointer_assignment = .{ .pointer = @enumFromInt(5), .value = @enumFromInt(0) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(6), @enumFromInt(4) });
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 3, .len = 2 } });
    const store_flow = try Flow.lower(a, &semantic, @enumFromInt(3));
    defer store_flow.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const initial = try slots.Slots.initEntry(a, .{ .slots = 5, .producers = 2, .receipt_sites = 1, .reference_regions = &.{ 1, 2, 4 } });
    try initial.observeReference(1, 0, 4);
    initial.age(0);
    try initial.observeReference(0, 0, 2);
    try initial.observeReference(3, 1, 1);
    initial.suspendAccess(4, 0, true);
    const headers = try a.alloc(?slots.Slots, store_flow.blocks.len);
    defer a.free(headers);
    @memset(headers, null);
    defer for (headers) |header| if (header) |state| state.deinit(a);
    try store_flow.solveSlots(a, headers, initial, Resolver{
        .semantic = &semantic,
        .allocator = arena.allocator(),
        .references = &.{
            .{ .binding = binding, .receiver = 0 },
            .{ .binding = destination, .receiver = 1 },
            .{ .binding = address_binding, .receiver = 3 },
        },
    }, null, .{});
    try std.testing.expect(headers[store_flow.normal_exit].?.observation(1, 0).provesCurrent());
}

test "safety graph constructs a current reference from an initialized lexical region" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const boolean: graph.GlobalTypeId = @enumFromInt(0);
    const pointer: graph.GlobalTypeId = @enumFromInt(1);
    const referent: graph.GlobalBindingId = @enumFromInt(0);
    const destination: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.appendSlice(a, &.{ .{ .builtin = .Bool }, .{ .pointer = .{ .child = boolean, .mutability = .read_write } } });
    for ([_]graph.GlobalTypeId{ boolean, pointer }) |ty| {
        try semantic.bindings.append(a, .{ .name = .{ .start = 0, .len = 0 }, .source = source, .ty = ty, .mutability = .variable });
    }
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = boolean, .content = .{ .binding_use = referent } },
        .{ .source = source, .ty = pointer, .content = .{ .address_of = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = @enumFromInt(1) } } },
    });
    try semantic.node_refs.append(a, @enumFromInt(2));
    try semantic.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const flow = try Flow.lower(a, &semantic, @enumFromInt(0));
    defer flow.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const resolver: Resolver = .{
        .semantic = &semantic,
        .allocator = arena.allocator(),
        .references = &.{.{ .binding = destination, .receiver = 0 }},
        .storage = &.{.{ .binding = referent, .region = 1, .producer = 0 }},
    };
    for ([_]enum { initialized, uninitialized, shared_loan }{ .initialized, .uninitialized, .shared_loan }) |entry| {
        const initial = try slots.Slots.initEntry(a, .{ .slots = 3, .producers = 1, .receipt_sites = 1, .reference_regions = &.{1} });
        try initial.observeReference(2, 0, 1);
        initial.age(0);
        if (entry != .uninitialized) initial.initialization[1] = .{ .initialized = true };
        if (entry == .shared_loan) initial.suspendAccess(1, 0, false);
        const headers = try a.alloc(?slots.Slots, flow.blocks.len);
        defer a.free(headers);
        @memset(headers, null);
        defer for (headers) |header| if (header) |state| state.deinit(a);
        const result = flow.solveSlots(a, headers, initial, resolver, null, .{});
        switch (entry) {
            .initialized => {
                try result;
                const exit = headers[flow.normal_exit].?;
                const read: slots.Slots.Transfer = .{ .require_reference_read = 0 };
                try read.apply(exit, a);
                try std.testing.expect(exit.observation(2, 0).historical);
            },
            .uninitialized => try std.testing.expectError(error.UnprovedObservation, result),
            .shared_loan => try std.testing.expectError(error.UnprovedAuthority, result),
        }
    }
}
