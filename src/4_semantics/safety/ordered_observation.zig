//! Straight-line observation summaries over entry snapshots. Composition
//! retains alias obligations until the caller supplies storage identities.
const std = @import("std");
const model = @import("loop_observation.zig");
const facts = @import("facts.zig");
const graph_mod = @import("../global/graph.zig");
const Graph = graph_mod.GlobalSemanticGraph;
const access_bounds = @import("access_bounds.zig");

const Coordinate = u32;
const Conflict = struct { retired: Coordinate, read: Coordinate };

pub const Summary = struct {
    reads: []const Coordinate = &.{},
    retires: []const Coordinate = &.{},
    conflicts: []const Conflict = &.{},

    pub fn then(first: Summary, second: Summary, allocator: std.mem.Allocator) !Summary {
        var conflicts: std.ArrayList(Conflict) = .empty;
        defer conflicts.deinit(allocator);
        for (first.conflicts) |pair| try add(Conflict, &conflicts, allocator, pair);
        for (second.conflicts) |pair| try add(Conflict, &conflicts, allocator, pair);
        for (first.retires) |retired| {
            for (second.reads) |read| try add(Conflict, &conflicts, allocator, .{ .retired = retired, .read = read });
        }
        const reads = try merge(first.reads, second.reads, allocator);
        errdefer allocator.free(reads);
        const retires = try merge(first.retires, second.retires, allocator);
        errdefer allocator.free(retires);
        return .{ .reads = reads, .retires = retires, .conflicts = try conflicts.toOwnedSlice(allocator) };
    }

    /// Rebase a callee summary for composition in the caller's formal
    /// frame. Non-injective substitutions preserve ordered conflicts.
    pub fn substitute(self: Summary, mapping: []const Coordinate, allocator: std.mem.Allocator) !Summary {
        const reads = try substituteSet(self.reads, mapping, allocator);
        errdefer allocator.free(reads);
        const retires = try substituteSet(self.retires, mapping, allocator);
        errdefer allocator.free(retires);
        var conflicts: std.ArrayList(Conflict) = .empty;
        defer conflicts.deinit(allocator);
        for (self.conflicts) |pair| {
            try add(Conflict, &conflicts, allocator, .{
                .retired = try substituteCoordinate(mapping, pair.retired),
                .read = try substituteCoordinate(mapping, pair.read),
            });
        }
        return .{ .reads = reads, .retires = retires, .conflicts = try conflicts.toOwnedSlice(allocator) };
    }

    /// Storage and observation are independent: two snapshots may name
    /// the same resource and carry different entry evidence.
    pub const Input = struct { storage: facts.Place, observation: model.Observation };

    /// The caller establishes authority. On success, a containing exact
    /// region retires an observation and other overlap may retire it.
    pub fn apply(self: Summary, graph: *const Graph, inputs: []const Input, output: []model.Observation) bool {
        for (self.reads) |read| {
            if (model.Operation.use_current.evaluate(inputs[read].observation).violation) return false;
        }
        for (self.conflicts) |pair| {
            if (invalidation(graph, inputs[pair.retired].storage, inputs[pair.read].storage) != null) return false;
        }
        for (inputs, output) |input, *value| {
            value.* = input.observation;
            for (self.retires) |retired| {
                if (invalidation(graph, inputs[retired].storage, input.storage)) |operation|
                    value.* = operation.evaluate(value.*).observation;
            }
        }
        return true;
    }
};

pub const LoweredReplacement = struct {
    lifetime: Summary,
    transfer: model.ReplacementSummary,
    statements: usize,
};

/// Lower a graph-proven straight-line fragment into callee coordinates.
/// Entry authority, destination custody and observation validity remain
/// requirements of the resulting transformer.
pub fn lowerReplacement(graph: *const Graph, id: graph_mod.GlobalFunctionId, allocator: std.mem.Allocator) !?LoweredReplacement {
    var cache: ReplacementCache = .empty;
    defer cache.deinit(allocator);
    var statements: usize = 0;
    const transfer = try walkBlock(graph, id, allocator, &cache, null, &statements) orelse return null;
    return .{
        .lifetime = if (transfer.retires) .{ .reads = &.{0}, .retires = &.{0} } else .{},
        .transfer = transfer,
        .statements = statements,
    };
}

pub const Interpretation = struct {
    entry: ?model.ReplacementState,
    overlap: model.ReplacementSummary.Overlap,
    statements: usize = 0,

    fn apply(self: *Interpretation, step: model.ReplacementSummary) void {
        if (self.entry) |entry| self.entry = step.apply(self.overlap, entry);
    }
};

