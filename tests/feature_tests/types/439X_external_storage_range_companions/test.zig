const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "439X_external_storage_range_companions" {
    const path = "tests/feature_tests/types/439X_external_storage_range_companions";
    try support.expectSuccessfulBuild(path);
    try support.runExpectFailure(path);
    try support.vmExpect(path, 1, "ExecutionAborted");
}
