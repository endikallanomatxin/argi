const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/439X_opaque_owner_hidden_capture" {
    const path = "tests/feature_tests/ownership/439X_opaque_owner_hidden_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage must be drained and marked empty before this effect",
        .file = "main.rg",
        .marker = "move_counter($&tmp, $&alt)",
    });
}
