//! Shared graph blocks and incremental composition over exact property keys.
const std = @import("std");

const Property = struct {
    region: u32,
    kind: enum { occupancy, authority, observation, generation },
};
const ValueId = enum(u32) { _ };
const OperationId = enum(u32) { _ };
const DiagnosticId = enum(u32) { _ };
const Operand = struct { operation: OperationId, slot: u1 = 0 };
const UseId = enum(u32) { none = std.math.maxInt(u32), _ };

const Certificate = enum {
    empty,
    overwrite,
    fresh_overwrite,
    checks,
    none,

    fn then(left: Certificate, right: Certificate) Certificate {
        if (left == .empty) return right;
        if (right == .empty or left == right) return left;
        return .none;
    }
};

const Block = struct {
    const Action = union(enum) {
        set: bool,
        require: bool,
        copy,
        fresh,
        require_same,
    };

    fn readsOperand(action: Action) bool {
        return switch (action) {
            .copy, .require, .require_same => true,
            .set, .fresh => false,
        };
    }

    const Operation = struct {
        action: Action,
        input: ValueId,
        other: ?ValueId = null,
        result: ValueId,
        diagnostic: ?DiagnosticId = null,
        control_predecessor: ?OperationId = null,
    };
    const Value = struct {
        property_index: u32,
        producer: ?OperationId = null,
        previous_definition: ?ValueId = null,
        uses: UseId = .none,
        known_copy: ?bool = null,
    };
    const Use = struct { consumer: OperationId, slot: u1, next: UseId };
    const Boundary = struct { input: ValueId, output: ValueId };

    operations: std.ArrayList(Operation) = .empty,
    values: std.ArrayList(Value) = .empty,
    uses: std.ArrayList(Use) = .empty,
    boundary: std.AutoArrayHashMapUnmanaged(Property, Boundary) = .empty,
    certificate: Certificate = .empty,
    separation_footprint: ?[]const Property = null,
    first_check: ?OperationId = null,
    last_check: ?OperationId = null,

    fn deinit(self: *Block, allocator: std.mem.Allocator) void {
        if (self.separation_footprint) |footprint| allocator.free(footprint);
        self.operations.deinit(allocator);
        self.values.deinit(allocator);
        self.uses.deinit(allocator);
        self.boundary.deinit(allocator);
    }

    fn clearRetainingCapacity(self: *Block, allocator: std.mem.Allocator) void {
        if (self.separation_footprint) |footprint| allocator.free(footprint);
        self.separation_footprint = null;
        self.operations.clearRetainingCapacity();
        self.values.clearRetainingCapacity();
        self.uses.clearRetainingCapacity();
        self.boundary.clearRetainingCapacity();
        self.certificate = .empty;
        self.first_check = null;
        self.last_check = null;
    }

    fn emit(self: *Block, allocator: std.mem.Allocator, property: Property, action: Action) !void {
        try self.emitFrom(allocator, property, property, action);
    }

    fn emitFrom(self: *Block, allocator: std.mem.Allocator, property: Property, source: Property, action: Action) !void {
        try self.emitOperands(allocator, property, source, null, action);
    }

    fn emitOperands(self: *Block, allocator: std.mem.Allocator, property: Property, source: Property, other: ?Property, action: Action) !void {
        const is_generation = property.kind == .generation;
        switch (action) {
            .require_same => if (!is_generation or source.kind != .generation or other == null or other.?.kind != .generation) return error.InvalidProperty,
            .fresh => if (!is_generation or source.kind != .generation) return error.InvalidProperty,
            .copy => if (is_generation != (source.kind == .generation)) return error.InvalidProperty,
            .set, .require => if (is_generation or source.kind == .generation) return error.InvalidProperty,
        }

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
            .copy, .require_same => .none,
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
    fn compactExact(self: *const Block, allocator: std.mem.Allocator) !Block {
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
                .set, .fresh => destination,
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

    fn propertyOf(self: *const Block, value: ValueId) Property {
        return self.boundary.keys()[self.values.items[@intFromEnum(value)].property_index];
    }

    // A copy can read a property without defining it, or define it without
    // reading its preceding version. Walk both sides of that incidence.
    fn appendPropertyUsers(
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

    fn known(self: *const Block, value: ValueId) ?bool {
        const producer = self.values.items[@intFromEnum(value)].producer orelse return null;
        return switch (self.operations.items[@intFromEnum(producer)].action) {
            .set => |value_set| value_set,
            // The forwarded property is known on normal continuation.
            .require => |expected| expected,
            .copy => self.values.items[@intFromEnum(value)].known_copy,
            .fresh, .require_same => null,
        };
    }
};

// Blocks remain borrowed. Each append has its own instance coordinate,
// even when two instances share a block's immutable arrays.
const Composition = struct {
    const InstanceId = enum(u32) { _ };
    const Value = struct { instance: InstanceId, local: ValueId };
    const Operation = struct { instance: InstanceId, local: OperationId };
    const Port = struct { input: Value, output: Value, reads_input: bool };
    const Stats = struct { ports: usize = 0, nodes: usize = 0, links: usize = 0, control_links: usize = 0, alias_incident_nodes: usize = 0, boundary_entries: usize = 0, routing_hops: usize = 0, frontier_nodes: usize = 0 };
    const Work = struct { value: ValueId, known: bool };

    blocks: std.ArrayList(*const Block) = .empty,
    repairs: std.AutoHashMapUnmanaged(InstanceId, Repairs) = .empty,
    seam_heads: std.AutoHashMapUnmanaged(Value, usize) = .empty,
    seam_uses: std.ArrayList(struct { input: Value, next: ?usize }) = .empty,
    boundary: std.AutoArrayHashMapUnmanaged(Property, Port) = .empty,
    connections: std.AutoArrayHashMapUnmanaged(Value, Value) = .empty,
    bypass: std.AutoHashMapUnmanaged(Operation, void) = .empty,
    known_copies: std.AutoHashMapUnmanaged(Value, bool) = .empty,
    control_connections: std.AutoHashMapUnmanaged(Operation, Operation) = .empty,
    certificate: Certificate = .empty,
    first_check: ?Operation = null,
    last_check: ?Operation = null,

    fn deinit(self: *Composition, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
        var patches = self.repairs.valueIterator();
        while (patches.next()) |patch| patch.deinit(allocator);
        self.repairs.deinit(allocator);
        self.seam_heads.deinit(allocator);
        self.seam_uses.deinit(allocator);
        self.boundary.deinit(allocator);
        self.connections.deinit(allocator);
        self.bypass.deinit(allocator);
        self.known_copies.deinit(allocator);
        self.control_connections.deinit(allocator);
    }

    fn knownValue(self: *const Composition, source: Value) ?bool {
        if (self.known_copies.get(source)) |known| return known;
        const block = self.blocks.items[@intFromEnum(source.instance)];
        const producer = block.values.items[@intFromEnum(source.local)].producer orelse return null;
        if (self.repairs.contains(source.instance) and block.operations.items[@intFromEnum(producer)].action == .copy)
            return null;
        return block.known(source.local);
    }

    fn controlPredecessor(self: *const Composition, check: Operation) ?Operation {
        const block = self.blocks.items[@intFromEnum(check.instance)];
        const operation = block.operations.items[@intFromEnum(check.local)];
        std.debug.assert(operation.action == .require or operation.action == .require_same);
        if (operation.control_predecessor) |local|
            return .{ .instance = check.instance, .local = local };
        return self.control_connections.get(check);
    }

    const Substitution = std.AutoHashMapUnmanaged(u32, u32);

    fn instantiate(property: Property, substitution: ?*const Substitution) Property {
        const mapping = substitution orelse return property;
        return .{ .region = mapping.get(property.region) orelse property.region, .kind = property.kind };
    }

    fn append(self: *Composition, allocator: std.mem.Allocator, right: *const Block) !Stats {
        return self.appendMapped(allocator, right, null);
    }

    fn appendSpecializing(
        self: *Composition,
        allocator: std.mem.Allocator,
        right: *const Block,
        substitution: *const Substitution,
    ) !Stats {
        return self.appendMapped(allocator, right, substitution) catch |err| switch (err) {
            error.AliasRequiresSpecialization => self.repairAliased(allocator, right, substitution),
            else => err,
        };
    }

    fn aliasIncidence(
        allocator: std.mem.Allocator,
        right: *const Block,
        substitution: *const Substitution,
    ) ![]OperationId {
        const Group = struct { first: Block.Boundary, collided: bool = false };
        var groups: std.AutoHashMapUnmanaged(Property, Group) = .empty;
        defer groups.deinit(allocator);
        var operations: std.ArrayList(OperationId) = .empty;
        defer operations.deinit(allocator);
        for (right.boundary.keys(), right.boundary.values()) |property, port| {
            const entry = try groups.getOrPut(allocator, instantiate(property, substitution));
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .first = port };
                continue;
            }
            if (!entry.value_ptr.collided) {
                try right.appendPropertyUsers(allocator, entry.value_ptr.first, &operations);
                entry.value_ptr.collided = true;
            }
            try right.appendPropertyUsers(allocator, port, &operations);
        }
        const order = struct {
            fn lessThan(_: void, a: OperationId, b: OperationId) bool {
                return @intFromEnum(a) < @intFromEnum(b);
            }
        };
        std.mem.sortUnstable(OperationId, operations.items, {}, order.lessThan);
        var unique: usize = 0;
        for (operations.items) |operation| {
            if (unique != 0 and operations.items[unique - 1] == operation) continue;
            operations.items[unique] = operation;
            unique += 1;
        }
        operations.shrinkRetainingCapacity(unique);
        return operations.toOwnedSlice(allocator);
    }

    const LocalBoundary = std.AutoArrayHashMapUnmanaged(Property, Block.Boundary);

    fn operand(self: *const Composition, operation: Operation) ValueId {
        return self.operandAt(operation, 0);
    }

    fn operandAt(self: *const Composition, operation: Operation, slot: u1) ValueId {
        if (self.repairs.get(operation.instance)) |patch| {
            if (patch.operands.get(.{ .operation = operation.local, .slot = slot })) |value| return value;
        }
        const original = self.blocks.items[@intFromEnum(operation.instance)].operations.items[@intFromEnum(operation.local)];
        return if (slot == 0) original.input else original.other.?;
    }

    const Repairs = struct {
        const Edge = struct { operation: OperationId, next: ?usize };
        operands: std.AutoHashMapUnmanaged(Operand, ValueId) = .empty,
        heads: std.AutoHashMapUnmanaged(ValueId, usize) = .empty,
        edges: std.ArrayList(Edge) = .empty,

        fn deinit(self: *Repairs, allocator: std.mem.Allocator) void {
            self.operands.deinit(allocator);
            self.heads.deinit(allocator);
            self.edges.deinit(allocator);
        }

        fn add(self: *Repairs, allocator: std.mem.Allocator, operand_key: Operand, value: ValueId) !void {
            try self.operands.put(allocator, operand_key, value);
            try self.edges.append(allocator, .{ .operation = operand_key.operation, .next = self.heads.get(value) });
            try self.heads.put(allocator, value, self.edges.items.len - 1);
        }
    };

    fn repairAliased(
        self: *Composition,
        allocator: std.mem.Allocator,
        right: *const Block,
        substitution: *const Substitution,
    ) !Stats {
        if (right.separation_footprint != null) return error.AliasRequiresOriginalBlock;
        const incident = try aliasIncidence(allocator, right, substitution);
        defer allocator.free(incident);
        var ports: LocalBoundary = .empty;
        defer ports.deinit(allocator);
        var collided: std.AutoHashMapUnmanaged(Property, void) = .empty;
        defer collided.deinit(allocator);
        for (right.boundary.keys(), right.boundary.values()) |local, port| {
            const property = instantiate(local, substitution);
            const entry = try ports.getOrPut(allocator, property);
            if (entry.found_existing) {
                try collided.put(allocator, property, {});
                entry.value_ptr.output = entry.value_ptr.input;
            } else {
                entry.value_ptr.* = port;
            }
        }

        var repairs: Repairs = .{};
        errdefer repairs.deinit(allocator);
        for (incident) |id| {
            const operation = right.operations.items[@intFromEnum(id)];
            const write = instantiate(right.propertyOf(operation.result), substitution);
            for ([_]?ValueId{ if (Block.readsOperand(operation.action)) operation.input else null, operation.other }, 0..) |maybe_input, index| {
                const input = maybe_input orelse continue;
                const read = instantiate(right.propertyOf(input), substitution);
                if (collided.contains(read)) {
                    const producer = ports.get(read).?.output;
                    if (producer != input)
                        try repairs.add(allocator, .{ .operation = id, .slot = @intCast(index) }, producer);
                }
            }
            if (collided.contains(write))
                ports.getPtr(write).?.output = operation.result;
        }

        const instance: InstanceId = @enumFromInt(std.math.cast(u32, self.blocks.items.len) orelse return error.GraphTooLarge);
        try self.repairs.ensureUnusedCapacity(allocator, 1);
        var stats = try self.appendWithBoundary(allocator, right, &ports, null, &repairs);
        stats.alias_incident_nodes = incident.len;
        self.repairs.putAssumeCapacityNoClobber(instance, repairs);
        return stats;
    }

    // Distinct instantiated region IDs still require a separation proof.
    // In particular, different IDs alone cannot discharge may-overlap.
    fn appendMapped(
        self: *Composition,
        allocator: std.mem.Allocator,
        right: *const Block,
        substitution: ?*const Substitution,
    ) !Stats {
        if (substitution) |mapping| {
            if (right.separation_footprint) |footprint| {
                var keys: std.AutoHashMapUnmanaged(Property, void) = .empty;
                defer keys.deinit(allocator);
                for (footprint) |property| {
                    if ((try keys.getOrPut(allocator, instantiate(property, mapping))).found_existing)
                        return error.AliasRequiresOriginalBlock;
                }
            }
        }
        return self.appendWithBoundary(allocator, right, &right.boundary, substitution, null);
    }

    fn readsInput(block: *const Block, input: ValueId, repairs: ?*const Repairs) bool {
        var next = block.values.items[@intFromEnum(input)].uses;
        const patch = repairs orelse return next != .none;
        if (patch.heads.contains(input)) return true;
        while (next != .none) {
            const use = block.uses.items[@intFromEnum(next)];
            if (!patch.operands.contains(.{ .operation = use.consumer, .slot = use.slot })) return true;
            next = use.next;
        }
        return false;
    }

    fn appendWithBoundary(
        self: *Composition,
        allocator: std.mem.Allocator,
        right: *const Block,
        incoming: *const LocalBoundary,
        substitution: ?*const Substitution,
        repairs: ?*const Repairs,
    ) !Stats {
        const instance: InstanceId = @enumFromInt(std.math.cast(u32, self.blocks.items.len) orelse return error.GraphTooLarge);
        var stats: Stats = .{};
        var certificate = self.certificate.then(right.certificate);
        if (certificate == .checks and repairs != null) certificate = .none;
        var work: std.ArrayList(Work) = .empty;
        defer work.deinit(allocator);
        var connections: std.ArrayList(struct { input: ValueId, output: Value }) = .empty;
        defer connections.deinit(allocator);
        var bypass: std.ArrayList(OperationId) = .empty;
        defer bypass.deinit(allocator);
        var known_copies: std.ArrayList(Work) = .empty;
        defer known_copies.deinit(allocator);

        var instantiated: std.AutoHashMapUnmanaged(Property, void) = .empty;
        defer instantiated.deinit(allocator);
        var new_ports: usize = 0;
        for (incoming.keys(), incoming.values()) |local, destination| {
            stats.ports += 1;
            const property = instantiate(local, substitution);
            if (substitution != null) {
                if ((try instantiated.getOrPut(allocator, property)).found_existing)
                    return error.AliasRequiresSpecialization;
            }
            const source = (self.boundary.get(property) orelse {
                new_ports += 1;
                continue;
            }).output;
            if (certificate == .checks and self.knownValue(source) != right.known(destination.output))
                certificate = .none;
            if (!readsInput(right, destination.input, repairs)) continue;
            try connections.append(allocator, .{ .input = destination.input, .output = source });
            stats.links += 1;
            const left = self.blocks.items[@intFromEnum(source.instance)];
            if (left.values.items[@intFromEnum(source.local)].producer != null)
                stats.nodes += 1;
            if (self.knownValue(source)) |known|
                try work.append(allocator, .{ .value = destination.input, .known = known });
        }

        while (work.pop()) |item| {
            var next = right.values.items[@intFromEnum(item.value)].uses;
            while (next != .none) {
                const use = right.uses.items[@intFromEnum(next)];
                stats.links += 1;
                if (repairs == null or !repairs.?.operands.contains(.{ .operation = use.consumer, .slot = use.slot }))
                    try reduce(allocator, right, use.consumer, item.known, &work, &known_copies, &bypass, &stats);
                next = use.next;
            }
            if (repairs) |patch| {
                var added = patch.heads.get(item.value);
                while (added) |index| {
                    const edge = patch.edges.items[index];
                    stats.links += 1;
                    try reduce(allocator, right, edge.operation, item.known, &work, &known_copies, &bypass, &stats);
                    added = edge.next;
                }
            }
        }
        try self.blocks.ensureUnusedCapacity(allocator, 1);
        try self.boundary.ensureUnusedCapacity(allocator, new_ports);
        try self.connections.ensureUnusedCapacity(allocator, connections.items.len);
        try self.seam_heads.ensureUnusedCapacity(allocator, @intCast(connections.items.len));
        try self.seam_uses.ensureUnusedCapacity(allocator, connections.items.len);
        try self.bypass.ensureUnusedCapacity(allocator, @intCast(bypass.items.len));
        try self.known_copies.ensureUnusedCapacity(allocator, @intCast(known_copies.items.len));
        const needs_control_link = self.last_check != null and right.first_check != null;
        if (needs_control_link) try self.control_connections.ensureUnusedCapacity(allocator, 1);

        self.blocks.appendAssumeCapacity(right);
        self.certificate = certificate;
        if (needs_control_link) {
            self.control_connections.putAssumeCapacityNoClobber(
                .{ .instance = instance, .local = right.first_check.? },
                self.last_check.?,
            );
            stats.control_links = 1;
        }
        if (self.first_check == null) {
            if (right.first_check) |first| self.first_check = .{ .instance = instance, .local = first };
        }
        if (right.last_check) |last| self.last_check = .{ .instance = instance, .local = last };
        for (known_copies.items) |fact|
            self.known_copies.putAssumeCapacity(.{ .instance = instance, .local = fact.value }, fact.known);
        for (connections.items) |link| {
            const input: Value = .{ .instance = instance, .local = link.input };
            self.connections.putAssumeCapacityNoClobber(input, link.output);
            self.seam_uses.appendAssumeCapacity(.{ .input = input, .next = self.seam_heads.get(link.output) });
            self.seam_heads.putAssumeCapacity(link.output, self.seam_uses.items.len - 1);
        }
        for (bypass.items) |operation|
            self.bypass.putAssumeCapacity(.{ .instance = instance, .local = operation }, {});
        for (incoming.keys(), incoming.values()) |local, destination| {
            const port = self.boundary.getOrPutAssumeCapacity(instantiate(local, substitution));
            if (!port.found_existing) {
                port.value_ptr.input = .{ .instance = instance, .local = destination.input };
                port.value_ptr.reads_input = readsInput(right, destination.input, repairs);
            }
            if (!port.found_existing or destination.output != destination.input)
                port.value_ptr.output = .{ .instance = instance, .local = destination.output };
        }
        return stats;
    }

    fn reduce(
        allocator: std.mem.Allocator,
        block: *const Block,
        id: OperationId,
        known: bool,
        work: *std.ArrayList(Work),
        copies: *std.ArrayList(Work),
        bypass: *std.ArrayList(OperationId),
        stats: *Stats,
    ) !void {
        stats.nodes += 1;
        const operation = block.operations.items[@intFromEnum(id)];
        if (!forwards(operation.action, known)) return;
        const derived: Work = .{ .value = operation.result, .known = known };
        if (operation.action == .require) try bypass.append(allocator, id) else try copies.append(allocator, derived);
        try work.append(allocator, derived);
    }

    fn forwards(action: Block.Action, known: bool) bool {
        return switch (action) {
            .require => |expected| expected == known,
            .copy => true,
            .set, .fresh, .require_same => false,
        };
    }

    const Specialization = struct {
        const Fact = struct { value: Value, known: bool };
        bypass: std.AutoHashMapUnmanaged(Operation, void) = .empty,
        stats: Stats = .{},

        fn deinit(self: *Specialization, allocator: std.mem.Allocator) void {
            self.bypass.deinit(allocator);
        }

        fn visit(
            self: *Specialization,
            allocator: std.mem.Allocator,
            block: *const Block,
            instance: InstanceId,
            id: OperationId,
            known: bool,
            work: *std.ArrayList(Fact),
        ) !void {
            self.stats.nodes += 1;
            const operation = block.operations.items[@intFromEnum(id)];
            if (!forwards(operation.action, known)) return;
            if (operation.action == .require)
                try self.bypass.put(allocator, .{ .instance = instance, .local = id }, {});
            try work.append(allocator, .{ .value = .{ .instance = instance, .local = operation.result }, .known = known });
        }
    };

    // Derive conditional reductions for a fixed entry fact of an already
    // assembled graph. Keep them separate from its reusable base reductions.
    fn specializeEntry(self: *const Composition, allocator: std.mem.Allocator, property: Property, known: bool) !Specialization {
        var result: Specialization = .{ .stats = .{ .ports = 1 } };
        errdefer result.deinit(allocator);
        const port = self.boundary.get(property) orelse return result;
        if (!port.reads_input) return result;
        var work: std.ArrayList(Specialization.Fact) = .empty;
        defer work.deinit(allocator);
        try work.append(allocator, .{ .value = port.input, .known = known });
        while (work.pop()) |fact| {
            const value = fact.value;
            const block = self.blocks.items[@intFromEnum(value.instance)];
            const patch = self.repairs.get(value.instance);
            var use_id = block.values.items[@intFromEnum(value.local)].uses;
            while (use_id != .none) {
                const use = block.uses.items[@intFromEnum(use_id)];
                result.stats.links += 1;
                if (patch == null or !patch.?.operands.contains(.{ .operation = use.consumer, .slot = use.slot }))
                    try result.visit(allocator, block, value.instance, use.consumer, fact.known, &work);
                use_id = use.next;
            }
            if (patch) |repair| {
                var added = repair.heads.get(value.local);
                while (added) |index| {
                    const edge = repair.edges.items[index];
                    result.stats.links += 1;
                    try result.visit(allocator, block, value.instance, edge.operation, fact.known, &work);
                    added = edge.next;
                }
            }
            var seam = self.seam_heads.get(value);
            while (seam) |index| {
                const edge = self.seam_uses.items[index];
                result.stats.links += 1;
                try work.append(allocator, .{ .value = edge.input, .known = fact.known });
                seam = edge.next;
            }
        }
        return result;
    }
};

// A published stitch shares both operands and indexes their combined
// frontier. Instance ranges distinguish repeated uses of the same graph.
const StitchedCompositions = struct {
    const Value = struct { instance: u64, local: ValueId };
    const Operation = struct { instance: u64, local: OperationId };
    const Known = union(enum) {
        boolean: bool,
        generation: Value,

        fn shifted(self: Known, base: u64) Known {
            return switch (self) {
                .boolean => self,
                .generation => |value| .{ .generation = shift(value, base) },
            };
        }
    };
    const Port = struct { input: Value, output: Value, known: ?Known, reads_input: bool };
    const Fact = struct { value: Value, known: Known };
    const Ports = struct {
        const Entry = struct { key: Property, port: Port };
        const Node = union(enum) {
            leaf: Entry,
            branch: struct { bit: u6, children: [2]*const Node },
        };

        root: ?*const Node = null,
        len: usize = 0,

        fn count(self: Ports) usize {
            return self.len;
        }

        fn keyBits(key: Property) u64 {
            return (@as(u64, key.region) << 2) | @intFromEnum(key.kind);
        }

        fn direction(bits: u64, bit: u6) usize {
            return @intCast((bits >> bit) & 1);
        }

        fn closest(root: *const Node, bits: u64) *const Node {
            var node = root;
            while (node.* == .branch)
                node = node.branch.children[direction(bits, node.branch.bit)];
            return node;
        }

        fn get(self: Ports, key: Property) ?Port {
            const leaf = closest(self.root orelse return null, keyBits(key)).leaf;
            return if (keyBits(leaf.key) == keyBits(key)) leaf.port else null;
        }

        fn lessThan(_: void, left: Entry, right: Entry) bool {
            return keyBits(left.key) < keyBits(right.key);
        }

        // Entries are sorted and unique. Rebuild each changed prefix only
        // once, sharing entire old subtrees that receive no updates.
        fn merge(allocator: std.mem.Allocator, old: ?*const Node, updates: []const Entry, allocations: *usize) std.mem.Allocator.Error!?*const Node {
            if (updates.len == 0) return old;
            const first = keyBits(updates[0].key);
            const last = keyBits(updates[updates.len - 1].key);
            var difference = first ^ last;
            var old_bits: u64 = 0;
            if (old) |root| {
                old_bits = keyBits(closest(root, 0).leaf.key);
                difference |= first ^ old_bits;
                if (root.* == .branch) difference |= @as(u64, 1) << root.branch.bit;
            }
            const node = try allocator.create(Node);
            allocations.* += 1;
            if (difference == 0) {
                node.* = .{ .leaf = updates[0] };
                return node;
            }
            const bit: u6 = @intCast(63 - @clz(difference));
            var children: [2]?*const Node = .{ null, null };
            if (old) |root| {
                if (root.* == .branch and root.branch.bit == bit) {
                    children = .{ root.branch.children[0], root.branch.children[1] };
                } else {
                    children[direction(old_bits, bit)] = root;
                }
            }

            var low: usize = 0;
            var high = updates.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (direction(keyBits(updates[mid].key), bit) == 0)
                    low = mid + 1
                else
                    high = mid;
            }
            const left = (try merge(allocator, children[0], updates[0..low], allocations)).?;
            const right = (try merge(allocator, children[1], updates[low..], allocations)).?;
            node.* = .{ .branch = .{ .bit = bit, .children = .{ left, right } } };
            return node;
        }

        const Iterator = struct {
            stack: [35]*const Node = undefined,
            len: usize = 0,

            fn push(self: *Iterator, node: *const Node) void {
                self.stack[self.len] = node;
                self.len += 1;
            }

            fn next(self: *Iterator) ?@FieldType(Node, "leaf") {
                while (self.len != 0) {
                    self.len -= 1;
                    switch (self.stack[self.len].*) {
                        .leaf => |leaf| return leaf,
                        .branch => |branch| {
                            self.push(branch.children[1]);
                            self.push(branch.children[0]);
                        },
                    }
                }
                return null;
            }
        };

        fn iterator(self: Ports) Iterator {
            var result: Iterator = .{};
            if (self.root) |root| result.push(root);
            return result;
        }
    };
    const Ref = union(enum) {
        leaf: *const Composition,
        stitch: *const StitchedCompositions,

        fn count(self: Ref) u64 {
            return switch (self) {
                .leaf => |leaf| leaf.blocks.items.len,
                .stitch => |stitch| stitch.instances,
            };
        }

        fn certificate(self: Ref) Certificate {
            return switch (self) {
                .leaf => |leaf| leaf.certificate,
                .stitch => |stitch| stitch.certificate,
            };
        }

        fn frontier(self: Ref) usize {
            return switch (self) {
                .leaf => |leaf| leaf.boundary.count(),
                .stitch => |stitch| stitch.ports.count(),
            };
        }

        fn port(self: Ref, property: Property) ?Port {
            return switch (self) {
                .leaf => |leaf| if (leaf.boundary.get(property)) |entry|
                    .{ .input = lift(entry.input, 0), .output = lift(entry.output, 0), .known = knownOutput(leaf, entry.output), .reads_input = entry.reads_input }
                else
                    null,
                .stitch => |stitch| stitch.ports.get(property),
            };
        }

        fn control(self: Ref, first: bool) ?Operation {
            return switch (self) {
                .leaf => |leaf| if (if (first) leaf.first_check else leaf.last_check) |check|
                    .{ .instance = @intFromEnum(check.instance), .local = check.local }
                else
                    null,
                .stitch => |stitch| if (first) stitch.first_check else stitch.last_check,
            };
        }
    };

    left: Ref,
    right: Ref,
    split: u64,
    instances: u64,
    certificate: Certificate,
    ports: Ports = .{},
    port_arena: std.heap.ArenaAllocator,
    connections: std.AutoHashMapUnmanaged(Value, Value) = .empty,
    reverse: std.AutoHashMapUnmanaged(Value, Value) = .empty,
    bypass: std.AutoHashMapUnmanaged(Operation, void) = .empty,
    facts: std.AutoHashMapUnmanaged(Value, Known) = .empty,
    first_check: ?Operation = null,
    last_check: ?Operation = null,
    control_seam: ?struct { previous: Operation, next: Operation } = null,
    stats: Composition.Stats = .{},

    fn deinit(self: *StitchedCompositions, allocator: std.mem.Allocator) void {
        self.port_arena.deinit();
        self.connections.deinit(allocator);
        self.reverse.deinit(allocator);
        self.bypass.deinit(allocator);
        self.facts.deinit(allocator);
    }

    fn knownOutput(leaf: *const Composition, value: Composition.Value) ?Known {
        if (leaf.knownValue(value)) |boolean| return .{ .boolean = boolean };
        const block = leaf.blocks.items[@intFromEnum(value.instance)];
        const producer = block.values.items[@intFromEnum(value.local)].producer orelse return null;
        if (block.operations.items[@intFromEnum(producer)].action == .fresh)
            return .{ .generation = lift(value, 0) };
        return null;
    }

    fn lift(value: Composition.Value, base: u64) Value {
        return .{ .instance = base + @intFromEnum(value.instance), .local = value.local };
    }

    fn shift(value: Value, base: u64) Value {
        return .{ .instance = value.instance + base, .local = value.local };
    }

    fn addBoundary(self: *StitchedCompositions, allocator: std.mem.Allocator, source: Ref, base: u64) !void {
        var inline_updates: [8]Ports.Entry = undefined;
        const count = source.frontier();
        const updates = if (count <= inline_updates.len) inline_updates[0..count] else try allocator.alloc(Ports.Entry, count);
        defer if (count > inline_updates.len) allocator.free(updates);
        var added: usize = 0;
        switch (source) {
            .leaf => |leaf| {
                for (leaf.boundary.keys(), updates) |key, *entry| {
                    entry.* = self.updatedPort(key, source.port(key).?, base, &added);
                }
                std.mem.sortUnstable(Ports.Entry, updates, {}, Ports.lessThan);
            },
            .stitch => |stitch| {
                var entries = stitch.ports.iterator();
                for (updates) |*update| {
                    const entry = entries.next().?;
                    update.* = self.updatedPort(entry.key, entry.port, base, &added);
                }
            },
        }
        self.ports.root = try Ports.merge(self.port_arena.allocator(), self.ports.root, updates, &self.stats.frontier_nodes);
        self.ports.len += added;
        self.stats.boundary_entries += updates.len;
    }

    fn updatedPort(self: *const StitchedCompositions, key: Property, port: Port, base: u64, added: *usize) Ports.Entry {
        const previous = self.ports.get(key);
        if (previous == null) added.* += 1;
        const output = shift(port.output, base);
        return .{ .key = key, .port = .{
            .input = if (previous) |old| old.input else shift(port.input, base),
            .output = output,
            .known = self.facts.get(output) orelse if (port.known) |known| known.shifted(base) else null,
            .reads_input = if (previous) |old| old.reads_input else port.reads_input,
        } };
    }

    const Publication = union(enum) {
        shared: Ref,
        stitched: StitchedCompositions,

        fn deinit(self: *Publication, allocator: std.mem.Allocator) void {
            if (self.* == .stitched) self.stitched.deinit(allocator);
        }

        fn ref(self: *const Publication) Ref {
            return switch (self.*) {
                .shared => |graph| graph,
                .stitched => |*graph| .{ .stitch = graph },
            };
        }
    };

    fn provedGenerationCheck(prefix: Ref, suffix: Ref) bool {
        if (suffix != .leaf or suffix.leaf.blocks.items.len != 1) return false;
        const leaf = suffix.leaf;
        const block = leaf.blocks.items[0];
        if (block.operations.items.len != 1) return false;
        const operation = block.operations.items[0];
        if (operation.action != .require_same) return false;

        const check: Composition.Operation = .{ .instance = @enumFromInt(0), .local = @enumFromInt(0) };
        const left = leaf.operandAt(check, 0);
        const right = leaf.operandAt(check, 1);
        var left_key: ?Property = null;
        var right_key: ?Property = null;
        for (leaf.boundary.keys(), leaf.boundary.values()) |key, port| {
            if (port.input.local == left and port.output.local == operation.result) left_key = key;
            if (port.input.local == right) right_key = key;
        }
        const a = left_key orelse return false;
        const b = right_key orelse return false;
        // The obligation forwards its first operand to the same property.
        // If it writes to a different property, removing it would lose data.
        if (std.meta.eql(a, b)) return true;
        const first = (prefix.port(a) orelse return false).known orelse return false;
        const second = (prefix.port(b) orelse return false).known orelse return false;
        return first == .generation and second == .generation and std.meta.eql(first, second);
    }

    // Exact property coordinates are a premise. Drop a certified suffix
    // when the prefix already establishes all its writes or requirements.
    fn publish(allocator: std.mem.Allocator, left: Ref, right: Ref) !Publication {
        if (right.count() == 0) return .{ .shared = left };
        if (left.count() == 0) return .{ .shared = right };
        if (provedGenerationCheck(left, right)) return .{ .shared = left };
        if ((right.certificate() == .overwrite or right.certificate() == .checks) and right.frontier() <= left.frontier()) {
            const redundant = switch (right) {
                .leaf => |leaf| blk: {
                    for (leaf.boundary.keys()) |key| {
                        if (!sameOutput(left, right, key)) break :blk false;
                    }
                    break :blk true;
                },
                .stitch => |stitch| blk: {
                    var keys = stitch.ports.iterator();
                    while (keys.next()) |entry| {
                        if (!sameOutput(left, right, entry.key)) break :blk false;
                    }
                    break :blk true;
                },
            };
            if (redundant) return .{ .shared = left };
        }
        if (dropsPrefix(left, right)) return .{ .shared = right };
        return .{ .stitched = try init(allocator, left, right) };
    }

    fn writesOnly(graph: Ref) bool {
        return graph.certificate() == .overwrite or graph.certificate() == .fresh_overwrite;
    }

    fn dropsPrefix(left: Ref, right: Ref) bool {
        if (!writesOnly(left) or !writesOnly(right) or left.frontier() > right.frontier()) return false;
        switch (left) {
            .leaf => |leaf| for (leaf.boundary.keys()) |key| {
                if (right.port(key) == null) return false;
            },
            .stitch => |stitch| {
                var entries = stitch.ports.iterator();
                while (entries.next()) |entry| {
                    if (right.port(entry.key) == null) return false;
                }
            },
        }
        return true;
    }

    fn sameOutput(left: Ref, right: Ref, key: Property) bool {
        const lhs = left.port(key) orelse return false;
        const rhs = right.port(key) orelse unreachable;
        const expected = rhs.known orelse return false;
        return lhs.known != null and std.meta.eql(lhs.known.?, expected);
    }

    fn init(allocator: std.mem.Allocator, left: Ref, right: Ref) !StitchedCompositions {
        const split = left.count();
        const count = std.math.add(u64, split, right.count()) catch return error.GraphTooLarge;
        var result: StitchedCompositions = .{ .left = left, .right = right, .split = split, .instances = count, .certificate = left.certificate().then(right.certificate()), .port_arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer result.deinit(allocator);
        var first_right = right.control(true);
        if (first_right) |*check| check.instance += split;
        var last_right = right.control(false);
        if (last_right) |*check| check.instance += split;
        result.first_check = left.control(true) orelse first_right;
        result.last_check = last_right orelse left.control(false);
        if (left.control(false)) |previous| {
            if (first_right) |next| {
                result.control_seam = .{ .previous = previous, .next = next };
                result.stats.control_links = 1;
            }
        }
        var work: std.ArrayList(Fact) = .empty;
        defer work.deinit(allocator);
        const smaller = if (left.frontier() < right.frontier()) left else right;
        switch (smaller) {
            .leaf => |leaf| for (leaf.boundary.keys()) |key| try result.connect(allocator, key, &work),
            .stitch => |stitch| {
                var keys = stitch.ports.iterator();
                while (keys.next()) |entry| try result.connect(allocator, entry.key, &work);
            },
        }
        while (work.pop()) |fact| try result.propagate(allocator, fact, &work);
        switch (left) {
            .leaf => try result.addBoundary(allocator, left, 0),
            .stitch => |published| result.ports = published.ports,
        }
        try result.addBoundary(allocator, right, split);
        return result;
    }

    fn connect(self: *StitchedCompositions, allocator: std.mem.Allocator, key: Property, work: *std.ArrayList(Fact)) !void {
        self.stats.ports += 1;
        const source = self.left.port(key) orelse return;
        const destination = self.right.port(key) orelse return;
        if (self.certificate == .checks and !std.meta.eql(source.known, destination.known))
            self.certificate = .none;
        if (!destination.reads_input) return;
        const target = shift(destination.input, self.split);
        try self.connections.put(allocator, target, source.output);
        try self.reverse.put(allocator, source.output, target);
        self.stats.links += 1;
        if (source.known) |known|
            try work.append(allocator, .{ .value = target, .known = known });
    }

    fn propagate(self: *StitchedCompositions, allocator: std.mem.Allocator, fact: Fact, work: *std.ArrayList(Fact)) !void {
        const entry = try self.facts.getOrPut(allocator, fact.value);
        if (entry.found_existing) {
            std.debug.assert(std.meta.eql(entry.value_ptr.*, fact.known));
            return;
        }
        entry.value_ptr.* = fact.known;
        var graph: Ref = .{ .stitch = self };
        var base: u64 = 0;
        while (true) switch (graph) {
            .stitch => |stitch| {
                self.stats.routing_hops += 1;
                const relative = fact.value.instance - base;
                if (stitch.reverse.get(.{ .instance = relative, .local = fact.value.local })) |next| {
                    self.stats.links += 1;
                    try work.append(allocator, .{ .value = shift(next, base), .known = fact.known });
                }
                if (relative < stitch.split) {
                    graph = stitch.left;
                } else {
                    base += stitch.split;
                    graph = stitch.right;
                }
            },
            .leaf => |leaf| {
                const instance: Composition.InstanceId = @enumFromInt(fact.value.instance - base);
                const block = leaf.blocks.items[@intFromEnum(instance)];
                const patch = leaf.repairs.get(instance);
                var use_id = block.values.items[@intFromEnum(fact.value.local)].uses;
                while (use_id != .none) {
                    const use = block.uses.items[@intFromEnum(use_id)];
                    self.stats.links += 1;
                    if (patch == null or !patch.?.operands.contains(.{ .operation = use.consumer, .slot = use.slot }))
                        try self.visit(allocator, leaf, instance, fact, use.consumer, work);
                    use_id = use.next;
                }
                if (patch) |repair| {
                    var head = repair.heads.get(fact.value.local);
                    while (head) |index| {
                        const edge = repair.edges.items[index];
                        self.stats.links += 1;
                        try self.visit(allocator, leaf, instance, fact, edge.operation, work);
                        head = edge.next;
                    }
                }
                var head = leaf.seam_heads.get(.{ .instance = instance, .local = fact.value.local });
                while (head) |index| {
                    const edge = leaf.seam_uses.items[index];
                    self.stats.links += 1;
                    try work.append(allocator, .{ .value = lift(edge.input, base), .known = fact.known });
                    head = edge.next;
                }
                return;
            },
        };
    }

    fn visit(self: *StitchedCompositions, allocator: std.mem.Allocator, leaf: *const Composition, instance: Composition.InstanceId, fact: Fact, id: OperationId, work: *std.ArrayList(Fact)) !void {
        self.stats.nodes += 1;
        const block = leaf.blocks.items[@intFromEnum(instance)];
        const operation = block.operations.items[@intFromEnum(id)];
        switch (operation.action) {
            .require_same => {
                const scoped: Composition.Operation = .{ .instance = instance, .local = id };
                const left: Value = .{ .instance = fact.value.instance, .local = leaf.operandAt(scoped, 0) };
                const right: Value = .{ .instance = fact.value.instance, .local = leaf.operandAt(scoped, 1) };
                const a = self.facts.get(left) orelse return;
                const b = self.facts.get(right) orelse return;
                if (!std.meta.eql(a, b)) return;
            },
            .copy => {},
            .require => |expected| if (fact.known != .boolean or fact.known.boolean != expected) return,
            .set, .fresh => return,
        }
        const output: Value = .{ .instance = fact.value.instance, .local = operation.result };
        if (operation.action == .require or operation.action == .require_same)
            try self.bypass.put(allocator, .{ .instance = output.instance, .local = id }, {});
        try work.append(allocator, .{ .value = output, .known = fact.known });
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
    try std.testing.expectEqual(Composition.Stats{ .ports = 4097, .nodes = 3, .links = 3 }, stats);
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
                    .copy, .fresh, .require_same => unreachable,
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
                        .copy => actual = input,
                        .fresh, .require_same => unreachable,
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
        try std.testing.expectEqual(Composition.Stats{ .ports = 1, .nodes = 2, .links = 2, .control_links = @intFromBool(index > 1) }, stats);
        const port = composed.boundary.get(property).?;
        try std.testing.expectEqual(@as(u32, 0), @intFromEnum(port.input.instance));
        try std.testing.expectEqual(index, @intFromEnum(port.output.instance));
    }
    try std.testing.expectEqual(@as(usize, 1000), composed.bypass.count());
    try std.testing.expectEqual(@as(usize, 1), consumer.operations.items.len);
}

test "sparse compositional graph propagates facts across property dependencies" {
    const allocator = std.testing.allocator;
    const source: Property = .{ .region = 1, .kind = .observation };
    const destination: Property = .{ .region = 2, .kind = .observation };
    const third: Property = .{ .region = 3, .kind = .observation };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, source, .{ .set = false });
    var forward: Block = .{};
    defer forward.deinit(allocator);
    try forward.emitFrom(allocator, destination, source, .copy);
    try forward.emitFrom(allocator, third, source, .copy);
    try forward.emit(allocator, third, .{ .require = false });
    var check: Block = .{};
    defer check.deinit(allocator);
    try check.emit(allocator, destination, .{ .require = false });

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &writer);
    const stats = try composed.append(allocator, &forward);
    try std.testing.expectEqual(Composition.Stats{ .ports = 3, .nodes = 4, .links = 4 }, stats);
    try std.testing.expectEqual(@as(usize, 1), composed.bypass.count());
    _ = try composed.append(allocator, &check);
    try std.testing.expectEqual(@as(usize, 2), composed.bypass.count());
}

