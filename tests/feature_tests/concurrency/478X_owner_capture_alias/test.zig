const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 478X_owner_capture_alias" {
    const path = "tests/feature_tests/concurrency/478X_owner_capture_alias";
    try support.expectFrontendFailure(path, "reference does not have authority to read this storage because the read access overlaps an active write loan to a pending execution");
}
