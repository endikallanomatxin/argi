Owner := (.number: Int32)
implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})

forward_owner := (.value: Owner) -> (.result: Owner) {
    result = ~value
}

forward_borrowed := (.value: Owner) -> (.result: Owner) {
    local ::= ~value
    borrow := $&local
    result = ~borrow&
}

dispose_owner := (.value: Owner) -> () {
    local ::= ~value
}

dispose_explicitly := (.value: Owner) -> () {
    local ::= ~value
    deinit(.self = $&local)
}

main := () -> () {
    source ::= Owner(.number = 7)
    initial ::= forward_owner(.value = ~source).result
    received ::= forward_borrowed(.value = ~initial).result
    if received.number != 7 { abort }
    dispose_owner(.value = ~received)
    explicit ::= Owner(.number = 8)
    dispose_explicitly(.value = ~explicit)
}
