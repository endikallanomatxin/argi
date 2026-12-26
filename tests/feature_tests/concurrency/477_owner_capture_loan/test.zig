const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 477_owner_capture_loan" {
    const path = "tests/feature_tests/concurrency/477_owner_capture_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
