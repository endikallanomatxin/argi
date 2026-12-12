..out_of_memory

Allocator#(.Provider: Type): Contract = (
    .allocate : (.self: $&Provider, .size: UIntNative, .alignment: UIntNative) -> (
        .result : Errable#(Allocation, (..out_of_memory))
    ) where {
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
            _require_allocation_slot_range(
                .allocation = &allocation, .address = allocation.data.address,
                .size = size, .alignment = alignment
            )
            result = ..ok ~allocation
        }
    }
}

-- Check both authenticated storage extents and the extents passed to
-- cleanup. A provider still owns any effects beyond those bounds.
_require_disjoint_allocations := (.first: &Allocation, .second: &Allocation) -> () {
    if [
        [first&._storage_size != 0 or first&._release_size != 0]
        and [second&._storage_size != 0 or second&._release_size != 0]
    ] {
        -- Compare both extents against the distance between the ordered starts.
        if first&._storage.address <= second&._storage.address {
            if [
                first&._storage_size > second&._storage.address - first&._storage.address
                or first&._release_size > second&._storage.address - first&._storage.address
            ] { abort }
        } else {
            if [
                second&._storage_size > first&._storage.address - second&._storage.address
                or second&._release_size > first&._storage.address - second&._storage.address
            ] { abort }
        }
    }
}

-- Validate the complete typed reservation before calling the provider, including
-- element bytes and companion metadata. Containers need only check their shape.
allocate := #(.t: Type, .SelfType: Type: Allocator#(SelfType)) (
    .self: $&SelfType, .count: UIntNative = 1, .preserve: ?&Allocation = ..none
) -> (.result: Errable#(Allocation, (..out_of_memory))) {

    element_size ::= size_of(.type = t)
    bytes ::= element_size * count
    if element_size != 0 and bytes / element_size != count {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    metadata ::= _allocation_metadata_layout#(.t: t)().layout
    flags ::= metadata.cleanup_flags * count
    leaves ::= metadata.reference_leaves * count
    reference_bytes ::= leaves * metadata.reference_bytes
    if [
        count != 0
        and [
            flags / count != metadata.cleanup_flags
            or leaves / count != metadata.reference_leaves
        ]
    ] {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    if leaves != 0 and reference_bytes / leaves != metadata.reference_bytes {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    prefix ::= flags
    remainder ::= prefix % metadata.alignment
    if remainder != 0 {
        prefix = prefix + metadata.alignment - remainder
        if prefix < flags {
            result = ..error(.reason = ..out_of_memory)
            return
        }
    }
    prefix = prefix + reference_bytes
    if prefix < reference_bytes {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    if prefix != 0 {
        previous ::= prefix
        prefix = prefix + metadata.header_bytes
        if prefix < previous {
            result = ..error(.reason = ..out_of_memory)
            return
        }
    }
    alignment ::= alignment_of(.type = t)
    remainder = prefix % alignment
    if remainder != 0 {
        previous ::= prefix
        prefix = prefix + alignment - remainder
        if prefix < previous {
            result = ..error(.reason = ..out_of_memory)
            return
        }
    }
    total ::= prefix + bytes
    if total < prefix {
        result = ..error(.reason = ..out_of_memory)
        return
    }
    if prefix != 0 and alignment < metadata.alignment { alignment = metadata.alignment }
    allocated ::= allocate_bytes(self, .size = total, .alignment = alignment)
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
                allocation._slot_state = _prepare_storage_metadata#(.t: t)(
                    .window = (
                        .base = allocation._storage.address
                        .extent = allocation._storage_size
                        .alignment = allocation._storage_alignment
                        .start = allocation.data.address
                        .length = bytes
                        .token = allocation._slot_state
                        .stride = element_size
                        .count = count
                    )
                ).state
            }
            result = ..ok ~allocation
        }
    }
}
