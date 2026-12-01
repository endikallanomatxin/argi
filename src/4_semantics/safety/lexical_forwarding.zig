const std = @import("std");
const graph_mod = @import("../global/graph.zig");
const primitives = @import("../primitives/schema.zig");

// Exact identity is a lexical proof, not a consequence of may-dependencies.
// Each owning link must move. Reference forwarding may coexist with independent
// moved owners and operations that do not access its forwarding bindings.
// Changes to forwarding slots and alternate returns need stronger proofs.
/// A value-source link certified by a selected summary or checked projection.
/// Identity proofs must receive only identity links; containment proofs can also
/// receive checked derivations. This is never a source-level assertion.
pub const ForwardedCall = struct { call: graph_mod.GlobalNodeId, argument: graph_mod.GlobalNodeId };

pub fn proves(allocator: std.mem.Allocator, graph: *const graph_mod.GlobalSemanticGraph, function: graph_mod.Function, relation: primitives.MethodSafetyContract.Dependency, owning: bool) !bool {
    return provesWithCalls(allocator, graph, function, relation, owning, &.{});
}

pub fn provesWithCalls(allocator: std.mem.Allocator, graph: *const graph_mod.GlobalSemanticGraph, function: graph_mod.Function, relation: primitives.MethodSafetyContract.Dependency, owning: bool, calls: []const ForwardedCall) !bool {
    return provesWithDataEffects(allocator, graph, function, relation, owning, calls, &.{});
}

/// The input statements have been proved to preserve the owner representation.
pub fn provesWithDataEffects(allocator: std.mem.Allocator, graph: *const graph_mod.GlobalSemanticGraph, function: graph_mod.Function, relation: primitives.MethodSafetyContract.Dependency, owning: bool, calls: []const ForwardedCall, data_effects: []const graph_mod.GlobalNodeId) !bool {
    const block = graph.blocks.items[@intFromEnum(function.body orelse return false)];
    if (relation.input_index >= function.input_bindings.len or relation.output_index >= function.output_bindings.len) return false;
    const input = graph.binding_refs.items[function.input_bindings.start + relation.input_index];
    const output = graph.binding_refs.items[function.output_bindings.start + relation.output_index];
    if (!owning and graph.binding(input).mutability != .constant) return false;
    var links = std.array_list.Managed(graph_mod.GlobalBindingId).init(allocator);
    defer links.deinit();
    try links.append(input);
    var assigned = false;
    const nodes = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
    for (nodes) |id| switch (graph.node(id).content) {
        .binding_declaration => |binding| {
            const record = graph.binding(binding);
            if (record.deferred_initialization or binding == output or linksContains(links.items, binding)) return false;
            const initializer = record.initialization orelse return false;
            if (!isForwardingLink(graph, initializer, links.items, owning, calls)) {
                if (owning) {
                    if (!containsNode(data_effects, id)) return false;
                } else if (!independentMove(graph, initializer, links.items, output)) return false;
                continue;
            }
            try links.append(binding);
        },
        .assignment => |assignment| {
            if (assignment.binding != output or assigned) return false;
            if (!isForwardingLink(graph, assignment.value, links.items, owning, calls)) return false;
            assigned = true;
        },
        .if_statement => |branch| {
            if (!owning) {
                if (!independentExpression(graph, id, links.items, output, 0)) return false;
                continue;
            }
            if (assigned or !independentExpression(graph, branch.condition, links.items, output, 0)) return false;
            const alternative = branch.else_block orelse return false;
            if (!branchMovesToOutput(graph, branch.then_block, output, links.items, calls) or
                !branchMovesToOutput(graph, alternative, output, links.items, calls)) return false;
            assigned = true;
        },
        .auto_deinit_binding => {
            if (!owning and !independentExpression(graph, id, links.items, output, 0)) return false;
        },
        .return_statement => |ret| return ret.expression == null and assigned,
        else => if (owning) {
            if (!containsNode(data_effects, id)) return false;
        } else if (!independentExpression(graph, id, links.items, output, 0)) return false,
    };
    if (block.ret_val) |tail| {
        if (!containsNode(nodes, tail) and
            (if (owning) !containsNode(data_effects, tail) else !independentExpression(graph, tail, links.items, output, 0))) return false;
    }
    return assigned;
}

