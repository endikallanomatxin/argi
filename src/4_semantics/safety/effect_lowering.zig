//! Lower supported Semantic Graph operations into function-local effect operands.
const std = @import("std");
const relocation_semantics = @import("relocation_semantics.zig");
pub const Region = relocation_semantics.Region;
const Graph = @import("../global/graph.zig");

pub const RelocationSummary = struct {
    pub const Operation = union(enum) {
        stop,
        repeat_forever,
        move: struct { regions: [2]Region, site: ?Graph.GlobalNodeId = null },
        invalidate: struct { region: Region, site: Graph.GlobalNodeId },
        call: struct { summary: *const RelocationSummary, mapping: []const Region, site: ?Graph.GlobalNodeId = null },

        pub const Elementary = struct {
            instructions: relocation_semantics.Instructions,
            site: ?Graph.GlobalNodeId = null,
        };

        pub fn elementary(self: Operation) ?Elementary {
            return switch (self) {
                .call, .repeat_forever => null,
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
    pub const Publication = struct {
        context: *anyopaque,
        publish: *const fn (*anyopaque, *const RelocationSummary) anyerror!void,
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
        if (self.publication) |publication|
            try publication.publish(publication.context, summary);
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
    switch (try lowerRelocationBlock(summaries, &result, body, result.formals, &aliases)) {
        .next, .leave_function => {},
        .break_loop, .continue_loop => return error.UnsupportedBody,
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
            .stop, .repeat_forever => &.{},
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
        .stop, .repeat_forever => {},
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

const Flow = enum { next, leave_function, break_loop, continue_loop };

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
            const start = effect.operations.items.len;
            switch (try lowerRelocationBlock(summaries, effect, loop.body, formals, aliases)) {
                .break_loop => return .next,
                .leave_function => return .leave_function,
                .next, .continue_loop => {},
            }
            if (loop.control.increment) |increment| {
                if (try lowerRelocation(summaries, effect, increment, formals, aliases) != .next)
                    return error.UnsupportedBody;
            }
            // The body always reaches the backedge. Nothing in this
            // function can execute after the loop.
            try effect.operations.insert(allocator, start, .repeat_forever);
            effect.has_normal_exit = false;
            return .leave_function;
        },
        .break_statement => return .break_loop,
        .continue_statement => return .continue_loop,
        .abort_statement => {
            effect.has_normal_exit = false;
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
