const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/438_conditional_opaque_owner_round_trip" {
    const path = "tests/feature_tests/ownership/438_conditional_opaque_owner_round_trip";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
