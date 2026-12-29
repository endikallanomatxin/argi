# Virtual types

[Contracts and conformance](135_contracts.md) defines the general evidence model,
including jointly virtualized participants. Explicit unary contracts support
runtime handles with selected implementation evidence and bound associated
types/constants. Multiple hidden participants are not currently supported.

> [!IDEA]
> A joint package could retain several hidden participants and their selected
> conformance evidence. This is an exploratory idea, not scheduled work. It needs
> a useful consumer, joint lifetime/cleanup rules and representable results;
> independently virtualized values would not establish that joint conformance.

Contracts are static and use monomorphization by default. `Virtual#(A)`
requests runtime dispatch through the fixed interface of A, useful for streams,
allocators, error tracers and heterogeneous values.

## Borrowed handle

A virtual value is a borrowed handle to a concrete object implementing its
contract, together with the method table needed to call that implementation.
Conversion does not allocate, copy the concrete object, or transfer ownership
of it. It adds neither an allocator nor a destructor to the handle.

The concrete owner remains responsible for initialization and cleanup. The
handle, references to the handle, and references returned through its methods
must obey the lifetimes of the concrete storage and any dependencies carried
by it. Keeping a virtual handle alive cannot keep an ended allocation or
storage generation alive.

The runtime representation consists of a data pointer and a vtable pointer.
These are compiler-managed, not source fields named `.data_ptr` or `.vtable`.
Programs invoke contract methods through ordinary function calls.

> [!QUESTION]
> A stable foreign ABI, vtable slot ordering, and interoperability with externally
> constructed method tables are not specified. The two-pointer representation
> alone does not establish these guarantees.

## Creation

```rg
Shape#(.Participant: Type): Contract = (
    .get_value: (.self: &Participant) -> (.value: Int32) where {}
    .set_value: (.self: $&Participant, .value: Int32) -> () where {}
)
Box : Type = (.value: Int32)
implement Shape#(Box) (.get_value = _get_box, .set_value = _set_box)

_get_box := (.self: &Box) -> (.value: Int32)  {
    value = self&.value
}
_set_box := (.self: $&Box, .value: Int32) -> ()  {
    self&.value = value
}

main := () -> (.status_code: Int32 = 0) {
    box :: Box = (.value = 42)
    shape :: Virtual#(Shape) = Virtual(.value = $&box)
    set_value(.self = $&shape, .value = 43)
    value ::= get_value(.self = &shape)
    if value != 43 { status_code = 1 }
}
```

Constructing `Virtual#(Contract)` accepts a reference to a concrete object with
an explicit `implement` declaration providing the required operations. Its contract
argument can be inferred from an expected virtual result type. Without that
context, select the contract explicitly:

```rg
shape ::= Virtual#(.contract: Shape)(.value = $&box)
compact ::= Virtual#(Shape)($&box)
```

A contract containing any `$&Participant` receiver requires a mutable concrete
reference at conversion. Creating a mutable wrapper around an `&T` does not
grant permission to mutate that `T`. A contract whose receivers are all
read-only accepts either `&T` or `$&T`; use a read-only contract when exposing
a read-only capability.

A named `.value` argument or a single positional reference is accepted. Type
aliases of `Virtual#(Contract)` support the same construction and checks.
Positional comptime type arguments omit the argument name. The concrete
object's implemented contracts and the destination binding's name do not
select a target contract: one concrete type can implement several contracts.

Converting a reference to an existing `Virtual#(Contract)` to the same contract
copies its handle, retaining the selected operations, receiver and lifetime
dependencies. It does not introduce another dispatch layer. The same receiver
mutability requirements apply; this does not convert between different contracts.

Like other borrowing constructors, `Virtual` can borrow a temporary for the
enclosing scope. A pipe can also borrow the result with `&_` or `$&_`:

```rg
assume tracer ::= NoopErrorTracer() | Virtual#(ErrorTracer)($&_) | $&_
```

The concrete temporary and virtual wrapper remain alive for the enclosing
`assume` scope. Their references cannot escape that scope.

The same pattern supplies a virtual allocator to ordinary collection APIs:

```rg
assume allocator ::= Virtual#(Allocator)($&GeneralPurposeAllocator(system.page_allocator))
array ::= DynamicArray#(Int32)(.capacity = 16)!
```

The collection's allocations must remain within the allocator's lifetime.
Collections retain their own allocation receipts for deallocation; a later growth
operation may explicitly use another allocator whose lifetime also covers its
resulting allocation. Generic low-level allocation helpers continue to accept
concrete and virtual providers.

## Dispatch

Methods receive a reference to the virtual handle at the call site. Runtime
selection substitutes the concrete receiver pointer and calls the method in
that handle's table. The receiver need not be the first input; its position
comes from the contract.

```rg
read_shape := (.shape: &Virtual#(Shape)) -> (.value: Int32)  {
    value = get_value(.self = shape)
}
```

Static code declares an explicit bound such as `#(.Value: Type: Shape#(Value))`. Use `Virtual#(Shape)` explicitly when dynamic dispatch
is required. This dispatch support does not imply a general nominal
`implement A#(Virtual#(A))` relationship.

