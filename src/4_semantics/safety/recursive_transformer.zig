//! Least fixed points of recursive equations over a common finite footprint.
//! Recursive alternatives sequence call sites and intervening effects.
//! The equations are evaluated in caller coordinates.
const std = @import("std");
const decision = @import("decision_transformer.zig");
const Cancellation = @import("finite_dataflow.zig").Cancellation;

pub const Call = struct {
    callee: usize,
    prefix: decision.Relation,
};

pub const Alternative = struct {
    calls: []const Call,
    suffix: decision.Relation,
};

pub const Equation = struct {
    direct: decision.Relation = .{},
    alternatives: []const Alternative = &.{},
};

pub fn solve(
    equations: []const Equation,
    results: []decision.Relation,
    context: *decision.Context,
    cancellation: Cancellation,
) !void {
    if (equations.len != results.len) return error.InvalidEquation;
    const allocator = context.allocator;
    const callers = try allocator.alloc(std.ArrayList(usize), equations.len);
    defer allocator.free(callers);
    @memset(callers, .empty);
    defer for (callers) |*entries| entries.deinit(allocator);
    for (equations, 0..) |equation, caller| {
        try cancellation.check();
        for (equation.alternatives) |alternative| for (alternative.calls) |call| {
            if (call.callee >= equations.len) return error.InvalidEquation;
            const list = &callers[call.callee];
            if (list.items.len == 0 or list.items[list.items.len - 1] != caller)
                try list.append(allocator, caller);
        };
    }

    @memset(results, .{});
    const queued = try allocator.alloc(bool, equations.len);
    defer allocator.free(queued);
    @memset(queued, true);
    const pending = try allocator.alloc(usize, equations.len);
    defer allocator.free(pending);
    for (pending, 0..) |*index, value| index.* = value;
    var count = pending.len;
    while (count != 0) {
        try cancellation.check();
        count -= 1;
        const index = pending[count];
        queued[index] = false;
        const equation = equations[index];
        var next = equation.direct;
        for (equation.alternatives) |alternative| {
            var path = alternative.suffix;
            var remaining = alternative.calls.len;
            while (remaining != 0) {
                remaining -= 1;
                const call = alternative.calls[remaining];
                path = try (try call.prefix.then(results[call.callee], context)).then(path, context);
            }
            next = try next.join(path, context);
        }

        // Canonical roots are the complete return and violation relations.
        if (std.meta.eql(results[index], next)) continue;
        results[index] = next;
        for (callers[index].items) |caller| {
            if (queued[caller]) continue;
            pending[count] = caller;
            count += 1;
            queued[caller] = true;
        }
    }
}
