const support = @import("../../../support.zig");
const expectFrontendFailure = support.expectFrontendFailure;

pub const isolation: support.Isolation = .fixture;

test "feature_tests/polymorphism/182X_virtual_relocates_old_reference" {
    try expectFrontendFailure("tests/feature_tests/polymorphism/182X_virtual_relocates_old_reference", "reference observes an expired storage generation");
}
