const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 427X_allocator_wrong_service" {
    const path = "tests/feature_tests/polymorphism/427X_allocator_wrong_service";
    try support.expectFrontendDiagnostic(path, .{
        .message = "cannot bind the declared observation to the same receiver role",
        .file = "main.rg",
        .marker = "Virtual#(Allocator)",
    });
}