A vtable slot has a fixed callable signature after erasure. The receiver's
concrete layout is hidden; other inputs and outputs must be usable without
knowing that layout. Ordinary scalar values, references to known types, and
explicit virtual handles can cross this boundary. A method-local generic
requiring a new instantiation at runtime cannot occupy one fixed slot.

Each method has exactly one receiver input whose type is directly `&Participant` or
`$&Participant`. Its name and position are unrestricted. The receiver is borrowed;
passing `Participant` by value would require knowing the concrete representation.
Another input with a fixed known type may happen to match a selected concrete
implementation's type; that does not make it the receiver. The receiver's
identity follows its position in the contract through erasure.
Two `Participant` references in the same signature are not two interchangeable
virtual receivers: their hidden concrete types might differ, and selecting
one table cannot establish that the other argument matches its implementation.
Runtime multiple dispatch is not part of this mechanism.

`Participant` cannot occur in another input or any output, including inside pointers,
arrays, aggregates, choices, or generic type arguments. This applies even to
a returned `&Participant`: the concrete method returns an object pointer, whereas a
virtual handle also needs a table. Return a known type or an explicit virtual
handle instead. References to known receiver fields remain valid outputs;
their lifetimes still depend on the receiver.

An explicit `Virtual#(A)` input or output has a known representation and does
not request another erased `Participant` receiver. It may carry a different concrete
implementation without an implicit same-type relation. A method may dispatch
through that handle separately.

Associated type and value parameters must be fixed by the virtual contract's
type before a table is constructed. They cannot vary implicitly with the
runtime concrete implementation or require method specialization at a call
site. A method-local generic does not define one fixed virtual slot. These
restrictions apply to virtual use; ordinary static contracts may
continue to use concrete `Participant` types and compile-time specialization.

Fallible methods follow the same error and capability rules as static calls.
Ordinary errors need no tracer; a method that creates or extends a trace
declares the required tracer input as part of its contract.

Receiver and `Participant` restrictions apply at virtual conversion and dispatch,
including methods that are never called but occupy a table slot. Virtual
conversion supports parameterized contracts with fully bound type and value
arguments. Method-local generic parameters do not define virtual slots.

## Safety across implementations

Dynamic dispatch retains safety obligations. A method may return a reference
borrowed from its receiver, mutate caller-visible storage, or have effects on
owned or opaque storage. Those effects must remain valid through erasure.

A contract method can publish a safety contract after its signature:

```rg
Source#(.Participant: Type): Contract = (
    .get: (.self: &Participant) -> (.value: &Int32)
        where depends_on(value, self)
)
Counter#(.Participant: Type): Contract = (
    .increment: (.self: $&Participant) -> () where {}
)
```

`depends_on(output, input, ...)` permits the named output to carry validity
dependencies from the named inputs. This permission applies transitively through
fields, choice payloads and opaque values. A reference input names its referent
and the referent's dependencies, not the local argument slot. An implementation
may return a value with fewer dependencies, including an independent global
reference. It cannot introduce dependencies on other inputs or on local storage
that ends on return. This clause neither transfers ownership nor prolongs any
lifetime.

For an erased operation that needs a more precise relationship than a set of
permitted dependencies, `effects_like` names an ordinary function as its
safety specification.

```rg
Role := (.unused: Int32)
effect := (.self: &Role, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) {
    result = a
}

Relay#(.T: Type): Contract = (
    .relay: (.self: &T, .a: $&Int32, .b: $&Int32) -> (.result: $&Int32) where {
        no_access()
        depends_on(result, a, b)
        effects_like(effect)
    }
)
```

Here either argument is an allowed dependency. The model additionally fixes
the returned observation to `a`. A provider returning `b` fails at static
selection or handle construction, even if a particular caller passes the
same reference twice. Direct calls keep their own checked effects. An
erased call uses the declared transformation.
The model describes safety effects only. A provider can compute different
scalar values and need fewer entry permissions. Every possible provider
transition must fit a declared transition, including checks before failure
or divergence. Ordinary access bounds and ownership clauses still apply.

Use one unconditional `effects_like` clause with a named function in the
contract's module. Match parameter names, order, types, results and receiver
permission. The receiver's pointee describes the safety roles. A reference field
of that model names a capture. Bind the name in the implementation
when the correspondence would be ambiguous. For example, a lookup
model reads `gate` and can return `item`.

```argi
Reordered := (.key: &Int32, .unused: &Int32, .source: &Int32)
implement Lookup#(Reordered) (
    .item = capture(self.source)
    .gate = capture(self.key)
    .lookup = (.self: &Reordered) -> (.result: Outcome) {
        if self&.key& > 0 { result = ..some self&.source } else { result = ..none }
    }
)
```

* `capture` is a checked implementation member. It binds a public role
  to one direct reference slot. Its target must be visible to the
  implementation. Reordering the fields or adding unrelated slots leaves
  the binding unchanged. A role shared between methods has one binding.
* Different roles use different slots. Their observations may refer to
  the same place. Separate `Region` declarations can impose stronger
  requirements. Binding a role grants no access or separation.
