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

const decisions = @import("decision_transformer.zig");
const Coordinates = enum(u32) {
    reference,
    saved,
    first,
    second,
    pending,

    fn slot(self: Coordinates) decisions.Slot {
        return @enumFromInt(@intFromEnum(self));
    }
};

fn entryBit(state: Machine.Index, slot: decisions.Slot) bool {
    return state & (@as(Machine.Index, 1) << @as(u3, @intCast(@intFromEnum(slot)))) != 0;
}

const DecisionInput = struct {
    bits: Machine.Index,

    pub fn read(self: @This(), slot: decisions.Slot) bool {
        return entryBit(self.bits, slot);
    }
};

fn decisionStep(operation: Machine.Operation, context: *decisions.Context, allocator: std.mem.Allocator) !decisions.Transformer {
    const reference = Coordinates.reference.slot();
    const saved = Coordinates.saved.slot();
    const first = Coordinates.first.slot();
    const second = Coordinates.second.slot();
    const pending = Coordinates.pending.slot();
    const target = try context.variable(reference);
    return switch (operation) {
        .capture => .{ .writes = try allocator.dupe(decisions.Write, &.{.{ .slot = saved, .value = target }}) },
        .retarget => .{ .writes = try allocator.dupe(decisions.Write, &.{.{ .slot = reference, .value = try context.select(target, .no, .yes) }}) },
        .complete => .{ .writes = try allocator.dupe(decisions.Write, &.{.{ .slot = pending, .value = .no }}) },
        .diverge => .{ .returns = .no },
        .copy_indirect => blk: {
            const left = try context.variable(first);
            const right = try context.variable(second);
            const value = try context.select(try context.variable(saved), right, left);
            const blocked = try context.select(target, .no, try context.variable(pending));
            break :blk .{
                .returns = try context.select(blocked, .no, .yes),
                .violates = blocked,
                .writes = try allocator.dupe(decisions.Write, &.{
                    .{ .slot = first, .value = try context.select(target, left, value) },
                    .{ .slot = second, .value = try context.select(target, value, right) },
                }),
            };
        },
    };
}

fn applyDecision(transformer: decisions.Transformer, context: *const decisions.Context, entry: Machine.Index) Machine.Summary.Row {
    const input: DecisionInput = .{ .bits = entry };
    const violation = context.evaluate(transformer.violates, input);
    if (!context.evaluate(transformer.returns, input)) return .{ .violation = violation };
    var output = entry;
    for (transformer.writes) |write| {
        const mask = @as(Machine.Index, 1) << @as(u3, @intCast(@intFromEnum(write.slot)));
        output = if (context.evaluate(write.value, input)) output | mask else output & ~mask;
    }
    return .{ .exits = Machine.Summary.bit(output), .violation = violation };
}

test "safety transformer decision formulas match concrete execution" {
    const operations = std.enums.values(Machine.Operation);
    for (operations) |a| for (operations) |b| for (operations) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var context: decisions.Context = .{ .allocator = allocator };
        defer context.deinit();
        const first = try decisionStep(a, &context, allocator);
        const second = try decisionStep(b, &context, allocator);
        const third = try decisionStep(c, &context, allocator);
        const composed = try (try first.then(second, &context, allocator)).then(third, &context, allocator);
        for (0..32) |index| {
            const entry: Machine.Index = @intCast(index);
            try std.testing.expectEqualDeep(Machine.interpret(entry, &.{ a, b, c }), applyDecision(composed, &context, entry));
        }
    };
}

test "safety transformer decision formulas retain one row per independent conditional write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    var summary: decisions.Transformer = .{};
    for (0..64) |index| {
        const test_slot: decisions.Slot = @enumFromInt(index * 2);
        const output: decisions.Slot = @enumFromInt(index * 2 + 1);
        const yes = [_]decisions.Write{.{ .slot = output, .value = .yes }};
        const no = [_]decisions.Write{.{ .slot = output, .value = .no }};
        const branch = try decisions.Transformer.branch(try context.variable(test_slot), .{ .writes = &yes }, .{ .writes = &no }, &context, allocator);
        summary = try summary.then(branch, &context, allocator);
        try std.testing.expectEqual(index + 1, summary.writes.len);
        try std.testing.expectEqual(try context.variable(test_slot), summary.writes[index].value);
    }
}

