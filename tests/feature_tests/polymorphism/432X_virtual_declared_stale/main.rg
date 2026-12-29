roles := import("../../_support/virtual_roles")

main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    other :: Int32 = 8
    receiver ::= roles.Reordered(&gate, &other, &value)
    h ::= Virtual#(roles.Lookup)(&receiver)
    moved :: Int32
    relocate(.source = $&value, .destination = $&moved)
    _ = roles.read(&h)
}
