# Resource authority: proposed semantic core

Working proposal, not a closed formal system or a claim of compiler soundness.
The target is safe sequential memory/resource management and ordinary-memory
race freedom under audited native assumptions. Mutable aliases remain permitted
within one execution. References identify routes. Authority controls when an
execution may use them. Ownership is unique cleanup responsibility, not another
access mode. Deadlock freedom, termination and correctness of arbitrary atomic
algorithms are outside this guarantee.

Use these invariants to review the [same effect graph](sparse_effect_graph.md)
across calls, erasure and concurrent execution. The [bounded model](../tools/RESOURCE_AUTHORITY_MODEL.md)
can falsify proposed rules. It does not certify the compiler.

## Five invariants

| Invariant | Required property |
| --- | --- |
| Valid observation | Each actual access has justified physical backing, extent, type/layout, incarnation and operation-appropriate initialization. Lifetime alone establishes neither containment nor nonoverlap. |
| Compatible authority | Two potentially concurrent ordinary accesses to overlapping storage cannot include a write. Different references, symbolic names or region members do not prove independence. A protocol grants ordinary authority only while its exclusion conditions hold. Operation-specific affinity and execution restrictions still apply. |
| Conserved responsibility | On every reachable path, cleanup responsibility and pending obligations stay with a responsible carrier until checked transfer or discharge. Reference copies do not duplicate either. This does not prove termination or eventual cleanup after abort. |
| Authentic transition | Returning authority or ending an acquisition requires evidence bound to the relevant obligation and observation. Completion includes required publication. It never resurrects storage, initialization or moved ownership. |
| Conservative abstraction | Copying, wrapping, joining states or erasing representation cannot create usable authority or silently remove a requirement. Published guarantees must remain true for every represented implementation and instance. |

## Evidence and abstraction

- An observed lifetime can bound a derived value without identifying a
  physical subregion. Establish extent, alignment, provenance and access
  separately. A factory that forwards an input cannot thereby certify
  fresh disjoint storage.
- An acquisition creates one consumable authorization. Bind consumption
  to its identity across copies, projections and joins. A selected
  element must carry the evidence of its actual source. Test choice
  and array forwarding with types 420–425, including an ownership-only
  factory and a mixed runtime selection. Keep 425 compile-only.
- Separate overlap, target coverage and lifecycle. Unknown access is a
  conservative upper bound. See [write conservation](reference_target_coverage.md)
  and [Virtual authorization](virtual_execution_safety.md).
- Treat evidence as a property of the evaluated value. Replacing a
  capability between argument evaluation and admission must not change
  an earlier snapshot. Test both orders with providers of one nominal type.
- An access acquired inside a protocol is scoped to the verified operation,
  exact protected resource and acquisition generation. Prevent escaping
  references or copied handles from extending that grant. Verify release
  on every relevant exit. Keep unaudited protocols unsupported.

## Open proof obligations

Define compatibility for partial overlap, split and recombined loans,
shared readers and restricted grants. Show that each transition preserves
the invariants under the stated trust assumptions. Cover abrupt exits,
latent cleanup, mixed branches, external callbacks and opaque retention.
Use the same obligation identities for suspension and restoration. Check
that joins cannot manufacture stronger grants or discard possible debts.
Keep protocol extensions in [concurrency research](concurrency.md).

## Research basis and limits of the analogy

These primary sources motivate parts of the proposal; none proves Argi sound:

- [Bornat et al., Permission Accounting in Separation Logic](https://flint.cs.yale.edu/cs428/doc/permission.pdf)
  develops fractional and counting approaches to read sharing. Use conservation
  and compatibility as a basis, without making each ordinary alias exclusive.
- [Iris](https://iris-project.org/) and [RustBelt](https://plv.mpi-sws.org/rustbelt/)
  demonstrate resource/invariant reasoning and semantic justification of unsafe
  library abstractions. They are proof frameworks and results for their models,
  not an inference algorithm to embed wholesale in Argi.
- [Swift SE-0414](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md)
  provides a concrete precedent for contextual transfer based on connected values.
  Its isolation regions are not automatically Argi's physical access regions.
- [Pony reference capabilities](https://tutorial.ponylang.org/capabilities/reference-capabilities.html)
  illustrates local mutable aliasing with restricted sharing/transfer. Its
  reference-capability discipline should not be presented as Argi's semantics.
