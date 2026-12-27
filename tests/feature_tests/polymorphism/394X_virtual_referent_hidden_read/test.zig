const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 394X_virtual_referent_hidden_read" {
    const path = "tests/feature_tests/polymorphism/394X_virtual_referent_hidden_read";
    try support.expectFrontendFailure(path, "cannot prove its declared access bounds");
}
