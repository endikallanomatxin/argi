const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "471X_execution_witness_unspent" {
    const path = "tests/feature_tests/concurrency/471X_execution_witness_unspent";
    try support.expectFrontendFailure(path, "implicitly dropping an execution witness");
}
