# Safety consolidation

Baseline: develop at `fe902869e`. The reference-content integration in the
working tree is a separate candidate. The published unknown-call gate already
checks interference against pending loans before applying completion. The
remaining storage problems can occur entirely in sequential code.

## Evaluation and evidence at ownership boundaries

An ownership-transfer probe at `581e10e4f` uses an owner whose destructor
calls an erased verifier. A call replaces the verifier in the first argument
of a two-argument consumer. When the replacement installs a concurrent
verifier, the compiler rejects the transfer. Swapping the providers makes it
accept an owner whose current verifier is local. Both programs have the same
types and call structure. The second program is a safety regression because
admission uses evidence about the overwritten slot.

The summary evaluator currently splits value inference, local replacements and
capability consumption among different expression walks. The discarded-call
walk recognizes a unary wrapper shape. The capability walk models order and
branching, but its value queries can still evaluate syntax against a later
store. A call should have one evaluation event. Evaluate arguments in source
order and preserve each by-value result and address as evaluated. Observe
call-entry referent contents through those captured addresses after evaluating
the arguments. Instantiate the result and all post-values from that entry
state before committing the post-state. A later evaluation of the same
binding uses the current store.

Apply these rules in both the symbolic and concrete domains:

- Projection of a snapshot reads its represented field. A sparse update
  inherits absent fields from its base. In a complete snapshot, an
  unrepresented field contributes no additional evidence. A stored reference
  supplies an address and lifetime dependency. Dereferencing it observes
  memory through the store at that point.
- Composition collects jointly held facts about one value or state, such
  as the dependencies of two fields of a record. An alternative-state join
  retains every possible dependency, and retains a positive guarantee only
  when it holds in every reachable alternative. Distinguish a missing fact
  from an unreachable predecessor.
- Replacement kills facts about the previous contents of the affected
  projection. Borrow roots, storage identity and destruction obligations
  change only according to their own transitions. Possible writes join the
  replacement with the surviving entry alternatives.
- Substitution interprets a symbolic value in a captured argument environment.
  The environment is local to one call and carries no historical expression
  chain. Preserve sparse updates through substitution when they still have a
  common base.

An owned worker result should use the same symbolic result relation as an
ordinary call. Its transfer obligation is evaluated against the submitted
snapshot and the result relation. The execution receipt authenticates the
result and completion so extraction can reissue ownership with fresh
generations. The result relation must account for replaced fields and each
reachable normal return. An unknown relation cannot justify retaining
caller-side metadata. Exact moves are the empty-update case of this model.

Use paired replacement tests in both directions, including nested calls,
discarded results, and conditional evaluation. Include a case where a later
argument mutates a slot whose old value was captured by an earlier argument.
Compare the same owner transformed by an ordinary call and by a worker.
Measure full-suite results and compare frontend time, peak memory, output
size and specialization counts with the same fixtures and build settings.

## Exclusive lending of a work queue

An exclusive loan of a nonplain String already works through an erased
interface and certified completion in fixture `433_owned_task_string`.
The same shape with a `RingBuffer#(UInt8)` filled with two items and a
worker removing the first item fails at the interface boundary. The
following contract covers the receiver's structural storage:

```argi
Work#(.R: Type): Contract = (
    .take: (.queue: R) -> (.item: UInt8) where { writes(queue) isolated() }
)
implement Work#($&RingBuffer#(UInt8)) (
    .take = (.queue: $&RingBuffer#(UInt8)) -> (.item: UInt8) {
        item = unwrap_or_abort(pop(.self = queue))
    }
)
```

With a local queue and an ordinary mutable receiver, constructing
`Virtual#(Work)($&queue)` reports that `take` exceeds its declared bounds.
The ordinary queue operations compile in the same program. Removing an
element accesses queue-controlled backing in addition to its structural
fields. This probe separates the interface's ability to name that backing
from the execution's ability to lend the queue exclusively.

Moving that implementation into the queue's owner module gives access to
its private fields. Declaring a named region mapped to
`region(self._allocation)` and adding `writes(self.storage)` still exceeds
the declared bounds. Mapping `region(self._allocation._storage_reference)`
also fails. These paths identify a structural allocation slot or an
optional reference slot. The access effect refers to the owned backing
selected by the allocation, so the mapping needs a way to denote that
existing storage identity.

A positive probe should read the second item after completion without
synchronization. A negative probe should reject access to the same backing
before completion, including access through an independently obtained view.

## Backing alternatives after growth

On the compiler at `0d4855875`, take a view of a String after calling
`ensure_capacity_growing` on one branch, or after a loop that may grow it.
Both new views are rejected when used. The diagnostic reports an ended
root. An old view taken before an unconditional growth is also rejected,
as required. These probes call the growth operation explicitly, so
formatting into reserved capacity cannot hide the join limitation.

The store join needs a proof about the current owned backing on every
incoming path. It may then issue a current observation tied to that
storage. It cannot treat all historical backing roots as live. Old views
must keep their original dependencies, and active loans must continue
to conflict with access to their backing. The loop join already has
machinery to stabilize owned roots of a slot. A general join should share
the proof of ownership and observation, with the loop separately bounding
how many generations survive fixed-point iteration.

A control at `0d644383b` removes the historical view entirely. A fresh
view still fails after conditional growth, while unconditional growth and
omitting growth both compile and run. The join therefore loses the proof
that the current backing is live even when no old view is retained. The
unconditional-growth stale-view control remains independently necessary.

The [conditional owner replacement](examples/conditional_owned_backing/main.rg)
reproducer narrows this failure to a single ordinary branch. Each predecessor
leaves an initialized array with one backing. The new iterator after the join
is rejected. Adding `else { return }` leaves only the replacement predecessor
and the same iterator compiles and runs. The existing collection fixture 29X
still rejects an element reference retained across unconditional growth.

The failed iterator originally carried three maybe-live generations in the
reduced program. One belonged to a lexical field observed on only one
predecessor. The slot was initialized on both paths, but the join had retained
the older generation entry without marking it for renewal. Renewing the
lexical observation on demand removes that generation from the failure. The
two remaining generations identify different heap backings and still need a
proof relating each backing to the owner on its incoming path.

The incoming array facts each have one live owned root at the same structural
allocation field. The concrete reference leaf has no intrinsic backing marker
in either predecessor. Instead, summary instantiation reads the backing through
an input-owned-roots recipe. That recipe currently flattens owned roots into
ordinary validity dependencies. A proof based only on explicit reference
markers would miss this path. The same rejection occurs with a C allocator in
place of the page allocator.

Collection fixture 178X uses the same branch structure and reads a reference
obtained before the replacement. It must continue to reject when the new
iterator in the reduced program is accepted. Both cases exercise the same
conditional retirement, with the observation taken on opposite sides of it.

Retirement includes guarded outcomes before the outcome is selected. An
observation that sees only unconditional retirements could survive a call
that may free the selected backing. `Tracker.end` and
`Tracker.deferRetirement` cover the concrete retirement transitions. A
control-flow join combines their effects. The loop fixed point will need to
compare the surviving observations and their obligations, since requiring
fresh event numbers to repeat would prevent convergence.

The checker now records the latest possible retirement in the shared proof
namespace. For a root owned and live on one predecessor and absent from the
other value, a dependency on the current owner records the joined mark. The
input-owned-roots summary recipe copies that dependency into a new observation.
Ordinary aliases retain their original dependencies. Collection fixtures 178X
and 179 exercise this contrast. The mechanism also recovers the geometric
growth and priority queue fixtures. At subsequent joins, an incoming owner
can use its still-valid witness in place of unconditional root liveness.
Every incoming value must either prove its owned observation or omit that
root entirely. This lets word count retain its current backing in the loop
without changing what any physical root denotes.

The retirement mark certifies access through an observation. It is not a
precondition for carrying conditional cleanup custody in the owning value.
Checking the mark before the existing custody rules rejected fallible map
copies while forwarding their partially constructed owners. Access through
an independent alias still requires current lifetime evidence.

Prove the relationship between a current observation and its backing on each
incoming path before joining the evidence. Merged owner-root membership alone
is insufficient, since a joined value can retain roots from multiple paths
or from historical observations. Resulting observations must retain every
possible retirement and overlap obligation. Apply the same rule at loop
headers, with a bounded representation for renewed generations. Use the
single-branch reproducer and the stale-view control before evaluating the
larger word count, CSV and URI consumers. Investigate the geometry kernel
diagnostics independently until their backing relationship has been traced.

### Lending a reference selected at a join

A helper selecting between two ordinary mutable references to distinct
scalars can return a reference whose alternatives are both valid. A probe
passes that result to a worker that writes through it and reads the chosen
scalar after awaiting completion. The baseline checker rejects submission
because the merged reference has no authenticated target. A direct local
conditional assignment with the same two alternatives produces the same
rejection. Passing the same scalar as both alternatives through the helper
compiles and runs, including the worker write and the read after completion.
The retained
`mutation_places` can weaken facts about possible destinations, but give
no evidence of complete coverage of the accessed extent.

The useful guarantee here is complete coverage by authenticated regions.
An execution loan would suspend incompatible authority over every covered
region until its receipt completes. An unknown or widened alternative
must break the coverage guarantee. Compare this against existing offset and
reinterpretation negatives before letting a mutation candidate contribute to
the proof. This uses the same distinction as a join of owned backing:
collective membership may survive even when an exact identity is lost.

Execution admission now recognizes complete coverage of a reference selected
through a control-flow join or instantiated from an ordinary summary.
Each covered destination receives a loan with the same completion receipt.
Fixtures 443 and 444X exercise disjoint access and conflicting access before
completion. Fixture 445X joins a direct reference with an unbounded offset
and checks that the uncovered alternative prevents admission.

## Branch snapshot cost

In a synthetic function, each branch assigns a scalar accumulator and adds
one binding to the surrounding scope. Three runs per case used a ReleaseSafe
compiler, a cold frontend and one frontend worker. The previous
implementation copied effects by value into each binding map snapshot.
Sharing immutable payloads between snapshots gives these medians:

| Branches | Safety before | Safety after | Peak RSS before | Peak RSS after |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 5.4 ms | 2.0 ms | 112 MiB | 111 MiB |
| 128 | 63.7 ms | 16.9 ms | 166 MiB | 114 MiB |
| 512 | 930.0 ms | 211.7 ms | 1,093 MiB | 154 MiB |

A branch still walks the live binding map at the join. The remaining growth
in time warrants a benchmark that isolates revisiting unchanged bindings.

For ordinary summary composition, a separate probe passes one owned String
through a chain of functions with the same forwarding signature, then
submits it to a worker and reads the returned byte. All three binaries ran
successfully. Three cold ReleaseSafe runs with one frontend worker gave:

| Forwarders | Summary evaluations | Summary bytes requested | Safety median | Peak RSS median |
| ---: | ---: | ---: | ---: | ---: |
| 16 | 215 | 29,628,061 | 29.3 ms | 121 MiB |
| 64 | 311 | 48,968,085 | 46.9 ms | 125 MiB |
| 256 | 695 | 126,110,349 | 120.1 ms | 136 MiB |

Each added function accounts for two more summary evaluations and about
403 kB of cumulative requests. The request count measures all allocations
during inference, including scratch storage. The result bounds the cost
observed for a forwarding chain, where each function exposes one relation.
It leaves cycles, branching wrappers and opaque collections unmeasured.

## Extracting a transferable owner from opaque storage

An extraction probe uses `DynamicArray#(String)`, inserts an owned String
with `push_assume_capacity`, and takes it out with `pop` through an ordinary
forwarding function. Allocate the array before sharing the provider so the
array's allocation effects do not obscure the extraction.

| Inserted values | Operation after extraction | Observed result |
| --- | --- | --- |
| One String with a local deallocator | Read its byte and destroy it locally | Compiles and runs |
| One String with a concurrent deallocator | Read its byte while the provider is shared | Rejects because the reference target is not proved independent of shared storage |
| One String with a concurrent deallocator | Transfer to a worker and await the returned owner | Rejects for missing transfer evidence |
| One local and one concurrent String | Transfer the extracted value | Rejects for missing transfer evidence |

The extraction primitive issues fresh cleanup custody and retains external
dependencies from opaque storage. It cannot reconstruct the erased release
capability or the relationship between the extracted address and its
backing. Insertion must establish those guarantees collectively if extraction
is to recover them. The collective guarantee cannot discharge the retained
lifetime and access obligations, and successful extraction must still
transfer cleanup custody for exactly one element.

## Acceptance criterion for storage summaries

A summary describes a relation between entry and exit stores. For every
concrete entry represented at a call site, instantiating the summary must
include every exit the body could produce with those actual arguments.
Check this separately on each published return outcome. This criterion also
applies when several formal paths resolve to one cell.

Consider a helper that writes a replacement through either its first or its
second argument on every normal return. With different actual cells each can
retain its old contents. With the same stable actual cell its old contents
are gone on every return. Recording two optional writes is sound for both
calls, but cannot establish the repair in the second call. Recording two
definite writes is unsound for the first. A sufficient summary for this
example is one unconditional whole-cell replacement with a choice of
destinations. Substitute the evaluated arguments into the choice before
testing whether every alternative covers the observed cell. An uncovered
alternative prevents that proof. If payloads differ by branch, retain their
association with the destination or widen to all possible payloads.

Use this as a differential test for the body visitor and summary consumer.
Compare an inline branch, one helper and a forwarding helper, with equal,
distinct and uncertain actual destinations. Check both the repaired read and
a read that could still observe the old dependency. Re-evaluating a selector
at the next call supplies a new choice unless stability is proved. Loops can
forget the correlation while retaining every potential dependency. This test
justifies preserving a bounded destination choice where a repair needs it.
It does not require retaining arbitrary branch predicates or call histories.

A definite replacement discharges facts specifically about the previous
contents of the covered slot. Ownership disposal still requires its cleanup
transition, and reclaim still requires publication for the exact execution.
Replacing a slot that carries a receipt cannot certify completion.

### Conditional repair at a call boundary

Compile-only probe on the local integration compiler, 22 November 2026.
Start with two slots holding a live reference. Store a temporary reference in
the first slot and let the temporary expire. The repair helper is:

```argi
repair := (.a: $&Slot, .b: $&Slot, .replacement: &Int32, .choose: Bool) -> () {
    if choose { a&.reference = replacement } else { b&.reference = replacement }
}
```

Read the first slot's referent after the following operations, with a live
replacement and a Boolean parameter in the enclosing function:

| Operation | Required | Observed |
| --- | --- | --- |
| Both inline branches assign the replacement to the first slot | Accept | Accept |
| Call `repair` with the first slot twice | Accept | Reject at the read |
| Forward both arguments unchanged to `repair` from another helper, passing the first slot twice | Accept | Reject at the read |
| Call `repair` with distinct slots | Reject | Reject at the read |

The distinct-slot result checks the branch that leaves the expired reference
in place. The same-slot results isolate loss of a repair proof across a call.
All three diagnostics report an ended root. Any implementation that removes
that diagnostic for the same-slot call must retain it for distinct slots.

## Diagnosis

| Mechanism | What it represents | Where coherence can fail |
| --- | --- | --- |
| Place, symbolic pointee, captured route | Different descriptions of storage | Two descriptions may denote one cell. Distinct symbolic names prove no separation. Typed overlap must include union alternatives. |
| Validity root and generation | Lifetime dependency and incarnation | A generation can end while a reference remains stored. A shared lifetime says nothing about physical overlap. |
| Place and symbolic value tables, observed writes | Baseline content and reaching updates | A raw table lookup can bypass a write recorded under another spelling. |
| Opaque storage | Bounds on what a container retains | A bound on retained lifetimes may be sufficient for a validity check and insufficient to locate a mutation. |
| InputPath, InputRoute, ValueEffect | Caller-relative recipes | A route that locates a cell at the point of observation may resolve differently at call entry. A dependency may survive when its write destination cannot be expressed. |
| Execution state and receipts | Outstanding loans and authenticated transitions | Clearing one receipt must leave incompatible outstanding loans in force. |
| Ownership and cleanup | Responsibility plus requirements of eventual destruction | Moving an owner cannot turn a borrowed cleanup provider into owned or globally accessible storage. |

The split between lexical and symbolic representation is useful. The split
between a baseline content read and an alias-aware content read is accidental
at a semantic use site. In the candidate, `reconstructPlaceValue` refreshes
structural descendants while `readReferenceCell` overlays reaching writes.
`loadSummaryPlaceValue` and `readEvaluatedAccess` mediate some reads. Other
consumers look up values while resolving paths or captures. Each consumer must
say whether it observes current contents, an already evaluated snapshot, or
only an address. Bulk substitution of one lookup for another would conflate
these and can undo tested behavior.

The three historical counterexamples concern temporal safety inherited from
0.4: a write reaches an uncovered alternative, an effect stops at a function
boundary, and two evaluations are mistaken for the same observed reference.
0.5 adds a second consequence of stale content: a stale referent can authorize
the wrong region during a loan. Race prevention and memory publication are
additional obligations, with their own native assumptions.

## Concrete state and transitions

### Evidence boundaries and shared operations

The checker already stores separate facts for storage, lifetime, authority,
and cleanup. Its operations do not enforce that separation. For example,
`ValidityDependency` stores a root and retirement mark, but the same root ID
also appears in `owned_roots`, opaque provenance, and execution loans.
`collectDependencyRoots` can therefore feed a lifetime reconstruction even
though it intentionally discards the mark. The native and symbolic domains
also each implement their own aggregate projection and alternative join.

Keep the existing facts and make their operations explicit:

| Question | Evidence consumed | Result of losing precision |
| --- | --- | --- |
| Which storage could this operation touch? | Typed place or symbolic route, with completeness | Retain all known alternatives and an unresolved footprint |
| Is this observation still valid? | Generation and the observation's retirement evidence | Require unconditional liveness when conditional proof is lost |
| Is this execution allowed to access it? | Mode and covered region checked against outstanding loans and shared authority | Keep possible conflicts until a certified completion |
| Who must destroy this value? | Selected owner slot or authenticated custody transition, plus latent cleanup requirements | Retain every possible cleanup obligation |

Give lifetime transport a typed interface over `ValidityDependency` and
confine root-only collection to identity queries such as overlap, retirement,
and retention. Form a bare dependency only at a new observation, or at an
explicit loss of proof with conservative semantics. Apply the same boundary
to opaque storage: its retention record may use identity for retirement
checks, but publishing an observation needs a retained witness or an explicit
loss of proof. Owner membership can justify a custody operation and cannot
repair an independently captured alias.

Opaque capture and extraction now traverse the same structural values and
preserve distinct retirement witnesses even when they name the same root.
Retention projects those witnesses to identities at the destination. Inferred
opaque provenance already has an observation at that node, so collection can
skip the scan of tracked storage and inspect only explicit provenance for
additional generations. A provenance-only generation contributes a bare
dependency, which requires unconditional liveness.

Use the existing structural facts to share projection and collection rules.
Separate combining facts from one value from joining alternative values.
Combine retains obligations from both operands. Join unions obligations and
keeps a positive guarantee only with a proof on every relevant predecessor.
Projection selects an explicit child, a completely covered alternative set,
or an unresolved selection. Each outcome should drive every evidence domain
through the same traversal. Concrete values and summary recipes can retain
their own leaves without duplicating these structural decisions.

#### Summaries and loop convergence

In a summary, distinguish the recipe that selects a value from the evidence
requested from it. Reuse `InputPath`, `InputRoute`, and capture phases to
select an evaluated argument, an entry observation, or checked post-state
contents. Apply the requested access, lifetime, or custody operation to
that selection. Rebase fresh callee identities before substituting caller
evidence. Cache only caller-relative recipes. A summary must never infer
authority or custody solely from a dependency that survived substitution.

The loop header must denote every permitted state at the next test.
Use one abstraction for initial entry and repeated edges. Compute
the body, continue transfers, increment, and next condition from that
header. Accept only when the entry and abstract backedge are included
in the header. Accumulate breaks separately and check the exit against
the header and all break states. A work limit can reject an unproved
loop but cannot establish inclusion.

Represent storage sites and value observations separately. An entry
identity remains exact. A repeated producer gets a bounded key from
its site and the role selected by its checked summary, with a current
instance and a summary of older instances. Reusing a key for a new
current instance demotes the previous one everywhere it can be
observed. This is a simultaneous state operation, including stored
values, projected storage, opaque provenance, pending receipts and
completed outputs. Demotion never updates a historical borrow to the
new instance. A joined current instance can authorize a strong
operation only where every alternative identifies the same role and
carries the required authority. A summary instance supports weak
updates and possible conflicts until stronger evidence is available.

Key embedded symbolic storage by the parent storage role and selector.
Track its parent observation separately. A projection observed through
an ended parent remains historical even if another observation selects
the same field. Lift only the current projected initializedness and
contents into a joined current role, and preserve writes through
possible aliases in the weak store. Use typed wildcard indices and
finite caller-relative projection paths. If traversal loses a finite
path, retain an unresolved footprint and its lifetime and custody
requirements.

Opaque domains keep may-retained dependencies per role and observation.
Emptying a current domain can clear only that instance's contents.
Overlapping historical domains retain the union of their requirements.
Pending receipts remain distinct from observation and ownership
identities. A join preserves possible pending authority restrictions
and takes the common proof of completion. Custody can authorize
destruction only with a definite current owner. Historical alternatives
keep possible cleanup and retention obligations.

Build the representation around ordered, immutable facts and compare
the complete state relation. In particular, identity renaming alone
does not equate a current singleton with a summary of older instances.
Start by assigning bounded roles to embedded symbolic projections and
their opaque contents together. Check transfer inclusion for a refresh
with a retained historical alias, a pending loan, and opaque contents
before enabling the representation for general function bodies.
Reuse the entry-relative site and role keys when substituting summaries,
so a summary does not publish solver-local IDs.

The concrete loop driver requires equality of consecutive headers.
Exhausting its work budget rejects an unsettled header. The strict
Debug loop run passed 33 fixtures and failed 14. The failures include
valid array growth and iterator loops, and negative fixtures that stop
before their intended diagnostic. Use these as precision requirements
for the bounded abstraction above.

At c0a21ec3c an instrumented Debug run with one frontend worker
distinguished two forms of growth. In fixture 259, tracker slots rose
from 38 to 87 across eight transfers while the twelve symbolic rows
and ten lexical places stayed fixed. No symbolic contents or opaque
rows were present at that header. For fixture 183 the eighth header
retained 118 tracker slots, 51 symbolic rows, 25 stored symbolic
values and eight opaque rows. The last edge still added six symbolic
rows, three stored values and an opaque row. Stable embedded backing
reduces generation allocation but does not itself bound observed
storage or its retained contents. Use fixture 259 to measure
observation-only normalization and fixture 183 to measure the
simultaneous storage and observation transfer.

At ea2f7e31e the Debug loop filter passed 40 fixtures and failed
seven. The owner join recovered passing growth and fresh-observation
cases and the expected stale-alias diagnostic. The remaining failures
include both mixed propagation probes, symbolic DynamicArray growth,
lexical escapes and the two text growth controls.

Compare checker
time, peak memory, abstract loop iterations, and retained facts on the same
input while scaling the number of owners, loan receipts, and wrapper calls.
Use the existing stale-alias, opaque-retention, and disjoint-loan controls
alongside growth loops. Add a loop whose observable effect needs more than
eight steps to propagate before replacing the cutoff.

The concrete loop driver evaluates the condition on entry and on each
backedge. Fallthrough and continue feed the increment and then the
condition. Break contributes to the exit without re-evaluating either.
The pending-loan check examines the state after these backedge effects.
Each abstract transfer contributes break states to an exit accumulator.
Its observations stay out of the header and constrain generation-name
reuse while the solver advances. This preserves effects seen on earlier
exits when a later header has widened its observations.

Execution-state equality compares loans, output custody, and retained
access evidence in receipt order. A consumed result can still carry
evidence used to check effects through the receipt. A pending receipt
with no attached output can still accept custody, unlike one whose
output has already been reserved. Completed entries with neither
custody nor evidence are irrelevant to this comparison.
Fixture 417X exercises a condition that observes an old alias after a
continue, even though the resource slot has already been reinitialized.

Input post-state inference uses the same edge order. It joins continue
with fallthrough before executing the increment and the next condition.
Break effects contribute to the exit without producing an observation
on a later iteration. Fixtures 142X and 286 exercise the same aliased
call with repeated execution and with a break, respectively. The summary
still approximates repeated effects from one abstract backedge.

Storage capability summaries share that separation of loop transfers.
Only effects that reach another iteration contribute to repetition
bounds. Continue paths run the increment before counts widen. A
capability consumed exclusively on a break contributes to the loop exit
with its finite count, as fixture 419 verifies.

The capability transfer now replays calls first evaluated by the loop
condition after the backedge updates its arguments. Call deduplication
still applies within each evaluation. In fixture 422X the entry test
uses a local allocation, while the body retargets the argument to a
caller-owned acquisition. The repeated test must publish the effect
on that caller input.

