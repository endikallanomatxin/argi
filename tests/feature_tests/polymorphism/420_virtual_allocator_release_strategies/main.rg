Provider := (.calls: UIntNative, .unrelated: $&ForeignFunctionInterface, .access: $&ForeignFunctionInterface)
implement Allocator#(Provider) (
    .service = capture(self.access)
    .allocate = (.self: $&Provider, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(Allocation, (..out_of_memory))
    ) {
        self&.calls = self&.calls + 1
        heap ::= CAllocator(.ffi = self&.access)
        result = allocate_bytes(.self = $&heap, .size = size, .alignment = alignment)
    }
)

request := (.h: $&Virtual#(Allocator)) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    result = allocate_bytes(.self = h, .size = 37)
}

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    m ::= Memory(.ffi = $&ffi)
    a ::= from_heap($&ffi)
    b ::= from_pages($&m)
    match a {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
    match b {
        ..error _ { abort }
        ..ok ~owner { deinit(.self = $&owner) }
    }
}

from_heap := (.ffi: $&ForeignFunctionInterface) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    c ::= Provider(0, ffi, ffi)
    h ::= Virtual#(Allocator)($&c)
    result = request($&h)
    if c.calls != 1 { abort }
}

from_pages := (.memory: $&Memory) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    p ::= PageAllocator(.memory = memory)
    h ::= Virtual#(Allocator)($&p)
    result = request($&h)
}
