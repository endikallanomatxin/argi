#if target_os("windows") {
    -- Windows retains the original reservation behind an aligned exposed range.
    -- The native adapter stores its release metadata outside that range.
    _memory_getpagesize() -> (.size: UIntNative): ExternFunction where { no_access() }
    _memory_acquire_aligned(.length: UIntNative, .alignment: UIntNative) -> (
        .address : UIntNative
    ): ExternFunction
    _memory_acquire_storage := (
        .length: UIntNative, .alignment: UIntNative, .ffi: $&ForeignFunctionInterface
    ) -> (.result: Errable#(AcquiredStorage, (..out_of_memory))) {
        assume ffi
        address ::= _memory_acquire_aligned(.length = length, .alignment = alignment).address
        #if target_pointer_bits(64) {
            if address == 18446744073709551615 {
                result = ..error(.reason = ..out_of_memory)
                return
            }
        } #else {
            if address == 4294967295 {
                result = ..error(.reason = ..out_of_memory)
                return
            }
        }
        result = ..ok(._receipt = (.address = address), ._size = length, ._alignment = alignment)
    }

    -- Callers hold custody of the reservation, including the private header
    -- used by the adapter. Release accesses no other Argi storage.
    _memory_release_aligned(.address: UIntNative, .length: UIntNative) -> (.status: Int32): ExternFunction where {
        no_access()
        isolated()
    }

}