Fixture 423X delays this retargeting by another iteration. Capability
inference now joins the entry with the backedge until bindings, address
alternatives, counts, and conflicts stabilize. Counts saturate at two.
Break and return states accumulate separately and do not contribute to
repetition. The work limit rejects an unsettled capability summary
instead of publishing a partial transfer.

A concrete probe uses two lexical resources and twelve reference slots
initialized to the first resource. Each iteration copies the references
from high indices to low indices in assignment order (slot 11 receives
slot 10 first) and then assigns a reference to the second resource to slot
0. After twelve iterations, destroying the second resource and
dereferencing slot 11 is accepted by the current checker. A four-step
version is rejected at the final dereference. A twelve-step control that
only assigns references to the first resource compiles. The long probe
uses fixed identities with no acquisitions or allocation in the loop, so
it isolates propagation depth from generation widening.

The positive scaling control retains both resources and reads the tail.
With the eight-iteration cutoff, medians of three ReleaseSafe builds
with one frontend worker and the frontend cache disabled were 1.29,
1.54, 2.23, and 7.88 ms in GlobalSafety for 4, 12, 32, and 128 slots.
These timings are a baseline for the incomplete solver. Future
comparisons must record the number of abstract iterations alongside time.

A diagnostic experiment raised the limit to 256 and rejected any loop
without structural equality at that limit. The loop suite returned 27
passes and 11 failures, including positive iterator, ownership, and text
cases. A second run traced three representative cases with a 24-step
limit. The long reference-chain probe stabilized at iteration 12
(zero-based) and then reported the stale dereference. By contrast:

| Fixture | Tracked roots at the ninth transition | Places before and after | Continued growth |
| --- | ---: | ---: | --- |
| 12 iterator loops | 28 to 30 | 8 to 8 | Two roots per transition |
| 261 fresh alias | 86 to 93 | 11 to 11 | Seven roots per transition and a reused owner alternates between live and dead |
| 268X local escape through continue | 12 to 13 | 4 to 4 | One root per transition |

The convergence comparison needs to quotient generation names while
preserving their relationships to live observations and obligations.
The iterator and local-escape cases provide controls for historical
generations. The fresh-alias case additionally requires retaining the
relationship between current ownership and its valid observations
across the backedge. Re-run these cases before testing a larger budget
or applying the resulting solver to summary state.

The loop root inventory now uses one traversal to find the retained
prefix of the tracker. It includes guarded snapshots, retained execution
outputs, pending loans, opaque records, and canonical roots in the loop
context. Ended lexical classifications follow their referenced roots.
The same traversal supports point queries when deciding whether an
existing root can be reused. Trimming discards an unreferenced suffix
without reusing its identities or merging any observations.

Exact loop state equality includes retirement marks on all present
roots. A non-owning root can carry a conditional validity witness just
as an owned root can. An exact comparison therefore cannot use ownership
as a proxy for observation validity. When a proven unretained symbolic
identity is reused as a canonical name, it receives the current
generation's metadata. A root substitution leaves marked observations
attached to their original retirement evidence.

The concrete driver allows propagation to continue past eight
transitions when the loop has allocated no validity, symbolic, storage
capability, or execution identity. The entry place count supplies a
work budget, while exact state equality provides the convergence check.
Exhausting that budget reports non-convergence. This closes the
twelve-slot stale-reference case (fixture 418X). Loops that mint
identities within the original budget still use the prior approximation
and need a sound generalization of generation widening.

A repeated DynamicArray push through a mutable input exposed another
constraint on symbolic generation reuse. In the reduced bridge trace,
the backing root 0 remains live. The push summary ends observation 1
and renews the argument to 23. Joining with loop entry issues observation
28, and the next join issues 47. Widening 47 back to 28 also makes
the projected-storage cache find children interned under the previous
incarnation of 28. Their uncertain initializedness prevents the next
possible replacement from renewing its argument. The backedge then has
an ended observation 28, and the join retains both stale alternatives
instead of creating a current generation.

Keep generations that have named projections out of this reuse path.
Reusing those identities efficiently requires transporting the current
projected facts and separating them from historical child observations.
The existing generation budget still bounds this case. Collection
fixture 183 runs both growth and reserved-capacity loops. Fixture 184X
requires rejection at the historical view read after the loop.

The [mixed-generation propagation fixture](../tests/feature_tests/ownership/420X_loop_push_propagates_retired_reference/main.rg)
extends fixture 418X with an independent DynamicArray push on the backedge.
At 529374bc0 the probe compiles even though the twelfth slot can hold
the retired reference. The reserve of twelve elements rules out runtime
allocation as the cause. Abstract push still creates a new observation,
triggering the eight-transition cutoff and stopping propagation of the
unrelated reference chain. The original 418X still rejects the final
read. Reading the fourth slot in the mixed probe still yields the
expected diagnostic. Keeping the twelfth-slot read and assigning only
the live reference to the first slot compiles. A generation budget must
never terminate propagation of a separate changing store fact.

The former generation cutoff waited for the lexical slots' dependencies on
entry roots to stabilize. Fixture 420X requires the diagnostic at the
twelfth-slot read. The check compares entry root identity and
whether each witness remains valid in its own predecessor. The raw
retirement mark can change even when a renewed observation remains
valid, as in the UTF-8 copy-after-continue fixture. This gate addresses
the demonstrated propagation loss. Changes confined to new roots,
symbolic stores or opaque domains still need a checked widening.

Fixture 421X replaces the old owner on each iteration before taking
its address. Its relevant observation is born inside the loop. The
cutoff also checked concrete reference targets and sets of possible
mutation destinations in lexical slots. These identities stay comparable
as generations change. The fixture requires rejection at the final
dereference. A change of observation through the same destination still
requires a checked widening of the generation relation.

In a Debug experiment, requiring exact equality at the existing work
budget rejected both the valid growth control and the mixed probe for
non-convergence. In each control every backedge added 19 tracker slots,
six symbolic pointee rows, three stored symbolic values after the first
join, and one opaque domain. The lexical place count stayed fixed and
the reference-write table stayed empty. The mixed probe still added
the same rows on its twentieth transition. Trimming only the root array
cannot make these states converge. The widening has to cover symbolic
projections, their contents, and the opaque domain together, while
checking propagation of the unaffected lexical slots independently.
The straight-line control compiled with the same diagnostic build.

The ReleaseSafe geometry kernel at 529374bc0 compiled and ran with
one frontend worker and the frontend cache disabled. The build took
2m28s and reached 2,185,996 KiB peak RSS. The earlier ReleaseSafe
reference stopped in Safety at the bridge diagnostic, so its peak
does not measure the cost of reaching code generation.

A later ReleaseSafe baseline at `81ba9f904`, with a local pending-loan
backedge check, used one frontend worker, disabled the frontend cache
and put the compiler bundle and temporary files on disk. Building the
compiler took 125.52 seconds and peaked at 2,919,484 KiB RSS. The small
`dynamic_array_growth` fixture stopped in Safety after 0.19 seconds at
110,624 KiB. The geometry kernel stopped in Safety after 61.18 seconds
at 946,752 KiB. It reported non-convergence in `topology/bridge.rg:224`
and other loops. These are failure-path measurements, with no codegen
or kernel execution.

Three alternating Debug builds per revision, with one frontend worker
and the frontend cache disabled, measured the fixed-identity controls:

| Slots | Old GlobalSafety median, ms | New GlobalSafety median, ms |
| ---: | ---: | ---: |
| 4 | 6.76 | 6.82 |
| 12 | 7.56 | 7.81 |
| 32 | 10.60 | 15.97 |
| 128 | 31.50 | 252.15 |

At 128 slots the checker cloned state 136 times. Whole-state rescans
are expensive when information advances one slot per iteration. This
control measures the cost of removing the propagation cutoff and
provides a baseline for dependency-directed updates.

Joins and equality checks now use the existing entry order to match
storage in constant time when both predecessors retained that order.
When entries have diverged, matching falls back to the full place
identity, including projections. Ownership widening skips exact pairs
with no owner roots. Three alternating Debug builds of the same
128-slot control measured a GlobalSafety median of 275.35 ms before
and 215.06 ms after this change. The loop still evaluates each
iteration needed for convergence.

Model a cell by physical allocation and extent, with a separate incarnation
and initialization state. A reference value carries an access path and
observed lifetime dependencies. The concrete store can retain an old
reference after its incarnation ends. Dereferencing it requires a live
incarnation, initialized representation, physical containment, and authority.
Copying its bits neither reads the referent nor grants authority. Escaping a
borrow and invoking cleanup remain subject to their own obligations.

Track responsibility once per owned resource. Its cleanup is an operation
with a footprint, execution requirements, and dependencies. Model ordinary
authority as grants in custody of an execution or protocol, restricted by
outstanding loans. A read loan leaves compatible readers, a write loan
suspends incompatible access. Reclaim removes exactly the loan whose
completion is certified. Submission failure may restore custody only if
there was no admission that could permit access. Otherwise cleanup must
establish completion and publication. Owner transfer changes responsibility
and the required grants permanently. It does not reclaim the owner at join.

Protection deposits authority in protocol custody. An acquisition lets one
execution use that authority through an acquisition-scoped observation.
Release ends that observation and returns custody, subject to any derived
loans. Reacquisition cannot validate refs from an earlier acquisition.
A preexisting alias cannot use protected storage outside a valid acquisition.
Native synchronization must establish publication on handoff. These are
semantic transitions to validate before choosing additional checker data.

## Abstract storage interface

Use one meaning of load, store, and forget across typed Places, symbolic
cells, and opaque domains.

- Load a value from all possible current cells and include all reaching
  writes. Where contents are hidden, return only a conservative interface
  bound. An evaluated snapshot retains the facts of its evaluation.
- Store strongly only with a definite write to the same stable observation
  and enough coverage to replace the relevant extent. Store weakly to every
  represented candidate otherwise. With incomplete coverage, retain the
  unresolved effect as well. Repair of one candidate cannot erase it.
- Forget precise identity by widening destinations and weakening overwrite
  proofs. Retain retained lifetimes, cleanup, and execution obligations.
  Never use an unknown destination as an empty footprint.
- A repeated producer may create a fresh observation. Widen former
  incarnations into weak summaries at iteration boundaries. A copy of an
  evaluated reference can retain its observation while the underlying
  storage generation is live. The finite domain tracks bounded current
  observations and widened effects, with no unbounded event history.

The abstraction obligation is successor inclusion: for every concrete state
represented at entry, every concrete successor must be represented after the
abstract transition. Two candidate lists with different completeness can
carry the same dependencies. The failed experiment filtering generic source
paths caused lost FFI and execution obligations, so completeness must be
consumed by an explicit destination query independently of dependency
substitution.

### Loop header domain

#### Replacement architecture

The checker and summary evaluator need a common finite state algebra.
Build the key universe from the specialized function before solving its
control flow. Number entry reference leaves, lexical slots, effect sites,
and typed selectors from the graph and the summaries it calls. Assign an
embedded field to its base slot and selector. A dereference or opaque
lookup follows targets in the value stored at a slot. It cannot append a
new identity to a path constructed during iteration. Keep explicit
embedded paths from the completed layout. For indexed or unresolved
storage, use an overlapping region of the containing type with weak
updates. The set of regions is fixed before the first transfer.

For each production site and output role, preallocate a current
singleton and a historical partition. Reexecuting the transfer shifts
every reference to the previous singleton to the historical partition,
then initializes the singleton. Perform this once as part of abstract
allocation. The shift must transport target sets, observations, opaque
contents and owner relations together. An outstanding loan or acquisition
receipt must retain a possible obligation after the shift. A historical
partition can contain several live or ended instances. Its membership
never proves validity, unique access or the right to destroy a specific
instance.

Repeated production must support containers holding several live owners
from one site. In `array.push(String("hello"))` inside a loop, the older
strings still belong to the array. Keep this custody even when the
producer's history cannot authenticate an old reference. A fresh
checked selection such as `array[0]` derives a new observation from the
current borrow of the container, the initialized-element guarantee of
its checked operation, and the extent and authority of the selection.
It does not recover a validity witness from the producer's history.
Name the observation by its selection site and relate it to the
container observation that authenticated it. Invalidating the container
generation or the selected storage invalidates that witness. Distinct
unknown indices can alias.

A consuming selection additionally needs a checked extraction contract.
It must establish initializedness and remove exactly the selected
element's custody, with a fresh owner for the output. Its effect on a
historical may-set is weak unless the operation covers all instances.
The drop operation for the entire container may discharge all custody
covered by its verified traversal. These rules require no identity for
each loop execution. Validate fresh access, extraction, and full
cleanup of a container holding several historical owners, alongside a
saved view invalidated by a later reallocation.

The instrumented `bridge-grow` run separates the backing field update
from the receiver update. The summary marks both post-states as possible
writes that end previous roots and refresh storage. The whole receiver
post-value names one new backing owner per visit. The post-value for its
embedded allocation field progressively retains the previous backing
alternatives as well. In that run the first backing root was 14, followed
by 29 and 42. All three eventually appeared as possibly alive. The
backedge join retained separate symbolic projections and opaque rows for
successive incarnations, even though the number of lexical places stayed
at five. Thus the receiver and its field need a shared current backing
partition across the join. A saved view needs to keep the observation of
the incarnation it originally saw.

The `array_owned_strings_loop_saved` and
`array_owned_strings_loop_refreshed` reproducers use the same insertion
loop and start with an initialized element. The only semantic difference
is whether they select element zero before or after the loop. The saved
reference must be rejected as stale after growth. The fresh reference
must read the original live string and allow complete cleanup. Both
currently stop at the loop convergence diagnostic, which does not
satisfy either check. The straight-line stale reproducers still test the
independent lifetime diagnostic.

Use a product of finite components over those keys. Value slots contain
possible targets, validity dependencies and owner associations. Authority
records possible outstanding restrictions and definite grants separately.
Opaque rows contain possible hidden dependencies, and a definite
emptying operation changes only a uniquely selected current row.
Consumption and initialization use finite state sets. Choices carry
definite refinements in the state with bounded tags from the graph.
A join unions possible facts and intersects definite facts. Coverage is
the resulting product order. Neither the representation nor the order
depends on a counter for execution visits.

Use the same transfer interface for checker operations and application
of summaries. Summaries refer to entry locations and production roles.
Instantiate those roles into the caller's preallocated keys, composing
read/write and normal-return effects without copying callee identities.
For the first implementation, retain one conservative outcome wherever
a conditional effect cannot be represented soundly by the graph's
finite refinements. Keep rejected cases diagnostic, and measure where
that loss of precision matters before introducing a relational refinement.

Replace the loop driver as a unit once the new state can express the
growth controls. Iterate an ascending worklist over basic blocks and
check that each successor fact set is included in its destination.
Exits accumulate facts in the same lattice. Inference and validation
must use that same semantics for backedges. Test allocation aging and
summary substitution against finite concrete traces with simultaneous
owners, live current views, stale views, guarded empties and pending
loans. Verify monotonicity of each transfer over small enumerated
states before claiming termination for whole functions.

Use the reduced growth, pre-reserved growth and straight-line controls
for DynamicArray, and a String append loop with a stale-view companion.
Record abstract key count, strict header increases, transfer visits,
GlobalSafety time and peak RSS. Run the geometry kernel only after the
small programs accept or reject as specified. Compare repeated visits
to one allocation site with extra static sites to distinguish growth
in the program from growth introduced by the solver.

#### Measurements and constraints from the existing checker

At `d17330421`, the serial Debug internal run passed 1,704 tests
with one skip. The runner used 230 MiB peak RSS and took about three
minutes. The eight reduced programs were then built with one frontend
worker and a disabled frontend cache. Both straight-line programs ran
successfully and both saved-view controls rejected the stale access.
The two DynamicArray loops, the String append loop and the array of
owned strings still exhausted the production loop budget.

The owned-string controls use the same `make_text` producer and push
path. The straight-line control forces growth from capacity one, selects
the first element afterward, checks its byte, and verifies that destroying
the array releases all allocator-owned storage. The stale control selects
the first element before growth and fails at the later byte read with the
ended-root diagnostic. With the same producer in `array_owned_strings`,
the compiler fails at the loop header with nonconvergence. All three
were checked with the installed Debug compiler, one frontend worker and
the frontend cache disabled.

At `d9c5c63cd`, the owned-string controls isolate the remaining
failure. `array_owned_strings_straight` inserts two independently
allocated strings, reads the first and confirms that whole-array cleanup
releases the allocations. It builds and runs with one frontend worker.
`array_owned_strings_stale` rejects the saved element reference after
the backing changes. `array_owned_strings` still fails at the backedge
before the first element selection is reached.

The reduced DynamicArray controls also live under `plan/safety_repros`.
At `b056072a0`, `dynamic_array_growth` and `dynamic_array_reserved`
both report nonconvergence in the helper's loop. They differ only in
the caller's initial capacity. `dynamic_array_straight` builds and
runs, and `dynamic_array_stale` rejects dereferencing an element
reference after a forced increase in capacity.

The reduced String controls live under `plan/safety_repros`. Build each
directory with a Debug compiler, `--frontend-jobs 1 --no-cache`, and a
disk-backed temporary directory. At `b13c81a45`, `string_straight` builds
and its executable returns successfully. `string_growth` rejects the
loop with a nonconvergence diagnostic. `string_stale` rejects reading
the saved view after actual growth with the ended-root diagnostic.
A single baseline run measured 1.11 s and 158 MiB peak RSS for the
complete straight build, 0.92 s and 149 MiB for the growth rejection,
and 0.90 s and 146 MiB for the stale rejection. The failed builds stop
before code generation, so compare safety phase time separately when
the growth control begins to compile.

Use a bounded recency abstraction for each abstract storage or producer
partition. Keep entry-relative identities rigid. Name a projection by
its base partition and typed path, with an unresolved suffix once the
statically distinguished path ends. Partition fresh production by the
operation or summary output role and its abstract destination. Repeated
traversal and recursive summary substitution must reuse these partitions.
Overlapping partitions denote possible aliases, including distinct
entry-relative paths and overlapping union alternatives.

Each partition can distinguish a current singleton from a summary of
prior or non-singleton instances. Producing a new singleton ages the
previous singleton into the summary in one simultaneous substitution.
Apply that substitution to reference payloads, reaching writes,
projection keys, hidden contents, owner associations, choice evidence,
authority grants and execution receipts. A location whose base was aged
also loses its strong-update proof. A previously invalid observation
remains invalid after aging. An observation of a potentially live older
instance carries possible liveness and possible authority separately.
Neither possibility suffices to authorize a use.

The summary component represents multiplicity. Joining two cleanup
obligations into the same partition must retain the possibility of
multiple owners. A store, release, completion or cleanup may remove an
obligation from the summary component only with proof that it applies to
every represented instance. Otherwise the operation retains the possible
outstanding obligations. Opaque contents use the same representation for
contained observations and owner associations. Unknown traversal loses
precision in the target and retains possible hidden effects.

The tracker distinguishes singleton roots from roots representing
multiple instances. A history root cannot establish a current
observation, be revived by an outcome, or establish a transferred
owner. Retiring one member preserves possible liveness of the others
and does not advance a history-specific retirement counter. The
expired lexical observation summary already uses this representation.
Fresh summary roots carry an interned producer keyed by the call site
and the summary's fresh effect source. Repeated evaluations establish
distinct root identities carrying the same producer. A checked custody
transfer preserves that producer when it reissues the root. The loop
header currently uses the partition for expired resource observations
whose roots have no other retained obligations.

At loop headers, an embedded reference write whose parent generation
has ended can move to the history of its stable backing. This requires
the old observation to be unreachable from values, opaque storage,
loans, entry and exits. The history retains all reaching payloads and
discards exact overwrite proofs about the aged observation. Other
symbolic cells can still alias the write. The history key cannot be
used as a current storage observation.

In the reduced bridge trace, the destination's symbolic identity 0
keeps backing 0 while the first two joined observations are 26 and 39.
The second transition creates six more projected identities and an
opaque row. The field-zero projections keep backing 10. Before
generation-checked inheritance, the old opaque row for projection 7
also picks up owner 29 from the joined aggregate, even though it was
recorded under observation 23. The row now retains owners seen under
its own observation in either predecessor, along with its recorded
associations. The growing set of possible owners in the current
aggregate still needs a multiplicity abstraction.

A subsequent instrumented Debug build at `6aef84f2d` confirmed that the
first transfer adds six materialized symbolic rows and each later transfer
adds four. Each adds one opaque row. The newly added opaque rows have
neither hidden dependencies nor a guard. Their owner sets grow from one
to eight members over eight transfers. Row presence still affects
provenance lookup, so an empty hidden-dependency set cannot justify
dropping the row.

At `c4adb8aed`, the retired parent observations in the same trace are
`maybe_alive`, with no retained witness in the header, entry or exits.
They all map to one opaque partition. After folding, the header holds
one opaque row on each of the eight transfers. The root table still
grows from 25 to 102 entries and explicit symbolic values grow from
four to 25. Opaque-row count alone no longer explains nonconvergence.
The symbolic values and possible owners still need a representation
that covers retained instances without requiring an identity per turn.

At `81fc63258`, the instrumented growth helper has exactly one
producer key before and throughout all eight transfers. Every materialized
owner belongs to that key. The number of owner roots still rises from
one to eight, and the counts of total root slots, symbolic values and
opaque rows match the earlier trace. The producer inventory is therefore
already sufficient to name the replacement owners in this case. The
remaining growth happens when instantiating the producer and storing
its effects under per-observation identities. A finite transfer must
write both the new owner's custody and the aged owners' obligations
under the preassigned keys before the backedge join.

A Debug trace at `c26845b4d` measured the failing outer loop over eight
transfers in each reduced program, with one frontend worker and the
frontend cache disabled. No late producer key was registered in these
runs. The producer and projection key counts already stabilize on the
first measured transfer.

| Loop | Producer keys | Projection keys | Root slots | Symbolic values | Opaque rows |
| --- | ---: | ---: | ---: | ---: | ---: |
| DynamicArray growth | 1 | 13 | 24 → 94 | 4 → 25 | 1 |
| String growth | 1 | 13 | 22 → 78 | 4 → 25 | 0 |
| Array of owned strings | 3 | 1 | 32 → 106 | 0 | 1 |

Root slots count allocated tracker entries, including tombstones.
The owned-string example reproduces unbounded iteration-dependent
allocation with no explicit symbolic values. It therefore exercises
producer aging independently of the symbolic-value table that grows
in the two reference-parameter examples. A transfer that addresses
only that table cannot recover all three controls.

The abstraction therefore needs two keys for projected opaque storage.
Use a stable domain key for possible aliasing and provenance recovery.
Use a current observation key for exact lookup, retirement and guarded
emptying. A historical observation can contribute a possible target via
the domain key. It cannot authorize a strong update to the current
observation. Keep historical owner associations and hidden dependencies
with their historical domain partition. If an owner can also occur in
the current value, represent that overlap as a may-relation. A definite
emptying operation can remove the current row's obligations. It can
remove obligations from the historical row only if it covers every
represented instance.

Test the transfer with two retained observations of one domain before
testing the complete loop driver. Empty the current observation while a
hidden dependency remains in an older observation. Then check that
provenance recovery still finds the possible domain, the earlier
observation cannot update the current row strongly, and ending the
earlier dependency still diagnoses an escape. Run the same trace with an
initially empty row to verify that domain membership survives aging
independently of hidden contents.

The push summary publishes both a field-zero post-value and an
aggregate post-value with possible initialization, root retirement,
and generation refresh. The aggregate recipe produces a new owner.
The field recipe includes prior owners as alternatives. A weak update
must preserve owners from the path that keeps the old allocation.
Definite replacements of exact symbolic storage retire the previous
value's owner roots before storing the new value. They leave the
physical backing and the old value's borrowed dependencies separate.

Compute loop headers by joining entry with the abstract backedge.
Compare complete states in the same partition namespace, including
storage contents and deferred effects. Accept when the backedge is
included in the header. Accumulate breaks and condition-false exits in
the same namespace while preserving their own facts. Maintain may sets
by union and definite evidence by intersection. With finite partitions,
bounded instance multiplicity and finite evidence components, a
monotone header sequence can grow only finitely often. A worklist over
changed partitions can avoid replay where transfer dependencies are
available.

Choice refinements are definite evidence. A covering header may omit
an incoming refinement, but every refinement it claims must also hold
in the incoming state. Opaque rows with the same domain identity and outcome guard compare
hidden dependencies and possible owner associations by set inclusion. Transferred-domain lookup uses those dependencies to
collect possible writes without selecting a single destination.

Before replacing the current driver, test the abstraction with a fresh
generation observed before replacement, two simultaneously live owners
from one producer, and an old projection retained through an opaque
domain. Check the aging substitution against bounded concrete traces.
Then verify inclusion for the full backedge, including fresh symbolic
writes and suspended authority. Run the dynamic array growth and
reserved-capacity controls alongside stale-view, lexical-escape and
mixed-generation rejection cases.

## Function boundary

