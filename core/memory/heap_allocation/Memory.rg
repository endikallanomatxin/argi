_MemoryInitArgs := (.ffi: $&ForeignFunctionInterface)

-- Page mappings retain the foreign-call authorization used to acquire them.
Memory := (
    ._ffi       : $&ForeignFunctionInterface
    ._page_size : UIntNative
)

_acquire_memory := once _MemoryInitArgs -> (.result: Memory) {
    assume ffi := ffi

    result._ffi = ffi
    result._page_size = _memory_getpagesize().size

    if result._page_size == 0 { result._page_size = 4096 }
}

MemoryInitArgs: Type = _MemoryInitArgs

implement Init#(Memory, MemoryInitArgs) (
    .Result : Type = Memory

    .init = _acquire_memory
)

_memory_map_aligned := (
    .size      : UIntNative,
    .alignment : UIntNative,
    .page_size : UIntNative,
    .ffi       : $&ForeignFunctionInterface
) -> (.result: Errable#(AcquiredStorage, (..out_of_memory))) {

    assume ffi
    _require_allocation_alignment(.alignment = alignment)

    if page_size == 0 {
        result = ..error(.reason = ..out_of_memory)
        return
    }

    mapped_size ::= page_allocator_round_up(.size = size, .alignment = page_size).rounded

    if mapped_size < size or mapped_size == 0 {
        result = ..error(.reason = ..out_of_memory)
        return
    }

    result = _memory_acquire_storage(.length = mapped_size, .alignment = alignment)
}

map_pages := (.self: $&Memory, .size: UIntNative, .alignment: UIntNative) -> (
    .result : Errable#(Allocation, (..out_of_memory))
) {

    assume ffi := self&._ffi
    physical_size ::= page_allocator_round_up(
        .size = size, .alignment = self&._page_size
    ).rounded
    mapped ::= _memory_map_aligned(
        .size = size, .alignment = alignment, .page_size = self&._page_size
    )

    match mapped {
        ..error _ { result = ..error(.reason = ..out_of_memory) }
        ..ok ~storage {
            deallocator :: Virtual#(Deallocator) = Virtual#(.contract: Deallocator)(
                .value = self
            )
            allocation ::= establish_allocation(
                .storage     = ~storage
                .size        = physical_size
                .alignment   = alignment
                .deallocator = deallocator
                -- The release operation depends on the whole capability, including its FFI loan.
                .anchor = erase_reference#(Memory)(.base = self).reference
            )
            result = ..ok ~allocation
        }
    }
}

implement Deallocator#($&Memory) (
    .ffi = capture(self._ffi)
    ._deallocate = (
        .self      : $&Memory,
        .data      : RawPointer#(.t: UInt8),
        .size      : UIntNative,
        .alignment : UIntNative
    ) -> () {
        assume ffi := self&._ffi
        physical_size ::= page_allocator_round_up(
            .size = size, .alignment = self&._page_size
        ).rounded

        status ::= _memory_release_aligned(.address = data.address, .length = physical_size).status
        if status != 0 {
            abort
        }
    }
)
