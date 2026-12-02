//! Exact-place fragment used to evaluate a sparse safety store. All live
//! observations reside in values in the store, including temporary operands.
const std = @import("std");
const Graph = @import("../global/graph.zig");
const Place = @import("facts.zig").Place;

const Observation = struct {
    region: ?Place,
    exact: bool = true,
    live: bool = true,

    fn join(self: Observation, other: Observation) Observation {
        const live = self.live and other.live;
        const left = self.region orelse return .{ .region = null, .exact = false, .live = live };
        const right = other.region orelse return .{ .region = null, .exact = false, .live = live };
        if (left.root != right.root) return .{ .region = null, .exact = false, .live = live };
        var common: usize = 0;
        for (left.projections[0..@min(left.projections.len, right.projections.len)], right.projections[0..@min(left.projections.len, right.projections.len)]) |a, b| {
            if (!a.eql(b)) break;
            common += 1;
        }
        return .{
            .region = .{ .root = left.root, .projections = left.projections[0..common] },
            .exact = self.exact and other.exact and common == left.projections.len and common == right.projections.len,
            .live = live,
        };
    }
};

const Value = union(enum) {
    owner,
    reference: Observation,
};

const Store = struct {
    cells: std.ArrayList(Cell) = .empty,
    graph: ?*const Graph.GlobalSemanticGraph = null,
    loans: []const Loan = &.{},

    const Loan = struct { region: Place, mode: enum { shared, exclusive } };

    const Cell = struct { place: Place, value: Value, definite: bool = true };

    fn overlaps(self: Store, left: Place, right: Place) bool {
        if (self.graph) |graph| return @import("access_bounds.zig").storageMayOverlap(graph, left, right);
        // Oracle tests without a graph use regular record layouts.
        return left.mayOverlap(right);
    }

    fn requireAccess(self: Store, place: Place, write: bool) !void {
        for (self.loans) |loan| {
            if ((write or loan.mode == .exclusive) and self.overlaps(loan.region, place))
                return error.AccessReserved;
        }
    }

    fn get(self: Store, place: Place) ?usize {
        for (self.cells.items, 0..) |cell, index| {
            if (cell.place.eql(place)) return index;
        }
        return null;
    }

    fn exactType(self: Store, place: Place) !?Graph.GlobalTypeId {
        for (place.projections) |projection| {
            if (projection == .dynamic_index or projection == .dereference)
                return error.UnresolvedPlace;
        }
        const graph = self.graph orelse return null;
        if (@intFromEnum(place.root) >= graph.bindings.items.len or graph.isBindingTypeUnresolved(place.root))
            return error.UnresolvedPlace;
        var ty = graph.binding(place.root).ty;
        for (place.projections) |projection| {
            ty = @import("value_shape.zig").projectedType(graph, ty, projection) orelse return error.UnresolvedPlace;
        }
        return ty;
    }

    fn initialize(self: *Store, allocator: std.mem.Allocator, place: Place, value: Value) !void {
        _ = try self.exactType(place);
        try self.requireAccess(place, true);
        for (self.cells.items) |cell| {
            if (self.overlaps(cell.place, place)) return error.Occupied;
        }
        try self.cells.append(allocator, .{ .place = place, .value = value });
    }

    fn observe(self: *Store, allocator: std.mem.Allocator, target: Place, into: Place) !void {
        try self.requireAccess(target, false);
        const index = self.get(target) orelse return error.Vacant;
        if (!self.cells.items[index].definite) return error.MaybeVacant;
        try self.address(allocator, target, into);
    }

    fn address(self: *Store, allocator: std.mem.Allocator, target: Place, into: Place) !void {
        _ = try self.exactType(target);
        try self.initialize(allocator, into, .{ .reference = .{ .region = target } });
    }

    fn copyReference(self: *Store, allocator: std.mem.Allocator, from: Place, into: Place) !void {
        try self.requireAccess(from, false);
        const cell = self.cells.items[self.get(from) orelse return error.Vacant];
        if (!cell.definite) return error.MaybeVacant;
        const value = cell.value;
        if (value != .reference) return error.ExpectedReference;
        try self.initialize(allocator, into, value);
    }

    fn retire(self: *Store, place: Place) void {
        for (self.cells.items) |*cell| {
            if (cell.value != .reference) continue;
            const observation = &cell.value.reference;
            if (observation.region) |target| {
                if (!self.overlaps(target, place)) continue;
            }
            observation.live = false;
        }
    }

    fn checkMove(self: Store, source: Place, destination: Place) !usize {
        const source_type = try self.exactType(source);
        const destination_type = try self.exactType(destination);
        if (self.overlaps(source, destination)) return error.UnresolvedOverlap;
        try self.requireAccess(source, true);
        try self.requireAccess(destination, true);
        if (self.graph) |graph| {
            if (!@import("../global/types.zig").equal(graph, source_type.?, destination_type.?))
                return error.IncompatiblePlaces;
        }
        const index = self.get(source) orelse return error.Vacant;
        if (!self.cells.items[index].definite) return error.MaybeVacant;
        for (self.cells.items) |cell| {
            if (self.overlaps(cell.place, destination)) return error.Occupied;
        }
        return index;
    }

    fn move(self: *Store, source: Place, destination: Place) !void {
        const index = try self.checkMove(source, destination);
        self.retire(source);
        self.cells.items[index].place = destination;
    }

    /// Keep a cell if either branch can occupy it. A reference is usable
    /// only when present and live on every incoming path.
    fn join(self: *Store, allocator: std.mem.Allocator, other: Store) !void {
        if (self.graph != other.graph or self.loans.ptr != other.loans.ptr or self.loans.len != other.loans.len)
            return error.DifferentStorageShape;
        var merged: Store = .{ .graph = self.graph, .loans = self.loans, .cells = try self.cells.clone(allocator) };
        errdefer merged.cells.deinit(allocator);
        for (merged.cells.items) |*cell| {
            const peer = other.cells.items[
                other.get(cell.place) orelse {
                    cell.definite = false;
                    continue;
                }
            ];
            cell.definite = cell.definite and peer.definite;
            if (std.meta.activeTag(cell.value) != std.meta.activeTag(peer.value))
                return error.DifferentStorageShape;
            if (cell.value == .reference)
                cell.value.reference = cell.value.reference.join(peer.value.reference);
        }
        for (other.cells.items) |cell| {
            if (self.get(cell.place) != null) continue;
            var optional = cell;
            optional.definite = false;
            try merged.cells.append(allocator, optional);
        }
        self.cells.deinit(allocator);
        self.* = merged;
    }

    fn resolveReference(self: Store, handle: Place) !?Place {
        try self.requireAccess(handle, false);
        const cell = self.cells.items[self.get(handle) orelse return error.Vacant];
        if (!cell.definite) return error.MaybeVacant;
        const value = cell.value;
        if (value != .reference) return error.ExpectedReference;
        if (!value.reference.live) return error.NotDefinitelyLive;
        return if (value.reference.exact) value.reference.region else null;
    }
};

