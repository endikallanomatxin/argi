slot := import ("../../_support/checked_slot")

Item := (.counter: $&Int32, .weight: Int32)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

Pair := (.left: Item, .right: Item)

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .item: Item) -> (.result: Item) where {
        transfers(result, item)
        no_access()
    }
)
Cell := (.number: Int32)
implement Relay#(Cell) (
    .relay = (.self: &Cell, .item: Item) -> (.result: Item) {
        result = ~item
    }
)
Other := (.number: Int32, .flag: Bool)
implement Relay#(Other) (
    .relay = (.self: &Other, .item: Item) -> (.result: Item) {
        result = ~item
    }
)

apply := (.handle: Virtual#(Relay), .item: Item) -> (.result: Item) {
    result = relay(&handle, ~item)
}

write := (.counter: $&Int32) -> () { counter& = 42 }
finish := (.work: Future#(Void)) -> () { current ::= ~work }

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    cell ::= Cell(1)
    handle ::= Virtual#(Relay)(&cell)
    other ::= Other(2, false)
    other_handle ::= Virtual#(Relay)(&other)
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 1)
            .right = (.counter = $&q, .weight = 10)
        )
        stored :: Pair
        slot.put#(Pair)($&stored, ~pair)
        selected ::= apply(handle, ~stored.left)
        other_item ::= apply(other_handle, ~stored.right)
        pending ::= unwrap_or_abort(.value = async#(write)(.args = (.counter = selected.counter)))
        -- The other destructor can run while the worker holds p.
        deinit(.self = $&other_item)
        if q != 10 { abort }
        finish(.work = ~pending)
        deinit(.self = $&selected)
    }
    if p != 43 { abort }
    if q != 10 { abort }
}
