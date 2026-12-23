const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "system 131_network_lifetime" {
    const path = "tests/feature_tests/system/131_network_lifetime";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
