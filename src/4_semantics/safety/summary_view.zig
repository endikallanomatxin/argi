//! An experimental call view over a shared summary in callee coordinates.
const std = @import("std");
const facts = @import("facts.zig");

pub const Call = struct {
    summary: *const facts.SafetySummary,
    arguments: []const facts.ValueFacts,

    pub const Access = struct {
        effect: facts.InputAccess,
        target: Target,
    };

    pub const Target = union(enum) {
        unresolved,
        reference: facts.ValueFacts,
    };

    /// Resolve only the requested row against evaluated argument snapshots.
    /// A reference snapshot retains observation and authority facts alongside
    /// its candidate identities. The consumer must still validate them.
    pub fn access(self: Call, index: usize) Access {
        const effect = self.summary.input_accesses[index];
        return .{
            .effect = effect,
            .target = if (effect.backing or effect.virtual_method != null or effect.execution_output_path != null)
                .unresolved
            else
                self.resolve(effect.target),
        };
    }

    fn resolve(self: Call, path: facts.InputPath) Target {
        if (path.storage_domain != null or path.input_index >= self.arguments.len) return .unresolved;
        var value = self.arguments[path.input_index];
        for (path.projections, 0..) |projection, index| {
            switch (projection) {
                .dereference => {
                    if (index + 1 != path.projections.len) return .unresolved;
                    if (value.referenced_place == null and value.symbolic_pointees.len == 0 and value.mutation_places.len == 0) return .unresolved;
                    return .{ .reference = value };
                },
                .field, .static_index => value = facts.representedProjection(value, projection) orelse return .unresolved,
                .variant => |tag| {
                    if (value.known_choice_variant != tag) return .unresolved;
                    value = facts.representedProjection(value, projection) orelse return .unresolved;
                },
                .dynamic_index => return .unresolved,
            }
        }
        return .unresolved;
    }
};

test "shared summary resolves caller places without changing row coordinates" {
    const target: facts.InputPath = .{ .input_index = 0, .projections = &.{ .{ .field = 4 }, .dereference } };
    const summary: facts.SafetySummary = .{ .input_accesses = &.{.{ .target = target, .mode = .write }} };
    const first: facts.ValueFacts = .{ .referenced_place = .{ .root = @enumFromInt(17) } };
    const second: facts.ValueFacts = .{ .referenced_place = .{ .root = @enumFromInt(3) } };
    const calls = [_]Call{
        .{ .summary = &summary, .arguments = &.{.{ .fields = &.{.{ .index = 4, .value = &first }} }} },
        .{ .summary = &summary, .arguments = &.{.{ .fields = &.{.{ .index = 4, .value = &second }} }} },
    };
    for (calls, [_]facts.ValueFacts{ first, second }) |call, expected| {
        const row = call.access(0);
        try std.testing.expect(row.effect.target.eql(target));
        try std.testing.expectEqual(.write, row.effect.mode);
        try std.testing.expect(expected.referenced_place.?.eql(row.target.reference.referenced_place.?));
    }
}

test "unresolved access remains an obligation and symbolic targets remain symbolic" {
    const summary: facts.SafetySummary = .{ .input_accesses = &.{
        .{ .target = .{ .input_index = 0, .projections = &.{.dereference} }, .mode = .read },
        .{ .target = .{ .input_index = 0, .storage_domain = 1 }, .mode = .write },
        .{ .target = .{ .input_index = 0, .projections = &.{ .dereference, .dereference } }, .mode = .read },
    } };
    const identity: facts.SymbolicPointeeId = @enumFromInt(2);
    const call: Call = .{ .summary = &summary, .arguments = &.{.{ .symbolic_pointees = &.{identity} }} };
    try std.testing.expectEqualSlices(facts.SymbolicPointeeId, &.{identity}, call.access(0).target.reference.symbolic_pointees);
    try std.testing.expect(call.access(1).target == .unresolved);
    try std.testing.expect(call.access(2).target == .unresolved);
}

test "coincident caller places retain distinct reference observations" {
    const summary: facts.SafetySummary = .{ .input_accesses = &.{
        .{ .target = .{ .input_index = 0, .projections = &.{.dereference} }, .mode = .read },
        .{ .target = .{ .input_index = 1, .projections = &.{.dereference} }, .mode = .write },
    } };
    const slot: facts.Place = .{ .root = @enumFromInt(5) };
    const old: facts.ValidityRootId = @enumFromInt(1);
    const current: facts.ValidityRootId = @enumFromInt(2);
    const call: Call = .{ .summary = &summary, .arguments = &.{
        .{ .referenced_place = slot, .owned_backing = old, .reference_target_incomplete = true },
        .{ .referenced_place = slot, .owned_backing = current },
    } };
    const read = call.access(0).target.reference;
    const write = call.access(1).target.reference;
    try std.testing.expect(read.referenced_place.?.eql(write.referenced_place.?));
    try std.testing.expectEqual(old, read.owned_backing.?);
    try std.testing.expectEqual(current, write.owned_backing.?);
    try std.testing.expect(read.reference_target_incomplete);
}

test "a may-write footprint does not become an exact target during substitution" {
    const summary: facts.SafetySummary = .{ .input_accesses = &.{.{
        .target = .{ .input_index = 0, .projections = &.{.dereference} },
        .mode = .write,
    }} };
    const candidates = [_]facts.Place{ .{ .root = @enumFromInt(9) }, .{ .root = @enumFromInt(2) } };
    const call: Call = .{ .summary = &summary, .arguments = &.{.{
        .mutation_places = &candidates,
        .reference_target_incomplete = true,
    }} };
    const value = call.access(0).target.reference;
    try std.testing.expectEqualSlices(facts.Place, &candidates, value.mutation_places);
    try std.testing.expect(value.referenced_place == null);
    try std.testing.expect(value.reference_target_incomplete);
}
