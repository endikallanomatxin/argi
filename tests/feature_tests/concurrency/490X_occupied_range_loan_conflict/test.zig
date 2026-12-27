const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 490X_occupied_range_loan_conflict" {
    const path = "tests/feature_tests/concurrency/490X_occupied_range_loan_conflict";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "other& = 7",
    });
}