/// Certify that a field of a by-value record result preserves one
/// immutable native unsigned input on every normal return. This is a
/// scalar identity fact and has no occupancy or provenance implication.
pub fn provesUnsignedField(
    allocator: std.mem.Allocator,
    graph: *const graph_mod.GlobalSemanticGraph,
    function: graph_mod.Function,
    input_index: usize,
    output_index: usize,
    field_index: usize,
) !bool {
    const types = @import("../global/types.zig");
    const block = graph.blocks.items[@intFromEnum(function.body orelse return false)];
    if (input_index >= function.input_bindings.len or output_index >= function.output_bindings.len) return false;
    const input = graph.binding_refs.items[function.input_bindings.start + input_index];
    const output = graph.binding_refs.items[function.output_bindings.start + output_index];
    if (graph.binding(input).mutability != .constant or !types.isBuiltin(graph, graph.binding(input).ty, .UIntNative)) return false;
    const ty = graph.binding(output).ty;
    if (types.isCUnion(graph, ty)) return false;
    const fields = types.fields(graph, ty) orelse return false;
    if (field_index >= fields.len) return false;
    const field = graph.fields.items[fields.start + field_index];
    if (!types.isBuiltin(graph, field.ty, .UIntNative)) return false;
    const name = graph.text(field.name);
    var links: std.ArrayList(graph_mod.GlobalBindingId) = .empty;
    defer links.deinit(allocator);
    try links.append(allocator, input);
    var assigned = false;
    const nodes = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
    for (nodes) |id| {
        const statement = graph.node(id).content;
        switch (statement) {
            .binding_declaration => |binding| {
                if (!independentExpression(graph, id, &.{}, output, 0)) return false;
                const local = graph.binding(binding);
                if (local.mutability == .constant and !local.deferred_initialization) {
                    if (local.initialization) |initializer| {
                        if (isForwardingLink(graph, initializer, links.items, false, &.{}))
                            try links.append(allocator, binding);
                    }
                }
            },
            .assignment => |assignment| {
                if (assignment.binding != output or assigned) return false;
                const literal = graph.node(assignment.value).content;
                if (literal != .struct_value_literal or !independentExpression(graph, assignment.value, &.{}, output, 0)) return false;
                const values = literal.struct_value_literal.fields;
                const value = for (graph.value_fields.items[values.start..][0..values.len]) |item| {
                    if (std.mem.eql(u8, graph.text(item.name), name)) break item.value;
                } else return false;
                if (!isForwardingLink(graph, value, links.items, false, &.{})) return false;
                assigned = true;
            },
            .return_statement => |ret| return ret.expression == null and ret.cleanup.len == 0 and assigned,
            else => if (!independentExpression(graph, id, &.{}, output, 0)) return false,
        }
    }
    if (block.ret_val) |tail| {
        if (!containsNode(nodes, tail) and !independentExpression(graph, tail, &.{}, output, 0)) return false;
    }
    return assigned;
}

/// Adjacency is a cheap certificate that no independent statement
/// effect needs to be composed between two sequential operations.
pub fn consecutiveStatements(
    graph: *const graph_mod.GlobalSemanticGraph,
    body: graph_mod.GlobalBlockId,
    first: graph_mod.GlobalNodeId,
    second: graph_mod.GlobalNodeId,
) bool {
    const block = graph.blocks.items[@intFromEnum(body)];
    const statements = graph.node_refs.items[block.nodes.start..][0..block.nodes.len];
    const index = std.mem.indexOfScalar(graph_mod.GlobalNodeId, statements, first) orelse return false;
    return index + 1 < statements.len and statements[index + 1] == second;
}