test "sparse compositional graph stitches control independently of property overlap" {
    const allocator = std.testing.allocator;
    var left: Block = .{};
    defer left.deinit(allocator);
    try left.emit(allocator, .{ .region = 1, .kind = .authority }, .{ .require = true });
    var right: Block = .{};
    defer right.deinit(allocator);
    try right.emit(allocator, .{ .region = 2, .kind = .occupancy }, .{ .require = true });
    try right.emit(allocator, .{ .region = 3, .kind = .observation }, .{ .require = true });

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &left);
    try std.testing.expectEqual(Composition.Stats{ .ports = 2, .control_links = 1 }, try composed.append(allocator, &right));
    const last = composed.last_check.?;
    const middle = composed.controlPredecessor(last).?;
    const first = composed.controlPredecessor(middle).?;
    try std.testing.expectEqual(Composition.Operation{ .instance = @enumFromInt(1), .local = @enumFromInt(0) }, middle);
    try std.testing.expectEqual(Composition.Operation{ .instance = @enumFromInt(0), .local = @enumFromInt(0) }, first);
    try std.testing.expectEqual(null, composed.controlPredecessor(first));
    try std.testing.expectEqual(@as(usize, 0), composed.connections.count());
}

test "sparse compositional graph substitutes boundaries before committing rewrites" {
    const allocator = std.testing.allocator;
    var left: Block = .{};
    defer left.deinit(allocator);
    try left.emit(allocator, .{ .region = 1, .kind = .occupancy }, .{ .set = false });
    var right: Block = .{};
    defer right.deinit(allocator);
    try right.emit(allocator, .{ .region = 9, .kind = .occupancy }, .{ .set = true });
    try right.emit(allocator, .{ .region = 10, .kind = .occupancy }, .{ .require = false });

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &left);
    var substitution: Composition.Substitution = .empty;
    defer substitution.deinit(allocator);
    try substitution.put(allocator, 9, 1);
    try substitution.put(allocator, 10, 1);
    // Folding the check from the left's constant would be unsound here:
    // the right block's first write actually precedes that check.
    try std.testing.expectError(error.AliasRequiresSpecialization, composed.appendMapped(allocator, &right, &substitution));
    try std.testing.expectEqual(@as(usize, 1), composed.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), composed.connections.count());
    try std.testing.expectEqual(@as(usize, 0), composed.bypass.count());

    var specialized: Composition = .{};
    defer specialized.deinit(allocator);
    _ = try specialized.append(allocator, &left);
    const repaired = try specialized.appendSpecializing(allocator, &right, &substitution);
    try std.testing.expectEqual(@as(usize, 2), repaired.alias_incident_nodes);
    try std.testing.expectEqual(&right, specialized.blocks.items[1]);
    const input = specialized.operand(.{ .instance = @enumFromInt(1), .local = @enumFromInt(1) });
    try std.testing.expectEqual(right.operations.items[0].result, input);
    try std.testing.expectEqual(@as(?bool, true), right.known(input));
    try std.testing.expectEqual(@as(usize, 0), specialized.bypass.count());

    try substitution.put(allocator, 9, 2);
    const stats = try composed.appendSpecializing(allocator, &right, &substitution);
    try std.testing.expectEqual(Composition.Stats{ .ports = 2, .nodes = 2, .links = 2 }, stats);
    try std.testing.expectEqual(@as(usize, 1), composed.bypass.count());
}

test "sparse compositional graph indexes alias incidence through copy definitions and uses" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    var block: Block = .{};
    defer block.deinit(allocator);
    for (4..4100) |region|
        try block.emit(allocator, .{ .region = @intCast(region), .kind = .authority }, .{ .set = true });
    try block.emit(allocator, a, .{ .set = false });
    try block.emitFrom(allocator, a, c, .copy);
    try block.emitFrom(allocator, c, b, .copy);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, c, .{ .require = false });
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, b.region, a.region);
    var composed: Composition = .{};
    defer composed.deinit(allocator);
    const stats = try composed.appendSpecializing(allocator, &block, &mapping);
    try std.testing.expectEqual(@as(usize, 4), stats.alias_incident_nodes);
    try std.testing.expectEqual(&block, composed.blocks.items[0]);
    try std.testing.expectEqual(
        block.operations.items[4097].result,
        composed.operand(.{ .instance = @enumFromInt(0), .local = @enumFromInt(4098) }),
    );
    const incident = try Composition.aliasIncidence(allocator, &block, &mapping);
    defer allocator.free(incident);
    try std.testing.expectEqualSlices(OperationId, &.{
        @enumFromInt(4096), @enumFromInt(4097), @enumFromInt(4098), @enumFromInt(4099),
    }, incident);
}

test "sparse compositional graph does not publish copy facts invalidated by alias repair" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, b, .{ .set = true });
    try writer.emit(allocator, a, .{ .set = false });
    try writer.emitFrom(allocator, c, b, .copy);
    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, c, .{ .require = true });
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, b.region, a.region);
    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.appendSpecializing(allocator, &writer, &mapping);
    const copy = Composition.Operation{ .instance = @enumFromInt(0), .local = @enumFromInt(2) };
    try std.testing.expectEqual(@as(?bool, true), writer.known(writer.operations.items[2].result));
    try std.testing.expectEqual(@as(?bool, false), writer.known(composed.operand(copy)));
    _ = try composed.append(allocator, &reader);
    try std.testing.expectEqual(@as(usize, 0), composed.bypass.count());
}

test "sparse compositional graph propagates across repaired reverse uses" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, a, .{ .set = false });
    var middle: Block = .{};
    defer middle.deinit(allocator);
    try middle.emit(allocator, a, .{ .require = false });
    try middle.emitFrom(allocator, c, b, .copy);
    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, c, .{ .require = false });
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, b.region, a.region);
    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.append(allocator, &writer);
    _ = try composed.appendSpecializing(allocator, &middle, &mapping);
    try std.testing.expectEqual(@as(usize, 1), composed.bypass.count());
    _ = try composed.append(allocator, &reader);
    try std.testing.expectEqual(@as(usize, 2), composed.bypass.count());
}

test "sparse compositional graph specializes an assembled boundary through persistent uses" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    var middle: Block = .{};
    defer middle.deinit(allocator);
    try middle.emit(allocator, a, .{ .require = true });
    try middle.emitFrom(allocator, c, b, .copy);
    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, c, .{ .require = true });
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, b.region, a.region);
    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.appendSpecializing(allocator, &middle, &mapping);
    _ = try composed.append(allocator, &reader);
    try std.testing.expectEqual(@as(usize, 0), composed.bypass.count());

    var success = try composed.specializeEntry(allocator, a, true);
    defer success.deinit(allocator);
    try std.testing.expectEqual(Composition.Stats{ .ports = 1, .nodes = 3, .links = 4 }, success.stats);
    try std.testing.expectEqual(@as(usize, 2), success.bypass.count());
    var failure = try composed.specializeEntry(allocator, a, false);
    defer failure.deinit(allocator);
    try std.testing.expectEqual(Composition.Stats{ .ports = 1, .nodes = 1, .links = 1 }, failure.stats);
    try std.testing.expectEqual(@as(usize, 0), failure.bypass.count());
    try std.testing.expectEqual(@as(usize, 0), composed.bypass.count());
}

test "sparse compositional graph stitches two published composites without copying instances" {
    const allocator = std.testing.allocator;
    const shared: Property = .{ .region = 1, .kind = .occupancy };
    const output: Property = .{ .region = 2, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, shared, .{ .set = true });
    var forward: Block = .{};
    defer forward.deinit(allocator);
    try forward.emitFrom(allocator, output, shared, .copy);
    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, output, .{ .require = true });
    var interior: Block = .{};
    defer interior.deinit(allocator);
    try interior.emit(allocator, .{ .region = 3, .kind = .authority }, .{ .require = true });
    var other_interior: Block = .{};
    defer other_interior.deinit(allocator);
    try other_interior.emit(allocator, .{ .region = 4, .kind = .authority }, .{ .require = true });
    var left: Composition = .{};
    defer left.deinit(allocator);
    var right: Composition = .{};
    defer right.deinit(allocator);
    for (0..4096) |_| _ = try left.append(allocator, &interior);
    _ = try left.append(allocator, &writer);
    for (0..4096) |_| _ = try right.append(allocator, &other_interior);
    _ = try right.append(allocator, &forward);
    _ = try right.append(allocator, &reader);

    var composed = try StitchedCompositions.init(allocator, .{ .leaf = &left }, .{ .leaf = &right });
    defer composed.deinit(allocator);
    try std.testing.expectEqual(&left, composed.left.leaf);
    try std.testing.expectEqual(&right, composed.right.leaf);
    try std.testing.expectEqual(@as(usize, 1), composed.connections.count());
    try std.testing.expectEqual(@as(usize, 1), composed.bypass.count());
    try std.testing.expectEqual(Composition.Stats{ .ports = 2, .nodes = 2, .links = 4, .control_links = 1, .boundary_entries = 5, .routing_hops = 4, .frontier_nodes = composed.stats.frontier_nodes }, composed.stats);

    var repeated = try StitchedCompositions.init(allocator, .{ .stitch = &composed }, .{ .stitch = &composed });
    defer repeated.deinit(allocator);
    try std.testing.expectEqual(composed.instances * 2, repeated.instances);
    try std.testing.expectEqual(composed.instances + composed.first_check.?.instance, repeated.control_seam.?.next.instance);
    try std.testing.expectEqual(composed.ports.get(shared).?.input, repeated.ports.get(shared).?.input);
    try std.testing.expectEqual(composed.instances + composed.ports.get(output).?.output.instance, repeated.ports.get(output).?.output.instance);
}

// Sequential reference interpreter for a published graph. It evaluates
// the represented operations and is intentionally outside seam reduction.
const Generation = union(enum) {
    definition: StitchedCompositions.Value,
    boundary: u32,
    loop: struct { invocation: u64, class: u32 },
    scoped_definition: struct { invocation: u64, value: StitchedCompositions.Value },
};

const Diagnostic = struct { instance: u64, origin: DiagnosticId };

const Interpreter = struct {
    const Payload = union(enum) {
        boolean: bool,
        generation: Generation,
    };

    root: StitchedCompositions.Ref,
    allocator: std.mem.Allocator,
    invocation: ?u64 = null,
    values: std.AutoHashMapUnmanaged(StitchedCompositions.Value, Payload) = .empty,

    fn deinit(self: *Interpreter) void {
        self.values.deinit(self.allocator);
    }

    fn setInput(self: *Interpreter, property: Property, value: bool) !void {
        const port = self.root.port(property) orelse return error.UnknownProperty;
        try self.values.put(self.allocator, port.input, .{ .boolean = value });
    }

    fn setGenerationInput(self: *Interpreter, property: Property, value: Generation) !void {
        const port = self.root.port(property) orelse return error.UnknownProperty;
        try self.values.put(self.allocator, port.input, .{ .generation = value });
    }

    fn read(self: *const Interpreter, coordinate: StitchedCompositions.Value) bool {
        return self.readValue(coordinate).boolean;
    }

    fn readValue(self: *const Interpreter, coordinate: StitchedCompositions.Value) Payload {
        var current = coordinate;
        while (true) {
            if (self.values.get(current)) |value| return value;
            current = self.source(current) orelse unreachable;
        }
    }

    fn source(self: *const Interpreter, coordinate: StitchedCompositions.Value) ?StitchedCompositions.Value {
        var graph = self.root;
        var base: u64 = 0;
        while (true) switch (graph) {
            .stitch => |stitch| {
                const relative = coordinate.instance - base;
                if (stitch.connections.get(.{ .instance = relative, .local = coordinate.local })) |producer|
                    return StitchedCompositions.shift(producer, base);
                if (relative < stitch.split) {
                    graph = stitch.left;
                } else {
                    base += stitch.split;
                    graph = stitch.right;
                }
            },
            .leaf => |leaf| {
                const key: Composition.Value = .{ .instance = @enumFromInt(coordinate.instance - base), .local = coordinate.local };
                if (leaf.connections.get(key)) |producer| return StitchedCompositions.lift(producer, base);
                return null;
            },
        };
    }

    fn isBypassed(self: *const Interpreter, coordinate: StitchedCompositions.Operation) bool {
        var graph = self.root;
        var base: u64 = 0;
        while (true) switch (graph) {
            .stitch => |stitch| {
                const relative = coordinate.instance - base;
                if (stitch.bypass.contains(.{ .instance = relative, .local = coordinate.local })) return true;
                if (relative < stitch.split) {
                    graph = stitch.left;
                } else {
                    base += stitch.split;
                    graph = stitch.right;
                }
            },
            .leaf => |leaf| return leaf.bypass.contains(.{
                .instance = @enumFromInt(coordinate.instance - base),
                .local = coordinate.local,
            }),
        };
    }

    fn run(self: *Interpreter, graph: StitchedCompositions.Ref, base: u64) std.mem.Allocator.Error!?Diagnostic {
        switch (graph) {
            .stitch => |stitch| {
                if (try self.run(stitch.left, base)) |failure| return failure;
                return self.run(stitch.right, base + stitch.split);
            },
            .leaf => |leaf| {
                for (leaf.blocks.items, 0..) |block, instance| {
                    for (block.operations.items, 0..) |operation, index| {
                        const local: OperationId = @enumFromInt(index);
                        const coordinate: StitchedCompositions.Operation = .{ .instance = base + instance, .local = local };
                        const output: StitchedCompositions.Value = .{ .instance = coordinate.instance, .local = operation.result };
                        const result: Payload = switch (operation.action) {
                            .set => |value| .{ .boolean = value },
                            .fresh => .{ .generation = if (self.invocation) |invocation|
                                .{ .scoped_definition = .{ .invocation = invocation, .value = output } }
                            else
                                .{ .definition = output } },
                            .require_same => blk: {
                                const scoped: Composition.Operation = .{ .instance = @enumFromInt(instance), .local = local };
                                const input = leaf.operandAt(scoped, 0);
                                const other = leaf.operandAt(scoped, 1);
                                const actual = self.readValue(.{ .instance = coordinate.instance, .local = input });
                                const expected = self.readValue(.{ .instance = coordinate.instance, .local = other });
                                if (!std.meta.eql(actual.generation, expected.generation) and !self.isBypassed(coordinate)) return .{ .instance = coordinate.instance, .origin = operation.diagnostic.? };
                                break :blk actual;
                            },
                            .copy, .require => blk: {
                                const input = leaf.operand(.{ .instance = @enumFromInt(instance), .local = local });
                                const value = self.readValue(.{ .instance = coordinate.instance, .local = input });
                                if (operation.action == .require and value.boolean != operation.action.require and !self.isBypassed(coordinate))
                                    return .{ .instance = coordinate.instance, .origin = operation.diagnostic.? };
                                break :blk value;
                            },
                        };
                        try self.values.put(self.allocator, output, result);
                    }
                }
                return null;
            },
        }
    }
};

test "sparse compositional graph nested stitches agree with sequential outcomes" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .observation };

    for ([_]bool{ false, true }) |expected| {
        var copy: Block = .{};
        defer copy.deinit(allocator);
        try copy.emitFrom(allocator, b, a, .copy);
        var check: Block = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, b, .{ .require = expected });
        var left: Composition = .{};
        defer left.deinit(allocator);
        _ = try left.append(allocator, &copy);
        var right: Composition = .{};
        defer right.deinit(allocator);
        _ = try right.append(allocator, &check);
        var read = try StitchedCompositions.init(allocator, .{ .leaf = &left }, .{ .leaf = &right });
        defer read.deinit(allocator);
        var repeated = try StitchedCompositions.init(allocator, .{ .stitch = &read }, .{ .stitch = &read });
        defer repeated.deinit(allocator);

        for ([_]bool{ false, true }) |input| {
            const root: StitchedCompositions.Ref = .{ .stitch = &repeated };
            var interpreter: Interpreter = .{ .root = root, .allocator = allocator };
            defer interpreter.deinit();
            try interpreter.setInput(a, input);
            try interpreter.setInput(b, !input);
            const failure = try interpreter.run(root, 0);
            if (input != expected) {
                try std.testing.expectEqual(@as(?Diagnostic, .{
                    .instance = 1,
                    .origin = @enumFromInt(0),
                }), failure);
            } else {
                try std.testing.expectEqual(null, failure);
                try std.testing.expectEqual(input, interpreter.read(root.port(b).?.output));
            }
        }
    }
}

test "sparse compositional graph reads published seam facts without descending a skewed source" {
    const allocator = std.testing.allocator;
    const property: Property = .{ .region = 1, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, property, .{ .set = true });
    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, property, .{ .require = true });
    var left: Composition = .{};
    defer left.deinit(allocator);
    _ = try left.append(allocator, &writer);
    var right: Composition = .{};
    defer right.deinit(allocator);
    _ = try right.append(allocator, &reader);
    const empty: Composition = .{};

    var chain: [128]StitchedCompositions = undefined;
    var initialized: usize = 0;
    defer for (chain[0..initialized]) |*stitch| stitch.deinit(allocator);
    var source: StitchedCompositions.Ref = .{ .leaf = &left };
    for (&chain) |*stitch| {
        stitch.* = try StitchedCompositions.init(allocator, source, .{ .leaf = &empty });
        initialized += 1;
        source = .{ .stitch = stitch };
    }
    var composed = try StitchedCompositions.init(allocator, source, .{ .leaf = &right });
    defer composed.deinit(allocator);
    try std.testing.expectEqual(Composition.Stats{
        .ports = 1,
        .nodes = 1,
        .links = 2,
        .boundary_entries = 1,
        .routing_hops = 2,
        .frontier_nodes = 1,
    }, composed.stats);
    try std.testing.expectEqual(@as(usize, 1), composed.bypass.count());
}

test "sparse compositional graph physically drops redundant total writes on publication" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 1, .kind = .occupancy };
    const authority: Property = .{ .region = 2, .kind = .authority };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, occupancy, .{ .set = false });
    try writer.emit(allocator, authority, .{ .set = true });
    var graph: Composition = .{};
    defer graph.deinit(allocator);
    _ = try graph.append(allocator, &writer);
    const original: StitchedCompositions.Ref = .{ .leaf = &graph };
    var current = original;
    var fail = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const start = std.Io.Clock.awake.now(std.testing.io);
    for (0..10000) |_| {
        var next = try StitchedCompositions.publish(fail.allocator(), current, original);
        defer next.deinit(allocator);
        try std.testing.expect(next == .shared);
        current = next.ref();
    }
    const folded_ns = start.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
    try std.testing.expectEqual(@as(usize, 0), fail.allocations);

    var baseline = std.testing.FailingAllocator.init(allocator, .{});
    const baseline_start = std.Io.Clock.awake.now(std.testing.io);
    var live_bytes: usize = 0;
    for (0..10000) |_| {
        var stitched = try StitchedCompositions.init(baseline.allocator(), original, original);
        live_bytes = baseline.allocated_bytes - baseline.freed_bytes;
        stitched.deinit(baseline.allocator());
    }
    const baseline_ns = baseline_start.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
    try std.testing.expectEqual(baseline.allocated_bytes, baseline.freed_bytes);
    if (@import("builtin").mode == .ReleaseSafe) std.debug.print("overwrite stitch (10000): folded {d} ns, 0 allocations; ordinary {d} ns, {d} allocations, {d} total bytes, {d} live bytes per result\n", .{
        folded_ns, baseline_ns, baseline.allocations, baseline.allocated_bytes, live_bytes,
    });

    try std.testing.expectEqual(&graph, current.leaf);
    try std.testing.expectEqual(@as(u64, 1), current.count());

    var changed: Block = .{};
    defer changed.deinit(allocator);
    try changed.emit(allocator, occupancy, .{ .set = true });
    var update: Composition = .{};
    defer update.deinit(allocator);
    _ = try update.append(allocator, &changed);
    var result = try StitchedCompositions.publish(allocator, current, .{ .leaf = &update });
    defer result.deinit(allocator);
    try std.testing.expect(result == .stitched);
    try std.testing.expectEqual(true, result.ref().port(occupancy).?.known.?.boolean);
}

test "sparse compositional graph physically drops proved checks and keeps contradictions" {
    const allocator = std.testing.allocator;
    const property: Property = .{ .region = 1, .kind = .authority };
    var test_true: Block = .{};
    defer test_true.deinit(allocator);
    try test_true.emit(allocator, property, .{ .require = true });
    var test_false: Block = .{};
    defer test_false.deinit(allocator);
    try test_false.emit(allocator, property, .{ .require = false });
    var left: Composition = .{};
    defer left.deinit(allocator);
    _ = try left.append(allocator, &test_true);
    const original: StitchedCompositions.Ref = .{ .leaf = &left };
    var fail = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for (0..10000) |_| {
        var next = try StitchedCompositions.publish(fail.allocator(), original, original);
        defer next.deinit(allocator);
        try std.testing.expect(next == .shared);
        try std.testing.expectEqual(&left, next.ref().leaf);
    }

    var right: Composition = .{};
    defer right.deinit(allocator);
    _ = try right.append(allocator, &test_false);
    _ = try right.append(allocator, &test_true);
    try std.testing.expectEqual(Certificate.none, right.certificate);
    var result = try StitchedCompositions.publish(allocator, original, .{ .leaf = &right });
    defer result.deinit(allocator);
    try std.testing.expect(result == .stitched);
    const root = result.ref();
    var interpreter: Interpreter = .{ .root = root, .allocator = allocator };
    defer interpreter.deinit();
    try interpreter.setInput(property, true);
    const violation = (try interpreter.run(root, 0)).?;
    try std.testing.expectEqual(@as(u64, 1), violation.instance);
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(violation.origin));
}

