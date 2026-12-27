const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 493X_occupied_range_loan_expired" {
    const path = "tests/feature_tests/concurrency/493X_occupied_range_loan_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference requires live backing storage",
        .file = "main.rg",
        .marker = "saved& != 42",
    });
}
