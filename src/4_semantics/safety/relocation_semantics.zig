//! Ordered safety requirements and state updates of storage relocation.

pub const Region = enum(u32) { _ };
pub const State = enum(u1) { vacant, occupied };
pub const separation_step = std.math.maxInt(u32);
const std = @import("std");
const StorageRelation = @import("place.zig").StorageRelation;

pub const separation: StorageRelation = .overlap;

const Graph = @import("../global/graph.zig");

/// Resolve the two operands of the primitive in signature order.
pub fn resolveOperands(graph: *const Graph.GlobalSemanticGraph, call: @FieldType(@FieldType(Graph.Node, "content"), "function_call")) ![2]Graph.GlobalBindingId {
    if (call.callee_value != null or graph.function(call.callee).safety_primitive != .relocate)
        return error.UnsupportedBody;
    const input = graph.node(call.input).content;
    if (input != .struct_value_literal or input.struct_value_literal.fields.len != 2 or input.struct_value_literal.assumed_fields.len != 0)
        return error.UnsupportedBody;
    const start_index = input.struct_value_literal.fields.start;
    var bindings: [2]Graph.GlobalBindingId = undefined;
    for (graph.value_fields.items[start_index..][0..2], &bindings) |field, *binding| {
        const argument = graph.node(field.value).content;
        if (argument != .binding_use) return error.UnsupportedBody;
        binding.* = argument.binding_use;
    }
    return bindings;
}

pub const RelocationStep = struct {
    port: u1,
    action: union(enum) {
        require_write,
        require_separation: StorageRelation,
        require_occupancy: State,
        update: struct { value: State, retires_entry: bool = false },
    },
};

pub const initialize_destination: RelocationStep = .{ .port = 1, .action = .{ .update = .{ .value = .occupied } } };
pub const retire_source: RelocationStep = .{ .port = 0, .action = .{ .update = .{ .value = .vacant, .retires_entry = true } } };

pub const steps = [_]RelocationStep{
    .{ .port = 0, .action = .require_write },
    .{ .port = 1, .action = .require_write },
    .{ .port = 0, .action = .{ .require_separation = separation } },
    .{ .port = 0, .action = .{ .require_occupancy = .occupied } },
    .{ .port = 1, .action = .{ .require_occupancy = .vacant } },
    initialize_destination,
    retire_source,
};

const effect_block = @import("effect_block.zig");
pub const Instructions = struct {
    storage: [2 * steps.len]effect_block.Instruction = undefined,
    len: usize = 0,
};

pub fn retireObservation(region: u32) effect_block.Instruction {
    return .{ .operation = .{ .property = .{
        .target = .{ .region = region, .kind = .generation },
        .action = .fresh,
    } } };
}

pub fn instructions(operands: [2]u32) Instructions {
    var result: Instructions = .{};
    var emitted = std.ArrayList(effect_block.Instruction).initBuffer(&result.storage);
    for (steps) |step| {
        const region = operands[step.port];
        switch (step.action) {
            .require_separation => |relation| emitted.appendAssumeCapacity(.{
                .operation = .{ .require_separation = .{
                    .relation = relation,
                    .operands = .{
                        .{ .region = operands[0], .kind = .occupancy },
                        .{ .region = operands[1], .kind = .occupancy },
                    },
                } },
                .diagnostic = @enumFromInt(separation_step),
            }),
            .require_write => emitted.appendAssumeCapacity(.{
                .operation = .{ .property = .{ .target = .{ .region = region, .kind = .authority }, .action = .{ .require = true } } },
                .diagnostic = @enumFromInt(emitted.items.len),
            }),
            .require_occupancy => |expected| emitted.appendAssumeCapacity(.{
                .operation = .{ .property = .{ .target = .{ .region = region, .kind = .occupancy }, .action = .{ .require = expected == .occupied } } },
                .diagnostic = @enumFromInt(if (step.port == 0) source_occupancy_step else destination_occupancy_step),
            }),
            .update => |update| {
                emitted.appendAssumeCapacity(.{
                    .operation = .{ .property = .{ .target = .{ .region = region, .kind = .occupancy }, .action = .{ .set = update.value == .occupied } } },
                });
                emitted.appendAssumeCapacity(.{ .operation = .{ .property = .{
                    .target = .{ .region = region, .kind = .custody },
                    .source = if (update.value == .occupied) .{ .region = operands[0], .kind = .custody } else null,
                    .action = if (update.value == .occupied) .copy else .clear_custody,
                } } });
                if (update.retires_entry) emitted.appendAssumeCapacity(retireObservation(region));
            },
        }
    }
    result.len = emitted.items.len;
    return result;
}

