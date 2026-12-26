const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 475_execution_delivery_refused" {
    const path = "tests/feature_tests/concurrency/475_execution_delivery_refused";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
