//! Type-derived classification shared by safety frames and transformers.
const graph = @import("../global/graph.zig");
const types = @import("../global/types.zig");
const c_abi = @import("../global/c_abi.zig");

const Projection = @import("place.zig").Projection;

/// Resolve one projection. A variant selects its payload type without
/// proving it active. Array projections describe element type only.
pub fn projectedType(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, projection: Projection) ?graph.GlobalTypeId {
    return switch (projection) {
        .field => |index| blk: {
            const fields = types.fields(semantic, ty) orelse return null;
            if (index >= fields.len) return null;
            break :blk semantic.fields.items[fields.start + index].ty;
        },
        .variant => |index| blk: {
            const variants = types.variants(semantic, ty) orelse return null;
            if (index >= variants.len) return null;
            break :blk semantic.variants.items[variants.start + index].payload_type;
        },
        .static_index, .dynamic_index => types.arrayElement(semantic, ty),
        .dereference => switch (semantic.resolvedSemanticType(ty) orelse return null) {
            .pointer => |pointer| pointer.child,
            else => null,
        },
    };
}

/// A shallow view of the semantic type. Children are graph identities,
/// so consumers expand only the fields or alternatives they need.
pub const Shape = union(enum) {
    scalar,
    reference: @FieldType(graph.GlobalType, "pointer"),
    record: graph.FieldRange,
    choice: graph.VariantRange,
    virtual: graph.GlobalTypeId,
    opaque_value,
};

pub fn describe(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) Shape {
    switch (semantic.semanticType(ty)) {
        .pointer => |reference| return .{ .reference = reference },
        .virtual => |contract| return .{ .virtual = contract },
        else => {},
    }
    if (isPlainScalar(semantic.semanticType(ty))) return .scalar;
    if (types.fields(semantic, ty)) |fields| return .{ .record = fields };
    if (types.variants(semantic, ty)) |variants| return .{ .choice = variants };
    return .opaque_value;
}

/// Facts intrinsic to the value at this projection. A destructor owns
/// custody at the current projection, independently of any child fields.
pub const Value = struct {
    shape: Shape,
    requires_custody: bool,

    pub fn fromType(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) Value {
        return .{
            .shape = describe(semantic, ty),
            .requires_custody = types.hasDestructor(semantic, ty),
        };
    }

    /// Does this leaf carry an observation of storage outside the value?
    pub fn observesStorage(self: Value) bool {
        return self.shape == .reference or self.shape == .virtual;
    }
};

pub fn containsObservation(semantic_graph: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const semantic = semantic_graph.resolvedSemanticType(ty) orelse return false;
    return switch (semantic) {
        .pointer, .virtual => true,
        .array => |array| containsObservation(semantic_graph, array.element),
        .nullable => |child| containsObservation(semantic_graph, child),
        .inferred_errable => |value| containsObservation(semantic_graph, value.child),
        .builtin, .definition => false,
        .nominal, .structural => blk: {
            const range = types.fields(semantic_graph, ty) orelse break :blk choiceContainsObservation(semantic_graph, ty);
            for (semantic_graph.fields.items[range.start..][0..range.len]) |field|
                if (containsObservation(semantic_graph, field.ty)) break :blk true;
            break :blk false;
        },
        .structural_choice, .inferred_choice => choiceContainsObservation(semantic_graph, ty),
        .generic => blk: {
            const instance = types.genericInstance(semantic_graph, ty) orelse break :blk false;
            break :blk switch (instance.shape) {
                .array => |shape| containsObservation(semantic_graph, shape.element),
                .alias => |target| containsObservation(semantic_graph, target),
                .structure => |shape| fields_blk: {
                    for (semantic_graph.fields.items[shape.fields.start..][0..shape.fields.len]) |field|
                        if (containsObservation(semantic_graph, field.ty)) break :fields_blk true;
                    break :fields_blk false;
                },
                .choice => |shape| variants_blk: {
                    for (semantic_graph.variants.items[shape.variants.start..][0..shape.variants.len]) |variant|
                        if (variant.payload_type) |payload|
                            if (containsObservation(semantic_graph, payload)) break :variants_blk true;
                    break :variants_blk false;
                },
            };
        },
    };
}

fn choiceContainsObservation(semantic_graph: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const range = types.variants(semantic_graph, ty) orelse return false;
    for (semantic_graph.variants.items[range.start..][0..range.len]) |variant|
        if (variant.payload_type) |payload|
            if (containsObservation(semantic_graph, payload)) return true;
    return false;
}

