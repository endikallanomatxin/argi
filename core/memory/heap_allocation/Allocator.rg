..out_of_memory

-- A successful reservation carries the original release capability.
-- Its address and the allocator's physical strategy are not safety effects.
_ReservationRole := (.release: $&ForeignFunctionInterface)
_reservation_effects := (
    .self: $&_ReservationRole, .size: UIntNative, .alignment: UIntNative
) -> (.result: Errable#(Allocation, (..out_of_memory))) {
    release ::= Virtual#(Deallocator)(self&.release)
    result = _allocate_c_storage(.ffi = self&.release, .deallocator = release, .size = size, .alignment = alignment)
}

Allocator#(.Provider: Type): Contract = (
    .allocate : (.self: $&Provider, .size: UIntNative, .alignment: UIntNative) -> (
        .result : Errable#(Allocation, (..out_of_memory))
    ) where {
        writes(self)
        effects_like(_reservation_effects)
        on result ..ok {
            owns(result)
            depends_on(result, self, size, alignment)
        }
        on result ..error {}

    }
)

-- Byte requests and typed element requests share selected allocator evidence.
allocate_bytes := #(.SelfType: Type: Allocator#(SelfType)) (
    .self: $&SelfType, .size: UIntNative, .alignment: UIntNative = 1
) -> (.result: Errable#(Allocation, (..out_of_memory))) {

    _require_allocation_alignment(.alignment = alignment)
    allocated ::= Allocator#().allocate(self, .size = size, .alignment = alignment)
    match allocated {
        ..error ~failure { result = ..error ~failure }
        ..ok ~payload {
            allocation ::= ~payload
            -- An abstract provider must satisfy the complete reservation before
            -- any caller writes headers, element metadata or payload bytes.
            window ::= _storage_window(.allocation = &allocation).window
            _require_window_range(
                .window = &window, .address = window.start,
                .size = size, .alignment = alignment
            )
            result = ..ok ~allocation
        }
    }
}

-- Storage and cleanup start at the same address. Cover their union even
-- when the caller can use only a prefix of the reservation.
_require_disjoint_allocations := (.first: &Allocation, .second: &Allocation) -> () {
    first_size ::= first&._storage_size
    second_size ::= second&._storage_size
    if first&._release_size > first_size { first_size = first&._release_size }
    if second&._release_size > second_size { second_size = second&._release_size }
    _require_disjoint_byte_ranges(
        .first = first&._storage.address, .first_size = first_size,
        .second = second&._storage.address, .second_size = second_size
    )
}

-- Validate the complete typed reservation before calling the provider, including
-- element bytes and companion metadata. Containers need only check their shape.
allocate := #(.t: Type, .SelfType: Type: Allocator#(SelfType)) (
    .self: $&SelfType, .count: UIntNative = 1, .preserve: ?&Allocation = ..none
) -> (.result: Errable#(Allocation, (..out_of_memory))) {

    layout ::= storage_requirements#(t)(.count = count)!
    element_size ::= size_of(.type = t)
    prefix ::= layout._prefix
    bytes ::= layout.size - prefix
    allocated ::= allocate_bytes(self, .size = layout.size, .alignment = layout.alignment)
    match allocated {
        ..error ~failure { result = ..error ~failure }
        ..ok ~allocation {
            match preserve {
                ..some existing {
                    preserved: &Allocation = existing.value
                    _require_disjoint_allocations(.first = preserved, .second = &allocation)
                }
                ..none {}
            }
            allocation._slot_extent = ..some(
                .value = _AllocationSlotExtent(.element_size = element_size, .count = count)
            )
            allocation.data.address = allocation.data.address + prefix
            allocation.size = bytes
            if prefix != 0 {
                window ::= _storage_window(.allocation = &allocation).window
                allocation._slot_state = _prepare_storage_metadata#(.t: t)(.window = window).state
            }
            result = ..ok ~allocation
        }
    }
}