fn decisionRelation(operation: Machine.Operation, context: *decisions.Context, allocator: std.mem.Allocator) !decisions.Relation {
    const transformer = try decisionStep(operation, context, allocator);
    const footprint = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(),   Coordinates.first.slot(),
        Coordinates.second.slot(),    Coordinates.pending.slot(),
    };
    return decisions.Relation.fromTransformer(transformer, &footprint, context);
}

const RelationInput = struct {
    entry: Machine.Index,
    exit: Machine.Index,

    pub fn read(self: @This(), slot: decisions.Slot) bool {
        const index = @intFromEnum(slot);
        std.debug.assert(index % 3 != 1);
        return entryBit(if (index % 3 == 0) self.entry else self.exit, @enumFromInt(index / 3));
    }
};

fn evaluateRelation(relation: decisions.Relation, context: *const decisions.Context, entry: Machine.Index) Machine.Summary.Row {
    var result: Machine.Summary.Row = .{
        .violation = context.evaluate(relation.violates, RelationInput{ .entry = entry, .exit = 0 }),
    };
    for (0..32) |exit| {
        const index: Machine.Index = @intCast(exit);
        if (context.evaluate(relation.returns, RelationInput{ .entry = entry, .exit = index }))
            result.exits |= Machine.Summary.bit(index);
    }
    return result;
}

test "safety transformer decision relations preserve correlated nondeterministic outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const operations = std.enums.values(Machine.Operation);
    var relations: [operations.len]decisions.Relation = undefined;
    for (operations, &relations) |op, *relation| relation.* = try decisionRelation(op, &context, allocator);
    for (operations, relations) |a, first| for (operations, relations) |b, second| {
        const choice = try first.join(second, &context);
        for (operations, relations) |c, third| {
            const composed = try choice.then(third, &context);
            for (0..32) |index| {
                const entry: Machine.Index = @intCast(index);
                try std.testing.expectEqualDeep(
                    Machine.interpret(entry, &.{ a, c }).join(Machine.interpret(entry, &.{ b, c })),
                    evaluateRelation(composed, &context, entry),
                );
            }
        }
    };
}

test "safety transformer decision relations converge by canonical fixed point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const identity = try decisionRelationIdentity(&context);
    const capture = try decisionRelation(.capture, &context, allocator);
    const retarget = try decisionRelation(.retarget, &context, allocator);
    const copy = try decisionRelation(.copy_indirect, &context, allocator);
    const body = try (try capture.then(retarget, &context)).then(copy, &context);
    var closure = identity;
    while (true) {
        const next = try closure.join(try closure.then(body, &context), &context);
        if (std.meta.eql(next, closure)) break;
        closure = next;
    }
    const exact_body = Machine.summarize(.capture).then(Machine.summarize(.retarget)).then(Machine.summarize(.copy_indirect));
    for (0..32) |index| {
        const entry: Machine.Index = @intCast(index);
        var reach: Machine.Summary.Row = .{ .exits = Machine.Summary.bit(entry) };
        while (true) {
            const next = reach.join(exact_body.apply(reach));
            if (std.meta.eql(next, reach)) break;
            reach = next;
        }
        try std.testing.expectEqualDeep(reach, evaluateRelation(closure, &context, entry));
    }
}

fn decisionRelationIdentity(context: *decisions.Context) !decisions.Relation {
    const footprint = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(),   Coordinates.first.slot(),
        Coordinates.second.slot(),    Coordinates.pending.slot(),
    };
    return decisions.Relation.fromTransformer(.{}, &footprint, context);
}

test "safety transformer caller instantiation substitutes aliased entry coordinates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const capture = try decisionStep(.capture, &context, allocator);
    const alias = try capture.instantiate(&.{ Coordinates.reference.slot(), Coordinates.reference.slot() }, &.{}, &context, allocator);
    try std.testing.expectEqual(@as(usize, 0), alias.writes.len);
    const swapped = try capture.instantiate(&.{ Coordinates.saved.slot(), Coordinates.reference.slot() }, &.{}, &context, allocator);
    for (0..32) |raw| {
        const entry: Machine.Index = @intCast(raw);
        var expected: Machine.State = @bitCast(entry);
        expected.reference = expected.saved;
        try std.testing.expectEqual(Machine.Summary.bit(@bitCast(expected)), applyDecision(swapped, &context, entry).exits);
    }
    try std.testing.expectError(error.MissingCoordinate, capture.instantiate(&.{Coordinates.reference.slot()}, &.{}, &context, allocator));
}

