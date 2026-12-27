row := import("../../_support/opaque_row")

-- A second call may bind an unclaimed endpoint, but cannot change
-- the lifetime bound of a population already holding an owner.
put_with_bound := (.owner: $&Allocation, .bound: &Int32, .value: row.Item) -> () {
    raw ::= raw_pointer#(.t: row.Item)(.address = owner&.data.address + size_of(.type = row.Item)).raw
    destination ::= trusted_establish_allocation_slot#(.t: row.Item)(
        .allocation = owner, .slot = raw, .anchor = bound, .index = ..some(.value = 1)
    ).reference
    trusted_opaque_move_in#(row.Item, Allocation)(.storage = owner, .destination = destination, .source = ~value)
}

run := (.owner: $&Allocation) -> () {
    p :: Int32 = 0
    q :: Int32 = 0
    first ::= row.Item($&p, 3)
    second ::= row.Item($&q, 7)
    trusted_opaque_mark_empty(.storage = owner)
    row.put(owner, 0, ~first)
    put_with_bound(owner, &q, ~second)
    abort
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: row.Item)(.self = $&heap, .count = 2)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner)
        }
    }
}
