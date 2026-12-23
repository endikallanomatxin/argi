const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "457X_concurrent_alias_sibling_still_shared" {
    const path = "tests/feature_tests/concurrency/457X_concurrent_alias_sibling_still_shared";
    try support.expectFrontendFailure(path, "ordinary access overlaps concurrently shared storage");
}
