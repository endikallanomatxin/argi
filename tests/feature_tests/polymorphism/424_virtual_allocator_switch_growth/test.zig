const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 424_virtual_allocator_switch_growth" {
    const path = "tests/feature_tests/polymorphism/424_virtual_allocator_switch_growth";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