fn isPlainScalar(shape: graph.GlobalType) bool {
    return shape == .builtin and switch (shape.builtin) {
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
/// restricted to regular records, arrays and choices.
pub fn isPlainExecutionStorage(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    return plain(semantic, ty, .execution, 0);
}

const PlainUse = enum { payload, execution, unsigned_record };

fn plain(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, comptime use: PlainUse, depth: usize) bool {
    const shape = if (use == .execution) blk: {
        if (depth > 128 or types.hasDestructor(semantic, ty)) return false;
        if (c_abi.isRawPointer(semantic, ty) or c_abi.isFunctionPointer(semantic, ty)) return false;
        break :blk semantic.resolvedSemanticType(ty) orelse return false;
    } else semantic.semanticType(ty);
    switch (shape) {
        .pointer, .virtual => return false,
        .definition => if (use == .execution) return false,
        .builtin => |builtin| {
            if (use == .execution) return builtin != .Any and builtin != .Type;
            if (use == .unsigned_record) return switch (builtin) {
                .UInt8, .UInt16, .UInt32, .UInt64, .UIntNative => !types.hasDestructor(semantic, ty),
                else => false,
            };
            if (builtin == .Void or isPlainScalar(shape)) return !types.hasDestructor(semantic, ty);
        },
        else => {},
    }
    if (use != .unsigned_record) {
        if (types.arrayElement(semantic, ty)) |element| {
            if (use != .execution and types.hasDestructor(semantic, ty)) return false;
            return plain(semantic, element, use, depth + 1);
        }
    }
    const next_depth = if (use == .execution) depth + 1 else 0;
    if (types.fields(semantic, ty)) |fields| {
        if (use != .execution and (!isRegularRecord(semantic, ty) or types.hasDestructor(semantic, ty))) return false;
        if (use == .unsigned_record and fields.len == 0) return false;
        for (semantic.fields.items[fields.start..][0..fields.len]) |field| {
            if (!plain(semantic, field.ty, use, next_depth)) return false;
        }
        return true;
    }
    if (types.variants(semantic, ty)) |variants| {
        if (use == .unsigned_record) return false;
        if (use == .payload and types.hasDestructor(semantic, ty)) return false;
        for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
            const payload = variant.payload_type orelse continue;
            if (!plain(semantic, payload, use, next_depth)) return false;
        }
        return true;
    }
    return false;
}

fn isRegularRecord(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const layout = switch (semantic.semanticType(ty)) {
        .structural => |record| record.layout,
        .nominal => |declaration| semantic.typeDefinition(declaration).struct_layout,
        .generic => if (types.genericInstance(semantic, ty)) |instance| switch (instance.shape) {
            .structure => |record| record.layout,
            else => return false,
        } else return false,
        else => return false,
    };
    return layout == .regular;
}

pub const ChoicePayload = enum { plain, borrowed, owned, unsupported };

/// Classify the payload independently of the tag and the envelope's
/// destructor. A reference leaf observes storage but never owns it.
pub fn choicePayload(semantic: *const graph.GlobalSemanticGraph, ty: ?graph.GlobalTypeId) ChoicePayload {
    const payload = ty orelse return .plain;
    const value = Value.fromType(semantic, payload);
    if (value.observesStorage()) return .borrowed;
    if (value.requires_custody) return .owned;
    return if (isPlainValue(semantic, payload)) .plain else .unsupported;
}

pub fn owningChoiceVariant(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.GlobalVariantId {
    const shape = describe(semantic, ty);
    if (shape != .choice) return null;
    const range = shape.choice;
    if (range.len != 2) return null;
    var owner: ?graph.GlobalVariantId = null;
    for (semantic.variants.items[range.start..][0..range.len], range.start..) |variant, index| {
        switch (choicePayload(semantic, variant.payload_type)) {
            .plain => {},
            .owned => {
                if (owner != null) return null;
                owner = @enumFromInt(index);
            },
            .borrowed, .unsupported => return null,
        }
    }
    return owner;
}

/// A binary choice can keep only its tag when payloads carry no
/// safety state. Consumers still have to evaluate payload expressions.
pub fn plainBinaryChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.VariantRange {
    const shape = describe(semantic, ty);
    if (shape != .choice or types.hasDestructor(semantic, ty)) return null;
    const variants = shape.choice;
    if (variants.len != 2) return null;
    for (semantic.variants.items[variants.start..][0..variants.len]) |alternative| {
        if (choicePayload(semantic, alternative.payload_type) != .plain) return null;
    }
    return variants;
}
