slot := import ("../../_support/checked_slot")

Item := (.counter: $&Int32, .weight: Int32)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

Pair := (.left: Item, .right: Item)

write := (.counter: $&Int32) -> () { counter& = 42 }
finish := (.work: Future#(Void)) -> () { current ::= ~work }

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 1)
            .right = (.counter = $&p, .weight = 10)
        )
        stored :: Pair
        slot.put#(Pair)($&stored, ~pair)
        selected ::= ~stored.left
        other_item ::= ~stored.right
        pending ::= unwrap_or_abort(.value = async#(write)(.args = (.counter = selected.counter)))
        -- Distinct owners, same borrowed storage.
        deinit(.self = $&other_item)
        finish(.work = ~pending)
        deinit(.self = $&selected)
    }
    if p != 53 { abort }
}
