const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 402X_virtual_model_hidden_access" {
    const path = "tests/feature_tests/polymorphism/402X_virtual_model_hidden_access";
    try support.expectFrontendFailure(path, "does not refine the declared effects_like model");
}
