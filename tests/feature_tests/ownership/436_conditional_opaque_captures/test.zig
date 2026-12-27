const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/436_conditional_opaque_captures" {
    const path = "tests/feature_tests/ownership/436_conditional_opaque_captures";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
