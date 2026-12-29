roles := import("../../_support/virtual_roles")

main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    other :: Int32 = 8
    receiver ::= roles.Reordered(&gate, &other, &value)
    h ::= Virtual#(roles.Lookup)(&receiver)
    moved :: Int32
    relocate(.source = $&other, .destination = $&moved)
    if roles.read(&h) != 7 { abort }

    -- Binding different roles does not require disjoint referents.
    shared ::= roles.Reordered(&value, &moved, &value)
    handle ::= Virtual#(roles.Lookup)(&shared)
    if roles.read(&handle) != 7 { abort }
}
