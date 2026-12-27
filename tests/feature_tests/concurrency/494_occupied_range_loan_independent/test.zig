const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 494_occupied_range_loan_independent" {
    const path = "tests/feature_tests/concurrency/494_occupied_range_loan_independent";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
