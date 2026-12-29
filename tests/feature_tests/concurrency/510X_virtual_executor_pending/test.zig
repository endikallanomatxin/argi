const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 510X_virtual_executor_pending" {
    const path = "tests/feature_tests/concurrency/510X_virtual_executor_pending";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "value = 2",
    });
}
