//! Finite custody counts for a partition of dynamically created storage.
//! Counts describe outstanding destruction obligations, never pointer identity.
const std = @import("std");

pub const Custody = packed struct(u3) {
    zero: bool = false,
    one: bool = false,
    multiple: bool = false,

    pub const empty: Custody = .{ .zero = true };

    pub fn join(left: Custody, right: Custody) Custody {
        return @bitCast(@as(u3, @bitCast(left)) | @as(u3, @bitCast(right)));
    }

    pub fn covers(covering: Custody, candidate: Custody) bool {
        return @as(u3, @bitCast(covering.join(candidate))) == @as(u3, @bitCast(covering));
    }

    /// The previous recent instance has one outstanding obligation.
    pub fn ageOwner(self: Custody) Custody {
        return .{ .one = self.zero, .multiple = self.one or self.multiple };
    }

    /// A verified selection consumes exactly one owner on its normal path.
    /// A failed selection can still reach a diagnostic on the empty path.
    pub fn consumeSelected(self: Custody) struct { normal: Custody, may_fail: bool } {
        return .{
            .normal = .{ .zero = self.one, .one = self.multiple, .multiple = self.multiple },
            .may_fail = self.zero,
        };
    }

    /// The caller has proved that the effect disposes of every owner.
    pub fn consumeAll(self: Custody) Custody {
        return .{ .zero = self.zero or self.one or self.multiple };
    }
};

test "cyclic custody transfers cover small concrete counts and are monotone" {
    const classify = struct {
        fn count(n: usize) Custody {
            return .{ .zero = n == 0, .one = n == 1, .multiple = n >= 2 };
        }
    }.count;
    for (0..10) |n| {
        const input = classify(n);
        try std.testing.expect(input.ageOwner().covers(classify(n + 1)));
        const consumed = input.consumeSelected();
        try std.testing.expectEqual(n == 0, consumed.may_fail);
        if (n != 0) try std.testing.expect(consumed.normal.covers(classify(n - 1)));
        try std.testing.expectEqual(Custody.empty, input.consumeAll());
    }
    for (0..8) |a| for (0..8) |b| {
        const left: Custody = @bitCast(@as(u3, @intCast(a)));
        const right: Custody = @bitCast(@as(u3, @intCast(b)));
        if (!right.covers(left)) continue;
        try std.testing.expect(right.ageOwner().covers(left.ageOwner()));
        try std.testing.expect(right.consumeSelected().normal.covers(left.consumeSelected().normal));
        try std.testing.expect(right.consumeAll().covers(left.consumeAll()));
    };
}

test "cyclic custody reaches a post-fixed point with accumulated historical owners" {
    var header = Custody.empty;
    while (true) {
        const next = Custody.empty.join(header.ageOwner());
        if (header.covers(next)) break;
        header = header.join(next);
    }
    try std.testing.expect(header.zero and header.one and header.multiple);
    const after_one = header.consumeSelected();
    try std.testing.expect(after_one.normal.multiple);
    try std.testing.expect(after_one.may_fail);
}
