row := import("../../_support/opaque_row")

pair := (.left: $&Allocation, .right: $&Allocation) -> (.value: row.Pair) {
    x ::= row.returned(left, 0).value
    -- The following extraction cannot satisfy this earlier claim.
    trusted_opaque_mark_empty(left)
    y ::= row.take(right, 1).value
    value = row.Pair(~x, ~y)
}

via := (.owner: $&Allocation) -> (.value: row.Pair) {
    value = pair(owner, owner).value
}

main := () -> () {
    n :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            trusted_opaque_mark_empty($&owner)
            a ::= row.Item($&n, 1)
            row.put($&owner, 0, ~a)
            b ::= row.Item($&n, 10)
            row.put($&owner, 1, ~b)
            items ::= via($&owner).value
            abort
        }
    }
}
