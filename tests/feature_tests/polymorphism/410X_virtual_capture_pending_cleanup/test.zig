const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 410X_virtual_capture_pending_cleanup" {
    const path = "tests/feature_tests/polymorphism/410X_virtual_capture_pending_cleanup";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to read this storage",
        .file = "../../_support/virtual_roles/lookup.rg",
        .marker = "gate& > 0",
    });
}
