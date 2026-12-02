//! Shared graph blocks and incremental composition over exact property keys.
const std = @import("std");

const Property = struct {
    region: u32,
    kind: enum { occupancy, authority, observation },
};
const ValueId = enum(u32) { _ };
const OperationId = enum(u32) { _ };
const UseId = enum(u32) { none = std.math.maxInt(u32), _ };

const Block = struct {
    const Action = union(enum) {
        set: bool,
        require: bool,
    };

    const Operation = struct { action: Action, input: ValueId, result: ValueId };
    const Value = struct { producer: ?OperationId = null, uses: UseId = .none };
    const Use = struct { consumer: OperationId, next: UseId };
    const Boundary = struct { input: ValueId, output: ValueId };

    operations: std.ArrayList(Operation) = .empty,
    values: std.ArrayList(Value) = .empty,
    uses: std.ArrayList(Use) = .empty,
    boundary: std.AutoArrayHashMapUnmanaged(Property, Boundary) = .empty,

    fn deinit(self: *Block, allocator: std.mem.Allocator) void {
        self.operations.deinit(allocator);
        self.values.deinit(allocator);
        self.uses.deinit(allocator);
        self.boundary.deinit(allocator);
    }

    fn emit(self: *Block, allocator: std.mem.Allocator, property: Property, action: Action) !void {
        const existing = self.boundary.get(property);
        if (self.uses.items.len >= @intFromEnum(UseId.none) or
            self.values.items.len >= @intFromEnum(UseId.none) - 1) return error.GraphTooLarge;
        try self.operations.ensureUnusedCapacity(allocator, 1);
        try self.values.ensureUnusedCapacity(allocator, if (existing == null) 2 else 1);
        try self.uses.ensureUnusedCapacity(allocator, 1);
        if (existing == null) try self.boundary.ensureUnusedCapacity(allocator, 1);
        const port = existing orelse blk: {
            const input: ValueId = @enumFromInt(self.values.items.len);
            self.values.appendAssumeCapacity(.{});
            break :blk Boundary{ .input = input, .output = input };
        };

        const producer: OperationId = @enumFromInt(self.operations.items.len);
        const result: ValueId = @enumFromInt(self.values.items.len);
        const use: UseId = @enumFromInt(self.uses.items.len);
        self.operations.appendAssumeCapacity(.{ .action = action, .input = port.output, .result = result });
        self.values.appendAssumeCapacity(.{ .producer = producer });
        const link = &self.values.items[@intFromEnum(port.output)].uses;
        self.uses.appendAssumeCapacity(.{ .consumer = producer, .next = link.* });
        link.* = use;
        self.boundary.putAssumeCapacity(property, .{ .input = port.input, .output = result });
    }

    fn known(self: *const Block, value: ValueId) ?bool {
        const producer = self.values.items[@intFromEnum(value)].producer orelse return null;
        return switch (self.operations.items[@intFromEnum(producer)].action) {
            .set => |value_set| value_set,
            // The forwarded property is known on normal continuation.
            .require => |expected| expected,
        };
    }
};

// Blocks remain borrowed. Each append has its own instance coordinate,
// even when two instances share a block's immutable arrays.
const Composition = struct {
    const InstanceId = enum(u32) { _ };
    const Value = struct { instance: InstanceId, local: ValueId };
    const Operation = struct { instance: InstanceId, local: OperationId };
    const Port = struct { input: Value, output: Value };
    const Stats = struct { ports: usize = 0, nodes: usize = 0, links: usize = 0 };
    const Work = struct { value: ValueId, known: bool };

    blocks: std.ArrayList(*const Block) = .empty,
    boundary: std.AutoArrayHashMapUnmanaged(Property, Port) = .empty,
    connections: std.AutoArrayHashMapUnmanaged(Value, Value) = .empty,
    bypass: std.AutoHashMapUnmanaged(Operation, void) = .empty,

    fn deinit(self: *Composition, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
        self.boundary.deinit(allocator);
        self.connections.deinit(allocator);
        self.bypass.deinit(allocator);
    }

    // Property coordinates must already be exact. Distinct keys of the
    // same kind must denote disjoint locations for this operation.
    fn append(self: *Composition, allocator: std.mem.Allocator, right: *const Block) !Stats {
        const instance: InstanceId = @enumFromInt(std.math.cast(u32, self.blocks.items.len) orelse return error.GraphTooLarge);
        var stats: Stats = .{};
        var work: std.ArrayList(Work) = .empty;
        defer work.deinit(allocator);
        var connections: std.ArrayList(struct { input: ValueId, output: Value }) = .empty;
        defer connections.deinit(allocator);
        var bypass: std.ArrayList(OperationId) = .empty;
        defer bypass.deinit(allocator);

        for (right.boundary.keys(), right.boundary.values()) |property, destination| {
            stats.ports += 1;
            const source = (self.boundary.get(property) orelse continue).output;
            try connections.append(allocator, .{ .input = destination.input, .output = source });
            stats.links += 1;
            const left = self.blocks.items[@intFromEnum(source.instance)];
            if (left.values.items[@intFromEnum(source.local)].producer != null)
                stats.nodes += 1;
            if (left.known(source.local)) |known|
                try work.append(allocator, .{ .value = destination.input, .known = known });
        }

        while (work.pop()) |item| {
            var next = right.values.items[@intFromEnum(item.value)].uses;
            while (next != .none) {
                const use = right.uses.items[@intFromEnum(next)];
                stats.links += 1;
                stats.nodes += 1;
                const operation = right.operations.items[@intFromEnum(use.consumer)];
                switch (operation.action) {
                    .require => |expected| if (expected == item.known) {
                        try bypass.append(allocator, use.consumer);
                        try work.append(allocator, .{ .value = operation.result, .known = expected });
                    },
                    .set => {},
                }
                next = use.next;
            }
        }
        try self.blocks.ensureUnusedCapacity(allocator, 1);
        try self.boundary.ensureUnusedCapacity(allocator, right.boundary.count() - connections.items.len);
        try self.connections.ensureUnusedCapacity(allocator, connections.items.len);
        try self.bypass.ensureUnusedCapacity(allocator, @intCast(bypass.items.len));
        self.blocks.appendAssumeCapacity(right);
        for (connections.items) |link|
            self.connections.putAssumeCapacityNoClobber(.{ .instance = instance, .local = link.input }, link.output);
        for (bypass.items) |operation|
            self.bypass.putAssumeCapacity(.{ .instance = instance, .local = operation }, {});
        for (right.boundary.keys(), right.boundary.values()) |property, destination| {
            const port = self.boundary.getOrPutAssumeCapacity(property);
            if (!port.found_existing) port.value_ptr.input = .{ .instance = instance, .local = destination.input };
            port.value_ptr.output = .{ .instance = instance, .local = destination.output };
        }
        return stats;
    }
};

