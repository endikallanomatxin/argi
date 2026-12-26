# Virtual resources and execution safety

Use the [ordinary graph](sparse_effect_graph.md) for a contract's public
effect. Verify implementations before erasure and retain the evidence for
the actual captures. Use the same [participant mapping](virtual_capabilities.md)
for safety and code generation. This document describes the required proof.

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

Checking a provider's body can discover calls its clients never execute.
Keep the obligation to cover all candidate implementations on the actual
dispatch in the effect graph. It composes like a module access requirement.
A caller can eliminate it by proving an edge unreachable. An abort after
dispatch still requires the proof. Constructing a handle still checks its
implementation against the declared contract.

At execution entry, check every remaining demand against the candidates in
that unit. A missing candidate or a hidden requirement that erasure cannot
transport is a failure. In particular, proving one receiver's authority
does not authorize an arbitrary reference hidden in another receiver.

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
