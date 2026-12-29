const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 408X_virtual_sibling_expired" {
    const path = "tests/feature_tests/polymorphism/408X_virtual_sibling_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "ref& }",
    });
}
