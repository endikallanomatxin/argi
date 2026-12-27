const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 480X_returned_selection_overlap" {
    const path = "tests/feature_tests/concurrency/480X_returned_selection_overlap";
    try support.expectFrontendFailure(path, "read access overlaps an active write loan to a pending execution");
}
