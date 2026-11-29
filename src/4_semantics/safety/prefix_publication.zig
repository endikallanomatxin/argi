//! Pending initialization evidence at a verified initialized-prefix boundary.
const std = @import("std");

/// Coordinates are assigned by the analysis. The boundary denotes a
/// snapshot of the old end, not a fresh load of the length field.
pub fn Publication(comptime Domain: type, comptime Boundary: type) type {
    return struct {
        const Self = @This();
        const Witness = struct { domain: Domain, boundary: Boundary };

        pending: ?Witness = null,

        /// Call after a successful ownership transfer at the exact end of
        /// this domain. Earlier evidence may be forgotten conservatively.
        pub fn initialized(self: *Self, domain: Domain, boundary: Boundary) void {
            self.pending = .{ .domain = domain, .boundary = boundary };
        }

        /// Call after proving that the new length is the old end plus one.
        /// A witness can justify only one publication.
        pub fn publish(self: *Self, domain: Domain, boundary: Boundary) bool {
            if (!std.meta.eql(self.pending orelse return false, Witness{ .domain = domain, .boundary = boundary })) return false;
            self.pending = null;
            return true;
        }

        /// Losing the association with the old length or backing also
        /// loses the permission to publish it as initialized.
        pub fn invalidate(self: *Self) void {
            self.pending = null;
        }

        pub fn join(left: Self, right: Self) Self {
            return if (std.meta.eql(left.pending, right.pending)) left else .{};
        }
    };
}

test "safety prefix publication needs the exact write on every incoming path" {
    const Evidence = Publication(u8, u8);
    var written: Evidence = .{};
    try std.testing.expect(!written.publish(1, 4));
    written.initialized(1, 4);
    try std.testing.expect(!written.publish(2, 4));
    try std.testing.expect(!written.publish(1, 5));

    var different: Evidence = .{};
    different.initialized(1, 5);
    var merged = written.join(different);
    try std.testing.expect(!merged.publish(1, 4));
    merged = written.join(.{});
    try std.testing.expect(!merged.publish(1, 4));
    merged = written.join(written);
    try std.testing.expect(merged.publish(1, 4));
    try std.testing.expect(!merged.publish(1, 4));

    written.invalidate();
    try std.testing.expect(!written.publish(1, 4));
}
