const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "455X_concurrent_alias_view_owner" {
    const path = "tests/feature_tests/concurrency/455X_concurrent_alias_view_owner";
    try support.expectFrontendFailure(path, "ordinary access overlaps concurrently shared storage");
}
