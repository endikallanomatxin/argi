Item := (.counter: $&Int32, .digit: Int32)
drops :: Int32 = 0
implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
    self&.counter& = self&.counter& + self&.digit
    drops = drops * 10 + self&.digit
})

choose := (.a: $&Item, .b: $&Item, .left: Bool) -> (.result: $&Item) {
    if left { result = a } else { result = b }
}
transfer := (.from: $&Item, .to: $&Item) -> () { relocate(from, to) }

run := (.move_a: Bool, .to_d: Bool) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    old :: Int32 = 0
    retired :: Int32
    {
        a ::= Item($&p, 1)
        b ::= Item($&q, 2)
        c ::= Item($&old, 3)
        d ::= Item($&old, 4)
        deinit($&c)
        deinit($&d)
        -- The former occupants may expire independently of both new captures.
        relocate($&old, $&retired)
        chosen ::= choose($&a, $&b, move_a)
        target ::= choose($&d, $&c, to_d)
        transfer(chosen, target)
        if move_a {
            if target&.digit != 1 { abort }
        } else {
            if target&.digit != 2 { abort }
        }
    }
    if retired != 7 { abort }
    if p != 1 { abort }
    if q != 2 { abort }
}

main := () -> () {
    run(true, false)
    if drops != 3412 { abort }
    drops = 0
    run(false, false)
    if drops != 3421 { abort }
    drops = 0
    run(true, true)
    if drops != 3412 { abort }
    drops = 0
    run(false, true)
    if drops != 3421 { abort }
}
