//! Exact reference reads from the specialized semantic graph.
const std = @import("std");
const graph = @import("../global/graph.zig");
const slots = @import("finite_slots.zig");
const Flow = @import("structured_flow.zig").Flow;

pub const ReferenceRead = struct {
    binding: graph.GlobalBindingId,
    receiver: usize,
    region: usize,
};

/// The frame builder certifies the exact initialized region for each
/// reference input. The solver still checks liveness and authority.
pub const Resolver = struct {
    semantic: *const graph.GlobalSemanticGraph,
    allocator: std.mem.Allocator,
    references: []const ReferenceRead,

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
        const node = self.semantic.node(expression);
        const dereference = switch (node.content) {
            .dereference => |dereference| dereference,
            else => return error.UnsupportedFiniteGraphAction,
        };
        const pointer = self.semantic.node(dereference.pointer).content;
        if (pointer != .binding_use) return error.UnsupportedFiniteGraphAction;
        for (self.references) |reference| {
            if (reference.binding != pointer.binding_use) continue;
            const operations = try self.allocator.alloc(slots.Slots.Transfer, 1);
            operations[0] = .{ .require_observation = .{
                .receiver = reference.receiver,
                .destination = reference.receiver,
                .region = reference.region,
            } };
            return .{ .operations = operations };
        }
        return error.UnresolvedFiniteGraphReference;
    }
};

test "safety finite graph reads validate the observed generation and access together" {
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
}
