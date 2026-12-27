const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/450_opaque_remainder_cleanup" {
    const path = "tests/feature_tests/ownership/450_opaque_remainder_cleanup";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
