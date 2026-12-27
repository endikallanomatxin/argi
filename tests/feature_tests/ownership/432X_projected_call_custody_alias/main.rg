Item := (.digit: Int32)
Holder := (.item: Item)

implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {}
)

read_after := (.holder: $&Holder, .item: $&Item) -> (.result: Int32) {
    deinit(.self = item)
    result = holder&.item.digit
}

forward := (.holder: $&Holder, .item: $&Item) -> (.result: Int32) {
    result = read_after(.holder = holder, .item = item)
}

main := () -> (.status_code: Int32 = 0) {
    holder :: Holder = (.item = (.digit = 4))
    saved ::= $&holder.item
    status_code = forward(.holder = $&holder, .item = saved)
}
