const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 420_virtual_allocator_release_strategies" {
    const path = "tests/feature_tests/polymorphism/420_virtual_allocator_release_strategies";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
