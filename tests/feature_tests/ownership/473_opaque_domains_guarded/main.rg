row := import("../../_support/opaque_row")

-- Only the active arm determines how many occurrences are owed.
drain := (.last: $&Allocation, .first: $&Allocation, .second: $&Allocation, .more: Bool) -> () {
    x ::= row.take(first, 0).value
    if more {
        y ::= row.take(second, 1).value
        z ::= row.take(last, 2).value
        deinit($&y)
        deinit($&z)
    }
    deinit($&x)
    trusted_opaque_mark_empty(first)
}

via := (.owner: $&Allocation, .more: Bool) -> () {
    drain(owner, owner, owner, more)
}

main := () -> () {
    n :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            trusted_opaque_mark_empty($&owner)
            a ::= row.Item($&n, 1)
            row.put($&owner, 0, ~a)
            via($&owner, false)
            if n != 1 { abort }

            b ::= row.Item($&n, 2)
            c ::= row.Item($&n, 4)
            d ::= row.Item($&n, 8)
            row.put($&owner, 0, ~b)
            row.put($&owner, 1, ~c)
            row.put($&owner, 2, ~d)
            via($&owner, true)
        }
    }
    if n != 15 { abort }
}
