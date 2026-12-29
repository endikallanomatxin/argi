row := import("../../_support/opaque_row")

run := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    trusted_opaque_mark_empty(owner)
    row.relay_refresh(owner, false)
    trusted_opaque_mark_empty(owner)

    a ::= row.Item($&counter, 3)
    b ::= row.Item($&counter, 7)
    row.put(owner, 0, ~a)
    row.put(owner, 1, ~b)
    row.relay_refresh(owner, false)
    row.relay_refresh(owner, true)
    x ::= row.returned(owner, 0).value
    y ::= row.returned(owner, 1).value
    trusted_opaque_mark_empty(owner)
    row.refresh_if(owner, false)
    deinit($&x)
    if counter != 3 { abort }
    deinit($&y)
    if counter != 10 { abort }

    c ::= row.Item($&counter, 5)
    row.put(owner, 0, ~c)
    row.drop_if(owner, false)
    if counter != 10 { abort }
    row.drop_if(owner, true)
    trusted_opaque_mark_empty(owner)
    if counter != 15 { abort }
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
