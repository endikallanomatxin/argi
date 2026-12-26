-- Every implementation checks this low-level precondition before acquiring
-- storage. A zero or non-power-of-two alignment is a programming error.
_require_allocation_alignment := (.alignment: UIntNative) -> () {
    if alignment == 0 { abort }
    remaining ::= alignment

    while remaining % 2 == 0 {
        remaining = remaining / 2
    }

    if remaining != 1 { abort }
}

-- Explicit trusted establishment into raw storage. Callers must prove bounds,
-- alignment, and initialization before reading; an Allocation alone cannot.
_trusted_allocation_byte_ro := (.allocation: &Allocation, .offset: UIntNative) -> (
    .reference : &UInt8
) {
    address ::= _reference_offset_address(
        .address = allocation&.data.address, .elements = offset, .element_size = 1
    ).result
    raw ::= raw_pointer#(.t: UInt8)(.address = address).raw
    mutable ::= trusted_establish_allocation_slot#(.t: UInt8)(
        .allocation = allocation, .slot = raw, .anchor = allocation&.anchor
    ).reference
    reference = read_reference#(.t: UInt8)(.base = mutable).reference
}

_trusted_allocation_byte_rw := (.allocation: $&Allocation, .offset: UIntNative) -> (
    .reference : $&UInt8
) {
    address ::= _reference_offset_address(
        .address = allocation&.data.address, .elements = offset, .element_size = 1
    ).result
    raw ::= raw_pointer#(.t: UInt8)(.address = address).raw
    reference = trusted_establish_allocation_slot#(.t: UInt8)(
        .allocation = allocation, .slot = raw, .anchor = allocation&.anchor
    ).reference
}

-- Safety combines the allocation's owned-root dependency with its region
-- anchor. The slot address itself is raw and makes no initialization claim.
-- Runtime guards check alignment and both the declared and authenticated
-- byte extents. The allocator proves the physical region at establishment;
-- callers cannot expand it by editing the public receipt fields.
-- An explicit index retains the selected logical position and must agree with
-- the address. An omitted index is raw establishment, without slot identity.
trusted_establish_allocation_slot := #(.t: Type) (
    .allocation : &Allocation,
    .slot       : RawPointer#(.t: t),
    .anchor     : &Any,
    .index      : ?UIntNative         = ..none
) -> (.reference: $&t) {
    window ::= _storage_window(.allocation = allocation).window
    reference = _checked_storage_slot#(t)(
        .window = &window, .slot = slot, .anchor = anchor, .index = index
    ).reference
}

-- All ordinary range owners use the same checked gate. Read the
-- selected window once. Its authentic base supplies the provenance.
_checked_storage_slot := #(.t: Type) (
    .window: &_StorageWindow, .slot: RawPointer#(t), .anchor: &Any, .index: ?UIntNative
) -> (.reference: $&t) {
    _require_window_range(
        .window     = window
        .address    = slot.address
        .size       = size_of(.type = t)
        .alignment  = alignment_of(.type = t)
    )
    match index {
        ..some selection {
            _require_window_index#(.t: t)(
                .window = window, .index = selection.value
            )
            expected ::= _reference_offset_address(
                .address      = window&.start
                .elements     = selection.value
                .element_size = size_of(.type = t)
            ).result
            if slot.address != expected { abort }
        }
        ..none {}
    }
    reference = _select_storage#(.t: t)(
        .window = window&
        .slot = slot
        .anchor = anchor
        .index = index
    ).reference
}

-- Only the checked range selector may interpret these execution operands.
-- The caller establishes containment and index agreement before selection.
_select_storage := #(.t: Type) (
    .window: _StorageWindow, .slot: RawPointer#(.t: t), .anchor: &Any, .index: ?UIntNative
) -> (.reference: $&t) {
    reference = __trusted_reference_from_address#(.to: $&t)(.address = slot.address)
}

-- Range validation grants bytes only. It never asserts initialized contents
-- or publishes a reference, so checked slot selection can share these guards.
_require_window_range := (
    .window: &_StorageWindow, .address: UIntNative, .size: UIntNative, .alignment: UIntNative
) -> () {
    _require_storage_range(
        .storage = window&.base, .extent = window&.extent,
        .address = address, .size = size
    )
    _require_byte_subrange(
        .base = window&.start, .extent = window&.length,
        .address = address, .size = size
    )
    if alignment == 0 { abort }
    if address % alignment != 0 { abort }
}

-- Byte extents cannot bound zero-sized slots. Typed requests retain their
-- logical count privately; raw byte allocations have no such logical extent.
-- Nonzero reinterpretations still use the checked physical byte range.
_require_window_index := #(.t: Type) (.window: &_StorageWindow, .index: UIntNative) -> () {
    element_size ::= size_of(.type = t)
    -- An untyped window has zero stride and zero count. No zero-sized
    -- position can pass its count check.
    if window&.stride == element_size {
        if index >= window&.count { abort }
    } else {
        if element_size == 0 { abort }
    }
}
