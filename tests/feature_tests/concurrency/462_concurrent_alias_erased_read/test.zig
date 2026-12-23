const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "462_concurrent_alias_erased_read" {
    const path = "tests/feature_tests/concurrency/462_concurrent_alias_erased_read";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
