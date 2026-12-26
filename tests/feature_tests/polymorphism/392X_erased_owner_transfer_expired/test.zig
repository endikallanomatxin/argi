const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/polymorphism/392X_erased_owner_transfer_expired" {
    const path = "tests/feature_tests/polymorphism/392X_erased_owner_transfer_expired";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
