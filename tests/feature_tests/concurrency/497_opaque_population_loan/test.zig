const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 497_opaque_population_loan" {
    const path = "tests/feature_tests/concurrency/497_opaque_population_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
