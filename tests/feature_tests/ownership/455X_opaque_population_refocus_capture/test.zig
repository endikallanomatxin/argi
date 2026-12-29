const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/455X_opaque_population_refocus_capture" {
    const path = "tests/feature_tests/ownership/455X_opaque_population_refocus_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage must be drained and marked empty before this effect",
        .file = "main.rg",
        .marker = "relocate($&q, $&alt)",
    });
}
