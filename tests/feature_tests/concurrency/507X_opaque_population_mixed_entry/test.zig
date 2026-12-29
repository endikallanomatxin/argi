const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/concurrency/507X_opaque_population_mixed_entry" {
    const path = "tests/feature_tests/concurrency/507X_opaque_population_mixed_entry";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to read this storage because the read access overlaps an active write loan to a pending execution",
        .file = "../../_support/opaque_row/row.rg",
        .marker = "& + self&.weight",
    });
}
