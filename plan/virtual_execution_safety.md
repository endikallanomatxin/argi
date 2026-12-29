# Virtual resources and execution safety

Use the [ordinary graph](sparse_effect_graph.md) for a contract's public
effect. Verify implementations before erasure and retain the evidence for
the actual captures. Use the same [participant mapping](virtual_capabilities.md)
for safety and code generation. This document describes the required proof.

## Dispatch from the declared transformation

Selection and dispatch are separate proofs. The semantic unit selects
an operation identity together with its specialized function. Check
that pair's clauses against the ordinary publication, including static
calls, cleanup and closed evaluations. An alias of the same function in
another conformance cannot supply or require its promises. Check a named
model at static selection as well as at erasure. A concrete call keeps
the body's obligations. Dispatch uses the closed public transformation.
Reachability of a model for proof alone must not cause a runtime call.

On every normal exit, ordinary consumption requires a vacant owner,
empty storage and a new generation. The selected lifecycle wrapper
performs its retirement at the cleanup edge. Its body can dispose of
owned children and release private backing. A stored observation goes
away with the owner, but its referent remains outside the destruction
boundary. An unchanged input can reflect a write through another input
only when the graph proves the complete alias chain and the producer
is itself checked.

Ordinary cleanup binds an owner's open populations through the same
call boundary as the rest of the operation. The selected lifecycle
contract consumes the receiver. It exports neither a result nor a
closed access bound over those hidden members. Keep rejecting erasure,
result proofs and footprint proofs that cannot name the extra ports.

Keep unsupported contracts distinct from failed proofs. In particular
an operation following a stored pointer needs a bound on the external
access. A previous successful static build that skipped conformance
cannot justify granting that access in a virtual call.

