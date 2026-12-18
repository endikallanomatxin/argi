FailSecondAllocator := (.ffi: $&ForeignFunctionInterface, .attempts: UIntNative)

implement Allocator#(FailSecondAllocator) (
    .allocate = (.self: $&FailSecondAllocator, .size: UIntNative, .alignment: UIntNative = 1) -> (
        .result: Errable#(Allocation, (..out_of_memory))
    ) {
        self&.attempts = self&.attempts + 1
        if self&.attempts > 1 {
            result = ..error(.reason = ..out_of_memory)
            return
        }
        heap :: CAllocator = (.ffi = self&.ffi)
        result = Allocator#().allocate($&heap, .size = size, .alignment = alignment)
    }
)

read := (.p: &UIntNative) -> (.n: UIntNative) { n = p& }
forward := (.p: &UIntNative) -> (.n: UIntNative) { n = read(.p = p) }

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    provider ::= FailSecondAllocator(.ffi = $&ffi, .attempts = 0)
    allocator ::= Virtual#(Allocator)($&provider)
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
                    match ensure_capacity(.self = $&owner, .capacity = 1000, .allocator = allocator) {
                        ..ok _ { abort }
                        ..error _ {
                            if provider.attempts != 2 { abort }
                            if forward(.p = saved) != 1 { abort }
                        }
                    }
                }
            }
        }
    }
}
