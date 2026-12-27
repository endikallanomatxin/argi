const support = @import("../../../support.zig");
pub const isolation: support.Isolation = .fixture;
test "concurrency 151X_restricted_loan_wrong_completion" {
    try support.expectFrontendFailure("tests/feature_tests/concurrency/151X_restricted_loan_wrong_completion", "reference does not have authority to write this storage during a pending execution");
}
