roles := import("../../_support/virtual_roles")
main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    other :: Int32 = 3
    a ::= roles.Tagged(10, &value, 20, &gate)
    b ::= roles.Present(&other, &gate)
    first ::= Virtual#(roles.Lookup)(&a)
    second ::= Virtual#(roles.Lookup)(&b)
    pair ::= roles.Pair(first, second)
    if roles.forward(&pair) != 10 { abort }
    guard ::= roles.Guard(first)
    deinit(.self = $&guard)
    if roles.read(&first) != 7 { abort }
}
