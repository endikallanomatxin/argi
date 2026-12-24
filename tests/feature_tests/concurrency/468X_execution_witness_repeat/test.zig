const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "468X_execution_witness_repeat" {
    const path = "tests/feature_tests/concurrency/468X_execution_witness_repeat";
    try support.expectFrontendFailure(path, "cannot move a value from an empty slot");
}
