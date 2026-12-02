//! Exact-place fragment used to evaluate a sparse safety store. All live
//! observations reside in values in the store, including temporary operands.
const std = @import("std");
const Place = @import("facts.zig").Place;

const Value = union(enum) {
    owner,
    reference: struct { target: Place, live: bool = true },
};

const Store = struct {
    cells: std.ArrayList(Cell) = .empty,

    const Cell = struct { place: Place, value: Value };

    fn get(self: Store, place: Place) ?usize {
        for (self.cells.items, 0..) |cell, index| {
            if (cell.place.eql(place)) return index;
        }
        return null;
    }

    fn initialize(self: *Store, allocator: std.mem.Allocator, place: Place, value: Value) !void {
        for (self.cells.items) |cell| {
            if (cell.place.mayOverlap(place)) return error.Occupied;
        }
        try self.cells.append(allocator, .{ .place = place, .value = value });
    }

    fn observe(self: *Store, allocator: std.mem.Allocator, target: Place, into: Place) !void {
        if (self.get(target) == null) return error.Vacant;
        try self.initialize(allocator, into, .{ .reference = .{ .target = target } });
    }

    fn retire(self: *Store, place: Place) void {
        for (self.cells.items) |*cell| {
            if (cell.value == .reference and cell.value.reference.target.mayOverlap(place))
                cell.value.reference.live = false;
        }
    }

    fn move(self: *Store, source: Place, destination: Place) !void {
        if (source.mayOverlap(destination)) return error.UnresolvedOverlap;
        const index = self.get(source) orelse return error.Vacant;
        for (self.cells.items) |cell| {
            if (cell.place.mayOverlap(destination)) return error.Occupied;
        }
        self.retire(source);
        self.cells.items[index].place = destination;
    }

    fn read(self: Store, handle: Place) !Place {
        const value = self.cells.items[self.get(handle) orelse return error.Vacant].value;
        if (value != .reference) return error.ExpectedReference;
        if (!value.reference.live) return error.Stale;
        return value.reference.target;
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
            try std.testing.expectError(error.Stale, state.read(saved));
        } else {
            try std.testing.expect(observed.eql(try state.read(saved)));
        }
        try std.testing.expect(source.eql(try state.read(renewed)));
    }
}
