const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 425X_virtual_allocator_switch_expired_view" {
    const path = "tests/feature_tests/polymorphism/425X_virtual_allocator_switch_expired_view";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference requires live backing storage",
        .file = "main.rg",
        .marker = "saved& != 1",
    });
}
