const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "434_external_storage_range" {
    const path = "tests/feature_tests/types/434_external_storage_range";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
