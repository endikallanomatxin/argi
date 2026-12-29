const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 461X_opaque_population_guard_retained" {
    const path = "tests/feature_tests/ownership/461X_opaque_population_guard_retained";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "main.rg",
        .marker = "trusted_opaque_mark_empty(owner)",
    });
}
