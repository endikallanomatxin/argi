const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/460X_opaque_population_guard_missing" {
    const path = "tests/feature_tests/ownership/460X_opaque_population_guard_missing";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage has no retained value to extract",
        .file = "main.rg",
        .marker = "relay_refresh(owner, true)",
    });
}
