-- A low-level owner of the lifetime of a typed range, independent of
-- allocation policy. Only the authenticated prefix is selectable. The
-- private count also distinguishes positions of a zero-sized type.
StorageRange := #(.t: Type) (
    ._base: RawPointer#(UInt8)
    ._count: UIntNative
)

-- Check the complete prefix before consuming the acquisition. This does
-- not initialize elements or prepare companions for partial destruction.
-- The enclosing owner retains the release operation and its original bounds.
establish_storage_range := #(.t: Type) (
    .storage: AcquiredStorage,
    .count: UIntNative,
    .root: &Any
) -> (.range: StorageRange#(t)) {
    extent ::= _reference_offset_address(
        .address = 0, .elements = count, .element_size = size_of(.type = t)
    ).result
    base ::= _establish_storage(
        .address = storage._receipt.address, .extent = storage._size,
        .size = extent, .alignment = alignment_of(.type = t), .root = root
    ).raw
    range = (._base = base, ._count = count)
    spent ::= ~storage
}

-- Retire only the temporal region. The enclosing owner is responsible for
-- emptying the range and arranging physical release exactly once.
implement#(.t: Type) Deinit#(StorageRange#(t)) (
    .deinit = (.self: $&StorageRange#(t)) -> () {
        _retire_storage(.storage = self&._base)
    }
)

-- Address for a matching low-level release. Copying it neither grants a
-- new acquisition nor transfers the range's responsibility for retirement.
storage_range_base := #(.t: Type) (.range: &StorageRange#(t)) -> (.base: RawPointer#(UInt8)) {
    base = range&._base
}

-- Select a position without claiming it contains a value. The caller
-- controls the occupancy protocol and must invalidate loans before reuse.
trusted_storage_slot := #(.t: Type) (
    .range: &StorageRange#(t),
    .index: UIntNative,
    .anchor: &Any
) -> (.reference: $&t) {
    stride ::= size_of(.type = t)
    -- Establishment already checked this product. Neither factor can change.
    extent ::= stride * range&._count
    window: _StorageWindow = (
        .base = range&._base
        .extent = extent
        .alignment = alignment_of(.type = t)
        .start = range&._base.address
        .length = extent
        .token = 0
        .stride = stride
        .count = range&._count
    )
    address ::= _reference_offset_address(
        .address = window.start, .elements = index, .element_size = stride
    ).result
    selected: ?UIntNative = ..some(.value = index)
    slot ::= raw_pointer#(.t: t)(.address = address).raw
    reference = _checked_storage_slot#(t)(
        .window = &window, .slot = slot, .anchor = anchor, .index = selected
    ).reference
}