/// A false result means the fragment is unsupported. A supported
/// fragment reports its normal result or violation through state.entry.
pub fn interpretReplacement(
    graph: *const Graph,
    id: graph_mod.GlobalFunctionId,
    allocator: std.mem.Allocator,
    state: *Interpretation,
) !bool {
    var active: ReplacementCache = .empty;
    defer active.deinit(allocator);
    var statements: usize = 0;
    defer state.statements = statements;
    return (try walkBlock(graph, id, allocator, &active, state, &statements)) != null;
}

// A null entry represents an active visit or an unsupported summary.
const ReplacementCache = std.AutoHashMapUnmanaged(graph_mod.GlobalFunctionId, ?model.ReplacementSummary);

fn walkBlock(
    graph: *const Graph,
    id: graph_mod.GlobalFunctionId,
    allocator: std.mem.Allocator,
    cache: *ReplacementCache,
    direct: ?*Interpretation,
    statements: *usize,
) !?model.ReplacementSummary {
    const entry = try cache.getOrPut(allocator, id);
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = null;
    defer if (direct != null) {
        _ = cache.remove(id);
    };

    const function = graph.function(id);
    if (function.flags.is_deinit or function.flags.is_once or function.output.len != 0 or
        function.input.len == 0 or function.input.len > 2 or function.input_bindings.len != function.input.len) return null;
    const body = graph.blocks.items[@intFromEnum(function.body orelse return null)];
    const formals = graph.binding_refs.items[function.input_bindings.start..][0..function.input_bindings.len];
    const formal = formals[0];
    const snapshot = if (formals.len == 2) formals[1] else null;
    const nodes = graph.node_refs.items[body.nodes.start..][0..body.nodes.len];
    if (body.ret_val) |value| {
        if (nodes.len == 0 or value != nodes[nodes.len - 1]) return null;
    }
    var result: model.ReplacementSummary = .{};
    for (nodes) |node| {
        statements.* += 1;
        const step = switch (graph.node(node).content) {
            .binding_declaration => |binding| if (isSnapshotRead(graph, binding, snapshot orelse return null))
                model.ReplacementSummary.lift(.read_snapshot)
            else
                return null,
            .replacement => if (try isClosedInitialization(graph, node, formal))
                model.ReplacementSummary.lift(.initialize)
            else
                return null,
            .function_call => if (isEmptyDestruction(graph, node, formal))
                model.ReplacementSummary.lift(.destroy)
            else
                (try walkBlock(graph, directForwardedCall(graph, node, formals) orelse return null, allocator, cache, direct, statements)) orelse return null,
            else => return null,
        };
        if (direct) |state| state.apply(step) else result = result.then(step);
    }
    cache.getPtr(id).?.* = result;
    return result;
}

// Scalar snapshots have no implicit move, cleanup, or traversal effects.
fn isSnapshotRead(graph: *const Graph, binding: graph_mod.GlobalBindingId, snapshot: graph_mod.GlobalBindingId) bool {
    const local = graph.binding(binding);
    const ty = graph.semanticType(local.ty);
    if (ty != .builtin or ty.builtin != .Int32) return false;
    const value = graph.node(local.initialization orelse return false).content;
    if (value != .dereference) return false;
    const pointer = graph.node(value.dereference.pointer).content;
    return pointer == .binding_use and pointer.binding_use == snapshot;
}

fn isClosedInitialization(graph: *const Graph, node: graph_mod.GlobalNodeId, formal: graph_mod.GlobalBindingId) !bool {
    const replacement = try @import("../global/replacement.zig").plan(graph, node);
    const write = graph.node(replacement.write).content;
    if (write != .pointer_assignment) return false;
    const destination = graph.node(write.pointer_assignment.pointer).content;
    if (destination != .binding_use or destination.binding_use != formal) return false;
    const initializer = graph.binding(replacement.prepared).initialization orelse return false;
    return isClosedPreparation(graph, initializer);
}

fn isEmptyDestruction(graph: *const Graph, node: graph_mod.GlobalNodeId, binding: graph_mod.GlobalBindingId) bool {
    const id = directForwardedCall(graph, node, &.{binding}) orelse return false;
    return emptyDestructor(graph, id);
}

