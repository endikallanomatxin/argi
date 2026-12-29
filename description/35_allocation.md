# Allocators and raw storage

`Allocator#(Provider)` reserves storage by size and alignment. It does not construct
values or know their type:

```rg
Allocator#(.Provider: Type): Contract = (
    .allocate: (.self: $&Provider, .size: UIntNative, .alignment: UIntNative)
        -> (.result: Errable#(Allocation, (..out_of_memory)))
)
```

Calls use `Allocator#(Provider).allocate(...)`, or `Allocator#().allocate(...)`
to infer the provider from its input. `implement` supplies the operation;
virtual handles retain selected evidence. `Deallocator#(Receiver)` provides
physical cleanup through its private `_deallocate` operation. Allocation
selects the retained provider and supplies the original acquisition bounds.
External providers can implement the operation. An adapter that forwards raw
bounds uses `trusted_deallocate_raw` with an explicit FFI capability. The
adapter must establish that the bounds name a live block in its custody
and match the provider.

An allocator may keep private counters and use a borrowed service.
On success the service can supply both the lifetime anchor and the
receiver of the saved release operation. The allocator itself can then
go out of scope. The service must outlive its use. A failed reservation
returns no such dependency.

| Provider | Required for acquisition | Saved for release |
| --- | --- | --- |
| C heap | FFI authorization | The same FFI capability |
| Page mapping | Page size from `Memory` and its FFI authorization | The observed `Memory` receiver, which needs its FFI authorization on release |

