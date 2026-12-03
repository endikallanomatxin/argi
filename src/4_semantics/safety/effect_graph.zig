//! Boundary composition experiment for independently framed finite effects.
//! Region IDs here must denote certified disjoint storage partitions.
const std = @import("std");

pub const Region = enum(u32) { _ };
const relocation_semantics = @import("relocation_semantics.zig");
pub const State = relocation_semantics.State;
const Outcome = enum {
    vacant,
    occupied,
    abort,
    invalid_read,
    invalid_write,

    fn continues(self: Outcome) bool {
        return self == .vacant or self == .occupied;
    }
};

const Effect = struct {
    outcomes: [2]Outcome = .{ .vacant, .occupied },

    fn then(first: Effect, second: Effect) Effect {
        var result: Effect = undefined;
        for (first.outcomes, &result.outcomes) |middle, *output| {
            output.* = switch (middle) {
                .vacant => second.outcomes[@intFromEnum(State.vacant)],
                .occupied => second.outcomes[@intFromEnum(State.occupied)],
                .abort, .invalid_read, .invalid_write => middle,
            };
        }
        return result;
    }

    fn total(self: Effect) bool {
        return self.outcomes[0].continues() and self.outcomes[1].continues();
    }
};

const Boundary = struct {
    region: Region,
    effect: Effect,
};

const Builder = struct {
    boundaries: std.AutoArrayHashMapUnmanaged(Region, Effect) = .empty,

    // Total independent components cannot affect control reachability. This
    // restriction matters: two independent checks can still mask each other's
    // violations if either can stop execution. Leave those ordered.
    fn stitch(self: *Builder, allocator: std.mem.Allocator, incoming: []const Boundary) !usize {
        var seen: std.AutoHashMapUnmanaged(Region, void) = .empty;
        defer seen.deinit(allocator);
        for (incoming) |entry| {
            if (!entry.effect.total()) return error.NeedsControlDependency;
            if ((try seen.getOrPut(allocator, entry.region)).found_existing)
                return error.RequiresAliasSpecialization;
        }
        try self.boundaries.ensureUnusedCapacity(allocator, incoming.len);
        var revisited: usize = 0;
        for (incoming) |entry| {
            const seam = self.boundaries.getOrPutAssumeCapacity(entry.region);
            if (seam.found_existing) {
                seam.value_ptr.* = seam.value_ptr.then(entry.effect);
                revisited += 1;
            } else {
                seam.value_ptr.* = entry.effect;
            }
        }
        return revisited;
    }
};

const Step = struct {
    ordinal: u32,
    effect: Effect,
};

// Immutable per-port witnesses keep cross-port ordering available even when
// the common, separated case needs only the reduced effects.
const Port = struct {
    reduced: Effect,
    witness: []const Step,
};

const Specialization = struct {
    const Group = struct {
        reduced: Effect,
        first_port: usize,
        witness: std.ArrayList(Step) = .empty,
    };

    groups: std.AutoArrayHashMapUnmanaged(Region, Group) = .empty,
    replayed: usize = 0,

    fn deinit(self: *Specialization, allocator: std.mem.Allocator) void {
        for (self.groups.values()) |*group| group.witness.deinit(allocator);
        self.groups.deinit(allocator);
    }

    // The publication format must guarantee globally unique step ordinals
    // and total unary effects. Coordinates are exact storage partitions.
    fn init(allocator: std.mem.Allocator, ports: []const Port, mapping: []const Region) !Specialization {
        std.debug.assert(ports.len == mapping.len);
        var result: Specialization = .{};
        errdefer result.deinit(allocator);
        for (ports, mapping, 0..) |port, region, index| {
            const entry = try result.groups.getOrPut(allocator, region);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .reduced = port.reduced, .first_port = index };
                continue;
            }

            const group = entry.value_ptr;
            if (group.witness.items.len == 0) {
                try group.witness.appendSlice(allocator, ports[group.first_port].witness);
            }
            try group.witness.appendSlice(allocator, port.witness);
        }

        for (result.groups.values()) |*group| {
            if (group.witness.items.len == 0) continue;
            std.mem.sortUnstable(Step, group.witness.items, {}, byOrdinal);
            group.reduced = .{};
            for (group.witness.items) |step| group.reduced = group.reduced.then(step.effect);
            result.replayed += group.witness.items.len;
            group.witness.deinit(allocator);
            group.witness = .empty;
        }
        return result;
    }

    fn byOrdinal(_: void, left: Step, right: Step) bool {
        return left.ordinal < right.ordinal;
    }
};

test "safety effect graph composition agrees with a bounded sequential oracle" {
    const operations = [_]Effect{
        .{},
        .{ .outcomes = .{ .occupied, .occupied } },
        .{ .outcomes = .{ .vacant, .vacant } },
        .{ .outcomes = .{ .invalid_read, .occupied } },
        .{ .outcomes = .{ .vacant, .invalid_write } },
        .{ .outcomes = .{ .abort, .abort } },
    };
    for (operations) |a| for (operations) |b| for (operations) |c| {
        for (0..2) |entry| {
            var outcome: Outcome = if (entry == 0) .vacant else .occupied;
            for ([_]Effect{ a, b, c }) |operation| {
                if (!outcome.continues()) break;
                outcome = operation.outcomes[if (outcome == .vacant) 0 else 1];
            }
            try std.testing.expectEqual(outcome, a.then(b).then(c).outcomes[entry]);
            try std.testing.expectEqual(outcome, a.then(b.then(c)).outcomes[entry]);
        }
    };
}

test "safety effect graph touches one seam among thousands of independent regions" {
    const allocator = std.testing.allocator;
    var builder: Builder = .{};
    defer builder.boundaries.deinit(allocator);
    const incoming = try allocator.alloc(Boundary, 8192);
    defer allocator.free(incoming);
    const fill: Effect = .{ .outcomes = .{ .occupied, .occupied } };
    const clear: Effect = .{ .outcomes = .{ .vacant, .vacant } };
    for (incoming, 0..) |*entry, index| entry.* = .{ .region = @enumFromInt(index), .effect = fill };
    try std.testing.expectEqual(@as(usize, 0), try builder.stitch(allocator, incoming));
    const one: Boundary = .{ .region = @enumFromInt(4000), .effect = clear };
    try std.testing.expectEqual(@as(usize, 1), try builder.stitch(allocator, &.{one}));
    try std.testing.expectEqualDeep(clear, builder.boundaries.get(one.region).?);
    try std.testing.expectEqualDeep(fill, builder.boundaries.get(@enumFromInt(4001)).?);

    // One callee's two formerly independent ports now alias. A per-key
    // seam cannot recover the order erased by independent reduction.
    try std.testing.expectError(error.RequiresAliasSpecialization, builder.stitch(allocator, &.{ one, .{ .region = one.region, .effect = fill } }));
    try std.testing.expectEqualDeep(clear, builder.boundaries.get(one.region).?);
}

test "safety effect graph preserves control order across disjoint footprints" {
    const stop: Effect = .{ .outcomes = .{ .abort, .abort } };
    const read: Effect = .{ .outcomes = .{ .invalid_read, .invalid_read } };
    try std.testing.expectEqual(Outcome.abort, stop.then(read).outcomes[0]);
    try std.testing.expectEqual(Outcome.invalid_read, read.then(stop).outcomes[0]);

    var builder: Builder = .{};
    defer builder.boundaries.deinit(std.testing.allocator);
    try std.testing.expectError(error.NeedsControlDependency, builder.stitch(
        std.testing.allocator,
        &.{ .{ .region = @enumFromInt(0), .effect = stop }, .{ .region = @enumFromInt(1), .effect = read } },
    ));
    try std.testing.expectEqual(@as(usize, 0), builder.boundaries.count());
}

test "safety effect graph replays only the ports that become aliases" {
    const allocator = std.testing.allocator;
    const fill: Effect = .{ .outcomes = .{ .occupied, .occupied } };
    const clear: Effect = .{ .outcomes = .{ .vacant, .vacant } };
    // Two linearizations have identical independent reductions. Once a and
    // b alias, moving b's fill across a's clear changes the final value.
    for ([_]u32{ 1, 3 }) |fill_b| {
        const ports = [_]Port{
            .{ .reduced = clear, .witness = &.{ .{ .ordinal = 0, .effect = fill }, .{ .ordinal = 2, .effect = clear } } },
            .{ .reduced = fill, .witness = &.{.{ .ordinal = fill_b, .effect = fill }} },
            .{ .reduced = fill, .witness = &.{.{ .ordinal = 4, .effect = fill }} },
        };
        // Enumerate all mappings into two storage partitions and all
        // initial occupancy states. The oracle executes the original order.
        for (0..8) |mapping_bits| {
            var mapping: [3]Region = undefined;
            for (&mapping, 0..) |*region, index|
                region.* = @enumFromInt((mapping_bits >> @intCast(index)) & 1);
            var specialized = try Specialization.init(allocator, &ports, &mapping);
            defer specialized.deinit(allocator);
            var expected_replays: usize = 0;
            for (mapping, ports, 0..) |region, port, index| {
                for (mapping, 0..) |other, other_index| {
                    if (index != other_index and region == other) {
                        expected_replays += port.witness.len;
                        break;
                    }
                }
            }
            try std.testing.expectEqual(expected_replays, specialized.replayed);
            for (0..4) |entry| {
                var expected = [2]bool{ entry & 1 != 0, entry & 2 != 0 };
                expected[@intFromEnum(mapping[0])] = true;
                if (fill_b == 1) expected[@intFromEnum(mapping[1])] = true;
                expected[@intFromEnum(mapping[0])] = false;
                if (fill_b == 3) expected[@intFromEnum(mapping[1])] = true;
                expected[@intFromEnum(mapping[2])] = true;
                for (expected, 0..) |occupied, region| {
                    const initial = (entry >> @intCast(region)) & 1;
                    const group = specialized.groups.get(@enumFromInt(region));
                    const actual = if (group) |g| g.reduced.outcomes[initial] else (Effect{}).outcomes[initial];
                    try std.testing.expectEqual(if (occupied) Outcome.occupied else .vacant, actual);
                }
            }
        }
        var separated = try Specialization.init(allocator, &ports, &.{ @enumFromInt(0), @enumFromInt(1), @enumFromInt(2) });
        defer separated.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), separated.replayed);
    }
}

