const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "432_acquisition_receipt_loop" {
    const path = "tests/feature_tests/types/432_acquisition_receipt_loop";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
