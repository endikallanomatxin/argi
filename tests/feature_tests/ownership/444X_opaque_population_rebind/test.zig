const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/444X_opaque_population_rebind" {
    const path = "tests/feature_tests/ownership/444X_opaque_population_rebind";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque transfer requires a matching domain, backing and lifetime bound",
        .file = "main.rg",
        .marker = "trusted_opaque_move_in#(row.Item, Allocation)",
    });
}
