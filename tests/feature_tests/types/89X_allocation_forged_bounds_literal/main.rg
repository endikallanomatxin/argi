main := (.system: System) -> (.status_code: Int32 = 0) {

    allocator :: CAllocator
    allocator = CAllocator(.ffi = system.ffi)
    deallocator :: Virtual#(Deallocator) = Virtual#(.contract: Deallocator)(
        .value = $&allocator
    )
    allocation :: Allocation = (
        .data      = raw_pointer#(.t: UInt8)(.address = 1).raw
        .size      = 8
        .alignment = 1
        .anchor    = erase_reference#(.t: UInt8)(
            .base = &allocation_static_anchor
        ).reference
        ._deallocator       = deallocator
        ._storage           = raw_pointer#(.t: UInt8)(.address = 1).raw
        ._storage_size      = 8
        ._storage_alignment = 1
        ._release_size      = 8
    )
    deinit(.self = $&allocation)
}
