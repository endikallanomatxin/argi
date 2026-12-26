const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "436X_external_storage_range_private" {
    const path = "tests/feature_tests/types/436X_external_storage_range_private";
    try support.expectFrontendFailure(path, "field '_count' is private to its module");
}
