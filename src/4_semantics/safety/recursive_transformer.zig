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

    const Evaluator = struct {
        definitions: []const Equation,
        decision_context: *decision.Context,

        pub fn covers(self: @This(), previous: decision.Relation, next: decision.Relation) !bool {
            return previous.covers(next, self.decision_context);
        }

        pub fn evaluate(self: @This(), index: usize, current: []const decision.Relation) !decision.Relation {
            const equation = self.definitions[index];
            var next = equation.direct;
            for (equation.alternatives) |alternative| {
                var path = alternative.suffix;
                var remaining = alternative.calls.len;
                while (remaining != 0) {
                    remaining -= 1;
                    const call = alternative.calls[remaining];
                    path = try (try call.prefix.then(current[call.callee], self.decision_context)).then(path, self.decision_context);
                }
                next = try next.join(path, self.decision_context);
            }
            return next;
        }
    };
    try solveWorklist(callers, results, allocator, cancellation, Evaluator{ .definitions = equations, .decision_context = context });
}

/// The evaluator must be monotone in the summaries it reads. Caller
/// lists are fixed and include every dependency used by evaluation.
/// An optional retain method publishes a candidate before the next evaluation,
/// allowing evaluators to reuse candidate storage.
pub fn solveWorklist(
    callers: []const std.ArrayList(usize),
    results: anytype,
    allocator: std.mem.Allocator,
    cancellation: Cancellation,
    evaluator: anytype,
) !void {
    std.debug.assert(callers.len == results.len);
    const Evaluator = @TypeOf(evaluator);
    @memset(results, if (@hasDecl(Evaluator, "bottom")) try evaluator.bottom() else .{});
    const queued = try allocator.alloc(bool, results.len);
    defer allocator.free(queued);
    @memset(queued, true);
    const pending = try allocator.alloc(usize, results.len);
    defer allocator.free(pending);
    try seedWorklist(callers, pending, allocator, cancellation);
    var count = pending.len;
    while (count != 0) {
        try cancellation.check();
        count -= 1;
        const index = pending[count];
        queued[index] = false;
        const next = try evaluator.evaluate(index, results);

        const covered = if (@hasDecl(Evaluator, "covers"))
            try evaluator.covers(results[index], next)
        else
            std.meta.eql(results[index], next);
        if (covered) continue;
        results[index] = if (@hasDecl(Evaluator, "retain")) try evaluator.retain(index, next) else next;
        for (callers[index].items) |caller| {
            if (queued[caller]) continue;
            pending[count] = caller;
            count += 1;
            queued[caller] = true;
        }
    }
}

// Drain dependencies first where possible. Cycles and their dependents
// remain in the ordinary monotone worklist.
fn seedWorklist(
    callers: []const std.ArrayList(usize),
    pending: []usize,
    allocator: std.mem.Allocator,
    cancellation: Cancellation,
) !void {
    const dependencies = try allocator.alloc(usize, callers.len);
    defer allocator.free(dependencies);
    @memset(dependencies, 0);
    for (callers) |uses| {
        try cancellation.check();
        for (uses.items) |caller| dependencies[caller] += 1;
    }

    var count: usize = 0;
    for (dependencies, 0..) |degree, index| {
        if (degree != 0) continue;
        pending[count] = index;
        count += 1;
    }
    var head: usize = 0;
    while (head < count) : (head += 1) {
        try cancellation.check();
        for (callers[pending[head]].items) |caller| {
            dependencies[caller] -= 1;
            if (dependencies[caller] != 0) continue;
            pending[count] = caller;
            count += 1;
        }
    }
    for (dependencies, 0..) |degree, index| {
        if (degree == 0) continue;
        pending[count] = index;
        count += 1;
    }
    std.debug.assert(count == pending.len);
    std.mem.reverse(usize, pending);
}

test "acyclic transformer summaries evaluate once in dependency order" {
    const a = std.testing.allocator;
    var callers: [4]std.ArrayList(usize) = @splat(.empty);
    defer for (&callers) |*uses| uses.deinit(a);
    try callers[0].append(a, 2);
    try callers[2].append(a, 1);
    try callers[1].append(a, 3);
    var evaluations: [4]usize = @splat(0);
    const Evaluator = struct {
        counts: *[4]usize,

        pub fn bottom(_: @This()) !?u8 {
            return null;
        }

        pub fn evaluate(self: @This(), index: usize, current: []const ?u8) !?u8 {
            self.counts[index] += 1;
            const dependency: usize = switch (index) {
                0 => return 1,
                2 => 0,
                1 => 2,
                3 => 1,
                else => unreachable,
            };
            return if (current[dependency]) |value| value + 1 else null;
        }
    };
    var results: [4]?u8 = undefined;
    try solveWorklist(&callers, results[0..], a, .{}, Evaluator{ .counts = &evaluations });
    try std.testing.expectEqual([4]?u8{ 1, 3, 2, 4 }, results);
    try std.testing.expectEqual([4]usize{ 1, 1, 1, 1 }, evaluations);
}