test "safety effect graph specializes compact overwrites without retaining writes" {
    const allocator = std.testing.allocator;
    // Enumerate six writes over three ports, with all possible values.
    for (0..46656) |encoded| {
        var rest = encoded;
        var fragment: OrderedWrites = .{};
        defer fragment.deinit(allocator);
        var writes: [6]struct { port: usize, value: State } = undefined;
        for (&writes) |*write| {
            const digit = rest % 6;
            rest /= 6;
            write.* = .{ .port = digit / 2, .value = @enumFromInt(digit % 2) };
            try fragment.write(allocator, @enumFromInt(write.port), write.value);
        }
        // Every partition of three ports, up to renaming.
        const a: Region = @enumFromInt(0);
        const b: Region = @enumFromInt(1);
        const c: Region = @enumFromInt(2);
        for ([_][3]Region{ .{ a, a, a }, .{ a, a, b }, .{ a, b, a }, .{ a, b, b }, .{ a, b, c } }) |mapping| {
            var specialized: OrderedWrites = .{};
            defer specialized.deinit(allocator);
            try specialized.stitch(allocator, &fragment, &mapping);
            for (0..8) |initial| {
                var expected: [3]State = undefined;
                for (&expected, 0..) |*state, region|
                    state.* = @enumFromInt((initial >> @intCast(region)) & 1);
                for (writes) |write| expected[@intFromEnum(mapping[write.port])] = write.value;
                for (expected, 0..) |state, region| {
                    const actual = if (specialized.index.get(@enumFromInt(region))) |id|
                        specialized.node(id).value
                    else
                        @as(State, @enumFromInt((initial >> @intCast(region)) & 1));
                    try std.testing.expectEqual(state, actual);
                }
            }
        }
    }
}

// Keep surviving writes in execution order. Rewriting an existing region
// moves its node to the tail, so node indices never encode time.
const OrderedWrites = struct {
    const NodeId = enum(u32) {
        none = std.math.maxInt(u32),
        _,
    };

    const Node = struct {
        region: Region,
        value: State,
        retires_entry: bool = false,
        previous: NodeId = .none,
        next: NodeId = .none,
    };

    nodes: std.ArrayList(Node) = .empty,
    index: std.AutoHashMapUnmanaged(Region, NodeId) = .empty,
    first: NodeId = .none,
    last: NodeId = .none,

    fn deinit(self: *OrderedWrites, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
        self.index.deinit(allocator);
    }

    fn node(self: *OrderedWrites, id: NodeId) *Node {
        return &self.nodes.items[@intFromEnum(id)];
    }

    fn write(self: *OrderedWrites, allocator: std.mem.Allocator, region: Region, value: State) !void {
        try self.update(allocator, region, value, false);
    }

    fn update(self: *OrderedWrites, allocator: std.mem.Allocator, region: Region, value: State, retires_entry: bool) !void {
        const id = self.index.get(region) orelse {
            if (self.nodes.items.len == @intFromEnum(NodeId.none)) return error.TooManyRegions;
            try self.nodes.ensureUnusedCapacity(allocator, 1);
            const id: NodeId = @enumFromInt(self.nodes.items.len);
            try self.index.put(allocator, region, id);
            self.nodes.appendAssumeCapacity(.{ .region = region, .value = value, .retires_entry = retires_entry });
            self.linkLast(id);
            return;
        };

        const updated = self.node(id);
        updated.value = value;
        updated.retires_entry = updated.retires_entry or retires_entry;
        if (id == self.last) return;
        if (updated.previous == .none) {
            self.first = updated.next;
        } else {
            self.node(updated.previous).next = updated.next;
        }
        self.node(updated.next).previous = updated.previous;
        self.linkLast(id);
    }

    fn linkLast(self: *OrderedWrites, id: NodeId) void {
        const updated = self.node(id);
        updated.previous = self.last;
        updated.next = .none;
        if (self.last == .none) {
            self.first = id;
        } else {
            self.node(self.last).next = id;
        }
        self.last = id;
    }

    // Incoming nodes may come from a published, immutable summary. Mapping
    // uses caller coordinates indexed by incoming region ID.
    fn stitch(
        self: *OrderedWrites,
        allocator: std.mem.Allocator,
        incoming: *const OrderedWrites,
        mapping: []const Region,
    ) !void {
        std.debug.assert(self != incoming);
        var next = incoming.first;
        while (next != .none) {
            const index = @intFromEnum(next);
            const entry = incoming.nodes.items[index];
            try self.update(allocator, mapping[@intFromEnum(entry.region)], entry.value, entry.retires_entry);
            next = entry.next;
        }
    }
};

test "safety effect graph repeated stitches retain only surviving writes" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    const c: Region = @enumFromInt(2);
    var fragment: OrderedWrites = .{};
    defer fragment.deinit(allocator);
    try fragment.write(allocator, a, .occupied);
    try fragment.write(allocator, b, .vacant);
    try fragment.write(allocator, c, .occupied);
    try fragment.write(allocator, a, .vacant);

    var composed: OrderedWrites = .{};
    defer composed.deinit(allocator);
    for (0..10000) |_| {
        try composed.stitch(allocator, &fragment, &.{ a, b, c });
    }
    try std.testing.expectEqual(@as(usize, 3), composed.nodes.items.len);

    var specialized: OrderedWrites = .{};
    defer specialized.deinit(allocator);
    // Merge c and a, whose writes disagree.
    try specialized.stitch(allocator, &composed, &.{ b, a, b });
    try std.testing.expectEqual(@as(usize, 2), specialized.nodes.items.len);
    try std.testing.expectEqual(State.vacant, specialized.node(specialized.index.get(a).?).value);
    try std.testing.expectEqual(State.vacant, specialized.node(specialized.index.get(b).?).value);
}

// A potentially failing check observes the preceding writes and controls
// reachability of the following writes. Keep it as an ordered boundary
// between independently reducible write sets.
const Graph = @import("../global/graph.zig");

pub const RelocationInstructions = relocation_semantics.Instructions;

pub fn relocationInstructions(operands: [2]Region) RelocationInstructions {
    return relocation_semantics.instructions(.{ @intFromEnum(operands[0]), @intFromEnum(operands[1]) });
}

pub const RelocationSummary = struct {
    const Operation = union(enum) {
        stop,
        move: struct { regions: [2]Region, site: ?Graph.GlobalNodeId = null },
        invalidate: struct { region: Region, site: Graph.GlobalNodeId },
        call: struct { summary: *const RelocationSummary, mapping: []const Region, site: ?Graph.GlobalNodeId = null },
    };

    function: ?Graph.GlobalFunctionId = null,
    formals: []const Graph.GlobalBindingId = &.{},
    can_memoize: bool = true,
    has_normal_exit: bool = true,
    operations: std.ArrayList(Operation) = .empty,

    pub fn stitch(
        self: *const RelocationSummary,
        allocator: std.mem.Allocator,
        target: *CheckedWrites,
        mapping: []const Region,
    ) (std.mem.Allocator.Error || error{ TooManyRegions, UnsupportedBody })!void {
        for (self.operations.items) |operation| switch (operation) {
            .stop => return error.UnsupportedBody,
            .move => |regions| try appendRelocation(
                allocator,
                target,
                mapping[@intFromEnum(regions.regions[0])],
                mapping[@intFromEnum(regions.regions[1])],
            ),
            .invalidate => |effect| {
                const region = mapping[@intFromEnum(effect.region)];
                try target.requireState(allocator, region, null);
                try target.requireState(allocator, region, .occupied);
                try target.tail.update(allocator, region, .occupied, true);
            },
            .call => |call| {
                var inline_mapping: [2]Region = undefined;
                const composed = if (call.mapping.len <= inline_mapping.len)
                    inline_mapping[0..call.mapping.len]
                else
                    try allocator.alloc(Region, call.mapping.len);
                defer if (call.mapping.len > inline_mapping.len) allocator.free(composed);
                for (composed, call.mapping) |*region, port| region.* = mapping[@intFromEnum(port)];
                try call.summary.stitch(allocator, target, composed);
            },
        };
    }

    fn releaseOperations(self: *RelocationSummary, allocator: std.mem.Allocator) void {
        for (self.operations.items) |operation| {
            if (operation == .call) allocator.free(operation.call.mapping);
        }
        self.operations.deinit(allocator);
        self.operations = .empty;
    }

    fn deinitOwned(self: *RelocationSummary, allocator: std.mem.Allocator) void {
        self.releaseOperations(allocator);
        allocator.free(self.formals);
    }
};

