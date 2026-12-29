row := import("../../_support/opaque_row")

-- The second insertion carries a new token but borrows the first
-- selection's counter. Keep the two draws and their effects ordered.
exchange_twice := (.owner: $&Allocation, .item: row.Item) -> (.value: row.Item) {
    first ::= row.relay_insert_take(owner, ~item, 0).value
    next ::= row.Item(first.counter, 100)
    row.put(owner, 2, ~next)
    value = row.take(owner, 2).value
    deinit($&first)
}

main := () -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 3)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            -- An empty input does not require a fictitious old member.
            trusted_opaque_mark_empty($&owner)
            only ::= row.Item($&q, 7)
            single ::= row.relay_insert_take($&owner, ~only, 1).value
            trusted_opaque_mark_empty($&owner)
            deinit($&single)
            if q != 7 { abort }

            a ::= row.Item($&p, 1)
            row.put($&owner, 0, ~a)
            b ::= row.Item($&q, 10)
            selected ::= exchange_twice($&owner, ~b).value
            if p != 1 { abort }
            other ::= row.take($&owner, 1).value
            trusted_opaque_mark_empty($&owner)
            deinit($&other)
            if q != 17 { abort }
            deinit($&selected)
        }
    }
    if p != 101 { abort }
    if q != 17 { abort }
}
