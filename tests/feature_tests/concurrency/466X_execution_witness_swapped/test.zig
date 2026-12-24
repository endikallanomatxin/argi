const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "466X_execution_witness_swapped" {
    const path = "tests/feature_tests/concurrency/466X_execution_witness_swapped";
    try support.expectFrontendFailure(path, "execution requires a matching live witness and storage authority");
}
