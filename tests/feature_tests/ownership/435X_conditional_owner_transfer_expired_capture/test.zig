const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/435X_conditional_owner_transfer_expired_capture" {
    const path = "tests/feature_tests/ownership/435X_conditional_owner_transfer_expired_capture";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
