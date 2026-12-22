# Safety integration and acceptance

[Release order](0.5.md) · [Graph design](sparse_effect_graph.md) ·
[Programs](safety_repros/README.md)

## Cross-boundary evidence

The [matrix](safety_repros/check.sh) has 31 programs after adding the
acquisition controls. Debug object emission on Linux with one frontend
worker gave seven builds, five intended rejections and 19 unsupported
programs. Thirteen share
one System dependency. A blocked negative supplies no evidence of detection.
An object build alone cannot establish that cleanup runs correctly.

| Boundary | Programs | First result |
| --- | --- | --- |
| Structural values | projected_init | Built |
| Acquisition | types 432 and 433X | Repeated acquisition through an owner and helper built, second move through the saved reference rejected |
| Backing lifetime | array_loop_heap, array_view_live, array_view_failed_growth, array_view_stale | Three built, stale view rejected at the saved read |
| Hidden owner | array_owner_custody | Opaque transfer in MaybeUninit |
| Erasure | array_view_two_allocators, polymorphism 173 | Dispatch blocked, relocation built |
| Control and custody | decision_outcome, decision_custody, decision_custody_stale | Outcome blocked, owner loop built, old observation rejected at the saved move |
| System | Allocation, DynamicArray and String controls including four negatives | Foreign signature or access contract in network.rg |
| Cyclic calls | polymorphism 41 | Recursive effects unsupported |
| Outstanding loan | concurrency 01 and 06X | Worker input in future.rg lacks a verified handoff |
| Isolation | c_interop 141X and 143X | Rejected nonplain global storage and unknown native effects respectively |

### What to change next

