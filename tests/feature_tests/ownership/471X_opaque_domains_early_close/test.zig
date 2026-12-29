const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/471X_opaque_domains_early_close" {
    const path = "tests/feature_tests/ownership/471X_opaque_domains_early_close";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "main.rg",
        .marker = "trusted_opaque_mark_empty(left)",
    });
}
