const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 445X_opaque_population_terminal" {
    const path = "tests/feature_tests/ownership/445X_opaque_population_terminal";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage must be drained and marked empty before this effect",
        .file = "main.rg",
        .marker = "end($&q, $&alt)",
    });
}
