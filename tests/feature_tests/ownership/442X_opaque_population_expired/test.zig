const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/442X_opaque_population_expired" {
    const path = "tests/feature_tests/ownership/442X_opaque_population_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/opaque_row/row.rg",
        .marker = "self&.counter& = self&.counter& + self&.weight",
    });
}
