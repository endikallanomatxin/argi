const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/concurrency/505X_opaque_domains_shared_conflict" {
    const path = "tests/feature_tests/concurrency/505X_opaque_domains_shared_conflict";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to read this storage because the read access overlaps an active write loan to a pending execution",
        .file = "../../_support/opaque_row/row.rg",
        .marker = "& + self&.weight",
    });
}
