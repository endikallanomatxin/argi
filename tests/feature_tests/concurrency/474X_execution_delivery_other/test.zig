const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 474X_execution_delivery_other" {
    const path = "tests/feature_tests/concurrency/474X_execution_delivery_other";
    try support.expectFrontendFailure(path, "reference does not have authority to read this storage");
}
