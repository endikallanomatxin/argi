main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    memory ::= Memory(.ffi = $&ffi)
    page ::= PageAllocator(.memory = $&memory)
    other ::= Virtual#(Allocator)($&page)
    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            match push($&owner, .value = 1, .allocator = allocator) {
                ..error _ { abort }
                ..ok _ {}
            }
            match get_reference(&owner, .index = 0) {
                ..error _ { abort }
                ..ok saved {
                    if saved& != 1 { abort }
                    match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = other) {
                        ..error _ { abort }
                        ..ok _ {
                            match get_reference(&owner, .index = 0) {
                                ..error _ { abort }
                                ..ok current { if current& != 1 { abort } }
                            }
                        }
                    }
                }
            }
        }
    }
}
