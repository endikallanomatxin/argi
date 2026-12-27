const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 498_opaque_population_join" {
    const path = "tests/feature_tests/concurrency/498_opaque_population_join";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
