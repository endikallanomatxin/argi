# Safety integration and acceptance

[Release order](0.5.md) · [Graph design](sparse_effect_graph.md) ·
[Programs](safety_repros/README.md)

## Next integration slice

**A value containing an optional reference must keep its exact observation
and its dependencies across calls.** Pair it with a choice containing an
owner. Both use a discriminant and structural payload paths. Only the
owning case transfers cleanup obligations.

1. Reduce to a record with an optional borrowed field. Compare direct
   construction, copying, return through two helpers and selection through
   a borrowed record. Check absent, present, retargeted and expired cases.
   Validate the selected payload only under its active guard.

   The two-call and record replacement tests now cover by-value and borrowed
   selection, inactive siblings, field swaps and stale observations. Keep
   indirect replacement and forwarding a saved borrow of a replaced record
   separate from those controls.
2. Use the same paths for an optional nested owner. Exercise move, partial
   destruction, explicit cleanup followed by scope exit and implicit cleanup.
   An inactive payload must neither be read nor destroyed. Count actual
   destructors in native and VM runs. Keep both `optional nested owner`
   tests as gates. Implicit cleanup now follows the active variant through
   forwarding and extraction. The counter must read one for a present owner
   and zero for an absent one. Explicit field destruction after extraction
   also runs once. The lexical field destruction test checks sibling cleanup
   order and rejects repeated destruction, reading, writing and moving an
   incomplete owner. A parent with its own destructor still needs a checked
   partial-storage fallback before allowing explicit field destruction.
3. Apply the same rules to a collection view. Establish a nonempty array,
   capture a view, call a helper that pushes in a loop and compare reading
   the saved view with taking a fresh view. Include reserved capacity.
   Check the shape dependency even if the physical backing survives.

   Typed selection through a borrowed record now keeps the backing and
   anchor separate from the address of the record field. Direct reference
   results of `depend_on` and `restrict_reference` retain both snapshots
   through forwarding calls. Only the original referent supplies access
   permissions and occupancy. An opaque selection now
   survives view construction. Unchanged selected exits do not demand a
   read of the element. Forwarding still cannot initialize an empty slot.
   The native and frontend controls extract the base through `data`.
   A by-value match on a projected optional reference snapshots its tag
   and payload together. Borrowing and moving from a field still need the
   original place. A separate record test reads the returned reference
   and rejects the same read after relocation.
   Direct and saved matches on trivially copyable call results now use
   the same lexical snapshot. The counter and expired-payload controls
   cover both forms. Fresh and saved array reads now both stop at the
   offset reference returned inside the success variant of `get_reference`
   in `ArrayView.rg`. Direct offset assignment from a saved base now
   preserves a symbolic lifetime dependency. Repeated derivation folds
   to one root. It does not identify an element or authorize a read.
   Keep the nested result and the missing access proof separate.

   Apply the [opaque storage audit](#opaque-storage-audit) before extending
   the checker to infer collection arithmetic.
4. In parallel with these controls, isolate the aggregate write through
   a reference in `core/system/file_system/File.rg` that blocks System
   programs. Compare direct assignment, a borrowed destination and a
   forwarding call. Reuse the same destination evaluation and replacement
   semantics. Rerun the unmodified programs after each blocker is removed.

Keep the focused CAllocator tests independent of System. A positive control
must reach its result. A negative must fail for the intended obligation at
the relevant operation. Unsupported lowering, a crash or a timeout leaves
the property untested.

## Opaque storage audit

Apply the [inference boundary](sparse_effect_graph.md#inference-boundary)
to the existing [opaque operations](../core/memory/opaque_ownership.rg),
[slot selection](../core/memory/heap_allocation/allocation_slots.rg) and
[offsets](../core/memory/heap_allocation/RawPointer.rg). The following
are review targets. Verify each against the active checker and both backends.

| Operation | Library obligation | Checker obligation |
| --- | --- | --- |
| Acquire and establish | Justify physical provenance, extent and alignment at the acquisition boundary | Consume a valid receipt once. Failure produces no usable region |
| Select and read | Justify membership and initialization of the selected element separately | Retain backing and shape generations, check authority and preserve payload dependencies. A bound alone grants no read |
| Insert, extract or relocate | Justify vacancy, occupied source, separation and coverage of the opaque traversal as applicable | Enforce known moves, transfer custody once and invalidate affected observations. Preserve outstanding owners on failure |
| Mark empty and retire | Account for every hidden element, including partial cleanup | Reject contradictory known custody. Keep domain emptiness, temporal retirement and physical release distinct |

### Decisions from the first audit

* Keep byte containment and disjointness in ordinary Argi. The checks
  abort on failure and export no proof about future accesses.
  `_require_live_storage` checks only the temporal observation of its
  operand. The window supplies the physical base and extent separately.
  Passing a range check cannot revive retired storage.
* Keep the acquisition success test tied to the native provider's failure
  sentinel. The receipt belongs to that acquisition. An integer comparison
  on an unrelated address cannot authorize establishment.
* Trust opaque traversal locally for the selected slot's occupancy and
  separation. The active transfer path covers plain payloads. Extending it
  to owners requires preserving their obligations across partial transfers
  and errors. A claim of emptiness must never discharge known custody.
  Audit every length mutation and early exit before relying on that claim.
* Keep repeated establishment and release in the ordinary cycle analysis.
  The retired experimental history counter had no production producer.
  Representing multiple surviving owners in an opaque domain remains open.

The ordinary `_require_storage_range` wrapper consumes a raw address by
value. Its input can retain both the origin for forwarding and the
referent for access. Publish only dependencies used by the effect.
The deferred acquisition tests exercise a live input in a loop, a retired
window through this wrapper and an escaping forwarded address.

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
- Separate frontend acceptance from graph inspection. The Virtual
  relocation fixture now reaches the owner call after checking the
  destructor. Borrowing currently opens an occupied temporary and requires
  preservation. Instead bind the actual occupancy and custody of both
  owners, including the vacant destination. Derive cleanup flag changes
  from the same transition in both backends. Test six drops, a stale
  source alias and an occupied destination before accepting the fixture.
  Keep the independent descriptor checks for missing and reversed moves.
  Direct invalidation of plain inputs now checks all arguments before
  retiring generations on normal return, including for an empty method.
  Field dispatch through access-only contracts, receiver domains and
  conditional outcomes still need a general contract application path.
- Keep cleanup activation, call argument snapshots, replacement plans,
  proof invalidation and codegen annotations consistent with the new
  checker. Recheck persistent sessions after failed submissions and edits.
- Direct accesses to literal-initialized module scalars rely on stable
  occupancy and the current rejection of isolated execution boundaries.
  Before permitting module borrows or concurrent entry, represent their
  shared access effects explicitly, including accesses in destructors.

## Release evidence

Use [testing instructions](../docs/testing.md). During memory investigations
use disk caches, one build worker and one frontend worker.

```sh
export ZIG_LOCAL_CACHE_DIR="$PWD/.zig-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache"
mkdir -p "$ZIG_LOCAL_CACHE_DIR"
export TMPDIR="$ZIG_LOCAL_CACHE_DIR"
zig build -j1
zig build test-internal -j1 -Dtest-jobs=1 -Dtest-filter=compositional --summary all
```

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
