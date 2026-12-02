//! Boundary composition experiment for independently framed finite effects.
//! Region IDs here must denote certified disjoint storage partitions.
const std = @import("std");

const Region = enum(u32) { _ };
const State = enum(u1) { vacant, occupied };
const Outcome = enum {
    vacant,
    occupied,
    abort,
    invalid_read,
    invalid_write,

    fn continues(self: Outcome) bool {
        return self == .vacant or self == .occupied;
    }
};

const Effect = struct {
    outcomes: [2]Outcome = .{ .vacant, .occupied },

    fn then(first: Effect, second: Effect) Effect {
        var result: Effect = undefined;
        for (first.outcomes, &result.outcomes) |middle, *output| {
            output.* = switch (middle) {
                .vacant => second.outcomes[@intFromEnum(State.vacant)],
                .occupied => second.outcomes[@intFromEnum(State.occupied)],
                .abort, .invalid_read, .invalid_write => middle,
            };
        }
        return result;
    }

    fn total(self: Effect) bool {
        return self.outcomes[0].continues() and self.outcomes[1].continues();
    }
};

const Boundary = struct {
    region: Region,
    effect: Effect,
};

const Builder = struct {
    boundaries: std.AutoArrayHashMapUnmanaged(Region, Effect) = .empty,

    // Total independent components cannot affect control reachability. This
    // restriction matters: two independent checks can still mask each other's
    // violations if either can stop execution. Leave those ordered.
    fn stitch(self: *Builder, allocator: std.mem.Allocator, incoming: []const Boundary) !usize {
        var seen: std.AutoHashMapUnmanaged(Region, void) = .empty;
        defer seen.deinit(allocator);
        for (incoming) |entry| {
            if (!entry.effect.total()) return error.NeedsControlDependency;
            if ((try seen.getOrPut(allocator, entry.region)).found_existing)
                return error.RequiresAliasSpecialization;
        }
        try self.boundaries.ensureUnusedCapacity(allocator, incoming.len);
        var revisited: usize = 0;
        for (incoming) |entry| {
            const seam = self.boundaries.getOrPutAssumeCapacity(entry.region);
            if (seam.found_existing) {
                seam.value_ptr.* = seam.value_ptr.then(entry.effect);
                revisited += 1;
            } else {
                seam.value_ptr.* = entry.effect;
            }
        }
        return revisited;
    }
};

test "safety effect graph composition agrees with a bounded sequential oracle" {
    const operations = [_]Effect{
        .{},
        .{ .outcomes = .{ .occupied, .occupied } },
        .{ .outcomes = .{ .vacant, .vacant } },
        .{ .outcomes = .{ .invalid_read, .occupied } },
        .{ .outcomes = .{ .vacant, .invalid_write } },
        .{ .outcomes = .{ .abort, .abort } },
    };
    for (operations) |a| for (operations) |b| for (operations) |c| {
        for (0..2) |entry| {
            var outcome: Outcome = if (entry == 0) .vacant else .occupied;
            for ([_]Effect{ a, b, c }) |operation| {
                if (!outcome.continues()) break;
                outcome = operation.outcomes[if (outcome == .vacant) 0 else 1];
            }
            try std.testing.expectEqual(outcome, a.then(b).then(c).outcomes[entry]);
            try std.testing.expectEqual(outcome, a.then(b.then(c)).outcomes[entry]);
        }
    };
}

test "safety effect graph touches one seam among thousands of independent regions" {
    const allocator = std.testing.allocator;
    var builder: Builder = .{};
    defer builder.boundaries.deinit(allocator);
    const incoming = try allocator.alloc(Boundary, 8192);
    defer allocator.free(incoming);
    const fill: Effect = .{ .outcomes = .{ .occupied, .occupied } };
    const clear: Effect = .{ .outcomes = .{ .vacant, .vacant } };
    for (incoming, 0..) |*entry, index| entry.* = .{ .region = @enumFromInt(index), .effect = fill };
    try std.testing.expectEqual(@as(usize, 0), try builder.stitch(allocator, incoming));
    const one: Boundary = .{ .region = @enumFromInt(4000), .effect = clear };
    try std.testing.expectEqual(@as(usize, 1), try builder.stitch(allocator, &.{one}));
    try std.testing.expectEqualDeep(clear, builder.boundaries.get(one.region).?);
    try std.testing.expectEqualDeep(fill, builder.boundaries.get(@enumFromInt(4001)).?);

    // One callee's two formerly independent ports now alias. A per-key
    // seam cannot recover the order erased by independent reduction.
    try std.testing.expectError(error.RequiresAliasSpecialization, builder.stitch(allocator, &.{ one, .{ .region = one.region, .effect = fill } }));
    try std.testing.expectEqualDeep(clear, builder.boundaries.get(one.region).?);
}

test "safety effect graph preserves control order across disjoint footprints" {
    const stop: Effect = .{ .outcomes = .{ .abort, .abort } };
    const read: Effect = .{ .outcomes = .{ .invalid_read, .invalid_read } };
    try std.testing.expectEqual(Outcome.abort, stop.then(read).outcomes[0]);
    try std.testing.expectEqual(Outcome.invalid_read, read.then(stop).outcomes[0]);

    var builder: Builder = .{};
    defer builder.boundaries.deinit(std.testing.allocator);
    try std.testing.expectError(error.NeedsControlDependency, builder.stitch(
        std.testing.allocator,
        &.{ .{ .region = @enumFromInt(0), .effect = stop }, .{ .region = @enumFromInt(1), .effect = read } },
    ));
    try std.testing.expectEqual(@as(usize, 0), builder.boundaries.count());
}