test "sparse compositional graph shares a large frontier when one port changes" {
    const allocator = std.testing.allocator;
    var block: Block = .{};
    defer block.deinit(allocator);
    for (0..4096) |index|
        try block.emit(allocator, .{ .region = @intCast(index), .kind = .occupancy }, .{ .set = false });
    var large: Composition = .{};
    defer large.deinit(allocator);
    _ = try large.append(allocator, &block);
    const empty: Composition = .{};
    var published = try StitchedCompositions.init(allocator, .{ .leaf = &large }, .{ .leaf = &empty });
    defer published.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 8191), published.stats.frontier_nodes);
    for (0..4096) |index| {
        const key: Property = .{ .region = @intCast(index), .kind = .occupancy };
        try std.testing.expectEqual(false, published.ports.get(key).?.known.?.boolean);
    }

    const changed: Property = .{ .region = 2048, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, changed, .{ .set = true });
    var small: Composition = .{};
    defer small.deinit(allocator);
    _ = try small.append(allocator, &writer);
    var updated = try StitchedCompositions.init(allocator, .{ .stitch = &published }, .{ .leaf = &small });
    defer updated.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4096), updated.ports.count());
    try std.testing.expectEqual(@as(usize, 1), updated.stats.boundary_entries);
    try std.testing.expectEqual(@as(usize, 13), updated.stats.frontier_nodes);
    try std.testing.expectEqual(false, published.ports.get(changed).?.known.?.boolean);
    try std.testing.expectEqual(true, updated.ports.get(changed).?.known.?.boolean);
    const before = published.ports.root.?.branch.children[0];
    try std.testing.expectEqual(before, updated.ports.root.?.branch.children[0]);
}

const relocation = @import("effect_graph.zig");

// Translate the relocation fragment into one shared elementary block and
// published graphs. Identical function instantiations share their graph.
pub const CompiledRelocations = struct {
    const Summary = relocation.RelocationSummary;
    const Ref = StitchedCompositions.Ref;
    const Key = struct { summary: *const Summary, mapping: []const relocation.Region };
    const KeyContext = struct {
        pub fn hash(_: KeyContext, key: Key) u64 {
            return std.hash.Wyhash.hash(@intFromPtr(key.summary), std.mem.sliceAsBytes(key.mapping));
        }

        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.summary == b.summary and std.mem.eql(relocation.Region, a.mapping, b.mapping);
        }
    };

    arena: *std.heap.ArenaAllocator,
    elementary: *Block,
    root: Ref,
    region_count: usize,
    functions: std.HashMapUnmanaged(Key, Ref, KeyContext, std.hash_map.default_max_load_percentage) = .empty,
    moves: std.AutoHashMapUnmanaged([2]relocation.Region, Ref) = .empty,

    pub fn deinit(self: *CompiledRelocations) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
    }

    fn emitMove(block: *Block, allocator: std.mem.Allocator, operands: [2]relocation.Region) !void {
        for (relocation.relocation_steps) |step| {
            const region = @intFromEnum(operands[step.port]);
            switch (step.action) {
                .require_write => try block.emit(allocator, .{ .region = region, .kind = .authority }, .{ .require = true }),
                .require_occupancy => |expected| try block.emit(allocator, .{ .region = region, .kind = .occupancy }, .{ .require = expected == .occupied }),
                .update => |update| {
                    try block.emit(allocator, .{ .region = region, .kind = .occupancy }, .{ .set = update.value == .occupied });
                    if (update.retires_entry)
                        try block.emit(allocator, .{ .region = region, .kind = .observation }, .{ .set = false });
                },
            }
        }
    }

    fn move(self: *CompiledRelocations, operands: [2]relocation.Region) !Ref {
        if (self.moves.get(operands)) |graph| return graph;
        const allocator = self.arena.allocator();
        var substitution: Composition.Substitution = .empty;
        defer substitution.deinit(allocator);
        for (operands, 0..) |region, local|
            try substitution.put(allocator, @intCast(local), @intFromEnum(region));
        const graph = try allocator.create(Composition);
        graph.* = .{};
        _ = try graph.appendSpecializing(allocator, self.elementary, &substitution);
        const result: Ref = .{ .leaf = graph };
        try self.moves.put(allocator, operands, result);
        return result;
    }

    fn instantiate(self: *CompiledRelocations, summary: *const Summary, mapping: []const relocation.Region) anyerror!Ref {
        const key: Key = .{ .summary = summary, .mapping = mapping };
        if (self.functions.get(key)) |graph| return graph;
        const allocator = self.arena.allocator();
        var graph: ?Ref = null;
        for (summary.operations.items) |operation| {
            const next = switch (operation) {
                .move => |local| try self.move(.{ mapping[@intFromEnum(local.regions[0])], mapping[@intFromEnum(local.regions[1])] }),
                .call => |call| blk: {
                    var small: [8]relocation.Region = undefined;
                    const nested = if (call.mapping.len <= small.len)
                        small[0..call.mapping.len]
                    else
                        try allocator.alloc(relocation.Region, call.mapping.len);
                    defer if (call.mapping.len > small.len) allocator.free(nested);
                    for (nested, call.mapping) |*region, local| region.* = mapping[@intFromEnum(local)];
                    break :blk try self.instantiate(call.summary, nested);
                },
            };
            if (graph) |previous| {
                const published = try allocator.create(StitchedCompositions.Publication);
                published.* = try StitchedCompositions.publish(allocator, previous, next);
                graph = published.ref();
                if (published.* == .shared) allocator.destroy(published);
            } else {
                graph = next;
            }
        }
        const result = graph orelse self.root;
        try self.functions.put(allocator, .{
            .summary = summary,
            .mapping = try allocator.dupe(relocation.Region, mapping),
        }, result);
        return result;
    }

    pub fn init(allocator: std.mem.Allocator, summary: *const Summary) !CompiledRelocations {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const elementary = try arena.allocator().create(Block);
        elementary.* = .{};
        const empty = try arena.allocator().create(Composition);
        empty.* = .{};
        var result: CompiledRelocations = .{ .arena = arena, .elementary = elementary, .root = .{ .leaf = empty }, .region_count = summary.formals.len };
        const scratch = try allocator.alloc(relocation.Region, summary.formals.len);
        defer allocator.free(scratch);
        for (scratch, 0..) |*region, index| region.* = @enumFromInt(index);
        try emitMove(elementary, result.arena.allocator(), .{ @enumFromInt(0), @enumFromInt(1) });
        result.root = try result.instantiate(summary, scratch);
        return result;
    }

    // Return false for a violation. Only a normal exit publishes outputs.
    pub fn evaluate(self: *const CompiledRelocations, allocator: std.mem.Allocator, occupancy: []bool, writable: []const bool, observations: []bool) !bool {
        if (occupancy.len != self.region_count or occupancy.len != writable.len or occupancy.len != observations.len) return error.InvalidInterface;
        const root = self.root;
        var evaluation: Interpreter = .{ .root = root, .allocator = allocator };
        defer evaluation.deinit();
        for (0..occupancy.len) |index| {
            const region: u32 = std.math.cast(u32, index) orelse return error.InvalidInterface;
            for ([_]Property{
                .{ .region = region, .kind = .occupancy },
                .{ .region = region, .kind = .authority },
                .{ .region = region, .kind = .observation },
            }, [_]bool{ occupancy[index], writable[index], observations[index] }) |property, input| {
                if (root.port(property) != null) try evaluation.setInput(property, input);
            }
        }
        if (try evaluation.run(root, 0) != null) return false;
        for (0..occupancy.len) |index| {
            const region: u32 = @intCast(index);
            if (root.port(.{ .region = region, .kind = .occupancy })) |port|
                occupancy[index] = evaluation.read(port.output);
            if (root.port(.{ .region = region, .kind = .observation })) |port|
                observations[index] = evaluation.read(port.output);
        }
        return true;
    }
};

test "sparse compositional graph snapshots keep their generation across fresh shared instances" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var observe: Block = .{};
    defer observe.deinit(allocator);
    try observe.emitFrom(allocator, snapshot, generation, .copy);
    var renewal: Composition = .{};
    defer renewal.deinit(allocator);
    _ = try renewal.append(allocator, &renew);
    var observation: Composition = .{};
    defer observation.deinit(allocator);
    _ = try observation.append(allocator, &observe);
    var first = try StitchedCompositions.publish(allocator, .{ .leaf = &renewal }, .{ .leaf = &observation });
    defer first.deinit(allocator);
    var repeated = try StitchedCompositions.publish(allocator, first.ref(), .{ .leaf = &renewal });
    defer repeated.deinit(allocator);

    const root = repeated.ref();
    var interpreter: Interpreter = .{ .root = root, .allocator = allocator };
    defer interpreter.deinit();
    try std.testing.expectEqual(null, try interpreter.run(root, 0));
    const earlier = interpreter.readValue(root.port(snapshot).?.output).generation.definition;
    const current = interpreter.readValue(root.port(generation).?.output).generation.definition;
    try std.testing.expectEqual(@as(u64, 0), earlier.instance);
    try std.testing.expectEqual(@as(u64, 2), current.instance);
    try std.testing.expectEqual(earlier.local, current.local);

    var access: Block = .{};
    defer access.deinit(allocator);
    try access.emitOperands(allocator, generation, generation, snapshot, .require_same);
    var use: Composition = .{};
    defer use.deinit(allocator);
    _ = try use.append(allocator, &access);
    for ([_]StitchedCompositions.Ref{ first.ref(), repeated.ref() }, 0..) |prefix, index| {
        var checked = try StitchedCompositions.init(allocator, prefix, .{ .leaf = &use });
        defer checked.deinit(allocator);
        const graph: StitchedCompositions.Ref = .{ .stitch = &checked };
        var evaluation: Interpreter = .{ .root = graph, .allocator = allocator };
        defer evaluation.deinit();
        const violation = try evaluation.run(graph, 0);
        if (index == 0) {
            try std.testing.expectEqual(@as(usize, 1), checked.bypass.count());
            try std.testing.expectEqual(null, violation);
        } else {
            try std.testing.expectEqual(@as(u64, 3), violation.?.instance);
        }
    }
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for (0..1000) |_| {
        var published = try StitchedCompositions.publish(failing.allocator(), first.ref(), .{ .leaf = &use });
        defer published.deinit(allocator);
        try std.testing.expectEqual(first.ref().stitch, published.ref().stitch);
    }
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    var stale = try StitchedCompositions.publish(allocator, repeated.ref(), .{ .leaf = &use });
    defer stale.deinit(allocator);
    try std.testing.expect(stale == .stitched);
}

test "sparse compositional graph repairs the second operand of a generation check" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const other: Property = .{ .region = 2, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    try block.emitOperands(allocator, generation, generation, other, .require_same);
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, other.region, generation.region);

    var composed: Composition = .{};
    defer composed.deinit(allocator);
    _ = try composed.appendSpecializing(allocator, &block, &mapping);
    const check: Composition.Operation = .{ .instance = @enumFromInt(0), .local = @enumFromInt(1) };
    try std.testing.expectEqual(block.operations.items[0].result, composed.operandAt(check, 1));
    const graph: StitchedCompositions.Ref = .{ .leaf = &composed };
    var evaluation: Interpreter = .{ .root = graph, .allocator = allocator };
    defer evaluation.deinit();
    try std.testing.expectEqual(null, try evaluation.run(graph, 0));
}

// For a fixed generation-only interface, token equality is invariant under
// renaming. Canonical labels retain the partition of the live boundary.
const LoopFailure = struct { arm: usize, operation: Diagnostic };

const LoopInvocations = struct {
    next: u64 = 0,

    fn reserve(self: *LoopInvocations) !u64 {
        const id = self.next;
        self.next = std.math.add(u64, id, 1) catch return error.GenerationNamespaceExhausted;
        return id;
    }
};

fn GenerationClosure(comptime width: usize) type {
    return struct {
        const Self = @This();
        const Labels = [width]u32;
        const Tokens = [width]Generation;

        const Failure = LoopFailure;

        ports: [width]Property,
        entry: Labels,
        anchor_count: u32,
        normal: std.AutoArrayHashMapUnmanaged(Labels, void) = .empty,
        failures: std.AutoHashMapUnmanaged(Failure, void) = .empty,

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.normal.deinit(allocator);
            self.failures.deinit(allocator);
        }

        const Classes = std.AutoHashMapUnmanaged(Generation, u32);

        fn normalize(allocator: std.mem.Allocator, classes: *Classes, tokens: *const Tokens, anchors: u32) !struct { labels: Labels, next: u32 } {
            var labels: Labels = undefined;
            const next = try normalizeInto(allocator, classes, tokens, anchors, &labels);
            return .{ .labels = labels, .next = next };
        }

        fn normalizeInto(allocator: std.mem.Allocator, classes: *Classes, tokens: []const Generation, anchors: u32, labels: []u32) !u32 {
            classes.clearRetainingCapacity();
            var count = anchors;
            for (tokens, labels) |token, *label| {
                if (token == .boundary and token.boundary < anchors) {
                    label.* = token.boundary;
                    continue;
                }
                const entry = try classes.getOrPut(allocator, token);
                if (!entry.found_existing) {
                    entry.value_ptr.* = count;
                    count += 1;
                }
                label.* = entry.value_ptr.*;
            }
            return count;
        }

        fn anchorInputs(self: *const Self, allocator: std.mem.Allocator, input: Tokens) !Tokens {
            var classes: Classes = .empty;
            defer classes.deinit(allocator);
            const canonical = try normalize(allocator, &classes, &input, 0);
            if (!std.meta.eql(canonical.labels, self.entry)) return error.InvalidInterface;
            var anchors: Tokens = undefined;
            for (input, self.entry) |token, label| anchors[label] = token;
            return anchors;
        }

        // Output rows already belong to this closure. Resolve the common
        // entry bindings before visiting the rows.
        fn instantiate(self: *const Self, output: Labels, anchors: *const Tokens, invocation: u64) Tokens {
            var result: Tokens = undefined;
            for (output, &result) |label, *token| {
                token.* = if (label < self.anchor_count)
                    anchors[label]
                else
                    .{ .loop = .{ .invocation = invocation, .class = label - self.anchor_count } };
            }
            return result;
        }

        // Compose the loop relation with a continuation over its boundary.
        // Caller tokens must come from the same invocation namespace.
        fn continueWith(
            self: *const Self,
            allocator: std.mem.Allocator,
            invocations: *LoopInvocations,
            input: Tokens,
            continuation: StitchedCompositions.Ref,
            captured: []const struct { property: Property, token: Generation },
            visitor: anytype,
        ) !void {
            const anchors = try self.anchorInputs(allocator, input);
            var count: usize = 0;
            for (self.ports) |property| {
                if (continuation.port(property) != null) count += 1;
            }
            for (captured, 0..) |capture, index| {
                if (capture.property.kind != .generation or continuation.port(capture.property) == null)
                    return error.InvalidInterface;
                for (self.ports) |property| {
                    if (std.meta.eql(property, capture.property)) return error.InvalidInterface;
                }
                for (captured[0..index]) |previous| {
                    if (std.meta.eql(previous.property, capture.property)) return error.InvalidInterface;
                }
                count += 1;
            }
            if (count != continuation.frontier()) return error.InvalidInterface;
            const invocation = try invocations.reserve();
            var evaluation: Interpreter = .{ .root = continuation, .allocator = allocator };
            defer evaluation.deinit();
            var failures = self.failures.keyIterator();
            while (failures.next()) |failure| try visitor.loopFailure(failure.*);
            for (self.normal.keys()) |output| {
                const tokens = self.instantiate(output, &anchors, invocation);
                evaluation.invocation = try invocations.reserve();
                evaluation.values.clearRetainingCapacity();
                for (self.ports, tokens) |property, token| {
                    if (continuation.port(property) != null)
                        try evaluation.setGenerationInput(property, token);
                }
                for (captured) |capture|
                    try evaluation.setGenerationInput(capture.property, capture.token);
                if (try evaluation.run(continuation, 0)) |failure| {
                    try visitor.continuationFailure(failure);
                } else {
                    try visitor.normal(&evaluation);
                }
            }
        }

        const Arm = struct {
            graph: StitchedCompositions.Ref,
            guard: ?struct { left: usize, right: usize, equal: bool } = null,
        };

        fn componentRoot(parents: *[width]usize, index: usize) usize {
            var current = index;
            while (parents[current] != current) {
                parents[current] = parents[parents[current]];
                current = parents[current];
            }
            return current;
        }

        // Every arm is atomic. Its whole footprint, including its guard,
        // stays in one component. Equal entry tokens also stay together.
        fn indexPorts(allocator: std.mem.Allocator, ports: []const Property) !std.AutoHashMapUnmanaged(Property, usize) {
            var index: std.AutoHashMapUnmanaged(Property, usize) = .empty;
            errdefer index.deinit(allocator);
            for (ports, 0..) |property, ordinal| {
                if (property.kind != .generation) return error.InvalidInterface;
                const entry = try index.getOrPut(allocator, property);
                if (entry.found_existing) return error.InvalidInterface;
                entry.value_ptr.* = ordinal;
            }
            return index;
        }

        fn joinPort(parents: *[width]usize, first: *?usize, index: usize) void {
            if (first.*) |anchor| {
                const root = componentRoot(parents, index);
                parents[root] = componentRoot(parents, anchor);
            } else first.* = index;
        }

        fn components(allocator: std.mem.Allocator, arms: []const Arm, ports: [width]Property, entry: Labels) ![width]usize {
            var index_ports = try indexPorts(allocator, &ports);
            defer index_ports.deinit(allocator);
            var parents: [width]usize = undefined;
            var anchors: std.AutoHashMapUnmanaged(u32, usize) = .empty;
            defer anchors.deinit(allocator);
            for (entry, 0..) |label, index| {
                const anchor = try anchors.getOrPut(allocator, label);
                if (!anchor.found_existing) anchor.value_ptr.* = index;
                parents[index] = anchor.value_ptr.*;
            }
            for (arms) |arm| {
                var first: ?usize = null;
                if (arm.guard) |guard| {
                    if (guard.left >= width or guard.right >= width) return error.InvalidInterface;
                    first = guard.left;
                    const left = componentRoot(&parents, guard.left);
                    const right = componentRoot(&parents, guard.right);
                    parents[right] = left;
                }
                switch (arm.graph) {
                    .leaf => |leaf| for (leaf.boundary.keys()) |property| {
                        joinPort(&parents, &first, index_ports.get(property) orelse return error.InvalidInterface);
                    },
                    .stitch => |stitch| {
                        var iterator = stitch.ports.iterator();
                        while (iterator.next()) |port|
                            joinPort(&parents, &first, index_ports.get(port.key) orelse return error.InvalidInterface);
                    },
                }
            }
            for (0..width) |index| {
                const root = componentRoot(&parents, index);
                parents[index] = root;
            }
            return parents;
        }

        const Product = struct {
            // Labels below anchor_count name entry tokens. Other labels
            // are local to the factor and must never alias across factors.
            const Factor = struct {
                columns: []usize,
                rows: []u32,
                active: usize,
            };
            const Location = struct { factor: usize, column: usize };
            const Equality = struct {
                may_equal: bool,
                may_differ: bool,
                rows_visited: usize,
            };

            has_normal_exit: bool = true,
            locations: [width]Location = undefined,
            anchor_count: u32,
            factors: std.ArrayList(Factor) = .empty,
            failures: std.AutoHashMapUnmanaged(Failure, void) = .empty,

            // The component partition includes all equal entry anchors.
            // New generations are globally fresh and no arm can copy
            // across components, so different factors cannot share a token.
            fn equality(self: *const Product, left: usize, right: usize) Equality {
                if (!self.has_normal_exit)
                    return .{ .may_equal = false, .may_differ = false, .rows_visited = 0 };
                const a = self.locations[left];
                const b = self.locations[right];
                if (a.factor != b.factor)
                    return .{ .may_equal = false, .may_differ = true, .rows_visited = 0 };
                if (a.column == b.column)
                    return .{ .may_equal = true, .may_differ = false, .rows_visited = 0 };

                const factor = self.factors.items[a.factor];
                var result: Equality = .{ .may_equal = false, .may_differ = false, .rows_visited = 0 };
                var offset: usize = 0;
                while (offset < factor.active) : (offset += factor.columns.len) {
                    result.rows_visited += 1;
                    if (factor.rows[offset + a.column] == factor.rows[offset + b.column]) {
                        result.may_equal = true;
                    } else {
                        result.may_differ = true;
                    }
                    if (result.may_equal and result.may_differ) break;
                }
                return result;
            }

            // Refine only the normal relation. The returned flag is the
            // violation outcome on entry to this obligation.
            fn requireEqual(self: *Product, left: usize, right: usize) bool {
                if (!self.has_normal_exit or left == right) return false;
                const a = self.locations[left];
                const b = self.locations[right];
                if (a.factor != b.factor) {
                    self.has_normal_exit = false;
                    return true;
                }

                const factor = &self.factors.items[a.factor];
                const stride = factor.columns.len;
                var read: usize = 0;
                var write: usize = 0;
                while (read < factor.active) : (read += stride) {
                    const row = factor.rows[read..][0..stride];
                    if (row[a.column] != row[b.column]) continue;
                    if (write != read) @memcpy(factor.rows[write..][0..stride], row);
                    write += stride;
                }
                const violation = write != factor.active;
                factor.active = write;
                self.has_normal_exit = write != 0;
                return violation;
            }

            fn join(self: *Product, allocator: std.mem.Allocator, left: usize, right: usize) !void {
                const a = self.factors.items[left];
                const b = self.factors.items[right];
                const stride = a.columns.len + b.columns.len;
                const count = std.math.mul(usize, a.active / a.columns.len, b.active / b.columns.len) catch return error.GraphTooLarge;
                const size = std.math.mul(usize, count, stride) catch return error.GraphTooLarge;
                const columns = try allocator.alloc(usize, stride);
                errdefer allocator.free(columns);
                const rows = try allocator.alloc(u32, size);
                @memcpy(columns[0..a.columns.len], a.columns);
                @memcpy(columns[a.columns.len..], b.columns);

                var offset: usize = 0;
                var outer: usize = 0;
                while (outer < a.active) : (outer += a.columns.len) {
                    var inner: usize = 0;
                    while (inner < b.active) : (inner += b.columns.len) {
                        const row = rows[offset..][0..stride];
                        @memcpy(row[0..a.columns.len], a.rows[outer..][0..a.columns.len]);
                        for (row[a.columns.len..], b.rows[inner..][0..b.columns.len]) |*out, label| {
                            // Reserve the first anonymous labels for the
                            // left factor, even when it uses fewer classes.
                            out.* = if (label < self.anchor_count) label else label + @as(u32, @intCast(a.columns.len));
                        }
                        offset += stride;
                    }
                }
                for (columns, 0..) |global, column|
                    self.locations[global] = .{ .factor = left, .column = column };
                self.factors.items[left] = .{ .columns = columns, .rows = rows, .active = rows.len };
                self.factors.items[right] = .{ .columns = &.{}, .rows = &.{}, .active = 0 };
                allocator.free(a.columns);
                allocator.free(a.rows);
                allocator.free(b.columns);
                allocator.free(b.rows);
            }

            // Copy each correlated source value along the normal
            // relation, joining only the two factors it connects.
            fn copy(self: *Product, allocator: std.mem.Allocator, destination: usize, source: usize) !void {
                if (!self.has_normal_exit or destination == source) return;
                const from = self.locations[source];
                const original_to = self.locations[destination];
                const source_factor = self.factors.items[from.factor];
                var stride = source_factor.columns.len;
                var row_count = source_factor.active / stride;
                if (from.factor != original_to.factor) {
                    const destination_factor = self.factors.items[original_to.factor];
                    stride += destination_factor.columns.len;
                    row_count = std.math.mul(usize, row_count, destination_factor.active / destination_factor.columns.len) catch return error.GraphTooLarge;
                }
                var classes: Classes = .empty;
                defer classes.deinit(allocator);
                try classes.ensureTotalCapacity(allocator, @intCast(stride));
                var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
                defer seen.deinit(allocator);
                try seen.ensureTotalCapacity(allocator, row_count);
                const tokens = try allocator.alloc(Generation, stride);
                defer allocator.free(tokens);
                const normalized = try allocator.alloc(u32, stride);
                defer allocator.free(normalized);

                if (from.factor != original_to.factor)
                    try self.join(allocator, from.factor, original_to.factor);
                const to = self.locations[destination];
                const factor = &self.factors.items[from.factor];

                var read: usize = 0;
                var write: usize = 0;
                while (read < factor.active) : (read += stride) {
                    const row = factor.rows[read..][0..stride];
                    for (row, tokens) |label, *token| token.* = .{ .boundary = label };
                    tokens[to.column] = tokens[from.column];
                    // The reserved index has space for every class in a row.
                    _ = normalizeInto(allocator, &classes, tokens, self.anchor_count, normalized) catch unreachable;
                    if (seen.contains(std.mem.sliceAsBytes(normalized))) continue;
                    const retained = factor.rows[write..][0..stride];
                    @memcpy(retained, normalized);
                    seen.putAssumeCapacityNoClobber(std.mem.sliceAsBytes(retained), {});
                    write += stride;
                }
                factor.active = write;
            }

            fn deinit(self: *Product, allocator: std.mem.Allocator) void {
                for (self.factors.items) |factor| {
                    allocator.free(factor.columns);
                    allocator.free(factor.rows);
                }
                self.factors.deinit(allocator);
                self.failures.deinit(allocator);
            }
        };

        fn closeFactored(allocator: std.mem.Allocator, arms: []const Arm, ports: [width]Property, entry: Labels) !Product {
            const partition = try components(allocator, arms, ports, entry);
            var classes: Classes = .empty;
            defer classes.deinit(allocator);
            var tokens: Tokens = undefined;
            for (entry, &tokens) |label, *token| token.* = .{ .boundary = label };
            const canonical = try normalize(allocator, &classes, &tokens, 0);
            var result: Product = .{ .anchor_count = canonical.next };
            errdefer result.deinit(allocator);
            var local_arms: std.ArrayList(Arm) = .empty;
            defer local_arms.deinit(allocator);
            var indices: std.ArrayList(usize) = .empty;
            defer indices.deinit(allocator);
            var index_ports = try indexPorts(allocator, &ports);
            defer index_ports.deinit(allocator);
            var first_arm = [_]?usize{null} ** width;
            const next_arm = try allocator.alloc(?usize, arms.len);
            defer allocator.free(next_arm);
            var ordinal = arms.len;
            while (ordinal != 0) {
                ordinal -= 1;
                const arm = arms[ordinal];
                const port = if (arm.guard) |guard| guard.left else blk: {
                    const property = switch (arm.graph) {
                        .leaf => |leaf| if (leaf.boundary.count() != 0) leaf.boundary.keys()[0] else continue,
                        .stitch => |stitch| key: {
                            var iterator = stitch.ports.iterator();
                            break :key (iterator.next() orelse continue).key;
                        },
                    };
                    break :blk index_ports.get(property).?;
                };
                const root = partition[port];
                next_arm[ordinal] = first_arm[root];
                first_arm[root] = ordinal;
            }
            var first_column = [_]?usize{null} ** width;
            var next_column: [width]?usize = undefined;
            var counts = [_]usize{0} ** width;
            var column = width;
            while (column != 0) {
                column -= 1;
                const root = partition[column];
                next_column[column] = first_column[root];
                first_column[root] = column;
                counts[root] += 1;
            }

            for (counts, 0..) |column_count, root| {
                if (column_count == 0) continue;
                local_arms.clearRetainingCapacity();
                indices.clearRetainingCapacity();
                var arm_index = first_arm[root];
                while (arm_index) |index| : (arm_index = next_arm[index]) {
                    try local_arms.append(allocator, arms[index]);
                    try indices.append(allocator, index);
                }
                const columns = try allocator.alloc(usize, column_count);
                errdefer allocator.free(columns);
                var port_index = first_column[root];
                for (columns) |*output| {
                    output.* = port_index.?;
                    port_index = next_column[output.*];
                }
                const local_ports = try allocator.alloc(Property, column_count);
                defer allocator.free(local_ports);
                const local_entry = try allocator.alloc(u32, column_count);
                defer allocator.free(local_entry);
                for (columns, local_ports, local_entry) |global, *port, *label| {
                    port.* = ports[global];
                    label.* = canonical.labels[global];
                }
                for (local_arms.items) |*arm| {
                    if (arm.guard) |*guard| {
                        guard.left = std.mem.indexOfScalar(usize, columns, guard.left).?;
                        guard.right = std.mem.indexOfScalar(usize, columns, guard.right).?;
                    }
                }
                var closure = try solve(allocator, local_arms.items, local_ports, local_entry, result.anchor_count);
                defer closure.deinit(allocator);
                const row_size = std.math.mul(usize, closure.normal.count(), column_count) catch return error.GraphTooLarge;
                const rows = try allocator.alloc(u32, row_size);
                errdefer allocator.free(rows);
                for (closure.normal.keys(), 0..) |state, row|
                    @memcpy(std.mem.sliceAsBytes(rows[row * column_count ..][0..column_count]), state);
                var failures = closure.failures.keyIterator();
                while (failures.next()) |failure| {
                    try result.failures.put(allocator, .{
                        .arm = indices.items[failure.arm],
                        .operation = failure.operation,
                    }, {});
                }
                for (columns, 0..) |global, local|
                    result.locations[global] = .{ .factor = result.factors.items.len, .column = local };
                try result.factors.append(allocator, .{ .columns = columns, .rows = rows, .active = rows.len });
            }
            return result;
        }

        fn close(allocator: std.mem.Allocator, arms: []const Arm, ports: [width]Property, entry: Labels) !Self {
            var index_ports = try indexPorts(allocator, &ports);
            index_ports.deinit(allocator);
            var classes: Classes = .empty;
            defer classes.deinit(allocator);
            var tokens: Tokens = undefined;
            for (entry, &tokens) |label, *token| token.* = .{ .boundary = label };
            const canonical = try normalize(allocator, &classes, &tokens, 0);
            var result: Self = .{ .ports = ports, .entry = canonical.labels, .anchor_count = canonical.next };
            errdefer result.deinit(allocator);
            var solved = try solve(allocator, arms, &ports, &canonical.labels, canonical.next);
            defer solved.deinit(allocator);
            for (solved.normal.keys()) |bytes| {
                var state: Labels = undefined;
                @memcpy(std.mem.asBytes(&state), bytes);
                try result.normal.put(allocator, state, {});
            }
            result.failures = solved.failures;
            solved.failures = .empty;
            return result;
        }

        const Solved = struct {
            normal: std.StringArrayHashMapUnmanaged(void) = .empty,
            failures: std.AutoHashMapUnmanaged(Failure, void) = .empty,

            fn deinit(self: *Solved, allocator: std.mem.Allocator) void {
                for (self.normal.keys()) |row| allocator.free(row);
                self.normal.deinit(allocator);
                self.failures.deinit(allocator);
            }

            fn record(self: *Solved, allocator: std.mem.Allocator, labels: []const u32) !void {
                const bytes = std.mem.sliceAsBytes(labels);
                if (self.normal.contains(bytes)) return;
                const copy = try allocator.dupe(u8, bytes);
                errdefer allocator.free(copy);
                try self.normal.put(allocator, copy, {});
            }
        };

        fn solve(allocator: std.mem.Allocator, arms: []const Arm, ports: []const Property, entry: []const u32, anchor_count: u32) !Solved {
            const size = std.math.mul(usize, ports.len, arms.len) catch return error.GraphTooLarge;
            const boundaries = try allocator.alloc(?StitchedCompositions.Port, size);
            defer allocator.free(boundaries);
            for (arms, 0..) |arm, index| {
                const boundary = boundaries[index * ports.len ..][0..ports.len];
                if (arm.guard) |guard| {
                    if (guard.left >= ports.len or guard.right >= ports.len) return error.InvalidInterface;
                }
                var count: usize = 0;
                for (ports, boundary) |property, *port| {
                    port.* = arm.graph.port(property);
                    if (port.* != null) count += 1;
                }
                if (arm.graph.frontier() != count) return error.InvalidInterface;
            }
            var result: Solved = .{};
            errdefer result.deinit(allocator);
            try result.record(allocator, entry);
            if (arms.len == 0) return result;
            var evaluation: Interpreter = .{ .root = arms[0].graph, .allocator = allocator };
            defer evaluation.deinit();
            const state = try allocator.alloc(u32, ports.len);
            defer allocator.free(state);
            const output = try allocator.alloc(u32, ports.len);
            defer allocator.free(output);
            const tokens = try allocator.alloc(Generation, ports.len);
            defer allocator.free(tokens);
            var classes: Classes = .empty;
            defer classes.deinit(allocator);
            var cursor: usize = 0;
            while (cursor < result.normal.count()) : (cursor += 1) {
                @memcpy(std.mem.sliceAsBytes(state), result.normal.keys()[cursor]);
                for (arms, 0..) |arm, index| {
                    const boundary = boundaries[index * ports.len ..][0..ports.len];
                    if (arm.guard) |guard| {
                        if ((state[guard.left] == state[guard.right]) != guard.equal) continue;
                    }
                    evaluation.root = arm.graph;
                    evaluation.values.clearRetainingCapacity();
                    for (boundary, state) |port, label| {
                        if (port) |used|
                            try evaluation.values.put(allocator, used.input, .{ .generation = .{ .boundary = label } });
                    }
                    if (try evaluation.run(arm.graph, 0)) |failure| {
                        try result.failures.put(allocator, .{ .arm = index, .operation = failure }, {});
                        continue;
                    }
                    for (boundary, state, tokens) |port, label, *token| {
                        token.* = if (port) |used|
                            evaluation.readValue(used.output).generation
                        else
                            .{ .boundary = label };
                    }
                    _ = try normalizeInto(allocator, &classes, tokens, anchor_count, output);
                    try result.record(allocator, output);
                }
            }
            return result;
        }
    };
}

