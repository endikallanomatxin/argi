//! Type-derived classification shared by safety frames and transformers.
const std = @import("std");
const graph = @import("../global/graph.zig");
const types = @import("../global/types.zig");
const c_abi = @import("../global/c_abi.zig");

const Projection = @import("place.zig").Projection;

/// Resolve one projection. A variant selects its payload type without
/// proving it active. Array projections describe element type only.
pub fn projectedType(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, projection: Projection) ?graph.GlobalTypeId {
    const shape = describe(semantic, ty);
    return switch (projection) {
        .field => |index| if (shape == .record and index < shape.record.len)
            semantic.fields.items[shape.record.start + index].ty
        else
            null,
        .variant => |index| if (shape == .choice and index < shape.choice.len)
            semantic.variants.items[shape.choice.start + index].payload_type
        else
            null,
        .static_index, .dynamic_index => if (shape == .array) shape.array else null,
        .dereference => if (shape == .reference) shape.reference.child else null,
    };
}

/// A shallow view of the semantic type. Children are graph identities,
/// so consumers expand only the fields or alternatives they need.
pub const Shape = union(enum) {
    scalar: @FieldType(graph.GlobalType, "builtin"),
    reference: @FieldType(graph.GlobalType, "pointer"),
    record: graph.FieldRange,
    choice: graph.VariantRange,
    array: graph.GlobalTypeId,
    virtual: graph.GlobalTypeId,
    unresolved_payload: graph.GlobalTypeId,
    opaque_value,

    /// The semantic graph constructs the unit value with an empty literal.
    /// This does not make arbitrary zero-sized values interchangeable.
    pub fn literalFields(self: Shape) ?graph.FieldRange {
        return switch (self) {
            .record => |fields| fields,
            .scalar => |builtin| if (builtin == .Void) .{ .start = 0, .len = 0 } else null,
            else => null,
        };
    }
};

pub fn describe(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) Shape {
    const representation = types.representationType(semantic, ty) orelse return .opaque_value;
    return switch (semantic.semanticType(representation)) {
        .pointer => |reference| .{ .reference = reference },
        .virtual => |contract| .{ .virtual = contract },
        .builtin => |builtin| .{ .scalar = builtin },
        .array => |array| .{ .array = array.element },
        .nullable => |child| .{ .unresolved_payload = child },
        .inferred_errable => |errable| .{ .unresolved_payload = errable.child },
        .structural => |record| .{ .record = record.fields },
        .structural_choice => |choice| .{ .choice = choice.variants },
        .inferred_choice => |choice| .{ .choice = choice.variants },
        .nominal => |declaration| blk: {
            const definition = semantic.typeDefinition(declaration);
            if (definition.struct_fields) |fields| break :blk .{ .record = fields };
            if (definition.choice_variants) |variants| break :blk .{ .choice = variants };
            break :blk .opaque_value;
        },
        .generic => blk: {
            const instance = types.genericInstance(semantic, representation) orelse break :blk .opaque_value;
            break :blk switch (instance.shape) {
                .array => |array| .{ .array = array.element },
                .structure => |record| .{ .record = record.fields },
                .choice => |choice| .{ .choice = choice.variants },
                .alias => unreachable,
            };
        },
        .definition => .opaque_value,
    };
}

/// Facts intrinsic to the value at this projection. A destructor owns
/// custody at the current projection, independently of any child fields.
pub const Value = struct {
    shape: Shape,
    requires_custody: bool,
    carries_address: bool = false,

    pub fn fromType(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) Value {
        return .{
            .shape = describe(semantic, ty),
            .requires_custody = types.hasDestructor(semantic, ty),
            .carries_address = c_abi.isRawPointer(semantic, ty),
        };
    }

    /// Does this leaf carry an observation of storage outside the value?
    pub fn observesStorage(self: Value) bool {
        return self.shape == .reference or self.shape == .virtual or self.carries_address;
    }
};

const Child = struct { projection: Projection, ty: graph.GlobalTypeId };