Publish entry requirements, may-access footprint, and a conservative
normal-return transform with separate error outcomes where relevant. The
footprint includes accesses authorized internally. A body proves those
accesses using authority established at the point of operation. A caller
supplies only the required external authority. An implementation of an
abstract contract accepts its public preconditions, stays within its
footprint, and establishes its public postconditions.

For temporal effects, retain only the state transitions needed by an interface.
For a completion followed by an access, the relevant fact is that every
conflicting access is dominated by authenticated completion of the matching
receipt. For a guarded write, the evidence is that accesses occur during
the corresponding acquisition and release closes it. A flat may-effect
summary suffices for current entry-authorized calls. It cannot express
these facts, so keep the conservative rejection until a verified transform
can publish them. Avoid replaying arbitrary traces.

A regional result binds an abstract role to an evaluated instance. To use
an entry-relative route after an intermediate write, prove stability of
the reads that locate that route. A helper may return multiple covered
routes. Substitute each route independently and retain unresolved effects
where substitution cannot establish coverage. For erased heterogeneous
storage, first use guarantees common to all alternatives. If those do not
suffice, a stronger checked interface or a later explicit dynamic proof
can recover precision. No per-call virtual capability lookup is required.

## Tradeoffs and acceptance gates

| Simplification | Complexity removed | Precision cost and control |
| --- | --- | --- |
| Alias-coherent load/store/forget | Parallel interpretations of current contents | Weak updates can retain expired alternatives. Cases 232 and 233 require preserving proven disjointness and same-observation replacement. |
| Interface bounds across erasure | Reconstructing concrete providers and element histories | A heterogeneous lookup cannot always identify one provider. Case 121 needs a shared guarantee and proved independence, while 143 checks recovery through the matching receipt. |
| Derived authority from custody and loans | Mutable bookkeeping of equivalent available permissions | Custody and derived-loan ancestry still need identity. Overapproximated overlap can reject disjoint partitions. Case 177 requires a real backing bound. |
| Compact state transforms | Full effect traces and repeated callee analysis | Some finish-and-write helpers remain conservative. Preserve order only where it changes the safety proof. |
| Widen old observations | Unbounded identities per call and loop | A repair of a newly evaluated pointer cannot kill an old write. Cases 234 and 237 require repair through a stable observation before use or reevaluation. |

For a String, prove access to its bytes separately from the latent virtual
deallocation operation. A live provider with exclusive handoff, synchronized
release, or certified delegated cleanup can justify different transitions
under the same rules. An executor outside core needs a documented audited
protocol for ingress, single admission, rollback before admission, and
completion with publication. A mutex needs the same custody rules plus
acquisition-scoped exclusion. Core privacy controls who can invoke trusted
operations. It is not evidence that their physical or publication contracts
hold.

## Migration and falsification

1. Make reads of reference-bearing cells go through one content query. Start
   with summary substitution, using the observed store as a reaching-write
   domain. Keep address-only and snapshot consumers explicit. Check aliases,
   weak writes, aggregate leaves, and expired-but-unused references.
2. Publish residual writes and complete destination evidence through the same
   caller-relative interface. Cases 229/231 with stronger regional contracts
   test capture stability and helper forwarding. Case 288 is an entry-capture
   control. Case 289X must still reject a provider that can target global
   storage. If a public contract admits an unbounded target, the compiler
   must keep the residual rather than inspect the erased provider.
3. Use the same typed load for known array candidate contents and view spans
   after a verified range proof. Case 115 checks ergonomics. Cases 285X,
   301X, 305X and 306X test escaping dependencies and raw offsets. Backing
   identity is too weak for typed element coverage, particularly across rows.
4. Only after those boundaries compose, validate move-and-cleanup and
   acquire-and-release as state transforms. Exercise partial launch, wrong
   and duplicate completion, multiple readers, stale guards after
   reacquisition, derived loans, and cleanup with an incompatible provider.
5. Remove per-consumer content overlays only after their behavior is supplied
   by the common query. Remove duplicate permission bookkeeping only after
   custody and pending obligations reproduce every authorization decision.

The bounded Zig observed-store oracle checks that joined branches and later
updates cover concrete outcomes under alias valuations. The Python resource
model independently exercises loans, owner cleanup, and protection. Neither
proves the compiler's abstraction. The missing bridge is a refinement
argument for each production load/store and summary substitution, backed by
paired compiler fixtures. If that argument requires treating syntactically
repeated calls as one reference or inventing a library-specific permission,
the representation must change before the feature is extended.

## Baseline comparison

The isolated `fe902869e` ReleaseSafe runner passed all seven named
concurrency acceptance fixtures (121, 143, 177, 232, 233, 234, 237).
The integrated compiler also built and ran all seven. Compile-only copies
of the incomplete target, caller read, and repeated observation
reductions all built on the published baseline. The integrated compiler
rejected the first and third for an ended dependency and the caller-read
case for a borrow escaping into caller storage. No reduction executable
was run. The integrated observed-store selection passed 12 unit tests.
The resource model passed its bounded exploration, including 4,951 states
and 7,472 accepted combined steps at depth four.

### Summary content query migration

The integrated checker now routes ordinary result contents and opaque
dependency collection through the same input-place loader. Its coordinate
convention starts at the immediate referent, unlike a general path over an
evaluated argument. Both concrete and symbolic storage reconstruct their
structural contents before applying the typed reaching-write query also
used by ordinary reads. Address and snapshot consumers remain separate.

The concrete and opaque increment passed 155 ReleaseSafe program checks,
including the seven acceptance fixtures and 240X through 242X. Internal
regressions check that an aggregate load retains both the prior reference
and a possibly written reference, and that a symbolic slot contributes its
stored dependency to an opaque summary without contributing the slot's own
backing lifetime. The symbolic aggregate migration also passed the focused
79-test internal summary run. It requires a separate program validation.

The symbolic aggregate change passed the same 155 program checks. The
next run included implicit referent loading, captured-region execution
retention, and all concurrency and opaque checks plus the stale FFI
capability cases. It passed 441 checks with no skips. Only 229 and 231
failed, with their existing unresolved-destination diagnostics. This
establishes the tested load migration independently of the remaining
destination-publication problem. It does not test collection case 115.

### What distinguishes the two repair fixtures

Compile-only controls for 229 and 231 isolate destination lifetime from
the repair of the original slot. Keeping the whole helper unchanged and
moving only its replacement referent to static storage allows both builds.
Keeping the lexical replacement and changing the getter to return a global
slot rejects both builds. This second implementation satisfies the same
published lifetime contract as the original getter (see also 258X).
Repairing the original slot cannot undo a store to a different slot.

A modular caller with only that contract has to account for both
implementations. Accepting the original lexical replacements therefore
requires some additional verified restriction on the destination, or
evidence retained at construction that the caller can instantiate across
the helper. A better local strong update alone cannot distinguish these
programs. The existing fixture expectations remain acceptance targets for
that additional precision.

### Acquired destinations and local reference escape

Execution fixture 255 supplies a useful control independent of view sorting.
Starting with its typed two-element allocation, writing the borrowed record
only to the indexed first slot is already rejected. Removing that store
allows compilation. Writing only to the offset second slot fails with the
same escape diagnostic. Moving both borrowed integers to global storage
allows the original two writes to compile. These are compile-only controls.

This separates two proof obligations. At slot establishment the runtime
checks the address range and, for an explicit index, the expected address.
The checker should be able to associate that destination with the allocation
whose contents retain the stored dependencies. A write must constrain any
later move, return or transfer of the owner. A local binding for the owner
is insufficient if it subsequently escapes. For a borrowed backing, those
obligations must instead follow the actual destination storage. The anchor
supplies a lifetime bound and cannot identify either destination.

Only the second store additionally needs proof that a typed offset stays
inside the original extent. A raw offset into an adjacent allocation cannot
inherit the first slot's destination. Collection case 115 needs the same
range check but starts from a lexical array with an already known identity.
Test the first-slot case independently before adding offset precision.

### Program suite baseline after the summary join changes

On Linux, ReleaseSafe program validation at `975be6641` passed 226 shared
cases, skipped 10 and failed the geometry kernel with an ended-root
diagnostic in `_extrusion_buffers`. The build step gates all 16 fixture
workers on the shared run, so the workers were invoked separately with
the same installed bundle and runner. They passed 2,521 cases, skipped one
and failed 28 with zero leaks. The failed fixture identities match the
earlier `0d485` run, which passed 2,512 worker cases.

### Commit-time authority across an ordinary call

Fixture 448 checks that direct, indirect, field and array assignments can
complete a pending loan while evaluating the right-hand side. Fixture
447X checks the reverse transition, where evaluation creates an overlapping
loan before the store. Fixture 449X checks a separate dimension: the same
evaluation can retire the captured destination without leaving any pending
execution.

A compile-only control at `a1911ffb6` extracts the safe indirect assignment
into a helper taking the destination and the future. The caller rejects
the helper with the same overlap diagnostic as a control that stores
before completing the future. The access summary is checked against entry
authority, while completion is published only at return. To distinguish
the two controls, an access requirement must record which completions
dominate that access on every path. The corresponding receipt identities
must come from evaluated arguments. A completion on one alternative, or
after an access, cannot discharge its requirement.

### Opaque obligations at loop joins

The loop audit established that a pending loan cannot follow an ownership
generation substitution through the value alone. Opaque storage presents
the same problem when it retains the original generation independently.
The conservative guard at `5054f085f` also rejects three serial fixtures
that compile at its parent `912e9511b`: word count, CSV decoding and URI
parsing. In all three the rejected access depends on a growable buffer
after a loop. A control on later code restricting the owner-root check to
domains with nonempty hidden dependencies still rejects word count.

The repair must preserve a retirement obligation for each reachable
alternative. Retention in a domain owned by the same current value may
follow the value only when each incoming state establishes that
relationship. An external or historical domain must retain its original
generation. The fixture contrast prevents treating the opaque store as
always external or assuming that merged owner roots prove that it is
internal.

Tracing word count at `5054f085f` identifies a domain under the buffer
binding whose hidden dependency set is empty and whose owner identities
contain both incoming backing roots. Those identities alone trigger the
first rejection of widening. At the current revision, allowing empty
memberships to pass the widening guard and remapping the memberships
under the owner still leaves the ended-root diagnostic. The change that
first exposes the regression and the conditions needed to repair it on
the current checker are therefore distinct. Preserve the controls for
historical aliases and pending receipts when investigating the remaining
canonical-root reuse check.

After bypassing the empty-domain guard in a diagnostic build, the
canonical-root guard triggers. The only place retaining that root in
word count is the buffer value itself. The entry has one owned root and
does not observe the canonical root. The backedge has two possible
owned roots and still observes the canonical root, whose state is
`maybe_alive`. Ownership membership cannot distinguish a live observation
from a stale one at that point. The proof has to survive the join that
produced the backedge value.

On Linux the `a1911ffb6` program run recorded 223 passed, 10 skipped and
four failed serial fixtures. In a separate invocation of the same
runner, the 16 groups recorded 2,520 passed, one skipped and 36 failed.
Relative to `1891bfddd`, authenticated dynamic acquisition recovered
and eight worker fixtures began failing. The eight are collection
fixtures 150 and 166, I/O fixtures 39 through 41, system fixtures 86 and
88, and text fixture 76. This comparison identifies the changed failure
set without attributing every failure to a single change.

### Owned transfer compiler cost after the reference projection changes

Five alternating cold builds per revision on Linux compare `1891bfddd`
with `531d20a63`. Both compilers are Debug Zig builds. Both use one frontend
worker, disable the frontend cache and emit LLVM IR. Wall time, peak RSS
and the GlobalSafety phase are medians. Executable code size is the ELF
`.text` section.

| Fixture | Wall time, s | Peak RSS, MiB | GlobalSafety, ms | LLVM functions | Code bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| 431 Allocation | 1.81 → 1.83 | 141.02 → 141.38 | 90.586 → 91.947 | 166 → 166 | 165263 → 165263 |
| 433 String | 3.07 → 3.04 | 149.72 → 149.32 | 205.572 → 204.075 | 256 → 256 | 286751 → 286751 |

Generic instantiation calls and reuse counts also agree between revisions:
1435 calls and 253 existing instances for Allocation, and 2942 calls and
568 existing instances for String. These are activity counters, while
the LLVM function count measures emitted functions. The sample covers
two transfer paths and does not estimate scaling with branch count or
outstanding loans.

### Cost of overlapping loan lifetimes

A generated program declares one separate `Int32` binding per task,
borrows each binding mutably into the same worker, and awaits each
receipt. The pending case starts all tasks before awaiting the first.
The serial control awaits each task immediately after submission. Both
use the same declarations and calls, with no benchmark execution.
Three alternating builds on Linux used the Debug compiler at
`531d20a63`, one frontend worker and a disabled frontend cache.

| Tasks | GlobalSafety pending / serial, ms | Wall time pending / serial, s | Peak RSS pending / serial, MiB |
| ---: | ---: | ---: | ---: |
| 8 | 71.8 / 71.4 | 1.37 / 1.38 | 139.2 / 139.3 |
| 32 | 174.0 / 172.8 | 2.53 / 2.56 | 143.5 / 143.6 |
| 128 | 1162.2 / 1169.9 | 7.79 / 7.69 | 167.7 / 167.6 |

Both patterns grow substantially with the number of tasks. At the
measured sizes the cost from having all loans pending does not stand
out in whole-phase timings. Both patterns retain execution identities,
so the comparison does not isolate scans of completed executions from
other safety work. Measure the individual authority queries before
using this benchmark to justify a region index.

### Conditional-write transformer benchmark

The Zig prototype composes a chain of branches. Each branch copies one
independent input bit to a distinct output slot through two guarded
writes. All three representations start with the identity transformer.
The relation uses the full input/output footprint at each call. The
decision-write representation leaves untouched slots implicit.

Five serial Linux runs per case used Zig 0.16.0 with ReleaseFast on an
Intel Core Ultra X7 358H. The timer covers composition, excluding process
startup and destruction of the arena. Arena bytes include retained
intermediate allocations and cache storage. Interned node counts include
temporary nodes still held by the context. Peak RSS includes process
overhead. These measurements do not characterize compilation of Argi
programs or the cost of preserving genuinely nondeterministic correlations.

| Encoding | Writes | Final rows or roots | Interned nodes | Arena bytes | Median ms | Peak RSS KiB (median) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Guarded rows | 8 | 256 | 0 | 282,008 | 0.272 | 1,032 |
| Decision writes | 8 | 8 | 16 | 10,092 | 0.009 | 776 |
| Decision relation | 8 | 1 | 2,423 | 532,840 | 0.634 | 1,160 |
| Guarded rows | 12 | 4,096 | 0 | 5,284,094 | 54.575 | 5,256 |
| Decision writes | 12 | 12 | 24 | 10,092 | 0.012 | 776 |
| Decision relation | 12 | 1 | 6,449 | 1,269,012 | 1.324 | 1,544 |
| Decision writes | 32 | 32 | 64 | 21,516 | 0.020 | 776 |
| Decision relation | 32 | 1 | 85,379 | 18,358,250 | 20.735 | 13,960 |
| Decision writes | 64 | 64 | 128 | 42,246 | 0.037 | 904 |
| Decision relation | 64 | 1 | 601,875 | 186,790,722 | 110.399 | 88,712 |

Reproduce with
`zig run -O ReleaseFast src/4_semantics/safety/transformer_benchmark.zig -- decision_relation 64`.
The other modes are `decision_writes` and `guarded_rows`.

Use sparse deterministic substitution as the baseline for ordinary
writes. A whole-footprint relation with retained intermediate nodes is
expensive even when the final effect is deterministic. Measure exact
relations over genuinely interacting coordinates, including the cost of
projecting and joining those components, before deciding whether they
belong in a production representation.

### Local relations for correlated writes

A second workload writes pairs of slots. Each pair independently chooses
between setting both slots false and setting both true. The full encoding
composes each choice over the complete frame. The local encoding retains
one relation per pair with the disjoint footprints known by construction.
All factors are total and have no safety violations. The unit test compares
the conjunction of two factors and the untouched frame with the whole
relation, then enumerates the concrete outputs.

Five serial ReleaseFast Linux runs under the same protocol produced:

| Encoding | Pairs | Interned nodes | Arena bytes | Median ms | Peak RSS KiB (median) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Full relation | 8 | 3,566 | 1,216,714 | 0.693 | 1,416 |
| Local relations | 8 | 56 | 10,874 | 0.012 | 776 |
| Full relation | 32 | 153,698 | 42,588,818 | 27.647 | 21,128 |
| Local relations | 32 | 224 | 43,174 | 0.038 | 904 |
| Full relation | 64 | 1,137,874 | 363,241,386 | 222.614 | 161,544 |
| Local relations | 64 | 448 | 57,700 | 0.069 | 904 |

Use modes `correlated_full` and `correlated_local` in the benchmark.
The local case excludes discovery of independent footprints and never
merges them. Overlapping read/write footprints, correlated branches
across regions, and observable order of failures can invalidate this
factorization. A hybrid representation needs to account for those costs
and retain the relevant ordering evidence.

The `correlated_product` mode adds incremental overlap detection and
a totality check to the local case. It retained 448 interned nodes and
85,798 arena bytes for 64 pairs, with a five-run median of 0.186 ms.
The disjoint workload does not exercise merging. A separate unit test
connects two previously independent pairs through a cross-region write
and checks the result against whole-footprint composition. The product
accepts total, violation-free factors. Partial transitions can be applied
to its materialized relation, retaining their ordering.

The product now supports partial factors without materializing unrelated
outputs. It stores safe return relations by footprint and a separate
violation predicate over entry coordinates. Composing a new violation
first substitutes through the affected factors. Its reachability also
requires a returning outcome from each unaffected prefix factor.
The existing violation predicate is retained independently of the return
domains. This preserves failure order even across disjoint footprints.
The rule relies on exact footprint separation and does not distribute
a nondeterministic join across factors.

Fusing relational composition into a single renaming, conjunction, and
existential projection pass reduced the number of interned nodes. At
width 64, five serial runs with the earlier benchmark protocol gave:

| Encoding | Interned nodes | Arena bytes | Median ms | Peak RSS KiB (median) |
| --- | ---: | ---: | ---: | ---: |
| Decision relation | 559,437 | 186,790,722 | 89.924 | 78,992 |
| Full correlated relation | 1,103,650 | 363,241,386 | 191.102 | 160,784 |
| Factored correlated relation | 448 | 86,220 | 0.082 | 912 |

Both whole-frame modes retained the same arena capacity as before. The
fused pass removes the explicit intermediate join, while construction
and retention of whole-frame predicates remain significant.

Building identity frames in descending coordinate order reuses the
already constructed suffix. Five ReleaseFast runs at width 64 gave:

| Encoding | Interned nodes | Arena bytes | Median ms | Peak RSS KiB (median) |
| --- | ---: | ---: | ---: | ---: |
| Decision relation | 23,434 | 4,648,142 | 6.070 | 4,880 |
| Full correlated relation | 47,200 | 11,565,224 | 13.940 | 7,824 |

These measurements show that frame construction accounted for much of
the previous whole-frame cost. The full relation still pays for explicit
identity across unrelated coordinates in this workload.

The benchmark's final column now counts nonterminal nodes reachable from
the final return, violation, and write formulas. Counting happens after
the composition timer. At width 64, 320 of 23,434 interned nodes were
reachable in the full deterministic relation. The full correlated
relation had 192 reachable nodes out of 47,200 interned. Both correlated local
modes also had 192 reachable nodes, out of 448 interned nodes each.
Sparse decision writes had 64 reachable nodes out of 128. These counts
describe formula storage only. They exclude rows, indexes, and caches.
The full correlated representation has a compact final formula in this
workload and incurs most of its memory cost while building that formula.

A timed copy of the final formula roots into an empty context separates
working storage from publication storage. The benchmark checks the
published node count against the reachable-node count before releasing
the working arena. Five serial ReleaseFast runs at width 64 gave:

| Encoding | Working arena bytes | Published formula arena bytes | Median publication µs |
| --- | ---: | ---: | ---: |
| Decision writes | 42,246 | 8,608 | 13.780 |
| Decision relation | 4,648,142 | 56,366 | 50.535 |
| Full correlated relation | 11,565,224 | 25,864 | 28.813 |
| Local correlated relations | 57,700 | 20,404 | 26.994 |
| Factored correlated relation | 86,220 | 20,518 | 28.307 |

The publication arena capacity includes the temporary root-remapping
table's retained capacity. These figures cover formula publication only.
They exclude retained footprint and write rows. Guarded rows contain no
decision formulas and their publication is outside this measurement.

The full-relation modes also import the published roots into a fresh
context and compose the imported relation with itself 128 times. These
two workloads are idempotent and check that both final roots equal the
imported roots. Five serial ReleaseFast runs at width 64 gave:

| Encoding | Median import µs | Median composition µs per call | Interned nodes after reuse | Reuse arena bytes |
| --- | ---: | ---: | ---: | ---: |
| Decision relation | 41.070 | 24.182 | 320 | 2,016,708 |
| Full correlated relation | 24.830 | 23.839 | 192 | 1,899,882 |

No extra decision nodes survive in the intern table for these repeated
compositions. The arena still retains capacity from composition scratch
allocations. This is a same-frame reuse measurement and excludes argument
remapping, alias resolution, and graph traversal.

Reusing a composition memo per decision context reduced the arena
capacity after 128 compositions from 2,016,708 to 122,172 bytes for
the deterministic relation and from 1,899,882 to 113,096 bytes for
the correlated relation. The memo is cleared between compositions.
Both final roots and the interned node counts remained equal to their
imported counterparts. Five serial ReleaseFast runs gave medians of
36.3 and 24.9 microseconds per composition, respectively, so these
runs show a memory benefit and no latency improvement.

A remapping benchmark rotates the 64 pairs through caller coordinates.
It imports one published relation into a fresh context, instantiates it
128 times with 64 distinct permutations, and checks that reversing the
last mapping restores both original roots. Five serial ReleaseFast runs
gave median totals of 186.798 ms and 62.073 ms for the deterministic and
correlated full relations. The corresponding contexts interned 1,092,448
and 393,376 nodes, with arena capacities of 349,108,232 and 88,743,380
bytes. Pair rotation preserves separation and changes decision order.
The measurements include permutation construction and instantiation. They
exclude import, inverse checking, and alias analysis.

Remapping now interns a decision directly when its renamed coordinate
precedes both rewritten children. General reordering still handles
permuted or coincident coordinates. In five runs of the pair-rotation
benchmark, median totals were 186.976 ms and 63.809 ms. The deterministic
arena dropped to 323,492,326 bytes and the correlated arena reached
89,296,108 bytes. This shortcut leaves the cost of reordering the full
relation largely intact for the tested rotations.

### Deferred binding of sparse summary rows

The caller-coordinate remapping benchmark measures eager reorder cost.
The next experiment keeps access rows in their original InputPath
coordinates and borrows both the summary and the evaluated ValueFacts
arguments. Querying one row selects its snapshot without allocating,
renaming the rest of the summary, or consulting a variable ordering.
Known places, symbolic pointees, and possible mutation targets remain
separate. Two inputs may resolve to the same place while retaining
different observations.

The first slice covers explicitly represented aggregate paths ending in
a dereference. Multi-hop reads, implicit receiver dereferences, opaque
domains, and Virtual dispatch need the checker’s state and typed
resolution. Their obligations remain unresolved in this experiment.
Local condition formulas can stay in their original context and use an
environment of caller facts when queried. Composition across calls
still needs a strategy for sharing those predicates and comparing
substituted effects. The access experiment establishes allocation-free
lookup for its supported slice. It has no production timing or
convergence result.

An immutable local decision context can evaluate a condition against
caller snapshots without any coordinate remapping. A separate predicate
table maps decision slots to choice tests on formal inputs. Known tags
select a branch. Missing tags retain both outcomes; per-evaluation
scratch visits each reachable decision at most once and is reusable
across calls. Enumerating two binary choice inputs verifies the result
for every combination of known and unknown tags. This evaluation treats
unknown predicates independently, which can retain infeasible effects
when several tests concern one unknown choice. The result can establish
that a guarded effect is impossible, but cannot establish guard coverage
from incomplete information.

The deferred view can also select a named domain on an explicitly
represented handle. It returns the captured mapping together with the
handle's entry observation. The physical or symbolic payload identity,
the reference traversal, and the reads needed to locate the payload
remain separate. The consumer must check the retained traversal against
entry storage and interpret each mapped slot using its type. In
particular, a mapping to a reference slot can denote the referent, and
validating the handle alone cannot authorize access through that slot.
The nested stale-domain and invalidated-region fixtures both reject the
historical reference under the existing checker and serve as baseline
controls for this boundary.

The finite solver's access lowering now consumes the deferred call view
and translates resolved storage identities into the solver's frame.
Entry obligations use the same finite transfers that check authority
elsewhere in the solver. Incomplete target sets fail lowering, and
captured domain mappings still require typed validation before they
can enter this frame. An exhaustive two-place test compares the
lowered footprint with concrete destination and loan choices.

