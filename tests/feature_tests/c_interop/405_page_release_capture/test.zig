const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "c_interop 405_page_release_capture" {
    const path = "tests/feature_tests/c_interop/405_page_release_capture";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
