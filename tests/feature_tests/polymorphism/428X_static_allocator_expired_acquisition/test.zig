const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 428X_static_allocator_expired_acquisition" {
    const path = "tests/feature_tests/polymorphism/428X_static_allocator_expired_acquisition";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .origin = .bundled_core,
        .marker = "_memory_acquire_storage(.length",
    });
}
