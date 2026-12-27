Item := (.digit: Int32)
Holder := (.item: Item)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {}
)

read_after := (.holder: $&Holder, .item: $&Item) -> (.result: Int32) {
    deinit(.self = item)
    result = holder&.item.digit
}

main := () -> (.status_code: Int32 = 0) {
    first :: Holder = (.item = (.digit = 4))
    second :: Holder = (.item = (.digit = 2))
    saved ::= &second.item.digit
    value ::= read_after(.holder = $&first, .item = $&second.item)
    if value != 4 { abort }
    status_code = saved&
}
