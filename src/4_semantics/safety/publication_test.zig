//! Evaluate real published interfaces against a small concrete store.
//! The oracle below knows only the programs' promised behavior. It never
//! infers a second summary or reads the production instruction recipes.
const std = @import("std");
const Graph = @import("../global/graph.zig");
const Environment = @import("../frontend_test_support.zig").Environment;
const FunctionEffects = @import("function_effects.zig").FunctionEffects;
const Effect = @import("effect_summary.zig").EffectSummary;
const allocator = std.testing.allocator;

fn find(graph: *const Graph.GlobalSemanticGraph, name: []const u8) !Graph.GlobalFunctionId {
    for (graph.functions.items, 0..) |function, i| {
        if (function.body != null and std.mem.eql(u8, graph.text(graph.declarationSourceName(function.declaration)), name))
            return @enumFromInt(i);
    }
    return error.MissingEffectFunction;
}

const Cell = struct {
    occupied: bool = true,
    writable: bool = true,
    current: bool = true,
    owner: ?u128 = null,
    retired: bool = false,

    fn initial(bits: usize, slot: usize, owner: bool) Cell {
        const occupied = bits & 1 != 0;
        return .{
            .occupied = occupied,
            .writable = bits & 2 != 0,
            .current = bits & 4 != 0,
            .owner = if (owner and occupied) slot + 1 else null,
        };
    }

    fn move(source: *Cell, dest: *Cell) bool {
        if (source == dest or !source.current or source.retired or !source.writable or !dest.writable or
            !source.occupied or dest.occupied) return false;
        dest.occupied = true;
        dest.owner = source.owner;
        source.occupied = false;
        source.owner = null;
        source.retired = true;
        return true;
    }
};

// Supply the actuals by formal ordinal. Only the publisher determines the
// order and number of graph ports, including the receiver of an erased call.
const Call = struct {
    flow: *const FunctionEffects,
    arguments: []const Graph.GlobalBindingId,
    mapping: []u32,
    entry: []Effect.Value,
    exit: []Effect.Value,

    fn init(a: std.mem.Allocator, publisher: *FunctionEffects.Publisher, name: []const u8) !Call {
        const graph = publisher.graph;
        const id = try find(graph, name);
        const flow = try publisher.inferFlow(id);
        try std.testing.expectEqual(flow, try publisher.inferFlow(id));
        try std.testing.expectEqual(0, flow.outputs.len);
        var live = try std.DynamicBitSetUnmanaged.initEmpty(a, flow.diagnostic_sites.len);
        defer live.deinit(a);
        for (flow.effects.effects.items) |effect| for (effect.checks.items) |obligation| {
            const origin = @intFromEnum(obligation.origin orelse continue);
            try std.testing.expect(origin < flow.diagnostic_sites.len);
            live.set(origin);
        };
        try std.testing.expectEqual(flow.diagnostic_sites.len, live.count());
        const range = graph.function(id).input_bindings;
        return .{
            .flow = flow,
            .arguments = graph.binding_refs.items[range.start..][0..range.len],
            .mapping = try a.alloc(u32, flow.inputs.len),
            .entry = try a.alloc(Effect.Value, flow.inputs.len),
            .exit = try a.alloc(Effect.Value, flow.inputs.len),
        };
    }

    fn run(self: Call, actuals: []const u32, cells: []const Cell) !Effect.Outcome {
        try std.testing.expectEqual(self.arguments.len, actuals.len);
        for (self.flow.inputs, self.mapping, self.entry) |port, *slot, *value| {
            const formal = std.mem.indexOfScalar(Graph.GlobalBindingId, self.arguments, port.binding) orelse return error.UnknownFormal;
            slot.* = actuals[formal];
            const cell = cells[slot.*];
            const kind = port.property.kind;
            value.* = switch (kind) {
                .occupancy => .{ .boolean = cell.occupied },
                .authority => .{ .boolean = cell.writable },
                .read_authority, .backing_valid, .control => .{ .boolean = true },
                .generation, .generation_snapshot => .{ .generation = .{
                    .invocation = 0,
                    .name = if (kind == .generation_snapshot and !cell.current) 100 + slot.* else slot.*,
                } },
                .custody => .{ .custody = cell.owner },
                else => return error.UnexpectedPort,
            };
        }
        var result: Effect.Outcome = .disabled;
        for (self.flow.effects.effects.items) |*effect| {
            const outcome = effect.execute(self.mapping, self.entry, self.exit, 1);
            if (outcome == .disabled) continue;
            try std.testing.expect(result == .disabled);
            result = outcome;
        }
        return result;
    }

    fn expectExit(self: Call, expected: []const Cell) !void {
        for (self.flow.inputs, self.mapping, self.entry, self.exit) |port, slot, before, after| {
            const cell = expected[slot];
            switch (port.property.kind) {
                .occupancy => try std.testing.expectEqual(cell.occupied, after.boolean),
                .custody => try std.testing.expectEqual(cell.owner, after.custody),
                .generation => try std.testing.expectEqual(cell.retired, !std.meta.eql(before, after)),
                .generation_snapshot => {},
                else => try std.testing.expectEqualDeep(before, after),
            }
        }
    }

    fn failure(self: Call, actuals: []const u32, cells: []const Cell) !FunctionEffects.DiagnosticSite {
        const outcome = try self.run(actuals, cells);
        try std.testing.expect(outcome == .failure);
        return self.flow.diagnostic_sites[@intFromEnum(outcome.failure)];
    }
};

