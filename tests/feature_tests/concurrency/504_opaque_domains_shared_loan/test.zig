const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/concurrency/504_opaque_domains_shared_loan" {
    const path = "tests/feature_tests/concurrency/504_opaque_domains_shared_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