* When both records have just one non-plain component, their unique
  correspondence can be implicit. The checker uses the complete types.
  Discarding an unused reference during reduction cannot establish
  uniqueness. Ambiguous correspondences need explicit bindings.
* Check the actual reference type and permission at conformance. At
  each use, read the slot's stored observation with its saved generation.
  Copying a handle cannot renew a stale observation. The binding itself
  emits no code and stores nothing in a handle.

A returned erased receiver may itself be the capability that the model
reaches through it. For example, an [allocator](35_allocation.md) may hold
a foreign grant directly where the model borrows a service containing that
grant. The direct binding must have the exact terminal reference type
and permission.
The intermediate service must be read-only in the transformation and
its identity must be forwarded into an erased result. This rule cannot
provide a typed view of a different representation. Both the returned
identity and the grant checks bind to the original observation. A stale
observation stays stale.

Two handles of the same contract in a record have separate receiver
paths. Their captures may still alias. Passing the record to a helper or
its destructor preserves the distinction. The operation must have access
to the particular receiver and any captures it uses at the time of the
call. Destroying the record does not destroy borrowed receivers, refresh
their observations or complete a pending loan.

A plain receiver with no captures can implement a subset of outcomes that
need none of those references. For example, a lookup that can return a
borrowed item or an empty result can have an implementation that always
returns empty. It cannot return a different reference in place of the
missing capture. A refusal must still discharge any request that the
contract promises to complete. A receiver with a stale or temporarily
inaccessible reference still has that capture.

A capture-free implementation can omit only a whole frame of references
reached through record fields. It rejects unrepresentable
mappings at erasure. It never casts the receiver to the model type. The
specification adds no runtime call, storage or trust grant. An ordinary
call of the model, if written, retains ordinary behavior.

Multiple clauses can appear in a `where` block. An empty block declares no output
dependencies. These contracts preserve storage generations and existing ownership;
ordinary content writes remain permitted by mutable references. They do not grant
permission to consume storage capabilities, end resources or store new hidden
dependencies. Input values must remain valid for the call, including capabilities
or references carried inside by-value arguments.

`refers_to(output, input)` guarantees that a reference output points to the same
storage as a named reference input. It also permits the corresponding validity
dependency. Both references must have the same referent type; read-only input
access cannot produce mutable output access. This relation names known input
storage, not erased `Participant` or one of its private fields. Unlike `depends_on`, it
is a guarantee, so returning independent storage on another path does not comply.

```rg
Forwarder#(.Participant: Type): Contract = (
.forward: (.self: &Participant, .input: $&Int32) -> (.value: $&Int32)
        where refers_to(value, input)
)
```

`invalidates(input, ...)` permits replacing the storage generation reached by
the named mutable reference inputs. Callers must treat existing references to
that storage as expired after the call, even when a particular implementation
only changes the contents. An implementation may have fewer effects than the
contract permits. Generation invalidation does not grant permission to destroy
owners, consume acquisition capabilities or store new hidden dependencies.

```rg
Editor#(.Participant: Type): Contract = (
    .edit: (.self: &Participant, .target: $&Int32) -> ()
        where invalidates(target)
)
```

## Access bounds

Access effects are independent of validity and ownership. By default they remain
unknown: `where {}` does not claim that a method accesses no memory.

`reads(input)` and `writes(input)` opt into a closed upper bound on ordinary
memory accesses outside the method's local values. They select a reference input
or a field path reaching referenced storage; `writes` requires a mutable reference
to the selected region and includes reading. Multiple clauses form
one bound. `no_access()` declares an empty bound and cannot be combined with them.

```rg
Reader#(.Participant: Type): Contract = (
    .read: (.self: &Participant, .source: &Int32) -> (.value: Int32)
        where { reads(source) }
)
```

Every selected implementation must satisfy the bound, including transitive calls
and selected cleanup. Global or unknown effects cannot satisfy a closed bound.
Virtual calls use the declared bound, even if a concrete implementation does less.
Access bounds grant neither generation invalidation nor ownership transfer; those
effects still need their separate clauses. A contract's `writes(receiver)` may also
bound effects through a captured concurrent reference. The bound describes
the footprint of the trusted operation. The reference mode still governs
how its implementation may access the receiver.

Virtual dispatch from an isolated callback requires `isolated()` and a
closed access bound on the called method. Every
virtual construction checks that its selected method can execute repeatedly
in an isolated callback. The check covers direct callees, cleanup, mutable
global access and foreign calls. Nested virtual operations must publish the
same guarantee. A call through that interface uses the checked guarantee
without inspecting possible table entries. Lifetime and execution authority
for the captured references are checked independently.

Bounds cover the directly referenced storage and its structural subobjects.
Following a reference stored within that region reaches another region: declaring
`writes(self)` cannot hide an access to an external allocator or counter.
Known field paths can select those regions explicitly:

```rg
Context := (.counter: $&Int32)
Updater#(.Participant: Type): Contract = (
    .update: (.self: &Participant, .context: Context) -> ()
        where { writes(context.counter) }
)
```

