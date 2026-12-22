const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "433X_acquisition_receipt_stale" {
    const path = "tests/feature_tests/types/433X_acquisition_receipt_stale";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
