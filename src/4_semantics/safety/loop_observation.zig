//! Observation evidence for one statically numbered production partition.
//! Storage identity, authority and custody belong to separate state components.
const std = @import("std");

pub const Observation = packed struct(u3) {
    current_live: bool = false,
    current_ended: bool = false,
    historical: bool = false,

    pub fn join(left: Observation, right: Observation) Observation {
        return @bitCast(@as(u3, @bitCast(left)) | @as(u3, @bitCast(right)));
    }

    pub fn covers(header: Observation, incoming: Observation) bool {
        return @as(u3, @bitCast(header.join(incoming))) == @as(u3, @bitCast(header));
    }

    /// Before producing a new singleton, move all evidence for its old
    /// incarnation to the history. History supplies no positive validity proof.
    pub fn age(old: Observation) Observation {
        return .{ .historical = old.historical or old.current_live or old.current_ended };
    }

    /// End all observations of the selected singleton, keeping any
    /// alternatives that belong to different incarnations.
    pub fn retireCurrent(old: Observation) Observation {
        return .{ .current_ended = old.current_ended or old.current_live, .historical = old.historical };
    }

    /// The caller checks known coverage of all target alternatives and the
    /// corresponding access authority separately.
    pub fn provesCurrent(self: Observation) bool {
        return self.current_live and !self.current_ended and !self.historical;
    }
};

/// Shared semantics for an operation on one observation. Both direct
/// interpretation and symbolic lowering evaluate this same rule.
pub const Operation = enum {
    use_current,
    retire,
    may_retire,

    pub const Result = struct {
        observation: Observation,
        violation: bool = false,
    };

    pub fn evaluate(self: Operation, entry: Observation) Result {
        return switch (self) {
            .use_current => .{ .observation = entry, .violation = !entry.provesCurrent() },
            .retire => .{ .observation = entry.retireCurrent() },
            .may_retire => .{ .observation = entry.join(entry.retireCurrent()) },
        };
    }
};

/// Reference representation for one observation coordinate. Store the
/// image of each of its eight abstract values, plus prefix violations.
/// Composition eliminates the intermediate value.
pub const Transformer = struct {
    rows: [8]Operation.Result,

    pub fn lift(operation: Operation) Transformer {
        var result: Transformer = undefined;
        for (&result.rows, 0..) |*row, index|
            row.* = operation.evaluate(@bitCast(@as(u3, @intCast(index))));
        return result;
    }

    pub fn apply(self: Transformer, entry: Observation) Operation.Result {
        return self.rows[@as(u3, @bitCast(entry))];
    }

    pub fn then(first: Transformer, second: Transformer) Transformer {
        var result: Transformer = undefined;
        for (&result.rows, first.rows) |*row, prefix| {
            row.* = if (prefix.violation) prefix else second.apply(prefix.observation);
        }
        return result;
    }
};

test "observation transformers preserve ordered violations and compose associatively" {
    const operations = std.enums.values(Operation);
    for (operations) |first| for (operations) |second| for (operations) |third| {
        const a = Transformer.lift(first);
        const b = Transformer.lift(second);
        const c = Transformer.lift(third);
        const left = a.then(b).then(c);
        try std.testing.expectEqualDeep(left, a.then(b.then(c)));
        for (0..8) |index| {
            var direct: Operation.Result = .{ .observation = @bitCast(@as(u3, @intCast(index))) };
            for ([_]Operation{ first, second, third }) |operation| {
                if (direct.violation) break;
                direct = operation.evaluate(direct.observation);
            }
            try std.testing.expectEqualDeep(direct, left.rows[index]);
        }
    };
    const current: Observation = .{ .current_live = true };
    const use = Transformer.lift(.use_current);
    const retire = Transformer.lift(.retire);
    try std.testing.expect(!use.then(retire).apply(current).violation);
    try std.testing.expect(retire.then(use).apply(current).violation);
}

test "loop observation transfers distribute over the finite join" {
    for (0..8) |a| for (0..8) |b| {
        const left: Observation = @bitCast(@as(u3, @intCast(a)));
        const right: Observation = @bitCast(@as(u3, @intCast(b)));
        const joined = left.join(right);
        try std.testing.expect(joined.covers(left) and joined.covers(right));
        try std.testing.expectEqual(joined, right.join(left));
        try std.testing.expectEqual(joined.age(), left.age().join(right.age()));
        try std.testing.expectEqual(joined.retireCurrent(), left.retireCurrent().join(right.retireCurrent()));
        try std.testing.expect(!left.age().provesCurrent());
        try std.testing.expect(!left.retireCurrent().provesCurrent());
        for (0..8) |c| {
            const upper: Observation = @bitCast(@as(u3, @intCast(c)));
            if (upper.covers(left) and upper.covers(right)) try std.testing.expect(upper.covers(joined));
        }
    };
}

test "loop observation of the previous singleton stays stale when a new singleton is produced" {
    const observed: Observation = .{ .current_live = true };
    const saved = observed.age();
    const renewed: Observation = .{ .current_live = true };
    try std.testing.expect(renewed.provesCurrent());
    try std.testing.expect(!saved.provesCurrent());
    try std.testing.expect(!saved.join(renewed).provesCurrent());
    try std.testing.expectEqual(saved, saved.age());
}
