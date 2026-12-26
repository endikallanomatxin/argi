const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/io/56X_native_file_address" {
    try support.expectFrontendFailure("tests/feature_tests/io/56X_native_file_address", "field '_stream_address' is private to its module");
}