// Cache belongs to one immutable Semantic Graph. Each allocated summary
// keeps its address when the index grows during recursive inference.
pub const RelocationSummaries = struct {
    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    entries: std.AutoHashMapUnmanaged(Graph.GlobalFunctionId, ?*RelocationSummary) = .empty,

    pub fn deinit(self: *RelocationSummaries) void {
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| {
            const summary = entry.* orelse continue;
            summary.deinitOwned(self.allocator);
            self.allocator.destroy(summary);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn releaseBody(self: *RelocationSummaries, function: Graph.GlobalFunctionId) void {
        self.entries.get(function).?.?.releaseOperations(self.allocator);
    }

    pub fn infer(self: *RelocationSummaries, function: Graph.GlobalFunctionId) !*const RelocationSummary {
        if (self.entries.get(function)) |entry|
            return entry orelse error.RecursiveEffect;

        try self.entries.put(self.allocator, function, null);
        errdefer _ = self.entries.remove(function);
        const summary = try self.allocator.create(RelocationSummary);
        errdefer self.allocator.destroy(summary);
        summary.* = try inferRelocationBody(self, function);
        self.entries.getPtr(function).?.* = summary;
        return summary;
    }
};

// Relocation updates occupancy and retires snapshots of the source.
// Snapshots created inside the body are outside this model.
fn inferRelocationBody(
    summaries: *RelocationSummaries,
    function: Graph.GlobalFunctionId,
) !RelocationSummary {
    const allocator = summaries.allocator;
    const graph = summaries.graph;
    const signature = graph.function(function);
    const body = signature.body orelse return error.UnsupportedBody;
    if (signature.output.len != 0 or signature.input.len != signature.input_bindings.len)
        return error.UnsupportedBody;
    const inputs = graph.binding_refs.items[signature.input_bindings.start..][0..signature.input_bindings.len];
    var formals: std.ArrayList(Graph.GlobalBindingId) = .empty;
    defer formals.deinit(allocator);
    for (inputs) |binding| {
        const ty = graph.semanticType(graph.binding(binding).ty);
        if (ty == .pointer and ty.pointer.mutability == .read_write)
            try formals.append(allocator, binding);
    }
    var result: RelocationSummary = .{
        .function = function,
        .formals = try formals.toOwnedSlice(allocator),
    };
    errdefer result.deinitOwned(allocator);
    var aliases: InputAliases = .empty;
    defer aliases.deinit(allocator);
    if (try lowerRelocationBlock(summaries, &result, body, result.formals, &aliases) == .break_loop) return error.UnsupportedBody;
    try compactRelocationBoundary(allocator, &result);
    result.can_memoize = result.can_memoize and result.formals.len == 2;
    return result;
}

fn compactRelocationBoundary(allocator: std.mem.Allocator, summary: *RelocationSummary) !void {
    const remap = try allocator.alloc(?Region, summary.formals.len);
    defer allocator.free(remap);
    @memset(remap, null);
    const used: Region = @enumFromInt(0);
    for (summary.operations.items) |operation| {
        const ports = switch (operation) {
            .stop => &.{},
            .move => |*move| &move.regions,
            .invalidate => |*effect| (&effect.region)[0..1],
            .call => |call| call.mapping,
        };
        for (ports) |port| remap[@intFromEnum(port)] = used;
    }

    var count: usize = 0;
    for (remap) |*port| {
        if (port.* == null) continue;
        port.* = @enumFromInt(count);
        count += 1;
    }
    if (count == summary.formals.len) return;

    const formals = try allocator.alloc(Graph.GlobalBindingId, count);
    errdefer allocator.free(formals);
    for (summary.formals, remap) |binding, port| {
        if (port) |mapped| formals[@intFromEnum(mapped)] = binding;
    }
    for (summary.operations.items) |*operation| switch (operation.*) {
        .stop => {},
        .move => |*move| {
            for (&move.regions) |*port| port.* = remap[@intFromEnum(port.*)].?;
        },
        .invalidate => |*effect| effect.region = remap[@intFromEnum(effect.region)].?,
        .call => |*call| {
            const mapping = try allocator.alloc(Region, call.mapping.len);
            for (mapping, call.mapping) |*port, old| port.* = remap[@intFromEnum(old)].?;
            allocator.free(call.mapping);
            call.mapping = mapping;
        },
    };
    allocator.free(summary.formals);
    summary.formals = formals;
}

const InputAliases = std.AutoArrayHashMapUnmanaged(Graph.GlobalBindingId, Graph.GlobalBindingId);

const Flow = enum { next, leave_function, break_loop };

fn lowerRelocationBlock(
    summaries: *RelocationSummaries,
    effect: *RelocationSummary,
    block_id: Graph.GlobalBlockId,
    formals: []const Graph.GlobalBindingId,
    aliases: *InputAliases,
) anyerror!Flow {
    const incoming_aliases = aliases.count();
    defer aliases.shrinkRetainingCapacity(incoming_aliases);
    const graph = summaries.graph;
    const block = graph.blocks.items[@intFromEnum(block_id)];
    const statements = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
    for (statements) |statement| {
        const flow = try lowerRelocation(summaries, effect, statement, formals, aliases);
        if (flow != .next) return flow;
    }
    if (block.ret_val) |result_node| {
        if (statements.len == 0 or statements[statements.len - 1] != result_node)
            return lowerRelocation(summaries, effect, result_node, formals, aliases);
    }
    return .next;
}

fn lowerRelocation(
    summaries: *RelocationSummaries,
    effect: *RelocationSummary,
    statement: Graph.GlobalNodeId,
    formals: []const Graph.GlobalBindingId,
    aliases: *InputAliases,
) anyerror!Flow {
    const allocator = summaries.allocator;
    const graph = summaries.graph;
    const node = graph.node(statement).content;
    switch (node) {
        .code_block, .value_sequence => |block| return lowerRelocationBlock(summaries, effect, block, formals, aliases),
        .if_statement => |branch| {
            const take_then = @import("finite_dataflow.zig").constantCondition(graph, branch.condition) orelse return error.UnsupportedBody;
            const selected = (if (take_then) branch.then_block else branch.else_block) orelse return .next;
            return lowerRelocationBlock(summaries, effect, selected, formals, aliases);
        },
        .while_statement, .for_statement => {
            const loop = @import("finite_dataflow.zig").SemanticLoop.fromNode(graph.node(statement));
            const incoming_aliases = aliases.count();
            defer aliases.shrinkRetainingCapacity(incoming_aliases);
            if (loop.initializer) |initializer| {
                const flow = try lowerRelocation(summaries, effect, initializer, formals, aliases);
                if (flow != .next) return flow;
            }
            const enters = loop.literalCondition(graph) orelse return error.UnsupportedBody;
            if (!enters) return .next;
            return switch (try lowerRelocationBlock(summaries, effect, loop.body, formals, aliases)) {
                .break_loop => .next,
                .leave_function => .leave_function,
                .next => error.UnsupportedBody,
            };
        },
        .break_statement => return .break_loop,
        .abort_statement => {
            effect.has_normal_exit = false;
            effect.can_memoize = false;
            try effect.operations.append(allocator, .stop);
            return .leave_function;
        },
        .return_statement => |ret| {
            if (ret.expression != null) return error.UnsupportedBody;
            const cleanup = graph.node_refs.items[ret.cleanup.start..][0..ret.cleanup.len];
            for (cleanup) |node_id| {
                const flow = try lowerRelocation(summaries, effect, node_id, formals, aliases);
                if (flow != .next) return flow;
            }
            return .leave_function;
        },
        .binding_declaration => |binding| {
            const local = graph.binding(binding);
            if (local.mutability != .constant or local.deferred_initialization or graph.semanticType(local.ty) != .pointer)
                return error.UnsupportedBody;
            const initializer = graph.node(local.initialization orelse return error.UnsupportedBody).content;
            if (initializer != .binding_use) return error.UnsupportedBody;
            const input = aliases.get(initializer.binding_use) orelse initializer.binding_use;
            if (std.mem.indexOfScalar(Graph.GlobalBindingId, formals, input) == null) return error.UnsupportedBody;
            try aliases.putNoClobber(allocator, binding, input);
            return .next;
        },
        else => {},
    }
    if (node == .virtual_call) {
        const call = graph.virtual_calls.items[@intFromEnum(node.virtual_call)];
        const registry = graph.virtual_registries.items[@intFromEnum(call.safety_methods)];
        const contract = registry.safety_contract orelse return error.UnsupportedBody;
        if (contract.output_count != 0 or contract.outcomes.len != 0 or contract.general_conditions or
            contract.invalidated_domains.len != 0 or contract.consumed_inputs.len != 0 or
            contract.retained_inputs.len != 0 or contract.emptied_inputs.len != 0 or
            contract.completed_executions.len != 0) return error.UnsupportedBody;
        const invalidation = contract.invalidates.len != 0 and contract.relocations.len == 0;
        if (!invalidation and (contract.relocations.len != 1 or contract.invalidates.len != 0))
            return error.UnsupportedBody;
        // Only project the declared relocation. Receiver, access bounds
        // and any effects beyond this projection require separate proof.
        const values = try forwardedArguments(graph, call.input);
        if (invalidation) {
            for (contract.invalidates) |input| {
                if (input >= values.len or input == call.self_input_index) return error.UnsupportedBody;
                const target = graph.node(values[input].value).content.binding_use;
                const region = try resolveInputRegion(formals, aliases, target);
                try effect.operations.append(allocator, .{
                    .invalidate = .{ .region = region, .site = statement },
                });
            }
            effect.can_memoize = false;
            return .next;
        }
        const move = contract.relocations[0];
        if (move.source >= values.len or move.destination >= values.len or
            move.source == call.self_input_index or move.destination == call.self_input_index)
            return error.UnsupportedBody;
        const source = graph.node(values[move.source].value).content.binding_use;
        const target = graph.node(values[move.destination].value).content.binding_use;
        try recordRelocation(allocator, effect, formals, statement, .{ source, target }, aliases);
        return .next;
    }
    if (node != .function_call) return error.UnsupportedBody;
    const call = node.function_call;
    if (call.callee_value != null) return error.UnsupportedBody;
    switch (graph.function(call.callee).safety_primitive) {
        .relocate => {
            try recordRelocation(allocator, effect, formals, statement, try relocation_semantics.resolveOperands(graph, call), aliases);
            return .next;
        },
        .none => {
            const callee = try summaries.infer(call.callee);
            const mapping = try resolveCallRegions(allocator, graph, call.input, callee.formals, formals, aliases);
            errdefer allocator.free(mapping);
            effect.has_normal_exit = callee.has_normal_exit;
            effect.can_memoize = effect.can_memoize and callee.can_memoize;
            try effect.operations.append(allocator, .{ .call = .{ .summary = callee, .mapping = mapping, .site = statement } });
            return if (callee.has_normal_exit) .next else .leave_function;
        },
        else => return error.UnsupportedBody,
    }
}

fn recordRelocation(
    allocator: std.mem.Allocator,
    effect: *RelocationSummary,
    formals: []const Graph.GlobalBindingId,
    site: Graph.GlobalNodeId,
    operands: [2]Graph.GlobalBindingId,
    aliases: *const InputAliases,
) !void {
    const source = try resolveInputRegion(formals, aliases, operands[0]);
    const target = try resolveInputRegion(formals, aliases, operands[1]);
    try effect.operations.append(allocator, .{ .move = .{ .regions = .{ source, target }, .site = site } });
}

fn resolveInputRegion(formals: []const Graph.GlobalBindingId, aliases: *const InputAliases, binding: Graph.GlobalBindingId) !Region {
    const index = std.mem.indexOfScalar(Graph.GlobalBindingId, formals, aliases.get(binding) orelse binding) orelse return error.UnsupportedBody;
    return @enumFromInt(index);
}

fn appendRelocation(
    allocator: std.mem.Allocator,
    effect: *CheckedWrites,
    source: Region,
    target: Region,
) !void {
    const regions = [2]Region{ source, target };
    for (relocation_semantics.steps) |step| {
        const region = regions[step.port];
        switch (step.action) {
            .require_separation => {}, // The occupancy checks already rule out aliasing.
            .require_write => try effect.requireState(allocator, region, null),
            .require_occupancy => |expected| try effect.requireState(allocator, region, expected),
            .update => |update| try effect.tail.update(allocator, region, update.value, update.retires_entry),
        }
    }
}

fn forwardedArguments(graph: *const Graph.GlobalSemanticGraph, input: Graph.GlobalNodeId) ![]const Graph.ValueField {
    const node = graph.node(input).content;
    if (node != .struct_value_literal or node.struct_value_literal.assumed_fields.len != 0)
        return error.UnsupportedBody;
    const fields = node.struct_value_literal.fields;
    const arguments = graph.value_fields.items[fields.start..][0..fields.len];
    for (arguments) |argument| {
        if (graph.node(argument.value).content != .binding_use) return error.UnsupportedBody;
    }
    return arguments;
}

fn resolveCallRegions(
    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    input: Graph.GlobalNodeId,
    callee: []const Graph.GlobalBindingId,
    caller: []const Graph.GlobalBindingId,
    aliases: *const InputAliases,
) ![]const Region {
    const arguments = try forwardedArguments(graph, input);
    const mapping = try allocator.alloc(Region, callee.len);
    errdefer allocator.free(mapping);
    for (callee, mapping) |binding, *region| {
        const name = graph.text(graph.binding(binding).name);
        for (arguments) |argument| {
            if (!std.mem.eql(u8, name, graph.text(argument.name))) continue;
            const value = graph.node(argument.value).content.binding_use;
            region.* = try resolveInputRegion(caller, aliases, value);
            break;
        } else return error.UnsupportedBody;
    }
    return mapping;
}

pub const CheckedWrites = struct {
    const Segment = struct {
        writes: OrderedWrites,
        check: Region,
        // Null denotes a write-authority obligation.
        expected: ?State,
    };

    segments: std.ArrayList(Segment) = .empty,
    tail: OrderedWrites = .{},

    pub fn deinit(self: *CheckedWrites, allocator: std.mem.Allocator) void {
        for (self.segments.items) |*segment| segment.writes.deinit(allocator);
        self.segments.deinit(allocator);
        self.tail.deinit(allocator);
    }

    fn requireOccupied(self: *CheckedWrites, allocator: std.mem.Allocator, region: Region) !void {
        try self.requireState(allocator, region, .occupied);
    }

    fn requireState(self: *CheckedWrites, allocator: std.mem.Allocator, region: Region, expected: ?State) !void {
        if (self.tail.last != .none) {
            // The final write is also final after any identification of
            // symbolic regions. An earlier write to this region would not
            // suffice: an intervening write could acquire an alias later.
            const last = self.tail.node(self.tail.last);
            if (last.region == region and last.value == expected) return;
        } else if (self.segments.items.len != 0) {
            const previous = self.segments.items[self.segments.items.len - 1];
            if (previous.check == region and previous.expected == expected) return;
        }
        try self.segments.append(allocator, .{ .writes = self.tail, .check = region, .expected = expected });
        self.tail = .{};
    }

    // Incoming region IDs are local coordinates in the substitution.
    pub fn stitch(
        self: *CheckedWrites,
        allocator: std.mem.Allocator,
        incoming: *const CheckedWrites,
        substitution: []const Region,
    ) !void {
        std.debug.assert(self != incoming);
        for (incoming.segments.items) |segment| {
            try self.tail.stitch(allocator, &segment.writes, substitution);
            try self.requireState(allocator, substitution[@intFromEnum(segment.check)], segment.expected);
        }
        try self.tail.stitch(allocator, &incoming.tail, substitution);
    }

    pub fn apply(self: *const CheckedWrites, storage: []State) ?Region {
        return self.interpret(DenseStorage{ .values = storage }) catch unreachable;
    }

    pub fn applyWithAccess(self: *const CheckedWrites, storage: []State, retired: []bool, writable: []const bool) ?Region {
        std.debug.assert(storage.len == retired.len and storage.len == writable.len);
        return self.interpret(DenseStorage{ .values = storage, .retired = retired, .writable = writable }) catch unreachable;
    }

    fn interpret(self: *const CheckedWrites, storage: anytype) !?Region {
        for (self.segments.items) |segment| {
            try applyWrites(&segment.writes, storage);
            if (segment.expected) |expected| {
                if (storage.read(segment.check) != expected) return segment.check;
            } else if (!mayWrite(storage.writable, segment.check)) return segment.check;
        }
        try applyWrites(&self.tail, storage);
        return null;
    }

    fn mayWrite(writable: []const bool, region: Region) bool {
        const index = @intFromEnum(region);
        return index < writable.len and writable[index];
    }

    const DenseStorage = struct {
        values: []State,
        retired: ?[]bool = null,
        writable: []const bool = &.{},

        fn read(self: DenseStorage, region: Region) State {
            return self.values[@intFromEnum(region)];
        }

        fn retire(self: DenseStorage, region: Region) error{}!void {
            if (self.retired) |retired| retired[@intFromEnum(region)] = true;
        }

        fn write(self: DenseStorage, region: Region, value: State) error{}!void {
            self.values[@intFromEnum(region)] = value;
        }
    };

    const ClosureResult = struct {
        positive_exit: bool,
        violation: ?Region,
    };

    // The zero-iteration exit is always the input. On a positive exit,
    // storage contains the only additional normal exit. After failure in
    // the first iteration, storage has no positive-exit meaning.
    const Closure = struct {
        body: *const CheckedWrites,
        repeated_violation: ?Region,

        fn apply(self: Closure, storage: []State) ClosureResult {
            if (self.body.apply(storage)) |region|
                return .{ .positive_exit = false, .violation = region };
            return .{ .positive_exit = true, .violation = self.repeated_violation };
        }
    };

    const Property = enum { occupancy, writable };
    const FactKey = struct {
        region: Region,
        property: Property = .occupancy,
    };

    const Overlay = struct {
        allocator: std.mem.Allocator,
        input: []const State,
        parent: ?*const Overlay = null,
        writable: []const bool = &.{},
        writes: std.AutoHashMapUnmanaged(Region, State) = .empty,

        facts: std.AutoHashMapUnmanaged(FactKey, State) = .empty,
        retirements: std.AutoHashMapUnmanaged(Region, void) = .empty,

        fn deinit(self: *Overlay) void {
            self.writes.deinit(self.allocator);
            self.facts.deinit(self.allocator);
            self.retirements.deinit(self.allocator);
        }

        fn read(self: *const Overlay, region: Region) ?State {
            var layer: ?*const Overlay = self;
            while (layer) |current| : (layer = current.parent) {
                if (current.writes.get(region) orelse current.facts.get(.{ .region = region })) |value| return value;
            }
            const index = @intFromEnum(region);
            return if (index < self.input.len) self.input[index] else null;
        }

        fn entryFact(self: *const Overlay, region: Region) ?State {
            return self.entryProperty(.{ .region = region });
        }

        // A writable property uses occupied for granted and vacant for denied.
        fn entryProperty(self: *const Overlay, key: FactKey) ?State {
            var layer: ?*const Overlay = self;
            while (layer) |current| : (layer = current.parent) {
                if (current.facts.get(key)) |value| return value;
            }
            const index = @intFromEnum(key.region);
            return switch (key.property) {
                .occupancy => if (index < self.input.len) self.input[index] else null,
                .writable => if (index < self.writable.len)
                    (if (self.writable[index]) .occupied else .vacant)
                else
                    null,
            };
        }

        fn retire(self: *Overlay, region: Region) !void {
            try self.retirements.put(self.allocator, region, {});
        }

        fn isRetired(self: *const Overlay, region: Region) bool {
            var layer: ?*const Overlay = self;
            while (layer) |current| : (layer = current.parent) {
                if (current.retirements.contains(region)) return true;
            }
            return false;
        }

        fn write(self: *Overlay, region: Region, value: State) !void {
            try self.writes.put(self.allocator, region, value);
        }
    };

    // Compile after exact alias substitution. A check before its region's
    // first write is the only kind whose result can change after success.
    fn closure(self: *const CheckedWrites, allocator: std.mem.Allocator) !Closure {
        var final: std.AutoHashMapUnmanaged(Region, State) = .empty;
        defer final.deinit(allocator);
        var entry_checks: std.ArrayList(struct { region: Region, expected: State }) = .empty;
        defer entry_checks.deinit(allocator);
        for (self.segments.items) |segment| {
            for (segment.writes.nodes.items) |entry|
                try final.put(allocator, entry.region, entry.value);
            if (segment.expected) |expected| {
                if (!final.contains(segment.check))
                    try entry_checks.append(allocator, .{ .region = segment.check, .expected = expected });
            }
        }
        for (self.tail.nodes.items) |entry|
            try final.put(allocator, entry.region, entry.value);
        for (entry_checks.items) |check| {
            if (final.get(check.region)) |value| {
                if (value != check.expected) return .{ .body = self, .repeated_violation = check.region };
            }
        }
        return .{ .body = self, .repeated_violation = null };
    }

    fn applyWrites(writes: *const OrderedWrites, storage: anytype) !void {
        // Within an instantiated segment each exact region has one write.
        for (writes.nodes.items) |entry| {
            try storage.write(entry.region, entry.value);
            if (entry.retires_entry) try storage.retire(entry.region);
        }
    }
};

test "safety effect graph stitches writes across calls without moving them across checks" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var prefix: CheckedWrites = .{};
    defer prefix.deinit(allocator);
    try prefix.tail.write(allocator, a, .occupied);
    var callee: CheckedWrites = .{};
    defer callee.deinit(allocator);
    try callee.tail.write(allocator, b, .vacant);
    try callee.requireOccupied(allocator, a);
    try callee.tail.write(allocator, b, .occupied);

    for ([_][2]Region{ .{ a, b }, .{ a, a }, .{ b, a }, .{ b, b } }) |mapping| {
        var composed: CheckedWrites = .{};
        defer composed.deinit(allocator);
        try composed.stitch(allocator, &prefix, &.{ a, b });
        try composed.stitch(allocator, &callee, &mapping);

        for (0..4) |entry| {
            var storage = [2]State{ @enumFromInt(entry & 1), @enumFromInt(entry >> 1) };
            var expected = storage;
            expected[0] = .occupied;
            expected[@intFromEnum(mapping[1])] = .vacant;
            const failure: ?Region = if (expected[@intFromEnum(mapping[0])] == .vacant) mapping[0] else null;
            if (failure == null) expected[@intFromEnum(mapping[1])] = .occupied;
            try std.testing.expectEqual(failure, composed.apply(&storage));
            try std.testing.expectEqualSlices(State, &expected, &storage);
        }
    }
}

test "safety effect graph reduces checks under further alias substitution" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var writer: CheckedWrites = .{};
    defer writer.deinit(allocator);
    try writer.tail.write(allocator, a, .occupied);
    var reader: CheckedWrites = .{};
    defer reader.deinit(allocator);
    try reader.requireOccupied(allocator, a);

    var composed: CheckedWrites = .{};
    defer composed.deinit(allocator);
    for (0..10000) |_| {
        try composed.stitch(allocator, &writer, &.{a});
        try composed.stitch(allocator, &reader, &.{a});
    }
    try std.testing.expectEqual(@as(usize, 0), composed.segments.items.len);
    try std.testing.expectEqual(@as(usize, 1), composed.tail.nodes.items.len);

    try composed.tail.write(allocator, b, .vacant);
    try composed.requireOccupied(allocator, a);
    try composed.requireOccupied(allocator, a);
    try std.testing.expectEqual(@as(usize, 1), composed.segments.items.len);

    for ([_][2]Region{ .{ a, b }, .{ b, a }, .{ a, a }, .{ b, b } }) |mapping| {
        var specialized: CheckedWrites = .{};
        defer specialized.deinit(allocator);
        try specialized.stitch(allocator, &composed, &mapping);
        var storage = [2]State{ .vacant, .vacant };
        const expected_failure: ?Region = if (mapping[0] == mapping[1]) mapping[0] else null;
        try std.testing.expectEqual(expected_failure, specialized.apply(&storage));
    }
}

