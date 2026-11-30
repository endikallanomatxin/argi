//! Run with zig run -O ReleaseFast transformer_benchmark.zig -- MODE WIDTH.
const std = @import("std");
const guarded = @import("guarded_transformer.zig");
const decision = @import("decision_transformer.zig");
const Product = @import("relation_product.zig").Product;

const Mode = enum { guarded_rows, decision_writes, decision_relation, correlated_full, correlated_local, correlated_product, deferred_apply, retention_batched, retention_serial, retention_split_order, retention_factored, retention_call_full, retention_call_mixed, retention_call_factored };

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.ExpectedModeAndWidth;
    const mode = std.meta.stringToEnum(Mode, arguments[1]) orelse return error.InvalidMode;
    const width = try std.fmt.parseInt(u16, arguments[2], 10);
    if (mode == .deferred_apply) return measureDeferredApplication(init.io, width);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var context: decision.Context = .{ .allocator = arena.allocator() };
    defer context.deinit();
    var roots: std.ArrayList(decision.Formula) = .empty;
    defer roots.deinit(std.heap.page_allocator);
    const start = std.Io.Clock.awake.now(init.io);
    const rows = switch (mode) {
        .guarded_rows => try guardedRows(arena.allocator(), width),
        .decision_writes => try decisionWrites(arena.allocator(), &context, width, false, &roots),
        .decision_relation => try decisionWrites(arena.allocator(), &context, width, true, &roots),
        .correlated_full => try correlatedRelations(arena.allocator(), &context, width, .full, &roots),
        .correlated_local => try correlatedRelations(arena.allocator(), &context, width, .local, &roots),
        .correlated_product => try correlatedRelations(arena.allocator(), &context, width, .product, &roots),
        .retention_batched, .retention_serial, .retention_split_order, .retention_factored, .retention_call_full, .retention_call_mixed, .retention_call_factored => try retentionRelations(&context, width, mode, &roots),
        .deferred_apply => unreachable,
    };
    const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    const live = try reachableNodes(&context, roots.items);
    const scratch_bytes = arena.queryCapacity();
    const interned = context.nodes.count();
    const cached = context.decisions.count();
    var published_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer published_arena.deinit();
    var published: decision.Context = .{ .allocator = published_arena.allocator() };
    defer published.deinit();
    const publication_start = std.Io.Clock.awake.now(init.io);
    try context.copyRoots(&published, roots.items);
    const publication_ns = publication_start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    if (published.nodes.count() != live or published.decisions.count() != 0)
        return error.UnexpectedBenchmarkResult;
    context.deinit();
    context = .{ .allocator = arena.allocator() };
    _ = arena.reset(.free_all);
    std.debug.print("{s} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        @tagName(mode),                  width,          rows, interned, cached, scratch_bytes, elapsed, live,
        published_arena.queryCapacity(), publication_ns,
    });
    if (mode == .decision_relation or mode == .correlated_full)
        try measureReuse(init.io, mode, width, &published, roots.items);
}

fn retentionRelations(
    context: *decision.Context,
    width: u16,
    mode: Mode,
    roots: *std.ArrayList(decision.Formula),
) !usize {
    const allocator = context.allocator;
    const footprint = try allocator.alloc(guarded.Slot, @as(usize, width) * 2);
    defer allocator.free(footprint);
    const dependencies = try allocator.alloc(decision.Relation.Dependency, width);
    defer allocator.free(dependencies);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const split = switch (mode) {
        .retention_batched, .retention_serial => false,
        else => true,
    };
    for (dependencies, 0..) |*dependency, index| {
        dependency.* = if (split)
            .{ .value = footprint[index], .domain = footprint[@as(usize, width) + index] }
        else
            .{ .value = footprint[index * 2], .domain = footprint[index * 2 + 1] };
    }
    switch (mode) {
        .retention_call_full => {
            const callee = try decision.Relation.retainDependencies(dependencies, footprint, context);
            const twice = try callee.then(callee, context);
            if (!std.meta.eql(callee, twice)) return error.UnexpectedBenchmarkResult;
            try roots.appendSlice(std.heap.page_allocator, &.{ twice.returns, twice.violates });
            return dependencies.len;
        },
        .retention_call_mixed => {
            const callee = try Product.retention(dependencies, context, allocator);
            const entry = try decision.Relation.fromTransformer(.{}, footprint, context);
            const once = try callee.applySymbolic(entry, footprint, context);
            const twice = try callee.applySymbolic(once, footprint, context);
            if (!std.meta.eql(once, twice)) return error.UnexpectedBenchmarkResult;
            try roots.appendSlice(std.heap.page_allocator, &.{ twice.returns, twice.violates });
            return dependencies.len;
        },
        .retention_factored, .retention_call_factored => {
            const callee = try Product.retention(dependencies, context, allocator);
            const product = if (mode == .retention_call_factored) try callee.then(callee, context, allocator) else callee;
            try roots.append(std.heap.page_allocator, product.violates);
            for (product.factors.items) |factor| try roots.append(std.heap.page_allocator, factor.relation.returns);
            return product.factors.items.len;
        },
        else => {},
    }
    const relation = if (mode != .retention_serial)
        try decision.Relation.retainDependencies(dependencies, footprint, context)
    else blk: {
        if (dependencies.len == 0) break :blk try decision.Relation.fromTransformer(.{}, footprint, context);
        var result = try decision.Relation.retainDependencies(dependencies[0..1], footprint, context);
        for (1..dependencies.len) |index| {
            const next = try decision.Relation.retainDependencies(dependencies[index..][0..1], footprint, context);
            result = try result.then(next, context);
        }
        break :blk result;
    };
    try roots.appendSlice(std.heap.page_allocator, &.{ relation.returns, relation.violates });
    return dependencies.len;
}

