//! Ordered safety requirements and state updates of storage relocation.

pub const Region = enum(u32) { _ };
pub const State = enum(u1) { vacant, occupied };
pub const separation_step = std.math.maxInt(u32);
const std = @import("std");
const StorageRelation = @import("place.zig").StorageRelation;

pub const separation: StorageRelation = .overlap;

const Graph = @import("../global/graph.zig");

const Call = @FieldType(@FieldType(Graph.Node, "content"), "function_call");

/// The global graph stores primitive arguments in signature order.
pub fn operandExpressions(graph: *const Graph.GlobalSemanticGraph, call: Call) ![2]Graph.GlobalNodeId {
    if (call.callee_value != null or graph.function(call.callee).safety_primitive != .relocate)
        return error.UnsupportedBody;
    const input = graph.node(call.input).content;
    if (input != .struct_value_literal or input.struct_value_literal.fields.len != 2 or input.struct_value_literal.assumed_fields.len != 0)
        return error.UnsupportedBody;
    const fields = graph.value_fields.items[input.struct_value_literal.fields.start..][0..2];
    return .{ fields[0].value, fields[1].value };
}

pub fn resolveOperands(graph: *const Graph.GlobalSemanticGraph, call: Call) ![2]Graph.GlobalBindingId {
    var bindings: [2]Graph.GlobalBindingId = undefined;
    for (try operandExpressions(graph, call), &bindings) |site, *binding| {
        const argument = graph.node(site).content;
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

const elementary = @import("effect_instruction.zig");
pub const Instructions = struct {
    storage: [2 * steps.len + 2]elementary.Instruction = undefined,
    len: usize = 0,
};

pub fn retireObservation(region: u32) elementary.Instruction {
    return .{ .operation = .{ .property = .{
        .target = .{ .region = region, .kind = .generation },
        .action = .fresh,
    } } };
}

pub fn instructions(operands: [2]u32) Instructions {
    return transfer(operands, false);
}

fn transfer(operands: [2]u32, owns: bool) Instructions {
    var result: Instructions = .{};
    var emitted = std.ArrayList(elementary.Instruction).initBuffer(&result.storage);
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
            .require_occupancy => |expected| {
                const occupancy: elementary.Instruction = .{
                    .operation = .{ .property = .{ .target = .{ .region = region, .kind = .occupancy }, .action = .{ .require = expected == .occupied } } },
                    .diagnostic = @enumFromInt(if (step.port == 0) source_occupancy_step else destination_occupancy_step),
                };
                emitted.appendAssumeCapacity(occupancy);
                if (owns) emitted.appendAssumeCapacity(.{
                    .operation = .{ .property = .{ .target = .{ .region = region, .kind = .custody }, .action = .{ .require_available = expected == .occupied } } },
                    .diagnostic = occupancy.diagnostic,
                });
            },
            .update => |update| {
                emitted.appendAssumeCapacity(.{
                    .operation = .{ .property = .{ .target = .{ .region = region, .kind = .occupancy }, .action = .{ .set = update.value == .occupied } } },
                });
                if (update.value == .occupied) emitted.appendAssumeCapacity(.{
                    .operation = .{ .property = .{
                        .target = .{ .region = region, .kind = .custody },
                        .source = .{ .region = operands[0], .kind = .custody },
                        .action = .move_linear,
                    } },
                    .diagnostic = @enumFromInt(destination_occupancy_step),
                });
                if (update.retires_entry) emitted.appendAssumeCapacity(retireObservation(region));
            },
        }
    }
    result.len = emitted.items.len;
    return result;
}

pub const source_generation_step = std.math.maxInt(u32) - 6;
pub const invalidation_generation_step = std.math.maxInt(u32) - 7;
pub const destination_backing_step = std.math.maxInt(u32) - 8;

pub const source_backing_step = std.math.maxInt(u32) - 9;
pub const invalidation_backing_step = std.math.maxInt(u32) - 10;

pub fn requireLiveBacking(region: u32) elementary.Instruction.PropertyOperation {
    return .{ .target = .{ .region = region, .kind = .backing_valid }, .action = .{ .require = true } };
}

pub fn requireObservedGeneration(region: u32, observation: elementary.Property) elementary.Instruction.PropertyOperation {
    return .{
        .target = .{ .region = region, .kind = .generation },
        .other = observation,
        .action = .{ .require_identity = true },
    };
}