test "safety sparse store keeps only extant observations across repeated replacement" {
    const allocator = std.testing.allocator;
    const source: Place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} };
    const disjoint: Place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 1 }} };
    const destination: Place = .{ .root = @enumFromInt(1), .projections = &.{.{ .static_index = 0 }} };
    const saved: Place = .{ .root = @enumFromInt(2) };
    const renewed: Place = .{ .root = @enumFromInt(3) };

    // The overlap oracle for this fragment assumes regular record layout.
    // Unknown or overlapping layouts must be resolved before exact updates.
    for ([_]bool{ false, true }) |aliases| {
        var state: Store = .{};
        defer state.cells.deinit(allocator);
        const observed = if (aliases) source else disjoint;
        try state.initialize(allocator, source, .owner);
        try state.initialize(allocator, disjoint, .owner);
        try state.observe(allocator, observed, saved);
        for (0..100) |_| {
            try state.move(source, destination);
            try state.move(destination, source);
        }
        try state.observe(allocator, source, renewed);
        try std.testing.expectEqual(@as(usize, 4), state.cells.items.len);
        if (aliases) {
            try std.testing.expectError(error.NotDefinitelyLive, state.resolveReference(saved));
        } else {
            try std.testing.expect(observed.eql((try state.resolveReference(saved)).?));
        }
        try std.testing.expect(source.eql((try state.resolveReference(renewed)).?));
    }
}

