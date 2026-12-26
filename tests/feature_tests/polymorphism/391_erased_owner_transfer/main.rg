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

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .item: Item) -> (.result: Item) where {
        transfers(result, item)
        no_access()
    }
)
Cell := (.number: Int32)
implement Relay#(Cell) (
    .relay = (.self: &Cell, .item: Item) -> (.result: Item) {
        result = forward(~item)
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

main := () -> (.status_code: Int32 = 0) {
    p :: Int32 = 0
    q :: Int32 = 0
    cell ::= Cell(1)
    handle ::= Virtual#(Relay)(&cell)
    other ::= Other(2, false)
    other_handle ::= Virtual#(Relay)(&other)
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 1)
            .right = (.counter = $&q, .weight = 10)
        )
        chosen ::= take($&pair, true)
        selected ::= apply(handle, ~chosen)
        deinit(.self = $&selected)
        if p != 1 { abort }
        if q != 0 { abort }
    }
    if p != 1 { abort }
    if q != 10 { abort }

    -- A different receiver returns the other owner. Two obligations
    -- remain distinct even if both destructors access the same counter.
    {
        pair :: Pair = (
            .left = (.counter = $&p, .weight = 100)
            .right = (.counter = $&p, .weight = 1000)
        )
        selected ::= apply(other_handle, take($&pair, false))
        deinit(.self = $&selected)
        if p != 1001 { abort }
    }
    if p != 1101 { abort }
}