test "sparse compositional graph closes generation loops by boundary equality" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    var body: Block = .{};
    defer body.deinit(allocator);
    try body.emitOperands(allocator, generation, generation, snapshot, .require_same);
    try body.emit(allocator, generation, .fresh);
    var graph: Composition = .{};
    defer graph.deinit(allocator);
    _ = try graph.append(allocator, &body);

    const Closure = GenerationClosure(2);
    const root: StitchedCompositions.Ref = .{ .leaf = &graph };
    var stale = try Closure.close(allocator, &.{.{ .graph = root }}, .{ generation, snapshot }, .{ 7, 7 });
    defer stale.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), stale.normal.count());
    try std.testing.expect(stale.normal.contains(.{ 0, 0 }));
    try std.testing.expect(stale.normal.contains(.{ 1, 0 }));
    var failures = stale.failures.keyIterator();
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(failures.next().?.operation.origin));

    // Reacquiring the snapshot at the end of each iteration keeps
    // equality, although the concrete generation changes every time.
    var refreshed: Block = .{};
    defer refreshed.deinit(allocator);
    try refreshed.emitOperands(allocator, generation, generation, snapshot, .require_same);
    try refreshed.emit(allocator, generation, .fresh);
    try refreshed.emitFrom(allocator, snapshot, generation, .copy);
    var refreshed_graph: Composition = .{};
    defer refreshed_graph.deinit(allocator);
    _ = try refreshed_graph.append(allocator, &refreshed);
    var live = try Closure.close(allocator, &.{.{ .graph = .{ .leaf = &refreshed_graph } }}, .{ generation, snapshot }, .{ 7, 7 });
    defer live.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), live.anchor_count);
    try std.testing.expectEqual(@as(usize, 2), live.normal.count());
    try std.testing.expect(live.normal.contains(live.entry));
    try std.testing.expect(live.normal.contains(.{ 1, 1 }));
    try std.testing.expectEqual(@as(usize, 0), live.failures.count());
}

test "sparse compositional graph closes alternatives without mixing their generation updates" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const left: Property = .{ .region = 2, .kind = .generation };
    const right: Property = .{ .region = 3, .kind = .generation };
    var blocks = [_]Block{.{}} ** 4;
    defer for (&blocks) |*block| block.deinit(allocator);
    for ([_]Property{ left, right }, 0..) |snapshot, index| {
        try blocks[index].emit(allocator, generation, .fresh);
        try blocks[index].emitFrom(allocator, snapshot, generation, .copy);
        try blocks[index + 2].emitOperands(allocator, generation, generation, snapshot, .require_same);
    }
    var graphs = [_]Composition{.{}} ** 4;
    defer for (&graphs) |*graph| graph.deinit(allocator);
    var arms: [4]GenerationClosure(3).Arm = undefined;
    for (&graphs, &blocks, &arms) |*graph, *block, *arm| {
        _ = try graph.append(allocator, block);
        arm.* = .{ .graph = .{ .leaf = graph } };
    }

    var closure = try GenerationClosure(3).close(allocator, &arms, .{ generation, left, right }, .{ 0, 0, 0 });
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), closure.normal.count());
    try std.testing.expect(closure.normal.contains(.{ 0, 0, 0 }));
    try std.testing.expect(closure.normal.contains(.{ 1, 1, 0 }));
    try std.testing.expect(closure.normal.contains(.{ 1, 0, 1 }));
    try std.testing.expect(closure.normal.contains(.{ 1, 1, 2 }));
    try std.testing.expect(closure.normal.contains(.{ 1, 2, 1 }));
    try std.testing.expectEqual(@as(usize, 2), closure.failures.count());
    for (2..4) |arm| {
        try std.testing.expect(closure.failures.contains(.{
            .arm = arm,
            .operation = .{ .instance = 0, .origin = @enumFromInt(0) },
        }));
    }

    var product = try GenerationClosure(3).closeFactored(allocator, &arms, .{ generation, left, right }, .{ 0, 0, 0 });
    defer product.deinit(allocator);
    const validity = product.equality(0, 1);
    try std.testing.expect(validity.may_equal and validity.may_differ);
    try std.testing.expect(validity.rows_visited <= closure.normal.count());
    try std.testing.expectEqual(closure.failures.count(), product.failures.count());

    try std.testing.expect(product.requireEqual(0, 1));
    try std.testing.expect(product.has_normal_exit);
    const refined = product.equality(0, 1);
    try std.testing.expect(refined.may_equal and !refined.may_differ);
    try std.testing.expect(!product.requireEqual(0, 1));
    try std.testing.expectEqual(closure.failures.count(), product.failures.count());

    // Refresh the other observation on every remaining normal exit.
    try product.copy(allocator, 2, 0);
    const factor = product.factors.items[0];
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 1, 1, 1 }, factor.rows[0..factor.active]);
    const refreshed = product.equality(0, 2);
    try std.testing.expect(refreshed.may_equal and !refreshed.may_differ);
    try std.testing.expect(!product.requireEqual(1, 2));

    // A read arm guarded by that same equality is disabled on stale
    // inputs. The renewal arms and their correlated exits are unchanged.
    arms[2].guard = .{ .left = 0, .right = 1, .equal = true };
    arms[3].guard = .{ .left = 0, .right = 2, .equal = true };
    var guarded = try GenerationClosure(3).close(allocator, &arms, .{ generation, left, right }, .{ 0, 0, 0 });
    defer guarded.deinit(allocator);
    try std.testing.expectEqual(closure.normal.count(), guarded.normal.count());
    for (closure.normal.keys()) |state| try std.testing.expect(guarded.normal.contains(state));
    try std.testing.expectEqual(@as(usize, 0), guarded.failures.count());

    // Negating one guard enables its check precisely when it can fail.
    arms[3].guard.?.equal = false;
    var negated = try GenerationClosure(3).close(allocator, &arms, .{ generation, left, right }, .{ 0, 0, 0 });
    defer negated.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), negated.failures.count());
    try std.testing.expect(negated.failures.contains(.{
        .arm = 3,
        .operation = .{ .instance = 0, .origin = @enumFromInt(0) },
    }));
}

test "sparse compositional graph instantiates loop outputs against a retained caller snapshot" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const saved: Property = .{ .region = 2, .kind = .generation };
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var body: Composition = .{};
    defer body.deinit(allocator);
    _ = try body.append(allocator, &renew);
    const Closure = GenerationClosure(1);
    var closure = try Closure.close(allocator, &.{.{ .graph = .{ .leaf = &body } }}, .{generation}, .{0});
    defer closure.deinit(allocator);

    var compare: Block = .{};
    defer compare.deinit(allocator);
    try compare.emitOperands(allocator, generation, generation, saved, .require_same);
    var continuation: Composition = .{};
    defer continuation.deinit(allocator);
    _ = try continuation.append(allocator, &compare);
    const graph: StitchedCompositions.Ref = .{ .leaf = &continuation };
    const original: Generation = .{ .definition = .{ .instance = 0, .local = @enumFromInt(0) } };
    const Visitor = struct {
        normal_count: usize = 0,
        continuation_failures: usize = 0,
        loop_failures: usize = 0,

        fn normal(self: *@This(), evaluation: *const Interpreter) !void {
            try std.testing.expectEqualDeep(original, evaluation.readValue(evaluation.root.port(generation).?.output).generation);
            self.normal_count += 1;
        }

        fn continuationFailure(self: *@This(), failure: Diagnostic) !void {
            try std.testing.expectEqual(@as(u64, 0), failure.instance);
            self.continuation_failures += 1;
        }

        fn loopFailure(self: *@This(), _: LoopFailure) !void {
            self.loop_failures += 1;
        }
    };
    var visitor: Visitor = .{};
    var invocations: LoopInvocations = .{};
    try closure.continueWith(allocator, &invocations, .{original}, graph, &.{.{ .property = saved, .token = original }}, &visitor);
    try std.testing.expectEqual(Visitor{ .normal_count = 1, .continuation_failures = 1 }, visitor);
    try std.testing.expectEqual(@as(u64, 3), invocations.next);

    var checked_body: Block = .{};
    defer checked_body.deinit(allocator);
    try checked_body.emitOperands(allocator, generation, generation, saved, .require_same);
    try checked_body.emit(allocator, generation, .fresh);
    var checked_graph: Composition = .{};
    defer checked_graph.deinit(allocator);
    _ = try checked_graph.append(allocator, &checked_body);
    var checked_loop = try GenerationClosure(2).close(
        allocator,
        &.{.{ .graph = .{ .leaf = &checked_graph } }},
        .{ generation, saved },
        .{ 0, 0 },
    );
    defer checked_loop.deinit(allocator);
    const unrelated: Generation = .{ .boundary = 50 };
    const next = invocations.next;
    try std.testing.expectError(error.InvalidInterface, checked_loop.continueWith(
        allocator,
        &invocations,
        .{ original, unrelated },
        graph,
        &.{},
        &visitor,
    ));
    try std.testing.expectEqual(next, invocations.next);
    visitor = .{};
    try checked_loop.continueWith(allocator, &invocations, .{ original, original }, graph, &.{}, &visitor);
    try std.testing.expectEqual(Visitor{ .normal_count = 1, .continuation_failures = 1, .loop_failures = 1 }, visitor);
}

test "sparse compositional graph indexes generation classes across a wide boundary" {
    const allocator = std.testing.allocator;
    const Closure = GenerationClosure(4096);
    var classes: Closure.Classes = .empty;
    defer classes.deinit(allocator);
    var tokens: Closure.Tokens = undefined;
    for (&tokens, 0..) |*token, index|
        token.* = .{ .boundary = @intCast(index) };
    const entry = try Closure.normalize(allocator, &classes, &tokens, 0);
    try std.testing.expectEqual(@as(u32, 4096), entry.next);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for (&tokens, 0..) |*token, index| {
        if (index % 2 == 0) continue;
        token.* = .{ .loop = .{ .invocation = 0, .class = @intCast(index / 4) } };
    }
    const current = try Closure.normalize(failing.allocator(), &classes, &tokens, entry.next);
    try std.testing.expectEqual(@as(u32, 5120), current.next);
    for (current.labels, 0..) |label, index|
        try std.testing.expectEqual(@as(u32, @intCast(if (index % 2 == 0) index else 4096 + index / 4)), label);
}

test "sparse compositional graph separates independent loop arms and joins correlated inputs" {
    const allocator = std.testing.allocator;
    const count = 64;
    const Closure = GenerationClosure(count);
    var ports: [count]Property = undefined;
    var labels: [count]u32 = undefined;
    var blocks = [_]Block{.{}} ** count;
    defer for (&blocks) |*block| block.deinit(allocator);
    var graphs = [_]Composition{.{}} ** count;
    defer for (&graphs) |*graph| graph.deinit(allocator);
    var arms: [count]Closure.Arm = undefined;
    for (&ports, &labels, &blocks, &graphs, &arms, 0..) |*port, *label, *block, *graph, *arm, index| {
        port.* = .{ .region = @intCast(index), .kind = .generation };
        label.* = @intCast(index);
        try block.emit(allocator, port.*, .fresh);
        _ = try graph.append(allocator, block);
        arm.* = .{ .graph = .{ .leaf = graph } };
    }
    const independent = try Closure.components(allocator, &arms, ports, labels);
    for (independent, 0..) |component, index| try std.testing.expectEqual(index, component);

    var product = try Closure.closeFactored(allocator, &arms, ports, labels);
    defer product.deinit(allocator);
    try std.testing.expectEqual(@as(usize, count), product.factors.items.len);
    try std.testing.expectEqual(@as(usize, 0), product.failures.count());
    for (product.factors.items, 0..) |factor, index| {
        try std.testing.expectEqualSlices(usize, &.{index}, factor.columns);
        try std.testing.expectEqualSlices(u32, &.{ @intCast(index), count }, factor.rows);
    }

    const cross = product.equality(0, count - 1);
    try std.testing.expect(!cross.may_equal and cross.may_differ);
    try std.testing.expectEqual(@as(usize, 0), cross.rows_visited);

    try product.copy(allocator, count - 1, 0);
    const copied = product.equality(0, count - 1);
    try std.testing.expect(copied.may_equal and !copied.may_differ);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, count, count }, product.factors.items[0].rows[0..4]);
    try std.testing.expect(product.requireEqual(0, count - 2));
    try std.testing.expect(!product.has_normal_exit);
    try std.testing.expect(!product.requireEqual(0, count - 1));

    const Small = GenerationClosure(2);
    const small_arms = [_]Small.Arm{ .{ .graph = arms[0].graph }, .{ .graph = arms[1].graph } };
    var joint = try Small.close(allocator, &small_arms, ports[0..2].*, .{ 0, 1 });
    defer joint.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), joint.normal.count());
    var small_product = try Small.closeFactored(allocator, &small_arms, ports[0..2].*, .{ 0, 1 });
    defer small_product.deinit(allocator);
    const factors = small_product.factors.items;
    try std.testing.expectEqual(@as(usize, 2), factors.len);
    for (factors[0].rows) |left| {
        for (factors[1].rows) |right| {
            const distinct = if (left == small_product.anchor_count and right == small_product.anchor_count) right + 1 else right;
            try std.testing.expect(joint.normal.contains(.{ left, distinct }));
        }
    }
    // Joint normalization numbers the two anonymous classes apart.
    try std.testing.expect(joint.normal.contains(.{ 2, 3 }));

    labels[3] = labels[5];
    arms[0].guard = .{ .left = 3, .right = 4, .equal = true };
    const merged = try Closure.components(allocator, &arms, ports, labels);
    for ([_]usize{ 3, 4, 5 }) |index| try std.testing.expectEqual(merged[0], merged[index]);
    try std.testing.expect(merged[6] != merged[0]);
}

// A straight-line symbolic transformer. Unmentioned properties are framed.
// Outputs share terms, and obligations retain the terms seen at the check.
const SymbolicTransfer = struct {
    const Term = union(enum) {
        input: Property,
        boolean: bool,
        fresh: u64,
    };
    const Check = struct { operation: ?DiagnosticId, left: Term, right: Term };
    const Comparison = enum { equal, distinct, unknown };

    outputs: std.AutoArrayHashMapUnmanaged(Property, Term) = .empty,
    checks: std.ArrayList(Check) = .empty,
    has_normal_exit: bool = true,
    fresh_extent: u64 = 0,

    fn deinit(self: *SymbolicTransfer, allocator: std.mem.Allocator) void {
        self.outputs.deinit(allocator);
        self.checks.deinit(allocator);
    }

    fn compare(a: Term, b: Term) Comparison {
        if (std.meta.eql(a, b)) return .equal;
        if (a == .fresh or b == .fresh or (a == .boolean and b == .boolean)) return .distinct;
        return .unknown;
    }

    const Equalities = std.AutoHashMapUnmanaged(Term, Term);

    fn representative(equalities: *Equalities, term: Term) Term {
        var current = term;
        while (equalities.getPtr(current)) |parent| {
            const next = parent.*;
            if (equalities.get(next)) |grandparent| parent.* = grandparent;
            current = parent.*;
        }
        return current;
    }

    fn require(self: *SymbolicTransfer, allocator: std.mem.Allocator, equalities: *Equalities, check: Check) !bool {
        const left = representative(equalities, check.left);
        const right = representative(equalities, check.right);
        switch (compare(left, right)) {
            .equal => return true,
            .distinct => {
                if (check.operation != null) {
                    // Once the comparison is false on every continuation,
                    // its diagnostic no longer needs either snapshot.
                    try self.checks.append(allocator, .{
                        .operation = check.operation,
                        .left = .{ .boolean = false },
                        .right = .{ .boolean = true },
                    });
                }
                self.has_normal_exit = false;
                return false;
            },
            .unknown => {
                try self.checks.append(allocator, check);
                // Constants remain representatives when a check proves
                // an input equals a constant on the normal continuation.
                if (left == .input) {
                    try equalities.put(allocator, left, right);
                } else {
                    try equalities.put(allocator, right, left);
                }
                return true;
            },
        }
    }

    // A guard refines the normal path like a check, but its false
    // edge disables the arm rather than reporting a violation.
    fn guarded(allocator: std.mem.Allocator, left: Property, right: Property, body: *const SymbolicTransfer) !SymbolicTransfer {
        if (left.kind != right.kind) return error.InvalidProperty;
        var guard: SymbolicTransfer = .{};
        defer guard.deinit(allocator);
        var equalities: Equalities = .empty;
        defer equalities.deinit(allocator);
        _ = try guard.require(allocator, &equalities, .{
            .operation = null,
            .left = .{ .input = left },
            .right = .{ .input = right },
        });
        return guard.then(allocator, body);
    }

    fn output(self: *const SymbolicTransfer, property: Property) Term {
        return self.outputs.get(property) orelse .{ .input = property };
    }

    fn resolve(prefix: *const SymbolicTransfer, term: Term) Term {
        return switch (term) {
            .input => |property| prefix.output(property),
            .fresh => |identity| .{ .fresh = prefix.fresh_extent + identity },
            .boolean => term,
        };
    }

    fn bindEquivalent(left: Term, right: Term, forward: []?u64, reverse: []?u64) bool {
        if (left != .fresh or right != .fresh) return std.meta.eql(left, right);
        const a = left.fresh;
        const b = right.fresh;
        if (forward[a]) |bound| return bound == b;
        if (reverse[b] != null) return false;
        forward[a] = b;
        reverse[b] = a;
        return true;
    }

    fn equivalent(self: *const SymbolicTransfer, allocator: std.mem.Allocator, other: *const SymbolicTransfer) !bool {
        if (self.has_normal_exit != other.has_normal_exit or self.fresh_extent != other.fresh_extent or
            self.outputs.count() != other.outputs.count() or self.checks.items.len != other.checks.items.len) return false;
        const forward = try allocator.alloc(?u64, @intCast(self.fresh_extent));
        defer allocator.free(forward);
        const reverse = try allocator.alloc(?u64, forward.len);
        defer allocator.free(reverse);
        @memset(forward, null);
        @memset(reverse, null);
        for (self.checks.items, other.checks.items) |a, b| {
            if (a.operation != b.operation or !bindEquivalent(a.left, b.left, forward, reverse) or
                !bindEquivalent(a.right, b.right, forward, reverse)) return false;
        }
        for (self.outputs.keys(), self.outputs.values()) |property, left| {
            const right = other.outputs.get(property) orelse return false;
            if (!bindEquivalent(left, right, forward, reverse)) return false;
        }
        return true;
    }

    const Orbit = struct {
        transfers: std.ArrayList(SymbolicTransfer) = .empty,

        fn deinit(self: *Orbit, allocator: std.mem.Allocator) void {
            for (self.transfers.items) |*transfer| transfer.deinit(allocator);
            self.transfers.deinit(allocator);
        }
    };

    // Each row is a path transformer from the original symbolic entry.
    // Close the set under each arm, retaining terminal rows for diagnostics.
    fn repeat(allocator: std.mem.Allocator, arms: []const SymbolicTransfer) !Orbit {
        var result: Orbit = .{};
        errdefer result.deinit(allocator);
        try result.transfers.append(allocator, .{});
        var cursor: usize = 0;
        while (cursor < result.transfers.items.len) : (cursor += 1) {
            if (!result.transfers.items[cursor].has_normal_exit) continue;
            for (arms) |*arm| {
                var next = try result.transfers.items[cursor].then(allocator, arm);
                errdefer next.deinit(allocator);
                for (result.transfers.items) |*prior| {
                    if (try prior.equivalent(allocator, &next)) {
                        next.deinit(allocator);
                        break;
                    }
                } else try result.transfers.append(allocator, next);
            }
        }
        return result;
    }

    fn renameFresh(term: *Term, allocator: std.mem.Allocator, names: *std.AutoHashMapUnmanaged(u64, u64)) !void {
        if (term.* != .fresh) return;
        const entry = try names.getOrPut(allocator, term.fresh);
        if (!entry.found_existing) entry.value_ptr.* = names.count() - 1;
        term.fresh = entry.value_ptr.*;
    }

    fn compactFresh(self: *SymbolicTransfer, allocator: std.mem.Allocator) !void {
        if (self.fresh_extent == 0) return;
        var names: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer names.deinit(allocator);
        // Diagnostics are roots even when no path can return normally.
        for (self.checks.items) |*check| {
            try renameFresh(&check.left, allocator, &names);
            try renameFresh(&check.right, allocator, &names);
        }
        for (self.outputs.values()) |*term| try renameFresh(term, allocator, &names);
        self.fresh_extent = names.count();
    }

    // Both summaries use the same exact property coordinates. Read every
    // suffix input from the unchanged prefix interface simultaneously.
    fn then(prefix: *const SymbolicTransfer, allocator: std.mem.Allocator, suffix: *const SymbolicTransfer) !SymbolicTransfer {
        var result: SymbolicTransfer = .{ .fresh_extent = prefix.fresh_extent };
        errdefer result.deinit(allocator);
        var equalities: Equalities = .empty;
        defer equalities.deinit(allocator);
        for (prefix.checks.items) |check| {
            if (!try result.require(allocator, &equalities, check)) break;
        }
        if (!prefix.has_normal_exit) {
            result.has_normal_exit = false;
            return result;
        }
        result.fresh_extent = std.math.add(u64, prefix.fresh_extent, suffix.fresh_extent) catch return error.GraphTooLarge;
        for (suffix.checks.items) |check| {
            if (!try result.require(allocator, &equalities, .{
                .operation = check.operation,
                .left = prefix.resolve(check.left),
                .right = prefix.resolve(check.right),
            })) {
                try result.compactFresh(allocator);
                return result;
            }
        }
        result.has_normal_exit = suffix.has_normal_exit;
        if (!result.has_normal_exit) {
            try result.compactFresh(allocator);
            return result;
        }
        result.outputs = try prefix.outputs.clone(allocator);
        for (suffix.outputs.keys(), suffix.outputs.values()) |property, term| {
            const value = prefix.resolve(term);
            if (std.meta.eql(value, Term{ .input = property })) {
                _ = result.outputs.swapRemove(property);
            } else {
                try result.outputs.put(allocator, property, value);
            }
        }
        try result.compactFresh(allocator);
        return result;
    }

    // Interpret the same def-use block as the concrete oracle. Fresh
    // coordinates belong to this block; later instantiation must scope them.
    fn summarize(allocator: std.mem.Allocator, block: *const Block) !SymbolicTransfer {
        var result: SymbolicTransfer = .{};
        errdefer result.deinit(allocator);
        var equalities: Equalities = .empty;
        defer equalities.deinit(allocator);
        const terms = try allocator.alloc(Term, block.values.items.len);
        defer allocator.free(terms);
        for (block.boundary.keys(), block.boundary.values()) |property, port|
            terms[@intFromEnum(port.input)] = .{ .input = property };
        for (block.operations.items) |operation| {
            const value: Term = switch (operation.action) {
                .set => |value| .{ .boolean = value },
                .fresh => blk: {
                    const identity = result.fresh_extent;
                    result.fresh_extent += 1;
                    break :blk .{ .fresh = identity };
                },
                .copy => terms[@intFromEnum(operation.input)],
                .require, .require_same => blk: {
                    const input = terms[@intFromEnum(operation.input)];
                    const expected: Term = if (operation.action == .require)
                        .{ .boolean = operation.action.require }
                    else
                        terms[@intFromEnum(operation.other.?)];
                    if (!try result.require(allocator, &equalities, .{
                        .operation = operation.diagnostic,
                        .left = input,
                        .right = expected,
                    })) {
                        try result.compactFresh(allocator);
                        return result;
                    }
                    break :blk if (operation.action == .require) expected else input;
                },
            };
            terms[@intFromEnum(operation.result)] = value;
        }
        for (block.boundary.keys(), block.boundary.values()) |property, port| {
            const term = terms[@intFromEnum(port.output)];
            if (!std.meta.eql(term, Term{ .input = property }))
                try result.outputs.put(allocator, property, term);
        }
        try result.compactFresh(allocator);
        return result;
    }
};

test "sparse compositional graph transfers shared terms and drops overwritten dependencies" {
    const allocator = std.testing.allocator;
    const source: Property = .{ .region = 0, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    for (1..65) |index| {
        const destination: Property = .{ .region = @intCast(index), .kind = .generation };
        try block.emitFrom(allocator, destination, source, .copy);
        try block.emitOperands(allocator, destination, destination, source, .require_same);
    }
    var shared = try SymbolicTransfer.summarize(allocator, &block);
    defer shared.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 64), shared.outputs.count());
    try std.testing.expectEqual(@as(usize, 0), shared.checks.items.len);
    for (shared.outputs.values()) |term| try std.testing.expectEqualDeep(SymbolicTransfer.Term{ .input = source }, term);

    for (1..65) |index|
        try block.emit(allocator, .{ .region = @intCast(index), .kind = .generation }, .fresh);
    var separated = try SymbolicTransfer.summarize(allocator, &block);
    defer separated.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 64), separated.outputs.count());
    try std.testing.expectEqual(@as(usize, 0), separated.checks.items.len);
    try std.testing.expectEqualDeep(SymbolicTransfer.Term{ .input = source }, separated.output(source));
    for (separated.outputs.values(), 0..) |term, index| {
        try std.testing.expect(term == .fresh);
        for (separated.outputs.values()[0..index]) |previous|
            try std.testing.expect(previous.fresh != term.fresh);
    }

    const overwritten: Property = .{ .region = 1, .kind = .generation };
    try block.emitOperands(allocator, overwritten, overwritten, source, .require_same);
    var stale = try SymbolicTransfer.summarize(allocator, &block);
    defer stale.deinit(allocator);
    try std.testing.expect(!stale.has_normal_exit);
    try std.testing.expectEqual(@as(usize, 1), stale.checks.items.len);
}

test "sparse compositional graph composes symbolic snapshot checks across renewal" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var save: Block = .{};
    defer save.deinit(allocator);
    try save.emitFrom(allocator, snapshot, generation, .copy);
    var check: Block = .{};
    defer check.deinit(allocator);
    try check.emitOperands(allocator, generation, generation, snapshot, .require_same);

    var fresh = try SymbolicTransfer.summarize(allocator, &renew);
    defer fresh.deinit(allocator);
    var capture = try SymbolicTransfer.summarize(allocator, &save);
    defer capture.deinit(allocator);
    var obligation = try SymbolicTransfer.summarize(allocator, &check);
    defer obligation.deinit(allocator);

    var captured = try fresh.then(allocator, &capture);
    defer captured.deinit(allocator);
    var live = try captured.then(allocator, &obligation);
    defer live.deinit(allocator);
    try std.testing.expect(live.has_normal_exit);
    try std.testing.expectEqual(@as(usize, 0), live.checks.items.len);

    var renewed = try captured.then(allocator, &fresh);
    defer renewed.deinit(allocator);
    try std.testing.expect(renewed.output(generation).fresh != renewed.output(snapshot).fresh);
    var stale = try renewed.then(allocator, &obligation);
    defer stale.deinit(allocator);
    try std.testing.expect(!stale.has_normal_exit);
    try std.testing.expectEqual(@as(usize, 1), stale.checks.items.len);
    try std.testing.expectEqual(@as(usize, 0), stale.outputs.count());
    try std.testing.expectEqual(@as(u64, 0), stale.fresh_extent);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), stale.checks.items[0].operation);

    var suffix = try fresh.then(allocator, &obligation);
    defer suffix.deinit(allocator);
    var regrouped = try captured.then(allocator, &suffix);
    defer regrouped.deinit(allocator);
    try std.testing.expectEqual(stale.has_normal_exit, regrouped.has_normal_exit);
    try std.testing.expectEqualDeep(stale.checks.items[0], regrouped.checks.items[0]);
}

test "sparse compositional graph projects discarded generations after repeated composition" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var renewal = try SymbolicTransfer.summarize(allocator, &block);
    defer renewal.deinit(allocator);
    var current: SymbolicTransfer = .{};
    defer current.deinit(allocator);
    for (0..1000) |_| {
        const next = try current.then(allocator, &renewal);
        current.deinit(allocator);
        current = next;
        try std.testing.expectEqual(@as(u64, 1), current.fresh_extent);
        try std.testing.expectEqual(@as(usize, 1), current.outputs.count());
    }
    try std.testing.expectEqualDeep(SymbolicTransfer.Term{ .fresh = 0 }, current.output(generation));
}

test "sparse compositional graph propagates equality only on normal continuation" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .generation };
    const b: Property = .{ .region = 2, .kind = .generation };
    const c: Property = .{ .region = 3, .kind = .generation };
    var prefix: Block = .{};
    defer prefix.deinit(allocator);
    try prefix.emitOperands(allocator, a, a, b, .require_same);
    try prefix.emitOperands(allocator, b, b, c, .require_same);
    var suffix: Block = .{};
    defer suffix.deinit(allocator);
    try suffix.emitOperands(allocator, a, a, c, .require_same);
    try suffix.emit(allocator, c, .fresh);
    try suffix.emitOperands(allocator, a, a, c, .require_same);

    var first = try SymbolicTransfer.summarize(allocator, &prefix);
    defer first.deinit(allocator);
    var second = try SymbolicTransfer.summarize(allocator, &suffix);
    defer second.deinit(allocator);
    var composed = try first.then(allocator, &second);
    defer composed.deinit(allocator);
    try std.testing.expect(!composed.has_normal_exit);
    try std.testing.expectEqual(@as(usize, 3), composed.checks.items.len);
    try std.testing.expectEqualDeep(first.checks.items[0], composed.checks.items[0]);
    try std.testing.expectEqualDeep(first.checks.items[1], composed.checks.items[1]);
    try std.testing.expectEqual(@as(u32, 2), @intFromEnum(composed.checks.items[2].operation.?));
}

test "sparse compositional graph closes symbolic transfers over all entries" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    var body: Block = .{};
    defer body.deinit(allocator);
    try body.emitOperands(allocator, generation, generation, snapshot, .require_same);
    try body.emit(allocator, generation, .fresh);
    var transfer = try SymbolicTransfer.summarize(allocator, &body);
    defer transfer.deinit(allocator);
    var orbit = try SymbolicTransfer.repeat(allocator, &.{transfer});
    defer orbit.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), orbit.transfers.items.len);
    try std.testing.expectEqual(@as(usize, 0), orbit.transfers.items[0].checks.items.len);
    try std.testing.expectEqual(@as(usize, 1), orbit.transfers.items[1].checks.items.len);
    try std.testing.expect(!orbit.transfers.items[2].has_normal_exit);
    try std.testing.expectEqual(@as(usize, 2), orbit.transfers.items[2].checks.items.len);

    try body.emitFrom(allocator, snapshot, generation, .copy);
    var refreshed = try SymbolicTransfer.summarize(allocator, &body);
    defer refreshed.deinit(allocator);
    var stable = try SymbolicTransfer.repeat(allocator, &.{refreshed});
    defer stable.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), stable.transfers.items.len);
    try std.testing.expect(stable.transfers.items[1].has_normal_exit);
    try std.testing.expectEqual(@as(usize, 1), stable.transfers.items[1].checks.items.len);
    try std.testing.expectEqualDeep(stable.transfers.items[1].output(generation), stable.transfers.items[1].output(snapshot));
}

