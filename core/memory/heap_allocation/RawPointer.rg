RawPointer := #(.t: Type) (
    .address : UIntNative
)

implement#(.t: Type) ImplicitlyCopyable#(RawPointer#(.t: t)) ()

raw_pointer := #(.t: Type) (.address: UIntNative) -> (.raw: RawPointer#(.t: t)) {
    raw = (.address = address)
}

-- Check that the selected byte interval lies inside an explicit extent.
-- Subtraction after the lower-bound check avoids wrapping either end.
_require_byte_subrange := (
    .base: UIntNative, .extent: UIntNative, .address: UIntNative, .size: UIntNative
) -> () {
    if base == 0 and extent != 0 { abort }
    if base + extent < base { abort }
    if address < base { abort }
    offset ::= address - base
    if offset > extent { abort }
    if size > extent - offset { abort }
}

erase_reference := #(.t: Type) (.base: &t) -> (.reference: &Any) {
    reference = trusted_reinterpret_reference#(.from: t, .to: Any)(.base = base).reference
}

erase_mutable_reference := #(.t: Type) (.base: $&t) -> (.reference: &Any) {
    readonly ::= read_reference#(.t: t)(.base = base).reference
    reference = trusted_reinterpret_reference#(.from: t, .to: Any)(.base = readonly).reference
}

-- The caller must ensure that raw addresses a live, aligned t whose lifetime
-- is bounded by root. This operation borrows root; it does not create one.
trusted_establish_inherited_reference := #(.t: Type) (.raw: RawPointer#(.t: t), .root: &Any) -> (
    .reference : $&t
) {
    reference = __trusted_reference_from_address#(.to: $&t)(.address = raw.address)
}

-- Incorporates newly acquired physical storage into an existing temporal
-- domain. Unlike ordinary raw alias establishment, this consumes the unique
-- StorageCapability carried by the physical address.
trusted_establish_inherited_storage := (.address: UIntNative, .root: &Any) -> (
    .raw : RawPointer#(.t: UInt8)
) {
    raw = raw_pointer#(.t: UInt8)(.address = address).raw
}

-- Prevent arithmetic wrap before establishing an offset reference. The caller
-- still proves that the resulting element belongs to the same physical
-- allocation and generation. A lifetime dependency alone cannot prove this.
_reference_offset_address := (
    .address: UIntNative, .elements: UIntNative, .element_size: UIntNative
) -> (.result: UIntNative) {
    offset ::= elements * element_size

    if element_size != 0 and offset / element_size != elements { abort }

    result = address + offset

    if result < address { abort }
}

-- Check two already bounded byte ranges. Subtract the ordered starts
-- so the check never needs to construct an overflowing end address.
-- Empty byte ranges do not establish separation of logical slots.
_require_disjoint_byte_ranges := (
    .first: UIntNative, .first_size: UIntNative,
    .second: UIntNative, .second_size: UIntNative
) -> () {
    if first_size == 0 or second_size == 0 { return }
    if first <= second {
        if first_size > second - first { abort }
    } else {
        if second_size > first - second { abort }
    }
}

trusted_reference_offset := #(.t: Type) (.base: &t, .elements: UIntNative) -> (.reference: &t) {
    -- Address conversion is infallible. Keep this policy local so the helper
    -- also works inside compile-time execution without runtime globals.

    address ::= _reference_offset_address(
        .address      = base | convert#(.to: UIntNative)(_)
        .elements     = elements
        .element_size = size_of(.type = t)
    ).result
    reference = __trusted_reference_from_address#(.to: &t)(.address = address)
}

trusted_reinterpret_reference := #(.from: Type, .to: Type) (.base: &from) -> (.reference: &to) {

    reference = __trusted_reference_from_address#(.to: &to)(
        .address = [base | convert#(.to: UIntNative)(_)]
    )
}

read_reference := #(.t: Type) (.base: $&t) -> (.reference: &t) {

    reference = __trusted_reference_from_address#(.to: &t)(
        .address = [base | convert#(.to: UIntNative)(_)]
    )
}

trusted_mutable_reinterpret_reference := #(.from: Type, .to: Type) (.base: $&from) -> (
    .reference : $&to
) {

    reference = __trusted_reference_from_address#(.to: $&to)(
        .address = [base | convert#(.to: UIntNative)(_)]
    )
}

trusted_mutable_reference_offset := #(.t: Type) (.base: $&t, .elements: UIntNative) -> (
    .reference : $&t
) {

    address ::= _reference_offset_address(
        .address      = base | convert#(.to: UIntNative)(_)
        .elements     = elements
        .element_size = size_of(.type = t)
    ).result
    reference = __trusted_reference_from_address#(.to: $&t)(.address = address)
}

-- Consume authorization for the range and open a distinct temporal domain
-- dependent on root. This does not initialize bytes or choose a deallocator.
-- Trusted callers must supply the extent belonging to this address. The
-- granted prefix cannot include padding hidden by the acquisition provider.
_establish_storage := (
    .address: UIntNative, .extent: UIntNative, .size: UIntNative, .alignment: UIntNative, .root: &Any
) -> (.raw: RawPointer#(.t: UInt8)) {
    _require_allocation_alignment(.alignment = alignment)
    _require_byte_subrange(.base = address, .extent = extent, .address = address, .size = size)
    if address % alignment != 0 { abort }
    raw = raw_pointer#(.t: UInt8)(.address = address).raw
}

-- Require a live storage observation and its parent dependencies.
-- This checks no byte range and grants no right to read, write or retire.
_require_live_storage := (.storage: RawPointer#(.t: UInt8)) -> () {}

_require_storage_range := (
    .storage: RawPointer#(.t: UInt8), .extent: UIntNative, .address: UIntNative, .size: UIntNative
) -> () {
    _require_live_storage(.storage = storage)
    _require_byte_subrange(.base = storage.address, .extent = extent, .address = address, .size = size)
}

-- End the selected temporal region after its contents have been removed.
-- Physical release is a separate operation chosen by the provider.
_retire_storage := (.storage: RawPointer#(.t: UInt8)) -> () {}
