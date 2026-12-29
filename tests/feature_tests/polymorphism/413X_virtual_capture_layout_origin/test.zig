const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 413X_virtual_capture_layout_origin" {
    const path = "tests/feature_tests/polymorphism/413X_virtual_capture_layout_origin";
    try support.expectFrontendDiagnostic(path, .{
        .message = "cannot bind the declared observation to the same receiver role",
        .file = "main.rg",
        .marker = "Virtual#(Lookup)",
    });
}