pub fn emptyDestructor(graph: *const Graph, id: graph_mod.GlobalFunctionId) bool {
    const callee = graph.function(id);
    if (!callee.flags.is_deinit or callee.flags.is_once or callee.flags.is_c_abi or
        callee.input.len != 1 or callee.output.len != 0) return false;
    const formal = graph.fields.items[callee.input.start];
    if (!std.mem.eql(u8, graph.text(formal.name), "self")) return false;
    const ty = graph.semanticType(formal.ty);
    if (ty != .pointer or ty.pointer.mutability != .read_write) return false;
    const body = graph.blocks.items[@intFromEnum(callee.body orelse return false)];
    if (body.nodes.len == 0) return body.ret_val == null;
    const implementation = graph.function(forwardedReceiver(graph, callee, body) orelse return false);
    const implementation_body = graph.blocks.items[@intFromEnum(implementation.body orelse return false)];
    return implementation_body.nodes.len == 0 and implementation_body.ret_val == null;
}

fn forwardedReceiver(graph: *const Graph, function: graph_mod.Function, body: graph_mod.Block) ?graph_mod.GlobalFunctionId {
    if (body.nodes.len != 1 or function.input.len != 1 or function.input_bindings.len != 1) return null;
    const forwarded = graph.node_refs.items[body.nodes.start];
    if (body.ret_val != null and body.ret_val != forwarded) return null;
    const receiver = graph.binding_refs.items[function.input_bindings.start];
    return directForwardedCall(graph, forwarded, &.{receiver});
}

fn directForwardedCall(
    graph: *const Graph,
    node: graph_mod.GlobalNodeId,
    bindings: []const graph_mod.GlobalBindingId,
) ?graph_mod.GlobalFunctionId {
    const content = graph.node(node).content;
    if (content != .function_call) return null;
    const call = content.function_call;
    if (call.callee_value != null) return null;
    const callee = graph.function(call.callee);
    if (callee.flags.is_once or callee.output.len != 0 or callee.input.len == 0 or
        callee.input.len > bindings.len) return null;
    const arguments = graph.node(call.input).content;
    if (arguments != .struct_value_literal or arguments.struct_value_literal.fields.len != callee.input.len or
        arguments.struct_value_literal.assumed_fields.len != 0) return null;
    const values = arguments.struct_value_literal.fields;
    const actuals = graph.value_fields.items[values.start..][0..values.len];
    const formals = graph.fields.items[callee.input.start..][0..callee.input.len];
    for (formals, bindings[0..formals.len]) |formal, binding| {
        const argument = graph.node(namedActual(graph, actuals, formal.name) orelse return null).content;
        if (argument != .binding_use or argument.binding_use != binding) return null;
    }
    return call.callee;
}

pub fn namedActual(graph: *const Graph, actuals: []const graph_mod.ValueField, name: graph_mod.StringRange) ?graph_mod.GlobalNodeId {
    for (actuals) |actual| {
        if (std.mem.eql(u8, graph.text(actual.name), graph.text(name))) return actual.value;
    }
    return null;
}

