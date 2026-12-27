const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/437X_conditional_opaque_captures_expired" {
    const path = "tests/feature_tests/ownership/437X_conditional_opaque_captures_expired";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference requires live backing storage",
        .file = "main.rg",
        .marker = "self&.counter& = self&.counter& + self&.digit",
    });
}
