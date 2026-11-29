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
    observe_new,

    pub const Result = struct {
        observation: Observation,
        violation: bool = false,
    };

    pub fn evaluate(self: Operation, entry: Observation) Result {
        return switch (self) {
            .use_current => .{ .observation = entry, .violation = !entry.provesCurrent() },
            .retire => .{ .observation = entry.retireCurrent() },
            .may_retire => .{ .observation = entry.join(entry.retireCurrent()) },
            .observe_new => .{ .observation = .{ .current_live = true } },
        };
    }
};

/// Reference relation over a small, fixed observation frame. A row can
/// contain normal returns and a violation on different paths.
pub const Transformer = Relation(1);

fn Relation(comptime coordinates: usize) type {
    const Index = std.meta.Int(.unsigned, coordinates * 3);
    const count = @as(usize, 1) << @bitSizeOf(Index);
    const Mask = std.meta.Int(.unsigned, count);
    return struct {
        const Self = @This();
        rows: [count]Row = @splat(.{}),

        pub const Row = struct {
            returns: Mask = 0,
            violation: bool = false,

            fn join(left: Row, right: Row) Row {
                return .{ .returns = left.returns | right.returns, .violation = left.violation or right.violation };
            }
        };

        fn bit(index: Index) Mask {
            return @as(Mask, 1) << index;
        }

        fn identity() Self {
            var result: Self = .{};
            for (&result.rows, 0..) |*row, index| row.returns = bit(@intCast(index));
            return result;
        }

        pub fn lift(operation: Operation) Self {
            return liftAt(operation, 0);
        }

        fn liftAt(operation: Operation, comptime slot: usize) Self {
            const Primitive = struct {
                operation: Operation,

                fn evaluate(self: @This(), index: Index) ?Index {
                    const shift = slot * 3;
                    const field_mask: Index = @as(Index, 7) << shift;
                    const outcome = self.operation.evaluate(@bitCast(@as(u3, @truncate(index >> shift))));
                    if (outcome.violation) return null;
                    const updated: u3 = @bitCast(outcome.observation);
                    return (index & ~field_mask) | (@as(Index, updated) << shift);
                }
            };
            return liftState(Index, Primitive{ .operation = operation });
        }

        fn liftState(comptime State: type, operation: anytype) Self {
            var result: Self = .{};
            for (&result.rows, 0..) |*row, index| {
                const entry: State = @bitCast(@as(Index, @intCast(index)));
                row.* = if (operation.evaluate(entry)) |exit|
                    .{ .returns = bit(@bitCast(exit)) }
                else
                    .{ .violation = true };
            }
            return result;
        }

        fn fromResult(outcome: Operation.Result) Row {
            return if (outcome.violation) .{ .violation = true } else .{ .returns = bit(@as(u3, @bitCast(outcome.observation))) };
        }

        pub fn apply(self: Self, entry: Observation) Row {
            return self.rows[@as(u3, @bitCast(entry))];
        }

        pub fn then(first: Self, second: Self) Self {
            var result: Self = .{};
            for (&result.rows, first.rows) |*row, prefix| {
                row.violation = prefix.violation;
                var returns = prefix.returns;
                while (returns != 0) {
                    const index = @ctz(returns);
                    returns &= returns - 1;
                    row.* = row.join(second.rows[index]);
                }
            }
            return result;
        }

        pub fn join(left: Self, right: Self) Self {
            var result: Self = .{};
            for (&result.rows, left.rows, right.rows) |*row, a, b| row.* = a.join(b);
            return result;
        }

        /// Collect the entries of a declaration on which obligations
        /// are met, independently of the selected return outcome.
        fn admittedEntries(requirements: Self) Mask {
            var admitted: Mask = 0;
            for (requirements.rows, 0..) |row, index| {
                if (!row.violation and row.returns != 0) admitted |= bit(@intCast(index));
            }
            return admitted;
        }

        fn violatingEntries(body: Self) Mask {
            var violations: Mask = 0;
            for (body.rows, 0..) |row, index| {
                if (row.violation) violations |= bit(@intCast(index));
            }
            return violations;
        }

        /// Each index identifies the same return alternative in both
        /// arrays. Checking the union would permit swapping their facts.
        fn implementsContract(admitted: Mask, violations: Mask, body: []const Self, contract: []const Self) bool {
            if (admitted & violations != 0 or body.len != contract.len or body.len == 0) return false;
            for (body, contract) |*actual, *declared| {
                var entries = admitted;
                while (entries != 0) {
                    const index = @ctz(entries);
                    entries &= entries - 1;
                    const result = actual.rows[index];
                    const allowed = declared.rows[index];
                    if (result.violation or allowed.violation or result.returns & ~allowed.returns != 0) return false;
                }
            }
            return true;
        }

        /// Least fixed point of X = identity ∪ body ; X. Each strict
        /// iteration adds a return or violation bit to the finite relation.
        pub fn repeat(body: Self) Self {
            const zero_iterations = identity();
            var result = zero_iterations;
            while (true) {
                const next = zero_iterations.join(body.then(result));
                if (std.meta.eql(result, next)) return result;
                result = next;
            }
        }
    };
}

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
            try std.testing.expectEqualDeep(Transformer.fromResult(direct), left.rows[index]);
        }
    };
    const current: Observation = .{ .current_live = true };
    const use = Transformer.lift(.use_current);
    const retire = Transformer.lift(.retire);
    try std.testing.expect(!use.then(retire).apply(current).violation);
    try std.testing.expect(retire.then(use).apply(current).violation);
}

