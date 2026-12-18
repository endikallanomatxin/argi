//! Lower supported Semantic Graph operations into function-local effect operands.
const std = @import("std");
const relocation_semantics = @import("relocation_semantics.zig");
pub const Region = relocation_semantics.Region;
const Graph = @import("../global/graph.zig");

pub const RelocationSummary = struct {
    pub const Operation = union(enum) {
        stop,
        move: struct { regions: [2]Region, site: ?Graph.GlobalNodeId = null, operands: ?[2]Graph.GlobalBindingId = null },
        invalidate: struct { region: Region, site: Graph.GlobalNodeId, operand: ?Graph.GlobalBindingId = null },
        call: struct { summary: *const RelocationSummary, mapping: []const Region, site: ?Graph.GlobalNodeId = null },

        pub const Elementary = struct {
            instructions: relocation_semantics.Instructions,
            site: ?Graph.GlobalNodeId = null,
        };

        pub fn elementary(self: Operation) ?Elementary {
            return switch (self) {
                .call => null,
                .stop => stop: {
                    var instructions: relocation_semantics.Instructions = .{ .len = 1 };
                    instructions.storage[0] = .{ .operation = .stop };
                    break :stop .{ .instructions = instructions };
                },
                .move => |move| .{
                    .instructions = relocation_semantics.instructions(.{ @intFromEnum(move.regions[0]), @intFromEnum(move.regions[1]) }),
                    .site = move.site,
                },
                .invalidate => |effect| .{
                    .instructions = relocation_semantics.invalidationInstructions(@intFromEnum(effect.region)),
                    .site = effect.site,
                },
            };
        }
    };

    function: ?Graph.GlobalFunctionId = null,
    formals: []const Graph.GlobalBindingId = &.{},
    has_normal_exit: bool = true,
    operations: std.ArrayList(Operation) = .empty,
    backedge_start: ?usize = null,

    pub fn releaseOperations(self: *RelocationSummary, allocator: std.mem.Allocator) void {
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
    pub const Publication = struct {
        context: *anyopaque,
        publish: *const fn (*anyopaque, *const RelocationSummary) anyerror!bool,
    };

    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    entries: std.AutoHashMapUnmanaged(Graph.GlobalFunctionId, ?*RelocationSummary) = .empty,
    publication: ?Publication = null,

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
        errdefer summary.deinitOwned(self.allocator);
        self.entries.getPtr(function).?.* = summary;
        // The reduced effect can prove an exit unreachable even when the
        // syntax has a return edge. Callers need that stronger reachability.
        if (self.publication) |publication|
            summary.has_normal_exit = try publication.publish(publication.context, summary);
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
    const Flow = @import("structured_flow.zig").Flow;
    const flow = try Flow.lowerEffects(allocator, graph, body);
    defer allocator.free(flow.blocks);
    const visited = try allocator.alloc(?usize, flow.blocks.len);
    defer allocator.free(visited);
    @memset(visited, null);
    var current = flow.entry;
    while (current != flow.normal_exit and current != flow.return_exit) {
        if (visited[current]) |start| {
            result.backedge_start = start;
            result.has_normal_exit = false;
            break;
        }
        visited[current] = result.operations.items.len;
        const block = flow.blocks[current];
        switch (block.action) {
            .none => {},
            .statement => |statement| {
                try lowerStatement(summaries, &result, statement);
                if (!result.has_normal_exit) break;
            },
            .leave_scope => {},
            .capture_destination => return error.UnsupportedReplacement,
            .evaluate, .condition, .choice_value, .propagate, .switch_case => return error.UnsupportedBody,
        }
        current = block.successors[0] orelse return error.UnsupportedBody;
    }
    try compactRelocationBoundary(allocator, &result);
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

/// Lower a statement whose inputs are already named by the function boundary.
pub fn lowerStatement(summaries: *RelocationSummaries, effect: *RelocationSummary, statement: Graph.GlobalNodeId) anyerror!void {
    const allocator = summaries.allocator;
    const graph = summaries.graph;
    const formals = effect.formals;
    const node = graph.node(statement).content;
    switch (node) {
        .abort_statement => {
            effect.has_normal_exit = false;
            try effect.operations.append(allocator, .stop);
            return;
        },
        .binding_declaration => |binding| {
            const initializer = try aliasInitializer(graph, binding);
            _ = try resolveInputRegion(graph, formals, initializer);
            return;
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
                const target = try forwardedBinding(graph, values[input].value);
                const region = try resolveInputRegion(graph, formals, target);
                try effect.operations.append(allocator, .{
                    .invalidate = .{ .region = region, .site = statement, .operand = target },
                });
            }
            return;
        }
        const move = contract.relocations[0];
        if (move.source >= values.len or move.destination >= values.len or
            move.source == call.self_input_index or move.destination == call.self_input_index)
            return error.UnsupportedBody;
        const source = try forwardedBinding(graph, values[move.source].value);
        const target = try forwardedBinding(graph, values[move.destination].value);
        try recordRelocation(allocator, graph, effect, formals, statement, .{ source, target });
        return;
    }
    if (node != .function_call) return error.UnsupportedBody;
    const call = node.function_call;
    if (call.callee_value != null) return error.UnsupportedBody;
    switch (graph.function(call.callee).safety_primitive) {
        .relocate => {
            try recordRelocation(allocator, graph, effect, formals, statement, try relocation_semantics.resolveOperands(graph, call));
            return;
        },
        .none => {
            const callee = try summaries.infer(call.callee);
            const mapping = try resolveCallRegions(allocator, graph, call.input, callee.formals, formals);
            errdefer allocator.free(mapping);
            effect.has_normal_exit = callee.has_normal_exit;
            try effect.operations.append(allocator, .{ .call = .{ .summary = callee, .mapping = mapping, .site = statement } });
            return;
        },
        else => return error.UnsupportedBody,
    }
}

fn recordRelocation(
    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    effect: *RelocationSummary,
    formals: []const Graph.GlobalBindingId,
    site: Graph.GlobalNodeId,
    operands: [2]Graph.GlobalBindingId,
) !void {
    const source = try resolveInputRegion(graph, formals, operands[0]);
    const target = try resolveInputRegion(graph, formals, operands[1]);
    try effect.operations.append(allocator, .{ .move = .{ .regions = .{ source, target }, .site = site, .operands = operands } });
}

fn constantInitializer(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalBindingId) !Graph.GlobalNodeId {
    const local = graph.binding(id);
    const ty = graph.semanticType(local.ty);
    if (local.mutability != .constant or local.deferred_initialization or
        (ty != .pointer and !(ty == .builtin and ty.builtin == .Bool)))
        return error.UnsupportedBody;
    return local.initialization orelse error.UnsupportedBody;
}

pub fn aliasInitializer(graph: *const Graph.GlobalSemanticGraph, id: Graph.GlobalBindingId) !Graph.GlobalBindingId {
    return forwardedBinding(graph, try constantInitializer(graph, id));
}

pub const ControlOperand = union(enum) { input: usize, literal: bool };

pub fn resolveControl(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.GlobalBindingId, expression: Graph.GlobalNodeId) !ControlOperand {
    var current = expression;
    for (0..graph.nodes.items.len) |_| {
        switch (graph.node(current).content) {
            .bool_literal => |value| return .{ .literal = value },
            .binding_use => |binding| {
                const local = graph.binding(binding);
                const ty = graph.semanticType(local.ty);
                if (local.mutability != .constant or ty != .builtin or ty.builtin != .Bool)
                    return error.UnsupportedBody;
                if (std.mem.indexOfScalar(Graph.GlobalBindingId, formals, binding)) |index|
                    return .{ .input = index };
                current = try constantInitializer(graph, binding);
            },
            else => return error.UnsupportedBody,
        }
    }
    return error.UnsupportedBody;
}

pub fn resolveInputBinding(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.GlobalBindingId, binding: Graph.GlobalBindingId) !usize {
    // Binding identities encode lexical resolution. A checked constant
    // declaration contributes the same forwarded value on every visit.
    var current = binding;
    for (0..graph.bindings.items.len) |_| {
        if (std.mem.indexOfScalar(Graph.GlobalBindingId, formals, current)) |index|
            return index;
        current = try aliasInitializer(graph, current);
    }
    return error.UnsupportedBody;
}

pub fn resolveInputRegion(graph: *const Graph.GlobalSemanticGraph, formals: []const Graph.GlobalBindingId, binding: Graph.GlobalBindingId) !Region {
    return @enumFromInt(try resolveInputBinding(graph, formals, binding));
}

pub fn completedArguments(graph: *const Graph.GlobalSemanticGraph, input: Graph.GlobalNodeId) ![]const Graph.ValueField {
    const node = graph.node(input).content;
    if (node != .struct_value_literal or node.struct_value_literal.assumed_fields.len != 0)
        return error.UnsupportedBody;
    const fields = node.struct_value_literal.fields;
    return graph.value_fields.items[fields.start..][0..fields.len];
}

pub fn forwardedArguments(graph: *const Graph.GlobalSemanticGraph, input: Graph.GlobalNodeId) ![]const Graph.ValueField {
    const arguments = try completedArguments(graph, input);
    for (arguments) |argument| {
        switch (graph.node(argument.value).content) {
            .binding_use, .bool_literal, .int_literal, .float_literal, .char_literal => {},
            else => return error.UnsupportedBody,
        }
    }
    return arguments;
}

pub fn forwardedBinding(graph: *const Graph.GlobalSemanticGraph, value: Graph.GlobalNodeId) !Graph.GlobalBindingId {
    return switch (graph.node(value).content) {
        .binding_use => |binding| binding,
        else => error.UnsupportedBody,
    };
}

fn resolveCallRegions(
    allocator: std.mem.Allocator,
    graph: *const Graph.GlobalSemanticGraph,
    input: Graph.GlobalNodeId,
    callee: []const Graph.GlobalBindingId,
    caller: []const Graph.GlobalBindingId,
) ![]const Region {
    const arguments = try forwardedArguments(graph, input);
    const mapping = try allocator.alloc(Region, callee.len);
    errdefer allocator.free(mapping);
    for (callee, mapping) |binding, *region| {
        const name = graph.text(graph.binding(binding).name);
        for (arguments) |argument| {
            if (!std.mem.eql(u8, name, graph.text(argument.name))) continue;
            const value = try forwardedBinding(graph, argument.value);
            region.* = try resolveInputRegion(graph, caller, value);
            break;
        } else return error.UnsupportedBody;
    }
    return mapping;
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
    effect.formals = &.{ source, destination };
    try std.testing.expectError(error.UnsupportedBody, lowerStatement(&summaries, &effect, @enumFromInt(2)));
    try std.testing.expectEqual(@as(usize, 0), effect.operations.items.len);
}