test "safety sparse store agrees with explicit generations on bounded traces" {
    const allocator = std.testing.allocator;
    const places = [_]Place{
        .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} },
        .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 1 }} },
    };
    const handle: Place = .{ .root = @enumFromInt(1) };
    const saved: Place = .{ .root = @enumFromInt(2) };
    const Operation = enum { skip, forward, backward, capture, copy_saved };
    const variants = std.enums.values(Operation);
    for (0..2) |initial_target| {
        for (0..std.math.pow(usize, variants.len, 5)) |sequence| {
            var state: Store = .{};
            defer state.cells.deinit(allocator);
            try state.initialize(allocator, places[initial_target], .owner);
            try state.observe(allocator, places[initial_target], saved);

            var occupied = initial_target;
            var generations = [2]usize{ 0, 0 };
            var captured: ?struct { target: usize, generation: usize } = null;
            var encoding = sequence;
            for (0..5) |_| {
                const operation = variants[encoding % variants.len];
                encoding /= variants.len;
                switch (operation) {
                    .skip => {},
                    .forward, .backward => {
                        const from: usize = if (operation == .forward) 0 else 1;
                        const to = 1 - from;
                        if (occupied == from) {
                            try state.move(places[from], places[to]);
                            generations[from] += 1;
                            occupied = to;
                        } else {
                            try std.testing.expectError(error.Vacant, state.move(places[from], places[to]));
                        }
                    },
                    .copy_saved => {
                        if (captured == null) {
                            try state.copyReference(allocator, saved, handle);
                            captured = .{ .target = initial_target, .generation = 0 };
                        } else {
                            try std.testing.expectError(error.Occupied, state.copyReference(allocator, saved, handle));
                        }
                    },
                    .capture => {
                        if (captured == null) {
                            try state.observe(allocator, places[occupied], handle);
                            captured = .{ .target = occupied, .generation = generations[occupied] };
                        } else {
                            try std.testing.expectError(error.Occupied, state.observe(allocator, places[occupied], handle));
                        }
                    },
                }
                try std.testing.expect(state.get(places[occupied]) != null);
                try std.testing.expect(state.get(places[1 - occupied]) == null);
                if (generations[initial_target] == 0) {
                    try std.testing.expect(places[initial_target].eql((try state.resolveReference(saved)).?));
                } else {
                    try std.testing.expectError(error.NotDefinitelyLive, state.resolveReference(saved));
                }
                if (captured) |observation| {
                    if (generations[observation.target] == observation.generation) {
                        try std.testing.expect(places[observation.target].eql((try state.resolveReference(handle)).?));
                    } else {
                        try std.testing.expectError(error.NotDefinitelyLive, state.resolveReference(handle));
                    }
                } else {
                    try std.testing.expectError(error.Vacant, state.resolveReference(handle));
                }
            }
        }
    }
}

test "safety sparse store joins conditional retirement without reviving observations" {
    const allocator = std.testing.allocator;
    const source: Place = .{ .root = @enumFromInt(0) };
    const temporary: Place = .{ .root = @enumFromInt(1) };
    const saved: Place = .{ .root = @enumFromInt(2) };
    const fresh: Place = .{ .root = @enumFromInt(3) };
    var unchanged: Store = .{};
    defer unchanged.cells.deinit(allocator);
    try unchanged.initialize(allocator, source, .owner);
    try unchanged.observe(allocator, source, saved);

    var replaced: Store = .{ .cells = try unchanged.cells.clone(allocator) };
    defer replaced.cells.deinit(allocator);
    try replaced.move(source, temporary);
    var conditional: Store = .{ .cells = try unchanged.cells.clone(allocator) };
    defer conditional.cells.deinit(allocator);
    try conditional.join(allocator, replaced);
    try std.testing.expectError(error.MaybeVacant, conditional.observe(allocator, source, fresh));
    try std.testing.expectError(error.MaybeVacant, conditional.move(source, fresh));
    try std.testing.expectError(error.Occupied, conditional.initialize(allocator, temporary, .owner));
    try std.testing.expectError(error.NotDefinitelyLive, conditional.resolveReference(saved));
    try std.testing.expect(source.eql((try unchanged.resolveReference(saved)).?));
    try replaced.move(temporary, source);

    try unchanged.join(allocator, replaced);
    try unchanged.join(allocator, unchanged);
    try std.testing.expectError(error.NotDefinitelyLive, unchanged.resolveReference(saved));
    try unchanged.observe(allocator, source, fresh);
    try std.testing.expect(source.eql((try unchanged.resolveReference(fresh)).?));
}

