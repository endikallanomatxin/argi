row := import("../../_support/opaque_row")

run := (.owner: $&Allocation, .start: UIntNative) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    r :: Int32 = 0
    first ::= row.Item($&p, 3)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~first)
    second ::= row.Item($&q, 7)
    row.forward(owner, 1, ~second)
    i :: UIntNative = 0
    while i < 10 {
        row.refresh(owner, start)
        i = i + 1
    }
    third ::= row.Item($&r, 11)
    a ::= row.replace_item(owner, start, ~third).previous
    c ::= row.returned(owner, start).value
    b ::= row.take(owner, 1 - start).value
    trusted_opaque_mark_empty(.storage = owner)
    deinit($&a)
    if start == 0 {
        if p != 3 { abort }
        if q != 0 { abort }
    } else {
        if p != 0 { abort }
        if q != 7 { abort }
    }
    if r != 0 { abort }
    deinit($&c)
    if r != 11 { abort }
    deinit($&b)
    if p != 3 { abort }
    if q != 7 { abort }
}

-- Separate custody does not imply disjoint captures.
aliased := (.owner: $&Allocation) -> () {
    counter :: Int32 = 0
    left ::= row.Item($&counter, 3)
    right ::= row.Item($&counter, 7)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~left)
    row.forward(owner, 1, ~right)
    a ::= row.returned(owner, 1).value
    b ::= row.take(owner, 0).value
    trusted_opaque_mark_empty(.storage = owner)
    deinit($&a)
    deinit($&b)
    if counter != 10 { abort }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner, 0)
            run($&owner, 1)
            aliased($&owner)
        }
    }
}
