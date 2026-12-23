const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "453_concurrent_alias_inline_view" {
    const path = "tests/feature_tests/concurrency/453_concurrent_alias_inline_view";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