test "sparse compositional graph visits only the shared property and its consumers" {
    const allocator = std.testing.allocator;
    var left: Block = .{};
    defer left.deinit(allocator);
    var right: Block = .{};
    defer right.deinit(allocator);
    for (0..4096) |index| {
        try left.emit(allocator, .{ .region = @intCast(index), .kind = .occupancy }, .{ .set = true });
        try right.emit(allocator, .{ .region = @intCast(index + 4096), .kind = .authority }, .{ .require = true });
    }
    const shared: Property = .{ .region = 8000, .kind = .observation };
    try left.emit(allocator, shared, .{ .set = false });
    try right.emit(allocator, shared, .{ .require = false });
    try right.emit(allocator, shared, .{ .require = false });
    try right.emit(allocator, shared, .{ .set = true });
    try right.emit(allocator, shared, .{ .require = true });

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &left);
    const stats = try composed.append(allocator, &right);
    try std.testing.expectEqual(Composition.Stats{ .ports = 4097, .nodes = 4, .links = 4 }, stats);
    try std.testing.expectEqual(@as(usize, 1), composed.connections.count());
    try std.testing.expectEqual(@as(usize, 2), composed.bypass.count());
    try std.testing.expect(composed.bypass.contains(.{ .instance = @enumFromInt(1), .local = @enumFromInt(4096) }));
    try std.testing.expect(composed.bypass.contains(.{ .instance = @enumFromInt(1), .local = @enumFromInt(4097) }));
}

test "sparse compositional graph does not bypass a failing obligation" {
    const allocator = std.testing.allocator;
    const property: Property = .{ .region = 1, .kind = .occupancy };
    const actions = [_]Block.Action{
        .{ .set = false }, .{ .set = true }, .{ .require = false }, .{ .require = true },
    };
    for ([_]bool{ false, true }) |initial| {
        var left: Block = .{};
        defer left.deinit(allocator);
        try left.emit(allocator, property, .{ .set = initial });
        for (actions) |first| for (actions) |second| for (actions) |third| {
            const sequence = [_]Block.Action{ first, second, third };
            var right: Block = .{};
            defer right.deinit(allocator);
            for (sequence) |action| try right.emit(allocator, property, action);
            var composed: Composition = .{};
            defer composed.deinit(allocator);
            _ = try composed.append(allocator, &left);
            _ = try composed.append(allocator, &right);

            var expected = initial;
            var expected_failure: ?usize = null;
            for (sequence, 0..) |action, index| {
                switch (action) {
                    .set => |value| expected = value,
                    .require => |value| if (expected != value) {
                        expected_failure = index;
                        break;
                    },
                }
            }

            var values: [4]bool = undefined;
            values[0] = initial;
            var actual_failure: ?usize = null;
            var actual = initial;
            for (right.operations.items, 0..) |operation, index| {
                const input = values[@intFromEnum(operation.input)];
                actual = input;
                if (!composed.bypass.contains(.{ .instance = @enumFromInt(1), .local = @enumFromInt(index) })) {
                    switch (operation.action) {
                        .set => |value| actual = value,
                        .require => |value| if (input != value) {
                            actual_failure = index;
                            break;
                        },
                    }
                }
                values[@intFromEnum(operation.result)] = actual;
            }
            try std.testing.expectEqual(expected_failure, actual_failure);
            try std.testing.expectEqual(expected, actual);
        };
    }
}

test "sparse compositional graph reuses a boundary through repeated instances" {
    const allocator = std.testing.allocator;
    const property: Property = .{ .region = 42, .kind = .authority };
    var producer: Block = .{};
    defer producer.deinit(allocator);
    try producer.emit(allocator, property, .{ .set = true });
    var consumer: Block = .{};
    defer consumer.deinit(allocator);
    try consumer.emit(allocator, property, .{ .require = true });

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &producer);
    for (1..1001) |index| {
        const stats = try composed.append(allocator, &consumer);
        try std.testing.expectEqual(Composition.Stats{ .ports = 1, .nodes = 2, .links = 2 }, stats);
        const port = composed.boundary.get(property).?;
        try std.testing.expectEqual(@as(u32, 0), @intFromEnum(port.input.instance));
        try std.testing.expectEqual(index, @intFromEnum(port.output.instance));
    }
    try std.testing.expectEqual(@as(usize, 1000), composed.bypass.count());
    try std.testing.expectEqual(@as(usize, 1), consumer.operations.items.len);
}
