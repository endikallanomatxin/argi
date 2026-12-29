roles := import("../../_support/virtual_roles")

Reordered := (.key: &Int32, .source: &Int32)
implement roles.Lookup#(Reordered) (
    .item = capture(self.source)
    .gate = capture(self.key)
    .lookup = (.self: &Reordered) -> (.result: roles.Outcome) {
        if self&.source& > 0 { result = ..some self&.key } else { result = ..none }
    }
)

main := () -> () {
    value :: Int32 = 7
    receiver ::= Reordered(&value, &value)
    _ = roles.Lookup#(Reordered).lookup(.self = &receiver)
}
