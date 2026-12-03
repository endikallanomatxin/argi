//! Ordered safety requirements and state updates of storage relocation.

pub const State = enum(u1) { vacant, occupied };
pub const separation_step = std.math.maxInt(u32);
const std = @import("std");
const StorageRelation = @import("place.zig").StorageRelation;

pub const separation: StorageRelation = .overlap;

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
                if (update.retires_entry) emitted.appendAssumeCapacity(retireObservation(region));
            },
        }
    }
    result.len = emitted.items.len;
    return result;
}

pub const source_occupancy_step: u32 = 3;
pub const destination_occupancy_step: u32 = 4;
pub const ports = [_]effect_block.Property{
    .{ .region = 0, .kind = .occupancy },
    .{ .region = 0, .kind = .authority },
    .{ .region = 0, .kind = .generation },
    .{ .region = 1, .kind = .occupancy },
    .{ .region = 1, .kind = .authority },
    .{ .region = 1, .kind = .generation },
};

pub fn publish(allocator: std.mem.Allocator) !@import("effect_summary.zig").EffectSummary {
    const Stream = struct {
        instruction: usize = 0,

        pub fn next(self: *@This(), _: std.mem.Allocator) !?effect_block.Instruction {
            const recipe = comptime instructions(.{ 0, 1 });
            if (self.instruction == recipe.len) return null;
            defer self.instruction += 1;
            return recipe.storage[self.instruction];
        }
    };
    var stream: Stream = .{};
    return @import("effect_summary.zig").EffectSummary.publishInstructions(allocator, &ports, &stream);
}
