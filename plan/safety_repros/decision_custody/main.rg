Owner := (.number: Int32)
implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})

forward_owner := (.value: Owner) -> (.result: Owner) {
    result = ~value
}

main := () -> () {
    source ::= Owner(.number = 7)
    received ::= forward_owner(.value = ~source).result
    if received.number != 7 { abort }
}