test "safety sparse store keeps validity independently of exact reference targets" {
    const allocator = std.testing.allocator;
    const first: Place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} };
    const second: Place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 1 }} };
    const unrelated: Place = .{ .root = @enumFromInt(1) };
    const handle: Place = .{ .root = @enumFromInt(2) };
    const destination: Place = .{ .root = @enumFromInt(3) };
    var left: Store = .{};
    defer left.cells.deinit(allocator);
    try left.initialize(allocator, first, .owner);
    try left.initialize(allocator, second, .owner);
    try left.initialize(allocator, unrelated, .owner);
    var right: Store = .{ .cells = try left.cells.clone(allocator) };
    defer right.cells.deinit(allocator);
    try left.observe(allocator, first, handle);
    try right.observe(allocator, second, handle);

    try left.join(allocator, right);
    try std.testing.expectEqual(@as(?Place, null), try left.resolveReference(handle));
    try left.move(unrelated, destination);
    try std.testing.expectEqual(@as(?Place, null), try left.resolveReference(handle));
    try left.move(first, unrelated);
    try std.testing.expectError(error.NotDefinitelyLive, left.resolveReference(handle));
}

test "safety sparse store region join covers concrete destinations under retirement" {
    const places = [_]Place{
        .{ .root = @enumFromInt(0) },
        .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} },
        .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 1 }} },
        .{ .root = @enumFromInt(0), .projections = &.{ .{ .field = 1 }, .{ .static_index = 0 } } },
        .{ .root = @enumFromInt(1) },
    };
    for (places) |first| for (places) |second| for (places) |third| {
        for (0..8) |bits| {
            const a: Observation = .{ .region = first, .live = bits & 1 != 0 };
            const b: Observation = .{ .region = second, .live = bits & 2 != 0 };
            const c: Observation = .{ .region = third, .live = bits & 4 != 0 };
            try std.testing.expectEqualDeep(a, a.join(a));
            try std.testing.expectEqualDeep(a.join(b), b.join(a));
            const joined = a.join(b).join(c);
            try std.testing.expectEqualDeep(joined, a.join(b.join(c)));

            for (places) |retired| {
                const handle: Place = .{ .root = @enumFromInt(2) };
                var cell: Store.Cell = .{ .place = handle, .value = .{ .reference = joined } };
                var store: Store = .{ .cells = .{ .items = @as(*[1]Store.Cell, &cell), .capacity = 1 } };
                store.retire(retired);
                const guarantees_live = cell.value.reference.live;
                const all_concrete_live = a.live and b.live and c.live and
                    !first.mayOverlap(retired) and !second.mayOverlap(retired) and !third.mayOverlap(retired);
                try std.testing.expect(!guarantees_live or all_concrete_live);
            }
        }
    };
}

