const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/contracts/204X_deinit_double_destruction" {
    try support.expectFrontendDiagnostic("tests/feature_tests/contracts/204X_deinit_double_destruction", .{
        .message = "cannot destroy a value in an empty slot",
        .exact = true,
        .file = "main.rg",
        .marker = "deinit($&value) -- second destruction",
    });
}
