const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "458X_concurrent_alias_ordinary_address" {
    const path = "tests/feature_tests/concurrency/458X_concurrent_alias_ordinary_address";
    try support.expectFrontendFailure(path, "reference does not have authority to read this storage");
}
