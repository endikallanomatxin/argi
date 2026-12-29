const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "ownership 451_opaque_population_extend" {
    const path = "tests/feature_tests/ownership/451_opaque_population_extend";
    try support.expectSuccessfulBuild(path);
    try support.runExpect(path, 0);
    try support.vmExpect(path, 0, null);
}
