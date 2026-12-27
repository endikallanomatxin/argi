const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/447X_opaque_population_expired_view" {
    const path = "tests/feature_tests/ownership/447X_opaque_population_expired_view";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "main.rg",
        .marker = "counter& != a.weight",
    });
}
