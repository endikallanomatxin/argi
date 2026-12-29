const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 400X_virtual_model_wrong_origin" {
    const path = "tests/feature_tests/polymorphism/400X_virtual_model_wrong_origin";
    try support.expectFrontendFailure(path, "does not refine the declared effects_like model");
}
