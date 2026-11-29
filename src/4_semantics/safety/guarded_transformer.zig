//! Experimental normal form for Boolean facts over stable, typed coordinates.
//! A caller owns the immutable slices through an arena. Entry tests and exit
//! writes use the same coordinate vocabulary, including in composed summaries.
const std = @import("std");

pub const Slot = enum(u32) { _ };
pub const Literal = struct { slot: Slot, value: bool };
pub const Expression = union(enum) {
    constant: bool,
    entry: Literal, // A false polarity denotes negation.
};
pub const Write = struct { slot: Slot, value: Expression };

pub const Alternative = struct {
    // Guards and writes have unique slots in increasing order.
    guard: []const Literal = &.{},
    result: union(enum) { returns: []const Write, violation } = .{ .returns = &.{} },
};

pub const Transformer = struct {
    alternatives: []const Alternative = &.{},

    pub const identity: Transformer = .{ .alternatives = &.{.{}} };

    /// A missing alternative contributes no return and no violation.
    /// A violation is terminal and survives every subsequent composition.
    pub fn then(first: Transformer, second: Transformer, allocator: std.mem.Allocator) !Transformer {
        var result: std.ArrayList(Alternative) = .empty;
        defer result.deinit(allocator);
        for (first.alternatives) |before| {
            switch (before.result) {
                .violation => try appendUnique(&result, allocator, before),
                .returns => |writes| for (second.alternatives) |after| {
                    if (try composeAlternative(allocator, before.guard, writes, after)) |alternative|
                        try appendUnique(&result, allocator, alternative);
                },
            }
        }
        return .{ .alternatives = try result.toOwnedSlice(allocator) };
    }

    pub fn join(a: Transformer, b: Transformer, allocator: std.mem.Allocator) !Transformer {
        var result: std.ArrayList(Alternative) = .empty;
        defer result.deinit(allocator);
        for (a.alternatives) |alt| try appendUnique(&result, allocator, alt);
        for (b.alternatives) |alt| try appendUnique(&result, allocator, alt);
        return .{ .alternatives = try result.toOwnedSlice(allocator) };
    }

    fn appendUnique(result: *std.ArrayList(Alternative), allocator: std.mem.Allocator, alt: Alternative) !void {
        for (result.items) |existing| if (sameAlternative(existing, alt)) return;
        try result.append(allocator, alt);
    }
};

fn sameAlternative(a: Alternative, b: Alternative) bool {
    if (std.meta.activeTag(a.result) != std.meta.activeTag(b.result) or a.guard.len != b.guard.len) return false;
    for (a.guard, b.guard) |left, right| if (!std.meta.eql(left, right)) return false;
    if (a.result == .violation) return true;
    if (a.result.returns.len != b.result.returns.len) return false;
    for (a.result.returns, b.result.returns) |left, right| if (!std.meta.eql(left, right)) return false;
    return true;
}

fn lookup(writes: []const Write, slot: Slot) Expression {
    for (writes) |write| if (write.slot == slot) return write.value;
    return .{ .entry = .{ .slot = slot, .value = true } };
}

fn substitute(writes: []const Write, expr: Expression) Expression {
    const entry = switch (expr) {
        .constant => return expr,
        .entry => |read| read,
    };
    const value = lookup(writes, entry.slot);
    if (entry.value) return value;
    return switch (value) {
        .constant => |constant| .{ .constant = !constant },
        .entry => |read| .{ .entry = .{ .slot = read.slot, .value = !read.value } },
    };
}

fn insertLiteral(guard: *std.ArrayList(Literal), allocator: std.mem.Allocator, term: Literal) !bool {
    for (guard.items, 0..) |existing, index| {
        if (existing.slot == term.slot) return existing.value == term.value;
        if (@intFromEnum(existing.slot) > @intFromEnum(term.slot)) {
            try guard.insert(allocator, index, term);
            return true;
        }
    }
    try guard.append(allocator, term);
    return true;
}

fn composeAlternative(allocator: std.mem.Allocator, before_guard: []const Literal, before: []const Write, after: Alternative) !?Alternative {
    var guard: std.ArrayList(Literal) = .empty;
    defer guard.deinit(allocator);
    try guard.appendSlice(allocator, before_guard);
    for (after.guard) |term| {
        switch (substitute(before, .{ .entry = term })) {
            .constant => |value| if (!value) return null,
            .entry => |entry| if (!try insertLiteral(&guard, allocator, entry)) return null,
        }
    }

    const writes = switch (after.result) {
        .violation => return .{ .guard = try guard.toOwnedSlice(allocator), .result = .violation },
        .returns => |writes| writes,
    };
    var result: std.ArrayList(Write) = .empty;
    defer result.deinit(allocator);
    var left: usize = 0;
    var right: usize = 0;
    while (left < before.len or right < writes.len) {
        if (right == writes.len or (left < before.len and @intFromEnum(before[left].slot) < @intFromEnum(writes[right].slot))) {
            try result.append(allocator, before[left]);
            left += 1;
            continue;
        }
        const write = writes[right];
        if (left < before.len and before[left].slot == write.slot) left += 1;
        right += 1;
        const value = substitute(before, write.value);
        if (value == .entry and value.entry.slot == write.slot and value.entry.value) continue;
        try result.append(allocator, .{ .slot = write.slot, .value = value });
    }
    return .{ .guard = try guard.toOwnedSlice(allocator), .result = .{ .returns = try result.toOwnedSlice(allocator) } };
}
