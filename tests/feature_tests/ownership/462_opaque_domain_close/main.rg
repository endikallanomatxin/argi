row := import("../../_support/opaque_row")

seal := (.owner: $&Allocation) -> () { trusted_opaque_mark_empty(owner) }
finish := (.owner: $&Allocation) -> () { seal(owner) }

drain := (.owner: $&Allocation) -> () {
    item ::= row.take(owner, 0).value
    deinit($&item)
    finish(owner)
}

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    finish(owner)
    a ::= row.Item($&counter, 3)
    row.put(owner, 0, ~a)
    drain(owner)
    if counter != 3 { abort }

    -- The same physical slot can hold a new occurrence.
    b ::= row.Item($&counter, 7)
    row.put(owner, 0, ~b)
    item ::= row.take(owner, 0).value
    deinit($&item)
    finish(owner)
    if counter != 10 { abort }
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
