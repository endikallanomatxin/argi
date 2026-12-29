-- The model describes a receiver carrying foreign authorization. A
-- direct capability has no nested capture. Neither case certifies the
-- physical block or grants permission to run cleanup on another thread.
_ReleaseRole := (.ffi: $&ForeignFunctionInterface)
_release_effects := (
    .self: $&_ReleaseRole, .data: RawPointer#(UInt8), .size: UIntNative, .alignment: UIntNative
) -> () {
    _release_c_storage(.address = data.address, .ffi = self&.ffi)
}

Deallocator#(.Receiver: Type): Contract = (
    ._deallocate : (
        .self      : Receiver,
        .data      : RawPointer#(.t: UInt8),
        .size      : UIntNative,
        .alignment : UIntNative
    ) -> () where {
        writes(self)
        effects_like(_release_effects)
    }
)

-- Invoke a low-level provider on externally supplied bounds. The caller
-- vouches for the block's validity, custody and match with this provider.
trusted_deallocate_raw := (
    .provider: Virtual#(Deallocator), .data: RawPointer#(UInt8),
    .size: UIntNative, .alignment: UIntNative, .ffi: $&ForeignFunctionInterface
) -> () {
    provider._deallocate(.data = data, .size = size, .alignment = alignment)
}
