const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 452X_opaque_population_nonempty" {
    const path = "tests/feature_tests/ownership/452X_opaque_population_nonempty";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage still contains a live value",
        .file = "main.rg",
        .marker = "trusted_opaque_mark_empty(owner)",
    });
}
