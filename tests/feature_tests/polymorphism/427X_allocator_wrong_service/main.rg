Provider := (.calls: UIntNative, .unused: $&ForeignFunctionInterface, .access: $&ForeignFunctionInterface)
implement Allocator#(Provider) (
    .service = capture(self.unused)
    .allocate = (.self: $&Provider, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(Allocation, (..out_of_memory))
    ) {
        self&.calls = self&.calls + 1
        heap ::= CAllocator(.ffi = self&.access)
        result = allocate_bytes(.self = $&heap, .size = size, .alignment = alignment)
    }
)

main := () -> () {
    ffi ::= ForeignFunctionInterface()
    -- The two roles happen to alias here. The declared binding selects the other slot.
    p ::= Provider(0, $&ffi, $&ffi)
    h ::= Virtual#(Allocator)($&p)
}
