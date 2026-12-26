slot := import ("../../_support/checked_slot")

Item := (.counter: $&Int32, .weight: Int32)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

Pair := (.left: Item, .right: Item)

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 1)
            .right = (.counter = $&q, .weight = 10)
        )
        stored :: Pair
        slot.put#(Pair)($&stored, ~pair)
        selected ::= ~stored.left
        deinit(.self = $&selected)
        expired :: Int32
        relocate($&q, $&expired)
    }
}
