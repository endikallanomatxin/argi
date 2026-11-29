//! Exercise the same relation algebra on specialized semantic graph nodes.
//! The input coordinates model initialized, plain Boolean storage. Effects
//! outside this model are unsupported rather than interpreted as identity.
const std = @import("std");
const graph = @import("../global/graph.zig");
const flow_mod = @import("structured_flow.zig");
const decision = @import("decision_transformer.zig");
const Slot = @import("guarded_transformer.zig").Slot;
const Cancellation = @import("finite_dataflow.zig").Cancellation;

pub fn infer(
    semantic: *const graph.GlobalSemanticGraph,
    body: graph.GlobalBlockId,
    bindings: []const graph.GlobalBindingId,
    context: *decision.Context,
    cancellation: Cancellation,
) !?decision.Relation {
    const allocator = context.allocator;
    const flow = try flow_mod.Flow.lower(allocator, semantic, body);
    defer flow.deinit(allocator);
    const headers = try allocator.alloc(?decision.Relation, flow.blocks.len);
    defer allocator.free(headers);
    @memset(headers, null);
    const footprint = try allocator.alloc(Slot, bindings.len);
    defer allocator.free(footprint);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const domain: Domain = .{
        .semantic = semantic,
        .context = context,
        .bindings = bindings,
        .footprint = footprint,
    };
    const entry = try decision.Relation.fromTransformer(.{}, footprint, context);
    try flow.solve(Domain, allocator, headers, entry, domain, cancellation);
    return headers[flow.normal_exit];
}

const Domain = struct {
    pub const State = decision.Relation;
    semantic: *const graph.GlobalSemanticGraph,
    context: *decision.Context,
    bindings: []const graph.GlobalBindingId,
    footprint: []const Slot,

    fn bindingSlot(self: Domain, binding: graph.GlobalBindingId) !Slot {
        const ty = self.semantic.semanticType(self.semantic.binding(binding).ty);
        if (ty != .builtin or ty.builtin != .Bool) return error.UnsupportedTransformerNode;
        const index = std.mem.indexOfScalar(graph.GlobalBindingId, self.bindings, binding) orelse
            return error.MissingCoordinate;
        return self.footprint[index];
    }

    fn expression(self: Domain, id: graph.GlobalNodeId) anyerror!decision.Formula {
        return switch (self.semantic.node(id).content) {
            .bool_literal => |literal| if (literal) .yes else .no,
            .binding_use => |binding| self.context.variable(try self.bindingSlot(binding)),
            .logical_operation => |op| switch (op.operator) {
                .and_ => self.context.select(try self.expression(op.left), try self.expression(op.right), .no),
                .or_ => self.context.select(try self.expression(op.left), .yes, try self.expression(op.right)),
            },
            else => error.UnsupportedTransformerNode,
        };
    }

    pub fn transfer(self: Domain, action: flow_mod.Flow.Block.Action, edge: flow_mod.Flow.Edge, state: State) anyerror!?State {
        switch (action) {
            .none => return state,
            .leave_scope => |block| {
                if (self.semantic.blocks.items[@intFromEnum(block)].ret_val != null)
                    return error.UnsupportedTransformerNode;
                return state;
            },
            .condition => |condition| {
                const predicate = try self.expression(condition.expression);
                const passes = if (edge.outcome == .matched) predicate else try self.context.select(predicate, .no, .yes);
                const filter = try decision.Relation.fromTransformer(.{ .returns = passes }, self.footprint, self.context);
                const next = try state.then(filter, self.context);
                return if (next.returns == .no and next.violates == .no) null else next;
            },
            .statement => |id| switch (self.semantic.node(id).content) {
                .assignment => |assign| {
                    if (self.semantic.binding(assign.binding).mutability == .constant) return error.UnsupportedTransformerNode;
                    const write: decision.Write = .{ .slot = try self.bindingSlot(assign.binding), .value = try self.expression(assign.value) };
                    const effect = try decision.Relation.fromTransformer(.{ .writes = &.{write} }, self.footprint, self.context);
                    return try state.then(effect, self.context);
                },
                .abort_statement => return null,
                else => return error.UnsupportedTransformerNode,
            },
            else => return error.UnsupportedTransformerNode,
        }
    }

    pub fn covers(self: Domain, left: State, right: State) !bool {
        return std.meta.eql(left, try left.join(right, self.context));
    }

    pub fn include(self: Domain, left: *State, right: State) !void {
        left.* = try left.join(right, self.context);
    }

    pub fn release(_: Domain, _: State) void {}
};

test "safety transformer computes a fixed point directly over the semantic graph" {
    const a = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(a);
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const bool_type: graph.GlobalTypeId = @enumFromInt(0);
    const flag: graph.GlobalBindingId = @enumFromInt(0);
    const output: graph.GlobalBindingId = @enumFromInt(1);
    try semantic.types.append(a, .{ .builtin = .Bool });
    for (0..2) |_| try semantic.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = bool_type,
        .mutability = .variable,
    });
    try semantic.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = bool_type, .content = .{ .binding_use = flag } },
        .{ .source = source, .ty = bool_type, .content = .{ .bool_literal = false } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = output, .value = @enumFromInt(0) } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = flag, .value = @enumFromInt(1) } } },
        .{ .source = source, .ty = null, .content = .{ .while_statement = .{ .condition = @enumFromInt(0), .body = @enumFromInt(1) } } },
    });
    try semantic.node_refs.appendSlice(a, &.{ @enumFromInt(4), @enumFromInt(2), @enumFromInt(3) });
    try semantic.blocks.appendSlice(a, &.{
        .{ .nodes = .{ .start = 0, .len = 1 } },
        .{ .nodes = .{ .start = 1, .len = 2 } },
    });

    var context: decision.Context = .{ .allocator = a };
    defer context.deinit();
    const result = (try infer(&semantic, @enumFromInt(0), &.{ flag, output }, &context, .{})).?;
    const Valuation = struct {
        entry: u2,
        exit: u2,

        pub fn read(self: @This(), slot: Slot) bool {
            const index = @intFromEnum(slot);
            std.debug.assert(index % 3 != 1);
            const value = if (index % 3 == 0) self.entry else self.exit;
            return value & (@as(u2, 1) << @as(u1, @intCast(index / 3))) != 0;
        }
    };
    for (0..4) |raw_entry| for (0..4) |raw_exit| {
        const values: Valuation = .{ .entry = @intCast(raw_entry), .exit = @intCast(raw_exit) };
        var concrete = values.entry;
        while (concrete & 1 != 0) concrete = 2;
        try std.testing.expectEqual(concrete == values.exit, context.evaluate(result.returns, values));
        try std.testing.expect(!context.evaluate(result.violates, values));
    };
    semantic.nodes.items[3].content = .{ .binding_use = flag };
    try std.testing.expectError(error.UnsupportedTransformerNode, infer(&semantic, @enumFromInt(0), &.{ flag, output }, &context, .{}));
}
