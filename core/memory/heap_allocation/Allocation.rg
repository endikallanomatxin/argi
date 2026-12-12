-- Heap storage needs no region lifetime beyond its own root. This initialized
-- marker gives the uniform anchor field a stable lifetime without making the
-- allocator object a shared validity root for unrelated allocations.
allocation_static_anchor: UInt8 = 0

-- Logical extent retained by typed allocation requests. This describes slots,
-- never their occupancy, initialization or cleanup obligations.
_AllocationSlotExtent := (.element_size: UIntNative, .count: UIntNative)

Allocation := (
    --
    -- Contiguous allocated storage together with the deallocator required for
    -- its physical cleanup.
    --
    -- The concrete allocate operation determines its temporal facts. A heap
    -- allocation can own a fresh root, while region-backed storage can depend
    -- on a shared root without owning an individual one.
    --
    -- The nominal type does not imply ownership, element type, shape, or view
    -- semantics.
    --
    -- `Allocation` is move-only. A higher-level owner may provide its own
    -- explicit `copy()` that acquires independent storage.
    --
    .data      : RawPointer#(.t: UInt8)
    .size      : UIntNative
    .alignment : UIntNative
    -- The heap uses a static marker; arena children point at ArenaDomain.
    .anchor      : &Any
    -- Moving the owner preserves its selected release operation.
    ._deallocator : Virtual#(Deallocator)
    -- Allocator-authenticated bounds. Public receipt fields can restrict a
    -- request, but cannot enlarge this region or change the address, size,
    -- or alignment passed to physical cleanup.
    ._storage_address   : UIntNative
    ._storage_size      : UIntNative
    ._storage_alignment : UIntNative
    -- A granted prefix may be smaller than the acquisition being released.
    ._release_size : UIntNative
    ._slot_extent  : ?_AllocationSlotExtent
    ._slot_state   : UIntNative             = 0
    -- Private physical observation; it does not certify byte initialization.
    ._storage_reference: ?&UInt8 = ..none
)

-- Cleanup uses the authenticated bounds and the retained release
-- capability. Transferability depends on the current backing, anchor and
-- deallocator of this particular allocation.
implement StructurallyTransferable#(Allocation) ()

-- Library policy binds an established range to its release operation.
-- The caller certifies the physical extent and matching cleanup strategy.
trusted_establish_allocation := (
    .storage     : UIntNative,
    .size        : UIntNative,
    .alignment   : UIntNative,
    .deallocator : Virtual#(Deallocator),
    .anchor      : &Any                   = erase_reference#(.t: UInt8)(
        .base = &allocation_static_anchor
    ).reference
) -> (.allocation: Allocation) {
    data ::= _establish_storage(
        .address = storage, .extent = size, .size = size, .alignment = alignment, .root = anchor
    ).raw
    allocation = _bind_storage_release(
        .data = data, .size = size, .alignment = alignment, .deallocator = deallocator, .anchor = anchor
        .release_size = size, .release_alignment = alignment
    ).allocation
}

-- Package an already selected range. A child range selected from live
-- backing does not consume a second physical acquisition.
_bind_storage_release := (
    .data: RawPointer#(.t: UInt8), .size: UIntNative, .alignment: UIntNative,
    .deallocator: Virtual#(Deallocator), .anchor: &Any,
    .release_size: UIntNative, .release_alignment: UIntNative
) -> (.allocation: Allocation) {
    allocation = (
        .data               = data
        .size               = size
        .alignment          = alignment
        .anchor             = anchor
        ._deallocator       = deallocator
        ._storage_address   = data.address
        ._storage_size      = size
        ._storage_alignment = release_alignment
        ._release_size      = release_size
        ._slot_extent       = ..none
        ._storage_reference = _observe_allocation_storage(.raw = data, .size = size, .root = anchor)
    )
}

-- Normal establishment requires an acquisition receipt. Its private bounds
-- remain authoritative while forwarding moves the receipt. Establishment
-- consumes that receipt through the ordinary move rules.
establish_allocation := (
    .storage     : AcquiredStorage,
    .size        : UIntNative,
    .alignment   : UIntNative,
    .deallocator : Virtual#(Deallocator),
    .anchor      : &Any                   = erase_reference#(.t: UInt8)(
        .base = &allocation_static_anchor
    ).reference
) -> (.allocation: Allocation) {
    data ::= _establish_storage(
        .address = storage._address, .extent = storage._size,
        .size = size, .alignment = alignment, .root = anchor
    ).raw
    allocation = _bind_storage_release(
        .data = data, .size = size, .alignment = alignment, .deallocator = deallocator, .anchor = anchor
        .release_size = storage._size, .release_alignment = storage._alignment
    ).allocation
    -- Establishment has consumed the receipt. Hand the remaining value
    -- to lexical cleanup after its authenticated bounds have been read.
    spent_storage ::= ~storage
}

implement Deinit#(Allocation) (
    .deinit = (.self: $&Allocation) -> () {
        -- Release requires the backing lifetime, without loading the anchor.
        address ::= depend_on#(UIntNative)(.value = self&._storage_address, .on = self&.anchor).result
        data ::= raw_pointer#(.t: UInt8)(.address = address).raw
        self&._deallocator._deallocate(
            .data      = data
            .size      = self&._release_size
            .alignment = self&._storage_alignment
        )
    }
)

-- Called only after acquisition or arena range validation. This observation
-- describes backing without reading its bytes or authorizing their use.
_observe_allocation_storage := (.raw: RawPointer#(.t: UInt8), .size: UIntNative, .root: &Any) -> (.reference: ?&UInt8) {
    if size == 0 { reference = ..none; return }
    observed ::= trusted_establish_inherited_reference#(.t: UInt8)(
        .raw = raw, .root = root
    ).reference
    reference = ..some(.value = read_reference#(.t: UInt8)(.base = observed).reference)
}
