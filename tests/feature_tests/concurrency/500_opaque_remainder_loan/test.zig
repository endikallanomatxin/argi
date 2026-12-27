const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 500_opaque_remainder_loan" {
    const path = "tests/feature_tests/concurrency/500_opaque_remainder_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
