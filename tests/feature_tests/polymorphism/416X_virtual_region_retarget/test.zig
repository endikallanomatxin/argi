const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "polymorphism 416X_virtual_region_retarget" {
    const path = "tests/feature_tests/polymorphism/416X_virtual_region_retarget";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .file = "../../_support/virtual_reservation/source.rg",
        .marker = "reserve(.self = handle)",
    });
}