A reference-valued field selects its referent, not the slot containing the
reference. Nested paths follow each intervening reference; reads needed to
traverse intermediate regions must also fit the declared bounds. Field visibility
is checked in the declaring contract's module. Mutability follows the selected
reference: a readonly record may contain a mutable reference to another region.
The same paths work on statically known receivers. An erased participant's private
layout remains unavailable. Name a contract domain to retain an access region
without exposing that layout:

```rg
Counter#(.Participant: Type): Contract = (
    .state: Region#(Participant)
    .set: (.self: &Participant) -> () where { writes(self.state) }
)
Provider := (._counter: $&Int32)
implement Counter#(Provider) (
    .state = region(self._counter),
    .set = (.self: &Provider) -> () { self&._counter& = 42 }
)
```

A mapped reference field selects its referent; a mapped value field selects its
own storage. Grouped and nested structural field mappings are supported. Locating
the resource permits reading the receiver representation, but not following
unmapped references. A write bound requires mutable mapped storage or a mutable
reference to the mapped referent, even for a no-op implementation. Intermediate
reference fields are supported when their concrete targets are known at capture.
For example, `state(self.holder.counter)` can follow a readonly holder reference
to a mutable counter reference. Traversal reads are included in the checked bound;
they do not authorize following other reference fields in the holder.

The captured region retains evidence for each intermediate reference. Changing
one to a different target makes that region unavailable through the existing
handle, including copies and wrappers; create a new handle after retargeting.
Unknown symbolic intermediate targets remain unsupported. Lifetime validity alone
does not prove that a captured path still reaches the same storage.

An access bound and a result dependency answer different questions. For
example, a method can declare `reads(self.permit)` and `reads(self.backing)`
but only `depends_on(result, self.backing)` on success. A caller must be able
to supply both reads even if the request fails. Once the call returns, the
permit can expire without invalidating the result. The result still carries
the actual release observation and its dependencies. Reading a region does
not by itself allow returning it. Naming a dependency grants no read access.

The [reservation example](../tests/feature_tests/_support/virtual_reservation/source.rg)
uses `effects_like` to enforce the mapped reads on every outcome. The current
compositional checker supports these mappings through fields of a directly
borrowed local record ending in a reference. It rejects unsupported intermediate
loads and mutable aliases to the receiver. Rewriting a mapped slot currently
expires the old handle even if the same reference is stored again. Updating
an unrelated scalar leaves the handle usable.

Region identity survives ordinary handle copies, returns and wrappers. The
receiver's region remains distinct from the local handle slot: copying a handle
does not access its receiver. Unknown captured regions may alias other unknown
caller referents and must be checked conservatively. Missing identity evidence
is an error, not an empty access set; lifetime dependencies alone do not supply it.
Opaque extraction and erased factories still require exact identity-preserving
effects before they can recover such evidence.

Declare bounds outside `on` clauses; conditional access bounds remain unsupported.
Isolated callbacks still reject virtual calls. These checks add no runtime lookup
or new pointer to a virtual handle and do not certify transfer or synchronization.

## Consuming resources

`consumes(input)` guarantees that a resource passed by mutable reference is
fully deinitialized on every returning path to which the clause applies.
Inside `on output ..variant`, the guarantee applies only to that variant,
including when the selector follows nested choice payloads. It ends the resource's
previous owned generations, including those nested in fields or choice payloads. The
caller then has an uninitialized place and may assign a new owner to it.
Automatic cleanup does not destroy the consumed value again.

```rg
Releaser#(.Participant: Type): Contract = (
    .release: (.self: &Participant, .resource: $&Resource) -> ()
        where consumes(resource)
)
```

This is a required post-state, not permission to sometimes destroy the resource.
Each implementation must prove it, including through wrapper calls and early
returns. By-value inputs already transfer ownership of their local value;
`consumes` requires a mutable reference input instead.

Consumption follows the actual caller storage through aliases and structural
fields. Two consumed inputs must designate distinct owners. Ending an owner's
nested resources does not end borrowed external resources or authorize writes
through references stored in its fields. Declare other effects separately.

> [!IMPLEMENTATION]
> Consumption currently requires a known input type. Consuming erased `Participant` or
> named domains remains unsupported. Indexed or indirect owners without a lexical
> cleanup identity must first be moved into a lexical owner.

> Ordinary concrete calls can already select cleanup from inferred result
> variants, including when the result is ignored. Whole-input conditional
> destruction without a proven result partition is rejected rather than risking
> duplicate destruction. Selecting a preserving variant establishes availability
> only for the current generation guarded by that call. Copies and moves of the
> result retain the proof; later writes, consumption or independent pending calls
> cannot be undone by selecting an older result. Refinement uses the current
> caller facts and never restores a saved value or storage snapshot.
> Resource refinement remains conservative for conditional hidden retention,
> replacements and conditions requiring several independent discriminants.

```rg
ConditionalReleaser#(.Participant: Type): Contract = (
    .release: (.self: &Participant, .resource: $&Resource) -> (.result: ?Int32) where {
        on result ..some { consumes(resource) }
        on result ..none {}
    }
)
```

Before selecting the result, the caller cannot use `resource`: it may already
have been destroyed. In `..none`, the resource remains initialized. In `..some`,
it is deinitialized and can receive a new owner. Automatic cleanup follows the
actual result even when the caller ignores it. An empty nested `on` block retains
the consumption guarantees of its enclosing clauses.