test "sparse compositional graph closes symbolic alternatives and preserves correlated renewals" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const left: Property = .{ .region = 2, .kind = .generation };
    const right: Property = .{ .region = 3, .kind = .generation };
    var blocks = [_]Block{.{}} ** 3;
    defer for (&blocks) |*block| block.deinit(allocator);
    for ([_]Property{ left, right }, 0..) |property, index| {
        try blocks[index].emit(allocator, generation, .fresh);
        try blocks[index].emitFrom(allocator, property, generation, .copy);
    }
    try blocks[2].emitOperands(allocator, generation, generation, left, .require_same);
    var arms = [_]SymbolicTransfer{.{}} ** 3;
    defer for (&arms) |*arm| arm.deinit(allocator);
    for (&arms, &blocks) |*arm, *block|
        arm.* = try SymbolicTransfer.summarize(allocator, block);

    var normal = try SymbolicTransfer.repeat(allocator, arms[0..2]);
    defer normal.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), normal.transfers.items.len);
    for (normal.transfers.items[1..]) |*row| {
        const current = row.output(generation);
        const left_matches = std.meta.eql(current, row.output(left));
        const right_matches = std.meta.eql(current, row.output(right));
        try std.testing.expect(left_matches != right_matches);
    }

    var checked = try SymbolicTransfer.repeat(allocator, &arms);
    defer checked.deinit(allocator);
    for (checked.transfers.items) |row| {
        if (!row.has_normal_exit) {
            try std.testing.expectEqual(SymbolicTransfer.Comparison.distinct, SymbolicTransfer.compare(row.checks.getLast().left, row.checks.getLast().right));
            break;
        }
    } else return error.MissingCrossIterationFailure;

    var guarded_read = try SymbolicTransfer.guarded(allocator, generation, left, &arms[2]);
    defer guarded_read.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), guarded_read.checks.items.len);
    try std.testing.expectEqual(null, guarded_read.checks.items[0].operation);
    var safe = try SymbolicTransfer.repeat(allocator, &.{ arms[0], arms[1], guarded_read });
    defer safe.deinit(allocator);
    for (safe.transfers.items) |row| {
        for (row.checks.items) |condition| try std.testing.expectEqual(null, condition.operation);
    }
}

test "sparse compositional graph compacts overwritten copies but retains diagnostic operands" {
    const allocator = std.testing.allocator;
    const source: Property = .{ .region = 0, .kind = .generation };
    const tracked: Property = .{ .region = 1, .kind = .generation };
    const unrelated: Property = .{ .region = 65, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    for (1..65) |index| {
        const destination: Property = .{ .region = @intCast(index), .kind = .generation };
        try block.emitFrom(allocator, destination, source, .copy);
    }
    try block.emitOperands(allocator, tracked, tracked, unrelated, .require_same);
    for (1..65) |index|
        try block.emit(allocator, .{ .region = @intCast(index), .kind = .generation }, .fresh);

    var compact = try block.compactExact(allocator);
    defer compact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 66), compact.operations.items.len);
    try std.testing.expectEqual(Block.Action.copy, compact.operations.items[0].action);
    try std.testing.expectEqual(compact.operations.items[0].result, compact.operations.items[1].input);
    var original = try SymbolicTransfer.summarize(allocator, &block);
    defer original.deinit(allocator);
    var reduced = try SymbolicTransfer.summarize(allocator, &compact);
    defer reduced.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), reduced.checks.items.len);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(64)), reduced.checks.items[0].operation);
    try std.testing.expect(try original.equivalent(allocator, &reduced));

    for ([_]*const Block{ &block, &compact }) |candidate| {
        var assembled: Composition = .{};
        defer assembled.deinit(allocator);
        _ = try assembled.append(allocator, candidate);
        const root: StitchedCompositions.Ref = .{ .leaf = &assembled };
        var evaluation: Interpreter = .{ .root = root, .allocator = allocator };
        defer evaluation.deinit();
        try evaluation.setGenerationInput(source, .{ .boundary = 0 });
        try evaluation.setGenerationInput(unrelated, .{ .boundary = 1 });
        try std.testing.expectEqual(@as(?Diagnostic, .{
            .instance = 0,
            .origin = @enumFromInt(64),
        }), try evaluation.run(root, 0));
    }

    var substitution: Composition.Substitution = .empty;
    defer substitution.deinit(allocator);
    try substitution.put(allocator, source.region, tracked.region);
    var graph: Composition = .{};
    defer graph.deinit(allocator);
    try std.testing.expectError(error.AliasRequiresOriginalBlock, graph.appendSpecializing(allocator, &compact, &substitution));
    try std.testing.expectEqual(@as(usize, 0), graph.blocks.items.len);
}

test "sparse compositional graph indexes overwrites as definitions without input uses" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    const port = renew.boundary.get(generation).?;
    const input = renew.values.items[@intFromEnum(port.input)];
    const output = renew.values.items[@intFromEnum(port.output)];
    try std.testing.expectEqual(UseId.none, input.uses);
    try std.testing.expectEqual(@as(?ValueId, port.input), output.previous_definition);
    var incident: std.ArrayList(OperationId) = .empty;
    defer incident.deinit(allocator);
    try renew.appendPropertyUsers(allocator, port, &incident);
    try std.testing.expectEqualSlices(OperationId, &.{@enumFromInt(0)}, incident.items);
}

test "sparse compositional graph skips unused seam inputs but reconnects repaired reads" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    var writer: Block = .{};
    defer writer.deinit(allocator);
    try writer.emit(allocator, a, .{ .set = true });
    var prefix: Composition = .{};
    defer prefix.deinit(allocator);
    _ = try prefix.append(allocator, &writer);
    var overwrite: Composition = .{};
    defer overwrite.deinit(allocator);
    _ = try overwrite.append(allocator, &writer);
    var stitched = try StitchedCompositions.init(allocator, .{ .leaf = &prefix }, .{ .leaf = &overwrite });
    defer stitched.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), stitched.connections.count());
    try std.testing.expectEqual(@as(usize, 0), stitched.stats.nodes);
    try std.testing.expect(!stitched.ports.get(a).?.reads_input);

    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, b, .{ .require = true });
    try reader.emit(allocator, a, .{ .set = false });
    var mapping: Composition.Substitution = .empty;
    defer mapping.deinit(allocator);
    try mapping.put(allocator, b.region, a.region);
    const stats = try prefix.appendSpecializing(allocator, &reader, &mapping);
    try std.testing.expectEqual(@as(usize, 2), stats.links);
    try std.testing.expectEqual(@as(usize, 1), prefix.bypass.count());
}

test "sparse compositional graph compacts long overwrite histories from boundary roots" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    for (0..8192) |_| try block.emit(allocator, generation, .fresh);
    var compact = try block.compactExact(allocator);
    defer compact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), compact.operations.items.len);
    try std.testing.expectEqual(@as(usize, 2), compact.values.items.len);
    try std.testing.expectEqual(@as(usize, 0), compact.uses.items.len);
}

test "sparse compositional graph publishes repeated unobserved renewals without history" {
    const allocator = std.testing.allocator;
    var block: Block = .{};
    defer block.deinit(allocator);
    const generation: Property = .{ .region = 1, .kind = .generation };
    try block.emit(allocator, generation, .fresh);
    var graph: Composition = .{};
    defer graph.deinit(allocator);
    _ = try graph.append(allocator, &block);
    const body: StitchedCompositions.Ref = .{ .leaf = &graph };
    var input = body;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for (0..10000) |_| {
        var next = try StitchedCompositions.publish(failing.allocator(), input, body);
        defer next.deinit(allocator);
        try std.testing.expect(next == .shared);
        input = next.ref();
    }
    try std.testing.expectEqual(@as(u64, 1), input.count());
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

// An owned projection for two Boolean ports and one obligation. Each
// operand selects between exact alias partitions; the source block is
// needed only while publishing. Both outcomes use the same diagnostic.
const ConditionalEffects = struct {
    const Term = union(enum) {
        input: u1,
        constant: bool,

        fn evaluate(self: Term, input: [2]bool) bool {
            return switch (self) {
                .input => |port| input[port],
                .constant => |value| value,
            };
        }
    };
    const Partition = enum(u1) { separate, same };
    const Projection = struct {
        outputs: [2]Term,
        operand: ?Term = null,
    };
    const Result = union(enum) { normal: [2]bool, violation: DiagnosticId };

    ports: [2]Property,
    projections: [2]Projection,
    check: ?struct { expected: bool, diagnostic: DiagnosticId } = null,

    fn publish(block: *const Block, ports: [2]Property) !ConditionalEffects {
        if (std.meta.eql(ports[0], ports[1]) or ports[0].kind != ports[1].kind or
            ports[0].kind == .generation or block.separation_footprint != null)
            return error.UnsupportedProjection;
        var result: ConditionalEffects = .{
            .ports = ports,
            .projections = .{
                .{ .outputs = .{ .{ .input = 0 }, .{ .input = 1 } } },
                .{ .outputs = .{ .{ .input = 0 }, .{ .input = 0 } } },
            },
        };
        for (block.operations.items) |operation| {
            const property = block.propertyOf(operation.result);
            const port: u1 = if (std.meta.eql(property, ports[0])) 0 else if (std.meta.eql(property, ports[1])) 1 else return error.UnsupportedProjection;
            switch (operation.action) {
                .set => |value| {
                    result.projections[0].outputs[port] = .{ .constant = value };
                    result.projections[1].outputs = .{ .{ .constant = value }, .{ .constant = value } };
                },
                .require => |expected| {
                    if (result.check != null or !std.meta.eql(property, block.propertyOf(operation.input)))
                        return error.UnsupportedProjection;
                    result.check = .{ .expected = expected, .diagnostic = operation.diagnostic.? };
                    result.projections[0].operand = result.projections[0].outputs[port];
                    result.projections[1].operand = result.projections[1].outputs[0];
                },
                else => return error.UnsupportedProjection,
            }
        }
        return result;
    }

    // Compose independently of the source blocks. A check proved in
    // both partitions needs no diagnostic slot in the resulting effect.
    fn then(first: ConditionalEffects, second: ConditionalEffects) !ConditionalEffects {
        if (!std.meta.eql(first.ports, second.ports)) return error.InvalidInterface;
        var result = first;
        var pending: [2]?Term = .{ null, null };
        if (second.check) |check| {
            for (first.projections, second.projections, &pending) |prefix, suffix, *operand| {
                const term = substitute(suffix.operand orelse continue, prefix.outputs);
                if (term != .constant or term.constant != check.expected) operand.* = term;
            }
            if (pending[0] != null or pending[1] != null) {
                if (result.check != null) return error.UnsupportedProjection;
                result.check = check;
                for (&result.projections, pending) |*projection, operand|
                    projection.operand = operand;
            }
        }
        for (&result.projections, first.projections, second.projections) |*projection, prefix, suffix| {
            for (&projection.outputs, suffix.outputs) |*out, term|
                out.* = substitute(term, prefix.outputs);
        }
        return result;
    }

    fn substitute(term: Term, outputs: [2]Term) Term {
        return switch (term) {
            .input => |port| outputs[port],
            .constant => term,
        };
    }

    fn apply(self: ConditionalEffects, partition: Partition, input: [2]bool) Result {
        const projection = self.projections[@intFromEnum(partition)];
        if (self.check) |check| {
            if (projection.operand) |operand| {
                if (operand.evaluate(input) != check.expected)
                    return .{ .violation = check.diagnostic };
            }
        }
        return .{ .normal = .{ projection.outputs[0].evaluate(input), projection.outputs[1].evaluate(input) } };
    }
};

test "sparse compositional graph publishes conditional operands without retaining overwrite history" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const effect = effect: {
        var block: Block = .{};
        defer block.deinit(allocator);
        for (0..4096) |_| try block.emit(allocator, a, .{ .set = true });
        try block.emit(allocator, b, .{ .require = true });
        try block.emit(allocator, a, .{ .set = false });
        break :effect try ConditionalEffects.publish(&block, .{ a, b });
    };
    try std.testing.expect(@sizeOf(ConditionalEffects) <= 64);
    for ([_]bool{ false, true }) |first| {
        for ([_]bool{ false, true }) |second| {
            const separate = effect.apply(.separate, .{ first, second });
            if (second) {
                try std.testing.expectEqualDeep(ConditionalEffects.Result{ .normal = .{ false, true } }, separate);
            } else {
                try std.testing.expectEqualDeep(ConditionalEffects.Result{ .violation = @enumFromInt(4096) }, separate);
            }
        }
        try std.testing.expectEqualDeep(ConditionalEffects.Result{ .normal = .{ false, false } }, effect.apply(.same, .{ first, first }));
    }
}

test "sparse compositional graph composes alias-conditional effects after releasing their blocks" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const prefix = prefix: {
        var block: Block = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, a, .{ .set = true });
        break :prefix try ConditionalEffects.publish(&block, .{ a, b });
    };
    const suffix = suffix: {
        var block: Block = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, b, .{ .require = true });
        try block.emit(allocator, a, .{ .set = false });
        break :suffix try ConditionalEffects.publish(&block, .{ a, b });
    };
    const composed = try prefix.then(suffix);
    try std.testing.expect(composed.projections[@intFromEnum(ConditionalEffects.Partition.same)].operand == null);
    for ([_]ConditionalEffects.Partition{ .separate, .same }) |partition| {
        for (0..4) |bits| {
            const input = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
            if (partition == .same and input[0] != input[1]) continue;
            const expected = suffix.apply(partition, prefix.apply(partition, input).normal);
            try std.testing.expectEqualDeep(expected, composed.apply(partition, input));
        }
    }

    // Repeating the overwrite prefix does not reserve fresh storage or
    // retain intermediate summaries.
    var repeated = prefix;
    for (0..10000) |_| repeated = try repeated.then(prefix);
    try std.testing.expectEqualDeep(prefix, repeated);
}

