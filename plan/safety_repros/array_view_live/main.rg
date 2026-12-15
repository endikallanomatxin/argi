main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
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
                }
            }
        }
    }
}