The safety registry stores the receiver position and the public contract.
A call can use a closed structural clause, a signature-derived movement
graph, or a named [effect model](../description/134_virtual_types.md#safety-across-implementations).
All three depend only on the declaration. Runtime method identities belong
to the descriptor. There is no search for a unique provider or agreement
among the implementations reachable in the current program.

* At construction verify each selected method, even for an unused handle.
  Check the model and implementation against the structural promises. For
  a model, every implementation arm must refine one complete model arm.
  A provider may implement fewer outcomes. A matching final state alone
  loses intermediate violations and cannot prove refinement.
* Compare inputs by position, projection and property. Preserve shared
  identities under one injective renaming. Only positive, direct entry
  requirements may be weakened, up to the first guard, event or computed
  obligation. A declared write checked at dispatch supplies its own root
  write permission. The model may additionally demand a nonempty
  input token at the point of use. Keep this check at dispatch even if
  the provider needs less. Match all guards, copies, completions and
  destruction events in order and compare all observable exits. This is
  a sufficient proof. A failed proof need not imply an unsafe implementation.
* At dispatch bind the saved receiver separately from the handle slot.
  Apply the public access requirements and compose the model's ordinary
  publication. Signature-only moves use the same transfer as primitive
  moves. Model reachability for semantic analysis never implies runtime
  reachability.

[Relay](../tests/feature_tests/polymorphism/399_virtual_effect_model/main.rg)
uses different providers through one wrapper. Controls 400X–402X distinguish
wrong origin, incompatible signature and stronger entry demands.
[Executor](../tests/feature_tests/concurrency/509_virtual_executor_contract/main.rg)
uses one submission relation for inline and threaded dispatch. 510X checks
that even executing inline cannot restore authority before synchronization.

### A receiver with no captures

The receiver's reference leaves form one optional frame. A provider
can bind the frame, including the direct capability case below, or prove
that its plain receiver implements only outcomes independent of the
entire frame. Omission does not allow partial mappings, unknown types
or a choice of private fields based on a matching leaf type.

1. For a capture-free projection, verify that each removed input is
   preserved. Remove only positive direct entry demands entirely inside
   that frame. Walk the remaining roots, including guards, ordered uses
   and other inputs' post-values. Reject any dependence on an omitted
   coordinate, including an alias decision. A provider can omit private
   result backing only when all its retained properties describe a
   dormant region with no live grant, contents, custody or acquisition.
2. Try the entire graph first. If a factored outcome exports a capture,
   bind the result discriminant's draw once per row. All its columns
   use the same row. Keep unrelated choices symbolic. Apply the same
   projection to check implementations and prepare dispatch. Compare
   provider arms with the projected alternatives under one injective
   coordinate mapping.
3. Guard the model and its projected alternatives by the presence of a
   storage identity before their first obligation. The whole-frame rule
   permits one witness even if several leaves alias. Ordinary composition
   carries this guard through wrappers. Only a proven plain receiver can
   supply structural absence. Such a missing place cannot overlap a write
   to another place. A dormant argument or an unavailable permission
   alone cannot justify this reduction. An independent write to a missing
   place is invalid.

[Lookup](../tests/feature_tests/_support/virtual_roles/lookup.rg) has
two potentially aliased references and a factored optional result.
403 calls it through one wrapper with and without captures. 404X–406X
exercise wrong provenance, expired observations and suspended grants.
[Submission](../tests/feature_tests/concurrency/511_virtual_executor_capture_frame/main.rg)
uses a common caller for acceptance and refusal. Rejection still consumes
the offer and returns authority. Acceptance still requires completion.

### Where a receiver role lives

The boundary key is a formal place, including the path to the handle and
the step into its receiver. Record the declared role only where a method
uses it. Compose a callee's path with the argument place. Taking an address
cancels one dereference. The resulting path requests a layout, never a
particular origin or a separation proof. The reaching graph values bind
the observations. Two fields can name the same receiver, or share only
one capture, or have different frame presence. Each complete path gets
its own demand. Conflicting models at one path still fail closed.

### Binding a public role to a private slot

Use [capture declarations](../description/134_virtual_types.md#safety-across-implementations)
to relate two different namespaces. A public role is a field of an
effect model. A private projection is relative to the selected provider.
A declaration selects the slot. The graph supplies its observation, its
saved generation and all access checks at the point of use.

* Follow the selected conformance's exact module template. Resolve the
  role name and field projection once per proof. Check the same binding
  forwards for refinement and backwards for mapped region bounds. A
  region bounds a footprint and can impose separation. A capture only
  identifies a slot. The singleton shorthand inspects the full types.
* Match receiver ports by the declared path, property and typed suffix.
  If reduced port order differs, project the model into provider order
  using the ordinary graph projection. Preserve the partition of ports by
  place up to a bijection, including the distinction between root,
  projected, borrowed and frame-local storage. Comparing numeric region
  identifiers would make an unused private field observable.
* A wrapper requesting another wrapper's public projection keeps that
  exact path. Only the step onto a concrete receiver uses the binding.
  A subsequent call through a saved release service starts its own
  projection. No method bodies participate in slot lookup.
* The publication session indexes explicit projections by the fully
  bound contract (including associated arguments), receiver record
  and model field. Building this index visits
  the erasures once. Each key has one answer. A conflict is unsupported.
  The index contains neither current observations nor executable targets.
  Conformance may compare a quadratic number of port pairs, plus path
  checks and the cost of projecting each model arm if needed. No search
  over permutations is involved. Dispatch retains the model's original
  coordinates. It adds no runtime metadata.

Direct reference fields cover the current declaration. A projected
service reached through another loan requires that intermediate
observation, its current authority and an independently named lifetime
for each surviving result. Keep rejecting a missing proof. In particular
binding a release grant does not authorize use of a delegated source.
The [reordered provider](../tests/feature_tests/_support/virtual_roles/reordered.rg)
uses a private slot unrelated to either public observation.

The capture-free proof can use a typed leaf inside an outer
role. An unresolved origin is insufficient. Conformance requires stable
captured observations, so a wrapper must not publish a snapshot
simplified under a dispatch guard as a write to the receiver. A move or
destruction owns the carrier up to its stored observations. Further
dereferences belong to the invoked operation. The destructor can still
have ordinary effects through them.

The [pair](../tests/feature_tests/_support/virtual_roles/pair.rg) and
[guard](../tests/feature_tests/_support/virtual_roles/guard.rg) check
these rules through calls and cleanup. Page release uses the same path
through an allocation's saved handle. A direct FFI receiver omits the
frame. A `Memory` receiver must provide it. A logical authorization
requirement may be covered by an actual write check on the same entry
grant. The converse fails for a lifetime-only loan.

### Separating uses from retained roles

The [reservation model](../core/memory/heap_allocation/Allocator.rg)
uses a borrowed service for the lifetime and for release. Distinguish
the service from its authorizing grant and from unrelated accesses
during the call. The C and page cases below share one transformation.
The remaining rows describe obligations that still need representation.

| Provider | Required during reservation | Retained on success |
| --- | --- | --- |
| C heap | Foreign authorization | Direct FFI release receiver and FFI anchor |
| [Two-source heap](../tests/feature_tests/_support/heap_sources/sources.rg) | Delegated source access and foreign authorization | FFI release and anchor. The source may cease to exist. |
| Page mapping | Access to `Memory` including the page size and foreign authorization | `Memory` for both release and lifetime. Release uses its captured authorization. |
| Arena | Arena state and potentially a backing allocator | Arena receiver and a separate domain invalidated by reset |
| General purpose | Allocator state and potentially a backing allocator | Allocator receiver and an anchor from the selected backing |

**Checked at static selection.** A direct path to a reference field and
a named region mapped to that field now select the same referent in
the graph. Check the type and permission before matching the surviving
ports. Named regions include the locating read of the receiver. A direct
bound on a stored reference needs a separate bound for that read.
An ordinary write to plain data can leave it occupied. That postcondition
requires the declared write target and a retained graph. It changes no
other proof of generation, observed identity, authority or custody.

The real-core test `compositional contract separates the mapped access
from the retained release observation` uses an external contract to
call `map_pages`. A temporary gate can expire after reservation. The
captured FFI grant must still be live at release. The provider cannot
declare the sibling field even if the caller passes the same object
twice. Changing the allowed result dependency to the gate fails too.
This tests both spellings of the transient bound. It does not erase the
provider or infer a new lifetime for the release operation.

**Checked at erasure.** [414](../tests/feature_tests/polymorphism/414_virtual_reservation_providers/main.rg)
passes a page provider and an independent external record to the same
erased caller. Both release through `Memory`. The external
[reservation contract](../tests/feature_tests/_support/virtual_reservation/source.rg)
used in 415–419X also reads a permission through a second receiver field.
The implementation can refuse before reserving. The public model must
check each mapped access on entry in every arm, including refusal. It
has to demand the selected generation, backing, occupancy and physical
access. A logical grant or a check in just the successful arm is insufficient.

* Resolve a named region against the provider type. Match the same typed
  path against the model, even when private scalars move the field. Use
  that resolution both to bound accesses and to select the permitted
  result sources. Apply outcome clauses under their corresponding tag.
  Check the implementation and the model separately. Only the public
  effects participate in an erased call.
* When forming a handle, compare the observed generations of distinct
  domains. Several paths in one domain may alias. Use an ordinary
  inequality obligation so the comparison survives substitution.
  Ordinary references require no new separation proof.
* Restrict the receiver observation by each mapped reference slot's
  version. Updating a slot or an enclosing value renews that version.
  Changing a sibling scalar cannot expire it. A slot supplies neither
  authority over the target nor a new dependency of an already returned
  owner. The next call through an old handle fails. Rebuild the handle
  after retargeting. The current proof accepts a direct lexical record
  with tracked writes, without a writable alias to the receiver. It
  conservatively expires the handle on any mapped slot rewrite.
* These are graph effects. The slot requires a generation and a backing
  bit per distinct mapped path during lowering. Path lookup scans local
  ports. For M paths there are at most M(M−1)/2 comparisons at construction,
  only across domains, with O(M) temporary snapshots. No new runtime
  fields, destructor on the borrowed handle or dispatch tests are needed.

### Binding a direct or nested capability

A role can use a service S, require its grant G and return S as an
erased release receiver. The service can also be the grant itself.
These are different bindings of one publication. No provider tag or
runtime test chooses between two safety models.

1. Propagate demanded dereferences through ordinary arguments and
   receiver paths. Keep the public shape at the erasure step and use
   typed fields after that step. The observation stored at each load
   determines the next place. Merely knowing a path grants no access.
2. At conformance, try the ordinary typed correspondence. A direct
   binding may contract one unchanged, read-only outer role onto its
   single nested reference. Require the exact terminal type, the same
   permission, a plain target and the declared slot binding. Reject
   other captures, incompatible paths, typed reference
   results and writes through the eliminated role. An erased output must
   actually carry the service identity.
3. For that proof only, project the outer entry demands and bind its
   generation identity to G. Preserve the checks on G. Use the existing
   frame projection and compare complete effects, including nonreturning
   paths. Any remaining dependence on a discarded input blocks projection.
   This is aliasing of two roles in a proof, distinct from absence of a
   frame. The ordinary frame guard still requires an observed identity.
4. At dispatch, keep the full model. On a direct binding, load the grant
   and the returned observation from the same slot and saved generation.
   Never resample a current generation. A nested service keeps both loads.
   Native acquisition checks the grant before issuing a receipt or taking
   the failure edge. Cleanup independently checks the saved release
   receiver and whatever authorization it needs then.

The C heap library takes one evaluated reference as the argument of
`_reserve_heap`. Both release and the anchor use that observation. The
current proof cannot in general identify two loads of a replaceable
field with that one argument. Do not equate their syntax. A future
reduction must prove that both loads see the same version, including
through aliases. The helper is an ordinary call in Debug.

The model allows a private scalar update in the provider and a read of
the service. A blanket root write bound cannot express the second access.
The model is ordinary library code. The compiler has no allocator names
or private field offsets. The declaration adds no runtime storage.
For a signature-only acquisition through a mutable FFI input, the
existing access language needs `writes(ffi)` to cover its grant. This
is a conservative bound. A retained model can distinguish a logical
authorization check from a physical write.

**Remaining boundary.** The stored source in 396–398X has a separate
receiver and access footprint. Neither a write to the provider nor a
grant for release permits calling that source. Require its traversal
and access even on refusal without retaining the source in the result.
An arena reset needs an independent lifetime witness. Do not recover
concrete providers, search field permutations or give a root write
transitive authority.

## Distinct properties

| Property | Question | Does not establish |
| --- | --- | --- |
| Transfer | Can responsibility and the required authority move to another execution? | Simultaneous access or unrestricted migration between physical threads |
| Concurrent operation | Can this operation overlap other specified operations on the same region under a verified protocol? | Object lifetime, safe destruction, or concurrency of other methods |
| Cleanup | Where, under which authority and by which owner can destruction occur? | Permission to mutate or share the payload |

These properties supplement validity and ownership; they do not replace them.
An unsynchronized provider may be usable after exclusive transfer if its execution
requirements permit it. A provider may support concurrent release without
supporting concurrent allocation. A payload may be readable elsewhere while its
cleanup must return to the originating domain.

Neither a readonly handle nor a lifetime dependency proves any of these execution
guarantees. A readonly method can still follow a mutable captured reference.

## Operation obligations

Describe an operation by a conservative bound on:

- Accessed regions, including indirect captures, and the required access mode.
- Execution restrictions, including affinity and permitted migration.
- Synchronization preconditions and the publication guaranteed by its transitions.
- Retained resources, latent operations and responsibilities created or discharged.

The same description applies to selected cleanup as to an explicit function call.
Infer effects through ordinary calls and verify implementations against their
contracts. A closed access bound such as `writes(self.state)` describes reachable
storage; it does not certify synchronization or execution on another thread.
Unknown effects remain unknown across erasure, recursion and foreign calls.

Do not equate a resource's lifetime dependency graph with its access-region graph.
Two independent allocations can depend on one provider. Access to their bytes
need not conflict, while their destructors may conflict through that provider.
Keep those relationships separate and retain the latent operation's connection to
its exact captured capability.

## Erasure at an execution boundary

The [refinement rule](resource_authority.md#composition-and-erasure)
separates provider conformance from caller authorization. Verify each
construction against its declared interface. At the dispatch compose
that interface with the saved receiver, its actual mapped domains and
the current restrictions. A caller can eliminate an unreachable dispatch.
An abort after dispatch still requires the access proof.

For single-result unconditional forwarding the declared input fixes the
route. The checker verifies the equation, frame and access bounds at
handle construction, even with one implementation. The call consumes
the interface directly. This relies on checked construction and entry
restrictions. An import of an arbitrary handle would need equivalent
evidence. Reject an open dispatch without a sufficient declaration. Proof
about one receiver cannot authorize another receiver's hidden references.

A [factory with distinct implementations](../tests/feature_tests/polymorphism/395_virtual_owned_outcomes/main.rg)
also closes its result when access is bounded and the entire value is
described by initialization, one outer discriminant and fresh custody.
At construction, check the frame and access obligations even for one
implementation. Prove each required token fresh and each inactive token
absent under the corresponding outcome. At dispatch, use the same type
paths and ordinary vacancy checks. The alternatives belong to the public
result, so adding an implementation adds no alternative to the client.
The client must allow either outcome even if one implementation always
fails. No runtime witness or test is added.

This rule cannot create a captured observation, an acquisition, a
transfer of execution authority or a release operation. An ownership
clause alone gives no such evidence. Check exact forwarding separately
because the identity of the input must survive.

### What crosses the handle

Demand for a handle and for its receiver's contents are distinct.
Propagate the latter through a wrapper only for a formal path that
crosses the handle. A closed method can read its receiver under its
contract without importing the private layout into each caller.

The public model can name a capture by a path relative to the receiver.
Only the evaluated handle supplies the actual storage and generation.
Check that expiring a stored reference in one instance still prevents
its use with another instance live. Replacing a reference field can
change the current target. Copying a handle must neither snapshot its
receiver's old field values nor retarget the handle to a different
receiver later assigned to the source variable.

## Separating acquisition from establishment

Use [`acquires(result)`](../description/134_virtual_types.md#owning-and-fallible-results)
when the library can choose how to release the acquisition after dispatch.
It strengthens the ownership guarantee on one outcome. Prove an issued,
unspent receipt on that outcome and absence in inactive leaves. Forwarding
a caller's receipt needs `transfers` instead. Reuse the result shape,
outcome predicate, receipt ports and vacancy checks. Neither the number
of implementations nor their private fields enter the caller's summary.

The [external heap module](../tests/feature_tests/_support/heap_sources/sources.rg)
keeps the acquisition interface private. It admits two sources with
different implementations that both use the C heap. It passes the receipt
to ordinary establishment with the matching release operation and its
live anchor. The library owns the physical compatibility argument.
Allowing an arbitrary source behind that private interface would break
it. The contract proves neither physical compatibility nor establishment,
initialization or any right to reuse a spent receipt.

Use this split when the consumer controls establishment. For an arena
subrange or an owner that hides its own deallocator, check the following
stronger relation instead. Keep those cases out of `acquires`.

## Checking a result role

The [adopted rule](resource_authority.md#adopted-interface-rules) adds
a guarantee on a particular result under a particular outcome. Start
with storage and its release operation. Reuse an existing explicit
carrier whenever its type and contract already express the guarantee.
Avoid a general predicate language.

Consider [Allocator](../core/memory/heap_allocation/Allocator.rg). The
following is a proof obligation, independent of the source spelling.

| Contract component | On success | On allocation failure |
| --- | --- | --- |
| Value | An owner in the active result payload | No owner in that payload |
| Storage role | The owner controls a range under the declared grant, lifetime and permitted parent coverage | No range exported here |
| Release role | The actual disposition is bound to this owner and range with its own operation bound and captures | Account for any provisional acquisition in the implementation |
| Accesses and effects | Include preparation, provider calls and cleanup | Check the same prefix obligations up to failure. A false success tag alone cannot prove rollback |

Use the following implementation strategy.

1. Resolve the outcome and result path against the completed contract
   types. Allocate a formal role for the resource and connect its
   lifetime, possible coverage and release operation. Never require
   private fields in the client or name a particular allocator.
2. At implementation checking, bind that role to the actual output
   after result construction and exit cleanup. For every applicable
   returning edge prove the complete relation under the **same guard**.
   Proving that some range is valid on one path and some release method
   exists on another is insufficient. Verify against all legal inputs
   and frames. An implementation without a successful return creates
   no concrete witness. A client still reasons from the declared bound.
3. At dispatch, introduce an unknown satisfying the proved interface.
   Bind caller-relative captures and parent restrictions. Keep identity
   with the returned value. Projection or forwarding preserves it only
   along verified paths. This role describes access through operations
   on the owner. It grants no source-level access to its private fields.
4. On replacement through any alias, update the affected guarantee.
   Transport it on an exact move, reprove it for a new value or lose it.
   A capability required by the declared type must be restored before
   observation through that interface. Disposing consumes the current
   owner's duty under its actual operation constraints.

**Two different extents matter.** Keeping the new payload outside an
old payload is insufficient if releasing the old reservation overwrites
the new one. Include metadata, release footprints and effects on parent
storage when establishing coexistence. A child of an arena may need only
logical retirement. Its backing stays dependent on the parent. A range
guarantee implies neither a fresh heap acquisition nor arbitrary access
to the rest of the parent. Keep the explicit geometry and `preserve`
checks in the library until the stronger contract and the implementation
jointly cover every conflicting extent. Preserve any runtime validation
still required for physical bounds.

## Carrying a stronger guarantee without splitting every type

Consider [String](../core/strings/string.rg). One constructor takes
`Virtual#(Allocator)` and another takes `$$&CAllocator`. The
[C allocator](../core/memory/heap_allocation/CAllocator.rg) can capture
the FFI capability directly or capture the shared provider for release.
The [erased release interface](../core/memory/heap_allocation/Deallocator.rg)
declares receiver writes and a foreign authorization model. Even an
isolated native free with a closed access bound does not establish
isolation for that erased method.
Special constructors for each transferable allocator would multiply
across every collection and wrapper.

Require a **verified guarantee on the particular operation** carried by
a value. Keep the common data representation. Extending the contract to
express that guarantee leaves the current unqualified method weak.

1. At construction, allow a provider to opt into a stronger public bound
   on a method, using the existing access, isolation and capture rules.
   Verify every implementation claiming that bound. The ordinary weaker
   contract remains usable alone. Never infer the stronger public promise
   from one implementation body being available.
2. Let a factory promising that capability on success bind it to the
   release operation in the returned owner. The capability can differ
   from the factory receiver. Prove that relation on every success.
   No output promise follows merely from the factory being safe to call
   concurrently. A pure forwarding helper transports the evidence with
   the value. A method returning a newly chosen provider has to promise
   the bound again.
3. Keep the stronger method contract as a static requirement on an
   operation through a formal role. A wrapper forwards that requirement
   rather than specializing its body per provider. At a join retain only
   guarantees common to all possibilities under the surviving guard.
   Changing the release handle changes its evidence. No table lookup
   or authentication by pointer comparison is implied.
4. At a worker boundary require the stronger declared view for every
   operation actually needed, including cleanup. Apply its declared
   footprint and isolation, then check actual authority and affinity.
   A caller with only the base contract cannot upgrade it by assertion.
   It may keep the owner local and lend a bounded payload instead.

Attach the operation bound to the result role above. If the operation
is selected separately, require the refined capability before erasure.
Preserve the [existing dispatch rule](../description/134_virtual_types.md#access-bounds).
The two-pointer handle need not grow for facts proved at construction.
If selection really depends on a runtime property, the library must
expose a checked result distinguishing success and failure or decline
the stronger operation. Retire provider-specific constructor families
only once the common API can communicate the guarantee.

**Discriminating case.** Build two Strings through identical helper code.
One can release only on its origin. The other can release remotely.
Move either through a choice, an erased exact forwarder and a collection.
If the choice is still known the selected guarantee can survive. An
arbitrary extraction with no common guarantee cannot authorize worker
cleanup. A collection meant to support that operation can instead require
the bound at every insertion and edit. One unchecked mutation through a
saved reference would invalidate the whole argument.

## Implementation map and confirmed gaps

Start from descriptor validation in
[the production checker](../src/4_semantics/safety/compositional_checker.zig).
Trace each operation from its declared inputs to the implementation and
back to caller-visible regions. Coverage of some descriptors does not
establish general contract support. Use polymorphism fixtures
[173](../tests/feature_tests/polymorphism/173_virtual_relocates/main.rg)
and [82](../tests/feature_tests/polymorphism/82_virtual_safety_contract_invalidate_input/main.rg)
as positive controls for relocation and invalidation. Require precise
diagnostics for nonconforming implementations, stale input aliases and
overlapping destinations. Check forwarding a pair of owners separately
from constructing the handle.

## Authorization through calls

- Reading a handle slot, reaching its erased receiver and following a named
  captured region are different accesses. Preserve each locating read,
  intermediate generation and complete projection path. Retargeting must
  invalidate old evidence, including when a later argument changes a slot.
- A bound on one handle cannot authorize another handle or its siblings.
  Compare physical footprints even for distinct input paths. C union
  alternatives can overlap while retaining separate cleanup identities.
- Preserve conditional conflicts through wrappers, erased callbacks and
  selected cleanup. Check accesses against authority at the operation.
  Completion later in the same function cannot authorize an earlier write.
  Cover concurrency cases 96X–106, including shared reads, two outstanding
  receipts and disjoint actual arguments.
- An unknown native or indirect effect may conflict with any pending loan.
  Reject when compatibility is unproved. Without such a loan, still check
  backing validity, observations and cleanup. An audited foreign bound
  grants neither fresh storage nor thread permission. Reject writes that
  could clobber hidden references.
- Check stable views over independent backing during unrelated work
  ([reference example](examples/reference_backing/main.rg), fixtures 121
  and 177). Contrast expired providers, changes to intermediate references
  and access through aliases of loaned storage. Sequential access after
  completion still needs a live observation.
- For erased heterogeneous collections, preserve hidden retention,
  replacement and cleanup obligations through outputs and delegation.
  Require execution cleanup identities before supporting erased consumption.
  A verified common interface may be used without listing every provider.
- Exercise forwarding executors and collection access after completion
  with concurrency fixtures 115 and 143. Include partial launch, wrong
  and duplicate completion, multiple readers, stale guards after
  reacquisition, derived loans and cleanup with an incompatible provider.