const Children = struct {
    shape: Shape,
    index: u32 = 0,

    fn next(self: *Children, semantic: *const graph.GlobalSemanticGraph) ?Child {
        return switch (self.shape) {
            .record => |fields| blk: {
                if (self.index >= fields.len) break :blk null;
                defer self.index += 1;
                break :blk .{
                    .projection = .{ .field = self.index },
                    .ty = semantic.fields.items[fields.start + self.index].ty,
                };
            },
            .choice => |variants| blk: {
                while (self.index < variants.len) {
                    const index = self.index;
                    self.index += 1;
                    const payload = semantic.variants.items[variants.start + index].payload_type orelse continue;
                    break :blk .{ .projection = .{ .variant = index }, .ty = payload };
                }
                break :blk null;
            },
            .array => |element| if (self.index == 0) blk: {
                self.index = 1;
                break :blk .{ .projection = .dynamic_index, .ty = element };
            } else null,
            else => null,
        };
    }
};

/// Visit the value and the projections requested by the consumer. A choice
/// payload route identifies an alternative without proving it is active.
/// An array has a single element-type route independent of its length.
pub fn walk(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, allocator: std.mem.Allocator, visitor: anytype) !void {
    var path: std.ArrayList(Projection) = .empty;
    defer path.deinit(allocator);
    try walkAt(semantic, ty, allocator, &path, visitor);
}

fn walkAt(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, allocator: std.mem.Allocator, path: *std.ArrayList(Projection), visitor: anytype) anyerror!void {
    const shape = describe(semantic, ty);
    // Value visitors carry branch-local context to descendants. Siblings
    // inherit the same parent context. Pointer visitors share their state.
    var branch = visitor;
    if (!try branch.visit(ty, shape, path.items)) return;
    var children: Children = .{ .shape = shape };
    while (children.next(semantic)) |child| {
        try path.append(allocator, child.projection);
        defer _ = path.pop();
        try walkAt(semantic, child.ty, allocator, path, branch);
    }
}

/// A whole value carries custody if its own cleanup or any of its
/// structural children can destroy a resource. References stop traversal.
pub fn containsCustody(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    if (types.hasDestructor(semantic, ty)) return true;
    const shape = describe(semantic, ty);
    if (shape == .array and types.arrayLength(semantic, ty) == 0) return false;
    var children: Children = .{ .shape = shape };
    while (children.next(semantic)) |child| {
        if (containsCustody(semantic, child.ty)) return true;
    }
    return false;
}

pub fn containsObservation(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    // An address can carry a lifetime dependency without being a reference.
    if (c_abi.isRawPointer(semantic, ty)) return true;
    const shape = describe(semantic, ty);
    switch (shape) {
        .reference, .virtual => return true,
        .unresolved_payload => |child| return containsObservation(semantic, child),
        else => {},
    }
    var children: Children = .{ .shape = shape };
    while (children.next(semantic)) |child| {
        if (containsObservation(semantic, child.ty)) return true;
    }
    return false;
}

fn isPlainScalar(builtin: @FieldType(graph.GlobalType, "builtin")) bool {
    return switch (builtin) {
        .Bool,
        .Int8,
        .Int16,
        .Int32,
        .Int64,
        .UIntNative,
        .UInt8,
        .UInt16,
        .UInt32,
        .UInt64,
        .Float16,
        .Float32,
        .Float64,
        => true,
        else => false,
    };
}

pub fn isPlainValue(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return plain(semantic, ty, .payload, 0);
}

/// A regular record whose leaves can be evaluated as opaque unsigned data.
pub fn isUnsignedRecord(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return types.fields(semantic, ty) != null and plain(semantic, ty, .unsigned_record, 0);
}

/// Execution may also transfer native layouts. Payload elision is
/// restricted to regular and C struct fields, arrays and choices.
pub fn isPlainExecutionStorage(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return plain(semantic, ty, .execution, 0);
}

const PlainUse = enum { payload, execution, unsigned_record };

