Item := (.counter: $&Int32, .weight: Int32)
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

run := (.flag: Bool, .owner: $&Allocation) -> () {
    i :: UIntNative = 0
    while i < 10 {
        p :: Int32 = 0
        q :: Int32 = 0
        {
            first ::= Item($&p, 3)
            second ::= Item($&q, 7)
            raw ::= raw_pointer#(.t: Item)(.address = owner&.data.address).raw
            index: ?UIntNative = ..some(.value = 0)
            destination ::= trusted_establish_allocation_slot#(.t: Item)(
                .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
            ).reference
            trusted_opaque_mark_empty(.storage = owner)
            if flag {
                trusted_opaque_move_in#(Item, Allocation)(.storage = owner, .destination = destination, .source = ~first)
            } else {
                trusted_opaque_move_in#(Item, Allocation)(.storage = owner, .destination = destination, .source = ~second)
            }
            selected ::= trusted_establish_allocation_slot#(.t: Item)(
                .allocation = owner, .slot = raw, .anchor = owner&.anchor, .index = index
            ).reference
            value ::= trusted_opaque_move_out#(Item, Allocation)(.storage = owner, .slot = selected).result
            trusted_opaque_mark_empty(.storage = owner)
            deinit(.self = $&value)
            if flag {
                if p != 3 { abort }
                if q != 0 { abort }
            } else {
                if p != 0 { abort }
                if q != 7 { abort }
            }
        }
        if p != 3 { abort }
        if q != 7 { abort }
        i = i + 1
    }
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    attempt ::= allocate#(.t: Item)(.self = $&heap, .count = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            run(true, $&owner)
            run(false, $&owner)
        }
    }
}
