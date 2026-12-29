const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/472X_opaque_domains_shared_remainder" {
    const path = "tests/feature_tests/ownership/472X_opaque_domains_shared_remainder";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "../../_support/opaque_row/domains.rg",
        .marker = "trusted_opaque_mark_empty(source)",
    });
}
