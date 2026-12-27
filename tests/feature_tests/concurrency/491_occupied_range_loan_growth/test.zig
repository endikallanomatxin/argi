const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 491_occupied_range_loan_growth" {
    const path = "tests/feature_tests/concurrency/491_occupied_range_loan_growth";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
