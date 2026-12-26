# Sparse compositional effect graph

A summary denotes a pair (R, V). R relates entry states to normal exit
states. V relates entry states to reachable safety violations. In execution
order, composition gives R₁ ; R₂ and V₁ ∪ (R₁ ; V₂). Identity has the
diagonal normal relation and an empty violation relation. Choice joins each
relation separately, with branch guards carried in the state when needed to
retain correlations. Divergence and ordinary abort have no normal exit, but a
violation that precedes either must still be represented. This is a specification
for the graph, independent of how any node is encoded.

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
Only the receiver can change layout. Its permission must match. A reached
erased call checks each candidate against the public method. Construction
and dispatch use the same proof of preservation, disposition and results.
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

## Architectural decision: what survives a boundary

Design target, December 2026. Keep the reduced DAG. Change the unit of
reasoning from matching input and output slots to **what the continuation
can still observe or owes**. Two summaries are interchangeable only if
every admissible substitution and continuation sees the same normal
behavior and reachable violations. For a conservative approximation allow
more possible behavior, never stronger guarantees. Include the context
checking a declared access bound among those continuations.

A boundary hides names in three different ways.

* A call hides local storage. Substitute the actual observations and keep
  reachable private identities existentially bound in the result. A local
  name disappearing does not end a resource moved into a result.
* Erasure hides a representation. The implementation must be safe under
  the public preconditions and all its possible outcomes must satisfy
  the public effect. Caller obligations follow the public effect even
  when only one implementation is reachable today.
* A cycle hides how many times a transfer occurred. Its invariant must
  cover every entry and successor including the residual obligations.
  Equality of two particular DAGs is useful for reuse, insufficient as
  a termination argument.

### One example across boundaries

Let x and y own distinct resources with destructors that use observations
of p and q respectively. The observations can alias after substitution.
Move both into d, extract one into z, retire p, then clean up z and d.
A second program swaps the extracted element. Both programs have one
owner left in d and one in z. Their possible failing cleanup sites differ.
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

### Reduction and abstraction obligations

1. **Resolve** a place or snapshot once at evaluation time. Project its
   typed leaves on demand. Keep identity, current version, saved version,
   and permissions separate. The same operation must accept a parameter,
   a field and a selected member after resolution.
2. **Transfer** a guarded bundle of obligations and captured observations.
   For each concrete outstanding linear obligation, exactly one responsible
   carrier remains on every normal path until discharge. A carrier can be
   a value, a hidden domain or a pending execution. Aliases of the carrier
   do not count as additional owners. Borrowing changes access independently.
3. **Hide** only what the continuation cannot distinguish. Keep named
   identities exact while external aliases, pending completion or cleanup
   can select them. For anonymous populations, investigate splitting one
   witnessed member from a residual population and folding it back after
   use. The witness is fresh as a name only. The member inherits its old
   dependencies and cannot alias a simultaneously outstanding extraction
   of the same linear token. If membership, exclusion or residual cleanup
   cannot be justified, reject the operation. A local occupancy promise
   supplies none of those proofs by itself.
4. **Reduce** with the whole interface in scope. Reading through p then
   returning unchanged and doing nothing have identical final storage.
   A suspended grant or a no-access contract distinguishes them. Keep
   the access requirement at the version where it occurred until checked
   against all relevant bounds. A later completion cannot justify it.
   Preserve diagnostic provenance separately from the semantic key.
5. **Close** loops and recursive calls over the same projected interface.
   Bound the set of named witnesses, projection paths and guard predicates
   before claiming finiteness. Repeated extraction with escaping aliases
   challenges all three bounds. A finite set of allocation sites alone
   cannot solve it. If folding discards a distinction, justify inclusion
   of both continuations above, including errors before divergence.

### Interface for the next implementation

Keep the DAG and the typed paths. Replace the distinction between
"owner operand", "reference operand" and "storage operand" at the point
where the semantic graph has finished evaluating an expression. The
following are semantic roles. They need no parallel heap or syntax tree.

* A **place** selects a typed footprint in a live backing. The selection
  can be conditional. Its identity is stable across writes. Read current
  facts through the reaching memory version at each use.
* A **value** is a snapshot of guarded structural leaves. A leaf can hold
  an observation, an active tag or a linear token. A by-value parameter
  starts with that snapshot in its own place. A temporary holding a token
  is responsible for it even before assignment.
* An **observation** freezes a selection and the versions it depends on.
  A saved target can still be identified after its generation ends.
  Dereferencing checks the saved dependencies against current versions
  and demands the relevant grant. Copying preserves the saved versions.
* A **resource** is identified by its token independently of the place
  carrying it. Its destruction may use observations in the same value.
  An acquisition receipt, a disposal obligation and a completion receipt
  have different discharge rules. None implies a grant by itself.

Resolve each expression once in language order. Return a selected place
or a captured value and emit traversal checks immediately. A field projection
on a place refines its footprint. The same projection on a value selects
leaves without reloading memory. Dereference consumes a captured observation
to select a place. A load through that place reads current contents.
For example, evaluating the destination of a replacement before the RHS
freezes its address. If the RHS retargets the pointer, commit still uses
the captured address. If the RHS ends its backing, commit must fail.
A test that only retargets the pointer cannot establish the second rule.

Use three independent questions for every transfer.

1. Which versions must be live and accessible at this step? Check them
   before changing the affected facts. Account for overlap after binding.
2. Which guarded leaves move or copy? A move changes the carrier of each
   active token exactly once. Preserve all captures under the same guard.
   A failed action retains its actual prefix, including any earlier moves.