/// Recover a local initializer when the binding cannot be rewritten or
/// escape between its declaration and the consuming statement.
pub fn initializerBeforeUse(
    graph: *const graph_mod.GlobalSemanticGraph,
    body: graph_mod.GlobalBlockId,
    consumer: graph_mod.GlobalNodeId,
    binding: graph_mod.GlobalBindingId,
) ?graph_mod.GlobalNodeId {
    const local = graph.binding(binding);
    if (local.deferred_initialization) return null;
    const initializer = local.initialization orelse return null;
    const block = graph.blocks.items[@intFromEnum(body)];
    var declared = false;
    for (graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |id| {
        if (id == consumer) return if (declared) initializer else null;
        const node = graph.node(id).content;
        if (!declared) {
            declared = node == .binding_declaration and node.binding_declaration == binding;
            continue;
        }
        if (!independentExpression(graph, id, &.{}, binding, 0) and
            !passesBindingByValue(graph, id, binding)) return null;
    }
    return null;
}

/// A direct argument can transport the stored value without exposing its
/// binding slot. Callee effects on the referent are analyzed separately.
fn passesBindingByValue(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalNodeId, binding: graph_mod.GlobalBindingId) bool {
    const node = graph.node(id).content;
    if (node != .function_call or node.function_call.callee_value != null) return false;
    const input = graph.node(node.function_call.input).content;
    if (input != .struct_value_literal or input.struct_value_literal.assumed_fields.len != 0) return false;
    const fields = input.struct_value_literal.fields;
    for (graph.value_fields.items[fields.start..][0..fields.len]) |field| {
        const value = graph.node(field.value).content;
        if (value == .binding_use and value.binding_use == binding) continue;
        if (!independentExpression(graph, field.value, &.{}, binding, 0)) return false;
    }
    return true;
}

/// Recover the actual argument whose evaluated value was copied into
/// a returned record field. The caller still has to analyze the
/// constructor call and preserve the argument snapshot at its site.
pub fn forwardedUnsignedArgument(
    allocator: std.mem.Allocator,
    graph: *const graph_mod.GlobalSemanticGraph,
    body: graph_mod.GlobalBlockId,
    consumer: graph_mod.GlobalNodeId,
    record: graph_mod.GlobalNodeId,
    field: usize,
) !?graph_mod.GlobalNodeId {
    var value = graph.node(record).content;
    if (value == .binding_use) {
        const initializer = initializerBeforeUse(graph, body, consumer, value.binding_use) orelse return null;
        value = graph.node(initializer).content;
    }
    var output: usize = 0;
    if (value == .struct_field_access) {
        output = value.struct_field_access.field_index;
        value = graph.node(value.struct_field_access.value).content;
    }
    if (value != .function_call or value.function_call.callee_value != null or
        @intFromEnum(value.function_call.callee) >= graph.functions.items.len) return null;
    const callee = graph.function(value.function_call.callee);
    if (callee.output_bindings.len != 1) return null;
    const input = graph.node(value.function_call.input).content;
    // The forwarded formal must have an explicit named actual. Other
    // assumed arguments carry no evidence for this value identity.
    if (input != .struct_value_literal) return null;
    const actuals = input.struct_value_literal.fields;
    const formals = graph.binding_refs.items[callee.input_bindings.start..][0..callee.input_bindings.len];
    for (formals, 0..) |formal, index| {
        if (!try provesUnsignedField(allocator, graph, callee, index, output, field)) continue;
        const name = graph.text(graph.binding(formal).name);
        for (graph.value_fields.items[actuals.start..][0..actuals.len]) |argument| {
            if (std.mem.eql(u8, name, graph.text(argument.name))) return argument.value;
        }
    }
    return null;
}

fn branchMovesToOutput(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalBlockId, output: graph_mod.GlobalBindingId, links: []const graph_mod.GlobalBindingId, calls: []const ForwardedCall) bool {
    const block = graph.blocks.items[@intFromEnum(id)];
    if (block.nodes.len != 1) return false;
    const node = graph.node_refs.items[block.nodes.start];
    if (block.ret_val != null and block.ret_val.? != node) return false;
    const content = graph.node(node).content;
    return content == .assignment and content.assignment.binding == output and
        isForwardingLink(graph, content.assignment.value, links, true, calls);
}

// Other input accesses may mutate their referents, but cannot change the
// reference value stored in an immutable forwarding binding. Reject any access
// to a forwarding slot or output rather than treating may-dependencies as identity.
fn independentExpression(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalNodeId, links: []const graph_mod.GlobalBindingId, output: graph_mod.GlobalBindingId, depth: usize) bool {
    if (depth > 128) return false;
    return switch (graph.node(id).content) {
        .binding_use => |binding| binding != output and !linksContains(links, binding),
        .binding_declaration => |binding| blk: {
            if (binding == output or linksContains(links, binding)) break :blk false;
            break :blk if (graph.binding(binding).initialization) |value| independentExpression(graph, value, links, output, depth + 1) else true;
        },
        .assignment => |value| value.binding != output and !linksContains(links, value.binding) and independentExpression(graph, value.value, links, output, depth + 1),
        .return_statement, .error_propagation => false,
        .code_block, .value_sequence, .replacement => |body| independentBlock(graph, body, links, output, depth + 1),
        .if_statement => |value| independentExpression(graph, value.condition, links, output, depth + 1) and
            independentBlock(graph, value.then_block, links, output, depth + 1) and
            (if (value.else_block) |body| independentBlock(graph, body, links, output, depth + 1) else true),
        .while_statement => |value| independentExpression(graph, value.condition, links, output, depth + 1) and independentBlock(graph, value.body, links, output, depth + 1),
        .for_statement, .switch_statement, .virtual_call, .nullable_unwrap_or => false,
        .auto_deinit_binding => |index| blk: {
            const cleanup = graph.auto_deinits.items[@intFromEnum(index)];
            if (cleanup.ownerBinding()) |binding| if (binding == output or linksContains(links, binding)) break :blk false;
            if (cleanup.targetNode()) |target| if (!independentExpression(graph, target, links, output, depth + 1)) break :blk false;
            if (cleanup.input) |input| if (!independentExpression(graph, input, links, output, depth + 1)) break :blk false;
            break :blk independentCleanupFields(graph, cleanup.fields, links, output, depth + 1);
        },
        .struct_value_literal => |literal| blk: {
            for ([_]@TypeOf(literal.fields){ literal.fields, literal.assumed_fields }) |fields| {
                for (graph.value_fields.items[fields.start..][0..fields.len]) |field|
                    if (!independentExpression(graph, field.value, links, output, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        inline .list_literal, .array_literal => |literal| blk: {
            for (graph.node_refs.items[literal.elements.start..][0..literal.elements.len]) |child|
                if (!independentExpression(graph, child, links, output, depth + 1)) break :blk false;
            break :blk true;
        },
        else => |content| independentOperands(graph, content, links, output, depth + 1),
    };
}

fn independentBlock(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalBlockId, links: []const graph_mod.GlobalBindingId, output: graph_mod.GlobalBindingId, depth: usize) bool {
    if (depth > 128) return false;
    const block = graph.blocks.items[@intFromEnum(id)];
    for (graph.node_refs.items[block.nodes.start..][0..block.nodes.len]) |node|
        if (!independentExpression(graph, node, links, output, depth + 1)) return false;
    return if (block.ret_val) |value| independentExpression(graph, value, links, output, depth + 1) else true;
}

fn independentCleanupFields(graph: *const graph_mod.GlobalSemanticGraph, fields: primitives.Range(graph_mod.GlobalAutoDeinitFieldId), links: []const graph_mod.GlobalBindingId, output: graph_mod.GlobalBindingId, depth: usize) bool {
    if (depth > 128) return false;
    for (graph.auto_deinit_fields.items[fields.start..][0..fields.len]) |field| {
        if (field.input) |input| if (!independentExpression(graph, input, links, output, depth + 1)) return false;
        if (!independentCleanupFields(graph, field.fields, links, output, depth + 1)) return false;
    }
    return true;
}

fn independentOperands(graph: *const graph_mod.GlobalSemanticGraph, value: anytype, links: []const graph_mod.GlobalBindingId, output: graph_mod.GlobalBindingId, depth: usize) bool {
    if (@TypeOf(value) == graph_mod.GlobalNodeId) return independentExpression(graph, value, links, output, depth);
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |child| independentOperands(graph, child, links, output, depth) else true,
        .@"struct" => |info| blk: {
            inline for (info.fields) |field| if (!independentOperands(graph, @field(value, field.name), links, output, depth)) break :blk false;
            break :blk true;
        },
        .@"union" => switch (value) {
            inline else => |child| independentOperands(graph, child, links, output, depth),
        },
        else => true,
    };
}

fn containsNode(nodes: []const graph_mod.GlobalNodeId, id: graph_mod.GlobalNodeId) bool {
    return std.mem.indexOfScalar(graph_mod.GlobalNodeId, nodes, id) != null;
}

fn linksContains(links: []const graph_mod.GlobalBindingId, binding: graph_mod.GlobalBindingId) bool {
    return std.mem.indexOfScalar(graph_mod.GlobalBindingId, links, binding) != null;
}

fn isForwardingLink(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalNodeId, links: []const graph_mod.GlobalBindingId, owning: bool, calls: []const ForwardedCall) bool {
    var current = id;
    // Compose only the certified links supplied by the caller. The terminal
    // expression of an owning chain must still move its source.
    for (0..calls.len + 1) |_| {
        const argument = for (calls) |call| {
            if (call.call == current) break call.argument;
        } else break;
        current = argument;
    }
    var expression = graph.node(current).content;
    if (owning) {
        if (expression != .move_value) return false;
        expression = graph.node(expression.move_value).content;
    }
    return expression == .binding_use and linksContains(links, expression.binding_use);
}

fn independentMove(graph: *const graph_mod.GlobalSemanticGraph, id: graph_mod.GlobalNodeId, links: []const graph_mod.GlobalBindingId, output: graph_mod.GlobalBindingId) bool {
    const expression = graph.node(id).content;
    if (expression != .move_value) return false;
    const moved = graph.node(expression.move_value).content;
    return moved == .binding_use and moved.binding_use != output and !linksContains(links, moved.binding_use);
}

test "reference forwarding permits independent moved owners without consuming its source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .Int32 },
        .{ .pointer = .{ .child = @enumFromInt(0), .mutability = .read_write } },
    });
    for (0..4) |index| try graph.bindings.append(a, .{
        .name = .{ .start = 0, .len = 0 },
        .source = source,
        .ty = if (index < 2) @enumFromInt(1) else @enumFromInt(0),
        .mutability = if (index == 1) .variable else .constant,
        .initialization = if (index == 3) @enumFromInt(1) else null,
    });
    try graph.binding_refs.appendSlice(a, &.{ @enumFromInt(0), @enumFromInt(2), @enumFromInt(1) });
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = @enumFromInt(0), .content = .{ .binding_use = @enumFromInt(2) } },
        .{ .source = source, .ty = @enumFromInt(0), .content = .{ .move_value = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = @enumFromInt(3) } },
        .{ .source = source, .ty = @enumFromInt(1), .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = @enumFromInt(1), .value = @enumFromInt(3) } } },
        .{ .source = source, .ty = @enumFromInt(1), .content = .{ .move_value = @enumFromInt(3) } },
    });
    try graph.node_refs.appendSlice(a, &.{ @enumFromInt(2), @enumFromInt(4) });
    try graph.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 2 } });
    const function: graph_mod.Function = .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 2 },
        .output = .{ .start = 2, .len = 1 },
        .input_bindings = .{ .start = 0, .len = 2 },
        .output_bindings = .{ .start = 2, .len = 1 },
        .body = @enumFromInt(0),
    };
    const relation: primitives.MethodSafetyContract.Dependency = .{ .input_index = 0, .output_index = 0 };
    try std.testing.expect(try proves(a, &graph, function, relation, false));
    try std.testing.expect(!try proves(a, &graph, function, relation, true));
    try graph.nodes.append(a, .{ .source = source, .ty = @enumFromInt(1), .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = @enumFromInt(3) } } });
    graph.nodes.items[4].content.assignment.value = @enumFromInt(6);
    // The lexical verifier consumes a supplied verified call relation; missing,
    // wrong-source and cyclic metadata cannot prove identity.
    try std.testing.expect(!try proves(a, &graph, function, relation, false));
    try std.testing.expect(try provesWithCalls(a, &graph, function, relation, false, &.{.{ .call = @enumFromInt(6), .argument = @enumFromInt(3) }}));
    try std.testing.expect(!try provesWithCalls(a, &graph, function, relation, false, &.{.{ .call = @enumFromInt(6), .argument = @enumFromInt(0) }}));
    try std.testing.expect(!try provesWithCalls(a, &graph, function, relation, false, &.{.{ .call = @enumFromInt(6), .argument = @enumFromInt(6) }}));
    graph.nodes.items[4].content.assignment.value = @enumFromInt(3);
    graph.bindings.items[3].initialization = @enumFromInt(5);
    try std.testing.expect(!try proves(a, &graph, function, relation, false));

    graph.blocks.items[0].nodes = .{ .start = 1, .len = 1 };
    graph.nodes.items[4].content.assignment.value = @enumFromInt(6);
    try std.testing.expect(!try proves(a, &graph, function, relation, true));
    try std.testing.expect(!try provesWithCalls(a, &graph, function, relation, true, &.{.{ .call = @enumFromInt(6), .argument = @enumFromInt(3) }}));
    try std.testing.expect(try provesWithCalls(a, &graph, function, relation, true, &.{.{ .call = @enumFromInt(6), .argument = @enumFromInt(5) }}));

    graph.nodes.items[4].content.assignment.value = @enumFromInt(5);
    try graph.blocks.append(a, graph.blocks.items[0]);
    try graph.blocks.append(a, graph.blocks.items[0]);
    try graph.nodes.append(a, .{ .source = source, .ty = null, .content = .{ .if_statement = .{
        .condition = @enumFromInt(0),
        .then_block = @enumFromInt(1),
        .else_block = @enumFromInt(2),
    } } });
    graph.node_refs.items[0] = @enumFromInt(7);
    graph.blocks.items[0].nodes = .{ .start = 0, .len = 1 };
    try std.testing.expect(try proves(a, &graph, function, relation, true));
    graph.blocks.items[0].ret_val = @enumFromInt(7);
    try std.testing.expect(try proves(a, &graph, function, relation, true));
    graph.blocks.items[0].ret_val = @enumFromInt(5);
    try std.testing.expect(!try proves(a, &graph, function, relation, true));
    graph.blocks.items[0].ret_val = null;
    graph.nodes.items[7].content.if_statement.condition = @enumFromInt(3);
    try std.testing.expect(!try proves(a, &graph, function, relation, true));
}

