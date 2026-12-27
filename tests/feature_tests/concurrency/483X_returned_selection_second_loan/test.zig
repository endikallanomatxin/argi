const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 483X_returned_selection_second_loan" {
    const path = "tests/feature_tests/concurrency/483X_returned_selection_second_loan";
    try support.expectFrontendDiagnostic(path, .{
        .message = "execution requires a matching live witness and storage authority",
        .origin = .bundled_core,
        .marker = "_execution_lend#(inputs_of#(F), result_of#(F))(",
    });
}
