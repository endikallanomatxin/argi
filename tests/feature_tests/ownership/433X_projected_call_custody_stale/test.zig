const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/433X_projected_call_custody_stale" {
    const path = "tests/feature_tests/ownership/433X_projected_call_custody_stale";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
