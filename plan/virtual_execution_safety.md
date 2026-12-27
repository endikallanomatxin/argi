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

The [refinement rule](resource_authority.md#composition-and-erasure)
separates provider conformance from caller authorization. Verify each
construction against its declared interface. At the dispatch compose
that interface with the saved receiver, its actual mapped domains and
the current restrictions. A caller can eliminate an unreachable dispatch.
An abort after dispatch still requires the access proof.

The current candidate checks must stay until conformance covers all
construction and import paths. Then remove the dependence on the set of
candidates in the calling unit. Neither a unique descriptor nor proof
about one receiver can authorize a different receiver's hidden references.

## Carrying a stronger guarantee without splitting every type

Consider [String](../core/strings/string.rg). One constructor takes
`Virtual#(Allocator)` and another takes `$$&CAllocator`. The
[C allocator](../core/memory/heap_allocation/CAllocator.rg) can capture
the FFI capability directly or capture the shared provider for release.
The [erased release interface](../core/memory/heap_allocation/Deallocator.rg)
currently declares `where {}`. Even an isolated native free with a closed
access bound does not establish those properties for that erased method.
Special constructors for each transferable allocator would multiply
across every collection and wrapper.

The design target is a **verified guarantee on the particular operation**
carried by a value. Keep the common data representation. This is a
proposed extension where the existing contract cannot state the relation.

1. At construction, allow a provider to opt into a stronger public bound
   on a method, using the existing access, isolation and capture rules.
   Verify every implementation claiming that bound. The ordinary weaker
   contract remains usable alone. Never infer the stronger public promise
   from one implementation body being available.
2. Let a factory promising that capability on success bind it to the
   release operation in the returned owner. The capability can differ
   from the factory receiver. Prove that relation on every success.
   No output promise follows merely from the factory being safe to call
   concurrently. A pure forwarding helper transports the evidence with
   the value. A method returning a newly chosen provider has to promise
   the bound again.
3. Keep the stronger method contract as a static requirement on an
   operation through a formal role. A wrapper forwards that requirement
   rather than specializing its body per provider. At a join retain only
   guarantees common to all possibilities under the surviving guard.
   Changing the release handle changes its evidence. No table lookup
   or authentication by pointer comparison is implied.
4. At a worker boundary require the stronger declared view for every
   operation actually needed, including cleanup. Apply its declared
   footprint and isolation, then check actual authority and affinity.
   A caller with only the base contract cannot upgrade it by assertion.
   It may keep the owner local and lend a bounded payload instead.

First try expressing this as ordinary contract evidence attached to a
known result role. If that cannot survive a private result layout, require
an explicit refined capability selected before erasure. Do not silently
change the [existing dispatch rule](../description/134_virtual_types.md#access-bounds).
The two-pointer handle need not grow for facts proved at construction.
If selection really depends on a runtime property, the library must
expose a checked result distinguishing success and failure or decline
the stronger operation. Retire provider-specific constructor families
only once the common API can communicate the guarantee.

**Discriminating case.** Build two Strings through identical helper code.
One can release only on its origin. The other can release remotely.
Move either through a choice, an erased exact forwarder and a collection.
If the choice is still known the selected guarantee can survive. An
arbitrary extraction with no common guarantee cannot authorize worker
cleanup. A collection meant to support that operation can instead require
the bound at every insertion and edit. One unchecked mutation through a
saved reference would invalidate the whole argument.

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
