//! Entry-relative routes through evaluated call arguments.
const facts = @import("facts.zig");
const graph = @import("../global/graph.zig");

/// Follow a copied value up to the first reference traversal. A suffix
/// belongs to referent storage and must be interpreted in the caller frame.
pub fn snapshotRoute(value: facts.ValueFacts, path: []const facts.Projection) ?SnapshotRoute {
    var current = value;
    var conditional = false;
    for (path, 0..) |projection, index| {
        if (projection == .dereference) return .{
            .value = current,
            .remaining = path[index + 1 ..],
            .dereferenced = true,
            .conditional = conditional,
        };
        if (projection == .variant and current.known_choice_variant == null) conditional = true;
        current = facts.representedProjection(current, projection) orelse return null;
    }
    return .{ .value = current, .remaining = &.{}, .dereferenced = false, .conditional = conditional };
}

pub const SnapshotRoute = struct {
    value: facts.ValueFacts,
    remaining: []const facts.Projection,
    dereferenced: bool,
    conditional: bool,
};

pub const ArgumentTypes = struct {
    semantic: *const graph.GlobalSemanticGraph,
    fields: []const graph.GlobalValueFieldId,

    pub fn isReference(self: ArgumentTypes, index: usize) ?bool {
        if (index >= self.fields.len) return null;
        const argument = self.semantic.value_fields.items[@intFromEnum(self.fields[index])].value;
        const ty = self.semantic.node(argument).ty orelse return null;
        return self.semantic.semanticType(ty) == .pointer;
    }
};
