const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/467X_opaque_domains_overlap" {
    const path = "tests/feature_tests/ownership/467X_opaque_domains_overlap";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage must be drained and marked empty before this effect",
        .file = "main.rg",
        .marker = "seal(right)",
    });
}
