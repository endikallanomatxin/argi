//! Concrete two-element oracle for compositional opaque custody.
const std = @import("std");
const decision = @import("decision_transformer.zig");
const Slot = @import("decision_transformer.zig").Slot;

const Operation = enum { insert, grow, select_first, use_saved, extract_first, destroy };
const Fact = enum(u32) {
    first,
    second,
    saved_live,
    extracted,
    pending,

    fn slot(self: Fact) Slot {
        return @enumFromInt(@intFromEnum(self));
    }
};

const State = packed struct(u5) {
    first: bool,
    second: bool,
    saved_live: bool,
    extracted: bool,
    pending: bool,

    pub fn read(self: State, slot: Slot) bool {
        return @as(u5, @bitCast(self)) & (@as(u5, 1) << @as(u3, @intCast(@intFromEnum(slot)))) != 0;
    }

    fn step(self: *State, operation: Operation) bool {
        switch (operation) {
            .insert => {
                if (self.pending or self.second) return false;
                if (self.first) self.second = true else self.first = true;
            },
            .grow => {
                if (self.pending) return false;
                self.saved_live = false;
            },
            .select_first => {
                if (!self.first) return false;
                self.saved_live = true;
            },
            .use_saved => if (!self.saved_live) return false,
            .extract_first => {
                if (self.pending or !self.first or self.extracted) return false;
                self.first = self.second;
                self.second = false;
                self.saved_live = false;
                self.extracted = true;
            },
            .destroy => {
                if (self.pending) return false;
                self.first = false;
                self.second = false;
                self.saved_live = false;
            },
        }
        return true;
    }
};

fn guardedWrite(context: *decision.Context, condition: decision.Formula, writes: []const decision.Write) !decision.Transformer {
    return .{
        .returns = condition,
        .violates = try context.select(condition, .no, .yes),
        .writes = writes,
    };
}

fn summarize(context: *decision.Context, operation: Operation) !decision.Transformer {
    const allocator = context.allocator;
    const first = try context.variable(Fact.first.slot());
    const second = try context.variable(Fact.second.slot());
    const saved = try context.variable(Fact.saved_live.slot());
    const pending = try context.variable(Fact.pending.slot());
    const accessible = try context.select(pending, .no, .yes);
    return switch (operation) {
        .insert => guardedWrite(context, try context.select(second, .no, accessible), try allocator.dupe(decision.Write, &.{
            .{ .slot = Fact.first.slot(), .value = .yes },
            .{ .slot = Fact.second.slot(), .value = first },
        })),
        .grow => guardedWrite(context, accessible, comptime &.{.{ .slot = Fact.saved_live.slot(), .value = .no }}),
        .select_first => guardedWrite(context, first, comptime &.{.{ .slot = Fact.saved_live.slot(), .value = .yes }}),
        .use_saved => guardedWrite(context, saved, &.{}),
        .extract_first => guardedWrite(
            context,
            try context.select(first, try context.select(try context.variable(Fact.extracted.slot()), .no, accessible), .no),
            try allocator.dupe(decision.Write, &.{
                .{ .slot = Fact.first.slot(), .value = second },
                .{ .slot = Fact.second.slot(), .value = .no },
                .{ .slot = Fact.saved_live.slot(), .value = .no },
                .{ .slot = Fact.extracted.slot(), .value = .yes },
            }),
        ),
        .destroy => guardedWrite(context, accessible, comptime &.{
            .{ .slot = Fact.first.slot(), .value = .no },
            .{ .slot = Fact.second.slot(), .value = .no },
            .{ .slot = Fact.saved_live.slot(), .value = .no },
        }),
    };
}

fn apply(summary: decision.Transformer, context: *decision.Context, before: State) !?State {
    const returns = context.evaluate(summary.returns, before);
    try std.testing.expectEqual(!returns, context.evaluate(summary.violates, before));
    if (!returns) return null;
    var after: u5 = @bitCast(before);
    for (summary.writes) |write| {
        const mask = @as(u5, 1) << @as(u3, @intCast(@intFromEnum(write.slot)));
        after = if (context.evaluate(write.value, before)) after | mask else after & ~mask;
    }
    return @bitCast(after);
}

test "safety transformer custody and observations agree with all concrete operation triples" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const operations = std.enums.values(Operation);
    var summaries: [operations.len]decision.Transformer = undefined;
    for (operations, &summaries) |op, *out| out.* = try summarize(&context, op);
    for (operations, summaries) |a, left| for (operations, summaries) |b, middle| for (operations, summaries) |c, right| {
        const composed = try (try left.then(middle, &context, allocator)).then(right, &context, allocator);
        for (0..32) |raw| {
            const before: State = @bitCast(@as(u5, @intCast(raw)));
            var expected = before;
            const valid = expected.step(a) and expected.step(b) and expected.step(c);
            try std.testing.expectEqual(if (valid) @as(?State, expected) else null, try apply(composed, &context, before));
        }
    };
}

test "safety transformer relocation keeps old elements owned while retiring saved views" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context: decision.Context = .{ .allocator = allocator };
    defer context.deinit();
    const before: State = .{ .first = true, .second = true, .saved_live = true, .extracted = false, .pending = false };
    const grow = try summarize(&context, .grow);
    const read = try summarize(&context, .use_saved);
    try std.testing.expectEqual(null, try apply(try grow.then(read, &context, allocator), &context, before));
    const select_first = try summarize(&context, .select_first);
    const fresh = try (try grow.then(select_first, &context, allocator)).then(read, &context, allocator);
    try std.testing.expectEqual(before, (try apply(fresh, &context, before)).?);
    const extract = try summarize(&context, .extract_first);
    const destroy = try summarize(&context, .destroy);
    const cleanup = try (try fresh.then(extract, &context, allocator)).then(destroy, &context, allocator);
    const after = (try apply(cleanup, &context, before)).?;
    try std.testing.expect(after.extracted and !after.first and !after.second and !after.saved_live);
}