test "safety transformer caller instantiation checks conflicting aliased writes on returning paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const dst = Coordinates.first.slot();
    const aliases = [_]decisions.Slot{ dst, dst };
    const first = try context.variable(Coordinates.reference.slot());
    const writes = [_]decisions.Write{
        .{ .slot = Coordinates.reference.slot(), .value = first },
        .{ .slot = Coordinates.saved.slot(), .value = .yes },
    };
    var summary: decisions.Transformer = .{ .writes = &writes };
    try std.testing.expectError(error.ConflictingAliasedWrites, summary.instantiate(&aliases, &.{}, &context, allocator));
    summary.returns = first;
    const distinct = [_][2]decisions.Slot{.{ Coordinates.reference.slot(), Coordinates.saved.slot() }};
    try std.testing.expectError(error.UnprovedSeparation, summary.instantiate(&aliases, &distinct, &context, allocator));
    const instantiated = try summary.instantiate(&aliases, &.{}, &context, allocator);
    try std.testing.expectEqual(try context.variable(dst), instantiated.returns);
    for (0..32) |raw| {
        const entry: Machine.Index = @intCast(raw);
        const expected = if (entryBit(entry, dst)) Machine.Summary.bit(entry) else 0;
        try std.testing.expectEqual(expected, applyDecision(instantiated, &context, entry).exits);
    }
}

test "safety transformer erased dispatch composes admitted contract outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();

    const identity = try decisionRelationIdentity(&context);
    const write = try decisionRelation(.copy_indirect, &context, allocator);
    const complete = try decisionRelation(.complete, &context, allocator);
    const wrong = try decisionRelation(.retarget, &context, allocator);
    const possible_outcomes = try identity.join(write, &context);
    const Product = @import("relation_product.zig").Product;
    const footprint = [_]decisions.Slot{ Coordinates.reference.slot(), Coordinates.saved.slot(), Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot() };
    const accepts = try context.select(write.violates, .no, .yes);
    const outcomes = try Product.fromRelation(possible_outcomes, &footprint, &context, allocator);
    const writer = try Product.fromRelation(write, &footprint, &context, allocator);
    const retarget = try Product.fromRelation(wrong, &footprint, &context, allocator);
    try std.testing.expectEqual(null, try (Product{}).checkContract(accepts, outcomes, &context));
    try std.testing.expectEqual(.unexpected_return, (try retarget.checkContract(accepts, outcomes, &context)).?);
    try std.testing.expectEqual(.stronger_requirement, (try writer.checkContract(.yes, outcomes, &context)).?);

    const published = try writer.publishContract(accepts, outcomes, &context, allocator);
    const call = try published.materialize(&footprint, &context, allocator);
    const call_before_completion = try call.then(complete, &context);
    const call_after_completion = try complete.then(call, &context);
    for (0..32) |index| {
        const entry: Machine.Index = @intCast(index);
        const write_outcome = Machine.interpret(entry, &.{.copy_indirect});
        const expected = if (write_outcome.violation)
            write_outcome
        else
            Machine.interpret(entry, &.{.complete}).join(Machine.interpret(entry, &.{ .copy_indirect, .complete }));
        try std.testing.expectEqualDeep(expected, evaluateRelation(call_before_completion, &context, entry));
        try std.testing.expectEqualDeep(
            Machine.interpret(entry, &.{.complete}).join(Machine.interpret(entry, &.{ .complete, .copy_indirect })),
            evaluateRelation(call_after_completion, &context, entry),
        );
    }
}

