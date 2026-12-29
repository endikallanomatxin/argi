const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 430X_virtual_wrong_declared_capture" {
    const path = "tests/feature_tests/polymorphism/430X_virtual_wrong_declared_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "cannot bind the declared observation to the same receiver role",
        .file = "main.rg",
        .marker = "Virtual#(roles.Lookup)",
    });
}
