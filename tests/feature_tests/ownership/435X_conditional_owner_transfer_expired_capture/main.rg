Item := (.counter: $&Int32, .digit: Int32)
implement Deinit#(Item) (.deinit = (.self: $&Item) -> () {
    self&.counter& = self&.counter& + self&.digit
})

choose := (.a: $&Item, .b: $&Item, .left: Bool) -> (.result: $&Item) {
    if left { result = a } else { result = b }
}
transfer := (.from: $&Item, .to: $&Item) -> () { relocate(from, to) }

run := (.flag: Bool) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    retired :: Int32
    {
        a ::= Item($&p, 1)
        b ::= Item($&q, 2)
        c ::= Item($&p, 3)
        d ::= Item($&q, 4)
        deinit($&c)
        deinit($&d)
        chosen ::= choose($&a, $&b, flag)
        target ::= choose($&d, $&c, flag)
        transfer(chosen, target)
        -- Only the moved item will use the expired capture, in its destructor.
        if flag { relocate($&p, $&retired) } else { relocate($&q, $&retired) }
    }
}

main := () -> () { run(true) }