3. Which facts change at the source and destination? End the displaced
   generation when required. Reuse the selected destructor effect and
   emit cleanup activation changes for the same places and guards.
   No backend may reconstruct this selection from the original expression.

### Projection laws and refutation cases

For a boundary B, compare the entry and exit relation projected to B,
plus all reachable failures. Keep a private name if a surviving term can
distinguish its identity. Before hiding a linear carrier prove discharge
or a transfer to a visible carrier, including a domain or pending task.
A lost proof blocks publication. Existential hiding alone cannot prove
conservation. The following laws constrain different operations.

| Boundary | Required comparison | Counterexample to a weaker rule |
| --- | --- | --- |
| Call | Inlining and binding the summary agree on observable effects and violations | Two formals become aliases after the first write was eliminated |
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

### Implementation order and deletion criteria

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

### One current state per place

Design target. At each program point, all accesses selecting the same
place must see the same current occupancy, generation and responsibility
for its contents. A selection can be conditional. Keep its guard linked
to those properties. Distinct formal names alone prove no separation.

A by-value parameter has a private slot. Its contents can include an
observation of caller storage. Replacing the slot and writing through
the observation have different effects. Copying an observation preserves
its target and saved generation. Renewing one copy must leave older
copies stale. A pointer value, its slot and its referent can all have
different lifetimes.

The current [property kinds](../src/4_semantics/safety/effect_instruction.zig)
encode both the meaning of a fact and whether aliasing writes affect it.
Simply merging `value_occupied` with `occupancy` or `value_custody` with
`custody` would let writes update unrelated copies. Instead distinguish
a version of a place from a captured value in the graph's use of the
fact. A move consumes the source responsibility and transfers it once.
It changes which place holds that responsibility. The two places keep
their own identities. Access authority remains a separate obligation.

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
4. Publish only dependencies reachable from observable results, mutations
   and checks. Require disposition of private linear resources before
   projecting them away. Compact surviving nodes and diagnostic sites.

A rewrite must remain valid under every permitted later substitution.
For example, writing A, reading B and overwriting A can require the first
write if A and B alias. Preserve the conditional effect unless separation
is guaranteed. A round trip move can restore custody while invalidating a
saved observation. Keep [target coverage](reference_target_coverage.md)
distinct from validity. Do not equate silent guards with safety checks.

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

An opaque selection is permission to access a slot under the library's
local premise. It cannot serve as the destination token itself. The
selection is spent during insertion, while responsibility for the payload
must survive in its containing domain. Extraction needs a corresponding
transfer out of that domain. Keep these endpoints unsupported until the
domain can retain the obligation through growth and partial cleanup.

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

## Cyclic boundaries with dynamic storage

The worklist stores alternatives and uses equivalent roots plus limited
inclusion. Complementary guards can sometimes be factored. Neither DAG
reduction nor fresh-name renaming bounds all reachable terms. The production
lowering uses ordinary custody and receipt checks. The experimental
zero/one/many counter was removed because it had no language producer
and could neither identify a selected element nor prove a traversal.
Pending recursive inference is rejected.

For a reusable loop summary require **Id ⊔ (I ; B) ⊑ I** at the header
for every admissible entry and backedge B. Keep exit effects separate.
Compare normal behavior and reachable failures. Solve recursive call
groups over symbolic function interfaces with the same inclusion rule.
A result for one concrete entry cannot certify the published transformer.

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

**Candidate abstraction, still unproved.** Keep the acyclic transformer
exact. At a loop header or recursive interface keep names only for roles
with a fixed source in the program, including surviving observations,
active payload paths, caller ports and individually accessible tokens.
Keep equality and generation comparisons between those roles. Never keep
an unbounded path of nested predicates or one name per visit. If an
escaping dependency has no bounded role or admissible aggregate, reject
the unsupported cycle before trying to enumerate its histories.

For each retained domain, consider a finite set of possible guarded
member shapes with their captured roles and a residual disposal obligation.
Selection splits off a single value under the library's membership
premise. Each possible choice must leave a sound remainder under the
same guard. On an uncertain selection, retain possible dependencies
on both sides. A may-set supplies no proof of availability, equality,
permission or absence of debts. Keep any already distinguished token
linear across the split. Reject extraction if neither a named token
nor a verified transfer out of an aggregate can supply that obligation.
An empty promise alone cannot settle it.

Use inclusion of possible valuations of this fixed vocabulary as the
specification. Add possible observations and failures, intersect guaranteed
permissions and preserve correlations needed for linearity. Compare
modulo renaming of private roles. Finite support only implies termination
with monotone transfer and a finite predicate vocabulary. Prove coverage
of each concrete step, including both choices of an alias, before using
an abstraction. Reapply the ordinary edges to the proposed invariant,
including the invocation and continuation of every recursive call in the
group. Check inclusion of both normal transitions and failures, including
failures in prefixes without exits. A failed check means the candidate
cannot be published. Do not implement a separate loop interpreter.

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

An opaque selection has an identity separate from its backing and
anchor. Both halves of the observation share one name. Copies keep it,
including copies through record fields. Composition renames the selection
with the other fresh identities. A transfer checks both lifetimes and
the backing authority before consuming that name in reaching observation
outputs. Prior obligations keep their original operands. Two selections
can share both dependencies without being copies. Their names prove
neither physical separation nor independent ownership.

Selection, borrowing and restriction read the same two operands in
`observe`. Load the target and bound before installing either result.
An argument with a known place still carries its caller's snapshot.
Providing it directly or through a saved value must publish equivalent
effects. No intermediate slot is needed to recover an address, and an
overlapping destination cannot overwrite the other operand mid-operation.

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
