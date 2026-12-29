const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 423X_virtual_allocator_expired_release" {
    const path = "tests/feature_tests/polymorphism/423X_virtual_allocator_expired_release";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .origin = .bundled_core,
        .marker = "_release_c_storage(.address = data.address",
    });
}
