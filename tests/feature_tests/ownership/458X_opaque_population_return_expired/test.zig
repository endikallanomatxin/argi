const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/458X_opaque_population_return_expired" {
    const path = "tests/feature_tests/ownership/458X_opaque_population_return_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/opaque_row/row.rg",
        .marker = "self&.counter& = self&.counter& + self&.weight",
    });
}
