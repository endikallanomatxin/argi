//! Exact products for total, violation-free transitions. Partial operations
//! can consume the materialized relation, which preserves their ordering.
const std = @import("std");
const decision = @import("decision_transformer.zig");
const Slot = @import("guarded_transformer.zig").Slot;

pub const Factor = struct {
    /// Sorted unique coordinates, covering every read and write.
    footprint: []const Slot,
    relation: decision.Relation,
};

pub const Product = struct {
    factors: std.ArrayList(Factor) = .empty,

    /// Footprints stored in the product belong to the caller's arena.
    pub fn append(self: *Product, incoming: Factor, context: *decision.Context, arena: std.mem.Allocator) !void {
        if (!try incoming.relation.totalWithoutViolation(context)) return error.PartialFactor;

        var affected: std.ArrayList(usize) = .empty;
        defer affected.deinit(context.allocator);
        var merged_scope: []const Slot = incoming.footprint;
        var previous_scope: []const Slot = &.{};
        var previous: decision.Relation = .{ .returns = .yes };
        for (self.factors.items, 0..) |factor, index| {
            // Existing factors are mutually disjoint. Only the incoming
            // footprint can connect two of them.
            if (!overlap(factor.footprint, incoming.footprint)) continue;
            try affected.append(context.allocator, index);
            merged_scope = try merge(arena, merged_scope, factor.footprint, .union_set);
            previous_scope = try merge(arena, previous_scope, factor.footprint, .union_set);
            previous.returns = try context.select(previous.returns, factor.relation.returns, .no);
        }
        const updated = if (affected.items.len == 0) incoming.relation else blk: {
            previous = try previous.frame(try merge(arena, merged_scope, previous_scope, .difference), context);
            const next = try incoming.relation.frame(try merge(arena, merged_scope, incoming.footprint, .difference), context);
            break :blk try previous.then(next, context);
        };
        try self.factors.ensureUnusedCapacity(arena, 1);
        var end = affected.items.len;
        while (end != 0) {
            end -= 1;
            _ = self.factors.swapRemove(affected.items[end]);
        }
        self.factors.appendAssumeCapacity(.{ .footprint = merged_scope, .relation = updated });
    }

    /// Include identity for untouched coordinates in the requested footprint.
    pub fn materialize(self: Product, footprint: []const Slot, context: *decision.Context, arena: std.mem.Allocator) !decision.Relation {
        var result: decision.Relation = .{ .returns = .yes };
        var untouched = footprint;
        for (self.factors.items) |factor| {
            untouched = try merge(arena, untouched, factor.footprint, .difference);
            result.returns = try context.select(result.returns, factor.relation.returns, .no);
        }
        return result.frame(untouched, context);
    }
};

fn overlap(a: []const Slot, b: []const Slot) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i] == b[j]) return true;
        if (@intFromEnum(a[i]) < @intFromEnum(b[j])) i += 1 else j += 1;
    }
    return false;
}

fn merge(allocator: std.mem.Allocator, a: []const Slot, b: []const Slot, mode: enum { union_set, difference }) ![]const Slot {
    var result: std.ArrayList(Slot) = .empty;
    defer result.deinit(allocator);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (i < a.len and j < b.len and a[i] == b[j]) {
            if (mode == .union_set) try result.append(allocator, a[i]);
            i += 1;
            j += 1;
        } else if (j == b.len or (i < a.len and @intFromEnum(a[i]) < @intFromEnum(b[j]))) {
            try result.append(allocator, a[i]);
            i += 1;
        } else {
            if (mode == .union_set) try result.append(allocator, b[j]);
            j += 1;
        }
    }
    return result.toOwnedSlice(allocator);
}
