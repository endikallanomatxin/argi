pair := import("../../_support/range_owner")

Item := (.counter: $&UInt32, .digit: UInt32)
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.digit
    }
)

choose := (.a: $&Item, .b: $&Item, .left: Bool) -> (.result: $&Item) {
    if left { result = a } else { result = b }
}
transfer := (.from: $&Item, .to: $&Item) -> () { relocate(from, to) }

run := (.flag: Bool, .a: $&pair.Pair, .b: $&pair.Pair) -> () {
    p ::= pair.get_mutable(a, .index = 0).item
    q ::= pair.get_mutable(b, .index = 1).item
    old :: UInt32 = 0
    target ::= Item($&old, 1)
    deinit($&target)
    {
        first ::= Item(p, 3)
        second ::= Item(q, 7)
        chosen ::= choose($&first, $&second, flag)
        transfer(chosen, $&target)
    }
    -- Only the chosen owner survives. The first outcome still needs a.
    deinit(a)
    deinit($&target)
}

exercise := (.flag: Bool, .ffi: $&ForeignFunctionInterface) -> () {
    first ::= pair.create(.left = 20, .right = 29, .ffi = ffi)
    match first {
        ..error _ { abort }
        ..ok ~left {
            second ::= pair.create(.left = 13, .right = 30, .ffi = ffi)
            match second {
                ..error _ { abort }
                ..ok ~right { run(flag, $&left, $&right) }
            }
        }
    }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    exercise(true, $&ffi)
}