This seam tests coordinate binding and an entry obligation. It does
not define a separate composition law for access. The composition
criterion for the next experiment is to preserve obligations at their
point of execution as well as the final state. In particular, moving
an authority-restoring operation across an incompatible access changes
the meaning even when the two final states agree.

Reduced products can now compose with one another in a shared frame.
Normal returns merge only factors connected by an incoming footprint.
For a later violation, composition pulls its predicate back through
the earlier factors that intersect its support. The other factors
contribute only their return domains. This retains both safe returns
and violations when they coexist on one entry, and excludes violations
reachable only after a nonreturning prefix. The concrete oracle checks
both groupings for 125 operation triples over 32 entries. A separate
test checks identical normal returns and different violations when
the order of a possible access and a completion is reversed.

This experiment still uses a decision formula for the combined entry
violation predicate. Its support can connect many independent factors,
and both operands currently require one logical frame. Measurements
on representative calls and deferred coordinate binding remain open.

A bound product now borrows its local decision context and a
formal-to-caller coordinate map. Binding validates injectivity and
records which caller cells must remain unchanged in caller-supplied
scratch. A membership query translates each decision read through the
map and evaluates factors independently. It handles normal returns and
entry violations without publishing any caller-specific decision nodes.
Exhaustive comparison against eager instantiation covers all entry and
exit pairs for identity and reordered bindings, including frame cells
outside the factors and an entry with both a return and a violation.

This is a membership operation over exact cells. Aliased bindings need
separate alias-aware semantics, and computing a caller post-state
without enumerating candidate outputs remains an open part of the
architecture. A timing comparison should measure that operation
separately from membership.

A bound product also computes a caller post-state in the independent
Boolean domain. It checks whether each factor admits a return and
queries both values for every output in that factor. The disjoint
footprints make the conjunction of return feasibility exact for
independent input facts. Untouched cells retain their entry values;
the possibility of a violation is computed independently of returns.
The oracle enumerates all 243 abstract inputs in each of two frames,
projecting their concrete outcomes to the same independent domain.
No caller-specific formulas are interned during application.

For a factor with k cells and n reachable nodes this implementation
visits O(k n) nodes in the worst case and reuses O(n) memo storage.
It loses correlations when publishing the independent post-state.
The reduced factor representation can preserve them during summary
composition. Applying an unknown alias binding or retaining selected
correlations in a caller dataflow state needs additional experiments.

The `deferred_apply` benchmark copies one entry bit per independent
two-cell factor. Each of 4,096 calls rotates the pairs, varies the
caller entry facts, and checks the resulting frame outside the timer.
Three serial ReleaseFast runs gave the following median per-call times:

| Factors | Binding, µs | Application, µs | Retained arena, bytes |
| ---: | ---: | ---: | ---: |
| 16 | 0.065 | 2.47 | 50,972 |
| 64 | 0.242 | 10.53 | 185,738 |
| 256 | 0.724 | 35.47 | 672,034 |
| 1,024 | 2.60 | 130.08 | 2,780,330 |

The reusable query arena retained 156 bytes at every width. No
application interned a decision node. The retained arena column
includes summary construction and the caller buffers. Timed binding
excludes allocation and construction of the coordinate map. These
results measure small fixed factors, so they do not characterize
connected factors or production compiler throughput. The earlier
eager remapping benchmark measures a different operation.

The installed compiler baseline with one frontend worker rejected
`183_dynamic_array_push_through_loop_parameter` for nonconvergence,
accepted `28_dynamic_array_owning_growth`, and rejected
`29X_dynamic_array_growth_invalidates_old_alias` for an ended root.
The new application path is experimental and was not used in those
builds.

#### Access shapes in specialized library code

Run `zig build -Doptimize=ReleaseSafe benchmark-frontend -- <module-directory> --safety-footprint 1`
to inventory unguarded access rows in reachable nonprimitive bodies.
This is a static inventory after interprocedural inference and before
temporal body feedback. Rows shared by multiple summaries are counted
in each summary. The mode also reports whether the baseline checker
accepted the program. Counts are neither call frequencies nor counts
of fully validated bindings.

| Fixture | Summaries | Unknown footprints | Explicit terminal dereference | Direct input | Structural projection | Named domain | Dispatch or backing | Post-state rows |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DynamicArray loop parameter | 64 | 15 | 10 | 23 | 32 | 0 | 4 | 31 |
| Owning DynamicArray growth | 64 | 17 | 9 | 27 | 32 | 0 | 3 | 29 |
| String append and deferred cleanup | 72 | 11 | 0 | 33 | 22 | 0 | 12 | 24 |
| Stale nested Virtual domain | 9 | 2 | 0 | 4 | 1 | 1 | 0 | 1 |

The baseline accepts the owning array and String fixtures and rejects
the array loop and stale Virtual fixtures. The current explicit
dereference prototype reaches only a minority of observed access
shapes, and none in the String fixture. Root inputs and structural
projections are the most frequent missing shapes. Resolving them
requires the graph's distinction between copied argument slots and
referent storage. Counts also expose a separate integration dependency:
a post-state transfer and unresolved effects cannot be inferred from
an access footprint alone.

The binder now reads argument types from the specialized graph. An
implicit reference root begins in referent storage. A copied aggregate
follows represented value facts until the first explicit dereference;
its copied field slots do not name caller storage. Both forms provide a
reference observation and a borrowed structural suffix for resolution
in the caller frame. The baseline checker shares the copied-value
traversal. A Zig graph test uses identical provenance on a pointer and a
record envelope to check that only the pointer or an explicit traversal
of the record's reference leaf reaches caller storage.

This boundary represents a route independently of the operation that
uses it. A direct graph analysis can resolve the same route for a read,
a mutation or a custody transfer. Finite lowering still needs typed
slot lookup for the remaining suffix. Multiple indirect traversals,
variant-dependent storage, and domain validation require entry-state
information beyond this binding step.

The finite solver now lowers a direct dereference of an exactly bound
reference input from structured Semantic Graph flow. A dereference
uses the observation and authority check already used for checked
element selection. Its transfer leaves the state intact, so reads can
occur in the same ordered operation sequence as state updates. The
graph test executes the identical dereference with a current witness,
a historical witness, and a loan on the referent. The latter two fail
at the dereference after the solver checks its fixed point.

This slice assumes the frame builder supplies an exact initialized
referent. It covers direct reads and conservatively treats both edges
of a supported condition as possible. Other expressions and
state-changing graph operations still need direct lowering before
the experiment can analyze collection growth.

Direct graph lowering now composes a reference-slot assignment with a
later dereference. The assignment checks initializedness and authority
on the slots, then copies the source observation into the destination.
Dereferencing the result checks the referent's authority and the
selected observation at that point. Neither operation confers custody.
A test starts with a historical destination and sibling, overwrites the
destination, and verifies that the sibling remains historical. It also
covers copying a historical snapshot, an uninitialized source, and a
suspended destination. The exact frame currently requires source and
destination to select the same region. Dynamic target sets and
interprocedural graph lowering are still needed for general replacement
and collection growth.

The finite frame can now track referent sets independently of observation
generations. The layout fixes the universe of regions before solving.
A reference assignment replaces both the target set and the snapshot;
weak updates and joins take the union, and an unknown target survives a
join. Reads check authority for every possible region and validate the
retained observations. The direct graph test retargets a reference away
from a loaned region. A finite-domain test enumerates which candidate
region is loaned and verifies the effect of an exact overwrite.

The optional target table uses one packed bit row per slot, with one bit
reserved for unknown targets. It allocates no rows for layouts without
tracked regions, and its size when enabled is proportional to slots times
region count in bits. Sparse per-slot region universes are worth measuring
when production graphs supply overlap and targeting data. Target unions
and observation joins are independent, so some correlations are lost.

The graph slice now lowers an indirect assignment of a reference into
an already initialized reference slot. The address's observed generation
and write authority are checked over every possible destination. The
source reference is copied as a value. A singleton destination gets
a strong replacement, while multiple candidates receive weak writes.
An unknown destination weakly updates the region universe during
propagation and still fails validation. The finite-domain test compares
the may-write state with both concrete destination choices. The graph
test writes through a pointer to a reference slot before dereferencing
the updated value. First initialization and owning replacement still
require generation and cleanup transitions beyond this slice.

Direct graph flow can construct an observation from the address of a
lexical binding when assigning to a reference slot. The frame supplies
the binding's region and generation producer. Lowering checks source
initializedness, the authority requested by the pointer type, and
authority over the destination slot before publishing the observation.
A new borrow of a current region leaves old snapshots historical.
Graph tests cover successful construction, an uninitialized referent,
and an outstanding shared loan that blocks acquiring mutable access.

The graph experiment can derive a finite frame for lexical Bool and
reference locals. Each supported declaration receives one slot and
one static generation producer. Declaration and scope-exit actions
establish and retire those generations through the ordinary transfer
semantics. An identical borrow is accepted inside a nested scope and
rejected after exit. This uses the structured semantic graph and starts
with no prebuilt observations. The frame builder currently handles
direct declarations with simple initializers. Owning cleanup,
parameters, and more general expressions still need lowering.

The frontend benchmark's `--finite-graph` mode runs the experimental
solver on specialized bodies with no inputs or outputs, and reports
unsupported bodies separately from safety rejections. It found that all
reachable nonprimitive bodies of the sampled DynamicArray loop (64),
owning growth (64), and String cleanup (72) need an input or output
frame. The solver therefore checked none of those bodies.

For a source-level control, run the benchmark with one worker on this
module, then move its final `if outside& {}` outside the enclosing branch:

```argi
main := () -> () {
    fallback :: Bool = false
    outside :: &Bool = &fallback
    if true {
        local :: Bool = true
        outside = &local
        if outside& {}
    }
}
```

In both modules, the finite solver checked the source body and skipped
four generated bodies with parameters. It agreed with the baseline:
the original passed and the escaped reference failed. This exposed a
graph detail absent from the earlier hand-built test. A block may name
its final statement as its result. The structured flow already executes
that statement, so the finite solver goes directly to scope retirement.
Distinct result expressions still require lowering before retirement.

The finite graph frame now admits Bool input and output bindings. An
input starts initialized with unknown truth. Output slots start
uninitialized unless they have a literal default, and the solver
requires definite initialization on all returning edges. Assignments
and conditions check their storage accesses in program order. The
specialized graph of an Argi helper that assigns a Bool output in
both branches was accepted by the baseline and finite solver. Its
caller still reaches an unsupported call. A unit test removes an
assignment and verifies that an uninitialized output is detected.
The three collection workloads still have no supported signatures;
reference and structured value boundaries remain the limiting step.

Reference inputs to Bool now receive distinct symbolic regions and
entry observations. The overlap relation treats each symbolic region
as potentially aliasing every region. A body can read such an input
or overwrite its initialized Bool referent. The safety state omits
the Bool value, so the overwrite has a write obligation but no
additional post-value information. A unit test loans the second input
and verifies that the possible alias blocks a write through the first.

The specialized body of an Argi helper with a mutable Bool reference
and a shared Bool reference passes under initialized, live entry
assumptions. Its caller still reaches an unsupported call. Distinct
entry observations do not yet support invalidation of possibly
aliased inputs. Combining those operations requires alias-aware
generation changes and caller-side contract substitution.

The finite graph benchmark now verifies direct statement calls to
already checked functions with Bool and reference-to-Bool inputs and
no outputs. The callee's proof grants an identity safety transfer at
the call boundary. Argument evaluation checks initialization, live
observations, and access authority before applying it. This fragment
can change scalar contents through references while preserving the
tracked safety state. The benchmark retries callers when a new callee
proof becomes available. Recursive calls remain unproved, and a
nonreturning callee is conservatively treated as possibly returning.

With one frontend worker, both checkers accepted a call passing live
references to a helper that conditionally writes a Bool. Both rejected
the caller when the observed argument came from a scope that had
ended, while the finite solver still verified the helper in isolation.
This validates an interprocedural boundary for the scalar fragment.
Calls that change generations, custody, or receipts require summaries
that carry those state changes.

Finite call proofs now retain whether any normal exit was reachable.
A nonreturning edge validates its entry obligations at the fixed point
and publishes no successor state. In an Argi control, a helper always
aborts before the caller would dereference an expired reference. The
finite solver accepts both bodies, while the baseline reports the
expired reference. This difference concerns reachability of the access;
a stale argument evaluated before the call still fails validation.

The finite graph frame accepts built-in numeric scalars as well as
Bool. Primitive arithmetic and comparisons evaluate operand safety
in order. Numeric values remain abstracted away. A source-level
UIntNative counter loop and its caller were both verified. In the
DynamicArray loop fixture, five of 64 reachable bodies verified,
six reached unsupported assignments, one reached an unsupported
frame, and 52 still had unsupported signatures. The checker still
reports nonconvergence in the loop under the production baseline.

The finite graph report now inventories all input and output bindings in
unsupported signatures, including otherwise supported bindings. Across the
array loop, owning array growth, and String cleanup workloads, references
to aggregate inputs account for 38, 42, and 47 bindings respectively.
Choice outputs account for 14, 14, and 13, while Virtual inputs account
for 6, 5, and 6. These counts can include several shapes from one body.
They point to testing typed referent projections together with
outcome-dependent post-states on growth, where success can change
backing while an allocation failure preserves it.

The finite graph solver now accepts references to aggregate inputs for
scalar reads through inline record fields. It assumes that the referent
is initialized at entry and conservatively checks authority over the
whole region. Loading a reference field or an owning value requires a
different transfer. On an Argi record reader the finite solver verified
the reader body. On the DynamicArray loop workload, supported bodies
increased from five to nine, and unsupported signatures fell from 52 to
37. The growth loop remains rejected by the production baseline.

An outcome-edge control places a relocation only on the successful
edge and routes failure directly to a read of the previously saved
observation. The finite solver accepts the failure read and rejects
the same read on success. The receiver remains current and custody
stays with the container on both edges. This exercises the target
interpretation of an outcome-sensitive call summary. The test
supplies the effects explicitly: graph-level inference and binding
of those outcomes still need to connect the callee to these edges.

#### Alias-sensitive normalization

The observation oracle now checks a counterexample to late substitution
of a relation normalized for distinct formal cells. Retiring the first
cell and reading the second commutes on distinct cells, even when
violations are part of the relation. The two orders differ when the
cells coincide. The distinct-cell relation has already lost the
information needed to distinguish them. A coordinate map applied only
when evaluating that relation cannot recover it.

The representation therefore needs either alias conditions retained
during composition or specialization with an alias relation supplied
before reduction. An injective coordinate permutation remains valid
under the latter approach. The dense observation relation is an oracle
for these alternatives. Its table grows exponentially with the number
of observation coordinates, so the two-coordinate test establishes
semantics only. Checked owner replacement is a candidate for the
source-level comparison because the graph already ties cleanup and
commit to one evaluated destination.

#### Interprocedural replacement control

The checked-in ownership fixtures
`424_interprocedural_owner_replacement` and
`424X_interprocedural_owner_replacement` provide the positive and
negative controls. The positive program reads a view before the call,
then checks that a disjoint view and the renewed selected access remain
valid. The negative program reads a saved view of the replaced owner
after the call and expects an ended-root diagnostic.

Use `-Dtest-filter=interprocedural_owner_replacement` with
`zig build test-programs` to run both baseline checks. The experimental
projection can be compared separately with
`zig-out/bin/frontend-benchmark tests/feature_tests/ownership/424_interprocedural_owner_replacement --finite-graph 1`
and the equivalent command on the negative fixture.

The finite-graph benchmark also reports the observation projection of
the replacement control. It extracts the callee's leading selected
destruction, binds the actual argument and saved borrow through lexical
storage resolution, then composes the relevant comparison read in
source order. The projection agrees with the baseline for the read
before replacement, the disjoint view and the stale view, assuming
that both entry observations are live.
Graph lowering checks that the selected destructor body is empty
or forwards its sole receiver directly to an empty implementation,
and that the replacement plan updates the same formal. It can also
follow direct forwarding calls that preserve the sole receiver
coordinate without adding effects. The two fixtures exercise this
across a wrapper with a different formal name. Cycles made solely of
forwarding calls have no terminal replacement for this projection. The lifetime-only
result remains a differential probe for invalidation.

The replacement projection also composes destruction, commit and the
selected or saved read as normalized guarded updates. Each update is a
simultaneous assignment of constants or disjunctions of entry bits.
Composition substitutes these assignments into the next requirements and
post-values, simplifies under the resulting entry guard, and retains no
operation trace or enumerated transition rows. Interpreting the same
updates one at a time or composing them first gives the same result for
all 512 inputs in the two-observation fragment. The dense relation with
direct lifecycle rules supplies an independent reference for the test.

The replacement projection stores one reduced core update and a
deferred retirement of the framed snapshot. The typed overlap query
selects how to apply that retirement at instantiation, changing only
the affected observation bits. Factoring is valid here because the
callee's core neither reads nor changes the caller snapshot, and
retirement of that snapshot has no separate precondition. A read in
the caller is composed before or after the instantiated update in
source order. The enumerable test compares both orders with eager
specialization. This factoring applies to independent framed
observations, while callee reads or writes through multiple possibly
aliasing arguments still need a representation of their dependencies.

The projection lowers preparation into a custody acquisition only
when the checked replacement plan's initializer is a closed integer
or record literal. The temporary starts empty, preparation establishes
custody, and commit consumes it. Initializers with other effects need
their own interpretation before this projection can support them.
Entry write authority and destination custody remain assumptions.
Conditional normal returns and recursive fixed points require
additional closure properties beyond this deterministic fragment.

The symbolic reference closure starts at identity and extends each
distinct normalized update with every body alternative. A prefix that
fails for every entry cannot produce more outcomes and need not be
extended. The worklist empties at the finite-outcome fixed point for
a loop with an optional exit after every iteration, or for the same
equation expressed using tail recursion. A later failure remains
visible even when an earlier iteration returns, and each returning
update retains its own correlated post-state. Tests compare all 512
entries with the dense relation, including a loop that can choose
destruction or initialization at each iteration and whose returning
paths may require both choices in sequence.

Equality tests the entire normalized guard and post-state. Hashing
deduplicates updates reached by multiple traces, but the number of
distinct updates can still grow exponentially. The closure is a
reference for evaluating further reductions. It does not explicitly
represent infinite executions or conditional branch feasibility.

For unconditionally feasible choices, the failure projection has a
smaller exact representation than the normal returns. An input
avoids every possible failure precisely when it satisfies the
intersection of all reachable prefixes' success guards. That
intersection is a single cube or false. The closure accumulates it
incrementally and retains only prefixes capable of a normal return,
still preserving their correlated post-states. This reduction does
not apply unchanged once branch guards can make a path infeasible:
skipping an infeasible branch must not be counted as a violation.

Guarded branches require separate success and failure projections.
The closure first pulls branch feasibility back through the prefix,
then records only failures reachable under that guard. Complementing
the branch's individual requirements produces a union of entry guards
for failures. The implementation suppresses a new failure guard when
one already stored covers it. Unlike the single-cube result for
unconditional choices, this union can require multiple guards. The
enumerable regression checks conditional destruction: empty slots
disable the branch, while a live destination without write authority
can still reach a violation.

Positive branch conditions can inspect a post-value built from several
entry bits. The closure splits only the inputs of that post-value into
disjoint cases according to the first true bit. Negative tests pull
back to a single conjunction. The retirement regression exercises the
case where an observation is ended on entry or becomes ended through
destruction. This is an exact reference for the fixed frame. Multiple
disjunctions can still multiply the number of feasible cases.

The straight-line graph experiment now folds operations over the
callee body in execution order. It lowers a selected empty destructor
and a checked literal initialization separately. A direct call on the
sole formal reuses the corresponding callee update in that coordinate.
The fixtures call the same replacement twice from the forwarding
function. The summary still has one normalized core update and one
framed retirement flag. The fold currently supports a single formal
and declines cycles or unmodeled graph operations. Initialization
requires an empty destination in this fragment. Implicit cleanup of
an occupied destination remains outside its model.

The same graph walk now also interprets the fragment directly. Direct
interpretation applies each lowered operation as it visits it and
revisits called bodies. Summary inference instead composes those
operations and caches the result in callee coordinates for the
duration of the walk. Both modes use the same elementary update
rules. The benchmark compares the complete resulting state and the
observed read verdict. This is a differential check of composition
and graph traversal, while the dense oracle remains independent
of the elementary update encoding.

The benchmark reports graph statement visits in the two modes and the
in-memory size of the resulting update. To isolate reuse across call
depth, replace the forwarding function in the positive fixture with
a chain of functions that each call the preceding function twice on
the same formal. The innermost function remains the checked replacement
with two statements. With one frontend worker, the checked programs
and both interpretations agreed at each measured depth.

| Forwarding layers | Summary statement visits | Direct statement visits | Bytes per resulting update |
| ---: | ---: | ---: | ---: |
| 1 | 4 | 6 | 44 |
| 4 | 10 | 62 | 44 |
| 8 | 18 | 1,022 | 44 |
| 12 | 26 | 16,382 | 44 |

The counts include each call statement. The direct traversal expands
both call edges and the summary traversal memoizes the shared callee
within each inference. The byte count is the inline update size on
this host, excluding the memo table, graph, and compiler memory. This
isolates reuse in one straight-line fragment with a single receiver.
It does not estimate behavior for multiple aliasing coordinates,
nondeterministic control flow, or whole-program compilation.

A saved observation read can now be composed inside the replacement
summary. In this two-coordinate fragment a read requires a live entry
snapshot, and a retirement followed by that read introduces a deferred
disjointness requirement. Reversing the order retains the entry
validity requirement and final retirement without the disjointness
requirement. One flag suffices because there is one storage relation
and no operation in the fragment renews the saved snapshot. The
enumerable test contrasts both orders and all three overlap classes
with the dense lifecycle oracle. Graph lowering still treats the
snapshot as framed caller state.

The graph experiment also lowers a scalar load through a second
formal. For a source-level comparison, add this function to the
replacement fixture and call it with the destination owner and either
a snapshot of that owner's field or a snapshot of another owner's field.

```argi
replace_and_read := (.target: $&Owner, .snapshot: &Int32) -> () {
    replace(.target = target)
    observed := snapshot&
}
```

The same callee summary accepts the disjoint call and rejects the
overlapping call. Moving the load before the replacement admits
overlap. Direct interpretation agrees with the symbolic result in
all three cases, and the reference checker rejects the unsafe call
for observing storage after an aliased participant consumed it.
The two-coordinate graph fragment supports one read-only scalar
snapshot and still assumes entry validity, custody and write authority.

The two-coordinate result also composes through a forwarding function
whose formals have different names and whose call spells the arguments
in reverse order. The lowerer resolves named actuals and verifies that
each callee coordinate receives the corresponding caller coordinate
before reusing the update. All three overlap controls give the same
results through this wrapper. Mapping a callee coordinate to a
different caller coordinate or to a computed projection is outside
this graph fragment.

#### Owning collection audit

Run the frontend benchmark with `--finite-graph 1` on the five
`plan/safety_repros/array_owned_strings*` modules. In the November 29
Debug run the checker accepted straight-line growth, diagnosed an
ended root in its stale-view companion, and reported nonconvergence
in all three loop variants. The refreshed-view loop also failed, so
the saved-view loop's failure does not establish that the checker
distinguishes the views in loops.

All five runs reached 88 nonprimitive bodies. The exploratory finite
graph accepted 12 bodies and skipped 51 for signature shape alone.
These counts do not establish a proof of any complete program.
Wall time was 0.97–1.04 seconds and peak RSS 129–135 MiB, including
the reference frontend and experimental pass. A separate footprint
run reported three opaque effects per program.

The reachable specialized primitive inventory exposes the relevant
boundary without recognizing DynamicArray by name. It includes
insertion into opaque storage, extraction, relocation, emptying the
domain, allocation-slot acquisition and inherited reference creation.
The inventory counts specialized definitions, not execution frequency.
Insertion transfers cleanup custody to a domain. Relocation must
preserve that custody while retiring observations of the old backing.
A new read of a checked live slot needs evidence from the domain's
current contents and must retain the backing and shape dependencies.
In particular, collapsing all values created at one site into one
ended generation would conflate live resident elements with stale views.

The enumerable resident-slot model projects an opaque domain onto a
slot selected by a checked contract. Insertion consumes caller custody
and fills that slot. Relocation retires both old views while preserving
slot custody. Observation of a full slot renews only its result view.
The dense relation checks arbitrary repetition of relocation, rejects
observation of an empty slot and rejects reuse of a consumed incoming
owner. This isolates the required semantics from allocation-site
recency. The observed slot is a contract premise, rather than a claim
that a nonempty domain makes every projected slot live. Deriving this
premise from bounds and initialization, and transporting hidden
dependencies through the same transition, are separate integration
requirements. The experiment does not model the entire collection.

