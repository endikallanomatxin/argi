const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 495X_occupied_range_loan_unsplit" {
    const path = "tests/feature_tests/concurrency/495X_occupied_range_loan_unsplit";
    try support.expectFrontendDiagnostic(path, .{
        .message = "execution operands alias the same storage grant",
        .origin = .bundled_core,
        .marker = "_execution_lend#(inputs_of#(F), result_of#(F))(",
    });
}
