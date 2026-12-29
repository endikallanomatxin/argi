const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 419X_virtual_suspended_permit" {
    const path = "tests/feature_tests/polymorphism/419X_virtual_suspended_permit";
    try support.expectFrontendDiagnostic(path, .{
        .message = "read access overlaps an active write loan to a pending execution",
        .file = "../../_support/virtual_reservation/source.rg",
        .marker = "gate&",
    });
}
