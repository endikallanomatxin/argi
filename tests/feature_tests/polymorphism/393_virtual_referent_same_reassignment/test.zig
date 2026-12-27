const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 393_virtual_referent_same_reassignment" {
    const path = "tests/feature_tests/polymorphism/393_virtual_referent_same_reassignment";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