Resident-slot operations also lower to the guarded updates used by the
replacement experiment. Both use the same encoding of observation
requirements, retirement and renewal. The resident frame assigns its
own meaning to the custody coordinates. All 512 entry states are
checked against the independent resident model, including the
symbolic relocation fixed point. This establishes reuse of the
transfer algebra on a second frame. Collection graph lowering and
the proof of its checked slot contracts remain open.

Replacement commit, opaque insertion and opaque extraction now encode
custody transfer through the same guarded move between distinct
coordinates. The move requires a full source and an empty destination.
Extraction additionally retires views of the selected slot. In the
round-trip test, reinserting the extracted owner allows a new
observation while the original snapshot stays invalid. These are
slot-level transitions. An opaque library implementation must still
establish the live-slot and disjointness premises at its boundary.

The collection's checked access uses two separate premises. The public
`get_reference` result and private abort guard establish
`offset < _length`. The maintained initialized-prefix invariant is
what makes that in-bounds index a live slot. The raw slot calculation
uses the allocation and offset, while allocation-slot establishment
attaches backing provenance. The public helper adds the current shape
dependency with `depend_on`. An append invalidates shape even when
there is spare capacity and no backing relocation.

The symbolic closure now tests that distinction on the selected-slot
projection. Each successful iteration receives a lexical owner and
appends it to a different slot, with a choice of relocating beforehand.
The selected resident's custody survives both alternatives. A fresh
observation remains available after the loop, while the old public
view becomes stale after any append. The dense model checks all
512 entries. This projects away unobserved slots and assumes a
successful append and a destination disjoint from the tracked slot.
The initialized-prefix invariant and these premises are not inferred
by the current graph lowerer.

An initialized-prefix projection tracks a fixed query as occupied,
at the boundary, or beyond it. A successful write at the old end
followed by publication establishes occupancy for the boundary
query. A query beyond the boundary may stay beyond or reach it.
The resulting transformer is independent of capacity and length.
Its closure preserves occupancy for arbitrary further appends,
and a zero-iteration exit alone cannot justify a boundary read.
The test checks containment of concrete positions for 4,096
length, index and iteration combinations. This relation assumes
the effect is an initialized append. It supplies no proof for a
bare length assignment, and the graph still needs to establish
the link between the write and publication.

A graph trace of the specialized owning-array append resolves the
successful path into the capacity check, a saved length, a slot
construction call, an initialization call, a shape invalidation call,
and a pointer assignment publishing length. The initializer lowers
separately to optional index construction, allocation-slot acquisition,
and the opaque move-in primitive. The final pointer assignment has a
cleanup target, but that target identifies the length field. It does
not by itself associate the publication with the transferred owner.
The required association crosses the slot construction and initializer
calls through their shared allocation and index.

The scalar graph matcher and pending publication prototype were
retired. Matching a length increment neither establishes the
collection invariant nor provides a reusable safety boundary.

A checked contract should instead describe a logical region in
callee coordinates and which definite facts it provides on each
return. Initialization establishes custody for one empty slot.
Movement transfers custody with the required authority and
disjointness. Observation of a live slot retains its backing and
other temporal dependencies. Contract application substitutes the
region and slot coordinates and composes these same operations.
A normal-return fact must be proved on every path that returns
that outcome. An error path cannot inherit the successful fact.

The library proof must relate its representation to the region it
publishes. For DynamicArray that proof relates length to the occupied
prefix. Other representations can use different invariants without
adding checker rules. The bounded prefix relation above remains a
reference for testing the contract at its boundary.

The dense oracle includes a contract-refinement check over the
existing operational relations. For each admitted input, every
normal result of the body must be included in the declaration and
no body path may violate safety. The resident test composes insertion
and observation. A body that bypasses insertion on one branch, or
observes before insertion, fails the same declared contract.

Contract admission is now separate from return alternatives. The
enumerable verifier compares each body outcome with its corresponding
declared relation. It also rejects a safety violation reachable before
producing any return tag. A fallible insertion experiment declares
transferred custody on success and unchanged custody on failure.
Swapping the outcomes or allowing insertion on the error path fails
the check, even when the union of outcomes would admit the change.
Only the success relation supports a subsequent observation.
This is an algebra test for checked contracts, without new language
syntax or graph lowering for a library-specific representation.

The decision relation used by the erased-dispatch experiment can
express the same contract without a separate algebra for outcomes.
The return tag is a coordinate in the relation and stays correlated
with resident custody across joins. A caller composes a continuation
whose feasibility predicate tests that coordinate. The regression
rejects custody incorrectly published on error and demonstrates that
an unconditional observation fails where the continuation guarded by
success passes.

The Semantic Graph already stores canonical variant identities on
choice literals, and structured flow retains the polarity of choice
tests. The remaining bridge for this experiment is lowering a
result construction into the corresponding tag coordinate, including
through output assignments and forwarded call results. The test uses
an explicit two-valued coordinate until that lowering is available.

The decision graph lowerer now writes the canonical variant as a
coordinate for two-way payloadless choices. A structured choice
test reads that same coordinate with its resolved polarity and
access requirement. The graph test uses nonconsecutive discriminants,
checks all entry and exit valuations, and verifies that the
state update remains correlated with the chosen tag. This is the
first graph bridge for outcome contracts. Payload handling,
forwarded choice results and collection effects remain outside
this fragment.

Assignment and branching now share the tag expression evaluator.
Copying a payloadless result captures its tag at that point rather
than retaining a dependency on the source binding's subsequent tag.
The graph test copies the outcome, overwrites the original and
checks the continuation on the saved outcome over all entry and
exit states. Result payloads and direct call-result transport still
need separate lowering.

Direct calls can bind a sole payloadless choice result from a supplied
callee relation. The result coordinate is bound alongside the exact
argument cells and cannot alias one of them. Its old value cannot
appear in the callee's return or violation formulas. The graph test
replaces local result construction with a call and verifies that the
full caller relation remains identical, then rejects a callee relation
that reads its result on entry. Inferring and publishing the callee
descriptor automatically and transporting result payloads remain
outside this prototype.

The interprocedural worklist now discovers both standalone calls
and calls whose sole result is assigned. An explicit callee frame
can export its final coordinate as the result, with the type
obtained from the output binding in the graph. The graph regression
registers the caller before the callee and verifies that inference
revisits it with the inferred return relation. Its result equals
both inline execution and composition with the manually supplied
relation. Frame selection remains explicit in the experiment.

Decision inference now joins the explicit return exit with
fallthrough. The outcome regression constructs one alternative
before a bare early return and another before falling through,
then verifies that the caller still gets the exact correlated
relation. A block result already present as its final statement
is processed once. Explicit return expressions and cleanup
effects are still unsupported by this experimental lowerer.

Run `frontend-benchmark plan/safety_repros/decision_outcome --finite-graph 1`
to inspect outcome relations inferred from compiled Argi source. The
probe selects Boolean input cells and Boolean or binary payloadless
output cells by type. For frames of at most four cells it prints a
hexadecimal set of exits for each entry. The fixture's early-success
body produces mask `20` when its Boolean input is true and mask `4`
otherwise, regardless of the old result cells. This means success
returns with the Boolean post-value true, and decline with it false.
The reference compiler builds and executes both branches. This source
probe analyzes the leaf body. Calls in the executable are still
validated by the reference checker.

The compiled outcome fixture also contains a direct result-forwarding
call. The benchmark infers the group of argument-free functions
with a sole binary payloadless result using the graph worklist.
Both the producer and the forwarder return only the first variant,
with no violation or dependency on the old output. The native
fixture checks the same result. The probe declines the group if it
contains an unsupported body or call. Effectful argument binding
and multiple result coordinates are beyond this source probe.

The source probe also infers a group whose arguments are exact,
live mutable references to Boolean cells. In the compiled control,
`claim` sets an initially false cell and returns success, or leaves
an already true cell unchanged and returns decline. `forward_claim`
passes the same reference and forwards the return. The inferred rows
for both functions coincide: the false entry has only exit mask
`2`, meaning success and a true cell, and the true entry has only
mask `8`, meaning decline and a true cell. Neither depends on the
old result coordinate. Native execution checks both calls.

The frame stands for referent cells, and calling this fragment
requires exact live references. Binding two formals to one cell is
still rejected by relation instantiation. The Boolean control checks
correlated memory effects without representing owning payloads or
proving a collection contract.

Exact call instantiation now checks caller authority before applying
the callee effect. The graph regression supplies a write-authority
coordinate and verifies that the call returns only when that bit is
set and violates safety otherwise. This fragment conservatively
requires read and write authority for every mutable formal because
its relations do not yet carry intermediate may-access footprints.
A framed final value cannot establish that the callee never accessed
the cell. Result-store authority is checked after the callee returns.

The decision relation can now encode a custody move over exact cells.
It composes a full-source, empty-destination and authority requirement
with simultaneous updates that clear the source and fill the
destination. An enumerable check covers every entry and exit pair.
The contract verifier rejects both repetition of a consumed move
and a body that leaves a second cleanup obligation at the source.
This transformer still needs graph-derived custody coordinates and
an authority binding before it can analyze a library operation.

With explicit whole-cell custody coordinates, the graph lowerer now
composes a direct lexical assignment from `move_value` using the
guarded custody relation. It checks source and destination types,
source read and write authority, and destination write authority.
The test compares graph lowering with the elementary relation and
proves that executing the move statement twice cannot return normally.
The current bridge uses externally selected custody coordinates and
covers only whole lexical cells. Indirect and opaque moves and the
effects of cleanup or replacement still require graph lowering.

Run `frontend-benchmark plan/safety_repros/decision_custody --finite-graph 1`
to infer a whole-owner movement from compiled Argi source. The probe
selects a same-type input and output using existing selected Deinit
evidence. In the control, the specialized forwarding body is one
assignment whose right-hand side is a move. Its inferred relation
equals the elementary custody transfer on every entry, including
rejection of an occupied destination or empty source. The reference
compiler builds and executes the fixture. Its caller, which prepares
and destroys real values, remains outside the experimental analysis.
The owning collection control still reaches 88 nonprimitive bodies
and this probe does not recognize a transfer of an opaque slot there.

The custody graph lowerer also accepts an indirect move when either
operand uses a fresh mutable address of a tracked whole lexical cell.
It resolves that address to the same custody coordinate as a direct
use and composes the same relation and authority requirements. The
graph regression compares a move through two fresh addresses with
the direct relation and rejects a move whose addresses coincide.
A stored reference still needs separate temporal evidence and is
outside this fragment, as are projections into opaque allocations.

A saved reference to a custody cell may be supplied as an exact
target plus an independent observation coordinate. Evaluating it
requires both handle access and live observation evidence. A
successful transfer retires tracked observations of both affected
cells. The graph regression first moves through a valid saved
reference, then compares a round trip through fresh places followed
by a use of the old reference. Restoring custody in the original
cell does not restore the old observation. This fragment has no
support for assigning new targets to these saved references, and
the observation bindings are still explicit analysis evidence.

A whole-cell observation can now be bound by a graph declaration or
assignment. Taking a fresh address requires occupancy and read
authority; copying a stored reference also requires live access
through that reference. Only the receiving observation coordinate
is set. The graph regression reborrows the owner after moving it
out and back and verifies that the next movement can use the new
observation independently of the old observation on entry. The
same movement through the old observation still fails. The frame
still supplies the exact target of each tracked reference.

The graph experiment now allocates an observation coordinate for a
tracked constant local initialized from the fresh mutable address of
a whole custody cell. Its declaration establishes validity during
execution. The coexistence regression supplies explicit evidence
only for the incoming snapshot and checks that the inferred local
observation is renewed independently. The local must already be in
the selected frame. The inferred coordinate is local to this
experiment and still needs projection when publishing a call summary.

Inferred local observation coordinates start invalid. Publication
existentially hides that suffix from both outcome and violation
formulas. The graph regression inspects the local state internally
and verifies that the published relation can be instantiated with
only the public coordinates. Caller-supplied observation coordinates
are preserved. This projection hides inferred validity bits; the
caller of the experiment still selects the binding frame.

An inferred constant observation no longer requires its local binding
in the published frame. The graph introduces one private validity
coordinate, and its statically known target needs no handle-value bit.
The coexistence regression now supplies only the two custody cells
and the incoming observation. It checks renewal, stale-use rejection,
and instantiation with that same public frame.

Structured scope exit now clears inferred local observation bits.
The graph regression checks that a fresh observation can authorize
a move inside its scope and that moving the declaration into a nested
block makes the same use fail after that block exits. This uses the
same scope edges as loop backedges and early exits.

The compiled custody control now includes a body that moves its
input into a local owner, takes a local reference and moves out
through that reference. The graph infers both private coordinates.
They start empty or invalid and are projected away at publication.
Cleanup on the empty path is verified; live destruction remains
outside this fragment. Both forwarding bodies infer the same
public custody relation.

The custody lowerer also handles automatic whole-cell cleanup when
the selected destructor is known to have an empty body. Cleanup on
a full cell requires authority, consumes custody and retires its
observations. The empty path skips the destructor. Both graph
experiments share the proof of an empty destructor. The compiled
`dispose_owner` control moves its input into a local and lets scope
cleanup consume it. Its inferred public relation requires the input
owner and returns with that custody cleared. A nonempty destructor
still requires a separately inferred effect.

An explicit call to the same selected destructor now composes the
whole-cell destruction effect as well. Unlike automatic cleanup, an
explicit call requires occupancy even when the destructor body is
empty. In the compiled custody control both paths infer the same
consumption relation from an owning input. Duplicating the explicit
call makes the reference checker reject it and the experimental
relation ceases to match successful consumption.

The decision lowerer now interprets a checked whole-local replacement
plan by moving into its private prepared cell, applying the selected
cleanup, and moving into the destination. Each step reuses the
ordinary custody operations. The compiled `replace_owner` control
requires both input owners and an empty output. Its only normal
exit has both inputs consumed and the output owned, and native
execution confirms that the second value survives. Indirect
replacement and effectful destructor bodies remain unsupported.

Checked pointer replacement now accepts an exact whole-cell destination.
The graph lowerer checks the observed destination before preparing the
replacement, then uses that captured cell for cleanup and commit.
The compiled indirect replacement through a local reference has the
same custody rows as the direct replacement. This fragment retires
affected observations and does not yet renew the selected handle after
the commit. Projected destinations and effectful destructors remain
outside this experiment.

Pointer replacement now renews the selected observation only after
commit. The compiled indirect control moves the new owner through
that renewed handle. Adding a second borrow before the replacement
and moving through it instead makes the experimental relation have
no normal return on the valid owning inputs. The reference checker
reports that the second borrow depends on a root that has ended.

The saved-alias negative control is checked in as
`plan/safety_repros/decision_custody_stale`. Run both custody
modules with `frontend-benchmark <module> --finite-graph 1`.
For the two-owned entry, the selected-reference case reports
`returns=10 violates=false` and the stale-reference case reports
`returns=0 violates=true`. The violation column distinguishes an
invalid execution from a path with no normal return for other reasons.

The compiled `loop_owner` control exercises a real graph backedge.
A private Boolean guard allows zero or one iteration. The body moves
an owner out through a fresh address and writes it back before
clearing the guard. The published relation preserves the input
guard and consumes the input owner into the empty output for both
guard valuations. The benchmark allocated 324 decision nodes while
inferring the relation, including transient nodes. This shows
convergence on one compiled custody loop; its guard bounds the
concrete iteration count and does not represent collection growth.

The multi-iteration custody control keeps a second private Boolean
to execute two iterations when enabled. Compared with the one-step
version, inference allocates 480 rather than 324 decision nodes,
including intermediate formulas. Both publish nine reachable nodes
across the return and violation predicates. The eight public rows
and the native behavior agree. The measurement shows the effect of
hiding two local loop-control bits on this finite example. It does
not establish a bound for unbounded collection loops or compare
whole-compiler memory.

The compiled outcome module now also exercises recursive summary
inference. `claim_recursive` enters its base case when the referent
is true and otherwise makes one write before forwarding a recursive
call on the same cell. All four enumerated public entry rows reach
only the accepted tag with a true referent. The result retains two
decision nodes and does not read the old result coordinate. Native
execution exercises the recursive path. This fixture checks a real
recursive call and its mutation, with at most one recursive step.

The graph now lowers the registered two-argument opaque move when
both operands resolve to exact tracked custody cells. It uses the
ordinary transfer, including occupancy, authority and observation
retirement. The test removes primitive identity from the same call
and verifies that it no longer receives this effect. The
storage-aware move still needs a domain contract for retained
dependencies and is outside this lowering.

The decision algebra can retain a value's may-dependency in a
domain coordinate independently of cleanup custody. A new test
composes custody transfer, dependency retention and a later
relocation that requires absence of a dependency on the old
backing. It checks all 16 entries. A body that transfers custody
but omits retention fails the same domain contract. The model
tracks one dependency atom; binding such atoms to real storage
generations and deriving retention from graph calls remain open.

A registered storage-aware insertion can now lower when an explicit
graph-side projection connects its anchor, exact slot and moved
value to a dependency coordinate. It composes retention after the
custody move and refuses a call without matching evidence. The graph
regression compares the full relation against the elementary
composition. The projection must establish anchor validity and
stable membership; it does not infer these from pointer type or
from the fact that a domain is nonempty. The collection still
needs to prove the projection from its allocation and slot contracts.

An insertion projection describes the complete tracked dependency
set for its slot, including the empty set when independently proved.
The lowerer rejects competing projections for the same operands and
keeps value and domain coordinates disjoint, so retention uses the
entry dependencies regardless of composition order. The graph test
compares two retained atoms against the opposite ordering of their
elementary transfers.

Dependency retention now builds one simultaneous update per
insertion. Contributions to the same coordinate are disjoined
before constructing the relation, so the graph composes one
retention relation rather than one per atom. The graph regression
matches the batched relation against serial accumulation, including
two contributions to one domain coordinate and a third contribution
to a different coordinate. This reduces the number of compositions;
runtime and memory savings on real collection code remain unmeasured.

The standalone transformer benchmark now compares
`retention_batched` and `retention_serial` in ReleaseFast.
Each synthetic pair is adjacent in the frame and contributes to a
different domain coordinate. One run per mode yielded:

| Dependency pairs | Batched time | Serial time | Batched arena | Serial arena | Reachable nodes, both |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 8 | 0.095 ms | 0.305 ms | 46,464 B | 102,042 B | 48 |
| 32 | 0.296 ms | 3.309 ms | 108,450 B | 1,633,842 B | 192 |
| 64 | 0.568 ms | 13.355 ms | 224,278 B | 6,159,270 B | 384 |

These timings cover construction, including scratch allocation.
The arena column is capacity, not peak RSS. Publication occupies
the same arena capacity for both modes at each width. At 64 pairs
the two modes interned 1,447 and 25,450 nodes respectively. The
measurement isolates avoided intermediate relational products with
a favorable coordinate order. It does not establish collection
compile time or the behavior of a strongly connected footprint.

`retention_split_order` performs the same batched updates with all
value coordinates preceding all domain coordinates. The following
ReleaseFast runs use identical dependency pairs up to renaming:

| Pairs | Adjacent retained nodes | Split retained nodes | Adjacent construction | Split construction |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 24 | 90 | 0.062 ms | 0.133 ms |
| 8 | 48 | 1,530 | 0.085 ms | 1.546 ms |
| 10 | 60 | 6,138 | 0.107 ms | 6.067 ms |
| 12 | 72 | 24,570 | 0.126 ms | 23.230 ms |

Split order reached about 20.5 MB of working arena capacity at 12
pairs. Batching limits redundant relational products, while the
published monolithic relation can still be exponentially sensitive
to ordering. This comparison supports preserving independent
components through composition or selecting order by dependency
structure. The experiment does not measure connected components
of a real collection.

`retention_factored` keeps the same split coordinate order but
publishes each independent pair in a two-coordinate product factor.
A small regression materializes the product and checks exact
equality with the monolithic relation. In ReleaseFast the product
retained 72 decision nodes at 12 pairs, against 24,570 for the
split monolithic relation, and took 0.118 ms to build. At 64 pairs
the product retained 384 nodes and took 0.492 ms with 171,644 B
working arena capacity. These runs establish that the representation
can avoid the ordering penalty for proved-disjoint pairs. The
benchmark supplies independence explicitly; graph lowering has
yet to derive or preserve these factors through collection calls.

The factored retention constructor now derives components from
shared source and destination coordinates. It builds each component
as one simultaneous update. A shared coordinate can connect two
previously independent groups, and even then all contributions
use entry values. Tests materialize both disconnected and connected
examples and compare them with the full simultaneous relation.
The revised 64-pair benchmark derived 64 factors and retained
384 nodes in 0.278 ms with 192,288 B of working arena capacity
in one ReleaseFast run. The graph still needs to carry the
components across calls without materializing the product.

Products can now rebase into a caller frame for further symbolic
composition. Each factor and the violation predicate use the
same phased coordinate mapping, without expanding the mapping
into three copies or materializing their conjunction. The graph
call path still uses monolithic relations. The product regression
compares rebasing and subsequent composition against monolithic
instantiation and rejects a noninjective mapping.

Direct graph calls can consume a supplied factored summary. They
rebase its factors and apply them individually to the symbolic
caller, evaluating the callee's violation predicate against the
original call entry. The graph regression checks exact equality
with a monolithic choice-result call. The product regression also
checks the case with simultaneous possible returns and failures.
The caller still stores a monolithic relation, so intermediate or
final caller relations can grow. Inference does not yet publish
products for the collection bodies automatically.

The split-order call benchmark composes two invocations of the same
retention effect. The full mode constructs a monolithic callee
and composes it with itself. Mixed mode publishes a factored callee
and uses the graph call path's symbolic application to a monolithic
caller. Factored mode keeps both caller and callee as products.
The benchmark checks idempotence in the two monolithic result modes.

| Pairs | Caller and callee representation | Construction | Working arena | Retained decision nodes |
| ---: | --- | ---: | ---: | ---: |
| 8 | Full | 1.284 ms | 1,094,916 B | 1,530 |
| 8 | Mixed | 3.186 ms | 634,200 B | 1,530 |
| 8 | Factored | 0.125 ms | 46,826 B | 48 |
| 10 | Full | 8.414 ms | 4,910,428 B | 6,138 |
| 10 | Mixed | 19.551 ms | 2,471,192 B | 6,138 |
| 10 | Factored | 0.132 ms | 47,866 B | 60 |

These are single ReleaseFast runs, including callee construction
and both applications. They show that the mixed graph path does
not preserve the output size advantage and can be slower despite
using less construction arena capacity. For this workload,
component independence must survive in the caller. The benchmark
has no correlated control-flow joins and cannot yet predict
performance on a collection body.

Product joins now retain exact common factors and join the remaining
relations over the union of their footprints. Joining the changed
cells one by one would lose branch correlations. The regression
joins two branches that write different but correlated bits,
with unchanged retention on a separate pair and a possible
violation in one branch. It compares the result with the full
relation and checks idempotence. This exact reduction still
materializes all differences together and is not wired into the
graph worklist.

Product coverage now compares meanings across partitions. It checks
entry violations independently, then proves each required factor
using only intersecting incoming factors and the implicit identity
on untouched cells. A nonreturning incoming factor makes return
containment vacuous. The loop regression stops when its current
product covers an additional iteration, even after join merges
the two independent body factors. It agrees with the monolithic
closure. The graph worklist still uses the monolithic domain.

The experimental Semantic Graph worklist now carries products,
including across direct calls supplied with factored summaries.
Primitive updates derive their factor footprint from the cells used
by the normal-return guard and the simultaneous update. The violation
predicate travels separately and is pulled back through the incoming
product. Storage moves use the same custody transformer as the
monolithic reference, while opaque retention derives its independent
components from shared coordinates. The opaque move-in regression
publishes two factors and checks equality with the serial monolithic
relation, including entry obligations.

The worklist uses semantic coverage at each edge. Callee-local
publication projects private cells independently in each factor and
copies the remaining footprints out of the worklist arena. The
relation-returning compatibility entry point materializes only at
publication. Region and position evidence is still explicit, so
this path cannot yet infer the library contract for DynamicArray.

Recursive group inference now starts from an empty return relation
and propagates factored summaries in member-local coordinates. A
member is reevaluated when a callee gains normal outcomes or entry
violations, using the same semantic coverage as the loop worklist.
The mutual recursion regression checks different coordinate
orders and a cycle with no base case. Only the compatibility API
materializes the final summaries. The group retains intermediate
decision nodes until the context is released, so the size of the
published product does not bound peak memory.

The compiled `decision_outcome` module was rerun with one frontend
worker in Debug. All four entries of `claim_recursive` still give the
single accepted row with no violation. The compatibility relation
retains two decision nodes. The initial nonreturning approximation
has no output frame, so it cannot read an overwritten result cell
through implicit identity. Its separate violation predicate can
still read entry cells. The product regression checks both cases.

