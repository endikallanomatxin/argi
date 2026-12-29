# Safety integration and acceptance

[Release order](0.5.md) · [Graph design](sparse_effect_graph.md) ·
[Programs](safety_repros/README.md)

Use the [architecture decision](resource_authority.md) for design decisions.
The [architecture gates](0.5.md#architecture-gates) supersede earlier
recommendations about what to implement next in this record.
The controls and limits below concern the implementations at the cited
revisions. In particular a successful loan demonstrates neither ownership
handoff nor a closed proof for an arbitrary population of owners.

## Virtual calls after removing provider selection

The [dispatch rule](virtual_execution_safety.md#dispatch-from-the-declared-transformation)
supersedes the provider-selection observations below. The checker used to
select one concrete method if all reachable descriptors agreed and to
delay some checks until entry validation. Adding an unrelated executor
could therefore block a previously valid call in `future.rg`. Each
descriptor now proves conformance at construction. An unrelated provider
can fail its own proof but cannot change another handle's call graph.

The conformance check matches whole reduced effects, with a limited
weakening of direct entry demands. Given P provider arms and M model
arms it can require P times M graph comparisons at construction. It does
not multiply the caller's alternatives by the number of providers.
The model is semantized like an ordinary function and composed using its
published summary. No runtime model object or dispatch is required.

### Capture-free outcomes

A [structural capture frame](virtual_execution_safety.md#a-receiver-with-no-captures)
admits two shapes through the same declared transformer. A plain receiver
can use exactly the capture-independent outcomes it proves at erasure.
The guard observes a storage identity. It never tests whether a grant is
currently available or a saved generation still agrees. The checker
projects the frame in semantic analysis. Parsing, dispatch ABI, execution
metadata and code generation stay unchanged.

* Try projection before splitting a factored result. A single private
  discriminant with R rows can require R applications of the graph's
  existing draw substitution. For an arm of size G this can cost O(R G)
  work for substitution and dependency scans, plus ordinary reduction,
  indexing and comparisons. One temporary specialization is live at a
  time, in addition to retained outcomes. Distinct outcomes can cost
  O(R G) retained space. No other draws are expanded by this rule.
* The verifier compares complete arms and can miss valid refinements.
  A projected provider must prove consumption of the same obligations,
  including effects before termination. An extra model test that a
  token is available stays at dispatch. Never drop a transfer or a
  completion to establish inclusion.
* A release capability alone cannot authorize an unrelated source
  access. For 396–398X the delegated source still needs its own
  footprint. Do not recover an origin by searching implementations or
  trying permutations of fields.

### Static selection and erasure

The [implementation proof](virtual_execution_safety.md#dispatch-from-the-declared-transformation)
uses the selected operation and its ordinary effects. Direct calls retain
the graph. Both static selection and erasure check refinement against
a named model, including its non-receiver inputs and complete outputs.
A `Virtual` borrows its receiver. Destroying a carrier consumes its owned
contents, with the ordinary checks on any handle it calls.

### Declared capture bindings

[Bind public roles](virtual_execution_safety.md#binding-a-public-role-to-a-private-slot)
to private reference slots at conformance. The same binding determines
which observation a result retains and which one a caller must validate.
An unambiguous single slot can remain implicit. A change to the private
order of two references no longer changes their roles. The direct binding
does not collapse a chain of intermediate observations.

* 429 reads through a wrapper after an unrelated loan has expired and
  also passes the same referent in two distinct slots. 430X and 431X
  reject a wrong result origin even when the slots happen to alias, at
  erasure and static selection respectively. 432X rejects an expired
  selected observation through the wrapper.
* 414 and 420 include unrelated receiver fields. The external allocator
  uses the same declaration as core. Check that 427X still rejects a
  provider that promises the wrong grant. Keep the growth, refusal,
  copied handle and executor controls alongside the lookup controls.
* Inspect the LLVM for 420 and 429. Each erased handle still has two
  pointers. The model can appear as a declaration but there is no model
  body or model call.

### A release service and its authorization at `7b3c8159a`

The [binding rule](virtual_execution_safety.md#binding-a-direct-or-nested-capability)
distinguishes a service from the grant it uses. The same authorization
can occupy both roles when the model exports an erased receiver and the
provider proves that exact binding. A refusal-only provider can omit the
capture frame. Neither substitution is available just because the grant
is currently unusable.

* [420](../tests/feature_tests/polymorphism/420_virtual_allocator_release_strategies/main.rg)
  passes an external heap adapter and the page provider through the same
  erased parameter. The providers leave scope before either owner is
  destroyed. LLVM has one `request` body, two allocation vtables and two
  release vtables. The model has a declaration but no definition or call.
* 421X rejects escape of a local service. 422X and 428X reject acquisition
  after moving its FFI grant, even when execution would abort before any
  cleanup. 423X moves the grant between acquisition and cleanup.
* [424](../tests/feature_tests/polymorphism/424_virtual_allocator_switch_growth/main.rg)
  grows a heap array with pages and reads the new view. 425X rejects the
  old view. Keep the two existing refused-growth controls as the countercase.
  426X rejects an incorrect result origin on a static operation alone.
  427X rejects another grant at the same type even when both arguments alias.
* A direct binding identifies two roles in a proof. It adds no dispatch
  alternative. Looking for the unique grant currently scans the sparse
  inputs for each candidate outer capture. For N input ports this can
  take O(N²) path comparisons. This cost depends on the interface, not
  the number of providers. Keep observing it before adding another index.

On the same Debug selection, 44 program fixtures passed with no reported
leaks. The internal selection passed 212 of 218 with the same six failures
as `ccd8a56d5`. The full suite was not run.

Two additional CLI checks remain blocked. System fixture 32 reaches
unsupported projected storage in `main`. Contracts fixture 158 borrows
the immutable binding `erased` mutably before reaching the allocator
proof. Moving the page service and retargeting its provider after a
reservation also remains unverified. The provider-scope check in 420
does not establish that stronger property.

The serial [matrix](safety_repros/README.md) ran 49 positives and
rejected 75 negatives at the intended use. No negative compiled. The
run still exited 1. Fourteen positives and six negatives are blocked,
and 21X now reaches a different rejection. The executor's model fails
the mapped entry check before the second submission can be diagnosed.
Keep the expected double-move diagnostic. The other nine previously
blocked cases that advanced were 01, 03, 144 and 147 (executed) and
06X, 07X, 08X, 10X and 11X (rejected at the intended access). None of
the earlier executions or intended rejections regressed. The 145
programs took 115.52 s with a peak RSS of 126220 KiB on Linux.

**Next boundary.** Recover the two-source adapter in 396–398X by
representing the entry access to the delegated receiver independently
of its slot. Prove that the owner retains the grant but can outlive
the source. Do not equate that obligation with the independent anchor
needed for a resettable arena. Both still require explicit evidence.

### Mapped entry access and retained result sources at `ccd8a56d5`

The [access and result controls](virtual_execution_safety.md#separating-uses-from-retained-roles)
now use the same named region mapping at static selection and erasure.
The `effects_like` model has to check mapped accesses on every arm.
Only the sources allowed by the corresponding result clause may survive
in the result. Membership in an access bound grants no right to export
the permission. Losing the permit after the call is harmless only if
the result's own dependencies stay live.

* Polymorphism 414 calls a page provider and an external implementation
  through one erased parameter. Both use the same release policy.
  Polymorphism 415 rebuilds the handle after a slot change, updates an
  unrelated scalar, lends the new target, synchronizes, reserves, rewrites
  the slot and retires the temporary target before release.
* 416X–419X reject a stale traversal, an expired permission, an expired
  authorization at release and a permission still on loan. The internal
  selection also checks wrong result sources and missing entry demands.
  Distinct domains cannot observe the same generation. Grouping aliases
  in one domain is legal. The parameter paths used by liveness and by
  dispatch must agree even when private scalars shift physical offsets.
* The focused Debug selection passed 35 program fixtures with no reported
  leaks. The expanded internal selection passed 212 of 218. Its six
  failures match the static-selection baseline below. The full suite
  was not run.
* In the serial [matrix](safety_repros/README.md), 43 programs ran and
  63 failed at the intended check. All 130 earlier cases kept their
  classification, including 18 blocked positives and 12 blocked negatives.
  There were no unexpected outcomes. Compilation, linking and execution
  took 97.80 s with peak RSS of 128276 KiB. LLVM for 414 contains two
  concrete reservation methods and their single-entry vtables. Handles
  still contain two pointers. The model has no runtime entry.

### Static selection at `6c8ce6e36`

The selected `Allocator` implementation for pages reads `Memory` through
a stored reference. The external two-source heap calls a stored handle.
Both previously passed direct selection without a contract proof. Both
now fail the bound `writes(self)`.

Validation against the receiver-path baseline below, with one worker:

* The focused Debug program selection passed 29 cases with no reported
  leaks. The two static page reservations ran natively. Polymorphism 411
  ran natively and on the VM. Its LLVM vtables name the two concrete
  providers. The models add no dispatch slot.
* The expanded internal selection below passed 211 of 217. The same six
  cases failed as before. They concern outcome-dependent observations,
  outcome-dependent custody and four execution contracts. The four new
  tests exercise selection, access bounds, consumption and page release.
* The [matrix](safety_repros/README.md) executed 41 and rejected 59 at the
  intended use. The three new cases are 411, 412X and 413X. All 127 prior
  cases kept their classification. There were no unexpected outcomes.
  18 positives and 12 negatives remain blocked, including 27 failures
  mapping provider captures and result ports. The run took 89.62 s
  with peak RSS of 122028 KiB. This includes compilation, linking and
  execution, not just safety analysis.
* The matrix does not cover the stricter direct allocator diagnostics
  above. Exhaustive `argi check` still stops at `DeferredGenericFunction`
  in `core/tasks/executor.rg` even with an empty entry point. This
  prevents checking unused declarations through that command. The
  complete suite was not run.

### Structural receiver paths at `19c4a973e`

The [receiver path](virtual_execution_safety.md#where-a-receiver-role-lives)
belongs to a particular handle, including in an aggregate or a destructor.
Earlier a single role on the argument could neither distinguish two
handles nor describe the release handle inside an owner. The path indexes
the demanded layout. It does not choose a provider. The graph still
decides which observations and grants reach each operation.

* The working set of distinct requested roles scales with the paths and
  their declared leaves. Discovery still scans callee ports for eligible
  arguments and constructs temporary paths in the edge arena. No subset
  search or alternative per implementation has been introduced. This
  does not bound the number of observable alternatives in a model.
* The focused Debug run passed 27 program fixtures without reported
  leaks. The internal selection below passed 207 of 213 with the same
  six failures as before. In particular `typed_virtual_input` still checks
  a copied allocator inside a loop and its stale-capture counterpart.
  Checking plain receivers must use the same type projection as binding,
  even for a leaf reached through an enclosing declared role.
* The serial [matrix](safety_repros/README.md) with `--run-positives`
  executed 40 cases and rejected 57 at the intended use. The six new
  cases account for all three additional executions and three additional
  rejections. All 121 earlier cases retained their classification. There
  were no unexpected outcomes. The full suite was not run.
* 18 positives and 12 negatives still stop early. All 24 previously
  blocked in `Memory.map_pages` now reach the construction of
  `Virtual#(Allocator)` for `PageAllocator` in the generated System entry.
  These programs do not demonstrate end-to-end System support. The
  [standalone page case](../tests/feature_tests/c_interop/405_page_release_capture/main.rg)
  did execute. Its fresh LLVM module declares the model but never defines
  or calls it. The vtable points to the concrete Memory implementation
  which calls the native release wrapper. The linked binary contains no
  model symbol.
* The next design question is [which capabilities escape](virtual_execution_safety.md#separating-uses-from-retained-roles).
  Recovering an arbitrary concrete allocator at dispatch would conceal
  this distinction. Preserve it in the contract before expanding coverage.

### Evidence at `53f97b510`

* The focused Debug run passed all 21 program fixtures with no leaks.
  The two added graph tests passed. LLVM inspection of 403, 511 and
  `array_view_two_allocators` showed runtime dispatch without emission of
  the specification functions.
* The focused internal run passed 207 of 213 tests. The same six
  assertions as at `ca564ef07` remain blocked. See the categories below.
* The serial [integration matrix](safety_repros/README.md) with
  `--run-positives` executed 37 programs and rejected 54 at the intended
  use. Compared with `38ecebdd3`, three existing programs resumed execution.
  `array_view_two_allocators` uses a saved observation after failed growth.
  `475_execution_delivery_refused` and `05_failed_submit` exercise refusal.
  The five added controls account for two executions and three rejections.
* 18 positives and 12 negatives still stop early. No negative was accepted.
  Of the 30 blockers, 24 stop at `Virtual#(Deallocator)` in
  `Memory.map_pages`. The others are the two-source mapping in 396–398X,
  `decision_outcome`, `array_owner_custody` and `41_recursive_virtual_summaries`.
  The full suite was not run.

### Evidence at `ca564ef07`

* The focused Debug program run executed 16 fixtures without a failure or
  leak. Polymorphism 82, 173, 174X, 178, 181X, 391–395 and 399–402X cover
  invalidation, relocation, forwarding, outcomes and explicit models.
  Concurrency 509 and 510X use the same caller with two executors.
* The focused graph, virtual signature and frontend run passed 205 of
  211 internal tests. Six stop at unsupported boundaries. Two involve
  observation or custody under a result guard. Four cover a projected
  submission domain, refusal, conditional delivery and execution identity.
  Keep these assertions. A failure at construction does not exercise a
  later negative control in the same test.
* The serial [integration matrix](safety_repros/README.md) with
  `--run-positives` executed 32 programs and rejected 51 at the expected
  use. 21 positives and 12 negatives were blocked earlier. No negative
  was accepted. This is a regression relative to the preceding record
  of 37 executions, 54 intended rejections and 19 blocked cases. All six
  added controls reached their targets, but seven previously working
  programs and seven intended rejections now stop earlier.
* Of the 33 blocked programs, 24 first stop at the construction of
  `Virtual#(Deallocator)` in `Memory.map_pages`. A hidden FFI capture
  cannot be derived from an empty public contract. This masks several
  unrelated uses of `System`. Other blockers include the two-source
  adapter, the refusal-only executor and two allocation strategies.
  Do not recover these by picking whichever method happens to be present.

Reproduce the focused internal run separately from the program matrix.

```sh
zig build test-internal -j1 -Dtest-jobs=1 --summary all \
  -Dtest-filter=effect_summary -Dtest-filter='compositional Virtual' \
  -Dtest-filter='compositional contract' \
  -Dtest-filter='compositional safety follows the captured receiver' \
  -Dtest-filter='compositional safety checks storage preservation before Virtual' \
  -Dtest-filter='compositional safety checks erased arguments' \
  -Dtest-filter='compositional safety checks erased receiver' \
  -Dtest-filter='virtual signature' -Dtest-filter='checks dependencies inside a Virtual receiver' \
  -Dtest-filter='compositional publications invalidate observed generations' \
  -Dtest-filter='compositional safety bounds Virtual observations' \
  -Dtest-filter='compositional safety verifies outcome-dependent Virtual'
```

## Separation at handoff

The [inference boundary](resource_authority.md#when-separation-matters)
applies before asking the caller for a proof. The previous packet
lowering emitted an overlap test for **every** pair of references,
including two readers. Deleting those checks alone left the worker
claiming each grant against the state changed by the previous claim.

* One loan now checks its targets against the same entry state on
  issuance and on worker admission. It commits their restrictions
  together. The copy source must be reusable earlier and stays separate.
  An exclusive capture still requires separation from every other
  capture. Multiple ordinary aliases within a sequential body remain
  legal. Relaxing admission of overlapping exclusive captures would
  require a single combined grant for their common footprint.
* Equal places under the same restriction have equal grants. Fold the
  corresponding alias choice only with matching receipts, deadlines and
  lifetime roles over the respective entry grants. Never merge the
  observations or their bounds. For `n` readonly captures the handoff
  needs `n` source checks and zero capture-pair checks. This counts
  predicates, not total work. Graph reads still consider possible
  aliasing writes.
* [485](../tests/feature_tests/concurrency/485_aliased_packet_readers/main.rg)
  passes the same target under two witnesses and a second receipt.
  486X ends a witness too early, 487X lends a conflicting writer and
  488X writes with one reader outstanding. Keep all three failures at
  the conflicting operation. None needs an assumption of disjointness.

## Occupied range loans

The implementer binds a known occupied slot to its actual invalidation
point. Both [borrow signatures](../core/memory/opaque_ownership.rg)
use one graph operation. Mutability limits which backing grant the
client can exercise. A read loan can suspend writes without exercising
the write grant. Assigning an initialized plain element leaves the range's
own occupancy unchanged. A raw slot or a lifetime bound alone still
cannot supply the missing promise.

* [489](../tests/feature_tests/concurrency/489_occupied_range_loan/main.rg)
  lends from an [external owner](../tests/feature_tests/_support/range_owner/pair.rg).
  Another reader can use the same element. After waiting, a new mutable
  view updates it, an old reader sees the change and the destructor
  recovers both values. 490X writes another index before waiting.
* [491](../tests/feature_tests/concurrency/491_occupied_range_loan_growth/main.rg)
  pushes eight times from capacity one. Each iteration selects a slot,
  forwards it under a checked `Virtual` identity contract and submits a
  worker. After each wait a fresh lookup and the saved alias see the
  write. 492X writes through a fresh selection before waiting. 493X grows
  after waiting and tries to use the old observation.
* [494](../tests/feature_tests/concurrency/494_occupied_range_loan_independent/main.rg)
  lends two mutable positions in one packet. The acquisitions are
  independent even though both depend on the capability used to submit
  and join. 495X changes the second selection to a different index of
  the first range. The handoff needs independent grants. Neither a
  selection event nor a different index establishes them.

Use the same projection of a saved observation for conflict checks and
for suspending the grant. Keep exact identity and replaceable contents
distinct. Protect each lifetime dependency on top of the callee's
actual grant updates. A reflected output cannot silently remove that
protection. An authorization check for a logical parameter may inspect
the entitlement beneath a lifetime hold. It still fails on a real loan
of the capability. Writes and retirement still need their own checks.

Run the paired controls with
`zig build test-programs -j1 -Dtest-jobs=1 -Dtest-filter=occupied_range_loan`.
The graph test `compositional opaque slot access` also compares both
access modes over 256 combinations of permissions and current or
expired observations.

These cases use no inferred index facts, new scheduling promises or
runtime loan records. They cover plain elements under a whole grant.
A partition, an erased method producing a new view from hidden storage
and a transfer of an owning member each require additional evidence.
Do not infer any of them from the occupied borrow.

Replacing the external mutable borrow with just `restrict_reference`
leaves the loan unsupported. Debug LLVM for 491 forwards the pointer
and the existing reference companion. The occupancy promise adds no
runtime interval comparison or per-loan data.

## Returned selections

[Concurrency 479](../tests/feature_tests/concurrency/479_returned_selection_wait/main.rg)
uses a [separate library](../tests/feature_tests/_support/returned_selection/selection.rg).
It takes a field address through a function, chooses between two caller
places, adds a lifetime restriction and forwards the observation through
an erased provider. The worker writes the selected field. A separate
receipt permits waiting. Ending the witness after the wait leaves the
original storage available through another provider.

* Ask the same graph term for exact identity, replaceable contents or
  the grant holder. A field can inherit a grant without identifying
  the entire value. A type-changing view can retain coverage without
  proving `refers_to` (192X).
* Verify the returned observation or transferred owner on all normal
  exits. Verify the access bound on every reachable path. At a closed
  forwarding call, use ordinary value transport. Compare 187X and 393
  for changed and unchanged reassignment, 394X for a hidden receiver
  read, and 391/392X for owners with captures.
* Suspend the enclosing grant. A restriction also protects the lifetime
  of its bounds until the same release, without authorizing the worker
  to use them. Compare 480X (fresh lookup) with 483X (second submission
  through a saved alias), 482X (early destruction) and 481X (expired
  observation after the wait). In 484X the receipt protects two places
  but only its target can authenticate completion. The two-reader
  controls 151X and 153 distinguish independent outstanding receipts.

Two reductions need particular care.

1. A successful read proves availability at that point. Replacing the
   grant with a constant loses its holder. A helper can read, lend,
   destroy a second argument and complete before returning. Its exit
   alone cannot tell the caller whether the second argument could have
   ended a hidden bound during execution. Keep the loan use rooted at
   the grant. At substitution, require non-overlap with competing
   writes and let the next caller discharge that condition. The
   `compositional loan keeps hidden restrictions` control changes only
   the last argument of an outer wrapper. Ordinary retirement by
   itself creates no loan obligation.
2. Read-only erasure preserves the saved observation. Reinterpreting
   typed bytes loses exact identity. Neither operation creates a new
   lifetime. In a restriction the target retains its identity precision
   while each anchor contributes only its carrier and observed version.
   The `compositional lifetime support in loops` control also checks a
   repeated cast and the expiry of a bound reached only through it.

This is a conservative boundary. An interior loan can exclude siblings.
The checker needs a single grant holder per reaching branch and keeps
the union of possible lifetime bounds. It can reject a hidden bound
exposed to another writable argument when the ordering is unknown.
Lifetime protection can withhold writes that would preserve the bound.
The additional work is over the relevant observation DAG and competing
input grants. In the worst case each bound can interact with every
writable argument. Measure that product and repeated scans of checks
before extending this rule to populations.

Keep rejecting ambiguous updates and unresolved backing. The
[concrete heap loan](examples/worker_owned_result/concrete_heap_loan/main.rg)
still requires a genuine source of authority for its raw selection.
The occupied range controls above supply that fact for heap positions.
Keep the raw control unsupported until it has an actual initialization
protocol. For a caller-backed subrange require an overlapping lookup to
fail and waiting on the independent receipt to succeed.

Keep the separate controls for overlapping storage and attribution.
152X and 483X can diagnose a handoff inside the library. Preserve the
caller's original operation when presenting that error. A plain field
can exercise an enclosing grant without establishing the geometry of
a runtime index or the cleanup obligations of a [caller-owned result](examples/worker_owned_result/caller_slot/main.rg).

## Ordinary authority before handoff

Rechecked with the returned selections. The CLI accepts 333, 336, 337
and 344 and diagnoses ordinary overlap at the use in 334X, 346X and
362X. The historical failure below no longer reproduces in these cases.

At `deea3b83a` the production compiler emitted objects for concurrency
334X, 346X and 362X. They read, replace or conditionally read a shared
place without recovery. The [language rule](../description/32_references.md#concurrent-references)
applies immediately on sharing, even when the handle is unused. The
three cases need neither a task nor an allocator. Unsupported worker
submission cannot protect them.

Audit both ends of the graph. Creating `$$&place` must change ordinary
authority even when the result dies. A read of an initialized scalar,
an address, a move, a write and implicit cleanup must each check the
reaching grant for the affected footprint. Preserve the transition
through branches, summary projection and substitution of aliases.
If the transition cannot be represented, report unsupported at creation.
That contains the bug while leaving the acceptance condition open.

* Require the overlap diagnostic at the actual use in all three negatives.
  Keep copying a shared handle (333) and sequential mutable aliases (344)
  legal. Permit a disjoint sibling (336) and verified recovery (337).
* Repeat through an ordinary call and a saved reference. Check overlapping
  union fields, an old ordinary observation, a stale shared copy and a
  recovery with a pending loan. Recovery must preserve outstanding custody.
* Remove any path that skips the grant by consulting occupancy alone.
  A second visitor or a blacklist of syntactic forms would leave other
  routes to the same storage unchecked.

## Cross-boundary evidence

The graph is the production checker. The [aliased field update](#one-place-seen-through-two-arguments)
needs its own control. The [matrix](safety_repros/check.sh) gave the
same diagnostics before and after the storage and join changes
(`80eae127a` and `6e152d63d`). On Linux Debug with one frontend worker
and `--run-positives`, the 90 controls at `23086445f` retained their
outcomes after adding the checked acquisition contract. Including
396–398X, 31 programs executed, 43 were rejected at the intended use
and 19 stopped before the tested behavior. The latter include five
negatives. Record these as missing evidence.
The matrix and the [occupied range controls](#occupied-range-loans) are
separate. Neither measures the general safety of the language.

In particular, 477 executed and 478X failed at the aliased destructor.
Both combine tracked initialization, erased transfer and a loan of a
stored reference. Custody stays with the sender. In 471X the destruction
edge checks for an outstanding receipt after composing the destructor.
This check survives a wrapper and a later abort and disappears on a
moved leaf.
472X rejects the end of the borrowed storage while the witness is still
held in the outer frame. A later abort cannot erase that violation.
The shared mode is local to a place. Sharing suspends both ordinary
grants and recovery requires that mode. Each transition renews the
generation. A denied grant alone cannot justify recovery.
The shared observation carries the read grant through copies and calls.
Recovery and subsequent sharing cannot restore an older observation.
The default object-only run checks less. Neither mode substitutes for
the release suite.

| Question | Evidence | Missing proof |
| --- | --- | --- |
| Can ordinary access be suspended? | 333, 337 and 344 execute. 334X, 346X and 362X reject | Ordinary aliases through a containing reference |
| Can fields hold independent grants? | 336 and 456 execute. 345X and 457X reject overlapping accesses. 458X and 459X reject ordinary address formation | Partial initialization, overlapping parent borrows and ownership-bearing fields |
| Can a shared observation cross calls? | 452 delegates a read and 453 repeats it inline. 338X, 339X, 348X and 454X reject stale observations. 455X rejects owner access | Shared atomic operations under pending loans. Both 340 and 341X stop at a projected access in `shared_fetch_add` before the distinction between full and partial join |
| Can a contract limit ordinary access? | 353 reads a captured shared receiver. 357X fails after recovery. 460X, 32X and 33X reject undeclared effects | Projected footprints and receiver domains |
| Can a value cross a call? | `projected_init`, `decision_custody` and its stale control, ownership 425 through 428X | `decision_outcome` passes the Boolean read and stops at the call to `forward_ready_claim` |
| Can an acquisition cross a loop? | Types 432 and 433X move a grant through an owner and distinguish its saved observation | Several simultaneously retained members from one acquisition site |
| Does growth retire the right views? | `array_loop_heap`, `array_view_live`, `array_view_failed_growth`, `array_view_stale` | `array_owner_custody` reaches `push_assume_capacity` and needs a distinct storage target for its lifetime dependency |
| Can a contract hide the implementation? | 462 dispatches to two concurrent implementations. 463X and 464X reject expired and undeclared access. Polymorphism 173 relocates an owner | `array_view_two_allocators` needs the result and obligations of erased dispatch |
| Can authority cross an execution? | Concurrency 465 and 469 recover the matching loan. 466X to 468X, 470X and 471X reject mismatches, premature reads, reuse and unspent disposal. C interop 141X and 143X reject ambient global and unknown native access | 473 to 476X cover public submission and destruction. 01 and 03 join workers. 21X and 115 still stop before reuse and forwarding |
| Can we summarize a recursive call? | The loop controls above cover bounded sets of live identities | Polymorphism 41 encounters a pending publication |
| Can the full System entry reach those operations? | System 131 executes Network acquisition and cleanup independently. The ordinary collection probes can reach allocator code | Eight stop at GeneralPurposeAllocator. Diagnose startup separately from growth, stale views and member transfer |

### One place seen through two arguments

The [execution control](../src/execution/tests.zig) named
`bytecode safety preserves observations through returned reference aliases`
exposed a false acceptance before bytecode generation. This reduced form
also emitted an object with the ordinary CLI at `f70752532`.

```rg
Resource := (.value: Int32)
Holder := (.item: Resource)
implement Deinit#(Resource) (.deinit = (.self: $&Resource) -> () {})

observe := (.self: $&Holder, .other: &Resource) -> (.result: Int32) {
    deinit(.self = $&self&.item)
    result = other&.value
}

main := () -> (.status_code: Int32) {
    holder :: Holder = (.item = (.value = 17))
    status_code = observe(.self = $&holder, .other = &holder.item)
}
```

With `argi build --frontend-jobs 1 --no-cache --just-emit-obj <object> <module>`,
the original test's invalid cases 1, 3 and 7 also emitted objects. Cases
5 and 9 stopped at unsupported lowering. Inlining the two operations with
a saved `&holder.item` rejects the read. So does deriving the reference
from `self` inside the helper. Reading first, or passing a live sibling,
must remain valid. No opaque memory, thread or library promise is involved.

In that publication the update to `self&.item` emptied
`value_custody` and refreshed `value_generation`. The read compared
`other`'s entry generation with its snapshot and required entry occupancy.
No check related those inputs to the intervening field update. Binding
the two actuals could not recover that missing condition.
[`followsStorageAlias`](../src/4_semantics/safety/effect_instruction.zig)
alone exempted the value properties, even though a field encountered
through a dereference can name caller storage.

At `6e152d63d` the [current state of a place](sparse_effect_graph.md#one-current-state-per-place)
is shared between a projected owner and a borrow. A saved generation
and a by-value copy keep their own coordinates. The CLI now reports
an expired generation on this read, inline and across the call. Reading
first and passing an independent field still compile. All five aliased
variants of the execution control reject at the read and their five
independent counterparts execute in bytecode. These include returned
references and forming the address of an indexed call result.

A conditional destination also has to reach aliases *outside* a
callee's interface. In the graph control `compositional conditional storage
writes reach a projected alias after substitution`, select one of two
places, renew it and clear its custody. The caller has a third place
in a projected owner field. At `6e152d63d` this field could keep the old
generation even when it named the selected place. The write now resolves
its source property independently of the layout of each destination.
The control checks both choices against all five alias partitions,
including preservation of every independent version and token. This
is evidence about the graph operation. It does not establish support
for arbitrary conditional field paths in the frontend.

**Cleanup through a selected field.** In the reverse direction, a callee
takes a holder and a mutable reference to an item. It destroys the item
and reads the holder's field. At `51d077ba3` this worked for an independent
lexical item. Both a field of an independent holder and the very same
field stopped at unsupported projection. Lowering tried to place a
destructor before the saved argument's reaching definition was available.

[CallFrame](../src/4_semantics/safety/call_frame.zig) records the entry
layouts. `CallTransition.apply` evaluates the arguments, resolves the
positions and composes the obligations. Only a reachable normal exit
owes a cleanup delta. Check destruction, retention and return against
the same binding, with fresh accounting for each application. A field's
token determines its occupancy. Emptying the field must leave its
holder and any other fields available for their own cleanup.

* [431](../tests/feature_tests/ownership/431_projected_call_custody/main.rg)
  passes independent fields through a forwarder, then reads an aliased
  field **before** destroying it through a saved reference. The destructor
  log must be 2, 24 and 246 at the respective boundaries in native code
  and bytecode. Scope exit must not destroy the last item again.
* [432X](../tests/feature_tests/ownership/432X_projected_call_custody_alias/main.rg)
  destroys the aliased item **before** the read through the forwarder.
  Require the uninitialized read diagnostic. An unsupported projection
  would not test that guarantee.
* [433X](../tests/feature_tests/ownership/433X_projected_call_custody_stale/main.rg)
  saves an observation into the second field before a legal call with
  independent owners. The read inside the call succeeds. Using the saved
  observation afterwards must report an expired generation.

**Transfers through selected owners.** At `93958ce70`, branching around
a transfer worked while passing the same choice of destination through
a saved reference failed. The destination can already have a valid
generation even though it has no occupant. Installing a value refreshes
the selected observation. A saved copy from before destruction stays
stale. The source loses its token and changes generation.

* [434](../tests/feature_tests/ownership/434_conditional_owner_transfer/main.rg)
  chooses the source and destination independently in a function with
  two Boolean inputs. All four calls must destroy each item once. The
  old destination captures expire before the transfer. The two new
  captures must still update their own counters. Check the cleanup
  order in native code and bytecode.
* [435X](../tests/feature_tests/ownership/435X_conditional_owner_transfer_expired_capture/main.rg)
  ends the generation of only the moved item's capture. The selected
  destructor must reject the stale access.
* [436](../tests/feature_tests/ownership/436_conditional_opaque_captures/main.rg)
  moves one of two owners capturing occupied elements from separate
  ranges. The destructor updates just the selected counter, then the
  remaining owner updates the other. The external range implementation
  extracts all four counters at cleanup. Both selection orders run in
  native code and in the VM.
* [437X](../tests/feature_tests/ownership/437X_conditional_opaque_captures_expired/main.rg)
  disposes the remainder first and retires one possible backing.
  [496X](../tests/feature_tests/concurrency/496X_occupied_range_loan_conditional_cleanup/main.rg)
  keeps the backing alive but lends another element to a reader. Require
  the backing and write-authority failures respectively at the write
  inside the destructor. Neither case should stop at a projection.
  Waiting before destruction made the latter run natively. Replacing
  the range with a mutable view of element zero of a one-element
  `DynamicArray#(UIntNative)` also exercised retirement. Running the
  selected destructor before successful growth to capacity 1000
  preserved both updates on native and VM. Delaying it until after
  growth failed at the captured write.
* The [frontend controls](../src/4_semantics/frontend_test_support.zig)
  named `selected_vacancy` and `selected_collision` use the same function.
  Its destination can alias the source on one path. Only that path must
  report the overlap. Reusing an old view or filling the same destination
  twice must fail at the offending operation.

This [call proof](sparse_effect_graph.md#conditional-ownership-at-a-call)
covers Boolean selections of typed local owners and the observations
they carry. It does not show general transfers through opaque populations,
conditionally selected owner subfields or arbitrary chains of indirect
loads. Calling `deinit` directly on a conditionally returned pointer can
still stop at unsupported projection. Keep that separate from automatic
cleanup after a transfer.

### What to change next

* **Intermediate histories.** The [repeated calls](../docs/compiler-performance.md#safety-work-before-publication)
  reached 256 normal exits before projection and one afterwards at
  eight steps. [Continuation projection](sparse_effect_graph.md#reducing-alternatives-at-a-continuation)
  now gives one before publication at one through sixteen steps
  (powers of two). The largest visited header holds three alternatives.
  Keep the contrasting cases where a saved version or direct use
  distinguishes paths. The looped parameter control exercises unchanged,
  refreshed and stale observations across a call. This result leaves
  the cost of copying the widening frame open.
* **Independent outcomes.** [395](../tests/feature_tests/polymorphism/395_virtual_owned_outcomes/main.rg)
  now keeps three erased results and consumes them out of order. Inside
  an acyclic frame a [private choice](sparse_effect_graph.md#independent-outcomes-inside-a-frame)
  keeps the tag, occupancy, transferred custody and saved observations
  together while unrelated operations proceed. The finite controls
  compare all four combinations of two decisions against explicit paths
  and require rejection on double destruction. An address prevents factoring
  the corresponding storage. A violation on the way into a cycle
  remains visible. [Measurements](../docs/compiler-performance.md#independent-private-outcomes)
  separate consumed outcomes from retained owners. The graph controls
  also reverse the creation order of two captured generations, retire
  one of them, and compare the factored result with explicit paths.
  Consuming an opaque selection rewrites a saved copy on the relevant
  arm only. Simultaneous demand, differing obligations and cyclic
  populations remain open. Moving an owner that borrows an opaque
  element does not establish custody of an owner hidden inside a slot.
* **Failure order.** A growth loop reached two failures at the saved
  read in `array_grow_through_parameter_stale`. The two graphs before
  and after factoring had the same failing operation, call and two
  reasons in opposite order. The entry checker collects the first
  failed check of each alternative, deduplicates and sorts the messages.
  Use `--on-build-error-show-cascade` to see both in CLI builds. Never
  reorder the checks within an alternative.
* **Provider independence.** [395](../tests/feature_tests/polymorphism/395_virtual_owned_outcomes/main.rg)
  returns an owner through the public outcomes of a method with two
  implementations. The caller never needs private receiver fields for
  this proof. The internal `compositional Virtual callers` control keeps
  a second owner inside the receiver and checks both destructions with
  one provider and two. Requiring private fields here used to make the
  program depend on whether a second layout was present. There is a
  separate limit inside the implementation. Give the receiver a scalar
  and a private owner-valued choice. Reading just the scalar through
  `self` under `reads(self)` can still request the whole borrowed record
  and fail at the choice. This happens with one or two implementations.
  The internal `erased_hidden_requirement` negative is also blocked.
  Projected access fails before the intended hidden-requirement check.
  Keep the original assertion until that obligation can be exercised.
* **Shared method, distinct receivers.** Adding another heap handle
  to [array_view_live](safety_repros/array_view_live/main.rg) now works.
  [185](../tests/feature_tests/collections/185_dynamic_array_two_heaps/main.rg)
  actually grows the array through the other heap and reads a new view.
  [186X](../tests/feature_tests/collections/186X_dynamic_array_two_heaps_stale/main.rg)
  rejects the old one. A common method previously supplied an implementation
  proof for an incomplete interface. Calls now require a declared relation. These controls use ordinary `match` arms. The corresponding
  `unwrap_or_abort` version stops in the error helper before exercising
  the same operations. Neither case establishes a general allocator contract.
* **Different acquisition methods.** The [external adapter](../tests/feature_tests/_support/heap_sources/sources.rg)
  selects one of two implementations before establishing storage.
  [396](../tests/feature_tests/polymorphism/396_virtual_acquisition/main.rg)
  ran in the VM and natively before provider selection was removed. One
  source fills the array, the
  second refuses growth, the saved observation works and a retry grows
  the array. 397X rejects the old observation after growth. 398X rejects
  cleanup after expiry of the release anchor. All use one implementation
  of `Allocator` with a known physical release policy. Their adapter now
  needs a checked public capture mapping before these checks can run.
* **Loop control.** The internal [`region_loop` case](../src/4_semantics/frontend_test_support.zig)
  in `compositional safety checks deferred native acquisition outcomes`
  still reports a backing-liveness failure. It acquires a block, establishes
  and retires a region, then calls a forwarded deallocator before repeating.
  Track this separately from the program matrix. Distinguish the permission
  to release the bytes from permission to access the retired region, and
  verify the release capture survives each iteration before claiming closure.
* **Next gate.** [Two different allocators](safety_repros/array_view_two_allocators/main.rg)
  still stop at dispatch. Bind the successful owner's [storage and
  release roles](virtual_execution_safety.md#checking-a-result-role)
  under the same guard. Require the original observation on refusal and
  rejection on stale use after successful growth. Neither `owns` nor
  `depends_on` specifies a backing, its grant or how to release it.
  Do not choose an implementation based on its observed failure behavior.

### Shared mechanisms and remaining limits

The current offer binds the worker, packet and execution identity.
A suspended grant remembers its predecessor and its release condition.
Refusal, copy completion and synchronization no longer
need parallel pending coordinates. Receipt disposal still owes completion.
An isolated address outside a checked handoff still needs its own proof.

Since `1387dbe80` the same typed transfer serves construction, match
extraction, exact erased forwarding, offer acceptance and an
[external tracked slot](../tests/feature_tests/_support/checked_slot/slot.rg).
Use [477](../tests/feature_tests/concurrency/477_owner_capture_loan/main.rg)
and [478X](../tests/feature_tests/concurrency/478X_owner_capture_alias/main.rg)
to distinguish two owners with different captures from two owners
observing one place. Both owners stay with the sender. Only a capture
is lent. This distinction matters at all three boundaries.

| Boundary | Demonstrated | First semantic limit |
| --- | --- | --- |
| Structural transfer | A named slot receives a pair. Taking one child preserves the other destructor. A direct read after destruction is rejected | [A second parameter can still read that child](#one-place-seen-through-two-arguments). Staged writes restrict which effects may run between selection and commit. A retargeting or retiring RHS needs a saved selection and revalidation |
| Dynamic storage | An external owner can establish, fill, lend, empty and retire a plain range. The selection has a backing, a bound and a fresh name | A selection name identifies an evaluation. It cannot identify a retained member across fresh selections of the same bytes. [A finite remainder](#owner-populations-across-calls) now keeps the actual owners and captures. An inductive remainder is still missing |
| Collections | Heap growth, preserved views on refusal and stale views after successful growth are distinguishable for plain elements | `array_owner_custody` reaches `push_assume_capacity` and stops on a lifetime dependency without a distinct storage target. The ordinary System path to owned strings stops earlier in the allocator. Neither measures convergence of a population |
| Virtual | Different providers prove an exact transfer under `no_access()` or [construct a self-contained owner on a declared outcome](../tests/feature_tests/polymorphism/395_virtual_owned_outcomes/main.rg). Both use the saved receiver | An owner with a captured release operation needs a stronger result contract. Open methods need a declared model or fail closed. General completion and named domains remain limited |
| Execution | One worker can exclude a destructor through an alias. Another capture remains usable. Ordinary refusal disposes the selected owner once | Worker ingress lacks the accepted owner's disposal obligation and authority over its captures. 433 stops at the missing verified handoff. Copying bytes or finding a type witness cannot establish either |
| Cycles | One circulating owner can stabilize. Repeated pure lifetime bounds retain distinct origin and version pairs. A failed transfer keeps earlier checks even on divergence | Distinct retained resources, growing guards or independent selection events can keep adding terms. Recursive inference rejects a pending publication |

**What changed structurally.** See the [projection laws](sparse_effect_graph.md#projection-laws-and-refutation-cases).

1. **One construction rule in use.** `Evaluation.assemble` consumes
   written fields in evaluation order for copies and moves. Captured
   arguments transport a subtree. This removed `ValueSource.project`,
   `writeExpression` and the separate owner literal scan. Keep source
   checks ordered and stage only copyable installations. The structural
   RHS test swaps two observations around a third read that needs live
   custody. It independently expires each target and the source owner.
   Local and aggregate references use the same ports and installation.
   The separate namespace and copy edges for local snapshots are gone.
   The [place query](sparse_effect_graph.md#one-current-state-per-place)
   resolves field versions and custody from the selected storage in both
   a local access and a call. A container's occupancy alone used to allow
   reading a destroyed field through a returned reference or record slot.
   The regression reads both siblings and checks for failure even before
   an abort. An older view expires, while a fresh view of the same empty
   position still lacks an initialized value.
2. **Select contents at their use.** A reference held in a field now
   loads from the reached place in both the instruction stream and a
   call. The same selection supplies its identity and saved generation.
   The member-load controls change the field after copying it, then end
   the target or its former container independently. A Virtual method
   sees the current field of its saved receiver through a forwarded
   handle. Dispatch no longer walks initializer or forwarding chains.
   A unique implementation can fix code and layout. Its receiver and
   the custody of its children come from the evaluated handle. Otherwise
   the call requires the contract proof for all reachable candidates.
   Both modes check a transient address and its bound on entry, even
   under an empty method footprint.
   Remove sentinel comparison recognition only if the producer returns
   an authenticated outcome bound to the same receipt. An arbitrary
   integer or a Boolean supplied by a caller cannot issue one.
3. **One publication per stream.** The audit found that indirect
   accesses imported and republished a prefix at every use. They now
   read and update the same definitions as direct operations. Keep
   the late-alias test mixing a selected and a direct write. The
   `compositional stream` control cuts a loan, copy, completion and
   access at every boundary. It compares applying the suffix directly
   with composing its publication, including a failure before divergence.
   Deferral determines *when* to bind the operand, never *which* safety
   rules apply.

**Design choice.** Keep selection, membership and authority separate.
An index can be in bounds twice, with a different value in the slot each
time. A borrow can expire before the bytes are freed. A value can change
owner without its new owner gaining access in another execution.

| Candidate | Benefit | Cost or missing guarantee |
| --- | --- | --- |
| Infer membership from addresses, counters or traversal patterns | Less explicit code in one collection | Requires reconstructing identities across calls, cannot distinguish zero-sized members by address, and makes each algorithm part of the proof |
| Let a library assert the final state | Small checker | A false empty claim could erase known custody. A claimed result could invent an owner or revive stale captures |
| Bind an explicit local premise to the selected endpoints | Compatible with outside implementations and ordinary summaries | The library owes occupancy, membership, separation and traversal. The graph must still account for each retained value and every failing path |

Use the last option. There is a concrete information loss in
[`_trusted_uninit_relocate`](../core/memory/MaybeUninit.rg). Both
allocations are available. The [primitive](../core/memory/opaque_ownership.rg)
receives two slots. Move-in and move-out also name a retention domain.
The [registry](../src/4_semantics/primitives/registry.zig) has room for
one such domain for the entire transfer. First compare relocation with
extraction followed by insertion, and disposal with extraction followed
by ordinary cleanup. Keep one physical move where required by the
backends. A partial drop still owes the live children only. For a hidden
payload bind the source and destination domains at the operation or on
their selections. They may coincide during a shift, differ during growth,
or outlive a backing. Do not equate either with an arbitrary lifetime
anchor. Do not add a new public promise unless an existing operation
cannot express the transition.

### Owner populations across calls

[438](../tests/feature_tests/ownership/438_conditional_opaque_owner_round_trip/main.rg)
moves one of two owners with different captures into a heap slot. It
selects again, takes the member, certifies exhaustion, and checks both
the selected destructor and the residual one over repeated iterations.
[439X](../tests/feature_tests/ownership/439X_opaque_owner_hidden_capture/main.rg)
tries to retire a hidden capture through a helper. Reject at that call.

The library certifies an initially empty domain, a vacant destination
and a later occupied member in that domain. With one insertion, the
stored value follows from those premises. Fold the actual structural
value into the domain's remainder. Check the domain observation, the
backing and the selection's bound separately, including their versions.
Equalities between formals remain caller obligations. Consume each
selection once. A new selection cannot identify a value by address.
Extraction moves the saved tokens and observations back out. The domain,
backing and bound remain protected until the matching empty checkpoint.
Each remaining member still protects its own dependencies. An empty
assertion cannot consume custody.

[440](../tests/feature_tests/ownership/440_opaque_population_calls/main.rg)
uses a [separate module](../tests/feature_tests/_support/opaque_row/row.rg)
to insert two owners, remove and reinsert a member on a back edge,
replace one with a third owner and drain both positions. Run both orders
and also store two different owners with the same capture. The observable
outcome is the sequence of cleanup writes. [441X](../tests/feature_tests/ownership/441X_opaque_population_remainder/main.rg)
rejects premature exhaustion. [442X](../tests/feature_tests/ownership/442X_opaque_population_expired/main.rg)
expires a possible capture of the first result and runs only its cleanup.
[443X](../tests/feature_tests/ownership/443X_opaque_population_hidden/main.rg)
tries to retire a capture before draining. [444X](../tests/feature_tests/ownership/444X_opaque_population_rebind/main.rg)
changes the bound during a second insertion. Aborting immediately after
the invalid operation must preserve the violation.

**Occupancy and observation.** A position with a movable value needs a
vacancy bit even when the value has no destructor. Use the same demanded
partition for by-value parameters, private locals and results. An
unexposed position has value occupancy alone. Taking it cannot retire a
referent. An exposed position needs storage identity, generation and
access checks. The member carries the actual observation bundle in both
cases. Add custody only where the type requires it.

[446](../tests/feature_tests/ownership/446_opaque_population_observations/main.rg)
uses the same two-field layout as 440 without a destructor. Insert two
views through helpers and check both extraction orders on native and VM.
[447X](../tests/feature_tests/ownership/447X_opaque_population_expired_view/main.rg)
rejects a stale read even after the domain is empty.
[448X](../tests/feature_tests/ownership/448X_opaque_population_moved_view/main.rg)
rejects a second move from a spent argument slot.
[449X](../tests/feature_tests/ownership/449X_opaque_population_live_view/main.rg)
rejects claiming an empty domain while it still contains a view.

**Frame across ordinary calls.** Check a destructive update against
the observations of the remainder at the point of the update. A renewal,
loss of occupancy or backing and a change of addressable custody can
affect that frame. Use the same place for all of them. A public change
keeps the affected identity through binding and projection, even on a
terminal path. Check a private place in its own frame before removing
the footprint from the published effect.

The [effect graph](../src/4_semantics/safety/effect_summary.zig) walks
the current origins of the witnesses and carriers, including writes
pending on the active path. Changing a restricted view's contents affects
its target. Keeping that view alive requires both target and bound. A
field also depends on its container. The grant for a loan follows the
container. One traversal of shared terms supports these queries. A
condition can select a capture without being a capture itself.

For a known active remainder, two unresolved addressable places leave
an ordinary overlap obligation to their caller. Distinct formal names
cannot discharge it. An open callee cannot enumerate its caller's
remainder. It can still retire a fresh lexical place if no visible
carrier or witness depends on it. Unknown external conflicts stay
conservative. Reaching an empty checkpoint does not revive an expired
observation in an extracted value.

Moving a by-value carrier across a call can change custody and occupancy
without changing the lifetimes of its captures. Check the actual result
destination. A loan can change grants without changing those lifetimes
either. Check authority at the operation that uses the capture, including
inside cleanup. Keep unrelated outstanding loans suspended.

* [497](../tests/feature_tests/concurrency/497_opaque_population_loan/main.rg)
  passes one extracted owner through a wrapper and an erased contract,
  starts a writer and destroys the other owner before synchronization.
  [498](../tests/feature_tests/concurrency/498_opaque_population_join/main.rg)
  synchronizes while the second owner is still hidden. Both owners
  capture the same counter. [499X](../tests/feature_tests/concurrency/499X_opaque_population_conflict/main.rg)
  requires rejection at the destructor read if synchronization is late.
* [445X](../tests/feature_tests/ownership/445X_opaque_population_terminal/main.rg)
  moves the hidden retirement of 443X into a helper that never returns.
  An empty exit vector cannot discharge this obligation.
* [450](../tests/feature_tests/ownership/450_opaque_remainder_cleanup/main.rg)
  destroys extracted owners directly, through a call and after a local
  move. Two of three members share a counter. Relocating a separate
  counter through a helper remains legal. Check both orders on native
  and VM. The internal `compositional opaque owner membership` cases
  bind two formal parameters to the same or different places and
  distinguish a stale extracted value from a still-hidden dependency.
* [500](../tests/feature_tests/concurrency/500_opaque_remainder_loan/main.rg)
  selects and returns two members through one ordinary call. It then
  keeps a third owner hidden while a worker holds a write loan and
  a second owner returns through an erased relay for cleanup.
  [501X](../tests/feature_tests/concurrency/501X_opaque_remainder_conflict/main.rg)
  aliases the counters. Require rejection at the destructor read.

On `0b6eb5e6d`, repeat the 497–499X protocol with both transfers
spelled as direct moves, calls to an ordinary identity function, or
calls through the erased relay. The second member stays hidden when
the first crosses the boundary and the worker starts. Each accepted
combination below also ran natively. Each rejection identified the
destructor's counter read during the outstanding write loan.

| Captures | Synchronize | Direct | Helper | Virtual |
|---|---|---|---|---|
| Distinct | Before second extraction | Pass | Pass | Pass |
| Distinct | After second cleanup | Pass | Pass | Pass |
| Aliased | Before second extraction | Pass | Pass | Pass |
| Aliased | After second cleanup | Reject | Reject | Reject |

**Calling convention in the graph.** Let R denote the rest of the domain
after selecting any incoming member. R is a linear input and output of
the ordinary effect DAG. A helper can extend R without knowing its size.
Each returning alternative must retain that exact input or require it
to be empty. Only a private domain starts empty unconditionally. It must
prove exhaustion before its root disappears. A path without a normal
return still carries its earlier obligations.

| Operation | Domain before | Domain on normal return |
| --- | --- | --- |
| Insert | R | {v} ⊎ R |
| Extract | {x} ⊎ R | R |
| Skip a guarded extraction | D, possibly empty | D |
| Extract then insert | {x} ⊎ R | {v} ⊎ R |
| Check exhaustion | R | ∅ if R = ∅, violation otherwise |
| Extract, destroy x and check exhaustion | {x} ⊎ R | ∅ if R = ∅, violation otherwise |
| Extend twice, second conditional | R | {a} ⊎ R or {b} ⊎ {a} ⊎ R under the corresponding guard |

Each occurrence holds a complete detached value. Its occupancy, custody
tokens, observations and saved control bits travel together. Captures
can alias. Two occurrences remain distinct even if their payload terms
are identical. A member term adds one bundle to the multiset. The order
of links grants no information about positions. A closed extraction
projects one rank of a [private permutation](sparse_effect_graph.md#a-linear-remainder-in-the-graph).
The selected bundle and the complement share the name of the permutation.
An empty selection contributes a violation. Check the selected observations
before use. Keep the origins of the rest reachable for lifetime checks,
including changes through aliases and on terminal paths.

The ordinary input layout of an exposed member lets a callee read the
current versions of its referents as well as the saved observations.
The domain, backing and lifetime bound keep their own witnesses. A first
insertion can bind an absent backing or bound. Subsequent insertions must
match them, including the observed generation. The one-way implication
“absent or equal” cannot establish an unconditional alias. A returning
arm that demands a member must discharge its incoming occupancy and
custody. An arm without that demand must frame those inputs. A put
before a take could select the new member instead. Reject this order
across an open boundary until both possible sources are represented.

**Repeated selection.** An open function can select again after proving
that it restored the entire input multiset and that its other effects
are independent of the previous choice. The [graph rule](sparse_effect_graph.md#a-linear-remainder-in-the-graph)
checks the complete bundle, the same residual input and all remaining
roots. A closed frame checks the selected observations before the move
and clears the private carrier's observations only after consumption.
An observation saved in the result, the rest of the population or a
prior check has its own edge and keeps its meaning.

**Exact finite fragment.** The closing frame and open helpers each use
O(W) population ports for member width W. The closed graph represents
N live members in O(NW) product nodes, in addition to the terms referenced
by their fields. A primitive insertion costs O(W) links and needs one
reusable private carrier. Ordinary calls substitute the caller's root
directly. There is no outgoing member register or route per insertion
site. A take visits O(NW) fields to project the columns. Identical
columns share their ordered links across ranks. Keeping K ordinary
selections alive adds O(KW) projections to O(NW) shared structure.
This bound excludes derived columns, the rest of the graph and any
refinements. Each derived column can add O(N) links. Fixing one rank
touches the matching columns and currently copies the input DAG.
Returning N owners keeps their correlations in one graph. Obligations
that distinguish every rank can still expose N! permutations.

For a cyclic flow sum the maximum positive net addition at each block,
including the additions on each returning callee alternative and the
removal at a closed opening. An open selection can already be present
on entry, so never count it as a guaranteed removal from the explicit
prefix. Count the explicit prefix above any open tail.
If every cycle has nonpositive net change, removing its traversal gives
a shorter walk with at least as many members. A simple path fits this
bound. A reachable prefix beyond it requires a stronger proof and gives
`UnsupportedPopulationGrowth`. Reaching the bound never proves closure.
The argument bounds the number of members in this fragment only. It
provides no general bound on the number of graphs or independent guards.

**Controls.** [451](../tests/feature_tests/ownership/451_opaque_population_extend/main.rg)
keeps a previous owner while an ordinary wrapper inserts one or two new
owners. The new owners can share a counter. Check both branches on native
and VM. [452X](../tests/feature_tests/ownership/452X_opaque_population_nonempty/main.rg)
tries to close with one member still owed on the true arm.
[453X](../tests/feature_tests/ownership/453X_opaque_population_capture/main.rg)
retires a possible hidden capture before a terminal exit. The empty
arm must return to reach the second call. An unconditional abort there
used to mask a diagnostic caused by the spent carrier itself.
[454](../tests/feature_tests/ownership/454_opaque_population_refocus/main.rg)
repeats paired selections through a wrapper, replaces one owner and
relocates a counter after the last destruction, before marking empty.
[455X](../tests/feature_tests/ownership/455X_opaque_population_refocus_capture/main.rg)
retires a capture after the same wrapper while its owner is still hidden.
In the graph oracle, three bundles carry distinct parent and child tokens. Each of the
eight assignments of captures to two counters must yield exactly the six
permutations of complete bundles. Projecting after only two takes fails.
[456](../tests/feature_tests/ownership/456_opaque_population_joint_cleanup/main.rg)
keeps seven members alive across a back edge and destroys them out of
order. The first and last inserted owners share a counter. The oracle
also binds rank one before rank zero and checks all remaining candidates
for the earlier projection.
[457](../tests/feature_tests/ownership/457_opaque_population_return/main.rg)
returns two live owners twice with opposite orders. Both the captures
and their destruction obligations must travel together.
[458X](../tests/feature_tests/ownership/458X_opaque_population_return_expired/main.rg)
expires one capture and destroys just one returned field before aborting.

#### Checked exhaustion across calls

At `1b4e7500b` the presence of a direct empty checkpoint could make
the whole function's population private. A forwarding body without
typed transfers could lose the checkpoint altogether. These decisions
affected both the proof and the result of a call.

The [linear remainder](sparse_effect_graph.md#a-linear-remainder-in-the-graph)
now carries the obligation at the version reaching the checkpoint.
An ordinary storage argument can supply a domain. A frame without
storage inputs must settle its own. The projected domain observation
identifies the field itself, even when the enclosing receiver authorizes
the access. Explicit and synthesized cleanup bind the same ports as an
ordinary call. The element layout is optional. A pure checkpoint needs
three observations, a remainder and a retention bit, eight properties
in total. A local draw after checked exhaustion requires no incoming
element. The library still justifies the physical slot and occupancy.
No new primitive, runtime metadata or caller annotation is needed.

Insert one owner from the external row module. Place the checkpoint
inline or behind one or two ordinary calls. Each cell below represents
all three placements. Never execute a program with a false premise.

| What follows the checkpoint | `1b4e7500b` | With ordered exhaustion |
| --- | --- | --- |
| Repair by draining and checking again | Only inline rejected | All rejected at the first claim |
| Abort immediately | Only inline rejected | All rejected at the claim |
| Return with the owner still hidden | Two rejections delayed until retirement | All rejected at the claim |
| Already drained before the claim | Only inline accepted | All executed |

Omitting the final checkpoint still fails at retirement after a successful
take, both inline and across a call. A completed take alone does not end
the library's retention protocol.

[462](../tests/feature_tests/ownership/462_opaque_domain_close/main.rg)
also extracts and destroys the incoming owner inside a helper, then
reuses the slot. Native execution and the VM check both cleanup writes.
[463X](../tests/feature_tests/ownership/463X_opaque_domain_close_before_abort/main.rg)
and [464X](../tests/feature_tests/ownership/464X_opaque_domain_close_repaired/main.rg)
pin the two previously lost violations to the primitive.
[465X](../tests/feature_tests/ownership/465X_opaque_domain_close_remainder/main.rg)
uses the helper on two members sharing a counter. Taking one cannot
discharge the other. The graph test also binds the same checkpoint to
two distinct linear roots and rejects a private reset of a sibling.

The twelve accepted handoffs span direct, forwarded and erased transfers
with abstract witnesses or native workers. All six conflicting
handoffs failed at the destructor read. The safety matrix kept the same
31 executions, 43 rejections at the intended use and 19 blocked cases
(14 positive and 5 negative). This includes heap growth, failed growth
and stale array views. An unsupported operation is still a coverage gap.

Measure the six-owner control with distinct counters in Debug on Linux
x86-64, Zig 0.16.0 and LLVM 21. Extract all six owners, lend the indicated
captures and complete outstanding loans in reverse order. Use a single
frontend worker, `--no-cache --stats --just-emit-obj` and an on-disk
cache. These are single samples. RSS covers the whole CLI process.

| Loan targets | GlobalSafety ms at `1b4e7500b` | GlobalSafety ms after | Peak RSS MiB after |
| --- | ---: | ---: | ---: |
| One extracted capture | 189 | 187 | 136 |
| Six known local destinations held together | 182 | 182 | 137 |
| Six extracted captures, one at a time | 2,002 | 2,033 | 146 |
| Six extracted captures held together | 6,987 | 6,988 | 183 |

Checking exhaustion needs no permutation. Checking a loan through
an unresolved capture can still distinguish many permutations. Before
adding more selection cases, measure how often a grant or equality
obligation can be answered directly over the correlated column. Keep
aliased captures and mismatched completion witnesses as negative controls.
Distinct members alone cannot justify separation of their captures.

#### Independent domains in one frame

The unit of substitution is a version of a storage domain. Discover its
ports when resolving a primitive or binding a callee, including cleanup.
A fixed place can survive an argument copy, while the snapshot must
remain the version captured at evaluation. Two saved pointer slots alone
cannot justify two separate populations. An unresolved selector can use
a single domain with an explicit witness check. Reject ambiguity rather
than choosing a row by declaration order.

Each role carries the existing eight properties and, when needed, a typed
member. Frame-local roles start empty and must settle their debts on
return. Public roles keep their own arbitrary tails. Check each surviving
tail against its original input before rebasing the ports for publication.
Invalidation must consider every retained domain, including captures in
a different role. These roles cost space proportional to the places used
and their member layouts, independent of the number of callers.

Two formal roles can name one actual place. Repeated checked exhaustion
of an empty input is idempotent. Preserve the checks between the two
endpoints. Access via a different role while a new obligation is live
requires distinct domain identities at that point. A call must consult
the committed argument state. [466](../tests/feature_tests/ownership/466_opaque_domains_serial/main.rg)
uses the same reservation twice in sequence.
[467X](../tests/feature_tests/ownership/467X_opaque_domains_overlap/main.rg)
closes through an alias before the first extraction. Its later cleanup
cannot justify that earlier claim. An unresolved pair of competing
updates cannot be implemented by retaining the last output.

The [external implementation](../tests/feature_tests/_support/opaque_row/domains.rg)
leaves two domains populated on return from `deposit`. In `withdraw` each
domain supplies a separate member to the same call. The private destination
of a by-value field cannot already be captured by the caller. A borrowed
field still can. Neither rule establishes separation of sibling fields.
[468X](../tests/feature_tests/ownership/468X_opaque_domains_missing_member/main.rg)
drains only the second input first. The call must report that missing member
even though the first exists and the program aborts afterwards.
In [502](../tests/feature_tests/concurrency/502_opaque_domains_loan/main.rg)
two erased relays preserve the respective captures. One capture is lent
to a worker while the other destructor runs.
[503X](../tests/feature_tests/concurrency/503X_opaque_domains_conflict/main.rg)
shares the counter and must fail at the destructor read. Distinct storage
does not imply distinct captures. This checks erasure of the transferred
values. A contract for changing a hidden receiver population remains open.

With these five controls, `bash plan/safety_repros/check.sh --run-positives`
executed 33 positives and rejected 46 negatives at the intended use.
The same 14 positives and 5 negatives remained blocked. As a separate
native control, two `DynamicArray#(UIntNative)` values with initial capacity
one grew by alternating two pushes each through the same virtual heap
allocator. This does not establish support for growing populations of
owners or for arbitrary allocator implementations.

#### Shared populations at a call

The [external pair helper](../tests/feature_tests/_support/opaque_row/domains.rg)
uses two formal storage arguments in reverse declaration order. Its
caller supplies one actual place twice. Each demand advances the
same cut. A wrapper can publish both selected owners and the
obligation on the remaining population. No caller supplies a proof
of index separation. The implementation remains responsible for its
actual slot choices.

| Control | Required observation |
| --- | --- |
| [469](../tests/feature_tests/ownership/469_opaque_domains_reopen/main.rg) | Bind and check the empty domain through one formal, insert through the other, consume inside the wrapper, then reuse the slot. |
| [470X](../tests/feature_tests/ownership/470X_opaque_domains_shared_missing/main.rg) | A single member cannot supply two demands, even before abort. |
| [471X](../tests/feature_tests/ownership/471X_opaque_domains_early_close/main.rg) | Closing between two extractions fails at the close. Preparing the call cannot borrow a later extraction. |
| [472X](../tests/feature_tests/ownership/472X_opaque_domains_shared_remainder/main.rg) | Two draws from three members leave one live obligation. |
| [473](../tests/feature_tests/ownership/473_opaque_domains_guarded/main.rg) | Reuse the same wrapper with three aliased parameters. Its two arms take one and three members respectively. |
| [504](../tests/feature_tests/concurrency/504_opaque_domains_shared_loan/main.rg) and [505X](../tests/feature_tests/concurrency/505X_opaque_domains_shared_conflict/main.rg) | After two erased transfers from one domain, destroying the other owner during a write loan depends on its capture. |

The graph control compares a joint opening with two serial openings
from six owners. Both produce the same symbolic permutation and residual.
The control fixes the second choice first and checks the five possible
first choices, both complete selected tuples and the residual count.

The matrix adds 469–472 and 504–505. It executed 35 positives and
rejected 50 negatives at the intended use. The 14 blocked positives
and 5 blocked negatives were unchanged from `80273d94e`. The separate
program run exercised 473 both natively and in the VM.

#### Insertions before an open selection

The [external helper](../tests/feature_tests/_support/opaque_row/domains.rg)
inserts one owner and then extracts an arbitrary member. The input may
be empty. With existing owners the result can carry any of their tokens
or the new token. The [binding equation](sparse_effect_graph.md#a-linear-remainder-in-the-graph)
keeps the complete product at the demand. A wrapper forwards the
equation until the actual population can supply one selection and its
complement. The library remains responsible for slot occupancy and
membership. The compiler neither reads the index nor asks for a new
promise of separation.

The graph control inserts two members into an arbitrary tail and
reverses the argument mapping. For zero through four existing members,
it fixes each possible selection in turn. It checks every token,
reference origin and saved generation against the input coordinates.
The selected row and residual must partition the input occurrences
exactly once.

* [474](../tests/feature_tests/ownership/474_opaque_population_mixed/main.rg)
  uses the helper first on empty storage, then with an existing owner.
  The second insertion in the latter call takes its capture from the
  first selection. Check the cleanup writes on native and VM.
* [475X](../tests/feature_tests/ownership/475X_opaque_population_mixed_remainder/main.rg)
  closes with one obligation left.
  [476X](../tests/feature_tests/ownership/476X_opaque_population_mixed_expired/main.rg)
  drains, retires a capture and then reads the selected view.
* [506](../tests/feature_tests/concurrency/506_opaque_population_mixed_loan/main.rg)
  passes both owners through erased relays and lends the selected
  counter while the other destructor runs.
  [507X](../tests/feature_tests/concurrency/507X_opaque_population_mixed_entry/main.rg)
  lends the entry counter and
  [508X](../tests/feature_tests/concurrency/508X_opaque_population_mixed_insert/main.rg)
  lends the inserted counter. Both must fail at the destructor read.

With these controls the serial safety matrix executed 37 positives and
rejected 54 negatives at the intended use. The 14 blocked positives and
5 blocked negatives and all prior outcomes matched `067ddd1af`.

Repeat the six-owner control above with distinct counters. Insert
indices 0 and 2 through 5, then insert index 1 and take index 0 either
inline or through `relay_insert_take`. Extract indices 1 through 5.
Begin and immediately complete six exclusive loans, all on the first
capture or one on each successive capture. Destroy all six owners and
check the counters. Median of three Debug invocations per cell, one
frontend worker, no cache, object emission. RSS is the largest CLI
process in each group.

| Targets | Inline GlobalSafety ms | Wrapped GlobalSafety ms | Peak RSS MiB inline / wrapped |
| --- | ---: | ---: | ---: |
| Same selected capture | 319 | 317 | 138 / 138 |
| Six distinct selections | 2,783 | 2,794 | 156 / 151 |

These samples show similar cost at this width. They do not establish
an asymptotic bound. Each supply walks its dependency cone and currently
indexes a translation vector the size of the callee. Refining several
physical grant targets can still distinguish permutations. Keep this
cost separate from binding a mixed population.

#### Limits of exact populations

Each domain is homogeneous. Private tuple carriers can be reused across
edges. The working frame can reserve an input per potential demand,
while the published boundary retains only observed tuples. The number of
demands is finite per summary. It provides no induction rule for growth
on a back edge. Competing retained versions of the same root remain
unsupported. In particular, when a different formal closes a co-bound
root, an extended demand cannot use the post-close version until that
earlier checkpoint has its own operand. Guarded exits
can add different numbers of members. A union of possible dependencies can still demand
separation from an infeasible combination of unresolved arms. Exclude open
changes at erasure, foreign and execution boundaries without
a corresponding contract. Keep receipt-bearing and variant payloads
unsupported here. The exact products serve as a reference for an
[inductive remainder](resource_authority.md#a-population-of-live-values)
that must conserve captures, support a consuming exhaustion decision and
prove closure on both growth and failure.

**Keep the following controls separate.** A helper inserting two owners
now works before a balanced refresh loop in both orders. Two consecutive
calls to `refresh` work inline and through an ordinary wrapper, including
different indices. Replacing the returned member with a different token
or retaining its capture prevents reuse of the selection.
A loop inserting then immediately removing one member closes. Inserting
on a back edge before draining after the loop remains unsupported.
Changing the declared arity cannot prove closure.

There is a separate exit obligation. In 450, change the independent
counter from a local to an input reference and move its contents into
the local destination. The returning helper still fails the custody
check at its boundary, even with both captured counters local. The
terminal alias control only tests the effect on the remainder. It
cannot establish that the normal return accounts for every owner.

**Intermediate cost at `0b6eb5e6d`.** Repeat the audit workload with
the [Item, put and take](../tests/feature_tests/_support/opaque_row/row.rg)
definitions in the same source module. In a helper with a borrowed
allocation, unroll N locals and N owners. Owner i has weight i and
captures counter i modulo K, spelled as a direct reference. Mark empty,
put all N, take all N into separate locals, mark empty, then destroy
the results in order. Call the helper twice on an eight-slot C heap
allocation. Build each module once in Debug with one frontend job,
`--stats` and `--just-emit-obj`. Use the same on-disk caches throughout.

Temporary counters in [closeFrame](../src/4_semantics/safety/effect_summary.zig)
sampled the helper. Peak counts distinct alternatives at one destination
immediately after a successful edge reaches the header index, before
the next join reduction. Visits count dequeued block/alternative pairs.
Exit counts alternatives after the final frame reduction, still before
function interface projection. GlobalSafety time covers the whole module.
RSS is the CLI process maximum in MiB, including unrelated compiler work.
These single observations are diagnostic, with instrumentation removed
from the published compiler.

| N | K | Peak | Visits | Exit | GlobalSafety ms | RSS MiB |
|---|---|---|---|---|---|---|
| 3 | 1 | 3 | 57 | 1 | 185 | 136 |
| 3 | 3 | 6 | 100 | 3 | 212 | 116 |
| 4 | 1 | 6 | 93 | 1 | 202 | 116 |
| 4 | 4 | 24 | 254 | 4 | 308 | 117 |
| 5 | 1 | 10 | 154 | 1 | 253 | 116 |
| 5 | 5 | 60 | 719 | 5 | 632 | 118 |
| 6 | 1 | 20 | 264 | 1 | 328 | 116 |
| 6 | 2 | 64 | 721 | 2 | 621 | 119 |
| 6 | 3 | 144 | 1,443 | 3 | 1,113 | 122 |
| 6 | 4 | 224 | 2,039 | 4 | 1,533 | 125 |
| 6 | 5 | 300 | 2,628 | 5 | 2,061 | 124 |
| 6 | 6 | 360 | 3,229 | 6 | 2,703 | 125 |
| 7 | 1 | 35 | 471 | 1 | 508 | 118 |
| 7 | 7 | 1,260 | 13,297 | 7 | 12,268 | 217 |

Every entry reported one alternative. At N = 7 both helpers had 142
blocks. Changing K from one to seven grew their ports from 291 to 333
and their peak by 36 times. Even identical captures leave many choices
of vacant registers. The experiment exposes intermediate growth before
any loop or recursive call. It does not establish a general growth law.

The [active graph measurements](sparse_effect_graph.md#work-at-the-boundary)
repeat the two N = 7 rows. Keeping versions inside a mutable DAG reduces
reconstruction. Both peaks remain unchanged. Evaluate the remainder
abstraction against these peaks and the controls above, separately from
the cost of each graph composition.

**Closed selection.** The [same graph projections](sparse_effect_graph.md#independent-outcomes-inside-a-frame)
represent private branches and selection without replacement. The
outgoing-edge demand scan and per-ordinal opening loop are gone. A
guard, observation or disposition asks its own question. A proof for
every row suffices. Otherwise refine a single rank and retry at that
version of the graph. Choosing an occurrence never implies separation
of captures. A changed grant still needs a definite target. Keep the
checks for 497 versus 499X and 500 versus 501X through ordinary and
erased transfer.

**Guarded extraction.** The incoming layout reserves space once. The
[ordered use](sparse_effect_graph.md#demand-at-an-open-boundary) in the
graph determines whether to supply a member. This replaces unconditional
entry and exit checks on that space. In external code,
[459](../tests/feature_tests/ownership/459_opaque_population_guard/main.rg)
skips a refresh on empty and populated storage, refreshes through two
calls, and checks destruction counts across both arms of a conditional
drain. An actual extraction after drainage must still fail before abort
([460X](../tests/feature_tests/ownership/460X_opaque_population_guard_missing/main.rg)).
Skipping a drain leaves the token outstanding
([461X](../tests/feature_tests/ownership/461X_opaque_population_guard_retained/main.rg)).
The native inline and helper versions agree for an empty domain with
the guard off and a populated domain with either guard. Before this
change both calls with the guard off failed during safety analysis.

**Representation gate.** The [shared](#shared-populations-at-a-call)
and [mixed](#insertions-before-an-open-selection) cases now keep
successive demands and their proper residuals. The next comparison is
two modifying roles on one actual root versus the same operations on
two independent roots. Every check must observe its reaching version,
including on an early failure. A merge of the final populations loses
that order.

Keep the current division of responsibility. The provider promises
that a particular slot belongs to the domain and has the stated
occupancy. The checker conserves the whole bundle, checks access and
loan conflicts, tracks the residual obligations and rules out a false
exhaustion claim when a token remains. A new promise of disjoint
captures would be false for valid uses of the same collection. No
additional primitive is needed for closed selection.

Require the [finite interface proof](resource_authority.md#finite-interfaces-for-loops-and-recursion)
before accepting repeated net growth. Fix roles for the entry, named
members, domain, backing, lifetime bound, pending grants and arbitrary
retained obligations. Track presence and exhaustion separately from
custody. For each back edge prove `Id ⊔ (H then Back) ⊑ H` under every
admissible input binding, including newly issued obligations and
violations on nonreturning paths. Check every member of a recursive
group against the same candidate summaries. A missing proof must
remain explicit. An iteration count, a vacant register or identical
published entry sizes cannot discharge these checks.

For the [closed workload](sparse_effect_graph.md#measuring-symbolic-selection)
compare peak graphs, visits, refinements, columns, live projections,
total time and memory at fixed N while varying simultaneous uses. Keep
the exact small oracle separate from [publication](sparse_effect_graph.md#returning-uncertainty).
A call must freshen the binder, preserve checks after the last result
dies and distinguish only the operand whose answer is needed.

**Acceptance.** In the [two-owner test](#transfer-and-remainder), reverse
the selection, alias the captures, refuse the transfer and terminate
after a failing use. Compare the selected and residual obligations across
storage, erasure and execution. Keep the hidden-dependency rule until
the implementation can prove the last use of a capture. A future choice
to allow earlier expiry changes the language and requires its own review.
Stop before growing the population if a single transfer needs the
client's field order, provider name or index algorithm. Require
[closure](sparse_effect_graph.md#cyclic-boundaries-with-dynamic-storage)
before generalizing to unbounded populations or recursion.

Use the [structural inventory](resource_authority.md#what-should-disappear)
for deletion criteria. In the [flow solver](../src/4_semantics/safety/effect_summary.zig)
compare the number of visits, alternatives, terms copied, peak live
bytes and obligations before and after projection. Entry substitution
and local rewrites can be efficient while `importPrefix` still copies a
growing prefix and `closeFlow` keeps the block histories. Distinguish
a cheaper splice from a smaller set of states that require splicing.

### What is already established

* **Storage.** A parent write commits its descendants. A subtree read
  checks every covered leaf even for an unused argument. Publication on
  normal return requires the complete result. `projected_init` borrows
  sibling result fields across calls. Reading `values().items[1]` also
  works under closed evaluation. Creating an observation of a field in a
  plain local record (`&result.sum`) can still require an unavailable
  place. Simultaneous exposure of a parent and a descendant needs typed
  overlap.
* **Observations.** Direct and call-mediated writes update same-typed
  views of an enclosing record under an identity test. The origin and
  saved generation of the new observation follow the same guard. A
  detached copy keeps its previous referent. The tests retire alternate
  referents to distinguish retargeting from stale reads.
* **Selection.** `compositional cleanup follows the surviving owner`
  covers sixteen combinations of direct, forwarded and nested calls,
  selected owner and aliased captures. Two anonymous inputs can come
  from separate calls to the same producer. The unselected owner is
  destroyed before return, the survivor after the caller retires a
  capture. The storage publication test independently retires either
  of two regions or returns both.
  Aliasing those results must make a repeated retirement fail. Permuting
  the ports must preserve any outstanding destruction obligation.
* **Extraction.** Ownership 427 compares both member choices and counts
  the two cleanups separately in native code and in the VM. In 428X
  only the member left in the record reads an expired capture. The
  `compositional extraction` controls compare a direct move with a
  helper that takes a field. They check the old view of each sibling,
  a whole-record move after extraction and two arguments that compete
  for the same field. These tests select a statically identifiable
  member. They provide no evidence for anonymous populations.
* **Replacement.** With a known lexical destination the plan freezes
  the generation before preparing the new value. The VM tests compare
  destructor order for direct and indirect writes. Consuming the old
  destination during preparation fails before cleanup. Only the writer
  observes the new generation. The nested control repeats a replacement
  in a loop and checks the surviving sibling, a saved child view and
  expiration of the new referent independently.
* **Erasure.** A checked Virtual transfer can forward an owner with a
  captured observation. Rebuilding the owner with the same capture
  violates the contract. Retiring the capture before cleanup fails at
  the destructor. This tests conformance and a statically resolved call.
  For an unconditional by-value transfer, `carries_execution` also
  checks each execution receipt against its entry coordinate on every
  normal return. The source must be vacant and the declared output must
  receive that identity exactly once. The Virtual execution test forwards
  two identical envelope types through a helper and rejects a contract
  naming the wrong envelope. For a forwarded choice, the output guard
  must establish the active input payload too. The queued variant can
  carry its receipt. Neither the idle variant nor the unguarded choice
  proves that a receipt exists. This proves descriptor conformance only.
  Submission with different success and refusal effects, completion and
  dispatch using only the public effect remain separate obligations.
* **Execution order.** An embedded block result executes once before
  trailing cleanup. A detached result runs after the statements. The
  `compositional sequence` tests cover both positions, empty packed
  arguments and a failing read. In `compositional indexing`, evaluating
  the index moves the array. Loading the destination succeeds. Loading
  the vacated source or following its old observation fails. A receiver
  computed by an earlier call retains its own value.
* **System startup.** The three stream initializers and process argument
  acquisition ran natively on Linux. Their audited empty footprint covers
  Argi memory only. Windows can configure the console or prepare a
  process-wide argument cache. This grants neither isolation nor reference
  validity to an integer address.

The [borrowed loop](../src/4_semantics/frontend_test_support.zig) uses
CAllocator and passes a mutable array to a helper. It inserts 32 integers,
then verifies each pop in reverse order. Native executions with initial
capacities 1 and 32 both returned zero. Two observations of index zero
can coexist. Insert the loop between observations and only the fresh
one remains usable. The stale test checks the exact source of the read.
This tests replacement of a backing with a bounded set of observers.
It leaves the survival of multiple owned elements untested.

## Next integration slice

**Resolve once, then transfer the selected value and account for what
remains.** See the [place invariant](sparse_effect_graph.md#one-current-state-per-place).
Whole lexical owners already use their place's occupancy and custody.
An address captures the reaching generation. A saved reference captures
its origin, backing and version at definition. Retargeting the source
field leaves that snapshot unchanged. By-value parameters still use a
temporary receiver when addressed.

### A name should be optional

Compare a live scalar and a vacant one. The example uses a call result
through a local binding.

```argi
select := (.left: &Int32, .right: &Int32, .flag: Bool) -> (.result: &Int32) {
    if flag { result = left } else { result = right }
}
main := () -> (.status_code: Int32) {
    live: Int32 = 42
    empty :: Int32
    value := select(&live, &empty, true)
    status_code = value&
}
```

Replace the last two statements with
`status_code = select(&live, &empty, true)&`. Both forms must read 42.
Swap the arguments and both must reject the read, even if it supplies
an unused argument. Repeat with a function that always returns its
first input and one returning a record with the selected observation.

On Linux with a fresh frontend, all twelve initialized inputs built and
all twelve vacant inputs failed at the read. At `4963d7d53` all twelve
unnamed forms stopped at unsupported lowering. These are compile-only
checks, separate from the program matrix.

The [frontend tests](../src/4_semantics/frontend_test_support.zig) also
put a call that moves the referent in a later argument. A scalar loaded
earlier survives. An earlier observation used by the callee expires.
When a record mixes plain fields and observations, evaluate each source
once and publish all its leaves together. The move of a plain field
prevents reusing the source. Keep a negative test for that reuse.

The [cleanup program](../tests/feature_tests/ownership/425_anonymous_owner_cleanup/main.rg)
counts destructions before and after consuming the selected result.
The [negative control](../tests/feature_tests/ownership/426X_anonymous_owner_expired_remainder/main.rg)
expires the unselected capture in the final argument. Checking only
the returned owner would miss the failure entirely. The frontend test
also checks that a diverging argument preserves earlier checks and
prevents later reads.

Four native variations on the cleanup program ran the selection in
a five-iteration loop. Selecting either owner gave five destructions
per counter, or ten on the shared counter when the captures aliased.
Each iteration disposed of both owners. This tests reuse of the private
coordinates and leaves simultaneous retention across iterations open.

### Transfer and remainder

For a value stored behind a selection, transport every active typed leaf
together. A reference leaf retains the observed versions of its own
referent. A moved child transfers custody and changes the versions of the
source and destination places. Consuming a selector does not account for
the transferred contents or the rest of the domain. See the
[opaque storage audit](#opaque-storage-audit) and
[worker acceptance conditions](transferability.md#native-input-handoff).

Use two outstanding values first. Move one out, invalidate either
capture and destroy in both orders. Refuse the operation before moving
anything, then fail after the first move. For each outcome record who
owns each value, which observation its destructor will read and who has
access at that point. A transfer that loses one of those answers needs
a better effect boundary before it can be repeated or summarized.

### Grants and initialization

The graph test `compositional fixed and stored selections` compares a
fixed place with an observation copied from it across backing validity,
generation equality, read grant, write grant and occupancy. The RHS
precedes the write check. A callee can grant access to its continuation
but cannot retroactively authorize an argument.

A binding's initial write, access through a reference and authority to
dispose of a lexical owner are distinct. A declaration without an
initializer can consume its first write on either branch. Moving out
does not recreate that permission. A by-value input has a constant
slot. Its stored mutable references can still write their referents.
A moved match payload owns a fresh local slot. A mutable local copy of
a borrowed handle preserves its original dependencies.

A readonly formal receives no write grant and must preserve its restricted
port. A writable formal receives only the reaching grant. The
`compositional binding withholds` and `compositional owner views` tests
vary both grants and argument order. Moving or destroying an occupied
owner requires write authority even for an empty destructor. Inactive
cleanup does not demand that authority.

### Different entries into one publication

| Entry | Inputs and grants | Control |
| --- | --- | --- |
| Ordinary program | Plain external data and ambient mutable module authority | Check all reachable decisions |
| Isolated callback | Plain signature checked before dropping unused inputs, no ambient module authority | Reject conditional hidden global access and unknown effects |
| Closed evaluation | Freezable arguments checked against their actual types, no ambient module authority | Bind known Bool and two-way tag decisions before checking obligations |
| Submitted worker | The actual entry, packet, receipt and transferred grants must agree | No independent grant at a callback address |

The [execution tests](../src/execution/tests.zig) reuse a publication
with different entry grants and a write before divergence. They also
check invalid closed arguments, a failing decision with zero VM fuel
and rollback before any constants escape. A closed evaluation proves
nothing about a persistent session. Keep session state, retained values,
source provenance and transaction rollback as separate release checks.

### Submission and recovery

**Decision.** Bind the entry, packet and permitted accesses once, before
erasure, in a linear request. A provider can move the request or consume
it at a certified boundary. Making the callback address available separately
would require another proof of its use. Avoid extending the callback
use counter to chase bindings, fields or aliases. A transfer contract
must preserve the exact obligation on the chosen outcome.

| Evidence on a normal return | Sender may reuse | Still owed |
| --- | --- | --- |
| Request forwarded | Neither the packet for writing nor the exclusive captures | The original request |
| Refused before any start | Packet and captures | No loan |
| Accepted after synchronous copy | Packet storage | Completion of this execution for its captures |
| Failed synchronization | Packet storage | The same completion |
| Certified completion | Grants suspended by this execution | Ordinary result extraction or destruction |

Use the same receipt identity at the point where a hidden grant becomes
visible again. Discharging an obligation cannot retroactively authorize
an earlier access, revive a generation or hide a loan at scope exit.
The [provider controls](safety_repros/check.sh) cover threaded execution
(01), rejection (05), premature access (06X), reuse (21X), forwarding
(115), inline execution (144) and a custom implementation (147).
All seven were blocked at baseline. Keep them distinct from the smaller
controls below. A successful drop does not prove a fallible join and a
refused borrowed packet does not prove cleanup of an owning argument.

Start with the [public witness boundary](../description/173_concurrency.md#exclusive-execution-witnesses).
Cases 465 through 468X exercise two simultaneous loans through wrappers,
reverse completion, the remaining suspended grant, swapped witnesses and
repeated consumption. Cases 469 through 471X carry a witness alongside
the suspended address through a library record, check mismatched fields
and reject implicit disposal. Pending identity follows the selected
storage through moves. Only the field's own custody activates its
cleanup. The library currently needs a lexical owner for unpacking
and explicit completion. This is a sender-side proof. The worker must still
receive its precise entry grants through authenticated submission. Do
not open an isolated callback just because some caller took a loan.
The generic witness and the private native receipt are different types
sharing the graph's execution identity and loan transitions. In particular
the public completion primitive cannot discharge a native task receipt.

The [lend and worker checks](../src/4_semantics/safety/function_effects.zig)
establish the following parts of the protocol independently.

1. **Lend.** Read the packet for its synchronous copy. Bind captures
   using exact entry paths and saved observations. Check separation
   between the packet and loans and between captures of a single offer.
   Check both grants for the mutable packet and exclusive captures.
   A readonly capture requires read access alone. Suspend writes to
   the packet and both grants on each exclusive capture.
   The worker receives a private copy and never restores the source.
   Composing the copy event with an inferred wrapper releases the source
   alone. Refusal restores all grants and consumes the provisional token.
   A repeated copy, a capture substituted for the packet and a refusal
   after acceptance fail in the typed control. Actual refusal consumes
   the sealed obligation during ordinary cleanup. The caller cannot
   choose a different packet during recovery. A callback or layout
   cannot be replaced after preparation.
   Each suspended grant contains its previous value, the receipt and
   the event that ends the loan. The checker no longer allocates pending
   receipt coordinates on every candidate region. Readonly captures
   suspend writes through other aliases without gaining write authority.
   Distinct readers can finish in either order. Removing a matching
   suspension preserves the others, including a pre-existing denial.
   End of storage checks for remaining loans, even before divergence.
   The lifetime of the sealed carrier and that of the packet remain
   separate obligations.
2. **Bind.** The checker verifies the typed worker input and output,
   including unused inputs and same-width signedness substitutions.
   The receipt names the selected worker independently of its signature.
   Two receipts can be packed in reverse order through a helper without
   merging their identities. Binding both inputs to one receipt fails.
3. **Check the worker.** Its private branch of the lend effect receives
   fresh buffers and restores only matching suspended grants. Captured
   occupancy stays symbolic. Direct entry occupancy requirements flow
   back to the caller before suspension, including reads before abort.
   The test writes one capture and reads another vacant one. Private
   requirements, unresolved guards and derived predicates fail closed.
   Worker writes do not reach the submitter through this projection.
   A private callback address used directly and exclusively by a checked
   lend can rely on that entry proof. Reachability checks unique use of
   both the address and the argument record. A separate address of the
   same function, an exported entry or an address stored in a binding
   still needs an independent entry proof. The real-core test exercises
   a worker write and publication, rejects an extra address and rejects
   a conflicting sender write. The sender aborts before receipt cleanup.
   The native executor receives that address inside the sealed offer.
   Access to its representation cannot authorize a second invocation.
4. **Publish.** The existing `_initialize_task_output` operation requires
   the receipt, valid backing and generation, write access and vacancy.
   The plain output must be initialized on every normal return after
   cleanup. A second publication fails. An abort owes no output. The
   adapter supplies aligned, disjoint buffers live for the callback.
   A local anchor alone cannot establish those facts.
5. **Recover.** The graph tests restore both suspended grants only with
   the matching live receipt. Occupancy and generation are unchanged.
   Completion requires the authenticated event in
   [the native adapter](../core/memory/execution_access.rg). An outstanding
   result still needs extraction or destruction.

The [typed sender](../core/tasks/future.rg) now gets the entire request
from the authenticated lend. `TaskRequest` is a library alias for its
result. Before erasure the issuer establishes the worker, the input
address and layout in one operation. These fields form one linear leaf.
Ordinary functions can transport it inside records but cannot take a
field address or substitute an entry, source or layout. The checker
identifies this leaf through registered primitive signatures. A provisional
offer contains no joinable task. Only a successful [start](../core/tasks/executor.rg)
installs a handle in a new receipt. The worker identity in the effect
graph is independent of that handle. The native adapter tracks join
status once. Both joining and releasing the buffers wait for the worker.
Only release clears the handle. The receipt is sealed against field
replacement even in the enclosing task destructor. The owned issuer packages its input
by reference so that rejection leaves cleanup with the sender. Verification
of owned worker handoff remains open.

These are library invariants. The [native probe](../tests/feature_tests/concurrency/148_execution_protocol_failures/native.c)
checks snapshot isolation and duplicate submission to a reserved output.
Borrowed requests have no output reservation. Their single submission
depends on linear consumption of the request.

The native start moves the same static receipt to the returned owner
after the synchronous copy. A zero handle goes through explicit close
on the library's error path. This avoids inferring any execution fact
from a numeric handle test. A release of a symbolic input remains an
ordered graph root until substitution finds the lender. The reducer
can then remove it and return only the matching grants. The frontend
test exercises the installed definitions of `execute_inline`, rejection,
two distinct outstanding executions and a write before synchronization.
Cases 473 and 474X submit two workers through the public virtual
interface. An ordinary consuming function joins the second by scope
cleanup. The second capture can then be read. The first remains
unavailable even through a saved alias until its own future is
consumed. A provider returning failure without starting the task
restores the original grants through destruction of the unstarted
offer (475). Inline completion still requires synchronization from
the caller's perspective (476X).

A descriptor selects code and maps declared access regions. The
evaluated handle supplies the receiver and its captured dependencies,
including the FFI observation copied into an accepted result. Only
matching receiver layouts, methods and domain maps permit selection
through a unique implementation. Callers must still prove receiver
access. A bound on the sealed source requires its exact live receipt.
The fallible binding and a match select the same variant subtree.
A failure can widen plain error reasons but cannot silently discard
an observation or a linear payload.

Keep proof of the outcome independent of the access footprint. A
carried obligation must occur on the declared result. Completion
requires an authenticated release of the source even if the
implementation returned no receipt. Test substitution, a wrong
outcome and a provider dropping an accepted result before returning
failure. Pairwise loan separation
still has quadratic space cost. Keep conditional and indexed loans,
owned worker payloads and shared capture modes open until covered.

### Conservation after substitution

Primitive relocation and Virtual relocation publish the same structural
transfer over their formal places. Each owned child must deliver its exact
token to the matching destination path and expire the old generation.
Reject a partial source or a transfer that occurs on only one arm of an
unconditional contract. Destruction through a reference consumes the
referent's token and preserves its backing.

A caller can vacate A when a flag is true and B otherwise. A helper can
use the same flag to choose which way to move. Resolve that decision and
late aliases against the incoming state. A preceding write can make the
token conditional on aliasing. Unknown overlap preserves order. An
unresolved selection cannot certify vacancy. A slot can enter and leave
vacant while changing generation.

Retention, forwarding and destruction compete for the same entry token.
The destructor's availability check roots a terminal use even after the
place is emptied. Until each transfer preserves linearity through
substitution, joins and projection, keep checking every normal exit.

For a factored output, follow only decisions demanded by the selected
occupancy, custody, generation and children. Two claims on a token must
disagree on a shared decision. A path fixing d distinct Boolean inputs
covers 2^-d of assignments. Disjoint paths account for the token exactly
when their weights sum to one. Binary carries check this without rounding.
The publication retains the conditional terms. A single destination can
still have exponentially many paths and pairwise exclusion is quadratic
in uses of a token. The check conservatively includes unresolved infeasible
paths.

Private record moves consume occupied slots independently of their
referents. The `compositional private` controls move two fields pointing
to the same referent, invoke a packed argument and return a mixed record.
Reading a whole record still requires every part, including plain fields.
After transferring a stored observation, retiring the old destination
referent must leave the new value usable. Retiring the source referent
must fail at the next read. Repeat through a forwarding call.

The [VM](../src/execution/storage.zig) and
[LLVM](../src/5_codegen/llvm/codegen.zig) update flags at the evaluated
referents on the executed path only. A skipped transfer leaves both
flags alone. Replaying a transition at the caller could destroy the
wrong value when the helper refills its first source through an alias.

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
| Structural values | Optional references through helpers, swaps, inactive siblings and both `optional nested owner` tests | Replacement with a retargetable destination, overlapping projections, partial destruction under a parent destructor |
| Virtual | Missing and reversed moves, invalidation by an empty implementation, access through field and parameter handles with distinct receiver layouts | Conditional outcomes, receiver domains and fresh owned results through erased calls |
| Collections | Isolated CAllocator growth, push/pop, saved base through `data` and plain `get_reference` reads | Check multiple Virtual implementations, mutable views and payload dependencies |
| System | Keep the isolated controls independent of System | Separate deferred allocator results from the opaque payload transfer in the isolated owner control |

Use the [frontend tests](../src/4_semantics/frontend_test_support.zig)
and [program pairs](safety_repros/README.md). Frontend acceptance, graph
inspection and execution are separate checks. Unsupported lowering,
a crash or a timeout leaves the intended property untested.

## Opaque storage audit

### External owner test

The [trusted boundary](../description/34_safety_model.md#trusted-boundary)
applies equally to third-party libraries. Review the declaration, the
caller's permission to invoke it and the evidence consumed separately.

| Boundary | Current evidence | Required behavior |
| --- | --- | --- |
| Declaration | The [registry](../src/4_semantics/primitives/registry.zig) identifies canonical operations | An identical external declaration cannot issue a grant or assert an effect by name |
| Fresh storage | Types 432 transports an acquisition through a loop. Types 434–437 exercise a private external owner with a checked prefix and its own release operation | Preserve the exact grant on success, its absence on failure and the inherited parent's lifetime |
| Opaque contents | Public operations accept a user-defined storage type. The active transfer carries multiple occurrences and preserves an open remainder through calls | An extracted owner and the remainder retain their obligations and dependencies. A local occupancy premise cannot discharge a known token |
| Encapsulation | Collections 54X protects a private helper. Concurrency 386X protects another module's representation | Keep both rejections. Apply the same defining-module rule to a third-party type |

Use a library outside core and a separate client. Give the library a
different layout and private fields. First acquire through an existing
provider. Establish a smaller authorized range, select a slot, insert and
extract an owner, then retire the range and release the backing exactly
once. Repeat with an inherited range whose retirement must leave its
parent alive. Compare with a static slot and with the ordinary core path.
Check failed acquisition, duplicate consumption, stale aliases and cleanup
through both backends. A wrapper that still constructs `Allocation` inside
the library exercises forwarding only.

Reuse public operations where possible. If a necessary operation is
private, expose the smallest evidence-consuming interface. Keep grant
issuance, private layouts and provider-specific helpers encapsulated.
Reject a design that needs a new registry entry for a client type,
recognizes its fields in a backend or bypasses a check based on the
caller's module. No runtime descriptor is required solely to identify
an implementation to the checker.

**Independent range owner.** The [external pair](../tests/feature_tests/_support/range_owner/pair.rg)
uses the [public range](../core/memory/heap_allocation/StorageRange.rg)
without constructing `Allocation`. It grants two UInt32 positions from
32 bytes, inserts both values, lends them under a zero-sized view marker
and retires that marker before extraction. It selects a deallocator for
the original reservation and ends the range separately. The client of
[434](../tests/feature_tests/types/434_external_storage_range/main.rg)
only constructs, reads and observes the cleanup total. Native and VM
execution both recover 42. A third position fits physically but aborts
in the common range check. Editing the private count and reading after
retirement fail at compile time. No registry entry, backend layout test
or runtime table was added.

**Typed range parity.** [438](../tests/feature_tests/types/438_external_storage_range_owner/main.rg)
uses a second position in a two-element range with one occupied member.
It requests the checked layout, reselects an owner carrying a mutable
reference, runs its destructor and releases the original bytes. Without
preparation the native counter happened to work while VM selection failed
with `ExecutionMissingCleanup`. Both now use the same existing preparation
operation at establishment. [439X](../tests/feature_tests/types/439X_external_storage_range_companions/main.rg)
gives the range only enough space for its payload. Both backends must
abort before writing a companion.

`StorageRange` now carries two additional native words per range, including
plain ranges. The offset avoids repeating layout arithmetic on each
selection. The preparation state identifies the VM reservation or native
header. Plain elements need no per-element companion. No runtime record
tracks the proof of domain membership.

The provider is trusted to release the original reservation. The owner
maintains occupancy and withdraws loans before mutation. Keep the existing
wrapped-slot controls separate from the closed transfer. With
and without the range API, types 400X and 429X stop at Virtual, 428X
at unsupported lowering and 430 at inherited access. Their intended
checks remain unverified.

**Surface and limits.** Reuse the operations in the registry. Expose
less than the runtime layout.

* Consume an `AcquiredStorage` to establish a checked range under an
  anchor. Only the acquisition adapter authenticates success. An inherited
  range instead depends on its parent. Keep the release strategy with
  the owner. Ending a child generation must never free its parent.
* Select within that range. Both public paths use `_checked_storage_slot`
  with a private `_StorageWindow`. Require the actual preparation state
  when preserving reference evidence or conditional destruction.
  Preserve logical indices for zero-sized elements. Reject stale or
  forged windows. Do not expose mutable bounds or companion addresses.
* Use the existing opaque operations at actual insertion, extraction,
  borrowing, relocation, drop and emptying. The implementation justifies
  membership, occupancy and traversal. The graph moves the selected
  guarded leaves and keeps the remaining obligations. A collection
  publishes length in ordinary code after initialization and invalidates
  views before displacing values. No primitive for publishing a length,
  promising a whole function safe or synthesizing a payload is needed.

Recheck parity with multiple owned elements and inherited storage before extending
the public surface. Keep the current
[hidden-dependency rule](../description/34_safety_model.md#opaque-storage)
until precise removal of a dependency can be justified without guessing
which other members share it. A more permissive rule for clients would
need a language decision.

### Storage operations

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

[391](../tests/feature_tests/polymorphism/391_erased_owner_transfer/main.rg)
executes the two-owner transfer through a helper whose receiver can have
two layouts. Native and bytecode execution agree, including the reversed
selection with aliased counters. [392X](../tests/feature_tests/polymorphism/392X_erased_owner_transfer_expired/main.rg)
rejects the selected destructor at its saved read. Expiring the other
capture after that destructor instead fails when leaving the pair's
scope. Reading a capture under `no_access()` fails even before an abort.
The caller uses the same relative leaf move as an ordinary operand.
A projected owner still needs its own live path, independent of the
contract. No primitive or runtime metadata was added.

Compare `array_view_failed_growth` with `array_view_two_allocators`.
Both must preserve the observation on failure. The latter also requires
an erased success result that transports custody and dependencies. A
plain access contract cannot express that result. Do not select one
implementation's layout for another or infer success from the failure
behavior of the test provider.

### Reading a selected slot

The range selector accepts vacant storage. Only the returned observation
of an [occupied borrow](#occupied-range-loans) carries the occupancy
promise for the supplied generation. The backing supplies authority.
Its generation and the original anchor still constrain the loan.
The checker follows consumption through nested restrictions and copies.
An independently selected address
has its own event identity. The library must invalidate the shared bound
before ending the element lifetime through any such selection.

The establishing parent can expire while the selection and occupancy
anchors remain live. The frontend control `compositional slot observations`
uses two independent anchors. An unused loan may expire. Reading it
locally or through a helper must fail before an unconditional abort.
Checking only on retirement misses that violation. The graph control
`compositional backing follows` compares 256 combinations of branch,
snapshot and availability against direct selection. A common outer
restriction applies after joining the two bounded views. This removed
the mutable parent observation ports on acquired regions.

At `f70752532`, replace `get_reference` with `get` and `saved&` with
`saved` in [`array_view_live`](safety_repros/array_view_live/main.rg).
The direct copy stops at `UnsupportedInheritedAccess`. The [reference
path](../core/lists/dynamic_array_views.rg) establishes occupancy, while
[the direct copy](../core/lists/DynamicArray.rg) reads a raw selection.
Have the representation owner establish occupancy once for either kind
of read. Keep a bare slot or a lifetime restriction insufficient.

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

### Trust and invalidation

The [separation decision](resource_authority.md#when-separation-matters)
changes where to spend inference effort.

| Existing path | Decision |
| --- | --- |
| [Offset and reinterpretation](../src/4_semantics/primitives/registry.zig) | Keep the cheap distinction between the whole referent, its footprint and unknown storage. Offset arithmetic, even by a constant, is not a partition operation. Do not recover adjacent element ownership by tracing the arithmetic |
| [Reservation](../core/memory/heap_allocation/Allocator.rg) and [relocation](../core/memory/MaybeUninit.rg) | Use the same explicit byte-range guard. Include both the authenticated storage and cleanup extents. Keep the reservation check before writing metadata. The element check is later and covers fewer bytes |
| [Collection growth](../core/lists/DynamicArray.rg) | The implementation supplies live source, vacant destination, membership and exhaustion. Do not infer a prefix invariant from length assignments. Retain the old backing on failure. Remove the explicit preserved-reservation argument only when every admitted provider, including an external one, supplies the same exclusion **before the first write** |
| [Acquisition](../src/4_semantics/safety/function_effects.zig) | Looking backwards through calls on a bare `UIntNative` transports a requirement to spend an existing receipt. It cannot prove a new acquisition. Prefer moving [typed storage](../core/memory/heap_allocation/AcquiredStorage.rg) in library APIs. Retire this search when the low-level forwarding boundary explicitly takes a receipt and both forwarding and double-spend controls can use it. Never replace the search with permission to spend an arbitrary integer |
| [Execution](../core/memory/execution_access.rg) | Let a provider certify the external event. The checker still binds the worker, captured grants, lifetime restrictions and their return to the same receipt. A trusted range claim cannot certify completion |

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
  separation. Keep [owner obligations](#owner-populations-across-calls)
  across partial transfers and errors. A claim of emptiness must never discharge known custody.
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

An exact value-to-slot transfer with no retention domain composes the
primitive's ordinary store. Capture the arguments before entering it.
Check the destination at commit. A planned replacement has already
evaluated its initializer before the old destructor runs. Never schedule
that initializer again. The direct and wrapped scalar fixtures (106,
109–115) check execution, source consumption and primitive identity.
The [owner fixture](../tests/feature_tests/ownership/429_tracked_slot_transfer/main.rg)
also checks automatic cleanup of the remainder in both backends.
Nested opaque consumption and anonymous owners need the retention
domain below.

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
path, including earlier lifetime and authority failures.

For a decision between live selections, project the event identity,
backing and anchor under the same predicates. Origin and snapshot must
agree on the event. Invalidate a reaching copy only where its event was
consumed. The graph test compares both arms of a conditional reselection
with a saved copy across 256 combinations of lifetime and authority
inputs. It checks that no selection terms survive the second consumption.
This covers distinct events on the same backing. It does not establish
physical separation or prove occupancy after reselection. Reselecting an
empty physical slot would violate the library's occupancy promise.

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
zig build test-internal -j1 -Dtest-jobs=1 --summary all \
  -Dtest-filter=compositional -Dtest-filter='safety structured' \
  -Dtest-filter='bytecode safety preserves observations' -Dtest-filter=effect_summary \
  -Dtest-filter='storage overlap respects union layout' \
  -Dtest-filter='safety effect execution interns identical' \
  -Dtest-filter='compile-time evaluation binds frozen' \
  -Dtest-filter='compile-time evaluation proves its dependency unit' \
  -Dtest-filter='a constant protects the slot' \
  -Dtest-filter='selected owner copies' -Dtest-filter='match payload' \
  -Dtest-filter='implicit copy' -Dtest-filter='copy permission' \
  -Dtest-filter='metadata require canonical trusted declarations'
bash plan/safety_repros/check.sh --run-positives
```

The [matrix](safety_repros/README.md) reports unsupported cases separately
and exits 2 while any remain. Compare its results with the following
release controls before crediting wider coverage.

The [internal runner](../src/internal_tests.zig) still imports the retired checker. A failure there
can abort the run before many current graph tests. At `f70752532`
`relocate primitive preserves owned root identity` panics in that
checker's `checkRelocation` adapter. Its `load` only handles authority
and occupancy. Port the identity, vacancy and alias assertions to the
production entry or an independent oracle. Keep CI failures in [the
active path](#one-place-seen-through-two-arguments) visible separately.
An unsupported session, foreign contract or projection is not a verified
negative, even if execution never starts.

Check entry selection independently of persistent submissions. A unit
retains its explicit requests even with eager body discovery. Validate
those roots alongside program entries. A helper needed for materialization
alone does not become an extra request. The transaction restores both
sets on rollback. A successful candidate owns the cleanup annotations
for its revision until lowering has consumed them.

The [session controls](../src/execution/compilation_session.zig) cover
selecting a dormant local escape alongside `main` (incorrectly accepted
at `f70752532`), retry and rollback, and explicit destruction in a
separately requested function under allocation failure injection.
Run with filters `unit selection` and `definition publication`.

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