fn plain(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, comptime use: PlainUse, depth: usize) bool {
    if (c_abi.isRawPointer(semantic, ty)) return false;
    if (use == .execution) {
        if (depth > 128 or types.hasDestructor(semantic, ty)) return false;
        if (c_abi.isFunctionPointer(semantic, ty)) return false;
    }
    const next_depth = if (use == .execution) depth + 1 else 0;
    return switch (describe(semantic, ty)) {
        .scalar => |builtin| blk: {
            if (use == .execution) break :blk builtin != .Any and builtin != .Type;
            const allowed = if (use == .unsigned_record) switch (builtin) {
                .UInt8, .UInt16, .UInt32, .UInt64, .UIntNative => true,
                else => false,
            } else builtin == .Void or isPlainScalar(builtin);
            break :blk allowed and !types.hasDestructor(semantic, ty);
        },
        .array => |element| use != .unsigned_record and
            (use == .execution or !types.hasDestructor(semantic, ty)) and
            plain(semantic, element, use, next_depth),
        .record => |fields| blk: {
            if (use != .execution) {
                if (types.hasDestructor(semantic, ty)) break :blk false;
                const layout = recordLayout(semantic, ty) orelse break :blk false;
                if (layout != .regular and (use != .payload or layout != .c_struct)) break :blk false;
            }
            if (use == .unsigned_record and fields.len == 0) break :blk false;
            for (semantic.fields.items[fields.start..][0..fields.len]) |field|
                if (!plain(semantic, field.ty, use, next_depth)) break :blk false;
            break :blk true;
        },
        .choice => |variants| blk: {
            if (use == .unsigned_record or (use == .payload and types.hasDestructor(semantic, ty))) break :blk false;
            for (semantic.variants.items[variants.start..][0..variants.len]) |variant|
                if (variant.payload_type) |payload|
                    if (!plain(semantic, payload, use, next_depth)) break :blk false;
            break :blk true;
        },
        .reference, .virtual, .unresolved_payload, .opaque_value => false,
    };
}

