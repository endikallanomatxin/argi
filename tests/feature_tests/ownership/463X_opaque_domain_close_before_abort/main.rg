row := import("../../_support/opaque_row")

seal := (.owner: $&Allocation) -> () { trusted_opaque_mark_empty(owner) }

finish := (.owner: $&Allocation) -> () { seal(owner) }

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    trusted_opaque_mark_empty(owner)
    first ::= row.Item($&counter, 1)
    row.put(owner, 0, ~first)
    -- Divergence cannot discard an earlier failed check.
    finish(owner)
    abort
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
