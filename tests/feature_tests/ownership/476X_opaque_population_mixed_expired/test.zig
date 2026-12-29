const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/476X_opaque_population_mixed_expired" {
    const path = "tests/feature_tests/ownership/476X_opaque_population_mixed_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "main.rg",
        .marker = "counter& != 0",
    });
}
