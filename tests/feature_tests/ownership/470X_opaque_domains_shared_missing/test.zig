const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/470X_opaque_domains_shared_missing" {
    const path = "tests/feature_tests/ownership/470X_opaque_domains_shared_missing";
    try support.expectFrontendDiagnostic(path, .{
        .message = "opaque storage has no retained value to extract",
        .file = "main.rg",
        .marker = "items ::= row.drain_pair",
    });
}
