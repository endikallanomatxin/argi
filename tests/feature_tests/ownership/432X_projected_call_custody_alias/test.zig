const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/432X_projected_call_custody_alias" {
    const path = "tests/feature_tests/ownership/432X_projected_call_custody_alias";
    try support.expectFrontendFailure(path, "cannot read an uninitialized value");
}
