const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 488X_aliased_packet_outstanding_reader" {
    const path = "tests/feature_tests/concurrency/488X_aliased_packet_outstanding_reader";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "value = 1",
    });
}