// A symbolic execution over a two-place interface. The first move fixes
// entry obligations. Later moves read the updated occupancy and accumulate
// retirement independently of where the value ends up.
pub const MoveEffect = struct {
    entry_owner: u1,
    exit_owner: u1,
    retired: std.EnumSet(Operand),

    const Operand = enum(u1) { first, second };

    fn start(source: Operand) MoveEffect {
        return .{
            .entry_owner = @intFromEnum(source),
            .exit_owner = 1 - @intFromEnum(source),
            .retired = std.EnumSet(Operand).initOne(source),
        };
    }

    fn then(self: MoveEffect, next: MoveEffect) !MoveEffect {
        if (next.entry_owner != self.exit_owner) return error.Vacant;
        return .{
            .entry_owner = self.entry_owner,
            .exit_owner = next.exit_owner,
            .retired = self.retired.unionWith(next.retired),
        };
    }

    fn swapped(self: MoveEffect) MoveEffect {
        var retired = std.EnumSet(Operand).initEmpty();
        if (self.retired.contains(.first)) retired.insert(.second);
        if (self.retired.contains(.second)) retired.insert(.first);
        return .{
            .entry_owner = 1 - self.entry_owner,
            .exit_owner = 1 - self.exit_owner,
            .retired = retired,
        };
    }

    fn append(self: *MoveEffect, source: Operand) !void {
        self.* = try self.then(start(source));
    }

    pub fn inferFunction(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalFunctionId) !?MoveEffect {
        const input = try moveFunctionInterface(graph, id);
        return infer(graph, input.body, input.formals);
    }

    fn infer(graph: *const Graph.GlobalSemanticGraph, body: Graph.GlobalBlockId, formals: [2]Graph.GlobalBindingId) !?MoveEffect {
        if (formals[0] == formals[1]) return error.UnresolvedOverlap;
        const block = graph.blocks.items[@intFromEnum(body)];
        const statements = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
        const tail = if (block.ret_val) |id|
            if (statements.len != 0 and statements[statements.len - 1] == id) null else id
        else
            null;
        var result: ?MoveEffect = null;
        for (0..statements.len + @intFromBool(tail != null)) |ordinal| {
            const id = if (ordinal < statements.len) statements[ordinal] else tail.?;
            const operands = try moveOperands(graph, id);
            const index = std.mem.indexOfScalar(Graph.GlobalBindingId, &formals, operands[0]) orelse return error.UnsupportedBody;
            if (operands[1] != formals[1 - index]) return error.UnsupportedBody;
            const move = start(@enumFromInt(index));
            result = if (result) |previous| try previous.then(move) else move;
        }
        return result;
    }

    fn applyCall(self: MoveEffect, state: *Store, graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalNodeId, callee: Graph.GlobalFunctionId) !void {
        const node = graph.node(id).content;
        if (node != .function_call or node.function_call.callee != callee or node.function_call.callee_value != null)
            return error.UnsupportedBody;
        const function = graph.function(callee);
        if (function.input.len != 2 or function.output.len != 0) return error.UnsupportedBody;
        const input = graph.node(node.function_call.input).content;
        if (input != .struct_value_literal or input.struct_value_literal.fields.len != 2 or input.struct_value_literal.assumed_fields.len != 0)
            return error.UnsupportedBody;
        const fields = input.struct_value_literal.fields;
        var handles: [2]Place = undefined;
        for (graph.value_fields.items[fields.start..][0..2], &handles, 0..) |field, *handle, index| {
            const value = graph.node(field.value);
            if (value.content != .binding_use) return error.UnsupportedBody;
            const ty = value.ty orelse return error.UnsupportedBody;
            const formal = graph.fields.items[function.input.start + index].ty;
            const types = @import("../global/types.zig");
            if (!types.equal(graph, ty, formal)) return error.UnsupportedBody;
            const pointer = graph.semanticType(ty);
            if (pointer != .pointer or pointer.pointer.mutability != .read_write)
                return error.AccessReserved;
            handle.* = .{ .root = value.content.binding_use };
        }
        return self.applyThroughReferences(state, handles);
    }

    fn applyThroughReferences(self: MoveEffect, state: *Store, handles: [2]Place) !void {
        const source = try state.resolveReference(handles[self.entry_owner]) orelse return error.UnresolvedPlace;
        const destination = try state.resolveReference(handles[1 - self.entry_owner]) orelse return error.UnresolvedPlace;
        var operands: [2]Place = undefined;
        operands[self.entry_owner] = source;
        operands[1 - self.entry_owner] = destination;
        return self.apply(state, operands);
    }

    fn apply(self: MoveEffect, state: *Store, operands: [2]Place) !void {
        const index = try state.checkMove(operands[self.entry_owner], operands[1 - self.entry_owner]);
        var retired = self.retired.iterator();
        while (retired.next()) |operand| state.retire(operands[@intFromEnum(operand)]);
        state.cells.items[index].place = operands[self.exit_owner];
    }
};

