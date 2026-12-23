const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "461X_virtual_unused_read_bound" {
    const path = "tests/feature_tests/concurrency/461X_virtual_unused_read_bound";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
