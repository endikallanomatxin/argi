const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/463X_opaque_domain_close_before_abort" {
    const path = "tests/feature_tests/ownership/463X_opaque_domain_close_before_abort";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "main.rg",
        .marker = "trusted_opaque_mark_empty(owner)",
    });
}
