const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 401X_virtual_model_signature" {
    const path = "tests/feature_tests/polymorphism/401X_virtual_model_signature";
    try support.expectFrontendFailure(path, "effects_like requires an ordinary function with the method signature");
}