fn transfers(graph: *const Graph.GlobalSemanticGraph) !void {
    var publisher = FunctionEffects.Publisher.init(allocator, graph);
    defer publisher.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const direct = try Call.init(a, &publisher, "_impl_transfer_Manager");
    const virtual = try Call.init(a, &publisher, "transfer_owned");
    const body = graph.function(try find(graph, "_impl_transfer_Manager")).body.?;
    const nodes = graph.blocks.items[@intFromEnum(body)].nodes;
    const call_site = for (graph.node_refs.items[nodes.start..][0..nodes.len]) |site| {
        if (graph.node(site).content == .function_call) break site;
    } else return error.MissingCallSite;
    const helper = try publisher.inferFlow(graph.node(call_site).content.function_call.callee);
    try std.testing.expect(helper.diagnostic_sites.len > 0);
    for (helper.diagnostic_sites) |site| {
        var projected = site;
        if (projected.call == null) projected.call = call_site;
        for (direct.flow.diagnostic_sites) |actual| {
            if (std.meta.eql(actual, projected)) break;
        } else return error.MissingProjectedDiagnostic;
    }

    for ([_]Call{ direct, virtual }) |call| {
        for (0..64) |bits| {
            const initial = [_]Cell{ Cell.initial(bits, 0, true), Cell.initial(bits >> 3, 1, true), .{} };
            for ([_]u32{ 0, 1 }) |destination| {
                var store = initial;
                const valid = store[0].move(&store[destination]);
                const outcome = try call.run(&.{ 2, 0, destination }, &initial);
                try std.testing.expect(if (valid) outcome == .normal else outcome == .failure);
                if (valid) try call.expectExit(&store);
            }
        }
    }
    const input = [_]Cell{ .{ .owner = 42 }, .{ .occupied = false }, .{} };
    const conflict = try virtual.failure(&.{ 2, 0, 0 }, &input);
    try std.testing.expectEqual(FunctionEffects.DiagnosticSite.separation_step, conflict.step);

    const pair = try Call.init(a, &publisher, "forward_pair");
    const maps = [_][5]u32{
        .{ 4, 0, 1, 2, 3 },
        .{ 4, 0, 1, 1, 2 },
        .{ 4, 0, 0, 1, 2 },
        .{ 4, 0, 1, 2, 2 },
    };
    for (maps, 0..) |map, index| {
        const count: usize = if (index == 0) 4 else 3;
        for (0..@as(usize, 1) << @intCast(3 * count)) |bits| {
            var initial = [_]Cell{.{}} ** 5;
            for (initial[0..count], 0..) |*cell, i| cell.* = Cell.initial(bits >> @intCast(3 * i), i, true);
            var store = initial;
            const valid = store[map[1]].move(&store[map[3]]) and store[map[2]].move(&store[map[4]]);
            const outcome = try pair.run(&map, &initial);
            try std.testing.expect(if (valid) outcome == .normal else outcome == .failure);
            if (valid) try pair.expectExit(&store);
        }
    }
    var cells = [_]Cell{ .{ .owner = 9 }, .{ .owner = 7 }, .{ .occupied = false }, .{ .occupied = false }, .{} };
    cells[0].writable = false;
    const first = try pair.failure(&maps[0], &cells);
    cells[0].writable = true;
    cells[1].writable = false;
    const second = try pair.failure(&maps[0], &cells);
    try std.testing.expectEqual(first.step, second.step);
    try std.testing.expect(first.operation != null and first.operation == second.operation);
    try std.testing.expect(first.call != null and second.call != null and first.call != second.call);
    cells[0].writable = false;
    try std.testing.expectEqualDeep(first, try pair.failure(&maps[0], &cells));
}

test "compositional publications agree with concrete resource transfers across aliases and erasure" {
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    var status: i128 = undefined;
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/173_virtual_relocates", null, .{ .limits = .{}, .result = &status }, transfers);
    try std.testing.expectEqual(@as(i128, 0), status);
}