// A read retains only writes that can reach it under a later exact
// substitution. Predicates compare coordinates directly, without
// enumerating partitions. Node indices are local to the published DAG.
const AliasEffect = struct {
    const Id = enum(u32) { no = 0, yes = 1, _ };
    const Node = union(enum) {
        constant: bool,
        input: u32,
        fresh: u32,
        select: struct { read: u32, write: u32, value: Id, fallback: Id },
    };
    fn aliasKey(read: u32, write: u32) u64 {
        const high: u64 = @max(read, write);
        return (high << 32) | @min(read, write);
    }

    const Check = struct { operand: Id, expected: bool, origin: ?DiagnosticId, other: ?Id = null };
    const Write = struct { port: u32, value: Id };
    const Builder = struct {
        effect: AliasEffect = .{},
        interned: std.AutoHashMapUnmanaged(Node, Id) = .empty,
        writes: std.ArrayList(Write) = .empty,
        next_fresh: u32 = 0,

        passed: std.AutoHashMapUnmanaged(Id, bool) = .empty,
        known_alias: std.AutoHashMapUnmanaged(u64, bool) = .empty,
        checked_generations: std.AutoHashMapUnmanaged(CheckKey, usize) = .empty,
        check_hashes: std.ArrayList(u64) = .empty,
        generation_comparisons: usize = 0,

        unreferenced: std.AutoHashMapUnmanaged(Id, void) = .empty,

        const CheckKey = struct { left: u64, right: u64, collision: usize = 0 };

        fn seenGenerationCheck(self: *Builder, allocator: std.mem.Allocator, check: Check) !bool {
            const start = self.check_hashes.items.len;
            try self.check_hashes.resize(allocator, self.effect.nodes.items.len);
            for (self.effect.nodes.items[start..], start..) |node, index|
                self.check_hashes.items[index] = hashNode(node, self.check_hashes.items[0..index]);
            const left = self.check_hashes.items[@intFromEnum(check.operand)];
            const right = self.check_hashes.items[@intFromEnum(check.other.?)];
            var key: CheckKey = .{ .left = @min(left, right), .right = @max(left, right) };
            while (self.checked_generations.get(key)) |index| : (key.collision += 1) {
                if (@import("builtin").is_test) self.generation_comparisons += 1;
                const previous = self.effect.checks.items[index];
                if (try self.effect.sameGenerationCheck(allocator, previous, check)) return true;
                var reversed = check;
                reversed.operand = check.other.?;
                reversed.other = check.operand;
                if (try self.effect.sameGenerationCheck(allocator, previous, reversed)) return true;
            }
            try self.checked_generations.put(allocator, key, self.effect.checks.items.len);
            return false;
        }

        fn appendCheck(self: *Builder, allocator: std.mem.Allocator, check: Check) !void {
            try self.effect.checks.append(allocator, check);
            _ = self.unreferenced.remove(check.operand);
            if (check.other) |other| _ = self.unreferenced.remove(other);
        }

        fn followKnownAlias(self: *const Builder, term: Id) Id {
            var current = term;
            while (@intFromEnum(current) < self.effect.nodes.items.len) {
                const node = self.effect.nodes.items[@intFromEnum(current)];
                if (node != .select) break;
                const select = node.select;
                const aliases = self.known_alias.get(aliasKey(select.read, select.write)) orelse break;
                current = if (aliases) select.value else select.fallback;
            }
            return current;
        }

        fn knownValue(self: *const Builder, term: Id) ?bool {
            return switch (self.followKnownAlias(term)) {
                .no => false,
                .yes => true,
                else => |resolved| self.passed.get(resolved),
            };
        }

        fn proves(self: *const Builder, operand: Id, expected: bool) bool {
            const constant: Id = if (expected) .yes else .no;
            var current = operand;
            while (true) {
                current = self.followKnownAlias(current);
                if (current == constant) return true;
                if (self.passed.get(current)) |value| return value == expected;
                if (@intFromEnum(current) >= self.effect.nodes.items.len) return false;
                const node = self.effect.nodes.items[@intFromEnum(current)];
                if (node != .select) return false;
                const select = node.select;
                if (select.value != constant and self.passed.get(select.value) != expected) return false;
                current = select.fallback;
            }
        }

        fn compareGenerationLeaves(self: *const Builder, left: Id, right: Id) ?Id {
            if (left == right) return .yes;
            const left_node = self.effect.nodes.items[@intFromEnum(left)];
            const right_node = self.effect.nodes.items[@intFromEnum(right)];
            if (left_node == .select or right_node == .select) return null;
            if (left_node == .fresh or right_node == .fresh) return .no;
            return null;
        }

        fn reduceGenerationCheck(self: *Builder, allocator: std.mem.Allocator, left: Id, right: Id) !?Id {
            if (self.compareGenerationLeaves(left, right)) |result| return result;
            const Pair = struct { left: Id, right: Id };
            const root: Pair = .{ .left = left, .right = right };
            var pending: std.ArrayList(Pair) = .empty;
            defer pending.deinit(allocator);
            var results: std.AutoHashMapUnmanaged(Pair, Id) = .empty;
            defer results.deinit(allocator);
            try pending.append(allocator, root);
            while (pending.items.len != 0) {
                const pair = pending.items[pending.items.len - 1];
                if (self.compareGenerationLeaves(pair.left, pair.right)) |result| {
                    try results.put(allocator, pair, result);
                    _ = pending.pop();
                    continue;
                }
                const lhs = self.effect.nodes.items[@intFromEnum(pair.left)];
                const rhs = self.effect.nodes.items[@intFromEnum(pair.right)];
                const left_key: ?u64 = if (lhs == .select) aliasKey(lhs.select.read, lhs.select.write) else null;
                const right_key: ?u64 = if (rhs == .select) aliasKey(rhs.select.read, rhs.select.write) else null;
                const key = if (left_key) |key|
                    @min(key, right_key orelse key)
                else
                    right_key orelse return null;
                const decision = if (left_key == key) lhs.select else rhs.select;

                const selected: Pair = .{
                    .left = if (left_key == key) lhs.select.value else pair.left,
                    .right = if (right_key == key) rhs.select.value else pair.right,
                };
                const fallback: Pair = .{
                    .left = if (left_key == key) lhs.select.fallback else pair.left,
                    .right = if (right_key == key) rhs.select.fallback else pair.right,
                };
                const yes = results.get(selected) orelse {
                    try pending.append(allocator, selected);
                    continue;
                };
                const no = results.get(fallback) orelse {
                    try pending.append(allocator, fallback);
                    continue;
                };
                const result = if (yes == no) yes else try self.intern(allocator, .{ .select = .{
                    .read = decision.read,
                    .write = decision.write,
                    .value = yes,
                    .fallback = no,
                } });
                try results.put(allocator, pair, result);
                _ = pending.pop();
            }
            return results.get(root).?;
        }

        // Earlier checks constrain only paths that reach this check.
        fn recordCheck(self: *Builder, allocator: std.mem.Allocator, original: Check) !bool {
            var check = original;
            check.operand = self.followKnownAlias(check.operand);
            if (check.other) |raw_other| {
                const other = self.followKnownAlias(raw_other);
                if (try self.reduceGenerationCheck(allocator, check.operand, other)) |condition| {
                    check.operand = condition;
                    check.other = null;
                } else {
                    check.other = other;
                    if (try self.seenGenerationCheck(allocator, check)) return true;
                    try self.appendCheck(allocator, check);
                    return true;
                }
            }
            if (self.proves(check.operand, check.expected)) return true;
            if (check.operand == (if (check.expected) Id.no else Id.yes)) {
                try self.appendCheck(allocator, check);
                return false;
            }
            const entry = try self.passed.getOrPut(allocator, check.operand);
            if (entry.found_existing) {
                if (entry.value_ptr.* == check.expected) return true;
                try self.appendCheck(allocator, check);
                return false;
            }
            entry.value_ptr.* = check.expected;
            if (@intFromEnum(check.operand) < self.effect.nodes.items.len) {
                const node = self.effect.nodes.items[@intFromEnum(check.operand)];
                if (node == .select) {
                    const select = node.select;
                    if (self.knownValue(select.value)) |selected| {
                        if (self.knownValue(select.fallback)) |fallback| {
                            if (selected != fallback) try self.known_alias.put(
                                allocator,
                                aliasKey(select.read, select.write),
                                check.expected == selected,
                            );
                        }
                    }
                }
            }
            try self.appendCheck(allocator, check);
            return true;
        }

        fn appendOutput(self: *Builder, allocator: std.mem.Allocator, original: Id) !void {
            const term = self.followKnownAlias(original);
            const output: Id = if (self.passed.get(term)) |value|
                if (value) .yes else .no
            else
                term;
            try self.effect.outputs.append(allocator, output);
            _ = self.unreferenced.remove(output);
        }

        fn fresh(self: *Builder, allocator: std.mem.Allocator) !Id {
            const name = self.next_fresh;
            self.next_fresh = std.math.add(u32, name, 1) catch return error.GraphTooLarge;
            return self.intern(allocator, .{ .fresh = name });
        }

        fn intern(self: *Builder, allocator: std.mem.Allocator, node: Node) !Id {
            const result = try self.interned.getOrPut(allocator, node);
            if (!result.found_existing) {
                const index = std.math.cast(u32, self.effect.nodes.items.len) orelse return error.GraphTooLarge;
                try self.effect.nodes.append(allocator, node);
                result.value_ptr.* = @enumFromInt(index);
                try self.unreferenced.put(allocator, result.value_ptr.*, {});
                if (node == .select) {
                    _ = self.unreferenced.remove(node.select.value);
                    _ = self.unreferenced.remove(node.select.fallback);
                }
            }
            return result.value_ptr.*;
        }

        fn seal(self: *Builder, allocator: std.mem.Allocator) !AliasEffect {
            var needs_packing = self.unreferenced.count() != 0;
            const checks = self.effect.checks.items;
            if (self.effect.outputs.items.len == 0 and checks.len != 0) {
                const origin = checks[0].origin;
                for (checks[1..]) |check| {
                    if (check.origin != origin) break;
                } else {
                    // There is no normal path, and every failure has
                    // the same observable diagnostic.
                    checks[0] = .{ .operand = .no, .expected = true, .origin = origin };
                    self.effect.checks.shrinkAndFree(allocator, 1);
                    needs_packing = self.effect.nodes.items.len > 2;
                }
            }
            if (needs_packing) try self.compact(allocator);
            return self.effect.seal(allocator);
        }

        const Packing = struct {
            remap: std.AutoHashMapUnmanaged(Id, Id) = .empty,
            pending: std.ArrayList(Id) = .empty,
            nodes: std.ArrayList(Node) = .empty,

            fn visit(self: *Packing, allocator: std.mem.Allocator, source: []const Node, root: Id) !void {
                if (self.remap.contains(root)) return;
                try self.pending.append(allocator, root);
                while (self.pending.items.len != 0) {
                    const id = self.pending.items[self.pending.items.len - 1];
                    var node = source[@intFromEnum(id)];
                    if (node == .select) {
                        node.select.value = self.remap.get(node.select.value) orelse {
                            try self.pending.append(allocator, node.select.value);
                            continue;
                        };
                        node.select.fallback = self.remap.get(node.select.fallback) orelse {
                            try self.pending.append(allocator, node.select.fallback);
                            continue;
                        };
                    }
                    const packed_id: Id = @enumFromInt(self.nodes.items.len);
                    try self.remap.put(allocator, id, packed_id);
                    try self.nodes.append(allocator, node);
                    _ = self.pending.pop();
                }
            }
        };

        fn compact(self: *Builder, allocator: std.mem.Allocator) !void {
            const nodes = self.effect.nodes.items;
            var packing: Packing = .{};
            defer packing.remap.deinit(allocator);
            defer packing.pending.deinit(allocator);
            defer packing.nodes.deinit(allocator);
            try packing.visit(allocator, nodes, .no);
            try packing.visit(allocator, nodes, .yes);
            for (self.effect.checks.items) |check| {
                try packing.visit(allocator, nodes, check.operand);
                if (check.other) |other| try packing.visit(allocator, nodes, other);
            }
            for (self.effect.outputs.items) |output| try packing.visit(allocator, nodes, output);
            const packed_nodes = try packing.nodes.toOwnedSlice(allocator);
            for (self.effect.checks.items) |*check| {
                check.operand = packing.remap.get(check.operand).?;
                if (check.other) |other| check.other = packing.remap.get(other).?;
            }
            for (self.effect.outputs.items) |*output| output.* = packing.remap.get(output.*).?;
            self.effect.nodes.deinit(allocator);
            self.effect.nodes = .fromOwnedSlice(packed_nodes);
        }

        fn read(self: *Builder, allocator: std.mem.Allocator, port: u32, ports: []const Property) !Id {
            // All writes before the most recent direct write are hidden
            // under every substitution of this particular operand.
            var start: usize = 0;
            var fallback: ?Id = null;
            var index = self.writes.items.len;
            while (index != 0) {
                index -= 1;
                const write = self.writes.items[index];
                if (write.port != port) continue;
                fallback = write.value;
                start = index + 1;
                break;
            }
            var value = fallback orelse try self.intern(allocator, .{ .input = port });
            for (self.writes.items[start..]) |write| {
                if (ports[port].kind != ports[write.port].kind) continue;
                if (value == write.value) continue;
                value = try self.intern(allocator, .{ .select = .{
                    .read = port,
                    .write = write.port,
                    .value = write.value,
                    .fallback = value,
                } });
            }
            return value;
        }
    };

    // A shared summary retains its original allocator until the last release.
    const Owner = struct {
        allocator: std.mem.Allocator,
        references: usize = 1,
    };

    const GraphOwner = struct {
        owner: Owner,
        hashes: ?[]const u64 = null,
    };

    ports: []const Property = &.{},
    nodes: std.ArrayList(Node) = .empty,
    checks: std.ArrayList(Check) = .empty,
    outputs: std.ArrayList(Id) = .empty,
    owner: ?*Owner = null,
    graph_owner: ?*GraphOwner = null,
    identity: bool = false,
    checks_only: bool = false,
    boundary_only: bool = false,
    boolean_interface: bool = true,

    fn seal(self: *AliasEffect, allocator: std.mem.Allocator) !AliasEffect {
        if (self.graph_owner == null) {
            self.graph_owner = try allocator.create(GraphOwner);
            self.graph_owner.?.* = .{ .owner = .{ .allocator = allocator } };
            self.boundary_only = true;
            for (self.nodes.items) |node| {
                if (node == .select or node == .fresh) {
                    self.boundary_only = false;
                    break;
                }
            }
        }
        self.owner = try allocator.create(Owner);
        self.owner.?.* = .{ .allocator = allocator };
        for (self.ports) |port| {
            if (port.kind == .generation) {
                self.boolean_interface = false;
                break;
            }
        }
        self.identity = self.checks.items.len == 0 and self.outputs.items.len == self.ports.len;
        if (self.identity) for (self.outputs.items, 0..) |id, port| {
            switch (self.nodes.items[@intFromEnum(id)]) {
                .input => |input| if (input == port) continue,
                else => {},
            }
            self.identity = false;
            break;
        };
        return self.*;
    }

    fn share(self: *const AliasEffect) AliasEffect {
        self.owner.?.references += 1;
        return self.*;
    }

    fn deinit(self: *AliasEffect, allocator: std.mem.Allocator) void {
        const storage_allocator = if (self.owner) |owner| blk: {
            owner.references -= 1;
            if (owner.references != 0) return;
            const original = owner.allocator;
            original.destroy(owner);
            break :blk original;
        } else allocator;
        if (self.graph_owner) |graph| {
            graph.owner.references -= 1;
            if (graph.owner.references == 0) {
                const gpa = graph.owner.allocator;
                if (graph.hashes) |hashes| gpa.free(hashes);
                gpa.free(self.ports);
                self.nodes.deinit(gpa);
                gpa.destroy(graph);
            }
        } else {
            storage_allocator.free(self.ports);
            self.nodes.deinit(storage_allocator);
        }
        self.checks.deinit(storage_allocator);
        self.outputs.deinit(storage_allocator);
    }

    fn publish(allocator: std.mem.Allocator, block: *const Block, ports: []const Property) !AliasEffect {
        return publishBlock(allocator, block, ports, null);
    }

    fn publishBlock(allocator: std.mem.Allocator, block: *const Block, ports: []const Property, guard_operation: ?usize) !AliasEffect {
        if (guard_operation) |index| {
            if (index >= block.operations.items.len or block.operations.items[index].diagnostic == null)
                return error.InvalidGuard;
        }
        if (block.separation_footprint != null) return error.UnsupportedProjection;
        var builder: Builder = .{ .effect = .{ .ports = try allocator.dupe(Property, ports) } };
        errdefer builder.effect.deinit(allocator);
        defer builder.interned.deinit(allocator);
        defer builder.unreferenced.deinit(allocator);
        defer builder.passed.deinit(allocator);
        defer builder.known_alias.deinit(allocator);
        defer builder.checked_generations.deinit(allocator);
        defer builder.check_hashes.deinit(allocator);
        defer builder.writes.deinit(allocator);
        try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
        var coordinates: std.AutoHashMapUnmanaged(Property, u32) = .empty;
        defer coordinates.deinit(allocator);
        for (ports, 0..) |property, index| {
            const entry = try coordinates.getOrPut(allocator, property);
            if (entry.found_existing) return error.InvalidInterface;
            entry.value_ptr.* = std.math.cast(u32, index) orelse return error.GraphTooLarge;
        }
        for (block.operations.items, 0..) |operation, operation_index| {
            const property = block.propertyOf(operation.result);
            const port = coordinates.get(property) orelse return error.InvalidInterface;
            switch (operation.action) {
                .set, .copy, .fresh => {
                    const value: Id = switch (operation.action) {
                        .set => |value| if (value) .yes else .no,
                        .fresh => try builder.fresh(allocator),
                        .copy => capture: {
                            const source = coordinates.get(block.propertyOf(operation.input)) orelse
                                return error.InvalidInterface;
                            // Read and write name the same storage under every substitution.
                            if (source == port) continue;
                            break :capture try builder.read(allocator, source, ports);
                        },
                        else => unreachable,
                    };
                    for (builder.writes.items, 0..) |write, index| {
                        if (write.port != port) continue;
                        _ = builder.writes.orderedRemove(index);
                        break;
                    }
                    try builder.writes.append(allocator, .{ .port = port, .value = value });
                },
                .require => |expected| {
                    if (!std.meta.eql(property, block.propertyOf(operation.input))) return error.UnsupportedProjection;
                    const operand = try builder.read(allocator, port, ports);
                    if (!try builder.recordCheck(allocator, .{
                        .operand = operand,
                        .expected = expected,
                        .origin = if (guard_operation == operation_index) null else operation.diagnostic.?,
                    })) return builder.seal(allocator);
                },
                .require_same => {
                    if (!std.meta.eql(property, block.propertyOf(operation.input))) return error.UnsupportedProjection;
                    const other = coordinates.get(block.propertyOf(operation.other.?)) orelse return error.InvalidInterface;
                    if (!try builder.recordCheck(allocator, .{
                        .operand = try builder.read(allocator, port, ports),
                        .expected = true,
                        .origin = if (guard_operation == operation_index) null else operation.diagnostic.?,
                        .other = try builder.read(allocator, other, ports),
                    })) return builder.seal(allocator);
                },
            }
        }
        for (ports, 0..) |_, port|
            try builder.appendOutput(allocator, try builder.read(allocator, @intCast(port), ports));
        builder.effect.checks_only = builder.writes.items.len == 0;
        return builder.seal(allocator);
    }

    const Import = struct {
        effect: *const AliasEffect,
        memo: std.AutoHashMapUnmanaged(Id, Id) = .empty,
        inputs: ?*Import = null,
        pending: std.ArrayList(Frame) = .empty,
        assumptions: std.AutoHashMapUnmanaged(u64, bool) = .empty,
        visited: usize = 0,

        const Term = struct {
            source: *Import,
            id: Id,

            fn resolve(self: Term) Term {
                const prefix = self.source.inputs orelse return self;
                return switch (self.source.effect.nodes.items[@intFromEnum(self.id)]) {
                    .input => |port| .{ .source = prefix, .id = prefix.effect.outputs.items[port] },
                    else => self,
                };
            }
        };

        const Frame = struct {
            term: Term,
            predicate: u64,
            fallback: ?Id = null,
        };

        fn term(self: *Import, builder: *Builder, allocator: std.mem.Allocator, id: Id) (std.mem.Allocator.Error || error{GraphTooLarge})!Id {
            if (id == .no or id == .yes) return id;
            if (self.memo.get(id)) |existing| return existing;
            const root = (Term{ .source = self, .id = id }).resolve();
            if (root.source != self) {
                // A direct boundary binding carries no alias assumptions.
                // Cache the translation by its producer, even when many
                // distinct input leaves lead to that same producer.
                const value = try root.source.term(builder, allocator, root.id);
                try self.memo.put(allocator, id, value);
                return value;
            }
            self.pending.clearRetainingCapacity();
            self.assumptions.clearRetainingCapacity();
            var current = root;
            var result: Id = undefined;
            traverse: while (true) {
                result = descend: while (true) {
                    if (current.id == .no or current.id == .yes) break :descend current.id;
                    if (self.assumptions.count() == 0) {
                        if (current.source.memo.get(current.id)) |existing| break :descend existing;
                    }
                    if (@import("builtin").is_test) self.visited += 1;
                    const node = current.source.effect.nodes.items[@intFromEnum(current.id)];
                    switch (node) {
                        .constant => unreachable,
                        .fresh => {
                            if (current.source.memo.get(current.id)) |existing| break :descend existing;
                            const translated = try builder.fresh(allocator);
                            try current.source.memo.put(allocator, current.id, translated);
                            break :descend translated;
                        },
                        .input => {
                            const resolved = current.resolve();
                            if (resolved.source == current.source)
                                break :descend try builder.intern(allocator, node);
                            current = resolved;
                        },
                        .select => |select| {
                            const key = aliasKey(select.read, select.write);
                            const decision = try self.assumptions.getOrPut(allocator, key);
                            if (!decision.found_existing) {
                                decision.value_ptr.* = false;
                                try self.pending.append(allocator, .{ .term = current, .predicate = key });
                            }
                            current.id = if (decision.value_ptr.*) select.value else select.fallback;
                        },
                    }
                };
                while (self.pending.items.len != 0) {
                    const frame = &self.pending.items[self.pending.items.len - 1];
                    var select = frame.term.source.effect.nodes.items[@intFromEnum(frame.term.id)].select;
                    if (frame.fallback == null) {
                        frame.fallback = result;
                        self.assumptions.getPtr(frame.predicate).?.* = true;
                        current = .{ .source = frame.term.source, .id = select.value };
                        continue :traverse;
                    }
                    select.value = result;
                    select.fallback = frame.fallback.?;
                    _ = self.assumptions.remove(frame.predicate);
                    _ = self.pending.pop();
                    result = if (select.value == select.fallback)
                        select.value
                    else
                        try builder.intern(allocator, .{ .select = select });
                }
                break;
            }
            try self.memo.put(allocator, id, result);
            return result;
        }

        // A terminal check cuts off later checks and normal outputs.
        fn checks(self: *Import, builder: *Builder, allocator: std.mem.Allocator) !bool {
            for (self.effect.checks.items) |check| {
                const operand = try self.term(builder, allocator, check.operand);
                if (!try builder.recordCheck(allocator, .{
                    .operand = operand,
                    .expected = check.expected,
                    .origin = check.origin,
                    .other = if (check.other) |other| try self.term(builder, allocator, other) else null,
                })) return false;
            }
            return true;
        }
    };

    fn disabledEffect(allocator: std.mem.Allocator, ports: []const Property) !AliasEffect {
        var effect: AliasEffect = .{ .ports = try allocator.dupe(Property, ports) };
        errdefer effect.deinit(allocator);
        try effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
        try effect.checks.append(allocator, .{ .operand = .no, .expected = true, .origin = null });
        return effect.seal(allocator);
    }

    fn alwaysDisabled(self: *const AliasEffect) bool {
        return self.outputs.items.len == 0 and self.checks.items.len == 1 and
            self.checks.items[0].origin == null and self.checks.items[0].other == null and
            self.checks.items[0].operand == (if (self.checks.items[0].expected) Id.no else Id.yes);
    }

    fn provesChecks(self: *const AliasEffect, suffix: *const AliasEffect) bool {
        if (!suffix.checks_only) return false;
        for (suffix.checks.items) |check| {
            if (check.other != null) return false;
            const input = suffix.nodes.items[@intFromEnum(check.operand)].input;
            if (self.outputs.items[input] != (if (check.expected) Id.yes else Id.no)) return false;
        }
        return true;
    }

    fn bindBoundary(first: *const AliasEffect, second: *const AliasEffect, term: Id) ?Id {
        return switch (second.nodes.items[@intFromEnum(term)]) {
            .constant => term,
            .input => |input| first.outputs.items[input],
            .select, .fresh => null,
        };
    }

    fn thenAtBoundary(first: *const AliasEffect, allocator: std.mem.Allocator, second: *const AliasEffect) !?AliasEffect {
        const graph_owner = first.graph_owner orelse return null;
        if (!second.boundary_only or second.outputs.items.len != second.ports.len) return null;
        for (first.checks.items) |check| if (check.other != null) return null;
        for (second.checks.items) |check| if (check.other != null) return null;
        var builder: Builder = .{};
        defer builder.passed.deinit(allocator);
        defer builder.known_alias.deinit(allocator);
        defer builder.checked_generations.deinit(allocator);
        defer builder.check_hashes.deinit(allocator);
        var published = false;
        defer if (!published) builder.effect.deinit(allocator);

        for (first.checks.items) |check| {
            if (!try builder.recordCheck(allocator, check)) unreachable;
        }
        for (second.checks.items) |check| {
            var bound = check;
            bound.operand = first.bindBoundary(second, check.operand).?;
            if (!try builder.recordCheck(allocator, bound)) return null;
        }
        var exits: std.AutoHashMapUnmanaged(Id, void) = .empty;
        defer exits.deinit(allocator);
        for (second.outputs.items) |output| {
            try builder.appendOutput(allocator, first.bindBoundary(second, output).?);
            const root = builder.effect.outputs.items[builder.effect.outputs.items.len - 1];
            if (root != .no and root != .yes) try exits.put(allocator, root, {});
        }
        for (first.outputs.items) |root| {
            if (root == .no or root == .yes) continue;
            if (!exits.contains(root) and !builder.passed.contains(root)) return null;
        }

        // Every old root still has a direct reference. If an old exit
        // has been cut, the general path discovers the remaining terms.
        graph_owner.owner.references += 1;
        builder.effect.graph_owner = graph_owner;
        builder.effect.nodes = first.nodes;
        builder.effect.ports = first.ports;
        builder.effect.boundary_only = first.boundary_only;
        builder.effect.checks_only = first.checks_only and second.checks_only;
        const result = try builder.effect.seal(allocator);
        published = true;
        return result;
    }

    fn checkInterface(first: *const AliasEffect, second: *const AliasEffect) !void {
        if (first.ports.len != second.ports.len) return error.InvalidInterface;
        if (first.ports.ptr != second.ports.ptr) {
            for (first.ports, second.ports) |left_port, right_port| {
                if (!std.meta.eql(left_port, right_port)) return error.InvalidInterface;
            }
        }
    }

    fn excludesSuccessor(first: *const AliasEffect, second: *const AliasEffect) bool {
        // A prefix failure must survive even if the successor is disabled.
        if (first.checks.items.len != 0 or second.checks.items.len == 0) return false;
        const guard = second.checks.items[0];
        if (guard.origin != null or guard.other != null) return false;
        return switch (second.nodes.items[@intFromEnum(guard.operand)]) {
            .constant => |value| value != guard.expected,
            .input => |port| first.outputs.items[port] == (if (guard.expected) Id.no else Id.yes),
            .fresh, .select => false,
        };
    }

    // The positional interface and its alias predicates are shared by
    // both operands. All suffix reads see the same prefix output vector.
    fn then(first: *const AliasEffect, allocator: std.mem.Allocator, second: *const AliasEffect) !AliasEffect {
        try first.checkInterface(second);
        return first.thenCompatible(allocator, second);
    }

    fn thenCompatible(first: *const AliasEffect, allocator: std.mem.Allocator, second: *const AliasEffect) !AliasEffect {
        if (first.identity and second.owner != null) return second.share();
        // Sealed publications have either a complete exit vector or no normal exit.
        const terminal = first.outputs.items.len != first.ports.len;
        if (first.owner != null and (second.identity or terminal or first.provesChecks(second))) return first.share();
        if (try first.thenAtBoundary(allocator, second)) |result| return result;
        var builder: Builder = .{ .effect = .{ .ports = try allocator.dupe(Property, first.ports) } };
        errdefer builder.effect.deinit(allocator);
        defer builder.interned.deinit(allocator);
        defer builder.unreferenced.deinit(allocator);
        defer builder.passed.deinit(allocator);
        defer builder.known_alias.deinit(allocator);
        defer builder.checked_generations.deinit(allocator);
        defer builder.check_hashes.deinit(allocator);
        try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
        var prefix: Import = .{ .effect = first };
        defer prefix.memo.deinit(allocator);
        defer prefix.pending.deinit(allocator);
        defer prefix.assumptions.deinit(allocator);
        if (!try prefix.checks(&builder, allocator)) return builder.seal(allocator);
        var suffix: Import = .{ .effect = second, .inputs = &prefix };
        defer suffix.memo.deinit(allocator);
        defer suffix.pending.deinit(allocator);
        defer suffix.assumptions.deinit(allocator);
        if (!try suffix.checks(&builder, allocator)) return builder.seal(allocator);
        for (second.outputs.items) |output|
            try builder.appendOutput(allocator, try suffix.term(&builder, allocator, output));
        return builder.seal(allocator);
    }

    const Closure = struct {
        effects: std.ArrayList(AliasEffect) = .empty,

        fn then(self: *const Closure, allocator: std.mem.Allocator, suffixes: []const *const AliasEffect) !Closure {
            if (self.effects.items.len == 0) return .{};
            if (suffixes.len == 0) {
                // No successor can return, but the prefix can still fail.
                var disabled = try disabledEffect(allocator, self.effects.items[0].ports);
                defer disabled.deinit(allocator);
                return self.then(allocator, &.{&disabled});
            }
            var result: Closure = .{};
            errdefer result.deinit(allocator);
            for (self.effects.items) |*prefix| {
                for (suffixes) |suffix| {
                    try prefix.checkInterface(suffix);
                    if (prefix.excludesSuccessor(suffix)) continue;
                    try result.effects.ensureUnusedCapacity(allocator, 1);
                    var composed = try prefix.thenCompatible(allocator, suffix);
                    errdefer composed.deinit(allocator);
                    if (composed.alwaysDisabled()) {
                        composed.deinit(allocator);
                        continue;
                    }
                    for (result.effects.items) |*existing| {
                        if (try existing.sameEffect(allocator, &composed)) {
                            composed.deinit(allocator);
                            break;
                        }
                    } else result.effects.appendAssumeCapacity(composed);
                }
            }
            return result;
        }

        fn deinit(self: *Closure, allocator: std.mem.Allocator) void {
            for (self.effects.items) |*effect| effect.deinit(allocator);
            self.effects.deinit(allocator);
        }
    };

    fn hashNode(node: Node, hashes: []const u64) u64 {
        const tag = std.meta.activeTag(node);
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, tag);
        switch (node) {
            .constant => |value| std.hash.autoHash(&hash, value),
            .input => |port| std.hash.autoHash(&hash, port),
            // The exact comparison checks the identity relation.
            .fresh => {},
            .select => |select| {
                std.hash.autoHash(&hash, aliasKey(select.read, select.write));
                std.hash.autoHash(&hash, hashes[@intFromEnum(select.value)]);
                std.hash.autoHash(&hash, hashes[@intFromEnum(select.fallback)]);
            },
        }
        return hash.final();
    }

    fn termHashes(self: *const AliasEffect) ![]const u64 {
        const graph = self.graph_owner.?;
        if (graph.hashes) |hashes| return hashes;
        const hashes = try graph.owner.allocator.alloc(u64, self.nodes.items.len);
        for (self.nodes.items, 0..) |node, index|
            hashes[index] = hashNode(node, hashes[0..index]);
        graph.hashes = hashes;
        return hashes;
    }

    // Numbering and physical sharing do not contribute to this hash.
    // The closure has one fixed interface, validated by composition.
    fn rootHash(self: *const AliasEffect) !u64 {
        const hashes = try self.termHashes();
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, self.checks.items.len);
        for (self.checks.items) |check| {
            std.hash.autoHash(&hash, check.expected);
            std.hash.autoHash(&hash, check.origin);
            std.hash.autoHash(&hash, hashes[@intFromEnum(check.operand)]);
            const other_hash: ?u64 = if (check.other) |other| hashes[@intFromEnum(other)] else null;
            std.hash.autoHash(&hash, other_hash);
        }
        std.hash.autoHash(&hash, self.outputs.items.len);
        for (self.outputs.items) |output|
            std.hash.autoHash(&hash, hashes[@intFromEnum(output)]);
        return hash.final();
    }

    // Frame a port only if no arm mentions it and no write can
    // change it through aliasing. Coordinates retain interface order.
    fn projectLoopPorts(allocator: std.mem.Allocator, ports: []const Property, blocks: []const *const Block) ![]Property {
        var mentioned: std.AutoHashMapUnmanaged(Property, void) = .empty;
        defer mentioned.deinit(allocator);
        const Kind = @FieldType(Property, "kind");
        var written: std.EnumSet(Kind) = .initEmpty();
        for (blocks) |block| {
            for (block.boundary.keys()) |property| try mentioned.put(allocator, property, {});
            for (block.operations.items) |operation| {
                switch (operation.action) {
                    .require, .require_same => {},
                    else => written.insert(block.propertyOf(operation.result).kind),
                }
            }
        }
        var result: std.ArrayList(Property) = .empty;
        defer result.deinit(allocator);
        for (ports) |port| {
            if (written.contains(port.kind) or mentioned.contains(port))
                try result.append(allocator, port);
        }
        return try result.toOwnedSlice(allocator);
    }

    fn closeBlocks(allocator: std.mem.Allocator, ports: []const Property, blocks: []const *const Block) !Closure {
        const projected = try projectLoopPorts(allocator, ports, blocks);
        defer allocator.free(projected);
        const arms = try allocator.alloc(AliasEffect, blocks.len);
        defer allocator.free(arms);
        var initialized: usize = 0;
        defer for (arms[0..initialized]) |*arm| arm.deinit(allocator);
        const references = try allocator.alloc(*const AliasEffect, blocks.len);
        defer allocator.free(references);
        for (blocks, arms, references) |block, *arm, *reference| {
            arm.* = try publish(allocator, block, projected);
            initialized += 1;
            reference.* = arm;
        }
        return closeIterations(allocator, projected, references);
    }

    fn closeIterations(allocator: std.mem.Allocator, ports: []const Property, arms: []const *const AliasEffect) !Closure {
        var closure: Closure = .{};
        errdefer closure.deinit(allocator);
        try closure.effects.ensureUnusedCapacity(allocator, 1);
        closure.effects.appendAssumeCapacity(try publish(allocator, &.{}, ports));
        const Key = struct { hash: u64, collision: usize = 0 };
        var index: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer index.deinit(allocator);
        try index.put(allocator, .{ .hash = try closure.effects.items[0].rootHash() }, 0);
        var head: usize = 0;
        while (head < closure.effects.items.len) : (head += 1) {
            for (arms) |arm| {
                try closure.effects.ensureUnusedCapacity(allocator, 1);
                var next = try closure.effects.items[head].then(allocator, arm);
                errdefer next.deinit(allocator);
                var key: Key = .{ .hash = try next.rootHash() };
                while (index.get(key)) |candidate| : (key.collision += 1) {
                    if (try next.sameEffect(allocator, &closure.effects.items[candidate])) {
                        next.deinit(allocator);
                        break;
                    }
                } else {
                    try index.put(allocator, key, closure.effects.items.len);
                    closure.effects.appendAssumeCapacity(next);
                }
            }
        }
        return closure;
    }

    // A union containing the zero-step effect and closed under all
    // body arms covers every finite iteration, including failures.
    fn coversIterations(allocator: std.mem.Allocator, arms: []const *const AliasEffect, effects: []const *const AliasEffect) !bool {
        for (effects) |effect| {
            if (effect.identity) break;
        } else return false;

        for (effects) |effect| {
            for (arms) |arm| {
                var next = try effect.then(allocator, arm);
                defer next.deinit(allocator);
                for (effects) |candidate| {
                    if (try next.sameEffect(allocator, candidate)) break;
                } else return false;
            }
        }
        return true;
    }

    fn sameGenerationCheck(self: *const AliasEffect, allocator: std.mem.Allocator, previous: Check, current: Check) !bool {
        var left_check = [_]Check{previous};
        var right_check = [_]Check{current};
        // The earlier diagnostic wins whenever both checks would
        // fail, so only their predicates participate in equivalence.
        right_check[0].origin = previous.origin;
        const left: AliasEffect = .{
            .nodes = self.nodes,
            .checks = .fromOwnedSlice(&left_check),
            .boolean_interface = false,
        };
        var right = left;
        right.checks = .fromOwnedSlice(&right_check);
        return left.sameEffect(allocator, &right);
    }

    // Structural equivalence of the published roots proves equality of
    // transitions and first diagnostics for every admissible entry.
    fn sameEffect(self: *const AliasEffect, allocator: std.mem.Allocator, other: *const AliasEffect) !bool {
        if (self.ports.len != other.ports.len or
            self.checks.items.len != other.checks.items.len or
            self.outputs.items.len != other.outputs.items.len) return false;
        for (self.ports, other.ports) |left, right|
            if (!std.meta.eql(left, right)) return false;

        const Pair = struct { left: Id, right: Id };
        var pending: std.ArrayList(Pair) = .empty;
        defer pending.deinit(allocator);
        var seen: std.AutoHashMapUnmanaged(Pair, void) = .empty;
        defer seen.deinit(allocator);
        for (self.checks.items, other.checks.items) |left, right| {
            if (left.expected != right.expected or left.origin != right.origin or
                (left.other == null) != (right.other == null)) return false;
            if (left.other) |second_operand| try pending.append(allocator, .{ .left = second_operand, .right = right.other.? });
            try pending.append(allocator, .{ .left = left.operand, .right = right.operand });
        }
        for (self.outputs.items, other.outputs.items) |left, right|
            try pending.append(allocator, .{ .left = left, .right = right });

        var fresh_names: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer fresh_names.deinit(allocator);
        var used_names: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer used_names.deinit(allocator);
        while (pending.pop()) |pair| {
            // Fresh leaves in equal subgraphs still constrain the
            // renaming used to compare other roots.
            if (self.nodes.items.ptr == other.nodes.items.ptr and
                self.boolean_interface and pair.left == pair.right) continue;
            const entry = try seen.getOrPut(allocator, pair);
            if (entry.found_existing) continue;
            const left = self.nodes.items[@intFromEnum(pair.left)];
            const right = other.nodes.items[@intFromEnum(pair.right)];
            if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            switch (left) {
                .constant => |value| if (value != right.constant) return false,
                .input => |port| if (port != right.input) return false,
                .fresh => |name| {
                    const binding = try fresh_names.getOrPut(allocator, name);
                    if (binding.found_existing) {
                        if (binding.value_ptr.* != right.fresh) return false;
                    } else {
                        const used = try used_names.getOrPut(allocator, right.fresh);
                        if (used.found_existing) return false;
                        binding.value_ptr.* = right.fresh;
                    }
                },
                .select => |select| {
                    const rhs = right.select;
                    if (@min(select.read, select.write) != @min(rhs.read, rhs.write) or
                        @max(select.read, select.write) != @max(rhs.read, rhs.write)) return false;
                    try pending.append(allocator, .{ .left = select.value, .right = rhs.value });
                    try pending.append(allocator, .{ .left = select.fallback, .right = rhs.fallback });
                },
            }
        }
        return true;
    }

    fn resolveLeaf(self: *const AliasEffect, id: Id, mapping: []const u32) Node {
        var current = id;
        while (true) switch (self.nodes.items[@intFromEnum(current)]) {
            .constant, .input, .fresh => return self.nodes.items[@intFromEnum(current)],
            .select => |select| {
                current = if (mapping[select.read] == mapping[select.write])
                    select.value
                else
                    select.fallback;
            },
        };
    }

    const Value = union(enum) {
        boolean: bool,
        generation: struct { invocation: u64, name: u64 },
    };

    fn valueAt(self: *const AliasEffect, id: Id, mapping: []const u32, input: anytype, invocation: u64) Value {
        return switch (self.resolveLeaf(id, mapping)) {
            .constant => |value| .{ .boolean = value },
            .input => |port| if (@TypeOf(input[port]) == bool) .{ .boolean = input[port] } else input[port],
            .fresh => |name| .{ .generation = .{ .invocation = invocation, .name = name } },
            .select => unreachable,
        };
    }

    fn evaluate(self: *const AliasEffect, id: Id, mapping: []const u32, input: []const bool) bool {
        return self.valueAt(id, mapping, input, 0).boolean;
    }

    fn apply(self: *const AliasEffect, mapping: []const u32, input: []const bool, output: []bool) ?DiagnosticId {
        return self.applyValues(mapping, input, output, 0);
    }

    // Aliased inputs of the same kind agree. For a typed invocation,
    // the caller supplies a namespace unused by all entry generations.
    fn applyValues(self: *const AliasEffect, mapping: []const u32, input: anytype, output: anytype, invocation: u64) ?DiagnosticId {
        return switch (self.execute(mapping, input, output, invocation)) {
            .normal => null,
            .failure => |origin| origin,
            .disabled => unreachable,
        };
    }

    const Outcome = union(enum) { normal, disabled, failure: DiagnosticId };

    fn execute(self: *const AliasEffect, mapping: []const u32, input: anytype, output: anytype, invocation: u64) Outcome {
        std.debug.assert(mapping.len == self.ports.len and input.len == self.ports.len and output.len == self.ports.len);
        for (self.checks.items) |check| {
            const operand = self.valueAt(check.operand, mapping, input, invocation);
            const passed = if (check.other) |other|
                std.meta.eql(operand.generation, self.valueAt(other, mapping, input, invocation).generation)
            else
                operand.boolean == check.expected;
            if (!passed) return if (check.origin) |origin| .{ .failure = origin } else .disabled;
        }
        for (self.outputs.items, output) |id, *value| {
            const result = self.valueAt(id, mapping, input, invocation);
            value.* = if (@TypeOf(value.*) == bool) result.boolean else result;
        }
        return .normal;
    }
};

// Exercise reduced publication on the relocation summaries inferred
// from the semantic graph, using the same elementary move operations.
pub const ReducedRelocations = struct {
    const Site = @import("../global/graph.zig").GlobalNodeId;
    pub const DiagnosticSite = struct { move: ?Site, call: ?Site, step: u32 };

    const CacheKey = struct {
        summary: *const relocation.RelocationSummary,
        mapping: []const relocation.Region,
        call: ?Site,
    };
    const CacheContext = struct {
        pub fn hash(_: CacheContext, key: CacheKey) u64 {
            var state = std.hash.Wyhash.init(@intFromPtr(key.summary));
            std.hash.autoHash(&state, key.call);
            state.update(std.mem.sliceAsBytes(key.mapping));
            return state.final();
        }

        pub fn eql(_: CacheContext, left: CacheKey, right: CacheKey) bool {
            return left.summary == right.summary and left.call == right.call and
                std.mem.eql(relocation.Region, left.mapping, right.mapping);
        }
    };
    const Cache = std.HashMapUnmanaged(CacheKey, AliasEffect, CacheContext, std.hash_map.default_max_load_percentage);

    effect: AliasEffect,
    diagnostic_sites: []DiagnosticSite,

    pub fn init(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary) !ReducedRelocations {
        const ports = try allocator.alloc(Property, try std.math.mul(usize, summary.formals.len, 3));
        defer allocator.free(ports);
        const mapping = try allocator.alloc(relocation.Region, summary.formals.len);
        defer allocator.free(mapping);
        for (mapping, 0..) |*entry, region| {
            const id = std.math.cast(u32, region) orelse return error.InvalidInterface;
            entry.* = @enumFromInt(id);
            ports[region * 3 ..][0..3].* = .{
                .{ .region = id, .kind = .occupancy },
                .{ .region = id, .kind = .authority },
                .{ .region = id, .kind = .observation },
            };
        }
        var block: Block = .{};
        defer block.deinit(allocator);
        var sites: std.ArrayList(DiagnosticSite) = .empty;
        defer sites.deinit(allocator);
        var effect = compiled: {
            var cache: Cache = .empty;
            defer {
                var entries = cache.iterator();
                while (entries.next()) |entry| {
                    allocator.free(entry.key_ptr.mapping);
                    entry.value_ptr.deinit(allocator);
                }
                cache.deinit(allocator);
            }
            break :compiled try compile(allocator, summary, ports, mapping, &block, &sites, null, &cache);
        };
        errdefer effect.deinit(allocator);
        std.debug.assert(effect.owner.?.references == 1);
        const live_sites = try allocator.alloc(DiagnosticSite, effect.checks.items.len);
        for (effect.checks.items, live_sites, 0..) |*check, *site, index| {
            site.* = sites.items[@intFromEnum(check.origin.?)];
            check.origin = @enumFromInt(index);
        }
        return .{ .effect = effect, .diagnostic_sites = live_sites };
    }

    fn inheritedCallSite(summary: *const relocation.RelocationSummary, site: ?Site) ?Site {
        if (site == null) return null;
        for (summary.operations.items) |operation| {
            switch (operation) {
                .move => return site,
                .call => |call| if (call.site == null) return site,
            }
        }
        // Every child installs its own nearest call site.
        return null;
    }

    fn compile(allocator: std.mem.Allocator, summary: *const relocation.RelocationSummary, ports: []const Property, mapping: []const relocation.Region, block: *Block, sites: *std.ArrayList(DiagnosticSite), call_site: ?Site, cache: *Cache) anyerror!AliasEffect {
        var result: ?AliasEffect = null;
        errdefer if (result) |*effect| effect.deinit(allocator);
        for (summary.operations.items) |operation| {
            if (result) |effect| {
                if (effect.outputs.items.len != ports.len) break;
            }
            var next = switch (operation) {
                .move => |local| move: {
                    block.clearRetainingCapacity(allocator);
                    try CompiledRelocations.emitMove(block, allocator, .{ mapping[@intFromEnum(local.regions[0])], mapping[@intFromEnum(local.regions[1])] });
                    for (block.operations.items) |*step| {
                        if (step.diagnostic == null) continue;
                        const origin = std.math.cast(u32, sites.items.len) orelse return error.GraphTooLarge;
                        try sites.append(allocator, .{
                            .move = local.site,
                            .call = call_site,
                            .step = @intFromEnum(step.diagnostic.?),
                        });
                        step.diagnostic = @enumFromInt(origin);
                    }
                    break :move try AliasEffect.publish(allocator, block, ports);
                },
                .call => |call| call: {
                    var small: [8]relocation.Region = undefined;
                    const nested = if (call.mapping.len <= small.len)
                        small[0..call.mapping.len]
                    else
                        try allocator.alloc(relocation.Region, call.mapping.len);
                    defer if (call.mapping.len > small.len) allocator.free(nested);
                    for (nested, call.mapping) |*region, local| region.* = mapping[@intFromEnum(local)];
                    var key: CacheKey = .{
                        .summary = call.summary,
                        .mapping = nested,
                        .call = inheritedCallSite(call.summary, call.site orelse call_site),
                    };
                    if (cache.getPtr(key)) |cached| break :call cached.share();
                    var compiled = try compile(allocator, call.summary, ports, nested, block, sites, key.call, cache);
                    errdefer compiled.deinit(allocator);
                    key.mapping = try allocator.dupe(relocation.Region, nested);
                    errdefer allocator.free(key.mapping);
                    try cache.put(allocator, key, compiled);
                    break :call compiled.share();
                },
            };
            if (result) |*prefix| {
                defer next.deinit(allocator);
                const composed = try prefix.then(allocator, &next);
                prefix.deinit(allocator);
                result = composed;
            } else {
                result = next;
            }
        }
        return result orelse try AliasEffect.publish(allocator, &.{}, ports);
    }

    pub fn deinit(self: *ReducedRelocations, allocator: std.mem.Allocator) void {
        self.effect.deinit(allocator);
        allocator.free(self.diagnostic_sites);
    }

    pub fn evaluate(self: *const ReducedRelocations, allocator: std.mem.Allocator, occupancy: []bool, writable: []const bool, observations: []bool) !bool {
        return try self.evaluateDiagnostic(allocator, occupancy, writable, observations) == null;
    }

    pub fn evaluateMapped(self: *const ReducedRelocations, allocator: std.mem.Allocator, regions: []const relocation.Region, occupancy: []bool, writable: []const bool, observations: []bool) !bool {
        return try self.evaluateWithMapping(allocator, regions, occupancy, writable, observations) == null;
    }

    pub fn evaluateDiagnostic(self: *const ReducedRelocations, allocator: std.mem.Allocator, occupancy: []bool, writable: []const bool, observations: []bool) !?u32 {
        const diagnostic = try self.evaluateWithMapping(allocator, null, occupancy, writable, observations);
        return if (diagnostic) |origin| @intFromEnum(origin) else null;
    }

    fn evaluateWithMapping(self: *const ReducedRelocations, allocator: std.mem.Allocator, regions: ?[]const relocation.Region, occupancy: []bool, writable: []const bool, observations: []bool) !?DiagnosticId {
        const width = self.effect.ports.len;
        const formals = width / 3;
        if ((if (regions) |bindings| bindings.len else occupancy.len) != formals or
            occupancy.len != writable.len or occupancy.len != observations.len) return error.InvalidInterface;
        const mapping = try allocator.alloc(u32, width);
        defer allocator.free(mapping);
        const input = try allocator.alloc(bool, width);
        defer allocator.free(input);
        const output = try allocator.alloc(bool, width);
        defer allocator.free(output);
        for (0..formals) |formal| {
            const region = if (regions) |bindings| @intFromEnum(bindings[formal]) else @as(u32, @intCast(formal));
            if (region >= occupancy.len) return error.InvalidInterface;
            @memset(mapping[formal * 3 ..][0..3], region);
            input[formal * 3 ..][0..3].* = .{ occupancy[region], writable[region], observations[region] };
        }
        if (self.effect.apply(mapping, input, output)) |diagnostic| return diagnostic;
        for (0..formals) |formal| {
            const region = mapping[formal * 3];
            occupancy[region] = output[formal * 3];
            observations[region] = output[formal * 3 + 2];
        }
        return null;
    }
};

test "sparse compositional graph checks alias conditions without enumerating partitions" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 0, .kind = .occupancy },
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
    };
    var effect = effect: {
        var block: Block = .{};
        defer block.deinit(allocator);
        for (0..4096) |_| try block.emit(allocator, ports[0], .{ .set = true });
        try block.emit(allocator, ports[1], .{ .require = true });
        try block.emit(allocator, ports[2], .{ .set = false });
        try block.emit(allocator, ports[1], .{ .require = true });
        break :effect try AliasEffect.publish(allocator, &block, &ports);
    };
    defer effect.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), effect.checks.items.len);
    try std.testing.expect(effect.nodes.items.len < 12);
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 } }) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            const expected: ?DiagnosticId = expected: {
                storage[mapping[0]] = true;
                if (!storage[mapping[1]]) break :expected @enumFromInt(4096);
                storage[mapping[2]] = false;
                if (!storage[mapping[1]]) break :expected @enumFromInt(4098);
                break :expected null;
            };
            var output: [3]bool = undefined;
            try std.testing.expectEqual(expected, effect.apply(&mapping, &input, &output));
            if (expected == null)
                try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph composes alias DAG roots and releases both operands" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var effect = effect: {
        var prefix: Block = .{};
        defer prefix.deinit(allocator);
        try prefix.emit(allocator, a, .{ .require = false });
        try prefix.emit(allocator, a, .{ .set = true });
        var suffix: Block = .{};
        defer suffix.deinit(allocator);
        try suffix.emit(allocator, b, .{ .require = true });
        suffix.operations.items[0].diagnostic = @enumFromInt(7);
        try suffix.emit(allocator, a, .{ .set = false });
        var left = try AliasEffect.publish(allocator, &prefix, &ports);
        defer left.deinit(allocator);
        var right = try AliasEffect.publish(allocator, &suffix, &ports);
        defer right.deinit(allocator);
        break :effect try left.then(allocator, &right);
    };
    defer effect.deinit(allocator);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        for (0..4) |bits| {
            const values = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
            const input = [2]bool{ values[mapping[0]], values[mapping[1]] };
            var output: [2]bool = undefined;
            var expected = values;
            const failure: ?DiagnosticId = failure: {
                if (expected[mapping[0]]) break :failure @enumFromInt(0);
                expected[mapping[0]] = true;
                if (!expected[mapping[1]]) break :failure @enumFromInt(7);
                expected[mapping[0]] = false;
                break :failure null;
            };
            try std.testing.expectEqual(failure, effect.apply(&mapping, &input, &output));
            if (failure == null)
                try std.testing.expectEqual([2]bool{ expected[mapping[0]], expected[mapping[1]] }, output);
        }
    }
}

