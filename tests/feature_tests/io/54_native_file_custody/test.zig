const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/io/54_native_file_custody" {
    const os = @import("builtin").os.tag;
    if (os != .linux and os != .macos) return error.SkipZigTest;
    try support.checkNativeCFixture("tests/feature_tests/io/54_native_file_custody", &.{});
}
