const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/polymorphism/395_virtual_owned_outcomes" {
    const path = "tests/feature_tests/polymorphism/395_virtual_owned_outcomes";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
