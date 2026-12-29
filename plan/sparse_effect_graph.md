# Sparse compositional effect graph

Use the [architecture decision](resource_authority.md) for what must
be proved, and this note for representation and proof obligations.
The existing graph is the active implementation. The finite cyclic
interface below is a design under review.

A graph has to represent [three observable relations](resource_authority.md#what-a-function-must-publish).
The usual pair of normal transitions and reachable violations suffices
for some clients. An access contract can also distinguish a temporary
write from no write at all. Preserve relevant prefix accesses, even
on divergence and even if later stores restore the entry value. They
can share the nodes used to check access at each reaching version.

## Production path

[Structured flow](../src/4_semantics/safety/structured_flow.zig) supplies
evaluation order and control edges. [Lowering](../src/4_semantics/safety/function_effects.zig)
binds semantic operands and emits [elementary instructions](../src/4_semantics/safety/effect_instruction.zig).
[EffectSummary](../src/4_semantics/safety/effect_summary.zig) is the
reduced graph. The publisher caches a function's parametric effects in
local coordinates. The [checker](../src/4_semantics/safety/compositional_checker.zig)
examines reachable obligations at closed roots and validates descriptors.

Use one semantic operation for a direct instruction, an ordinary call,
selected cleanup and a verified contract. The lowering resolves operands
in evaluation order. It must not infer the meaning of the same access
again from an initializer after another argument has changed storage.

### Reaching versions at a use

Use the **evaluation** as the unit of transport. A source location alone
cannot identify a result. The same expression may be evaluated on another
branch or at the next loop header. Structured flow gives an intermediate
producer a continuation and a private value layout. A named destination
can receive the same ports directly. Both layouts come from the value
type. Private coordinates are reusable after consumption and disappear
when the function publishes its effects.

Schedule a nested call before its consumer. If a later operand could
change memory, finish the earlier evaluation first. In `f(p&, g())` the
first input is already a value. In `f(p, g())` the first input is an
observation. Reading through it inside f needs the memory versions after
g, checked against the saved versions. Moving an owner must also vacate
the source before evaluating g. A path with no continuation still owes
every check up to the point where it stopped.

Ordinary calls and selected cleanup use `CallTransition`. Evaluate the
argument obligations against the incoming graph, substitute the callee
interface, and run the continuation on normal returns. Even a call with
a fixed coordinate map can have an argument that depends on a reaching
observation. An empty origin map means all coordinates are fixed.

The [call frame](../src/4_semantics/safety/call_frame.zig) describes
borrowed places and evaluated values on the edge. It contributes no
nodes to the published summary. Use the resolved input binding for both
graph composition and the linear proof. The composed effect decides
whether a normal return exists. On that return, inspect the callee's
entry-relative terms to distinguish retention, transfer and destruction
even if substitution folded an entry token to a fresh identity. Claims
belong to one application and must cover each outgoing token exactly
once across the relevant guards. A terminal effect keeps its reachable
violations without requiring a cleanup delta for an unreachable caller.

For an exact field selection bind the version and token to their physical
ports while keeping the parent observation for reads. Occupancy uses
the token as its coordinate and has no separate write. Two changed
inputs naming one component must agree after substitution. A forwarded
input cannot undo a write through another argument. To prove an exit
unchanged, follow its decisions using actual storage identities. A
missing binding or two different symbolic port numbers cannot justify
taking the non-aliasing path. The holder's grant
can still cover both positions without making them the same place.

An invocation always has a transition, even when the callee has neither
a normal return nor a diagnostic. In that case the transition evaluates
the arguments and stops before the continuation. Within a function, carry
the ordered obligations along the whole path. Publish them at exits, at
dead ends and when a cycle stops expanding because a previous state
covers the successor. This accounts for a failure in argument evaluation
or result installation followed by an infinite loop through a pure body.
Inspecting the callee's checks alone would miss both failures.

A fixed access names a generation **port**. Its index identifies storage
even after the generation term changes. A stored access reads a reference
origin **value**. Both enter the same selection operation, paired with a
separate observed version. Check backing and time before use. For a write,
check the RHS before demanding commit authority. Staged operands must
preserve the selection and cannot invalidate its backing. A future operand
that can revoke the target needs a frozen selection and revalidation at
commit. Never reload the pointer to approximate that proof.

Open instructions and instructions connected to a prefix both enter
`applyStream`. The latter imports that prefix once. Reads see prior
definitions through the builder's pending writes. A selected store emits
the definitions for its possible targets. The same write order as a direct
store reflects them onto later aliases. A frozen call exit already needs
the final value at each port, so it includes the reflection there. Applying
both reflections would replay a conditional store. Only the publisher
projects the final definitions and removes dead terms.

Instruction producers submit the same ordered obligations for constructor
payloads, extracted variants, acquisition arguments and erased receiver
access. Only the instruction stream determines whether evaluation needs
the incoming storage versions. Acquisition outcomes issue a receipt on
success and require vacancy on failure. The success bit outlives receipt
consumption.

### Execution permissions

Checking that a place is lent under a particular receipt is a predicate.
Returning the grants for that receipt is one ordered event, even when
several places are lent. Check all named participants before returning
any of them. Each use sees only preceding events. The exit sees all
events. A release of a formal receipt can affect an incoming suspended
grant after binding. Keep that event even on a terminal path if a later
diagnostic can observe it. End of packet copy and worker completion have
different sets of grants. Neither event changes the observed generations.

A closed Virtual access bound has two obligations. Compare the implementation's
reachable graph checks with the readable and writable inputs, including checks
on divergent paths. At the call, demand the declared access against the
evaluated observations even if the implementation ignores an argument (461X).
For direct access-only methods the same proof checks that the implementation
preserves the input state. Reading a representation through a trusted view
still requires a declared receiver read under a closed bound. Sharing permits
the access mode but cannot discharge an empty footprint.

For an erased receiver, first read the handle slot, then validate the
saved observation and apply the same bound as at a resolved call.
The pointer to the handle is readonly even for a concurrent receiver.
Only the receiver can change layout. Its permission must match. The
[erasure proof](virtual_execution_safety.md#erasure-at-an-execution-boundary)
checks each implementation at construction. Dispatch composes the public
relation. An optional [capture frame](virtual_execution_safety.md#a-receiver-with-no-captures)
uses a structural guard that can remain symbolic across calls.
An erased method cannot keep a hidden backing or generation obligation
that the caller never checks.

An unconditional `transfers(output, input)` can move a complete owner.
Match the root token, optional child tokens, saved origins, generations,
backing evidence and tags at the same relative paths. Check every normal
return for both exact forwarding and a vacant source. Check access on
all paths. A local move is compatible with `no_access()` even when its
eventual destructor uses a stored reference. An implementation reading
that reference must declare the access. The caller operates on the
already evaluated operand. Replaying a move to recover its origin would
consume it twice. This rule does not describe a fresh owner, conditional
ownership of a result, a hidden execution or a mapped domain.

A plain local record can keep a single initialization fact while exposing
selected fields as addressable positions. The same layout walk partitions
result storage and locals. Result fields need independent initialization
facts. Locals with a complete initializer need extra ports only for exposed
paths. Open these at declaration and retire them at scope exit. A parent
access checks all overlapping positions. Independent siblings retain their
own permissions and generations. A nested exposure cannot split an already
exposed parent without also tracking the effects of whole-parent aliases.
Reject that combination until the graph can express both.

The origin of a shared observation names the region's shared grant port.
Storage overlap uses the region. Reading through that observation checks
the reaching grant, backing, occupancy and saved generation. The same
selection denies writes. Only ordinary origins can collapse to bare
region indices during call binding. Collapsing a shared origin would
change which grant a callee checks. Renewing a grant never updates
snapshots held by existing observations.

A direct read or write of a supported mutable module scalar requires
authority even though its occupancy is constant. The graph names the
module binding in the global semantic unit. Its identity survives argument
substitution and cannot alias a parameter by numeric coincidence. Reuse
the ordinary ordered checks for this requirement, including on paths
that never return. Repeated demands can collapse while the execution's
grant is invariant. The closed sequential root supplies the grant.

Taking an isolated callback address establishes a separate entry, even
when the constructing execution never calls it. Verify repeated invocation
and isolation at that boundary, then discharge the ordinary body summary
without ambient module authority. A helper or destructor shared with the
sequential entry keeps its requirements in both contexts. This covers
address formation for closed bodies with plain inputs and scalar or void
results. Indirect invocation still needs an explicit account of grants.

A closed evaluation also lacks ambient module authority. Its caller
checks the actual values against their freezable types before binding
known decisions in the ordinary summary. A Bool or two-way tag can
exclude a failing branch. Arbitrary external data cannot. Check the
instantiated obligations before spending execution fuel. Neither an
excluded branch nor a grant supplied at a sequential entry changes the
publication. The bytecode compiler still rejects references to runtime
storage that it cannot materialize in the closed evaluation.

The current erased access contract only accounts for argument regions.
Reject a hidden module requirement there. Before permitting an execution
that can suspend or return these grants, bind them to reaching versions
like other authority inputs. A fixed grant cannot model a change of
execution, and a module binding ID cannot persist across graph rebuilds
without rebinding.

## What survives a boundary

Use the [transition kernel](resource_authority.md#the-transition-kernel)
for the semantic roles and the [publication rule](resource_authority.md#what-a-function-must-publish)
for equivalence. A call hides locals, erasure hides representation and a
cycle hides the number of visits. In all three, quantify over admissible
substitutions, including aliases and active restrictions in the caller.

### One example across boundaries

Let x and y own distinct resources with destructors that use observations
of p and q respectively. The observations can alias after substitution.
Move both into d, extract one into z, attempt to retire p, then clean
up z and d.
A second program swaps the extracted element. Both programs have one
owner left in d and one in z. A still-hidden dependency may prevent
retirement itself. A visible observation can instead fail on later use.
A count plus a set of roots loses which destructor needs which observation.
That approximation may require checking both roots at both sites. It
cannot justify choosing a convenient live root at either site.

The same example distinguishes ordinary transport, hidden storage,
erasure and execution. Keep the following facts correlated under the same
decision in the graph. The table describes denotations, not new node kinds.

| Boundary | Success | Refusal or alternative | What must remain distinguishable |
| --- | --- | --- | --- |
| Ordinary move into a field | Selected field receives x and its saved p | Another arm keeps x with its previous owner | Field generation versus p's generation |
| Opaque insertion and extraction | d receives x, then z takes a selected member | A failed reservation precedes transfer, a partial traversal leaves a remainder | Selected member and remaining members cannot both own the same instance |
| Virtual factory | Returned owner carries its permitted captures | Empty outcome still accounts for consumed inputs | A fresh owner need not have fresh backing |
| Worker submission | Accepted request carries the payload or borrows it under a loan | Rejected start leaves the submitter responsible for cleanup | Handoff and lending have different effects even with identical bytes |
| Completion and discard | Matching completion restores its grant, result moves to caller or cleanup | No completion leaves the grant outstanding | Restored access cannot renew p or discharge the result |
| Host or persistent invocation | Imported assumptions and surviving values enter explicitly | Rollback preserves the previous committed state | No implicit empty world or reuse of retired identities |

### Applying the kernel

At the last point where the semantic graph evaluates an operand, produce
one selected place or captured value. Present an ordinary call, a selected
destructor, a verified contract and a primitive with those same operands.
Use the [same four operations](resource_authority.md#four-operations-on-resolved-operands).
A temporary carries its obligations even before assignment. Keep the
evaluation order and diagnostic provenance independently of the semantic
keys. Preserve the checked cleanup targets under exactly the guards that
commit the transfer. Neither backend may reconstruct those targets from
the source expression.

### Projection laws and refutation cases

For a boundary B, compare the entry and exit relation projected to B,
plus all reachable failures and relevant accesses, including on paths
without a return. Keep a private name if a surviving term can
distinguish its identity. Before hiding a linear carrier prove discharge
or a transfer to a visible carrier, including a domain or pending task.
A lost proof blocks publication. Existential hiding alone cannot prove
conservation. The following laws constrain different operations.

| Boundary | Required comparison | Counterexample to a weaker rule |
| --- | --- | --- |
| Call | An exact summary agrees with inlining. An abstract summary covers the inlined outcomes, accesses and violations | Two formals become aliases after the first write was eliminated |
| Virtual | Each implementation under public preconditions refines permitted outcomes, accesses and obligations | A temporary write restores the original value but violates a read-only bound |
| Opaque storage | Selecting an owned member leaves a disjoint residual responsibility with the remaining captures | Extract twice under one occupancy promise, or destroy the remainder through the extracted member's loan |
| Execution | Split grants at submission and rejoin only the matching outstanding grant on completion | An unrelated completion restores access, or a valid completion revives destroyed contents |
| Cycle | Entry and every successor are included after abstraction, including errors without return | A later iteration uses an early stale observation while the most recent owner is valid |
| Runtime | The emitted cleanup decisions realize the verified transition on each normal edge | An indirect move clears the reference slot flag and leaves its referent armed |

Keep these comparisons distinct. Exact substitution, contract refinement,
linear partition and abstract inclusion have different proof obligations.
They share the same identities, guarded leaves and ordered checks.

A destructor must preserve the borrowed places of its receiver. Prove
this at publication, when the full output graph is still available.
A direct change to a protected property cannot be hidden. A property
that only reflects writes at other places can keep its entry value if
every hit is the corresponding writer's post-value and the all-miss
path forwards the entry. Publish one ordinary separation obligation
per writer. Bind the test to the place even if a read-only parameter
omits the write grant. Retain the writers, their checks and any earlier
accesses. This proves a frame for the final state only.

### Current mechanisms and deletion criteria

The current publisher has one inference entry, `inferFlow`. A statement
outside structured lowering fails explicitly. The independent oracles
in `publication_test.zig` and `owner_transfer_test.zig` compare concrete
steps with the production DAG. Structural classification in
`value_shape.transport` still lacks a residual population, erased calls
have limited access proofs, recursive calls can hit a pending publication,
and pairing alternatives before reduction can still multiply work.

The [ordinary call controls](safety_consolidation.md#a-name-should-be-optional)
compare named and unnamed results. Their producer uses the callee's
published effect even for an unused argument. The former closed-call
evaluator, inference of an anonymous result from one forwarded argument
and separate numeric comparison schedule have been removed.

An owning move under a call or constructor also produces a typed operand.
Taking a field vacates its custody position and renews its version before
the next operand runs. Taking the entire carrier also vacates the root.
Both operations move the selected descendants, including receipts that
can share a path with the enclosing owner. The enclosing expression
consumes that captured value. It has no second opportunity to inspect
or move the original storage. Explicit destruction uses the same place
and access checks. At the call boundary a returned token competes with
destruction, forwarding and retention under the same guards.

For a tracked destination, the trusted initialization primitive uses
the assignment in its Argi body. Operand scheduling captures the source
once. Its typed leaves follow the same transfer as a payload extracted
from a choice, an exact erased transfer or acceptance of an offer. Check
the selected storage's liveness, grant and vacancy before committing.
The source can be an evaluated argument or a borrowed place. Account for
the complete entry property and compare its captures at their relative
paths using the call's substitution. A name of a referent in the callee
can bind to a saved origin in the caller. The physical initialization
still omits old-value cleanup. Replacing an occupied owner requires
executing its selected cleanup first.

The remaining limit is traversal after a selection becomes opaque.
A captured observation can already pass through a call. Reading further
fields of its referent still needs a stable path in some cases. Reject
an unresolved traversal until the graph can select those leaves directly.
Retire reconstruction of stable bindings as that selection replaces it.
Use the two owners to compare the same transfer under an erased contract,
hidden membership and a pending loan. The library's local traversal premise
cannot choose which observations an extracted member carries.

For cycles, specify a finite vocabulary of observable path roles, alias
relations, version comparisons, control predicates and residual obligations.
Project at backedges and recursive interfaces. A new allocation may rename
a role only after all surviving uses of the old identity have been accounted
for. Require monotone transfer and a finite-height inclusion argument or
a sound widening before admitting a new cyclic domain. Validate the final
post-fixpoint independently of the worklist schedule. Until then, general
convergence remains open. Do not equate passing a finite stress run with
a termination argument.

## Structural operands

Derive paths from [value shape](../src/4_semantics/safety/value_shape.zig).
Materialize the leaves demanded by effects, obligations and cleanup.

| Entity | Distinction that must survive substitution |
| --- | --- |
| Place and region | A typed path identifies a slot. The footprint determines potential overlap, including union layouts and opaque storage. |
| Stored value | Occupancy, active variant and structural payloads travel together. The destination keeps its own storage identity. |
| Observation | A selected storage identity and a saved generation. Copies preserve the snapshot. The current generation comes from the reaching storage version. |
| Dependency | A value may depend on several observed lifetimes. A dependency by itself cannot select a destination. |
| Physical provenance | A raw address can lose its evidence. A linear acquisition receipt authorizes establishment once. |
| Custody | A move transfers destruction responsibility. Replacing a value still accounts for the previous owner. |
| Authority | Access can be suspended while storage remains live. Completion restores only the grant associated with the matching loan. |

For a chain of projections, load each stored reference at its evaluation
point, keep traversal obligations, and select the next location in the
graph. An indirect write modifies the reaching versions of overlapping
storage. Preserve previously evaluated targets and snapshots. Keep choice
tags separate from custody so that a nested choice can carry either
borrowed or owning payloads. Today the lowering still has separate paths
for several of these operations. Remove them as the structural rules
pass the [integration cases](safety_consolidation.md).

### Reducing alternatives at a continuation

Two incoming effects can merge when the rest of the function cannot
distinguish them and they agree on every earlier obligation. Use the
same projection and equality as publication, with the remaining
continuation as an additional observer. No discharged check may depend
on a fact established by that continuation.

* Compute a conservative last use in the acyclic prefix. Count arguments,
  substituted ports, guards, indirect member selections and cleanup.
  A mention anywhere in the residual graph pins the name through the
  prefix. Public names stay fixed.
* Forget a private observation register, control bit or variant tag
  after its last use. The register includes the detached backing bit
  but never the backing's own state. Keep terms that still feed a check,
  another observation, a grant or a result. Cleanup is a use. A dead
  tag says nothing about whether an owner still needs destruction.
* Retired storage can lose its non-consumable acquisition origin only
  with invalid backing, empty occupancy and vacant custody. Never infer
  discharge from the absence of a reader.
* Once a private acquisition has no remaining direct name, a bijection
  can change its coordinate. Apply it to the whole graph including
  saved observations and obligations. Keep each live place distinct.
  No entry coordinate may change and no snapshot may be renewed.

This quotient removes irrelevant histories before composing successors.
The implementation uses a topological overestimate of future use. It
can keep extra distinctions on independent branches. Different visible
guards, obligations and live identities can still require different
alternatives. A finite cyclic abstraction remains a separate requirement.

#### Independent outcomes inside a frame

A caller can receive several unrelated outcomes before it consumes
any of them. There may be no predicate on the caller's inputs that
identifies which outcome occurred. Inventing an input would expose
a private decision. Choosing each differing property independently
would admit combinations such as an occupied payload with no owner.

Represent uncertainty in local and returned values by an ordered column and a projection
`draw(name, rank, column)`. A name binds a permutation of the rows.
A binary choice uses just rank zero of two rows. For example, project
`(true, true, fresh)` and `(false, false, vacant)` into three columns
with the same name and rank. Losing the tag leaves the other two
columns correlated. Equal columns share their terms and a uniform
column reduces to its only value.

Two new decisions may be independent only if the paths agree outside
the new tuple. The comparison covers all ordered checks and all
remaining roots under one injective renaming, including any previous
draws. A boundary hash only proposes partners. Missing one keeps both
paths. Entry conditions and potential aliasing still use their actual
predicates. They must not be replaced by independent private names.

* Use the role of the root to decide what may differ. Private tags,
  occupancy, custody and detached observations can vary together. Their
  terms may contain input tokens, saved generations, opaque selections
  and earlier alias decisions. For addressable state require a lexical
  place with neither acquisition origin nor materialized identity in
  either arm. A physical backing bit has indirect readers. Only a
  detached observation can vary its own saved backing this way.
* Keep the partial bijection produced by comparing the common roots.
  Import the second arm with those same names. An unmatched name can
  keep its number only outside the image of the bijection. Conflicts
  receive distinct names beyond the first graph. Each arm therefore
  has an injective renaming. Sharing a spelling between exclusive arms
  makes no claim that two live resources coincide. Interning identical
  terms keeps an unchanged selection out of the decision.
* Transport the selection as data. Pointwise reads and structural
  invalidation map a column once per distinct row term. Invalidating
  `s` in the column `[s, t]` gives `[absent, t]` for an independent
  `t`. Origin and snapshot keep the same name and rank.
* Ask the actual check. Align columns with the same name and rank,
  broadcasting ordinary operands. Discharge a check only when each
  row proves it with the existing facts. A relation used as a decision
  must have the same known answer for every row. Distinct ranks are
  **not** evidence of different captures. Never install a fact about
  one row as a fact about all rows.
* When an answer depends on the selection, bind just the requested
  rank in its source graph and retry that transition. A cursor retains
  the two operands at the seam once, irrespective of the number of
  remaining candidates. Each retry removes one row. A failed trial
  publishes neither effects nor obligations.
* A cut permits projections at transported roots, diagnostic predicates
  and the [remainder](#a-linear-remainder-in-the-graph). A silent guard,
  nested projection or change to a physical grant can force refinement.
  A decision made on a previous visit must never identify a new one.

This replaces the outgoing-edge demand scan. Keep the last-use pass for
discarding dead private registers, including the case of one graph
denoting several outcomes. Twelve independent Boolean choices need
twelve projections, two shared column cells and two constants. Asking
about one of them leaves the other eleven symbolic. A transition that
really distinguishes all k decisions can still expose 2^k combinations.

Pairing attempts at most one pending partner per incoming path.
Fingerprinting scans the graph and exact comparison visits pairs of
terms. Checking address exposure can scan the graph per differing
place. Pairing imports both graphs and discards duplicate terms.
Specialization copies the surviving graph for each arm. Measure these
costs separately from path count if wide tuples become the bottleneck.
See the [measurement](../docs/compiler-performance.md#independent-private-outcomes).

### One current state per place

The [two-argument counterexample](safety_consolidation.md#one-place-seen-through-two-arguments)
exercised a missing dependence across a call. At each program point, all
accesses selecting the same place must see the same current occupancy,
generation and responsibility for its contents. A selection can be
conditional. Keep its guard linked to those properties. Distinct formal
names alone prove no separation.

A by-value parameter has a private slot. Its contents can include an
observation of caller storage. Replacing the slot and writing through
the observation have different effects. Copying an observation preserves
its target and saved generation. Renewing one copy must leave older
copies stale. A pointer value, its slot and its referent can all have
different lifetimes.

The [property](../src/4_semantics/safety/effect_instruction.zig)
identifies a storage property separately from its spelling in a value
layout. A field holding an owner and a direct borrow can name the same
generation and custody. Both read the same ordered writes. A projected
field reached through an input may alias a second input. A by-value
field belongs to the new frame. A saved version never follows writes.
Overlap of permissions is a separate relation from identity of contents.

A read after a write records its dependence under the equality of the
selected places. A callee can therefore have several output ports
reflecting a single write. Only the producer writes again at the call
boundary. A reflected port must forward its entry on a miss and agree
with the reaching producer on every possible hit. Use proved separation
on normal return only for this exit proof. Reducing a prior violation
under a later condition would change its reachability.

Materialize a place when an operation needs its identity. A private
scalar may need only an initialization fact. Taking its address must
expose the reaching state, including vacancy. Ending a borrow ends the
grant. It cannot reset the contents or manufacture a new generation of
the referent. End storage when its actual lifetime ends.

An established address is an observation of a fresh region restricted
by the saved parent observation. The anchor can be different from the
one used later to select a slot or borrow a value. Carry the restriction
in the origin and snapshot so any later use checks the full chain, even
on a path with no cleanup or normal return. A region can be the unique
physical target of several differently bounded views. Strip bounds only
to compare locations or route a write. Keep each argument's own view
on entry and never install it as an unchanged physical postcondition.
For a conditional observation, project both halves under the same
decisions and check every reaching constructor before using its parts.

Field observations depend on both the enclosing generation and the
selected owner's version. Destroying a field ends the value in that
position and advances its version. The operand used to destroy it may
still select the vacant position for initialization. Reading it requires
live contents. Older copies retain their previous version, and unrelated
siblings retain their own custody and version. Destruction of the parent
ends all such observations, even if a field version still compares equal.

[Value ports](../src/4_semantics/safety/value_ports.zig) describe the
layout once. An address into a record projects relative to the arriving
origin. Every containing owner contributes a version to the snapshot.
At use, ask the selected place for its current version and custody.
An interior footprint supports access through its container. It cannot
identify a whole-place destination. A lifetime bound is weaker still
and cannot supply access. Forwarding either view cannot strengthen it.

The same relative query binds a borrowed member of a callee. Resolve a
known location before checking collisions. Conditional reads distribute
over the origin's decisions. Keep destructive updates unsupported when
a collision between independent structural tokens remains unresolved.
A saved argument's own version and the version in a replaceable pointer
field are different operands. Only the former needs renewal together
with the selected place. The latter follows the installed value.

For `p&.field&`, first check access through `p`. Load the observation
stored in the selected field, including its **saved** version. Use this
observation for the second access. Copying that field detaches it from
the container. Any lifetime bound on its target remains in the copy.
The same selection binds a called function. Its slot inputs refer to
the field, while its referent inputs follow the field's observed origin.
Neither the containing place's generation nor its grant can stand in for
the target's. A conditional selection uses the same decision for all
components. Resolution can stop at an exact slot even when its contents
are conditional.

Only the builder needs these paths. A connected instruction stream reads
the incoming definitions beneath its own pending writes. The reduced
result keeps terms and checks, without retaining the caller's layout,
the instructions or the chain of reference initializers.

A callee publishes changes to its symbolic inputs. Connect evaluated
arguments before deciding which caller slots change. For two moves,
the second destination may alias the first source. The first source's
final occupancy can therefore be conditional even if both transfers
are unconditional. Derive cleanup changes from the resulting transition,
including guards for distinct return outcomes. Preserve checks before a
failure or divergence. A discarded return value cannot erase an obligation.

## Composition and reduction

1. Copy the reduced callee into the caller's graph. Bind ports, fresh names
   and diagnostics. Keep each publication independent of the call tree.
2. Connect actual storage and evaluated values. Use indexed consumers to
   propagate changed terms. Measure physical copying separately from the
   work triggered by changed dependencies.
3. Preserve ordered checks and control guards. Intern the full diagnostic
   site before closure. Equal sites can still have different predicates.
   A missing target may remove an output, never a reachable violation.
4. Publish only dependencies reachable from observable results, mutations,
   access bounds and checks. Require disposition of private linear resources before
   projecting them away. Compact surviving nodes and diagnostic sites.

A rewrite must remain valid under every permitted later substitution.
For example, writing A, reading B and overwriting A can require the first
write if A and B alias. Preserve the conditional effect unless separation
is guaranteed. A round trip move can restore custody while invalidating a
saved observation. Keep [target coverage](reference_target_coverage.md)
distinct from validity. Do not equate silent guards with safety checks.

### Lifetime of a mutable graph

Extend one exclusive builder over straight-line flow, including argument
evaluation, ordinary calls and continuations. A call needs the reaching
versions of the ports until all outputs and linear claims have been
checked. Keep those roots in the same DAG. There is no need to publish
and re-import the caller at each change of versions. Accumulate instructions
against the ordered write frontier, committing simultaneous copies at the
original instruction boundary. Keep shared headers immutable and reduce
alternatives before the next demand or cyclic cut.

The [builder](../src/4_semantics/safety/effect_summary.zig) keeps two
root vectors in local node coordinates. When just independent slots
change and no new check constrains the exit, the write frontier lists
every possible difference between them. Refresh the old vector at those
indices before the next transfer. Stage writes in actual coordinates,
including multiple formals bound to the same slot. A selected write,
possible reflection, paired observation or new fact can affect other
roots. In that case compute the complete exit and retire the difference
list. Apply the same decision reduction to every root in either case.

Collect only at a cut. Pin the final outputs and the operands of ordered
checks, disconnect dead consumers, then pack surviving indices. A long
exclusive path also cuts when its term array doubles since reopening.
This pays for rebuilding the term index out of new terms. A wide vector
or a growing list of obligations can still cost more than the terms.
This threshold makes no claim about coverage of another loop iteration.
Keep joins, residual cycles and private decisions on immutable
publications. A lifetime check can stay on the active path. Its inputs
are the current observation roots, including pending writes, so it
needs neither an intermediate seal nor a search through dead terms.

For a destructive update, resolve the affected contents before projecting
private locations away. Compare them with the support of the
[retained values](safety_consolidation.md#owner-populations-across-calls).
Keep a public footprint even on a path with no return. A caller checks
that footprint again after substitution, before deduplicating it. Another
member may have entered the domain since an earlier identical change.

Keep liveness and demand distinct. A possible hidden capture keeps its
origin alive at a cut. Checking that all possible anchors survive can
walk the union of a private choice without selecting a member. Reading
or moving that member still demands its correlated bundle. For one
resolved change the query scans the frame ports and visits each reachable
support term at most once. Multiple affected places can repeat that
work. This bound does not cover the number of flow alternatives.

After the last incoming edge of an acyclic block, reduce its frontier
and record whether it contains one determinate path. Drop its index
at that point. The scheduler visits the alternatives in reverse order
and transfers each graph to the visitor as it pops the path. Consuming
the other paths cannot make the final path eligible for linear fusion.
Residual cyclic blocks keep their graphs and indexes for subsumption
until the fixed point. This changes peak residency without changing
the number of alternatives explored.

#### Work at the boundary

The [owner oracle](../src/4_semantics/safety/owner_transfer_test.zig)
checks 343 sequences and 32 entry states apiece against both groupings
and a call between two instruction streams. Other controls cover late
aliasing, returning a grant before divergence, concurrent readers and
1,025 renewals with a snapshot of the first generation still reachable.

Local comparison with `dff3eeb14` using temporary counters in Debug,
Linux x86-64, Zig 0.16.0, single worker. Count source nodes visited by
`copyTerms` excluding the two constants, the subset from opening a
prefix, and builder seals inside `closeFrame`. The two population rows
measure the widest function, the heap loop sums all frames.

| Workload | Source visits before → after | Prefix visits before → after | Seals before → after |
|---|---:|---:|---:|
| 64 calls, 256 ports | 16,385 → 320 | 16,321 → 256 | 65 → 2 |
| 64 calls, 2,560 ports | 163,841 → 2,624 | 163,777 → 2,560 | 65 → 2 |
| 64 calls, 25,600 ports | 1,638,401 → 25,664 | 1,638,337 → 25,600 | 65 → 2 |
| [Heap loop](safety_repros/array_loop_heap/main.rg) | 66,501 → 44,040 | 37,904 → 35,389 | 781 → 764 |
| Seven owners, same capture | 130,048 → 121,203 | 118,282 → 115,806 | 1,424 → 1,399 |
| Seven owners, distinct captures | 5,389,700 → 4,082,873 | 5,052,356 → 3,754,706 | 48,171 → 34,864 |

For the width probe use an identity frame of independent local controls
and 64 consecutive calls binding a copy of port 0 into port 1. Check
the result and the last untouched port. The new path opens the frame
once and imports one term per call. Initializing and copying the two
vectors still costs linear space and time in the width. Full output
appends at width 25,600 fell from 1,664,000 to 25,600, plus the two
bulk vector copies and updates of at most two slots per call. A single
instrumented run took 1,831 ms before and 75 ms after. This is a probe
of independence, not a bound for arbitrary call graphs.

Seven different captures still peak at 1,260 alternatives and return
seven exits. Frame time in one run fell from 12.21 to 10.54 seconds,
but process peak RSS rose from 217 to 241 MiB. There were 4,459 term
queue pops in both runs. The remaining priority is to bound intermediate
populations while preserving a selected member's captures and the
obligations of the remainder. The
[closure gate](safety_consolidation.md#owner-populations-across-calls)
requires an independent oracle for membership and custody.

**Residency across a cut.** In a separate Debug comparison, put seven
owners with distinct counters, extract them in order, and pass each by
value to a helper that moves and destroys it. Mark empty after the last
destruction. Vary only whether all seven results survive until the last
extraction. Use the same CLI flags and heap setup as the
[row measurements](safety_consolidation.md#owner-populations-across-calls).
Each cell gives GlobalSafety seconds and peak CLI RSS in MiB, without
instrumentation. The final column spans two runs.

| Cleanup order | `99c17f26a` | Lifetime checks on the active path | Release paths as consumed |
|---|---:|---:|---:|
| At each extraction | 1.86 / 128 | 1.86 / 129 | 1.83–1.84 / 123–125 |
| After all extractions | 13.68 / 338 | 14.00 / 397 | 13.53–13.59 / 195–218 |

These are local observations. Releasing a completed alternative before
building the next successor reduces simultaneous residency. The time
gap remains substantial even though both helpers expose one root
alternative at the program entry.

#### A linear remainder in the graph

The open effect takes a remainder root alongside the three observations
of the domain, backing and bound, and a retention bit. Two binary terms
have different laws.
An ordered product binds a typed field to its siblings. A member extends
a multiset by one complete product. Adding x then y and adding y then x
have the same membership. Neither the order of effects and checks nor
the order of observed results changes. Two occurrences remain two even
when they capture the same storage. The root is linear and cannot be
copied, set or tested as a Boolean. On every normal exit projection
requires the original tail exactly once, unless an ordered check has
proved that exact input empty. A private reset cannot supply that proof.

Repeat the interface for each [domain actually used](safety_consolidation.md#independent-domains-in-one-frame).
An exact copy of a reference carries its place and its evaluated snapshot
separately. A hidden input need not precede all function-private coordinates.
Classify it by the publication map and check conservation against the
original root before renumbering.

For each actual domain D and a path with k entry demands and no
intervening insertions, write
`D = {x₁} ⊎ … ⊎ {xₖ} ⊎ R`. The x's are occurrences. They need not
have different captures. One tuple schema describes their layout.
Each tuple owns separate graph coordinates and all share one residual R.
An inactive demand makes no selection on that path. Projection drops
unused tuples as whole values.

Bind demands to ordered occupancy checks when connecting the edge.
Within each actual root, advance one cut in this order even when two
different formal roots map to it. A check for emptiness blocks every
later entry draw from that root. Leave its destination vacant so that
the earlier check sees the undrained population and the later use, if
reached, fails at its own requirement. Insertions after exhaustion use
the new version. A run of ordinary cuts shares one graph and one freeze.
Refining correlated draws can still distinguish many assignments.

For a path with insertions, let P₀ be the caller's entry multiset. At
demand i, Kᵢ contains only the insertions since the preceding demand.
The binding equation is

```text
Pᵢ₋₁ ⊎ Kᵢ = {xᵢ} ⊎ Pᵢ
```

Each equation consumes one version and defines the next. The same
tail coordinate in successive equations denotes the reaching version.
An ordinary exit or exhaustion consumes the final version. A supply
root names the tuple by its input occupancy and holds the extended
population as one DAG term. It neither asserts occupancy nor selects a
row. The separate diagnosed demand determines when to validate xᵢ.
A path that stops before the demand can discard the unused binding.
Earlier safety checks stay observable.

Evaluate arguments once. Connect the producers of Kᵢ to those arguments,
earlier selections and the reaching tail. On an open caller, combine the
two prefixes and bind the result to the caller's own demand. On a closed
caller, split the combined multiset once. In particular P₀ may be empty.
The unselected occurrences still owe their captures and destruction.
Before the actual split, any of the supplied captures may remain hidden
in the residual. Keep them in its lifetime support until exhaustion.

All partial substitutions share the fresh identities of one invocation.
A later supply can depend on a previous rank. Freeze the producer before
refining that choice and resume at the unfinished cut. The continuation
imports only the producers it still needs. Neither the body nor the
arguments run again. A new insertion over a permutation suffix can
still require distinguishing earlier ranks. This is an exact finite
rule, without an induction hypothesis for an unbounded sequence of cuts.

For a shared root, thread the domain observation through checked
bind-if-vacant operations. Invalidation ends this forwarding. Never
infer that two sites alias from equal *values* of vacant witnesses.
Resolve the retained interval as a unit (endpoint, bound, residual and
retention bit). Forwarding is neutral and repeated close is idempotent.
A single retained producer can survive other closes because use of a
different role while it remains active carries an identity-separation
obligation. This guard must hold on the path before installing any
outputs. Two competing retained producers remain unsupported. If
`empty(R)` was checked, `{x} ⊎ R` reduces to `{x}` on the continuation.
The check itself survives, including on paths without a normal exit.

Exhaustion is a partial identity. On an empty root it succeeds. A
member or nonempty permutation suffix fails immediately, independently
of the identity of the next element. On an input R, record the
requirement `empty(R)` at this use and substitute the empty root for R
on the successful continuation. Composition checks the actual operand
at that point. A later drain or a terminal path cannot remove the
earlier violation. With an incoming selection x, the check concerns
the residual R in D = {x} ⊎ R. It cannot consume x.

The retention bit protects the backing and bound between insertion and
the explicit empty checkpoint, including the interval after the last
take. It travels with the effect. Successful exhaustion clears those
two witnesses and retention. Keep the domain observation until retirement.
This certifies neither new physical storage nor a fresh generation.
The [source controls](safety_consolidation.md#checked-exhaustion-across-calls)
include both a late repair and an early abort.

Opening a closed population assigns rank zero of a fresh permutation
to the selected tuple. The complement is the suffix of that permutation
starting at rank one, with a column of complete products. Each subsequent
take advances this cut by one. Exhaustion is exact even when all other
projections have died. An empty take remains a failing operation.

Binding rank r to occurrence i substitutes the entire selected row,
deletes i from every other column of that name, and decrements all ranks
after r, including the start of the suffix. This is a bijection between
the permutations with that binding and the permutations of the reduced
domain. It works when the last selection is queried first. A suffix
starting at zero is just an unordered population again. The binder
survives disposal of an earlier rank if any other projection needs it.

Reinserting the first member unchanged into its own complement restores
the original multiset. Reproject the input and compare the entire interned
product before folding. A saved observation elsewhere can retain the old
draw. Reopening the restored population creates a new name. A changed
token, generation or capture prevents this fold.

A lifetime query may walk the union of possible anchors when proving
that all survive. This includes members without custody. It can be
conservative for a partially consumed suffix. An open tail still forbids
an unaccounted external invalidation. The compiler adds no field to
the runtime container and requires no new trusted promise about indices.

At a join the fingerprint adds one contribution per occurrence to the
tail fingerprint. Match complete bundles by fingerprint, then prove all
pairs and both tails under the same injective fresh-name correspondence
as the visible roots and ordered checks. Equal keys are paired stably.
This may miss sharing when several pairings are possible. Searching all
bijections would reintroduce the cost we are trying to avoid. No hash,
ordinal or local node number suffices to discard an alternative. Sorting
is confined to scratch space during comparison. The stored form still
uses two indexed edges per extension.

#### Demand at an open boundary

The builder reserves a typed input bundle for a possible incoming take.
Projection drops it as a unit when the graph does not depend on it.
The domain header alone suffices to check exhaustion. The input bundle's
occupancy is an ordinary input of the graph. The extraction emits a
diagnosed requirement on that input at the point of use. Earlier
guards and failures keep their original order through forwarding.
Match the property in the callee's coordinates. Check numbers and
diagnostic sites can change under projection and substitution. A silent
assumption never requests a member.

* With no demand, leave the population in the caller. A normal return
  must forward occupancy and tokens unchanged. An absent referent has
  no readable custody, even if an unchanged port can be omitted.
* With demand, use the reaching version of the remainder. Even a function
  with an open input can have a closed population after a successful
  empty checkpoint. A closed caller can supply a selection and its complement.
  Bind a vacant carrier when the population is empty. A preceding guard
  can exclude that path. Reaching the unmet demand is a violation, even
  on a path without normal return. Check the selected observations at
  that boundary before handing over the bundle. Domain and backing
  checks remain independent and can fail earlier.
* An open caller moves the formal member into the same local operand.
  Occupancy and custody move together. The saved observation keeps its
  referent identity and snapshot. Access to the referent still requires
  its own grant. Forward the ordered demand until an actual selection
  supplies the observation to validate. A new member in front of an
  unknown tail cannot be assumed to be the selected one.
* Require vacancy of the exposed carrier and its custody on every
  normal return that took the member. Surviving owners travel through
  ordinary results or the new remainder. A graph that cannot establish
  the applicable frame or transfer is unsupported.

This removes a demand invented by the layout. Distinct ordered checks
or physical transfers can still require distinct control arms. The
rule alone gives no bound on their number.

#### Selecting again from a restored domain

Opening D binds an arbitrary member x and remainder R with D = {x} ⊎ R.
Returning exactly that pair restores D. If nothing else distinguishes x,
the next selection can bind any y in D, including x. One formal member
then suffices across both operations. This is a scope rule for a bound
name. It gives no evidence that two positions or their captures differ.

* Match the original tail and every returned field. The saved observation
  must name the entry referent with its original snapshot and backing.
  Occupancy and custody must have left the carrier and reached the product.
  The referent's current state and authority must still be forwarded.
* Follow dependencies from the other outputs and all checks. Even a
  storage identity in an alias predicate or a suspended grant matters.
  Keep the entry requirements for an occupied member and present tokens.
  Any other dependence on the selected input stops this reduction.
  An unresolved local choice also stops it. A failed match never refills
  the carrier. The next use still needs an available value.
* The closing frame checks each candidate's observations on selection.
  After the transfer, require the private carrier to be empty and clear
  only its observations. Independent result roots, historical snapshots,
  active loans and earlier violations remain live. A consumed carrier
  otherwise remembers which occurrence was selected last.

**Balanced cycle measurement.** Unroll N insertions of items observing N
different local counters, then loop over a take and return at an input
index. End with `abort` to isolate the loop from final drainage. Count
the largest stored header and worklist visits in the enclosing helper.
Build objects with the same temporary counters, Debug, `--no-cache` and
`--frontend-jobs 1`. Each cell gives peak alternatives and visits.

| Members | Ordered links at `7af105ed6` | Multiset at `99f0836dd` | Multiset with spent observations cleared |
|---|---:|---:|---:|
| 3 | 7 / 41 | 4 / 23 | 1 / 7 |
| 4 | 25 / 149 | 5 / 29 | 1 / 7 |
| 5 | 121 / 725 | 6 / 35 | 1 / 7 |
| 6 | 721 / 4,325 | 7 / 41 | 1 / 7 |

For six members GlobalSafety took 3,965, 197 and 162 ms respectively.
CLI peak RSS was 198, 138 and 143 MiB. These are individual runs.
This version examined every candidate despite storing one alternative.
The [returning control](../tests/feature_tests/ownership/454_opaque_population_refocus/main.rg)
also exercises replacement, exhaustion and cleanup. The paired
selections in 500 and 501X preserve the successful erased transfer
and the conflicting destructor read during the worker's write loan.
This tests values crossing those boundaries after selection. An opaque
population contract at dispatch remains a separate problem.

With seven simultaneously held results and distinct counters, the
peak remained 1,260. GlobalSafety changed from 7.52 to 7.40 seconds
and peak RSS from 171 to 200 MiB. Hidden order cannot explain that
cost. A symbolic split must preserve correlations between observable
destinations. It must also distinguish two different tokens sharing one
counter from two independent captures. Keep this workload separate
from the proof of closure under net growth.

#### Earlier measurements

Repeat the two seven-owner workloads above on `29b9bef8c` and with
product roots, with temporary counters in both Debug compilers. Use
one frontend job and object emission. Peak and visits use the
[frame counting protocol](safety_consolidation.md#owner-populations-across-calls).
Time is GlobalSafety in seconds and RSS is the CLI peak in MiB.

| Seven owners | Ports | Blocks | Peak | Visits | Seconds | MiB |
|---|---:|---:|---:|---:|---:|---:|
| One counter, direct cleanup | 291 → 252 | 142 → 72 | 35 → 1 | 432 → 24 | 0.49 → 0.20 | 138 → 137 |
| Distinct counters, direct cleanup | 333 → 294 | 142 → 72 | 1,260 → 1,260 | 13,267 → 7,674 | 11.07 → 7.64 | 188 → 141 |
| Distinct, helper at each take | 361 → 322 | 177 → 107 | 140 → 140 | 2,487 → 1,549 | 2.02 → 1.92 | 123 → 125 |
| Distinct, helpers after all takes | 361 → 322 | 177 → 107 | 1,260 → 1,260 | 17,404 → 11,916 | 15.39 → 11.19 | 195 → 159 |

These are paired single runs under varying host load. The structural
counts show what changed. Without register identities, equal captures
with independent fresh tokens can coincide up to renaming. All six
permutations must still exist in the three-member oracle with distinct
**input** tokens, even if every capture aliases. When the observable
destinations differ, the peak remains high. The measurements precede symbolic draws, which keep multiple
selections distinct while allowing their captures to coincide.
Measuring only published exits would hide this cost.

#### Measuring symbolic selection

Use the external [opaque row operations](../tests/feature_tests/_support/opaque_row/row.rg)
with a borrowed allocation. Insert N owners with distinct local counters.
Take ascending constant indices and destroy in the same order, in batches
of K, then mark empty and check every counter. Use two invocations on the
same heap reservation. Keep the 294-port, 100-block helper identical
across the three seven-owner configurations except for the ordering
of takes and cleanup. The compiler has no proof connecting index and row.

The left measurements are from `52fbbc98a`. The right measurements use
symbolic ranks at `813b8d08d`. Debug, Linux x86-64, Zig 0.16.0, one frontend job, fresh
frontend and object emission. GlobalSafety covers the whole module.
RSS is the CLI peak in KiB. Times and RSS are single observations,
separate from temporary instrumentation of the frame.

| N | K | Peak paths | Visits | GlobalSafety ms | RSS KiB | Column cells | Projections |
|---|---|---|---|---|---|---|---|
| 5 | 5 | 60 → 1 | 320 → 29 | 409 → 211 | 137580 → 137860 | 20 | 15 |
| 7 | 1 | 140 → 1 | 593 → 39 | 841 → 193 | 139532 → 138504 | 28 | 4 |
| 7 | 2 | 280 → 1 | 1132 → 39 | 1474 → 179 | 144024 → 139024 | 28 | 7 |
| 7 | 7 | 1260 → 1 | 6580 → 39 | 7184 → 177 | 166760 → 138592 | 28 | 21 |

Count columns and projections separately as maxima over input graphs
to edge operations, including the cut after opening. All four helpers
needed zero refinements and had one exit. The maximum node count for
N = 7 was 296 including the initial interface. This measures live
terms at cuts, not temporary space inside an operation.

[456](../tests/feature_tests/ownership/456_opaque_population_joint_cleanup/main.rg)
varies the order, aliases two captures and crosses a loop with all
seven owners still live. The 287-port helper used one path per header,
52 visits, 28 column cells and 21 projections at peak, with no refinement.
The 300-port helper in 500 still needed two refinement requests and
reached six paths. Its negative control 501X must still fail at the
conflicting read. Selecting a physical loan holder is a different
question from disposing of any of several local tokens.

A cycle compares the whole graph up to injective renaming. A carried
draw denotes the same selection until changed. An opening of a new
population has a new binder, even at the same program point. Each live
binder needs a root, its rank is bounded by the originating population
and a private cut forbids projections nested under other terms. These
facts bound the selection structure for a bounded population and fixed
set of row values. They prove neither a bound on all underlying terms
nor closure under net growth. A nested result that cannot be simplified,
a mixed obligation or a genuinely observable permutation can still
force many outcomes. Resolve outstanding projected checks on continuing
cyclic steps before testing inclusion. Otherwise one repeated check on a
new selection could retain a fresh binder on every visit.

### Returning uncertainty

A call substitutes an existentially bound selection as part of the DAG.
The binder lives in the same local namespace as fresh identities. Copying
a result preserves the name. Grafting a call shifts it once, including all
its columns, checks and output ranks. Equal actual inputs can reduce a
column to a scalar at the seam without making the same decision for
another field. After projection the same factoring rule can combine
returns differing only in detached results. Entry guards, physical effects
and ordered checks must still match.

A check such as `live(capture[draw])` can depend on an entry property.
Keep it as an ordered root with the selected value. A check may outlive
all results and even normal return. A pending predicate establishes no
independent property of either row. When substitution reveals a conflict,
refine the requested rank in the incoming or called graph and rebind
checks and outputs together. Keep the opposite operand unchanged. If
that retry needs its own selection, the earlier binding remains fixed.
An exact claim on entry custody can also force this step. Contract proofs
compare all rows under the corresponding guard, including the negative
claim that an output never forwards an input.

Three simultaneous returns need one graph both before and after a
forwarding call. The concrete oracle alone enumerates six assignments
and checks every tuple under eight mappings of captures. In a Debug
trace of a two-owner helper returning a pair to one caller, validating
parameter-backed observations eagerly took the 137-port helper through
22 block visits and two exits. Keeping the predicates reduced this to
12 visits, one exit and zero refinements. The 106-port caller also kept
one exit. These are counts for this example, not a bound on analysis
cost. Copying a reduced graph still costs at least its live size.

### Linear transport

Publication selects roots by property identity. The result order can
differ from local construction order. Rebase the identities reached from
those roots and the ordered checks. An entry value must come from an
input, while the name of a newly established region only needs a surviving
port. Reject a hidden obligation even if none of its values are read.
Call binding gives each exposed backing its own place at the call site.
Two fields observing one region still designate one place. Two live
regions returned by the same call must remain distinct.

Use `move_linear` for a receipt or a custody token crossing a known
value or storage boundary. The destination must be vacant before the
source is cleared. Transfer the exact term, including conditional absence.
An operation requiring a live source checks it separately. This permits
transporting inactive fields without manufacturing an owner. Plain copy
rejects linear properties. Moving occupancy, retiring generations and
consuming a token in a destructor remain separate effects.

The nominal carrier describes a position that can hold permission.
Its declaration alone cannot grant permission. The bundled boundary
identifies that position by the type in its checked signature. Packing
an acquisition moves the grant from the successful producer's address
into the carrier's address word. A helper can forward this owner without
ever requesting access to the bytes. A projection through a borrow must
protect the same word against replacement while the grant is live.
Writing a sibling such as the visible extent leaves the grant alone.
An ordinary integer or a field that happens to contain an address has
no such position. A raw address parameter at a low-level boundary may
require an existing grant from its caller.

An unspent acquisition permits explicit disposal. It authorizes no
further establishment after disposal. The physical storage policy belongs
to the library. A pending execution still requires certified completion
even when the carrier is destroyed.

Fresh custody requires vacancy just like a move. An inactive constructor
leaf must also leave a vacant slot rather than clear a surviving owner.
A callee constructs results in private storage. On normal return, check
the caller destination against the post-state of any argument mapped to
that slot, or its entry state otherwise. This allows returning a moved
argument to its old place without letting a new result overwrite it.
A body that produces into the same occupied slot on the next iteration
must retain that failure even if the loop has no normal exit.

A slot handle is repeatable and has no access authority by itself.
Insertion consumes a vacancy in the current domain, leaving responsibility
for the payload in that domain. A copied handle cannot reuse the vacancy.
Extraction needs the corresponding occupied opening. See the
[membership decision](resource_authority.md#what-the-implementer-supplies).
Keep owning endpoints unsupported until the domain can retain the
obligation through growth and partial cleanup.

For a retention domain D, model insertion as transferring an obligation
into D and extraction as splitting D into one selected value and a
residual domain. The test for named members uses the same producer twice,
moves one member out and checks that projection still rejects the other.
This is the exact case against which an abstract domain must be compared.
It does not justify allocating a port per iteration. For unknown members,
an extraction cannot remove a possible dependency from the residual
domain unless it proves that no remaining member carries it. In particular,
a live selection alone proves neither uniqueness nor that the extracted
element was the last one.

### Conditional ownership at a call

Consider two saved arguments `s = choose(a, b, x)` and
`d = choose(c, e, y)`. A checked move establishes that the source is
occupied, the destination is vacant and their storage does not overlap.
All access and lifetime checks keep their original order. Only on
normal return may the two different writes be treated as independent.
If `c` happens to be `a`, the overlap diagnostic must remain reachable
for the matching choices.

The graph substitutes both selections directly. For each caller
position, install the new value under the guard selecting that
position and preserve the old value otherwise. A reference field
moves its origin and saved version along the same path as the token.
Recompute detached backing from the reaching origin. Never refresh
a second view just because it aliases the selected destination.

A destructor writing through a captured occupied loan can also see a
caller-local owner. For an identity predicate, follow the loan to the
selected element. Its position differs from a frame slot. A write to
that element cannot initialize the owner's slot. Keep the full
observation for access checks. For an overlap predicate follow the
grant instead. Neither the selection number nor the lifetime bound
separates two elements for concurrent access.

The linear proof needs the identities at entry even if the final
values have already folded. For each changed owner, collect the
reachable positions of its saved selection from the caller DAG.
The temporary list connects a formal owner to physical places. A
typed owner layout establishes which components to check. A lexical
coordinate alone could instead denote backing storage. Require the
write grant, and check each changed component against the source
layout under that same choice.

Query each destination independently. Ignore unrelated selections
before following a control. Both the selected place and any callee
control use the caller's reaching Boolean value. An unconditional
requirement on a normal return can prune a claim path only after
the graph has recorded its failure. Check vacancy before leaving
that path. On a path retaining the old token, count retention as
a competing use.

A destruction has two roles. It must check the token at the point of
use and account for any consumed entry owner. Once every reaching leaf
is a fresh local token, this use no longer contributes to the caller's
accounting. The same term proof that checks output guards can check a
prefix, using only facts established before destruction. Apply those
facts at every nested decision. A possible empty leaf or an incoming
token keeps the obligation. Destructor accesses, failures and the write
of vacancy remain ordinary effects.

For the two independent choices in fixture 434, the unprojected
destruction of a choice between locals prevented complementary exits
from combining. With `frontend-benchmark --effect-dags 1`, the published
`run` at `490ccbb6f` had four alternatives, 48 nodes and 20 checks.
Projecting that use at composition gives one alternative, six nodes
and two checks. The `transfer` graph still has 21 nodes and ten checks.
This measures published size, not the number of paths visited.

The temporary support costs one entry per reachable owner and
selection pair. The graph carries no new alternatives for those
pairs. The proof may still branch on several interacting controls,
and writing a selected component still scans the output interface.
Do not infer a linear time bound from compact publication. Keep the
[transfer controls](safety_consolidation.md#one-place-seen-through-two-arguments)
when changing either traversal.

## Cyclic boundaries with dynamic storage

The worklist stores alternatives and uses equivalent roots plus limited
inclusion. Complementary guards can sometimes be factored. Neither DAG
reduction nor fresh-name renaming bounds all reachable terms. The production
lowering uses ordinary custody and receipt checks. The experimental
zero/one/many counter was removed because it had no language producer
and could neither identify a selected element nor prove a traversal.
Pending recursive inference is rejected.

**A closed fragment in use.** A pure lifetime restriction retains a
distinguished referent and a conjunction of obligations on pairs of
storage and observed generation. At the two output ports reduce repeated
pairs together, even across a nested bound. A repeated backing predicate
is idempotent on its own. A repeated origin or a repeated snapshot in
isolation proves nothing. The referent alone supplies access rights.
Borrowed occupancy, projections, selections and grants remain intact.

A fixed origin can have only one current generation. Two distinct
unconditional fresh generations required at that origin witness an
impossible conjunction under every legal substitution. Keep those
witnesses and discard further fresh requirements for that same origin.
The holder may still be carried or discarded. Check validity on use.
This neither consumes a resource nor counts owners. Earlier failures
remain roots. For a finite vocabulary of exact pairs and fixed origins
this bounds pure restrictions up to fresh renaming, without an iteration
limit. It gives no such bound on new guarded expressions or selection
events. The lifetime support tests check closure by reapplication,
independent backing and version failures, and use versus discard of a
loop-local observation.

### Proposed finite interface

Use this as the technical argument behind the
[design for cycles](resource_authority.md#finite-interfaces-for-loops-and-recursion).
Here `N`, `B` and `A` denote returns, violations and accesses. For the
[population rule](resource_authority.md#a-population-of-live-values)
the inductive object is the owner's residual domain of actual members.
No arithmetic characterization of its physical keys enters the analysis.

#### Fix the vocabulary before iterating

Assume a finite specialized program. Unbounded compile-time specialization
requires a separate diagnostic. Choose roles for entry, current and exit
values, live observations, selected positions, outstanding obligations,
domain owners, actors and relevant environment queries. Use structural
paths demanded in the finite body, signature and mapped contracts. A
recursive call binds formal roles. It cannot append its paths to the
dictionary on each visit.

* Retain tag, occupancy, mode, phase, equality, overlap, freshness relative
  to entry, saved versus current generation, possible dependency,
  containment, grant and carrier facts over those roles. Include access
  classes, outward effects and failure sites. A diagnostic path can be
  reconstructed from a witness. Stacks of call sites cannot be facts.
* Keep a designated current resource or old observation while a role
  identifies it. Fold other live instances only under an inductive owner
  with a member schema and outstanding responsibility. A repeated site
  supplies no positive evidence of equality, liveness or vacancy.
  Treat nested containers by their closed interface. No implicit unrolling
  of `next.next...` or creation of another role per iteration.
* Unknown targets must cover all possible interference. An escaping
  dependency can become less precise. An escaping obligation without a
  responsible role, folded domain or checked disposition blocks publication.
  For example, an unbounded chain of independent pending receipts cannot
  be hidden in a population of values.

A finite set of roles does not bound a set expression such as the union
of all earlier captures. For each observable root, keep whether a domain
may retain it. On insertion include all possible external captures. On
extraction keep that upper bound for the remainder until exhaustion is
proved. Keep a conservative residual class for unnamed targets, including
those that could alias a later argument. A proof about a named target
requires excluding that class too. Apply this discipline to permissions,
access footprints and possible release providers. Never carry a chain of
unions or exclusions through a cut. A narrower claim requires a checked
domain invariant.

#### Checking every owner without numbering them

Use an arbitrary obligation `d` in the induction argument. If its route
has to be represented, use one universally quantified role over the same
effects, with finite cases for unissued, held under a named carrier or
domain, in transfer and settled. Start with any existing obligation,
including one inside a population, or distinguish an issuance at **any**
future step. At a fresh producer an unissued designation can follow this
issuance or wait. A settled designation never denotes the next issuance.

For a split, if `d` is under the selected member its route follows that
member with its captures. Otherwise it stays in the remainder. Both the
membership decision and the value use the same guard. For a transfer
without destruction the allowed routes for each original member are
source remainder, in flight or destination. On exhaustion none can remain
at source. For destruction the last step must actually invoke the checked
disposition. Each concrete loss or duplication has some individual
witness, so a proof for **every** designation suffices for this law
provided each concrete step is represented for every possible designation.

Check the unrestricted wiring before projecting it to a single carrier.
Count the incident claims for this **same** identity under the same
guard, after alias substitution. Two reads of a reference do not count
as two transfers. Sending `d` to a result and a retained member at once
does. A target collision or a duplicate settlement is a failure before
any normalization to a well-formed state. A single-valued carrier field
by construction could otherwise hide exactly the error being checked.

When composing a call, keep the same designation across both sides. A
callee can settle an incoming obligation or originate one internally.
If the latter escapes, bind its role on return. An obligation left in the
caller's frame remains there unless the callee can reach it. This requires
a proof of non-interference, even for an obligation hidden in a domain.

This is a proof obligation on the transfer rules, not a second simulation
or a representative chosen by the allocator. Include occupancy separately
even for elements with no cleanup. One designation cannot prove that a
member exists, that two arbitrary members have distinct captures, or that
no other reader remains. Those require an opening, relational evidence or
a demand against the entire remaining frame. The idea builds on
[distinguished cells](https://arxiv.org/abs/1509.09092) with the tracked
entity changed from an index to a transferable obligation.

#### A concrete candidate domain

For each boundary freeze a finite set `L` of clauses `guard ⇒ literal`.
Use guards from active structural choices, written contract conjunctions,
outcome roles and relevant equality or phase decisions. Include both
polarities where needed and `guard ⇒ false` for impossible cases. Keep
the entry roles in the clauses. A row about the current state alone
would specialize the result to one caller. Do not generate every possible
conjunction or retain edge-local selectors as new guard names.

A relation is described by the clauses proved for all its tuples.
Concretization admits every well-formed tuple satisfying them. Use
separate outcome labels for returns, possible accesses and bad prefixes
in the same representation. Unreachable starts with all clauses, including
an unguarded contradiction. Join keeps common guarantees. Losing a
negative clause can admit an additional failure or access. Losing a
positive clause cannot make a new authority available. Unknowns block
a proof of safety. Never filter a bad step away by assuming its output
already satisfies the invariant.

For example, suppose a cut has an input population `D`, destination `E`
and a scratch value. During a pure migration keep these claims.

* If `d` belonged to an entry member of `D`, its current carrier lies
  under exactly one of `D`, the scratch value or `E`. It has not been
  settled. Its saved release capability still denotes the entry one.
* At the header the scratch value is vacant. On normal exhaustion `D`
  is empty. On an early exit do not infer either fact from the eventual
  successful result.
* A view can be used only with the same observed and current epoch,
  live backing and appropriate authority. Changing the view epoch need
  not change a member's independent release capability.

Here membership in a fixed union of roles is one finite predicate. Its
preservation follows by splitting the selected and residual routes and
confirming the transfer for both. It does not require a set of runtime
identities in the summary.

For a concrete relation `X` and a set of retained clauses `C` the intended
abstraction is

```text
alpha(X) = { l in L | every tuple of X satisfies l }
gamma(C) = { t | t satisfies every clause in C }
join(C1, C2) = C1 intersect C2
```

An implementation may retain fewer clauses than `alpha`. For each
ordinary step `F`, require `F(gamma(C)) ⊆ gamma(step(C))`, including
every bad prefix and every possible designation. No precondition invented
inside a cycle can remove an entry. Treat a failed precondition as a
possible violation for that entry. A verified contract may restrict its
entry only if all invocations, including recursive ones, check it.

At a cut, substitute the candidate as input constraints on the ordinary
effect graph. Propagate known tags, equalities, disjointness and phase
rules, frame untouched facts and check guarded conclusions on all
applicable arms. Keep only justified implications. Forget an unproved
clause. If a necessary transfer, frame or right becomes unverifiable,
report unsupported or require a checkable stronger interface. This is a
deliberately incomplete entailment procedure. For a fixed edge propagate
facts over its finite acyclic terms and named roles. Use only constructor
rules, exact substitutions, guarded facts and frame implications over
that support. Process a derived fact once for each context and do not
grow terms by recursively applying substitutions. Unsupported entailment
loses the claim. It cannot grant an operation.

With more proved clauses the represented relation is smaller. Each strict
inflationary join loses at least one of the original clauses. Across a
group with `b` clause positions there are at most `b` strict changes,
provided transfer and projection terminate and the vocabulary stays
fixed. This bounds abstract changes, not intermediate work. In particular
it bounds preconditions as well as result terms, a distinction in
[Yorsh, Yahav and Chandra, theorem 4.5](https://csaws.cs.technion.ac.il/~yahave/papers/popl08.pdf#page=11).

#### Require a checked post-fixpoint

Order effects by inclusion of represented possibilities for **all** entries
and admissible frames. Use the [abstract interpretation](https://www.di.ens.fr/~cousot/AI/)
principle of checking a sound enclosing relation. Validate again with
the final candidate substituted at every back edge. Structural equality,
a quiet worklist or a resource limit cannot replace these obligations.

* **Loop.** Let `H` take any loop entry to its possible header visits.
  Require `Id ⊔ (H then Back) ⊑ H`. `Back` re-evaluates the condition,
  takes its true arm, runs the body and includes fallthrough and
  `continue` cleanup. Compose `H` separately with false, `break`,
  return and error exits. Include checks and accesses on *every* prefix,
  including a condition or body that never reaches another header or
  exit. This catches a saved view that fails only on a later iteration.
* **Recursion.** For a mutually recursive group infer all three relations
  from bottom and require `Body_i(S) ⊑ S_i` simultaneously under each
  declared precondition. Bind each recursive entry in a fresh frame,
  check its prerequisites and compose the returning continuation including
  cleanup. Retain the suspended caller's restrictions. A cycle that
  reads before calling itself exposes a read even without a base case.
  A read reachable only after an unconditionally non-returning call
  need not occur. Adding a returning alternative changes that conclusion.
* **Why the check works.** The entry case and preservation cover each
  finite number of back edges by induction. Substitution for a recursive
  call covers every finite returning derivation and every finite bad or
  accessing prefix by the same reasoning. Infinite runs may have such
  prefixes. No termination argument for the program follows.

**Where the construction can fail.** It needs a sound local transfer for
each operation, projection which overapproximates every represented
world, checked responsibility routing and terminating implication checks.
A finite dictionary alone proves none of these. In particular a clause
about `d` cannot be proved by discarding the case where `d` was lost.

#### Choosing claims without inspecting callers

The finite dictionary needs a construction rule. Selecting predicates
only because the current caller needs them defeats modular analysis.
Enumerating every predicate over the interface defeats sparsity.

1. Use the specialized semantic graph to collect the fields, tags and
   observations used by actual operations, including implicitly selected
   cleanup. Keep abstract residual roles for unopened contents, foreign
   targets, effects on globals and restrictions in the surrounding frame.
   The caller may inspect a field the callee never reads. Preserve an
   untouched subtree by an entry link or a moved subtree by its route.
   Absence from the callee's demand set never means absence of duties.
2. Seed implications at the consumers. A dereference needs matching
   observation, backing, occupancy and access. A pending loan needs a
   frame exclusion. A move needs a destination, its displaced obligations
   and a unique route. Connect those demands to the actual arguments,
   selected providers, guards and possible intervening writes. Propagate
   through mutually recursive signatures over their fixed role sets
   before effect iteration. Bound path growth at a recursive role by
   the declared interface or a conservative residual, never a depth cap.
3. Keep branch distinctions shared by dependent consumers. Independent
   conditional edits need no joint list of return worlds. An operation
   touching both edits must consider all feasible combinations at that
   operation. Carry the distinguishing guard across the cut only when
   it names an entry or surviving value. Two visits to one branch can
   choose differently. Forget an unobservable decision by unioning
   possibilities, never by choosing one branch. Track permissions and
   duties in that same projection.
4. Freeze the support for the group. Reuse the ordinary graph on edges
   between interfaces. To validate a proposed result, show that each
   retained consequence holds after one traversal for every admissible
   input and frame. Include failure and access labels even on edges
   with no successor. Retain the derivation site of a lost requirement
   for diagnostics. A missing proof calls for a better interface or a
   conservative rejection. Never keep extending the vocabulary inside
   an iteration until the program passes.

**A useful frame query.** Consider any restriction in the entry frame
that might conflict with a write. Each such restriction must be disjoint,
compatible or already discharged on the path to the write. Check locally
created restrictions as well. If the callee waits on receipt `r` first,
it may exclude exactly the restriction discharged by that wait. Keep a
condition on the rest of the frame. The caller substitutes the evaluated
receipt and proves the residual condition. If the order is hidden by a
contract, require compatibility at entry. Replacing this universal query
by one witness with no conflict would miss a second reader. Losing the
identity of `r` loses the exemption.

**Do not speculate a callee's success.** A provisional recursive summary
with no known return makes a dependent continuation unreachable for that
assessment. It does not certify cleanup or permit irreversible emission
of codegen facts. If a later assessment discovers a return, revisit the
continuation and its earlier assumptions. Publish annotations only after
the whole group passes inclusion. If an inferred entry requirement would
exclude the offending recursive call, that very call must discharge the
requirement under its own guard.

#### Discriminating derivations

Take `read(p)` then replace through `q` in a loop. The condition may
permit any number of visits. Start with a current observation `p`.
The header relation includes zero visits. After a successful back edge
it also includes a stale `p` when `p` and `q` observe the displaced
incarnation and only the writing observation was renewed. The next
read contributes a bad prefix under that relation. A break *after*
the read cannot remove it. Bind the same summary to a proven disjoint
pair. With no other invalidation, the frame preserves `current(p)`.
The clause `disjoint(entry.p, entry.q) ⇒ current(p)` must survive to
avoid rejecting both calls. Equality of symbolic names alone cannot do it.

Now consider an arbitrary number of successful insertions and occasional
failed reservations. At the header let `D` own all installed members,
with no open position, and let every member carry its release operation
and live captures required by its schema. A designated original obligation
stays under `D` through a successful growth, including when its old physical
range is retired. A fresh insertion may bring in the designated obligation
for the first time. An unsuccessful reservation leaves that iteration's
uninstalled value with its actual cleanup carrier. Only the success arm
that changes shape invalidates a current view. An earlier invalidation
survives a later failure. These facts are relations between entry and
current roles. No append count appears in the invariant.

A clause saying merely that the new domain contains *some* owner also
holds after a faulty migration that duplicates the first owner and loses
the second. It is insufficient. Opening the source has to split the
actual identity, and a return claiming a completed migration must route
every designation from the original population to the destination with
the required captures. If the projection cannot express this, the proof
fails even when the result graph is well typed.

Finally consider [recursive partitioning](concurrency.md#scoped-work-without-one-proof-per-task).
For any authorized view `P`, the proposed call effect confines element
writes to `P`, preserves its backing and returns without escaping child
loans. Include the callback's other demands separately. A verified split
produces `L` and `R` within `P`. While `L` is delegated, the recursive
call on `R` can meet the frame query for element writes by disjointness.
It cannot meet the query for a captured counter that both calls write.
On the returning path the induction hypothesis closes duties created by
the call on `R`. The caller still owes completion of `L`, including if
the right side returned an error. A failed join cannot prove the stated
postcondition. Returning a still-pending receipt requires a different
interface. The next recursive invocation can reuse the same local roles
because it cannot settle or replace the suspended caller's duties.
This argument requires no bound on the number of elements and does not
prove that a blocking scheduler provides progress.

### Limits of the current reductions

Only an exact singleton permits a strong update. Otherwise cover all
consistent targets. Observing an older member requires independent
evidence of membership and occupancy under live custody, plus the
ordinary generation and grant checks. Historical names alone authorize
nothing. Independent escaping allocations still owe individual disposal.

For replacement at a repeated call site, a private scratch region keeps
the previous backing distinct until the call returns. If the scratch
region survives, prove the previous region vacant, invalid and free of
custody before exchanging private names throughout the graph. Preserve
generation snapshots and reject exchanges that change entry dependencies.
This handles one replacement at a time. It cannot represent many live
elements retained by a container.

At a join, index normal returns by their last eligible control decision
and ordered prefix. Verify the prefix and opposite polarities before
combining siblings. Repeat on the reduced returns. Each merge removes
one alternative, so this reduction terminates for a finite input. It
does not bound the number of incoming paths or prove a loop invariant.
The nested custody test selects one of four named members, checks the
other three and repeats the transfer into an occupied destination.
When both branches require the same ordered predicate with the same
diagnostic and consumption mode, select its operand under the branch
decision. This preserves the identity of the owner to destroy after
caller substitution. The test reverses the arguments and checks both
choices with one live and one vacant owner. An unmatched consumption
or negative identity test still prevents factoring. Never synthesize
a live owner to bypass a check on an inactive branch.

Test alternative factoring against concrete enumeration over small domains.
Track independent branches, repeated interacting updates and overwritten
dependencies. Demand a finite support and a termination argument before
accepting a new cycle abstraction. Never use an iteration cutoff as proof.

## Inference boundary

Design decision for 0.5. Limit automatic inference to facts the checker
can express and maintain across composition, mutation and cycles. A new
library representation should rarely require a new abstract domain.

| Responsibility | How evidence enters the graph | Examples |
| --- | --- | --- |
| Infer ordinary effects | Lower operations once and compose their summaries | Storage identity, observations, generations, possible aliasing, access authority, moves, custody, destruction and dependencies |
| Verify declared contracts | Check every implementation against the declared bound. Callers compose that bound | Virtual receiver access, captured lifetimes, handoff and completion obligations |
| Trust a specific premise | The implementer explicitly justifies a fact outside the inference domain at the operation that needs it | Physical validity of an external allocation, initialized slots in an opaque range, separation of calculated subranges, guarantees of an external synchronization primitive |

Keep arithmetic proofs, container representation invariants and arbitrary
protocol proofs outside ordinary inference. Retain symbolic selections,
control guards and possible overlap wherever an effect depends on them.
Known contradictions still fail. Missing evidence never creates an
assumption, an automatic runtime check or a fallback to another checker.

**Trust is local.** A library can explicitly check a condition and abort
or return an error before using a trusted operation. It can also justify
the same premise from a private invariant. Use the same effect on success.
Preserve the checks, failures and cleanup of the other paths. No separate
`require` primitive or general export of assumptions is planned.

Bind a premise to the evaluated operands, range and generation at that
point. It cannot justify an earlier use. Publish the resulting ordinary
observations, dependencies, custody transitions, invalidations and remaining
obligations. A caller may use a returned observation while its dependencies
hold. It cannot reuse the implementer's private proof for an unrelated
selection. A promise of initialization cannot revive a region, authorize
access, duplicate a receipt or cancel known destruction obligations.

### Guards and single-use rights

The [adopted interfaces](resource_authority.md#adopted-interface-rules)
repeatedly require the same distinction. A freely copied tag describes
an outcome of a particular evaluation. A right obtained on that outcome
can already have been spent. Keep the guard and the reaching definition
of the carrier as separate operands in the reduced graph.

| Saved fact | Current fact the operation still needs |
| --- | --- |
| A position was in bounds when selected | Its original backing and restrictions still hold. Bind a new vacancy or member decision on this domain version |
| A traversal reported exhaustion | The domain is still empty. A later insertion has a new post-state |
| A factory returned an owner under a particular grant | This value still carries that grant and the cleanup operation still has authority |
| A provider refused submission | The matching input was returned and is still available for the next move |
| A wait published a result | The result has not already been delivered or discarded |

For example, take a member and refill the same slot. A copied
`MaybeUninit` can designate it again while its backing and bounds
still hold. A saved observation of the previous occupant remains stale.
Spending the old opening through one copy must also prevent spending
it through any other. Another selection can reach the same place
without producing the same term. Check the current domain and possible
overlap. A new term proves no separation.

At a call, rename locally produced identities once, substitute actual
inputs and keep each relevant guard shared by its projections. At a join,
an unchanged historical tag cannot restore the entry version of an
overwritten carrier. At a back edge preserve the relation if it can
be named in the finite interface. Otherwise allow only uses proved on
every represented path. No scan to find and clear copied handles is
necessary once all users check the reaching state.

**Audit the invariant's writers.** A method that changes a private length
or capacity can invalidate a trusted read elsewhere. Include every writer,
including helpers in other bundled core modules with private access. The
[language boundary](../description/34_safety_model.md#trusted-boundary)
distinguishes compiler recognition of a primitive from permission to call
it. A false promise can compromise memory safety.

The design draws on [RustBelt](https://people.mpi-sws.org/~dreyer/papers/rustbelt/paper.pdf)
for library proof obligations, [Vec::set_len](https://doc.rust-lang.org/std/vec/struct.Vec.html#method.set_len)
for explicit initialization premises and the [Rustonomicon](https://doc.rust-lang.org/nomicon/working-with-unsafe.html)
for the scope of an audit. [Verus permissions](https://verus-lang.github.io/verus/verusdoc/vstd/simple_pptr/struct.PPtr.html)
illustrate keeping proof evidence out of runtime storage. Argi retains
separate access, lifetime and custody properties.

## Storage boundary and execution metadata

Keep acquisition, establishment, subregion selection, dependency attachment,
initialization, transfer, destruction, invalidation and retirement composable.
The library supplies allocation and release policies. Explicit checks may
establish bounds. A trusted premise stays local to the operation that uses
it. Export ordinary effects and outstanding obligations. Never add implicit
runtime checks to compensate for a missing proof.

### Execution metadata inventory

- Native cleanup flags select which destructors execute after control-flow joins,
  moves and partial replacements. This is runtime state when initialization
  differs between concrete executions. A backend can specialize flags whose
  value or target is statically determined at every use.
- The native companion is a private 40-byte record on the supported 64-bit
  targets. Its pointers locate cleanup flags and companions for nested
  reference values, and its owner pointer, refresh function and projection
  offset let an indirect write update ancestor cleanup state. These fields
  locate runtime state. Ordinary lifetime checks in the effect graph do
  not need the companion. Leaf-wise specialization would require proving
  that every consumer can recover the same cleanup targets across copies,
  alias selection, calls and partial writes.
- Native preparation checks the reservation geometry, clears the cleanup flags
  and reference companions, and writes the two stride words. It leaves
  alignment padding untouched. Types without either form of execution state
  have no metadata prefix. Prepared reference recovery checks
  the shape and index before deriving the addresses of flags and companions.
  The shape and bounds guards are candidates for removal only when the
  establishment boundary already certifies those exact invariants through
  projection and reuse. The runtime index and current cleanup state can
  still be needed to execute the operation.
- Bytecode uses the same geometry to check the prefix but prepares a VM-owned
  reservation with a physical layout, a logical value layout and optional
  cleanup state. Prepared reference recovery uses the acquisition identity,
  range and index to select that reservation. This VM bookkeeping also
  enforces the interpreter's own memory boundary and must be audited
  independently of native code generation.

The validation cases are heap acquisition success and failure, arena
retirement with live aliases, pool reuse followed by a stale access, partial
cleanup through static projections, and a growing collection that retains
owners from repeated acquisitions. These exercise the same operations through
different lifetime and release policies.

## Design constraints from the literature

- GPG composes memory updates and reduces indirection, with ordering and
  intervening updates constraining strong updates and elimination. This
  motivates retaining alias and traversal witnesses. Argi also needs custody,
  authority and failures before return. [Gharat, Khedker and Mycroft](https://www.microsoft.com/en-us/research/publication/generalized-points-to-graphs-a-precise-and-scalable-abstraction-for-points-to-analysis/)
- The micro-transformer approach uses locality to factor summary construction.
  Apply the idea where an operator has a sound footprint and frame rule.
  Separation that depends on a caller cannot be assumed during inference.
  [Yorsh, Yahav and Chandra](https://research.ibm.com/publications/generating-precise-and-concise-procedure-summaries)
- Open graph composition suggests explicit interfaces and boundary-preserving
  rewrites. Interaction nets motivate redex discovery via adjacent ports.
  Argi's shared values and conditional aliasing do not inherit interaction-net
  locality or confluence by construction. [Dixon and Kissinger](https://arxiv.org/abs/1011.4114)
  [Lafont](https://doi.org/10.1145/96709.96718)
- MemorySSA exposes def-use and uses alias queries to refine clobbers. Its
  conservative memory chain is a useful context for unresolved interference,
  with indexed region dependencies preferable when separation is known.
  [LLVM MemorySSA](https://llvm.org/docs/MemorySSA.html)
- Trace theory justifies exchanging independent actions once the independence
  premise is established. Here even disjoint footprints can interact through
  reachability. Effect quantales motivate ordered composition, joins and
  iteration, while the implementation still needs a bounded abstract domain
  and a coverage test for the fixed point. [Mazurkiewicz](https://www.mimuw.edu.pl/~sl/teaching/22_23/TW/LITERATURA/book-of-traces-intro.pdf)
  [Gordon](https://arxiv.org/abs/1808.02010)
- IFDS exploits distributivity over finite fact sets and matched call/return
  paths. Sparse tabulation is an option for an independently distributive
  subproblem. A strong update conditional on aliasing and initialization of
  different facts does not in general distribute over individual fact unions.
  [Reps, Horwitz and Sagiv](https://www.cs.odu.edu/~cmo/classes/old/cs791sp05/readings/RepsHorwitzSagiv95.pdf)
