const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 489_occupied_range_loan" {
    const path = "tests/feature_tests/concurrency/489_occupied_range_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
