const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "463X_concurrent_alias_erased_stale" {
    const path = "tests/feature_tests/concurrency/463X_concurrent_alias_erased_stale";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
