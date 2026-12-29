main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    p ::= PageAllocator(.memory = $&m)
    h ::= Virtual#(Allocator)($&p)
    expired :: ForeignFunctionInterface
    relocate(.source = $&ffi, .destination = $&expired)
    a ::= Allocator#().allocate(.self = $&h, .size = 1, .alignment = 1)
    -- No cleanup edge can supply the missing acquisition check.
    abort
}
