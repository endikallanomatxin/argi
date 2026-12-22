const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/425_anonymous_owner_cleanup" {
    const path = "tests/feature_tests/ownership/425_anonymous_owner_cleanup";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
