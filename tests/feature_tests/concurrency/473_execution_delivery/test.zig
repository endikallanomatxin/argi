const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 473_execution_delivery" {
    const path = "tests/feature_tests/concurrency/473_execution_delivery";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
