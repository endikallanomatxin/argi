const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 496X_occupied_range_loan_conditional_cleanup" {
    const path = "tests/feature_tests/concurrency/496X_occupied_range_loan_conditional_cleanup";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "self&.target& = self&.target& + 1",
    });
}
