const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 481X_returned_selection_expired" {
    const path = "tests/feature_tests/concurrency/481X_returned_selection_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "main.rg",
        .marker = "target& != 42",
    });
}