test "safety unsigned field forwarding distinguishes a copied input from a replacement" {
    const a = std.testing.allocator;
    var graph: graph_mod.GlobalSemanticGraph = .{};
    defer graph.deinit(a);
    const source: primitives.SourceRef = .{ .file_index = 0, .offset = 0 };
    const name = try graph.addString(a, "position");
    try graph.types.appendSlice(a, &.{
        .{ .builtin = .UIntNative },
        .{ .structural = .{ .fields = .{ .start = 0, .len = 1 } } },
    });
    try graph.fields.append(a, .{ .name = name, .source = source, .ty = @enumFromInt(0) });
    try graph.bindings.appendSlice(a, &.{
        .{ .name = name, .source = source, .ty = @enumFromInt(0), .mutability = .constant },
        .{ .name = name, .source = source, .ty = @enumFromInt(1), .mutability = .variable },
    });
    try graph.binding_refs.appendSlice(a, &.{ @enumFromInt(0), @enumFromInt(1) });
    try graph.value_fields.append(a, .{ .name = name, .value = @enumFromInt(0) });
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = @enumFromInt(0), .content = .{ .binding_use = @enumFromInt(0) } },
        .{ .source = source, .ty = @enumFromInt(1), .content = .{ .struct_value_literal = .{ .fields = .{ .start = 0, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = @enumFromInt(1), .value = @enumFromInt(1) } } },
    });
    try graph.node_refs.append(a, @enumFromInt(2));
    try graph.blocks.append(a, .{ .nodes = .{ .start = 0, .len = 1 } });
    const function: graph_mod.Function = .{
        .declaration = @enumFromInt(0),
        .input = .{ .start = 0, .len = 1 },
        .output = .{ .start = 0, .len = 1 },
        .input_bindings = .{ .start = 0, .len = 1 },
        .output_bindings = .{ .start = 1, .len = 1 },
        .body = @enumFromInt(0),
    };
    try std.testing.expect(try provesUnsignedField(a, &graph, function, 0, 0, 0));
    graph.nodes.items[0].content = .{ .int_literal = 0 };
    try std.testing.expect(!try provesUnsignedField(a, &graph, function, 0, 0, 0));

    // A mutable local can stand for the evaluated initializer until
    // another statement can rebind it or expose its storage.
    const local: graph_mod.GlobalBindingId = @enumFromInt(graph.bindings.items.len);
    try graph.bindings.append(a, .{
        .name = name,
        .source = source,
        .ty = @enumFromInt(0),
        .mutability = .variable,
        .initialization = @enumFromInt(0),
    });
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .binding_declaration = local } },
        .{ .source = source, .ty = null, .content = .{ .assignment = .{ .binding = local, .value = @enumFromInt(0) } } },
    });
    try graph.node_refs.appendSlice(a, &.{ @enumFromInt(3), @enumFromInt(2), @enumFromInt(4), @enumFromInt(2) });
    graph.blocks.items[0].nodes = .{ .start = 1, .len = 2 };
    try std.testing.expect(consecutiveStatements(&graph, @enumFromInt(0), @enumFromInt(3), @enumFromInt(2)));
    try std.testing.expectEqual(@as(?graph_mod.GlobalNodeId, @enumFromInt(0)), initializerBeforeUse(&graph, @enumFromInt(0), @enumFromInt(2), local));
    graph.node_refs.items[2] = @enumFromInt(4);
    graph.node_refs.items[3] = @enumFromInt(2);
    graph.blocks.items[0].nodes.len = 3;
    try std.testing.expect(!consecutiveStatements(&graph, @enumFromInt(0), @enumFromInt(3), @enumFromInt(2)));
    try std.testing.expectEqual(null, initializerBeforeUse(&graph, @enumFromInt(0), @enumFromInt(2), local));

    const values: u32 = @intCast(graph.value_fields.items.len);
    try graph.value_fields.append(a, .{ .name = name, .value = @enumFromInt(5) });
    try graph.nodes.appendSlice(a, &.{
        .{ .source = source, .ty = null, .content = .{ .binding_use = local } },
        .{ .source = source, .ty = null, .content = .{ .struct_value_literal = .{ .fields = .{ .start = values, .len = 1 } } } },
        .{ .source = source, .ty = null, .content = .{ .function_call = .{ .callee = @enumFromInt(0), .input = @enumFromInt(6) } } },
        .{ .source = source, .ty = null, .content = .{ .address_of = @enumFromInt(5) } },
    });
    graph.node_refs.items[2] = @enumFromInt(7);
    try std.testing.expectEqual(@as(?graph_mod.GlobalNodeId, @enumFromInt(0)), initializerBeforeUse(&graph, @enumFromInt(0), @enumFromInt(2), local));
    graph.value_fields.items[values].value = @enumFromInt(8);
    try std.testing.expectEqual(null, initializerBeforeUse(&graph, @enumFromInt(0), @enumFromInt(2), local));
    graph.nodes.items[6].content.struct_value_literal.fields = .{ .start = values, .len = 0 };
    graph.nodes.items[6].content.struct_value_literal.assumed_fields = .{ .start = values, .len = 1 };
    try std.testing.expectEqual(null, initializerBeforeUse(&graph, @enumFromInt(0), @enumFromInt(2), local));
}