fn measureDeferredApplication(io: std.Io, width: usize) !void {
    const repetitions = 4096;
    const allocator = std.heap.page_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const retained = arena.allocator();
    var context: decision.Context = .{ .allocator = retained };
    defer context.deinit();
    var product: Product = .{};
    for (0..width) |index| {
        const left: guarded.Slot = @enumFromInt(index * 2);
        const right: guarded.Slot = @enumFromInt(index * 2 + 1);
        const scope = try retained.dupe(guarded.Slot, &.{ left, right });
        // Each independent pair copies its left entry bit to the right.
        const relation = try decision.Relation.fromTransformer(.{
            .writes = &.{.{ .slot = right, .value = try context.variable(left) }},
        }, scope, &context);
        try product.append(.{ .footprint = scope, .relation = relation }, &context, retained);
    }

    const Truth = decision.Context.Truth;
    const mapping = try retained.alloc(guarded.Slot, width * 2);
    const frame = try retained.alloc(bool, mapping.len);
    const entry = try retained.alloc(Truth, mapping.len);
    const exit = try retained.alloc(Truth, mapping.len);
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const temporary = scratch_arena.allocator();
    var scratch: std.AutoHashMapUnmanaged(decision.Formula, Truth) = .empty;
    defer scratch.deinit(temporary);

    const nodes = context.nodes.count();
    var binding_ns: i96 = 0;
    var application_ns: i96 = 0;
    for (0..repetitions) |iteration| {
        for (mapping, entry, 0..) |*slot, *value, index| {
            slot.* = @enumFromInt(((index / 2 + iteration) % width) * 2 + index % 2);
            value.* = @enumFromInt((index / 2 + iteration + index % 2) % 3);
        }
        const start = std.Io.Clock.awake.now(io);
        const bound = try product.bind(&context, mapping, frame);
        const bound_at = std.Io.Clock.awake.now(io);
        const result = try bound.apply(entry, exit, &scratch, temporary);
        const end = std.Io.Clock.awake.now(io);
        binding_ns += start.durationTo(bound_at).toNanoseconds();
        application_ns += bound_at.durationTo(end).toNanoseconds();
        if (!result.may_return or result.may_violate) return error.UnexpectedBenchmarkResult;
        for (0..width) |pair| {
            if (exit[pair * 2] != entry[pair * 2] or exit[pair * 2 + 1] != entry[pair * 2])
                return error.UnexpectedBenchmarkResult;
        }
    }
    if (nodes != context.nodes.count()) return error.UnexpectedBenchmarkResult;
    std.debug.print("deferred_apply {d} {d} {d} {d} {d} {d} {d}\n", .{
        width, repetitions, binding_ns, application_ns, nodes, arena.queryCapacity(), scratch_arena.queryCapacity(),
    });
}

fn measureReuse(io: std.Io, mode: Mode, width: usize, published: *const decision.Context, roots: []const decision.Formula) !void {
    const repetitions = 128;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var work: decision.Context = .{ .allocator = arena.allocator() };
    defer work.deinit();
    var mapped: [2]decision.Formula = roots[0..2].*;
    const import_start = std.Io.Clock.awake.now(io);
    try published.copyRoots(&work, &mapped);
    const import_ns = import_start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    const effect: decision.Relation = .{ .returns = mapped[0], .violates = mapped[1] };
    var summary = effect;
    const start = std.Io.Clock.awake.now(io);
    for (0..repetitions) |_| summary = try summary.then(effect, &work);
    const compose_ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    // Both workloads assign values independently of previous outputs.
    if (summary.returns != effect.returns or summary.violates != effect.violates)
        return error.UnexpectedBenchmarkResult;
    std.debug.print("reuse {s} {d} {d} {d} {d} {d} {d}\n", .{
        @tagName(mode), width, repetitions, import_ns, compose_ns, work.nodes.count(), arena.queryCapacity(),
    });
    try measureRemapping(io, mode, width, published, roots);
}

