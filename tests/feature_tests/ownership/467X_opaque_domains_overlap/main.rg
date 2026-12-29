row := import("../../_support/opaque_row")

seal := (.owner: $&Allocation) -> () { trusted_opaque_mark_empty(owner) }

run := (.left: $&Allocation, .right: $&Allocation) -> () {
    p :: Int32 = 0
    trusted_opaque_mark_empty(left)
    trusted_opaque_mark_empty(right)
    first ::= row.Item($&p, 1)
    row.put(left, 0, ~first)
    -- The later cleanup cannot repair this claim.
    seal(right)
    a ::= row.take(left, 0).value
    deinit($&a)
    trusted_opaque_mark_empty(left)
    if p != 1 { abort }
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
