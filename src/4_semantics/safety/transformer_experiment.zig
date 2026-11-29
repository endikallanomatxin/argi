//! Bounded relational summaries as a reference implementation for testing
//! reductions. Each row represents the outcomes for one concrete entry.
//! The table is an oracle for small footprints, not a production encoding.
const std = @import("std");
const AccessRestriction = @import("facts.zig").AccessRestriction;

fn Relation(comptime count: comptime_int) type {
    const Index = std.math.IntFittingRange(0, count - 1);
    const Mask = std.meta.Int(.unsigned, count);
    return struct {
        const Self = @This();
        const Row = struct {
            exits: Mask = 0,
            violation: bool = false,

            fn join(a: Row, b: Row) Row {
                return .{ .exits = a.exits | b.exits, .violation = a.violation or b.violation };
            }
        };

        rows: [count]Row = @splat(.{}),

        fn bit(index: Index) Mask {
            return @as(Mask, 1) << index;
        }

        fn identity() Self {
            var result: Self = .{};
            for (&result.rows, 0..) |*row, index| row.exits = bit(@intCast(index));
            return result;
        }

        fn apply(self: Self, entry: Row) Row {
            var result: Row = .{ .violation = entry.violation };
            var remaining = entry.exits;
            while (remaining != 0) {
                result = result.join(self.rows[@ctz(remaining)]);
                remaining &= remaining - 1;
            }
            return result;
        }

        fn then(first: Self, second: Self) Self {
            var result: Self = undefined;
            for (&result.rows, first.rows) |*out, row| out.* = second.apply(row);
            return result;
        }

        fn join(a: Self, b: Self) Self {
            var result: Self = undefined;
            for (&result.rows, a.rows, b.rows) |*out, left, right| out.* = left.join(right);
            return result;
        }
    };
}

const Machine = struct {
    const Summary = Relation(32);
    const Index = u5;
    const State = packed struct(u5) {
        reference: u1,
        saved: u1,
        first: bool,
        second: bool,
        pending: bool,
    };
    const Operation = enum { capture, retarget, copy_indirect, complete, diverge };

    fn step(operation: Operation, state: *State) enum { returned, violation, diverged } {
        switch (operation) {
            .capture => state.saved = state.reference,
            .retarget => state.reference ^= 1,
            .copy_indirect => {
                if (state.pending and state.reference == 0 and AccessRestriction.fromLoan(.read, false).blocks(.write, false))
                    return .violation;
                const value = if (state.saved == 0) state.first else state.second;
                if (state.reference == 0) state.first = value else state.second = value;
            },
            .complete => state.pending = false,
            .diverge => return .diverged,
        }
        return .returned;
    }

    fn interpret(entry: Index, operations: []const Operation) Summary.Row {
        var state: State = @bitCast(entry);
        for (operations) |operation| switch (step(operation, &state)) {
            .returned => {},
            .diverged => return .{},
            .violation => return .{ .violation = true },
        };
        return .{ .exits = Summary.bit(@bitCast(state)) };
    }

    fn summarize(operation: Operation) Summary {
        var result: Summary = undefined;
        for (&result.rows, 0..) |*row, entry| row.* = interpret(@intCast(entry), &.{operation});
        return result;
    }
};

test "safety transformer composition agrees with all concrete entries and operation triples" {
    const operations = std.enums.values(Machine.Operation);
    for (operations) |a| for (operations) |b| for (operations) |c| {
        const first = Machine.summarize(a);
        const second = Machine.summarize(b);
        const third = Machine.summarize(c);
        const composed = first.then(second).then(third);
        try std.testing.expectEqualDeep(composed, first.then(second.then(third)));
        for (composed.rows, 0..) |row, entry|
            try std.testing.expectEqualDeep(Machine.interpret(@intCast(entry), &.{ a, b, c }), row);
    };
}

test "safety transformer preserves violations and safe exits through branch joins" {
    const entry: Machine.Index = @bitCast(Machine.State{
        .reference = 0,
        .saved = 1,
        .first = false,
        .second = true,
        .pending = true,
    });
    const write = Machine.summarize(.copy_indirect);
    const complete = Machine.summarize(.complete);
    const early = complete.then(write);
    const late = write.then(complete);
    try std.testing.expect(!early.rows[entry].violation);
    try std.testing.expect(late.then(Machine.summarize(.diverge)).rows[entry].violation);
    const branch = early.join(late);
    try std.testing.expectEqualDeep(branch, branch.join(branch));
    try std.testing.expect(branch.rows[entry].violation);
    try std.testing.expectEqual(early.rows[entry].exits, branch.rows[entry].exits);
    const unknown_alias = branch.apply(.{ .exits = Machine.Summary.bit(entry) | Machine.Summary.bit(entry ^ 1) });
    try std.testing.expect(unknown_alias.violation);
    try std.testing.expect(@popCount(unknown_alias.exits) >= 2);
}

test "safety transformer reaches loop closure without storing the trace" {
    const body = Machine.summarize(.capture).then(Machine.summarize(.retarget)).then(Machine.summarize(.copy_indirect));
    const entry = Machine.Summary.identity();
    var closure = entry;
    var rounds: usize = 0;
    while (true) {
        const next = closure.join(closure.then(body));
        if (std.meta.eql(next, closure)) break;
        closure = next;
        rounds += 1;
        try std.testing.expect(rounds <= 32);
    }
    try std.testing.expectEqualDeep(closure, closure.join(closure.then(body)));
    var deep = closure;
    for (0..256) |_| deep = deep.then(closure);
    try std.testing.expectEqualDeep(closure, deep);
}

test "safety transformer snapshots the reference identity and retains later cell writes" {
    const state: Machine.State = .{ .reference = 0, .saved = 1, .first = true, .second = false, .pending = true };
    const entry: Machine.Index = @bitCast(state);
    const capture = Machine.summarize(.capture);
    const retarget = Machine.summarize(.retarget);
    const write = Machine.summarize(.copy_indirect);
    var expected = state;
    expected.reference = 1;
    expected.saved = 0;
    expected.second = true;
    try std.testing.expectEqual(Machine.Summary.bit(@bitCast(expected)), capture.then(retarget).then(write).rows[entry].exits);
    try std.testing.expect(retarget.then(capture).then(write).rows[entry].exits != Machine.Summary.bit(@bitCast(expected)));
}

test "safety transformer composition is monotone across joined alternatives" {
    const operations = std.enums.values(Machine.Operation);
    for (operations) |a| for (operations) |b| {
        const first = Machine.summarize(a);
        const second = Machine.summarize(b);
        const alternatives = first.join(second);
        for (operations) |op| {
            const transform = Machine.summarize(op);
            try std.testing.expectEqualDeep(first.then(transform).join(second.then(transform)), alternatives.then(transform));
            try std.testing.expectEqualDeep(transform.then(first).join(transform.then(second)), transform.then(alternatives));
        }
    };
}
