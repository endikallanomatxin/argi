//! Type-derived classification shared by safety frames and transformers.
const graph = @import("../global/graph.zig");
const types = @import("../global/types.zig");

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
    if (isPlainScalar(semantic, ty)) return .scalar;
    if (types.fields(semantic, ty)) |fields| return .{ .record = fields };
    if (types.variants(semantic, ty)) |variants| return .{ .choice = variants };
    return .opaque_value;
}

pub fn isPlainScalar(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = semantic.semanticType(ty);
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
    return isPlainShape(semantic, ty, describe(semantic, ty));
}

pub fn isPlainShape(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, shape: Shape) bool {
    return switch (shape) {
        .scalar => true,
        .record => |fields| plainRecordFields(semantic, ty, fields),
        .choice => |variants| plainVariants(semantic, ty, variants),
        else => false,
    };
}

pub fn isPlainChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = describe(semantic, ty);
    if (shape != .choice) return false;
    return plainVariants(semantic, ty, shape.choice);
}

fn plainVariants(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, variants: graph.VariantRange) bool {
    if (types.hasDestructor(semantic, ty)) return false;
    for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
        if (variant.payload_type) |payload| {
            if (!types.isBuiltin(semantic, payload, .Void) and !isPlainValue(semantic, payload)) return false;
        }
    }
    return true;
}

pub fn isPlainRecord(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = describe(semantic, ty);
    if (shape != .record) return false;
    return plainRecordFields(semantic, ty, shape.record);
}

fn plainRecordFields(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId, fields: graph.FieldRange) bool {
    const layout = switch (semantic.semanticType(ty)) {
        .structural => |record| record.layout,
        .nominal => |declaration| semantic.typeDefinition(declaration).struct_layout,
        .generic => if (types.genericInstance(semantic, ty)) |instance| switch (instance.shape) {
            .structure => |record| record.layout,
            else => return false,
        } else return false,
        else => return false,
    };
    if (layout != .regular or types.hasDestructor(semantic, ty)) return false;
    for (semantic.fields.items[fields.start..][0..fields.len]) |field| {
        if (!isPlainValue(semantic, field.ty)) return false;
    }
    return true;
}

pub fn owningChoiceVariant(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.GlobalVariantId {
    const shape = describe(semantic, ty);
    if (shape != .choice) return null;
    const range = shape.choice;
    if (range.len != 2) return null;
    var owner: ?graph.GlobalVariantId = null;
    for (semantic.variants.items[range.start..][0..range.len], range.start..) |variant, index| {
        if (variant.payload_type) |payload| {
            if (types.hasDestructor(semantic, payload)) {
                if (owner != null) return null;
                owner = @enumFromInt(index);
            } else if (!isPlainValue(semantic, payload)) return null;
        }
    }
    return owner;
}

/// A tag can describe the entire value only when neither alternative
/// carries a payload and the envelope has no destruction obligation.
pub fn tagOnlyChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) ?graph.VariantRange {
    const shape = describe(semantic, ty);
    if (shape != .choice or types.hasDestructor(semantic, ty)) return null;
    const variants = shape.choice;
    if (variants.len != 2) return null;
    for (semantic.variants.items[variants.start..][0..variants.len]) |alternative| {
        if (alternative.payload_type != null) return null;
    }
    return variants;
}
