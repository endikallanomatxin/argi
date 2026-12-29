row := import("../../_support/opaque_row")

drain := (.owner: $&Allocation) -> () {
    item ::= row.take(owner, 0).value
    deinit($&item)
    -- The caller supplies the remainder after selecting this member.
    trusted_opaque_mark_empty(owner)
}

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    trusted_opaque_mark_empty(.storage = owner)
    first ::= row.Item($&counter, 3)
    second ::= row.Item($&counter, 7)
    row.put(owner, 0, ~first)
    row.put(owner, 1, ~second)
    drain(owner)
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
