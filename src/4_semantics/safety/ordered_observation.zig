//! Straight-line observation summaries over entry snapshots. Composition
//! retains alias obligations until the caller supplies storage identities.
const std = @import("std");
const model = @import("loop_observation.zig");
const facts = @import("facts.zig");

const Coordinate = u32;
const Conflict = struct { retired: Coordinate, read: Coordinate };

pub const Summary = struct {
    reads: []const Coordinate = &.{},
    retires: []const Coordinate = &.{},
    conflicts: []const Conflict = &.{},

    pub fn then(first: Summary, second: Summary, allocator: std.mem.Allocator) !Summary {
        var conflicts: std.ArrayList(Conflict) = .empty;
        defer conflicts.deinit(allocator);
        for (first.conflicts) |pair| try add(Conflict, &conflicts, allocator, pair);
        for (second.conflicts) |pair| try add(Conflict, &conflicts, allocator, pair);
        for (first.retires) |retired| {
            for (second.reads) |read| try add(Conflict, &conflicts, allocator, .{ .retired = retired, .read = read });
        }
        const reads = try merge(first.reads, second.reads, allocator);
        errdefer allocator.free(reads);
        const retires = try merge(first.retires, second.retires, allocator);
        errdefer allocator.free(retires);
        return .{ .reads = reads, .retires = retires, .conflicts = try conflicts.toOwnedSlice(allocator) };
    }

    /// Storage and observation are independent: two snapshots may name
    /// the same resource and carry different entry evidence.
    pub const Input = struct { storage: facts.Place, observation: model.Observation };

    /// This oracle uses exact whole storage identities. The caller has
    /// already established authority, and the output is read only on success.
    pub fn apply(self: Summary, inputs: []const Input, output: []model.Observation) bool {
        for (self.reads) |read| {
            if (model.Operation.use_current.evaluate(inputs[read].observation).violation) return false;
        }
        for (self.conflicts) |pair| {
            if (inputs[pair.retired].storage.eql(inputs[pair.read].storage)) return false;
        }
        for (inputs, output) |input, *value| {
            value.* = input.observation;
            for (self.retires) |retired| {
                if (inputs[retired].storage.eql(input.storage))
                    value.* = model.Operation.retire.evaluate(value.*).observation;
            }
        }
        return true;
    }
};

fn add(comptime T: type, list: *std.ArrayList(T), allocator: std.mem.Allocator, value: T) !void {
    for (list.items) |existing| if (std.meta.eql(existing, value)) return;
    try list.append(allocator, value);
}

fn merge(first: []const Coordinate, second: []const Coordinate, allocator: std.mem.Allocator) ![]Coordinate {
    var result: std.ArrayList(Coordinate) = .empty;
    defer result.deinit(allocator);
    for (first) |value| try add(Coordinate, &result, allocator, value);
    for (second) |value| try add(Coordinate, &result, allocator, value);
    return result.toOwnedSlice(allocator);
}

test "safety ordered summaries retain alias obligations through repeated composition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const retire: Summary = .{ .retires = &.{0} };
    const read: Summary = .{ .reads = &.{1} };
    const later = try retire.then(read, a);
    const earlier = try read.then(retire, a);
    const repeated = try later.then(later, a);
    try std.testing.expectEqualDeep(later, repeated);
    for ([_]bool{ false, true }) |alias| {
        for (0..8) |bits| {
            const current: model.Observation = .{ .current_live = true };
            const saved: model.Observation = @bitCast(@as(u3, @intCast(bits)));
            const inputs: []const Summary.Input = &.{
                .{ .storage = .{ .root = @enumFromInt(0) }, .observation = current },
                .{ .storage = .{ .root = @enumFromInt(@intFromBool(!alias)) }, .observation = saved },
            };
            var output: [2]model.Observation = undefined;
            const after_retire = if (alias) saved.retireCurrent() else saved;
            try std.testing.expectEqual(after_retire.provesCurrent(), later.apply(inputs, &output));
            if (after_retire.provesCurrent()) {
                try std.testing.expectEqual(current.retireCurrent(), output[0]);
                try std.testing.expectEqual(after_retire, output[1]);
            }
            try std.testing.expectEqual(saved.provesCurrent(), earlier.apply(inputs, &output));
            if (saved.provesCurrent()) try std.testing.expectEqual(after_retire, output[1]);
        }
    }
}
