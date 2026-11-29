//! Run with zig run -O ReleaseFast transformer_benchmark.zig -- MODE WIDTH.
const std = @import("std");
const guarded = @import("guarded_transformer.zig");
const decision = @import("decision_transformer.zig");

const Mode = enum { guarded_rows, decision_writes, decision_relation, correlated_full, correlated_local };

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.ExpectedModeAndWidth;
    const mode = std.meta.stringToEnum(Mode, arguments[1]) orelse return error.InvalidMode;
    const width = try std.fmt.parseInt(u16, arguments[2], 10);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var context: decision.Context = .{ .allocator = arena.allocator() };
    defer context.deinit();
    const start = std.Io.Clock.awake.now(init.io);
    const rows = switch (mode) {
        .guarded_rows => try guardedRows(arena.allocator(), width),
        .decision_writes => try decisionWrites(arena.allocator(), &context, width, false),
        .decision_relation => try decisionWrites(arena.allocator(), &context, width, true),
        .correlated_full => try correlatedRelations(arena.allocator(), &context, width, false),
        .correlated_local => try correlatedRelations(arena.allocator(), &context, width, true),
    };
    const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    std.debug.print("{s} {d} {d} {d} {d} {d} {d}\n", .{
        @tagName(mode),        width,   rows, context.nodes.count(), context.decisions.count(),
        arena.queryCapacity(), elapsed,
    });
}

fn guardedRows(allocator: std.mem.Allocator, width: usize) !usize {
    var summary = guarded.Transformer.identity;
    for (0..width) |index| {
        const input: guarded.Slot = @enumFromInt(index * 2);
        const output: guarded.Slot = @enumFromInt(index * 2 + 1);
        const branches = [_]guarded.Alternative{
            .{
                .guard = &.{.{ .slot = input, .value = true }},
                .result = .{ .returns = &.{.{ .slot = output, .value = .{ .constant = true } }} },
            },
            .{
                .guard = &.{.{ .slot = input, .value = false }},
                .result = .{ .returns = &.{.{ .slot = output, .value = .{ .constant = false } }} },
            },
        };
        summary = try summary.then(.{ .alternatives = &branches }, allocator);
    }
    return summary.alternatives.len;
}

fn decisionWrites(allocator: std.mem.Allocator, context: *decision.Context, width: usize, relational: bool) !usize {
    var summary: decision.Transformer = .{};
    const footprint = try allocator.alloc(guarded.Slot, if (relational) width * 2 else 0);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    var relation: decision.Relation = if (relational) try decision.Relation.fromTransformer(.{}, footprint, context) else .{};
    for (0..width) |index| {
        const input: guarded.Slot = @enumFromInt(index * 2);
        const output: guarded.Slot = @enumFromInt(index * 2 + 1);
        const yes = [_]decision.Write{.{ .slot = output, .value = .yes }};
        const no = [_]decision.Write{.{ .slot = output, .value = .no }};
        const next = try decision.Transformer.branch(try context.variable(input), .{ .writes = &yes }, .{ .writes = &no }, context, allocator);
        if (relational) {
            relation = try relation.then(try decision.Relation.fromTransformer(next, footprint, context), context);
        } else {
            summary = try summary.then(next, context, allocator);
        }
    }
    if (relational) {
        if (relation.returns == .no or relation.violates != .no) return error.UnexpectedBenchmarkResult;
        return 1; // A single relation root, measured separately from its nodes.
    }
    return summary.writes.len;
}

fn correlatedRelations(allocator: std.mem.Allocator, context: *decision.Context, width: usize, local: bool) !usize {
    const footprint = try allocator.alloc(guarded.Slot, width * 2);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const factors = try allocator.alloc(decision.Relation, if (local) width else 1);
    if (!local) factors[0] = try decision.Relation.fromTransformer(.{}, footprint, context);
    for (0..width) |index| {
        const a = footprint[index * 2];
        const b = footprint[index * 2 + 1];
        const scope = if (local) footprint[index * 2 ..][0..2] else footprint;
        const yes = [_]decision.Write{ .{ .slot = a, .value = .yes }, .{ .slot = b, .value = .yes } };
        const no = [_]decision.Write{ .{ .slot = a, .value = .no }, .{ .slot = b, .value = .no } };
        const choice = try (try decision.Relation.fromTransformer(.{ .writes = &yes }, scope, context)).join(
            try decision.Relation.fromTransformer(.{ .writes = &no }, scope, context),
            context,
        );
        if (local)
            factors[index] = choice
        else
            factors[0] = try factors[0].then(choice, context);
    }
    for (factors) |factor| if (factor.returns == .no or factor.violates != .no) return error.UnexpectedBenchmarkResult;
    return factors.len;
}
