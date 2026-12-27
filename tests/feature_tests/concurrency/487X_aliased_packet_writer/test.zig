const support = @import("../../../support.zig");

pub const isolation: support.Isolation = .fixture;

test "concurrency 487X_aliased_packet_writer" {
    const path = "tests/feature_tests/concurrency/487X_aliased_packet_writer";
    try support.expectFrontendDiagnostic(path, .{
        .message = "operands alias the same storage",
        .origin = .bundled_core,
        .marker = "_execution_lend#(inputs_of#(F), result_of#(F))(",
    });
}
