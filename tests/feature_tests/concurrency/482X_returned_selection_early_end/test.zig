const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 482X_returned_selection_early_end" {
    const path = "tests/feature_tests/concurrency/482X_returned_selection_early_end";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "deinit(.self = $&witness)",
    });
}
