const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 403_virtual_model_capture_frame" {
    const path = "tests/feature_tests/polymorphism/403_virtual_model_capture_frame";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