test "safety transformer independent relation factors preserve internal correlations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const footprint = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(), Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot(),
    };
    var whole = try decisions.Relation.fromTransformer(.{}, &footprint, &context);
    var factors: decisions.Formula = .yes;
    for (0..2) |index| {
        const pair = footprint[index * 2 ..][0..2];
        const yes = [_]decisions.Write{ .{ .slot = pair[0], .value = .yes }, .{ .slot = pair[1], .value = .yes } };
        const no = [_]decisions.Write{ .{ .slot = pair[0], .value = .no }, .{ .slot = pair[1], .value = .no } };
        const local = try (try decisions.Relation.fromTransformer(.{ .writes = &yes }, pair, &context)).join(
            try decisions.Relation.fromTransformer(.{ .writes = &no }, pair, &context),
            &context,
        );
        factors = try context.select(factors, local.returns, .no);
        const expanded = try (try decisions.Relation.fromTransformer(.{ .writes = &yes }, &footprint, &context)).join(
            try decisions.Relation.fromTransformer(.{ .writes = &no }, &footprint, &context),
            &context,
        );
        whole = try whole.then(expanded, &context);
    }
    const frame = try decisions.Relation.fromTransformer(.{}, footprint[4..], &context);
    const composed: decisions.Relation = .{ .returns = try context.select(factors, frame.returns, .no) };
    try std.testing.expectEqualDeep(whole, composed);
    for (0..32) |index| {
        const entry: Machine.Index = @intCast(index);
        const outputs = evaluateRelation(composed, &context, entry).exits;
        var expected: @TypeOf(outputs) = 0;
        for ([_]Machine.Index{ 0, 3, 12, 15 }) |bits|
            expected |= Machine.Summary.bit((entry & 16) | bits);
        try std.testing.expectEqual(expected, outputs);
    }
}

test "safety transformer product merges connected factors before applying an effect" {
    const product_mod = @import("relation_product.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const scope = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(), Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot(),
    };
    var product: product_mod.Product = .{};
    var full = try decisionRelationIdentity(&context);
    for (0..2) |index| {
        const pair = scope[index * 2 ..][0..2];
        const yes = [_]decisions.Write{ .{ .slot = pair[0], .value = .yes }, .{ .slot = pair[1], .value = .yes } };
        const no = [_]decisions.Write{ .{ .slot = pair[0], .value = .no }, .{ .slot = pair[1], .value = .no } };
        const local = try (try decisions.Relation.fromTransformer(.{ .writes = &yes }, pair, &context)).join(
            try decisions.Relation.fromTransformer(.{ .writes = &no }, pair, &context),
            &context,
        );
        try product.append(.{ .footprint = pair, .relation = local }, &context, allocator);
        const untouched: []const decisions.Slot = if (index == 0) scope[2..] else &.{ scope[0], scope[1], scope[4] };
        full = try full.then(try local.frame(untouched, &context), &context);
    }
    try std.testing.expectEqual(@as(usize, 2), product.factors.items.len);
    const glue_scope = [_]decisions.Slot{ scope[0], scope[2] };
    const writes = [_]decisions.Write{.{ .slot = scope[2], .value = try context.variable(scope[0]) }};
    const glue = try decisions.Relation.fromTransformer(.{ .writes = &writes }, &glue_scope, &context);
    try product.append(.{ .footprint = &glue_scope, .relation = glue }, &context, allocator);
    try std.testing.expectEqual(@as(usize, 1), product.factors.items.len);
    try std.testing.expectEqualSlices(decisions.Slot, scope[0..4], product.factors.items[0].footprint);
    try std.testing.expectEqualDeep(
        try full.then(try glue.frame(&.{ scope[1], scope[3], scope[4] }, &context), &context),
        try product.materialize(&scope, &context, allocator),
    );
}