## Relocating into available storage

`relocates(destination, source)` guarantees that every returning path moves the
whole source value into the destination. Both inputs are mutable references to
the same value type. The source must be initialized, and the destination must
be available: uninitialized, deinitialized, or already moved from.

```rg
Mover#(.Participant: Type): Contract = (
    .transfer: (.self: &Participant, .source: $&Resource, .destination: $&Resource) -> ()
        where relocates(destination, source)
)
```

The source becomes moved and the destination becomes initialized. Cleanup follows
the destination, including nested owning fields and active choice payloads.
References to the source's old storage generation expire; transferred owning
roots remain alive. The value retains its existing validity dependencies and
storage capabilities. Relocation grants no new ownership, acquisition receipt,
or extended lifetime to a borrowed resource.

This is a required transition with exact source provenance. Merely initializing
the destination with another value, destroying the source, or moving only on
some returning paths does not satisfy the contract. Source and destination must
resolve to distinct, non-overlapping caller places. Several clauses can describe
independent transfers, but an input cannot participate in multiple transfers or
also be consumed or invalidated by a common clause.

An implementation can use the ordinary `relocate(source, destination)` operation
or a wrapper whose checked summary establishes the same transition. The physical
copy and destination passing remain codegen decisions; they do not weaken the
lifetime obligations.

Inside `on result ..variant`, relocation guarantees apply only to the selected
outcome. The result selects the source and destination availability together;
cleanup follows the actual transition even when the caller discards the result.
A preserving outcome leaves the source initialized and the destination available.

```rg
Mover#(.Participant: Type): Contract = (
    .transfer: (.self: &Participant, .source: $&Resource, .destination: $&Resource, .move: Bool) -> (.result: ?Int32) where {
        on result ..some { relocates(destination, source) }
        on result ..none {}
    }
)
```

Nested selectors inherit enclosing relocation guarantees. The selected output
may be one of several results; the same rules apply to indirect returns.
Relocations sharing inputs across output discriminants require the corresponding
joint guard and correlated resource and cleanup facts. Proving one selector does
not establish a relocation whose other selectors remain unknown.
Alternative relocations sharing an input must name the same source and
destination; selecting between different ownership destinations requires richer
post-value facts and remains unsupported.

> [!IMPLEMENTATION]
> Relocation clauses require known-type inputs.
> Conditional relocation selects cleanup and refines both known caller
> places from one returned discriminant. Proofs retain both current storage
> generations; overwrites and independent calls cannot replay them. Partial
> replacements and unrepresented effects retain conservative availability.
> Relocation of erased `Participant` or mapped storage remains unsupported.
> Indexed owners without lexical cleanup identities must
> first be moved into lexical owners.

## Owning and fallible results

`owns(output)` permits fresh ownership in the output, including nested owning
fields and choice payloads. It grants no safe address, acquisition receipt or
permission to retain input storage. Declare validity dependencies separately.

