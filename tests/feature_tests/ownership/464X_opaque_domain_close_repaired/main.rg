row := import("../../_support/opaque_row")

seal := (.owner: $&Allocation) -> () { trusted_opaque_mark_empty(owner) }

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    trusted_opaque_mark_empty(owner)
    first ::= row.Item($&counter, 1)
    row.put(owner, 0, ~first)
    -- A later drain cannot justify an earlier claim.
    seal(owner)
    a ::= row.take(owner, 0).value
    deinit($&a)
    trusted_opaque_mark_empty(owner)
    if counter != 1 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner { run($&owner) }
    }
}
