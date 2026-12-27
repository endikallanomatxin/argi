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

Use the [previous measurements](safety_consolidation.md#what-to-change-next)
as historical context. Establish baselines for a repeated wrapper, a
normal System entry, a collection, a task and the larger CAD workload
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
