Item := (.counter: $&Int32, .weight: Int32)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

Pair := (.left: Item, .right: Item)

take := (.source: $&Pair, .first: Bool) -> (.result: Item) {
    if first {
        result = ~source&.left
    } else {
        result = ~source&.right
    }
}

forward := (.value: Item) -> (.result: Item) { result = ~value }
pull := (.value: $&Item) -> (.result: Item) { result = ~value& }

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 1)
            .right = (.counter = $&q, .weight = 10)
        )
        saved ::= &pair.right.weight
        selected ::= forward(take($&pair, true))
        if saved& != 10 { abort }
        deinit(.self = $&selected)
        if p != 1 { abort }
        if q != 0 { abort }
    }
    if p != 1 { abort }
    if q != 10 { abort }

    -- The two captures can alias while the cleanup obligations stay distinct.
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 100)
            .right = (.counter = $&p, .weight = 1000)
        )
        selected ::= take($&pair, false)
        if pair.left.weight != 100 { abort }
        deinit(.self = $&selected)
        if p != 1001 { abort }
    }
    if p != 1101 { abort }

    -- A saved projection and its copy both designate the same field.
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 2)
            .right = (.counter = $&q, .weight = 20)
        )
        field ::= $&pair.left
        copy ::= field
        selected ::= forward(pull(copy))
        if pair.right.weight != 20 { abort }
        deinit(.self = $&selected)
        if p != 1103 { abort }
        if q != 10 { abort }
    }
    if p != 1103 { abort }
    if q != 30 { abort }
}
