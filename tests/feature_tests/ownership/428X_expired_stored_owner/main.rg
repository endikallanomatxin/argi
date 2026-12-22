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

main := () -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    target :: Int32
    pair :: Pair = (
        .left = (.counter = $&p, .weight = 1)
        .right = (.counter = $&q, .weight = 10)
    )
    selected ::= take($&pair, false)
    deinit(.self = $&selected)
    -- Only the remaining item will read the expired capture.
    relocate(.source = $&p, .destination = $&target)
}
