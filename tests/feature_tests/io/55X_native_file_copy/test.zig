const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/io/55X_native_file_copy" {
    try support.expectFrontendFailure("tests/feature_tests/io/55X_native_file_copy", "type 'File' cannot be copied implicitly");
}
