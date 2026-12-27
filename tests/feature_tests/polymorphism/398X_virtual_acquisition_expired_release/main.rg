sources := import ("../../_support/heap_sources")

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    first ::= sources.Plain(0)
    heap ::= sources.plain_heap($&first, $&ffi)
    allocator ::= Virtual#(Allocator)($&heap)
    attempt ::= allocate_bytes(.self = $&allocator, .size = 32, .alignment = 8)
    match attempt {
        ..error _ { abort }
        ..ok ~owner {
            target :: ForeignFunctionInterface
            relocate(.source = $&ffi, .destination = $&target)
        }
    }
}