test "sparse compositional graph translation does not allocate for overwritten terms" {
    const allocator = std.testing.allocator;
    var ports: [128]Property = undefined;
    for (&ports, 0..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var prefix: Block = .{};
    defer prefix.deinit(allocator);
    try prefix.emit(allocator, ports[0], .{ .require = true });
    var small = try AliasEffect.publish(allocator, &prefix, &ports);
    defer small.deinit(allocator);
    for (ports, 0..) |port, index|
        try prefix.emit(allocator, port, .{ .set = index % 2 == 0 });
    var large = try AliasEffect.publish(allocator, &prefix, &ports);
    defer large.deinit(allocator);
    try std.testing.expect(large.nodes.items.len >= 4096);

    var overwrite: Block = .{};
    defer overwrite.deinit(allocator);
    for (ports) |port| try overwrite.emit(allocator, port, .{ .set = false });
    var suffix = try AliasEffect.publish(allocator, &overwrite, &ports);
    defer suffix.deinit(allocator);

    var small_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var small_result = try small.then(small_alloc.allocator(), &suffix);
    defer small_result.deinit(small_alloc.allocator());
    var large_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var large_result = try large.then(large_alloc.allocator(), &suffix);
    defer large_result.deinit(large_alloc.allocator());
    try std.testing.expectEqual(small_alloc.allocated_bytes, large_alloc.allocated_bytes);
    try std.testing.expectEqual(small_alloc.allocations, large_alloc.allocations);
    try std.testing.expectEqualSlices(AliasEffect.Node, small_result.nodes.items, large_result.nodes.items);
    try std.testing.expectEqualSlices(AliasEffect.Check, small_result.checks.items, large_result.checks.items);
    try std.testing.expectEqualSlices(AliasEffect.Id, small_result.outputs.items, large_result.outputs.items);
}

test "sparse compositional graph removes repeated alias predicates at the seam" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var clear_block: Block = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, a, .{ .set = false });
    var clear = try AliasEffect.publish(allocator, &clear_block, &ports);
    defer clear.deinit(allocator);
    var set_block: Block = .{};
    defer set_block.deinit(allocator);
    try set_block.emit(allocator, a, .{ .set = true });
    var set = try AliasEffect.publish(allocator, &set_block, &ports);
    defer set.deinit(allocator);

    var result = try clear.then(allocator, &set);
    defer result.deinit(allocator);
    for (0..4096) |index| {
        const last = index % 2 != 0;
        const next = try result.then(allocator, if (last) &set else &clear);
        result.deinit(allocator);
        result = next;
        try std.testing.expectEqual(@as(usize, 4), result.nodes.items.len);
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
            for ([_]bool{ false, true }) |initial| {
                var output: [2]bool = undefined;
                try std.testing.expectEqual(null, result.apply(&mapping, &.{ initial, initial }, &output));
                try std.testing.expectEqual([2]bool{ last, if (mapping[1] == 0) last else initial }, output);
            }
        }
    }
}

test "sparse compositional graph reduces obligations on paths that passed earlier checks" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, port, .{ .require = true });
    block.operations.items[0].diagnostic = @enumFromInt(17);
    var first = try AliasEffect.publish(allocator, &block, &.{port});
    defer first.deinit(allocator);

    block.operations.items[0].diagnostic = @enumFromInt(23);
    var later = try AliasEffect.publish(allocator, &block, &.{port});
    defer later.deinit(allocator);
    var result = try first.then(allocator, &later);
    defer result.deinit(allocator);
    for (0..4096) |_| {
        const next = try result.then(allocator, &later);
        result.deinit(allocator);
        result = next;
    }
    try std.testing.expectEqual(@as(usize, 1), result.checks.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), result.apply(&.{0}, &.{false}, &output).?);
    try std.testing.expectEqual(null, result.apply(&.{0}, &.{true}, &output));
    try std.testing.expect(output[0]);

    block.operations.items[0].action = .{ .require = false };
    var opposite = try AliasEffect.publish(allocator, &block, &.{port});
    defer opposite.deinit(allocator);
    var terminal = try result.then(allocator, &opposite);
    defer terminal.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), terminal.outputs.items.len);
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), terminal.apply(&.{0}, &.{false}, &output).?);
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(23)), terminal.apply(&.{0}, &.{true}, &output).?);
}

test "sparse compositional graph projects checked values only on normal exits" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var clear_block: Block = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, a, .{ .set = false });
    var clear = try AliasEffect.publish(allocator, &clear_block, &ports);
    defer clear.deinit(allocator);

    var check_block: Block = .{};
    defer check_block.deinit(allocator);
    try check_block.emit(allocator, b, .{ .require = true });
    check_block.operations.items[0].diagnostic = @enumFromInt(17);
    var check = try AliasEffect.publish(allocator, &check_block, &ports);
    defer check.deinit(allocator);

    try std.testing.expectEqual(AliasEffect.Id.yes, check.outputs.items[1]);
    var result = try check.then(allocator, &clear);
    defer result.deinit(allocator);
    // A write to a can change b after the check when the ports alias.
    try std.testing.expect(result.outputs.items[1] != .yes);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(17)), result.apply(&mapping, &.{ false, false }, &output).?);
        try std.testing.expectEqual(null, result.apply(&mapping, &.{ true, true }, &output));
        try std.testing.expectEqual([2]bool{ false, mapping[1] != 0 }, output);
    }

    check_block.operations.items[0].diagnostic = @enumFromInt(23);
    var later = try AliasEffect.publish(allocator, &check_block, &ports);
    defer later.deinit(allocator);
    var composed = try result.then(allocator, &later);
    defer composed.deinit(allocator);
    try std.testing.expectEqual(AliasEffect.Id.yes, composed.outputs.items[1]);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(23)), composed.apply(&.{ 0, 0 }, &.{ true, true }, &output).?);
}

test "sparse compositional graph imports a deep alias chain without recursive traversal" {
    const allocator = std.testing.allocator;
    const count = 32_768;
    const ports = try allocator.alloc(Property, count + 1);
    var prefix: AliasEffect = .{ .ports = ports };
    defer prefix.deinit(allocator);
    try prefix.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true }, .{ .input = 0 } });
    var chain: AliasEffect.Id = @enumFromInt(2);
    for (ports, 0..) |*port, index| {
        port.* = .{ .region = @intCast(index), .kind = .occupancy };
        if (index == 0) continue;
        const next: AliasEffect.Id = @enumFromInt(prefix.nodes.items.len);
        try prefix.nodes.append(allocator, .{ .select = .{
            .read = 0,
            .write = @intCast(index),
            .value = if (index % 2 == 0) .yes else .no,
            .fallback = chain,
        } });
        chain = next;
    }
    try prefix.outputs.resize(allocator, ports.len);
    @memset(prefix.outputs.items, .no);
    prefix.outputs.items[0] = chain;

    // The suffix observes the deep term via an entry leaf and returns
    // the prefix outputs unchanged.
    var empty: Block = .{};
    defer empty.deinit(allocator);
    var identity = try AliasEffect.publish(allocator, &empty, ports);
    defer identity.deinit(allocator);
    var result = try prefix.then(allocator, &identity);
    defer result.deinit(allocator);
    try std.testing.expectEqual(prefix.nodes.items.len, result.nodes.items.len);
    const mapping = try allocator.alloc(u32, ports.len);
    defer allocator.free(mapping);
    for (mapping, 0..) |*entry, index| entry.* = @intCast(index);
    const input = try allocator.alloc(bool, ports.len);
    defer allocator.free(input);
    @memset(input, false);
    try std.testing.expect(!result.evaluate(result.outputs.items[0], mapping, input));
    mapping[count] = 0;
    try std.testing.expect(result.evaluate(result.outputs.items[0], mapping, input));
}

test "sparse compositional graph shares a reduced identity composition without allocating" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var effect_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = blk: {
        var block: Block = .{};
        defer block.deinit(allocator);
        var identity = try AliasEffect.publish(allocator, &block, &.{port});
        defer identity.deinit(allocator);

        try block.emit(allocator, port, .{ .require = true });
        var effect = try AliasEffect.publish(effect_alloc.allocator(), &block, &.{port});
        defer effect.deinit(effect_alloc.allocator());
        var shared = try identity.then(no_alloc.allocator(), &effect);
        defer shared.deinit(no_alloc.allocator());
        var retained = try shared.then(no_alloc.allocator(), &identity);
        errdefer retained.deinit(no_alloc.allocator());
        try std.testing.expectEqual(effect.nodes.items.ptr, retained.nodes.items.ptr);
        break :blk retained;
    };
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(@as(usize, 0), no_alloc.allocations);
    var output: [1]bool = undefined;
    try std.testing.expect(result.apply(&.{0}, &.{false}, &output) != null);
    try std.testing.expectEqual(null, result.apply(&.{0}, &.{true}, &output));
}

test "sparse compositional graph releases the suffix after a terminal prefix" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var prefix_block: Block = .{};
    defer prefix_block.deinit(allocator);
    try prefix_block.emit(allocator, port, .{ .require = true });
    try prefix_block.emit(allocator, port, .{ .require = false });
    prefix_block.operations.items[0].diagnostic = @enumFromInt(17);
    prefix_block.operations.items[1].diagnostic = @enumFromInt(23);
    var prefix = try AliasEffect.publish(allocator, &prefix_block, &.{port});
    defer prefix.deinit(allocator);

    var suffix_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = blk: {
        var suffix_block: Block = .{};
        defer suffix_block.deinit(allocator);
        try suffix_block.emit(allocator, port, .{ .set = true });
        var suffix = try AliasEffect.publish(suffix_alloc.allocator(), &suffix_block, &.{port});
        defer suffix.deinit(suffix_alloc.allocator());
        break :blk try prefix.then(no_alloc.allocator(), &suffix);
    };
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(suffix_alloc.allocated_bytes, suffix_alloc.freed_bytes);
    try std.testing.expectEqual(prefix.checks.items.ptr, result.checks.items.ptr);
    try std.testing.expectEqual(@as(usize, 0), result.outputs.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), result.apply(&.{0}, &.{false}, &output));
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(23)), result.apply(&.{0}, &.{true}, &output));
}

test "sparse compositional graph bounds interleaved writes under all alias partitions" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
        .{ .region = 3, .kind = .occupancy },
    };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, ports[0], .{ .set = false });
    try block.emit(allocator, ports[1], .{ .set = true });
    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);

    var result = body.share();
    defer result.deinit(allocator);
    for (0..4096) |_| {
        const next = try result.then(allocator, &body);
        result.deinit(allocator);
        result = next;
        try std.testing.expectEqual(body.nodes.items.len, result.nodes.items.len);
    }
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (partitions) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            storage[mapping[0]] = false;
            storage[mapping[1]] = true;
            var output: [3]bool = undefined;
            try std.testing.expectEqual(null, result.apply(&mapping, &input, &output));
            try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph imports a shared boundary producer once" {
    const allocator = std.testing.allocator;
    const count = 256;
    var left: AliasEffect = .{};
    defer left.deinit(allocator);
    try left.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true }, .{ .input = 0 } });
    var chain: AliasEffect.Id = @enumFromInt(2);
    for (1..count + 1) |port| {
        const next: AliasEffect.Id = @enumFromInt(left.nodes.items.len);
        try left.nodes.append(allocator, .{ .select = .{
            .read = 0,
            .write = @intCast(port),
            .value = if (port % 2 == 0) .yes else .no,
            .fallback = chain,
        } });
        chain = next;
    }
    try left.outputs.resize(allocator, count);
    @memset(left.outputs.items, chain);

    var right: AliasEffect = .{};
    defer right.deinit(allocator);
    try right.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    for (0..count) |port| try right.nodes.append(allocator, .{ .input = @intCast(port) });

    var builder: AliasEffect.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.unreferenced.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, left.nodes.items[0..2]);
    var prefix: AliasEffect.Import = .{ .effect = &left };
    defer prefix.memo.deinit(allocator);
    defer prefix.pending.deinit(allocator);
    defer prefix.assumptions.deinit(allocator);
    var suffix: AliasEffect.Import = .{ .effect = &right, .inputs = &prefix };
    defer suffix.memo.deinit(allocator);
    const expected = try suffix.term(&builder, allocator, @enumFromInt(2));
    for (3..count + 2) |index|
        try std.testing.expectEqual(expected, try suffix.term(&builder, allocator, @enumFromInt(index)));
    try std.testing.expectEqual(@as(usize, count + 1), prefix.visited + suffix.visited);
}

test "sparse compositional graph agrees with concrete execution under either grouping" {
    const allocator = std.testing.allocator;
    const ports = [_]Property{
        .{ .region = 1, .kind = .occupancy },
        .{ .region = 2, .kind = .occupancy },
        .{ .region = 3, .kind = .occupancy },
    };
    const Instruction = struct {
        port: usize,
        action: Block.Action,
        source: usize,

        fn decode(index: usize) @This() {
            const width = 4 + ports.len;
            const port = index / width;
            const operation = index % width;
            return switch (operation) {
                0, 1 => .{ .port = port, .action = .{ .require = operation == 1 }, .source = port },
                2, 3 => .{ .port = port, .action = .{ .set = operation == 3 }, .source = port },
                else => .{ .port = port, .action = .copy, .source = operation - 4 },
            };
        }

        fn publish(self: @This(), gpa: std.mem.Allocator, origin: DiagnosticId) !AliasEffect {
            var block: Block = .{};
            defer block.deinit(gpa);
            try block.emitFrom(gpa, ports[self.port], ports[self.source], self.action);
            if (self.action == .require) block.operations.items[0].diagnostic = origin;
            return AliasEffect.publish(gpa, &block, &ports);
        }
    };
    const choices = ports.len * (4 + ports.len);
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (0..choices * choices * choices) |program| {
        const operations = [3]Instruction{
            .decode(program % choices),
            .decode(program / choices % choices),
            .decode(program / (choices * choices)),
        };
        var first = try operations[0].publish(allocator, @enumFromInt(0));
        defer first.deinit(allocator);
        var second = try operations[1].publish(allocator, @enumFromInt(1));
        defer second.deinit(allocator);
        var third = try operations[2].publish(allocator, @enumFromInt(2));
        defer third.deinit(allocator);
        var pair_left = try first.then(allocator, &second);
        defer pair_left.deinit(allocator);
        var pair_right = try second.then(allocator, &third);
        defer pair_right.deinit(allocator);
        var left = try pair_left.then(allocator, &third);
        defer left.deinit(allocator);
        var right = try first.then(allocator, &pair_right);
        defer right.deinit(allocator);

        for (partitions) |mapping| {
            for (0..8) |bits| {
                var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
                const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
                const diagnostic: ?DiagnosticId = execute: {
                    for (operations, 0..) |op, index| {
                        const place = &storage[mapping[op.port]];
                        switch (op.action) {
                            .set => |value| place.* = value,
                            .copy => place.* = storage[mapping[op.source]],
                            .require => |expected| if (place.* != expected) break :execute @enumFromInt(index),
                            else => unreachable,
                        }
                    }
                    break :execute null;
                };
                for ([_]*const AliasEffect{ &left, &right }) |summary| {
                    var output: [3]bool = undefined;
                    try std.testing.expectEqual(diagnostic, summary.apply(&mapping, &input, &output));
                    if (diagnostic == null)
                        try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
                }
            }
        }
    }
}

test "sparse compositional graph composes copies of evaluated storage snapshots" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const c: Property = .{ .region = 3, .kind = .occupancy };
    const ports = [_]Property{ a, b, c };

    var initialize: Block = .{};
    defer initialize.deinit(allocator);
    try initialize.emit(allocator, c, .{ .set = true });
    var first = try AliasEffect.publish(allocator, &initialize, &ports);
    defer first.deinit(allocator);

    var copy: Block = .{};
    defer copy.deinit(allocator);
    try copy.emitFrom(allocator, b, a, .copy);
    try copy.emit(allocator, a, .{ .set = false });
    var second = try AliasEffect.publish(allocator, &copy, &ports);
    defer second.deinit(allocator);
    var result = try first.then(allocator, &second);
    defer result.deinit(allocator);

    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 } }) |mapping| {
        for (0..8) |bits| {
            var storage = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
            const input = [3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            storage[mapping[2]] = true;
            storage[mapping[1]] = storage[mapping[0]];
            storage[mapping[0]] = false;
            var output: [3]bool = undefined;
            try std.testing.expectEqual(null, result.apply(&mapping, &input, &output));
            try std.testing.expectEqual([3]bool{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] }, output);
        }
    }
}

test "sparse compositional graph frees unobserved copy terms at publication" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var block: Block = .{};
    defer block.deinit(allocator);
    for (0..256) |_| {
        try block.emitFrom(allocator, a, b, .copy);
        try block.emitFrom(allocator, b, a, .copy);
    }
    try block.emit(allocator, a, .{ .set = false });
    try block.emit(allocator, b, .{ .set = false });
    var effect = try AliasEffect.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), effect.nodes.capacity);
    try std.testing.expectEqualSlices(AliasEffect.Id, &.{ .no, .no }, effect.outputs.items);
}

test "sparse compositional graph compaction scratch follows live terms" {
    const allocator = std.testing.allocator;
    var allocated: [2]usize = undefined;
    for ([_]usize{ 1, 16_384 }, &allocated) |dead, *bytes| {
        var builder: AliasEffect.Builder = .{};
        var tracked = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracked.allocator();
        defer builder.effect.deinit(gpa);
        try builder.effect.nodes.appendSlice(gpa, &.{ .{ .constant = false }, .{ .constant = true } });
        for (0..dead) |index| try builder.effect.nodes.append(gpa, .{ .input = @intCast(index) });
        const observed: AliasEffect.Id = @enumFromInt(builder.effect.nodes.items.len);
        try builder.effect.nodes.append(gpa, .{ .input = @intCast(dead) });
        try builder.effect.checks.append(gpa, .{ .operand = observed, .expected = true, .origin = @enumFromInt(17) });
        const before = tracked.allocated_bytes;
        try builder.compact(gpa);
        bytes.* = tracked.allocated_bytes - before;
        try std.testing.expectEqual(@as(usize, 3), builder.effect.nodes.capacity);
        try std.testing.expectEqual(@as(AliasEffect.Id, @enumFromInt(2)), builder.effect.checks.items[0].operand);
        try std.testing.expectEqual(@as(u32, @intCast(dead)), builder.effect.nodes.items[2].input);
    }
    try std.testing.expectEqual(allocated[0], allocated[1]);
}

test "sparse compositional graph self copies preserve an existing effect under aliasing" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .set = true });
    var baseline_alloc = std.testing.FailingAllocator.init(allocator, .{});
    var baseline = try AliasEffect.publish(baseline_alloc.allocator(), &block, &ports);
    defer baseline.deinit(baseline_alloc.allocator());

    for (0..4096) |_| try block.emitFrom(allocator, b, b, .copy);
    var tracked = std.testing.FailingAllocator.init(allocator, .{});
    var effect = try AliasEffect.publish(tracked.allocator(), &block, &ports);
    defer effect.deinit(tracked.allocator());
    try std.testing.expectEqual(baseline_alloc.allocated_bytes, tracked.allocated_bytes);
    try std.testing.expectEqualSlices(AliasEffect.Node, baseline.nodes.items, effect.nodes.items);
    try std.testing.expectEqualSlices(AliasEffect.Id, baseline.outputs.items, effect.outputs.items);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(null, effect.apply(&mapping, &.{ false, false }, &output));
        try std.testing.expectEqual([2]bool{ true, mapping[1] == 0 }, output);
    }
}

test "sparse compositional graph shares a prefix that proves a nonidentity suffix" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var write: Block = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, a, .{ .set = true });
    var prefix = try AliasEffect.publish(allocator, &write, &ports);
    defer prefix.deinit(allocator);

    var checks: Block = .{};
    defer checks.deinit(allocator);
    try checks.emit(allocator, a, .{ .require = true });
    var suffix = try AliasEffect.publish(allocator, &checks, &ports);
    defer suffix.deinit(allocator);
    try std.testing.expect(!suffix.identity);

    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var result = try prefix.then(no_alloc.allocator(), &suffix);
    defer result.deinit(no_alloc.allocator());
    try std.testing.expectEqual(prefix.nodes.items.ptr, result.nodes.items.ptr);

    // Requiring the potentially aliased b retains its obligation.
    try checks.emit(allocator, b, .{ .require = true });
    checks.operations.items[1].diagnostic = @enumFromInt(17);
    var conditional = try AliasEffect.publish(allocator, &checks, &ports);
    defer conditional.deinit(allocator);
    var general = try prefix.then(allocator, &conditional);
    defer general.deinit(allocator);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), general.apply(&.{ 0, 1 }, &.{ false, false }, &output));
    try std.testing.expectEqual(null, general.apply(&.{ 0, 0 }, &.{ false, false }, &output));
}

test "sparse compositional graph shares live terms with a residual suffix diagnostic" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };

    var result = blk: {
        var write: Block = .{};
        defer write.deinit(allocator);
        try write.emit(allocator, a, .{ .set = true });
        var prefix = try AliasEffect.publish(allocator, &write, &ports);
        defer prefix.deinit(allocator);

        var check: Block = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, b, .{ .require = true });
        check.operations.items[0].diagnostic = @enumFromInt(17);
        var suffix = try AliasEffect.publish(allocator, &check, &ports);
        defer suffix.deinit(allocator);
        var composed = try prefix.then(allocator, &suffix);
        errdefer composed.deinit(allocator);
        try std.testing.expectEqual(prefix.nodes.items.ptr, composed.nodes.items.ptr);
        try std.testing.expect(prefix.outputs.items.ptr != composed.outputs.items.ptr);
        try std.testing.expectEqual(@as(usize, 1), composed.checks.items.len);
        break :blk composed;
    };
    defer result.deinit(allocator);
    var output: [2]bool = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), result.apply(&.{ 0, 1 }, &.{ false, false }, &output));
    try std.testing.expectEqual(null, result.apply(&.{ 0, 0 }, &.{ false, false }, &output));
    try std.testing.expectEqual([2]bool{ true, true }, output);
}

test "sparse compositional graph shares large term pools without retaining operand boundaries" {
    const allocator = std.testing.allocator;
    var ports: [128]Property = undefined;
    for (&ports, 0..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var check: Block = .{};
    defer check.deinit(allocator);
    try check.emit(allocator, ports[127], .{ .require = true });
    var suffix = try AliasEffect.publish(allocator, &check, &ports);
    defer suffix.deinit(allocator);

    var composition_bytes: [2]usize = undefined;
    for ([_]usize{ 1, 127 }, &composition_bytes) |writes, *bytes| {
        var prefix_alloc = std.testing.FailingAllocator.init(allocator, .{});
        var composition_alloc = std.testing.FailingAllocator.init(allocator, .{});
        const prefix_gpa = prefix_alloc.allocator();
        const composition_gpa = composition_alloc.allocator();
        {
            var composed, const retained_bytes = blk: {
                var block: Block = .{};
                defer block.deinit(allocator);
                for (ports[0..writes], 0..) |port, index|
                    try block.emit(allocator, port, .{ .set = index % 2 == 0 });
                var prefix = try AliasEffect.publish(prefix_gpa, &block, &ports);
                defer prefix.deinit(prefix_gpa);
                if (writes > 1) try std.testing.expect(prefix.nodes.items.len > 4096);
                var result = try prefix.then(composition_gpa, &suffix);
                errdefer result.deinit(composition_gpa);
                try std.testing.expectEqual(prefix.nodes.items.ptr, result.nodes.items.ptr);
                try std.testing.expectEqual(prefix.ports.ptr, result.ports.ptr);
                const term_bytes = prefix.nodes.capacity * @sizeOf(AliasEffect.Node);
                const interface_bytes = prefix.ports.len * @sizeOf(Property);
                break :blk .{ result, term_bytes + interface_bytes + @sizeOf(AliasEffect.GraphOwner) };
            };
            defer composed.deinit(composition_gpa);
            try std.testing.expectEqual(retained_bytes, prefix_alloc.allocated_bytes - prefix_alloc.freed_bytes);
            bytes.* = composition_alloc.allocated_bytes;

            var mapping: [128]u32 = undefined;
            for (&mapping, 0..) |*port, index| port.* = @intCast(index);
            var output: [128]bool = undefined;
            const input = [_]bool{false} ** 128;
            try std.testing.expect(composed.apply(&mapping, &input, &output) != null);
            mapping[127] = 0;
            try std.testing.expectEqual(null, composed.apply(&mapping, &input, &output));
        }
        try std.testing.expectEqual(prefix_alloc.allocated_bytes, prefix_alloc.freed_bytes);
        try std.testing.expectEqual(composition_alloc.allocated_bytes, composition_alloc.freed_bytes);
    }
    try std.testing.expectEqual(composition_bytes[0], composition_bytes[1]);
}

test "sparse compositional graph shares terms across a write on an independent property" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const authority: Property = .{ .region = 1, .kind = .authority };
    const ports = [_]Property{ a, b, authority };

    var write: Block = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, a, .{ .set = true });
    try write.emit(allocator, authority, .{ .set = true });
    var prefix = try AliasEffect.publish(allocator, &write, &ports);
    defer prefix.deinit(allocator);

    var revoke: Block = .{};
    defer revoke.deinit(allocator);
    try revoke.emit(allocator, authority, .{ .set = false });
    var suffix = try AliasEffect.publish(allocator, &revoke, &ports);
    defer suffix.deinit(allocator);
    var result = try prefix.then(allocator, &suffix);
    defer result.deinit(allocator);
    try std.testing.expectEqual(prefix.nodes.items.ptr, result.nodes.items.ptr);
    try std.testing.expectEqual(AliasEffect.Id.no, result.outputs.items[2]);
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 1, 0 } }) |mapping| {
        var output: [3]bool = undefined;
        try std.testing.expectEqual(null, result.apply(&mapping, &.{ false, false, false }, &output));
        try std.testing.expectEqual([3]bool{ true, mapping[1] == 0, false }, output);
    }

    // Without an earlier write to authority, its entry term dies.
    write.operations.items.len -= 1;
    var with_dead_root = try AliasEffect.publish(allocator, &write, &ports);
    defer with_dead_root.deinit(allocator);
    var packed_result = try with_dead_root.then(allocator, &suffix);
    defer packed_result.deinit(allocator);
    try std.testing.expectEqual(with_dead_root.nodes.items.len - 1, packed_result.nodes.items.len);
}

test "sparse compositional graph certifies stable powers by their published roots" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = true });
    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var squared = try body.then(allocator, &body);
    defer squared.deinit(allocator);
    var cubed = try squared.then(allocator, &body);
    defer cubed.deinit(allocator);
    try std.testing.expect(try body.sameEffect(allocator, &squared));
    try std.testing.expect(try squared.sameEffect(allocator, &cubed));

    block.operations.items[0].diagnostic = @enumFromInt(17);
    var different = try AliasEffect.publish(allocator, &block, &ports);
    defer different.deinit(allocator);
    var different_squared = try different.then(allocator, &different);
    defer different_squared.deinit(allocator);
    try std.testing.expect(!try squared.sameEffect(allocator, &different_squared));
}

test "sparse compositional graph retains failures reached only after another iteration" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = false });
    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    try std.testing.expect(!try body.sameEffect(allocator, &twice));
    var three_times = try twice.then(allocator, &body);
    defer three_times.deinit(allocator);
    try std.testing.expect(try twice.sameEffect(allocator, &three_times));

    var empty: Block = .{};
    var identity = try AliasEffect.publish(allocator, &empty, &ports);
    defer identity.deinit(allocator);
    try std.testing.expect(!try AliasEffect.coversIterations(allocator, &.{&body}, &.{ &identity, &body }));
    try std.testing.expect(try AliasEffect.coversIterations(allocator, &.{&body}, &.{ &identity, &body, &twice }));

    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
        var output: [2]bool = undefined;
        try std.testing.expectEqual(null, body.apply(&mapping, &.{ true, true }, &output));
        const expected: ?DiagnosticId = if (mapping[1] == 0) @enumFromInt(0) else null;
        try std.testing.expectEqual(expected, twice.apply(&mapping, &.{ true, true }, &output));
        if (expected == null) try std.testing.expectEqual([2]bool{ true, false }, output);
        try std.testing.expectEqual(expected, three_times.apply(&mapping, &.{ true, true }, &output));
        if (expected == null) try std.testing.expectEqual([2]bool{ true, false }, output);
    }
}

test "sparse compositional graph distinguishes periodic powers from stabilization" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .authority };
    const temporary: Property = .{ .region = 3, .kind = .observation };
    const ports = [_]Property{ a, b, temporary };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emitFrom(allocator, temporary, a, .copy);
    try block.emitFrom(allocator, a, b, .copy);
    try block.emitFrom(allocator, b, temporary, .copy);
    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    var three_times = try twice.then(allocator, &body);
    defer three_times.deinit(allocator);
    try std.testing.expect(!try body.sameEffect(allocator, &twice));
    try std.testing.expect(try body.sameEffect(allocator, &three_times));
    var empty: Block = .{};
    var identity = try AliasEffect.publish(allocator, &empty, &ports);
    defer identity.deinit(allocator);
    try std.testing.expect(!try AliasEffect.coversIterations(allocator, &.{&body}, &.{ &identity, &body }));
    try std.testing.expect(try AliasEffect.coversIterations(allocator, &.{&body}, &.{ &identity, &body, &twice }));

    var inferred = try AliasEffect.closeIterations(allocator, &ports, &.{&body});
    defer inferred.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), inferred.effects.items.len);
    var output: [3]bool = undefined;
    try std.testing.expectEqual(null, twice.apply(&.{ 0, 1, 2 }, &.{ true, false, false }, &output));
    try std.testing.expectEqual([3]bool{ true, false, false }, output);
    try std.testing.expectEqual(null, three_times.apply(&.{ 0, 1, 2 }, &.{ true, false, false }, &output));
    try std.testing.expectEqual([3]bool{ false, true, true }, output);
}

test "sparse compositional graph closure covers interactions between loop arms" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: Block = .{};
    defer block.deinit(allocator);
    var identity = try AliasEffect.publish(allocator, &block, &.{port});
    defer identity.deinit(allocator);
    try block.emit(allocator, port, .{ .set = false });
    var clear = try AliasEffect.publish(allocator, &block, &.{port});
    defer clear.deinit(allocator);

    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, port, .{ .require = true });
    reader.operations.items[0].diagnostic = @enumFromInt(17);
    var read = try AliasEffect.publish(allocator, &reader, &.{port});
    defer read.deinit(allocator);

    try std.testing.expect(try AliasEffect.coversIterations(allocator, &.{&clear}, &.{ &identity, &clear }));
    try std.testing.expect(try AliasEffect.coversIterations(allocator, &.{&read}, &.{ &identity, &read }));
    const arms = [_]*const AliasEffect{ &clear, &read };
    try std.testing.expect(!try AliasEffect.coversIterations(allocator, &arms, &.{ &identity, &clear, &read }));

    var read_clear = try read.then(allocator, &clear);
    defer read_clear.deinit(allocator);
    var clear_read = try clear.then(allocator, &read);
    defer clear_read.deinit(allocator);
    var read_clear_read = try read_clear.then(allocator, &read);
    defer read_clear_read.deinit(allocator);
    try std.testing.expect(try clear_read.sameEffect(allocator, &read_clear_read));
    try std.testing.expectEqual(@as(usize, 2), read_clear_read.nodes.items.len);
    const closure = [_]*const AliasEffect{ &identity, &clear, &read, &read_clear, &clear_read };
    try std.testing.expect(try AliasEffect.coversIterations(allocator, &arms, &closure));

    var output: [1]bool = undefined;
    try std.testing.expectEqual(null, read_clear.apply(&.{0}, &.{true}, &output));
    try std.testing.expectEqual([1]bool{false}, output);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), clear_read.apply(&.{0}, &.{true}, &output));
}

