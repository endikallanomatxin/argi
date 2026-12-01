//! Type-derived classification shared by safety frames and transformers.
const graph = @import("../global/graph.zig");
const types = @import("../global/types.zig");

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
    return isPlainScalar(semantic, ty) or isPlainRecord(semantic, ty) or isPlainChoice(semantic, ty);
}

pub fn isPlainChoice(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const variants = types.variants(semantic, ty) orelse return false;
    if (types.hasDestructor(semantic, ty)) return false;
    for (semantic.variants.items[variants.start..][0..variants.len]) |variant| {
        if (variant.payload_type) |payload| {
            if (!types.isBuiltin(semantic, payload, .Void) and !isPlainValue(semantic, payload)) return false;
        }
    }
    return true;
}

pub fn isPlainRecord(semantic: *const graph.GlobalSemanticGraph, ty: graph.GlobalTypeId) bool {
    const shape = semantic.semanticType(ty);
    const layout = switch (shape) {
        .structural => |record| record.layout,
        .nominal => |declaration| semantic.typeDefinition(declaration).struct_layout,
        .generic => if (types.genericInstance(semantic, ty)) |instance| switch (instance.shape) {
            .structure => |record| record.layout,
            else => return false,
        } else return false,
        else => return false,
    };
    if (layout != .regular or types.hasDestructor(semantic, ty)) return false;
    const fields = types.fields(semantic, ty) orelse return false;
    for (semantic.fields.items[fields.start..][0..fields.len]) |field| {
        if (!isPlainValue(semantic, field.ty)) return false;
    }
    return true;
}
