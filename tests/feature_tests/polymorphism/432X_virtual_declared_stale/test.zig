const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 432X_virtual_declared_stale" {
    const path = "tests/feature_tests/polymorphism/432X_virtual_declared_stale";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "ref& }",
    });
}
