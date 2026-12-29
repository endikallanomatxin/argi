const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 426X_static_model_wrong_origin" {
    const path = "tests/feature_tests/polymorphism/426X_static_model_wrong_origin";
    try support.expectFrontendDiagnostic(path, .{
        .message = "does not refine the declared effects_like model",
        .file = "main.rg",
        .marker = "implement Relay#(Second)",
    });
}
