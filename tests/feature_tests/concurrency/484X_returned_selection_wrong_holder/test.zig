const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 484X_returned_selection_wrong_holder" {
    const path = "tests/feature_tests/concurrency/484X_returned_selection_wrong_holder";
    try support.expectFrontendDiagnostic(path, .{
        .message = "execution requires a matching live witness and storage authority",
        .file = "main.rg",
        .marker = "trusted_execution_complete(",
    });
}
