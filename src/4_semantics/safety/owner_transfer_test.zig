//! A small concrete oracle for the production graph. The three carriers
//! have distinct places. A saved observation watches the first place,
//! while tokens follow the moved values.
const std = @import("std");
const elementary = @import("effect_instruction.zig");
const Effect = @import("effect_summary.zig").EffectSummary;
const Instruction = elementary.Instruction;
const Property = elementary.Property;

const Operation = enum { insert, grow, save, read, extract, dispose, stop };
const State = struct {
    owners: [3]?u128,
    version: u8 = 1,
    saved: u8,
    writable: bool,

    fn initial(bits: usize) State {
        return .{
            .owners = .{ if (bits & 1 != 0) 1 else null, if (bits & 2 != 0) 2 else null, if (bits & 4 != 0) 3 else null },
            .saved = if (bits & 8 != 0) 1 else 0,
            .writable = bits & 16 != 0,
        };
    }

    fn run(self: *State, operations: []const Operation) enum { normal, failure, disabled } {
        for (operations, 4..) |operation, fresh| switch (operation) {
            .insert => {
                if (!self.writable or self.owners[1] != null) return .failure;
                self.owners[1] = self.owners[0];
                self.owners[0] = @intCast(fresh);
                self.version += 1;
            },
            .grow => {
                if (!self.writable) return .failure;
                self.version += 1;
            },
            .save => {
                if (self.owners[0] == null) return .failure;
                self.saved = self.version;
            },
            .read => if (self.saved != self.version or self.owners[0] == null) return .failure,
            .extract => {
                if (!self.writable or self.owners[0] == null or self.owners[2] != null) return .failure;
                self.owners[2] = self.owners[0];
                self.owners[0] = self.owners[1];
                self.owners[1] = null;
                self.version += 1;
            },
            .dispose => {
                if (self.owners[2] == null) return .failure;
                self.owners[2] = null;
            },
            .stop => return .disabled,
        };
        return .normal;
    }
};

const first: Property = .{ .region = 0, .kind = .custody };
const second: Property = .{ .region = 1, .kind = .custody };
const extracted: Property = .{ .region = 2, .kind = .custody };
const current: Property = .{ .region = 0, .kind = .generation };
const saved: Property = .{ .region = 0, .kind = .generation_snapshot };
const grant: Property = .{ .region = 0, .kind = .authority };
const ports = [_]Property{ first, second, extracted, current, saved, grant };

fn op(property: Instruction.PropertyOperation) Instruction {
    return .{ .operation = .{ .property = property }, .diagnostic = @enumFromInt(0) };
}

const instructions = blk: {
    const write = op(.{ .target = grant, .action = .{ .require = true } });
    const occupied = op(.{ .target = first, .action = .{ .require_available = true } });
    const renew = op(.{ .target = current, .action = .fresh });
    break :blk std.EnumArray(Operation, []const Instruction).init(.{
        .insert = &.{ write, op(.{ .target = second, .source = first, .action = .move_linear }), op(.{ .target = first, .action = .acquire_custody }), renew },
        .grow = &.{ write, renew },
        .save = &.{ occupied, op(.{ .target = saved, .source = current, .action = .copy }) },
        .read = &.{ occupied, op(.{ .target = saved, .other = current, .action = .{ .require_identity = true } }) },
        .extract = &.{ write, occupied, op(.{ .target = extracted, .source = first, .action = .move_linear }), op(.{ .target = first, .source = second, .action = .move_linear }), renew },
        .dispose = &.{op(.{ .target = extracted, .action = .destroy_custody })},
        .stop = &.{.{ .operation = .stop }},
    });
};

fn compare(effect: *const Effect, operations: []const Operation, initial: State) !void {
    var values: [ports.len]Effect.Value = undefined;
    for (initial.owners, 0..) |owner, i| values[i] = .{ .custody = owner };
    values[3] = .{ .generation = .{ .invocation = 0, .name = initial.version } };
    values[4] = .{ .generation = .{ .invocation = 0, .name = initial.saved } };
    values[5] = .{ .boolean = initial.writable };
    var out: @TypeOf(values) = undefined;
    var state = initial;
    const outcome = effect.execute(&.{ 0, 1, 2, 0, 0, 0 }, &values, &out, 1);
    switch (state.run(operations)) {
        .failure => return std.testing.expect(outcome == .failure),
        .disabled => return std.testing.expect(outcome == .disabled),
        .normal => try std.testing.expect(outcome == .normal),
    }
    for (state.owners, 0..) |expected, i| {
        const actual = out[i].custody;
        errdefer std.debug.print("index {d} expected {any} actual {any}\n", .{ i, state.owners, out[0..3].* });
        if (expected == null or expected.? < 4) {
            try std.testing.expectEqual(expected, actual);
        } else {
            // Generated names may differ between groupings. They must be
            // fresh and no live carrier may duplicate another one's token.
            try std.testing.expect(actual != null and actual.? > 3);
            for (out[0..i]) |earlier| try std.testing.expect(earlier.custody != actual);
        }
    }
    try std.testing.expectEqual(state.version == initial.version, std.meta.eql(values[3], out[3]));
    try std.testing.expectEqual(state.saved == state.version, std.meta.eql(out[4], out[3]));
    try std.testing.expectEqual(state.writable, out[5].boolean);
}

test "compositional owner transfer matches every three-step continuation in both groupings" {
    const a = std.testing.allocator;
    const operations = std.enums.values(Operation);
    var effects: [operations.len]Effect = undefined;
    var count: usize = 0;
    defer for (effects[0..count]) |*effect| effect.deinit(a);
    for (operations, &effects) |operation, *effect| {
        var cursor: Instruction.Cursor = .{ .remaining = instructions.get(operation) };
        effect.* = try Effect.publishInstructions(a, &ports, &cursor);
        count += 1;
    }
    for (operations, &effects) |x, *first_effect| for (operations, &effects) |y, *middle| {
        var prefix = try first_effect.then(a, middle);
        defer prefix.deinit(a);
        for (operations, &effects) |z, *last| {
            var suffix = try middle.then(a, last);
            defer suffix.deinit(a);
            var left = try prefix.then(a, last);
            defer left.deinit(a);
            var right = try first_effect.then(a, &suffix);
            defer right.deinit(a);
            // Exercise the same algebra without publishing either side
            // of the middle call. The entry and exit are ordinary streams.
            const flow = [_][]const Effect.FlowEdge{
                &.{.{ .target = 1, .effect = middle, .call_transition = .{
                    .input_count = ports.len,
                    .coordinates = &.{ 0, 1, 2, 3, 4, 5 },
                    .origins = &.{},
                    .arguments = instructions.get(x),
                    .continuation = instructions.get(z),
                } }},
                &.{},
            };
            var active = try Effect.closeFlow(a, &ports, &flow, 0, 1);
            defer active.deinit(a);
            try std.testing.expect(active.effects.items.len <= 1);
            for (0..32) |entry| {
                errdefer std.debug.print("entry {d}, {t}, {t}, {t}\n", .{ entry, x, y, z });
                try compare(&left, &.{ x, y, z }, .initial(entry));
                try compare(&right, &.{ x, y, z }, .initial(entry));
                if (active.effects.items.len == 0) {
                    var state = State.initial(entry);
                    try std.testing.expect(state.run(&.{ x, y, z }) == .disabled);
                } else try compare(&active.effects.items[0], &.{ x, y, z }, .initial(entry));
            }
        }
    };
}
