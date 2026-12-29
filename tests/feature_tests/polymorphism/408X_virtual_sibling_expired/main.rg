roles := import("../../_support/virtual_roles")
main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    other :: Int32 = 3
    a ::= roles.Present(&value, &gate)
    b ::= roles.Present(&other, &gate)
    c ::= roles.Empty(0)
    first ::= Virtual#(roles.Lookup)(&a)
    second ::= Virtual#(roles.Lookup)(&b)
    third ::= Virtual#(roles.Lookup)(&c)
    pair ::= roles.Pair(first, second)
    mixed ::= roles.Pair(third, first)
    target :: Int32
    relocate(.source = $&other, .destination = $&target)
    if roles.forward(&pair) != 10 { abort }
    if roles.forward(&mixed) != 7 { abort }
}
