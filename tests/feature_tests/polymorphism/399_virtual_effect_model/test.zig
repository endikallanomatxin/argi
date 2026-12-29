const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 399_virtual_effect_model" {
    const path = "tests/feature_tests/polymorphism/399_virtual_effect_model";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
