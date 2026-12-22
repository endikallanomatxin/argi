const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/execution/66X_comptime_argument_safety" {
    try support.expectFrontendDiagnostic("tests/feature_tests/execution/66X_comptime_argument_safety", .{
        .message = "cannot destroy a value in an empty slot",
        .exact = true,
        .file = "main.rg",
        .marker = "deinit(.self = $&owner)\n}",
    });
}