pub fn observedRelocation(operands: [2]u32, observations: [2]elementary.Property, owns: bool) Instructions {
    const base = transfer(operands, owns);
    var result: Instructions = .{ .len = base.len + 4 };
    result.storage[0..3].* = .{
        .{ .operation = .{ .property = requireLiveBacking(operands[0]) }, .diagnostic = @enumFromInt(source_backing_step) },
        .{ .operation = .{ .property = requireObservedGeneration(operands[0], observations[0]) }, .diagnostic = @enumFromInt(source_generation_step) },
        .{ .operation = .{ .property = requireLiveBacking(operands[1]) }, .diagnostic = @enumFromInt(destination_backing_step) },
    };
    @memcpy(result.storage[3..][0..base.len], base.storage[0..base.len]);
    // The destination is vacant and this exact observation is selected
    // for initialization. Other observations retain their old snapshots.
    result.storage[base.len + 3] = .{ .operation = .{ .property = .{
        .target = observations[1],
        .source = .{ .region = operands[1], .kind = .generation },
        .action = .copy,
    } } };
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

pub fn observedInvalidation(region: u32, observation: elementary.Property) Instructions {
    const base = invalidationInstructions(region);
    var result: Instructions = .{ .len = base.len + 2 };
    result.storage[0..2].* = .{
        .{ .operation = .{ .property = requireLiveBacking(region) }, .diagnostic = @enumFromInt(invalidation_backing_step) },
        .{ .operation = .{ .property = requireObservedGeneration(region, observation) }, .diagnostic = @enumFromInt(invalidation_generation_step) },
    };
    @memcpy(result.storage[2..][0..base.len], base.storage[0..base.len]);
    return result;
}

pub const source_occupancy_step: u32 = 3;
pub const destination_occupancy_step: u32 = 4;
pub const properties_per_region = 4;
pub fn regionPorts(region: u32) [properties_per_region]elementary.Property {
    return .{
        .{ .region = region, .kind = .occupancy },
        .{ .region = region, .kind = .authority },
        .{ .region = region, .kind = .generation },
        .{ .region = region, .kind = .custody },
    };
}

pub const ports = regionPorts(0) ++ regionPorts(1);
pub const mapping = [_]u32{0} ** properties_per_region ++ [_]u32{1} ** properties_per_region;

pub fn publish(allocator: std.mem.Allocator) !@import("effect_summary.zig").EffectSummary {
    return publishRecipe(allocator, instructions(.{ 0, 1 }), &ports);
}

fn publishRecipe(allocator: std.mem.Allocator, recipe: Instructions, interface: []const elementary.Property) !@import("effect_summary.zig").EffectSummary {
    var stream: elementary.Instruction.Cursor = .{ .remaining = recipe.storage[0..recipe.len] };
    return @import("effect_summary.zig").EffectSummary.publishInstructions(allocator, interface, &stream);
}

pub fn projectInvalidation(allocator: std.mem.Allocator) !PostState {
    const interface = regionPorts(0);
    const binding = [_]u32{0} ** properties_per_region;
    var effect = try publishRecipe(allocator, invalidationInstructions(0), &interface);
    defer effect.deinit(allocator);
    const requirements = [_]EffectSummary.EntryRequirement{
        .{ .property = interface[1], .expected = true },
        .{ .property = interface[0], .expected = true },
    };
    if (!effect.matchesEntryRequirements(&requirements)) return error.InvalidInvalidationEffect;
    const authority = effect.exitLeaf(1, &binding, null) orelse return error.InvalidInvalidationEffect;
    if (!((authority == .entry and std.meta.eql(authority.entry, interface[1])) or
        (authority == .boolean and authority.boolean))) return error.InvalidInvalidationEffect;
    const post = try projectRegionPostState(&effect, 0, &binding, null, true);
    if (!post.occupied or !post.renews_generation or post.custody_input != 0) return error.InvalidInvalidationEffect;
    return post;
}

pub const PostState = struct {
    occupied: bool,
    custody_input: ?u32,
    renews_generation: bool,
};

/// Project the normal exits for separated storage. The production boundary
/// checks authority, separation and occupancy before using this projection.
pub fn projectPostStates(allocator: std.mem.Allocator) ![2]PostState {
    var effect = try publish(allocator);
    defer effect.deinit(allocator);
    return projectBoundPostStates(&effect, &mapping, null);
}

const EffectSummary = @import("effect_summary.zig").EffectSummary;

pub fn projectBoundPostStates(effect: *const EffectSummary, binding: []const u32, overlap: ?EffectSummary.StorageOverlap) ![2]PostState {
    return .{
        try projectRegionPostState(effect, 0, binding, overlap, null),
        try projectRegionPostState(effect, 1, binding, overlap, null),
    };
}

fn projectRegionPostState(
    effect: *const EffectSummary,
    region: u32,
    binding: []const u32,
    overlap: ?EffectSummary.StorageOverlap,
    entry_occupied: ?bool,
) !PostState {
    const offset = region * properties_per_region;
    const occupancy = effect.exitLeaf(offset, binding, overlap) orelse return error.InvalidRelocationEffect;
    const generation = effect.exitLeaf(offset + 2, binding, overlap) orelse return error.InvalidRelocationEffect;
    const custody = effect.exitLeaf(offset + 3, binding, overlap) orelse return error.InvalidRelocationEffect;
    return .{
        .occupied = switch (occupancy) {
            .boolean => |occupied| occupied,
            .entry => |property| if (property.kind == .occupancy and property.region == region)
                entry_occupied orelse return error.InvalidRelocationEffect
            else
                return error.InvalidRelocationEffect,
            else => return error.InvalidRelocationEffect,
        },
        .custody_input = switch (custody) {
            .vacant_custody => null,
            .entry => |property| if (property.kind == .custody) property.region else return error.InvalidRelocationEffect,
            else => return error.InvalidRelocationEffect,
        },
        .renews_generation = switch (generation) {
            .fresh => true,
            .entry => |property| if (property.kind == .generation and property.region == region) false else return error.InvalidRelocationEffect,
            else => return error.InvalidRelocationEffect,
        },
    };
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