// Exhaustive reference key for small Boolean interfaces. Enumerate
// concrete region assignments and consistent values for each kind.
fn aliasEffectOracleKey(comptime width: usize, effect: *const AliasEffect) [std.math.pow(usize, width, width) * (@as(usize, 1) << width)]u64 {
    comptime std.debug.assert(width > 0 and width < 32);
    std.debug.assert(effect.ports.len == width);
    var key: [std.math.pow(usize, width, width) * (@as(usize, 1) << width)]u64 = undefined;
    for (0..std.math.pow(usize, width, width)) |assignment| {
        var mapping: [width]u32 = undefined;
        var digits = assignment;
        for (&mapping) |*region| {
            region.* = @intCast(digits % width);
            digits /= width;
        }
        for (0..(@as(usize, 1) << width)) |bits| {
            var input: [width]bool = undefined;
            for (&input, 0..) |*value, port| {
                var representative = port;
                for (0..port) |previous| {
                    if (mapping[previous] == mapping[port] and effect.ports[previous].kind == effect.ports[port].kind) {
                        representative = previous;
                        break;
                    }
                }
                value.* = bits & (@as(usize, 1) << @intCast(representative)) != 0;
            }
            var output: [width]bool = undefined;
            const outcome: u64 = if (effect.apply(&mapping, &input, &output)) |diagnostic|
                (@as(u64, 1) << 32) | @intFromEnum(diagnostic)
            else pack: {
                var packed_output: u64 = 0;
                for (output, 0..) |value, port|
                    packed_output |= @as(u64, @intFromBool(value)) << @intCast(port);
                break :pack packed_output;
            };
            key[assignment * (@as(usize, 1) << width) + bits] = outcome;
        }
    }
    return key;
}

test "sparse compositional graph infers a finite semantic closure for small interfaces" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var block: Block = .{};
    defer block.deinit(allocator);
    var effects: std.ArrayList(AliasEffect) = .empty;
    defer {
        for (effects.items) |*effect| effect.deinit(allocator);
        effects.deinit(allocator);
    }
    try effects.ensureUnusedCapacity(allocator, 1);
    effects.appendAssumeCapacity(try AliasEffect.publish(allocator, &block, &.{port}));

    try block.emit(allocator, port, .{ .set = false });
    var clear = try AliasEffect.publish(allocator, &block, &.{port});
    defer clear.deinit(allocator);

    var reader: Block = .{};
    defer reader.deinit(allocator);
    try reader.emit(allocator, port, .{ .require = true });
    reader.operations.items[0].diagnostic = @enumFromInt(17);
    var read = try AliasEffect.publish(allocator, &reader, &.{port});
    defer read.deinit(allocator);

    var seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty;
    defer seen.deinit(allocator);
    try seen.put(allocator, aliasEffectOracleKey(1, &effects.items[0]), {});
    var head: usize = 0;
    while (head < effects.items.len) : (head += 1) {
        for ([_]*const AliasEffect{ &clear, &read }) |arm| {
            try effects.ensureUnusedCapacity(allocator, 1);
            var next = try effects.items[head].then(allocator, arm);
            errdefer next.deinit(allocator);
            const entry = try seen.getOrPut(allocator, aliasEffectOracleKey(1, &next));
            if (entry.found_existing) {
                next.deinit(allocator);
            } else {
                effects.appendAssumeCapacity(next);
            }
        }
    }
    // A check followed by a clear and another check always fails
    // with the same diagnostic as clearing and then checking.
    var symbolic = try AliasEffect.closeIterations(allocator, &.{port}, &.{ &clear, &read });
    defer symbolic.deinit(allocator);
    try std.testing.expectEqual(seen.count(), symbolic.effects.items.len);
    for (symbolic.effects.items) |*effect|
        try std.testing.expect(seen.contains(aliasEffectOracleKey(1, effect)));

    try std.testing.expectEqual(@as(usize, 5), effects.items.len);
    try std.testing.expect(seen.contains(.{ 0, 0 }));
    const failure: u64 = (@as(u64, 1) << 32) | 17;
    try std.testing.expect(seen.contains(.{ failure, failure }));
}

test "sparse compositional graph reuses term hashes across shared publications" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ a, b };
    var tracked = std.testing.FailingAllocator.init(allocator, .{});
    const gpa = tracked.allocator();
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .set = true });
    {
        var prefix = try AliasEffect.publish(gpa, &block, &ports);
        defer prefix.deinit(gpa);
        var check: Block = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, b, .{ .require = true });
        var suffix = try AliasEffect.publish(allocator, &check, &ports);
        defer suffix.deinit(allocator);
        var result = try prefix.then(allocator, &suffix);
        defer result.deinit(allocator);

        _ = try prefix.rootHash();
        const allocated = tracked.allocated_bytes;
        _ = try result.rootHash();
        try std.testing.expectEqual(allocated, tracked.allocated_bytes);
        try std.testing.expectEqual((try prefix.termHashes()).ptr, (try result.termHashes()).ptr);
    }
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
}

test "sparse compositional graph closure measures the cost of framed ports" {
    const allocator = std.testing.allocator;
    var ports: [1025]Property = undefined;
    ports[0] = .{ .region = 0, .kind = .authority };
    for (ports[1..], 1..) |*port, index|
        port.* = .{ .region = @intCast(index), .kind = .occupancy };

    var clear_block: Block = .{};
    defer clear_block.deinit(allocator);
    try clear_block.emit(allocator, ports[0], .{ .set = false });
    var read_block: Block = .{};
    defer read_block.deinit(allocator);
    try read_block.emit(allocator, ports[0], .{ .require = true });

    const blocks = [_]*const Block{ &clear_block, &read_block };
    const projected = try AliasEffect.projectLoopPorts(allocator, &ports, &blocks);
    defer allocator.free(projected);
    try std.testing.expectEqualSlices(Property, ports[0..1], projected);

    // An unmentioned authority port may alias the write and cannot be framed.
    ports[1].kind = .authority;
    const may_alias = try AliasEffect.projectLoopPorts(allocator, &ports, &blocks);
    defer allocator.free(may_alias);
    try std.testing.expectEqualSlices(Property, ports[0..2], may_alias);
    ports[1].kind = .occupancy;

    var traffic: [2]usize = undefined;
    var retained: [2]usize = undefined;
    for ([_]usize{ 1, ports.len }, &traffic, &retained) |width, *allocated, *live| {
        var clear = try AliasEffect.publish(allocator, &clear_block, ports[0..width]);
        defer clear.deinit(allocator);
        var read = try AliasEffect.publish(allocator, &read_block, ports[0..width]);
        defer read.deinit(allocator);
        var tracking = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracking.allocator();
        {
            var closure = try AliasEffect.closeIterations(gpa, ports[0..width], &.{ &clear, &read });
            defer closure.deinit(gpa);
            try std.testing.expectEqual(@as(usize, 5), closure.effects.items.len);
            allocated.* = tracking.allocated_bytes;
            live.* = tracking.allocated_bytes - tracking.freed_bytes;
        }
        try std.testing.expectEqual(tracking.allocated_bytes, tracking.freed_bytes);
    }
    var projected_alloc = std.testing.FailingAllocator.init(allocator, .{});
    const projected_gpa = projected_alloc.allocator();
    var clear = try AliasEffect.publish(allocator, &clear_block, projected);
    defer clear.deinit(allocator);
    var read = try AliasEffect.publish(allocator, &read_block, projected);
    defer read.deinit(allocator);
    var closure = try AliasEffect.closeIterations(projected_gpa, projected, &.{ &clear, &read });
    defer closure.deinit(projected_gpa);
    try std.testing.expectEqual(@as(usize, 5), closure.effects.items.len);
    try std.testing.expectEqual(traffic[0], projected_alloc.allocated_bytes);
    try std.testing.expectEqual(retained[0], projected_alloc.allocated_bytes - projected_alloc.freed_bytes);

    for (traffic, retained) |allocated, live|
        try std.testing.expect(live <= allocated);
}

test "sparse compositional graph projected block closure agrees with the full interface" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .occupancy };
    const b: Property = .{ .region = 2, .kind = .occupancy };
    const framed: Property = .{ .region = 3, .kind = .authority };
    const ports = [_]Property{ a, framed, b };

    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, a, .{ .require = true });
    try block.emit(allocator, b, .{ .set = false });
    var arm = try AliasEffect.publish(allocator, &block, &ports);
    defer arm.deinit(allocator);
    var full = try AliasEffect.closeIterations(allocator, &ports, &.{&arm});
    defer full.deinit(allocator);
    var projected = try AliasEffect.closeBlocks(allocator, &ports, &.{&block});
    defer projected.deinit(allocator);

    try std.testing.expectEqual(full.effects.items.len, projected.effects.items.len);
    for (full.effects.items, projected.effects.items) |*dense, *sparse| {
        try std.testing.expectEqualSlices(Property, &.{ a, b }, sparse.ports);
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 } }) |mapping| {
            for (0..8) |bits| {
                const values = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
                const framed_value = bits & 4 != 0;
                const input = [2]bool{ values[mapping[0]], values[mapping[1]] };
                var dense_output: [3]bool = undefined;
                var sparse_output: [2]bool = undefined;
                const expected = dense.apply(
                    &.{ mapping[0], 0, mapping[1] },
                    &.{ input[0], framed_value, input[1] },
                    &dense_output,
                );
                try std.testing.expectEqual(expected, sparse.apply(&mapping, &input, &sparse_output));
                if (expected == null)
                    try std.testing.expectEqual(dense_output, [3]bool{ sparse_output[0], framed_value, sparse_output[1] });
            }
        }
    }
}

test "sparse compositional graph scopes fresh leaves by composition operand" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ generation, snapshot };
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var save: Block = .{};
    defer save.deinit(allocator);
    try save.emitFrom(allocator, snapshot, generation, .copy);
    var fresh = try AliasEffect.publish(allocator, &renew, &ports);
    defer fresh.deinit(allocator);
    var capture = try AliasEffect.publish(allocator, &save, &ports);
    defer capture.deinit(allocator);
    var captured = try fresh.then(allocator, &capture);
    defer captured.deinit(allocator);
    var replaced = try captured.then(allocator, &fresh);
    defer replaced.deinit(allocator);

    const distinct = [2]u32{ 0, 1 };
    const aliased = [2]u32{ 0, 0 };
    try std.testing.expectEqualDeep(
        captured.resolveLeaf(captured.outputs.items[0], &distinct),
        captured.resolveLeaf(captured.outputs.items[1], &distinct),
    );
    try std.testing.expect(replaced.resolveLeaf(replaced.outputs.items[0], &distinct).fresh !=
        replaced.resolveLeaf(replaced.outputs.items[1], &distinct).fresh);
    try std.testing.expectEqualDeep(
        replaced.resolveLeaf(replaced.outputs.items[0], &aliased),
        replaced.resolveLeaf(replaced.outputs.items[1], &aliased),
    );
}

test "sparse compositional graph reduces definite generation comparisons" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ generation, snapshot };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emitOperands(allocator, generation, generation, snapshot, .require_same);
    var check = try AliasEffect.publish(allocator, &block, &ports);
    defer check.deinit(allocator);
    try std.testing.expect(check.checks.items[0].other != null);
    try block.emit(allocator, generation, .fresh);
    try block.emitFrom(allocator, snapshot, generation, .copy);
    var capture = try AliasEffect.publish(allocator, &block, &ports);
    defer capture.deinit(allocator);
    var valid = try capture.then(allocator, &check);
    defer valid.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), valid.checks.items.len);
    try std.testing.expect(valid.checks.items[0].other != null);

    // Independent fresh writes cannot be simplified before aliasing
    // is resolved: the second write may also replace the first.
    var renew: Block = .{};
    defer renew.deinit(allocator);
    try renew.emit(allocator, generation, .fresh);
    var fresh = try AliasEffect.publish(allocator, &renew, &ports);
    defer fresh.deinit(allocator);
    var renewed = try valid.then(allocator, &fresh);
    defer renewed.deinit(allocator);
    var residual = try renewed.then(allocator, &check);
    defer residual.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), residual.checks.items.len);
    var builder: AliasEffect.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.unreferenced.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const first_name = try builder.fresh(allocator);
    const second_name = try builder.fresh(allocator);
    try std.testing.expect(!try builder.recordCheck(allocator, .{
        .operand = first_name,
        .other = second_name,
        .expected = true,
        .origin = @enumFromInt(17),
    }));
    _ = try builder.seal(allocator);
    try std.testing.expectEqual(@as(usize, 2), builder.effect.nodes.items.len);
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(17)), builder.effect.apply(&.{}, &.{}, &.{}));

    const last = residual.checks.items[1];
    try std.testing.expect(last.other == null);
    try std.testing.expect(residual.evaluate(last.operand, &.{ 0, 0 }, &.{ false, false }));
    try std.testing.expect(!residual.evaluate(last.operand, &.{ 0, 1 }, &.{ false, false }));
}

test "sparse compositional graph evaluates mixed diagnostics in temporal order" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 1, .kind = .occupancy };
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ occupancy, generation, snapshot };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, occupancy, .{ .require = true });
    try block.emit(allocator, generation, .fresh);
    try block.emitOperands(allocator, generation, generation, snapshot, .require_same);
    var effect = try AliasEffect.publish(allocator, &block, &ports);
    defer effect.deinit(allocator);

    const previous: AliasEffect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    var input = [3]AliasEffect.Value{ .{ .boolean = false }, previous, previous };
    var output: [3]AliasEffect.Value = undefined;
    const distinct = [3]u32{ 0, 0, 1 };
    const aliased = [3]u32{ 0, 0, 0 };
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), effect.applyValues(&distinct, &input, &output, 1));
    input[0] = .{ .boolean = true };
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(2)), effect.applyValues(&distinct, &input, &output, 1));
    try std.testing.expectEqual(null, effect.applyValues(&aliased, &input, &output, 1));
    try std.testing.expect(output[0].boolean);
    try std.testing.expectEqualDeep(output[1], output[2]);
    try std.testing.expectEqual(@as(u64, 1), output[1].generation.invocation);
}

test "sparse compositional graph compares fresh names by a single bijection" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var first = try AliasEffect.publish(allocator, &block, &.{generation});
    defer first.deinit(allocator);
    try block.emit(allocator, generation, .fresh);
    var second = try AliasEffect.publish(allocator, &block, &.{generation});
    defer second.deinit(allocator);
    try std.testing.expect(first.nodes.items[2].fresh != second.nodes.items[2].fresh);
    try std.testing.expectEqual(try first.rootHash(), try second.rootHash());
    try std.testing.expect(try first.sameEffect(allocator, &second));

    // The first root is shared physically, but still fixes the
    // mapping of its fresh name for the second root.
    const nodes = [_]AliasEffect.Node{
        .{ .constant = false }, .{ .constant = true }, .{ .fresh = 0 }, .{ .fresh = 1 },
    };
    var shared_roots = [_]AliasEffect.Id{ @enumFromInt(2), @enumFromInt(2) };
    var distinct_roots = [_]AliasEffect.Id{ @enumFromInt(2), @enumFromInt(3) };
    var pool = nodes;
    const ports = [_]Property{ generation, .{ .region = 2, .kind = .generation } };
    const shared: AliasEffect = .{
        .ports = &ports,
        .nodes = .fromOwnedSlice(&pool),
        .outputs = .fromOwnedSlice(&shared_roots),
        .boolean_interface = false,
    };
    var distinct = shared;
    distinct.outputs = .fromOwnedSlice(&distinct_roots);
    try std.testing.expect(!try shared.sameEffect(allocator, &distinct));
    try std.testing.expect(!try distinct.sameEffect(allocator, &shared));
}

test "sparse compositional graph closes mixed effects with bounded fresh names" {
    const allocator = std.testing.allocator;
    const occupancy: Property = .{ .region = 1, .kind = .occupancy };
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const ports = [_]Property{ occupancy, generation, snapshot };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, occupancy, .{ .require = true });
    try block.emit(allocator, generation, .fresh);
    try block.emitOperands(allocator, generation, generation, snapshot, .require_same);
    var closure = try AliasEffect.closeBlocks(allocator, &ports, &.{&block});
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), closure.effects.items.len);
    const repeated = &closure.effects.items[1];

    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    const entry_generation: AliasEffect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0, 0, 1 } }) |mapping| {
        for ([_]bool{ false, true }) |occupied| {
            const input = [3]AliasEffect.Value{ .{ .boolean = occupied }, entry_generation, entry_generation };
            var output: [3]AliasEffect.Value = undefined;
            var expected: ?DiagnosticId = null;
            var current = input;
            for (1..5) |invocation| {
                var next: [3]AliasEffect.Value = undefined;
                expected = body.applyValues(&mapping, &current, &next, invocation);
                if (expected != null) break;
                current = next;
            }
            try std.testing.expectEqual(expected, repeated.applyValues(&mapping, &input, &output, 4));
            if (expected == null) try std.testing.expectEqualDeep(current, output);
        }
    }

    var unchecked: Block = .{};
    defer unchecked.deinit(allocator);
    try unchecked.emitOperands(allocator, generation, generation, snapshot, .require_same);
    var entry_closure = try AliasEffect.closeBlocks(allocator, &ports, &.{&unchecked});
    defer entry_closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), entry_closure.effects.items.len);
    const entry_check = &entry_closure.effects.items[1];
    try std.testing.expectEqual(@as(usize, 1), entry_check.checks.items.len);
    const different: AliasEffect.Value = .{ .generation = .{ .invocation = 0, .name = 1 } };
    var output: [2]AliasEffect.Value = undefined;
    try std.testing.expectEqual(@as(?DiagnosticId, @enumFromInt(0)), entry_check.applyValues(
        &.{ 0, 1 },
        &[_]AliasEffect.Value{ entry_generation, different },
        &output,
        1,
    ));
    try std.testing.expectEqual(null, entry_check.applyValues(
        &.{ 0, 1 },
        &[_]AliasEffect.Value{ entry_generation, entry_generation },
        &output,
        1,
    ));
}

test "sparse compositional graph reduces nested generation comparisons with consistent aliasing" {
    const allocator = std.testing.allocator;
    const generation: Property = .{ .region = 1, .kind = .generation };
    const snapshot: Property = .{ .region = 2, .kind = .generation };
    const other: Property = .{ .region = 3, .kind = .generation };
    const ports = [_]Property{ generation, snapshot, other };
    for ([_]usize{ 0, 2 }) |compared| {
        var block: Block = .{};
        defer block.deinit(allocator);
        try block.emit(allocator, other, .fresh);
        try block.emit(allocator, generation, .fresh);
        try block.emitOperands(allocator, ports[compared], ports[compared], snapshot, .require_same);
        var effect = try AliasEffect.publish(allocator, &block, &ports);
        defer effect.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), effect.checks.items.len);
        try std.testing.expect(effect.checks.items[0].other == null);
        const original: AliasEffect.Value = .{ .generation = .{ .invocation = 0, .name = 0 } };
        const input = [_]AliasEffect.Value{original} ** 3;
        const partitions = [_][3]u32{
            .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
        };
        for (partitions) |mapping| {
            var storage = input;
            storage[mapping[2]] = .{ .generation = .{ .invocation = 1, .name = 0 } };
            storage[mapping[0]] = .{ .generation = .{ .invocation = 1, .name = 1 } };
            const expected: ?DiagnosticId = if (std.meta.eql(storage[mapping[compared]], storage[mapping[1]]))
                null
            else
                @enumFromInt(2);
            var output: [3]AliasEffect.Value = undefined;
            try std.testing.expectEqual(expected, effect.applyValues(&mapping, &input, &output, 1));
        }
    }
}

test "sparse compositional graph closes residual checks modulo local fresh names" {
    const allocator = std.testing.allocator;
    const a: Property = .{ .region = 1, .kind = .generation };
    const b: Property = .{ .region = 2, .kind = .generation };
    const renewed: Property = .{ .region = 3, .kind = .generation };
    const ports = [_]Property{ a, b, renewed };
    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, renewed, .fresh);
    try block.emitOperands(allocator, a, a, b, .require_same);
    var body = try AliasEffect.publish(allocator, &block, &ports);
    defer body.deinit(allocator);
    try std.testing.expect(body.checks.items[0].other != null);
    var twice = try body.then(allocator, &body);
    defer twice.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), twice.checks.items.len);
    var closure = try AliasEffect.closeIterations(allocator, &ports, &.{&body});
    defer closure.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), closure.effects.items.len);
    try std.testing.expect(try twice.sameEffect(allocator, &closure.effects.items[2]));
    const partitions = [_][3]u32{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    for (partitions) |mapping| {
        for (0..8) |bits| {
            var storage: [3]AliasEffect.Value = undefined;
            for (&storage, 0..) |*cell, index|
                cell.* = .{ .generation = .{ .invocation = 0, .name = (bits >> @intCast(index)) & 1 } };
            const input = [3]AliasEffect.Value{ storage[mapping[0]], storage[mapping[1]], storage[mapping[2]] };
            var expected: ?DiagnosticId = null;
            for (1..5) |iteration| {
                storage[mapping[2]] = .{ .generation = .{ .invocation = iteration, .name = 0 } };
                if (!std.meta.eql(storage[mapping[0]], storage[mapping[1]])) {
                    expected = @enumFromInt(1);
                    break;
                }
            }
            var output: [3]AliasEffect.Value = undefined;
            try std.testing.expectEqual(expected, twice.applyValues(&mapping, &input, &output, 4));
            if (expected == null) {
                for (0..3) |left| for (0..left) |right| {
                    try std.testing.expectEqual(
                        std.meta.eql(storage[mapping[left]], storage[mapping[right]]),
                        std.meta.eql(output[left], output[right]),
                    );
                };
            }
        }
    }
}

test "sparse compositional graph indexes distinct generation obligations" {
    const allocator = std.testing.allocator;
    var builder: AliasEffect.Builder = .{};
    defer builder.effect.deinit(allocator);
    defer builder.interned.deinit(allocator);
    defer builder.unreferenced.deinit(allocator);
    defer builder.checked_generations.deinit(allocator);
    defer builder.check_hashes.deinit(allocator);
    try builder.effect.nodes.appendSlice(allocator, &.{ .{ .constant = false }, .{ .constant = true } });
    const first = try builder.intern(allocator, .{ .input = 0 });
    for (1..1025) |port| {
        const second = try builder.intern(allocator, .{ .input = @intCast(port) });
        try std.testing.expect(try builder.recordCheck(allocator, .{
            .operand = first,
            .other = second,
            .expected = true,
            .origin = @enumFromInt(port),
        }));
    }
    try std.testing.expectEqual(@as(usize, 1024), builder.effect.checks.items.len);
    try std.testing.expectEqual(@as(usize, 0), builder.generation_comparisons);

    const other = builder.effect.checks.items[0].other.?;
    try std.testing.expect(try builder.recordCheck(allocator, .{
        .operand = other,
        .other = first,
        .expected = true,
        .origin = @enumFromInt(0),
    }));
    try std.testing.expectEqual(@as(usize, 1024), builder.effect.checks.items.len);
    try std.testing.expectEqual(@as(usize, 1), builder.generation_comparisons);
}

test "sparse compositional graph composes guarded control with ordered diagnostics" {
    const allocator = std.testing.allocator;
    const decision: Property = .{ .region = 1, .kind = .occupancy };
    const resource: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ decision, resource };

    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, decision, .{ .require = true });
    try block.emit(allocator, resource, .{ .require = true });
    try block.emit(allocator, resource, .{ .set = false });
    var arm = try AliasEffect.publishBlock(allocator, &block, &ports, 0);
    defer arm.deinit(allocator);

    var output: [2]bool = undefined;
    const mapping = [2]u32{ 0, 1 };
    try std.testing.expectEqualDeep(AliasEffect.Outcome.disabled, arm.execute(&mapping, &[_]bool{ false, false }, &output, 0));
    try std.testing.expectEqualDeep(AliasEffect.Outcome{ .failure = @enumFromInt(1) }, arm.execute(&mapping, &[_]bool{ true, false }, &output, 0));
    try std.testing.expectEqualDeep(AliasEffect.Outcome.normal, arm.execute(&mapping, &[_]bool{ true, true }, &output, 0));

    var twice = try arm.then(allocator, &arm);
    defer twice.deinit(allocator);
    try std.testing.expectEqualDeep(AliasEffect.Outcome.disabled, twice.execute(&.{ 0, 0 }, &[_]bool{ true, true }, &output, 0));
    try std.testing.expectEqualDeep(AliasEffect.Outcome{ .failure = @enumFromInt(1) }, twice.execute(&mapping, &[_]bool{ true, true }, &output, 0));
}

test "sparse compositional graph composes a guarded loop closure with its exit" {
    const allocator = std.testing.allocator;
    const condition: Property = .{ .region = 1, .kind = .authority };
    const resource: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ condition, resource };

    var block: Block = .{};
    defer block.deinit(allocator);
    try block.emit(allocator, condition, .{ .require = true });
    try block.emit(allocator, resource, .{ .require = true });
    try block.emit(allocator, condition, .{ .set = false });
    var body = try AliasEffect.publishBlock(allocator, &block, &ports, 0);
    defer body.deinit(allocator);

    var exit_block: Block = .{};
    defer exit_block.deinit(allocator);
    try exit_block.emit(allocator, condition, .{ .require = false });
    var exit = try AliasEffect.publishBlock(allocator, &exit_block, &ports, 0);
    defer exit.deinit(allocator);

    var closure = try AliasEffect.closeIterations(allocator, &ports, &.{&body});
    defer closure.deinit(allocator);
    var loop = try closure.then(allocator, &.{&exit});
    defer loop.deinit(allocator);

    for (0..4) |bits| {
        const input = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
        const should_fail = input[0] and !input[1];
        var normal = false;
        var failure = false;
        for (loop.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 1 }, &input, &output, 0)) {
                .disabled => {},
                .normal => {
                    normal = true;
                    try std.testing.expectEqual([2]bool{ false, input[1] }, output);
                },
                .failure => |origin| {
                    failure = true;
                    try std.testing.expectEqual(@as(DiagnosticId, @enumFromInt(1)), origin);
                },
            }
        }
        try std.testing.expectEqual(should_fail, failure);
        try std.testing.expectEqual(!should_fail, normal);
    }
}

test "sparse compositional graph composes correlated control alternatives" {
    const allocator = std.testing.allocator;
    const condition: Property = .{ .region = 1, .kind = .authority };
    const stored: Property = .{ .region = 2, .kind = .occupancy };
    const ports = [_]Property{ condition, stored };

    var branches: [2]AliasEffect = undefined;
    var initialized: usize = 0;
    defer for (branches[0..initialized]) |*branch| branch.deinit(allocator);
    var successors: [2]AliasEffect = undefined;
    var initialized_successors: usize = 0;
    defer for (successors[0..initialized_successors]) |*successor| successor.deinit(allocator);
    for ([_]bool{ false, true }, &branches, &successors) |value, *branch, *successor| {
        var write: Block = .{};
        defer write.deinit(allocator);
        try write.emit(allocator, condition, .{ .require = value });
        try write.emit(allocator, stored, .{ .set = value });
        branch.* = try AliasEffect.publishBlock(allocator, &write, &ports, 0);
        initialized += 1;

        var check: Block = .{};
        defer check.deinit(allocator);
        try check.emit(allocator, stored, .{ .require = value });
        try check.emit(allocator, condition, .{ .require = value });
        successor.* = try AliasEffect.publishBlock(allocator, &check, &ports, 0);
        initialized_successors += 1;
    }
    const choice: AliasEffect.Closure = .{ .effects = .fromOwnedSlice(&branches) };
    var result = try choice.then(allocator, &.{ &successors[0], &successors[1] });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), result.effects.items.len);
    for (0..4) |bits| {
        const input = [2]bool{ bits & 1 != 0, bits & 2 != 0 };
        var outcomes: usize = 0;
        for (result.effects.items) |*effect| {
            var output: [2]bool = undefined;
            switch (effect.execute(&.{ 0, 1 }, &input, &output, 0)) {
                .disabled => {},
                .normal => {
                    outcomes += 1;
                    try std.testing.expectEqual([2]bool{ input[0], input[0] }, output);
                },
                .failure => return error.UnexpectedDiagnostic,
            }
        }
        try std.testing.expectEqual(@as(usize, 1), outcomes);
    }
}

test "sparse compositional graph skips contradicted successor guards without losing failures" {
    const allocator = std.testing.allocator;
    const port: Property = .{ .region = 1, .kind = .occupancy };
    var write: Block = .{};
    defer write.deinit(allocator);
    try write.emit(allocator, port, .{ .set = false });
    var clear = try AliasEffect.publish(allocator, &write, &.{port});
    defer clear.deinit(allocator);
    var test_guard: Block = .{};
    defer test_guard.deinit(allocator);
    try test_guard.emit(allocator, port, .{ .require = true });
    var guard = try AliasEffect.publishBlock(allocator, &test_guard, &.{port}, 0);
    defer guard.deinit(allocator);

    var no_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var alternatives = [_]AliasEffect{clear};
    const choice: AliasEffect.Closure = .{ .effects = .fromOwnedSlice(&alternatives) };
    var excluded = try choice.then(no_alloc.allocator(), &.{&guard});
    defer excluded.deinit(no_alloc.allocator());
    try std.testing.expectEqual(@as(usize, 0), excluded.effects.items.len);

    var checked: Block = .{};
    defer checked.deinit(allocator);
    try checked.emit(allocator, port, .{ .require = true });
    try checked.emit(allocator, port, .{ .set = false });
    var check_then_clear = try AliasEffect.publish(allocator, &checked, &.{port});
    defer check_then_clear.deinit(allocator);
    alternatives[0] = check_then_clear;
    var reachable = try choice.then(allocator, &.{&guard});
    defer reachable.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), reachable.effects.items.len);
    var output: [1]bool = undefined;
    try std.testing.expectEqualDeep(AliasEffect.Outcome{ .failure = @enumFromInt(0) }, reachable.effects.items[0].execute(
        &.{0},
        &[_]bool{false},
        &output,
        0,
    ));
    try std.testing.expectEqualDeep(AliasEffect.Outcome.disabled, reachable.effects.items[0].execute(
        &.{0},
        &[_]bool{true},
        &output,
        0,
    ));
    var no_successor = try choice.then(allocator, &.{});
    defer no_successor.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), no_successor.effects.items.len);
    try std.testing.expect(try reachable.effects.items[0].sameEffect(allocator, &no_successor.effects.items[0]));
}

test "sparse compositional graph reuses reduced effects in a repeated relocation call graph" {
    const allocator = std.testing.allocator;
    const formals = [_]@import("../global/graph.zig").GlobalBindingId{ @enumFromInt(0), @enumFromInt(1) };
    const binding = [_]relocation.Region{ @enumFromInt(0), @enumFromInt(1) };
    var summaries = [_]relocation.RelocationSummary{.{ .formals = &formals }} ** 13;
    defer for (&summaries) |*summary| summary.operations.deinit(allocator);
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = binding } });
    try summaries[0].operations.append(allocator, .{ .move = .{ .regions = .{ binding[1], binding[0] } } });
    for (1..summaries.len) |index| {
        for (0..2) |site| try summaries[index].operations.append(allocator, .{
            .call = .{
                .summary = &summaries[index - 1],
                .mapping = &binding,
                .site = @enumFromInt(index * 2 + site),
            },
        });
    }
    var retained: [4]usize = undefined;
    for ([_]usize{ 0, 1, 6, 12 }, &retained) |depth, *bytes| {
        var tracker = std.testing.FailingAllocator.init(allocator, .{});
        const gpa = tracker.allocator();
        {
            var reduced = try ReducedRelocations.init(gpa, &summaries[depth]);
            defer reduced.deinit(gpa);
            try std.testing.expect(tracker.allocations < 400);
            bytes.* = tracker.allocated_bytes - tracker.freed_bytes;
            var occupancy = [2]bool{ true, false };
            var observations = [2]bool{ true, true };
            try std.testing.expect(try reduced.evaluate(allocator, &occupancy, &.{ true, true }, &observations));
            try std.testing.expectEqual([2]bool{ true, false }, occupancy);
            try std.testing.expectEqual([2]bool{ false, false }, observations);
        }
        try std.testing.expectEqual(tracker.allocated_bytes, tracker.freed_bytes);
    }
    try std.testing.expect(retained[0] <= retained[1]);
    try std.testing.expectEqual(retained[1], retained[2]);
    try std.testing.expectEqual(retained[1], retained[3]);
}
