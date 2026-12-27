-- Explicit trusted ownership boundaries usable by any library. The checker
-- still enforces every invariant it can prove; callers maintain the opaque
-- container bookkeeping and exactly-once transfers/destruction. Prepared slots
-- retain initialization and cleanup evidence, but do not prove that bookkeeping.
-- trusted_opaque_drop requires one live value, or the tracked remaining children
-- of prepared storage after partial consumption. Untracked raw storage promises
-- a complete value. A whole move or drop cannot be followed by another drop.
--
-- This form initializes an addressable position. For a tracked owner the
-- checker requires vacancy and transfers all child obligations and captures.
-- Use the domain operation below for a member hidden by a container.
trusted_opaque_move := #(.t: Type) (.destination: $&t, .source: t) -> () {
    destination&= ~source
}

-- The selected slot contains a live t. The caller must end the generation
-- of on before removing, moving or replacing that value. Other selections
-- of the same bytes must obey the same protocol. This grants no authority.
trusted_opaque_borrow := #(.t: Type) (.slot: &t, .on: &Any) -> (.reference: &t) {
    reference = slot
}

-- Same occupancy obligation, retaining the input's mutability. Assignment
-- within the live slot does not end its lifetime. This does not split the
-- range or permit a write while its backing grant is suspended.
trusted_opaque_borrow_mutable := #(.t: Type) (.slot: $&t, .on: &Any) -> (.reference: $&t) {
    reference = slot
}

-- Storage-aware form. `storage` is the stable structural domain shared by the
-- opaque slots whose contents are summarized together. It has no runtime role;
-- the safety checker uses its Place to retain hidden temporal dependencies.
-- Dependencies are conservative and monotonic for that domain, including
-- dependencies introduced later by mutation through an opaque slot pointer.
-- Pointer provenance retains the concrete storage generation observed when
-- the pointer was created; refreshing the domain never rebinds old aliases.
trusted_opaque_move_in := #(.t: Type, .storage_type: Type) (
    .storage: $&storage_type, .destination: $&t, .source: t
) -> () {
    destination&= ~source
}

-- Extracts one live opaque-owned representation into precise ownership. The
-- slot becomes empty and the returned value becomes responsible for cleanup.
-- `storage` identifies the conservative domain; it has no runtime role. The
-- caller guarantees that `slot` contains exactly one live value.
trusted_opaque_move_out := #(.t: Type, .storage_type: Type) (
    .storage: $&storage_type, .slot: $&t
) -> (.result: t) {
    result = slot&
}

-- Moves one live opaque-owned representation between slots. It neither
-- destroys the source representation nor creates precise ownership for the
-- destination. The caller must ensure that `source` is live, `destination`
-- is empty, and the two slots are distinct.
--
-- Passing trusted_opaque_move_in once is not a permanent relocatability proof. Relocation
-- is rejected when current aggregate facts show that later mutation introduced
-- a dependency on the source opaque domain's storage generation.
trusted_opaque_relocate := #(.t: Type) (.source: $&t, .destination: $&t) -> () {
}

trusted_opaque_drop := #(.t: Type) (.slot: $&t) -> () {
    -- Ownership finalization supplies the selected whole-value/structural cleanup plan.
}

-- The caller guarantees that every value has moved out or been destroyed.
-- This local promise concerns occupancy only. It cannot consume custody,
-- free storage, refresh a generation or revive a retired domain owner.
trusted_opaque_mark_empty := #(.t: Type) (.storage: $&t) -> () {
}
