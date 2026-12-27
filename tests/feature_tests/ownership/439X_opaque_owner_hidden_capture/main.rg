Item := (.counter: $&Int32, .weight: Int32)
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

move_counter := (.p: $&Int32, .q: $&Int32) -> () { relocate(p, q) }

run := (.owner: $&Allocation) -> () {
    raw ::= raw_pointer#(.t: Item)(.address = owner&.data.address).raw
    index: ?UIntNative = ..some(.value = 0)
    destination ::= trusted_establish_allocation_slot#(.t: Item)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
    ).reference
    alt :: Int32
    tmp :: Int32 = 0
    first ::= Item($&tmp, 3)
    trusted_opaque_mark_empty(.storage = owner)
    trusted_opaque_move_in#(Item, Allocation)(.storage = owner, .destination = destination, .source = ~first)
    move_counter($&tmp, $&alt)
    selected ::= trusted_establish_allocation_slot#(.t: Item)(
        .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
    ).reference
    value ::= trusted_opaque_move_out#(Item, Allocation)(.storage = owner, .slot = selected).result
    trusted_opaque_mark_empty(.storage = owner)
    deinit(.self = $&value)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run($&owner)
        }
    }
}
