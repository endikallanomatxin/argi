s := import("../../_support/returned_selection")

main := () -> (.status_code: Int32 = 0) {
    ffi ::= ForeignFunctionInterface()
    provider ::= ThreadedExecutor(.ffi = $&ffi)
    assume executor ::= Virtual#(Executor)($&provider)
    cell ::= s.Cell(1)
    handle ::= Virtual#(s.Relay)(&cell)
    heap :: CAllocator = (.ffi = $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    attempt ::= DynamicArray#(Int32)(.allocator = allocator, .capacity = 1)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            count :: UIntNative = 0
            while count < 8 {
                match push($&owner, .value = 1, .allocator = allocator) {
                    ..error _ { abort }
                    ..ok _ {}
                }
                match get_mutable_reference($&owner, .index = count) {
                    ..error _ { abort }
                    ..ok saved {
                        target ::= s.apply(handle, saved)
                        pending ::= unwrap_or_abort(.value = async#(s.write)(.args = (.slot = target)))
                        _ = unwrap_or_abort(await($&pending))
                        match get_mutable_reference($&owner, .index = count) {
                            ..error _ { abort }
                            ..ok alias { if alias& != 42 { abort } }
                        }
                        if saved& != 42 { abort }
                    }
                }
                count = count + 1
            }
        }
    }
}