fn invalidations(graph: *const Graph.GlobalSemanticGraph) !void {
    var publisher = FunctionEffects.Publisher.init(allocator, graph);
    defer publisher.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const edit = try Call.init(arena.allocator(), &publisher, "apply_edit");
    for (0..64) |bits| {
        const initial = [_]Cell{ Cell.initial(bits, 0, false), Cell.initial(bits >> 3, 1, false), .{} };
        for ([_]u32{ 0, 1 }) |other| {
            var store = initial;
            var valid = true;
            // Both arguments are checked before the contract expires them.
            for ([_]u32{ 0, other }) |i| {
                const cell = initial[i];
                valid = valid and cell.occupied and cell.writable and cell.current;
                store[i].retired = true;
            }
            const result = try edit.run(&.{ 2, 0, other }, &initial);
            try std.testing.expect(if (valid) result == .normal else result == .failure);
            if (valid) try edit.expectExit(&store);
        }
    }

    // Distinct storage gets distinct generations on every invocation.
    const cells = [_]Cell{.{}} ** 3;
    const generation = struct {
        fn get(call: Call, slot: u32) !Effect.Value {
            for (call.flow.inputs, call.mapping, call.exit) |port, region, value| {
                if (region == slot and port.property.kind == .generation) return value;
            }
            return error.MissingGeneration;
        }
    }.get;
    try std.testing.expect(try edit.run(&.{ 2, 0, 1 }, &cells) == .normal);
    const previous = [_]Effect.Value{ try generation(edit, 0), try generation(edit, 1) };
    try std.testing.expect(!std.meta.eql(previous[0], previous[1]));
    for (edit.flow.inputs, edit.entry, edit.mapping) |port, *value, slot| {
        if (slot < 2 and (port.property.kind == .generation or port.property.kind == .generation_snapshot))
            value.* = previous[slot];
    }
    try std.testing.expectEqual(1, edit.flow.effects.effects.items.len);
    const effect = &edit.flow.effects.effects.items[0];
    try std.testing.expect(try effect.executeChecked(allocator, edit.mapping, edit.entry, edit.exit, 2) == .normal);
    for (0..2) |i| {
        const current = try generation(edit, @intCast(i));
        try std.testing.expectEqual(2, current.generation.invocation);
    }
    try std.testing.expect(!std.meta.eql(try generation(edit, 0), try generation(edit, 1)));
}

test "compositional publications invalidate observed generations after checking erased arguments" {
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.inspectModule(allocator, "tests/feature_tests/polymorphism/82_virtual_safety_contract_invalidate_input", null, null, invalidations);
}

fn divergence(graph: *const Graph.GlobalSemanticGraph) !void {
    var publisher = FunctionEffects.Publisher.init(allocator, graph);
    defer publisher.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for ([_][]const u8{ "stop", "transfer_then_stop" }) |name| {
        const call = try Call.init(arena.allocator(), &publisher, name);
        for (call.flow.effects.effects.items) |effect| {
            try std.testing.expect(!effect.has_normal_exit);
            try std.testing.expectEqual(0, effect.outputs.items.len);
        }
        var cells = [_]Cell{ .{}, .{ .occupied = false }, .{} };
        const n = call.arguments.len;
        const actuals = [_]u32{ 0, 1, 2 };
        const aliased = [_]u32{ 0, 0, 2 };
        try std.testing.expect(try call.run(actuals[0..n], &cells) == .disabled);
        const conflict = try call.failure(aliased[0..n], &cells);
        try std.testing.expectEqual(FunctionEffects.DiagnosticSite.separation_step, conflict.step);
        cells[0].writable = false;
        _ = try call.failure(actuals[0..n], &cells);
    }
}

test "compositional publications retain obligations before a nonreturning call" {
    var environment = try Environment.init(allocator, std.testing.io);
    defer environment.deinit();
    _ = try environment.check(.{
        .name = "relocation_then_abort",
        .files = &.{.{ .path = "main.rg", .code =
        \\stop := (.occupied: $&Int32, .vacant: $&Int32, .flag: Bool) -> () {
        \\    while true {
        \\        relocate(occupied, vacant)
        \\        relocate(vacant, occupied)
        \\        continue
        \\    }
        \\}
        \\transfer_then_stop := (.source: $&Int32, .destination: $&Int32) -> () {
        \\    while true {
        \\        while true { break }
        \\        if false { continue }
        \\        relocate(source, destination)
        \\        break
        \\    }
        \\    stop(destination, source, true)
        \\    unsupported_local := 4
        \\}
        \\main := () -> () {
        \\    source :: Int32 = 1
        \\    destination :: Int32
        \\    transfer_then_stop($&source, $&destination)
        \\}
        }},

        .check_graph = divergence,
    });
}
