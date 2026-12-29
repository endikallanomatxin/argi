const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 406X_virtual_model_suspended_capture" {
    const path = "tests/feature_tests/polymorphism/406X_virtual_model_suspended_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to read this storage",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "gate& > 0",
    });
}