// Finite reference semantics for one connected component. Each row relates
// an entry to both normal states and terminal events.
const Relation = struct {
    const Set = std.EnumSet(Outcome);
    const identity: Relation = .{ .rows = .{ Set.initOne(.vacant), Set.initOne(.occupied) } };
    rows: [2]Set,

    fn then(first: Relation, second: Relation) Relation {
        var result = first;
        for (&result.rows) |*output| {
            const middle = output.*;
            output.remove(.vacant);
            output.remove(.occupied);
            if (middle.contains(.vacant)) output.setUnion(second.rows[0]);
            if (middle.contains(.occupied)) output.setUnion(second.rows[1]);
        }
        return result;
    }

    fn join(first: Relation, second: Relation) Relation {
        return .{ .rows = .{
            first.rows[0].unionWith(second.rows[0]),
            first.rows[1].unionWith(second.rows[1]),
        } };
    }

    fn covers(self: Relation, other: Relation) bool {
        return other.rows[0].subsetOf(self.rows[0]) and other.rows[1].subsetOf(self.rows[1]);
    }

    fn repeat(body: Relation) Relation {
        var current = identity;
        while (true) {
            const extended = current.then(body);
            if (current.covers(extended)) return current;
            current = current.join(extended);
        }
    }
};

test "safety effect graph loop transformer covers all later iterations and terminal events" {
    const Set = Relation.Set;
    const outcomes = std.enums.values(Outcome);
    const count = 1 << outcomes.len;
    for (0..count) |left| for (0..count) |right| {
        var body: Relation = .{ .rows = .{ Set.initEmpty(), Set.initEmpty() } };
        for ([_]usize{ left, right }, &body.rows) |bits, *row| {
            for (outcomes, 0..) |outcome, index| {
                if (bits & (@as(usize, 1) << @intCast(index)) != 0) row.insert(outcome);
            }
        }

        const closure = body.repeat();
        try std.testing.expect(closure.covers(closure.then(body)));
        // Independent reachability oracle. Every reachable event has a
        // simple path with at most two edges, since only two vertices have
        // successors. Cycles cannot add events beyond those paths.
        for (0..2) |entry| {
            const start = if (entry == 0) left else right;
            const expected = (@as(usize, 1) << @intCast(entry)) | start |
                (if (start & 1 != 0) left else 0) |
                (if (start & 2 != 0) right else 0);
            for (outcomes, 0..) |outcome, index| {
                try std.testing.expectEqual(
                    expected & (@as(usize, 1) << @intCast(index)) != 0,
                    closure.rows[entry].contains(outcome),
                );
            }
        }
    };

    const delayed: Relation = .{ .rows = .{ Set.initOne(.occupied), Set.initOne(.invalid_read) } };
    try std.testing.expect(!delayed.rows[0].contains(.invalid_read));
    try std.testing.expect(delayed.repeat().rows[0].contains(.invalid_read));
    const no_return: Relation = .{ .rows = .{ Set.initEmpty(), Set.initEmpty() } };
    try std.testing.expectEqual(Set.initOne(.invalid_read), delayed.repeat().then(no_return).rows[0]);
}

