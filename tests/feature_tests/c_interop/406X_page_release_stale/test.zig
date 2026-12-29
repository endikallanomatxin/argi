const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "c_interop 406X_page_release_stale" {
    const path = "tests/feature_tests/c_interop/406X_page_release_stale";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference observes an expired storage generation",
        .origin = .bundled_core,
        .marker = "_release_c_storage(.address = data.address",
    });
}
