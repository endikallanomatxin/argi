-- A different owner layout and release policy from the bundled containers.
-- Both slots are initialized together and stay occupied until destruction.
-- This zero-sized field gives public views a lifetime of their own.
_Views: Type = ()
implement Deinit#(_Views) (
    .deinit = (.self: $&_Views) -> () {}
)

Pair := (._views: _Views, ._ffi: $&ForeignFunctionInterface, ._slots: StorageRange#(UInt32))

create := (.left: UInt32, .right: UInt32, .ffi: $&ForeignFunctionInterface) -> (
    .result: Errable#(Pair, (..out_of_memory))
) {
    -- Only the first eight of the acquired bytes belong to the pair.
    attempt ::= acquire_heap_storage(.size = 32, .alignment = 8, .ffi = ffi)
    match attempt {
        ..error ~failure { result = ..error ~failure }
        ..ok ~item {
            anchor ::= erase_reference#(ForeignFunctionInterface)(.base = ffi).reference
            slots ::= establish_storage_range#(UInt32)(.storage = ~item, .count = 2, .root = anchor).range
            a ::= trusted_storage_slot#(UInt32)(.range = &slots, .index = 0, .anchor = anchor).reference
            trusted_opaque_move_in#(UInt32, StorageRange#(UInt32))(.storage = $&slots, .destination = a, .source = left)
            b ::= trusted_storage_slot#(UInt32)(.range = &slots, .index = 1, .anchor = anchor).reference
            trusted_opaque_move_in#(UInt32, StorageRange#(UInt32))(.storage = $&slots, .destination = b, .source = right)
            result = ..ok(._views = (), ._ffi = ffi, ._slots = ~slots)
        }
    }
}

get := (.self: &Pair, .index: UIntNative) -> (.item: &UInt32) {
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = self&._ffi).reference
    slot ::= trusted_storage_slot#(UInt32)(.range = &self&._slots, .index = index, .anchor = anchor).reference
    lifetime ::= erase_reference#(_Views)(.base = &self&._views).reference
    item = trusted_opaque_borrow#(UInt32)(.slot = slot, .on = lifetime).reference
}

get_mutable := (.self: $&Pair, .index: UIntNative) -> (.item: $&UInt32) {
    anchor ::= erase_reference#(ForeignFunctionInterface)(.base = self&._ffi).reference
    slot ::= trusted_storage_slot#(UInt32)(.range = &self&._slots, .index = index, .anchor = anchor).reference
    lifetime ::= erase_reference#(_Views)(.base = &self&._views).reference
    item = trusted_opaque_borrow_mutable#(UInt32)(.slot = slot, .on = lifetime).reference
}

-- Observe the contents recovered by implicit destruction.
_total :: UInt32 = 0
recovered := () -> (.sum: UInt32) { sum = _total }

implement Deinit#(Pair) (
    .deinit = (.self: $&Pair) -> () {
        anchor ::= erase_reference#(ForeignFunctionInterface)(.base = self&._ffi).reference
        -- End the loans before extracting either value.
        deinit(.self = $&self&._views)
        -- Both fields are live and neither has ever been extracted.
        a ::= trusted_storage_slot#(UInt32)(.range = &self&._slots, .index = 0, .anchor = anchor).reference
        left ::= trusted_opaque_move_out#(UInt32, StorageRange#(UInt32))(.storage = $&self&._slots, .slot = a).result
        b ::= trusted_storage_slot#(UInt32)(.range = &self&._slots, .index = 1, .anchor = anchor).reference
        right ::= trusted_opaque_move_out#(UInt32, StorageRange#(UInt32))(.storage = $&self&._slots, .slot = b).result
        _total = _total + left + right
        trusted_opaque_mark_empty(.storage = $&self&._slots)
        data ::= storage_range_base#(UInt32)(.range = &self&._slots).base
        release ::= Virtual#(Deallocator)(self&._ffi)
        trusted_deallocate_raw(.provider = release, .data = data, .size = 32, .alignment = 8, .ffi = self&._ffi)
        deinit(.self = $&self&._slots)
    }
)
