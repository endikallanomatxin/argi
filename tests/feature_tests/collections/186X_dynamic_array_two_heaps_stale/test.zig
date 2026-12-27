const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "tests/feature_tests/collections/186X_dynamic_array_two_heaps_stale" {
    const path = "tests/feature_tests/collections/186X_dynamic_array_two_heaps_stale";
    try support.expectFrontendFailure(path, "reference requires live backing storage");
}
