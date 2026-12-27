const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 492X_occupied_range_loan_fresh_lookup" {
    const path = "tests/feature_tests/concurrency/492X_occupied_range_loan_fresh_lookup";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "alias& = 2",
    });
}
