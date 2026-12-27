const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "tests/feature_tests/polymorphism/397X_virtual_acquisition_stale" {
    try support.expectFrontendFailure("tests/feature_tests/polymorphism/397X_virtual_acquisition_stale", "reference requires live backing storage");
}
