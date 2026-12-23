const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "452_concurrent_alias_forwarded_view" {
    const path = "tests/feature_tests/concurrency/452_concurrent_alias_forwarded_view";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
