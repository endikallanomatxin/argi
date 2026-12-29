const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 415_virtual_transient_region" {
    const path = "tests/feature_tests/polymorphism/415_virtual_transient_region";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
