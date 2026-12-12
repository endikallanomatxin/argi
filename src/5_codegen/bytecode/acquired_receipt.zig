const std = @import("std");
const g = @import("../../4_semantics/global/graph.zig");
const types = @import("../../4_semantics/global/types.zig");

// Shared positional ABI of the private, transient storage operands.
// Both backends verify the shape before interpreting the words.
pub const Field = enum(u32) { base, extent, alignment, start, length, token, stride, count };

pub fn validate(graph: *const g.GlobalSemanticGraph, ty: g.GlobalTypeId) !void {
    const fields = types.fields(graph, ty) orelse return error.InvalidAcquiredReceipt;
    if (fields.len != std.meta.fields(Field).len) return error.InvalidAcquiredReceipt;
    inline for (std.meta.fields(Field), 0..) |expected, index| {
        const field = graph.fields.items[fields.start + index];
        if (!std.mem.eql(u8, graph.text(field.name), expected.name)) return error.InvalidAcquiredReceipt;
        if (index == @intFromEnum(Field.base)) {
            const pointer = types.fields(graph, field.ty) orelse return error.InvalidAcquiredReceipt;
            if (pointer.len != 1) return error.InvalidAcquiredReceipt;
            const address = graph.fields.items[pointer.start];
            if (!std.mem.eql(u8, graph.text(address.name), "address") or !types.isBuiltin(graph, address.ty, .UIntNative))
                return error.InvalidAcquiredReceipt;
        } else if (!types.isBuiltin(graph, field.ty, .UIntNative))
            return error.InvalidAcquiredReceipt;
    }
}

pub const Bounds = struct {
    address: usize,
    size: usize,
    alignment: usize,
    grant: ?struct { address: usize, size: usize } = null,

    // Intersect the declared grant with authenticated backing without adding
    // addresses. Public fields can narrow selection, never enlarge acquisition.
    pub fn remaining(self: Bounds, address: usize) !usize {
        if (address < self.address or address - self.address > self.size) return error.ExecutionIndexOutOfBounds;
        var result = self.size - (address - self.address);
        if (self.grant) |grant| {
            if (address < grant.address or address - grant.address > grant.size) return error.ExecutionIndexOutOfBounds;
            result = @min(result, grant.size - (address - grant.address));
        }
        return result;
    }
};

pub fn decode(value: @import("value.zig").Value) !Bounds {
    return .{
        .address = try word(value, .base),
        .size = try word(value, .extent),
        .alignment = try word(value, .alignment),
        .grant = .{ .address = try word(value, .start), .size = try word(value, .length) },
    };
}

pub const State = struct { token: usize, count: usize, element_size: usize };

pub fn decodeState(value: @import("value.zig").Value) !State {
    return .{ .token = try word(value, .token), .count = try word(value, .count), .element_size = try word(value, .stride) };
}

fn word(value: @import("value.zig").Value, field: Field) !usize {
    const index = @intFromEnum(field);
    if (value != .record or index >= value.record.len) return error.ExecutionInvalidAcquisition;
    var operand = value.record[index];
    if (field == .base) {
        if (operand != .record or operand.record.len != 1) return error.ExecutionInvalidAcquisition;
        operand = operand.record[0];
    }
    if (operand != .integer) return error.ExecutionInvalidAcquisition;
    return std.math.cast(usize, operand.integer) orelse error.ExecutionInvalidAcquisition;
}
