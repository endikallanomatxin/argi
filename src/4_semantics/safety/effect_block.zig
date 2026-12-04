//! Elementary effects and their indexed definitions and uses.
const std = @import("std");

pub const Property = struct {
    region: u32,
    kind: Kind,

    pub const Kind = enum {
        occupancy,
        authority,
        observation,
        control,
        local_control,
        generation,
        generation_snapshot,
        custody,

        pub fn isBoolean(self: Kind) bool {
            return !self.isGeneration() and self != .custody;
        }

        pub fn isControl(self: Kind) bool {
            return self == .control or self == .local_control;
        }

        pub fn isGeneration(self: Kind) bool {
            return self == .generation or self == .generation_snapshot;
        }

        pub fn canCopyFrom(self: Kind, source: Kind) bool {
            if (self.isControl() or source.isControl()) return self == .local_control and source.isControl();
            return self == source or (self.isBoolean() and source.isBoolean()) or
                (self.isGeneration() and source.isGeneration());
        }
    };
};
pub const ValueId = enum(u32) { _ };
pub const OperationId = enum(u32) { _ };
pub const DiagnosticId = enum(u32) { _ };
pub const UseId = enum(u32) { none = std.math.maxInt(u32), _ };

pub const Certificate = enum {
    empty,
    overwrite,
    fresh_overwrite,
    checks,
    none,

    pub fn then(left: Certificate, right: Certificate) Certificate {
        if (left == .empty) return right;
        if (right == .empty or left == right) return left;
        return .none;
    }
};

pub const Instruction = struct {
    pub const Cursor = struct {
        remaining: []const Instruction,

        pub fn next(self: *Cursor, _: std.mem.Allocator) error{}!?Instruction {
            if (self.remaining.len == 0) return null;
            defer self.remaining = self.remaining[1..];
            return self.remaining[0];
        }
    };

    pub const PropertyOperation = struct {
        action: Block.Action,
        target: Property,
        source: ?Property = null,
        other: ?Property = null,

        pub fn operand(self: PropertyOperation) Property {
            return self.source orelse self.target;
        }

        pub fn validate(self: PropertyOperation) error{InvalidProperty}!void {
            const target = self.target.kind;
            const source = self.operand().kind;
            if ((self.action == .require_same) != (self.other != null))
                return error.InvalidProperty;
            switch (self.action) {
                .require_same => if (!target.isGeneration() or !source.isGeneration() or !self.other.?.kind.isGeneration())
                    return error.InvalidProperty,
                .fresh => if (target != .generation or source != .generation) return error.InvalidProperty,
                .copy => if (!target.canCopyFrom(source)) return error.InvalidProperty,
                .clear_custody => if (target != .custody or source != .custody) return error.InvalidProperty,
                .set => if (target == .control or source == .control or !target.isBoolean() or !source.isBoolean()) return error.InvalidProperty,
                .require => if (!target.isBoolean() or !source.isBoolean()) return error.InvalidProperty,
            }
        }
    };

    operation: union(enum) {
        property: PropertyOperation,
        stop,
        require_separation: struct {
            operands: [2]Property,
            relation: @import("place.zig").StorageRelation,
        },
    },
    diagnostic: ?DiagnosticId = null,
};

