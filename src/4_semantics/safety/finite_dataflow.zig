//! Shared structured loop control and statically selected edges.
const std = @import("std");

/// The control transfers of a structured loop. Entry has already
/// executed any initializer. Only fallthrough and continue run the
/// increment and re-test. A break bypasses both.
pub fn LoopControl(comptime Node: type) type {
    return struct {
        condition: Node,
        increment: ?Node = null,

        pub const Edge = enum { entry, backedge, loop_break };
        pub const Step = union(enum) { none, increment: Node, condition: Node };

        pub fn steps(self: @This(), edge: Edge) [2]Step {
            return switch (edge) {
                .entry => .{ .none, .{ .condition = self.condition } },
                .backedge => .{
                    if (self.increment) |node| .{ .increment = node } else .none,
                    .{ .condition = self.condition },
                },
                .loop_break => .{ .none, .none },
            };
        }
    };
}

/// Structure and evaluation order from the specialized semantic graph.
pub const SemanticLoop = struct {
    const graph = @import("../global/graph.zig");
    initializer: ?graph.GlobalNodeId = null,
    body: graph.GlobalBlockId,
    control: LoopControl(graph.GlobalNodeId),

    pub fn literalCondition(self: SemanticLoop, semantic: *const graph.GlobalSemanticGraph) ?bool {
        return constantCondition(semantic, self.control.condition);
    }

    pub fn bodyIsUnreachable(self: SemanticLoop, semantic: *const graph.GlobalSemanticGraph) bool {
        return !(self.literalCondition(semantic) orelse true);
    }

    pub fn fromNode(node: graph.Node) SemanticLoop {
        return switch (node.content) {
            .while_statement => |loop| .{ .body = loop.body, .control = .{ .condition = loop.condition } },
            .for_statement => |loop| .{
                .initializer = loop.init,
                .body = loop.body,
                .control = .{ .condition = loop.condition, .increment = loop.increment },
            },
            else => unreachable,
        };
    }
};

/// A statically selected condition edge. Only follow the evaluated
/// operands, so a selected edge requires no skipped expression effects.
pub fn constantCondition(semantic: *const @import("../global/graph.zig").GlobalSemanticGraph, node: @import("../global/graph.zig").GlobalNodeId) ?bool {
    return switch (semantic.node(node).content) {
        .bool_literal => |value| value,
        .logical_operation => |logic| blk: {
            const left = constantCondition(semantic, logic.left) orelse break :blk null;
            switch (logic.operator) {
                .and_ => if (!left) break :blk false,
                .or_ => if (left) break :blk true,
            }
            break :blk constantCondition(semantic, logic.right);
        },
        else => null,
    };
}

test "safety loop control separates entry, backedge and break effects" {
    const loop: LoopControl(u8) = .{ .condition = 5, .increment = 7 };
    try std.testing.expectEqualDeep([2]@TypeOf(loop).Step{ .none, .{ .condition = 5 } }, loop.steps(.entry));
    try std.testing.expectEqualDeep([2]@TypeOf(loop).Step{ .{ .increment = 7 }, .{ .condition = 5 } }, loop.steps(.backedge));
    try std.testing.expectEqualDeep([2]@TypeOf(loop).Step{ .none, .none }, loop.steps(.loop_break));
}
