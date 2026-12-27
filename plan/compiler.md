# Compiler follow-ups

Use [REPL acceptance notes](../docs/repl-acceptance.md) as regression
targets. Persistent safety state needs revalidation during migration.

## Resolution

- Replace temporary resolver communication state with explicit results. Preserve
  useful diagnostics across speculative rollback, including readonly generic
  virtual conversions.
- Reduce remaining unresolved-binding inference and Safety sweeps in
  specialization workloads. Retained expression/reference propagation now skips
  certified prefixes and revisits older entities when their facts change;
  ownership still needs operands outside execution reachability.

## Safety

Use the [architecture gates](0.5.md#architecture-gates) for scope.
The following are responsibilities within one implementation. Split
files only when doing so removes a competing source of semantics.

| Component | Input and output | Rule it must not own |
| --- | --- | --- |
| Resolution and specialization | Select actual evidence, type, default arguments, implicit operations, ABI, capture mapping and evaluated cleanup target | No alias or transfer proof inferred from a selected name |
| Structured flow | Sequence evaluations, guards, continuations, unwind and cleanup. Label every exit, including those leaving an incomplete value | No second traversal to recover expression intent in a special caller |
| Value shape and operand binding | Expose demanded typed positions, saved values and their residual subtrees. Bind primitive roles once | No new storage identity because a value crossed a field, wrapper, choice or interface |
| Graph construction | Instantiate the [same transitions](resource_authority.md#four-operations-on-resolved-operands) for elementary operations, calls and checked interfaces. Emit guarded transitions, frame demands and checks | No platform sentinel matching, source lookback or library layout in the reducer |
| Publication | Reduce surviving consequences, verify conformance and check cyclic inclusion. Freeze a caller-independent interface | No cleanup emission or caching of an optimistic recursive assumption |
| Entry validation | Bind actual world, authority and captured inputs for a normal root, isolated callback, evaluation or session | No weaker model for a different entry and no reanalysis of an ordinary callee on each call |
| Runtime lowering | Consume verified destinations, argument snapshots, active cleanup decisions and concrete dispatch mapping | No reconstruction of proof identities from addresses or source paths |

In particular, keep the same callable identity when it appears as a
direct callee, a worker and a C callback. Each **use** has a distinct
entry contract. A private invocation can supply authenticated input
storage. Another exported address of the same callable can be invoked
with arbitrary ABI-valid inputs, repeatedly and possibly reentrantly.
Prove it independently. Replace [address and handoff counting](../src/4_semantics/safety/compositional_checker.zig)
only when every value carrying the address preserves its permitted
entry and ordinary address escape still triggers the broader check.

A retained callback needs a live context, an execution bound, and
quiescence including in-flight calls before final disposal. An unregister
function can prevent new callbacks while old ones still run. A C access
bound does not supply that protocol. Keep unrepresented escape rejected.
An isolated worker cannot regain global access indirectly via cleanup,
a nested provider, a default argument or a callback.

### Manual calls

Separate three questions at resolution.

1. **Who defines a primitive?** Authenticate the implementing declaration
   using the existing [registry](../src/4_semantics/primitives/registry.zig).
   Neither visibility nor an annotation on a user function can add a
   primitive. A public operation is available to any module subject to
   the same authority, privacy and [trust rules](resource_authority.md#adopted-interface-rules).
2. **Who accepts a manual premise?** Represent a requirement on the
   callable and an acknowledgement on the particular call expression.
   Resolve overloads, contract evidence and the actual callee first.
   Acknowledgement cannot change the selected callee and covers none
   of the nested argument calls. Carry both facts through specialization,
   cloning, relocation and caches. A token spelling has yet to be chosen.
3. **What may the operation do?** Check its ordinary effect against the
   evaluated operands. The acknowledgement alone adds zero facts to
   the graph. Only the authenticated operation can establish its narrow
   consequence, such as selecting a live member under a local premise.
   A manual user wrapper still needs its body checked.

An audited wrapper can take responsibility at its internal call and
provide an ordinary signature. If the promise depends on an unchecked
condition required of *its* caller, the wrapper must expose that condition
or require manual use itself. Honest classification of that boundary is
part of the audit. The compiler cannot tell that the author lied about
a private free list. Preserve the requirement on callable values. Forbid
forgetting it by aliasing, defaulting, passing a callback or erasing an
implementation under an ordinary contract. An implicit call has no site
for acknowledgement. Require an ordinary adapter.

Migrate declarations and sites together. Classify them by actual
premise. Calling a checked range selector needs no acknowledgement if
it validates all caller obligations. An unchecked assertion about the
occupant needs one even in core. Include implicit cleanup and the
external implementation in the audit. Reject an unmarked manual use
at resolution even when effect reduction would drop its result.

### Implementing a transition

The smallest useful unit of migration is an **evaluated operation with
all its outcomes**. Keep the Semantic Graph as the evaluation source,
[elementary instructions](../src/4_semantics/safety/effect_instruction.zig)
as short-lived builder inputs and [EffectSummary](../src/4_semantics/safety/effect_summary.zig)
as the reduced graph. There is no replay of the operation at a caller.
The following describes the target implementation.

**Bind.** Use [value shape](../src/4_semantics/safety/value_shape.zig)
to expose a demanded [port](../src/4_semantics/safety/value_ports.zig)
by role and typed path. Its binding identifies an interface position.
The reaching graph term identifies the value it holds. An argument
record can arrive already evaluated. Project from it without requiring
a record literal or running a default again. Derive a place, a saved
value or a capability carried by that value. A copy of a reference
preserves its selection and saved versions. A new load follows the
current definition of the slot containing it.

**Keep identity in the term.** Use graph-local indices. A function,
type or contract is a stable semantic parameter. A resource issued in
the body is fresh at each instantiation. An input responsibility keeps
its actual identity, even when two ports name it. Reuse an incoming
term for a forwarded fact. Attach evidence to the live selected value
by ordinary edges, including capture and release roles that are used
only by cleanup. Keep witness and payload under the same guard. Do
not key a side table by the initializer or the call site.

**Apply.** Bind primitive operand roles from one declaration. The
declaration identifies the required premise, endpoint kinds, outcome
and authenticated phase change. Emit [ordinary checks and routes](resource_authority.md#four-operations-on-resolved-operands)
for the rest. Use the same entry ports for an inferred effect and a
verified contract. Bind saved inputs first. Connect reads of current
storage to the definitions reaching the actual operation. Include
outstanding restrictions from the caller. Recheck a saved destination
after a potentially interfering argument, call or cleanup.

**Commit.** For a simultaneous transfer, resolve both endpoints against
one pre-state. Check all claims on the same responsibility together.
Preserve conditional equality until substitution can decide it. Commit
one update per affected place or domain. A destructor or callback in
between is a separate observable step. It cannot be hidden inside this
commit. Check every reachable interruption against its actual state.

**Reduce.** Install result terms and checks at affected ports. Revisit
dependent uses when a binding, guard or alias changes. Keep the original
operands of earlier checks. A failed access before divergence and an
externally visible read with no surviving result are roots too. Project
an internal carrier away only after routing or settling every duty.
At publication, retain reachable nodes and the interface they need.
Code generation keeps evaluated actions even if no proof node survives.

#### A transfer with two hidden endpoints

Follow one relocation during [growth](../core/lists/DynamicArray.rg).
The same rule must cover a shift within a range, a move into a local
and installation into an external library's pool.

The current [registry](../src/4_semantics/primitives/registry.zig)
describes `OpaqueTransfer` with one optional storage input. Relocation
has two slots and no such input. Adding a second optional storage input
would still leave the checker guessing which grants the slots use.
Instead describe **each endpoint** by its evaluated value, place or
position within a bound domain. A hidden endpoint must supply both
domain and position. Resolve that association at the operation. Share
its input ordinals and projected types with cleanup and backend lowering.

1. Select handles `p` and `q`. Check extent, layout and saved bounds.
   The handles carry designation only. Resolve the incoming domain rights
   `D` and `E` independently of the borrowed addresses. A live handle
   into `D` paired with an unrelated `E` must fail. A lifetime anchor
   common to two domains cannot bind either one.
2. At the move, bind the membership and vacancy premises to the current
   versions under the active guard. Check the actual grants, compatibility
   of the logical positions and physical nonoverlap where required.
   If the source value depends on storage about to end, preserve that
   dependency. Moving the bytes cannot retarget it.
3. Use a single transfer of `v` with all its observations and release
   duties. For different domains the source loses `p ↦ v` and the
   destination gains `q ↦ v`. When both denote the same domain, apply
   both changes to **one** remainder. Under unresolved identity guard
   the two effects with that equality. If neither sufficient separation
   nor the shared-domain rule can be justified, the operation lacks a
   proof. Two symbolically different handles are insufficient.
4. No intermediate observable vacancy is allowed in a combined move.
   For a real extraction followed by a fallible call, keep the temporary
   owner and the remainder visible through that call and its cleanup.
   Preserve obligations on prefixes even if a later commit never runs.

This suggests replacing the slot variants of `OpaqueTransfer` in place.
Use per-endpoint roles to derive accesses and execution actions. Keep
the storage-only role out of payload reads. A move to or from a known
lexical position requires its actual occupancy and cleanup state.
The [next-member operation](resource_authority.md#what-the-implementer-supplies)
supplies an opening of a hidden member where the caller cannot name
one statically. Neither path needs a second definition of movement.

**Runtime projection.** Include just the evaluated source and destination,
layout, relevant companion locations and conditional cleanup changes in
the emitted transfer. The [LLVM emitter](../src/5_codegen/llvm/codegen.zig)
already evaluates the argument record in `opaqueStore`. `opaqueTake`
and `opaqueRelocate` inspect literal syntax. The [bytecode lowering](../src/5_codegen/bytecode/lower.zig)
assumes a two-argument relocation and a pointer for cleanup. Its
[verifier](../src/5_codegen/bytecode/verify.zig) also checks that shape.
Replace these assumptions together. Consume the checked operand mapping
to locate a payload once. Never clear cleanup on the handle's slot.
Keep VM address validation and verification of emitted operand types.
Erasing proof-only arguments cannot erase evaluation of their producers.

An unprepared range can support whole values only where the physical
move and whole cleanup work without additional metadata. An operation
requiring runtime recovery of a partial state needs prepared storage
or an explicit equivalent supplied by the owner. Never recover that
state by guessing from the static domain. A zero-byte transfer can
still move one cleanup duty between two distinct logical positions.

#### Composition at a checked interface

Use the same typed ports for a definition, a verified bound and its
application. Compile declared output roles once per specialization.
Bind private paths in the provider's proof. Export the public roles
and their guaranteed relations. At dispatch, connect those roles to
the saved receiver, evaluated arguments and fresh result positions.
Reusing a forwarded input preserves its identity. Creating a new
abstract result name proves no physical separation. See the
[result mapping](virtual_execution_safety.md#checking-a-result-role).

For the [first checkpoint](0.5.md#architecture), let a returned view
select an unknown member of a known range. Carry the range as a bound
on the target alongside the observation. A write through a second view
must consider overlap with that bound. The completion receipt has its
own position and its own access check. Derive its separation from the
[coverage evidence](reference_target_coverage.md#what-survives-losing-the-exact-destination).
In particular, changing the provider to a caller-backed subrange must
replace the coverage argument without changing how either use is lowered.
An unresolved target cannot give an empty footprint or force a scan of
all implementations. Cache the formal bound, never a caller's answer.

At a cycle, ask for the [finite claims](sparse_effect_graph.md#choosing-claims-without-inspecting-callers)
needed by these same consumers. Keep claims at the cut and use the
ordinary graph between cuts. Validate each retained claim against the
final assumptions, including the frame, failures and accesses. Avoid
materializing the previous graph again at a recursive edge. A rejected
claim can reduce precision. Losing the carrier of a live duty must
block publication.

### Publication and invalidation

Resolve source decisions and the operations they select before treating
a body's dependency set as closed. Include edges for selected cleanup,
generated adapters and callbacks, even when dispatch later uses a
verified contract. Separate an implementation's conformance proof from
the bound its clients use. Use stable semantic keys and rebind local
indices, including global storage. A same-ID type completion can change
both the demanded leaves and cleanup. A proof for one selected compile-time
branch cannot validate a different specialization.

Check recursive groups against [frozen claims](sparse_effect_graph.md#choosing-claims-without-inspecting-callers).
A change to the selected body, a mapped dependency or a proof premise
invalidates the affected group before reuse. Revalidate its dependents
when their assumptions change. A changed implementation with the same
verified public contract can avoid rechecking erased clients only if
its layout, capture mapping, emitted calls and all other dependencies
still agree. Never persist an invocation's fresh identifiers as the next
invocation's resources.

Publish the checked result and its execution annotations together.
Discard tentative edges, root changes, obligations and annotations on
failure or cancellation. A rolled-back edit must leave the previous
session usable, with no dangling references into candidate storage.
Separate compilation rollback from effects already executed in the VM,
host or foreign runtime. Host-visible values can retain storage even if
the next submitted expression does not name it. Before promising session
reset, account for pending work, retained callbacks, exported observations
and cleanup in dependency order.

### Diagnostics and evidence

Locate an invalid operation at its use and explain the earlier transition
that made it invalid. For a conditional failure include the relevant
call binding, alias or unresolved outcome. For a lost proof identify
the first boundary that hid the fact and the operation that needs it.
For example, distinguish a known second writer from inability to prove
that a provider's two views are separate. Suggest a checked split,
waiting or a more precise contract. Never suggest a trusted assertion
as the automatic remedy. Internal graph contradictions, unsupported
operations and analysis resource exhaustion must remain distinguishable.

Use the [integration record](safety_consolidation.md) for positive and
negative evidence. Before virtualizing Resizable, demonstrate preservation
of hidden storage, retention and cleanup identities across calls.

## Performance validation

Separate the size of the source, specialization set, published effects,
temporary inference and generated program. The [cost model](resource_authority.md#cost-and-stopping-rules)
gives conditional bounds. Measure controlled changes against real
programs at the same coverage. These are design rejection criteria.

| Change one dimension | Work that can legitimately grow | Evidence of a structural problem |
| --- | --- | --- |
| More transparent wrappers or calls to one specialization | One publication per body and incorporation of the live callee graph at each site | Rechecking that body under every caller or retaining the chain to resolve a target |
| More independent optional values | Relevant leaves, guards and checks | Visiting the product of all outcomes before factoring, even if the final graph is small |
| More potentially aliased values | Relevant pair interactions and affected consumers | Comparing every field of unrelated values on every write |
| More implementations behind an unchanged bound | Verifying the new providers and emitting their code | Call-site analysis or client acceptance depends on the number of descriptors |
| Larger runtime collection or deeper runtime recursion with fixed source and types | Runtime payload, task and cleanup work | More compile-time identities per dynamic instance or a proof relying on the particular trip count |
| More compile-time instantiations or larger fixed arrays | Actual distinct bodies, demanded indices and necessarily emitted layouts | Rebuilding all providers per caller or allocating a distinct inference slot for every untouched homogeneous element |
| More retained commands or cached edits | Live user-visible values and changed dependencies | A tiny surviving interface retains the entire scratch graph or a failed edit consumes prior proof state |

Measure graph visits and bytes copied separately. Include maximum live
alternatives before reduction, alias queries, role and clause counts,
recursive reassessments and peak scratch. Report elapsed time and peak
memory alongside each first unsupported boundary. Include the
[runtime metadata inventory](sparse_effect_graph.md#execution-metadata-inventory)
in comparisons of stack, heap and pool storage. A proof-only relation
should disappear before execution. If a conditional runtime action still
needs a target, account for the field, dispatch or code duplication that
implements it. Avoid a hidden per-element cost for a compile-time proof.

Use the [repeated call measurements](../docs/compiler-performance.md#safety-work-before-publication)
to compare normal exits before projection with the final publication.
Track the same counts for client code with an additional unused provider.
Establish baselines for a normal System entry and the larger CAD workload
before setting numeric regression budgets. Isolate time in Safety from
frontend, backends and linking. Do not compare a rejection with a full
build as a speedup.

- Extend compilation and allocation-runtime benchmarks to larger consumers.
  Compare equivalent virtual capability setup with fixed compiler optimization,
  frontend workers and cache policy. Alternate samples and record generated IR
  and generic-body counts; distinguish dispatch costs from short-run variance.

## Execution

- Track external compile-time reads in build dependencies/cache identity.
- Separate host execution from target semantics for cross-compilation.
- Reduce remaining execution metadata retention and collection traversal cost
  when long sessions justify it. Immutable payloads are reclaimed between
  successful invocations; public snapshots, frame identities, literal backing
  and acquisition metadata retain their existing lifetimes. Use `aggregates`
  and `float_parsing` as controls; report payload backing separately from the
  metadata arena. Baselines and reproduction commands belong in the
  [performance notes](../docs/compiler-performance.md).

Validate with growing sessions, allocation failures, rollback and native/VM
comparisons. Safety extensions need aliasing and duplicate-cleanup rejections.

References: [resolution boundaries](../docs/semantic-resolution.md),
[Safety](../description/34_safety_model.md#precision-of-safety-effects),
[virtual contracts](../description/134_virtual_types.md).
