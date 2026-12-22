const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/basics/92_first_initialization" {
    const path = "tests/feature_tests/basics/92_first_initialization";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
