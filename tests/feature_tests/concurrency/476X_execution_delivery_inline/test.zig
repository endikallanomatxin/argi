const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 476X_execution_delivery_inline" {
    const path = "tests/feature_tests/concurrency/476X_execution_delivery_inline";
    try support.expectFrontendFailure(path, "reference does not have authority to write this storage");
}
