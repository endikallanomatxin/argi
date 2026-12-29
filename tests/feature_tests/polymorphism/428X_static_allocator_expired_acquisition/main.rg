main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    p ::= PageAllocator(.memory = $&m)
    expired :: ForeignFunctionInterface
    relocate(.source = $&ffi, .destination = $&expired)
    a ::= Allocator#().allocate(.self = $&p, .size = 1, .alignment = 1)
    abort
}
