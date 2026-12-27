pair := import("../../_support/range_owner")
read := (.slot: &UInt32) -> (.value: UInt32) { value = slot& }

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    attempt ::= pair.create(.left = 13, .right = 29, .ffi = $&ffi)
    match attempt {
        ..error _ { abort }
        ..ok ~values {
            a ::= pair.get(&values, .index = 0).item
            b ::= pair.get(&values, .index = 0).item
            pending ::= unwrap_or_abort(.value = async#(read)(.args = (.slot = a)))
            if b& != 13 { abort }
            if unwrap_or_abort(await($&pending)) != 13 { abort }
            target ::= pair.get_mutable($&values, .index = 0).item
            target& = 21
            if b& != 21 { abort }
        }
    }
    if pair.recovered() != 50 { abort }
}
