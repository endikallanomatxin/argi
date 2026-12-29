-- The two owners cross the same call. Their domains, captured
-- dependencies and custody must all be substituted independently.
Pair := (.one: Item, .two: Item)

deposit := (.left: $&Allocation, .right: $&Allocation, .a: Item, .b: Item) -> () {
    put(left, 0, ~a)
    put(right, 0, ~b)
}

round_trip := (.left: $&Allocation, .right: $&Allocation, .a: Item, .b: Item) -> (.value: Pair) {
    trusted_opaque_mark_empty(left)
    trusted_opaque_mark_empty(right)
    deposit(left, right, ~a, ~b)
    value = withdraw(left, right).value
    trusted_opaque_mark_empty(left)
    trusted_opaque_mark_empty(right)
}

withdraw := (.left: $&Allocation, .right: $&Allocation) -> (.value: Pair) {
    x ::= returned(left, 0).value
    y ::= take(right, 0).value
    value = Pair(~x, ~y)
}

-- Parameter order deliberately differs from consumption order.
take_both := (.right: $&Allocation, .source: $&Allocation) -> (.value: Pair) {
    x ::= returned(source, 0).value
    y ::= take(right, 1).value
    trusted_opaque_mark_empty(source)
    value = Pair(~x, ~y)
}

drain_pair := (.owner: $&Allocation) -> (.value: Pair) {
    value = take_both(owner, owner).value
}

-- The caller may already have owners in this domain. The index is a
-- library decision and supplies no static proof of which owner returns.
insert_take := (.owner: $&Allocation, .fresh: Item, .index: UIntNative) -> (.value: Item) {
    put(owner, 1, ~fresh)
    value = take(owner, index).value
}

relay_insert_take := (.owner: $&Allocation, .fresh: Item, .index: UIntNative) -> (.value: Item) {
    value = insert_take(owner, ~fresh, index).value
}
