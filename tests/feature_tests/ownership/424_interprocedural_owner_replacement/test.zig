const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/424_interprocedural_owner_replacement" {
    const path = "tests/feature_tests/ownership/424_interprocedural_owner_replacement";
    try support.expectSuccessfulBuild(path);
    try support.run(path);
}
