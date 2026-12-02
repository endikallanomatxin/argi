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

    fn copyReference(self: *Store, allocator: std.mem.Allocator, from: Place, into: Place) !void {
        const value = self.cells.items[self.get(from) orelse return error.Vacant].value;
        if (value != .reference) return error.ExpectedReference;
        try self.initialize(allocator, into, value);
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
                    try std.testing.expect(places[initial_target].eql(try state.read(saved)));
                } else {
                    try std.testing.expectError(error.Stale, state.read(saved));
                }
                if (captured) |observation| {
                    if (generations[observation.target] == observation.generation) {
                        try std.testing.expect(places[observation.target].eql(try state.read(handle)));
                    } else {
                        try std.testing.expectError(error.Stale, state.read(handle));
                    }
                } else {
                    try std.testing.expectError(error.Vacant, state.read(handle));
                }
            }
        }
    }
}