test "safety effect graph checked overwrite loops stabilize without a state product" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    // Four actions over two ports: occupy, vacate, read and identity.
    for (0..4096) |encoded| {
        var body: CheckedWrites = .{};
        defer body.deinit(allocator);
        var actions: [4]usize = undefined;
        var rest = encoded;
        for (&actions) |*action| {
            action.* = rest % 8;
            rest /= 8;
            const region: Region = @enumFromInt(action.* / 4);
            switch (action.* % 4) {
                0 => try body.tail.write(allocator, region, .occupied),
                1 => try body.tail.write(allocator, region, .vacant),
                2 => try body.requireOccupied(allocator, region),
                3 => {},
                else => unreachable,
            }
        }
        for ([_][2]Region{ .{ a, b }, .{ a, a } }) |mapping| {
            var specialized: CheckedWrites = .{};
            defer specialized.deinit(allocator);
            try specialized.stitch(allocator, &body, &mapping);
            const closure = try specialized.closure(allocator);
            for (0..4) |entry| {
                var storage = [2]State{ @enumFromInt(entry & 1), @enumFromInt(entry >> 1) };
                var concrete = storage;
                const actual = closure.apply(&storage);
                var expected_exit: ?[2]State = null;
                var expected_failure: ?Region = null;
                for (0..5) |_| {
                    for (actions) |action| {
                        const region = mapping[action / 4];
                        const slot = &concrete[@intFromEnum(region)];
                        switch (action % 4) {
                            0 => slot.* = .occupied,
                            1 => slot.* = .vacant,
                            2 => if (slot.* == .vacant) {
                                expected_failure = region;
                                break;
                            },
                            3 => {},
                            else => unreachable,
                        }
                    }
                    if (expected_failure != null) break;
                    if (expected_exit) |previous| try std.testing.expectEqual(previous, concrete);
                    expected_exit = concrete;
                }
                try std.testing.expectEqual(expected_failure, actual.violation);
                try std.testing.expectEqual(expected_exit != null, actual.positive_exit);
                if (expected_exit) |expected| try std.testing.expectEqual(expected, storage);
            }
        }
    }
}

const ControlGraph = struct {
    const Id = enum(u32) { _ };
    const Node = union(enum) {
        exit,
        linear: struct { body: *const CheckedWrites, next: Id },
        choice: struct { left: Id, right: Id },
        guard: struct { region: Region, vacant: Id, occupied: Id },
        repeat: struct { loop: CheckedWrites.Closure, next: Id },
    };

    const Builder = struct {
        const ChoiceKey = struct { left: Id, right: Id };

        nodes: std.ArrayList(Node) = .empty,
        choices: std.AutoHashMapUnmanaged(ChoiceKey, Id) = .empty,

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.nodes.deinit(allocator);
            self.choices.deinit(allocator);
        }

        fn append(self: *@This(), allocator: std.mem.Allocator, node: Node) !Id {
            const id = std.math.cast(u32, self.nodes.items.len) orelse return error.TooManyControlNodes;
            try self.nodes.append(allocator, node);
            return @enumFromInt(id);
        }

        fn choose(self: *@This(), allocator: std.mem.Allocator, a: Id, b: Id) !Id {
            std.debug.assert(@intFromEnum(a) < self.nodes.items.len);
            std.debug.assert(@intFromEnum(b) < self.nodes.items.len);
            if (a == b) return a;

            const low: Id = @enumFromInt(@min(@intFromEnum(a), @intFromEnum(b)));
            const high: Id = @enumFromInt(@max(@intFromEnum(a), @intFromEnum(b)));
            const key: ChoiceKey = .{ .left = low, .right = high };
            if (self.choices.get(key)) |existing| return existing;

            try self.choices.ensureUnusedCapacity(allocator, 1);
            const id = try self.append(allocator, .{ .choice = .{ .left = low, .right = high } });
            self.choices.putAssumeCapacityNoClobber(key, id);
            return id;
        }
    };

    // Each successor is an earlier node, allowing immutable shared tails.
    nodes: []const Node,

    fn run(self: ControlGraph, root: Id, storage: *CheckedWrites.Overlay, visitor: anytype) !void {
        var current = root;
        while (true) {
            switch (self.nodes[@intFromEnum(current)]) {
                .exit => return visitor.normal(storage),
                .linear => |linear| {
                    if (!try interpret(linear.body, storage, visitor)) return;
                    current = successor(current, linear.next);
                },
                .choice => |choice| {
                    try self.fork(successor(current, choice.left), storage, null, visitor);
                    current = successor(current, choice.right);
                },
                .guard => |guard| {
                    const state = storage.read(guard.region) orelse blk: {
                        try self.fork(successor(current, guard.vacant), storage, .{ .region = guard.region, .value = .vacant }, visitor);
                        try storage.facts.put(storage.allocator, .{ .region = guard.region }, .occupied);
                        break :blk .occupied;
                    };
                    const next = if (state == .vacant) guard.vacant else guard.occupied;
                    current = successor(current, next);
                },
                .repeat => |repeat| {
                    const next = successor(current, repeat.next);
                    try self.fork(next, storage, null, visitor);
                    if (!try interpret(repeat.loop.body, storage, visitor)) return;
                    if (repeat.loop.repeated_violation) |region| try visitor.violation(region, storage);
                    current = next;
                },
            }
        }
    }

    fn interpret(body: *const CheckedWrites, storage: *CheckedWrites.Overlay, visitor: anytype) !bool {
        for (body.segments.items) |segment| {
            try CheckedWrites.applyWrites(&segment.writes, storage);
            const key: CheckedWrites.FactKey = .{
                .region = segment.check,
                .property = if (segment.expected == null) .writable else .occupancy,
            };
            const expected = segment.expected orelse .occupied;
            const state = switch (key.property) {
                .occupancy => storage.read(key.region),
                .writable => storage.entryProperty(key),
            };
            if (state == expected) continue;
            if (state != null) {
                try visitor.violation(segment.check, storage);
                return false;
            }
            // Report the opposite refinement, then continue on success.
            const fact = try storage.facts.getOrPut(storage.allocator, key);
            std.debug.assert(!fact.found_existing);
            fact.value_ptr.* = if (expected == .occupied) .vacant else .occupied;
            try visitor.violation(segment.check, storage);
            fact.value_ptr.* = expected;
        }
        try CheckedWrites.applyWrites(&body.tail, storage);
        return true;
    }

    const Assumption = struct { region: Region, value: State };

    fn fork(
        self: ControlGraph,
        root: Id,
        parent: *const CheckedWrites.Overlay,
        assumption: ?Assumption,
        visitor: anytype,
    ) anyerror!void {
        var storage: CheckedWrites.Overlay = .{
            .allocator = parent.allocator,
            .input = parent.input,
            .parent = parent,
            .writable = parent.writable,
        };
        defer storage.deinit();
        if (assumption) |fact| try storage.facts.put(storage.allocator, .{ .region = fact.region }, fact.value);
        return self.run(root, &storage, visitor);
    }

    fn successor(current: Id, next: Id) Id {
        std.debug.assert(@intFromEnum(next) < @intFromEnum(current));
        return next;
    }
};