fn recordLayout(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?@import("../primitives/schema.zig").StructLayout {
    return switch (semantic.semanticType(ty)) {
        .structural => |record| record.layout,
        .nominal => |declaration| semantic.typeDefinition(declaration).struct_layout,
        .generic => if (types.genericInstance(semantic, ty)) |instance| switch (instance.shape) {
            .structure => |record| record.layout,
            else => null,
        } else null,
        else => null,
    };
}

/// A stored snapshot needs a definite field path. Indexed and guarded
/// observations require a selection or a discriminant of their own.
pub fn supportsRecordStore(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    if (recordLayout(semantic, ty) != .regular or !transport(semantic, ty).copiesObservations()) return false;
    const shape = describe(semantic, ty);
    if (shape != .record or Value.fromType(semantic, ty).observesStorage()) return false;
    var children: Children = .{ .shape = shape };
    while (children.next(semantic)) |child| {
        if (describe(semantic, child.ty) == .reference or isPlainValue(semantic, child.ty)) continue;
        if (!supportsRecordStore(semantic, child.ty)) return false;
    }
    return true;
}

pub fn independentFields(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return !types.isCUnion(semantic, types.representationType(semantic, ty) orelse return false);
}

/// A whole owner can move opaque bits, but every retained observation
/// still needs an addressable path. Copying needs a representation for
/// every leaf and cannot duplicate custody.
pub const Transport = struct {
    custody: bool,
    observations: bool,
    paths: bool,
    copyable: bool,

    pub fn movesOwner(self: Transport) bool {
        return self.custody and self.paths;
    }

    pub fn copiesObservations(self: Transport) bool {
        return self.observations and self.copyable;
    }

    pub fn carriesState(self: Transport) bool {
        return self.movesOwner() or self.copiesObservations();
    }
};

pub fn transport(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) Transport {
    const value = Value.fromType(semantic, ty);
    // A raw address is represented by a record but has one observation
    // port just like a reference. Never descend into its numeric bits.
    if (value.observesStorage()) return .{
        .custody = value.requires_custody,
        .observations = true,
        .paths = true,
        .copyable = !value.requires_custody,
    };
    const structural = switch (value.shape) {
        .record => independentFields(semantic, ty),
        .choice => true,
        else => false,
    };
    if (!structural) {
        const observation = containsObservation(semantic, ty);
        return .{
            .custody = containsCustody(semantic, ty),
            .observations = observation,
            .paths = !observation,
            // Copying a function address carries no authority to call
            // it or transfer it across an execution boundary.
            .copyable = !value.requires_custody and (c_abi.isFunctionPointer(semantic, ty) or
                (value.shape != .record and isPlainValue(semantic, ty))),
        };
    }
    var result = Transport{
        .custody = value.requires_custody,
        .observations = false,
        .paths = true,
        .copyable = !value.requires_custody,
    };
    var children: Children = .{ .shape = value.shape };
    while (children.next(semantic)) |child| {
        const part = transport(semantic, child.ty);
        result.custody = result.custody or part.custody;
        result.observations = result.observations or part.observations;
        result.paths = result.paths and part.paths;
        result.copyable = result.copyable and part.copyable;
    }
    return result;
}

/// A complete fresh value can be reconstructed from its active tag
/// and its type only if every responsibility belongs to the value.
/// A permission to own never supplies an address, a grant or a receipt.
pub const Construction = struct {
    ty: graph.GlobalTypeId,
    alternatives: u32,

    pub fn describeResult(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?Construction {
        const shape = describe(semantic, ty);
        const value = transport(semantic, ty);
        if (!value.movesOwner() or value.observations) return null;
        return .{ .ty = ty, .alternatives = if (shape == .choice) shape.choice.len else 1 };
    }

    /// The envelope shares its token with the active payload. A
    /// field owns a separate token exactly while its variant is active.
    pub fn hasToken(self: Construction, semantic: *const graph.GlobalSemanticGraph, tag: u32, path: []const Projection) bool {
        if (path.len != 0) return path[0] != .variant or path[0].variant == tag;
        const shape = describe(semantic, self.ty);
        if (shape != .choice or types.hasDestructor(semantic, self.ty)) return true;
        const payload = semantic.variants.items[shape.choice.start + tag].payload_type orelse return false;
        return containsCustody(semantic, payload);
    }
};

/// A binary choice can keep only its tag when payloads carry no
/// safety state. Consumers still have to evaluate payload expressions.
pub fn plainBinaryChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.VariantRange {
    const shape = describe(semantic, ty);
    if (shape != .choice or types.hasDestructor(semantic, ty)) return null;
    const variants = shape.choice;
    if (variants.len != 2) return null;
    for (semantic.variants.items[variants.start..][0..variants.len]) |alternative| {
        if (alternative.payload_type) |payload| if (!isPlainValue(semantic, payload)) return null;
    }
    return variants;
}

test "safety classifies observations structurally through choice and array projections" {
    const allocator = std.testing.allocator;
    var semantic: graph.GlobalSemanticGraph = .{};
    defer semantic.deinit(allocator);
    const scalar: graph.GlobalTypeId = @enumFromInt(0);
    const reference: graph.GlobalTypeId = @enumFromInt(1);
    const array: graph.GlobalTypeId = @enumFromInt(2);
    const choice: graph.GlobalTypeId = @enumFromInt(3);
    const plain_array: graph.GlobalTypeId = @enumFromInt(4);
    try semantic.types.appendSlice(allocator, &.{
        .{ .builtin = .UIntNative },
        .{ .pointer = .{ .child = scalar, .mutability = .read_only } },
        .{ .array = .{ .length = 8, .element = reference } },
        .{ .structural_choice = .{ .variants = .{ .start = 0, .len = 1 } } },
        .{ .array = .{ .length = 8, .element = scalar } },
    });
    try semantic.variants.append(allocator, .{ .name = .{ .start = 0, .len = 0 }, .source = .{ .file_index = 0, .offset = 0 }, .value = 0, .payload_type = array });

    const nested = transport(&semantic, choice);
    try std.testing.expect(nested.observations and !nested.paths and !nested.copyable);
    try std.testing.expect(transport(&semantic, reference).copiesObservations());
    try std.testing.expect(transport(&semantic, plain_array).copyable);
    try std.testing.expect(containsObservation(&semantic, choice));
    try std.testing.expect(!isPlainValue(&semantic, choice));
    try std.testing.expect(!isPlainExecutionStorage(&semantic, choice));
    try std.testing.expect(!containsObservation(&semantic, plain_array));
    try std.testing.expect(isPlainValue(&semantic, plain_array));
    try std.testing.expectEqual(array, projectedType(&semantic, choice, .{ .variant = 0 }).?);
    try std.testing.expectEqual(reference, projectedType(&semantic, array, .dynamic_index).?);
    try std.testing.expectEqual(scalar, projectedType(&semantic, reference, .dereference).?);
    try std.testing.expectEqual(null, projectedType(&semantic, choice, .{ .variant = 1 }));

    const Visitor = struct {
        observations: usize = 0,

        pub fn visit(self: *@This(), ty: graph.GlobalTypeId, shape: Shape, path: []const Projection) !bool {
            if (shape == .reference) {
                try std.testing.expectEqual(reference, ty);
                try std.testing.expectEqualDeep(&[_]Projection{ .{ .variant = 0 }, .dynamic_index }, path);
                self.observations += 1;
            }
            return true;
        }
    };
    var visitor: Visitor = .{};
    try walk(&semantic, choice, allocator, &visitor);
    try std.testing.expectEqual(@as(usize, 1), visitor.observations);
}
