RejectingAllocator := (.attempts: UIntNative)

implement Allocator#(RejectingAllocator) (
    .allocate = (.self: $&RejectingAllocator, .size: UIntNative, .alignment: UIntNative = 1) -> (
        .result: Errable#(Allocation, (..out_of_memory))
    ) {
        self&.attempts = self&.attempts + 1
        result = ..error(.reason = ..out_of_memory)
    }
)

read := (.p: &UIntNative) -> (.n: UIntNative) { n = p& }
forward := (.p: &UIntNative) -> (.n: UIntNative) { n = read(.p = p) }

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    provider ::= RejectingAllocator(0)
    failing ::= Virtual#(Allocator)($&provider)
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
                    match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = failing) {
                        ..ok _ { abort }
                        ..error _ {
                            if provider.attempts != 1 { abort }
                            if forward(.p = saved) != 1 { abort }
                        }
                    }
                }
            }
        }
    }
}
