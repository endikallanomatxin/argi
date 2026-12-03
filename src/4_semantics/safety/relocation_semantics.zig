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