pub fn invalidationInstructions(region: u32) Instructions {
    var result: Instructions = .{ .len = 3 };
    result.storage[0..3].* = .{
        .{ .operation = .{ .property = .{
            .target = .{ .region = region, .kind = .authority },
            .action = .{ .require = true },
        } }, .diagnostic = @enumFromInt(0) },
        .{ .operation = .{ .property = .{
            .target = .{ .region = region, .kind = .occupancy },
            .action = .{ .require = true },
        } }, .diagnostic = @enumFromInt(1) },
        retireObservation(region),
    };
    return result;
}

pub const source_occupancy_step: u32 = 3;
pub const destination_occupancy_step: u32 = 4;
pub const properties_per_region = 4;
pub fn regionPorts(region: u32) [properties_per_region]effect_block.Property {
    return .{
        .{ .region = region, .kind = .occupancy },
        .{ .region = region, .kind = .authority },
        .{ .region = region, .kind = .generation },
        .{ .region = region, .kind = .custody },
    };
}

pub const ports = regionPorts(0) ++ regionPorts(1);
fn portIndex(region: u32, kind: effect_block.Property.Kind) usize {
    for (ports, 0..) |port, index|
        if (port.region == region and port.kind == kind) return index;
    unreachable;
}

pub const destination_custody_port = portIndex(1, .custody);
pub const mapping = [_]u32{0} ** properties_per_region ++ [_]u32{1} ** properties_per_region;

pub fn publish(allocator: std.mem.Allocator) !@import("effect_summary.zig").EffectSummary {
    return publishRecipe(allocator, instructions(.{ 0, 1 }), &ports);
}

fn publishRecipe(allocator: std.mem.Allocator, recipe: Instructions, interface: []const effect_block.Property) !@import("effect_summary.zig").EffectSummary {
    const Stream = struct {
        recipe: Instructions,
        instruction: usize = 0,

        pub fn next(self: *@This(), _: std.mem.Allocator) !?effect_block.Instruction {
            if (self.instruction == self.recipe.len) return null;
            defer self.instruction += 1;
            return self.recipe.storage[self.instruction];
        }
    };
    var stream: Stream = .{ .recipe = recipe };
    return @import("effect_summary.zig").EffectSummary.publishInstructions(allocator, interface, &stream);
}

pub fn projectInvalidation(allocator: std.mem.Allocator) !PostState {
    const Summary = @import("effect_summary.zig").EffectSummary;
    const input = [_]Summary.Value{
        .{ .boolean = true },
        .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 0 } },
        .{ .custody = 0 },
    };
    var output: [input.len]Summary.Value = undefined;
    var effect = try publishRecipe(allocator, invalidationInstructions(0), &regionPorts(0));
    defer effect.deinit(allocator);
    const outcome = effect.execute(&.{ 0, 0, 0, 0 }, &input, &output, 1);
    // The production post-state preserves occupancy and custody and renews
    // storage. Reject drift from the shared recipe at the translation boundary.
    if (outcome != .normal or !output[0].boolean or !output[1].boolean or
        output[2].generation.invocation != 1 or output[3].custody != input[3].custody)
        return error.InvalidInvalidationEffect;
    return .{ .occupied = output[0].boolean, .custody_input = output[3].custody, .renews_generation = true };
}

