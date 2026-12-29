const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 429_virtual_declared_captures" {
    const path = "tests/feature_tests/polymorphism/429_virtual_declared_captures";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
