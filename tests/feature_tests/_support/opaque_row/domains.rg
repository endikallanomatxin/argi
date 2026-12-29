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
    x ::= returned(left, 0).value
    trusted_opaque_mark_empty(left)
    y ::= take(right, 0).value
    trusted_opaque_mark_empty(right)
    value = Pair(~x, ~y)
}
