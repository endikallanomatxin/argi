roles := import("../../_support/virtual_roles")

main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 0
    a ::= roles.Present(&value, &value)
    b ::= roles.Empty(0)
    c ::= roles.Present(&value, &gate)
    first ::= Virtual#(roles.Lookup)(&a)
    second ::= Virtual#(roles.Lookup)(&b)
    third ::= Virtual#(roles.Lookup)(&c)
    if roles.read(&first) != 7 { abort }
    if roles.read(&second) != 0 { abort }
    if roles.read(&third) != 0 { abort }
}
