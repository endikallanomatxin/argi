pair := import("../../_support/range_owner")

Increment := (.target: $&UInt32)
implement Deinit#(Increment) (.deinit = (.self: $&Increment) -> () {
    self&.target& = self&.target& + 1
})

choose := (.a: $&Increment, .b: $&Increment, .flag: Bool) -> (.item: $&Increment) {
    if flag { item = a } else { item = b }
}
read := (.slot: &UInt32) -> (.value: UInt32) { value = slot& }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    attempt ::= pair.create(.left = 13, .right = 29, .ffi = $&ffi)
    match attempt {
        ..error _ { abort }
        ..ok ~values {
            local :: UInt32 = 0
            saved ::= Increment($&local)
            deinit($&saved)
            {
                slot ::= pair.get_mutable($&values, .index = 0).item
                a ::= Increment(slot)
                b ::= Increment($&local)
                selected ::= choose($&a, $&b, slot& == 13)
                relocate(selected, $&saved)
            }
            other ::= pair.get(&values, .index = 1).item
            pending ::= unwrap_or_abort(.value = async#(read)(.args = (.slot = other)))
            -- The surviving cleanup can write through the same range grant.
            deinit($&saved)
            if unwrap_or_abort(await($&pending)) != 29 { abort }
        }
    }
}
