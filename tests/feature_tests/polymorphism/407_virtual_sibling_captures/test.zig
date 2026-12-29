const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 407_virtual_sibling_captures" {
    const path = "tests/feature_tests/polymorphism/407_virtual_sibling_captures";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
