row := import("../../_support/opaque_row")

run := (.owner: $&Allocation) -> () {
    trusted_opaque_mark_empty(owner)
    counter :: Int32 = 0
    a ::= row.Item($&counter, 3)
    row.put(owner, 0, ~a)
    b ::= row.take(owner, 0).value
    deinit($&b)
    row.relay_refresh(owner, false)
    row.relay_refresh(owner, true)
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
