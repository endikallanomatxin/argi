const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "459X_concurrent_alias_unused_argument" {
    const path = "tests/feature_tests/concurrency/459X_concurrent_alias_unused_argument";
    try support.expectFrontendFailure(path, "reference does not have authority to read this storage");
}
