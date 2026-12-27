const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "438_external_storage_range_owner" {
    const path = "tests/feature_tests/types/438_external_storage_range_owner";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
