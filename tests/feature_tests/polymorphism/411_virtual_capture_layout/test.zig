const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 411_virtual_capture_layout" {
    const path = "tests/feature_tests/polymorphism/411_virtual_capture_layout";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
