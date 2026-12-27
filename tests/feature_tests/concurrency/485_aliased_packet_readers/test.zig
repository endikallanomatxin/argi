const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 485_aliased_packet_readers" {
    const path = "tests/feature_tests/concurrency/485_aliased_packet_readers";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
