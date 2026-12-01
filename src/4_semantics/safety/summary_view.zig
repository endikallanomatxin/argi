//! An experimental call view over a shared summary in callee coordinates.
const std = @import("std");
const facts = @import("facts.zig");
const graph = @import("../global/graph.zig");
const input_route = @import("input_route.zig");
const decision = @import("decision_transformer.zig");
const Slot = @import("decision_transformer.zig").Slot;

/// Slots index a callee-local predicate table. Caller storage identities
/// never enter the decision context.
pub const EntryChoices = struct {
    predicates: []const Predicate,
    arguments: []const facts.ValueFacts,

    pub const Predicate = struct {
        input_index: u32,
        variant: u32,
    };

    pub fn read(self: EntryChoices, slot: Slot) ?bool {
        const predicate = self.predicates[@intFromEnum(slot)];
        if (predicate.input_index >= self.arguments.len) return null;
        const active = self.arguments[predicate.input_index].known_choice_variant orelse return null;
        return active == predicate.variant;
    }
};

pub const Call = struct {
    summary: *const facts.SafetySummary,
    arguments: []const facts.ValueFacts,
    types: ?input_route.ArgumentTypes = null,

    pub const Access = struct {
        effect: facts.InputAccess,
        target: Target,
    };

    pub const Target = union(enum) {
        unresolved,
        reference: Reference,

        /// A captured mapping, pending validation of the handle, traversal,
        /// and the type of each mapped slot in the entry state.
        domain: CapturedDomain,
    };

    pub const Reference = struct {
        value: facts.ValueFacts,
        projections: []const facts.Projection,
    };

    pub const CapturedDomain = struct {
        route: facts.InputPath,
        handle: facts.ValueFacts,
        mapping: facts.DomainFacts,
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

    /// The domain identifier is separate from the route to its handle.
    pub fn invalidation(self: Call, index: usize) ?CapturedDomain {
        const effect = self.summary.invalidated_domains[index];
        var route = effect.path;
        if (route.storage_domain != null) return null;
        route.storage_domain = effect.domain_index;
        return switch (self.resolve(route)) {
            .domain => |domain| domain,
            else => null,
        };
    }

    fn resolve(self: Call, path: facts.InputPath) Target {
        if (path.input_index >= self.arguments.len) return .unresolved;
        const argument = self.arguments[path.input_index];
        if (self.types) |types| {
            const reference = types.isReference(path.input_index) orelse return .unresolved;
            if (reference) {
                if (path.storage_domain != null) return .unresolved;
                return bindReference(argument, path.projections);
            }
        }
        const selected = input_route.snapshotRoute(argument, path.projections) orelse return .unresolved;
        if (selected.conditional) return .unresolved;
        const value = selected.value;
        if (selected.dereferenced) {
            if (path.storage_domain != null) return .unresolved;
            return bindReference(value, selected.remaining);
        }
        if (path.storage_domain) |domain_index| {
            if (value.reference_target_incomplete) return .unresolved;
            for (value.domains) |mapping| {
                if (mapping.domain_index == domain_index and
                    (mapping.storages.len != 0 or mapping.symbolic_pointees.len != 0))
                    return .{ .domain = .{ .route = path, .handle = value, .mapping = mapping } };
            }
        }
        return .unresolved;
    }
    fn bindReference(value: facts.ValueFacts, projections: []const facts.Projection) Target {
        if (value.referenced_place == null and value.symbolic_pointees.len == 0 and value.mutation_places.len == 0)
            return .unresolved;
        for (projections) |projection| if (projection == .dereference or projection == .variant)
            return .unresolved;
        return .{ .reference = .{ .value = value, .projections = projections } };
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
        try std.testing.expect(expected.referenced_place.?.eql(row.target.reference.value.referenced_place.?));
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
    try std.testing.expectEqualSlices(facts.SymbolicPointeeId, &.{identity}, call.access(0).target.reference.value.symbolic_pointees);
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
    const read = call.access(0).target.reference.value;
    const write = call.access(1).target.reference.value;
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
    const value = call.access(0).target.reference.value;
    try std.testing.expectEqualSlices(facts.Place, &candidates, value.mutation_places);
    try std.testing.expect(value.referenced_place == null);
    try std.testing.expect(value.reference_target_incomplete);
}

test "callee-local condition agrees with enumerated compatible argument choices" {
    const allocator = std.testing.allocator;
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const left = try context.variable(@enumFromInt(0));
    const right = try context.variable(@enumFromInt(1));
    const condition = try context.select(left, try context.select(right, .no, .yes), right);
    const nodes = context.nodes.count();

    var scratch: std.AutoHashMapUnmanaged(decision.Formula, decision.Context.Truth) = .empty;
    defer scratch.deinit(allocator);
    const tags = [_]?u32{ null, 0, 1 };
    for (tags) |first| {
        for (tags) |second| {
            const input: EntryChoices = .{
                .predicates = &.{ .{ .input_index = 0, .variant = 1 }, .{ .input_index = 1, .variant = 1 } },
                .arguments = &.{ .{ .known_choice_variant = first }, .{ .known_choice_variant = second } },
            };
            var may_be_true = false;
            var may_be_false = false;
            for ([_]u32{ 0, 1 }) |a| {
                for ([_]u32{ 0, 1 }) |b| {
                    if (first != null and first.? != a or second != null and second.? != b) continue;
                    if (a != b) may_be_true = true else may_be_false = true;
                }
            }
            const expected: decision.Context.Truth =
                if (may_be_true and may_be_false) .either else if (may_be_true) .yes else .no;
            try std.testing.expectEqual(expected, try context.evaluatePartial(condition, input, &scratch, allocator));
        }
    }
    try std.testing.expectEqual(nodes, context.nodes.count());
}

test "deferred domain selection retains handle observation and traversal requirements" {
    const slot: facts.Place = .{ .root = @enumFromInt(3) };
    const payload: facts.Place = .{ .root = @enumFromInt(1) };
    const historical: facts.ValidityRootId = @enumFromInt(7);
    const handle: facts.ValueFacts = .{
        .dependencies = &.{.{ .root = historical }},
        .domains = &.{.{
            .domain_index = 2,
            .storages = &.{payload},
            .traversals = &.{.{ .slot = slot, .target = payload }},
            .required_reads = &.{.{ .place = slot }},
        }},
    };
    const summary: facts.SafetySummary = .{ .input_accesses = &.{
        .{ .target = .{ .input_index = 0, .projections = &.{.{ .field = 4 }}, .storage_domain = 2 }, .mode = .write },
        .{ .target = .{ .input_index = 0, .projections = &.{.{ .field = 4 }}, .storage_domain = 3 }, .mode = .read },
    } };
    const call: Call = .{ .summary = &summary, .arguments = &.{.{ .fields = &.{.{ .index = 4, .value = &handle }} }} };
    const captured = call.access(0).target.domain;
    try std.testing.expectEqual(historical, captured.handle.dependencies[0].root);
    try std.testing.expect(captured.mapping.storages[0].eql(payload));
    try std.testing.expect(captured.mapping.traversals[0].eql(.{ .slot = slot, .target = payload }));
    try std.testing.expect(captured.mapping.required_reads[0].place.eql(slot));
    try std.testing.expect(call.access(1).target == .unresolved);
}

test "typed routes distinguish implicit reference roots from copied fields" {
    const allocator = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(allocator);
    const copy_type: graph.GlobalTypeId = @enumFromInt(0);
    const pointer_type: graph.GlobalTypeId = @enumFromInt(1);
    try semantic.types.appendSlice(allocator, &.{
        .{ .structural = .{ .fields = .{ .start = 0, .len = 0 } } },
        .{ .pointer = .{ .child = copy_type, .mutability = .read_write } },
    });
    const source: @FieldType(graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    for ([_]graph.GlobalTypeId{ pointer_type, copy_type }, 0..) |ty, index| {
        try semantic.nodes.append(allocator, .{ .source = source, .ty = ty, .content = .{ .binding_use = @enumFromInt(index) } });
        try semantic.value_fields.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .value = @enumFromInt(index) });
    }

    const place: facts.Place = .{ .root = @enumFromInt(9) };
    const reference: facts.ValueFacts = .{ .referenced_place = place };
    const field: facts.Projection = .{ .field = 0 };
    const summary: facts.SafetySummary = .{ .input_accesses = &.{
        .{ .target = .{ .input_index = 0 }, .mode = .read },
        .{ .target = .{ .input_index = 0, .projections = &.{field} }, .mode = .write },
        .{ .target = .{ .input_index = 1, .projections = &.{field} }, .mode = .write },
        .{ .target = .{ .input_index = 1, .projections = &.{ field, .dereference, field } }, .mode = .write },
    } };
    const call: Call = .{
        .summary = &summary,
        .arguments = &.{ reference, .{
            .referenced_place = place,
            .fields = &.{.{ .index = 0, .value = &reference }},
        } },
        .types = .{ .semantic = &semantic, .fields = &.{ @enumFromInt(0), @enumFromInt(1) } },
    };
    try std.testing.expectEqual(@as(usize, 0), call.access(0).target.reference.projections.len);
    for ([_]usize{ 1, 3 }) |row| {
        const bound = call.access(row).target.reference;
        try std.testing.expect(bound.value.referenced_place.?.eql(place));
        try std.testing.expectEqual(@as(usize, 1), bound.projections.len);
        try std.testing.expect(bound.projections[0].eql(field));
    }
    try std.testing.expect(call.access(2).target == .unresolved);
}
