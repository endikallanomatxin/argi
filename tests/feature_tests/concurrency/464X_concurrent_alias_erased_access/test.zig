const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "464X_concurrent_alias_erased_access" {
    const path = "tests/feature_tests/concurrency/464X_concurrent_alias_erased_access";
    try support.expectFrontendFailure(path, "Virtual implementation cannot prove its declared access bounds");
}
