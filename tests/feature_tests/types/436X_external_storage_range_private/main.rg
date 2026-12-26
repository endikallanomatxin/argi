main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = $&ffi).reference
    attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = $&ffi)
    match attempt {
        ..error _ { abort }
        ..ok ~item {
            range ::= establish_storage_range#(UInt32)(.storage = ~item, .count = 2, .root = anchor).range
            range._count = 4
        }
    }
}
