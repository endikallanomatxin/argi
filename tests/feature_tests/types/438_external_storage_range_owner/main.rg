Item := (.counter: $&Int32, .weight: Int32)
implement Deinit#(Item) (
    .deinit = (.self: $&Item) -> () {
        self&.counter& = self&.counter& + self&.weight
    }
)

main := () -> () {
    match storage_requirements#(Item)(.count = 0) {
        ..error _ { abort }
        ..ok empty { if empty.size != 0 { abort } }
    }
    -- The payload product fits but its companions would overflow.
    maximum :: UIntNative = 0
    byte :: UIntNative = 0
    while byte < size_of(.type = UIntNative) {
        maximum = maximum * 256 + 255
        byte = byte + 1
    }
    match storage_requirements#(Item)(.count = maximum / size_of(.type = Item)) {
        ..ok _ { abort }
        ..error _ {}
    }

    ffi ::= ForeignFunctionInterface()
    requirements ::= storage_requirements#(Item)(.count = 2)
    match requirements {
        ..error _ { abort }
        ..ok layout {
            attempt ::= acquire_heap_storage(.size = layout.size, .alignment = layout.alignment, .ffi = $&ffi)
            match attempt {
                ..error ~failure { abort }
                ..ok ~item {
                    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
                    slots ::= establish_storage_range#(Item)(.storage = ~item, .count = 2, .root = anchor).range
                    a ::= trusted_storage_slot#(Item)(.range = &slots, .index = 1, .anchor = anchor).reference
                    tmp :: Int32 = 0
                    first ::= Item($&tmp, 3)
                    trusted_opaque_mark_empty(.storage = $&slots)
                    trusted_opaque_move_in#(Item, StorageRange#(Item))(.storage = $&slots, .destination = a, .source = ~first)
                    b ::= trusted_storage_slot#(Item)(.range = &slots, .index = 1, .anchor = anchor).reference
                    value ::= trusted_opaque_move_out#(Item, StorageRange#(Item))(.storage = $&slots, .slot = b).result
                    trusted_opaque_mark_empty(.storage = $&slots)
                    deinit($&value)
                    if tmp != 3 { abort }
                    data ::= storage_range_base#(Item)(.range = &slots).base
                    release ::= Virtual#(Deallocator)($&ffi)
                    trusted_deallocate_raw(.provider = release, .data = data, .size = layout.size, .alignment = layout.alignment, .ffi = $&ffi)
                    deinit($&slots)
                }
            }
        }
    }
}
