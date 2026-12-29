# Safety architecture decision for Argi 0.5

**Decision. Make the unit of verification a local change to a value and
the responsibilities it carries.** Infer ordinary code. At representation
boundaries require a small, explicit premise from the implementer. At
erasure and cycles check a finite interface that can stand in for the
body. Use the same transition rules at all three boundaries.

A useful review question is **who may use this storage now, and who must
still act, even if the original variable, function or execution is gone?**
Answer it for the value that moved *and for everything left behind*.

| Decision | Consequence |
| --- | --- |
| Keep sequential mutable aliases and evaluated operands | Check access at use against the reaching version and the caller's outstanding restrictions |
| Keep the reduced graph as an encoding | Publish normal effects, bad prefixes and observable accesses. Prove a contract by refinement |
| Make hidden ownership inductive | Open one actual member and a remainder. A library justifies selection. The checker verifies custody |
| Bind authority to an execution and phase | Distinguish refusal, acceptance and completion even when the API reports the same error |
| Limit inference at cycles | Fix the possible claims in advance. Validate the candidate against the body for arbitrary callers |

This decision takes account of `main` at `7f90b9fa9` and `develop`
at `de7643ea0`. It makes no claim of implementation, measured speedup or
a soundness proof. The [language description](../description/34_safety_model.md)
defines intended behavior. The [integration record](safety_consolidation.md#cross-boundary-evidence)
distinguishes existing demonstrations from open obligations.

[Language choices](#language-choices) · [Inference](#when-to-ask-the-programmer) ·
[Primitives](#the-minimum-interface) · [Contract guarantees](#what-must-survive-a-public-interface) ·
[Kernel](#the-transition-kernel) ·
[Effects](#what-a-function-must-publish) · [Hidden members](#a-population-of-live-values) ·
[Execution](#execution-and-publication) · [Closure](#finite-interfaces-for-loops-and-recursion) ·
[Costs](#cost-and-stopping-rules) · [Adopted rules](#adopted-interface-rules)

## Adopted interface rules

These rules define the target for 0.5. They govern the public library
and external implementations equally. Changes to the current source
interfaces, diagnostics and backends must be tracked against them.
The exact spelling of new declarations can evolve while preserving
these semantics.

| Rule | What the implementation must enforce | Cost we accept |
| --- | --- | --- |
| [Explicit trust at the call](#when-to-ask-the-programmer) | Mark a low-level call that leaves a manual premise to its author, in any module. An audited wrapper can take responsibility for that premise and expose an ordinary interface | Source migration and an auditable set of calls. No ambient override or new primitive authority for library authors |
| [Uncertain occupancy](#what-the-implementer-supplies) | Use `MaybeUninit#(T)` for a position whose occupancy is unknown. Establish the right to use the current contents separately | Low-level signatures change. The handle can carry a logical index as well as an address |
| [Exhaustion](#what-the-implementer-supplies) | The representation owner vouches for selection or exhaustion of the current remainder. Check each extracted value, remaining members and outstanding obligations | The traversal and writers are part of the audit. No arithmetic proof of the algorithm |
| [Verified results through erasure](#what-must-survive-a-public-interface) | Give a result role an outcome-specific guarantee for the storage and operations it conveys, including release. Check every implementing path. Preserve the existing meaning of `owns` | An interface hiding relevant evidence must declare the guarantee |
| [Progress](concurrency.md#progress-and-reentry) | `async` permits inline execution. `concurrent` requires independent progress under the provider contract or refusal before acceptance. Bind completion to the actual provider | A bounded provider can decline work. An eager provider cannot impersonate a concurrent one |
| [Retry](concurrency.md#failure-after-progress) | Retry only with certified refusal before acceptance and the actual input returned. A generic error never implies either | An API offering retry needs a distinguishable outcome. A simpler consuming API can dispose of refused inputs |

Keep sequential aliasing and infer ordinary operations. A reduced graph
preserves the effects of assignments, calls and local choices. Repetition
and erasure require a bounded interface. Inferring the layout and history
of a private collection would force the proof to grow with its contents.
Requiring users to prove the whole algorithm would move the same burden
to every representation author. Limit explicit evidence to the points
where the implementation actually knows more than its clients.

## Language choices

**Preserve from the release.** [Value dependencies](../description/31_values_and_validity.md)
belong to particular values. Sequential `&T` and `$&T` can alias.
An old visible reference can survive the end of its target and fail on
use. A hidden dependency blocks ending its root. Explicit `~` moves the
named value. [Partial cleanup](../description/30_initialization_and_deinitialization.md#automatic-cleanup),
[consuming iteration](../description/44_control_flow.md#for) and
[acquisition receipts](../description/35_allocation.md#acquisition-receipts)
already separate a carrier from what it carries. Keep `once` as a separate
entrypoint formation rule. Two reachable uses in different arms can violate
[that rule](../description/42_once.md) even when a dynamic token could be
spent only once.

The design choices for `develop` have different costs.

| Facility | Decision and cost |
| --- | --- |
| `$$&T` and `ConcurrentAlias` | Keep a distinct interface mode. It prevents accidental ordinary dereference or coercion and makes simultaneous use visible in signatures. A wrapper alone would still need revocation of pre-existing aliases. Track an epoch and a recovery right. No implicit lock, counter or general transfer right |
| `ExecutionWitness` and the sealed request | Keep the distinction between an exclusive external loan and authenticated invocation of a particular function. Both use the same suspension rule. Only the latter binds a callback, packet, output and execution |
| `Region`, declared accesses, `isolated()` and `Virtual#(Contract)(reference)` | Keep explicit roles and one construction path. Pay to check the mapping at construction and substitution at use. Avoid deriving an erased guarantee from the number of implementations |
| `StorageRange` and the existing `MaybeUninit` | Keep a bounded range. Bind its evaluated backing to the repeatable slot handle from `main`. Changing low-level signatures to use this handle avoids exposing a vacant opaque slot as `$&T`. Copies must preserve the evidence |
| Value-specific transferability | Retain the distinction between an audited guarantee for every value and a structural claim that exposes the actual fields. Check the chosen cleanup, its captures and affinity even for two values of the same type |

Ordinary calls to a collection or executor should need no safety primitives.
Keep `assume`, argument completion, selected `Init` and `Deinit` evidence,
explicit copy contracts, ordinary errors and the separation between safe
references and raw pointers. No new general assertion language, lifetime
syntax, implicit runtime fallback or builtin collection is required.

The [language](../description/32_references.md#concurrent-references)
sets the meaning of an access. An authenticated primitive supplies only its
declared transition. Library code chooses the representation, runtime checks,
algorithm and policy. The checker infers ordinary effects and verifies
declared bounds. Backends execute the selected actions. None can recover
evidence the producer did not supply.

## Where inference stops

Ask what two implementations with identical visible inputs could do
differently. A slot in a pool can be free while the same address in a
different representation holds a live owner. Two executors can return
the same error before and after a handoff. No amount of inspecting the
address or the error identifies which happened. Require evidence where
the implementations still know the difference.

| Question | Decision |
| --- | --- |
| Does the answer follow from typed operations, saved values and their order? | Infer it, including conditional alias requirements. Ordinary code needs no annotations for copying a reference or forwarding an owner |
| Does the answer depend on the caller? | Retain a guarded requirement on its evaluated inputs and remaining resources. Check it at every use. A caller can discharge it by supplying a suitable value |
| Must the answer survive hiding a body or repeating a step? | Express an observable relation and verify it against every implementation or cycle edge. Unknown access stays unknown. A missing proof at this boundary cannot become a trusted claim by default |
| Does only the representation owner or runtime know the fact? | Prefer an ordinary check with explicit failure. Where the checker cannot interpret the representation, bind a narrow trusted premise to the operation, even if a runtime check just justified it |
| Is the claim about a duty already tracked by the checker? | Require the transition itself. No assertion can turn an outstanding destruction into a completed one, an alias into a second owner or a stopped worker into a published result |

These decisions apply recursively. An implementation can rely on a
trusted physical allocation and still have to prove a public output
contract. Even a verified precondition on a function cannot authorize
its own caller. A private assumption disappears at the operation. Only
ordinary consequences can appear in the summary.

### When to ask the programmer

Use three distinctions to decide where a missing fact belongs.

* **Observable to an ordinary caller.** Infer exact forwarding, projected
  references, moves, captures, cleanup and authority demands under the
  program's existing choices. Preserve a requirement such as “writing
  through this input requires it to be outside that outstanding loan”.
  Check it on the actual inputs. Reject a wrapper that silently strengthens
  a declared interface, even when today's callers happen to satisfy it.
* **Required after hiding a representation.** Publish the weakest
  checked relation sufficient for the client. A function returning a
  borrowed element need only communicate a valid observation and its
  bounds if the client just reads it. To write in parallel the caller
  needs coverage and separation as well. Make a library operation produce
  two related views. Do not ask the end user to state a fact about the
  library's internal indices.
* **Known only from an algorithm or external service.** Require evidence
  at the decision itself. Keep numeric tests and failure handling in
  ordinary Argi. The trusted operation may bind that decision to a
  specific position, partition or event. Never infer meaning from the
  name of a predicate, the shape of an index loop or an error code.

**A safe wrapper owns the entire premise.** For example, an external
library might take a pointer and a caller-supplied length, test `i < len`
and use a trusted offset. That proves no relationship between `len` and
the actual backing. The wrapper must receive a bounded view, validate
against authenticated geometry, or remain an explicitly audited
low-level interface. Wrapping a trusted operation in an ordinary
function does not establish a safe abstraction.

Keep a reviewable inventory at the originating declarations and calls.
Record the promised fact, its operand and version, why it is true,
which writers or callbacks can falsify it and the resulting transition.
Distinguish a private representation premise discharged by the module
from an obligation on its caller. The latter must be expressible in
the checked interface or visibly manual at the public boundary. The
current [authentication rule](../description/34_safety_model.md#trusted-boundary)
recognizes core declarations. It cannot certify the truth of a library's
promise. A naming convention alone cannot enforce that distinction.
Require explicit acknowledgement at the particular low-level call when
an API still relies on a human promise. Resolve the operation before
checking that acknowledgement. A generic default, implicit copy,
destructor, operator, erased implementation or assumed argument cannot
silently add a manual obligation for an ordinary client. Such a provider
needs a checked or audited wrapper that takes responsibility itself.
Never use an unchecked lexical block to authorize unrelated operations.
Preserve the acknowledgement through specialization and report the
selected declaration if it is missing. See [source migration](compiler.md#manual-calls).

**Hard limit on inference.** Accept an automatic rule when it follows
from the typed operation, is stable under every admitted substitution,
and has a terminating representation at a cycle. Keep optional precision
improvements local. Adding an optimizer, changing inlining, importing
another provider or warming a cache must not be required for acceptance.
When two plausible programs need opposite conclusions from the same
exposed information, find the smallest fact that distinguishes them
and expose it at the producer. Do not search more caller bodies.

### When separation matters

Start with the operation and its lifetime. Two ordinary mutable
references can name the same place. Keep their observations separate
and apply their effects in order, even if an earlier write changes what
a later read sees. Require separation when the operation relies on it,
for example moving a live value into a vacant slot, or reserving storage
against another execution's incompatible access. Two readers can share
one target. Check the validity and bounds of **both** routes.

Use the cheapest sufficient evidence.

1. Compare typed places and checked grants. Respect overlapping layouts,
   including unions. Different names, addresses of handles, logical keys
   or indices alone prove nothing about the selected bytes. A wrapper
   can carry a conditional requirement on its evaluated arguments.
2. With no finer bound, reserve the enclosing grant. Ordinary collection
   use and handing the whole range to one worker need no partition proof.
   Never assume two unknown selections are independent. If the operation
   needs independence and it is missing, reject it without inserting a
   runtime check.
3. If the implementation needs *simultaneous independent* access, let
   it justify the split where it knows the layout. It can check the split
   in Argi or take responsibility at an audited primitive. Trust only
   containment and non-overlap of these evaluated extents within this
   live parent. A one-use promise ends at the operation. For reusable
   results, restrict the parent and return bounded child grants. A saved
   parent alias cannot bypass the restriction. An unrelated third view
   still needs its own coverage. Retiring a bound invalidates dependent
   observations even after all workers return.

For example, a library can validate a cut against a slice it controls
and return two views for parallel work. Its summary carries their
common parent, restricted authority and separate footprints. A worker
receipt restores only its own grant. Neither the cut nor a successful
join proves initialization, cancels cleanup or supplies synchronization
for an unrelated resource. Zero-byte slots still have logical duties.
`$$&T` permits operations under the defining module's synchronization
promise. It cannot certify this split.

Do not add an ambient `trust_disjoint(a, b)`, a global table of range
pairs, a general arithmetic solver or a new pointer kind just to express
this. First exercise the existing operation with a whole grant. Introduce
an explicit partition transition only when a real client needs two
independently usable results. Require the same interface for an external
library and for core. This is a design constraint, not a claim that
arbitrary range splitting is implemented.

### The minimum interface

The following are semantic signatures for the target design. They specify
which facts a public operation must carry. They do not prescribe a new
keyword or a separate runtime object for each role. Keep an existing
spelling where it already supplies all required inputs.

| Transition | Irreducible evidence | Checked consequence |
| --- | --- | --- |
| Acquire physical storage | A producer reports success for this extent, alignment and origin. External imports audit those facts and separation from conflicting live grants | Success issues a spendable receipt. Failure issues none. Two copies of the address cannot spend it twice. The receipt alone has no release policy |
| Establish or partition | Spend that receipt or restrict a live parent grant to an authorized extent. The implementation justifies physical containment and any claimed separation | Establish a range with its own end condition. A child retains the parent dependency and restricts conflicting parent uses. Neither route initializes elements |
| Select a position | A range, layout, logical key and lifetime bound with justified physical geometry | Produce a repeatable handle. Check the original backing and bound again at use. No load or custody follows from selection |
| Use a hidden position | Bind a position to the current domain with a vacancy or membership premise. Give both endpoints for relocation | Temporarily expose a vacant destination or the actual member and residual domain. Perform the ordinary operation and account for the remainder on every continuation |
| Observe exhaustion | An audited enumeration decision tied to the current residual domain | Split into empty and nonempty continuations. In the latter require a real selection and retain everything else. Only proved emptiness permits removing residual dependencies |
| Restrict or end validity | A live bound for restriction, the matching end right for invalidation | Add a dependency or expire the specified generation after checking blockers. Retiring a range also requires disposition of its contents. Physical release needs its own authority |
| Delegate access | A defined footprint, permitted mode, actor and return obligation. An invocation also binds its worker, packet and result | Suspend incompatible rights. The transfer of a moved argument takes effect at authenticated acceptance. A copy of the input buffer creates no owner |
| Refuse or publish completion | A specific unstarted offer, or evidence that the identified work has stopped and its effects are visible | Cancel the reservation or apply worker effects and settle that loan. Preserve any output duty. A generic synchronization witness cannot establish what a particular worker returned |

The trusted part of each row is limited to facts the operation cannot
derive. For example, establishing lexical storage needs no trusted
producer. A checked split of known fields needs no trusted disjointness.
Conversely a disjointness promise about an opaque pair must name both
evaluated extents for that operation. It cannot remove a possible alias
of a third operand or authorize a later call. A proof needed repeatedly
should produce constrained child ranges whose parent restrictions last
as long as they do.

### What to keep, combine and retire

* Keep [declaration authentication](../src/4_semantics/primitives/registry.zig)
  separate from permission to invoke. Expose grant consumption and
  bounded child derivation through public operations for external owners.
  Only authenticated producers may issue receipts. A raw pointer plus
  a lifetime anchor supplies no independent acquisition. Keep inherited
  address integration limited to its declared physical promise and
  the rights of its source.
* Use [one position representation](../core/memory/MaybeUninit.rg) for
  potentially vacant storage. A handle copy repeats a designation.
  A copy of an already authorized transfer still names the same duty.
  Bind membership at the use, so clients cannot cache a vacancy from
  before an intervening insertion. A borrow can survive unrelated
  mutations while all its actual bounds hold. Changing a domain's
  contents and invalidating every view are different operations.
* Treat [move in, move out, relocation, borrow and drop](../core/memory/opaque_ownership.rg)
  as applications of the same access to a hidden position. A tracked
  destination uses ordinary initialization. Keep a combined physical
  relocation where an intermediate owner would change cleanup or
  observability. Eliminate independent safety rules for each pairing.
  Replace unrestricted reliance on an empty assertion with the
  [exhaustion decision](#what-the-implementer-supplies). No general
  assertion of initialization, transferability or successful cleanup.
* Keep `depend_on` for value dependencies and `restrict_reference` for
  narrowing an observation. Neither grants new access. Keep the
  [concurrent view](../core/concurrency/ConcurrentAlias.rg) restricted
  to a defining module. Its protocol is the audited reason a particular
  operation can run under sharing. A shared view alone cannot justify
  sending its captured provider to another execution.
* Keep the difference between [a loan and an invocation](../core/memory/execution_access.rg).
  Derive input retirement, output binding and result recovery from the
  single invocation's checked transitions. Remove independent evidence
  recovery hooks once the result and all captures follow that route.
  External executors must be able to forward or dispatch a sealed request
  through the same audited operations. Scheduling policy stays in Argi.

### The hard case of a writable member

Opening a member, handing out `$&T` and immediately closing the domain
with its old captures is unsound. A later write through the reference
can install a dependency on a short-lived local. Returning from the
method that created the reference says nothing about when the write
will occur.

Carry the membership relation with the observation. Each later write,
including through a forwarded field or an erased call, must charge its
possible new dependencies to every affected domain. A write to the
reference slot itself merely changes which observation a later load
will see. Update the actual selected member strongly only when uniquely
identified. Retain the conservative union for the residual population.
This matters even for a copyable record containing a single reference.

A replacement that leaves a complete value is compatible with a closed
domain if it preserves the schema and accounts for the displaced value.
Taking an owner and leaving a hole changes membership. Require the
owner's withdrawal operation or a checked scope that restores the member
before any escape, reentry or returning edge. If a call cannot express
that guarantee, expose a scoped edit or a read-only loan. Do not silently
weaken the meaning of ordinary mutable references. Ending the view epoch
invalidates the edit path but cannot remove a dependency already installed.

### How the compiler should implement the boundary

[Implement each transition](compiler.md#implementing-a-transition) at
the operation on the evaluated value. Preserve which place supplies
its current version and which facts travel with a snapshot. A call
binds the callee's roles to these operands. An erased call uses the
verified relation on those roles. A cycle retains enough of that same
relation to justify another step. No caller receives the author's
manual justification as an extra fact.

### A decision that spans all three boundaries

Suppose an external collection holds two owners with release providers
`a` and `b`. Take one member, submit it to a worker through an erased
executor and keep using the remaining member. The trust premise picks
an occupied position. It cannot choose a convenient provider. The
returned owner retains its actual provider and the remaining domain
retains all possible dependencies. If the member schema exposes only
“some provider”, remote disposal requires a guarantee valid for every
possible provider or a narrower verified result. An audited position
does not supply that guarantee.

Even when both providers support remote disposal they may write the
same counter. Concurrent cleanup requires compatible footprints. A
library can serialize disposal by waiting for publication, or expose a
verified partition. Distinct element indices alone cannot discharge the
conflict. After refusal the submitting scope returns or disposes of its input.
After acceptance followed by a reported error it must account for the
actual result instead. No outcome silently puts the element back. In
a loop the residual collection, any in-flight member and the request
must together account for every outstanding duty on each edge.

This is the limit on automatic inference. The checker follows the
provider when it has a name, retains alternatives under a known guard
and uses a verified bound after erasure. It does not derive which
provider occupies index `i` from the collection's insertion algorithm.
The cost of that choice is conservative rejection where a hidden
correlation matters. Supplying a more informative structural result
or changing the scheduling order can recover the operation without
expanding the trusted boundary.

## Five invariants

| Invariant | Required property |
| --- | --- |
| Valid observation | Each actual access has justified physical backing, extent, type/layout, incarnation and operation-appropriate initialization. Lifetime alone establishes neither containment nor nonoverlap. |
| Compatible authority | Two potentially concurrent ordinary accesses to overlapping storage cannot include a write. Different references, symbolic names or region members do not prove independence. A protocol grants ordinary authority only while its exclusion conditions hold. Operation-specific affinity and execution restrictions still apply. |
| Conserved responsibility | On every reachable path, cleanup responsibility and pending obligations stay with a responsible carrier until checked transfer or discharge. Reference copies do not duplicate either. This does not prove termination or eventual cleanup after abort. |
| Authentic transition | Returning authority or ending an acquisition requires evidence bound to the relevant obligation and observation. Completion includes required publication. It never resurrects storage, initialization or moved ownership. |
| Conservative abstraction | Copying, wrapping, joining states or erasing representation cannot create usable authority or silently remove a requirement. Published guarantees must remain true for every represented implementation and instance. |

Scope the claim to checked operations, correct lowering and the stated
physical, foreign and synchronization assumptions. Establish compatibility
of ordinary accesses in the supported fragment. General race freedom,
deadlock freedom, leak freedom after abort, termination and correctness
of arbitrary atomic algorithms are outside this claim.

## The transition kernel

A world describes live storage, particular values, outstanding duties and
the executions able to act on them. Represent only distinctions a future
access, cleanup, contract or failure could observe.

| Entity | Distinctions the graph must preserve |
| --- | --- |
| Place | Typed position in a backing. Identity, containment and overlap are different relations. Union fields can overlap. Zero-sized siblings can have the same address and separate cleanup |
| Current state | Backing, validity roots, incarnation of contents, occupancy of active parts and access mode. A write changes a reaching definition. Only a specified lifetime transition changes a generation. A moved binding and an eligible vacant place have different next actions |
| Value | Snapshot of active fields, payloads, observations and obligations. Derive structure lazily. Even an empty record needs initialization and a scalar can carry `depend_on`. By-value parameters have private slots |
| Observation | Saved selection, versions, bounds and interface mode. Load a reference field once. On dereference query its saved target in the current world |
| Responsibility | Unique identity, carrier, phase and permitted disposition. One value can carry many. Acquisition can be spent or discarded, cleanup must run or transfer, a loan requires its own return evidence |

Keep one directional containment relation. Never install an owner inside
its own descendant, including through a domain. Lifetime dependencies
can cycle. For every obligation `d` and every finite execution prefix,

```text
issued(d) = settled(d) + number of responsible carriers of d
issued(d), settled(d) in {0, 1}
```

Count a nested carrier once. A provisional copy of bytes carries zero.
Issuance requires a real producer and a fresh identity distinct from saved
and hidden identities. Check conservation before hiding a local, merging
paths or projecting a call. This is a law of execution, with no runtime
ledger of past identities.

### Four operations on resolved operands

| Operation | Input and consequence |
| --- | --- |
| Select | Evaluate a designator and any traversals once. Produce a place, possibly conditional. Projecting an already captured value selects leaves without loading storage again |
| Observe | Check the permissions and validity required by the action. Record the access. Return the value, a bounded view or a restriction of an existing observation. A restriction can only add dependencies or narrow rights |
| Transfer | Take the active leaves from an authorized source, install in a vacant destination or pass them to a verified continuation. Route captures and obligations under the same decision. Copy duplicates only copyable facts. An owning copy invokes its selected producer |
| Change phase | Apply a specified rule to the matching identity. Examples include establishing a range with a receipt, retiring a generation, lending a grant and settling an obligation. Each rule has explicit evidence and changes only its stated facts |

Constrain phase changes to issuance by a producer, suspension of an
existing right and disposition by its designated operation. For example,
establishment spends an acquisition and produces a live range. Ending a
validity root requires its ending responsibility and absence of blockers.
It expires the corresponding observations without searching for aliases.
Lending restricts an existing grant and produces one return obligation.
No general phase-changing operation is available to source programs.

A move requires authority over both endpoints. Destruction composes the
selected operation, accounts for children and settles the receiver. It
can write a borrowed counter within its bound. It cannot consume that
counter by consuming the receiver.

Distinguish designating a destination, forming an address and reading
an initialized value. Address formation needs the applicable authority
even without a subsequent load. Checking an `&Any` lifetime anchor does
not inspect the erased contents.

Save a replacement destination before its RHS. Protect the incoming owner
and revalidate the destination before cleanup and commit. Retargeting a
pointer cannot redirect this write. Ending the backing prevents commit.
A reentrant destructor cannot claim the same obligation. Reinitialization
can renew the designated observation. Old copies stay stale and moves do
not retarget interior references.

Every returning edge includes its actual unwind. A failed operation may
already have consumed arguments. Run `defer` in reverse order before
lexical cleanup. Dispose initialized children of incomplete values. Use
the selected whole destructor for a complete owner. A result saved before
cleanup must remain valid afterwards. Abort has no returning frame.

### Authority and the frame

For an action on a footprint, require a valid route, a sufficient starting
right for this execution and no incompatible outstanding restriction.
Read loans permit reads. Write loans exclude other ordinary accesses.
Both protect the relevant lifetimes. Suspending a subrange leaves the
disjoint remainder usable. Returning a grant removes only the matching
restriction. It cannot upgrade a read right, release another reader or
return a parent loan while a subloan remains outstanding.

A function cannot assume the rest of the world is empty. A caller could
hide a dependency on the very root the function ends, or lend a range it
writes. Keep the corresponding query against the caller's remaining
resources as a requirement. For example, after completing `r`, a write
requires no conflicting loan *other than the one just settled*. Before
completion that exception is absent. A hidden dependency prohibits ending
its root without necessarily prohibiting a write. Preserve the reason for
each restriction.

Only frame out storage proved unaffected, including indirect access and
cleanup. Unknown footprint intersects every possible target for the
requested mode. It is unsafe to frame by distinct variable names.
This qualifies the [local action and frame rule](https://www.cs.ox.ac.uk/people/hongseok.yang/paper/asl.pdf#page=3)
and uses the distinction between combining resources and establishing
[compatibility for transfer](https://software.imdea.org/~aleks/popl21/popl21.pdf).

## What a function must publish

Let `N` relate an entry world to each possible normal outcome and world,
including ordinary errors. Let `B` relate entries to safety violations
reachable on a finite prefix. Let `A` record possible externally relevant
accesses on prefixes, with kind, target, actor and guard. Include locating
reads, cleanup and callbacks. The observation can be a projection of
existing check nodes. It need not be a second log.

```text
N(F then G) = N(F) ; N(G)
B(F then G) = B(F) ∪ (N(F) ; B(G))
A(F then G) = A(F) ∪ (N(F) ; A(G))
```

Here `;` is relational composition on continuing outcomes. Identity has
the diagonal for `N` and empty `B,A`. Choice takes guarded unions.
The equations give associativity by distribution over union. Reordering
additionally requires independence of targets, observations, permissions,
checks and control. Even disjoint writes cannot move before a possible
abort if doing so changes an observable prefix.

* A write followed by restoration can have identity post-state and violate
  `no_access()`. A read of stale storage followed by divergence still
  contributes to `B`.
* `complete(r)` followed by a write can have the same access set and final
  grant as the reversed order. The check at the write sees different
  outstanding restrictions. `A` alone cannot authorize either order.
* On an outstanding execution, retain the bound work and its publication
  rule in the world. Check the worker's possible violations at admission
  even when nobody awaits it. Effects through a delegated grant and the
  submitter's synchronous footprint have different actors.

These equations apply when the world accounts for interference. Compose
synchronous callbacks at their actual position. Escaping work needs a
represented obligation and footprint. Shared operations must preserve a
protocol invariant under interference. Keep other reentrant or concurrent
traces unsupported until they have a checked or audited interface.

**Where a final relation loses information.** Compare two functions
that temporarily remove a member, restore it, then return. One invokes a
caller-supplied callback while the slot is vacant. The other invokes it
after restoring the slot. Even an identical final map and identical set
of touched locations cannot establish interchangeability. The callback
might read that very slot. For a known callback compose the actual
transition at invocation. For an unknown one compose its checked bound
there, including permitted retention and reentry. Before dropping the
intermediate state, prove either that it is inaccessible to all permitted
callbacks or that every accessible invariant holds at that point.
Apply the same rule to a destructor, allocation attempt, synchronous
inline execution or wait that runs other work.

This sets a limit on the three relations above. They describe a closed
interaction once the external actions have been accounted for. A plain
post-state and footprint cannot summarize an open protocol with arbitrary
callbacks. Keep a bound continuation in the interface if the client must
choose it later, or reject that abstraction. A foreign access declaration
alone never supplies a callback or retention protocol.

### Composition and erasure

Use one interface of typed roles, guarded equalities, requirements and
possible observations. A port can be a function of its inputs or a value
constrained by proved facts. Missing information cannot introduce a grant,
fresh resource or cleanup plan.

Use the same nodes for all three queries. A guarded action identifies
the target for `A`. Failure of its requirement in the reaching world
contributes to `B`. Only a permitted action updates the continuing world
for `N`. A primitive supplies one transition. A reduced function retains
only the dependencies needed to describe its observable effects. A
checked contract bounds those same effects. Index constraints by the
ports they mention. Calling a function substitutes the interface without
walking its source body.

Bind evaluated arguments, rename private binders once per invocation,
connect entering memory versions and reduce only affected uses. A load
after a store to a possibly equal cell selects the stored or prior value
under equality. For partial overlap account for all affected subobjects.
Without exact coverage keep a weak update, or stop if a destructive
update cannot conserve the remainder. For example, in
`write(a, true), require(b, true), write(a, false)` on whole Boolean
cells with stable lifetimes, the intermediate requirement is
`same(a,b) or entry(b)`. Eliminating the first definition still requires
preserving this predicate and the prefix accesses.
Assuming the formals distinct would change it.

Keep one guard for a branch's value, token route and dependent checks.
Entry tags are snapshots. A return tag belongs to that invocation.
Neither can rewind a later write. Reduce equal arms and discharge private
names only after proving that every obligation survives or has settled.
Projection includes the frame demands, `A` and `B`. Keep a reduction
only if it holds under every admitted substitution or represent its
condition explicitly. [Generalized Points-to Graphs](https://www.microsoft.com/en-us/research/publication/generalized-points-to-graphs-a-precise-and-scalable-abstraction-for-points-to-analysis/)
motivate conditional memory updates. Argi must additionally preserve
linear routes and temporal checks.

Associativity holds for the denotation. Approximation at different
boundaries may lose different facts. Each grouping must still cover every
actual outcome, failure and access.

Treat a verified contract as a permitted transition in this same language.
For **each** implementation and each legal entry and frame, establish
its prerequisites, exclude bad prefixes and show `N_impl ⊆ N_contract`
and `A_impl ⊆ A_contract` after projection. Every applicable outcome must
deliver its guaranteed rights. A contract permitting consumption on a
particular outcome must say whether a live owner remains on other outcomes.
Unexpressed alias requirements prevent erasure. Static calls may use
their inferred conditional requirements. A Virtual caller uses the public
interface even if only one provider is present.

Keep the handle slot, captured receiver, named region and any intermediate
traversal distinct. Recheck a mapping if intervening code could have
retargeted a field. A bound on the receiver does not include arbitrary
stored references. `where {}` leaves access unknown. Unknown effects cannot
meet a closed bound. Without proved order, authorize all public accesses
at entry. Foreign access bounds remain audited and cannot license hidden
reference writes, acquisition, callback isolation or publication.

### What must survive a public interface

Respect the direction of each [existing clause](../description/134_virtual_types.md#safety-across-implementations).
A permission overapproximates what an implementation may do. A guarantee
must hold on every applicable return. Never upgrade one to the other
after substitution.

| What a caller needs | Enough evidence | Tempting but insufficient |
| --- | --- | --- |
| Keep a possibly borrowed result usable | Bound all possible dependencies and retain their observations | A live receiver with an expired captured target |
| Write to the original input via the output | Exact referent relation such as `refers_to` plus current authority | `depends_on` allows other origins |
| Recover the same by-value owner | `transfers` with the actual leaves and obligations | `owns` permits fresh ownership |
| Destroy an owner extracted from hidden storage | A valid result with all possible release duties and dependencies, checked on every alternative | `from_storage` alone permits dependencies. It cannot identify a member or guarantee ownership |
| Discharge the source population | Proved `empties` after all applicable cleanup, with the member routes accounted for | `retains` permits retention or disposal. A lookup miss gives no global information |
| Use a range returned by an erased provider | An established range bound to a result role and an accessible grant over its usable extent | `owns`, a raw address, or a fresh temporal identity |
| Act after a wait | A guarantee for the matching invocation and phase, including publication and remaining result custody | A successful method call, a completed sibling or an access bound |

**Example of the missing positive guarantee.** The current
[Allocator contract](../core/memory/heap_allocation/Allocator.rg)
allows an owning success with dependencies. A heap can create a backing,
an arena can delegate a subrange and a pool can reissue a retired slot.
Requiring a fresh physical allocation excludes two of these. Assuming
that every instance of the result type contains an accessible range
would grant access without evidence.

Require a checked guarantee on the success payload identifying a range
under its control. Use an existing explicit resource carrier in the
public result when it suffices. For private layouts allow an abstract
output role mapped at construction, analogous to the named receiver
region. Bind the backing coverage, parent restrictions, lifetime,
usable mode and release disposition together. The provider may hide the
exact base. The library still checks actual size and alignment before
access. The checker must distinguish an unspent acquisition from an
established range. The former cannot be read. The latter cannot be spent
to establish a second independent range. Require this same distinction
when a result crosses a recursive or generic boundary.

Require a separate bound for what the provider can do **during** the
call. A result guarantee cannot stop an allocator from calling back
into the growing collection. For a provider with unknown effects keep
the collection closed during the call, check all possible impacts,
then revalidate the saved operands or reject the operation. Do not
strengthen `where {}` or inspect one lucky dispatch target.

**An owner retains its own operation requirements.** A factory can be
portable while its release method is confined. Preserve an operation's
proved access bound, execution requirements and capture mapping on the
particular value. Use the common guarantee after joining values unless
a surviving guard distinguishes them. If a contract leaves portability
unspecified, sequential use can still work. Remote use requires a
stronger checked interface or a different provider. Do not synthesize
a runtime provider lookup to save a static proof.

## A population of live values

The [current finite implementation](safety_consolidation.md#owner-populations-across-calls)
exposes at most one incoming selection. A helper can return a guarded
extension of its input remainder by multiple actual bundles. The closing
frame uses [correlated draws](sparse_effect_graph.md#a-linear-remainder-in-the-graph)
for a finite population. Binding one rank preserves the other selections
and the complement. This removes the need to choose each member at
extraction, while keeping a term for every actual occurrence. The
inductive representation below must justify replacing those occurrences
by a bounded description before accepting arbitrary growth.

A closed domain `D` denotes a finite partial map of logical positions
to actual value bundles. Compile it as one linear responsibility with a
member schema and possible hidden dependencies. The size of the map
can grow without limit. Its entries need no per-element compiler record.

```text
occupied selection      D = {k ↦ v} ⊎ R
take                     D → (v, R)
put                      (v, R) → D     with k vacant
lend                     D → D plus a bounded observation of v
```

`⊎` requires disjoint positions and ownership. Captures can alias. Attach
the accounting right once at establishment or partition. Moving the
carrier preserves this right. Its former aliases still designate the old
place. One backing can host several domains. One lifetime can bound them
all. Neither a backing nor an anchor by itself identifies `D`.

Open only the authorized position in the current version. Exclude
conflicting openings and reentry through aliases. Close with the actual
contents and captures on each exit. This uses a restricted form of
[folding and unfolding](https://viper.ethz.ch/tutorial/predicates.html).

### What the implementer supplies

Use the [minimum interface](#the-minimum-interface) equally inside and
outside core. The first grant of administration for a population needs
a vacant range, an authorized partition or a transfer of an existing
set of values and their duties. An imported initialized representation
needs explicit foreign evidence for those values and their dispositions.
A lifetime anchor, an empty struct and a second pointer into the same
bytes cannot each establish a new population. Repacking or changing
element layout first accounts for live occupants and outstanding views.

**Position.** [Current selection](../core/memory/heap_allocation/StorageRange.rg)
exposes `$&T` before occupancy is established. Migrate to the
[existing slot handle](../core/memory/MaybeUninit.rg). Its pointer and
index can widen a low-level argument compared with a pointer alone.
There is no extra field per stored element. Preserve logical indices
where address alone is ambiguous. Remove the intermediate conversion
in `_trusted_uninit_select`. A transfer operates directly on the
[bound endpoint](compiler.md#a-transfer-with-two-hidden-endpoints).
Only a borrow of an occupied member produces an ordinary reference.
This migration concerns opaque positions. A checked lexical place with
known vacancy can still be designated for initialization.

**Member.** Bind the domain at each endpoint of the
[opaque operations](../core/memory/opaque_ownership.rg), including
relocation. Spending an opening through a copy consumes the same right.
Reselecting that position still needs a current membership premise.
Borrowing needs occupancy and a bound that expires before withdrawal.
A mutable projection must record new captures and cannot leave a hidden
hole. Retain all possible external dependencies, even stale ones, until
exhaustion. A member can block destruction of a root owned by another.

**Exhaustion.** Use one consuming selection with outcomes
`empty | selected(k, v, R)` on the *incoming* domain. The physical
decision can use an existing index, free list or length. The library
vouches that it reports exhaustion exactly on an empty domain and
otherwise selects a real member. A lookup for a specific key has a
weaker absent case and cannot substitute for this operation.

| Decision on this version | What the continuation receives | What it owes |
| --- | --- | --- |
| Exhausted | The same domain with no members. The range and release obligation still exist | Dispose or reuse the range. Preserve all earlier extracted duties |
| Selected | The actual member at the chosen position and the remaining domain | Restore the member, route it to a destination or run its cleanup. Keep responsibility for the remainder |
| Interrupted or failed before selection | The actual incoming domain | No conclusion about emptiness. Keep or dispose the entire remainder |

The split can be entirely logical. Keep `v` at its current address until
the selected operation moves, edits or destroys it. No list of identities,
new runtime iterator or extra element copy is necessary. For a fallible
operation after selection the selected value is already accounted for.
Any temporary owner and outstanding remainder need a disposition on
the error edge. Moving to a second domain needs both endpoint rights.
Moving within one domain opens it once and updates the residual map
with both changes. Two independent post-states for the same map would
lose one change.

The compiler binds the choice to the evaluated domain version. A copied
decision can describe that past observation. It cannot open a second
member, clear a later insertion or turn an early `break` into exhaustion.
Even if the library supplies the runtime tag, check the selected
continuation for every possible member allowed by the schema. Reject
known contradictions and a reachable nonempty exit lacking a carrier.
No operation turns a live domain directly into an empty one by assertion.

A false report can still skip real owners. The traversal and every
writer that could invalidate it belong to the audit. Merely wrapping an
unverified traversal in a fold does not prove coverage. Retire
`trusted_opaque_mark_empty` as an independent proof for such populations
when the new choice is available. The clearing of retained dependencies
is a consequence of proved exhaustion.

**Implementation shape.** Have the library compute its next candidate,
for example an optional position from a cursor. One explicitly trusted
operation binds that decision to the current domain. On a hit, the
subsequent transfer consumes the opening. Until then keep the selected
member accounted for and prevent incompatible access. On exhaustion
there is no selected member. The raw option alone proves nothing.
Keep this intermediate relation inside a library operation where
possible. A caller of a consuming iterator sees an ordinary optional
value, with custody on the present arm. A fused relocation can use
the same decision without materializing a temporary element.

In the current [array destructor](../core/lists/DynamicArray.rg) the
length remains fixed as the cursor advances. The residual population
is the unvisited suffix, even though the recorded length is nonzero.
Bind the decision to that suffix on **each** step, including the final
one. A lookup miss in a sparse pool can instead require advancing past
several holes before the library can make the same decision. Neither
strategy requires the checker to recognize a loop or cursor. Replacing
only the final `mark_empty` call with an assertion about a counter
would leave the transfer of the earlier members unjustified.

### Working through growth and destruction

Use `DynamicArray#(String)` as the example. Each installed String has
its own disposal duty, initialized contents and a captured release
provider. The provider can be common to many Strings. Verify that
insertion establishes the member schema and opening works for **any**
member satisfying it.

1. Reserve a compatible second range. Refusal preserves the contents
   and view epoch if no earlier effect changed them. The moved argument
   still needs its failure cleanup.
2. On growth invalidate affected views before displacement. Partition the
   original members between old remainder, in-flight value and new range.
   A shift uses the same rule within one domain. Check dependencies on
   the source itself before relocation. Use one physical commit when
   exposing an intermediate state would change semantics.
3. At exhaustion release the old range. If a middle step can fail, account
   for both partitions and the in-flight value on that edge. Require a
   non-failing commit if there is no such disposition. There is no implicit
   rollback.
4. Insert into a vacant slot. Its value is owed before length changes.
   Publish only a consistent representation and invalidate affected views
   even on in-place mutation. Prevent callbacks from seeing an open state.
5. Opening an older element gives an actual stored value, including its
   release capability. A new borrow uses the current bounds. Old views
   stay stale. In a consuming `for`, `continue` cleans the current binding.
   Early exit also disposes the iterator's remaining members.

[Release](../core/memory/heap_allocation/Allocation.rg) currently calls
the provider before retiring the range. Withdraw ordinary access for
the whole interval in which the provider can free bytes. Require exclusive
disposition of that extent and a separate bound on provider accesses.
An unknown contract cannot prove absence of reentry. A raw free remains
an audited physical action.

A heap grants a new range. An [arena](../core/memory/heap_allocation/ArenaAllocator.rg)
partitions a parent and retains its generation. Reset checks outstanding
obligations. A pool retires a use before reissuing a slot. Folding lexical
storage transfers its existing cleanup and excludes conflicting ordinary
use. Require separation of independently usable ranges at grant or
partition, allowing parent containment. Retain the current `preserve`
protection until every producer supplies that evidence.

**Change the allocator during growth.** Suppose a list backed by an
arena grows on the heap. One String in it also uses the arena. After
migration, old element views are stale and the new list backing can be
independent. Resetting the arena can still invalidate a String's release
route. Check the retained member dependencies independently of the old
backing. Conversely, if only the former list backing depended on the
arena, keeping that dependency forever would make this migration
pointless. Distinguish the old range's dependencies from those of
the members when folding. After extraction, emptying the list cannot
release a provider still required by the returned value.

## Execution and publication

Applications choose a provider through `Virtual#(Executor)`. Use `async`
when inline execution is acceptable and `concurrent` when the job must
be able to progress independently. Both use `await` and the same ownership
rules. Forwarding preserves the request's progress requirement. Only
the former permits `execute_inline`. No programmer needs to name a native
thread to use the API.

Authority belongs to a logical execution. Native thread identity, scheduling
policy and transferability of a particular value are independent. Treat a
submission as one sealed responsibility `r` binding the selected worker,
evaluated packet, invocation, captured grants, latent cleanup and result
destination. The authority to start it is linear. A numeric handle, matching
layout or second packet with the same fields cannot substitute for `r`.

| Transition | Custody and access |
| --- | --- |
| Prepare | Evaluate the inputs first. Reserve the actual grants, including lifetime protection. Hold any moved input in the submitting scope for this offer. A provisional byte copy has no independent cleanup |
| Refuse before acceptance | Release that offer's reservations. The submitting scope still owes cleanup or explicit return of the actual input. The caller's earlier `~` remains a move |
| Accept | Before the worker can act, transfer the owned input once or admit the borrowed packet under its grants. Finishing the synchronous copy releases its source buffer only. Captures remain protected |
| Run | Validate the worker with its actual input, accesses, isolation and latent cleanup. Include borrowed targets, external providers and possible aliases of moved resources. Keep the affected caller locations unavailable for conflicting use |
| Fail to join | Keep the receipt and obligations. Cancellation, polling and a failed wait publish nothing |
| Complete | Authenticate quiescence and visibility. Apply the worker's possible post-effects to the protected state, preserve unrelated caller changes, then discharge the matching restrictions |
| Claim or discard | Move an initialized result once or execute its cleanup under the required authority. Keep worker errors distinct from transport errors. Dropping a future must arrange completion before disposal |

**A provider can start, wait and then return an error.** The
[example provider](examples/worker_owned_result/main.rg) does this.
`completes_execution(request)` on that outcome can establish absence of
pending work. It does not imply refusal. [The typed adapter](../core/tasks/future.rg)
also consults acceptance of the bound output reservation. Preserve this
correlation as an authenticated phase of `r` instead of inferring it from
the public result. The started-and-settled path owes disposition of any
result and cannot reactivate sender cleanup. If a failed join leaves work
pending, the provider cannot return an outcome promising completion.

In [the native adapter](../core/platforms/shared/task.c), the inline
callback can finish before the submitted flag is recorded. That observation
reports the earlier handoff. It cannot itself be the instant of transfer.
Keep a single responsible party even during reentry. Join, buffer release
and typed result extraction may occur at different points. A result cannot
borrow a worker frame, and a different invocation with the same entry
address cannot claim it.

The executor's own access to the packet and its state belongs in its
method bound. Charge the bound worker's effects to the execution it
receives. A forwarding provider cannot use that delegation to read a
captured object. The caller still checks both sets against its own grants.

For borrowed task inputs preserve the declared loan modes even if the
worker body does less. For moved inputs establish portability, availability
of every operation that may execute there and protection against outstanding
aliases. A worker can destroy an input or change its captured deallocator.
Completion cannot restore its old value. The current
[deallocator bound](../core/memory/heap_allocation/Deallocator.rg)
checks receiver access and foreign authorization but does not certify
remote cleanup. A worker's own failure cleanup and the
sender's disposal of an unclaimed result are different calls.

`$$&place` changes access immediately, including when its result is dead.
It reserves the ordinary owner's recovery right. Treat the owner operand
of recovery as a designator. Do not materialize a generally usable ordinary
pointer to shared storage. Require the exact place, completion of every
execution retaining that epoch and valid end conditions. Unused visible
copies may remain. Recovery invalidates all shared copies and cannot
refresh earlier ordinary aliases. Limit representation views to the
defining module's audited protocol.
Facts about mutable protected contents survive interference only under
that invariant or a still-live acquisition. An atomic operation supplies
no grant over another object.

A library's `ExecutionWitness` can justify return of its own exclusive
loan under an explicit synchronization promise. It cannot certify worker
acceptance, grant a reference to arbitrary foreign bytes, or settle a
different invocation. Align callbacks, globals, selected cleanup, erased
providers and external effects with the same admission rule. Keep opaque
retention of borrowed executions, loans escaping their iteration and
unproved shared protocols outside the supported fragment. A count of
running tasks cannot replace individual completion obligations.

### One challenge across all boundaries

Take a pair of owners whose cleanup writes through saved observations
`p` and `q`. Open the pair, route one child through an erased exact
transfer, and leave the other responsible for its own cleanup. Reverse
the selection under the same guard.

* A worker borrowing the selected capture excludes the other destructor
  exactly when the targets can conflict. The existing
  [distinct](../tests/feature_tests/concurrency/477_owner_capture_loan/main.rg)
  and [alias](../tests/feature_tests/concurrency/478X_owner_capture_alias/main.rg)
  programs exercise a tracked slot and a loan. Both owners stay with the
  submitter.
* An actual handoff additionally needs transferable contents and authority
  for the selected cleanup. Follow refusal, accepted completion with a
  result, accepted completion followed by provider error and a failed
  wait. At no point can sender and worker both own the selected child.
* Hiding the pair as one member must preserve its internal field relations.
  Taking two arbitrary members instead proves distinct custody, but their
  captures may coincide. Without an explicit relation there is no proof
  permitting concurrent conflicting operations. Require named selections,
  serialize the use or report the missing evidence.

## Finite interfaces for loops and recursion

**Freeze what a cycle can say.** Retain a finite set of typed roles for
entry, current values, exits, active observations, resources and queries
about the surrounding frame. Structural paths come from a finite body,
signature or contract. A recursive edge rebinds roles. It cannot append
another projection to a role or keep another guard from a previous visit.
Keep names for observable individuals. Fold anonymous members only into
an inductive owner. A label such as “older allocation at this site” proves
neither life nor death.

**Challenge one arbitrary obligation.** For each concrete obligation,
including one first issued on an arbitrary future iteration, ask where it
can go. A split sends it with the selected member or keeps it with the
remainder. The guard must agree with the value and captures. A lost or
duplicated obligation has an individual witness. Proving the rule for
every witness avoids counting the population. It does not prove presence
of a member, absence of other readers or separation of two captures.

**Keep entry and current roles together.** For instance, a loop reading
through `p` before replacing through `q` can fail on its second visit
when the inputs alias. Under a disjoint binding the original observation
can remain current. A closure computed from one particular pair cannot
serve both callers.

**Validate inclusion.** Use a fixed dictionary of guarded claims about
normal outcomes, failures and accesses. Join by retaining common proofs.
Each strict change loses at least one claim. Check the final header
relation `H` against `Id ⊔ (H then Back) ⊑ H` for every entry, including
condition evaluation and `continue` cleanup. Compose exits separately.
For a recursive group check `Body_i(S) ⊑ S_i` simultaneously under each
entry contract. A prefix can fail without another header visit or return.
Losing a necessary proof yields a diagnostic.

The [technical argument and counterexamples](sparse_effect_graph.md#proposed-finite-interface)
give the assumptions, abstract domain, transfer requirements and limits.
This bounds changes to the candidate. A terminating, conservative
projection and its precision on actual programs still need demonstration.

## Cost and stopping rules

These are design bounds, not measurements. Let `n` be the size in nodes
and edges of a reduced callee, `p` the interface size, `u` the total
producer/consumer links processed by reduction including revisits, `a`
the alias and footprint work, and `q` the cost of checking and projecting
claims.

* An independent graph copy costs `Θ(n)`. With indexed ports, constant
  expected lookup cost and bounded local rewrite cost per link, account
  for `O(n + p + u + a + q)` per splice plus any final compaction scan.
  Unaffected interiors should need only the copy. Resolution should
  depend on live uses and selections. Do not retain a parent chain or
  dead nodes for later repair.
* `r` exposed roles can require `Θ(r²)` pair relations. With `g` guard
  contexts and `m` candidate literals, a full clause dictionary has
  `O(g m)` positions per outcome. Allocate for actual dependencies.
  For ground implications with a fixed set of contexts, indexing premises
  and counting unsatisfied premises allows linear propagation in the
  number of instantiated rule incidences. Count the cost of instantiating
  them too. This bound excludes alias discovery and case generation.
  A Boolean decision per branch does not preclude `2^k` interacting
  cases for `k` decisions. Even a small published result can hide this
  cost. Acyclic expansion can be exponential in call depth when each
  level duplicates independent surviving effects.
* For `h` interfaces with fixed dependencies, `b_i` clause positions and
  `d_i` direct dependents each, a worklist initially assessing each one
  and notifying on strict change needs at most
  `h + Σ b_i d_i` assessments before validation. Include self edges.
  Multiply by the largest full assessment cost, including temporary
  alternatives and projection. Count storage for live publications,
  dictionaries, reverse links and peak scratch separately. No bound on
  any of these follows from a small number of iterations.

Record these quantities alongside elapsed time and peak resident memory
on the same programs reaching the same semantic operation. Include the
number of cases *before* factoring, failure predicates and repeated
origin queries. A resource limit can stop compilation with a distinct
diagnostic. It cannot certify safety.

### What should disappear

Measure the surface that carries the proof independently of retired
implementations. Count lines before the first top-level `test` in
each file. This includes comments and some test helpers.

| Module in [safety](../src/4_semantics/safety/) | `9dd16b2da` | `1387dbe80` | `de7643ea0` | `f70752532` |
| --- | ---: | ---: | ---: | ---: |
| `function_effects` | 6,780 | 7,114 | 7,019 | 7,079 |
| `effect_summary` | 5,164 | 5,491 | 5,789 | 6,004 |
| `effect_instruction`, `value_shape`, `value_ports`, `structured_flow`, `compositional_checker` | 1,745 | 1,810 | 2,096 | 2,127 |
| Total | 13,689 | 14,415 | 14,904 | 15,210 |

Two files contain 86% of this surface. Count the number of rules
that must change together for one new operation. In particular,
`compileFlow` determines both the demanded interface and the effects
of its consumers. The [aliased field](safety_consolidation.md#one-place-seen-through-two-arguments)
illustrates the danger of deciding alias behavior from the kind of
port allocated at either end. Require one version relation for current
contents and a separate frozen observation. Moving either decision into
a helper does not remove a rule.

| Current mechanism | Replace when |
| --- | --- |
| [Operand and origin recovery](../src/4_semantics/safety/function_effects.zig), including sentinel matching in `acquisitionGuard` and initializer inspection in `workerTarget` | The authenticated producer returns a guarded value carrying its outcome or callable identity. A copied, reassigned or forwarded value needs no syntax lookup |
| [Positional capture roles](virtual_execution_safety.md#separating-uses-from-retained-roles) in model refinement | Whole-frame absence is checked. Replace positional alignment when a public mapping can authorize independently captured roles once at construction. Dispatch must keep using only the public relation and evaluated handle |
| Consumption by searching for copies of a selection | Copies use the same obligation identity. Reselection still needs a domain premise |
| Path-counting to reconstruct transfer coverage, pairing alternatives and looking for repeated effects | Each primitive conserves its routes, composition and projection preserve them under aliases, and cyclic claims pass the independent inclusion check |
| Private runtime knowledge of library layouts | The backend receives the checked destination, physical geometry and conditional cleanup action. Preserve [flags and companions](sparse_effect_graph.md#execution-metadata-inventory) wherever their runtime consumers still need them |

At `f70752532`, 15 of 40 modules in `src/4_semantics/safety` are reachable
from the [internal tests](../src/internal_tests.zig) but outside the
static import closure of `main.zig` and both benchmarks. This estimate
follows literal relative Zig imports outside top-level tests for the
three non-test roots. The 15 files total 37,136 lines. The retired
[checker](../src/4_semantics/safety/checker.zig) and
[summary inference](../src/4_semantics/safety/summary_infer.zig) account
for 31,503 of those lines including 277 Zig tests. Classify each
assertion by guarantee. Move behavioral controls to the production
frontend, preserve independent concrete oracles and retire tests of
obsolete representations with their implementations. A retired analysis
that calls the production reducer cannot independently validate it.

Review proof reuse separately. [Bytecode lowering](../src/5_codegen/bytecode/lower.zig)
still imports the old proof batch via its cache interface. Replace
that dependency with validated publication identities or keep reuse
disabled where they are missing. Trace contract paths, annotations,
physical cleanup and cache invalidation before deleting shared facts.
An import graph measures coupling. It cannot measure generated code,
runtime overhead or how many lines can be deleted safely.

Keep the present checks until each replacement has that justification.
A new constructor should describe its structural inputs and selected
operations. It should not add another interpretation of access or custody
to both the lowering and the graph.

Native cleanup flags can encode a real branch-dependent choice of
destructor. A reference companion can locate the flag to clear on an
indirect move. Eliminate either only when the runtime target and action
follow without it. An unprepared range cannot promise those operations
until its owner supplies the necessary representation. Keep the VM's
own memory boundary. Use the same transfer at persistent and compile-time
entry, retaining committed roots and discarding tentative effects on
rollback.

## Evidence required for implementation

The [adopted rules](#adopted-interface-rules) settle the semantics.
The [bounded authority model](../tools/RESOURCE_AUTHORITY_MODEL.md)
does not prove them sufficient. Check representation independence,
projection of duties, closure on real collections and the cost of the proof.

For a subsequent implementation review, demand three things together.

* The same value and remainder survive direct, wrapped, erased, hidden
  and execution boundaries, including alias substitution and failure.
* The same interface admits a closed proof under repetition and recursion
  or reports exactly which evidence is missing. Inability to prove an
  operation, an internal inconsistency and a witnessed violation are
  different outcomes.
* Each new rule displaces an identified mechanism or explains a genuine
  semantic distinction. Stop if it requires a library name, reconstructing
  a producer or retaining unbounded history. General lock verification,
  arbitrary heap shapes and numeric induction are outside this design.

## Research basis and limits of the analogy

These sources inform the design. Their results do not establish
soundness for Argi.

- [Bornat et al., Permission Accounting in Separation Logic](https://flint.cs.yale.edu/cs428/doc/permission.pdf)
  develops fractional and counting approaches to read sharing. Use conservation
  and compatibility as a basis, without making each ordinary alias exclusive.
- [Iris](https://iris-project.org/) and [RustBelt](https://plv.mpi-sws.org/rustbelt/)
  demonstrate resource/invariant reasoning and semantic justification of unsafe
  library abstractions. Argi still needs a bounded inference procedure
  for its own operations.
- [Swift SE-0414](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md)
  provides a concrete precedent for contextual transfer based on connected values.
  Its isolation regions are not automatically Argi's physical access regions.
- [Pony reference capabilities](https://tutorial.ponylang.org/capabilities/reference-capabilities.html)
  illustrates local mutable aliasing with restricted sharing/transfer. Its
  reference-capability discipline should not be presented as Argi's semantics.
