const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/430X_tracked_slot_transfer_expired" {
    const path = "tests/feature_tests/ownership/430X_tracked_slot_transfer_expired";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