fn measureRemapping(io: std.Io, mode: Mode, width: usize, published: *const decision.Context, roots: []const decision.Formula) !void {
    const repetitions = 128;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var work: decision.Context = .{ .allocator = allocator };
    defer work.deinit();
    var imported: [2]decision.Formula = roots[0..2].*;
    try published.copyRoots(&work, &imported);
    const effect: decision.Relation = .{ .returns = imported[0], .violates = imported[1] };
    const footprint = try allocator.alloc(guarded.Slot, width * 2);
    const mapping = try allocator.alloc(guarded.Slot, footprint.len);
    const inverse = try allocator.alloc(guarded.Slot, footprint.len);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    var renamed = effect;
    const start = std.Io.Clock.awake.now(io);
    for (0..repetitions) |iteration| {
        for (mapping, 0..) |*slot, index| {
            const caller = ((index / 2 + iteration) % width) * 2 + (index % 2);
            slot.* = footprint[caller];
            inverse[caller] = footprint[index];
        }
        renamed = try effect.instantiate(mapping, footprint, &work);
    }
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    if (width != 0) {
        const restored = try renamed.instantiate(inverse, footprint, &work);
        if (!std.meta.eql(effect, restored)) return error.UnexpectedBenchmarkResult;
    }
    std.debug.print("remap {s} {d} {d} {d} {d} {d}\n", .{
        @tagName(mode), width, repetitions, elapsed, work.nodes.count(), arena.queryCapacity(),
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

fn decisionWrites(allocator: std.mem.Allocator, context: *decision.Context, width: usize, relational: bool, roots: *std.ArrayList(decision.Formula)) !usize {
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
        try roots.appendSlice(std.heap.page_allocator, &.{ relation.returns, relation.violates });
        return 1; // A single relation root, measured separately from its nodes.
    }
    try roots.appendSlice(std.heap.page_allocator, &.{ summary.returns, summary.violates });
    for (summary.writes) |write| try roots.append(std.heap.page_allocator, write.value);
    return summary.writes.len;
}

fn correlatedRelations(allocator: std.mem.Allocator, context: *decision.Context, width: usize, mode: enum { full, local, product }, roots: *std.ArrayList(decision.Formula)) !usize {
    const footprint = try allocator.alloc(guarded.Slot, width * 2);
    for (footprint, 0..) |*slot, index| slot.* = @enumFromInt(index);
    const factors = try allocator.alloc(decision.Relation, switch (mode) {
        .full => 1,
        .local => width,
        .product => 0,
    });
    var product: Product = .{};
    if (mode == .full) factors[0] = try decision.Relation.fromTransformer(.{}, footprint, context);
    for (0..width) |index| {
        const a = footprint[index * 2];
        const b = footprint[index * 2 + 1];
        const scope = if (mode == .full) footprint else footprint[index * 2 ..][0..2];
        const yes = [_]decision.Write{ .{ .slot = a, .value = .yes }, .{ .slot = b, .value = .yes } };
        const no = [_]decision.Write{ .{ .slot = a, .value = .no }, .{ .slot = b, .value = .no } };
        const choice = try (try decision.Relation.fromTransformer(.{ .writes = &yes }, scope, context)).join(
            try decision.Relation.fromTransformer(.{ .writes = &no }, scope, context),
            context,
        );
        switch (mode) {
            .local => factors[index] = choice,
            .full => factors[0] = try factors[0].then(choice, context),
            .product => try product.append(.{ .footprint = scope, .relation = choice }, context, allocator),
        }
    }
    for (factors) |factor| if (factor.returns == .no or factor.violates != .no) return error.UnexpectedBenchmarkResult;
    if (mode == .product) {
        try roots.append(std.heap.page_allocator, product.violates);
        for (product.factors.items) |factor|
            try roots.append(std.heap.page_allocator, factor.relation.returns);
    } else {
        for (factors) |factor|
            try roots.appendSlice(std.heap.page_allocator, &.{ factor.returns, factor.violates });
    }
    return if (mode == .product) product.factors.items.len else factors.len;
}

fn reachableNodes(context: *const decision.Context, roots: []const decision.Formula) !usize {
    const allocator = std.heap.page_allocator;
    var visited = try std.DynamicBitSetUnmanaged.initEmpty(allocator, context.nodes.count());
    defer visited.deinit(allocator);
    var pending: std.ArrayList(decision.Formula) = .empty;
    defer pending.deinit(allocator);
    try pending.appendSlice(allocator, roots);
    while (pending.pop()) |formula| {
        const raw = @intFromEnum(formula);
        if (raw < 2 or visited.isSet(raw - 2)) continue;
        visited.set(raw - 2);
        const node = context.nodes.keys()[raw - 2];
        try pending.appendSlice(allocator, &.{ node.low, node.high });
    }
    return visited.count();
}
