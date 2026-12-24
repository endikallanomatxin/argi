const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "467X_execution_witness_pending" {
    const path = "tests/feature_tests/concurrency/467X_execution_witness_pending";
    try support.expectFrontendFailure(path, "reference does not have authority to read this storage");
}
