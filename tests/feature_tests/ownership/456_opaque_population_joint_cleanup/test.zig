const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 456_opaque_population_joint_cleanup" {
    const path = "tests/feature_tests/ownership/456_opaque_population_joint_cleanup";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
