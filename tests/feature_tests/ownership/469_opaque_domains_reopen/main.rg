row := import("../../_support/opaque_row")

-- Install the witness through the second formal, then extend the first.
replace_empty := (.target: $&Allocation, .previous: $&Allocation, .fresh: row.Item) -> () {
    trusted_opaque_mark_empty(previous)
    row.put(target, 0, ~fresh)
}

consume := (.owner: $&Allocation, .fresh: row.Item) -> () {
    replace_empty(owner, owner, ~fresh)
    value ::= row.take(owner, 0).value
    deinit($&value)
    trusted_opaque_mark_empty(owner)
}

main := () -> () {
    n :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            first ::= row.Item($&n, 1)
            consume($&owner, ~first)
            if n != 1 { abort }
            second ::= row.Item($&n, 10)
            consume($&owner, ~second)
        }
    }
    if n != 11 { abort }
}
