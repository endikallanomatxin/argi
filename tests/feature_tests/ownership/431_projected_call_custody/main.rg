Item := (.digit: Int32)
Holder := (.item: Item)
drops :: Int32 = 0

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        drops = drops * 10 + self&.digit
    }
)

read_after := (.holder: $&Holder, .item: $&Item) -> (.result: Int32) {
    deinit(.self = item)
    result = holder&.item.digit
}

forward := (.holder: $&Holder, .item: $&Item) -> (.result: Int32) {
    result = read_after(.holder = holder, .item = item)
}

read_before := (.item: $&Item, .holder: $&Holder) -> (.result: Int32) {
    result = holder&.item.digit
    deinit(.self = item)
}

main := () -> (.status_code: Int32 = 0) {
    {
        first :: Holder = (.item = (.digit = 4))
        second :: Holder = (.item = (.digit = 2))
        value ::= forward(.holder = $&first, .item = $&second.item)
        if value != 4 { abort }
        if drops != 2 { abort }
    }
    if drops != 24 { abort }
    {
        third :: Holder = (.item = (.digit = 6))
        saved ::= $&third.item
        value ::= read_before(.item = saved, .holder = $&third)
        if value != 6 { abort }
        if drops != 246 { abort }
    }
    if drops != 246 { abort }
}