/// Fresh literal values create a local owner without changing external storage.
pub fn isClosedPreparation(graph: *const Graph, id: graph_mod.GlobalNodeId) bool {
    switch (graph.node(id).content) {
        .int_literal => return true,
        .struct_value_literal => |record| {
            if (record.assumed_fields.len != 0) return false;
            for (graph.value_fields.items[record.fields.start..][0..record.fields.len]) |field| {
                if (!isClosedPreparation(graph, field.value)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Resolve a borrow through the same immutable aliases used by lexical cleanup.
pub fn argumentPlace(graph: *const Graph, argument: graph_mod.GlobalNodeId, allocator: std.mem.Allocator) !?facts.Place {
    const lexical = @import("../global/lexical_storage.zig");
    var target = lexical.addressedTarget(graph, argument) orelse return null;
    var reverse: std.ArrayList(facts.Projection) = .empty;
    defer reverse.deinit(allocator);
    while (true) switch (graph.node(target).content) {
        .binding_use => |binding| {
            std.mem.reverse(facts.Projection, reverse.items);
            return .{ .root = binding, .projections = try reverse.toOwnedSlice(allocator) };
        },
        .struct_field_access => |field| {
            try reverse.append(allocator, .{ .field = field.field_index });
            target = field.value;
        },
        else => return null,
    };
}

fn substituteCoordinate(mapping: []const Coordinate, coordinate: Coordinate) !Coordinate {
    if (coordinate >= mapping.len) return error.MissingObservationCoordinate;
    return mapping[coordinate];
}

fn substituteSet(set: []const Coordinate, mapping: []const Coordinate, allocator: std.mem.Allocator) ![]Coordinate {
    var result: std.ArrayList(Coordinate) = .empty;
    defer result.deinit(allocator);
    for (set) |coordinate| try add(Coordinate, &result, allocator, try substituteCoordinate(mapping, coordinate));
    return result.toOwnedSlice(allocator);
}

pub fn invalidation(graph: *const Graph, target: facts.Place, observed: facts.Place) ?model.Operation {
    if (!access_bounds.storageMayOverlap(graph, target, observed)) return null;
    if (!target.isPrefixOf(observed)) return .may_retire;
    for (target.projections) |projection| {
        if (projection == .dynamic_index or projection == .dereference) return .may_retire;
    }
    return .retire;
}

fn add(comptime T: type, list: *std.ArrayList(T), allocator: std.mem.Allocator, value: T) !void {
    for (list.items) |existing| if (std.meta.eql(existing, value)) return;
    try list.append(allocator, value);
}

fn merge(first: []const Coordinate, second: []const Coordinate, allocator: std.mem.Allocator) ![]Coordinate {
    var result: std.ArrayList(Coordinate) = .empty;
    defer result.deinit(allocator);
    for (first) |value| try add(Coordinate, &result, allocator, value);
    for (second) |value| try add(Coordinate, &result, allocator, value);
    return result.toOwnedSlice(allocator);
}

test "safety ordered summaries retain alias obligations through repeated composition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const retire: Summary = .{ .retires = &.{0} };
    const read: Summary = .{ .reads = &.{1} };
    const later = try retire.then(read, a);
    const earlier = try read.then(retire, a);
    const repeated = try later.then(later, a);
    const graph: Graph = .{};
    try std.testing.expectEqualDeep(later, repeated);
    for ([_]bool{ false, true }) |alias| {
        for (0..8) |bits| {
            const current: model.Observation = .{ .current_live = true };
            const saved: model.Observation = @bitCast(@as(u3, @intCast(bits)));
            const inputs: []const Summary.Input = &.{
                .{ .storage = .{ .root = @enumFromInt(0) }, .observation = current },
                .{ .storage = .{ .root = @enumFromInt(@intFromBool(!alias)) }, .observation = saved },
            };
            var output: [2]model.Observation = undefined;
            const after_retire = if (alias) saved.retireCurrent() else saved;
            try std.testing.expectEqual(after_retire.provesCurrent(), later.apply(&graph, inputs, &output));
            if (after_retire.provesCurrent()) {
                try std.testing.expectEqual(current.retireCurrent(), output[0]);
                try std.testing.expectEqual(after_retire, output[1]);
            }
            try std.testing.expectEqual(saved.provesCurrent(), earlier.apply(&graph, inputs, &output));
            if (saved.provesCurrent()) try std.testing.expectEqual(after_retire, output[1]);
        }
    }
}

test "safety ordered summaries invalidate owner fields only after replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const retire: Summary = .{ .retires = &.{0} };
    const read: Summary = .{ .reads = &.{1} };
    const late = try retire.then(read, a);
    const early = try read.then(retire, a);
    const graph: Graph = .{};
    for ([_]bool{ false, true }) |same_owner| {
        const current: model.Observation = .{ .current_live = true };
        const inputs: []const Summary.Input = &.{
            .{ .storage = .{ .root = @enumFromInt(0) }, .observation = current },
            .{ .storage = .{
                .root = @enumFromInt(@intFromBool(!same_owner)),
                .projections = &.{.{ .field = 0 }},
            }, .observation = current },
        };
        var output: [2]model.Observation = undefined;
        try std.testing.expect(early.apply(&graph, inputs, &output));
        try std.testing.expectEqual(!same_owner, output[1].provesCurrent());
        try std.testing.expectEqual(!same_owner, late.apply(&graph, inputs, &output));
    }
}

test "safety substitution commutes with composition even when formals share a destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const retire: Summary = .{ .retires = &.{0} };
    const read: Summary = .{ .reads = &.{1} };
    const graph: Graph = .{};
    const inputs: []const Summary.Input = &.{.{
        .storage = .{ .root = @enumFromInt(0) },
        .observation = .{ .current_live = true },
    }};
    var output: [1]model.Observation = undefined;
    const mapping: []const Coordinate = &.{ 0, 0 };
    const later = try retire.then(read, a);
    const substituted = try later.substitute(mapping, a);
    const from_elements = try (try retire.substitute(mapping, a)).then(try read.substitute(mapping, a), a);
    try std.testing.expectEqualDeep(from_elements, substituted);
    try std.testing.expect(!substituted.apply(&graph, inputs, &output));
    try std.testing.expectError(error.MissingObservationCoordinate, later.substitute(&.{0}, a));
    const earlier = try read.then(retire, a);
    try std.testing.expect((try earlier.substitute(mapping, a)).apply(&graph, inputs, &output));
    try std.testing.expectEqual(model.Observation{ .current_ended = true }, output[0]);
}
