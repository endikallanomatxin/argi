const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/449X_opaque_population_live_view" {
    const path = "tests/feature_tests/ownership/449X_opaque_population_live_view";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "main.rg",
        .marker = "trusted_opaque_mark_empty(owner)",
    });
}