Contract refinement can now compare the inferred and promised
factored effects directly. It checks all reachable violations
against admission, then composes an entry filter with the body and
checks containment of the resulting returns. The opaque insertion
graph test composes a custody postcondition with a separate
dependency postcondition. It rejects a body that leaves the
destination empty and a declaration that admits entries on which
the move would fail. This checks the generic slot effect given
explicit region evidence. Establishing that a library's checked
position denotes that slot remains a separate proof obligation.

Checked publication turns the declaration into a callable product
only after the inferred implementation refines it. The entry guard
restricts normal returns and becomes an ordered caller obligation.
A graph call test rebases the published contract and checks the
result correlation and rejected entries. The opaque slot test also
checks that the published effect agrees with the primitive
composition and that a body that bypasses insertion cannot publish
the contract.

A checked exact slot can now supply read-only custody observations.
The graph interprets the registered read_reference operation as a
copy of its input observation, retaining its target and validity.
Resource moves, replacement and destruction still require a
writable target. A fresh read-only observation of a refilled slot
succeeds, while converting a stale mutable observation of the same
slot fails. This covers the conversion used by the owning array
element accessor once the slot selection itself is proved.

A factored transformer can also prove a predicate on every normal
exit from admitted entries. It composes the predicate as an exit
obligation, so dependence on the result is pulled back by the same
algorithm as a subsequent call. This includes failures on
intermediate paths, even when the final state would meet the
predicate. The opaque insertion graph test uses that operation to
prove that exposing a selected slot after insertion preserves the
implication from visibility to occupancy. Exposing it without
insertion or observing it before insertion fails. Visibility is
an explicit Boolean coordinate in this experiment. The translation
from a concrete library's arithmetic guards and updates to that
coordinate remains to be proved.

The graph prototype now translates primitive comparisons of
explicitly modeled immutable unsigned inputs and typed literals
to the existing decision predicates. Input bits are exact for
the target width and are interleaved by significance so comparing
two symbols does not require a split coordinate order. The graph
regression uses an aborting unsigned range check and enumerates
all 65,536 pairs of byte inputs. Only entries that satisfy the
range check can return. The experiment does not yet model a
mutable field load or arithmetic update, and an in-range
coordinate still needs a separate occupancy proof.

The same scalar coordinates now support assignment to explicitly
modeled mutable bindings. Unsigned addition has the backend's
wrapping semantics. The RHS reads the entry bits and commits all
destination bits simultaneously, with separate read and write
authority obligations. A second exhaustive run checks the normal
return domain after updating the index before a range test,
including wrap from 255 to zero. The scalar test still uses
lexical cells. Aggregate field resolution and the connection
between the index and opaque slot custody remain open.

Scalar snapshots can now name a structural field reached through
an exact live entry borrow. The graph resolves projected reads and
field stores to the same scalar cell, checking mutability and access
authority before the update. The regression substitutes a field
for the lexical counter and checks equality of the entire inferred
relation. Dropping the exact-reference evidence rejects the body.
The current experiment tracks fields of one borrowed record and
excludes overlapping union fields. General call projection and
the proof linking a dynamic index to opaque custody remain open.

Direct call summaries can now export unsigned fields relative to
their formal borrow. Instantiation resolves those fields in the
caller and rebases the whole bit layout through the same mapping
used for the return relation and entry violations. The graph test
infers a callee that updates a borrowed field and then checks a
range. Calling it in differently ordered frames produces equivalent
effects, and overlapping coordinate mappings are rejected. This
path uses an explicit exported field layout and currently supports
calls without a result tag. It does not yet transport occupancy
predicates for dynamic indices.

The scalar graph experiment can capture an immutable local
snapshot of a borrowed field before that field changes. The
regression confirms that an update followed by a range test of
the saved value admits exactly the original in-range entries.
Publication eliminates the private snapshot cells. The first
layout placed the private bits after the public bits and had an
exponential equality relation. The opt-in experiment now interleaves
public and private scalar bits by significance during inference.
Publication existentially projects private coordinates from each
factor and compacts the remaining coordinates, preserving the
public layout used for calls.

The graph regression covers a 64-bit saved field, a wrapping
update and a comparison with a second 64-bit input. It checks
the published guard at boundary values and keeps the published
relation under 8,192 reachable decision nodes. The focused Debug
test, including the exhaustive byte oracle, took 412 ms and used
21 MiB peak RSS in one run. This measures a single graph fragment.
It does not bound the cost of arbitrary arithmetic or a complete
collection body.

The scalar graph experiment now proves an inductive occupancy
step for an arbitrary fixed 64-bit query. The comparison nodes
supply both the visibility guard and equality with the write
index. The field store supplies the wrapping length update. An
explicit projected storage effect transfers custody to the tracked
slot when the indices agree and to untracked storage otherwise.
With an available incoming owner and a nonwrapping increment,
composition proves that the query is below the new limit exactly
when its selected slot is occupied. The graph test also rejects
increasing the limit without insertion and observing during that
gap. This is an induction step, not a closure that enumerates
counter values. The remaining bridge is to derive the projected
storage effect from the real allocation-slot calls in DynamicArray.

The registered opaque move-in can now use a pointwise index
projection. It compares the queried and written indices through
the scalar graph semantics, then uses the ordinary custody move
on equality. On inequality the input owner is consumed and its
observations retire while the queried position stays unchanged.
Domain dependency retention follows either branch. The graph
test checks a byte query against a fixed written position and
proves that only the matching slot gains custody.

The experiment still requires explicit evidence linking the
evaluated destination to its written index. The evidence provider
must also establish vacancy, authority and separation in the
untracked case. This lowering does not infer those premises from
allocation-slot construction or the collection body.

The finite graph benchmark now checks exact immutable unsigned
input forwarding into returned record fields. This verifies the
record construction from the compiled graph, including an output
field selected by its declared name. On the straight-line owning
String collection reproducer it certifies that the specialized
`_trusted_uninit_slot` returns its second argument in `_index`.
It also finds the corresponding address forwarding in
`raw_pointer`. A regression replaces a forwarded value by a
constant and the proof fails. These are scalar identity facts.
They can transport an index through a by-value slot handle, while
the association of that index with the raw address and allocation
generation still needs its own checked evidence.

The opaque-move projection can recover its written index from a
checked allocation-slot establishment. It follows the destination
initializer only when the lexical interval proves the binding
cannot be rewritten or exposed. It resolves the optional index at
the establishment site, where it was evaluated, and requires the
same allocation binding at the consumer. The primitive's runtime
validation supplies the address-to-index relation on normal return.
The benchmark recovers the `slot._index` field expression in the
compiled `_trusted_uninit_write` of the owning String reproducer.

The recovered expression states the selected position. It grants
no liveness or occupancy. The experiment still needs to bind the
by-value input field to caller coordinates and track the resulting
allocation observation through the graph's primitive declaration.

Unsigned field coordinates now also model immutable records
received by value. A structural field read uses the entry
snapshot of the record and the existing scalar interpretation.
The regression replaces the comparison's scalar index input with
a by-value record field and obtains the same 64-bit relation in
the presence of an unrelated borrowed-field update. Mutable
by-value record bindings are rejected by this fragment. This
gives the recovered index expression a representation in the
callee, while substituting it from the caller's record
construction and validating allocation custody are still open.

A direct call can now bind an immutable by-value record's
unsigned fields to the caller's entry values. The call checks
read authority for the argument and proves that the callee
preserves the copied field coordinates before substituting them.
The graph test reuses a factored callee with both a mutable
borrow and a 64-bit by-value index. Its effect equals the
inlined graph relation, and an inconsistent effect that writes
to the copied index is rejected. The current call layout binds
existing immutable arguments. Substitution from a freshly
constructed result record still needs the checked forwarding
fact to be carried at that call site.

The benchmark now composes the established-slot position with
the checked forwarding proof at the caller. It finds that the
specialized `push_assume_capacity` passes the evaluated local
`offset` through the slot constructor to the indexed insertion.
The proof follows the record initializer only when its storage
cannot be rewritten or escape before the consuming call.
The constructor still executes and may have effects. This
experiment certifies its scalar transport without replacing the
constructor with that scalar. The stale-view companion still
reports an ended root in the production checker. A complete
collection proof still has to compose the allocation-generation,
vacancy and custody obligations across these calls.

The established-slot witness now separates the recovered index
from the absence of intervening statement effects. The latter is
certified by adjacency in the same semantic block. It holds in
the compiled `_trusted_uninit_write`. Automatic projected
insertion requires this certificate while still checking the
destination's observation separately. A nonadjacent use may
carry the same index, but needs explicit temporal evidence until
the intervening effects can be analyzed. This is a graph proof
shortcut rather than a restriction on Argi programs.

Projected opaque insertion now requires its observed allocation
generation as a dedicated validity coordinate. The operation checks
it before index selection and transfer, so it applies equally to
the matching and disjoint cases. The coordinate cannot alias the
retained dependency bits or other supplied evidence. Composing
generation retirement before insertion in the graph regression
yields a violation and no normal return for either index branch.
Instantiation still requires the caller to bind this coordinate
to the actual allocation observation.

Direct factored calls can now bind an exported backing-generation
coordinate to the observation carried by an actual reference.
The call rejects missing evidence and a callee that would rewrite
that coordinate. Indexed opaque insertion looks the generation up
by its allocation reference instead of receiving a freestanding
bit. The graph regression carries this observation across a call
alongside a borrowed scalar field and a copied index, and checks
that the caller inherits the stale-generation violation. The
prototype still relies on explicit entry descriptors to associate
references with their observed allocation generations.

#### Serial collection baseline audit

The Debug frontend benchmark now reports production safety time
on both success and rejection. The experimental measurement
still includes its partial graph traversal, not a full alternate
check. One worker and a separate process per entry were used.
The worktree included an unpublished checker edit concerning
execution loans on loop backedges. It was preserved and is not
part of this benchmark change.

| Case | Production verdict | Safety ms | Experimental ms | Proved bodies | Peak RSS KiB |
| --- | --- | ---: | ---: | ---: | ---: |
| DynamicArray growth | Loop nonconvergence | 141.7 | 1.83 | 9/63 | 132768 |
| DynamicArray reserved | Loop nonconvergence | 140.1 | 1.75 | 9/63 | 132640 |
| DynamicArray straight | Accepted | 112.5 | 1.84 | 9/63 | 126880 |
| DynamicArray stale | Ended root | 72.3 | 1.42 | 7/44 | 116256 |
| String growth | Loop nonconvergence | 104.0 | 1.53 | 12/61 | 121504 |
| String straight | Accepted | 76.5 | 1.57 | 12/61 | 116256 |
| String stale | Ended root | 75.0 | 1.55 | 12/57 | 115744 |
| Owning array loop | Loop nonconvergence | 149.2 | 2.19 | 12/88 | 135584 |
| Owning array refreshed loop view | Loop nonconvergence | 154.0 | 2.33 | 12/88 | 136736 |
| Owning array saved loop view | Loop nonconvergence | 158.2 | 2.23 | 12/88 | 137504 |
| Owning array straight | Accepted | 130.1 | 2.21 | 12/88 | 132512 |
| Owning array stale | Ended root | 129.9 | 2.25 | 12/88 | 132512 |
| Local bridge-grow | Loop nonconvergence | 139.2 | 3.71 | 9/63 | 132768 |
| Local bridge-capacity | Loop nonconvergence | 140.6 | 1.84 | 9/63 | 132640 |
| Local bridge-straight | Accepted | 113.0 | 1.79 | 9/63 | 126880 |

Peak RSS covers both phases and the frontend. The original bridge
comparison now reproduces as nonconvergence in both loop cases,
with the straight-line case accepted. The refreshed and stale loop
companions both hit that limit. The experimental body counts are
the same for the owning array controls and do not justify using
the experimental timing as a replacement cost or verdict.

The independent effect DAG publisher was measured again after adding
Boolean result transport. In Debug with one frontend worker, the
three bridge fixtures each inferred four of 63 reachable, nonprimitive
bodies. The refined classification for growth identifies 46 rejected
result types and 13 unsupported bodies. The production checker still
reports nonconvergence for growth and reserved capacity. Straight-line
growth builds and executes successfully. The checked-in
`29X_dynamic_array_growth_invalidates_old_alias` fixture still reports
an ended root. These measurements include the unpublished loop
execution-loan edit in the production checker.

Backing observations can now be keyed by a field of an exact
borrowed record. Direct calls resolve a passed field address to
that projection and substitute its observed generation. They
require access to the borrowed base and reject a callee that
interprets the placeholder whole-argument coordinate as a cell.
The graph regression rejects supplying a whole-record observation
for a field address. In the compiled owning String reproducer,
the benchmark identifies the projected backing as field zero of
the `self` borrow in `push_assume_capacity`, alongside the
forwarded `offset`. It does not yet infer the observed generation
or the collection-wide custody invariant from that path.

An exported backing observation may now be retired by a callee.
The instantiator checks that no normal outcome turns an invalid
entry observation into a live one. The graph regression retires
a projected backing in one call, then observes it through a
second call. The composition produces an unconditional violation
and no normal return. A callee that revives the caller's saved
coordinate is rejected at instantiation. This tests temporal
transport between calls. Lowering the collection's concrete
destruction and reinitialization into these effects remains open.

The graph interpreter now derives the lifecycle effect of
`_invalidate_dynamic_array_shape` and `_invalidate_string` in the
compiled owning String reproducer. It resolves the borrowed field,
executes the selected empty destructor, and interprets the shared
verified replacement plan when preparation is a closed value and
cleanup is empty. Current initialization is a separate coordinate
from the caller's saved validity. The benchmark verifies that the
body returns exactly for an initialized entry and always leaves
the field initialized and its old generation retired. The entry
projection is still supplied explicitly. This proves the two
invalidation helper bodies, while composition with the complete
insertion and growth path remains pending.

Direct calls can now bind the complete lifecycle effect of a
projected field on a borrowed record. The mapping treats saved
validity and current initialization as separate coordinates.
The callee may retire the saved validity and reinitialize storage.
It may not read or write the placeholder coordinate for the
record as a whole when using a projected lifecycle layout. The
call regression proves the retirement and reinitialization on
normal return and rejects an uninitialized entry. The compiled
helper summaries can use this layout. The benchmark does not yet
compose the full compiled append body.

The benchmark applies each inferred lifecycle summary at the
actual compiled call statement. The call experiment uses the
same graph transfer and worklist, with explicit state at that
point and a different caller coordinate layout. It verifies
`push_assume_capacity` calling `_invalidate_dynamic_array_shape`
and `_string_set_byte` calling `_invalidate_string`. Both calls
retire the old observation and restore current initialization.
This establishes real interprocedural composition of the
invalidation effects. The earlier insertion and subsequent
length update are outside this call-site measurement.

The compiled caller audit now composes the invalidation call
with the following pointer assignment to the scalar field.
The same transfer machinery interprets the consecutive effects.
For `push_assume_capacity`, the resulting relation proves that
the saved shape observation is invalid and that the length
equals the captured offset plus one for all normal returns.
The benchmark checks the output bits against an independent
increment expression. The captured offset is supplied at the
start of this suffix. Earlier capacity proof, constructor and
opaque insertion still need to establish the suffix's entry.

The compiled append audit now also interprets the capacity
guard and the following scalar declaration as a graph interval.
The interval uses the ordinary structured control-flow lowerer,
including abort edges. The measured normal-return domain is
exactly length below capacity, which excludes the maximum
unsigned length. The relation also proves that the declaration
captures the entry length. This establishes the arithmetic
premise for the later increment. Constructor and insertion
effects still need to connect this prefix to the verified
invalidation and scalar-update suffix.

The indexed custody transfer can use a pointwise storage cell
without a lexical binding for the element. This form requires the
actual destination's checked establishment to supply its index.
The compiled `_trusted_uninit_write` audit now interprets its
actual opaque move call. With the query selecting the written
index, its normal-return domain requires an owned source, a live
observed backing and an empty slot. It then clears source custody
and establishes resident custody. The benchmark supplies the
allocation observation, the pointwise slot and an empty hidden
dependency projection as input evidence. It checks the move at
its call site, before composing the constructor and append caller
as a whole.

The compiled indexed transfer also requires explicit write authority
for the evaluated destination. The authority coordinate is distinct
from backing validity, occupancy and retained dependencies. It is
checked before selecting the projected branch. The compiled
`_trusted_uninit_write` witness now proves that an otherwise live,
vacant destination with no write authority yields a violation.

For a write outside the tracked point, the transfer now checks and
consumes a vacancy coordinate for the actual destination. The
matching branch continues to check the tracked resident cell.
The graph regression distinguishes the branches even when the
tracked point is vacant and the other destination is occupied.
The compiled matching-index witness remains valid independently
of the other coordinate. This coordinate still requires a checked
caller binding to the evaluated slot.

All indexed insertion projections now require explicit write authority
for the evaluated destination, including when the tracked position
has a lexical binding. The graph regression checks denied authority
on both index branches. It also supplies a fresh owner before
repeating the same disjoint insertion and proves that the second
move fails because the first consumed the destination's vacancy.

The compiled matching-index transfer now publishes a checked
four-coordinate contract after projecting out the descriptor
and index. Admission requires source custody, live backing,
write authority and vacancy. Normal outcomes transfer custody
and frame the other coordinates. Bidirectional coverage checks
that the published contract preserves exactly the normal effects
and entry violations of this projected compiled call. Its cut
point still assumes the evaluated destination is the tracked
position. The constructor and caller must establish that premise.

The compiled transfer contract is also instantiated in a reordered
caller frame and composed with an explicit subsequent observation.
The composition proves live backing and resident custody and retains
the exact entry violation predicate. Binding source and destination
to the same caller coordinate fails the separation check. This
experiment supplies the caller mapping and observation rather than
deriving them from the complete append call site.

The compiled capacity and snapshot prefix now composes with the
invalidation and field-update suffix over shared coordinates.
The result proves that normal returns increment the entry length
and retire the saved shape observation. It also preserves the
abort guard and the initialization requirement at invalidation.
The benchmark composes these two intervals directly. This checks
the bookkeeping around the insertion. The intervening constructor
and ownership transfer remain outside this composed effect.

The compiled append experiment now composes all three checked
effects in their source order: the capacity and snapshot prefix,
the matching-index custody contract, and the invalidation and
length-update suffix. It matches the middle call in the compiled
body and uses the forwarding proof to bind its selected index to
the captured length. The resulting relation checks the exact
return domain and entry violations. Every normal return has
transferred source custody, published the incremented length and
retired the previous shape observation.

This is a conditional proof of the append path. The benchmark
supplies the constructor's normal completion and the destination
backing, vacancy, authority, separation and dependency premises.
It does not infer these from the enclosing collection invariant
or model the growing allocation path. Checker replacement and a
whole-program timing comparison still require those proofs.

Two continuation obligations now exercise the composed compiled
append. A fresh read at the captured index requires current bounds,
resident custody and live backing. It introduces no new violation.
A read through the saved shape-dependent view fails on every normal
outcome of append. These are observation predicates in the composed
frame. The public getter and relocation paths are still outside
this experiment.

The fresh-read continuation now uses the range guard inferred from
the compiled read-only element accessor. The benchmark substitutes
the captured index and updated length into that effect and checks
that the guard forwards every normal append outcome. It then checks
resident custody and backing validity as explicit observation
obligations. The accessor's address construction, slot acquisition
and returned reference remain outside this continuation.

The read-only accessor audit now follows the actual returned value
back through the registered read-reference conversion and adjacent
checked slot acquisition. It checks that acquisition uses the same
allocation field as insertion and the same captured input as the
bounds check. The forwarding proof is evaluated at the index capture,
so a mutable local descriptor is not read again after acquisition.
This certifies the selection and read-only conversion path. The
continuation still supplies the occupancy and backing obligations
explicitly and does not infer the public getter or relocation.

The graph interpreter now handles the registered opaque relocation
at a cut point with two exact storage coordinates. It resolves
both operands through checked slot acquisition and requires both
observed backings, authority, relocatability, occupied source and
vacant destination. The compiled owning String reproducer checks
the normal-return domain, entry violations and custody transfer
of the actual `_trusted_uninit_relocate` call. Slot separation
and the binding of the custody and relocatability coordinates are
explicit premises. This local effect does not yet transport hidden
dependency sets or prove the `ensure_capacity` loop, the disposal
of its old allocation or the publication of the new one.

Opaque relocation now composes custody with the same dependency
retention used by insertion. The compiled relocation audit supplies
a dependency projection and verifies that the destination retains
the union of its entry dependencies and those contributed by the
moved value. The source domain remains conservative until it is
certified empty. Deriving that certificate and proving relocation
over the entire populated range are still pending.

A continuation of the compiled opaque relocation now retires the
source backing and checks both observations. The fresh destination
read has exactly the admitted return domain of relocation and adds
no violation. The old backing read fails on every normal relocation
outcome. Retirement is supplied as a separate transformer here.
The loop still needs to prove that all source slots have been moved
before this retirement is allowed.

The compiled growth audit now follows both relocation slot
descriptors through their constructors to the cursor binding
used by the loop guard in `_grow_dynamic_array`. Explicit
scalar arguments retain their forwarding proof when unrelated
assumed arguments are present. This identifies the two operand
expressions. A loop proof must still establish cursor stability
between captures, bounds at the relocation call and conservation
of custody across the complete range.

The compiled relocation audit now checks stability from the loop
guard through both index captures. It uses the reachable local
body nodes to check that the native scalar cursor has no address
and checks that its assignments occur only after the relocation
call. This excludes mutation through the descriptor constructors
or through an intervening local assignment. The audit still needs
an inductive custody proof over all iterations.

The relocation audit now checks an inductive custody step for an
arbitrary in-range index. It composes the compiled move for the
matching cursor with the compiled scalar assignment that advances
the cursor. The invariant requires indices below the cursor to
be owned by the destination and the remaining indices by the
source. The benchmark proves preservation at target integer width
and rejects advancing without the matching transfer. This is a
projected induction step. The initial layout, stable range bound,
candidate allocation admission, nonmatching slot effects and
retirement after loop exit still need to be connected to the
complete compiled growth body.

The pointwise relocation experiment now checks the zero-cursor
base and the exit implication. The actual cursor initializer is
zero, initial source custody implies the pointwise invariant,
and the compiled increment cannot pass the supplied upper bound
under the strict loop guard. The invariant and the exit guard
imply that an arbitrary in-range position is empty in the source
and owned in the destination. The same retirement obligation
fails at initialization for a nonempty range. This proof uses a
stable bound and supplies the initial occupancy and the exact
slot mapping. The compiled allocation and release operations
still need to establish and consume those premises.

The pointwise relocation check now interprets the actual compiled
loop guard with the same graph transfer semantics used for other
condition edges. It binds its borrowed limit to the invariant's
coordinate, checks the exact admission relation, and composes the
taken edge before custody transfer and cursor advancement. This
checks the bound at the header. Preservation of the corresponding
borrowed field across the complete loop and actual allocation
release still require separate evidence.

The compiled projected iteration now also proves progress. Its
admission predicate is satisfiable, every admitted entry has a
normal outcome, and every such outcome advances the cursor strictly
without exceeding the entry bound. Together with the checked exit
implication this excludes stalled or wrapping iterates in the
projected model. The result remains conditional on preserving the
bound and the allocation premises across real iterations.

The growth audit now checks that the compiled loop's false edge
reaches a selected destructor for the same borrowed allocation
field used as the relocation source. In the projected frame, a
release requires live backing and empty source custody. It follows
from the exit invariant, retires the old backing and preserves
destination custody. Both early and repeated release fail. The
destructor's identity and operand come from the compiled graph.
Its release semantics remain an explicit model at this cut point.

A focused timer now measures the compiled projected relocation
induction, including scalar guard and increment lowering, rebasing,
composition and the implication checks. In three serial Debug
runs of `array_owned_strings_straight`, this section took
527.0–537.1 ms and added 209,908 decision nodes. Only 6,021
nodes were reachable from the materialized iteration relation.
The projection arena grew by 25,200 bytes. Decision nodes and
decision caches are allocated separately from that arena.

The production safety phase of the same runs took 130.0–131.0 ms.
Whole-process peak RSS, including both phases and all other audits,
was 216,796–216,804 KiB. A local execution-loan checker edit was
present as in the previous audit. These are measurements of
different scopes. The large gap between allocated and reachable
nodes motivates measuring transient decision allocations when
comparing representations for native-width scalar relations.

Factored return-domain queries now conjoin the entry domains
already computed for each disjoint factor. The compiled relocation
guard and the relocation and append continuations use this path
where they only need entry feasibility. In three matching Debug
runs, the relocation proof took 520.0–525.4 ms, allocated 209,652
nodes and retained the same 6,021 nodes in the materialized
iteration. Peak whole-process RSS was 216,364–216,492 KiB.
This removes 256 decisions in this workload. Most of the cost
remains in construction and checks of correlated scalar effects.

The progress implication now uses the compiled scalar update on
its own footprint. The preceding projected guard and relocation
frame the cursor, while the whole composed iteration is still
checked for feasibility and preservation of custody. The
materialized whole relation is now produced after proof timing,
solely to preserve the historical size measurement.