Keep the reduced graph. Concentrate work on **which value crosses a
boundary and what the continuation still owes**. The first implementation
test is the [two-owner example](sparse_effect_graph.md#one-example-across-boundaries).
A direct move, a move through an observation and a forwarded call must
agree on the selected owner, its saved observations, the vacated place and
the destructor that can still fail. Replace independent syntax walks for
these facts. Use the same selection when an owner enters hidden storage,
a Virtual implementation or an execution request.

* Test a continuation that never returns alongside one that does. Checks
  in argument evaluation, cleanup and earlier iterations still matter.
  A nonreturning callee must block later effects even when it has no
  checks of its own.
* Test rejection, acceptance and residual responsibility separately.
  A refused reservation or start preserves the actual prefix. A successful
  transfer leaves exactly one responsible carrier. Completion restores
  only the matching permissions. Destruction of a selected member still
  leaves the other members to account for.
* Require inclusion of another iteration, including failures and surviving
  captures, before using an abstraction on recursive calls. Scalar growth
  on a heap exercises a loop but leaves dynamic ownership open.
* Keep the independent probes. Fixing one System prerequisite may move
  thirteen first diagnostics without changing any of the above proofs.
  Compare released publications and peak live memory separately with
  [the active frontend benchmark](../docs/compiler-performance.md).

### Structural evidence

Indirect record writes transport stored reference leaves through the
ordinary value transfer. Direct stores and normal call continuations
reflect each changed projection into competing borrowed views using a
symbolic identity test on the enclosing places. Both origin and observed
generation follow that decision. The direct and forwarded controls read
the new referent through an alias, reject its use after destruction and
retain the old referent in a distinct record holding the same address.
This covers matching paths on same-typed root borrows. General subobject
overlap and opaque element identity remain open.

The independent `projected_init` and `array_loop_heap` programs ran
natively on Linux.
Borrowing a subtree of a copyable result record across a call
materializes a private lexical place. A stored observation written
into a detached result takes its backing validity from the selected
storage at call exit. Tests destroy one referent and distinguish
sibling reads, stale reads and incomplete publication.

The three stream initializers and process argument acquisition ran
natively on Linux. Startup queries retain FFI obligations. Their audited
empty footprint covers Argi memory only. Windows can configure the
console or prepare a process-wide argument cache. Neither operation
establishes isolation or grants reference validity to an integer address.

A direct store into a materialized result field and an indirect store
now use the same storage write operation. Structural transfer resolves
source paths relative to the selected destination subtree. The projected
result controls alternate direct and call-mediated writes in both orders
and check that the last write determines the observed referent.

Each separately addressable subtree has one storage version. The other
leaves of these reference-bearing records need only an occupancy bit.
A write to a parent commits its descendants. Reading a subtree checks
the covered positions at the load, even if a subsequent write would
make the eventual return complete. This includes passing a value to an
unused parameter and copying a reference without dereferencing it.
Normal publication checks the entire result. These controls cover
direct and call-mediated construction. Simultaneous exposure of a
parent and a descendant still requires an overlap relation. Giving
them independent lexical identities would falsely prove separation.

Argument checks also run before a nonreturning call and before an
infinite loop. A covered backedge still publishes all reachable failures.
The isolated entry controls check that a conditional global access
survives that reduction. Check observable destructor counts on both
backends separately from static acceptance.

### Two owners across a call

The storage publication test establishes two regions, retires either one
or keeps both, then returns an owner through an intermediate function.
Its two fields can denote the same live region or two independent ones.
The caller can retire each live region once. The repeated retirement
fails at the second use of that region. A graph control permutes the
result interface and hides a still-owned local to check that projection
retains the destruction obligation. This covers named storage, leaving
an unbounded population of hidden members open.

The frontend test `compositional cleanup follows the surviving owner`
checks eight combinations of direct and forwarded calls, selected owner
and aliased captures. Move both arguments into lexical owners. One is
destroyed before return and the other after the caller retires p. Only
the latter destructor can observe expiration. The result depends on the
selected capture, even when both arguments refer to p. A consuming check
must resolve its token after substitution whether the actual carrier is
a lexical place or another parameter.

`decision_custody` also ran natively on Linux. For a known lexical
destination the replacement plan freezes the selected generation before
preparing the new value. The VM tests compare destructor order and the
captured arguments after direct and indirect writes. Consuming the old
destination during preparation fails before its cleanup. Only the writer
observes the renewed generation. This leaves unknown destinations and
overlapping projections open.

The Virtual transfer test uses the same forwarding proof on an owner
with a captured observation. A helper can preserve the owner. Rebuilding
it with the same capture fails the contract. Retiring the capture before
cleanup fails at the destructor. This checks descriptor conformance and
a statically resolved call. It leaves dispatch through the public effect
alone, hidden membership and pending loans open. Keep the two cleanup
sites distinguishable when selection hides the other member.

### Moving a subtree between known places

Relocation and initialization of a vacant owner field use the same
structural transfer. Each owned child moves its custody and changes
the versions of the two places. Stored references carry their original
observations. The transfer does not move the referents. The nested
replacement test repeats the call in a loop and checks the surviving
sibling, an old child view and expiration of the new referent separately.

An opaque selection currently proves access to a slot for one operation.
It cannot supply the source subtree for a later extraction. The missing
relation is membership of the stored value in the retention domain,
including its dependencies and outstanding custody. Repeated insertions
must preserve prior members even when the selection handle is consumed.
Do not infer that the domain is empty from one extraction.

## Next integration slice

**A place keeps one current state across direct access, borrowing, calls
and cleanup.** See the [design invariant](sparse_effect_graph.md#one-current-state-per-place).
Whole lexical owners now use their place's occupancy and custody directly.
An address expression captures the entry generation without a writable
snapshot slot. A saved reference captures its origin, generation and backing validity
at the definition. Each copy reads its immediate producer. Retargeting
the source field leaves that copy unchanged. Resolve projected borrows
after connecting the copies so that a borrow through a copied parameter
still depends on the selected owner's field generation. By-value parameters
still use a temporary receiver when addressed.

### Authority across an effect boundary

The graph test `compositional fixed and stored selections` compares a
fixed place with an observation copied from it. Across all combinations
of backing validity, generation equality, read grant, write grant and
occupancy, an RHS read precedes the write check. A grant supplied by the
callee can authorize its continuation. It cannot authorize an argument
already evaluated. This test assumes an authorized grant transition.

A lexical owner starts with disposal authority even when declared
constant. Binding a reference restricts what the formal can do with
the reaching grant. A readonly formal receives no write grant and must
preserve that port on normal return. A writable formal receives only
the reaching grant. Multiple views can therefore disagree about
mutability while sharing one custody obligation. Moving or destroying
an occupied owner requires write authority even for an empty destructor.
Inactive cleanup does not demand that authority.

The graph test `compositional binding withholds` covers independent read
and write grants. The frontend test `compositional owner views` exercises
both argument orders and automatic cleanup. The two graph tests
`compositional exclusive loan` check a full exclusive handoff. A movable
execution receipt names one execution. Each lent place retains a matching
identity that follows storage aliasing. Issuing the receipt and consuming
it bracket the transfers so one execution can cover several places.
Both grants must be present at handoff. Restoration requires the matching
live receipt and both grants suspended. It changes neither occupancy nor
generation. A pending place cannot be projected out of a retiring frame,
even when the receipt remains visible.

The frontend publishes a typed lend effect and composes it at ordinary
call boundaries. The packet must remain readable for the synchronous
copy. Each unconditional mutable reference to plain storage supplies an
observed generation and two grants. One fresh receipt suspends the grants
and identifies the pending execution on each selected place. The
`compositional worker lend` test inspects a real Argi wrapper and executes
its summary on two captures. It checks preserved occupancy and generations,
the common token, revoked access, missing authority, stale observations,
an existing loan and late aliasing.

This first protocol requires separation between the packet and loans and
among exclusive loans. Pairwise obligations cost quadratic space in the
number of captured references. Coalescing identical loans for a single
worker still needs a proof that their uses are compatible. Shared,
conditional and indexed captures remain unsupported. A private temporary
opened for a by-value argument still assumes exclusive access. Connect restoration only to a certified completion
or a failed submission that never handed off its inputs. The native
adapter in `core/memory/execution_access.rg` checks the accepted handle
and performs the join. Receipt equality alone cannot certify that event.
Keep shared loans and worker payload access unsupported until their
respective grant and payload obligations are represented.

### Isolated entry and payload access

An isolated native callback may receive structurally plain data by value.
Check the entire signature before reducing unused inputs. A control input
can select any branch, so discharge obligations in every alternative
without granting ambient module access. The frontend tests exercise
native records, a nested unused raw pointer, conditional global access
and helper calls.

The worker buffer enters the graph as a hidden reference parameter.
Its receipt is required even if no field is read. The declaration checks
the invocation operand and the anchor. Its typed contents use the same
projection path as copying a record through an ordinary reference.
The two `compositional worker` tests check that an unbound callback
cannot obtain the buffer and that a copied record preserves which field
selects a vacant referent. The latter runs through ordinary functions.

The semantic graph lowers `invoke` to a value sequence that prepares an
argument record and calls through its projected fields. Structured flow
now routes a declaration's initializer to the point where its result is
evaluated. An embedded result runs once before trailing cleanup. A detached
result runs after the statements. Discovery of acquisition and custody
paths and transfer use the same binding and operand. This also applies
to the prepared operand of a replacement. A call returning Void initializes
its destination on normal return.

The `compositional sequence` tests check both result positions, execution
of a counter update with empty packed arguments and an invalid read in
the invoked function.

Private records carrying observations now track occupancy at the leaves
when a move can consume them. Taking a field empties its slot and keeps
the snapshot available to the destination. Two fields may observe the
same referent and still move independently. Taking the whole record
requires all its parts, including plain fields. The same rules apply to
the temporary prepared by `invoke`. Exposed slots need updates visible
through aliases and cannot use private occupancy alone.

The `compositional private` tests exercise packed invocation, field moves,
conditional consumption, reuse and a mixed record returned by a call.
Keep checking stale referents independently of slot occupancy.

The trusted core boundary now includes the existing
`_initialize_task_output` operation. Its body checks layout and performs
the native move. The adapter must supply aligned, disjoint buffers that
remain live for the callback. The local anchor cannot establish those
facts. No new runtime metadata is generated.

The worker summary carries the plain output type and a separate place
bound to the invocation. Publication consumes the supplied argument
according to its ordinary lowering, requires the execution receipt, checks
backing, generation, write access and vacancy, then sets occupancy.
The worker test executes the inferred graph with distinct buffers and
rejects a second write, stale generation, missing receipt, expired
backing and denied write access. For workers declaring an output through the primitive, the graph requires
vacancy at entry and occupancy on the common normal exit after cleanup.
An early return that skips publication retains a failing obligation.
An abort does not owe an output. Output carrying dependencies or custody
remains unsupported.

In the December 20 single-worker Debug rerun, concurrency 01 and 06X
reach the unbound worker entry at `future.rg:22`. The other fourteen
first results are unchanged. Neither case reaches the caller conflict.

Borrowed submission now passes the same immutable entry and typed
snapshot to the lend operation and request builder. Only the builder
erases the input pointer. The checker compares the specialized lend
signature against the cached worker interface, including an unused
input and the presence and type of its output. The worker handoff test
rejects same-width signedness substitutions on either side. An ordinary
callback cannot supply this interface.

The signature check grants no authority. The worker entry rejection
remains in force.

A by-value execution receipt now has a linear leaf in addition to
custody. The selected primitive signature identifies its type. Packing
and forwarding use the same move and vacancy rules as storage receipts.
The worker handoff test inspects a helper that reverses two receipts
through a call. Both sources must be empty and each field must retain
the corresponding entry identity. Binding both inputs to one receipt
fails independently of the owners. This tests the helper summary inside
a rejected program. Borrowed receipt mutation and completion remain open.

The checker now composes the worker with a private branch of the lend
summary. The native adapter supplies fresh input and output buffers.
Captured leaves bind by projection to the lend interface. Each pending
place must match the receipt before the worker gets its grants. The
submitter keeps the original suspended state. Occupancy of a capture
remains symbolic. The two-field test writes and reads the first capture,
then checks that a read of the second still needs initialization, even
on a branch ending in abort.

Direct occupancy predicates on captured entry cells now become ordinary
requirements before the lend transition. A wrapper carries them to its
caller with the worker diagnostic. The same summary accepts a vacant
first capture written before use and rejects a vacant second capture
read before initialization, even on a path that aborts. Derived checks,
private buffer obligations and unresolved guards still fail closed.
Worker writes do not reach the submitter through this projection.

The fresh receipt term now binds the selected worker at the lend call.
The primitive stays parametric. The returned receipt and pending captures
share the same producer. Composition renames the fresh instance but keeps
the function identity fixed. Contract comparison distinguishes callbacks
with identical signatures. The worker identity exists only in the checker.

This records which worker the loan authorized. It does not prove which
entry and packet reach the native adapter. Next, prove that submission
preserves the entry, snapshot and receipt together. A different request
must not reuse a matching signature as authorization. The standalone
callback entry stays blocked until that use is accounted for.

Prove the buffer lifetime through callback return, including the anchor
after ingress. Keep it separate from generations and grants of captured
places. Reject unbound, mismatched and repeated handoffs. Passing a
receipt availability check alone cannot authorize an invocation.

### What the current binding proves

[173_virtual_relocates](../tests/feature_tests/polymorphism/173_virtual_relocates/main.rg)
executes through both the VM and LLVM. The call boundary resolves exact
place identities, matches each outgoing custody token to its destination,
and checks entry obligations. The VM also checks a helper which
refills its first source through a different argument. A failed separation
obligation rules out normal cleanup while remaining in the composed graph.

[178](../tests/feature_tests/polymorphism/178_virtual_relocates_aliases/main.rg)
uses saved aliases in both backends. [182X](../tests/feature_tests/polymorphism/182X_virtual_relocates_old_reference/main.rg)
reaches the stale field read. Addressable owner positions come from the
value layout. Direct borrows and saved aliases select that same position
with distinct observation inputs. Local and by-value moves expire prior
field observations, including copies.

Local and borrowed fields use the same custody paths. Destruction retires
the selected subtree on normal return. Keep both controls for a saved
sibling and a stale child, plus the failed write through an older copy
after destruction.

The relocation primitive publishes one reusable effect over its formal
places. Virtual relocation clauses use the same structural transfer.
Every independently owned field must deliver its exact token to the
corresponding destination path and expire the source version. The VM
compares destructor identities and stale observations for a two-owner
record moved directly, through one and two helpers and through Virtual.
A partially destroyed source must fail at the move.

Elementary writes and composed post-values use the same memory frontier.
A proven separation permits adjacent definitions to commute. An unknown
alias preserves their order. Earlier checks retain their captured terms.

Each reachable normal exit must conserve custody independently. A
transfer updates the evaluated referents' flags in
[VM storage](../src/execution/storage.zig) and
[LLVM](../src/5_codegen/llvm/codegen.zig). Callers must never replay these
updates on return. A skipped transfer leaves both flags alone. Tests
compare destructor order on both paths and reject a subsequent read of
the skipped destination. A boolean guard with known opposite arms
constrains the underlying control input and all correlated outputs.

For a factored output, project one place at a time. Follow the control
decisions demanded by its occupancy, custody, generation and child paths.
An entry token may stay in place or move. Two claims must disagree on at
least one shared decision. Each path fixes d distinct boolean inputs and
covers exactly 2^-d of assignments. Disjoint paths account for the whole
token exactly when their weights sum to one. Binary carries prove this
without rounding or enumerating assignments. A transferred source must
renew its generation. The converse fails for a vacant intermediate that
is filled, drained and filled again.

Only the projection needs these paths. The published graph keeps the
conditional terms. Independent destinations do not multiply each other's
paths. A single destination can still have exponentially many paths and
the pairwise exclusion check is quadratic in the uses of one token.
The proof conservatively includes unresolved infeasible paths.

Destruction through a formal reference uses the referent's own custody,
occupancy and generation. Both the direct and forwarded summaries prove
vacancy while preserving the backing. Fixtures 174X and 181X must reach
contract comparison at erasure. Destroying a source or transferring it
on just one path cannot implement an unconditional relocation.

A normal destructor return consumes the current custody token. Its
availability check also roots this terminal use in the graph. Substitution
can resolve it to an entry token from a different position. Retention,
transfer and destruction compete for the same token under the same guards.
A fresh local token discharges the use during reduction. Clearing a slot
alone cannot certify consumption. A slot used as a temporary may enter
and exit vacant even though its generation changes. The caller must
establish vacancy whenever no entry token from that slot is accounted for.

### Guarded entry requirements

A caller may vacate A when a flag is true and B otherwise. A helper can
use that same flag to choose B to A or A to B. Each operation requires
a live source and an empty destination only on the path executing it.
The two exits cannot supply a common occupancy requirement. Keep those
checks on the graph when the caller binds the flag and places. A constant
direction incompatible with either incoming state must fail at the move.

A preceding write can make the checked token conditional on aliasing.
Resolve that selection with the same bound identities used for outputs.
An unresolved selection cannot certify vacancy. A vacancy check proves
absence of an incoming token and never counts as destruction.

The remaining per-exit conservation proof is a migration constraint.
Retire it only when each operation preserves linearity through alias
substitution, branch joins and projection. Test loss and duplication of
tokens independently of final occupancy. Keep earlier violations even
when a later operation overwrites all normal results.

### Next structural boundary

A borrowed record can expose its contents without traversing the
referents of its fields. A stored safe reference contributes its origin
and captured generation. Move both together and clear the source pair.
Keep the referent's backing and authority independent. Taking an address
requires live backing. Only storing the result needs a snapshot slot.

Check both direct relocation and a forwarding call. Destroying the old
destination referent must leave the transferred observation usable.
Destroying the source referent before or after transfer must fail at
the subsequent read. This control covers safe references in owner
records. Opaque addresses, erased captures and indexed or conditional
child custody need their own evidence before broadening that boundary.
An unsupported diagnostic is not evidence that the intended check ran.

### Acceptance sequence

The [publication oracle](../src/4_semantics/safety/publication_test.zig)
applies the production graphs to concrete storage. It compares ordinary
and erased calls, two successive relocations under four alias mappings,
independent and aliased invalidations, and failures before divergence.
Check the state held by each physical cell, including the identity of
the surviving owner. A helper called twice should retain two diagnostic
sites for the same operation. The typed overlap test covers union layout
at the graph boundary. The source-level union relocation still stops at
unsupported lowering before reaching its overlap diagnostic.

1. **Bind the place.** Compare an inline move with the same move through
   one helper, two helpers and Virtual dispatch. Start with a live source
   and a deinitialized destination. Observe both before the call. Check
   the actual storage versions and custody after it. A borrow alone must
   preserve existing observations and leave a vacant slot vacant.
2. **Bind aliases before deriving cleanup.** Exercise two transfers on
   disjoint slots, then reuse the first source as the second destination.
   Compare each final owner and generation with inline execution. Reject
   overlapping operands of one move, occupied destinations, stale reads,
   duplicate consumption and reversed provenance. Exercise a branch that
   skips the transfer and a failure before commit. No unconditional flag
   update may cover incompatible outcomes.
3. **Observe execution.** Use the same evaluated arguments for safety and
   [cleanup annotations](../src/4_semantics/safety/annotations.zig). Check
   both [bytecode](../src/5_codegen/bytecode/lower.zig) and
   [LLVM](../src/5_codegen/llvm/codegen.zig). Require six drops in fixture
   173, two in 178 with saved aliases and check destructor identities
   in a separate control. Run the
   neighboring negative fixtures 174X–177X, 181X and 182X. A rejection
   must reach the intended obligation.
4. **Remove duplication.** Use the same place binding for addressed
   by-value parameters. Keep the private parameter slot distinct from
   caller storage. Derive conditional cleanup from bound effects alongside
   unconditional transfers. Retain checks for
   incomplete aggregates, inactive payloads and borrowed children.
   Reject a design that needs a second interpreter of owner transitions
   to emit cleanup flags.

### Regression controls and remaining gaps

| Area | Keep as evidence | Still open |
| --- | --- | --- |
| Structural values | Optional references through helpers, swaps, inactive siblings and both `optional nested owner` tests | Indirect replacement, saved borrows of replaced records, partial destruction under a parent destructor |
| Virtual | Missing and reversed moves, invalidation by an empty implementation, access through field and parameter handles with distinct receiver layouts | Conditional outcomes, receiver domains and transport of owned results through erased calls |
| Collections | Isolated CAllocator growth, push/pop, saved base through `data` and plain `get_reference` reads | Check multiple Virtual implementations, mutable views and payload dependencies |
| System | Keep the isolated controls independent of System | Audit native access at network initialization before drawing conclusions about the collection programs |

Use the [frontend tests](../src/4_semantics/frontend_test_support.zig)
and [program pairs](safety_repros/README.md). Frontend acceptance, graph
inspection and execution are separate checks. Unsupported lowering,
a crash or a timeout leaves the intended property untested.

## Opaque storage audit

Apply the [inference boundary](sparse_effect_graph.md#inference-boundary)
to the existing [opaque operations](../core/memory/opaque_ownership.rg),
[slot selection](../core/memory/heap_allocation/allocation_slots.rg) and
[offsets](../core/memory/heap_allocation/RawPointer.rg). The following
are review targets. Verify each against the active checker and both backends.

| Operation | Library obligation | Checker obligation |
| --- | --- | --- |
| Acquire and establish | Justify physical provenance, extent and alignment at the acquisition boundary | Consume a valid receipt once. Failure produces no usable region |
| Prepare companion storage | Supply a fresh, reserved prefix and authentic window geometry | Validate the backing observation, parent lifetime and write authority. Preserve the occupancy and custody of payload slots |
| Select and read | Justify membership and initialization of the selected element separately | Retain backing and shape generations, check authority and preserve payload dependencies. A bound alone grants no read |
| Insert, extract or relocate | Justify vacancy, occupied source, separation and coverage of the opaque traversal as applicable | Enforce known moves, transfer custody once and invalidate affected observations. Preserve outstanding owners on failure |
| Mark empty and retire | Account for every hidden element, including partial cleanup | Reject contradictory known custody. Keep domain emptiness, temporal retirement and physical release distinct |

### Erased access and result transport

An indirect call can use the same access contract through a field, a
by-value parameter or a borrowed handle. Check the handle load separately
from the captured receiver. Each reachable implementation must discharge
its entry requirements using those accesses and preserve the safety
state of the inputs. A dereference hidden inside the receiver requires
an additional contract. Keep that negative alongside the stale receiver.

Compare `array_view_failed_growth` with `array_view_two_allocators`.
Both must preserve the observation on failure. The latter also requires
an erased success result that transports custody and dependencies. A
plain access contract cannot express that result. Do not select one
implementation's layout for another or infer success from the failure
behavior of the test provider.

### Reading a selected slot

The range selector accepts vacant storage. Only the returned observation
of `trusted_opaque_borrow` carries a promise of occupancy for the supplied
generation. The backing grants read authority and its generation and the
original anchor still constrain the loan. The checker follows consumption
through nested restrictions and copies. An independently selected address
has its own event identity. The library must invalidate the shared bound
before changing an occupied position through any such selection.

The `array_view_live` and `array_view_stale` programs exercise the success
payload of `get_reference` without System. The frontend test also reuses
a position after pop with spare capacity and compares successful and failed
replacements. The size overflow path fails before calling the allocator.
`array_view_failed_growth` counts both allocator invocations and refuses
the second. The error branch can still read the old observation through
two calls in a comparison. Check both operand orders when one call moves
the referent. Keep the uninitialized selection
negative and the graph controls for missing authority, independent selection
and consumed aliases. Test failure paths before generalizing the promise
to any payload with custody or retained dependencies.

### Decisions from the first audit

* Keep byte containment and disjointness in ordinary Argi. The checks
  abort on failure and export no proof about future accesses.
  `_require_live_storage` checks only the temporal observation of its
  operand. The window supplies the physical base and extent separately.
  Passing a range check cannot revive retired storage.
* Keep the acquisition success test tied to the native provider's failure
  sentinel. The receipt belongs to that acquisition. An integer comparison
  on an unrelated address cannot authorize establishment.
  The native producer seeds a private receipt at the address slot.
  A [typed carrier](../core/memory/acquisition_receipt.rg) gives ordinary
  value transport the position of the grant through packing, extraction,
  helpers, moves and cleanup. The acquisition receipt reuses the address
  word. Its destructor permits discarding the grant without freeing storage.
  Execution receipts use the same layout traversal and linear transfer
  with their own issuance and completion rules. Tests reject packing one
  address twice and overwriting a live grant directly or through a helper.
  They accept rewriting a sibling and forwarding through a function with
  no knowledge of the producer. This covers named owners. A population
  of owners retained in opaque storage still needs a coverage argument.
* Trust opaque traversal locally for the selected slot's occupancy and
  separation. The active transfer path covers plain payloads. Extending it
  to owners requires preserving their obligations across partial transfers
  and errors. A claim of emptiness must never discharge known custody.
  DynamicArray growth, deque reserve and hash map rehash mark the old
  domain empty only after the complete successful traversal and before
  releasing its backing. Allocation failure precedes the traversal. Partial
  shifts cannot make that promise. Revisit this boundary if a transfer can
  return early after moving an element.
* Metadata operations check the selected place, its enclosing owners and
  the generation observed by the argument. They need no payload read.
  The projected-owner regression distinguishes a destroyed field, an
  expired saved reference and a live sibling. These checks do not prove
  traversal completeness or account for owners hidden in opaque slots.
* Keep repeated establishment and release in the ordinary cycle analysis.
  The retired experimental history counter had no production producer.
  Representing multiple surviving owners in an opaque domain remains open.

The ordinary `_require_storage_range` wrapper consumes a raw address by
value. Its input can retain both the origin for forwarding and the
referent for access. Publish only dependencies used by the effect.
The deferred acquisition tests exercise a live input in a loop, a retired
window through this wrapper and an escaping forwarded address.

The typed reservation loop exercises both scalar and String elements
through CAllocator. Preparation for plain values still evaluates its
arguments. When the prefix is written, the registry selects the same
base as slot selection. A window retained across release must fail at
preparation. The backend checks layout and bounds. A copied numeric
token cannot prove provenance or exclusive preparation.

An exact value-to-slot transfer with no retention domain uses the
ordinary pointer store. Its source is evaluated after destination
validation and before commit. Consuming a local initialization bit cannot
retarget that pointer. A nested opaque selection consumption could erase
a saved alias, so it remains unsupported during staged evaluation.
The direct and wrapped scalar fixtures (106, 109–115) check execution,
source consumption and primitive identity. The saved-destination tests
compare ordinary and trusted writes, including stale targets.
This covers exact scalar stores. Owners in opaque collections still need
the retention domain below.

The typed collection paths in DynamicArray, RingBuffer and HashMap
select through `_trusted_uninit_select` in MaybeUninit. Keep occupancy
checks with each collection. Selection associates a position with its
backing and anchor. It does not prove which domain retains hidden owners.
Replacement extracts the old value, runs lexical cleanup and selects
again to write. Do not reuse the consumed reference for the write.

The scalar array replacement controls exercise this through both the
frontend and native execution. A CAllocator ring probe stops at fallible
allocation in its constructor and the 97_hash_map fixture at the FFI
temporary. Neither validates the downstream selection yet.

Keep the copied-selector controls in the opaque transfer tests.
Extracting through a local, a field or a chain of copies succeeds once.
Extracting through the original and then any copy must fail at the second
transfer. Independent selections of the same backing and anchor keep
independent uses under the library's slot premise. At a factored join,
a copy consumed on just one arm carries conditional absence. Check its
presence at the next transfer, then resolve both origin and snapshot
under the surviving decision. Compare with consuming separately on each
path, including earlier lifetime and authority failures. This leaves
choices between distinct live selections unresolved. Test equality up
to renaming and removal of consumed selection terms. This covers one selection event. Reselecting
an empty physical slot would violate the library's occupancy promise.

An empty `DynamicArray#(String)` also needs its element cleanup body
checked. With CAllocator and explicit outcome matching, the next boundary
is the owner result of `trusted_opaque_move_out` in `MaybeUninit.rg`.
An extraction must preserve the stored owner's dependencies and transfer
its custody. Synthesizing a fresh owner would lose both provenance and
the connection to the outstanding obligation in the domain.

For each premise, record the exact operands and scope, every writer that
can break it, where it is checked or promised, and the effects on success,
failure and divergence. Reuse an existing operation where possible.
Introduce a new trusted premise only after identifying the missing fact,
the code it would eliminate and a negative control for every guarantee
that remains statically enforced.

Use [DynamicArray](../core/lists/DynamicArray.rg) as a control. A length
check establishes a logical bound. The implementation must separately
maintain that every element below the length is initialized. Exercise
growth, reserved capacity, failed allocation and destruction of owning
elements. Compare inline and wrapped operations. Repeat with a reused
slot outside the collection. Require stale observations, missing authority
and duplicate consumption to fail even when the local premise holds.
Compare checker complexity, summary size and runtime metadata before
adopting a new primitive. List any algorithmic mistakes that now require
manual review, including skipped or repeated opaque indices.

## Owners and cycles

| Exercise | Evidence needed |
| --- | --- |
| Acquire and establish | Failure creates no live storage. Success consumes one authentic receipt even through aliasing or forwarding. Reject duplicate use. |
| Grow and replace | Failure preserves the previous owner. Success transfers each element once, retires old storage and preserves unrelated siblings. |
| Retain many owners from one site | Observe an older live element through the container, extract it, then reject a second extraction or a stale borrow. Check remaining cleanup. |
| End an arena or reuse a pool slot | Old observations fail even at the same address. A new valid observation works. Physical release and temporal retirement can occur separately. |
| Join and iterate | Compare inline and wrapped effects on zero, one and repeated iterations, break, continue, error and divergence. Require a coverage argument for the next iteration. |
| Recurse | Apply the same coverage criterion to direct and mutual recursion, including a failure reachable only below a recursive call. |

Pair every storage extension with the [write-conservation gates](reference_target_coverage.md#write-conservation-gates).
A successful local test cannot establish equivalence through aliases or erasure.

## Migration discipline

- The production entry is [compositional_checker.zig](../src/4_semantics/safety/compositional_checker.zig).
  Keep unsupported semantics explicit and distinguish them from actual
  safety diagnostics and internal invariant failures. Never route a failed
  proof through the retired checker.
- Replace a specialized resolver when its cases can use the general
  operation. Identify the code it makes redundant in the same change.
  Keep independent concrete oracles. Migrate tests that still depend on
  legacy inference before deleting their last useful assertions.
- Keep cleanup activation, call argument snapshots, replacement plans,
  proof invalidation and codegen annotations consistent with the new
  checker. Recheck persistent sessions after failed submissions and edits.
- Direct accesses to literal-initialized module scalars rely on stable
  occupancy. Closed isolated callbacks must discharge the same effects
  as sequential roots without ambient authority over mutable globals.
  Keep module borrows and changes of grant unsupported until the graph
  can track their temporal extent.

## Release evidence

Use [testing instructions](../docs/testing.md). During memory investigations
use disk caches, one build worker and one frontend worker.

```sh
export ZIG_LOCAL_CACHE_DIR="$PWD/.zig-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache"
mkdir -p "$ZIG_LOCAL_CACHE_DIR"
export TMPDIR="$ZIG_LOCAL_CACHE_DIR"
zig build -j1
zig build test-internal -j1 -Dtest-jobs=1 -Dtest-filter=compositional --summary all
```

Record failing test names and first diagnostics, including newly unmasked
failures. Never treat a stable failure count as equivalence. Widen to the
unfiltered Debug internal suite, ReleaseSafe program suite, native and VM
cleanup comparisons, REPL, embedding and supported platform CI. Run builds
serially because they reinstall the same library bundle.

Compare equal workloads and coverage. Record revision, mode, cache policy,
workers, peak RSS, elapsed time, summary nodes, checks and alternatives at
loop headers and publication. Separate solver work from frontend and
backend costs. Include specialization counts, generated code size and
runtime metadata when changing representations. See the [growth comparison](../docs/compiler-performance.md#borrowed-array-growth).