test "safety transformer product keeps failure order across independent partial effects" {
    const product_mod = @import("relation_product.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const a = Coordinates.reference.slot();
    const b = Coordinates.saved.slot();
    const remaining = comptime [_]decisions.Slot{ Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot() };
    const witness = try context.variable(a);
    // No return when a is false. A different coordinate can fail, but
    // only after the first operation returns.
    const pass: product_mod.Factor = .{
        .footprint = &.{a},
        .relation = try decisions.Relation.fromTransformer(.{ .returns = witness }, &.{a}, &context),
    };
    const fault: product_mod.Factor = .{
        .footprint = &.{b},
        .relation = try decisions.Relation.fromTransformer(.{
            .returns = try context.select(try context.variable(b), .no, .yes),
            .violates = try context.variable(b),
        }, &.{b}, &context),
    };
    var forward: product_mod.Product = .{};
    try forward.append(pass, &context, allocator);
    try forward.append(fault, &context, allocator);
    var reverse: product_mod.Product = .{};
    try reverse.append(fault, &context, allocator);
    try reverse.append(pass, &context, allocator);
    try std.testing.expectEqual(@as(usize, 2), forward.factors.items.len);
    try std.testing.expectEqual(@as(usize, 2), reverse.factors.items.len);
    const scope = comptime [_]decisions.Slot{ Coordinates.reference.slot(), Coordinates.saved.slot() } ++ remaining;
    const first = try pass.relation.frame(&.{b}, &context);
    const second = try fault.relation.frame(&.{a}, &context);
    const left = try forward.materialize(&scope, &context, allocator);
    const right = try reverse.materialize(&scope, &context, allocator);
    try std.testing.expectEqualDeep(try (try first.then(second, &context)).frame(&remaining, &context), left);
    try std.testing.expectEqualDeep(try (try second.then(first, &context)).frame(&remaining, &context), right);
    for (0..32) |raw| {
        const entry: Machine.Index = @intCast(raw);
        try std.testing.expectEqual(entryBit(entry, a) and entryBit(entry, b), evaluateRelation(left, &context, entry).violation);
        try std.testing.expectEqual(entryBit(entry, b), evaluateRelation(right, &context, entry).violation);
    }
}

test "safety transformer least fixed point for mutual recursion matches concrete summaries" {
    const recursion = @import("recursive_transformer.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const identity = try decisionRelationIdentity(&context);
    const toggle = try decisionRelation(.retarget, &context, allocator);
    const write = try decisionRelation(.copy_indirect, &context, allocator);
    const complete = try decisionRelation(.complete, &context, allocator);
    const equations = [_]recursion.Equation{
        .{ .direct = identity, .alternatives = &.{.{
            .calls = &.{ .{ .callee = 1, .prefix = toggle }, .{ .callee = 1, .prefix = complete } },
            .suffix = identity,
        }} },
        .{ .alternatives = &.{.{ .calls = &.{.{ .callee = 0, .prefix = write }}, .suffix = identity }} },
        .{ .alternatives = &.{.{ .calls = &.{.{ .callee = 2, .prefix = write }}, .suffix = identity }} },
    };
    var results: [equations.len]decisions.Relation = undefined;
    try recursion.solve(&equations, &results, &context, .{});

    const exact_identity = Machine.Summary.identity();
    const exact_write = Machine.summarize(.copy_indirect);
    const exact_toggle = Machine.summarize(.retarget);
    const exact_complete = Machine.summarize(.complete);
    var exact: [3]Machine.Summary = @splat(.{});
    while (true) {
        const next = [3]Machine.Summary{
            exact_identity.join(exact_toggle.then(exact[1]).then(exact_complete).then(exact[1])),
            exact_write.then(exact[0]),
            exact_write.then(exact[2]),
        };
        if (std.meta.eql(next, exact)) break;
        exact = next;
    }
    try std.testing.expectEqual(decisions.Formula.no, results[2].returns);
    try std.testing.expect(results[2].violates != .no);
    for (results, exact) |actual, oracle| for (oracle.rows, 0..) |row, index| {
        try std.testing.expectEqualDeep(row, evaluateRelation(actual, &context, @intCast(index)));
    };
}

test "safety transformer relational instantiation permutes formal cells and frames untouched cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const footprint = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(),   Coordinates.first.slot(),
        Coordinates.second.slot(),    Coordinates.pending.slot(),
    };
    const formals = footprint[0..2];
    const capture = try decisionStep(.capture, &context, allocator);
    const relation = try decisions.Relation.fromTransformer(capture, formals, &context);
    const a = Coordinates.second.slot();
    const b = Coordinates.first.slot();
    const instantiated = try relation.instantiate(&.{ a, b }, &footprint, &context);
    try std.testing.expectError(error.UnprovedSeparation, relation.instantiate(&.{ a, a }, &footprint, &context));
    try std.testing.expectError(error.MissingCoordinate, relation.instantiate(&.{ a, b }, formals, &context));
    for (0..32) |raw| {
        const entry: Machine.Index = @intCast(raw);
        var expected: Machine.State = @bitCast(entry);
        expected.first = expected.second;
        const outcome = evaluateRelation(instantiated, &context, entry);
        try std.testing.expect(!outcome.violation);
        try std.testing.expectEqual(Machine.Summary.bit(@bitCast(expected)), outcome.exits);
    }
}

