const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 457_opaque_population_return" {
    const path = "tests/feature_tests/ownership/457_opaque_population_return";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
