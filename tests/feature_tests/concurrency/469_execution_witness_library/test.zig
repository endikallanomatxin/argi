const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "469_execution_witness_library" {
    const path = "tests/feature_tests/concurrency/469_execution_witness_library";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
