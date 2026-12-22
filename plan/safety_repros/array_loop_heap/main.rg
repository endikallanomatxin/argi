main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    attempt ::= DynamicArray#(UIntNative)(.allocator = allocator, .capacity = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            index :: UIntNative = 0
            while index < 8 {
                match push($&owner, .value = index, .allocator = allocator) {
                    ..error _ { abort }
                    ..ok _ {}
                }
                index = index + 1
            }
            match get_reference(&owner, .index = 7) {
                ..error _ { abort }
                ..ok saved {
                    if saved& != 7 { abort }
                }
            }
        }
    }
}
