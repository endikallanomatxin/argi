forward := (.input: AcquiredStorage) -> (.output: AcquiredStorage) {
    output = ~input
}

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    deallocator ::= Virtual#(Deallocator)($&ffi)
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
    if size_of(.type = AcquiredStorage) != size_of(.type = UIntNative) * 3 { abort }
    i :: UIntNative = 0
    while i < 4 {
        attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = $&ffi)
        match attempt {
            ..error _ { abort }
            ..ok ~item {
                owner :: AcquiredStorage = ~item
                saved ::= $&owner
                selected ::= forward(.input = ~saved&)
                if acquired_storage_size(.storage = &selected) != 32 { abort }
                allocation ::= establish_allocation(
                    .storage = ~selected, .size = 16, .alignment = 8,
                    .deallocator = deallocator, .anchor = anchor
                )
                if allocation.size != 16 { abort }
            }
        }
        i = i + 1
    }
}