pub const Block = struct {
    pub const Action = union(enum) {
        set: bool,
        require: bool,
        copy,
        fresh,
        clear_custody,
        require_same,
    };

    pub fn readsOperand(action: Action) bool {
        return switch (action) {
            .copy, .require, .require_same => true,
            .set, .fresh, .clear_custody => false,
        };
    }

    pub const Operation = struct {
        action: Action,
        input: ValueId,
        other: ?ValueId = null,
        result: ValueId,
        diagnostic: ?DiagnosticId = null,
        control_predecessor: ?OperationId = null,
    };
    pub const Value = struct {
        property_index: u32,
        producer: ?OperationId = null,
        previous_definition: ?ValueId = null,
        uses: UseId = .none,
        known_copy: ?bool = null,
    };
    pub const Use = struct { consumer: OperationId, slot: u1, next: UseId };
    pub const Boundary = struct { input: ValueId, output: ValueId };

    operations: std.ArrayList(Operation) = .empty,
    values: std.ArrayList(Value) = .empty,
    uses: std.ArrayList(Use) = .empty,
    boundary: std.AutoArrayHashMapUnmanaged(Property, Boundary) = .empty,
    certificate: Certificate = .empty,
    separation_footprint: ?[]const Property = null,
    first_check: ?OperationId = null,
    last_check: ?OperationId = null,

    pub fn deinit(self: *Block, allocator: std.mem.Allocator) void {
        if (self.separation_footprint) |footprint| allocator.free(footprint);
        self.operations.deinit(allocator);
        self.values.deinit(allocator);
        self.uses.deinit(allocator);
        self.boundary.deinit(allocator);
    }

    pub fn emit(self: *Block, allocator: std.mem.Allocator, property: Property, action: Action) !void {
        try self.emitFrom(allocator, property, property, action);
    }

    pub fn emitFrom(self: *Block, allocator: std.mem.Allocator, property: Property, source: Property, action: Action) !void {
        try self.emitOperands(allocator, property, source, null, action);
    }

    pub fn emitOperands(self: *Block, allocator: std.mem.Allocator, property: Property, source: Property, other: ?Property, action: Action) !void {
        try (Instruction.PropertyOperation{ .action = action, .target = property, .source = source, .other = other }).validate();

        if (self.uses.items.len >= @intFromEnum(UseId.none) - 1 or
            self.values.items.len >= @intFromEnum(UseId.none) - 3) return error.GraphTooLarge;
        try self.operations.ensureUnusedCapacity(allocator, 1);
        try self.values.ensureUnusedCapacity(allocator, 4);
        try self.uses.ensureUnusedCapacity(allocator, 2);
        try self.boundary.ensureUnusedCapacity(allocator, 3);
        const port = self.portAssumeCapacity(property);
        const operand = self.portAssumeCapacity(source).output;
        const other_value = if (other) |key| self.portAssumeCapacity(key).output else null;
        const checks = action == .require or action == .require_same;

        const producer: OperationId = @enumFromInt(self.operations.items.len);
        const result: ValueId = @enumFromInt(self.values.items.len);
        self.operations.appendAssumeCapacity(.{
            .action = action,
            .input = operand,
            .other = other_value,
            .result = result,
            .diagnostic = if (checks) @enumFromInt(@intFromEnum(producer)) else null,
            .control_predecessor = if (checks) self.last_check else null,
        });
        const certificate: Certificate = switch (action) {
            .set => .overwrite,
            .fresh => .fresh_overwrite,
            .copy, .require_same, .clear_custody => .none,
            .require => |expected| if (property.region == source.region and property.kind == source.kind and
                (self.known(operand) orelse expected) == expected) .checks else .none,
        };
        self.certificate = self.certificate.then(certificate);
        if (checks) {
            if (self.first_check == null) self.first_check = producer;
            self.last_check = producer;
        }
        self.values.appendAssumeCapacity(.{
            .property_index = self.values.items[@intFromEnum(port.input)].property_index,
            .producer = producer,
            .previous_definition = port.output,
            .known_copy = if (action == .copy) self.known(operand) else null,
        });
        if (readsOperand(action)) self.linkUse(operand, producer, 0);
        if (other_value) |value| self.linkUse(value, producer, 1);
        self.boundary.putAssumeCapacity(property, .{ .input = port.input, .output = result });
    }

    fn linkUse(self: *Block, operand: ValueId, consumer: OperationId, slot: u1) void {
        const use: UseId = @enumFromInt(self.uses.items.len);
        const link = &self.values.items[@intFromEnum(operand)].uses;
        self.uses.appendAssumeCapacity(.{ .consumer = consumer, .slot = slot, .next = link.* });
        link.* = use;
    }

    fn portAssumeCapacity(self: *Block, property: Property) Boundary {
        const entry = self.boundary.getOrPutAssumeCapacity(property);
        if (!entry.found_existing) {
            const input: ValueId = @enumFromInt(self.values.items.len);
            self.values.appendAssumeCapacity(.{ .property_index = @intCast(entry.index) });
            entry.value_ptr.* = .{ .input = input, .output = input };
        }
        return entry.value_ptr.*;
    }

    // This projection assumes an injective property mapping. Replaying a
    // removed write under later aliasing could change a retained operand.
    pub fn compactExact(self: *const Block, allocator: std.mem.Allocator) !Block {
        var live: std.AutoArrayHashMapUnmanaged(OperationId, void) = .empty;
        defer live.deinit(allocator);
        for (self.boundary.values()) |port| try self.markDefinition(allocator, &live, port.output);
        var check = self.last_check;
        while (check) |id| {
            try live.put(allocator, id, {});
            check = self.operations.items[@intFromEnum(id)].control_predecessor;
        }
        var cursor: usize = 0;
        while (cursor < live.count()) : (cursor += 1) {
            const operation = self.operations.items[@intFromEnum(live.keys()[cursor])];
            if (readsOperand(operation.action)) try self.markDefinition(allocator, &live, operation.input);
            if (operation.other) |other| try self.markDefinition(allocator, &live, other);
        }
        const ordered = try allocator.dupe(OperationId, live.keys());
        defer allocator.free(ordered);
        const order = struct {
            fn lessThan(_: void, a: OperationId, b: OperationId) bool {
                return @intFromEnum(a) < @intFromEnum(b);
            }
        };
        std.mem.sortUnstable(OperationId, ordered, {}, order.lessThan);

        var result: Block = .{};
        errdefer result.deinit(allocator);
        result.separation_footprint = try allocator.dupe(Property, self.separation_footprint orelse self.boundary.keys());
        for (ordered) |id| {
            const operation = self.operations.items[@intFromEnum(id)];
            const destination = self.propertyOf(operation.result);
            const source = switch (operation.action) {
                .set, .fresh, .clear_custody => destination,
                else => self.propertyOf(operation.input),
            };
            const other = if (operation.other) |value| self.propertyOf(value) else null;
            try result.emitOperands(allocator, destination, source, other, operation.action);
            result.operations.items[result.operations.items.len - 1].diagnostic = operation.diagnostic;
        }
        return result;
    }

    fn markDefinition(self: *const Block, allocator: std.mem.Allocator, live: *std.AutoArrayHashMapUnmanaged(OperationId, void), value: ValueId) !void {
        if (self.values.items[@intFromEnum(value)].producer) |producer|
            try live.put(allocator, producer, {});
    }

    pub fn propertyOf(self: *const Block, value: ValueId) Property {
        return self.boundary.keys()[self.values.items[@intFromEnum(value)].property_index];
    }

    // A copy can read a property without defining it, or define it without
    // reading its preceding version. Walk both sides of that incidence.
    pub fn appendPropertyUsers(
        self: *const Block,
        allocator: std.mem.Allocator,
        port: Boundary,
        operations: *std.ArrayList(OperationId),
    ) !void {
        var definition: ?ValueId = port.output;
        while (definition) |id| {
            const value = self.values.items[@intFromEnum(id)];
            if (value.producer) |producer| try operations.append(allocator, producer);
            var use_id = value.uses;
            while (use_id != .none) {
                const use = self.uses.items[@intFromEnum(use_id)];
                try operations.append(allocator, use.consumer);
                use_id = use.next;
            }
            definition = value.previous_definition;
        }
    }

    pub fn known(self: *const Block, value: ValueId) ?bool {
        const producer = self.values.items[@intFromEnum(value)].producer orelse return null;
        return switch (self.operations.items[@intFromEnum(producer)].action) {
            .set => |value_set| value_set,
            // The forwarded property is known on normal continuation.
            .require => |expected| expected,
            .copy => self.values.items[@intFromEnum(value)].known_copy,
            .fresh, .require_same, .clear_custody => null,
        };
    }
};
