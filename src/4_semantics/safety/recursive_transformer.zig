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
    for (pending, 0..) |*index, value| index.* = value;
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
