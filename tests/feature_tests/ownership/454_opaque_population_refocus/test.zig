const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 454_opaque_population_refocus" {
    const path = "tests/feature_tests/ownership/454_opaque_population_refocus";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
