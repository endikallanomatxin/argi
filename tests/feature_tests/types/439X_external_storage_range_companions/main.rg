Item := (.counter: $&Int32, .weight: Int32)

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
    -- Just the payload fits. The stored reference also needs a companion.
    attempt ::= acquire_heap_storage(.size = size_of(.type = Item), .alignment = 8, .ffi = $&ffi)
    match attempt {
        ..error ~failure { return }
        ..ok ~item {
            slots ::= establish_storage_range#(Item)(.storage = ~item, .count = 1, .root = anchor).range
        }
    }
}