pub const PostState = struct {
    occupied: bool,
    custody_input: ?u32,
    renews_generation: bool,
};

/// Project the normal exit for the valid entry of this primitive. The input
/// tokens name positions, while occupancy and authority satisfy the recipe.
pub fn projectPostStates(allocator: std.mem.Allocator) ![2]PostState {
    const Summary = @import("effect_summary.zig").EffectSummary;
    const Entry = struct {
        pub fn load(_: @This(), property: effect_block.Property) Summary.Value {
            return switch (property.kind) {
                .occupancy => .{ .boolean = property.region == 0 },
                .authority => .{ .boolean = true },
                .custody => .{ .custody = if (property.region == 0) property.region else null },
                .generation => .{ .generation = .{ .invocation = 0, .name = property.region } },
                else => unreachable,
            };
        }
    };
    var effect = try publish(allocator);
    defer effect.deinit(allocator);
    const input: Entry = .{};
    std.debug.assert(effect.checkEntry(&mapping, input, 1, null) == .normal);
    var result: [2]PostState = undefined;
    for (&result, 0..) |*post, index| {
        const region: u32 = @intCast(index);
        const generation_port = portIndex(region, .generation);
        const generation = effect.readExit(generation_port, &mapping, input, 1, null).generation;
        post.* = .{
            .occupied = effect.readExit(portIndex(region, .occupancy), &mapping, input, 1, null).boolean,
            .custody_input = effect.readExit(portIndex(region, .custody), &mapping, input, 1, null).custody,
            .renews_generation = generation.invocation == 1,
        };
    }
    return result;
}

test "sparse compositional graph transfers custody without renewing the resource identity" {
    const allocator = std.testing.allocator;
    const Summary = @import("effect_summary.zig").EffectSummary;
    try std.testing.expectEqualDeep([2]PostState{
        .{ .occupied = false, .custody_input = null, .renews_generation = true },
        .{ .occupied = true, .custody_input = 0, .renews_generation = false },
    }, try projectPostStates(allocator));
    var move = try publish(allocator);
    defer move.deinit(allocator);
    var round_trip = try move.thenBound(allocator, &move, &.{ 4, 5, 6, 7, 0, 1, 2, 3 });
    defer round_trip.deinit(allocator);

    const input = [_]Summary.Value{
        .{ .boolean = true },
        .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 1 } },
        .{ .custody = 42 },
        .{ .boolean = false },
        .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 2 } },
        .{ .custody = null },
    };
    var output: [input.len]Summary.Value = undefined;
    try std.testing.expectEqualDeep(Summary.Outcome.normal, try round_trip.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expectEqualDeep(input[3], output[3]);
    try std.testing.expectEqualDeep(input[7], output[7]);
    for ([_]usize{ 2, 6 }) |port|
        try std.testing.expect(!std.meta.eql(input[port], output[port]));
}

test "sparse compositional graph infinite relocation preserves second-iteration failures" {
    const allocator = std.testing.allocator;
    const Summary = @import("effect_summary.zig").EffectSummary;
    var body = try publish(allocator);
    defer body.deinit(allocator);
    var loop = try body.repeatForever(allocator);
    defer loop.deinit(allocator);
    const input = [_]Summary.Value{
        .{ .boolean = true },
        .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 1 } },
        .{ .custody = 42 },
        .{ .boolean = false },
        .{ .boolean = true },
        .{ .generation = .{ .invocation = 0, .name = 2 } },
        .{ .custody = null },
    };
    var output = input;
    try std.testing.expectEqualDeep(Summary.Outcome{ .failure = @enumFromInt(source_occupancy_step) }, try loop.executeChecked(allocator, &mapping, &input, &output, 1));
    try std.testing.expectEqualDeep(input, output);
    try std.testing.expect(!loop.has_normal_exit);
}
