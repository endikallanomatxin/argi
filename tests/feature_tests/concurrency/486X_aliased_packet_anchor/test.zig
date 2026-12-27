const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 486X_aliased_packet_anchor" {
    const path = "tests/feature_tests/concurrency/486X_aliased_packet_anchor";
    try support.expectFrontendDiagnostic(path, .{
        .message = "reference does not have authority to write this storage during a pending execution",
        .file = "main.rg",
        .marker = "deinit(.self = $&second)",
    });
}
