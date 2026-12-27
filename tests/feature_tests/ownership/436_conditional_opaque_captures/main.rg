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
    {
        first ::= Item(p, 3)
        second ::= Item(q, 7)
        target ::= Item($&old, 1)
        deinit($&target)
        chosen ::= choose($&first, $&second, flag)
        transfer(chosen, $&target)
        deinit($&target)
        if flag {
            if p& != 23 { abort }
            if q& != 30 { abort }
        } else {
            if p& != 20 { abort }
            if q& != 37 { abort }
        }
    }
    if old != 1 { abort }
    if p& != 23 { abort }
    if q& != 37 { abort }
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
    exercise(false, $&ffi)
    if pair.recovered() != 204 { abort }
}
