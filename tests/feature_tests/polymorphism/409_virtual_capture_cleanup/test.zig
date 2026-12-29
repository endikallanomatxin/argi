const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 409_virtual_capture_cleanup" {
    const path = "tests/feature_tests/polymorphism/409_virtual_capture_cleanup";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
