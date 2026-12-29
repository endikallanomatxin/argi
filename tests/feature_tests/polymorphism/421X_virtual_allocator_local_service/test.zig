const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 421X_virtual_allocator_local_service" {
    const path = "tests/feature_tests/polymorphism/421X_virtual_allocator_local_service";
    try support.expectFrontendDiagnostic(path, .{
        .message = "observation depends on storage that cannot escape this function",
        .file = "main.rg",
        .marker = "from_pages :=",
    });
}
