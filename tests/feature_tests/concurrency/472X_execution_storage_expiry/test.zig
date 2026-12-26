const support = @import("../../../support.zig");
pub const isolation: support.Isolation = .fixture;

test "472X_execution_storage_expiry" {
    try support.expectFrontendFailure("tests/feature_tests/concurrency/472X_execution_storage_expiry", "storage cannot expire while an execution still borrows it");
}
