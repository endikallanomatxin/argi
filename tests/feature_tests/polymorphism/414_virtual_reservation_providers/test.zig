const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 414_virtual_reservation_providers" {
    const path = "tests/feature_tests/polymorphism/414_virtual_reservation_providers";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
