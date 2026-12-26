const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "437X_external_storage_range_bounds" {
    const path = "tests/feature_tests/types/437X_external_storage_range_bounds";
    try support.expectSuccessfulBuild(path);
    try support.runExpectFailure(path);
    try support.vmExpect(path, 1, "ExecutionAborted");
}
