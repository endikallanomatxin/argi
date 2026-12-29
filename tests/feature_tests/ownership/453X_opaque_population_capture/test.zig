const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 453X_opaque_population_capture" {
    const path = "tests/feature_tests/ownership/453X_opaque_population_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage must be drained and marked empty before this effect",
        .file = "main.rg",
        .marker = "relocate($&q, $&moved)",
    });
}