Both satisfy the [same effect model](134_virtual_types.md#safety-across-implementations).
The providers bind the same `service` role using `capture(self.ffi)` and
`capture(self.memory)` respectively. This selects the observation the model
uses. The implementation must still prove how the result retains it.
A single caller can use either through `Virtual#(Allocator)`. A collection
may grow with a different provider. Each old allocation keeps its own
release operation and bounds until cleanup. Changing a provider field
cannot redirect an outstanding allocation. Release requires write access
to its saved receiver. Neither acquisition nor release establishes isolation
or permission to transfer the owner to another thread.

The model covers a direct capability or a service holding that capability.
It does not describe an arbitrary delegated call or a separate lifetime
that expires on an arena reset. The provider remains responsible for
pairing a physical acquisition with a compatible release strategy.

The ordinary `allocate_bytes` helper accepts size and optional alignment.
The unique typed `allocate#(T)` helper accepts an optional count, defaulting
to one; neither creates initialized values.

Both helpers validate a successful provider response against the complete requested
byte extent and alignment before exposing it to code that initializes payload or
metadata. The check uses the receipt's authenticated bounds and its public usable
grant. A short or misaligned successful response violates the allocator protocol
and aborts; it is not reclassified as an allocation failure. Typed requests check
the reservation including their metadata prefix before publishing element slots.

The low-level alignment must be a nonzero power of two. Implementations check
this precondition and `abort` if it is violated; an invalid alignment is not
`..out_of_memory`. The typed `allocate#(.t: T)(.count)` helper computes the
size and alignment from `T`, checks multiplication overflow, and still returns
raw `Allocation` storage. It privately retains the requested element size and
count, including a zero count or zero-sized elements; this metadata establishes
no occupancy or cleanup obligation. A zero-size allocation is valid. Allocation
failure returns no storage, safe reference, or cleanup obligation.

A zero-size allocation provides no accessible bytes. An allocator may reserve
internal padding for it, but that padding does not authorize a nonzero-size
slot. The allocation may still be released normally.

## Allocator capabilities in library APIs

General allocating APIs receive `Virtual#(Allocator)` by value. Copying this
borrowed handle copies its receiver and method-table pointers, not the concrete
allocator. The handle borrows its provider. A successful allocation retains
the dependencies of its own backing and release operation. Allocators do not add
participants to collection, formatting, concatenation or copying contracts.
`FalliblyCopyable#(Value)` retains the selected value implementation's associated
failure reasons. Constructors use virtual allocator fields in their Args records.

Convert once at the capability boundary and use ordinary lexical assumptions:

```rg
assume allocator ::= Virtual#(Allocator)($&GeneralPurposeAllocator(system.page_allocator))
items ::= DynamicArray#(Int32)(.capacity = 16)!
push($&items, .value = 42)!
```

`System.page_allocator` supplies a virtual capability backed by a concrete
PageAllocator owned by the checked entry scope. ArenaAllocator and
GeneralPurposeAllocator take the same virtual capability as their backing input.
`Allocation` keeps its own virtual deallocator and lifetime dependencies, so a
collection may use another allocator for later growth without retaining one
allocator in its type or representation. Low-level `allocate_bytes` and
`allocate#(T)` remain generic and accept concrete or virtual providers.

## Raw storage and typed slots

`Allocation.data` is a non-dereferenceable `RawPointer#(UInt8)`. An
`Allocation` records size, alignment, a temporal anchor, and the means to
release its storage. Its type alone does not determine whether the allocation
has an independent lifetime or inherits one from an arena.
The raw storage is not an initialized `T`; creating a safe typed reference
requires a checked establishment step.

```rg
Allocation : Type = (
    .data: RawPointer#(.t: UInt8)
    .size: UIntNative
    .alignment: UIntNative
    .anchor: &Any
    ._deallocator: Virtual#(Deallocator)
    ._storage: RawPointer#(.t: UInt8)
    ._storage_size: UIntNative
    ._storage_alignment: UIntNative
    ._release_size: UIntNative
    ._slot_extent: ?_AllocationSlotExtent
    ._slot_state: UIntNative = 0
)
```

Typed allocation requests retain their element size and count. When the selected
representation needs cleanup or reference companions, the allocator request also
reserves a private prefix for them. Public data and size describe only the payload;
physical cleanup uses the private original pointer, including that prefix.
The private copy preserves provenance without transferring custody a second time.
The private slot-state handle travels with the receipt. Preparing it does not
initialize elements or activate destruction. Borrowing selects an existing slot
identity and requires no additional metadata allocation. Cleanup conformance
selection precedes preparation, including generic types allocated before their
first value is constructed in a later REPL command.

The private storage fields retain the address, extent, and alignment certified
by the allocator at establishment. Public receipt fields describe a requested
range; changing them cannot enlarge the certified region. Slot establishment
checks containment in both ranges and the target type's alignment. Cleanup
uses the original storage fields, so editing public data, size, or alignment
cannot change the storage arguments passed to release. The private deallocator retains the provider selected at
establishment. Bundled core is responsible for preserving these fields. A granted prefix can be smaller than its acquisition; cleanup
retains the acquisition's original extent and alignment.

### Acquisition receipts

`AcquiredStorage` certifies a successful physical acquisition, independently
of any temporal owner or initialized `T`. Its address, size, and alignment are
private to bundled core. `acquire_heap_storage(size, alignment, ffi)` and
`acquire_page_storage(memory, size, alignment)` return `Errable#(AcquiredStorage)`.
The foreign grant must be live and authorized at acquisition, even on a
path that fails or never reaches cleanup. Neither function publishes a
receipt on failure. A zero-size request is valid and grants
no readable bytes, even when acquisition reserves heap or page padding.

An erased provider can return the same authorization under a checked
[`acquires` outcome](134_virtual_types.md#owning-and-fallible-results).
Keep the choice of release operation with the code that knows which
physical sources it accepts.

`establish_allocation(storage: AcquiredStorage, size, alignment, deallocator,
anchor)` checks that the requested prefix fits the acquired extent and that
its address satisfies the requested alignment. It consumes the acquisition's
storage authorization and creates the temporal allocation root. The provider
selects a release operation compatible with the acquisition at establishment.
The returned owner keeps that binding private through moves and scope cleanup.
For example, a page-tracking provider can acquire pages, establish the owner
with its own deallocator, and delegate release to the underlying memory provider.
`establish_inherited_storage(storage: AcquiredStorage, root)` consumes the same
authorization when attaching acquired bytes to an existing temporal domain.
The receipt is move-only. Establishment consumes it with `~storage`; forwarding
transfers it by move. A moved receipt cannot be inspected or established again. Its `deinit` discards
establishment authority, without releasing physical storage: this low-level
receipt owns no cleanup policy. The caller must establish a temporal owner or
arrange trusted physical cleanup. Read-only
`acquired_storage_address`, `acquired_storage_size`, and
`acquired_storage_alignment` borrow `&AcquiredStorage` and expose metadata without certifying
another region.

An independent owner can request the complete physical layout with
`storage_requirements#(T)(count)`. Success supplies the required size
and alignment in `StorageRequirements`. Overflow returns `out_of_memory`.
Use both values when acquiring bytes. The same calculation backs typed
`allocate`. A layout describes a representation and grants no storage.

`establish_storage_range#(T)(storage, count, root)` consumes the receipt
without choosing a deallocator. It recomputes the layout and checks the
actual extent and alignment before preparing cleanup flags and reference
companions where needed. Insufficient space aborts before preparation,
even when the elements alone would fit. The move-only `StorageRange#(T)`
keeps the original base, logical count, payload offset and preparation
state private. The selectable region excludes the metadata prefix.

`trusted_storage_slot#(T)(range, index, anchor)` selects a checked
position within the payload, including for zero-sized elements. The
selection retains both the original root and the supplied anchor. It
establishes neither occupancy nor access permission. The library must
justify the [opaque operations](34_safety_model.md#opaque-storage)
on the selected member. For owners the checker currently supports a
closed transfer of a single member. Mark the incoming domain empty,
move the owner in, select an occupied member, move the owner out and
mark the domain empty again. The owner carries its original captures.
The library remains responsible for occupancy and membership.

`storage_range_base#(T)(range)` borrows the range for a release address.
The enclosing owner keeps the physical bounds and release capability.
It must end any outstanding loans before withdrawing values, account
for every element, arrange physical release once and retire the range.
Destroying the range only retires the temporal region.

The caller of an establishment operation arranges physical cleanup with
the matching deallocator or temporal domain. A receipt does not certify an
arbitrary deallocator's behavior. Raw FFI release and low-level reference
construction remain trusted operations. An integer inspected before consumption
does not recreate the receipt or make released storage live again.

`trusted_establish_allocation` is the explicit integer-address boundary for
suballocators and integrations outside those acquisition factories. Its caller proves that
the address and extent describe acquired, live storage and that the deallocator
matches that acquisition. Its runtime guards reject invalid alignment and
address-range wrap. Suballocators certify only the selected child range and
retain a temporal anchor to the backing region. An ordinary caller must obtain
an allocation through `Allocator`; supplying an integer to the trusted boundary
does not discharge the acquisition obligation. The analogous integer-address
operation for an existing domain is `trusted_establish_inherited_storage`.

Higher-level values such as `String` and `DynamicArray#(T)` keep their own
occupancy and length invariants. `MaybeUninit#(T)` identifies a typed slot
without claiming whether it is occupied. It has no occupancy flag and does
not expose a `T`; only initialization establishes a live value. A container
must track which slots contain live values. Its private helpers initialize a
vacant slot through the trusted opaque move-in operation or extract an
occupied slot through opaque move-out. `DynamicArray#(T)` keeps `[0, length)`
occupied and `[length, capacity)` vacant. Its movement operations pass slot
handles to trusted relocation; normal references are formed only after
checking `index < length`. Empty slots cannot be exposed as `&T` or `$&T`.

`allocation_slot#(T)(allocation, index)` selects a complete, aligned slot inside
both the declared extent and the allocation's private certified extent. It
rejects arithmetic wrap and invalid bounds with a runtime trap. If a typed
request retained the same element size, selection also checks its logical count.
Zero-sized selection requires that retained extent: byte bounds alone cannot
authorize any logical zero-sized position. Nonzero reinterpretations continue
to check physical byte bounds. The result is `MaybeUninit#(T)`, not `&T` or
`$&T`: selection cannot read, write, or destroy a `T`. The handle's address is private, and its validity depends on the allocation
and backing anchor. Copies and forwarding retain those dependencies. Ending
the allocation or resetting its backing region invalidates the handle.
`uninit_slot_address#(T)(slot)` exposes an integer address without certifying
initialized contents or granting a reference conversion.

### Slot authority and occupancy

Slot selection is repeatable: selecting the same index twice or copying a
`MaybeUninit#(T)` produces handles to the same bytes. These handles carry range
and lifetime validity, not exclusive ownership or permission to initialize.
Consuming one handle does not revoke the others. Making the handle move-only
would therefore not, by itself, establish exclusive slot authority.

The handle retains its logical index separately from its byte address. Distinct
zero-sized elements can share an address while naming different positions.
Trusted establishment from a handle carries that index and checks that it
corresponds to the address and satisfies the retained logical bound when
applicable. This position adds no occupancy or cleanup authority;
raw establishment without an index cannot recover it from an address.

The storage owner controls occupancy through private state. Ordinary operations
request a transition from that owner; they cannot assert occupancy by supplying
a slot address or a boolean. The owner validates the selected range and the
current occupancy before invoking a trusted storage transition:

| Operation | Required state | Resulting state |
| --- | --- | --- |
| Initialize from a moved `T` | Vacant | Occupied by exactly one live `T` |
| Borrow a `T` | Occupied | Occupied; the reference depends on the owner and backing storage |
| Extract a `T` | Occupied | Vacant; ownership moves to the returned value |
| Destroy a `T` | Occupied | Vacant; the value's cleanup runs exactly once |

Replacement must account for the old value before publishing a new one.
Relocation requires a live source and a distinct vacant destination, transfers
the value once, and leaves the source vacant. A failed initialization must not
publish an occupied slot unless it leaves a valid live value there. Cleanup
visits occupied slots only.

Occupation can be represented by a collection invariant rather than a flag for
each element. `DynamicArray#(T)` uses its initialized prefix: append publishes
the new length after moving in a value; pop removes an element from the prefix
and moves it out. Other owners may use different private representations.
Their trusted implementation must keep occupancy and stored values consistent.

References to contents must cease to be usable when extraction, destruction,
replacement, or relocation ends the referenced value's storage generation.
The owner may conservatively invalidate all element references for a structural
mutation. Copied storage handles do not override that invalidation or authorize
a second extraction. Range validity alone never proves that a live `T` remains.
`DynamicArray#(T)` conservatively invalidates element references, views, and
iterators on successful `set`, as well as on structural mutations: replacing
contents ends the old value's lifetime even if length and address stay equal.
A new borrow after replacement refers to the new live value.

> [!IMPLEMENTATION]
> `DynamicArray#(T)` implements owner-controlled transitions using private
> length and trusted opaque operations. `allocation_slot#(T)` only selects
> storage; there is no general ordinary initialization or extraction API for
> arbitrary allocation slots. Such an API must establish owner-controlled
> occupancy and content-reference invalidation before exposing reads.

Selecting bytes establishes no initialized `T`. `trusted_establish_allocation_slot`
checks the byte range and alignment but does not prove occupancy or a valid
representation. Its caller must prove initializedness before reading through
the returned reference; it is not an ordinary initialized-slot constructor.

Trusted slot operations establish typed references only when the storage is
large enough, correctly aligned, and contains a valid `T`. Their validity
remains tied to the allocation and its anchor. Releasing or resetting storage
invalidates those references.

## Allocator composition

`System` exposes `$&Memory` and `$&PageAllocator` capabilities. `Memory` maps
and unmaps operating-system pages. `PageAllocator(memory)` implements the
general `Allocator` interface, returning an `Allocation` whose size and
alignment match the caller's request.

Allocating functions take an allocator argument explicitly. There is no
implicit default allocator. `GeneralPurposeAllocator` receives a backing
allocator. A program selects its allocator, for example:

```rg
assume allocator ::= Virtual#(Allocator)($&GeneralPurposeAllocator(.allocator = system.page_allocator))
```

Allocators compose: a `PageAllocator` may back a
`GeneralPurposeAllocator`, which may in turn back an `ArenaAllocator`.
An independent allocation establishes a fresh validity root: its
`Allocation` value ends that root, and safe references established from its
data depend on it.
Individual allocations from a general-purpose allocator have distinct
lifetimes, including when an address is reused.

An arena value instead ends one root shared by its allocations. Their anchors
and the references established from them depend on that root. Reset ends the
shared lifetime and releases backing storage; later allocations belong to a
new generation, so references into the old one remain stale. Releasing one
child does not release a whole arena block.

`CAllocator(.ffi = system.ffi)` supports explicit libc storage
interoperation. Public `malloc`, `aligned_alloc`, and `free` wrappers also
require `.ffi`.

Fixed-size error tracers borrow a caller-supplied byte buffer. Construction
and propagation do not allocate; callers choose local or allocated storage.

Using an allocator and implementing `deinit()` does not make a type implicitly
copyable. Cleanup, copying, and borrowed views remain separate concerns.