test "safety effect graph loop composition preserves normal exits and both sources of violations" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var body: CheckedWrites = .{};
    defer body.deinit(allocator);
    try body.requireOccupied(allocator, a);
    try body.tail.write(allocator, a, .vacant);
    try body.tail.write(allocator, b, .occupied);
    var continuation: CheckedWrites = .{};
    defer continuation.deinit(allocator);
    try continuation.requireOccupied(allocator, b);

    const Events = struct {
        failures: u8 = 0,
        exits: usize = 0,

        fn violation(self: *@This(), region: Region, _: *const CheckedWrites.Overlay) !void {
            self.failures |= @as(u8, 1) << @intCast(@intFromEnum(region));
        }

        fn normal(self: *@This(), storage: *const CheckedWrites.Overlay) !void {
            self.exits += 1;
            try std.testing.expectEqual(State.vacant, storage.read(a));
            try std.testing.expectEqual(State.occupied, storage.read(b));
            try std.testing.expectEqual(@as(usize, 2), storage.writes.count());
        }
    };
    const input = try allocator.alloc(State, 8192);
    defer allocator.free(input);
    @memset(input, .vacant);
    input[0] = .occupied;

    const loop = try body.closure(allocator);
    var events: Events = .{};
    const graph: ControlGraph = .{ .nodes = &.{
        .exit,
        .{ .linear = .{ .body = &continuation, .next = @enumFromInt(0) } },
        .{ .repeat = .{ .loop = loop, .next = @enumFromInt(1) } },
    } };
    var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = input };
    defer storage.deinit();
    try graph.run(@enumFromInt(2), &storage, &events);
    try std.testing.expectEqual(@as(u8, 3), events.failures);
    try std.testing.expectEqual(@as(usize, 1), events.exits);
    try std.testing.expectEqual(State.occupied, input[0]);
    try std.testing.expectEqual(State.vacant, input[1]);
}

test "safety effect graph shares nested choice tails without mixing branch writes" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var writer: CheckedWrites = .{};
    defer writer.deinit(allocator);
    try writer.tail.write(allocator, a, .occupied);
    try writer.tail.write(allocator, b, .occupied);

    const graph: ControlGraph = .{ .nodes = &.{
        .exit,
        .{ .linear = .{ .body = &writer, .next = @enumFromInt(0) } },
        .{ .choice = .{ .left = @enumFromInt(1), .right = @enumFromInt(0) } },
        .{ .choice = .{ .left = @enumFromInt(2), .right = @enumFromInt(0) } },
    } };
    const Events = struct {
        vacant: usize = 0,
        occupied: usize = 0,

        fn violation(_: *@This(), _: Region, _: *const CheckedWrites.Overlay) !void {
            return error.UnexpectedViolation;
        }

        fn normal(self: *@This(), storage: *const CheckedWrites.Overlay) !void {
            try std.testing.expectEqual(storage.read(a), storage.read(b));
            switch (storage.read(a).?) {
                .vacant => self.vacant += 1,
                .occupied => self.occupied += 1,
            }
        }
    };
    var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &.{ .vacant, .vacant } };
    defer storage.deinit();
    var events: Events = .{};
    try graph.run(@enumFromInt(3), &storage, &events);
    try std.testing.expectEqual(Events{ .vacant = 2, .occupied = 1 }, events);
}

test "safety effect graph interns identical alternatives without expanding repeated choices" {
    const allocator = std.testing.allocator;
    var builder: ControlGraph.Builder = .{};
    defer builder.deinit(allocator);
    const exit = try builder.append(allocator, .exit);
    var writer: CheckedWrites = .{};
    defer writer.deinit(allocator);
    try writer.tail.write(allocator, @enumFromInt(0), .occupied);
    const write = try builder.append(allocator, .{ .linear = .{ .body = &writer, .next = exit } });

    const union_node = try builder.choose(allocator, exit, write);
    var root = union_node;
    for (0..10000) |_| {
        const swapped = try builder.choose(allocator, write, exit);
        root = try builder.choose(allocator, root, swapped);
    }
    try std.testing.expectEqual(union_node, root);
    try std.testing.expectEqual(@as(usize, 3), builder.nodes.items.len);

    const Events = struct {
        states: std.EnumSet(State) = .{},
        visits: usize = 0,

        fn violation(_: *@This(), _: Region, _: *const CheckedWrites.Overlay) !void {
            return error.UnexpectedViolation;
        }

        fn normal(self: *@This(), storage: *const CheckedWrites.Overlay) !void {
            self.states.insert(storage.read(@enumFromInt(0)).?);
            self.visits += 1;
        }
    };
    var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &.{.vacant} };
    defer storage.deinit();
    var events: Events = .{};
    const graph: ControlGraph = .{ .nodes = builder.nodes.items };
    try graph.run(root, &storage, &events);
    try std.testing.expectEqual(std.EnumSet(State).initFull(), events.states);
    try std.testing.expectEqual(@as(usize, 2), events.visits);
}

test "safety effect graph guards share observed state across nested branches" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var writer: CheckedWrites = .{};
    defer writer.deinit(allocator);
    try writer.tail.write(allocator, a, .occupied);
    var failure: CheckedWrites = .{};
    defer failure.deinit(allocator);
    try failure.tail.write(allocator, a, .vacant);
    try failure.requireOccupied(allocator, a);

    const Events = struct {
        exits: usize = 0,
        failures: usize = 0,

        fn violation(self: *@This(), region: Region, _: *const CheckedWrites.Overlay) !void {
            try std.testing.expectEqual(a, region);
            self.failures += 1;
        }

        fn normal(self: *@This(), storage: *const CheckedWrites.Overlay) !void {
            try std.testing.expectEqual(State.occupied, storage.read(a));
            self.exits += 1;
        }
    };
    for ([_]Region{ a, b }) |observed| {
        // After the first guard sees a vacant, checking the same region
        // again must take its vacant edge. A distinct region can disagree.
        const graph: ControlGraph = .{ .nodes = &.{
            .exit,
            .{ .linear = .{ .body = &writer, .next = @enumFromInt(0) } },
            .{ .linear = .{ .body = &failure, .next = @enumFromInt(0) } },
            .{ .guard = .{ .region = observed, .vacant = @enumFromInt(1), .occupied = @enumFromInt(2) } },
            .{ .guard = .{ .region = a, .vacant = @enumFromInt(3), .occupied = @enumFromInt(0) } },
        } };
        for (0..4) |entry| {
            const input = [2]State{ @enumFromInt(entry & 1), @enumFromInt(entry >> 1) };
            var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &input };
            defer storage.deinit();
            var events: Events = .{};
            try graph.run(@enumFromInt(4), &storage, &events);
            const unsafe = input[0] == .vacant and input[@intFromEnum(observed)] == .occupied;
            try std.testing.expectEqual(
                if (unsafe) Events{ .failures = 1 } else Events{ .exits = 1 },
                events,
            );
        }
    }
}

test "safety effect graph refines symbolic entry regions only when observed" {
    const allocator = std.testing.allocator;
    const region: Region = @enumFromInt(8000);
    var check: CheckedWrites = .{};
    defer check.deinit(allocator);
    try check.requireOccupied(allocator, region);
    const graph: ControlGraph = .{ .nodes = &.{
        .exit,
        .{ .linear = .{ .body = &check, .next = @enumFromInt(0) } },
        .{ .guard = .{ .region = region, .vacant = @enumFromInt(1), .occupied = @enumFromInt(0) } },
        .{ .guard = .{ .region = region, .vacant = @enumFromInt(0), .occupied = @enumFromInt(2) } },
    } };
    const Events = struct {
        exits: usize = 0,
        failures: usize = 0,

        fn violation(self: *@This(), _: Region, storage: *const CheckedWrites.Overlay) !void {
            try std.testing.expectEqual(State.vacant, storage.entryFact(region));
            self.failures += 1;
        }

        fn normal(self: *@This(), storage: *const CheckedWrites.Overlay) !void {
            self.exits += 1;
            try std.testing.expect(storage.read(region) != null);
            try std.testing.expect(storage.read(@enumFromInt(7999)) == null);
        }
    };
    var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &.{} };
    defer storage.deinit();
    var events: Events = .{};
    try graph.run(@enumFromInt(3), &storage, &events);
    try std.testing.expectEqual(Events{ .exits = 2 }, events);

    // An unresolved check has a failing outcome and a refined normal one.
    storage.facts.clearRetainingCapacity();
    events = .{};
    try graph.run(@enumFromInt(1), &storage, &events);
    try std.testing.expectEqual(Events{ .exits = 1, .failures = 1 }, events);
}

