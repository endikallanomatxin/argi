const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 479_returned_selection_wait" {
    const path = "tests/feature_tests/concurrency/479_returned_selection_wait";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
