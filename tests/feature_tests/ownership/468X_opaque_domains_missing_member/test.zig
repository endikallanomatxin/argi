const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/468X_opaque_domains_missing_member" {
    const path = "tests/feature_tests/ownership/468X_opaque_domains_missing_member";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage has no retained value to extract",
        .file = "main.rg",
        .marker = "pair ::= row.withdraw",
    });
}
