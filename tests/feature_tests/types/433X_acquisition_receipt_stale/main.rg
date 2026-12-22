forward := (.input: AcquiredStorage) -> (.output: AcquiredStorage) {
    output = ~input
}

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    deallocator ::= Virtual#(Deallocator)($&ffi)
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
    attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = $&ffi)
    match attempt {
        ..error _ { abort }
        ..ok ~item {
            owner :: AcquiredStorage = ~item
            saved ::= $&owner
            selected ::= forward(.input = ~saved&)
            allocation ::= establish_allocation(
                .storage = ~selected, .size = 16, .alignment = 8,
                .deallocator = deallocator, .anchor = anchor
            )
            second ::= forward(.input = ~saved&)
        }
    }
}