test "safety effect graph reports failure entry conditions across intervening writes" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var body: CheckedWrites = .{};
    defer body.deinit(allocator);
    try body.tail.write(allocator, a, .occupied);
    try body.requireOccupied(allocator, b);
    const graph: ControlGraph = .{ .nodes = &.{
        .exit,
        .{ .linear = .{ .body = &body, .next = @enumFromInt(0) } },
        .{ .guard = .{ .region = a, .vacant = @enumFromInt(1), .occupied = @enumFromInt(0) } },
    } };
    const Events = struct {
        exits: usize = 0,
        failures: usize = 0,

        fn violation(self: *@This(), region: Region, path: *const CheckedWrites.Overlay) !void {
            try std.testing.expectEqual(b, region);
            try std.testing.expectEqual(State.vacant, path.entryFact(a));
            try std.testing.expectEqual(State.vacant, path.entryFact(b));
            try std.testing.expectEqual(State.occupied, path.read(a));
            self.failures += 1;
        }

        fn normal(self: *@This(), path: *const CheckedWrites.Overlay) !void {
            if (path.entryFact(a) == .vacant)
                try std.testing.expectEqual(State.occupied, path.entryFact(b));
            self.exits += 1;
        }
    };
    var storage: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &.{} };
    defer storage.deinit();
    var events: Events = .{};
    try graph.run(@enumFromInt(2), &storage, &events);
    try std.testing.expectEqual(Events{ .exits = 2, .failures = 1 }, events);
}

// A reusable materialization of the outcome relation for fixed alias
// coordinates. Different clauses may overlap when control is nondeterministic.
const PublishedOutcomes = struct {
    const Binding = struct { region: Region, value: State, property: CheckedWrites.Property = .occupancy, retires_entry: bool = false };
    const Clause = struct {
        first: usize,
        effects: usize,
        end: usize,
        violation: ?Region,
    };

    allocator: std.mem.Allocator,
    bindings: std.ArrayList(Binding) = .empty,
    clauses: std.ArrayList(Clause) = .empty,

    fn deinit(self: *PublishedOutcomes) void {
        self.bindings.deinit(self.allocator);
        self.clauses.deinit(self.allocator);
    }

    fn normal(self: *PublishedOutcomes, path: *const CheckedWrites.Overlay) !void {
        try self.capture(path, null);
    }

    fn violation(self: *PublishedOutcomes, region: Region, path: *const CheckedWrites.Overlay) !void {
        try self.capture(path, region);
    }

    fn capture(self: *PublishedOutcomes, path: *const CheckedWrites.Overlay, failure: ?Region) !void {
        // Publication starts from wholly symbolic entry. Fixed inputs would
        // also have to appear in the clause predicates.
        std.debug.assert(path.input.len == 0 and path.writable.len == 0);
        const first = self.bindings.items.len;
        errdefer self.bindings.shrinkRetainingCapacity(first);
        var layer: ?*const CheckedWrites.Overlay = path;
        while (layer) |current| : (layer = current.parent) {
            var facts = current.facts.iterator();
            while (facts.next()) |fact|
                try self.bindings.append(self.allocator, .{ .region = fact.key_ptr.region, .property = fact.key_ptr.property, .value = fact.value_ptr.* });
        }
        const effects = self.bindings.items.len;
        if (failure == null) {
            var seen: std.AutoHashMapUnmanaged(Region, void) = .empty;
            defer seen.deinit(self.allocator);
            layer = path;
            while (layer) |current| : (layer = current.parent) {
                var writes = current.writes.iterator();
                while (writes.next()) |write| {
                    if ((try seen.getOrPut(self.allocator, write.key_ptr.*)).found_existing) continue;
                    try self.bindings.append(self.allocator, .{ .region = write.key_ptr.*, .value = write.value_ptr.*, .retires_entry = path.isRetired(write.key_ptr.*) });
                }
            }
        }
        try self.clauses.append(self.allocator, .{
            .first = first,
            .effects = effects,
            .end = self.bindings.items.len,
            .violation = failure,
        });
    }

    fn apply(self: *const PublishedOutcomes, input: []const State, writable: []const bool, visitor: anytype) !void {
        var path: CheckedWrites.Overlay = .{ .allocator = self.allocator, .input = input, .writable = writable };
        defer path.deinit();
        clauses: for (self.clauses.items) |clause| {
            for (self.bindings.items[clause.first..clause.effects]) |fact| {
                if (path.entryProperty(.{ .region = fact.region, .property = fact.property }) != fact.value) continue :clauses;
            }
            if (clause.violation) |region| {
                try visitor.violation(region, &path);
            } else {
                for (self.bindings.items[clause.effects..clause.end]) |write| {
                    try path.write(write.region, write.value);
                    if (write.retires_entry) try path.retire(write.region);
                }
                try visitor.normal(&path);
                path.writes.clearRetainingCapacity();
                path.retirements.clearRetainingCapacity();
            }
        }
    }
};

test "safety effect graph publishes reusable sparse outcome clauses" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var body: CheckedWrites = .{};
    defer body.deinit(allocator);
    try body.requireState(allocator, a, null);
    try body.tail.update(allocator, a, .occupied, true);
    try body.requireOccupied(allocator, b);
    const graph: ControlGraph = .{ .nodes = &.{
        .exit,
        .{ .linear = .{ .body = &body, .next = @enumFromInt(0) } },
        .{ .guard = .{ .region = a, .vacant = @enumFromInt(1), .occupied = @enumFromInt(0) } },
    } };
    var published: PublishedOutcomes = .{ .allocator = allocator };
    defer published.deinit();
    {
        var symbolic: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &.{} };
        defer symbolic.deinit();
        try graph.run(@enumFromInt(2), &symbolic, &published);
    }
    try std.testing.expectEqual(@as(usize, 4), published.clauses.items.len);

    const Events = struct {
        output: ?[2]State = null,
        failed: ?Region = null,
        retired: bool = false,

        fn normal(self: *@This(), path: *const CheckedWrites.Overlay) !void {
            self.output = .{ path.read(a).?, path.read(b).? };
            self.retired = path.isRetired(a);
        }

        fn violation(self: *@This(), region: Region, _: *const CheckedWrites.Overlay) !void {
            self.failed = region;
        }
    };
    for (0..8) |entry| {
        const input = [2]State{ @enumFromInt(entry & 1), @enumFromInt((entry >> 1) & 1) };
        const writable = [2]bool{ entry & 4 != 0, false };
        var concrete: CheckedWrites.Overlay = .{ .allocator = allocator, .input = &input, .writable = &writable };
        defer concrete.deinit();
        var expected: Events = .{};
        try graph.run(@enumFromInt(2), &concrete, &expected);
        var actual: Events = .{};
        try published.apply(&input, &writable, &actual);
        try std.testing.expectEqualDeep(expected, actual);
    }
}

