-- Only the size and alignment are public. Establishment checks them
-- again against the actual receipt before it prepares any companions.
StorageRequirements := (.size: UIntNative, .alignment: UIntNative, ._prefix: UIntNative)

storage_requirements := #(.t: Type) (.count: UIntNative) -> (
    .result: Errable#(StorageRequirements, (..out_of_memory))
) {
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
    result = ..ok(.size = total, .alignment = alignment, ._prefix = prefix)
}

-- A low-level owner of the lifetime of a typed range, independent of
-- allocation policy. Only the authenticated prefix is selectable. The
-- private count also distinguishes positions of a zero-sized type.
StorageRange := #(.t: Type) (
    ._base: RawPointer#(UInt8)
    ._count: UIntNative
    ._prefix: UIntNative
    ._state: UIntNative
)

-- Prepare the same representation as a typed allocator request. Neither
-- the reservation nor the companion state initializes any element.
-- The enclosing owner retains the release operation and its original bounds.
establish_storage_range := #(.t: Type) (
    .storage: AcquiredStorage,
    .count: UIntNative,
    .root: &Any
) -> (.range: StorageRange#(t)) {
    requirements ::= storage_requirements#(t)(.count = count)
    match requirements {
        ..error _ { abort }
        ..ok layout {
            base ::= _establish_storage(
                .address = storage._receipt.address, .extent = storage._size,
                .size = layout.size, .alignment = layout.alignment, .root = root
            ).raw
            prepared :: StorageRange#(t) = (._base = base, ._count = count, ._prefix = layout._prefix, ._state = 0)
            if layout._prefix != 0 {
                window ::= _range_window#(t)(.range = &prepared).window
                prepared._state = _prepare_storage_metadata#(t)(.window = window).state
            }
            range = ~prepared
            spent ::= ~storage
        }
    }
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

-- The grant starts after the private metadata, while the base still
-- identifies the entire reservation for selection and physical release.
_range_window := #(.t: Type) (.range: &StorageRange#(t)) -> (.window: _StorageWindow) {
    stride ::= size_of(.type = t)
    extent ::= stride * range&._count
    window = (
        .base = range&._base
        .extent = range&._prefix + extent
        .alignment = alignment_of(.type = t)
        .start = range&._base.address + range&._prefix
        .length = extent
        .token = range&._state
        .stride = stride
        .count = range&._count
    )
}

-- Select a position without claiming it contains a value. The caller
-- controls the occupancy protocol and must invalidate loans before reuse.
trusted_storage_slot := #(.t: Type) (
    .range: &StorageRange#(t),
    .index: UIntNative,
    .anchor: &Any
) -> (.reference: $&t) {
    window ::= _range_window#(t)(.range = range).window
    address ::= _reference_offset_address(
        .address = window.start, .elements = index, .element_size = window.stride
    ).result
    selected: ?UIntNative = ..some(.value = index)
    slot ::= raw_pointer#(.t: t)(.address = address).raw
    reference = _checked_storage_slot#(t)(
        .window = &window, .slot = slot, .anchor = anchor, .index = selected
    ).reference
}
