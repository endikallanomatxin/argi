const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "456_concurrent_alias_field_recovery" {
    const path = "tests/feature_tests/concurrency/456_concurrent_alias_field_recovery";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
