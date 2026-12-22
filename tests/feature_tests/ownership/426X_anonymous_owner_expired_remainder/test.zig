const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/426X_anonymous_owner_expired_remainder" {
    const path = "tests/feature_tests/ownership/426X_anonymous_owner_expired_remainder";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