pub fn moveFunctionInterface(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalFunctionId) !struct { body: Graph.GlobalBlockId, formals: [2]Graph.GlobalBindingId } {
    const function = graph.function(id);
    const body = function.body orelse return error.UnsupportedBody;
    if (function.output.len != 0 or function.input.len != function.input_bindings.len) return error.UnsupportedBody;
    var formals: [2]Graph.GlobalBindingId = undefined;
    var count: usize = 0;
    const inputs = graph.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
    for (inputs) |binding| {
        const ty = graph.semanticType(graph.binding(binding).ty);
        if (ty != .pointer or ty.pointer.mutability != .read_write) continue;
        if (count == formals.len) return error.UnsupportedBody;
        formals[count] = binding;
        count += 1;
    }
    if (count != formals.len) return error.UnsupportedBody;
    return .{ .body = body, .formals = formals };
}

pub fn moveOperands(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalNodeId) ![2]Graph.GlobalBindingId {
    const statement = graph.node(id).content;
    return switch (statement) {
        .assignment => |assignment| blk: {
            const value = graph.node(assignment.value).content;
            if (value != .move_value) return error.UnsupportedBody;
            const source = graph.node(value.move_value).content;
            if (source != .binding_use) return error.UnsupportedBody;
            break :blk .{ source.binding_use, assignment.binding };
        },
        .function_call => |call| blk: {
            if (call.callee_value != null or graph.function(call.callee).safety_primitive != .relocate)
                return error.UnsupportedBody;
            const input = graph.node(call.input).content;
            if (input != .struct_value_literal or input.struct_value_literal.fields.len != 2 or input.struct_value_literal.assumed_fields.len != 0)
                return error.UnsupportedBody;
            const start_index = input.struct_value_literal.fields.start;
            var bindings: [2]Graph.GlobalBindingId = undefined;
            for (graph.value_fields.items[start_index..][0..2], &bindings) |field, *binding| {
                const argument = graph.node(field.value).content;
                if (argument != .binding_use) return error.UnsupportedBody;
                binding.* = argument.binding_use;
            }
            break :blk bindings;
        },
        else => return error.UnsupportedBody,
    };
}

test "safety sparse store reduced effect preserves retirement and alias obligations" {
    const allocator = std.testing.allocator;
    const source: Place = .{ .root = @enumFromInt(0) };
    const temporary: Place = .{ .root = @enumFromInt(1) };
    const saved: Place = .{ .root = @enumFromInt(2) };
    const field: Place = .{ .root = source.root, .projections = &.{.{ .field = 0 }} };
    for (1..9) |count| {
        for ([_][2]Place{ .{ source, temporary }, .{ source, source }, .{ temporary, source }, .{ source, field } }) |operands| {
            for (0..4) |occupied| {
                var direct: Store = .{};
                defer direct.cells.deinit(allocator);
                if (occupied & 1 != 0) {
                    try direct.initialize(allocator, source, .owner);
                    try direct.observe(allocator, source, saved);
                }
                if (occupied & 2 != 0) try direct.initialize(allocator, temporary, .owner);
                var summarized: Store = .{ .cells = try direct.cells.clone(allocator) };
                defer summarized.cells.deinit(allocator);
                const direct_result: anyerror!void = blk: {
                    for (0..count) |step| {
                        const from = step % 2;
                        direct.move(operands[from], operands[1 - from]) catch |err| break :blk err;
                    }
                    break :blk {};
                };
                var effect = MoveEffect.start(.first);
                for (1..count) |step| try effect.append(if (step % 2 == 0) .first else .second);
                const summary_result: anyerror!void = effect.apply(&summarized, operands);
                try std.testing.expectEqual(direct_result, summary_result);
                try std.testing.expectEqualDeep(direct.cells.items, summarized.cells.items);
            }
        }
    }
}

