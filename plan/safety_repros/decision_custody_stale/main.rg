Owner := (.number: Int32)
implement Deinit#(Owner) (.deinit = (.self: $&Owner) -> () {})

replace_indirectly := (.old: Owner, .new: Owner) -> (.result: Owner) {
    local ::= ~old
    target := $&local
    saved := $&local
    target&= ~new
    result = ~saved&
}

main := () -> () {
    first ::= Owner(.number = 10)
    second ::= Owner(.number = 11)
    indirect ::= replace_indirectly(.old = ~first, .new = ~second).result
    if indirect.number != 11 { abort }
}
