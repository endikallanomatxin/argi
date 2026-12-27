const support = @import("../../../support.zig");
pub const isolation: support.Isolation = .fixture;
test "concurrency 152X_restricted_loan_stale_witness" {
    try support.expectFrontendDiagnostic("tests/feature_tests/concurrency/152X_restricted_loan_stale_witness", .{
        .message = "reference observes an expired storage generation",
        .origin = .bundled_core,
        .marker = "_execution_lend#(inputs_of#(F), result_of#(F))(",
    });
}