Three matching Debug runs took 453.8–457.1 ms for the proof and
allocated 204,650 decisions before the reporting materialization.
The reported relation retains the same 6,021 nodes. End-to-end
time (1.97–2.00 s) and peak RSS (216,548 KiB) were essentially
unchanged. The lower proof number includes excluding the reporting
materialization, so it is not a like-for-like process speedup.

Invariant checking now reuses the violation pullback from ordinary
composition and intersects its result with admission. It avoids
building and composing an admission transition. The check retains
earlier body violations as well as postcondition failures on
normal outcomes. In three like-for-like Debug runs the relocation
proof took 379.3–381.9 ms, down from 453.8–457.1 ms, with 193,782
new decisions instead of 204,650. The iteration relation still
retains 6,021 nodes. Whole-process peak RSS was 206,312–206,692 KiB
and includes the production checker and reporting materialization.

The compiled growth exit also links the relocation destination to
the published allocation. The verified replacement plan writes to
the same borrowed record that supplied the source allocation. Its
prepared record moves the relocation's destination owner into that
same field after the release call and an intervening call. This
checks the storage identities and ownership operand of publication.
The release, intervening invalidation and whole-record replacement
still need to be composed as effects to verify the complete exit.

The exit audit now infers the lifecycle effect of the actual call
following release and composes it with projected allocation retirement.
The call receives the same borrowed record, and the inferred lifecycle
projection is a different field from the allocation. The composition
retires the old allocation and shape observations separately while
preserving destination custody and current shape initialization.
Allocation release remains modeled at the cut point. The verified
replacement operand is not yet interpreted as an installing effect.

The growth exit composition now includes a projected publication
effect once the verified replacement binds the destination owner
to the published field. Release consumes the field's old owner,
and the ordinary custody move transfers the candidate owner into
that field. The proof checks that the candidate is consumed, the
installed owner and its backing remain live, destination element
custody survives, and both old observations stay retired. An
attempt to install before the old owner has been released fails.

This is a projection of the compiled success exit. It supplies
the allocation authority and owner coordinates and models only
the ownership-bearing field of the replacement. It leaves
allocator dispatch, the other field effects and the error path
outside this proof.

The compiled growth audit now inspects the allocation-result
switch. The success arm contains the relocation loop. The error
arm consists of one assignment forwarding the moved error payload
to the function result, with matching payload type across the
two distinct choice types. There are no collection mutations
inside that arm. This establishes the arm-local effect. Preserving
the collection across the allocator invocation that precedes the
switch still requires its contract and the caller binding.

The production access-footprint audit now prints the allocation
wrappers separately. In the owning String reproducer both
`allocate` and `allocate_bytes` report unknown access, with zero
explicit input writes and zero recorded global accesses. The
owning growth helper also reports unknown access. The allocator
contract declares ownership and dependencies on success and has
an error outcome, but declares no access bound on either.
The empty recorded write set is therefore insufficient to frame
collection storage across allocation failure. The compiled error
arm only establishes preservation starting after the call.

A copied core and benchmark executable were used to try two
allocator access bounds against the owning String reproducer.
Both `writes(self)` and `no_access()` were rejected at the
GeneralPurposeAllocator virtual conformance as unknown or global
memory effects. With `writes(self)`, the receiver dispatch was
visible in the `allocate_bytes` access summary, but the concrete
method still had unknown access, three input writes, one indirect
or backing access, and no recorded global access. The typed
`allocate` wrapper also retained unknown access. This gives
two distinct boundaries to resolve before using a frame rule
across allocation failure. The experiment did not change core.

An always-failing provider separates concrete effects from the
wrapper's conservative approximation. Run the copied benchmark from
the directory containing the copied core. The development fallback
resolves `core` against the working directory. Earlier runs from
the repository root instead used the repository core, so they did
not test the contract edits or the metadata ablation.

With the copied `writes(self)` contract, the provider summary has no
unknown access or writes. Both calls to `allocate_bytes` have known
access. The direct binding records no input write, while the
Virtual binding records one write to its receiver region. The copied
`no_access()` declaration removes that write from the Virtual wrapper.
The typed `allocate#(String)` summary remains unknown with either
binding. Removing only the metadata preparation call from the copied
core makes the typed summary known in the direct case. A second
control that replaces the typed wrapper with a direct return of
`allocate_bytes` also has known access. These are compiler-analysis
ablations and were restored after measurement.

The native metadata primitive reads the receipt and initializes its
reserved backing prefix. Any future footprint for it must describe
that backing write independently of a write to the receipt's own
slot. A proof that composes only the allocator's error outcome should
have no metadata preparation effect because that operation is reached
only from the successful allocation arm. This motivates keeping
footprints tied to composed outcomes and preserving intermediate
violations on the paths that produce them.

The compiled error-arm audit now follows the switch scrutinee's
result projection back to its call. Its producer ID matches the
typed `allocate` summary in the footprint audit on the same owning
String reproducer. That exact summary reports unknown access. The
forwarding proof establishes preservation within the arm, while the
allocator call still requires outcome-specific evidence before the
preservation proof can cross the call.

A concrete page allocator provides a real bounded-dispatch control.
In a copied core, the owning String reproducer constructs
`PageAllocator(.memory = system.memory)` and erases its borrow as
`Virtual#(Allocator)`. The concrete method has known read-only input
access, but `writes(self)` fails conformance because the method
follows the receiver's stored Memory reference. A named region
mapped to `region(self.memory)`, with separate `reads(self)` and
`reads(self.pages)` clauses, passes conformance and the compiled
growth audit. The other bundled implementations require mappings
syntactically and used `region(self)` in this control. The run
exercises the PageAllocator implementation.

The byte wrapper retains the two declared reads and no writes.
The typed String wrapper retains those reads and unknown access.
Removing only metadata preparation from the copied core makes
the typed wrapper's access known with those same two reads. This
ablation confirms the boundary on a provider that can return a
real allocation, in addition to the earlier always-failing
provider control. The copied edits were restored. The footprint
is about memory access. Its read-only bound alone cannot prove
preservation of custody or freshness of an allocation on return.

The footprint audit also reports custody facts on each returned
variant. In the owning String reproducer, the concrete general
purpose allocator's success payload records one fresh root and
exact backing ownership. Both `allocate_bytes` and typed `allocate`
record a fresh root and a cleanup obligation on success, but lack
exact backing ownership. Their error payloads record neither.
The result follows the virtual output builder: `owns(result)`
on a destructible payload grants cleanup and a logical fresh root.
It does not authenticate the physical backing selected by the
receipt. A metadata write therefore needs an additional verified
backing relation before it can be framed as a write through a
fresh, disjoint allocation. The existing audit reports that gap
without changing the contract or backend semantics.

A direct-versus-erased PageAllocator comparison exposes a second
loss of exact backing evidence. With a direct provider, its method
and `allocate_bytes` both retain exact backing on success, but the
typed wrapper loses it. Erasing the same provider loses the fact
already at `allocate_bytes`.

The direct case reduces to a single early return in a copied,
unbounded core. The typed wrapper returns out-of-memory for
`count == 0` and otherwise calls `allocate_bytes`. Directly
forwarding its result preserves exact backing. Matching the result
and reconstructing each variant from the moved payload loses exact
backing when the early error return is present. Without the early
return, the forwarding match preserves it. All three reduced
controls pass the reference checker. No metadata primitive or
typed receipt transformation is needed for this precision loss.
This isolates a test for the shared semantics: forwarding a tagged
value and unpacking then repacking its unchanged payload must
preserve the same conditional custody relation.

The same discrepancy is reproducible against unmodified core with
`plan/safety_repros/allocation_outcome_forwarding`. Run the frontend
benchmark with `--safety-footprint 1`. Both wrappers have a known
input footprint and the success payload owns one fresh root.
Only `allocate_forwarded` retains exact backing on success. The
ordinary output visitor merges a returning branch's value into its
fallthrough approximation. A subsequent match can carry that
approximation into every arm. The reproducer isolates this boundary
without requiring a change to the allocator contract.

Temporary instrumentation at output publication distinguishes the two
flows on this reproducer. The capability flow, which accounts for
early returns separately from fallthrough, reports exact backing
ownership on the repacked success outcome. Its singleton root
matches the root in the ordinary output approximation exactly.
The discrepancy is therefore in control-flow handling, rather than
allocation-site rebasing or generation identity. The instrumentation
was removed after measurement.

Do not promote backing evidence from the capability overlay merely
because the root matches. That analysis tracks capability uses and
can include non-returning paths in its exit accumulator. It is not
a proof of the complete returned value after arbitrary effects.
The compositional interpretation should join returning relations
at the function boundary while branches and loop backedges compose
only with their reachable fallthrough relations. This retains the
success payload relation without turning any possible acquisition
into definite backing ownership.

The finite-graph benchmark now interprets the compiled `match` in
`allocate_repacked` from an explicit cut point after `allocate_bytes`.
For both incoming tags it checks returning feasibility, consumption of
the scrutinee, and the corresponding tag, initialization and custody
of the outgoing value. The match bindings are inferred and projected
out. The plain-data classifier follows the layout and members of
specialized generic records, allowing the bundled error payload to
share the same rules as other value records. The reported proof
starts with an initialized scrutinee whose custody agrees with its
tag and an empty output slot. Allocation, the early return and the
exact physical backing of the result remain outside this fragment.

The match benchmark identifies its compiled producer and composes an
explicit two-outcome custody projection before the match. After hiding
the temporary result, mutual coverage shows that the repacking effect
is equivalent to publishing the same projected outcome directly. Both
effects retain the violation for an occupied output slot. The measured
producer is `allocate_bytes`. Its modeled result is a premise, and this
composition makes no claim about accesses, freshness, or violations
inside the allocator itself.

The outcome benchmark measures product inference before materializing
relations for display. Three serial Debug runs measured 647–682 µs,
81,133 requested bytes and 49 interned decision nodes for the six
members of `decision_outcome`. The four members of
`allocation_outcome_forwarding` took 1,197–1,241 µs, requested
57,744 bytes and interned 102 nodes. These bytes are cumulative
successful allocation requests during inference. They include
temporary work and are distinct from retained summaries.

Whole-process peak RSS was 93,512–93,824 KiB and 112,000–112,064 KiB
respectively, including the reference frontend and other experiments.
The owning String array reproducer peaked at 215,872 KiB in each
run and produced no outcome-group inference measurement. Its
fragment experiments and reference acceptance do not establish
whole-collection coverage or a comparable inference cost.

The allocation establishment registry now names the source of the
acquisition identity explicitly. The concrete checker and symbolic
output inference use that same input. Establishment can mint a new
owner lifetime while still retaining the consumed input's identity
in observations of the backing. An owner root alone therefore
cannot supply the physical separation premise needed to frame an
opaque write. A compositional region effect must use acquisition
identity or a verified separation relation at the actual call.

#### Whole-program validation boundary

A serial Debug rerun with `frontend-benchmark <case> --finite-graph 1`
gave the following results. Reference safety time comes from the
frontend and the peak covers the full process.

| Case | Reference checker | Reference safety (ms) | Relocation proof (ms) | Peak (KiB) |
| --- | --- | ---: | ---: | ---: |
| `array_owned_strings_straight` | accepted | 131 | 379 | 215948 |
| `array_owned_strings_stale` | ended root | 130 | 378 | 216076 |
| `array_owned_strings_loop_refreshed` | did not converge | 153 | 379 | 220300 |
| `array_owned_strings_loop_saved` | did not converge | 157 | 382 | 221068 |
| `30_dynamic_array_owning_growth_failure_atomic` | accepted | 133 | 377 | 217484 |

All five runs produced the same 195817 interned nodes during the
relocation proof and 6021 reachable iteration nodes. They also
reported the same compiled error-arm property. The shared library
fragment gives the same evidence in every caller. It cannot
distinguish the caller's saved view from a view renewed per iteration.
Neither loop diagnostic establishes whether its caller is safe. The
failure-atomic case establishes an unchanged collection inside the
error arm at the post-call cut point. It gives no compositional
guarantee over the allocation call itself.

The first composition boundary to close is the complete allocation
call. Its outcome relation must carry the acquisition's origin,
authority to prepare the returned backing and the provider's memory
footprint. The successful relocation and failure continuations can
then consume the same published effect. Report whole-collection
coverage only when that effect is inferred or contract-verified and
the caller loop closes using the resulting summary. The table
compares costs of different amounts of analysis.

Five paired serial Debug runs of `allocation_outcome_forwarding`
compared sparse rebasing before and after projection reuse
(`ead1ba2b6`). Both binaries used the same compiler sources apart
from that change and the same installed core. Every reported result
row agreed. Inference medians were 5078 µs before and 5008 µs after,
with ranges of 4805–5297 µs and 4874–5256 µs respectively. Both
requested 270954 bytes and interned 981 decisions in every run.
Whole-process peak RSS ranged from 112160 to 112292 KiB. This case
shows no measurable gain and supplies no reason to prioritize
further tuning of sparse rebasing over collection coverage.


The owning-growth failure fixture also ran through the installed reference
compiler with one frontend worker and exited 0 (0.56 s wall time, 104860 KiB
peak RSS for the CLI and its children). The fixture's second allocation
fails. It checks that length, capacity and the retained element are
unchanged, that the rejected element is destroyed once, and that array
destruction releases the retained element and backing once. This validates
the reference fixture and gives a runtime oracle for later end-to-end
compositional checks.

The relocation benchmark labels separation as an assumption. Its two stable
binding names are coordinates for the fragment, and the graph can contain
aliases under different names. The compositional call boundary needs to
prove that the two observed ranges are disjoint, using the acquisition
origin and range evidence carried through the call. For an unresolved
provider, separation needs a checked contract or must remain an unresolved
obligation. This also keeps error continuations independent of the success
arm's acquisition and authority.

The reference summaries distinguish physical acquisition from a fresh owner
in the real collection cases. In a serial `--safety-footprint 1` run, the
successful concrete allocator outcome in
`30_dynamic_array_owning_growth_failure_atomic` carried one acquired
origin on the backing observation. The successful `allocate` and
`allocate_bytes` wrappers carried a fresh owner root but no acquisition
origin on that observation. In `array_owned_strings_straight` even the
reachable concrete provider's success observed its fresh owner without
publishing an acquisition origin. The error outcomes carried neither.

The direct and erased call boundaries therefore need different evidence.
A verified provider can return an acquisition-backed region directly.
A provider that carves several live regions from one backing needs to
prove disjoint subranges, since those regions can share the same origin.
The erased contract needs a guarantee that covers both implementations
before its caller can discharge the relocation obligation. Counting
acquisition origins alone cannot establish that guarantee.

Three paired serial Debug runs of `array_owned_strings_straight` with
`--finite-graph 1` compared building both equality and ordering at each
unsigned comparison with building the requested predicate only. Median
relocation proof time was 391388 µs before and 376363 µs after. The
relocation proof interned 195878 and 189754 decision nodes respectively,
with 6027 reachable iteration nodes in both. Median whole-process RSS
was 215684 and 207240 KiB. The compiled relocation checks, including
the assumed separation, agreed. These costs describe the conditional
fragment and the full benchmark process, respectively.

#### Checked byte ranges as a composition boundary

Opaque slot relocation now checks disjointness of the already bounded byte
ranges at runtime. The shared check orders the two starts and compares
the distance with the length of the earlier range. It uses no end-address
addition. This covers partial overlap as well as equal addresses and works
for slots in the same reservation. Empty byte ranges establish no
separation of logical slots. The existing occupancy, generation, authority
and owner-dependency obligations still apply.

The useful summary of such a check is separation on normal return for the
two evaluated range snapshots. The failure path aborts and carries no
separation guarantee. The certificate should remain attached to those
snapshots across forwarding and joins and require their generations to
be live at the consumer. It establishes separation of the selected bytes.
Releasing a complete reservation still needs evidence about that whole
reservation and its live dependants. A checked slot range supplies neither
initialization nor ownership.

Static bit-vector inference can correlate arbitrary numeric predicates but
allocates decisions for the width and arrangement of the operands. The
existing conditional relocation benchmark still interns 189754 nodes
during the proof and retains 6027 reachable iteration nodes. The new
runtime check uses a bounded number of native comparisons and one
subtraction on any nonempty path. A summary that carries the checked
predicate can avoid encoding the address bits. Its precision is limited
to the certified snapshots, and it may abort on invalid arguments. The
benchmark still assumes separation, so the two costs do not measure
equivalent complete verification. The checker has yet to consume the
runtime guarantee compositionally.

The compiled relocation fragment now composes the checked range call with
the following custody transfer. It records the normal-return guarantee in
a private coordinate keyed to that operation. The coordinate starts false,
is consumed by relocation, and is projected out of the published effect.
The analysis matches the checked operands to the evaluated slot addresses
and element extent. A fragment that starts at relocation without executing
the guard is rejected. Possible guard aborts are conservatively omitted
from the normal-return overapproximation, so the proof of loop progress
is conditional on returning steps.

This removes the supplied separation premise for the two relocated slot
ranges. It still uses independent custody, authority, liveness and
dependency inputs. It does not certify that the complete reservations
are disjoint or establish the safety of the allocation call.

Checking complete reservation separation immediately before relocation
would be too late to establish the safety of the growth path. Typed
allocation prepares companion metadata inside the successful producer
before the caller receives the owner. Any guarantee needed to authorize
those writes must hold before preparation. The release footprint also
uses the private release extent, which can exceed the exposed payload
extent. A proof for two selected element ranges cannot discharge either
of these obligations.

Native metadata preparation writes the prefix from the authenticated
storage base to the payload start. Its runtime bounds checks now reject
wraparound when aligning the reference cells after the cleanup flags,
matching the checked addition on the VM path. These checks certify the
geometry inside one reservation. Publishing a bounded write effect
still requires evidence that the reservation is live and writable,
including separation from any caller storage that must be framed.

The typed allocation guard runs on the successful outcome after the
provider returns and before companion metadata is prepared. To exercise
that boundary, a copy of the installed core passed the new nonempty
receipt twice to the guard. The `28_dynamic_array_owning_growth` fixture
compiled and aborted inside `_require_disjoint_byte_ranges`. The unmodified
bundle ran the same fixture successfully. With the injected guard still
present, `30_dynamic_array_owning_growth_failure_atomic` ran successfully:
the failed request reached the error continuation without invoking the
success-only guard. These runs used one frontend worker.

The guard certifies the union of each receipt's authenticated storage and
declared release extents. A provider can still perform effects before
returning or release a larger physical range, such as a page-rounded
mapping. Its call and cleanup effects need independent bounds. Keep this
separation guarantee on the successful result relative to the evaluated
preserved receipt, and consume it before framing metadata writes or a
subsequent release.

After removing the intermediate typed-result repack, both owning collection
reproducers select the result of `allocate_bytes` directly. The footprint
benchmark follows that resolved call and reports that its allocator
dispatch has no bounded access contract. The success outcome publishes one
owner root and the error outcome publishes none. The unknown access applies
to the call as a whole, including execution before either outcome. The
subsequent separation guard cannot discharge it. An exact receiver can use
a verified implementation footprint when that evidence survives forwarding.
An erased receiver requires a checked footprint that covers each permitted
provider, including any regions reached through its internal state.

The direct and erased PageAllocator controls still differ after
`allocate` began matching `allocate_bytes` directly. In the direct
control, `allocate_bytes` has a known memory footprint and its success
payload publishes one acquisition origin, one fresh owner root and an
exact backing observation. The typed wrapper retains the origin but
loses the exact relation between the observed backing and the owner.
Its access remains unknown. With the same provider erased, the origin
and exact relation are already absent from the byte wrapper. Both controls
were rerun against the installed core with one frontend worker.

These results delimit independent precision losses. Passing a known
provider through typed preparation still needs the exact owner and backing
relation through result reconstruction and projected updates. Once
that is preserved, proving that metadata writes are private also needs
a physical reservation guarantee. Neither can be inferred from the
presence of an origin label alone.

### Allocation proof boundary

The fragment benchmark that assembled the reservation, metadata and
result effects manually has been removed. The prior measurements
describe the retired experiment. The reservation guard still has a
Semantic Graph transfer and compiler unit coverage. Collection coverage
requires an inferred summary that composes through the actual provider
call and survives the success and error paths.

Model physical separation as an acquisition guarantee over live
reservations. Primitive acquisition can establish that guarantee at
its audited boundary. Suballocation must preserve it when carving a
range from a shared reservation. Moves carry the guarantee with the
acquired range, and release ends it. A new owner root, or an origin
label without range evidence, cannot supply the guarantee. Typed
preparation and collection growth can consume it without proving
address arithmetic. Keep the existing runtime check and its
`preserve` argument until the acquisition boundary supplies equivalent
evidence. The current guard cannot justify provider effects that occur
before it runs.

### Local safety assumptions

A trusted operation introduces a typed fact at its source location.
Its assertion has no runtime cost. A false assertion can compromise
memory safety. The checker continues to enforce ordinary access,
lifetime, initialization and custody obligations. The compiler does not
automatically insert a check or assume a missing fact.

A function can run a check, abort on failure, establish a local fact,
and perform the operation that consumes it. The summary describes the
resulting state transition and obligations. Project auxiliary proof
coordinates out before publishing the summary. Projecting an assumption
does not erase its effect on earlier or later operations. In particular,
a later assumption cannot discharge a violation already recorded.

Use evaluated region observations as operands. A later assignment
cannot retarget a saved assumption. Release and extent changes end
evidence for the affected reservation. A join keeps evidence only on
the paths where it holds. Ordinary result provenance, ownership,
authority and lifetime relations remain expressible in summaries.

The allocation guard uses ordinary control flow. It checks both
declared extents against the distance between ordered starts and
retains empty-range behavior. The experimental analysis models both
outcomes of the integer comparisons after checking the operand reads.
The source test uses that guard before introducing a local assumption
and verifies that a forwarding summary retains earlier read obligations
while projecting the separation coordinate. The runtime allocator uses
the guard for validation and currently has no local consumer for a
trusted fact. The byte-range helper used by the earlier opaque
relocation experiment still has its existing registration.

The next end-to-end comparison is a checked relocation that validates
and consumes separation within the same function. The caller should
receive the ordinary relocation effects, including custody transfer and
observation invalidation. Evaluate typed interfaces for reusable evidence
if a real case requires validating once and using the result across
multiple function boundaries.

A source-level control now compiles the owning growth fixture against
an overlay of the existing relocation helper. The overlay checks whole
reservations and consumes a local assumption in the existing opaque
relocation primitive. Inferring the three-statement interval from the
compiled graph transfers custody and rejects relocation without the
local fact. Projecting the interval to its ordinary coordinates keeps
the transfer. This test supplies the entry coordinates for the two
opaque slots and their authority. It does not infer the enclosing
growth loop or change the installed same-reservation relocation path.

The common graph publication step now drops local separation
coordinates by default for both procedures and statement intervals.
Diagnostic analyses can still retain the local frame. The relocation
control consumes the ordinary projected product directly.

#### Serial owning growth comparison

Measured at `29a7017e3` with ReleaseSafe and one frontend worker. The
working tree included a local checker change that moves the pending
execution-loan check to the reachable backedge. The programs in this
comparison do not launch execution loans.

| Program | Baseline safety | Experimental pass | Baseline peak RSS | Combined peak RSS | Experimental bodies accepted |
| --- | ---: | ---: | ---: | ---: | ---: |
| Owning growth | 36.9 ms | 102.1 ms | 126.6 MiB | 167.6 MiB | 19 / 64 |
| Saved alias after growth | 29.7 ms | 127.9 ms | 118.1 MiB | 175.6 MiB | 16 / 65 |
| Atomic growth failure | 37.3 ms | 126.8 ms | 127.5 MiB | 182.6 MiB | 19 / 77 |

These are single process measurements of `frontend-benchmark`, using
`--safety-footprint 1` for the baseline and `--finite-graph 1` for the
combined run. The latter runs the production checker first and includes
the fragment experiments. Peak RSS covers each entire benchmark
process. The finite pass neither fully verified growth nor independently
rejected the saved alias. For the positive growth case it omitted 26
signatures, two frames, 13 actions and four unproved callees. The
relocation induction fragment took 48.2 ms and retained 6,021 reachable
iteration nodes. Allocation and growth still reported unknown access
footprints.

Separate uncached native builds of the positive and atomic-failure
fixtures ran successfully. The negative fixture was rejected at the
saved dereference because its root had ended. The original loop bridge
and the pre-reserved control both failed to converge in the production
checker. The two-push straight-line control compiled and ran.

The finite worklist now counts block visits, edge transfers and header
joins. The graph inference result exposes those counts to callers. The
backedge test exercises a state change at an already visited header.

The owning growth benchmark now reports its relocation fragment as
unsupported. Its frame supplies a live bit for each reservation but
omits the bindings needed to verify receipt read authority. Comparisons
against the earlier fragment timing require restoring equivalent proof
coverage first.

#### Cost attribution and complete coverage