test "safety sparse store composes reduced effects in caller operand order" {
    const forward = MoveEffect.start(.first);
    const backward = forward.swapped();
    try std.testing.expectError(error.Vacant, forward.then(forward));
    try std.testing.expectEqualDeep(forward, backward.swapped());
    const round_trip = try forward.then(backward);
    try std.testing.expectEqualDeep(round_trip, try round_trip.then(round_trip));
    try std.testing.expectEqualDeep(try (try forward.then(backward)).then(forward), try forward.then(try backward.then(forward)));

    for (2..17) |length| {
        var direct = forward;
        for (1..length) |step| try direct.append(if (step % 2 == 0) .first else .second);
        for (1..length) |split| {
            var prefix = forward;
            for (1..split) |step| try prefix.append(if (step % 2 == 0) .first else .second);
            var suffix = forward;
            for (1..length - split) |step| try suffix.append(if (step % 2 == 0) .first else .second);
            const composed = try prefix.then(if (split % 2 == 0) suffix else suffix.swapped());
            try std.testing.expectEqualDeep(direct, composed);
        }
    }
}

test "safety sparse store infers move effects from semantic graph bodies" {
    const allocator = std.testing.allocator;
    var graph: Graph.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const location: @FieldType(Graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const operands: [2]Graph.GlobalBindingId = .{ @enumFromInt(0), @enumFromInt(1) };
    for (operands, 0..) |source, index| {
        const node: u32 = @intCast(graph.nodes.items.len);
        try graph.nodes.appendSlice(allocator, &.{
            .{ .source = location, .ty = null, .content = .{ .binding_use = source } },
            .{ .source = location, .ty = null, .content = .{ .move_value = @enumFromInt(node) } },
            .{ .source = location, .ty = null, .content = .{ .assignment = .{ .binding = operands[1 - index], .value = @enumFromInt(node + 1) } } },
        });
        try graph.node_refs.append(allocator, @enumFromInt(node + 2));
    }
    try graph.blocks.append(allocator, .{ .nodes = .{ .start = 0, .len = 2 } });
    const body: Graph.GlobalBlockId = @enumFromInt(0);
    const effect = (try MoveEffect.infer(&graph, body, operands)).?;
    const forward = MoveEffect.start(.first);
    try std.testing.expectEqualDeep(try forward.then(forward.swapped()), effect);
    try std.testing.expectEqualDeep(effect.swapped(), (try MoveEffect.infer(&graph, body, .{ operands[1], operands[0] })).?);
    graph.node_refs.items[1] = graph.node_refs.items[0];
    try std.testing.expectError(error.Vacant, MoveEffect.infer(&graph, body, operands));
}

test "safety sparse store rejects moves between overlapping union fields" {
    const allocator = std.testing.allocator;
    var graph: Graph.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const location: @FieldType(Graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const name: @FieldType(Graph.ValueField, "name") = .{ .start = 0, .len = 0 };
    try graph.types.appendSlice(allocator, &.{
        .{ .builtin = .UInt8 },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 2 }, .layout = .c_union } },
    });
    for (0..2) |_| try graph.fields.append(allocator, .{ .name = name, .source = location, .ty = @enumFromInt(0) });
    try graph.bindings.append(allocator, .{ .name = name, .source = location, .ty = @enumFromInt(1), .mutability = .variable });
    const first: Place = .{ .root = @enumFromInt(0), .projections = &.{.{ .field = 0 }} };
    const second: Place = .{ .root = first.root, .projections = &.{.{ .field = 1 }} };
    var store: Store = .{ .graph = &graph };
    defer store.cells.deinit(allocator);
    try store.initialize(allocator, first, .owner);
    try std.testing.expectError(error.UnresolvedOverlap, MoveEffect.start(.first).apply(&store, .{ first, second }));
    try std.testing.expectError(error.Occupied, store.initialize(allocator, second, .owner));
    const missing_field: Place = .{ .root = first.root, .projections = &.{.{ .field = 2 }} };
    try std.testing.expectError(error.UnresolvedPlace, store.move(first, missing_field));
    const unresolved: Place = .{ .root = first.root, .projections = &.{.dynamic_index} };
    try std.testing.expectError(error.UnresolvedPlace, store.initialize(allocator, unresolved, .owner));
    try std.testing.expectEqual(@as(usize, 1), store.cells.items.len);
}

