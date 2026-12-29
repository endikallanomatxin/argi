const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 422X_virtual_allocator_expired_acquisition" {
    const path = "tests/feature_tests/polymorphism/422X_virtual_allocator_expired_acquisition";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .origin = .bundled_core,
        .marker = "_memory_acquire_storage(.length",
    });
}
