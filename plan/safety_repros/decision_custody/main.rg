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

replace_owner := (.old: Owner, .new: Owner) -> (.result: Owner) {
    local ::= ~old
    local = ~new
    result = ~local
}

replace_indirectly := (.old: Owner, .new: Owner) -> (.result: Owner) {
    local ::= ~old
    target := $&local
    target&= ~new
    result = ~target&
}

main := () -> () {
    source ::= Owner(.number = 7)
    initial ::= forward_owner(.value = ~source).result
    received ::= forward_borrowed(.value = ~initial).result
    if received.number != 7 { abort }
    dispose_owner(.value = ~received)
    former ::= Owner(.number = 8)
    next ::= Owner(.number = 9)
    explicit ::= replace_owner(.old = ~former, .new = ~next).result
    if explicit.number != 9 { abort }
    dispose_explicitly(.value = ~explicit)
    first ::= Owner(.number = 10)
    second ::= Owner(.number = 11)
    indirect ::= replace_indirectly(.old = ~first, .new = ~second).result
    if indirect.number != 11 { abort }
}
