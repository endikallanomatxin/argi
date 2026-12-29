const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 404X_virtual_model_missing_origin" {
    const path = "tests/feature_tests/polymorphism/404X_virtual_model_missing_origin";
    try support.expectFrontendDiagnostic(path, .{
        .message = "does not refine the declared effects_like model",
        .file = "main.rg",
        .marker = "Virtual#(roles.Lookup)",
    });
}
