const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/424X_interprocedural_owner_replacement" {
    const path = "tests/feature_tests/ownership/424X_interprocedural_owner_replacement";
    try support.expectFrontendFailure(path, "reference depends on a root that has ended");
}