The aggregate finite-graph timer includes independent transformer
probes, repeated observation probes, frame construction, and the
finite edge solver. The benchmark now reports the initial fragment
phase, the full worklist phase, and the observation and edge-solver
subsets of that worklist phase.

A serial Debug run measured the following times in milliseconds.

| Program | Production safety | Fragment phase | Worklist phase | Edge solver within worklist |
| --- | ---: | ---: | ---: | ---: |
| Owning growth | 143.0 | 4.56 | 2.40 | 1.18 |
| Saved alias after growth | 116.2 | 3.90 | 2.44 | 1.17 |
| Atomic growth failure | 144.3 | 4.35 | 2.56 | 1.17 |

Coverage was 19, 16, and 19 accepted bodies respectively. The
relocation fragment was unsupported and the finite pass did not
independently reject the stale alias. The low edge-solver times are
measurements of this partial coverage. The earlier roughly 48 ms
relocation measurement included an induction experiment outside that
solver. Neither set of measurements estimates the cost of a complete
collection proof.

The next comparison should require the same inferred behaviors on both
sides. On successful growth, follow acquisition, transfer of resident
values, retirement of the old observations, and publication of the new
owner. On allocation failure, preserve the entry owner and its
observations. Only count these properties if they come from ordinary
analysis of the compiled body and its callee summaries. Keep occupancy
and reservation provenance as separate facts. Prefer an abstract
partition of resident and vacant storage over bit-blasting cursor
arithmetic. Local trusted facts can justify operations inside a helper;
its summary exports the ordinary safety effects.

Named coverage diagnostics confirm that all three collection controls
exclude the entry point, the specialized growth procedure and its
allocation providers at signature construction. Those bodies never
reach the finite edge solver. Treat that boundary as the first coverage
gap in the whole-program comparison; fragment results measure a separate
path and cannot establish coverage of these bodies.

The finite signature report now identifies the first rejected binding.
Across the three collection controls, growth stops at the virtual
allocator input. The public allocation wrapper stops at its aggregate
reference receiver, and concrete providers stop at the choice holding
the allocation result. The entry point stops at the System record.
These are interface gaps ahead of the relocation and loop transfers.
Passing the virtual allocator alone would therefore not establish a
complete growth proof.

A temporary Debug probe admitted virtual values and references to
virtual values in input frames, leaving transfer rules untouched.
Across the three collection controls, accepted counts moved from
19/16/19 to 20/17/20 and the pass still had zero rejections. Growth
advanced from its signature to frame construction and stopped at the
local `preserve` choice containing a borrowed receipt. The allocation
wrapper stopped at the same choice in its signature. Concrete providers
still stopped at the choice containing an owning result.

The probe was reverted. Admitting the handle type gives little coverage
without a consistent interpretation of choice payloads. A shared
payload model needs to carry the observed receipt on one path and
custody of a returned receipt on another. Virtual calls additionally
need their verified access and outcome effects. Treating these
interfaces as plain slots would lose those obligations.

### Shared value shape

Keep one type-derived description of safety-relevant values beneath
both experimental passes. Resolve record fields and variant payloads
when an operation traverses them. Leave a reference's pointee as a type
identity so recursive records do not expand through references. Treat
custody as a property of the value independently of its shape.
Virtual values retain their contract identity and require separate
evidence for the captured regions when a call uses them.

Start by extracting the existing plain-value classification into this
shared layer. Use it from the finite frame and transformer payload
validation. Then derive formal and result demands from the same
description. Validate concrete allocation outcomes before virtual
dispatch and collection growth. Collection names play no role in
the description or in transfer selection.

### Acquisition authorization at the primitive boundary

The compositional page-provider run reaches the registered native acquisition
from `_memory_acquire_storage`. The registry marks its memory footprint empty
with respect to existing Argi storage, while its result carries fresh storage
authorization. The reference checker creates that authorization independently
of numerical address facts. The transformer must preserve both dimensions.

A scalar place can carry initialized data and a reference to a storage
authorization. Copies of the address must share the authorization's identity,
so spending it through one copy disables every other copy. Record packing,
moves, and choice selection transport the association through the corresponding
projection. The failure arm must publish no receipt. Allocation establishment
spends the authorization and produces an owner with a separate validity root.
Address comparisons can remain opaque when both continuations preserve these
obligations. Neither the presence of an integer result nor the absence of an
access to existing storage proves authorization.

Use the primitive registry's value and input transfer declarations to select
these transitions. Keep their representation independent of the allocator
implementation and of the choice used to report allocation failure.

The current transformer makes receipt publication linear while preserving a
separate live observation for lexical copies of the address. A check through
one of those copies after publication now agrees with the reference checker.
The discarded-result form of inherited storage establishment can consume
authorization from a lexical address or a represented receipt field.
Consumption through a field and calls that take custody of an owner
conservatively retire local scalar observations of published acquisitions.
This can lose a check on an independent reservation. Exact preservation
requires a shared identity across the scalar, the receipt and call frames.
Retaining the result also requires modeling its lifetime dependencies.

### Retire the separate finite-slot checker

The finite-slot graph driver and its slot interpreter were removed after
the compositional driver became the experimental entry point. References
to `--finite-graph` above record historical experiments. Current
measurements use `--transformers` for inference from the Semantic Graph
and `--safety-footprint` to inspect the production summaries. The frontend
benchmark no longer constructs fragment proofs or supplies their entry
evidence.

The shared structured flow and finite worklist remain in use by the
transformer interpreter. Retained checks include concrete execution
oracles for composition, inferred acquisition outcomes from the installed
page provider, and the language fixtures for growth, failed growth,
historical elements, and stale views. The removed slot tests exercised
an obsolete representation. Their coverage of opaque storage and
concurrent access does not establish equivalent transformer support.

Before replacing production components, require matching coverage on the
same normal and failing programs and preserve the resulting cleanup and
codegen evidence. Virtual dispatch should eventually consume the same
product representation as direct calls. Compare the inferred provider
against the contract in callee coordinates and instantiate the admitted
effect at the caller with the existing access, generation and ownership
obligations.

### Coverage gate for replacing collection checks

A serial Debug run of `frontend-benchmark <fixture> --transformers 1`
at `fd36a8787` with local production checker changes present gave:

| Collection fixture | Production safety verdict | Inferred / eligible bodies | Transformer inference | Production safety |
|---|---|---:|---:|---:|
| Owning growth (28) | Accept | 11 / 64 | 11.0 ms | 129.7 ms |
| Stale alias after growth (29X) | Reject | 8 / 65 | 9.9 ms | 105.4 ms |
| Allocation failure atomicity (30) | Accept | 11 / 77 | 12.4 ms | 129.9 ms |

The benchmark executes both phases in one process. Its peak RSS of
124–132 MiB includes the frontend and both safety phases; it cannot measure
the isolated footprint of either checker. The inference timings cover
different work and do not support a speedup claim. All three programs had
unsupported `main` and `push` bodies. The rejection in 29X was produced
by the production checker.

A useful substitution gate is a complete reachable proof for these
programs, with the stale-view diagnostic attributed to the compositional
analysis and cleanup decisions checked against the baseline. Allocation
and aggregate value shapes need to cross the generic function boundary
before these fixtures can provide that evidence.

The plain binary Choice representation admitted the signature of owning
`push` on fixture 28. A serial Debug trace reached its first upper-bound
comparison. The opaque condition evaluator handles the read of
`self&._length`, but cannot evaluate the projected `.maximum` from the
two-output `integer_limits` call. The comparison then tries exact integer
evaluation and attempts to resolve `_length` as a tracked bit vector.
The missing coordinate produces `UnresolvedReferenceTarget` before the
growth call is reached. The signature of `integer_limits` exceeds the
current one-output frame.

The comparison only needs to preserve the reads and other safety effects
of evaluating its operands, followed by either runtime outcome. The
remaining representation problem is therefore to sequence calls in
expressions and bind the safety state of individual result fields. A
bit-vector coordinate for `_length` would leave that problem open.

With opaque call results and projected scalar stores in place, the
owning growth fixture infers 14 of 64 eligible bodies, including
`integer_limits`. A serial trace identifies the next two declaration
transfers:

- In the fast path, `push_assume_capacity` binds the generic result of
  `_trusted_uninit_slot`. Its `MaybeUninit` result carries an address
  and a logical index. The checked `allocation_slot` path also attaches an
  allocation dependency. Neither path proves slot occupancy. The result
  layout needs to preserve these distinctions across the call boundary.
- In the growth path, `_grow_dynamic_array` wraps a reference to the old
  allocation in the optional argument passed to `allocate`. The tag-only
  representation cannot carry this borrow.

Both transfers need a typed projection from a value to its safety-bearing
leaves. A copied aggregate gets its own slots, while a copied reference
leaf retains the observed generation and referent identity. Choice
payload leaves must remain conditional on the tag. A summary should
substitute these leaves across calls without manufacturing fresh
provenance or deriving separation from distinct fields. Plain data
fields can continue to use aggregate initialization evidence.

Serial Debug measurements at `38ddae0e0` with peak allocation
instrumentation and the local production checker changes present:

| Fixture | Production verdict | Inferred / eligible | Transformer inference | Production safety | Transformer peak live allocation |
|---|---|---:|---:|---:|---:|
| 28 | Accept | 14 / 64 | 15.9 ms | 129.5 ms | 114,696 B |
| 29X | Reject | 11 / 65 | 13.5 ms | 106.0 ms | 73,879 B |
| 30 | Accept | 14 / 77 | 17.1 ms | 129.9 ms | 114,468 B |

Peak live allocation covers requested blocks held by the transformer
decision context, summary storage and temporary allocators. Process RSS
includes both checks and the frontend. The timings still compare
different coverage. The rejection in 29X comes from production safety.

At `55c40000e`, the owning growth fixture infers 21 of 64 bodies.
Six inferred bodies have conditional violations. The first unresolved
observation in `push_assume_capacity` occurs when binding
`&self&._allocation` to the input of `_trusted_uninit_slot`. The caller
has an enclosing observation for `self`, but no observation for the
allocation field. The failure precedes the call's result construction
and the subsequent slot write. Field initialization, field generation
and access through the enclosing reference must remain distinct in this
binding.

The benchmark now counts production safety arena blocks and temporary
state allocations using the same peak-live counter as transformer
inference. Graph allocations remain attributed to the frontend because
the graph can outlive the safety pass. A serial Debug sample on the
current three collection fixtures measured:

| Fixture | Inferred / eligible | Transformer peak live bytes | Production safety peak live bytes |
|---|---:|---:|---:|
| 28 | 21 / 64 | 122,432 | 4,567,830 |
| 29X | 18 / 65 | 78,335 | 3,562,250 |
| 30 | 21 / 77 | 122,216 | 3,822,380 |

The two columns measure allocations for different amounts of analysis.
They are useful as separate baselines until the transformer covers the
same proof obligations.

### Allocator coverage and baseline verdicts

Serial Debug samples at `9311ffa14`, with the local backedge-loan change
present in the production checker:

| System fixture | Production verdict | Inferred / eligible | Transformer time | Production safety time | Transformer / production peak live bytes |
|---|---|---:|---:|---:|---:|
| 30 PageAllocator | Accept | 10 / 32 | 19.8 ms | 35.9 ms | 298,557 / 1,672,156 |
| 32 PageAllocator through Virtual | Accept | 10 / 33 | 22.3 ms | 29.0 ms | 303,364 / 1,189,876 |
| 41 GeneralPurposeAllocator | Reject (loop convergence) | 18 / 59 | 30.8 ms | 207.0 ms | 426,702 / 8,683,414 |
| 49X GeneralPurposeAllocator after arena reset | Reject (ended root) | 14 / 58 | 14.4 ms | 79.9 ms | 203,220 / 2,635,908 |

Both PageAllocator fixtures stop at an unrepresented storage capability
in `allocate_bytes`. The prototype produces no entry-point summary for
any of these fixtures. Fixture 41 is a positive fixture, so the baseline
verdict needs an independent reproduction before treating it as an
expected rejection. Times and allocator peaks describe different coverage.

Reproduced fixture 41 with the published checker source at `2a3b36b11`
and one frontend worker. The diagnostic remains at the loop on line 62.
Each iteration allocates an owned value and moves it into a pre-reserved
`DynamicArray#(Allocation)`. The case therefore exercises repeated
owner creation and retention even when the collection backing need not
grow. The same run inferred 18 of 59 eligible bodies and did not infer
the entry point. Keep fixture 41 as a positive convergence gate alongside
fixture 49X, which requires rejection after the arena generation ends.

The PageAllocator trace reaches the whole-owner assignment in
`establish_allocation`. It fails in direct call composition at
`trusted_establish_allocation`, whose registered transfer consumes a
storage authorization. The wrapper already checks the address receipt
before the call. Its summary still needs an ordered transfer from that
receipt to the result owner, with the supplied anchor and deallocator
dependencies kept separately. A new owner alone would neither account
for the spent receipt nor preserve the borrowed cleanup dependencies.
This is the same transfer required for any caller of the registered
operation, regardless of which allocator acquired the storage.

The projected borrow and opaque record changes move fixture 28 beyond
the call to `_trusted_uninit_slot`. A serial trace at `3ce107e8d` reaches
the declaration of `destination` in `_trusted_uninit_write`, whose
initializer calls `trusted_establish_allocation_slot`. The interpreter
can recover a checked slot for certain consumers, but does not execute
this reference-producing operation as a declaration transfer. The
subsequent move into opaque storage is therefore unreachable in the
analysis. The missing result must carry the allocation observation,
anchor dependency and logical index. The move must still check its own
access and occupancy obligations. In particular, successful slot
establishment grants no proof that an element has been initialized.

The compositional declaration transfer now evaluates the registered slot
primitive's four arguments in call order. It retains the access and
liveness obligations on the allocation and anchor, evaluates the raw
address record and index without materializing their numeric values, and
leaves occupancy to the consumer. A serial trace on fixture 28 passed
that declaration in `_trusted_uninit_write`. Inference still stopped
before completing the subsequent opaque move, and remained at 21 of
64 eligible bodies. The declaration uses the existing lexical proof
for consumers that can resolve the slot. General transport of the
observation through assignment and calls still requires representation
in the transformer.

### Review of Evidence and Domain

`Evidence` currently mixes interface facts, representation choices and test
premises. `Domain` mirrors most of those inputs and adds coordinate management,
graph evaluation and effect application. This lets experiments choose a small
state but also makes operation semantics depend on which table happened to
provide a coordinate.

| Keep distinct | Replace |
|---|---|
| A place identifies storage. A reference observes a target and a generation. Loading a stored reference yields its own observation. | Separate lookup paths for exact referents, stored reference fields, custody observations and virtual receivers. Use typed projection and a common observation result. |
| Reservation origin identifies backing. Acquisition permission is consumable. Custody determines who destroys the current value. | Representations of provenance tied to a binding category. Value transport should preserve the relevant components and change custody only for moves. |
| Initialization belongs to a place or active payload. A generation belongs to an observation. Authority gates each access. | Boolean slots whose meaning changes by lowering path. Allocate solver coordinates from the queried facts and their dependencies. |
| A choice tag selects a payload. A virtual handle captures a receiver and selects a checked contract. | Movement and retirement paths specialized for those value shapes. A move of the active payload or captured handle uses the same value transfer as a record field. |
| Opaque storage can require an abstract region and occupancy predicate. | Statement-specific retention and relocation descriptors as semantic inputs. Resolve operands first, then apply occupancy, authority, transfer and dependency updates in program order. |

Use `value_shape.projectedType` and the existing projection vocabulary for
demand-driven expansion. Keep caller-independent input paths and observation
relations from `safety_facts.zig` at function boundaries. A resolved operand
should carry the evaluated value or storage selection and the obligations of
its traversal. The effect consumes that result. For example, checked slot
establishment evaluates a backing reference, raw address, anchor and index.
Its normal return establishes containment and produces an observation.
A later move separately requires authority and vacancy, transfers custody,
and retires observations of overwritten storage. The ability to recover a
slot from syntax is insufficient to transport that observation across a call.

A dense relation is useful as a bounded oracle. A sparse value and place
model can keep independent effects factored and reserve decision formulas
for joins and outcome correlations. A full shared representation of
production `ValueFacts` would also inherit its materialization and lifetime
bookkeeping. Reuse its semantic distinctions and validate the smaller
representation against it before replacing either storage layout.

The first replacement removes separate resolution of read-only conversions
and ordinary unary reference forwarders. Further replacement should be
measured on a fragment with both direct and forwarded operands, a stored
reference load and a stale observation after replacement. Then transport
the same fragment through a call and a checked virtual contract. Include
aliasing and choice joins before deleting the corresponding Evidence
tables. Compare verdicts, retained coordinates and peak live allocations
at equal coverage. Use real collections and allocators as external gates
for the resulting model.

A follow-up serial Debug measurement after the custody and call consolidation
still infers 21/64 bodies for fixture 28, 18/65 for 29X, and 21/77 for 30.
Inference took 23.1, 18.5 and 24.5 ms respectively, with peak live transformer
allocations of 124,480, 85,555 and 124,264 bytes. These single-run samples
measure partial coverage and cannot support an equal-coverage comparison.
The interpreter now distinguishes missing opaque observations from
unsupported graph syntax. Fixtures 28 and 30 both reach the move in
`_trusted_uninit_write`, whose destination still lacks automatically
bound occupancy and dependency coordinates.

### Replacement architecture for the compositional model

Treat the current factored interpreter as a baseline for experiments. Stop
adding operation-specific coordinate tables to it. Its useful result is the
semantics of composition, including violations on prefixes that never return.
Its frame is a poor source of semantics: it assigns a meaning to each bit
through separate tables, and an operation must know which table created its
operands. Turning those tables into an interface would retain the problem.

The replacement candidate is a sparse typed store with explicit observations.
Its minimum vocabulary is:

- A place identifies storage, and a region identifies a backing reservation or
  an abstract subset of it. Paths select fields, active payloads and elements.
  Overlap is typed and can be unknown. Distinct names do not prove disjointness.
- A value has initialization, a type, and sparse projected contents. Reference
  leaves carry an observed target and its generation. Loading a reference from
  a place yields the stored observation. The generation of the place is a
  separate fact. Erased handles retain observations and a contract identity.
- Custody says who must destroy an initialized value. Authority permits access
  to a region. A storage acquisition receipt grants one consumable permission.
  A reservation's identity can survive consumption of that permission.
- Dependencies name observations or resources whose continued validity is
  required. A container can certify that a selected member is currently
  initialized and owned even when the member belongs to a summarized set of
  allocations. This does not revive references saved before removal or growth.

Use typed projection to resolve operands lazily from the existing Semantic
Graph. The result contains location candidates and traversal obligations. The
semantic operations then work on those operands: observe or load, copy, move,
initialize, destroy or retire, and transfer authority. Replacement sequences
evaluation of the destination and RHS, destruction and initialization. A
field, a choice payload and an indexed slot differ in projection and
disjointness, while transfer uses the same rules. A checked primitive can
certify containment or separation on normal return. A trusted assumption has
local scope, and publication retains ordinary observable effects that its use
justified.

A function uses the same operations on a store whose entry has symbolic roots.
Publish its obligations and observable changes in entry-relative coordinates.
Calls bind those roots to evaluated operands. Unknown aliasing requires the
summary to preserve the relevant overlap constraint or conservatively combine
the effects; substituting distinct symbolic names is insufficient. A Virtual
contract supplies a bound on this same interface, and implementations must
refine it before erasure. Keep receiver traversal and handle-slot access
independent of the mapped contract region.

For convergence, intern only keys drawn from the finite analysis unit and its
interface. Demand creates a typed projection from a finite vocabulary. Open
indices and recursive projection suffixes collapse to typed region selections
with conservative overlap. Repeated resource creation uses current and
summarized instances. When a current instance moves into the summarized set,
a preexisting observation cannot inherit evidence about every member. A later
selection can obtain fresh evidence through the store's occupancy and custody
invariant. This is a candidate abstraction and needs a simulation argument:
retirement must affect every old observation it can invalidate, and strong
updates require a definite target. At loops and recursive calls, join the
whole observable effect, including failures, and use inclusion as the stopping
criterion. A fixed number of observations per allocation site alone does not
guarantee convergence if paths or predicates can grow independently.

Evaluate three representations with the same operation semantics. A small
enumerable relation is the oracle for aliasing, order and joins. A sparse
symbolic store with guarded updates is the implementation candidate. Keep
conditions factored where possible and use decision diagrams only where a
representative test shows correlations worth retaining. A flat may/must store
is the simpler comparison and should be tested for precision loss at
conditional replacement. Avoid trace-based summaries: repeated composition
would retain intermediate state that no interface observes.

The first replacement gate is a single operation fragment: move a resource
out, initialize the same place again, and observe it through an old handle
and a fresh one. Execute the same fragment for lexical places, projected
record fields and opaque positions. Enumerate aliased and distinct inputs,
and include a conditional branch in which the old handle survives. Compare
direct interpretation, composed summary application and the concrete oracle.
Then add a Virtual contract that admits the same transfer. Require equal
verdicts and record the facts retained and work performed before deleting the
corresponding observation and custody paths in the old interpreter. Keep
DynamicArray growth and allocator failure as subsequent external gates.

### Bridge validation after structural forwarding

A serial Debug rerun at `7fd1065bf` still reports loop nonconvergence
in both the growing and reserved-capacity bridge helpers. The straight
helper builds and exits successfully. The checked-in
`29X_dynamic_array_growth_invalidates_old_alias` control still rejects the
read through an ended root. These runs include the local execution-loan
edit in the production checker.

The effect DAG publishes 14 of 63 reachable nonprimitive bodies in the
growth case. Ten fail result classification and 39 fail body lowering.
A per-function audit places `_observe_allocation_storage` and the
allocation factories in the first group. `_trusted_uninit_write`,
`_trusted_uninit_relocate`, `_require_allocation_slot_index`, and
`_invalidate_dynamic_array_shape` are in the second. Compared with
the earlier audit of this fixture, result classification has improved,
while the effects needed to close the growth loop still cannot be composed
end to end.

The next external validation boundary is a checked typed slot. Its normal
return must carry the allocation identity, a conservative slot selection,
and the observation and authority needed for subsequent access. Occupancy
and custody belong to the selected storage, independently of the reference
used to reach it. This boundary serves both the write used by reserved
capacity and the relocate used by growth. The failure path must publish no
successful write or new custody.

### Loop-header storage growth in the bridge controls

At `331e70e55`, a Debug debugger trace at `compareLoopStates` shows
the same increasing sequence in the growth and reserved-capacity controls.
After the first backedge, each subsequent comparison adds ten root rows,
four symbolic pointee rows and three symbolic value rows. The last
comparison has 84 versus 94 root rows, 32 versus 36 pointee rows and 22
versus 25 value rows. Both inputs to that comparison have five concrete
storage generation rows and one opaque storage row. These counts include
the local execution-loan edit in the production checker.

The cardinality check in the legacy header comparison rejects these
states even before comparing their individual observations. For this
sequence, bounding only the number of opaque containers or concrete
generation rows would leave the growth intact. The next trace should
identify the projection and producer of the retained pointee and value
rows, so that a finite projection can be tested against them.

The serial program fixtures for acquired logical slots, mismatched
indices, zero-sized allocation slots and stale DynamicArray aliases
all pass. The mismatched index aborts at runtime and the stale alias is
rejected during checking. The zero-sized case exercises distinct logical
positions even when their addresses coincide.

The last growing comparison adds four symbolic pointee rows, all rooted
at the same symbolic parent. Their projection partitions are 1, 3, 4 and
1, with backing roots 10, 12, 14 and 10 respectively. The corresponding
parent generations are 83, 83, 83 and 91. Parent 83 is dead, while parent
91 is maybe alive. The child generations are 84, 85, 86 and 92, of which
84 and 85 are dead and 86 and 92 are maybe alive. The rows from partition
1 therefore reuse a backing identity across distinct observation
generations. This trace was obtained from the same Debug build as the
cardinality trace.

A bounded representation can use the existing projection partition as
the coordinate for embedded storage effects. It still needs separate
observation classes with a transfer that invalidates older views without
discarding potentially live custody. In particular, retirement of the
parent is insufficient evidence to delete all effects under its
projection. The trace identifies the repeated coordinates but does not
establish which references or stored facts retain each row.

The same comparison also shows three new non-definite symbolic stores.
The first store in partition 1 contains twelve field effects and eight
owned roots, all maybe alive. Their IDs are 16, 27, 37, 47, 57, 67, 77
and 87. The parent and observation generation for that store are both
dead. The stores in partitions 3 and 4 carry no owned root. There are no
reference-write definitions at this comparison. The stored owner
alternatives therefore explain why treating a dead observation as an
empty storage slot would lose safety information.

A replacement summary needs a transfer for custody on the stable
coordinate. It must preserve the owner on a failing allocation path and
account for consumption or transfer on a successful path. Retiring a
reference generation changes which snapshots can access the coordinate.
It does not discharge either of those custody obligations.
