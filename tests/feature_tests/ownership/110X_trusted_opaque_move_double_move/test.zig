const support = @import("../../../support.zig");
const expectFrontendFailure = support.expectFrontendFailure;

pub const isolation: support.Isolation = .fixture;

test "feature_tests/ownership/110X_trusted_opaque_move_double_move" {
    try expectFrontendFailure("tests/feature_tests/ownership/110X_trusted_opaque_move_double_move", "cannot move a value from an empty slot");
}
