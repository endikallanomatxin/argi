const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/concurrency/506_opaque_population_mixed_loan" {
    const path = "tests/feature_tests/concurrency/506_opaque_population_mixed_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
