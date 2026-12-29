const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 431X_static_wrong_declared_capture" {
    const path = "tests/feature_tests/polymorphism/431X_static_wrong_declared_capture";
    try support.expectFrontendDiagnostic(path, .{
        .message = "cannot bind the declared observation to the same receiver role",
        .file = "main.rg",
        .marker = "implement roles.Lookup#(Reordered)",
    });
}
