roles := import("../../_support/virtual_roles")
main := () -> () {
    value :: Int32 = 7
    gate :: Int32 = 1
    provider ::= roles.Tagged(10, &value, 20, &gate)
    handle ::= Virtual#(roles.Lookup)(&provider)
    guard ::= roles.Guard(handle)
    moved :: Int32
    relocate(.source = $&gate, .destination = $&moved)
    deinit(.self = $&guard)
}
