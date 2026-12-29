const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 511_virtual_executor_capture_frame" {
    const path = "tests/feature_tests/concurrency/511_virtual_executor_capture_frame";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
