const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "460X_concurrent_alias_undeclared_view" {
    const path = "tests/feature_tests/concurrency/460X_concurrent_alias_undeclared_view";
    try support.expectFrontendFailure(path, "Virtual implementation cannot prove its declared access bounds");
}
