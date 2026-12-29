row := import("../../_support/opaque_row")

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    trusted_opaque_mark_empty(.storage = owner)
    a ::= row.Item($&counter, 3)
    row.put(owner, 0, ~a)
    row.drop_if(owner, false)
    trusted_opaque_mark_empty(owner)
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
