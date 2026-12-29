request := (.h: $&Virtual#(Allocator)) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    result = allocate_bytes(.self = h, .size = 37)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    b ::= from_pages($&ffi)
    match b {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
}

from_pages := (.ffi: $&ForeignFunctionInterface) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    m ::= Memory(.ffi = ffi)
    p ::= PageAllocator(.memory = $&m)
    h ::= Virtual#(Allocator)($&p)
    result = request($&h)
}
