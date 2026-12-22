const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/428X_expired_stored_owner" {
    const path = "tests/feature_tests/ownership/428X_expired_stored_owner";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
