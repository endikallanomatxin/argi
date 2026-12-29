const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 509_virtual_executor_contract" {
    const path = "tests/feature_tests/concurrency/509_virtual_executor_contract";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
