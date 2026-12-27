pair := import("../../_support/range_owner")

both := (.slot: $&UInt32, .other: $&UInt32) -> () { slot& = 21 other& = 42 }

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    first ::= pair.create(.left = 13, .right = 29, .ffi = $&ffi)
    match first {
        ..error _ { abort }
        ..ok ~left {
            second ::= pair.create(.left = 20, .right = 30, .ffi = $&ffi)
            match second {
                ..error _ { abort }
                ..ok ~right {
                    a ::= pair.get_mutable($&left, .index = 0).item
                    b ::= pair.get_mutable($&right, .index = 1).item
                    task ::= unwrap_or_abort(.value = async#(both)(.args = (.slot = a, .other = b)))
                    _ = unwrap_or_abort(await($&task))
                    if a& != 21 { abort }
                    if b& != 42 { abort }
                }
            }
        }
    }
}
