row := import("../../_support/opaque_row")

-- The index protocol belongs to the library. Every extraction transfers
-- a distinct owner, even though two of the counters coincide.
run := (.owner: $&Allocation, .start: UIntNative) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    r :: Int32 = 0
    s :: Int32 = 0
    t :: Int32 = 0
    u :: Int32 = 0
    a ::= row.Item($&p, 1)
    b ::= row.Item($&q, 2)
    c ::= row.Item($&r, 4)
    d ::= row.Item($&s, 8)
    e ::= row.Item($&t, 16)
    f ::= row.Item($&u, 32)
    g ::= row.Item($&p, 64)
    trusted_opaque_mark_empty(owner)
    row.put(owner, 0, ~a)
    row.put(owner, 1, ~b)
    row.put(owner, 2, ~c)
    row.put(owner, 3, ~d)
    row.put(owner, 4, ~e)
    row.put(owner, 5, ~f)
    row.put(owner, 6, ~g)

    first ::= row.returned(owner, start).value
    second ::= row.take(owner, 1 - start).value
    third ::= row.take(owner, 2).value
    fourth ::= row.take(owner, 3).value
    fifth ::= row.take(owner, 4).value
    sixth ::= row.take(owner, 5).value
    last ::= row.returned(owner, 6).value
    trusted_opaque_mark_empty(owner)

    -- Carry the selected values across a back edge before cleanup.
    i :: UIntNative = 0
    while i < 2 { i = i + 1 }
    deinit($&last)
    if p != 64 { abort }
    deinit($&third)
    deinit($&second)
    deinit($&fourth)
    deinit($&first)
    deinit($&sixth)
    deinit($&fifth)
    if p != 65 { abort }
    if q != 2 { abort }
    if r != 4 { abort }
    if s != 8 { abort }
    if t != 16 { abort }
    if u != 32 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 7)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner, 0)
            run($&owner, 1)
        }
    }
}
