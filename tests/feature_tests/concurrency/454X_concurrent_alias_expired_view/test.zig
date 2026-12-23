const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "454X_concurrent_alias_expired_view" {
    const path = "tests/feature_tests/concurrency/454X_concurrent_alias_expired_view";
    try support.expectFrontendFailure(path, "reference observes an expired storage generation");
}
