const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "470X_execution_witness_fields" {
    const path = "tests/feature_tests/concurrency/470X_execution_witness_fields";
    try support.expectFrontendFailure(path, "execution requires a matching live witness and storage authority");
}