test "safety transformer published roots survive discarding the work context" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const work_allocator = arena.allocator();
    var work: decisions.Context = .{ .allocator = work_allocator };
    var published: decisions.Context = .{ .allocator = a };
    defer published.deinit();
    const capture = try decisionRelation(.capture, &work, work_allocator);
    const write = try decisionRelation(.copy_indirect, &work, work_allocator);
    const summary = try capture.then(write, &work);
    var roots = [_]decisions.Formula{ summary.returns, summary.violates, summary.returns };
    for (128..192) |index| _ = try work.variable(@enumFromInt(index));
    const interned = work.nodes.count();
    try work.copyRoots(&published, &roots);
    try std.testing.expectEqual(roots[0], roots[2]);
    try std.testing.expect(published.nodes.count() < interned);
    try std.testing.expectEqual(@as(usize, 0), published.decisions.count());
    _ = arena.reset(.free_all);

    const retained: decisions.Relation = .{ .returns = roots[0], .violates = roots[1] };
    for (0..32) |index| {
        const entry: Machine.Index = @intCast(index);
        try std.testing.expectEqualDeep(
            Machine.interpret(entry, &.{ .capture, .copy_indirect }),
            evaluateRelation(retained, &published, entry),
        );
    }
}

test "safety reduced products compose associatively against all concrete operation triples" {
    const Product = @import("relation_product.zig").Product;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();

    const scope = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(), Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot(),
    };
    const operations = std.enums.values(Machine.Operation);
    var products: [operations.len]Product = undefined;
    for (operations, &products) |operation, *product| {
        product.* = .{};
        const footprint: []const decisions.Slot = switch (operation) {
            .capture => scope[0..2],
            .retarget => scope[0..1],
            .copy_indirect => &scope,
            .complete => scope[4..5],
            .diverge => &.{},
        };
        const transformer = try decisionStep(operation, &context, allocator);
        try product.append(.{
            .footprint = footprint,
            .relation = try decisions.Relation.fromTransformer(transformer, footprint, &context),
        }, &context, allocator);
    }

    for (operations, products) |a, first| {
        for (operations, products) |b, second| {
            for (operations, products) |c, third| {
                const left = try (try first.then(second, &context, allocator)).then(third, &context, allocator);
                const right = try first.then(try second.then(third, &context, allocator), &context, allocator);
                const relation = try left.materialize(&scope, &context, allocator);
                try std.testing.expectEqualDeep(relation, try right.materialize(&scope, &context, allocator));
                for (0..32) |raw| {
                    const entry: Machine.Index = @intCast(raw);
                    try std.testing.expectEqualDeep(
                        Machine.interpret(entry, &.{ a, b, c }),
                        evaluateRelation(relation, &context, entry),
                    );
                }
            }
        }
    }
}

test "safety product composition preserves both returning and violating outcomes" {
    const Product = @import("relation_product.zig").Product;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const pending = Coordinates.pending.slot();
    const scope = [_]decisions.Slot{pending};
    var access: Product = .{};
    try access.append(.{ .footprint = &scope, .relation = try decisions.Relation.fromTransformer(.{
        .violates = try context.variable(pending),
    }, &scope, &context) }, &context, allocator);
    var completion: Product = .{};
    try completion.append(.{ .footprint = &scope, .relation = try decisions.Relation.fromTransformer(.{
        .writes = &.{.{ .slot = pending, .value = .no }},
    }, &scope, &context) }, &context, allocator);
    const early = try (try access.then(completion, &context, allocator)).materialize(&scope, &context, allocator);
    const late = try (try completion.then(access, &context, allocator)).materialize(&scope, &context, allocator);
    try std.testing.expectEqual(early.returns, late.returns);
    try std.testing.expectEqual(decisions.Formula.no, late.violates);
    try std.testing.expectEqual(try context.variable(decisions.Relation.coordinate(pending, .input)), early.violates);
}

