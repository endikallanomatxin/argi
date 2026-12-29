const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 417X_virtual_expired_permit" {
    const path = "tests/feature_tests/polymorphism/417X_virtual_expired_permit";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_reservation/source.rg",
        .marker = "gate&",
    });
}
