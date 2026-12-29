row := import("../../_support/opaque_row")

run := (.owner: $&Allocation) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    alt :: Int32
    first ::= row.Item($&p, 1)
    second ::= row.Item($&q, 2)
    trusted_opaque_mark_empty(owner)
    row.put(owner, 0, ~first)
    row.put(owner, 1, ~second)
    row.visit_pair(owner, 1, 0)
    -- Restoring the population must retain the first selection's capture.
    relocate($&q, $&alt)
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
