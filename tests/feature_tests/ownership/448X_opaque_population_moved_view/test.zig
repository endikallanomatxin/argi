const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/448X_opaque_population_moved_view" {
    const path = "tests/feature_tests/ownership/448X_opaque_population_moved_view";
    try support.expectFrontendDiagnostic(path, .{
        .message = "cannot move a value from an empty slot",
        .file = "main.rg",
        .marker = "first)\n    a ::=",
    });
}
