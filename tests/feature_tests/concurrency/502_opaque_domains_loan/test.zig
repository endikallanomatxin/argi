const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 502_opaque_domains_loan" {
    const path = "tests/feature_tests/concurrency/502_opaque_domains_loan";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
}
