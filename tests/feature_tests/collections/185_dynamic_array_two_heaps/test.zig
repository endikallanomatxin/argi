const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "tests/feature_tests/collections/185_dynamic_array_two_heaps" {
    const path = "tests/feature_tests/collections/185_dynamic_array_two_heaps";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
