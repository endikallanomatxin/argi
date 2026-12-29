request := (.h: $&Virtual#(Allocator)) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    result = allocate_bytes(.self = h, .size = 37)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    p ::= PageAllocator(.memory = $&m)
    pages ::= Virtual#(Allocator)($&p)
    b ::= request($&pages)
    expired :: ForeignFunctionInterface
    relocate(.source = $&ffi, .destination = $&expired)
    match b {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
}
