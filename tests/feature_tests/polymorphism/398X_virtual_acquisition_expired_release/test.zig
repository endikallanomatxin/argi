const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "tests/feature_tests/polymorphism/398X_virtual_acquisition_expired_release" {
    try support.expectFrontendFailure("tests/feature_tests/polymorphism/398X_virtual_acquisition_expired_release", "reference observes an expired storage generation");
}
