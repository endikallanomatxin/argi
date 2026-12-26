const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "435X_external_storage_range_expired" {
    const path = "tests/feature_tests/types/435X_external_storage_range_expired";
    try support.expectFrontendFailure(path, "reference requires live backing storage");
}
