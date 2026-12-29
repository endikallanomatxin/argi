const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 412X_virtual_capture_layout_expired" {
    const path = "tests/feature_tests/polymorphism/412X_virtual_capture_layout_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "gate& > 0",
    });
}
