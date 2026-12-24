const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "465_execution_witness_loop" {
    const path = "tests/feature_tests/concurrency/465_execution_witness_loop";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