// Cache only the local entry properties the fragment can observe. The
// outgoing retirement mask is a delta and never participates in the key.
pub const RelocationEvaluation = struct {
    const Entry = struct {
        occupancy: [2]State,
        writable: [2]bool,
        aliased: bool,
    };

    const Result = struct {
        occupancy: [2]State,
        retired: [2]bool = .{ false, false },
        failure: ?u1 = null,
    };

    const Trace = struct {
        result: Result,
        reads_occupancy: u2 = 0,
        reads_writable: u2 = 0,
        writes: u2 = 0,
    };
    const Row = struct { entry: Entry, trace: Trace };

    allocator: std.mem.Allocator,
    outcomes: std.AutoHashMapUnmanaged(*const RelocationSummary, std.ArrayList(Row)) = .empty,

    pub fn deinit(self: *RelocationEvaluation) void {
        var lists = self.outcomes.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.outcomes.deinit(self.allocator);
    }

    pub fn apply(
        self: *RelocationEvaluation,
        summary: *const RelocationSummary,
        mapping: []const Region,
        occupancy: []State,
        writable: []const bool,
        retired: []bool,
    ) (std.mem.Allocator.Error || error{UnsupportedBody})!?Region {
        if (summary.can_memoize) {
            const ports = mapping[0..2].*;
            const result = try self.evaluate(summary, project(ports, occupancy, writable));
            return applyResult(result, ports, occupancy, retired);
        }

        for (summary.operations.items) |operation| {
            const failure = switch (operation) {
                .stop => return error.UnsupportedBody,
                .move => |local| blk: {
                    const ports = [2]Region{ mapping[@intFromEnum(local.regions[0])], mapping[@intFromEnum(local.regions[1])] };
                    const trace = transfer(project(ports, occupancy, writable));
                    break :blk applyResult(trace.result, ports, occupancy, retired);
                },
                .invalidate => |effect| blk: {
                    const region = mapping[@intFromEnum(effect.region)];
                    const slot = @intFromEnum(region);
                    if (!writable[slot] or occupancy[slot] != .occupied) break :blk region;
                    retired[slot] = true;
                    break :blk null;
                },
                .call => |call| blk: {
                    var small: [2]Region = undefined;
                    const composed = if (call.mapping.len <= small.len)
                        small[0..call.mapping.len]
                    else
                        try self.allocator.alloc(Region, call.mapping.len);
                    defer if (call.mapping.len > small.len) self.allocator.free(composed);
                    for (composed, call.mapping) |*region, local| region.* = mapping[@intFromEnum(local)];
                    break :blk try self.apply(call.summary, composed, occupancy, writable, retired);
                },
            };
            if (failure != null) return failure;
        }
        return null;
    }

    fn project(ports: [2]Region, occupancy: []const State, writable: []const bool) Entry {
        const a = @intFromEnum(ports[0]);
        const b = @intFromEnum(ports[1]);
        return .{
            .occupancy = .{ occupancy[a], occupancy[b] },
            .writable = .{ writable[a], writable[b] },
            .aliased = a == b,
        };
    }

    fn applyResult(result: Result, ports: [2]Region, occupancy: []State, retired: []bool) ?Region {
        for (ports, 0..) |region, port| {
            const index = @intFromEnum(region);
            occupancy[index] = result.occupancy[port];
            retired[index] = retired[index] or result.retired[port];
        }
        return if (result.failure) |port| ports[port] else null;
    }

    fn evaluate(self: *RelocationEvaluation, summary: *const RelocationSummary, entry: Entry) !Result {
        return (try self.query(summary, entry)).result;
    }

    fn query(self: *RelocationEvaluation, summary: *const RelocationSummary, entry: Entry) std.mem.Allocator.Error!Trace {
        std.debug.assert(!entry.aliased or (entry.occupancy[0] == entry.occupancy[1] and
            entry.writable[0] == entry.writable[1]));
        if (self.outcomes.get(summary)) |rows| {
            for (rows.items) |row| {
                if (row.entry.aliased != entry.aliased) continue;
                if ((row.trace.reads_occupancy & (bits(State, row.entry.occupancy) ^ bits(State, entry.occupancy))) != 0 or
                    (row.trace.reads_writable & (bits(bool, row.entry.writable) ^ bits(bool, entry.writable))) != 0)
                    continue;
                var trace = row.trace;
                for (entry.occupancy, 0..) |value, port| {
                    if (trace.writes & mask(@intCast(port)) == 0) trace.result.occupancy[port] = value;
                }
                return trace;
            }
        }
        const trace = try self.compute(summary, entry);
        const slot = try self.outcomes.getOrPut(self.allocator, summary);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(self.allocator, .{ .entry = entry, .trace = trace });
        return trace;
    }

    fn mask(port: u1) u2 {
        return @as(u2, 1) << port;
    }

    fn bits(comptime T: type, values: [2]T) u2 {
        var result: u2 = 0;
        for (values, 0..) |value, port| {
            const set = if (T == bool) value else value == .occupied;
            if (set) result |= mask(@intCast(port));
        }
        return result;
    }

    fn compute(self: *RelocationEvaluation, summary: *const RelocationSummary, entry: Entry) !Trace {
        var trace: Trace = .{ .result = .{ .occupancy = entry.occupancy } };
        for (summary.operations.items) |operation| {
            const ports = switch (operation) {
                .move => |move| move.regions,
                .invalidate, .stop => unreachable,
                .call => |call| call.mapping[0..2].*,
            };
            const a: u1 = @intCast(@intFromEnum(ports[0]));
            const b: u1 = @intCast(@intFromEnum(ports[1]));
            const local: Entry = .{
                .occupancy = .{ trace.result.occupancy[a], trace.result.occupancy[b] },
                .writable = .{ entry.writable[a], entry.writable[b] },
                .aliased = entry.aliased or a == b,
            };
            const next = switch (operation) {
                .move => transfer(local),
                .invalidate, .stop => unreachable,
                .call => |call| try self.query(call.summary, local),
            };

            for ([_]u1{ a, b }, 0..) |parent, child_index| {
                const child = mask(@intCast(child_index));
                if (next.reads_occupancy & child != 0 and trace.writes & mask(parent) == 0)
                    trace.reads_occupancy |= mask(parent);
                if (next.reads_writable & child != 0) trace.reads_writable |= mask(parent);
            }
            for ([_]u1{ a, b }, 0..) |parent, child_index| {
                if (next.writes & mask(@intCast(child_index)) != 0) {
                    trace.writes |= mask(parent);
                    trace.result.occupancy[parent] = next.result.occupancy[child_index];
                }
                trace.result.retired[parent] = trace.result.retired[parent] or next.result.retired[child_index];
            }
            if (next.result.failure) |port| {
                trace.result.failure = if (entry.aliased) 0 else if (port == 0) a else b;
                break;
            }
        }
        return trace;
    }

    fn transfer(entry: Entry) Trace {
        var trace: Trace = .{ .result = .{ .occupancy = entry.occupancy } };
        for (relocation_semantics.steps) |step| {
            const port = step.port;
            const permitted = switch (step.action) {
                .require_separation => true, // Compare the original occupancy-based oracle.
                .require_write => blk: {
                    trace.reads_writable |= mask(port);
                    break :blk entry.writable[port];
                },
                .require_occupancy => |expected| blk: {
                    if (trace.writes & mask(port) == 0) trace.reads_occupancy |= mask(port);
                    break :blk trace.result.occupancy[port] == expected;
                },
                .update => |update| blk: {
                    trace.writes |= mask(port);
                    trace.result.occupancy[port] = update.value;
                    trace.result.retired[port] = trace.result.retired[port] or update.retires_entry;
                    if (entry.aliased) {
                        trace.writes |= mask(1 - port);
                        trace.result.occupancy[1 - port] = update.value;
                        trace.result.retired[1 - port] = trace.result.retired[port];
                    }
                    break :blk true;
                },
            };
            if (!permitted) {
                trace.result.failure = port;
                break;
            }
        }
        return trace;
    }
};

test "safety effect graph caches shared relocation evaluations across expanding call paths" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var summaries = [_]RelocationSummary{.{}} ** 25;
    defer for (&summaries) |*summary| summary.operations.deinit(allocator);
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = .{ a, b } } });
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = .{ b, a } } });
    for (1..summaries.len) |index| {
        const call: RelocationSummary.Operation = .{ .call = .{
            .summary = &summaries[index - 1],
            .mapping = &.{ a, b },
        } };
        try summaries[index].operations.appendSlice(allocator, &.{ call, call });
    }

    var evaluation: RelocationEvaluation = .{ .allocator = allocator };
    defer evaluation.deinit();
    const entry: RelocationEvaluation.Entry = .{
        .occupancy = .{ .occupied, .vacant },
        .writable = .{ true, true },
        .aliased = false,
    };
    const result = try evaluation.evaluate(&summaries[summaries.len - 1], entry);
    try std.testing.expectEqual(summaries.len, evaluation.outcomes.count());
    try std.testing.expectEqualDeep(RelocationEvaluation.Result{
        .occupancy = entry.occupancy,
        .retired = .{ true, true },
    }, result);

    // Check every distinct and aliased entry against ordered stitching
    // on a smaller subgraph whose expansion is affordable.
    const small = &summaries[3];
    for ([_][2]Region{ .{ a, b }, .{ a, a } }) |mapping| {
        var stitched: CheckedWrites = .{};
        defer stitched.deinit(allocator);
        try small.stitch(allocator, &stitched, &mapping);
        for (0..16) |bits| {
            var occupancy = [2]State{ @enumFromInt(bits & 1), @enumFromInt((bits >> 1) & 1) };
            const writable = [2]bool{ bits & 4 != 0, bits & 8 != 0 };
            const aliased = mapping[0] == mapping[1];
            const local: RelocationEvaluation.Entry = .{
                .occupancy = .{ occupancy[0], occupancy[@intFromEnum(mapping[1])] },
                .writable = .{ writable[0], writable[@intFromEnum(mapping[1])] },
                .aliased = aliased,
            };
            const actual = try evaluation.evaluate(small, local);
            var retired = [2]bool{ false, false };
            const failure = stitched.applyWithAccess(&occupancy, &retired, &writable);
            try std.testing.expectEqual(failure, if (actual.failure) |port| mapping[port] else null);
            try std.testing.expectEqual(occupancy[0], actual.occupancy[0]);
            try std.testing.expectEqual(occupancy[@intFromEnum(mapping[1])], actual.occupancy[1]);
            try std.testing.expectEqual(retired[0], actual.retired[0]);
            try std.testing.expectEqual(retired[@intFromEnum(mapping[1])], actual.retired[1]);
        }
    }
}

test "safety effect graph retains updates preceding a failed cached call" {
    const allocator = std.testing.allocator;
    const a: Region = @enumFromInt(0);
    const b: Region = @enumFromInt(1);
    var callee: RelocationSummary = .{};
    defer callee.operations.deinit(allocator);
    try callee.operations.append(allocator, .{ .move = .{ .regions = .{ a, b } } });
    var caller: RelocationSummary = .{};
    defer caller.operations.deinit(allocator);
    const call: RelocationSummary.Operation = .{ .call = .{ .summary = &callee, .mapping = &.{ a, b } } };
    try caller.operations.appendSlice(allocator, &.{ call, call });
    var evaluator: RelocationEvaluation = .{ .allocator = allocator };
    defer evaluator.deinit();
    const actual = try evaluator.evaluate(&caller, .{
        .occupancy = .{ .occupied, .vacant },
        .writable = .{ true, true },
        .aliased = false,
    });
    try std.testing.expectEqualDeep(RelocationEvaluation.Result{
        .occupancy = .{ .vacant, .occupied },
        .retired = .{ true, false },
        .failure = 0,
    }, actual);
}

test "safety effect graph reuses early failure without keying on unobserved inputs" {
    const allocator = std.testing.allocator;
    var summary: RelocationSummary = .{};
    defer summary.operations.deinit(allocator);
    try summary.operations.append(allocator, .{ .move = .{ .regions = .{ @enumFromInt(0), @enumFromInt(1) } } });
    var evaluator: RelocationEvaluation = .{ .allocator = allocator };
    defer evaluator.deinit();
    for (0..8) |entry| {
        const occupancy = [2]State{ @enumFromInt(entry & 1), @enumFromInt((entry >> 1) & 1) };
        const result = try evaluator.evaluate(&summary, .{
            .occupancy = occupancy,
            .writable = .{ false, entry & 4 != 0 },
            .aliased = false,
        });
        try std.testing.expectEqualDeep(RelocationEvaluation.Result{ .occupancy = occupancy, .failure = 0 }, result);
    }
    try std.testing.expectEqual(@as(usize, 1), evaluator.outcomes.get(&summary).?.items.len);
}

test "safety effect graph distinguishes moving a slot from relocating its referent" {
    const allocator = std.testing.allocator;
    var graph: Graph.GlobalSemanticGraph = .{};
    defer graph.deinit(allocator);
    const location: @import("../primitives/schema.zig").SourceRef = .{ .file_index = 0, .offset = 0 };
    const source: Graph.GlobalBindingId = @enumFromInt(0);
    const destination: Graph.GlobalBindingId = @enumFromInt(1);
    try graph.nodes.appendSlice(allocator, &.{
        .{ .source = location, .ty = null, .content = .{ .binding_use = source } },
        .{ .source = location, .ty = null, .content = .{ .move_value = @enumFromInt(0) } },
        .{ .source = location, .ty = null, .content = .{ .assignment = .{ .binding = destination, .value = @enumFromInt(1) } } },
    });
    var summaries: RelocationSummaries = .{ .allocator = allocator, .graph = &graph };
    defer summaries.deinit();
    var effect: RelocationSummary = .{};
    defer effect.operations.deinit(allocator);
    var aliases: InputAliases = .empty;
    defer aliases.deinit(allocator);
    try std.testing.expectError(error.UnsupportedBody, lowerRelocation(&summaries, &effect, @enumFromInt(2), &.{ source, destination }, &aliases));
    try std.testing.expectEqual(@as(usize, 0), effect.operations.items.len);
}
