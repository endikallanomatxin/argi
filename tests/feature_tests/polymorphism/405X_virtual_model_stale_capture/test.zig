const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 405X_virtual_model_stale_capture" {
    const path = "tests/feature_tests/polymorphism/405X_virtual_model_stale_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "gate& > 0",
    });
}