test "safety bound product matches eager instantiation without rebuilding local decisions" {
    const Product = @import("relation_product.zig").Product;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decisions.Context = .{ .allocator = allocator };
    defer context.deinit();
    const scope = comptime [_]decisions.Slot{
        Coordinates.reference.slot(), Coordinates.saved.slot(), Coordinates.first.slot(), Coordinates.second.slot(), Coordinates.pending.slot(),
    };
    var product: Product = .{};
    try product.append(.{ .footprint = scope[0..2], .relation = try decisions.Relation.fromTransformer(.{
        .writes = &.{.{ .slot = scope[0], .value = try context.variable(scope[1]) }},
    }, scope[0..2], &context) }, &context, allocator);
    const flag = try context.variable(scope[2]);
    try product.append(.{ .footprint = scope[2..3], .relation = try decisions.Relation.fromTransformer(.{
        .returns = flag,
        .violates = flag,
    }, scope[2..3], &context) }, &context, allocator);
    const eager = try product.materialize(scope[0..4], &context, allocator);
    var mapped: [scope.len]bool = undefined;
    const Truth = decisions.Context.Truth;
    var scratch: std.AutoHashMapUnmanaged(decisions.Formula, Truth) = .empty;
    defer scratch.deinit(allocator);
    for ([_][4]decisions.Slot{
        .{ scope[0], scope[1], scope[2], scope[3] },
        .{ scope[4], scope[2], scope[0], scope[1] },
    }) |mapping| {
        const expected = try eager.instantiate(&mapping, &scope, &context);
        const before = context.nodes.count();
        const bound = try product.bind(&context, &mapping, &mapped);
        var concrete: [32]Machine.Summary.Row = undefined;
        for (0..32) |raw_entry| {
            const entry: Machine.Index = @intCast(raw_entry);
            const result = evaluateRelation(expected, &context, entry);
            concrete[raw_entry] = result;
            try std.testing.expectEqual(result.violation, bound.violates(DecisionInput{ .bits = entry }));
            for (0..32) |raw_exit| {
                const exit: Machine.Index = @intCast(raw_exit);
                try std.testing.expectEqual(
                    result.exits & Machine.Summary.bit(exit) != 0,
                    bound.returns(DecisionInput{ .bits = entry }, DecisionInput{ .bits = exit }),
                );
            }
        }
        for (0..std.math.pow(usize, 3, scope.len)) |assignment| {
            var digits = assignment;
            var entry: [scope.len]Truth = undefined;
            for (&entry) |*cell| {
                cell.* = @enumFromInt(digits % 3);
                digits /= 3;
            }
            var returns: u32 = 0;
            var violation = false;
            for (concrete, 0..) |row, raw| {
                const bits: Machine.Index = @intCast(raw);
                for (entry, scope) |cell, slot| {
                    if (cell != .either and entryBit(bits, slot) != (cell == .yes)) break;
                } else {
                    returns |= row.exits;
                    violation = violation or row.violation;
                }
            }
            var exit: [scope.len]Truth = undefined;
            const result = try bound.apply(&entry, &exit, &scratch, allocator);
            try std.testing.expectEqual(returns != 0, result.may_return);
            try std.testing.expectEqual(violation, result.may_violate);
            if (returns == 0) continue;
            for (exit, scope) |cell, slot| {
                var low = false;
                var high = false;
                for (0..32) |raw| {
                    const bits: Machine.Index = @intCast(raw);
                    if (returns & Machine.Summary.bit(bits) == 0) continue;
                    if (entryBit(bits, slot)) high = true else low = true;
                }
                const expected_cell: Truth = if (low and high) .either else if (high) .yes else .no;
                try std.testing.expectEqual(expected_cell, cell);
            }
        }
        try std.testing.expectEqual(before, context.nodes.count());
    }
    try std.testing.expectError(error.UnprovedSeparation, product.bind(&context, &.{ scope[0], scope[0], scope[2] }, &mapped));
    try std.testing.expectError(error.MissingCoordinate, product.bind(&context, &.{ scope[0], scope[1] }, &mapped));
}
