row := import("../../_support/opaque_row")

single := (.owner: $&Allocation) -> () {
    p :: Int32 = 0
    trusted_opaque_mark_empty(owner)
    first ::= row.Item($&p, 1)
    row.put(owner, 0, ~first)
    a ::= row.take(owner, 0).value
    deinit($&a)
    trusted_opaque_mark_empty(owner)
    if p != 1 { abort }
}

run := (.left: $&Allocation, .right: $&Allocation) -> () {
    -- The first call has already discharged its obligation.
    single(left)
    single(right)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner { run($&owner, $&owner) }
    }
}
