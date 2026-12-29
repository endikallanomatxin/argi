-- Both implementations acquire from the C heap. Only this library decides
-- which release operation is compatible with that physical source.
_HeapSource#(.T: Type): Contract = (
    .reserve: (.self: $&T, .ffi: $&ForeignFunctionInterface, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(AcquiredStorage, (..out_of_memory))
    ) where {
        writes(self)
        writes(ffi)
        on result ..ok { acquires(result) }
        on result ..error {}
    }
)

Plain := (.calls: UIntNative)
implement _HeapSource#(Plain) (
    .reserve = (.self: $&Plain, .ffi: $&ForeignFunctionInterface, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(AcquiredStorage, (..out_of_memory))
    ) {
        self&.calls = self&.calls + 1
        result = acquire_heap_storage(.size = size, .alignment = alignment, .ffi = ffi)
    }
)
Limited := (.enabled: Bool, .calls: UIntNative)
implement _HeapSource#(Limited) (
    .reserve = (.self: $&Limited, .ffi: $&ForeignFunctionInterface, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(AcquiredStorage, (..out_of_memory))
    ) {
        self&.calls = self&.calls + 1
        if self&.enabled == false {
            result = ..error(.reason = ..out_of_memory)
            return
        }
        result = acquire_heap_storage(.size = size, .alignment = alignment, .ffi = ffi, .zeroed = true)
    }
)

_supply := (.source: $&Virtual#(_HeapSource), .ffi: $&ForeignFunctionInterface, .size: UIntNative, .alignment: UIntNative) -> (
    .result: Errable#(Allocation, (..out_of_memory))
) {
    acquired ::= reserve(.self = source, .ffi = ffi, .size = size, .alignment = alignment)
    match acquired {
        ..error ~failure { result = ..error ~failure }
        ..ok ~block {
            release ::= Virtual#(Deallocator)(ffi)
            allocation ::= establish_allocation(
                .storage = ~block, .size = size, .alignment = alignment, .deallocator = release,
                .anchor = erase_reference#(ForeignFunctionInterface)(.base = ffi).reference
            )
            result = ..ok ~allocation
        }
    }
}

Heap := (._source: Virtual#(_HeapSource), ._ffi: $&ForeignFunctionInterface)

plain_heap := (.source: $&Plain, .ffi: $&ForeignFunctionInterface) -> (.heap: Heap) {
    selected ::= Virtual#(_HeapSource)(source)
    heap = (._source = selected, ._ffi = ffi)
}

limited_heap := (.source: $&Limited, .ffi: $&ForeignFunctionInterface) -> (.heap: Heap) {
    selected ::= Virtual#(_HeapSource)(source)
    heap = (._source = selected, ._ffi = ffi)
}

implement Allocator#(Heap) (
    .allocate = (.self: $&Heap, .size: UIntNative, .alignment: UIntNative) -> (
        .result: Errable#(Allocation, (..out_of_memory))
    ) {
        source ::= self&._source
        ffi ::= self&._ffi
        result = _supply(.source = $&source, .ffi = ffi, .size = size, .alignment = alignment)
    }
)