test "observation transformer loop closure retains returns and prefix violations" {
    const use = Transformer.lift(.use_current);
    const retire = Transformer.lift(.retire);
    const body = use.join(retire);
    const closure = body.repeat();
    const identity = Transformer.identity();
    try std.testing.expectEqualDeep(closure, identity.join(body.then(closure)));
    var enumerated = identity;
    var power = identity;
    // A shortest path to a return visits at most eight values. A
    // violation can add one final transition to that path.
    for (0..8) |_| {
        power = power.then(body);
        enumerated = enumerated.join(power);
    }
    try std.testing.expectEqualDeep(enumerated, closure);
    const current: Observation = .{ .current_live = true };
    const ended = current.retireCurrent();
    const row = closure.apply(current);
    try std.testing.expectEqual(identity.apply(current).returns | identity.apply(ended).returns, row.returns);
    try std.testing.expect(row.violation);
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

test "safety observation summaries converge for mutually recursive memory effects" {
    const Evaluator = struct {
        pub fn evaluate(_: @This(), index: usize, current: []const Transformer) error{}!Transformer {
            const retire = Transformer.lift(.retire);
            const read = Transformer.lift(.use_current);
            // f = identity | retire ; g
            // g = read ; f
            return if (index == 0)
                Transformer.identity().join(retire.then(current[1]))
            else
                read.then(current[0]);
        }
    };
    const a = std.testing.allocator;
    var callers: [2]std.ArrayList(usize) = @splat(.empty);
    defer for (&callers) |*list| list.deinit(a);
    try callers[0].append(a, 1);
    try callers[1].append(a, 0);
    var result: [2]Transformer = undefined;
    const evaluator: Evaluator = .{};
    try @import("recursive_transformer.zig").solveWorklist(&callers, result[0..], a, .{}, evaluator);
    for (result, 0..) |summary, index|
        try std.testing.expectEqualDeep(summary, try evaluator.evaluate(index, &result));

    // A direct return from f preserves the input. Every recursive path
    // through f retires the observation before g reads it.
    for (0..8) |index| {
        const entry: Observation = @bitCast(@as(u3, @intCast(index)));
        try std.testing.expectEqualDeep(Transformer.Row{
            .returns = Transformer.bit(@intCast(index)),
            .violation = true,
        }, result[0].apply(entry));
        try std.testing.expectEqualDeep(Transformer.Row{
            .returns = if (entry.provesCurrent()) Transformer.bit(@intCast(index)) else 0,
            .violation = true,
        }, result[1].apply(entry));
    }
}

test "safety observation relations preserve order under distinct and aliased formal bindings" {
    const Distinct = Relation(2);
    const distinct = Distinct.liftAt(.retire, 0).then(Distinct.liftAt(.use_current, 1));
    const aliased = Transformer.lift(.retire).then(Transformer.lift(.use_current));
    for (0..8) |first| {
        const input: Observation = @bitCast(@as(u3, @intCast(first)));
        const retired = Operation.retire.evaluate(input).observation;
        try std.testing.expectEqual(Transformer.Row{ .violation = true }, aliased.apply(input));
        for (0..8) |second| {
            const target: Observation = @bitCast(@as(u3, @intCast(second)));
            const entry = first | (second << 3);
            const exit = @as(usize, @as(u3, @bitCast(retired))) | (second << 3);
            const expected: Distinct.Row = if (target.provesCurrent())
                .{ .returns = Distinct.bit(@intCast(exit)) }
            else
                .{ .violation = true };
            try std.testing.expectEqualDeep(expected, distinct.rows[entry]);
        }
    }
}

test "safety distinct-frame normalization cannot recover ordered alias effects" {
    const Separate = Relation(2);
    const retire = Separate.liftAt(.retire, 0);
    const read = Separate.liftAt(.use_current, 1);
    // Both summaries have identical successful returns and violations on
    // disjoint arguments. Any substitution of those rows alone must agree.
    try std.testing.expectEqualDeep(retire.then(read), read.then(retire));

    const aliased_retire = Transformer.lift(.retire);
    const aliased_read = Transformer.lift(.use_current);
    const current: Observation = .{ .current_live = true };
    const before = aliased_read.then(aliased_retire).apply(current);
    const after = aliased_retire.then(aliased_read).apply(current);
    try std.testing.expect(!before.violation and before.returns != 0);
    try std.testing.expect(after.violation and after.returns == 0);
}

/// Normal-return projection in callee coordinates. The second observation
/// represents a caller snapshot, framed by a deferred storage relation.
pub const ReplacementSummary = struct {
    pub const Overlap = enum { disjoint, possible, covered };

    pub const Step = enum {
        destroy,
        initialize,
        read_snapshot,
    };

    core: GuardedTransfer = .{},
    retires: bool = false,
    reads_snapshot: bool = false,
    requires_disjoint: bool = false,

    pub fn lift(step: Step) ReplacementSummary {
        return switch (step) {
            .destroy => .{ .core = GuardedTransfer.lower(.{ .destroy = null }), .retires = true },
            .initialize => .{ .core = GuardedTransfer.lower(.prepare).then(GuardedTransfer.lower(.commit)) },
            .read_snapshot => .{ .core = GuardedTransfer.lower(.{ .read = false }), .reads_snapshot = true },
        };
    }

    pub fn then(first: ReplacementSummary, second: ReplacementSummary) ReplacementSummary {
        return .{
            .core = first.core.then(second.core),
            .retires = first.retires or second.retires,
            .reads_snapshot = first.reads_snapshot or second.reads_snapshot,
            .requires_disjoint = first.requires_disjoint or second.requires_disjoint or
                (first.retires and second.reads_snapshot),
        };
    }

    fn instantiate(self: *const ReplacementSummary, overlap: Overlap) GuardedTransfer {
        if (self.requires_disjoint and overlap != .disjoint) return .{ .impossible = true };
        var replacement = self.core;
        if (self.retires and overlap != .disjoint)
            replacement.retire(GuardedTransfer.field("saved"), overlap == .covered);
        return replacement;
    }

    pub fn apply(self: ReplacementSummary, overlap: Overlap, entry: ReplacementState) ?ReplacementState {
        return self.instantiate(overlap).evaluate(entry);
    }

    pub fn read(selected: bool, entry: ReplacementState) bool {
        return GuardedTransfer.lower(.{ .read = selected }).evaluate(entry) != null;
    }

    pub fn allowsRead(
        self: *const ReplacementSummary,
        overlap: Overlap,
        selected: bool,
        read_after_call: bool,
        entry: ReplacementState,
    ) bool {
        const replacement = self.instantiate(overlap);
        const check = GuardedTransfer.lower(.{ .read = selected });
        const composed = if (read_after_call) replacement.then(check) else check.then(replacement);
        return composed.evaluate(entry) != null;
    }
};

test "safety composed replacement renews only the selected observation" {
    const live: Observation = .{ .current_live = true };
    const summary = ReplacementSummary.lift(.destroy).then(ReplacementSummary.lift(.initialize));
    const state: ReplacementState = .{
        .selected = live,
        .saved = live,
        .destination_owns = true,
        .write_allowed = true,
    };
    try std.testing.expect(summary.allowsRead(.covered, true, true, state));
    try std.testing.expect(!summary.allowsRead(.covered, false, true, state));
    try std.testing.expect(!summary.allowsRead(.possible, false, true, state));
    try std.testing.expect(summary.allowsRead(.disjoint, false, true, state));
    try std.testing.expect(summary.allowsRead(.covered, false, false, state));
    var denied = state;
    denied.write_allowed = false;
    try std.testing.expect(!summary.allowsRead(.disjoint, false, false, denied));
    const Frame = Relation(2);
    const replacement = Frame.liftAt(.retire, 0).then(Frame.liftAt(.retire, 1)).then(Frame.liftAt(.observe_new, 0));
    const active: u3 = @bitCast(Observation{ .current_live = true });
    const ended: u3 = @bitCast(Observation{ .current_ended = true });
    const entry = @as(u6, active) | (@as(u6, active) << 3);
    const exit = @as(u6, active) | (@as(u6, ended) << 3);
    try std.testing.expectEqual(Frame.Row{ .returns = Frame.bit(exit) }, replacement.rows[entry]);
    const use_selected = replacement.then(Frame.liftAt(.use_current, 0));
    const use_saved = replacement.then(Frame.liftAt(.use_current, 1));
    try std.testing.expectEqual(Frame.Row{ .returns = Frame.bit(exit) }, use_selected.rows[entry]);
    try std.testing.expectEqual(Frame.Row{ .violation = true }, use_saved.rows[entry]);
}

/// Exact two-slot custody fragment for the replacement experiment.
/// Entry authority and the destination owner come from the caller.
pub const ReplacementState = packed struct(u9) {
    selected: Observation,
    saved: Observation,
    destination_owns: bool,
    prepared_owns: bool = false,
    write_allowed: bool,
};

const Lifecycle = union(enum) {
    destroy: ?Operation,
    prepare,
    commit,
    read: bool,

    fn evaluate(self: Lifecycle, entry: ReplacementState) ?ReplacementState {
        if (self != .read and self != .prepare and !entry.write_allowed) return null;
        var result = entry;
        switch (self) {
            .destroy => |invalidation| {
                if (!entry.destination_owns or Operation.use_current.evaluate(entry.selected).violation) return null;
                result.selected = Operation.retire.evaluate(entry.selected).observation;
                if (invalidation) |effect| result.saved = effect.evaluate(entry.saved).observation;
                result.destination_owns = false;
            },
            .prepare => {
                if (entry.prepared_owns) return null;
                result.prepared_owns = true;
            },
            .commit => {
                if (entry.destination_owns or !entry.prepared_owns) return null;
                result.prepared_owns = false;
                result.destination_owns = true;
                result.selected = Operation.observe_new.evaluate(entry.selected).observation;
            },
            .read => |selected| if (Operation.use_current.evaluate(if (selected) entry.selected else entry.saved).violation) return null,
        }
        return result;
    }
};

test "safety replacement composition preserves custody and intermediate obligations" {
    const Frame = Relation(3);
    const destroy = Frame.liftState(ReplacementState, Lifecycle{ .destroy = .retire });
    const commit = Frame.liftState(ReplacementState, @as(Lifecycle, .commit));
    const replacement = destroy.then(commit);
    for (replacement.rows, 0..) |row, index| {
        const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
        const valid = entry.write_allowed and entry.destination_owns and entry.prepared_owns and entry.selected.provesCurrent();
        var expected = entry;
        expected.prepared_owns = false;
        expected.saved = entry.saved.retireCurrent();
        try std.testing.expectEqualDeep(if (valid)
            Frame.Row{ .returns = Frame.bit(@bitCast(expected)) }
        else
            Frame.Row{ .violation = true }, row);
    }
    const entry: ReplacementState = .{
        .selected = .{ .current_live = true },
        .saved = .{ .current_live = true },
        .destination_owns = true,
        .prepared_owns = true,
        .write_allowed = true,
    };
    const index: u9 = @bitCast(entry);
    try std.testing.expect(commit.then(destroy).rows[index].violation);
    try std.testing.expect(replacement.then(commit).rows[index].violation);
}

/// A conjunction of entry requirements and simultaneous post-values.
/// Each post-value is a constant or a disjunction of entry bits. The
/// positive requirements in this fragment only inspect coordinates
/// whose updates are copies or constants. Negative requirements can
/// cross disjunctive updates, such as retirement of an observation.
const GuardedTransfer = struct {
    const Width = @bitSizeOf(u9);
    const Bit = u4;
    const Value = struct {
        inputs: u9 = 0,
        set: bool = false,
    };

    positive: u9 = 0,
    negative: u9 = 0,
    impossible: bool = false,
    values: [Width]Value = identityValues(),

    fn identityValues() [Width]Value {
        var values: [Width]Value = undefined;
        for (&values, 0..) |*value, index| value.* = .{ .inputs = mask(@intCast(index)) };
        return values;
    }

    fn mask(index: Bit) u9 {
        return @as(u9, 1) << index;
    }

    fn field(comptime name: []const u8) Bit {
        return @bitOffsetOf(ReplacementState, name);
    }

    fn require(self: *GuardedTransfer, value: Value, expected: bool) void {
        if (value.set) {
            self.impossible = self.impossible or !expected;
        } else if (expected) {
            // Positive tests only target live observations, authority
            // and custody. Their updates never disjoin entry bits.
            std.debug.assert(@popCount(value.inputs) <= 1);
            self.positive |= value.inputs;
            self.impossible = self.impossible or value.inputs == 0;
        } else {
            self.negative |= value.inputs;
        }
    }

    fn substitute(self: GuardedTransfer, value: Value) Value {
        if (value.set) return .{ .set = true };
        var inputs = value.inputs;
        var result: u9 = 0;
        while (inputs != 0) {
            const input = self.values[@ctz(inputs)];
            if (input.set) return .{ .set = true };
            result |= input.inputs;
            inputs &= inputs - 1;
        }
        return .{ .inputs = result };
    }

    fn then(first: GuardedTransfer, second: GuardedTransfer) GuardedTransfer {
        var result = first;
        result.impossible = first.impossible or second.impossible;
        for (&result.values, second.values, 0..) |*post, value, index| {
            const bit = mask(@intCast(index));
            if (second.positive & bit != 0) result.require(first.values[index], true);
            if (second.negative & bit != 0) result.require(first.values[index], false);
            post.* = first.substitute(value);
        }
        return result.normalized();
    }

    fn normalized(transfer: GuardedTransfer) GuardedTransfer {
        var result = transfer;
        if (result.impossible or result.positive & result.negative != 0) return .{ .impossible = true };
        for (&result.values) |*value| {
            value.* = if (value.set or value.inputs & result.positive != 0)
                .{ .set = true }
            else
                .{ .inputs = value.inputs & ~result.negative };
        }
        return result;
    }

    fn retire(self: *GuardedTransfer, base: Bit, definitely: bool) void {
        const live = base + @bitOffsetOf(Observation, "current_live");
        const ended = base + @bitOffsetOf(Observation, "current_ended");
        const live_value = self.values[live];
        self.values[ended].inputs |= live_value.inputs;
        self.values[ended].set = self.values[ended].set or live_value.set;
        if (definitely) self.values[live] = .{};
    }

    fn moveCustody(self: *GuardedTransfer, source: Bit, destination: Bit) void {
        std.debug.assert(source != destination);
        self.positive |= mask(source);
        self.negative |= mask(destination);
        self.values[source] = .{};
        self.values[destination] = .{ .set = true };
    }

    fn requireCurrent(self: *GuardedTransfer, base: Bit) void {
        self.positive |= mask(base + @bitOffsetOf(Observation, "current_live"));
        self.negative |= mask(base + @bitOffsetOf(Observation, "current_ended")) |
            mask(base + @bitOffsetOf(Observation, "historical"));
    }

    fn renew(self: *GuardedTransfer, base: Bit) void {
        self.values[base + @bitOffsetOf(Observation, "current_live")] = .{ .set = true };
        self.values[base + @bitOffsetOf(Observation, "current_ended")] = .{};
        self.values[base + @bitOffsetOf(Observation, "historical")] = .{};
    }

    fn lower(operation: Lifecycle) GuardedTransfer {
        var result: GuardedTransfer = .{};
        const selected = field("selected");
        const saved = field("saved");
        const destination = field("destination_owns");
        const prepared = field("prepared_owns");
        if (operation != .read and operation != .prepare) result.positive |= mask(field("write_allowed"));
        switch (operation) {
            .destroy => |effect| {
                result.positive |= mask(destination);
                result.requireCurrent(selected);
                result.values[destination] = .{};
                result.retire(selected, true);
                switch (effect orelse return result) {
                    .retire, .may_retire => result.retire(saved, effect == .retire),
                    .observe_new => result.renew(saved),
                    .use_current => {},
                }
            },
            .prepare => {
                result.negative |= mask(prepared);
                result.values[prepared] = .{ .set = true };
            },
            .commit => {
                result.moveCustody(prepared, destination);
                result.renew(selected);
            },
            .read => |of_selected| result.requireCurrent(if (of_selected) selected else saved),
        }
        return result;
    }

    fn evaluate(self: GuardedTransfer, entry: anytype) ?@TypeOf(entry) {
        const bits: u9 = @bitCast(entry);
        if (self.impossible or bits & self.positive != self.positive or bits & self.negative != 0) return null;
        var result: u9 = 0;
        for (self.values, 0..) |value, index| {
            if (value.set or value.inputs & bits != 0) result |= mask(@intCast(index));
        }
        return @bitCast(result);
    }
};

test "safety symbolic replacement agrees with every dense relation row" {
    const summary = ReplacementSummary.lift(.destroy).then(ReplacementSummary.lift(.initialize));
    const Dense = Relation(3);
    for ([_]?Operation{ null, .retire, .may_retire, .observe_new, .use_current }) |invalidation| {
        const destroy: Lifecycle = .{ .destroy = invalidation };
        const commit: Lifecycle = .commit;
        for ([_]bool{ false, true }) |selected| {
            const read: Lifecycle = .{ .read = selected };
            const d = GuardedTransfer.lower(destroy);
            const c = GuardedTransfer.lower(commit);
            const r = GuardedTransfer.lower(read);
            const symbolic = d.then(c).then(r);
            const overlap: ?ReplacementSummary.Overlap = if (invalidation) |effect| switch (effect) {
                .retire => .covered,
                .may_retire => .possible,
                else => null,
            } else .disjoint;
            const prepare = GuardedTransfer.lower(.prepare);
            const regrouped = d.then(c.then(r));
            const dense = Dense.liftState(ReplacementState, destroy)
                .then(Dense.liftState(ReplacementState, commit))
                .then(Dense.liftState(ReplacementState, read));
            const prepared_dense = Dense.liftState(ReplacementState, destroy)
                .then(Dense.liftState(ReplacementState, @as(Lifecycle, .prepare)))
                .then(Dense.liftState(ReplacementState, commit))
                .then(Dense.liftState(ReplacementState, read));
            for (dense.rows, 0..) |row, entry| {
                const state: ReplacementState = @bitCast(@as(u9, @intCast(entry)));
                const result = symbolic.evaluate(state);
                const stepped = if (d.evaluate(state)) |after_destroy|
                    if (c.evaluate(after_destroy)) |after_commit| r.evaluate(after_commit) else null
                else
                    null;
                if (overlap) |known| {
                    const instantiated = summary.instantiate(known);
                    const eager = d.then(prepare).then(c);
                    const inferred = instantiated.then(r).evaluate(state);
                    try std.testing.expectEqual(eager.then(r).evaluate(state), inferred);
                    try std.testing.expectEqual(prepared_dense.rows[entry].violation, inferred == null);
                    try std.testing.expectEqual(prepared_dense.rows[entry].returns, if (inferred) |exit| Dense.bit(@bitCast(exit)) else 0);
                    try std.testing.expectEqual(r.then(eager).evaluate(state), r.then(instantiated).evaluate(state));
                }
                try std.testing.expectEqual(result, stepped);
                try std.testing.expectEqual(result, regrouped.evaluate(state));
                try std.testing.expectEqual(row.violation, result == null);
                try std.testing.expectEqual(row.returns, if (result) |exit| Dense.bit(@bitCast(exit)) else 0);
            }
        }
    }
}

/// Symbolic closure for X = identity ∪ body ; X. A failed prefix
/// contributes a violation independently of which prefixes return.
/// The orbit is finite for a fixed frame, since guards and post-values
/// consist of fixed-width masks. Repetition can still be expensive as
/// the frame grows. This computes only finite outcomes.
const GuardedClosure = struct {
    prefixes: std.ArrayList(GuardedTransfer) = .empty,
    failures: std.ArrayList(Guard) = .empty,

    const Branch = struct {
        when: Guard = .{},
        transfer: GuardedTransfer,
    };

    const Guard = struct {
        positive: u9 = 0,
        negative: u9 = 0,

        fn matches(self: Guard, bits: u9) bool {
            return bits & self.positive == self.positive and bits & self.negative == 0;
        }
    };

    fn addFailure(self: *GuardedClosure, allocator: std.mem.Allocator, guard: Guard) !void {
        if (guard.positive & guard.negative != 0) return;
        for (self.failures.items) |known| {
            if (known.positive & guard.positive == known.positive and
                known.negative & guard.negative == known.negative) return;
        }
        try self.failures.append(allocator, guard);
    }

    fn recordFailures(self: *GuardedClosure, allocator: std.mem.Allocator, prefix: GuardedTransfer, step: GuardedTransfer) !void {
        const guard: Guard = .{ .positive = prefix.positive, .negative = prefix.negative };
        if (step.impossible) return self.addFailure(allocator, guard);
        for (prefix.values, 0..) |value, index| {
            const bit = GuardedTransfer.mask(@intCast(index));
            if (step.positive & bit != 0 and !value.set)
                try self.addFailure(allocator, .{ .positive = guard.positive, .negative = guard.negative | value.inputs });
            if (step.negative & bit == 0) continue;
            if (value.set) {
                try self.addFailure(allocator, guard);
            } else {
                var inputs = value.inputs;
                while (inputs != 0) {
                    const input = GuardedTransfer.mask(@intCast(@ctz(inputs)));
                    try self.addFailure(allocator, .{ .positive = guard.positive | input, .negative = guard.negative });
                    inputs &= inputs - 1;
                }
            }
        }
    }

    fn deinit(self: *GuardedClosure, allocator: std.mem.Allocator) void {
        self.prefixes.deinit(allocator);
        self.failures.deinit(allocator);
    }

    const Seen = std.AutoHashMapUnmanaged(GuardedTransfer, void);

    fn extend(
        self: *GuardedClosure,
        allocator: std.mem.Allocator,
        seen: *Seen,
        prefix: GuardedTransfer,
        step: GuardedTransfer,
        required: u9,
    ) std.mem.Allocator.Error!void {
        if (prefix.impossible) return;
        if (required == 0) {
            try self.recordFailures(allocator, prefix, step);
            const extended = prefix.then(step);
            if (extended.impossible) return;
            const entry = try seen.getOrPut(allocator, extended);
            if (!entry.found_existing) try self.prefixes.append(allocator, extended);
            return;
        }

        const value = prefix.values[@ctz(required)];
        const rest = required & (required - 1);
        if (value.set) return self.extend(allocator, seen, prefix, step, rest);

        // The first true input selects one disjoint cube of the
        // disjunction. No input bits outside this expression are split.
        var remaining = prefix;
        var inputs = value.inputs;
        while (inputs != 0) {
            const input = GuardedTransfer.mask(@intCast(@ctz(inputs)));
            var selected = remaining;
            selected.positive |= input;
            try self.extend(allocator, seen, selected.normalized(), step, rest);
            remaining.negative |= input;
            inputs &= inputs - 1;
        }
    }

    fn init(allocator: std.mem.Allocator, branches: []const Branch) !GuardedClosure {
        var seen: Seen = .empty;
        defer seen.deinit(allocator);
        var result: GuardedClosure = .{};
        errdefer result.deinit(allocator);
        const identity: GuardedTransfer = .{};
        try seen.put(allocator, identity, {});
        try result.prefixes.append(allocator, identity);
        var next: usize = 0;
        while (next < result.prefixes.items.len) : (next += 1) {
            const prefix = result.prefixes.items[next];
            for (branches) |branch| {
                const feasible = prefix.then(.{ .negative = branch.when.negative });
                try result.extend(allocator, &seen, feasible, branch.transfer, branch.when.positive);
            }
        }
        return result;
    }

    fn evaluate(self: GuardedClosure, entry: anytype) Relation(3).Row {
        var outcome: Relation(3).Row = .{};
        for (self.failures.items) |failure| {
            if (!failure.matches(@bitCast(entry))) continue;
            outcome.violation = true;
            break;
        }
        for (self.prefixes.items) |prefix| {
            if (prefix.evaluate(entry)) |exit| outcome.returns |= Relation(3).bit(@bitCast(exit));
        }
        return outcome;
    }
};

test "safety symbolic closure matches dense fixed point including later violations" {
    const Dense = Relation(3);
    const destroy: Lifecycle = .{ .destroy = .retire };
    const prepare: Lifecycle = .prepare;
    const commit: Lifecycle = .commit;
    const read: Lifecycle = .{ .read = false };
    const d = GuardedTransfer.lower(destroy);
    const p = GuardedTransfer.lower(prepare);
    const c = GuardedTransfer.lower(commit);
    const r = GuardedTransfer.lower(read);
    const dense_destroy = Dense.liftState(ReplacementState, destroy);
    const dense_prepare = Dense.liftState(ReplacementState, prepare);
    const dense_commit = Dense.liftState(ReplacementState, commit);
    const dense_read = Dense.liftState(ReplacementState, read);
    for ([_]GuardedTransfer{ d.then(p).then(c), r.then(d).then(p).then(c), d }, [_]Dense{
        dense_destroy.then(dense_prepare).then(dense_commit),
        dense_read.then(dense_destroy).then(dense_prepare).then(dense_commit),
        dense_destroy,
    }) |body, dense_body| {
        var closure = try GuardedClosure.init(std.testing.allocator, &.{.{ .transfer = body }});
        defer closure.deinit(std.testing.allocator);
        const reference = dense_body.repeat();
        for (reference.rows, 0..) |expected, index| {
            const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
            try std.testing.expectEqualDeep(expected, closure.evaluate(entry));
        }
    }
}

test "safety symbolic closure preserves mixed branch returns and violations" {
    const Dense = Relation(3);
    const destroy: Lifecycle = .{ .destroy = .retire };
    const prepare: Lifecycle = .prepare;
    const commit: Lifecycle = .commit;
    const d = GuardedTransfer.lower(destroy);
    const initialize = GuardedTransfer.lower(prepare).then(GuardedTransfer.lower(commit));
    var closure = try GuardedClosure.init(std.testing.allocator, &.{ .{ .transfer = d }, .{ .transfer = initialize }, .{ .transfer = d } });
    defer closure.deinit(std.testing.allocator);
    const dense_init = Dense.liftState(ReplacementState, prepare).then(Dense.liftState(ReplacementState, commit));
    const reference = Dense.liftState(ReplacementState, destroy).join(dense_init).repeat();
    for (closure.prefixes.items) |prefix| try std.testing.expect(!prefix.impossible);
    for (reference.rows, 0..) |expected, index| {
        const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
        try std.testing.expectEqualDeep(expected, closure.evaluate(entry));
    }

    const entry: ReplacementState = .{
        .selected = .{ .current_live = true },
        .saved = .{ .current_live = true },
        .destination_owns = true,
        .write_allowed = true,
    };
    const after_both = d.then(initialize).evaluate(entry).?;
    const outcome = closure.evaluate(entry);
    try std.testing.expect(outcome.violation);
    try std.testing.expect(outcome.returns & Dense.bit(@bitCast(after_both)) != 0);
}

test "safety loop distinguishes disabled destruction from denied destruction" {
    const Dense = Relation(3);
    const operation: Lifecycle = .{ .destroy = .retire };
    const owns = GuardedTransfer.mask(GuardedTransfer.field("destination_owns"));
    var closure = try GuardedClosure.init(std.testing.allocator, &.{.{
        .when = .{ .positive = owns },
        .transfer = GuardedTransfer.lower(operation),
    }});
    defer closure.deinit(std.testing.allocator);
    var dense = Dense.liftState(ReplacementState, operation);
    for (&dense.rows, 0..) |*row, index| {
        const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
        if (!entry.destination_owns) row.* = .{};
    }
    const expected = dense.repeat();
    for (expected.rows, 0..) |row, index| {
        const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
        try std.testing.expectEqualDeep(row, closure.evaluate(entry));
    }
}

test "safety loop pulls a positive retirement guard through a disjunctive post-value" {
    const Dense = Relation(3);
    const destroy: Lifecycle = .{ .destroy = .retire };
    const read: Lifecycle = .{ .read = false };
    const ended = GuardedTransfer.mask(GuardedTransfer.field("saved") + @bitOffsetOf(Observation, "current_ended"));
    var closure = try GuardedClosure.init(std.testing.allocator, &.{
        .{ .transfer = GuardedTransfer.lower(destroy) },
        .{ .when = .{ .positive = ended }, .transfer = GuardedTransfer.lower(read) },
    });
    defer closure.deinit(std.testing.allocator);
    var dense_read = Dense.liftState(ReplacementState, read);
    for (&dense_read.rows, 0..) |*row, index| {
        if (@as(u9, @intCast(index)) & ended == 0) row.* = .{};
    }
    const expected = Dense.liftState(ReplacementState, destroy).join(dense_read).repeat();
    for (expected.rows, 0..) |row, index| {
        const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
        try std.testing.expectEqualDeep(row, closure.evaluate(entry));
    }
}

test "safety composition derives overlap obligations for an internal snapshot read" {
    const Dense = Relation(3);
    const retire = ReplacementSummary.lift(.destroy);
    const initialize = ReplacementSummary.lift(.initialize);
    const read = ReplacementSummary.lift(.read_snapshot);
    for (std.enums.values(ReplacementSummary.Overlap)) |overlap| {
        const effect: ?Operation = switch (overlap) {
            .disjoint => null,
            .possible => .may_retire,
            .covered => .retire,
        };
        const direct_destroy = Dense.liftState(ReplacementState, Lifecycle{ .destroy = effect });
        const direct_initialize = Dense.liftState(ReplacementState, @as(Lifecycle, .prepare))
            .then(Dense.liftState(ReplacementState, @as(Lifecycle, .commit)));
        const direct_read = Dense.liftState(ReplacementState, Lifecycle{ .read = false });
        const before = read.then(retire).then(initialize);
        const after = retire.then(initialize).then(read);
        try std.testing.expect(!before.requires_disjoint);
        try std.testing.expect(after.requires_disjoint);
        try std.testing.expectEqualDeep(after, retire.then(initialize.then(read)));
        for ([_]ReplacementSummary{ before, after }, [_]Dense{
            direct_read.then(direct_destroy).then(direct_initialize),
            direct_destroy.then(direct_initialize).then(direct_read),
        }) |summary, expected| {
            for (expected.rows, 0..) |row, index| {
                const entry: ReplacementState = @bitCast(@as(u9, @intCast(index)));
                const exit = summary.apply(overlap, entry);
                try std.testing.expectEqual(row.violation, exit == null);
                try std.testing.expectEqual(row.returns, if (exit) |out| Dense.bit(@bitCast(out)) else 0);
            }
        }
    }
}

/// Projection of an opaque domain onto one slot selected by a checked
/// access contract. Other resident values are outside this projection.
/// Custody of the selected slot is independent of backing observations.
const ResidentFrame = packed struct(u9) {
    saved: Observation = .{},
    fresh: Observation = .{},
    slot_owned: bool = false,
    local_owned: bool = false,
    write_allowed: bool = false,
};

const ResidentOperation = enum {
    insert,
    receive_owner,
    append_disjoint,
    extract,
    relocate,
    observe,
    read_saved,
    read_fresh,

    fn transfer(self: ResidentOperation) GuardedTransfer {
        const saved = @bitOffsetOf(ResidentFrame, "saved");
        const fresh = @bitOffsetOf(ResidentFrame, "fresh");
        const slot = @bitOffsetOf(ResidentFrame, "slot_owned");
        const local = @bitOffsetOf(ResidentFrame, "local_owned");
        const write = @bitOffsetOf(ResidentFrame, "write_allowed");
        const mask = GuardedTransfer.mask;
        var result: GuardedTransfer = .{};
        switch (self) {
            .receive_owner => {
                result.negative = mask(local);
                result.values[local] = .{ .set = true };
            },
            .append_disjoint => {
                result.positive = mask(write) | mask(local);
                result.values[local] = .{};
                result.retire(saved, true);
                result.retire(fresh, true);
            },
            .insert, .extract, .relocate => {
                result.positive = mask(write);
                if (self == .insert) result.moveCustody(local, slot);
                if (self == .extract) result.moveCustody(slot, local);
                if (self != .insert) {
                    result.retire(saved, true);
                    result.retire(fresh, true);
                }
            },
            .observe => {
                result.positive = mask(slot);
                result.renew(fresh);
            },
            .read_saved => result.requireCurrent(saved),
            .read_fresh => result.requireCurrent(fresh),
        }
        return result;
    }

    fn evaluate(self: ResidentOperation, entry: ResidentFrame) ?ResidentFrame {
        var post = entry;
        switch (self) {
            .insert => {
                if (!entry.write_allowed or entry.slot_owned or !entry.local_owned) return null;
                post.local_owned = false;
                post.slot_owned = true;
            },
            .receive_owner => {
                if (entry.local_owned) return null;
                post.local_owned = true;
            },
            .append_disjoint => {
                if (!entry.write_allowed or !entry.local_owned) return null;
                post.local_owned = false;
                post.saved = entry.saved.retireCurrent();
                post.fresh = entry.fresh.retireCurrent();
            },
            .extract => {
                if (!entry.write_allowed or !entry.slot_owned or entry.local_owned) return null;
                post.slot_owned = false;
                post.local_owned = true;
                post.saved = entry.saved.retireCurrent();
                post.fresh = entry.fresh.retireCurrent();
            },
            .relocate => {
                if (!entry.write_allowed) return null;
                post.saved = Operation.retire.evaluate(entry.saved).observation;
                post.fresh = Operation.retire.evaluate(entry.fresh).observation;
            },
            .observe => {
                if (!entry.slot_owned) return null;
                post.fresh = Operation.observe_new.evaluate(entry.fresh).observation;
            },
            .read_saved, .read_fresh => {
                const observation = if (self == .read_saved) entry.saved else entry.fresh;
                if (Operation.use_current.evaluate(observation).violation) return null;
            },
        }
        return post;
    }
};

test "safety a resident owner survives arbitrary relocations while old observations retire" {
    const Frame = Relation(3);
    const insert = Frame.liftState(ResidentFrame, @as(ResidentOperation, .insert));
    const relocate = Frame.liftState(ResidentFrame, @as(ResidentOperation, .relocate));
    const observe = Frame.liftState(ResidentFrame, @as(ResidentOperation, .observe));
    const saved_read = Frame.liftState(ResidentFrame, @as(ResidentOperation, .read_saved));
    const fresh_read = Frame.liftState(ResidentFrame, @as(ResidentOperation, .read_fresh));
    const entry: ResidentFrame = .{
        .saved = .{ .current_live = true },
        .fresh = .{ .current_live = true },
        .slot_owned = true,
        .write_allowed = true,
    };
    const index: u9 = @bitCast(entry);
    const repeated = relocate.repeat();
    const fresh = repeated.then(observe).then(fresh_read).rows[index];
    try std.testing.expect(!fresh.violation and @popCount(fresh.returns) == 2);
    const saved = repeated.then(saved_read).rows[index];
    try std.testing.expectEqual(Frame.Row{ .returns = Frame.bit(index), .violation = true }, saved);

    const ready: ResidentFrame = .{ .local_owned = true, .write_allowed = true };
    const ready_index: u9 = @bitCast(ready);
    try std.testing.expect(observe.rows[ready_index].violation);
    try std.testing.expect(!insert.then(repeated).then(observe).then(fresh_read).rows[ready_index].violation);
    try std.testing.expect(insert.then(insert).rows[ready_index].violation);
}

test "safety symbolic resident relocation agrees with the dense closure" {
    const Dense = Relation(3);
    const body: ResidentOperation = .relocate;
    var symbolic = try GuardedClosure.init(std.testing.allocator, &.{.{ .transfer = body.transfer() }});
    defer symbolic.deinit(std.testing.allocator);
    const expected = Dense.liftState(ResidentFrame, body).repeat();
    for (expected.rows, 0..) |row, index| {
        const state: ResidentFrame = @bitCast(@as(u9, @intCast(index)));
        try std.testing.expectEqualDeep(row, symbolic.evaluate(state));
        for (std.enums.values(ResidentOperation)) |operation| {
            try std.testing.expectEqual(operation.evaluate(state), operation.transfer().evaluate(state));
        }
    }
}

test "safety extracting and reinserting a resident never revives its old observation" {
    const extract = (ResidentOperation.extract).transfer();
    const insert = (ResidentOperation.insert).transfer();
    const observe = (ResidentOperation.observe).transfer();
    const active: ResidentFrame = .{
        .slot_owned = true,
        .write_allowed = true,
        .saved = .{ .current_live = true },
        .fresh = .{ .current_live = true },
    };
    const extracted = extract.evaluate(active).?;
    try std.testing.expect(!extracted.slot_owned and extracted.local_owned);
    try std.testing.expect(extract.evaluate(extracted) == null);
    try std.testing.expect(observe.evaluate(extracted) == null);
    const round_trip = extract.then(insert).then(observe).evaluate(active).?;
    try std.testing.expect(round_trip.slot_owned and !round_trip.local_owned);
    try std.testing.expect(round_trip.fresh.provesCurrent());
    try std.testing.expect(!round_trip.saved.provesCurrent());
}

test "safety appending distinct residents does not age the selected owner" {
    const Dense = Relation(3);
    const receive: ResidentOperation = .receive_owner;
    const append: ResidentOperation = .append_disjoint;
    const relocate: ResidentOperation = .relocate;
    const observed: ResidentOperation = .observe;
    const body = receive.transfer().then(append.transfer());
    var closure = try GuardedClosure.init(std.testing.allocator, &.{
        .{ .transfer = body },
        .{ .transfer = relocate.transfer().then(body) },
    });
    defer closure.deinit(std.testing.allocator);
    const dense_body = Dense.liftState(ResidentFrame, receive).then(Dense.liftState(ResidentFrame, append));
    const expected = dense_body.join(Dense.liftState(ResidentFrame, relocate).then(dense_body)).repeat();
    for (expected.rows, 0..) |row, index| {
        const entry: ResidentFrame = @bitCast(@as(u9, @intCast(index)));
        try std.testing.expectEqualDeep(row, closure.evaluate(entry));
    }

    const entry: ResidentFrame = .{
        .slot_owned = true,
        .write_allowed = true,
        .saved = .{ .current_live = true },
    };
    var returns = closure.evaluate(entry).returns;
    try std.testing.expect(@popCount(returns) == 2);
    while (returns != 0) {
        const index: u9 = @intCast(@ctz(returns));
        const result: ResidentFrame = @bitCast(index);
        try std.testing.expect(result.slot_owned and !result.local_owned);
        try std.testing.expect(observed.transfer().evaluate(result).?.fresh.provesCurrent());
        returns &= returns - 1;
    }
    try std.testing.expect(!body.evaluate(entry).?.saved.provesCurrent());
}

/// Relative position of a fixed query in a verified initialized prefix.
/// The order alone is sufficient for append, even at unbounded lengths.
const PrefixPosition = enum(u3) {
    occupied,
    boundary,
    beyond,

    fn classify(index: usize, initialized_end: usize) PrefixPosition {
        return switch (std.math.order(index, initialized_end)) {
            .lt => .occupied,
            .eq => .boundary,
            .gt => .beyond,
        };
    }

    fn bit(self: PrefixPosition) u8 {
        return Relation(1).bit(@intFromEnum(self));
    }

    /// Publishes one successful write at the old end. A length update
    /// without that write has no such transfer.
    fn append() Relation(1) {
        var result: Relation(1) = .{};
        result.rows[@intFromEnum(PrefixPosition.occupied)].returns = PrefixPosition.occupied.bit();
        result.rows[@intFromEnum(PrefixPosition.boundary)].returns = PrefixPosition.occupied.bit();
        result.rows[@intFromEnum(PrefixPosition.beyond)].returns = PrefixPosition.boundary.bit() | PrefixPosition.beyond.bit();
        return result;
    }

    fn requireResident() Relation(1) {
        var result: Relation(1) = .{};
        result.rows[@intFromEnum(PrefixPosition.occupied)].returns = PrefixPosition.occupied.bit();
        result.rows[@intFromEnum(PrefixPosition.boundary)].violation = true;
        result.rows[@intFromEnum(PrefixPosition.beyond)].violation = true;
        return result;
    }
};

test "safety initialized-prefix append derives residency at the old boundary" {
    const append = PrefixPosition.append();
    const repeats = append.repeat();
    const read = PrefixPosition.requireResident();
    for (0..16) |index| {
        for (0..16) |len| {
            const entry = PrefixPosition.classify(index, len);
            const concrete = PrefixPosition.classify(index, len + 1);
            try std.testing.expect(append.rows[@intFromEnum(entry)].returns & concrete.bit() != 0);
            for (0..16) |iterations| {
                const exit = PrefixPosition.classify(index, len + iterations);
                try std.testing.expect(repeats.rows[@intFromEnum(entry)].returns & exit.bit() != 0);
            }
        }
    }
    const boundary = @intFromEnum(PrefixPosition.boundary);
    try std.testing.expect(repeats.then(read).rows[boundary].violation);
    const required_first_append = append.then(repeats).then(read);
    try std.testing.expectEqual(Relation(1).Row{ .returns = PrefixPosition.occupied.bit() }, required_first_append.rows[boundary]);
    try std.testing.expect(required_first_append.rows[@intFromEnum(PrefixPosition.beyond)].violation);
}

test "safety a region contract checks custody on every normal return" {
    const Frame = Relation(3);
    const insert = Frame.liftState(ResidentFrame, @as(ResidentOperation, .insert));
    const observe = Frame.liftState(ResidentFrame, @as(ResidentOperation, .observe));
    const declared = insert.then(observe);
    const no_effect = Frame.identity();
    const admitted = insert.admittedEntries();
    try std.testing.expect(Frame.implementsContract(admitted, 0, &.{declared}, &.{declared}));
    try std.testing.expect(!Frame.implementsContract(admitted, 0, &.{no_effect}, &.{declared}));
    try std.testing.expect(!Frame.implementsContract(admitted, 0, &.{declared.join(no_effect)}, &.{declared}));
    try std.testing.expect(!Frame.implementsContract(admitted, 0, &.{observe.then(insert)}, &.{declared}));
}

test "safety outcome contracts preserve distinct custody on success and failure" {
    const Frame = Relation(3);
    const insert = Frame.liftState(ResidentFrame, @as(ResidentOperation, .insert));
    const observe = Frame.liftState(ResidentFrame, @as(ResidentOperation, .observe));
    const unchanged = Frame.identity();
    const admitted = insert.admittedEntries();
    const declared = [_]Frame{ insert, unchanged };
    try std.testing.expect(Frame.implementsContract(admitted, 0, &declared, &declared));
    try std.testing.expect(!Frame.implementsContract(admitted, 0, &.{ unchanged, insert }, &declared));
    try std.testing.expect(!Frame.implementsContract(admitted, 0, &.{ insert, unchanged.join(insert) }, &declared));
    // A violation can happen before returning any language outcome.
    const no_return_violation = observe.then(Frame{});
    try std.testing.expect(!Frame.implementsContract(admitted, no_return_violation.violatingEntries(), &declared, &declared));

    const entry: ResidentFrame = .{ .local_owned = true, .write_allowed = true };
    const index: u9 = @bitCast(entry);
    try std.testing.expect(!declared[0].then(observe).rows[index].violation);
    try std.testing.expect(declared[1].then(observe).rows[index].violation);
}