test "safety sparse store separates loan authority from live custody" {
    const allocator = std.testing.allocator;
    const source: Place = .{ .root = @enumFromInt(0) };
    const destination: Place = .{ .root = @enumFromInt(1) };
    const handle: Place = .{ .root = @enumFromInt(2) };
    var store: Store = .{};
    defer store.cells.deinit(allocator);
    try store.initialize(allocator, source, .owner);
    try store.observe(allocator, source, handle);

    const loan: Store.Loan = .{ .region = source, .mode = .shared };
    store.loans = &.{loan};
    try std.testing.expectError(error.AccessReserved, store.move(source, destination));
    try std.testing.expectError(error.AccessReserved, MoveEffect.start(.first).apply(&store, .{ source, destination }));
    try std.testing.expect(source.eql((try store.resolveReference(handle)).?));

    store.loans = &.{};
    try MoveEffect.start(.first).apply(&store, .{ source, destination });
    try std.testing.expectError(error.NotDefinitelyLive, store.resolveReference(handle));
}

test "safety sparse store applies move effects through evaluated handles" {
    const allocator = std.testing.allocator;
    const source: Place = .{ .root = @enumFromInt(0) };
    const destination: Place = .{ .root = @enumFromInt(1) };
    const source_handle: Place = .{ .root = @enumFromInt(2) };
    const destination_handle: Place = .{ .root = @enumFromInt(3) };
    var store: Store = .{};
    defer store.cells.deinit(allocator);
    try store.initialize(allocator, source, .owner);
    try store.observe(allocator, source, source_handle);
    try store.address(allocator, destination, destination_handle);
    var graph: Graph.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const location: @FieldType(Graph.Node, "source") = .{ .file_index = 0, .offset = 0 };
    const name: @FieldType(Graph.ValueField, "name") = .{ .start = 0, .len = 0 };
    const callee: Graph.GlobalFunctionId = @enumFromInt(0);
    const pointer: Graph.GlobalTypeId = @enumFromInt(1);
    try graph.types.appendSlice(allocator, &.{
        .{ .builtin = .UInt8 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_write } },
    });
    try graph.functions.append(allocator, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 0, .len = 0 },
    });
    for ([_]Place{ source_handle, destination_handle }, 0..) |handle, index| {
        try graph.fields.append(allocator, .{ .name = name, .source = location, .ty = pointer });
        try graph.value_fields.append(allocator, .{ .name = name, .value = @enumFromInt(index) });
        try graph.nodes.append(allocator, .{ .source = location, .ty = pointer, .content = .{ .binding_use = handle.root } });
    }
    try graph.nodes.appendSlice(allocator, &.{
        .{ .source = location, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 2 } } } },
        .{ .source = location, .ty = null, .content = .{ .function_call = .{ .callee = callee, .input = @enumFromInt(2) } } },
    });
    const call: Graph.GlobalNodeId = @enumFromInt(3);
    const relocation: Graph.GlobalFunctionId = @enumFromInt(1);
    try graph.functions.append(allocator, .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 0, .len = 0 },
        .safety_primitive = .relocate,
    });
    try graph.nodes.append(allocator, .{ .source = location, .ty = null, .content = .{ .function_call = .{ .callee = relocation, .input = @enumFromInt(2) } } });
    try graph.node_refs.append(allocator, @enumFromInt(4));
    try graph.blocks.append(allocator, .{ .nodes = .{ .start = 0, .len = 1 } });
    graph.functions.items[0].body = @enumFromInt(0);
    const effect = (try MoveEffect.infer(&graph, graph.function(callee).body.?, .{ source_handle.root, destination_handle.root })).?;

    graph.types.items[1].pointer.mutability = .read_only;
    try std.testing.expectError(error.AccessReserved, effect.applyCall(&store, &graph, call, callee));
    graph.types.items[1].pointer.mutability = .read_write;

    try std.testing.expectError(error.UnresolvedOverlap, effect.applyThroughReferences(&store, .{ source_handle, source_handle }));
    store.loans = &.{.{ .region = destination, .mode = .shared }};
    try std.testing.expectError(error.AccessReserved, effect.applyCall(&store, &graph, call, callee));
    store.loans = &.{};
    try effect.applyCall(&store, &graph, call, callee);
    try std.testing.expect(store.get(destination) != null);
    try std.testing.expectError(error.NotDefinitelyLive, effect.applyCall(&store, &graph, call, callee));
}
