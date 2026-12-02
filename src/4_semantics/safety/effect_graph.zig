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

const Step = struct {
    ordinal: u32,
    effect: Effect,
};

// Immutable per-port witnesses keep cross-port ordering available even when
// the common, separated case needs only the reduced effects.
const Port = struct {
    reduced: Effect,
    witness: []const Step,
};

const Specialization = struct {
    const Group = struct {
        reduced: Effect,
        first_port: usize,
        witness: std.ArrayList(Step) = .empty,
    };

    groups: std.AutoArrayHashMapUnmanaged(Region, Group) = .empty,
    replayed: usize = 0,

    fn deinit(self: *Specialization, allocator: std.mem.Allocator) void {
        for (self.groups.values()) |*group| group.witness.deinit(allocator);
        self.groups.deinit(allocator);
    }

    // The publication format must guarantee globally unique step ordinals
    // and total unary effects. Coordinates are exact storage partitions.
    fn init(allocator: std.mem.Allocator, ports: []const Port, mapping: []const Region) !Specialization {
        std.debug.assert(ports.len == mapping.len);
        var result: Specialization = .{};
        errdefer result.deinit(allocator);
        for (ports, mapping, 0..) |port, region, index| {
            const entry = try result.groups.getOrPut(allocator, region);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .reduced = port.reduced, .first_port = index };
                continue;
            }

            const group = entry.value_ptr;
            if (group.witness.items.len == 0) {
                try group.witness.appendSlice(allocator, ports[group.first_port].witness);
            }
            try group.witness.appendSlice(allocator, port.witness);
        }

        for (result.groups.values()) |*group| {
            if (group.witness.items.len == 0) continue;
            std.mem.sortUnstable(Step, group.witness.items, {}, byOrdinal);
            group.reduced = .{};
            for (group.witness.items) |step| group.reduced = group.reduced.then(step.effect);
            result.replayed += group.witness.items.len;
            group.witness.deinit(allocator);
            group.witness = .empty;
        }
        return result;
    }

    fn byOrdinal(_: void, left: Step, right: Step) bool {
        return left.ordinal < right.ordinal;
    }
};

// A total overwrite carries no dependency on the previous value. Its
// boundary retains the position of its final write so specialization can
// choose the last writer even when symbolic ports coalesce.
const Overwrite = struct {
    ordinal: u32,
    value: State,

    fn latest(first: Overwrite, second: Overwrite) Overwrite {
        return if (first.ordinal > second.ordinal) first else second;
    }

    fn effect(self: Overwrite) Effect {
        const outcome: Outcome = if (self.value == .occupied) .occupied else .vacant;
        return .{ .outcomes = .{ outcome, outcome } };
    }
};

fn specializeOverwrites(
    allocator: std.mem.Allocator,
    ports: []const ?Overwrite,
    mapping: []const Region,
) !std.AutoArrayHashMapUnmanaged(Region, Overwrite) {
    std.debug.assert(ports.len == mapping.len);
    var result: std.AutoArrayHashMapUnmanaged(Region, Overwrite) = .empty;
    errdefer result.deinit(allocator);
    for (ports, mapping) |port, region| {
        const write = port orelse continue;
        const entry = try result.getOrPut(allocator, region);
        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.latest(write) else write;
    }
    return result;
}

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

test "safety effect graph replays only the ports that become aliases" {
    const allocator = std.testing.allocator;
    const fill: Effect = .{ .outcomes = .{ .occupied, .occupied } };
    const clear: Effect = .{ .outcomes = .{ .vacant, .vacant } };
    // Two linearizations have identical independent reductions. Once a and
    // b alias, moving b's fill across a's clear changes the final value.
    for ([_]u32{ 1, 3 }) |fill_b| {
        const ports = [_]Port{
            .{ .reduced = clear, .witness = &.{ .{ .ordinal = 0, .effect = fill }, .{ .ordinal = 2, .effect = clear } } },
            .{ .reduced = fill, .witness = &.{.{ .ordinal = fill_b, .effect = fill }} },
            .{ .reduced = fill, .witness = &.{.{ .ordinal = 4, .effect = fill }} },
        };
        // Enumerate all mappings into two storage partitions and all
        // initial occupancy states. The oracle executes the original order.
        for (0..8) |mapping_bits| {
            var mapping: [3]Region = undefined;
            for (&mapping, 0..) |*region, index|
                region.* = @enumFromInt((mapping_bits >> @intCast(index)) & 1);
            var specialized = try Specialization.init(allocator, &ports, &mapping);
            defer specialized.deinit(allocator);
            var expected_replays: usize = 0;
            for (mapping, ports, 0..) |region, port, index| {
                for (mapping, 0..) |other, other_index| {
                    if (index != other_index and region == other) {
                        expected_replays += port.witness.len;
                        break;
                    }
                }
            }
            try std.testing.expectEqual(expected_replays, specialized.replayed);
            for (0..4) |entry| {
                var expected = [2]bool{ entry & 1 != 0, entry & 2 != 0 };
                expected[@intFromEnum(mapping[0])] = true;
                if (fill_b == 1) expected[@intFromEnum(mapping[1])] = true;
                expected[@intFromEnum(mapping[0])] = false;
                if (fill_b == 3) expected[@intFromEnum(mapping[1])] = true;
                expected[@intFromEnum(mapping[2])] = true;
                for (expected, 0..) |occupied, region| {
                    const initial = (entry >> @intCast(region)) & 1;
                    const group = specialized.groups.get(@enumFromInt(region));
                    const actual = if (group) |g| g.reduced.outcomes[initial] else (Effect{}).outcomes[initial];
                    try std.testing.expectEqual(if (occupied) Outcome.occupied else .vacant, actual);
                }
            }
        }
        var separated = try Specialization.init(allocator, &ports, &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) });
        defer separated.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), separated.replayed);
    }
}

test "safety effect graph specializes compact overwrites without retaining writes" {
    const allocator = std.testing.allocator;
    // Enumerate six writes over three ports, with all possible values.
    for (0..46656) |encoded| {
        var rest = encoded;
        var ports = [_]?Overwrite{null} ** 3;
        var writes: [6]struct { port: usize, value: State } = undefined;
        for (&writes, 0..) |*write, index| {
            const digit = rest % 6;
            rest /= 6;
            write.* = .{ .port = digit / 2, .value = @enumFromInt(digit % 2) };
            ports[write.port] = .{ .ordinal = @intCast(index), .value = write.value };
        }
        // Every partition of three ports, up to renaming.
        const a: Region = @enumFromInt(0);
        const b: Region = @enumFromInt(1);
        const c: Region = @enumFromInt(2);
        for ([_][3]Region{ .{ a, a, a }, .{ a, a, b }, .{ a, b, a }, .{ a, b, b }, .{ a, b, c } }) |mapping| {
            var specialized = try specializeOverwrites(allocator, &ports, &mapping);
            defer specialized.deinit(allocator);
            for (0..8) |initial| {
                var expected: [3]State = undefined;
                for (&expected, 0..) |*state, region|
                    state.* = @enumFromInt((initial >> @intCast(region)) & 1);
                for (writes) |write| expected[@intFromEnum(mapping[write.port])] = write.value;
                for (expected, 0..) |state, region| {
                    const actual = if (specialized.get(@enumFromInt(region))) |write| write.effect() else Effect{};
                    try std.testing.expectEqual(
                        if (state == .occupied) Outcome.occupied else .vacant,
                        actual.outcomes[(initial >> @intCast(region)) & 1],
                    );
                }
            }
        }
    }
}