`acquires(output)` includes `owns(output)` and guarantees exactly one fresh,
unspent [acquisition receipt](35_allocation.md#acquisition-receipts) in the
selected result. Each implementation must prove this when the handle is
constructed. Ownership alone, an input receipt and a spent receipt all fail
that proof. A fallible provider can declare the guarantee on success.

```rg
writes(self)
on result ..ok { acquires(result) }
on result ..error {}
```

The error outcome carries no receipt. Establishing storage consumes the
success receipt once. The provider and its client still have to agree on a
compatible release operation. The clause supplies neither an initialized
element nor a bound on the requested extent.

> [!IMPLEMENTATION]
> This guarantee currently requires an explicit access bound and a single
> self-contained owning result, optionally guarded by one outer choice.
> Captured references, an erased release operation and execution witnesses
> require their own proofs. A contract returning an already established
> owner cannot use this clause to recover the spent authorization.

`transfers(output, input)` guarantees transfer of a by-value input into an output
of the same type. Reference inputs cannot transfer ownership. This relation
preserves the input's structure and validity dependencies. It cannot be combined
with fresh ownership for the same output.

A choice-valued result can distinguish permissions by variant:

```rg
Factory#(.Participant: Type): Contract = (
    .create: (.self: &Participant) -> (.result: Errable#(Item, Reasons)) where {
        on result ..ok {
            owns(result)
            depends_on(result, self)
        }
        on result ..error {}
    }
)
```

`on output ..variant` always names the choice-valued output it selects. A method
can have several outputs, including several choices; selectors with the same
variant name on different outputs are distinct. Unknown outputs, non-choice
selectors and duplicate selectors are errors.

Within the block, the selected output denotes that variant's payload. Common
clauses remain applicable in every variant; conditional clauses add permissions
and obligations for the selected outcome. An empty conditional block does not
cancel a common dependency or invalidation permission. Ordinary errors carry
no tracer dependency. Traced outputs may refer to an explicitly declared
`error_tracer` input using the same dependency rules as other references.
No variant can authorize a reference to local storage that ends on return.

Outcome conditions describe the call's effects, rather than only its payload.
They can describe relations with other outputs and the state left in inputs and
storage domains. The caller must retain those correlations until it knows the
selected variant. Before discrimination, it must conservatively account for all
possible outcomes. Conditional guarantees do not undo effects already observed
or revive references to expired generations.

A conditional generation permission can describe a fallible edit:

```rg
Editor#(.Participant: Type): Contract = (
    .edit: (.self: &Participant, .target: $&Int32) -> (.result: ?Int32) where {
        on result ..some { invalidates(target) }
        on result ..none {}
    }
)
```

A reference captured before this call is unavailable until its result is known.
The `..none` branch proves that this call preserved the target's generation; the
`..some` branch must account for its possible invalidation. This promise concerns
temporal validity, not unchanged contents or absence of external side effects.
The same distinction applies to explicitly mapped receiver domains.

Testing a copied or moved result identifies the same historical call. Replacing
that result loses its proof. A later invalidation remains effective even when an
older result selects a preservation branch. Aliased input names describe the same
actual storage; a preservation clause for one name cannot cancel an invalidation
through another name.

## Hidden storage contents

`retains(storage, value)` permits a storage input to retain the validity
dependencies and ownership of a by-value input in its hidden contents. It is
an upper bound: an implementation may discard the value instead. Moving the
input into the call already transfers its local ownership; this clause does
not consume another caller-owned place through a reference. It permits neither
fresh acquisitions nor replacement of the storage's generation.
Callers cannot keep live aliases to the precise owned roots of a value that may
enter opaque storage. Declaring retention does not preserve that precise identity.

`from_storage(output, storage, ...)` permits an output to depend on the external
dependencies carried by the named storage inputs' hidden contents. Repeating a
source does not add another dependency. It does not identify a
slot address or borrow the backing allocation itself. Declare `owns(output)`
separately when extraction returns an owner. This is a provenance permission,
not a guarantee that a particular stored value was returned.

Inside `on output ..variant`, `from_storage` applies to the selected payload.
Nested selectors follow that payload's choices. Common sources remain permitted
in every branch; sources declared in one branch do not apply to sibling branches.
For example, a fallible extraction can declare its successful value's provenance
without adding the hidden contents' dependencies to the absent-value outcome:

```rg
Extractor#(.Participant: Type): Contract = (
    .item: Type
    .contents: Region#(Participant)
    .take: (.self: $&Participant) -> (.result: ?item) where {
        on result ..some {
            owns(result)
            from_storage(result, self.contents)
        }
        on result ..none {}
    }
)
```

Output provenance does not establish a storage post-state: declare empty-state
or retention obligations separately.

`empties(storage)` guarantees that the storage has no retained hidden
dependencies on every returning path. It does not free the backing storage or
destroy a returned owner. Implementations must destroy or transfer their stored
values before declaring the domain empty. Trusted opaque operations retain
their obligations to maintain occupancy and exactly-once cleanup.

Inside `on output ..variant`, `empties` guarantees discharge only on the selected
outcome. Nested clauses inherit common and enclosing empty-state guarantees.
Until that outcome is selected, the caller retains the storage's possible hidden
dependencies. Copies and moves of the result preserve the proof; overwriting it
removes that proof. A later insertion, replacement of the storage generation or
independent pending call cannot be undone by selecting an older result.

```rg
Drain#(.Participant: Type): Contract = (
    .contents: Region#(Participant)
    .drain: (.self: $&Participant) -> (.result: ?Int32) where {
        on result ..some { empties(self.contents) }
        on result ..none {}
    }
)
```

Emptying discharges the storage's dependency obligations, not the dependencies
of a previously extracted value. It neither destroys the backing owner nor
creates or restores a storage generation. Implementations prove the guarantee
on every returning exit of the selected outcome, after normal cleanup.

For example, a single-slot protocol can publish these effects independently of
the implementation's representation:

```rg
SlotProtocol#(.Participant: Type): Contract = (
    .item: Type
    .put: (.self: &Participant, .storage: $&Allocation, .slot: $&item, .value: item) -> () where {
        retains(storage, value)
    }
    .take: (.self: &Participant, .storage: $&Allocation, .slot: $&item) -> (.value: item) where {
        owns(value)
        from_storage(value, storage)
        empties(storage)
    }
)
```

An extracted owner's external dependencies remain valid obligations after the
storage becomes empty. A borrowing element cannot escape a local referent by
being stored and extracted through a virtual call. Conversely, an extracted
value that does not borrow its backing allocation can survive release of that
allocation. Unrelated storage inputs retain their own hidden dependencies.

`retains` and `empties` require mutable storage references. They cannot both
target the same storage or overlap consumption, relocation or generation
replacement. `from_storage` does not establish the exact reference or ownership
identity promised by `refers_to` or `transfers`.

Storage sources may also name receiver domains. For example, a collection whose
representation stays inside `Participant` can declare:

```rg
SlotProtocol#(.Participant: Type): Contract = (
    .item: Type
    .contents: Region#(Participant)
    .put: (.self: $&Participant, .value: item) -> ()
        where retains(self.contents, value)
    .take: (.self: $&Participant) -> (.value: item) where {
        owns(value)
        from_storage(value, self.contents)
        empties(self.contents)
    }
)
```

Each implementation maps `contents` to its concrete storage. Calls through a
virtual use that mapped identity; retaining into one domain or emptying it does
not affect another domain. The mapping neither transfers the receiver nor
grants permission to replace or destroy its backing owner. References hidden in
the stored value remain lifetime obligations through erasure, wrappers and
extraction. Returning the collection cannot hide a local referent either.

> [!IMPLEMENTATION]
> These clauses support unconditional effects on known storage inputs and
> mapped receiver domains naming a single storage field, including nested fields.
> `from_storage` supports outcome-selected payloads and nested choices;
> `empties` supports corresponding selected storage guarantees.
> `retains` requires a value input; wrap borrowed references in a value rather
> than using it to move an owner through a reference. Conditional `retains`
> requires correlated ownership transitions and remains rejected. Grouped domain
> mappings require exact hidden transfer identities. Opaque ownership domain mappings crossing
> or selecting reference fields require referent identities and are rejected.
> Naming erased `Participant` directly does not name its storage; select a domain.
> Outputs that own storage or contain references conservatively carry possible
> retained input dependencies of local hidden domains without an input identity.
> Extraction preserves those
> dependencies; emptying the returned owner cannot yet discharge this union.

## Receiver storage domains

A contract can name storage domains without exposing concrete fields. Its
methods refer to them through the receiver name:

```rg
Source#(.Participant: Type): Contract = (
    .storage: Region#(Participant)
    .get: (.self: &Participant) -> (.value: &Int32)
        where depends_on(value, self.storage)
    .reset: (.self: $&Participant) -> ()
        where invalidates(self.storage)
)

Cell := (.value: Int32, .other: Int32)
implement Source#(Cell) (
    .storage = region(self.value),
    .get = (.self: &Cell) -> (.value: &Int32) { value = &self&.value }
    .reset = (.self: $&Cell) -> () { self&.value = 0 }
)
```

An implementation maps every declared domain exactly once. One mapping can name
several concrete field paths, grouped as `storage(self.first, self.second)`.
Private paths follow ordinary module visibility. Unknown fields, missing
mappings and overlapping domain paths are errors. Distinct domains must not
capture the same storage generation through aliased references. Aliases inside
one domain share that domain's invalidation obligation.

The mapping establishes no ownership and does not prolong a lifetime. A handle
uses current domain generations at a call; a returned reference captures the
generation present when it was produced. Invalidating a domain therefore expires
previous references while allowing subsequent calls through the same handle.
Unrelated domains and references to unrelated fields remain valid.

Contract checking preserves concrete paths until conformance has been checked.
Dynamic calls then use domain identities without inspecting other implementations.
Domain dependencies survive ordinary wrapper functions and local virtual
conversions. They cannot authorize returning a reference into a local receiver.

Concrete implementations must satisfy their declared contracts, including
methods never called in a concrete implementation declaration. Static contract
selection and virtual table construction enforce the same obligations. A violation identifies the method,
offending input and contract declaration. Checking an implementation does not
depend on the bodies of other implementations. A virtual call uses the published
contract; a direct concrete call can use its more precise inferred summary.

Every method used through a virtual handle must declare a safety contract.
Use `where {}` when the method preserves storage and returns no borrowed or
owning dependencies; otherwise declare the permitted dependencies and effects.
An unannotated contract can still select a statically known implementation,
but cannot be erased into a virtual handle. Adding an implementation does not
change the safety obligations of existing virtual calls.

`carries_execution(output, input)` guarantees that the output carries the
execution receipts from an input. `completes_execution(input)` guarantees that
the input's executions have completed. Either may appear in an `on` outcome;
the implementation must prove the corresponding receipt provenance or completion
on every applicable return. These checked effects survive virtual dispatch and
are independent of lifetime dependencies. They do not grant general access to
other fields of the input. [Concurrency](173_concurrency.md) describes their use
by executors.

Core's `ArgumentSource` illustrates borrowed results: `length` has an empty
contract, while `get` permits its successful `StringView` to depend on `self`.
Its ordinary error has no borrowed dependencies. Both native `Arguments` and borrowed
`CliArgumentViews` satisfy this signature. A virtual conversion preserves the
source's dependencies; a wrapper returning `get` cannot outlive locally owned
argument storage merely because the receiver's concrete layout was erased.

Private concrete receiver fields are not fields of the virtual handle. A
returned borrow still depends on the receiver's storage; erasing its layout
must not erase that lifetime dependency. See `34_safety_model.md` for roots,
storage generations, and opaque storage.

> [!IMPLEMENTATION]
> The compositional checker verifies unconditional forwarding of a single
> result at handle construction. Every normal return must preserve the
> declared source. A reference carries its origin, saved generation and
> backing. A transfer carries the whole owner, including its captures.
> A helper or local reassignment can preserve that relation. A change of
> origin or a view that proves only byte coverage cannot establish it.
> The implementation must also meet the access bound on every reachable
> path. Dispatch through this interface uses the saved argument. Mapping
> private receiver domains into these result equations remains unsupported.
> Unconditional input `invalidates` currently supports no-result methods and known
> scalar reference inputs. Conditional clauses also support these inputs and mapped
> receiver domains. Neither
> form permits destroying owners or replacing their hidden dependencies.
> Results containing mapped virtual domains must preserve their identities with
> `transfers` or `refers_to`. A dependency permission alone cannot establish the
> correspondence between a returned handle and its underlying storage.
> Outcome clauses support output dependencies, fresh ownership and conditional
> generation changes. Generation refinement supports bound result discrimination
> and forwarding through stable lexical bindings and direct repackaging. Wrappers
> with rewritten or exposed intermediate results conservatively join effects.
> Conditional hidden retention and grouped opaque domain mappings require
> additional owner identity proofs. Nested payload selectors support dependencies,
> fresh ownership, generation changes and empty-state guarantees.
> Input selectors, nested payload selectors and conjunctions across named inputs
> and outputs support dependency permissions, including permissions on another
> output. Entry-only conditions can select a complete summary before the call.
> Output discrimination narrows payload dependencies after every required
> selector has been established. Generation and hidden-state effects involving
> several independent results remain conservatively joined. Conditional owner
> consumption and relocation require a single output choice; joint declarations
> are rejected rather than publishing incomplete cleanup transitions.

For example, a fixed `Readable#(.item: Int32)` contract can occupy a virtual
handle. Conversion checks the concrete type's declared associated arguments,
then fixes every method signature before erasing `Participant`. Handles for different
associated arguments are different types; their possible implementation sets
also remain separate during safety checking.

Nested `on` clauses conjoin structural variant conditions. Repeating the
selected output follows its payload; selecting another named input or output
adds a condition on that value. Input conditions refer to call-entry variants,
so a later mutation or tag test cannot establish the original input condition.
All selectors of a joint guarantee must be proven for the same call.
For an `Errable#(?&Int32, Reasons)` output, an inner `on result ..some`
can permit `depends_on(result, self)` while `..none` has no such dependency.
Permissions on the outer payload also apply to its nested alternatives.

```argi
.get: (.self: &Participant) -> (.result: Errable#(?&Int32, Reasons)) where {
    on result ..ok {
        on result ..some { depends_on(result, self) }
        on result ..none {}
    }
    on result ..error {}
}
```

A condition on a named input selects its variant at call entry. An output
condition selects its returned variant. Nesting different selectors requires
both conditions; it does not enumerate combinations of unrelated choices.

```argi
.choose: (.self: &Participant, .mode: Selection, .permission: Permission,
       .left: &Int32, .right: &Int32) -> (.result: &Int32) where {
    on mode ..left {
        on permission ..allow { depends_on(result, left) }
        on permission ..deny { depends_on(result, right) }
    }
    on mode ..right { depends_on(result, right) }
}

.split: (.self: &Participant, .left: &Int32, .right: &Int32) -> (
    .first: Outcome, .second: Outcome, .value: &Int32
) where {
    on first ..yes {
        on second ..yes { depends_on(value, left) }
        on second ..no { depends_on(value, right) }
    }
    on first ..no { depends_on(value, right) }
}
```

For `split`, inspecting `first` alone cannot establish the `left` dependency.
The caller must also inspect `second` from that same call. Copies of those
selectors preserve their call identity; overwrites and selectors from another
call cannot supply missing evidence. Common clauses apply to every selected
alternative, including an empty `on` block.

`owns(result)` inside a nested outcome permits fresh ownership only in that
selected payload. The implementation must declare this permission even when
an owner's fields contain only scalar values. Discarding an owning choice
runs cleanup for its active payload, including nested records and choices;
moving the payload transfers that cleanup obligation to its new owner.
A cleanup obligation alone establishes neither a fresh storage lifetime nor
permission to manufacture references or storage acquisition receipts.

Generation effects selected by a nested `on` clause require proving the complete
payload path. Selecting an outer success variant does not prove preservation
when its unresolved inner variants disagree. A preserving inner variant restores
permission to use the same pre-call generation only while that generation remains
current. Later invalidation or result replacement cannot restore an older root.

Copies and moves of a call result retain its outcome condition through lexical
bindings. Selecting a field of a multi-output result retains the identity of
that output. A wrapper can forward it through stable lexical bindings while
effects belonging to unselected outputs remain conservative. Selecting one
output does not establish the conditions of another output.
Wrapping that value in another choice retains the condition along its
payload path. Each function exit must establish its own result relation: a return
of a different default or error does not establish a pending call's outcome.
Intervening operations retain their effects, so forwarding an earlier preserving
result never erases a later invalidation or an ordinary content write.

> [!IMPLEMENTATION]
> Concrete dependency inference retains structural choice relations in stable
> terminal selections and straight-line forwarding of one call's exact outputs.
> It does not encode arbitrary numeric predicates or execute bodies symbolically.
> Unsupported operations keep the unconditional approximation. A declaration
> that needs a relation the body cannot prove is rejected with a safety-contract
> diagnostic; it never grants a lifetime merely because the author wrote it.
> Forwarding through intermediate bindings currently requires stable lexical
> initializers and one output assignment on every returning path. Reassigned,
> reference-exposed or loop-produced intermediate values lose provenance
> conservatively. Branch-assigned results and early errors need richer exit
> relations before their conditions can be retained.
