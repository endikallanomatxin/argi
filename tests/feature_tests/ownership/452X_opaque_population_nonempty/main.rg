row := import("../../_support/opaque_row")

store := (.owner: $&Allocation, .a: row.Item, .q: $&Int32, .extra: Bool) -> () {
    row.extend(owner, ~a, q, extra)
}

run := (.owner: $&Allocation, .extra: Bool) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    base ::= row.Item($&p, 1)
    first ::= row.Item($&q, 10)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~base)
    store(owner, ~first, $&q, extra)
    a ::= row.returned(owner, 1).value
    deinit($&a)
    -- The second insertion is still owed on the true arm.
    original ::= row.take(owner, 0).value
    trusted_opaque_mark_empty(owner)
    deinit($&original)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner, false)
            run($&owner, true)
        }
    }
}
